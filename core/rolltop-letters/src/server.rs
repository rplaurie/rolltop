//! The server, and how its types and those of `rolltop-protocol` turn into each other.

use rolltop_client::Result;
use rolltop_protocol as protocol;
use rolltop_protocol::{DeviceAddress, IdentityKey, ProtocolError, SignedDeviceList};
use rolltop_sync::SignedInServer;
use rolltop_wire::account::AccountId;
use rolltop_wire::letters as wire;
use rolltop_wire::letters::*;

/// The requests for letters, for one session.
pub trait Server {
    fn register_device(&self, request: &RegisterDeviceRequest) -> Result<RegisterDeviceResponse>;
    fn publish_devices(&self, request: &PublishDevicesRequest) -> Result<PublishDevicesResponse>;
    fn upload_prekeys(&self, request: &UploadPrekeysRequest) -> Result<UploadPrekeysResponse>;
    fn find_recipient(&self, request: &FindRecipientRequest) -> Result<FindRecipientResponse>;
    fn devices(&self, request: &DevicesRequest) -> Result<DevicesResponse>;
    fn bundles(&self, request: &BundlesRequest) -> Result<BundlesResponse>;
    fn send(&self, request: &SendRequest) -> Result<SendResponse>;
    fn receive(&self, request: &ReceiveRequest) -> Result<ReceiveResponse>;
    fn acknowledge(&self, request: &AcknowledgeRequest) -> Result<AcknowledgeResponse>;
}

impl Server for SignedInServer<'_> {
    fn register_device(&self, request: &RegisterDeviceRequest) -> Result<RegisterDeviceResponse> {
        self.client.register_device(&self.session.token, request)
    }

    fn publish_devices(&self, request: &PublishDevicesRequest) -> Result<PublishDevicesResponse> {
        self.client.publish_devices(&self.session.token, request)
    }

    fn upload_prekeys(&self, request: &UploadPrekeysRequest) -> Result<UploadPrekeysResponse> {
        self.client.upload_prekeys(&self.session.token, request)
    }

    fn find_recipient(&self, request: &FindRecipientRequest) -> Result<FindRecipientResponse> {
        self.client.find_recipient(&self.session.token, request)
    }

    fn devices(&self, request: &DevicesRequest) -> Result<DevicesResponse> {
        self.client.devices(&self.session.token, request)
    }

    fn bundles(&self, request: &BundlesRequest) -> Result<BundlesResponse> {
        self.client.bundles(&self.session.token, request)
    }

    fn send(&self, request: &SendRequest) -> Result<SendResponse> {
        self.client.send_letter(&self.session.token, request)
    }

    fn receive(&self, request: &ReceiveRequest) -> Result<ReceiveResponse> {
        self.client.receive_letters(&self.session.token, request)
    }

    fn acknowledge(&self, request: &AcknowledgeRequest) -> Result<AcknowledgeResponse> {
        (self.client).acknowledge_letters(&self.session.token, request)
    }
}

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

/// `None` if a letter came out too large to send, which `write` prevents.
pub(crate) fn envelope(envelope: protocol::Envelope) -> Option<wire::Envelope> {
    Some(wire::Envelope {
        device: envelope.to.device(),
        kind: match envelope.kind {
            protocol::EnvelopeKind::Handshake => EnvelopeKind::Handshake,
            protocol::EnvelopeKind::Message => EnvelopeKind::Message,
        },
        ciphertext: EnvelopeCiphertext::new(envelope.ciphertext)?,
    })
}

pub(crate) fn waiting(
    letter: &WaitingLetter,
    to: DeviceAddress,
) -> Result<protocol::Envelope, ProtocolError> {
    Ok(protocol::Envelope {
        from: address(&letter.from, letter.from_device)?,
        to,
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
