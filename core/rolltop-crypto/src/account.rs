//! The account master key and everything it protects.
//!
//! ```text
//! password ─OPAQUE─> export key ─HKDF─> key ─┐
//!                                            ├─ wraps ─> account master key (AMK)
//! recovery key (24 words) ───────HKDF─> key ─┘                 │
//!                                                              ├─HKDF─> key ─ wraps ─> vault key
//!                                                              └─HKDF─> key ─ seals ─> letter identity's private keys
//! ```
//!
//! The AMK is 256 random bits, made at signup, and never leaves the client in the
//! clear. The server stores only the wrapped blobs below. Changing the password, or
//! setting a new one with the recovery key, wraps the same AMK again, so nothing
//! under it has to be encrypted again.
//!
//! # Formats
//!
//! Every key here is `HKDF-SHA256(ikm, no salt, info = label)`, 32 bytes long:
//!
//! | Blob | `ikm` | Label | Plaintext |
//! |---|---|---|---|
//! | [`AccountMasterKey::wrap_with_password`] | OPAQUE export key | `rolltop v1 password-wrapped account master key` | AMK |
//! | [`AccountMasterKey::wrap_with_recovery_key`] | Recovery key's 256 bits | `rolltop v1 recovery-wrapped account master key` | AMK |
//! | [`AccountMasterKey::wrap_vault_key`] | AMK | `rolltop v1 wrapped vault key` | Vault key |
//! | [`AccountMasterKey::seal_identity_keys`] | AMK | `rolltop v1 letter identity private keys` | Any length, chosen by the caller: `AccountIdentity::seal` in rolltop-protocol |
//!
//! A blob is `format (1 byte) ‖ nonce (24 bytes) ‖ ciphertext ‖ tag (16 bytes)`,
//! encrypted with XChaCha20-Poly1305. The format byte is [`WRAP_FORMAT_V1`], and
//! `format ‖ label` is the associated data. The label is thus bound twice, in the
//! key and in the associated data, so a blob made for one purpose never opens as
//! another. A wrapped 32-byte key is [`WRAPPED_KEY_LEN`] bytes long.
//!
//! These formats can't change once accounts exist: a new one needs a new format
//! byte and must leave this one readable. Fixed test vectors in this module pin
//! them.

use chacha20poly1305::XNonce;
use chacha20poly1305::aead::Generate;
use hkdf::Hkdf;
use sha2::Sha256;
use zeroize::{Zeroize, ZeroizeOnDrop, Zeroizing};

use crate::{
    CryptoError, KEY_LEN, RECORD_OVERHEAD, RecordKey, RecoveryKey, hide_in_debug, open,
    random_key_bytes, seal,
};

/// Format byte at the start of every wrapped blob.
pub const WRAP_FORMAT_V1: u8 = 1;
/// Length of a wrapped 32-byte key.
pub const WRAPPED_KEY_LEN: usize = RECORD_OVERHEAD + KEY_LEN;
/// Shortest OPAQUE export key accepted. It is a hash output: 64 bytes for
/// ristretto255 with SHA-512.
pub const MIN_EXPORT_KEY_LEN: usize = 32;

/// What each derived key is for: HKDF `info`, and associated data of the blobs.
/// Never change or reuse one.
pub(crate) mod label {
    pub const AMK_BY_PASSWORD: &str = "rolltop v1 password-wrapped account master key";
    pub const AMK_BY_RECOVERY: &str = "rolltop v1 recovery-wrapped account master key";
    pub const RECOVERY_PROOF: &str = "rolltop v1 recovery proof";
    pub const VAULT_KEY: &str = "rolltop v1 wrapped vault key";
    pub const IDENTITY_KEYS: &str = "rolltop v1 letter identity private keys";
    pub const LOCKED_VAULT_KEY: &str = "rolltop v1 password-locked vault key";
    pub const LOCKED_SESSION: &str = "rolltop v1 locked account session";
}

/// `HKDF-SHA256(ikm, no salt, info = label)`. `ikm` must have full entropy.
pub(crate) fn derive_key(ikm: &[u8], label: &str) -> Zeroizing<[u8; KEY_LEN]> {
    let mut key = Zeroizing::new([0; KEY_LEN]);
    Hkdf::<Sha256>::new(None, ikm)
        .expand(label.as_bytes(), key.as_mut_slice())
        .expect("32 bytes is a valid HKDF-SHA256 output length");
    key
}

fn associated_data(label: &str) -> Vec<u8> {
    [&[WRAP_FORMAT_V1], label.as_bytes()].concat()
}

pub(crate) fn wrap(key: &[u8; KEY_LEN], label: &str, plaintext: &[u8]) -> Vec<u8> {
    wrap_with_nonce(key, label, &XNonce::generate(), plaintext)
}

/// Only tests choose the nonce.
pub(crate) fn wrap_with_nonce(
    key: &[u8; KEY_LEN],
    label: &str,
    nonce: &XNonce,
    plaintext: &[u8],
) -> Vec<u8> {
    seal(
        key,
        WRAP_FORMAT_V1,
        nonce,
        &associated_data(label),
        plaintext,
    )
}

pub(crate) fn unwrap(
    key: &[u8; KEY_LEN],
    label: &str,
    wrapped: &[u8],
) -> Result<Zeroizing<Vec<u8>>, CryptoError> {
    open(key, WRAP_FORMAT_V1, &associated_data(label), wrapped).map(Zeroizing::new)
}

fn password_wrapping_key(export_key: &[u8]) -> Result<Zeroizing<[u8; KEY_LEN]>, CryptoError> {
    if export_key.len() < MIN_EXPORT_KEY_LEN {
        return Err(CryptoError::InvalidExportKey(export_key.len()));
    }
    Ok(derive_key(export_key, label::AMK_BY_PASSWORD))
}

/// The account master key (AMK). Zeroized on drop; `Debug` hides it. See the
/// [module docs](self).
#[derive(Clone, Zeroize, ZeroizeOnDrop)]
pub struct AccountMasterKey([u8; KEY_LEN]);

hide_in_debug!(AccountMasterKey);

impl AccountMasterKey {
    /// Generates the key for a new account from the operating system's RNG.
    pub fn generate() -> Self {
        Self(*random_key_bytes())
    }

    fn from_unwrapped(bytes: &[u8]) -> Result<Self, CryptoError> {
        bytes
            .try_into()
            .map(Self)
            .map_err(|_| CryptoError::Malformed)
    }

    /// Wraps this key for the password. `export_key` is the `export_key` of OPAQUE
    /// registration, which login gives back for the same password. Don't pass the
    /// session key or the password itself.
    pub fn wrap_with_password(&self, export_key: &[u8]) -> Result<Vec<u8>, CryptoError> {
        let key = password_wrapping_key(export_key)?;
        Ok(wrap(&key, label::AMK_BY_PASSWORD, &self.0))
    }

    /// Opens a blob from [`Self::wrap_with_password`].
    pub fn unwrap_with_password(export_key: &[u8], wrapped: &[u8]) -> Result<Self, CryptoError> {
        let key = password_wrapping_key(export_key)?;
        Self::from_unwrapped(&unwrap(&key, label::AMK_BY_PASSWORD, wrapped)?)
    }

    /// Wraps this key for the recovery key.
    pub fn wrap_with_recovery_key(&self, recovery_key: &RecoveryKey) -> Vec<u8> {
        wrap(
            &recovery_key.wrapping_key(),
            label::AMK_BY_RECOVERY,
            &self.0,
        )
    }

    /// Opens a blob from [`Self::wrap_with_recovery_key`].
    pub fn unwrap_with_recovery_key(
        recovery_key: &RecoveryKey,
        wrapped: &[u8],
    ) -> Result<Self, CryptoError> {
        let key = recovery_key.wrapping_key();
        Self::from_unwrapped(&unwrap(&key, label::AMK_BY_RECOVERY, wrapped)?)
    }

    /// Wraps the vault key, so the user's other Macs can read the notes.
    pub fn wrap_vault_key(&self, vault_key: &RecordKey) -> Vec<u8> {
        let key = derive_key(&self.0, label::VAULT_KEY);
        wrap(&key, label::VAULT_KEY, &vault_key.0)
    }

    /// Opens a blob from [`Self::wrap_vault_key`].
    pub fn unwrap_vault_key(&self, wrapped: &[u8]) -> Result<RecordKey, CryptoError> {
        let key = derive_key(&self.0, label::VAULT_KEY);
        RecordKey::from_slice(&unwrap(&key, label::VAULT_KEY, wrapped)?)
            .map_err(|_| CryptoError::Malformed)
    }

    /// Encrypts the private key of the letter identity, already serialized by the
    /// caller. An account has one, which signs its devices: use `AccountIdentity::seal`
    /// in rolltop-protocol. Each device's own identity key stays on that device.
    pub fn seal_identity_keys(&self, private_keys: &[u8]) -> Vec<u8> {
        let key = derive_key(&self.0, label::IDENTITY_KEYS);
        wrap(&key, label::IDENTITY_KEYS, private_keys)
    }

    /// Opens a blob from [`Self::seal_identity_keys`].
    pub fn open_identity_keys(&self, sealed: &[u8]) -> Result<Zeroizing<Vec<u8>>, CryptoError> {
        let key = derive_key(&self.0, label::IDENTITY_KEYS);
        unwrap(&key, label::IDENTITY_KEYS, sealed)
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::recovery::tests::PHRASE;

    const EXPORT_KEY: [u8; 64] = [5; 64];

    pub(crate) fn hex(s: &str) -> Vec<u8> {
        assert_eq!(s.len() % 2, 0);
        (0..s.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap())
            .collect()
    }

    /// `N` bytes counting up from `first`.
    fn counting<const N: usize>(first: u8) -> [u8; N] {
        std::array::from_fn(|i| first + i as u8)
    }

    /// Opens a blob as one purpose and returns the plaintext.
    type Opener<'a> = Box<dyn Fn(&[u8]) -> Result<Vec<u8>, CryptoError> + 'a>;

    /// Each purpose's blob, with the function that opens it.
    fn every_blob<'a>(
        amk: &'a AccountMasterKey,
        recovery_key: &'a RecoveryKey,
        vault_key: &RecordKey,
    ) -> Vec<(Vec<u8>, Opener<'a>)> {
        vec![
            (
                amk.wrap_with_password(&EXPORT_KEY).unwrap(),
                Box::new(|b| {
                    AccountMasterKey::unwrap_with_password(&EXPORT_KEY, b).map(|k| k.0.to_vec())
                }),
            ),
            (
                amk.wrap_with_recovery_key(recovery_key),
                Box::new(|b| {
                    AccountMasterKey::unwrap_with_recovery_key(recovery_key, b)
                        .map(|k| k.0.to_vec())
                }),
            ),
            (
                amk.wrap_vault_key(vault_key),
                Box::new(|b| amk.unwrap_vault_key(b).map(|k| k.0.to_vec())),
            ),
            (
                // As long as a key, so only the purpose tells it apart.
                amk.seal_identity_keys(&[9; KEY_LEN]),
                Box::new(|b| amk.open_identity_keys(b).map(|k| k.to_vec())),
            ),
        ]
    }

    #[test]
    fn blobs_round_trip_and_open_only_for_their_purpose() {
        let amk = AccountMasterKey::generate();
        let recovery_key = RecoveryKey::generate();
        let vault_key = RecordKey::generate();
        let blobs = every_blob(&amk, &recovery_key, &vault_key);
        let plaintexts = [amk.0, amk.0, vault_key.0, [9; KEY_LEN]];
        for (i, (blob, _)) in blobs.iter().enumerate() {
            assert_eq!(blob.len(), WRAPPED_KEY_LEN);
            for (j, (_, open)) in blobs.iter().enumerate() {
                let expected = if i == j {
                    Ok(plaintexts[i].to_vec())
                } else {
                    Err(CryptoError::Authentication)
                };
                assert_eq!(open(blob), expected, "blob {i} opened as {j}");
            }
        }
    }

    #[test]
    fn the_purpose_is_bound_even_under_the_same_key() {
        let key = [3; KEY_LEN];
        let blob = wrap(&key, label::VAULT_KEY, b"secret");
        assert_eq!(
            unwrap(&key, label::IDENTITY_KEYS, &blob),
            Err(CryptoError::Authentication)
        );
    }

    #[test]
    fn wrong_keys_fail() {
        let amk = AccountMasterKey::generate();
        let recovery_key = RecoveryKey::generate();
        let blobs = every_blob(&amk, &recovery_key, &RecordKey::generate())
            .into_iter()
            .map(|(blob, _)| blob);
        let (other_amk, other_recovery_key) =
            (AccountMasterKey::generate(), RecoveryKey::generate());
        let mut other_export_key = EXPORT_KEY;
        other_export_key[63] ^= 1;
        let results = blobs.enumerate().map(|(i, blob)| match i {
            0 => AccountMasterKey::unwrap_with_password(&other_export_key, &blob).err(),
            1 => AccountMasterKey::unwrap_with_recovery_key(&other_recovery_key, &blob).err(),
            2 => other_amk.unwrap_vault_key(&blob).err(),
            _ => other_amk.open_identity_keys(&blob).err(),
        });
        assert_eq!(
            results.collect::<Vec<_>>(),
            vec![Some(CryptoError::Authentication); 4]
        );
    }

    #[test]
    fn every_tampered_byte_is_rejected() {
        let amk = AccountMasterKey::generate();
        let recovery_key = RecoveryKey::generate();
        for (blob, open) in every_blob(&amk, &recovery_key, &RecordKey::generate()) {
            for i in 0..blob.len() {
                let mut bad = blob.clone();
                bad[i] ^= 1;
                let expected = if i == 0 {
                    CryptoError::Malformed
                } else {
                    CryptoError::Authentication
                };
                assert_eq!(open(&bad), Err(expected), "byte {i}");
            }
            assert_eq!(open(&[]), Err(CryptoError::Malformed));
            assert_eq!(
                open(&blob[..RECORD_OVERHEAD - 1]),
                Err(CryptoError::Malformed)
            );
            assert_eq!(
                open(&blob[..blob.len() - 1]),
                Err(CryptoError::Authentication)
            );
        }
    }

    #[test]
    fn a_wrapped_key_of_the_wrong_length_is_malformed() {
        let amk = AccountMasterKey::generate();
        let key = derive_key(&amk.0, label::VAULT_KEY);
        let blob = wrap(&key, label::VAULT_KEY, &[1; 31]);
        assert_eq!(
            amk.unwrap_vault_key(&blob).unwrap_err(),
            CryptoError::Malformed
        );
    }

    #[test]
    fn short_export_keys_are_refused() {
        let amk = AccountMasterKey::generate();
        assert_eq!(
            amk.wrap_with_password(&[0; 31]),
            Err(CryptoError::InvalidExportKey(31))
        );
        assert_eq!(
            AccountMasterKey::unwrap_with_password(&[], &[]).unwrap_err(),
            CryptoError::InvalidExportKey(0)
        );
    }

    #[test]
    fn a_forgotten_password_is_replaced_with_the_recovery_key() {
        let recovery_key = RecoveryKey::generate();
        let vault_key = RecordKey::generate();
        let amk = AccountMasterKey::generate();
        let by_recovery = amk.wrap_with_recovery_key(&recovery_key);
        let wrapped_vault_key = amk.wrap_vault_key(&vault_key);
        drop(amk);

        let typed = RecoveryKey::parse(&recovery_key.phrase().to_uppercase()).unwrap();
        let amk = AccountMasterKey::unwrap_with_recovery_key(&typed, &by_recovery).unwrap();
        let by_new_password = amk.wrap_with_password(&[6; 64]).unwrap();
        drop(amk);

        let amk = AccountMasterKey::unwrap_with_password(&[6; 64], &by_new_password).unwrap();
        let unwrapped = amk.unwrap_vault_key(&wrapped_vault_key).unwrap();
        assert_eq!(unwrapped.0, vault_key.0);
    }

    #[test]
    fn the_key_is_hidden_and_wiped() {
        fn wiped<T: ZeroizeOnDrop>(_: &T) {}
        let amk = AccountMasterKey::generate();
        wiped(&amk);
        assert_eq!(format!("{amk:?}"), "AccountMasterKey(..)");
    }

    /// Pins the derivations and blobs. If this fails, existing accounts can't be
    /// opened any more: fix the code, not the values. They were computed by a
    /// separate Python implementation of the module docs, itself checked against
    /// the vectors of RFC 5869, RFC 8439 and draft-irtf-cfrg-xchacha.
    #[test]
    fn fixed_vectors() {
        let export_key: [u8; 64] = counting(0x00);
        let amk = AccountMasterKey(counting(0x40));
        let vault_key = RecordKey(counting(0x60));
        let nonce = XNonce::from(counting(0x80));
        let recovery_key = RecoveryKey::parse(PHRASE).unwrap();

        let by_password = password_wrapping_key(&export_key).unwrap();
        let by_recovery = recovery_key.wrapping_key();
        let vault = derive_key(&amk.0, label::VAULT_KEY);
        let identity = derive_key(&amk.0, label::IDENTITY_KEYS);

        for (key, label, plaintext, expected_key, expected_blob) in [
            (
                &by_password,
                label::AMK_BY_PASSWORD,
                &amk.0[..],
                "5f997ea5a7df324db7fd3c5aa06ac93667f4505c56d61fa2cee72d3df253daf3",
                "01808182838485868788898a8b8c8d8e8f90919293949596974db939cbaa1382a6d97388cd489c27cca7779bb9655a2da05987b9fdd92ed7a9bd3bea250776c750c4880700029b0d4b",
            ),
            (
                &by_recovery,
                label::AMK_BY_RECOVERY,
                &amk.0,
                "dc13584e64abe36e778883ae0ab1c0b000575c4251404bfc70fa91fb8f47eedb",
                "01808182838485868788898a8b8c8d8e8f9091929394959697bee499471320daf76fa175dbafbc2fde43799cd65c0346e1bd50328ea929bd50772fad40b5c892e917a07026c8e48486",
            ),
            (
                &vault,
                label::VAULT_KEY,
                &vault_key.0,
                "32f9e9f1b1113dcc93d2ed1473aa25e34a3af1afc608c011cc510f7b4797c673",
                "01808182838485868788898a8b8c8d8e8f909192939495969727a41238d3e737bb8a5ccfbb8170316565996c4a17c588985f6374c0e50ec609142958bd0eac254251f2929d212609f4",
            ),
            (
                &identity,
                label::IDENTITY_KEYS,
                b"identity private keys",
                "fcb4d3d17ff03d0ffcc77ab4602cc53f7639c24e2cc268ed80744c42a6fb9df6",
                "01808182838485868788898a8b8c8d8e8f909192939495969796ce1fb593d2fedaa0e2b4b35086f400d81346615b2513bb35a970658d269de80a0ca6f4b8",
            ),
        ] {
            assert_eq!(key[..], hex(expected_key), "{label}");
            let blob = wrap_with_nonce(key, label, &nonce, plaintext);
            assert_eq!(blob, hex(expected_blob), "{label}");
        }

        // The public functions open those blobs.
        let opened = AccountMasterKey::unwrap_with_password(&export_key, &hex("01808182838485868788898a8b8c8d8e8f90919293949596974db939cbaa1382a6d97388cd489c27cca7779bb9655a2da05987b9fdd92ed7a9bd3bea250776c750c4880700029b0d4b")).unwrap();
        assert_eq!(opened.0, amk.0);
        let opened =
            AccountMasterKey::unwrap_with_recovery_key(&recovery_key, &hex("01808182838485868788898a8b8c8d8e8f9091929394959697bee499471320daf76fa175dbafbc2fde43799cd65c0346e1bd50328ea929bd50772fad40b5c892e917a07026c8e48486")).unwrap();
        assert_eq!(opened.0, amk.0);
        let opened = amk.unwrap_vault_key(&hex("01808182838485868788898a8b8c8d8e8f909192939495969727a41238d3e737bb8a5ccfbb8170316565996c4a17c588985f6374c0e50ec609142958bd0eac254251f2929d212609f4")).unwrap();
        assert_eq!(opened.0, vault_key.0);
        let opened = amk.open_identity_keys(&hex("01808182838485868788898a8b8c8d8e8f909192939495969796ce1fb593d2fedaa0e2b4b35086f400d81346615b2513bb35a970658d269de80a0ca6f4b8")).unwrap();
        assert_eq!(opened[..], *b"identity private keys");
    }
}
