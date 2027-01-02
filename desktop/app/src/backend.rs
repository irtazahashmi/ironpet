//! The threads that talk to the host. The window code never blocks on the network: it sends a `Command` and reads `Update`s.

use std::collections::{HashMap, HashSet};
use std::cell::Cell;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError, Sender};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use gpui::RenderImage;
use ironpet_shell_core::atlas::{Atlas, AtlasRow, CELL_HEIGHT, CELL_WIDTH};
use ironpet_shell_core::background::Chrome;
use ironpet_shell_core::automations::{
    run_automation_command, AutomationCommand, AutomationsOutcome,
};
use ironpet_shell_core::client::{clamp_retry_after, Client, ClientError};
use ironpet_shell_core::events::{Event, EventError, EventStream};
use ironpet_shell_core::models::{Bubble, ChatSnapshot, Pet, SendResult};
use ironpet_shell_core::notify::{
    announcement_for_event, open_chat_shows, request_for_approval, request_for_bubble, Announced, Announcement, NotificationRequest,
    OpenChat, Press,
};
use ironpet_shell_core::pairing::Pairing;
use ironpet_shell_core::pet_chats::{sidebar_pets, ChatKey, ChatRouting};
use ironpet_shell_core::pet_records::{sheet_asset, PetRecord};
use ironpet_shell_core::tasks::{run_task_command, TaskCommand, TasksOutcome};

use crate::notifier::Notifier;
use crate::signal::Tx;

/// Whether "Show pet on screen" is on, for `Command::ReportPetShown`. `AppState` keeps it in step with its own `pet_shown`.
pub static PET_SHOWN: AtomicBool = AtomicBool::new(true);

pub enum Command {
    /// Tells the host whether this app shows the pet (`PET_SHOWN`), so a server with no pet window plays tricks on it.
    ReportPetShown,
    Send {
        /// The pet's chat, as `ChatRouting::key` names it: none unless two or more pets are on.
        agent: ChatKey,
        text: String,
        client_id: String,
        upload_ids: Vec<String>,
        /// The message this one answers.
        reply: Option<ironpet_shell_core::chat::ReplyTo>,
        /// Said aloud in a spoken conversation.
        spoken: bool,
    },
    Stop {
        agent: ChatKey,
    },
    /// The person pressed Stop on an item of the background work list.
    StopBackground {
        agent: ChatKey,
        id: String,
    },
    /// The person pressed Clear finished in the background work list.
    ClearBackground {
        agent: ChatKey,
    },
    /// The person allowed the one-time runtime download (`install`) or turned it down.
    Runtime {
        install: bool,
    },
    /// The person pressed Allow or Deny on a tool call that waits.
    Decide {
        agent: ChatKey,
        id: String,
        allow: bool,
    },
    /// The person picked, cleared or typed an answer of a question that waits. A `None` value clears the answer.
    AnswerForm {
        agent: ChatKey,
        id: String,
        answers: Vec<(String, Option<ironpet_shell_core::models::FormAnswer>)>,
    },
    /// The person pressed Submit on a question. `answers` holds the text typed and not sent yet.
    SubmitForm {
        agent: ChatKey,
        id: String,
        answers: Vec<(String, Option<ironpet_shell_core::models::FormAnswer>)>,
    },
    /// The person pressed Skip on a question.
    SkipForm {
        agent: ChatKey,
        id: String,
    },
    /// Read every pet's chat: a start, a poll or the person's refresh.
    RefreshChat,
    /// A `chat.item` or `chat.state` event arrived. It carries the `agentId` of the event, and none means the first pet's.
    RefreshChatOf(Option<String>),
    /// The host cannot replay events. Read every chat in full.
    ResyncChat,
    /// Read the pets of the host again, on start and when Settings changed one.
    RefreshPets,
    RefreshPet,
    Tasks(TaskCommand),
    Automations(AutomationCommand),
    /// The person connected to another server. Talk to it from now on, with nothing kept from the old one.
    UsePairing(Box<Pairing>),
    /// The host announced a bubble or an automation that needs approval. Look it up and show a notification.
    Announce(Announcement),
    /// The window shows this chat now, or none (`None`: closed, minimized, or on another section). A bubble that repeats the open chat
    /// gets no system notification.
    ChatOnScreen(Option<OpenChat>),
    /// The person pressed a button of a notification: send the press, then read the lists the press changes.
    Press(Press),
    /// A `desktop_agent.changed` event arrived: read the voice agent's view. Only a Mac server has one.
    RefreshDesktopAgent,
    /// The person pressed Yes, No, Stop or Resume of the voice agent. The view that follows arrives as an event.
    DesktopAgentAct(ironpet_shell_core::desktop_agent::Action),
    /// A `desktop_agent.changed` event named a part: read that part alone (`state`, `ink` or `chip`).
    RefreshDesktopAgentPart(&'static str),
    /// The x on the big message of the drawing. With `message_only` the marks stay.
    DesktopAgentClearInk { message_only: bool },
    /// The x on the task chip.
    DesktopAgentStopTask,
    /// The flame was dropped at a new spot, or the spot was reset (`None`).
    DesktopAgentFlameHome(Option<ironpet_shell_core::desktop_agent::FlameHome>),
    /// Read what waits for the person (`waiting::read`).
    RefreshWaiting,
    /// A `settings.changed` event arrived: read the background, the pet's name and the switches the window dresses itself with.
    RefreshChrome,
}

impl Command {
    /// Refreshes of one area are the same request. `None` for a command that carries data and must run as sent.
    fn refresh_key(&self) -> Option<usize> {
        match self {
            Command::RefreshChat => Some(0),
            Command::RefreshPet => Some(1),
            Command::Tasks(TaskCommand::Refresh) => Some(2),
            Command::Automations(AutomationCommand::Refresh) => Some(3),
            Command::RefreshPets => Some(4),
            Command::RefreshDesktopAgent => Some(5),
            Command::RefreshWaiting => Some(6),
            Command::RefreshDesktopAgentPart("ink") => Some(7),
            Command::RefreshDesktopAgentPart("chip") => Some(8),
            Command::RefreshDesktopAgentPart(_) => Some(9),
            Command::RefreshChrome => Some(10),
            _ => None,
        }
    }

    /// A read that can wait for its turn: the refreshes above and the read of one pet's chat.
    fn is_refresh(&self) -> bool {
        self.refresh_key().is_some() || matches!(self, Command::RefreshChatOf(_))
    }
}

/// Drops a refresh when the same refresh is already in the batch. Every chat event asks for a refresh, so a streaming reply queued
/// dozens of identical requests, enough to pass the host's limit of 5 requests a second per device.
pub fn coalesce(commands: Vec<Command>) -> Vec<Command> {
    let mut seen = [false; 11];
    // A read of every chat covers the read of one pet's.
    let all = commands.iter().any(|c| matches!(c, Command::RefreshChat));
    let mut of: Vec<Option<String>> = Vec::new();
    commands
        .into_iter()
        .filter(|c| {
            if let Command::RefreshChatOf(agent) = c {
                if all || of.contains(agent) {
                    return false;
                }
                of.push(agent.clone());
                return true;
            }
            match c.refresh_key() {
                Some(k) if seen[k] => false,
                Some(k) => {
                    seen[k] = true;
                    true
                }
                None => true,
            }
        })
        .collect()
}

/// The shortest time between two rounds of refreshes. Each piece of a streaming reply asks for one, and the host allows 5 requests a
/// second for the whole app.
const REFRESH_EVERY: Duration = Duration::from_millis(400);

/// Collects the commands that wait. Refreshes are held until `refresh_at`, so more of them become one. Any other command ends the wait.
fn gather(first: Command, commands: &Receiver<Command>, refresh_at: Instant) -> Vec<Command> {
    let mut only_refreshes = first.is_refresh();
    let mut batch = vec![first];
    while only_refreshes {
        match commands.recv_timeout(refresh_at.saturating_duration_since(Instant::now())) {
            Ok(next) => {
                only_refreshes = next.is_refresh();
                batch.push(next);
            }
            Err(_) => break,
        }
    }
    while let Ok(next) = commands.try_recv() {
        batch.push(next);
    }
    batch
}

// An update is sent once and read once, so the size of its largest variant costs nothing worth a Box.
#[allow(clippy::large_enum_variant)]
pub enum Update {
    /// The background, the pet's name and the switches the host has now.
    Chrome(Chrome),
    /// A `pet.trick` event for the pet this app shows: play the trick of that name.
    PetTrick(String),
    Pet {
        pet: Pet,
        sheet: Option<Arc<Sheet>>,
    },
    Chat {
        agent: ChatKey,
        snapshot: ChatSnapshot,
    },
    /// The pets the sidebar lists: the enabled ones whose chat the host serves, in number order, with the sheet of each pet's face.
    Pets {
        pets: Vec<PetRecord>,
        faces: Vec<(String, Arc<Sheet>)>,
    },
    SendDone {
        agent: ChatKey,
        client_id: String,
        result: Result<SendResult, String>,
    },
    /// The host is reachable or not.
    Connection {
        online: bool,
        detail: Option<String>,
    },
    /// The runtime download could not be started.
    RuntimeFailed(String),
    /// The host answered 429 and asked for `seconds` of quiet. It is up, so the chat stays online.
    Throttled {
        seconds: u64,
    },
    /// The host no longer knows the token. The app must be paired again.
    Unpaired,
    Tasks(TasksOutcome),
    Automations(AutomationsOutcome),
    /// The voice agent's view, as the Mac server published it.
    /// With the part it was read as: `ink`, `chip`, `state` or none for all of it.
    DesktopAgent(Option<&'static str>, ironpet_shell_core::desktop_agent::View),
    /// What waits for the person, read again.
    Waiting(ironpet_shell_core::waiting::Waiting),
}

/// The frames of every animation row of the sheet, ready to draw.
pub struct Sheet {
    rows: Vec<Vec<Arc<RenderImage>>>,
    /// The idle row's first frame as RGBA, for the tray icon. The drawn frames are BGRA.
    idle_rgba: Option<image::RgbaImage>,
    /// Different for every sheet made in this run, so a tray icon that was drawn from one sheet is drawn again for the next.
    id: u64,
}

impl Sheet {
    /// Which sheet this is, for telling two apart without comparing pixels.
    pub fn id(&self) -> u64 {
        self.id
    }

    pub fn frames(&self, row: &AtlasRow) -> Option<&[Arc<RenderImage>]> {
        self.rows
            .get(row.index as usize)
            .filter(|f| !f.is_empty())
            .map(Vec::as_slice)
    }

    /// The tray icon's source: the idle row's frame 0 in RGBA.
    pub fn idle_frame(&self) -> Option<ironpet_shell_core::menu_bar::Frame<'_>> {
        self.idle_rgba.as_ref().map(|image| ironpet_shell_core::menu_bar::Frame {
            rgba: image.as_raw(),
            width: image.width(),
            height: image.height(),
        })
    }

    /// Decodes a PNG or WebP atlas and cuts one image per frame. GPUI draws BGRA, so the channels are swapped here.
    pub fn decode(bytes: &[u8]) -> Result<Self, String> {
        Atlas::parse(bytes).map_err(|e| e.to_string())?;
        let rgba = image::load_from_memory(bytes)
            .map_err(|e| e.to_string())?
            .to_rgba8();
        Self::from_rgba(&rgba)
    }

    /// Cuts the frames from decoded pixels in the atlas layout.
    #[allow(unknown_lints, clippy::chunks_exact_to_as_chunks)]
    pub fn from_rgba(rgba: &image::RgbaImage) -> Result<Self, String> {
        let atlas = Atlas::new(rgba.width(), rgba.height()).map_err(|e| e.to_string())?;
        let animations = [
            AtlasRow::idle(),
            AtlasRow::run_right(),
            AtlasRow::run_left(),
            AtlasRow::waving(),
            AtlasRow::jumping(),
            AtlasRow::failed(),
            AtlasRow::waiting(),
            AtlasRow::running(),
            AtlasRow::review(),
        ];
        let mut rows = vec![Vec::new(); atlas.row_count() as usize];
        let idle_rgba = atlas
            .cell(&AtlasRow::idle(), 0)
            .map(|cell| image::imageops::crop_imm(rgba, cell.x, cell.y, CELL_WIDTH, CELL_HEIGHT).to_image());
        for row in animations {
            let mut frames = Vec::new();
            for frame in 0..row.frame_count() {
                let Some(cell) = atlas.cell(&row, frame) else {
                    break;
                };
                let mut part =
                    image::imageops::crop_imm(rgba, cell.x, cell.y, CELL_WIDTH, CELL_HEIGHT)
                        .to_image();
                for pixel in part.chunks_exact_mut(4) {
                    pixel.swap(0, 2);
                }
                frames.push(Arc::new(RenderImage::new(vec![image::Frame::new(part)])));
            }
            rows[row.index as usize] = frames;
        }
        static NEXT_ID: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
        let id = NEXT_ID.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        Ok(Self { rows, idle_rgba, id })
    }
}

pub struct Backend {
    pub commands: Sender<Command>,
    pub updates: Receiver<Update>,
}

/// Starts the threads. With no pairing the worker waits for `Command::UsePairing` and asks nobody.
pub fn start(pairing: Option<Pairing>, notifier: Notifier) -> Backend {
    let (command_tx, command_rx) = channel::<Command>();
    let (update_tx, update_rx) = crate::signal::wake_channel::<Update>();

    let stop = Arc::new(AtomicBool::new(false));
    if let Some(tools_pairing) = &pairing {
        // The tool channel stays open while the app runs, with or without a window.
        ironpet_shell_core::device_tools::service::global().start(tools_pairing);
        ironpet_shell_core::screen_history::service::global().start(tools_pairing);
    }
    if let Some(events_pairing) = pairing.clone() {
        let events_commands = command_tx.clone();
        let events_updates = update_tx.clone();
        let events_stop = stop.clone();
        thread::spawn(move || run_events(events_pairing, events_commands, events_updates, events_stop));
    }
    // The worker starts the event thread of a new pairing itself, so it keeps a sender and the stop flag of the current thread.
    let again = command_tx.clone();
    let again_updates = update_tx.clone();
    thread::spawn(move || run_worker(pairing, command_rx, update_tx, notifier, Restart { commands: again, updates: again_updates, stop }));

    let _ = command_tx.send(Command::RefreshPet);
    let _ = command_tx.send(Command::RefreshPets);
    let _ = command_tx.send(Command::RefreshChat);
    let _ = command_tx.send(Command::Tasks(TaskCommand::Refresh));
    let _ = command_tx.send(Command::Automations(AutomationCommand::Refresh));
    let _ = command_tx.send(Command::RefreshWaiting);
    Backend {
        commands: command_tx,
        updates: update_rx,
    }
}

/// The address of the client of an app with no pairing. Nothing listens there, and the worker sends nothing until it has a pairing.
pub(crate) const UNPAIRED_ADDRESS: &str = "http://127.0.0.1:1";

/// What the worker needs to replace the event thread when the person connects to another server.
struct Restart {
    commands: Sender<Command>,
    updates: Tx<Update>,
    /// Set to end the event thread that runs now.
    stop: Arc<AtomicBool>,
}

fn run_events(pairing: Pairing, commands: Sender<Command>, updates: Tx<Update>, stop: Arc<AtomicBool>) {
    let mut backoff = Duration::from_secs(1);
    let mut last: Option<(i64, String)> = None;
    loop {
        if stop.load(Ordering::SeqCst) {
            return;
        }
        let resume = last.as_ref().map(|(seq, epoch)| (*seq, epoch.as_str()));
        match EventStream::connect(&pairing.base_url, &pairing.trust(), &pairing.token, resume) {
            Err(EventError::Unauthorized) => {
                if !stop.load(Ordering::SeqCst) {
                    // The server no longer knows the token: the tool channel and its commands end too.
                    ironpet_shell_core::device_tools::service::global().close();
                    ironpet_shell_core::screen_history::service::global().close();
                    let _ = updates.send(Update::Unpaired);
                }
                return;
            }
            Err(EventError::RateLimited(seconds)) => {
                // Wait what the host asked for, not the short back-off, so the retries do not feed the limit.
                backoff = backoff.max(clamp_retry_after(seconds));
            }
            Err(_) => {}
            Ok(mut stream) => {
                backoff = Duration::from_secs(1);
                let mut epoch: Option<String> = None;
                // Events may have passed before the socket opened.
                let _ = commands.send(Command::RefreshChat);
                let _ = commands.send(Command::RefreshPet);
                let _ = commands.send(Command::RefreshPets);
                let _ = commands.send(Command::Tasks(TaskCommand::Refresh));
                let _ = commands.send(Command::Automations(AutomationCommand::Refresh));
                let _ = commands.send(Command::RefreshWaiting);
                let _ = commands.send(Command::RefreshDesktopAgent);
                // The host forgets whether this app shows the pet when the socket closes.
                let _ = commands.send(Command::ReportPetShown);
                loop {
                    // A stream of a server the app has left must not feed the new one's commands.
                    if stop.load(Ordering::SeqCst) {
                        return;
                    }
                    match stream.next(Duration::from_secs(30)) {
                        Ok(None) => continue,
                        Ok(Some(Event::Hello { epoch: e, .. })) => epoch = e,
                        Ok(Some(Event::Resumed { .. })) => {}
                        Ok(Some(Event::Resync { .. })) => {
                            let _ = commands.send(Command::ResyncChat);
                            let _ = commands.send(Command::RefreshPet);
                            let _ = commands.send(Command::RefreshPets);
                            let _ = commands.send(Command::Tasks(TaskCommand::Refresh));
                            let _ = commands.send(Command::Automations(AutomationCommand::Refresh));
                            let _ = commands.send(Command::RefreshWaiting);
                            let _ = commands.send(Command::RefreshDesktopAgent);
                        }
                        Ok(Some(Event::Changed { seq, kind, id, agent_id, part, at })) => {
                            if let Some(epoch) = &epoch {
                                last = Some((seq, epoch.clone()));
                            }
                            if kind == "pet.trick" {
                                // Before the `pet.` refresh below: a trick changes no state to read again.
                                let now = chrono::Utc::now().timestamp();
                                if let Some(name) = ironpet_shell_core::tricks::event_trick(&kind, id.as_deref(), agent_id.as_deref(), at.as_deref(), now) {
                                    let _ = updates.send(Update::PetTrick(name));
                                }
                            } else if kind.starts_with("chat.") {
                                let _ = commands.send(Command::RefreshChatOf(agent_id));
                            } else if kind.starts_with("pet.") || kind == "assets.changed" {
                                let _ = commands.send(Command::RefreshPet);
                            } else if kind == "suggestions.changed" {
                                let _ = commands.send(Command::Tasks(TaskCommand::Refresh));
                            } else if kind == "automations.changed" {
                                let _ =
                                    commands.send(Command::Automations(AutomationCommand::Refresh));
                            } else if kind == "desktop_agent.changed" {
                                let _ = commands.send(match part.as_deref() {
                                    Some("ink") => Command::RefreshDesktopAgentPart("ink"),
                                    Some("chip") => Command::RefreshDesktopAgentPart("chip"),
                                    Some("state") => Command::RefreshDesktopAgentPart("state"),
                                    _ => Command::RefreshDesktopAgent,
                                });
                            } else if kind == "settings.changed" {
                                // The flame's saved spot and the wake phrase are settings the view carries.
                                let _ = commands.send(Command::RefreshDesktopAgentPart("state"));
                                // The background and the pet's name show at once, whoever changed them.
                                let _ = commands.send(Command::RefreshChrome);
                            }
                            if ironpet_shell_core::waiting::event_refreshes(&kind) {
                                let _ = commands.send(Command::RefreshWaiting);
                            }
                            if let Some(announcement) = announcement_for_event(&kind, id.as_deref())
                            {
                                let _ = commands.send(Command::Announce(announcement));
                            }
                        }
                        Ok(Some(Event::Other)) => {}
                        Err(_) => break,
                    }
                }
            }
        }
        thread::sleep(backoff);
        backoff = (backoff * 2).min(Duration::from_secs(10));
    }
}

fn run_worker(
    pairing: Option<Pairing>,
    commands: Receiver<Command>,
    updates: Tx<Update>,
    notifier: Notifier,
    mut restart: Restart,
) {
    let mut client = match &pairing {
        Some(pairing) => Client::for_pairing(pairing),
        None => Client::new(UNPAIRED_ADDRESS, None),
    };
    let mut chats = ChatReader::default();
    let mut sheet_sha: Option<String> = None;
    let online: Cell<Option<bool>> = Cell::new(None);
    // After a 401 the worker waits for a new pairing. Any other command would only ask the old server again.
    let mut unpaired = pairing.is_none();
    let mut announced = Announced::new();
    let mut on_screen: Option<OpenChat> = None;
    let mut blocked_until: Option<Instant> = None;
    let mut last_refresh = Instant::now().checked_sub(REFRESH_EVERY).unwrap_or_else(Instant::now);

    let mut report = |result: &Result<(), String>, updates: &Tx<Update>| {
        let now = result.is_ok();
        if online.get() != Some(now) {
            online.set(Some(now));
            let _ = updates.send(Update::Connection {
                online: now,
                detail: result.clone().err(),
            });
        }
    };

    loop {
        // The host is polled every 20 s as well, in case an event was lost.
        // After a 429 the next poll waits for the quiet the host asked for, not for the full 20 s.
        let poll = blocked_until
            .map(|u| {
                u.saturating_duration_since(Instant::now())
                    .max(Duration::from_millis(1))
            })
            .unwrap_or(Duration::from_secs(20));
        let mut polled = false;
        let first = match commands.recv_timeout(poll) {
            Ok(c) => c,
            Err(RecvTimeoutError::Timeout) => {
                polled = true;
                Command::RefreshChat
            }
            Err(RecvTimeoutError::Disconnected) => return,
        };
        // After a 429 the host gets the quiet it asked for before the next request.
        if let Some(until) = blocked_until.take() {
            thread::sleep(until.saturating_duration_since(Instant::now()));
        }
        let mut batch = gather(first, &commands, last_refresh + REFRESH_EVERY);
        if batch.iter().any(Command::is_refresh) {
            last_refresh = Instant::now();
        }
        if polled {
            // A poll reads the pets too, in case one was turned on or off elsewhere.
            batch.push(Command::RefreshPets);
            batch.push(Command::RefreshWaiting);
        }
        for command in coalesce(batch) {
            if unpaired && !matches!(command, Command::UsePairing(_)) {
                continue;
            }
            match command {
                Command::UsePairing(next) => {
                    // The old server's chats, cursors, faces and quiet period mean nothing on the new one.
                    restart.stop.store(true, Ordering::SeqCst);
                    restart.stop = Arc::new(AtomicBool::new(false));
                    let (events_commands, events_updates, events_stop) = (restart.commands.clone(), restart.updates.clone(), restart.stop.clone());
                    let events_pairing = (*next).clone();
                    thread::spawn(move || run_events(events_pairing, events_commands, events_updates, events_stop));
                    ironpet_shell_core::device_tools::service::global().start(&next);
                    ironpet_shell_core::screen_history::service::global().start(&next);
                    client = Client::for_pairing(&next);
                    chats = ChatReader::default();
                    sheet_sha = None;
                    online.set(None);
                    unpaired = false;
                    announced = Announced::new();
                    blocked_until = None;
                    chats.refresh_pets(&client, &updates, &mut report, &mut blocked_until);
                    restart.commands.send(Command::RefreshPet).ok();
                    restart.commands.send(Command::Tasks(TaskCommand::Refresh)).ok();
                    restart.commands.send(Command::Automations(AutomationCommand::Refresh)).ok();
                    restart.commands.send(Command::RefreshWaiting).ok();
                }
                Command::Send {
                    agent,
                    text,
                    client_id,
                    upload_ids,
                    reply,
                    spoken,
                } => {
                    let outgoing = ironpet_shell_core::chat::Outgoing { client_id: client_id.clone(), text, upload_ids, reply, spoken };
                    let result = client.send_outgoing(&outgoing, agent.as_deref()).map_err(|e| e.to_string());
                    let _ = updates.send(Update::SendDone {
                        agent: agent.clone(),
                        client_id,
                        result,
                    });
                    chats.refresh(&client, &agent, &updates, &mut report, &mut blocked_until);
                }
                Command::Runtime { install } => {
                    let result = if install {
                        client.install_runtime()
                    } else {
                        client.decline_runtime()
                    };
                    if let Err(e) = result {
                        let _ = updates.send(Update::RuntimeFailed(e.to_string()));
                    }
                    chats.refresh_all(&client, &updates, &mut report, &mut blocked_until);
                }
                Command::Decide { agent, id, allow } => {
                    let _ = client.decide_approval(&id, allow, agent.as_deref());
                    chats.refresh(&client, &agent, &updates, &mut report, &mut blocked_until);
                }
                Command::AnswerForm { agent, id, answers } => {
                    let _ = client.answer_form(&id, &answers, agent.as_deref());
                    chats.refresh(&client, &agent, &updates, &mut report, &mut blocked_until);
                }
                Command::SubmitForm { agent, id, answers } => {
                    let _ = client.submit_form(&id, &answers, agent.as_deref());
                    chats.refresh(&client, &agent, &updates, &mut report, &mut blocked_until);
                }
                Command::SkipForm { agent, id } => {
                    let _ = client.skip_form(&id, agent.as_deref());
                    chats.refresh(&client, &agent, &updates, &mut report, &mut blocked_until);
                }
                Command::Stop { agent } => {
                    let _ = client.stop_chat(agent.as_deref());
                    chats.refresh(&client, &agent, &updates, &mut report, &mut blocked_until);
                }
                Command::StopBackground { agent, id } => {
                    let _ = client.stop_background(agent.as_deref(), &id);
                    chats.refresh(&client, &agent, &updates, &mut report, &mut blocked_until);
                }
                Command::ClearBackground { agent } => {
                    let _ = client.clear_finished_background(agent.as_deref());
                    chats.refresh(&client, &agent, &updates, &mut report, &mut blocked_until);
                }
                Command::Tasks(command) => {
                    let outcome = run_task_command(&client, command);
                    let _ = updates.send(Update::Tasks(outcome));
                }
                Command::Automations(command) => {
                    let outcome = run_automation_command(&client, command);
                    let _ = updates.send(Update::Automations(outcome));
                }
                Command::ChatOnScreen(open) => on_screen = open,
                Command::Announce(announcement) => {
                    announce(&client, &announcement, &mut announced, on_screen.as_ref(), &notifier)
                }
                Command::Press(press) => {
                    // The press, then the list again, which no longer holds what the press answered.
                    let (sent, waiting) = ironpet_shell_core::waiting::press_and_read(&client, &press);
                    if let Err(e) = sent {
                        eprintln!("ironpet: the button did not work: {e}");
                    }
                    if let Ok(waiting) = waiting {
                        let _ = updates.send(Update::Waiting(waiting));
                    }
                    // A press changes the automations and what the pet shows, so read both again.
                    restart.commands.send(Command::Automations(AutomationCommand::Refresh)).ok();
                }
                Command::ReportPetShown => {
                    // A host without the route answers 404, and then it plays tricks the old way.
                    let _ = client.report_pet_shown(PET_SHOWN.load(Ordering::Relaxed));
                }
                Command::RefreshWaiting => {
                    if let Ok(waiting) = ironpet_shell_core::waiting::read(&client) {
                        let _ = updates.send(Update::Waiting(waiting));
                    }
                }
                Command::RefreshChat => {
                    chats.refresh_all(&client, &updates, &mut report, &mut blocked_until)
                }
                Command::RefreshChatOf(agent_id) => {
                    // An id of a pet that is not listed is not ours to read.
                    if let Some(key) = chats.routing.event_key(agent_id.as_deref()) {
                        chats.refresh(&client, &key, &updates, &mut report, &mut blocked_until);
                    }
                }
                Command::ResyncChat => {
                    chats.cursors.clear();
                    chats.refresh_all(&client, &updates, &mut report, &mut blocked_until);
                }
                Command::RefreshChrome => {
                    if let Ok(settings) = client.settings() {
                        let _ = updates.send(Update::Chrome(Chrome::from_settings(&settings)));
                    }
                }
                Command::RefreshDesktopAgent => {
                    // A server that is not a Mac, or has the agent off, answers 503 or 403. That shows nothing.
                    if cfg!(target_os = "macos") {
                        if let Ok(view) = client.desktop_agent() {
                            let _ = updates.send(Update::DesktopAgent(None, view.for_this_computer()));
                        }
                    }
                }
                Command::RefreshDesktopAgentPart(part) => {
                    if cfg!(target_os = "macos") {
                        if let Ok(view) = client.desktop_agent_part(part) {
                            let _ = updates.send(Update::DesktopAgent(Some(part), view.for_this_computer()));
                        }
                    }
                }
                Command::DesktopAgentClearInk { message_only } => {
                    let _ = client.desktop_agent_clear_ink(message_only);
                }
                Command::DesktopAgentStopTask => {
                    let _ = client.desktop_agent_stop_task();
                }
                Command::DesktopAgentFlameHome(home) => {
                    let _ = client.desktop_agent_set_flame_home(home.as_ref());
                }
                Command::DesktopAgentAct(action) => {
                    let _ = client.desktop_agent_act(action);
                }
                Command::RefreshPets => {
                    chats.refresh_pets(&client, &updates, &mut report, &mut blocked_until)
                }
                Command::RefreshPet => match client.pet() {
                    Ok(pet) => {
                        let sheet = load_sheet(&client, &pet, &mut sheet_sha);
                        let _ = updates.send(Update::Pet { pet, sheet });
                        report(&Ok(()), &updates);
                    }
                    Err(e) if e.is_unauthorized() => {
                        let _ = updates.send(Update::Unpaired);
                        unpaired = true;
                    }
                    Err(e) if e.is_rate_limited() => {
                        limit(&e, &updates, &mut blocked_until);
                    }
                    Err(e) => report(&Err(e.to_string()), &updates),
                },
            }
        }
    }
}

/// The worker's side of the pets: which chats exist, the cursor of each and the faces already downloaded.
#[derive(Default)]
struct ChatReader {
    /// The `after` and `epoch` of the last read of each chat. Each pet has its own, since one is a position in that chat.
    cursors: HashMap<ChatKey, (i64, String)>,
    routing: ChatRouting,
    /// The pets the host lists, whatever their chat answered.
    records: Vec<PetRecord>,
    /// Pets whose chat the host does not serve (`unavailable`), left out until the pets are read again.
    unavailable: HashSet<String>,
    /// The faces already cut, by the sha of the sheet.
    sheets: HashMap<String, Arc<Sheet>>,
}

impl ChatReader {
    fn refresh_all(
        &mut self,
        client: &Client,
        updates: &Tx<Update>,
        report: &mut impl FnMut(&Result<(), String>, &Tx<Update>),
        blocked_until: &mut Option<Instant>,
    ) {
        for key in self.routing.keys() {
            self.refresh(client, &key, updates, report, blocked_until);
        }
    }

    fn refresh(
        &mut self,
        client: &Client,
        key: &ChatKey,
        updates: &Tx<Update>,
        report: &mut impl FnMut(&Result<(), String>, &Tx<Update>),
        blocked_until: &mut Option<Instant>,
    ) {
        let after = self.cursors.get(key).map(|(seq, epoch)| (*seq, epoch.as_str()));
        match client.chat(after, key.as_deref()) {
            Ok(snapshot) => {
                if let (Some(seq), Some(epoch)) = (snapshot.seq, snapshot.epoch.clone()) {
                    self.cursors.insert(key.clone(), (seq, epoch));
                }
                let _ = updates.send(Update::Chat { agent: key.clone(), snapshot });
                report(&Ok(()), updates);
            }
            Err(e) if e.is_unauthorized() => {
                let _ = updates.send(Update::Unpaired);
            }
            Err(e) if e.is_rate_limited() => limit(&e, updates, blocked_until),
            // A host that is not a Mac may not serve a pet's chat. That pet is not listed.
            Err(e) if e.is_unavailable() && key.is_some() => {
                if let Some(id) = key {
                    self.unavailable.insert(id.clone());
                }
                // The chats to read changed, and a single pet left has its chat read now.
                if self.publish(client, updates) {
                    self.refresh_all(client, updates, report, blocked_until);
                }
            }
            Err(e) => report(&Err(e.to_string()), updates),
        }
    }

    /// Reads the pets of the host and the face of each one.
    fn refresh_pets(
        &mut self,
        client: &Client,
        updates: &Tx<Update>,
        report: &mut impl FnMut(&Result<(), String>, &Tx<Update>),
        blocked_until: &mut Option<Instant>,
    ) {
        match client.pet_records() {
            Ok(records) => {
                self.records = records;
                // A pet gets one probe of its chat before it is listed, and a pet the host did not serve is probed again on every
                // read of the pets. A pet whose chat starts late (an agent still launching) appears once and stays.
                if !self.probe_unlisted(client, updates, blocked_until) {
                    return;
                }
                // New chats to read when the pets changed.
                if self.publish(client, updates) {
                    self.refresh_all(client, updates, report, blocked_until);
                }
            }
            Err(e) if e.is_unauthorized() => {
                let _ = updates.send(Update::Unpaired);
            }
            Err(e) if e.is_rate_limited() => limit(&e, updates, blocked_until),
            // A host with no pet records has the one chat, which the single Chat row shows.
            Err(_) => {}
        }
    }

    /// Asks the host for the chat of every enabled pet that is not listed yet, when there are two or more pets. A pet whose chat
    /// answers is listed, and one that answers `unavailable` is left out until the next read. An error of any other kind does not
    /// hide the pet. False when the host said to stop (unpaired or rate limited).
    fn probe_unlisted(&mut self, client: &Client, updates: &Tx<Update>, blocked_until: &mut Option<Instant>) -> bool {
        let pets = sidebar_pets(&self.records);
        self.unavailable.retain(|id| pets.iter().any(|p| &p.id == id));
        if pets.len() < 2 {
            self.unavailable.clear();
            return true;
        }
        for pet in pets.iter().filter(|p| !self.routing.contains(&p.id)) {
            match client.chat(None, Some(&pet.id)) {
                Ok(_) => {
                    self.unavailable.remove(&pet.id);
                }
                Err(e) if e.is_unauthorized() => {
                    let _ = updates.send(Update::Unpaired);
                    return false;
                }
                Err(e) if e.is_rate_limited() => {
                    limit(&e, updates, blocked_until);
                    return false;
                }
                Err(e) if e.is_unavailable() => {
                    self.unavailable.insert(pet.id.clone());
                }
                Err(_) => {
                    self.unavailable.remove(&pet.id);
                }
            }
        }
        true
    }

    /// Sends the pets that have a chat. True when the chats to read are not the ones read before.
    fn publish(&mut self, client: &Client, updates: &Tx<Update>) -> bool {
        let mut pets = sidebar_pets(&self.records);
        pets.retain(|p| !self.unavailable.contains(&p.id));
        let routing = ChatRouting::new(&pets);
        let changed = routing != self.routing;
        if changed {
            // The keys of the chats changed, so every cursor is a position in another chat.
            self.cursors.clear();
        }
        self.routing = routing;
        let mut faces = Vec::new();
        if self.routing.multi() {
            if let Ok(assets) = client.asset_manifest() {
                for pet in &pets {
                    let Some(asset) = sheet_asset(pet.pet.as_deref(), &assets) else {
                        continue;
                    };
                    if !self.sheets.contains_key(&asset.sha256) {
                        let sheet = client
                            .download_asset(&asset.sha256)
                            .ok()
                            .and_then(|bytes| Sheet::decode(&bytes).ok());
                        if let Some(sheet) = sheet {
                            self.sheets.insert(asset.sha256.clone(), Arc::new(sheet));
                        }
                    }
                    if let Some(sheet) = self.sheets.get(&asset.sha256) {
                        faces.push((pet.id.clone(), Arc::clone(sheet)));
                    }
                }
            }
        }
        let _ = updates.send(Update::Pets { pets, faces });
        changed
    }
}

/// Tells the windows the host asked for quiet, and holds back the next request for that long.
fn limit(e: &ClientError, updates: &Tx<Update>, blocked_until: &mut Option<Instant>) {
    let wait = e.retry_after().unwrap_or(Duration::from_secs(5));
    let _ = updates.send(Update::Throttled {
        seconds: wait.as_secs(),
    });
    *blocked_until = Some(Instant::now() + wait);
}

/// The notification for a bubble the host announced, once. A bubble that repeats the open chat gets none, and it still counts as
/// announced: the person has seen it in the chat, so closing the window later does not bring it back as a notification.
fn bubble_notification(bubble: &Bubble, announced: &mut Announced, open: Option<&OpenChat>) -> Option<NotificationRequest> {
    announced.first_time("bubble", &bubble.id).then(|| open_chat_shows(bubble, open).then(|| request_for_bubble(bubble))).flatten()
}

/// Looks up what the host announced and shows one notification for it, once.
fn announce(
    client: &Client,
    announcement: &Announcement,
    announced: &mut Announced,
    open: Option<&OpenChat>,
    notifier: &Notifier,
) {
    let request = match announcement {
        Announcement::Bubble(id) => {
            let Ok(bubbles) = client.bubbles() else {
                return;
            };
            // A bubble that already went away has nothing to show.
            let Some(bubble) = bubbles.iter().find(|b| &b.id == id) else {
                return;
            };
            bubble_notification(bubble, announced, open)
        }
        Announcement::NeedsApproval(id) => {
            let Ok(automation) = client.automation(id) else {
                return;
            };
            // Approve and Reject go on the notification for the app on the server's own computer and for any paired desktop app.
            let here = client.device_me().map(|me| me.may_act()).unwrap_or(false);
            announced
                .first_time("approval", id)
                .then(|| request_for_approval(&automation, here))
        }
    };
    if let Some(request) = request {
        // The system call can block, such as macOS looking up the app's bundle. The worker must keep serving the windows meanwhile.
        let notifier = Arc::clone(notifier);
        thread::spawn(move || notifier(request));
    }
}

/// Downloads the sheet the host names, once per content hash. `None` means keep the sheet the window already has.
fn load_sheet(client: &Client, pet: &Pet, current: &mut Option<String>) -> Option<Arc<Sheet>> {
    let id = pet.sprite.as_deref()?;
    let asset = client
        .asset_manifest()
        .ok()?
        .into_iter()
        .find(|a| a.id == id)?;
    if current.as_deref() == Some(asset.sha256.as_str()) {
        return None;
    }
    let bytes = client.download_asset(&asset.sha256).ok()?;
    match Sheet::decode(&bytes) {
        Ok(sheet) => {
            *current = Some(asset.sha256);
            Some(Arc::new(sheet))
        }
        Err(e) => {
            eprintln!("ironpet: cannot read the pet sheet: {e}");
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader, Read, Write};
    use std::net::TcpListener;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::Mutex;

    fn bubble_of(id: &str) -> Bubble {
        Bubble {
            id: id.into(),
            title: "Water the plants".into(),
            subtitle: None,
            body: None,
            lines: vec![],
            notification_id: None,
            agent_id: None,
            actions: vec![],
        }
    }

    #[test]
    fn a_bubble_of_the_open_chat_sends_no_notification_and_counts_as_announced() {
        let open = OpenChat { agent: None, approval_ids: vec![] };
        let mut announced = Announced::new();
        let chat = bubble_of("chat");
        assert!(bubble_notification(&chat, &mut announced, Some(&open)).is_none());
        // Closing the window later does not bring the same bubble back as a notification.
        assert!(bubble_notification(&chat, &mut announced, None).is_none());
    }

    #[test]
    fn any_other_bubble_or_a_closed_window_notifies_once() {
        let open = OpenChat { agent: None, approval_ids: vec![] };
        let mut announced = Announced::new();
        assert!(bubble_notification(&bubble_of("automation:water"), &mut announced, Some(&open)).is_some());
        assert!(bubble_notification(&bubble_of("automation:water"), &mut announced, Some(&open)).is_none(), "once");
        assert!(bubble_notification(&bubble_of("chat"), &mut announced, None).is_some(), "the window is closed");
    }

    /// A host with two pets whose chats answer, recording each request line with its body.
    fn host(records: &'static str) -> (String, Arc<Mutex<Vec<String>>>) {
        host_with(records, Arc::new(AtomicBool::new(true)))
    }

    /// The same host, whose chat of `agent-2` answers `unavailable` until `second_serves` is set.
    fn host_with(records: &'static str, second_serves: Arc<AtomicBool>) -> (String, Arc<Mutex<Vec<String>>>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let seen = Arc::new(Mutex::new(Vec::new()));
        let log = seen.clone();
        thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { return };
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                let mut length = 0usize;
                loop {
                    let mut h = String::new();
                    reader.read_line(&mut h).unwrap();
                    if h.trim().is_empty() {
                        break;
                    }
                    if let Some((k, v)) = h.split_once(':') {
                        if k.eq_ignore_ascii_case("content-length") {
                            length = v.trim().parse().unwrap_or(0);
                        }
                    }
                }
                let mut body = vec![0u8; length];
                reader.read_exact(&mut body).unwrap();
                let line = line.trim_end().to_string();
                let hidden = line.starts_with("GET /v1/chat/current") && line.contains("agentId=agent-2") && !second_serves.load(Ordering::SeqCst);
                let answer = if hidden {
                    r#"{"error":{"code":"unavailable","message":"not running"}}"#.to_string()
                } else if line.starts_with("GET /v1/agent-records") {
                    records.to_string()
                } else if line.starts_with("GET /v1/chat/current") {
                    r#"{"items":[],"running":false,"seq":1,"epoch":"e1"}"#.to_string()
                } else if line.starts_with("POST /v1/chat/current/messages") {
                    r#"{"outcome":"started"}"#.to_string()
                } else {
                    "{}".to_string()
                };
                log.lock().unwrap().push(format!("{line} {}", String::from_utf8_lossy(&body)));
                let reply = format!(
                    "HTTP/1.1 {} X\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{answer}",
                    if hidden { 503 } else { 200 },
                    answer.len()
                );
                let mut out = stream;
                let _ = out.write_all(reply.as_bytes());
            }
        });
        (url, seen)
    }

    fn pairing(url: &str) -> Pairing {
        Pairing {
            base_url: url.to_string(),
            token: "tok".into(),
            device_id: "d1".into(),
            node_id: None,
            host_name: None,
            fingerprint: None,
            pairing_id: None,
        }
    }

    fn wait_for(seen: &Arc<Mutex<Vec<String>>>, needle: &str) -> bool {
        for _ in 0..100 {
            if seen.lock().unwrap().iter().any(|l| l.contains(needle)) {
                return true;
            }
            thread::sleep(Duration::from_millis(50));
        }
        false
    }

    const TWO_PETS: &str = r#"{"agents":[{"id":"agent-1","number":1,"name":"Ghost","agentCli":"claude","enabled":true},{"id":"agent-2","number":2,"name":"Bunny","agentCli":"claude","enabled":true}]}"#;
    const ONE_PET: &str = r#"{"agents":[{"id":"agent-1","number":1,"name":"Ghost","agentCli":"claude","enabled":true},{"id":"agent-2","number":2,"name":"Bunny","agentCli":"claude","enabled":false}]}"#;

    #[test]
    fn with_two_pets_every_chat_request_names_its_pet_and_a_send_to_bunny_carries_agent_id() {
        let (url, seen) = host(TWO_PETS);
        let backend = start(Some(pairing(&url)), Arc::new(|_| {}));
        assert!(wait_for(&seen, "GET /v1/chat/current?agentId=agent-2"), "{:?}", seen.lock().unwrap());
        assert!(wait_for(&seen, "GET /v1/chat/current?agentId=agent-1"), "{:?}", seen.lock().unwrap());
        backend
            .commands
            .send(Command::Send { agent: Some("agent-2".into()), text: "hi bunny".into(), client_id: "c1".into(), upload_ids: vec![], reply: None, spoken: false })
            .unwrap();
        assert!(wait_for(&seen, "POST /v1/chat/current/messages?agentId=agent-2"), "{:?}", seen.lock().unwrap());
        let lines = seen.lock().unwrap().clone();
        let send = lines.iter().find(|l| l.starts_with("POST /v1/chat/current/messages")).unwrap();
        assert!(send.contains(r#""agentId":"agent-2""#) && send.contains("hi bunny"), "{send}");
        // Each pet's chat is read from its own cursor: the second read of Bunny's chat names Bunny's.
        let reads: Vec<_> = lines.iter().filter(|l| l.contains("after=1&epoch=e1")).collect();
        assert!(reads.iter().all(|l| l.contains("agentId=")), "{reads:?}");
        // The updates name the pets and carry each chat with its pet.
        let mut agents = Vec::new();
        let mut pets = None;
        while let Ok(update) = backend.updates.recv_timeout(Duration::from_millis(500)) {
            match update {
                Update::Chat { agent, .. } => agents.push(agent),
                Update::Pets { pets: list, .. } => pets = Some(list.into_iter().map(|p| p.name).collect::<Vec<_>>()),
                _ => {}
            }
        }
        assert_eq!(pets, Some(vec!["Ghost".to_string(), "Bunny".to_string()]));
        assert!(agents.contains(&Some("agent-2".to_string())) && agents.contains(&Some("agent-1".to_string())), "{agents:?}");
        assert!(!agents.contains(&None) || agents.iter().filter(|a| a.is_none()).count() <= 1, "only the read before the pets were known");
    }

    /// Two enabled pets, the second one's chat not served at first (its agent is still launching): the sidebar gets one pet, then
    /// two once the chat answers, and the second never drops out again. No update lists two pets and then one.
    #[test]
    fn a_pet_whose_chat_starts_late_is_listed_once_it_answers_and_stays() {
        let serves = Arc::new(AtomicBool::new(false));
        let (url, seen) = host_with(TWO_PETS, serves.clone());
        let backend = start(Some(pairing(&url)), Arc::new(|_| {}));
        assert!(wait_for(&seen, "GET /v1/chat/current?agentId=agent-2"), "{:?}", seen.lock().unwrap());
        thread::sleep(Duration::from_millis(300));
        serves.store(true, Ordering::SeqCst);
        backend.commands.send(Command::RefreshPets).unwrap();
        thread::sleep(Duration::from_millis(500));
        for _ in 0..3 {
            backend.commands.send(Command::RefreshPets).unwrap();
            thread::sleep(Duration::from_millis(300));
        }
        let mut counts = Vec::new();
        while let Ok(update) = backend.updates.recv_timeout(Duration::from_millis(500)) {
            if let Update::Pets { pets, .. } = update {
                counts.push(pets.len());
            }
        }
        assert_eq!(counts.first(), Some(&1), "the late pet is not listed before its chat answers: {counts:?}");
        assert_eq!(counts.last(), Some(&2), "and is listed after: {counts:?}");
        let two = counts.iter().position(|&n| n == 2).expect("two pets were published");
        assert!(counts[two..].iter().all(|&n| n == 2), "the second pet does not drop out again: {counts:?}");
        assert!(!counts[..two].contains(&2));
    }

    /// A `settings.changed` event sends this command: the worker reads the settings and publishes the chrome at once.
    #[test]
    fn a_settings_read_publishes_the_chrome() {
        let (url, seen) = host(ONE_PET);
        let backend = start(Some(pairing(&url)), Arc::new(|_| {}));
        backend.commands.send(Command::RefreshChrome).unwrap();
        assert!(wait_for(&seen, "GET /v1/settings"), "{:?}", seen.lock().unwrap());
        let mut got = false;
        while let Ok(update) = backend.updates.recv_timeout(Duration::from_millis(800)) {
            if matches!(update, Update::Chrome(_)) {
                got = true;
                break;
            }
        }
        assert!(got, "the chrome was published");
        assert!(matches!(coalesce(vec![Command::RefreshChrome, Command::RefreshChrome]).as_slice(), [Command::RefreshChrome]));
    }

    #[test]
    fn an_app_with_no_pairing_asks_nobody_until_it_is_given_one_and_then_reads_the_new_server() {
        let (old_url, old_seen) = host(ONE_PET);
        let (new_url, new_seen) = host(TWO_PETS);
        let backend = start(None, Arc::new(|_| {}));
        thread::sleep(Duration::from_millis(300));
        assert!(old_seen.lock().unwrap().is_empty() && new_seen.lock().unwrap().is_empty());
        backend.commands.send(Command::UsePairing(Box::new(pairing(&old_url)))).unwrap();
        assert!(wait_for(&old_seen, "GET /v1/agent-records"), "{:?}", old_seen.lock().unwrap());
        // A second pairing replaces the first: the new server is read, and the old one is not asked again for the chat.
        backend.commands.send(Command::UsePairing(Box::new(pairing(&new_url)))).unwrap();
        assert!(wait_for(&new_seen, "GET /v1/chat/current?agentId=agent-2"), "{:?}", new_seen.lock().unwrap());
        let before = old_seen.lock().unwrap().len();
        backend.commands.send(Command::RefreshChat).unwrap();
        thread::sleep(Duration::from_millis(800));
        assert_eq!(old_seen.lock().unwrap().len(), before, "the old server is not asked again");
    }

    #[test]
    fn with_one_pet_no_chat_request_carries_agent_id() {
        let (url, seen) = host(ONE_PET);
        let backend = start(Some(pairing(&url)), Arc::new(|_| {}));
        assert!(wait_for(&seen, "GET /v1/agent-records"));
        backend
            .commands
            .send(Command::Send { agent: None, text: "hi".into(), client_id: "c1".into(), upload_ids: vec![], reply: None, spoken: false })
            .unwrap();
        assert!(wait_for(&seen, "POST /v1/chat/current/messages"));
        thread::sleep(Duration::from_millis(300));
        let lines = seen.lock().unwrap().clone();
        let chat: Vec<_> = lines.iter().filter(|l| l.contains("/v1/chat/")).collect();
        assert!(!chat.is_empty());
        assert!(chat.iter().all(|l| !l.contains("agentId")), "{chat:?}");
    }

    #[test]
    fn a_read_of_every_chat_covers_the_reads_of_single_pets_and_equal_events_collapse() {
        let kept = coalesce(vec![
            Command::RefreshChatOf(Some("agent-2".into())),
            Command::RefreshChatOf(Some("agent-2".into())),
            Command::RefreshChatOf(None),
            Command::RefreshChatOf(Some("agent-2".into())),
        ]);
        assert_eq!(kept.len(), 2);
        let kept = coalesce(vec![Command::RefreshChatOf(Some("agent-2".into())), Command::RefreshChat, Command::RefreshPets, Command::RefreshPets]);
        assert!(matches!(kept.as_slice(), [Command::RefreshChat, Command::RefreshPets]));
        // A burst of the voice agent's events is one read of its view, and an action is never dropped.
        let kept = coalesce(vec![
            Command::RefreshDesktopAgent,
            Command::DesktopAgentAct(ironpet_shell_core::desktop_agent::Action::Approve),
            Command::RefreshDesktopAgent,
        ]);
        assert!(matches!(kept.as_slice(), [Command::RefreshDesktopAgent, Command::DesktopAgentAct(_)]));
    }

    #[test]
    fn refreshes_wait_for_their_turn_and_a_message_does_not() {
        let (tx, rx) = channel();
        let sender = tx.clone();
        thread::spawn(move || {
            for _ in 0..5 {
                let _ = sender.send(Command::RefreshChat);
                thread::sleep(Duration::from_millis(20));
            }
        });
        let start = Instant::now();
        let batch = gather(Command::RefreshChat, &rx, start + Duration::from_millis(400));
        assert!(start.elapsed() >= Duration::from_millis(400));
        assert_eq!(batch.len(), 6);
        assert_eq!(coalesce(batch).len(), 1, "one request for the whole wait");

        tx.send(Command::Stop { agent: None }).unwrap();
        let start = Instant::now();
        let batch = gather(Command::RefreshChat, &rx, start + Duration::from_secs(20));
        assert!(start.elapsed() < Duration::from_secs(5), "a command of the person goes out at once");
        assert_eq!(batch.len(), 2);
    }

    #[test]
    fn with_no_command_the_worker_does_not_wake() {
        // An idle worker sleeps in `recv_timeout` until a command arrives or its 20 s poll passes. It does not look more often.
        let (tx, rx) = channel::<Command>();
        let started = Instant::now();
        assert!(matches!(rx.recv_timeout(Duration::from_millis(300)), Err(RecvTimeoutError::Timeout)));
        assert!(started.elapsed() >= Duration::from_millis(300));
        // A command that is not a refresh is handed over without waiting for the next round.
        let batch = gather(Command::Stop { agent: None }, &rx, Instant::now() + Duration::from_secs(20));
        assert_eq!(batch.len(), 1);
        drop(tx);
    }
}
