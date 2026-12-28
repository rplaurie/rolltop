//! Account rules and API types, shared by the app and the server so that the two
//! can't drift apart. It also builds for `wasm32-unknown-unknown`.
//!
//! - [`identity`]: name and address rules, and the hash that identifies an account.
//! - [`opaque`]: the OPAQUE cipher suite, Argon2id cost and parameters.
//! - [`account`]: request and response bodies, and the route paths.
//! - [`vault`]: the same for syncing notes and folders.
//! - [`ApiError`]: the body of every unsuccessful answer.
//!
//! The app uses the default features. The server uses `default-features = false`,
//! which leaves out Argon2id.
//!
//! Some choices can't change once accounts exist: normalization, the identity hash,
//! most of the OPAQUE suite, and the Argon2id cost. Their modules say why, and tests
//! pin each with fixed values.
//!
//! # Accounts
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
//!
//! # Sync
//!
//! The server keeps the latest version of each of an account's records: its id, its
//! version, whether it is deleted, and the ciphertext exactly as the vault stores it. It
//! can't read a record or check what is in it. The requests are a `POST` to a path in
//! [`vault::path`], with the session token. That token decides whose records they work
//! on; a record id that another account uses too is simply a different record.
//!
//! ## Versions
//!
//! A record is sealed with its version, so it opens only as the version it was sealed
//! as. The client therefore picks the number, and the server stores it as it is. The
//! vault adds one with every save, so there can be several between two syncs: any number
//! above the one it was edited from is valid, up to [`vault::MAX_VERSION`].
//!
//! On the server a record's version only ever goes up. A client should ignore a pulled
//! record whose version isn't above the last one it got from the server for that id.
//!
//! ## Pull
//!
//! 1. C: `PullRequest` with the cursor it saved last, or 0.
//! 2. S: `PullResponse` with the records changed since, a new cursor, and whether there
//!    are more. A page ends at [`vault::MAX_PULL_RECORDS`] records or about
//!    [`vault::MAX_BATCH_BYTES`] bytes, but has at least one record if any changed.
//! 3. C: saves the records and the cursor in one transaction. Pulls again while `more`.
//!
//! The cursor is a sequence number. Each account has its own, and every write to a
//! record takes the next one in the same transaction. The database does one transaction
//! at a time, so once a number can be seen, no lower one can still appear: a pull can't
//! skip a record that was being written meanwhile.
//!
//! A record that changes between two pages moves to the end. A client can so get it
//! twice, or get a note before the folder it is in. Only after the page without `more`
//! does it have everything, as of that page.
//!
//! If the server answers `CursorAhead`, its database went back to a backup. The client
//! pulls again from 0.
//!
//! ## Push
//!
//! 1. C: `PushRequest` with new versions of records. Each names the server's version it
//!    was edited from. [`vault::PushRequest::is_valid`] has the limits.
//! 2. S: `PushResponse` with one result per record. A refused record doesn't stop the
//!    others.
//!    - `Accepted`: it is stored.
//!    - `Stale`: the server's version is another one, so someone else changed the record
//!      first. Nothing changed. The client pulls, settles the conflict, and pushes the
//!      outcome as a version above the server's.
//!    - `StorageFull`: see [`vault::Storage`]. Nothing changed. Deleting records always
//!      works, and makes room.
//!
//! **If the answer is lost,** the client sends exactly the same push again: the same
//! versions and the same ciphertext, not sealed anew. What the server already stored is
//! `Accepted` with its first sequence number, and doesn't count as another change. So the
//! client must keep what it sends until it has the answer, also when the user goes on
//! editing. If another Mac has changed the record further in the meantime, the answer is
//! `Stale`, although the first push did arrive.
//!
//! **A client's own changes** come back in its next pull, which does no harm. It can
//! avoid that: if the accepted sequence numbers are exactly the ones that follow its
//! cursor, nobody else changed anything in between, and it can move the cursor to the
//! last of them.
//!
//! ## Deletion
//!
//! Deleting a record is pushing a last version with `deleted` set and a short
//! ciphertext, which replaces the contents. This marker comes with a pull like any other
//! change. A Mac that was offline and still has the record either pulls the marker
//! first, or pushes its own edit and gets `Stale`: the record can't come back by
//! accident. It can on purpose, with a version edited from the marker's.
//!
//! The server keeps markers for as long as the account exists. If it dropped them after
//! some time, a Mac that was offline for longer would never learn of the deletion. They
//! are small, and count towards the account's storage.
//!
//! The ciphertext of a marker must itself say that the record is deleted, and a client
//! goes by that and not by the flag. The server can't make one, so it can't delete
//! anyone's notes.
//!
//! A record that was made and deleted between two syncs needs no push. If the client
//! can't tell whether the server has it, it repeats the first push before deleting it.

pub mod account;
mod bytes;
mod error;
pub mod identity;
pub mod opaque;
pub mod vault;

pub use error::ApiError;
pub use identity::{Address, Field, Identity, Name, RuleError};

/// Name of this crate, for diagnostics.
pub const CRATE_NAME: &str = env!("CARGO_PKG_NAME");
