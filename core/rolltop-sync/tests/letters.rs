//! How letters and contacts sync between a user's Macs.
mod common;

use common::*;
use rolltop_client::Error as ClientError;
use rolltop_crypto::seal_record;
use rolltop_vault::local::{Area, Change, Commit, Secret};
use rolltop_vault::mail::{Contact, LetterEntry, Mailbox, NewContact, NewLetter};
use rolltop_vault::uuid::Uuid;
use rolltop_vault::{Vault, VaultKey};
use rolltop_wire::letters::PublicKey;
use rolltop_wire::vault::{Ciphertext, PushRecord, PushRequest, RecordId};

fn letter(n: u8) -> NewLetter {
    NewLetter {
        mailbox: Mailbox::Inbox,
        account: account(9),
        name: "Ada Lovelace".into(),
        title: format!("Letter {n}"),
        body: format!("text {n}"),
        date: std::time::UNIX_EPOCH + std::time::Duration::from_secs(n.into()),
        from_removed_device: false,
        source: vec![n],
    }
}

fn contact(n: u8, name: &str, is_name_confirmed: bool, key: u8) -> NewContact {
    NewContact {
        account: account(n),
        name: name.into(),
        is_name_confirmed,
        address: is_name_confirmed.then(|| format!("Address {n}")),
        is_address_from_letter: false,
        key: PublicKey::new(vec![key; 33]).unwrap(),
    }
}

/// Receives a letter, as each of the user's Macs does for itself.
fn receive(vault: &mut Vault, n: u8) -> Option<Uuid> {
    let commit = Commit {
        items: vec![Change {
            area: Area::Sessions,
            name: "session".into(),
            contents: Some(Secret::new(vec![n; 100])),
        }],
        letter: Some(letter(n)),
        contact: Some(contact(9, "Ada Lovelace", false, 1)),
    };
    vault.commit(commit).unwrap().letter
}

fn add_contact(mac: &Mac, new: NewContact) {
    let commit = Commit {
        contact: Some(new),
        ..Commit::default()
    };
    mac.app(|v| v.commit(commit));
}

fn mail(mac: &Mac) -> (Vec<LetterEntry>, Vec<Contact>) {
    mac.app(|v| Ok((v.letters(Mailbox::Inbox), v.contacts())))
}

/// Syncs until nobody has anything new.
fn settle(macs: &[&Mac], server: &Online) {
    for _ in 0..2 {
        for mac in macs {
            mac.sync(server).unwrap();
        }
    }
    let stored = server.borrow().stored;
    for mac in macs {
        assert_eq!(mac.sync(server).unwrap().waiting, 0);
        assert_eq!(mail(mac), mail(macs[0]));
    }
    assert_eq!(server.borrow().stored, stored);
}

fn two_macs() -> (Online, Mac, Mac) {
    let time = Time::new();
    (Online::new(), Mac::new(&time, 1), Mac::new(&time, 2))
}

#[test]
fn a_letter_that_both_macs_receive_is_one_record() {
    let (server, a, b) = two_macs();
    let ids = [&a, &b].map(|mac| mac.app(|v| Ok(receive(v, 1))).unwrap());
    assert_eq!(ids[0], ids[1]);
    // It was read on one before the other has synced.
    b.app(|v| v.mark_letter_read(ids[1]));
    // The contact waits too, but isn't counted once it is there.
    let backup = || a.backup();
    assert_eq!((backup().letters, backup().waiting), (0, 2));
    a.sync(&server).unwrap();
    assert_eq!((backup().letters, backup().waiting), (1, 0));
    assert_eq!((backup().notes, backup().folders), (0, 0));
    let (_, changes) = b.sync_changes(&server);
    assert!(changes.changed.is_empty() && changes.conflicts.is_empty());
    let (_, changes) = a.sync_changes(&server);
    assert_eq!(changes.letters, [ids[0]]);
    assert!(changes.changed.is_empty() && changes.contacts.is_empty());
    settle(&[&a, &b], &server);
    let (letters, contacts) = mail(&a);
    assert_eq!((letters.len(), contacts.len()), (1, 1));
    assert!(letters[0].is_read);
    assert_eq!(server.borrow().records.len(), 2);
}

/// Letters from others get at most half, on both Macs together. Notes get all of it.
#[test]
fn received_letters_leave_room_for_notes() {
    let (server, a, b) = two_macs();
    let mail = |mac: &Mac, n: u8, mailbox| {
        let letter = NewLetter {
            mailbox,
            body: "x".repeat(10_000),
            ..letter(n)
        };
        let letter = Some(letter);
        mac.app(|v| {
            v.commit(Commit {
                letter,
                ..Commit::default()
            })
        });
    };
    let on_server = || server.borrow().records.len();
    server.borrow_mut().limit = 100_000;
    for n in 0..4 {
        mail(&a, n, Mailbox::Inbox);
        mail(&b, 100 + n, Mailbox::Inbox);
    }
    // Each has some 10.5 KB. All of A's fit, and none of B's.
    assert!(!a.sync(&server).unwrap().is_storage_full);
    let report = b.sync(&server).unwrap();
    assert_eq!((report.is_storage_full, report.waiting), (true, 4));
    assert_eq!(on_server(), 4);

    // A note still fits, although it is newer than the letters, and so does a sent letter.
    b.app(|v| v.create_note(None, "note", &"y".repeat(40_000)));
    mail(&b, 200, Mailbox::Sent);
    let report = b.sync(&server).unwrap();
    assert_eq!((report.is_storage_full, report.waiting), (true, 4));
    assert_eq!(on_server(), 6);

    server.borrow_mut().limit = 200_000;
    settle(&[&a, &b], &server);
    assert_eq!(on_server(), 10);
}

#[test]
fn reading_and_deleting_at_once_deletes() {
    for deleted_first in [true, false] {
        let (server, a, b) = two_macs();
        let id = a.app(|v| Ok(receive(v, 1))).unwrap();
        settle(&[&a, &b], &server);
        a.app(|v| v.delete_letter(id));
        b.app(|v| v.mark_letter_read(id));
        let order = if deleted_first { [&a, &b] } else { [&b, &a] };
        settle(&order, &server);
        assert!(mail(&a).0.is_empty());
        // The other Mac's own copy comes late.
        assert_eq!(b.app(|v| Ok(receive(v, 1))), None);
        settle(&order, &server);
        assert!(mail(&b).0.is_empty());
    }
}

#[test]
fn a_letter_deleted_before_the_first_sync_stays_deleted() {
    let (server, mut a, b) = two_macs();
    let id = a.app(|v| Ok(receive(v, 1))).unwrap();
    a.app(|v| v.delete_letter(id));
    a.restart();
    b.app(|v| Ok(receive(v, 1)));
    settle(&[&b, &a, &b], &server);
    assert!(mail(&b).0.is_empty());
}

/// Whichever Mac syncs first.
#[test]
fn a_typed_address_wins_over_one_from_a_letter() {
    for typed_first in [true, false] {
        let (server, a, b) = two_macs();
        add_contact(&a, contact(9, "Ada Lovelace", true, 1));
        let from_letter = NewContact {
            address: Some("address 9".into()),
            is_address_from_letter: true,
            ..contact(9, "Ada Lovelace", true, 1)
        };
        add_contact(&b, from_letter);
        let order = if typed_first { [&a, &b] } else { [&b, &a] };
        settle(&order, &server);
        let contact = mail(&b).1.remove(0);
        assert_eq!(contact.address.as_deref(), Some("Address 9"));
        assert!(!contact.is_address_from_letter);
    }
}

/// The user wrote to them on one Mac, and the answer reaches the other before that syncs.
#[test]
fn an_answer_is_not_a_first_letter() {
    for written_first in [true, false] {
        let (server, a, b) = two_macs();
        add_contact(&a, contact(9, "Ada Lovelace", true, 1));
        let id = b.app(|v| Ok(receive(v, 1)));
        assert_eq!(mail(&b).1[0].first_letter, id);
        let order = if written_first { [&a, &b] } else { [&b, &a] };
        settle(&order, &server);
        assert_eq!(mail(&b).1[0].first_letter, None);
    }
}

#[test]
fn an_accepted_key_a_confirmed_name_and_an_address_reach_the_other_mac() {
    let (server, a, b) = two_macs();
    add_contact(&a, contact(9, "Somebody", false, 1));
    settle(&[&a, &b], &server);
    let id = mail(&a).1[0].id;
    let new_key = PublicKey::new(vec![2; 33]).unwrap();
    // On both at once, so that neither was made from the other.
    a.app(|v| v.change_contact_key(id, &new_key));
    add_contact(&b, contact(9, "Ada Lovelace", true, 1));
    settle(&[&b, &a], &server);
    let contact = mail(&b).1.remove(0);
    assert_eq!(
        (contact.name.as_str(), contact.key),
        ("Ada Lovelace", new_key)
    );
    assert!(contact.is_name_confirmed);
    assert_eq!(contact.address.unwrap(), "Address 9");
}

#[test]
fn only_records_are_sent() {
    let (server, a, _) = two_macs();
    a.app(|v| Ok(receive(v, 1)));
    a.sync(&server).unwrap();
    let key = VaultKey::from_bytes(KEY);
    let server = server.borrow();
    assert_eq!(server.records.len(), 2);
    for (_, record) in server.records.values() {
        let bytes = record.ciphertext.as_bytes();
        let plain = rolltop_crypto::open_record(&key, record.id.as_bytes(), record.version, bytes);
        let plain = String::from_utf8(plain.unwrap()).unwrap();
        assert!(plain.contains(r#""kind":"letter""#) || plain.contains(r#""kind":"contact""#));
    }
}

/// What this app does with a kind it doesn't know is what an older one does with letters.
#[test]
fn records_of_a_newer_app_are_left_alone() {
    let (server, a, _) = two_macs();
    let id = Uuid::from_u128(7);
    let put = |base_version, version, deleted, json: &str| {
        let sealed = seal_record(
            &VaultKey::from_bytes(KEY),
            id.as_bytes(),
            version,
            json.as_bytes(),
        );
        let record = PushRecord {
            id: RecordId::from_bytes(*id.as_bytes()),
            base_version,
            version,
            deleted,
            ciphertext: Ciphertext::new(sealed).unwrap(),
        };
        let records = vec![record];
        server.borrow_mut().push(&PushRequest { records });
    };
    put(
        0,
        1,
        false,
        r#"{"kind":"postcard","parent_id":null,"title":"x"}"#,
    );
    // Although this Mac can read nothing that the account has.
    let note = a.note("mine").id;
    let report = a.sync(&server).unwrap();
    assert_eq!((report.waiting, report.unreadable), (0, 1));
    assert_eq!(a.everything().len(), 1);
    put(1, 2, true, r#"{"deleted":"postcard"}"#);
    a.edit(note, "still mine");
    let report = a.sync(&server).unwrap();
    assert_eq!((report.waiting, report.unreadable), (0, 1));
    assert_eq!(
        server.borrow().records[&RecordId::from_bytes(*id.as_bytes())]
            .1
            .version,
        2
    );
}

#[test]
fn random_changes_end_up_the_same_everywhere() {
    // Saving letters waits for the disk, so several run at once.
    std::thread::scope(|scope| {
        for worker in 0..4 {
            scope.spawn(move || (worker * 15..(worker + 1) * 15).for_each(change_at_random));
        }
    });
}

fn change_at_random(seed: u64) {
    let mut random = Random(seed);
    let time = Time::new();
    let server = Online::new();
    let macs = [Mac::new(&time, 1), Mac::new(&time, 2), Mac::new(&time, 3)];
    // What was read or deleted anywhere.
    let (mut read, mut deleted) = (Vec::new(), Vec::new());
    let mut last_key = 1;
    for _ in 0..60 {
        let mac = &macs[random.below(3)];
        let n = random.below(5) as u8;
        let id = random.pick(&mail(mac).0).map(|letter| letter.id);
        match (random.below(8), id) {
            (0..3, _) => {
                mac.app(|v| Ok(receive(v, n)));
            }
            (3, Some(id)) => {
                mac.app(|v| v.mark_letter_read(id));
                read.push(id);
            }
            (4, Some(id)) if random.percent(30) => {
                mac.app(|v| v.delete_letter(id));
                deleted.push(id);
            }
            (5, _) => {
                let confirmed = random.percent(30);
                add_contact(mac, contact(n, &format!("Name {n}"), confirmed, 1));
            }
            (6, _) => {
                if let Some(contact) = random.pick(&mail(mac).1) {
                    last_key += 1;
                    let key = PublicKey::new(vec![last_key; 33]).unwrap();
                    mac.app(|v| v.change_contact_key(contact.id, &key));
                }
            }
            _ => {
                // Sometimes the answer to a push gets lost.
                let lose = random.percent(20);
                let link = Link {
                    server: &server,
                    pull: |server: &Online, cursor| server.borrow_mut().pull(cursor),
                    push: |server: &Online, request: &PushRequest| {
                        let answer = server.borrow_mut().push(request);
                        if lose {
                            Err(offline())
                        } else {
                            Ok::<_, ClientError>(answer)
                        }
                    },
                };
                let _ = mac.sync(&link);
            }
        }
    }
    // Whoever hasn't got a letter yet gets it now.
    for mac in &macs {
        for n in 0..5 {
            mac.app(|v| Ok(receive(v, n)));
        }
    }
    settle(&macs.each_ref(), &server);
    let (letters, contacts) = mail(&macs[0]);
    assert_eq!(
        contacts.iter().filter(|c| c.account == account(9)).count(),
        1
    );
    for letter in &letters {
        assert!(!deleted.contains(&letter.id), "seed {seed}: came back");
        assert_eq!(letter.is_read, read.contains(&letter.id), "seed {seed}");
    }
    deleted.sort();
    deleted.dedup();
    assert_eq!(letters.len() + deleted.len(), 5, "seed {seed}: lost");
}
