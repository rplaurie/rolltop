//! Key hierarchy, AEAD, OPAQUE client and recovery key.
//!
//! Everything is encrypted with XChaCha20-Poly1305 and a random 24-byte nonce per
//! write, in one layout:
//! `format (1 byte) ‖ nonce (24 bytes) ‖ ciphertext ‖ tag (16 bytes)`.
//!
//! - **Records** (notes and folders) are sealed under the vault key by
//!   [`seal_record`]. The record id and version are associated data, so a
//!   ciphertext only opens as the record and version it was sealed for.
//! - **Letters** are sealed once, each under a key of its own. See [`letter`].
//! - **An account's keys** are described in [`account`], which also documents the
//!   wrapped blobs, and in [`recovery`].
//! - **The local lock**, which keeps the vault key on a Mac under the password, is
//!   described in [`lock`].

pub mod account;
pub mod letter;
pub mod lock;
pub mod recovery;

use chacha20poly1305::aead::{Aead, Generate, KeyInit, Payload};
use chacha20poly1305::{XChaCha20Poly1305, XNonce};
use hkdf::HkdfExtract;
use sha2::Sha256;
use zeroize::{Zeroize, ZeroizeOnDrop, Zeroizing};

pub use account::AccountMasterKey;
pub use recovery::{RecoveryKey, RecoveryKeyError, RecoveryProof};

/// Length of every key in bytes.
pub const KEY_LEN: usize = 32;
/// Length of the random nonce in bytes.
pub const NONCE_LEN: usize = 24;
/// Length of the Poly1305 tag in bytes.
pub const TAG_LEN: usize = 16;
/// Format byte at the start of every sealed record.
pub const RECORD_FORMAT_V1: u8 = 1;
/// Bytes a sealed record adds to its plaintext.
pub const RECORD_OVERHEAD: usize = 1 + NONCE_LEN + TAG_LEN;

/// Errors from encryption and key wrapping.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum CryptoError {
    /// A key had the wrong length.
    #[error("a key must be {KEY_LEN} bytes, got {0}")]
    InvalidKeyLength(usize),
    /// The OPAQUE export key was too short to be one.
    #[error("the export key is only {0} bytes long")]
    InvalidExportKey(usize),
    /// The ciphertext is too short or has an unknown format byte.
    #[error("the encrypted data is malformed")]
    Malformed,
    /// Authentication failed: the key is wrong, the ciphertext was changed, or it
    /// was sealed for something else: another record id or version, or another
    /// purpose.
    #[error("the encrypted data failed authentication")]
    Authentication,
}

/// Implements a `Debug` that shows only the type's name.
macro_rules! hide_in_debug {
    ($type:ident) => {
        impl std::fmt::Debug for $type {
            fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str(concat!(stringify!($type), "(..)"))
            }
        }
    };
}
pub(crate) use hide_in_debug;

/// 256 random bits from the operating system's RNG.
fn random_key_bytes() -> Zeroizing<[u8; KEY_LEN]> {
    let mut key = chacha20poly1305::Key::generate();
    let out = Zeroizing::new(key.into());
    key.zeroize();
    out
}

/// A 256-bit key for record encryption: the vault key. Zeroized on drop; `Debug`
/// hides it.
#[derive(Clone, Zeroize, ZeroizeOnDrop)]
pub struct RecordKey([u8; KEY_LEN]);

impl RecordKey {
    /// Wraps 32 key bytes.
    pub fn from_bytes(bytes: [u8; KEY_LEN]) -> Self {
        Self(bytes)
    }

    /// Copies a key from a slice, which must be exactly 32 bytes long.
    pub fn from_slice(bytes: &[u8]) -> Result<Self, CryptoError> {
        let array: [u8; KEY_LEN] = bytes
            .try_into()
            .map_err(|_| CryptoError::InvalidKeyLength(bytes.len()))?;
        Ok(Self(array))
    }

    /// Generates a random key from the operating system's RNG.
    pub fn generate() -> Self {
        Self(*random_key_bytes())
    }

    /// The key itself, for the Keychain.
    pub fn as_bytes(&self) -> &[u8; KEY_LEN] {
        &self.0
    }
}

hide_in_debug!(RecordKey);

/// Encrypts `plaintext` into the layout in the crate docs.
fn seal(
    key: &[u8; KEY_LEN],
    format: u8,
    nonce: &XNonce,
    associated_data: &[u8],
    plaintext: &[u8],
) -> Vec<u8> {
    let ciphertext = XChaCha20Poly1305::new(key.into())
        .encrypt(
            nonce,
            Payload {
                msg: plaintext,
                aad: associated_data,
            },
        )
        .expect("XChaCha20-Poly1305 encryption of an in-memory buffer cannot fail");
    let mut out = Vec::with_capacity(RECORD_OVERHEAD + plaintext.len());
    out.push(format);
    out.extend_from_slice(nonce);
    out.extend_from_slice(&ciphertext);
    out
}

/// Decrypts what [`seal`] made with the same key, format and associated data.
fn open(
    key: &[u8; KEY_LEN],
    format: u8,
    associated_data: &[u8],
    sealed: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    if sealed.len() < RECORD_OVERHEAD || sealed[0] != format {
        return Err(CryptoError::Malformed);
    }
    let (nonce, ciphertext) = sealed[1..].split_at(NONCE_LEN);
    let nonce = XNonce::try_from(nonce).map_err(|_| CryptoError::Malformed)?;
    XChaCha20Poly1305::new(key.into())
        .decrypt(
            &nonce,
            Payload {
                msg: ciphertext,
                aad: associated_data,
            },
        )
        .map_err(|_| CryptoError::Authentication)
}

/// Associated data: format byte, record id and big-endian version.
fn associated_data(record_id: &[u8; 16], version: u64) -> [u8; 25] {
    let mut aad = [0u8; 25];
    aad[0] = RECORD_FORMAT_V1;
    aad[1..17].copy_from_slice(record_id);
    aad[17..].copy_from_slice(&version.to_be_bytes());
    aad
}

/// Encrypts `plaintext` as version `version` of record `record_id`, with a fresh
/// random nonce.
pub fn seal_record(
    key: &RecordKey,
    record_id: &[u8; 16],
    version: u64,
    plaintext: &[u8],
) -> Vec<u8> {
    let aad = associated_data(record_id, version);
    seal(
        &key.0,
        RECORD_FORMAT_V1,
        &XNonce::generate(),
        &aad,
        plaintext,
    )
}

/// Decrypts a record sealed by [`seal_record`] for the same id and version.
pub fn open_record(
    key: &RecordKey,
    record_id: &[u8; 16],
    version: u64,
    sealed: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    let aad = associated_data(record_id, version);
    open(&key.0, RECORD_FORMAT_V1, &aad, sealed)
}

/// Opens a record with `old_key` and seals the same plaintext, id and version again
/// with `new_key`. The plaintext is wiped from memory.
pub fn reseal_record(
    old_key: &RecordKey,
    new_key: &RecordKey,
    record_id: &[u8; 16],
    version: u64,
    sealed: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    let plaintext = Zeroizing::new(open_record(old_key, record_id, version, sealed)?);
    Ok(seal_record(new_key, record_id, version, &plaintext))
}

/// Computes a record id from `input`, the same on every Mac that has the vault key. The
/// server sees record ids, so without the key nobody can test a guess at the input.
pub fn derive_record_id(key: &RecordKey, input: &[&[u8]]) -> [u8; 16] {
    let id_key = account::derive_key(&key.0, "rolltop v1 derived record id");
    // HKDF's first step is HMAC-SHA256 with the salt as the key.
    let mut mac = HkdfExtract::<Sha256>::new(Some(id_key.as_slice()));
    for part in input {
        mac.input_ikm(&(part.len() as u64).to_be_bytes());
        mac.input_ikm(part);
    }
    let (mac, _) = mac.finalize();
    mac[..16].try_into().expect("SHA-256 is longer")
}

#[cfg(test)]
mod tests {
    use super::*;

    const ID: [u8; 16] = [7; 16];

    #[test]
    fn round_trip() {
        let key = RecordKey::generate();
        let sealed = seal_record(&key, &ID, 3, b"hello");
        assert_eq!(sealed.len(), RECORD_OVERHEAD + 5);
        assert_eq!(open_record(&key, &ID, 3, &sealed).unwrap(), b"hello");
    }

    #[test]
    fn nonce_is_fresh_per_write() {
        let key = RecordKey::generate();
        let a = seal_record(&key, &ID, 1, b"same");
        let b = seal_record(&key, &ID, 1, b"same");
        assert_ne!(a[1..1 + NONCE_LEN], b[1..1 + NONCE_LEN]);
    }

    #[test]
    fn wrong_key_fails() {
        let sealed = seal_record(&RecordKey::generate(), &ID, 1, b"secret");
        let err = open_record(&RecordKey::generate(), &ID, 1, &sealed).unwrap_err();
        assert_eq!(err, CryptoError::Authentication);
    }

    #[test]
    fn id_and_version_are_bound() {
        let key = RecordKey::generate();
        let sealed = seal_record(&key, &ID, 1, b"secret");
        assert_eq!(
            open_record(&key, &[8; 16], 1, &sealed),
            Err(CryptoError::Authentication)
        );
        assert_eq!(
            open_record(&key, &ID, 2, &sealed),
            Err(CryptoError::Authentication)
        );
    }

    #[test]
    fn every_tampered_byte_is_rejected() {
        let key = RecordKey::generate();
        let sealed = seal_record(&key, &ID, 1, b"secret");
        for i in 0..sealed.len() {
            let mut bad = sealed.clone();
            bad[i] ^= 0x01;
            assert!(open_record(&key, &ID, 1, &bad).is_err(), "byte {i}");
        }
        assert_eq!(
            open_record(&key, &ID, 1, &sealed[..10]),
            Err(CryptoError::Malformed)
        );
        assert_eq!(
            open_record(&key, &ID, 1, &sealed[..sealed.len() - 1]),
            Err(CryptoError::Authentication)
        );
    }

    #[test]
    fn resealing_changes_only_the_key() {
        let (old, new) = (RecordKey::generate(), RecordKey::generate());
        let sealed = seal_record(&old, &ID, 4, b"secret");
        let resealed = reseal_record(&old, &new, &ID, 4, &sealed).unwrap();
        assert_eq!(open_record(&new, &ID, 4, &resealed).unwrap(), b"secret");
        assert_eq!(
            open_record(&old, &ID, 4, &resealed),
            Err(CryptoError::Authentication)
        );
        assert_eq!(
            reseal_record(&new, &old, &ID, 4, &sealed),
            Err(CryptoError::Authentication)
        );
    }

    #[test]
    fn derived_record_ids_depend_on_the_key_and_every_part() {
        let key = RecordKey::from_bytes([1; 32]);
        let id = derive_record_id(&key, &[b"ab", b"c"]);
        // Two versions of the app have to agree, so this can't change.
        assert_eq!(
            id,
            [
                143, 43, 147, 198, 114, 217, 244, 5, 36, 225, 77, 6, 141, 110, 47, 115
            ]
        );
        assert_ne!(id, derive_record_id(&key, &[b"a", b"bc"]));
        let other = RecordKey::from_bytes([2; 32]);
        assert_ne!(id, derive_record_id(&other, &[b"ab", b"c"]));
    }

    #[test]
    fn key_from_slice_checks_length() {
        assert_eq!(
            RecordKey::from_slice(&[0; 31]).unwrap_err(),
            CryptoError::InvalidKeyLength(31)
        );
        assert!(RecordKey::from_slice(&[0; 32]).is_ok());
        assert_eq!(
            format!("{:?}", RecordKey::from_bytes([9; 32])),
            "RecordKey(..)"
        );
    }
}
