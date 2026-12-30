-- How many letters are sent, for the page at /admin; see src/admin/counting.rs. Nothing here
-- says who wrote to whom, or when, and nothing about an account outlives the day by much.
--
-- A day is the number of days since 1 January 1970, in UTC.

-- One row per account that has sent something today. The hourly job makes a finished day
-- into a row of `letters_by_day`, and deletes these.
--
-- Without a rowid, which would keep the order in which the accounts first wrote.
CREATE TABLE letter_counters (
  day INTEGER NOT NULL,
  -- An HMAC of the day and the account. It can't be worked out, or linked to an account or
  -- to another day's key, without LOOKUP_PEPPER.
  key BLOB NOT NULL CHECK (length(key) = 32),
  letters INTEGER NOT NULL,
  PRIMARY KEY (day, key)
) STRICT, WITHOUT ROWID;

-- One row per day, for as long as the page shows it. The hourly job adds the row when the
-- day begins, so a day without one wasn't counted.
CREATE TABLE letters_by_day (
  day INTEGER NOT NULL PRIMARY KEY,
  -- All accounts together. NULL until the day is over.
  letters INTEGER,
  -- JSON of `PerUser` in src/admin/groups.rs: the average, the median, and how many users
  -- are in each range, which are never fewer than 5. NULL if there are too few users.
  per_user TEXT,
  -- Whether counting may have begun only during the day.
  is_partial INTEGER NOT NULL CHECK (is_partial IN (0, 1))
) STRICT;
