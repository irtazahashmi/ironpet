//! The Settings screen: the agent, the pet, the global hotkey, the host this app is paired with, and the tabs the Mac has (Memory, Inbox,
//! Prompts, Writing style, Connections, Voice, Meetings, Usage and Screen), which read and change the host's settings.

mod pages;
#[cfg(test)]
mod skills_tests;

use std::collections::{HashMap, VecDeque};
use std::sync::Arc;

use gpui::{
    div, prelude::*, px, rgb, Context, Entity, FocusHandle, Focusable, SharedString, Window,
};
use ironpet_shell_core::client::Client;
use ironpet_shell_core::data_actions::{ExportFile, Pending};
use ironpet_shell_core::pages::PagesModel;
use ironpet_shell_core::pairing::PairingStore;
use ironpet_shell_core::reply_draft_settings;
use ironpet_shell_core::permissions::{Kind, Permissions, Status, StatusSource, SystemStatus};
use ironpet_shell_core::setup::{SettingsModel, SettingsTab};
use ironpet_shell_core::theme::ThemeChoice;

use crate::state::AppState;
use crate::text_input::TextInput;
use crate::ui;

/// A text field that shows a value the host holds. It takes the value again only when the host's value changed, so what the person is
/// typing stays until the host answers.
struct Synced {
    input: Entity<TextInput>,
    last: String,
}

impl Synced {
    fn new(input: Entity<TextInput>) -> Self {
        Self {
            input,
            last: String::new(),
        }
    }

    /// Shows `value` when it is new, or always with `force`, which puts back the old value after the host refused a change.
    fn sync(&mut self, value: &str, force: bool, cx: &mut gpui::App) {
        if force || self.last != value {
            self.last = value.to_string();
            self.input.update(cx, |input, cx| input.set_text(value, cx));
        }
    }
}

/// What a finished call of a page asks the screen to do.
enum Effect {
    None,
    /// Open this address in the system browser.
    Open(String),
    /// Empty a field that was sent (a key is never kept in the screen).
    Clear(Field),
    /// Ask for a folder and save the memory export's files in it.
    Export(Vec<ExportFile>),
    /// Open a file of the host's computer with the system's program for it.
    OpenPath(String),
    /// Play the WAV sentences of a voice preview on this computer's speaker.
    Play(Vec<Vec<u8>>),
    /// Empty the two fields of a new word.
    ClearBoth,
    /// A project rule was added: empty its two fields.
    ClearRule,
    /// The pairing code is new: make the link a phone scans from it.
    MakeLink,
    /// A stored voice could not be renamed: keep its field open.
    KeepRenaming(String),
    /// Put this text on the clipboard of this computer.
    CopyText(String),
    /// The voice key was entered and taken: empty and close its field.
    VoiceKeyTaken,
}

#[derive(Clone, Copy)]
enum Field {
    RuleText,
    VoiceKey,
    ExcludeApp,
    IgnoreApp,
    NewWord,
    NewMisheard,
    TelegramToken,
    TelegramUser,
    /// The title and key fields of the API keys forms.
    ApiKeyForm,
}

/// Where a new writing rule applies.
#[derive(Clone, PartialEq, Eq)]
enum AddScope {
    All,
    /// An app or website that has a rule, by scope.
    Existing(String),
    /// A website typed in.
    Website,
}

type PageWork = Box<dyn FnOnce(&mut PagesModel, &Client) -> Effect + Send>;

/// The person pressed Open Memory: the main window shows the Memory screen.
pub struct OpenMemory;

impl gpui::EventEmitter<OpenMemory> for SettingsView {}

/// A pet's "Build a new pet" was sent: the main window shows the chat of the pet with this id.
pub struct OpenPetChat(pub String);

impl gpui::EventEmitter<OpenPetChat> for SettingsView {}

/// The person pressed Open Screen: the main window shows the Screen view.
pub struct OpenScreen;

impl gpui::EventEmitter<OpenScreen> for SettingsView {}

/// The tool groups as last read from the service. A read looks at the log file, so the page reads at most every 2 s.
pub(crate) struct CommandsState {
    /// None for a state a preview set, which is never read again.
    read_at: Option<std::time::Instant>,
    pub(crate) snapshot: ironpet_shell_core::device_tools::service::Snapshot,
}

impl CommandsState {
    fn read() -> Self {
        Self {
            read_at: Some(std::time::Instant::now()),
            snapshot: ironpet_shell_core::device_tools::service::global().snapshot(ironpet_shell_core::permissions::LOG_ROWS),
        }
    }

    pub(crate) fn refresh(&mut self, force: bool) {
        if let Some(at) = self.read_at {
            if force || at.elapsed() > std::time::Duration::from_secs(2) {
                *self = Self::read();
            }
        }
    }
}

pub struct SettingsView {
    state: Entity<AppState>,
    model: SettingsModel,
    tab: SettingsTab,
    /// The system the reply draft rows are for. This computer's, except in `--render-previews`, which draws another one's rows.
    reply_platform: ironpet_shell_core::reply_draft_settings::Platform,
    /// The models of the tabs that read the host's settings, and the calls waiting to change them. One runs at a time, so a call
    /// always starts from the answer of the one before.
    pages: PagesModel,
    queue: VecDeque<PageWork>,
    busy: bool,
    inputs: PageInputs,
    add_scope: AddScope,
    /// The filter pop-up of Writing style, and whether the Add Rule card is open.
    rule_filter: ironpet_shell_core::writing_style::Filter,
    adding_rule: bool,
    /// The recent draft whose details are open.
    draft_open: Option<i64>,
    /// What the Usage chart plots, and the column the pointer is over.
    usage_metric: ironpet_shell_core::usage::Metric,
    usage_hover: Option<usize>,
    /// The rule whose Delete was pressed once.
    confirm_delete: Option<String>,
    scroll: gpui::ScrollHandle,
    /// The pop-up menu that is open, by the key of its control.
    menu: Option<SharedString>,
    /// Takes the keyboard focus while a pop-up menu is open, so Esc closes it.
    menu_focus: FocusHandle,
    /// The pet whose details are open on General, and the pet whose Remove was pressed once.
    pet_open: Option<String>,
    pet_confirm: Option<String>,
    /// The Telegram accordion is open.
    tg_open: bool,
    /// A refresh of the model downloads is running.
    models_poll: bool,
    /// A once-a-second read of the agent setup runs while a download or a sign-in of General is going.
    agent_poll: bool,
    /// A once-a-second read of the wake listener runs, while the Voice page shows what it heard.
    heard_poll: bool,
    /// A once-a-second read of the Helper log runs while its view shows.
    log_poll: bool,
    /// Previews only: the listener state the Desktop agent page shows, which no listener has produced.
    #[cfg(feature = "previews")]
    preview_wake: Option<ironpet_shell_core::desktop_agent_voice::WakeInfo>,
    /// The "Use my own API key" disclosure of Connections is open, and the sign-in is being waited for.
    composio_key_open: bool,
    composio_poll: bool,
    /// A refresh of the states of the local servers on the Connections page is running.
    local_poll: bool,
    /// The link a phone scans, made from the host's pairing code, or why there is none.
    phone_link: Option<Result<String, String>>,
    pairing_busy: bool,
    /// The Server group of Devices: its status, the Connect field and the last note.
    server: pages::ServerPanel,
    rotate_confirm: bool,
    link_copied: bool,
    custom_address: bool,
    /// Why the last typed shortcut was refused, with the shortcut it was for.
    shortcut_error: Option<(ironpet_shell_core::shortcuts::Shortcut, String)>,
    /// Takes the keys while a shortcut field records them.
    shortcut_focus: FocusHandle,
    /// The shortcut whose field is recording: the next combination with a modifier is saved.
    shortcut_editing: Option<ironpet_shell_core::shortcuts::Shortcut>,
    /// Reset all was pressed once on the Keyboard shortcuts page and waits for its answer.
    shortcuts_reset_confirm: bool,
    pair_code_open: bool,
    /// The stored voice whose name is being typed, and whether Forget all voices was pressed once.
    voice_renaming: Option<String>,
    voices_confirm: bool,
    /// The field for the other computer's voice key is open.
    voice_key_open: bool,
    /// A Start button was pressed before the one-time notice was confirmed: the app it will start.
    meeting_consent: Option<Option<&'static str>>,
    /// What Start said when it did not start (recording on this computer is off, the server is too old, a device failed), and whether
    /// the button "Show the switch" goes with it.
    meeting_refusal: Option<(String, bool)>,
    /// The switch "Record meetings on this computer" is drawn with a border until the next press, after Show the switch.
    meeting_switch_flash: bool,
    /// Previews only: the server's name and the switch, in place of the pairing, for the group "On this computer".
    #[cfg(feature = "previews")]
    preview_meetings: Option<(String, bool)>,
    /// Previews only: the two switches (voice agent here, Desktop control) of the group "On this computer" of the Desktop agent page.
    #[cfg(feature = "previews")]
    preview_voice_here: Option<(bool, bool)>,
    /// The speaker of the last meeting whose clip plays or was asked for.
    clip_speaker: Option<i64>,
    /// The speaker that plays a voice preview. Dropping it stops the sound.
    speaker: Option<crate::voice_io::Speaker>,
    /// Turning on MCP sign-in sharing waits for the person's go.
    mcp_confirm: bool,
    /// The idle frame of each pet's sheet by the sheet's hash, and the hash of each pet by its id.
    thumbs: HashMap<String, Arc<gpui::RenderImage>>,
    thumb_of: HashMap<String, String>,
    /// A download of the thumbnails is running.
    thumbs_busy: bool,
    /// The state of a pet's image gallery: the open Describe field and the pictures that are being fetched.
    gallery_ui: pages::GalleryUi,
    /// The destructive data button whose question is open (Forget Everything, Delete all captures, Delete the journal).
    confirm: Pending,
    /// A problem of the screen itself, such as a website that is not one.
    local_error: Option<String>,
    /// What the "On this computer" group shows, in a preview. A real run reads the service.
    #[cfg(feature = "previews")]
    preview_history: Option<ironpet_shell_core::screen_history::service::Snapshot>,
    /// Whether this system starts the app at login, read when the page opens and after each change.
    launch_at_login: bool,
    /// What the system allows, read again when a page opens and when the window gets focus.
    permissions: Permissions<Box<dyn StatusSource>>,
    /// The state of "Commands and files", read again every 2 s while the page draws, and after a toggle. Previews fix it.
    commands: std::cell::RefCell<CommandsState>,
    was_active: bool,
    /// The time the Devices tab counts "last seen" from. Previews fix it.
    now: Option<i64>,
}

/// The text fields of the new tabs.
struct PageInputs {
    prompt: Entity<TextInput>,
    prompt_shown: Option<(String, String)>,
    rule_text: Entity<TextInput>,
    rule_query: Entity<TextInput>,
    rule_site: Entity<TextInput>,
    rules: HashMap<String, Synced>,
    voice_url: Synced,
    voice_model: Synced,
    voice_key: Entity<TextInput>,
    reflect_model: Synced,
    my_names: Synced,
    summary_model: Synced,
    exclude_app: Entity<TextInput>,
    ignore_app: Entity<TextInput>,
    composio_key: Entity<TextInput>,
    /// The custom server form of Connect apps.
    connect: pages::ConnectInputs,
    /// The forms of Settings, API keys and the drop-downs of keys.
    api_keys: pages::ApiKeyInputs,
    /// One field for each agent program of the General page.
    programs: HashMap<String, Synced>,
    desktop_agent: pages::DesktopAgentInputs,
    /// The Connect apps search field. Its text goes to the host's catalogue search.
    apps_search: Entity<TextInput>,
    pet_name: Entity<TextInput>,
    pet_model: Entity<TextInput>,
    pet_instructions: Entity<TextInput>,
    paste_chars: Synced,
    paste_lines: Synced,
    work_start: Synced,
    work_end: Synced,
    tg_token: Entity<TextInput>,
    tg_user: Entity<TextInput>,
    speech_model: Synced,
    speech_voice: Synced,
    machine_name: Synced,
    remote_custom: Entity<TextInput>,
    pair_code: Entity<TextInput>,
    rule_pattern: Entity<TextInput>,
    shortcut_chat: Synced,
    shortcut_voice: Synced,
    shortcut_dictation: Synced,
    shortcut_spoken: Synced,
    shortcut_meeting: Synced,
    shortcut_reply_draft: Synced,
    shortcut_desktop_agent: Synced,
    shortcut_capture_window: Synced,
    shortcut_capture_region: Synced,
    shortcut_copy_version: Synced,
    /// The name typed for each unnamed speaker of the last meeting, by the speaker's id, and the new name of a stored voice.
    speaker_names: HashMap<i64, Entity<TextInput>>,
    voice_rename: Entity<TextInput>,
    /// The voice key pasted from the computer the voices came from.
    stored_voice_key: Entity<TextInput>,
    rule_project: Entity<TextInput>,
    server_link: Entity<TextInput>,
    new_word: Entity<TextInput>,
    new_misheard: Entity<TextInput>,
    /// The term and the forms of each word of the list, by the word's id.
    words: HashMap<String, (Synced, Synced)>,
}

/// Permission states that read nothing, for tests and previews.
struct NoStatus;

impl StatusSource for NoStatus {
    fn microphone(&self) -> Status {
        Status::Unknown
    }
    fn accessibility(&self) -> Status {
        Status::Unknown
    }
    fn screen_recording(&self) -> Status {
        Status::Unknown
    }
}

/// Previews only: fixed permission states on a chosen system.
#[cfg(feature = "previews")]
struct FixedStatus {
    status: Status,
    screen_recording: Status,
    calendars: Status,
    reminders: Status,
    build: Option<u32>,
}

#[cfg(feature = "previews")]
impl StatusSource for FixedStatus {
    fn windows_build(&self) -> Option<u32> {
        self.build
    }
    fn microphone(&self) -> Status {
        self.status
    }
    fn accessibility(&self) -> Status {
        self.status
    }
    fn screen_recording(&self) -> Status {
        self.screen_recording
    }
    fn calendars(&self) -> Status {
        self.calendars
    }
    fn reminders(&self) -> Status {
        self.reminders
    }
}

impl SettingsView {
    /// Previews only: the Desktop agent page shows this listener state.
    #[cfg(feature = "previews")]
    pub fn preview_wake(&mut self, status: ironpet_shell_core::wake_word::Status, pet_phrase_on: bool, pet_name: &str) {
        self.preview_wake = Some(ironpet_shell_core::desktop_agent_voice::WakeInfo { status, pet_name: pet_name.into(), pet_phrase_on });
    }

    /// Previews only: shows Settings as on `kind` with the microphone and Accessibility in `status`.
    #[cfg(feature = "previews")]
    pub fn preview_permissions(&mut self, kind: Kind, status: Status) {
        self.permissions = Permissions::new(kind, Box::new(FixedStatus { status, screen_recording: status, calendars: status, reminders: status, build: None }));
    }

    /// Previews only: shows Settings as Windows with the microphone in `status` and the given build number.
    #[cfg(feature = "previews")]
    pub fn preview_windows(&mut self, status: Status, build: u32) {
        self.permissions = Permissions::new(Kind::Windows, Box::new(FixedStatus { status, screen_recording: Status::Unknown, calendars: Status::Unknown, reminders: Status::Unknown, build: Some(build) }));
    }

    /// Previews only: shows Settings as on `kind` with Screen Recording in its own state.
    #[cfg(feature = "previews")]
    pub fn preview_screen_recording(&mut self, kind: Kind, status: Status, screen_recording: Status) {
        self.permissions = Permissions::new(kind, Box::new(FixedStatus { status, screen_recording, calendars: status, reminders: status, build: None }));
    }

    /// Previews only: shows Settings as on a Mac with Accessibility and Screen Recording allowed and Calendars and Reminders as given.
    #[cfg(feature = "previews")]
    pub fn preview_calendar_access(&mut self, calendars: Status, reminders: Status) {
        self.permissions = Permissions::new(Kind::Mac, Box::new(FixedStatus { status: Status::Allowed, screen_recording: Status::Allowed, calendars, reminders, build: None }));
    }

    /// Previews only: the Meetings page of an app whose server is on another computer, with the switch on or off, a Start refusal and a
    /// line about recordings that wait.
    #[cfg(feature = "previews")]
    pub fn preview_meetings_here(&mut self, server: &str, on: bool, refusal: Option<(&str, bool)>) {
        self.preview_meetings = Some((server.to_string(), on));
        self.meeting_refusal = refusal.map(|(t, b)| (t.to_string(), b));
        self.pages.live.state.client_recording = true;
        self.pages.live.state.phase = "idle".into();
    }

    /// Previews only: shows the tool groups from made-up state.
    #[cfg(feature = "previews")]
    pub fn preview_commands(&mut self, snapshot: ironpet_shell_core::device_tools::service::Snapshot) {
        *self.commands.borrow_mut() = CommandsState { read_at: None, snapshot };
    }

    pub fn new(state: Entity<AppState>, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |this, state, cx| {
            let epoch = state.read(cx).images_epoch;
            if epoch != this.gallery_ui.epoch() {
                this.gallery_ui.set_epoch(epoch);
                this.images_changed(cx);
            }
            cx.notify();
        })
        .detach();
        let (host, hotkey) = match &state.read(cx).setup {
            Some(setup) => (setup.host_name.clone(), setup.settings.load().hotkey),
            None => (String::new(), None),
        };
        let model = SettingsModel::new(host, hotkey.as_deref());
        let mut view = Self {
            state,
            model,
            tab: SettingsTab::default(),
            reply_platform: ironpet_shell_core::reply_draft_settings::Platform::current(),
            pages: PagesModel::new(),
            queue: VecDeque::new(),
            busy: false,
            inputs: Self::page_inputs(cx),
            add_scope: AddScope::All,
            rule_filter: Default::default(),
            draft_open: None,
            usage_metric: Default::default(),
            usage_hover: None,
            adding_rule: false,
            confirm_delete: None,
            confirm: Pending::default(),
            scroll: gpui::ScrollHandle::new(),
            menu: None,
            menu_focus: cx.focus_handle(),
            shortcut_focus: cx.focus_handle(),
            pet_open: None,
            pet_confirm: None,
            tg_open: false,
            models_poll: false,
            agent_poll: false,
            heard_poll: false,
            log_poll: false,
            #[cfg(feature = "previews")]
            preview_wake: None,
            composio_key_open: false,
            composio_poll: false,
            local_poll: false,
            phone_link: None,
            pairing_busy: false,
            server: Default::default(),
            rotate_confirm: false,
            link_copied: false,
            custom_address: false,
            shortcut_error: None,
            shortcut_editing: None,
            shortcuts_reset_confirm: false,
            pair_code_open: false,
            voice_renaming: None,
            voices_confirm: false,
            voice_key_open: false,
            meeting_consent: None,
            meeting_refusal: None,
            meeting_switch_flash: false,
            #[cfg(feature = "previews")]
            preview_meetings: None,
            #[cfg(feature = "previews")]
            preview_voice_here: None,
            clip_speaker: None,
            speaker: None,
            mcp_confirm: false,
            thumbs: HashMap::new(),
            thumb_of: HashMap::new(),
            thumbs_busy: false,
            gallery_ui: Default::default(),
            local_error: None,
            #[cfg(feature = "previews")]
            preview_history: None,
            launch_at_login: Self::read_login(),
            permissions: Self::read_permissions(),
            commands: std::cell::RefCell::new(CommandsState::read()),
            was_active: false,
            now: None,
        };
        view.sync_shortcut_inputs(cx);
        // The global shortcuts are paused while a field records keys. Closing Settings must not leave them paused.
        cx.on_release(|this, cx| this.state.update(cx, |state, _| state.shortcut_recording = false)).detach();
        view.run(cx, |model, client| model.load(client));
        let paired = view.model.host().to_string();
        view.pages.api_keys.set_paired_name(&paired);
        view.load_tab(cx);
        view
    }

    /// A view with a model that was filled before, for previews.
    #[cfg(feature = "previews")]
    pub fn with_model(
        state: Entity<AppState>,
        model: SettingsModel,
        pages: PagesModel,
        cx: &mut Context<Self>,
    ) -> Self {
        let thumb = crate::previews::sample_sheet().frames(&ironpet_shell_core::atlas::AtlasRow::idle()).and_then(|f| f.first().cloned());
        let records: Vec<String> = pages.pets.records().iter().map(|r| r.id.clone()).collect();
        let mut view = Self {
            state,
            model,
            tab: SettingsTab::default(),
            reply_platform: ironpet_shell_core::reply_draft_settings::Platform::current(),
            pages,
            queue: VecDeque::new(),
            busy: false,
            inputs: Self::page_inputs(cx),
            add_scope: AddScope::All,
            rule_filter: Default::default(),
            draft_open: None,
            usage_metric: Default::default(),
            usage_hover: None,
            adding_rule: false,
            confirm_delete: None,
            confirm: Pending::default(),
            scroll: gpui::ScrollHandle::new(),
            menu: None,
            menu_focus: cx.focus_handle(),
            shortcut_focus: cx.focus_handle(),
            pet_open: None,
            pet_confirm: None,
            tg_open: false,
            models_poll: false,
            agent_poll: false,
            heard_poll: false,
            log_poll: false,
            #[cfg(feature = "previews")]
            preview_wake: None,
            composio_key_open: false,
            composio_poll: false,
            local_poll: false,
            phone_link: None,
            pairing_busy: false,
            server: Default::default(),
            rotate_confirm: false,
            link_copied: false,
            custom_address: false,
            shortcut_error: None,
            shortcut_editing: None,
            shortcuts_reset_confirm: false,
            pair_code_open: false,
            voice_renaming: None,
            voices_confirm: false,
            voice_key_open: false,
            meeting_consent: None,
            meeting_refusal: None,
            meeting_switch_flash: false,
            #[cfg(feature = "previews")]
            preview_meetings: None,
            #[cfg(feature = "previews")]
            preview_voice_here: None,
            clip_speaker: None,
            speaker: None,
            mcp_confirm: false,
            thumbs: HashMap::new(),
            thumb_of: HashMap::new(),
            thumbs_busy: false,
            gallery_ui: Default::default(),
            local_error: None,
            #[cfg(feature = "previews")]
            preview_history: None,
            launch_at_login: Self::read_login(),
            permissions: Self::read_permissions(),
            commands: std::cell::RefCell::new(CommandsState::read()),
            was_active: false,
            now: None,
        };
        view.sync_inputs(cx);
        if let Some(thumb) = thumb {
            view.thumbs.insert("sample".into(), thumb);
            for id in records {
                view.thumb_of.insert(id, "sample".into());
            }
        }
        view
    }

    /// Fixes the clock of the Devices tab, for previews.
    #[cfg(feature = "previews")]
    /// Previews only: the Remote API is on and the QR is drawn from a sample link.
    #[cfg(feature = "previews")]
    pub fn preview_remote(&mut self) {
        crate::phone::preview_listening("192.168.1.20", 47380);
        self.phone_link = Some(Ok("ironpet://pair?c=sample-code-for-the-preview&u=https%3A%2F%2F192.168.1.20%3A47380&f=0000".to_string()));
    }

    /// Previews only: the server is on this computer and lists its four folder permissions.
    #[cfg(feature = "previews")]
    pub fn preview_server_folders(&mut self) {
        use ironpet_shell_core::models::ServerPermission;
        let mut status = ironpet_shell_core::server::ServerStatus::from_parts(Some("MacBook Pro"), "http://127.0.0.1:47380");
        status.same_machine = Some(true);
        self.server.status = Some(status);
        let row = |id: &str, name: &str, state: &str| ServerPermission { id: id.into(), name: name.into(), state: state.into(), detail: String::new() };
        self.server.permissions = vec![
            row("full_disk_access", "Full Disk Access", "denied"),
            row("desktop", "Desktop folder", "granted"),
            row("documents", "Documents folder", "granted"),
            row("downloads", "Downloads folder", "not_asked"),
        ];
    }

    /// Previews only: the Server group shows this status.
    #[cfg(feature = "previews")]
    pub fn preview_server(&mut self, status: ironpet_shell_core::server::ServerStatus) {
        self.server.status = Some(status);
    }

    /// Previews only: the line under the Server rows says the token is kept this way.
    #[cfg(feature = "previews")]
    pub fn preview_keeping(&mut self, keeping: ironpet_shell_core::secret::TokenKeeping) {
        self.server.keeping = Some(keeping);
    }

    #[cfg(feature = "previews")]
    pub fn preview_now(&mut self, now: i64) {
        self.now = Some(now);
    }

    /// Opens a tab, for previews.
    #[cfg(feature = "previews")]
    pub fn show_tab(&mut self, tab: SettingsTab) {
        self.tab = tab;
    }

    /// Opens the Use my own API key disclosure of Connections, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_composio_key(&mut self) {
        self.composio_key_open = true;
    }

    /// Puts text in the Connect apps search field, for previews. The model already holds the matches.
    #[cfg(feature = "previews")]
    pub fn preview_apps_search(&mut self, text: &str, cx: &mut Context<Self>) {
        self.inputs.apps_search.update(cx, |input, cx| input.set_text(text, cx));
    }

    /// The group "On this computer" of the Desktop agent page with these switches, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_voice_here(&mut self, voice: bool, desktop_control: bool) {
        self.preview_voice_here = Some((voice, desktop_control));
    }

    /// The "On this computer" group of the Screen page, with this state, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_screen_history(&mut self, snapshot: ironpet_shell_core::screen_history::service::Snapshot) {
        self.preview_history = Some(snapshot);
    }

    /// Scrolls the page down, for previews of a part below the first screen.
    #[cfg(feature = "previews")]
    pub fn preview_scroll(&mut self, pixels: f32) {
        self.scroll.set_offset(gpui::point(px(0.0), px(-pixels)));
    }

    /// Opens the details of a recent draft, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_draft(&mut self, id: i64) {
        self.draft_open = Some(id);
    }

    /// Writing style filtered to one scope and the Add Rule card open or closed, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_writing(&mut self, filter: Option<&str>, adding: bool) {
        use ironpet_shell_core::writing_style::Filter;
        self.rule_filter = filter.map_or(Filter::Every, |scope| Filter::Scope(scope.to_string()));
        self.adding_rule = adding;
    }

    /// The Usage chart's metric and a hovered column, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_usage(&mut self, metric: ironpet_shell_core::usage::Metric, hover: Option<usize>) {
        self.usage_metric = metric;
        self.usage_hover = hover;
    }

    /// Previews only: the General page as another system shows its reply draft rows.
    #[cfg(feature = "previews")]
    pub fn preview_reply_platform(&mut self, platform: ironpet_shell_core::reply_draft_settings::Platform) {
        self.reply_platform = platform;
    }

    /// Previews only: the Keyboard shortcuts page with one changed row, one turned off and one that Windows probably uses.
    #[cfg(feature = "previews")]
    pub fn preview_shortcuts(&mut self, cx: &mut Context<Self>) {
        use ironpet_shell_core::shortcuts::{self, Shortcut};
        let mut sample = ironpet_shell_core::desktop_settings::DesktopSettings::default();
        let _ = shortcuts::set(&mut sample, Shortcut::Voice, "Ctrl+Alt+K");
        let _ = shortcuts::set(&mut sample, Shortcut::Spoken, "");
        let _ = shortcuts::set(&mut sample, Shortcut::Dictation, "Alt+F4");
        for shortcut in Shortcut::ALL {
            let text = shortcut.text(&sample);
            self.shortcut_input_mut(shortcut).sync(&text, false, cx);
        }
    }

    /// Previews only: the field of `shortcut` is recording keys.
    #[cfg(feature = "previews")]
    pub fn preview_shortcut_recording(&mut self, shortcut: ironpet_shell_core::shortcuts::Shortcut, cx: &mut Context<Self>) {
        self.set_shortcut_editing(Some(shortcut), cx);
    }

    /// Opens the question of a destructive button, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_confirm(&mut self, action: ironpet_shell_core::data_actions::Action) {
        self.confirm.press(action);
    }

    /// The host may have changed while another screen was open, so the lists are read again when Settings is shown.
    pub fn refresh(&mut self, cx: &mut Context<Self>) {
        self.run(cx, |model, client| model.load(client));
        self.load_tab(cx);
    }

    /// Shows the Memory tab, for the Memory list's empty state.
    pub fn open_memory_tab(&mut self, cx: &mut Context<Self>) {
        self.open_tab(SettingsTab::Memory, cx);
    }

    /// Shows the Integrations tab, where a Telegram pairing request waits.
    pub fn open_integrations_tab(&mut self, cx: &mut Context<Self>) {
        self.tg_open = true;
        self.open_tab(SettingsTab::Integrations, cx);
    }

    /// Shows the Desktop agent tab, where the agent's failure card sends the person.
    pub fn open_desktop_agent_tab(&mut self, cx: &mut Context<Self>) {
        self.open_tab(SettingsTab::DesktopAgent, cx);
    }

    /// Shows the Screen tab, where the pet menu's Screen settings sends the person.
    pub fn open_screen_tab(&mut self, cx: &mut Context<Self>) {
        self.open_tab(SettingsTab::Screen, cx);
    }

    /// The pet menu's meeting items: shows the Meetings tab and presses its Start button, so the first start shows the consent notice,
    /// a refusal shows its line, and a call the app's own audio cannot record opens the choose card, as a press in Settings does.
    /// `app` is `None` for the picker's default and `meeting_live::ROOM_APP` for a meeting in the room.
    pub fn open_meetings_and_start(&mut self, app: Option<&'static str>, cx: &mut Context<Self>) {
        self.open_tab(SettingsTab::Meetings, cx);
        self.press_start_meeting(app, cx);
    }

    /// The system's permission states. Tests and previews do not read the computer's real ones.
    fn read_permissions() -> Permissions<Box<dyn StatusSource>> {
        let kind = Kind::current();
        let source: Box<dyn StatusSource> = if cfg!(any(test, feature = "previews")) {
            Box::new(NoStatus)
        } else {
            Box::new(SystemStatus {
                accessibility_probe: crate::paste::accessibility_probe(),
                screen_recording_probe: crate::screen_capture::screen_recording_probe(),
                calendars_probe: crate::calendar::calendars_probe(),
                reminders_probe: crate::calendar::reminders_probe(),
            })
        };
        Permissions::new(kind, source)
    }

    /// Opens a tab and reads what it shows from the host.
    /// Reads the entry this system starts apps from. Tests and previews do not touch the computer's real login items.
    fn read_login() -> bool {
        use ironpet_shell_core::login_item::{LoginService, SystemLogin};
        !cfg!(any(test, feature = "previews")) && SystemLogin.is_enabled()
    }

    /// Switches Launch at login. The system's refusal shows as the page's error.
    pub(super) fn toggle_login(&mut self, cx: &mut Context<Self>) {
        use ironpet_shell_core::login_item::{LoginService, SystemLogin};
        self.local_error = SystemLogin.set_enabled(!self.launch_at_login).err();
        self.launch_at_login = Self::read_login();
        cx.notify();
    }

    /// The Permissions toggle of a tool group. It calls the one function that writes a switch.
    pub(super) fn toggle_group(&mut self, group: ironpet_shell_core::device_tools::groups::Group, cx: &mut Context<Self>) {
        use ironpet_shell_core::device_tools::groups::Group;
        let service = ironpet_shell_core::device_tools::service::global();
        let on = service.snapshot(0).is_on(group);
        if group == Group::Screen && !on {
            // Turning Screen on without the permission asks macOS now, while the person is at this page. Once for a run of the app.
            service.request_screen_access();
        }
        if group == Group::Desktop && !on {
            // The same for Accessibility: Desktop control turned on without it asks macOS now, once for a run of the app.
            service.request_desktop_access();
        }
        if group == Group::Calendar && !on {
            // And for Calendar and Reminders: macOS asks now, once for a run of the app, for each app it was never asked about.
            service.request_calendar_access();
        }
        self.local_error = service.set_switch(group, !on).err().map(|e| format!("Could not change the switch: {e}"));
        self.commands.borrow_mut().refresh(true);
        cx.notify();
    }

    /// The "On this computer" switch of the Screen page. The first time it goes on, macOS is asked for Accessibility while the person is here.
    pub(super) fn toggle_screen_history(&mut self, cx: &mut Context<Self>) {
        let service = ironpet_shell_core::screen_history::service::global();
        let on = service.snapshot().on;
        if !on {
            ironpet_shell_core::device_tools::service::global().request_desktop_access();
        }
        self.local_error = service.set_switch(!on).err().map(|e| format!("Could not change the switch: {e}"));
        cx.notify();
    }

    #[cfg(test)]
    pub fn tab(&self) -> SettingsTab {
        self.tab
    }

    /// Test hook: a pop-up menu of a page is open.
    #[cfg(test)]
    pub fn open_menu_for_test(&mut self, key: &str, cx: &mut Context<Self>) {
        self.menu = Some(key.to_string().into());
        cx.notify();
    }

    #[cfg(test)]
    pub fn menu_open(&self) -> bool {
        self.menu.is_some()
    }

    /// Esc: closes the pop-up menu or the sheet that is open. Returns false when none was, so the dialog closes instead.
    pub fn close_overlay(&mut self, cx: &mut Context<Self>) -> bool {
        let closed = if self.menu.take().is_some() {
            true
        } else if self.adding_rule {
            self.adding_rule = false;
            true
        } else {
            false
        };
        if closed {
            cx.notify();
        }
        closed
    }

    pub fn open_tab(&mut self, tab: SettingsTab, cx: &mut Context<Self>) {
        self.launch_at_login = Self::read_login();
        self.permissions.refresh();
        self.commands.borrow_mut().refresh(true);
        self.tab = tab;
        self.local_error = None;
        self.confirm_delete = None;
        self.confirm.cancel();
        self.set_shortcut_editing(None, cx);
        self.shortcut_error = None;
        self.shortcuts_reset_confirm = false;
        if tab == SettingsTab::Shortcuts {
            self.sync_shortcut_inputs(cx);
        }
        self.load_tab(cx);
        if tab == SettingsTab::Devices || tab == SettingsTab::Permissions {
            self.refresh_server(cx);
        }
        cx.notify();
    }

    /// Fetches the idle frame of each pet's sheet that is not here yet, and draws it when it arrives.
    fn load_thumbs(&mut self, cx: &mut Context<Self>) {
        if self.thumbs_busy || self.tab != SettingsTab::General {
            return;
        }
        let wanted: Vec<(String, Option<String>)> = self
            .pages
            .pets
            .records()
            .iter()
            .filter(|r| !self.thumb_of.contains_key(&r.id))
            .map(|r| (r.id.clone(), r.pet.clone()))
            .collect();
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        if wanted.is_empty() {
            return;
        }
        self.thumbs_busy = true;
        let known: Vec<String> = self.thumbs.keys().cloned().collect();
        let task = cx.background_spawn(async move {
            let assets = setup.client.asset_manifest().unwrap_or_default();
            type Thumb = Option<(String, Arc<gpui::RenderImage>)>;
            let mut found: Vec<(String, Thumb)> = Vec::new();
            for (id, pet) in wanted {
                let Some(asset) = ironpet_shell_core::pet_records::sheet_asset(pet.as_deref(), &assets) else {
                    found.push((id, None));
                    continue;
                };
                if known.contains(&asset.sha256) || found.iter().any(|(_, f)| f.as_ref().is_some_and(|(h, _)| *h == asset.sha256)) {
                    found.push((id, Some((asset.sha256.clone(), Arc::new(gpui::RenderImage::new(Vec::new()))))));
                    continue;
                }
                let frame = setup
                    .client
                    .download_asset(&asset.sha256)
                    .ok()
                    .and_then(|bytes| crate::backend::Sheet::decode(&bytes).ok())
                    .and_then(|sheet| sheet.frames(&ironpet_shell_core::atlas::AtlasRow::idle()).and_then(|f| f.first().cloned()));
                found.push((id, frame.map(|f| (asset.sha256.clone(), f))));
            }
            found
        });
        cx.spawn(async move |this, cx| {
            let found = task.await;
            let _ = this.update(cx, |this, cx| {
                for (id, frame) in found {
                    match frame {
                        Some((hash, image)) => {
                            // A sheet this screen already had is not replaced by the placeholder of the repeat.
                            this.thumbs.entry(hash.clone()).or_insert(image);
                            this.thumb_of.insert(id, hash);
                        }
                        None => {
                            this.thumb_of.insert(id, String::new());
                        }
                    }
                }
                this.thumbs_busy = false;
                cx.notify();
            });
        })
        .detach();
    }

    /// Asks the host for a pairing code while the Devices tab shows a listening front and no code is held. The code is good for five
    /// minutes and once, so the person gets a new one with Regenerate code.
    fn ensure_pairing(&mut self, cx: &mut Context<Self>) {
        if self.tab != SettingsTab::Devices
            || self.pairing_busy
            || self.pages.devices.loopback.is_some()
            || self.pages.devices.pairing_error.is_some()
            || !matches!(crate::phone::status(), crate::phone::Status::Listening { .. })
        {
            return;
        }
        self.pairing_busy = true;
        self.run_pages(cx, |pages, client| {
            pages.devices.make_pairing(client);
            Effect::MakeLink
        });
    }

    /// The link a phone scans: the host's link with the address phones use and the certificate of the front.
    fn make_phone_link(&mut self, cx: &mut Context<Self>) {
        self.pairing_busy = false;
        self.link_copied = false;
        let custom = self.state.read(cx).setup.as_ref().and_then(|s| s.settings.load().remote_address);
        self.phone_link = self.pages.devices.loopback.as_ref().map(|loopback| crate::phone::phone_link_for(loopback, custom.as_deref()));
    }

    /// Whether the open tab (Voice or Models) shows a model that is downloading.
    fn models_downloading(&self) -> bool {
        match self.tab {
            SettingsTab::Voice => self.pages.models.downloading(),
            SettingsTab::Models => self.pages.models_page.downloading(),
            _ => false,
        }
    }

    /// While a model downloads on the host, reads its progress every two seconds. It stops when the downloads end or the tab changes.
    fn poll_models(&mut self, cx: &mut Context<Self>) {
        if self.models_poll || !self.models_downloading() {
            return;
        }
        self.models_poll = true;
        cx.spawn(async move |this, cx| loop {
            cx.background_executor().timer(std::time::Duration::from_secs(2)).await;
            let keep = this
                .update(cx, |this, cx| {
                    let keep = this.models_downloading();
                    if keep {
                        let models_tab = this.tab == SettingsTab::Models;
                        this.run_pages(cx, move |pages, client| {
                            if models_tab {
                                pages.models_page.load(client);
                            } else {
                                pages.models.load(client);
                            }
                            Effect::None
                        });
                    } else {
                        this.models_poll = false;
                    }
                    keep
                })
                .unwrap_or(false);
            if !keep {
                break;
            }
        })
        .detach();
    }

    /// While Claude Code or the built-in agent downloads, or a sign-in waits for its browser, reads the state once a second. It stops
    /// when nothing runs or the tab changes.
    fn poll_agent_setup(&mut self, cx: &mut Context<Self>) {
        let watching = |this: &Self| this.tab == SettingsTab::General && this.pages.agent_setup.busy();
        if self.agent_poll || !watching(self) {
            return;
        }
        self.agent_poll = true;
        cx.spawn(async move |this, cx| loop {
            cx.background_executor().timer(std::time::Duration::from_secs(1)).await;
            let keep = this
                .update(cx, |this, cx| {
                    let keep = watching(this);
                    if keep {
                        this.run_pages(cx, |pages, client| {
                            pages.agent_setup.load(client);
                            Effect::None
                        });
                    } else {
                        this.agent_poll = false;
                    }
                    keep
                })
                .unwrap_or(false);
            if !keep {
                break;
            }
        })
        .detach();
    }

    /// While Voice shows "Last heard", reads the wake listener once a second and redraws when its text changed. It stops when the tab
    /// changes or the switch goes off.
    fn poll_heard(&mut self, cx: &mut Context<Self>) {
        if self.heard_poll || self.tab != SettingsTab::Voice || !self.heard_line_shown(cx) {
            return;
        }
        self.heard_poll = true;
        cx.spawn(async move |this, cx| {
            let mut seen = crate::wake::snapshot().last_heard;
            loop {
                cx.background_executor().timer(std::time::Duration::from_secs(1)).await;
                let now = crate::wake::snapshot().last_heard;
                let keep = this
                    .update(cx, |this, cx| {
                        let keep = this.tab == SettingsTab::Voice && this.heard_line_shown(cx);
                        if !keep {
                            this.heard_poll = false;
                        } else if now != seen {
                            cx.notify();
                        }
                        keep
                    })
                    .unwrap_or(false);
                if !keep {
                    break;
                }
                seen = now;
            }
        })
        .detach();
    }

    /// While the Helper log shows, reads it once a second. It stops when the log closes, the tab changes or Settings closes.
    pub(super) fn poll_helper_log(&mut self, cx: &mut Context<Self>) {
        let showing = |this: &Self| {
            this.tab == SettingsTab::DesktopAgent && this.pages.desktop_agent.wants_reload()
        };
        if self.log_poll || !showing(self) {
            return;
        }
        self.log_poll = true;
        cx.spawn(async move |this, cx| loop {
            cx.background_executor()
                .timer(std::time::Duration::from_secs(1))
                .await;
            let keep = this
                .update(cx, |this, cx| {
                    let keep = showing(this);
                    if keep {
                        this.reload_helper_log(cx);
                    } else {
                        this.log_poll = false;
                    }
                    keep
                })
                .unwrap_or(false);
            if !keep {
                break;
            }
        })
        .detach();
    }

    /// While the Connections tab shows the group "On this computer", reads the states of its servers every two seconds, so Starting
    /// becomes Running and a server that stopped shows why.
    fn poll_local(&mut self, cx: &mut Context<Self>) {
        let showing = |this: &Self| {
            this.tab == SettingsTab::Connections && this.pages.connections.local().is_some()
        };
        if self.local_poll || !showing(self) {
            return;
        }
        self.local_poll = true;
        cx.spawn(async move |this, cx| loop {
            cx.background_executor()
                .timer(std::time::Duration::from_secs(2))
                .await;
            let keep = this
                .update(cx, |this, cx| {
                    let keep = showing(this);
                    if keep {
                        this.run_pages(cx, |pages, client| {
                            pages.connections.refresh_local(client);
                            Effect::None
                        });
                    } else {
                        this.local_poll = false;
                    }
                    keep
                })
                .unwrap_or(false);
            if !keep {
                break;
            }
        })
        .detach();
    }

    /// While a browser sign-in waits (Composio's, an app's own, or a custom server's), checks it every two seconds. It stops when
    /// nothing waits, or when the tab changes.
    fn poll_composio(&mut self, cx: &mut Context<Self>) {
        let waiting = |this: &Self| this.tab == SettingsTab::Connections && this.pages.connections.waiting();
        if self.composio_poll || !waiting(self) {
            return;
        }
        self.composio_poll = true;
        cx.spawn(async move |this, cx| loop {
            cx.background_executor().timer(std::time::Duration::from_secs(2)).await;
            let keep = this
                .update(cx, |this, cx| {
                    let keep = waiting(this);
                    if keep {
                        this.run_pages(cx, |pages, client| match pages.connections.poll(client) {
                            Some(url) => Effect::Open(url),
                            None => Effect::None,
                        });
                    } else {
                        this.composio_poll = false;
                    }
                    keep
                })
                .unwrap_or(false);
            if !keep {
                break;
            }
        })
        .detach();
    }

    pub(super) fn play_preview(&mut self, wavs: Vec<Vec<u8>>) {
        if wavs.is_empty() {
            return;
        }
        match crate::voice_io::Speaker::open() {
            Ok(speaker) => {
                for wav in &wavs {
                    if let Err(e) = speaker.play(wav) {
                        self.local_error = Some(e);
                        break;
                    }
                }
                self.speaker = Some(speaker);
            }
            Err(e) => self.local_error = Some(e),
        }
    }

    fn load_tab(&mut self, cx: &mut Context<Self>) {
        let tab = self.tab;
        let chat_agent = self.chat_agent();
        let (place, same) = self.server_place();
        let place = ironpet_shell_core::watch_sessions::place(&place, same);
        let reply_offered = reply_draft_settings::offered_on(self.reply_platform);
        self.run_pages(cx, move |pages, client| {
            pages.load_tab(tab, client);
            if tab == SettingsTab::DesktopAgent {
                let ironpet_shell_core::pages::PagesModel { form, desktop_agent, .. } = pages;
                desktop_agent.load_for(ironpet_shell_core::setup::Platform::current(), form, client, client, &place, same);
                if *desktop_agent.place() == ironpet_shell_core::desktop_agent_settings::Place::Ready {
                    desktop_agent.voice_mut().load(client, &place);
                }
            }
            if tab == SettingsTab::General && reply_offered && pages.form.has_reply_draft() {
                let agent = pages.form.text("replyDraft.agent").map_or(chat_agent, str::to_string);
                pages.load_reply_models(client, &agent);
            }
            if tab == SettingsTab::Meetings {
                pages.live.refresh(client);
            }
            Effect::None
        });
    }

    /// Queues a call that changes the pages' models. The next one starts when the last has answered.
    fn run_pages(
        &mut self,
        cx: &mut Context<Self>,
        work: impl FnOnce(&mut PagesModel, &Client) -> Effect + Send + 'static,
    ) {
        self.queue.push_back(Box::new(work));
        self.pump(cx);
    }

    /// The chat and the sidebar show the background and the pet's name the form now holds, without waiting for the host's event or
    /// the next read.
    fn sync_chrome(&mut self, cx: &mut Context<Self>) {
        let form = &self.pages.form;
        let now = self.state.read(cx).chrome.clone();
        let next = now.with_form(form.text("chat.background"), form.text("pet.name"));
        if next != now {
            self.state.update(cx, |state, cx| {
                state.set_chrome(next);
                cx.notify();
            });
        }
    }

    fn pump(&mut self, cx: &mut Context<Self>) {
        if self.busy {
            return;
        }
        let Some(work) = self.queue.pop_front() else {
            return;
        };
        let Some(setup) = self.state.read(cx).setup.clone() else {
            self.queue.clear();
            return;
        };
        self.busy = true;
        let mut pages = self.pages.clone();
        let task = cx.background_spawn(async move {
            let effect = work(&mut pages, &setup.client);
            (pages, effect)
        });
        cx.spawn(async move |this, cx| {
            let (pages, effect) = task.await;
            let _ = this.update(cx, |this, cx| {
                // The sidebar lists the pets, so it reads them again when Settings changed one.
                if this.pages.pets.records() != pages.pets.records() {
                    this.state.read(cx).refresh_pets();
                }
                this.pages = pages;
                this.sync_chrome(cx);
                this.sync_agents_item(cx);
                this.busy = false;
                this.sync_inputs(cx);
                this.load_thumbs(cx);
                this.load_gallery_thumbs(cx);
                match effect {
                    Effect::None => {}
                    Effect::Open(url) => crate::tasks_view::open_in_browser(&url),
                    Effect::Clear(field) => this.clear_field(field, cx),
                    Effect::Export(files) => this.choose_export_folder(files, cx),
                    Effect::OpenPath(path) => this.state.update(cx, |state, cx| state.open_server_path(&path, false, cx)),
                    Effect::Play(wavs) => this.play_preview(wavs),
                    Effect::MakeLink => this.make_phone_link(cx),
                    Effect::KeepRenaming(id) => this.voice_renaming = Some(id),
                    Effect::CopyText(text) => cx.write_to_clipboard(gpui::ClipboardItem::new_string(text)),
                    Effect::VoiceKeyTaken => {
                        this.voice_key_open = false;
                        this.inputs.stored_voice_key.update(cx, |i, cx| i.set_text("", cx));
                    }
                    Effect::ClearRule => {
                        this.inputs.rule_pattern.update(cx, |i, cx| i.set_text("", cx));
                        this.inputs.rule_project.update(cx, |i, cx| i.set_text("", cx));
                    }
                    Effect::ClearBoth => {
                        this.clear_field(Field::NewWord, cx);
                        this.clear_field(Field::NewMisheard, cx);
                    }
                }
                cx.notify();
                this.poll_models(cx);
                this.poll_agent_setup(cx);
                this.poll_heard(cx);
                this.poll_helper_log(cx);
                this.poll_composio(cx);
                this.poll_local(cx);
                this.ensure_pairing(cx);
                this.pump(cx);
            });
        })
        .detach();
    }

    fn run(
        &mut self,
        cx: &mut Context<Self>,
        work: impl FnOnce(&mut SettingsModel, &ironpet_shell_core::client::Client) + Send + 'static,
    ) {
        let Some(setup) = self.state.read(cx).setup.clone() else {
            return;
        };
        let mut model = self.model.clone();
        let task = cx.background_spawn(async move {
            work(&mut model, &setup.client);
            model
        });
        cx.spawn(async move |this, cx| {
            let model = task.await;
            let _ = this.update(cx, |this, cx| {
                this.model = model;
                cx.notify();
            });
        })
        .detach();
    }

    fn unpair(&mut self, cx: &mut Context<Self>) {
        let path = PairingStore::default_path();
        let Some(setup) = self.state.read(cx).setup.clone() else {
            return;
        };
        let mut model = self.model.clone();
        let task = cx.background_spawn(async move {
            let done = path
                .map(|p| model.unpair(&*setup.client, &PairingStore::system(p)).is_ok())
                .unwrap_or(false);
            (model, done)
        });
        let state = self.state.clone();
        cx.spawn(async move |this, cx| {
            let (model, done) = task.await;
            let _ = this.update(cx, |this, cx| {
                this.model = model;
                cx.notify();
            });
            if done {
                // The channel and every command it started end with the pairing.
                ironpet_shell_core::device_tools::service::global().close();
                ironpet_shell_core::screen_history::service::global().close();
                state.update(cx, |state, cx| {
                    state.unpaired = true;
                    cx.notify();
                });
            }
        })
        .detach();
    }

    /// Saves the appearance and redraws every window in it.
    fn set_theme(&mut self, theme: ThemeChoice, cx: &mut Context<Self>) {
        let setup = self.state.read(cx).setup.clone();
        if let Some(setup) = setup {
            setup.settings.update(|s| s.theme = theme);
        }
        self.state.update(cx, |state, cx| {
            state.theme = theme;
            crate::ui::set_theme_choice(theme);
            cx.notify();
        });
    }
}

impl Focusable for SettingsView {
    fn focus_handle(&self, cx: &gpui::App) -> FocusHandle {
        self.inputs.shortcut_chat.input.read(cx).focus_handle(cx)
    }
}

impl Render for SettingsView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        // The pages centre their column in the width of the dialog's page, not in the window. The width is put back for the views drawn
        // after this one.
        let outer = ui::content_width();
        let (card, _) = ui::settings_dialog_size(window.viewport_size());
        ui::set_content_width(card - 190.0 * ui::text_scale().max(1.0));
        let page = self.render_page(window, cx);
        ui::set_content_width(outer);
        page
    }
}

impl SettingsView {
    fn render_page(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        // Coming back from Windows Settings: read the permissions again before drawing them.
        let active = window.is_window_active();
        if active && !self.was_active {
            self.permissions.refresh();
            // The person may have approved an app in the browser, so the connected status is read again.
            self.recheck_apps(cx);
        }
        self.was_active = active;
        let message: SharedString = self
            .model
            .error()
            .or(self.model.notice())
            .unwrap_or_default()
            .to_string()
            .into();
        let message_colour = if self.model.error().is_some() { p.bad } else { p.good };

        let mut list = div()
            .id("settings-sections")
            .overflow_y_scroll()
            .w(px(190.0 * ui::text_scale().max(1.0)))
            .flex_none()
            .h_full()
            .p_2()
            .flex()
            .flex_col()
            .gap_0p5()
            .border_r_1()
            .border_color(ui::divider());
        for tab in SettingsTab::for_platform(ironpet_shell_core::setup::Platform::current()) {
            let selected = tab == self.tab;
            list = list.child(
                div()
                    .id(("settings-tab", tab as usize))
                    .debug_selector(move || format!("settings-tab-{}", tab as usize))
                    .h(px(28.0))
                    .px_2()
                    .flex()
                    .items_center()
                    .gap_2()
                    .rounded_md()
                    .text_size(crate::ui::tpx(13.0))
                    .cursor_pointer()
                    .when(selected, |r| r.bg(crate::ui::field_fill()))
                    .hover(|r| r.bg(crate::ui::hover_fill()))
                    .child(
                        gpui::svg()
                            .path(tab.icon())
                            .size(px(14.0))
                            .flex_none()
                            .text_color(rgb(p.muted)),
                    )
                    .child(tab.label())
                    .on_click(cx.listener(move |this, _, _, cx| this.open_tab(tab, cx))),
            );
        }

        let sections = self.page_sections(self.tab, cx);
        // Out of reach, the pages that write to the server take no clicks. Devices stays usable: it holds the server switch.
        let notice = self.state.read(cx).connection_notice().filter(|_| self.tab != SettingsTab::Devices);
        let page_error: Option<SharedString> = self.page_error().map(Into::into);
        let content = div()
            .id("settings")
            .flex_1()
            .min_h(px(0.0))
            .overflow_y_scroll()
            .track_scroll(&self.scroll)
            .when(notice.is_some(), |d| d.opacity(0.5).occlude())
            .child(
                div()
                    .pt(ui::under_header(20.0)).pb_5().px(ui::gutter(20.0))
                    .flex()
                    .flex_col()
                    .gap_5()
                    .children(notice.clone().map(|n| div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.warn)).child(n)))
                    .children(page_error.map(|e| div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.bad)).child(e)))
                    .children(sections)
                    .child(div().min_h(px(16.0)).text_size(crate::ui::tpx(11.0)).text_color(rgb(message_colour)).child(message)),
            );
        // Add Rule is a sheet over the whole page, with Cancel and Add, as on the Mac.
        let sheet = (self.adding_rule && self.tab == SettingsTab::WritingStyle).then(|| {
            ui::dialog_scrim()
                .id("add-rule-sheet")
                .child(
                    ui::dialog_card(420.0).child(self.add_rule_card(cx)),
                )
        });
        // Removing a pet asks first, in a dialog over the page.
        let remove_sheet = self.pet_confirm.clone().and_then(|id| self.remove_pet_card(&id, cx)).map(|card| {
            ui::dialog_scrim().id("remove-pet-sheet").debug_selector(|| "remove-pet-sheet".to_string()).child(ui::dialog_card(340.0).child(card))
        });
        div()
            .id("settings-root")
            .track_focus(&self.menu_focus)
            .on_key_down(cx.listener(|this, event: &gpui::KeyDownEvent, _, cx| {
                // Esc closes the open list and nothing else.
                if event.keystroke.key == "escape" && this.menu.take().is_some() {
                    cx.stop_propagation();
                    cx.notify();
                }
            }))
            .relative()
            .size_full()
            .flex()
            .text_color(rgb(p.text))
            .child(list)
            .child(
                div()
                    .flex_1()
                    .min_w(px(0.0))
                    .h_full()
                    .relative()
                    .flex()
                    .flex_col()
                    .child(content)
                    // The dialog's own fill sits under the bar's faint veil, so rows that scroll under the title do not show through it.
                    .child(ui::pinned(div().bg(ui::dialog_bg()).child(ui::view_header(self.tab.label())))),
            )
            .children(sheet)
            .children(remove_sheet)
            .children((self.tab == SettingsTab::Models).then(|| self.delete_model_sheet(cx)).flatten())
    }
}

#[cfg(test)]
mod tests {
    use std::io::{BufRead, BufReader, Read, Write};
    use std::net::TcpListener;
    use std::sync::mpsc::channel;
    use std::sync::{Arc, Mutex};
    use std::thread;

    use gpui::TestAppContext;
    use ironpet_shell_core::client::Client;
    use ironpet_shell_core::desktop_settings::SettingsStore;

    use super::*;
    use crate::state::Setup;
    use ironpet_shell_core::shortcuts::{self, Shortcut};
    use pages::shortcut_chip_text;

    /// A host that answers the setup calls and records each request line.
    fn host() -> (String, Arc<Mutex<Vec<String>>>) {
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
                let answer = if line.starts_with("GET /v1/chat/current") {
                    r#"{"items":[],"agent":{"id":"cursor","name":"Cursor"},"options":{"agents":[{"id":"claude","name":"Claude Code"},{"id":"cursor","name":"Cursor"}]}}"#
                } else if line.starts_with("PATCH /v1/settings") && String::from_utf8_lossy(&body).contains("dusk") {
                    r#"{"chat":{"background":"dusk"}}"#
                } else if line.starts_with("GET /v1/settings/pets") {
                    r#"{"pets":[{"id":"p1","name":"Ghost","built_in":true,"selected":true},{"id":"p2","name":"Mochi","built_in":true,"selected":false}]}"#
                } else {
                    "{}"
                };
                log.lock().unwrap().push(line);
                let reply = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{answer}",
                    answer.len()
                );
                let mut out = stream;
                out.write_all(reply.as_bytes()).unwrap();
            }
        });
        (url, seen)
    }

    /// A click on a background swatch reaches the chat's background at once, without waiting for the 30 s read.
    #[gpui::test]
    fn choosing_a_background_changes_the_chat_background_when_the_host_answers(cx: &mut TestAppContext) {
        let (window, state, store, _dir) = shortcuts_view(cx);
        assert_eq!(state.read_with(cx, |s, _| s.chrome.background.clone()), "paws");
        window.update(cx, |v, _, cx| v.choose_background("dusk".into(), cx)).unwrap();
        for _ in 0..100 {
            cx.run_until_parked();
            if state.read_with(cx, |s, _| s.chrome.background.clone()) == "dusk" {
                break;
            }
            thread::sleep(std::time::Duration::from_millis(10));
        }
        assert_eq!(state.read_with(cx, |s, _| s.chrome.background.clone()), "dusk");
        assert_eq!(store.load().last_background.as_deref(), Some("dusk"), "and it is kept for the next start");
    }

    #[gpui::test]
    fn the_window_and_pet_settings_are_this_computers_own_and_send_nothing_to_the_host(cx: &mut TestAppContext) {
        use ironpet_shell_core::theme::TextSize;
        let (url, seen) = host();
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(SettingsStore::new(dir.path().join("s.json")));
        let (commands, _unused) = channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup { client: Arc::new(Client::new(&url, Some("t".into()))), settings: store.clone(), host_name: "Office PC".into() });
            state
        });
        let window = cx.add_window(|window, cx| crate::main_window::MainView::new(state.clone(), ironpet_shell_core::nav::Nav::in_memory(false, false), window, cx));
        let mut vcx = gpui::VisualTestContext::from_window(window.into(), cx);
        for _ in 0..10 {
            vcx.run_until_parked();
            thread::sleep(std::time::Duration::from_millis(40));
        }
        seen.lock().unwrap().clear();

        state.update(&mut vcx, |state, cx| {
            state.set_text_size(TextSize::Large, cx);
            state.set_auto_hide(true, cx);
            state.set_pet_shown(false, cx);
            state.set_pet_on_top(false, cx);
            state.set_system_notifications(false, cx);
            state.set_pet_size(ironpet_shell_core::desktop_settings::PetSize::Small, cx);
        });
        for _ in 0..5 {
            vcx.run_until_parked();
            thread::sleep(std::time::Duration::from_millis(40));
        }
        let saved = store.load();
        assert_eq!(saved.text_size, TextSize::Large);
        assert!(saved.auto_hide && saved.pet_hidden && saved.pet_below_others && saved.system_notifications_off);
        assert_eq!(saved.pet_size, ironpet_shell_core::desktop_settings::PetSize::Small);
        let writes: Vec<_> = seen.lock().unwrap().iter().filter(|l| !l.starts_with("GET ")).cloned().collect();
        assert!(writes.is_empty(), "nothing is written to the host: {writes:?}");
        // The page reads the same values.
        assert!(!state.read_with(&vcx, |s, _| s.pet_shown));
        assert_eq!(state.read_with(&vcx, |s, _| s.text_size.scale()), 1.15);
    }

    #[gpui::test]
    fn settings_load_from_the_host_and_a_click_changes_the_agent(cx: &mut TestAppContext) {
        let (url, seen) = host();
        let dir = tempfile::tempdir().unwrap();
        let (commands, _unused) = channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup {
                client: Arc::new(Client::new(&url, Some("t".into()))),
                settings: Arc::new(SettingsStore::new(dir.path().join("s.json"))),
                host_name: "Office PC".into(),
            });
            state
        });
        let window = cx.add_window(|_, cx| SettingsView::new(state.clone(), cx));
        // The background executor of a test runs real threads, so give the host time to answer.
        for _ in 0..50 {
            cx.run_until_parked();
            if window.read_with(cx, |v, _| v.model.pets().len()).unwrap() == 2 {
                break;
            }
            thread::sleep(std::time::Duration::from_millis(40));
        }
        let (agents, pets, host_name) = window
            .read_with(cx, |v, _| {
                (
                    v.model.agents().len(),
                    v.model.pets().len(),
                    v.model.host().to_string(),
                )
            })
            .unwrap();
        assert_eq!((agents, pets), (2, 2));
        assert_eq!(host_name, "Office PC");

        window
            .update(cx, |v, _, cx| {
                v.run(cx, |model, client| model.choose_agent(client, "claude"))
            })
            .unwrap();
        for _ in 0..50 {
            cx.run_until_parked();
            if seen
                .lock()
                .unwrap()
                .iter()
                .any(|l| l.starts_with("PATCH /v1/chat/options"))
            {
                break;
            }
            thread::sleep(std::time::Duration::from_millis(40));
        }
        assert!(seen
            .lock()
            .unwrap()
            .iter()
            .any(|l| l == "PATCH /v1/chat/options HTTP/1.1"));
    }

    /// A settings view on a temporary store, opened on the Keyboard shortcuts tab.
    fn shortcuts_view(
        cx: &mut TestAppContext,
    ) -> (gpui::WindowHandle<SettingsView>, Entity<AppState>, Arc<SettingsStore>, tempfile::TempDir) {
        let (url, _seen) = host();
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(SettingsStore::new(dir.path().join("s.json")));
        let (commands, _unused) = channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup {
                client: Arc::new(Client::new(&url, Some("t".into()))),
                settings: store.clone(),
                host_name: "PC".into(),
            });
            state
        });
        let window = cx.add_window(|_, cx| SettingsView::new(state.clone(), cx));
        window.update(cx, |v, _, cx| v.open_tab(SettingsTab::Shortcuts, cx)).unwrap();
        (window, state, store, dir)
    }

    fn type_shortcut(window: &gpui::WindowHandle<SettingsView>, cx: &mut TestAppContext, shortcut: Shortcut, text: &str) {
        window
            .update(cx, |v, _, cx| {
                let input = v.shortcut_input(shortcut).input.clone();
                input.update(cx, |i, cx| i.set_text(text, cx));
                v.save_shortcut(shortcut, cx);
            })
            .unwrap();
    }

    #[gpui::test]
    fn the_shortcuts_page_renders_every_row_without_panicking(cx: &mut TestAppContext) {
        let (url, _seen) = host();
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(SettingsStore::new(dir.path().join("s.json")));
        let (commands, _unused) = channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup { client: Arc::new(Client::new(&url, Some("t".into()))), settings: store.clone(), host_name: "PC".into() });
            state
        });
        let (view, vcx) = cx.add_window_view(|_, cx| SettingsView::new(state.clone(), cx));
        view.update_in(vcx, |v, _, cx| v.open_tab(SettingsTab::Shortcuts, cx));
        vcx.run_until_parked();
        // One row changed, one off and one with a system warning, then the question of Reset all.
        let mut settings = store.load();
        shortcuts::set(&mut settings, Shortcut::Voice, "Ctrl+Alt+K").unwrap();
        shortcuts::set(&mut settings, Shortcut::Spoken, "").unwrap();
        shortcuts::set(&mut settings, Shortcut::Dictation, "Alt+F4").unwrap();
        store.save(&settings).unwrap();
        view.update_in(vcx, |v, _, cx| {
            v.sync_shortcut_inputs(cx);
            v.shortcuts_reset_confirm = true;
            v.shortcut_editing = Some(Shortcut::Meeting);
        });
        vcx.run_until_parked();
        vcx.update(|window, _| window.refresh());
        vcx.run_until_parked();
        assert_eq!(view.read_with(vcx, |v, _| v.tab), SettingsTab::Shortcuts);
    }

    #[gpui::test]
    fn a_typed_shortcut_is_saved_and_handed_to_the_app(cx: &mut TestAppContext) {
        let (window, state, store, _dir) = shortcuts_view(cx);
        type_shortcut(&window, cx, Shortcut::Voice, "Ctrl+Alt+K");
        assert_eq!(store.load().voice_hotkey.as_deref(), Some("Ctrl+Alt+K"));
        assert!(state.update(cx, |s, _| std::mem::take(&mut s.shortcuts_changed)));
        window
            .update(cx, |v, _, _| {
                assert_eq!(v.shortcut_input(Shortcut::Voice).last, "Ctrl+Alt+K");
                // A changed value is what makes the row show Reset.
                assert_ne!(v.shortcut_input(Shortcut::Voice).last, Shortcut::Voice.default_text());
                assert!(v.shortcut_error.is_none() && v.shortcut_editing.is_none());
            })
            .unwrap();

        // Open chat is a row like the others.
        type_shortcut(&window, cx, Shortcut::OpenChat, "Ctrl+Shift+J");
        assert_eq!(store.load().hotkey.as_deref(), Some("Ctrl+Shift+J"));
        assert!(state.update(cx, |s, _| std::mem::take(&mut s.shortcuts_changed)));

        // Text that is not a hotkey is refused and nothing is handed on.
        type_shortcut(&window, cx, Shortcut::OpenChat, "J");
        assert!(state.update(cx, |s, _| !s.shortcuts_changed));
        assert_eq!(store.load().hotkey.as_deref(), Some("Ctrl+Shift+J"));
    }

    #[gpui::test]
    fn a_combination_in_use_is_refused_under_the_row_and_nothing_is_saved(cx: &mut TestAppContext) {
        let (window, state, store, _dir) = shortcuts_view(cx);
        type_shortcut(&window, cx, Shortcut::Dictation, "Ctrl+Alt+Space");
        assert_eq!(store.load().dictation_hotkey, None);
        assert!(state.update(cx, |s, _| !s.shortcuts_changed));
        let error = window.update(cx, |v, _, _| v.shortcut_error.clone()).unwrap();
        assert_eq!(error, Some((Shortcut::Dictation, "Ctrl+Alt+Space is already used by Open chat.".to_string())));
    }

    /// The Keyboard shortcuts page in a window that draws, so a click and a key press reach it.
    fn shortcuts_visual(
        cx: &mut TestAppContext,
    ) -> (gpui::WindowHandle<SettingsView>, gpui::VisualTestContext, Entity<AppState>, Arc<SettingsStore>, tempfile::TempDir) {
        let (window, state, store, dir) = shortcuts_view(cx);
        let mut vcx = gpui::VisualTestContext::from_window(window.into(), cx);
        vcx.simulate_resize(gpui::size(gpui::px(760.0), gpui::px(2400.0)));
        vcx.run_until_parked();
        (window, vcx, state, store, dir)
    }

    fn click_chip(vcx: &mut gpui::VisualTestContext, selector: &'static str) {
        let bounds = vcx.debug_bounds(selector).unwrap_or_else(|| panic!("{selector} is drawn"));
        vcx.simulate_click(bounds.center(), gpui::Modifiers::none());
        vcx.run_until_parked();
    }

    #[gpui::test]
    fn clicking_a_field_records_the_next_combination_with_a_modifier_and_saves_it_at_once(cx: &mut TestAppContext) {
        let (window, mut vcx, state, store, _dir) = shortcuts_visual(cx);
        click_chip(&mut vcx, "shortcut-chip-Voice note");
        assert_eq!(window.read_with(&vcx, |v, _| v.shortcut_editing).unwrap(), Some(Shortcut::Voice), "the click starts recording");
        assert!(state.read_with(&vcx, |s, _| s.shortcut_recording), "the global shortcuts pause while recording");
        assert!(vcx.debug_bounds("shortcut-chip-Voice note").is_none(), "the field shows the recorder, not a text field with the old keys");

        // A key without a modifier is ignored and recording goes on.
        vcx.simulate_keystrokes("k");
        vcx.simulate_keystrokes("f5");
        assert_eq!(window.read_with(&vcx, |v, _| v.shortcut_editing).unwrap(), Some(Shortcut::Voice));
        assert_eq!(store.load().voice_hotkey, None, "nothing saved");

        // The combination is saved with no Enter, and recording ends.
        vcx.simulate_keystrokes("alt-k");
        assert_eq!(store.load().voice_hotkey.as_deref(), Some("Alt+K"));
        assert_eq!(window.read_with(&vcx, |v, _| v.shortcut_editing).unwrap(), None);
        assert!(state.read_with(&vcx, |s, _| !s.shortcut_recording), "the global shortcuts come back");
        assert!(state.update(&mut vcx, |s, _| std::mem::take(&mut s.shortcuts_changed)), "and are registered again with the new keys");
        let shown = window.read_with(&vcx, |v, _| shortcut_chip_text(&v.shortcut_input(Shortcut::Voice).last, None)).unwrap();
        assert_eq!(shown, ironpet_shell_core::hotkey::Hotkey::parse("Alt+K").unwrap().display(ironpet_shell_core::hotkey::KeyNames::current()));
    }

    #[gpui::test]
    fn escape_cancels_recording_without_a_change_and_delete_clears_the_shortcut(cx: &mut TestAppContext) {
        let (window, mut vcx, state, store, _dir) = shortcuts_visual(cx);
        click_chip(&mut vcx, "shortcut-chip-Voice note");
        vcx.simulate_keystrokes("escape");
        assert_eq!(window.read_with(&vcx, |v, _| v.shortcut_editing).unwrap(), None);
        assert_eq!(store.load().voice_hotkey, None, "Esc changes nothing");
        assert!(state.read_with(&vcx, |s, _| !s.shortcut_recording));

        click_chip(&mut vcx, "shortcut-chip-Voice note");
        vcx.simulate_keystrokes("delete");
        assert_eq!(store.load().voice_hotkey.as_deref(), Some(""), "Delete turns the shortcut off");
        assert_eq!(window.read_with(&vcx, |v, _| v.shortcut_editing).unwrap(), None);

        click_chip(&mut vcx, "shortcut-chip-Voice note");
        vcx.simulate_keystrokes("ctrl-alt-j");
        click_chip(&mut vcx, "shortcut-chip-Voice note");
        vcx.simulate_keystrokes("backspace");
        assert_eq!(store.load().voice_hotkey.as_deref(), Some(""), "Backspace clears too");
    }

    #[gpui::test]
    fn a_click_outside_the_recorder_cancels_and_a_combination_in_use_stays_recording(cx: &mut TestAppContext) {
        let (window, mut vcx, state, store, _dir) = shortcuts_visual(cx);
        click_chip(&mut vcx, "shortcut-chip-Voice note");
        // The Voice note row's own title is not part of the recorder.
        vcx.simulate_click(gpui::point(gpui::px(4.0), gpui::px(4.0)), gpui::Modifiers::none());
        vcx.run_until_parked();
        assert_eq!(window.read_with(&vcx, |v, _| v.shortcut_editing).unwrap(), None, "a click outside cancels");
        assert!(state.read_with(&vcx, |s, _| !s.shortcut_recording));
        assert_eq!(store.load().voice_hotkey, None);

        // Open chat uses Ctrl+Alt+Space, so recording it for Voice note is refused under the row and recording goes on.
        click_chip(&mut vcx, "shortcut-chip-Voice note");
        vcx.simulate_keystrokes("ctrl-alt-space");
        assert_eq!(store.load().voice_hotkey, None);
        assert_eq!(window.read_with(&vcx, |v, _| v.shortcut_error.clone()).unwrap().map(|(s, _)| s), Some(Shortcut::Voice));
        assert_eq!(window.read_with(&vcx, |v, _| v.shortcut_editing).unwrap(), Some(Shortcut::Voice));
    }

    #[gpui::test]
    fn escape_closes_the_field_and_puts_the_old_combination_back(cx: &mut TestAppContext) {
        let (window, _state, store, _dir) = shortcuts_view(cx);
        window
            .update(cx, |v, _, cx| {
                v.shortcut_editing = Some(Shortcut::Voice);
                let input = v.shortcut_input(Shortcut::Voice).input.clone();
                input.update(cx, |i, cx| i.set_text("Ctrl+Alt+Q", cx));
                v.cancel_shortcut_edit(cx);
                assert_eq!(v.shortcut_editing, None);
                assert_eq!(input.read(cx).text(), Shortcut::Voice.default_text());
            })
            .unwrap();
        assert_eq!(store.load().voice_hotkey, None);
    }

    #[gpui::test]
    fn off_and_reset_change_the_saved_value_and_reset_all_waits_for_its_answer(cx: &mut TestAppContext) {
        let (window, state, store, _dir) = shortcuts_view(cx);
        // Off: the saved text is empty, the row shows Off and no registration is asked for it.
        type_shortcut(&window, cx, Shortcut::OpenChat, "");
        assert_eq!(store.load().hotkey.as_deref(), Some(""));
        window.update(cx, |v, _, _| assert_eq!(shortcut_chip_text(&v.shortcut_input(Shortcut::OpenChat).last, None), "Off")).unwrap();

        window.update(cx, |v, _, cx| v.reset_shortcut(Shortcut::OpenChat, cx)).unwrap();
        assert_eq!(store.load().hotkey, None);
        window.update(cx, |v, _, _| assert_eq!(v.shortcut_input(Shortcut::OpenChat).last, Shortcut::OpenChat.default_text())).unwrap();

        type_shortcut(&window, cx, Shortcut::Voice, "Ctrl+Alt+K");
        type_shortcut(&window, cx, Shortcut::Meeting, "Ctrl+Alt+N");
        state.update(cx, |s, _| s.shortcuts_changed = false);
        // The first press of Reset all only asks. Nothing is reset until the answer.
        window.update(cx, |v, _, cx| {
            v.shortcuts_reset_confirm = true;
            cx.notify();
        })
        .unwrap();
        assert_eq!(store.load().voice_hotkey.as_deref(), Some("Ctrl+Alt+K"));
        assert!(state.update(cx, |s, _| !s.shortcuts_changed));
        window.update(cx, |v, _, cx| v.reset_all_shortcuts(cx)).unwrap();
        let saved = store.load();
        for shortcut in Shortcut::ALL {
            assert_eq!(shortcut.saved(&saved), None, "{shortcut:?}");
        }
        assert!(state.update(cx, |s, _| s.shortcuts_changed));
        window.update(cx, |v, _, _| assert!(!v.shortcuts_reset_confirm)).unwrap();
    }

    #[gpui::test]
    fn the_change_link_of_another_page_opens_the_keyboard_shortcuts_tab(cx: &mut TestAppContext) {
        let (window, _state, _store, _dir) = shortcuts_view(cx);
        for tab in [SettingsTab::General, SettingsTab::Voice, SettingsTab::Meetings] {
            window.update(cx, |v, _, cx| v.open_tab(tab, cx)).unwrap();
            assert_eq!(window.update(cx, |v, _, _| v.tab).unwrap(), tab);
            // The link's handler.
            window.update(cx, |v, _, cx| v.open_tab(SettingsTab::Shortcuts, cx)).unwrap();
            assert_eq!(window.update(cx, |v, _, _| v.tab).unwrap(), SettingsTab::Shortcuts);
        }
    }

    #[test]
    fn a_bound_trigger_replaces_the_typed_keys_and_an_off_shortcut_says_off() {
        assert_eq!(shortcut_chip_text("Ctrl+Alt+V", Some("Ctrl+Shift+V".into())), "Ctrl+Shift+V");
        assert_eq!(shortcut_chip_text("Ctrl+Alt+V", None), if cfg!(target_os = "macos") { "\u{2303}\u{2325}V" } else { "Ctrl+Alt+V" });
        assert_eq!(shortcut_chip_text("", Some("Ctrl+Shift+V".into())), "Off");
    }

    /// A host that answers the settings routes and records each request line with its body.
    fn settings_host() -> (String, Arc<Mutex<Vec<String>>>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let seen = Arc::new(Mutex::new(Vec::new()));
        let log = seen.clone();
        thread::spawn(move || {
            let mut voice_enabled = true;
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
                let body = String::from_utf8_lossy(&body).into_owned();
                let (status, answer) = if line.starts_with("PATCH /v1/settings") {
                    if body.contains("holdToTalk") {
                        (400, r#"{"error":{"code":"invalid","message":"\"voice.holdToTalk\" must be true or false"}}"#.to_string())
                    } else {
                        voice_enabled = body.contains(r#""enabled":true"#);
                        (200, format!(r#"{{"voice":{{"enabled":{voice_enabled},"holdToTalk":true,"provider":"server","baseUrl":"http://localhost:8000/v1","model":"whisper-1","key_set":false}}}}"#))
                    }
                } else if line.starts_with("GET /v1/agent-records") {
                    (200, r#"{"agents":[{"id":"agent-1","number":1,"name":"Ghost","agentCli":"cursor","enabled":true,"instructions":""},{"id":"agent-2","number":2,"name":"Bunny","agentCli":"claude","enabled":false,"instructions":"","pet":"/pets/bunny.png"}]}"#.to_string())
                } else if line.starts_with("GET /v1/assets/manifest") {
                    (200, r#"{"assets":[{"id":"sprite:ghost.png","kind":"spritesheet","name":"ghost.png","sha256":"h-ghost"},{"id":"sprite:bunny.png","kind":"spritesheet","name":"bunny.png","sha256":"h-bunny"}]}"#.to_string())
                } else if line.starts_with("GET /v1/assets/") {
                    let png = sample_sheet_png();
                    log.lock().unwrap().push(format!("{line} {body}"));
                    let head = format!("HTTP/1.1 200 X\r\nContent-Type: image/png\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", png.len());
                    let mut out = stream;
                    out.write_all(head.as_bytes()).unwrap();
                    out.write_all(&png).unwrap();
                    continue;
                } else if line.starts_with("PATCH /v1/agent-records/agent-2") {
                    (200, r#"{"id":"agent-2","number":2,"name":"Bunny","agentCli":"claude","enabled":true,"instructions":""}"#.to_string())
                } else if line.starts_with("DELETE /v1/agent-records/agent-2") {
                    (200, "{}".to_string())
                } else if line.starts_with("GET /v1/devices ") {
                    (200, r#"{"devices":[{"id":"d2","name":"Work iPhone","kind":"phone","screen":false,"this_device":false},{"id":"d1","name":"PC","kind":"windows","screen":false,"this_device":true}]}"#.to_string())
                } else if line.starts_with("PUT /v1/devices/d1/screen") {
                    (200, r#"{"id":"d1","screen":true}"#.to_string())
                } else if line.starts_with("PUT /v1/devices/") {
                    (404, r#"{"error":{"code":"not_found","message":"no such device"}}"#.to_string())
                } else if line.starts_with("POST /v1/screen/captures/delete") {
                    (503, r#"{"error":{"code":"unavailable","message":"Screen capture is not available on this host"}}"#.to_string())
                } else if line.starts_with("GET /v1/settings ") {
                    (200, format!(r#"{{"voice":{{"enabled":{voice_enabled},"holdToTalk":true,"provider":"server","baseUrl":"http://localhost:8000/v1","model":"whisper-1","key_set":false}}}}"#))
                } else {
                    (200, "{}".to_string())
                };
                log.lock().unwrap().push(format!("{line} {body}"));
                let reply = format!(
                    "HTTP/1.1 {status} X\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{answer}",
                    answer.len()
                );
                let mut out = stream;
                out.write_all(reply.as_bytes()).unwrap();
            }
        });
        (url, seen)
    }

    /// A sprite sheet in the atlas size, one flat colour, as a PNG.
    fn sample_sheet_png() -> Vec<u8> {
        static PNG: std::sync::OnceLock<Vec<u8>> = std::sync::OnceLock::new();
        PNG.get_or_init(|| {
            let mut bytes = Vec::new();
            let image = image::RgbaImage::from_pixel(1536, 2288, image::Rgba([200, 120, 40, 255]));
            image.write_to(&mut std::io::Cursor::new(&mut bytes), image::ImageFormat::Png).unwrap();
            bytes
        })
        .clone()
    }

    fn wait_for(cx: &mut TestAppContext, done: impl Fn(&mut TestAppContext) -> bool) {
        for _ in 0..100 {
            cx.run_until_parked();
            if done(cx) {
                return;
            }
            thread::sleep(std::time::Duration::from_millis(30));
        }
    }

    #[gpui::test]
    fn a_page_change_is_one_patch_and_the_view_shows_the_hosts_answer(cx: &mut TestAppContext) {
        let (url, seen) = settings_host();
        let dir = tempfile::tempdir().unwrap();
        let (commands, _unused) = channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup {
                client: Arc::new(Client::new(&url, Some("t".into()))),
                settings: Arc::new(SettingsStore::new(dir.path().join("s.json"))),
                host_name: "PC".into(),
            });
            state
        });
        let window = cx.add_window(|_, cx| SettingsView::new(state.clone(), cx));
        window
            .update(cx, |v, _, cx| v.open_tab(SettingsTab::Voice, cx))
            .unwrap();
        wait_for(cx, |cx| {
            window.read_with(cx, |v, _| v.pages.form.loaded()).unwrap()
        });
        let on = window.read_with(cx, |v, _| v.pages.form.bool("voice.enabled")).unwrap();
        assert!(on);

        window.update(cx, |v, _, cx| v.toggle("voice.enabled", cx)).unwrap();
        wait_for(cx, |cx| {
            !window.read_with(cx, |v, _| v.pages.form.bool("voice.enabled")).unwrap()
        });
        assert!(seen
            .lock()
            .unwrap()
            .iter()
            .any(|l| l == r#"PATCH /v1/settings HTTP/1.1 {"voice":{"enabled":false}}"#));
        assert!(!window.read_with(cx, |v, _| v.pages.form.bool("voice.enabled")).unwrap());

        // A refusal keeps the old value and shows the host's own message.
        window.update(cx, |v, _, cx| v.toggle("voice.holdToTalk", cx)).unwrap();
        wait_for(cx, |cx| {
            window.read_with(cx, |v, _| v.page_error().is_some()).unwrap()
        });
        let (error, hold) = window
            .read_with(cx, |v, _| (v.page_error(), v.pages.form.bool("voice.holdToTalk")))
            .unwrap();
        assert_eq!(error.as_deref(), Some("\"voice.holdToTalk\" must be true or false"));
        assert!(hold);
    }

    #[gpui::test]
    fn general_lists_the_pets_and_sends_each_change_to_the_host(cx: &mut TestAppContext) {
        let (url, seen) = settings_host();
        let dir = tempfile::tempdir().unwrap();
        let (commands, _unused) = channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup {
                client: Arc::new(Client::new(&url, Some("t".into()))),
                settings: Arc::new(SettingsStore::new(dir.path().join("s.json"))),
                host_name: "PC".into(),
            });
            state
        });
        let window = cx.add_window(|_, cx| SettingsView::new(state.clone(), cx));
        wait_for(cx, |cx| window.read_with(cx, |v, _| v.pages.pets.loaded()).unwrap());
        let names = window
            .read_with(cx, |v, _| v.pages.pets.records().iter().map(|r| r.name.clone()).collect::<Vec<_>>())
            .unwrap();
        assert_eq!(names, ["Ghost", "Bunny"]);

        // The switch of the second pet is one PATCH with one field, and the host's answer is what shows.
        window
            .update(cx, |v, _, cx| v.set_pet_field("agent-2".into(), serde_json::json!({ "enabled": true }), cx))
            .unwrap();
        wait_for(cx, |cx| window.read_with(cx, |v, _| v.pages.pets.get("agent-2").is_some_and(|p| p.enabled)).unwrap());
        assert!(seen.lock().unwrap().iter().any(|l| l == r#"PATCH /v1/agent-records/agent-2 HTTP/1.1 {"enabled":true}"#));

        // A chat background is one setting, and a limit one number.
        window.update(cx, |v, _, cx| v.choose_background("dusk".into(), cx)).unwrap();
        wait_for(cx, |_| seen.lock().unwrap().iter().any(|l| l == r#"PATCH /v1/settings HTTP/1.1 {"chat":{"background":"dusk"}}"#));
        window
            .update(cx, |v, _, cx| {
                v.inputs.paste_chars.input.update(cx, |i, cx| i.set_text("8000", cx));
                v.save_number("chat.pasteAttachmentChars", cx);
            })
            .unwrap();
        wait_for(cx, |_| seen.lock().unwrap().iter().any(|l| l.ends_with(r#"{"chat":{"pasteAttachmentChars":8000}}"#)));

        // Remove asks once, then removes the pet that is not the first. The first one never asks.
        window.update(cx, |v, _, cx| v.remove_pet("agent-2".into(), cx)).unwrap();
        assert!(!seen.lock().unwrap().iter().any(|l| l.starts_with("DELETE /v1/agent-records")));
        window.update(cx, |v, _, cx| v.remove_pet("agent-2".into(), cx)).unwrap();
        wait_for(cx, |cx| window.read_with(cx, |v, _| v.pages.pets.get("agent-2").is_none()).unwrap());
        assert!(!window.read_with(cx, |v, _| v.pages.pets.can_remove("agent-1")).unwrap());
    }

    #[gpui::test]
    fn each_pet_row_gets_its_idle_image_once_the_sheets_load(cx: &mut TestAppContext) {
        let (url, _seen) = settings_host();
        let dir = tempfile::tempdir().unwrap();
        let (commands, _unused) = channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup {
                client: Arc::new(Client::new(&url, Some("t".into()))),
                settings: Arc::new(SettingsStore::new(dir.path().join("s.json"))),
                host_name: "PC".into(),
            });
            state
        });
        let window = cx.add_window(|_, cx| SettingsView::new(state.clone(), cx));
        wait_for(cx, |cx| window.read_with(cx, |v, _| v.pages.pets.loaded() && v.thumb_of.len() == 2).unwrap());
        window
            .read_with(cx, |v, _| {
                for id in ["agent-1", "agent-2"] {
                    let hash = v.thumb_of.get(id).unwrap_or_else(|| panic!("{id} has no thumb entry"));
                    assert!(v.thumbs.contains_key(hash), "{id} has no image under {hash:?}");
                }
            })
            .unwrap();
    }

    /// A settings view over the sample host with its pets loaded, in a window that shows the Pets list.
    fn pets_view(
        cx: &mut TestAppContext,
    ) -> (gpui::WindowHandle<SettingsView>, gpui::VisualTestContext, Arc<Mutex<Vec<String>>>, tempfile::TempDir) {
        let (url, seen) = settings_host();
        let dir = tempfile::tempdir().unwrap();
        let (commands, _unused) = channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup {
                client: Arc::new(Client::new(&url, Some("t".into()))),
                settings: Arc::new(SettingsStore::new(dir.path().join("s.json"))),
                host_name: "PC".into(),
            });
            state
        });
        let window = cx.add_window(|_, cx| SettingsView::new(state.clone(), cx));
        let mut vcx = gpui::VisualTestContext::from_window(window.into(), cx);
        vcx.simulate_resize(gpui::size(gpui::px(760.0), gpui::px(600.0)));
        wait_for(&mut vcx, |cx| window.read_with(cx, |v, _| v.pages.pets.loaded()).unwrap());
        vcx.run_until_parked();
        (window, vcx, seen, dir)
    }

    fn click_selector(vcx: &mut gpui::VisualTestContext, selector: &'static str) {
        let bounds = vcx.debug_bounds(selector).unwrap_or_else(|| panic!("{selector} is drawn"));
        vcx.simulate_click(bounds.center(), gpui::Modifiers::none());
        vcx.run_until_parked();
    }

    fn deletes(seen: &Arc<Mutex<Vec<String>>>) -> usize {
        seen.lock().unwrap().iter().filter(|l| l.starts_with("DELETE /v1/agent-records")).count()
    }

    #[gpui::test]
    fn the_trash_button_asks_in_a_dialog_and_does_not_open_the_pet(cx: &mut TestAppContext) {
        let (window, mut vcx, seen, _dir) = pets_view(cx);
        click_selector(&mut vcx, "pet-remove-2");
        window.read_with(&vcx, |v, _| {
            assert_eq!(v.pet_open, None, "the row did not open");
            assert_eq!(v.pet_confirm.as_deref(), Some("agent-2"));
        })
        .unwrap();
        assert!(vcx.debug_bounds("remove-pet-sheet").is_some(), "the dialog is drawn");
        assert!(vcx.debug_bounds("remove-pet-cancel").is_some() && vcx.debug_bounds("remove-pet-confirm").is_some());
        assert_eq!(super::pages::remove_pet_title("Bunny"), "Remove Bunny?");
        assert_eq!(deletes(&seen), 0, "asking deletes nothing");

        // Cancel keeps the pet.
        click_selector(&mut vcx, "remove-pet-cancel");
        assert!(vcx.debug_bounds("remove-pet-sheet").is_none(), "Cancel closed the dialog");
        assert_eq!(deletes(&seen), 0);
        assert!(window.read_with(&vcx, |v, _| v.pages.pets.get("agent-2").is_some()).unwrap());

        // Remove deletes it.
        click_selector(&mut vcx, "pet-remove-2");
        click_selector(&mut vcx, "remove-pet-confirm");
        wait_for(&mut vcx, |cx| window.read_with(cx, |v, _| v.pages.pets.get("agent-2").is_none()).unwrap());
        assert_eq!(deletes(&seen), 1);
        assert_eq!(window.read_with(&vcx, |v, _| (v.pet_open.clone(), v.pet_confirm.clone())).unwrap(), (None, None));
    }

    #[gpui::test]
    fn the_switch_changes_only_enabled_and_a_click_elsewhere_on_the_row_opens_the_page(cx: &mut TestAppContext) {
        let (window, mut vcx, seen, _dir) = pets_view(cx);
        click_selector(&mut vcx, "pet-on-2");
        wait_for(&mut vcx, |cx| window.read_with(cx, |v, _| v.pages.pets.get("agent-2").is_some_and(|p| p.enabled)).unwrap());
        assert!(seen.lock().unwrap().iter().any(|l| l == r#"PATCH /v1/agent-records/agent-2 HTTP/1.1 {"enabled":true}"#));
        assert_eq!(window.read_with(&vcx, |v, _| v.pet_open.clone()).unwrap(), None, "the switch did not open the page");

        // The row's left edge is the pet's image, and a click there opens the page.
        let row = vcx.debug_bounds("pet-row-2").expect("the row is drawn");
        vcx.simulate_click(gpui::point(row.left() + gpui::px(10.0), row.center().y), gpui::Modifiers::none());
        vcx.run_until_parked();
        assert_eq!(window.read_with(&vcx, |v, _| v.pet_open.clone()).unwrap().as_deref(), Some("agent-2"));
    }

    #[gpui::test]
    fn a_pets_page_shows_only_its_own_settings_and_the_shared_groups_stay_on_the_list(cx: &mut TestAppContext) {
        let (window, mut vcx, seen, _dir) = pets_view(cx);
        assert!(vcx.debug_bounds("chat-background").is_some(), "the list page shows the background");
        let on_list = window.update(&mut vcx, |v, _, cx| v.general_page(cx).len()).unwrap();
        assert!(on_list > 1);
        click_selector(&mut vcx, "pet-row-2");
        let on_page = window.update(&mut vcx, |v, _, cx| v.general_page(cx).len()).unwrap();
        assert_eq!(on_page, 1, "a pet's page is one section list of its own");
        assert!(vcx.debug_bounds("pet-done").is_some(), "Done is on the page");
        assert!(vcx.debug_bounds("chat-background").is_none(), "the background is not on a pet's page");
        assert!(vcx.debug_bounds("pet-row-2").is_none(), "the list is not on a pet's page");

        // A shared setting is one write of the shared key, whichever pet is open.
        window.update(&mut vcx, |v, _, cx| v.choose_background("dusk".into(), cx)).unwrap();
        wait_for(&mut vcx, |_| seen.lock().unwrap().iter().any(|l| l == r#"PATCH /v1/settings HTTP/1.1 {"chat":{"background":"dusk"}}"#));
        let patches: Vec<String> = seen.lock().unwrap().iter().filter(|l| l.starts_with("PATCH")).cloned().collect();
        assert_eq!(patches, [r#"PATCH /v1/settings HTTP/1.1 {"chat":{"background":"dusk"}}"#.to_string()], "no per-pet write");
        click_selector(&mut vcx, "pet-done");
        assert!(vcx.debug_bounds("chat-background").is_some(), "the shared groups are back on the list");
    }

    #[gpui::test]
    fn a_pop_up_menu_opens_with_one_press_and_a_pick_closes_it(cx: &mut TestAppContext) {
        let (url, seen) = settings_host();
        let dir = tempfile::tempdir().unwrap();
        let (commands, _unused) = channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup {
                client: Arc::new(Client::new(&url, Some("t".into()))),
                settings: Arc::new(SettingsStore::new(dir.path().join("s.json"))),
                host_name: "PC".into(),
            });
            state
        });
        let window = cx.add_window(|_, cx| SettingsView::new(state.clone(), cx));
        window.update(cx, |v, _, cx| v.open_tab(SettingsTab::Memory, cx)).unwrap();
        wait_for(cx, |cx| window.read_with(cx, |v, _| v.pages.form.loaded()).unwrap());
        // The harness row is a pop-up menu. Opening it and picking Same as the chat sends one patch that clears the model too.
        window.update(cx, |v, _, _| v.menu = Some("select-memory.reflectAgent".into())).unwrap();
        cx.run_until_parked();
        window
            .update(cx, |v, _, cx| {
                v.menu = None;
                v.choose_agent("memory.reflectAgent", Some("claude".into()), cx)
            })
            .unwrap();
        wait_for(cx, |_| {
            seen.lock().unwrap().iter().any(|l| l.contains(r#""reflectAgent":"claude""#) && l.contains(r#""reflectModel":null"#))
        });
        assert!(window.read_with(cx, |v, _| v.menu.is_none()).unwrap());
    }

    #[gpui::test]
    fn a_picker_list_floats_inside_the_window_and_esc_or_a_click_outside_closes_it(cx: &mut TestAppContext) {
        let (url, _seen) = settings_host();
        let dir = tempfile::tempdir().unwrap();
        let (commands, _unused) = channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup {
                client: Arc::new(Client::new(&url, Some("t".into()))),
                settings: Arc::new(SettingsStore::new(dir.path().join("s.json"))),
                host_name: "PC".into(),
            });
            state
        });
        let window = cx.add_window(|_, cx| SettingsView::new(state.clone(), cx));
        window.update(cx, |v, _, cx| v.open_tab(SettingsTab::Memory, cx)).unwrap();
        wait_for(cx, |cx| window.read_with(cx, |v, _| v.pages.form.loaded()).unwrap());
        let mut vcx = gpui::VisualTestContext::from_window(window.into(), cx);
        vcx.simulate_resize(gpui::size(gpui::px(640.0), gpui::px(480.0)));
        let key = "select-memory.reflectAgent";
        let open = |vcx: &mut gpui::VisualTestContext| {
            window
                .update(vcx, |v, window, cx| {
                    v.menu = Some(key.into());
                    window.focus(&v.menu_focus, cx);
                    cx.notify();
                })
                .unwrap();
            vcx.run_until_parked();
        };
        open(&mut vcx);
        let list = vcx.debug_bounds("select-memory.reflectAgent-list").expect("the list is drawn");
        let screen = gpui::Bounds::new(gpui::point(gpui::px(0.0), gpui::px(0.0)), gpui::size(gpui::px(640.0), gpui::px(480.0)));
        assert!(screen.contains(&list.origin) && screen.contains(&list.bottom_right()), "the list stays inside a 640 x 480 window: {list:?}");
        vcx.simulate_keystrokes("escape");
        assert!(window.read_with(&vcx, |v, _| v.menu.is_none()).unwrap(), "Esc closed the list");
        open(&mut vcx);
        vcx.simulate_click(gpui::point(gpui::px(300.0), gpui::px(470.0)), gpui::Modifiers::none());
        vcx.run_until_parked();
        assert!(window.read_with(&vcx, |v, _| v.menu.is_none()).unwrap(), "a click outside closed the list");
    }

    #[gpui::test]
    fn a_device_switch_moves_at_once_and_goes_back_when_the_host_refuses(cx: &mut TestAppContext) {
        let (url, seen) = settings_host();
        let dir = tempfile::tempdir().unwrap();
        let (commands, _unused) = channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup {
                client: Arc::new(Client::new(&url, Some("t".into()))),
                settings: Arc::new(SettingsStore::new(dir.path().join("s.json"))),
                host_name: "PC".into(),
            });
            state
        });
        let window = cx.add_window(|_, cx| SettingsView::new(state.clone(), cx));
        window.update(cx, |v, _, cx| v.open_tab(SettingsTab::Devices, cx)).unwrap();
        wait_for(cx, |cx| window.read_with(cx, |v, _| v.pages.devices.loaded()).unwrap());
        let screen = |cx: &mut TestAppContext, id: &str| {
            window
                .read_with(cx, |v, _| v.pages.devices.rows(0).into_iter().find(|r| r.id == id).map(|r| r.screen))
                .unwrap()
        };
        let titles = window
            .read_with(cx, |v, _| v.pages.devices.rows(0).into_iter().map(|r| r.title).collect::<Vec<_>>())
            .unwrap();
        assert_eq!(titles, ["This PC", "Work iPhone"]);

        window.update(cx, |v, _, cx| v.toggle_device_screen("d1".into(), true, cx)).unwrap();
        assert_eq!(screen(cx, "d1"), Some(true), "moves before the host answers");
        wait_for(cx, |_| seen.lock().unwrap().iter().any(|l| l.starts_with("PUT /v1/devices/d1/screen")));
        assert!(seen.lock().unwrap().iter().any(|l| l == r#"PUT /v1/devices/d1/screen HTTP/1.1 {"enabled":true}"#));
        assert_eq!(screen(cx, "d1"), Some(true));

        window.update(cx, |v, _, cx| v.toggle_device_screen("d2".into(), true, cx)).unwrap();
        assert_eq!(screen(cx, "d2"), Some(true));
        wait_for(cx, |cx| window.read_with(cx, |v, _| v.page_error().is_some()).unwrap());
        assert_eq!(screen(cx, "d2"), Some(false), "put back after the 404");
        assert_eq!(window.read_with(cx, |v, _| v.page_error()).unwrap().as_deref(), Some("no such device"));
    }

    #[gpui::test]
    fn a_destructive_button_calls_the_host_on_the_second_press_and_a_503_shows_the_hosts_line(cx: &mut TestAppContext) {
        use ironpet_shell_core::data_actions::Action;

        let (url, seen) = settings_host();
        let dir = tempfile::tempdir().unwrap();
        let (commands, _unused) = channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup {
                client: Arc::new(Client::new(&url, Some("t".into()))),
                settings: Arc::new(SettingsStore::new(dir.path().join("s.json"))),
                host_name: "PC".into(),
            });
            state
        });
        let window = cx.add_window(|_, cx| SettingsView::new(state.clone(), cx));
        window.update(cx, |v, _, cx| v.open_tab(SettingsTab::Memory, cx)).unwrap();
        wait_for(cx, |cx| window.read_with(cx, |v, _| v.pages.form.loaded()).unwrap());
        let forgets = || seen.lock().unwrap().iter().filter(|l| l.contains("/v1/memory/forget-all")).count();

        window.update(cx, |v, _, cx| v.press_data(Action::ForgetMemory, cx)).unwrap();
        cx.run_until_parked();
        assert_eq!(forgets(), 0, "the first press only asks");
        assert_eq!(window.read_with(cx, |v, _| v.confirm.open()).unwrap(), Some(Action::ForgetMemory));

        window.update(cx, |v, _, cx| v.press_data(Action::ForgetMemory, cx)).unwrap();
        wait_for(cx, |_| forgets() == 1);
        assert!(seen.lock().unwrap().iter().any(|l| l == r#"POST /v1/memory/forget-all HTTP/1.1 {"confirm":true}"#));
        assert_eq!(window.read_with(cx, |v, _| v.confirm.open()).unwrap(), None);

        window.update(cx, |v, _, cx| v.press_data(Action::DeleteCaptures, cx)).unwrap();
        window.update(cx, |v, _, cx| v.press_data(Action::DeleteCaptures, cx)).unwrap();
        wait_for(cx, |cx| window.read_with(cx, |v, _| v.pages.data.unavailable(Action::DeleteCaptures).is_some()).unwrap());
        let message = window
            .read_with(cx, |v, _| v.pages.data.unavailable(Action::DeleteCaptures).map(str::to_string))
            .unwrap();
        assert_eq!(message.as_deref(), Some("Screen capture is not available on this host"));
        assert_eq!(window.read_with(cx, |v, _| v.page_error()).unwrap(), None, "not a generic error");
    }
}

