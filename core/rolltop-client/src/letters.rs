//! The requests for letters. `rolltop-letters` decides what to send.

use std::time::Duration;

use rolltop_wire::account::SessionToken;
use rolltop_wire::letters::*;

use crate::transport::Limits;
use crate::{Client, Result};

/// A letter is up to 2 MB, however many devices it is for, and a page of letters 4 MB. That takes
/// a slow connection minutes.
const LIMITS: Limits = Limits {
    time: Duration::from_secs(300),
    answer: (MAX_RECEIVED_BYTES / 3 * 4 + MAX_RECEIVED_LETTERS * 512) as u64,
};

impl Client {
    pub fn register_device(
        &self,
        token: &SessionToken,
        request: &RegisterDeviceRequest,
    ) -> Result<RegisterDeviceResponse> {
        self.0.post(path::REGISTER_DEVICE, Some(token), request)
    }

    pub fn publish_devices(
        &self,
        token: &SessionToken,
        request: &PublishDevicesRequest,
    ) -> Result<PublishDevicesResponse> {
        self.0
            .post_within(LIMITS, path::PUBLISH_DEVICES, Some(token), request)
    }

    pub fn upload_prekeys(
        &self,
        token: &SessionToken,
        request: &UploadPrekeysRequest,
    ) -> Result<UploadPrekeysResponse> {
        self.0
            .post_within(LIMITS, path::UPLOAD_PREKEYS, Some(token), request)
    }

    pub fn find_recipient(
        &self,
        token: &SessionToken,
        request: &FindRecipientRequest,
    ) -> Result<FindRecipientResponse> {
        self.0.post(path::FIND_RECIPIENT, Some(token), request)
    }

    pub fn devices(
        &self,
        token: &SessionToken,
        request: &DevicesRequest,
    ) -> Result<DevicesResponse> {
        self.0.post(path::DEVICES, Some(token), request)
    }

    pub fn bundles(
        &self,
        token: &SessionToken,
        request: &BundlesRequest,
    ) -> Result<BundlesResponse> {
        self.0.post(path::BUNDLES, Some(token), request)
    }

    pub fn send_letter(&self, token: &SessionToken, request: &SendRequest) -> Result<SendResponse> {
        self.0.post_within(LIMITS, path::SEND, Some(token), request)
    }

    pub fn receive_letters(
        &self,
        token: &SessionToken,
        request: &ReceiveRequest,
    ) -> Result<ReceiveResponse> {
        self.0
            .post_within(LIMITS, path::RECEIVE, Some(token), request)
    }

    pub fn acknowledge_letters(
        &self,
        token: &SessionToken,
        request: &AcknowledgeRequest,
    ) -> Result<AcknowledgeResponse> {
        self.0.post(path::ACKNOWLEDGE, Some(token), request)
    }
}
