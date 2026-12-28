//! What every API route shares: reading requests, checking the session, and answering.
//!
//! A route goes through [`public`] or [`with_session`]. Only the second gives it the
//! [`CurrentSession`], so a route that works on an account can't forget to check it.
//!
//! Logs name the route and what failed inside the server. They must never contain
//! request bodies, tokens, identities, lookup ids, record ids, ciphertext or IP
//! addresses.

use futures_util::StreamExt;
use rolltop_wire::ApiError;
use rolltop_wire::account::SessionToken;
use serde::Serialize;
use serde::de::DeserializeOwned;
use worker::{Env, Request, Response, RouteContext, console_error};

use crate::db::{CurrentSession, Db};
use crate::rate_limit::Network;
use crate::secrets::Secrets;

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
    /// Where the request came from, for rate limits.
    pub network: Network,
}

impl Server {
    fn new(env: &Env, request: &Request) -> ApiResult<Self> {
        let secrets = Secrets::load(|name| env.secret(name).ok().map(|value| value.to_string()))
            .map_err(|name| {
                console_error!("accounts are off: the secret {name} is missing or malformed");
                ApiError::Unavailable
            })?;
        let db = Db::new(env.d1("DB")?);
        let network = Network::of(request)?;
        Ok(Self {
            secrets,
            db,
            network,
        })
    }
}

/// Runs a route that needs no session.
pub async fn public<B: DeserializeOwned, A: Serialize>(
    mut request: Request,
    context: RouteContext<()>,
    route: impl AsyncFn(&Server, B) -> ApiResult<A>,
) -> worker::Result<Response> {
    let path = request.path();
    let result = async {
        let server = Server::new(&context.env, &request)?;
        let body = read_body(&mut request, MAX_BODY).await?;
        route(&server, body).await
    };
    respond(&path, result.await)
}

/// Runs a route that needs a session. Without one it answers `Unauthorized`, whatever
/// the body is.
pub async fn with_session<B: DeserializeOwned, A: Serialize>(
    request: Request,
    context: RouteContext<()>,
    route: impl AsyncFn(&Server, CurrentSession, B) -> ApiResult<A>,
) -> worker::Result<Response> {
    with_session_and_limit(request, context, MAX_BODY, route).await
}

/// Like [`with_session`], for a route whose request body can be up to `max_body` bytes.
pub async fn with_session_and_limit<B: DeserializeOwned, A: Serialize>(
    mut request: Request,
    context: RouteContext<()>,
    max_body: usize,
    route: impl AsyncFn(&Server, CurrentSession, B) -> ApiResult<A>,
) -> worker::Result<Response> {
    let path = request.path();
    let result = async {
        let server = Server::new(&context.env, &request)?;
        let token = bearer_token(&request)?.ok_or(ApiError::Unauthorized)?;
        let session = server.db.session(token).await?;
        let session = session.ok_or(ApiError::Unauthorized)?;
        let body = read_body(&mut request, max_body).await?;
        route(&server, session, body).await
    };
    respond(&path, result.await)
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
