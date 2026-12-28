//! UniFFI surface of the Rolltop core. Swift sees only what this crate exports.

mod account;
mod live;
mod vault;

pub use account::{
    AccountClient, AccountError, AccountField, AccountSession, PendingSignUp, SignedIn,
};
pub use live::{LiveConnection, LiveUpdate};
pub use vault::{Entry, EntryKind, Note, Vault, VaultError};

uniffi::setup_scaffolding!();

/// Version of the Rust core, shown in the app.
#[uniffi::export]
pub fn core_version() -> String {
    format!("rolltop-core {}", env!("CARGO_PKG_VERSION"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn core_version_includes_package_version() {
        assert_eq!(
            core_version(),
            concat!("rolltop-core ", env!("CARGO_PKG_VERSION"))
        );
    }
}
