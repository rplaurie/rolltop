//! Sign-up, sign-in, sign-out, password change and password reset.
//!
//! The documentation of `rolltop_wire` describes each flow. Uniqueness, single use and
//! the end of old sessions are decided by the database in one statement or transaction,
//! because requests run at the same time in many Workers.
//!
//! # Rate limits
//!
//! A wrong password never reaches the finish step, so the start is what counts as an
//! attempt. A successful finish clears the account's counts, but not the network's:
//! otherwise someone could sign in to their own account between guesses at another.
//!
//! Failing on purpose uses up someone else's attempts, and everyone who writes to them
//! knows their name and address. So the limit that stops a guesser is the network's, 20 an
//! hour. An account's own limit is five times that, for guesses that come from many
//! networks: locking someone out takes at least five networks that keep at it. Resets and
//! password changes are counted apart from sign-ins, so someone who can't sign in can
//! still reset with the recovery key.
//!
//! Attempts are counted before anything looks for the account. A limit therefore works
//! the same for an account that doesn't exist.
//!
//! # Sign-up
//!
//! The server can't check what a sign-up uploads, so accounts are cheap to make. The first
//! step has to have happened for the same name and address, which takes a request of its
//! own for each account. All the server remembers of it is an HMAC. A network can also make
//! only so many accounts a day. [`crate::space`] limits what they can store.

use rolltop_wire::ApiError;
use rolltop_wire::account::*;
use rolltop_wire::opaque::*;
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;

use crate::api::{ApiResult, Failure, Server};
use crate::db::{Attempt, AttemptKind, CurrentSession, NewAccount, token_hash};
use crate::mailbox::Ended;
use crate::random_bytes;
use crate::rate_limit::{DAY, HOUR, Limit};
use crate::secrets::LookupId;

/// A sign-up is two requests, and either shows whether a name and address are taken. There
/// is no limit by account: there is nothing to guess, and it could keep someone from
/// signing up.
const SIGN_UP_BY_NETWORK: Limit = Limit::new("sign-up by network", 40, HOUR);
/// Enough for an office behind one address.
const ACCOUNTS_BY_NETWORK: Limit = Limit::new("new accounts by network", 40, DAY);
/// What the server remembers of a sign-up's first step.
const SIGN_UP_STARTED: &str = "sign-up started";
/// How long, in seconds. In between, the user saves the recovery key.
const SIGN_UP_LIFETIME: u32 = 7 * DAY;
const SIGN_IN_BY_NETWORK: Limit = Limit::new("sign-in by network", 20, HOUR);
const SIGN_IN_BY_ACCOUNT: Limit = Limit::new("sign-in by account", 100, HOUR);
const RESET_BY_NETWORK: Limit = Limit::new("reset by network", 20, HOUR);
const RESET_BY_ACCOUNT: Limit = Limit::new("reset by account", 100, HOUR);
/// Needs a session, so nobody else can use it up.
const CHANGE_BY_ACCOUNT: Limit = Limit::new("password change by account", 20, HOUR);

pub async fn sign_up_start(
    server: &Server,
    request: SignUpStartRequest,
) -> ApiResult<SignUpStartResponse> {
    server.count_sign_up().await?;
    let lookup_id = server.secrets.lookup_id(&request.identity);
    if server.db.account_exists(&lookup_id).await? {
        return Err(ApiError::IdentityTaken.into());
    }
    server.check_room_for_sign_up().await?;
    let registration_response =
        server.start_registration(request.registration_request, &lookup_id)?;
    server
        .remember(SIGN_UP_STARTED, &lookup_id, SIGN_UP_LIFETIME)
        .await?;
    Ok(SignUpStartResponse {
        registration_response,
    })
}

pub async fn sign_up_finish(
    server: &Server,
    request: SignUpFinishRequest,
) -> ApiResult<SignUpFinishResponse> {
    server.count_sign_up().await?;
    let lookup_id = server.secrets.lookup_id(&request.identity);
    // First, because a client whose answer got lost sends this again and has to hear it.
    if server.db.account_exists(&lookup_id).await? {
        return Err(ApiError::IdentityTaken.into());
    }
    if !server.remembers(SIGN_UP_STARTED, &lookup_id).await? {
        return Err(ApiError::AttemptExpired.into());
    }
    server.check_room_for_sign_up().await?;
    server
        .count(&[(&ACCOUNTS_BY_NETWORK, server.network.wide())])
        .await?;
    let session = new_session(random_bytes());
    let account = NewAccount {
        id: &session.account_id,
        lookup_id: &lookup_id,
        registration: &finish_registration(request.registration_upload),
        amk_wrapped_by_password: request.amk_wrapped_by_password.as_bytes(),
        amk_wrapped_by_recovery_key: request.amk_wrapped_by_recovery_key.as_bytes(),
        wrapped_vault_key: request.wrapped_vault_key.as_bytes(),
        recovery_verifier: request.recovery_verifier.as_bytes(),
    };
    if !server.db.create_account(account, &session.token).await? {
        return Err(ApiError::IdentityTaken.into());
    }
    Ok(SignUpFinishResponse { session })
}

/// Does the same for an account that doesn't exist: the same queries, a stored attempt
/// and an answer that OPAQUE makes look real.
pub async fn sign_in_start(
    server: &Server,
    request: SignInStartRequest,
) -> ApiResult<SignInStartResponse> {
    let lookup_id = server.secrets.lookup_id(&request.identity);
    server
        .count(&[
            (&SIGN_IN_BY_NETWORK, server.network.as_bytes()),
            (&SIGN_IN_BY_ACCOUNT, &lookup_id),
        ])
        .await?;
    let record = server.db.password_record(&lookup_id).await?;
    let (account_id, password_version, registration) = match record {
        Some(record) => (
            record.id,
            record.password_version,
            Some(stored_registration(&record.registration)?),
        ),
        None => (random_bytes(), 1, None),
    };
    let (attempt, credential_response) = server
        .start_login(
            AttemptKind::SignIn,
            (account_id, password_version),
            registration,
            request.credential_request,
            &lookup_id,
        )
        .await?;
    Ok(SignInStartResponse {
        attempt,
        credential_response,
    })
}

pub async fn sign_in_finish(
    server: &Server,
    request: SignInFinishRequest,
) -> ApiResult<SignInFinishResponse> {
    let attempt = server
        .finish_login(
            AttemptKind::SignIn,
            &request.attempt,
            request.credential_finalization,
        )
        .await?;
    let session = new_session(attempt.account_id);
    let account = server.db.start_session(&attempt, &session.token).await?;
    let account = account.ok_or(ApiError::AttemptExpired)?;
    server.clear_account_limits(&account.lookup_id).await;
    Ok(SignInFinishResponse {
        session,
        amk_wrapped_by_password: stored_key(account.amk_wrapped_by_password)?,
        wrapped_vault_key: stored_key(account.wrapped_vault_key)?,
    })
}

pub async fn sign_out(
    server: &Server,
    session: CurrentSession,
    _: SignOutRequest,
) -> ApiResult<SignOutResponse> {
    server.db.end_session(&session.token).await?;
    server
        .mailboxes
        .disconnect(&session.account(), Ended::These(vec![session.hash()]))
        .await;
    Ok(SignOutResponse {})
}

pub async fn change_password_start(
    server: &Server,
    session: CurrentSession,
    request: ChangePasswordStartRequest,
) -> ApiResult<ChangePasswordStartResponse> {
    server
        .count(&[(&CHANGE_BY_ACCOUNT, &session.lookup_id)])
        .await?;
    let record = server.db.password_record(&session.lookup_id).await?;
    let record = record.ok_or(ApiError::Unauthorized)?;
    let registration_response =
        server.start_registration(request.registration_request, &session.lookup_id)?;
    let (attempt, credential_response) = server
        .start_login(
            AttemptKind::ChangePassword,
            (record.id, record.password_version),
            Some(stored_registration(&record.registration)?),
            request.credential_request,
            &session.lookup_id,
        )
        .await?;
    Ok(ChangePasswordStartResponse {
        attempt,
        credential_response,
        registration_response,
        amk_wrapped_by_password: stored_key(record.amk_wrapped_by_password)?,
    })
}

pub async fn change_password_finish(
    server: &Server,
    current: CurrentSession,
    request: ChangePasswordFinishRequest,
) -> ApiResult<ChangePasswordFinishResponse> {
    let attempt = server
        .finish_login(
            AttemptKind::ChangePassword,
            &request.attempt,
            request.credential_finalization,
        )
        .await?;
    if attempt.account_id != current.account_id {
        return Err(ApiError::AttemptExpired.into());
    }
    let (session, _) = server
        .replace_password(
            &attempt,
            request.registration_upload,
            &request.amk_wrapped_by_password,
        )
        .await?;
    Ok(ChangePasswordFinishResponse { session })
}

pub async fn reset_password_start(
    server: &Server,
    request: ResetPasswordStartRequest,
) -> ApiResult<ResetPasswordStartResponse> {
    let lookup_id = server.secrets.lookup_id(&request.identity);
    server
        .count(&[
            (&RESET_BY_NETWORK, server.network.as_bytes()),
            (&RESET_BY_ACCOUNT, &lookup_id),
        ])
        .await?;
    let record = server.db.recovery_record(&lookup_id).await?;
    let verifier = Sha256::digest(request.recovery_proof.as_bytes());
    let record = record
        .filter(|record| record.recovery_verifier.ct_eq(&verifier[..]).into())
        .ok_or(ApiError::InvalidRecovery)?;
    let registration_response =
        server.start_registration(request.registration_request, &lookup_id)?;
    let attempt = AttemptId::from_bytes(random_bytes());
    let state = Attempt {
        account_id: record.id,
        password_version: record.password_version,
        login_state: None,
    };
    server
        .db
        .add_attempt(&attempt, AttemptKind::ResetPassword, &state)
        .await?;
    Ok(ResetPasswordStartResponse {
        attempt,
        registration_response,
        amk_wrapped_by_recovery_key: stored_key(record.amk_wrapped_by_recovery_key)?,
    })
}

pub async fn reset_password_finish(
    server: &Server,
    request: ResetPasswordFinishRequest,
) -> ApiResult<ResetPasswordFinishResponse> {
    let attempt = server
        .db
        .take_attempt(&request.attempt, AttemptKind::ResetPassword)
        .await?
        .ok_or(ApiError::AttemptExpired)?;
    let (session, wrapped_vault_key) = server
        .replace_password(
            &attempt,
            request.registration_upload,
            &request.amk_wrapped_by_password,
        )
        .await?;
    Ok(ResetPasswordFinishResponse {
        session,
        wrapped_vault_key,
    })
}

impl Server {
    async fn count_sign_up(&self) -> ApiResult<()> {
        self.count(&[(&SIGN_UP_BY_NETWORK, self.network.as_bytes())])
            .await
    }

    /// For someone who has just proved that the account is theirs.
    async fn clear_account_limits(&self, lookup_id: &LookupId) {
        self.clear(&[
            (&SIGN_IN_BY_ACCOUNT, lookup_id),
            (&RESET_BY_ACCOUNT, lookup_id),
            (&CHANGE_BY_ACCOUNT, lookup_id),
        ])
        .await;
    }

    fn start_registration(
        &self,
        request: Message<RegistrationRequest>,
        lookup_id: &LookupId,
    ) -> ApiResult<Message<RegistrationResponse>> {
        let start = ServerRegistration::start(&self.secrets.opaque, request.0, lookup_id)
            .map_err(|_| ApiError::InvalidRequest)?;
        Ok(Message(start.message))
    }

    /// Answers a client that is about to prove a password, and remembers the attempt.
    /// Without a `registration`, OPAQUE answers with a made-up one.
    async fn start_login(
        &self,
        kind: AttemptKind,
        (account_id, password_version): ([u8; 16], u32),
        registration: Option<ServerRegistration>,
        request: Message<CredentialRequest>,
        lookup_id: &LookupId,
    ) -> ApiResult<(AttemptId, Message<CredentialResponse>)> {
        let start = ServerLogin::start(
            &mut OsRng,
            &self.secrets.opaque,
            registration,
            request.0,
            lookup_id,
            server_login_parameters(),
        )
        .map_err(|_| ApiError::InvalidRequest)?;
        let id = AttemptId::from_bytes(random_bytes());
        let state = self
            .secrets
            .seal_attempt(&token_hash(id.as_bytes()), &start.state.serialize());
        let attempt = Attempt {
            account_id,
            password_version,
            login_state: Some(state),
        };
        self.db.add_attempt(&id, kind, &attempt).await?;
        Ok((id, Message(start.message)))
    }

    /// Uses up the attempt and checks the client's proof of the password.
    async fn finish_login(
        &self,
        kind: AttemptKind,
        id: &AttemptId,
        finalization: Message<CredentialFinalization>,
    ) -> ApiResult<Attempt> {
        let attempt = self.db.take_attempt(id, kind).await?;
        let attempt = attempt.ok_or(ApiError::AttemptExpired)?;
        let state = attempt
            .login_state
            .as_deref()
            .and_then(|sealed| {
                self.secrets
                    .open_attempt(&token_hash(id.as_bytes()), sealed)
            })
            .and_then(|state| ServerLogin::deserialize(&state).ok())
            .ok_or_else(|| Failure::Internal("an attempt's state can't be opened".into()))?;
        state
            .finish(finalization.0, server_login_parameters())
            .map_err(|_| ApiError::InvalidCredentials)?;
        Ok(attempt)
    }

    /// Returns the only session that is left, and the wrapped vault key. Clears the
    /// account's limits, and closes its live connections.
    async fn replace_password(
        &self,
        attempt: &Attempt,
        upload: Message<RegistrationUpload>,
        amk_wrapped_by_password: &WrappedKey,
    ) -> ApiResult<(Session, WrappedKey)> {
        let session = new_session(attempt.account_id);
        let account = self
            .db
            .replace_password(
                attempt,
                &finish_registration(upload),
                amk_wrapped_by_password.as_bytes(),
                &session.token,
            )
            .await?
            .ok_or(ApiError::AttemptExpired)?;
        self.clear_account_limits(&account.lookup_id).await;
        self.mailboxes
            .disconnect(&session.account_id, Ended::All)
            .await;
        Ok((session, stored_key(account.wrapped_vault_key)?))
    }
}

fn new_session(account_id: [u8; 16]) -> Session {
    Session {
        account_id: AccountId::from_bytes(account_id),
        token: SessionToken::from_bytes(random_bytes()),
    }
}

/// The record to store for a password.
fn finish_registration(upload: Message<RegistrationUpload>) -> Vec<u8> {
    ServerRegistration::finish(upload.0).serialize().to_vec()
}

fn stored_registration(bytes: &[u8]) -> ApiResult<ServerRegistration> {
    ServerRegistration::deserialize(bytes)
        .map_err(|_| Failure::Internal("a stored registration is malformed".into()))
}

fn stored_key(bytes: Vec<u8>) -> ApiResult<WrappedKey> {
    WrappedKey::new(bytes)
        .ok_or_else(|| Failure::Internal("a stored wrapped key is malformed".into()))
}
