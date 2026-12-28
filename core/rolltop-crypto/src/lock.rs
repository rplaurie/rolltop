//! What the local lock keeps on a Mac: the vault key under the user's password, and the
//! account's session under the vault key. Neither is ever sent anywhere.
//!
//! ```text
//! password ─Argon2id, random salt─> stretched ─HKDF─> key ─ wraps ─> vault key
//!                                                                       │
//!                                                                       └─HKDF─> key ─ seals ─> session
//! ```
//!
//! The keys, blobs and labels work as in [`account`](crate::account):
//!
//! | Blob | `ikm` | Label |
//! |---|---|---|
//! | [`lock_vault_key`] | Argon2id output | `rolltop v1 password-locked vault key` |
//! | [`seal_session`] | Vault key | `rolltop v1 locked account session` |
//!
//! `rolltop_client::lock` runs Argon2id and keeps the salt with the blob. These formats
//! can't change either: people would be locked out of their notes.

use zeroize::Zeroizing;

use crate::account::{derive_key, label, unwrap, wrap};
use crate::{CryptoError, RecordKey};

/// Wraps the vault key for a password that Argon2id has stretched.
pub fn lock_vault_key(stretched: &[u8; 64], vault_key: &RecordKey) -> Vec<u8> {
    let key = derive_key(stretched, label::LOCKED_VAULT_KEY);
    wrap(&key, label::LOCKED_VAULT_KEY, &vault_key.0)
}

/// Opens a blob from [`lock_vault_key`]. `Authentication` means that the password is wrong.
pub fn unlock_vault_key(stretched: &[u8; 64], locked: &[u8]) -> Result<RecordKey, CryptoError> {
    let key = derive_key(stretched, label::LOCKED_VAULT_KEY);
    RecordKey::from_slice(&unwrap(&key, label::LOCKED_VAULT_KEY, locked)?)
        .map_err(|_| CryptoError::Malformed)
}

/// Encrypts the account's session, already serialized by the caller.
pub fn seal_session(vault_key: &RecordKey, session: &[u8]) -> Vec<u8> {
    let key = derive_key(&vault_key.0, label::LOCKED_SESSION);
    wrap(&key, label::LOCKED_SESSION, session)
}

/// Opens a blob from [`seal_session`].
pub fn open_session(
    vault_key: &RecordKey,
    sealed: &[u8],
) -> Result<Zeroizing<Vec<u8>>, CryptoError> {
    let key = derive_key(&vault_key.0, label::LOCKED_SESSION);
    unwrap(&key, label::LOCKED_SESSION, sealed)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::account::tests::hex;
    use crate::account::wrap_with_nonce;

    #[test]
    fn blobs_open_only_with_their_key_and_for_their_purpose() {
        let vault_key = RecordKey::generate();
        let locked = lock_vault_key(&[5; 64], &vault_key);
        assert_eq!(unlock_vault_key(&[5; 64], &locked).unwrap().0, vault_key.0);
        assert_eq!(
            unlock_vault_key(&[6; 64], &locked).unwrap_err(),
            CryptoError::Authentication
        );

        let sealed = seal_session(&vault_key, b"session");
        assert_eq!(open_session(&vault_key, &sealed).unwrap()[..], *b"session");
        for (key, blob) in [(RecordKey::generate(), &sealed), (vault_key, &locked)] {
            assert_eq!(
                open_session(&key, blob).unwrap_err(),
                CryptoError::Authentication
            );
        }
        for i in 0..locked.len() {
            let mut bad = locked.clone();
            bad[i] ^= 1;
            assert!(unlock_vault_key(&[5; 64], &bad).is_err(), "byte {i}");
        }
        assert_eq!(
            unlock_vault_key(&[5; 64], &[]).unwrap_err(),
            CryptoError::Malformed
        );
    }

    /// Pins the derivations and blobs. If this fails, people are locked out of their notes:
    /// fix the code, not the values. They were computed by a separate Python implementation,
    /// itself checked against the vectors in `account`.
    #[test]
    fn fixed_vectors() {
        let stretched: [u8; 64] = std::array::from_fn(|i| i as u8);
        let vault_key = RecordKey(std::array::from_fn(|i| 0x60 + i as u8));
        let nonce = std::array::from_fn(|i| 0x80 + i as u8).into();
        for (key, label, plaintext, expected) in [
            (
                derive_key(&stretched, label::LOCKED_VAULT_KEY),
                label::LOCKED_VAULT_KEY,
                &vault_key.0[..],
                "01808182838485868788898a8b8c8d8e8f9091929394959697a04e003c6a38c90a5f43ce7d1675a77080f68c56f525d16463b7878490d471eefb44dfbaf48c6fc9b7315c599f709565",
            ),
            (
                derive_key(&vault_key.0, label::LOCKED_SESSION),
                label::LOCKED_SESSION,
                b"session",
                "01808182838485868788898a8b8c8d8e8f909192939495969745ec7a664ecddcf5b42805a8b8c02c6f363883f7b5b2b6",
            ),
        ] {
            let blob = wrap_with_nonce(&key, label, &nonce, plaintext);
            assert_eq!(blob, hex(expected), "{label}");
        }
        assert_eq!(
            unlock_vault_key(&stretched, &hex("01808182838485868788898a8b8c8d8e8f9091929394959697a04e003c6a38c90a5f43ce7d1675a77080f68c56f525d16463b7878490d471eefb44dfbaf48c6fc9b7315c599f709565")).unwrap().0,
            vault_key.0
        );
    }
}
