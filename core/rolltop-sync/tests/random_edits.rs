//! Several Macs make random edits while offline, sync over a bad connection and restart
//! at any moment. In the end they must all show the same, with no text lost. In some worlds
//! the server also loses the whole vault now and then.
//!
//! Every run uses new random numbers. A failure prints its seed; repeat it with
//!
//!     ROLLTOP_SYNC_SEED=<seed> cargo test -p rolltop-sync --test random_edits
//!
//! Set `ROLLTOP_SYNC_SECONDS` to try more worlds than fit in the usual few seconds.

mod common;

use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::panic::{AssertUnwindSafe, catch_unwind, resume_unwind};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use common::*;
use rolltop_client::Error as ClientError;
use rolltop_sync::{Changes, Error, Server, sync};
use rolltop_vault::uuid::Uuid;
use rolltop_vault::{Entry, Kind, SharedVault, VaultError};
use rolltop_wire::vault::{PullResponse, PushRequest, PushResponse};

const SECONDS: u64 = 3;
/// More would keep the other tests waiting.
const MAX_THREADS: usize = 8;
const HOUR: i64 = 3_600_000;

/// What the test knows about the texts. Each one is written once.
#[derive(Default)]
struct Texts {
    written: Vec<String>,
    /// Texts that a user replaced or deleted while looking at them. Only these may be
    /// gone in the end.
    done_with: HashSet<String>,
    /// Notes that a user deleted. They can come back.
    deleted: HashSet<Uuid>,
}

impl Texts {
    fn new_title(&mut self) -> String {
        let title = format!("text {}", self.written.len());
        self.written.push(title.clone());
        title
    }
}

/// The user in front of one Mac.
#[derive(Default)]
struct User {
    /// The open note and its body when the editor loaded it.
    editor: Option<(Uuid, String)>,
    /// The same for the letter that is being written, whose draft may not exist yet.
    letter: Option<(Option<Uuid>, String)>,
    /// The body of every note, as far as the app was told about changes.
    view: HashMap<Uuid, String>,
}

struct World {
    random: RefCell<Random>,
    server: Online,
    time: Time,
    texts: RefCell<Texts>,
    /// Pushes that are still on their way after the Mac has given up on them.
    late: RefCell<Vec<PushRequest>>,
    loses_vaults: bool,
}

/// One Mac's connection. The user goes on editing during every request.
struct BadLink<'a> {
    world: &'a World,
    mac: &'a Mac,
    user: &'a RefCell<User>,
    is_bad: bool,
}

impl BadLink<'_> {
    fn send<T>(&self, request: impl FnOnce() -> T) -> Result<T, ClientError> {
        let edits = self.world.random.borrow_mut().below(3);
        for _ in 0..edits {
            self.world.edit(self.mac, self.user);
        }
        let (is_lost, is_answer_lost) = {
            let mut random = self.world.random.borrow_mut();
            let is_lost = self.is_bad && random.percent(15);
            (is_lost, self.is_bad && random.percent(15))
        };
        if is_lost {
            return Err(offline());
        }
        let answer = request();
        if is_answer_lost {
            return Err(offline());
        }
        Ok(answer)
    }
}

impl Server for BadLink<'_> {
    fn pull(&self, cursor: u64) -> Result<PullResponse, ClientError> {
        self.send(|| self.world.server.borrow_mut().pull(cursor))?
    }

    fn push(&self, request: &PushRequest) -> Result<PushResponse, ClientError> {
        let result = self.send(|| self.world.server.borrow_mut().push(request));
        if result.is_err() && self.world.random.borrow_mut().percent(30) {
            self.world.late.borrow_mut().push(request.clone());
        }
        result
    }
}

impl World {
    fn new(seed: u64) -> Self {
        let mut random = Random(seed);
        let server = Online::new();
        server.borrow_mut().page_len = 1 + random.below(6);
        let loses_vaults = random.percent(30);
        Self {
            loses_vaults,
            random: RefCell::new(random),
            server,
            time: Time::new(),
            texts: RefCell::default(),
            late: RefCell::default(),
        }
    }

    /// One random thing a user does with the notes.
    fn edit(&self, mac: &Mac, user: &RefCell<User>) {
        let mut random = self.random.borrow_mut();
        let mut texts = self.texts.borrow_mut();
        let mut user = user.borrow_mut();
        let User {
            editor,
            letter,
            view,
        } = &mut *user;
        self.time.pass(random.below(60_000) as u64);

        let entries: Vec<Entry> = mac.everything().into_iter().map(|s| s.entry).collect();
        let ids = |kind| -> Vec<Uuid> {
            let of_kind = entries.iter().filter(|e| e.kind == kind);
            of_kind.map(|e| e.id).collect()
        };
        let (notes, folders) = (ids(Kind::Note), ids(Kind::Folder));
        let mut places: Vec<Option<Uuid>> = folders.iter().copied().map(Some).collect();
        places.push(None);
        let place = random.pick(&places).unwrap();
        let note = random.pick(&notes);
        let folder = random.pick(&folders);

        let drafts: Vec<Uuid> = mac.app(|v| Ok(v.drafts().iter().map(|d| d.id).collect()));
        let draft = random.pick(&drafts);

        match random.below(125) {
            100..103 => *letter = Some((None, String::new())),
            103..107 => {
                let Some(draft) = draft else { return };
                *letter = Some((Some(draft), mac.app(|v| v.draft(draft)).body));
            }
            // The user types, maybe before the app heard that the draft has changed.
            107..117 => {
                let Some((id, loaded)) = letter else { return };
                let title = texts.new_title();
                let new = body(&title);
                let saved = mac.app(|v| v.save_draft(*id, loaded, &title, &new, None));
                if let Some(old) = loaded.lines().next() {
                    texts.done_with.insert(old[2..].to_owned());
                }
                *letter = Some((Some(saved.draft.entry.id), new));
            }
            // It is sent.
            117..121 => {
                let Some((Some(id), loaded)) = letter else {
                    return;
                };
                let sent = mac.with(|v| v.delete_draft(*id, Some(loaded))).unwrap();
                assert!(matches!(sent, Ok(_) | Err(VaultError::NotFound(_))));
                texts
                    .done_with
                    .insert(loaded.lines().next().unwrap()[2..].to_owned());
                *letter = None;
            }
            121..125 => {
                let Some(id) = draft else { return };
                let old = mac.app(|v| v.draft(id));
                // Some have no title until then.
                let title = match random.percent(50) {
                    true => old.entry.title.clone(),
                    false => texts.new_title(),
                };
                let new = body(&title);
                if old.body != new {
                    texts.done_with.insert(old.entry.title);
                }
                let moved = mac.app(|v| v.move_draft(id, place, &old.body, &title, &new));
                assert!(moved.is_some());
                view.insert(id, new);
                // It can be deleted as a note, and come back with a conflict's other text.
                texts.deleted.insert(id);
            }
            0..12 => {
                let title = texts.new_title();
                let note = mac.app(|v| v.create_note(place, &title, &body(&title)));
                view.insert(note.id, note.body);
            }
            12..22 => {
                let title = format!("folder {}", random.below(1000));
                mac.app(|v| v.create_folder(place, &title));
            }
            22..45 => {
                let Some(note) = note else { return };
                let title = texts.new_title();
                let old = mac.app(|v| v.get_note(note));
                texts.done_with.insert(old.title);
                let new = mac.edit(note, &title);
                view.insert(note, new.body);
            }
            45..60 => {
                let everything: Vec<Uuid> = entries.iter().map(|e| e.id).collect();
                let Some(id) = random.pick(&everything) else {
                    return;
                };
                let result = mac.with(|v| v.move_entry(id, place)).unwrap();
                assert!(matches!(result, Ok(_) | Err(VaultError::Cycle { .. })));
            }
            60..66 => {
                let Some(folder) = folder else { return };
                let title = format!("folder {}", random.below(1000));
                mac.app(|v| v.rename_folder(folder, &title));
            }
            66..74 => {
                let doomed = if random.percent(60) { note } else { folder };
                let Some(doomed) = doomed else { return };
                let before = mac.everything();
                mac.app(|v| v.delete(doomed));
                let left: HashSet<Uuid> = mac.everything().iter().map(|s| s.entry.id).collect();
                for seen in before {
                    if !left.contains(&seen.entry.id) {
                        view.remove(&seen.entry.id);
                        // The app closes a note that its own user deletes.
                        editor.take_if(|(id, _)| *id == seen.entry.id);
                        texts.done_with.insert(seen.entry.title);
                        texts.deleted.insert(seen.entry.id);
                    }
                }
            }
            74..84 => {
                let Some(note) = note else { return };
                *editor = Some((note, mac.app(|v| v.get_note(note)).body));
            }
            // The editor saves, maybe before the app heard that the note has changed.
            _ => {
                let Some((id, loaded)) = editor else { return };
                let title = texts.new_title();
                let new = body(&title);
                let saved = mac.app(|v| v.save_note(*id, loaded, &title, &new));
                assert_eq!(saved.note.body, new);
                if let Some(old) = loaded.lines().next() {
                    texts.done_with.insert(old[2..].to_owned());
                }
                view.insert(*id, new.clone());
                if let Some(copy) = saved.conflict_copy {
                    // It can be a draft.
                    if let Some(Ok(copy)) = mac.with(|v| v.get_note(copy)) {
                        view.insert(copy.id, copy.body);
                    }
                }
                *loaded = new;
            }
        }
    }

    fn sync(&self, mac: &Mac, user: &RefCell<User>, is_bad: bool) -> bool {
        let link = BadLink {
            world: self,
            mac,
            user,
            is_bad,
        };
        let result = sync(mac, &link, &account(1), |changes| {
            self.see(mac, user, &changes);
        });
        match result {
            Ok(report) => {
                assert_eq!(report.unreadable, 0);
                assert!(!report.server_went_back || self.loses_vaults);
                true
            }
            Err(Error::Offline(_)) if is_bad => false,
            Err(error) => panic!("{error:?}"),
        }
    }

    /// The app hears of changes.
    fn see(&self, mac: &Mac, user: &RefCell<User>, changes: &Changes) {
        let user = &mut *user.borrow_mut();
        for id in &changes.changed {
            let is_note = mac.app(|v| v.get_entry(*id)).kind == Kind::Note;
            if is_note {
                let new = mac.app(|v| v.get_note(*id)).body;
                let old = user.view.insert(*id, new.clone());
                let is_rewritten = old.is_some_and(|old| old != new);
                assert_eq!(changes.rewritten.contains(id), is_rewritten);
            }
        }
        for id in &changes.deleted {
            user.view.remove(id);
        }
        // Not always fast enough before the user types on.
        if let Some((id, loaded)) = &mut user.editor {
            if changes.rewritten.contains(id) && self.random.borrow_mut().percent(50) {
                loaded.clone_from(&user.view[id]);
            }
        }
    }

    fn deliver_late_push(&self) {
        let mut late = self.late.borrow_mut();
        if !late.is_empty() {
            let push = late.remove(0);
            self.server.borrow_mut().push(&push);
        }
    }
}

fn assert_view_is_right(mac: &Mac, user: &RefCell<User>) {
    let actual: HashMap<Uuid, String> = (mac.everything().into_iter())
        .filter(|seen| seen.entry.kind == Kind::Note)
        .map(|seen| (seen.entry.id, seen.body))
        .collect();
    assert_eq!(user.borrow().view, actual, "the app was told of everything");
}

fn run(seed: u64) {
    let world = World::new(seed);
    let count = 2 + world.random.borrow_mut().below(3);
    let mut macs: Vec<(Mac, RefCell<User>)> = (0..count)
        .map(|_| {
            let mut random = world.random.borrow_mut();
            let clock_errors = [0, 0, 1500, -400, HOUR, -HOUR, 20_000 * HOUR, -20_000 * HOUR];
            let clock_error = random.pick(&clock_errors).unwrap();
            let mac = Mac::with_clock_error(&world.time, random.next(), clock_error);
            (mac, RefCell::default())
        })
        .collect();

    for _ in 0..70 {
        let (which, action, chance) = {
            let mut random = world.random.borrow_mut();
            (random.below(count), random.below(100), random.percent(50))
        };
        let (mac, user) = &mut macs[which];
        match action {
            0..60 => world.edit(mac, user),
            60..90 => {
                let is_done = world.sync(mac, user, true);
                assert_view_is_right(mac, user);
                if !is_done && chance {
                    restart(mac, user);
                }
            }
            90..95 => restart(mac, user),
            95..97 if world.loses_vaults => world.server.borrow_mut().lose_vault(),
            _ => world.deliver_late_push(),
        }
        macs[which].0.backup();
    }
    while !world.late.borrow().is_empty() {
        world.deliver_late_push();
    }

    // Everyone is online and stops editing.
    let quiet = |mac: &Mac, user: &RefCell<User>| {
        let result = sync(mac, &world.server, &account(1), |changes| {
            world.see(mac, user, &changes);
        });
        assert_eq!(result.unwrap().waiting, 0);
        let backup = mac.backup();
        let drafts = mac.app(|v| Ok(v.drafts().len()));
        assert_eq!(backup.waiting, 0);
        assert_eq!(
            (backup.notes + backup.folders) as usize,
            mac.everything().len()
        );
        assert_eq!(backup.letters as usize, drafts);
        assert_view_is_right(mac, user);
    };
    for _ in 0..2 {
        for (mac, user) in &macs {
            quiet(mac, user);
        }
    }
    let stored = world.server.borrow().stored;
    for (mac, user) in &macs {
        quiet(mac, user);
    }
    assert_eq!(
        world.server.borrow().stored,
        stored,
        "nothing is left to say"
    );

    let expected = macs[0].0.everything();
    let drafts = |mac: &Mac| mac.app(|v| Ok(v.drafts()));
    let expected_drafts = drafts(&macs[0].0);
    for (mac, user) in &mut macs {
        assert_eq!(mac.everything(), expected);
        assert_eq!(drafts(mac), expected_drafts);
        restart(mac, user);
        assert_eq!(drafts(mac), expected_drafts);
        assert_eq!(mac.everything(), expected, "the same after a restart");
    }

    // Usually only one Mac at a time settles a conflict. After the server has lost the vault,
    // two can settle the same one. If they don't agree on whether to believe a date, because
    // a clock is more than 5 minutes off, each text ends up as a copy.
    let settles_twice =
        world.loses_vaults && (macs.iter()).any(|(mac, _)| mac.clock_error.abs() > HOUR / 12);
    let texts = world.texts.borrow();
    let mut kept = HashMap::new();
    for seen in &expected {
        if seen.entry.kind == Kind::Note {
            assert_eq!(seen.body, body(&seen.entry.title));
            // A text is there twice only if its note was deleted when the conflict had
            // been settled in favour of the other text, and then came back.
            if let Some(other) = kept.insert(&seen.entry.title, &seen.entry) {
                let came_back = [other.id, seen.entry.id]
                    .iter()
                    .any(|id| texts.deleted.contains(id));
                let is_copy = [(other, &seen.entry), (&seen.entry, other)]
                    .iter()
                    .any(|(note, copy)| copy.conflict_of == Some(note.id));
                assert!(
                    came_back || (settles_twice && is_copy),
                    "twice: {other:?} {:?}",
                    seen.entry
                );
            }
        }
    }
    for text in &texts.written {
        let is_kept = kept.contains_key(text)
            || expected_drafts.iter().any(|draft| draft.title == *text)
            || texts.done_with.contains(text);
        assert!(is_kept, "lost: {text}");
    }
}

fn restart(mac: &mut Mac, user: &mut RefCell<User>) {
    mac.restart();
    // The editor saved before the app quit, or its text was never in the vault.
    user.get_mut().editor = None;
    user.get_mut().letter = None;
}

#[test]
fn macs_agree_and_lose_nothing() {
    let variable = |name| std::env::var(name).ok()?.parse::<u64>().ok();
    if let Some(seed) = variable("ROLLTOP_SYNC_SEED") {
        return run(seed);
    }
    let time = Duration::from_secs(variable("ROLLTOP_SYNC_SECONDS").unwrap_or(SECONDS));
    let started = Instant::now();
    let since_epoch = SystemTime::now().duration_since(UNIX_EPOCH).unwrap();
    let first_seed = Random(since_epoch.as_nanos() as u64).next() >> 16;
    let next = AtomicU64::new(0);
    let has_failed = AtomicBool::new(false);
    let threads = std::thread::available_parallelism().map_or(1, |n| n.get());
    std::thread::scope(|scope| {
        for _ in 0..threads.min(MAX_THREADS) {
            scope.spawn(|| {
                while started.elapsed() < time && !has_failed.load(Ordering::Relaxed) {
                    let seed = first_seed + next.fetch_add(1, Ordering::Relaxed);
                    if let Err(panic) = catch_unwind(AssertUnwindSafe(|| run(seed))) {
                        has_failed.store(true, Ordering::Relaxed);
                        eprintln!("\nThis failed with ROLLTOP_SYNC_SEED={seed}\n");
                        resume_unwind(panic);
                    }
                }
            });
        }
    });
    println!("{} worlds", next.into_inner());
}
