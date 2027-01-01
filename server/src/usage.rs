//! The route that tells an account how much of its storage and of its letters is used.
//!
//! Everything comes from what the server has anyway: the vault's own sum, the account's age,
//! and the counter of the limit for letters. Asking changes none of them.

use rolltop_wire::usage::{UsageRequest, UsageResponse};

use crate::api::{ApiResult, Server};
use crate::db::CurrentSession;
use crate::letters::LETTERS_BY_ACCOUNT;
use crate::rate_limit::{HOUR, Limit};
use crate::space::storage_growth;

const USAGE_BY_ACCOUNT: Limit = Limit::new("usage by account", 120, HOUR);

pub async fn usage(
    server: &Server,
    session: CurrentSession,
    _: UsageRequest,
) -> ApiResult<UsageResponse> {
    let account_id = &session.account_id;
    server.count(&[(&USAGE_BY_ACCOUNT, account_id)]).await?;
    let used = server.vaults.used(&session.account()).await?;
    Ok(UsageResponse {
        storage: server.storage(&session, used),
        storage_growth: storage_growth(session.age),
        letters: server.used(&LETTERS_BY_ACCOUNT, account_id).await?,
    })
}
