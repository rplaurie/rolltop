//! The page at `/admin`: how many people use Rolltop, how much they store, and how many
//! letters they send. It only shows, and changes nothing.
//!
//! An admin must not learn what one user does. So nothing but totals and [`groups`]
//! leaves this module: no list of users, and no id, name, lookup id or hash, also not in the
//! log. Today's letters aren't shown before the day is over. Otherwise somebody could reload
//! the page to see when letters are sent.
//!
//! [`access`] decides who is an admin. Everybody else gets what an unknown path gets.

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use worker::{Context, Method, Request, Response, RouteContext, console_error};

use crate::api::{ApiResult, Failure};
use crate::db::{Db, Sizes, row, rows, size_after};
use crate::space::Limits;
use counting::Day;
use groups::PerUser;

mod access;
mod counting;
mod groups;
mod page;

pub use counting::finish_days;

/// Where the ranges of storage begin, in bytes.
const STORAGE_RANGES: &[u64] = &[0, 100_000, 1_000_000, 10_000_000, 50_000_000];

/// Everything the page shows. What is `None` couldn't be read.
struct Numbers {
    /// In Unix seconds.
    now: u64,
    totals: Option<Totals>,
    /// The finished days that were counted, the oldest first.
    days: Option<Vec<Day>>,
}

struct Totals {
    users: u64,
    sizes: Sizes,
    limits: Limits,
    /// `None` if there are too few users.
    storage: Option<PerUser>,
}

/// `GET /admin`. For every other method, and for everybody but an admin, there is no such page.
pub async fn show(request: Request, route: RouteContext<Context>) -> worker::Result<Response> {
    if request.method() != Method::Get || !access::is_admin(&request, &route.env).await {
        return crate::static_file(request, route).await;
    }
    let numbers = Numbers {
        now: worker::Date::now().as_millis() / 1000,
        totals: or_log(totals(&route).await),
        days: or_log(days(&route).await),
    };
    let response = Response::from_html(page::html(&numbers))?;
    let headers = response.headers();
    for (name, value) in [
        ("Content-Security-Policy", &*content_security_policy()),
        // The first is for browsers, the second for Cloudflare.
        ("Cache-Control", "private, no-store"),
        ("CDN-Cache-Control", "no-store"),
        ("X-Robots-Tag", "noindex, nofollow"),
        ("X-Content-Type-Options", "nosniff"),
        ("Referrer-Policy", "no-referrer"),
        ("Cross-Origin-Opener-Policy", "same-origin"),
        ("Cross-Origin-Resource-Policy", "same-origin"),
    ] {
        headers.set(name, value)?;
    }
    Ok(response)
}

/// As for the download page, in `public/_headers`, but also with the page's own style sheet.
fn content_security_policy() -> String {
    let style = STANDARD.encode(Sha256::digest(page::STYLE));
    format!(
        "default-src 'none'; style-src 'self' 'sha256-{style}'; font-src 'self'; img-src 'self'; \
         base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
    )
}

fn or_log<T>(result: ApiResult<T>) -> Option<T> {
    match result {
        Ok(value) => Some(value),
        Err(failure) => {
            // Names tables, but never what is in them.
            if let Failure::Internal(message) = failure {
                console_error!("/admin: {message}");
            }
            None
        }
    }
}

async fn days(route: &RouteContext<Context>) -> ApiResult<Vec<Day>> {
    Db::new(&route.env)?.letter_days(counting::today()).await
}

async fn totals(route: &RouteContext<Context>) -> ApiResult<Totals> {
    #[derive(Deserialize)]
    struct All {
        users: u64,
        vaults: u64,
    }
    #[derive(Deserialize)]
    struct Same {
        bytes: u64,
        users: u64,
    }
    let db = Db::new(&route.env)?;
    let results = db
        .batch(vec![
            db.statement(
                "SELECT (SELECT count(*) FROM accounts) AS users,
                   (SELECT bytes FROM vaults_total) AS vaults",
                &[],
            )?,
            // In steps of 1 KB. Who hasn't stored anything has no size.
            db.statement(
                "SELECT coalesce(bytes, 0) / 1000 * 1000 AS bytes, count(*) AS users
                 FROM accounts LEFT JOIN vault_sizes ON account_id = id GROUP BY 1",
                &[],
            )?,
        ])
        .await?;
    let all: All = row(&results, 0)?.ok_or_else(|| Failure::Internal("no totals".into()))?;
    let sizes: Vec<Same> = rows(&results, 1)?;
    let sizes = sizes.iter().map(|same| (same.bytes, same.users)).collect();
    Ok(Totals {
        users: all.users,
        sizes: Sizes {
            database: size_after(&results)?,
            vaults: all.vaults,
        },
        limits: Limits::of(&route.env),
        storage: PerUser::of(sizes, STORAGE_RANGES),
    })
}
