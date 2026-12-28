//! What the integration tests share: talking to the Worker in `cf dev`, and signing up
//! with the real protocol. `scripts/test-server.sh` runs them.

// Each test file is a crate of its own, and none uses everything here.
#![allow(dead_code)]

use std::cell::RefCell;
use std::sync::atomic::{AtomicU32, Ordering};

use rolltop_crypto::{AccountMasterKey, RecordKey, RecoveryKey, open_record, seal_record};
use rolltop_wire::account::*;
use rolltop_wire::opaque::*;
use rolltop_wire::{Address, ApiError, Identity, Name};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};

pub const PASSWORD: &str = "correct horse battery staple";

// ---- Talking to the server ----

pub fn variable(name: &str) -> String {
    std::env::var(name).unwrap_or_else(|_| panic!("{name} isn't set; run scripts/test-server.sh"))
}

pub fn server() -> String {
    variable("ROLLTOP_TEST_SERVER")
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
