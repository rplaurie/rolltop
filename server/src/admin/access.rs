//! Whether a request comes from an admin. Cloudflare Access asks people to sign in before
//! their request gets here, and adds a token that says so. This checks the token.
//!
//! Without the check, everything would depend on settings in Cloudflare's dashboard: if the
//! Access application is deleted, or covers another path, requests come here directly, with
//! whatever headers the sender likes. So the presence of a header means nothing. Only a
//! signature by the team's key does, on a token for this application that hasn't expired.
//!
//! <https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/authorization-cookie/validating-json/>

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use serde::Deserialize;
use serde_json::json;
use worker::js_sys::{Array, JSON, Object, Uint8Array};
use worker::wasm_bindgen::{JsCast, JsValue};
use worker::wasm_bindgen_futures::JsFuture;
use worker::web_sys::WorkerGlobalScope;
use worker::{Env, Fetch, Request, console_error, js_sys};

const TOKEN_HEADER: &str = "Cf-Access-Jwt-Assertion";
/// Cloudflare signs with RS256 only. The token names its algorithm too, but it doesn't get to
/// choose one.
const ALGORITHM: &str = "RS256";
/// In bytes. Tokens have about 1 KB, or a few more with claims of one's own.
const LONGEST_TOKEN: usize = 16 * 1024;

/// Why someone isn't an admin, for the log. It never quotes the token.
type Refusal = &'static str;

/// Whether the request has a valid token. If the page isn't set up, nobody is an admin.
pub async fn is_admin(request: &Request, env: &Env) -> bool {
    match check(request, env).await {
        Ok(is_admin) => is_admin,
        Err(refusal) => {
            console_error!("/admin: {refusal}");
            false
        }
    }
}

/// `Ok(false)` is for what is normal: the page is off, or somebody is just looking.
async fn check(request: &Request, env: &Env) -> Result<bool, Refusal> {
    let setting = |name| {
        env.var(name)
            .map_or(String::new(), |value| value.to_string())
    };
    let team = setting("ACCESS_TEAM_DOMAIN");
    let audience = setting("ACCESS_AUDIENCE");
    let Some(application) = Application::new(&team, &audience)? else {
        return Ok(false);
    };
    let Ok(Some(token)) = request.headers().get(TOKEN_HEADER) else {
        return Ok(false);
    };
    let now = worker::Date::now().as_millis() / 1000;
    let token = application.read(&token, now)?;
    let keys = application.keys().await?;
    let key = keys
        .find(&token.key_id)
        .ok_or("no key of the team made the token")?;
    match verify(key, &token).await {
        Ok(true) => Ok(true),
        Ok(false) => Err("the token's signature is wrong"),
        Err(_) => Err("the token's signature couldn't be checked"),
    }
}

/// The Access application in front of the page.
struct Application<'a> {
    /// `https://<team>.cloudflareaccess.com`: who signs the tokens, and where the keys are.
    team: &'a str,
    /// The application's AUD tag.
    audience: &'a str,
}

/// A token whose claims are right. Whether they are true depends on the signature.
#[derive(Debug, PartialEq)]
struct UnverifiedToken<'a> {
    key_id: String,
    signed: &'a str,
    signature: Vec<u8>,
}

impl<'a> Application<'a> {
    /// `None` if neither setting is there: then the page is off.
    fn new(team: &'a str, audience: &'a str) -> Result<Option<Self>, Refusal> {
        let (team, audience) = (team.trim().trim_end_matches('/'), audience.trim());
        if team.is_empty() && audience.is_empty() {
            return Ok(None);
        }
        // The second is for the tests. In a deployed Worker, nothing answers there.
        if !team.starts_with("https://") && !team.starts_with("http://127.0.0.1:") {
            return Err("ACCESS_TEAM_DOMAIN isn't like https://<team>.cloudflareaccess.com");
        }
        if audience.is_empty() {
            return Err("ACCESS_AUDIENCE is missing");
        }
        Ok(Some(Self { team, audience }))
    }

    /// Checks everything about a token except its signature. `now` is in Unix seconds.
    fn read<'t>(&self, token: &'t str, now: u64) -> Result<UnverifiedToken<'t>, Refusal> {
        #[derive(Deserialize)]
        struct Header {
            alg: String,
            kid: String,
        }
        #[derive(Deserialize)]
        struct Claims {
            iss: String,
            aud: Vec<String>,
            exp: u64,
            nbf: Option<u64>,
        }
        const MALFORMED: Refusal = "the token is malformed";
        fn part<T: serde::de::DeserializeOwned>(text: &str) -> Result<T, Refusal> {
            let json = URL_SAFE_NO_PAD.decode(text).map_err(|_| MALFORMED)?;
            serde_json::from_slice(&json).map_err(|_| MALFORMED)
        }

        if token.len() > LONGEST_TOKEN {
            return Err(MALFORMED);
        }
        let (signed, signature) = token.rsplit_once('.').ok_or(MALFORMED)?;
        let (header, claims) = signed.split_once('.').ok_or(MALFORMED)?;
        let header: Header = part(header)?;
        if header.alg != ALGORITHM {
            return Err("the token has another algorithm");
        }
        let claims: Claims = part(claims)?;
        if claims.iss != self.team {
            return Err("the token isn't from ACCESS_TEAM_DOMAIN");
        }
        if !claims.aud.iter().any(|audience| audience == self.audience) {
            return Err("the token isn't for ACCESS_AUDIENCE");
        }
        if claims.exp <= now {
            return Err("the token has expired");
        }
        if claims.nbf.is_some_and(|start| start > now) {
            return Err("the token isn't valid yet");
        }
        Ok(UnverifiedToken {
            key_id: header.kid,
            signed,
            signature: URL_SAFE_NO_PAD.decode(signature).map_err(|_| MALFORMED)?,
        })
    }

    /// The team's public keys. Cloudflare changes them every six weeks, so they are fetched
    /// each time. Few people ever get this far: Access stops everyone else before.
    async fn keys(&self) -> Result<Keys, Refusal> {
        let url = format!("{}/cdn-cgi/access/certs", self.team);
        let keys = async {
            let mut response = Fetch::Url(url.parse().ok()?).send().await.ok()?;
            let text = response.text().await.ok()?;
            (response.status_code() == 200).then_some(text)
        };
        let text = keys.await.ok_or("the team's keys couldn't be fetched")?;
        serde_json::from_str(&text).map_err(|_| "the team's keys are malformed")
    }
}

#[derive(Deserialize)]
struct Keys {
    keys: Vec<Key>,
}

/// What is needed of a JSON Web Key.
#[derive(Deserialize)]
struct Key {
    kid: String,
    n: String,
    e: String,
}

impl Keys {
    fn find(&self, id: &str) -> Option<&Key> {
        self.keys.iter().find(|key| key.kid == id)
    }
}

/// Whether this key made the token's signature.
async fn verify(key: &Key, token: &UnverifiedToken<'_>) -> Result<bool, JsValue> {
    let scope: WorkerGlobalScope = js_sys::global().unchecked_into();
    let subtle = scope.crypto()?.subtle();
    let algorithm = object(json!({ "name": "RSASSA-PKCS1-v1_5", "hash": "SHA-256" }))?;
    let jwk = object(json!({ "kty": "RSA", "alg": ALGORITHM, "n": key.n, "e": key.e }))?;
    let uses = Array::of1(&"verify".into());
    let key = subtle.import_key_with_object("jwk", &jwk, &algorithm, false, &uses)?;
    let key = JsFuture::from(key).await?.unchecked_into();
    let is_valid = subtle.verify_with_object_and_buffer_source_and_buffer_source(
        &algorithm,
        &key,
        &Uint8Array::from(&token.signature[..]),
        &Uint8Array::from(token.signed.as_bytes()),
    )?;
    Ok(JsFuture::from(is_valid).await?.is_truthy())
}

fn object(value: serde_json::Value) -> Result<Object, JsValue> {
    Ok(JSON::parse(&value.to_string())?.unchecked_into())
}

#[cfg(test)]
mod tests {
    use serde_json::Value;

    use super::*;

    const TEAM: &str = "https://desk.cloudflareaccess.com";
    const NOW: u64 = 1_800_000_000;

    fn token(header: Value, claims: Value) -> String {
        let part = |value: Value| URL_SAFE_NO_PAD.encode(value.to_string());
        format!("{}.{}.c2lnbmF0dXJl", part(header), part(claims))
    }

    fn header() -> Value {
        json!({ "alg": "RS256", "kid": "key", "typ": "JWT" })
    }

    fn claims() -> Value {
        json!({ "iss": TEAM, "aud": ["other", "page"], "exp": NOW + 1, "nbf": NOW, "sub": "x" })
    }

    fn with(mut value: Value, name: &str, new: Value) -> Value {
        value[name] = new;
        value
    }

    fn read(token: &str) -> Result<UnverifiedToken<'_>, Refusal> {
        let application = Application::new(TEAM, "page").unwrap().unwrap();
        application.read(token, NOW)
    }

    #[test]
    fn a_right_token_is_read() {
        let text = token(header(), claims());
        let read = read(&text).unwrap();
        assert_eq!(read.key_id, "key");
        assert_eq!(read.signature, b"signature");
        assert_eq!(format!("{}.c2lnbmF0dXJl", read.signed), text);
    }

    #[test]
    fn wrong_claims_are_refused() {
        let expired = with(claims(), "exp", NOW.into());
        let too_early = with(claims(), "nbf", (NOW + 1).into());
        let other_page = with(claims(), "aud", json!(["other"]));
        let not_a_list = with(claims(), "aud", json!("page"));
        let nobody = with(claims(), "aud", json!([]));
        let other_team = with(claims(), "iss", json!("https://other.cloudflareaccess.com"));
        let longer = with(claims(), "iss", json!(format!("{TEAM}.example.com")));
        for wrong in [
            expired, too_early, other_page, not_a_list, nobody, other_team, longer,
        ] {
            assert!(read(&token(header(), wrong.clone())).is_err(), "{wrong}");
        }
        for missing in ["iss", "aud", "exp"] {
            let mut claims = claims();
            claims.as_object_mut().unwrap().remove(missing);
            assert!(read(&token(header(), claims)).is_err(), "{missing}");
        }
    }

    #[test]
    fn only_one_algorithm_is_accepted() {
        for algorithm in ["none", "None", "", "HS256", "RS512", "ES256", "rs256"] {
            let header = with(header(), "alg", json!(algorithm));
            assert!(read(&token(header, claims())).is_err(), "{algorithm}");
        }
        assert!(read(&token(json!({ "kid": "key" }), claims())).is_err());
        assert!(read(&token(json!({ "alg": "RS256" }), claims())).is_err());
    }

    #[test]
    fn malformed_tokens_are_refused() {
        let good = token(header(), claims());
        let (signed, _) = good.rsplit_once('.').unwrap();
        for text in [
            "",
            "..",
            "a.b.c",
            signed,
            &format!("{signed}.*"),
            &format!("{good}."),
            &format!("{good}.{good}"),
            &format!(" {good}"),
            &"a".repeat(LONGEST_TOKEN + 1),
        ] {
            assert!(read(text).is_err(), "{text}");
        }
    }

    #[test]
    fn the_page_is_off_without_both_settings() {
        assert!(matches!(Application::new("", " "), Ok(None)));
        for (team, audience) in [
            (TEAM, ""),
            ("", "page"),
            ("desk.cloudflareaccess.com", "page"),
            ("http://desk.cloudflareaccess.com", "page"),
        ] {
            assert!(Application::new(team, audience).is_err(), "{team}");
        }
        let with_slash = format!("{TEAM}/\n");
        let application = Application::new(&with_slash, "page").unwrap().unwrap();
        assert_eq!(application.team, TEAM);
    }
}
