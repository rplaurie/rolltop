//! The live connection as Swift uses it, against the Worker in `cf dev`. Run it with
//! `scripts/test-server.sh`. `rolltop-sync/tests/live.rs` has the rest.

use futures_executor::block_on;
use rolltop_ffi::{AccountClient, LiveConnection, LiveUpdate};

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn updates_until_the_session_ends() {
    let server = std::env::var("ROLLTOP_TEST_SERVER").expect("run scripts/test-server.sh");
    let client = AccountClient::with_server(server).unwrap();
    let (name, address) = ("Live Connection", "12 St James's Square, London");
    let password = "correct horse battery staple";
    let pending =
        block_on(client.prepare_sign_up(name.into(), address.into(), password.into(), vec![7; 32]));
    let first = block_on(pending.unwrap().finish()).unwrap();
    let second = block_on(client.sign_in(name.into(), address.into(), password.into()));
    let second = second.unwrap().session;

    let macs = [&first, &second]
        .map(|session| LiveConnection::new(client.clone(), session.clone()).unwrap());
    let everywhere = LiveUpdate::LookForNews {
        records: true,
        letters: true,
    };
    for mac in &macs {
        assert_eq!(block_on(mac.next()), Some(everywhere));
        mac.check_now();
    }
    // The first Mac closes its connection before it changes the password. The second
    // hears that it is signed out.
    macs[0].close();
    assert_eq!(block_on(macs[0].next()), None);
    block_on(client.change_password(first, password.into(), "a new password".into())).unwrap();
    assert_eq!(block_on(macs[1].next()), Some(LiveUpdate::SignedOut));
    assert_eq!(block_on(macs[1].next()), None);
}
