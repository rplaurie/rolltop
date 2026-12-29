//! The routes for syncing. `rolltop-wire` documents the protocol, and
//! [`crate::vault_object`] stores the records.
//!
//! The session's account decides whose vault a request works on, and nothing in the request
//! can change that.

use rolltop_wire::ApiError;
use rolltop_wire::live::Event;
use rolltop_wire::vault::{PullRequest, PullResponse, PushRequest, PushResponse, PushResult};

use crate::api::{ApiResult, Server};
use crate::db::CurrentSession;
use crate::space::quota;
use crate::vault_object::{Pulled, size_of};

pub async fn pull(
    server: &Server,
    session: CurrentSession,
    request: PullRequest,
) -> ApiResult<PullResponse> {
    let account = session.account();
    let page = match server.vaults.pull(&account, request.cursor).await? {
        Pulled::Page(page) => page,
        Pulled::CursorAhead => return Err(ApiError::CursorAhead.into()),
    };
    Ok(PullResponse {
        vault_id: page.vault_id,
        at_cursor: page.at_cursor,
        records: page.records,
        cursor: page.cursor,
        more: page.more,
        storage: Some(server.storage(&session, page.used)),
    })
}

pub async fn push(
    server: &Server,
    session: CurrentSession,
    request: PushRequest,
) -> ApiResult<PushResponse> {
    if !request.is_valid() {
        return Err(ApiError::InvalidRequest.into());
    }
    let (account, records) = (session.account(), request.records);
    // Nothing may grow if the server is full, however much of the quota is left.
    let limit = if server.are_vaults_full_for(&session) {
        0
    } else {
        quota(session.age)
    };
    let growth = if session.is_young() {
        server.vaults.growth(&account, &records, limit).await?
    } else {
        0
    };
    let pushed = records.iter().map(size_of).sum();
    server.count_push(&session, pushed, growth).await?;

    let pushed = server.vaults.push(&account, records, limit).await?;
    // Also for a repeated push: the first may have ended before it got here.
    if (pushed.results.iter()).any(|result| matches!(result, PushResult::Accepted { .. })) {
        server.note_vault_size(&session, pushed.database_size);
        server.tell_other_macs(&session, Event::RecordsChanged);
    }
    Ok(PushResponse {
        results: pushed.results,
        storage: server.storage(&session, pushed.used),
    })
}
