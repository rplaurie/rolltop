//! The one error every route answers with.

use serde::{Deserialize, Serialize};

/// The JSON body of every unsuccessful answer, such as `{"error":"identity_taken"}`.
///
/// None of these reveal whether an account exists, except `IdentityTaken`, which
/// sign-up can't avoid.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, thiserror::Error)]
#[serde(tag = "error", rename_all = "snake_case")]
pub enum ApiError {
    /// The body isn't valid JSON for this route, or a field is malformed.
    #[error("the server didn't understand the request")]
    InvalidRequest,
    /// The session token is missing, unknown or ended.
    #[error("this session has ended; sign in again")]
    Unauthorized,
    /// Sign-up: the name and address pair already has an account.
    #[error("that name and address already have an account")]
    IdentityTaken,
    /// Sign-in or password change: the name, address or password is wrong. The server
    /// can't say which, and answers the same for an account that doesn't exist.
    #[error("the name, address or password is wrong")]
    InvalidCredentials,
    /// Reset: the name, address or recovery key is wrong. The server answers the same
    /// for an account that doesn't exist.
    #[error("the name, address or recovery key is wrong")]
    InvalidRecovery,
    /// The attempt is unknown, already used or too old. Start the flow again. For a sign-up:
    /// it didn't begin with `SignUpStartRequest`, or that was more than 7 days ago.
    #[error("that took too long; try again")]
    AttemptExpired,
    /// Too many attempts. Trying again before then fails too.
    #[error("too many attempts; try again in {retry_after_seconds} seconds")]
    RateLimited { retry_after_seconds: u32 },
    /// Pull: the cursor is ahead of everything the server has. That happens only if the
    /// server lost the vault, or it went back to a backup. Pull again from 0.
    #[error("the server is behind this Mac; syncing starts over")]
    CursorAhead,
    /// Accounts are turned off, for example because a server secret is missing.
    #[error("accounts aren't available right now")]
    Unavailable,
    /// Sign-up, and turning on letters: the server has no room for more. That can pass.
    #[error("the server is full")]
    ServerFull,
    /// Something failed on the server.
    #[error("something went wrong on the server")]
    Internal,
    /// An error added after this version of the app. The server never sends it.
    #[serde(other)]
    #[error("the server reported an unknown error")]
    Unknown,
}

impl ApiError {
    /// The HTTP status to send with this error. The client goes by the body.
    pub fn http_status(&self) -> u16 {
        match self {
            Self::InvalidRequest => 400,
            Self::Unauthorized | Self::InvalidCredentials | Self::InvalidRecovery => 401,
            Self::IdentityTaken | Self::CursorAhead => 409,
            Self::AttemptExpired => 410,
            Self::RateLimited { .. } => 429,
            Self::Internal | Self::Unknown => 500,
            Self::Unavailable | Self::ServerFull => 503,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn json_form() {
        for (error, json) in [
            (ApiError::IdentityTaken, r#"{"error":"identity_taken"}"#),
            (
                ApiError::RateLimited {
                    retry_after_seconds: 90,
                },
                r#"{"error":"rate_limited","retry_after_seconds":90}"#,
            ),
        ] {
            assert_eq!(serde_json::to_string(&error).unwrap(), json);
            assert_eq!(serde_json::from_str::<ApiError>(json).unwrap(), error);
        }
    }

    #[test]
    fn an_error_from_a_newer_server_still_parses() {
        let error: ApiError = serde_json::from_str(r#"{"error":"new_one","detail":1}"#).unwrap();
        assert_eq!(error, ApiError::Unknown);
    }
}
