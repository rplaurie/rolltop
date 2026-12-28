use unicode_normalization::UnicodeNormalization;
use zeroize::Zeroizing;

use crate::{Error, Result};

/// A password as OPAQUE gets it: the typed text in Unicode NFC, as UTF-8. Case,
/// spaces and everything else count as typed.
///
/// NFC makes "é" the same whether it was typed as one character or as "e" with an
/// accent, which depends on the keyboard and on where a password was pasted from.
///
/// **This can't change once accounts exist**, or passwords stop working. It is the only
/// place that turns typed text into password bytes, and a test pins the result.
/// Unicode never changes the NFC of an assigned character, so newer tables are safe.
///
/// Wiped from memory on drop.
pub struct Password(Zeroizing<String>);

/// Most UTF-8 bytes that NFC makes of one: U+1D160 goes from 4 to 12.
const MAX_GROWTH: usize = 3;

impl Password {
    pub fn new(typed: &str) -> Self {
        // Reserved in full, so growing leaves no copies behind in memory.
        let mut text = Zeroizing::new(String::with_capacity(typed.len() * MAX_GROWTH));
        text.extend(typed.nfc());
        Self(text)
    }

    pub(crate) fn as_bytes(&self) -> &[u8] {
        self.0.as_bytes()
    }
}

/// Fewest characters in a [`NewPassword`].
pub const NEW_PASSWORD_MIN_CHARS: usize = 10;

/// A password that the user is choosing now, and that is long enough. Signing in takes a
/// plain [`Password`] of any length, so raising the minimum locks nobody out.
///
/// Characters are Unicode scalar values after NFC: "é" counts as 1, however it was typed.
/// Nothing else is checked, such as digits or symbols.
#[derive(Debug)]
pub struct NewPassword(Password);

impl NewPassword {
    pub fn new(typed: &str) -> Result<Self> {
        let password = Password::new(typed);
        let actual = password.0.chars().count();
        if actual < NEW_PASSWORD_MIN_CHARS {
            return Err(Error::PasswordTooShort {
                min: NEW_PASSWORD_MIN_CHARS,
                actual,
            });
        }
        Ok(Self(password))
    }

    pub(crate) fn into_password(self) -> Password {
        self.0
    }
}

impl std::ops::Deref for NewPassword {
    type Target = Password;

    fn deref(&self) -> &Password {
        &self.0
    }
}

impl std::fmt::Debug for Password {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Password(..)")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Fixed forever. The expected bytes are from Python's
    /// `unicodedata.normalize("NFC", s).encode()`.
    #[test]
    fn password_bytes_are_pinned() {
        for (typed, bytes) in [
            // Case and spaces count, also at the ends.
            (" Correct  Horse ", &b" Correct  Horse "[..]),
            // é, composed and decomposed.
            ("caf\u{e9}", b"caf\xc3\xa9"),
            ("cafe\u{301}", b"caf\xc3\xa9"),
            // Accents in another order, and Hangul typed as separate letters.
            ("q\u{307}\u{323}", b"q\xcc\xa3\xcc\x87"),
            ("\u{1112}\u{1161}\u{11ab}", b"\xed\x95\x9c"),
            // The ångström sign has a canonical equivalent, å.
            ("\u{212b}", b"\xc3\x85"),
            // NFKC would change these: the ligature, the full-width A and the no-break space.
            (
                "\u{fb01}\u{ff21}\u{a0}",
                b"\xef\xac\x81\xef\xbc\xa1\xc2\xa0",
            ),
            // Invisible characters stay.
            ("a\u{200b}b", b"a\xe2\x80\x8bb"),
            ("", b""),
        ] {
            assert_eq!(Password::new(typed).as_bytes(), bytes, "{typed:?}");
        }
    }

    #[test]
    fn the_longest_result_fits_the_reserved_memory() {
        let longest = ('\0'..=char::MAX)
            .map(|c| {
                c.nfc()
                    .map(char::len_utf8)
                    .sum::<usize>()
                    .div_ceil(c.len_utf8())
            })
            .max();
        assert_eq!(longest, Some(MAX_GROWTH));
    }

    #[test]
    fn a_new_password_has_ten_characters_after_nfc() {
        let too_short = |actual| Some(Error::PasswordTooShort { min: 10, actual });
        for (typed, error) in [
            ("", too_short(0)),
            ("123456789", too_short(9)),
            ("1234567890", None),
            // Spaces count, and so does each character of any script.
            ("a b c d e ", None),
            ("\u{5bc6}\u{7801}".repeat(5).as_str(), None),
            // 10 as typed and 18 bytes, but 9 after NFC.
            ("12345678e\u{301}", too_short(9)),
            ("\u{e9}".repeat(9).as_str(), too_short(9)),
        ] {
            assert_eq!(NewPassword::new(typed).err(), error, "{typed:?}");
        }
        let password = NewPassword::new("cafe\u{301} au lait").unwrap();
        assert_eq!(password.as_bytes(), "caf\u{e9} au lait".as_bytes());
    }

    #[test]
    fn debug_hides_the_password() {
        assert_eq!(format!("{:?}", Password::new("secret")), "Password(..)");
    }
}
