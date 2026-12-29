//! Settings, General, Skills: every skill that ships with ironpet, its state on the server's computer, Install, Update, Reinstall and
//! Remove, and the switch that keeps them current. What each row says is decided in `ironpet_shell_core::skills`.

use gpui::{div, prelude::*, px, rgb, Context, Div};
use ironpet_shell_core::skills::{self, SkillRow};

use super::{group, line, muted, SettingsView};
use crate::settings_view::Effect;
use crate::ui::{self, button};

impl SettingsView {
    pub(super) fn skills_group(&self, cx: &mut Context<Self>) -> Div {
        let (host_name, same) = self
            .state
            .read(cx)
            .setup
            .as_ref()
            .map(|s| (s.host_name.clone(), s.same_computer()))
            .unwrap_or_default();
        let model = &self.pages.skills;
        if model.too_old() {
            return group(Some("Skills"), vec![muted(skills::too_old_text(&host_name)).py_2()], None);
        }
        if let Some(error) = model.error() {
            return group(Some("Skills"), vec![muted(error.to_string()).py_2()], None);
        }
        if model.list.is_none() {
            return group(Some("Skills"), vec![muted("Reading the skills.").py_2()], None);
        }
        let mut rows: Vec<Div> = model.rows().iter().enumerate().map(|(ix, row)| self.skill_row(ix, row, cx)).collect();
        let switch = ui::switch("switch-skills-auto", model.auto_update(), !self.busy && !model.is_busy())
            .on_click(cx.listener(|this, _, _, cx| this.toggle_skills_auto(cx)));
        rows.push(line(skills::AUTO_LABEL, None, switch));
        let note = model.note.clone().map(|n| format!("{n} {}", skills::footer(&host_name, same))).unwrap_or_else(|| skills::footer(&host_name, same));
        group(Some("Skills"), rows, Some(note))
    }

    fn skill_row(&self, ix: usize, row: &SkillRow, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let idle = !self.busy && !self.pages.skills.is_busy();
        let working = self.pages.skills.busy.as_deref() == Some(row.name.as_str());
        let status_colour = if skills::needs_update(row) { p.warn } else { p.muted };
        let name = row.name.clone();
        let mut buttons = div().flex().items_center().gap_2().child(
            button(("skill-install", ix), if working { "Working" } else { skills::primary_button(row) }, p.text).on_click({
                let name = name.clone();
                cx.listener(move |this, _, _, cx| {
                    if !idle {
                        return;
                    }
                    let name = name.clone();
                    this.run_pages(cx, move |pages, client| {
                        pages.skills.install(client, &name);
                        Effect::None
                    });
                })
            }),
        );
        if skills::can_remove(row) {
            buttons = buttons.child(button(("skill-remove", ix), "Remove", p.text).on_click({
                let name = name.clone();
                cx.listener(move |this, _, _, cx| {
                    if !idle {
                        return;
                    }
                    let name = name.clone();
                    this.run_pages(cx, move |pages, client| {
                        pages.skills.remove(client, &name);
                        Effect::None
                    });
                })
            }));
        }
        let head = div()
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
                    .child(div().text_size(crate::ui::tpx(12.0)).child(row.name.clone()))
                    .child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(status_colour)).child(skills::status_text(row))),
            )
            .child(div().flex_none().child(buttons));
        let problem = self.pages.skills.problems.get(&row.name).map(|text| div().pb_2().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.bad)).child(text.clone()));
        div().flex().flex_col().child(head).children(problem)
    }

    fn toggle_skills_auto(&mut self, cx: &mut Context<Self>) {
        let on = !self.pages.skills.auto_update();
        self.run_pages(cx, move |pages, client| {
            pages.skills.set_auto(client, on);
            Effect::None
        });
    }
}
