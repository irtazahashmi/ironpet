//! The tabs Memory, Inbox, Prompts, Writing style, Connections, Voice, Meetings, Usage and Screen. Each reads the host's settings and
//! sends one change at a time. The wording, ranges and what each control does are in `ironpet_shell_core::settings_form` and the models
//! of each tab. Each tab is drawn in its own file under `pages/`. This file keeps what the tabs share: the list of pages, the inputs of
//! a page, the notes two files use and the re-exports of the row helpers in `rows`.

use gpui::{prelude::*, Context, Div, Entity};
use ironpet_shell_core::setup::SettingsTab;
use ironpet_shell_core::shortcuts::Shortcut;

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
mod automations;
mod controls;
mod devices;
mod general;
mod inbox;
mod integrations;
mod meetings;
mod memory;
mod permissions;
mod prompts;
mod rows;
mod screen;
mod shortcuts;
mod usage;
mod voice;
mod writing;

use rows::{chip_text, feature_colour, form_text, glyph, group, group_with, id, line, muted_value, pressable, qr_block, segment, segmented, shortcut_line, stacked, stepper, system_notifications_label, text_line, wrapped_line};

use super::{AddScope, Effect, Field, OpenMemory, OpenScreen, PageInputs, Synced, SettingsView};
use crate::text_input::{InputEvent, TextInput};
use crate::ui::{button, framed, heading, muted, pill, OwnClick};

#[cfg(target_os = "macos")]
const READS_THROUGH: &str = " through Accessibility";
#[cfg(not(target_os = "macos"))]
const READS_THROUGH: &str = "";

/// The note under the Screen capture switch. On a Mac it names Accessibility, which is the Mac's own way of reading windows.
fn screen_note() -> String {
    format!("Off by default. When on, ironpet reads the text of the window you are using{READS_THROUGH}, with no rules for particular apps, and keeps what changed in ~/.ironpet/ironpet.db on the host. Keys, tokens and passwords are replaced by [redacted:\u{2026}] before the text is stored, and password fields are never read. Your pets can search it with the screen_search and screen_window tools. Nothing leaves the host otherwise. Password managers and private browser windows are never captured. When off, nothing is read.")
}

#[cfg(target_os = "macos")]
const OCR_TO: &str = " to Accessibility";
#[cfg(not(target_os = "macos"))]
const OCR_TO: &str = "";

/// The note under the screenshot fallback switch.
fn ocr_note() -> String {
    format!("Some windows (a canvas, a remote desktop, a game) expose no text{OCR_TO}. With this on, ironpet takes a screenshot of that window, reads its text on the host, and drops the image. The image is never saved to disk. With it off, such windows are skipped.")
}

/// The question of the dialog that removes a pet, as the Mac's alert words it.
pub(super) fn remove_pet_title(name: &str) -> String {
    format!("Remove {name}?")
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

/// The store of the switch "Record meetings on this computer", in the folder of the pairing file.
fn meetings_switch() -> Option<ironpet_shell_core::device_tools::switch::SwitchStore> {
    let path = ironpet_shell_core::pairing::PairingStore::default_path()?;
    Some(ironpet_shell_core::meeting_recorder::switch_store(path.parent()?))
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
}
