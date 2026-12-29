//! Request and response bodies for syncing the vault. The crate documentation has the
//! protocol, under "Sync".

use std::collections::HashSet;

use serde::{Deserialize, Serialize};

use crate::bytes::{bounded_bytes, fixed_bytes};

/// Paths of the sync routes. Both are `POST` with a JSON body, and need a session token.
pub mod path {
    pub const PULL: &str = "/vault/pull";
    pub const PUSH: &str = "/vault/push";
}

/// The highest version a record can have: the largest whole number that JavaScript, and
/// so the server's database, holds exactly.
pub const MAX_VERSION: u64 = (1 << 53) - 1;
/// Most records in one push.
pub const MAX_PUSH_RECORDS: usize = 100;
/// Most records in one page of a pull.
pub const MAX_PULL_RECORDS: usize = 500;
/// Most bytes of ciphertext in one push or in one page of a pull, all records together.
/// Two records of the greatest length fit.
pub const MAX_BATCH_BYTES: usize = 3_000_000;
/// What a record counts for in [`Storage`] besides its ciphertext, in bytes: about what its
/// row and its index entries take on the server.
pub const STORED_OVERHEAD: usize = 200;
/// Longest push body in bytes. Every push that [`PushRequest::is_valid`] accepts is
/// shorter, if it is written without extra whitespace.
pub const MAX_PUSH_BODY: usize = MAX_BATCH_BYTES / 3 * 4 + MAX_PUSH_RECORDS * 256;

fixed_bytes! {
    /// The id of a note or folder: the bytes of its UUID. Only unique within an account.
    RecordId, 16
}

bounded_bytes! {
    /// A sealed record, exactly as `rolltop_crypto::seal_record` made it and as the
    /// vault stores it.
    ///
    /// The upper limit leaves room for a note of 1 MiB in which up to about 400,000
    /// characters take one more byte in the record's JSON, as line breaks, quotes and
    /// backslashes do. Ordinary text stays far below that, but a note of 1 MiB made mostly
    /// of such characters doesn't fit. Then `new` returns `None`, and the client has to tell
    /// the user that the note can't sync.
    Ciphertext, 41, 1_450_000
}

fixed_bytes! {
    /// Which vault on the server a sequence number belongs to. The server picks it at random
    /// when it makes a vault, so an account whose vault was lost gets another one.
    VaultId, 16
}

fixed_bytes! {
    /// The first 24 bytes of a ciphertext, to recognize a reused sequence number.
    CursorTag, 24
}

impl Ciphertext {
    pub fn cursor_tag(&self) -> CursorTag {
        CursorTag::from_bytes(self.0[..CursorTag::LEN].try_into().expect("minimum length"))
    }

    /// Longest ciphertext of a deletion. See [`PushRecord::deleted`].
    pub const MAX_DELETION_LEN: usize = 1024;
}

/// Asks for one page of what has changed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PullRequest {
    /// [`PullResponse::cursor`] of the page before, or 0 to start from the beginning.
    pub cursor: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PullResponse {
    /// If this isn't the one that came with the saved cursor, the cursor means nothing here.
    /// Pull again from the start.
    pub vault_id: VaultId,
    /// Tag at the requested cursor, if that record hasn't changed since. A mismatch is a
    /// reason to pull again from the start.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at_cursor: Option<CursorTag>,
    /// The changed records, least recently changed first. Each has only its latest version.
    pub records: Vec<Record>,
    /// Where the next pull starts. Save it in the same transaction as the records.
    pub cursor: u64,
    /// Whether there was more when the server made this page.
    pub more: bool,
    /// So that a client doesn't push what there is no room for. Older servers omit this.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub storage: Option<Storage>,
}

/// A record as the server has it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Record {
    pub id: RecordId,
    /// The version it was sealed as.
    pub version: u64,
    /// See [`PushRecord::deleted`].
    pub deleted: bool,
    pub ciphertext: Ciphertext,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PushRequest {
    /// The server handles these in order, each on its own.
    pub records: Vec<PushRecord>,
}

/// A new version of a record.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PushRecord {
    pub id: RecordId,
    /// The server's version that this one was edited from, or 0 if the record is new.
    pub base_version: u64,
    /// The version it was sealed as: any number above `base_version`.
    pub version: u64,
    /// Whether this version deletes the record. Its ciphertext must then be at most
    /// [`Ciphertext::MAX_DELETION_LEN`] bytes, and `base_version` can't be 0.
    ///
    /// This flag is for the server. The contents of the ciphertext must say the same,
    /// and a client must go by them: otherwise the server could delete a note.
    pub deleted: bool,
    pub ciphertext: Ciphertext,
}

impl PushRequest {
    /// Whether this follows every rule for a push. The server refuses the whole request
    /// with `InvalidRequest` if it doesn't.
    pub fn is_valid(&self) -> bool {
        let mut ids = HashSet::new();
        let bytes: usize = self.records.iter().map(|r| r.ciphertext.len()).sum();
        (1..=MAX_PUSH_RECORDS).contains(&self.records.len())
            && bytes <= MAX_BATCH_BYTES
            && self
                .records
                .iter()
                .all(|record| record.is_valid() && ids.insert(&record.id))
    }
}

impl PushRecord {
    fn is_valid(&self) -> bool {
        let deletion_is_valid =
            self.base_version > 0 && self.ciphertext.len() <= Ciphertext::MAX_DELETION_LEN;
        self.version > self.base_version
            && self.version <= MAX_VERSION
            && (!self.deleted || deletion_is_valid)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PushResponse {
    /// One for each record of the request, in the same order.
    pub results: Vec<PushResult>,
    pub storage: Storage,
}

/// What happened to one pushed record.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "result", rename_all = "snake_case")]
pub enum PushResult {
    /// The server has this version, from this push or from an earlier one that was the
    /// same. `seq` is its sequence number.
    Accepted { seq: u64 },
    /// Refused: the server's version isn't the `base_version`. It is `current_version`,
    /// or 0 if the server has no such record. Pull to get it.
    Stale { current_version: u64 },
    /// Refused: the account would go over its storage limit, or the server is full; see
    /// [`Storage::server_is_full`]. Deletions, and versions no larger than the one they
    /// replace, are never refused for this.
    StorageFull,
    /// A result added after this version of the app. The server never sends it.
    #[serde(other)]
    Unknown,
}

/// How much the account stores, in bytes. Each record counts as its ciphertext and
/// [`STORED_OVERHEAD`]; deleted records count too.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Storage {
    /// Can be over the limit.
    pub used: u64,
    /// How much the account can store now.
    pub limit: u64,
    /// When the limit will be higher. `None` if it stays as it is, or from an older server.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit_grows_in_seconds: Option<u32>,
    /// The server has no room for more from this account, whatever its limit is. That can
    /// pass. Older servers omit this.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub server_is_full: bool,
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ciphertext(len: usize) -> Ciphertext {
        Ciphertext::new(vec![0xFF; len]).unwrap()
    }

    fn record(id: u8, base_version: u64, version: u64) -> PushRecord {
        PushRecord {
            id: RecordId::from_bytes([id; 16]),
            base_version,
            version,
            deleted: false,
            ciphertext: ciphertext(41),
        }
    }

    fn is_valid(records: Vec<PushRecord>) -> bool {
        PushRequest { records }.is_valid()
    }

    #[test]
    fn json_form() {
        let request = PushRequest {
            records: vec![record(1, 0, 3)],
        };
        let json = serde_json::json!({ "records": [{
            "id": "AQEBAQEBAQEBAQEBAQEBAQ",
            "base_version": 0,
            "version": 3,
            "deleted": false,
            "ciphertext": "_".repeat(54) + "8",
        }] });
        assert_eq!(serde_json::to_value(&request).unwrap(), json);
        assert_eq!(
            serde_json::from_value::<PushRequest>(json).unwrap(),
            request
        );

        for (result, json) in [
            (
                PushResult::Accepted { seq: 7 },
                r#"{"result":"accepted","seq":7}"#,
            ),
            (
                PushResult::Stale { current_version: 4 },
                r#"{"result":"stale","current_version":4}"#,
            ),
            (PushResult::StorageFull, r#"{"result":"storage_full"}"#),
        ] {
            assert_eq!(serde_json::to_string(&result).unwrap(), json);
            assert_eq!(serde_json::from_str::<PushResult>(json).unwrap(), result);
        }
        let new: PushResult = serde_json::from_str(r#"{"result":"new_one","why":1}"#).unwrap();
        assert_eq!(new, PushResult::Unknown);
    }

    #[test]
    fn storage_from_an_older_server() {
        let old = r#"{"used":1,"limit":2}"#;
        let storage = Storage {
            used: 1,
            limit: 2,
            limit_grows_in_seconds: None,
            server_is_full: false,
        };
        assert_eq!(serde_json::from_str::<Storage>(old).unwrap(), storage);
        assert_eq!(serde_json::to_string(&storage).unwrap(), old);
        let page = r#"{"vault_id":"AQEBAQEBAQEBAQEBAQEBAQ","records":[],"cursor":0,"more":false}"#;
        let page: PullResponse = serde_json::from_str(page).unwrap();
        assert_eq!(page.vault_id, VaultId::from_bytes([1; 16]));
        assert_eq!(page.storage, None);
    }

    #[test]
    fn versions_must_rise() {
        for (base, version, valid) in [
            (0, 0, false),
            (0, 1, true),
            // Several edits between two syncs.
            (3, 9, true),
            (3, 3, false),
            (3, 2, false),
            (0, MAX_VERSION, true),
            (0, MAX_VERSION + 1, false),
        ] {
            assert_eq!(
                is_valid(vec![record(1, base, version)]),
                valid,
                "{base} {version}"
            );
        }
    }

    #[test]
    fn a_deletion_is_small_and_of_a_known_record() {
        let deletion = |base_version, len| PushRecord {
            deleted: true,
            ciphertext: ciphertext(len),
            ..record(1, base_version, base_version + 1)
        };
        assert!(is_valid(vec![deletion(1, Ciphertext::MAX_DELETION_LEN)]));
        assert!(!is_valid(vec![deletion(
            1,
            Ciphertext::MAX_DELETION_LEN + 1
        )]));
        assert!(!is_valid(vec![deletion(0, 41)]));
    }

    #[test]
    fn batch_limits() {
        assert!(!is_valid(vec![]));
        let records = |count: usize| (0..count).map(|i| record(i as u8, 0, 1)).collect();
        assert!(is_valid(records(MAX_PUSH_RECORDS)));
        assert!(!is_valid(records(MAX_PUSH_RECORDS + 1)));
        assert!(!is_valid(vec![record(1, 0, 1), record(1, 1, 2)]));

        let sized = |id, len| PushRecord {
            ciphertext: ciphertext(len),
            ..record(id, 0, 1)
        };
        let max = Ciphertext::MAX_LEN;
        let rest = MAX_BATCH_BYTES - 2 * max;
        assert!(is_valid(vec![sized(1, max), sized(2, max), sized(3, rest)]));
        assert!(!is_valid(vec![
            sized(1, max),
            sized(2, max),
            sized(3, rest + 1)
        ]));
    }

    #[test]
    fn the_longest_valid_push_fits_in_a_body() {
        let records: Vec<_> = (0..MAX_PUSH_RECORDS)
            .map(|i| PushRecord {
                ciphertext: ciphertext(MAX_BATCH_BYTES / MAX_PUSH_RECORDS),
                ..record(i as u8, MAX_VERSION - 1, MAX_VERSION)
            })
            .collect();
        let request = PushRequest { records };
        assert!(request.is_valid());
        assert!(serde_json::to_string(&request).unwrap().len() <= MAX_PUSH_BODY);
    }
}
