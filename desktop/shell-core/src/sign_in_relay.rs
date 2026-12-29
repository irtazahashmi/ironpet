//! The desktop app's half of a browser sign-in when its server runs on another computer. The service sends the browser back to a
//! loopback address, and a browser on this computer cannot reach the server's. So the app listens on its own `127.0.0.1` port, tells the
//! server that address as `redirect`, catches the one redirect and posts it to `POST /v1/redirects/:id`. The server keeps the PKCE
//! verifier and does the token exchange, so the code the app sees is useless alone. The callback address holds that code and is never
//! logged or put into an error.

use std::io::{self, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use url::Url;

/// How long the listener waits for the browser, as long as the server's relay lives.
pub const WAIT: Duration = Duration::from_secs(300);

const DONE_PAGE: &str = "<!doctype html><meta charset=utf-8><title>IronPet</title><body style=\"font-family:sans-serif;padding:3em\"><h3>You can close this tab.</h3>Return to IronPet.";
const REFUSED_PAGE: &str = "<!doctype html><meta charset=utf-8><title>IronPet</title><body style=\"font-family:sans-serif;padding:3em\"><h3>This sign-in belongs to another window.</h3>Return to IronPet and start it again.";

/// Whether a server at `base_url` needs the relay: its address is not one of this computer's loopback addresses.
pub fn should_relay(base_url: &str) -> bool {
    Url::parse(base_url).map(|url| !crate::tls::is_loopback_host(&url)).unwrap_or(false)
}

/// Which sign-in a relay belongs to, so that starting a second one (or pressing Cancel) frees the port of the first.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    ChatGpt,
    Claude,
}

static ACTIVE: Mutex<[Option<Arc<AtomicBool>>; 2]> = Mutex::new([None, None]);

fn slot(kind: Kind) -> usize {
    match kind {
        Kind::ChatGpt => 0,
        Kind::Claude => 1,
    }
}

/// Closes the listener of a relay that has been started with `spawn`.
#[derive(Clone)]
pub struct Stopper(Arc<AtomicBool>);

impl Stopper {
    pub fn stop(&self) {
        self.0.store(true, Ordering::SeqCst);
    }
}

/// Makes `stopper` the relay of `kind` that is current and stops the one before it.
pub fn replace_active(kind: Kind, stopper: &Stopper) {
    let mut active = ACTIVE.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(previous) = active[slot(kind)].replace(stopper.0.clone()) {
        previous.store(true, Ordering::SeqCst);
    }
}

/// Stops the relay of `kind` that waits, if any. Cancel calls this, so the port is free for the next try.
pub fn stop_active(kind: Kind) {
    let mut active = ACTIVE.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(previous) = active[slot(kind)].take() {
        previous.store(true, Ordering::SeqCst);
    }
}

/// The relays of a kind are one for the whole app, so the tests that start one take turns.
#[cfg(test)]
pub(crate) static TEST_TURN: Mutex<()> = Mutex::new(());

/// OpenAI's sign-in accepts one return address only, and this is it. The port and path are not ours to choose.
pub const CHATGPT_PORT: u16 = 1455;
pub const CHATGPT_PATH: &str = "/auth/callback";

/// A bound listener that has not started waiting yet. The server gets `redirect()` before the browser page exists.
pub struct Relay {
    /// `127.0.0.1` always, and `::1` when this computer can listen there too (a browser may resolve `localhost` to either).
    listeners: Vec<TcpListener>,
    port: u16,
    path: String,
    /// The host of the address the callback is posted with. It is the one the server registered.
    host: String,
    stop: Arc<AtomicBool>,
}

impl Relay {
    /// Binds a free port of `127.0.0.1`, and no other address.
    pub fn bind() -> io::Result<Relay> {
        let listener = TcpListener::bind(("127.0.0.1", 0))?;
        let port = listener.local_addr()?.port();
        Ok(Relay { listeners: vec![listener], port, path: "/callback".into(), host: "127.0.0.1".into(), stop: Arc::new(AtomicBool::new(false)) })
    }

    /// Binds `port` of `127.0.0.1` and, when it can, of `::1`, for a server that names the port and path of the return (OpenAI's
    /// `localhost:1455/auth/callback`, or the port Claude Code listens on). A busy `127.0.0.1` port is an error. `host` is the name
    /// the registered address uses, and the callback is posted with it.
    pub fn bind_on(port: u16, path: &str, host: &str) -> io::Result<Relay> {
        let mut listeners = vec![TcpListener::bind(("127.0.0.1", port))?];
        if let Ok(v6) = TcpListener::bind(("::1", port)) {
            listeners.push(v6);
        }
        Ok(Relay { listeners, port, path: path.to_string(), host: host.to_string(), stop: Arc::new(AtomicBool::new(false)) })
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    /// How many addresses are bound: 2 when `::1` could be bound too.
    pub fn bound(&self) -> usize {
        self.listeners.len()
    }

    /// Ends the wait of the relay once it is spawned: the thread returns and the listeners close.
    pub fn stopper(&self) -> Stopper {
        Stopper(self.stop.clone())
    }

    /// The address to register: `http://127.0.0.1:<port>/callback`, or with `bind_on` the host, port and path given there.
    pub fn redirect(&self) -> String {
        format!("http://{}:{}{}", self.host, self.port, self.path)
    }

    /// Waits on a thread for `GET /callback` whose `state` is the one in `authorize_url`, answers the browser a page that says to close
    /// the tab and hands the callback address to `deliver`. A request for anything else, or with another `state`, is answered and
    /// ignored, and the wait goes on. The listener closes after the first callback it accepts or after `wait`.
    pub fn spawn<F>(self, authorize_url: &str, wait: Duration, deliver: F) -> JoinHandle<()>
    where
        F: FnOnce(String) + Send + 'static,
    {
        let expected = Url::parse(authorize_url).ok().and_then(|url| {
            url.query_pairs().find(|(name, _)| name == "state").map(|(_, value)| value.into_owned())
        });
        thread::spawn(move || {
            if self.listeners.iter().any(|listener| listener.set_nonblocking(true).is_err()) {
                return;
            }
            let deadline = Instant::now() + wait;
            while Instant::now() < deadline && !self.stop.load(Ordering::SeqCst) {
                let mut idle = true;
                for listener in &self.listeners {
                    match listener.accept() {
                        Ok((stream, _)) => {
                            idle = false;
                            if let Some(callback) = self.answer(stream, expected.as_deref()) {
                                deliver(callback);
                                return;
                            }
                        }
                        Err(e) if e.kind() == io::ErrorKind::WouldBlock => {}
                        Err(_) => thread::sleep(Duration::from_millis(100)),
                    }
                }
                if idle {
                    thread::sleep(Duration::from_millis(25));
                }
            }
        })
    }

    /// Reads one request and answers it. Gives the callback address when the request is the one to relay.
    fn answer(&self, mut stream: TcpStream, expected: Option<&str>) -> Option<String> {
        stream.set_nonblocking(false).ok()?;
        stream.set_read_timeout(Some(Duration::from_secs(2))).ok()?;
        stream.set_write_timeout(Some(Duration::from_secs(2))).ok()?;
        let mut buffer = [0u8; 8192];
        let mut filled = 0;
        while filled < buffer.len() && !buffer[..filled].windows(2).any(|pair| pair == b"\r\n") {
            match stream.read(&mut buffer[filled..]) {
                Ok(0) | Err(_) => break,
                Ok(n) => filled += n,
            }
        }
        let text = String::from_utf8_lossy(&buffer[..filled]);
        let line = text.split("\r\n").next().unwrap_or("");
        let mut parts = line.split(' ');
        let (method, target) = (parts.next().unwrap_or(""), parts.next().unwrap_or(""));
        let path = target.split('?').next().unwrap_or("");
        if method != "GET" || path != self.path {
            reply(&mut stream, "404 Not Found", "");
            return None;
        }
        // An authorize URL without a `state` has nothing to check a callback against, so no callback is accepted.
        let query = target.split_once('?').map(|(_, query)| query).unwrap_or("");
        let state = url::form_urlencoded::parse(query.as_bytes()).find(|(name, _)| name == "state").map(|(_, value)| value.into_owned());
        if expected.is_none() || state.as_deref() != expected {
            reply(&mut stream, "400 Bad Request", REFUSED_PAGE);
            return None;
        }
        reply(&mut stream, "200 OK", DONE_PAGE);
        Some(format!("http://{}:{}{}", self.host, self.port, target))
    }
}

fn reply(stream: &mut TcpStream, status: &str, body: &str) {
    let head = format!("HTTP/1.1 {status}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len());
    let _ = stream.write_all(head.as_bytes());
    let _ = stream.write_all(body.as_bytes());
    let _ = stream.flush();
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;

    fn get(port: u16, request: &str) -> String {
        let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        stream.write_all(format!("{request}\r\nHost: 127.0.0.1\r\n\r\n").as_bytes()).unwrap();
        let mut answer = String::new();
        let _ = stream.read_to_string(&mut answer);
        answer
    }

    #[test]
    fn an_authorize_url_without_state_accepts_no_callback() {
        let relay = Relay::bind().unwrap();
        let port = relay.port;
        let (sent, got) = mpsc::channel();
        let handle = relay.spawn("https://auth.example.com/authorize?client_id=c", Duration::from_millis(400), move |callback| {
            let _ = sent.send(callback);
        });
        assert!(get(port, "GET /callback?code=c HTTP/1.1").starts_with("HTTP/1.1 400"));
        handle.join().unwrap();
        assert!(got.try_recv().is_err());
    }

    #[test]
    fn only_a_loopback_server_skips_the_relay() {
        assert!(!should_relay("http://127.0.0.1:7777"));
        assert!(!should_relay("http://localhost:7777"));
        assert!(!should_relay("https://[::1]:7777"));
        assert!(should_relay("https://192.168.1.20:7777"));
        assert!(should_relay("https://studio.example.com"));
        assert!(!should_relay("not an address"));
    }

    #[test]
    fn the_redirect_is_a_loopback_callback_on_a_free_port() {
        let relay = Relay::bind().unwrap();
        let redirect = Url::parse(&relay.redirect()).unwrap();
        assert_eq!((redirect.scheme(), redirect.host_str(), redirect.path()), ("http", Some("127.0.0.1"), "/callback"));
        assert!(redirect.port().unwrap() >= 1024);
        assert!(redirect.query().is_none());
    }

    #[test]
    fn a_callback_with_another_state_is_refused_and_the_right_one_is_still_taken() {
        let relay = Relay::bind().unwrap();
        let port = relay.port;
        let (sent, received) = mpsc::channel();
        let handle = relay.spawn("https://auth.example.com/authorize?client_id=c&state=right", Duration::from_secs(10), move |callback| {
            sent.send(callback).unwrap();
        });
        let other_page = get(port, "GET /other?state=right HTTP/1.1");
        assert!(other_page.starts_with("HTTP/1.1 404"), "{other_page}");
        let post = get(port, "POST /callback?code=x&state=right HTTP/1.1");
        assert!(post.starts_with("HTTP/1.1 404"), "{post}");
        let wrong = get(port, "GET /callback?code=the-code&state=wrong HTTP/1.1");
        assert!(wrong.starts_with("HTTP/1.1 400") && wrong.contains("belongs to another window"), "{wrong}");
        let none = get(port, "GET /callback?code=the-code HTTP/1.1");
        assert!(none.starts_with("HTTP/1.1 400"), "{none}");
        assert!(received.try_recv().is_err(), "a refused callback is not posted");

        let right = get(port, "GET /callback?code=the-code&state=right HTTP/1.1");
        assert!(right.starts_with("HTTP/1.1 200") && right.contains("You can close this tab"), "{right}");
        assert_eq!(
            received.recv_timeout(Duration::from_secs(5)).unwrap(),
            format!("http://127.0.0.1:{port}/callback?code=the-code&state=right")
        );
        // The thread ends, and the listener with it, after the first accepted callback.
        handle.join().unwrap();
    }

    #[test]
    fn the_listener_closes_when_nobody_comes() {
        let relay = Relay::bind().unwrap();
        let (sent, received) = mpsc::channel();
        let handle = relay.spawn("https://auth.example.com/authorize?state=s", Duration::from_millis(150), move |callback| {
            sent.send(callback).unwrap();
        });
        handle.join().unwrap();
        assert!(received.try_recv().is_err());
    }

    fn free_port() -> u16 {
        TcpListener::bind(("127.0.0.1", 0)).unwrap().local_addr().unwrap().port()
    }

    #[test]
    fn a_relay_on_a_named_port_and_path_refuses_a_wrong_state_and_delivers_the_right_one() {
        let port = free_port();
        let relay = Relay::bind_on(port, CHATGPT_PATH, "localhost").unwrap();
        assert_eq!(relay.redirect(), format!("http://localhost:{port}/auth/callback"));
        let (sent, received) = mpsc::channel();
        let handle = relay.spawn(&format!("https://auth.example.com/authorize?client_id=c&state=right&redirect_uri=x"), Duration::from_secs(10), move |callback| {
            sent.send(callback).unwrap();
        });
        let other = get(port, "GET /callback?code=the-code&state=right HTTP/1.1");
        assert!(other.starts_with("HTTP/1.1 404"), "the default path is not this relay's: {other}");
        let wrong = get(port, "GET /auth/callback?code=the-code&state=wrong HTTP/1.1");
        assert!(wrong.starts_with("HTTP/1.1 400"), "{wrong}");
        assert!(received.try_recv().is_err(), "a refused callback is not posted");
        let right = get(port, "GET /auth/callback?code=the-code&state=right HTTP/1.1");
        assert!(right.starts_with("HTTP/1.1 200"), "{right}");
        // The callback is posted with the host the server registered, so the server's check of scheme, host, port and path holds.
        assert_eq!(received.recv_timeout(Duration::from_secs(5)).unwrap(), format!("http://localhost:{port}/auth/callback?code=the-code&state=right"));
        handle.join().unwrap();
    }

    #[test]
    fn a_relay_also_listens_on_the_ipv6_loopback_when_this_computer_can() {
        let port = free_port();
        let relay = Relay::bind_on(port, "/callback", "localhost").unwrap();
        if relay.bound() < 2 {
            return;
        }
        let (sent, received) = mpsc::channel();
        let handle = relay.spawn("https://auth.example.com/authorize?state=s", Duration::from_secs(10), move |callback| {
            sent.send(callback).unwrap();
        });
        let mut stream = TcpStream::connect(("::1", port)).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        stream.write_all(b"GET /callback?code=c&state=s HTTP/1.1\r\nHost: localhost\r\n\r\n").unwrap();
        let mut page = String::new();
        let _ = stream.read_to_string(&mut page);
        assert!(page.starts_with("HTTP/1.1 200"), "{page}");
        assert_eq!(received.recv_timeout(Duration::from_secs(5)).unwrap(), format!("http://localhost:{port}/callback?code=c&state=s"));
        handle.join().unwrap();
    }

    #[test]
    fn a_busy_port_is_an_error_and_a_stopped_relay_frees_it() {
        let port = free_port();
        let holder = TcpListener::bind(("127.0.0.1", port)).unwrap();
        assert!(Relay::bind_on(port, "/callback", "localhost").is_err(), "a port in use is no relay");
        drop(holder);
        let relay = Relay::bind_on(port, "/callback", "localhost").unwrap();
        let stopper = relay.stopper();
        let handle = relay.spawn("https://auth.example.com/authorize?state=s", Duration::from_secs(60), |_| panic!("nothing was delivered"));
        stopper.stop();
        handle.join().unwrap();
        assert!(Relay::bind_on(port, "/callback", "localhost").is_ok(), "the thread ended, so the port is free again");
    }

    #[test]
    fn the_next_relay_of_a_kind_and_cancel_stop_the_one_before() {
        let _turn = TEST_TURN.lock().unwrap_or_else(|e| e.into_inner());
        let (first, second) = (Relay::bind().unwrap(), Relay::bind().unwrap());
        let (a, b) = (first.stopper(), second.stopper());
        replace_active(Kind::Claude, &a);
        replace_active(Kind::Claude, &b);
        assert!(a.0.load(Ordering::SeqCst), "the earlier relay of that kind stops");
        assert!(!b.0.load(Ordering::SeqCst));
        stop_active(Kind::Claude);
        assert!(b.0.load(Ordering::SeqCst), "Cancel stops the current one");
        let c = Relay::bind().unwrap().stopper();
        replace_active(Kind::ChatGpt, &c);
        stop_active(Kind::Claude);
        assert!(!c.0.load(Ordering::SeqCst), "another kind is not touched");
        stop_active(Kind::ChatGpt);
    }
}
