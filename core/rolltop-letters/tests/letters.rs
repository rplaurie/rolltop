//! What two people see, with a server in memory.

mod common;

use std::mem::swap;

use common::*;
use rolltop_letters::{Error, Status, To};
use rolltop_protocol::{AccountIdentity, ListedDevice, SignalSessions, SignedDeviceList};
use rolltop_vault::VaultKey;
use rolltop_vault::local::{Area, Change, Commit};
use rolltop_vault::mail::Mailbox;
use rolltop_wire::letters::{
    DeviceList, EnvelopeCiphertext, EnvelopeKind, LetterBody, LetterId, WaitingLetter,
};

const HOUR: u64 = 60 * 60 * 1000;
const DAY: u64 = 24 * HOUR;

/// Ada with one Mac and Ben with two, all with letters turned on.
macro_rules! set_up {
    ($mail:ident, $time:ident, $ada:ident, $ben:ident, $a:ident, $b1:ident, $b2:ident) => {
        let $mail = FakeMail::new();
        let $time = Time::new();
        let $ada = Person::new(&$mail, 1, "Ada Lovelace");
        let $ben = Person::new(&$mail, 2, "Ben Jonson");
        #[allow(unused_mut)]
        let mut $a = Desk::new(&$mail, &$ada, &$time, 1);
        #[allow(unused_mut)]
        let mut $b1 = Desk::new(&$mail, &$ben, &$time, 2);
        #[allow(unused_mut)]
        let mut $b2 = Desk::new(&$mail, &$ben, &$time, 3);
        for desk in [&$a, &$b1, &$b2] {
            desk.exchange();
        }
    };
}

#[test]
fn a_letter_without_a_title_arrives_as_it_was_written() {
    set_up!(mail, time, ada, ben, a, b1, b2);
    let body = "Dear *Ben*,\n\nhello";
    a.letters
        .write(&a.mac, &ben.by_address(), "", body)
        .unwrap();
    assert_eq!(a.outbox()[0].title, "");
    let unsent = rolltop_letters::unsent_letters(&a.mac).unwrap();
    assert_eq!((&*unsent[0].title, &*unsent[0].body), ("", body));
    a.exchange();
    b1.exchange();
    for letter in [&a.all(Mailbox::Sent)[0], &b1.all(Mailbox::Inbox)[0]] {
        assert_eq!((&*letter.entry.title, &*letter.body), ("", body));
    }
}

#[test]
fn a_letter_and_a_reply() {
    set_up!(mail, time, ada, ben, a, b1, b2);
    a.write(&ben.by_address(), "Hello");
    assert_eq!(a.outbox()[0].status, Status::Waiting);
    // An export finds it without the account, and with its text.
    let unsent = rolltop_letters::unsent_letters(&a.mac).unwrap();
    assert_eq!(unsent.len(), 1);
    assert_eq!(unsent[0].name, a.outbox()[0].name);
    assert_eq!(unsent[0].title, "Hello");
    assert_eq!(
        unsent[0].body,
        a.letters.outbox_body(&a.mac, &a.outbox()[0].id).unwrap()
    );
    assert_eq!(unsent[0].written_at, a.outbox()[0].written_at);
    let report = a.exchange();
    assert_eq!(rolltop_letters::unsent_letters(&a.mac).unwrap(), []);
    assert_eq!((report.sent.len(), report.contacts.len()), (1, 1));
    assert_eq!((a.sent(), a.outbox().len()), (vec!["Hello".into()], 0));

    // Both Macs get it, and it is one letter once they sync.
    let online = Online::new();
    for desk in [&b1, &b2] {
        let report = desk.exchange();
        assert_eq!((report.received.len(), report.contacts.len()), (1, 1));
        assert_eq!(desk.inbox(), ["Hello"]);
    }
    let letter = &b1.all(Mailbox::Inbox)[0];
    assert_eq!(letter.entry.name, "Ada Lovelace");
    assert_eq!(letter.entry.account, ada.account);
    assert!(!letter.entry.is_read && !letter.entry.from_removed_device);
    let id = letter.entry.id;
    for desk in [&b1, &b2, &b1] {
        desk.sync(&online);
        assert_eq!(desk.inbox(), ["Hello"]);
        let contact = desk.mac.app(|v| Ok(v.contacts().remove(0)));
        assert_eq!(contact.first_letter, Some(id));
    }
    assert_eq!(online.borrow().records.len(), 2, "a letter and a contact");
    assert_eq!(mail.borrow().waiting(), 0, "all acknowledged");

    // The reply needs neither name nor address, and reaches the other Mac only by syncing.
    b1.write(&To::Reply(id), "Re: Hello");
    b1.exchange();
    assert_eq!(mail.borrow().waiting(), 1);
    assert!(b2.exchange().received.is_empty());
    assert_eq!(b2.sent().len(), 0);
    b1.sync(&online);
    b2.sync(&online);
    assert_eq!(b2.sent(), ["Re: Hello"]);
    a.exchange();
    assert_eq!(a.inbox(), ["Re: Hello"]);

    // The second Mac writes to a contact.
    b2.write(&b2.contact(&ada), "From the other Mac");
    b2.exchange();
    a.exchange();
    assert_eq!(a.inbox(), ["From the other Mac", "Re: Hello"]);
    assert_eq!(a.mac.app(|v| Ok(v.contacts().len())), 1);
    // Ada typed Ben's name and address herself, and Ben didn't type hers.
    let bens = a.mac.app(|v| Ok(v.contacts().remove(0)));
    assert!(bens.is_name_confirmed);
    assert_eq!(bens.first_letter, None, "Ada wrote first");
    assert_eq!(bens.address.as_deref(), Some(ADDRESS));
    let adas = b2.mac.app(|v| Ok(v.contacts().remove(0)));
    assert!(!adas.is_name_confirmed && adas.address.is_none());
}

#[test]
fn a_letter_written_offline_is_sent_once() {
    set_up!(mail, time, ada, ben, a, b1, b2);
    a.write(&ben.by_address(), "Later");
    for _ in 0..2 {
        mail.fail_after(0, Fault::Lost);
        let (_, result) = a.try_exchange();
        assert!(matches!(result, Err(Error::Offline(_))), "{result:?}");
        assert_eq!(a.outbox()[0].status, Status::Waiting);
        a.restart();
    }
    a.exchange();
    a.exchange();
    b1.exchange();
    assert_eq!(
        (a.sent(), b1.inbox()),
        (vec!["Later".into()], vec!["Later".into()])
    );
    assert_eq!(mail.borrow().deliveries, 1);
}

/// Runs everything that happens to one letter and its answer again and again. Each time, the
/// connection or the disk fails one step later, and the app starts anew.
fn at_every_step(break_it: impl Fn(&FakeMail, [&Desk<'_>; 3], u32)) {
    set_up!(mail, time, ada, ben, a, b1, b2);
    for step in 0.. {
        assert!(step < 100, "this never ends");
        let (hello, reply) = (format!("Hello {step}"), format!("Re {step}"));
        a.write(&ben.by_address(), &hello);
        break_it(&mail, [&a, &b1, &b2], step);
        let mut errors = 0;
        errors += u32::from(a.try_exchange().1.is_err());
        for desk in [&b1, &b2] {
            errors += u32::from(desk.try_exchange().1.is_err());
        }
        if let Some(letter) = (b1.all(Mailbox::Inbox).iter()).find(|l| l.entry.title == hello) {
            // Fails if this is where the disk stops working.
            let to = To::Reply(letter.entry.id);
            let body = common::syncing::body(&reply);
            errors += u32::from(b1.letters.write(&b1.mac, &to, &reply, &body).is_err());
        }
        errors += u32::from(b1.try_exchange().1.is_err());
        errors += u32::from(a.try_exchange().1.is_err());
        mail.take_fault();
        for desk in [&mut a, &mut b1, &mut b2] {
            desk.restart();
        }

        a.exchange();
        b2.exchange();
        b1.exchange();
        if !b1.sent().contains(&reply) {
            let letters = b1.all(Mailbox::Inbox);
            let letter = letters.iter().find(|l| l.entry.title == hello).unwrap();
            b1.write(&To::Reply(letter.entry.id), &reply);
            b1.exchange();
        }
        a.exchange();
        let expected = |word: &str| {
            let mut titles: Vec<_> = (0..=step).map(|n| format!("{word} {n}")).collect();
            titles.sort();
            titles
        };
        assert_eq!(a.sent(), expected("Hello"), "step {step}");
        assert_eq!(b1.inbox(), expected("Hello"), "step {step}");
        assert_eq!(b2.inbox(), expected("Hello"), "step {step}");
        assert_eq!(b1.sent(), expected("Re"), "step {step}");
        assert_eq!(a.inbox(), expected("Re"), "step {step}");
        for desk in [&a, &b1, &b2] {
            assert_eq!(desk.outbox(), []);
        }
        assert_eq!(mail.borrow().waiting(), 0);
        assert_eq!(
            mail.borrow().deliveries,
            2 * (step as usize + 1),
            "each once"
        );
        // It was over before anything went wrong.
        if errors == 0 {
            assert!(step >= 4, "too few steps to be true: {step}");
            return;
        }
    }
}

#[test]
fn a_request_can_get_lost_anywhere() {
    at_every_step(|mail, _, step| mail.fail_after(step, Fault::Lost));
}

#[test]
fn an_answer_can_get_lost_anywhere() {
    at_every_step(|mail, _, step| mail.fail_after(step, Fault::AnswerLost));
}

#[test]
fn the_writers_app_can_stop_before_any_commit() {
    at_every_step(|_, [a, _, _], step| a.mac.app(|v| Ok(v.fail_after_commits(step))));
}

#[test]
fn the_readers_app_can_stop_before_any_commit() {
    at_every_step(|_, [_, b, _], step| b.mac.app(|v| Ok(v.fail_after_commits(step))));
}

/// Turning on letters is several steps, too.
fn turn_on_and_stop(break_it: impl Fn(&FakeMail, &Desk<'_>, u32)) {
    for step in 0.. {
        assert!(step < 100, "this never ends");
        let mail = FakeMail::new();
        let time = Time::new();
        let ada = Person::new(&mail, 1, "Ada Lovelace");
        let ben = Person::new(&mail, 2, "Ben Jonson");
        let mut a1 = Desk::new(&mail, &ada, &time, 1);
        let a2 = Desk::new(&mail, &ada, &time, 2);
        let b = Desk::new(&mail, &ben, &time, 3);
        break_it(&mail, &a1, step);
        let is_over = a1.try_exchange().1.is_ok();
        mail.take_fault();
        a1.restart();
        for desk in [&a2, &a1, &b] {
            desk.exchange();
        }
        assert_eq!(a1.letters.macs(&a1.mac).unwrap().len(), 2);
        b.write(&ada.by_address(), "Hello");
        b.exchange();
        for desk in [&a1, &a2] {
            desk.exchange();
            assert_eq!(desk.inbox(), ["Hello"], "step {step}");
        }
        if is_over {
            assert!(step >= 3, "too few steps to be true: {step}");
            return;
        }
    }
}

#[test]
fn turning_on_letters_survives_lost_requests() {
    turn_on_and_stop(|mail, _, step| mail.fail_after(step, Fault::Lost));
}

#[test]
fn turning_on_letters_survives_lost_answers() {
    turn_on_and_stop(|mail, _, step| mail.fail_after(step, Fault::AnswerLost));
}

#[test]
fn turning_on_letters_can_stop_before_any_commit() {
    turn_on_and_stop(|_, a, step| a.mac.app(|v| Ok(v.fail_after_commits(step))));
}

#[test]
fn a_new_mac_of_the_recipient_gets_the_letter_too() {
    set_up!(mail, time, ada, ben, a, b1, b2);
    a.write(&ben.by_address(), "First");
    a.exchange();
    // The letter is finished, but doesn't get out before the list changes.
    a.write(&a.contact(&ben), "Second");
    // Receiving comes first, and then asking for Ben's Macs.
    mail.fail_after(2, Fault::Lost);
    assert!(a.try_exchange().1.is_err());
    assert!(a.outbox()[0].may_be_sent);
    let b3 = Desk::new(&mail, &ben, &time, 4);
    b3.exchange();
    // It looks for new Macs now and then, and after the first letter from someone.
    assert_eq!(b1.exchange().added_macs, [2, 3], "both are news to it");
    assert!(b1.exchange().added_macs.is_empty());
    assert_eq!(b1.letters.macs(&b1.mac).unwrap().len(), 3);

    a.exchange();
    assert_eq!(a.sent(), ["First", "Second"]);
    b3.exchange();
    assert_eq!(b3.inbox(), ["Second"], "it wasn't there for the first");
    b2.exchange();
    assert_eq!(b2.inbox(), ["First", "Second"]);
}

#[test]
fn a_mac_can_be_taken_off_the_list() {
    set_up!(mail, time, ada, ben, a, b1, b2);
    a.write(&ben.by_address(), "Before");
    a.exchange();
    b2.exchange();
    b2.write(&b2.contact(&ada), "On its way");
    b2.exchange();
    let macs = b1.letters.macs(&b1.mac).unwrap();
    assert_eq!(macs.len(), 1, "it hasn't looked again");
    b1.letters
        .remove_mac(&b1.vault(), &b1.session, &ben.master_key, 2)
        .unwrap();
    assert_eq!(b1.letters.macs(&b1.mac).unwrap().len(), 1);

    // Its last letter arrives, marked or not depending on what Ada knows by then.
    a.write(&a.contact(&ben), "After");
    a.exchange();
    a.exchange();
    assert_eq!(a.inbox(), ["On its way"]);

    // The removed Mac deletes its keys and needs the password.
    b2.write(&b2.contact(&ada), "Not yet");
    let (_, result) = b2.letters.exchange(&b2.mac, &b2.session, None);
    assert!(matches!(result, Err(Error::NeedsPassword)), "{result:?}");
    let keys = b2.mac.app(|v| v.local_items(Area::Sessions, ""));
    assert!(
        !keys
            .iter()
            .any(|(name, _)| name.contains("identity-key-pair"))
    );
    assert_eq!(b2.outbox().len(), 1);
    assert_eq!(b2.inbox(), ["Before"]);
    b1.exchange();
    assert_eq!(b1.inbox(), ["After", "Before"]);

    // It can come back, as another device.
    let report = b2.exchange();
    assert_eq!((report.received.len(), report.sent.len()), (0, 1));
    a.exchange();
    assert_eq!(a.inbox(), ["Not yet", "On its way"]);
    a.write(&a.contact(&ben), "Again");
    a.exchange();
    b2.exchange();
    assert_eq!(b2.inbox(), ["Again", "Before"]);
}

#[test]
fn a_mac_can_take_itself_off_the_list() {
    set_up!(mail, time, ada, ben, a, b1, b2);
    a.write(&ben.by_address(), "Before");
    a.exchange();
    b2.exchange();
    b2.write(&b2.contact(&ada), "Unsent");
    b2.letters
        .remove_mac(&b2.vault(), &b2.session, &ben.master_key, 2)
        .unwrap();
    let keys = b2.mac.app(|v| v.local_items(Area::Sessions, ""));
    let is_key = |name: &str| name.contains("prekey") || name.contains("identity-key-pair");
    assert!(
        !keys
            .iter()
            .any(|(name, _)| is_key(name) || name.contains("/session/"))
    );
    assert!(b2.letters.macs(&b2.mac).unwrap().is_empty());
    let (_, result) = b2.letters.exchange(&b2.mac, &b2.session, None);
    assert!(matches!(result, Err(Error::NeedsPassword)), "{result:?}");
    assert_eq!((b2.inbox(), b2.outbox().len()), (vec!["Before".into()], 1));

    // Letters go on to the other Mac, and none waits for this one.
    b1.exchange();
    a.write(&a.contact(&ben), "After");
    a.exchange();
    assert_eq!(mail.borrow().waiting(), 1);
    b1.exchange();
    assert_eq!(b1.inbox(), ["After", "Before"]);
}

#[test]
fn letters_that_cannot_be_sent_say_why_and_hold_up_no_others() {
    set_up!(mail, time, ada, ben, a, b1, b2);
    let nobody = To::Person {
        name: "Nobody Atall".into(),
        address: ADDRESS.into(),
    };
    let id = a.write(&nobody, "To nobody");
    a.write(&ben.by_address(), "To Ben");
    a.exchange();
    assert_eq!(a.sent(), ["To Ben"]);
    let status = |desk: &Desk<'_>| desk.outbox().first().map(|w| w.status);
    assert_eq!(status(&a), Some(Status::NoSuchPerson));
    // It isn't tried again by itself: that would use up the few tries there are.
    mail.borrow_mut().requests.clear();
    a.exchange();
    assert!(!mail.borrow().requests.contains(&"find_recipient"));
    a.letters.retry(&a.mac, &id).unwrap();
    a.exchange();
    assert!(mail.borrow().requests.contains(&"find_recipient"));
    a.letters.discard(&a.mac, &id).unwrap();
    assert_eq!(a.outbox(), []);

    let until = |after: u64| {
        let now = time.now().duration_since(std::time::UNIX_EPOCH).unwrap();
        now.as_secs() + after
    };
    a.write(&nobody, "Too many");
    mail.borrow_mut().is_limited = Some("find_recipient");
    a.exchange();
    assert_eq!(status(&a), Some(Status::TooManyTries { until: until(60) }));
    mail.borrow_mut().is_limited = None;
    a.exchange();
    assert!(matches!(status(&a), Some(Status::TooManyTries { .. })));
    time.pass(61_000);
    a.exchange();
    assert_eq!(status(&a), Some(Status::NoSuchPerson));
    let id = a.outbox()[0].id.clone();
    a.letters.discard(&a.mac, &id).unwrap();

    a.write(&a.contact(&ben), "Full");
    mail.borrow_mut().is_full = true;
    a.exchange();
    assert_eq!(status(&a), Some(Status::MailboxFull { until: until(900) }));
    assert!(!a.outbox()[0].may_be_sent);
    mail.borrow_mut().is_full = false;
    time.pass(901_000);
    a.exchange();
    assert_eq!(a.sent(), ["Full", "To Ben"]);

    mail.borrow_mut().forget_letters(&ben.account);
    a.write(&a.contact(&ben), "Gone");
    a.exchange();
    assert_eq!(status(&a), Some(Status::NoSuchPerson));

    let write = |to: &To, title: &str| a.letters.write(&a.mac, to, title, "").unwrap_err();
    assert!(matches!(write(&ada.by_address(), "Me"), Error::ToYourself));
    assert!(matches!(
        write(&nobody, &"x".repeat(1 << 20 | 1)),
        Error::TooLarge
    ));
    assert!(matches!(
        write(&nobody, &"\u{1}".repeat(400_000)),
        Error::TooLarge
    ));
    let wrong = To::Person {
        name: "x".into(),
        address: ADDRESS.into(),
    };
    assert!(matches!(write(&wrong, ""), Error::Rule(_)));
}

#[test]
fn a_letter_that_may_be_sent_cannot_be_taken_back() {
    set_up!(mail, time, ada, ben, a, b1, b2);
    let id = a.write(&ben.by_address(), "Hello");
    // Receiving comes first, then finding Ben, and his bundles.
    mail.borrow_mut().requests.clear();
    mail.fail_after(3, Fault::AnswerLost);
    assert!(a.try_exchange().1.is_err());
    assert_eq!(mail.borrow().requests.last(), Some(&"send"));
    assert!(a.outbox()[0].may_be_sent);
    let error = a.letters.discard(&a.mac, &id).unwrap_err();
    assert!(matches!(error, Error::MayBeSent));
    b1.exchange();
    // Even if Ben gets another Mac before the next attempt, he gets the letter once.
    Desk::new(&mail, &ben, &time, 4).exchange();
    a.exchange();
    b1.exchange();
    assert_eq!(
        (a.sent(), b1.inbox()),
        (vec!["Hello".into()], vec!["Hello".into()])
    );
    assert_eq!(mail.borrow().deliveries, 1);
}

/// It mustn't look as if it had been sent, and the others still show.
#[test]
fn a_damaged_letter_is_counted() {
    set_up!(mail, time, ada, ben, a, b1, b2);
    a.write(&ben.by_address(), "One");
    a.write(&ben.by_address(), "Two");
    assert_eq!(a.letters.outbox(&a.mac).unwrap().unreadable, 0);
    a.mac.app(|vault| {
        let items = vault.local_items(Area::Outbox, "")?;
        let mut items = items.iter();
        let one = items.find(|(_, contents)| String::from_utf8_lossy(contents).contains("One"));
        let (name, contents) = one.unwrap();
        vault.commit(Commit {
            items: vec![Change {
                area: Area::Outbox,
                name: name.clone(),
                contents: Some(contents[1..].to_vec().into()),
            }],
            ..Commit::default()
        })
    });
    let outbox = a.letters.outbox(&a.mac).unwrap();
    assert_eq!((outbox.letters.len(), outbox.unreadable), (1, 1));
    assert_eq!(outbox.letters[0].title, "Two");
}

/// A device list for `person` that is signed with another key, with one device on it.
fn forged_list(person: &Person, key: &AccountIdentity, version: u64) -> DeviceList {
    // The real signer is private, so this goes through a device of its own.
    use rolltop_protocol::{DeviceAddress, LetterSessions, MemoryStorage};
    let mut storage = MemoryStorage::default();
    let account = person.account.to_text();
    let address = DeviceAddress::new(account.as_str(), 100).unwrap();
    SignalSessions
        .create_device(&mut storage, &address, key)
        .unwrap();
    let mut list: SignedDeviceList = SignalSessions.add_this_device(&storage, key).unwrap();
    while list.version() < version {
        SignalSessions
            .update_devices(&mut storage, &account, &list, std::time::SystemTime::now())
            .unwrap();
        list = SignalSessions
            .remove_device(&storage, key, 100)
            .unwrap_or_else(|_| SignalSessions.add_this_device(&storage, key).unwrap());
    }
    let _: &[ListedDevice] = list.devices();
    DeviceList::new(list.as_bytes().to_vec()).unwrap()
}

#[test]
fn a_changed_key_stops_letters_until_the_user_accepts_it() {
    set_up!(mail, time, ada, ben, a, b1, b2);
    a.write(&ben.by_address(), "Before");
    a.exchange();

    // The server pretends that Ben has another key.
    let lie = forged_list(&ben, &AccountIdentity::generate(), 1);
    mail.borrow_mut().lies.insert(ben.account.clone(), lie);
    a.write(&a.contact(&ben), "Secret");
    a.exchange();
    assert_eq!(a.outbox()[0].status, Status::KeyChanged);
    assert!(!a.outbox()[0].may_be_sent);
    let changes = a.letters.key_changes(&a.mac).unwrap();
    assert_eq!(changes.len(), 1);
    assert_eq!(
        (&changes[0].account, &*changes[0].name),
        (&ben.account, "Ben Jonson")
    );
    assert_eq!(mail.borrow().deliveries, 1);

    // The server tells the truth again: nothing to decide any more.
    mail.borrow_mut().lies.clear();
    a.exchange();
    assert_eq!(a.letters.key_changes(&a.mac).unwrap(), []);
    assert_eq!(a.sent(), ["Before", "Secret"]);
    let error = a.letters.accept_key(&a.mac, &changes[0]).unwrap_err();
    assert!(matches!(error, Error::NotFound));

    // Now Ben really starts anew, with an account whose letters have another key.
    mail.borrow_mut().forget_letters(&ben.account);
    let new = Person {
        account: ben.account.clone(),
        identity: ben.identity.clone(),
        name: ben.name,
        master_key: rolltop_crypto::AccountMasterKey::generate(),
    };
    let b3 = Desk::new(&mail, &new, &time, 9);
    b3.exchange();
    b3.write(&ada.by_address(), "It is me");
    b3.exchange();
    a.write(&a.contact(&ben), "Is it you?");
    let report = a.exchange();
    assert_eq!((report.key_changed(), report.received.len()), (1, 0));
    assert_eq!(a.inbox().len(), 0);
    assert_eq!(a.outbox()[0].status, Status::KeyChanged);

    // Ada accepts it on one Mac. That goes for the other one, too.
    let online = Online::new();
    let a2 = Desk::new(&mail, &ada, &time, 10);
    a.sync(&online);
    a2.sync(&online);
    a2.exchange();
    let changes = a.letters.key_changes(&a.mac).unwrap();
    a.letters.accept_key(&a.mac, &changes[0]).unwrap();
    assert_eq!(a.letters.key_changes(&a.mac).unwrap(), []);
    assert_eq!(a.outbox()[0].status, Status::Waiting);
    let report = a.exchange();
    assert_eq!((report.key_changed(), report.received.len()), (0, 1));
    assert_eq!(a.inbox(), ["It is me"]);
    b3.exchange();
    assert_eq!(b3.inbox(), ["Is it you?"]);
    a.sync(&online);
    a2.sync(&online);
    a2.write(&a2.contact(&ben), "From my other Mac");
    a2.exchange();
    assert_eq!(a2.letters.key_changes(&a2.mac).unwrap(), []);
    b3.exchange();
    assert_eq!(b3.inbox(), ["From my other Mac", "Is it you?"]);
}

#[test]
fn letters_that_cannot_be_trusted_or_read_are_not_shown_or_lost() {
    set_up!(mail, time, ada, ben, a, b1, b2);
    for title in ["One", "Two", "Three"] {
        a.write(&ben.by_address(), title);
        time.pass(1);
    }
    a.exchange();
    let real = {
        let mut world = mail.borrow_mut();
        // The server says that the first is from a device that Ada hasn't signed, damages the
        // second, and hands out one letter per page.
        world.page_len = 1;
        let queue = world.queue(&ben.account, 1);
        queue[0].from_device = 77;
        let real = queue[1].clone();
        let mut bytes = real.ciphertext.as_bytes().to_vec();
        *bytes.last_mut().unwrap() ^= 1;
        queue[1].ciphertext = EnvelopeCiphertext::new(bytes).unwrap();
        real
    };
    let report = b1.exchange();
    assert_eq!((report.unverified(), report.unreadable()), (1, 1));
    assert_eq!(b1.inbox(), ["Three"]);
    assert_eq!(mail.borrow_mut().queue(&ben.account, 1).len(), 2);

    // They aren't downloaded each time, but the report goes on counting them.
    mail.borrow_mut().requests.clear();
    let report = b1.exchange();
    assert_eq!((report.unverified(), report.unreadable()), (1, 1));
    let receives = |mail: &FakeMail| {
        let world = mail.borrow();
        world.requests.iter().filter(|r| **r == "receive").count()
    };
    assert_eq!(receives(&mail), 1);

    // An hour later it looks again, and by then the server has come to its senses.
    {
        let mut world = mail.borrow_mut();
        let queue = world.queue(&ben.account, 1);
        queue[0].from_device = 1;
        queue[1] = real;
    }
    time.pass(HOUR);
    let report = b1.exchange();
    assert_eq!((report.unverified(), report.unreadable()), (0, 0));
    assert_eq!(b1.inbox(), ["One", "Three", "Two"]);
    assert_eq!(mail.borrow_mut().queue(&ben.account, 1).len(), 0);
}

/// What a server can do to two letters from the same writer without breaking the encryption.
#[test]
fn letters_whose_parts_were_swapped_are_not_shown_or_lost() {
    type Tamper = fn(&mut WaitingLetter, &mut WaitingLetter);
    // How many are unverified and unreadable then. The third letter is never touched.
    let changes: [(&str, Tamper, (u32, u32)); 8] = [
        ("bodies", |a, b| swap(&mut a.body, &mut b.body), (0, 2)),
        (
            "keys",
            |a, b| swap(&mut a.ciphertext, &mut b.ciphertext),
            (2, 0),
        ),
        (
            "ids",
            |a, b| swap(&mut a.letter_id, &mut b.letter_id),
            (2, 0),
        ),
        ("one body for both", |a, b| b.body = a.body.clone(), (0, 1)),
        ("no body", |a, _| a.body = None, (0, 1)),
        ("a damaged body", |a, _| damage_body(a), (0, 1)),
        (
            "all but the id",
            |a, b| {
                swap(&mut a.body, &mut b.body);
                swap(&mut a.ciphertext, &mut b.ciphertext);
            },
            (2, 0),
        ),
        (
            "a new id",
            |a, _| a.letter_id = LetterId::from_bytes([9; 16]),
            (1, 0),
        ),
    ];
    for (what, change, (unverified, unreadable)) in changes {
        set_up!(mail, time, ada, ben, a, b1, b2);
        // Once with handshakes, and then in a session that has had an answer.
        let mut shown = Vec::new();
        for round in ["first", "later"] {
            for title in ["One", "Two", "Three"] {
                a.write(&ben.by_address(), &format!("{title} {round}"));
                time.pass(1);
            }
            a.exchange();
            let real = {
                let mut world = mail.borrow_mut();
                let queue = world.queue(&ben.account, 1);
                let real = queue.clone();
                let (one, rest) = queue.split_first_mut().unwrap();
                change(one, &mut rest[0]);
                real
            };
            time.pass(HOUR);
            let report = b1.exchange();
            let counts = (report.unverified(), report.unreadable());
            assert_eq!(counts, (unverified, unreadable), "{what}, {round}");
            assert_eq!(report.malformed, 0);
            let refused = unverified + unreadable;
            assert_eq!(report.received.len() as u32, 3 - refused, "{what}");
            assert_eq!(b1.inbox().len(), shown.len() + 3 - refused as usize);
            assert!(b1.inbox().contains(&format!("Three {round}")));
            // None of the others was acknowledged, and with their own parts they can be read.
            {
                let mut world = mail.borrow_mut();
                let queue = world.queue(&ben.account, 1);
                assert_eq!(queue.len() as u32, refused);
                for letter in queue {
                    let own = real.iter().find(|real| real.id == letter.id);
                    *letter = own.unwrap().clone();
                }
            }
            time.pass(HOUR);
            b1.exchange();
            assert_eq!(mail.borrow_mut().queue(&ben.account, 1).len(), 0);
            shown.extend(["One", "Two", "Three"].map(|title| format!("{title} {round}")));
            shown.sort();
            assert_eq!(b1.inbox(), shown, "{what}, {round}");
            // It did the other Mac no harm.
            b2.exchange();
            assert_eq!(b2.inbox(), shown);
            if round == "first" {
                b1.write(&b1.contact(&ada), "An answer");
                b1.exchange();
                a.exchange();
            }
        }
    }
}

fn damage_body(letter: &mut WaitingLetter) {
    let mut bytes = letter.body.as_ref().unwrap().as_bytes().to_vec();
    bytes[30] ^= 1;
    letter.body = LetterBody::new(bytes);
}

#[test]
fn a_letter_is_encrypted_once_and_its_key_for_each_mac() {
    set_up!(mail, time, ada, ben, a, b1, b2);
    a.write(&ben.by_address(), "Hello");
    // The answer gets lost, so the same request comes again.
    mail.fail_after(3, Fault::AnswerLost);
    let (_, result) = a.try_exchange();
    assert!(matches!(result, Err(Error::Offline(_))), "{result:?}");
    a.restart();
    a.exchange();
    let sent = std::mem::take(&mut mail.borrow_mut().sent);
    let [first, second] = &sent[..] else {
        panic!("{} requests", sent.len());
    };
    assert_eq!(first, second);
    assert_eq!(first.keys.len(), 2);
    assert_ne!(first.keys[0].ciphertext, first.keys[1].ciphertext);
    for key in &first.keys {
        assert_eq!(key.kind, EnvelopeKind::Handshake);
    }
    b1.exchange();
    b2.exchange();
    assert_eq!((b1.inbox(), b2.inbox()), (a.sent(), a.sent()));

    // For other Macs it is encrypted anew, with another key and nonce for the same letter.
    a.write(&a.contact(&ben), "Again");
    mail.borrow_mut().is_full = true;
    a.exchange();
    mail.borrow_mut().is_full = false;
    let b3 = Desk::new(&mail, &ben, &time, 30);
    b3.exchange();
    time.pass(HOUR);
    a.exchange();
    let sent = std::mem::take(&mut mail.borrow_mut().sent);
    let [first, again, second] = &sent[..] else {
        panic!("{} requests", sent.len());
    };
    assert_eq!(first, again);
    assert_eq!(first.letter_id, second.letter_id);
    assert_eq!((first.keys.len(), second.keys.len()), (2, 3));
    assert_ne!(first.body.as_bytes()[1..25], second.body.as_bytes()[1..25]);
    for desk in [&b1, &b2, &b3] {
        desk.exchange();
        assert!(desk.inbox().contains(&"Again".into()));
    }
    assert_eq!(mail.borrow().waiting(), 0);
}

/// Its writer's app is broken: the records would get their ids from another letter's.
#[test]
fn a_letter_with_another_letters_id_inside_is_not_shown() {
    set_up!(mail, time, ada, ben, a, b1, b2);
    let _ = &b2;
    let id = a.write(&ben.by_address(), "Hello").to_text();
    a.mac.app(|vault| {
        let name = format!("{}/{id}", ada.account.to_text());
        let entry = vault.local_item(Area::Outbox, &name)?.unwrap();
        let entry = String::from_utf8(entry.to_vec()).unwrap();
        let other = LetterId::from_bytes([9; 16]).to_text();
        assert_eq!(entry.matches(&id).count(), 1);
        vault.commit(Commit {
            items: vec![Change {
                area: Area::Outbox,
                name,
                contents: Some(entry.replace(&id, &other).into_bytes().into()),
            }],
            ..Commit::default()
        })
    });
    a.write(&ben.by_address(), "After it");
    a.exchange();
    let report = b1.exchange();
    assert_eq!((report.malformed, report.received.len()), (1, 1));
    assert_eq!(b1.inbox(), ["After it"]);
}

#[test]
fn another_account_on_the_same_mac_has_its_own_letters() {
    set_up!(mail, time, ada, ben, a, b1, b2);
    let cleo = Person::new(&mail, 3, "Cleo Patra");
    let c = Desk::new(&mail, &cleo, &time, 20);
    c.exchange();
    a.write(&ben.by_address(), "From Ada");

    // Ada signs out before it is sent, and Dora signs in.
    let dora = Person::new(&mail, 4, "Dora Maar");
    let d = Desk::on(a.mac, &mail, &dora, &time, 21);
    assert_eq!(d.outbox(), []);
    d.write(&cleo.by_address(), "From Dora");
    d.exchange();
    assert_eq!(mail.borrow().deliveries, 1);
    c.exchange();
    let letter = &c.all(Mailbox::Inbox)[0];
    assert_eq!(
        (&*letter.entry.name, &letter.entry.account),
        ("Dora Maar", &dora.account)
    );

    // Ada is back, and doesn't need the password.
    let a = Desk::on(d.mac, &mail, &ada, &time, 22);
    assert_eq!(a.outbox().len(), 1);
    a.letters.exchange(&a.mac, &a.session, None).1.unwrap();
    b1.exchange();
    let letter = &b1.all(Mailbox::Inbox)[0];
    assert_eq!(
        (&*letter.entry.name, &letter.entry.account),
        ("Ada Lovelace", &ada.account)
    );
    assert_eq!(a.letters.macs(&a.mac).unwrap().len(), 1);
}

#[test]
fn another_vault_key_changes_nothing() {
    set_up!(mail, time, ada, ben, a, b1, b2);
    a.write(&ben.by_address(), "One");
    a.exchange();
    b1.exchange();
    a.write(&a.contact(&ben), "Two");
    b1.mac.app(|v| v.change_key(VaultKey::from_bytes([9; 32])));
    a.mac.app(|v| v.change_key(VaultKey::from_bytes([8; 32])));
    b1.write(&b1.contact(&ada), "Reply");
    b1.exchange();
    a.exchange();
    b1.exchange();
    assert_eq!(
        (a.sent(), a.inbox()),
        (vec!["One".into(), "Two".into()], vec!["Reply".into()])
    );
    assert_eq!(b1.inbox(), ["One", "Two"]);
    assert_eq!(
        a.letters.macs(&a.mac).unwrap().len(),
        1,
        "still the same device"
    );
}

#[test]
fn keys_and_waiting_letters_never_sync() {
    set_up!(mail, time, ada, ben, a, b1, b2);
    let online = Online::new();
    a.write(&ben.by_address(), "Hello");
    b1.sync(&online);
    a.sync(&online);
    assert_eq!(online.borrow().records.len(), 0);
    a.exchange();
    a.sync(&online);
    assert_eq!(
        online.borrow().records.len(),
        2,
        "the letter in Sent and the contact"
    );
}

#[test]
fn prekeys_are_filled_up_replaced_and_deleted() {
    set_up!(mail, time, ada, ben, a, b1, b2);
    let signed = |mail: &FakeMail| mail.borrow().signed_prekey(&ben.account, 1);
    let first = signed(&mail);
    // As if 60 strangers had written to Ben.
    let request = rolltop_wire::letters::BundlesRequest {
        account_id: ben.account.clone(),
        list_version: 2,
        devices: vec![1],
    };
    for _ in 0..60 {
        rolltop_letters::Server::bundles(&a.session, &request).unwrap();
    }
    assert_eq!(mail.borrow().prekeys(&ben.account, 1), 40);
    time.pass(HOUR);
    b1.exchange();
    assert_eq!(mail.borrow().prekeys(&ben.account, 1), 100);
    assert_eq!(signed(&mail), first);

    time.pass(7 * DAY);
    b1.exchange();
    let second = signed(&mail);
    assert!(second > first);
    let has = |id: u32| {
        let items = b1.mac.app(|v| v.local_items(Area::Sessions, ""));
        let name = format!("/signed-prekey/{id}");
        items.iter().any(|(item, _)| item.ends_with(&name))
    };
    assert!(has(first) && has(second));
    // A letter that was made for the old one still arrives.
    a.write(&ben.by_address(), "Hello");
    a.exchange();
    time.pass(100 * DAY);
    b1.exchange();
    assert!(has(first) && has(second));
    assert_eq!(b1.inbox(), ["Hello"]);
    time.pass(31 * DAY);
    b1.exchange();
    assert!(!has(first) && has(second));
    // Sessions that exist don't need it.
    b1.write(&b1.contact(&ada), "Still here");
    b1.exchange();
    a.exchange();
    assert_eq!(a.inbox(), ["Still here"]);
}

#[test]
fn a_new_session_needs_no_password_and_a_new_mac_does() {
    set_up!(mail, time, ada, ben, a, b1, b2);
    b1.session.number = 50;
    let (_, result) = b1.letters.exchange(&b1.mac, &b1.session, None);
    result.unwrap();
    assert_eq!(b1.letters.macs(&b1.mac).unwrap().len(), 2);

    let b3 = Desk::new(&mail, &ben, &time, 51);
    let (_, result) = b3.letters.exchange(&b3.mac, &b3.session, None);
    assert!(matches!(result, Err(Error::NeedsPassword)));
    assert_eq!(
        mail.borrow()
            .device_list(&ben.account)
            .read()
            .unwrap()
            .devices
            .len(),
        2
    );
}
