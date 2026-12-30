//! What the integration tests share: talking to the Worker in `cf dev`, and signing up
//! with the real protocol. `scripts/test-server.sh` runs them.

// Each test file is a crate of its own, and none uses everything here.
#![allow(dead_code)]

use std::cell::RefCell;
use std::net::TcpStream;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Mutex, MutexGuard};
use std::time::Duration;

use rolltop_crypto::{AccountMasterKey, RecordKey, RecoveryKey, open_record, seal_record};
use rolltop_wire::account::*;
use rolltop_wire::live::{self, Event};
use rolltop_wire::opaque::*;
use rolltop_wire::{Address, ApiError, Identity, Name};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use tungstenite::WebSocket;
use tungstenite::client::IntoClientRequest;
use tungstenite::stream::MaybeTlsStream;

pub const PASSWORD: &str = "correct horse battery staple";

// ---- Talking to the server ----

pub fn variable(name: &str) -> String {
    std::env::var(name).unwrap_or_else(|_| panic!("{name} isn't set; run scripts/test-server.sh"))
}

thread_local! {
    static SERVER: RefCell<&'static str> = const { RefCell::new("ROLLTOP_TEST_SERVER") };
}

pub fn server() -> String {
    variable(SERVER.with_borrow(|name| *name))
}

/// The server whose database can only have 4 MB, and all its vaults together too, empty as at
/// the start. The rest of this thread's requests go there. Only one test can have it at a
/// time: one in `space.rs`, and those in `admin/`.
pub struct SmallServer(#[allow(dead_code)] MutexGuard<'static, ()>);

impl SmallServer {
    pub fn take() -> Self {
        static TURN: Mutex<()> = Mutex::new(());
        let turn = TURN.lock().unwrap_or_else(|error| error.into_inner());
        SERVER.set("ROLLTOP_TEST_SMALL_SERVER");
        // Whichever test had it last, also in another test program, may have left it full.
        // What belongs to an account goes with it, and `deleted_accounts` gets its id.
        for table in [
            "accounts",
            "deleted_accounts",
            "attempts",
            "rate_limits",
            "letter_counters",
            "letters_by_day",
        ] {
            sql(&format!("DELETE FROM {table}"));
        }
        assert_eq!(sql("SELECT bytes FROM vaults_total"), [[json!(0)]]);
        Self(turn)
    }
}

thread_local! {
    /// The IP address this thread's requests seem to come from. `cf dev` believes the
    /// header; Cloudflare replaces it.
    pub static ADDRESS: RefCell<String> = RefCell::new(new_address());
}

/// An address that nothing else uses, so tests don't use up each other's attempts. The
/// first letter of the test program's name keeps the programs apart.
pub fn new_address() -> String {
    static NEXT: AtomicU32 = AtomicU32::new(0);
    let program = env!("CARGO_CRATE_NAME").as_bytes()[0];
    let n = NEXT.fetch_add(1, Ordering::Relaxed);
    format!("10.{program}.{}.{}", n / 256, n % 256)
}

/// Makes the rest of this thread's requests come from there.
pub fn move_to(address: impl Into<String>) {
    ADDRESS.set(address.into());
}

pub struct Answer {
    pub status: u16,
    pub headers: Vec<String>,
    pub body: String,
}

pub fn send(method: &str, url: &str, token: Option<&str>, body: &str) -> Answer {
    let agent: ureq::Agent = ureq::Agent::config_builder()
        .http_status_as_error(false)
        .build()
        .into();
    let mut request = ureq::http::Request::builder()
        .method(method)
        .uri(url)
        .header("Content-Type", "application/json")
        .header("CF-Connecting-IP", ADDRESS.with_borrow(String::clone));
    if let Some(token) = token {
        request = request.header("Authorization", format!("Bearer {token}"));
    }
    let mut response = agent.run(request.body(body.to_string()).unwrap()).unwrap();
    let mut headers: Vec<_> = response.headers().keys().map(|k| k.to_string()).collect();
    headers.sort();
    Answer {
        status: response.status().as_u16(),
        headers,
        body: response.body_mut().read_to_string().unwrap(),
    }
}

/// Reads an answer as the app does, and checks that status and body agree.
pub fn parse<A: DeserializeOwned>(answer: &Answer) -> Result<A, ApiError> {
    if answer.status == 200 {
        return Ok(serde_json::from_str(&answer.body).unwrap());
    }
    let error: ApiError = serde_json::from_str(&answer.body).unwrap();
    assert_eq!(error.http_status(), answer.status);
    Err(error)
}

pub fn post<A: DeserializeOwned>(path: &str, body: &impl Serialize) -> Result<A, ApiError> {
    let body = serde_json::to_string(body).unwrap();
    parse(&send("POST", &(server() + path), None, &body))
}

pub fn post_as<A: DeserializeOwned>(
    session: &Session,
    path: &str,
    body: &impl Serialize,
) -> Result<A, ApiError> {
    let body = serde_json::to_string(body).unwrap();
    let token = session.token.to_text();
    parse(&send("POST", &(server() + path), Some(&token), &body))
}

/// Runs SQL in the local database and returns the rows, with blobs as hex if the query
/// says so.
pub fn sql(query: &str) -> Vec<Vec<Value>> {
    let url = server()
        + "/cdn-cgi/local/explorer/api/d1/database/"
        + &variable("ROLLTOP_TEST_DATABASE")
        + "/raw";
    let answer = send("POST", &url, None, &json!({ "sql": query }).to_string());
    assert_eq!(answer.status, 200, "{}", answer.body);
    let answer: Value = serde_json::from_str(&answer.body).unwrap();
    serde_json::from_value(answer["result"][0]["results"]["rows"].clone()).unwrap()
}

/// The same in an account's Durable Object of this class.
pub fn object_sql(class: &str, account: &AccountId, query: &str) -> Vec<Vec<Value>> {
    let api = server() + "/cdn-cgi/local/explorer/api/workers/durable_objects/namespaces";
    let answer = send("GET", &api, None, "");
    let answer: Value = serde_json::from_str(&answer.body).unwrap();
    let namespaces = answer["result"].as_array().unwrap();
    let namespace = namespaces.iter().find(|n| n["class"] == class).unwrap();
    let url = format!("{api}/{}/query", namespace["id"].as_str().unwrap());
    let body = json!({
        "durable_object_name": account.to_text(),
        "queries": [{ "sql": query }],
    });
    let answer = send("POST", &url, None, &body.to_string());
    assert_eq!(answer.status, 200, "{}", answer.body);
    let answer: Value = serde_json::from_str(&answer.body).unwrap();
    serde_json::from_value(answer["result"][0]["rows"].clone()).unwrap()
}

pub fn vault_sql(session: &Session, query: &str) -> Vec<Vec<Value>> {
    object_sql("Vault", &session.account_id, query)
}

/// Runs what the server does every hour.
pub fn run_hourly_job() {
    let url = server() + "/cdn-cgi/local/scheduled";
    assert_eq!(send("GET", &url, None, "").status, 200);
}

/// Waits for something that happens a little after the server has answered.
pub fn wait_until(what: &str, is_true: impl Fn() -> bool) {
    let is_done = (0..100).any(|_| {
        let is_true = is_true();
        if !is_true {
            std::thread::sleep(Duration::from_millis(50));
        }
        is_true
    });
    assert!(is_done, "{what}");
}

pub fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02X}")).collect()
}

// ---- The app's part ----

/// An identity that no other test uses, in any of the test programs.
pub fn new_identity() -> Identity {
    static NEXT: AtomicU32 = AtomicU32::new(0);
    let number = NEXT.fetch_add(1, Ordering::Relaxed);
    let name = format!("Ada Lovelace {} {number}", env!("CARGO_CRATE_NAME"));
    identity(&name, "12 St James's Square, London")
}

pub fn identity(name: &str, address: &str) -> Identity {
    Identity::of(&Name::new(name).unwrap(), &Address::new(address).unwrap())
}

pub fn wrapped(bytes: Vec<u8>) -> WrappedKey {
    WrappedKey::new(bytes).unwrap()
}

/// Everything the app has after sign-up.
pub struct Account {
    pub identity: Identity,
    pub session: Session,
    pub recovery_key: RecoveryKey,
    /// A note encrypted before there was an account.
    pub note: Vec<u8>,
}

impl Account {
    /// Checks that these keys, from any flow, open the note made before sign-up.
    pub fn assert_opens_note(&self, amk: &AccountMasterKey, wrapped_vault_key: &WrappedKey) {
        let vault_key = amk.unwrap_vault_key(wrapped_vault_key.as_bytes()).unwrap();
        let note = open_record(&vault_key, &[1; 16], 1, &self.note).unwrap();
        assert_eq!(note, b"Dear Charles");
    }

    pub fn proof(&self) -> RecoveryProof {
        RecoveryProof::new(self.recovery_key.proof().as_bytes().to_vec()).unwrap()
    }
}

/// Does everything for a sign-up except sending the last request.
pub fn prepare_sign_up(
    identity: &Identity,
    password: &str,
) -> Result<(SignUpFinishRequest, RecoveryKey, Vec<u8>), ApiError> {
    let start = ClientRegistration::start(&mut OsRng, password.as_bytes()).unwrap();
    let answer: SignUpStartResponse = post(
        path::SIGN_UP_START,
        &SignUpStartRequest {
            identity: identity.clone(),
            registration_request: Message(start.message),
        },
    )?;
    let finish = start
        .state
        .finish(
            &mut OsRng,
            password.as_bytes(),
            answer.registration_response.0,
            client_registration_parameters(),
        )
        .unwrap();

    let (vault_key, recovery_key) = (RecordKey::generate(), RecoveryKey::generate());
    let note = seal_record(&vault_key, &[1; 16], 1, b"Dear Charles");
    let amk = AccountMasterKey::generate();
    let request = SignUpFinishRequest {
        identity: identity.clone(),
        registration_upload: Message(finish.message),
        amk_wrapped_by_password: wrapped(amk.wrap_with_password(&finish.export_key).unwrap()),
        amk_wrapped_by_recovery_key: wrapped(amk.wrap_with_recovery_key(&recovery_key)),
        recovery_verifier: RecoveryVerifier::new(recovery_key.proof().verifier().to_vec()).unwrap(),
        wrapped_vault_key: wrapped(amk.wrap_vault_key(&vault_key)),
    };
    Ok((request, recovery_key, note))
}

pub fn sign_up(identity: Identity) -> Account {
    let (request, recovery_key, note) = prepare_sign_up(&identity, PASSWORD).unwrap();
    let answer: SignUpFinishResponse = post(path::SIGN_UP_FINISH, &request).unwrap();
    Account {
        identity,
        session: answer.session,
        recovery_key,
        note,
    }
}

/// Makes an account as old as if it had signed up that long ago.
pub fn make_older(session: &Session, days: u32) {
    sql(&format!(
        "UPDATE accounts SET created_at = created_at - {days} * 86400 WHERE hex(id) = '{}'",
        hex(session.account_id.as_bytes())
    ));
}

#[derive(Debug, PartialEq)]
pub enum SignInError {
    /// The app found out by itself, before the last request.
    WrongPassword,
    Server(ApiError),
}

pub fn start_sign_in(identity: &Identity, password: &str) -> (ClientLogin, SignInStartResponse) {
    let start = ClientLogin::start(&mut OsRng, password.as_bytes()).unwrap();
    let request = SignInStartRequest {
        identity: identity.clone(),
        credential_request: Message(start.message),
    };
    (start.state, post(path::SIGN_IN_START, &request).unwrap())
}

/// The last request of a sign-in, and the export key.
pub fn prove_password(
    (state, answer): (ClientLogin, SignInStartResponse),
    password: &str,
) -> Result<(SignInFinishRequest, Vec<u8>), SignInError> {
    let finish = state
        .finish(
            &mut OsRng,
            password.as_bytes(),
            answer.credential_response.0,
            client_login_parameters(),
        )
        .map_err(|_| SignInError::WrongPassword)?;
    let request = SignInFinishRequest {
        attempt: answer.attempt,
        credential_finalization: Message(finish.message),
    };
    Ok((request, finish.export_key.to_vec()))
}

pub fn sign_in(
    identity: &Identity,
    password: &str,
) -> Result<(SignInFinishResponse, AccountMasterKey), SignInError> {
    let (request, export_key) = prove_password(start_sign_in(identity, password), password)?;
    let answer: SignInFinishResponse =
        post(path::SIGN_IN_FINISH, &request).map_err(SignInError::Server)?;
    let amk = AccountMasterKey::unwrap_with_password(
        &export_key,
        answer.amk_wrapped_by_password.as_bytes(),
    )
    .unwrap();
    Ok((answer, amk))
}

pub fn sign_out(session: &Session) -> Result<SignOutResponse, ApiError> {
    post_as(session, path::SIGN_OUT, &SignOutRequest {})
}

/// Whether the server still accepts a session. Starting a password change needs one and
/// changes nothing.
pub fn is_valid(session: &Session) -> bool {
    match start_change(session, "x", "y").2 {
        Ok(_) => true,
        Err(ApiError::Unauthorized) => false,
        Err(error) => panic!("{error:?}"),
    }
}

pub fn start_change(
    session: &Session,
    current: &str,
    new: &str,
) -> (
    ClientLogin,
    ClientRegistration,
    Result<ChangePasswordStartResponse, ApiError>,
) {
    let login = ClientLogin::start(&mut OsRng, current.as_bytes()).unwrap();
    let registration = ClientRegistration::start(&mut OsRng, new.as_bytes()).unwrap();
    let request = ChangePasswordStartRequest {
        credential_request: Message(login.message),
        registration_request: Message(registration.message),
    };
    let answer = post_as(session, path::CHANGE_PASSWORD_START, &request);
    (login.state, registration.state, answer)
}

/// Does everything for a password change except sending the last request.
pub fn prepare_change(session: &Session, current: &str, new: &str) -> ChangePasswordFinishRequest {
    let (login, registration, answer) = start_change(session, current, new);
    let answer = answer.unwrap();
    let login = login
        .finish(
            &mut OsRng,
            current.as_bytes(),
            answer.credential_response.0,
            client_login_parameters(),
        )
        .unwrap();
    let amk = AccountMasterKey::unwrap_with_password(
        &login.export_key,
        answer.amk_wrapped_by_password.as_bytes(),
    )
    .unwrap();
    let (registration_upload, amk_wrapped_by_password) =
        register_again(registration, new, answer.registration_response, &amk);
    ChangePasswordFinishRequest {
        attempt: answer.attempt,
        credential_finalization: Message(login.message),
        registration_upload,
        amk_wrapped_by_password,
    }
}

pub fn register_again(
    state: ClientRegistration,
    password: &str,
    answer: Message<RegistrationResponse>,
    amk: &AccountMasterKey,
) -> (Message<RegistrationUpload>, WrappedKey) {
    let finish = state
        .finish(
            &mut OsRng,
            password.as_bytes(),
            answer.0,
            client_registration_parameters(),
        )
        .unwrap();
    let amk = wrapped(amk.wrap_with_password(&finish.export_key).unwrap());
    (Message(finish.message), amk)
}

pub fn start_reset(
    identity: &Identity,
    recovery_proof: RecoveryProof,
    new: &str,
) -> (
    ClientRegistration,
    Result<ResetPasswordStartResponse, ApiError>,
) {
    let start = ClientRegistration::start(&mut OsRng, new.as_bytes()).unwrap();
    let request = ResetPasswordStartRequest {
        identity: identity.clone(),
        recovery_proof,
        registration_request: Message(start.message),
    };
    (start.state, post(path::RESET_PASSWORD_START, &request))
}

// ---- The live connection ----

/// A Mac's live connection.
pub struct Socket(pub WebSocket<MaybeTlsStream<TcpStream>>);

impl Socket {
    pub fn open(session: &Session) -> Result<Self, u16> {
        let url = server().replace("http:", "ws:") + live::PATH;
        let mut request = url.into_client_request().unwrap();
        let token = format!("Bearer {}", session.token.to_text());
        let headers = request.headers_mut();
        headers.insert("Authorization", token.parse().unwrap());
        match tungstenite::connect(request) {
            Ok((socket, _)) => {
                if let MaybeTlsStream::Plain(stream) = socket.get_ref() {
                    stream
                        .set_read_timeout(Some(Duration::from_secs(10)))
                        .unwrap();
                }
                Ok(Self(socket))
            }
            Err(tungstenite::Error::Http(response)) => Err(response.status().as_u16()),
            Err(error) => panic!("{error}"),
        }
    }

    /// The next text message.
    pub fn text(&mut self) -> String {
        match self.0.read().unwrap() {
            tungstenite::Message::Text(text) => text.to_string(),
            other => panic!("{other:?}"),
        }
    }

    pub fn event(&mut self) -> Event {
        serde_json::from_str(&self.text()).unwrap()
    }

    /// Checks that nothing has been sent: the answer to a ping comes first.
    pub fn assert_quiet(&mut self) {
        self.0.send(tungstenite::Message::text(live::PING)).unwrap();
        assert_eq!(self.text(), live::PONG);
    }

    pub fn close_code(&mut self) -> u16 {
        match self.0.read().unwrap() {
            tungstenite::Message::Close(Some(frame)) => frame.code.into(),
            other => panic!("{other:?}"),
        }
    }
}

// ---- Rate limits ----

/// Lets time pass for every counter. Each test that uses a limit up holds the guard, so
/// that no other gives its attempts back. The rest don't come near a limit.
pub struct Clock(#[allow(dead_code)] MutexGuard<'static, ()>);

impl Clock {
    pub fn hold() -> Self {
        static CLOCK: Mutex<()> = Mutex::new(());
        Self(CLOCK.lock().unwrap_or_else(|error| error.into_inner()))
    }

    pub fn advance(&self, seconds: u32) {
        sql(&format!(
            "UPDATE rate_limits SET full_at = full_at - {seconds}"
        ));
    }
}

/// How long the server says to wait.
pub fn wait<A: std::fmt::Debug>(result: Result<A, ApiError>) -> u32 {
    match result {
        Err(ApiError::RateLimited {
            retry_after_seconds,
        }) => retry_after_seconds,
        other => panic!("not limited: {other:?}"),
    }
}

/// Checks a wait. The tests themselves take a few seconds of it.
pub fn assert_about(seconds: u32, expected: u32) {
    assert!(
        (expected.saturating_sub(30).max(1)..=expected).contains(&seconds),
        "{seconds}, not about {expected}"
    );
}
