//! How letters that haven't been sent sync between a user's Macs.
mod common;

use common::*;
use rolltop_vault::drafts::{Answer, DraftEntry};
use rolltop_vault::sync::Backup;
use rolltop_vault::uuid::Uuid;

struct Setup {
    server: Online,
    time: Time,
    a: Mac,
    b: Mac,
}

impl Setup {
    /// Two Macs with the same draft.
    fn new(title: &str) -> (Self, Uuid) {
        let time = Time::new();
        let setup = Self {
            server: Online::new(),
            a: Mac::new(&time, 1),
            b: Mac::new(&time, 2),
            time,
        };
        let id = save(&setup.a, None, "", title);
        setup.settle();
        (setup, id)
    }

    /// Syncs until nobody has anything new, and checks that both Macs show the same.
    fn settle(&self) {
        for _ in 0..2 {
            for mac in [&self.a, &self.b] {
                mac.sync(&self.server).unwrap();
            }
        }
        let stored = self.server.borrow().stored;
        for mac in [&self.a, &self.b] {
            assert_eq!(mac.sync(&self.server).unwrap().waiting, 0);
        }
        assert_eq!(self.server.borrow().stored, stored);
        assert_eq!(drafts(&self.a), drafts(&self.b));
        assert_eq!(self.a.everything(), self.b.everything());
    }
}

fn answer() -> Answer {
    Answer {
        letter: Uuid::from_u128(7),
        account: account(9),
        name: "Ada Lovelace".into(),
    }
}

/// Types into the draft `id`, whose title was `loaded`.
fn save(mac: &Mac, id: Option<Uuid>, loaded: &str, title: &str) -> Uuid {
    let answers = answer();
    let saved = mac.app(|v| v.save_draft(id, &body(loaded), title, &body(title), Some(&answers)));
    assert_eq!(saved.draft.body, body(title));
    saved.draft.entry.id
}

fn drafts(mac: &Mac) -> Vec<DraftEntry> {
    mac.app(|v| Ok(v.drafts()))
}

fn titles(mac: &Mac) -> Vec<String> {
    let mut titles: Vec<_> = drafts(mac).into_iter().map(|draft| draft.title).collect();
    titles.sort();
    titles
}

#[test]
fn a_draft_and_its_answer_reach_the_other_mac() {
    let (s, id) = Setup::new("hello");
    let draft = s.b.app(|v| v.draft(id));
    assert_eq!(draft.body, body("hello"));
    assert_eq!(draft.entry.answers, Some(answer()));
    save(&s.b, Some(id), "hello", "hi");
    let counts = |letters, waiting| Backup {
        letters,
        waiting,
        ..Backup::default()
    };
    assert_eq!((s.a.backup(), s.b.backup()), (counts(1, 0), counts(0, 1)));
    s.b.sync(&s.server).unwrap();
    let (_, changes) = s.a.sync_changes(&s.server);
    assert_eq!(changes.drafts, [id]);
    assert!(changes.changed.is_empty() && changes.letters.is_empty());
    s.settle();
    assert_eq!(titles(&s.a), ["hi"]);
    assert_eq!(drafts(&s.a)[0].answers, Some(answer()));
}

#[test]
fn two_edits_are_both_kept_as_drafts() {
    let (s, id) = Setup::new("hello");
    save(&s.a, Some(id), "hello", "from a");
    s.time.pass(1000);
    save(&s.b, Some(id), "hello", "from b");
    s.settle();
    assert_eq!(titles(&s.a), ["from a", "from b"]);
    let copy = drafts(&s.a).into_iter().find(|draft| draft.id != id);
    let copy = copy.unwrap();
    assert_eq!(
        (copy.title.as_str(), copy.conflict_of),
        ("from a", Some(id))
    );
    // A copy of a reply is one too.
    assert_eq!(copy.answers, Some(answer()));
    assert!(s.a.everything().is_empty());
}

#[test]
fn typing_while_a_sync_brings_another_text_loses_nothing() {
    let (s, id) = Setup::new("hello");
    save(&s.a, Some(id), "hello", "from a");
    s.a.sync(&s.server).unwrap();
    s.b.sync(&s.server).unwrap();
    // B's editor still has the text from before.
    assert_eq!(save(&s.b, Some(id), "hello", "from b"), id);
    s.settle();
    assert_eq!(titles(&s.a), ["from a", "from b"]);
}

#[test]
fn a_draft_that_was_sent_and_changed_elsewhere_comes_back() {
    let (s, id) = Setup::new("hello");
    // A sent it. B goes on typing without knowing.
    assert!(s.a.app(|v| v.delete_draft(id, Some(&body("hello")))));
    save(&s.b, Some(id), "hello", "more");
    s.settle();
    assert_eq!(titles(&s.a), ["more"]);

    // The same if B has heard of it already.
    assert!(s.a.app(|v| v.delete_draft(id, None)));
    s.a.sync(&s.server).unwrap();
    let (_, changes) = s.b.sync_changes(&s.server);
    assert_eq!(changes.drafts, [id]);
    assert_eq!(save(&s.b, Some(id), "more", "still more"), id);
    s.settle();
    assert_eq!(titles(&s.a), ["still more"]);
    assert_eq!(drafts(&s.a)[0].answers, Some(answer()));
}

#[test]
fn deleting_deletes_on_both() {
    let (s, id) = Setup::new("hello");
    assert!(s.a.app(|v| v.delete_draft(id, None)));
    s.settle();
    assert!(drafts(&s.b).is_empty() && s.b.everything().is_empty());
}

/// Moves the draft `id` with the title `loaded` into `folder`.
fn move_to(mac: &Mac, id: Uuid, folder: Option<Uuid>, loaded: &str, title: &str) {
    let moved = mac.app(|v| v.move_draft(id, folder, &body(loaded), title, &body(title)));
    assert!(moved.is_some());
}

#[test]
fn a_draft_becomes_a_note_on_both() {
    let (s, id) = Setup::new("hello");
    let folder = s.a.app(|v| v.create_folder(None, "folder")).id;
    move_to(&s.a, id, Some(folder), "hello", "hello");
    s.a.sync(&s.server).unwrap();
    let (_, changes) = s.b.sync_changes(&s.server);
    assert_eq!(changes.drafts, [id]);
    assert!(changes.changed.contains(&id));
    s.settle();
    assert!(drafts(&s.b).is_empty());
    assert_eq!(s.b.notes(), ["hello"]);
    assert_eq!(s.b.app(|v| v.get_entry(id)).parent_id, Some(folder));
}

#[test]
fn moving_and_typing_at_once_loses_nothing() {
    for mover_first in [true, false] {
        for title in ["hello", "with a title"] {
            let (s, id) = Setup::new("hello");
            let folder = s.a.app(|v| v.create_folder(None, "folder")).id;
            move_to(&s.a, id, Some(folder), "hello", title);
            s.time.pass(1000);
            save(&s.b, Some(id), "hello", "typed");
            let (first, second) = if mover_first {
                (&s.a, &s.b)
            } else {
                (&s.b, &s.a)
            };
            first.sync(&s.server).unwrap();
            second.sync(&s.server).unwrap();
            s.settle();
            assert_eq!(s.a.app(|v| v.get_entry(id)).parent_id, Some(folder));
            if title == "hello" {
                assert_eq!(s.a.notes(), ["typed"]);
                assert!(drafts(&s.a).is_empty());
            } else {
                assert_eq!(s.a.notes(), [title]);
                assert_eq!(titles(&s.a), ["typed"]);
            }
        }
    }
}

#[test]
fn a_deleted_note_can_come_back_as_a_draft() {
    for is_open in [false, true] {
        let (s, id) = Setup::new("hello");
        let c = Mac::new(&s.time, 3);
        move_to(&s.a, id, None, "hello", "hello");
        s.a.sync(&s.server).unwrap();
        c.sync(&s.server).unwrap();
        s.a.app(|v| v.delete(id));
        s.a.sync(&s.server).unwrap();
        // B still has the draft.
        save(&s.b, Some(id), "hello", "typed");
        s.b.sync(&s.server).unwrap();
        let (_, changes) = c.sync_changes(&s.server);
        assert_eq!((changes.deleted, changes.drafts), (vec![id], vec![id]));
        assert_eq!(titles(&c), ["typed"]);
        assert!(c.everything().is_empty());
        if is_open {
            // The user of C goes on typing in the note.
            let saved = c.app(|v| v.save_note(id, &body("hello"), "mine", &body("mine")));
            assert_eq!(saved.note.id, id);
            assert_eq!(drafts(&c)[0].id, saved.conflict_copy.unwrap());
            c.sync(&s.server).unwrap();
            s.settle();
            assert_eq!(s.a.notes(), ["mine"]);
        } else {
            s.settle();
            assert!(s.a.everything().is_empty());
        }
        assert_eq!(titles(&s.a), ["typed"]);
    }
}

#[test]
fn a_draft_that_was_moved_survives_its_deletion_elsewhere() {
    for mover_first in [true, false] {
        let (s, id) = Setup::new("hello");
        assert!(s.a.app(|v| v.delete_draft(id, None)));
        move_to(&s.b, id, None, "hello", "hello");
        let (first, second) = if mover_first {
            (&s.b, &s.a)
        } else {
            (&s.a, &s.b)
        };
        first.sync(&s.server).unwrap();
        second.sync(&s.server).unwrap();
        s.settle();
        assert_eq!(s.a.notes(), ["hello"]);
        assert!(drafts(&s.a).is_empty());
    }
}
