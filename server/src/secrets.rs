//! The two Worker secrets that accounts depend on, and what is computed from them.
//!
//! Neither can change once accounts exist. With another pepper no account is found,
//! and with another OPAQUE setup no password works. The README says how to make them.

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{XChaCha20Poly1305, XNonce};
use hmac::{Hmac, Mac};
use rolltop_wire::Identity;
use rolltop_wire::opaque::{OsRng, ServerSetup};
use sha2::Sha256;

use crate::random_bytes;

/// Name of the Worker secret with the lookup pepper: 32 random bytes in base64url.
pub const LOOKUP_PEPPER: &str = "LOOKUP_PEPPER";
/// Name of the Worker secret with the serialized OPAQUE server setup in base64url.
pub const OPAQUE_SERVER_SETUP: &str = "OPAQUE_SERVER_SETUP";

const NONCE_LEN: usize = 24;

/// Derives the key for attempts from the pepper. An identity goes through the same
/// HMAC and a client can send any 32 bytes as one, so this must have another length.
/// Otherwise somebody's lookup id would be this key.
const ATTEMPT_KEY_LABEL: &[u8] = b"rolltop v1 key for sign-in attempts";
const _: () = assert!(ATTEMPT_KEY_LABEL.len() != Identity::LEN);

/// Derives the key for rate limits, under the same rule.
const RATE_LIMIT_KEY_LABEL: &[u8] = b"rolltop v1 key for rate limit counters";
const _: () = assert!(RATE_LIMIT_KEY_LABEL.len() != Identity::LEN);

/// `HMAC-SHA256(pepper, identity)`: how an account is found, and its OPAQUE credential
/// identifier. Never log it.
pub type LookupId = [u8; 32];

pub struct Secrets {
    pepper: [u8; 32],
    pub opaque: ServerSetup,
}

impl Secrets {
    pub fn generate() -> Self {
        Self {
            pepper: random_bytes(),
            opaque: ServerSetup::new(&mut OsRng),
        }
    }

    /// Reads both secrets with `get`, which takes a name. The error is the name of the
    /// secret that is missing or malformed.
    pub fn load(get: impl Fn(&str) -> Option<String>) -> Result<Self, &'static str> {
        let read = |name| {
            // A secret that was piped in can end with a line break.
            get(name).and_then(|text| URL_SAFE_NO_PAD.decode(text.trim()).ok())
        };
        let pepper = read(LOOKUP_PEPPER)
            .and_then(|bytes| bytes.try_into().ok())
            .ok_or(LOOKUP_PEPPER)?;
        let opaque = read(OPAQUE_SERVER_SETUP)
            .and_then(|bytes| {
                let setup = ServerSetup::deserialize(&bytes).ok()?;
                // opaque-ke ignores trailing bytes.
                (setup.serialize()[..] == bytes).then_some(setup)
            })
            .ok_or(OPAQUE_SERVER_SETUP)?;
        Ok(Self { pepper, opaque })
    }

    /// The names and values to store.
    pub fn to_text(&self) -> [(&'static str, String); 2] {
        [
            (LOOKUP_PEPPER, URL_SAFE_NO_PAD.encode(self.pepper)),
            (
                OPAQUE_SERVER_SETUP,
                URL_SAFE_NO_PAD.encode(self.opaque.serialize()),
            ),
        ]
    }

    pub fn lookup_id(&self, identity: &Identity) -> LookupId {
        hmac(&self.pepper, identity.as_bytes())
    }

    /// What the counter of a rate limit is stored under. `who` can be guessed if it is an
    /// IP address, so the counter must not be a plain hash of it.
    pub fn rate_limit_key(&self, limit: &str, who: &[u8]) -> [u8; 32] {
        // Names don't contain a zero byte, so no two pairs give the same message.
        let message = [limit.as_bytes(), &[0], who].concat();
        hmac(&hmac(&self.pepper, RATE_LIMIT_KEY_LABEL), &message)
    }

    /// Encrypts the OPAQUE state of an attempt. In the clear, it would let anyone who
    /// can read the database finish a sign-in without the password.
    pub fn seal_attempt(&self, id_hash: &[u8; 32], state: &[u8]) -> Vec<u8> {
        let nonce: [u8; NONCE_LEN] = random_bytes();
        let ciphertext = self
            .attempt_cipher()
            .encrypt(
                &XNonce::from(nonce),
                Payload {
                    msg: state,
                    aad: id_hash,
                },
            )
            .expect("encrypting a small buffer in memory cannot fail");
        [&nonce[..], &ciphertext].concat()
    }

    /// Opens what [`Self::seal_attempt`] made for the same attempt.
    pub fn open_attempt(&self, id_hash: &[u8; 32], sealed: &[u8]) -> Option<Vec<u8>> {
        let (nonce, ciphertext) = sealed.split_first_chunk::<NONCE_LEN>()?;
        self.attempt_cipher()
            .decrypt(
                &XNonce::from(*nonce),
                Payload {
                    msg: ciphertext,
                    aad: id_hash,
                },
            )
            .ok()
    }

    fn attempt_cipher(&self) -> XChaCha20Poly1305 {
        XChaCha20Poly1305::new(&hmac(&self.pepper, ATTEMPT_KEY_LABEL).into())
    }
}

fn hmac(key: &[u8; 32], message: &[u8]) -> [u8; 32] {
    Hmac::<Sha256>::new_from_slice(key)
        .expect("HMAC takes a key of any length")
        .chain_update(message)
        .finalize()
        .into_bytes()
        .into()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn load(values: &[(&str, String)]) -> Result<Secrets, &'static str> {
        Secrets::load(|name| {
            let value = values.iter().find(|(n, _)| *n == name);
            value.map(|(_, value)| value.clone())
        })
    }

    #[test]
    fn stored_secrets_load_again() {
        let secrets = Secrets::generate();
        let [pepper, (name, setup)] = secrets.to_text();
        let loaded = load(&[pepper, (name, format!("{setup}\n"))]).unwrap();
        assert_eq!(loaded.pepper, secrets.pepper);
        assert_eq!(loaded.opaque.serialize(), secrets.opaque.serialize());
    }

    #[test]
    fn a_missing_or_malformed_secret_is_named() {
        let [pepper, setup] = Secrets::generate().to_text();
        let error = |values: &[(&str, String)]| load(values).err();
        assert_eq!(error(&[]), Some(LOOKUP_PEPPER));
        assert_eq!(
            error(std::slice::from_ref(&pepper)),
            Some(OPAQUE_SERVER_SETUP)
        );
        assert_eq!(error(std::slice::from_ref(&setup)), Some(LOOKUP_PEPPER));

        let changed = |(name, value): &(&'static str, String), change: fn(&str) -> String| {
            (*name, change(value))
        };
        let changes: [fn(&str) -> String; 4] = [
            |_| String::new(),
            |v| v[4..].to_string(),
            |v| format!("{v}AAAA"),
            |v| format!("*{}", &v[1..]),
        ];
        for change in changes {
            let bad = changed(&pepper, change);
            assert_eq!(error(&[bad, setup.clone()]), Some(LOOKUP_PEPPER));
            let bad = changed(&setup, change);
            assert_eq!(error(&[pepper.clone(), bad]), Some(OPAQUE_SERVER_SETUP));
        }
    }

    /// Fixed forever: with another lookup id, no existing account is found. From
    /// Python's `hmac.new(bytes(range(32)), bytes([9] * 32), hashlib.sha256)`.
    #[test]
    fn lookup_id_is_pinned() {
        let secrets = Secrets {
            pepper: std::array::from_fn(|i| i as u8),
            ..Secrets::generate()
        };
        let lookup_id = secrets.lookup_id(&Identity::from_bytes([9; 32]));
        let hex: String = lookup_id.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(
            hex,
            "d3c57b60888976c1e60e11ce0947424e3cff64ec777c48ddc2979ee211d0b9c5"
        );
    }

    #[test]
    fn rate_limit_keys_differ_by_limit_and_who() {
        let secrets = Secrets::generate();
        let key = secrets.rate_limit_key("a", b"who");
        assert_eq!(key, secrets.rate_limit_key("a", b"who"));
        assert_ne!(key, secrets.rate_limit_key("b", b"who"));
        assert_ne!(key, secrets.rate_limit_key("a", b"other"));
        assert_ne!(key, Secrets::generate().rate_limit_key("a", b"who"));
    }

    #[test]
    fn an_attempt_opens_only_as_itself() {
        let secrets = Secrets::generate();
        let sealed = secrets.seal_attempt(&[1; 32], b"state");
        assert_eq!(
            secrets.open_attempt(&[1; 32], &sealed).unwrap(),
            b"state".to_vec()
        );
        assert!(secrets.open_attempt(&[2; 32], &sealed).is_none());
        assert!(secrets.open_attempt(&[1; 32], &sealed[1..]).is_none());
        assert!(secrets.open_attempt(&[1; 32], &[]).is_none());
        assert!(
            Secrets::generate()
                .open_attempt(&[1; 32], &sealed)
                .is_none()
        );
    }
}
