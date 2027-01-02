//! Settings, Permissions: the folders and commands the pets may use.

use gpui::{div, prelude::*, px, rgb, Context, Div, SharedString};

use super::{SettingsView, button, group, line, muted, pill};
use crate::ui;

impl SettingsView {
    /// What the system lets ironpet do, each with the button that opens the system page where the person changes it.
    pub(super) fn permissions_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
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
            ironpet_shell_core::permissions::tools_section(&state.snapshot, self.permissions.kind())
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
}
