//! Settings, Screen: capture, its history and the apps it skips.

use gpui::{div, prelude::*, px, rgb, Context, Div, SharedString};
use ironpet_shell_core::data_actions::Action;
use ironpet_shell_core::host_parts::Control;

use super::{Effect, Field, OpenScreen, SettingsView, button, framed, glyph, group, id, line, muted, muted_value, ocr_note, screen_note, stepper};
use crate::ui;

const JOURNAL_NOTE: &str = "Once an hour while you are active, and once more when the day ends, your active agent writes a few lines about what you did, from your screen captures (when capture is on), meetings, tasks, chat and agent runs. Only text ironpet already keeps is sent, only to that agent, and the entries stay in ~/.ironpet/ironpet.db on the host. Excluded apps, private windows and denied sites never reach it. Your pets can read it with the journal_get tool.";
const EXCLUDE_NOTE: &str = "These apps are not read at all. Password managers, authenticator apps and private browser windows are always excluded and do not need to be listed.";
const DESKTOP_NOTE: &str = "Off by default. When on, your pets can read and operate other apps through Accessibility with the desktop_* tools, using the Accessibility access ironpet has. They press buttons, set text, pick options, tick boxes, expand rows and focus elements, open web addresses, and can press keys in one app. They send no mouse events. Password fields, password managers, the apps you excluded from screen capture and private browser windows are never read or operated, and nothing works while capture is paused. An action on an element or window that says send, pay, delete, submit or buy waits for your Approve. So does a key press of Cmd+Return, Cmd+Q or Cmd+W, or of Return or a Cmd combo in such a window. A window picture needs Screen Recording access.";
const WEEKLY_REVIEW_NOTE: &str = "Once a week your agent reads the time ledger and what screen capture saw, finds the routines that cost the most time, and posts one report to the chat with a way to make each one faster. The agent can only read: it cannot change files, tasks or automations, or send anything. The report stays on the host.";
const PROJECT_RULES_NOTE: &str = "The first matching rule files the time under that project. An address pattern such as github.com/acme/* counts every page under it as the project. An app name or bundle id counts everything in that app. Agents read the result with time_report and group_by project.";

impl SettingsView {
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

    pub(super) fn add_project_rule(&mut self, cx: &mut Context<Self>) {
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

    pub(super) fn exclude_app(&mut self, cx: &mut Context<Self>) {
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

    fn include_app(&mut self, entry: String, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.form.include_app(client, &entry);
            Effect::None
        });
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

    pub(super) fn screen_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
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
}
