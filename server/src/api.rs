//! What every API route shares: reading requests, checking the session, and answering.
//!
//! A route goes through [`public`] or [`with_session`]. Only the second gives it the
//! [`CurrentSession`], so a route that works on an account can't forget to check it.
//! [`live_connection`] is the one route that doesn't answer with JSON.
//!
//! Logs name the route and what failed inside the server. They must never contain
//! request bodies, tokens, identities, lookup ids, record ids, ciphertext or IP
//! addresses.

use futures_util::StreamExt;
use rolltop_wire::ApiError;
use rolltop_wire::account::SessionToken;
use rolltop_wire::live::Event;
use serde::Serialize;
use serde::de::DeserializeOwned;
use worker::{Context, Request, Response, RouteContext, console_error};

use crate::db::{CurrentSession, Db};
use crate::mailbox::{Ended, Mailboxes};
use crate::rate_limit::Network;
use crate::secrets::Secrets;
use crate::space::Limits;
use crate::vault_object::Vaults;

/// Longest request body in bytes, unless the route has its own limit. The longest valid
/// one is under 3 KB.
const MAX_BODY: usize = 8 * 1024;

pub type ApiResult<T> = Result<T, Failure>;

/// Why a route didn't succeed.
pub enum Failure {
    /// An answer for the client.
    Answer(ApiError),
    /// Something the client can't help, with a message for the log.
    Internal(String),
}

impl From<ApiError> for Failure {
    fn from(error: ApiError) -> Self {
        Self::Answer(error)
    }
}

impl From<worker::Error> for Failure {
    fn from(error: worker::Error) -> Self {
        Self::Internal(match error {
            // Names tables and columns, but never the values bound to a statement.
            worker::Error::D1(error) => format!("D1: {}", error.cause()),
            error => error.to_string(),
        })
    }
}

/// What a route works with.
pub struct Server {
    pub secrets: Secrets,
    pub db: Db,
    pub mailboxes: Mailboxes,
    pub vaults: Vaults,
    /// Where the request came from, for rate limits.
    pub network: Network,
    pub limits: Limits,
    /// For work that goes on after the answer.
    pub context: Context,
}

impl Server {
    fn new(route: RouteContext<Context>, request: &Request) -> ApiResult<Self> {
        let env = &route.env;
        let secrets = Secrets::load(|name| env.secret(name).ok().map(|value| value.to_string()))
            .map_err(|name| {
                console_error!("accounts are off: the secret {name} is missing or malformed");
                ApiError::Unavailable
            })?;
        let db = Db::new(env)?;
        let mailboxes = Mailboxes::new(env.durable_object("MAILBOX")?);
        let network = Network::of(request)?;
        Ok(Self {
            secrets,
            db,
            mailboxes,
            vaults: Vaults::new(env)?,
            network,
            limits: Limits::of(env),
            context: route.data,
        })
    }

    /// Tells the account's other connected Macs that something has happened. The answer
    /// to the request doesn't wait for this, and doesn't depend on it.
    pub fn tell_other_macs(&self, session: &CurrentSession, event: Event) {
        let (mailboxes, account, from) =
            (self.mailboxes.clone(), session.account(), session.hash());
        self.context
            .wait_until(async move { mailboxes.tell_others(&account, event, from).await });
    }

    /// Remembers how large the account's vault is now. The answer to the request doesn't wait
    /// for this either. If it fails, the next push makes up for it.
    pub fn note_vault_size(&self, session: &CurrentSession, bytes: u64) {
        let (db, account_id) = (self.db.clone(), session.account_id);
        self.context.wait_until(async move {
            if db.set_vault_size(&account_id, bytes).await.is_err() {
                console_error!("the size of a vault couldn't be noted");
            }
        });
    }
}

/// Runs a route that needs no session.
pub async fn public<B: DeserializeOwned, A: Serialize>(
    mut request: Request,
    context: RouteContext<Context>,
    route: impl AsyncFn(&Server, B) -> ApiResult<A>,
) -> worker::Result<Response> {
    let path = request.path();
    let result = async {
        let server = Server::new(context, &request)?;
        let body = read_body(&mut request, MAX_BODY).await?;
        route(&server, body).await
    };
    respond(&path, result.await)
}

/// Runs a route that needs a session. Without one it answers `Unauthorized`, whatever
/// the body is.
pub async fn with_session<B: DeserializeOwned, A: Serialize>(
    request: Request,
    context: RouteContext<Context>,
    route: impl AsyncFn(&Server, CurrentSession, B) -> ApiResult<A>,
) -> worker::Result<Response> {
    with_session_and_limit(request, context, MAX_BODY, route).await
}

/// Like [`with_session`], for a route whose request body can be up to `max_body` bytes.
pub async fn with_session_and_limit<B: DeserializeOwned, A: Serialize>(
    mut request: Request,
    context: RouteContext<Context>,
    max_body: usize,
    route: impl AsyncFn(&Server, CurrentSession, B) -> ApiResult<A>,
) -> worker::Result<Response> {
    let path = request.path();
    let result = async {
        let server = Server::new(context, &request)?;
        let session = current_session(&server, &request).await?;
        let body = read_body(&mut request, max_body).await?;
        route(&server, session, body).await
    };
    respond(&path, result.await)
}

/// Opens a session's live connection: a WebSocket that ends in the account's mailbox.
pub async fn live_connection(
    request: Request,
    context: RouteContext<Context>,
) -> worker::Result<Response> {
    let result = async {
        let server = Server::new(context, &request)?;
        let session = current_session(&server, &request).await?;
        let upgrade = request.headers().get("Upgrade")?;
        if !upgrade.is_some_and(|value| value.eq_ignore_ascii_case("websocket")) {
            return Err(ApiError::InvalidRequest.into());
        }
        let (account, hash) = (session.account(), session.hash());
        let response = server.mailboxes.connect(&account, &hash).await?;
        // A session that ended since the first check may have had its connections closed
        // before this one was there.
        if server.db.session(session.token).await?.is_none() {
            let ended = Ended::These(vec![hash]);
            server.mailboxes.disconnect(&account, ended).await;
            return Err(ApiError::Unauthorized.into());
        }
        Ok(response)
    };
    match result.await {
        Ok(response) => Ok(response),
        Err(failure) => respond::<()>(&request.path(), Err(failure)),
    }
}

async fn current_session(server: &Server, request: &Request) -> ApiResult<CurrentSession> {
    let token = bearer_token(request)?.ok_or(ApiError::Unauthorized)?;
    let session = server.db.session(token).await?;
    Ok(session.ok_or(ApiError::Unauthorized)?)
}

fn bearer_token(request: &Request) -> ApiResult<Option<SessionToken>> {
    let header = request.headers().get("Authorization")?;
    Ok(header
        .as_deref()
        .and_then(|value| value.strip_prefix("Bearer "))
        .and_then(SessionToken::from_text))
}

async fn read_body<B: DeserializeOwned>(request: &mut Request, max: usize) -> ApiResult<B> {
    // `stream` fails if there is no body.
    let mut stream = request.stream().map_err(|_| ApiError::InvalidRequest)?;
    let mut body = Vec::new();
    while let Some(chunk) = stream.next().await {
        body.extend(chunk.map_err(|_| ApiError::InvalidRequest)?);
        if body.len() > max {
            return Err(ApiError::InvalidRequest.into());
        }
    }
    // serde's message could quote the body, so it is dropped.
    serde_json::from_slice(&body).map_err(|_| ApiError::InvalidRequest.into())
}

fn respond<A: Serialize>(path: &str, result: ApiResult<A>) -> worker::Result<Response> {
    let response = match result {
        Ok(answer) => Response::from_json(&answer)?,
        Err(failure) => {
            let error = match failure {
                Failure::Answer(error) => error,
                Failure::Internal(message) => {
                    console_error!("{path}: {message}");
                    ApiError::Internal
                }
            };
            Response::from_json(&error)?.with_status(error.http_status())
        }
    };
    // Answers hold session tokens and wrapped keys.
    response.headers().set("Cache-Control", "no-store")?;
    Ok(response)
}
