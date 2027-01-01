//! The writer's address in a letter: who has it, and whom the reader's app believes.

mod common;

use common::*;
use rolltop_letters::{Error, Letters, Status, To};
use rolltop_vault::local::{Area, Change, Commit};
use rolltop_vault::mail::{Contact, Mailbox};
use rolltop_wire::letters::LetterId;

const HOUR: u64 = 60 * 60 * 1000;
const DAY: u64 = 24 * HOUR;

/// Ada and Mal with one Mac each and Ben with two, all with letters turned on.
macro_rules! set_up {
    ($mail:ident, $time:ident, $ada:ident, $ben:ident, $mal:ident, $a:ident, $b1:ident, $b2:ident, $m:ident) => {
        let $mail = FakeMail::new();
        let $time = Time::new();
        let $ada = Person::new(&$mail, 1, "Ada Lovelace");
        let $ben = Person::new(&$mail, 2, "Ben Jonson");
        let $mal = Person::new(&$mail, 3, "Mal Volio");
        #[allow(unused_mut)]
        let mut $a = Desk::new(&$mail, &$ada, &$time, 1);
        #[allow(unused_mut)]
        let mut $b1 = Desk::new(&$mail, &$ben, &$time, 2);
        let $b2 = Desk::new(&$mail, &$ben, &$time, 3);
        let $m = Desk::new(&$mail, &$mal, &$time, 4);
        for desk in [&$a, &$b1, &$b2, &$m] {
            desk.exchange();
        }
    };
}

/// Changes the JSON of what is waiting to be sent.
fn rewrite(desk: &Desk<'_>, change: impl Fn(&str) -> String) {
    desk.mac.app(|vault| {
        let items = vault.local_items(Area::Outbox, "")?.into_iter();
        let items = items.map(|(name, contents)| {
            let changed = change(std::str::from_utf8(&contents).unwrap());
            Change {
                area: Area::Outbox,
                name,
                contents: Some(changed.into_bytes().into()),
            }
        });
        vault.commit(Commit {
            items: items.collect(),
            ..Commit::default()
        })
    });
}

/// The JSON of a letter is a string in the JSON of the outbox.
fn claim(name: &str, address: &str) -> String {
    format!(r#"\"name\":\"{name}\",\"address\":\"{address}\""#)
}

/// As a version of the app wrote it that didn't know the user's address.
fn make_old(desk: &Desk<'_>) {
    let claim = format!(r#",\"address\":\"{ADDRESS}\""#);
    rewrite(desk, |entry| {
        assert_eq!(entry.matches(&claim).count(), 1, "{entry}");
        entry.replace(&claim, "")
    });
}

fn is_old(desk: &Desk<'_>, id: &LetterId) -> bool {
    let items = desk.mac.app(|vault| vault.local_items(Area::Outbox, ""));
    let item = items.iter().find(|(name, _)| name.ends_with(&id.to_text()));
    !String::from_utf8_lossy(&item.expect("the letter").1).contains(r#"\"address\""#)
}

/// Letters of somebody who signed in before the app kept their address.
fn without_address(owner: &Person, time: &Time) -> Letters {
    let (time, identity) = (time.clone(), owner.identity.clone());
    Letters::with_clock(
        owner.account.clone(),
        identity,
        owner.name.into(),
        None,
        move || time.now(),
    )
}

/// Returns how many contacts have got an address.
#[track_caller]
fn check(desk: &Desk<'_>) -> (usize, Option<u64>) {
    let (checked, result) = desk.letters.check_addresses(&desk.vault(), &desk.session);
    result.unwrap();
    (checked.contacts.len(), checked.wait_seconds)
}

fn contact(desk: &Desk<'_>, person: &Person) -> Contact {
    let contact = desk.mac.app(|v| Ok(v.contact_of(&person.account)));
    contact.expect("a contact")
}

/// Nothing of the address is anywhere that the user or another Mac can see.
#[track_caller]
fn assert_unknown(desk: &Desk<'_>, person: &Person) {
    let contact = contact(desk, person);
    assert_eq!((contact.address, contact.is_name_confirmed), (None, false));
}

fn lookups(mail: &FakeMail) -> usize {
    let requests = &mail.borrow().requests;
    requests.iter().filter(|r| **r == "find_recipient").count()
}

/// What is still to be checked, and what was refused.
fn claims(desk: &Desk<'_>) -> Vec<String> {
    let notes = desk.mac.app(|vault| vault.local_items(Area::Notes, ""));
    let notes = notes
        .into_iter()
        .filter(|(name, _)| name.contains("/claim/"));
    notes
        .map(|(_, claim)| String::from_utf8(claim.to_vec()).unwrap())
        .collect()
}

#[test]
fn the_writers_address_reaches_the_contact_once_it_is_checked() {
    set_up!(mail, time, ada, ben, mal, a, b1, b2, _m);
    let _ = mal;
    a.write(&ben.by_address(), "One");
    a.write(&ben.by_address(), "Two");
    a.exchange();
    mail.borrow_mut().requests.clear();
    b1.exchange();
    assert_eq!(b1.inbox(), ["One", "Two"]);
    assert_unknown(&b1, &ada);
    assert_eq!(lookups(&mail), 0, "letters don't wait for it");

    // Once for both letters, and never again.
    assert_eq!(check(&b1), (1, None));
    let adas = contact(&b1, &ada);
    assert_eq!(adas.address.as_deref(), Some(ADDRESS));
    assert!(adas.is_name_confirmed && adas.is_address_from_letter);
    assert!(claims(&b1).is_empty());
    a.write(&a.contact(&ben), "Three");
    a.exchange();
    b1.exchange();
    assert_eq!(check(&b1), (0, None));
    assert_eq!(lookups(&mail), 1);

    // The other Mac has the letter itself, and the address by syncing.
    let online = Online::new();
    b2.exchange();
    assert_eq!(claims(&b2).len(), 1);
    b1.sync(&online);
    b2.sync(&online);
    assert_eq!(contact(&b2, &ada), contact(&b1, &ada));
    assert_eq!(check(&b2), (0, None));
    assert_eq!((lookups(&mail), claims(&b2).len()), (1, 0));
}

#[test]
fn a_false_address_is_never_shown_or_kept() {
    set_up!(mail, time, ada, ben, mal, a, _b1, _b2, m);
    let _ = ada;
    let truth = claim(mal.name, ADDRESS);
    // Ben's own, nobody's, and ones that nobody can have.
    for (round, (name, address, is_possible)) in [
        (ben.name, ADDRESS, true),
        (mal.name, "221B Baker Street", true),
        (mal.name, "Short", false),
        (mal.name, r"12 St James\\u0007s Square", false),
    ]
    .into_iter()
    .enumerate()
    {
        time.pass(DAY);
        m.write(&ada.by_address(), &format!("Round {round}"));
        rewrite(&m, |entry| {
            assert!(entry.contains(&truth), "{entry}");
            entry.replace(&truth, &claim(name, address))
        });
        m.exchange();
        mail.borrow_mut().requests.clear();
        a.exchange();
        assert_eq!(a.inbox().len(), round + 1);
        assert_unknown(&a, &mal);
        assert_eq!(check(&a), (0, None));
        assert_unknown(&a, &mal);
        assert_eq!(lookups(&mail), usize::from(is_possible), "{address}");
        // What it said is forgotten.
        assert!(!claims(&a).concat().contains(address));
        assert!(a.mac.app(|v| Ok(v.contact_of(&ben.account))).is_none());
    }

    // More letters make no more lookups, whatever they say.
    time.pass(DAY);
    mail.borrow_mut().requests.clear();
    for (round, name) in ["Ben Jonson", "Eve Dropper"].into_iter().enumerate() {
        m.write(&m.contact(&ada), &format!("More {round}"));
        rewrite(&m, |entry| entry.replace(mal.name, name));
        m.exchange();
        a.exchange();
        check(&a);
    }
    assert_eq!(lookups(&mail), 1);
    m.write(&m.contact(&ada), "The truth, but too soon");
    m.exchange();
    a.exchange();
    assert_eq!(check(&a), (0, None));
    assert_unknown(&a, &mal);
    time.pass(DAY);
    m.write(&m.contact(&ada), "The truth");
    m.exchange();
    a.exchange();
    assert_eq!(check(&a), (1, None));
    assert_eq!(contact(&a, &mal).address.as_deref(), Some(ADDRESS));
}

#[test]
fn an_address_that_the_user_typed_stays() {
    set_up!(mail, time, ada, ben, mal, a, b1, b2, _m);
    let _ = mal;
    let typed = "12 ST JAMES'S\nSQUARE";
    let to_ada = To::Person {
        name: "ada lovelace".into(),
        address: typed.into(),
    };
    b1.write(&to_ada, "First");
    b1.exchange();
    a.exchange();
    a.write(&ben.by_address(), "Second");
    a.exchange();
    b1.exchange();
    mail.borrow_mut().requests.clear();
    assert!(claims(&b1).is_empty());
    assert_eq!((check(&b1), lookups(&mail)), ((0, None), 0));
    let adas = contact(&b1, &ada);
    assert_eq!(adas.address.as_deref(), Some(typed));
    assert!(!adas.is_address_from_letter);

    // Ben's other Mac has it from the letter. Whichever syncs first, what Ben typed wins.
    b2.exchange();
    assert_eq!(check(&b2), (1, None));
    assert_eq!(contact(&b2, &ada).address.as_deref(), Some(ADDRESS));
    let online = Online::new();
    for desk in [&b2, &b1, &b2, &b1] {
        desk.sync(&online);
    }
    for desk in [&b1, &b2] {
        assert_eq!(contact(desk, &ada).address.as_deref(), Some(typed));
    }
}

/// The app can stop, and the connection can fail, before and after everything that a check does.
fn interrupt_checks(fault: Option<Fault>) {
    for step in 0.. {
        set_up!(mail, time, ada, ben, mal, a, b1, _b2, m);
        a.write(&ben.by_address(), "Hello");
        m.write(&ben.by_address(), "False");
        rewrite(&m, |entry| entry.replace(mal.name, "Cleo Patra"));
        a.exchange();
        m.exchange();
        match fault {
            Some(fault) => mail.fail_after(step, fault),
            None => b1.mac.app(|v| Ok(v.fail_after_commits(step))),
        }
        let mut is_over = b1.try_exchange().1.is_ok();
        let (_, result) = (b1.letters).check_addresses(&b1.vault(), &b1.session);
        is_over &= result.is_ok();
        mail.take_fault();
        b1.restart();
        assert_unknown_or_true(&b1, &ada, &mal);
        b1.exchange();
        check(&b1);
        assert_eq!(b1.inbox(), ["False", "Hello"], "{fault:?} {step}");
        assert_eq!(contact(&b1, &ada).address.as_deref(), Some(ADDRESS));
        assert_unknown(&b1, &mal);
        if is_over {
            assert!(step >= 4, "too few steps to be true: {step}");
            break;
        }
    }
}

#[test]
fn the_app_can_stop_during_a_check() {
    interrupt_checks(None);
}

#[test]
fn the_connection_can_fail_during_a_check() {
    interrupt_checks(Some(Fault::Lost));
}

#[test]
fn answers_can_get_lost_during_a_check() {
    interrupt_checks(Some(Fault::AnswerLost));
}

fn assert_unknown_or_true(desk: &Desk<'_>, ada: &Person, mal: &Person) {
    for contact in desk.mac.app(|v| Ok(v.contacts())) {
        assert!(contact.address.is_none() || contact.account == ada.account);
        assert!(contact.account != mal.account || !contact.is_name_confirmed);
    }
}

#[test]
fn many_strangers_leave_the_user_most_lookups() {
    set_up!(mail, time, ada, ben, mal, a, b1, _b2, _m);
    let _ = (&a, &mal);
    let strangers: Vec<_> = (0..12)
        .map(|n| Person::new(&mail, 50 + n, format!("Stranger {n}").leak()))
        .collect();
    for (n, stranger) in strangers.iter().enumerate() {
        let desk = Desk::new(&mail, stranger, &time, 50 + n as u32);
        desk.exchange();
        desk.write(&ben.by_address(), &format!("From {n:02}"));
        desk.exchange();
    }
    mail.borrow_mut().requests.clear();
    b1.exchange();
    assert_eq!(b1.inbox().len(), 12);
    assert_eq!(check(&b1), (5, Some(3600)));
    assert_eq!(check(&b1), (0, Some(3600)));
    assert_eq!(lookups(&mail), 5);
    // A restart doesn't give more.
    b1.restart();
    time.pass(HOUR / 2);
    assert_eq!(check(&b1), (0, Some(1800)));
    b1.write(&ada.by_address(), "To someone new");
    b1.exchange();
    assert_eq!(b1.sent(), ["To someone new"]);

    // The server has its own limit. It is asked only once about that.
    time.pass(HOUR / 2);
    mail.borrow_mut().requests.clear();
    mail.borrow_mut().is_limited = Some("find_recipient");
    assert_eq!(check(&b1), (0, Some(60)));
    assert_eq!((check(&b1), lookups(&mail)), ((0, Some(60)), 1));
    mail.borrow_mut().is_limited = None;
    time.pass(60_000);
    assert_eq!(check(&b1).0, 4, "the one that was refused counts");
    time.pass(HOUR);
    assert_eq!(check(&b1), (3, None));
    for stranger in &strangers {
        assert_eq!(contact(&b1, stranger).address.as_deref(), Some(ADDRESS));
    }
}

#[test]
fn nobody_writes_without_their_address() {
    set_up!(mail, time, ada, ben, mal, a, b1, _b2, _m);
    let _ = mal;
    let wrong = Letters::new(
        ada.account.clone(),
        ada.identity.clone(),
        ada.name.into(),
        Some("221B Baker Street".into()),
    );
    for letters in [without_address(&ada, &time), wrong] {
        let error = letters.write(&a.mac, &ben.by_address(), "", "Hello");
        assert!(matches!(error, Err(Error::NeedsAddress)), "{error:?}");
        assert_eq!(a.outbox(), []);
    }
    // Everything else goes on.
    a.letters = without_address(&ada, &time);
    b1.write(&ada.by_address(), "Hello");
    b1.exchange();
    a.exchange();
    assert_eq!((a.inbox(), check(&a)), (vec!["Hello".into()], (1, None)));
}

/// Those that were waiting when the app was updated.
#[test]
fn an_older_letter_gets_the_address_if_it_is_certain_that_nobody_has_it() {
    set_up!(mail, time, ada, ben, mal, a, b1, b2, _m);
    let _ = mal;
    // The user hasn't been asked yet, and the letter was sent long ago as far as they know.
    a.write(&ben.by_address(), "As it was");
    make_old(&a);
    a.letters = without_address(&ada, &time);
    a.exchange();
    b1.exchange();
    assert_eq!(b1.inbox(), ["As it was"]);
    assert!(claims(&b1).is_empty());
    assert_eq!(check(&b1), (0, None));
    assert_unknown(&b1, &ada);

    // It may have arrived, so it stays the same letter.
    a.restart();
    let id = a.write(&a.contact(&ben), "Lost answer");
    make_old(&a);
    a.letters = without_address(&ada, &time);
    mail.lose_answer_to("send");
    assert!(a.try_exchange().1.is_err());
    assert!(a.outbox()[0].may_be_sent && is_old(&a, &id));
    a.restart();
    b1.exchange();
    a.exchange();
    b2.exchange();
    assert_eq!((a.outbox(), mail.borrow().deliveries), (vec![], 2));
    assert!(claims(&b1).is_empty() && claims(&b2).is_empty());

    // It was refused, so nobody has it.
    a.write(&a.contact(&ben), "Full");
    make_old(&a);
    mail.borrow_mut().is_full = true;
    a.letters = without_address(&ada, &time);
    a.exchange();
    assert!(matches!(a.outbox()[0].status, Status::MailboxFull { .. }));
    a.restart();
    time.pass(HOUR);
    a.exchange();
    assert!(!is_old(&a, &a.outbox()[0].id));
    mail.borrow_mut().is_full = false;
    time.pass(HOUR);
    a.exchange();
    let all = ["As it was", "Full", "Lost answer"];
    assert_eq!(a.sent(), all);
    let online = Online::new();
    for desk in [&b1, &b2, &b1] {
        desk.exchange();
        desk.sync(&online);
        // Each is one letter, whichever Mac got it.
        assert_eq!(desk.inbox(), all);
    }
    assert_eq!(check(&b2), (1, None));
}

/// The largest letter still fits with the address.
#[test]
fn a_letter_of_any_size_has_the_address() {
    set_up!(mail, time, ada, ben, mal, a, b1, _b2, _m);
    let _ = (mal, &time);
    let body = "x".repeat(rolltop_vault::MAX_NOTE_BYTES);
    a.letters
        .write(&a.mac, &ben.by_address(), "", &body)
        .unwrap();
    a.exchange();
    b1.exchange();
    assert_eq!(b1.all(Mailbox::Inbox)[0].body.len(), body.len());
    assert_eq!(check(&b1), (1, None));
    assert_eq!(contact(&b1, &ada).address.as_deref(), Some(ADDRESS));
}
