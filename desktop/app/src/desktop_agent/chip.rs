//! The chip by the avatar that names the running task, after `DesktopAgentPill`'s task chip: the task cut to one line, how long it has
//! run when Show task time is on, and an x that stops the task. The agent stays on.

use gpui::{div, px, rgb, svg, App, Div, Entity, InteractiveElement as _, IntoElement, ParentElement as _, Render, StatefulInteractiveElement as _, Styled as _, Window};
use ironpet_shell_core::desktop_agent::Chip;
use ironpet_shell_core::desktop_agent_ui::ChipLines;

pub const CHIP_W: f32 = 250.0;

/// The window's height: the task line, and the detail line when there is one.
pub fn chip_height(lines: &ChipLines) -> f32 {
    18.0 + 17.0 + if lines.detail.is_some() { 17.0 } else { 0.0 }
}

pub fn now_seconds() -> f64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0)
}

/// The chip: two lines and the x. `dark` follows the app's theme.
pub fn chip(lines: &ChipLines, dark: bool, on_x: impl Fn(&mut Window, &mut App) + 'static) -> Div {
    let (back, text, muted, edge) = if dark { (0x212121, 0xF2F2F7, 0x98989D, 0x3A3A3C) } else { (0xFAFAFA, 0x1B1B1B, 0x6B6B70, 0xD8D8DC) };
    let x = div()
        .id("desktop-agent-chip-x")
        .absolute()
        .top(px(6.0))
        .right(px(6.0))
        .size(px(18.0))
        .flex()
        .items_center()
        .justify_center()
        .rounded_full()
        .bg(rgb(if dark { 0x3A3A3C } else { 0xE9E9EC }))
        .cursor_pointer()
        .child(svg().path("icons/x.svg").size(px(8.0)).text_color(rgb(muted)))
        .on_click(move |_, window, cx| on_x(window, cx));
    let mut body = div()
        .relative()
        .w(px(CHIP_W))
        .px(px(12.0))
        .py(px(9.0))
        .flex()
        .flex_col()
        .gap(px(2.0))
        .rounded(px(12.0))
        .bg(rgb(back))
        .border_1()
        .border_color(rgb(edge))
        .child(
            div()
                .pr(px(20.0))
                .text_size(px(13.0))
                .font_weight(gpui::FontWeight::MEDIUM)
                .text_color(rgb(text))
                .overflow_hidden()
                .text_ellipsis()
                .whitespace_nowrap()
                .child(lines.title.clone()),
        );
    if let Some(detail) = &lines.detail {
        body = body.child(div().text_size(px(12.0)).text_color(rgb(muted)).child(detail.clone()));
    }
    body.child(x)
}

/// The chip window's content.
pub struct ChipView {
    pub state: Entity<crate::state::AppState>,
}

impl ChipView {
    pub fn lines(chip: &Chip) -> ChipLines {
        chip.lines(now_seconds())
    }
}

impl Render for ChipView {
    fn render(&mut self, window: &mut Window, cx: &mut gpui::Context<Self>) -> impl IntoElement {
        let system_is_light = matches!(window.appearance(), gpui::WindowAppearance::Light | gpui::WindowAppearance::VibrantLight);
        crate::ui::set_mode(self.state.read(cx).theme.resolve(system_is_light));
        let Some(shown) = self.state.read(cx).desktop_agent.chip().cloned() else { return div() };
        let state = self.state.clone();
        div().size_full().child(chip(&Self::lines(&shown), !crate::ui::is_light(), move |_, cx| state.update(cx, |s, _| s.desktop_agent_stop_task())))
    }
}
