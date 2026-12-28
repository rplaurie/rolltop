//! The account flows, with the real protocol and the app's own key hierarchy, against
//! the Worker in `cf dev`. Run them with `scripts/test-server.sh`, which starts the
//! servers with a temporary database and throwaway secrets.

use std::cell::RefCell;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Barrier, Mutex, MutexGuard};
use std::thread;

use rolltop_crypto::{AccountMasterKey, RecordKey, RecoveryKey, open_record, seal_record};
use rolltop_wire::account::*;
use rolltop_wire::opaque::*;
use rolltop_wire::{Address, ApiError, Identity, Name};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};

const PASSWORD: &str = "correct horse battery staple";

// ---- Talking to the server ----

fn variable(name: &str) -> String {
    std::env::var(name).unwrap_or_else(|_| panic!("{name} isn't set; run scripts/test-server.sh"))
}

fn server() -> String {
    variable("ROLLTOP_TEST_SERVER")
}

thread_local! {
    /// The IP address this thread's requests seem to come from. `cf dev` believes the
    /// header; Cloudflare replaces it.
    static ADDRESS: RefCell<String> = RefCell::new(new_address());
}

/// An address that nothing else uses, so tests don't use up each other's attempts.
fn new_address() -> String {
    static NEXT: AtomicU32 = AtomicU32::new(0);
    let n = NEXT.fetch_add(1, Ordering::Relaxed);
    format!("198.18.{}.{}", n / 256, n % 256)
}

/// Makes the rest of this thread's requests come from there.
fn move_to(address: impl Into<String>) {
    ADDRESS.set(address.into());
}

struct Answer {
    status: u16,
    headers: Vec<String>,
    body: String,
}

fn send(method: &str, url: &str, token: Option<&str>, body: &str) -> Answer {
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
fn parse<A: DeserializeOwned>(answer: &Answer) -> Result<A, ApiError> {
    if answer.status == 200 {
        return Ok(serde_json::from_str(&answer.body).unwrap());
    }
    let error: ApiError = serde_json::from_str(&answer.body).unwrap();
    assert_eq!(error.http_status(), answer.status);
    Err(error)
}

fn post<A: DeserializeOwned>(path: &str, body: &impl Serialize) -> Result<A, ApiError> {
    let body = serde_json::to_string(body).unwrap();
    parse(&send("POST", &(server() + path), None, &body))
}

fn post_as<A: DeserializeOwned>(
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
fn sql(query: &str) -> Vec<Vec<Value>> {
    let url = server()
        + "/cdn-cgi/local/explorer/api/d1/database/"
        + &variable("ROLLTOP_TEST_DATABASE")
        + "/raw";
    let answer = send("POST", &url, None, &json!({ "sql": query }).to_string());
    assert_eq!(answer.status, 200, "{}", answer.body);
    let answer: Value = serde_json::from_str(&answer.body).unwrap();
    serde_json::from_value(answer["result"][0]["results"]["rows"].clone()).unwrap()
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02X}")).collect()
}

fn count(session: &Session, table: &str) -> u64 {
    let id = hex(session.account_id.as_bytes());
    let query = format!("SELECT count(*) FROM {table} WHERE hex(account_id) = '{id}'");
    sql(&query)[0][0].as_u64().unwrap()
}

// ---- The app's part ----

/// An identity that no other test uses.
fn new_identity() -> Identity {
    static NEXT: AtomicU32 = AtomicU32::new(0);
    let name = format!("Ada Lovelace {}", NEXT.fetch_add(1, Ordering::Relaxed));
    identity(&name, "12 St James's Square, London")
}

fn identity(name: &str, address: &str) -> Identity {
    Identity::of(&Name::new(name).unwrap(), &Address::new(address).unwrap())
}

fn wrapped(bytes: Vec<u8>) -> WrappedKey {
    WrappedKey::new(bytes).unwrap()
}

/// Everything the app has after sign-up.
struct Account {
    identity: Identity,
    session: Session,
    recovery_key: RecoveryKey,
    /// A note encrypted before there was an account.
    note: Vec<u8>,
}

impl Account {
    /// Checks that these keys, from any flow, open the note made before sign-up.
    fn assert_opens_note(&self, amk: &AccountMasterKey, wrapped_vault_key: &WrappedKey) {
        let vault_key = amk.unwrap_vault_key(wrapped_vault_key.as_bytes()).unwrap();
        let note = open_record(&vault_key, &[1; 16], 1, &self.note).unwrap();
        assert_eq!(note, b"Dear Charles");
    }

    fn proof(&self) -> RecoveryProof {
        RecoveryProof::new(self.recovery_key.proof().as_bytes().to_vec()).unwrap()
    }
}

/// Does everything for a sign-up except sending the last request.
fn prepare_sign_up(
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

fn sign_up(identity: Identity) -> Account {
    let (request, recovery_key, note) = prepare_sign_up(&identity, PASSWORD).unwrap();
    let answer: SignUpFinishResponse = post(path::SIGN_UP_FINISH, &request).unwrap();
    Account {
        identity,
        session: answer.session,
        recovery_key,
        note,
    }
}

#[derive(Debug, PartialEq)]
enum SignInError {
    /// The app found out by itself, before the last request.
    WrongPassword,
    Server(ApiError),
}

fn start_sign_in(identity: &Identity, password: &str) -> (ClientLogin, SignInStartResponse) {
    let start = ClientLogin::start(&mut OsRng, password.as_bytes()).unwrap();
    let request = SignInStartRequest {
        identity: identity.clone(),
        credential_request: Message(start.message),
    };
    (start.state, post(path::SIGN_IN_START, &request).unwrap())
}

/// The last request of a sign-in, and the export key.
fn prove_password(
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

fn sign_in(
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

fn sign_out(session: &Session) -> Result<SignOutResponse, ApiError> {
    post_as(session, path::SIGN_OUT, &SignOutRequest {})
}

/// Whether the server still accepts a session. Starting a password change needs one and
/// changes nothing.
fn is_valid(session: &Session) -> bool {
    match start_change(session, "x", "y").2 {
        Ok(_) => true,
        Err(ApiError::Unauthorized) => false,
        Err(error) => panic!("{error:?}"),
    }
}

fn start_change(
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
fn prepare_change(session: &Session, current: &str, new: &str) -> ChangePasswordFinishRequest {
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

fn register_again(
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

fn start_reset(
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

/// Sends the same request 8 times at once.
fn at_once<A: DeserializeOwned + Send>(
    path: &str,
    session: Option<&Session>,
    body: &(impl Serialize + Sync),
) -> Vec<Result<A, ApiError>> {
    let address = ADDRESS.with_borrow(String::clone);
    many_at_once(&[(); 8].map(|()| address.clone()), path, session, body)
}

/// Sends the same request at once from each of these addresses.
fn many_at_once<A: DeserializeOwned + Send>(
    addresses: &[String],
    path: &str,
    session: Option<&Session>,
    body: &(impl Serialize + Sync),
) -> Vec<Result<A, ApiError>> {
    let barrier = &Barrier::new(addresses.len());
    thread::scope(|scope| {
        let threads: Vec<_> = addresses
            .iter()
            .map(|address| {
                scope.spawn(move || {
                    move_to(address);
                    barrier.wait();
                    match session {
                        Some(session) => post_as(session, path, body),
                        None => post(path, body),
                    }
                })
            })
            .collect();
        threads.into_iter().map(|t| t.join().unwrap()).collect()
    })
}

/// The one success among the results. All others must have failed with `error`.
fn only_success<A: std::fmt::Debug>(results: Vec<Result<A, ApiError>>, error: ApiError) -> A {
    let (won, lost): (Vec<_>, Vec<_>) = results.into_iter().partition(Result::is_ok);
    assert_eq!(won.len(), 1);
    assert!(lost.into_iter().all(|r| r.unwrap_err() == error));
    won.into_iter().next().unwrap().unwrap()
}

// ---- Tests ----

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn sign_up_then_sign_in_then_sign_out() {
    let account = sign_up(new_identity());
    let (first, amk) = sign_in(&account.identity, PASSWORD).unwrap();
    account.assert_opens_note(&amk, &first.wrapped_vault_key);
    assert_eq!(first.session.account_id, account.session.account_id);
    assert_ne!(first.session.token, account.session.token);

    // Signing out ends that session only.
    assert!(is_valid(&first.session));
    sign_out(&first.session).unwrap();
    assert!(!is_valid(&first.session));
    assert_eq!(sign_out(&first.session), Err(ApiError::Unauthorized));
    assert!(is_valid(&account.session));
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_taken_name_and_address_cannot_sign_up() {
    let address = "1 Dorset Street, London";
    let (request, ..) = prepare_sign_up(&identity("Charles Babbage", address), PASSWORD).unwrap();
    post::<SignUpFinishResponse>(path::SIGN_UP_FINISH, &request).unwrap();

    // Written differently, it is the same pair.
    let same = identity("charles  BABBAGE ", "1 dorset street,london");
    let error = prepare_sign_up(&same, "another password").err();
    assert_eq!(error, Some(ApiError::IdentityTaken));
    // Skipping the first step doesn't help.
    let again = post::<SignUpFinishResponse>(path::SIGN_UP_FINISH, &request);
    assert_eq!(again, Err(ApiError::IdentityTaken));

    // Only the pair has to be unique.
    for other in [
        identity("Charles Babbage", "2 Dorset Street, London"),
        identity("Georgiana Babbage", address),
    ] {
        let start = ClientRegistration::start(&mut OsRng, b"password").unwrap();
        let request = SignUpStartRequest {
            identity: other,
            registration_request: Message(start.message),
        };
        post::<SignUpStartResponse>(path::SIGN_UP_START, &request).unwrap();
    }
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn simultaneous_sign_ups_make_one_account() {
    let identity = new_identity();
    let (request, ..) = prepare_sign_up(&identity, PASSWORD).unwrap();
    let before =
        sql("SELECT count(*) FROM sessions WHERE account_id NOT IN (SELECT id FROM accounts)");
    let results = at_once::<SignUpFinishResponse>(path::SIGN_UP_FINISH, None, &request);
    let winner = only_success(results, ApiError::IdentityTaken);
    // The account that exists is the winner's, and the losers left no session behind.
    let (signed_in, _) = sign_in(&identity, PASSWORD).unwrap();
    assert_eq!(signed_in.session.account_id, winner.session.account_id);
    assert_eq!(count(&winner.session, "sessions"), 2);
    let after =
        sql("SELECT count(*) FROM sessions WHERE account_id NOT IN (SELECT id FROM accounts)");
    assert_eq!(before, after);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_missing_account_looks_like_a_wrong_password() {
    let identities = [sign_up(new_identity()).identity, new_identity()];
    let wrong = "wrong password";

    // The app can't tell them apart.
    for identity in &identities {
        let result = sign_in(identity, wrong).err();
        assert_eq!(result, Some(SignInError::WrongPassword));
    }

    // Neither can someone who looks at the answers.
    let start = ClientLogin::start(&mut OsRng, wrong.as_bytes()).unwrap();
    let mut shapes = Vec::new();
    for identity in &identities {
        let request = json!(SignInStartRequest {
            identity: identity.clone(),
            credential_request: Message(start.message.clone()),
        })
        .to_string();
        let url = server() + path::SIGN_IN_START;
        let answers = [(); 2].map(|()| send("POST", &url, None, &request));
        let parsed = answers
            .each_ref()
            .map(|answer| parse::<SignInStartResponse>(answer).unwrap());

        // The first 32 bytes, the OPRF's answer, depend only on the account and the
        // question. If they changed for a missing account, that would show it.
        let parts = parsed
            .each_ref()
            .map(|answer| answer.credential_response.0.to_bytes());
        assert_eq!(parts[0][..32], parts[1][..32]);
        assert_ne!(parts[0][32..], parts[1][32..]);

        // A made-up proof fails in the same way.
        let forged = SignInFinishRequest {
            attempt: parsed[0].attempt.clone(),
            credential_finalization: Message(CredentialFinalization::from_bytes(&[7; 64]).unwrap()),
        };
        let url = server() + path::SIGN_IN_FINISH;
        let finish = send("POST", &url, None, &json!(forged).to_string());
        assert_eq!(
            parse::<SignInFinishResponse>(&finish),
            Err(ApiError::InvalidCredentials)
        );

        let [answer, _] = answers;
        let fields: Value = serde_json::from_str(&answer.body).unwrap();
        let fields: Vec<_> = fields.as_object().unwrap().keys().cloned().collect();
        shapes.push((
            (answer.status, answer.headers, answer.body.len(), fields),
            (finish.status, finish.headers, finish.body),
        ));
    }
    assert_eq!(shapes[0], shapes[1]);

    // The two rows left over look alike, too.
    let rows = sql(
        "SELECT DISTINCT typeof(id_hash), length(id_hash), typeof(account_id),
           length(account_id), typeof(login_state), length(login_state)
         FROM attempts WHERE kind = 'sign_in'",
    );
    assert_eq!(rows.len(), 1);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn an_attempt_works_once_and_not_for_long() {
    let account = sign_up(new_identity());
    let identity = &account.identity;
    let prove = || prove_password(start_sign_in(identity, PASSWORD), PASSWORD).unwrap();
    let finish =
        |request: &SignInFinishRequest| post::<SignInFinishResponse>(path::SIGN_IN_FINISH, request);

    // Once, also when used several times at the same moment.
    let (request, _) = prove();
    let results = at_once(path::SIGN_IN_FINISH, None, &request);
    only_success::<SignInFinishResponse>(results, ApiError::AttemptExpired);

    // A failed proof uses it up.
    let (request, _) = prove();
    let mut forged = request.clone();
    forged.credential_finalization = Message(CredentialFinalization::from_bytes(&[7; 64]).unwrap());
    assert_eq!(finish(&forged), Err(ApiError::InvalidCredentials));
    assert_eq!(finish(&request), Err(ApiError::AttemptExpired));

    // Only in the flow it was made for.
    let (request, _) = prove();
    let registration = prepare_change(&account.session, PASSWORD, "new password");
    let reset = ResetPasswordFinishRequest {
        attempt: request.attempt.clone(),
        registration_upload: registration.registration_upload,
        amk_wrapped_by_password: registration.amk_wrapped_by_password,
    };
    let result = post::<ResetPasswordFinishResponse>(path::RESET_PASSWORD_FINISH, &reset);
    assert_eq!(result, Err(ApiError::AttemptExpired));

    // Not after two minutes. The database has the clock, so make the attempt older.
    for (age, expected) in [(100, None), (121, Some(ApiError::AttemptExpired))] {
        let (request, _) = prove();
        sql(&format!(
            "UPDATE attempts SET created_at = created_at - {age} WHERE hex(id_hash) = '{}'",
            hash_hex(request.attempt.as_bytes())
        ));
        assert_eq!(finish(&request).err(), expected, "{age}");
    }
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn changing_the_password_ends_every_other_session() {
    let account = sign_up(new_identity());
    let (other, _) = sign_in(&account.identity, PASSWORD).unwrap();
    let new = "a new password";

    // The app notices a wrong current password, and a made-up proof changes nothing.
    let mut forged = prepare_change(&account.session, PASSWORD, new);
    forged.credential_finalization = Message(CredentialFinalization::from_bytes(&[7; 64]).unwrap());
    let change = |session, request: &ChangePasswordFinishRequest| {
        post_as::<ChangePasswordFinishResponse>(session, path::CHANGE_PASSWORD_FINISH, request)
    };
    assert_eq!(
        change(&account.session, &forged),
        Err(ApiError::InvalidCredentials)
    );
    assert!(is_valid(&other.session));

    // Two changes and a sign-in, all begun with the old password.
    let request = prepare_change(&account.session, PASSWORD, new);
    let too_late = prepare_change(&other.session, PASSWORD, "yet another password");
    let old_sign_in = prove_password(start_sign_in(&account.identity, PASSWORD), PASSWORD).unwrap();

    // Another account can't use the attempt, and trying uses it up.
    let stranger = sign_up(new_identity());
    let stolen = prepare_change(&account.session, PASSWORD, new);
    assert_eq!(
        change(&stranger.session, &stolen),
        Err(ApiError::AttemptExpired)
    );

    let changed = change(&account.session, &request).unwrap();
    assert_eq!(changed.session.account_id, account.session.account_id);
    assert!(is_valid(&changed.session));
    for old in [&account.session, &other.session] {
        assert!(!is_valid(old));
    }
    assert_eq!(count(&changed.session, "sessions"), 1);
    assert!(is_valid(&stranger.session));

    // Nothing that began with the old password can finish.
    assert_eq!(
        change(&changed.session, &too_late),
        Err(ApiError::AttemptExpired)
    );
    let result = post::<SignInFinishResponse>(path::SIGN_IN_FINISH, &old_sign_in.0);
    assert_eq!(result, Err(ApiError::AttemptExpired));
    assert_eq!(count(&changed.session, "sessions"), 1);

    let old = sign_in(&account.identity, PASSWORD).err();
    assert_eq!(old, Some(SignInError::WrongPassword));
    let (answer, amk) = sign_in(&account.identity, new).unwrap();
    account.assert_opens_note(&amk, &answer.wrapped_vault_key);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn resetting_the_password_needs_the_recovery_key() {
    let account = sign_up(new_identity());
    let new = "a new password";

    // A wrong recovery key and a missing account get the same answer.
    let wrong = RecoveryProof::new(vec![7; 32]).unwrap();
    for (identity, proof) in [
        (&account.identity, wrong),
        (&new_identity(), account.proof()),
    ] {
        let (_, answer) = start_reset(identity, proof, new);
        assert_eq!(answer, Err(ApiError::InvalidRecovery));
    }

    // The same recovery key works again after a reset.
    let mut sessions = vec![account.session.clone()];
    for password in [new, "and another one"] {
        let (state, answer) = start_reset(&account.identity, account.proof(), password);
        let answer = answer.unwrap();
        let amk = AccountMasterKey::unwrap_with_recovery_key(
            &account.recovery_key,
            answer.amk_wrapped_by_recovery_key.as_bytes(),
        )
        .unwrap();
        let (registration_upload, amk_wrapped_by_password) =
            register_again(state, password, answer.registration_response, &amk);
        let request = ResetPasswordFinishRequest {
            attempt: answer.attempt,
            registration_upload,
            amk_wrapped_by_password,
        };
        let results = at_once(path::RESET_PASSWORD_FINISH, None, &request);
        let answer: ResetPasswordFinishResponse = only_success(results, ApiError::AttemptExpired);
        account.assert_opens_note(&amk, &answer.wrapped_vault_key);

        for old in &sessions {
            assert!(!is_valid(old));
        }
        assert!(is_valid(&answer.session));
        assert_eq!(count(&answer.session, "sessions"), 1);
        sessions.push(answer.session);

        let (answer, amk) = sign_in(&account.identity, password).unwrap();
        account.assert_opens_note(&amk, &answer.wrapped_vault_key);
        sessions.push(answer.session);
    }
    let old = sign_in(&account.identity, PASSWORD).err();
    assert_eq!(old, Some(SignInError::WrongPassword));
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn routes_for_an_account_need_a_session() {
    let unknown = SessionToken::from_bytes([7; 32]).to_text();
    for path in [
        path::SIGN_OUT,
        path::CHANGE_PASSWORD_START,
        path::CHANGE_PASSWORD_FINISH,
    ] {
        for token in [None, Some(""), Some("nonsense"), Some(unknown.as_str())] {
            // Even a request that makes no sense learns only that.
            let answer = send("POST", &(server() + path), token, "nonsense");
            assert_eq!(parse::<Value>(&answer), Err(ApiError::Unauthorized));
        }
    }
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn malformed_requests_are_refused() {
    let account = sign_up(new_identity());
    let token = account.session.token.to_text();
    // Too long for any request, although signing out would accept its contents.
    let long = format!("{{\"unknown\":\"{}\"}}", "A".repeat(10_000));
    for path in [
        path::SIGN_UP_START,
        path::SIGN_UP_FINISH,
        path::SIGN_IN_START,
        path::SIGN_IN_FINISH,
        path::RESET_PASSWORD_START,
        path::RESET_PASSWORD_FINISH,
        path::SIGN_OUT,
        path::CHANGE_PASSWORD_START,
        path::CHANGE_PASSWORD_FINISH,
    ] {
        for body in ["", "nonsense", "[]", "{\"identity\":\"AAAA\"}", &long] {
            // Signing out has no fields, so any small object or list will do there.
            if path == path::SIGN_OUT && serde_json::from_str::<Value>(body).is_ok() && body != long
            {
                continue;
            }
            let answer = send("POST", &(server() + path), Some(&token), body);
            let start = &body[..body.len().min(30)];
            assert_eq!(
                parse::<Value>(&answer),
                Err(ApiError::InvalidRequest),
                "{path} {start}"
            );
        }
    }
    assert!(is_valid(&account.session));
}

/// Looks for everything private in the whole database and in the server's log.
#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn nothing_private_is_stored_or_logged() {
    let (name, address) = ("Mary Somerville", "Burghfield House, Jedburgh");
    let ip = ADDRESS.with_borrow(String::clone);
    let account = sign_up(identity(name, address));
    let (signed_in, _) = sign_in(&account.identity, PASSWORD).unwrap();
    let (_, unfinished) = start_sign_in(&account.identity, PASSWORD);
    start_reset(&account.identity, account.proof(), "new password")
        .1
        .unwrap();
    start_reset(&new_identity(), account.proof(), "new password")
        .1
        .unwrap_err();

    let mut stored = String::new();
    let tables = sql("SELECT name FROM sqlite_schema WHERE type = 'table'");
    for table in tables.iter().map(|row| row[0].as_str().unwrap()) {
        let columns = sql(&format!("SELECT name FROM pragma_table_info('{table}')"));
        for column in columns.iter().map(|row| row[0].as_str().unwrap()) {
            // hex() of text gives the hex of its UTF-8.
            for row in sql(&format!("SELECT hex(\"{column}\") FROM \"{table}\"")) {
                stored += row[0].as_str().unwrap();
                stored.push('\n');
            }
        }
    }
    let log = std::fs::read_to_string(variable("ROLLTOP_TEST_LOG")).unwrap();
    // The checks below mean something only if this finds what is there.
    assert!(stored.contains(&hash_hex(signed_in.session.token.as_bytes())));
    assert!(log.contains(path::SIGN_IN_START), "{log}");

    let lookup_id = sql(&format!(
        "SELECT hex(lookup_id) FROM accounts WHERE hex(id) = '{}'",
        hex(account.session.account_id.as_bytes())
    ));
    let lookup_id = lookup_id[0][0].as_str().unwrap();
    assert!(!log.contains(lookup_id));
    // There are counters for this account, but nothing shows whose they are.
    let counter = format!("SELECT count(*) FROM rate_limits WHERE hex(key) = '{lookup_id}'");
    assert_eq!(sql(&counter)[0][0], 0);
    assert_ne!(sql("SELECT count(*) FROM rate_limits")[0][0], 0);
    for (what, bytes, text) in [
        (
            "identity",
            account.identity.as_bytes().to_vec(),
            account.identity.to_text(),
        ),
        (
            "first token",
            account.session.token.as_bytes().to_vec(),
            account.session.token.to_text(),
        ),
        (
            "second token",
            signed_in.session.token.as_bytes().to_vec(),
            signed_in.session.token.to_text(),
        ),
        (
            "attempt",
            unfinished.attempt.as_bytes().to_vec(),
            unfinished.attempt.to_text(),
        ),
        (
            "recovery proof",
            account.proof().as_bytes().to_vec(),
            account.proof().to_text(),
        ),
        ("name", name.into(), name.into()),
        (
            "normalized name",
            b"marysomerville".into(),
            "marysomerville".into(),
        ),
        ("address", address.into(), address.into()),
        (
            "IP address",
            ip.parse::<std::net::Ipv4Addr>().unwrap().octets().to_vec(),
            ip.clone(),
        ),
        (
            "normalized address",
            b"burghfieldhouse,jedburgh".into(),
            "burghfieldhouse,jedburgh".into(),
        ),
    ] {
        assert!(!stored.contains(&hex(&bytes)), "{what} is stored");
        assert!(
            !stored.contains(&hex(text.as_bytes())),
            "{what} is stored as text"
        );
        assert!(!log.contains(&text), "{what} is logged");
        assert!(
            !log.to_uppercase().contains(&hex(&bytes)),
            "{what} is logged as hex"
        );
    }
}

/// What the server stores for a token or attempt id.
fn hash_hex(bytes: &[u8; 32]) -> String {
    hex(&<sha2::Sha256 as sha2::Digest>::digest(bytes))
}

// ---- Rate limits ----

/// Lets time pass for every counter. Each test that uses a limit up holds the guard, so
/// that no other gives its attempts back. The rest don't come near a limit.
struct Clock(#[allow(dead_code)] MutexGuard<'static, ()>);

impl Clock {
    fn hold() -> Self {
        static CLOCK: Mutex<()> = Mutex::new(());
        Self(CLOCK.lock().unwrap_or_else(|error| error.into_inner()))
    }

    fn advance(&self, seconds: u32) {
        sql(&format!(
            "UPDATE rate_limits SET full_at = full_at - {seconds}"
        ));
    }
}

fn sign_in_request(identity: &Identity) -> SignInStartRequest {
    let start = ClientLogin::start(&mut OsRng, b"a guess").unwrap();
    SignInStartRequest {
        identity: identity.clone(),
        credential_request: Message(start.message),
    }
}

fn try_sign_in(identity: &Identity) -> Result<SignInStartResponse, ApiError> {
    post(path::SIGN_IN_START, &sign_in_request(identity))
}

/// How long the server says to wait.
fn wait<A: std::fmt::Debug>(result: Result<A, ApiError>) -> u32 {
    match result {
        Err(ApiError::RateLimited {
            retry_after_seconds,
        }) => retry_after_seconds,
        other => panic!("not limited: {other:?}"),
    }
}

/// Checks a wait. The tests themselves take a few seconds of it.
fn assert_about(seconds: u32, expected: u32) {
    assert!(
        (expected.saturating_sub(30).max(1)..=expected).contains(&seconds),
        "{seconds}, not about {expected}"
    );
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_network_gets_20_sign_ins_an_hour() {
    let clock = Clock::hold();
    // Whoever they are for, and whether or not the account exists.
    for _ in 0..20 {
        try_sign_in(&new_identity()).unwrap();
    }
    let seconds = wait(try_sign_in(&new_identity()));
    assert_about(seconds, 180);
    // Being refused doesn't make the wait longer.
    for _ in 0..5 {
        assert!(wait(try_sign_in(&new_identity())) <= seconds);
    }

    // After the wait there is one more attempt, and after an hour all 20.
    clock.advance(seconds);
    try_sign_in(&new_identity()).unwrap();
    assert_about(wait(try_sign_in(&new_identity())), 180);
    clock.advance(3600);
    for _ in 0..20 {
        try_sign_in(&new_identity()).unwrap();
    }
    wait(try_sign_in(&new_identity()));

    // Sign-up has its own count, and so does everyone else.
    prepare_sign_up(&new_identity(), PASSWORD).unwrap();
    move_to(new_address());
    try_sign_in(&new_identity()).unwrap();
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn simultaneous_requests_do_not_slip_past_a_limit() {
    let _clock = Clock::hold();
    let address = new_address();
    let results = many_at_once::<SignInStartResponse>(
        &vec![address; 40],
        path::SIGN_IN_START,
        None,
        &sign_in_request(&new_identity()),
    );
    let (allowed, refused): (Vec<_>, Vec<_>) = results.into_iter().partition(Result::is_ok);
    assert_eq!(allowed.len(), 20);
    for result in refused {
        assert_about(wait(result), 180);
    }
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn an_ipv6_network_is_limited_as_a_whole() {
    let _clock = Clock::hold();
    for i in 0..20 {
        move_to(format!("2001:db8:0:1{i:02x}::{i}"));
        try_sign_in(&new_identity()).unwrap();
    }
    move_to("2001:db8:0:1ff::1");
    wait(try_sign_in(&new_identity()));
    move_to("2001:db8:0:200::1");
    try_sign_in(&new_identity()).unwrap();
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn an_account_is_limited_across_networks_until_its_owner_signs_in() {
    let clock = Clock::hold();
    let account = sign_up(new_identity());
    let missing = new_identity();

    // One network can't use up an account's attempts.
    move_to(new_address());
    for _ in 0..20 {
        try_sign_in(&account.identity).unwrap();
    }
    wait(try_sign_in(&account.identity));
    move_to(new_address());
    let (.., first) = start_change(&account.session, "x", "y");
    first.unwrap();
    sign_in(&account.identity, PASSWORD).unwrap();

    // Five can. It looks the same if there is no such account.
    let mut refusals = Vec::new();
    for identity in [&account.identity, &missing] {
        let networks: Vec<_> = (0..5).map(|_| new_address()).collect();
        for network in &networks {
            for result in many_at_once::<SignInStartResponse>(
                &vec![network.clone(); 20],
                path::SIGN_IN_START,
                None,
                &sign_in_request(identity),
            ) {
                result.unwrap();
            }
        }
        move_to(new_address());
        let body = json!(sign_in_request(identity)).to_string();
        let answer = send("POST", &(server() + path::SIGN_IN_START), None, &body);
        let error = parse::<SignInStartResponse>(&answer);
        assert_about(wait(error), 36);
        let fields: Value = serde_json::from_str(&answer.body).unwrap();
        let fields: Vec<_> = fields.as_object().unwrap().keys().cloned().collect();
        refusals.push((answer.status, answer.headers, fields));

        // The refused request didn't count against its network.
        for _ in 0..20 {
            try_sign_in(&new_identity()).unwrap();
        }
        wait(try_sign_in(&new_identity()));
        move_to(new_address());
    }
    assert_eq!(refusals[0], refusals[1]);

    // The owner still has their sessions, and can reset the password.
    start_reset(&account.identity, account.proof(), "new password")
        .1
        .unwrap();
    assert!(is_valid(&account.session));

    // Signing in gives the account all its attempts back.
    let seconds = wait(try_sign_in(&account.identity));
    clock.advance(seconds);
    sign_in(&account.identity, PASSWORD).unwrap();
    for _ in 0..19 {
        try_sign_in(&account.identity).unwrap();
    }
    // But not the network, which has now used 20.
    assert_about(wait(try_sign_in(&account.identity)), 180);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn sign_ups_and_resets_are_limited_by_network() {
    let _clock = Clock::hold();
    let taken = sign_up(new_identity());
    let (request, ..) = prepare_sign_up(&new_identity(), PASSWORD).unwrap();
    // Three so far. Finding out that a name and address are taken counts, too.
    for _ in 0..37 {
        let error = prepare_sign_up(&taken.identity, PASSWORD).err();
        assert_eq!(error, Some(ApiError::IdentityTaken));
    }
    assert_about(
        wait(prepare_sign_up(&taken.identity, PASSWORD).map(|_| ())),
        90,
    );
    assert_about(
        wait(post::<SignUpFinishResponse>(path::SIGN_UP_FINISH, &request)),
        90,
    );

    let wrong = RecoveryProof::new(vec![7; 32]).unwrap();
    for i in 0..20 {
        let missing = new_identity();
        let identity = if i % 2 == 0 {
            &taken.identity
        } else {
            &missing
        };
        let (_, answer) = start_reset(identity, wrong.clone(), "new password");
        assert_eq!(answer, Err(ApiError::InvalidRecovery));
    }
    for identity in [&taken.identity, &new_identity()] {
        let (_, answer) = start_reset(identity, taken.proof(), "new password");
        assert_about(wait(answer), 180);
    }
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn password_changes_are_limited_by_account() {
    let _clock = Clock::hold();
    let account = sign_up(new_identity());
    let start = || start_change(&account.session, "a guess", "new password").2;
    let request = prepare_change(&account.session, PASSWORD, "new password");
    for _ in 0..19 {
        start().unwrap();
    }
    move_to(new_address());
    assert_about(wait(start()), 180);
    // Another account isn't affected.
    let other = sign_up(new_identity());
    assert!(is_valid(&other.session));

    // Finishing one that had begun clears the count.
    let changed: ChangePasswordFinishResponse =
        post_as(&account.session, path::CHANGE_PASSWORD_FINISH, &request).unwrap();
    for _ in 0..20 {
        start_change(&changed.session, "a guess", "newer")
            .2
            .unwrap();
    }
    wait(start_change(&changed.session, "a guess", "newer").2);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn old_counters_are_deleted() {
    let clock = Clock::hold();
    try_sign_in(&new_identity()).unwrap();
    clock.advance(3601);
    try_sign_in(&new_identity()).unwrap();
    let old = "SELECT count(*) FROM rate_limits WHERE full_at <= unixepoch() - 5";
    assert_eq!(sql(old)[0][0], 0);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn without_its_secrets_only_accounts_are_off() {
    let server = variable("ROLLTOP_TEST_SERVER_WITHOUT_SECRETS");
    for path in [
        path::SIGN_UP_START,
        path::SIGN_UP_FINISH,
        path::SIGN_IN_START,
        path::SIGN_IN_FINISH,
        path::SIGN_OUT,
        path::CHANGE_PASSWORD_START,
        path::CHANGE_PASSWORD_FINISH,
        path::RESET_PASSWORD_START,
        path::RESET_PASSWORD_FINISH,
    ] {
        let answer = send("POST", &(server.clone() + path), None, "{}");
        assert_eq!(
            parse::<Value>(&answer),
            Err(ApiError::Unavailable),
            "{path}"
        );
    }
    let page = send("GET", &server, None, "");
    assert_eq!(page.status, 200);
    assert!(page.body.contains("Rolltop"));
    assert_eq!(send("GET", &(server + "/health"), None, "").status, 200);
}
