//! The signed list of an account's devices.

use std::fmt;

use rolltop_crypto::{AccountMasterKey, CryptoError};
use zeroize::Zeroizing;

use crate::signal::{SigningKey, verify};
use crate::{IdentityKey, ProtocolError, Result};

/// Format byte of a [`SignedDeviceList`] and of the private key in [`AccountIdentity::seal`].
const FORMAT_V1: u8 = 1;
/// What the account key signs starts with this and a zero byte. A signature for anything
/// else needs a label of its own. Never change or reuse one.
const DEVICE_LIST_LABEL: &[u8] = b"rolltop v1 signed device list";
/// Length of a serialized public key: libsignal's type byte (5) and 32 bytes of X25519.
const PUBLIC_KEY_LEN: usize = 33;
const SIGNATURE_LEN: usize = 64;

/// An account's long-term letter identity: the key pair that signs its device list.
///
/// There is one per account, made at sign-up and shared by all of the user's Macs. The
/// server keeps only the blob from [`seal`](Self::seal). `Debug` hides the private key.
///
/// It is needed only to add or remove a device. Whoever has it can add devices, so don't
/// keep it on disk: open it again from the account master key when it is needed.
pub struct AccountIdentity(SigningKey);

impl AccountIdentity {
    /// Makes the key pair of a new account. Only for sign-up: for an account that has one,
    /// a new key would be reported to every contact. If the server says that an existing
    /// account has none, treat that as an error.
    pub fn generate() -> Self {
        Self(SigningKey::generate())
    }

    /// Encrypts the private key for the user's own Macs, with the key derived from the
    /// account master key for this purpose. The plaintext is
    /// `format 1 ‖ private key (32 bytes)`.
    pub fn seal(&self, amk: &AccountMasterKey) -> Vec<u8> {
        let mut plaintext = Zeroizing::new(vec![FORMAT_V1]);
        // Reserved first, so that growing leaves no copy of the key behind.
        plaintext.reserve_exact(32);
        plaintext.extend_from_slice(&*self.0.private_key());
        amk.seal_identity_keys(&plaintext)
    }

    /// Opens a blob from [`seal`](Self::seal).
    pub fn open(amk: &AccountMasterKey, sealed: &[u8]) -> Result<Self, CryptoError> {
        let plaintext = amk.open_identity_keys(sealed)?;
        let private_key = match plaintext.split_first() {
            Some((&FORMAT_V1, key)) => key.try_into().map_err(|_| CryptoError::Malformed)?,
            _ => return Err(CryptoError::Malformed),
        };
        let private_key = Zeroizing::new(private_key);
        Ok(Self(SigningKey::from_private_key(&private_key)))
    }

    /// The public key, which contacts remember.
    pub fn public_key(&self) -> AccountKey {
        AccountKey(self.0.public_key())
    }
}

impl fmt::Debug for AccountIdentity {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("AccountIdentity(..)")
    }
}

/// The public half of an [`AccountIdentity`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AccountKey([u8; PUBLIC_KEY_LEN]);

impl AccountKey {
    /// Reads the bytes from [`as_bytes`](Self::as_bytes).
    pub fn from_bytes(bytes: &[u8]) -> Result<Self> {
        public_key(bytes)
            .map(Self)
            .ok_or(ProtocolError::InvalidDeviceList(
                "the account key is malformed",
            ))
    }

    pub fn as_bytes(&self) -> &[u8] {
        &self.0
    }
}

fn public_key(bytes: &[u8]) -> Option<[u8; PUBLIC_KEY_LEN]> {
    // The type byte of an X25519 key, the only type libsignal has.
    bytes.try_into().ok().filter(|key: &[u8; 33]| key[0] == 5)
}

/// A device on a [`SignedDeviceList`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ListedDevice {
    /// The device number, as in [`DeviceAddress`](crate::DeviceAddress).
    pub device: u8,
    pub identity_key: IdentityKey,
}

/// All the devices of an account, signed with the account's key.
///
/// The only ways to get one are to sign it and to read it with
/// [`from_bytes`](Self::from_bytes), so the signature is always valid for
/// [`account_key`](Self::account_key). Whether that key is the account's is for
/// [`LetterSessions::update_devices`](crate::LetterSessions::update_devices) to check.
///
/// # Format
///
/// Integers are big-endian. The signature is XEdDSA over
/// `"rolltop v1 signed device list" ‖ 0x00 ‖` everything before the signature.
///
/// | Bytes | Contents |
/// |---|---|
/// | 1 | Format: 1 |
/// | 33 | Account key |
/// | 8 | Version, from 1 |
/// | 1 | Length of the account id, from 1 |
/// | … | Account id, UTF-8 |
/// | 1 | Number of devices, 0 to 127 |
/// | 34 each | Device number (1) and its identity key (33), by ascending number |
/// | 64 | Signature |
///
/// Contents have exactly one encoding, and anything else is refused. This can't change
/// once accounts exist. Fixed test vectors in this module pin it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SignedDeviceList {
    account: String,
    account_key: AccountKey,
    version: u64,
    devices: Vec<ListedDevice>,
    bytes: Vec<u8>,
}

impl SignedDeviceList {
    /// Reads a list and checks its signature.
    pub fn from_bytes(bytes: &[u8]) -> Result<Self> {
        let list = Self::parse(bytes).ok_or(ProtocolError::InvalidDeviceList("malformed"))?;
        let (body, signature) = bytes.split_at(bytes.len() - SIGNATURE_LEN);
        if !verify(&list.account_key.0, &signed_message(body), signature) {
            return Err(ProtocolError::InvalidDeviceList("the signature is wrong"));
        }
        Ok(list)
    }

    /// Reads everything but the signature, which is known to be there.
    fn parse(bytes: &[u8]) -> Option<Self> {
        let mut rest = bytes.get(..bytes.len().checked_sub(SIGNATURE_LEN)?)?;
        let mut take = |len: usize| {
            let (taken, after) = rest.split_at_checked(len)?;
            rest = after;
            Some(taken)
        };
        if take(1)? != [FORMAT_V1] {
            return None;
        }
        let account_key = AccountKey(public_key(take(PUBLIC_KEY_LEN)?)?);
        let version = u64::from_be_bytes(take(8)?.try_into().ok()?);
        let account_len = take(1)?[0];
        let account = String::from_utf8(take(account_len.into())?.to_vec()).ok()?;
        let mut devices = Vec::new();
        for _ in 0..take(1)?[0] {
            devices.push(ListedDevice {
                device: take(1)?[0],
                identity_key: IdentityKey(public_key(take(PUBLIC_KEY_LEN)?)?.to_vec()),
            });
        }
        let ascending = devices.is_sorted_by(|a, b| a.device < b.device);
        let in_range = devices.iter().all(|d| (1..=127).contains(&d.device));
        let valid = rest.is_empty() && version > 0 && !account.is_empty() && ascending && in_range;
        valid.then(|| Self {
            account,
            account_key,
            version,
            devices,
            bytes: bytes.to_vec(),
        })
    }

    pub(crate) fn sign(
        identity: &AccountIdentity,
        account: &str,
        version: u64,
        mut devices: Vec<ListedDevice>,
    ) -> Result<Self> {
        devices.sort_by_key(|d| d.device);
        let account_len = u8::try_from(account.len()).map_err(|_| ProtocolError::InvalidAddress)?;
        let count = u8::try_from(devices.len()).expect("at most one device for each number");
        let mut bytes = vec![FORMAT_V1];
        bytes.extend(identity.public_key().0);
        bytes.extend(version.to_be_bytes());
        bytes.push(account_len);
        bytes.extend(account.as_bytes());
        bytes.push(count);
        for device in &devices {
            bytes.push(device.device);
            bytes.extend(&device.identity_key.0);
        }
        bytes.extend(identity.0.sign(&signed_message(&bytes)));
        // Checks the result as a contact will.
        Self::from_bytes(&bytes)
    }

    /// The form to publish.
    pub fn as_bytes(&self) -> &[u8] {
        &self.bytes
    }

    pub fn account(&self) -> &str {
        &self.account
    }

    pub fn account_key(&self) -> &AccountKey {
        &self.account_key
    }

    /// Goes up by one with each change.
    pub fn version(&self) -> u64 {
        self.version
    }

    /// By ascending number.
    pub fn devices(&self) -> &[ListedDevice] {
        &self.devices
    }

    /// The identity key listed for a device number.
    pub fn identity_key(&self, device: u8) -> Option<&IdentityKey> {
        let listed = self.devices.iter().find(|d| d.device == device)?;
        Some(&listed.identity_key)
    }

    /// Whether both say the same. A second signature over the same contents may differ.
    pub(crate) fn same_contents(&self, other: &Self) -> bool {
        let body = |list: &Self| list.bytes.len() - SIGNATURE_LEN;
        self.bytes[..body(self)] == other.bytes[..body(other)]
    }
}

fn signed_message(body: &[u8]) -> Vec<u8> {
    [DEVICE_LIST_LABEL, &[0], body].concat()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hex(s: &str) -> Vec<u8> {
        let digits = s.as_bytes().chunks(2);
        digits
            .map(|d| u8::from_str_radix(std::str::from_utf8(d).unwrap(), 16).unwrap())
            .collect()
    }

    /// The account master key 40 41 … 5f, from the vectors in rolltop-crypto.
    fn amk() -> AccountMasterKey {
        let export_key: [u8; 64] = std::array::from_fn(|i| i as u8);
        let wrapped = "01808182838485868788898a8b8c8d8e8f90919293949596974db939cbaa1382a6d97388cd489c27cca7779bb9655a2da05987b9fdd92ed7a9bd3bea250776c750c4880700029b0d4b";
        AccountMasterKey::unwrap_with_password(&export_key, &hex(wrapped)).unwrap()
    }

    const ACCOUNT: &str = "AQEBAQEBAQEBAQEBAQEBAQ";
    /// The private key 48 49 … 67, sealed.
    const SEALED: &str = "01808182838485868788898a8b8c8d8e8f9091929394959697fee23391acf7c7edcfc2978875b3d533af207a4273da1072209351a7b62a208147883702d91a55051963445c3bf62571e8";
    const ACCOUNT_KEY: &str = "053bb78502511363650e3733010ca6f369c6404bf1491c6abf7df4c0840fc64735";
    const DEVICE_1: &str = "05392d174a38b3b1beafaf1fe824870841c5fa531bc6eafdb6402c124664488c1c";
    const DEVICE_5: &str = "051349ac6a06c18c9fb1cc6f15b1907ca645b45fe524716d690bb29f354dffa76e";
    /// Version 3, with devices 1 and 5.
    const LIST: &str = "01053bb78502511363650e3733010ca6f369c6404bf1491c6abf7df4c0840fc6473500000000000000031641514542415145424151454241514542415145424151020105392d174a38b3b1beafaf1fe824870841c5fa531bc6eafdb6402c124664488c1c05051349ac6a06c18c9fb1cc6f15b1907ca645b45fe524716d690bb29f354dffa76e0d6a70b043abfe3aa634a6c96cb12e115b57533f3b4127087b0229a2b036527ea3eeb812e9a0f6ae0a4107b35232d3b9d0d6f9c367a30e96f5c700b8da5ec50e";
    /// Version 4, with no devices.
    const EMPTY_LIST: &str = "01053bb78502511363650e3733010ca6f369c6404bf1491c6abf7df4c0840fc647350000000000000004164151454241514542415145424151454241514542415100d0bb7a875363a5a5b4c99f6aa701a07545fcf2afe492178ccf9999ede34f9474d4a7d40972b9d0e931d720977aa8745f310bc4938ac51fcf942e9bab9e1c590b";

    fn devices() -> Vec<ListedDevice> {
        [(1, DEVICE_1), (5, DEVICE_5)]
            .map(|(device, key)| ListedDevice {
                device,
                identity_key: IdentityKey(hex(key)),
            })
            .to_vec()
    }

    /// Pins the formats. If this fails, contacts can't check existing accounts any more: fix
    /// the code, not the values. They were made by a separate Python implementation of
    /// XEdDSA and XChaCha20-Poly1305 from the docs, itself checked against RFC 8032,
    /// libsignal's own key vector and the vectors in rolltop-crypto.
    #[test]
    fn fixed_vectors() {
        let identity = AccountIdentity::open(&amk(), &hex(SEALED)).unwrap();
        assert!(identity.0.private_key().iter().copied().eq(0x48..0x68));
        assert_eq!(identity.public_key().as_bytes(), hex(ACCOUNT_KEY));

        for (blob, version, devices) in [(LIST, 3, devices()), (EMPTY_LIST, 4, Vec::new())] {
            let list = SignedDeviceList::from_bytes(&hex(blob)).unwrap();
            assert_eq!(list.account(), ACCOUNT);
            assert_eq!(*list.account_key(), identity.public_key());
            assert_eq!(list.version(), version);
            assert_eq!(list.devices(), devices);
            assert_eq!(list.as_bytes(), hex(blob));

            // The signature is randomized, so only the rest can be compared.
            let signed = SignedDeviceList::sign(&identity, ACCOUNT, version, devices).unwrap();
            assert!(signed.same_contents(&list));
            assert_eq!(signed.as_bytes().len(), list.as_bytes().len());
        }
    }

    #[test]
    fn every_tampered_byte_is_rejected() {
        let good = hex(LIST);
        for i in 0..good.len() {
            for bit in 0..8 {
                let mut bad = good.clone();
                bad[i] ^= 1 << bit;
                let error = SignedDeviceList::from_bytes(&bad).unwrap_err();
                assert!(matches!(error, ProtocolError::InvalidDeviceList(_)), "{i}");
            }
        }
        for len in 0..good.len() {
            SignedDeviceList::from_bytes(&good[..len]).unwrap_err();
        }
        SignedDeviceList::from_bytes(&[good, vec![0]].concat()).unwrap_err();
    }

    /// Even the account's own signature doesn't make these valid.
    #[test]
    fn a_list_has_one_encoding() {
        let identity = AccountIdentity::generate();
        let list = |account: &str, version, numbers: &[u8]| {
            let mut body = vec![FORMAT_V1];
            body.extend(identity.public_key().as_bytes());
            body.extend(u64::to_be_bytes(version));
            body.push(account.len() as u8);
            body.extend(account.as_bytes());
            body.push(numbers.len() as u8);
            for number in numbers {
                body.push(*number);
                body.extend(hex(DEVICE_1));
            }
            body
        };
        let read = |body: &[u8], label: &[u8]| {
            let signature = identity.0.sign(&[label, &[0], body].concat());
            SignedDeviceList::from_bytes(&[body, &signature].concat())
        };
        read(&list("ada", 1, &[1, 2, 127]), DEVICE_LIST_LABEL).unwrap();

        let mut other_format = list("ada", 1, &[1]);
        other_format[0] = 2;
        for (body, what) in [
            (list("ada", 1, &[2, 1]), "not in order"),
            (list("ada", 1, &[1, 1]), "the same number twice"),
            (list("ada", 1, &[0]), "number 0"),
            (list("ada", 1, &[128]), "number 128"),
            (list("ada", 0, &[1]), "version 0"),
            (list("", 1, &[1]), "no account"),
            ([list("ada", 1, &[1]), vec![0]].concat(), "bytes left over"),
            (other_format, "another format"),
        ] {
            assert!(read(&body, DEVICE_LIST_LABEL).is_err(), "{what}");
        }
        assert!(read(&list("ada", 1, &[1]), b"rolltop v1 something else").is_err());
    }

    #[test]
    fn an_account_id_has_to_fit() {
        let identity = AccountIdentity::generate();
        let longest = "a".repeat(255);
        SignedDeviceList::sign(&identity, &longest, 1, devices()).unwrap();
        let error = SignedDeviceList::sign(&identity, &"a".repeat(256), 1, devices()).unwrap_err();
        assert!(matches!(error, ProtocolError::InvalidAddress));
    }

    #[test]
    fn the_private_key_opens_only_with_the_same_master_key() {
        let (amk, identity) = (AccountMasterKey::generate(), AccountIdentity::generate());
        let sealed = identity.seal(&amk);
        let opened = AccountIdentity::open(&amk, &sealed).unwrap();
        assert_eq!(opened.public_key(), identity.public_key());
        let error = AccountIdentity::open(&AccountMasterKey::generate(), &sealed).unwrap_err();
        assert_eq!(error, CryptoError::Authentication);

        for plaintext in [&[][..], &[FORMAT_V1; 32], &[FORMAT_V1; 34], &[2; 33]] {
            let error = AccountIdentity::open(&amk, &amk.seal_identity_keys(plaintext));
            assert_eq!(error.unwrap_err(), CryptoError::Malformed);
        }
        assert_eq!(format!("{identity:?}"), "AccountIdentity(..)");
    }
}
