//! Macs that sync when their live connections say so, against the Worker in `cf dev`. Run
//! these tests with `scripts/test-server.sh`. `rolltop-client` tests the rest of the live
//! connection, with a server that the test plays by hand.

mod common;

use std::cell::Cell;
use std::future::poll_fn;
use std::io::{Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{Receiver, RecvTimeoutError, channel};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use common::*;
use futures_executor::block_on;
use rolltop_client::{
    Client, Live, LiveUpdate, NewPassword, News, Password, SignedIn, SignedInServer,
};
use rolltop_sync::sync;
use rolltop_vault::VaultKey;
use rolltop_vault::uuid::Uuid;
use rolltop_wire::account::Session;
use rolltop_wire::{Address, Identity, Name};

const PASSWORD: &str = "a test password";
const PATIENCE: Duration = Duration::from_secs(20);

fn variable(name: &str) -> String {
    std::env::var(name).expect("run scripts/test-server.sh")
}

/// An account, and the way to its server.
struct Account {
    client: Client,
    identity: Identity,
    first: Session,
}

impl Account {
    fn new(server: &str) -> Self {
        let client = Client::new(server).unwrap();
        let identity = Identity::of(
            &Name::new(&Uuid::new_v4().to_string()).unwrap(),
            &Address::new("123 Shady Lane").unwrap(),
        );
        let password = NewPassword::new(PASSWORD).unwrap();
        let first = client
            .prepare_sign_up(identity.clone(), password, &VaultKey::from_bytes(KEY))
            .unwrap()
            .finish(&client)
            .unwrap();
        Self {
            client,
            identity,
            first,
        }
    }

    fn sign_in(&self) -> Session {
        let password = Password::new(PASSWORD);
        let SignedIn { session, .. } = self.client.sign_in(&self.identity, &password).unwrap();
        session
    }

    /// A signed-in Mac whose live connection goes to `server`.
    fn mac(&self, server: &str, session: Session, seed: u64) -> App<'_> {
        let live = Client::new(server)
            .unwrap()
            .live(session.token.clone())
            .unwrap();
        let live = Arc::new(live);
        let (sender, updates) = channel();
        let source = live.clone();
        thread::spawn(move || {
            loop {
                let update = block_on(poll_fn(|context| source.poll_next(context)));
                if sender.send(update).is_err() || update.is_none() {
                    return;
                }
            }
        });
        App {
            mac: Mac::new(&Time::new(), seed),
            client: &self.client,
            session,
            live,
            updates,
            syncs: Cell::new(0),
        }
    }
}

/// The app on one Mac.
struct App<'a> {
    mac: Mac,
    client: &'a Client,
    session: Session,
    live: Arc<Live>,
    updates: Receiver<Option<LiveUpdate>>,
    syncs: Cell<usize>,
}

impl App<'_> {
    fn sync(&self) {
        let server = SignedInServer {
            client: self.client,
            session: &self.session,
        };
        let report = sync(&self.mac, &server, &self.session.account_id, |_| {}).unwrap();
        assert_eq!((report.waiting, report.server_went_back), (0, false));
        self.syncs.set(self.syncs.get() + 1);
    }

    /// Writes a note and sends it to the server.
    fn write(&self, title: &str) {
        self.mac.note(title);
        self.sync();
    }

    #[track_caller]
    fn next(&self) -> Option<LiveUpdate> {
        self.updates.recv_timeout(PATIENCE).unwrap()
    }

    /// Syncs as it is told to, until these are its notes.
    #[track_caller]
    fn sync_until(&self, notes: &[&str]) {
        while self.mac.notes() != notes {
            match self.next() {
                Some(LiveUpdate::News(News { records: true, .. })) => self.sync(),
                other => panic!("{other:?}"),
            }
        }
    }

    #[track_caller]
    fn assert_no_update(&self) {
        let update = self.updates.recv_timeout(Duration::from_millis(500));
        assert_eq!(update, Err(RecvTimeoutError::Timeout));
    }

    /// Waits for the news that every new connection reports.
    #[track_caller]
    fn assert_connects(&self) {
        let everywhere = News {
            records: true,
            letters: true,
        };
        assert_eq!(self.next(), Some(LiveUpdate::News(everywhere)));
    }
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_change_reaches_the_other_mac() {
    let server = variable("ROLLTOP_TEST_SERVER");
    let account = Account::new(&server);
    let a = account.mac(&server, account.first.clone(), 1);
    let b = account.mac(&server, account.sign_in(), 2);
    a.assert_connects();
    b.assert_connects();

    a.write("one");
    b.sync_until(&["one"]);
    // B had nothing to push, and A doesn't hear about its own push.
    a.assert_no_update();
    b.write("two");
    a.sync_until(&["one", "two"]);
    b.assert_no_update();

    // Many quick changes.
    let (before, started) = (b.syncs.get(), Instant::now());
    let titles: Vec<_> = (0..30).map(|n| format!("quick {n:02}")).collect();
    for title in &titles {
        a.write(title);
    }
    let mut expected = vec!["one"];
    expected.extend(titles.iter().map(String::as_str));
    expected.push("two");
    b.sync_until(&expected);
    let syncs = b.syncs.get() - before;
    // One a second at most.
    let most = started.elapsed().as_secs() as usize + 2;
    assert!((1..=most).contains(&syncs), "{syncs} syncs, not {most}");
    println!("30 pushes caused {syncs} syncs");
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn signing_out_ends_the_connection() {
    let server = variable("ROLLTOP_TEST_SERVER");
    let account = Account::new(&server);
    let a = account.mac(&server, account.first.clone(), 1);
    let b = account.mac(&server, account.sign_in(), 2);
    a.assert_connects();
    b.assert_connects();

    // The app closes the connection itself.
    a.live.close();
    assert_eq!(a.next(), None);
    account.client.sign_out(&a.session.token).unwrap();
    b.write("still signed in");

    // Another Mac changes the password.
    let new = NewPassword::new("a new password").unwrap();
    let c = account.sign_in();
    account
        .client
        .change_password(&account.identity, &c.token, &Password::new(PASSWORD), &new)
        .unwrap();
    assert_eq!(b.next(), Some(LiveUpdate::SignedOut));
    assert_eq!(b.next(), None);

    // The app starts with a session that ended while it wasn't running.
    let late = account.mac(&server, c, 3);
    assert_eq!(late.next(), Some(LiveUpdate::SignedOut));
    assert_eq!(late.next(), None);
}

/// Stands between a Mac and the server, as the network.
#[derive(Clone)]
struct Network {
    url: String,
    server: String,
    state: Arc<Mutex<NetworkState>>,
}

#[derive(Default)]
struct NetworkState {
    is_down: bool,
    /// How many connections there have been.
    count: usize,
    /// Nothing gets through on this many of the first, but nobody is told.
    silent: usize,
    open: Vec<TcpStream>,
}

impl Network {
    fn new(server: &str) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let network = Self {
            url: format!("http://{}", listener.local_addr().unwrap()),
            server: server.strip_prefix("http://").unwrap().to_owned(),
            state: Arc::default(),
        };
        let handler = network.clone();
        thread::spawn(move || {
            for mac in listener.incoming() {
                handler.connect(mac.unwrap());
            }
        });
        network
    }

    fn connect(&self, mac: TcpStream) {
        let mut state = self.state.lock().unwrap();
        if state.is_down {
            return;
        }
        let server = TcpStream::connect(&self.server).unwrap();
        let number = state.count;
        state.count += 1;
        for (from, to) in [(&mac, &server), (&server, &mac)] {
            let (from, to) = (from.try_clone().unwrap(), to.try_clone().unwrap());
            let network = self.clone();
            thread::spawn(move || network.pass_on(number, from, to));
        }
        state.open.extend([mac, server]);
    }

    fn pass_on(&self, number: usize, mut from: TcpStream, mut to: TcpStream) {
        let mut buffer = [0; 4096];
        while let Ok(length @ 1..) = from.read(&mut buffer) {
            let is_silent = number < self.state.lock().unwrap().silent;
            if !is_silent && to.write_all(&buffer[..length]).is_err() {
                break;
            }
        }
        let _ = to.shutdown(Shutdown::Both);
    }

    fn go_down(&self) {
        let mut state = self.state.lock().unwrap();
        state.is_down = true;
        for stream in state.open.drain(..) {
            let _ = stream.shutdown(Shutdown::Both);
        }
    }

    fn come_back(&self) {
        self.state.lock().unwrap().is_down = false;
    }

    /// The connections there are die without a word, as during sleep. New ones work.
    fn go_silent(&self) {
        let mut state = self.state.lock().unwrap();
        state.silent = state.count;
    }
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn nothing_is_missed_without_a_connection() {
    let server = variable("ROLLTOP_TEST_SERVER");
    let network = Network::new(&server);
    let account = Account::new(&server);
    let a = account.mac(&server, account.first.clone(), 1);
    let b = account.mac(&network.url, account.sign_in(), 2);
    a.assert_connects();
    b.assert_connects();

    // A short interruption. It connects again by itself.
    network.go_down();
    a.write("1");
    b.assert_no_update();
    network.come_back();
    b.sync_until(&["1"]);

    // After a longer one, the app says that the network is back.
    network.go_down();
    a.write("2");
    thread::sleep(Duration::from_secs(2));
    network.come_back();
    let back = Instant::now();
    b.live.check_now();
    b.sync_until(&["1", "2"]);
    assert!(back.elapsed() < Duration::from_secs(1));

    network.go_silent();
    a.write("3");
    b.assert_no_update();
    // The app says that the Mac has woken up.
    b.live.check_now();
    b.sync_until(&["1", "2", "3"]);
}

/// A server that only one test uses, and that it can stop.
struct OwnServer {
    process: Child,
    port: u16,
}

impl OwnServer {
    fn start(port: u16) -> Self {
        let project = PathBuf::from(variable("ROLLTOP_TEST_PROJECT"));
        let process = Command::new("node")
            .args(["node_modules/.bin/cf", "dev", "--inspector-port", "0"])
            .args(["--port", &port.to_string()])
            .current_dir(project)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let server = Self { process, port };
        let started = Instant::now();
        while !server.is_ready() {
            assert!(started.elapsed() < Duration::from_secs(60));
            thread::sleep(Duration::from_millis(100));
        }
        server
    }

    fn url(&self) -> String {
        format!("http://127.0.0.1:{}", self.port)
    }

    fn is_ready(&self) -> bool {
        let Ok(mut stream) = TcpStream::connect(("127.0.0.1", self.port)) else {
            return false;
        };
        let request = b"GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
        let mut answer = String::new();
        stream.write_all(request).is_ok()
            && stream.read_to_string(&mut answer).is_ok()
            && answer.starts_with("HTTP/1.1 200")
    }
}

impl Drop for OwnServer {
    /// `cf` stops the processes it started, unless it is killed.
    fn drop(&mut self) {
        let id = self.process.id().to_string();
        let _ = Command::new("kill").arg(id).status();
        let _ = self.process.wait();
    }
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_server_restart_goes_unnoticed() {
    let free = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = free.local_addr().unwrap().port();
    drop(free);
    let server = OwnServer::start(port);
    let account = Account::new(&server.url());
    let a = account.mac(&server.url(), account.first.clone(), 1);
    let b = account.mac(&server.url(), account.sign_in(), 2);
    a.assert_connects();
    b.assert_connects();
    a.write("before");
    let deleted = a.mac.note("deleted").id;
    a.sync();
    b.sync_until(&["before", "deleted"]);

    drop(server);
    a.mac.note("meanwhile");
    a.mac.app(|v| v.delete(deleted));
    a.assert_no_update();
    let _server = OwnServer::start(port);
    // Both connect again by themselves, and A's sync also sends its changes.
    a.assert_connects();
    a.sync();
    b.sync_until(&["before", "meanwhile"]);
}
