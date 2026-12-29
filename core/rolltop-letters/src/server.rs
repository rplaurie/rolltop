//! How the types of the server and those of `rolltop-protocol` turn into each other.

use rolltop_protocol as protocol;
use rolltop_protocol::{DeviceAddress, IdentityKey, ProtocolError, SignedDeviceList};
use rolltop_wire::account::AccountId;
use rolltop_wire::letters::*;

fn public_key(bytes: Vec<u8>) -> PublicKey {
    PublicKey::new(bytes).expect("libsignal's public keys have an allowed length")
}

fn signed_prekey(prekey: protocol::SignedPrekey) -> SignedPrekey {
    SignedPrekey {
        id: prekey.id,
        public_key: public_key(prekey.public_key),
        signature: Signature::new(prekey.signature).expect("signatures have 64 bytes"),
    }
}

pub(crate) fn one_time(prekeys: protocol::OneTimePrekeys) -> OneTimePrekeys {
    let prekey = |prekey: protocol::Prekey| Prekey {
        id: prekey.id,
        public_key: public_key(prekey.public_key),
    };
    OneTimePrekeys {
        prekeys: prekeys.prekeys.into_iter().map(prekey).collect(),
        kem_prekeys: (prekeys.kem_prekeys.into_iter())
            .map(signed_prekey)
            .collect(),
    }
}

pub(crate) fn prekeys(prekeys: protocol::DevicePrekeys) -> (SignedPrekeys, OneTimePrekeys) {
    let signed = SignedPrekeys {
        signed_prekey: signed_prekey(prekeys.signed_prekey),
        last_resort_kem_prekey: signed_prekey(prekeys.last_resort_kem_prekey),
    };
    (signed, one_time(prekeys.one_time))
}

pub(crate) fn wire_key(key: &IdentityKey) -> PublicKey {
    public_key(key.0.clone())
}

pub(crate) fn device_list(list: &SignedDeviceList) -> DeviceList {
    DeviceList::new(list.as_bytes().to_vec()).expect("a signed list has an allowed length")
}

pub(crate) fn bundle(bundle: PrekeyBundle, identity_key: IdentityKey) -> protocol::PrekeyBundle {
    let signed = |prekey: SignedPrekey| protocol::SignedPrekey {
        id: prekey.id,
        public_key: prekey.public_key.as_bytes().to_vec(),
        signature: prekey.signature.as_bytes().to_vec(),
    };
    protocol::PrekeyBundle {
        identity_key,
        registration_id: bundle.registration_id,
        signed_prekey: signed(bundle.signed_prekey),
        kem_prekey: signed(bundle.kem_prekey),
        one_time_prekey: bundle.one_time_prekey.map(|prekey| protocol::Prekey {
            id: prekey.id,
            public_key: prekey.public_key.as_bytes().to_vec(),
        }),
    }
}

/// `None` if it is longer than any that this version of libsignal makes.
pub(crate) fn key(envelope: protocol::Envelope) -> Option<KeyEnvelope> {
    Some(KeyEnvelope {
        device: envelope.to.device(),
        kind: match envelope.kind {
            protocol::EnvelopeKind::Handshake => EnvelopeKind::Handshake,
            protocol::EnvelopeKind::Message => EnvelopeKind::Message,
        },
        ciphertext: KeyCiphertext::new(envelope.ciphertext)?,
    })
}

pub(crate) fn waiting(
    letter: &WaitingLetter,
    to: DeviceAddress,
) -> Result<protocol::Envelope, ProtocolError> {
    Ok(protocol::Envelope {
        from: address(&letter.from, letter.from_device)?,
        to,
        letter_id: *letter.letter_id.as_bytes(),
        kind: match letter.kind {
            EnvelopeKind::Handshake => protocol::EnvelopeKind::Handshake,
            EnvelopeKind::Message => protocol::EnvelopeKind::Message,
        },
        ciphertext: letter.ciphertext.as_bytes().to_vec(),
    })
}

pub(crate) fn address(account: &AccountId, device: u8) -> Result<DeviceAddress, ProtocolError> {
    DeviceAddress::new(account.to_text(), device)
}
