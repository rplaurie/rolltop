//! What goes through a session: the key of a letter's body, and which letter it is for.
//!
//! | Bytes | |
//! |---|---|
//! | 1 | Format: 3 |
//! | 16 | Letter id |
//! | 16 | Account id of the sender |
//! | 16 | Account id of the recipient |
//! | 1 | Sender's device |
//! | 1 | Recipient's device |
//! | 32 | Key of the body |
//! | 32 | SHA-256 of the whole encrypted body |
//!
//! It always has this length, so that its size says nothing about the letter. Formats 1 and 2 had
//! the letter itself here and no body. Format 1 didn't say which accounts it was between.

use rolltop_crypto::CryptoError;
use rolltop_crypto::letter::{
    LETTER_FORMAT, LetterContext, LetterKey, body_hash, open_letter, seal_letter,
};
use zeroize::Zeroizing;

use crate::{DeviceAddress, Envelope, ProtocolError, Result, Secret, account_bytes};

const KEY_LEN: usize = 32;
const LEN: usize = 1 + 3 * 16 + 2 + KEY_LEN + 32;

/// A letter's encrypted body and what opens it.
pub(crate) struct Sealed {
    id: [u8; 16],
    key: LetterKey,
    pub body: Vec<u8>,
}

/// Everything before the key: what the server says about a letter as well.
fn label(id: &[u8; 16], from: &DeviceAddress, to: &DeviceAddress) -> Result<Vec<u8>> {
    let mut label = Vec::with_capacity(LEN);
    label.push(LETTER_FORMAT);
    label.extend(id);
    label.extend(account(from)?);
    label.extend(account(to)?);
    label.extend([from.device(), to.device()]);
    Ok(label)
}

fn account(address: &DeviceAddress) -> Result<[u8; 16]> {
    account_bytes(address.account()).ok_or(ProtocolError::InvalidAddress)
}

impl Sealed {
    /// Encrypts a letter with a new key. `to` can be any of the recipient's devices.
    pub fn new(
        id: &[u8; 16],
        from: &DeviceAddress,
        to: &DeviceAddress,
        letter: &[u8],
    ) -> Result<Self> {
        let context = LetterContext {
            id,
            from: &account(from)?,
            to: &account(to)?,
        };
        let (key, body) = seal_letter(context, letter);
        Ok(Self { id: *id, key, body })
    }

    /// What to send to one device through its session.
    pub fn key_for(&self, from: &DeviceAddress, to: &DeviceAddress) -> Result<Secret> {
        // It has the capacity for all of it, so growing leaves no copy of the key behind.
        let mut plaintext = Zeroizing::new(label(&self.id, from, to)?);
        plaintext.extend(self.key.as_bytes());
        plaintext.extend(body_hash(&self.body));
        Ok(plaintext)
    }
}

/// Opens a body with what came through the session with `envelope.from`. The envelope and the body
/// are the server's word, so everything about them is compared.
pub(crate) fn open(plaintext: &[u8], envelope: &Envelope, body: Option<&[u8]>) -> Result<Secret> {
    let broken = |what: &str| ProtocolError::Undecryptable(what.into());
    match plaintext.first() {
        Some(&LETTER_FORMAT) => {}
        Some(1..LETTER_FORMAT) => return Err(ProtocolError::OldFormat),
        Some(0) | None => return Err(broken("it has no format")),
        Some(_) => return Err(ProtocolError::NewFormat),
    }
    let expected = label(&envelope.letter_id, &envelope.from, &envelope.to)?;
    let Some((label, rest)) = plaintext.split_at_checked(expected.len()) else {
        return Err(broken("the key is cut off"));
    };
    if label != expected {
        return Err(ProtocolError::Mislabelled);
    }
    let Some((key, hash)) = rest.split_first_chunk::<KEY_LEN>() else {
        return Err(broken("the key is cut off"));
    };
    let body = body.ok_or(ProtocolError::WrongBody)?;
    if hash != body_hash(body) {
        return Err(ProtocolError::WrongBody);
    }
    let context = LetterContext {
        id: &envelope.letter_id,
        from: &account(&envelope.from)?,
        to: &account(&envelope.to)?,
    };
    // The body is the one that the sender meant, so if this fails, the sender's app is broken.
    open_letter(&LetterKey::from_bytes(*key), context, body)
        .map_err(|e: CryptoError| ProtocolError::Undecryptable(e.to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::EnvelopeKind;

    fn address(n: u8, device: u8) -> DeviceAddress {
        use base64::Engine;
        let account = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode([n; 16]);
        DeviceAddress::new(account, device).unwrap()
    }

    fn envelope(id: u8, from: (u8, u8), to: (u8, u8)) -> Envelope {
        Envelope {
            from: address(from.0, from.1),
            to: address(to.0, to.1),
            letter_id: [id; 16],
            kind: EnvelopeKind::Message,
            ciphertext: Vec::new(),
        }
    }

    fn sealed(letter: &[u8]) -> Sealed {
        Sealed::new(&[7; 16], &address(1, 2), &address(3, 4), letter).unwrap()
    }

    #[test]
    fn the_layout_is_as_documented() {
        let sealed = sealed(b"Dear Ben");
        let key = sealed.key_for(&address(1, 2), &address(3, 4)).unwrap();
        let expected = [
            &[3][..],
            &[7; 16],
            &[1; 16],
            &[3; 16],
            &[2, 4],
            sealed.key.as_bytes(),
            &body_hash(&sealed.body),
        ];
        assert_eq!(**key, *expected.concat());
        assert_eq!((key.len(), key.capacity()), (115, 115));
        let long = super::tests::sealed(&[1; 100_000]);
        let long = long.key_for(&address(1, 2), &address(3, 4)).unwrap();
        assert_eq!(long.len(), key.len());
        let opened = open(&key, &envelope(7, (1, 2), (3, 4)), Some(&sealed.body));
        assert_eq!(**opened.unwrap(), *b"Dear Ben");
    }

    #[test]
    fn a_key_is_for_one_letter_between_two_devices() {
        let sealed = sealed(b"Dear Ben");
        let key = sealed.key_for(&address(1, 2), &address(3, 4)).unwrap();
        for (what, envelope) in [
            ("letter", envelope(8, (1, 2), (3, 4))),
            ("sender", envelope(7, (9, 2), (3, 4))),
            ("sender's device", envelope(7, (1, 9), (3, 4))),
            ("recipient", envelope(7, (1, 2), (9, 4))),
            ("recipient's device", envelope(7, (1, 2), (3, 9))),
        ] {
            let error = open(&key, &envelope, Some(&sealed.body)).unwrap_err();
            assert!(matches!(error, ProtocolError::Mislabelled), "{what}");
        }
    }

    #[test]
    fn a_key_is_for_exactly_one_body() {
        let (mine, other) = (sealed(b"Dear Ben"), sealed(b"Dear Ben"));
        let key = mine.key_for(&address(1, 2), &address(3, 4)).unwrap();
        let envelope = envelope(7, (1, 2), (3, 4));
        let longer = [&mine.body[..], &[0]].concat();
        let mut changed = mine.body.clone();
        changed[1] ^= 1;
        for body in [
            None,
            Some(&other.body[..]),
            Some(&longer),
            Some(&changed),
            Some(&mine.body[1..]),
            Some(&[]),
        ] {
            let error = open(&key, &envelope, body).unwrap_err();
            assert!(matches!(error, ProtocolError::WrongBody), "{error}");
        }
        // With the right hash and another key.
        let mut wrong_key = key.clone();
        wrong_key[LEN - 64] ^= 1;
        let error = open(&wrong_key, &envelope, Some(&mine.body)).unwrap_err();
        assert!(matches!(error, ProtocolError::Undecryptable(_)), "{error}");
    }

    #[test]
    fn another_format_is_told_apart_from_damage() {
        let sealed = sealed(b"Dear Ben");
        let key = sealed.key_for(&address(1, 2), &address(3, 4)).unwrap();
        let open = |plaintext: &[u8]| {
            let envelope = envelope(7, (1, 2), (3, 4));
            open(plaintext, &envelope, Some(&sealed.body)).unwrap_err()
        };
        for format in [1, 2] {
            // Old letters were at least 4096 bytes long.
            let mut old = vec![0; 4096];
            old[0] = format;
            assert!(matches!(open(&old), ProtocolError::OldFormat));
        }
        for format in [4, 255] {
            let mut new = key.clone();
            new[0] = format;
            assert!(matches!(open(&new), ProtocolError::NewFormat));
            assert!(matches!(open(&[format]), ProtocolError::NewFormat));
        }
        assert!(matches!(open(&[0; LEN]), ProtocolError::Undecryptable(_)));
        for len in [0, 1, 50, 51, 82] {
            let error = open(&key[..len]);
            assert!(matches!(error, ProtocolError::Undecryptable(_)), "{error}");
        }
        assert!(matches!(open(&key[..LEN - 1]), ProtocolError::WrongBody));
        assert!(matches!(
            open(&[&key[..], &[0]].concat()),
            ProtocolError::WrongBody
        ));
    }
}
