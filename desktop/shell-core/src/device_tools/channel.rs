//! The tool channel's socket. One thread opens `GET /v1/phone-tools` with the pairing's own trust (so the certificate pin is checked
//! before the token is sent), reads frames with a short timeout, writes the answers of the worker threads, closes a link that got
//! no frame for 60 s, and reconnects after 1, 2, 5, 15 and 30 s. The channel never accepts a connection. The socket and the clock
//! are traits, so a test drives the whole loop with fakes.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::{channel, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use super::host::{Answer, Handler};
use super::wire::{self, Request};

/// A link that gets no frame (a ping included) for this long is dead.
pub const SILENCE: Duration = Duration::from_secs(60);
/// The waits before each next try. The last repeats.
pub const WAITS: [Duration; 5] = [Duration::from_secs(1), Duration::from_secs(2), Duration::from_secs(5), Duration::from_secs(15), Duration::from_secs(30)];
/// A link that stayed up this long starts the waits over.
pub const STABLE: Duration = Duration::from_secs(30);
/// The wait after the server closed the channel with 4001, because another connection of this device took it.
pub const TAKEOVER_WAIT: Duration = Duration::from_secs(60);
/// Calls that run at once. A call past this gets an error frame at once.
pub const MAX_CALLS: usize = 16;
/// How long one read waits before the thread looks at its queue.
pub const POLL: Duration = Duration::from_millis(40);
/// The close code of a channel that another channel of the same device replaced.
pub const REPLACED: u16 = 4001;

/// What one read of the socket gave.
#[derive(Debug, PartialEq, Eq)]
pub enum Recv {
    Text(String),
    /// A control frame (ping, pong): the link is alive.
    Activity,
    /// Nothing arrived within the timeout.
    Idle,
    Closed(Option<u16>),
    Broken,
}

pub trait Transport: Send {
    /// Sends one message, split into frames of at most 16 KiB.
    fn send(&mut self, text: &str) -> std::io::Result<()>;
    fn recv(&mut self, timeout: Duration) -> Recv;
    fn close(&mut self);
}

#[derive(Debug, PartialEq, Eq)]
pub enum ConnectError {
    /// The server refused the token (401 or 403 on the upgrade).
    Unauthorized,
    Failed(String),
}

pub trait Connector: Send + Sync {
    fn connect(&self) -> Result<Box<dyn Transport>, ConnectError>;
}

pub trait Clock: Send + Sync {
    /// Time since an arbitrary start.
    fn now(&self) -> Duration;
    /// Waits `wait`, or less when `stop` is set.
    fn sleep(&self, wait: Duration, stop: &AtomicBool);
}

pub struct SystemClock(std::time::Instant);

impl Default for SystemClock {
    fn default() -> Self {
        Self(std::time::Instant::now())
    }
}

impl Clock for SystemClock {
    fn now(&self) -> Duration {
        self.0.elapsed()
    }

    fn sleep(&self, wait: Duration, stop: &AtomicBool) {
        let end = std::time::Instant::now() + wait;
        while !stop.load(Ordering::SeqCst) {
            let left = end.saturating_duration_since(std::time::Instant::now());
            if left.is_zero() {
                return;
            }
            thread::sleep(left.min(Duration::from_millis(100)));
        }
    }
}

/// What the page shows about the channel.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Status {
    Connecting,
    Connected,
    /// The last try failed. The text is for the person.
    Down(String),
    /// The server closed the channel with 4001: another connection of this device took it.
    Replaced,
    /// The server no longer knows the token.
    Unauthorized,
    Stopped,
}

/// The reconnect waits as a state: the next wait after each failure.
#[derive(Debug, Default)]
pub struct Backoff {
    step: usize,
}

impl Backoff {
    /// The wait before the next try, after a link that was up for `lasted` (zero when it never opened).
    pub fn next(&mut self, lasted: Duration) -> Duration {
        if lasted >= STABLE {
            self.step = 0;
        }
        let wait = WAITS[self.step.min(WAITS.len() - 1)];
        self.step += 1;
        wait
    }
}

#[derive(Debug, PartialEq, Eq)]
enum End {
    Stopped,
    Closed(Option<u16>),
    Silent,
    Broken,
}

/// Runs the channel until `stop` is set or the server refuses the token. Reports each change of state to `status`.
pub fn run(connector: &dyn Connector, handler: Arc<dyn Handler>, clock: &dyn Clock, stop: &AtomicBool, status: &dyn Fn(Status)) {
    let mut backoff = Backoff::default();
    status(Status::Connecting);
    while !stop.load(Ordering::SeqCst) {
        let mut wait = None;
        let opened = clock.now();
        match connector.connect() {
            Err(ConnectError::Unauthorized) => {
                status(Status::Unauthorized);
                return;
            }
            Err(ConnectError::Failed(message)) => status(Status::Down(message)),
            Ok(mut transport) => {
                status(Status::Connected);
                let end = serve(transport.as_mut(), &handler, clock, stop);
                transport.close();
                match end {
                    End::Stopped => break,
                    End::Closed(Some(REPLACED)) => {
                        status(Status::Replaced);
                        wait = Some(TAKEOVER_WAIT);
                    }
                    End::Closed(_) => status(Status::Down("The server closed the connection.".into())),
                    End::Silent => status(Status::Down("The server went quiet.".into())),
                    End::Broken => status(Status::Down("The connection broke.".into())),
                }
            }
        }
        let lasted = clock.now().saturating_sub(opened);
        let next = backoff.next(if lasted >= STABLE { lasted } else { Duration::ZERO });
        clock.sleep(wait.map_or(next, |w| w.max(next)), stop);
    }
    status(Status::Stopped);
}

/// What a worker hands back to the socket thread.
struct Outgoing(String);

fn serve(transport: &mut dyn Transport, handler: &Arc<dyn Handler>, clock: &dyn Clock, stop: &AtomicBool) -> End {
    let (answers_tx, answers_rx): (Sender<Outgoing>, Receiver<Outgoing>) = channel();
    let live = Arc::new(AtomicUsize::new(0));
    // A call the server cancelled: its answer is dropped.
    let cancelled: Arc<Mutex<HashMap<String, bool>>> = Arc::new(Mutex::new(HashMap::new()));
    let mut last = clock.now();
    loop {
        if stop.load(Ordering::SeqCst) {
            return End::Stopped;
        }
        while let Ok(Outgoing(text)) = answers_rx.try_recv() {
            if transport.send(&text).is_err() {
                return End::Broken;
            }
        }
        match transport.recv(POLL) {
            Recv::Text(text) => {
                last = clock.now();
                let Some(request) = wire::parse_request(&text) else { continue };
                match request {
                    Request::List { id } => {
                        let frame = wire::list_result(&id, &handler.list());
                        if transport.send(&frame).is_err() {
                            return End::Broken;
                        }
                    }
                    Request::Cancel { id } => {
                        if let Some(flag) = cancelled.lock().unwrap_or_else(|e| e.into_inner()).get_mut(&id) {
                            *flag = true;
                        }
                    }
                    Request::Call { id, name, arguments, agent, .. } => {
                        if live.fetch_add(1, Ordering::SeqCst) >= MAX_CALLS {
                            live.fetch_sub(1, Ordering::SeqCst);
                            let frame = wire::error_frame(&id, "busy", &format!("this computer is running {MAX_CALLS} calls already; try again in a moment"));
                            if transport.send(&frame).is_err() {
                                return End::Broken;
                            }
                            continue;
                        }
                        cancelled.lock().unwrap_or_else(|e| e.into_inner()).insert(id.clone(), false);
                        let (handler, tx, live, cancelled) = (handler.clone(), answers_tx.clone(), live.clone(), cancelled.clone());
                        thread::spawn(move || {
                            let answer = handler.call(&name, &arguments, agent.as_deref());
                            let dropped = cancelled.lock().unwrap_or_else(|e| e.into_inner()).remove(&id).unwrap_or(false);
                            live.fetch_sub(1, Ordering::SeqCst);
                            if dropped {
                                return;
                            }
                            let frame = match answer {
                                Answer::Result { text, is_error } => wire::call_result(&id, &text, is_error),
                                Answer::Blocks { content, is_error } => wire::call_result_blocks(&id, &content, is_error),
                                Answer::Unknown(message) => wire::error_frame(&id, "unknown_tool", &message),
                            };
                            // The link may be gone by now. The answer then has nowhere to go, and the command keeps running.
                            let _ = tx.send(Outgoing(frame));
                        });
                    }
                }
            }
            Recv::Activity => last = clock.now(),
            Recv::Idle => {}
            Recv::Closed(code) => return End::Closed(code),
            Recv::Broken => return End::Broken,
        }
        if clock.now().saturating_sub(last) >= SILENCE {
            return End::Silent;
        }
    }
}

// MARK: The real socket

pub mod real {
    use std::io::ErrorKind;

    use tungstenite::client::IntoClientRequest;
    use tungstenite::protocol::frame::coding::{Data, OpCode};
    use tungstenite::protocol::frame::Frame;
    use tungstenite::protocol::WebSocketConfig;
    use tungstenite::Message;

    use super::*;
    use crate::events::{open_socket_with_config, socket_url, OpenError};
    use crate::tls::{ServerTrust, Stream};

    const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);

    pub struct SocketConnector {
        pub base_url: String,
        pub trust: ServerTrust,
        pub token: String,
    }

    impl Connector for SocketConnector {
        fn connect(&self) -> Result<Box<dyn Transport>, ConnectError> {
            let url = socket_url(&self.base_url, None).replace("/v1/events", "/v1/phone-tools");
            let mut request = url.into_client_request().map_err(|e| ConnectError::Failed(e.to_string()))?;
            request.headers_mut().insert(
                "Authorization",
                format!("Bearer {}", self.token).parse().map_err(|_| ConnectError::Failed("The pairing token is not valid.".into()))?,
            );
            let config = WebSocketConfig { max_message_size: Some(wire::MAX_MESSAGE_BYTES), max_frame_size: Some(wire::MAX_MESSAGE_BYTES), ..WebSocketConfig::default() };
            let socket = open_socket_with_config(request, &self.trust, CONNECT_TIMEOUT, Some(config)).map_err(|e| match e {
                OpenError::Connect(e) => ConnectError::Failed(format!("Cannot reach the server: {e}")),
                OpenError::Upgrade(tungstenite::Error::Http(response)) if matches!(response.status().as_u16(), 401 | 403) => ConnectError::Unauthorized,
                OpenError::Upgrade(other) => ConnectError::Failed(format!("Cannot open the tool channel: {other}")),
            })?;
            Ok(Box::new(SocketTransport { socket, timeout: None }))
        }
    }

    pub struct SocketTransport {
        socket: tungstenite::WebSocket<Stream>,
        timeout: Option<Duration>,
    }

    impl Transport for SocketTransport {
        fn send(&mut self, text: &str) -> std::io::Result<()> {
            let _ = self.socket.get_ref().set_write_timeout(Some(CONNECT_TIMEOUT));
            let parts = wire::fragments(text);
            let last = parts.len() - 1;
            for (index, part) in parts.into_iter().enumerate() {
                let opcode = if index == 0 { OpCode::Data(Data::Text) } else { OpCode::Data(Data::Continue) };
                let frame = Frame::message(part.to_vec(), opcode, index == last);
                self.socket.write(Message::Frame(frame)).map_err(std::io::Error::other)?;
            }
            self.socket.flush().map_err(std::io::Error::other)
        }

        fn recv(&mut self, timeout: Duration) -> Recv {
            if self.timeout != Some(timeout) {
                let _ = self.socket.get_ref().set_read_timeout(Some(timeout));
                self.timeout = Some(timeout);
            }
            match self.socket.read() {
                Ok(Message::Text(text)) => Recv::Text(text.to_string()),
                Ok(Message::Close(frame)) => Recv::Closed(frame.map(|f| u16::from(f.code))),
                Ok(Message::Binary(_)) => Recv::Activity,
                Ok(_) => Recv::Activity,
                Err(tungstenite::Error::Io(e)) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => Recv::Idle,
                Err(tungstenite::Error::ConnectionClosed | tungstenite::Error::AlreadyClosed) => Recv::Closed(None),
                Err(_) => Recv::Broken,
            }
        }

        fn close(&mut self) {
            let _ = self.socket.close(None);
            let _ = self.socket.flush();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Map, Value};
    use std::collections::VecDeque;

    /// A clock that moves only when the fake transport is read or the loop sleeps.
    type Try = (Vec<Script>, Duration);

    #[derive(Default)]
    struct FakeClock {
        now: Mutex<Duration>,
        sleeps: Mutex<Vec<Duration>>,
        /// Sets `stop` after this many sleeps.
        stop_after: Mutex<Option<(usize, Arc<AtomicBool>)>>,
    }

    impl FakeClock {
        fn advance(&self, by: Duration) {
            *self.now.lock().unwrap() += by;
        }
    }

    impl Clock for Arc<FakeClock> {
        fn now(&self) -> Duration {
            *self.now.lock().unwrap()
        }

        fn sleep(&self, wait: Duration, _stop: &AtomicBool) {
            let mut sleeps = self.sleeps.lock().unwrap();
            sleeps.push(wait);
            *self.now.lock().unwrap() += wait;
            if let Some((count, flag)) = &*self.stop_after.lock().unwrap() {
                if sleeps.len() >= *count {
                    flag.store(true, Ordering::SeqCst);
                }
            }
        }
    }

    enum Script {
        Frame(String),
        Ping,
        Close(Option<u16>),
    }

    struct FakeTransport {
        clock: Arc<FakeClock>,
        script: VecDeque<Script>,
        sent: Arc<Mutex<Vec<String>>>,
        /// Time that passes at each idle read.
        tick: Duration,
    }

    impl Transport for FakeTransport {
        fn send(&mut self, text: &str) -> std::io::Result<()> {
            self.sent.lock().unwrap().push(text.to_string());
            Ok(())
        }

        fn recv(&mut self, _timeout: Duration) -> Recv {
            match self.script.pop_front() {
                Some(Script::Frame(text)) => Recv::Text(text),
                Some(Script::Ping) => Recv::Activity,
                Some(Script::Close(code)) => Recv::Closed(code),
                None => {
                    self.clock.advance(self.tick);
                    if self.tick.is_zero() {
                        // A test of real worker threads: let them run.
                        thread::sleep(Duration::from_millis(1));
                    }
                    Recv::Idle
                }
            }
        }

        fn close(&mut self) {}
    }

    struct FakeConnector {
        clock: Arc<FakeClock>,
        /// One entry per try: a script, or None for a failed connect.
        tries: Mutex<VecDeque<Option<Try>>>,
        sent: Arc<Mutex<Vec<String>>>,
        unauthorized: bool,
    }

    impl Connector for FakeConnector {
        fn connect(&self) -> Result<Box<dyn Transport>, ConnectError> {
            if self.unauthorized {
                return Err(ConnectError::Unauthorized);
            }
            match self.tries.lock().unwrap().pop_front().flatten() {
                Some((script, tick)) => Ok(Box::new(FakeTransport { clock: self.clock.clone(), script: script.into(), sent: self.sent.clone(), tick })),
                None => Err(ConnectError::Failed("down".into())),
            }
        }
    }

    struct FakeHandler;

    impl Handler for FakeHandler {
        fn owns(&self, name: &str) -> bool {
            name != "nope"
        }

        fn list(&self) -> Vec<Value> {
            vec![json!({"name": "files_list"})]
        }

        fn call(&self, name: &str, arguments: &Map<String, Value>, agent: Option<&str>) -> Answer {
            if name == "slow" {
                thread::sleep(Duration::from_millis(300));
            }
            if name == "nope" {
                return Answer::Unknown("no such tool".into());
            }
            if name == "blocks" {
                return Answer::Blocks {
                    content: vec![json!({"type": "text", "text": "seen"}), json!({"type": "image", "data": "AA==", "mimeType": "image/png"}), json!({"type": "audio"})],
                    is_error: false,
                };
            }
            Answer::Result { text: format!("{name} {} by {}", arguments.len(), agent.unwrap_or("-")), is_error: false }
        }
    }

    fn harness(tries: Vec<Option<(Vec<Script>, Duration)>>) -> (Arc<FakeClock>, FakeConnector, Arc<AtomicBool>) {
        let clock = Arc::new(FakeClock::default());
        let stop = Arc::new(AtomicBool::new(false));
        let connector = FakeConnector { clock: clock.clone(), tries: Mutex::new(tries.into()), sent: Arc::new(Mutex::new(Vec::new())), unauthorized: false };
        (clock, connector, stop)
    }

    fn statuses(connector: &FakeConnector, clock: &Arc<FakeClock>, stop: &Arc<AtomicBool>) -> Vec<Status> {
        let seen = Mutex::new(Vec::new());
        run(connector, Arc::new(FakeHandler), clock, stop, &|s| seen.lock().unwrap().push(s));
        seen.into_inner().unwrap()
    }

    #[test]
    fn the_waits_are_1_2_5_15_30_and_30_again_and_start_over_after_a_stable_link() {
        let mut backoff = Backoff::default();
        let waits: Vec<u64> = (0..7).map(|_| backoff.next(Duration::ZERO).as_secs()).collect();
        assert_eq!(waits, [1, 2, 5, 15, 30, 30, 30]);
        assert_eq!(backoff.next(Duration::from_secs(29)).as_secs(), 30);
        assert_eq!(backoff.next(Duration::from_secs(30)).as_secs(), 1);
        assert_eq!(backoff.next(Duration::ZERO).as_secs(), 2);
    }

    #[test]
    fn the_channel_retries_a_failing_connect_after_1_2_5_15_30_and_30_seconds() {
        let (clock, connector, stop) = harness((0..6).map(|_| None).collect());
        *clock.stop_after.lock().unwrap() = Some((6, stop.clone()));
        let seen = statuses(&connector, &clock, &stop);
        let waits: Vec<u64> = clock.sleeps.lock().unwrap().iter().map(|d| d.as_secs()).collect();
        assert_eq!(waits, [1, 2, 5, 15, 30, 30]);
        assert_eq!(seen.last(), Some(&Status::Stopped));
    }

    #[test]
    fn links_that_close_at_once_get_the_growing_waits_too() {
        let tries = (0..4).map(|_| Some((vec![Script::Close(None)], Duration::from_secs(1)))).collect();
        let (clock, connector, stop) = harness(tries);
        *clock.stop_after.lock().unwrap() = Some((4, stop.clone()));
        statuses(&connector, &clock, &stop);
        let waits: Vec<u64> = clock.sleeps.lock().unwrap().iter().map(|d| d.as_secs()).collect();
        assert_eq!(waits, [1, 2, 5, 15]);
    }

    #[test]
    fn a_link_with_no_frame_for_60_seconds_is_closed_and_reopened() {
        let (clock, connector, stop) = harness(vec![Some((vec![], Duration::from_secs(1))), Some((vec![], Duration::from_secs(1)))]);
        *clock.stop_after.lock().unwrap() = Some((2, stop.clone()));
        let seen = statuses(&connector, &clock, &stop);
        assert_eq!(seen.iter().filter(|s| **s == Status::Connected).count(), 2);
        assert_eq!(seen.iter().filter(|s| **s == Status::Down("The server went quiet.".into())).count(), 2);
        // Each link was open for the 60 s of quiet, so the wait after it starts over at 1 s.
        let waits: Vec<u64> = clock.sleeps.lock().unwrap().iter().map(|d| d.as_secs()).collect();
        assert_eq!(waits, [1, 1]);
        assert!(*clock.now.lock().unwrap() >= Duration::from_secs(122));
    }

    #[test]
    fn a_ping_counts_as_a_frame_and_keeps_the_link_open() {
        // 50 s of quiet, a ping, 50 s of quiet: still open. Then 60 s: closed.
        let script: Vec<Script> = vec![Script::Ping];
        let (clock, connector, stop) = harness(vec![Some((script, Duration::from_secs(10))), None]);
        *clock.stop_after.lock().unwrap() = Some((1, stop.clone()));
        let seen = statuses(&connector, &clock, &stop);
        // The link lasted the ping plus 60 s of ticks of 10 s.
        assert!(*clock.now.lock().unwrap() >= Duration::from_secs(60));
        assert!(seen.contains(&Status::Down("The server went quiet.".into())));
    }

    #[test]
    fn a_link_that_stayed_up_30_seconds_starts_the_waits_over() {
        // First link lasts 60 s (silent), second fails at once, third fails at once: waits 1 (reset), 2, ...
        let (clock, connector, stop) = harness(vec![Some((vec![], Duration::from_secs(1))), None, None]);
        *clock.stop_after.lock().unwrap() = Some((3, stop.clone()));
        statuses(&connector, &clock, &stop);
        let waits: Vec<u64> = clock.sleeps.lock().unwrap().iter().map(|d| d.as_secs()).collect();
        assert_eq!(waits, [1, 2, 5]);
    }

    #[test]
    fn the_token_being_refused_ends_the_channel_without_a_retry() {
        let (clock, mut connector, stop) = harness(vec![]);
        connector.unauthorized = true;
        let seen = statuses(&connector, &clock, &stop);
        assert_eq!(seen, [Status::Connecting, Status::Unauthorized]);
        assert!(clock.sleeps.lock().unwrap().is_empty());
    }

    #[test]
    fn a_close_with_4001_says_another_connection_took_the_channel_and_waits_longer() {
        let (clock, connector, stop) = harness(vec![Some((vec![Script::Close(Some(4001))], Duration::from_secs(1)))]);
        *clock.stop_after.lock().unwrap() = Some((1, stop.clone()));
        let seen = statuses(&connector, &clock, &stop);
        assert!(seen.contains(&Status::Replaced));
        assert_eq!(clock.sleeps.lock().unwrap()[0], TAKEOVER_WAIT);
    }

    fn frame(value: Value) -> Script {
        Script::Frame(value.to_string())
    }

    /// Runs `script` on one link and returns what the channel sent. The stop flag is set by the test after `settle`.
    fn exchange(script: Vec<Script>, settle: Duration) -> Vec<Value> {
        let (clock, connector, stop) = harness(vec![Some((script, Duration::ZERO))]);
        let sent = connector.sent.clone();
        let stopper = stop.clone();
        let timer = thread::spawn(move || {
            thread::sleep(settle);
            stopper.store(true, Ordering::SeqCst);
        });
        statuses(&connector, &clock, &stop);
        timer.join().unwrap();
        let frames = sent.lock().unwrap().iter().map(|s| serde_json::from_str(s).unwrap()).collect();
        frames
    }

    #[test]
    fn it_answers_a_list_and_a_call_and_an_unknown_tool() {
        let frames = exchange(
            vec![
                frame(json!({"kind": "tools.list", "id": "1"})),
                frame(json!({"kind": "tools.call", "id": "2", "name": "files_list", "arguments": {"path": "/"}, "agent": "claude"})),
                frame(json!({"kind": "tools.call", "id": "3", "name": "nope", "arguments": {}})),
                Script::Frame("not json".into()),
            ],
            Duration::from_millis(400),
        );
        let by_id = |id: &str| frames.iter().find(|f| f["id"] == id).unwrap_or_else(|| panic!("no answer to {id}: {frames:?}"));
        assert_eq!(by_id("1")["kind"], "tools.list.result");
        assert_eq!(by_id("1")["tools"][0]["name"], "files_list");
        assert_eq!(by_id("2")["result"]["content"][0]["text"], "files_list 1 by claude");
        assert_eq!((by_id("3")["kind"].as_str(), by_id("3")["code"].as_str()), (Some("error"), Some("unknown_tool")));
        assert_eq!(frames.len(), 3);
    }

    #[test]
    fn a_call_that_answers_blocks_goes_out_as_one_result_with_the_blocks_checked() {
        let frames = exchange(vec![frame(json!({"kind": "tools.call", "id": "b", "name": "blocks", "arguments": {}}))], Duration::from_millis(300));
        assert_eq!(frames.len(), 1);
        let content = frames[0]["result"]["content"].as_array().unwrap();
        assert_eq!(content[0], json!({"type": "text", "text": "seen"}));
        assert_eq!(content[1], json!({"type": "image", "data": "AA==", "mimeType": "image/png"}));
        assert_eq!(content[2]["text"], "[a audio block was left out]");
    }

    #[test]
    fn a_cancelled_call_gets_no_answer_and_a_slow_call_does_not_hold_up_the_next() {
        let frames = exchange(
            vec![
                frame(json!({"kind": "tools.call", "id": "slow1", "name": "slow", "arguments": {}})),
                frame(json!({"kind": "tools.call", "id": "fast", "name": "quick", "arguments": {}})),
                frame(json!({"kind": "tools.cancel", "id": "slow1"})),
            ],
            Duration::from_millis(700),
        );
        let ids: Vec<&str> = frames.iter().map(|f| f["id"].as_str().unwrap()).collect();
        assert_eq!(ids, ["fast"], "{frames:?}");
    }

    #[test]
    fn a_call_past_16_at_once_is_answered_busy() {
        let mut script: Vec<Script> = (0..17).map(|n| frame(json!({"kind": "tools.call", "id": format!("c{n}"), "name": "slow", "arguments": {}}))).collect();
        script.push(Script::Ping);
        let frames = exchange(script, Duration::from_millis(800));
        let busy: Vec<&Value> = frames.iter().filter(|f| f["kind"] == "error").collect();
        assert_eq!(busy.len(), 1, "{frames:?}");
        assert_eq!(busy[0]["code"], "busy");
        assert_eq!(frames.iter().filter(|f| f["kind"] == "tools.call.result").count(), 16);
    }
}
