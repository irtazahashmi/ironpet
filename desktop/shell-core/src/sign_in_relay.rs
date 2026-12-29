//! The desktop app's half of a browser sign-in when its server runs on another computer. The service sends the browser back to a
//! loopback address, and a browser on this computer cannot reach the server's. So the app listens on its own `127.0.0.1` port, tells the
//! server that address as `redirect`, catches the one redirect and posts it to `POST /v1/redirects/:id`. The server keeps the PKCE
//! verifier and does the token exchange, so the code the app sees is useless alone. The callback address holds that code and is never
//! logged or put into an error.

use std::io::{self, Read, Write};
use std::net::{TcpListener, TcpStream};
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

/// A bound listener that has not started waiting yet. The server gets `redirect()` before the browser page exists.
pub struct Relay {
    listener: TcpListener,
    port: u16,
}

impl Relay {
    /// Binds a free port of `127.0.0.1`, and no other address.
    pub fn bind() -> io::Result<Relay> {
        let listener = TcpListener::bind(("127.0.0.1", 0))?;
        let port = listener.local_addr()?.port();
        Ok(Relay { listener, port })
    }

    /// The address to register: `http://127.0.0.1:<port>/callback`.
    pub fn redirect(&self) -> String {
        format!("http://127.0.0.1:{}/callback", self.port)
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
            if self.listener.set_nonblocking(true).is_err() {
                return;
            }
            let deadline = Instant::now() + wait;
            while Instant::now() < deadline {
                match self.listener.accept() {
                    Ok((stream, _)) => {
                        if let Some(callback) = self.answer(stream, expected.as_deref()) {
                            deliver(callback);
                            return;
                        }
                    }
                    Err(e) if e.kind() == io::ErrorKind::WouldBlock => thread::sleep(Duration::from_millis(25)),
                    Err(_) => thread::sleep(Duration::from_millis(100)),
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
        if method != "GET" || path != "/callback" {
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
        Some(format!("http://127.0.0.1:{}{}", self.port, target))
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
}
