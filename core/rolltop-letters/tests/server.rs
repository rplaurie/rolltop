//! The real client and Worker, with a connection that loses requests and answers.

mod common;

use std::cell::Cell;

use common::{Fault, Mac, Time, syncing};
use rolltop_client::{Client, Error as ClientError, NewPassword, Password, Result};
use rolltop_crypto::AccountMasterKey;
use rolltop_letters::{Letters, Server, To};
use rolltop_sync::SignedInServer;
use rolltop_vault::VaultKey;
use rolltop_vault::mail::Mailbox;
use rolltop_wire::account::Session;
use rolltop_wire::letters::*;
use rolltop_wire::{Address, Identity, Name};

const ADDRESS: &str = "123 Shady Lane";
const PASSWORD: &str = "a test password";

/// Loses one request, or its answer.
struct Flaky<'a> {
    server: SignedInServer<'a>,
    fault: Cell<Option<(u32, Fault)>>,
}

impl Flaky<'_> {
    fn through<T>(&self, request: impl FnOnce(&SignedInServer<'_>) -> Result<T>) -> Result<T> {
        let lost = Err(ClientError::Connection(
            "the test cut the connection".into(),
        ));
        match self.fault.take() {
            Some((0, Fault::Lost)) => lost,
            Some((0, Fault::AnswerLost)) => {
                request(&self.server)?;
                lost
            }
            Some((left, fault)) => {
                self.fault.set(Some((left - 1, fault)));
                request(&self.server)
            }
            None => request(&self.server),
        }
    }
}

impl Server for Flaky<'_> {
    fn register_device(&self, r: &RegisterDeviceRequest) -> Result<RegisterDeviceResponse> {
        self.through(|server| server.register_device(r))
    }
    fn publish_devices(&self, r: &PublishDevicesRequest) -> Result<PublishDevicesResponse> {
        self.through(|server| server.publish_devices(r))
    }
    fn upload_prekeys(&self, r: &UploadPrekeysRequest) -> Result<UploadPrekeysResponse> {
        self.through(|server| server.upload_prekeys(r))
    }
    fn find_recipient(&self, r: &FindRecipientRequest) -> Result<FindRecipientResponse> {
        self.through(|server| server.find_recipient(r))
    }
    fn devices(&self, r: &DevicesRequest) -> Result<DevicesResponse> {
        self.through(|server| server.devices(r))
    }
    fn bundles(&self, r: &BundlesRequest) -> Result<BundlesResponse> {
        self.through(|server| server.bundles(r))
    }
    fn send(&self, r: &SendRequest) -> Result<SendResponse> {
        self.through(|server| server.send(r))
    }
    fn receive(&self, r: &ReceiveRequest) -> Result<ReceiveResponse> {
        self.through(|server| server.receive(r))
    }
    fn acknowledge(&self, r: &AcknowledgeRequest) -> Result<AcknowledgeResponse> {
        self.through(|server| server.acknowledge(r))
    }
}

fn identity(name: &str) -> Identity {
    Identity::of(&Name::new(name).unwrap(), &Address::new(ADDRESS).unwrap())
}

fn sign_up(client: &Client, name: &str) -> (Session, AccountMasterKey) {
    let vault_key = VaultKey::from_bytes(syncing::KEY);
    let password = NewPassword::new(PASSWORD).unwrap();
    let pending = client
        .prepare_sign_up(identity(name), password, &vault_key)
        .unwrap();
    let session = pending.finish(client).unwrap();
    (session, pending.master_key().clone())
}

/// One person's Mac.
struct Desk<'a> {
    mac: Mac,
    letters: Letters,
    server: Flaky<'a>,
    key: &'a AccountMasterKey,
}

impl<'a> Desk<'a> {
    fn new(
        client: &'a Client,
        name: &str,
        session: &'a Session,
        key: &'a AccountMasterKey,
        seed: u64,
    ) -> Self {
        Self {
            mac: Mac::new(&Time::new(), seed),
            letters: Letters::new(session.account_id.clone(), identity(name), name.into()),
            server: Flaky {
                server: SignedInServer { client, session },
                fault: Cell::default(),
            },
            key,
        }
    }

    fn exchange(&self) -> bool {
        let (_, result) = (self.letters).exchange(&self.mac, &self.server, Some(self.key));
        result.is_ok()
    }

    fn titles(&self, mailbox: Mailbox) -> Vec<String> {
        let letters = self.mac.app(|vault| Ok(vault.letters(mailbox)));
        let mut titles: Vec<_> = letters.into_iter().map(|letter| letter.title).collect();
        titles.sort();
        titles
    }
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn letters_arrive_once_over_a_bad_connection() {
    let client = Client::new(&std::env::var("ROLLTOP_TEST_SERVER").unwrap()).unwrap();
    let (ada, ben) = ("Flaky Ada", "Flaky Ben");
    let (ada_session, ada_key) = sign_up(&client, ada);
    let (ben_session, ben_key) = sign_up(&client, ben);
    let second = client.sign_in(&identity(ben), &Password::new(PASSWORD));
    let second = second.unwrap();
    let a = Desk::new(&client, ada, &ada_session, &ada_key, 1);
    let b1 = Desk::new(&client, ben, &ben_session, &ben_key, 2);
    let b2 = Desk::new(&client, ben, &second.session, &second.master_key, 3);

    // Turning on letters is several requests, too.
    for fault in [Fault::Lost, Fault::AnswerLost] {
        for desk in [&a, &b1, &b2] {
            for step in 0.. {
                desk.server.fault.set(Some((step, fault)));
                if desk.exchange() {
                    break;
                }
            }
            desk.server.fault.take();
        }
    }

    let mut expected = Vec::new();
    for fault in [Fault::Lost, Fault::AnswerLost] {
        for step in 0.. {
            let title = format!("{fault:?} {step:02}");
            let to = match a.mac.app(|vault| Ok(vault.contacts())).first() {
                Some(contact) => To::Contact(contact.id),
                None => To::Person {
                    name: ben.into(),
                    address: ADDRESS.into(),
                },
            };
            a.letters.write(&a.mac, &to, &title, "text").unwrap();
            expected.push(title);
            expected.sort();
            let mut is_over = true;
            for desk in [&a, &b1, &b2] {
                desk.server.fault.set(Some((step, fault)));
                is_over &= desk.exchange();
                desk.server.fault.take();
            }
            for desk in [&a, &b1, &b2] {
                assert!(desk.exchange());
            }
            assert_eq!(a.titles(Mailbox::Sent), expected);
            assert_eq!(a.letters.outbox(&a.mac).unwrap(), []);
            for desk in [&b1, &b2] {
                assert_eq!(desk.titles(Mailbox::Inbox), expected);
            }
            if is_over {
                break;
            }
        }
    }
    assert!(expected.len() >= 6, "{expected:?}");
}
