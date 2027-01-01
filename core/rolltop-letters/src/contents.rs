//! What is inside a letter's encrypted body.
//!
//! | Bytes | |
//! |---|---|
//! | 4 | Length of the JSON, big-endian |
//! | … | JSON of [`Contents`] |
//! | … | Zeros up to [`padded_len`] |
//!
//! Fields may be added to the JSON, and older apps ignore them. A change that an older app
//! must not ignore needs a new format in `rolltop-protocol`: it then leaves the letter on the
//! server until it is updated.
//!
//! The accounts aren't part of the JSON because that is made before the server has said which
//! account the recipient has, and because records get their ids from it. `rolltop-protocol` sends
//! them with the key, and checks them.
//!
//! In formats 1 and 2, all of this was encrypted for each Mac, after a format byte and, in format
//! 2, the accounts. A letter in format 1 could be from anyone, and format 2 was never released.

use rolltop_vault::MAX_NOTE_BYTES;
use rolltop_wire::Name;
use rolltop_wire::letters::LetterId;
use rolltop_wire::vault::Ciphertext;
use serde::{Deserialize, Serialize};
use zeroize::Zeroizing;

/// The format of the letters that this app writes, and the only one that it reads.
pub(crate) const FORMAT: u8 = rolltop_crypto::letter::LETTER_FORMAT;
/// Letters up to about this many bytes all look the same.
const MIN_PADDED_LEN: usize = 4096;

/// What the sender wrote. When it was sent is only the server's word.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Contents {
    /// Random, so that two letters with the same text stay two.
    pub id: LetterId,
    /// The sender's name as they write it.
    pub name: String,
    /// The sender's address as they write it, like the return address on an envelope, on one or
    /// more lines. Whoever gets the letter may not have it otherwise. It is only a claim: see
    /// [`crate::claims`]. Empty in letters from before the app kept the user's own address.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub address: String,
    pub title: String,
    /// Markdown.
    pub body: String,
}

/// Rounds a length up, so that the size of a body says little about the letter. Above the
/// minimum, this keeps only the few highest bits of the length and adds at most 12% ("Padmé",
/// from the PURBs paper by Nikitin and others).
fn padded_len(len: usize) -> usize {
    let len = len.max(MIN_PADDED_LEN);
    let exponent = len.ilog2();
    let kept = exponent.ilog2() + 1;
    len.next_multiple_of(1 << (exponent - kept))
}

impl Contents {
    /// The JSON, which stays the same in every attempt to send the letter.
    pub fn to_json(&self) -> Vec<u8> {
        serde_json::to_vec(self).expect("text is always valid JSON")
    }
}

/// Makes the plaintext to encrypt.
pub(crate) fn pack(json: &[u8]) -> Zeroizing<Vec<u8>> {
    let len = u32::try_from(json.len()).expect("a letter is far smaller than 4 GB");
    let padded = padded_len(4 + json.len());
    let mut packed = Zeroizing::new(Vec::with_capacity(padded));
    packed.extend(len.to_be_bytes());
    packed.extend(json);
    packed.resize(padded, 0);
    packed
}

/// Reads a decrypted letter. Returns its JSON, too. `None` if it is malformed.
pub(crate) fn unpack(packed: &[u8]) -> Option<(Contents, &[u8])> {
    let (len, rest) = packed.split_first_chunk::<4>()?;
    let json = rest.get(..usize::try_from(u32::from_be_bytes(*len)).ok()?)?;
    Some((serde_json::from_slice(json).ok()?, json))
}

/// What to show of the name in a letter, which its sender can set to anything: one line, or
/// nothing if no account can have such a name.
pub(crate) fn name_to_show(name: &str) -> String {
    let is_shown = |c: &char| !c.is_control() && !is_direction_mark(*c);
    let words: Vec<String> = name
        .split_whitespace()
        .map(|word| word.chars().filter(is_shown).collect())
        .collect();
    let name = words.join(" ");
    // The rules don't limit invisible characters.
    let is_short = name.chars().count() <= 512;
    if is_short && Name::new(&name).is_ok() {
        name
    } else {
        String::new()
    }
}

/// Whether a letter with JSON of this length can sync as a record. Neither can be larger than
/// a note, so that nobody can fill a mailbox with letters that never reach the other Macs.
pub(crate) fn fits_in_a_record(title: &str, body: &str, json_len: usize) -> bool {
    /// For what a record holds besides the same text.
    const MARGIN: usize = 4096;
    title.len() + body.len() <= MAX_NOTE_BYTES && json_len + MARGIN <= Ciphertext::MAX_LEN
}

/// Characters that change the order in which the text around them is shown.
fn is_direction_mark(c: char) -> bool {
    matches!(c, '\u{061C}' | '\u{200E}' | '\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}')
}

#[cfg(test)]
mod tests {
    use rolltop_crypto::letter::{LetterContext, seal_letter};
    use rolltop_wire::letters::LetterBody;

    use super::*;

    fn contents() -> Contents {
        Contents {
            id: LetterId::from_bytes([1; 16]),
            name: "Ada Lovelace".into(),
            address: "12 St James's Square\nLondon".into(),
            title: "Hello".into(),
            body: "# Hello\n\n\"dear\" Ben 🚀".into(),
        }
    }

    #[test]
    fn packing_round_trips_and_hides_the_length() {
        let letter = contents();
        let json = letter.to_json();
        let packed = pack(&json);
        assert_eq!(packed.len(), MIN_PADDED_LEN);
        let (read, read_json) = unpack(&packed).unwrap();
        assert!(read == letter && read_json == json);

        for len in [
            0,
            1,
            4095,
            4096,
            5000,
            100_000,
            1_048_576,
            Ciphertext::MAX_LEN,
        ] {
            let padded = padded_len(len);
            assert!(padded >= len.max(MIN_PADDED_LEN));
            assert!(padded - len.max(MIN_PADDED_LEN) <= len * 12 / 100, "{len}");
            assert_eq!(padded_len(padded), padded);
        }
        let sizes: std::collections::HashSet<_> = (0..1_000_000).map(padded_len).collect();
        assert!(sizes.len() < 200, "{}", sizes.len());

        // The largest letter can be sent.
        let largest = vec![0; padded_len(4 + Ciphertext::MAX_LEN)];
        let context = LetterContext {
            id: &[1; 16],
            from: &[2; 16],
            to: &[3; 16],
        };
        let (_, body) = seal_letter(context, &largest);
        assert!(LetterBody::new(body).is_some());
    }

    /// What the app read before letters had an address.
    #[derive(Deserialize)]
    struct OlderContents {
        name: String,
        title: String,
        body: String,
    }

    #[test]
    fn older_apps_can_read_a_letter_with_an_address() {
        let letter = contents();
        let packed = pack(&letter.to_json());
        let read: OlderContents = {
            let (len, rest) = packed.split_first_chunk::<4>().unwrap();
            serde_json::from_slice(&rest[..u32::from_be_bytes(*len) as usize]).unwrap()
        };
        assert_eq!(read.name, letter.name);
        assert_eq!((read.title, read.body), (letter.title, letter.body));
        // Without one, it is the letter that they wrote, and as large.
        let without = Contents {
            address: String::new(),
            ..contents()
        };
        let json = without.to_json();
        assert!(!String::from_utf8_lossy(&json).contains("address"));
        assert_eq!(pack(&json).len(), packed.len());
    }

    #[test]
    fn a_malformed_letter_is_refused() {
        let packed = pack(&contents().to_json());
        let mut too_long = packed.clone();
        too_long[0] = 1;
        for bad in [&[][..], &[0; 100], &[0, 0, 1], &too_long, &packed[..40]] {
            assert!(unpack(bad).is_none());
        }
        // A newer app can add fields.
        let json = br#"{"id":"AQEBAQEBAQEBAQEBAQEBAQ","name":"n","title":"t","body":"b","new":1}"#;
        let packed = pack(json);
        let (letter, _) = unpack(&packed).unwrap();
        assert_eq!((&*letter.body, &*letter.address), ("b", ""));
    }

    #[test]
    fn a_name_is_one_plain_line() {
        for (name, shown) in [
            ("Ada Lovelace", "Ada Lovelace"),
            ("  Ada \n\t Lovelace ", "Ada Lovelace"),
            ("Ada \u{202E}ecalevoL\u{7}", "Ada ecalevoL"),
            ("Ada", ""),
            ("", ""),
        ] {
            assert_eq!(name_to_show(name), shown);
        }
        assert_eq!(name_to_show(&"a".repeat(300)), "");
        assert_eq!(
            name_to_show(&format!("Ada Lovelace{}", "\u{200B}".repeat(600))),
            ""
        );
    }
}
