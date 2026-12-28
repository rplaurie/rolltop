//! The OPAQUE flows in memory, with every message going through its JSON form.

#![cfg(feature = "client")]

use rolltop_wire::account::*;
use rolltop_wire::opaque::*;
use rolltop_wire::{Address, Identity, Name};
use serde::Serialize;
use serde::de::DeserializeOwned;

/// Sends a body: what arrives is what was parsed from the JSON.
fn send<T: Serialize + DeserializeOwned>(body: T) -> T {
    serde_json::from_str(&serde_json::to_string(&body).unwrap()).unwrap()
}

fn identity() -> Identity {
    Identity::of(
        &Name::new("Ada Lovelace").unwrap(),
        &Address::new("12 St James's Square, London").unwrap(),
    )
}

/// Stands in for `HMAC(server pepper, identity)`.
const LOOKUP_ID: [u8; 32] = [9; 32];

/// The finished registration and the client's `export_key`.
fn register(setup: &ServerSetup, password: &[u8]) -> (ServerRegistration, Vec<u8>) {
    let start = ClientRegistration::start(&mut OsRng, password).unwrap();
    let request = send(SignUpStartRequest {
        identity: identity(),
        registration_request: Message(start.message),
    });
    assert_eq!(request.identity, identity());

    let answer =
        ServerRegistration::start(setup, request.registration_request.0, &LOOKUP_ID).unwrap();
    let response = send(SignUpStartResponse {
        registration_response: Message(answer.message),
    });

    let finish = start
        .state
        .finish(
            &mut OsRng,
            password,
            response.registration_response.0,
            client_registration_parameters(),
        )
        .unwrap();
    let wrapped = || WrappedKey::new(vec![1; 73]).unwrap();
    let request = send(SignUpFinishRequest {
        identity: identity(),
        registration_upload: Message(finish.message),
        amk_wrapped_by_password: wrapped(),
        amk_wrapped_by_recovery_key: wrapped(),
        recovery_verifier: RecoveryVerifier::new(vec![2; 32]).unwrap(),
        wrapped_vault_key: wrapped(),
    });
    let registration = ServerRegistration::finish(request.registration_upload.0);
    (registration, finish.export_key.to_vec())
}

/// The client's `export_key`, once both sides agree on the session key.
fn sign_in(
    setup: &ServerSetup,
    registration: Option<&ServerRegistration>,
    password: &[u8],
) -> Result<Vec<u8>, ProtocolError> {
    let start = ClientLogin::start(&mut OsRng, password).unwrap();
    let request = send(SignInStartRequest {
        identity: identity(),
        credential_request: Message(start.message),
    });

    let answer = ServerLogin::start(
        &mut OsRng,
        setup,
        registration.cloned(),
        request.credential_request.0,
        &LOOKUP_ID,
        server_login_parameters(),
    )
    .unwrap();
    let stored = answer.state.serialize();
    let response = send(SignInStartResponse {
        attempt: AttemptId::from_bytes([3; 32]),
        credential_response: Message(answer.message),
    });

    let finish = start.state.finish(
        &mut OsRng,
        password,
        response.credential_response.0,
        client_login_parameters(),
    )?;
    let request = send(SignInFinishRequest {
        attempt: response.attempt,
        credential_finalization: Message(finish.message),
    });
    let session = ServerLogin::deserialize(&stored)
        .unwrap()
        .finish(request.credential_finalization.0, server_login_parameters())
        .unwrap();
    assert_eq!(session.session_key, finish.session_key);
    Ok(finish.export_key.to_vec())
}

#[test]
fn registration_and_login() {
    let setup = ServerSetup::new(&mut OsRng);
    let (registration, export_key) = register(&setup, b"correct horse");

    // Both survive being stored.
    let setup = ServerSetup::deserialize(&setup.serialize()).unwrap();
    let registration = ServerRegistration::deserialize(&registration.serialize()).unwrap();

    let signed_in = sign_in(&setup, Some(&registration), b"correct horse").unwrap();
    assert_eq!(signed_in, export_key);
}

#[test]
fn a_wrong_password_and_a_missing_account_fail_alike() {
    let setup = ServerSetup::new(&mut OsRng);
    let (registration, _) = register(&setup, b"correct horse");
    for registration in [Some(&registration), None] {
        let result = sign_in(&setup, registration, b"battery staple");
        assert_eq!(result.unwrap_err(), ProtocolError::InvalidLoginError);
    }
}

#[test]
fn messages_have_their_exact_lengths() {
    let start = ClientLogin::start(&mut OsRng, b"password").unwrap();
    let bytes = start.message.to_bytes();
    assert_eq!(bytes.len(), CredentialRequest::LEN);
    assert!(CredentialRequest::from_bytes(&bytes).is_some());
    assert!(CredentialRequest::from_bytes(&bytes[1..]).is_none());
    assert!(CredentialRequest::from_bytes(&[&bytes[..], &[0]].concat()).is_none());
    // Not a group element.
    assert!(CredentialRequest::from_bytes(&[0xFF; 96]).is_none());
    assert!(serde_json::from_str::<Message<CredentialRequest>>("\"AAAA\"").is_err());
}

/// Fixed forever: an account made by an earlier version. If this fails, nobody can
/// sign in, or open what their `export_key` wraps.
#[test]
fn an_existing_account_can_sign_in() {
    let setup = ServerSetup::deserialize(&unhex(SERVER_SETUP)).unwrap();
    let registration = ServerRegistration::deserialize(&unhex(REGISTRATION)).unwrap();
    let export_key = sign_in(&setup, Some(&registration), PASSWORD).unwrap();
    assert_eq!(export_key, unhex(EXPORT_KEY));
}

/// The client's answer in one recorded sign-in. If this fails, the key exchange or its
/// context changed, and older versions of the app can't sign in.
#[test]
fn a_recorded_sign_in_gives_the_same_answer() {
    let client = ClientLogin::deserialize(&unhex(CLIENT_LOGIN)).unwrap();
    let response = CredentialResponse::from_bytes(&unhex(CREDENTIAL_RESPONSE)).unwrap();
    let finish = client
        .finish(&mut OsRng, PASSWORD, response, client_login_parameters())
        .unwrap();
    assert_eq!(finish.message.to_bytes(), unhex(CREDENTIAL_FINALIZATION));
    assert_eq!(finish.export_key.to_vec(), unhex(EXPORT_KEY));
}

fn unhex(hex: &str) -> Vec<u8> {
    (0..hex.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap())
        .collect()
}

// Recorded from `register` and `sign_in` with random keys, used nowhere else.
const PASSWORD: &[u8] = b"correct horse battery staple";
const SERVER_SETUP: &str = "\
    f6678629bf6727810944f8fbede25e710cdf396977c9f77714ef9d6eda592cf93f7d0be77b71b75f33b84af522\
    2597f888c2767ea231cecfd770a9fd3140f10ffe27d7f71043ba8970f9859928137038a7f0ca48f097f7902e67\
    b2a79583480a14c3839e6e65a2526d206f1b189ab594239558a096ece13e9d835caeb137c704";
const REGISTRATION: &str = "\
    24f294ba40b6f52cc5091f77e65049121f8c8fa89db8b0a4cafa5f7c4d5196294eedc5878f68d0ceaf9e99648c\
    a1863b12205118f86700845e75592dbf7fa1e93da9b4593ddba12ddd65ce500f8ba67bb2f4d0d0e750c54aecb0\
    e8a9cbb2c11dca4f07c1e57ed106bd1ac3989c942904cd42929daf22e8f47d323ea86ef6025012bd8702553d6e\
    3da7d5971e950503530a7824bcfcb7591bcb5ef229846c5226ed06755bd5f73ea38256c1f7d9bc63e3d0ed09da\
    6b5a9cd96eb3ccd6fdce712a";
const EXPORT_KEY: &str = "\
    6fa7fe7b13827035bcaad5b74acfb94681f826ece9b6a84ad6b067d4ddc99e66f9080133fccb51f8ddb528dde2\
    0f5b68fbc72d2a65f938754e96206b8bfd2095";
const CLIENT_LOGIN: &str = "\
    146c32ccb0b87171331f7b9077de19e54e1d8c5824ed01b476198100c3b56e0c146d98ca66aab0bb43c34fe718\
    29885e170ed21029adcd33dafe59617525cb659888a62ddbabc7a1154a84da59d7af25ae6ff22048da1a96a303\
    20cae36fdf70c00f720b2d34742c6fc135a6bdd1477de2872ab3c5563a8739f9d2438b8b493e6e70cc9ae90b60\
    9407ed00ded163b1eb19dbf16561486084310d03304784a50e9888a62ddbabc7a1154a84da59d7af25ae6ff220\
    48da1a96a30320cae36fdf70";
const CREDENTIAL_RESPONSE: &str = "\
    924ad1df9936683395c330aad8fb5c490ca0a7c38e9b3328a3337a7b5ec1cf115e2c80b38a07b3765c3a838497\
    ed9e3eb8a971e7d407d67143a943393b0465f5f0afcc4269db29935d24fd7132f3adcf52ab921895255bbe368a\
    e81bc91e924bb9b4f940edddebf9f0dec717419273020858736eee7ae1d04d212694ea5027195d50c502575c3b\
    cd40df6fb3e4e05e4a17cb5236a1cae770731a1f0bce302677cf0f5a5114c193a266b267a926b42c8f2b003ccc\
    c4374a8982da26772577a58415c473c0289f2058c3506c5557ee8b9865412ccfcae31948ad01b612e62c2f7e0a\
    d353b37d12b64958d677e39482ec682c08209eb03271f6025a19b0c5e75c0babfeaafda76998dd4a3e01afe80e\
    013efcae5af551780842e1b1b41693a5a6e9d22f11c0baefc80251dc58c6d57d1bfbe8e700af7c3f990dcd1997\
    83e9ff445c";
const CREDENTIAL_FINALIZATION: &str = "\
    ea1e099ea031f3c250b8cf3ac974d7667a9abcf6880117e2050be12bd7afba7ab7692f0944639b5deedd64b037\
    457d473bcd84e339d048687ac9771ae8f24862";
