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
        let payload = serde_json::to_vec(&Payload::new(Kind::Folder, Some(b.id), "a")).unwrap();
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

const NEW_KEY: [u8; 32] = [43; 32];

fn new_key() -> RecordKey {
    RecordKey::from_bytes(NEW_KEY)
}

fn assert_wrong_key(path: &Path, key: RecordKey) {
    let err = Vault::open(path, key).unwrap_err();
    assert!(matches!(err, VaultError::WrongKey), "{err:?}");
}

/// Everything a vault shows: each entry, with the body of the notes.
fn contents(vault: &mut Vault) -> Vec<(Entry, Option<Note>)> {
    let mut ids: Vec<Uuid> = vault.nodes.keys().copied().collect();
    ids.sort();
    ids.into_iter()
        .map(|id| {
            let entry = vault.get_entry(id).unwrap();
            let note = (entry.kind == Kind::Note).then(|| vault.get_note(id).unwrap());
            (entry, note)
        })
        .collect()
}

/// Folders, moved and edited notes with dates, and enough text (over 4 MiB) that a
/// transaction rewriting it outgrows SQLite's page cache.
fn fill(vault: &mut Vault) {
    let clock = FixedClock::install(vault);
    let work = vault.create_folder(None, "Work").unwrap();
    let inner = vault.create_folder(Some(work.id), "Inner").unwrap();
    let plan = vault.create_note(None, "Plan", "# Plan").unwrap();
    clock.set(10);
    vault.update_note(plan.id, "Plan", "- **ship** it").unwrap();
    vault.move_entry(plan.id, Some(inner.id)).unwrap();
    for i in 0..5 {
        clock.set(20 + i);
        let body = "long ".repeat(180_000);
        vault.create_note(None, &format!("n{i}"), &body).unwrap();
    }
}

/// Copies the vault's files, as they are on disk now, to a new folder. That is what
/// the next launch finds if the app is killed at this moment.
fn crash_copy(path: &Path) -> (TempDir, std::path::PathBuf) {
    let dir = TempDir::new().unwrap();
    for file in std::fs::read_dir(path.parent().unwrap()).unwrap() {
        let file = file.unwrap();
        std::fs::copy(file.path(), dir.path().join(file.file_name())).unwrap();
    }
    let copy = dir.path().join(path.file_name().unwrap());
    (dir, copy)
}

#[test]
fn changing_the_key_keeps_everything_else() {
    let (_dir, path, mut vault) = new_vault();
    fill(&mut vault);
    let before = contents(&mut vault);
    let rows = stored_rows(&path);

    vault.change_key(new_key()).unwrap();

    // Same ids, kinds and versions; every ciphertext is new.
    let new_rows = stored_rows(&path);
    assert_eq!(new_rows.len(), rows.len());
    for (new, old) in new_rows.iter().zip(&rows) {
        assert_eq!((&new.0, &new.1, new.2), (&old.0, &old.1, old.2));
        assert_ne!(new.3, old.3);
    }
    // The open vault goes on working, and what it writes opens with the new key.
    assert_eq!(contents(&mut vault), before);
    assert_eq!(titles(&vault.search("ship")), ["Plan"]);
    let added = vault.create_note(None, "after", "the change").unwrap();
    drop(vault);

    assert_wrong_key(&path, key());
    let mut vault = Vault::open(&path, new_key()).unwrap();
    assert!(vault.unreadable_records().is_empty());
    assert_eq!(vault.get_note(added.id).unwrap(), added);
    vault.delete(added.id).unwrap();
    assert_eq!(contents(&mut vault), before);
}

#[test]
fn an_empty_vault_changes_its_key() {
    let (_dir, path, mut vault) = new_vault();
    vault.change_key(new_key()).unwrap();
    drop(vault);
    assert_wrong_key(&path, key());
    Vault::open(&path, new_key()).unwrap();
}

#[test]
fn a_vault_from_before_dates_changes_its_key() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("vault.sqlite");
    let old = include_bytes!("../testdata/vault-before-dates.sqlite");
    std::fs::write(&path, old).unwrap();
    let mut vault = Vault::open(&path, key()).unwrap();
    let before = contents(&mut vault);
    vault.change_key(new_key()).unwrap();
    drop(vault);
    let mut vault = Vault::open(&path, new_key()).unwrap();
    assert_eq!(contents(&mut vault), before);
}

#[test]
fn a_crash_during_a_key_change_leaves_the_old_key() {
    let (_dir, path, mut vault) = new_vault();
    fill(&mut vault);
    let before = contents(&mut vault);
    let wal = path.with_extension("sqlite-wal");
    vault
        .conn
        .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_| Ok(()))
        .unwrap();
    assert_eq!(std::fs::metadata(&wal).unwrap().len(), 0);

    let assert_old = |path: &Path| {
        assert_wrong_key(path, new_key());
        let mut vault = Vault::open(path, key()).unwrap();
        assert!(vault.unreadable_records().is_empty());
        assert_eq!(contents(&mut vault), before);
    };

    // Crash with every record rewritten but not committed.
    let tx = vault.conn.transaction().unwrap();
    assert!(reseal_all(&tx, &key(), &new_key()).unwrap().0.is_empty());
    assert!(
        std::fs::metadata(&wal).unwrap().len() > 0,
        "part of the unfinished change must be on disk"
    );
    let (_crash_dir, crashed) = crash_copy(&path);
    assert_old(&crashed);
    tx.rollback().unwrap();

    // The vault that went on running is unharmed too, and can still change its key.
    assert_eq!(contents(&mut vault), before);
    vault.change_key(new_key()).unwrap();

    // Crash right after the change, before the vault is closed.
    let (_crash_dir, crashed) = crash_copy(&path);
    assert_wrong_key(&crashed, key());
    let mut reopened = Vault::open(&crashed, new_key()).unwrap();
    assert_eq!(contents(&mut reopened), before);
}

#[test]
fn a_failed_key_change_leaves_the_old_key() {
    let (_dir, path, mut vault) = new_vault();
    fill(&mut vault);
    let before = contents(&mut vault);
    // Make SQLite fail on the last record.
    let conn = Connection::open(&path).unwrap();
    let last = stored_rows(&path).pop().unwrap().0;
    let last: String = last.iter().map(|b| format!("{b:02x}")).collect();
    conn.execute_batch(&format!(
        "CREATE TRIGGER fail BEFORE UPDATE ON records WHEN old.id = x'{last}'
         BEGIN SELECT RAISE(ABORT, 'disk trouble'); END"
    ))
    .unwrap();

    let err = vault.change_key(new_key()).unwrap_err();
    assert!(matches!(err, VaultError::Storage(_)), "{err:?}");
    conn.execute_batch("DROP TRIGGER fail").unwrap();

    // Still usable, and still writing with the old key.
    let added = vault.create_note(None, "later", "").unwrap();
    vault.delete(added.id).unwrap();
    assert_eq!(contents(&mut vault), before);
    drop(vault);
    assert_wrong_key(&path, new_key());
    let mut vault = Vault::open(&path, key()).unwrap();
    assert!(vault.unreadable_records().is_empty());
    assert_eq!(contents(&mut vault), before);
}

/// This Mac can't send it, but the server can have a good copy.
#[test]
fn a_damaged_record_waits_unless_the_server_has_it() {
    let (_dir, path, mut vault) = new_vault();
    let bad = vault.create_note(None, "bad", "body").unwrap();
    vault.create_note(None, "good", "body").unwrap();
    let account = AccountId::from_bytes([1; 16]);
    vault.start_sync(&account).unwrap();
    drop(vault);
    tamper(&path, bad.id, |ct| ct[30] ^= 0x80);

    let mut vault = Vault::open(&path, key()).unwrap();
    assert_eq!(vault.sync_status(&account).unwrap().waiting, 2);
    assert_eq!(vault.backup(&account).unwrap().waiting, 2);
    let confirm = "INSERT INTO sync_records (id, server_version, base_version)
                   SELECT id, version, version FROM records";
    vault.conn.execute(confirm, []).unwrap();
    assert_eq!(vault.sync_status(&account).unwrap().waiting, 0);
    let backup = vault.backup(&account).unwrap();
    assert_eq!((backup.notes, backup.waiting), (1, 0));
}

#[test]
fn a_damaged_record_survives_a_key_change_untouched() {
    let (_dir, path, mut vault) = new_vault();
    let good = vault.create_note(None, "good", "body").unwrap();
    let bad = vault.create_note(None, "bad", "body").unwrap();
    // Damaged after the vault opened, so the key change is the first to notice.
    tamper(&path, bad.id, |ct| ct[30] ^= 1);
    let damaged = |path: &Path| {
        let rows = stored_rows(path);
        rows.into_iter()
            .find(|row| row.0 == bad.id.as_bytes())
            .unwrap()
    };
    let before = damaged(&path);

    vault.change_key(new_key()).unwrap();
    assert_eq!(vault.unreadable_records(), [bad.id]);
    assert_eq!(damaged(&path), before);
    assert_eq!(vault.get_note(good.id).unwrap(), good);
    drop(vault);
    let vault = Vault::open(&path, new_key()).unwrap();
    assert_eq!(vault.unreadable_records(), [bad.id]);
    assert_eq!(titles(&vault.list_children(None).unwrap()), ["good"]);
}

#[test]
fn a_vault_whose_key_was_changed_elsewhere_refuses() {
    let (_dir, path, mut vault) = new_vault();
    vault.create_note(None, "note", "body").unwrap();
    let mut other = Vault::open(&path, key()).unwrap();
    other.change_key(new_key()).unwrap();
    let rows = stored_rows(&path);

    let err = vault
        .change_key(RecordKey::from_bytes([44; 32]))
        .unwrap_err();
    assert!(matches!(err, VaultError::WrongKey), "{err:?}");
    assert_eq!(stored_rows(&path), rows);
}

#[test]
fn first_sync_of_a_v1_vault_sends_the_original_ciphertext() {
    let (_dir, path, mut vault) = new_vault();
    let note = vault.create_note(None, "old", "from before sync").unwrap();
    let sealed: Vec<u8> = vault
        .conn
        .query_row(
            "SELECT ciphertext FROM records WHERE id = ?1",
            params![note.id.as_bytes()],
            |row| row.get(0),
        )
        .unwrap();
    // Version 1 had the same records and meta tables but no sync state.
    vault
        .conn
        .execute_batch("DROP TABLE sync_records; PRAGMA user_version = 1;")
        .unwrap();
    drop(vault);

    let mut vault = Vault::open(&path, key()).unwrap();
    assert_eq!(vault.get_note(note.id).unwrap(), note);
    let account = rolltop_wire::account::AccountId::from_bytes([1; 16]);
    vault.start_sync(&account).unwrap();
    let push = vault
        .next_push(&account, &HashSet::new(), None)
        .unwrap()
        .request
        .unwrap();
    assert_eq!(push.records.len(), 1);
    assert_eq!(push.records[0].ciphertext.as_bytes(), sealed);
    assert_eq!(push.records[0].base_version, 0);
    drop(vault);

    let mut reopened = Vault::open(&path, key()).unwrap();
    assert_eq!(reopened.unanswered_push(&account).unwrap(), Some(push));
}

// ---- Letters, contacts and what stays on this Mac ----

use crate::local::{Area, Change, Commit, Secret};
use crate::mail::{Letter, Mailbox, NewContact, NewLetter};
use rolltop_wire::account::AccountId;
use rolltop_wire::letters::PublicKey;

fn letter(source: &str) -> NewLetter {
    NewLetter {
        mailbox: Mailbox::Inbox,
        account: AccountId::from_bytes([2; 16]),
        name: "Ada Lovelace".into(),
        title: "Hello".into(),
        body: "# Hello\n\nzebrabody".into(),
        date: at(1000),
        from_removed_device: false,
        source: source.into(),
    }
}

fn contact(account: u8, name: &str, is_name_confirmed: bool) -> NewContact {
    NewContact {
        account: AccountId::from_bytes([account; 16]),
        name: name.into(),
        is_name_confirmed,
        address: None,
        is_address_from_letter: false,
        key: PublicKey::new(vec![5; 33]).unwrap(),
    }
}

fn item(area: Area, name: &str, contents: Option<&str>) -> Change {
    Change {
        area,
        name: name.into(),
        contents: contents.map(|contents| Secret::new(contents.into())),
    }
}

fn save(vault: &mut Vault, letter: NewLetter) -> Option<Uuid> {
    let commit = Commit {
        letter: Some(letter),
        ..Commit::default()
    };
    vault.commit(commit).unwrap().letter
}

/// All that a user has of letters, for comparing.
fn mail(vault: &mut Vault) -> (Vec<Letter>, Vec<crate::mail::Contact>) {
    let entries = [Mailbox::Inbox, Mailbox::Sent].map(|mailbox| vault.letters(mailbox));
    let ids = entries.iter().flatten().map(|letter| letter.id);
    let letters = ids.map(|id| vault.letter(id).unwrap()).collect();
    (letters, vault.contacts())
}

#[test]
fn a_letter_is_read_and_deleted_but_never_edited() {
    let (_dir, path, mut vault) = new_vault();
    let id = save(&mut vault, letter("a")).unwrap();
    assert_eq!(save(&mut vault, letter("a")), None);
    let other = save(&mut vault, letter("b")).unwrap();
    assert_ne!(id, other);

    let entry = vault.letter_entry(id).unwrap();
    assert!(!entry.is_read && entry.date == at(1000));
    assert_eq!(vault.unread_letters(), 2);
    vault.mark_letter_read(id).unwrap();
    vault.mark_letter_read(id).unwrap();
    assert_eq!(vault.unread_letters(), 1);

    // The methods for notes and folders don't see it.
    assert!(vault.list_children(None).unwrap().is_empty());
    assert!(vault.recent_notes(10).is_empty() && vault.search("zebrabody").is_empty());
    for result in [
        vault.update_note(id, "", "").err(),
        vault.save_note(id, "", "", "x").err(),
        vault.move_entry(id, None).err(),
        vault.rename_folder(id, "").err(),
        vault.delete(id).err(),
        vault.create_note(Some(id), "", "").err(),
    ] {
        assert!(result.is_some());
    }

    let before = mail(&mut vault);
    drop(vault);
    let mut vault = Vault::open(&path, key()).unwrap();
    assert_eq!(mail(&mut vault), before);
    assert_eq!(vault.letter(id).unwrap().body, "# Hello\n\nzebrabody");

    vault.delete_letter(id).unwrap();
    assert!(matches!(vault.letter(id), Err(VaultError::NotFound(_))));
    // The same letter comes again.
    assert_eq!(save(&mut vault, letter("a")), None);
    drop(vault);
    let mut vault = Vault::open(&path, key()).unwrap();
    assert_eq!(save(&mut vault, letter("a")), None);
    assert_eq!(vault.letters(Mailbox::Inbox).len(), 1);
}

#[test]
fn a_contact_gets_the_better_name() {
    let (_dir, _path, mut vault) = new_vault();
    let mut save = |new: NewContact| {
        let commit = Commit {
            contact: Some(new),
            ..Commit::default()
        };
        let changed = vault.commit(commit).unwrap().contact.is_some();
        (changed, vault.contacts().remove(0).name)
    };
    for (name, is_confirmed, changed, expected) in [
        ("Somebody", false, true, "Somebody"),
        ("Somebody Else", false, false, "Somebody"),
        ("ada lovelace", true, true, "ada lovelace"),
        ("Somebody", false, false, "ada lovelace"),
        // Her own way of writing it.
        ("Ada Lovelace", false, true, "Ada Lovelace"),
        ("ada lovelace", true, false, "Ada Lovelace"),
    ] {
        let result = save(contact(2, name, is_confirmed));
        assert_eq!(result, (changed, expected.to_owned()), "{name}");
    }
}

#[test]
fn a_contact_knows_the_first_letter_only_if_they_wrote_first() {
    let (_dir, path, mut vault) = new_vault();
    let commit = |source: &str, mailbox| Commit {
        letter: Some(NewLetter {
            mailbox,
            ..letter(source)
        }),
        contact: Some(contact(2, "Ada", mailbox == Mailbox::Sent)),
        ..Commit::default()
    };
    let first = |vault: &Vault| vault.contacts().remove(0).first_letter;
    let id = vault.commit(commit("a", Mailbox::Inbox)).unwrap().letter;
    vault.commit(commit("b", Mailbox::Inbox)).unwrap();
    vault.commit(commit("c", Mailbox::Sent)).unwrap();
    assert!(id.is_some());
    assert_eq!(first(&vault), id);
    // The next letter isn't the first one when that is gone.
    vault.delete_letter(id.unwrap()).unwrap();
    vault.commit(commit("d", Mailbox::Inbox)).unwrap();
    drop(vault);
    assert_eq!(first(&Vault::open(&path, key()).unwrap()), id);

    let (_dir, _path, mut vault) = new_vault();
    vault.commit(commit("a", Mailbox::Sent)).unwrap();
    vault.commit(commit("b", Mailbox::Inbox)).unwrap();
    assert_eq!(first(&vault), None);
}

#[test]
fn a_contact_keeps_the_first_address() {
    let (_dir, path, mut vault) = new_vault();
    let with_address = |address: &str| NewContact {
        address: Some(address.into()),
        ..contact(2, "ada lovelace", true)
    };
    let mut save = |new: NewContact| {
        let commit = Commit {
            contact: Some(new),
            ..Commit::default()
        };
        vault.commit(commit).unwrap().contact.is_some()
    };
    assert!(save(contact(2, "Somebody", false)));
    assert!(save(contact(2, "Ada Lovelace", true)));
    // From before addresses were kept. The name stays as it is.
    assert!(save(with_address("12 Zebra Square\nLondon")));
    assert!(!save(with_address("12 zebra square, london")));
    assert!(!save(contact(2, "Ada Lovelace", true)));
    drop(vault);
    let bytes = std::fs::read(&path).unwrap();
    assert!(!bytes.windows(5).any(|w| w == b"Zebra"));
    let contact = Vault::open(&path, key()).unwrap().contacts().remove(0);
    assert_eq!(contact.name, "Ada Lovelace");
    assert!(contact.is_name_confirmed);
    assert_eq!(contact.address.unwrap(), "12 Zebra Square\nLondon");
}

#[test]
fn a_typed_address_goes_before_one_from_a_letter() {
    let (_dir, path, mut vault) = new_vault();
    let mut save = |address: &str, is_address_from_letter| {
        let commit = Commit {
            contact: Some(NewContact {
                address: Some(address.into()),
                is_address_from_letter,
                ..contact(2, "Ada Lovelace", true)
            }),
            ..Commit::default()
        };
        vault.commit(commit).unwrap().contact.is_some()
    };
    assert!(save("12 Zebra Square", true));
    assert!(!save("12 zebra square", true));
    assert!(save("12 ZEBRA SQUARE", false));
    assert!(!save("12 zebra square", true) && !save("12 zebra square", false));
    drop(vault);
    let contact = Vault::open(&path, key()).unwrap().contacts().remove(0);
    assert_eq!(contact.address.unwrap(), "12 ZEBRA SQUARE");
    assert!(!contact.is_address_from_letter);
}

#[test]
fn a_commit_is_all_or_nothing() {
    let (_dir, path, mut vault) = new_vault();
    let commit = |source: &str| Commit {
        items: vec![
            item(Area::Sessions, "one", Some(source)),
            item(Area::Sessions, "two", Some(source)),
        ],
        letter: Some(letter(source)),
        contact: Some(contact(2, "Ada", false)),
    };
    vault.fail_after_commits(0);
    vault.commit(commit("a")).unwrap_err();
    assert!(vault.contacts().is_empty() && vault.letters(Mailbox::Inbox).is_empty());
    drop(vault);

    let mut vault = Vault::open(&path, key()).unwrap();
    assert!(vault.local_items(Area::Sessions, "").unwrap().is_empty());
    assert_eq!(mail(&mut vault), Default::default());
    vault.commit(commit("a")).unwrap();
    let delete = Commit {
        items: vec![item(Area::Sessions, "one", None)],
        ..Commit::default()
    };
    vault.commit(delete).unwrap();
    assert!(vault.local_item(Area::Sessions, "one").unwrap().is_none());
    assert!(vault.local_item(Area::Notes, "two").unwrap().is_none());
    let two = vault.local_item(Area::Sessions, "two").unwrap().unwrap();
    assert_eq!(two.as_slice(), b"a");
}

#[test]
fn nothing_about_letters_is_readable_in_the_file() {
    let (_dir, path, mut vault) = new_vault();
    vault
        .commit(Commit {
            items: vec![item(Area::Sessions, "giraffename", Some("okapikey"))],
            letter: Some(letter("a")),
            contact: Some(contact(2, "Ada Lovelace", false)),
        })
        .unwrap();
    drop(vault);
    let bytes = std::fs::read(&path).unwrap();
    for needle in [
        "giraffename",
        "okapikey",
        "zebrabody",
        "Lovelace",
        "\x02\x02\x02\x02",
    ] {
        let found = bytes.windows(needle.len()).any(|w| w == needle.as_bytes());
        assert!(!found, "{needle}");
    }
}

#[test]
fn learned_words_are_kept_encrypted_and_move_to_a_new_key() {
    let (_dir, path, mut vault) = new_vault();
    assert!(vault.learned_words().unwrap().is_empty());
    for word in ["Zorblax", "giraffeword", "Zorblax", "okapiword"] {
        vault.set_word_learned(word, true).unwrap();
    }
    vault.set_word_learned("okapiword", false).unwrap();
    vault.set_word_learned("never learned", false).unwrap();
    assert_eq!(vault.learned_words().unwrap(), ["Zorblax", "giraffeword"]);
    vault.change_key(new_key()).unwrap();
    drop(vault);
    let bytes = std::fs::read(&path).unwrap();
    for needle in ["Zorblax", "giraffeword", "okapiword"] {
        let found = bytes.windows(needle.len()).any(|w| w == needle.as_bytes());
        assert!(!found, "{needle}");
    }
    let vault = Vault::open(&path, new_key()).unwrap();
    assert_eq!(vault.learned_words().unwrap(), ["Zorblax", "giraffeword"]);
}

#[test]
fn a_new_key_takes_letters_and_what_stays_on_this_mac_along() {
    let (_dir, path, mut vault) = new_vault();
    vault
        .commit(Commit {
            items: vec![
                item(Area::Sessions, "session", Some("secret")),
                item(Area::Outbox, "letter", Some("unsent")),
            ],
            letter: Some(letter("a")),
            contact: Some(contact(2, "Ada Lovelace", false)),
        })
        .unwrap();
    let account = AccountId::from_bytes([2; 16]);
    let (letters, contacts) = mail(&mut vault);
    let check = |vault: &mut Vault| {
        for (area, name, contents) in [
            (Area::Sessions, "session", "secret"),
            (Area::Outbox, "letter", "unsent"),
        ] {
            let item = vault.local_item(area, name).unwrap().unwrap();
            assert_eq!(item.as_slice(), contents.as_bytes());
        }
        assert_eq!(mail(vault).0, letters);
        let contact = vault.contact_of(&account).unwrap();
        assert_ne!(contact.id, contacts[0].id);
        assert_eq!(vault.contacts(), std::slice::from_ref(&contact));
        assert_eq!(contact.name, "Ada Lovelace");
    };
    vault.change_key(new_key()).unwrap();
    check(&mut vault);
    drop(vault);
    let mut vault = Vault::open(&path, new_key()).unwrap();
    check(&mut vault);
    // The old key opens nothing that is left.
    let rows: Vec<([u8; 16], Vec<u8>)> = vault
        .conn
        .prepare("SELECT id, ciphertext FROM local_items")
        .unwrap()
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap();
    assert_eq!(rows.len(), 2);
    for (id, sealed) in rows {
        assert!(open_record(&key(), &id, u64::MAX, &sealed).is_err());
    }
    // Back to the first key: the contact has its first id again.
    vault.change_key(key()).unwrap();
    assert_eq!(mail(&mut vault), (letters, contacts));
}

#[test]
fn a_damaged_item_is_left_out_and_counted() {
    let (_dir, _path, mut vault) = new_vault();
    let items = ["one", "two"].map(|name| item(Area::Outbox, name, Some("a")));
    let commit = Commit {
        items: items.into(),
        ..Commit::default()
    };
    vault.commit(commit).unwrap();
    assert_eq!(vault.count_local_items(Area::Outbox).unwrap(), 2);
    assert_eq!(vault.count_local_items(Area::Notes).unwrap(), 0);
    let damage = "UPDATE local_items SET ciphertext = zeroblob(60) WHERE id = (SELECT min(id) FROM local_items)";
    vault.conn.execute(damage, []).unwrap();
    assert_eq!(vault.local_items(Area::Outbox, "").unwrap().len(), 1);
    assert_eq!(vault.count_local_items(Area::Outbox).unwrap(), 2);
}

#[test]
fn a_damaged_contact_does_not_stop_a_letter() {
    let (_dir, path, mut vault) = new_vault();
    let commit = |source: &str| Commit {
        letter: Some(letter(source)),
        contact: Some(contact(2, "Ada Lovelace", false)),
        ..Commit::default()
    };
    let id = vault.commit(commit("a")).unwrap().contact.unwrap();
    drop(vault);
    tamper(&path, id, |sealed| sealed[30] ^= 1);
    let mut vault = Vault::open(&path, key()).unwrap();
    assert_eq!(vault.unreadable_records(), [id]);
    vault.commit(commit("b")).unwrap();
    assert!(vault.unreadable_records().is_empty());
    assert_eq!(vault.contacts()[0].name, "Ada Lovelace");
    assert_eq!(vault.contacts()[0].first_letter, None);
    drop(vault);
    let vault = Vault::open(&path, key()).unwrap();
    assert_eq!(vault.letters(Mailbox::Inbox).len(), 2);
    assert_eq!(vault.contacts().len(), 1);
}

#[test]
fn a_v2_vault_can_hold_letters() {
    let (_dir, path, mut vault) = new_vault();
    let note = vault
        .create_note(None, "old", "from before letters")
        .unwrap();
    vault
        .conn
        .execute_batch(
            "DROP TABLE local_items;
             ALTER TABLE records RENAME TO new;
             CREATE TABLE records (
                 id BLOB PRIMARY KEY NOT NULL CHECK (length(id) = 16),
                 kind TEXT NOT NULL CHECK (kind IN ('note', 'folder')),
                 version INTEGER NOT NULL,
                 ciphertext BLOB NOT NULL
             ) WITHOUT ROWID;
             INSERT INTO records SELECT * FROM new;
             DROP TABLE new;
             PRAGMA user_version = 2;",
        )
        .unwrap();
    drop(vault);
    let mut vault = Vault::open(&path, key()).unwrap();
    assert_eq!(vault.get_note(note.id).unwrap(), note);
    save(&mut vault, letter("a")).unwrap();
    drop(vault);
    let mut vault = Vault::open(&path, key()).unwrap();
    assert_eq!(vault.get_note(note.id).unwrap(), note);
    assert_eq!(vault.letters(Mailbox::Inbox).len(), 1);
}

/// Stands in for the app: text without asterisks, and with `\*` as one.
struct Plain;

impl TitleReader for Plain {
    /// The first line.
    fn title(&self, start: &str) -> String {
        let line = start.lines().next().unwrap_or_default();
        let line = line.trim_start_matches("# ").replace("\\*", "\0");
        line.replace('*', "").replace('\0', "*")
    }

    fn preview(&self, start: &str) -> String {
        start.replace('*', "").replace('\n', " ")
    }
}

fn title_reader() -> Arc<dyn TitleReader> {
    Arc::new(Plain)
}

#[test]
fn old_titles_are_shown_without_marks_and_stay_stored() {
    let (_dir, path, mut vault) = new_vault();
    let folder = vault.create_folder(None, "*Work*").unwrap();
    let old = vault
        .create_note(None, "**Old** plan", "# **Old** plan\ntext")
        .unwrap();
    let literal = vault.create_note(None, "2 * 3", "# 2 \\* 3\ntext").unwrap();
    drop(vault);

    let stored = |path: &Path| {
        let conn = Connection::open(path).unwrap();
        let mut rows = conn
            .prepare("SELECT id, version, ciphertext FROM records ORDER BY id")
            .unwrap();
        let rows = rows
            .query_map([], |row| {
                Ok((
                    row.get::<_, Vec<u8>>(0)?,
                    row.get::<_, i64>(1)?,
                    row.get::<_, Vec<u8>>(2)?,
                ))
            })
            .unwrap();
        rows.collect::<rusqlite::Result<Vec<_>>>().unwrap()
    };
    let before = stored(&path);
    let mut vault = Vault::open_reading_titles(&path, key(), title_reader()).unwrap();
    assert_eq!(
        titles(&vault.list_children(None).unwrap()),
        ["*Work*", "2 * 3", "Old plan"]
    );
    assert_eq!(titles(&vault.search("old")), ["Old plan"]);
    let note = vault.get_note(old.id).unwrap();
    assert_eq!(
        (note.title.as_str(), note.edited_at),
        ("Old plan", old.edited_at)
    );
    assert_eq!(vault.get_note(literal.id).unwrap().title, "2 * 3");
    assert_eq!(stored(&path), before);

    // Moving it writes the title as it was, and still shows it without marks.
    let moved = vault.move_entry(old.id, Some(folder.id)).unwrap();
    assert_eq!(
        (moved.title.as_str(), moved.edited_at),
        ("Old plan", old.edited_at)
    );
    assert_eq!(vault.stored_payload(old.id).unwrap().title, "**Old** plan");
    // Saving a change stores the new one.
    let body = "# **Old** plan\nmore";
    let saved = vault
        .save_note(old.id, &old.body, "Old plan", body)
        .unwrap();
    assert_eq!(saved.note.title, "Old plan");
    assert_eq!(vault.stored_payload(old.id).unwrap().title, "Old plan");
}

#[test]
fn old_titles_of_letters_are_shown_without_marks() {
    let (_dir, path, mut vault) = new_vault();
    let mut old = letter("a");
    old.title = "**Hello** 2 \\* 3".into();
    old.body = "# **Hello** 2 \\* 3\n\nzebrabody".into();
    let id = save(&mut vault, old).unwrap();
    drop(vault);

    let mut vault = Vault::open_reading_titles(&path, key(), title_reader()).unwrap();
    assert_eq!(vault.letters(Mailbox::Inbox)[0].title, "Hello 2 * 3");
    assert_eq!(vault.letter(id).unwrap().entry.title, "Hello 2 * 3");
    assert_eq!(vault.stored_payload(id).unwrap().title, "**Hello** 2 \\* 3");
}

#[test]
fn a_letter_without_a_title_shows_how_it_starts() {
    let (_dir, path, vault) = new_vault();
    drop(vault);
    let previews = |vault: &Vault| -> Vec<_> {
        let letters = vault.letters(Mailbox::Inbox).into_iter();
        letters.map(|l| (l.title, l.preview)).collect()
    };
    let mut vault = Vault::open_reading_titles(&path, key(), title_reader()).unwrap();
    let mut untitled = letter("a");
    untitled.title = String::new();
    untitled.body = format!("Dear *Ben*,\nhello\n{}", "x".repeat(MAX_NOTE_BYTES / 2));
    let id = save(&mut vault, untitled).unwrap();
    let expected = [(String::new(), "Dear Ben, hello".to_owned())];
    assert_eq!(previews(&vault), expected);
    vault.mark_letter_read(id).unwrap();
    assert_eq!(previews(&vault), expected);
    drop(vault);

    // It isn't stored, and a list needs nothing from the database.
    let mut vault = Vault::open_reading_titles(&path, key(), title_reader()).unwrap();
    vault.conn.execute("DELETE FROM records", []).unwrap();
    assert_eq!(previews(&vault), expected);
    assert!(vault.letter(id).is_err());
}

// ---- Drafts ----

#[test]
fn drafts_are_not_among_the_notes() {
    let (_dir, path, mut vault) = new_vault();
    let note = vault.create_note(None, "Note", "# Note").unwrap();
    let saved = vault
        .save_draft(None, "", "", "# \n\nwalrus", None)
        .unwrap();
    let id = saved.draft.entry.id;
    assert_eq!(saved.conflict_copy, None);
    let check = |vault: &mut Vault| {
        assert_eq!(vault.draft(id).unwrap(), saved.draft);
        assert_eq!(vault.drafts(), std::slice::from_ref(&saved.draft.entry));
        assert_eq!(titles(&vault.entries()), ["Note"]);
        assert_eq!(titles(&vault.recent_notes(9)), ["Note"]);
        assert_eq!(titles(&vault.list_children(None).unwrap()), ["Note"]);
        assert!(vault.search("walrus").is_empty());
        for result in [
            vault.get_note(id).map(drop),
            vault.update_note(id, "x", "x").map(drop),
            vault.move_entry(id, None).map(drop),
            vault.delete(id),
        ] {
            assert!(matches!(result, Err(VaultError::NotFound(_))));
        }
        assert!(matches!(
            vault.save_note(id, "", "", ""),
            Err(VaultError::NotANote(_))
        ));
        assert!(matches!(vault.draft(note.id), Err(VaultError::NotFound(_))));
    };
    check(&mut vault);
    drop(vault);
    check(&mut Vault::open(&path, key()).unwrap());

    // It moves to another key like the rest.
    let mut vault = Vault::open(&path, key()).unwrap();
    vault.change_key(RecordKey::from_bytes([1; 32])).unwrap();
    check(&mut vault);
}

#[test]
fn a_draft_moves_to_the_desk() {
    let (_dir, path, mut vault) = new_vault();
    let folder = vault.create_folder(None, "Folder").unwrap();
    let mut save = |body: &str| {
        let title = body.trim_start_matches("# ");
        let saved = vault.save_draft(None, "", title, body, None).unwrap();
        saved.draft.entry
    };
    let (first, second) = (save("# walrus"), save(""));
    let moved = vault
        .move_draft(first.id, Some(folder.id), "# walrus", "walrus", "# walrus")
        .unwrap()
        .unwrap();
    assert_eq!((moved.id, moved.parent_id), (first.id, Some(folder.id)));
    assert_eq!(
        (moved.created_at, moved.edited_at),
        (first.created_at, first.edited_at)
    );
    assert_eq!(vault.search("walrus")[0].id, first.id);
    // The text that the caller made this from is no longer the draft's.
    let result = vault.move_draft(second.id, None, "old", "Untitled", "# Untitled");
    assert_eq!(result.unwrap(), None);
    let result = vault.move_draft(second.id, None, "", "Untitled", "# Untitled");
    assert_eq!(result.unwrap().unwrap().title, "Untitled");
    assert!(vault.drafts().is_empty());
    assert!(matches!(
        vault.move_draft(second.id, None, "", "", ""),
        Err(VaultError::NotFound(_))
    ));
    drop(vault);

    let mut vault = Vault::open(&path, key()).unwrap();
    assert_eq!(vault.get_note(first.id).unwrap(), moved);
    assert_eq!(vault.entries().len(), 3);
    assert!(vault.drafts().is_empty() && vault.unreadable_records().is_empty());

    // Typing goes on in a new draft, and the note stays as it is.
    let saved = vault.save_draft(Some(first.id), "# walrus", "seal", "# seal", None);
    let entry = saved.unwrap().draft.entry;
    assert_ne!(entry.id, first.id);
    assert_eq!(vault.drafts(), [entry]);
    assert_eq!(vault.get_note(first.id).unwrap(), moved);
}

#[test]
fn a_draft_is_deleted_only_with_the_known_text() {
    let (_dir, path, mut vault) = new_vault();
    let saved = vault.save_draft(None, "", "a", "# a", None).unwrap();
    let id = saved.draft.entry.id;
    assert!(!vault.delete_draft(id, Some("# b")).unwrap());
    assert_eq!(vault.drafts().len(), 1);
    assert!(vault.delete_draft(id, Some("# a")).unwrap());
    assert!(matches!(
        vault.delete_draft(id, None),
        Err(VaultError::NotFound(_))
    ));
    // Nothing new was typed, so there is nothing to bring back.
    assert!(matches!(
        vault.save_draft(Some(id), "# a", "a", "# a", None),
        Err(VaultError::NotFound(_))
    ));
    let mut vault = Vault::open(&path, key()).unwrap();
    assert!(vault.drafts().is_empty());
    let saved = vault.save_draft(None, "", "b", "# b", None).unwrap();
    assert!(vault.delete_draft(saved.draft.entry.id, None).unwrap());
}

/// Only what is encrypted tells a draft from a note.
#[test]
fn only_a_draft_remembers_an_answer() {
    let answers = r#""answers":{"letter":"00000000-0000-0000-0000-000000000001","account":"#;
    let account = serde_json::to_string(&rolltop_wire::account::AccountId::from_bytes([1; 16]));
    let payload = |kind: &str| {
        let account = account.as_ref().unwrap();
        format!(r#"{{"kind":"{kind}","parent_id":null,"title":"",{answers}{account},"name":""}}}}"#)
    };
    assert!(Payload::parse(payload("draft").as_bytes()).is_ok());
    assert!(Payload::parse(payload("note").as_bytes()).is_err());
}
