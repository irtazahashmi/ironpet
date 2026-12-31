//! The tabs Memory, Inbox, Prompts, Writing style, Connections, Voice, Meetings, Usage and Screen. Each reads the host's settings and
//! sends one change at a time. The wording, ranges and what each control does are in `ironpet_shell_core::settings_form` and the models
//! of each tab. This file draws them and wires the clicks.

use std::sync::Arc;
use std::time::Duration;

use gpui::{div, prelude::*, px, relative, rgb, Context, Div, Entity, SharedString, Stateful};
use ironpet_shell_core::data_actions::{self, Action, ExportFile, Note};
use ironpet_shell_core::devices::{NO_DEVICES, SCREEN_TEXT_HELP};
use ironpet_shell_core::host_parts::Control;
use ironpet_shell_core::meeting_live;
use ironpet_shell_core::meeting_page::{self, MeetingAction};
use ironpet_shell_core::pages::PagesHost;
use ironpet_shell_core::prompts::PromptState;
use ironpet_shell_core::reply_draft_settings;
use ironpet_shell_core::settings_form::{self, stepper_label};
use ironpet_shell_core::setup::SettingsTab;
use ironpet_shell_core::desktop_settings::PetSize;
use ironpet_shell_core::theme::{TextSize, ThemeChoice};
use ironpet_shell_core::usage::{self, Range};
use ironpet_shell_core::writing_style::website_scope;

mod agents;
mod api_keys;
pub(super) use api_keys::ApiKeyInputs;
mod connect_apps;
mod desktop_agent;
pub(super) use connect_apps::ConnectInputs;
pub(super) use desktop_agent::DesktopAgentInputs;
mod pet_gallery;
pub(super) use pet_gallery::GalleryUi;
mod models;
mod server;
mod skills;
pub(super) use server::ServerPanel;
mod sessions;
mod updates;

use super::{AddScope, Effect, Field, OpenMemory, OpenScreen, PageInputs, SettingsView, Synced};
use crate::text_input::{InputEvent, TextInput};
use crate::ui::{self, button, framed, heading, muted, pill, OwnClick};
use ironpet_shell_core::shortcuts::{self, Shortcut};

/// What the Memory page's source switches do, as the Mac words it.
const MEMORY_NOTE: &str = "Chats covers your chats and automation answers, meetings the meeting summaries, and the screen the text of screen captures. Once an hour, PET sends what is new from each source that is on to the pet that already had it, which names the facts worth keeping. Each pass uses that pet's quota and shows as Memory in the Usage tab.";
const INBOX_SCAN_NOTE: &str = "Chats and the screen are off by default, since each scan sends text to an agent. The chat goes to its own agent, the screen text to the agent of the current chat and a meeting's action items to the summary agent. The agent only answers: it can add an item or add information to one, and never marks anything done. An item already in the Inbox is not added again, and one you removed does not come back. Apps on the screen capture skip list and secure fields are never read.";
const INBOX_REVIEW_NOTE: &str = "An agent looks at each item's pull request, ticket, mail thread or calendar event with the same tools as the chat: your MCP servers and command-line tools such as gh, acli, gws and hc. It runs in the permission mode you picked for the agent in the chat, and a request that mode still asks about is refused. It resolves an item only with evidence it read, adds a dated note with the current state, and merges items about the same thing. The prompt tells it to only read, never to comment, reply, merge or change anything outside ironpet. Items added in the last hour and items labelled keep are skipped. Each run sends item titles and notes to your chat's agent. Off by default.";
const MEMORY_DATA_NOTE: &str = "Stored on the host in ironpet.db. Export saves a Markdown copy of each page to the folder you pick; ironpet does not read it back.";
const PROMPTS_NOTE: &str = "What PET tells the pet on its own. Changes apply to the next run. Words in braces, such as {name}, are filled in on each run.";
const WRITING_NOTE: &str = "Reply drafts and rewrites follow the rules for the app or website you are in and the rules for all apps. ironpet adds rules from messages you send and from how you change its drafts. A rule you edit stays as you wrote it, and a rule you delete is not learned again.";
const VOICE_NOTE: &str = "Hold the shortcut or the chat's microphone button, speak, and let go. The text lands in the chat box. With Hold to talk off, press once to start and again to stop. Esc cancels.";
const SERVER_NOTE: &str = "One OpenAI-style server does both: /audio/transcriptions for voice notes and /audio/speech for replies. ironpet ships no models. While voice notes are off, nothing is sent except a reply you read with its speaker button; with a remote server, recordings and reply text leave the host. The key is kept on the host and is never shown again.";
const MEETINGS_NOTE: &str = "Off by default. Turning it on needs speech: a voice server under Voice, or the models on the server's computer when that is a Windows or Linux computer. When on, \"Start meeting transcript\" appears in the pet's menu. It records your microphone as Me and one app's audio as Them, sends both to that server in chunks, and keeps the audio and transcript in ~/.ironpet/meetings on the host. \"Record meeting in the room\" in the same menu records only your microphone, like a voice recorder, and tells the speakers apart by voice. Tell everyone on the call or in the room.";
const MIC_IGNORE_NOTE: &str = "Apps here never count as holding the microphone for a call: ironpet makes no call offer for them and still speaks replies while they listen. Add dictation apps this way. Choosing an app also covers its helper processes.";
const SPEAKERS_NOTE: &str = "Splits the other side of a call into speakers. After a meeting ironpet asks who each unnamed voice is, and recognises named voices in later meetings. Voiceprints are biometric data. Each device keeps them in its own encrypted store. Named voices sync to the devices you have paired with the host and nowhere else, and forgetting a voice forgets it on those devices too. The people recognised have not consented, so tell them. Turning this on downloads about 21 MB of models once.";
const CALLS_NOTE: &str = "When another app, such as WhatsApp, Zoom or a browser, uses your microphone for about 10 seconds, PET asks whether to record the call. Nothing is recorded until you click Record.";
const ROOM_NOTE: &str = "Off by default. About 5 minutes before an event that has a location and no Zoom, Teams, Meet or other call link, PET asks whether to record it in the room, and names the meeting after the event. ironpet reads event titles, locations, links and notes on the host only, and changes nothing in your calendar. Nothing is recorded until you click Record in the room.";
const SUMMARY_NOTE: &str = "When a meeting ends, the transcript is sent to the summary harness, which only gets the meeting folder and has every permission request refused: it can read the transcript and answer, and it cannot change files or run commands. ironpet writes summary.md itself. The server, model and key are the ones under Voice.";
#[cfg(target_os = "macos")]
const READS_THROUGH: &str = " through Accessibility";
#[cfg(not(target_os = "macos"))]
const READS_THROUGH: &str = "";

/// The note under the Screen capture switch. On a Mac it names Accessibility, which is the Mac's own way of reading windows.
fn screen_note() -> String {
    format!("Off by default. When on, ironpet reads the text of the window you are using{READS_THROUGH}, with no rules for particular apps, and keeps what changed in ~/.ironpet/ironpet.db on the host. Keys, tokens and passwords are replaced by [redacted:\u{2026}] before the text is stored, and password fields are never read. Your pets can search it with the screen_search and screen_window tools. Nothing leaves the host otherwise. Password managers and private browser windows are never captured. When off, nothing is read.")
}
const JOURNAL_NOTE: &str = "Once an hour while you are active, and once more when the day ends, your active agent writes a few lines about what you did, from your screen captures (when capture is on), meetings, tasks, chat and agent runs. Only text ironpet already keeps is sent, only to that agent, and the entries stay in ~/.ironpet/ironpet.db on the host. Excluded apps, private windows and denied sites never reach it. Your pets can read it with the journal_get tool.";
#[cfg(target_os = "macos")]
const OCR_TO: &str = " to Accessibility";
#[cfg(not(target_os = "macos"))]
const OCR_TO: &str = "";

/// The note under the screenshot fallback switch.
fn ocr_note() -> String {
    format!("Some windows (a canvas, a remote desktop, a game) expose no text{OCR_TO}. With this on, ironpet takes a screenshot of that window, reads its text on the host, and drops the image. The image is never saved to disk. With it off, such windows are skipped.")
}
const EXCLUDE_NOTE: &str = "These apps are not read at all. Password managers, authenticator apps and private browser windows are always excluded and do not need to be listed.";
const DESKTOP_NOTE: &str = "Off by default. When on, your pets can read and operate other apps through Accessibility with the desktop_* tools, using the Accessibility access ironpet has. They press buttons, set text, pick options, tick boxes, expand rows and focus elements, open web addresses, and can press keys in one app. They send no mouse events. Password fields, password managers, the apps you excluded from screen capture and private browser windows are never read or operated, and nothing works while capture is paused. An action on an element or window that says send, pay, delete, submit or buy waits for your Approve. So does a key press of Cmd+Return, Cmd+Q or Cmd+W, or of Return or a Cmd combo in such a window. A window picture needs Screen Recording access.";
const USAGE_NOTE: &str = "Only what ironpet runs itself: chat (Telegram included), automation prompts, meeting summaries and transcription. Band sessions and Claude Code or Codex sessions started elsewhere are not counted. Numbers come from the harness or provider, never estimated, and stay on the host.";
const AUTO_APPROVE_NOTE: &str = "Scripts a pet writes can run shell commands without review. A command, script or prompt a pet writes waits for your Approve first, unless auto-approve is on.";
const AUTO_FIX_NOTE: &str = "When a poll, script, shell command or prompt fails, ironpet sends the error to the current chat and asks your pet to fix it with the automation tools. Changes to a command, script or prompt still wait for your Approve. At most one request per automation every 6 hours, and only after it has run fine since the last one.";
const REMOTE_NOTE: &str = "Off by default. When on, this app listens on the address you pick below over HTTPS, so a phone can pair with the host. A paired device with its own token can read and change your Inbox, and anything else that reaches the port is refused without one. On a public Wi-Fi, others on that network can reach the pairing endpoint, so keep it off there. Turning it off closes the port and every open connection, and paired devices stay paired. Phones can reach the host only while this app runs.";
const PAIR_CODE_NOTE: &str = "A phone that cannot scan shows six digits while it waits. Type them here and the phone gets its Allow request.";
const PAIR_MAC_NOTE: &str = "On the other Mac, open Settings, Devices, press Copy pairing link and paste it here. The other Mac then shows an Allow request.";
const JOB_HOST_NOTE: &str = "The inbox scan, inbox review, memory digest and writing style learning run on one machine. The others take the choice with their next sync.";
const WEEKLY_REVIEW_NOTE: &str = "Once a week your agent reads the time ledger and what screen capture saw, finds the routines that cost the most time, and posts one report to the chat with a way to make each one faster. The agent can only read: it cannot change files, tasks or automations, or send anything. The report stays on the host.";
const PROJECT_RULES_NOTE: &str = "The first matching rule files the time under that project. An address pattern such as github.com/acme/* counts every page under it as the project. An app name or bundle id counts everything in that app. Agents read the result with time_report and group_by project.";
const FIXED_KEY_NOTE: &str = "Typing key, can't be changed";
const CHANGE_SHORTCUT_LINK: &str = "Change in Keyboard shortcuts";
const SPOKEN_NOTE: &str = "Press the shortcut and talk. When you stop, or press it again, what you said is sent to the chat as a message, in the same conversation as the messages you type. After the reply, and after the pet has read it aloud, it listens again until you press Esc. The microphone is off while the reply is written and read. It needs voice notes on, since the same server transcribes it. Jobs the chat starts while a reply is being read aloud say when they are done, failed or need an OK, unless no speech model is set.";
const WAKE_NOTE: &str = "Off by default. While it is on, the microphone is open and each stretch of speech is read by the model on this computer, which only checks whether it opens with the phrase. Nothing is kept or sent. The microphone closes during a spoken conversation and listens again when it ends. Turning it off closes the microphone at once.";
const QR_NOTE: &str = "Scan this with the ironpet app on your phone. The code works once and expires in five minutes.";
const CUSTOM_ADDRESS_NOTE: &str = "An IPv4 address of this computer makes phones connect to it over HTTPS. Use the address your phone can reach, such as a Tailscale one.";
const NUDGES_NOTE: &str = "Quiet holds back the welcome-back summary and new task suggestions. Outside work hours, reminders and those bubbles also wait. Approvals, failures and automations you scheduled still come through.";
const PASTE_NOTE: &str = "Pasting more than either limit adds the text to the chat as a pasted-text.txt attachment. The pet still reads all of it. Characters: 500 to 100,000. Lines: 10 to 2,000.";
const REPLY_DRAFT_OLD_HOST: &str = "Reply draft settings need a newer ironpet on the host.";
/// The line under the reply draft rows. The account name that is always included is the Mac's or Windows' own.
fn reply_draft_note(platform: reply_draft_settings::Platform) -> String {
    let account = if platform == reply_draft_settings::Platform::Windows { "Windows" } else { "Mac" };
    format!("Without an agent, the active chat's agent writes the draft. Cheapest is Haiku for Claude Code and the agent's default for the others. Names in chat apps are how you appear in Slack, Teams and other chats, separated by commas. Reply drafts are always written as you. Your {account} account name is always included.")
}
const BACKGROUND_NOTE: &str = "Shown behind the messages. A custom image is copied into ~/.ironpet/backgrounds on the host and scaled to fill the panel.";
const USAGE_TABLE_NOTE: &str = "A dash means the harness or provider did not report it. Time is the turn length for pets and the audio length the provider reported for transcription.";

/// The question of the dialog that removes a pet, as the Mac's alert words it.
pub(super) fn remove_pet_title(name: &str) -> String {
    format!("Remove {name}?")
}

/// A section: an optional heading, rows in a card, and a note under it.
fn group(title: Option<&'static str>, rows: Vec<Div>, note: Option<String>) -> Div {
    group_with(title.map(SharedString::from), rows, note)
}

fn group_with(title: Option<SharedString>, rows: Vec<Div>, note: Option<String>) -> Div {
    let p = ui::palette();
    let mut card = div().flex().flex_col().rounded_md().bg(crate::ui::card_fill()).px_3();
    for (ix, row) in rows.into_iter().enumerate() {
        card = card.child(if ix == 0 {
            row
        } else {
            row.border_t_1().border_color(crate::ui::field_edge())
        });
    }
    div()
        .flex()
        .flex_col()
        .gap_2()
        .children(title.map(|t| div().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).text_color(rgb(p.text)).child(t)))
        .child(card)
        .children(note.map(muted))
}

/// A label with its help text on the left and a control on the right.
/// The help shows as a tooltip on the label, as on the Mac, never as a line under it.
fn line(label: impl Into<SharedString>, help: Option<&'static str>, control: impl IntoElement) -> Div {
    let label: SharedString = label.into();
    let title = div().min_w(px(0.0)).overflow_hidden().whitespace_nowrap().text_ellipsis().text_size(crate::ui::tpx(12.0)).child(label.clone());
    let title: gpui::AnyElement = match help {
        Some(text) => title.id(SharedString::from(format!("help-{label}"))).tooltip(ui::tooltip(text)).into_any_element(),
        None => title.into_any_element(),
    };
    div()
        .flex()
        .items_center()
        .gap_3()
        .py_2()
        .child(
            div()
                .flex_1()
                .min_w(px(0.0))
                .flex()
                .flex_col()
                .gap_0p5()
                .child(div().flex().min_w(px(0.0)).child(title)),
        )
        .child(div().flex_none().child(control))
}

/// A sentence that wraps over as many lines as it needs, and a control on the right. For a line that explains something, such as a
/// notice, where an ellipsis would hide the reason.
fn wrapped_line(text: impl Into<SharedString>, control: impl IntoElement) -> Div {
    div()
        .flex()
        .items_center()
        .gap_3()
        .py_2()
        .child(div().flex_1().min_w(px(0.0)).text_size(crate::ui::tpx(12.0)).child(text.into()))
        .child(div().flex_none().child(control))
}

/// A title with its detail under it, which wraps, and a control on the right.
fn shortcut_line(title: &'static str, detail: &'static str, control: impl IntoElement) -> Div {
    div()
        .flex()
        .items_center()
        .gap_3()
        .child(div().flex_1().min_w(px(0.0)).flex().flex_col().gap_0p5().child(div().text_size(crate::ui::tpx(12.0)).child(title)).child(muted(detail)))
        .child(div().flex_none().child(control))
}

/// A label with a wide control under it.
fn stacked(label: impl Into<SharedString>, help: Option<&str>, control: impl IntoElement) -> Div {
    div()
        .flex()
        .flex_col()
        .gap_1p5()
        .py_2()
        .child(div().text_size(crate::ui::tpx(12.0)).child(label.into()))
        .children(help.map(|h| muted(h.to_string())))
        .child(control)
}

fn text_line(text: impl Into<SharedString>) -> Div {
    div().py_2().text_size(crate::ui::tpx(12.0)).child(text.into())
}

/// A row that does something when pressed.
fn pressable(
    id: impl Into<gpui::ElementId>,
    body: Div,
    on_click: impl Fn(&gpui::ClickEvent, &mut gpui::Window, &mut gpui::App) + 'static,
) -> Div {
    div().child(div().id(id).cursor_pointer().on_click(on_click).child(body))
}

/// An icon in the text colour.
fn glyph(path: &'static str, size: f32, colour: u32) -> gpui::Svg {
    gpui::svg().path(path).size(px(size)).flex_none().text_color(rgb(colour))
}

type ClickHandler = Box<dyn Fn(&gpui::ClickEvent, &mut gpui::Window, &mut gpui::App)>;

/// The Mac's stepper: up and down arrows in one small capsule.
fn stepper(
    id: SharedString,
    enabled: bool,
    up: impl Fn(&gpui::ClickEvent, &mut gpui::Window, &mut gpui::App) + 'static,
    down: impl Fn(&gpui::ClickEvent, &mut gpui::Window, &mut gpui::App) + 'static,
) -> Div {
    let p = ui::palette();
    let half = |suffix: &str, icon: &'static str, handler: ClickHandler| {
        div()
            .id(SharedString::from(format!("{id}-{suffix}")))
            .w(px(22.0))
            .h(px(12.0))
            .flex()
            .items_center()
            .justify_center()
            .when(enabled, |c| c.cursor_pointer().hover(|s| s.bg(crate::ui::field_hover_fill())).on_click(handler))
            .child(glyph(icon, 8.0, p.text))
    };
    div()
        .flex()
        .flex_col()
        .rounded(px(5.0))
        .overflow_hidden()
        .bg(crate::ui::field_fill())
        .opacity(if enabled { 1.0 } else { 0.4 })
        .child(half("up", "icons/chevron-up.svg", Box::new(up)))
        .child(half("down", "icons/chevron-down.svg", Box::new(down)))
}

/// One choice of a segmented control. The caller adds the click.
fn segment(id: impl Into<SharedString>, label: impl Into<SharedString>, chosen: bool, enabled: bool) -> Stateful<Div> {
    div()
        .id(id.into())
        .px_3()
        .py_1()
        .rounded(px(5.0))
        .text_size(crate::ui::tpx(12.0))
        .when(chosen, |c| c.bg(crate::ui::field_hover_fill()).font_weight(gpui::FontWeight::SEMIBOLD))
        .when(!enabled, |c| c.opacity(0.4))
        .when(enabled, |c| c.cursor_pointer())
        .child(label.into())
}

/// Two or more choices side by side in one capsule, as the Mac draws "Voice runs on".
fn segmented(items: Vec<Stateful<Div>>) -> Div {
    div().flex().p(px(2.0)).rounded_md().bg(crate::ui::field_fill()).children(items)
}

fn id(prefix: &str, key: &str) -> SharedString {
    SharedString::from(format!("{prefix}-{key}"))
}

/// The notification row's label. Every system the app runs on shows system notifications, so every system has the row.
fn system_notifications_label() -> Option<&'static str> {
    if cfg!(target_os = "macos") {
        Some("Show macOS notifications")
    } else if cfg!(windows) {
        Some("Show Windows notifications")
    } else {
        Some("Show system notifications")
    }
}

impl SettingsView {
    pub(super) fn page_inputs(cx: &mut Context<Self>) -> PageInputs {
        fn plain(placeholder: &'static str, cx: &mut Context<SettingsView>) -> Entity<TextInput> {
            cx.new(|cx| TextInput::new(placeholder, cx).commit_on_blur())
        }
        let prompt = cx.new(|cx| TextInput::multiline("The prompt", cx));
        let rule_text = plain("Short and casual, no greeting", cx);
        let rule_query = cx.new(|cx| TextInput::new("Search rules", cx));
        cx.observe(&rule_query, |_, _, cx| cx.notify()).detach();
        let rule_site = plain("mail.example.com", cx);
        let voice_url = plain("http://localhost:8000/v1", cx);
        let voice_model = plain("whisper-1", cx);
        let voice_key = cx.new(|cx| TextInput::masked("Optional", cx));
        let reflect_model = plain("Default", cx);
        let summary_model = plain("Default", cx);
        let my_names = plain("Sam, Sam R.", cx);
        let exclude_app = plain("Bundle id or app name", cx);
        let ignore_app = cx.new(|cx| TextInput::new("Bundle id or app name", cx));
        cx.observe(&ignore_app, |_, _, cx| cx.notify()).detach();
        let composio_key = cx.new(|cx| TextInput::masked("Composio API key", cx));
        let apps_search = cx.new(|cx| TextInput::new("Search all apps", cx));
        // Every change of the text asks the host for matches. The catalogue is on the host, so no request leaves this computer.
        cx.observe(&apps_search, |this, input, cx| this.search_apps(input.read(cx).text().to_string(), cx)).detach();
        let pet_name = plain("Name", cx);
        let pet_model = plain("Empty for the harness's default", cx);
        let pet_instructions = cx.new(|cx| TextInput::multiline("What this pet should know or do", cx).commit_on_blur());
        let paste_chars = plain("4000", cx);
        let paste_lines = plain("60", cx);
        let tg_token = cx.new(|cx| TextInput::masked("Bot token from BotFather", cx));
        let tg_user = cx.new(|cx| TextInput::new("Add a Telegram user id", cx));
        let machine_name = plain("This PC", cx);
        let remote_custom = cx.new(|cx| TextInput::new("https://pc.tailnet.ts.net or 192.168.1.5", cx));
        let shortcut_input = |cx: &mut Context<Self>| cx.new(|cx| TextInput::new("Off", cx));
        let (sc_chat, sc_voice, sc_dictation, sc_spoken, sc_meeting, sc_reply, sc_desktop_agent) =
            (shortcut_input(cx), shortcut_input(cx), shortcut_input(cx), shortcut_input(cx), shortcut_input(cx), shortcut_input(cx), shortcut_input(cx));
        let (sc_capture_window, sc_capture_region, sc_copy_version) = (shortcut_input(cx), shortcut_input(cx), shortcut_input(cx));
        let voice_rename = cx.new(|cx| TextInput::new("Name", cx));
        let stored_voice_key = cx.new(|cx| TextInput::new("Paste the voice key", cx));
        let rule_pattern = cx.new(|cx| TextInput::new("github.com/acme/*", cx));
        let rule_project = cx.new(|cx| TextInput::new("Project", cx));
        for input in [&rule_pattern, &rule_project, &exclude_app] {
            cx.observe(input, |_, _, cx| cx.notify()).detach();
        }
        let pair_code = cx.new(|cx| TextInput::new("123456 or the link on the phone", cx));
        let pair_link = cx.new(|cx| TextInput::new("ironpet://pair?\u{2026}", cx));
        let server_link = cx.new(|cx| TextInput::new("ironpet://pair?\u{2026}", cx));
        let speech_model = plain("mlx-community/Kokoro-82M-bf16", cx);
        let speech_voice = plain("am_puck", cx);
        let new_word = cx.new(|cx| TextInput::new("New term", cx));
        let new_misheard = cx.new(|cx| TextInput::new("Often heard as (comma separated)", cx));
        let work_start = plain("09:00", cx);
        let work_end = plain("17:00", cx);

        // Enter in a field sends it, as the Save button next to it does.
        let on_enter = |cx: &mut Context<Self>,
                        input: &Entity<TextInput>,
                        act: fn(&mut Self, &mut Context<Self>)| {
            cx.subscribe(input, move |this, _, _: &InputEvent, cx| act(this, cx))
                .detach();
        };
        on_enter(cx, &voice_url, |t, cx| t.save_text("voice.baseUrl", cx));
        on_enter(cx, &voice_model, |t, cx| t.save_text("voice.model", cx));
        on_enter(cx, &voice_key, |t, cx| t.save_voice_key(cx));
        on_enter(cx, &reflect_model, |t, cx| t.save_text("memory.reflectModel", cx));
        on_enter(cx, &summary_model, |t, cx| t.save_text("meetings.summaryModel", cx));
        on_enter(cx, &my_names, |t, cx| t.save_names(cx));
        on_enter(cx, &exclude_app, |t, cx| t.exclude_app(cx));
        on_enter(cx, &ignore_app, |t, cx| t.ignore_app(cx));
        on_enter(cx, &composio_key, |t, cx| t.use_step_key(cx));
        on_enter(cx, &rule_text, |t, cx| t.add_rule(cx));
        on_enter(cx, &rule_site, |t, cx| t.add_rule(cx));
        on_enter(cx, &sc_chat, |t, cx| t.save_shortcut(Shortcut::OpenChat, cx));
        on_enter(cx, &sc_voice, |t, cx| t.save_shortcut(Shortcut::Voice, cx));
        on_enter(cx, &sc_dictation, |t, cx| t.save_shortcut(Shortcut::Dictation, cx));
        on_enter(cx, &sc_spoken, |t, cx| t.save_shortcut(Shortcut::Spoken, cx));
        on_enter(cx, &sc_meeting, |t, cx| t.save_shortcut(Shortcut::Meeting, cx));
        on_enter(cx, &sc_reply, |t, cx| t.save_shortcut(Shortcut::ReplyDraft, cx));
        on_enter(cx, &sc_desktop_agent, |t, cx| t.save_shortcut(Shortcut::DesktopAgent, cx));
        on_enter(cx, &sc_capture_window, |t, cx| t.save_shortcut(Shortcut::CaptureWindow, cx));
        on_enter(cx, &sc_capture_region, |t, cx| t.save_shortcut(Shortcut::CaptureRegion, cx));
        on_enter(cx, &sc_copy_version, |t, cx| t.save_shortcut(Shortcut::CopyVersion, cx));
        on_enter(cx, &voice_rename, |t, cx| t.commit_voice_rename(cx));
        on_enter(cx, &stored_voice_key, |t, cx| t.enter_voice_key(cx));
        on_enter(cx, &rule_project, |t, cx| t.add_project_rule(cx));
        on_enter(cx, &pair_code, |t, cx| t.submit_pair_code(cx));
        on_enter(cx, &pair_link, |t, cx| t.submit_pair_link(cx));
        on_enter(cx, &server_link, |t, cx| t.connect_server(cx));
        on_enter(cx, &machine_name, |t, cx| t.save_text("remote.machineName", cx));
        on_enter(cx, &remote_custom, |t, cx| t.save_custom_address(cx));
        on_enter(cx, &speech_voice, |t, cx| t.save_text("speech.voice", cx));
        on_enter(cx, &speech_model, |t, cx| t.save_text("speech.model", cx));
        on_enter(cx, &new_word, |t, cx| t.add_word(cx));
        on_enter(cx, &new_misheard, |t, cx| t.add_word(cx));
        on_enter(cx, &tg_token, |t, cx| t.save_telegram_token(cx));
        on_enter(cx, &tg_user, |t, cx| t.add_telegram_user(cx));
        on_enter(cx, &work_start, |t, cx| t.save_text("nudges.workHours.start", cx));
        on_enter(cx, &work_end, |t, cx| t.save_text("nudges.workHours.end", cx));
        on_enter(cx, &pet_name, |t, cx| t.save_pet(cx));
        on_enter(cx, &pet_model, |t, cx| t.save_pet(cx));
        on_enter(cx, &pet_instructions, |t, cx| t.save_pet(cx));
        on_enter(cx, &paste_chars, |t, cx| t.save_number("chat.pasteAttachmentChars", cx));
        on_enter(cx, &paste_lines, |t, cx| t.save_number("chat.pasteAttachmentLines", cx));
        PageInputs {
            prompt,
            prompt_shown: None,
            rule_text,
            rule_query,
            rule_site,
            rules: Default::default(),
            voice_url: Synced::new(voice_url),
            voice_model: Synced::new(voice_model),
            voice_key,
            reflect_model: Synced::new(reflect_model),
            summary_model: Synced::new(summary_model),
            my_names: Synced::new(my_names),
            exclude_app,
            ignore_app,
            composio_key,
            connect: ConnectInputs::new(cx),
            api_keys: ApiKeyInputs::new(cx),
            programs: Default::default(),
            desktop_agent: DesktopAgentInputs::new(cx),
            apps_search,
            pet_name,
            pet_model,
            pet_instructions,
            paste_chars: Synced::new(paste_chars),
            paste_lines: Synced::new(paste_lines),
            work_start: Synced::new(work_start),
            work_end: Synced::new(work_end),
            tg_token,
            tg_user,
            speech_model: Synced::new(speech_model),
            speech_voice: Synced::new(speech_voice),
            machine_name: Synced::new(machine_name),
            remote_custom,
            pair_code,
            rule_pattern,
            shortcut_chat: Synced::new(sc_chat),
            shortcut_voice: Synced::new(sc_voice),
            shortcut_dictation: Synced::new(sc_dictation),
            shortcut_spoken: Synced::new(sc_spoken),
            shortcut_meeting: Synced::new(sc_meeting),
            shortcut_reply_draft: Synced::new(sc_reply),
            shortcut_desktop_agent: Synced::new(sc_desktop_agent),
            shortcut_capture_window: Synced::new(sc_capture_window),
            shortcut_capture_region: Synced::new(sc_capture_region),
            shortcut_copy_version: Synced::new(sc_copy_version),
            speaker_names: Default::default(),
            voice_rename,
            stored_voice_key,
            rule_project,
            pair_link,
            server_link,
            new_word,
            new_misheard,
            words: Default::default(),
        }
    }

    /// Puts the host's values into the text fields that show them.
    pub(super) fn sync_inputs(&mut self, cx: &mut Context<Self>) {
        self.sync_shortcut_inputs(cx);
        self.sync_program_inputs(cx);
        self.sync_desktop_agent_inputs(cx);
        // After a refusal every field goes back to what the host holds.
        let force = self.pages.form.error().is_some();
        let form = &self.pages.form;
        let text = |key: &str| form.text(key).unwrap_or("").to_string();
        let (url, model, reflect, summary) = (
            text("voice.baseUrl"),
            text("voice.model"),
            text("memory.reflectModel"),
            text("meetings.summaryModel"),
        );
        self.inputs.voice_url.sync(&url, force, cx);
        self.inputs.voice_model.sync(&model, force, cx);
        let speech_model = text("speech.model");
        self.inputs.speech_model.sync(&speech_model, force, cx);
        let speech_voice = text("speech.voice");
        self.inputs.speech_voice.sync(&speech_voice, force, cx);
        let machine_name = text("remote.machineName");
        self.inputs.machine_name.sync(&machine_name, force, cx);
        self.inputs.reflect_model.sync(&reflect, force, cx);
        self.inputs.summary_model.sync(&summary, force, cx);
        let names = form.names_text();
        self.inputs.my_names.sync(&names, force, cx);
        let number = |key: &str| form.int(key).map(|n| n.to_string()).unwrap_or_default();
        let (chars, lines) = (number("chat.pasteAttachmentChars"), number("chat.pasteAttachmentLines"));
        self.inputs.paste_chars.sync(&chars, force, cx);
        self.inputs.paste_lines.sync(&lines, force, cx);
        let (start, end) = (text("nudges.workHours.start"), text("nudges.workHours.end"));
        self.inputs.work_start.sync(&start, force, cx);
        self.inputs.work_end.sync(&end, force, cx);

        // The prompt editor shows the text in use, again after a save, a reset, or another prompt.
        let shown = self
            .pages
            .prompts
            .current()
            .map(|p| (p.id.clone(), p.text.clone()));
        if shown != self.inputs.prompt_shown {
            let text = shown.as_ref().map(|(_, t)| t.as_str()).unwrap_or("");
            self.inputs.prompt.update(cx, |i, cx| i.set_text(text, cx));
            self.inputs.prompt_shown = shown;
        }

        // One pair of fields for each word of the list.
        let words = self.pages.voice.words.clone();
        self.inputs.words.retain(|id, _| words.iter().any(|w| &w.id == id));
        for word in &words {
            if !self.inputs.words.contains_key(&word.id) {
                let term = cx.new(|cx| TextInput::new("Term", cx));
                let forms = cx.new(|cx| TextInput::new("Often heard as", cx));
                for input in [&term, &forms] {
                    let word_id = word.id.clone();
                    cx.subscribe(input, move |this, _, _: &InputEvent, cx| this.save_word(&word_id, cx)).detach();
                }
                self.inputs.words.insert(word.id.clone(), (Synced::new(term), Synced::new(forms)));
            }
            if let Some((term, forms)) = self.inputs.words.get_mut(&word.id) {
                term.sync(&word.term, false, cx);
                forms.sync(&word.misheard.join(", "), false, cx);
            }
        }
        // One name field for each unnamed speaker of the last meeting. The typed name is kept while the list changes under it.
        let speakers: Vec<i64> = self.pages.meetings.state.as_ref().map(|s| s.speakers.iter().map(|x| x.id).collect()).unwrap_or_default();
        self.inputs.speaker_names.retain(|id, _| speakers.contains(id));
        for id in speakers {
            self.inputs.speaker_names.entry(id).or_insert_with(|| {
                let input = cx.new(|cx| TextInput::new("Name", cx));
                cx.observe(&input, |_, _, cx| cx.notify()).detach();
                cx.subscribe(&input, move |this, _, _: &InputEvent, cx| this.name_speaker(id, cx)).detach();
                input
            });
        }
        // One field for each rule, so an edit in progress stays when another rule changes.
        let rules = self.pages.writing.rules().to_vec();
        self.inputs
            .rules
            .retain(|id, _| rules.iter().any(|r| &r.id == id));
        let force = self.pages.writing.message().is_some();
        for rule in &rules {
            if !self.inputs.rules.contains_key(&rule.id) {
                let input = cx.new(|cx| TextInput::new("Rule", cx));
                let rule_id = rule.id.clone();
                cx.subscribe(&input, move |this, _, _: &InputEvent, cx| {
                    this.save_rule(&rule_id, cx)
                })
                .detach();
                self.inputs.rules.insert(rule.id.clone(), Synced::new(input));
            }
            if let Some(synced) = self.inputs.rules.get_mut(&rule.id) {
                synced.sync(&rule.text, force, cx);
            }
        }
    }

    pub(super) fn clear_field(&mut self, field: Field, cx: &mut Context<Self>) {
        if let Field::ApiKeyForm = field {
            self.clear_api_key_inputs(cx);
            return;
        }
        let input = match field {
            Field::RuleText => &self.inputs.rule_text,
            Field::VoiceKey => &self.inputs.voice_key,
            Field::ExcludeApp => &self.inputs.exclude_app,
            Field::IgnoreApp => &self.inputs.ignore_app,
            Field::NewWord => &self.inputs.new_word,
            Field::NewMisheard => &self.inputs.new_misheard,
            Field::TelegramToken => &self.inputs.tg_token,
            Field::TelegramUser => &self.inputs.tg_user,
            Field::ApiKeyForm => return,
        };
        input.update(cx, |i, cx| i.set_text("", cx));
        if matches!(field, Field::RuleText) {
            self.adding_rule = false;
            cx.notify();
        }
    }

    /// The problem the open tab shows at its top.
    pub(super) fn page_error(&self) -> Option<String> {
        if let Some(local) = &self.local_error {
            return Some(local.clone());
        }
        let p = &self.pages;
        match self.tab {
            SettingsTab::General => p.form.error().or(p.pets.error()).map(str::to_string),
            SettingsTab::Memory
            | SettingsTab::Automations
            | SettingsTab::Inbox
            | SettingsTab::Voice
            | SettingsTab::Meetings
            | SettingsTab::Screen => p.form.error().map(str::to_string),
            SettingsTab::Prompts => p.prompts.message().map(str::to_string),
            SettingsTab::WritingStyle => p.writing.message().map(str::to_string),
            SettingsTab::Connections => p.connections.problem().map(str::to_string),
            SettingsTab::ApiKeys => None,
            SettingsTab::DesktopAgent => p.form.error().map(str::to_string),
            SettingsTab::Usage => p.usage.message().map(str::to_string),
            SettingsTab::Devices => p.devices.message().map(str::to_string),
            _ => None,
        }
    }

    pub(super) fn page_sections(&self, tab: SettingsTab, cx: &mut Context<Self>) -> Vec<Div> {
        match tab {
            SettingsTab::Memory => self.memory_page(cx),
            SettingsTab::Inbox => self.inbox_page(cx),
            SettingsTab::Prompts => self.prompts_page(cx),
            SettingsTab::WritingStyle => self.writing_page(cx),
            SettingsTab::Connections => self.connections_page(cx),
            SettingsTab::ApiKeys => self.api_keys_page(cx),
            SettingsTab::Voice => self.voice_page(cx),
            SettingsTab::Models => self.models_tab_page(cx),
            SettingsTab::Meetings => self.meetings_page(cx),
            SettingsTab::Usage => self.usage_page(cx),
            SettingsTab::Screen => self.screen_page(cx),
            SettingsTab::DesktopAgent => self.desktop_agent_page(cx),
            SettingsTab::General => self.general_page(cx),
            SettingsTab::Shortcuts => self.shortcuts_page(cx),
            SettingsTab::Permissions => self.permissions_page(cx),
            SettingsTab::Devices => {
                let mut sections = vec![self.server_group(cx)];
                sections.extend(self.devices_page(cx));
                sections.push(self.host_group(cx));
                sections
            }
            SettingsTab::Automations => self.automations_page(cx),
            SettingsTab::Integrations => self.integrations_page(cx),
        }
    }

    /// The paired devices, each with its Screen text switch, like the Mac's Settings > Devices.
    fn pause_screen(&mut self, pause: ironpet_shell_core::screen::Pause, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.pause_screen(client, pause);
            Effect::None
        });
    }

    fn resume_screen(&mut self, cx: &mut Context<Self>) {
        self.run_pages(cx, |pages, client| {
            pages.resume_screen(client);
            Effect::None
        });
    }

    /// The Mac's Status section: the Accessibility permission, what capture is doing, the pause buttons and a link to the Screen view.
    fn screen_status_group(&self, status: &Result<ironpet_shell_core::screen::Status, String>, cx: &mut Context<Self>) -> Div {
        use ironpet_shell_core::screen::{Pause, State};
        let p = ui::palette();
        let status = match status {
            Ok(status) => status,
            Err(message) => return group(Some("Status"), vec![muted(message.clone()).py_2()], None),
        };
        let offset = {
            use chrono::Offset;
            chrono::Local::now().offset().fix().local_minus_utc()
        };
        // The permission belongs to the host, so a person cannot grant it from here.
        let accessibility = if status.accessibility {
            div().flex().items_center().gap_1().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.good)).child(glyph("icons/check.svg", 11.0, p.good)).child("Allowed")
        } else {
            div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.warn)).child("Not allowed. Allow it in the host's system settings.")
        };
        let capture = match status.state() {
            State::Paused => status.headline(offset),
            State::Capturing => "Running".to_string(),
            State::Off => "Starting\u{2026}".to_string(),
        };
        let mut buttons = div().flex().flex_wrap().gap_2().py_2();
        for pause in Pause::ALL {
            buttons = buttons.child(
                button(SharedString::from(format!("pause-{}", pause.label())), pause.label(), p.text)
                    .on_click(cx.listener(move |this, _, _, cx| this.pause_screen(pause, cx))),
            );
        }
        let mut resume = button("resume-screen", "Resume", if status.can_resume() { p.text } else { p.muted });
        if status.can_resume() {
            resume = resume.on_click(cx.listener(|this, _, _, cx| this.resume_screen(cx)));
        }
        let rows = vec![
            line("Accessibility", None, accessibility),
            line("Capture", None, muted_value(capture)),
            buttons.child(resume),
            div()
                .py_2()
                .flex()
                .items_center()
                .gap_3()
                .child(div().flex_1().child(muted("Recent captures and search are in the main window under Screen.")))
                .child(button("open-screen", "Open Screen", p.text).on_click(cx.listener(|_, _, _, cx| cx.emit(OpenScreen)))),
        ];
        let mut rows = rows;
        if let Some(skip) = &self.pages.screen_extras.last_skip {
            rows.push(line("Last skipped", None, muted_value(skip.clone())));
        }
        group(Some("Status"), rows, None)
    }

    fn toggle_remote(&mut self, cx: &mut Context<Self>) {
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        let mut saved = setup.settings.load();
        saved.remote_enabled = !saved.remote_enabled;
        let _ = setup.settings.save(&saved);
        crate::phone::apply(saved.remote_enabled);
        self.pages.devices.loopback = None;
        self.pages.devices.pairing_error = None;
        self.phone_link = None;
        cx.notify();
        self.ensure_pairing(cx);
    }

    fn save_custom_address(&mut self, cx: &mut Context<Self>) {
        let text = self.inputs.remote_custom.read(cx).text().trim().to_string();
        self.set_address((!text.is_empty()).then_some(text), cx);
    }

    fn set_address(&mut self, address: Option<String>, cx: &mut Context<Self>) {
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        let mut saved = setup.settings.load();
        saved.remote_address = address;
        let _ = setup.settings.save(&saved);
        self.make_phone_link(cx);
        cx.notify();
    }

    fn regenerate_pairing(&mut self, cx: &mut Context<Self>) {
        self.pages.devices.loopback = None;
        self.pages.devices.pairing_error = None;
        self.phone_link = None;
        self.ensure_pairing(cx);
    }

    /// The field and last shown text of a shortcut.
    pub(super) fn shortcut_input(&self, shortcut: Shortcut) -> &Synced {
        match shortcut {
            Shortcut::OpenChat => &self.inputs.shortcut_chat,
            Shortcut::Voice => &self.inputs.shortcut_voice,
            Shortcut::Dictation => &self.inputs.shortcut_dictation,
            Shortcut::Spoken => &self.inputs.shortcut_spoken,
            Shortcut::Meeting => &self.inputs.shortcut_meeting,
            Shortcut::ReplyDraft => &self.inputs.shortcut_reply_draft,
            Shortcut::DesktopAgent => &self.inputs.shortcut_desktop_agent,
            Shortcut::CaptureWindow => &self.inputs.shortcut_capture_window,
            Shortcut::CaptureRegion => &self.inputs.shortcut_capture_region,
            Shortcut::CopyVersion => &self.inputs.shortcut_copy_version,
        }
    }

    pub(super) fn shortcut_input_mut(&mut self, shortcut: Shortcut) -> &mut Synced {
        match shortcut {
            Shortcut::OpenChat => &mut self.inputs.shortcut_chat,
            Shortcut::Voice => &mut self.inputs.shortcut_voice,
            Shortcut::Dictation => &mut self.inputs.shortcut_dictation,
            Shortcut::Spoken => &mut self.inputs.shortcut_spoken,
            Shortcut::Meeting => &mut self.inputs.shortcut_meeting,
            Shortcut::ReplyDraft => &mut self.inputs.shortcut_reply_draft,
            Shortcut::DesktopAgent => &mut self.inputs.shortcut_desktop_agent,
            Shortcut::CaptureWindow => &mut self.inputs.shortcut_capture_window,
            Shortcut::CaptureRegion => &mut self.inputs.shortcut_capture_region,
            Shortcut::CopyVersion => &mut self.inputs.shortcut_copy_version,
        }
    }

    /// Puts the saved combinations into the shortcut fields.
    pub(super) fn sync_shortcut_inputs(&mut self, cx: &mut Context<Self>) {
        let saved = self.state.read(cx).setup.as_ref().map(|s| s.settings.load()).unwrap_or_default();
        for shortcut in Shortcut::ALL {
            let text = shortcut.text(&saved);
            self.shortcut_input_mut(shortcut).sync(&text, false, cx);
        }
    }

    /// Saves a typed shortcut: a combination that does not parse or that another shortcut uses is refused with its reason, empty turns
    /// it off. The loop that owns the OS registrations registers them again.
    pub(super) fn save_shortcut(&mut self, shortcut: Shortcut, cx: &mut Context<Self>) {
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        let typed = self.shortcut_input(shortcut).input.read(cx).text().to_string();
        let mut settings = setup.settings.load();
        match shortcuts::set(&mut settings, shortcut, &typed) {
            Ok(()) => {
                let _ = setup.settings.save(&settings);
                self.shortcut_error = None;
                self.set_shortcut_editing(None, cx);
                self.shortcuts_changed(cx);
            }
            Err(e) => self.shortcut_error = Some((shortcut, e)),
        }
        cx.notify();
    }

    /// Puts one shortcut's default back.
    pub(super) fn reset_shortcut(&mut self, shortcut: Shortcut, cx: &mut Context<Self>) {
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        let mut settings = setup.settings.load();
        shortcuts::reset(&mut settings, shortcut);
        let _ = setup.settings.save(&settings);
        self.shortcut_error = None;
        self.set_shortcut_editing(None, cx);
        self.shortcuts_changed(cx);
        cx.notify();
    }

    /// Puts every default back. The Reset all button asks first.
    pub(super) fn reset_all_shortcuts(&mut self, cx: &mut Context<Self>) {
        self.shortcuts_reset_confirm = false;
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        let mut settings = setup.settings.load();
        shortcuts::reset_all(&mut settings);
        let _ = setup.settings.save(&settings);
        self.shortcut_error = None;
        self.set_shortcut_editing(None, cx);
        self.shortcuts_changed(cx);
        cx.notify();
    }

    /// Shows what was saved and asks the loop that owns the OS registrations to register the shortcuts again.
    fn shortcuts_changed(&mut self, cx: &mut Context<Self>) {
        self.sync_shortcut_inputs(cx);
        // The notify wakes the main loop, which would otherwise sleep until its timeout.
        self.state.update(cx, |s, cx| {
            s.shortcuts_changed = true;
            cx.notify();
        });
    }

    /// Starts or ends recording for a field, and tells the loop so it can release the global shortcuts while keys are recorded.
    pub(super) fn set_shortcut_editing(&mut self, shortcut: Option<Shortcut>, cx: &mut Context<Self>) {
        self.shortcut_editing = shortcut;
        let recording = shortcut.is_some();
        self.state.update(cx, |state, cx| {
            if state.shortcut_recording != recording {
                state.shortcut_recording = recording;
                cx.notify();
            }
        });
    }

    /// A key pressed while a field records. A combination with a modifier is saved at once, Esc cancels, Delete or Backspace turns the
    /// shortcut off, and any other key (no modifier, or one that cannot be a shortcut) is ignored while recording goes on.
    pub(super) fn record_shortcut_key(&mut self, shortcut: Shortcut, event: &gpui::KeyDownEvent, cx: &mut Context<Self>) {
        use ironpet_shell_core::hotkey::{Hotkey, KeyNames};
        let key = &event.keystroke;
        let m = key.modifiers;
        let bare = !(m.control || m.alt || m.shift || m.platform);
        if bare && key.key == "escape" {
            self.cancel_shortcut_edit(cx);
            return;
        }
        if bare && (key.key == "delete" || key.key == "backspace") {
            self.shortcut_input(shortcut).input.clone().update(cx, |i, cx| i.set_text("", cx));
            self.save_shortcut(shortcut, cx);
            return;
        }
        if let Ok(hotkey) = Hotkey::from_press(&key.key, m.control, m.alt, m.shift, m.platform) {
            let text = hotkey.text(KeyNames::current());
            self.shortcut_input(shortcut).input.clone().update(cx, |i, cx| i.set_text(&text, cx));
            self.save_shortcut(shortcut, cx);
        }
    }

    /// Closes the open field without saving and shows the saved combination again.
    pub(super) fn cancel_shortcut_edit(&mut self, cx: &mut Context<Self>) {
        if let Some(shortcut) = self.shortcut_editing {
            self.set_shortcut_editing(None, cx);
            let synced = self.shortcut_input(shortcut);
            let (input, last) = (synced.input.clone(), synced.last.clone());
            input.update(cx, |i, cx| i.set_text(&last, cx));
        }
        self.shortcut_error = None;
        cx.notify();
    }

    /// One global shortcut: its title and detail, the combination as a chip (a field while a new one is typed), a button that turns it
    /// off and, once changed, one that puts the default back. The refusal, the warning and the notes go under it.
    fn shortcut_row(&self, shortcut: Shortcut, notes: &[&'static str], cx: &mut Context<Self>) -> Div {
        let synced = self.shortcut_input(shortcut);
        let saved_text = synced.last.clone();
        let p = ui::palette();
        let editing = self.shortcut_editing == Some(shortcut);
        let control = if editing {
            // The recorder takes the keys. A click anywhere else cancels, as Esc does.
            div().flex().child(div()
                .id(id("shortcut-recording", shortcut.title()))
                .track_focus(&self.shortcut_focus)
                .px_3()
                .py_1()
                .rounded_md()
                .bg(crate::ui::field_fill())
                .border_1()
                .border_color(rgb(p.accent))
                .text_size(crate::ui::tpx(12.0))
                .text_color(rgb(p.muted))
                .child(RECORDING_TEXT)
                .on_key_down(cx.listener(move |this, event: &gpui::KeyDownEvent, _, cx| {
                    this.record_shortcut_key(shortcut, event, cx);
                    cx.stop_propagation();
                }))
                .on_mouse_down_out(cx.listener(|this, _, _, cx| this.cancel_shortcut_edit(cx))))
        } else {
            let label = shortcut_chip_text(&saved_text, crate::shortcut_status::bound_text(shortcut));
            let mut control = div()
                .flex()
                .items_center()
                .gap_2()
                .child(
                    div()
                        .id(id("shortcut-chip", shortcut.title()))
                        .debug_selector(move || format!("shortcut-chip-{}", shortcut.title()))
                        .px_3()
                        .py_1()
                        .rounded_md()
                        .bg(crate::ui::field_fill())
                        .text_size(crate::ui::tpx(12.0))
                        .cursor_pointer()
                        .child(label)
                        .on_click(cx.listener(move |this, _, window, cx| {
                            this.set_shortcut_editing(Some(shortcut), cx);
                            this.shortcut_error = None;
                            window.focus(&this.shortcut_focus, cx);
                            cx.notify();
                        })),
                )
                .child(
                    div()
                        .id(id("shortcut-clear", shortcut.title()))
                        .size(px(18.0))
                        .flex()
                        .items_center()
                        .justify_center()
                        .cursor_pointer()
                        .tooltip(ui::tooltip("Turn off"))
                        .child(gpui::svg().path("icons/x.svg").size(px(10.0)).text_color(rgb(p.muted)))
                        .on_click(cx.listener(move |this, _, _, cx| {
                            let input = this.shortcut_input(shortcut).input.clone();
                            input.update(cx, |i, cx| i.set_text("", cx));
                            this.save_shortcut(shortcut, cx);
                        })),
                );
            if saved_text != shortcut.default_text() {
                control = control.child(
                    button(id("shortcut-reset", shortcut.title()), "Reset", p.text)
                        .on_click(cx.listener(move |this, _, _, cx| this.reset_shortcut(shortcut, cx))),
                );
            }
            control
        };
        let mut row = div().flex().flex_col().gap_1().py_2().child(shortcut_line(shortcut.title(), shortcut.detail(), control));
        for note in notes {
            row = row.child(muted(*note));
        }
        if !saved_text.is_empty() {
            if let Some(warning) = ironpet_shell_core::hotkey::Hotkey::parse(&saved_text).ok().and_then(|h| shortcuts::system_warning(&h)) {
                row = row.child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.warn)).child(warning));
            }
            if let Some(note) = crate::shortcut_status::note(shortcut) {
                row = row.child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.warn)).child(note));
            }
        }
        if let Some((which, message)) = &self.shortcut_error {
            if *which == shortcut {
                row = row.child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.warn)).child(message.clone()));
            }
        }
        row
    }

    /// A row of the page for a key that cannot be changed.
    fn fixed_key_row(key: &shortcuts::FixedKey) -> Div {
        let keys = if key.keys.contains('+') { chip_text(&key.keys) } else { key.keys.clone() };
        let control = div()
            .flex()
            .flex_col()
            .items_end()
            .gap_0p5()
            .child(muted_value(keys))
            .child(div().text_size(crate::ui::tpx(10.0)).text_color(rgb(ui::palette().muted)).child(FIXED_KEY_NOTE));
        shortcut_line(key.title, key.detail, control).py_2()
    }

    /// The Keyboard shortcuts page: every shortcut, grouped by where it works.
    fn shortcuts_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        let mut sections = Vec::new();
        for group_of in shortcuts::groups() {
            let mut rows = Vec::new();
            for row in &group_of.rows {
                match row {
                    shortcuts::Row::Global(Shortcut::Dictation) => {
                        let notes: Vec<&'static str> =
                            [(!shortcuts::has_fn_key_event()).then_some(shortcuts::FN_NOTE), crate::paste::row_note()].into_iter().flatten().collect();
                        rows.push(self.shortcut_row(Shortcut::Dictation, &notes, cx));
                    }
                    shortcuts::Row::Global(shortcut) => rows.push(self.shortcut_row(*shortcut, &[], cx)),
                    shortcuts::Row::Fixed(key) => rows.push(Self::fixed_key_row(key)),
                }
            }
            if group_of.scope == shortcuts::Scope::Anywhere {
                rows.push(self.reset_all_row(cx));
            }
            sections.push(group(Some(group_of.scope.title()), rows, None));
        }
        sections
    }

    /// Reset all, which asks first, as Revoke all does on Devices.
    fn reset_all_row(&self, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        if self.shortcuts_reset_confirm {
            return div()
                .flex()
                .flex_col()
                .gap_1p5()
                .py_2()
                .child(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child("Reset all shortcuts?"))
                .child(muted("Every shortcut above goes back to its default."))
                .child(
                    div()
                        .flex()
                        .gap_2()
                        .child(button("reset-shortcuts-go", "Reset all", p.bad).on_click(cx.listener(|this, _, _, cx| this.reset_all_shortcuts(cx))))
                        .child(button("reset-shortcuts-cancel", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| {
                            this.shortcuts_reset_confirm = false;
                            cx.notify();
                        }))),
                );
        }
        div().flex().py_2().child(button("reset-shortcuts", "Reset all", p.text).on_click(cx.listener(|this, _, _, cx| {
            this.shortcuts_reset_confirm = true;
            cx.notify();
        })))
    }

    /// A shortcut on another page: its current keys as text and a link to the Keyboard shortcuts page, where they change.
    fn shortcut_link_row(&self, shortcut: Shortcut, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let keys = shortcut_chip_text(&self.shortcut_input(shortcut).last, crate::shortcut_status::bound_text(shortcut));
        let control = div()
            .flex()
            .items_center()
            .gap_3()
            .child(muted_value(keys))
            .child(
                div()
                    .id(id("shortcut-change", shortcut.title()))
                    .text_size(crate::ui::tpx(12.0))
                    .text_color(rgb(p.accent))
                    .cursor_pointer()
                    .child(CHANGE_SHORTCUT_LINK)
                    .on_click(cx.listener(|this, _, _, cx| this.open_tab(SettingsTab::Shortcuts, cx))),
            );
        line(shortcut.title(), None, control)
    }

    fn step_end_pause(&mut self, up: bool, cx: &mut Context<Self>) {
        let current = self.pages.form.float("voiceMode.endPauseSeconds").unwrap_or(2.5);
        let next = (current + if up { 0.5 } else { -0.5 }).clamp(1.0, 10.0);
        self.run_pages(cx, move |pages, client| {
            pages.form.set(client, "voiceMode.endPauseSeconds", serde_json::json!(next));
            Effect::None
        });
    }

    fn toggle_wake(&mut self, cx: &mut Context<Self>) {
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        let mut saved = setup.settings.load();
        saved.wake_word = !saved.wake_word;
        let _ = setup.settings.save(&saved);
        crate::wake::request(crate::wake::Command::SetEnabled(saved.wake_word));
        self.watch_wake(cx);
        self.poll_heard(cx);
        cx.notify();
    }

    fn toggle_wake_heard(&mut self, cx: &mut Context<Self>) {
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        let mut saved = setup.settings.load();
        saved.wake_heard_shown = !saved.wake_heard_shown;
        let _ = setup.settings.save(&saved);
        self.poll_heard(cx);
        cx.notify();
    }

    /// The start phrase and "Show what the wake word heard" are both on, so the page shows the last heard text.
    pub(super) fn heard_line_shown(&self, cx: &mut Context<Self>) -> bool {
        let saved = self.state.read(cx).setup.as_ref().map(|s| s.settings.load());
        saved.is_some_and(|s| ironpet_shell_core::wake_word::heard_rows(s.wake_word, s.wake_heard_shown).1)
    }

    /// Redraws twice a second while the listener or the download changes, and stops when nothing moves any more.
    fn watch_wake(&mut self, cx: &mut Context<Self>) {
        cx.spawn(async move |this, cx| {
            for _ in 0..7200 {
                cx.background_executor().timer(Duration::from_millis(500)).await;
                let snapshot = crate::wake::snapshot();
                let moving = matches!(snapshot.model, crate::wake::ModelState::Downloading { .. })
                    || matches!(snapshot.status, ironpet_shell_core::wake_word::Status::Starting);
                if this.update(cx, |_, cx| cx.notify()).is_err() || !moving {
                    break;
                }
            }
        })
        .detach();
    }

    /// "Hey <pet name>": the switch, what the listener is doing, and the speech model it needs, which is downloaded only after the
    /// person presses the button that shows its size.
    fn wake_rows(&self, cx: &mut Context<Self>) -> Vec<Div> {
        use crate::wake::{Command, ModelState};
        use ironpet_shell_core::wake_model::{size_text, MODEL};
        let p = ui::palette();
        let pet = self.pet_name();
        let on = self.state.read(cx).setup.as_ref().is_some_and(|s| s.settings.load().wake_word);
        let snapshot = crate::wake::snapshot();
        let switch = ui::switch("switch-wake", on, true).on_click(cx.listener(|this, _, _, cx| this.toggle_wake(cx)));
        let mut rows = vec![line(format!("Start by saying \"Hey {pet}\""), None, switch)];
        if on {
            if let Some(summary) = snapshot.status.summary(&pet) {
                rows.push(muted(summary).py_2());
            }
            let size = size_text(MODEL.bytes);
            let action = |id: &'static str, label: String, command: Command| {
                button(id, label, p.text).on_click(move |_, _, _| crate::wake::request(command.clone()))
            };
            let model_row = match &snapshot.model {
                ModelState::Missing => div()
                    .flex()
                    .flex_col()
                    .gap_1p5()
                    .py_2()
                    .child(muted(format!(
                        "Listening needs a speech model of {size} ({}). It runs on this computer, so the room's audio is never sent anywhere. Nothing is downloaded until you press the button. The file comes from huggingface.co and is checked against a fixed SHA-256 before it is used.",
                        MODEL.name
                    )))
                    .child(div().flex().child(action("wake-download", format!("Download {size}"), Command::Download))),
                ModelState::Downloading { done } => line(
                    format!("Downloading the speech model, {} of {size}", size_text(*done).trim_end_matches(" MB")),
                    None,
                    action("wake-cancel", "Cancel".into(), Command::CancelDownload),
                ),
                ModelState::Ready => line(format!("Speech model {} is on this computer ({size})", MODEL.name), None, action("wake-delete", "Delete".into(), Command::DeleteModel)),
                ModelState::Failed(why) => div()
                    .flex()
                    .flex_col()
                    .gap_1p5()
                    .py_2()
                    .child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.warn)).child(why.clone()))
                    .child(div().flex().child(action("wake-retry", format!("Download {size} again"), Command::Download))),
            };
            rows.push(model_row);
        }
        let shown = self.state.read(cx).setup.as_ref().is_some_and(|s| s.settings.load().wake_heard_shown);
        let (switch_row, line_row) = ironpet_shell_core::wake_word::heard_rows(on, shown);
        if switch_row {
            let switch = ui::switch("switch-wake-heard", shown, true).on_click(cx.listener(|this, _, _, cx| this.toggle_wake_heard(cx)));
            rows.push(line("Show what the wake word heard", None, switch));
        }
        if line_row {
            rows.push(muted(ironpet_shell_core::wake_word::heard_line(snapshot.last_heard.as_deref())).py_2());
        }
        rows
    }

    /// "Talk to the chat": the spoken message shortcut, when a message is sent, when listening stops and the job updates.
    fn spoken_group(&self, cx: &mut Context<Self>) -> Div {
        let form = &self.pages.form;
        let pause = form.float("voiceMode.endPauseSeconds").unwrap_or(2.5);
        let up = cx.listener(|this, _, _, cx| this.step_end_pause(true, cx));
        let down = cx.listener(|this, _, _, cx| this.step_end_pause(false, cx));
        let pause_row = line(
            format!("Send the message after {pause:.1} s of silence"),
            None,
            stepper(SharedString::from("stepper-end-pause"), true, up, down),
        );
        let mut rows = vec![self.shortcut_link_row(Shortcut::Spoken, cx)];
        rows.extend(self.wake_rows(cx));
        rows.push(pause_row);
        rows.push(self.toggle_row("voiceMode.speakJobUpdates", cx));
        group(Some("Talk to the chat"), rows, Some(format!("{SPOKEN_NOTE} {WAKE_NOTE}")))
    }

    fn add_project_rule(&mut self, cx: &mut Context<Self>) {
        let pattern = self.inputs.rule_pattern.read(cx).text().trim().to_string();
        let project = self.inputs.rule_project.read(cx).text().trim().to_string();
        if pattern.is_empty() || project.is_empty() {
            return;
        }
        let mut rules = self.pages.form.project_rules();
        rules.push((pattern, project));
        self.run_pages(cx, move |pages, client| {
            if pages.form.set_project_rules(client, &rules) {
                Effect::ClearRule
            } else {
                Effect::None
            }
        });
    }

    fn remove_project_rule(&mut self, index: usize, cx: &mut Context<Self>) {
        let mut rules = self.pages.form.project_rules();
        if index >= rules.len() {
            return;
        }
        rules.remove(index);
        self.run_pages(cx, move |pages, client| {
            pages.form.set_project_rules(client, &rules);
            Effect::None
        });
    }

    /// Moves the weekly review time by a quarter of an hour, wrapping around midnight.
    fn step_review_time(&mut self, up: bool, cx: &mut Context<Self>) {
        let total = self.pages.form.int("review.hour").unwrap_or(16) * 60 + self.pages.form.int("review.minute").unwrap_or(0);
        let next = (total + if up { 15 } else { -15 }).rem_euclid(24 * 60);
        self.run_pages(cx, move |pages, client| {
            pages.form.set_many(client, vec![("review.hour", serde_json::json!(next / 60)), ("review.minute", serde_json::json!(next % 60))]);
            Effect::None
        });
    }

    /// Weekly review: the switch, the day, the time and when it runs.
    fn weekly_review_group(&self, cx: &mut Context<Self>) -> Div {
        const DAYS: [&str; 7] = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
        let form = &self.pages.form;
        let on = form.bool("review.enabled");
        let weekday = form.int("review.weekday").unwrap_or(6).clamp(1, 7);
        let (hour, minute) = (form.int("review.hour").unwrap_or(16), form.int("review.minute").unwrap_or(0));
        let options: Vec<(String, String)> = DAYS.iter().enumerate().map(|(i, d)| ((i + 1).to_string(), d.to_string())).collect();
        let day = self.select(SharedString::from("select-review-day"), &weekday.to_string(), options, on, cx, |this, value, cx| {
            if let Ok(day) = value.parse::<i64>() {
                this.run_pages(cx, move |pages, client| {
                    pages.form.set(client, "review.weekday", serde_json::json!(day));
                    Effect::None
                });
            }
        });
        let up = cx.listener(|this, _, _, cx| this.step_review_time(true, cx));
        let down = cx.listener(|this, _, _, cx| this.step_review_time(false, cx));
        // The Mac's time field: the time in a rounded box with the stepper beside it.
        let time = div()
            .flex()
            .items_center()
            .gap_1p5()
            .child(
                div()
                    .px_2()
                    .py_0p5()
                    .rounded(px(5.0))
                    .bg(crate::ui::field_fill())
                    .text_size(crate::ui::tpx(12.0))
                    .child(format!("{hour:02}:{minute:02}")),
            )
            .child(stepper(SharedString::from("review-time"), on, up, down));
        let capture = form.bool("screenCapture.enabled");
        let status = if !on {
            "Off".to_string()
        } else if !capture {
            "Waiting for screen capture".to_string()
        } else {
            format!("Runs on {} at {hour:02}:{minute:02}", DAYS[(weekday - 1) as usize])
        };
        let mut rows = vec![self.toggle_row("review.enabled", cx)];
        if on {
            rows.push(line("Day", None, day));
            rows.push(line("Time", None, time));
            rows.push(line("Status", None, muted_value(status)));
            if !capture {
                rows.push(
                    div().py_2().text_size(crate::ui::tpx(11.0)).text_color(rgb(ui::palette().warn)).child(
                        "The review needs screen capture. Without it ironpet has no record of where your time went, so the review does not run. Turn on screen capture above.",
                    ),
                );
            }
        }
        group(Some("Weekly review"), rows, Some(WEEKLY_REVIEW_NOTE.to_string()))
    }

    /// Project rules: the patterns that file time under a project, and the fields that add one.
    fn project_rules_group(&self, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let rules = self.pages.form.project_rules();
        let mut rows: Vec<Div> = Vec::new();
        if rules.is_empty() {
            rows.push(muted("No rules. Time is grouped by app.").py_2());
        }
        let typed_pattern = self.inputs.rule_pattern.read(cx).text().trim().to_string();
        let typed_project = self.inputs.rule_project.read(cx).text().trim().to_string();
        // The Mac adds a rule only when both fields are filled, the pattern is new (ignoring case) and the list has room.
        let can_add = !typed_pattern.is_empty()
            && !typed_project.is_empty()
            && rules.len() < 50
            && !rules.iter().any(|(pattern, _)| pattern.eq_ignore_ascii_case(&typed_pattern));
        for (index, (pattern, project)) in rules.into_iter().enumerate() {
            rows.push(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .py_2()
                    .child(div().text_size(crate::ui::tpx(12.0)).child(pattern))
                    .child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child("\u{2192}"))
                    .child(div().flex_1().min_w(px(0.0)).text_size(crate::ui::tpx(12.0)).child(project))
                    .child(
                        div()
                            .id(id("remove-rule", &index.to_string()))
                            .px_1()
                            .cursor_pointer()
                            .child(glyph("icons/minus-circle.svg", 14.0, p.muted))
                            .on_click(cx.listener(move |this, _, _, cx| this.remove_project_rule(index, cx))),
                    ),
            );
        }
        let mut add = button("add-project-rule", "Add", if can_add { p.text } else { p.muted });
        if can_add {
            add = add.on_click(cx.listener(|this, _, _, cx| this.add_project_rule(cx)));
        }
        rows.push(
            div()
                .flex()
                .items_center()
                .gap_2()
                .py_2()
                .child(framed(self.inputs.rule_pattern.clone()))
                .child(div().w(px(130.0)).flex_none().flex().child(framed(self.inputs.rule_project.clone())))
                .child(add),
        );
        group(Some("Project rules"), rows, Some(PROJECT_RULES_NOTE.to_string()))
    }

    fn submit_pair_code(&mut self, cx: &mut Context<Self>) {
        let code = self.inputs.pair_code.read(cx).text().to_string();
        if code.trim().is_empty() {
            return;
        }
        self.run_pages(cx, move |pages, client| {
            pages.devices.submit_code(client, &code);
            Effect::None
        });
    }

    fn submit_pair_link(&mut self, cx: &mut Context<Self>) {
        let link = self.inputs.pair_link.read(cx).text().to_string();
        if link.trim().is_empty() {
            return;
        }
        self.pairing_busy = true;
        self.pages.devices.pair_note = Some((true, "Waiting for the other Mac. Press Allow there.".into()));
        cx.notify();
        self.run_pages(cx, move |pages, client| {
            pages.devices.pair_mac(client, &link);
            Effect::PairDone
        });
    }

    fn pick_job_host(&mut self, node: String, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.devices.pick_job_host(client, &node);
            Effect::None
        });
    }

    fn revoke_device(&mut self, id: String, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.devices.revoke(client, &id);
            Effect::None
        });
    }

    /// Revokes every other device and makes a new certificate. The front reads the new one when it starts again.
    fn revoke_others(&mut self, cx: &mut Context<Self>) {
        self.rotate_confirm = false;
        self.pages.devices.loopback = None;
        self.phone_link = None;
        self.run_pages(cx, |pages, client| {
            if pages.devices.revoke_others(client) {
                let enabled = crate::phone::status() != crate::phone::Status::Off;
                crate::phone::apply(enabled);
            }
            Effect::None
        });
    }

    pub(super) fn devices_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        let p = ui::palette();
        let devices = &self.pages.devices;
        if !devices.loaded() {
            return if devices.message().is_some() { Vec::new() } else { vec![muted("Loading\u{2026}")] };
        }
        let saved = self.state.read(cx).setup.as_ref().map(|s| s.settings.load()).unwrap_or_default();
        let status = crate::phone::status();
        let mut sections: Vec<Div> = Vec::new();
        if crate::phone::available() {
            let status_text = match &status {
                crate::phone::Status::Off => div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child("Off"),
                crate::phone::Status::Listening { address, port } => div()
                    .flex()
                    .items_center()
                    .gap_1p5()
                    .text_size(crate::ui::tpx(12.0))
                    .text_color(rgb(p.good))
                    .child(gpui::svg().path("icons/check-circle.svg").size(px(12.0)).text_color(rgb(p.good)))
                    .child(format!("Listening on {address}:{port} (HTTPS)")),
                crate::phone::Status::Failed(message) => div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.warn)).child(message.clone()),
            };
            let switch = ui::switch("switch-remote", saved.remote_enabled || matches!(status, crate::phone::Status::Listening { .. }), true)
                .on_click(cx.listener(|this, _, _, cx| this.toggle_remote(cx)));
            sections.push(group(None, vec![line("Remote API", None, switch), line("Status", None, status_text)], Some(REMOTE_NOTE.to_string())));
            if let crate::phone::Status::Listening { .. } = status {
                sections.push(self.pair_group(&saved, cx));
            }
        }
        let now = self.now.unwrap_or_else(ironpet_shell_core::inbox::now);
        let offset = {
            use chrono::Offset;
            chrono::Local::now().offset().fix().local_minus_utc()
        };
        let mut rows: Vec<Div> = Vec::new();
        for row in devices.rows_at(now, offset) {
            // The Mac does not list itself among its paired devices.
            if devices.is_own(&row.id) {
                continue;
            }
            let device_id = row.id.clone();
            let on = row.screen;
            let switch = ui::switch(id("device-screen", &row.id), on, true)
                .on_click(cx.listener(move |this, _, _, cx| this.toggle_device_screen(device_id.clone(), !on, cx)));
            let mut controls = div().flex_none().flex().items_center().gap_2();
            // The app on the server's computer and one with Full control give and take back Full control, for another desktop device.
            if row.full_control_switch {
                let grant_id = row.id.clone();
                let granted = row.full_control;
                controls = controls.child(div().text_size(crate::ui::tpx(12.0)).child("Full control")).child(
                    ui::switch(id("device-full-control", &row.id), granted, true)
                        .on_click(cx.listener(move |this, _, _, cx| this.toggle_device_full_control(grant_id.clone(), !granted, cx))),
                );
            }
            if row.screen_switch {
                controls = controls.child(div().text_size(crate::ui::tpx(12.0)).child("Screen text")).child(switch);
            }
            let revoke_id = row.id.clone();
            controls = controls.child(
                button(id("revoke-device", &row.id), "Revoke", p.text)
                    .on_click(cx.listener(move |this, _, _, cx| this.revoke_device(revoke_id.clone(), cx))),
            );
            let mut text = div().flex_1().min_w(px(180.0)).flex().flex_col().gap_0p5().child(div().text_size(crate::ui::tpx(12.0)).child(row.title));
            // One block of details, as the Mac shows. A device that sent no dates falls back to its kind and last seen.
            if row.lines.is_empty() {
                text = text.child(muted(row.detail));
            }
            for line in row.lines {
                text = text.child(muted(line));
            }
            rows.push(div().flex().flex_wrap().items_center().gap_3().py_2().child(text).child(controls));
        }
        if rows.is_empty() {
            rows.push(muted(NO_DEVICES).py_2());
        }
        // Pair with another Mac and Pair with a code: a row with its help and a button that opens the field.
        let busy = self.pairing_busy;
        rows.push(self.pair_action_row(
            "Pair with another Mac",
            PAIR_MAC_NOTE,
            "Pair\u{2026}",
            self.pair_mac_open,
            "pair-mac-open",
            self.inputs.pair_link.clone(),
            "pair-mac-go",
            if busy { "Waiting\u{2026}" } else { "Pair" },
            cx,
            |this, cx| {
                this.pair_mac_open = !this.pair_mac_open;
                cx.notify();
            },
            |this, cx| {
                if !this.pairing_busy {
                    this.submit_pair_link(cx)
                }
            },
        ));
        rows.push(self.pair_action_row(
            "Pair with a code",
            PAIR_CODE_NOTE,
            "Pair with a code\u{2026}",
            self.pair_code_open,
            "pair-code-open",
            self.inputs.pair_code.clone(),
            "pair-code-go",
            "Pair",
            cx,
            |this, cx| {
                this.pair_code_open = !this.pair_code_open;
                cx.notify();
            },
            |this, cx| this.submit_pair_code(cx),
        ));
        if let Some((ok, text)) = devices.pair_note.clone() {
            rows.push(div().py_1().text_size(crate::ui::tpx(11.0)).text_color(rgb(if ok { p.good } else { p.warn })).child(text));
        }
        if devices.has_others() {
            if self.rotate_confirm {
                rows.push(
                    div()
                        .flex()
                        .flex_col()
                        .gap_1p5()
                        .py_2()
                        .child(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child("Revoke every device and make a new certificate?"))
                        .child(muted("Every other device must pair again, and QR codes made earlier stop working. This app stays paired."))
                        .child(
                            div()
                                .flex()
                                .gap_2()
                                .child(button("revoke-others-go", "Revoke all", p.bad).on_click(cx.listener(|this, _, _, cx| this.revoke_others(cx))))
                                .child(button("revoke-others-cancel", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| {
                                    this.rotate_confirm = false;
                                    cx.notify();
                                }))),
                        ),
                );
            } else {
                rows.push(
                    div().flex().py_2().child(button("revoke-others", "Revoke all and rotate", p.bad).on_click(cx.listener(|this, _, _, cx| {
                        this.rotate_confirm = true;
                        cx.notify();
                    }))),
                );
            }
        }
        let machine = self.pages.form.text("remote.machineName").filter(|n| !n.trim().is_empty()).unwrap_or("this PC").to_string();
        sections.push(group_with(Some(format!("Devices paired with {machine}").into()), rows, Some(SCREEN_TEXT_HELP.to_string())));
        if let Some(group) = self.job_host_group(cx) {
            sections.push(group);
        }
        sections
    }

    /// One row of "Pair with ...": the title with its help, a button that opens the field, and the field with its own button.
    #[allow(clippy::too_many_arguments)]
    fn pair_action_row(
        &self,
        title: &'static str,
        help: &'static str,
        open_label: &'static str,
        open: bool,
        open_id: &'static str,
        input: Entity<TextInput>,
        go_id: &'static str,
        go_label: &'static str,
        cx: &mut Context<Self>,
        toggle: impl Fn(&mut Self, &mut Context<Self>) + 'static,
        go: impl Fn(&mut Self, &mut Context<Self>) + 'static,
    ) -> Div {
        let p = ui::palette();
        let mut row = div().flex().flex_col().gap_1p5().py_2().child(
            div()
                .flex()
                .items_center()
                .gap_3()
                .child(div().flex_1().min_w(px(0.0)).flex().flex_col().gap_0p5().child(div().text_size(crate::ui::tpx(12.0)).child(title)).child(muted(help)))
                .child(button(open_id, open_label, p.text).on_click(cx.listener(move |this, _, _, cx| toggle(this, cx)))),
        );
        if open {
            row = row.child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(framed(input))
                    .child(button(go_id, go_label, p.text).on_click(cx.listener(move |this, _, _, cx| go(this, cx)))),
            );
        }
        row
    }

    /// Background jobs: which machine runs the inbox scan, memory digest and the like. Hidden when the host has no choices.
    fn job_host_group(&self, cx: &mut Context<Self>) -> Option<Div> {
        let p = ui::palette();
        let hosts = match self.pages.devices.job_hosts.as_ref()? {
            Ok(hosts) => hosts,
            Err(message) => return Some(group(Some("Background jobs"), vec![muted(message.clone()).py_2()], None)),
        };
        let chosen = hosts.choices.iter().find(|c| c.host).map(|c| c.node.clone()).unwrap_or_default();
        let options: Vec<(String, String)> = hosts
            .choices
            .iter()
            .map(|c| (c.node.clone(), if c.this_mac { format!("{} (this PC)", c.name) } else { c.name.clone() }))
            .collect();
        let picker = self.select(SharedString::from("select-job-host"), &chosen, options, true, cx, |this, node, cx| this.pick_job_host(node, cx));
        let status = if hosts.runs_jobs { "This PC runs them." } else { "Another machine runs them." };
        let _ = p;
        Some(group(Some("Background jobs"), vec![line("Run on", None, picker), muted(status).py_1()], Some(JOB_HOST_NOTE.to_string())))
    }

    /// Pair this PC: the name, the address phones use, and the QR code with its buttons.
    fn pair_group(&self, saved: &ironpet_shell_core::desktop_settings::DesktopSettings, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let detected = crate::phone::detected_address();
        let mut options: Vec<(String, String)> = Vec::new();
        if let Some(ip) = &detected {
            options.push((String::new(), ip.clone()));
        }
        let chosen = saved.remote_address.clone().unwrap_or_default();
        if !chosen.is_empty() {
            options.push((chosen.clone(), chosen.clone()));
        }
        options.push(("__custom__".into(), "Add custom address\u{2026}".into()));
        let shown = if self.custom_address { "__custom__".to_string() } else { chosen.clone() };
        let network = self.select(SharedString::from("select-network"), &shown, options, true, cx, |this, value, cx| {
            if value == "__custom__" {
                this.custom_address = true;
                cx.notify();
            } else {
                this.custom_address = false;
                this.set_address((!value.is_empty()).then_some(value), cx);
            }
        });
        let refresh = button("refresh-network", "Refresh", p.text).on_click(cx.listener(|this, _, _, cx| this.regenerate_pairing(cx)));
        let mut rows = vec![
            line("Name", None, div().w(px(280.0)).flex().justify_end().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.text)).child(self.inputs.machine_name.input.clone())),
            line("Network", None, div().flex().items_center().gap_2().child(network).child(refresh)),
        ];
        if self.custom_address {
            rows.push(
                div()
                    .flex()
                    .flex_col()
                    .gap_1p5()
                    .py_2()
                    .child(framed(self.inputs.remote_custom.clone()))
                    .child(button("use-address", "Use this address", p.text).on_click(cx.listener(|this, _, _, cx| {
                        this.save_custom_address(cx);
                        this.custom_address = false;
                        cx.notify();
                    })))
                    .child(muted(CUSTOM_ADDRESS_NOTE)),
            );
        }
        match &self.phone_link {
            Some(Ok(link)) => {
                let copy_link = link.clone();
                let copied = self.link_copied;
                rows.push(
                    div()
                        .flex()
                        .gap_3()
                        .py_2()
                        .child(qr_block(link))
                        .child(
                            div()
                                .flex_1()
                                .min_w(px(0.0))
                                .flex()
                                .flex_col()
                                .items_start()
                                .gap_2()
                                .child(div().w_full().whitespace_normal().text_size(crate::ui::tpx(11.0)).child(QR_NOTE))
                                .child(button("regenerate-code", "Regenerate code", p.text).on_click(cx.listener(|this, _, _, cx| this.regenerate_pairing(cx))))
                                .child(
                                    button("copy-link", if copied { "Copied" } else { "Copy pairing link" }, p.text).on_click(cx.listener(move |this, _, _, cx| {
                                        cx.write_to_clipboard(gpui::ClipboardItem::new_string(copy_link.clone()));
                                        this.link_copied = true;
                                        cx.notify();
                                    })),
                                ),
                        ),
                );
            }
            Some(Err(reason)) => rows.push(div().py_2().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.warn)).child(reason.clone())),
            None => {
                if let Some(e) = &self.pages.devices.pairing_error {
                    rows.push(div().py_2().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.warn)).child(e.clone()));
                    rows.push(div().py_1().child(button("regenerate-code", "Regenerate code", p.text).on_click(cx.listener(|this, _, _, cx| this.regenerate_pairing(cx)))));
                } else {
                    rows.push(muted("Making a pairing code\u{2026}").py_2());
                }
            }
        }
        rows.push(muted("Phone must be on this Wi-Fi or connected through Tailscale.").py_1());
        group(Some("Pair this PC"), rows, None)
    }

    fn add_word(&mut self, cx: &mut Context<Self>) {
        let term = self.inputs.new_word.read(cx).text().to_string();
        let forms = self.inputs.new_misheard.read(cx).text().to_string();
        if term.trim().is_empty() {
            return;
        }
        self.run_pages(cx, move |pages, client| {
            pages.voice.add_word(client, &term, &forms);
            Effect::ClearBoth
        });
    }

    fn save_word(&mut self, id: &str, cx: &mut Context<Self>) {
        let Some((term, forms)) = self.inputs.words.get(id) else { return };
        let (term, forms) = (term.input.read(cx).text().to_string(), forms.input.read(cx).text().to_string());
        let id = id.to_string();
        self.run_pages(cx, move |pages, client| {
            pages.voice.update_word(client, &id, &term, &forms);
            Effect::None
        });
    }

    fn remove_word(&mut self, id: String, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.voice.remove_word(client, &id);
            Effect::None
        });
    }

    /// Asks the host's speech server to speak the sample line, and plays the audio here.
    fn preview_voice(&mut self, cx: &mut Context<Self>) {
        self.speaker = None;
        self.run_pages(cx, |pages, client| {
            pages.voice.run_preview(client);
            Effect::Play(pages.voice.preview.as_ref().map(|p| p.wavs.clone()).unwrap_or_default())
        });
    }

    fn stop_preview(&mut self, cx: &mut Context<Self>) {
        self.speaker = None;
        cx.notify();
    }

    fn step_speed(&mut self, up: bool, cx: &mut Context<Self>) {
        let current = self.pages.form.float("speech.speed").unwrap_or(1.0);
        let next = ironpet_shell_core::voice_page::stepped_speed(current, up);
        self.run_pages(cx, move |pages, client| {
            pages.form.set(client, "speech.speed", serde_json::json!(next));
            Effect::None
        });
    }

    fn save_telegram_token(&mut self, cx: &mut Context<Self>) {
        let token = self.inputs.tg_token.read(cx).text().to_string();
        if token.trim().is_empty() {
            return;
        }
        self.run_pages(cx, move |pages, client| {
            if pages.telegram.save_token(client, &token) {
                Effect::Clear(Field::TelegramToken)
            } else {
                Effect::None
            }
        });
    }

    fn remove_telegram_token(&mut self, cx: &mut Context<Self>) {
        self.run_pages(cx, |pages, client| {
            pages.telegram.save_token(client, "");
            Effect::None
        });
    }

    /// Saves what is typed, then asks Telegram who the token belongs to.
    fn test_telegram(&mut self, cx: &mut Context<Self>) {
        let token = self.inputs.tg_token.read(cx).text().to_string();
        self.run_pages(cx, move |pages, client| {
            let typed = !token.trim().is_empty();
            if typed && !pages.telegram.save_token(client, &token) {
                return Effect::None;
            }
            pages.telegram.run_test(client);
            if typed {
                Effect::Clear(Field::TelegramToken)
            } else {
                Effect::None
            }
        });
    }

    fn add_telegram_user(&mut self, cx: &mut Context<Self>) {
        let text = self.inputs.tg_user.read(cx).text().to_string();
        let Some(id) = ironpet_shell_core::telegram::parse_user_id(&text) else { return };
        self.run_pages(cx, move |pages, client| {
            if pages.telegram.add_user(client, id) {
                Effect::Clear(Field::TelegramUser)
            } else {
                Effect::None
            }
        });
    }

    fn remove_telegram_user(&mut self, id: i64, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.telegram.remove_user(client, id);
            Effect::None
        });
    }

    fn decide_telegram(&mut self, id: i64, allow: bool, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.telegram.decide(client, id, allow);
            Effect::None
        });
    }

    /// The Telegram switch starts or stops the bot's polling on the host, so the state is read again.
    fn toggle_telegram(&mut self, cx: &mut Context<Self>) {
        self.local_error = None;
        self.run_pages(cx, |pages, client| {
            pages.form.toggle(client, "telegram.enabled");
            pages.telegram.load(client);
            Effect::None
        });
    }

    /// One integration: a header with its title, a short status and a switch, and the settings under it when it is open.
    #[allow(clippy::too_many_arguments)]
    fn accordion(&self, key: &'static str, title: &str, status: (String, u32), open: bool, switch: Stateful<Div>, body: Vec<Div>, toggle: impl Fn(&mut Self, &mut Context<Self>) + 'static, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let chevron = if open { "icons/chevron-down.svg" } else { "icons/chevron-right.svg" };
        let header = div()
            .flex()
            .items_center()
            .gap_2()
            .py_2()
            .child(
                div()
                    .id(id("accordion", key))
                    .flex_1()
                    .flex()
                    .items_center()
                    .gap_2()
                    .cursor_pointer()
                    .child(glyph(chevron, 12.0, p.muted))
                    .child(div().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(title.to_string()))
                    .child(div().text_size(crate::ui::tpx(11.0)).font_weight(gpui::FontWeight::MEDIUM).text_color(rgb(status.1)).child(status.0))
                    .on_click(cx.listener(move |this, _, _, cx| {
                        toggle(this, cx);
                        cx.notify();
                    })),
            )
            .child(switch);
        let mut card = div().flex().flex_col().rounded_md().bg(crate::ui::card_fill()).px_3().child(header);
        if open {
            card = card.child(div().flex().flex_col().gap_2().pb_3().children(body));
        }
        card
    }

    /// Integrations: MCP sign-ins and Telegram, each in an accordion as the Mac draws them.
    fn integrations_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        use ironpet_shell_core::telegram as tg;
        if let Some(wait) = self.waiting() {
            return wait;
        }
        let p = ui::palette();
        let mcp_on = self.pages.form.bool("integrations.shareMCPSignIns");
        let mut mcp_switch = ui::switch("switch-mcp", mcp_on, true);
        mcp_switch = mcp_switch.on_click(cx.listener(move |this, _, _, cx| {
            if mcp_on {
                this.toggle("integrations.shareMCPSignIns", cx);
            } else {
                this.mcp_confirm = true;
                cx.notify();
            }
        }));
        let mut mcp_body = vec![muted(tg::MCP_NOTE)];
        if self.mcp_confirm {
            mcp_body.push(
                div()
                    .flex()
                    .flex_col()
                    .gap_1p5()
                    .child(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(tg::MCP_CONFIRM_TITLE))
                    .child(muted(tg::MCP_CONFIRM_TEXT))
                    .child(
                        div()
                            .flex()
                            .gap_2()
                            .child(button("mcp-go", "Turn On", p.text).on_click(cx.listener(|this, _, _, cx| {
                                this.mcp_confirm = false;
                                this.toggle("integrations.shareMCPSignIns", cx);
                            })))
                            .child(button("mcp-cancel", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| {
                                this.mcp_confirm = false;
                                cx.notify();
                            }))),
                    ),
            );
        }
        let mcp = self.accordion(
            "mcp",
            "MCP sign-ins",
            (if mcp_on { "On" } else { "Off" }.to_string(), if mcp_on { p.good } else { p.muted }),
            mcp_on || self.mcp_confirm,
            mcp_switch,
            mcp_body,
            |_, _| {},
            cx,
        );

        let model = &self.pages.telegram;
        let Some(state) = model.state.clone() else {
            let reason = model.error.clone().unwrap_or_else(|| "Telegram is not available on this host.".into());
            let telegram = self.accordion(
                "telegram",
                "Telegram",
                ("Unavailable".into(), p.muted),
                true,
                ui::switch("switch-telegram", false, false),
                vec![muted(reason)],
                |_, _| {},
                cx,
            );
            return vec![mcp, telegram];
        };
        let (label, tone, detail) = tg::badge(&state);
        let colour = match tone {
            tg::Badge::Good => p.good,
            tg::Badge::Bad => p.bad,
            tg::Badge::Warn => p.warn,
            tg::Badge::Quiet => p.muted,
        };
        let switch = ui::switch("switch-telegram", state.enabled, true)
            .on_click(cx.listener(|this, _, _, cx| {
                this.tg_open = true;
                this.toggle_telegram(cx);
            }));
        let mut body = vec![muted(tg::TELEGRAM_NOTE)];
        if let Some(detail) = detail.filter(|_| tone != tg::Badge::Quiet) {
            body.push(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(colour)).child(detail));
        }
        if state.keychain_access_needed {
            body.push(muted("The host cannot read the saved bot token until its secret store is unlocked."));
        }
        if let Some(picker) = self.api_key_picker("telegram", "Bot token", cx) {
            // With the server's list of keys the token is picked from the drop-down, and Test asks Telegram who it belongs to.
            body.push(picker);
            body.push(div().flex().child(button("tg-test", "Test", p.text).on_click(cx.listener(|this, _, _, cx| this.test_telegram(cx)))));
        } else {
            let mut token_row = div()
                .flex()
                .items_center()
                .gap_2()
                .child(div().flex_1().child(framed(self.inputs.tg_token.clone())))
                .child(button("tg-save", "Save", p.text).on_click(cx.listener(|this, _, _, cx| this.save_telegram_token(cx))));
            if state.has_token {
                token_row = token_row.child(button("tg-remove", "Remove", p.bad).on_click(cx.listener(|this, _, _, cx| this.remove_telegram_token(cx))));
            }
            token_row = token_row.child(button("tg-test", "Test", p.text).on_click(cx.listener(|this, _, _, cx| this.test_telegram(cx))));
            body.push(token_row);
            body.push(muted(if state.has_token { "A token is saved on the host. Paste a new one to replace it." } else { "No token is saved." }));
        }
        if let Some(e) = &model.token_error {
            body.push(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.bad)).child(e.clone()));
        }
        if let Some((ok, text)) = &model.test {
            body.push(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(if *ok { p.good } else { p.bad })).child(text.clone()));
        }
        if !state.pending.is_empty() {
            body.push(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child("Waiting for approval"));
            for request in &state.pending {
                let id_value = request.id;
                body.push(
                    div()
                        .flex()
                        .items_center()
                        .gap_2()
                        .child(
                            div()
                                .flex_1()
                                .child(div().text_size(crate::ui::tpx(12.0)).child(request.name.clone()))
                                .child(muted(tg::user_detail(request.username.as_deref(), request.id))),
                        )
                        .child(button(id("tg-allow", &request.id.to_string()), "Allow", p.text).on_click(cx.listener(move |this, _, _, cx| this.decide_telegram(id_value, true, cx))))
                        .child(button(id("tg-deny", &request.id.to_string()), "Deny", p.text).on_click(cx.listener(move |this, _, _, cx| this.decide_telegram(id_value, false, cx)))),
                );
            }
        }
        body.push(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child("Allowed users"));
        if state.users.is_empty() {
            body.push(muted("Nobody yet. Message your bot /start and allow the request."));
        }
        for user in &state.users {
            let id_value = user.id;
            body.push(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(
                        div()
                            .flex_1()
                            .child(div().text_size(crate::ui::tpx(12.0)).child(user.name.clone()))
                            .child(muted(tg::user_detail(user.username.as_deref(), user.id))),
                    )
                    .child(button(id("tg-remove-user", &user.id.to_string()), "Remove", p.text).on_click(cx.listener(move |this, _, _, cx| this.remove_telegram_user(id_value, cx)))),
            );
        }
        let valid = tg::parse_user_id(self.inputs.tg_user.read(cx).text()).is_some();
        body.push(
            div()
                .flex()
                .items_center()
                .gap_2()
                .child(div().flex_1().child(framed(self.inputs.tg_user.clone())))
                .child(
                    button("tg-add", "Add", if valid { p.text } else { p.muted })
                        .on_click(cx.listener(|this, _, _, cx| this.add_telegram_user(cx))),
                ),
        );
        body.push(muted(tg::ALLOWED_NOTE));
        body.push(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child("Set up"));
        body.push(muted(tg::SETUP_NOTE));
        let telegram = self.accordion("telegram", "Telegram", (label.to_string(), colour), self.tg_open, switch, body, |this, _| this.tg_open = !this.tg_open, cx);
        vec![mcp, telegram]
    }

    /// The approval, failure, nudge and timing settings that apply to every automation.
    fn automations_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        if let Some(wait) = self.waiting() {
            return wait;
        }
        let form = &self.pages.form;
        let modes = vec![
            ("quiet".to_string(), "Quietly, only when it matters".to_string()),
            ("proactive".to_string(), "Proactively".to_string()),
        ];
        let mode = self.select(
            SharedString::from("select-nudges"),
            form.text("nudges.mode").unwrap_or("quiet"),
            modes,
            true,
            cx,
            |this, value, cx| {
                this.run_pages(cx, move |pages, client| {
                    pages.form.set(client, "nudges.mode", serde_json::Value::String(value));
                    Effect::None
                })
            },
        );
        let mut nudges = vec![line("Speak up", None, mode), self.toggle_row("nudges.workHours.enabled", cx)];
        if form.bool("nudges.workHours.enabled") {
            nudges.push(line("From", None, div().w(px(90.0)).child(framed(self.inputs.work_start.input.clone()))));
            nudges.push(line("Until", None, div().w(px(90.0)).child(framed(self.inputs.work_end.input.clone()))));
            let chosen = form.list("nudges.workHours.weekdays");
            let mut days = div().flex().gap_1();
            for (key, label) in [("mon", "Mon"), ("tue", "Tue"), ("wed", "Wed"), ("thu", "Thu"), ("fri", "Fri"), ("sat", "Sat"), ("sun", "Sun")] {
                let on = chosen.iter().any(|d| d == key);
                let mut next: Vec<&str> = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
                    .into_iter()
                    .filter(|d| (*d == key) != chosen.iter().any(|c| c == d))
                    .collect();
                next.sort_by_key(|d| ["mon", "tue", "wed", "thu", "fri", "sat", "sun"].iter().position(|x| x == d));
                let next: Vec<String> = next.into_iter().map(str::to_string).collect();
                days = days.child(
                    segment(id("weekday", key), label, on, true).on_click(cx.listener(move |this, _, _, cx| {
                        let next = next.clone();
                        this.run_pages(cx, move |pages, client| {
                            pages.form.set(client, "nudges.workHours.weekdays", serde_json::json!(next));
                            Effect::None
                        })
                    })),
                );
            }
            nudges.push(line("On", None, days));
        }
        vec![
            group(
                Some("Approval"),
                vec![self.toggle_row("automations.autoApprove", cx), self.toggle_row("automations.autoApproveBubbles", cx)],
                Some(AUTO_APPROVE_NOTE.to_string()),
            ),
            group(Some("Failures"), vec![self.toggle_row("automations.autoFix", cx)], Some(AUTO_FIX_NOTE.to_string())),
            group(Some("Nudges"), nudges, Some(NUDGES_NOTE.to_string())),
            group(
                Some("Timing"),
                vec![
                    self.value_stepper_row("reminders.idleResetMinutes", "min", cx),
                    self.value_stepper_row("reminders.snoozeMinutes", "min", cx),
                    self.value_stepper_row("automations.logRetentionDays", "day", cx),
                ],
                None,
            ),
        ]
    }

    /// A stepper whose value is drawn beside the arrows, as the Mac draws the Timing rows.
    fn value_stepper_row(&self, key: &'static str, unit: &str, cx: &mut Context<Self>) -> Div {
        let field = settings_form::find(key).expect("a key of the table");
        let value = self.pages.form.int(key).unwrap_or(0);
        let unit = if unit == "day" && value != 1 { "days".to_string() } else { unit.to_string() };
        let up = cx.listener(move |this, _, _, cx| this.step(key, true, cx));
        let down = cx.listener(move |this, _, _, cx| this.step(key, false, cx));
        line(
            field.label,
            None,
            div()
                .flex()
                .items_center()
                .gap_2()
                .child(div().text_size(crate::ui::tpx(12.0)).min_w(px(56.0)).flex().justify_end().child(format!("{value} {unit}")))
                .child(stepper(id("stepper", key), self.pages.form.is_enabled(key), up, down)),
        )
    }

    /// What the system lets ironpet do, each with the button that opens the system page where the person changes it.
    fn permissions_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        use ironpet_shell_core::permissions::Status;
        let p = ui::palette();
        let page = self.permissions.page();
        let mut sections = Vec::new();
        if !page.rows.is_empty() {
            let mut rows = Vec::new();
            for (ix, row) in page.rows.iter().enumerate() {
                let mut control = div().flex().items_center().gap_2();
                if let Some(status) = row.status {
                    let colour = match status {
                        Status::Allowed => p.good,
                        Status::NotAllowed => p.bad,
                        Status::Unknown => p.muted,
                    };
                    control = control.child(pill(status.text(), colour));
                }
                if let Some(button_spec) = &row.button {
                    let url = button_spec.url;
                    control = control.child(
                        button(("open-permission", ix), button_spec.label, p.text)
                            .on_click(cx.listener(move |_, _, _, _| crate::paste::open_system_settings(url))),
                    );
                }
                rows.push(line(row.label, None, control));
            }
            sections.push(group(None, rows, None));
        }
        for note in page.notes {
            sections.push(muted(note));
        }
        // The server's own folder permissions, for a server on this Mac. Nothing shows for a server on another computer.
        let on_this_computer = self.server.status.as_ref().and_then(|s| s.same_machine) == Some(true);
        if let Some(server) = ironpet_shell_core::permissions::server_group(self.permissions.kind(), on_this_computer, &self.server.permissions) {
            let mut rows = Vec::new();
            for (ix, row) in server.rows.iter().enumerate() {
                let colour = match row.status {
                    Status::Allowed => p.good,
                    Status::NotAllowed => p.bad,
                    Status::Unknown => p.muted,
                };
                let url = row.button.url;
                let control = div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(pill(row.status.text(), colour))
                    .child(button(("open-server-permission", ix), row.button.label, p.text).on_click(cx.listener(move |_, _, _, _| crate::paste::open_system_settings(url))));
                rows.push(line(row.label.clone(), None, control));
            }
            sections.push(group(Some(server.title), rows, None));
            sections.push(muted(server.note));
        }
        sections.extend(self.commands_sections(cx));
        sections
    }

    /// The tool groups: one block each with its toggle and what it allows, then the tool channel and the last 20 calls of all groups.
    fn commands_sections(&self, cx: &mut Context<Self>) -> Vec<Div> {
        use chrono::TimeZone;
        let p = ui::palette();
        let model = {
            let mut state = self.commands.borrow_mut();
            state.refresh(false);
            ironpet_shell_core::permissions::tools_section(&state.snapshot)
        };
        let mut sections = Vec::new();
        for block in &model.groups {
            let mut rows = Vec::new();
            if let Some(toggle) = &block.toggle {
                let group = block.group;
                rows.push(
                    div()
                        .flex()
                        .items_center()
                        .gap_3()
                        .py_2()
                        .child(div().flex_1().min_w(px(0.0)).text_size(crate::ui::tpx(12.0)).child(SharedString::from(toggle.label.clone())))
                        .child(div().flex_none().child(
                            ui::switch(group.id(), toggle.on, true).on_click(cx.listener(move |this, _, _, cx| this.toggle_group(group, cx))),
                        )),
                );
            }
            for note in &block.help {
                rows.push(div().py_2().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(SharedString::from(note.clone())));
            }
            if rows.is_empty() {
                continue;
            }
            sections.push(group(Some(block.title), rows, None));
        }
        if let Some(block) = ironpet_shell_core::permissions::calendar_elsewhere(self.permissions.kind()) {
            let target = block.target;
            let rows = vec![
                div().py_2().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(block.help),
                div().py_2().flex().child(button("open-connect-apps", block.button_label, p.text).on_click(cx.listener(move |this, _, _, cx| this.open_tab(target, cx)))),
            ];
            sections.push(group(Some(block.title), rows, None));
        }
        let mut channel = Vec::new();
        if let Some(sentence) = model.channel.public_certificate {
            channel.push(div().py_2().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.warn)).child(sentence));
        }
        for note in &model.channel.notes {
            channel.push(div().py_2().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(SharedString::from(note.clone())));
        }
        sections.push(group(Some("Tool channel"), channel, None));
        let group_model = model.channel;
        let mut log = Vec::new();
        for line in &group_model.log {
            let when = chrono::Local
                .timestamp_opt(line.at, 0)
                .single()
                .map(|t| t.format("%b %-d, %H:%M").to_string())
                .unwrap_or_default();
            log.push(
                div()
                    .py_2()
                    .flex()
                    .flex_col()
                    .gap_0p5()
                    .child(div().text_size(crate::ui::tpx(12.0)).text_color(rgb(if line.ok { p.text } else { p.warn })).child(SharedString::from(line.summary.clone())))
                    .child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(SharedString::from(format!("{when}, {}", line.source)))),
            );
        }
        if log.is_empty() {
            log.push(div().py_2().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(ironpet_shell_core::permissions::LOG_EMPTY));
        }
        sections.push(group(Some("Recent calls"), log, None));
        sections
    }

    /// General: the pets, the chat background, the paste limits, the agent the chat uses and the app's own settings.
    pub(super) fn general_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        let p = ui::palette();
        let model = &self.model;
        // A pet's page shows only that pet's own settings. The background, pasted text, agent and the rest are shared by every pet, so
        // they stay on the list.
        if let Some(id) = self.pet_open.as_deref().filter(|id| self.pages.pets.get(id).is_some()) {
            return vec![self.pet_details(id, cx)];
        }
        let mut sections = vec![self.pets_group(cx)];
        sections.push(self.background_group(cx));
        sections.push(group(
            Some("Pasted text"),
            vec![
                self.number_row("chat.pasteAttachmentChars", &self.inputs.paste_chars.input),
                self.number_row("chat.pasteAttachmentLines", &self.inputs.paste_lines.input),
            ],
            Some(PASTE_NOTE.to_string()),
        ));
        sections.extend(self.agent_setup_groups(cx));
        let mut agents = Vec::new();
        if model.agents().is_empty() {
            agents.push(muted("No supported agent CLI was found on this computer.").py_2());
        }
        for (ix, agent) in model.agents().iter().enumerate() {
            let agent_id = agent.id.clone();
            let (text, colour) = if agent.current {
                ("In use".to_string(), p.good)
            } else {
                (agent.state.label().to_string(), p.muted)
            };
            agents.push(pressable(
                ("agent", ix),
                line(agent.name.clone(), None, pill(text, colour)),
                cx.listener(move |this, _, _, cx| {
                    let id = agent_id.clone();
                    this.run(cx, move |model, client| model.choose_agent(client, &id));
                }),
            ));
        }
        sections.push(group(Some("Agent"), agents, Some("The agent the chat talks to. Pressing one makes it the chat's agent.".into())));
        let chosen = self.state.read(cx).theme;
        let themes: Vec<(String, String)> =
            ThemeChoice::ALL.iter().map(|t| (t.label().to_string(), t.label().to_string())).collect();
        let appearance = self.select(SharedString::from("select-appearance"), chosen.label(), themes, true, cx, |this, label, cx| {
            if let Some(choice) = ThemeChoice::ALL.into_iter().find(|t| t.label() == label) {
                this.set_theme(choice, cx);
            }
        });
        // Open chat, then the two screen pictures where this system offers them, then Copy version, as the Mac's General page.
        let platform = self.reply_platform;
        let mut shortcut_rows: Vec<Div> = [Shortcut::OpenChat, Shortcut::CaptureWindow, Shortcut::CaptureRegion, Shortcut::CopyVersion]
            .into_iter()
            .filter(|s| Shortcut::all_for(platform).contains(s))
            .map(|s| self.shortcut_link_row(s, cx))
            .collect();
        let mut shortcut_note = None;
        if reply_draft_settings::offered_on(platform) {
            shortcut_rows.push(self.shortcut_link_row(Shortcut::ReplyDraft, cx));
            shortcut_rows.extend(self.reply_draft_rows(cx));
            shortcut_note = Some(reply_draft_note(platform));
        } else if let Some(line) = reply_draft_settings::not_available_line(platform) {
            shortcut_rows.push(muted(line).py_2());
        }
        sections.push(group(Some("Shortcuts"), shortcut_rows, shortcut_note));
        let text_size = self.state.read(cx).text_size;
        let sizes: Vec<(String, String)> = TextSize::ALL.iter().map(|s| (s.label().to_string(), s.label().to_string())).collect();
        let text_size = self.select(SharedString::from("select-text-size"), text_size.label(), sizes, true, cx, |this, label, cx| {
            if let Some(size) = TextSize::ALL.into_iter().find(|s| s.label() == label) {
                this.state.update(cx, |state, cx| state.set_text_size(size, cx));
            }
        });
        let mut app = vec![
            line("Appearance", Some("System follows the operating system."), appearance),
            line("Text size", None, text_size),
            line(
                "Launch at login",
                None,
                ui::switch("launch-at-login", self.launch_at_login, true).on_click(cx.listener(|this, _, _, cx| this.toggle_login(cx))),
            ),
        ];
        // These settings are this computer's own: changing one sends nothing to the host, so two computers on one server can differ.
        let (auto_hide, pet_shown, pet_on_top, notifications_off) = {
            let state = self.state.read(cx);
            (state.auto_hide, state.pet_shown, state.pet_on_top, state.system_notifications_off.load(std::sync::atomic::Ordering::Relaxed))
        };
        if let Some(label) = system_notifications_label() {
            app.push(line(
                label,
                None,
                ui::switch("system-notifications", !notifications_off, true).on_click(cx.listener(move |this, _, _, cx| {
                    this.state.update(cx, |state, cx| state.set_system_notifications(notifications_off, cx));
                })),
            ));
        }
        app.push(line(
            "Auto-hide chat when not in focus",
            None,
            ui::switch("auto-hide", auto_hide, true).on_click(cx.listener(move |this, _, _, cx| {
                this.state.update(cx, |state, cx| state.set_auto_hide(!auto_hide, cx));
            })),
        ));
        app.push(line(
            "Show pet on screen",
            None,
            ui::switch("show-pet", pet_shown, true).on_click(cx.listener(move |this, _, _, cx| {
                this.state.update(cx, |state, cx| state.set_pet_shown(!pet_shown, cx));
            })),
        ));
        match crate::pet_frame::on_top_row(crate::pet_frame::Platform::current(), pet_shown) {
            crate::pet_frame::OnTopRow::Hidden => {}
            crate::pet_frame::OnTopRow::Disabled => app.push(line("Keep pet always on top", None, ui::switch("keep-pet-on-top", pet_on_top, false))),
            crate::pet_frame::OnTopRow::Enabled => app.push(line(
                "Keep pet always on top",
                None,
                ui::switch("keep-pet-on-top", pet_on_top, true).on_click(cx.listener(move |this, _, _, cx| {
                    this.state.update(cx, |state, cx| state.set_pet_on_top(!pet_on_top, cx));
                })),
            )),
        }
        let pet_size = self.state.read(cx).pet_size;
        let pet_sizes: Vec<(String, String)> = PetSize::ALL.iter().map(|s| (s.label().to_string(), s.label().to_string())).collect();
        let pet_size_select = self.select(SharedString::from("select-pet-size"), pet_size.label(), pet_sizes, pet_shown, cx, |this, label, cx| {
            if let Some(size) = PetSize::ALL.into_iter().find(|s| s.label() == label) {
                this.state.update(cx, |state, cx| state.set_pet_size(size, cx));
            }
        });
        app.push(line("Pet size", None, pet_size_select));
        app.push(self.toggle_row("welcomeBack.enabled", cx));
        sections.push(group(Some("App"), app, Some(self.welcome_back_note())));
        sections.push(self.updates_group(cx));
        sections.push(self.skills_group(cx));
        sections.extend(self.sessions_groups(cx));
        sections.push(
            div().flex().justify_end().child(
                button("open-config", "Open config.json", p.text)
                    .on_click(cx.listener(|this, _, _, cx| this.open_config(cx))),
            ),
        );
        sections
    }

    fn welcome_back_note(&self) -> String {
        let minutes = self.pages.form.int("reminders.idleResetMinutes").unwrap_or(5);
        format!(
            "When you come back after {minutes} minute{} away, {} sums up what happened in one bubble instead of the ones you missed. Built from what ironpet already knows on the host. The away time is set under Settings, Automations.",
            if minutes == 1 { "" } else { "s" },
            self.pet_name()
        )
    }

    /// A whole number in a field on the right, which saves on Enter and when the field loses focus.
    fn number_row(&self, key: &'static str, input: &Entity<TextInput>) -> Div {
        let field = settings_form::find(key).expect("a key of the table");
        line(field.label, None, div().w(px(90.0)).child(framed(input.clone())))
    }

    /// The list of pets with a switch and a Remove button each, and Add pet.
    fn pets_group(&self, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let pets = &self.pages.pets;
        let mut rows = Vec::new();
        for record in pets.records() {
            let open_id = record.id.clone();
            let switch_id = record.id.clone();
            let remove_id = record.id.clone();
            let on = record.enabled;
            let number = record.number;
            let harness = self
                .model
                .agents()
                .iter()
                .find(|a| a.id == record.agent_cli)
                .map(|a| a.name.clone())
                .unwrap_or_else(|| record.agent_cli.clone());
            let name = if record.is_first() {
                self.pages.form.text("pet.name").unwrap_or(&record.name).to_string()
            } else {
                record.name.clone()
            };
            let can_remove = pets.can_remove(&record.id);
            // The trash button asks in a dialog. A pet that cannot be removed still takes the click, so the row does not open.
            let trash = div()
                .id(("pet-remove", record.number as usize))
                .debug_selector(move || format!("pet-remove-{number}"))
                .flex()
                .items_center()
                .px_1()
                .h(px(22.0))
                .rounded_md()
                .child(glyph("icons/trash.svg", 14.0, p.muted))
                .opacity(if can_remove { 1.0 } else { 0.3 })
                .when(can_remove, |c| c.cursor_pointer())
                .on_own_click(cx.listener(move |this, _, _, cx| {
                    if can_remove {
                        this.ask_remove_pet(remove_id.clone(), cx);
                    }
                }));
            let mut right = div().flex().items_center().gap_3().child(glyph("icons/chevron-right.svg", 11.0, p.muted));
            if !record.is_first() {
                right = right.child(
                    ui::switch(("pet-on", record.number as usize), on, true)
                        .debug_selector(move || format!("pet-on-{number}"))
                        .on_own_click(cx.listener(move |this, _, _, cx| this.set_pet_field(switch_id.clone(), serde_json::json!({ "enabled": !on }), cx))),
                );
            }
            right = right.child(trash);
            rows.push(div().child(
                div()
                    .id(("pet-row", record.number as usize))
                    .debug_selector(move || format!("pet-row-{number}"))
                    .flex()
                    .items_center()
                    .gap_3()
                    .py_2()
                    .cursor_pointer()
                    .on_click(cx.listener(move |this, _, _, cx| this.open_pet(open_id.clone(), cx)))
                    .child(
                        div()
                            .w(px(32.0))
                            .h(px(35.0))
                            .flex_none()
                            .children(self.thumb_of.get(&record.id).and_then(|h| self.thumbs.get(h)).map(Arc::clone).map(|t| gpui::img(t).w(px(32.0)).h(px(35.0)))),
                    )
                    .child(
                        div()
                            .flex_1()
                            .min_w(px(0.0))
                            .flex()
                            .flex_col()
                            .child(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::MEDIUM).child(name))
                            .child(muted(harness)),
                    )
                    .child(right),
            ));
        }
        if rows.is_empty() {
            rows.push(muted(if pets.loaded() { "No pets." } else { "Loading\u{2026}" }).py_2());
        }
        rows.push(div().py_2().child(div().child(button("add-pet", "Add pet", p.text).on_click(cx.listener(|this, _, _, cx| this.add_pet(cx))))));
        group(Some("Pets"), rows, Some(ironpet_shell_core::pet_records::PETS_NOTE.to_string()))
    }

    /// The dialog that asks before a pet is removed, as the Mac's alert does: the pet's name in the title, Cancel and a red Remove.
    pub(super) fn remove_pet_card(&self, id: &str, cx: &mut Context<Self>) -> Option<Div> {
        let p = ui::palette();
        let record = self.pages.pets.get(id)?;
        let remove_id = id.to_string();
        Some(
            div()
                .flex()
                .flex_col()
                .gap_3()
                .child(div().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(remove_pet_title(&record.name)))
                .child(muted("Its chats and automations stay on disk but are no longer listed."))
                .child(
                    div()
                        .flex()
                        .justify_end()
                        .gap_2()
                        .child(ui::dialog_text_button("remove-pet-cancel", "Cancel", p.text).debug_selector(|| "remove-pet-cancel".to_string()).on_own_click(cx.listener(|this, _, _, cx| {
                            this.pet_confirm = None;
                            cx.notify();
                        })))
                        .child(
                            ui::dialog_text_button("remove-pet-confirm", "Remove", p.bad)
                                .debug_selector(|| "remove-pet-confirm".to_string())
                                .on_own_click(cx.listener(move |this, _, _, cx| this.remove_pet(remove_id.clone(), cx))),
                        ),
                ),
        )
    }

    /// One pet's name, image, harness, model and instructions. The harness and the image apply at once, the rest on Enter, on Done and
    /// when a field loses focus.
    fn pet_details(&self, id: &str, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let record = self.pages.pets.get(id).cloned().expect("an open pet");
        let mut agents: Vec<(String, String)> = self.model.agents().iter().map(|a| (a.id.clone(), a.name.clone())).collect();
        if !agents.iter().any(|(a, _)| *a == record.agent_cli) {
            agents.push((record.agent_cli.clone(), record.agent_cli.clone()));
        }
        let harness_id = record.id.clone();
        let harness = self.select(
            SharedString::from("select-pet-harness"),
            &record.agent_cli,
            agents,
            true,
            cx,
            move |this, value, cx| this.set_pet_field(harness_id.clone(), serde_json::json!({ "agentCli": value }), cx),
        );
        let back = div()
            .id("pet-back")
            .flex()
            .items_center()
            .gap_1()
            .text_size(crate::ui::tpx(12.0))
            .text_color(rgb(p.muted))
            .cursor_pointer()
            .on_click(cx.listener(|this, _, _, cx| this.close_pet(cx)))
            .child(glyph("icons/chevron-left.svg", 12.0, p.muted))
            .child("Pets");
        div()
            .flex()
            .flex_col()
            .gap_2()
            .child(back)
            .child(self.pet_image_group(&record, cx))
            .child(group(
                None,
                vec![
                    line("Name", None, div().w(px(280.0)).child(framed(self.inputs.pet_name.clone()))),
                    line("Harness", None, harness),
                    line("Model", None, div().w(px(280.0)).child(framed(self.inputs.pet_model.clone()))),
                    stacked("Instructions", None, framed(self.inputs.pet_instructions.clone()).min_h(px(90.0))),
                ],
                None,
            ))
            .child(div().flex().justify_end().child(button("pet-done", "Done", p.text).debug_selector(|| "pet-done".to_string()).on_click(cx.listener(|this, _, _, cx| this.close_pet(cx)))))
    }

    /// The chat background: Default, the built-ins and a picture of the person's own.
    fn background_group(&self, cx: &mut Context<Self>) -> Div {
        use ironpet_shell_core::background::{BUILT_INS, CUSTOM_ID, DEFAULT_ID};
        let p = ui::palette();
        let current = self.pages.form.text("chat.background").unwrap_or(DEFAULT_ID).to_string();
        let mode = ui::mode();
        let mut tiles: Vec<(String, String)> = vec![(DEFAULT_ID.into(), "Default".into())];
        tiles.extend(BUILT_INS.iter().map(|b| (b.id.to_string(), b.name.to_string())));
        tiles.push((CUSTOM_ID.into(), "Custom image\u{2026}".into()));
        let mut grid = div().flex().flex_wrap().gap_3().py_3().debug_selector(|| "chat-background".to_string());
        for (ix, (tile_id, title)) in tiles.into_iter().enumerate() {
            let selected = current == tile_id;
            let picked = tile_id.clone();
            let swatch = div()
                .relative()
                .w(px(76.0))
                .h(px(52.0))
                .rounded(px(8.0))
                .overflow_hidden()
                .border(px(if selected { 2.5 } else { 1.0 }))
                .border_color(if selected { rgb(p.accent) } else { ui::divider() })
                .bg(crate::ui::field_fill())
                .when(tile_id != CUSTOM_ID && tile_id != DEFAULT_ID, |c| c.child(crate::backdrop::backdrop_scaled(&tile_id, mode, 0.45)))
                .when(tile_id == CUSTOM_ID, |c| {
                    c.flex().items_center().justify_center().child(glyph("icons/image-plus.svg", 18.0, p.muted))
                });
            grid = grid.child(
                div()
                    .id(("background", ix))
                    .flex()
                    .flex_col()
                    .items_center()
                    .gap_1()
                    .cursor_pointer()
                    .on_click(cx.listener(move |this, _, _, cx| this.choose_background(picked.clone(), cx)))
                    .child(swatch)
                    .child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(if selected { p.text } else { p.muted })).child(SharedString::from(title))),
            );
        }
        group(Some("Chat background"), vec![grid], Some(BACKGROUND_NOTE.to_string()))
    }

    /// The host this app is paired with, and the button that forgets the pairing.
    fn host_group(&self, cx: &mut Context<Self>) -> Div {
        let host: SharedString = if self.model.host().is_empty() { "this host".into() } else { self.model.host().to_string().into() };
        group(
            Some("Host"),
            vec![line(
                format!("Paired with {host}"),
                None,
                button("unpair", "Unpair", ui::palette().bad).on_click(cx.listener(|this, _, _, cx| this.unpair(cx))),
            )],
            None,
        )
    }

    fn pet_name(&self) -> String {
        self.model
            .pets()
            .iter()
            .find(|p| p.selected)
            .map_or_else(|| "The pet".to_string(), |p| p.name.clone())
    }

    /// A page that has not heard from the host yet says so.
    fn waiting(&self) -> Option<Vec<Div>> {
        (!self.pages.form.loaded() && self.pages.form.error().is_none())
            .then(|| vec![muted("Loading\u{2026}")])
    }

    // Controls

    fn toggle_row(&self, key: &'static str, cx: &mut Context<Self>) -> Div {
        let field = settings_form::find(key).expect("a key of the table");
        let enabled = self.pages.form.is_enabled(key);
        let mut switch = ui::switch(id("switch", key), self.pages.form.bool(key), enabled);
        if enabled {
            switch = switch.on_click(cx.listener(move |this, _, _, cx| this.toggle(key, cx)));
        }
        line(field.label, field.inline_help(), switch)
    }

    fn stepper_row(&self, key: &'static str, cx: &mut Context<Self>) -> Div {
        let enabled = self.pages.form.is_enabled(key);
        let value = self.pages.form.int(key).unwrap_or(0);
        let up = cx.listener(move |this, _, _, cx| this.step(key, true, cx));
        let down = cx.listener(move |this, _, _, cx| this.step(key, false, cx));
        line(stepper_label(key, value), settings_form::find(key).and_then(|f| f.inline_help()), stepper(id("stepper", key), enabled, up, down))
    }

    /// A text field of a setting. It saves on Enter and when the field loses focus, with no button.
    fn text_row(&self, key: &'static str, input: &Entity<TextInput>, enabled: bool, _cx: &mut Context<Self>) -> Div {
        let field = settings_form::find(key).expect("a key of the table");
        line(
            field.label,
            field.inline_help(),
            div().w(px(280.0)).opacity(if enabled { 1.0 } else { 0.4 }).child(framed(input.clone())),
        )
    }

    /// The harnesses of the host as a pop-up menu. Memory also offers the chat's own.
    fn agent_row(&self, key: &'static str, same_as_chat: bool, cx: &mut Context<Self>) -> Div {
        let field = settings_form::find(key).expect("a key of the table");
        let enabled = self.pages.form.is_enabled(key);
        let current = self.pages.form.text(key).map(str::to_string);
        let mut options: Vec<(String, String)> = Vec::new();
        if same_as_chat {
            let label = if key == "replyDraft.agent" { "Same as the chat" } else { "Same as the chat (recommended)" };
            options.push((String::new(), label.into()));
        }
        let mut agents: Vec<(String, String)> =
            self.model.agents().iter().map(|a| (a.id.clone(), a.name.clone())).collect();
        // The saved harness shows even when this host does not list it, so the row never looks empty.
        if let Some(saved) = &current {
            if !agents.iter().any(|(id, _)| id == saved) {
                agents.push((saved.clone(), saved.clone()));
            }
        }
        options.extend(agents);
        let chosen = current.clone().unwrap_or_default();
        let control = self.select(
            id("select", key),
            &chosen,
            options,
            enabled,
            cx,
            move |this, value, cx| {
                let agent = (!value.is_empty()).then_some(value);
                if key == "replyDraft.agent" {
                    this.choose_reply_agent(agent, cx);
                } else {
                    this.choose_agent(key, agent, cx);
                }
            },
        );
        line(field.label, None, control)
    }

    /// A pop-up menu: the chosen entry with up and down arrows, and the entries in a list under it while it is open. `options` are
    /// `(value, label)`, and `pick` gets the value of the one pressed.
    fn select(
        &self,
        key: SharedString,
        chosen: &str,
        options: Vec<(String, String)>,
        enabled: bool,
        cx: &mut Context<Self>,
        pick: impl Fn(&mut Self, String, &mut Context<Self>) + 'static,
    ) -> Div {
        let p = ui::palette();
        let label = options
            .iter()
            .find(|(value, _)| value == chosen)
            .map(|(_, label)| label.clone())
            .unwrap_or_else(|| chosen.to_string());
        let trigger = self.menu_trigger(&key, enabled, cx).child(label).child(glyph("icons/chevron-updown.svg", 11.0, p.muted));
        self.popup(key, trigger, chosen, options, cx, pick)
    }

    /// The pressable part of a pop-up menu: it opens and closes the list of `key`.
    fn menu_trigger(&self, key: &SharedString, enabled: bool, cx: &mut Context<Self>) -> Stateful<Div> {
        let toggle_key = key.clone();
        div()
            .id(key.clone())
            .flex()
            .items_center()
            .gap_2()
            .justify_end()
            .text_size(crate::ui::tpx(12.0))
            .font_weight(gpui::FontWeight::SEMIBOLD)
            .opacity(if enabled { 1.0 } else { 0.4 })
            .when(enabled, |t| {
                t.cursor_pointer().on_click(cx.listener(move |this, _, window, cx| {
                    this.menu = if this.menu.as_ref() == Some(&toggle_key) { None } else { Some(toggle_key.clone()) };
                    // The keyboard focus goes into the page, so Esc reaches it and closes the list.
                    window.focus(&this.menu_focus, cx);
                    cx.notify();
                }))
            })
    }

    /// A menu behind an icon, as the Mac's ellipsis button: the entries open under it and none is marked as chosen.
    fn icon_menu(
        &self,
        key: SharedString,
        icon: &'static str,
        options: Vec<(String, String)>,
        cx: &mut Context<Self>,
        pick: impl Fn(&mut Self, String, &mut Context<Self>) + 'static,
    ) -> Div {
        let p = ui::palette();
        let trigger = self.menu_trigger(&key, true, cx).px_1().child(glyph(icon, 14.0, p.muted));
        self.popup(key, trigger, "", options, cx, pick)
    }

    /// The trigger with the list of entries under it while its menu is open.
    fn popup(
        &self,
        key: SharedString,
        trigger: Stateful<Div>,
        chosen: &str,
        options: Vec<(String, String)>,
        cx: &mut Context<Self>,
        pick: impl Fn(&mut Self, String, &mut Context<Self>) + 'static,
    ) -> Div {
        let p = ui::palette();
        let open = self.menu.as_ref() == Some(&key);
        let pick = std::rc::Rc::new(pick);
        let panel = open.then(|| {
            let list_id = SharedString::from(format!("{key}-list"));
            let mut list = div()
                .id(list_id.clone())
                .debug_selector({
                    let list_id = list_id.to_string();
                    move || list_id.clone()
                })
                .min_w(px(200.0))
                .p_1()
                .rounded(px(8.0))
                .bg(ui::popover_bg())
                .border_1()
                .border_color(ui::popover_edge())
                .shadow_md()
                .flex()
                .flex_col();
            for (ix, (value, text)) in options.into_iter().enumerate() {
                let picked = value == chosen;
                let pick = pick.clone();
                list = list.child(
                    div()
                        .id(SharedString::from(format!("{key}-{ix}")))
                        .h(px(26.0))
                        .px_2()
                        .flex()
                        .items_center()
                        .gap_2()
                        .rounded_md()
                        .text_size(crate::ui::tpx(13.0))
                        .cursor_pointer()
                        .hover(|s| s.bg(crate::ui::hover_fill()))
                        .child(div().w(px(12.0)).when(picked, |c| c.child(glyph("icons/check.svg", 11.0, p.text))))
                        .child(SharedString::from(text))
                        .on_click(cx.listener(move |this, _, _, cx| {
                            this.menu = None;
                            pick(this, value.clone(), cx);
                            cx.notify();
                        })),
                );
            }
            list.into_any_element()
        });
        let view = cx.entity().downgrade();
        ui::dropdown(SharedString::from(format!("{key}-overlay")), trigger, ui::Edge::Right, panel, move |_, app| {
            let _ = view.update(app, |this, cx| {
                this.menu = None;
                cx.notify();
            });
        })
        .flex()
        .justify_end()
    }

    // Changes

    /// Moves a device's Screen text switch at once and sends the change. The host's answer settles it, and a refusal puts it back.
    pub(super) fn toggle_device_screen(&mut self, device_id: String, on: bool, cx: &mut Context<Self>) {
        let Some(previous) = self.pages.devices.begin_screen(&device_id, on) else {
            return;
        };
        cx.notify();
        let Some(setup) = self.state.read(cx).setup.clone() else {
            self.pages.devices.finish_screen(&device_id, previous, Err("This app is not paired with a host.".into()));
            cx.notify();
            return;
        };
        let id = device_id.clone();
        let task = cx.background_spawn(async move {
            ironpet_shell_core::pages::PagesHost::set_device_screen(&*setup.client, &id, on)
        });
        cx.spawn(async move |this, cx| {
            let answer = task.await;
            let _ = this.update(cx, |this, cx| {
                this.pages.devices.finish_screen(&device_id, previous, answer);
                cx.notify();
            });
        })
        .detach();
    }

    /// Moves a desktop device's Full control switch at once and sends the change. The server's answer settles it.
    pub(super) fn toggle_device_full_control(&mut self, device_id: String, on: bool, cx: &mut Context<Self>) {
        let Some(previous) = self.pages.devices.begin_full_control(&device_id, on) else {
            return;
        };
        cx.notify();
        let Some(setup) = self.state.read(cx).setup.clone() else {
            self.pages.devices.finish_full_control(&device_id, previous, Err("This app is not paired with a host.".into()));
            cx.notify();
            return;
        };
        let id = device_id.clone();
        let task = cx.background_spawn(async move {
            ironpet_shell_core::pages::PagesHost::set_device_full_control(&*setup.client, &id, on)
        });
        cx.spawn(async move |this, cx| {
            let answer = task.await;
            let _ = this.update(cx, |this, cx| {
                this.pages.devices.finish_full_control(&device_id, previous, answer);
                cx.notify();
            });
        })
        .detach();
    }

    pub(super) fn toggle(&mut self, key: &'static str, cx: &mut Context<Self>) {
        self.local_error = None;
        self.run_pages(cx, move |pages, client| {
            pages.form.toggle(client, key);
            Effect::None
        });
    }

    fn step(&mut self, key: &'static str, up: bool, cx: &mut Context<Self>) {
        self.local_error = None;
        self.run_pages(cx, move |pages, client| {
            pages.form.step(client, key, up);
            Effect::None
        });
    }

    fn save_text(&mut self, key: &'static str, cx: &mut Context<Self>) {
        let input = match key {
            "voice.baseUrl" => &self.inputs.voice_url.input,
            "voice.model" => &self.inputs.voice_model.input,
            "speech.model" => &self.inputs.speech_model.input,
            "speech.voice" => &self.inputs.speech_voice.input,
            "remote.machineName" => &self.inputs.machine_name.input,
            "memory.reflectModel" => &self.inputs.reflect_model.input,
            "meetings.summaryModel" => &self.inputs.summary_model.input,
            "nudges.workHours.start" => &self.inputs.work_start.input,
            "nudges.workHours.end" => &self.inputs.work_end.input,
            _ => return,
        };
        let text = input.read(cx).text().to_string();
        // A field that lost focus without a change sends nothing.
        if self.pages.form.text(key).unwrap_or("") == text.trim() {
            return;
        }
        self.run_pages(cx, move |pages, client| {
            pages.form.set_text(client, key, &text);
            Effect::None
        });
    }

    /// The names typed for the reply drafts. Saves on Enter and when the field loses focus, and only when the list changed.
    fn save_names(&mut self, cx: &mut Context<Self>) {
        let text = self.inputs.my_names.input.read(cx).text().to_string();
        self.run_pages(cx, move |pages, client| {
            pages.form.set_names(client, &text);
            Effect::None
        });
    }

    /// The chat's agent: the one marked in use, or Claude Code when the host lists none.
    pub(super) fn chat_agent(&self) -> String {
        self.model.agents().iter().find(|a| a.current).map_or_else(|| "claude".to_string(), |a| a.id.clone())
    }

    /// Who writes reply drafts: the agent chosen, else the chat's. The model menu lists this agent's models.
    fn reply_agent(&self) -> String {
        self.pages.form.text("replyDraft.agent").map_or_else(|| self.chat_agent(), str::to_string)
    }

    /// Chooses the reply draft agent and reads its models. The chat keeps its own agent.
    fn choose_reply_agent(&mut self, agent: Option<String>, cx: &mut Context<Self>) {
        let chat_agent = self.chat_agent();
        self.run_pages(cx, move |pages, client| {
            pages.set_reply_agent(client, agent.as_deref(), &chat_agent);
            Effect::None
        });
    }

    /// The agent and model rows and the names field of the reply draft, or the line that says the host is too old.
    fn reply_draft_rows(&self, cx: &mut Context<Self>) -> Vec<Div> {
        if !self.pages.form.has_reply_draft() {
            return vec![muted(REPLY_DRAFT_OLD_HOST).py_2()];
        }
        let agent = self.reply_agent();
        let fetched = self.pages.reply_models.get(&agent).map(Vec::as_slice).unwrap_or_default();
        let saved = self.pages.form.text("replyDraft.model");
        let options = reply_draft_settings::model_options(&agent, fetched, saved);
        let model_field = settings_form::find("replyDraft.model").expect("a key of the table");
        let model = line(
            model_field.label,
            None,
            self.select(id("select", "replyDraft.model"), saved.unwrap_or(""), options, true, cx, |this, value, cx| {
                this.run_pages(cx, move |pages, client| {
                    pages.form.set_text(client, "replyDraft.model", &value);
                    Effect::None
                });
            }),
        );
        vec![self.agent_row("replyDraft.agent", true, cx), model, self.names_row()]
    }

    fn names_row(&self) -> Div {
        let field = settings_form::find("replyDraft.myNames").expect("a key of the table");
        line(field.label, None, div().w(px(200.0)).child(framed(self.inputs.my_names.input.clone())))
    }

    /// A number typed into a field: the paste limits. It saves on Enter and when the field loses focus.
    pub(super) fn save_number(&mut self, key: &'static str, cx: &mut Context<Self>) {
        let input = match key {
            "chat.pasteAttachmentChars" => &self.inputs.paste_chars.input,
            _ => &self.inputs.paste_lines.input,
        };
        let text = input.read(cx).text().to_string();
        self.run_pages(cx, move |pages, client| {
            pages.form.set_number(client, key, &text);
            Effect::None
        });
    }

    fn open_pet(&mut self, id: String, cx: &mut Context<Self>) {
        let Some(record) = self.pages.pets.get(&id).cloned() else { return };
        let name = if record.is_first() {
            self.pages.form.text("pet.name").unwrap_or(&record.name).to_string()
        } else {
            record.name.clone()
        };
        self.inputs.pet_name.update(cx, |i, cx| i.set_text(&name, cx));
        self.inputs.pet_model.update(cx, |i, cx| i.set_text(record.model.as_deref().unwrap_or(""), cx));
        self.inputs.pet_instructions.update(cx, |i, cx| i.set_text(&record.instructions, cx));
        self.pet_open = Some(id);
        self.pet_confirm = None;
        self.local_error = None;
        self.load_gallery(&record, cx);
        cx.notify();
    }

    /// Sends the name, model and instructions of the open pet. A field that did not change sends nothing.
    fn save_pet(&mut self, cx: &mut Context<Self>) {
        let Some(id) = self.pet_open.clone() else { return };
        let Some(record) = self.pages.pets.get(&id).cloned() else { return };
        let name = self.inputs.pet_name.read(cx).text().trim().to_string();
        if name.is_empty() {
            self.local_error = Some("A pet needs a name.".into());
            cx.notify();
            return;
        }
        let model = self.inputs.pet_model.read(cx).text().trim().to_string();
        let instructions = self.inputs.pet_instructions.read(cx).text().to_string();
        let shown_name = if record.is_first() {
            self.pages.form.text("pet.name").unwrap_or(&record.name).to_string()
        } else {
            record.name.clone()
        };
        let mut patch = serde_json::Map::new();
        if model != record.model.clone().unwrap_or_default() {
            patch.insert("model".into(), model.into());
        }
        if instructions != record.instructions {
            patch.insert("instructions".into(), instructions.into());
        }
        let rename = name != shown_name;
        if rename && !record.is_first() {
            patch.insert("name".into(), name.clone().into());
        }
        if patch.is_empty() && !rename {
            return;
        }
        self.local_error = None;
        let first = record.is_first();
        self.run_pages(cx, move |pages, client| {
            if rename && first {
                pages.form.set(client, "pet.name", serde_json::Value::String(name));
            }
            if !patch.is_empty() {
                pages.pets.update(client, &id, serde_json::Value::Object(patch));
            }
            Effect::None
        });
    }

    fn close_pet(&mut self, cx: &mut Context<Self>) {
        self.save_pet(cx);
        self.pet_open = None;
        cx.notify();
    }

    pub(super) fn set_pet_field(&mut self, id: String, patch: serde_json::Value, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.pets.update(client, &id, patch);
            Effect::None
        });
    }

    fn add_pet(&mut self, cx: &mut Context<Self>) {
        let harness = self
            .model
            .agents()
            .iter()
            .find(|a| a.current)
            .or_else(|| self.model.agents().first())
            .map(|a| a.id.clone())
            .unwrap_or_else(|| "claude".to_string());
        self.run_pages(cx, move |pages, client| {
            pages.pets.add(client, &harness);
            Effect::None
        });
    }

    /// Opens the "Remove <name>?" dialog for a pet.
    pub(super) fn ask_remove_pet(&mut self, id: String, cx: &mut Context<Self>) {
        self.pet_confirm = Some(id);
        cx.notify();
    }

    pub(super) fn remove_pet(&mut self, id: String, cx: &mut Context<Self>) {
        self.pet_confirm = None;
        cx.notify();
        self.run_pages(cx, move |pages, client| {
            pages.pets.remove(client, &id);
            Effect::None
        });
    }

    /// Picks the chat background. "Custom image" asks for a file first.
    pub(super) fn choose_background(&mut self, id: String, cx: &mut Context<Self>) {
        if id != ironpet_shell_core::background::CUSTOM_ID {
            self.run_pages(cx, move |pages, client| {
                pages.form.set(client, "chat.background", serde_json::Value::String(id));
                Effect::None
            });
            return;
        }
        let hold = crate::ui::DialogHold::new();
        let picked = cx.prompt_for_paths(gpui::PathPromptOptions {
            files: true,
            directories: false,
            multiple: false,
            prompt: Some("Use as background".into()),
        });
        cx.spawn(async move |this, cx| {
            let result = picked.await;
            drop(hold);
            let _ = this.update(cx, |this, cx| {
                match result {
                    Ok(Ok(Some(paths))) => {
                        if let Some(file) = paths.into_iter().next() {
                            this.run_pages(cx, move |pages, client| {
                                let answer = ironpet_shell_core::chat::read_upload_file(&file)
                                    .and_then(|bytes| PagesHost::upload_background(client, &bytes));
                                pages.form.adopt(answer);
                                Effect::None
                            });
                        }
                    }
                    Ok(Err(e)) => this.local_error = Some(format!("Cannot open the file dialog: {e}")),
                    _ => {}
                }
                cx.notify();
            });
        })
        .detach();
    }

    fn open_config(&mut self, cx: &mut Context<Self>) {
        self.run_pages(cx, |pages, client| match PagesHost::settings_file(client) {
            Ok(path) => Effect::OpenPath(path),
            Err(e) => {
                pages.form.adopt(Err(e));
                Effect::None
            }
        });
    }

    pub(super) fn choose_agent(&mut self, key: &'static str, agent: Option<String>, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.form.set_agent(client, key, agent.as_deref());
            Effect::None
        });
    }

    fn exclude_app(&mut self, cx: &mut Context<Self>) {
        let entry = self.inputs.exclude_app.read(cx).text().to_string();
        self.run_pages(cx, move |pages, client| {
            if pages.form.exclude_app(client, &entry) {
                Effect::Clear(Field::ExcludeApp)
            } else {
                Effect::None
            }
        });
    }

    /// Never capture an app that the Add app menu named.
    fn exclude_entry(&mut self, entry: String, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.form.exclude_app(client, &entry);
            Effect::None
        });
    }

    fn ignore_app(&mut self, cx: &mut Context<Self>) {
        let entry = self.inputs.ignore_app.read(cx).text().to_string();
        self.run_pages(cx, move |pages, client| {
            if pages.form.ignore_mic_app(client, &entry) {
                Effect::Clear(Field::IgnoreApp)
            } else {
                Effect::None
            }
        });
    }

    fn include_app(&mut self, entry: String, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.form.include_app(client, &entry);
            Effect::None
        });
    }

    /// Sends the key in the field to the host and empties the field. The screen keeps nothing of it.
    fn save_voice_key(&mut self, cx: &mut Context<Self>) {
        let key = self.inputs.voice_key.read(cx).text().to_string();
        if key.trim().is_empty() {
            return;
        }
        self.run_pages(cx, move |pages, client| {
            if pages.form.save_voice_key(client, &key) {
                Effect::Clear(Field::VoiceKey)
            } else {
                Effect::None
            }
        });
    }

    fn remove_voice_key(&mut self, cx: &mut Context<Self>) {
        self.run_pages(cx, |pages, client| {
            pages.form.save_voice_key(client, "");
            Effect::None
        });
    }

    // Data buttons

    /// A button that acts on the host's data, with the line that explains it. The line takes the control's place when the host lacks
    /// the part it needs, or when the host answered 503. A destructive button opens its question under the row first, and the answer
    /// of the call shows under the row.
    fn data_rows(&self, action: Action, help: &'static str, colour: u32, cx: &mut Context<Self>) -> Vec<Div> {
        match self.data_button(action, colour, cx) {
            Err(reason) => vec![muted(reason).py_2()],
            Ok(press) => {
                let mut rows = vec![line(help, None, press)];
                rows.extend(self.data_followups(action, cx));
                rows
            }
        }
    }

    /// A row with a caption at the left and the button of a data action at the right, as the Mac's "Delete the journal" row.
    fn data_caption_row(&self, action: Action, caption: &str, colour: u32, cx: &mut Context<Self>) -> Vec<Div> {
        match self.data_button(action, colour, cx) {
            Err(reason) => vec![muted(reason).py_2()],
            Ok(press) => {
                let mut rows = vec![div()
                    .py_2()
                    .flex()
                    .items_center()
                    .gap_3()
                    .child(div().flex_1().min_w(px(0.0)).child(muted(caption.to_string())))
                    .child(press)];
                rows.extend(self.data_followups(action, cx));
                rows
            }
        }
    }

    /// The Mac's plain button row: the button at the left edge with no text beside it, and what pressing it ended with under it.
    fn data_button_row(&self, action: Action, colour: u32, cx: &mut Context<Self>) -> Vec<Div> {
        match self.data_button(action, colour, cx) {
            Err(reason) => vec![muted(reason).py_2()],
            Ok(press) => {
                let mut rows = vec![div().py_2().flex().child(press)];
                rows.extend(self.data_followups(action, cx));
                rows
            }
        }
    }

    /// The button of a data action, or the reason this host cannot do it.
    fn data_button(&self, action: Action, colour: u32, cx: &mut Context<Self>) -> Result<Stateful<Div>, String> {
        let parts = self.pages.form.host_parts();
        let reason = action
            .control()
            .and_then(|c| parts.reason(c))
            .map(str::to_string)
            .or_else(|| self.pages.data.unavailable(action).map(str::to_string));
        if let Some(reason) = reason {
            return Err(reason);
        }
        let id = SharedString::from(format!("data-{action:?}"));
        Ok(button(id, action.label(), colour).on_click(cx.listener(move |this, _, _, cx| this.press_data(action, cx))))
    }

    /// The question of a destructive action that was pressed once, and what the last press of the action ended with.
    fn data_followups(&self, action: Action, cx: &mut Context<Self>) -> Vec<Div> {
        let p = ui::palette();
        let data = &self.pages.data;
        let mut rows = Vec::new();
        if self.confirm.open() == Some(action) {
            if let Some(ask) = action.confirmation(&self.pet_name()) {
                rows.push(
                    div()
                        .flex()
                        .flex_col()
                        .gap_1p5()
                        .py_2()
                        .child(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(ask.title))
                        .child(muted(ask.message))
                        .child(
                            div()
                                .flex()
                                .gap_2()
                                .child(
                                    button(SharedString::from(format!("data-go-{action:?}")), ask.button, p.bad)
                                        .on_click(cx.listener(move |this, _, _, cx| this.press_data(action, cx))),
                                )
                                .child(
                                    button(SharedString::from(format!("data-cancel-{action:?}")), "Cancel", p.text)
                                        .on_click(cx.listener(|this, _, _, cx| {
                                            this.confirm.cancel();
                                            cx.notify();
                                        })),
                                ),
                        ),
                );
            }
        }
        match data.note(action) {
            Some(Note::Done(text)) => rows.push(div().py_1().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.good)).child(text.clone())),
            Some(Note::Failed(text)) => rows.push(div().py_1().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.bad)).child(text.clone())),
            _ => {}
        }
        rows
    }

    /// A press of a data button. A destructive one asks first, and the second press calls the host.
    pub(super) fn press_data(&mut self, action: Action, cx: &mut Context<Self>) {
        self.local_error = None;
        if !self.confirm.press(action) {
            cx.notify();
            return;
        }
        match action {
            Action::ExportMemory => self.run_pages(cx, |pages, client| match pages.data.export(client) {
                Some(files) => Effect::Export(files),
                None => Effect::None,
            }),
            Action::ForgetMemory => self.run_pages(cx, |pages, client| {
                pages.data.forget_memory(client);
                Effect::None
            }),
            Action::ReviewInbox => self.run_pages(cx, |pages, client| {
                pages.data.review_inbox(client);
                Effect::None
            }),
            Action::DeleteCaptures => self.run_pages(cx, |pages, client| {
                pages.data.delete_captures(client);
                Effect::None
            }),
            Action::ClearJournal => self.run_pages(cx, |pages, client| {
                pages.data.clear_journal(client);
                Effect::None
            }),
            Action::TestVoice => self.test_voice(cx),
        }
    }

    /// Asks for a folder, then writes the export's files in it. `prompt_for_paths` is the only folder dialog GPUI has.
    pub(super) fn choose_export_folder(&mut self, files: Vec<ExportFile>, cx: &mut Context<Self>) {
        let hold = crate::ui::DialogHold::new();
        let picked = cx.prompt_for_paths(gpui::PathPromptOptions {
            files: false,
            directories: true,
            multiple: false,
            prompt: Some("Export here".into()),
        });
        cx.spawn(async move |this, cx| {
            let result = picked.await;
            drop(hold);
            let _ = this.update(cx, |this, cx| {
                match result {
                    Ok(Ok(Some(paths))) => {
                        if let Some(folder) = paths.into_iter().next() {
                            this.run_pages(cx, move |pages, _| {
                                let done = data_actions::write_export(&folder, &files)
                                    .map(|count| data_actions::export_done(count, &folder));
                                pages.data.finish_export(done);
                                Effect::None
                            });
                        }
                    }
                    Ok(Err(e)) => this.local_error = Some(format!("Cannot open the folder dialog: {e}")),
                    _ => {}
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// Test connection. Like the Mac, it saves the server fields and a typed key first, so the host tests what the fields show.
    fn test_voice(&mut self, cx: &mut Context<Self>) {
        let url = self.inputs.voice_url.input.read(cx).text().to_string();
        let name = self.inputs.voice_model.input.read(cx).text().to_string();
        let key = self.inputs.voice_key.read(cx).text().to_string();
        self.run_pages(cx, move |pages, client| {
            for (setting, text) in [("voice.baseUrl", &url), ("voice.model", &name)] {
                if pages.form.text(setting) != Some(text.trim()) && !pages.form.set_text(client, setting, text) {
                    return Effect::None;
                }
            }
            let mut saved_key = false;
            if !key.trim().is_empty() {
                if !pages.form.save_voice_key(client, &key) {
                    return Effect::None;
                }
                saved_key = true;
            }
            pages.data.test_voice(client);
            if saved_key { Effect::Clear(Field::VoiceKey) } else { Effect::None }
        });
    }

    // Prompts

    fn prompt_draft(&self, cx: &Context<Self>) -> String {
        self.inputs.prompt.read(cx).text().to_string()
    }

    fn select_prompt(&mut self, prompt_id: String, cx: &mut Context<Self>) {
        self.pages.prompts.select(&prompt_id);
        self.sync_inputs(cx);
        cx.notify();
    }

    fn save_prompt(&mut self, cx: &mut Context<Self>) {
        let draft = self.prompt_draft(cx);
        self.run_pages(cx, move |pages, client| {
            pages.prompts.save(client, &draft);
            Effect::None
        });
    }

    /// Restores the default. Also what "Use new default" does while an update waits.
    fn reset_prompt(&mut self, cx: &mut Context<Self>) {
        self.run_pages(cx, |pages, client| {
            pages.prompts.reset(client);
            Effect::None
        });
    }

    fn keep_prompt(&mut self, cx: &mut Context<Self>) {
        self.run_pages(cx, |pages, client| {
            pages.prompts.keep_mine(client);
            Effect::None
        });
    }

    // Writing style

    fn save_rule(&mut self, rule_id: &str, cx: &mut Context<Self>) {
        let Some(synced) = self.inputs.rules.get(rule_id) else {
            return;
        };
        let text = synced.input.read(cx).text().to_string();
        let rule_id = rule_id.to_string();
        self.run_pages(cx, move |pages, client| {
            pages.writing.edit(client, &rule_id, &text);
            Effect::None
        });
    }

    fn set_rule_enabled(&mut self, rule_id: String, on: bool, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.writing.set_enabled(client, &rule_id, on);
            Effect::None
        });
    }

    /// The first press asks, the second deletes.
    fn delete_rule(&mut self, rule_id: String, cx: &mut Context<Self>) {
        if self.confirm_delete.as_deref() != Some(rule_id.as_str()) {
            self.confirm_delete = Some(rule_id);
            cx.notify();
            return;
        }
        self.confirm_delete = None;
        self.run_pages(cx, move |pages, client| {
            pages.writing.delete(client, &rule_id);
            Effect::None
        });
    }

    fn add_rule(&mut self, cx: &mut Context<Self>) {
        let text = self.inputs.rule_text.read(cx).text().to_string();
        let scope = match &self.add_scope {
            AddScope::All => "all".to_string(),
            AddScope::Existing(scope) => scope.clone(),
            AddScope::Website => {
                let typed = self.inputs.rule_site.read(cx).text().to_string();
                match website_scope(&typed) {
                    Some(scope) => scope,
                    None => {
                        self.local_error = Some("Type a website such as mail.example.com.".into());
                        cx.notify();
                        return;
                    }
                }
            }
        };
        self.local_error = None;
        self.run_pages(cx, move |pages, client| {
            if pages.writing.add(client, &text, &scope) {
                Effect::Clear(Field::RuleText)
            } else {
                Effect::None
            }
        });
    }

    // Pages

    fn memory_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        if let Some(wait) = self.waiting() {
            return wait;
        }
        let form = &self.pages.form;
        // Read-only text, as on the Mac: the model follows the harness.
        let model: Div = line("Model", None, muted("Haiku for Claude Code, each harness's default for the others"));
        let note = MEMORY_NOTE.replace("PET", &self.pet_name());
        let parts = form.host_parts();
        let mut data_rows = Vec::new();
        if let Some(reason) = parts.reason(Control::MemoryExport) {
            data_rows.push(muted(reason).py_2());
        } else {
            let summary = self.pages.memory_summary.clone().unwrap_or_default();
            let export = self.data_button(Action::ExportMemory, ui::palette().text, cx);
            let forget = self.data_button(Action::ForgetMemory, ui::palette().text, cx);
            let mut buttons = div().flex().gap_2();
            for press in [export, forget].into_iter().flatten() {
                buttons = buttons.child(press);
            }
            data_rows.push(line(summary, None, buttons));
            data_rows.extend(self.data_followups(Action::ExportMemory, cx));
            data_rows.extend(self.data_followups(Action::ForgetMemory, cx));
        }
        let open_memory = line(
            format!("Browse and search what {} knows", self.pet_name()),
            None,
            div().flex().items_center().gap_1p5().child(
                button("open-memory", "Open Memory", ui::palette().text)
                    .on_click(cx.listener(|_, _, _, cx| cx.emit(OpenMemory))),
            ),
        );
        let mut learning = vec![
            self.toggle_row("memory.reflect", cx),
            self.toggle_row("memory.learnFromMeetings", cx),
            self.agent_row("memory.reflectAgent", true, cx),
            model,
            self.stepper_row("memory.digestMinutes", cx),
            self.toggle_row("memory.learnFromScreen", cx),
        ];
        if let Some(failure) = self.pages.form.memory_failure() {
            learning.push(div().py_2().text_size(crate::ui::tpx(11.0)).text_color(rgb(ui::palette().warn)).child(failure));
        }
        vec![group(None, vec![open_memory], None), group(
            Some("Learning"),
            learning,
            Some(note),
        ),
        group(Some("Data"), data_rows, Some(MEMORY_DATA_NOTE.to_string()))]
    }

    fn inbox_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        if let Some(wait) = self.waiting() {
            return wait;
        }
        let mut review = vec![
            self.toggle_row("tasks.inboxReview", cx),
            self.stepper_row("tasks.inboxReviewMinutes", cx),
        ];
        review.extend(self.data_button_row(Action::ReviewInbox, ui::palette().text, cx));
        vec![
            group(
                None,
                vec![
                    self.toggle_row("tasks.inboxScan", cx),
                    self.toggle_row("tasks.meetingSuggestions", cx),
                    self.stepper_row("tasks.inboxScanMinutes", cx),
                    self.toggle_row("tasks.inboxScanScreen", cx),
                    self.toggle_row("tasks.inboxScanBubbles", cx),
                ],
                Some(INBOX_SCAN_NOTE.into()),
            ),
            group(None, review, Some(INBOX_REVIEW_NOTE.into())),
        ]
    }

    fn prompts_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        let p = ui::palette();
        let prompts = &self.pages.prompts;
        if !prompts.loaded() {
            return vec![muted("Loading\u{2026}")];
        }
        // The Mac's first card: the note and a pop-up menu of the prompts, titles only.
        let options: Vec<(String, String)> =
            prompts.prompts().iter().map(|prompt| (prompt.id.clone(), prompt.title.clone())).collect();
        let picker = self.select(
            SharedString::from("select-prompt"),
            prompts.selected().unwrap_or(""),
            options,
            true,
            cx,
            |this, prompt_id, cx| this.select_prompt(prompt_id, cx),
        );
        let mut sections = vec![group(
            None,
            vec![
                div()
                    .py_2()
                    .text_size(crate::ui::tpx(12.0))
                    .text_color(rgb(p.muted))
                    .child(PROMPTS_NOTE.replace("PET", &self.pet_name())),
                line("Prompt", None, picker),
            ],
            None,
        )];
        let Some(prompt) = prompts.current() else {
            return sections;
        };
        if let Some(update) = &prompt.update {
            let _ = update;
            let lines: Vec<Div> = prompts
                .changes()
                .iter()
                .map(|change| {
                    div()
                        .text_size(crate::ui::tpx(11.0))
                        .text_color(rgb(if change.removed { p.bad } else { p.good }))
                        .child(change.text())
                })
                .collect();
            sections.push(group(
                Some("A newer default is available"),
                vec![
                    div()
                        .py_2()
                        .flex()
                        .flex_col()
                        .gap_2()
                        .child(div().text_size(crate::ui::tpx(12.0)).child(format!(
                            "{}'s default for this prompt changed in an update. Your text is kept until you choose.",
                            self.pet_name()
                        )))
                        .child(div().flex().flex_col().gap_0p5().font_family(crate::chat_view::MONO).children(lines))
                        .child(
                            div()
                                .flex()
                                .justify_end()
                                .gap_2()
                                .child(
                                    button("keep-mine", "Keep mine", p.text)
                                        .on_click(cx.listener(|this, _, _, cx| this.keep_prompt(cx))),
                                )
                                .child(
                                    button("use-default", "Use new default", p.text)
                                        .on_click(cx.listener(|this, _, _, cx| this.reset_prompt(cx))),
                                ),
                        ),
                ],
                None,
            ));
        }
        let draft = self.prompt_draft(cx);
        let unsaved = prompts.has_unsaved_edit(&draft);
        let can_reset = prompts.can_reset(&draft);
        let state_colour = if prompt.state == PromptState::Updated { p.warn } else { p.muted };
        let mut save = button("save-prompt", "Save", if unsaved { p.text } else { p.muted });
        if unsaved {
            save = save.on_click(cx.listener(|this, _, _, cx| this.save_prompt(cx)));
        }
        let mut reset = button("reset-prompt", "Reset to default", if can_reset { p.text } else { p.muted });
        if can_reset {
            reset = reset.on_click(cx.listener(|this, _, _, cx| this.reset_prompt(cx)));
        }
        let mut editor = div().flex().flex_col().gap_2().py_2().child(
            div()
                .p_3()
                .min_h(px(180.0))
                .rounded_md()
                .bg(crate::ui::field_fill())
                .text_size(crate::ui::tpx(12.0))
                .font_family(crate::chat_view::MONO)
                .text_color(rgb(p.text))
                .child(self.inputs.prompt.clone()),
        );
        if !prompt.placeholders.is_empty() {
            let names: Vec<String> = prompt.placeholders.iter().map(|n| format!("{{{n}}}")).collect();
            editor = editor.child(muted(format!("Placeholders: {}", names.join(", "))));
        }
        editor = editor.child(
            div()
                .flex()
                .items_center()
                .gap_2()
                .child(
                    div()
                        .flex_1()
                        .text_size(crate::ui::tpx(11.0))
                        .text_color(rgb(state_colour))
                        .child(prompt.state.label()),
                )
                .child(reset)
                .child(save),
        );
        sections.push(group_with(Some(SharedString::from(prompt.title.clone())), vec![editor], None));
        sections
    }

    fn writing_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        use ironpet_shell_core::writing_style::{empty_text_for, filter_choices, listed, Filter};
        let p = ui::palette();
        let writing = &self.pages.writing;
        if !writing.loaded() {
            return vec![muted("Loading\u{2026}")];
        }
        let query = self.inputs.rule_query.read(cx).text().to_string();
        let shown = listed(writing.rules(), &self.rule_filter, &query);
        // The first card: the note, the search field and the filter pop-up.
        let mut options: Vec<(String, String)> =
            vec![("every".into(), "Every app and website".into()), ("all".into(), "All apps only".into())];
        options.extend(filter_choices(writing.rules(), &self.rule_filter).into_iter().map(|o| (o.scope, o.name)));
        let chosen = match &self.rule_filter {
            Filter::Every => "every".to_string(),
            Filter::AllApps => "all".to_string(),
            Filter::Scope(scope) => scope.clone(),
        };
        let filter = self.select(SharedString::from("select-rule-filter"), &chosen, options, true, cx, |this, value, cx| {
            this.rule_filter = match value.as_str() {
                "every" => Filter::Every,
                "all" => Filter::AllApps,
                scope => Filter::Scope(scope.to_string()),
            };
            cx.notify();
        });
        let mut sections = vec![group(
            None,
            vec![
                div().py_2().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(WRITING_NOTE),
                div().py_2().flex().items_center().gap_2().child(framed(self.inputs.rule_query.clone())).child(filter),
            ],
            None,
        )];
        // The count and Add Rule... above the list.
        let count = if shown.len() == 1 { "1 rule".to_string() } else { format!("{} rules", shown.len()) };
        sections.push(
            div()
                .flex()
                .items_center()
                .child(div().flex_1().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(count))
                .child(button("add-rule-open", "Add Rule\u{2026}", p.text).on_click(cx.listener(|this, _, _, cx| {
                    this.adding_rule = true;
                    this.add_scope = match this.rule_filter.scope() {
                        scope if scope == "all" => AddScope::All,
                        scope => AddScope::Existing(scope),
                    };
                    cx.notify();
                }))),
        );
        let mut rows: Vec<Div> = Vec::new();
        if shown.is_empty() {
            rows.push(div().py_2().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(empty_text_for(writing.rules(), &query)));
        }
        for (ix, rule) in shown.iter().enumerate() {
            let Some(synced) = self.inputs.rules.get(&rule.id) else {
                continue;
            };
            let (toggle_id, delete_id) = (rule.id.clone(), rule.id.clone());
            let on = rule.enabled;
            let asked = self.confirm_delete.as_deref() == Some(rule.id.as_str());
            let delete = if asked {
                button(SharedString::from(format!("rule-delete-{ix}")), "Delete rule", p.bad)
            } else {
                // The Mac's trash icon, in the dim colour.
                div()
                    .id(SharedString::from(format!("rule-delete-{ix}")))
                    .px_1()
                    .cursor_pointer()
                    .child(glyph("icons/trash.svg", 13.0, p.muted))
            };
            rows.push(
                div()
                    .flex()
                    .items_center()
                    .gap_3()
                    .py_2()
                    .child(
                        div()
                            .flex_1()
                            .min_w(px(0.0))
                            .flex()
                            .flex_col()
                            .gap_0p5()
                            .child(
                                div()
                                    .text_size(crate::ui::tpx(13.0))
                                    .text_color(rgb(if on { p.text } else { p.muted }))
                                    .child(synced.input.clone()),
                            )
                            .child(muted(rule.details())),
                    )
                    .child(
                        ui::switch(SharedString::from(format!("rule-switch-{ix}")), on, true)
                            .on_click(cx.listener(move |this, _, _, cx| {
                                this.set_rule_enabled(toggle_id.clone(), !on, cx)
                            })),
                    )
                    .child(delete.on_click(cx.listener(move |this, _, _, cx| this.delete_rule(delete_id.clone(), cx)))),
            );
        }
        sections.push(group(None, rows, None));
        sections.extend(self.recent_drafts(cx));
        sections
    }

    /// The Mac's Recent drafts section: the latest runs of the reply shortcut, and the details of the one that was pressed.
    fn recent_drafts(&self, cx: &mut Context<Self>) -> Vec<Div> {
        let p = ui::palette();
        let writing = &self.pages.writing;
        let now = self.now.unwrap_or_else(ironpet_shell_core::inbox::now);
        let offset = {
            use chrono::Offset;
            chrono::Local::now().offset().fix().local_minus_utc()
        };
        let mut sections = Vec::new();
        if let Some(open) = self.draft_open.and_then(|id| writing.drafts.iter().find(|d| d.id == id)) {
            let block = |title: &'static str, text: String| {
                div()
                    .py_2()
                    .flex()
                    .flex_col()
                    .gap_1p5()
                    .child(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(title))
                    .child(
                        div()
                            .p_2()
                            .rounded_md()
                            .bg(crate::ui::field_fill())
                            .text_size(crate::ui::tpx(11.0))
                            .font_family(crate::chat_view::MONO)
                            .whitespace_normal()
                            .child(text),
                    )
            };
            let title = format!(
                "{} \u{b7} {}",
                open.app_name,
                ironpet_shell_core::inbox::long_time(&open.time, offset, false)
            );
            sections.push(group_with(
                Some(SharedString::from(title)),
                vec![
                    block("Prompt", open.prompt.clone()),
                    block("Answer", open.answer_text()),
                    div().py_2().flex().justify_end().child(button("draft-done", "Done", p.text).on_click(cx.listener(
                        |this, _, _, cx| {
                            this.draft_open = None;
                            cx.notify();
                        },
                    ))),
                ],
                None,
            ));
        }
        let mut rows: Vec<Div> = Vec::new();
        if let Some(reason) = &writing.drafts_error {
            rows.push(div().py_2().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(reason.clone()));
        } else if writing.drafts.is_empty() {
            rows.push(div().py_2().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(
                "No drafts kept. With screen capture on, each run of the reply shortcut shows up here.",
            ));
        }
        for draft in &writing.drafts {
            let id = draft.id;
            let written = draft.outcome == "written";
            rows.push(
                pressable(
                    SharedString::from(format!("draft-{id}")),
                    div()
                        .py_2()
                        .flex()
                        .items_center()
                        .gap_3()
                        .child(
                            div()
                                .flex_1()
                                .min_w(px(0.0))
                                .flex()
                                .flex_col()
                                .gap_0p5()
                                .child(
                                    div()
                                        .text_size(crate::ui::tpx(13.0))
                                        .text_color(rgb(if written { p.text } else { p.muted }))
                                        .child(draft.summary()),
                                )
                                .child(muted(draft.details(now))),
                        )
                        .child(glyph("icons/chevron-right.svg", 11.0, p.muted)),
                    cx.listener(move |this, _, _, cx| {
                        this.draft_open = Some(id);
                        cx.notify();
                    }),
                ),
            );
        }
        let note = (writing.drafts_error.is_none()).then(|| {
            format!(
                "The latest {} runs, with the prompt ironpet sent and the agent's answer. They are stored on the host with the screen capture data, and follow its retention and Delete all.",
                if writing.drafts_limit > 0 { writing.drafts_limit } else { 50 }
            )
        });
        sections.push(group(Some("Recent drafts"), rows, note));
        sections
    }

    /// The Mac's Add Rule sheet, drawn in a modal overlay by `SettingsView::render`: the text, where it applies, Cancel and Add.
    pub(super) fn add_rule_card(&self, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let writing = &self.pages.writing;
        let mut options: Vec<(String, String)> = vec![("all".into(), "All apps".into())];
        options.extend(writing.options().into_iter().map(|o| (o.scope, o.name)));
        options.push(("typed".into(), "Another website\u{2026}".into()));
        let chosen = match &self.add_scope {
            AddScope::All => "all".to_string(),
            AddScope::Existing(scope) => scope.clone(),
            AddScope::Website => "typed".to_string(),
        };
        let scope = self.select(SharedString::from("select-add-scope"), &chosen, options, true, cx, |this, value, cx| {
            this.add_scope = match value.as_str() {
                "all" => AddScope::All,
                "typed" => AddScope::Website,
                scope => AddScope::Existing(scope.to_string()),
            };
            cx.notify();
        });
        let mut rows = vec![
            stacked("Rule", None, div().flex().child(framed(self.inputs.rule_text.clone()))),
            line("For", None, scope),
        ];
        if self.add_scope == AddScope::Website {
            rows.push(stacked("Website", None, div().flex().child(framed(self.inputs.rule_site.clone()))));
        }
        if let Some(message) = writing.message() {
            rows.push(div().py_2().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.warn)).child(message.to_string()));
        }
        rows.push(
            div()
                .py_2()
                .flex()
                .justify_end()
                .gap_2()
                .child(button("add-rule-cancel", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| {
                    this.adding_rule = false;
                    cx.notify();
                })))
                .child(button("add-rule", "Add", p.text).on_click(cx.listener(|this, _, _, cx| this.add_rule(cx)))),
        );
        group(Some("Add Rule"), rows, None)
    }

    fn voice_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        if let Some(wait) = self.waiting() {
            return wait;
        }
        let p = ui::palette();
        let form = &self.pages.form;
        let server = form.text("voice.provider") != Some("onDevice");
        let models_ready = self.pages.models.state.as_ref().is_some_and(|s| s.ready);
        let in_use = ironpet_shell_core::speech_models::in_use_text(!server, models_ready, form.text("voice.baseUrl").unwrap_or(""));
        let current = form.text("voice.provider").map(str::to_string);
        let mut providers = Vec::new();
        for (key, label, value) in [("host", "On the host", "onDevice"), ("server", "A speech server", "server")] {
            providers.push(
                segment(id("provider", key), label, current.as_deref() == Some(value), true).on_click(cx.listener(
                    move |this, _, _, cx| {
                        this.run_pages(cx, move |pages, client| {
                            pages.form.set(client, "voice.provider", value.into());
                            Effect::None
                        })
                    },
                )),
            );
        }
        let mut sections = vec![
            group_with(
                Some(format!("Talk to {}", self.pet_name()).into()),
                vec![
                    self.toggle_row("voice.enabled", cx),
                    self.shortcut_link_row(Shortcut::Voice, cx),
                    self.shortcut_link_row(Shortcut::Dictation, cx),
                    self.toggle_row("voice.holdToTalk", cx),
                    self.toggle_row("voice.removeFillerWords", cx),
                ],
                Some(VOICE_NOTE.to_string()),
            ),
        ];
        if let Some(text) = self.permissions.voice_line() {
            let p = ui::palette();
            sections.insert(
                0,
                group(
                    None,
                    vec![pressable(
                        "microphone-status",
                        line(text, None, div().flex().items_center().gap_1().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.bad)).child("Open Permissions")),
                        cx.listener(|this, _, _, cx| this.open_tab(SettingsTab::Permissions, cx)),
                    )],
                    None,
                ),
            );
        }
        sections.push(self.speech_group(cx));
        sections.push(self.spoken_group(cx));
        sections.push(self.words_group(cx));
        sections.push(self.models_group(vec![line("Voice runs on", None, segmented(providers)), muted(in_use).py_2()], !server, cx));
        if server {
            let key_set = form.voice_key_set();
            // With the server's list of keys the key is picked from the drop-down. Without it the paste field stays.
            let key_row = match self.api_key_picker("voice", "API key", cx) {
                Some(picker) => picker,
                None => {
                    let mut key_row = div()
                        .flex()
                        .gap_2()
                        .child(framed(self.inputs.stored_voice_key.clone()))
                        .child(
                            button("save-voice-key", "Save", p.text)
                                .on_click(cx.listener(|this, _, _, cx| this.save_voice_key(cx))),
                        );
                    if key_set {
                        key_row = key_row.child(
                            button("remove-voice-key", "Remove", p.bad)
                                .on_click(cx.listener(|this, _, _, cx| this.remove_voice_key(cx))),
                        );
                    }
                    let key_help = if key_set { "A key is saved on the host. Paste a new one to replace it." } else { "No key is saved. A local server needs none." };
                    stacked("API key", Some(key_help), key_row)
                }
            };
            sections.push(group(
                Some("Server"),
                vec![
                    self.text_row("voice.baseUrl", &self.inputs.voice_url.input, true, cx),
                    self.text_row("voice.model", &self.inputs.voice_model.input, true, cx),
                    self.text_row("speech.model", &self.inputs.speech_model.input, true, cx),
                    key_row,
                ]
                .into_iter()
                .chain(self.data_rows(Action::TestVoice, "Connection", p.text, cx))
                .collect(),
                Some(SERVER_NOTE.to_string()),
            ));
        }
        sections
    }

    /// Speech models: where voice runs, the models with their sizes and progress, the engine and the dictation language.
    fn models_group(&self, head: Vec<Div>, show_models: bool, cx: &mut Context<Self>) -> Div {
        use ironpet_shell_core::speech_models as sm;
        let p = ui::palette();
        let model = &self.pages.models;
        let mut rows = head;
        if !show_models {
            rows.push(self.manage_models_row(cx));
            return group(Some("Speech models"), rows, None);
        }
        let Some(state) = model.state.clone() else {
            let reason = model.error.clone().unwrap_or_else(|| "On-device speech models are not available on this host.".into());
            rows.push(muted(reason).py_2());
            rows.push(self.manage_models_row(cx));
            return group(Some("Speech models"), rows, None);
        };
        if !state.supported {
            rows.push(div().py_2().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.warn)).child(state.message.clone().unwrap_or_default()));
        }
        if state.preparing {
            rows.push(muted("Preparing Whisper for this device…").py_2());
        }
        let engines: Vec<(String, String)> = state.engines.iter().map(|e| (e.id.clone(), e.name.clone())).collect();
        let chosen = form_text(&self.pages.form, "voice.transcriptionModel", "parakeet-ultra");
        // A choice the server does not list falls back to its first engine: Parakeet on a Mac, Whisper Small on a Windows or Linux server.
        let chosen = if engines.iter().any(|(id, _)| *id == chosen) { chosen } else { engines.first().map_or_else(|| "parakeet-ultra".to_string(), |(id, _)| id.clone()) };
        let engine = self.select(SharedString::from("select-engine"), &chosen, engines, true, cx, |this, value, cx| {
            this.run_pages(cx, move |pages, client| {
                pages.form.set(client, "voice.transcriptionModel", serde_json::Value::String(value.clone()));
                pages.models.warm_up(client, &value);
                Effect::None
            })
        });
        rows.push(line("Speech to text engine", None, engine));
        rows.push(self.manage_models_row(cx));
        group(Some("Speech models"), rows, Some(sm::MODELS_NOTE.to_string()))
    }

    /// The pet talks back: the voice, the speed and a preview of both.
    fn speech_group(&self, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let form = &self.pages.form;
        let name = self.pet_name();
        let voice = form.text("speech.voice").unwrap_or("").to_string();
        let voices = &self.pages.voice.voices;
        let voice_row = if voices.is_empty() {
            self.text_row("speech.voice", &self.inputs.speech_voice.input, true, cx)
        } else {
            let mut options: Vec<(String, String)> = voices.iter().map(|v| (v.id.clone(), if v.label.is_empty() { v.id.clone() } else { v.label.clone() })).collect();
            // The saved voice shows even when the server does not list it.
            if !voice.is_empty() && !options.iter().any(|(id, _)| *id == voice) {
                options.insert(0, (voice.clone(), voice.clone()));
            }
            let menu = self.select(SharedString::from("select-voice"), &voice, options, true, cx, |this, value, cx| {
                this.run_pages(cx, move |pages, client| {
                    pages.form.set(client, "speech.voice", serde_json::Value::String(value));
                    Effect::None
                })
            });
            line("Voice", None, menu)
        };
        let speed = form.float("speech.speed").unwrap_or(1.0);
        let up = cx.listener(|this, _, _, cx| this.step_speed(true, cx));
        let down = cx.listener(|this, _, _, cx| this.step_speed(false, cx));
        let speed_row = line(
            "Speed",
            None,
            div()
                .flex()
                .items_center()
                .gap_2()
                .child(div().text_size(crate::ui::tpx(12.0)).min_w(px(40.0)).flex().justify_end().child(ironpet_shell_core::voice_page::speed_text(speed)))
                .child(stepper("stepper-speed".into(), true, up, down)),
        );
        let playing = self.speaker.as_ref().is_some_and(crate::voice_io::Speaker::playing);
        let preview = if playing {
            button("stop-preview", "Stop", p.text).on_click(cx.listener(|this, _, _, cx| this.stop_preview(cx)))
        } else {
            button("preview-voice", "Preview", p.text).on_click(cx.listener(|this, _, _, cx| this.preview_voice(cx)))
        };
        let mut rows = vec![voice_row, speed_row, line("Preview", None, preview)];
        if let Some(result) = &self.pages.voice.preview {
            rows.push(div().py_1().text_size(crate::ui::tpx(11.0)).text_color(rgb(if result.ok { p.good } else { p.bad })).child(result.message.clone()));
        }
        div()
            .flex()
            .flex_col()
            .gap_2()
            .child(
                div()
                    .text_size(crate::ui::tpx(12.0))
                    .font_weight(gpui::FontWeight::SEMIBOLD)
                    .text_color(rgb(p.text))
                    .child(format!("{name} talks back")),
            )
            .child(group(None, rows, Some(ironpet_shell_core::voice_page::SPEECH_NOTE.to_string())))
    }

    /// The personal word list: a term and how it tends to come out wrong.
    fn words_group(&self, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let mut rows = Vec::new();
        for word in &self.pages.voice.words {
            let Some((term, forms)) = self.inputs.words.get(&word.id) else { continue };
            let id_value = word.id.clone();
            rows.push(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .py_2()
                    .child(div().flex_1().child(framed(term.input.clone())))
                    .child(div().flex_1().child(framed(forms.input.clone())))
                    .child(
                        button(id("remove-word", &word.id), "Remove", p.bad)
                            .on_click(cx.listener(move |this, _, _, cx| this.remove_word(id_value.clone(), cx))),
                    ),
            );
        }
        let can_add = !self.inputs.new_word.read(cx).text().trim().is_empty();
        rows.push(
            div()
                .flex()
                .items_center()
                .gap_2()
                .py_2()
                .child(div().flex_1().child(framed(self.inputs.new_word.clone())))
                .child(div().flex_1().child(framed(self.inputs.new_misheard.clone())))
                .child(
                    button("add-word", "Add", if can_add { p.text } else { p.muted })
                        .on_click(cx.listener(|this, _, _, cx| this.add_word(cx))),
                ),
        );
        group(Some("Word list"), rows, Some(ironpet_shell_core::voice_page::WORDS_NOTE.to_string()))
    }

    // Meetings: speakers, stored voices and Keep recordings

    fn meeting_act(&mut self, action: MeetingAction, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.meetings.act(client, &action);
            Effect::None
        });
    }

    /// Names a speaker of the last meeting with what was typed in its field.
    /// Who records when Start is pressed, and the server's name for the texts.
    fn meeting_route(&self, cx: &Context<Self>) -> (ironpet_shell_core::meeting_recorder::Route, String, Option<String>) {
        use ironpet_shell_core::meeting_recorder::{route, RouteInputs};
        #[cfg(feature = "previews")]
        if let Some((server, on)) = &self.preview_meetings {
            let found = if *on { ironpet_shell_core::meeting_recorder::Route::ThisComputerRecords } else { ironpet_shell_core::meeting_recorder::Route::Off };
            return (found, server.clone(), Some("preview".into()));
        }
        let state = self.state.read(cx);
        let Some(setup) = state.setup.as_ref() else {
            return (ironpet_shell_core::meeting_recorder::Route::ServerRecords, String::new(), None);
        };
        let key = ironpet_shell_core::device_tools::service::global().pairing_key();
        let live = &self.pages.live.state;
        let found = route(RouteInputs {
            same_computer: setup.same_computer(),
            server_records_itself: cfg!(target_os = "macos"),
            switch_on: key.as_deref().is_some_and(|k| meetings_switch().is_some_and(|s| s.is_on(k))),
            server_state_known: !live.phase.is_empty(),
            server_takes_tracks: live.client_recording,
        });
        (found, setup.host_name.clone(), key)
    }

    /// A Start button. The first one on this computer shows the notice and sends nothing.
    fn press_start_meeting(&mut self, app: Option<&'static str>, cx: &mut Context<Self>) {
        use ironpet_shell_core::meeting_recorder::{press_start, Press, Route};
        self.meeting_refusal = None;
        self.meeting_switch_flash = false;
        let shown = self.state.read(cx).setup.as_ref().is_some_and(|s| s.settings.load().meeting_consent_shown);
        let (route, name, _) = self.meeting_route(cx);
        match press_start(route, &name, shown) {
            Press::Refuse(text) => self.meeting_refusal = Some((text, route == Route::Off)),
            Press::NeedsConsent => self.meeting_consent = Some(app),
            Press::Start(_) => return self.start_meeting(app, cx),
        }
        cx.notify();
    }

    fn confirm_meeting_consent(&mut self, app: Option<&'static str>, cx: &mut Context<Self>) {
        if let Some(setup) = self.state.read(cx).setup.clone() {
            setup.settings.update(|s| s.meeting_consent_shown = true);
        }
        self.meeting_consent = None;
        self.start_meeting(app, cx);
    }

    fn start_meeting(&mut self, app: Option<&'static str>, cx: &mut Context<Self>) {
        use ironpet_shell_core::meeting_recorder::Route;
        let (route, name, key) = self.meeting_route(cx);
        if route == Route::ThisComputerRecords {
            let (Some(setup), Some(key)) = (self.state.read(cx).setup.clone(), key) else { return };
            let request = crate::meeting_client::Start {
                client: setup.client.clone(),
                key,
                server_name: name,
                app: app.map(str::to_string),
                running: crate::meeting_client::running_apps(),
                choice: None,
            };
            let again = request.clone();
            let task = cx.background_spawn(async move { crate::meeting_client::start(request) });
            cx.spawn(async move |this, cx| {
                let result = task.await;
                let _ = this.update(cx, |this, cx| {
                    this.meeting_refusal = None;
                    match result {
                        Ok(()) => {}
                        // The app's own audio cannot be recorded here. The card asks which of the other ways to use, and records nothing
                        // until the person picks one.
                        Err(crate::meeting_client::StartError::Choose { line, offers }) => crate::call_offer_view::choose(cx, again, line, offers),
                        Err(crate::meeting_client::StartError::Message(text)) => this.meeting_refusal = Some((text, false)),
                    }
                    cx.notify();
                });
            })
            .detach();
            return;
        }
        self.run_pages(cx, move |pages, client| {
            pages.live.start(client, app);
            pages.live.refresh(client);
            Effect::None
        });
    }

    /// The switch "Record meetings on this computer". It writes `device-meetings.json` for the current pairing.
    fn toggle_meetings_here(&mut self, cx: &mut Context<Self>) {
        let key = ironpet_shell_core::device_tools::service::global().pairing_key();
        let (Some(key), Some(store)) = (key, meetings_switch()) else {
            self.local_error = Some("There is no pairing to turn this on for.".into());
            return cx.notify();
        };
        let on = store.is_on(&key);
        self.local_error = store.set(&key, !on).err().map(|e| format!("Could not change the switch: {e}"));
        self.meeting_refusal = None;
        self.meeting_switch_flash = false;
        cx.notify();
    }

    fn name_speaker(&mut self, id: i64, cx: &mut Context<Self>) {
        let Some(input) = self.inputs.speaker_names.get(&id) else { return };
        let name = input.read(cx).text().trim().to_string();
        if !name.is_empty() {
            self.meeting_act(MeetingAction::Name { speaker: id, name }, cx);
        }
    }

    /// Plays or stops the clip of a speaker. The host cuts the clip and this computer plays it.
    fn play_clip(&mut self, id: i64, cx: &mut Context<Self>) {
        let playing = self.speaker.as_ref().is_some_and(crate::voice_io::Speaker::playing);
        self.speaker = None;
        if playing && self.clip_speaker == Some(id) {
            self.clip_speaker = None;
            cx.notify();
            return;
        }
        self.clip_speaker = Some(id);
        self.run_pages(cx, move |pages, client| match PagesHost::meeting_clip(client, id) {
            Ok(wav) => {
                pages.meetings.error = None;
                Effect::Play(vec![wav])
            }
            Err(e) => {
                pages.meetings.error = Some(e);
                Effect::None
            }
        });
    }

    fn begin_voice_rename(&mut self, id: String, name: &str, cx: &mut Context<Self>) {
        self.inputs.voice_rename.update(cx, |i, cx| i.set_text(name, cx));
        self.voice_renaming = Some(id);
        self.pages.meetings.error = None;
        cx.notify();
    }

    fn commit_voice_rename(&mut self, cx: &mut Context<Self>) {
        let Some(id) = self.voice_renaming.clone() else { return };
        let name = self.inputs.voice_rename.read(cx).text().trim().to_string();
        self.run_pages(cx, move |pages, client| {
            // A refusal (an empty name, a name another voice has) stays open for another try.
            let done = pages.meetings.act(client, &MeetingAction::RenameVoice { id: id.clone(), name });
            if done { Effect::None } else { Effect::KeepRenaming(id) }
        });
        self.voice_renaming = None;
    }

    /// "Copy voice key": the host sends the key over the authenticated connection and it goes on this computer's clipboard.
    fn copy_voice_key(&mut self, cx: &mut Context<Self>) {
        self.run_pages(cx, |pages, client| match pages.meetings.voice_key(client) {
            Ok(key) => {
                pages.meetings.error = None;
                Effect::CopyText(key)
            }
            Err(e) => {
                pages.meetings.error = Some(e);
                Effect::None
            }
        });
    }

    /// "Enter voice key": sends what was pasted. The host opens the voices it fits and answers the new state.
    fn enter_voice_key(&mut self, cx: &mut Context<Self>) {
        let key = self.inputs.stored_voice_key.read(cx).text().trim().to_string();
        if key.is_empty() {
            return;
        }
        self.run_pages(cx, move |pages, client| {
            if pages.meetings.act(client, &MeetingAction::EnterVoiceKey(key)) { Effect::VoiceKeyTaken } else { Effect::None }
        });
    }

    fn press_forget_all_voices(&mut self, cx: &mut Context<Self>) {
        if !self.voices_confirm {
            self.voices_confirm = true;
            cx.notify();
            return;
        }
        self.voices_confirm = false;
        self.meeting_act(MeetingAction::ForgetAllVoices, cx);
    }

    /// The Mac's "Who is this?" section: each unnamed voice of the last meeting with a clip, a line it said and a field for its name.
    fn speaker_list_group(&self, cx: &mut Context<Self>) -> Option<Div> {
        let state = self.pages.meetings.state.as_ref().filter(|s| !s.speakers.is_empty())?;
        let p = ui::palette();
        let mut rows = vec![div().py_2().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child("Who is this?")];
        for speaker in &state.speakers {
            let sid = speaker.id;
            let playing = self.clip_speaker == Some(sid) && self.speaker.as_ref().is_some_and(crate::voice_io::Speaker::playing);
            let mut play = div()
                .id(id("play-speaker", &sid.to_string()))
                .px_1()
                .opacity(if speaker.has_clip { 1.0 } else { 0.4 })
                .child(glyph(if playing { "icons/pause.svg" } else { "icons/play.svg" }, 12.0, p.text));
            if speaker.has_clip {
                play = play.cursor_pointer().tooltip(ui::tooltip("Play a few seconds of this voice")).on_click(cx.listener(move |this, _, _, cx| this.play_clip(sid, cx)));
            }
            let mut card = div()
                .flex()
                .flex_col()
                .gap_1p5()
                .p_2()
                .my_1()
                .rounded_md()
                .bg(crate::ui::field_fill())
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap_2()
                        .child(play)
                        .child(div().text_size(crate::ui::tpx(11.0)).font_weight(gpui::FontWeight::MEDIUM).child(speaker.title())),
                );
            if let Some(line) = &speaker.line {
                card = card.child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(format!("\u{201C}{line}\u{201D}")));
            }
            if let Some(suggestion) = &speaker.suggestion {
                let named = suggestion.clone();
                card = card.child(
                    div()
                        .flex()
                        .items_center()
                        .gap_2()
                        .child(div().text_size(crate::ui::tpx(12.0)).child(format!("Is this {suggestion}?")))
                        .child(
                            button(id("speaker-yes", &sid.to_string()), "Yes", p.text)
                                .on_click(cx.listener(move |this, _, _, cx| this.meeting_act(MeetingAction::Name { speaker: sid, name: named.clone() }, cx))),
                        ),
                );
            }
            let Some(input) = self.inputs.speaker_names.get(&sid) else { continue };
            let typed = input.read(cx).text().to_string();
            let mut save = button(id("speaker-save", &sid.to_string()), "Save", if typed.trim().is_empty() { p.muted } else { p.text });
            if !typed.trim().is_empty() {
                save = save.on_click(cx.listener(move |this, _, _, cx| this.name_speaker(sid, cx)));
            }
            let menu = self.icon_menu(
                SharedString::from(format!("menu-speaker-{sid}")),
                "icons/ellipsis.svg",
                vec![("ignore".into(), "Ignore".into()), ("mixed".into(), "Two people mixed".into())],
                cx,
                move |this, value, cx| this.meeting_act(MeetingAction::Dismiss { speaker: sid, mixed: value == "mixed" }, cx),
            );
            card = card.child(div().flex().items_center().gap_2().child(div().flex_1().child(framed(input.clone()))).child(save).child(menu));
            let matches = state.matches(&typed);
            if !matches.is_empty() {
                let mut chips = div().flex().flex_wrap().gap_1();
                for (ix, person) in matches.into_iter().enumerate() {
                    let named = person.clone();
                    chips = chips.child(
                        button(SharedString::from(format!("speaker-name-{sid}-{ix}")), person, p.text)
                            .on_click(cx.listener(move |this, _, _, cx| this.meeting_act(MeetingAction::Name { speaker: sid, name: named.clone() }, cx))),
                    );
                }
                card = card.child(chips);
            }
            rows.push(card);
        }
        if state.can_regenerate_summary {
            let mut again = button("regenerate-summary", "Regenerate summary", if state.regenerating_summary { p.muted } else { p.text })
                .tooltip(ui::tooltip(meeting_page::REGENERATE_HELP));
            if !state.regenerating_summary {
                again = again.on_click(cx.listener(|this, _, _, cx| this.meeting_act(MeetingAction::RegenerateSummary, cx)));
            }
            rows.push(
                div()
                    .py_2()
                    .flex()
                    .items_center()
                    .gap_3()
                    .child(div().flex_1().child(muted(meeting_page::NO_SUMMARY_NAMES)))
                    .child(again),
            );
        }
        Some(group(None, rows, Some(meeting_page::SPEAKER_LIST_NOTE.to_string())))
    }

    /// Recognise speakers: the switch, then the stored voices with Rename and Forget, and Forget all voices.
    fn recognise_speakers_group(&self, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let mut rows = vec![self.toggle_row("meetings.recogniseSpeakers", cx)];
        let model = &self.pages.meetings;
        if let Some(state) = &model.state {
            if state.voices_locked {
                rows.push(
                    div()
                        .py_2()
                        .flex()
                        .items_center()
                        .gap_3()
                        .child(div().flex_1().child(muted(meeting_page::LOCKED_NOTE)))
                        .child(button("voices-retry", "Try again", p.text).on_click(cx.listener(|this, _, _, cx| {
                            this.run_pages(cx, |pages, client| {
                                pages.meetings.load(client);
                                Effect::None
                            });
                            cx.notify();
                        }))),
                );
            }
            if state.unreadable_voices > 0 {
                let mut note = div().py_2().flex().flex_col().gap_1().child(muted(meeting_page::unreadable_note(state.unreadable_voices))).child(muted(meeting_page::KEY_STEPS));
                note = note.child(
                    div().flex().gap_2().child(
                        button("voice-key-enter", "Enter voice key", p.text).on_click(cx.listener(|this, _, _, cx| {
                            this.voice_key_open = !this.voice_key_open;
                            cx.notify();
                        })),
                    ),
                );
                rows.push(note);
                if self.voice_key_open {
                    rows.push(
                        div()
                            .py_2()
                            .flex()
                            .items_center()
                            .gap_2()
                            .child(div().flex_1().child(framed(self.inputs.stored_voice_key.clone())))
                            .child(button("voice-key-open", "Open voices", p.text).on_click(cx.listener(|this, _, _, cx| this.enter_voice_key(cx)))),
                    );
                }
            }
            for voice in &state.voices {
                let (rename_id, forget_id, name) = (voice.id.clone(), voice.id.clone(), voice.name.clone());
                let renaming = self.voice_renaming.as_deref() == Some(voice.id.as_str());
                let mut row = div().py_2().flex().items_center().gap_2();
                if renaming {
                    row = row
                        .child(div().flex_1().child(framed(self.inputs.voice_rename.clone())))
                        .child(button(id("voice-save", &voice.id), "Save", p.text).on_click(cx.listener(|this, _, _, cx| this.commit_voice_rename(cx))))
                        .child(button(id("voice-cancel", &voice.id), "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| {
                            this.voice_renaming = None;
                            this.pages.meetings.error = None;
                            cx.notify();
                        })));
                } else {
                    row = row
                        .child(div().flex_1().min_w(px(0.0)).overflow_hidden().whitespace_nowrap().text_ellipsis().text_size(crate::ui::tpx(12.0)).child(voice.name.clone()))
                        .child(muted(voice.detail()))
                        .child(
                            button(id("voice-rename", &voice.id), "Rename", p.text)
                                .on_click(cx.listener(move |this, _, _, cx| this.begin_voice_rename(rename_id.clone(), &name, cx))),
                        );
                }
                row = row.child(
                    button(id("voice-forget", &voice.id), "Forget this voice", p.text)
                        .on_click(cx.listener(move |this, _, _, cx| this.meeting_act(MeetingAction::ForgetVoice(forget_id.clone()), cx))),
                );
                rows.push(row);
            }
            if let Some(error) = &model.error {
                rows.push(div().py_1().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.bad)).child(error.clone()));
            }
            if state.has_voice_file || !state.voices.is_empty() {
                rows.push(
                    div().py_2().flex().child(
                        button("voice-key-copy", "Copy voice key", p.text)
                            .tooltip(ui::tooltip("Copies the key that opens the stored voices, to enter it on another computer."))
                            .on_click(cx.listener(|this, _, _, cx| this.copy_voice_key(cx))),
                    ),
                );
            }
            let any = !state.voices.is_empty() || state.has_voice_file;
            let mut forget = button("forget-all-voices", "Forget all voices", if any { p.bad } else { p.muted });
            if any {
                forget = forget.on_click(cx.listener(|this, _, _, cx| this.press_forget_all_voices(cx)));
            }
            rows.push(div().py_2().flex().child(forget));
            if self.voices_confirm {
                rows.push(
                    div()
                        .flex()
                        .items_center()
                        .gap_2()
                        .py_2()
                        .child(
                            div()
                                .flex_1()
                                .flex()
                                .flex_col()
                                .gap_0p5()
                                .child(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(meeting_page::FORGET_ALL_TITLE))
                                .child(muted(meeting_page::forget_all_message(state.unreadable_voices))),
                        )
                        .child(button("forget-all-go", "Forget all voices", p.bad).on_click(cx.listener(|this, _, _, cx| this.press_forget_all_voices(cx))))
                        .child(button("forget-all-cancel", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| {
                            this.voices_confirm = false;
                            cx.notify();
                        }))),
                );
            }
        } else if let Some(error) = &model.error {
            rows.push(muted(error.clone()).py_2());
        }
        group(None, rows, Some(SPEAKERS_NOTE.to_string()))
    }

    /// Keep recordings: how long a device keeps the audio of a meeting.
    fn keep_recordings_group(&self, cx: &mut Context<Self>) -> Div {
        let model = &self.pages.meetings;
        let row = match &model.state {
            Some(state) if !state.keep_options.is_empty() => {
                let options: Vec<(String, String)> = state.keep_options.iter().map(|o| (o.id.clone(), o.label.clone())).collect();
                let menu = self.select(SharedString::from("select-keep-recordings"), &state.keep_recordings, options, true, cx, |this, value, cx| {
                    this.meeting_act(MeetingAction::KeepRecordings(value), cx)
                });
                line("Keep recordings", None, menu)
            }
            _ => muted(model.error.clone().unwrap_or_else(|| "Keep recordings is not available on this host.".into())).py_2(),
        };
        group(None, vec![row], Some(meeting_page::KEEP_NOTE.to_string()))
    }

    fn meetings_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        if let Some(wait) = self.waiting() {
            return wait;
        }
        let name = self.pet_name();
        let model = self.text_row("meetings.summaryModel", &self.inputs.summary_model.input, true, cx);
        // The switches below save on any host. A host without recording says so where the Mac shows its status.
        let status = self.pages.form.host_parts().reason(Control::MeetingStatus).map(|reason| {
            group(Some("Recording"), vec![muted(reason).py_2()], None)
        });
        let mut sections: Vec<Div> = status.into_iter().collect();
        sections.extend(self.speaker_list_group(cx));
        let p = ui::palette();
        let ignored = self.pages.form.list("meetings.ignoredMicApps");
        let mut ignore_rows: Vec<Div> = Vec::new();
        if ignored.is_empty() {
            ignore_rows.push(muted("No apps added.").py_2());
        }
        for (ix, entry) in ignored.into_iter().enumerate() {
            let removed = entry.clone();
            ignore_rows.push(line(
                entry,
                None,
                div()
                    .id(SharedString::from(format!("unignore-{ix}")))
                    .px_1()
                    .cursor_pointer()
                    .child(glyph("icons/minus-circle.svg", 14.0, p.muted))
                    .on_click(cx.listener(move |this, _, _, cx| {
                        let removed = removed.clone();
                        this.run_pages(cx, move |pages, client| {
                            pages.form.unignore_mic_app(client, &removed);
                            Effect::None
                        })
                    })),
            ));
        }
        let typed = !self.inputs.ignore_app.read(cx).text().trim().is_empty();
        let mut add = button("ignore-app", "Add", if typed { p.text } else { p.muted });
        if typed {
            add = add.on_click(cx.listener(|this, _, _, cx| this.ignore_app(cx)));
        }
        ignore_rows.push(
            div().py_2().flex().items_center().gap_2().child(framed(self.inputs.ignore_app.clone())).child(add),
        );
        let mut start_rows = Vec::new();
        let (route, server_name, key) = self.meeting_route(cx);
        let entries = self.pages.live.state.start_entries_for(self.pages.form.bool("meetings.enabled"), route, crate::meeting_client::recording());
        for (ix, entry) in entries.into_iter().enumerate() {
            let app = entry.app;
            start_rows.push(
                div().py_2().flex().items_center().child(
                    button(SharedString::from(format!("start-meeting-{ix}")), entry.label, ui::palette().text).on_click(cx.listener(move |this, _, _, cx| {
                        this.press_start_meeting(app, cx);
                    })),
                ),
            );
        }
        if let Some(app) = self.meeting_consent {
            let p = ui::palette();
            start_rows.push(
                div()
                    .py_2()
                    .flex()
                    .flex_col()
                    .gap_2()
                    .child(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(meeting_live::CONSENT_TITLE))
                    .child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(meeting_live::CONSENT_BODY))
                    .child(
                        div()
                            .flex()
                            .gap_2()
                            .child(button("meeting-consent-yes", meeting_live::CONSENT_CONFIRM, p.text).on_click(cx.listener(move |this, _, _, cx| {
                                this.confirm_meeting_consent(app, cx);
                            })))
                            .child(button("meeting-consent-no", meeting_live::CONSENT_CANCEL, p.muted).on_click(cx.listener(|this, _, _, cx| {
                                this.meeting_consent = None;
                                cx.notify();
                            }))),
                    ),
            );
        }
        if let Some((text, with_button)) = self.meeting_refusal.clone() {
            let mut row = div().py_1().flex().items_center().gap_2().child(
                div().flex_1().text_size(crate::ui::tpx(11.0)).text_color(rgb(ui::palette().warn)).child(SharedString::from(text)),
            );
            if with_button {
                row = row.child(button("show-meetings-switch", "Show the switch", ui::palette().text).on_click(cx.listener(|this, _, _, cx| {
                    this.meeting_switch_flash = true;
                    cx.notify();
                })));
            }
            start_rows.push(row);
        }
        if let Some(error) = &self.pages.live.error {
            start_rows.push(div().py_1().text_size(crate::ui::tpx(11.0)).text_color(rgb(ui::palette().warn)).child(error.clone()));
        }
        if let Some(local) = crate::meeting_client::status() {
            let text = ironpet_shell_core::meeting_recorder::place_text(&local.server_name);
            start_rows.push(div().py_1().text_size(crate::ui::tpx(11.0)).text_color(rgb(ui::palette().text)).child(SharedString::from(text)));
        }
        if let Some(text) = crate::meeting_client::waiting_text(&server_name) {
            start_rows.push(div().py_1().text_size(crate::ui::tpx(11.0)).text_color(rgb(ui::palette().muted)).child(SharedString::from(text)));
        }
        if !start_rows.is_empty() {
            sections.push(group(None, start_rows, None));
        }
        // The switch is drawn when the server is on another computer. A server on this computer has no such switch: Meeting transcripts
        // below is its switch.
        #[allow(unused_mut)]
        let mut here = self.state.read(cx).setup.as_ref().is_some_and(|s| !s.same_computer());
        #[allow(unused_mut)]
        let mut on = key.as_deref().is_some_and(|k| meetings_switch().is_some_and(|s| s.is_on(k)));
        #[cfg(feature = "previews")]
        if let Some((_, preview_on)) = &self.preview_meetings {
            here = true;
            on = *preview_on;
        }
        if here {
            let mut row = line(
                ironpet_shell_core::meeting_recorder::SWITCH_LABEL,
                None,
                ui::switch("meetings-here", on, true).on_click(cx.listener(|this, _, _, cx| this.toggle_meetings_here(cx))),
            );
            if self.meeting_switch_flash {
                row = row.border_1().border_color(rgb(ui::palette().accent)).rounded_md();
            }
            sections.push(group(Some("On this computer"), vec![row], Some(ironpet_shell_core::meeting_recorder::switch_footer(&server_name))));
        }
        sections.extend(vec![
            group(None, vec![self.toggle_row("meetings.enabled", cx)], Some(MEETINGS_NOTE.to_string())),
            group(
                None,
                vec![self.toggle_row("meetings.offerToRecordCalls", cx)],
                Some(CALLS_NOTE.replace("PET", &name)),
            ),
            group(
                None,
                vec![self.toggle_row("meetings.suggestRoomRecordings", cx)],
                Some(ROOM_NOTE.replace("PET", &name)),
            ),
            group(Some("Never treat as a call"), ignore_rows, Some(MIC_IGNORE_NOTE.to_string())),
            self.recognise_speakers_group(cx),
            self.keep_recordings_group(cx),
            group(
                Some("Summary"),
                vec![
                    self.toggle_row("meetings.autoSummary", cx),
                    self.agent_row("meetings.summaryAgent", false, cx),
                    model,
                    muted("The model list fills in after this harness has run once in the chat. Default uses the harness's own choice.").py_2(),
                ],
                None,
            ),
            group(
                None,
                vec![self.toggle_row("tasks.meetingSuggestionBubbles", cx)],
                Some("Whether the action items marked as yours reach the Inbox is set in Settings, Inbox, under Add from meetings.".to_string()),
            ),
            group(None, vec![self.shortcut_link_row(Shortcut::Meeting, cx)], Some(meeting_page::SHORTCUT_NOTE.to_string())),
            muted(SUMMARY_NOTE),
        ]);
        sections
    }

    /// "On this computer": the switch that sends this computer's screen text to a server on another computer, or for a server on this
    /// Windows or Linux computer the line that says the Screen capture switch above is the switch. Both list the apps that could not be
    /// read. Not drawn for a server on this Mac, which captures for itself, nor where this system cannot read windows.
    fn screen_history_group(&self, cx: &mut Context<Self>) -> Option<Div> {
        let snapshot = ironpet_shell_core::screen_history::service::global().snapshot();
        #[cfg(feature = "previews")]
        let snapshot = self.preview_history.clone().unwrap_or(snapshot);
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs());
        let words = snapshot.group_text(now)?;
        let mut rows = Vec::new();
        match &words.status {
            None => rows.push(
                div()
                    .flex()
                    .items_center()
                    .gap_3()
                    .py_2()
                    .child(div().flex_1().min_w(px(0.0)).text_size(crate::ui::tpx(12.0)).child("Keep screen history of this computer"))
                    .child(div().flex_none().child(ui::switch("screen-history", snapshot.on, true).on_click(cx.listener(|this, _, _, cx| this.toggle_screen_history(cx))))),
            ),
            Some(status) => rows.push(div().py_2().child(muted(status.clone()))),
        }
        if let Some(unreadable) = &words.unreadable {
            rows.push(div().py_2().child(muted(unreadable.clone())));
        }
        Some(group(Some("On this computer"), rows, Some(words.note)))
    }

    fn screen_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        if let Some(wait) = self.waiting() {
            return wait;
        }
        let p = ui::palette();
        let form = &self.pages.form;
        let capture_on = form.bool("screenCapture.enabled");
        let mut sections = vec![group(
            None,
            vec![self.toggle_row("screenCapture.enabled", cx)],
            Some(screen_note()),
        )];
        sections.extend(self.screen_history_group(cx));
        let mut journal = vec![self.toggle_row("journal.enabled", cx)];
        if form.bool("journal.enabled") {
            journal.push(self.stepper_row("journal.retentionDays", cx));
            journal.extend(self.data_caption_row(
                Action::ClearJournal,
                "Entries are in the main window under Timeline.",
                p.text,
                cx,
            ));
        }
        sections.push(group(Some("Journal"), journal, Some(JOURNAL_NOTE.to_string())));
        sections.push(self.weekly_review_group(cx));
        sections.push(self.project_rules_group(cx));
        // As on the Mac, the rest shows only while capture is on. A host with no capture says so where the Mac shows the status.
        if capture_on {
            if let Some(reason) = form.host_parts().reason(Control::ScreenStatus) {
                sections.push(group(Some("Status"), vec![muted(reason).py_2()], None));
            } else if let Some(status) = &self.pages.screen {
                sections.push(self.screen_status_group(status, cx));
            }
            let mut ocr = vec![self.toggle_row("screenCapture.ocr", cx)];
            if form.bool("screenCapture.ocr") {
                if let Some(Ok(status)) = &self.pages.screen {
                    let value = if status.screen_recording {
                        div().flex().items_center().gap_1().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.good)).child(glyph("icons/check.svg", 11.0, p.good)).child("Allowed")
                    } else {
                        div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.warn)).child("Not allowed. Allow it in the host's system settings.")
                    };
                    ocr.push(line("Screen Recording", None, value));
                }
            }
            sections.push(group(Some("Screenshot fallback"), ocr, Some(ocr_note())));
            let apps = form.list("screenCapture.excludedApps");
            let mut rows: Vec<Div> = Vec::new();
            if apps.is_empty() {
                rows.push(muted("No apps excluded.").py_2());
            }
            for (ix, entry) in apps.iter().enumerate() {
                let removed = entry.clone();
                // "Name (bundle id)" when capture has seen the app.
                let shown = match self.pages.screen_apps.iter().find(|a| &a.id == entry) {
                    Some(app) => format!("{} ({entry})", app.name),
                    None => entry.clone(),
                };
                rows.push(line(
                    shown,
                    None,
                    div()
                        .id(SharedString::from(format!("include-{ix}")))
                        .px_1()
                        .cursor_pointer()
                        .child(glyph("icons/minus-circle.svg", 14.0, p.muted))
                        .on_click(cx.listener(move |this, _, _, cx| this.include_app(removed.clone(), cx))),
                ));
            }
            let typed = !self.inputs.exclude_app.read(cx).text().trim().is_empty();
            let options: Vec<(String, String)> = self
                .pages
                .screen_apps
                .iter()
                .filter(|a| !apps.contains(&a.id))
                .map(|a| (a.id.clone(), a.name.clone()))
                .collect();
            let menu = self.select(SharedString::from("select-exclude-app"), "Add app", options, true, cx, |this, value, cx| {
                this.exclude_entry(value, cx)
            });
            let mut add = button("exclude-app", "Add", if typed { p.text } else { p.muted });
            if typed {
                add = add.on_click(cx.listener(|this, _, _, cx| this.exclude_app(cx)));
            }
            rows.push(
                div()
                    .py_2()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(div().flex_none().child(menu))
                    .child(framed(self.inputs.exclude_app.clone()))
                    .child(add),
            );
            sections.push(group(Some("Never capture"), rows, Some(EXCLUDE_NOTE.to_string())));
            let mut data = vec![self.stepper_row("screenCapture.retentionDays", cx)];
            let stored = match &self.pages.screen {
                Some(Ok(status)) => format!("{} {} stored", status.capture_count, if status.capture_count == 1 { "capture" } else { "captures" }),
                _ => String::new(),
            };
            data.extend(self.data_caption_row(Action::DeleteCaptures, &stored, p.text, cx));
            sections.push(group(Some("Data"), data, Some("Older captures are deleted automatically.".to_string())));
        }
        sections.push(group(
            Some("Desktop control"),
            vec![self.toggle_row("desktopControl.enabled", cx)],
            Some(DESKTOP_NOTE.to_string()),
        ));
        if let Some(link) = self.desktop_agent_link_group(cx) {
            sections.push(link);
        }
        if self.pages.form.bool("desktopControl.enabled") {
            sections.push(self.recent_actions_group());
        }
        sections
    }

    /// The Mac's Recent actions: the latest 20 things agents did in other apps, newest first.
    fn recent_actions_group(&self) -> Div {
        use ironpet_shell_core::host_parts::Control;
        let p = ui::palette();
        if let Some(reason) = self.pages.form.host_parts().reason(Control::DesktopLog) {
            return group(Some("Recent actions"), vec![muted(reason).py_2()], None);
        }
        let offset = {
            use chrono::Offset;
            chrono::Local::now().offset().fix().local_minus_utc()
        };
        let actions = &self.pages.screen_extras.actions;
        let rows: Vec<Div> = if actions.is_empty() {
            vec![muted("Nothing yet.").py_2()]
        } else {
            actions
                .iter()
                .take(20)
                .map(|action| {
                    div()
                        .py_2()
                        .flex()
                        .flex_col()
                        .gap_0p5()
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .gap_2()
                                .child(div().flex_1().min_w_0().overflow_hidden().whitespace_nowrap().text_ellipsis().child(action.title.clone()))
                                .child(div().flex_none().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(action.when(offset))),
                        )
                        .child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(action.line.clone()))
                })
                .collect()
        };
        group(Some("Recent actions"), rows, None)
    }

    fn usage_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        use ironpet_shell_core::usage::Metric;
        let p = ui::palette();
        let model = &self.pages.usage;
        let ranges: Vec<Stateful<Div>> = Range::ALL
            .into_iter()
            .map(|range| {
                segment(id("range", range.label()), range.label(), model.range() == range, true).on_click(cx.listener(
                    move |this, _, _, cx| {
                        this.usage_hover = None;
                        this.run_pages(cx, move |pages, client| {
                            pages.usage.set_range(range);
                            pages.usage.load(client);
                            Effect::None
                        })
                    },
                ))
            })
            .collect();
        let metrics: Vec<Stateful<Div>> = Metric::ALL
            .into_iter()
            .map(|metric| {
                segment(id("metric", metric.label()), metric.label(), self.usage_metric == metric, true).on_click(cx.listener(
                    move |this, _, _, cx| {
                        this.usage_metric = metric;
                        this.usage_hover = None;
                        cx.notify();
                    },
                ))
            })
            .collect();
        let mut head = vec![line("Range", None, segmented(ranges)), line("Chart", None, segmented(metrics))];
        let mut note = String::new();
        if let Some(usage) = model.usage() {
            head.push(div().py_2().text_size(crate::ui::tpx(12.0)).child(usage::summary_line(usage.today_cost, usage.range_cost)));
            head.push(self.usage_chart(usage, cx));
            if self.usage_metric == Metric::Cost && usage.uncosted_events > 0 {
                let n = usage.uncosted_events;
                note = format!("{n} {} in this range reported no cost and count as 0.\n", if n == 1 { "request" } else { "requests" });
            }
        }
        note.push_str(USAGE_NOTE);
        let mut rows: Vec<Div> = Vec::new();
        let groups = model.usage().map(|u| u.groups()).unwrap_or_default();
        if groups.is_empty() {
            rows.push(text_line(model.empty_text()).text_color(rgb(p.muted)));
        }
        let has_groups = !groups.is_empty();
        for group_ in groups {
            let mut table = div().py_2().flex().flex_col().gap_1p5().child(
                div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(group_.title),
            );
            for row in group_.rows {
                table = table.child(
                    div()
                        .pl_3()
                        .flex()
                        .flex_col()
                        .child(
                            div()
                                .flex()
                                .gap_3()
                                .text_size(crate::ui::tpx(12.0))
                                .child(div().flex_1().min_w(px(0.0)).child(row.model))
                                .child(div().child(row.requests))
                                .child(div().w(px(70.0)).flex().justify_end().child(row.time))
                                .children(row.cost.map(|c| div().w(px(60.0)).flex().justify_end().child(c))),
                        )
                        .child(muted(row.tokens)),
                );
            }
            rows.push(table);
        }
        if has_groups {
            rows.push(div().py_2().child(muted(USAGE_TABLE_NOTE)));
        }
        vec![
            group(None, head, Some(note)),
            group(Some("By feature and model"), rows, None),
        ]
    }

    /// The Mac's stacked bar chart: one column per day or hour, the axis on the right, and the legend under it. Pointing at a
    /// column shows what each feature added.
    fn usage_chart(&self, usage: &ironpet_shell_core::usage::Usage, cx: &mut Context<Self>) -> Div {
        use ironpet_shell_core::usage::{axis_label, feature_ids, feature_title, value_label};
        let p = ui::palette();
        let metric = self.usage_metric;
        let offset = {
            use chrono::Offset;
            chrono::Local::now().offset().fix().local_minus_utc()
        };
        let chart = usage::chart(usage, metric, offset);
        let plot_h = 130.0;
        let top = chart.top();
        let count = chart.columns.len().max(1) as f32;
        let mut plot = div().relative().flex_1().h(px(plot_h)).border_t_1().border_b_1().border_color(ui::divider());
        for tick in &chart.ticks {
            plot = plot.child(
                div().absolute().left(px(0.0)).right(px(0.0)).top(px(plot_h - (*tick / top) as f32 * plot_h)).h(px(1.0)).bg(ui::divider()),
            );
        }
        let mut columns = div().absolute().top(px(0.0)).bottom(px(0.0)).left(px(0.0)).right(px(0.0)).flex();
        let mut labels = div().flex().h(px(16.0)).mt_1();
        for (index, column) in chart.columns.iter().enumerate() {
            let mut bar = div().w(relative(0.7)).flex().flex_col().justify_end();
            // The first feature is at the bottom, so the stack is added from the last one down.
            for (feature, value) in column.parts.iter().rev() {
                bar = bar.child(div().h(px((*value / top) as f32 * plot_h)).bg(rgb(feature_colour(feature))));
            }
            let hovered = self.usage_hover == Some(index);
            columns = columns.child(
                div()
                    .id(SharedString::from(format!("usage-column-{index}")))
                    .flex_1()
                    .h_full()
                    .flex()
                    .flex_col()
                    .justify_end()
                    .items_center()
                    .when(hovered, |c| c.bg(gpui::rgba(0xffffff14)))
                    .on_hover(cx.listener(move |this, over: &bool, _, cx| {
                        if *over {
                            this.usage_hover = Some(index);
                        } else if this.usage_hover == Some(index) {
                            this.usage_hover = None;
                        }
                        cx.notify();
                    }))
                    .child(bar),
            );
            labels = labels.child(
                div().flex_1().flex().justify_center().text_size(crate::ui::tpx(10.0)).text_color(rgb(p.muted)).child(
                    div().flex_none().whitespace_nowrap().child(column.label.clone()),
                ),
            );
        }
        plot = plot.child(columns);
        if chart.columns.iter().all(|c| c.parts.is_empty()) {
            plot = plot.child(
                div().absolute().top(px(0.0)).bottom(px(0.0)).left(px(0.0)).right(px(0.0)).flex().items_center().justify_center().child(muted("No data")),
            );
        }
        if let Some(column) = self.usage_hover.and_then(|i| chart.columns.get(i).map(|c| (i, c))).filter(|(_, c)| !c.parts.is_empty()) {
            let (index, column) = column;
            let mut tip = div()
                .absolute()
                .top(px(0.0))
                .w(px(200.0))
                .px_2()
                .py_1()
                .rounded(px(6.0))
                .bg(ui::popover_bg())
                .border_1()
                .border_color(ui::popover_edge())
                .text_size(crate::ui::tpx(10.0))
                .flex()
                .flex_col()
                .child(div().font_weight(gpui::FontWeight::SEMIBOLD).child(column.title.clone()));
            // Right of the column, or left of it in the second half.
            tip = if (index as f32) < count / 2.0 {
                tip.left(relative((index as f32 + 1.0) / count))
            } else {
                tip.right(relative(1.0 - index as f32 / count))
            };
            for (feature, value) in &column.parts {
                tip = tip.child(
                    div()
                        .flex()
                        .items_center()
                        .gap_1p5()
                        .child(div().size(px(7.0)).rounded_full().bg(rgb(feature_colour(feature))))
                        .child(div().flex_1().child(feature_title(feature)))
                        .child(div().child(value_label(metric, *value))),
                );
            }
            tip = tip.child(
                div()
                    .mt_0p5()
                    .pt_0p5()
                    .border_t_1()
                    .border_color(ui::divider())
                    .flex()
                    .font_weight(gpui::FontWeight::SEMIBOLD)
                    .child(div().flex_1().child("Total"))
                    .child(div().child(value_label(metric, column.total))),
            );
            plot = plot.child(gpui::deferred(tip).with_priority(2));
        }
        let mut axis = div().relative().w(px(48.0)).h(px(plot_h)).flex_none();
        for tick in &chart.ticks {
            axis = axis.child(
                div()
                    .absolute()
                    .left(px(6.0))
                    .top(px(plot_h - (*tick / top) as f32 * plot_h - 6.0))
                    .text_size(crate::ui::tpx(10.0))
                    .text_color(rgb(p.muted))
                    .child(axis_label(metric, *tick)),
            );
        }
        let mut legend = div().flex().flex_wrap().gap_x_4().gap_y_1().pt_2();
        for feature in feature_ids() {
            legend = legend.child(
                div()
                    .flex()
                    .items_center()
                    .gap_1p5()
                    .text_size(crate::ui::tpx(11.0))
                    .child(div().size(px(7.0)).rounded_full().bg(rgb(feature_colour(feature))))
                    .child(feature_title(feature)),
            );
        }
        div()
            .py_2()
            .flex()
            .flex_col()
            .child(div().flex().child(div().flex_1().flex().flex_col().child(plot).child(labels)).child(axis))
            .child(legend)
    }
}

/// The colour of a feature in the chart and its legend, the Mac's categorical colours in order.
fn feature_colour(feature: &str) -> u32 {
    match feature {
        "chat" | "memory" => 0x0a84ff,
        "automations" | "taskScan" => 0x30d158,
        "jobs" | "replyDraft" => 0xff9f0a,
        "voiceMode" => 0xbf5af2,
        "meetingSummary" | "inboxReview" => 0xff453a,
        "voiceTranscription" => 0x64d2ff,
        "meetingTranscription" => 0xffd60a,
        "journal" => 0xe040d0,
        _ => 0x8e8e93,
    }
}

/// The text of a setting, or the default the Mac uses when the host did not send it.
fn form_text(form: &ironpet_shell_core::settings_form::SettingsForm, key: &str, default: &str) -> String {
    form.text(key).unwrap_or(default).to_string()
}

/// The QR code of a pairing link, painted as squares on a white card with the quiet zone the scanners want.
/// A shortcut as the chip shows it: the symbols of the modifiers on a Mac ("^⌥V"), the typed text elsewhere.
/// What a shortcut's chip shows: the key the desktop bound when it bound another than the one typed, else the typed keys, or Off.
pub(super) fn shortcut_chip_text(saved_text: &str, bound: Option<String>) -> String {
    match bound {
        Some(bound) if !saved_text.is_empty() => bound,
        _ if saved_text.is_empty() => "Off".to_string(),
        _ => chip_text(saved_text),
    }
}

/// What a recording field says until a combination is pressed. The Mac's wording.
const RECORDING_TEXT: &str = "Type shortcut\u{2026}";

fn chip_text(text: &str) -> String {
    // A combination shows as the system writes it: the Mac's symbols, or `Alt+Space`.
    if let Ok(hotkey) = ironpet_shell_core::hotkey::Hotkey::parse(text) {
        return hotkey.display(ironpet_shell_core::hotkey::KeyNames::current());
    }
    if !cfg!(target_os = "macos") {
        return text.to_string();
    }
    text.split('+')
        .map(|part| match part.trim().to_lowercase().as_str() {
            "ctrl" | "control" => "\u{2303}".to_string(),
            "alt" | "option" | "opt" => "\u{2325}".to_string(),
            "shift" => "\u{21E7}".to_string(),
            "cmd" | "command" | "super" | "meta" => "\u{2318}".to_string(),
            other => other.to_uppercase(),
        })
        .collect()
}

/// A read-only value at the right of a row, in the secondary text colour.
fn muted_value(text: impl Into<SharedString>) -> Div {
    div().text_size(crate::ui::tpx(12.0)).text_color(rgb(ui::palette().muted)).child(text.into())
}

fn qr_block(link: &str) -> Div {
    let size = 150.0;
    let Some((width, dark)) = ironpet_shell_core::qr::modules(link) else {
        return div().w(px(size)).h(px(size)).child(muted("The link is too long for a QR code. Copy it instead."));
    };
    let quiet = 4usize;
    let cells = (width + 2 * quiet) as f32;
    let cell = size / cells;
    div().w(px(size)).h(px(size)).flex_none().bg(rgb(0xffffff)).rounded_sm().child(
        gpui::canvas(
            |_, _, _| (),
            move |bounds, _, window, _| {
                for y in 0..width {
                    for x in 0..width {
                        if dark[y * width + x] {
                            let origin = gpui::point(bounds.origin.x + px((x + quiet) as f32 * cell), bounds.origin.y + px((y + quiet) as f32 * cell));
                            let size = gpui::size(px(cell.ceil()), px(cell.ceil()));
                            window.paint_quad(gpui::fill(gpui::Bounds { origin, size }, rgb(0x000000)));
                        }
                    }
                }
            },
        )
        .size_full(),
    )
}

/// The store of the switch "Record meetings on this computer", in the folder of the pairing file.
fn meetings_switch() -> Option<ironpet_shell_core::device_tools::switch::SwitchStore> {
    let path = ironpet_shell_core::pairing::PairingStore::default_path()?;
    Some(ironpet_shell_core::meeting_recorder::switch_store(path.parent()?))
}
