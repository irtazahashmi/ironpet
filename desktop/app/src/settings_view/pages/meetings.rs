//! Settings, Meetings: the switches, the speakers and stored voices, and Keep recordings.

use gpui::{div, prelude::*, px, rgb, Context, Div, SharedString};
use ironpet_shell_core::host_parts::Control;
use ironpet_shell_core::meeting_live;
use ironpet_shell_core::meeting_page::{self, MeetingAction};
use ironpet_shell_core::pages::PagesHost;
use ironpet_shell_core::shortcuts::Shortcut;

use super::{Effect, Field, SettingsView, button, framed, glyph, group, id, line, meetings_switch, muted};
use crate::ui;

const MEETINGS_NOTE: &str = "Off by default. Turning it on needs speech: a voice server under Voice, or the models on the server's computer when that is a Windows or Linux computer. When on, \"Start meeting transcript\" appears in the pet's menu. It records your microphone as Me and one app's audio as Them, sends both to that server in chunks, and keeps the audio and transcript in ~/.ironpet/meetings on the host. \"Record meeting in the room\" in the same menu records only your microphone, like a voice recorder, and tells the speakers apart by voice. Tell everyone on the call or in the room.";
const MIC_IGNORE_NOTE: &str = "Apps here never count as holding the microphone for a call: ironpet makes no call offer for them and still speaks replies while they listen. Add dictation apps this way. Choosing an app also covers its helper processes.";
const SPEAKERS_NOTE: &str = "Splits the other side of a call into speakers. After a meeting ironpet asks who each unnamed voice is, and recognises named voices in later meetings. Voiceprints are biometric data. Each device keeps them in its own encrypted store. Named voices sync to the devices you have paired with the host and nowhere else, and forgetting a voice forgets it on those devices too. The people recognised have not consented, so tell them. Turning this on downloads about 21 MB of models once.";
const CALLS_NOTE: &str = "When another app, such as WhatsApp, Zoom or a browser, uses your microphone for about 10 seconds, PET asks whether to record the call. Nothing is recorded until you click Record.";
const ROOM_NOTE: &str = "Off by default. About 5 minutes before an event that has a location and no Zoom, Teams, Meet or other call link, PET asks whether to record it in the room, and names the meeting after the event. ironpet reads event titles, locations, links and notes on the host only, and changes nothing in your calendar. Nothing is recorded until you click Record in the room.";
const SUMMARY_NOTE: &str = "When a meeting ends, the transcript is sent to the summary harness, which only gets the meeting folder and has every permission request refused: it can read the transcript and answer, and it cannot change files or run commands. ironpet writes summary.md itself. The server, model and key are the ones under Voice.";

impl SettingsView {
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

    pub(super) fn ignore_app(&mut self, cx: &mut Context<Self>) {
        let entry = self.inputs.ignore_app.read(cx).text().to_string();
        self.run_pages(cx, move |pages, client| {
            if pages.form.ignore_mic_app(client, &entry) {
                Effect::Clear(Field::IgnoreApp)
            } else {
                Effect::None
            }
        });
    }

    fn meeting_act(&mut self, action: MeetingAction, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.meetings.act(client, &action);
            Effect::None
        });
    }

    /// Names a speaker of the last meeting with what was typed in its field.
    /// Who records when Start is pressed, and the server's name for the texts.
    pub(super) fn meeting_route(&self, cx: &Context<Self>) -> (ironpet_shell_core::meeting_recorder::Route, String, Option<String>) {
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
    pub(crate) fn press_start_meeting(&mut self, app: Option<&'static str>, cx: &mut Context<Self>) {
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
    pub(super) fn toggle_meetings_here(&mut self, cx: &mut Context<Self>) {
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

    pub(super) fn name_speaker(&mut self, id: i64, cx: &mut Context<Self>) {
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

    pub(super) fn commit_voice_rename(&mut self, cx: &mut Context<Self>) {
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
    pub(super) fn enter_voice_key(&mut self, cx: &mut Context<Self>) {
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

    pub(super) fn meetings_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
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
}
