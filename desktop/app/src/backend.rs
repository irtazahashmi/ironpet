//! The threads that talk to the host. The window code never blocks on the network: it sends a `Command` and reads `Update`s.

use std::sync::mpsc::{channel, Receiver, RecvTimeoutError, Sender};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use gpui::RenderImage;
use ironpet_shell_core::atlas::{Atlas, AtlasRow, CELL_HEIGHT, CELL_WIDTH};
use ironpet_shell_core::automations::{
    run_automation_command, AutomationCommand, AutomationsOutcome,
};
use ironpet_shell_core::client::{clamp_retry_after, Client, ClientError};
use ironpet_shell_core::events::{Event, EventError, EventStream};
use ironpet_shell_core::models::{ChatSnapshot, Pet, SendResult};
use ironpet_shell_core::notify::{
    announcement_for_event, request_for_approval, request_for_bubble, Announced, Announcement,
};
use ironpet_shell_core::pairing::Pairing;
use ironpet_shell_core::tasks::{run_task_command, TaskCommand, TasksOutcome};

use crate::notifier::Notifier;

pub enum Command {
    Send {
        text: String,
        client_id: String,
        upload_ids: Vec<String>,
    },
    Stop,
    /// The person allowed the one-time runtime download (`install`) or turned it down.
    Runtime {
        install: bool,
    },
    /// The person pressed Allow or Deny on a tool call that waits.
    Decide {
        id: String,
        allow: bool,
    },
    /// A `chat.item` or `chat.state` event arrived, or the person asked for a refresh.
    RefreshChat,
    /// The host cannot replay events. Read the chat in full.
    ResyncChat,
    RefreshPet,
    Tasks(TaskCommand),
    Automations(AutomationCommand),
    /// The host announced a bubble or an automation that needs approval. Look it up and show a notification.
    Announce(Announcement),
}

impl Command {
    /// Refreshes of one area are the same request. `None` for a command that carries data and must run as sent.
    fn refresh_key(&self) -> Option<usize> {
        match self {
            Command::RefreshChat => Some(0),
            Command::RefreshPet => Some(1),
            Command::Tasks(TaskCommand::Refresh) => Some(2),
            Command::Automations(AutomationCommand::Refresh) => Some(3),
            _ => None,
        }
    }
}

/// Drops a refresh when the same refresh is already in the batch. Every chat event asks for a refresh, so a streaming reply queued
/// dozens of identical requests, enough to pass the host's limit of 5 requests a second per device.
pub fn coalesce(commands: Vec<Command>) -> Vec<Command> {
    let mut seen = [false; 4];
    commands
        .into_iter()
        .filter(|c| match c.refresh_key() {
            Some(k) if seen[k] => false,
            Some(k) => {
                seen[k] = true;
                true
            }
            None => true,
        })
        .collect()
}

// An update is sent once and read once, so the size of its largest variant costs nothing worth a Box.
#[allow(clippy::large_enum_variant)]
pub enum Update {
    Pet {
        pet: Pet,
        sheet: Option<Arc<Sheet>>,
    },
    Chat(ChatSnapshot),
    SendDone {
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
}

/// The frames of every animation row of the sheet, ready to draw.
pub struct Sheet {
    rows: Vec<Vec<Arc<RenderImage>>>,
}

impl Sheet {
    pub fn frames(&self, row: &AtlasRow) -> Option<&[Arc<RenderImage>]> {
        self.rows
            .get(row.index as usize)
            .filter(|f| !f.is_empty())
            .map(Vec::as_slice)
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
        Ok(Self { rows })
    }
}

pub struct Backend {
    pub commands: Sender<Command>,
    pub updates: Receiver<Update>,
}

pub fn start(pairing: Pairing, notifier: Notifier) -> Backend {
    let (command_tx, command_rx) = channel::<Command>();
    let (update_tx, update_rx) = channel::<Update>();

    let events_commands = command_tx.clone();
    let events_updates = update_tx.clone();
    let events_pairing = pairing.clone();
    thread::spawn(move || run_events(events_pairing, events_commands, events_updates));
    thread::spawn(move || run_worker(pairing, command_rx, update_tx, notifier));

    let _ = command_tx.send(Command::RefreshPet);
    let _ = command_tx.send(Command::RefreshChat);
    let _ = command_tx.send(Command::Tasks(TaskCommand::Refresh));
    let _ = command_tx.send(Command::Automations(AutomationCommand::Refresh));
    Backend {
        commands: command_tx,
        updates: update_rx,
    }
}

fn run_events(pairing: Pairing, commands: Sender<Command>, updates: Sender<Update>) {
    let mut backoff = Duration::from_secs(1);
    let mut last: Option<(i64, String)> = None;
    loop {
        let resume = last.as_ref().map(|(seq, epoch)| (*seq, epoch.as_str()));
        match EventStream::connect(&pairing.base_url, &pairing.token, resume) {
            Err(EventError::Unauthorized) => {
                let _ = updates.send(Update::Unpaired);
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
                let _ = commands.send(Command::Tasks(TaskCommand::Refresh));
                let _ = commands.send(Command::Automations(AutomationCommand::Refresh));
                loop {
                    match stream.next(Duration::from_secs(30)) {
                        Ok(None) => continue,
                        Ok(Some(Event::Hello { epoch: e, .. })) => epoch = e,
                        Ok(Some(Event::Resumed { .. })) => {}
                        Ok(Some(Event::Resync { .. })) => {
                            let _ = commands.send(Command::ResyncChat);
                            let _ = commands.send(Command::RefreshPet);
                            let _ = commands.send(Command::Tasks(TaskCommand::Refresh));
                            let _ = commands.send(Command::Automations(AutomationCommand::Refresh));
                        }
                        Ok(Some(Event::Changed { seq, kind, id })) => {
                            if let Some(epoch) = &epoch {
                                last = Some((seq, epoch.clone()));
                            }
                            if kind.starts_with("chat.") {
                                let _ = commands.send(Command::RefreshChat);
                            } else if kind.starts_with("pet.") || kind == "assets.changed" {
                                let _ = commands.send(Command::RefreshPet);
                            } else if kind == "suggestions.changed" {
                                let _ = commands.send(Command::Tasks(TaskCommand::Refresh));
                            } else if kind == "automations.changed" {
                                let _ =
                                    commands.send(Command::Automations(AutomationCommand::Refresh));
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
    pairing: Pairing,
    commands: Receiver<Command>,
    updates: Sender<Update>,
    notifier: Notifier,
) {
    let client = Client::new(&pairing.base_url, Some(pairing.token.clone()));
    let mut cursor: Option<(i64, String)> = None;
    let mut sheet_sha: Option<String> = None;
    let mut online: Option<bool> = None;
    let mut announced = Announced::new();
    let mut blocked_until: Option<Instant> = None;

    let mut report = |result: &Result<(), String>, updates: &Sender<Update>| {
        let now = result.is_ok();
        if online != Some(now) {
            online = Some(now);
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
        let first = match commands.recv_timeout(poll) {
            Ok(c) => c,
            Err(RecvTimeoutError::Timeout) => Command::RefreshChat,
            Err(RecvTimeoutError::Disconnected) => return,
        };
        // After a 429 the host gets the quiet it asked for before the next request.
        if let Some(until) = blocked_until.take() {
            thread::sleep(until.saturating_duration_since(Instant::now()));
        }
        let mut batch = vec![first];
        while let Ok(next) = commands.try_recv() {
            batch.push(next);
        }
        for command in coalesce(batch) {
            match command {
                Command::Send {
                    text,
                    client_id,
                    upload_ids,
                } => {
                    let result = client
                        .send_message(&text, &client_id, &upload_ids)
                        .map_err(|e| e.to_string());
                    let _ = updates.send(Update::SendDone { client_id, result });
                    refresh_chat(
                        &client,
                        &mut cursor,
                        &updates,
                        &mut report,
                        &mut blocked_until,
                    );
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
                    refresh_chat(
                        &client,
                        &mut cursor,
                        &updates,
                        &mut report,
                        &mut blocked_until,
                    );
                }
                Command::Decide { id, allow } => {
                    let _ = client.decide_approval(&id, allow);
                    refresh_chat(
                        &client,
                        &mut cursor,
                        &updates,
                        &mut report,
                        &mut blocked_until,
                    );
                }
                Command::Stop => {
                    let _ = client.stop_chat();
                    refresh_chat(
                        &client,
                        &mut cursor,
                        &updates,
                        &mut report,
                        &mut blocked_until,
                    );
                }
                Command::Tasks(command) => {
                    let outcome = run_task_command(&client, command);
                    let _ = updates.send(Update::Tasks(outcome));
                }
                Command::Automations(command) => {
                    let outcome = run_automation_command(&client, command);
                    let _ = updates.send(Update::Automations(outcome));
                }
                Command::Announce(announcement) => {
                    announce(&client, &announcement, &mut announced, &notifier)
                }
                Command::RefreshChat => refresh_chat(
                    &client,
                    &mut cursor,
                    &updates,
                    &mut report,
                    &mut blocked_until,
                ),
                Command::ResyncChat => {
                    cursor = None;
                    refresh_chat(
                        &client,
                        &mut cursor,
                        &updates,
                        &mut report,
                        &mut blocked_until,
                    );
                }
                Command::RefreshPet => match client.pet() {
                    Ok(pet) => {
                        let sheet = load_sheet(&client, &pet, &mut sheet_sha);
                        let _ = updates.send(Update::Pet { pet, sheet });
                        report(&Ok(()), &updates);
                    }
                    Err(e) if e.is_unauthorized() => {
                        let _ = updates.send(Update::Unpaired);
                        return;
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

/// Tells the windows the host asked for quiet, and holds back the next request for that long.
fn limit(e: &ClientError, updates: &Sender<Update>, blocked_until: &mut Option<Instant>) {
    let wait = e.retry_after().unwrap_or(Duration::from_secs(5));
    let _ = updates.send(Update::Throttled {
        seconds: wait.as_secs(),
    });
    *blocked_until = Some(Instant::now() + wait);
}

/// Looks up what the host announced and shows one notification for it, once.
fn announce(
    client: &Client,
    announcement: &Announcement,
    announced: &mut Announced,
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
            announced
                .first_time("bubble", id)
                .then(|| request_for_bubble(bubble))
        }
        Announcement::NeedsApproval(id) => {
            let Ok(automation) = client.automation(id) else {
                return;
            };
            announced
                .first_time("approval", id)
                .then(|| request_for_approval(&automation))
        }
    };
    if let Some(request) = request {
        // The system call can block, such as macOS looking up the app's bundle. The worker must keep serving the windows meanwhile.
        let notifier = Arc::clone(notifier);
        thread::spawn(move || notifier(request));
    }
}

fn refresh_chat(
    client: &Client,
    cursor: &mut Option<(i64, String)>,
    updates: &Sender<Update>,
    report: &mut impl FnMut(&Result<(), String>, &Sender<Update>),
    blocked_until: &mut Option<Instant>,
) {
    let after = cursor.as_ref().map(|(seq, epoch)| (*seq, epoch.as_str()));
    match client.chat(after) {
        Ok(snapshot) => {
            if let (Some(seq), Some(epoch)) = (snapshot.seq, snapshot.epoch.clone()) {
                *cursor = Some((seq, epoch));
            }
            let _ = updates.send(Update::Chat(snapshot));
            report(&Ok(()), updates);
        }
        Err(e) if e.is_unauthorized() => {
            let _ = updates.send(Update::Unpaired);
        }
        Err(e) if e.is_rate_limited() => limit(&e, updates, blocked_until),
        Err(e) => report(&Err(e.to_string()), updates),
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
