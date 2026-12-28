//! Encrypted connections to the server: TLS 1.3 by rustls, while macOS decides which
//! certificates to trust.

use std::io::{Read, Write};
use std::sync::Arc;

use rustls::crypto::aws_lc_rs;
use rustls::pki_types::{CertificateDer, ServerName};
use rustls::{ClientConfig, ClientConnection, StreamOwned};
use rustls_platform_verifier::Verifier;
use ureq::Error;
use ureq::unversioned::transport::{
    Buffers, ConnectProxyConnector, ConnectionDetails, Connector, Either, LazyBuffers, NextTimeout,
    TcpConnector, Transport, TransportAdapter,
};

/// How to connect to the server, for requests as well as for a WebSocket.
///
/// - Only TLS 1.3.
/// - The post-quantum key exchange X25519MLKEM768 comes first. With a server that doesn't
///   have it, or a company's proxy that opens the traffic, it is an ordinary one: an
///   attacker can't cause that, because the handshake is signed.
/// - Certificates count if the Mac trusts them, so its owner's own settings apply.
pub(crate) fn config() -> Arc<ClientConfig> {
    config_trusting([])
}

/// Like [`config`], but `roots` are trusted too. For tests.
pub(crate) fn config_trusting(
    roots: impl IntoIterator<Item = CertificateDer<'static>>,
) -> Arc<ClientConfig> {
    let provider = Arc::new(aws_lc_rs::default_provider());
    let verifier = Verifier::new_with_extra_roots(roots, provider.clone())
        .expect("the extra roots are certificates");
    let config = ClientConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13])
        .expect("AWS-LC has TLS 1.3")
        // rustls calls every verifier but its own dangerous.
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(verifier))
        .with_no_client_auth();
    Arc::new(config)
}

/// Opens ureq's connections: encrypted with `config` for `https`, plain for `http`.
pub(crate) fn connector(config: Arc<ClientConfig>) -> impl Connector {
    ().chain(ConnectProxyConnector::default())
        .chain(TcpConnector::default())
        .chain(TlsConnector(config))
}

/// ureq's own `RustlsConnector` takes no `ClientConfig`, and always allows TLS 1.2.
#[derive(Debug)]
struct TlsConnector(Arc<ClientConfig>);

impl<In: Transport> Connector<In> for TlsConnector {
    type Out = Either<In, TlsTransport>;

    fn connect(
        &self,
        details: &ConnectionDetails,
        chained: Option<In>,
    ) -> Result<Option<Self::Out>, Error> {
        let Some(transport) = chained else {
            return Ok(None);
        };
        if !details.needs_tls() || transport.is_tls() {
            return Ok(Some(Either::A(transport)));
        }
        let host = details.uri.host().unwrap_or_default();
        let name = ServerName::try_from(host.trim_matches(['[', ']']))
            .map_err(|_| Error::BadUri(details.uri.to_string()))?
            .to_owned();
        let mut connection = ClientConnection::new(self.0.clone(), name)
            .map_err(|error| Error::Other(Box::new(error)))?;
        let mut socket = TransportAdapter::new(transport.boxed(), details.current_time.clone());
        socket.set_timeout(details.timeout);
        connection.complete_io(&mut socket)?;
        Ok(Some(Either::B(TlsTransport {
            buffers: LazyBuffers::new(
                details.config.input_buffer_size(),
                details.config.output_buffer_size(),
            ),
            stream: StreamOwned::new(connection, socket),
        })))
    }
}

struct TlsTransport {
    buffers: LazyBuffers,
    stream: StreamOwned<ClientConnection, TransportAdapter>,
}

impl Transport for TlsTransport {
    fn buffers(&mut self) -> &mut dyn Buffers {
        &mut self.buffers
    }

    fn transmit_output(&mut self, amount: usize, timeout: NextTimeout) -> Result<(), Error> {
        self.stream.sock.set_timeout(timeout);
        self.stream.write_all(&self.buffers.output()[..amount])?;
        // Writing alone doesn't report that the socket failed.
        Ok(self.stream.flush()?)
    }

    fn await_input(&mut self, timeout: NextTimeout) -> Result<bool, Error> {
        self.stream.sock.set_timeout(timeout);
        let amount = self.stream.read(self.buffers.input_append_buf())?;
        self.buffers.input_appended(amount);
        Ok(amount > 0)
    }

    fn is_open(&mut self) -> bool {
        self.stream.sock.get_mut().is_open()
    }

    fn is_tls(&self) -> bool {
        true
    }
}

impl std::fmt::Debug for TlsTransport {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("TlsTransport").finish_non_exhaustive()
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use std::io;
    use std::net::TcpListener;
    use std::thread;
    use std::time::{Duration, SystemTime};

    use rcgen::{CertificateParams, ExtendedKeyUsagePurpose, KeyPair, date_time_ymd};
    use rustls::pki_types::PrivateKeyDer;
    use rustls::version::{TLS12, TLS13};
    use rustls::{
        NamedGroup, ProtocolVersion, ServerConfig, ServerConnection, SupportedProtocolVersion,
    };
    use serde_json::{Value, json};

    use super::*;
    use crate::transport::Transport as Client;

    const DAY: Duration = Duration::from_secs(24 * 60 * 60);

    /// A server for one connection to `localhost`, with a new certificate that nothing on
    /// this Mac trusts.
    pub(crate) struct Server {
        name_in_certificate: &'static str,
        pub(crate) version: &'static SupportedProtocolVersion,
        post_quantum: bool,
    }

    pub(crate) const LIKE_CLOUDFLARE: Server = Server {
        name_in_certificate: "localhost",
        version: &TLS13,
        post_quantum: true,
    };

    /// What one request came to, on both sides.
    struct Outcome {
        client: crate::Result<Value>,
        /// The connection that the request came over. An error if none came.
        server: io::Result<(ProtocolVersion, NamedGroup)>,
    }

    impl Server {
        /// Its certificate and configuration.
        pub(crate) fn config(self) -> (CertificateDer<'static>, ServerConfig) {
            let key = KeyPair::generate().unwrap();
            let mut params = CertificateParams::new([self.name_in_certificate.to_owned()]).unwrap();
            params.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
            // macOS refuses certificates that are valid for longer than 825 days.
            let now = date_time_ymd(1970, 1, 1) + SystemTime::UNIX_EPOCH.elapsed().unwrap();
            params.not_before = now - DAY;
            params.not_after = now + DAY;
            let certificate = params.self_signed(&key).unwrap().der().clone();

            let mut provider = aws_lc_rs::default_provider();
            if !self.post_quantum {
                provider.kx_groups = vec![aws_lc_rs::kx_group::X25519];
            }
            let config = ServerConfig::builder_with_provider(Arc::new(provider))
                .with_protocol_versions(&[self.version])
                .unwrap()
                .with_no_client_auth()
                .with_single_cert(
                    vec![certificate.clone()],
                    PrivateKeyDer::Pkcs8(key.serialize_der().into()),
                )
                .unwrap();
            (certificate, config)
        }

        /// Sends it a request like the app does, from a client that also trusts the
        /// server's certificate if `trusted`.
        fn request(self, trusted: bool) -> Outcome {
            let (certificate, config) = self.config();
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let port = listener.local_addr().unwrap().port();
            let server = thread::spawn(move || answer_one(&listener, config));

            let address = format!("https://localhost:{port}");
            let client = if trusted {
                let tls = config_trusting([certificate]);
                Client::with_tls(&address, Duration::from_secs(10), tls)
            } else {
                // Exactly what the app uses.
                Client::new(&address)
            };
            Outcome {
                client: client.unwrap().post("/path", None, &json!("the body")),
                server: server.join().unwrap(),
            }
        }
    }

    fn answer_one(
        listener: &TcpListener,
        config: ServerConfig,
    ) -> io::Result<(ProtocolVersion, NamedGroup)> {
        let (socket, _) = listener.accept()?;
        socket.set_read_timeout(Some(Duration::from_secs(10)))?;
        let connection = ServerConnection::new(Arc::new(config)).unwrap();
        let mut stream = StreamOwned::new(connection, socket);
        let mut request = Vec::new();
        while !request.ends_with(b"\"the body\"") {
            let mut part = [0; 1024];
            let length = stream.read(&mut part)?;
            if length == 0 {
                return Err(io::ErrorKind::UnexpectedEof.into());
            }
            request.extend_from_slice(&part[..length]);
        }
        stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\n\"answer\"")?;
        stream.flush()?;
        let version = stream.conn.protocol_version().unwrap();
        let group = stream.conn.negotiated_key_exchange_group().unwrap();
        Ok((version, group.name()))
    }

    /// The server got no request, and the client says `reason`.
    #[track_caller]
    fn assert_refused(outcome: Outcome, reason: &str) {
        assert!(outcome.server.is_err(), "{:?}", outcome.server);
        match outcome.client {
            Err(crate::Error::Connection(error)) => assert!(error.contains(reason), "{error}"),
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn uses_tls_1_3_with_a_post_quantum_key_exchange() {
        let outcome = LIKE_CLOUDFLARE.request(true);
        assert_eq!(outcome.client, Ok(json!("answer")));
        assert_eq!(
            outcome.server.unwrap(),
            (ProtocolVersion::TLSv1_3, NamedGroup::X25519MLKEM768)
        );
    }

    #[test]
    fn a_server_without_post_quantum_keys_still_works() {
        let server = Server {
            post_quantum: false,
            ..LIKE_CLOUDFLARE
        };
        let outcome = server.request(true);
        assert_eq!(outcome.client, Ok(json!("answer")));
        assert_eq!(
            outcome.server.unwrap(),
            (ProtocolVersion::TLSv1_3, NamedGroup::X25519)
        );
    }

    #[test]
    fn refuses_a_certificate_that_the_mac_does_not_trust() {
        const NOT_TRUSTED: &str = "-67843"; // errSecNotTrusted
        assert_refused(LIKE_CLOUDFLARE.request(false), NOT_TRUSTED);
    }

    #[test]
    fn refuses_a_certificate_for_another_host() {
        let server = Server {
            name_in_certificate: "rolltop.example",
            ..LIKE_CLOUDFLARE
        };
        assert_refused(server.request(true), "NotValidForName");
    }

    #[test]
    fn refuses_tls_1_2() {
        let server = Server {
            version: &TLS12,
            ..LIKE_CLOUDFLARE
        };
        assert_refused(server.request(true), "ProtocolVersion");
    }
}
