//! The state both windows draw from. One entity, so the pet and the chat stay in step.

use std::sync::mpsc::Sender;
use std::sync::Arc;

use gpui::Context;
use ironpet_shell_core::automations::{AutomationCommand, AutomationsModel};
use ironpet_shell_core::background::Chrome;
use ironpet_shell_core::nav::Badges;
use ironpet_shell_core::chat::{new_client_id, Attached, ChatModel};
use ironpet_shell_core::pet_chats::PetChats;
use ironpet_shell_core::client::Client;
use ironpet_shell_core::desktop_settings::SettingsStore;
use ironpet_shell_core::models::Pet;
use ironpet_shell_core::pairing::Pairing;
use ironpet_shell_core::tasks::{NewTask, TaskCommand, TaskEdit, TasksModel};
use ironpet_shell_core::theme::{TextSize, ThemeChoice};
use ironpet_shell_core::waiting::Waiting;

use crate::backend::{Command, Sheet, Update};

/// What the setup screens need to reach the host and the files of this app. Previews and tests leave it unset.
#[derive(Clone)]
pub struct Setup {
    pub client: Arc<Client>,
    pub settings: Arc<SettingsStore>,
    /// The name of the paired host, or its address.
    pub host_name: String,
}

impl Setup {
    /// Whether the server is on this computer, so the paths it sends are paths here.
    pub fn same_computer(&self) -> bool {
        ironpet_shell_core::pairing::base_is_same_computer(self.client.base_url())
    }

    /// What the voice agent shortcut does with this server: the server's own adapters, this computer, or nothing with a note.
    pub fn voice_agent_decision(&self) -> ironpet_shell_core::voice_agent_here::Decision {
        ironpet_shell_core::voice_agent_here::decide(ironpet_shell_core::voice_agent_here::read_inputs(self.same_computer()))
    }
}

/// A request for the chat window from a global shortcut (Ask about front window, Ask about a region). The window takes it when it is
/// open, or when it opens.
#[derive(Debug, Clone, PartialEq, Eq)]
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
pub enum ChatRequest {
    /// Attach this picture to the message being written. Nothing is sent.
    Attach(std::path::PathBuf),
    /// Screen Recording is not allowed: say so, with a button to the system page.
    ScreenPermission,
}

/// The most bytes of a file downloaded from the server to open it.
const FETCHED_FILE_BYTES: u64 = 64 * 1024 * 1024;

/// A trick on the pet window: its steps and when it began.
pub struct PlayingTrick {
    pub steps: Vec<ironpet_shell_core::tricks::Step>,
    pub started: std::time::Instant,
}

pub struct AppState {
    /// A file the person asked to open that is on the server's computer. The main window shows it with a Copy path button.
    pub on_server_file: Option<ironpet_shell_core::where_is::OnServer>,
    /// The chat, draft and attachments of each pet, and which pet the chat view draws.
    pub pets: PetChats,
    /// The face of each pet that has a row, by the pet's id.
    pub faces: std::collections::HashMap<String, Arc<Sheet>>,
    pub tasks: TasksModel,
    pub automations: AutomationsModel,
    pub pet: Option<Pet>,
    /// The trick the pet plays now, from a `pet.trick` event. It goes back to the pet's mood when the steps end.
    pub trick: Option<PlayingTrick>,
    /// The paths `open_server_path` was asked for, in tests.
    #[cfg(test)]
    pub opened_server_paths: Vec<(String, bool)>,
    /// The downloaded copies `fetch_server_file` would have opened, in tests.
    #[cfg(test)]
    pub opened_copies: Vec<std::path::PathBuf>,
    pub sheet: Option<Arc<Sheet>>,
    pub online: bool,
    pub offline_detail: Option<String>,
    /// Seconds the host asked for quiet after a 429. Cleared by the next answer.
    pub throttled_for: Option<u64>,
    /// Why the runtime download could not start. Cleared when the person tries again.
    pub runtime_error: Option<String>,
    pub unpaired: bool,
    pub setup: Option<Setup>,
    /// The Keyboard shortcuts page changed a shortcut. The loop that owns the OS registrations registers them all again.
    pub shortcuts_changed: bool,
    /// A shortcut field on the Keyboard shortcuts page is recording keys. The loop releases the global shortcuts meanwhile, so the keys
    /// pressed do not run what they are bound to, and registers them again after.
    pub shortcut_recording: bool,
    /// Presses of the voice note and spoken message shortcuts that the chat window has not handled yet.
    pub voice_presses: Vec<ironpet_shell_core::shortcuts::Press>,
    /// What a shortcut asks the chat window to do once it is open: attach a picture, or show the Screen Recording notice.
    pub chat_requests: Vec<ChatRequest>,
    /// The notification a toast click asked to open. The Notifications screen takes it when it is shown.
    pub pending_notification: Option<String>,
    /// The pet menu asked to start a meeting transcript (`Some(None)`) or a recording in the room (`Some(Some("room"))`). Settings takes
    /// it when it opens on Meetings.
    pub pending_meeting_start: Option<Option<&'static str>>,
    /// What the pet menu last read from the host: which switches are on and whether capture is paused.
    pub menu_host: ironpet_shell_core::pet_menu::HostFlags,
    /// What the person chose in Settings. The main window resolves it against the system appearance.
    pub theme: ThemeChoice,
    /// The Mac's Text size. The main window sets the scale of its pages from it on every frame.
    pub text_size: TextSize,
    /// "Auto-hide chat when not in focus": the main window closes when another app takes the focus.
    pub auto_hide: bool,
    /// "Send voice notes automatically" in the chat's menu. On unless the person turned it off, as on the Mac.
    pub send_after_dictation: bool,
    /// "Show pet on screen". The loop in `main.rs` opens or closes the pet window to match, and the tray entry reads it.
    pub pet_shown: bool,
    /// "Keep pet always on top". Off lets other windows cover the pet.
    pub pet_on_top: bool,
    /// "Pet size": how much of the sprite cell the pet window covers. The loop in `windows.rs` resizes the window to match.
    pub pet_size: ironpet_shell_core::desktop_settings::PetSize,
    /// Where the person left the pet window, as its top-left corner. None until it was first moved.
    pub pet_origin: Option<(i32, i32)>,
    /// The stable id of the display the spot is on.
    pub pet_display: Option<String>,
    /// "Show system notifications" is off. Shared with the notifier of bubbles and approvals, which reads it when each one arrives.
    pub system_notifications_off: Arc<std::sync::atomic::AtomicBool>,
    /// The background, the pet's name and the journal switch, read from the host's settings.
    pub chrome: Chrome,
    /// The counts the sidebar shows beside Agents and Alerts. Inbox is counted from the task list.
    pub counts: Badges,
    /// The voice agent's avatar, card and marker, from the Mac server.
    pub desktop_agent: ironpet_shell_core::desktop_agent::AgentModel,
    /// What waits for the person on this computer: bubbles with buttons and automations waiting for Approve.
    pub waiting: Waiting,
    /// The waiting cards whose full body shows ("Show details"), by item id.
    pub waiting_expanded: std::collections::HashSet<String>,
    /// Counts the pet images that changed without Settings doing it (a built sheet given to its pet), so Settings draws them again.
    pub images_epoch: u64,
    /// The wait for a sheet that "Build a new pet" asked the chat to draw. A new request replaces it.
    pet_build: Option<gpui::Task<()>>,
    commands: Sender<Command>,
}

impl AppState {
    pub fn new(commands: Sender<Command>) -> Self {
        Self {
            pets: PetChats::new(),
            faces: std::collections::HashMap::new(),
            tasks: TasksModel::new(),
            automations: AutomationsModel::new(),
            pet: None,
            trick: None,
            #[cfg(test)]
            opened_server_paths: Vec::new(),
            #[cfg(test)]
            opened_copies: Vec::new(),
            sheet: None,
            online: true,
            offline_detail: None,
            throttled_for: None,
            runtime_error: None,
            unpaired: false,
            setup: None,
            on_server_file: None,
            shortcuts_changed: false,
            shortcut_recording: false,
            voice_presses: Vec::new(),
            chat_requests: Vec::new(),
            pending_notification: None,
            pending_meeting_start: None,
            menu_host: Default::default(),
            theme: ThemeChoice::System,
            text_size: TextSize::Medium,
            auto_hide: false,
            send_after_dictation: true,
            pet_shown: true,
            pet_on_top: true,
            pet_size: Default::default(),
            pet_origin: None,
            pet_display: None,
            system_notifications_off: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            chrome: Chrome::default(),
            counts: Badges::default(),
            desktop_agent: Default::default(),
            waiting: Waiting::default(),
            waiting_expanded: Default::default(),
            images_epoch: 0,
            pet_build: None,
            commands,
        }
    }

    /// Waits for the sheet a "Build a new pet" request draws and gives it to the pet it was for. This lives here and not in Settings,
    /// because sending the request moves the window to the chat. It looks every 3 seconds, reads the cached manifest, and stops when
    /// the sheet is assigned or after 30 minutes.
    pub fn watch_pet_build(&mut self, build: ironpet_shell_core::pet_gallery::PendingBuild, cx: &mut Context<Self>) {
        use ironpet_shell_core::pet_gallery::{BuildStep, BuildWatch};
        let Some(setup) = self.setup.clone() else { return };
        self.pet_build = Some(cx.spawn(async move |this, cx| {
            let mut watch = BuildWatch::new(build);
            loop {
                cx.background_executor().timer(std::time::Duration::from_secs(3)).await;
                let client = setup.client.clone();
                let (looked, step) = cx
                    .background_executor()
                    .spawn(async move {
                        let step = watch.step(&client, std::time::Instant::now());
                        (watch, step)
                    })
                    .await;
                watch = looked;
                match step {
                    BuildStep::Waiting => {}
                    BuildStep::Assigned => {
                        let _ = this.update(cx, |this, cx| {
                            this.images_epoch += 1;
                            this.refresh_pets();
                            cx.notify();
                        });
                        break;
                    }
                    BuildStep::Done => break,
                }
            }
        }));
    }

    /// Takes the window and pet settings from the saved file, at start.
    pub fn load_window_settings(&mut self, saved: &ironpet_shell_core::desktop_settings::DesktopSettings) {
        self.text_size = saved.text_size;
        self.auto_hide = saved.auto_hide;
        self.send_after_dictation = saved.send_after_dictation();
        self.pet_shown = !saved.pet_hidden;
        crate::backend::PET_SHOWN.store(self.pet_shown, std::sync::atomic::Ordering::Relaxed);
        self.pet_on_top = !saved.pet_below_others;
        self.pet_size = saved.pet_size;
        self.pet_origin = saved.pet_origin;
        self.pet_display = saved.pet_display.clone();
        self.system_notifications_off.store(saved.system_notifications_off, std::sync::atomic::Ordering::Relaxed);
    }

    /// Writes one change to this computer's settings file. These settings never go to the host.
    fn save_setting(&self, change: impl FnOnce(&mut ironpet_shell_core::desktop_settings::DesktopSettings)) {
        if let Some(setup) = &self.setup {
            setup.settings.update(change);
        }
    }

    pub fn set_text_size(&mut self, size: TextSize, cx: &mut Context<Self>) {
        self.save_setting(|s| s.text_size = size);
        self.text_size = size;
        cx.notify();
    }

    pub fn set_send_after_dictation(&mut self, on: bool, cx: &mut Context<Self>) {
        self.save_setting(|s| s.send_after_dictation_off = !on);
        self.send_after_dictation = on;
        cx.notify();
    }

    pub fn set_auto_hide(&mut self, on: bool, cx: &mut Context<Self>) {
        self.save_setting(|s| s.auto_hide = on);
        self.auto_hide = on;
        cx.notify();
    }

    /// "Show pet on screen", and the tray's Show pet and Hide pet. The loop in `main.rs` opens or closes the pet window to match.
    pub fn set_pet_shown(&mut self, shown: bool, cx: &mut Context<Self>) {
        self.save_setting(|s| s.pet_hidden = !shown);
        self.pet_shown = shown;
        crate::backend::PET_SHOWN.store(shown, std::sync::atomic::Ordering::Relaxed);
        let _ = self.commands.send(Command::ReportPetShown);
        cx.notify();
    }

    pub fn set_pet_on_top(&mut self, on_top: bool, cx: &mut Context<Self>) {
        self.save_setting(|s| s.pet_below_others = !on_top);
        self.pet_on_top = on_top;
        cx.notify();
    }

    pub fn set_pet_size(&mut self, size: ironpet_shell_core::desktop_settings::PetSize, cx: &mut Context<Self>) {
        self.save_setting(|s| s.pet_size = size);
        self.pet_size = size;
        cx.notify();
    }

    /// The pet window stopped at a new spot. Called once the window has been still for a moment, not on every move event.
    pub fn set_pet_origin(&mut self, origin: (i32, i32), display: Option<String>) {
        if self.pet_origin == Some(origin) && self.pet_display == display {
            return;
        }
        let saved = display.clone();
        self.save_setting(|s| {
            s.pet_origin = Some(origin);
            s.pet_display = saved;
        });
        self.pet_origin = Some(origin);
        self.pet_display = display;
    }

    pub fn set_system_notifications(&mut self, on: bool, cx: &mut Context<Self>) {
        self.save_setting(|s| s.system_notifications_off = !on);
        self.system_notifications_off.store(!on, std::sync::atomic::Ordering::Relaxed);
        cx.notify();
    }

    /// Opens or reveals a path the server sent. A server on this computer gets the system opener. A server elsewhere never gets its path
    /// handed to a local program: a file is downloaded through `/v1/files/preview` into this app's temp folder and the copy opens, and
    /// anything else (a folder, or a reveal) gets the notice that says where it is.
    pub fn open_server_path(&mut self, path: &str, reveal: bool, cx: &mut Context<Self>) {
        // A test records the request and starts nothing on the machine it runs on.
        #[cfg(test)]
        {
            self.opened_server_paths.push((path.to_string(), reveal));
            cx.notify();
        }
        #[cfg(not(test))]
        self.open_server_path_now(path, reveal, cx);
    }

    #[cfg_attr(test, allow(dead_code))]
    fn open_server_path_now(&mut self, path: &str, reveal: bool, cx: &mut Context<Self>) {
        use ironpet_shell_core::where_is::{decide, looks_like_file, preview_route, FileTarget, Open};
        let (same, name) = match &self.setup {
            Some(setup) => (setup.same_computer(), setup.host_name.clone()),
            None => (true, String::new()),
        };
        let route = preview_route(path);
        let target = if !reveal && looks_like_file(path) {
            FileTarget::ServerRecord { path, route: &route }
        } else {
            FileTarget::ServerPath(path)
        };
        match decide(target, same, &name) {
            Open::Local(path) => crate::tasks_view::open_local_path(&path, reveal),
            Open::OnServer(notice) => self.on_server_file = Some(notice),
            Open::Fetch(_) => self.fetch_server_file(path, cx),
            Open::Browser(_) => {}
        }
        cx.notify();
    }

    /// Downloads a file of the server's computer into the app's temp folder and opens the copy. The server's reason shows in the main
    /// window when it refuses (a key file, too large, missing).
    pub(crate) fn fetch_server_file(&mut self, path: &str, cx: &mut Context<Self>) {
        let Some(setup) = self.setup.clone() else { return };
        let path = path.to_string();
        let task = cx.background_executor().spawn({
            let path = path.clone();
            async move {
                let bytes = setup.client.file_preview(&path, FETCHED_FILE_BYTES).map_err(|e| ironpet_shell_core::where_is::file_error_text(&e))?;
                let guessed = image::guess_format(&bytes).ok().map(|f| f.extensions_str().first().copied().unwrap_or("png"));
                let base = std::env::temp_dir().join("ironpet-files");
                ironpet_shell_core::chat_files::save(&base, &path, &bytes, guessed).map_err(|e| e.to_string())
            }
        });
        cx.spawn(async move |this, cx| {
            let result = task.await;
            let _ = this.update(cx, |this, cx| {
                match result {
                    Ok(copy) => {
                        // A test records the copy and starts no program.
                        #[cfg(test)]
                        this.opened_copies.push(copy.clone());
                        // Only a known data type opens. The system shows any other file in its folder.
                        #[cfg(not(test))]
                        let _ = ironpet_shell_core::chat_files::open_or_show(&copy);
                    }
                    Err(reason) => {
                        this.on_server_file = Some(ironpet_shell_core::where_is::OnServer { text: reason, path });
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// The person pressed Yes, No, Stop or Resume of the voice agent.
    pub fn desktop_agent_act(&self, action: ironpet_shell_core::desktop_agent::Action) {
        let _ = self.commands.send(Command::DesktopAgentAct(action));
    }

    /// The x on the big message of the drawing.
    pub fn desktop_agent_clear_ink(&self, message_only: bool) {
        let _ = self.commands.send(Command::DesktopAgentClearInk { message_only });
    }

    /// The x on the task chip: the task stops and the agent stays on.
    pub fn desktop_agent_stop_task(&self) {
        let _ = self.commands.send(Command::DesktopAgentStopTask);
    }

    /// The flame was dropped at a new resting spot. It is used at once and saved on the server.
    pub fn desktop_agent_drop(&mut self, home: ironpet_shell_core::desktop_agent::FlameHome) {
        self.desktop_agent.set_flame_home(Some(home.clone()));
        let _ = self.commands.send(Command::DesktopAgentFlameHome(Some(home)));
    }

    /// Tells the worker which chat the window shows now, so a bubble that repeats it gets no system notification.
    pub fn chat_on_screen(&self, open: Option<ironpet_shell_core::notify::OpenChat>) {
        let _ = self.commands.send(Command::ChatOnScreen(open));
    }

    /// A press of a button of the pet card or the waiting group. The worker sends it and reads the list again.
    pub fn press(&self, press: ironpet_shell_core::notify::Press) {
        let _ = self.commands.send(Command::Press(press));
    }

    /// Starts a trick on the pet this app shows. A second trick replaces the first. Nothing plays while the pet is hidden.
    pub fn play_trick(&mut self, name: &str) {
        if !self.pet_shown {
            return;
        }
        self.trick = ironpet_shell_core::tricks::steps(name).map(|steps| PlayingTrick { steps, started: std::time::Instant::now() });
    }

    /// Shows the host's background, pet name and switches, and keeps them for the next start, so the saved copy is never behind
    /// what the window shows.
    pub fn set_chrome(&mut self, chrome: Chrome) {
        if let Some(setup) = &self.setup {
            chrome.remember(&setup.settings);
        }
        self.chrome = chrome;
    }

    pub fn apply(&mut self, update: Update, cx: &mut Context<Self>) {
        match update {
            Update::Throttled { seconds } => self.throttled_for = Some(seconds),
            Update::PetTrick(name) => self.play_trick(&name),
            Update::Chrome(chrome) => self.set_chrome(chrome),
            Update::Pet { pet, sheet } => {
                self.throttled_for = None;
                self.pet = Some(pet);
                if sheet.is_some() {
                    self.sheet = sheet;
                }
            }
            Update::Chat { agent, snapshot } => {
                self.throttled_for = None;
                self.pets.apply_snapshot(&agent, snapshot)
            }
            Update::Pets { pets, faces } => {
                self.pets.set_pets(pets);
                self.faces = faces.into_iter().collect();
            }
            Update::SendDone { agent, client_id, result } => {
                self.pets.slot(&agent).chat.send_finished(&client_id, result);
            }
            Update::Connection { online, detail } => {
                self.online = online;
                self.offline_detail = detail;
            }
            Update::RuntimeFailed(e) => self.runtime_error = Some(e),
            Update::Unpaired => self.unpaired = true,
            Update::Tasks(outcome) => self.tasks.apply(outcome),
            Update::Automations(outcome) => self.automations.apply(outcome),
            Update::DesktopAgent(part, view) => {
                self.desktop_agent.apply_part(part, view);
            }
            Update::Waiting(waiting) => self.waiting = waiting,
        }
        cx.notify();
    }

    /// Sends the text with the files the host already holds. False when there is nothing to send, so the window keeps the draft.
    pub fn send(&mut self, text: &str, files: Vec<Attached>, reply: Option<ironpet_shell_core::chat::ReplyTo>, cx: &mut Context<Self>) -> bool {
        self.send_with(text, files, reply, false, cx)
    }

    /// As `send`. `spoken` marks a message the person said aloud in a spoken conversation.
    pub fn send_with(
        &mut self,
        text: &str,
        files: Vec<Attached>,
        reply: Option<ironpet_shell_core::chat::ReplyTo>,
        spoken: bool,
        cx: &mut Context<Self>,
    ) -> bool {
        if !self.offers_server_actions() {
            return false;
        }
        let agent = self.pets.selected_agent();
        let chat = &mut self.pets.slot(&agent).chat;
        let began = if spoken { chat.begin_spoken(text, new_client_id(), files, reply) } else { chat.begin_reply(text, new_client_id(), files, reply) };
        let Some(outgoing) = began else {
            return false;
        };
        let _ = self.commands.send(Command::Send {
            agent,
            text: outgoing.text,
            client_id: outgoing.client_id,
            upload_ids: outgoing.upload_ids,
            reply: outgoing.reply,
            spoken: outgoing.spoken,
        });
        cx.notify();
        true
    }

    #[allow(dead_code)]
    pub fn retry(&mut self, client_id: &str, cx: &mut Context<Self>) {
        let agent = self.pets.selected_agent();
        if let Some(outgoing) = self.pets.slot(&agent).chat.retry(client_id) {
            let _ = self.commands.send(Command::Send {
                agent,
                text: outgoing.text,
                client_id: outgoing.client_id,
                upload_ids: outgoing.upload_ids,
                reply: outgoing.reply,
                spoken: outgoing.spoken,
            });
            cx.notify();
        }
    }

    /// The person connected to another server. The windows draw nothing of the old one, and the backend talks to the new one.
    pub fn use_server(&mut self, pairing: &Pairing, cx: &mut Context<Self>) {
        if let Some(old) = self.setup.take() {
            self.setup = Some(Setup {
                client: Arc::new(Client::for_pairing(pairing)),
                settings: old.settings,
                host_name: pairing.host_name.clone().unwrap_or_else(|| pairing.base_url.clone()),
            });
        }
        self.pets = PetChats::new();
        self.faces.clear();
        self.tasks = TasksModel::new();
        self.automations = AutomationsModel::new();
        self.pet = None;
        self.sheet = None;
        self.online = true;
        self.offline_detail = None;
        self.throttled_for = None;
        self.runtime_error = None;
        self.unpaired = false;
        self.chrome = Chrome::default();
        self.menu_host = Default::default();
        self.counts = Badges::default();
        crate::phone::remember_host(&pairing.base_url);
        let _ = self.commands.send(Command::UsePairing(Box::new(pairing.clone())));
        cx.notify();
    }

    /// Whether the controls that change the server's data are offered: sending in chat, changing a task or an automation, dashboard
    /// actions and Settings writes. False while the server is out of reach, throttled or the app is not paired, which is when
    /// `connection_notice` has a line to show. The controls come back when the connection does, with no restart.
    pub fn offers_server_actions(&self) -> bool {
        self.connection_notice().is_none()
    }

    /// The line that says the host is out of reach or the app is not paired, for the windows that list the host's data.
    pub fn connection_notice(&self) -> Option<String> {
        if self.unpaired {
            Some("Not paired. Open Settings, Devices, and connect to a server with a pairing link.".into())
        } else if let Some(seconds) = self.throttled_for {
            Some(throttle_notice(seconds))
        } else if !self.online {
            // The reason from the transport names the request URL and the socket error. The windows say the plain sentence;
            // Settings, Devices keeps the full reason.
            let name = match &self.setup {
                Some(setup) if !setup.host_name.is_empty() => setup.host_name.clone(),
                _ => "the host".to_string(),
            };
            let firewall = self.offline_detail.as_deref().is_some_and(|d| d.contains("firewall"));
            Some(if firewall {
                format!("Cannot reach {name}. A firewall on its computer may be blocking ironpet.")
            } else {
                format!("Cannot reach {name}. It may be turned off, asleep or off the network.")
            })
        } else {
            None
        }
    }

    /// The count the Tasks badge shows.
    pub fn open_tasks(&self) -> usize {
        self.tasks.open_count()
    }

    /// The numbers beside Agents, Alerts, Inbox and Notifications. What waits for an answer counts in Notifications, where its group is.
    pub fn badges(&self) -> Badges {
        Badges { inbox: self.open_tasks(), notifications: self.counts.notifications + self.waiting.count(), ..self.counts }
    }

    /// "Show details" or "Hide details" on a waiting card.
    pub fn toggle_waiting_details(&mut self, id: &str, cx: &mut Context<Self>) {
        if !self.waiting_expanded.remove(id) {
            self.waiting_expanded.insert(id.to_string());
        }
        cx.notify();
    }

    /// The person pressed Install on the runtime card. The host downloads it and sends the waiting message again.
    pub fn install_runtime(&mut self, cx: &mut Context<Self>) {
        self.runtime_error = None;
        let _ = self.commands.send(Command::Runtime { install: true });
        cx.notify();
    }

    /// Allow or Deny on a tool call that waits.
    pub fn decide(&self, id: &str, allow: bool) {
        let _ = self.commands.send(Command::Decide {
            agent: self.pets.selected_agent(),
            id: id.to_string(),
            allow,
        });
    }

    /// Picks, clears or types an answer of a question that waits.
    pub fn answer_form(&self, id: &str, answers: Vec<(String, Option<ironpet_shell_core::models::FormAnswer>)>) {
        let _ = self.commands.send(Command::AnswerForm { agent: self.pets.selected_agent(), id: id.to_string(), answers });
    }

    /// Submit on a question. `answers` holds the text typed and not sent yet.
    pub fn submit_form(&self, id: &str, answers: Vec<(String, Option<ironpet_shell_core::models::FormAnswer>)>) {
        let _ = self.commands.send(Command::SubmitForm { agent: self.pets.selected_agent(), id: id.to_string(), answers });
    }

    /// Skip on a question.
    pub fn skip_form(&self, id: &str) {
        let _ = self.commands.send(Command::SkipForm { agent: self.pets.selected_agent(), id: id.to_string() });
    }

    pub fn stop(&self) {
        let _ = self.commands.send(Command::Stop {
            agent: self.pets.selected_agent(),
        });
    }

    /// Stop on an item of the background work list of the shown pet.
    pub fn stop_background(&self, id: &str) {
        let _ = self.commands.send(Command::StopBackground {
            agent: self.pets.selected_agent(),
            id: id.to_string(),
        });
    }

    /// Clear finished in the background work list of the shown pet.
    pub fn clear_background(&self) {
        let _ = self.commands.send(Command::ClearBackground {
            agent: self.pets.selected_agent(),
        });
    }

    /// The list opened: the shown pet's failures count as seen.
    pub fn mark_background_seen(&mut self) {
        let key = self.pets.selected_agent();
        self.pets.slot(&key).chat.mark_background_seen();
    }

    /// The chat the chat view draws: the selected pet's.
    pub fn chat(&self) -> &ChatModel {
        self.pets.selected_chat()
    }

    /// The name in the chat header: the selected pet's own with several pets, the one pet's otherwise.
    pub fn chat_title(&self) -> Option<String> {
        if self.pets.rows().is_empty() {
            self.pet.as_ref().map(|p| p.name.clone())
        } else {
            self.pets.selected_name().map(str::to_string)
        }
    }

    /// The pets of the host again, after Settings changed one.
    pub fn refresh_pets(&self) {
        let _ = self.commands.send(Command::RefreshPets);
    }

    /// Sends a new item from the Add a task form.
    pub fn add_task(&self, new: NewTask) {
        if !self.offers_server_actions() {
            return;
        }
        let _ = self.commands.send(Command::Tasks(TaskCommand::Add(new)));
    }

    /// Ticks an open item at once: the host is told now, and the row stays in its place, crossed out. Nothing waits for the person to
    /// leave the Inbox, so a quit never loses a tick.
    pub fn tick_task(&mut self, id: &str) {
        if !self.offers_server_actions() {
            return;
        }
        if self.tasks.tick(id) {
            let _ = self.commands.send(Command::Tasks(TaskCommand::Complete(id.to_string())));
        }
    }

    /// Makes an item ticked in this visit open again.
    pub fn reopen_task(&self, id: &str) {
        if !self.offers_server_actions() {
            return;
        }
        if self.tasks.is_ticked(id) {
            let _ = self.commands.send(Command::Tasks(TaskCommand::Reopen(id.to_string())));
        }
    }

    /// Changes only the due date: `None` clears it, otherwise `yyyy-MM-dd`.
    pub fn set_task_due(&self, id: &str, due: Option<String>) {
        if !self.offers_server_actions() {
            return;
        }
        let _ = self.commands.send(Command::Tasks(TaskCommand::SetDue(id.to_string(), due)));
    }

    /// Brings a Needs you terminal forward on the host's computer.
    pub fn focus_needs_you(&self, id: &str) {
        let _ = self.commands.send(Command::Tasks(TaskCommand::FocusNeedsYou(id.to_string())));
    }

    /// The person left the Inbox: what they ticked joins Resolved today.
    pub fn end_inbox_visit(&mut self) {
        if self.tasks.end_visit() {
            let _ = self.commands.send(Command::Tasks(TaskCommand::Refresh));
        }
    }

    /// The Inbox's grouping: what the person picked, kept in this computer's settings, otherwise By date.
    pub fn inbox_grouping(&self) -> ironpet_shell_core::inbox::GroupBy {
        let saved = self.setup.as_ref().and_then(|s| s.settings.load().inbox_grouping);
        ironpet_shell_core::inbox::GroupBy::from_saved(saved.as_deref())
    }

    pub fn set_inbox_grouping(&self, group: ironpet_shell_core::inbox::GroupBy) {
        self.save_setting(|s| s.inbox_grouping = Some(group.key().to_string()));
    }

    /// The Inbox details panel's width in pixels once the person dragged its edge, kept in this computer's settings.
    pub fn inbox_panel_width(&self) -> Option<u16> {
        self.setup.as_ref().and_then(|s| s.settings.load().inbox_panel_width)
    }

    pub fn set_inbox_panel_width(&self, width: f32) {
        self.save_setting(|s| s.inbox_panel_width = Some(width.round() as u16));
    }

    pub fn delete_task(&self, id: &str) {
        if !self.offers_server_actions() {
            return;
        }
        let _ = self
            .commands
            .send(Command::Tasks(TaskCommand::Delete(id.to_string())));
    }

    pub fn edit_task(&self, id: &str, edit: TaskEdit) {
        if !self.offers_server_actions() {
            return;
        }
        let _ = self
            .commands
            .send(Command::Tasks(TaskCommand::Edit(id.to_string(), edit)));
    }

    pub fn set_automation_enabled(&self, id: &str, enabled: bool) {
        if !self.offers_server_actions() {
            return;
        }
        let _ = self
            .commands
            .send(Command::Automations(AutomationCommand::SetEnabled {
                id: id.to_string(),
                enabled,
            }));
    }

    /// Approve on an automation that waits. Only the app on the server's own computer shows the button.
    pub fn approve_automation(&self, id: &str) {
        if !self.offers_server_actions() {
            return;
        }
        let _ = self.commands.send(Command::Automations(AutomationCommand::Approve(id.to_string())));
    }

    pub fn reject_automation(&self, id: &str) {
        if !self.offers_server_actions() {
            return;
        }
        let _ = self.commands.send(Command::Automations(AutomationCommand::Reject(id.to_string())));
    }

    pub fn run_automation_now(&self, id: &str) {
        if !self.offers_server_actions() {
            return;
        }
        let _ = self
            .commands
            .send(Command::Automations(AutomationCommand::RunNow(id.to_string())));
    }

    pub fn load_automation_log(&self, id: &str) {
        let _ = self
            .commands
            .send(Command::Automations(AutomationCommand::Logs(id.to_string())));
    }

    /// The windows ask for a fresh list when they open, in case an event was missed.
    pub fn refresh_lists(&self) {
        let _ = self.commands.send(Command::Tasks(TaskCommand::Refresh));
        let _ = self
            .commands
            .send(Command::Automations(AutomationCommand::Refresh));
    }
}

/// The host is up but asked for fewer requests (HTTP 429), which is not the same as being out of reach.
pub fn throttle_notice(seconds: u64) -> String {
    format!("The host is limiting requests. Retrying in {seconds} s.")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::backend::{coalesce, Command, Update};
    use gpui::AppContext as _;
    use std::sync::mpsc::channel;

    /// A chrome change from Settings or a `settings.changed` read is saved at once, so the saved background is never behind the host,
    /// and the first frame of the next start (`Chrome::from_saved`) paints it.
    #[test]
    fn a_chrome_change_is_remembered_at_once_and_the_next_start_paints_it() {
        use ironpet_shell_core::desktop_settings::SettingsStore;
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(SettingsStore::new(dir.path().join("s.json")));
        let (commands, _unused) = std::sync::mpsc::channel();
        let mut state = AppState::new(commands);
        state.setup = Some(Setup { client: Arc::new(Client::new("http://127.0.0.1:1", None)), settings: store.clone(), host_name: "h".into() });
        state.set_chrome(Chrome { background: "ghosts".into(), ..Chrome::default() });
        assert_eq!(state.chrome.background, "ghosts");
        assert_eq!(store.load().last_background.as_deref(), Some("ghosts"));
        assert_eq!(Chrome::from_saved(&store.load()).background, "ghosts", "the first frame of a start shows it");
    }

    #[test]
    fn what_waits_counts_in_the_notifications_badge() {
        use ironpet_shell_core::models::{Bubble, BubbleAction};
        let (commands, _unused) = std::sync::mpsc::channel();
        let mut state = AppState::new(commands);
        state.counts.notifications = 2;
        let ask = Bubble {
            id: "approval:t1".into(),
            title: "Allow Bash?".into(),
            subtitle: None,
            body: None,
            lines: vec![],
            notification_id: None,
            agent_id: None,
            actions: vec![BubbleAction { id: "allow".into(), title: "Allow".into(), style: None }],
        };
        state.waiting = Waiting::from_lists(&[ask], &[], true);
        assert_eq!(state.badges().notifications, 3);
        assert_eq!(ironpet_shell_core::nav::Nav::badge(ironpet_shell_core::nav::NavItem::Notifications, &state.badges()), Some(3));
    }

    #[test]
    fn the_saved_window_and_pet_settings_load_at_start_and_the_tray_gets_the_pet() {
        use ironpet_shell_core::desktop_settings::SettingsStore;
        use ironpet_shell_core::menu::{tray_menu, MenuAction, MenuEntry};
        let dir = tempfile::tempdir().unwrap();
        let store = SettingsStore::new(dir.path().join("s.json"));
        let (commands, _unused) = std::sync::mpsc::channel();
        let mut fresh = AppState::new(commands);
        fresh.load_window_settings(&store.load());
        assert_eq!((fresh.text_size, fresh.auto_hide, fresh.pet_shown, fresh.pet_on_top), (TextSize::Medium, false, true, true));
        assert!(!fresh.system_notifications_off.load(std::sync::atomic::Ordering::Relaxed));

        store.update(|s| {
            s.text_size = TextSize::Large;
            s.auto_hide = true;
            s.pet_hidden = true;
            s.pet_below_others = true;
            s.system_notifications_off = true;
        });
        let (commands, _unused) = std::sync::mpsc::channel();
        let mut restarted = AppState::new(commands);
        restarted.load_window_settings(&store.load());
        assert_eq!((restarted.text_size, restarted.auto_hide, restarted.pet_shown, restarted.pet_on_top), (TextSize::Large, true, false, false));
        assert!(restarted.system_notifications_off.load(std::sync::atomic::Ordering::Relaxed));
        // `main` builds the tray with this value.
        let label = tray_menu(restarted.pet_shown).into_iter().find_map(|e| match e {
            MenuEntry::Item { action: MenuAction::TogglePet, label } => Some(label),
            _ => None,
        });
        assert_eq!(label, Some("Show pet"));
    }

    #[gpui::test]
    fn the_pet_size_is_medium_on_a_fresh_install_and_kept_after_a_restart(cx: &mut gpui::TestAppContext) {
        use ironpet_shell_core::desktop_settings::{PetSize, SettingsStore};
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(SettingsStore::new(dir.path().join("s.json")));
        let (commands, _unused) = std::sync::mpsc::channel();
        let mut fresh = AppState::new(commands);
        fresh.load_window_settings(&store.load());
        assert_eq!(fresh.pet_size, PetSize::Medium);

        let (commands, _unused) = std::sync::mpsc::channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup { client: Arc::new(Client::new("http://127.0.0.1:9", None)), settings: store.clone(), host_name: String::new() });
            state
        });
        state.update(cx, |state, cx| state.set_pet_size(PetSize::Large, cx));
        assert_eq!(store.load().pet_size, PetSize::Large, "saved on this computer");
        let (commands, _unused) = std::sync::mpsc::channel();
        let mut restarted = AppState::new(commands);
        restarted.load_window_settings(&store.load());
        assert_eq!(restarted.pet_size, PetSize::Large);
    }

    #[gpui::test]
    fn the_pet_spot_is_none_on_a_fresh_install_and_kept_after_a_restart_and_written_once_per_stop(cx: &mut gpui::TestAppContext) {
        use ironpet_shell_core::desktop_settings::SettingsStore;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("s.json");
        let store = Arc::new(SettingsStore::new(path.clone()));
        let (commands, _unused) = std::sync::mpsc::channel();
        let mut fresh = AppState::new(commands);
        fresh.load_window_settings(&store.load());
        assert_eq!(fresh.pet_origin, None);

        let (commands, _unused) = std::sync::mpsc::channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup { client: Arc::new(Client::new("http://127.0.0.1:9", None)), settings: store.clone(), host_name: String::new() });
            state
        });
        state.update(cx, |state, _| state.set_pet_origin((812, 430), Some("D1".into())));
        assert_eq!(store.load().pet_origin, Some((812, 430)), "saved on this computer");
        // The same spot again writes nothing.
        std::fs::remove_file(&path).unwrap();
        state.update(cx, |state, _| state.set_pet_origin((812, 430), Some("D1".into())));
        assert!(!path.exists(), "an unchanged spot is not written");
        state.update(cx, |state, _| state.set_pet_origin((10, 20), Some("D2".into())));
        let (commands, _unused) = std::sync::mpsc::channel();
        let mut restarted = AppState::new(commands);
        restarted.load_window_settings(&store.load());
        assert_eq!((restarted.pet_origin, restarted.pet_display.as_deref()), (Some((10, 20)), Some("D2")));
    }

    #[test]
    fn the_inbox_is_grouped_by_date_until_the_person_picks_and_the_pick_is_kept() {
        use ironpet_shell_core::inbox::GroupBy;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("s.json");
        let make = || {
            let (tx, _rx) = channel();
            let mut state = AppState::new(tx);
            state.setup = Some(Setup {
                client: Arc::new(Client::new("https://192.168.1.20:47800", Some("t".into()))),
                settings: Arc::new(SettingsStore::new(&path)),
                host_name: "PC".into(),
            });
            state
        };
        assert_eq!(make().inbox_grouping(), GroupBy::Date);
        make().set_inbox_grouping(GroupBy::None);
        assert_eq!(make().inbox_grouping(), GroupBy::None, "a restart keeps the pick");
        make().set_inbox_grouping(GroupBy::Source);
        assert_eq!(make().inbox_grouping(), GroupBy::Source);
    }

    #[test]
    fn a_429_is_worded_as_a_limit_not_as_unreachable() {
        let (tx, _rx) = channel();
        let mut state = AppState::new(tx);
        state.throttled_for = Some(7);
        let notice = state.connection_notice().unwrap();
        assert!(
            notice.contains("limiting requests") && notice.contains("7 s"),
            "{notice}"
        );
        assert!(!notice.contains("Cannot reach"));
    }

    #[test]
    fn the_unreachable_notice_names_the_server_and_hides_the_transport_text() {
        let (tx, _rx) = channel();
        let mut state = AppState::new(tx);
        let dir = tempfile::tempdir().unwrap();
        state.setup = Some(Setup {
            client: Arc::new(Client::new("https://192.168.1.20:47800", Some("t".into()))),
            settings: Arc::new(SettingsStore::new(dir.path().join("s.json"))),
            host_name: "Studio Mac".into(),
        });
        state.online = false;
        state.offline_detail = Some("cannot reach the host: tcp connect error: os error 61".into());
        assert_eq!(state.connection_notice().unwrap(), "Cannot reach Studio Mac. It may be turned off, asleep or off the network.");
        state.offline_detail = Some("the host's computer answers the connection but not the secure handshake. A firewall on that computer may be blocking ironpet. (x)".into());
        assert_eq!(state.connection_notice().unwrap(), "Cannot reach Studio Mac. A firewall on its computer may be blocking ironpet.");
    }

    #[gpui::test]
    fn a_pet_trick_event_starts_the_trick_on_the_shown_pet_and_a_hidden_pet_plays_nothing(cx: &mut gpui::TestAppContext) {
        let (tx, _rx) = channel();
        let state = cx.new(|_| AppState::new(tx));
        state.update(cx, |state, cx| {
            assert!(state.trick.is_none());
            state.apply(Update::PetTrick("Take a nap".into()), cx);
            let nap = state.trick.as_ref().expect("the nap plays");
            assert_eq!(nap.steps.len(), 1);
            assert_eq!(nap.steps[0].seconds, 6.0);
            state.apply(Update::PetTrick("Dance".into()), cx);
            assert_eq!(state.trick.as_ref().unwrap().steps.len(), 5, "a second trick replaces the first");
            state.apply(Update::PetTrick("Moonwalk".into()), cx);
            assert!(state.trick.is_none(), "an unknown name plays nothing");
            state.pet_shown = false;
            state.apply(Update::PetTrick("Wave".into()), cx);
            assert!(state.trick.is_none(), "Show pet is off");
        });
    }

    #[gpui::test]
    fn an_unreachable_server_keeps_the_loaded_lists_and_sets_the_notice_until_the_next_success(cx: &mut gpui::TestAppContext) {
        let (tx, _rx) = channel();
        let state = cx.new(|_| AppState::new(tx));
        state.update(cx, |state, cx| {
            state.apply(Update::Pets { pets: Vec::new(), faces: Vec::new() }, cx);
            let task: ironpet_shell_core::models::Task = serde_json::from_str(r#"{"id":"t1","title":"Call the bank"}"#).unwrap();
            state.apply(Update::Tasks(ironpet_shell_core::tasks::TasksOutcome::loaded(vec![task])), cx);
            assert_eq!(state.open_tasks(), 1);
            assert_eq!(state.connection_notice(), None);
            state.apply(Update::Connection { online: false, detail: Some("connection refused".into()) }, cx);
            let notice = state.connection_notice().unwrap();
            assert!(notice.starts_with("Cannot reach the host.") && !notice.contains("connection refused"), "{notice}");
            // Nothing the app loaded is dropped, and it is still paired.
            assert!(!state.unpaired);
            assert_eq!(state.open_tasks(), 1);
            state.apply(Update::Connection { online: true, detail: None }, cx);
            assert_eq!(state.connection_notice(), None);
            assert_eq!(state.open_tasks(), 1);
        });
    }

    #[gpui::test]
    fn the_controls_that_need_the_server_go_while_it_is_unreachable_and_come_back_with_it(cx: &mut gpui::TestAppContext) {
        let (tx, rx) = channel();
        let state = cx.new(|_| AppState::new(tx));
        state.update(cx, |state, cx| {
            assert!(state.offers_server_actions());
            state.apply(Update::Connection { online: false, detail: Some("connection refused".into()) }, cx);
            assert!(!state.offers_server_actions());
            // A chat send and a task change send nothing, and the draft is kept.
            assert!(!state.send("hello", Vec::new(), None, cx));
            state.add_task(NewTask { title: "Call the bank".into(), ..Default::default() });
            state.delete_task("t1");
            state.run_automation_now("a1");
            assert!(rx.try_recv().is_err());
            state.apply(Update::Connection { online: true, detail: None }, cx);
            assert!(state.offers_server_actions());
            state.delete_task("t1");
            assert!(matches!(rx.try_recv(), Ok(Command::Tasks(TaskCommand::Delete(id))) if id == "t1"));
        });
    }

    #[gpui::test]
    fn connecting_to_another_server_drops_the_old_servers_lists_and_tells_the_backend(cx: &mut gpui::TestAppContext) {
        let (tx, rx) = channel();
        let state = cx.new(|_| AppState::new(tx));
        let task: ironpet_shell_core::models::Task = serde_json::from_str(r#"{"id":"t1","title":"Call the bank"}"#).unwrap();
        let pairing = Pairing {
            base_url: "https://192.168.1.20:47800".into(),
            token: "tok-123456".into(),
            device_id: "d".into(),
            node_id: None,
            host_name: Some("Studio Mac".into()),
            fingerprint: None,
            pairing_id: None,
        };
        state.update(cx, |state, cx| {
            state.apply(Update::Tasks(ironpet_shell_core::tasks::TasksOutcome::loaded(vec![task])), cx);
            state.apply(Update::Connection { online: false, detail: Some("down".into()) }, cx);
            state.use_server(&pairing, cx);
            assert_eq!(state.open_tasks(), 0);
            assert_eq!(state.connection_notice(), None);
        });
        assert!(matches!(rx.try_recv(), Ok(Command::UsePairing(p)) if p.base_url == "https://192.168.1.20:47800"));
    }

    #[gpui::test]
    fn pressing_install_asks_the_host_for_bun_and_clears_the_last_failure(
        cx: &mut gpui::TestAppContext,
    ) {
        let (tx, rx) = channel();
        let state = cx.new(|_| AppState::new(tx));
        state.update(cx, |state, cx| {
            state.apply(Update::RuntimeFailed("no network".into()), cx);
            assert_eq!(state.runtime_error.as_deref(), Some("no network"));
            state.install_runtime(cx);
            assert!(state.runtime_error.is_none());
        });
        assert!(matches!(
            rx.try_recv(),
            Ok(Command::Runtime { install: true })
        ));
    }

    #[test]
    fn a_burst_of_refreshes_becomes_one_request_each() {
        let batch = vec![
            Command::RefreshChat,
            Command::RefreshChat,
            Command::RefreshPet,
            Command::Send {
                agent: None,
                text: "a".into(),
                client_id: "1".into(),
                upload_ids: vec![],
                reply: None,
                spoken: false,
            },
            Command::RefreshChat,
            Command::Send {
                agent: None,
                text: "b".into(),
                client_id: "2".into(),
                upload_ids: vec![],
                reply: None,
                spoken: false,
            },
            Command::RefreshPet,
        ];
        let kept = coalesce(batch);
        let names: Vec<_> = kept
            .iter()
            .map(|c| match c {
                Command::RefreshChat => "chat",
                Command::RefreshPet => "pet",
                Command::Send { .. } => "send",
                _ => "other",
            })
            .collect();
        assert_eq!(names, ["chat", "pet", "send", "send"]);
    }

    fn file_host(status: &'static str, content_type: &'static str, body: Vec<u8>) -> (String, std::sync::Arc<std::sync::Mutex<Vec<String>>>) {
        use std::io::{BufRead, BufReader, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let seen = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let log = seen.clone();
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { return };
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                loop {
                    let mut h = String::new();
                    reader.read_line(&mut h).unwrap();
                    if h.trim().is_empty() {
                        break;
                    }
                }
                log.lock().unwrap().push(line.trim_end().to_string());
                let head = format!("HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len());
                let mut out = stream;
                out.write_all(head.as_bytes()).unwrap();
                out.write_all(&body).unwrap();
            }
        });
        (url, seen)
    }

    fn state_for(cx: &mut gpui::TestAppContext, url: &str, dir: &std::path::Path) -> gpui::Entity<AppState> {
        let (commands, _unused) = std::sync::mpsc::channel();
        cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup {
                client: Arc::new(ironpet_shell_core::client::Client::new(url, Some("t".into()))),
                settings: Arc::new(ironpet_shell_core::desktop_settings::SettingsStore::new(dir.join("s.json"))),
                host_name: "Studio".into(),
            });
            state
        })
    }

    #[gpui::test]
    fn a_file_of_a_server_elsewhere_is_downloaded_through_the_preview_route_and_the_copy_is_opened(cx: &mut gpui::TestAppContext) {
        let (url, seen) = file_host("200 OK", "text/markdown", b"# notes\n".to_vec());
        let dir = tempfile::tempdir().unwrap();
        let state = state_for(cx, &url, dir.path());
        state.update(cx, |s, cx| s.fetch_server_file("/Users/x/notes.md", cx));
        for _ in 0..100 {
            cx.run_until_parked();
            if !state.read_with(cx, |s, _| s.opened_copies.is_empty()) {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        let copies = state.read_with(cx, |s, _| s.opened_copies.clone());
        assert_eq!(copies.len(), 1, "the copy is handed to the opener once");
        assert!(copies[0].starts_with(std::env::temp_dir().join("ironpet-files")), "{copies:?}");
        assert_eq!(std::fs::read(&copies[0]).unwrap(), b"# notes\n");
        assert!(seen.lock().unwrap()[0].starts_with("GET /v1/files/preview?path="), "{:?}", seen.lock().unwrap());
        assert!(seen.lock().unwrap()[0].contains("notes.md"));
        assert!(state.read_with(cx, |s, _| s.on_server_file.is_none()));
        let _ = std::fs::remove_file(&copies[0]);
    }

    #[gpui::test]
    fn a_file_the_server_refuses_opens_nothing_and_shows_the_servers_reason(cx: &mut gpui::TestAppContext) {
        let body = br#"{"error":{"code":"forbidden","message":"keys are not sent"}}"#.to_vec();
        let (url, _seen) = file_host("403 Forbidden", "application/json", body);
        let dir = tempfile::tempdir().unwrap();
        let state = state_for(cx, &url, dir.path());
        state.update(cx, |s, cx| s.fetch_server_file("/Users/x/.ssh/id_rsa", cx));
        for _ in 0..100 {
            cx.run_until_parked();
            if state.read_with(cx, |s, _| s.on_server_file.is_some()) {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        let (copies, shown) = state.read_with(cx, |s, _| (s.opened_copies.clone(), s.on_server_file.clone()));
        assert!(copies.is_empty());
        let shown = shown.expect("the reason shows");
        assert_eq!(shown.path, "/Users/x/.ssh/id_rsa");
        assert!(shown.text.contains("keys are not sent"), "{}", shown.text);
    }
}
