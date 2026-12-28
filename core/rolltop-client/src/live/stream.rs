//! The connection below the WebSocket: TCP, with TLS unless the server is on this Mac. It
//! never blocks once it is open, so the live connection's thread can wait for it and for
//! calls at the same time.

use std::io::{self, Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::sync::Arc;
use std::time::{Duration, Instant};

use rustls::pki_types::ServerName;
use rustls::{ClientConfig, ClientConnection, StreamOwned};
use tungstenite::http::Uri;

pub enum Stream {
    Plain(TcpStream),
    Encrypted(Box<StreamOwned<ClientConnection, TcpStream>>),
}

/// `Transport` has made sure that anything else is on this Mac.
pub fn is_encrypted(server: &Uri) -> bool {
    server.scheme_str() == Some("https")
}

impl Stream {
    /// Connects within `timeout`, not counting the time to look up the host. The TLS
    /// handshake follows with the first read or write.
    pub fn connect(server: &Uri, tls: &Arc<ClientConfig>, timeout: Duration) -> io::Result<Self> {
        let encrypted = is_encrypted(server);
        let host = server.host().unwrap_or_default().trim_matches(['[', ']']);
        let port = (server.port_u16()).unwrap_or(if encrypted { 443 } else { 80 });
        let tcp = connect_to_one(host, port, timeout)?;
        tcp.set_nodelay(true)?;
        tcp.set_nonblocking(true)?;
        if !encrypted {
            return Ok(Self::Plain(tcp));
        }
        let name = ServerName::try_from(host.to_owned()).map_err(io::Error::other)?;
        let tls = ClientConnection::new(tls.clone(), name).map_err(io::Error::other)?;
        Ok(Self::Encrypted(Box::new(StreamOwned::new(tls, tcp))))
    }

    pub fn tcp(&self) -> &TcpStream {
        match self {
            Self::Plain(tcp) => tcp,
            Self::Encrypted(tls) => &tls.sock,
        }
    }

    /// Whether something is left that the socket didn't take yet.
    pub fn wants_write(&self) -> bool {
        match self {
            Self::Plain(_) => false,
            Self::Encrypted(tls) => tls.conn.wants_write(),
        }
    }
}

/// Tries the host's addresses one after the other. Each gets its share of the time, so that
/// one that doesn't answer leaves some for the next.
fn connect_to_one(host: &str, port: u16, timeout: Duration) -> io::Result<TcpStream> {
    let addresses: Vec<_> = (host, port).to_socket_addrs()?.collect();
    let until = Instant::now() + timeout;
    let mut result = Err(io::ErrorKind::NotFound.into());
    for (index, address) in addresses.iter().enumerate() {
        let left = until.saturating_duration_since(Instant::now());
        let share = left / (addresses.len() - index) as u32;
        // Zero isn't allowed.
        result = TcpStream::connect_timeout(address, share.max(Duration::from_millis(1)));
        if result.is_ok() {
            break;
        }
    }
    result
}

impl Read for Stream {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        match self {
            Self::Plain(tcp) => tcp.read(buffer),
            Self::Encrypted(tls) => tls.read(buffer),
        }
    }
}

impl Write for Stream {
    fn write(&mut self, buffer: &[u8]) -> io::Result<usize> {
        match self {
            Self::Plain(tcp) => tcp.write(buffer),
            Self::Encrypted(tls) => tls.write(buffer),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        match self {
            Self::Plain(tcp) => tcp.flush(),
            Self::Encrypted(tls) => tls.flush(),
        }
    }
}
