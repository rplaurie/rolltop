//! The app's side of accounts, and the requests for syncing and letters. [`Client`] has a
//! method for each account flow that the `rolltop_wire` documentation describes, and
//! [`SignedInServer`] makes the requests of [`sync`] and [`letters`]. [`Live`] hears from the
//! server when there is something to sync or to receive.
//!
//! Every other method blocks: it waits for the network, and one that takes a password also
//! runs Argon2id, about half a second and 256 MiB each time. `rolltop-ffi` runs them on
//! threads of their own.
//!
//! # When an answer is lost
//!
//! A request can reach the server while its answer doesn't reach the app. Before a
//! method fails for that reason, it finds out what happened, so its error always says
//! where the user stands:
//!
//! - [`Error::Unconfirmed`]: the account may have been created, or the password changed.
//!   Nothing could be found out, because the server still doesn't answer.
//! - Any other error: nothing was created or changed.
//!
//! A sign-up keeps its keys until it is over, so [`PendingSignUp::finish`] can be
//! called again. The server has no way to replace a recovery key, so the user must have
//! it before the account exists. That is why sign-up has two steps.

pub mod letters;
mod live;
pub mod lock;
mod password;
pub mod sync;
mod tls;
mod transport;

use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::{Duration, Instant};

use rolltop_crypto::{
    AccountMasterKey, CryptoError, RecordKey as VaultKey, RecoveryKey, RecoveryKeyError,
};
use rolltop_wire::account::*;
use rolltop_wire::opaque::*;
use rolltop_wire::usage::{self, UsageRequest, UsageResponse};
use rolltop_wire::{ApiError, Identity, RuleError};
use zeroize::Zeroizing;

pub use live::{Live, LiveUpdate, News};
pub use password::{NEW_PASSWORD_MIN_CHARS, NewPassword, Password};
use transport::Transport;

/// The address of Rolltop's server.
pub const DEFAULT_SERVER: &str = "https://rolltop.dev";

/// How long to wait before each try at creating the account.
const SIGN_UP_TRIES: [Duration; 3] = [
    Duration::ZERO,
    Duration::from_secs(1),
    Duration::from_secs(3),
];
/// No new try starts after this long.
const SIGN_UP_DEADLINE: Duration = Duration::from_secs(30);

pub type Result<T, E = Error> = std::result::Result<T, E>;

/// Why a flow failed. The [crate docs](self) say what that means for the account.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum Error {
    /// The name or address can't be used.
    #[error(transparent)]
    Rule(#[from] RuleError),
    /// Only for a password that is being set. Lengths are those after NFC.
    #[error("a new password needs at least {min} characters and has {actual}")]
    PasswordTooShort { min: usize, actual: usize },
    /// The typed words aren't a recovery key.
    #[error(transparent)]
    RecoveryKey(#[from] RecoveryKeyError),
    /// What the server answered. A wrong password is `InvalidCredentials`, although the
    /// app usually finds that out by itself.
    #[error(transparent)]
    Api(ApiError),
    /// The name and address were free when the sign-up began, but someone else has them
    /// now. No account was created, and the sign-up's recovery key opens nothing.
    #[error("someone else has just signed up with that name and address")]
    TakenMeanwhile,
    /// No answer, or only a part of one.
    #[error("the server can't be reached: {0}")]
    Connection(String),
    /// The server may have done what was asked, but its answer got lost.
    #[error("the connection was lost before the server confirmed")]
    Unconfirmed,
    /// The answer isn't one that Rolltop's server gives.
    #[error("the server gave an unexpected answer")]
    UnexpectedAnswer,
    /// The server's address isn't `https://host`, or `http://` with this Mac as the host.
    #[error("the server's address can't be used")]
    InvalidServer,
}

impl From<CryptoError> for Error {
    /// The keys that the server sent don't open, although the password is right.
    fn from(_: CryptoError) -> Self {
        Self::UnexpectedAnswer
    }
}

impl Error {
    /// Whether the server may have carried out the request that failed like this.
    fn leaves_doubt(&self) -> bool {
        matches!(
            self,
            Self::Connection(_)
                | Self::UnexpectedAnswer
                | Self::Api(ApiError::Internal | ApiError::Unknown)
        )
    }
}

/// What the app has after signing in or resetting the password.
#[derive(Debug)]
pub struct SignedIn {
    pub session: Session,
    /// The key of the account's notes. The notes on this Mac must move to it.
    pub vault_key: VaultKey,
    /// Opens the account's letter identity. Don't keep it on disk.
    pub master_key: AccountMasterKey,
}

/// Talks to the server.
pub struct Client(Transport);

impl Client {
    /// A client for the server at `server`, normally [`DEFAULT_SERVER`]. Contacts nobody
    /// yet.
    pub fn new(server: &str) -> Result<Self> {
        Transport::new(server).map(Self)
    }

    /// Checks that the identity is free and makes the account's keys. The account
    /// doesn't exist until [`PendingSignUp::finish`], which the user should only reach
    /// with the recovery key saved. The server keeps nothing in between, so there is no
    /// time limit.
    ///
    /// The account gets `vault_key`, the key of the notes on this Mac, so those stay as
    /// they are.
    pub fn prepare_sign_up(
        &self,
        identity: Identity,
        password: NewPassword,
        vault_key: &VaultKey,
    ) -> Result<PendingSignUp> {
        let password = password.into_password();
        let (state, registration_request) = start_registration(&password)?;
        let request = SignUpStartRequest {
            identity: identity.clone(),
            registration_request,
        };
        let answer: SignUpStartResponse = self.post(path::SIGN_UP_START, &request)?;
        let master_key = AccountMasterKey::generate();
        let recovery_key = RecoveryKey::generate();
        let (registration_upload, amk_wrapped_by_password) =
            register(state, &password, answer.registration_response, &master_key)?;
        let request = SignUpFinishRequest {
            identity,
            registration_upload,
            amk_wrapped_by_password,
            amk_wrapped_by_recovery_key: wrapped(master_key.wrap_with_recovery_key(&recovery_key)),
            recovery_verifier: RecoveryVerifier::new(recovery_key.proof().verifier().to_vec())
                .expect("a verifier has an allowed length"),
            wrapped_vault_key: wrapped(master_key.wrap_vault_key(vault_key)),
        };
        Ok(PendingSignUp {
            password,
            master_key,
            recovery_key,
            request,
            in_doubt: AtomicBool::new(false),
        })
    }

    pub fn sign_in(&self, identity: &Identity, password: &Password) -> Result<SignedIn> {
        let (answer, master_key) = self.open_account(identity, password)?;
        Ok(SignedIn {
            vault_key: master_key.unwrap_vault_key(answer.wrapped_vault_key.as_bytes())?,
            session: answer.session,
            master_key,
        })
    }

    /// Asks the server for the account's master key, for a Mac that is signed in and doesn't
    /// have it at hand. Returns whose it is, too. A wrong password is `InvalidCredentials`.
    pub fn master_key(
        &self,
        identity: &Identity,
        password: &Password,
    ) -> Result<(AccountId, AccountMasterKey)> {
        let (answer, master_key) = self.open_account(identity, password)?;
        // This signed in once more. Nobody needs that session, and leaving it does no harm.
        let _ = self.sign_out(&answer.session.token);
        Ok((answer.session.account_id, master_key))
    }

    /// Asks the server for the key of the account's notes, for a Mac that is signed in. That
    /// also checks the password. Returns whose it is, too. A wrong password is
    /// `InvalidCredentials`.
    pub fn vault_key(
        &self,
        identity: &Identity,
        password: &Password,
    ) -> Result<(AccountId, VaultKey)> {
        let signed_in = self.sign_in(identity, password)?;
        // As in `master_key`.
        let _ = self.sign_out(&signed_in.session.token);
        Ok((signed_in.session.account_id, signed_in.vault_key))
    }

    /// Ends the session. It is no error if the server had already ended it.
    pub fn sign_out(&self, token: &SessionToken) -> Result<()> {
        match self
            .0
            .post::<SignOutResponse>(path::SIGN_OUT, Some(token), &SignOutRequest {})
        {
            Ok(_) | Err(Error::Api(ApiError::Unauthorized)) => Ok(()),
            Err(error) => Err(error),
        }
    }

    /// How much of what the account may store and send is used. An older server doesn't know
    /// this request, and then it is [`Error::UnexpectedAnswer`].
    pub fn usage(&self, token: &SessionToken) -> Result<UsageResponse> {
        self.0.post(usage::PATH, Some(token), &UsageRequest {})
    }

    /// Ends every session of the account and returns a new one. The recovery key and the
    /// vault key stay the same. A wrong `current` password is `InvalidCredentials`.
    pub fn change_password(
        &self,
        identity: &Identity,
        token: &SessionToken,
        current: &Password,
        new: &NewPassword,
    ) -> Result<Session> {
        let (login, credential_request) = start_login(current)?;
        let (registration, registration_request) = start_registration(new)?;
        let request = ChangePasswordStartRequest {
            credential_request,
            registration_request,
        };
        let answer: ChangePasswordStartResponse =
            self.0
                .post(path::CHANGE_PASSWORD_START, Some(token), &request)?;
        let (credential_finalization, export_key) =
            prove(login, current, answer.credential_response)?;
        let master_key = AccountMasterKey::unwrap_with_password(
            &export_key,
            answer.amk_wrapped_by_password.as_bytes(),
        )?;
        let (registration_upload, amk_wrapped_by_password) =
            register(registration, new, answer.registration_response, &master_key)?;
        let request = ChangePasswordFinishRequest {
            attempt: answer.attempt,
            credential_finalization,
            registration_upload,
            amk_wrapped_by_password,
        };
        self.0
            .post(path::CHANGE_PASSWORD_FINISH, Some(token), &request)
            .map(|answer: ChangePasswordFinishResponse| answer.session)
            .or_else(|error| {
                self.after_new_password(error, identity, new)
                    .map(|signed_in| signed_in.session)
            })
    }

    /// Sets a new password with the recovery key, which keeps working. Ends every
    /// session of the account and signs in.
    pub fn reset_password(
        &self,
        identity: &Identity,
        recovery_key: &RecoveryKey,
        new: &NewPassword,
    ) -> Result<SignedIn> {
        let (state, registration_request) = start_registration(new)?;
        let request = ResetPasswordStartRequest {
            identity: identity.clone(),
            recovery_proof: RecoveryProof::new(recovery_key.proof().as_bytes().to_vec())
                .expect("a proof has an allowed length"),
            registration_request,
        };
        let answer: ResetPasswordStartResponse = self.post(path::RESET_PASSWORD_START, &request)?;
        let master_key = AccountMasterKey::unwrap_with_recovery_key(
            recovery_key,
            answer.amk_wrapped_by_recovery_key.as_bytes(),
        )?;
        let (registration_upload, amk_wrapped_by_password) =
            register(state, new, answer.registration_response, &master_key)?;
        let request = ResetPasswordFinishRequest {
            attempt: answer.attempt,
            registration_upload,
            amk_wrapped_by_password,
        };
        match self.post::<ResetPasswordFinishResponse>(path::RESET_PASSWORD_FINISH, &request) {
            Ok(answer) => Ok(SignedIn {
                vault_key: master_key.unwrap_vault_key(answer.wrapped_vault_key.as_bytes())?,
                session: answer.session,
                master_key,
            }),
            Err(error) => self.after_new_password(error, identity, new),
        }
    }

    /// Handles an `error` from the last step of setting a new password. If that leaves
    /// doubt, only signing in shows which password is in force.
    fn after_new_password(
        &self,
        error: Error,
        identity: &Identity,
        new: &Password,
    ) -> Result<SignedIn> {
        if !error.leaves_doubt() {
            return Err(error);
        }
        match self.sign_in(identity, new) {
            Ok(signed_in) => Ok(signed_in),
            // The old password is still in force.
            Err(Error::Api(ApiError::InvalidCredentials)) => Err(error),
            Err(_) => Err(Error::Unconfirmed),
        }
    }

    /// Signs in and opens the account's master key.
    fn open_account(
        &self,
        identity: &Identity,
        password: &Password,
    ) -> Result<(SignInFinishResponse, AccountMasterKey)> {
        let (state, credential_request) = start_login(password)?;
        let request = SignInStartRequest {
            identity: identity.clone(),
            credential_request,
        };
        let answer: SignInStartResponse = self.post(path::SIGN_IN_START, &request)?;
        let (credential_finalization, export_key) =
            prove(state, password, answer.credential_response)?;
        let request = SignInFinishRequest {
            attempt: answer.attempt,
            credential_finalization,
        };
        let answer: SignInFinishResponse = self.post(path::SIGN_IN_FINISH, &request)?;
        let master_key = AccountMasterKey::unwrap_with_password(
            &export_key,
            answer.amk_wrapped_by_password.as_bytes(),
        )?;
        Ok((answer, master_key))
    }

    /// For the routes that need no session.
    fn post<A: serde::de::DeserializeOwned>(
        &self,
        path: &str,
        body: &impl serde::Serialize,
    ) -> Result<A> {
        self.0.post(path, None, body)
    }
}

/// The real server, with the session of a signed-in account.
pub struct SignedInServer<'a> {
    pub client: &'a Client,
    pub session: &'a Session,
}

impl SignedInServer<'_> {
    fn token(&self) -> Option<&SessionToken> {
        Some(&self.session.token)
    }
}

/// An account that is ready to be created. It holds the password, the recovery key and
/// the master key, only in memory, and wipes them on drop.
pub struct PendingSignUp {
    password: Password,
    master_key: AccountMasterKey,
    recovery_key: RecoveryKey,
    /// Holds nothing that needs wiping: the keys in it are wrapped.
    request: SignUpFinishRequest,
    /// Whether an earlier try may have created the account.
    in_doubt: AtomicBool,
}

impl PendingSignUp {
    /// The 24 words the user has to keep.
    pub fn recovery_phrase(&self) -> Zeroizing<String> {
        self.recovery_key.phrase()
    }

    /// The new account's master key. See [`SignedIn::master_key`].
    pub fn master_key(&self) -> &AccountMasterKey {
        &self.master_key
    }

    /// Creates the account and signs in. Tries for a while if the connection fails.
    ///
    /// Can be called again after any error except [`Error::TakenMeanwhile`], also if an
    /// earlier call created the account. After [`Error::Unconfirmed`] the user can also
    /// sign in later with the same name, address and password.
    pub fn finish(&self, client: &Client) -> Result<Session> {
        let started = Instant::now();
        for wait in SIGN_UP_TRIES {
            if started.elapsed() + wait > SIGN_UP_DEADLINE {
                break;
            }
            thread::sleep(wait);
            match self.try_finish(client) {
                Err(error) if error.leaves_doubt() => self.in_doubt.store(true, Ordering::Relaxed),
                // The server answered, but an earlier try may have worked.
                Err(error)
                    if error != Error::TakenMeanwhile && self.in_doubt.load(Ordering::Relaxed) =>
                {
                    break;
                }
                result => return result,
            }
        }
        Err(Error::Unconfirmed)
    }

    fn try_finish(&self, client: &Client) -> Result<Session> {
        match client.post::<SignUpFinishResponse>(path::SIGN_UP_FINISH, &self.request) {
            Ok(answer) => Ok(answer.session),
            Err(Error::Api(ApiError::IdentityTaken)) => self.claim(client),
            Err(error) => Err(error),
        }
    }

    /// Signs in to the account that has the identity, if this sign-up created it.
    fn claim(&self, client: &Client) -> Result<Session> {
        match client.open_account(&self.request.identity, &self.password) {
            Ok((answer, _)) => {
                // Only this sign-up's master key opens what this sign-up wrapped. The
                // password proves nothing: the user may have signed up on another Mac
                // with the same one.
                let wrapped_vault_key = answer.wrapped_vault_key.as_bytes();
                if self.master_key.unwrap_vault_key(wrapped_vault_key).is_ok() {
                    return Ok(answer.session);
                }
                // The session isn't needed, and leaving it does no harm.
                let _ = client.sign_out(&answer.session.token);
                Err(Error::TakenMeanwhile)
            }
            Err(Error::Api(ApiError::InvalidCredentials)) => Err(Error::TakenMeanwhile),
            Err(error) => {
                self.in_doubt.store(true, Ordering::Relaxed);
                Err(error)
            }
        }
    }
}

fn start_registration(
    password: &Password,
) -> Result<(ClientRegistration, Message<RegistrationRequest>)> {
    let start = ClientRegistration::start(&mut OsRng, password.as_bytes())
        .map_err(|_| Error::UnexpectedAnswer)?;
    Ok((start.state, Message(start.message)))
}

/// Runs Argon2id. Returns the password's record, and the master key wrapped for it.
fn register(
    state: ClientRegistration,
    password: &Password,
    answer: Message<RegistrationResponse>,
    master_key: &AccountMasterKey,
) -> Result<(Message<RegistrationUpload>, WrappedKey)> {
    let finish = state
        .finish(
            &mut OsRng,
            password.as_bytes(),
            answer.0,
            client_registration_parameters(),
        )
        .map_err(|_| Error::UnexpectedAnswer)?;
    let export_key = Zeroizing::new(finish.export_key.to_vec());
    let wrapped_key = wrapped(master_key.wrap_with_password(&export_key)?);
    Ok((Message(finish.message), wrapped_key))
}

fn start_login(password: &Password) -> Result<(ClientLogin, Message<CredentialRequest>)> {
    let start =
        ClientLogin::start(&mut OsRng, password.as_bytes()).map_err(|_| Error::UnexpectedAnswer)?;
    Ok((start.state, Message(start.message)))
}

/// Runs Argon2id. Returns the proof for the server and the export key, or
/// `InvalidCredentials` if the password is wrong.
fn prove(
    state: ClientLogin,
    password: &Password,
    answer: Message<CredentialResponse>,
) -> Result<(Message<CredentialFinalization>, Zeroizing<Vec<u8>>)> {
    let finish = state
        .finish(
            &mut OsRng,
            password.as_bytes(),
            answer.0,
            client_login_parameters(),
        )
        .map_err(|error| match error {
            ProtocolError::InvalidLoginError => Error::Api(ApiError::InvalidCredentials),
            _ => Error::UnexpectedAnswer,
        })?;
    let export_key = Zeroizing::new(finish.export_key.to_vec());
    Ok((Message(finish.message), export_key))
}

fn wrapped(key: Vec<u8>) -> WrappedKey {
    WrappedKey::new(key).expect("a wrapped key has an allowed length")
}
