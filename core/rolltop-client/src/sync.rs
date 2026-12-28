//! The requests for syncing the vault. `rolltop-sync` decides what to send.

use std::time::Duration;

use rolltop_wire::account::SessionToken;
use rolltop_wire::vault::{
    MAX_BATCH_BYTES, MAX_PULL_RECORDS, PullRequest, PullResponse, PushRequest, PushResponse, path,
};

use crate::transport::Limits;
use crate::{Client, Result};

/// A page or a push is up to 4 MB, which takes a slow connection minutes.
const LIMITS: Limits = Limits {
    time: Duration::from_secs(300),
    answer: (MAX_BATCH_BYTES / 3 * 4 + MAX_PULL_RECORDS * 256) as u64,
};

impl Client {
    /// Gets one page of the records that changed after `cursor`.
    pub fn pull(&self, token: &SessionToken, cursor: u64) -> Result<PullResponse> {
        let request = PullRequest { cursor };
        self.0
            .post_within(LIMITS, path::PULL, Some(token), &request)
    }

    /// Sends new versions of records. The server refuses a request that isn't valid.
    pub fn push(&self, token: &SessionToken, request: &PushRequest) -> Result<PushResponse> {
        self.0.post_within(LIMITS, path::PUSH, Some(token), request)
    }
}
