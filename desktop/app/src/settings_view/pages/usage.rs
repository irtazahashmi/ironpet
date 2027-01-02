//! Settings, Usage: the range, the chart and the table of recent actions.

use gpui::{div, prelude::*, px, relative, rgb, Context, Div, SharedString, Stateful};
use ironpet_shell_core::usage::{self, Range};

use super::{Effect, SettingsView, feature_colour, group, id, line, muted, segment, segmented, text_line};
use crate::ui;

const USAGE_NOTE: &str = "Only what ironpet runs itself: chat (Telegram included), automation prompts, meeting summaries and transcription. Band sessions and Claude Code or Codex sessions started elsewhere are not counted. Numbers come from the harness or provider, never estimated, and stay on the host.";
const USAGE_TABLE_NOTE: &str = "A dash means the harness or provider did not report it. Time is the turn length for pets and the audio length the provider reported for transcription.";

impl SettingsView {
    pub(super) fn usage_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        use ironpet_shell_core::usage::Metric;
        let p = ui::palette();
        let model = &self.pages.usage;
        let ranges: Vec<Stateful<Div>> = Range::ALL
            .into_iter()
            .map(|range| {
                segment(id("range", range.label()), range.label(), model.range() == range, true).on_click(cx.listener(
                    move |this, _, _, cx| {
                        this.usage_hover = None;
                        this.run_pages(cx, move |pages, client| {
                            pages.usage.set_range(range);
                            pages.usage.load(client);
                            Effect::None
                        })
                    },
                ))
            })
            .collect();
        let metrics: Vec<Stateful<Div>> = Metric::ALL
            .into_iter()
            .map(|metric| {
                segment(id("metric", metric.label()), metric.label(), self.usage_metric == metric, true).on_click(cx.listener(
                    move |this, _, _, cx| {
                        this.usage_metric = metric;
                        this.usage_hover = None;
                        cx.notify();
                    },
                ))
            })
            .collect();
        let mut head = vec![line("Range", None, segmented(ranges)), line("Chart", None, segmented(metrics))];
        let mut note = String::new();
        if let Some(usage) = model.usage() {
            head.push(div().py_2().text_size(crate::ui::tpx(12.0)).child(usage::summary_line(usage.today_cost, usage.range_cost)));
            head.push(self.usage_chart(usage, cx));
            if self.usage_metric == Metric::Cost && usage.uncosted_events > 0 {
                let n = usage.uncosted_events;
                note = format!("{n} {} in this range reported no cost and count as 0.\n", if n == 1 { "request" } else { "requests" });
            }
        }
        note.push_str(USAGE_NOTE);
        let mut rows: Vec<Div> = Vec::new();
        let groups = model.usage().map(|u| u.groups()).unwrap_or_default();
        if groups.is_empty() {
            rows.push(text_line(model.empty_text()).text_color(rgb(p.muted)));
        }
        let has_groups = !groups.is_empty();
        for group_ in groups {
            let mut table = div().py_2().flex().flex_col().gap_1p5().child(
                div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(group_.title),
            );
            for row in group_.rows {
                table = table.child(
                    div()
                        .pl_3()
                        .flex()
                        .flex_col()
                        .child(
                            div()
                                .flex()
                                .gap_3()
                                .text_size(crate::ui::tpx(12.0))
                                .child(div().flex_1().min_w(px(0.0)).child(row.model))
                                .child(div().child(row.requests))
                                .child(div().w(px(70.0)).flex().justify_end().child(row.time))
                                .children(row.cost.map(|c| div().w(px(60.0)).flex().justify_end().child(c))),
                        )
                        .child(muted(row.tokens)),
                );
            }
            rows.push(table);
        }
        if has_groups {
            rows.push(div().py_2().child(muted(USAGE_TABLE_NOTE)));
        }
        vec![
            group(None, head, Some(note)),
            group(Some("By feature and model"), rows, None),
        ]
    }

    /// The Mac's stacked bar chart: one column per day or hour, the axis on the right, and the legend under it. Pointing at a
    /// column shows what each feature added.
    fn usage_chart(&self, usage: &ironpet_shell_core::usage::Usage, cx: &mut Context<Self>) -> Div {
        use ironpet_shell_core::usage::{axis_label, feature_ids, feature_title, value_label};
        let p = ui::palette();
        let metric = self.usage_metric;
        let offset = {
            use chrono::Offset;
            chrono::Local::now().offset().fix().local_minus_utc()
        };
        let chart = usage::chart(usage, metric, offset);
        let plot_h = 130.0;
        let top = chart.top();
        let count = chart.columns.len().max(1) as f32;
        let mut plot = div().relative().flex_1().h(px(plot_h)).border_t_1().border_b_1().border_color(ui::divider());
        for tick in &chart.ticks {
            plot = plot.child(
                div().absolute().left(px(0.0)).right(px(0.0)).top(px(plot_h - (*tick / top) as f32 * plot_h)).h(px(1.0)).bg(ui::divider()),
            );
        }
        let mut columns = div().absolute().top(px(0.0)).bottom(px(0.0)).left(px(0.0)).right(px(0.0)).flex();
        let mut labels = div().flex().h(px(16.0)).mt_1();
        for (index, column) in chart.columns.iter().enumerate() {
            let mut bar = div().w(relative(0.7)).flex().flex_col().justify_end();
            // The first feature is at the bottom, so the stack is added from the last one down.
            for (feature, value) in column.parts.iter().rev() {
                bar = bar.child(div().h(px((*value / top) as f32 * plot_h)).bg(rgb(feature_colour(feature))));
            }
            let hovered = self.usage_hover == Some(index);
            columns = columns.child(
                div()
                    .id(SharedString::from(format!("usage-column-{index}")))
                    .flex_1()
                    .h_full()
                    .flex()
                    .flex_col()
                    .justify_end()
                    .items_center()
                    .when(hovered, |c| c.bg(crate::ui::hover_fill()))
                    .on_hover(cx.listener(move |this, over: &bool, _, cx| {
                        if *over {
                            this.usage_hover = Some(index);
                        } else if this.usage_hover == Some(index) {
                            this.usage_hover = None;
                        }
                        cx.notify();
                    }))
                    .child(bar),
            );
            labels = labels.child(
                div().flex_1().flex().justify_center().text_size(crate::ui::tpx(10.0)).text_color(rgb(p.muted)).child(
                    div().flex_none().whitespace_nowrap().child(column.label.clone()),
                ),
            );
        }
        plot = plot.child(columns);
        if chart.columns.iter().all(|c| c.parts.is_empty()) {
            plot = plot.child(
                div().absolute().top(px(0.0)).bottom(px(0.0)).left(px(0.0)).right(px(0.0)).flex().items_center().justify_center().child(muted("No data")),
            );
        }
        if let Some(column) = self.usage_hover.and_then(|i| chart.columns.get(i).map(|c| (i, c))).filter(|(_, c)| !c.parts.is_empty()) {
            let (index, column) = column;
            let mut tip = div()
                .absolute()
                .top(px(0.0))
                .w(px(200.0))
                .px_2()
                .py_1()
                .rounded(px(6.0))
                .bg(ui::popover_bg())
                .border_1()
                .border_color(ui::popover_edge())
                .text_size(crate::ui::tpx(10.0))
                .flex()
                .flex_col()
                .child(div().font_weight(gpui::FontWeight::SEMIBOLD).child(column.title.clone()));
            // Right of the column, or left of it in the second half.
            tip = if (index as f32) < count / 2.0 {
                tip.left(relative((index as f32 + 1.0) / count))
            } else {
                tip.right(relative(1.0 - index as f32 / count))
            };
            for (feature, value) in &column.parts {
                tip = tip.child(
                    div()
                        .flex()
                        .items_center()
                        .gap_1p5()
                        .child(div().size(px(7.0)).rounded_full().bg(rgb(feature_colour(feature))))
                        .child(div().flex_1().child(feature_title(feature)))
                        .child(div().child(value_label(metric, *value))),
                );
            }
            tip = tip.child(
                div()
                    .mt_0p5()
                    .pt_0p5()
                    .border_t_1()
                    .border_color(ui::divider())
                    .flex()
                    .font_weight(gpui::FontWeight::SEMIBOLD)
                    .child(div().flex_1().child("Total"))
                    .child(div().child(value_label(metric, column.total))),
            );
            plot = plot.child(gpui::deferred(tip).with_priority(2));
        }
        let mut axis = div().relative().w(px(48.0)).h(px(plot_h)).flex_none();
        for tick in &chart.ticks {
            axis = axis.child(
                div()
                    .absolute()
                    .left(px(6.0))
                    .top(px(plot_h - (*tick / top) as f32 * plot_h - 6.0))
                    .text_size(crate::ui::tpx(10.0))
                    .text_color(rgb(p.muted))
                    .child(axis_label(metric, *tick)),
            );
        }
        let mut legend = div().flex().flex_wrap().gap_x_4().gap_y_1().pt_2();
        for feature in feature_ids() {
            legend = legend.child(
                div()
                    .flex()
                    .items_center()
                    .gap_1p5()
                    .text_size(crate::ui::tpx(11.0))
                    .child(div().size(px(7.0)).rounded_full().bg(rgb(feature_colour(feature))))
                    .child(feature_title(feature)),
            );
        }
        div()
            .py_2()
            .flex()
            .flex_col()
            .child(div().flex().child(div().flex_1().flex().flex_col().child(plot).child(labels)).child(axis))
            .child(legend)
    }
}
