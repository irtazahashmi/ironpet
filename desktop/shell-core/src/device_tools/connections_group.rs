//! The tools of the connections on this computer. With "Connections on this computer" on, a supervisor thread starts every enabled
//! local-command MCP server of `local_servers` while the channel is up, and the server's agents list and call their tools as
//! `<server slug>_<tool>` (the server adds `<device>__`).
//!
//! - `list` answers from what is ready. It never waits for a child, since the server gives a device 4 seconds to list. A server that
//!   is still starting, or is down, has no tools in the list.
//! - The switch is read from its file on every list and every call, and in a short loop. Turning it off, unpairing, switching servers
//!   and quitting stop every server with its child processes. A start that finishes after that is stopped again (the generation).
//! - A call goes to the child's original tool name with the arguments as they came. Its content blocks and `isError` come back. A
//!   child that stopped answers an error with the end of its stderr. A later call asks for a start in the background, at most once in `restart_after`, and answers at once.
//! - The log has a row per call with the tool `<slug>_<tool>` and the server's name, and never the arguments or the result.
//! - Names are cleaned, unique and at most 38 characters (`client_names`). At most 100 tools are listed in all.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};

use super::groups::Group;
use super::host::{Answer, Context, Handler, TOOL_NAMES};
use super::local_servers::{LocalServer, LocalStore};
use super::log::{Log, Row};
use super::mcp_stdio::{self, McpClient, McpError, McpTool, CALL_TIMEOUT, INIT_TIMEOUT};
use super::notify::NOTIFY;
use super::switch::SwitchStore;
use crate::secret::StoreError;
#[cfg(test)]
use crate::secret::{FileReason, FileStore};
use super::text;

/// The longest name of a tool this computer offers. The server's `<device>__` prefix is at most 24 characters and the whole name 64.
pub const MAX_NAME: usize = 38;
/// The most tools listed in all.
pub const MAX_TOOLS_LISTED: usize = 100;
/// Tools of other groups that are not in `TOOL_NAMES`, so a local server never lists or owns a name of theirs.
const OTHER_GROUP_TOOLS: [&str; 11] = [
    "shell_exec",
    "screen_capture",
    "desktop_snapshot",
    "desktop_find",
    "desktop_press",
    "desktop_set_value",
    "desktop_type",
    "desktop_focus",
    "desktop_key",
    "desktop_click",
    "desktop_scroll",
];
/// The longest slug of a server.
const MAX_SLUG: usize = 14;
/// The shortest wait before a stopped server is started again by a call.
pub const RESTART_AFTER: Duration = Duration::from_secs(60);
const TICK: Duration = Duration::from_millis(200);

// MARK: Names

fn short_hash(text: &str, offset: usize) -> String {
    let digest = Sha256::digest(text.as_bytes());
    let hex: String = digest.iter().map(|b| format!("{b:02x}")).collect();
    let start = offset.min(hex.len() - 4);
    hex[start..start + 4].to_string()
}

/// `name` with every character outside `[A-Za-z0-9_-]` turned into `_`.
fn clean_name(name: &str) -> String {
    name.chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '_' || c == '-' {
                c
            } else {
                '_'
            }
        })
        .collect()
}

fn slug_base(name: &str) -> String {
    let mut slug = String::new();
    for c in name.chars() {
        let c = if c.is_ascii_alphanumeric() {
            c.to_ascii_lowercase()
        } else {
            '_'
        };
        if c == '_' && (slug.is_empty() || slug.ends_with('_')) {
            continue;
        }
        slug.push(c);
    }
    let slug = slug.trim_end_matches('_');
    let slug: String = slug.chars().take(MAX_SLUG).collect();
    let slug = slug.trim_end_matches('_').to_string();
    if slug.is_empty() {
        "server".to_string()
    } else {
        slug
    }
}

/// The slug of each server, by id: its name in lower case with `_` between words, at most 14 characters. Servers whose slugs collide
/// each get `_` and 4 hex characters of the SHA-256 of their id, so a slug does not depend on which other servers exist as long as
/// the names stay different.
pub fn slugs(servers: &[LocalServer]) -> BTreeMap<String, String> {
    let bases: Vec<(String, String)> = servers
        .iter()
        .map(|s| (s.id.clone(), slug_base(&s.name)))
        .collect();
    let mut counts: HashMap<&str, usize> = HashMap::new();
    for (_, base) in &bases {
        *counts.entry(base.as_str()).or_default() += 1;
    }
    let mut taken: HashSet<String> = HashSet::new();
    let mut result = BTreeMap::new();
    for (id, base) in &bases {
        let mut slug = base.clone();
        if counts[base.as_str()] > 1 {
            let keep: String = base.chars().take(MAX_SLUG - 5).collect();
            let mut offset = 0;
            loop {
                slug = format!("{}_{}", keep.trim_end_matches('_'), short_hash(id, offset));
                if !taken.contains(&slug) || offset > 56 {
                    break;
                }
                offset += 1;
            }
        }
        taken.insert(slug.clone());
        result.insert(id.clone(), slug);
    }
    result
}

/// The names the agents see for `tools` of `slug`, in order: `<slug>_<tool>` cleaned. A name that is longer than 38 characters, or
/// that another tool also gets, or that a tool of this computer already has (`reserved`), is cut to 33 characters and ends with `_`
/// and 4 hex characters of the SHA-256 of the full name. The result is unique within `names`, which it extends.
pub fn client_names(slug: &str, tools: &[&str], reserved: &mut HashSet<String>) -> Vec<String> {
    let plain: Vec<(String, String)> = tools
        .iter()
        .map(|tool| {
            (
                format!("{slug}_{tool}"),
                clean_name(&format!("{slug}_{tool}")),
            )
        })
        .collect();
    let mut counts: HashMap<&str, usize> = HashMap::new();
    for (_, name) in &plain {
        *counts.entry(name.as_str()).or_default() += 1;
    }
    let mut out = Vec::new();
    for (full, name) in &plain {
        let unique_here = counts[name.as_str()] == 1;
        if name.chars().count() <= MAX_NAME && unique_here && !reserved.contains(name) {
            reserved.insert(name.clone());
            out.push(name.clone());
            continue;
        }
        let keep: String = name.chars().take(MAX_NAME - 5).collect();
        let mut offset = 0;
        let hashed = loop {
            let candidate = format!("{keep}_{}", short_hash(full, offset));
            if !reserved.contains(&candidate) || offset >= 60 {
                break candidate;
            }
            offset += 1;
        };
        reserved.insert(hashed.clone());
        out.push(hashed);
    }
    out
}

// MARK: State

/// What the page shows of one server.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ServerState {
    /// The server is switched off under Connections.
    Disabled,
    /// The "Connections on this computer" switch is off, or the app has no channel yet, so nothing runs.
    Waiting,
    Starting,
    Running,
    /// The server ended or could not start. The reason holds the end of its stderr, cleaned.
    Stopped(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServerStatus {
    pub id: String,
    pub state: ServerState,
    /// How many of its tools are listed to the server's agents.
    pub tools: usize,
}

/// What the page needs of the group.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct GroupStatus {
    pub servers: Vec<ServerStatus>,
    /// Tools left out because more than 100 are offered.
    pub omitted: usize,
}

enum Phase {
    Starting,
    Running,
    Stopped(String),
}

struct Entry {
    server: LocalServer,
    slug: String,
    phase: Phase,
    client: Option<Arc<McpClient>>,
    /// The server's tools as it listed them, kept while it is down so a call by an old name finds its server.
    tools: Vec<McpTool>,
    /// A start is under way on some thread.
    starting: bool,
    last_start: Option<Instant>,
    /// A re-list after `list_changed` is under way.
    listing: bool,
    /// The reason of the last stop was already given in an answer to a call.
    told: bool,
}

#[derive(Default)]
struct State {
    entries: BTreeMap<String, Entry>,
    /// Client name to (server id, the server's own tool name), for the servers that are running.
    names: HashMap<String, (String, String)>,
    /// The names of every entry in order, running or not, for `list`.
    listed: Vec<Listed>,
    omitted: usize,
}

struct Listed {
    name: String,
    server_id: String,
    tool: usize,
}

fn fingerprint(server: &LocalServer) -> String {
    format!(
        "{}\u{1f}{}\u{1f}{}\u{1f}{}",
        server.command,
        server.arguments.join("\u{1e}"),
        server.environment_names.join(","),
        server.updated
    )
}

/// Everything the supervisor, the calls and the page share.
struct Inner {
    switch: SwitchStore,
    log: Arc<Log>,
    context: Context,
    store: Arc<LocalStore>,
    /// Set by `ToolService::close` and `shutdown`.
    retired: Arc<AtomicBool>,
    channel_up: Arc<dyn Fn() -> bool + Send + Sync>,
    state: Mutex<State>,
    /// Counts the times everything was stopped. A start that began before the last stop does not install its client.
    generation: AtomicU64,
    /// Clients whose child runs but whose `initialize` has not finished. `stop_all` stops these too.
    starting_clients: Mutex<Vec<Arc<McpClient>>>,
    restart_after: Duration,
    init_timeout: Duration,
    call_timeout: Duration,
}

fn now_seconds() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

impl Inner {
    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn is_on(&self) -> bool {
        !self.retired.load(Ordering::SeqCst) && self.switch.is_on(&self.context.key)
    }

    fn off_text(&self) -> String {
        let device = &self.context.device_name;
        let title = Group::Connections.title();
        format!("{title} is turned off on {device}, so nothing ran. To allow it, open ironpet on {device}, go to Settings, then Permissions, and turn on \"{title}\".")
    }

    fn row(&self, agent: Option<&str>, tool: &str, server_name: &str) -> Row {
        Row::new(
            now_seconds(),
            &self.context.server_label,
            agent.unwrap_or(""),
            tool,
        )
        .with_detail(server_name)
    }

    /// Recomputes the names of the running servers' tools. Called with the lock held after any change of a server's tools or phase.
    fn rebuild(state: &mut State) {
        // A server that is down keeps the names it had, so a call by an old name finds its tool and starts the server again.
        let kept: Vec<(String, (String, String))> = state
            .names
            .iter()
            .filter(|(_, (id, _))| {
                state
                    .entries
                    .get(id)
                    .is_some_and(|e| !matches!(e.phase, Phase::Running))
            })
            .map(|(name, target)| (name.clone(), target.clone()))
            .collect();
        state.names.clear();
        state.listed.clear();
        state.omitted = 0;
        let mut reserved: HashSet<String> = TOOL_NAMES.iter().map(|n| n.to_string()).collect();
        reserved.insert(NOTIFY.to_string());
        reserved.extend(OTHER_GROUP_TOOLS.iter().map(|n| n.to_string()));
        let mut budget = MAX_TOOLS_LISTED;
        let ids: Vec<String> = state.entries.keys().cloned().collect();
        let mut ordered: Vec<&String> = ids.iter().collect();
        ordered.sort_by_key(|id| (state.entries[*id].server.created, (*id).clone()));
        let mut pending = Vec::new();
        for id in ordered {
            let entry = &state.entries[id];
            if !matches!(entry.phase, Phase::Running) {
                continue;
            }
            let names = client_names(
                &entry.slug,
                &entry
                    .tools
                    .iter()
                    .map(|t| t.name.as_str())
                    .collect::<Vec<_>>(),
                &mut reserved,
            );
            for (index, name) in names.into_iter().enumerate() {
                pending.push((id.clone(), index, name));
            }
        }
        for (id, index, name) in pending {
            if budget == 0 {
                state.omitted += 1;
                continue;
            }
            budget -= 1;
            let tool = state.entries[&id].tools[index].name.clone();
            state.names.insert(name.clone(), (id.clone(), tool));
            state.listed.push(Listed {
                name,
                server_id: id,
                tool: index,
            });
        }
        for (name, target) in kept {
            state.names.entry(name).or_insert(target);
        }
    }

    /// Every client of the group, taken out of the entries.
    fn take_clients(&self) -> Vec<Arc<McpClient>> {
        let mut state = self.lock();
        let clients = state
            .entries
            .values_mut()
            .filter_map(|e| e.client.take())
            .collect();
        state.entries.clear();
        Self::rebuild(&mut state);
        clients
    }

    /// Stops every server with its child processes. Returns when they are gone.
    fn stop_all(&self) {
        self.generation.fetch_add(1, Ordering::SeqCst);
        let mut clients = self.take_clients();
        clients.append(&mut self.starting_clients.lock().unwrap_or_else(|e| e.into_inner()));
        stop_together(clients);
    }

    /// The definitions of the ready tools.
    fn definitions(&self) -> Vec<Value> {
        if !self.is_on() {
            return Vec::new();
        }
        let state = self.lock();
        state
            .listed
            .iter()
            .filter_map(|listed| {
                let entry = state.entries.get(&listed.server_id)?;
                let tool = entry.tools.get(listed.tool)?;
                let description = if tool.description.is_empty() {
                    format!("{} on this computer.", entry.server.name)
                } else {
                    format!(
                        "{} on this computer: {}",
                        entry.server.name, tool.description
                    )
                };
                Some(json!({
                    "name": listed.name,
                    "description": text::clean_to(&description, mcp_stdio::MAX_DESCRIPTION_CHARS),
                    "inputSchema": tool.input_schema,
                }))
            })
            .collect()
    }

    /// Starts the server and lists its tools, then installs the result unless everything was stopped meanwhile. Blocks up to
    /// `init_timeout` and the list.
    fn start_server(&self, id: &str) -> Result<(), String> {
        let (server, generation) = {
            let mut state = self.lock();
            let Some(entry) = state.entries.get_mut(id) else {
                return Err("this server was removed".into());
            };
            entry.starting = true;
            entry.told = false;
            entry.phase = Phase::Starting;
            entry.last_start = Some(Instant::now());
            (entry.server.clone(), self.generation.load(Ordering::SeqCst))
        };
        let environment = match self.store.environment(&server.id) {
            Ok(environment) => environment,
            Err(error) => {
                // The values are in a store that cannot be read now. Starting without them would run the command with fewer
                // variables than it was saved with, so it does not start. The next pass tries again after `restart_after`.
                let store = self.store.store_name();
                let message = match &error {
                    StoreError::Locked(r) | StoreError::Refused(r) => format!("Its environment values are in the {store}, which is locked or refused access: {r}."),
                    StoreError::Unavailable(r) => format!("Its environment values are in the {store}, which cannot be read: {r}."),
                };
                let mut state = self.lock();
                if let Some(entry) = state.entries.get_mut(id).filter(|e| fingerprint(&e.server) == fingerprint(&server)) {
                    entry.starting = false;
                    entry.phase = Phase::Stopped(message.clone());
                    entry.client = None;
                }
                Self::rebuild(&mut state);
                return Err(message);
            }
        };
        let launch = mcp_stdio::Launch {
            command: server.command.clone(),
            arguments: server.arguments.clone(),
            environment,
        };
        // Nothing starts once the switch is off or everything was stopped since this start began.
        let still_wanted = || generation == self.generation.load(Ordering::SeqCst) && self.is_on();
        let started = if still_wanted() {
            let mut mine: Option<Arc<McpClient>> = None;
            let result = McpClient::start_registered(&launch, self.init_timeout, &mut |client| {
                self.starting_clients
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .push(client.clone());
                mine = Some(client.clone());
                // A stop that ran before the registration did not see this child.
                if !still_wanted() {
                    client.stop();
                }
            })
            .and_then(|client| match client.list_tools() {
                Ok(tools) => Ok((client, tools)),
                Err(e) => {
                    client.stop();
                    Err(e)
                }
            });
            if let Some(mine) = mine {
                self.starting_clients
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .retain(|c| !Arc::ptr_eq(c, &mine));
            }
            result
        } else {
            Err(McpError::Start(
                "the connections were turned off before this server started".into(),
            ))
        };
        let mut state = self.lock();
        let current = state
            .entries
            .get(id)
            .is_some_and(|e| fingerprint(&e.server) == fingerprint(&server));
        let allowed =
            current && generation == self.generation.load(Ordering::SeqCst) && self.is_on();
        match started {
            Ok((client, tools)) if allowed => {
                let entry = state.entries.get_mut(id).expect("checked above");
                entry.client = Some(client);
                entry.tools = tools;
                entry.phase = Phase::Running;
                entry.starting = false;
                Self::rebuild(&mut state);
                Ok(())
            }
            Ok((client, _)) => {
                if let Some(entry) = state.entries.get_mut(id).filter(|_| current) {
                    entry.starting = false;
                }
                drop(state);
                client.stop();
                Err("the connections were turned off while this server started".into())
            }
            Err(e) => {
                let message = e.to_string();
                if let Some(entry) = state.entries.get_mut(id).filter(|_| current) {
                    entry.starting = false;
                    entry.phase = Phase::Stopped(message.clone());
                    entry.client = None;
                }
                Self::rebuild(&mut state);
                Err(message)
            }
        }
    }

    /// Lists the server's tools again after it said they changed.
    fn relist(&self, id: &str) {
        let client = {
            let mut state = self.lock();
            let Some(entry) = state.entries.get_mut(id) else {
                return;
            };
            let Some(client) = entry.client.clone() else {
                return;
            };
            entry.listing = true;
            client
        };
        let tools = client.list_tools();
        let mut state = self.lock();
        let Some(entry) = state.entries.get_mut(id) else {
            return;
        };
        entry.listing = false;
        if let Ok(tools) = tools {
            if entry
                .client
                .as_ref()
                .is_some_and(|c| Arc::ptr_eq(c, &client))
            {
                entry.tools = tools;
                Self::rebuild(&mut state);
            }
        }
    }

    /// One pass of the supervisor: the switch, the stored servers, the starts, the deaths and the changed lists.
    /// Starts a server on its own thread. The caller already set `starting`. When no thread can be made, the flag is cleared so a
    /// later call or tick can try again.
    fn start_in_background(self: &Arc<Self>, id: String) {
        let inner = self.clone();
        let thread_id = id.clone();
        let spawned = std::thread::Builder::new()
            .name("ironpet.local-server-start".into())
            .spawn(move || {
                let _ = inner.start_server(&thread_id);
            });
        if spawned.is_err() {
            if let Some(entry) = self.lock().entries.get_mut(&id) {
                entry.starting = false;
                entry.phase = Phase::Stopped("ironpet could not start a thread for it".into());
            }
        }
    }

    fn tick(self: &Arc<Self>) {
        if !self.is_on() {
            let any = !self.lock().entries.is_empty();
            if any {
                self.stop_all();
            }
            return;
        }
        let servers = self.store.list();
        let slug_of = slugs(&servers);
        let mut stop = Vec::new();
        let mut to_start = Vec::new();
        let mut to_list = Vec::new();
        {
            let mut state = self.lock();
            let wanted: HashMap<&str, &LocalServer> = servers
                .iter()
                .filter(|s| s.enabled)
                .map(|s| (s.id.as_str(), s))
                .collect();
            let gone: Vec<String> = state
                .entries
                .iter()
                .filter(|(id, e)| {
                    wanted
                        .get(id.as_str())
                        .is_none_or(|s| fingerprint(s) != fingerprint(&e.server))
                })
                .map(|(id, _)| id.clone())
                .collect();
            for id in gone {
                if let Some(mut entry) = state.entries.remove(&id) {
                    stop.extend(entry.client.take());
                }
                // A changed server gets a new entry under the same id. The old names must not reach it.
                state.names.retain(|_, (server_id, _)| *server_id != id);
            }
            for server in servers.iter().filter(|s| s.enabled) {
                let slug = slug_of
                    .get(&server.id)
                    .cloned()
                    .unwrap_or_else(|| "server".into());
                match state.entries.get_mut(&server.id) {
                    Some(entry) => entry.slug = slug,
                    None => {
                        state.entries.insert(
                            server.id.clone(),
                            Entry {
                                server: server.clone(),
                                slug,
                                phase: Phase::Starting,
                                client: None,
                                tools: Vec::new(),
                                starting: false,
                                last_start: None,
                                listing: false,
                                told: false,
                            },
                        );
                    }
                }
            }
            let up = (self.channel_up)();
            for (id, entry) in state.entries.iter_mut() {
                if let Some(client) = &entry.client {
                    if !client.is_alive() {
                        let reason = client.exit_reason().unwrap_or_else(|| "ended".into());
                        stop.push(client.clone());
                        entry.client = None;
                        entry.phase = Phase::Stopped(reason);
                    } else if !entry.starting && !entry.listing && client.take_list_changed() {
                        to_list.push(id.clone());
                    }
                } else if up && !entry.starting && entry.last_start.is_none() {
                    // Never started yet: start it now. A server that stopped is started again by a call, not here.
                    entry.starting = true;
                    to_start.push(id.clone());
                }
            }
            Self::rebuild(&mut state);
        }
        for client in stop {
            std::thread::spawn(move || client.stop());
        }
        for id in to_start {
            self.start_in_background(id);
        }
        for id in to_list {
            let inner = self.clone();
            let _ = std::thread::Builder::new()
                .name("ironpet.local-server-list".into())
                .spawn(move || inner.relist(&id));
        }
    }
}

/// Stops the clients at the same time, so sixteen servers do not take sixteen graces.
fn stop_together(clients: Vec<Arc<McpClient>>) {
    let handles: Vec<JoinHandle<()>> = clients
        .into_iter()
        .map(|client| std::thread::spawn(move || client.stop()))
        .collect();
    for handle in handles {
        let _ = handle.join();
    }
}

// MARK: The group

pub struct ConnectionsGroup {
    inner: Arc<Inner>,
    supervisor: Mutex<Option<JoinHandle<()>>>,
}

impl ConnectionsGroup {
    pub fn new(
        switch: SwitchStore,
        log: Arc<Log>,
        context: Context,
        store: Arc<LocalStore>,
        retired: Arc<AtomicBool>,
        channel_up: Arc<dyn Fn() -> bool + Send + Sync>,
    ) -> Self {
        Self {
            inner: Arc::new(Inner {
                switch,
                log,
                context,
                store,
                retired,
                channel_up,
                state: Mutex::new(State::default()),
                generation: AtomicU64::new(0),
                starting_clients: Mutex::new(Vec::new()),
                restart_after: RESTART_AFTER,
                init_timeout: INIT_TIMEOUT,
                call_timeout: CALL_TIMEOUT,
            }),
            supervisor: Mutex::new(None),
        }
    }

    /// Shorter waits, for tests. Call before `start`.
    pub fn with_timing(
        mut self,
        restart_after: Duration,
        init_timeout: Duration,
        call_timeout: Duration,
    ) -> Self {
        let inner = Arc::get_mut(&mut self.inner).expect("not shared yet");
        inner.restart_after = restart_after;
        inner.init_timeout = init_timeout;
        inner.call_timeout = call_timeout;
        self
    }

    /// Starts the supervisor thread. It ends when the `retired` flag is set.
    pub fn start(&self) {
        let inner = self.inner.clone();
        let handle = std::thread::Builder::new()
            .name("ironpet.local-servers".into())
            .spawn(move || {
                // On this thread and not the UI thread: the first call of a system store can wait for the session bus or an unlock.
                let moved = inner.store.migrate_once();
                if moved.moved + moved.failed > 0 {
                    eprintln!("ironpet: environment values of connections on this computer: {} moved into the secret store, {} could not move", moved.moved, moved.failed);
                }
                while !inner.retired.load(Ordering::SeqCst) {
                    inner.tick();
                    std::thread::sleep(TICK);
                }
                inner.stop_all();
            })
            .ok();
        *self.supervisor.lock().unwrap_or_else(|e| e.into_inner()) = handle;
    }

    /// Runs one supervisor pass now, for tests.
    pub fn tick(&self) {
        self.inner.tick();
    }

    /// Stops every server with its child processes and waits until they are gone. The switch toggle, `close` and `shutdown` call it.
    pub fn stop_all(&self) {
        self.inner.stop_all();
    }

    /// Stops the supervisor and every server. Waits for them.
    pub fn shutdown(&self) {
        self.inner.retired.store(true, Ordering::SeqCst);
        self.inner.stop_all();
        if let Some(handle) = self
            .supervisor
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take()
        {
            let _ = handle.join();
        }
    }

    /// What the page shows. Reads the stored servers, so a server added a moment ago is in it.
    pub fn status(&self) -> GroupStatus {
        let on = self.inner.is_on();
        let up = (self.inner.channel_up)();
        let state = self.inner.lock();
        let servers = self
            .inner
            .store
            .list()
            .into_iter()
            .map(|server| {
                let entry = state.entries.get(&server.id);
                let tools = state
                    .listed
                    .iter()
                    .filter(|l| l.server_id == server.id)
                    .count();
                let status = if !server.enabled {
                    ServerState::Disabled
                } else if !on
                    || (!up && entry.is_none_or(|e| e.client.is_none() && e.last_start.is_none()))
                {
                    ServerState::Waiting
                } else {
                    match entry.map(|e| &e.phase) {
                        Some(Phase::Running) => ServerState::Running,
                        Some(Phase::Stopped(reason)) => ServerState::Stopped(reason.clone()),
                        Some(Phase::Starting) | None => ServerState::Starting,
                    }
                };
                ServerStatus {
                    id: server.id,
                    state: status,
                    tools,
                }
            })
            .collect();
        GroupStatus {
            servers,
            omitted: state.omitted,
        }
    }

    /// The server a name belongs to: the exact name in the map, or the stored server whose slug is the longest prefix of the name.
    fn find(&self, name: &str) -> Option<(LocalServer, Option<String>)> {
        {
            let state = self.inner.lock();
            if let Some((id, tool)) = state.names.get(name) {
                if let Some(entry) = state.entries.get(id) {
                    return Some((entry.server.clone(), Some(tool.clone())));
                }
            }
        }
        let servers = self.inner.store.list();
        let slug_of = slugs(&servers);
        let owner = servers
            .iter()
            .filter_map(|s| slug_of.get(&s.id).map(|slug| (s, slug)))
            .filter(|(_, slug)| {
                name.len() > slug.len() + 1
                    && name.starts_with(slug.as_str())
                    && name.as_bytes()[slug.len()] == b'_'
            })
            .max_by_key(|(_, slug)| slug.len())?;
        // No known name: the server never ran, or the name is not one of its tools.
        let tool: Option<String> = None;
        Some((owner.0.clone(), tool))
    }

    fn error(text: impl Into<String>) -> Answer {
        Answer::Result {
            text: text.into(),
            is_error: true,
        }
    }

    /// The client of a server for a call: the running one. A server that stopped is never started by the call itself. After
    /// `restart_after` the call asks for a start in the background and answers at once.
    fn client_for(&self, id: &str) -> Result<Arc<McpClient>, String> {
        let (name, device) = {
            let state = self.inner.lock();
            let name = state
                .entries
                .get(id)
                .map(|e| e.server.name.clone())
                .unwrap_or_default();
            (name, self.inner.context.device_name.clone())
        };
        let stopped = |reason: &str| format!("{name} on {device} stopped: {reason}");
        {
            let mut state = self.inner.lock();
            let Some(entry) = state.entries.get_mut(id) else {
                return Err(format!("{name} on {device} is not running. Its switch under Connections is off, or it was removed."));
            };
            if let Some(client) = &entry.client {
                if client.is_alive() {
                    return Ok(client.clone());
                }
                let reason = client.exit_reason().unwrap_or_else(|| "ended".into());
                let dead = entry.client.take();
                entry.told = true;
                entry.phase = Phase::Stopped(reason.clone());
                Inner::rebuild(&mut state);
                drop(state);
                // Stopping can wait for children that outlive the leader, so it does not run on the caller's thread.
                if let Some(dead) = dead {
                    std::thread::spawn(move || dead.stop());
                }
                return Err(stopped(&reason));
            }
            if entry.starting {
                return Err(format!(
                    "{name} on {device} is still starting. Try again in a few seconds."
                ));
            }
            let since = entry.last_start.map(|t| t.elapsed());
            let reason = match &entry.phase {
                Phase::Stopped(reason) => reason.clone(),
                _ => "it is not running".into(),
            };
            if let Some(since) = since {
                if since < self.inner.restart_after {
                    let left = (self.inner.restart_after - since).as_secs() + 1;
                    entry.told = true;
                    return Err(format!(
                        "{}. The next start is allowed in {left} seconds.",
                        stopped(&reason)
                    ));
                }
            }
            // A call never starts the server itself: it claims the start under this lock, so two calls do not both start it, and a
            // thread does the work. The answer comes at once.
            entry.starting = true;
            let told = std::mem::replace(&mut entry.told, true);
            let first_answer = if told {
                format!("{name} on {device} stopped and is starting again. Try again in a few seconds.")
            } else {
                format!("{}. It is starting again. Try again in a few seconds.", stopped(&reason))
            };
            drop(state);
            self.inner.start_in_background(id.to_string());
            Err(first_answer)
        }
    }
}

impl Handler for ConnectionsGroup {
    fn owns(&self, name: &str) -> bool {
        if TOOL_NAMES.contains(&name) || name == NOTIFY || OTHER_GROUP_TOOLS.contains(&name) {
            return false;
        }
        self.find(name).is_some()
    }

    fn list(&self) -> Vec<Value> {
        self.inner.definitions()
    }

    fn call(&self, name: &str, arguments: &Map<String, Value>, agent: Option<&str>) -> Answer {
        let Some((server, tool)) = self.find(name) else {
            return Answer::Unknown(format!(
                "this computer has no tool named {}",
                text::clean(name)
            ));
        };
        let inner = &self.inner;
        let device = inner.context.device_name.clone();
        let row = |refusal: Option<&str>| {
            let row = inner.row(agent, name, &server.name);
            match refusal {
                // The log keeps the first line of a reason, not a child's whole stderr.
                Some(note) => row.refused(&text::clean_to(note.lines().next().unwrap_or(""), 200)),
                None => row,
            }
        };
        if !inner.is_on() {
            inner
                .log
                .append(&row(Some("Connections on this computer is off")));
            return Self::error(inner.off_text());
        }
        let Some(tool) = tool else {
            // A server that is down has no tools to match the name with, so its own reason is the better answer.
            let down = match inner.lock().entries.get(&server.id).map(|e| &e.phase) {
                Some(Phase::Stopped(reason)) => Some(reason.clone()),
                _ => None,
            };
            if let Some(reason) = down {
                let message = format!("{} on {device} stopped: {reason}", server.name);
                inner.log.append(&row(Some(&message)));
                return Self::error(message);
            }
            let message = format!(
                "{} on {device} has no tool named {}",
                server.name,
                text::clean(name)
            );
            inner.log.append(&row(Some(&message)));
            return Answer::Unknown(message);
        };
        let client = match self.client_for(&server.id) {
            Ok(client) => client,
            Err(message) => {
                inner.log.append(&row(Some(&message)));
                return Self::error(message);
            }
        };
        match client.call(&tool, Value::Object(arguments.clone()), inner.call_timeout) {
            Ok(output) => {
                inner.log.append(&row(output
                    .is_error
                    .then_some("the server's tool answered with an error")));
                Answer::Blocks {
                    content: output.content,
                    is_error: output.is_error,
                }
            }
            Err(e) => {
                let message = match &e {
                    McpError::Exited(reason) => {
                        let mut state = inner.lock();
                        if let Some(entry) = state.entries.get_mut(&server.id) {
                            if entry
                                .client
                                .as_ref()
                                .is_some_and(|c| Arc::ptr_eq(c, &client))
                            {
                                entry.client = None;
                                entry.phase = Phase::Stopped(reason.clone());
                            }
                        }
                        Inner::rebuild(&mut state);
                        format!("{} on {device} stopped: {reason}", server.name)
                    }
                    McpError::Timeout(m) => format!("{} on {device} {m}", server.name),
                    McpError::Rpc(m) | McpError::Protocol(m) | McpError::Start(m) => {
                        format!("{} on {device} answered with an error: {m}", server.name)
                    }
                };
                if matches!(e, McpError::Exited(_)) {
                    client.stop();
                }
                inner.log.append(&row(Some(&message)));
                Self::error(message)
            }
        }
    }
}

impl Drop for ConnectionsGroup {
    fn drop(&mut self) {
        // A group nobody holds must not leave servers running.
        self.inner.retired.store(true, Ordering::SeqCst);
        let clients = self.inner.take_clients();
        for client in clients {
            client.stop();
        }
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_local_server_cannot_own_the_name_of_a_screen_or_desktop_tool() {
        assert!(super::OTHER_GROUP_TOOLS.contains(&"screen_capture"));
        for name in crate::device_tools::desktop::TOOL_NAMES {
            assert!(super::OTHER_GROUP_TOOLS.contains(&name), "{name}");
        }
    }

    use super::super::mcp_stdio::fixture;
    use super::*;

    const KEY: &str = "p1:dev-1:-";

    struct Setup {
        dir: tempfile::TempDir,
        store: Arc<LocalStore>,
        switch: SwitchStore,
        log: Arc<Log>,
        group: ConnectionsGroup,
        up: Arc<AtomicBool>,
    }

    fn draft(name: &str, settings: &[(&str, &str)]) -> Value {
        let mut environment: Map<String, Value> = settings
            .iter()
            .map(|(k, v)| (k.to_string(), json!(v)))
            .collect();
        // On Windows the child gets the user's own PATH, and a long one is over the limit of a saved value.
        if cfg!(unix) {
            environment.insert(
                "PATH".into(),
                json!(std::env::var("PATH").unwrap_or_default()),
            );
        }
        json!({"name": name, "command": fixture::python(), "arguments": ["-I", fixture::script()], "environment": environment, "confirmed": true})
    }

    fn setup(settings: &[(&str, &str)]) -> Setup {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(LocalStore::with_store(dir.path(), Box::new(FileStore::plain(FileReason::Plain))));
        store.save(&draft("Files", settings)).unwrap();
        setup_in(dir, store)
    }

    fn setup_in(dir: tempfile::TempDir, store: Arc<LocalStore>) -> Setup {
        let switch = SwitchStore::new(dir.path().join("switch.json"));
        switch.set(KEY, true).unwrap();
        let log = Arc::new(Log::in_dir(dir.path()));
        let up = Arc::new(AtomicBool::new(true));
        let up_for_group = up.clone();
        let context = Context {
            key: KEY.into(),
            server_label: "Studio (pin aabbccdd)".into(),
            device_name: "Test PC".into(),
        };
        let group = ConnectionsGroup::new(
            switch.clone(),
            log.clone(),
            context,
            store.clone(),
            Arc::new(AtomicBool::new(false)),
            Arc::new(move || up_for_group.load(Ordering::SeqCst)),
        )
        .with_timing(
            Duration::from_secs(3),
            Duration::from_secs(10),
            Duration::from_secs(10),
        );
        Setup {
            dir,
            store,
            switch,
            log,
            group,
            up,
        }
    }

    /// Runs the supervisor pass until `done` holds, for at most 15 seconds.
    fn until(group: &ConnectionsGroup, done: impl Fn(&ConnectionsGroup) -> bool) {
        let end = Instant::now() + Duration::from_secs(15);
        while Instant::now() < end {
            group.tick();
            if done(group) {
                return;
            }
            std::thread::sleep(Duration::from_millis(40));
        }
        panic!("the condition did not hold within 15 seconds");
    }

    fn listed(group: &ConnectionsGroup) -> Vec<String> {
        group
            .list()
            .iter()
            .map(|t| t["name"].as_str().unwrap().to_string())
            .collect()
    }

    fn args(value: Value) -> Map<String, Value> {
        value.as_object().unwrap().clone()
    }

    fn started_pids(setup: &Setup) -> Vec<i32> {
        std::fs::read_to_string(setup.dir.path().join("record.txt"))
            .unwrap_or_default()
            .lines()
            .filter_map(|l| l.strip_prefix("start ").and_then(|p| p.trim().parse().ok()))
            .collect()
    }

    #[test]
    fn the_tools_of_a_running_server_are_listed_with_their_names_and_description_and_a_call_reaches_the_original_name(
    ) {
        let setup = setup(&[]);
        until(&setup.group, |g| listed(g).len() >= 7);
        let names = listed(&setup.group);
        assert_eq!(names[0], "files_echo");
        assert!(
            names.contains(&"files_do_t-ted_name".to_string()),
            "{names:?}"
        );
        let tools = setup.group.list();
        assert_eq!(
            tools[0]["description"],
            "Files on this computer: Fixture tool echo"
        );
        assert!(tools[0]["inputSchema"]["properties"]["text"].is_object());
        assert!(setup.group.owns("files_echo"));
        let sent = args(json!({"text": "hello", "nested": {"a": [1, 2]}}));
        let Answer::Blocks { content, is_error } =
            setup.group.call("files_echo", &sent, Some("claude"))
        else {
            panic!("expected blocks")
        };
        assert!(!is_error);
        let echoed: Value = serde_json::from_str(content[0]["text"].as_str().unwrap()).unwrap();
        assert_eq!(
            echoed,
            Value::Object(sent),
            "the original tool name got the arguments unchanged"
        );
        let Answer::Blocks { content, .. } =
            setup.group.call("files_image", &args(json!({})), None)
        else {
            panic!("expected blocks")
        };
        assert_eq!(content[1]["type"], "image");
        let Answer::Blocks { is_error, .. } =
            setup.group.call("files_fail", &args(json!({})), None)
        else {
            panic!("expected blocks")
        };
        assert!(is_error, "the server's isError comes back");
        setup.group.shutdown();
    }

    #[test]
    fn the_log_has_a_row_per_call_with_the_tool_and_the_server_and_no_arguments_or_result() {
        let setup = setup(&[]);
        until(&setup.group, |g| !listed(g).is_empty());
        setup.group.call(
            "files_echo",
            &args(json!({"secret": "sk-do-not-log-me-123"})),
            Some("claude"),
        );
        setup
            .group
            .call("files_fail", &args(json!({})), Some("claude"));
        let rows = setup.log.recent(5);
        assert_eq!(rows.len(), 2);
        assert_eq!(
            (rows[1].tool.as_str(), rows[1].detail.as_deref(), rows[1].ok),
            ("files_echo", Some("Files"), true)
        );
        assert_eq!((rows[0].tool.as_str(), rows[0].ok), ("files_fail", false));
        let file = std::fs::read_to_string(setup.log.path()).unwrap();
        for hidden in ["sk-do-not-log-me-123", "it failed", "secret"] {
            assert!(!file.contains(hidden), "{hidden} is in the log: {file}");
        }
        setup.group.shutdown();
    }

    #[cfg(unix)]
    #[test]
    fn a_server_whose_values_are_in_a_locked_store_does_not_start_and_says_why() {
        use crate::secret::MemoryStore;
        let dir = tempfile::tempdir().unwrap();
        let memory = Arc::new(MemoryStore::new());
        let store = Arc::new(LocalStore::with_store(dir.path(), Box::new(memory.clone())));
        let record = dir.path().join("record.txt");
        let value = record.to_str().unwrap().to_string();
        store.save(&draft("Files", &[("FIXTURE_RECORD", &value)])).unwrap();
        assert_eq!(memory.accounts().len(), 1, "the values are in the store");
        memory.fail_with(Some(StoreError::Locked("the keychain is locked".into())));
        let setup = setup_in(dir, store);
        let first = setup.store.list()[0].id.clone();
        let end = Instant::now() + Duration::from_secs(5);
        let mut reason = String::new();
        while Instant::now() < end && reason.is_empty() {
            setup.group.tick();
            reason = setup
                .group
                .status()
                .servers
                .iter()
                .find(|s| s.id == first)
                .and_then(|s| match &s.state {
                    crate::connections::LocalState::Stopped(r) => Some(r.clone()),
                    _ => None,
                })
                .unwrap_or_default();
            std::thread::sleep(Duration::from_millis(40));
        }
        assert_eq!(
            reason,
            "Its environment values are in the Keychain, which is locked or refused access: the keychain is locked."
        );
        assert!(started_pids(&setup).is_empty(), "the command did not run without its values");
        assert!(setup.group.list().is_empty());
        setup.group.shutdown();
    }

    #[cfg(unix)]
    #[test]
    fn with_the_switch_off_nothing_is_listed_a_call_runs_nothing_and_is_logged_and_no_process_is_left(
    ) {
        let setup = setup(&[("FIXTURE_RECORD", "")]);
        let record = setup.dir.path().join("record.txt");
        // Environment values with an empty record path would not record, so set a real one.
        setup
            .store
            .save(&{
                let mut d = draft("Files", &[("FIXTURE_RECORD", record.to_str().unwrap())]);
                d["id"] = json!(setup.store.list()[0].id);
                d
            })
            .unwrap();
        until(&setup.group, |g| !listed(g).is_empty());
        let pids = started_pids(&setup);
        assert_eq!(pids.len(), 1);
        assert!(crate::device_tools::pid_alive(pids[0]), "the server runs");
        setup.switch.set(KEY, false).unwrap();
        assert!(
            setup.group.list().is_empty(),
            "the list reads the switch at once"
        );
        // A call by name, and a crafted name that no list ever had.
        for name in ["files_echo", "files_never_listed"] {
            assert!(setup.group.owns(name));
            let Answer::Result { text, is_error } =
                setup
                    .group
                    .call(name, &args(json!({"text": "x"})), Some("claude"))
            else {
                panic!("expected a result")
            };
            assert!(is_error);
            assert!(
                text.contains("Connections on this computer is turned off on Test PC")
                    && text.contains("Settings, then Permissions"),
                "{text}"
            );
        }
        let rows = setup.log.recent(5);
        assert_eq!(rows.len(), 2);
        assert!(rows
            .iter()
            .all(|r| !r.ok && r.note.as_deref() == Some("Connections on this computer is off")));
        // Nothing was called on the server.
        assert!(!std::fs::read_to_string(&record).unwrap().contains("call "));
        // The supervisor pass notices the switch and stops the server and its group.
        setup.group.tick();
        assert!(setup.group.inner.lock().entries.is_empty());
        let mut gone = false;
        for _ in 0..50 {
            if !crate::device_tools::pid_alive(pids[0]) {
                gone = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(40));
        }
        assert!(gone, "the server process is gone");
        assert!(
            !setup.group.owns("notes_other")
                && !setup.group.owns("shell_run")
                && !setup.group.owns("notify")
        );
    }

    #[cfg(unix)]
    #[test]
    fn turning_the_switch_off_stops_the_whole_process_group_and_on_again_starts_fresh() {
        let setup = setup(&[]);
        let record = setup.dir.path().join("record.txt");
        let mut d = draft(
            "Files",
            &[
                ("FIXTURE_RECORD", record.to_str().unwrap()),
                ("FIXTURE_SPAWN_CHILD", "1"),
            ],
        );
        d["id"] = json!(setup.store.list()[0].id);
        setup.store.save(&d).unwrap();
        until(&setup.group, |g| !listed(g).is_empty());
        let text = std::fs::read_to_string(&record).unwrap();
        let child: i32 = text
            .lines()
            .find_map(|l| l.strip_prefix("child "))
            .unwrap()
            .trim()
            .parse()
            .unwrap();
        assert!(crate::device_tools::pid_alive(child));
        setup.switch.set(KEY, false).unwrap();
        setup.group.stop_all();
        let mut gone = false;
        for _ in 0..50 {
            if !crate::device_tools::pid_alive(child) {
                gone = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(40));
        }
        assert!(gone, "the child of the server is gone with its group");
        assert!(setup.group.list().is_empty());
        setup.switch.set(KEY, true).unwrap();
        until(&setup.group, |g| !listed(g).is_empty());
        assert_eq!(started_pids(&setup).len(), 2, "a second process started");
        setup.group.shutdown();
    }

    #[test]
    fn a_server_that_is_slow_to_initialize_does_not_hold_the_list_and_its_tools_come_later() {
        let setup = setup(&[("FIXTURE_INIT_DELAY", "2")]);
        setup.group.tick();
        let started = Instant::now();
        let first = setup.group.list();
        assert!(
            first.is_empty() && started.elapsed() < Duration::from_millis(100),
            "the list answered at once with nothing: {:?}",
            started.elapsed()
        );
        assert_eq!(setup.group.status().servers[0].state, ServerState::Starting);
        until(&setup.group, |g| !listed(g).is_empty());
        assert!(started.elapsed() >= Duration::from_secs(2));
        assert_eq!(setup.group.status().servers[0].state, ServerState::Running);
        setup.group.shutdown();
    }

    #[cfg(unix)]
    #[test]
    fn turning_the_switch_off_while_a_server_starts_kills_its_child() {
        let dir = tempfile::tempdir().unwrap();
        let record = dir.path().join("record.txt");
        let setup = setup(&[
            ("FIXTURE_INIT_DELAY", "8"),
            ("FIXTURE_RECORD", record.to_str().unwrap()),
        ]);
        let pids = || -> Vec<i32> {
            std::fs::read_to_string(&record)
                .unwrap_or_default()
                .lines()
                .filter_map(|l| l.strip_prefix("start ").and_then(|p| p.trim().parse().ok()))
                .collect()
        };
        setup.group.tick();
        let deadline = Instant::now() + Duration::from_secs(10);
        while pids().is_empty() && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
        }
        let pids = pids();
        assert_eq!(pids.len(), 1, "the child runs while it initializes");
        setup.switch.set(KEY, false).unwrap();
        setup.group.tick();
        let deadline = Instant::now() + Duration::from_secs(4);
        // SAFETY: signal 0 only checks that the process exists.
        while crate::device_tools::pid_alive(pids[0]) && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(
            !crate::device_tools::pid_alive(pids[0]),
            "the starting child is gone"
        );
        setup.group.shutdown();
    }

    #[test]
    fn nothing_starts_while_the_channel_is_down() {
        let setup = setup(&[]);
        setup.up.store(false, Ordering::SeqCst);
        for _ in 0..5 {
            setup.group.tick();
            std::thread::sleep(Duration::from_millis(50));
        }
        assert!(started_pids(&setup).is_empty() && setup.group.list().is_empty());
        assert_eq!(setup.group.status().servers[0].state, ServerState::Waiting);
        setup.up.store(true, Ordering::SeqCst);
        until(&setup.group, |g| !listed(g).is_empty());
        setup.group.shutdown();
    }

    #[test]
    fn a_server_that_exits_answers_stopped_with_its_stderr_leaves_the_list_and_starts_again_after_the_wait(
    ) {
        let setup = setup(&[]);
        let record = setup.dir.path().join("record.txt");
        let mut d = draft(
            "Files",
            &[
                ("FIXTURE_RECORD", record.to_str().unwrap()),
                ("FIXTURE_EXIT_AFTER_CALLS", "1"),
            ],
        );
        d["id"] = json!(setup.store.list()[0].id);
        setup.store.save(&d).unwrap();
        until(&setup.group, |g| !listed(g).is_empty());
        let Answer::Blocks { is_error, .. } =
            setup.group.call("files_echo", &args(json!({})), None)
        else {
            panic!("expected blocks")
        };
        assert!(!is_error);
        until(&setup.group, |g| listed(g).is_empty());
        let Answer::Result { text, is_error } =
            setup.group.call("files_echo", &args(json!({})), None)
        else {
            panic!("expected a result")
        };
        assert!(
            is_error && text.starts_with("Files on Test PC stopped: "),
            "{text}"
        );
        assert!(
            text.contains("fixture: leaving after 1 calls"),
            "the end of its stderr: {text}"
        );
        assert!(
            setup.group.owns("files_echo"),
            "a name of a server that is down still has an owner"
        );
        assert!(
            setup.group.list().is_empty(),
            "its tools stay out of the list while it is down"
        );
        // At once again: not before the wait.
        let Answer::Result { text, is_error } =
            setup.group.call("files_echo", &args(json!({})), None)
        else {
            panic!("expected a result")
        };
        assert!(
            is_error && text.contains("The next start is allowed in"),
            "{text}"
        );
        assert_eq!(started_pids(&setup).len(), 1);
        std::thread::sleep(Duration::from_millis(3100));
        // After the wait a call answers at once and the start happens in the background. It never waits for the server.
        let began = Instant::now();
        let Answer::Result { text, is_error } =
            setup.group.call("files_echo", &args(json!({})), None)
        else {
            panic!("expected a result")
        };
        assert!(began.elapsed() < Duration::from_secs(1), "the call waited");
        assert!(
            is_error
                && text.contains("stopped and is starting again. Try again in a few seconds."),
            "{text}"
        );
        let mut later = None;
        let end = Instant::now() + Duration::from_secs(15);
        while Instant::now() < end {
            if let Answer::Blocks { is_error, .. } =
                setup.group.call("files_echo", &args(json!({"again": true})), None)
            {
                later = Some(is_error);
                break;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        assert_eq!(later, Some(false), "a later call succeeds");
        assert_eq!(started_pids(&setup).len(), 2, "the call started it again");
        setup.group.shutdown();
    }

    #[test]
    fn a_server_that_cannot_start_shows_why_and_a_call_says_so() {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(LocalStore::with_store(dir.path(), Box::new(FileStore::plain(FileReason::Plain))));
        store.save(&json!({"name": "Broken", "command": "no-such-program-for-ironpet", "arguments": [], "environment": {}})).unwrap();
        let switch = SwitchStore::new(dir.path().join("switch.json"));
        switch.set(KEY, true).unwrap();
        let context = Context {
            key: KEY.into(),
            server_label: "S".into(),
            device_name: "Test PC".into(),
        };
        let group = ConnectionsGroup::new(
            switch,
            Arc::new(Log::in_dir(dir.path())),
            context,
            store,
            Arc::default(),
            Arc::new(|| true),
        );
        until(&group, |g| {
            matches!(g.status().servers[0].state, ServerState::Stopped(_))
        });
        let Answer::Result { text, is_error } =
            group.call("broken_anything", &args(json!({})), None)
        else {
            panic!("expected a result")
        };
        assert!(
            is_error
                && text.contains("Broken on Test PC")
                && text.contains("no-such-program-for-ironpet"),
            "{text}"
        );
        group.shutdown();
    }

    #[test]
    fn a_server_added_removed_or_turned_off_follows_the_supervisor() {
        let setup = setup(&[]);
        until(&setup.group, |g| !listed(g).is_empty());
        let id = setup.store.list()[0].id.clone();
        setup.store.set_enabled(&id, false).unwrap();
        until(&setup.group, |g| listed(g).is_empty());
        assert_eq!(setup.group.status().servers[0].state, ServerState::Disabled);
        setup.store.set_enabled(&id, true).unwrap();
        until(&setup.group, |g| !listed(g).is_empty());
        setup.store.remove(&id).unwrap();
        until(&setup.group, |g| listed(g).is_empty());
        assert!(setup.group.status().servers.is_empty());
        setup.group.shutdown();
    }

    #[test]
    fn a_tool_list_that_changed_is_listed_again() {
        let setup = setup(&[]);
        until(&setup.group, |g| listed(g).len() == 7);
        setup.group.call("files_grow", &args(json!({})), None);
        until(&setup.group, |g| {
            listed(g).iter().any(|n| n == "files_later")
        });
        setup.group.shutdown();
    }

    #[test]
    fn at_most_100_tools_are_listed_and_the_status_counts_the_rest() {
        let names: Vec<String> = (0..130).map(|i| format!("tool{i}")).collect();
        let joined = names.join("|");
        let setup = setup(&[("FIXTURE_NAMES", &joined)]);
        until(&setup.group, |g| !listed(g).is_empty());
        assert_eq!(listed(&setup.group).len(), 100);
        let status = setup.group.status();
        assert_eq!((status.omitted, status.servers[0].tools), (30, 100));
        let snapshot = crate::connections::LocalSnapshot::build(
            true,
            "Test PC",
            true,
            &setup.store.list(),
            &status,
        );
        assert!(snapshot
            .omitted_text()
            .unwrap()
            .starts_with("30 tools are left out"));
        assert!(snapshot.servers[0]
            .state_text
            .starts_with("Running, 100 tools"));
        setup.group.shutdown();
    }

    // MARK: Names

    fn names_of(slug: &str, tools: &[&str]) -> Vec<String> {
        client_names(slug, tools, &mut HashSet::new())
    }

    #[test]
    fn a_tool_name_uses_only_letters_digits_underscore_and_hyphen_and_fits_38_characters() {
        let names = names_of(
            "files",
            &[
                "read",
                "a.b",
                "has space",
                "dash-ed",
                "ünï",
                &"long".repeat(20),
            ],
        );
        assert_eq!(names[0], "files_read");
        assert_eq!(names[1], "files_a_b");
        assert_eq!(names[2], "files_has_space");
        assert_eq!(names[3], "files_dash-ed");
        assert_eq!(names[4], "files__n_");
        for name in &names {
            assert!(
                name.len() <= MAX_NAME
                    && name
                        .chars()
                        .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-'),
                "{name}"
            );
        }
        let cut = &names[5];
        assert_eq!(cut.len(), 38);
        assert_eq!(&cut[..33], &format!("files_{}", "long".repeat(20))[..33]);
        assert_eq!(&cut[33..34], "_");
        assert_eq!(
            &cut[34..],
            short_hash(&format!("files_{}", "long".repeat(20)), 0)
        );
    }

    #[test]
    fn names_that_collide_each_get_four_hex_characters_of_the_hash_of_their_full_name() {
        let names = names_of("files", &["a.b", "a_b", "plain"]);
        assert_eq!(names[2], "files_plain");
        assert_ne!(names[0], names[1]);
        assert_eq!(
            names[0],
            format!("files_a_b_{}", short_hash("files_a.b", 0))
        );
        assert_eq!(
            names[1],
            format!("files_a_b_{}", short_hash("files_a_b", 0))
        );
        // The same tools in the same order give the same names.
        assert_eq!(names, names_of("files", &["a.b", "a_b", "plain"]));
    }

    #[test]
    fn a_name_of_another_tool_of_this_computer_is_not_reused() {
        let mut reserved: HashSet<String> = TOOL_NAMES.iter().map(|n| n.to_string()).collect();
        reserved.insert("notify".into());
        let names = client_names("shell", &["run", "other"], &mut reserved);
        assert_ne!(names[0], "shell_run");
        assert!(names[0].starts_with("shell_run_") && names[0].len() == 14);
        assert_eq!(names[1], "shell_other");
    }

    #[test]
    fn two_servers_with_the_same_name_get_different_slugs_and_tools_of_the_same_name_stay_apart() {
        let mk = |id: &str, name: &str| LocalServer {
            id: id.into(),
            name: name.into(),
            command: "x".into(),
            arguments: vec![],
            environment_names: vec![],
            enabled: true,
            created: 1,
            updated: 1,
            values_in: None,
        };
        let one = slugs(&[mk("a1", "My Files"), mk("b2", "Notes")]);
        assert_eq!(
            (one["a1"].as_str(), one["b2"].as_str()),
            ("my_files", "notes")
        );
        let two = slugs(&[mk("a1", "My Files"), mk("b2", "my-files")]);
        assert_ne!(two["a1"], two["b2"]);
        assert!(two["a1"].starts_with("my_files_") && two["b2"].starts_with("my_files_"));
        assert!(two["a1"].len() <= MAX_SLUG && two["b2"].len() <= MAX_SLUG);
        let mut reserved = HashSet::new();
        let first = client_names(&two["a1"], &["read"], &mut reserved);
        let second = client_names(&two["b2"], &["read"], &mut reserved);
        assert_ne!(first, second);
        assert_eq!(slug_base("!!!"), "server");
        assert_eq!(
            slug_base("A very long server name indeed"),
            "a_very_long_se"
        );
    }
}
