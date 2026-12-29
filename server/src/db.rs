//! Access to the database, and the account queries. The tables are described in
//! `migrations/`.
//!
//! D1 runs a batch in one transaction. Statements that change nothing don't fail,
//! so where a batch depends on a condition, each of its statements checks it.
//!
//! Every query goes to the primary database, so it sees all earlier writes. Keep it
//! that way for sessions and attempts if read replication is ever turned on.

use std::rc::Rc;

use rolltop_wire::account::{AccountId, AttemptId, SessionToken};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use sha2::{Digest, Sha256};
use worker::js_sys::Uint8Array;
use worker::wasm_bindgen::JsValue;
use worker::{D1Database, D1PreparedStatement, D1Result, Env, console_error};

use crate::api::Failure;
use crate::secrets::LookupId;

/// How long an attempt can be finished, in seconds. The client runs Argon2id once or
/// twice in that time.
const ATTEMPT_LIFETIME: u32 = 120;
/// How many vaults one run of the cleanup deletes. Each takes two requests to other services,
/// and on the free plan a run can only make 50.
const DELETED_AT_ONCE: u32 = 20;

type Result<T> = std::result::Result<T, Failure>;

#[derive(Clone)]
pub struct Db(Rc<D1Database>);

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

/// How much is stored, in bytes.
pub struct Sizes {
    pub database: u64,
    /// The vaults of all accounts together.
    pub vaults: u64,
}

/// The valid session a request was made with.
pub struct CurrentSession {
    pub token: SessionToken,
    pub account_id: [u8; 16],
    pub lookup_id: LookupId,
    /// Seconds since the account signed up.
    pub age: u64,
    /// How large the vaults of all accounts are together, in bytes.
    pub vaults_size: u64,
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
    pub fn new(env: &Env) -> Result<Self> {
        Ok(Self(Rc::new(env.d1("DB")?)))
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
            vaults_size: u64,
        }
        let account: Option<Account> = self
            .first(
                "SELECT accounts.id, accounts.lookup_id,
                   max(0, unixepoch() - accounts.created_at) AS age,
                   (SELECT bytes FROM vaults_total) AS vaults_size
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
            vaults_size: account.vaults_size,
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
        Ok(self.sizes().await?.database)
    }

    pub async fn sizes(&self) -> Result<Sizes> {
        #[derive(Deserialize)]
        struct Vaults {
            bytes: u64,
        }
        let query = self.statement("SELECT bytes FROM vaults_total", &[])?;
        let results = self.batch(vec![query]).await?;
        Ok(Sizes {
            database: size_after(&results)?,
            vaults: row::<Vaults>(&results, 0)?.map_or(0, |vaults| vaults.bytes),
        })
    }

    /// Notes how large an account's vault is, unless the account is gone.
    pub async fn set_vault_size(&self, account_id: &[u8; 16], bytes: u64) -> Result<()> {
        self.batch(vec![self.statement(
            "INSERT INTO vault_sizes (account_id, bytes)
             SELECT id, ?2 FROM accounts WHERE id = ?1
             ON CONFLICT (account_id) DO UPDATE SET bytes = excluded.bytes
               WHERE bytes != excluded.bytes",
            // As exact as D1 can take it.
            &[blob(account_id), JsValue::from_f64(bytes as f64)],
        )?])
        .await?;
        Ok(())
    }

    /// Some of the deleted accounts whose vaults are still there. In any order, so that those
    /// that can't be deleted don't hold up the others.
    pub async fn deleted_accounts(&self) -> Result<Vec<AccountId>> {
        #[derive(Deserialize)]
        struct Account {
            id: [u8; 16],
        }
        let query = "SELECT id FROM deleted_accounts ORDER BY random() LIMIT ?1";
        let query = self.statement(query, &[DELETED_AT_ONCE.into()])?;
        let accounts = rows::<Account>(&self.batch(vec![query]).await?, 0)?;
        Ok((accounts.into_iter())
            .map(|account| AccountId::from_bytes(account.id))
            .collect())
    }

    pub async fn forget_deleted_account(&self, id: &AccountId) -> Result<()> {
        self.batch(vec![self.statement(
            "DELETE FROM deleted_accounts WHERE id = ?1",
            &[blob(id.as_bytes())],
        )?])
        .await?;
        Ok(())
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
