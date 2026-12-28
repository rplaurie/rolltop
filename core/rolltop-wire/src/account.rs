//! Request and response bodies for accounts. The crate documentation has the order of
//! the messages in each flow.

use serde::{Deserialize, Serialize};

use crate::bytes::{bounded_bytes, fixed_bytes};
use crate::identity::Identity;
use crate::opaque::{
    CredentialFinalization, CredentialRequest, CredentialResponse, Message, RegistrationRequest,
    RegistrationResponse, RegistrationUpload,
};

/// Paths of the account routes. All of them are `POST` with a JSON body.
pub mod path {
    pub const SIGN_UP_START: &str = "/auth/sign-up/start";
    pub const SIGN_UP_FINISH: &str = "/auth/sign-up/finish";
    pub const SIGN_IN_START: &str = "/auth/sign-in/start";
    pub const SIGN_IN_FINISH: &str = "/auth/sign-in/finish";
    pub const SIGN_OUT: &str = "/auth/sign-out";
    pub const CHANGE_PASSWORD_START: &str = "/auth/change-password/start";
    pub const CHANGE_PASSWORD_FINISH: &str = "/auth/change-password/finish";
    pub const RESET_PASSWORD_START: &str = "/auth/reset-password/start";
    pub const RESET_PASSWORD_FINISH: &str = "/auth/reset-password/finish";
}

fixed_bytes! {
    /// The server's random id for an account.
    AccountId, 16
}

fixed_bytes! {
    /// 32 random bytes that prove a session. Sent as `Authorization: Bearer <text>`,
    /// where the text is [`SessionToken::to_text`]. The client keeps it in the
    /// Keychain, and the server stores only its hash.
    SessionToken, 32
}

fixed_bytes! {
    /// 32 random bytes that tie the second half of a flow to the first. The server
    /// makes one per attempt, accepts it once, and forgets it after a few minutes.
    AttemptId, 32
}

bounded_bytes! {
    /// A key encrypted under another key. `rolltop-crypto` defines the format.
    WrappedKey, 32, 256
}

bounded_bytes! {
    /// A value derived from the recovery key that proves the user holds it.
    /// `rolltop-crypto` defines it. It works like a password: the client sends it only
    /// to reset the password, and the server must not store or log it.
    RecoveryProof, 32, 256
}

bounded_bytes! {
    /// What the server stores at sign-up to check a [`RecoveryProof`] later: its
    /// SHA-256 hash, as `rolltop-crypto` defines. The server hashes the proof it gets
    /// and compares the two in constant time.
    RecoveryVerifier, 32, 256
}

/// A new session.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Session {
    pub account_id: AccountId,
    pub token: SessionToken,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SignUpStartRequest {
    pub identity: Identity,
    pub registration_request: Message<RegistrationRequest>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SignUpStartResponse {
    pub registration_response: Message<RegistrationResponse>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SignUpFinishRequest {
    /// The same identity as in [`SignUpStartRequest`].
    pub identity: Identity,
    pub registration_upload: Message<RegistrationUpload>,
    /// The account master key, wrapped with the OPAQUE `export_key`.
    pub amk_wrapped_by_password: WrappedKey,
    /// The account master key, wrapped with the recovery key.
    pub amk_wrapped_by_recovery_key: WrappedKey,
    pub recovery_verifier: RecoveryVerifier,
    /// The key of the notes already on this Mac, wrapped with the account master key.
    pub wrapped_vault_key: WrappedKey,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SignUpFinishResponse {
    pub session: Session,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SignInStartRequest {
    pub identity: Identity,
    pub credential_request: Message<CredentialRequest>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SignInStartResponse {
    pub attempt: AttemptId,
    pub credential_response: Message<CredentialResponse>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SignInFinishRequest {
    pub attempt: AttemptId,
    pub credential_finalization: Message<CredentialFinalization>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SignInFinishResponse {
    pub session: Session,
    pub amk_wrapped_by_password: WrappedKey,
    pub wrapped_vault_key: WrappedKey,
}

/// Ends the session whose token the request carries.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SignOutRequest {}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SignOutResponse {}

/// Needs a session token.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChangePasswordStartRequest {
    /// Made from the current password.
    pub credential_request: Message<CredentialRequest>,
    /// Made from the new password.
    pub registration_request: Message<RegistrationRequest>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChangePasswordStartResponse {
    pub attempt: AttemptId,
    pub credential_response: Message<CredentialResponse>,
    pub registration_response: Message<RegistrationResponse>,
    /// Wrapped with the `export_key` of the current password.
    pub amk_wrapped_by_password: WrappedKey,
}

/// Needs the same session token as [`ChangePasswordStartRequest`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChangePasswordFinishRequest {
    pub attempt: AttemptId,
    /// Proves the current password.
    pub credential_finalization: Message<CredentialFinalization>,
    /// Registers the new password.
    pub registration_upload: Message<RegistrationUpload>,
    /// Wrapped with the `export_key` of the new password.
    pub amk_wrapped_by_password: WrappedKey,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChangePasswordFinishResponse {
    /// Replaces the session that made the request. All others have ended.
    pub session: Session,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResetPasswordStartRequest {
    pub identity: Identity,
    pub recovery_proof: RecoveryProof,
    /// Made from the new password.
    pub registration_request: Message<RegistrationRequest>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResetPasswordStartResponse {
    pub attempt: AttemptId,
    pub registration_response: Message<RegistrationResponse>,
    pub amk_wrapped_by_recovery_key: WrappedKey,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResetPasswordFinishRequest {
    pub attempt: AttemptId,
    /// Registers the new password.
    pub registration_upload: Message<RegistrationUpload>,
    /// Wrapped with the `export_key` of the new password.
    pub amk_wrapped_by_password: WrappedKey,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResetPasswordFinishResponse {
    /// The only session: all others have ended.
    pub session: Session,
    pub wrapped_vault_key: WrappedKey,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn json_form() {
        let request = SignInFinishResponse {
            session: Session {
                account_id: AccountId::from_bytes([1; 16]),
                token: SessionToken::from_bytes([0xFF; 32]),
            },
            amk_wrapped_by_password: WrappedKey::new(vec![2; 32]).unwrap(),
            wrapped_vault_key: WrappedKey::new(vec![3; 33]).unwrap(),
        };
        let json = serde_json::json!({
            "session": {
                "account_id": "AQEBAQEBAQEBAQEBAQEBAQ",
                "token": "__________________________________________8",
            },
            "amk_wrapped_by_password": "AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI",
            "wrapped_vault_key": "AwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMD",
        });
        assert_eq!(serde_json::to_value(&request).unwrap(), json);
        assert_eq!(
            serde_json::from_value::<SignInFinishResponse>(json).unwrap(),
            request
        );
    }

    #[test]
    fn byte_lengths_at_their_edges() {
        for (len, allowed) in [
            (0, false),
            (31, false),
            (32, true),
            (256, true),
            (257, false),
        ] {
            assert_eq!(WrappedKey::new(vec![0; len]).is_some(), allowed, "{len}");
            assert_eq!(RecoveryProof::new(vec![0; len]).is_some(), allowed, "{len}");
            assert_eq!(
                RecoveryVerifier::new(vec![0; len]).is_some(),
                allowed,
                "{len}"
            );
            let json = serde_json::json!(crate::bytes::encode(&vec![0; len]));
            assert_eq!(
                serde_json::from_value::<WrappedKey>(json).is_ok(),
                allowed,
                "{len}"
            );
        }
        assert!(SessionToken::from_text(&crate::bytes::encode(&[0; 31])).is_none());
        assert!(SessionToken::from_text(&crate::bytes::encode(&[0; 32])).is_some());
        assert!(SessionToken::from_text(&crate::bytes::encode(&[0; 33])).is_none());
    }

    #[test]
    fn debug_hides_secrets() {
        let session = Session {
            account_id: AccountId::from_bytes([1; 16]),
            token: SessionToken::from_bytes([2; 32]),
        };
        assert_eq!(
            format!("{session:?}"),
            "Session { account_id: AccountId(..), token: SessionToken(..) }"
        );
    }
}
