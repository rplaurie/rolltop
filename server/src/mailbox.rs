//! One `Mailbox` Durable Object per account: pending envelopes, live sockets and
//! the unread count for the dock badge. Stub for now.

use worker::*;

#[durable_object]
pub struct Mailbox {
    #[allow(dead_code)]
    state: State,
    #[allow(dead_code)]
    env: Env,
}

impl DurableObject for Mailbox {
    fn new(state: State, env: Env) -> Self {
        Self { state, env }
    }

    async fn fetch(&self, _req: Request) -> Result<Response> {
        Response::error("Not implemented", 501)
    }
}
