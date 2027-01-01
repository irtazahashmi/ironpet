//! "Who is this?": opens after a meeting ends when it left voices with no name. Each voice has a clip to play, a line it said and a
//! name field, as the Mac's `SpeakerPrompt` has. The calls are the Settings, Meetings page's (`MeetingAction`), and the window closes
//! when no voice is left to name.

use std::collections::BTreeMap;

use gpui::{
    div, px, rgb, size, App, AppContext as _, Bounds, Context, Entity, InteractiveElement as _, IntoElement, ParentElement as _, Render,
    SharedString, StatefulInteractiveElement as _, Styled as _, TitlebarOptions, Window, WindowBounds, WindowKind, WindowOptions,
};
use ironpet_shell_core::meeting_page::{self, MeetingAction, MeetingModel, MeetingState};
use ironpet_shell_core::pages::PagesHost;

use crate::text_input::TextInput;
use crate::ui;

pub struct SpeakerPrompt {
    model: MeetingModel,
    names: BTreeMap<i64, Entity<TextInput>>,
    speaker: Option<crate::voice_io::Speaker>,
}

impl SpeakerPrompt {
    pub fn new(state: MeetingState) -> Self {
        Self { model: MeetingModel { state: Some(state), error: None }, names: BTreeMap::new(), speaker: None }
    }

    pub fn sync_inputs(&mut self, cx: &mut Context<Self>) {
        let ids: Vec<i64> = self.model.state.as_ref().map(|s| s.speakers.iter().map(|x| x.id).collect()).unwrap_or_default();
        self.names.retain(|id, _| ids.contains(id));
        for id in ids {
            self.names.entry(id).or_insert_with(|| cx.new(|cx| TextInput::new("Name", cx)));
        }
    }

    fn act(&mut self, action: MeetingAction, window: &mut Window, cx: &mut Context<Self>) {
        let Some(client) = crate::meeting_panel::client_of(cx) else { return };
        let mut model = self.model.clone();
        let task = cx.background_spawn(async move {
            model.act(client.as_ref(), &action);
            model
        });
        cx.spawn_in(window, async move |this, cx| {
            let model = task.await;
            let _ = this.update_in(cx, |this, window, cx| {
                this.model = model;
                this.sync_inputs(cx);
                if this.model.error.is_none() && this.model.state.as_ref().is_some_and(|s| s.speakers.is_empty()) {
                    window.remove_window();
                }
                cx.notify();
            });
        })
        .detach();
    }

    fn play(&mut self, id: i64, cx: &mut Context<Self>) {
        let Some(client) = crate::meeting_panel::client_of(cx) else { return };
        let task = cx.background_spawn(async move { PagesHost::meeting_clip(client.as_ref(), id) });
        cx.spawn(async move |this, cx| {
            let result = task.await;
            let _ = this.update(cx, |this, cx| {
                match result.and_then(|wav| crate::voice_io::Speaker::open().and_then(|s| s.play(&wav).map(|()| s))) {
                    Ok(speaker) => {
                        this.speaker = Some(speaker);
                        this.model.error = None;
                    }
                    Err(e) => this.model.error = Some(e),
                }
                cx.notify();
            });
        })
        .detach();
    }
}

impl Render for SpeakerPrompt {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        ui::follow_appearance(window);
        // The Text size is the main window's. The buttons this window shares with it draw at Medium.
        ui::set_text_scale(1.0);
        let p = ui::palette();
        let mut list = div().id("speaker-list").overflow_y_scroll().flex().flex_col().gap_2().p_4().size_full().bg(rgb(p.content_bg)).text_color(rgb(p.text));
        list = list.child(div().text_size(px(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).child("Who is this?"));
        let Some(state) = self.model.state.clone() else { return list };
        for speaker in &state.speakers {
            let sid = speaker.id;
            let mut card = div().flex().flex_col().gap_1p5().p_2().rounded_md().bg(ui::field_fill()).child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(if speaker.has_clip {
                        ui::button(SharedString::from(format!("play-{sid}")), "Play", p.text)
                            .on_click(cx.listener(move |this, _, _, cx| this.play(sid, cx)))
                            .into_any_element()
                    } else {
                        div().text_size(px(11.0)).text_color(rgb(p.muted)).child("No clip").into_any_element()
                    })
                    .child(div().text_size(px(11.0)).font_weight(gpui::FontWeight::MEDIUM).child(speaker.title())),
            );
            if let Some(line) = &speaker.line {
                card = card.child(div().text_size(px(11.0)).text_color(rgb(p.muted)).child(format!("\u{201C}{line}\u{201D}")));
            }
            if let Some(suggestion) = &speaker.suggestion {
                let named = suggestion.clone();
                card = card.child(
                    div().flex().items_center().gap_2().child(div().text_size(px(12.0)).child(format!("Is this {suggestion}?"))).child(
                        ui::button(SharedString::from(format!("yes-{sid}")), "Yes", p.text).on_click(cx.listener(move |this, _, window, cx| {
                            this.act(MeetingAction::Name { speaker: sid, name: named.clone() }, window, cx)
                        })),
                    ),
                );
            }
            let Some(input) = self.names.get(&sid).cloned() else { continue };
            let typed = input.read(cx).text().to_string();
            let mut save = ui::button(SharedString::from(format!("save-{sid}")), "Save", if typed.trim().is_empty() { p.muted } else { p.text });
            if !typed.trim().is_empty() {
                let name = typed.trim().to_string();
                save = save.on_click(cx.listener(move |this, _, window, cx| this.act(MeetingAction::Name { speaker: sid, name: name.clone() }, window, cx)));
            }
            card = card.child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(ui::framed(input))
                    .child(save)
                    .child(ui::button(SharedString::from(format!("ignore-{sid}")), "Ignore", p.muted).on_click(cx.listener(move |this, _, window, cx| {
                        this.act(MeetingAction::Dismiss { speaker: sid, mixed: false }, window, cx)
                    })))
                    .child(ui::button(SharedString::from(format!("mixed-{sid}")), "Two people mixed", p.muted).on_click(cx.listener(
                        move |this, _, window, cx| this.act(MeetingAction::Dismiss { speaker: sid, mixed: true }, window, cx),
                    ))),
            );
            let matches = state.matches(&typed);
            if !matches.is_empty() {
                let mut chips = div().flex().flex_wrap().gap_1();
                for (ix, person) in matches.into_iter().enumerate() {
                    let named = person.clone();
                    chips = chips.child(ui::button(SharedString::from(format!("name-{sid}-{ix}")), person, p.text).on_click(cx.listener(
                        move |this, _, window, cx| this.act(MeetingAction::Name { speaker: sid, name: named.clone() }, window, cx),
                    )));
                }
                card = card.child(chips);
            }
            list = list.child(card);
        }
        if let Some(error) = &self.model.error {
            list = list.child(div().text_size(px(11.0)).text_color(rgb(p.warn)).child(error.clone()));
        }
        list.child(div().text_size(px(11.0)).text_color(rgb(p.muted)).child(meeting_page::SPEAKER_LIST_NOTE))
    }
}

/// Opens the prompt when the last meeting left voices to name. Does nothing when there are none or the server cannot record.
pub fn open(cx: &mut App) {
    let Some(client) = crate::meeting_panel::client_of(cx) else { return };
    let task = cx.background_executor().spawn(async move { PagesHost::meeting_state(client.as_ref()) });
    cx.spawn(async move |cx| {
        let Ok(state) = task.await else { return };
        if !state.recording_supported || state.speakers.is_empty() {
            return;
        }
        cx.update(|cx| {
            let _ = cx.open_window(
                WindowOptions {
                    window_bounds: Some(WindowBounds::Windowed(Bounds::centered(None, size(px(420.0), px(360.0)), cx))),
                    titlebar: Some(TitlebarOptions { title: Some("Who is this?".into()), ..Default::default() }),
                    kind: WindowKind::Normal,
                    app_id: Some("ai.ironpet.desktop".into()),
                    ..Default::default()
                },
                move |window, cx| {
                    cx.new(|cx| {
                        crate::ui::redraw_on_appearance_change(window, cx);
                        let mut prompt = SpeakerPrompt::new(state);
                        prompt.sync_inputs(cx);
                        prompt
                    })
                },
            );
        });
    })
    .detach();
}
