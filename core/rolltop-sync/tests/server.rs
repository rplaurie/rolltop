//! The real client and Worker, with two sessions and separate on-disk vaults.
mod common;

use std::io::{Read, Write};
use std::net::TcpStream;
use std::time::Instant;

use common::*;
use rolltop_client::{Client, NewPassword, Password, SignedInServer};
use rolltop_sync::{Error, Server, sync};
use rolltop_vault::{VaultKey, uuid::Uuid};
use rolltop_wire::account::AccountId;
use rolltop_wire::{Address, Identity, Name};

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn two_macs_sync_with_the_worker() {
    let client = Client::new(&std::env::var("ROLLTOP_TEST_SERVER").unwrap()).unwrap();
    let identity = Identity::of(
        &Name::new(&Uuid::new_v4().to_string()).unwrap(),
        &Address::new("123 Shady Lane").unwrap(),
    );
    let password = "a test password";
    let session = client
        .prepare_sign_up(
            identity.clone(),
            NewPassword::new(password).unwrap(),
            &VaultKey::from_bytes(KEY),
        )
        .unwrap()
        .finish(&client)
        .unwrap();
    let second = client.sign_in(&identity, &Password::new(password)).unwrap();
    let first_server = SignedInServer {
        client: &client,
        session: &session,
    };
    let second_server = SignedInServer {
        client: &client,
        session: &second.session,
    };
    let time = Time::new();
    let (a, mut b) = (Mac::new(&time, 1), Mac::new(&time, 2));
    let run = |mac: &Mac, server: &SignedInServer<'_>| {
        let report = sync(mac, server, &session.account_id, |_| {}).unwrap();
        assert_eq!(
            (report.waiting, report.unreadable, report.server_went_back),
            (0, 0, false)
        );
    };

    // Both Macs already have notes. The second one changes to the account's key.
    let note = a.note("shared").id;
    let local = b.note("local").id;
    b.app(|v| v.change_key(second.vault_key));
    // Larger than the account client's normal response limit.
    let long = "line\n".repeat(30_000);
    a.app(|v| v.create_note(None, "long", &long));
    run(&a, &first_server);
    let page = first_server.pull(0).unwrap();
    assert_eq!(page.records.len(), 2);
    let tag = page.records.last().unwrap().ciphertext.cursor_tag();
    assert_eq!(
        second_server.pull(page.cursor).unwrap().at_cursor,
        Some(tag)
    );
    run(&b, &second_server);
    run(&a, &first_server);
    assert_eq!(a.everything(), b.everything());
    assert_eq!(a.everything().len(), 3);

    a.edit(note, "first");
    time.pass(1000);
    b.edit(note, "second");
    b.app(|v| v.delete(local));
    run(&a, &first_server);
    b.restart();
    run(&b, &second_server);
    run(&a, &first_server);
    assert_eq!(a.everything(), b.everything());
    assert_eq!(a.app(|v| v.get_note(note)).body, body("second"));
    let records = a.everything();
    assert_eq!(records.len(), 3);
    assert!(
        records
            .iter()
            .any(|r| r.entry.conflict_of == Some(note) && r.body == body("first"))
    );
    assert!(records.iter().any(|r| r.body == long));
    assert!(records.iter().all(|r| r.entry.id != local));

    client.sign_out(&session.token).unwrap();
    let result = sync(&a, &first_server, &session.account_id, |_| {});
    assert!(matches!(result, Err(Error::SignedOut)));
}

/// Prints how long syncing takes with a few notes and with 5,000, which are as long as those
/// that the app's performance is measured with.
#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_big_vault_syncs() {
    let client = Client::new(&std::env::var("ROLLTOP_TEST_SERVER").unwrap()).unwrap();
    for count in [20, 5000] {
        let identity = Identity::of(
            &Name::new(&Uuid::new_v4().to_string()).unwrap(),
            &Address::new("123 Shady Lane").unwrap(),
        );
        let password = NewPassword::new("a test password").unwrap();
        let session = client
            .prepare_sign_up(identity, password, &VaultKey::from_bytes(KEY))
            .unwrap()
            .finish(&client)
            .unwrap();
        let time = Time::new();
        let (a, b) = (Mac::new(&time, 1), Mac::new(&time, 2));
        let text = "A line of a note, with some words in it.\n".repeat(95);
        let first = a.note("first").id;
        for n in 1..count {
            a.app(|v| v.create_note(None, &format!("{n}"), &text));
        }
        make_older(&session.account_id);
        let server = SignedInServer {
            client: &client,
            session: &session,
        };
        let run = |what: &str, mac: &Mac| {
            let started = Instant::now();
            let report = sync(mac, &server, &session.account_id, |_| {}).unwrap();
            println!("{count} notes, {what}: {:.0?}", started.elapsed());
            assert_eq!(report.waiting, 0);
        };
        run("first Mac sends all", &a);
        run("second Mac gets all", &b);
        run("nothing new", &a);
        a.edit(first, "edited");
        run("one edit sent", &a);
        run("one edit received", &b);
        assert_eq!(b.everything().len(), count);
        assert_eq!(b.app(|v| v.get_note(first)).body, body("edited"));
    }
}

/// Makes the account so old that all of this fits.
fn make_older(account: &AccountId) {
    let id: String = (account.as_bytes().iter())
        .map(|byte| format!("{byte:02X}"))
        .collect();
    let body = format!(r#"{{"sql":"UPDATE accounts SET created_at = 0 WHERE hex(id) = '{id}'"}}"#);
    let server = std::env::var("ROLLTOP_TEST_SERVER").unwrap();
    let database = std::env::var("ROLLTOP_TEST_DATABASE").unwrap();
    let mut stream = TcpStream::connect(server.strip_prefix("http://").unwrap()).unwrap();
    let request = format!(
        "POST /cdn-cgi/local/explorer/api/d1/database/{database}/raw HTTP/1.0\r\n\
         Host: localhost\r\nContent-Type: application/json\r\n\
         Content-Length: {}\r\n\r\n{body}",
        body.len()
    );
    stream.write_all(request.as_bytes()).unwrap();
    let mut answer = String::new();
    stream.read_to_string(&mut answer).unwrap();
    assert!(answer.contains(r#""success":true"#), "{answer}");
}
