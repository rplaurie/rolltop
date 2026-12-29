//! JSON over HTTPS. Nothing here logs, and errors never quote a request or an answer.

use std::sync::Arc;
use std::time::Duration;

use rolltop_wire::ApiError;
use rolltop_wire::account::SessionToken;
use rustls::ClientConfig;
use serde::Serialize;
use serde::de::DeserializeOwned;
use ureq::http::Uri;
use ureq::unversioned::resolver::DefaultResolver;
use zeroize::Zeroizing;

use crate::{Error, Result, tls};

const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
/// For a whole request, from looking up the host to the end of the answer.
const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);
/// Longest answer about an account, in bytes. Real ones are under 2 KB.
const MAX_ANSWER: u64 = 64 * 1024;
/// The longest that the server can make the app wait before it tries again, in seconds. No
/// limit of the server's is longer. Without this, one bad answer could stop syncing for years.
const LONGEST_RETRY_AFTER: u32 = 24 * 60 * 60;

/// What one request may take.
#[derive(Clone, Copy)]
pub(crate) struct Limits {
    /// For the whole request.
    pub time: Duration,
    /// Longest answer that is read, in bytes.
    pub answer: u64,
}

pub(crate) struct Transport {
    agent: ureq::Agent,
    /// Without a slash at the end.
    server: String,
    timeout: Duration,
}

impl Transport {
    pub fn new(server: &str) -> Result<Self> {
        Self::with_timeout(server, REQUEST_TIMEOUT)
    }

    fn with_timeout(server: &str, timeout: Duration) -> Result<Self> {
        Self::with_tls(server, timeout, tls::config())
    }

    pub(crate) fn with_tls(
        server: &str,
        timeout: Duration,
        tls: Arc<ClientConfig>,
    ) -> Result<Self> {
        let encrypted = is_encrypted(server).ok_or(Error::InvalidServer)?;
        let config = ureq::Agent::config_builder()
            .https_only(encrypted)
            // The API never redirects, and a session token must not follow one.
            .max_redirects(0)
            .max_redirects_will_error(false)
            .http_status_as_error(false)
            .timeout_connect(Some(CONNECT_TIMEOUT))
            .timeout_global(Some(timeout))
            .user_agent(concat!("Rolltop/", env!("CARGO_PKG_VERSION")))
            .build();
        Ok(Self {
            agent: ureq::Agent::with_parts(config, tls::connector(tls), DefaultResolver::default()),
            server: server.trim_end_matches('/').to_owned(),
            timeout,
        })
    }

    pub(crate) fn server(&self) -> &str {
        &self.server
    }

    pub fn post<A: DeserializeOwned>(
        &self,
        path: &str,
        token: Option<&SessionToken>,
        body: &impl Serialize,
    ) -> Result<A> {
        let limits = Limits {
            time: self.timeout,
            answer: MAX_ANSWER,
        };
        self.post_within(limits, path, token, body)
    }

    pub fn post_within<A: DeserializeOwned>(
        &self,
        limits: Limits,
        path: &str,
        token: Option<&SessionToken>,
        body: &impl Serialize,
    ) -> Result<A> {
        // Bodies and answers can hold a recovery proof or a session token.
        let body = Zeroizing::new(serde_json::to_vec(body).expect("the bodies are plain data"));
        let mut request = self
            .agent
            .post(format!("{}{path}", self.server))
            .header("Content-Type", "application/json")
            .config()
            .timeout_global(Some(limits.time))
            .build();
        if let Some(token) = token {
            let value = Zeroizing::new(format!("Bearer {}", token.to_text()));
            request = request.header("Authorization", value.as_str());
        }
        let no_answer = |error: ureq::Error| Error::Connection(error.to_string());
        let mut response = request.send(body.as_slice()).map_err(no_answer)?;
        let answer = response
            .body_mut()
            .with_config()
            .limit(limits.answer)
            .read_to_vec();
        let answer = Zeroizing::new(answer.map_err(no_answer)?);
        // serde's message could quote the answer, so it is dropped.
        if response.status() == 200 {
            serde_json::from_slice(&answer).map_err(|_| Error::UnexpectedAnswer)
        } else {
            // Something between here and the server can answer too, with a page of its own.
            let error = serde_json::from_slice::<ApiError>(&answer);
            Err(error.map_or(Error::UnexpectedAnswer, |error| Error::Api(bounded(error))))
        }
    }
}

/// The server's error, with a number that the app can count on.
fn bounded(error: ApiError) -> ApiError {
    match error {
        ApiError::RateLimited {
            retry_after_seconds,
        } => ApiError::RateLimited {
            retry_after_seconds: retry_after_seconds.min(LONGEST_RETRY_AFTER),
        },
        error => error,
    }
}

/// Whether requests to this address are encrypted. `None` if it can't be used: plain
/// HTTP is only for a test server on this Mac.
fn is_encrypted(server: &str) -> Option<bool> {
    let uri: Uri = server.parse().ok()?;
    let authority = uri.authority()?;
    if authority.as_str().contains('@') || !matches!(uri.path(), "" | "/") || uri.query().is_some()
    {
        return None;
    }
    match (uri.scheme_str()?, authority.host()) {
        ("https", _) => Some(true),
        ("http", "localhost" | "127.0.0.1" | "[::1]") => Some(false),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::thread;

    use serde_json::{Value, json};

    use super::*;

    #[test]
    fn plain_http_is_only_for_this_mac() {
        for (server, expected) in [
            (crate::DEFAULT_SERVER, Some(true)),
            ("https://example.com/", Some(true)),
            ("http://localhost:8787", Some(false)),
            ("http://127.0.0.1:8787/", Some(false)),
            ("http://[::1]:8787", Some(false)),
            ("http://rolltop.infopanel.org", None),
            ("http://localhost.example.com", None),
            ("http://localhost@example.com", None),
            ("http://localhost:80@example.com", None),
            ("http://127.0.0.1.example.com", None),
            ("http://192.168.0.2", None),
            ("https://example.com/path", None),
            ("https://example.com?query", None),
            ("ftp://localhost", None),
            ("localhost:8787", None),
            ("", None),
        ] {
            assert_eq!(is_encrypted(server), expected, "{server}");
            assert_eq!(Transport::new(server).is_ok(), expected.is_some());
        }
    }

    /// Answers one request with `answer`, or never if that is empty.
    fn answer_once(answer: &str) -> Result<Value> {
        let answer = answer.to_owned();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let server = format!("http://{}", listener.local_addr().unwrap());
        thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = [0; 4096];
            let _ = stream.read(&mut request).unwrap();
            if answer.is_empty() {
                thread::sleep(Duration::from_secs(5));
            }
            stream.write_all(answer.as_bytes()).unwrap();
        });
        let transport = Transport::with_timeout(&server, Duration::from_millis(500)).unwrap();
        transport.post("/path", None, &json!({}))
    }

    #[test]
    fn answers_that_are_not_from_the_api() {
        for answer in [
            "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 4\r\n\r\noops",
            "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\noops",
            // Not followed.
            "HTTP/1.1 302 Found\r\nLocation: https://example.com\r\nContent-Length: 0\r\n\r\n",
            "HTTP/1.1 307 Moved\r\nLocation: https://example.com\r\nContent-Length: 0\r\n\r\n",
        ] {
            assert_eq!(
                answer_once(answer),
                Err(Error::UnexpectedAnswer),
                "{answer}"
            );
        }
        let unavailable = "HTTP/1.1 503 X\r\nContent-Length: 23\r\n\r\n{\"error\":\"unavailable\"}";
        assert_eq!(
            answer_once(unavailable),
            Err(Error::Api(ApiError::Unavailable))
        );
    }

    #[test]
    fn the_server_cannot_make_the_app_wait_for_years() {
        let limited = |retry_after_seconds| {
            Error::Api(ApiError::RateLimited {
                retry_after_seconds,
            })
        };
        for (seconds, expected) in [
            (3600, limited(3600)),
            (86_401, limited(86_400)),
            (u32::MAX.into(), limited(86_400)),
            (u64::from(u32::MAX) + 1, Error::UnexpectedAnswer),
        ] {
            let body = format!(r#"{{"error":"rate_limited","retry_after_seconds":{seconds}}}"#);
            let length = body.len();
            let answer = format!("HTTP/1.1 429 X\r\nContent-Length: {length}\r\n\r\n{body}");
            assert_eq!(answer_once(&answer), Err(expected), "{seconds}");
        }
    }

    #[test]
    fn a_server_that_goes_quiet_is_a_lost_connection() {
        for answer in ["", "HTTP/1.1 200 OK\r\nContent-Length: 50\r\n\r\n{"] {
            let result = answer_once(answer);
            assert!(matches!(result, Err(Error::Connection(_))), "{result:?}");
        }
    }
}
