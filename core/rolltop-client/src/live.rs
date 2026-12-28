//! The live connection: a WebSocket on which the server says when there is news.
//! `rolltop_wire` documents the protocol, under "Live connection".
//!
//! [`Live`] keeps one open from a thread of its own, and connects again whenever it is
//! lost. The thread sleeps until something arrives, somebody calls it or a ping is due.
//!
//! News are hints that say where to look. They are put together until somebody asks for
//! them with [`Live::poll_next`], and a quick series of events counts as one.

mod stream;

use std::io::{self, Read, Write};
use std::os::unix::net::UnixStream;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::{Context, Poll, Waker};
use std::thread;
use std::time::{Duration, Instant};

use rolltop_wire::account::SessionToken;
use rolltop_wire::live::{CLOSED_REPLACED, CLOSED_SESSION_ENDED, Event, PATH, PING};
use rustix::event::{PollFd, PollFlags, Timespec, poll};
use rustls::ClientConfig;
use tungstenite::client::IntoClientRequest;
use tungstenite::handshake::HandshakeError;
use tungstenite::http::{HeaderValue, StatusCode, Uri};
use tungstenite::protocol::WebSocketConfig;
use tungstenite::{Message, WebSocket};
use zeroize::Zeroizing;

use crate::{Client, Error, Result, tls};
use stream::Stream;

/// The server's messages are tiny.
const MAX_MESSAGE: usize = 16 * 1024;

/// How long things take. Tests use shorter times.
#[derive(Debug, Clone, Copy)]
struct Timing {
    /// For opening a connection, once the host's address is known.
    connect: Duration,
    /// How long nothing has to arrive before a ping asks whether the server is still there.
    quiet: Duration,
    /// How long the answer to a ping can take.
    answer: Duration,
    /// The same, for the ping after [`Live::check_now`].
    quick_answer: Duration,
    /// How long to wait for more events before reporting one.
    settle: Duration,
    /// The shortest time between two reports, except after connecting.
    between_reports: Duration,
    /// The wait before connecting again doubles from `first_wait` to `longest_wait`.
    first_wait: Duration,
    longest_wait: Duration,
    /// After a connection that lasted this long, it starts at `first_wait` again.
    stable: Duration,
}

const TIMING: Timing = Timing {
    connect: Duration::from_secs(10),
    // Cloudflare answers the ping without waking the account's Durable Object, and doesn't
    // charge for it.
    quiet: Duration::from_secs(30),
    answer: Duration::from_secs(10),
    quick_answer: Duration::from_secs(3),
    settle: Duration::from_millis(200),
    between_reports: Duration::from_secs(1),
    first_wait: Duration::from_secs(1),
    longest_wait: Duration::from_secs(5 * 60),
    stable: Duration::from_secs(60),
};

/// Where there may be something new.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct News {
    /// The account's records, to be pulled.
    pub records: bool,
    /// The letters waiting for this Mac.
    pub letters: bool,
}

impl News {
    /// After connecting: anything can have happened before.
    const EVERYWHERE: Self = Self {
        records: true,
        letters: true,
    };

    fn of(event: Event) -> Self {
        Self {
            records: event == Event::RecordsChanged,
            letters: event == Event::LetterWaiting,
        }
    }

    fn is_empty(self) -> bool {
        self == Self::default()
    }

    fn add(&mut self, other: Self) {
        self.records |= other.records;
        self.letters |= other.letters;
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LiveUpdate {
    News(News),
    /// The session has ended: another Mac changed the password, for example. This is the
    /// last update.
    SignedOut,
}

/// Keeps a session's live connection open until it is closed or dropped, or the session
/// ends.
pub struct Live(Arc<Shared>);

impl Client {
    /// Starts connecting, and returns at once. A session has one live connection, so close
    /// an earlier one first.
    pub fn live(&self, token: SessionToken) -> Result<Live> {
        Live::start(self.0.server(), token, tls::config(), TIMING)
    }
}

impl Live {
    fn start(
        server: &str,
        token: SessionToken,
        tls: Arc<ClientConfig>,
        timing: Timing,
    ) -> Result<Self> {
        let server: Uri = server.parse().map_err(|_| Error::InvalidServer)?;
        let no_thread = |error: io::Error| Error::Connection(error.to_string());
        let (bell, ear) = UnixStream::pair().map_err(no_thread)?;
        for end in [&bell, &ear] {
            end.set_nonblocking(true).map_err(no_thread)?;
        }
        let shared = Arc::new(Shared {
            state: Mutex::default(),
            bell,
            ear,
        });
        let connector = Connector {
            shared: shared.clone(),
            server,
            token,
            tls,
            timing,
        };
        thread::Builder::new()
            .name("rolltop-live".into())
            .spawn(move || connector.run())
            .map_err(no_thread)?;
        Ok(Self(shared))
    }

    /// The next update, or `None` once there won't be any more. Each time it has connected,
    /// that is news everywhere, because events may have been missed before.
    ///
    /// Whatever arrives between two calls is one update.
    pub fn poll_next(&self, context: &mut Context<'_>) -> Poll<Option<LiveUpdate>> {
        let mut state = self.0.lock();
        if state.is_closed {
            return Poll::Ready(None);
        }
        if state.is_signed_out {
            state.is_closed = true;
            return Poll::Ready(Some(LiveUpdate::SignedOut));
        }
        if !state.news.is_empty() {
            let news = std::mem::take(&mut state.news);
            return Poll::Ready(Some(LiveUpdate::News(news)));
        }
        if !(state.waiting.iter()).any(|waker| waker.will_wake(context.waker())) {
            state.waiting.push(context.waker().clone());
        }
        Poll::Pending
    }

    /// For when the Mac has woken up or the network is back. If there is no connection, this
    /// tries at once. If there is, it finds out within seconds whether it still works.
    pub fn check_now(&self) {
        self.0.call(|state| state.should_check = true);
    }

    /// Closes the connection at once. There are no more updates, not even those that
    /// nobody has asked for yet.
    pub fn close(&self) {
        self.0.call(|state| state.is_closed = true);
        self.0.wake_waiting();
    }
}

impl Drop for Live {
    fn drop(&mut self) {
        self.close();
    }
}

/// What the thread and its owner share.
struct Shared {
    state: Mutex<State>,
    /// A byte in here wakes up the thread.
    bell: UnixStream,
    /// The other end. It is here so that it outlives the thread: writing to a bell without
    /// one can raise SIGPIPE, which would end the app.
    ear: UnixStream,
}

#[derive(Default)]
struct State {
    /// Not yet asked for.
    news: News,
    is_signed_out: bool,
    is_closed: bool,
    should_check: bool,
    waiting: Vec<Waker>,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Changes something that the thread has to know at once.
    fn call(&self, change: impl FnOnce(&mut State)) {
        change(&mut self.lock());
        // If the bell is full, the thread is about to wake up anyway.
        let _ = (&self.bell).write(&[0]);
    }

    /// Changes something that [`Live::poll_next`] returns.
    fn report(&self, change: impl FnOnce(&mut State)) {
        change(&mut self.lock());
        self.wake_waiting();
    }

    fn wake_waiting(&self) {
        let waiting = std::mem::take(&mut self.lock().waiting);
        // Not while the state is locked: a waker can run anything.
        waiting.into_iter().for_each(Waker::wake);
    }
}

/// Why there is no connection.
#[derive(Debug, PartialEq)]
enum End {
    /// By [`Live::close`].
    Closed,
    SessionEnded,
    /// Another connection of the same session has taken its place.
    Replaced,
    /// Anything else, from a server that can't be reached to one that went quiet.
    Lost,
}

impl From<io::Error> for End {
    fn from(_: io::Error) -> Self {
        Self::Lost
    }
}

/// What the thread works with.
struct Connector {
    shared: Arc<Shared>,
    server: Uri,
    token: SessionToken,
    tls: Arc<ClientConfig>,
    timing: Timing,
}

impl Connector {
    fn run(self) {
        let mut waits = Waits::new(self.timing);
        loop {
            let end = match self.connect() {
                Ok(socket) => {
                    let opened = Instant::now();
                    let end = self.listen(socket);
                    if opened.elapsed() >= self.timing.stable {
                        waits.start_over();
                    }
                    end
                }
                Err(end) => end,
            };
            match end {
                End::Closed => return,
                End::SessionEnded => {
                    return self.shared.report(|state| state.is_signed_out = true);
                }
                // Two copies of the app would otherwise take turns every second.
                End::Replaced => waits.skip_to_longest(),
                End::Lost => {}
            }
            match self.pause(waits.next()) {
                Ok(true) => waits.start_over(),
                Ok(false) => {}
                Err(_) => return,
            }
        }
    }

    /// Waits before the next try. Returns early with `true` if that should be now.
    fn pause(&self, time: Duration) -> Result<bool, End> {
        let until = Instant::now() + time;
        while Instant::now() < until {
            if self.answer_call()? {
                return Ok(true);
            }
            self.sleep(None, until)?;
        }
        Ok(false)
    }

    fn connect(&self) -> Result<WebSocket<Stream>, End> {
        let stream = Stream::connect(&self.server, &self.tls, self.timing.connect)?;
        let until = Instant::now() + self.timing.connect;
        let config = WebSocketConfig::default()
            .read_buffer_size(4 * 1024)
            .write_buffer_size(0)
            .max_message_size(Some(MAX_MESSAGE))
            .max_frame_size(Some(MAX_MESSAGE));
        // It may have been closed meanwhile. Then the server doesn't get to see the token.
        self.stop_if_closed()?;
        let mut result =
            tungstenite::client::client_with_config(self.request()?, stream, Some(config));
        loop {
            match result {
                Ok((socket, _)) => return Ok(socket),
                Err(HandshakeError::Interrupted(half)) => {
                    if Instant::now() >= until {
                        return Err(End::Lost);
                    }
                    self.sleep(Some(half.get_ref().get_ref()), until)?;
                    self.stop_if_closed()?;
                    result = half.handshake();
                }
                // Only Rolltop's server can answer here, so this doesn't need the body,
                // which may not have arrived yet.
                Err(HandshakeError::Failure(tungstenite::Error::Http(answer)))
                    if answer.status() == StatusCode::UNAUTHORIZED =>
                {
                    return Err(End::SessionEnded);
                }
                Err(HandshakeError::Failure(_)) => return Err(End::Lost),
            }
        }
    }

    fn request(&self) -> Result<tungstenite::handshake::client::Request, End> {
        let scheme = if stream::is_encrypted(&self.server) {
            "wss"
        } else {
            "ws"
        };
        let host = self.server.authority().ok_or(End::Lost)?;
        let mut request = format!("{scheme}://{host}{PATH}")
            .into_client_request()
            .map_err(|_| End::Lost)?;
        let token = Zeroizing::new(format!("Bearer {}", self.token.to_text()));
        let mut token = HeaderValue::from_str(&token).map_err(|_| End::Lost)?;
        token.set_sensitive(true);
        let headers = request.headers_mut();
        headers.insert("Authorization", token);
        let agent = concat!("Rolltop/", env!("CARGO_PKG_VERSION"));
        headers.insert("User-Agent", HeaderValue::from_static(agent));
        Ok(request)
    }

    /// Reports what the server says, until the connection ends.
    fn listen(&self, mut socket: WebSocket<Stream>) -> End {
        let mut agenda = Agenda::new(self.timing);
        self.report(News::EVERYWHERE);
        let end = loop {
            if let Err(end) = self.listen_once(&mut socket, &mut agenda) {
                break end;
            }
        };
        if end == End::Closed {
            // Says goodbye if that is possible without waiting. Dropping the socket closes
            // the connection in any case.
            let _ = socket.close(None);
        } else {
            self.report(agenda.waiting);
        }
        end
    }

    /// One round: reads what has arrived, does what is due, and sleeps until there is more.
    fn listen_once(&self, socket: &mut WebSocket<Stream>, agenda: &mut Agenda) -> Result<(), End> {
        while let Some(message) = read(socket)? {
            agenda.heard();
            match message {
                // Also an answer to a ping, which isn't an event.
                Message::Text(text) => {
                    if let Ok(event) = serde_json::from_str(&text) {
                        agenda.add(News::of(event));
                    }
                }
                Message::Close(frame) => {
                    // Sends the answer.
                    let _ = socket.flush();
                    return Err(match frame.map(|frame| frame.code.into()) {
                        Some(CLOSED_SESSION_ENDED) => End::SessionEnded,
                        Some(CLOSED_REPLACED) => End::Replaced,
                        _ => End::Lost,
                    });
                }
                _ => {}
            }
        }

        let should_check = self.answer_call()?;
        if let Some(news) = agenda.take_due() {
            self.report(news);
        }
        if agenda.should_ping(should_check)? {
            match socket.send(Message::text(PING)) {
                Err(tungstenite::Error::Io(error)) if error.kind() == io::ErrorKind::WouldBlock => {
                }
                result => result.map_err(|_| End::Lost)?,
            }
        }
        self.sleep(Some(socket.get_ref()), agenda.next_due())
    }

    fn report(&self, news: News) {
        if !news.is_empty() {
            self.shared.report(|state| state.news.add(news));
        }
    }

    /// Whether [`Live::check_now`] was called. Fails if the connection was closed.
    fn answer_call(&self) -> Result<bool, End> {
        let mut state = self.shared.lock();
        if state.is_closed {
            return Err(End::Closed);
        }
        Ok(std::mem::take(&mut state.should_check))
    }

    fn stop_if_closed(&self) -> Result<(), End> {
        if self.shared.lock().is_closed {
            return Err(End::Closed);
        }
        Ok(())
    }

    /// Sleeps until `until`, or until the stream has something to do or the bell rings.
    /// Can also return for no reason.
    fn sleep(&self, stream: Option<&Stream>, until: Instant) -> Result<(), End> {
        let left = until.saturating_duration_since(Instant::now());
        let left = Timespec {
            tv_sec: left.as_secs() as _,
            tv_nsec: left.subsec_nanos() as _,
        };
        let mut sources = vec![PollFd::new(&self.shared.ear, PollFlags::IN)];
        if let Some(stream) = stream {
            let mut wanted = PollFlags::IN;
            if stream.wants_write() {
                wanted |= PollFlags::OUT;
            }
            sources.push(PollFd::new(stream.tcp(), wanted));
        }
        match poll(&mut sources, Some(&left)) {
            Ok(_) | Err(rustix::io::Errno::INTR) => {}
            Err(_) => return Err(End::Lost),
        }
        // Empties the bell. The caller looks at the state next.
        while (&self.shared.ear)
            .read(&mut [0; 64])
            .is_ok_and(|length| length > 0)
        {}
        Ok(())
    }
}

/// The next message, if one has arrived.
fn read(socket: &mut WebSocket<Stream>) -> Result<Option<Message>, End> {
    match socket.read() {
        Ok(message) => Ok(Some(message)),
        Err(tungstenite::Error::Io(error)) if error.kind() == io::ErrorKind::WouldBlock => Ok(None),
        Err(_) => Err(End::Lost),
    }
}

/// When an open connection has something to do.
struct Agenda {
    timing: Timing,
    /// News that wait for more to come.
    waiting: News,
    report_at: Option<Instant>,
    reported_at: Instant,
    heard_at: Instant,
    /// When the answer to a ping has to be there, if there was one.
    answer_by: Option<Instant>,
}

impl Agenda {
    fn new(timing: Timing) -> Self {
        let now = Instant::now();
        Self {
            timing,
            waiting: News::default(),
            report_at: None,
            reported_at: now,
            heard_at: now,
            answer_by: None,
        }
    }

    fn heard(&mut self) {
        self.heard_at = Instant::now();
        self.answer_by = None;
    }

    fn add(&mut self, news: News) {
        if news.is_empty() {
            return;
        }
        self.waiting.add(news);
        self.report_at.get_or_insert(
            (Instant::now() + self.timing.settle)
                .max(self.reported_at + self.timing.between_reports),
        );
    }

    fn take_due(&mut self) -> Option<News> {
        let now = Instant::now();
        self.report_at.take_if(|at| *at <= now)?;
        self.reported_at = now;
        Some(std::mem::take(&mut self.waiting))
    }

    /// Fails if a ping hasn't been answered in time.
    fn should_ping(&mut self, now_please: bool) -> Result<bool, End> {
        let now = Instant::now();
        if self.answer_by.is_some_and(|by| by <= now) {
            return Err(End::Lost);
        }
        let answer_by = if now_please {
            now + self.timing.quick_answer
        } else if self.answer_by.is_none() && self.heard_at + self.timing.quiet <= now {
            now + self.timing.answer
        } else {
            return Ok(false);
        };
        self.answer_by = Some(self.answer_by.map_or(answer_by, |by| by.min(answer_by)));
        Ok(true)
    }

    fn next_due(&self) -> Instant {
        let ping = (self.answer_by).unwrap_or(self.heard_at + self.timing.quiet);
        self.report_at.map_or(ping, |report| report.min(ping))
    }
}

/// How long to wait before each new try.
struct Waits {
    timing: Timing,
    next: Duration,
}

impl Waits {
    fn new(timing: Timing) -> Self {
        Self {
            timing,
            next: timing.first_wait,
        }
    }

    fn start_over(&mut self) {
        self.next = self.timing.first_wait;
    }

    fn skip_to_longest(&mut self) {
        self.next = self.timing.longest_wait;
    }

    /// Between half of the wait and all of it, so that Macs that were cut off together don't
    /// come back together.
    fn next(&mut self) -> Duration {
        let wait = self.next;
        self.next = (wait * 2).min(self.timing.longest_wait);
        wait.mul_f64(rand::random_range(0.5..=1.0))
    }
}

#[cfg(test)]
mod tests;
