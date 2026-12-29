//! Access to the database, and the account queries. The tables are described in
//! `migrations/`.
//!
//! D1 runs a batch in one transaction. Statements that change nothing don't fail,
//! so where a batch depends on a condition, each of its statements checks it.
//!
//! Every query goes to the primary database, so it sees all earlier writes. Keep it
//! that way for sessions, attempts and the vault if read replication is ever turned on.

use rolltop_wire::account::{AccountId, AttemptId, SessionToken};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use sha2::{Digest, Sha256};
use worker::js_sys::Uint8Array;
use worker::wasm_bindgen::JsValue;
use worker::{D1Database, D1PreparedStatement, D1Result, console_error};

use crate::api::Failure;
use crate::secrets::LookupId;

/// How long an attempt can be finished, in seconds. The client runs Argon2id once or
/// twice in that time.
const ATTEMPT_LIFETIME: u32 = 120;

type Result<T> = std::result::Result<T, Failure>;

pub struct Db(D1Database);

/// What sign-up stores.
pub struct NewAccount<'a> {
    pub id: &'a AccountId,
    pub lookup_id: &'a LookupId,
    pub registration: &'a [u8],
    pub amk_wrapped_by_password: &'a [u8],
    pub amk_wrapped_by_recovery_key: &'a [u8],
    pub wrapped_vault_key: &'a [u8],
    pub recovery_verifier: &'a [u8],
}

#[derive(Deserialize)]
pub struct PasswordRecord {
    pub id: [u8; 16],
    pub password_version: u32,
    pub registration: Vec<u8>,
    pub amk_wrapped_by_password: Vec<u8>,
}

#[derive(Deserialize)]
pub struct RecoveryRecord {
    pub id: [u8; 16],
    pub password_version: u32,
    pub recovery_verifier: Vec<u8>,
    pub amk_wrapped_by_recovery_key: Vec<u8>,
}

/// What a finished sign-in needs to know about its account.
#[derive(Deserialize)]
pub struct SignedInAccount {
    pub lookup_id: LookupId,
    pub amk_wrapped_by_password: Vec<u8>,
    pub wrapped_vault_key: Vec<u8>,
}

/// What a new password leaves unchanged.
#[derive(Deserialize)]
pub struct ReplacedPassword {
    pub lookup_id: LookupId,
    pub wrapped_vault_key: Vec<u8>,
}

/// The valid session a request was made with.
pub struct CurrentSession {
    pub token: SessionToken,
    pub account_id: [u8; 16],
    pub lookup_id: LookupId,
    /// Seconds since the account signed up.
    pub age: u64,
}

impl CurrentSession {
    /// What the database and the mailbox know the session by.
    pub fn hash(&self) -> [u8; 32] {
        token_hash(self.token.as_bytes())
    }

    pub fn account(&self) -> AccountId {
        AccountId::from_bytes(self.account_id)
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum AttemptKind {
    SignIn,
    ChangePassword,
    ResetPassword,
}

impl AttemptKind {
    fn as_str(self) -> &'static str {
        match self {
            Self::SignIn => "sign_in",
            Self::ChangePassword => "change_password",
            Self::ResetPassword => "reset_password",
        }
    }
}

/// The half-finished flow behind an [`AttemptId`].
#[derive(Deserialize)]
pub struct Attempt {
    pub account_id: [u8; 16],
    pub password_version: u32,
    /// Sealed by `Secrets::seal_attempt`.
    pub login_state: Option<Vec<u8>>,
}

/// SHA-256 of a session token or attempt id. Both are 32 random bytes, so nobody can
/// find them from the hash.
pub fn token_hash(token: &[u8; 32]) -> [u8; 32] {
    Sha256::digest(token).into()
}

impl Db {
    pub fn new(database: D1Database) -> Self {
        Self(database)
    }

    pub async fn account_exists(&self, lookup_id: &LookupId) -> Result<bool> {
        #[derive(Deserialize)]
        struct Found {}
        let found: Option<Found> = self
            .first(
                "SELECT 1 AS found FROM accounts WHERE lookup_id = ?1",
                &[blob(lookup_id)],
            )
            .await?;
        Ok(found.is_some())
    }

    /// Creates an account with its first session. `false` if the lookup id is taken:
    /// the unique index decides that, also between simultaneous sign-ups.
    pub async fn create_account(
        &self,
        account: NewAccount<'_>,
        token: &SessionToken,
    ) -> Result<bool> {
        let results = self
            .batch(vec![
                self.statement(
                    "INSERT INTO accounts (id, lookup_id, registration, amk_wrapped_by_password,
                       amk_wrapped_by_recovery_key, wrapped_vault_key, recovery_verifier)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
                     ON CONFLICT (lookup_id) DO NOTHING
                     RETURNING id",
                    &[
                        blob(account.id.as_bytes()),
                        blob(account.lookup_id),
                        blob(account.registration),
                        blob(account.amk_wrapped_by_password),
                        blob(account.amk_wrapped_by_recovery_key),
                        blob(account.wrapped_vault_key),
                        blob(account.recovery_verifier),
                    ],
                )?,
                self.statement(
                    "INSERT INTO sessions (token_hash, account_id, password_version)
                     SELECT ?1, id, password_version FROM accounts WHERE id = ?2",
                    &[
                        blob(&token_hash(token.as_bytes())),
                        blob(account.id.as_bytes()),
                    ],
                )?,
            ])
            .await?;
        #[derive(Deserialize)]
        struct Created {}
        Ok(row::<Created>(&results, 0)?.is_some())
    }

    pub async fn password_record(&self, lookup_id: &LookupId) -> Result<Option<PasswordRecord>> {
        self.first(
            "SELECT id, password_version, registration, amk_wrapped_by_password
             FROM accounts WHERE lookup_id = ?1",
            &[blob(lookup_id)],
        )
        .await
    }

    pub async fn recovery_record(&self, lookup_id: &LookupId) -> Result<Option<RecoveryRecord>> {
        self.first(
            "SELECT id, password_version, recovery_verifier, amk_wrapped_by_recovery_key
             FROM accounts WHERE lookup_id = ?1",
            &[blob(lookup_id)],
        )
        .await
    }

    /// Stores an attempt, and clears out all that are too old.
    pub async fn add_attempt(
        &self,
        id: &AttemptId,
        kind: AttemptKind,
        attempt: &Attempt,
    ) -> Result<()> {
        self.batch(vec![
            self.statement(
                "DELETE FROM attempts WHERE created_at <= unixepoch() - ?1",
                &[ATTEMPT_LIFETIME.into()],
            )?,
            self.statement(
                "INSERT INTO attempts (id_hash, kind, account_id, password_version, login_state)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
                &[
                    blob(&token_hash(id.as_bytes())),
                    kind.as_str().into(),
                    blob(&attempt.account_id),
                    attempt.password_version.into(),
                    attempt.login_state.as_deref().map_or(JsValue::NULL, blob),
                ],
            )?,
        ])
        .await?;
        Ok(())
    }

    /// Takes an attempt out of the database, so it works only once. `None` if it isn't
    /// there or is too old.
    pub async fn take_attempt(&self, id: &AttemptId, kind: AttemptKind) -> Result<Option<Attempt>> {
        self.first(
            "DELETE FROM attempts
             WHERE id_hash = ?1 AND kind = ?2 AND created_at > unixepoch() - ?3
             RETURNING account_id, password_version, login_state",
            &[
                blob(&token_hash(id.as_bytes())),
                kind.as_str().into(),
                ATTEMPT_LIFETIME.into(),
            ],
        )
        .await
    }

    /// Starts a session for a finished sign-in. `None` if the password has changed
    /// since the attempt began.
    pub async fn start_session(
        &self,
        attempt: &Attempt,
        token: &SessionToken,
    ) -> Result<Option<SignedInAccount>> {
        let results = self
            .batch(vec![
                self.statement(
                    "INSERT INTO sessions (token_hash, account_id, password_version)
                     SELECT ?1, id, password_version FROM accounts
                     WHERE id = ?2 AND password_version = ?3",
                    &[
                        blob(&token_hash(token.as_bytes())),
                        blob(&attempt.account_id),
                        attempt.password_version.into(),
                    ],
                )?,
                self.statement(
                    "SELECT lookup_id, amk_wrapped_by_password, wrapped_vault_key FROM accounts
                     WHERE id = ?1 AND password_version = ?2",
                    &[blob(&attempt.account_id), attempt.password_version.into()],
                )?,
            ])
            .await?;
        row(&results, 1)
    }

    /// Sets a new password, ends every session of the account and starts a new one.
    /// `None`, with nothing changed, if the password has already changed since the attempt
    /// began.
    pub async fn replace_password(
        &self,
        attempt: &Attempt,
        registration: &[u8],
        amk_wrapped_by_password: &[u8],
        token: &SessionToken,
    ) -> Result<Option<ReplacedPassword>> {
        let (id, old_version) = (blob(&attempt.account_id), attempt.password_version);
        let results = self
            .batch(vec![
                self.statement(
                    "UPDATE accounts SET registration = ?1, amk_wrapped_by_password = ?2,
                       password_version = password_version + 1
                     WHERE id = ?3 AND password_version = ?4
                     RETURNING lookup_id, wrapped_vault_key",
                    &[
                        blob(registration),
                        blob(amk_wrapped_by_password),
                        id.clone(),
                        old_version.into(),
                    ],
                )?,
                // The registration shows that the new version is this request's, and not
                // from another change that came first.
                self.statement(
                    "INSERT INTO sessions (token_hash, account_id, password_version)
                     SELECT ?1, id, password_version FROM accounts
                     WHERE id = ?2 AND password_version = ?3 + 1 AND registration = ?4",
                    &[
                        blob(&token_hash(token.as_bytes())),
                        id.clone(),
                        old_version.into(),
                        blob(registration),
                    ],
                )?,
                // Sessions with an old version are already invalid. This only tidies up.
                self.statement(
                    "DELETE FROM sessions WHERE account_id = ?1 AND password_version <
                       (SELECT password_version FROM accounts WHERE id = ?1)",
                    &[id],
                )?,
            ])
            .await?;
        row(&results, 0)
    }

    /// `None` if the token's session has ended or never existed.
    pub async fn session(&self, token: SessionToken) -> Result<Option<CurrentSession>> {
        #[derive(Deserialize)]
        struct Account {
            id: [u8; 16],
            lookup_id: LookupId,
            age: u64,
        }
        let account: Option<Account> = self
            .first(
                "SELECT accounts.id, accounts.lookup_id,
                   max(0, unixepoch() - accounts.created_at) AS age
                 FROM sessions
                 JOIN accounts ON accounts.id = sessions.account_id
                   AND accounts.password_version = sessions.password_version
                 WHERE sessions.token_hash = ?1",
                &[blob(&token_hash(token.as_bytes()))],
            )
            .await?;
        Ok(account.map(|account| CurrentSession {
            token,
            account_id: account.id,
            lookup_id: account.lookup_id,
            age: account.age,
        }))
    }

    pub async fn end_session(&self, token: &SessionToken) -> Result<()> {
        self.batch(vec![self.statement(
            "DELETE FROM sessions WHERE token_hash = ?1",
            &[blob(&token_hash(token.as_bytes()))],
        )?])
        .await?;
        Ok(())
    }

    /// How large the database is now, in bytes.
    pub async fn size(&self) -> Result<u64> {
        size_after(&self.batch(vec![self.statement("SELECT 1", &[])?]).await?)
    }

    pub fn statement(&self, sql: &str, values: &[JsValue]) -> Result<D1PreparedStatement> {
        Ok(self.0.prepare(sql).bind(values)?)
    }

    pub async fn first<T: DeserializeOwned>(
        &self,
        sql: &str,
        values: &[JsValue],
    ) -> Result<Option<T>> {
        let results = self.batch(vec![self.statement(sql, values)?]).await?;
        row(&results, 0)
    }

    pub async fn batch(&self, statements: Vec<D1PreparedStatement>) -> Result<Vec<D1Result>> {
        Ok(self.0.batch(statements).await?)
    }
}

pub fn blob(bytes: &[u8]) -> JsValue {
    Uint8Array::from(bytes).into()
}

/// How large the database was after a batch, in bytes. D1 says so with every answer. If it
/// ever doesn't, nobody should be kept from syncing: every account still has its quota.
pub fn size_after(results: &[D1Result]) -> Result<u64> {
    let meta = results.last().map(D1Result::meta).transpose()?.flatten();
    let size = meta.and_then(|meta| meta.size_after);
    if size.is_none() {
        console_error!("D1 didn't say how large the database is");
    }
    Ok(size.unwrap_or(0) as u64)
}

/// The first row that a statement of a batch returned.
pub fn row<T: DeserializeOwned>(results: &[D1Result], statement: usize) -> Result<Option<T>> {
    Ok(rows(results, statement)?.into_iter().next())
}

/// All rows that a statement of a batch returned.
pub fn rows<T: DeserializeOwned>(results: &[D1Result], statement: usize) -> Result<Vec<T>> {
    // The error could quote the value, so don't pass it on to the log.
    results[statement]
        .results::<T>()
        .map_err(|_| Failure::Internal("a database row doesn't have the expected form".into()))
}
