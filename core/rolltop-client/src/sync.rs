//! The requests for syncing the vault. `rolltop-sync` decides what to send.

use std::time::Duration;

use rolltop_wire::vault::{
    MAX_BATCH_BYTES, MAX_PULL_RECORDS, PullRequest, PullResponse, PushRequest, PushResponse, path,
};

use crate::transport::Limits;
use crate::{Result, SignedInServer};

/// A page or a push is up to 4 MB, which takes a slow connection minutes.
const LIMITS: Limits = Limits {
    time: Duration::from_secs(300),
    answer: (MAX_BATCH_BYTES / 3 * 4 + MAX_PULL_RECORDS * 256) as u64,
};

/// The server, for one account.
pub trait Server {
    /// Gets one page of the records that changed after `cursor`.
    fn pull(&self, cursor: u64) -> Result<PullResponse>;
    /// Sends new versions of records. The server refuses a request that isn't valid.
    fn push(&self, request: &PushRequest) -> Result<PushResponse>;
}

impl Server for SignedInServer<'_> {
    fn pull(&self, cursor: u64) -> Result<PullResponse> {
        let request = PullRequest { cursor };
        self.client
            .0
            .post_within(LIMITS, path::PULL, self.token(), &request)
    }

    fn push(&self, request: &PushRequest) -> Result<PushResponse> {
        self.client
            .0
            .post_within(LIMITS, path::PUSH, self.token(), request)
    }
}
