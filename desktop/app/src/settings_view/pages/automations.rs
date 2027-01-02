//! Settings, Automations: the approval switches, the weekly review and the project rules.

use gpui::{div, prelude::*, px, Context, Div, SharedString};
use ironpet_shell_core::settings_form;

use super::{Effect, SettingsView, framed, group, id, line, segment, stepper};

const AUTO_APPROVE_NOTE: &str = "Scripts a pet writes can run shell commands without review. A command, script or prompt a pet writes waits for your Approve first, unless auto-approve is on.";
const AUTO_FIX_NOTE: &str = "When a poll, script, shell command or prompt fails, ironpet sends the error to the current chat and asks your pet to fix it with the automation tools. Changes to a command, script or prompt still wait for your Approve. At most one request per automation every 6 hours, and only after it has run fine since the last one.";
const NUDGES_NOTE: &str = "Quiet holds back the welcome-back summary and new task suggestions. Outside work hours, reminders and those bubbles also wait. Approvals, failures and automations you scheduled still come through.";

impl SettingsView {
    /// The approval, failure, nudge and timing settings that apply to every automation.
    pub(super) fn automations_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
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
}
