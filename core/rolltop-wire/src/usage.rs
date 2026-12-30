//! How much of what an account may store and send is used. The crate documentation has more,
//! under "Usage".

use serde::{Deserialize, Serialize};

use crate::vault::Storage;

/// A `POST` with a JSON body and a session token. Older servers don't have it.
pub const PATH: &str = "/account/usage";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UsageRequest {}

/// Only numbers, and only about the session's own account.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct UsageResponse {
    pub storage: Storage,
    /// `None` once the storage limit doesn't grow any more.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub storage_growth: Option<StorageGrowth>,
    /// The bytes of the letters sent, within a day.
    pub letter_bytes: Allowance,
    /// How many letters were sent, within an hour.
    pub letters: Allowance,
}

/// How the storage limit grows, in bytes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct StorageGrowth {
    pub per_day: u64,
    /// It never gets higher than this.
    pub up_to: u64,
}

/// Something that is limited over time. What is used comes back bit by bit, and all of it
/// within the period.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Allowance {
    /// What isn't back yet. Never over the limit.
    pub used: u64,
    pub limit: u64,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn json_form() {
        let mut usage = UsageResponse {
            storage: Storage {
                used: 1,
                limit: 2,
                limit_grows_in_seconds: Some(3),
                server_is_full: false,
            },
            storage_growth: Some(StorageGrowth {
                per_day: 4,
                up_to: 5,
            }),
            letter_bytes: Allowance { used: 6, limit: 7 },
            letters: Allowance { used: 8, limit: 9 },
        };
        let json = serde_json::json!({
            "storage": { "used": 1, "limit": 2, "limit_grows_in_seconds": 3 },
            "storage_growth": { "per_day": 4, "up_to": 5 },
            "letter_bytes": { "used": 6, "limit": 7 },
            "letters": { "used": 8, "limit": 9 },
        });
        assert_eq!(serde_json::to_value(usage).unwrap(), json);
        assert_eq!(
            serde_json::from_value::<UsageResponse>(json).unwrap(),
            usage
        );
        usage.storage_growth = None;
        let json = serde_json::to_value(usage).unwrap();
        assert_eq!(json.get("storage_growth"), None);
        assert_eq!(
            serde_json::from_value::<UsageResponse>(json).unwrap(),
            usage
        );
    }
}
