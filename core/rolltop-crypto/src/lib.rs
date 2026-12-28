//! Key hierarchy, AEAD, OPAQUE client and recovery key.
//!
//! So far this crate holds record encryption: XChaCha20-Poly1305 with a random
//! 24-byte nonce per write. The record id and version are associated data, so a
//! ciphertext only opens as the record and version it was sealed for.
//!
//! Sealed record layout: `format (1 byte) ‖ nonce (24 bytes) ‖ ciphertext ‖ tag (16 bytes)`.

use chacha20poly1305::aead::{Aead, Generate, KeyInit, Payload};
use chacha20poly1305::{XChaCha20Poly1305, XNonce};
use zeroize::{Zeroize, ZeroizeOnDrop};

/// Length of a vault key in bytes.
pub const KEY_LEN: usize = 32;
/// Length of the random nonce in bytes.
pub const NONCE_LEN: usize = 24;
/// Length of the Poly1305 tag in bytes.
pub const TAG_LEN: usize = 16;
/// Format byte at the start of every sealed record.
pub const RECORD_FORMAT_V1: u8 = 1;
/// Bytes a sealed record adds to its plaintext.
pub const RECORD_OVERHEAD: usize = 1 + NONCE_LEN + TAG_LEN;

/// Errors from record encryption.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum CryptoError {
    /// A key had the wrong length.
    #[error("a key must be {KEY_LEN} bytes, got {0}")]
    InvalidKeyLength(usize),
    /// The ciphertext is too short or has an unknown format byte.
    #[error("the sealed record is malformed")]
    Malformed,
    /// Authentication failed: the key is wrong, the ciphertext was changed, or
    /// the record id or version doesn't match the one it was sealed for.
    #[error("the sealed record failed authentication")]
    Authentication,
}

/// A 256-bit key for record encryption. Zeroized on drop; `Debug` hides it.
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
        let mut key = chacha20poly1305::Key::generate();
        let out = Self(key.into());
        key.zeroize();
        out
    }

    fn cipher(&self) -> XChaCha20Poly1305 {
        XChaCha20Poly1305::new_from_slice(&self.0).expect("key is 32 bytes")
    }
}

impl std::fmt::Debug for RecordKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("RecordKey(..)")
    }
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
    let nonce = XNonce::generate();
    let aad = associated_data(record_id, version);
    let ciphertext = key
        .cipher()
        .encrypt(
            &nonce,
            Payload {
                msg: plaintext,
                aad: &aad,
            },
        )
        .expect("XChaCha20-Poly1305 encryption of an in-memory buffer cannot fail");
    let mut out = Vec::with_capacity(RECORD_OVERHEAD + plaintext.len());
    out.push(RECORD_FORMAT_V1);
    out.extend_from_slice(&nonce);
    out.extend_from_slice(&ciphertext);
    out
}

/// Decrypts a record sealed by [`seal_record`] for the same id and version.
pub fn open_record(
    key: &RecordKey,
    record_id: &[u8; 16],
    version: u64,
    sealed: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    if sealed.len() < RECORD_OVERHEAD || sealed[0] != RECORD_FORMAT_V1 {
        return Err(CryptoError::Malformed);
    }
    let (nonce, ciphertext) = sealed[1..].split_at(NONCE_LEN);
    let nonce = XNonce::try_from(nonce).map_err(|_| CryptoError::Malformed)?;
    let aad = associated_data(record_id, version);
    key.cipher()
        .decrypt(
            &nonce,
            Payload {
                msg: ciphertext,
                aad: &aad,
            },
        )
        .map_err(|_| CryptoError::Authentication)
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
