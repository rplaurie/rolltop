//! Sign-up, sign-in, sign-out, password change and password reset.
//!
//! The documentation of `rolltop_wire` describes each flow. Uniqueness, single use and
//! the end of old sessions are decided by the database in one statement or transaction,
//! because requests run at the same time in many Workers.
//!
//! # Rate limits
//!
//! There are none yet. They belong at the comments marked "Rate limit". A wrong
//! password never reaches the finish step, so the start is what counts as an attempt,
//! and a successful finish clears the count.

use rolltop_wire::account::*;
use rolltop_wire::opaque::*;
use rolltop_wire::{ApiError, Identity};
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;

use crate::api::{ApiResult, Failure, Server};
use crate::db::{Attempt, AttemptKind, CurrentSession, NewAccount, token_hash};
use crate::random_bytes;
use crate::secrets::LookupId;

pub async fn sign_up_start(
    server: &Server,
    request: SignUpStartRequest,
) -> ApiResult<SignUpStartResponse> {
    let lookup_id = server.identify(&request.identity);
    if server.db.account_exists(&lookup_id).await? {
        return Err(ApiError::IdentityTaken.into());
    }
    Ok(SignUpStartResponse {
        registration_response: server
            .start_registration(request.registration_request, &lookup_id)?,
    })
}

pub async fn sign_up_finish(
    server: &Server,
    request: SignUpFinishRequest,
) -> ApiResult<SignUpFinishResponse> {
    let session = new_session(random_bytes());
    let account = NewAccount {
        id: &session.account_id,
        lookup_id: &server.identify(&request.identity),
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
    let lookup_id = server.identify(&request.identity);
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
    let keys = server.db.start_session(&attempt, &session.token).await?;
    let keys = keys.ok_or(ApiError::AttemptExpired)?;
    // Rate limit: clear the account's count here.
    Ok(SignInFinishResponse {
        session,
        amk_wrapped_by_password: stored_key(keys.amk_wrapped_by_password)?,
        wrapped_vault_key: stored_key(keys.wrapped_vault_key)?,
    })
}

pub async fn sign_out(
    server: &Server,
    session: CurrentSession,
    _: SignOutRequest,
) -> ApiResult<SignOutResponse> {
    server.db.end_session(&session.token).await?;
    Ok(SignOutResponse {})
}

pub async fn change_password_start(
    server: &Server,
    session: CurrentSession,
    request: ChangePasswordStartRequest,
) -> ApiResult<ChangePasswordStartResponse> {
    // Rate limit: count a guess at the password of `session.lookup_id` here.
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
    // Rate limit: clear the account's count here.
    Ok(ChangePasswordFinishResponse { session })
}

pub async fn reset_password_start(
    server: &Server,
    request: ResetPasswordStartRequest,
) -> ApiResult<ResetPasswordStartResponse> {
    let lookup_id = server.identify(&request.identity);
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
    // Rate limit: clear the account's count here.
    Ok(ResetPasswordFinishResponse {
        session,
        wrapped_vault_key,
    })
}

impl Server {
    /// The lookup id for an identity that a client without a session sent. Sign-up,
    /// sign-in and reset all begin here.
    fn identify(&self, identity: &Identity) -> LookupId {
        // Rate limit: count an attempt for this lookup id and for the client's IP
        // address here, whether or not the account exists.
        self.secrets.lookup_id(identity)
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

    /// Returns the only session that is left, and the wrapped vault key.
    async fn replace_password(
        &self,
        attempt: &Attempt,
        upload: Message<RegistrationUpload>,
        amk_wrapped_by_password: &WrappedKey,
    ) -> ApiResult<(Session, WrappedKey)> {
        let session = new_session(attempt.account_id);
        let wrapped_vault_key = self
            .db
            .replace_password(
                attempt,
                &finish_registration(upload),
                amk_wrapped_by_password.as_bytes(),
                &session.token,
            )
            .await?
            .ok_or(ApiError::AttemptExpired)?;
        Ok((session, stored_key(wrapped_vault_key)?))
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
