//! Account rules and API types, shared by the app and the server so that the two
//! can't drift apart. It also builds for `wasm32-unknown-unknown`.
//!
//! - [`identity`]: name and address rules, and the hash that identifies an account.
//! - [`opaque`]: the OPAQUE cipher suite, Argon2id cost and parameters.
//! - [`account`]: request and response bodies, and the route paths.
//! - [`vault`]: the same for syncing notes and folders.
//! - [`letters`]: the same for letters.
//! - [`live`]: the WebSocket that tells a Mac when there is something new.
//! - [`usage`]: how much of what an account may store and send is used.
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
//!    `ServerRegistration::start`, then `SignUpStartResponse`. For 7 days, it remembers
//!    a keyed hash of the identity, and nothing else.
//! 3. C: `ClientRegistration::finish` (runs Argon2id) gives the upload and the
//!    `export_key`. Makes the account master key and the recovery key, wraps the
//!    former with each, and wraps the vault key this Mac already has. Sends
//!    `SignUpFinishRequest`, with the recovery proof's verifier but not the proof.
//! 4. S: answers `AttemptExpired` if it doesn't remember step 2. Otherwise
//!    `ServerRegistration::finish`, then creates the account. The unique lookup id
//!    decides a race between two sign-ups; the loser gets `IdentityTaken`. Sends
//!    `SignUpFinishResponse`.
//!
//! Both steps answer `ServerFull` if there is no room for new accounts.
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
//! 2. S: `PullResponse` with the records changed since, a new cursor, whether there are
//!    more, and the id of the account's vault. A page ends at
//!    [`vault::MAX_PULL_RECORDS`] records or about [`vault::MAX_BATCH_BYTES`] bytes, but
//!    has at least one record if any changed.
//! 3. C: saves the records, the cursor and the vault's id in one transaction. Pulls again
//!    while `more`.
//!
//! The cursor is a sequence number. Each account has its own, and every write to a
//! record takes the next one in the same transaction. A vault does one transaction at a
//! time, so once a number can be seen, no lower one can still appear: a pull can't
//! skip a record that was being written meanwhile.
//!
//! A record that changes between two pages moves to the end. A client can so get it
//! twice, or get a note before the folder it is in. Only after the page without `more`
//! does it have everything, as of that page.
//!
//! **If the server lost the vault,** the account has a new one, which is empty or has what
//! other Macs have sent since. The cursor means nothing there, even if a record has that
//! number. The client sees that from the vault's id, [`vault::VaultId`]: if it isn't the one
//! it saved, or it has a cursor and no id, it pulls again from 0 and then pushes whatever
//! the server doesn't have. It keeps its records and their versions, so those that
//! several Macs have are recognized. Whoever restores a vault to an earlier state has to
//! give it a new id.
//!
//! There are two more signs, in case that was forgotten. If the server answers
//! `CursorAhead`, the client pulls again from 0. A restored vault can also have reused the
//! cursor already. When the record at that sequence still exists, the server returns its
//! ciphertext prefix as `at_cursor`. If it differs from the one saved with the cursor, start
//! over.
//! If the record was updated again, its old sequence is gone, so this check (like
//! the cursor itself) cannot detect every restore. None of this ever authorizes a deletion.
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
//! What an account can store grows with its age, so the first push of a big vault doesn't
//! fit. The client gets [`vault::Storage`] with every pull and push, sends what fits, and
//! tries the rest when the limit has grown. A push can also be `RateLimited`, by its bytes.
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
//!
//! # Letters
//!
//! `rolltop-protocol` does the cryptography and says when to call what on the Mac. This is
//! how its results travel. The requests are a `POST` to a path in [`letters::path`], with
//! the session token. All ids and keys are public, so the server can hand them out; it
//! can't check a signature, and a client must check everything it gets.
//!
//! In most answers, a refusal that the client can do something about is one of the
//! results, such as `DevicesChanged`. `InvalidRequest` means that a request breaks a rule, or
//! that the session isn't registered as a listed device where it has to be.
//!
//! ## Devices and sessions
//!
//! A device is a Mac with its own keys. It has a number from 1 to 127, which the server
//! gives out and never uses again, not even after the device is removed. The account's
//! signed device list says which devices there are.
//!
//! A session has to be registered as a device before it can publish, send or receive. At
//! most one session is a device's at any time: the last one that registered.
//!
//! - **When the session ends**, by signing out, or by a password change or reset on any Mac,
//!   its live connection closes and it can't fetch letters. The device stays on the list,
//!   because only a Mac can sign another one. So senders still write to it, and its
//!   letters and prekeys stay on the server. After signing in again, the Mac registers as
//!   the same device and gets what has been waiting. Even the Mac that changed the
//!   password has a new session, and has to register again.
//! - **When it is taken off the list**, the server deletes its prekeys and its waiting
//!   letters, ends its session and closes its connection. Only a Mac that takes itself off
//!   stays signed in. A Mac that signs out for good should do that first; otherwise letters
//!   go on waiting for it, for 90 days each.
//!
//! ## Turning on letters
//!
//! 1. C: `RegisterDeviceRequest` without a known device.
//! 2. S: `Registered`, with this Mac's number and, if another Mac has turned on letters
//!    before, the sealed letter identity and the device list. Until the number is on a list,
//!    the same session gets the same one again.
//! 3. C: opens the letter identity with the account master key, or makes one if there is
//!    none. Makes the device and its prekeys, and signs the next version of the list with
//!    itself added. Sends `PublishDevicesRequest` with its keys and, only for the
//!    account's first list, the sealed identity.
//! 4. S: stores all of it in one transaction, if the list's version is exactly one higher than
//!    the current one, or 1 if there is none. Answers `Published`. Otherwise it answers
//!    `Changed` with what the account has, and the client goes back to step 3 with that. So if
//!    two Macs are first at once, one identity wins, and the other Mac uses it too.
//!
//! If the answer is lost, the client sends the same request again.
//!
//! After every new session: `RegisterDeviceRequest` with the known device's number and
//! identity key. `Removed` means that it is off the list. The Mac then deletes its
//! device keys and starts at step 1.
//!
//! Removing a device is step 3 with a list without it, and without keys.
//!
//! ## Prekeys
//!
//! `UploadPrekeysRequest` adds one-time prekeys and says how many are left; without any, it
//! only asks. A Mac should ask when it connects and after receiving handshakes, and fill up
//! to [`letters::MAX_ONE_TIME_PREKEYS`]. Ids must keep rising.
//!
//! ## Sending
//!
//! 1. For someone new, C: `FindRecipientRequest`. S: the account id and the device list,
//!    or nothing. It doesn't say whether the account is missing or hasn't turned on
//!    letters. A client can look up 20 names an hour. For a known contact, C sends
//!    `DevicesRequest` with the account id instead. Anyone who has an account's id can write
//!    to it: it is random, and comes only from the name and address or from a letter.
//! 2. C: checks the list with `rolltop-protocol`. For the devices that need a new
//!    session, `BundlesRequest`.
//! 3. S: `Bundles`, one for each device. It hands out each one-time prekey once. If there
//!    are none, or too many were asked for lately, the bundle has the last-resort KEM prekey
//!    and no one-time prekey, and works all the same. A client can ask 12 times an hour
//!    for the same account.
//! 4. C: picks a random [`LetterId`](letters::LetterId), encrypts the letter once and its key for
//!    every device on the list, and sends `SendRequest`. It keeps the request until it has the
//!    answer.
//! 5. S: stores the body once, and queues all of the key envelopes or none.
//!    - `Accepted`: the letter is waiting for each device.
//!    - `DevicesChanged`: the recipient has another list by now, which is in the answer. The
//!      client goes back to step 2 with that, keeping the letter id.
//!    - `MailboxFull`: try again later, with the same request.
//!
//!    An account can send 100 letters a day. Each counts once, when it is accepted. After that,
//!    the answer is `RateLimited`, but a letter that was accepted before is still `Accepted`.
//!
//! **If the answer is lost,** the client sends the letter again with the same letter id, the
//! same request or a new one. The server delivers only the first that it accepted, however
//! long ago that was and whether or not it has been received since.
//!
//! `BundlesRequest` and `SendRequest` name the version of the list that the client goes by,
//! and both can answer `DevicesChanged`.
//!
//! ## The format of a letter
//!
//! | | How many | Plaintext | Encrypted with |
//! |---|---|---|---|
//! | [`LetterBody`](letters::LetterBody) | One | Length of the JSON (4 bytes, big-endian), the JSON with the letter id, the writer's name and address, the title and the Markdown, and zeros as padding | XChaCha20-Poly1305 with a random key that only this body has |
//! | [`KeyEnvelope`](letters::KeyEnvelope) | One for each device | 115 bytes that name the letter and hold that key | The Signal session with the device |
//!
//! The body is the format byte 3, a random nonce (24 bytes) and the ciphertext with its tag (16).
//! Its associated data is the format byte, `rolltop v1 letter body`, the letter id, the sender's
//! account id and the recipient's.
//!
//! The 115 bytes are the format byte 3, the letter id (16), the sender's and the recipient's
//! account ids (16 each), the sender's and the recipient's device (1 each), the key (32) and the
//! SHA-256 of the whole body as it is on the server (32).
//!
//! A client checks a letter in this order. If something is wrong up to step 6, it saves nothing,
//! also no change of the session, and doesn't acknowledge the letter:
//!
//! 1. The sender's device is on the list that their account signed, and its session decrypts the
//!    envelope.
//! 2. The format is 3. Formats 1 and 2 had the whole letter in each envelope. They are refused,
//!    also if the server still has some.
//! 3. The letter id, both accounts and both devices are the ones that the server named, and the
//!    recipient is this Mac.
//! 4. The body has the right hash.
//! 5. The key opens the body.
//! 6. One commit saves the letter, its sender and the session.
//! 7. Only then does it acknowledge the letter.
//!
//! A body that opens but isn't valid JSON for this letter id is its sender's own mistake, which
//! nothing can change. It is acknowledged and not shown.
//!
//! The server sees who writes to whom, when, to how many devices, and the padded size of the
//! body. Below 4 KB that is always the same, and above it is at most 12% more than the letter.
//!
//! A writer whose app has been changed can still give one person's Macs different letters under
//! one id, by making different keys work for one body. They then show up as two letters. That was
//! possible when each Mac got a whole letter, too.
//!
//! ## Receiving
//!
//! 1. C: `ReceiveRequest` with `after` 0, when it connects and on every
//!    [`LetterWaiting`](live::Event::LetterWaiting).
//! 2. S: the letters waiting for this device, oldest first, each with this device's envelope and
//!    the body. Who a letter is from and when it was sent are the server's word. The envelope
//!    proves the former, and nothing the latter.
//! 3. C: checks, decrypts and saves each, as above. If the sender's device isn't known,
//!    `DevicesRequest` gives the sender's list. Then `AcknowledgeRequest` for those that are saved, which
//!    deletes them from this device's queue. If the answer is lost, they come again, or the
//!    client acknowledges them again; neither does harm.
//! 4. While there are more, C repeats this with `after` set to the last id it got. Letters
//!    that it couldn't acknowledge so don't hold up the others.
//!
//! Each device acknowledges for itself. The server deletes the body with the last envelope that
//! needs it: when that is acknowledged, its device is taken off the list, or its time is over.
//!
//! A letter that hasn't been acknowledged after [`letters::LONGEST_WAIT`] is deleted. The
//! sender isn't told.
//!
//! # Usage
//!
//! For the user to see, C sends a `UsageRequest` to [`usage::PATH`] with its session token. S
//! answers `UsageResponse` with the account's storage and how many of the letters that it may
//! send in a day are used. It only looks: this counts neither as a push nor as a letter. It has
//! a rate limit of its own.
//!
//! Letters come back one after the other, and not at a certain time. So a client can't say when
//! a new day begins, only that everything is back within the period.
//!
//! # Live connection
//!
//! A Mac that is signed in keeps a WebSocket open at [`live::PATH`], with the session token in
//! `Authorization`. The server sends an [`Event`](live::Event) as JSON text when something
//! has happened. It has no content: the client asks for that with the usual requests.
//!
//! Events are hints. One can get lost with the connection, and several can stand for the same
//! news. So a client has to look for news by itself each time it has connected.
//!
//! It works for any session, with or without letters. A session has one connection, and a
//! new one closes the old with [`live::CLOSED_REPLACED`]. When the session ends, it closes
//! with [`live::CLOSED_SESSION_ENDED`]. After anything else the client connects again,
//! waiting longer each time. The client sends nothing but [`live::PING`].
//!
//! A connection can outlast its session if the server couldn't close it. It then hears that
//! something has happened, but can't ask what. So that this doesn't go on for ever, the
//! server closes a connection that has been open for a day with [`live::CLOSED_OLD`], after
//! the next event.

pub mod account;
mod bytes;
mod error;
pub mod identity;
pub mod letters;
pub mod live;
pub mod opaque;
pub mod usage;
pub mod vault;

pub use error::ApiError;
pub use identity::{Address, Field, Identity, Name, RuleError};

/// Name of this crate, for diagnostics.
pub const CRATE_NAME: &str = env!("CARGO_PKG_NAME");
