-- The encrypted notes and folders of each account. `rolltop-wire` documents how they
-- sync.

-- One row per account that has pushed anything.
CREATE TABLE vaults (
  account_id BLOB NOT NULL PRIMARY KEY REFERENCES accounts (id) ON DELETE CASCADE,
  -- The sequence number of the account's latest write. The next write gets the next
  -- number, in the same transaction.
  last_seq INTEGER NOT NULL DEFAULT 0,
  -- The sum of the records' `size`.
  used INTEGER NOT NULL DEFAULT 0
) STRICT;

-- The latest version of each record. A deleted one stays, as a marker: a Mac that was
-- offline, for however long, has to find out about it. Nothing removes rows from here
-- except deleting the account.
CREATE TABLE vault_records (
  account_id BLOB NOT NULL REFERENCES vaults (account_id) ON DELETE CASCADE,
  record_id BLOB NOT NULL CHECK (length(record_id) = 16),
  -- As the client sent it: the ciphertext opens only with this version.
  version INTEGER NOT NULL CHECK (version > 0),
  seq INTEGER NOT NULL,
  deleted INTEGER NOT NULL CHECK (deleted IN (0, 1)),
  -- What the record counts for in the account's storage, in bytes.
  size INTEGER NOT NULL,
  -- base64url, which the Worker gets and sends anyway. D1 passes a BLOB to a Worker as a
  -- list of numbers, which is far larger and slower for a long note. A row can be at
  -- most 2,000,000 bytes.
  ciphertext TEXT NOT NULL,
  PRIMARY KEY (account_id, record_id)
) STRICT;

CREATE UNIQUE INDEX vault_records_by_seq ON vault_records (account_id, seq);

CREATE TRIGGER vault_record_added AFTER INSERT ON vault_records BEGIN
  UPDATE vaults SET last_seq = NEW.seq, used = used + NEW.size
  WHERE account_id = NEW.account_id;
END;

CREATE TRIGGER vault_record_changed AFTER UPDATE ON vault_records BEGIN
  UPDATE vaults SET last_seq = NEW.seq, used = used + NEW.size - OLD.size
  WHERE account_id = NEW.account_id;
END;
