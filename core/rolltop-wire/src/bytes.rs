//! Byte strings that travel as base64url text (no padding) in JSON.

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;

pub(crate) fn encode(bytes: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(bytes)
}

pub(crate) fn decode(text: &str) -> Option<Vec<u8>> {
    URL_SAFE_NO_PAD.decode(text).ok()
}

/// Defines a type for exactly `$len` bytes. `Debug` hides the contents.
macro_rules! fixed_bytes {
    ($(#[$doc:meta])* $name:ident, $len:expr) => {
        $(#[$doc])*
        #[derive(Clone, PartialEq, Eq, Hash)]
        pub struct $name([u8; $len]);

        impl $name {
            /// Length in bytes.
            pub const LEN: usize = $len;

            pub fn from_bytes(bytes: [u8; $len]) -> Self {
                Self(bytes)
            }

            pub fn as_bytes(&self) -> &[u8; $len] {
                &self.0
            }
        }

        $crate::bytes::text_form!($name, |bytes: Vec<u8>| bytes.try_into().ok().map($name));
    };
}

/// Defines a type for `$min` to `$max` bytes that this crate doesn't look inside.
/// `Debug` hides the contents.
macro_rules! bounded_bytes {
    ($(#[$doc:meta])* $name:ident, $min:expr, $max:expr) => {
        $(#[$doc])*
        #[derive(Clone, PartialEq, Eq)]
        pub struct $name(Vec<u8>);

        impl $name {
            /// Shortest length in bytes.
            pub const MIN_LEN: usize = $min;
            /// Longest length in bytes.
            pub const MAX_LEN: usize = $max;

            /// `None` if the length is outside the limits.
            pub fn new(bytes: Vec<u8>) -> Option<Self> {
                (Self::MIN_LEN..=Self::MAX_LEN)
                    .contains(&bytes.len())
                    .then_some(Self(bytes))
            }

            pub fn as_bytes(&self) -> &[u8] {
                &self.0
            }

            /// Length in bytes, which is never 0.
            #[allow(clippy::len_without_is_empty)]
            pub fn len(&self) -> usize {
                self.0.len()
            }
        }

        $crate::bytes::text_form!($name, $name::new);
    };
}

macro_rules! text_form {
    ($name:ident, $from_vec:expr) => {
        impl $name {
            /// The base64url text, as sent in JSON.
            pub fn to_text(&self) -> String {
                $crate::bytes::encode(self.as_bytes())
            }

            /// Reads base64url text. `None` if it is malformed or has the wrong length.
            pub fn from_text(text: &str) -> Option<Self> {
                $crate::bytes::decode(text).and_then($from_vec)
            }
        }

        impl std::fmt::Debug for $name {
            fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str(concat!(stringify!($name), "(..)"))
            }
        }

        impl serde::Serialize for $name {
            fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                serializer.serialize_str(&self.to_text())
            }
        }

        impl<'de> serde::Deserialize<'de> for $name {
            fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                let text = String::deserialize(deserializer)?;
                Self::from_text(&text)
                    .ok_or_else(|| serde::de::Error::custom(concat!("invalid ", stringify!($name))))
            }
        }
    };
}

pub(crate) use {bounded_bytes, fixed_bytes, text_form};
