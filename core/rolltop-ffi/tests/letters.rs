//! Letters as Swift uses them, against the Worker in `cf dev`: two accounts, one of them on
//! two Macs. Run it with `scripts/test-server.sh`. `rolltop-letters/tests/` has the rest.

use std::collections::HashSet;
use std::sync::{Arc, Mutex};

use futures_executor::block_on;
use rolltop_ffi::*;
use rolltop_vault::uuid::Uuid;
use tempfile::TempDir;

const ADDRESS: &str = "12 St James's Square, London";
const PASSWORD: &str = "correct horse battery staple";

#[derive(Default)]
struct Observer {
    changes: Mutex<Vec<VaultChanges>>,
}

impl SyncObserver for Observer {
    fn vault_changed(&self, changes: VaultChanges) {
        self.changes.lock().unwrap().push(changes);
    }

    fn should_stop(&self) -> bool {
        false
    }
}

/// The app on one Mac.
struct Mac {
    client: Arc<AccountClient>,
    session: AccountSession,
    vault: Arc<Vault>,
    letters: Arc<Letters>,
    dir: TempDir,
}

fn client() -> Arc<AccountClient> {
    let server = std::env::var("ROLLTOP_TEST_SERVER").expect("run scripts/test-server.sh");
    AccountClient::with_server(server).unwrap()
}

fn sign_in(client: &AccountClient, name: &str) -> SignedIn {
    block_on(client.sign_in(name.into(), ADDRESS.into(), PASSWORD.into())).unwrap()
}

impl Mac {
    fn new(client: Arc<AccountClient>, session: AccountSession, key: Vec<u8>) -> Self {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("vault").to_string_lossy().into_owned();
        let vault = Vault::open(path, key, None).unwrap();
        let letters = Letters::new(client.clone(), vault.clone(), session.clone()).unwrap();
        Self {
            client,
            session,
            vault,
            letters,
            dir,
        }
    }

    fn signed_up(name: &str, key: u8) -> Self {
        Self::signed_up_with(client(), name, key)
    }

    fn signed_up_with(client: Arc<AccountClient>, name: &str, key: u8) -> Self {
        let key = vec![key; 32];
        let pending =
            client.prepare_sign_up(name.into(), ADDRESS.into(), PASSWORD.into(), key.clone());
        let session = block_on(block_on(pending).unwrap().finish()).unwrap();
        Self::new(client, session, key)
    }

    fn signed_in(name: &str) -> Self {
        let client = client();
        let signed_in = sign_in(&client, name);
        Self::new(client, signed_in.session, signed_in.vault_key)
    }

    /// The ids of all letters in the Inbox and in Sent.
    fn ids(&self) -> [HashSet<Uuid>; 2] {
        [LetterMailbox::Inbox, LetterMailbox::Sent].map(|mailbox| {
            let letters = self.vault.letters(mailbox).unwrap().into_iter();
            letters.map(|letter| letter.id).collect()
        })
    }

    fn try_exchange(&self) -> LettersReport {
        let before = self.ids();
        let observer = Arc::new(Observer::default());
        let report = block_on(self.letters.clone().exchange(observer.clone()));
        // Once, and a contact comes only with a letter.
        let changes = observer.changes.lock().unwrap();
        assert_eq!(changes.len(), usize::from(self.ids() != before));
        assert!(
            (changes.iter()).all(|changes| changes.letters && !changes.notes && !changes.drafts)
        );
        report
    }

    /// Returns how many letters are new in the Inbox and in Sent.
    #[track_caller]
    fn exchange(&self) -> [usize; 2] {
        let [inbox, sent] = self.ids();
        let report = self.try_exchange();
        assert_eq!(report.error, None);
        let left = report.unverified + report.unreadable + report.too_new + report.too_old;
        assert_eq!(left, 0);
        assert!(self.letters.key_changes().unwrap().is_empty());
        let [new_inbox, new_sent] = self.ids();
        [
            new_inbox.difference(&inbox).count(),
            new_sent.difference(&sent).count(),
        ]
    }

    /// Returns how often it said that contacts have changed.
    fn check_addresses(&self) -> usize {
        let observer = Arc::new(Observer::default());
        let check = self.letters.clone().check_addresses(observer.clone());
        assert_eq!(block_on(check), None);
        let changes = observer.changes.lock().unwrap();
        assert!(changes.iter().all(|c| c.contacts && !c.letters));
        changes.len()
    }

    /// Returns which parts of the vault that changed.
    fn sync(&self) -> VaultChanges {
        let observer = Arc::new(Observer::default());
        let sync = (self.client).sync(self.vault.clone(), self.session.clone(), observer.clone());
        let report = block_on(sync).unwrap();
        assert_eq!((report.status.waiting, report.status.unreadable), (0, 0));
        let mut all = VaultChanges::default();
        for changes in observer.changes.lock().unwrap().iter() {
            all.notes |= changes.notes;
            all.drafts |= changes.drafts;
            all.letters |= changes.letters;
            all.contacts |= changes.contacts;
        }
        all
    }

    fn write(&self, to: LetterRecipient, title: &str) {
        self.letters
            .write(to, title.into(), format!("# {title}\n\ntext"))
            .unwrap();
    }

    /// Titles, newest first, with whether each is read.
    fn list(&self, mailbox: LetterMailbox) -> Vec<(String, bool)> {
        let letters = self.vault.letters(mailbox).unwrap().into_iter();
        letters
            .map(|letter| (letter.title, letter.is_read))
            .collect()
    }

    fn inbox(&self) -> Vec<(String, bool)> {
        self.list(LetterMailbox::Inbox)
    }
}

fn person(name: &str) -> LetterRecipient {
    LetterRecipient::Person {
        name: name.into(),
        address: ADDRESS.into(),
    }
}

fn read(title: &str) -> (String, bool) {
    (title.into(), true)
}

fn unread(title: &str) -> (String, bool) {
    (title.into(), false)
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn two_people_write_to_each_other() {
    let ada = Mac::signed_up("Letters Ada", 1);
    let ben = Mac::signed_up("Letters Ben", 2);
    let ben2 = Mac::signed_in("Letters Ben");

    // Ben hasn't turned on letters yet, and nobody can tell.
    ada.write(person("letters  BEN"), "Hello");
    ada.exchange();
    let waiting = &ada.letters.outbox().unwrap().letters[0];
    assert_eq!(waiting.status, LetterStatus::NoSuchPerson);
    for mac in [&ben, &ben2] {
        mac.exchange();
    }
    assert_eq!(ben2.letters.macs().unwrap().len(), 2);
    ada.letters.retry(waiting.id).unwrap();
    assert_eq!(ada.exchange(), [0, 1]);
    assert_eq!(ada.letters.outbox().unwrap().letters, []);
    assert_eq!(ada.list(LetterMailbox::Sent), [read("Hello")]);

    // Each of Ben's Macs gets a copy, and they become one letter.
    for mac in [&ben, &ben2] {
        assert_eq!(mac.exchange(), [1, 0]);
        assert_eq!(mac.exchange(), [0, 0]);
    }
    for mac in [&ben, &ben2, &ben] {
        mac.sync();
        assert_eq!(mac.inbox(), [unread("Hello")]);
        assert_eq!(mac.vault.contacts().unwrap().len(), 1);
    }
    let entry = ben.vault.letters(LetterMailbox::Inbox).unwrap().remove(0);
    assert_eq!(
        (&*entry.name, entry.is_first_from_sender),
        ("Letters Ada", true)
    );

    // Her letter says her address. Ben's app believes it once the server has found her there.
    let contact = |mac: &Mac| {
        let contact = mac.vault.contacts().unwrap().remove(0);
        (contact.address, contact.is_name_confirmed)
    };
    assert_eq!(contact(&ben), (None, false));
    assert_eq!(ben.check_addresses(), 1);
    assert_eq!(contact(&ben), (Some(ADDRESS.into()), true));
    let shown = ben.vault.writer_address(entry.id).unwrap();
    assert_eq!(shown.as_deref(), Some(ADDRESS));
    assert_eq!(ben.check_addresses(), 0);
    ben.sync();
    ben2.sync();
    assert_eq!(contact(&ben2), (Some(ADDRESS.into()), true));
    assert_eq!(ben2.check_addresses(), 0);
    let age = entry.date.elapsed().unwrap_or_default();
    assert!(age.as_secs() < 600, "the server's time, not {age:?} ago");

    // Reading and answering on one Mac shows on the other.
    let letter = ben.vault.letter(entry.id).unwrap();
    assert_eq!(letter.body, "# Hello\n\ntext");
    assert_eq!(ben.vault.unread_letters().unwrap(), 1);
    ben.vault.mark_letter_read(entry.id).unwrap();
    ben.write(LetterRecipient::Reply { letter: entry.id }, "Re: Hello");
    ben.exchange();
    ben.sync();
    ben2.exchange();
    ben2.sync();
    assert_eq!(ben2.inbox(), [read("Hello")]);
    assert_eq!(ben2.list(LetterMailbox::Sent), [read("Re: Hello")]);
    ada.exchange();
    assert_eq!(ada.inbox(), [unread("Re: Hello")]);
    // Ada wrote first.
    let answer = ada.vault.letters(LetterMailbox::Inbox).unwrap().remove(0);
    assert!(!answer.is_first_from_sender);
    let contact = &ada.vault.contacts().unwrap()[0];
    assert_eq!(
        (&*contact.name, contact.is_name_confirmed),
        ("Letters Ben", true),
        "as Ben spells it"
    );

    // The other Mac writes, too, and Ada answers both.
    let id = ben2.vault.contacts().unwrap()[0].id;
    ben2.write(LetterRecipient::Contact { id }, "Second Mac");
    ben2.exchange();
    ada.exchange();
    assert_eq!(ada.inbox().len(), 2);
    ada.write(LetterRecipient::Contact { id: contact.id }, "To both");
    ada.exchange();
    for mac in [&ben, &ben2] {
        mac.exchange();
        assert!(mac.inbox().contains(&unread("To both")));
    }

    // Deleting is for one's own Macs only.
    ben.vault.delete_letter(entry.id).unwrap();
    ben.sync();
    let changes = ben2.sync();
    assert!(changes.letters && !changes.notes && !changes.drafts);
    assert_eq!(ben2.inbox(), [unread("To both")]);
    assert_eq!(ada.list(LetterMailbox::Sent).len(), 2);

    // Ada writes to herself in vain, and to nobody.
    let error = ada
        .letters
        .write(person("Letters Ada"), "".into(), "".into());
    assert_eq!(error, Err(LettersError::ToYourself));
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn sessions_and_macs_come_and_go() {
    let cleo = Mac::signed_up("Letters Cleo", 1);
    let dora = Mac::signed_up("Letters Dora", 2);
    let dora2 = Mac::signed_in("Letters Dora");
    for mac in [&cleo, &dora, &dora2] {
        mac.exchange();
    }

    // Letters wait while Dora is signed out. The same Mac goes on without the password.
    block_on(dora2.client.sign_out(dora2.session.clone())).unwrap();
    let error = dora2.try_exchange().error;
    assert_eq!(error, Some(LettersError::SignedOut));
    cleo.write(person("Letters Dora"), "While you were out");
    cleo.exchange();
    let new = sign_in(&client(), "Letters Dora");
    // This client hasn't seen the password.
    let letters = Letters::new(client(), dora2.vault.clone(), new.session.clone()).unwrap();
    let dora2 = Mac {
        client: client(),
        session: new.session,
        letters,
        ..dora2
    };
    assert_eq!(dora2.exchange(), [1, 0]);
    assert_eq!(dora2.letters.macs().unwrap().len(), 2);

    // Another client on a new Mac has to ask for the password.
    let new = sign_in(&client(), "Letters Dora");
    let dora3 = Mac::new(client(), new.session, new.vault_key);
    let error = dora3.try_exchange().error;
    assert_eq!(error, Some(LettersError::NeedsPassword));
    let turn_on = |password: &str| block_on(dora3.letters.clone().turn_on(password.into()));
    assert_eq!(turn_on("wrong password"), Err(LettersError::WrongPassword));
    turn_on(PASSWORD).unwrap();
    dora3.exchange();
    let macs = dora3.letters.macs().unwrap();
    assert_eq!(macs.len(), 3);
    let this = macs.iter().find(|mac| mac.is_this_mac).unwrap().number;

    // Cleo's app notices the new Mac by itself.
    let contact = cleo.vault.contacts().unwrap()[0].id;
    cleo.write(LetterRecipient::Contact { id: contact }, "To three");
    cleo.exchange();
    for mac in [&dora, &dora2, &dora3] {
        mac.exchange();
        assert!(mac.inbox().contains(&unread("To three")));
    }

    // Another Mac takes it off the list. That signs it out.
    let remove = |password: &str| {
        let observer = Arc::new(Observer::default());
        block_on((dora.letters.clone()).remove_mac(this, password.into(), observer))
    };
    assert_eq!(remove("wrong password"), Err(LettersError::WrongPassword));
    remove(PASSWORD).unwrap();
    assert_eq!(dora.letters.macs().unwrap().len(), 2);
    let error = dora3.try_exchange().error;
    assert_eq!(error, Some(LettersError::SignedOut));
    cleo.write(LetterRecipient::Contact { id: contact }, "To two");
    cleo.exchange();
    dora2.exchange();
    assert_eq!(dora2.inbox().len(), 3);

    // Before signing out for good, a Mac takes itself off. It is still signed in then.
    let this = dora2.letters.macs().unwrap();
    let this = this.iter().find(|mac| mac.is_this_mac).unwrap().number;
    let observer = Arc::new(Observer::default());
    let removed = (dora2.letters.clone()).remove_mac(this, PASSWORD.into(), observer);
    block_on(removed).unwrap();
    assert_eq!(
        dora2.try_exchange().error,
        Some(LettersError::NeedsPassword)
    );
    dora2.sync();
    block_on(dora2.client.sign_out(dora2.session.clone())).unwrap();
    drop(dora3.dir);
}

/// The app has one client. An exchange can still be running after its user has signed out and
/// somebody else has signed in, who then mustn't have to type the password again.
#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_late_exchange_keeps_the_key_of_the_next_account() {
    let eve = Mac::signed_up("Letters Eve", 1);
    eve.exchange();
    let finn = Mac::signed_up_with(eve.client.clone(), "Letters Finn", 2);
    eve.exchange();
    finn.exchange();
    assert_eq!(finn.letters.macs().unwrap().len(), 1);

    // The same if Eve's Mac was being taken off the list.
    let gina = Mac::signed_up_with(eve.client.clone(), "Letters Gina", 3);
    let this = eve.letters.macs().unwrap()[0].number;
    let observer = Arc::new(Observer::default());
    block_on((eve.letters.clone()).remove_mac(this, PASSWORD.into(), observer)).unwrap();
    gina.exchange();
    assert_eq!(gina.letters.macs().unwrap().len(), 1);

    // Here and not in a test of its own, because the server limits how many sign up.
    nobody_gets_the_address_of_someone_else(gina, &eve, &finn);
}

/// A letter can say any name and address. The liar's app says those of the victim.
fn nobody_gets_the_address_of_someone_else(mut liar: Mac, victim: &Mac, reader: &Mac) {
    let session = AccountSession {
        account_id: liar.session.account_id.clone(),
        token: liar.session.token.clone(),
        ..victim.session.clone()
    };
    liar.letters = Letters::new(liar.client.clone(), liar.vault.clone(), session).unwrap();
    liar.write(person(&reader.session.name), "It is me");
    liar.exchange();
    assert_eq!(reader.exchange(), [1, 0]);
    let contact = || {
        let contact = reader.vault.contacts().unwrap().remove(0);
        (contact.name, contact.address, contact.is_name_confirmed)
    };
    let unknown = (victim.session.name.clone(), None, false);
    assert_eq!(contact(), unknown);
    assert_eq!(reader.check_addresses(), 0);
    assert_eq!(contact(), unknown);
}
