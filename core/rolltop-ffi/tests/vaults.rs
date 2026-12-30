//! Each account's vault on the server, as the app uses it, against the Worker in `cf dev`:
//! what can be seen of it, what a full or lost one does, and Macs that race. Run it with
//! `scripts/test-server.sh`. `rolltop-sync/tests/` has the rules of syncing.

use std::io::{Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::path::Path;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, Barrier, Mutex};
use std::thread;
use std::time::Duration;

use futures_executor::block_on;
use rolltop_ffi::*;
use rolltop_wire::account::AccountId;
use serde_json::{Value, json};
use tempfile::TempDir;
use uuid::Uuid;

const ADDRESS: &str = "221B Baker Street, London";
const PASSWORD: &str = "correct horse battery staple";

// ---- The server ----

fn variable(name: &str) -> String {
    std::env::var(name).expect("run scripts/test-server.sh")
}

fn server() -> String {
    variable("ROLLTOP_TEST_SERVER")
}

/// Runs SQL with the tools of `cf dev`, and returns the rows.
fn run_sql(path: &str, body: &Value, rows: &str) -> Vec<Vec<Value>> {
    let server = server();
    let mut stream = TcpStream::connect(server.strip_prefix("http://").unwrap()).unwrap();
    let body = body.to_string();
    // HTTP 1.0, so that the answer comes in one piece.
    let request = format!(
        "POST /cdn-cgi/local/explorer/api/{path} HTTP/1.0\r\nHost: localhost\r\n\
         Content-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    );
    stream.write_all(request.as_bytes()).unwrap();
    let mut answer = String::new();
    stream.read_to_string(&mut answer).unwrap();
    let body = answer.split_once("\r\n\r\n").unwrap().1;
    let answer: Value = serde_json::from_str(body).unwrap_or_else(|_| panic!("{answer}"));
    assert_eq!(answer["success"], true, "{answer}");
    serde_json::from_value(answer.pointer(rows).unwrap().clone()).unwrap()
}

fn database_sql(query: &str) -> Vec<Vec<Value>> {
    let path = format!("d1/database/{}/raw", variable("ROLLTOP_TEST_DATABASE"));
    run_sql(&path, &json!({ "sql": query }), "/result/0/results/rows")
}

/// Between a Mac and the server. Keeps all that goes through, and can lose answers. Each has
/// an address of its own, because the server limits what one network can do in an hour, and
/// the tests that use no such network share one.
#[derive(Clone)]
struct Network {
    address: String,
    traffic: Arc<Mutex<Vec<u8>>>,
    answers_to_lose: Arc<AtomicU32>,
}

impl Network {
    fn new() -> Self {
        static NEXT: AtomicU32 = AtomicU32::new(1);
        Self {
            address: format!("172.17.0.{}", NEXT.fetch_add(1, Ordering::Relaxed)),
            traffic: Arc::default(),
            answers_to_lose: Arc::default(),
        }
    }

    /// Returns the address to use instead of the server's.
    fn start(&self) -> String {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let network = self.clone();
        thread::spawn(move || {
            for mac in listener.incoming() {
                let mac = mac.unwrap();
                let server = server();
                let server = TcpStream::connect(server.strip_prefix("http://").unwrap()).unwrap();
                for (from, to, is_answer) in [(&mac, &server, false), (&server, &mac, true)] {
                    let (from, to) = (from.try_clone().unwrap(), to.try_clone().unwrap());
                    let network = network.clone();
                    thread::spawn(move || network.pass_on(from, to, is_answer));
                }
            }
        });
        url
    }

    fn pass_on(&self, mut from: TcpStream, mut to: TcpStream, is_answer: bool) {
        let mut buffer = [0; 65536];
        while let Ok(length @ 1..) = from.read(&mut buffer) {
            let take = |left: u32| left.checked_sub(1);
            let is_lost = is_answer
                && (self.answers_to_lose)
                    .fetch_update(Ordering::SeqCst, Ordering::SeqCst, take)
                    .is_ok();
            if is_lost {
                let _ = from.shutdown(Shutdown::Both);
                break;
            }
            self.traffic
                .lock()
                .unwrap()
                .extend_from_slice(&buffer[..length]);
            let mut bytes = buffer[..length].to_vec();
            // The Mac waits for each answer, so a request starts a new read.
            let is_request = [&b"GET "[..], b"POST ", b"PUT ", b"DELETE "]
                .iter()
                .any(|method| bytes.starts_with(method));
            if !is_answer && is_request {
                let line = bytes.windows(2).position(|pair| pair == b"\r\n").unwrap();
                let header = format!("\r\nCF-Connecting-IP: {}", self.address);
                bytes.splice(line..line, header.into_bytes());
            }
            if to.write_all(&bytes).is_err() {
                break;
            }
        }
        let _ = to.shutdown(Shutdown::Both);
    }
}

// ---- The Macs ----

struct Observer;

impl SyncObserver for Observer {
    fn vault_changed(&self, _: VaultChanges) {}
    fn should_stop(&self) -> bool {
        false
    }
}

/// The app on one Mac.
struct Mac {
    client: Arc<AccountClient>,
    session: AccountSession,
    vault: Arc<Vault>,
    letters: Arc<Letters>,
    _dir: TempDir,
}

impl Mac {
    fn new(client: Arc<AccountClient>, session: AccountSession, key: Vec<u8>) -> Self {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("vault").to_string_lossy().into_owned();
        let vault = Vault::open(path, key, None).unwrap();
        let letters = Letters::new(client.clone(), vault.clone(), session.clone()).unwrap();
        Self {
            client,
            session,
            vault,
            letters,
            _dir: dir,
        }
    }

    fn signed_up(name: &str, key: [u8; 32], server: String) -> Self {
        let client = AccountClient::with_server(server).unwrap();
        let pending =
            client.prepare_sign_up(name.into(), ADDRESS.into(), PASSWORD.into(), key.to_vec());
        let session = block_on(block_on(pending).unwrap().finish()).unwrap();
        Self::new(client, session, key.to_vec())
    }

    fn signed_in(name: &str, server: String) -> Self {
        let client = AccountClient::with_server(server).unwrap();
        let signed_in = client.sign_in(name.into(), ADDRESS.into(), PASSWORD.into());
        let signed_in = block_on(signed_in).unwrap();
        Self::new(client, signed_in.session, signed_in.vault_key)
    }

    fn try_sync(&self) -> Result<SyncReport, SyncError> {
        let sync = (self.client).sync(self.vault.clone(), self.session.clone(), Arc::new(Observer));
        block_on(sync)
    }

    #[track_caller]
    fn sync(&self) -> SyncReport {
        let report = self.try_sync().unwrap();
        assert_eq!((report.status.waiting, report.status.unreadable), (0, 0));
        report
    }

    #[track_caller]
    fn exchange(&self) {
        let report = block_on(self.letters.clone().exchange(Arc::new(Observer)));
        assert_eq!(report.error, None);
    }

    #[track_caller]
    fn write_letter(&self, to: &str, title: &str, body: &str) {
        let to = LetterRecipient::Person {
            name: to.into(),
            address: ADDRESS.into(),
        };
        self.letters.write(to, title.into(), body.into()).unwrap();
        self.exchange();
        assert_eq!(self.letters.outbox().unwrap().letters, []);
    }

    fn note(&self, title: &str, body: &str) -> Uuid {
        let note = self.vault.create_note(None, title.into(), body.into());
        note.unwrap().id
    }

    /// Replaces a note's text, whatever it is.
    fn edit(&self, note: Uuid, title: &str, body: &str) {
        let saved = (self.vault).save_note(note, self.body(note), title.into(), body.into());
        assert_eq!(saved.unwrap().conflict_copy, None);
    }

    fn body(&self, note: Uuid) -> String {
        self.vault.note(note).unwrap().body
    }

    /// The titles and texts of all notes, sorted.
    fn notes(&self) -> Vec<(String, String)> {
        let notes = self.vault.recent_notes(u32::MAX).into_iter();
        let mut notes: Vec<_> = notes.map(|note| (note.title, self.body(note.id))).collect();
        notes.sort();
        notes
    }

    fn inbox(&self) -> Vec<String> {
        let letters = self.vault.letters(LetterMailbox::Inbox).unwrap();
        letters.into_iter().map(|letter| letter.title).collect()
    }

    /// Runs SQL in the account's vault on the server.
    fn server_vault(&self, query: &str) -> Vec<Vec<Value>> {
        let body = json!({
            "durable_object_name": self.session.account_id,
            "queries": [{ "sql": query }],
        });
        let path = "workers/durable_objects/namespaces/rolltop-Vault/query";
        run_sql(path, &body, "/result/0/rows")
    }

    /// Checks that the server's sums are right, and what they say.
    #[track_caller]
    fn assert_used(&self, report: &SyncReport) {
        let sums = "SELECT used, (SELECT sum(size) FROM records), last_seq,
                      (SELECT max(seq) FROM records) FROM vault";
        let sums = self.server_vault(sums).remove(0);
        assert_eq!((&sums[0], &sums[2]), (&sums[1], &sums[3]));
        let used = report.storage.as_ref().unwrap().used;
        assert_eq!(sums[0], json!(used));
    }

    /// Makes the account as old as if it had signed up that long ago.
    fn make_older(&self, days: u32) {
        let id = AccountId::from_text(&self.session.account_id).unwrap();
        let id: String = id.as_bytes().iter().map(|b| format!("{b:02X}")).collect();
        database_sql(&format!(
            "UPDATE accounts SET created_at = created_at - {days} * 86400 WHERE hex(id) = '{id}'"
        ));
    }
}

// ---- Looking for text ----

/// All files in a folder, one after the other.
fn files(folder: &Path) -> Vec<u8> {
    let mut contents = Vec::new();
    for entry in std::fs::read_dir(folder).unwrap() {
        let path = entry.unwrap().path();
        if path.is_dir() {
            contents.extend(files(&path));
        } else {
            contents.extend(std::fs::read(&path).unwrap_or_default());
        }
    }
    contents
}

/// Which of the needles are in there. Goes through it only once, because the server's files
/// also have what other tests stored.
fn found<'a>(haystack: &[u8], needles: &'a [Vec<u8>]) -> Vec<&'a [u8]> {
    let start = |bytes: &[u8]| usize::from(bytes[0]) << 8 | usize::from(bytes[1]);
    let mut by_start = vec![vec![]; 1 << 16];
    for needle in needles {
        by_start[start(needle)].push(needle.as_slice());
    }
    let mut found = Vec::new();
    for at in 0..haystack.len().saturating_sub(1) {
        for needle in &by_start[start(&haystack[at..])] {
            if haystack[at..].starts_with(needle) {
                found.push(*needle);
            }
        }
    }
    found
}

fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    !found(haystack, &[needle.to_vec()]).is_empty()
}

fn base64(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut text = String::new();
    // Without the last bytes, if they don't fill a group.
    for group in bytes.chunks_exact(3) {
        let group = u32::from_be_bytes([0, group[0], group[1], group[2]]);
        text.extend(
            (0..4)
                .rev()
                .map(|n| DIGITS[(group >> (6 * n)) as usize % 64] as char),
        );
    }
    text
}

/// The ways in which these bytes could be written: as they are, in hex, and in base64 from
/// any position.
fn forms(bytes: &[u8]) -> Vec<Vec<u8>> {
    let hex: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
    let mut forms = vec![
        bytes.to_vec(),
        hex.to_uppercase().into_bytes(),
        hex.into_bytes(),
    ];
    for start in 0..3 {
        let url_safe = base64(&bytes[start..]);
        forms.push(url_safe.replace('-', "+").replace('_', "/").into_bytes());
        forms.push(url_safe.into_bytes());
    }
    forms
}

// ---- Tests ----

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn nothing_written_can_be_read_outside_the_macs() {
    let network = Network::new();
    let url = network.start();
    let key = *b"the vault key, which is a secret";
    let (ada_name, ben_name) = ("Zerafina Quillfeather", "Bartholomew Inkpenner");
    let ada = Mac::signed_up(ada_name, key, url.clone());
    let ben = Mac::signed_up(ben_name, [2; 32], url.clone());
    ada.exchange();
    ben.exchange();

    let folder = ada
        .vault
        .create_folder(None, "folder-marker-wisteria".into())
        .unwrap();
    let inner = ada
        .vault
        .create_folder(Some(folder.id), "inner-marker-larkspur".into())
        .unwrap();
    let note = ada
        .vault
        .create_note(
            Some(inner.id),
            "title-marker-foxglove".into(),
            "body-marker-hollyhock".into(),
        )
        .unwrap();
    let doomed = ada.note("deleted-marker-snapdragon", "gone-marker-marigold");
    ada.sync();
    ada.vault.delete(doomed).unwrap();
    ada.write_letter(ben_name, "sent-marker-camellia", "letter-marker-gardenia");
    ben.exchange();
    ben.write_letter(
        ada_name,
        "answer-marker-hyacinth",
        "reply-marker-delphinium",
    );
    ada.exchange();
    ada.sync();
    ben.sync();

    // Another Mac gets all of it back.
    let ada2 = Mac::signed_in(ada_name, url);
    ada2.exchange();
    ada2.sync();
    assert_eq!(ada2.body(note.id), "body-marker-hollyhock");
    let place = ada2.vault.note(note.id).unwrap().parent_id;
    assert_eq!(place, Some(inner.id));
    let entries = |mac: &Mac| {
        let mut entries = mac.vault.entries().unwrap();
        entries.sort_by_key(|entry| entry.id);
        entries
    };
    assert_eq!(entries(&ada2), entries(&ada));
    assert_eq!(ada2.inbox(), ["answer-marker-hyacinth"]);
    let sent = ada2.vault.letters(LetterMailbox::Sent).unwrap();
    assert_eq!(sent[0].title, "sent-marker-camellia");
    assert_eq!(ada2.vault.contacts().unwrap()[0].name, ben_name);

    // `cf dev` writes its log a little later.
    thread::sleep(Duration::from_millis(500));
    let traffic = network.traffic.lock().unwrap().clone();
    let storage = files(Path::new(&variable("ROLLTOP_TEST_STORAGE")));
    let log = std::fs::read(variable("ROLLTOP_TEST_LOG")).unwrap();
    // This looks in the right places: the ciphertext is there.
    let sealed = ada.server_vault("SELECT hex(ciphertext) FROM records ORDER BY seq LIMIT 1");
    let sealed = sealed[0][0].as_str().unwrap();
    let sealed: Vec<u8> = (0..60)
        .step_by(2)
        .map(|at| u8::from_str_radix(&sealed[at..at + 2], 16).unwrap())
        .collect();
    assert!(contains(&storage, &sealed));
    assert!(contains(&traffic, base64(&sealed).as_bytes()));
    assert!(contains(&log, b"/vault/push"));

    let mut secrets: Vec<&[u8]> = vec![&key, ada_name.as_bytes(), ben_name.as_bytes()];
    // Each marker without its first word, so that nothing depends on how it is split up.
    secrets.extend([
        &b"marker-wisteria"[..],
        b"marker-larkspur",
        b"marker-foxglove",
        b"marker-hollyhock",
        b"marker-snapdragon",
        b"marker-marigold",
        b"marker-camellia",
        b"marker-gardenia",
        b"marker-hyacinth",
        b"marker-delphinium",
    ]);
    secrets.extend([ADDRESS.as_bytes(), PASSWORD.as_bytes()]);
    let forms: Vec<_> = secrets.into_iter().flat_map(forms).collect();
    for (place, contents) in [("traffic", &traffic), ("storage", &storage), ("log", &log)] {
        let found = found(contents, &forms);
        let found: Vec<_> = found.into_iter().map(String::from_utf8_lossy).collect();
        assert!(found.is_empty(), "in the {place}: {found:?}");
    }
    assert!(!contains(&log, base64(&sealed).as_bytes()));
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_record_that_the_server_changed_is_not_accepted() {
    let url = Network::new().start();
    let ada = Mac::signed_up("Vaults Tampered", [1; 32], server());
    let ada2 = Mac::signed_in("Vaults Tampered", url.clone());
    let note = ada.note("one", "the right text");
    ada.sync();
    ada2.sync();
    ada.note("two", "another text");
    ada.edit(note, "one", "a new text");
    ada.sync();

    // One bit of the last byte, which is part of the tag.
    let last = "SELECT hex(ciphertext), seq FROM records ORDER BY seq DESC LIMIT 1";
    let row = ada.server_vault(last).remove(0);
    let (sealed, seq) = (row[0].as_str().unwrap(), &row[1]);
    let (start, end) = sealed.split_at(sealed.len() - 2);
    let changed = u8::from_str_radix(end, 16).unwrap() ^ 1;
    let store = |sealed: &str| {
        ada.server_vault(&format!(
            "UPDATE records SET ciphertext = X'{sealed}' WHERE seq = {seq}"
        ))
    };
    store(&format!("{start}{changed:02X}"));
    let report = ada2.try_sync().unwrap();
    assert_eq!(report.status.unreadable, 1);
    // One of the two has the new state, and the other one stays as it was.
    let has_new_text = ada2.body(note) == "a new text";
    let has_new_note = ada2.notes().len() == 2;
    assert!(has_new_text != has_new_note, "{:?}", ada2.notes());
    assert!(has_new_text || ada2.body(note) == "the right text");

    // Nor is another account's record, under the same id.
    let eve = Mac::signed_up("Vaults Eve", [9; 32], server());
    eve.note("one", "forged");
    eve.sync();
    let forged = eve.server_vault("SELECT hex(ciphertext) FROM records");
    store(forged[0][0].as_str().unwrap());
    let ada3 = Mac::signed_in("Vaults Tampered", url.clone());
    assert_eq!(ada3.try_sync().unwrap().status.unreadable, 1);
    assert_eq!(ada3.notes().len(), 1);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_full_vault_is_only_its_owners_problem() {
    let url = Network::new().start();
    let ada = Mac::signed_up("Vaults Ada", [1; 32], server());
    let ben = Mac::signed_up("Vaults Ben", [2; 32], server());
    let cleo = Mac::signed_up("Vaults Cleo", [3; 32], server());
    for mac in [&ada, &ben, &cleo] {
        mac.exchange();
    }
    let long = "a line of text\n".repeat(20_000);
    let notes: Vec<_> = (0..9).map(|n| ada.note(&format!("{n}"), &long)).collect();
    let report = ada.try_sync().unwrap();
    assert!(report.is_storage_full);
    assert_eq!(report.status.waiting, 3);
    assert!(!report.storage.as_ref().unwrap().server_is_full);
    ada.assert_used(&report);

    // The others go on, and can write to each other and to Ada.
    let bens = ben.note("Ben's", "text");
    ben.sync();
    cleo.sync();
    ben.write_letter("Vaults Cleo", "To Cleo", "text");
    cleo.exchange();
    cleo.write_letter("Vaults Ben", "To Ben", "text");
    cleo.write_letter("Vaults Ada", "To Ada", "text");
    ben.exchange();
    ada.exchange();
    assert_eq!(cleo.inbox(), ["To Cleo"]);
    assert_eq!(ben.inbox(), ["To Ben"]);
    assert_eq!(ada.inbox(), ["To Ada"]);
    ben.sync();
    cleo.sync();

    // Ada can read all that is there, make notes shorter and delete, and then the rest fits.
    let ada2 = Mac::signed_in("Vaults Ada", url.clone());
    ada2.sync();
    assert_eq!(ada2.notes().len(), 6);
    let stored = ada2.vault.recent_notes(u32::MAX);
    let (short, deleted) = (stored[0].id, &stored[1..4]);
    ada2.edit(short, &stored[0].title, "short");
    for note in deleted {
        ada2.vault.delete(note.id).unwrap();
    }
    ada2.sync();
    let report = ada.sync();
    assert!(!report.is_storage_full);
    ada.assert_used(&report);
    ada2.sync();
    assert_eq!(ada.notes(), ada2.notes());
    assert_eq!(ada.notes().len(), notes.len() - deleted.len());
    assert_eq!(ada.body(short), "short");
    assert_eq!(ben.body(bens), "text");
}

/// Two Macs send at the same moment, over a connection that loses answers.
#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn racing_macs_agree() {
    let networks = [Network::new(), Network::new()];
    let [url, url2] = networks.each_ref().map(Network::start);
    let a = Mac::signed_up("Vaults Race", [1; 32], url);
    let b = Mac::signed_in("Vaults Race", url2);
    let note = a.note("note", "0");
    a.sync();
    b.sync();
    // How many texts are there is known: a conflict copy for each round.
    let rounds = 8;
    for round in 1..=rounds {
        let barrier = Barrier::new(2);
        thread::scope(|scope| {
            for (mac, name, network) in [(&a, "a", &networks[0]), (&b, "b", &networks[1])] {
                let barrier = &barrier;
                scope.spawn(move || {
                    mac.edit(note, "note", &format!("{round} {name}"));
                    network.answers_to_lose.store(round % 3, Ordering::SeqCst);
                    barrier.wait();
                    while let Err(error) = mac.try_sync() {
                        assert!(matches!(error, SyncError::Offline { .. }), "{error:?}");
                    }
                });
            }
        });
        for mac in [&a, &b, &a] {
            mac.sync();
        }
        assert_eq!(a.notes(), b.notes());
        // The winner's text is in the note, and the other one in a copy.
        let texts: Vec<_> = a.notes().into_iter().map(|(_, body)| body).collect();
        assert_eq!(texts.len(), 1 + round as usize, "{texts:?}");
        for name in ["a", "b"] {
            assert!(texts.contains(&format!("{round} {name}")), "{texts:?}");
        }
    }
    let used = [a.sync(), b.sync()];
    a.assert_used(&used[0]);
    assert_eq!(
        used[0].storage.as_ref().unwrap().used,
        used[1].storage.as_ref().unwrap().used
    );
    let count = a.server_vault("SELECT count(*) FROM records");
    assert_eq!(count, [[json!(1 + rounds)]]);
}

/// The server's vault is another one now, as after the move from D1. Both Macs still have a
/// cursor for the old one.
#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_new_server_vault_gets_everything_from_two_macs() {
    let url = Network::new().start();
    let a = Mac::signed_up("Vaults Lost", [1; 32], server());
    let b = Mac::signed_in("Vaults Lost", url.clone());
    a.make_older(98);
    let folder = a.vault.create_folder(None, "Work".into()).unwrap().id;
    let inner = a
        .vault
        .create_note(Some(folder), "inner".into(), "x".into());
    let inner = inner.unwrap().id;
    for n in 0..150 {
        a.note(&format!("{n:03}"), &format!("text {n}"));
    }
    let deleted = a.note("deleted", "x");
    a.sync();
    b.sync();
    b.vault.delete(deleted).unwrap();
    b.sync();
    a.sync();
    let before = a.notes();
    assert_eq!((&before, before.len()), (&b.notes(), 151));

    a.server_vault("DELETE FROM records");
    a.server_vault("UPDATE vault SET id = randomblob(16), last_seq = 0, used = 0");
    // Not only what was there: each Mac also has something that no server knew.
    let new_a = a.note("new a", "x");
    let new_b = b.note("new b", "x");
    let number = |query: &str| a.server_vault(query)[0][0].as_u64().unwrap();
    // The first Mac puts back all that it has, and the second one adds what it had alone.
    a.sync();
    let put_back = number("SELECT count(*) FROM records WHERE deleted = 0");
    assert_eq!(put_back, a.vault.entries().unwrap().len() as u64);
    b.sync();
    let all = number("SELECT count(*) FROM records WHERE deleted = 0");
    assert_eq!(all, put_back + 1);
    // They do that only once.
    let last = number("SELECT last_seq FROM vault");
    for mac in [&a, &b] {
        mac.sync();
    }
    assert_eq!(number("SELECT last_seq FROM vault"), last);
    assert_eq!(a.notes(), b.notes());
    assert_eq!(a.notes().len(), before.len() + 2);
    assert!(before.iter().all(|note| a.notes().contains(note)));
    assert_eq!((a.body(new_b), b.body(new_a)), ("x".into(), "x".into()));
    assert_eq!(b.vault.note(inner).unwrap().parent_id, Some(folder));
    assert!(b.vault.note(deleted).is_err());
    // A new Mac gets the same.
    let c = Mac::signed_in("Vaults Lost", url.clone());
    a.assert_used(&c.sync());
    assert_eq!(c.notes(), a.notes());
}
