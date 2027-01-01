//! The real client and Worker, with a connection that loses requests and answers.

mod common;

use std::cell::{Cell, RefCell};
use std::collections::HashSet;
use std::sync::RwLock;

use common::{Fault, Mac, Time, syncing};
use rolltop_client::{Client, Error as ClientError, NewPassword, Password, Result, SignedInServer};
use rolltop_crypto::AccountMasterKey;
use rolltop_crypto::letter::{LetterContext, LetterKey, body_hash, open_letter};
use rolltop_letters::{Letters, Report, Server, To};
use rolltop_vault::VaultKey;
use rolltop_vault::mail::Mailbox;
use rolltop_wire::account::{AccountId, Session};
use rolltop_wire::letters::*;
use rolltop_wire::{Address, Identity, Name};
use serde_json::{Value, json};

const ADDRESS: &str = "123 Shady Lane";
const PASSWORD: &str = "a test password";

/// Loses one request, or its answer.
struct Flaky<'a> {
    server: SignedInServer<'a>,
    fault: Cell<Option<(u32, Fault)>>,
    /// The letters that went out.
    sent: RefCell<Vec<SendRequest>>,
}

impl Flaky<'_> {
    fn through<T>(&self, request: impl FnOnce(&SignedInServer<'_>) -> Result<T>) -> Result<T> {
        let lost = Err(ClientError::Connection(
            "the test cut the connection".into(),
        ));
        match self.fault.take() {
            Some((0, Fault::Lost)) => lost,
            Some((0, Fault::AnswerLost)) => {
                request(&self.server)?;
                lost
            }
            Some((left, fault)) => {
                self.fault.set(Some((left - 1, fault)));
                request(&self.server)
            }
            None => request(&self.server),
        }
    }
}

impl Server for Flaky<'_> {
    fn register_device(&self, r: &RegisterDeviceRequest) -> Result<RegisterDeviceResponse> {
        self.through(|server| server.register_device(r))
    }
    fn publish_devices(&self, r: &PublishDevicesRequest) -> Result<PublishDevicesResponse> {
        self.through(|server| server.publish_devices(r))
    }
    fn upload_prekeys(&self, r: &UploadPrekeysRequest) -> Result<UploadPrekeysResponse> {
        self.through(|server| server.upload_prekeys(r))
    }
    fn find_recipient(&self, r: &FindRecipientRequest) -> Result<FindRecipientResponse> {
        self.through(|server| server.find_recipient(r))
    }
    fn devices(&self, r: &DevicesRequest) -> Result<DevicesResponse> {
        self.through(|server| server.devices(r))
    }
    fn bundles(&self, r: &BundlesRequest) -> Result<BundlesResponse> {
        self.through(|server| server.bundles(r))
    }
    fn send(&self, r: &SendRequest) -> Result<SendResponse> {
        self.sent.borrow_mut().push(r.clone());
        self.through(|server| server.send(r))
    }
    fn receive(&self, r: &ReceiveRequest) -> Result<ReceiveResponse> {
        self.through(|server| server.receive(r))
    }
    fn acknowledge(&self, r: &AcknowledgeRequest) -> Result<AcknowledgeResponse> {
        self.through(|server| server.acknowledge(r))
    }
}

fn identity(name: &str) -> Identity {
    Identity::of(&Name::new(name).unwrap(), &Address::new(ADDRESS).unwrap())
}

/// Held for writing by [`reset_limits`], and for reading by whoever would be disturbed by it.
static LIMITS: RwLock<()> = RwLock::new(());

fn sign_up(client: &Client, name: &str) -> (Session, AccountMasterKey) {
    let _limits = LIMITS.read().unwrap();
    let vault_key = VaultKey::from_bytes(syncing::KEY);
    let password = NewPassword::new(PASSWORD).unwrap();
    let pending = client
        .prepare_sign_up(identity(name), password, &vault_key)
        .unwrap();
    let session = pending.finish(client).unwrap();
    (session, pending.master_key().clone())
}

/// One person's Mac.
struct Desk<'a> {
    mac: Mac,
    letters: Letters,
    server: Flaky<'a>,
    key: &'a AccountMasterKey,
}

impl<'a> Desk<'a> {
    fn new(
        client: &'a Client,
        name: &str,
        session: &'a Session,
        key: &'a AccountMasterKey,
        seed: u64,
    ) -> Self {
        Self {
            mac: Mac::new(&Time::new(), seed),
            letters: Letters::new(
                session.account_id.clone(),
                identity(name),
                name.into(),
                Some(ADDRESS.into()),
            ),
            server: Flaky {
                server: SignedInServer { client, session },
                fault: Cell::default(),
                sent: RefCell::default(),
            },
            key,
        }
    }

    /// Exchanges letters as after opening the app, so it looks at everything that waits.
    fn exchange_anew(&self, name: &str) -> Report {
        let account = self.server.server.session.account_id.clone();
        let letters = Letters::new(account, identity(name), name.into(), Some(ADDRESS.into()));
        let (report, result) = letters.exchange(&self.mac, &self.server, Some(self.key));
        result.unwrap();
        report
    }

    fn sync(&self) {
        let server = &self.server.server;
        rolltop_sync::sync(&self.mac, server, &server.session.account_id, |_| {}).unwrap();
    }

    fn exchange(&self) -> bool {
        let (_, result) = (self.letters).exchange(&self.mac, &self.server, Some(self.key));
        result.is_ok()
    }

    fn titles(&self, mailbox: Mailbox) -> Vec<String> {
        let letters = self.mac.app(|vault| Ok(vault.letters(mailbox)));
        let mut titles: Vec<_> = letters.into_iter().map(|letter| letter.title).collect();
        titles.sort();
        titles
    }
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn letters_arrive_once_over_a_bad_connection() {
    reset_limits();
    let client = Client::new(&std::env::var("ROLLTOP_TEST_SERVER").unwrap()).unwrap();
    let (ada, ben) = ("Flaky Ada", "Flaky Ben");
    let (ada_session, ada_key) = sign_up(&client, ada);
    let (ben_session, ben_key) = sign_up(&client, ben);
    let second = client.sign_in(&identity(ben), &Password::new(PASSWORD));
    let second = second.unwrap();
    let a = Desk::new(&client, ada, &ada_session, &ada_key, 1);
    let b1 = Desk::new(&client, ben, &ben_session, &ben_key, 2);
    let b2 = Desk::new(&client, ben, &second.session, &second.master_key, 3);

    // Turning on letters is several requests, too.
    for fault in [Fault::Lost, Fault::AnswerLost] {
        for desk in [&a, &b1, &b2] {
            for step in 0.. {
                desk.server.fault.set(Some((step, fault)));
                if desk.exchange() {
                    break;
                }
            }
            desk.server.fault.take();
        }
    }

    let mut expected = Vec::new();
    for fault in [Fault::Lost, Fault::AnswerLost] {
        for step in 0.. {
            let title = format!("{fault:?} {step:02}");
            let to = match a.mac.app(|vault| Ok(vault.contacts())).first() {
                Some(contact) => To::Contact(contact.id),
                None => To::Person {
                    name: ben.into(),
                    address: ADDRESS.into(),
                },
            };
            a.letters.write(&a.mac, &to, &title, "text").unwrap();
            expected.push(title);
            expected.sort();
            let mut is_over = true;
            for desk in [&a, &b1, &b2] {
                desk.server.fault.set(Some((step, fault)));
                is_over &= desk.exchange();
                desk.server.fault.take();
            }
            for desk in [&a, &b1, &b2] {
                assert!(desk.exchange());
            }
            assert_eq!(a.titles(Mailbox::Sent), expected);
            assert_eq!(a.letters.outbox(&a.mac).unwrap().letters, []);
            for desk in [&b1, &b2] {
                assert_eq!(desk.titles(Mailbox::Inbox), expected);
            }
            if is_over {
                break;
            }
        }
    }
    assert!(expected.len() >= 6, "{expected:?}");
}

/// Asks the tool of `cf dev` that shows what the local server stores.
fn explore(path: &str, query: Option<Value>) -> Value {
    let server = std::env::var("ROLLTOP_TEST_SERVER").unwrap();
    let url = format!("{server}/cdn-cgi/local/explorer/api/{path}");
    let answer = match query {
        Some(query) => ureq::post(&url)
            .header("Content-Type", "application/json")
            .send(query.to_string()),
        None => ureq::get(&url).call(),
    };
    let mut answer = answer.unwrap();
    let text = answer.body_mut().with_config().limit(1 << 30);
    serde_json::from_str(&text.read_to_string().unwrap()).unwrap()
}

/// Runs SQL in an account's mailbox and returns the rows.
fn mailbox(account: &AccountId, sql: &str) -> Vec<Vec<Value>> {
    let namespaces = "workers/durable_objects/namespaces";
    let found = explore(namespaces, None);
    let namespace = found["result"][0]["id"].as_str().unwrap();
    let query = json!({ "durable_object_name": account.to_text(), "queries": [{ "sql": sql }] });
    let answer = explore(&format!("{namespaces}/{namespace}/query"), Some(query));
    serde_json::from_value(answer["result"][0]["rows"].clone()).unwrap()
}

/// Forgets how often this address has signed in, which all test programs on this server share.
/// The same table says which sign-ups have begun, so this waits until none is under way.
fn reset_limits() {
    let _limits = LIMITS.write().unwrap();
    let database = std::env::var("ROLLTOP_TEST_DATABASE").unwrap();
    let query = json!({ "sql": "DELETE FROM rate_limits" });
    let answer = explore(&format!("d1/database/{database}/raw"), Some(query));
    assert_eq!(answer["success"], true, "{answer}");
}

fn unhex(text: &Value) -> Vec<u8> {
    let digits = text.as_str().unwrap().as_bytes().chunks(2);
    digits
        .map(|two| u8::from_str_radix(std::str::from_utf8(two).unwrap(), 16).unwrap())
        .collect()
}

fn contains(bytes: &[u8], what: &str) -> bool {
    bytes.windows(what.len()).any(|w| w == what.as_bytes())
}

/// Whether any 32 bytes in a row in `bytes` are the key of a body.
fn has_key_of(bytes: &[u8], request: &SendRequest, from: &AccountId) -> bool {
    let context = LetterContext {
        id: request.letter_id.as_bytes(),
        from: from.as_bytes(),
        to: request.to.as_bytes(),
    };
    bytes.windows(32).any(|window| {
        let key = LetterKey::from_bytes(window.try_into().unwrap());
        open_letter(&key, context, request.body.as_bytes()).is_ok()
    })
}

/// What a letter to 1, 2 and 8 Macs costs, and what the server gets to see of it. Prints the
/// sizes; the documentation of the crate has them.
#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_letter_is_uploaded_and_stored_once_for_all_macs() {
    let client = Client::new(&std::env::var("ROLLTOP_TEST_SERVER").unwrap()).unwrap();
    reset_limits();
    let ada = "Sealed Ada";
    let (ada_session, ada_key) = sign_up(&client, ada);
    let a = Desk::new(&client, ada, &ada_session, &ada_key, 1);
    let from = &ada_session.account_id;
    let mut sizes = Vec::new();
    let mut sent = Vec::new();
    for macs in [1, 2, 8] {
        let ben = format!("Sealed Ben {}", "x".repeat(macs));
        let mut sessions = vec![sign_up(&client, &ben)];
        for _ in 1..macs {
            let signed_in = client.sign_in(&identity(&ben), &Password::new(PASSWORD));
            let signed_in = signed_in.unwrap();
            sessions.push((signed_in.session, signed_in.master_key));
        }
        let desks: Vec<_> = (100..)
            .zip(&sessions)
            .map(|(seed, (session, key))| Desk::new(&client, &ben, session, key, seed))
            .collect();
        assert!(desks.iter().all(Desk::exchange));
        let to = To::Person {
            name: ben.clone(),
            address: ADDRESS.into(),
        };
        let account = &sessions[0].0.account_id;
        let count = |table: &str| {
            let rows = mailbox(account, &format!("SELECT count(*) FROM {table}"));
            rows[0][0].as_u64().unwrap() as usize
        };

        // With the title. The second is the longest that a note can be.
        for (title, len) in [("Tiny plaintext", 500), ("Huge plaintext", 1 << 20)] {
            let title = format!("{title} to {macs}");
            let text = "Dear Ben, ".repeat(len / 10 + 1)[title.len()..len].to_owned();
            a.letters.write(&a.mac, &to, &title, &text).unwrap();
            assert!(a.exchange());
            sent.push(title.clone());
            let request = a.server.sent.take().remove(0);

            // One body, and an envelope for each Mac.
            let upload = serde_json::to_string(&request).unwrap();
            assert_eq!(request.keys.len(), macs);
            let bodies = mailbox(account, "SELECT hex(ciphertext) FROM bodies");
            assert_eq!(bodies.len(), 1);
            let body = unhex(&bodies[0][0]);
            assert!(body == request.body.as_bytes());
            let envelopes = mailbox(account, "SELECT hex(ciphertext) FROM envelopes");
            let envelopes: HashSet<_> = envelopes.iter().map(|row| unhex(&row[0])).collect();
            assert_eq!(envelopes.len(), macs, "all different");
            let stored = body.len() + envelopes.iter().map(Vec::len).sum::<usize>();
            sizes.push((macs, len, upload.len(), stored));

            // Nothing in either says what is in the letter, or opens it. The zeros are the padding.
            for secret in [&*title, "Dear Ben", ada, "plaintext"] {
                assert!(!contains(upload.as_bytes(), secret));
            }
            for public in envelopes.iter().chain([&body]) {
                for secret in ["Dear Ben", "plaintext", "\0\0\0\0\0\0\0\0"] {
                    assert!(!contains(public, secret));
                }
                assert!(len > 500 || !has_key_of(public, &request, from));
            }
            // Not even the hash of the body, which is in the encrypted part.
            let hash = body_hash(&body);
            for envelope in &envelopes {
                assert!(!envelope.windows(32).any(|window| window == hash));
            }

            // Each Mac gets the same letter, and only the last one takes the body away.
            for (i, desk) in desks.iter().enumerate() {
                assert_eq!((count("bodies"), count("envelopes")), (1, macs - i));
                assert!(desk.exchange());
                let letters = desk.mac.app(|vault| {
                    let entries = vault.letters(Mailbox::Inbox).into_iter();
                    entries.map(|entry| vault.letter(entry.id)).collect()
                });
                let letters: Vec<_> = letters;
                let letter = letters.iter().find(|l| l.entry.title == title).unwrap();
                assert!(letter.body == text && letter.entry.name == ada);
            }
            assert_eq!((count("bodies"), count("envelopes")), (0, 0));
        }
        // They sync as one letter.
        for desk in desks.iter().chain(&desks) {
            desk.sync();
            assert_eq!(desk.titles(Mailbox::Inbox).len(), 2);
        }
    }
    sent.sort();
    assert_eq!(a.titles(Mailbox::Sent), sent);

    println!("Macs, text, uploaded, stored:");
    for (macs, len, upload, stored) in &sizes {
        println!("{macs} {len:>9} {upload:>9} {stored:>9}");
    }
    // Only the envelopes grow, by less than 3 KB for each Mac.
    for len in [500, 1 << 20] {
        let of: Vec<_> = sizes.iter().filter(|size| size.1 == len).collect();
        let (one, eight) = (of[0], of[2]);
        assert!(eight.2 - one.2 < 7 * 3000 && eight.3 - one.3 < 7 * 2500);
    }
    // The server's log has requests, and nothing of what is in them.
    let log = std::fs::read(std::env::var("ROLLTOP_TEST_LOG").unwrap()).unwrap();
    assert!(contains(&log, "/letters/send"));
    for secret in ["Dear Ben", "Sealed", "plaintext"] {
        assert!(!contains(&log, secret), "{secret}");
    }
}

/// The real Worker's storage, changed by whoever runs it.
#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_server_that_swaps_parts_of_letters_is_noticed() {
    reset_limits();
    let client = Client::new(&std::env::var("ROLLTOP_TEST_SERVER").unwrap()).unwrap();
    let (ada, ben) = ("Swapped Ada", "Swapped Ben");
    let (ada_session, ada_key) = sign_up(&client, ada);
    let (ben_session, ben_key) = sign_up(&client, ben);
    let a = Desk::new(&client, ada, &ada_session, &ada_key, 1);
    let b = Desk::new(&client, ben, &ben_session, &ben_key, 2);
    assert!(b.exchange());
    let to = To::Person {
        name: ben.into(),
        address: ADDRESS.into(),
    };
    for title in ["One", "Two", "Three"] {
        a.letters.write(&a.mac, &to, title, "text").unwrap();
        assert!(a.exchange());
    }
    let account = &ben_session.account_id;
    let ciphertexts = |table: &str| {
        let sql = format!("SELECT hex(ciphertext) FROM {table} ORDER BY id");
        mailbox(account, &sql)
    };
    // Exchanges what a table has of the first two letters. Doing it again undoes it.
    let swap = |table: &str| {
        for (id, row) in [2, 1].into_iter().zip(ciphertexts(table)) {
            let hex = row[0].as_str().unwrap();
            let sql = format!("UPDATE {table} SET ciphertext = x'{hex}' WHERE id = {id}");
            mailbox(account, &sql);
        }
    };

    let before = ciphertexts("bodies");
    swap("bodies");
    let after = ciphertexts("bodies");
    assert!(before[0] == after[1] && before[1] == after[0] && before[2] == after[2]);
    let report = b.exchange_anew(ben);
    assert_eq!((report.unreadable(), report.received.len()), (2, 1));
    assert_eq!(b.titles(Mailbox::Inbox), ["Three"]);
    // Neither was acknowledged.
    assert_eq!(ciphertexts("bodies").len(), 2);

    swap("bodies");
    swap("envelopes");
    let report = b.exchange_anew(ben);
    assert_eq!((report.unverified(), report.received.len()), (2, 0));
    assert_eq!(b.titles(Mailbox::Inbox), ["Three"]);

    swap("envelopes");
    let report = b.exchange_anew(ben);
    assert_eq!((report.unverified(), report.received.len()), (0, 2));
    assert_eq!(b.titles(Mailbox::Inbox), ["One", "Three", "Two"]);
    assert_eq!(ciphertexts("bodies").len(), 0);
}
