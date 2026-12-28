//! What is inside an encrypted letter.
//!
//! | Bytes | |
//! |---|---|
//! | 1 | Format: 1 |
//! | 4 | Length of the JSON, big-endian |
//! | … | JSON of [`Contents`] |
//! | … | Zeros up to [`padded_len`] |
//!
//! Fields may be added to the JSON, and older apps ignore them. A change that an older app
//! must not ignore needs a new format byte: it then leaves the letter on the server until it is
//! updated.

use rolltop_vault::MAX_NOTE_BYTES;
use rolltop_wire::Name;
use rolltop_wire::letters::LetterId;
use rolltop_wire::vault::Ciphertext;
use serde::{Deserialize, Serialize};
use zeroize::Zeroizing;

const FORMAT_V1: u8 = 1;
const HEADER_LEN: usize = 5;
/// Letters up to about this many bytes all look the same.
const MIN_PADDED_LEN: usize = 4096;

/// All that the recipient learns from the letter itself. The server adds who sent it, which the
/// encryption proves, and when.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Contents {
    /// Random, so that two letters with the same text stay two.
    pub id: LetterId,
    /// The sender's name as they write it. Their address isn't here: a reply goes to the
    /// account, so nobody needs it.
    pub name: String,
    pub title: String,
    /// Markdown.
    pub body: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub(crate) enum ContentsError {
    #[error("the letter is from a newer version of the app")]
    TooNew,
    #[error("the letter is malformed")]
    Malformed,
}

/// Rounds a length up, so that the size of an envelope says little about the letter. Above the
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
    let padded = padded_len(HEADER_LEN + json.len());
    let mut packed = Zeroizing::new(Vec::with_capacity(padded));
    packed.push(FORMAT_V1);
    packed.extend(len.to_be_bytes());
    packed.extend(json);
    packed.resize(padded, 0);
    packed
}

/// Reads a decrypted letter. Returns its JSON, too.
pub(crate) fn unpack(packed: &[u8]) -> Result<(Contents, &[u8]), ContentsError> {
    use ContentsError::{Malformed, TooNew};
    let (&format, rest) = packed.split_first().ok_or(Malformed)?;
    if format > FORMAT_V1 {
        return Err(TooNew);
    }
    let (len, rest) = rest.split_first_chunk::<4>().ok_or(Malformed)?;
    let len = usize::try_from(u32::from_be_bytes(*len)).map_err(|_| Malformed)?;
    let json = rest.get(..len).ok_or(Malformed)?;
    if format != FORMAT_V1 {
        return Err(Malformed);
    }
    let contents = serde_json::from_slice(json).map_err(|_| Malformed)?;
    Ok((contents, json))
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
    use rolltop_wire::letters::EnvelopeCiphertext;

    use super::*;

    fn contents() -> Contents {
        Contents {
            id: LetterId::from_bytes([1; 16]),
            name: "Ada Lovelace".into(),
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
        // Room for the handshake.
        assert!(padded_len(Ciphertext::MAX_LEN) + 20_000 < EnvelopeCiphertext::MAX_LEN);
    }

    #[test]
    fn a_newer_format_is_told_apart_from_damage() {
        let packed = pack(&contents().to_json());
        let mut newer = packed.clone();
        newer[0] = 2;
        assert_eq!(unpack(&newer).err(), Some(ContentsError::TooNew));
        let mut too_long = packed.clone();
        too_long[1] = 1;
        for bad in [&[][..], &[0; 100], &[1, 0, 0], &too_long, &packed[..20]] {
            assert_eq!(unpack(bad).err(), Some(ContentsError::Malformed));
        }
        // A newer app can add fields.
        let json = br#"{"id":"AQEBAQEBAQEBAQEBAQEBAQ","name":"n","title":"t","body":"b","new":1}"#;
        assert_eq!(unpack(&pack(json)).unwrap().0.body, "b");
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
