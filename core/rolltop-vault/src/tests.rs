use super::*;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use tempfile::TempDir;

const KEY: [u8; 32] = [42; 32];

fn key() -> RecordKey {
    RecordKey::from_bytes(KEY)
}

fn new_vault() -> (TempDir, std::path::PathBuf, Vault) {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("vault.sqlite");
    let vault = Vault::open(&path, key()).unwrap();
    (dir, path, vault)
}

fn titles(entries: &[Entry]) -> Vec<&str> {
    entries.iter().map(|e| e.title.as_str()).collect()
}

#[test]
fn round_trip_survives_reopen() {
    let (_dir, path, mut vault) = new_vault();
    let folder = vault.create_folder(None, "Work").unwrap();
    let note = vault
        .create_note(Some(folder.id), "Plan", "# Plan\n\n- **ship** it 🚀")
        .unwrap();
    assert_eq!(note.version, 1);
    let note = vault
        .update_note(note.id, "Plan v2", "# Plan\n\nrevised")
        .unwrap();
    assert_eq!(note.version, 2);
    drop(vault);

    let mut vault = Vault::open(&path, key()).unwrap();
    assert_eq!(vault.get_note(note.id).unwrap(), note);
    assert_eq!(vault.get_entry(folder.id).unwrap(), folder);
    assert_eq!(titles(&vault.list_children(None).unwrap()), ["Work"]);
    assert_eq!(
        titles(&vault.list_children(Some(folder.id)).unwrap()),
        ["Plan v2"]
    );
    assert!(vault.unreadable_records().is_empty());
}

#[test]
fn plaintext_is_not_stored() {
    let (_dir, path, mut vault) = new_vault();
    let folder = vault.create_folder(None, "zebrafolder").unwrap();
    vault
        .create_note(Some(folder.id), "giraffetitle", "okapibody")
        .unwrap();
    drop(vault);
    // Check the database and WAL files for any plaintext.
    for entry in std::fs::read_dir(path.parent().unwrap()).unwrap() {
        let bytes = std::fs::read(entry.unwrap().path()).unwrap();
        for needle in ["zebrafolder", "giraffetitle", "okapibody"] {
            assert!(
                !bytes.windows(needle.len()).any(|w| w == needle.as_bytes()),
                "{needle}"
            );
        }
        let folder_id = folder.id.to_string();
        assert!(
            !bytes
                .windows(folder_id.len())
                .any(|w| w == folder_id.as_bytes())
        );
    }
}

#[test]
fn wrong_key_fails_cleanly() {
    let (_dir, path, mut vault) = new_vault();
    vault.create_note(None, "secret", "body").unwrap();
    drop(vault);
    let err = Vault::open(&path, RecordKey::from_bytes([1; 32])).unwrap_err();
    assert!(matches!(err, VaultError::WrongKey), "{err:?}");
    // The right key still works afterwards.
    assert_eq!(
        Vault::open(&path, key())
            .unwrap()
            .list_children(None)
            .unwrap()
            .len(),
        1
    );
}

#[test]
fn wrong_key_fails_on_empty_vault() {
    let (_dir, path, vault) = new_vault();
    drop(vault);
    let err = Vault::open(&path, RecordKey::from_bytes([1; 32])).unwrap_err();
    assert!(matches!(err, VaultError::WrongKey));
}

fn tamper(path: &Path, id: Uuid, f: impl FnOnce(&mut Vec<u8>)) {
    let conn = Connection::open(path).unwrap();
    let mut ct: Vec<u8> = conn
        .query_row(
            "SELECT ciphertext FROM records WHERE id = ?1",
            [id.as_bytes()],
            |r| r.get(0),
        )
        .unwrap();
    f(&mut ct);
    conn.execute(
        "UPDATE records SET ciphertext = ?2 WHERE id = ?1",
        params![id.as_bytes(), ct],
    )
    .unwrap();
}

#[test]
fn tampered_ciphertext_is_rejected_on_read() {
    let (_dir, path, mut vault) = new_vault();
    let note = vault.create_note(None, "title", "body").unwrap();
    tamper(&path, note.id, |ct| {
        let last = ct.len() - 1;
        ct[last] ^= 1;
    });
    assert!(matches!(vault.get_note(note.id), Err(VaultError::Tampered(id)) if id == note.id));
    assert_eq!(vault.unreadable_records(), [note.id]);
    assert!(vault.list_children(None).unwrap().is_empty());
}

#[test]
fn tampered_record_is_left_out_on_open() {
    let (_dir, path, mut vault) = new_vault();
    let bad = vault.create_note(None, "bad", "body").unwrap();
    let good = vault.create_note(None, "good", "body").unwrap();
    drop(vault);
    tamper(&path, bad.id, |ct| ct[30] ^= 0x80);

    let mut vault = Vault::open(&path, key()).unwrap();
    assert_eq!(vault.unreadable_records(), [bad.id]);
    assert_eq!(titles(&vault.list_children(None).unwrap()), ["good"]);
    assert!(matches!(
        vault.get_note(bad.id),
        Err(VaultError::Tampered(_))
    ));
    assert!(vault.search("bad").is_empty());
    assert_eq!(vault.get_note(good.id).unwrap().title, "good");

    vault.delete(bad.id).unwrap();
    assert!(vault.unreadable_records().is_empty());
}

#[test]
fn swapped_or_relabelled_rows_are_rejected() {
    let (_dir, path, mut vault) = new_vault();
    let a = vault.create_note(None, "a", "one").unwrap();
    let b = vault.create_note(None, "b", "two").unwrap();
    let folder = vault.create_folder(None, "f").unwrap();
    drop(vault);
    let conn = Connection::open(&path).unwrap();
    // Copy a's ciphertext over b's: it is bound to a's id.
    conn.execute(
        "UPDATE records SET ciphertext = (SELECT ciphertext FROM records WHERE id = ?1) WHERE id = ?2",
        params![a.id.as_bytes(), b.id.as_bytes()],
    )
    .unwrap();
    // Bump a's version column: the ciphertext is bound to version 1.
    conn.execute(
        "UPDATE records SET version = 2 WHERE id = ?1",
        params![a.id.as_bytes()],
    )
    .unwrap();
    // Relabel the folder as a note.
    conn.execute(
        "UPDATE records SET kind = 'note' WHERE id = ?1",
        params![folder.id.as_bytes()],
    )
    .unwrap();
    drop(conn);

    let vault = Vault::open(&path, key()).unwrap();
    let mut expected = vec![a.id, b.id, folder.id];
    expected.sort();
    assert_eq!(vault.unreadable_records(), expected);
}

#[test]
fn move_refuses_cycles() {
    let (_dir, _path, mut vault) = new_vault();
    let a = vault.create_folder(None, "a").unwrap();
    let b = vault.create_folder(Some(a.id), "b").unwrap();
    let c = vault.create_folder(Some(b.id), "c").unwrap();

    for target in [a.id, b.id, c.id] {
        let err = vault.move_entry(a.id, Some(target)).unwrap_err();
        assert!(
            matches!(err, VaultError::Cycle { id, parent_id } if id == a.id && parent_id == target)
        );
    }
    assert_eq!(vault.get_entry(a.id).unwrap().version, 1);

    // Moving down a branch that doesn't contain the folder is fine.
    let d = vault.create_folder(None, "d").unwrap();
    let moved = vault.move_entry(d.id, Some(c.id)).unwrap();
    assert_eq!(moved.parent_id, Some(c.id));
    assert_eq!(moved.version, 2);
    // And back out to the top level.
    vault.move_entry(c.id, None).unwrap();
    assert_eq!(titles(&vault.list_children(None).unwrap()), ["a", "c"]);
    assert_eq!(titles(&vault.list_children(Some(c.id)).unwrap()), ["d"]);
}

#[test]
fn deep_nesting_and_moves_persist() {
    let (_dir, path, mut vault) = new_vault();
    let mut parent = None;
    let mut ids = vec![];
    for i in 0..200 {
        let f = vault.create_folder(parent, &format!("level {i}")).unwrap();
        ids.push(f.id);
        parent = Some(f.id);
    }
    let note = vault.create_note(parent, "deep", "text").unwrap();
    let elsewhere = vault.create_folder(None, "elsewhere").unwrap();
    vault.move_entry(note.id, Some(elsewhere.id)).unwrap();
    drop(vault);

    let mut vault = Vault::open(&path, key()).unwrap();
    assert_eq!(vault.get_entry(ids[199]).unwrap().parent_id, Some(ids[198]));
    let note = vault.get_note(note.id).unwrap();
    assert_eq!(
        (note.parent_id, note.body.as_str(), note.version),
        (Some(elsewhere.id), "text", 2)
    );
    assert!(matches!(
        vault.move_entry(ids[0], Some(ids[199])),
        Err(VaultError::Cycle { .. })
    ));
}

#[test]
fn parents_must_be_folders() {
    let (_dir, _path, mut vault) = new_vault();
    let note = vault.create_note(None, "n", "").unwrap();
    let other = vault.create_note(None, "m", "").unwrap();
    assert!(matches!(
        vault.create_note(Some(note.id), "x", ""),
        Err(VaultError::NotAFolder(_))
    ));
    assert!(matches!(
        vault.move_entry(other.id, Some(note.id)),
        Err(VaultError::NotAFolder(_))
    ));
    assert!(matches!(
        vault.list_children(Some(note.id)),
        Err(VaultError::NotAFolder(_))
    ));
    let missing = Uuid::new_v4();
    assert!(matches!(
        vault.create_folder(Some(missing), "x"),
        Err(VaultError::NotFound(_))
    ));
    assert!(matches!(
        vault.get_note(missing),
        Err(VaultError::NotFound(_))
    ));
    let folder = vault.create_folder(None, "f").unwrap();
    assert!(matches!(
        vault.get_note(folder.id),
        Err(VaultError::NotANote(_))
    ));
    assert!(matches!(
        vault.rename_folder(note.id, "x"),
        Err(VaultError::NotAFolder(_))
    ));
    assert!(matches!(
        vault.update_note(folder.id, "x", ""),
        Err(VaultError::NotANote(_))
    ));
}

#[test]
fn rename_and_list_order() {
    let (_dir, _path, mut vault) = new_vault();
    vault.create_note(None, "banana", "").unwrap();
    vault.create_note(None, "Apple", "").unwrap();
    let f = vault.create_folder(None, "zoo").unwrap();
    vault.create_folder(None, "Alpha").unwrap();
    assert_eq!(
        titles(&vault.list_children(None).unwrap()),
        ["Alpha", "zoo", "Apple", "banana"]
    );
    let renamed = vault.rename_folder(f.id, "Aardvark").unwrap();
    assert_eq!(renamed.version, 2);
    assert_eq!(
        titles(&vault.list_children(None).unwrap()),
        ["Aardvark", "Alpha", "Apple", "banana"]
    );
}

#[test]
fn delete_folder_removes_subtree() {
    let (_dir, path, mut vault) = new_vault();
    let a = vault.create_folder(None, "a").unwrap();
    let b = vault.create_folder(Some(a.id), "b").unwrap();
    let n = vault.create_note(Some(b.id), "inner", "needle").unwrap();
    let keep = vault.create_note(None, "keep", "").unwrap();
    vault.delete(a.id).unwrap();
    for id in [a.id, b.id, n.id] {
        assert!(matches!(vault.get_entry(id), Err(VaultError::NotFound(_))));
    }
    assert!(vault.search("needle").is_empty());
    vault.delete(keep.id).unwrap();
    assert!(matches!(
        vault.delete(keep.id),
        Err(VaultError::NotFound(_))
    ));
    drop(vault);
    let conn = Connection::open(&path).unwrap();
    let count: i64 = conn
        .query_row("SELECT count(*) FROM records", [], |r| r.get(0))
        .unwrap();
    assert_eq!(count, 0);
}

#[test]
fn search_titles_and_bodies() {
    let (_dir, path, mut vault) = new_vault();
    let recipes = vault.create_folder(None, "Recipes").unwrap();
    let bread = vault
        .create_note(Some(recipes.id), "Sourdough bread", "Flour, water, *salt*.")
        .unwrap();
    let shopping = vault
        .create_note(None, "Shopping", "- bread\n- Milk")
        .unwrap();

    assert_eq!(
        titles(&vault.search("bread")),
        ["Sourdough bread", "Shopping"]
    );
    assert_eq!(titles(&vault.search("MILK")), ["Shopping"]);
    assert_eq!(titles(&vault.search("rec")), ["Recipes"]);
    assert_eq!(titles(&vault.search("sour sal")), ["Sourdough bread"]);
    assert!(vault.search("bread salt milk").is_empty());
    assert!(vault.search("").is_empty());

    vault
        .update_note(shopping.id, "Shopping", "- eggs")
        .unwrap();
    assert_eq!(titles(&vault.search("bread")), ["Sourdough bread"]);
    drop(vault);

    // The index is rebuilt when the vault opens.
    let vault = Vault::open(&path, key()).unwrap();
    assert_eq!(vault.search("salt")[0].id, bread.id);
    assert_eq!(titles(&vault.search("eggs")), ["Shopping"]);
}

#[test]
fn size_limit() {
    let (_dir, _path, mut vault) = new_vault();
    let max = "a".repeat(MAX_NOTE_BYTES - 5);
    let note = vault.create_note(None, "title", &max).unwrap();
    assert_eq!(
        vault.get_note(note.id).unwrap().body.len(),
        MAX_NOTE_BYTES - 5
    );

    let over = format!("{max}b");
    let err = vault.create_note(None, "title", &over).unwrap_err();
    assert!(
        matches!(err, VaultError::TooLarge { size, limit } if size == MAX_NOTE_BYTES + 1 && limit == MAX_NOTE_BYTES)
    );
    assert!(matches!(
        vault.update_note(note.id, "title!", &max),
        Err(VaultError::TooLarge { .. })
    ));
    // Multi-byte characters count as their UTF-8 length.
    let emoji = "😀".repeat(MAX_NOTE_BYTES / 4 + 1);
    assert!(matches!(
        vault.create_note(None, "", &emoji),
        Err(VaultError::TooLarge { .. })
    ));
    let long_title = "t".repeat(MAX_NOTE_BYTES + 1);
    assert!(matches!(
        vault.create_folder(None, &long_title),
        Err(VaultError::TooLarge { .. })
    ));
    // A refused write changes nothing.
    assert_eq!(vault.get_note(note.id).unwrap().version, 1);
    assert_eq!(vault.list_children(None).unwrap().len(), 1);
}

#[test]
fn orphans_and_stored_cycles_show_at_top_level() {
    let (_dir, path, mut vault) = new_vault();
    let a = vault.create_folder(None, "a").unwrap();
    let b = vault.create_folder(Some(a.id), "b").unwrap();
    let n = vault.create_note(Some(b.id), "n", "body").unwrap();
    drop(vault);
    // Rewrite a's payload so a and b form a loop, as a bad sync merge might.
    {
        let conn = Connection::open(&path).unwrap();
        let payload = serde_json::to_vec(&Payload {
            kind: Kind::Folder,
            parent_id: Some(b.id),
            title: "a".into(),
            body: String::new(),
            created_at: None,
            edited_at: None,
        })
        .unwrap();
        let sealed = seal_record(&key(), a.id.as_bytes(), 1, &payload);
        conn.execute(
            "UPDATE records SET ciphertext = ?2 WHERE id = ?1",
            params![a.id.as_bytes(), sealed],
        )
        .unwrap();
    }
    let mut vault = Vault::open(&path, key()).unwrap();
    let top = vault.list_children(None).unwrap();
    assert_eq!(top.len(), 1, "{top:?}");
    // Every record is still reachable from the top level.
    let mut seen = 0;
    let mut stack = vec![top[0].id];
    while let Some(id) = stack.pop() {
        seen += 1;
        if vault.get_entry(id).unwrap().kind == Kind::Folder {
            stack.extend(vault.list_children(Some(id)).unwrap().iter().map(|e| e.id));
        }
    }
    assert_eq!(seen, 3);

    // When a folder turns out to be unreadable, its children move to the top level.
    vault.mark_unreadable(b.id);
    assert_eq!(vault.get_entry(n.id).unwrap().parent_id, None);
}

/// A clock that stands still until a test sets it.
#[derive(Clone)]
struct FixedClock(Arc<AtomicU64>);

impl FixedClock {
    /// Gives `vault` a clock that shows `at(0)`.
    fn install(vault: &mut Vault) -> Self {
        let clock = Self(Arc::new(AtomicU64::new(0)));
        let handle = clock.clone();
        vault.clock = Box::new(move || at(handle.0.load(Ordering::Relaxed)));
        clock
    }

    fn set(&self, seconds: u64) {
        self.0.store(seconds, Ordering::Relaxed);
    }
}

/// `seconds` after a moment in 2026, with milliseconds.
fn at(seconds: u64) -> SystemTime {
    UNIX_EPOCH + Duration::from_millis(1_790_000_000_123) + Duration::from_secs(seconds)
}

#[test]
fn dates_are_set_on_create_and_edit_and_kept_after_reopening() {
    let (_dir, path, mut vault) = new_vault();
    let clock = FixedClock::install(&mut vault);
    let folder = vault.create_folder(None, "f").unwrap();
    assert_eq!((folder.created_at, folder.edited_at), (None, None));

    let note = vault.create_note(None, "title", "body").unwrap();
    assert_eq!(
        (note.created_at, note.edited_at),
        (Some(at(0)), Some(at(0)))
    );
    clock.set(10);
    let note = vault.update_note(note.id, "title", "new body").unwrap();
    assert_eq!(
        (note.created_at, note.edited_at),
        (Some(at(0)), Some(at(10)))
    );
    clock.set(20);
    let note = vault.update_note(note.id, "new title", "new body").unwrap();
    assert_eq!(
        (note.created_at, note.edited_at),
        (Some(at(0)), Some(at(20)))
    );
    let entry = vault.get_entry(note.id).unwrap();
    assert_eq!(
        (entry.created_at, entry.edited_at),
        (Some(at(0)), Some(at(20)))
    );
    assert_eq!(vault.get_note(note.id).unwrap(), note);
    drop(vault);

    let mut vault = Vault::open(&path, key()).unwrap();
    assert_eq!(vault.get_note(note.id).unwrap(), note);
    assert_eq!(vault.get_entry(note.id).unwrap(), entry);
}

#[test]
fn moving_or_saving_unchanged_keeps_the_dates() {
    let (_dir, path, mut vault) = new_vault();
    let clock = FixedClock::install(&mut vault);
    let folder = vault.create_folder(None, "f").unwrap();
    let note = vault.create_note(None, "title", "body").unwrap();
    clock.set(10);
    vault.update_note(note.id, "title", "edited").unwrap();

    clock.set(20);
    let expected = (Some(at(0)), Some(at(10)));
    let moved = vault.move_entry(note.id, Some(folder.id)).unwrap();
    assert_eq!((moved.created_at, moved.edited_at), expected);
    let saved = vault.update_note(note.id, "title", "edited").unwrap();
    assert_eq!((saved.created_at, saved.edited_at), expected);
    vault.rename_folder(folder.id, "g").unwrap();
    drop(vault);

    let vault = Vault::open(&path, key()).unwrap();
    let entry = vault.get_entry(note.id).unwrap();
    assert_eq!((entry.created_at, entry.edited_at), expected);
    assert_eq!(entry.parent_id, Some(folder.id));
}

#[test]
fn saving_replaces_a_damaged_copy() {
    let (_dir, path, mut vault) = new_vault();
    let clock = FixedClock::install(&mut vault);
    let note = vault.create_note(None, "title", "body").unwrap();
    tamper(&path, note.id, |ct| ct[30] ^= 1);
    clock.set(10);
    let saved = vault.update_note(note.id, "title", "body").unwrap();
    assert_eq!(
        (saved.created_at, saved.edited_at),
        (Some(at(0)), Some(at(10)))
    );
    assert_eq!(vault.get_note(note.id).unwrap(), saved);
}

/// Every row of the records table, as stored.
fn stored_rows(path: &Path) -> Vec<(Vec<u8>, String, i64, Vec<u8>)> {
    let conn = Connection::open(path).unwrap();
    let mut stmt = conn
        .prepare("SELECT id, kind, version, ciphertext FROM records ORDER BY id")
        .unwrap();
    stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))
        .unwrap()
        .collect::<rusqlite::Result<_>>()
        .unwrap()
}

/// `testdata/vault-before-dates.sqlite` was written with `KEY` by the code of commit
/// ecc587e, the last one that stored no dates. It holds the folder "Work" with the
/// notes "Plan" (edited once) and "Ideas" (moved there), and an empty note at the
/// top level.
#[test]
fn vault_from_before_dates_opens_with_every_note() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("vault.sqlite");
    std::fs::write(
        &path,
        include_bytes!("../testdata/vault-before-dates.sqlite"),
    )
    .unwrap();
    let before = stored_rows(&path);
    assert_eq!(before.len(), 4);

    let mut vault = Vault::open(&path, key()).unwrap();
    let clock = FixedClock::install(&mut vault);
    assert!(vault.unreadable_records().is_empty());
    let top = vault.list_children(None).unwrap();
    assert_eq!(titles(&top), ["Work", ""]);
    let inside = vault.list_children(Some(top[0].id)).unwrap();
    assert_eq!(titles(&inside), ["Ideas", "Plan"]);
    let (ideas, plan) = (inside[0].id, inside[1].id);
    for (id, body, version) in [
        (ideas, "# Ideas\n\nwrite more", 2),
        (plan, "# Plan\n\n- **ship** it 🚀", 2),
        (top[1].id, "", 1),
    ] {
        let note = vault.get_note(id).unwrap();
        assert_eq!((note.body.as_str(), note.version), (body, version));
        assert_eq!((note.created_at, note.edited_at), (None, None));
    }
    assert_eq!(titles(&vault.search("ship")), ["Plan"]);
    // Undated notes are listed by title.
    assert_eq!(titles(&vault.recent_notes(20)), ["", "Ideas", "Plan"]);
    // Reading rewrites nothing.
    assert_eq!(stored_rows(&path), before);

    // Neither a move nor an identical save makes up a date.
    let moved = vault.move_entry(plan, None).unwrap();
    assert_eq!((moved.created_at, moved.edited_at), (None, None));
    let same = vault
        .update_note(ideas, "Ideas", "# Ideas\n\nwrite more")
        .unwrap();
    assert_eq!((same.created_at, same.edited_at), (None, None));

    // A real edit sets the edited date only.
    clock.set(5);
    let edited = vault.update_note(plan, "Plan", "done").unwrap();
    assert_eq!((edited.created_at, edited.edited_at), (None, Some(at(5))));
    assert_eq!(titles(&vault.recent_notes(20)), ["Plan", "", "Ideas"]);
    drop(vault);
    let mut vault = Vault::open(&path, key()).unwrap();
    assert_eq!(vault.get_note(plan).unwrap(), edited);
    assert_eq!(vault.get_entry(ideas).unwrap().edited_at, None);
}

#[test]
fn recent_notes_are_newest_first_up_to_the_limit() {
    let (_dir, _path, mut vault) = new_vault();
    let clock = FixedClock::install(&mut vault);
    let folder = vault.create_folder(None, "folder").unwrap();
    let a = vault.create_note(None, "a", "").unwrap();
    clock.set(1);
    vault.create_note(Some(folder.id), "b", "").unwrap();
    clock.set(2);
    // Same moment: by title.
    vault.create_note(None, "D", "").unwrap();
    vault.create_note(Some(folder.id), "c", "").unwrap();
    assert_eq!(titles(&vault.recent_notes(20)), ["c", "D", "b", "a"]);

    clock.set(3);
    vault.update_note(a.id, "a", "edited").unwrap();
    assert_eq!(titles(&vault.recent_notes(20)), ["a", "c", "D", "b"]);
    assert_eq!(titles(&vault.recent_notes(2)), ["a", "c"]);
    assert!(vault.recent_notes(0).is_empty());

    vault.delete(a.id).unwrap();
    assert_eq!(titles(&vault.recent_notes(2)), ["c", "D"]);
}
