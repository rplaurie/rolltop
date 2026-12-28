//! Rolltop backend. Stores only ciphertext.

use serde::Serialize;
use worker::*;

mod mailbox;

pub use mailbox::Mailbox;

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

#[event(fetch)]
async fn fetch(req: Request, env: Env, _ctx: Context) -> Result<Response> {
    Router::new()
        .get("/health", |_, _| Response::from_json(&health()))
        .run(req, env)
        .await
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
