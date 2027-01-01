//! Name and address rules, and the identity hash made from them.
//!
//! **None of this can change once accounts exist.** The server stores only a keyed
//! hash of the identity, so an account whose name or address normalizes differently
//! after a change can't be found again, by its owner or by anyone writing to it.
//! The tests pin the results; see "Unicode versions" below before updating them.
//!
//! # Normalization
//!
//! 1. Reject U+0000 and every code point that Unicode 17.0 leaves unassigned.
//! 2. Apply NFKC.
//! 3. Remove `White_Space` and `Default_Ignorable_Code_Point` characters.
//! 4. Lowercase each character by itself, then turn ς into σ.
//! 5. Apply NFKC again.
//!
//! Normalizing a second time changes nothing. The less obvious parts:
//!
//! - **Default ignorable** characters are invisible: zero-width spaces and joiners,
//!   the byte order mark, variation selectors, soft hyphens. Left in, a pasted one
//!   would make an account its owner can't sign in to by typing, and two pairs that
//!   look the same could both be registered.
//! - **One character at a time, and ς → σ:** `str::to_lowercase` picks ς or σ by
//!   looking at the next letter, so a space would change the result.
//! - **NFKC again:** some letters are a single character only in lowercase (ǰ), and
//!   removing a space can put an accent next to a letter.
//! - **U+0000** separates the two halves of the identity hash.
//!
//! # Limits
//!
//! Lengths are counted in Unicode scalar values (Rust `char`s) of the normalized
//! text. They aren't bytes, UTF-16 units or Swift `Character`s: "é" counts as 1, and
//! a flag emoji counts as 2. A name has 4–256, an address 12–256.
//!
//! The server only ever sees the identity hash, so it can't check any of this.
//!
//! # Unicode versions
//!
//! The rules use Unicode 17.0. Characters added later are rejected, because a build
//! with older tables would normalize them differently. Unicode guarantees that the
//! normalization of an assigned character never changes, so newer normalization
//! tables are safe. Lowercase and whitespace come from the Rust standard library,
//! which must have at least Unicode 17.0; the build stops if it doesn't.
//!
//! `every_character_is_pinned` hashes the result for every scalar value. If it fails
//! after an upgrade, the only safe difference is a character that used to be rejected
//! and is now accepted.

use sha2::{Digest, Sha256};
use unicode_normalization::UnicodeNormalization;
use unicode_properties::{GeneralCategory, UnicodeGeneralCategory};

use crate::bytes::fixed_bytes;

/// Fewest characters in a normalized name.
pub const NAME_MIN_CHARS: usize = 4;
/// Most characters in a normalized name.
pub const NAME_MAX_CHARS: usize = 256;
/// Fewest characters in a normalized address.
pub const ADDRESS_MIN_CHARS: usize = 12;
/// Most characters in a normalized address.
pub const ADDRESS_MAX_CHARS: usize = 256;

const _: () = assert!(
    char::UNICODE_VERSION.0 >= 17,
    "rolltop-wire needs a Rust release with Unicode 17.0 or later"
);

/// Which of the two fields broke a rule.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Field {
    Name,
    Address,
}

impl std::fmt::Display for Field {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Field::Name => "name",
            Field::Address => "address",
        })
    }
}

/// Why a name or an address can't be used. Lengths are those of the normalized text.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum RuleError {
    #[error("the {field} needs at least {min} characters without spaces, and has {actual}")]
    TooShort {
        field: Field,
        min: usize,
        actual: usize,
    },
    #[error("the {field} can have at most {max} characters without spaces, and has {actual}")]
    TooLong {
        field: Field,
        max: usize,
        actual: usize,
    },
    /// U+0000, or a code point that isn't assigned in Unicode 17.0.
    #[error("the {field} contains a character that can't be used: U+{:04X}", *.character as u32)]
    UnsupportedCharacter { field: Field, character: char },
}

/// A normalized name that is within the limits.
#[derive(Clone, PartialEq, Eq)]
pub struct Name(String);

impl Name {
    /// Normalizes what the user typed and checks the limits.
    pub fn new(typed: &str) -> Result<Self, RuleError> {
        normalize_field(typed, Field::Name, NAME_MIN_CHARS, NAME_MAX_CHARS).map(Self)
    }

    /// The normalized text.
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// A normalized address that is within the limits.
#[derive(Clone, PartialEq, Eq)]
pub struct Address(String);

impl Address {
    /// Normalizes what the user typed and checks the limits.
    pub fn new(typed: &str) -> Result<Self, RuleError> {
        normalize_field(typed, Field::Address, ADDRESS_MIN_CHARS, ADDRESS_MAX_CHARS).map(Self)
    }

    /// The normalized text.
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

// Names and addresses are private, so `Debug` doesn't print them.
impl std::fmt::Debug for Name {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Name(..)")
    }
}

impl std::fmt::Debug for Address {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Address(..)")
    }
}

fixed_bytes! {
    /// `SHA-256(name ‖ 0x00 ‖ address)`, over the normalized UTF-8 text. This is what
    /// the client sends instead of the name and address.
    ///
    /// Names and addresses are easy to guess, so treat an identity as private: don't
    /// log it, and store only `HMAC(server pepper, identity)`.
    Identity, 32
}

impl Identity {
    /// The identity of a name and address pair.
    pub fn of(name: &Name, address: &Address) -> Self {
        let mut hash = Sha256::new();
        hash.update(name.0.as_bytes());
        hash.update([0]);
        hash.update(address.0.as_bytes());
        Self::from_bytes(hash.finalize().into())
    }
}

fn normalize_field(typed: &str, field: Field, min: usize, max: usize) -> Result<String, RuleError> {
    let text = normalize(typed)
        .map_err(|character| RuleError::UnsupportedCharacter { field, character })?;
    let actual = text.chars().count();
    if actual < min {
        Err(RuleError::TooShort { field, min, actual })
    } else if actual > max {
        Err(RuleError::TooLong { field, max, actual })
    } else {
        Ok(text)
    }
}

/// Normalizes text as the module documentation describes, without checking its
/// length. The error is the first character that can't be used.
fn normalize(text: &str) -> Result<String, char> {
    if let Some(character) = text.chars().find(|c| !is_supported(*c)) {
        return Err(character);
    }
    Ok(text
        .nfkc()
        .filter(|c| !c.is_whitespace() && !is_default_ignorable(*c))
        .flat_map(char::to_lowercase)
        .map(|c| if c == 'ς' { 'σ' } else { c })
        .nfkc()
        .collect())
}

fn is_supported(c: char) -> bool {
    c != '\0' && c.general_category() != GeneralCategory::Unassigned
}

/// `Default_Ignorable_Code_Point` from Unicode's `DerivedCoreProperties.txt`. The list
/// is the same in Unicode 17.0 and 18.0. Text without these has the same identity.
pub fn is_default_ignorable(c: char) -> bool {
    matches!(
        c,
        '\u{00AD}'
            | '\u{034F}'
            | '\u{061C}'
            | '\u{115F}'..='\u{1160}'
            | '\u{17B4}'..='\u{17B5}'
            | '\u{180B}'..='\u{180F}'
            | '\u{200B}'..='\u{200F}'
            | '\u{202A}'..='\u{202E}'
            | '\u{2060}'..='\u{206F}'
            | '\u{3164}'
            | '\u{FE00}'..='\u{FE0F}'
            | '\u{FEFF}'
            | '\u{FFA0}'
            | '\u{FFF0}'..='\u{FFF8}'
            | '\u{1BCA0}'..='\u{1BCA3}'
            | '\u{1D173}'..='\u{1D17A}'
            | '\u{E0000}'..='\u{E0FFF}'
    )
}

#[cfg(test)]
mod tests {
    use proptest::prelude::*;

    use super::*;

    fn identity(name: &str, address: &str) -> String {
        let identity = Identity::of(&Name::new(name).unwrap(), &Address::new(address).unwrap());
        hex(identity.as_bytes())
    }

    fn hex(bytes: &[u8]) -> String {
        bytes.iter().map(|b| format!("{b:02x}")).collect()
    }

    /// Fixed forever: a failure here means existing accounts would be lost.
    #[test]
    fn normalization_examples() {
        for (typed, expected) in [
            ("Ada Lovelace", "adalovelace"),
            (
                "  12 St James's Square,\n\tLondon ",
                "12stjames'ssquare,london",
            ),
            // Whitespace: no-break, ideographic, line separator, next line.
            ("a\u{A0}b\u{3000}c\u{2028}d\u{85}e", "abcde"),
            // Composed and decomposed accents.
            ("Zoë", "zoë"),
            ("Zoe\u{308}", "zoë"),
            // Compatibility forms: full width, ligature, circled digit.
            ("ＡＤＡ", "ada"),
            ("ﬁnch №①", "finchno1"),
            ("Straße", "straße"),
            ("STRAẞE", "straße"),
            ("ЛЕВ ТОЛСТОЙ", "левтолстой"),
            ("東京都 千代田区", "東京都千代田区"),
            ("ﾄｳｷｮｳ", "トウキョウ"),
            ("한국", "한국"),
            ("\u{1112}\u{1161}\u{11AB}국", "한국"),
            // Sigma doesn't depend on what follows it.
            ("ΟΔΟΣ ΑΒ", "οδοσαβ"),
            ("ΟΔΟΣΑΒ", "οδοσαβ"),
            ("οδος αβ", "οδοσαβ"),
            // Composed only in lowercase.
            ("J\u{30C}", "ǰ"),
            ("ǰ", "ǰ"),
            // Turkish dotted capital I keeps its dot.
            ("İ", "i\u{307}"),
            // An accent that follows a removed space or invisible character.
            ("e \u{301}", "é"),
            ("e\u{200B}\u{301}", "é"),
            // Invisible characters: ZWSP, ZWJ, BOM, soft hyphen, variation selector.
            ("a\u{200B}d\u{200D}a\u{FEFF}\u{AD}\u{FE0F}", "ada"),
            ("👩\u{200D}🚀", "👩🚀"),
        ] {
            assert_eq!(normalize(typed).as_deref(), Ok(expected), "{typed:?}");
        }
    }

    /// Fixed forever. Checked against
    /// `printf 'adalovelace\0''12stjames'\''ssquare,london' | shasum -a 256`.
    #[test]
    fn identity_examples() {
        let ada = "bcf61f98e8819482b756047ad75c8745c7f484810ec134bc89b6be74476440b4";
        assert_eq!(
            identity("Ada Lovelace", "12 St James's Square, London"),
            ada
        );
        assert_eq!(
            identity(" ADA\u{200B}lovelace", "12 st james's square,london"),
            ada
        );
        assert_eq!(
            identity("東京太郎", "東京都千代田区丸の内一丁目9番"),
            "ed40f409e4fe780e64894eeb5e14ba2b10ff3c9d54b86fe1d2e4650dd69881bd"
        );
    }

    /// The app lets people write an address on several lines, as on an envelope. A comma isn't
    /// a line break: it is part of the address.
    #[test]
    fn line_breaks_are_like_spaces() {
        let one_line = identity("Ada Lovelace", "12 St James's Square, London SW1Y 4JH");
        for break_ in [
            "\n", "\r\n", "\r", "\n\n", " \n ", "\u{2028}", "\u{2029}", "\u{85}",
        ] {
            let lines = format!("12 St James's Square,{break_}London{break_}SW1Y 4JH{break_}");
            assert_eq!(identity("Ada Lovelace", &lines), one_line, "{break_:?}");
        }
        let without_comma = identity("Ada Lovelace", "12 St James's Square\nLondon SW1Y 4JH");
        assert_ne!(without_comma, one_line);
    }

    #[test]
    fn the_separator_keeps_name_and_address_apart() {
        assert_ne!(
            identity("abcde", "fghijklmnopqr"),
            identity("abcdef", "ghijklmnopqr")
        );
    }

    #[test]
    fn limits_at_their_edges() {
        let too_short = |field, min, actual| Err(RuleError::TooShort { field, min, actual });
        let too_long = |field, actual| {
            Err(RuleError::TooLong {
                field,
                max: 256,
                actual,
            })
        };
        let name = |typed: &str| Name::new(typed).map(|n| n.as_str().chars().count());
        let address = |typed: &str| Address::new(typed).map(|a| a.as_str().chars().count());

        assert_eq!(name(""), too_short(Field::Name, 4, 0));
        assert_eq!(name("abc"), too_short(Field::Name, 4, 3));
        assert_eq!(name("abcd"), Ok(4));
        assert_eq!(name(&"a".repeat(256)), Ok(256));
        assert_eq!(name(&"a".repeat(257)), too_long(Field::Name, 257));

        assert_eq!(address(&"a".repeat(11)), too_short(Field::Address, 12, 11));
        assert_eq!(address(&"a".repeat(12)), Ok(12));
        assert_eq!(address(&"a".repeat(256)), Ok(256));
        assert_eq!(address(&"a".repeat(257)), too_long(Field::Address, 257));
    }

    #[test]
    fn limits_count_scalar_values_of_the_normalized_text() {
        let chars = |typed: &str| Name::new(typed).map(|n| n.as_str().chars().count());
        // Padding, visible or not, doesn't help a short name or hurt a long one.
        assert!(chars("a b \u{200B}c   ").is_err());
        assert_eq!(chars(&format!("{}   ", "a ".repeat(256))), Ok(256));
        // Four characters each: 12 bytes, 16 bytes, and 8 UTF-16 units.
        assert_eq!(chars("東京太郎"), Ok(4));
        assert_eq!(chars("🎈🎈🎈🎈"), Ok(4));
        // Decomposed accents are composed before counting.
        assert_eq!(chars("e\u{301}e\u{301}e\u{301}e\u{301}"), Ok(4));
        assert!(chars("e\u{301}e\u{301}").is_err());
        // Compatibility forms are expanded before counting: "ﷺ" is 18 characters
        // without its spaces' three.
        assert_eq!(chars("ﷺ"), Ok(15));
    }

    #[test]
    fn unsupported_characters_are_rejected() {
        // The separator, an unassigned code point and a noncharacter.
        for character in ['\0', '\u{378}', '\u{FFFF}'] {
            let typed = format!("ada{character}lovelace");
            assert_eq!(
                Name::new(&typed),
                Err(RuleError::UnsupportedCharacter {
                    field: Field::Name,
                    character
                })
            );
        }
    }

    #[test]
    fn errors_read_well_and_debug_hides_the_text() {
        assert_eq!(
            Name::new("ab").unwrap_err().to_string(),
            "the name needs at least 4 characters without spaces, and has 2"
        );
        assert_eq!(
            Address::new("a\0").unwrap_err().to_string(),
            "the address contains a character that can't be used: U+0000"
        );
        assert_eq!(format!("{:?}", Name::new("ada lovelace")), "Ok(Name(..))");
        let identity = Identity::from_bytes([7; 32]);
        assert_eq!(format!("{identity:?}"), "Identity(..)");
    }

    /// Fixed forever, except as the module documentation says.
    #[test]
    fn every_character_is_pinned() {
        let mut hash = Sha256::new();
        for c in '\0'..=char::MAX {
            let mut buffer = [0; 4];
            let result = normalize(c.encode_utf8(&mut buffer));
            if let Ok(once) = &result {
                assert_eq!(normalize(once).as_ref(), Ok(once), "{c:?} isn't stable");
            }
            // 0xFF is never part of UTF-8, so the entries can't run together.
            hash.update((c as u32).to_be_bytes());
            hash.update(result.as_ref().map_or(&[0xFE][..], |text| text.as_bytes()));
            hash.update([0xFF]);
        }
        assert_eq!(
            hex(&hash.finalize()),
            "3bcb3f539d11b945ccc3c3e20defc7b0961f5a68e498676c275e2f80591936b3"
        );
    }

    /// Characters that combine, disappear or change case, so random strings hit the
    /// interactions between the steps.
    fn awkward_char() -> impl Strategy<Value = char> {
        prop_oneof![
            any::<char>(),
            proptest::char::range('A', 'z'),
            proptest::char::range('\u{C0}', '\u{24F}'),
            proptest::char::range('\u{300}', '\u{36F}'),
            proptest::char::range('\u{370}', '\u{3FF}'),
            proptest::char::range('\u{1100}', '\u{11FF}'),
            proptest::char::range('\u{1E00}', '\u{1FFF}'),
            proptest::char::range('\u{AC00}', '\u{D7A3}'),
            proptest::char::range('\u{FF00}', '\u{FFEF}'),
            proptest::sample::select(vec![
                ' ', '\u{A0}', '\u{200B}', '\u{34F}', '´', 'Σ', 'ς', 'İ'
            ]),
        ]
    }

    proptest! {
        #![proptest_config(ProptestConfig::with_cases(4096))]

        #[test]
        fn normalizing_twice_changes_nothing(
            text in proptest::collection::vec(awkward_char(), 0..12)
        ) {
            let text: String = text.into_iter().filter(|c| is_supported(*c)).collect();
            let once = normalize(&text).unwrap();
            prop_assert_eq!(normalize(&once), Ok(once));
        }

        #[test]
        fn spaces_and_invisible_characters_never_matter(
            text in proptest::collection::vec(awkward_char(), 0..12),
            extra in proptest::sample::select(vec![' ', '\n', '\u{3000}', '\u{200B}', '\u{FE0F}']),
            at in any::<proptest::sample::Index>(),
        ) {
            let text: Vec<char> = text.into_iter().filter(|c| is_supported(*c)).collect();
            let mut spaced = text.clone();
            spaced.insert(at.index(text.len() + 1), extra);
            let (text, spaced): (String, String) =
                (text.into_iter().collect(), spaced.into_iter().collect());
            prop_assert_eq!(normalize(&spaced), normalize(&text));
        }
    }
}
