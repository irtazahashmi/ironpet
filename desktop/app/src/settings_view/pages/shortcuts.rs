//! Settings, Keyboard shortcuts: one row for each shortcut, with its chip, the recording field, Reset and Reset all.

use gpui::{div, prelude::*, px, rgb, Context, Div};
use ironpet_shell_core::setup::SettingsTab;
use ironpet_shell_core::shortcuts::{self, Shortcut};

use super::{SettingsView, Synced, button, chip_text, group, id, line, muted, muted_value, shortcut_chip_text, shortcut_line};
use crate::ui;

const FIXED_KEY_NOTE: &str = "Typing key, can't be changed";
const CHANGE_SHORTCUT_LINK: &str = "Change in Keyboard shortcuts";
/// What a recording field says until a combination is pressed. The Mac's wording.
const RECORDING_TEXT: &str = "Type shortcut\u{2026}";

impl SettingsView {
    /// The field and last shown text of a shortcut.
    pub(in crate::settings_view) fn shortcut_input(&self, shortcut: Shortcut) -> &Synced {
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

    pub(in crate::settings_view) fn shortcut_input_mut(&mut self, shortcut: Shortcut) -> &mut Synced {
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
    pub(in crate::settings_view) fn sync_shortcut_inputs(&mut self, cx: &mut Context<Self>) {
        let saved = self.state.read(cx).setup.as_ref().map(|s| s.settings.load()).unwrap_or_default();
        for shortcut in Shortcut::ALL {
            let text = shortcut.text(&saved);
            self.shortcut_input_mut(shortcut).sync(&text, false, cx);
        }
    }

    /// Saves a typed shortcut: a combination that does not parse or that another shortcut uses is refused with its reason, empty turns
    /// it off. The loop that owns the OS registrations registers them again.
    pub(in crate::settings_view) fn save_shortcut(&mut self, shortcut: Shortcut, cx: &mut Context<Self>) {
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
    pub(in crate::settings_view) fn reset_shortcut(&mut self, shortcut: Shortcut, cx: &mut Context<Self>) {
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
    pub(in crate::settings_view) fn reset_all_shortcuts(&mut self, cx: &mut Context<Self>) {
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
    pub(in crate::settings_view) fn set_shortcut_editing(&mut self, shortcut: Option<Shortcut>, cx: &mut Context<Self>) {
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
    pub(in crate::settings_view) fn record_shortcut_key(&mut self, shortcut: Shortcut, event: &gpui::KeyDownEvent, cx: &mut Context<Self>) {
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
    pub(in crate::settings_view) fn cancel_shortcut_edit(&mut self, cx: &mut Context<Self>) {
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
    pub(super) fn shortcuts_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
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
    pub(super) fn shortcut_link_row(&self, shortcut: Shortcut, cx: &mut Context<Self>) -> Div {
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
}
