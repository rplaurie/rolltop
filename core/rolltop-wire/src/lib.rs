//! Account rules and API types, shared by the app and the server so that the two
//! can't drift apart. It also builds for `wasm32-unknown-unknown`.
//!
//! - [`identity`]: name and address rules, and the hash that identifies an account.
//! - [`opaque`]: the OPAQUE cipher suite, Argon2id cost and parameters.
//! - [`account`]: request and response bodies, and the route paths.
//! - [`ApiError`]: the body of every unsuccessful answer.
//!
//! The app uses the default features. The server uses `default-features = false`,
//! which leaves out Argon2id.
//!
//! Some choices can't change once accounts exist: normalization, the identity hash,
//! most of the OPAQUE suite, and the Argon2id cost. Their modules say why, and tests
//! pin each with fixed values.
//!
//! # Message order
//!
//! Every request is a `POST` to a path in [`account::path`]. `C` is the client and `S`
//! the server. Take the parameters from [`opaque`], which also says what to pass as the
//! credential identifier.
//!
//! In every flow with an [`AttemptId`](account::AttemptId), the server keeps the
//! attempt's state (identity or account, and `ServerLogin`) under that id. The state
//! is short-lived and works once: the server deletes it before checking the second
//! request, whatever the result.
//!
//! ## Sign-up
//!
//! 1. C: `ClientRegistration::start(password)`, then `SignUpStartRequest`.
//! 2. S: answers `IdentityTaken` if the pair has an account. Otherwise
//!    `ServerRegistration::start`, then `SignUpStartResponse`. It stores nothing.
//! 3. C: `ClientRegistration::finish` (runs Argon2id) gives the upload and the
//!    `export_key`. Makes the account master key and the recovery key, wraps the
//!    former with each, and wraps the vault key this Mac already has. Sends
//!    `SignUpFinishRequest`, with the recovery proof's verifier but not the proof.
//! 4. S: `ServerRegistration::finish`, then creates the account. The unique lookup id
//!    decides a race between two sign-ups; the loser gets `IdentityTaken`. Sends
//!    `SignUpFinishResponse`.
//!
//! If the last answer is lost, trying again gives `IdentityTaken`. The client can
//! find out whether it was its own account by signing in.
//!
//! ## Sign-in
//!
//! 1. C: `ClientLogin::start(password)`, then `SignInStartRequest`.
//! 2. S: `ServerLogin::start` with the stored registration, or with `None` if there is
//!    no such account. It answers `SignInStartResponse` either way, so the two look the
//!    same.
//! 3. C: `ClientLogin::finish` (runs Argon2id). An `InvalidLoginError` means the name,
//!    address or password is wrong, and the client stops here. Otherwise it gives the
//!    `export_key` and `SignInFinishRequest`.
//! 4. S: `ServerLogin::finish`. If that fails, `InvalidCredentials`. Otherwise
//!    `SignInFinishResponse` with a new session and the wrapped keys.
//! 5. C: unwraps the account master key with the `export_key`, then the vault key with
//!    the account master key.
//!
//! A wrong guess never reaches step 4, because the guesser learns the result in step
//! 3. So the rate limit must count step 2 as an attempt, and clear it when step 4
//! succeeds. The same goes for a password change.
//!
//! ## Sign-out
//!
//! C sends `SignOutRequest` with its session token. S ends that session and answers
//! `SignOutResponse`.
//!
//! ## Password change
//!
//! Both requests carry the session token.
//!
//! 1. C: `ClientLogin::start(current password)` and `ClientRegistration::start(new
//!    password)`, then `ChangePasswordStartRequest`.
//! 2. S: `ServerLogin::start` and `ServerRegistration::start` for the session's
//!    account, then `ChangePasswordStartResponse`.
//! 3. C: `ClientLogin::finish` gives the current `export_key`, or shows that the
//!    current password is wrong. `ClientRegistration::finish` gives the new one. This
//!    runs Argon2id twice. Unwraps the account master key with the current key, wraps
//!    it with the new one, and sends `ChangePasswordFinishRequest`.
//! 4. S: `ServerLogin::finish`. If that fails, `InvalidCredentials` and nothing
//!    changes. Otherwise, in one transaction, it replaces the registration and the
//!    wrapped key, ends every session of the account and creates a new one. Sends
//!    `ChangePasswordFinishResponse`.
//!
//! The recovery key and the vault key stay the same. If the last answer is lost, the
//! client can't tell which password is in force until it signs in with one of them.
//!
//! ## Reset with the recovery key
//!
//! 1. C: `ClientRegistration::start(new password)`, then `ResetPasswordStartRequest`
//!    with the proof derived from the recovery key.
//! 2. S: hashes the proof and compares it with the stored verifier. If it is wrong or there is no such
//!    account, `InvalidRecovery`. Otherwise `ServerRegistration::start`, then
//!    `ResetPasswordStartResponse`.
//! 3. C: unwraps the account master key with the recovery key.
//!    `ClientRegistration::finish` (runs Argon2id) gives the new `export_key`, which
//!    wraps it again. Sends `ResetPasswordFinishRequest`.
//! 4. S: in one transaction, replaces the registration and the wrapped key, ends every
//!    session of the account and creates a new one. Sends
//!    `ResetPasswordFinishResponse`.
//!
//! The recovery key stays the same and keeps working.

pub mod account;
mod bytes;
mod error;
pub mod identity;
pub mod opaque;

pub use error::ApiError;
pub use identity::{Address, Field, Identity, Name, RuleError};

/// Name of this crate, for diagnostics.
pub const CRATE_NAME: &str = env!("CARGO_PKG_NAME");
