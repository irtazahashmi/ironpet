//! Settings, Desktop agent (macOS): the Mac's page for the agent that works on the screen, and its Helper log. Which rows show, their
//! values and every text are in `ironpet_shell_core::desktop_agent_settings`. This file draws them and wires the clicks. A field that
//! takes text saves on Return or when it loses focus.

use gpui::{div, prelude::*, px, rgb, Context, Div, SharedString};
use ironpet_shell_core::desktop_agent_settings::{
    self as da, DesktopAgentModel, LogRow, LogState, Notice, Row,
};
use ironpet_shell_core::desktop_agent_voice as voice;
use ironpet_shell_core::shortcuts::Shortcut;

use super::{button, framed, group, group_with, id, line, muted, text_line, wrapped_line};
use crate::settings_view::{Effect, SettingsView, Synced};
use crate::text_input::{InputEvent, TextInput};
use crate::ui;

/// The fields of the page.
pub(in crate::settings_view) struct DesktopAgentInputs {
    model: Synced,
    folder: Synced,
    dollars: Synced,
    stop_words: Synced,
    wait_words: Synced,
    speech_url: Synced,
    speech_model: Synced,
    /// What the last commit of the two word fields refused or moved, shown under them.
    word_notes: Vec<String>,
}

impl DesktopAgentInputs {
    pub(in crate::settings_view) fn new(cx: &mut Context<SettingsView>) -> Self {
        let plain = |placeholder: &'static str, cx: &mut Context<SettingsView>| {
            cx.new(|cx| TextInput::new(placeholder, cx).commit_on_blur())
        };
        let model = plain("", cx);
        let folder = plain(da::SUGGESTED_FOLDER, cx);
        let dollars = plain("10.00", cx);
        let stop_words = plain(STOP_PLACEHOLDER.as_str(), cx);
        let wait_words = plain(WAIT_PLACEHOLDER.as_str(), cx);
        let speech_url = plain(voice::SERVER_ADDRESS_PLACEHOLDER, cx);
        let speech_model = plain(voice::SERVER_MODEL_PLACEHOLDER, cx);
        for field in [&speech_url, &speech_model] {
            cx.subscribe(field, |this, _, _: &InputEvent, cx| this.commit_speech_fields(cx)).detach();
        }
        for field in [&stop_words, &wait_words] {
            cx.subscribe(field, |this, _, _: &InputEvent, cx| this.commit_agent_words(cx)).detach();
        }
        cx.subscribe(&model, |this, _, _: &InputEvent, cx| {
            this.commit_agent_model(cx)
        })
        .detach();
        cx.subscribe(&folder, |this, _, _: &InputEvent, cx| {
            this.commit_agent_folder(cx)
        })
        .detach();
        cx.subscribe(&dollars, |this, _, _: &InputEvent, cx| {
            this.commit_agent_dollars(cx)
        })
        .detach();
        Self {
            model: Synced::new(model),
            folder: Synced::new(folder),
            dollars: Synced::new(dollars),
            stop_words: Synced::new(stop_words),
            wait_words: Synced::new(wait_words),
            speech_url: Synced::new(speech_url),
            speech_model: Synced::new(speech_model),
            word_notes: Vec::new(),
        }
    }
}

/// The Mac's placeholders of the two fields: the default words.
static STOP_PLACEHOLDER: std::sync::LazyLock<String> = std::sync::LazyLock::new(|| da::words_text(&da::default_stop_words()));
static WAIT_PLACEHOLDER: std::sync::LazyLock<String> = std::sync::LazyLock::new(|| da::words_text(&da::default_wait_words()));

impl SettingsView {
    /// Puts the host's values into the page's fields, and the provider's default model as the placeholder of the model name.
    pub(in crate::settings_view) fn sync_desktop_agent_inputs(&mut self, cx: &mut Context<Self>) {
        let force = self.pages.form.error().is_some();
        let form = &self.pages.form;
        let model = form
            .text("desktopControl.agentModel")
            .unwrap_or("")
            .to_string();
        let folder = form
            .text("desktopControl.saveFramesFolder")
            .unwrap_or("")
            .to_string();
        let dollars = da::dollars_text(
            form.float("desktopControl.taskLimit.dollars")
                .unwrap_or(da::DEFAULT_DOLLARS),
        );
        let stop = da::words_text(&form.list("desktopControl.stopWords"));
        let wait = da::words_text(&form.list("desktopControl.waitWords"));
        let placeholder = form
            .text("desktopControl.defaultModel")
            .unwrap_or("")
            .to_string();
        let inputs = &mut self.inputs.desktop_agent;
        inputs.model.sync(&model, force, cx);
        inputs.folder.sync(&folder, force, cx);
        inputs.dollars.sync(&dollars, force, cx);
        inputs.stop_words.sync(&stop, force, cx);
        inputs.wait_words.sync(&wait, force, cx);
        let speech = voice::speech(form);
        inputs.speech_url.sync(&speech.base_url, force, cx);
        inputs.speech_model.sync(&speech.model, force, cx);
        inputs
            .model
            .input
            .update(cx, |input, cx| input.set_placeholder(placeholder, cx));
    }

    fn commit_agent_model(&mut self, cx: &mut Context<Self>) {
        let text = self
            .inputs
            .desktop_agent
            .model
            .input
            .read(cx)
            .text()
            .to_string();
        self.run_pages(cx, move |pages, client| {
            da::set_model_name(&mut pages.form, client, &text);
            Effect::None
        });
    }

    fn commit_agent_folder(&mut self, cx: &mut Context<Self>) {
        let text = self
            .inputs
            .desktop_agent
            .folder
            .input
            .read(cx)
            .text()
            .to_string();
        self.run_pages(cx, move |pages, client| {
            da::set_frames_folder(&mut pages.form, client, &text);
            Effect::None
        });
    }

    /// Saves the dollar field. Text that is not an amount puts the last amount back in the field at once.
    fn commit_agent_dollars(&mut self, cx: &mut Context<Self>) {
        let text = self
            .inputs
            .desktop_agent
            .dollars
            .input
            .read(cx)
            .text()
            .to_string();
        let previous = self
            .pages
            .form
            .float("desktopControl.taskLimit.dollars")
            .unwrap_or(da::DEFAULT_DOLLARS);
        let shown = da::dollars_text(da::accept_dollars(&text, previous));
        self.inputs.desktop_agent.dollars.last = shown.clone();
        self.inputs
            .desktop_agent
            .dollars
            .input
            .update(cx, |input, cx| input.set_text(&shown, cx));
        self.run_pages(cx, move |pages, client| {
            da::commit_dollars(&mut pages.form, client, &text);
            Effect::None
        });
    }

    /// Saves the two word fields on Return or when one loses focus. They show again as the Mac cleans them, with what it refused.
    fn commit_agent_words(&mut self, cx: &mut Context<Self>) {
        let inputs = &self.inputs.desktop_agent;
        let (stop, wait) = (inputs.stop_words.input.read(cx).text().to_string(), inputs.wait_words.input.read(cx).text().to_string());
        let resolved = da::resolve_words(&stop, &wait);
        self.show_words(
            &da::Committed {
                stop_text: da::words_text(&resolved.stop),
                wait_text: da::words_text(&resolved.wait),
                notes: resolved.notes,
            },
            cx,
        );
        self.run_pages(cx, move |pages, client| {
            da::commit_words(&mut pages.form, client, &stop, &wait);
            Effect::None
        });
    }

    fn reset_agent_words(&mut self, cx: &mut Context<Self>) {
        self.show_words(
            &da::Committed {
                stop_text: da::words_text(&da::default_stop_words()),
                wait_text: da::words_text(&da::default_wait_words()),
                notes: Vec::new(),
            },
            cx,
        );
        self.run_pages(cx, |pages, client| {
            da::reset_words(&mut pages.form, client);
            Effect::None
        });
    }

    fn show_words(&mut self, shown: &da::Committed, cx: &mut Context<Self>) {
        let inputs = &mut self.inputs.desktop_agent;
        inputs.stop_words.last = shown.stop_text.clone();
        inputs.wait_words.last = shown.wait_text.clone();
        inputs.stop_words.input.update(cx, |input, cx| input.set_text(&shown.stop_text, cx));
        inputs.wait_words.input.update(cx, |input, cx| input.set_text(&shown.wait_text, cx));
        inputs.word_notes = shown.notes.clone();
        cx.notify();
    }

    fn set_frame_saving(&mut self, on: bool, cx: &mut Context<Self>) {
        let typed = self
            .inputs
            .desktop_agent
            .folder
            .input
            .read(cx)
            .text()
            .to_string();
        self.run_pages(cx, move |pages, client| {
            da::set_frame_saving(&mut pages.form, client, on, &typed);
            Effect::None
        });
    }

    fn open_helper_log(&mut self, cx: &mut Context<Self>) {
        self.pages.desktop_agent.open_log();
        self.reload_helper_log(cx);
        self.poll_helper_log(cx);
        cx.notify();
    }

    fn close_helper_log(&mut self, cx: &mut Context<Self>) {
        self.pages.desktop_agent.close_log();
        cx.notify();
    }

    /// Reads the log again from the server.
    pub(in crate::settings_view) fn reload_helper_log(&mut self, cx: &mut Context<Self>) {
        self.run_pages(cx, |pages, client| {
            pages.desktop_agent.reload_log(client);
            Effect::None
        });
    }

    fn press_notice(&mut self, notice: Notice, cx: &mut Context<Self>) {
        // The button asks macOS first. Each ask happens once per run of the app and only while the permission is not allowed.
        let service = ironpet_shell_core::device_tools::service::global();
        let mut asked = false;
        for ask in notice.asks() {
            asked |= service.ask_for(*ask);
        }
        match notice {
            // The switch is the same one the Screen page has. The server applies it at once.
            Notice::DesktopControlOff => self.run_pages(cx, |pages, client| {
                da::turn_on_desktop_control(&mut pages.form, client);
                Effect::None
            }),
            Notice::VoiceOff => self.run_pages(cx, |pages, client| {
                da::turn_on_voice(&mut pages.form, client);
                Effect::None
            }),
            // A line opens System Settings only when macOS was not asked just now: the second press, or after an earlier ask.
            Notice::Permission(line) if !asked && !line.url.is_empty() => crate::paste::open_system_settings(line.url),
            Notice::Permission(_) => {}
        }
    }

    // MARK: Page

    pub(super) fn desktop_agent_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        let model = &self.pages.desktop_agent;
        // The system the permissions were read on: the real one, or the one a preview shows.
        let platform = self.permissions.kind().platform();
        // Linux: the one line, whatever else the model holds. Nothing else is drawn.
        if platform == ironpet_shell_core::setup::Platform::Linux {
            return vec![group(None, vec![text_line(da::LINUX_LINE)], None)];
        }
        if let Some(text) = model.line() {
            let mut sections = vec![group(None, vec![text_line(text)], None)];
            if *model.place() == da::Place::OtherComputer {
                sections.extend(self.voice_here_group(model.place_name(), false, cx));
            }
            return sections;
        }
        if *model.place() == da::Place::Loading {
            return vec![muted("Loading\u{2026}")];
        }
        if model.log_open() {
            return vec![self.helper_log_view(model, cx)];
        }
        let form = &self.pages.form;
        let mut sections = Vec::new();
        let notices = da::notices(form, &da::permission_lines_for(platform, &self.permissions));
        if !notices.is_empty() {
            let rows = notices
                .into_iter()
                .enumerate()
                .map(|(ix, notice)| {
                    let text = notice.text().to_string();
                    let Some(label) = notice.button() else {
                        return text_line(text);
                    };
                    let button = button(("agent-notice", ix), label, ui::palette().text).on_click(
                        cx.listener(move |this, _, _, cx| this.press_notice(notice.clone(), cx)),
                    );
                    wrapped_line(text, button)
                })
                .collect();
            sections.push(group(None, rows, None));
        }
        let rows = da::rows_for(platform, form, &model.log_summary());
        let mut agent_rows = Vec::new();
        let mut log_row = None;
        for row in &rows {
            if matches!(row, Row::HelperLog { .. }) {
                log_row = Some(self.helper_log_row(row, model, cx));
            } else if let Some(rendered) = self.desktop_row(row, cx) {
                agent_rows.push(rendered);
                if matches!(row, Row::Shortcut) {
                    agent_rows.extend(self.start_phrase_rows(cx));
                }
            }
        }
        sections.push(group_with(
            Some(SharedString::from(da::TITLE)),
            agent_rows,
            Some(da::footer_for(platform)),
        ));
        if let Some(row) = log_row {
            sections.push(group(None, vec![row], Some(da::LOG_HELP.to_string())));
        }
        // A Windows server on this computer acts through this app, so it has the switch a server elsewhere has.
        if *model.place() == da::Place::Ready {
            sections.extend(self.voice_here_group("this computer's server", true, cx));
        }
        sections.push(self.triggers_group(model, cx));
        sections.push(self.agent_speech_group(model, cx));
        sections
    }

    /// "On this computer": the switch that lets the voice agent of a server on another computer, or of a Windows server on this computer,
    /// listen and act here. Drawn on a Mac and on Windows.
    /// It needs Desktop control, which the agent acts through, so without it the switch is off and says where to turn it on.
    fn voice_here_group(&self, server_name: &str, same_computer: bool, cx: &mut Context<Self>) -> Option<Div> {
        #[allow(unused_mut)]
        let mut inputs = ironpet_shell_core::voice_agent_here::read_inputs(same_computer);
        #[cfg(feature = "previews")]
        if let Some((voice, desktop)) = self.preview_voice_here {
            inputs.voice_switch_on = voice;
            inputs.desktop_control_on = desktop;
            inputs.supported_platform = true;
        }
        // A server on this Mac acts through its own adapters, so only a server elsewhere, or a Windows server, has these switches.
        if !inputs.supported_platform || (same_computer && !inputs.host_acts_through_device) {
            return None;
        }
        let enabled = inputs.desktop_control_on;
        let footer = if enabled {
            ironpet_shell_core::voice_agent_here::switch_footer(server_name)
        } else {
            ironpet_shell_core::voice_agent_here::NEEDS_DESKTOP_CONTROL.to_string()
        };
        let row = line(
            ironpet_shell_core::voice_agent_here::SWITCH_LABEL,
            None,
            ui::switch("voice-agent-here", inputs.voice_switch_on && enabled, enabled)
                .on_click(cx.listener(move |this, _, _, cx| if enabled { this.toggle_voice_here(cx) })),
        );
        let mut rows = vec![row];
        // With the switch on and no Screen Recording here, the agent reads text only. The line says which permission is missing.
        if inputs.voice_switch_on && enabled {
            if let Some(missing) = da::permission_lines(&self.permissions).into_iter().find(|l| l.text.starts_with("Screen Recording")) {
                let note = ironpet_shell_core::voice_agent_here::screen_recording_note(server_name);
                let label = missing.button.unwrap_or(da::OPEN_SYSTEM_SETTINGS);
                let notice = da::Notice::Permission(missing);
                let open = button("voice-here-screen-recording", label, ui::palette().text)
                    .on_click(cx.listener(move |this, _, _, cx| this.press_notice(notice.clone(), cx)));
                rows.push(wrapped_line(note, open));
            }
        }
        Some(group(Some("On this computer"), rows, Some(footer)))
    }

    /// The switch "Use the voice agent on this computer". It writes `device-voice-agent.json` for the current pairing.
    fn toggle_voice_here(&mut self, cx: &mut Context<Self>) {
        let key = ironpet_shell_core::device_tools::service::global().pairing_key();
        let (Some(key), Some(store)) = (key, ironpet_shell_core::voice_agent_here::default_store()) else {
            self.local_error = Some("There is no pairing to turn this on for.".into());
            return cx.notify();
        };
        let on = store.is_on(&key);
        if !on {
            // macOS asks for Accessibility now, once for a run of the app, while the person is here.
            ironpet_shell_core::device_tools::service::global().request_desktop_access();
        }
        self.local_error = store.set(&key, !on).err().map(|e| format!("Could not change the switch: {e}"));
        cx.notify();
    }

    /// A row with the Mac's caption under it.
    fn captioned(row: &Row, body: Div) -> Div {
        match row.help() {
            Some(help) if !matches!(row, Row::HelperLog { .. }) => div()
                .flex()
                .flex_col()
                .pb_2()
                .child(body)
                .child(muted(help)),
            _ => body,
        }
    }

    fn desktop_row(&self, row: &Row, cx: &mut Context<Self>) -> Option<Div> {
        let form = &self.pages.form;
        let label = row.label();
        let body = match row {
            Row::Shortcut => self.shortcut_link_row(Shortcut::DesktopAgent, cx),
            Row::Provider { chosen } => {
                let options = da::PROVIDERS
                    .iter()
                    .map(|(v, l)| (v.to_string(), l.to_string()))
                    .collect();
                let select = self.select(
                    id("select", "agent-provider"),
                    chosen,
                    options,
                    true,
                    cx,
                    |this, value, cx| {
                        this.run_pages(cx, move |pages, client| {
                            da::choose_provider(&mut pages.form, client, &value);
                            Effect::None
                        });
                    },
                );
                line(label, None, select)
            }
            // The picker is the same one the other pages use. An older server has no key list, so the row stays out.
            Row::ApiKey => return self.api_key_picker("desktopAgent", "API key", cx),
            Row::ModelName { .. } => line(
                label,
                None,
                div()
                    .w(px(280.0))
                    .child(framed(self.inputs.desktop_agent.model.input.clone())),
            ),
            Row::Companion { chosen } => {
                let items = da::COMPANIONS
                    .iter()
                    .map(|(value, name)| {
                        let value = value.to_string();
                        let pick = value.clone();
                        super::segment(id("agent-companion", &value), *name, *chosen == value, true)
                            .on_click(cx.listener(move |this, _, _, cx| {
                                let pick = pick.clone();
                                this.run_pages(cx, move |pages, client| {
                                    da::choose_companion(&mut pages.form, client, &pick);
                                    Effect::None
                                });
                            }))
                    })
                    .collect();
                line(label, None, super::segmented(items))
            }
            Row::ElementList { on } => {
                self.agent_switch("desktopControl.elementList", label, *on, cx)
            }
            Row::StatusLabel { on } => {
                self.agent_switch("desktopControl.showStatusLabel", label, *on, cx)
            }
            Row::TaskTime { on } => {
                self.agent_switch("desktopControl.showTaskTime", label, *on, cx)
            }
            Row::SpeakReplies { on, supported } => {
                if *supported {
                    self.agent_switch("desktopControl.speakReplies", label, *on, cx)
                } else {
                    self.too_old_row(label)
                }
            }
            Row::Words { stop, wait, supported } => {
                if *supported {
                    self.words_rows(stop, wait, cx)
                } else {
                    self.too_old_row(label)
                }
            }
            Row::FrameSaving { folder } => {
                let on = !folder.is_empty();
                let switch = ui::switch("switch-agent-frames", on, true)
                    .on_click(cx.listener(move |this, _, _, cx| this.set_frame_saving(!on, cx)));
                let mut body = div().flex().flex_col().child(line(label, None, switch));
                if on {
                    body = body.child(line(
                        "Folder",
                        None,
                        div()
                            .w(px(280.0))
                            .child(framed(self.inputs.desktop_agent.folder.input.clone())),
                    ));
                }
                body
            }
            Row::FlameReset => {
                let reset = button("agent-flame-reset", label, ui::palette().text).on_click(
                    cx.listener(|this, _, _, cx| {
                        this.run_pages(cx, |pages, client| {
                            // The route the flame's drop uses: `clear` sends it back beside the pet.
                            if let Err(e) = client.desktop_agent_set_flame_home(None) {
                                pages
                                    .form
                                    .set_error(ironpet_shell_core::client::host_message(&e));
                            }
                            pages.form.load(client);
                            Effect::None
                        });
                    }),
                );
                line("Flame", None, reset)
            }
            Row::EffortStart { chosen } => {
                self.level_select("agent-effort-start", label, chosen, true, cx)
            }
            Row::EffortMax { chosen } => {
                self.level_select("agent-effort-max", label, chosen, false, cx)
            }
            Row::TaskLimit { enabled, .. } => {
                let on = *enabled;
                let switch = ui::switch("switch-agent-limit", on, true).on_click(cx.listener(
                    |this, _, _, cx| {
                        this.run_pages(cx, |pages, client| {
                            da::toggle_money_limit(&mut pages.form, client);
                            Effect::None
                        });
                    },
                ));
                let amount = div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .opacity(if on { 1.0 } else { 0.4 })
                    .child("Stop a task at")
                    .child("$")
                    .child(
                        div()
                            .w(px(90.0))
                            .child(framed(self.inputs.desktop_agent.dollars.input.clone())),
                    );
                div()
                    .flex()
                    .flex_col()
                    .child(line(label, None, switch))
                    .child(line("", None, amount))
            }
            Row::EndPause { seconds } => {
                let up = cx.listener(|this, _, _, cx| this.step_agent_pause(true, cx));
                let down = cx.listener(|this, _, _, cx| this.step_agent_pause(false, cx));
                line(
                    da::pause_text(*seconds),
                    None,
                    super::stepper(id("stepper", "agent-pause"), true, up, down),
                )
            }
            Row::HelperLog { .. } | Row::NotAvailable => return None,
        };
        let _ = form;
        Some(Self::captioned(row, body))
    }

    /// A row of a server that cannot take the talking settings: its name and the short line, with no control.
    fn too_old_row(&self, label: &'static str) -> Div {
        div()
            .flex()
            .flex_col()
            .pb_2()
            .child(line(label, None, div()))
            .child(muted(self.pages.desktop_agent.talk_too_old_line()))
    }

    /// "Talking to the helper": the two fields, what the last commit refused, and the reset button.
    fn words_rows(&self, stop: &[String], wait: &[String], cx: &mut Context<Self>) -> Div {
        let inputs = &self.inputs.desktop_agent;
        let field = |label: &'static str, input: &Synced| {
            line(label, None, div().w(px(280.0)).child(framed(input.input.clone())))
        };
        let mut body = div()
            .flex()
            .flex_col()
            .child(line(da::TALKING_TITLE, None, div()))
            .child(field(da::STOP_WORDS_LABEL, &inputs.stop_words))
            .child(field(da::WAIT_WORDS_LABEL, &inputs.wait_words));
        for note in &inputs.word_notes {
            body = body.child(div().text_size(ui::tpx(11.0)).text_color(rgb(ui::palette().warn)).child(note.clone()));
        }
        let has_work = !da::words_are_default(stop, wait);
        let reset = button("agent-words-reset", da::RESET_WORDS, ui::palette().text).opacity(if has_work { 1.0 } else { 0.4 });
        let reset = if has_work { reset.on_click(cx.listener(|this, _, _, cx| this.reset_agent_words(cx))) } else { reset };
        body.child(line("", None, reset))
    }

    fn agent_switch(
        &self,
        key: &'static str,
        label: &'static str,
        on: bool,
        cx: &mut Context<Self>,
    ) -> Div {
        let switch = ui::switch(id("switch", key), on, true)
            .on_click(cx.listener(move |this, _, _, cx| this.toggle(key, cx)));
        line(label, None, switch)
    }

    fn level_select(
        &self,
        key: &'static str,
        label: &'static str,
        chosen: &str,
        start: bool,
        cx: &mut Context<Self>,
    ) -> Div {
        let options = da::LEVELS
            .iter()
            .map(|(v, l)| (v.to_string(), l.to_string()))
            .collect();
        let select = self.select(
            id("select", key),
            chosen,
            options,
            true,
            cx,
            move |this, value, cx| {
                this.run_pages(cx, move |pages, client| {
                    if start {
                        da::choose_start_effort(&mut pages.form, client, &value);
                    } else {
                        da::choose_max_effort(&mut pages.form, client, &value);
                    }
                    Effect::None
                });
            },
        );
        line(label, None, select)
    }

    fn step_agent_pause(&mut self, up: bool, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            da::step_pause(&mut pages.form, client, up);
            Effect::None
        });
    }

    // MARK: Helper log

    /// "What the helper did in the last hour", its summary and the button that opens the log.
    fn helper_log_row(&self, row: &Row, model: &DesktopAgentModel, cx: &mut Context<Self>) -> Div {
        let Row::HelperLog { summary } = row else {
            return div();
        };
        let open = button("agent-helper-log", da::LOG_BUTTON, ui::palette().text)
            .on_click(cx.listener(|this, _, _, cx| this.open_helper_log(cx)));
        let mut body = div().flex().flex_col().child(line(da::LOG_ROW, None, open));
        if !summary.is_empty() {
            let unavailable = matches!(model.log(), LogState::Unavailable(_));
            let colour = if unavailable {
                ui::palette().warn
            } else {
                ui::palette().muted
            };
            body = body.child(
                div()
                    .pb_2()
                    .text_size(crate::ui::tpx(11.0))
                    .text_color(rgb(colour))
                    .child(summary.clone()),
            );
        }
        body
    }

    /// The Helper log as a view of the page: a Back link, one card per request, and the Mac's two texts.
    fn helper_log_view(&self, model: &DesktopAgentModel, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let back = div()
            .id("agent-log-back")
            .flex()
            .items_center()
            .gap_1()
            .text_size(crate::ui::tpx(12.0))
            .text_color(rgb(p.muted))
            .cursor_pointer()
            .on_click(cx.listener(|this, _, _, cx| this.close_helper_log(cx)))
            .child(super::glyph("icons/chevron-left.svg", 12.0, p.muted))
            .child(da::TITLE);
        let mut view = div()
            .flex()
            .flex_col()
            .gap_2()
            .child(back)
            .child(ui::heading("Helper log"));
        match model.log() {
            LogState::Unavailable(reason) => {
                view = view.child(group(None, vec![text_line(reason.clone())], None))
            }
            LogState::Loading => view = view.child(muted("Loading\u{2026}")),
            LogState::Rows(rows) if rows.is_empty() => {
                view = view.child(group(None, vec![text_line(da::LOG_EMPTY)], None))
            }
            LogState::Rows(rows) => {
                for row in rows {
                    view = view.child(Self::log_card(row));
                }
            }
        }
        view.child(muted(da::LOG_FOOTER))
    }

    fn log_card(row: &LogRow) -> Div {
        let p = ui::palette();
        let small = |text: String, colour: u32| {
            div()
                .text_size(crate::ui::tpx(11.0))
                .text_color(rgb(colour))
                .child(text)
        };
        let colour = if row.ending.starts_with("Dropped") {
            p.muted
        } else {
            p.text
        };
        let mut card = div()
            .flex()
            .flex_col()
            .gap_1()
            .p_3()
            .rounded_md()
            .bg(crate::ui::card_fill())
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(small(
                        format!("{} \u{b7} {}", row.time, row.source),
                        p.muted,
                    ))
                    .child(div().flex_1())
                    .child(small(row.ago.clone(), p.muted)),
            )
            .child(
                div()
                    .text_size(crate::ui::tpx(12.0))
                    .font_weight(gpui::FontWeight::SEMIBOLD)
                    .child(row.words.clone()),
            )
            .child(small(row.ending.clone(), colour));
        for action in &row.actions {
            card = card.child(small(action.clone(), p.text));
        }
        for step in &row.steps {
            card = card.child(small(step.clone(), p.muted));
        }
        if let Some(cost) = &row.cost {
            card = card.child(small(cost.clone(), p.muted));
        }
        if let Some(answer) = &row.answer {
            if !answer.is_empty() {
                card = card.child(small(answer.clone(), p.text));
            }
        }
        card
    }

    /// The group of the Screen page that opens this page, after the Desktop control group. macOS only, and only while Desktop control is on.
    pub(super) fn desktop_agent_link_group(&self, cx: &mut Context<Self>) -> Option<Div> {
        use ironpet_shell_core::setup::Platform;
        let tab = da::screen_link(
            Platform::current(),
            self.pages.form.bool("desktopControl.enabled"),
        )?;
        let open = button(
            "open-desktop-agent-settings",
            da::LINK_LABEL,
            ui::palette().text,
        )
        .on_click(cx.listener(move |this, _, _, cx| this.open_tab(tab, cx)));
        Some(group(
            None,
            vec![div().py_2().flex().child(open)],
            Some(da::LINK_FOOTER.to_string()),
        ))
    }
}

// MARK: Start phrase, triggers and speech to text

impl SettingsView {
    /// What the page needs from the listener, which lives in the app.
    fn wake_info(&self, cx: &mut Context<Self>) -> voice::WakeInfo {
        let pet_phrase_on = self.state.read(cx).setup.as_ref().is_some_and(|s| s.settings.load().wake_word);
        let status = crate::wake::snapshot().status;
        #[cfg(feature = "previews")]
        if let Some(info) = &self.preview_wake {
            return info.clone();
        }
        voice::WakeInfo { status, pet_name: self.pet_name(), pet_phrase_on }
    }

    /// "Start by saying Hey <companion>", its status with Try again, and the warning of a name that sounds like the pet's.
    fn start_phrase_rows(&self, cx: &mut Context<Self>) -> Vec<Div> {
        let form = &self.pages.form;
        let place = self.pages.desktop_agent.place_name().to_string();
        if !voice::supported(form) {
            return vec![self.voice_too_old_row("Start by saying \"Hey\" and the companion's name", &place)];
        }
        let phrase = voice::start_phrase(form, &self.wake_info(cx));
        let on = phrase.on;
        let mut switch = ui::switch("switch-agent-wake", on, phrase.enabled);
        if phrase.enabled {
            switch = switch.on_click(cx.listener(move |this, _, _, cx| this.set_start_phrase(!on, cx)));
        }
        let mut rows = vec![line(phrase.label, None, switch)];
        if let Some(status) = phrase.status {
            let colour = if status.unavailable { ui::palette().warn } else { ui::palette().muted };
            let mut body = div().flex().items_center().gap_2().pb_2().child(
                div().flex_1().min_w_0().text_size(ui::tpx(11.0)).text_color(rgb(colour)).child(status.text),
            );
            if status.unavailable {
                body = body.child(
                    button("agent-wake-retry", voice::TRY_AGAIN, ui::palette().text)
                        .on_click(cx.listener(|this, _, _, cx| this.retry_start_phrase(cx))),
                );
            }
            rows.push(body);
        }
        if let Some(warning) = phrase.warning {
            rows.push(div().pb_2().text_size(ui::tpx(11.0)).text_color(rgb(ui::palette().warn)).child(warning));
        }
        rows
    }

    fn voice_too_old_row(&self, label: &'static str, place: &str) -> Div {
        div().flex().flex_col().pb_2().child(line(label, None, div())).child(muted(voice::too_old_line(place)))
    }

    fn set_start_phrase(&mut self, on: bool, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            voice::set_start_phrase(&mut pages.form, client, on);
            Effect::None
        });
        self.watch_wake(cx);
    }

    fn retry_start_phrase(&mut self, cx: &mut Context<Self>) {
        crate::wake::request(crate::wake::Command::Retry);
        self.watch_wake(cx);
        cx.notify();
    }

    /// The Triggers group: each rule's line with its switch and Remove, or "No triggers yet." There is no way to make one here.
    fn triggers_group(&self, model: &DesktopAgentModel, cx: &mut Context<Self>) -> Div {
        use voice::Triggers;
        let place = model.place_name().to_string();
        let rows = if !voice::supported(&self.pages.form) {
            vec![text_line(voice::too_old_line(&place))]
        } else {
            match model.voice().triggers() {
                Triggers::Loading => vec![muted("Loading\u{2026}")],
                Triggers::Unavailable(text) => vec![text_line(text.clone())],
                Triggers::Rows(rows) if rows.is_empty() => vec![text_line(voice::TRIGGERS_EMPTY)],
                Triggers::Rows(rows) => rows.iter().map(|row| self.trigger_row(row, &place, cx)).collect(),
            }
        };
        group_with(Some(SharedString::from(voice::TRIGGERS_TITLE)), rows, Some(voice::TRIGGERS_FOOTER.to_string()))
    }

    fn trigger_row(&self, row: &voice::TriggerRow, place: &str, cx: &mut Context<Self>) -> Div {
        let (switch_id, remove_id) = (row.id.clone(), row.id.clone());
        let (on, switch_place, remove_place) = (row.enabled, place.to_string(), place.to_string());
        let switch = ui::switch(id("switch-agent-trigger", &row.id), on, true).on_click(cx.listener(move |this, _, _, cx| {
            let (trigger, place) = (switch_id.clone(), switch_place.clone());
            this.run_pages(cx, move |pages, client| {
                pages.desktop_agent.voice_mut().set_enabled(client, &trigger, !on, &place);
                Effect::None
            });
        }));
        let remove = button(id("agent-trigger-remove", &row.id), voice::TRIGGER_REMOVE, ui::palette().bad).on_click(cx.listener(move |this, _, _, cx| {
            let (trigger, place) = (remove_id.clone(), remove_place.clone());
            this.run_pages(cx, move |pages, client| {
                pages.desktop_agent.voice_mut().remove(client, &trigger, &place);
                Effect::None
            });
        }));
        div().flex().items_center().gap_2().py_1().child(div().flex_1().min_w_0().text_size(ui::tpx(12.0)).child(row.line.clone())).child(switch).child(remove)
    }

    /// The Speech to text group: where the agent's own speech is read, the server's address, model and key, and what is wrong.
    fn agent_speech_group(&self, model: &DesktopAgentModel, cx: &mut Context<Self>) -> Div {
        let place = model.place_name().to_string();
        let title = Some(SharedString::from(voice::SPEECH_TITLE));
        if !voice::supported(&self.pages.form) {
            return group_with(title, vec![text_line(voice::too_old_line(&place))], None);
        }
        let speech = voice::speech(&self.pages.form);
        let choices = [("onDevice", voice::device_label(&place)), ("server", voice::SPEECH_SERVER.to_string())];
        let items = choices
            .into_iter()
            .map(|(value, name)| {
                let chosen = speech.provider == value;
                super::segment(id("agent-speech", value), name, chosen, true).on_click(cx.listener(move |this, _, _, cx| {
                    this.run_pages(cx, move |pages, client| {
                        voice::choose_speech_provider(&mut pages.form, client, value);
                        Effect::None
                    });
                }))
            })
            .collect();
        let mut rows = vec![line(voice::SPEECH_ROW, None, super::segmented(items)), muted(speech.privacy_note(&place)).pb_2()];
        if speech.is_server() {
            let inputs = &self.inputs.desktop_agent;
            rows.push(line(voice::SERVER_ADDRESS, None, div().w(px(220.0)).child(framed(inputs.speech_url.input.clone()))));
            rows.push(line(voice::SERVER_MODEL, None, div().w(px(220.0)).child(framed(inputs.speech_model.input.clone()))));
            if let Some(picker) = self.api_key_picker("desktopSpeech", "API key", cx) {
                rows.push(picker);
                rows.push(muted(voice::KEY_HELP).pb_2());
            }
            if let Some(problem) = speech.problem() {
                rows.push(div().pb_2().text_size(ui::tpx(11.0)).text_color(rgb(ui::palette().warn)).child(problem));
            }
        }
        group_with(title, rows, Some(voice::SPEECH_FOOTER.to_string()))
    }

    /// Saves the address and the model on Return or when a field loses focus, as one change of the whole choice.
    fn commit_speech_fields(&mut self, cx: &mut Context<Self>) {
        let inputs = &self.inputs.desktop_agent;
        let (url, model) = (inputs.speech_url.input.read(cx).text().to_string(), inputs.speech_model.input.read(cx).text().to_string());
        self.run_pages(cx, move |pages, client| {
            voice::commit_speech_fields(&mut pages.form, client, &url, &model);
            Effect::None
        });
    }
}
