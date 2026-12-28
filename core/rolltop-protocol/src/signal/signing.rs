//! Signatures of the account key: XEdDSA, as libsignal signs prekeys.

use libsignal_protocol::{KeyPair, PrivateKey, PublicKey};
use zeroize::Zeroizing;

use super::rng;

pub(crate) struct SigningKey(KeyPair);

impl SigningKey {
    pub fn generate() -> Self {
        Self(KeyPair::generate(&mut rng()))
    }

    pub fn from_private_key(bytes: &[u8; 32]) -> Self {
        let private_key = PrivateKey::deserialize(bytes).expect("any 32 bytes are a private key");
        Self(
            private_key
                .try_into()
                .expect("a private key has a public key"),
        )
    }

    pub fn private_key(&self) -> Zeroizing<[u8; 32]> {
        let bytes = Zeroizing::new(self.0.private_key.serialize());
        Zeroizing::new(bytes[..].try_into().expect("a private key is 32 bytes"))
    }

    pub fn public_key(&self) -> [u8; 33] {
        let bytes = self.0.public_key.serialize();
        bytes[..].try_into().expect("a public key is 33 bytes")
    }

    pub fn sign(&self, message: &[u8]) -> Box<[u8]> {
        self.0
            .private_key
            .calculate_signature(message, &mut rng())
            .expect("signing can't fail")
    }
}

/// Whether `signature` is `public_key`'s for `message`. False if the key is malformed.
pub(crate) fn verify(public_key: &[u8], message: &[u8], signature: &[u8]) -> bool {
    PublicKey::deserialize(public_key).is_ok_and(|key| key.verify_signature(message, signature))
}
