//! The local lock: the vault key, wrapped with the user's password, to keep on this Mac. It
//! opens without a connection.
//!
//! A locked key is `format (1 byte) ‖ salt (16 bytes) ‖ blob`. The salt is random for each
//! one, and goes into Argon2id at the cost of signing in, about half a second and 256 MiB.
//! [`rolltop_crypto::lock`] describes the blob. The password is a [`Password`], so what
//! signs in also unlocks.
//!
//! **Whoever has a locked key can guess passwords** without asking a server, as fast as they
//! can run Argon2id.

use rolltop_crypto::{CryptoError, RecordKey as VaultKey, lock};
use rolltop_wire::opaque::stretch_locally;
use zeroize::Zeroizing;

use crate::Password;

/// The first byte of a locked key. Another cost or layout needs another one.
const FORMAT_V1: u8 = 1;
const SALT_LEN: usize = 16;

/// Wraps `vault_key` with the password. Runs Argon2id.
pub fn lock_vault_key(password: &Password, vault_key: &VaultKey) -> Vec<u8> {
    let salt: [u8; SALT_LEN] = rand::random();
    let blob = lock::lock_vault_key(&stretch(password, &salt), vault_key);
    [&[FORMAT_V1], &salt[..], &blob].concat()
}

/// Opens what [`lock_vault_key`] made. Runs Argon2id. `Authentication` means that the
/// password is wrong.
pub fn unlock_vault_key(password: &Password, locked: &[u8]) -> Result<VaultKey, CryptoError> {
    let (salt, blob) = locked
        .strip_prefix(&[FORMAT_V1])
        .and_then(|rest| rest.split_first_chunk())
        .ok_or(CryptoError::Malformed)?;
    lock::unlock_vault_key(&stretch(password, salt), blob)
}

fn stretch(password: &Password, salt: &[u8; SALT_LEN]) -> Zeroizing<[u8; 64]> {
    let mut stretched = Zeroizing::new([0; 64]);
    stretch_locally(password.as_bytes(), salt, &mut stretched);
    stretched
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Pins the layout and the cost. If this fails, people are locked out of their notes: fix
    /// the code, not the value. Argon2id is from OpenSSL 3, and the rest from the separate
    /// implementation that `rolltop_crypto::lock` mentions.
    #[test]
    fn a_fixed_locked_key_opens() {
        let locked = "01a0a1a2a3a4a5a6a7a8a9aaabacadaeaf\
            01808182838485868788898a8b8c8d8e8f9091929394959697\
            179cae8bf4983998038aa621f0e24509ebeee99cb9a0d97fa1103a625250a571\
            5f7bc8ae0c1690079d6a47e7d96c70db";
        let locked: Vec<u8> = (0..locked.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&locked[i..i + 2], 16).unwrap())
            .collect();
        let key = unlock_vault_key(&Password::new("caf\u{e9} au lait"), &locked).unwrap();
        assert_eq!(
            *key.as_bytes(),
            std::array::from_fn::<u8, 32, _>(|i| 0x60 + i as u8)
        );
    }
}
