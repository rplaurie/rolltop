//! Rolltop backend. Stores only ciphertext.

use rand::RngCore;
use rolltop_wire::account::path;
use rolltop_wire::letters::{
    MAX_ACKNOWLEDGE_BODY, MAX_PREKEYS_BODY, MAX_SEND_BODY, path as letters_path,
};
use rolltop_wire::live;
use rolltop_wire::opaque::OsRng;
use rolltop_wire::usage::PATH as USAGE;
use rolltop_wire::vault::{MAX_PUSH_BODY, path as vault_path};
use serde::Serialize;
use worker::*;

mod accounts;
mod admin;
mod api;
mod db;
mod letters;
mod mailbox;
mod rate_limit;
pub mod secrets;
mod space;
mod usage;
mod vault;
mod vault_object;

pub use mailbox::Mailbox;
pub use vault_object::Vault;

/// Body of `GET /health`.
#[derive(Debug, PartialEq, Serialize)]
pub struct Health {
    pub status: &'static str,
    pub version: &'static str,
}

pub fn health() -> Health {
    Health {
        status: "ok",
        version: env!("CARGO_PKG_VERSION"),
    }
}

/// From the operating system, or in a Worker from `crypto.getRandomValues`.
fn random_bytes<const N: usize>() -> [u8; N] {
    let mut bytes = [0; N];
    OsRng.fill_bytes(&mut bytes);
    bytes
}

#[event(fetch)]
async fn fetch(req: Request, env: Env, context: Context) -> Result<Response> {
    Router::with_data(context)
        .get("/health", |_, _| Response::from_json(&health()))
        .post_async(path::SIGN_UP_START, |req, ctx| {
            api::public(req, ctx, accounts::sign_up_start)
        })
        .post_async(path::SIGN_UP_FINISH, |req, ctx| {
            api::public(req, ctx, accounts::sign_up_finish)
        })
        .post_async(path::SIGN_IN_START, |req, ctx| {
            api::public(req, ctx, accounts::sign_in_start)
        })
        .post_async(path::SIGN_IN_FINISH, |req, ctx| {
            api::public(req, ctx, accounts::sign_in_finish)
        })
        .post_async(path::RESET_PASSWORD_START, |req, ctx| {
            api::public(req, ctx, accounts::reset_password_start)
        })
        .post_async(path::RESET_PASSWORD_FINISH, |req, ctx| {
            api::public(req, ctx, accounts::reset_password_finish)
        })
        // Every route from here on needs a session.
        .post_async(path::SIGN_OUT, |req, ctx| {
            api::with_session(req, ctx, accounts::sign_out)
        })
        .post_async(path::CHANGE_PASSWORD_START, |req, ctx| {
            api::with_session(req, ctx, accounts::change_password_start)
        })
        .post_async(path::CHANGE_PASSWORD_FINISH, |req, ctx| {
            api::with_session(req, ctx, accounts::change_password_finish)
        })
        .post_async(USAGE, |req, ctx| api::with_session(req, ctx, usage::usage))
        .post_async(vault_path::PULL, |req, ctx| {
            api::with_session(req, ctx, vault::pull)
        })
        .post_async(vault_path::PUSH, |req, ctx| {
            api::with_session_and_limit(req, ctx, MAX_PUSH_BODY, vault::push)
        })
        .post_async(letters_path::REGISTER_DEVICE, |req, ctx| {
            api::with_session(req, ctx, letters::register_device)
        })
        .post_async(letters_path::PUBLISH_DEVICES, |req, ctx| {
            api::with_session_and_limit(req, ctx, MAX_PREKEYS_BODY, letters::publish_devices)
        })
        .post_async(letters_path::UPLOAD_PREKEYS, |req, ctx| {
            api::with_session_and_limit(req, ctx, MAX_PREKEYS_BODY, letters::upload_prekeys)
        })
        .post_async(letters_path::FIND_RECIPIENT, |req, ctx| {
            api::with_session(req, ctx, letters::find_recipient)
        })
        .post_async(letters_path::DEVICES, |req, ctx| {
            api::with_session(req, ctx, letters::devices)
        })
        .post_async(letters_path::BUNDLES, |req, ctx| {
            api::with_session(req, ctx, letters::bundles)
        })
        .post_async(letters_path::SEND, |req, ctx| {
            api::with_session_and_limit(req, ctx, MAX_SEND_BODY, letters::send)
        })
        .post_async(letters_path::RECEIVE, |req, ctx| {
            api::with_session(req, ctx, letters::receive)
        })
        .post_async(letters_path::ACKNOWLEDGE, |req, ctx| {
            api::with_session_and_limit(req, ctx, MAX_ACKNOWLEDGE_BODY, letters::acknowledge)
        })
        .get_async(live::PATH, api::live_connection)
        // Not `get_async`: then the router's answer to a POST would show that there is a page.
        .or_else_any_method_async("/admin", admin::show)
        // Everything that isn't an API route. `/*path` doesn't match `/` itself.
        .or_else_any_method_async("/", static_file)
        .or_else_any_method_async("/*path", static_file)
        .run(req, env)
        .await
}

/// Every hour; see `triggers` in cloudflare.config.ts.
#[event(scheduled)]
async fn scheduled(_: ScheduledEvent, env: Env, _: ScheduleContext) {
    let vaults = async {
        let (db, vaults) = (db::Db::new(&env)?, vault_object::Vaults::new(&env)?);
        vault_object::delete_vaults(&db, &vaults).await
    };
    if let Err(api::Failure::Internal(message)) = vaults.await {
        console_error!("the vaults of deleted accounts: {message}");
    }
    let letters = async { admin::finish_days(&db::Db::new(&env)?).await };
    if let Err(api::Failure::Internal(message)) = letters.await {
        console_error!("counting letters: {message}");
    }
}

/// The download page and its files, or the 404 page.
async fn static_file(req: Request, ctx: RouteContext<Context>) -> Result<Response> {
    ctx.env.assets("ASSETS")?.fetch_request(req).await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn health_is_ok() {
        assert_eq!(health().status, "ok");
        assert_eq!(health().version, env!("CARGO_PKG_VERSION"));
    }
}
