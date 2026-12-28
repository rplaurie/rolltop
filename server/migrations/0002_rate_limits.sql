-- Counters for rate limits; see src/rate_limit.rs.
--
-- Attempts come back one at a time, so a counter is a single time: when all of them will
-- be back. A row is deleted once that has passed, because no row means the same.
CREATE TABLE rate_limits (
  -- An HMAC of the limit's name and of whom it counts, such as an IP address or an
  -- account. It can't be worked out, or linked to an account, without LOOKUP_PEPPER.
  key BLOB NOT NULL PRIMARY KEY CHECK (length(key) = 32),
  -- In Unix seconds, from the database's clock.
  full_at INTEGER NOT NULL
) STRICT, WITHOUT ROWID;

CREATE INDEX rate_limits_by_age ON rate_limits (full_at);
