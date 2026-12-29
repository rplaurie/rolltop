//! The requests for letters. `rolltop-letters` decides what to send.

use std::time::Duration;

use rolltop_wire::letters::*;

use crate::transport::Limits;
use crate::{Result, SignedInServer};

/// A letter is up to 2 MB, however many devices it is for, and a page of letters 4 MB. That takes
/// a slow connection minutes.
const LIMITS: Limits = Limits {
    time: Duration::from_secs(300),
    answer: (MAX_RECEIVED_BYTES / 3 * 4 + MAX_RECEIVED_LETTERS * 512) as u64,
};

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
        self.client
            .0
            .post(path::REGISTER_DEVICE, self.token(), request)
    }

    fn publish_devices(&self, request: &PublishDevicesRequest) -> Result<PublishDevicesResponse> {
        self.client
            .0
            .post_within(LIMITS, path::PUBLISH_DEVICES, self.token(), request)
    }

    fn upload_prekeys(&self, request: &UploadPrekeysRequest) -> Result<UploadPrekeysResponse> {
        self.client
            .0
            .post_within(LIMITS, path::UPLOAD_PREKEYS, self.token(), request)
    }

    fn find_recipient(&self, request: &FindRecipientRequest) -> Result<FindRecipientResponse> {
        self.client
            .0
            .post(path::FIND_RECIPIENT, self.token(), request)
    }

    fn devices(&self, request: &DevicesRequest) -> Result<DevicesResponse> {
        self.client.0.post(path::DEVICES, self.token(), request)
    }

    fn bundles(&self, request: &BundlesRequest) -> Result<BundlesResponse> {
        self.client.0.post(path::BUNDLES, self.token(), request)
    }

    fn send(&self, request: &SendRequest) -> Result<SendResponse> {
        self.client
            .0
            .post_within(LIMITS, path::SEND, self.token(), request)
    }

    fn receive(&self, request: &ReceiveRequest) -> Result<ReceiveResponse> {
        self.client
            .0
            .post_within(LIMITS, path::RECEIVE, self.token(), request)
    }

    fn acknowledge(&self, request: &AcknowledgeRequest) -> Result<AcknowledgeResponse> {
        self.client.0.post(path::ACKNOWLEDGE, self.token(), request)
    }
}
