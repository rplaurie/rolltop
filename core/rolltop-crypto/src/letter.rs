//! The body of a letter: encrypted once, however many Macs it goes to.
//!
//! Each letter has a random key of its own, the [`LetterKey`]. Whoever encrypts gets it from
//! [`seal_letter`], and can't choose it. So no key ever encrypts two texts, and a letter that is
//! made again gets another key. Every Mac of the recipient gets the key through its own session,
//! together with the [`body_hash`]; see `rolltop-protocol`.
//!
//! A body has the layout in the crate documentation, with [`LETTER_FORMAT`] as the format byte.
//! The associated data is
//! `format ‖ "rolltop v1 letter body" ‖ letter id (16) ‖ sender's account (16) ‖ recipient's account (16)`.
//!
//! The cipher alone doesn't rule out that somebody makes a body that opens with two keys, to
//! different texts. Only the letter's writer could do that, and it gains them nothing: they can
//! write two letters.

use chacha20poly1305::XNonce;
use chacha20poly1305::aead::Generate;
use sha2::{Digest, Sha256};
use zeroize::{Zeroize, ZeroizeOnDrop, Zeroizing};

use crate::{CryptoError, KEY_LEN, hide_in_debug, open, random_key_bytes, seal};

/// Format byte of a letter's body. Its number is that of the letters' format as a whole; those
/// before it had no separate body.
pub const LETTER_FORMAT: u8 = 3;
/// Keeps a letter's body apart from everything else that is encrypted. Never change it.
const LABEL: &[u8] = b"rolltop v1 letter body";

/// Which letter a body is for. The ids are the bytes of a letter id and of account ids.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LetterContext<'a> {
    pub id: &'a [u8; 16],
    pub from: &'a [u8; 16],
    pub to: &'a [u8; 16],
}

impl LetterContext<'_> {
    fn associated_data(&self) -> Vec<u8> {
        [&[LETTER_FORMAT], LABEL, self.id, self.from, self.to].concat()
    }
}

/// The key of one letter's body. Zeroized on drop; `Debug` hides it.
#[derive(Clone, PartialEq, Eq, Zeroize, ZeroizeOnDrop)]
pub struct LetterKey([u8; KEY_LEN]);

hide_in_debug!(LetterKey);

impl LetterKey {
    /// A key that came through a session.
    pub fn from_bytes(bytes: [u8; KEY_LEN]) -> Self {
        Self(bytes)
    }

    /// The key itself, to send it through a session.
    pub fn as_bytes(&self) -> &[u8; KEY_LEN] {
        &self.0
    }
}

/// Encrypts a letter with a new key.
pub fn seal_letter(context: LetterContext<'_>, plaintext: &[u8]) -> (LetterKey, Vec<u8>) {
    let key = LetterKey(*random_key_bytes());
    let body = seal_with(&key, &XNonce::generate(), context, plaintext);
    (key, body)
}

/// Only tests choose the key and the nonce.
fn seal_with(
    key: &LetterKey,
    nonce: &XNonce,
    context: LetterContext<'_>,
    plaintext: &[u8],
) -> Vec<u8> {
    let associated_data = context.associated_data();
    seal(&key.0, LETTER_FORMAT, nonce, &associated_data, plaintext)
}

/// Decrypts what [`seal_letter`] made for the same letter.
pub fn open_letter(
    key: &LetterKey,
    context: LetterContext<'_>,
    body: &[u8],
) -> Result<Zeroizing<Vec<u8>>, CryptoError> {
    open(&key.0, LETTER_FORMAT, &context.associated_data(), body).map(Zeroizing::new)
}

/// SHA-256 of a whole encrypted body, which says exactly which one a key is for.
pub fn body_hash(body: &[u8]) -> [u8; 32] {
    Sha256::digest(body).into()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::account::tests::hex;
    use crate::{RECORD_OVERHEAD, RecordKey, open_record};

    const CONTEXT: LetterContext<'_> = LetterContext {
        id: &[1; 16],
        from: &[2; 16],
        to: &[3; 16],
    };

    #[test]
    fn a_body_opens_only_with_its_key_and_as_its_letter() {
        let (key, body) = seal_letter(CONTEXT, b"Dear Ben");
        assert_eq!(body.len(), RECORD_OVERHEAD + 8);
        assert_eq!(**open_letter(&key, CONTEXT, &body).unwrap(), *b"Dear Ben");

        let other = LetterKey::from_bytes([9; 32]);
        let mut wrong = vec![(other, CONTEXT)];
        for context in [
            LetterContext {
                id: &[9; 16],
                ..CONTEXT
            },
            LetterContext {
                from: &[9; 16],
                ..CONTEXT
            },
            LetterContext {
                to: &[9; 16],
                ..CONTEXT
            },
            // The accounts the other way round.
            LetterContext {
                from: CONTEXT.to,
                to: CONTEXT.from,
                ..CONTEXT
            },
        ] {
            wrong.push((key.clone(), context));
        }
        for (key, context) in wrong {
            let error = open_letter(&key, context, &body).unwrap_err();
            assert_eq!(error, CryptoError::Authentication, "{context:?}");
        }
        // Not as a record either, whatever its id and version.
        let record_key = RecordKey::from_bytes(*key.as_bytes());
        assert!(open_record(&record_key, CONTEXT.id, 1, &body).is_err());
    }

    #[test]
    fn every_letter_has_its_own_key_and_nonce() {
        let (key_a, a) = seal_letter(CONTEXT, b"same");
        let (key_b, b) = seal_letter(CONTEXT, b"same");
        assert!(key_a != key_b);
        assert_ne!(a[1..25], b[1..25]);
        assert_ne!(body_hash(&a), body_hash(&b));
        assert_eq!(format!("{key_a:?}"), "LetterKey(..)");
    }

    #[test]
    fn every_tampered_byte_is_rejected() {
        let (key, body) = seal_letter(CONTEXT, b"Dear Ben");
        for i in 0..body.len() {
            let mut bad = body.clone();
            bad[i] ^= 1;
            assert!(open_letter(&key, CONTEXT, &bad).is_err(), "byte {i}");
            assert_ne!(body_hash(&bad), body_hash(&body));
        }
        for len in 0..body.len() {
            assert!(open_letter(&key, CONTEXT, &body[..len]).is_err());
        }
    }

    /// Pins the format: letters wait on the server for up to 90 days, and two versions of the app
    /// have to agree. A separate Python implementation made these values from the docs.
    #[test]
    fn fixed_vector() {
        let key = LetterKey::from_bytes(std::array::from_fn(|i| 0x40 + i as u8));
        let nonce = XNonce::from(std::array::from_fn(|i| 0x80 + i as u8));
        let body = seal_with(&key, &nonce, CONTEXT, b"Dear Ben");
        assert_eq!(
            body,
            hex(
                "03808182838485868788898a8b8c8d8e8f909192939495969746c6178be0703c1afcb1c61251bbb1a599576fa9c6cae6f0"
            )
        );
        assert_eq!(
            body_hash(&body).to_vec(),
            hex("a4bc7da857e718053a85d3cd5c7e6e86fb21263c15d22d370aaa198bb5023475")
        );
    }
}
