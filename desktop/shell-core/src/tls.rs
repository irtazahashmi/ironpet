//! How the shell trusts the server it talks to, and the one place that opens a connection to it.
//!
//! A pairing link of a server on another computer carries the SHA-256 of that server's certificate (`f`). The shell accepts only a
//! certificate with that hash, ignores the host name and the dates, and still checks the handshake signature. A server behind a
//! reverse proxy with a real certificate has no `f`, and the normal WebPKI checks apply. Plain `http` and `ws` stay limited to this
//! computer. The REST client and every socket build their connection from the same `ServerTrust`, so none can skip the pin.
//!
//! A pin that does not match fails the TLS handshake. rustls writes no application data before the handshake ends, so a wrong
//! server never sees a request, a token or a pairing code.

use std::io::{self, Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::sync::Arc;
use std::time::Duration;

use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{ring, CryptoProvider};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{ClientConfig, ClientConnection, DigitallySignedStruct, RootCertStore, SignatureScheme, StreamOwned};
use sha2::{Digest, Sha256};
use url::Url;

use crate::pairing::normalize_fingerprint;

/// How the shell checks the server it connects to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ServerTrust {
    /// TLS, and only a certificate whose SHA-256 is this lowercase hex. Anything else fails the handshake.
    Pinned(String),
    /// TLS with the normal certificate and host name checks, for a server behind a trusted front.
    WebPki,
    /// No TLS. Allowed only for an address on this computer.
    PlainLocal,
    /// TLS that accepts any certificate and records its SHA-256 in the given place. Only the ask of a first start uses it, for a
    /// server nothing is known about yet. It carries no token and no code. What it records becomes the pin of every later call.
    AcceptAny(SeenCertificate),
}

/// Where a connection with `ServerTrust::AcceptAny` leaves the SHA-256 of the certificate the server presented.
#[derive(Debug, Clone, Default)]
pub struct SeenCertificate(Arc<std::sync::Mutex<Option<String>>>);

impl SeenCertificate {
    pub fn new() -> Self {
        Self::default()
    }

    /// The SHA-256 of the last certificate seen, as lowercase hex.
    pub fn fingerprint(&self) -> Option<String> {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    fn record(&self, value: String) {
        *self.0.lock().unwrap_or_else(|e| e.into_inner()) = Some(value);
    }
}

impl PartialEq for SeenCertificate {
    fn eq(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.0, &other.0)
    }
}

impl Eq for SeenCertificate {}

impl ServerTrust {
    /// The trust of a base URL and the fingerprint of its pairing. A fingerprint on an `https` URL always pins, also when it is
    /// malformed, so a damaged pin refuses every certificate instead of falling back to a weaker check.
    pub fn for_base(base_url: &str, fingerprint: Option<&str>) -> Self {
        let secure = matches!(scheme_of(base_url).as_deref(), Some("https" | "wss"));
        match (secure, fingerprint.map(str::trim).filter(|f| !f.is_empty())) {
            (false, _) => Self::PlainLocal,
            (true, Some(f)) => Self::Pinned(normalize_fingerprint(f).unwrap_or_else(|| f.to_ascii_lowercase())),
            (true, None) => Self::WebPki,
        }
    }

    pub fn is_tls(&self) -> bool {
        !matches!(self, Self::PlainLocal)
    }
}

fn scheme_of(address: &str) -> Option<String> {
    Url::parse(address.trim()).ok().map(|u| u.scheme().to_ascii_lowercase())
}

/// The SHA-256 of a DER certificate as 64 lowercase hex digits.
pub fn fingerprint(cert_der: &[u8]) -> String {
    let digest = Sha256::digest(cert_der);
    let mut out = String::with_capacity(64);
    for byte in digest {
        out.push_str(&format!("{byte:02x}"));
    }
    out
}

/// Compares two texts without stopping at the first difference.
fn constant_time_eq(a: &str, b: &str) -> bool {
    a.len() == b.len() && a.bytes().zip(b.bytes()).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

/// The ring provider with rustls's default suites. rustls deprecated `default_provider` for lacking post-quantum key exchange,
/// which the Mac and Windows hosts do not offer either.
#[allow(deprecated)]
fn provider() -> Arc<CryptoProvider> {
    Arc::new(ring::default_provider())
}

/// The rustls config for a trust. `None` for `PlainLocal`.
pub fn client_config(trust: &ServerTrust) -> io::Result<Option<Arc<ClientConfig>>> {
    let invalid = |e: rustls::Error| io::Error::new(io::ErrorKind::InvalidData, e.to_string());
    let provider = provider();
    let builder = ClientConfig::builder_with_provider(provider.clone())
        .with_safe_default_protocol_versions()
        .map_err(invalid)?;
    Ok(match trust {
        ServerTrust::PlainLocal => None,
        ServerTrust::WebPki => {
            let roots = RootCertStore { roots: webpki_roots::TLS_SERVER_ROOTS.to_vec() };
            Some(Arc::new(builder.with_root_certificates(roots).with_no_client_auth()))
        }
        ServerTrust::Pinned(pin) => {
            let verifier = PinnedVerifier { pin: pin.to_ascii_lowercase(), provider };
            Some(Arc::new(builder.dangerous().with_custom_certificate_verifier(Arc::new(verifier)).with_no_client_auth()))
        }
        ServerTrust::AcceptAny(seen) => {
            let verifier = RecordingVerifier { seen: seen.clone(), provider };
            Some(Arc::new(builder.dangerous().with_custom_certificate_verifier(Arc::new(verifier)).with_no_client_auth()))
        }
    })
}

/// The name a client sends when it pins and checks nothing against. The pin is the check.
fn pinned_server_name() -> ServerName<'static> {
    ServerName::IpAddress(std::net::Ipv4Addr::LOCALHOST.into())
}

#[derive(Debug)]
struct PinnedVerifier {
    pin: String,
    provider: Arc<CryptoProvider>,
}

impl ServerCertVerifier for PinnedVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        if constant_time_eq(&fingerprint(end_entity.as_ref()), &self.pin) {
            Ok(ServerCertVerified::assertion())
        } else {
            Err(rustls::Error::InvalidCertificate(rustls::CertificateError::ApplicationVerificationFailure))
        }
    }

    fn verify_tls12_signature(&self, message: &[u8], cert: &CertificateDer<'_>, dss: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(message, cert, dss, &self.provider.signature_verification_algorithms)
    }

    fn verify_tls13_signature(&self, message: &[u8], cert: &CertificateDer<'_>, dss: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(message, cert, dss, &self.provider.signature_verification_algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.provider.signature_verification_algorithms.supported_schemes()
    }
}

#[derive(Debug)]
struct RecordingVerifier {
    seen: SeenCertificate,
    provider: Arc<CryptoProvider>,
}

impl ServerCertVerifier for RecordingVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        self.seen.record(fingerprint(end_entity.as_ref()));
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(&self, message: &[u8], cert: &CertificateDer<'_>, dss: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(message, cert, dss, &self.provider.signature_verification_algorithms)
    }

    fn verify_tls13_signature(&self, message: &[u8], cert: &CertificateDer<'_>, dss: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(message, cert, dss, &self.provider.signature_verification_algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.provider.signature_verification_algorithms.supported_schemes()
    }
}

/// An open connection to the server: a plain TCP stream to this computer, or a TLS stream that passed the trust check.
pub enum Stream {
    Plain(TcpStream),
    Tls(Box<StreamOwned<ClientConnection, TcpStream>>),
}

impl Stream {
    fn tcp(&self) -> &TcpStream {
        match self {
            Self::Plain(s) => s,
            Self::Tls(s) => &s.sock,
        }
    }

    pub fn set_read_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
        self.tcp().set_read_timeout(timeout)
    }

    pub fn set_write_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
        self.tcp().set_write_timeout(timeout)
    }
}

impl Read for Stream {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        match self {
            Self::Plain(s) => s.read(buf),
            Self::Tls(s) => s.read(buf),
        }
    }
}

impl Write for Stream {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        match self {
            Self::Plain(s) => s.write(buf),
            Self::Tls(s) => s.write(buf),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        match self {
            Self::Plain(s) => s.flush(),
            Self::Tls(s) => s.flush(),
        }
    }
}

/// Whether the URL's host is this computer: `127.0.0.1`, `[::1]` or `localhost`, with any scheme.
pub fn is_loopback_host(url: &Url) -> bool {
    match url.host() {
        Some(url::Host::Domain(d)) => d.eq_ignore_ascii_case("localhost"),
        Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
        Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
        None => false,
    }
}

/// Opens a connection to the host and port of `address` (`ws`, `wss`, `http` or `https`). A TLS connection returns only after the
/// handshake and the trust check passed, so the caller's first write never reaches a server that failed them. The scheme and the
/// trust must agree: `wss` or `https` needs a TLS trust, and `ws` or `http` needs `PlainLocal` and a host on this computer.
pub fn connect_stream(address: &str, trust: &ServerTrust, connect_timeout: Duration) -> io::Result<Stream> {
    let refuse = |m: &str| io::Error::new(io::ErrorKind::InvalidInput, m.to_string());
    let url = Url::parse(address).map_err(|_| refuse("the server address is not valid"))?;
    let secure = match url.scheme() {
        "wss" | "https" => true,
        "ws" | "http" => false,
        _ => return Err(refuse("the server address must start with https or http")),
    };
    let host = url.host_str().ok_or_else(|| refuse("the server address has no host"))?.trim_matches(['[', ']']).to_string();
    let port = url.port_or_known_default().ok_or_else(|| refuse("the server address has no port"))?;
    let config = client_config(trust)?;
    match (secure, &config) {
        (true, None) => return Err(refuse("a secure address needs a certificate check")),
        (false, Some(_)) => return Err(refuse("a plain connection does not match a pinned or checked server")),
        (false, None) if !is_loopback_host(&url) => return Err(refuse("a plain connection is allowed only to this computer")),
        _ => {}
    }
    let mut last = io::Error::new(io::ErrorKind::NotFound, "cannot find the server");
    let mut tcp = None;
    for addr in (host.as_str(), port).to_socket_addrs()? {
        match TcpStream::connect_timeout(&addr, connect_timeout) {
            Ok(s) => {
                tcp = Some(s);
                break;
            }
            Err(e) => last = e,
        }
    }
    let mut tcp = tcp.ok_or(last)?;
    let _ = tcp.set_nodelay(true);
    let Some(config) = config else {
        return Ok(Stream::Plain(tcp));
    };
    let name = match trust {
        ServerTrust::Pinned(_) | ServerTrust::AcceptAny(_) => pinned_server_name(),
        _ => ServerName::try_from(host.clone()).map_err(|_| refuse("the server name is not valid"))?,
    };
    let mut conn = ClientConnection::new(config, name).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
    tcp.set_read_timeout(Some(connect_timeout))?;
    tcp.set_write_timeout(Some(connect_timeout))?;
    while conn.is_handshaking() {
        conn.complete_io(&mut tcp).map_err(describe_handshake_error)?;
    }
    Ok(Stream::Tls(Box::new(StreamOwned::new(conn, tcp))))
}

fn describe_handshake_error(e: io::Error) -> io::Error {
    let pin_failed = e
        .get_ref()
        .and_then(|inner| inner.downcast_ref::<rustls::Error>())
        .is_some_and(|inner| matches!(inner, rustls::Error::InvalidCertificate(_)));
    if pin_failed {
        io::Error::new(io::ErrorKind::InvalidData, "the server's certificate does not match the fingerprint of the pairing")
    } else {
        e
    }
}

#[cfg(test)]
pub(crate) mod testing {
    //! A local rustls server for the tests. It records the application bytes it reads, so a test can assert that a client that
    //! failed the pin check sent none.

    use super::*;
    use rustls::pki_types::pem::PemObject;
    use rustls::pki_types::PrivateKeyDer;
    use rustls::{ServerConfig, ServerConnection};
    use std::net::TcpListener;
    use std::sync::Mutex;

    pub type ServerStream = StreamOwned<ServerConnection, TcpStream>;

    pub struct TlsServer {
        /// `https://127.0.0.1:<port>`
        pub address: String,
        /// The SHA-256 of the certificate it presents.
        pub fingerprint: String,
        /// Application bytes the server read, over all connections.
        pub received: Arc<Mutex<Vec<u8>>>,
    }

    impl TlsServer {
        pub fn received_text(&self) -> String {
            String::from_utf8_lossy(&self.received.lock().unwrap()).into_owned()
        }
    }

    /// Runs `handler` for each connection, on its own thread. Reading from the stream drives the handshake. A failed handshake
    /// makes that first read fail.
    pub fn serve(handler: impl Fn(ServerStream, Arc<Mutex<Vec<u8>>>) + Send + Sync + 'static) -> TlsServer {
        let (der, pem) = identity();
        let private = PrivateKeyDer::from_pem_slice(pem.as_bytes()).unwrap();
        let config = Arc::new(
            ServerConfig::builder_with_provider(provider())
                .with_safe_default_protocol_versions()
                .unwrap()
                .with_no_client_auth()
                .with_single_cert(vec![CertificateDer::from(der.clone())], private)
                .unwrap(),
        );
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = format!("https://{}", listener.local_addr().unwrap());
        let received = Arc::new(Mutex::new(Vec::new()));
        let log = received.clone();
        let handler = Arc::new(handler);
        std::thread::spawn(move || {
            for tcp in listener.incoming() {
                let Ok(tcp) = tcp else { continue };
                let _ = tcp.set_read_timeout(Some(Duration::from_secs(5)));
                let stream = StreamOwned::new(ServerConnection::new(config.clone()).unwrap(), tcp);
                let (handler, log) = (handler.clone(), log.clone());
                std::thread::spawn(move || handler(stream, log));
            }
        });
        TlsServer { address, fingerprint: fingerprint(&der), received }
    }

    /// Reads one HTTP request (head and body), logs its bytes and returns them. `None` when nothing could be read.
    pub fn read_request(stream: &mut ServerStream, log: &Mutex<Vec<u8>>) -> Option<String> {
        let mut data = Vec::new();
        let mut buf = [0u8; 4096];
        loop {
            match stream.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    log.lock().unwrap().extend_from_slice(&buf[..n]);
                    data.extend_from_slice(&buf[..n]);
                    let text = String::from_utf8_lossy(&data).into_owned();
                    if let Some(end) = text.find("\r\n\r\n") {
                        let length = text[..end]
                            .lines()
                            .find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length:").map(|v| v.trim().parse::<usize>().unwrap_or(0)))
                            .unwrap_or(0);
                        if data.len() >= end + 4 + length {
                            return Some(text);
                        }
                    }
                }
            }
        }
        (!data.is_empty()).then(|| String::from_utf8_lossy(&data).into_owned())
    }

    /// Answers each request, in order across connections, with `(status, json)` and closes the connection after it.
    pub fn serve_http(answers: Vec<(u16, &'static str)>) -> TlsServer {
        let queue = Mutex::new(answers.into_iter());
        serve(move |mut stream, log| {
            if read_request(&mut stream, &log).is_none() {
                return;
            }
            let Some((status, body)) = queue.lock().unwrap().next() else { return };
            let reply = format!("HTTP/1.1 {status} X\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
            let _ = stream.write_all(reply.as_bytes());
            let _ = stream.flush();
            stream.conn.send_close_notify();
            let _ = stream.flush();
        })
    }

    /// A fixed self-signed ECDSA P-256 certificate (DER) and its key (PEM), made once for the tests. Not used anywhere else.
    fn identity() -> (Vec<u8>, String) {
        let (der, pem) = include!("tls_test_identity.in");
        (der.to_vec(), pem.to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::testing::*;
    use super::*;
    use std::io::{Read, Write};

    const T: Duration = Duration::from_secs(5);
    const WRONG: &str = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";

    #[test]
    fn trust_follows_the_scheme_and_the_fingerprint() {
        let fp = "AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99";
        let want = "aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899";
        assert_eq!(ServerTrust::for_base("https://192.168.1.5:47382", Some(fp)), ServerTrust::Pinned(want.into()));
        assert_eq!(ServerTrust::for_base("https://proxy.example.net", None), ServerTrust::WebPki);
        assert_eq!(ServerTrust::for_base("http://127.0.0.1:47380", None), ServerTrust::PlainLocal);
        assert_eq!(ServerTrust::for_base("http://127.0.0.1:47380", Some(fp)), ServerTrust::PlainLocal);
        // A damaged pin still pins, so it refuses every certificate and never turns into a WebPKI check.
        assert!(matches!(ServerTrust::for_base("https://h", Some("zz")), ServerTrust::Pinned(p) if p == "zz"));
        assert!(!ServerTrust::PlainLocal.is_tls());
    }

    #[test]
    fn the_events_socket_url_of_an_https_base_is_wss() {
        assert_eq!(crate::events::socket_url("https://h:1", None), "wss://h:1/v1/events");
    }

    #[test]
    fn a_matching_pin_opens_the_stream_and_carries_the_request() {
        let server = serve_http(vec![(200, r#"{"ok":true}"#)]);
        let mut stream = connect_stream(&server.address, &ServerTrust::Pinned(server.fingerprint.clone()), T).unwrap();
        stream.write_all(b"GET /v1/devices/me HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer tok\r\n\r\n").unwrap();
        let mut answer = String::new();
        let _ = stream.read_to_string(&mut answer);
        assert!(answer.starts_with("HTTP/1.1 200"), "{answer}");
        assert!(server.received_text().contains("Authorization: Bearer tok"));
    }

    #[test]
    fn a_wrong_pin_fails_the_handshake_and_the_server_reads_no_bytes() {
        let server = serve_http(vec![(200, "{}")]);
        for pin in [WRONG, "zz", ""] {
            let err = connect_stream(&server.address, &ServerTrust::Pinned(pin.into()), T).err().expect("the pin must fail");
            assert!(err.to_string().contains("does not match"), "{err}");
        }
        std::thread::sleep(Duration::from_millis(200));
        assert_eq!(server.received.lock().unwrap().len(), 0);
    }

    #[test]
    fn a_self_signed_server_never_passes_the_webpki_check() {
        let server = serve_http(vec![(200, "{}")]);
        assert!(connect_stream(&server.address, &ServerTrust::WebPki, T).is_err());
        std::thread::sleep(Duration::from_millis(200));
        assert_eq!(server.received.lock().unwrap().len(), 0);
    }

    #[test]
    fn scheme_and_trust_must_agree() {
        let server = serve_http(vec![]);
        let pinned = ServerTrust::Pinned(server.fingerprint.clone());
        // TLS needs a TLS trust, and a pinned trust never downgrades to a plain address.
        assert!(connect_stream(&server.address, &ServerTrust::PlainLocal, T).is_err());
        assert!(connect_stream("http://127.0.0.1:1", &pinned, T).is_err());
        assert!(connect_stream("ws://127.0.0.1:1", &ServerTrust::WebPki, T).is_err());
        // Plain is for this computer only, and the check happens before any connection.
        let err = connect_stream("ws://192.0.2.1:9", &ServerTrust::PlainLocal, T).err().unwrap();
        assert_eq!(err.kind(), io::ErrorKind::InvalidInput);
        assert!(connect_stream("ftp://127.0.0.1:1", &pinned, T).is_err());
    }

    #[test]
    fn the_comparison_has_the_same_length_rule_and_finds_one_wrong_digit() {
        assert!(constant_time_eq("abc", "abc"));
        assert!(!constant_time_eq("abc", "abd"));
        assert!(!constant_time_eq("abc", "abcd"));
    }

    #[test]
    fn a_client_with_a_wrong_pin_sends_no_token() {
        use crate::client::Client;
        let server = serve_http(vec![(200, "{}")]);
        let client = Client::with_trust(&server.address, Some("tok-secret".into()), ServerTrust::Pinned(WRONG.into()));
        let err = client.check_token().unwrap_err();
        assert!(matches!(err, crate::client::ClientError::Transport(_)), "{err}");
        assert!(!err.to_string().contains("tok-secret"));
        std::thread::sleep(Duration::from_millis(200));
        assert_eq!(server.received.lock().unwrap().len(), 0);
    }

    #[test]
    fn a_client_with_the_right_pin_reaches_the_server() {
        use crate::client::Client;
        let server = serve_http(vec![(200, "{}")]);
        let client = Client::with_trust(&server.address, Some("tok".into()), ServerTrust::Pinned(server.fingerprint.clone()));
        client.check_token().unwrap();
        assert!(server.received_text().starts_with("GET /v1/devices/me HTTP/1.1"));
        assert!(server.received_text().to_ascii_lowercase().contains("authorization: bearer tok"));
    }
}
