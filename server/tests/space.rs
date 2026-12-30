//! How much an account, a network and everybody together can store, against the Worker in
//! `cf dev`. Run these tests with `scripts/test-server.sh`.

use std::sync::Barrier;
use std::thread;

use common::*;
use rolltop_crypto::{AccountMasterKey, RecordKey, RecoveryKey};
use rolltop_wire::account::path as account_path;
use rolltop_wire::account::*;
use rolltop_wire::opaque::*;
use rolltop_wire::usage::{self, StorageGrowth, UsageRequest, UsageResponse};
use rolltop_wire::vault::*;
use rolltop_wire::{ApiError, Identity};

mod common;

const DAY: u32 = 86_400;

fn new_session() -> Session {
    sign_up(new_identity()).session
}

fn record(number: u8, base_version: u64, len: usize) -> PushRecord {
    PushRecord {
        id: RecordId::from_bytes([number; 16]),
        base_version,
        version: base_version + 1,
        deleted: false,
        ciphertext: Ciphertext::new(vec![number; len]).unwrap(),
    }
}

fn deletion(number: u8, base_version: u64) -> PushRecord {
    PushRecord {
        deleted: true,
        ..record(number, base_version, 100)
    }
}

fn try_push(session: &Session, records: &[PushRecord]) -> Result<PushResponse, ApiError> {
    let records = records.to_vec();
    post_as(
        session,
        rolltop_wire::vault::path::PUSH,
        &PushRequest { records },
    )
}

fn push(session: &Session, records: &[PushRecord]) -> PushResponse {
    try_push(session, records).unwrap()
}

fn pull(session: &Session) -> PullResponse {
    post_as(
        session,
        rolltop_wire::vault::path::PULL,
        &PullRequest { cursor: 0 },
    )
    .unwrap()
}

fn is_accepted(result: &PushResult) -> bool {
    matches!(result, PushResult::Accepted { .. })
}

/// Runs `action` on `count` threads at the same moment.
fn at_once<T: Send>(count: usize, action: impl Fn(usize) -> T + Sync) -> Vec<T> {
    let barrier = Barrier::new(count);
    thread::scope(|scope| {
        let threads: Vec<_> = (0..count)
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

/// The last request of a sign-up, made without the first: the upload comes from a server key
/// of the attacker's own. The server can't tell.
fn forged_sign_up() -> SignUpFinishRequest {
    let own_setup = ServerSetup::new(&mut OsRng);
    let start = ClientRegistration::start(&mut OsRng, b"anything").unwrap();
    let response = ServerRegistration::start(&own_setup, start.message, b"anything").unwrap();
    let finish = start
        .state
        .finish(
            &mut OsRng,
            b"anything",
            response.message,
            client_registration_parameters(),
        )
        .unwrap();
    let (amk, recovery_key) = (AccountMasterKey::generate(), RecoveryKey::generate());
    SignUpFinishRequest {
        identity: new_identity(),
        registration_upload: Message(finish.message),
        amk_wrapped_by_password: wrapped(amk.wrap_with_password(&finish.export_key).unwrap()),
        amk_wrapped_by_recovery_key: wrapped(amk.wrap_with_recovery_key(&recovery_key)),
        recovery_verifier: RecoveryVerifier::new(recovery_key.proof().verifier().to_vec()).unwrap(),
        wrapped_vault_key: wrapped(amk.wrap_vault_key(&RecordKey::generate())),
    }
}

fn start_sign_up(identity: &Identity) -> Result<SignUpStartResponse, ApiError> {
    let start = ClientRegistration::start(&mut OsRng, b"anything").unwrap();
    let request = SignUpStartRequest {
        identity: identity.clone(),
        registration_request: Message(start.message),
    };
    post(account_path::SIGN_UP_START, &request)
}

fn finish_sign_up(request: &SignUpFinishRequest) -> Result<Session, ApiError> {
    post(account_path::SIGN_UP_FINISH, request).map(|answer: SignUpFinishResponse| answer.session)
}

// ---- Tests ----

/// The attack from the code review: accounts from the last step alone, all with the same
/// upload, that store as much as they like.
#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn one_network_cannot_make_many_accounts() {
    let clock = Clock::hold();
    let mut request = forged_sign_up();
    move_to("2001:db8:78:100::1");
    assert_eq!(finish_sign_up(&request), Err(ApiError::AttemptExpired));
    // The first step for someone else doesn't help.
    start_sign_up(&new_identity()).unwrap();
    assert_eq!(finish_sign_up(&request), Err(ApiError::AttemptExpired));

    // 40 a day, also for someone who has all of a /48.
    let mut made = 0;
    let refused = loop {
        move_to(format!("2001:db8:78:{:x}00::1", 2 + made / 10));
        request.identity = new_identity();
        start_sign_up(&request.identity).unwrap();
        match finish_sign_up(&request) {
            Ok(_) => made += 1,
            refused => break refused.map(|_| ()),
        }
    };
    assert_eq!(made, 40);
    assert_about(wait(refused), DAY / 40);

    // Another network isn't affected, and this one can go on later. What the first step left
    // is still there after a few days, but not for ever.
    move_to("2001:db8:79:100::1");
    start_sign_up(&new_identity()).unwrap();
    clock.advance(6 * DAY);
    finish_sign_up(&request).unwrap();
    request.identity = new_identity();
    start_sign_up(&request.identity).unwrap();
    clock.advance(7 * DAY);
    assert_eq!(finish_sign_up(&request), Err(ApiError::AttemptExpired));
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn the_quota_grows_with_the_accounts_age() {
    let session = new_session();
    let storage = pull(&session).storage.unwrap();
    assert_eq!((storage.used, storage.limit), (0, 2_000_000));
    assert!(!storage.server_is_full);
    let grows_in = storage.limit_grows_in_seconds.unwrap();
    assert!((DAY - 60..=DAY).contains(&grows_in), "{grows_in}");

    let big = [record(1, 0, 1_200_000), record(2, 0, 1_200_000)];
    let answer = push(&session, &big);
    assert!(is_accepted(&answer.results[0]));
    assert_eq!(answer.results[1], PushResult::StorageFull);
    assert_eq!(answer.storage.used, 1_200_200);
    make_older(&session, 1);
    assert!(is_accepted(&push(&session, &big[1..]).results[0]));
    assert_eq!(pull(&session).storage.unwrap().limit, 3_000_000);

    make_older(&session, 97);
    let storage = pull(&session).storage.unwrap();
    assert_eq!(storage.limit, 100_000_000);
    assert_eq!(storage.limit_grows_in_seconds, None);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn an_account_sees_how_much_it_stores() {
    let (session, other) = (new_session(), new_session());
    let ask = |session: &Session| -> UsageResponse {
        post_as(session, usage::PATH, &UsageRequest {}).unwrap()
    };
    let growth = StorageGrowth {
        per_day: 1_000_000,
        up_to: 100_000_000,
    };
    assert_eq!(ask(&session).storage_growth, Some(growth));
    // Always what a push is told, which is what the quota is compared with.
    let answer = push(&session, &[record(1, 0, 900_000), record(2, 0, 100)]);
    assert_eq!(answer.storage.used, 900_500);
    let answer = push(&session, &[deletion(1, 1)]);
    let storage = ask(&session).storage;
    assert_eq!(storage.used, answer.storage.used);
    assert_eq!(storage.limit, 2_000_000);
    assert!(storage.limit_grows_in_seconds.is_some());
    assert_eq!(ask(&other).storage.used, 0);

    make_older(&session, 97);
    assert_eq!(ask(&session).storage.limit, 99_000_000);
    assert_eq!(ask(&session).storage_growth, Some(growth));
    make_older(&session, 1);
    let usage = ask(&session);
    assert_eq!(usage.storage.limit, 100_000_000);
    assert_eq!(usage.storage.limit_grows_in_seconds, None);
    assert_eq!(usage.storage_growth, None);
}

/// As for the accounts that were there before there was a quota.
#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn an_account_over_its_quota_can_read_delete_and_shrink() {
    let session = new_session();
    make_older(&session, 98);
    let first: Vec<_> = (1..=4).map(|n| record(n, 0, 1_000_000)).collect();
    for records in first.chunks(2) {
        assert!(push(&session, records).results.iter().all(is_accepted));
    }
    // Now it is 3 days old: 5 MB, and then 1 day: 3 MB.
    let younger = format!(
        "UPDATE accounts SET created_at = unixepoch() - 86400 WHERE hex(id) = '{}'",
        hex(session.account_id.as_bytes())
    );
    sql(&younger);
    let page = pull(&session);
    let storage = page.storage.unwrap();
    assert_eq!((storage.used, storage.limit), (4_000_800, 3_000_000));
    assert!(page.records.len() >= 2 && page.more);

    let full = PushResult::StorageFull;
    let answer = push(&session, &[record(5, 0, 100), record(1, 1, 1_000_001)]);
    assert_eq!(answer.results, [full, full]);
    let answer = push(&session, &[record(1, 1, 900_000), deletion(2, 1)]);
    assert!(answer.results.iter().all(is_accepted));
    assert_eq!(answer.storage.used, 2_900_000 + 100 + 4 * 200);
    assert!(is_accepted(
        &push(&session, &[record(5, 0, 100)]).results[0]
    ));
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn simultaneous_pushes_do_not_get_past_the_quota() {
    let session = new_session();
    // Three fit.
    let answers = at_once(8, |i| push(&session, &[record(i as u8, 0, 600_000)]));
    let accepted = answers.iter().filter(|a| is_accepted(&a.results[0]));
    assert_eq!(accepted.count(), 3);
    let storage = pull(&session).storage.unwrap();
    assert_eq!(storage.used, 3 * 600_200);

    // The same record made larger, from several Macs.
    let answers = at_once(8, |_| push(&session, &[record(9, 0, 150_000)]));
    let used = pull(&session).storage.unwrap().used;
    assert_eq!(used, 3 * 600_200 + 150_200, "{answers:?}");
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn the_young_accounts_of_a_network_can_add_50_mb_a_day() {
    let _clock = Clock::hold();
    let sessions: Vec<_> = (0..3)
        .map(|i| {
            // One /48.
            move_to(format!("2001:db8:80:{i}00::1"));
            let session = new_session();
            make_older(&session, 20);
            session
        })
        .collect();
    let largest = |number| {
        [
            record(number, 0, 1_450_000),
            record(100 + number, 0, 1_450_000),
        ]
    };
    let mut pushes = 0;
    let refused = loop {
        let session = &sessions[pushes / 7];
        match try_push(session, &largest(pushes as u8)) {
            Ok(answer) => assert!(answer.results.iter().all(is_accepted)),
            refused => break refused,
        }
        pushes += 1;
    };
    assert_eq!(pushes, 50_000_000 / 2_900_400);
    wait(refused);
    // Growing a small record is the same.
    let last = &sessions[2];
    wait(try_push(last, &[record(200, 0, 1_450_000)]));
    // But saving again and deleting go on.
    let again = push(last, &[record(14, 1, 1_450_000), deletion(114, 1)]);
    assert!(again.results.iter().all(is_accepted));

    // Someone who has been there for long isn't held up, and neither is another network.
    let old = new_session();
    make_older(&old, 98);
    assert!(is_accepted(
        &push(&old, &[record(1, 0, 1_450_000)]).results[0]
    ));
    move_to("2001:db8:81::1");
    assert!(is_accepted(&push(last, &largest(50)).results[0]));
}

/// All on the server that nothing else uses.
#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_full_server_refuses_new_accounts_first() {
    use_small_server();
    let size = || {
        sql("SELECT bytes FROM vaults_total")[0][0]
            .as_u64()
            .unwrap()
    };
    let assert_total = || {
        let sum = "SELECT sum(bytes) FROM vault_sizes";
        assert_eq!(sql(sum)[0][0].as_u64().unwrap(), size());
    };
    let [new, other, old] = [(); 3].map(|()| new_session());
    make_older(&old, 98);
    let prepared = prepare_sign_up(&new_identity(), PASSWORD).unwrap().0;

    // From 3 MB.
    let first = push(&new, &[record(1, 0, 1_300_000), record(2, 0, 600_000)]);
    assert!(first.results.iter().all(is_accepted));
    assert!(!first.storage.server_is_full);
    wait_until("the first size is noted", || size() > 1_900_000);
    let answer = push(&other, &[record(1, 0, 1_200_000)]);
    assert!(is_accepted(&answer.results[0]));
    wait_until("the vaults are full", || size() > 3_000_000);
    assert_total();

    for session in [&new, &other] {
        let storage = pull(session).storage.unwrap();
        // There is room below the quota, but not on the server.
        assert!(storage.server_is_full && storage.used < storage.limit);
        let answer = push(session, &[record(3, 0, 100)]);
        assert_eq!(answer.results, [PushResult::StorageFull]);
        assert!(answer.storage.server_is_full);
    }
    // Nothing keeps them from making a record smaller.
    let answer = push(&other, &[record(1, 1, 1_190_000)]);
    assert!(is_accepted(&answer.results[0]));
    assert_eq!(
        start_sign_up(&new_identity()).err(),
        Some(ApiError::ServerFull)
    );
    assert_eq!(finish_sign_up(&prepared), Err(ApiError::ServerFull));

    // An old account goes on, up to 95%.
    assert!(!pull(&old).storage.unwrap().server_is_full);
    let answer = push(&old, &[record(2, 0, 800_000)]);
    assert!(is_accepted(&answer.results[0]));
    wait_until("nobody has room", || size() > 3_800_000);
    let answer = push(&old, &[record(3, 0, 100)]);
    assert_eq!(answer.results, [PushResult::StorageFull]);
    assert!(answer.storage.server_is_full);
    // Everyone can still read and delete, and that makes room.
    assert_eq!(pull(&old).records.len(), 1);
    for (session, id) in [(&old, 2), (&new, 1)] {
        assert!(is_accepted(&push(session, &[deletion(id, 1)]).results[0]));
    }
    wait_until("there is room again", || size() < 2_000_000);
    assert_total();
    assert!(is_accepted(&push(&new, &[record(4, 0, 100)]).results[0]));
    finish_sign_up(&prepared).unwrap();

    // The database can be full too. That holds up new accounts, but not notes.
    sql("CREATE TABLE filler AS SELECT zeroblob(1600000) AS x UNION ALL SELECT zeroblob(1600001)");
    assert_eq!(
        start_sign_up(&new_identity()).err(),
        Some(ApiError::ServerFull)
    );
    let answer = push(&new, &[record(5, 0, 100)]);
    assert!(is_accepted(&answer.results[0]) && !answer.storage.server_is_full);
    sql("DROP TABLE filler");
    start_sign_up(&new_identity()).unwrap();

    // An account can't send without end, whatever becomes of it.
    sql("UPDATE rate_limits SET full_at = unixepoch() + 3600");
    let wait = wait(try_push(&old, &[record(6, 0, 1_000_000)]));
    assert_about(wait, 19);
}
