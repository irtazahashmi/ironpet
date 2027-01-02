//! Settings, Voice: the server and models, the speech and words, the wake phrase and the spoken conversation.

use std::time::Duration;

use gpui::{div, prelude::*, px, rgb, Context, Div, SharedString};
use ironpet_shell_core::data_actions::Action;
use ironpet_shell_core::setup::SettingsTab;
use ironpet_shell_core::shortcuts::Shortcut;

use super::{Effect, Field, SettingsView, button, form_text, framed, group, group_with, id, line, muted, pressable, segment, segmented, stacked, stepper};
use crate::ui;

const VOICE_NOTE: &str = "Hold the shortcut or the chat's microphone button, speak, and let go. The text lands in the chat box. With Hold to talk off, press once to start and again to stop. Esc cancels.";
const SERVER_NOTE: &str = "One OpenAI-style server does both: /audio/transcriptions for voice notes and /audio/speech for replies. ironpet ships no models. While voice notes are off, nothing is sent except a reply you read with its speaker button; with a remote server, recordings and reply text leave the host. The key is kept on the host and is never shown again.";
const SPOKEN_NOTE: &str = "Press the shortcut and talk. When you stop, or press it again, what you said is sent to the chat as a message, in the same conversation as the messages you type. After the reply, and after the pet has read it aloud, it listens again until you press Esc. The microphone is off while the reply is written and read. It needs voice notes on, since the same server transcribes it. Jobs the chat starts while a reply is being read aloud say when they are done, failed or need an OK, unless no speech model is set.";
const WAKE_NOTE: &str = "Off by default. While it is on, the microphone is open and each stretch of speech is read by the model on this computer, which only checks whether it opens with the phrase. Nothing is kept or sent. The microphone closes during a spoken conversation and listens again when it ends. Turning it off closes the microphone at once.";

impl SettingsView {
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
    pub(in crate::settings_view) fn heard_line_shown(&self, cx: &mut Context<Self>) -> bool {
        let saved = self.state.read(cx).setup.as_ref().map(|s| s.settings.load());
        saved.is_some_and(|s| ironpet_shell_core::wake_word::heard_rows(s.wake_word, s.wake_heard_shown).1)
    }

    /// Redraws twice a second while the listener or the download changes, and stops when nothing moves any more.
    pub(super) fn watch_wake(&mut self, cx: &mut Context<Self>) {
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

    pub(super) fn add_word(&mut self, cx: &mut Context<Self>) {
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

    pub(super) fn save_word(&mut self, id: &str, cx: &mut Context<Self>) {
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

    /// Sends the key in the field to the host and empties the field. The screen keeps nothing of it.
    pub(super) fn save_voice_key(&mut self, cx: &mut Context<Self>) {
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

    /// Test connection. Like the Mac, it saves the server fields and a typed key first, so the host tests what the fields show.
    pub(super) fn test_voice(&mut self, cx: &mut Context<Self>) {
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

    pub(super) fn voice_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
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
}
