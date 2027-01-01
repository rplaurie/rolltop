//! Accounts, for Swift.
//!
//! The `async` methods do their work on a thread of their own, so Swift can call them
//! from the main thread. Swift keeps the [`AccountSession`] in the Keychain; Rust never
//! touches the Keychain, and logs nothing.

use std::sync::{Arc, Mutex, PoisonError};
use std::thread;

use futures_channel::oneshot;
use rolltop_client as core;
use rolltop_crypto::{AccountMasterKey, RecoveryKey, RecoveryKeyError};
use rolltop_letters::{is_identity_of, tidy_address};
use rolltop_wire::account::{AccountId, Session, SessionToken};
use rolltop_wire::{Address, ApiError, Field as AccountField, Identity, Name, RuleError};
use zeroize::Zeroizing;

use crate::vault::vault_key;

/// One of the two fields that say who an account belongs to.
#[uniffi::remote(Enum)]
pub enum AccountField {
    Name,
    Address,
}

/// Why something with an account failed. Except for `Unconfirmed`, nothing was created
/// or changed.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error, uniffi::Error)]
pub enum AccountError {
    /// Lengths don't count spaces and invisible characters.
    #[error("the {field} needs at least {min} characters")]
    TooShort { field: AccountField, min: u32 },
    #[error("the {field} can have at most {max} characters")]
    TooLong { field: AccountField, max: u32 },
    #[error("the {field} contains a character that can't be used")]
    UnsupportedCharacter { field: AccountField },
    /// Only for a password that is being set. "é" counts as one character, however it was
    /// typed.
    #[error("a new password needs at least {min} characters")]
    PasswordTooShort { min: u32 },
    /// A recovery key has 24 words.
    #[error("the recovery key has {count} words")]
    RecoveryKeyWordCount { count: u32 },
    /// Counted from 1.
    #[error("word {position} isn't a recovery key word")]
    RecoveryKeyUnknownWord { position: u32 },
    /// Every word exists, but some are mistaken or out of place.
    #[error("the recovery key's words don't belong together")]
    RecoveryKeyMistyped,

    /// Sign-up: the name and address already have an account.
    #[error("the name and address already have an account")]
    IdentityTaken,
    /// Finishing a sign-up: someone else took the name and address while the user was
    /// saving the recovery key. No account was created and that key is worthless.
    #[error("someone else has just taken the name and address")]
    TakenMeanwhile,
    /// The sign-up was cancelled or is already finished.
    #[error("the sign-up is over")]
    SignUpOver,
    /// The name, address or password is wrong, or there is no such account. For a
    /// password change: the current password is wrong.
    #[error("the name, address or password is wrong")]
    WrongPassword,
    /// The name, address or recovery key is wrong, or there is no such account.
    #[error("the name, address or recovery key is wrong")]
    WrongRecoveryKey,
    /// The user must sign in again: another Mac changed the password, for example.
    #[error("the session has ended")]
    SessionEnded,
    #[error("too many attempts; wait {retry_after_seconds} seconds")]
    RateLimited { retry_after_seconds: u32 },

    /// The server couldn't be reached or stopped answering.
    #[error("the server can't be reached: {message}")]
    Connection { message: String },
    /// The connection failed when it may already have worked: the account may exist, or
    /// the password may be the new one. Finishing the sign-up again or signing in
    /// settles it.
    #[error("the connection was lost before the server confirmed")]
    Unconfirmed,
    /// The server has a problem, or has turned accounts off.
    #[error("accounts aren't available right now")]
    Unavailable,
    /// The server has no room for new accounts.
    #[error("the server is full")]
    ServerFull,
    /// The server's answer made no sense, perhaps because this app is too old.
    #[error("the server gave an unexpected answer")]
    UnexpectedAnswer,
    /// The server's address isn't `https://host`.
    #[error("the server's address can't be used")]
    InvalidServer,
    /// The vault key isn't 32 bytes long, or the session is malformed.
    #[error("a stored key or session is malformed")]
    Malformed,
}

/// Lengths of text fit easily.
fn small(number: usize) -> u32 {
    u32::try_from(number).unwrap_or(u32::MAX)
}

impl From<core::Error> for AccountError {
    fn from(error: core::Error) -> Self {
        use core::Error as E;
        match error {
            E::Rule(error) => error.into(),
            E::PasswordTooShort { min, .. } => Self::PasswordTooShort { min: small(min) },
            E::RecoveryKey(error) => error.into(),
            E::Api(error) => match error {
                ApiError::IdentityTaken => Self::IdentityTaken,
                ApiError::InvalidCredentials => Self::WrongPassword,
                ApiError::InvalidRecovery => Self::WrongRecoveryKey,
                ApiError::Unauthorized => Self::SessionEnded,
                ApiError::RateLimited {
                    retry_after_seconds,
                } => Self::RateLimited {
                    retry_after_seconds,
                },
                // An attempt lasts minutes, and a sign-up a week, so only a very slow
                // connection gets here.
                ApiError::AttemptExpired => Self::Connection {
                    message: error.to_string(),
                },
                ApiError::Unavailable | ApiError::Internal => Self::Unavailable,
                ApiError::ServerFull => Self::ServerFull,
                // The last is about records, not accounts.
                ApiError::InvalidRequest | ApiError::Unknown | ApiError::CursorAhead => {
                    Self::UnexpectedAnswer
                }
            },
            E::TakenMeanwhile => Self::TakenMeanwhile,
            E::Connection(message) => Self::Connection { message },
            E::Unconfirmed => Self::Unconfirmed,
            E::UnexpectedAnswer => Self::UnexpectedAnswer,
            E::InvalidServer => Self::InvalidServer,
        }
    }
}

impl From<RuleError> for AccountError {
    fn from(error: RuleError) -> Self {
        match error {
            RuleError::TooShort { field, min, .. } => Self::TooShort {
                field,
                min: small(min),
            },
            RuleError::TooLong { field, max, .. } => Self::TooLong {
                field,
                max: small(max),
            },
            RuleError::UnsupportedCharacter { field, .. } => Self::UnsupportedCharacter { field },
        }
    }
}

impl From<RecoveryKeyError> for AccountError {
    fn from(error: RecoveryKeyError) -> Self {
        match error {
            RecoveryKeyError::WordCount(count) => Self::RecoveryKeyWordCount {
                count: small(count),
            },
            RecoveryKeyError::UnknownWord(position) => Self::RecoveryKeyUnknownWord {
                position: small(position),
            },
            RecoveryKeyError::Checksum => Self::RecoveryKeyMistyped,
        }
    }
}

type Result<T, E = AccountError> = std::result::Result<T, E>;

/// A signed-in account. All of it is secret: keep it in the Keychain and don't log it.
#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct AccountSession {
    /// The name as the user typed it, without spaces around it.
    pub name: String,
    pub account_id: String,
    /// What the server knows the name and address by.
    pub identity: String,
    pub token: String,
    /// The user's address, for their letters: see `session_with_address`. Nil if they signed in
    /// with a version of the app that didn't keep it. Only those they write to ever get it.
    #[uniffi(default = None)]
    pub address: Option<String>,
}

/// Adds the address that the user has typed to a session without one. Nil if it isn't the
/// account's. It asks no server, and is fast.
#[uniffi::export]
pub fn session_with_address(session: AccountSession, address: String) -> Option<AccountSession> {
    if address.len() > MAX_TYPED_ADDRESS {
        return None;
    }
    let identity = Identity::from_text(&session.identity)?;
    let address = tidy_address(&address);
    is_identity_of(&identity, &session.name, &address).then_some(AccountSession {
        address: Some(address),
        ..session
    })
}

/// Far more than an address can have, also with spaces and invisible characters. In bytes.
const MAX_TYPED_ADDRESS: usize = 16 * 1024;

/// The result of signing in or resetting the password.
#[derive(Clone, uniffi::Record)]
pub struct SignedIn {
    pub session: AccountSession,
    /// The key that all of the account's notes are encrypted with. Move the vault on
    /// this Mac to it before keeping the session.
    pub vault_key: Vec<u8>,
}

/// Who is signing up or in.
struct Person {
    name: String,
    identity: Identity,
    address: Option<String>,
}

impl Person {
    fn new(name: &str, address: &str) -> Result<Self> {
        Ok(Self {
            identity: Identity::of(&Name::new(name)?, &Address::new(address)?),
            name: name.trim().to_owned(),
            address: Some(tidy_address(address)),
        })
    }

    fn session(&self, session: &Session) -> AccountSession {
        AccountSession {
            name: self.name.clone(),
            account_id: session.account_id.to_text(),
            identity: self.identity.to_text(),
            token: session.token.to_text(),
            address: self.address.clone(),
        }
    }

    fn signed_in(&self, signed_in: &core::SignedIn) -> SignedIn {
        SignedIn {
            session: self.session(&signed_in.session),
            vault_key: signed_in.vault_key.as_bytes().to_vec(),
        }
    }
}

pub(crate) fn token_of(session: &AccountSession) -> Result<SessionToken> {
    SessionToken::from_text(&session.token).ok_or(AccountError::Malformed)
}

/// Runs `work` on a new thread. It goes on to the end even if Swift stops waiting.
pub(crate) async fn in_background<T: Send + 'static>(
    work: impl FnOnce() -> T + Send + 'static,
) -> T {
    let (sender, receiver) = oneshot::channel();
    thread::spawn(move || {
        let _ = sender.send(work());
    });
    receiver.await.expect("the thread doesn't panic")
}

/// Fewest characters in a new password.
#[uniffi::export]
pub fn new_password_min_chars() -> u32 {
    small(core::NEW_PASSWORD_MIN_CHARS)
}

/// The master key of the account that was signed in to last, in memory only. It is here from
/// when the password was typed until letters are turned on, which needs it once per Mac.
/// Without it, the user would have to type the password again right away.
#[derive(Default)]
pub(crate) struct MasterKeySlot(Mutex<Option<(AccountId, AccountMasterKey)>>);

impl MasterKeySlot {
    pub fn set(&self, account: AccountId, key: AccountMasterKey) {
        *self.0.lock().unwrap_or_else(PoisonError::into_inner) = Some((account, key));
    }

    pub fn get(&self, account: &AccountId) -> Option<AccountMasterKey> {
        let slot = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let (owner, key) = slot.as_ref()?;
        (owner == account).then(|| key.clone())
    }

    /// Forgets the key of `account`. Somebody else may have signed in since, whose key stays.
    pub fn clear_for(&self, account: &AccountId) {
        let mut slot = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        if slot.as_ref().is_some_and(|(owner, _)| owner == account) {
            *slot = None;
        }
    }

    pub fn clear(&self) {
        *self.0.lock().unwrap_or_else(PoisonError::into_inner) = None;
    }
}

/// Creates and signs in to accounts.
#[derive(uniffi::Object)]
pub struct AccountClient {
    pub(crate) client: Arc<core::Client>,
    pub(crate) master_key: Arc<MasterKeySlot>,
}

#[uniffi::export]
impl AccountClient {
    /// Uses Rolltop's server.
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Self::with_server(core::DEFAULT_SERVER.to_owned()).expect("the address is valid")
    }

    /// Uses a server for tests. It needs HTTPS, unless it is on this Mac.
    #[uniffi::constructor]
    pub fn with_server(url: String) -> Result<Arc<Self>> {
        Ok(Arc::new(Self {
            client: Arc::new(core::Client::new(&url)?),
            master_key: Arc::default(),
        }))
    }

    /// The first half of signing up: checks that the name and address are free and makes
    /// the recovery key. Creates nothing yet. `vault_key` is the key of the notes on
    /// this Mac, which stay as they are.
    pub async fn prepare_sign_up(
        &self,
        name: String,
        address: String,
        password: String,
        vault_key: Vec<u8>,
    ) -> Result<Arc<PendingSignUp>> {
        let password = Zeroizing::new(password);
        let vault_key = self::vault_key(vault_key).map_err(|_| AccountError::Malformed)?;
        let client = self.client.clone();
        let master_key = self.master_key.clone();
        in_background(move || {
            let person = Person::new(&name, &address)?;
            let pending = client.prepare_sign_up(
                person.identity.clone(),
                core::NewPassword::new(&password)?,
                &vault_key,
            )?;
            Ok(Arc::new(PendingSignUp {
                client,
                master_key,
                person,
                pending: Mutex::new(Some(Arc::new(pending))),
            }))
        })
        .await
    }

    pub async fn sign_in(
        &self,
        name: String,
        address: String,
        password: String,
    ) -> Result<SignedIn> {
        let password = Zeroizing::new(password);
        let client = self.client.clone();
        let master_key = self.master_key.clone();
        in_background(move || {
            let person = Person::new(&name, &address)?;
            let result = client.sign_in(&person.identity, &core::Password::new(&password))?;
            let signed_in = person.signed_in(&result);
            master_key.set(result.session.account_id, result.master_key);
            Ok(signed_in)
        })
        .await
    }

    /// Ends the session on the server. Forget the session whatever this returns: without
    /// its token, nobody can use it.
    pub async fn sign_out(&self, session: AccountSession) -> Result<()> {
        self.master_key.clear();
        let client = self.client.clone();
        in_background(move || Ok(client.sign_out(&token_of(&session)?)?)).await
    }

    /// Checks the password of the signed-in account with the server, and returns the key of
    /// the account's notes. The session stays as it is.
    pub async fn check_password(
        &self,
        session: AccountSession,
        password: String,
    ) -> Result<Vec<u8>> {
        let password = Zeroizing::new(password);
        let client = self.client.clone();
        in_background(move || {
            let identity = Identity::from_text(&session.identity).ok_or(AccountError::Malformed)?;
            let (account, key) = client.vault_key(&identity, &core::Password::new(&password))?;
            // The name and address belong to another account by now.
            if account.to_text() != session.account_id {
                return Err(AccountError::SessionEnded);
            }
            Ok(key.as_bytes().to_vec())
        })
        .await
    }

    /// Forgets the account's master key, which is in memory after signing in until letters
    /// are turned on. Call this when the app locks.
    pub fn forget_master_key(&self) {
        self.master_key.clear();
    }

    /// Returns the session to keep instead of the old one. Signs out the user's other
    /// Macs.
    pub async fn change_password(
        &self,
        session: AccountSession,
        current: String,
        new: String,
    ) -> Result<AccountSession> {
        let (current, new) = (Zeroizing::new(current), Zeroizing::new(new));
        let client = self.client.clone();
        in_background(move || {
            let person = Person {
                identity: Identity::from_text(&session.identity).ok_or(AccountError::Malformed)?,
                name: session.name.clone(),
                address: session.address.clone(),
            };
            let changed = client.change_password(
                &person.identity,
                &token_of(&session)?,
                &core::Password::new(&current),
                &core::NewPassword::new(&new)?,
            )?;
            Ok(person.session(&changed))
        })
        .await
    }

    /// Sets a new password with the 24 words and signs in. Signs out the user's other
    /// Macs. The recovery key keeps working.
    pub async fn reset_password(
        &self,
        name: String,
        address: String,
        recovery_key: String,
        new_password: String,
    ) -> Result<SignedIn> {
        let (recovery_key, new) = (Zeroizing::new(recovery_key), Zeroizing::new(new_password));
        let client = self.client.clone();
        let master_key = self.master_key.clone();
        in_background(move || {
            let person = Person::new(&name, &address)?;
            let recovery_key = RecoveryKey::parse(&recovery_key)?;
            let new = core::NewPassword::new(&new)?;
            let result = client.reset_password(&person.identity, &recovery_key, &new)?;
            let signed_in = person.signed_in(&result);
            master_key.set(result.session.account_id, result.master_key);
            Ok(signed_in)
        })
        .await
    }
}

/// A sign-up whose account doesn't exist yet. It holds the password and the new keys, in
/// memory only, and wipes them once it is finished, cancelled or released.
#[derive(uniffi::Object)]
pub struct PendingSignUp {
    client: Arc<core::Client>,
    master_key: Arc<MasterKeySlot>,
    person: Person,
    /// `None` once it is over.
    pending: Mutex<Option<Arc<core::PendingSignUp>>>,
}

impl PendingSignUp {
    fn pending(&self) -> Result<Arc<core::PendingSignUp>> {
        let pending = self.pending.lock().unwrap_or_else(PoisonError::into_inner);
        pending.clone().ok_or(AccountError::SignUpOver)
    }
}

#[uniffi::export]
impl PendingSignUp {
    /// The 24 words, with spaces between them. The user must save them before `finish`,
    /// because nobody can ever show them again.
    pub fn recovery_key(&self) -> Result<String> {
        Ok(self.pending()?.recovery_phrase().to_string())
    }

    /// Creates the account. There is no time limit. If the connection fails, this tries
    /// again for up to a minute.
    ///
    /// It can be called again after any error but `TakenMeanwhile`. After `Unconfirmed`
    /// the user can also sign in later, with the same name, address and password.
    pub async fn finish(&self) -> Result<AccountSession> {
        let pending = self.pending()?;
        let client = self.client.clone();
        let master_key = self.master_key.clone();
        let result = in_background(move || {
            let session = pending.finish(&client)?;
            master_key.set(session.account_id.clone(), pending.master_key().clone());
            Ok(session)
        })
        .await;
        if matches!(result, Ok(_) | Err(AccountError::TakenMeanwhile)) {
            self.cancel();
        }
        Ok(self.person.session(&result?))
    }

    /// Forgets the password and the keys.
    pub fn cancel(&self) {
        *self.pending.lock().unwrap_or_else(PoisonError::into_inner) = None;
    }
}

#[cfg(test)]
mod tests {
    use futures_executor::block_on;

    use super::*;

    #[test]
    fn a_session_gets_only_the_accounts_address() {
        let old = Person::new(" Ada Lovelace ", "12 St James's Square, London").unwrap();
        let old = AccountSession {
            name: old.name,
            account_id: "id".into(),
            identity: old.identity.to_text(),
            token: "A".repeat(43),
            address: None,
        };
        let add = |typed: &str| session_with_address(old.clone(), typed.into());
        // What the account was made with, as far as the server can tell.
        for (typed, kept) in [
            (
                "12 st james's square, LONDON",
                "12 st james's square, LONDON",
            ),
            (
                "\n 12 St  James's\u{200B} Square,\r\n\n\u{202E}London ",
                "12 St James's Square,\nLondon",
            ),
        ] {
            let expected = AccountSession {
                address: Some(kept.into()),
                ..old.clone()
            };
            assert!(add(typed) == Some(expected), "{typed}");
        }
        for wrong in [
            "",
            "London",
            "12 St James's Square London",
            "13 St James's Square, London",
            &format!("12 St James's Square, London{}", " ".repeat(20_000)),
        ] {
            assert!(add(wrong).is_none(), "{wrong:.40}");
        }

        // Signing up or in gives the same.
        let person = Person::new("Ada Lovelace", "12 St James's \n\n Square, London").unwrap();
        let address = person.address.as_deref();
        assert_eq!(address, Some("12 St James's\nSquare, London"));
        assert!(add(address.unwrap()).is_some());
    }

    /// Every address is refused or unreachable, so nothing leaves this Mac.
    #[test]
    fn mistakes_are_found_without_a_server() {
        assert!(matches!(
            AccountClient::with_server("http://example.com".into()),
            Err(AccountError::InvalidServer)
        ));
        let client = AccountClient::with_server("http://127.0.0.1:1".into()).unwrap();
        let address = "12 St James's Square";
        let sign_in = |name: &str, address: &str| {
            block_on(client.sign_in(name.into(), address.into(), "password".into())).err()
        };
        assert_eq!(
            sign_in(" A d a ", address),
            Some(AccountError::TooShort {
                field: AccountField::Name,
                min: 4
            })
        );
        assert_eq!(
            sign_in("Ada Lovelace", "London\0"),
            Some(AccountError::UnsupportedCharacter {
                field: AccountField::Address
            })
        );
        assert!(matches!(
            sign_in("Ada Lovelace", address),
            Some(AccountError::Connection { .. })
        ));

        // Only a new password has a minimum length.
        let too_short = Some(AccountError::PasswordTooShort { min: 10 });
        let name = "Ada Lovelace";
        let sign_up =
            client.prepare_sign_up(name.into(), address.into(), "123456789".into(), vec![1; 32]);
        assert_eq!(block_on(sign_up).err(), too_short);
        let session = AccountSession {
            name: name.into(),
            account_id: "id".into(),
            identity: Identity::of(&Name::new(name).unwrap(), &Address::new(address).unwrap())
                .to_text(),
            token: "A".repeat(43),
            address: None,
        };
        let change = |new: &str| {
            block_on(client.change_password(session.clone(), "old".into(), new.into())).err()
        };
        assert_eq!(change("123456789"), too_short);
        assert!(matches!(
            change("1234567890"),
            Some(AccountError::Connection { .. })
        ));

        let reset = |words: &str| {
            let new = "123456789".into();
            block_on(client.reset_password(name.into(), address.into(), words.into(), new)).err()
        };
        assert_eq!(reset(&("abandon ".repeat(23) + "art")), too_short);
        let almost = "abandon ".repeat(23);
        assert_eq!(
            reset(&almost),
            Some(AccountError::RecoveryKeyWordCount { count: 23 })
        );
        assert_eq!(
            reset(&(almost.clone() + "arrt")),
            Some(AccountError::RecoveryKeyUnknownWord { position: 24 })
        );
        assert_eq!(
            reset(&(almost + "zoo")),
            Some(AccountError::RecoveryKeyMistyped)
        );
    }
}
