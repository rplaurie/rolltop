//! Key hierarchy, AEAD, OPAQUE client and recovery key.

/// Name of this crate, for diagnostics.
pub const CRATE_NAME: &str = env!("CARGO_PKG_NAME");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_name() {
        assert_eq!(CRATE_NAME, "rolltop-crypto");
    }
}
