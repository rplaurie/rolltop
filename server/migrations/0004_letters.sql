-- Letters: who has turned them on, their devices, and the devices' prekeys. Waiting
-- letters are in each account's Mailbox Durable Object; see src/mailbox.rs.
--
-- Everything here is public keys and signatures, except for `sealed_identity`, which only
-- the user's Macs can open. The server can't check any of it. JSON columns hold the types
-- of rolltop_wire::letters.

-- One row per account that has turned on letters.
CREATE TABLE letter_accounts (
  account_id BLOB NOT NULL PRIMARY KEY REFERENCES accounts (id) ON DELETE CASCADE,
  -- The private half of the account's letter identity, sealed. It never changes.
  sealed_identity TEXT NOT NULL,
  -- The newest signed device list, base64url, and the version it says it has. A new list
  -- is stored only if its version is one higher.
  device_list TEXT NOT NULL,
  list_version INTEGER NOT NULL
) STRICT;

-- One row per device number that an account has ever given out. Rows are never deleted, so
-- the highest one says which numbers have been used. This replaces the table from
-- 0001_accounts.sql, which nothing has written to.
DROP TABLE devices;
CREATE TABLE devices (
  account_id BLOB NOT NULL REFERENCES accounts (id) ON DELETE CASCADE,
  number INTEGER NOT NULL CHECK (number BETWEEN 1 AND 127),
  -- registered: a Mac has the number, but isn't on the device list yet.
  -- listed: on the newest device list.
  -- removed: was on a list, and isn't any more.
  state TEXT NOT NULL DEFAULT 'registered' CHECK (state IN ('registered', 'listed', 'removed')),
  -- The session that acts as this device. NULL while the Mac is signed out: a session's
  -- end clears it, and signing in again sets it.
  session_hash BLOB UNIQUE REFERENCES sessions (token_hash) ON DELETE SET NULL,
  -- Both set exactly while the device is listed. JSON of `SignedPrekeys`.
  registration_id INTEGER,
  signed_prekeys TEXT,
  -- The highest id of all one-time prekeys that were ever uploaded.
  last_prekey_id INTEGER NOT NULL DEFAULT 0,
  -- Where to send the dock badge. NULL until the Mac allows notifications.
  apns_token BLOB,
  created_at INTEGER NOT NULL DEFAULT (unixepoch()),
  -- When a session last became this device's.
  last_seen_at INTEGER NOT NULL DEFAULT (unixepoch()),
  PRIMARY KEY (account_id, number),
  CHECK ((state = 'listed') = (registration_id IS NOT NULL)),
  CHECK ((state = 'listed') = (signed_prekeys IS NOT NULL))
) STRICT;

-- Prekeys that haven't been handed out. Handing one out deletes it.
CREATE TABLE one_time_prekeys (
  account_id BLOB NOT NULL,
  device INTEGER NOT NULL,
  kind TEXT NOT NULL CHECK (kind IN ('prekey', 'kem_prekey')),
  id INTEGER NOT NULL,
  -- JSON of `Prekey` or `SignedPrekey`.
  prekey TEXT NOT NULL,
  PRIMARY KEY (account_id, device, kind, id),
  FOREIGN KEY (account_id, device) REFERENCES devices (account_id, number) ON DELETE CASCADE
) STRICT;
