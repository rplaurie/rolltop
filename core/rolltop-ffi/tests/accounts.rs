//! The account flows as Swift calls them, against the Worker in `cf dev`. Run them with
//! `scripts/test-server.sh`, which starts the server with a temporary database.

use std::collections::VecDeque;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;

use futures_executor::block_on;
use rolltop_ffi::{AccountClient, AccountError, AccountSession, PendingSignUp, SignedIn, Vault};
use rolltop_wire::account::path;
use rolltop_wire::usage;
use tempfile::TempDir;

const ADDRESS: &str = "12 St James's Square, London";
const PASSWORD: &str = "correct horse battery staple";
const NEW_PASSWORD: &str = "a new password";
/// The key of the notes that were on the Mac before the sign-up.
const VAULT_KEY: [u8; 32] = [7; 32];

fn server() -> String {
    std::env::var("ROLLTOP_TEST_SERVER").expect("run scripts/test-server.sh")
}

/// A name that no other test uses.
fn new_name() -> String {
    static NEXT: AtomicU32 = AtomicU32::new(0);
    format!("Client Test {}", NEXT.fetch_add(1, Ordering::Relaxed))
}

/// The app on one Mac, with the error type's calls made short.
struct App(Arc<AccountClient>);

impl App {
    /// With a good connection.
    fn new() -> Self {
        Proxy::new(&[]).app()
    }

    fn at(url: String) -> Self {
        Self(AccountClient::with_server(url).unwrap())
    }

    fn prepare(&self, name: &str, password: &str) -> Result<Arc<PendingSignUp>, AccountError> {
        let key = VAULT_KEY.to_vec();
        block_on(
            self.0
                .prepare_sign_up(name.into(), ADDRESS.into(), password.into(), key),
        )
    }

    /// Returns the session and the recovery key.
    fn sign_up(&self, name: &str) -> (AccountSession, String) {
        let pending = self.prepare(name, PASSWORD).unwrap();
        let recovery_key = pending.recovery_key().unwrap();
        (block_on(pending.finish()).unwrap(), recovery_key)
    }

    fn sign_in(&self, name: &str, password: &str) -> Result<SignedIn, AccountError> {
        block_on(self.0.sign_in(name.into(), ADDRESS.into(), password.into()))
    }

    fn sign_out(&self, session: &AccountSession) -> Result<(), AccountError> {
        block_on(self.0.sign_out(session.clone()))
    }

    fn change(&self, session: &AccountSession, from: &str) -> Result<AccountSession, AccountError> {
        let (from, to) = (from.into(), NEW_PASSWORD.into());
        block_on(self.0.change_password(session.clone(), from, to))
    }

    fn reset(&self, name: &str, recovery_key: &str) -> Result<SignedIn, AccountError> {
        let (key, new) = (recovery_key.into(), NEW_PASSWORD.into());
        block_on(self.0.reset_password(name.into(), ADDRESS.into(), key, new))
    }

    /// Whether the server still accepts a session. A change with a wrong current
    /// password needs one and changes nothing.
    fn is_valid(&self, session: &AccountSession) -> bool {
        match self.change(session, "wrong") {
            Err(AccountError::WrongPassword) => true,
            Err(AccountError::SessionEnded) => false,
            other => panic!("{:?}", other.err()),
        }
    }

    #[track_caller]
    fn assert_password_is(&self, name: &str, password: &str) {
        for candidate in [PASSWORD, NEW_PASSWORD] {
            match self.sign_in(name, candidate) {
                Ok(signed_in) if candidate == password => {
                    assert_eq!(signed_in.vault_key, VAULT_KEY)
                }
                Err(AccountError::WrongPassword) if candidate != password => {}
                other => panic!("{candidate}: {:?}", other.err()),
            }
        }
    }
}

// ---- A bad connection ----

#[derive(Clone, Copy, PartialEq)]
enum Lose {
    /// The server never gets the request.
    Request,
    /// The server does what was asked, but the app never hears of it.
    Reply,
}

/// Stands between the app and the server, and loses what a test tells it to. It also
/// gives each app a network of its own, so tests don't use up each other's attempts.
#[derive(Clone)]
struct Proxy {
    url: String,
    /// The app's IP address. `cf dev` believes the header; Cloudflare replaces it.
    network: String,
    faults: Arc<Mutex<VecDeque<(&'static str, Lose)>>>,
    /// Loses every request.
    is_down: Arc<AtomicBool>,
    seen: Arc<Mutex<Vec<String>>>,
    /// A path that the server doesn't know, as if it were older.
    unknown: Arc<Mutex<Option<&'static str>>>,
}

impl Proxy {
    fn new(faults: &[(&'static str, Lose)]) -> Self {
        static NEXT: AtomicU32 = AtomicU32::new(1);
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let proxy = Self {
            url: format!("http://{}", listener.local_addr().unwrap()),
            network: format!("172.16.0.{}", NEXT.fetch_add(1, Ordering::Relaxed)),
            faults: Arc::new(Mutex::new(faults.iter().copied().collect())),
            is_down: Arc::default(),
            seen: Arc::default(),
            unknown: Arc::default(),
        };
        let handler = proxy.clone();
        thread::spawn(move || {
            for stream in listener.incoming() {
                let handler = handler.clone();
                thread::spawn(move || handler.handle(stream.unwrap()));
            }
        });
        proxy
    }

    /// Passes on one request. Closing the stream without an answer loses it.
    fn handle(&self, mut app: TcpStream) {
        let mut request = Vec::new();
        let mut buffer = [0; 4096];
        let (head, length) = loop {
            let count = app.read(&mut buffer).unwrap_or(0);
            if count == 0 {
                return;
            }
            request.extend(&buffer[..count]);
            if let Some(end) = request.windows(4).position(|w| w == b"\r\n\r\n") {
                let head = String::from_utf8(request[..end].to_vec()).unwrap();
                let length = head
                    .lines()
                    .filter_map(|line| line.split_once(": "))
                    .find(|(name, _)| name.eq_ignore_ascii_case("content-length"))
                    .map(|(_, value)| value.parse::<usize>().unwrap())
                    .unwrap();
                break (head, end + 4 + length);
            }
        };
        while request.len() < length {
            let count = app.read(&mut buffer).unwrap();
            request.extend(&buffer[..count]);
        }

        let path = head.split(' ').nth(1).unwrap().to_owned();
        self.seen.lock().unwrap().push(path.clone());
        let fault = {
            let mut faults = self.faults.lock().unwrap();
            let is_next = faults.front().is_some_and(|(lost, _)| *lost == path);
            is_next.then(|| faults.pop_front().unwrap().1)
        };
        if self.is_down.load(Ordering::Relaxed) || fault == Some(Lose::Request) {
            return;
        }
        let first_line = head.find("\r\n").unwrap();
        let headers = format!(
            "\r\nConnection: close\r\nCF-Connecting-IP: {}",
            self.network
        );
        request.splice(first_line..first_line, headers.into_bytes());
        if *self.unknown.lock().unwrap() == Some(&path) {
            let start = head.find(&path).unwrap();
            request.splice(start..start + 1, *b"/no-");
        }
        let mut server = TcpStream::connect(server().strip_prefix("http://").unwrap()).unwrap();
        server.write_all(&request).unwrap();
        let mut answer = Vec::new();
        server.read_to_end(&mut answer).unwrap();
        if fault != Some(Lose::Reply) {
            app.write_all(&answer).unwrap();
        }
    }

    fn app(&self) -> App {
        App::at(self.url.clone())
    }

    /// Checks that the test lost everything it wanted to.
    #[track_caller]
    fn assert_used(&self) {
        assert!(self.faults.lock().unwrap().is_empty());
    }
}

// ---- Tests ----

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn an_account_carries_the_notes_to_another_mac() {
    let dir = TempDir::new().unwrap();
    let path_of = |name| dir.path().join(name).to_string_lossy().into_owned();
    let (app, name) = (App::new(), new_name());

    // The first Mac has notes before the account, and they stay as they are.
    let first = Vault::open(path_of("first"), VAULT_KEY.to_vec(), None).unwrap();
    first.create_note(None, "First".into(), "".into()).unwrap();
    first.close();
    let before = std::fs::read(path_of("first")).unwrap();
    let (session, _) = app.sign_up(&format!("  {name} "));
    assert_eq!(session.name, name);
    assert_eq!(std::fs::read(path_of("first")).unwrap(), before);

    // The second has notes of its own. The name and address may be typed differently.
    let second = Vault::open(path_of("second"), vec![9; 32], None).unwrap();
    second
        .create_note(None, "Second".into(), "".into())
        .unwrap();
    let signed_in = block_on(app.0.sign_in(
        name.to_uppercase(),
        "12 st james's square,london".into(),
        PASSWORD.into(),
    ))
    .unwrap();
    assert_eq!(signed_in.vault_key, VAULT_KEY);
    assert_eq!(signed_in.session.account_id, session.account_id);
    assert_ne!(signed_in.session.token, session.token);
    second.change_key(signed_in.vault_key).unwrap();
    second.close();
    let second = Vault::open(path_of("second"), VAULT_KEY.to_vec(), None).unwrap();
    assert_eq!(second.entries().unwrap()[0].title, "Second");

    // Signing out ends that session only, and doing it twice is fine.
    app.sign_out(&signed_in.session).unwrap();
    app.sign_out(&signed_in.session).unwrap();
    assert!(!app.is_valid(&signed_in.session));
    assert!(app.is_valid(&session));
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn wrong_passwords_and_missing_accounts() {
    let (app, name) = (App::new(), new_name());
    let (session, recovery_key) = app.sign_up(&name);
    let wrong_password = Some(AccountError::WrongPassword);
    assert_eq!(app.sign_in(&name, "Correct horse").err(), wrong_password);
    assert_eq!(app.sign_in(&new_name(), PASSWORD).err(), wrong_password);
    assert_eq!(app.change(&session, "wrong").err(), wrong_password);

    let wrong_key = Some(AccountError::WrongRecoveryKey);
    let other_key = "abandon ".repeat(23) + "art";
    assert_eq!(app.reset(&name, &other_key).err(), wrong_key);
    assert_eq!(app.reset(&new_name(), &recovery_key).err(), wrong_key);
    app.assert_password_is(&name, PASSWORD);
    assert!(app.is_valid(&session));
}

/// For the local lock.
#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn checking_the_password_leaves_the_session_alone() {
    let (app, name) = (App::new(), new_name());
    let (session, _) = app.sign_up(&name);
    let check = |session: &AccountSession, password: &str| {
        block_on(app.0.check_password(session.clone(), password.into()))
    };
    assert_eq!(check(&session, PASSWORD).unwrap(), VAULT_KEY);
    assert_eq!(
        check(&session, "wrong").err(),
        Some(AccountError::WrongPassword)
    );
    assert!(app.is_valid(&session));

    // The name and address belong to another account by now.
    let mut other = session;
    other.account_id = app.sign_up(&new_name()).0.account_id;
    assert_eq!(
        check(&other, PASSWORD).err(),
        Some(AccountError::SessionEnded)
    );
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn the_server_says_how_much_is_used() {
    let app = App::new();
    let (session, _) = app.sign_up(&new_name());
    let usage = |session: &AccountSession| block_on(app.0.usage(session.clone()));
    let new = usage(&session).unwrap();
    assert_eq!((new.storage.used, new.storage.limit), (0, 2_000_000));
    let growth = new.storage_growth.unwrap();
    assert_eq!((growth.per_day, growth.up_to), (1_000_000, 100_000_000));
    assert_eq!((new.letter_bytes.used, new.letters.used), (0, 0));
    assert_eq!(
        (new.letter_bytes.limit, new.letters.limit),
        (12_000_000, 120)
    );

    app.sign_out(&session).unwrap();
    assert_eq!(usage(&session), Err(AccountError::SessionEnded));
    let malformed = AccountSession {
        token: "token".into(),
        ..session.clone()
    };
    assert_eq!(usage(&malformed), Err(AccountError::Malformed));
    let offline = App::at("http://127.0.0.1:1".into());
    assert!(matches!(
        block_on(offline.0.usage(session)),
        Err(AccountError::Connection { .. })
    ));
}

/// A server without this route answers as for any other address that it doesn't know.
#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn an_older_server_does_not_say_how_much_is_used() {
    let proxy = Proxy::new(&[]);
    let app = proxy.app();
    let (session, _) = app.sign_up(&new_name());
    *proxy.unknown.lock().unwrap() = Some(usage::PATH);
    let answer = block_on(app.0.usage(session));
    assert_eq!(answer, Err(AccountError::UnexpectedAnswer));
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_password_can_be_typed_composed_or_decomposed() {
    let (app, name) = (App::new(), new_name());
    let pending = app.prepare(&name, "Cafe\u{301} with Zoe\u{308}").unwrap();
    block_on(pending.finish()).unwrap();
    app.sign_in(&name, "Caf\u{e9} with Zo\u{eb}").unwrap();
    assert!(app.sign_in(&name, "Cafe with Zoe").is_err());
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn preparing_a_sign_up_creates_nothing() {
    let (app, name) = (App::new(), new_name());
    let pending = app.prepare(&name, PASSWORD).unwrap();
    assert_eq!(pending.recovery_key().unwrap().split(' ').count(), 24);
    assert!(app.sign_in(&name, PASSWORD).is_err());
    pending.cancel();
    assert_eq!(pending.recovery_key(), Err(AccountError::SignUpOver));
    assert_eq!(
        block_on(pending.finish()).err(),
        Some(AccountError::SignUpOver)
    );
    // The name and address are still free.
    app.sign_up(&name);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_taken_name_and_address() {
    let (app, name) = (App::new(), new_name());
    // Two more people have the recovery key on screen when the first one finishes. One
    // even has the same password, as someone signing up on two Macs would.
    let same_password = app.prepare(&name, PASSWORD).unwrap();
    let other_password = app.prepare(&name, NEW_PASSWORD).unwrap();
    let (session, recovery_key) = app.sign_up(&name);

    for late in [same_password, other_password] {
        let result = block_on(late.finish()).err();
        assert_eq!(result, Some(AccountError::TakenMeanwhile));
        assert_eq!(late.recovery_key(), Err(AccountError::SignUpOver));
    }
    assert_eq!(
        app.prepare(&name.to_lowercase(), "another password").err(),
        Some(AccountError::IdentityTaken)
    );

    // The account is still the first one's.
    assert!(app.is_valid(&session));
    app.assert_password_is(&name, PASSWORD);
    assert_eq!(
        app.reset(&name, &recovery_key).unwrap().vault_key,
        VAULT_KEY
    );
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_sign_up_survives_lost_messages() {
    use Lose::*;
    let direct = App::new();
    for faults in [
        &[(path::SIGN_UP_FINISH, Request)][..],
        &[(path::SIGN_UP_FINISH, Reply)],
        // The account exists, and then finding that out goes wrong twice. The second
        // time, the server has already used up the attempt to sign in.
        &[
            (path::SIGN_UP_FINISH, Reply),
            (path::SIGN_IN_START, Reply),
            (path::SIGN_IN_FINISH, Reply),
        ],
    ] {
        let (proxy, name) = (Proxy::new(faults), new_name());
        let pending = proxy.app().prepare(&name, PASSWORD).unwrap();
        // Nothing on the server can expire while the user saves the recovery key.
        assert_eq!(*proxy.seen.lock().unwrap(), [path::SIGN_UP_START]);
        let recovery_key = pending.recovery_key().unwrap();
        let session = match block_on(pending.finish()) {
            // Three tries weren't enough. The user presses the button again.
            Err(AccountError::Unconfirmed) if faults.len() == 3 => block_on(pending.finish()),
            result => result,
        }
        .unwrap();
        proxy.assert_used();
        assert!(direct.is_valid(&session));
        // The recovery key on the user's paper is the account's.
        let reset = direct.reset(&name, &recovery_key).unwrap();
        assert_eq!(reset.session.account_id, session.account_id);
        assert_eq!(reset.vault_key, VAULT_KEY);
    }
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_sign_up_can_be_finished_after_a_long_failure() {
    let (proxy, name) = (
        Proxy::new(&[(path::SIGN_UP_FINISH, Lose::Reply)]),
        new_name(),
    );
    let pending = proxy.app().prepare(&name, PASSWORD).unwrap();
    let recovery_key = pending.recovery_key().unwrap();
    // The account gets created, and from then on nothing works.
    let down = proxy.is_down.clone();
    let faults = proxy.faults.clone();
    let watcher = thread::spawn(move || {
        while !faults.lock().unwrap().is_empty() {
            thread::yield_now();
        }
        down.store(true, Ordering::Relaxed);
    });
    let result = block_on(pending.finish()).err();
    watcher.join().unwrap();
    assert_eq!(result, Some(AccountError::Unconfirmed));

    // The app quits here: signing in works, and so does the saved recovery key.
    let direct = App::new();
    let signed_in = direct.sign_in(&name, PASSWORD).unwrap();
    assert_eq!(signed_in.vault_key, VAULT_KEY);
    // Or it doesn't, and the user tries again later.
    proxy.is_down.store(false, Ordering::Relaxed);
    let session = block_on(pending.finish()).unwrap();
    assert_eq!(session.account_id, signed_in.session.account_id);
    direct.reset(&name, &recovery_key).unwrap();
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn changing_the_password() {
    let (app, name) = (App::new(), new_name());
    let (session, recovery_key) = app.sign_up(&name);
    let other = app.sign_in(&name, PASSWORD).unwrap().session;
    let changed = app.change(&session, PASSWORD).unwrap();
    assert_eq!(
        (&changed.name, &changed.identity),
        (&name, &session.identity)
    );
    assert!(app.is_valid(&changed));
    assert!(!app.is_valid(&session) && !app.is_valid(&other));
    app.assert_password_is(&name, NEW_PASSWORD);
    app.reset(&name, &recovery_key).unwrap();
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_password_change_survives_lost_messages() {
    use AccountError::*;
    let direct = App::new();
    let finish = path::CHANGE_PASSWORD_FINISH;

    // It worked, and the app finds that out.
    let (proxy, name) = (Proxy::new(&[(finish, Lose::Reply)]), new_name());
    let (session, _) = direct.sign_up(&name);
    let changed = proxy.app().change(&session, PASSWORD).unwrap();
    proxy.assert_used();
    assert!(direct.is_valid(&changed));
    direct.assert_password_is(&name, NEW_PASSWORD);

    // It didn't work, and the app finds that out. Trying again works.
    let (proxy, name) = (Proxy::new(&[(finish, Lose::Request)]), new_name());
    let (session, _) = direct.sign_up(&name);
    let result = proxy.app().change(&session, PASSWORD).err();
    assert!(matches!(result, Some(Connection { .. })), "{result:?}");
    direct.assert_password_is(&name, PASSWORD);
    proxy.app().change(&session, PASSWORD).unwrap();

    // It worked, but the app can't find out.
    let faults = [(finish, Lose::Reply), (path::SIGN_IN_START, Lose::Request)];
    let (proxy, name) = (Proxy::new(&faults), new_name());
    let (session, _) = direct.sign_up(&name);
    let result = proxy.app().change(&session, PASSWORD).err();
    assert_eq!(result, Some(Unconfirmed));
    direct.assert_password_is(&name, NEW_PASSWORD);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn resetting_the_password() {
    let direct = App::new();
    let finish = path::RESET_PASSWORD_FINISH;
    for (faults, works) in [
        (&[][..], true),
        (&[(finish, Lose::Reply)], true),
        (&[(finish, Lose::Request)], false),
    ] {
        let (proxy, name) = (Proxy::new(faults), new_name());
        let (session, recovery_key) = direct.sign_up(&name);
        let typed = format!(" {}\n", recovery_key.to_uppercase().replace(' ', "  "));
        let result = proxy.app().reset(&name, &typed);
        proxy.assert_used();
        if works {
            let signed_in = result.unwrap();
            assert_eq!(signed_in.vault_key, VAULT_KEY);
            assert_eq!(signed_in.session.account_id, session.account_id);
            assert!(direct.is_valid(&signed_in.session));
            assert!(!direct.is_valid(&session));
            direct.assert_password_is(&name, NEW_PASSWORD);
        } else {
            assert!(matches!(result, Err(AccountError::Connection { .. })));
            assert!(direct.is_valid(&session));
            direct.assert_password_is(&name, PASSWORD);
        }
        // The recovery key still works.
        direct.reset(&name, &recovery_key).unwrap();
    }
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_lost_connection_changes_nothing() {
    let direct = App::new();
    let name = new_name();
    let (session, recovery_key) = direct.sign_up(&name);
    let is_lost =
        |error: Option<AccountError>| matches!(error, Some(AccountError::Connection { .. }));
    let lossy = |path, lose| Proxy::new(&[(path, lose)]).app();
    use Lose::*;

    assert!(is_lost(
        lossy(path::SIGN_UP_START, Reply)
            .prepare(&new_name(), PASSWORD)
            .err()
    ));
    for path in [path::SIGN_IN_START, path::SIGN_IN_FINISH] {
        assert!(is_lost(lossy(path, Reply).sign_in(&name, PASSWORD).err()));
    }
    assert!(is_lost(
        lossy(path::CHANGE_PASSWORD_START, Reply)
            .change(&session, PASSWORD)
            .err()
    ));
    assert!(is_lost(
        lossy(path::RESET_PASSWORD_START, Reply)
            .reset(&name, &recovery_key)
            .err()
    ));
    assert!(is_lost(
        lossy(path::SIGN_OUT, Request).sign_out(&session).err()
    ));
    assert!(direct.is_valid(&session));
    direct.assert_password_is(&name, PASSWORD);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_server_without_accounts() {
    let url = std::env::var("ROLLTOP_TEST_SERVER_WITHOUT_SECRETS").unwrap();
    let result = App::at(url).prepare(&new_name(), PASSWORD).err();
    assert_eq!(result, Some(AccountError::Unavailable));
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn too_many_attempts() {
    // The server counts an attempt when it begins, so losing the answers uses them up
    // without waiting for Argon2id. It allows 20.
    let mut faults = vec![(path::SIGN_IN_START, Lose::Reply); 20];
    faults.push((path::SIGN_UP_FINISH, Lose::Reply));
    let (proxy, name) = (Proxy::new(&faults), new_name());
    let app = proxy.app();
    let pending = app.prepare(&name, PASSWORD).unwrap();
    for _ in 0..20 {
        let result = app.sign_in(&name, PASSWORD).err();
        assert!(matches!(result, Some(AccountError::Connection { .. })));
    }
    let result = app.sign_in(&name, PASSWORD).err();
    let Some(AccountError::RateLimited {
        retry_after_seconds,
    }) = result
    else {
        panic!("{result:?}");
    };
    assert!(
        (1..=180).contains(&retry_after_seconds),
        "{retry_after_seconds}"
    );

    // This creates the account, but the app can't sign in to find that out.
    for _ in 0..2 {
        let result = block_on(pending.finish()).err();
        assert_eq!(result, Some(AccountError::Unconfirmed));
    }
    proxy.assert_used();
    App::new().sign_in(&name, PASSWORD).unwrap();
}
