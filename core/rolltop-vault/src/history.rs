//! Which versions of a record a version was made from.
//!
//! Version numbers can't tell that: two Macs that both edit version 4 both make a
//! version 5. Each version therefore has a [`Rev`], a hash of its contents, and a
//! synced record holds, inside its ciphertext, the hashes of the versions it was made
//! from. Only versions that another Mac may have seen are listed.

use base64::Engine;
use base64::engine::general_purpose::STANDARD_NO_PAD;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use sha2::{Digest, Sha256};
use uuid::Uuid;

/// Most versions a history lists. It then takes about 700 bytes.
const MAX_LEN: usize = 64;
/// When two long histories are joined, at least this many versions of ours stay.
const MIN_OURS: usize = 16;
/// Starts the text form of a history that doesn't go back to the beginning.
const CUT_MARK: char = '~';

const REV_LEN: usize = 8;

/// Identifies one version of one record. It never leaves a ciphertext, because a hash of
/// a note would let someone test a guess at its text.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) struct Rev([u8; REV_LEN]);

impl Rev {
    /// Goes by the plaintext, so it stays the same when the vault key changes.
    pub fn of(id: Uuid, version: u64, plaintext: &[u8]) -> Self {
        let mut hash = Sha256::new();
        hash.update(b"rolltop revision v1");
        hash.update(id.as_bytes());
        hash.update(version.to_be_bytes());
        hash.update(plaintext);
        Self(hash.finalize()[..REV_LEN].try_into().expect("long enough"))
    }

    pub fn as_bytes(&self) -> &[u8] {
        &self.0
    }
}

/// Whether a version is among those that another was made from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Includes {
    Yes,
    No,
    /// The history is too short to tell.
    Unknown,
}

/// The versions that a version was made from, oldest first.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct History {
    revs: Vec<Rev>,
    /// Whether older ones were dropped.
    is_cut: bool,
}

impl History {
    pub fn is_empty(&self) -> bool {
        self.revs.is_empty()
    }

    pub fn includes(&self, rev: Rev) -> Includes {
        if self.revs.contains(&rev) {
            Includes::Yes
        } else if self.is_cut {
            Includes::Unknown
        } else {
            Includes::No
        }
    }

    /// The history of a version made from `rev`, which has this history.
    pub fn and(mut self, rev: Rev) -> Self {
        self.revs.retain(|known| *known != rev);
        self.revs.push(rev);
        let extra = self.revs.len().saturating_sub(MAX_LEN);
        self.revs.drain(..extra);
        self.is_cut |= extra > 0;
        self
    }

    /// The history of a version that joins two others.
    pub fn joined(ours: &Self, theirs: &Self) -> Self {
        let only_ours: Vec<Rev> = (ours.revs.iter().copied())
            .filter(|rev| !theirs.revs.contains(rev))
            .collect();
        let keep_ours = (MAX_LEN.saturating_sub(theirs.revs.len()))
            .max(MIN_OURS)
            .min(only_ours.len());
        let keep_theirs = (MAX_LEN - keep_ours).min(theirs.revs.len());
        let mut revs = only_ours[only_ours.len() - keep_ours..].to_vec();
        revs.extend(&theirs.revs[theirs.revs.len() - keep_theirs..]);
        Self {
            is_cut: ours.is_cut
                || theirs.is_cut
                || keep_ours < only_ours.len()
                || keep_theirs < theirs.revs.len(),
            revs,
        }
    }
}

impl Serialize for History {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let bytes: Vec<u8> = self.revs.iter().flat_map(|rev| rev.0).collect();
        let mut text = String::new();
        if self.is_cut {
            text.push(CUT_MARK);
        }
        STANDARD_NO_PAD.encode_string(bytes, &mut text);
        serializer.serialize_str(&text)
    }
}

impl<'de> Deserialize<'de> for History {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let malformed = || serde::de::Error::custom("malformed history");
        let text = String::deserialize(deserializer)?;
        let (is_cut, revs) = match text.strip_prefix(CUT_MARK) {
            Some(rest) => (true, rest),
            None => (false, text.as_str()),
        };
        let bytes = STANDARD_NO_PAD.decode(revs).map_err(|_| malformed())?;
        let revs = bytes
            .chunks(REV_LEN)
            .map(|rev| rev.try_into().map(Rev))
            .collect::<Result<_, _>>()
            .map_err(|_| malformed())?;
        Ok(Self { revs, is_cut })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rev(n: u64) -> Rev {
        Rev(n.to_be_bytes())
    }

    fn history(range: std::ops::Range<u64>) -> History {
        range.fold(History::default(), |history, n| history.and(rev(n)))
    }

    #[test]
    fn a_long_history_says_when_it_cannot_tell() {
        let short = history(0..MAX_LEN as u64);
        assert_eq!(short.includes(rev(0)), Includes::Yes);
        assert_eq!(short.includes(rev(999)), Includes::No);
        let long = short.and(rev(100));
        assert_eq!(long.includes(rev(0)), Includes::Unknown);
        assert_eq!(long.includes(rev(1)), Includes::Yes);
        assert_eq!(long.revs.len(), MAX_LEN);

        for history in [History::default(), history(0..3), long] {
            let json = serde_json::to_string(&history).unwrap();
            assert!(json.len() < 700, "{}", json.len());
            assert_eq!(serde_json::from_str::<History>(&json).unwrap(), history);
        }
        assert!(serde_json::from_str::<History>("\"AAAA\"").is_err());
    }

    #[test]
    fn joining_keeps_the_latest_of_both() {
        let joined = History::joined(&history(0..5), &history(3..8));
        assert!((0..8).all(|n| joined.includes(rev(n)) == Includes::Yes));
        assert_eq!(joined.includes(rev(9)), Includes::No);

        for (ours, theirs) in [(0..60, 100..160), (0..60, 100..105), (0..5, 100..160)] {
            let joined = History::joined(&history(ours.clone()), &history(theirs.clone()));
            assert_eq!(joined.includes(rev(ours.end - 1)), Includes::Yes);
            assert_eq!(joined.includes(rev(theirs.end - 1)), Includes::Yes);
            assert!(joined.revs.len() <= MAX_LEN);
            let is_cut = ours.count() + theirs.count() > MAX_LEN;
            assert_eq!(joined.includes(rev(999)) == Includes::Unknown, is_cut);
        }
    }
}
