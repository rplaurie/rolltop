//! The page at `/admin`, and counting letters. This is part of `letters.rs`, because the
//! tests have to send some.
//!
//! They use the small server, which has the settings for the page. The other one doesn't have
//! them.

use std::time::SystemTime;

use super::*;

fn seconds() -> u64 {
    let now = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH);
    now.unwrap().as_secs()
}

fn team() -> String {
    variable("ROLLTOP_TEST_ACCESS_TEAM")
}

fn header() -> Value {
    json!({ "alg": "RS256", "kid": "current", "typ": "JWT" })
}

/// Those of a real token, with made-up values.
fn claims() -> Value {
    json!({
        "aud": ["page"], "email": "admin@example.com", "exp": seconds() + 60,
        "iat": seconds(), "nbf": seconds(), "iss": team(), "type": "app",
        "identity_nonce": "x", "sub": "00000000-0000-0000-0000-000000000000", "country": "CH",
    })
}

fn with(mut value: Value, name: &str, new: Value) -> Value {
    value[name] = new;
    value
}

fn sign(header: Value, claims: Value, key: &str) -> String {
    let body = json!({ "header": header, "claims": claims, "key": key });
    let answer = send("POST", &(team() + "/sign"), None, &body.to_string());
    assert_eq!(answer.status, 200);
    answer.body
}

struct Page {
    status: u16,
    headers: ureq::http::HeaderMap,
    body: String,
}

/// Asks this thread's server, with these headers.
fn request(method: &str, path: &str, headers: &[(&str, &str)]) -> Page {
    let agent: ureq::Agent = ureq::Agent::config_builder()
        .http_status_as_error(false)
        .build()
        .into();
    let mut request = ureq::http::Request::builder()
        .method(method)
        .uri(server() + path);
    for (name, value) in headers {
        request = request.header(*name, *value);
    }
    let mut response = agent.run(request.body(()).unwrap()).unwrap();
    Page {
        status: response.status().as_u16(),
        headers: response.headers().clone(),
        body: response.body_mut().read_to_string().unwrap(),
    }
}

fn page_with(token: &str) -> Page {
    request("GET", "/admin", &[("Cf-Access-Jwt-Assertion", token)])
}

fn page() -> String {
    let page = page_with(&sign(header(), claims(), "current"));
    assert_eq!(page.status, 200);
    page.body
}

/// Checks that `/admin` answers a request like any path that doesn't exist, and returns the
/// answer.
///
/// Both get the same file, with a `cf-cache-status` that says only how long it took to read:
/// HIT up to 100 ms, and MISS for longer. On a busy Mac the two can differ by chance, whatever
/// the path is. So both must have that header, and the same one in one of a few tries, which
/// wouldn't happen if it depended on the path. Everything else must be the same in every try.
fn same_as_unknown(method: &str, headers: &[(&str, &str)], what: &str) -> Page {
    for _ in 0..20 {
        let [mut admin, mut unknown] =
            ["/admin", "/no-such-page"].map(|path| request(method, path, headers));
        let [admin_cache, unknown_cache] =
            [&mut admin, &mut unknown].map(|page| page.headers.remove("cf-cache-status"));
        assert_eq!(admin.status, unknown.status, "{what}");
        assert_eq!(admin.body, unknown.body, "{what}");
        assert_eq!(admin.headers, unknown.headers, "{what}");
        assert_eq!(admin_cache.is_some(), unknown_cache.is_some(), "{what}");
        if admin_cache == unknown_cache {
            return admin;
        }
    }
    panic!("{what}: cf-cache-status is never the same");
}

fn assert_unknown(headers: &[(&str, &str)], what: &str) {
    assert_eq!(same_as_unknown("GET", headers, what).status, 404, "{what}");
}

fn assert_refused(token: &str, what: &str) {
    assert_unknown(&[("Cf-Access-Jwt-Assertion", token)], what);
}

fn number(query: &str) -> u64 {
    sql(query)[0][0].as_u64().unwrap()
}

fn counters() -> Vec<u64> {
    let counters = sql("SELECT letters FROM letter_counters ORDER BY letters");
    (counters.iter())
        .map(|row| row[0].as_u64().unwrap())
        .collect()
}

fn wait_for_counters(expected: &[u64]) {
    wait_until("the letters are counted", || counters() == expected);
}

/// Makes today yesterday, for all that has been counted.
fn end_day() {
    // Upwards, so that no day is there twice in between.
    sql("UPDATE letter_counters SET day = day - 1");
    sql("UPDATE letters_by_day SET day = -day");
    sql("UPDATE letters_by_day SET day = -day - 1");
}

/// Accounts that do nothing but be there. A real sign-up takes long.
fn add_accounts(count: u32) {
    sql(&format!(
        "WITH RECURSIVE n (i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < {count})
         INSERT INTO accounts (id, lookup_id, registration, amk_wrapped_by_password,
           amk_wrapped_by_recovery_key, wrapped_vault_key, recovery_verifier)
         SELECT randomblob(16), randomblob(32), x'00', x'00', x'00', x'00', x'00' FROM n"
    ));
}

// ---- Tests ----

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn only_a_valid_token_opens_the_page() {
    let _server = SmallServer::take();
    for key in ["current", "previous"] {
        let token = sign(with(header(), "kid", json!(key)), claims(), key);
        assert_eq!(page_with(&token).status, 200, "{key}");
    }

    let sign_claims = |claims| sign(header(), claims, "current");
    let good = sign_claims(claims());
    let (signed, signature) = good.rsplit_once('.').unwrap();
    let other = sign_claims(with(claims(), "email", json!("other@example.com")));
    let other_signed = other.rsplit_once('.').unwrap().0;
    let none = sign(with(header(), "alg", json!("none")), claims(), "current");
    let none_signed = none.rsplit_once('.').unwrap().0;
    for (what, token) in [
        ("another key", sign(header(), claims(), "stranger")),
        (
            "an unknown key",
            sign(
                with(header(), "kid", json!("stranger")),
                claims(),
                "stranger",
            ),
        ),
        (
            "the wrong one of two keys",
            sign(header(), claims(), "previous"),
        ),
        (
            "another application",
            sign_claims(with(claims(), "aud", json!(["other"]))),
        ),
        (
            "another team",
            sign_claims(with(
                claims(),
                "iss",
                json!("https://other.cloudflareaccess.com"),
            )),
        ),
        (
            "an old token",
            sign_claims(with(claims(), "exp", json!(seconds() - 1))),
        ),
        (
            "a token for later",
            sign_claims(with(claims(), "nbf", json!(seconds() + 60))),
        ),
        ("no algorithm", none.clone()),
        ("no algorithm and no signature", format!("{none_signed}.")),
        (
            "a symmetric algorithm",
            sign(with(header(), "alg", json!("HS256")), claims(), "current"),
        ),
        ("no signature", format!("{signed}.")),
        (
            "another token's signature",
            format!("{other_signed}.{signature}"),
        ),
        ("nonsense", "nonsense".into()),
        ("nothing", String::new()),
    ] {
        assert_refused(&token, what);
    }

    // What Access also sends, or what somebody could try instead.
    for (name, value) in [
        ("Cf-Access-Authenticated-User-Email", "admin@example.com"),
        ("Cookie", &*format!("CF_Authorization={good}")),
        ("Authorization", &*format!("Bearer {good}")),
    ] {
        assert_unknown(&[(name, value)], name);
    }
    assert_unknown(&[], "no headers");

    let token = [("Cf-Access-Jwt-Assertion", &*good)];
    for path in ["/admin/", "/admin/x", "/admin.html", "/Admin"] {
        assert_ne!(request("GET", path, &token).status, 200, "{path}");
    }
    // Other ways to write the path don't lead around the check.
    for path in ["//admin", "/%61dmin", "/x/../admin", "/admin?x", "/./admin"] {
        assert_eq!(request("GET", path, &[]).status, 404, "{path}");
    }
    // It only shows, and the answers to other methods don't give it away.
    for method in ["HEAD", "POST", "PUT", "DELETE", "OPTIONS"] {
        assert_ne!(same_as_unknown(method, &token, method).status, 200);
    }
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn without_settings_there_is_no_page() {
    // This server doesn't know the team.
    let token = sign(header(), claims(), "current");
    assert_refused(&token, "not set up");
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn the_page_is_private() {
    let _server = SmallServer::take();
    let page = page_with(&sign(header(), claims(), "current"));
    let header = |name: &str| page.headers[name].to_str().unwrap();
    assert_eq!(header("cache-control"), "private, no-store");
    assert_eq!(header("cdn-cache-control"), "no-store");
    assert_eq!(header("x-robots-tag"), "noindex, nofollow");
    assert_eq!(header("content-type"), "text/html; charset=utf-8");
    let policy = header("content-security-policy");
    assert!(policy.starts_with("default-src 'none'; style-src 'self' 'sha256-"));
    assert!(!policy.contains("unsafe") && !policy.contains("script"));
    // Only its own files, and nothing that runs.
    let body = &page.body;
    assert!(
        !body.contains("<script") && !body.contains("http"),
        "{body}"
    );
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_letter_counts_once() {
    let _server = SmallServer::take();
    let (ada, mut ben) = (writer(), writer());
    // For two Macs.
    ben.add_mac(&keys(0));
    let letter = letter_to(&ben);
    assert_eq!(letter.keys.len(), 2);
    for _ in 0..3 {
        assert_eq!(ada.mac.send(&letter), Ok(SendResponse::Accepted));
    }
    wait_for_counters(&[1]);
    let wrong_list = SendRequest {
        list_version: 1,
        ..letter_to(&ben)
    };
    let refused = ada.mac.send(&wrong_list);
    assert!(matches!(refused, Ok(SendResponse::DevicesChanged { .. })));
    ada.mac.send(&letter_to(&ben)).unwrap();
    ben.mac.send(&letter_to(&ada)).unwrap();
    wait_for_counters(&[1, 2]);
    // Reading and acknowledging add nothing.
    let ids: Vec<_> = ben.mac.receive().iter().map(|letter| letter.id).collect();
    ben.mac.acknowledge(&ids);
    assert_eq!(counters(), [1, 2]);

    // The account's id isn't there.
    let id = hex(ada.id().as_bytes());
    let text = "SELECT count(*) FROM letter_counters WHERE instr(hex(key),";
    assert_eq!(number(&format!("{text} '{id}') > 0")), 0);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn a_finished_day_becomes_anonymous() {
    let _server = SmallServer::take();
    let (ada, ben) = (writer(), writer());
    run_hourly_job();
    assert_eq!(
        sql("SELECT letters, per_user, is_partial FROM letters_by_day"),
        [[Value::Null, Value::Null, json!(1)]]
    );
    for _ in 0..2 {
        ada.mac.send(&letter_to(&ben)).unwrap();
    }
    ben.mac.send(&letter_to(&ada)).unwrap();
    wait_for_counters(&[1, 2]);
    // Nothing happens to them during the day, and the page doesn't show them.
    run_hourly_job();
    assert_eq!(counters(), [1, 2]);
    assert!(page().contains("There are no numbers yet"));

    // Two users: only a total.
    end_day();
    run_hourly_job();
    assert_eq!(counters(), [0; 0]);
    let finished = "SELECT letters, per_user, is_partial FROM letters_by_day
                    WHERE letters IS NOT NULL ORDER BY day DESC";
    assert_eq!(sql(finished), [[json!(3), Value::Null, json!(1)]]);
    let few = page();
    assert!(few.contains("<dt>Users</dt><dd>2</dd>"));
    assert!(few.contains("<dd>3*</dd>") && few.contains("only totals"));
    assert!(!few.contains("median is") && !few.contains(" users</td>"));

    // The next day was counted from its beginning, and there are 12 users.
    add_accounts(10);
    ada.mac.send(&letter_to(&ben)).unwrap();
    wait_for_counters(&[1]);
    end_day();
    run_hourly_job();
    let day = &sql(finished)[0];
    assert_eq!((&day[0], &day[2]), (&json!(1), &json!(0)));
    let per_user: Value = serde_json::from_str(day[1].as_str().unwrap()).unwrap();
    // One of them wrote, and the numbers don't show that it was only one.
    let one_group = json!([{ "from": 0, "below": null, "users": 12 }]);
    assert_eq!(per_user["ranges"], one_group);
    assert!(page().contains("no groups to show"));

    // A day on which nobody writes is a day with 0 letters. Running it again, or a letter
    // that was counted late, changes nothing else.
    end_day();
    run_hourly_job();
    run_hourly_job();
    assert_eq!(sql(finished)[0][0], 0);
    sql("INSERT INTO letter_counters SELECT max(day) - 1, randomblob(32), 2 FROM letters_by_day");
    let before = sql(finished)[0][1].clone();
    run_hourly_job();
    assert_eq!(sql(finished)[0][..2], [json!(2), before]);
    assert_eq!(counters(), [0; 0]);

    // After 30 days it is forgotten.
    sql("UPDATE letters_by_day SET day = day - 31");
    run_hourly_job();
    assert_eq!(number("SELECT count(*) FROM letters_by_day"), 1);
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn the_page_shows_groups_and_nobody() {
    let _server = SmallServer::take();
    let (ada, ben) = (writer(), writer());
    add_accounts(28);
    sql("INSERT INTO vault_sizes SELECT id, 3000000 FROM accounts ORDER BY id LIMIT 8");
    // Everybody but 12 has written: 11 users one letter, 6 seven, and one 100.
    let today = seconds() / 86_400;
    let add = |letters: u32, senders: u32| {
        sql(&format!(
            "WITH RECURSIVE n (i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < {senders})
             INSERT INTO letter_counters SELECT {today}, randomblob(32), {letters} FROM n"
        ));
    };
    add(1, 11);
    add(7, 6);
    add(100, 1);
    sql(&format!(
        "INSERT INTO letters_by_day (day, is_partial) VALUES ({today}, 0)"
    ));
    end_day();
    run_hourly_job();

    let html = page();
    for text in [
        "<dt>Users</dt><dd>30</dd>",
        "<dd>153</dd>",
        "5.1 on average. The median is 1.",
        "None</th>",
        "12 users",
        "1 letter</th>",
        "11 users",
        // The one with 100 is in a group with the others.
        "2 or more</th>",
        "7 users",
        "Less than 100 KB</th>",
        "22 users",
        "8 users",
    ] {
        assert!(html.contains(text), "{text}\n{html}");
    }
    assert!(!html.contains("100 letters") && !html.contains("25 or more"));

    // Nothing in the page is, or contains, anything that the database knows a user by.
    let known = "SELECT hex(id) FROM accounts UNION ALL SELECT hex(lookup_id) FROM accounts
                 UNION ALL SELECT hex(token_hash) FROM sessions
                 UNION ALL SELECT hex(key) FROM rate_limits";
    let upper = html.to_uppercase();
    for row in sql(known) {
        assert!(!upper.contains(row[0].as_str().unwrap()));
    }
    for writer in [&ada, &ben] {
        assert!(!html.contains(&writer.id().to_text()));
    }
}

#[test]
#[ignore = "needs a server; run scripts/test-server.sh"]
fn letters_go_out_without_the_tables() {
    let _server = SmallServer::take();
    let (ada, ben) = (writer(), writer());
    let rename = |from: &str, to: &str| {
        for table in ["letter_counters", "letters_by_day"] {
            sql(&format!("ALTER TABLE {table}{from} RENAME TO {table}{to}"));
        }
    };
    rename("", "_gone");
    let letter = letter_to(&ben);
    let sent = [ada.mac.send(&letter), ada.mac.send(&letter)];
    let received = ben.mac.receive();
    let html = page();
    // It does its other work.
    sql("INSERT INTO deleted_accounts VALUES (randomblob(16))");
    run_hourly_job();
    let left = number("SELECT count(*) FROM deleted_accounts");
    rename("_gone", "");

    assert_eq!(
        sent,
        [Ok(SendResponse::Accepted), Ok(SendResponse::Accepted)]
    );
    assert_eq!(ids(&received), [letter.letter_id]);
    assert!(html.contains("<dt>Users</dt><dd>2</dd>"));
    assert!(html.contains("hasn’t been applied"));
    assert_eq!(left, 0);

    // From then on they count.
    ada.mac.send(&letter_to(&ben)).unwrap();
    wait_for_counters(&[1]);
}
