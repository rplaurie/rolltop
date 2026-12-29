//! Syncing encrypted records, against the Worker in `cf dev`. Run these tests with
//! `scripts/test-server.sh`.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Barrier;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::Duration;

use common::*;
use rolltop_crypto::{RECORD_OVERHEAD, RecordKey, open_record, seal_record};
use rolltop_wire::ApiError;
use rolltop_wire::account::{ChangePasswordFinishResponse, Session, path as account_path};
use rolltop_wire::live::Event;
use rolltop_wire::vault::*;
use serde_json::{Value, json};

mod common;

// ---- The app's part ----

fn new_session() -> Session {
    sign_up(new_identity()).session
}

fn id(number: usize) -> RecordId {
    let mut id = [0xA5; 16];
    id[..8].copy_from_slice(&(number as u64).to_be_bytes());
    RecordId::from_bytes(id)
}

/// A record of `len` bytes that nobody can open. No two have the same contents.
fn record_of_len(number: usize, base_version: u64, version: u64, len: usize) -> PushRecord {
    let plaintext = vec![b'x'; len - RECORD_OVERHEAD];
    let sealed = seal_record(&RecordKey::generate(), &[0; 16], version, &plaintext);
    PushRecord {
        id: id(number),
        base_version,
        version,
        deleted: false,
        ciphertext: Ciphertext::new(sealed).unwrap(),
    }
}

fn record(number: usize, base_version: u64, version: u64) -> PushRecord {
    record_of_len(number, base_version, version, 100)
}

fn deletion(number: usize, base_version: u64, version: u64) -> PushRecord {
    PushRecord {
        deleted: true,
        ..record(number, base_version, version)
    }
}

fn push(session: &Session, records: &[PushRecord]) -> Vec<PushResult> {
    push_with_storage(session, records).results
}

fn push_with_storage(session: &Session, records: &[PushRecord]) -> PushResponse {
    let records = records.to_vec();
    post_as(session, path::PUSH, &PushRequest { records }).unwrap()
}

fn pull(session: &Session, cursor: u64) -> PullResponse {
    post_as(session, path::PULL, &PullRequest { cursor }).unwrap()
}

/// What a Mac has: the latest version of each record, and how far it has pulled.
#[derive(Default)]
struct Mac {
    records: BTreeMap<[u8; 16], Record>,
    cursor: u64,
}

impl Mac {
    /// Pulls one page. Returns whether there are more.
    fn pull_page(&mut self, session: &Session) -> bool {
        let page = pull(session, self.cursor);
        assert!(page.cursor >= self.cursor);
        assert_eq!(page.records.is_empty(), page.cursor == self.cursor);
        self.cursor = page.cursor;
        for record in page.records {
            let old = self.records.insert(*record.id.as_bytes(), record.clone());
            assert!(old.is_none_or(|old| old.version < record.version));
        }
        page.more
    }

    fn pull_all(&mut self, session: &Session) {
        while self.pull_page(session) {}
    }
}

/// What a pull gives for a pushed record.
fn stored(record: &PushRecord) -> Record {
    Record {
        id: record.id.clone(),
        version: record.version,
        deleted: record.deleted,
        ciphertext: record.ciphertext.clone(),
    }
}

fn accepted(seq: u64) -> PushResult {
    PushResult::Accepted { seq }
}

fn stale(current_version: u64) -> PushResult {
    PushResult::Stale { current_version }
}

/// Runs `action` on 8 threads at the same moment, with the numbers 0 to 7.
fn at_once<T: Send>(action: impl Fn(usize) -> T + Sync) -> Vec<T> {
    let barrier = Barrier::new(8);
    thread::scope(|scope| {
        let threads: Vec<_> = (0..8)
            .map(|number| {
                let (barrier, action) = (&barrier, &action);
                scope.spawn(move || {
                    barrier.wait();
                    action(number)
                })
            })
            .collect();
        threads.into_iter().map(|t| t.join().unwrap()).collect()
    })
}

/// One number from the account's vault.
fn vault_number(session: &Session, query: &str) -> u64 {
    vault_sql(session, query)[0][0].as_u64().unwrap()
}

// ---- Tests ----

/// Without the storage, which has the seconds until the limit grows.
fn contents(pulled: PullResponse) -> (VaultId, Vec<Record>, u64) {
    (pulled.vault_id, pulled.records, pulled.cursor)
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_pulled_record_opens_as_the_version_it_was_sealed_as() {
    assert_eq!(Ciphertext::MIN_LEN, RECORD_OVERHEAD);
    let (session, key) = (new_session(), RecordKey::generate());
    let sealed = |base_version, version, text: &[u8]| {
        let sealed = seal_record(&key, id(1).as_bytes(), version, text);
        PushRecord {
            ciphertext: Ciphertext::new(sealed).unwrap(),
            ..record(1, base_version, version)
        }
    };
    let assert_pulls = |cursor, version, text: &[u8]| {
        let page = pull(&session, cursor);
        assert_eq!((page.records.len(), page.more), (1, false));
        let record = &page.records[0];
        assert_eq!((&record.id, record.version), (&id(1), version));
        let sealed = record.ciphertext.as_bytes();
        let opened = open_record(&key, record.id.as_bytes(), version, sealed).unwrap();
        assert_eq!(opened, text);
        page.cursor
    };

    assert_eq!(pull(&session, 0).records, vec![]);
    // Saved a few times before the first push, and between that and the second.
    push(&session, &[sealed(0, 3, b"Dear Charles")]);
    let cursor = assert_pulls(0, 3, b"Dear Charles");
    push(&session, &[sealed(3, MAX_VERSION, b"Dear Mary")]);
    let cursor = assert_pulls(cursor, MAX_VERSION, b"Dear Mary");
    let nothing_new = pull(&session, cursor);
    assert_eq!(nothing_new.records, vec![]);
    assert_eq!((nothing_new.cursor, nothing_new.more), (cursor, false));
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_stale_record_does_not_stop_the_others() {
    let session = new_session();
    let first = [record(1, 0, 1), record(2, 0, 5)];
    assert_eq!(push(&session, &first), [accepted(1), accepted(2)]);

    let second = [
        record(1, 1, 2),
        record(2, 4, 6),     // From a version that isn't the current one.
        record(2 + 1, 7, 8), // The server never had this one.
        record(4, 0, 1),
    ];
    assert_eq!(
        push(&session, &second),
        [accepted(3), stale(5), stale(0), accepted(4)]
    );
    // Neither the same version from another Mac, nor a new record under a used id.
    let third = [record(1, 1, 2), record(2, 0, 9)];
    assert_eq!(push(&session, &third), [stale(2), stale(5)]);

    let page = pull(&session, 0);
    let expected = [&first[1], &second[0], &second[3]].map(stored);
    assert_eq!(page.records, expected);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn repeating_a_push_changes_nothing() {
    let session = new_session();
    push(&session, &[record(3, 0, 1)]);
    let lost = [record(1, 0, 2), record(2, 0, 1), deletion(3, 1, 2)];
    let answer = push_with_storage(&session, &lost);
    assert_eq!(answer.results, [accepted(2), accepted(3), accepted(4)]);
    let before = pull(&session, 0);

    let again = push_with_storage(&session, &lost);
    assert_eq!(again.results, answer.results);
    assert_eq!(again.storage.used, answer.storage.used);
    // Together with a record that didn't get there the first time.
    let more = [lost[0].clone(), record(4, 0, 1), lost[2].clone()];
    assert_eq!(
        push(&session, &more),
        [accepted(2), accepted(5), accepted(4)]
    );
    let after = pull(&session, 0);
    assert_eq!(after.records[..3], before.records);
    assert_eq!(after.records.len(), 4);

    // Another Mac was faster. Its version stays.
    let newer = record(1, 2, 3);
    push(&session, std::slice::from_ref(&newer));
    assert_eq!(push(&session, &lost[..1]), [stale(3)]);
    assert_eq!(pull(&session, 5).records, [stored(&newer)]);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn one_of_several_simultaneous_edits_wins() {
    let session = new_session();
    push(&session, &[record(1, 0, 1)]);
    let edits: Vec<_> = (0..8).map(|_| record(1, 1, 2)).collect();
    let results = at_once(|i| push(&session, &edits[i..=i])[0]);
    let winners: Vec<_> = (0..8).filter(|i| results[*i] == accepted(2)).collect();
    assert_eq!(winners.len(), 1, "{results:?}");
    assert_eq!(results.iter().filter(|r| **r == stale(2)).count(), 7);
    let page = pull(&session, 0);
    assert_eq!(page.records, [stored(&edits[winners[0]])]);

    // The same push several times at once is one change.
    let same = [record(1, 2, 3), record(2, 0, 1)];
    for results in at_once(|_| push(&session, &same)) {
        assert_eq!(results, [accepted(3), accepted(4)]);
    }
}

/// Several Macs push at once while others pull. Nobody may miss a record, whenever they
/// looked.
#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_pull_during_simultaneous_pushes_misses_nothing() {
    const PUSHES: usize = 6;
    const RECORDS: usize = 5;
    let session = new_session();
    let done = AtomicBool::new(false);
    let watch = || {
        let mut mac = Mac::default();
        // One more round after the last push.
        while !done.load(Ordering::SeqCst) {
            mac.pull_all(&session);
        }
        mac.pull_all(&session);
        mac
    };

    let (seqs, watchers) = thread::scope(|scope| {
        let watchers = [scope.spawn(watch), scope.spawn(watch)];
        let seqs = at_once(|mac| {
            let mut seqs = vec![];
            for push_number in 0..PUSHES {
                let first = (mac * PUSHES + push_number) * RECORDS;
                let records: Vec<_> = (first..first + RECORDS).map(|n| record(n, 0, 1)).collect();
                for result in push(&session, &records) {
                    let PushResult::Accepted { seq } = result else {
                        panic!("{result:?}")
                    };
                    seqs.push(seq);
                }
            }
            seqs
        });
        done.store(true, Ordering::SeqCst);
        (seqs, watchers.map(|w| w.join().unwrap()))
    });

    let total = 8 * PUSHES * RECORDS;
    let seqs: BTreeSet<_> = seqs.into_iter().flatten().collect();
    assert_eq!(seqs, (1..=total as u64).collect());
    for mac in watchers {
        assert_eq!(mac.records.len(), total);
        assert_eq!(mac.cursor, total as u64);
    }
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn records_that_change_between_pages_are_not_lost() {
    let session = new_session();
    let total = 2 * MAX_PULL_RECORDS + 50;
    let mut latest: BTreeMap<usize, PushRecord> =
        (0..total).map(|n| (n, record(n, 0, 1))).collect();
    let all: Vec<_> = latest.values().cloned().collect();
    for records in all.chunks(MAX_PUSH_RECORDS) {
        push(&session, records);
    }

    let mut mac = Mac::default();
    assert!(mac.pull_page(&session));
    assert_eq!(mac.records.len(), MAX_PULL_RECORDS);
    // One the Mac has, the last one it got, the next one, one deleted, and a new one.
    let changes = [
        record(3, 1, 2),
        record(MAX_PULL_RECORDS - 1, 1, 2),
        record(MAX_PULL_RECORDS, 1, 2),
        deletion(MAX_PULL_RECORDS + 7, 1, 2),
        record(total, 0, 1),
    ];
    assert!(
        push(&session, &changes)
            .iter()
            .all(|r| matches!(r, PushResult::Accepted { .. }))
    );
    for change in changes {
        let number = u64::from_be_bytes(change.id.as_bytes()[..8].try_into().unwrap());
        latest.insert(number as usize, change);
    }

    let mut pages = 1;
    while mac.pull_page(&session) {
        pages += 1;
    }
    assert_eq!(pages + 1, 3);
    let expected: Vec<_> = latest.values().map(stored).collect();
    assert_eq!(mac.records.into_values().collect::<Vec<_>>(), expected);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn the_longest_notes_fit() {
    // A note of 1 MiB, every fourth character of which is a line break: 2 bytes in JSON.
    let text = "abc\n".repeat(1024 * 1024 / 4);
    let payload = json!({ "kind": "note", "parent_id": null, "title": "", "body": text });
    let payload = serde_json::to_vec(&payload).unwrap();
    assert!(payload.len() + RECORD_OVERHEAD < Ciphertext::MAX_LEN);

    let session = new_session();
    make_older(&session, 2);
    let longest = |number| record_of_len(number, 0, 1, Ciphertext::MAX_LEN);
    let rest = MAX_BATCH_BYTES - 2 * Ciphertext::MAX_LEN;
    let records = [longest(1), longest(2), record_of_len(3, 0, 1, rest)];
    assert_eq!(
        push(&session, &records),
        [accepted(1), accepted(2), accepted(3)]
    );
    let longest = "SELECT max(length(ciphertext)) FROM records";
    assert_eq!(vault_number(&session, longest), Ciphertext::MAX_LEN as u64);

    // The page ends before it would be too large.
    let page = pull(&session, 0);
    assert_eq!((page.cursor, page.more), (2, true));
    assert_eq!(page.records, [stored(&records[0]), stored(&records[1])]);
    let page = pull(&session, 2);
    assert_eq!((page.cursor, page.more), (3, false));
    assert_eq!(page.records, [stored(&records[2])]);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_deleted_record_stays_deleted() {
    let session = new_session();
    push(&session, &[record_of_len(1, 0, 1, 50_000), record(2, 0, 1)]);
    let mut offline = Mac::default();
    offline.pull_all(&session);

    let marker = deletion(1, 1, 2);
    let answer = push_with_storage(&session, std::slice::from_ref(&marker));
    assert_eq!(answer.results, [accepted(3)]);
    // The contents are gone, and make room.
    assert_eq!(answer.storage.used, 2 * (100 + 200));

    // The Mac that was offline edited the note, and pushes before it pulls.
    assert_eq!(push(&session, &[record(1, 1, 2)]), [stale(2)]);
    assert_eq!(push(&session, &[record(1, 1, 7)]), [stale(2)]);
    assert_eq!(push(&session, &[record(1, 0, 1)]), [stale(2)]);
    offline.pull_all(&session);
    assert_eq!(offline.records[id(1).as_bytes()], stored(&marker));
    // A new Mac hears of it too.
    assert_eq!(pull(&session, 0).records[1], stored(&marker));

    // Bringing it back is possible, but only on purpose.
    let restored = record(1, 2, 3);
    assert_eq!(
        push(&session, std::slice::from_ref(&restored)),
        [accepted(4)]
    );
    assert_eq!(pull(&session, 3).records, [stored(&restored)]);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn an_account_reaches_only_its_own_records() {
    let (ada, eve) = (new_session(), new_session());
    let notes = [record(1, 0, 4), record(2, 0, 1)];
    push(&ada, &notes);
    let before = contents(pull(&ada, 0));

    // Eve knows the ids and versions, and learns nothing, not even that they exist.
    assert_eq!(pull(&eve, 0).records, vec![]);
    let attempts = [record(1, 4, 5), deletion(2, 1, 2)];
    assert_eq!(push(&eve, &attempts), [stale(0), stale(0)]);
    // The same id is a record of her own.
    let own = record(1, 0, 9);
    assert_eq!(push(&eve, std::slice::from_ref(&own)), [accepted(1)]);
    assert_eq!(pull(&eve, 0).records, [stored(&own)]);
    // Repeating Ada's push, ciphertext and all, tells her nothing either.
    assert_eq!(push(&eve, &notes), [stale(9), accepted(2)]);

    assert_eq!(contents(pull(&ada, 0)), before);
    assert_eq!(push(&ada, &[record(1, 4, 5)]), [accepted(3)]);

    // Each has a database of its own, and the shared one has no records at all.
    let stored = "SELECT count(*), min(hex(ciphertext)) FROM records";
    let contents = |sealed: &PushRecord| hex(sealed.ciphertext.as_bytes());
    let smallest = contents(&own).min(contents(&notes[1]));
    assert_eq!(vault_sql(&eve, stored), [[json!(2), json!(smallest)]]);
    assert_eq!(vault_number(&ada, "SELECT count(*) FROM records"), 2);
    let tables = "SELECT count(*) FROM sqlite_schema
                  WHERE sql LIKE '%ciphertext%' OR name IN ('vaults', 'vault_records')";
    assert_eq!(sql(tables), [[json!(0)]]);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_vault_keeps_its_id() {
    let account = sign_up(new_identity());
    let session = &account.session;
    let id = pull(session, 0).vault_id;
    push(session, &[record(1, 0, 1)]);
    let other_mac = sign_in(&account.identity, PASSWORD).unwrap().0.session;
    assert_eq!(pull(&other_mac, 1).vault_id, id);
    assert_ne!(pull(&new_session(), 0).vault_id, id);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn an_ended_session_reaches_no_vault() {
    let account = sign_up(new_identity());
    let first = &account.session;
    let assert_ended = |session: &Session| {
        let pulled: Result<PullResponse, _> =
            post_as(session, path::PULL, &PullRequest { cursor: 0 });
        assert_eq!(pulled, Err(ApiError::Unauthorized));
        let records = vec![record(2, 0, 1)];
        let pushed: Result<PushResponse, _> =
            post_as(session, path::PUSH, &PushRequest { records });
        assert_eq!(pushed, Err(ApiError::Unauthorized));
    };
    push(first, &[record(1, 0, 1)]);
    let second = sign_in(&account.identity, PASSWORD).unwrap().0.session;
    sign_out(&second).unwrap();
    assert_ended(&second);

    // Another Mac changes the password.
    let third = sign_in(&account.identity, PASSWORD).unwrap().0.session;
    let change = prepare_change(&third, PASSWORD, "another good password");
    let changed: ChangePasswordFinishResponse =
        post_as(&third, account_path::CHANGE_PASSWORD_FINISH, &change).unwrap();
    assert_ended(first);
    assert_ended(&third);
    assert_eq!(pull(&changed.session, 0).records.len(), 1);
}

/// Nothing in the server deletes accounts yet, so this does it in the database.
#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_deleted_accounts_vault_is_emptied_for_good() {
    let (gone, stays) = (new_session(), new_session());
    for session in [&gone, &stays] {
        push(session, &[record(1, 0, 1), record(2, 0, 1)]);
    }
    let before = contents(pull(&stays, 0));
    let is_gone = format!("hex(id) = '{}'", hex(gone.account_id.as_bytes()));
    let waiting = || sql(&format!("SELECT 1 FROM deleted_accounts WHERE {is_gone}")).len();
    let size = |session: &Session| {
        let account = hex(session.account_id.as_bytes());
        sql(&format!(
            "SELECT bytes FROM vault_sizes WHERE hex(account_id) = '{account}'"
        ))
    };
    wait_until("the size is noted", || size(&gone).len() == 1);
    // To play a request that passed the check of its session before all this.
    let saved = [("accounts", "id"), ("sessions", "account_id")].map(|(table, column)| {
        let account = hex(gone.account_id.as_bytes());
        sql(&format!(
            "CREATE TABLE saved_{table} AS SELECT * FROM {table} WHERE hex({column}) = '{account}'"
        ));
        [
            format!("INSERT INTO {table} SELECT * FROM saved_{table}"),
            format!("DROP TABLE saved_{table}"),
        ]
    });

    // The first try fails.
    vault_sql(&gone, "CREATE TABLE broken (x)");
    sql(&format!("DELETE FROM accounts WHERE {is_gone}"));
    assert_eq!((waiting(), size(&gone).len()), (1, 0));
    run_hourly_job();
    assert_eq!(waiting(), 1);
    let count = "SELECT count(*) FROM records";
    assert_eq!(vault_number(&gone, count), 2);
    vault_sql(&gone, "DROP TABLE broken");
    run_hourly_job();
    assert_eq!(waiting(), 0);
    assert_eq!(vault_number(&gone, count), 0);

    // The late request finds the session, but changes nothing and learns nothing.
    for statement in saved.as_flattened() {
        sql(statement);
    }
    let records = vec![record(3, 0, 1)];
    let late: Result<PushResponse, _> = post_as(&gone, path::PUSH, &PushRequest { records });
    assert_eq!(late, Err(ApiError::Unauthorized));
    let late: Result<PullResponse, _> = post_as(&gone, path::PULL, &PullRequest { cursor: 0 });
    assert_eq!(late, Err(ApiError::Unauthorized));
    assert_eq!(vault_number(&gone, count), 0);
    // Emptying it again does no harm, and the other account never noticed.
    sql(&format!("DELETE FROM accounts WHERE {is_gone}"));
    run_hourly_job();
    assert_eq!(waiting(), 0);
    assert_eq!(contents(pull(&stays, 0)), before);
    assert_eq!(push(&stays, &[record(3, 0, 1)]), [accepted(3)]);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_full_account_can_still_shrink() {
    let session = new_session();
    let first = [record(1, 0, 1), record(2, 0, 1)];
    let answer = push_with_storage(&session, &first);
    assert_eq!(answer.storage.used, 2 * (100 + 200));
    let sum = "SELECT sum(size) FROM records";
    assert_eq!(vault_number(&session, sum), answer.storage.used);

    // As if there were more records: room for one more of 100 bytes, and 50 bytes.
    let used = answer.storage.limit - 350;
    vault_sql(&session, &format!("UPDATE vault SET used = {used}"));
    let records = [
        record_of_len(3, 0, 1, 151),
        record_of_len(1, 1, 2, 451),
        record(4, 0, 1),
        record(5, 0, 1),
        // No longer than before.
        record(1, 1, 2),
    ];
    // An id can be in a push only once.
    let answer = push_with_storage(&session, &records[..4]);
    let full = PushResult::StorageFull;
    assert_eq!(answer.results, [full, full, accepted(3), full]);
    assert_eq!(answer.storage.used, used + 300);
    assert_eq!(push(&session, &records[4..]), [accepted(4)]);

    // Even over the limit, and even if the marker is longer than the record was.
    let limit = answer.storage.limit;
    vault_sql(&session, &format!("UPDATE vault SET used = {limit} + 1000"));
    let long_marker = PushRecord {
        deleted: true,
        ..record_of_len(2, 1, 2, 200)
    };
    assert_eq!(push(&session, &[long_marker]), [accepted(5)]);
    assert_eq!(push(&session, &[record(6, 0, 1)]), [full]);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn malformed_requests_are_refused() {
    let session = new_session();
    let token = session.token.to_text();
    for path in [path::PULL, path::PUSH] {
        let answer = send("POST", &(server() + path), None, "nonsense");
        assert_eq!(parse::<Value>(&answer), Err(ApiError::Unauthorized));
    }

    let twice = vec![record(1, 0, 1), record(1, 1, 2)];
    let invalid = |records| serde_json::to_string(&PushRequest { records }).unwrap();
    let mut long_ciphertext = json!(PushRequest {
        records: vec![record(1, 0, 1)]
    });
    long_ciphertext["records"][0]["ciphertext"] = "A".repeat(1_950_000).into();
    for (path, body) in [
        (path::PULL, "{}".into()),
        (path::PULL, r#"{"cursor":-1}"#.into()),
        // Pulling keeps the small limit.
        (
            path::PULL,
            format!(r#"{{"cursor":0,"x":"{}"}}"#, "A".repeat(10_000)),
        ),
        (path::PUSH, "nonsense".into()),
        (path::PUSH, invalid(vec![])),
        (path::PUSH, invalid(twice)),
        (path::PUSH, invalid(vec![record(1, 0, 1), record(2, 5, 5)])),
        (path::PUSH, long_ciphertext.to_string()),
        (
            path::PUSH,
            format!(r#"{{"records":[],"x":"{}"}}"#, "A".repeat(MAX_PUSH_BODY)),
        ),
    ] {
        let answer = send("POST", &(server() + path), Some(&token), &body);
        let start = &body[..body.len().min(60)];
        assert_eq!(
            parse::<Value>(&answer),
            Err(ApiError::InvalidRequest),
            "{path} {start}"
        );
    }
    assert_eq!(pull(&session, 0).records, vec![]);

    let ahead: Result<PullResponse, _> = post_as(&session, path::PULL, &PullRequest { cursor: 1 });
    assert_eq!(ahead, Err(ApiError::CursorAhead));
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn records_are_not_logged() {
    let session = new_session();
    let records = [record(777_777, 0, 1)];
    push(&session, &records);
    push(&session, &[record(777_777, 0, 2)]);
    pull(&session, 0);
    // `cf dev` writes its log a little later. Once this request is there, so are the
    // ones before it.
    let last = "/after-the-requests-to-look-for";
    send("GET", &(server() + last), None, "");
    let read_log = || std::fs::read_to_string(variable("ROLLTOP_TEST_LOG")).unwrap();
    let written = (0..100).any(|_| {
        thread::sleep(Duration::from_millis(50));
        read_log().contains(last)
    });
    let log = read_log();
    assert!(written && log.contains(path::PUSH) && log.contains(path::PULL));
    for text in [
        records[0].id.to_text(),
        hex(records[0].id.as_bytes()),
        records[0].ciphertext.to_text(),
        hex(&records[0].ciphertext.as_bytes()[..16]),
    ] {
        assert!(!log.to_uppercase().contains(&text.to_uppercase()));
    }
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_push_tells_the_other_macs() {
    let account = sign_up(new_identity());
    let session = &account.session;
    let others = [(); 2].map(|()| sign_in(&account.identity, PASSWORD).unwrap().0.session);
    let mut pusher = Socket::open(session).unwrap();
    let mut sockets = others.each_ref().map(|s| Socket::open(s).unwrap());
    let mut stranger = Socket::open(&new_session()).unwrap();

    let first = record(1, 0, 1);
    // The second push repeats the first, as after a lost answer.
    for _ in 0..2 {
        assert_eq!(push(session, std::slice::from_ref(&first)), [accepted(1)]);
        for socket in &mut sockets {
            // Not even how many, or whose push it was.
            assert_eq!(socket.text(), r#"{"event":"records_changed"}"#);
        }
    }

    // Nothing was stored, so there is no event. The next one is for the next push.
    assert_eq!(push(session, &[record(1, 0, 1)]), [stale(1)]);
    thread::sleep(Duration::from_millis(200));
    // One accepted record is enough.
    let both = [record(1, 0, 1), record(2, 0, 1)];
    assert_eq!(push(session, &both), [stale(1), accepted(2)]);
    for socket in &mut sockets {
        assert_eq!(socket.event(), Event::RecordsChanged);
        socket.assert_quiet();
    }
    pusher.assert_quiet();
    stranger.assert_quiet();

    // A Mac that doesn't have a live connection itself tells the others too.
    drop(pusher);
    push(session, &[record(3, 0, 1)]);
    let [mut one, mut two] = sockets;
    assert_eq!(one.event(), Event::RecordsChanged);
    assert_eq!(two.event(), Event::RecordsChanged);
    push(&others[0], &[record(4, 0, 1)]);
    assert_eq!(two.event(), Event::RecordsChanged);
    one.assert_quiet();
}
