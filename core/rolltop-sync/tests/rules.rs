//! One test for each rule in the crate documentation.

mod common;

use std::cell::{Cell, RefCell};

use common::*;
use rolltop_client::Error as ClientError;
use rolltop_crypto::{RecordKey, open_record, seal_record};
use rolltop_sync::{Changes, Conflict, Error, LostName, Server, sync};
use rolltop_vault::sync::Backup;
use rolltop_vault::uuid::Uuid;
use rolltop_vault::{SharedVault, Vault, VaultError, VaultKey};
use rolltop_wire::ApiError;
use rolltop_wire::vault::{Ciphertext, PushRequest, Record, RecordId};

const HOUR: i64 = 3_600_000;

struct Setup {
    server: Online,
    time: Time,
    a: Mac,
    b: Mac,
}

/// Two Macs with the same account.
fn setup() -> Setup {
    setup_with_clock_error(0)
}

/// B's clock is off by so many milliseconds.
fn setup_with_clock_error(clock_error: i64) -> Setup {
    let time = Time::new();
    Setup {
        server: Online::new(),
        a: Mac::new(&time, 1),
        b: Mac::with_clock_error(&time, 2, clock_error),
        time,
    }
}

impl Setup {
    /// Syncs until both Macs have everything, and checks that they show the same.
    #[track_caller]
    fn settle(&self) {
        for mac in [&self.a, &self.b, &self.a] {
            assert_eq!(mac.sync(&self.server).unwrap().waiting, 0);
        }
        assert_eq!(self.a.everything(), self.b.everything());
        let stored = self.server.borrow().stored;
        self.b.sync(&self.server).unwrap();
        assert_eq!(self.server.borrow().stored, stored);
    }

    /// A note that both Macs have.
    fn shared_note(&self, title: &str) -> Uuid {
        let id = self.a.note(title).id;
        self.settle();
        self.time.pass(1000);
        id
    }

    fn shared_folder(&self, title: &str) -> Uuid {
        let id = self.a.app(|v| v.create_folder(None, title)).id;
        self.settle();
        id
    }

    /// Pushes `mac`'s changes and loses the answer.
    fn sync_and_lose_answer(&self, mac: &Mac) {
        let link = Link {
            server: &self.server,
            pull: |server: &Online, cursor| server.borrow_mut().pull(cursor),
            push: |server: &Online, request: &PushRequest| {
                server.borrow_mut().push(request);
                Err(offline())
            },
        };
        assert!(matches!(mac.sync(&link), Err(Error::Offline(_))));
    }
}

/// How many notes and folders the server has, and how many changes it doesn't have.
fn backup(mac: &Mac) -> (u32, u32, u32) {
    let backup = mac.backup();
    assert_eq!(backup.letters, 0);
    (backup.notes, backup.folders, backup.waiting)
}

fn parent(mac: &Mac, id: Uuid) -> Option<Uuid> {
    mac.app(|v| v.get_entry(id)).parent_id
}

fn title(mac: &Mac, id: Uuid) -> String {
    mac.app(|v| v.get_entry(id)).title
}

fn record_id(id: Uuid) -> RecordId {
    RecordId::from_bytes(*id.as_bytes())
}

// ---- Notes ----

#[test]
fn the_newer_edit_keeps_the_note() {
    for b_is_newer in [true, false] {
        let s = setup();
        let folder = s.shared_folder("folder");
        let note = s.shared_note("old");
        s.a.app(|v| v.move_entry(note, Some(folder)));
        s.settle();

        let (first, second) = if b_is_newer {
            (&s.a, &s.b)
        } else {
            (&s.b, &s.a)
        };
        first.edit(note, "older");
        s.time.pass(1);
        second.edit(note, "newer");
        // A syncs first in both cases.
        s.a.sync(&s.server).unwrap();
        let (_, changes) = s.b.sync_changes(&s.server);
        assert_eq!(changes.conflicts.len(), 1);
        let Conflict { note: of, copy } = changes.conflicts[0];
        assert_eq!(of, note);
        assert_eq!(changes.rewritten.contains(&note), !b_is_newer);
        assert!(changes.changed.contains(&copy) && !changes.rewritten.contains(&copy));
        s.settle();

        assert_eq!(title(&s.a, note), "newer");
        assert_eq!(s.a.notes(), ["newer", "older"]);
        let copy = s.a.app(|v| v.get_entry(copy));
        assert_eq!(
            (copy.parent_id, copy.conflict_of),
            (Some(folder), Some(note))
        );
    }
}

#[test]
fn a_title_against_a_body_is_a_conflict_and_equal_edits_are_not() {
    let s = setup();
    let note = s.shared_note("title");
    let with_title = body("new title");
    s.a.app(|v| v.update_note(note, "new title", &with_title));
    s.b.app(|v| v.update_note(note, "title", "# title\n\nnew text"));
    s.settle();
    assert_eq!(s.a.everything().len(), 2);

    let s = setup();
    let note = s.shared_note("a");
    s.a.edit(note, "b");
    s.time.pass(1);
    s.b.edit(note, "b");
    s.settle();
    assert_eq!(s.a.notes(), ["b"]);
}

#[test]
fn a_clock_that_must_be_wrong_does_not_decide() {
    // B's clock is far ahead, or behind the date of the version it edits. B syncs last,
    // so A's text is on the server.
    for clock_error in [HOUR, 100_000 * HOUR, -HOUR, -100_000 * HOUR] {
        let s = setup_with_clock_error(clock_error);
        let note = s.shared_note("old");
        s.b.edit(note, "b");
        s.time.pass(1);
        s.a.edit(note, "a");
        s.settle();
        let expected = if clock_error > 0 { "b" } else { "a" };
        // B is the one that merges, and its own clock can't show it that it is ahead.
        assert_eq!(title(&s.a, note), expected, "{clock_error}");
        assert_eq!(s.a.notes(), ["a", "b"]);
    }
    // When A merges, it sees that B's date is in the future.
    let s = setup_with_clock_error(HOUR);
    let note = s.shared_note("old");
    s.a.edit(note, "a");
    s.b.edit(note, "b");
    s.b.sync(&s.server).unwrap();
    s.settle();
    assert_eq!(title(&s.a, note), "b", "the server's version stays");
    assert_eq!(s.a.notes(), ["a", "b"]);
}

#[test]
fn a_lost_answer_makes_no_conflict() {
    // The push arrives, B goes on from it, and only then does A hear of it.
    let s = setup();
    let note = s.shared_note("1");
    s.a.edit(note, "2");
    s.sync_and_lose_answer(&s.a);
    s.b.sync(&s.server).unwrap();
    s.b.edit(note, "3");
    s.b.sync(&s.server).unwrap();
    s.settle();
    assert_eq!(s.a.notes(), ["3"]);

    // The same, but A has gone on too. Its sent version is what both have in common.
    s.a.edit(note, "4");
    s.sync_and_lose_answer(&s.a);
    s.a.app(|v| v.create_folder(None, "folder"));
    let folder =
        s.a.everything()
            .iter()
            .find(|e| e.body.is_empty())
            .unwrap()
            .entry
            .id;
    s.a.app(|v| v.move_entry(note, Some(folder)));
    s.b.sync(&s.server).unwrap();
    s.b.edit(note, "5");
    s.b.sync(&s.server).unwrap();
    s.settle();
    assert_eq!(
        (s.a.notes(), parent(&s.a, note)),
        (vec!["5".into()], Some(folder))
    );
}

#[test]
fn two_macs_that_notice_the_same_conflict_make_one_copy() {
    let s = setup();
    let note = s.shared_note("old");
    s.b.edit(note, "b");
    s.time.pass(1);
    s.a.edit(note, "a");
    // B's edit arrives, B doesn't know. A makes a conflict copy. Then B hears "stale".
    s.sync_and_lose_answer(&s.b);
    let (_, changes) = s.a.sync_changes(&s.server);
    assert_eq!(changes.conflicts.len(), 1);
    s.settle();
    assert_eq!(s.a.notes(), ["a", "b"]);

    // Now neither can know what the other did: two vaults that start from nothing hold
    // the same two versions, and both merge them before either has pushed.
    let time = Time::new();
    let (server, other_server) = (Online::new(), Online::new());
    let mut macs: Vec<Mac> = (1..=4).map(|n| Mac::new(&time, n)).collect();
    let note = macs[0].note("old").id;
    let (first, rest) = macs.split_at_mut(1);
    rest.iter_mut().for_each(|mac| first[0].copy_to(mac));
    macs[0].edit(note, "x");
    macs[1].edit(note, "x");
    time.pass(1);
    macs[2].edit(note, "y");
    macs[3].edit(note, "y");
    macs[0].sync(&server).unwrap();
    macs[2].sync(&server).unwrap();
    macs[1].sync(&other_server).unwrap();
    macs[3].sync(&other_server).unwrap();
    // The two that settled the conflict now meet.
    let copy = |mac: &Mac| {
        let everything = mac.everything();
        assert_eq!(everything.len(), 2);
        everything
            .into_iter()
            .find(|s| s.entry.conflict_of.is_some())
            .unwrap()
            .entry
            .id
    };
    assert_eq!(copy(&macs[2]), copy(&macs[3]));
}

#[test]
fn a_mac_that_was_offline_for_long_just_catches_up() {
    let s = setup();
    let note = s.shared_note("start");
    for n in 0..100 {
        s.a.edit(note, &n.to_string());
        s.a.sync(&s.server).unwrap();
    }
    s.settle();
    assert_eq!(s.b.notes(), ["99"]);
}

#[test]
fn taking_turns_never_makes_a_conflict() {
    let s = setup();
    let folder = s.shared_folder("folder");
    let note = s.shared_note("start");
    let mut random = Random(5);
    for n in 0..60 {
        let mac = random.pick(&[&s.a, &s.b]).unwrap();
        while mac.sync(&s.server).is_err() {}
        match random.below(3) {
            0 => drop(mac.app(|v| v.move_entry(note, None))),
            1 => drop(mac.app(|v| v.move_entry(note, Some(folder)))),
            _ => drop(mac.edit(note, &n.to_string())),
        }
        if random.percent(50) {
            s.sync_and_lose_answer(mac);
        }
        // More edits after the lost push, and then a good connection.
        mac.edit(note, &format!("{n}, again"));
        mac.sync(&s.server).unwrap();
    }
    s.settle();
    assert_eq!(s.a.notes().len(), 1);
}

// ---- Folders and moves ----

#[test]
fn a_move_and_an_edit_are_both_kept() {
    let s = setup();
    let folder = s.shared_folder("folder");
    let note = s.shared_note("old");
    s.a.app(|v| v.move_entry(note, Some(folder)));
    s.b.edit(note, "new");
    s.settle();
    assert_eq!(
        (title(&s.a, note).as_str(), parent(&s.a, note)),
        ("new", Some(folder))
    );
    assert_eq!(s.a.notes(), ["new"]);
}

#[test]
fn the_first_move_and_the_first_name_on_the_server_stay() {
    let s = setup();
    let (x, y) = (s.shared_folder("x"), s.shared_folder("y"));
    let folder = s.shared_folder("name");
    s.a.app(|v| v.move_entry(folder, Some(x)));
    s.a.app(|v| v.rename_folder(folder, "a"));
    s.b.app(|v| v.move_entry(folder, Some(y)));
    s.b.app(|v| v.rename_folder(folder, "b"));
    s.a.sync(&s.server).unwrap();
    let (_, changes) = s.b.sync_changes(&s.server);
    let name = "b".to_owned();
    assert_eq!(changes.lost_names, [LostName { folder, name }]);
    s.settle();
    assert_eq!(
        (title(&s.b, folder).as_str(), parent(&s.b, folder)),
        ("a", Some(x))
    );
}

#[test]
fn folders_that_were_moved_into_each_other_stay_reachable() {
    for move_lowest in [true, false] {
        let mut s = setup();
        let (x, y) = (s.shared_folder("x"), s.shared_folder("y"));
        let note = s.shared_note("note");
        s.a.app(|v| v.move_entry(note, Some(y)));
        s.settle();
        s.a.app(|v| v.move_entry(x, Some(y)));
        s.b.app(|v| v.move_entry(y, Some(x)));
        s.settle();
        let (top, inside) = (x.min(y), x.max(y));
        assert_eq!((parent(&s.a, top), parent(&s.a, inside)), (None, Some(top)));

        // Moving one of them out leaves the other where it is shown.
        if move_lowest {
            let place = s.a.app(|v| v.create_folder(None, "place")).id;
            s.a.app(|v| v.move_entry(top, Some(place)));
            assert_eq!(
                (parent(&s.a, top), parent(&s.a, inside)),
                (Some(place), Some(top))
            );
        } else {
            s.a.app(|v| v.move_entry(inside, None));
            assert_eq!((parent(&s.a, top), parent(&s.a, inside)), (None, None));
        }
        let before = s.a.everything();
        s.a.restart();
        assert_eq!(s.a.everything(), before);
        s.settle();
    }
}

// ---- Deletions ----

#[test]
fn a_deletion_reaches_other_macs_and_does_not_come_back() {
    let s = setup();
    let folder = s.shared_folder("folder");
    let note = s.shared_note("note");
    s.a.app(|v| v.move_entry(note, Some(folder)));
    s.settle();
    s.a.app(|v| v.delete(folder));
    s.a.sync(&s.server).unwrap();
    let (_, changes) = s.b.sync_changes(&s.server);
    let mut deleted = changes.deleted;
    deleted.sort();
    assert_eq!(deleted, [folder.min(note), folder.max(note)]);
    s.settle();
    assert!(s.b.everything().is_empty());

    // Made and deleted between two syncs: nobody has to know.
    let pushes = s.server.borrow().pushes;
    let short = s.a.note("short").id;
    s.a.app(|v| v.delete(short));
    s.settle();
    assert_eq!(s.server.borrow().pushes, pushes);

    // Made, sent without hearing back, and deleted.
    let sent = s.a.note("sent").id;
    s.sync_and_lose_answer(&s.a);
    s.a.app(|v| v.delete(sent));
    s.settle();
    assert!(s.b.everything().is_empty());
}

#[test]
fn an_edit_wins_against_a_deletion() {
    for deletion_is_first in [true, false] {
        let s = setup();
        let note = s.shared_note("old");
        s.a.app(|v| v.delete(note));
        s.b.edit(note, "new");
        let first = if deletion_is_first { &s.a } else { &s.b };
        first.sync(&s.server).unwrap();
        s.settle();
        assert_eq!(s.a.notes(), ["new"]);
        assert_eq!(title(&s.a, note), "new");
        // Now that everybody knows of the edit, deleting works.
        s.a.app(|v| v.delete(note));
        s.settle();
        assert!(s.b.everything().is_empty());
    }
}

#[test]
fn a_note_added_to_a_deleted_folder_is_at_the_top() {
    let s = setup();
    let folder = s.shared_folder("folder");
    let old = s.shared_note("old");
    s.a.app(|v| v.move_entry(old, Some(folder)));
    s.settle();
    s.a.app(|v| v.delete(folder));
    let new =
        s.b.app(|v| v.create_note(Some(folder), "new", &body("new")))
            .id;
    s.settle();
    assert_eq!(s.a.notes(), ["new"]);
    assert_eq!(parent(&s.b, new), None);
}

// ---- The user goes on during a sync ----

#[test]
fn an_unanswered_push_is_sent_again_unchanged() {
    let mut s = setup();
    let note = s.a.note("sent").id;
    let seen = RefCell::new(Vec::new());
    let link = Link {
        server: &s.server,
        pull: |server: &Online, cursor| server.borrow_mut().pull(cursor),
        push: |_: &Online, request: &PushRequest| {
            seen.borrow_mut().push(request.clone());
            Err(offline())
        },
    };
    assert!(s.a.sync(&link).is_err());
    s.a.edit(note, "edited since");
    s.a.restart();
    assert!(s.a.sync(&link).is_err());
    s.a.app(|v| v.delete(note));
    assert!(s.a.sync(&link).is_err());
    let seen = seen.into_inner();
    assert_eq!(seen.len(), 3);
    assert!(seen.iter().all(|request| *request == seen[0]));
}

#[test]
fn edits_during_a_sync_are_kept_and_sent() {
    let s = setup();
    let note = s.shared_note("1");
    s.a.edit(note, "2");
    let is_first = Cell::new(true);
    let link = Link {
        server: &s.server,
        pull: |server: &Online, cursor| {
            // Fails if the sync holds the vault meanwhile.
            assert_eq!(s.a.notes().len(), 1);
            server.borrow_mut().pull(cursor)
        },
        push: |server: &Online, request: &PushRequest| {
            let answer = server.borrow_mut().push(request);
            if is_first.replace(false) {
                s.a.edit(note, "3");
            }
            Ok(answer)
        },
    };
    assert_eq!(s.a.sync(&link).unwrap().waiting, 0);
    s.settle();
    assert_eq!(s.b.notes(), ["3"]);
}

#[test]
fn typing_into_a_note_that_a_sync_changes() {
    let s = setup();
    let note = s.shared_note("old");
    let loaded = body("old");
    s.a.edit(note, "theirs");
    s.a.sync(&s.server).unwrap();
    s.b.sync(&s.server).unwrap();

    // Nothing typed: the new text stays.
    let saved = s.b.app(|v| v.save_note(note, &loaded, "old", &loaded));
    assert_eq!(
        (saved.note.title.as_str(), saved.conflict_copy),
        ("theirs", None)
    );
    // Typed: both stay.
    let saved =
        s.b.app(|v| v.save_note(note, &loaded, "typed", &body("typed")));
    assert_eq!(saved.note.title, "typed");
    let copy = s.b.app(|v| v.get_entry(saved.conflict_copy.unwrap()));
    assert_eq!(
        (copy.title.as_str(), copy.conflict_of),
        ("theirs", Some(note))
    );
    // From then on it is an ordinary save.
    let saved =
        s.b.app(|v| v.save_note(note, &body("typed"), "more", &body("more")));
    assert_eq!(saved.conflict_copy, None);
    s.settle();
    assert_eq!(s.a.notes(), ["more", "theirs"]);

    // A move alone is no reason for a copy.
    let folder = s.shared_folder("folder");
    s.a.app(|v| v.move_entry(note, Some(folder)));
    s.settle();
    let saved =
        s.b.app(|v| v.save_note(note, &body("more"), "last", &body("last")));
    assert_eq!(
        (saved.note.parent_id, saved.conflict_copy),
        (Some(folder), None)
    );

    // Deleted elsewhere: it comes back where it was, but not without any typing.
    s.settle();
    s.a.app(|v| v.delete(note));
    s.settle();
    let result =
        s.b.with(|v| v.save_note(note, &body("last"), "last", &body("last")));
    assert!(matches!(result, Some(Err(VaultError::NotFound(_)))));
    let saved =
        s.b.app(|v| v.save_note(note, &body("last"), "back", &body("back")));
    assert_eq!((saved.note.parent_id, saved.note.id), (Some(folder), note));
    assert!(saved.note.created_at.is_some());
    s.settle();
    assert_eq!(s.a.notes(), ["back", "theirs"]);
}

// ---- What is backed up ----

#[test]
fn only_what_the_server_has_confirmed_is_backed_up() {
    let s = setup();
    let note = s.a.note("one").id;
    let other = s.a.note("two").id;
    s.a.app(|v| v.create_folder(None, "folder"));
    // It never synced, also not while the server can't be reached.
    assert_eq!(backup(&s.a), (0, 0, 3));
    let down = Link {
        server: &s.server,
        pull: |_: &Online, _| Err(offline()),
        push: |_: &Online, _: &PushRequest| Err(offline()),
    };
    assert!(matches!(s.a.sync(&down), Err(Error::Offline(_))));
    assert_eq!(backup(&s.a), (0, 0, 3));

    // The server has everything, but this Mac doesn't know.
    s.sync_and_lose_answer(&s.a);
    assert_eq!(s.server.borrow().records.len(), 3);
    assert_eq!(backup(&s.a), (0, 0, 3));
    s.settle();
    assert_eq!((backup(&s.a), backup(&s.b)), ((2, 1, 0), (2, 1, 0)));

    // The server has only the old text of an edited note.
    s.a.edit(note, "changed");
    assert_eq!(backup(&s.a), (1, 1, 1));
    s.a.app(|v| v.delete(other));
    assert_eq!(backup(&s.a), (0, 1, 2));
    s.settle();
    assert_eq!(backup(&s.a), (1, 1, 0));

    // Another account has nothing of it, and this one has it still.
    let nothing = Backup {
        waiting: 2,
        ..Backup::default()
    };
    assert_eq!(s.a.app(|v| v.backup(&account(2))), nothing);
    assert_eq!(backup(&s.a), (1, 1, 0));

    // The server has lost it, and says so when it is asked.
    s.server.borrow_mut().lose_vault();
    s.a.app(|v| v.restart_pull(&account(1)));
    assert_eq!(backup(&s.a), (0, 0, 2));
    s.a.sync(&s.server).unwrap();
    assert_eq!(backup(&s.a), (1, 1, 0));
}

// ---- A server that is wrong, malicious or restored ----

#[test]
fn only_a_marker_that_opens_deletes_a_note() {
    let s = setup();
    let note = s.shared_note("note");
    let tamper = |change: &dyn Fn(&mut Record)| {
        let mut server = s.server.borrow_mut();
        server.last_seq += 1;
        let seq = server.last_seq;
        let (record_seq, record) = server.records.get_mut(&record_id(note)).unwrap();
        *record_seq = seq;
        change(record);
    };

    // A flag on the real contents does nothing.
    tamper(&|record| record.deleted = true);
    let report = s.b.sync(&s.server).unwrap();
    assert_eq!((report.unreadable, s.b.notes()), (0, vec!["note".into()]));

    // Neither does a marker that the server made up.
    let real = s.server.borrow().records[&record_id(note)].1.clone();
    tamper(&|record| {
        record.version += 1;
        let forged = seal_record(
            &RecordKey::from_bytes([0; 32]),
            note.as_bytes(),
            record.version,
            br#"{"deleted":"note"}"#,
        );
        record.ciphertext = Ciphertext::new(forged).unwrap();
    });
    assert_eq!(backup(&s.b), (1, 0, 0));
    let report = s.b.sync(&s.server).unwrap();
    assert_eq!((report.unreadable, s.b.notes()), (1, vec!["note".into()]));
    // The server no longer has what this Mac shows.
    assert_eq!(backup(&s.b), (0, 0, 0));
    // This Mac's edits wait, because the server may have something newer.
    s.b.edit(note, "edited");
    let report = s.b.sync(&s.server).unwrap();
    assert_eq!((report.unreadable, report.waiting), (1, 1));

    tamper(&|record| *record = real.clone());
    let report = s.b.sync(&s.server).unwrap();
    assert_eq!((report.unreadable, report.waiting), (0, 0));
    s.settle();
    assert_eq!(s.a.notes(), ["edited"]);
}

#[test]
fn an_older_version_from_the_server_is_noticed_and_replaced() {
    let s = setup();
    let note = s.shared_note("1");
    let deleted = s.shared_note("deleted");
    let old = s.server.borrow().records.clone();
    s.a.edit(note, "2");
    s.a.app(|v| v.delete(deleted));
    s.settle();

    // The server serves both old versions again, as if they were new.
    {
        let mut server = s.server.borrow_mut();
        for (id, (_, record)) in old {
            server.last_seq += 1;
            let seq = server.last_seq;
            server.records.insert(id, (seq, record));
        }
    }
    let (report, changes) = s.b.sync_changes(&s.server);
    assert!(report.server_went_back && changes.is_empty());
    assert_eq!((s.b.notes(), report.waiting), (vec!["2".into()], 0));
    assert!(!s.b.sync(&s.server).unwrap().server_went_back);
    s.settle();
    assert_eq!(s.a.notes(), ["2"]);
}

#[test]
fn a_server_restored_from_a_backup_gets_everything_again() {
    let mut s = setup();
    let note = s.shared_note("1");
    let backup = s.server.borrow().clone();
    s.a.edit(note, "2");
    let later = s.a.note("later").id;
    s.settle();
    s.server.replace(backup.clone());

    // The cursors are ahead of the server now.
    let (report, changes) = s.b.sync_changes(&s.server);
    assert!(report.server_went_back && changes.is_empty());
    s.settle();
    assert_eq!(s.a.notes(), ["2", "later"]);

    // This time another Mac pushes first, so that the cursors look right again. It has
    // an edit of the old version, which is no reason to lose the newer one.
    s.server.replace(backup.clone());
    let c = Mac::new(&s.time, 3);
    c.sync(&s.server).unwrap();
    s.time.pass(1000);
    c.edit(note, "c");
    for n in 0..10 {
        c.note(&format!("n{n}"));
    }
    c.sync(&s.server).unwrap();
    s.b.app(|v| v.delete(later));
    s.settle();
    c.sync(&s.server).unwrap();
    assert_eq!(c.everything(), s.a.everything());
    let notes = s.a.notes();
    assert!(
        ["c", "2"].iter().all(|t| notes.contains(&(*t).into())),
        "{notes:?}"
    );

    // An empty server.
    s.server.replace(FakeServer::new());
    let before = s.a.everything();
    s.a.restart();
    s.settle();
    assert_eq!(s.b.everything(), before);
}

/// Another Mac may have filled the new vault with so much that every cursor looks right.
#[test]
fn a_vault_that_replaces_a_lost_one_gets_everything_again() {
    let s = setup();
    let [note, moved, deleted, other] = ["1", "moved", "deleted", "other"].map(|t| s.a.note(t).id);
    s.settle();
    s.a.app(|v| v.delete(other));
    s.settle();
    s.server.replace(FakeServer::new());

    // Changes that no server had yet, on both Macs.
    let folder = s.a.app(|v| v.create_folder(None, "Work")).id;
    s.a.app(|v| v.move_entry(moved, Some(folder)));
    s.b.edit(note, "2");
    s.b.app(|v| v.delete(deleted));
    for n in 0..10 {
        s.a.note(&format!("new {n}"));
    }
    let (report, changes) = s.a.sync_changes(&s.server);
    assert!(report.server_went_back && changes.is_empty());
    assert_eq!(report.waiting, 0);
    let cursor = s.b.app(|v| v.sync_cursor());
    {
        // The record with that number has changed since, so its contents don't show it either.
        let mut server = s.server.borrow_mut();
        let next = server.last_seq + 1;
        let at_cursor = server.records.values_mut().find(|(seq, _)| *seq == cursor);
        at_cursor.unwrap().0 = next;
        server.last_seq = next;
        let page = server.pull(cursor).unwrap();
        assert!(page.at_cursor.is_none() && page.records.len() > 1);
    }

    // Everything that A knew comes back, and nothing is there twice.
    let (report, changes) = s.b.sync_changes(&s.server);
    assert!(report.server_went_back && changes.conflicts.is_empty());
    s.settle();
    let mut expected: Vec<_> = (0..10).map(|n| format!("new {n}")).collect();
    expected.extend(["2".into(), "moved".into()]);
    expected.sort();
    assert_eq!(s.b.notes(), expected);
    let parent = s.b.app(|v| v.get_entry(moved)).parent_id;
    assert_eq!(parent, Some(folder));
    // They remember the new vault.
    for mac in [&s.a, &s.b] {
        assert!(!mac.sync(&s.server).unwrap().server_went_back);
    }
}

/// Without unsaved changes, two Macs only put back what was there.
#[test]
fn a_lost_vault_makes_no_changes_on_the_macs() {
    let s = setup();
    for n in 0..5 {
        let note = s.a.note(&format!("{n}")).id;
        s.settle();
        s.b.edit(note, &format!("{n} edited"));
        s.settle();
    }
    let before = s.a.everything();
    s.server.replace(FakeServer::new());
    // At the same time: B pulls when A has sent only a part.
    let link = Link {
        server: &s.server,
        pull: |server: &Online, cursor| server.pull(cursor),
        push: |server: &Online, request: &PushRequest| {
            let mut first = request.clone();
            first.records.truncate(2);
            server.push(&first)?;
            let (_, changes) = s.b.sync_changes(server);
            assert!(changes.is_empty());
            server.push(request)
        },
    };
    let (report, changes) = s.a.sync_changes(&link);
    assert!(changes.is_empty());
    assert_eq!(report.waiting, 0);
    s.settle();
    assert_eq!(s.a.everything(), before);
    assert_eq!(s.server.borrow().stored, before.len());
}

/// Leaves the vault as if a version of the app from before vaults had ids synced last.
fn forget_vault_id(mac: &mut Mac) {
    mac.close();
    let file = rusqlite::Connection::open(&mac.path).unwrap();
    let known = file.execute("DELETE FROM meta WHERE name = 'sync_vault'", []);
    assert_eq!(known.unwrap(), 1);
    drop(file);
    mac.restart();
}

/// Versions of the app before there were ids didn't store one.
#[test]
fn a_mac_that_knows_no_vault_id_starts_over_once() {
    let mut s = setup();
    let note = s.shared_note("note");
    for mac in [&mut s.a, &mut s.b] {
        forget_vault_id(mac);
    }
    let before = s.a.everything();
    s.server.replace(FakeServer::new());
    // Only the older version's way to notice would miss this.
    let other = Mac::new(&s.time, 3);
    other.note("other");
    other.sync(&s.server).unwrap();
    other.note("another");
    other.sync(&s.server).unwrap();

    let (report, _) = s.a.sync_changes(&s.server);
    assert!(report.server_went_back);
    s.settle();
    assert_eq!(s.b.notes(), ["another", "note", "other"]);
    assert!(s.b.everything().contains(&before[0]) && before[0].entry.id == note);

    // Also if it is the same vault as before. Then there is nothing to send.
    let stored = s.server.borrow().stored;
    forget_vault_id(&mut s.a);
    assert!(s.a.sync(&s.server).unwrap().server_went_back);
    assert!(!s.a.sync(&s.server).unwrap().server_went_back);
    assert_eq!(s.server.borrow().stored, stored);
}

#[test]
fn repeated_cursor_mismatches_stop_the_sync() {
    let s = setup();
    s.a.note("one");
    s.a.note("two");
    s.a.sync(&s.server).unwrap();
    s.server.borrow_mut().page_len = 1;
    let link = Link {
        server: &s.server,
        pull: |server: &Online, cursor| {
            let mut page = server.pull(cursor)?;
            if cursor != 0 {
                page.at_cursor = Some(rolltop_wire::vault::CursorTag::from_bytes([0; 24]));
            }
            Ok(page)
        },
        push: |_: &Online, _: &PushRequest| unreachable!(),
    };
    assert!(matches!(s.b.sync(&link), Err(Error::UnexpectedAnswer)));
    s.settle();
    assert_eq!(s.b.notes(), ["one", "two"]);
}

#[test]
fn answers_that_make_no_sense_change_nothing() {
    let s = setup();
    let note = s.shared_note("note");
    let expect = |link: &dyn Fn() -> Result<rolltop_sync::Report, Error>| {
        assert!(matches!(link(), Err(Error::UnexpectedAnswer)));
        assert_eq!(s.a.notes().len(), 1);
    };
    s.a.edit(note, "edited");
    expect(&|| {
        s.a.sync(&Link {
            server: &s.server,
            pull: |server: &Online, cursor| {
                let mut page = server.borrow_mut().pull(cursor)?;
                page.more = true;
                Ok(page)
            },
            push: |server: &Online, request: &PushRequest| server.push(request),
        })
    });
    expect(&|| {
        s.a.sync(&Link {
            server: &s.server,
            pull: |server: &Online, cursor| server.pull(cursor),
            push: |server: &Online, request: &PushRequest| {
                // Do not store it: the next check needs a change still waiting.
                let mut answer = server.borrow().clone().push(request);
                answer.results.clear();
                Ok(answer)
            },
        })
    });
    // A server that always says it has something newer, but never sends it.
    let stale = Link {
        server: &s.server,
        pull: |server: &Online, cursor| server.pull(cursor),
        push: |server: &Online, request: &PushRequest| {
            let mut answer = server.borrow().clone().push(request);
            for result in &mut answer.results {
                *result = rolltop_wire::vault::PushResult::Stale {
                    current_version: 99,
                };
            }
            Ok(answer)
        },
    };
    let report = s.a.sync(&stale).unwrap();
    assert!(report.server_went_back && report.waiting > 0);
    s.settle();
    assert_eq!(s.b.notes(), ["edited"]);
}

// ---- What the app has to tell the user ----

#[test]
fn problems_are_told_apart() {
    let s = setup();
    s.a.note("note");
    let result = |error: ClientError| {
        s.a.sync(&Link {
            server: &s.server,
            pull: move |_: &Online, _| Err(error.clone()),
            push: |_: &Online, _: &PushRequest| unreachable!(),
        })
    };
    let api = |error| result(ClientError::Api(error));
    assert!(matches!(result(offline()), Err(Error::Offline(_))));
    assert!(matches!(api(ApiError::Unauthorized), Err(Error::SignedOut)));
    assert!(matches!(
        api(ApiError::Unavailable),
        Err(Error::Unavailable)
    ));
    let limited = ApiError::RateLimited {
        retry_after_seconds: 7,
    };
    assert!(matches!(
        api(limited),
        Err(Error::RateLimited {
            retry_after_seconds: 7
        })
    ));
    s.a.close();
    assert!(matches!(s.a.sync(&s.server), Err(Error::Closed)));
}

#[test]
fn a_full_account_still_takes_deletions_and_small_notes() {
    let s = setup();
    let big =
        s.a.app(|v| v.create_note(None, "big", &"x".repeat(50_000)))
            .id;
    s.settle();
    s.server.borrow_mut().limit = 60_000;
    let too_big =
        s.a.app(|v| v.create_note(None, "too big", &"y".repeat(40_000)))
            .id;
    s.a.note("small");
    let report = s.a.sync(&s.server).unwrap();
    assert!(report.is_storage_full);
    assert_eq!((report.waiting, report.storage.unwrap().limit), (1, 60_000));
    assert!(report.too_large.is_empty());
    s.b.sync(&s.server).unwrap();
    assert_eq!(s.b.everything().len(), 2);

    s.a.app(|v| v.delete(big));
    let report = s.a.sync(&s.server).unwrap();
    assert!(!report.is_storage_full);
    s.settle();
    assert_eq!(title(&s.b, too_big), "too big");
}

/// A big vault that signs up. The account's limit grows from day to day.
#[test]
fn a_big_vault_follows_as_the_limit_grows() {
    let s = setup();
    let notes: Vec<_> = (0..10)
        .map(|n| {
            s.time.pass(1000);
            let title = format!("{n}");
            s.a.app(|v| v.create_note(None, &title, &"x".repeat(100_000)));
            title
        })
        .collect();
    // An old note that was edited last.
    s.time.pass(1000);
    let first = s.a.everything().into_iter().find(|n| n.entry.title == "0");
    let first = first.unwrap().entry.id;
    let edited = "y".repeat(100_000);
    s.a.app(|v| v.update_note(first, "0", &edited));

    let on_server = |days: u64| {
        s.server.borrow_mut().limit = 250_000 + days * 150_000;
        let report = s.a.sync(&s.server).unwrap();
        assert_eq!(report.is_storage_full, report.waiting > 0);
        s.b.sync(&s.server).unwrap();
        let mut titles: Vec<_> =
            s.b.everything()
                .into_iter()
                .map(|n| n.entry.title)
                .collect();
        titles.sort();
        assert_eq!(report.waiting as usize, notes.len() - titles.len());
        titles
    };
    assert_eq!(on_server(0), ["0", "9"]);
    let pushes = s.server.borrow().pushes;
    // Trying again too early sends nothing.
    assert_eq!(on_server(0), ["0", "9"]);
    assert_eq!(s.server.borrow().pushes, pushes);
    assert_eq!(on_server(1), ["0", "8", "9"]);
    assert_eq!(on_server(2), ["0", "6", "7", "8", "9"]);
    assert_eq!(on_server(10), notes);
    s.settle();
}

#[test]
fn a_full_server_loses_nothing() {
    for is_new in [true, false] {
        let s = setup();
        s.server.borrow_mut().is_new = is_new;
        let note = s.shared_note("note");
        s.server.borrow_mut().is_full = true;
        s.a.note("new");
        s.a.edit(note, "a longer title");
        let report = s.a.sync(&s.server).unwrap();
        assert!(report.is_storage_full && report.storage.unwrap().server_is_full);
        assert_eq!(report.waiting, 2);
        assert_eq!(s.a.notes(), ["a longer title", "new"]);
        // Deleting works.
        s.a.app(|v| v.delete(note));
        assert_eq!(s.a.sync(&s.server).unwrap().waiting, 1);
        s.server.borrow_mut().is_full = false;
        s.settle();
        assert_eq!(s.b.notes(), ["new"]);
    }
}

#[test]
fn a_note_that_is_too_large_does_not_hold_up_the_others() {
    let s = setup();
    // A note may hold this, but each line break takes two bytes when it is stored.
    let breaks = "\n".repeat(1_000_000);
    let large = s.a.app(|v| v.create_note(None, "large", &breaks)).id;
    s.a.note("small");
    let report = s.a.sync(&s.server).unwrap();
    assert_eq!((report.too_large, report.waiting), (vec![large], 1));
    assert_eq!(backup(&s.a), (1, 0, 1));
    s.b.sync(&s.server).unwrap();
    assert_eq!(s.b.notes(), ["small"]);
    s.a.edit(large, "shorter");
    s.settle();
    assert_eq!(s.b.notes(), ["shorter", "small"]);
}

#[test]
fn many_changes_go_in_several_pushes() {
    let s = setup();
    for n in 0..230 {
        s.a.note(&n.to_string());
    }
    s.settle();
    assert_eq!(s.server.borrow().pushes, 3); // 100, 100, 30
    for n in 0..4 {
        let long = "z".repeat(1_000_000);
        s.a.app(|v| v.create_note(None, &format!("long {n}"), &long));
    }
    s.settle();
    assert_eq!(s.b.everything().len(), 234);
    assert_eq!(s.server.borrow().pushes, 5); // two big notes per push
}

// ---- Accounts and keys ----

#[test]
fn a_first_sync_puts_local_notes_and_the_accounts_together() {
    let mut s = setup();
    s.a.app(|v| v.create_folder(None, "Work"));
    s.a.note("on a");
    s.b.app(|v| v.create_folder(None, "Work"));
    let note = s.b.note("on b").id;
    s.settle();
    assert_eq!(s.a.notes(), ["on a", "on b"]);
    assert_eq!(
        s.a.everything().len(),
        4,
        "folders with the same name stay apart"
    );

    // A new Mac that got a copy of A's vault, with an edit on each since.
    let mut c = Mac::new(&s.time, 3);
    s.a.copy_to(&mut c);
    s.a.edit(note, "a");
    c.edit(note, "c");
    s.settle();
    c.sync(&s.server).unwrap();
    s.settle();
    assert_eq!(s.a.notes(), ["a", "c", "on a"]);
}

#[test]
fn another_account_gets_the_notes_and_the_first_recognizes_them() {
    let s = setup();
    let (first, second) = (&s.server, Online::new());
    let sync_as = |mac: &Mac, server: &Online, n| {
        let changes = RefCell::new(Changes::default());
        let report = sync(mac, server, &account(n), |c| drop(changes.replace(c))).unwrap();
        assert_eq!(report.waiting, 0);
        changes.into_inner()
    };
    let note = s.shared_note("1");
    let deleted = s.shared_note("deleted");
    s.a.edit(note, "2");
    s.a.app(|v| v.delete(deleted));
    sync_as(&s.a, &second, 2);
    assert_eq!(second.borrow().records.len(), 1);
    s.a.edit(note, "3");
    sync_as(&s.a, &second, 2);

    // The first account doesn't know of the deletion. It never heard of it.
    assert!(sync_as(&s.a, first, 1).conflicts.is_empty());
    s.settle();
    assert_eq!(s.a.notes(), ["3", "deleted"]);
}

#[test]
fn a_new_key_starts_from_nothing() {
    let s = setup();
    let note = s.shared_note("1");
    s.b.edit(note, "2");
    s.sync_and_lose_answer(&s.b);
    s.b.edit(note, "3");
    // B moves to another account with another key.
    s.b.app(|v| v.change_key(VaultKey::from_bytes([8; 32])));
    let result = s.b.with(|v| v.unanswered_push(&account(1))).unwrap();
    assert!(matches!(result, Err(VaultError::NotSyncing)));
    let other = Online::new();
    let report = sync(&s.b, &other, &account(2), |_| {}).unwrap();
    assert_eq!((report.waiting, other.borrow().records.len()), (0, 1));
    let record = other.borrow().records[&record_id(note)].1.clone();
    let key = RecordKey::from_bytes([8; 32]);
    open_record(
        &key,
        note.as_bytes(),
        record.version,
        record.ciphertext.as_bytes(),
    )
    .unwrap();

    // With the wrong key, nothing is sent that no other Mac could read.
    let pushes = s.server.borrow().pushes;
    let result = s.b.sync(&s.server);
    assert!(matches!(result, Err(Error::Vault(VaultError::WrongKey))));
    assert_eq!(s.server.borrow().pushes, pushes);
    assert_eq!(s.b.notes(), ["3"]);

    // Back to the first key and account.
    s.b.app(|v| v.change_key(VaultKey::from_bytes(KEY)));
    s.settle();
    assert_eq!(s.a.notes(), ["3"]);
}

#[test]
fn a_key_change_during_a_sync_stops_it() {
    let s = setup();
    s.a.note("note");
    let link = Link {
        server: &s.server,
        pull: |server: &Online, cursor| server.pull(cursor),
        push: |server: &Online, request: &PushRequest| {
            s.a.app(|v| v.change_key(VaultKey::from_bytes([8; 32])));
            server.push(request)
        },
    };
    let result = s.a.sync(&link);
    assert!(matches!(result, Err(Error::Vault(VaultError::NotSyncing))));
}

#[test]
fn one_vault_is_never_needed_twice_at_once() {
    // `on_change` may read the vault.
    let s = setup();
    s.a.note("note");
    s.a.sync(&s.server).unwrap();
    let count = Cell::new(0);
    sync(&s.b, &s.server, &account(1), |changes| {
        for id in changes.changed {
            s.b.app(|v: &mut Vault| v.get_entry(id));
            count.set(count.get() + 1);
        }
    })
    .unwrap();
    assert_eq!(count.get(), 1);
}
