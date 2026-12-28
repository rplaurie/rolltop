//! Stores and serves each account's encrypted records. `rolltop-wire` documents the
//! protocol, and `migrations/` the tables.
//!
//! Every query names the session's account, and nothing else decides whose records a
//! request works on.

use rolltop_wire::ApiError;
use rolltop_wire::live::Event;
use rolltop_wire::vault::{
    Ciphertext, CursorTag, MAX_BATCH_BYTES, MAX_PULL_RECORDS, PullRequest, PullResponse,
    PushRecord, PushRequest, PushResponse, PushResult, Record, RecordId, Storage,
};
use serde::Deserialize;
use worker::wasm_bindgen::JsValue;

use crate::api::{ApiResult, Failure, Server};
use crate::db::{CurrentSession, Db, blob, row, rows};

/// How much one account can store, in bytes. All accounts share one D1 database, which
/// can't grow over 10 GB.
const STORAGE_LIMIT: u64 = 100_000_000;
/// What a record counts for besides its ciphertext: about what its row and its index
/// entries take.
const RECORD_OVERHEAD: usize = 200;

pub async fn pull(
    server: &Server,
    session: CurrentSession,
    request: PullRequest,
) -> ApiResult<PullResponse> {
    let (last_seq, at_cursor, rows) = server
        .db
        .changes(&session.account_id, request.cursor)
        .await?;
    if request.cursor > last_seq {
        return Err(ApiError::CursorAhead.into());
    }
    let cursor = rows.last().map_or(request.cursor, |row| row.seq);
    let records = rows
        .into_iter()
        .map(|row| {
            Some(Record {
                id: RecordId::from_bytes(row.record_id),
                version: row.version,
                deleted: row.deleted != 0,
                ciphertext: Ciphertext::from_text(&row.ciphertext)?,
            })
        })
        .collect::<Option<_>>()
        .ok_or_else(|| Failure::Internal("a stored ciphertext is malformed".into()))?;
    Ok(PullResponse {
        at_cursor,
        records,
        cursor,
        // The latest write is always in the table, so a page that stops before it is
        // not the last.
        more: cursor < last_seq,
    })
}

pub async fn push(
    server: &Server,
    session: CurrentSession,
    request: PushRequest,
) -> ApiResult<PushResponse> {
    if !request.is_valid() {
        return Err(ApiError::InvalidRequest.into());
    }
    let account_id = &session.account_id;
    let (seqs, used) = server
        .db
        .store_records(account_id, &request.records)
        .await?;

    let refused: Vec<_> = (request.records.iter().zip(&seqs))
        .filter_map(|(record, seq)| seq.is_none().then_some(record))
        .collect();
    let mut reasons = if refused.is_empty() {
        vec![]
    } else {
        let current = server.db.current_records(account_id, &refused).await?;
        (refused.iter().zip(current))
            .map(|(record, current)| why_refused(record, current))
            .collect()
    }
    .into_iter();
    let results: Vec<_> = (seqs.into_iter())
        .map(|seq| match seq {
            Some(seq) => PushResult::Accepted { seq },
            None => reasons.next().expect("one reason per refused record"),
        })
        .collect();
    // Also for a repeated push: the first may have ended before it got here.
    if (results.iter()).any(|result| matches!(result, PushResult::Accepted { .. })) {
        server.tell_other_macs(&session, Event::RecordsChanged);
    }
    Ok(PushResponse {
        results,
        storage: Storage {
            used,
            limit: STORAGE_LIMIT,
        },
    })
}

/// Explains why a record wasn't stored, from what the table has for its id.
///
/// `current` is read after the write was refused, and the record may have changed in
/// between. That can't give a wrong answer, because a record never goes back to an
/// earlier version and never disappears.
fn why_refused(pushed: &PushRecord, current: Option<CurrentRecord>) -> PushResult {
    let Some(current) = current else {
        return if pushed.base_version == 0 {
            PushResult::StorageFull
        } else {
            PushResult::Stale { current_version: 0 }
        };
    };
    if current.version == pushed.base_version {
        return PushResult::StorageFull;
    }
    // Two Macs can pick the same version number, but never make the same ciphertext.
    let is_repeat = current.version == pushed.version
        && (current.deleted != 0) == pushed.deleted
        && current.ciphertext == Some(pushed.ciphertext.to_text());
    if is_repeat {
        PushResult::Accepted { seq: current.seq }
    } else {
        PushResult::Stale {
            current_version: current.version,
        }
    }
}

#[derive(Deserialize)]
struct ChangedRecord {
    record_id: [u8; 16],
    version: u64,
    seq: u64,
    deleted: u8,
    ciphertext: String,
}

#[derive(Deserialize)]
struct CurrentRecord {
    version: u64,
    seq: u64,
    deleted: u8,
    /// Only if the version is the pushed one.
    ciphertext: Option<String>,
}

/// Exact up to `MAX_VERSION`. D1 doesn't take larger integers.
fn number(value: u64) -> JsValue {
    JsValue::from_f64(value as f64)
}

impl Db {
    /// The account's last sequence number, and the first page of records after `cursor`,
    /// both from the same moment.
    async fn changes(
        &self,
        account_id: &[u8; 16],
        cursor: u64,
    ) -> ApiResult<(u64, Option<CursorTag>, Vec<ChangedRecord>)> {
        #[derive(Deserialize)]
        struct Vault {
            last_seq: u64,
            at_cursor: Option<CursorTag>,
        }
        let results = self
            .batch(vec![
                self.statement(
                    "SELECT last_seq,
                        (SELECT substr(ciphertext, 1, 32) FROM vault_records
                         WHERE account_id = ?1 AND seq = ?2) AS at_cursor
                     FROM vaults WHERE account_id = ?1",
                    &[blob(account_id), number(cursor)],
                )?,
                // Works out where the page ends before it reads any ciphertext.
                self.statement(
                    "WITH
                       next AS (
                         SELECT seq, size FROM vault_records
                         WHERE account_id = ?1 AND seq > ?2 ORDER BY seq LIMIT ?3
                       ),
                       page AS (
                         SELECT seq, size, sum(size) OVER (ORDER BY seq) AS total FROM next
                       )
                     SELECT record_id, version, seq, deleted, ciphertext FROM vault_records
                     WHERE account_id = ?1 AND seq IN (
                       SELECT seq FROM page WHERE total <= ?4 OR total = size
                     )
                     ORDER BY seq",
                    &[
                        blob(account_id),
                        number(cursor),
                        number(MAX_PULL_RECORDS as u64),
                        number(MAX_BATCH_BYTES as u64),
                    ],
                )?,
            ])
            .await?;
        let (last_seq, tag) =
            row::<Vault>(&results, 0)?.map_or((0, None), |vault| (vault.last_seq, vault.at_cursor));
        Ok((last_seq, tag, rows(&results, 1)?))
    }

    /// Stores each record whose `base_version` is the current version and which the
    /// account has room for. Returns the sequence number of each, or `None` if it wasn't
    /// stored, and how much the account now stores.
    async fn store_records(
        &self,
        account_id: &[u8; 16],
        records: &[PushRecord],
    ) -> ApiResult<(Vec<Option<u64>>, u64)> {
        let mut statements = vec![self.statement(
            "INSERT INTO vaults (account_id) VALUES (?1) ON CONFLICT DO NOTHING",
            &[blob(account_id)],
        )?];
        for record in records {
            // One statement, so nothing can come between the checks and the write.
            // Triggers then update the row in `vaults`, before the next statement.
            statements.push(self.statement(
                "INSERT INTO vault_records
                   (account_id, record_id, version, seq, deleted, size, ciphertext)
                 SELECT vaults.account_id, ?2, ?4, vaults.last_seq + 1, ?5, ?6, ?7
                 FROM vaults LEFT JOIN vault_records AS old
                   ON old.account_id = vaults.account_id AND old.record_id = ?2
                 WHERE vaults.account_id = ?1
                   AND coalesce(old.version, 0) = ?3
                   AND (?5 = 1 OR ?6 <= coalesce(old.size, 0)
                     OR vaults.used - coalesce(old.size, 0) + ?6 <= ?8)
                 ON CONFLICT (account_id, record_id) DO UPDATE SET
                   version = excluded.version, seq = excluded.seq, deleted = excluded.deleted,
                   size = excluded.size, ciphertext = excluded.ciphertext
                 RETURNING seq",
                &[
                    blob(account_id),
                    blob(record.id.as_bytes()),
                    number(record.base_version),
                    number(record.version),
                    u32::from(record.deleted).into(),
                    number((record.ciphertext.len() + RECORD_OVERHEAD) as u64),
                    record.ciphertext.to_text().into(),
                    number(STORAGE_LIMIT),
                ],
            )?);
        }
        statements.push(self.statement(
            "SELECT used FROM vaults WHERE account_id = ?1",
            &[blob(account_id)],
        )?);
        let results = self.batch(statements).await?;

        #[derive(Deserialize)]
        struct Stored {
            seq: u64,
        }
        #[derive(Deserialize)]
        struct Vault {
            used: u64,
        }
        let seqs = (1..=records.len())
            .map(|statement| Ok(row::<Stored>(&results, statement)?.map(|row| row.seq)))
            .collect::<ApiResult<_>>()?;
        let used = row::<Vault>(&results, records.len() + 1)?.map_or(0, |vault| vault.used);
        Ok((seqs, used))
    }

    /// What the table has for each record's id.
    async fn current_records(
        &self,
        account_id: &[u8; 16],
        records: &[&PushRecord],
    ) -> ApiResult<Vec<Option<CurrentRecord>>> {
        let statements = (records.iter())
            .map(|record| {
                self.statement(
                    "SELECT version, seq, deleted,
                       CASE WHEN version = ?3 THEN ciphertext END AS ciphertext
                     FROM vault_records WHERE account_id = ?1 AND record_id = ?2",
                    &[
                        blob(account_id),
                        blob(record.id.as_bytes()),
                        number(record.version),
                    ],
                )
            })
            .collect::<ApiResult<_>>()?;
        let results = self.batch(statements).await?;
        (0..records.len())
            .map(|statement| row(&results, statement))
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pushed(base_version: u64, version: u64) -> PushRecord {
        PushRecord {
            id: RecordId::from_bytes([1; 16]),
            base_version,
            version,
            deleted: false,
            ciphertext: Ciphertext::new(vec![1; 41]).unwrap(),
        }
    }

    fn current(version: u64, ciphertext: Option<u8>) -> Option<CurrentRecord> {
        Some(CurrentRecord {
            version,
            seq: 9,
            deleted: 0,
            ciphertext: ciphertext.map(|b| Ciphertext::new(vec![b; 41]).unwrap().to_text()),
        })
    }

    #[test]
    fn reasons_for_refusing_a_record() {
        let stale = |current_version| PushResult::Stale { current_version };
        for (push, current, reason) in [
            (pushed(0, 1), None, PushResult::StorageFull),
            (pushed(3, 4), None, stale(0)),
            (pushed(3, 4), current(3, None), PushResult::StorageFull),
            (pushed(3, 4), current(5, None), stale(5)),
            (pushed(3, 4), current(2, None), stale(2)),
            // The same push again, and another Mac's with the same version.
            (
                pushed(3, 4),
                current(4, Some(1)),
                PushResult::Accepted { seq: 9 },
            ),
            (pushed(3, 4), current(4, Some(2)), stale(4)),
        ] {
            assert_eq!(why_refused(&push, current), reason);
        }
        let deletion = PushRecord {
            deleted: true,
            ..pushed(3, 4)
        };
        assert_eq!(why_refused(&deletion, current(4, Some(1))), stale(4));
    }
}
