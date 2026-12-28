-- Accounts, their devices, their sessions, and half-finished sign-ins.
--
-- Nothing here identifies anyone or opens anything on its own: names and addresses
-- exist only as `lookup_id`, and session tokens and attempt ids only as hashes.
-- Times are in Unix seconds, always from the database's clock.

CREATE TABLE accounts (
  id BLOB NOT NULL PRIMARY KEY CHECK (length(id) = 16),
  -- HMAC-SHA256(LOOKUP_PEPPER, identity). Being unique, it is what stops two accounts
  -- from having the same name and address.
  lookup_id BLOB NOT NULL UNIQUE CHECK (length(lookup_id) = 32),
  -- The OPAQUE record of the password.
  registration BLOB NOT NULL,
  -- Goes up by one with every new password. A session or attempt from before that has
  -- an older number, and is no longer valid.
  password_version INTEGER NOT NULL DEFAULT 1,
  -- Keys that only the user's Mac can unwrap. AMK is the account master key.
  amk_wrapped_by_password BLOB NOT NULL,
  amk_wrapped_by_recovery_key BLOB NOT NULL,
  wrapped_vault_key BLOB NOT NULL,
  -- SHA-256 of the proof that the user sends to reset the password.
  recovery_verifier BLOB NOT NULL,
  created_at INTEGER NOT NULL DEFAULT (unixepoch())
) STRICT;

-- One row per Mac.
CREATE TABLE devices (
  id BLOB NOT NULL PRIMARY KEY CHECK (length(id) = 16),
  account_id BLOB NOT NULL REFERENCES accounts (id) ON DELETE CASCADE,
  -- Where to send the dock badge. NULL until the Mac allows notifications.
  apns_token BLOB,
  created_at INTEGER NOT NULL DEFAULT (unixepoch()),
  last_seen_at INTEGER NOT NULL DEFAULT (unixepoch())
) STRICT;

CREATE INDEX devices_by_account ON devices (account_id);

CREATE TABLE sessions (
  -- SHA-256 of the session token.
  token_hash BLOB NOT NULL PRIMARY KEY CHECK (length(token_hash) = 32),
  account_id BLOB NOT NULL REFERENCES accounts (id) ON DELETE CASCADE,
  -- The session is valid only while this is the account's `password_version`.
  password_version INTEGER NOT NULL,
  created_at INTEGER NOT NULL DEFAULT (unixepoch())
) STRICT;

CREATE INDEX sessions_by_account ON sessions (account_id);

-- What the server remembers between the two requests of a sign-in, password change or
-- reset. A row is deleted when it is used, and ignored once it is too old.
CREATE TABLE attempts (
  -- SHA-256 of the attempt id.
  id_hash BLOB NOT NULL PRIMARY KEY CHECK (length(id_hash) = 32),
  kind TEXT NOT NULL CHECK (kind IN ('sign_in', 'change_password', 'reset_password')),
  -- Random if there is no such account, so that a row doesn't show it. For the same
  -- reason this isn't a foreign key.
  account_id BLOB NOT NULL CHECK (length(account_id) = 16),
  password_version INTEGER NOT NULL,
  -- The OPAQUE server state, encrypted. NULL for a reset, which has none.
  login_state BLOB,
  created_at INTEGER NOT NULL DEFAULT (unixepoch())
) STRICT;

CREATE INDEX attempts_by_age ON attempts (created_at);
