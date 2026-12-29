-- The encrypted notes of an account are in a Vault Durable Object of its own; see
-- src/vault_object.rs. This is what the database has to know about them.

-- How large each vault is, so that all of them together can be limited; see src/space.rs.
-- One row per account that has pushed anything.
CREATE TABLE vault_sizes (
  account_id BLOB NOT NULL PRIMARY KEY REFERENCES accounts (id) ON DELETE CASCADE,
  -- What the object said after the last push, in bytes. If that got lost, the next push
  -- makes up for it.
  bytes INTEGER NOT NULL
) STRICT, WITHOUT ROWID;

-- The sum of all `vault_sizes`, so that nothing has to go through them. The triggers keep
-- it right, also when an account is deleted.
CREATE TABLE vaults_total (
  only_row INTEGER NOT NULL PRIMARY KEY CHECK (only_row = 1),
  bytes INTEGER NOT NULL
) STRICT;

INSERT INTO vaults_total (only_row, bytes) VALUES (1, 0);

CREATE TRIGGER vault_size_added AFTER INSERT ON vault_sizes BEGIN
  UPDATE vaults_total SET bytes = bytes + NEW.bytes;
END;

CREATE TRIGGER vault_size_changed AFTER UPDATE ON vault_sizes BEGIN
  UPDATE vaults_total SET bytes = bytes + NEW.bytes - OLD.bytes;
END;

CREATE TRIGGER vault_size_removed AFTER DELETE ON vault_sizes BEGIN
  UPDATE vaults_total SET bytes = bytes - OLD.bytes;
END;

-- Deleted accounts whose vaults are still there. Deleting an account can't reach its
-- object, so an hourly job does that, and removes the row once it has worked.
CREATE TABLE deleted_accounts (
  id BLOB NOT NULL PRIMARY KEY CHECK (length(id) = 16)
) STRICT, WITHOUT ROWID;

CREATE TRIGGER account_deleted AFTER DELETE ON accounts BEGIN
  INSERT INTO deleted_accounts (id) VALUES (OLD.id) ON CONFLICT DO NOTHING;
END;
