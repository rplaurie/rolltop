//! A letter is only shown as from the account that wrote it, and only to the one that it was
//! written to, whatever the server says.

mod common;

use std::path::Path;

use common::*;
use rolltop_letters::To;
use rolltop_protocol::{
    AccountIdentity, DeviceAddress, IdentityKey, LetterSessions, MemoryStorage, SignalSessions,
    SignedDeviceList,
};
use rolltop_vault::local::{Area, Change, Commit};
use rolltop_vault::mail::Mailbox;
use rolltop_wire::letters::{DeviceList, EnvelopeKind};

const HOUR: u64 = 60 * 60 * 1000;

/// Ada with one Mac, Ben with two, and an account that the server made for itself.
macro_rules! set_up {
    ($mail:ident, $time:ident, $ada:ident, $ben:ident, $mal:ident, $a:ident, $b1:ident, $b2:ident) => {
        let $mail = FakeMail::new();
        let $time = Time::new();
        let $ada = Person::new(&$mail, 1, "Ada Lovelace");
        let $ben = Person::new(&$mail, 2, "Ben Jonson");
        let $mal = Person::new(&$mail, 3, "Mal Volio");
        let $a = Desk::new(&$mail, &$ada, &$time, 1);
        let $b1 = Desk::new(&$mail, &$ben, &$time, 2);
        let $b2 = Desk::new(&$mail, &$ben, &$time, 3);
        let m = Desk::new(&$mail, &$mal, &$time, 4);
        for desk in [&$a, &$b1, &$b2, &m] {
            desk.exchange();
        }
    };
}

/// Puts the key of a victim's first Mac on the list of `owner`, signed with the owner's key.
/// Returns the device number that it has there.
fn list_key_of(mail: &FakeMail, victim: &Person, owner: &Person) -> u8 {
    let mut world = mail.borrow_mut();
    let sealed = world.sealed_identity(&owner.account);
    let identity = AccountIdentity::open(&owner.master_key, sealed.as_bytes()).unwrap();
    let current = world.device_list(&owner.account);
    let current = SignedDeviceList::from_bytes(current.as_bytes()).unwrap();
    let number = current.devices().last().unwrap().device + 1;
    let victims_key = world.device_list(&victim.account).read().unwrap();
    let victims_key = victims_key.identity_key(1).unwrap();

    // The real signer takes only a device's own key, so this swaps the key in its storage.
    let mut storage = MemoryStorage::default();
    let account = owner.account.to_text();
    let address = DeviceAddress::new(account.as_str(), number).unwrap();
    let made = SignalSessions
        .create_device(&mut storage, &address, &identity)
        .unwrap();
    let IdentityKey(own) = made.identity_key;
    let mut records = storage.records.iter_mut();
    let (_, pair) = records
        .find(|(name, _)| name.as_str() == "identity-key-pair")
        .unwrap();
    let at = pair.windows(own.len()).position(|w| w == own).unwrap();
    pair[at..at + own.len()].copy_from_slice(victims_key);
    let now = std::time::SystemTime::now();
    SignalSessions
        .update_devices(&mut storage, &account, &current, now)
        .unwrap();
    let list = SignalSessions.add_this_device(&storage, &identity).unwrap();
    let list = DeviceList::new(list.as_bytes().to_vec()).unwrap();
    world.publish(&owner.account, list);
    world.lend_prekeys((&victim.account, 1), (&owner.account, number));
    number
}

/// Gives a Mac the same session with `new` that it has with somebody's first Mac. A server could
/// bring that about with the versions that didn't tie a session to the accounts.
fn copy_session(desk: &Desk<'_>, of: &Person, new: (&Person, u8)) {
    desk.mac.app(|vault| {
        let me = desk.owner.account.to_text();
        let items = ["session", "peer-identity"].map(|kind| {
            let old = format!("{me}/{kind}/1/{}", of.account.to_text());
            let contents = vault.local_item(Area::Sessions, &old).unwrap();
            assert!(contents.is_some(), "{kind}");
            Change {
                area: Area::Sessions,
                name: format!("{me}/{kind}/{}/{}", new.1, new.0.account.to_text()),
                contents,
            }
        });
        vault.commit(Commit {
            items: items.into(),
            ..Commit::default()
        })
    });
}

/// The accounts that a Mac's contacts and Inbox name.
#[track_caller]
fn assert_knows_only(desk: &Desk<'_>, person: &Person) {
    let contacts = desk.mac.app(|vault| Ok(vault.contacts()));
    assert_eq!(contacts.len(), 1);
    assert_eq!(contacts[0].account, person.account);
    for letter in desk.all(Mailbox::Inbox) {
        assert_eq!(letter.entry.account, person.account);
        assert_eq!(letter.entry.name, person.name);
    }
}

#[test]
fn a_first_letter_from_the_wrong_sender_is_not_shown() {
    set_up!(mail, time, ada, ben, mal, a, b1, b2);
    let number = list_key_of(&mail, &ada, &mal);
    a.write(&ben.by_address(), "For Ben only");
    a.exchange();
    a.write(&a.contact(&ben), "After it");
    a.exchange();
    {
        let mut world = mail.borrow_mut();
        let letter = &mut world.queue(&ben.account, 1)[0];
        assert_eq!(letter.kind, EnvelopeKind::Handshake);
        (letter.from, letter.from_device) = (mal.account.clone(), number);
    }
    let report = b1.exchange();
    assert_eq!((report.unreadable(), report.received.len()), (1, 1));
    assert_eq!(b1.inbox(), ["After it"]);
    assert_knows_only(&b1, &ada);
    // Ben's other Mac got it from the right sender.
    b2.exchange();
    assert_eq!(b2.inbox(), ["After it", "For Ben only"]);

    // It waits, and can be read once the server says whom it is from. Then both have the same.
    {
        let mut world = mail.borrow_mut();
        let queue = world.queue(&ben.account, 1);
        assert_eq!(queue.len(), 1);
        (queue[0].from, queue[0].from_device) = (ada.account.clone(), 1);
    }
    time.pass(HOUR);
    let report = b1.exchange();
    assert_eq!((report.unreadable(), report.received.len()), (0, 1));
    let online = Online::new();
    for desk in [&b1, &b2, &b1] {
        desk.sync(&online);
        assert_eq!(desk.inbox(), ["After it", "For Ben only"]);
        assert_knows_only(desk, &ada);
    }
}

#[test]
fn later_letters_and_replies_from_the_wrong_sender_are_not_shown() {
    set_up!(mail, time, ada, ben, mal, a, b1, b2);
    a.write(&ben.by_address(), "Hello");
    a.exchange();
    b1.exchange();
    b1.write(&b1.contact(&ada), "Re: Hello");
    b1.exchange();
    a.exchange();
    let _ = &b2;

    // Once with Ada as the writer and once with Ben, as in a reply.
    for (writer, reader) in [(&a, &b1), (&b1, &a)] {
        let number = list_key_of(&mail, writer.owner, &mal);
        copy_session(reader, writer.owner, (&mal, number));
        let before = reader.inbox();
        for title in ["Relabelled", "Right"] {
            writer.write(&writer.contact(reader.owner), title);
            writer.exchange();
        }
        let relabel = |person: &Person, number| {
            let mut world = mail.borrow_mut();
            let letter = &mut world.queue(&reader.owner.account, 1)[0];
            assert_eq!(letter.kind, EnvelopeKind::Message);
            (letter.from, letter.from_device) = (person.account.clone(), number);
        };
        relabel(&mal, number);
        let report = reader.exchange();
        assert_eq!((report.unverified(), report.received.len()), (1, 1));
        assert_eq!((report.malformed, report.contacts.len()), (0, 0));
        assert_eq!(reader.inbox().len(), before.len() + 1);
        assert!(!reader.inbox().contains(&"Relabelled".into()));
        assert_knows_only(reader, writer.owner);

        relabel(writer.owner, 1);
        time.pass(HOUR);
        let report = reader.exchange();
        assert_eq!((report.unverified(), report.received.len()), (0, 1));
        assert_eq!(reader.inbox().len(), before.len() + 2);
        assert_knows_only(reader, writer.owner);
    }
}

#[test]
fn a_letter_to_someone_else_is_not_shown() {
    set_up!(mail, time, ada, ben, mal, a, b1, b2);
    a.write(&ben.by_address(), "Hello");
    a.exchange();
    b1.exchange();
    b1.write(&b1.contact(&ada), "Re: Hello");
    b1.exchange();
    a.exchange();
    let _ = &b2;

    // The first time in a new session. Later in one that is the same as with Ben.
    let number = list_key_of(&mail, &ben, &mal);
    let mut inbox = vec!["Hello".to_owned()];
    for (kind, to, title) in [
        (EnvelopeKind::Handshake, mal.by_address(), "After the first"),
        (EnvelopeKind::Message, mal.by_address(), "After the second"),
    ] {
        if kind == EnvelopeKind::Message {
            copy_session(&a, &ben, (&mal, number));
        }
        a.write(&to, "For Mal only");
        a.exchange();
        {
            // It is encrypted for the key of Ben's Mac, and the server brings it there.
            let mut world = mail.borrow_mut();
            let letter = world.queue(&mal.account, number).pop().unwrap();
            assert_eq!((letter.kind, &letter.from), (kind, &ada.account));
            world.queue(&ben.account, 1).push(letter);
        }
        a.write(&a.contact(&ben), title);
        a.exchange();
        time.pass(HOUR);
        let report = b1.exchange();
        let refused = (report.unreadable(), report.unverified());
        let is_first = kind == EnvelopeKind::Handshake;
        assert_eq!(refused, if is_first { (1, 0) } else { (1, 1) });
        assert_eq!((report.received.len(), report.malformed), (1, 0));
        inbox.insert(0, title.into());
        inbox.sort();
        assert_eq!(b1.inbox(), inbox);
        assert_knows_only(&b1, &ada);
    }
}

#[test]
fn a_letter_is_not_shown_as_the_users_own() {
    set_up!(mail, time, ada, ben, mal, a, b1, b2);
    let _ = (&mal, &time);
    a.write(&ben.by_address(), "Hello");
    a.exchange();
    for (desk, own, other) in [(&b1, 1, 2), (&b2, 2, 1)] {
        for device in [own, other] {
            {
                let mut world = mail.borrow_mut();
                let letter = &mut world.queue(&ben.account, own)[0];
                (letter.from, letter.from_device) = (ben.account.clone(), device);
            }
            time.pass(HOUR);
            let report = desk.exchange();
            assert_eq!(report.unverified() + report.unreadable(), 1);
            assert!(desk.inbox().is_empty());
            assert!(desk.mac.app(|vault| Ok(vault.contacts())).is_empty());
        }
    }
}

/// The files are from the last version that wrote letters without the accounts in them. See
/// `before-binding/README.md`.
#[test]
fn an_older_versions_vault_goes_on() {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/before-binding");
    let mail = FakeMail::new();
    let time = Time::new();
    let ada = Person::new(&mail, 1, "Ada Lovelace");
    let ben = Person::new(&mail, 2, "Ben Jonson");
    let saved = std::fs::read(dir.join("server.json")).unwrap();
    let [of_ada, of_ben]: [SavedAccount; 2] = serde_json::from_slice(&saved).unwrap();
    mail.borrow_mut().restore(&ada.account, of_ada);
    mail.borrow_mut().restore(&ben.account, of_ben);
    let open = |file: &str, seed| {
        let mut mac = Mac::new(&time, seed);
        mac.open_copy_of(&dir.join(file));
        mac
    };
    let a = Desk::on(open("ada.sqlite", 11), &mail, &ada, &time, 1);
    let b1 = Desk::on(open("ben-1.sqlite", 12), &mail, &ben, &time, 2);
    let b2 = Desk::on(open("ben-2.sqlite", 13), &mail, &ben, &time, 3);
    time.pass(10_000);

    // What was there can be read, and the letter that the old version sent isn't shown.
    for desk in [&b1, &b2] {
        let report = desk.exchange();
        assert_eq!((report.too_old(), report.received.len()), (1, 0));
        assert_eq!((report.malformed, report.unverified()), (0, 0));
        assert_eq!(desk.inbox(), ["Hello"]);
        assert_knows_only(desk, &ada);
    }
    assert_eq!(b1.sent(), ["Re: Hello"]);
    assert_eq!(a.inbox(), ["Re: Hello"]);
    assert_eq!(a.sent(), ["Hello", "On its way"]);

    // Both letters in the outbox arrive, also the one that was already encrypted.
    let titles: Vec<_> = a
        .outbox()
        .into_iter()
        .map(|w| (w.title, w.may_be_sent))
        .collect();
    assert_eq!(
        titles,
        [("No answer".into(), true), ("Never tried".into(), false)]
    );
    a.exchange();
    assert_eq!(a.outbox(), []);
    for (desk, number, kind) in [
        (&b1, 1, EnvelopeKind::Message),
        (&b2, 2, EnvelopeKind::Handshake),
    ] {
        let kinds: Vec<_> = (mail.borrow_mut().queue(&ben.account, number).iter())
            .map(|letter| letter.kind)
            .collect();
        assert_eq!(kinds[1..], [kind, kind]);
        let report = desk.exchange();
        assert_eq!((report.too_old(), report.received.len()), (1, 2));
        assert_eq!(desk.inbox(), ["Hello", "Never tried", "No answer"]);
        assert_knows_only(desk, &ada);
        // An answer to a letter of the old version.
        let hello = desk.all(Mailbox::Inbox);
        let hello = hello.iter().find(|l| l.entry.title == "Hello").unwrap();
        desk.write(&To::Reply(hello.entry.id), &format!("From Mac {number}"));
        desk.exchange();
    }
    a.exchange();
    assert_eq!(a.inbox(), ["From Mac 1", "From Mac 2", "Re: Hello"]);
    assert_knows_only(&a, &ben);

    // The old sessions did all of that. No new ones were started.
    assert!(!mail.borrow().requests.contains(&"bundles"));
}
