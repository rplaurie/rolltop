//! The recovery key: 24 words that let a user who forgot the password back into
//! the account.
//!
//! The words are the English [BIP-39] encoding of 256 random bits followed by an
//! 8-bit checksum. Two values are derived from the 256 bits (not from BIP-39's
//! PBKDF2 seed, which exists to stretch weaker input) with HKDF-SHA256, no salt
//! and a label of their own:
//!
//! | Value | HKDF `info` | Who learns it |
//! |---|---|---|
//! | Key that wraps the account master key | `rolltop v1 recovery-wrapped account master key` | Nobody; it stays in this crate |
//! | [`RecoveryProof`] | `rolltop v1 recovery proof` | The server, during recovery |
//!
//! HKDF outputs under different labels are independent, so the proof tells the
//! server nothing about the words or the wrapping key.
//!
//! # What the server stores
//!
//! At signup the client sends [`RecoveryProof::verifier`], which is
//! `SHA-256(proof)`, and the server stores that. It never stores the proof: someone
//! who steals the database could then present it. During recovery the client sends
//! the proof itself; the server hashes it, compares the result with the stored
//! verifier in constant time, and only then hands out the recovery-wrapped account
//! master key and accepts a new password. The proof must not be logged. A plain
//! hash is enough, because the proof has 256 bits of entropy and can't be guessed.
//!
//! These formats can't change once accounts exist. Fixed test vectors in
//! this module pin them.
//!
//! [BIP-39]: https://github.com/bitcoin/bips/blob/master/bip-0039.mediawiki

use bip39::{Language, Mnemonic};
use sha2::{Digest, Sha256};
use zeroize::{Zeroize, ZeroizeOnDrop, Zeroizing};

use crate::account::{derive_key, label};
use crate::{KEY_LEN, hide_in_debug, random_key_bytes};

/// Number of words in a recovery key.
pub const RECOVERY_KEY_WORDS: usize = 24;

/// Longest phrase in bytes: BIP-39 words have at most 8 letters.
const MAX_PHRASE_LEN: usize = RECOVERY_KEY_WORDS * 9;

/// Why typed words aren't a recovery key.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum RecoveryKeyError {
    /// There are too few or too many words.
    #[error("a recovery key has {RECOVERY_KEY_WORDS} words, got {0}")]
    WordCount(usize),
    /// A word isn't in the BIP-39 list. Holds its position, counted from 1.
    #[error("word {0} is not a recovery key word")]
    UnknownWord(usize),
    /// Every word is in the list, but the checksum is wrong: some word is mistaken
    /// for another or out of place.
    #[error("the recovery key's words don't belong together")]
    Checksum,
}

/// The 256 random bits behind the 24 words. Zeroized on drop; `Debug` hides it.
#[derive(Clone, Zeroize, ZeroizeOnDrop)]
pub struct RecoveryKey([u8; KEY_LEN]);

hide_in_debug!(RecoveryKey);

impl RecoveryKey {
    /// Generates a recovery key from the operating system's RNG.
    pub fn generate() -> Self {
        Self(*random_key_bytes())
    }

    /// The 24 words, in lower case with single spaces between them.
    pub fn phrase(&self) -> Zeroizing<String> {
        let mnemonic = Mnemonic::from_entropy_in(Language::English, &self.0)
            .expect("256 bits is a valid BIP-39 entropy length");
        // Reserved in full, so growing leaves no copies behind in memory.
        let mut phrase = Zeroizing::new(String::with_capacity(MAX_PHRASE_LEN));
        for word in mnemonic.words() {
            if !phrase.is_empty() {
                phrase.push(' ');
            }
            phrase.push_str(word);
        }
        phrase
    }

    /// Reads back words the user typed. Case doesn't matter, nor does the amount or
    /// kind of whitespace around the words.
    pub fn parse(typed: &str) -> Result<Self, RecoveryKeyError> {
        // The crate also accepts shorter mnemonics, so count first.
        let count = typed.split_whitespace().count();
        if count != RECOVERY_KEY_WORDS {
            return Err(RecoveryKeyError::WordCount(count));
        }
        let lower = Zeroizing::new(typed.to_ascii_lowercase());
        let mnemonic =
            Mnemonic::parse_in_normalized(Language::English, &lower).map_err(|e| match e {
                bip39::Error::UnknownWord(index) => RecoveryKeyError::UnknownWord(index + 1),
                bip39::Error::BadWordCount(count) => RecoveryKeyError::WordCount(count),
                _ => RecoveryKeyError::Checksum,
            })?;
        let (entropy, _) = mnemonic.to_entropy_array();
        let entropy = Zeroizing::new(entropy);
        let mut key = Self([0; KEY_LEN]);
        key.0.copy_from_slice(&entropy[..KEY_LEN]);
        Ok(key)
    }

    /// The value that proves to the server that the user has this recovery key.
    pub fn proof(&self) -> RecoveryProof {
        RecoveryProof(*derive_key(&self.0, label::RECOVERY_PROOF))
    }

    /// The key that wraps the account master key.
    pub(crate) fn wrapping_key(&self) -> Zeroizing<[u8; KEY_LEN]> {
        derive_key(&self.0, label::AMK_BY_RECOVERY)
    }
}

/// Proves to the server that the user has the recovery key, without revealing the
/// words or the wrapping key. Zeroized on drop; `Debug` hides it. See the [module
/// docs](self) for how the server checks it.
#[derive(Clone, Zeroize, ZeroizeOnDrop)]
pub struct RecoveryProof([u8; KEY_LEN]);

hide_in_debug!(RecoveryProof);

impl RecoveryProof {
    /// The proof itself. Send it only to recover an account.
    pub fn as_bytes(&self) -> &[u8; KEY_LEN] {
        &self.0
    }

    /// `SHA-256(proof)`: what the server stores at signup. Not a secret that opens
    /// anything.
    pub fn verifier(&self) -> [u8; 32] {
        Sha256::digest(self.0).into()
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::account::tests::hex;

    /// A 24-word vector from the BIP-39 specification's reference list.
    pub(crate) const ENTROPY: &str =
        "f585c11aec520db57dd353c69554b21a89b20fb0650966fa0a9d6f74fd989d8f";
    pub(crate) const PHRASE: &str = "void come effort suffer camp survey warrior heavy shoot primary clutch crush open amazing screen patrol group space point ten exist slush involve unfold";

    #[test]
    fn generated_words_round_trip() {
        let key = RecoveryKey::generate();
        let phrase = key.phrase();
        assert_eq!(phrase.split(' ').count(), RECOVERY_KEY_WORDS);
        assert_eq!(RecoveryKey::parse(&phrase).unwrap().0, key.0);
        assert_ne!(RecoveryKey::generate().0, key.0);
    }

    #[test]
    fn longest_phrase_fits_the_reserved_length() {
        let longest = Language::English
            .word_list()
            .iter()
            .map(|word| word.len())
            .max()
            .unwrap();
        assert_eq!((longest + 1) * RECOVERY_KEY_WORDS, MAX_PHRASE_LEN);
    }

    #[test]
    fn words_match_the_bip39_vectors() {
        for (entropy, phrase) in [
            (ENTROPY.to_owned(), PHRASE.to_owned()),
            ("00".repeat(32), format!("{}art", "abandon ".repeat(23))),
            ("ff".repeat(32), format!("{}vote", "zoo ".repeat(23))),
        ] {
            let key = RecoveryKey::parse(&phrase).unwrap();
            assert_eq!(key.0[..], hex(&entropy));
            assert_eq!(*key.phrase(), phrase);
        }
    }

    #[test]
    fn typed_words_may_vary_in_case_and_spacing() {
        let words: Vec<&str> = PHRASE.split(' ').collect();
        for typed in [
            PHRASE.to_uppercase(),
            format!("  {}\n", words.join("   ")),
            words.join("\r\n"),
            words.join("\t\u{a0}"),
            PHRASE.replace("void come", "Void cOmE"),
        ] {
            assert_eq!(RecoveryKey::parse(&typed).unwrap().0[..], hex(ENTROPY));
        }
    }

    #[test]
    fn mistyped_words_say_what_is_wrong() {
        let parse = |s: &str| RecoveryKey::parse(s).unwrap_err();
        assert_eq!(parse(""), RecoveryKeyError::WordCount(0));
        assert_eq!(
            parse(PHRASE.strip_suffix(" unfold").unwrap()),
            RecoveryKeyError::WordCount(23)
        );
        assert_eq!(
            parse(&format!("{PHRASE} unfold")),
            RecoveryKeyError::WordCount(25)
        );
        // A valid 12-word mnemonic isn't a recovery key.
        assert_eq!(
            parse(&format!("{}about", "abandon ".repeat(11))),
            RecoveryKeyError::WordCount(12)
        );
        assert_eq!(
            parse(&PHRASE.replace("effort", "efort")),
            RecoveryKeyError::UnknownWord(3)
        );
        assert_eq!(
            parse(&PHRASE.replace("void come", "come void")),
            RecoveryKeyError::Checksum
        );
        assert_eq!(
            parse(&PHRASE.replace("unfold", "zoo")),
            RecoveryKeyError::Checksum
        );
    }

    #[test]
    fn secrets_are_hidden_and_wiped() {
        fn wiped<T: ZeroizeOnDrop>(_: &T) {}
        let key = RecoveryKey::generate();
        let proof = key.proof();
        wiped(&key);
        wiped(&proof);
        assert_eq!(
            format!("{key:?} {proof:?}"),
            "RecoveryKey(..) RecoveryProof(..)"
        );
    }

    #[test]
    fn proof_differs_from_the_words_and_the_wrapping_key() {
        let key = RecoveryKey::generate();
        assert_ne!(*key.proof().as_bytes(), key.0);
        assert_ne!(*key.proof().as_bytes(), *key.wrapping_key());
        assert_ne!(key.proof().verifier(), *key.proof().as_bytes());
    }

    /// Pins the derivations. See `account::tests` for where the values come from.
    #[test]
    fn fixed_vector() {
        let key = RecoveryKey::parse(PHRASE).unwrap();
        assert_eq!(
            key.wrapping_key()[..],
            hex("dc13584e64abe36e778883ae0ab1c0b000575c4251404bfc70fa91fb8f47eedb")
        );
        assert_eq!(
            key.proof().as_bytes()[..],
            hex("e7f0878de7991b2a30ac8dc524b36eb67c5bfbbb9ccfe70d58bbf864eea408de")
        );
        assert_eq!(
            key.proof().verifier()[..],
            hex("150a5ddd0371cd662b11245a26bf187464f53a39ccc2a796dfbbfb147761ae78")
        );
    }
}
