//! The TLS front of the ironpet desktop app on Windows.
//!
//! The Windows host (`IronPetHost`) serves plain HTTP and WebSocket on 127.0.0.1 and has no TLS of its own. An iPhone pairs
//! over HTTPS and pins the SHA-256 of the host's certificate. The front listens on a LAN port, ends TLS with the certificate
//! and key the host wrote to its `tls` folder, and copies the decrypted bytes to and from the host's front port, the loopback port after `remote.port`. It reads
//! no HTTP, so requests, responses and WebSocket frames reach the host and come back unchanged.
//!
//! The front runs only while the desktop app runs. Stopping it, or quitting the app, closes the LAN port and every open
//! connection, so a phone cannot pair on Windows until the app is running again.

mod advertise;

pub use advertise::{computer_name, Advertisement, SERVICE_TYPE};

use std::io;
use std::net::{IpAddr, SocketAddr, TcpListener as StdListener, UdpSocket};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{ring, CryptoProvider};
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, ServerName, UnixTime};
use rustls::{ClientConfig, DigitallySignedStruct, ServerConfig, SignatureScheme};
use sha2::{Digest, Sha256};
use tokio::io::{copy_bidirectional, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::Semaphore;
use tokio::time::{sleep, timeout};
use tokio_rustls::TlsAcceptor;

/// The port the host listens on in `127.0.0.1`, `remote.port` in its `config.json`.
pub const DEFAULT_HOST_PORT: u16 = 47380;
/// The port the front listens on for phones. The host holds `DEFAULT_HOST_PORT` on loopback and `DEFAULT_HOST_PORT + 1` for the front's upstream, so phones connect two ports up.
pub const DEFAULT_FRONT_PORT: u16 = 47382;

/// Open connections the front serves at once. A connection past it is closed before the handshake.
const MAX_CONNECTIONS: usize = 256;
/// A client that has not finished the TLS handshake by then is dropped.
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
const CONNECT_TIMEOUT: Duration = Duration::from_secs(3);
/// How long `stop` waits for the runtime to end its tasks.
const STOP_TIMEOUT: Duration = Duration::from_secs(2);

const BAD_GATEWAY: &[u8] =
    b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";

/// The data folder's `tls` folder, where the host writes `cert.der` and `key.pem`. `IRONPET_ROOT` moves the data folder.
pub fn default_tls_folder() -> Option<PathBuf> {
    let root = if let Some(root) = std::env::var_os("IRONPET_ROOT") {
        PathBuf::from(root)
    } else if cfg!(windows) {
        PathBuf::from(std::env::var_os("LOCALAPPDATA")?).join("IronPet")
    } else {
        PathBuf::from(std::env::var_os("HOME")?).join(".ironpet")
    };
    Some(root.join("tls"))
}

/// The host's certificate (DER) and private key (PEM).
#[derive(Clone)]
pub struct Identity {
    pub cert_der: Vec<u8>,
    pub key_pem: Vec<u8>,
}

impl Identity {
    /// Reads `cert.der` and `key.pem` from the host's `tls` folder.
    pub fn load(tls_folder: &Path) -> io::Result<Self> {
        let read = |name: &str| {
            std::fs::read(tls_folder.join(name)).map_err(|e| {
                io::Error::new(
                    e.kind(),
                    format!("cannot read {} ({e}). Start IronPetHost once so it writes its certificate", tls_folder.join(name).display()),
                )
            })
        };
        Ok(Self { cert_der: read("cert.der")?, key_pem: read("key.pem")? })
    }

    /// The SHA-256 of the certificate as lowercase hex, which is what a pairing link carries as `f`.
    pub fn fingerprint(&self) -> String {
        fingerprint(&self.cert_der)
    }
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

pub struct FrontConfig {
    /// Where phones connect, for example `0.0.0.0:47382`.
    pub listen: SocketAddr,
    /// The host's loopback address, for example `127.0.0.1:47380`.
    pub upstream: SocketAddr,
    pub identity: Identity,
}

/// A running front. Dropping it, or calling `stop`, closes the LAN port and every open connection.
pub struct Front {
    addr: SocketAddr,
    fingerprint: String,
    runtime: Option<tokio::runtime::Runtime>,
    announcement: Option<advertise::Announcement>,
}

impl Front {
    /// Binds the LAN port and starts forwarding. Fails at once when the port is taken or the certificate and key do not match.
    pub fn start(config: FrontConfig) -> io::Result<Self> {
        let fingerprint = config.identity.fingerprint();
        let tls = server_config(&config.identity)?;
        let listener = StdListener::bind(config.listen)?;
        listener.set_nonblocking(true)?;
        let addr = listener.local_addr()?;
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("ironpet-front")
            .enable_all()
            .build()?;
        let acceptor = TlsAcceptor::from(Arc::new(tls));
        let upstream = config.upstream;
        runtime.spawn(async move {
            // The conversion needs the runtime, so it happens here and not above.
            let Ok(listener) = TcpListener::from_std(listener) else { return };
            accept_loop(listener, acceptor, upstream).await;
        });
        Ok(Self { addr, fingerprint, runtime: Some(runtime), announcement: None })
    }

    /// The address the front listens on. With port 0 in the config, this holds the port the system chose.
    pub fn local_addr(&self) -> SocketAddr {
        self.addr
    }

    /// The SHA-256 of the certificate the front presents, as lowercase hex.
    pub fn fingerprint(&self) -> &str {
        &self.fingerprint
    }

    /// Announces the front as `_ironpet._tcp` on the local network, on the port it listens on, until the front stops.
    /// Calling it again replaces the announcement.
    pub fn advertise(&mut self, advertisement: &Advertisement) -> io::Result<()> {
        self.announcement = None;
        self.announcement = Some(advertise::Announcement::start(advertisement, self.addr.port())?);
        Ok(())
    }

    /// Closes the LAN port and every open connection.
    pub fn stop(self) {}
}

impl Drop for Front {
    fn drop(&mut self) {
        self.announcement = None;
        if let Some(runtime) = self.runtime.take() {
            // Ending the runtime drops the listener and every connection task with its sockets.
            runtime.shutdown_timeout(STOP_TIMEOUT);
        }
    }
}

/// The ring provider with rustls's default suites. rustls deprecated `default_provider` for lacking post-quantum key exchange, which
/// the phone's TLS stack does not offer, so nothing is lost.
#[allow(deprecated)]
fn provider() -> Arc<CryptoProvider> {
    Arc::new(ring::default_provider())
}

fn server_config(identity: &Identity) -> io::Result<ServerConfig> {
    let invalid = |e: String| io::Error::new(io::ErrorKind::InvalidData, e);
    let key = PrivateKeyDer::from_pem_slice(&identity.key_pem)
        .map_err(|e| invalid(format!("key.pem is not a private key: {e}")))?;
    let cert = CertificateDer::from(identity.cert_der.clone());
    ServerConfig::builder_with_provider(provider())
        .with_safe_default_protocol_versions()
        .map_err(|e| invalid(e.to_string()))?
        .with_no_client_auth()
        .with_single_cert(vec![cert], key)
        .map_err(|e| invalid(format!("cert.der and key.pem do not work together: {e}")))
}

async fn accept_loop(listener: TcpListener, acceptor: TlsAcceptor, upstream: SocketAddr) {
    let permits = Arc::new(Semaphore::new(MAX_CONNECTIONS));
    loop {
        let tcp = match listener.accept().await {
            Ok((tcp, _)) => tcp,
            // A reset in the backlog or a full descriptor table. Neither ends the listener.
            Err(_) => {
                sleep(Duration::from_millis(50)).await;
                continue;
            }
        };
        let Ok(permit) = permits.clone().try_acquire_owned() else { continue };
        let acceptor = acceptor.clone();
        tokio::spawn(async move {
            let _ = serve(tcp, acceptor, upstream).await;
            drop(permit);
        });
    }
}

async fn serve(tcp: TcpStream, acceptor: TlsAcceptor, upstream: SocketAddr) -> io::Result<()> {
    let _ = tcp.set_nodelay(true);
    let mut tls = timeout(HANDSHAKE_TIMEOUT, acceptor.accept(tcp))
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "TLS handshake timed out"))??;
    let mut host = match timeout(CONNECT_TIMEOUT, TcpStream::connect(upstream)).await {
        Ok(Ok(host)) => host,
        // The host is not running. The phone treats 502 as "could not reach the Mac" and keeps its messages.
        _ => {
            let _ = tls.write_all(BAD_GATEWAY).await;
            let _ = tls.shutdown().await;
            return Ok(());
        }
    };
    let _ = host.set_nodelay(true);
    copy_bidirectional(&mut tls, &mut host).await?;
    Ok(())
}

/// Why a loopback pairing link could not become a phone link.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LinkError {
    NotALink,
    MissingCode,
}

/// Turns the pairing link the host prints (`ironpet://pair?u=http://127.0.0.1:<port>&c=<code>`) into the link a phone scans:
/// the same code, the front's LAN address and the certificate fingerprint.
pub fn phone_link(loopback_link: &str, lan_host: &str, port: u16, fingerprint: &str) -> Result<String, LinkError> {
    let link = url::Url::parse(loopback_link.trim()).map_err(|_| LinkError::NotALink)?;
    if link.scheme() != "ironpet" || link.host_str() != Some("pair") {
        return Err(LinkError::NotALink);
    }
    let code = link
        .query_pairs()
        .find(|(k, v)| k == "c" && !v.is_empty())
        .map(|(_, v)| v.into_owned())
        .ok_or(LinkError::MissingCode)?;
    let host = if lan_host.contains(':') && !lan_host.starts_with('[') { format!("[{lan_host}]") } else { lan_host.to_string() };
    let mut out = url::Url::parse("ironpet://pair").map_err(|_| LinkError::NotALink)?;
    out.query_pairs_mut()
        .append_pair("u", &format!("https://{host}:{port}"))
        .append_pair("c", &code)
        .append_pair("f", fingerprint);
    Ok(out.to_string())
}

/// The loopback address of the front's own listener on the host, from the base URL the desktop app paired with, such as
/// `http://127.0.0.1:47380`. The host serves the front on the port after `remote.port`, so this is `47381` for that URL. `None`
/// when the host is not on this machine or the next port does not exist.
pub fn front_upstream_of(base_url: &str) -> Option<SocketAddr> {
    let url = url::Url::parse(base_url).ok()?;
    // Only the host's plain loopback address has a front port after it. An `https` address is a server reached over TLS.
    if url.scheme() != "http" {
        return None;
    }
    let port = url.port_or_known_default()?.checked_add(1)?;
    let ip = match url.host()? {
        url::Host::Ipv4(ip) if ip.is_loopback() => IpAddr::V4(ip),
        url::Host::Ipv6(ip) if ip.is_loopback() => IpAddr::V6(ip),
        url::Host::Domain(d) if d.eq_ignore_ascii_case("localhost") => IpAddr::from([127, 0, 0, 1]),
        _ => return None,
    };
    Some(SocketAddr::new(ip, port))
}

/// The IPv4 address of the interface that routes to the LAN. A UDP `connect` sends nothing, it only asks the system for a route.
pub fn lan_address() -> Option<IpAddr> {
    let socket = UdpSocket::bind("0.0.0.0:0").ok()?;
    socket.connect("192.0.2.1:9").ok()?;
    let ip = socket.local_addr().ok()?.ip();
    (!ip.is_loopback() && !ip.is_unspecified()).then_some(ip)
}

/// A client config that accepts only a server whose certificate has this SHA-256, the way the iPhone app pins. The name, the
/// dates and the issuer do not matter, which is why the host can use a self-signed certificate.
pub fn pinned_client_config(fingerprint: &str) -> io::Result<ClientConfig> {
    let provider = provider();
    let verifier = Pinned { fingerprint: fingerprint.to_ascii_lowercase(), provider: provider.clone() };
    Ok(ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(verifier))
        .with_no_client_auth())
}

/// The name a client sends and checks nothing against. The pin is the check.
pub fn pinned_server_name() -> ServerName<'static> {
    ServerName::IpAddress(std::net::Ipv4Addr::LOCALHOST.into())
}

#[derive(Debug)]
struct Pinned {
    fingerprint: String,
    provider: Arc<CryptoProvider>,
}

impl ServerCertVerifier for Pinned {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        if fingerprint(end_entity.as_ref()) == self.fingerprint {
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fingerprint_is_lowercase_sha256_hex() {
        assert_eq!(fingerprint(b"abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    }

    #[test]
    fn phone_link_keeps_the_code_and_points_at_the_front() {
        let link = phone_link("ironpet://pair?u=http%3A%2F%2F127.0.0.1%3A47380&c=abc123", "192.168.1.20", 47382, "ff00").unwrap();
        let parsed = url::Url::parse(&link).unwrap();
        let get = |name: &str| parsed.query_pairs().find(|(k, _)| k == name).map(|(_, v)| v.into_owned());
        assert_eq!(get("u").as_deref(), Some("https://192.168.1.20:47382"));
        assert_eq!(get("c").as_deref(), Some("abc123"));
        assert_eq!(get("f").as_deref(), Some("ff00"));
        assert!(link.starts_with("ironpet://pair?"));
    }

    #[test]
    fn phone_link_brackets_an_ipv6_host() {
        let link = phone_link("ironpet://pair?u=x&c=k", "fe80::1", 1, "aa").unwrap();
        let u = url::Url::parse(&link).unwrap().query_pairs().find(|(k, _)| k == "u").unwrap().1.into_owned();
        assert_eq!(u, "https://[fe80::1]:1");
    }

    #[test]
    fn the_upstream_is_the_hosts_front_port_on_loopback() {
        assert_eq!(front_upstream_of("http://127.0.0.1:47380"), Some("127.0.0.1:47381".parse().unwrap()));
        assert_eq!(front_upstream_of("http://localhost:5000/"), Some("127.0.0.1:5001".parse().unwrap()));
        assert_eq!(front_upstream_of("http://[::1]:5000"), Some("[::1]:5001".parse().unwrap()));
        assert_eq!(front_upstream_of("http://192.168.1.5:47380"), None);
        assert_eq!(front_upstream_of("not a url"), None);
        assert_eq!(front_upstream_of("https://127.0.0.1:47380"), None);
    }

    #[test]
    fn there_is_no_front_port_after_the_last_port() {
        assert_eq!(front_upstream_of("http://127.0.0.1:65534"), Some("127.0.0.1:65535".parse().unwrap()));
        assert_eq!(front_upstream_of("http://127.0.0.1:65535"), None);
    }

    #[test]
    fn phone_link_rejects_other_text() {
        assert_eq!(phone_link("https://example.com", "h", 1, "aa"), Err(LinkError::NotALink));
        assert_eq!(phone_link("ironpet://pair?u=x", "h", 1, "aa"), Err(LinkError::MissingCode));
        assert_eq!(phone_link("ironpet://other?c=1", "h", 1, "aa"), Err(LinkError::NotALink));
    }
}
