//! The client's side alone, against a server that the test plays by hand, with short
//! times. `rolltop-sync/tests/live.rs` has the real server.

use std::future::poll_fn;
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::sync::mpsc::{Receiver, RecvTimeoutError, channel};

use futures_executor::block_on;
use rolltop_wire::live::{CLOSED_OLD, PONG};
use rustls::version::TLS12;
use rustls::{NamedGroup, ProtocolVersion, ServerConnection, StreamOwned};
use tungstenite::handshake::server::{Request, Response};
use tungstenite::protocol::CloseFrame;

use super::*;
use crate::tls::tests::LIKE_CLOUDFLARE;

const MS: Duration = Duration::from_millis(1);
/// Long enough that only a mistake takes this long.
const PATIENCE: Duration = Duration::from_secs(10);
const NEVER: Duration = Duration::from_secs(1000);

/// Nothing happens by itself, except that it connects again quickly.
const CALM: Timing = Timing {
    connect: PATIENCE,
    quiet: NEVER,
    answer: NEVER,
    quick_answer: NEVER,
    settle: Duration::from_millis(100),
    between_reports: Duration::ZERO,
    first_wait: Duration::from_millis(10),
    longest_wait: Duration::from_millis(20),
    stable: NEVER,
};

const EVERYWHERE: LiveUpdate = LiveUpdate::News(News::EVERYWHERE);
const RECORDS: LiveUpdate = LiveUpdate::News(News {
    records: true,
    letters: false,
});

fn token() -> SessionToken {
    SessionToken::from_text(&"A".repeat(43)).unwrap()
}

/// The server, one connection at a time.
struct Server(TcpListener);

impl Server {
    fn new() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        Self(listener)
    }

    fn address(&self) -> SocketAddr {
        self.0.local_addr().unwrap()
    }

    fn connect(&self, timing: Timing) -> Mac {
        let server = format!("http://{}", self.address());
        Mac::new(Live::start(&server, token(), tls::config(), timing).unwrap())
    }

    /// The next connection attempt, if one comes in time.
    fn accept_tcp(&self, within: Duration) -> Option<TcpStream> {
        let until = Instant::now() + within;
        loop {
            match self.0.accept() {
                Ok((stream, _)) => {
                    stream.set_nonblocking(false).unwrap();
                    stream.set_read_timeout(Some(PATIENCE)).unwrap();
                    return Some(stream);
                }
                Err(_) if Instant::now() < until => thread::sleep(MS),
                Err(_) => return None,
            }
        }
    }

    fn accept(&self) -> WebSocket<TcpStream> {
        let stream = self.accept_tcp(PATIENCE).expect("the client connects");
        tungstenite::accept(stream).unwrap()
    }

    /// Answers the next attempt with an HTTP error.
    fn refuse(&self, status: &str) {
        let mut stream = self.accept_tcp(PATIENCE).expect("the client connects");
        let _ = stream.read(&mut [0; 4096]).unwrap();
        // Without the body, which can come later.
        let answer = format!("HTTP/1.1 {status}\r\nContent-Length: 24\r\n\r\n");
        stream.write_all(answer.as_bytes()).unwrap();
    }

    #[track_caller]
    fn assert_no_attempt(&self) {
        assert!(self.accept_tcp(100 * MS).is_none());
    }
}

fn say(socket: &mut WebSocket<TcpStream>, event: &str) {
    let json = format!(r#"{{"event":"{event}"}}"#);
    socket.send(Message::text(json)).unwrap();
}

fn hang_up(socket: &mut WebSocket<impl Read + Write>, code: u16) {
    let reason = "".into();
    let frame = CloseFrame {
        code: code.into(),
        reason,
    };
    socket.close(Some(frame)).unwrap();
}

/// The app, which asks for the next update as soon as it has one.
struct Mac {
    live: Arc<Live>,
    updates: Receiver<Option<LiveUpdate>>,
}

impl Mac {
    fn new(live: Live) -> Self {
        let (sender, updates) = channel();
        let live = Arc::new(live);
        let source = live.clone();
        thread::spawn(move || {
            loop {
                let update = block_on(poll_fn(|context| source.poll_next(context)));
                if sender.send(update).is_err() || update.is_none() {
                    return;
                }
            }
        });
        Self { live, updates }
    }

    #[track_caller]
    fn next(&self) -> Option<LiveUpdate> {
        self.updates.recv_timeout(PATIENCE).unwrap()
    }

    #[track_caller]
    fn assert_no_update(&self) {
        let update = self.updates.recv_timeout(150 * MS);
        assert_eq!(update, Err(RecvTimeoutError::Timeout));
    }
}

#[test]
#[allow(clippy::result_large_err)] // The type of tungstenite's callback.
fn connects_like_the_server_expects() {
    let server = Server::new();
    let mac = server.connect(CALM);
    let check = |request: &Request, answer: Response| {
        assert_eq!(request.uri().path(), PATH);
        let token = format!("Bearer {}", "A".repeat(43));
        assert_eq!(request.headers()["Authorization"], token);
        Ok(answer)
    };
    let stream = server.accept_tcp(PATIENCE).unwrap();
    let mut socket = tungstenite::accept_hdr(stream, check).unwrap();
    // Something may have happened before.
    assert_eq!(mac.next(), Some(EVERYWHERE));

    say(&mut socket, "records_changed");
    assert_eq!(mac.next(), Some(RECORDS));
    say(&mut socket, "letter_waiting");
    let letters = News {
        records: false,
        letters: true,
    };
    assert_eq!(mac.next(), Some(LiveUpdate::News(letters)));

    // What this version doesn't know.
    say(&mut socket, "new_event");
    for text in [PONG, "", "{"] {
        socket.send(Message::text(text)).unwrap();
    }
    socket.send(Message::binary(vec![1])).unwrap();
    mac.assert_no_update();
}

/// It has its own way through TLS, which never blocks. `tls.rs` tests the configuration.
#[test]
fn uses_the_same_tls_as_requests() {
    let mut old = LIKE_CLOUDFLARE;
    old.version = &TLS12;
    for (tls_server, works) in [(LIKE_CLOUDFLARE, true), (old, false)] {
        let (certificate, config) = tls_server.config();
        let server = Server::new();
        let address = format!("https://localhost:{}", server.address().port());
        let tls = tls::config_trusting([certificate]);
        let mac = Mac::new(Live::start(&address, token(), tls, CALM).unwrap());
        let tls = ServerConnection::new(Arc::new(config)).unwrap();
        let stream = StreamOwned::new(tls, server.accept_tcp(PATIENCE).unwrap());
        let result = tungstenite::accept(stream);
        assert_eq!(result.is_ok(), works);
        let Ok(mut socket) = result else { continue };
        let tls = &socket.get_ref().conn;
        assert_eq!(tls.protocol_version(), Some(ProtocolVersion::TLSv1_3));
        let group = tls.negotiated_key_exchange_group().unwrap();
        assert_eq!(group.name(), NamedGroup::X25519MLKEM768);
        assert_eq!(mac.next(), Some(EVERYWHERE));
        hang_up(&mut socket, CLOSED_SESSION_ENDED);
        assert_eq!(mac.next(), Some(LiveUpdate::SignedOut));
    }
}

#[test]
fn quick_events_are_one_update() {
    let server = Server::new();
    let mac = server.connect(Timing {
        between_reports: 400 * MS,
        ..CALM
    });
    let mut socket = server.accept();
    assert_eq!(mac.next(), Some(EVERYWHERE));
    // Both waits: the first event is reported 400 ms after connecting.
    for _ in 0..200 {
        say(&mut socket, "records_changed");
    }
    say(&mut socket, "letter_waiting");
    assert_eq!(mac.next(), Some(EVERYWHERE));
    mac.assert_no_update();

    // A steady stream doesn't put off the report for ever.
    let started = Instant::now();
    let mut updates = 0;
    while started.elapsed() < 1200 * MS {
        say(&mut socket, "records_changed");
        thread::sleep(20 * MS);
        updates += mac.updates.try_iter().count();
    }
    // One every 400 ms at most. The loop can take longer than it should.
    let most = started.elapsed().as_millis() as usize / 400 + 1;
    assert!((1..=most).contains(&updates), "{updates}, not {most}");
}

#[test]
fn what_nobody_asked_for_yet_is_one_update() {
    let server = Server::new();
    let address = format!("http://{}", server.address());
    let settle = Timing { settle: MS, ..CALM };
    let live = Live::start(&address, token(), tls::config(), settle).unwrap();
    let mut socket = server.accept();
    for _ in 0..5 {
        say(&mut socket, "records_changed");
        thread::sleep(20 * MS);
    }
    let mut context = Context::from_waker(Waker::noop());
    assert_eq!(live.poll_next(&mut context), Poll::Ready(Some(EVERYWHERE)));
    assert_eq!(live.poll_next(&mut context), Poll::Pending);
}

#[test]
fn a_lost_connection_comes_back() {
    let server = Server::new();
    let mac = server.connect(CALM);
    for lose in [
        |socket| drop(socket),
        |mut socket: WebSocket<TcpStream>| hang_up(&mut socket, 1012),
        |mut socket: WebSocket<TcpStream>| hang_up(&mut socket, CLOSED_OLD),
        |mut socket: WebSocket<TcpStream>| {
            socket
                .get_mut()
                .write_all(b"not a WebSocket frame")
                .unwrap()
        },
    ] {
        let socket = server.accept();
        // Each time, events may have been missed.
        assert_eq!(mac.next(), Some(EVERYWHERE));
        lose(socket);
    }
    server.refuse("503 Service Unavailable");
    server.refuse("200 OK");
    drop(server.accept_tcp(PATIENCE).unwrap());
    let _socket = server.accept();
    assert_eq!(mac.next(), Some(EVERYWHERE));
}

#[test]
fn an_event_before_the_connection_is_lost_still_counts() {
    let server = Server::new();
    let mac = server.connect(Timing {
        settle: NEVER,
        first_wait: NEVER,
        longest_wait: NEVER,
        ..CALM
    });
    let mut socket = server.accept();
    assert_eq!(mac.next(), Some(EVERYWHERE));
    say(&mut socket, "records_changed");
    drop(socket);
    assert_eq!(mac.next(), Some(RECORDS));
}

#[test]
fn a_connection_that_went_quiet_is_replaced() {
    let server = Server::new();
    let mac = server.connect(Timing {
        quiet: 50 * MS,
        answer: 200 * MS,
        ..CALM
    });
    let mut socket = server.accept();
    assert_eq!(mac.next(), Some(EVERYWHERE));
    // It lasts as long as pings are answered.
    for _ in 0..5 {
        assert_eq!(socket.read().unwrap(), Message::text(PING));
        socket.send(Message::text(PONG)).unwrap();
    }
    server.assert_no_attempt();
    // Nobody answers any more, and nothing closes the old connection.
    let _next = server.accept();
    assert_eq!(mac.next(), Some(EVERYWHERE));
}

#[test]
fn checking_now_finds_a_dead_connection() {
    let server = Server::new();
    let mac = server.connect(Timing {
        quick_answer: 200 * MS,
        ..CALM
    });
    let mut socket = server.accept();
    assert_eq!(mac.next(), Some(EVERYWHERE));
    // One that works stays.
    mac.live.check_now();
    assert_eq!(socket.read().unwrap(), Message::text(PING));
    socket.send(Message::text(PONG)).unwrap();
    thread::sleep(200 * MS);
    server.assert_no_attempt();

    mac.live.check_now();
    let _next = server.accept();
    assert_eq!(mac.next(), Some(EVERYWHERE));
}

#[test]
fn checking_now_ends_the_wait() {
    let server = Server::new();
    let mac = server.connect(Timing {
        first_wait: NEVER,
        longest_wait: NEVER,
        ..CALM
    });
    for _ in 0..2 {
        server.refuse("503 Service Unavailable");
        server.assert_no_attempt();
        mac.live.check_now();
    }
    let _socket = server.accept();
    assert_eq!(mac.next(), Some(EVERYWHERE));
}

#[test]
fn a_session_that_has_ended_is_reported_once() {
    // While connected.
    let server = Server::new();
    let mac = server.connect(CALM);
    let mut socket = server.accept();
    assert_eq!(mac.next(), Some(EVERYWHERE));
    hang_up(&mut socket, CLOSED_SESSION_ENDED);
    assert_eq!(mac.next(), Some(LiveUpdate::SignedOut));
    assert_eq!(mac.next(), None);
    server.assert_no_attempt();

    // When connecting.
    let mac = server.connect(CALM);
    server.refuse("401 Unauthorized");
    assert_eq!(mac.next(), Some(LiveUpdate::SignedOut));
    assert_eq!(mac.next(), None);
    mac.live.check_now();
    server.assert_no_attempt();
}

#[test]
fn a_replaced_connection_waits_the_longest() {
    let server = Server::new();
    let _mac = server.connect(Timing {
        longest_wait: NEVER,
        ..CALM
    });
    hang_up(&mut server.accept(), CLOSED_REPLACED);
    server.assert_no_attempt();
}

#[test]
fn closes_at_once() {
    let server = Server::new();
    let mac = server.connect(CALM);
    let mut socket = server.accept();
    assert_eq!(mac.next(), Some(EVERYWHERE));
    say(&mut socket, "records_changed");
    let started = Instant::now();
    mac.live.close();
    assert_eq!(mac.next(), None);
    assert!(matches!(socket.read(), Ok(Message::Close(_))));
    assert!(started.elapsed() < Duration::from_secs(1));
    server.assert_no_attempt();

    // Between two tries, and in the middle of one.
    let slow = Timing {
        first_wait: NEVER,
        longest_wait: NEVER,
        ..CALM
    };
    let waiting = server.connect(slow);
    server.refuse("503 Service Unavailable");
    let connecting = server.connect(slow);
    let mut stream = server.accept_tcp(PATIENCE).unwrap();
    for mac in [waiting, connecting] {
        mac.live.close();
        assert_eq!(mac.next(), None);
    }
    let mut request = Vec::new();
    // It ends, instead of waiting for an answer.
    stream.read_to_end(&mut request).unwrap();
}

#[test]
fn letting_go_closes_it_too() {
    let server = Server::new();
    let address = format!("http://{}", server.address());
    let live = Live::start(&address, token(), tls::config(), CALM).unwrap();
    let mut socket = server.accept();
    let update = block_on(poll_fn(|context| live.poll_next(context)));
    assert_eq!(update, Some(EVERYWHERE));
    drop(live);
    assert!(matches!(socket.read(), Ok(Message::Close(_))));
}

#[test]
fn waits_grow_and_differ() {
    let mut waits = Waits::new(TIMING);
    let second = Duration::from_secs(1);
    for longest in [1, 2, 4, 8, 16, 32, 64, 128, 256, 300, 300, 300] {
        let wait = waits.next();
        let longest = longest * second;
        assert!(longest / 2 <= wait && wait <= longest, "{wait:?}");
    }
    waits.start_over();
    assert!(waits.next() <= second);
    waits.skip_to_longest();
    assert_ne!(waits.next(), waits.next());
}
