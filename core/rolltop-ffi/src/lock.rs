//! The local lock, for Swift, which keeps what these functions return in the Keychain.

use rolltop_client::{Password, lock};
use rolltop_crypto::{CryptoError, lock as session};
use zeroize::Zeroizing;

use crate::vault::vault_key;

#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error, uniffi::Error)]
pub enum LockError {
    /// The password is wrong. For a session: the vault key is.
    #[error("the password or key is wrong")]
    WrongPassword,
    /// The vault key isn't 32 bytes long, or the encrypted data is cut off or from a newer
    /// app.
    #[error("the key or the encrypted data is malformed")]
    Malformed,
}

impl From<CryptoError> for LockError {
    fn from(error: CryptoError) -> Self {
        match error {
            CryptoError::Authentication => Self::WrongPassword,
            _ => Self::Malformed,
        }
    }
}

/// Wraps the vault key with the password. Takes about half a second and 256 MiB, so don't
/// call it on the main thread.
#[uniffi::export]
pub fn lock_vault_key(password: String, key: Vec<u8>) -> Result<Vec<u8>, LockError> {
    let password = Password::new(&Zeroizing::new(password));
    let key = vault_key(key).map_err(|_| LockError::Malformed)?;
    Ok(lock::lock_vault_key(&password, &key))
}

/// Opens what `lock_vault_key` made. Takes as long. Needs no connection.
#[uniffi::export]
pub fn unlock_vault_key(password: String, locked: Vec<u8>) -> Result<Vec<u8>, LockError> {
    let password = Password::new(&Zeroizing::new(password));
    let key = lock::unlock_vault_key(&password, &locked)?;
    Ok(key.as_bytes().to_vec())
}

/// Encrypts a session, in whatever form Swift keeps it, with a key made from the vault key.
#[uniffi::export]
pub fn seal_session(vault_key: Vec<u8>, session: Vec<u8>) -> Result<Vec<u8>, LockError> {
    let key = self::vault_key(vault_key).map_err(|_| LockError::Malformed)?;
    Ok(session::seal_session(&key, &Zeroizing::new(session)))
}

/// Opens what `seal_session` made.
#[uniffi::export]
pub fn open_session(vault_key: Vec<u8>, sealed: Vec<u8>) -> Result<Vec<u8>, LockError> {
    let key = self::vault_key(vault_key).map_err(|_| LockError::Malformed)?;
    Ok(session::open_session(&key, &sealed)?.to_vec())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_locked_key_opens_with_its_password_only() {
        let key = vec![7; 32];
        // Typed as two characters here and as one below.
        let locked = lock_vault_key("cafe\u{301} au lait".into(), key.clone()).unwrap();
        assert_eq!(
            unlock_vault_key("caf\u{e9} au lait".into(), locked.clone()),
            Ok(key.clone())
        );
        assert_eq!(
            unlock_vault_key("cafe au lait".into(), locked.clone()),
            Err(LockError::WrongPassword)
        );
        // Every lock has its own salt.
        let again = lock_vault_key("caf\u{e9} au lait".into(), key).unwrap();
        assert_ne!(again[1..17], locked[1..17]);

        let mut newer = locked.clone();
        newer[0] = 2;
        for bad in [&newer[..], &locked[..10], &[]] {
            assert_eq!(
                unlock_vault_key("caf\u{e9} au lait".into(), bad.to_vec()),
                Err(LockError::Malformed)
            );
        }
        assert_eq!(
            lock_vault_key("password".into(), vec![7; 31]),
            Err(LockError::Malformed)
        );
    }

    #[test]
    fn a_session_opens_with_the_vault_key_only() {
        let sealed = seal_session(vec![7; 32], b"session".to_vec()).unwrap();
        assert_eq!(
            open_session(vec![7; 32], sealed.clone()),
            Ok(b"session".to_vec())
        );
        assert_eq!(
            open_session(vec![8; 32], sealed),
            Err(LockError::WrongPassword)
        );
    }
}
