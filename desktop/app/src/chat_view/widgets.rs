//! The widget card of an assistant message. The host saved a view on the message, and the card draws it with the node renderer of
//! the dashboards page. A click goes to the host with the handler and the revision on screen, and the card shows the widget the host
//! answers. The Mac's `ChatWidgetCard` is the reference. The script never runs here.

use std::collections::{HashMap, HashSet};
use std::rc::Rc;

use gpui::{div, prelude::*, px, rgb, AnyElement, Context, Entity, SharedString, Subscription, Window};
use ironpet_shell_core::chat_widget::{ChatWidget, WidgetModel};
use ironpet_shell_core::client::host_message;
use ironpet_shell_core::dashboards::{fields, InputEcho, Node, Outgoing};

use super::{time_label, ChatView};
use crate::host_view::HostView;
use crate::node_view::{self, card_frame, LocalState, NodeAction, NodeEnv, Sink};
use crate::tasks_view::open_in_browser;
use crate::text_input::{InputEvent, TextInput};
use crate::ui;

/// A text field of a widget.
struct Field {
    input: Entity<TextInput>,
    echo: InputEcho,
    /// The text last seen, so a redraw of the field that changed nothing sends nothing.
    last: String,
    action: Option<String>,
    submit: Option<String>,
    _watch: Subscription,
    _submit: Subscription,
}

/// What one widget on screen keeps between frames.
pub(super) struct WidgetUi {
    model: WidgetModel,
    fields: HashMap<String, Field>,
    local: LocalState,
}

impl ChatView {
    /// Makes the state of each widget the chat holds match the snapshot. A widget is copied only when it is new or its revision went
    /// up, so a frame with no change costs a walk over the items.
    pub(super) fn sync_widgets(&mut self, cx: &mut Context<Self>) {
        let mut fresh: Vec<(String, ChatWidget)> = Vec::new();
        let mut gone: Vec<String> = Vec::new();
        {
            let state = self.state.read(cx);
            let mut present: HashSet<&str> = HashSet::new();
            for item in state.chat().items() {
                let Some(widget) = &item.widget else { continue };
                present.insert(&item.id);
                let newer = self.widgets.get(&item.id).is_none_or(|ui| widget.revision > ui.model.widget().revision);
                if newer {
                    fresh.push((item.id.clone(), widget.clone()));
                }
            }
            gone.extend(self.widgets.keys().filter(|id| !present.contains(id.as_str())).cloned());
        }
        for id in gone {
            self.widgets.remove(&id);
        }
        for (id, widget) in fresh {
            match self.widgets.get_mut(&id) {
                Some(ui) => ui.model.sync(&widget),
                None => {
                    self.widgets.insert(id.clone(), WidgetUi { model: WidgetModel::new(widget), fields: HashMap::new(), local: LocalState::default() });
                }
            }
            self.sync_widget_fields(&id, cx);
        }
    }

    /// Makes the text fields of a widget match its tree. A field the script set takes the new text unless it is an echo of what the
    /// person typed.
    fn sync_widget_fields(&mut self, item: &str, cx: &mut Context<Self>) {
        let Some(ui) = self.widgets.get_mut(item) else { return };
        let wanted: Vec<(String, Node)> = fields(&ui.model.widget().tree).into_iter().map(|(p, n)| (p, n.clone())).collect();
        ui.fields.retain(|path, _| wanted.iter().any(|(p, _)| p == path));
        for (path, node) in wanted {
            let shown = node.value.clone().unwrap_or_default();
            let ui = self.widgets.get_mut(item).expect("the widget is still there");
            if let Some(field) = ui.fields.get_mut(&path) {
                field.action = node.action.clone();
                field.submit = node.submit.clone();
                let current = field.input.read(cx).text().to_string();
                if let Some(text) = field.echo.shown(&shown, &current) {
                    field.last = text.clone();
                    field.input.update(cx, |input, cx| input.set_text(&text, cx));
                }
                continue;
            }
            let placeholder = node.placeholder.clone().unwrap_or_default();
            let input = cx.new(|cx| {
                let mut input = TextInput::new(placeholder, cx);
                input.set_text(&shown, cx);
                input
            });
            let (owner, key) = (item.to_string(), path.clone());
            let watch = cx.observe(&input, move |this, input, cx| {
                let text = input.read(cx).text().to_string();
                let Some(ui) = this.widgets.get_mut(&owner) else { return };
                let Some(field) = ui.fields.get_mut(&key) else { return };
                // The field redraws for the caret as well. Only a change of the text is sent.
                if field.last == text {
                    return;
                }
                field.last = text.clone();
                if let (true, Some(action)) = (field.echo.typed(&text), field.action.clone()) {
                    ui.model.send(Outgoing::change(&action, &text));
                    this.pump_widget(&owner, cx);
                }
            });
            let (owner, key) = (item.to_string(), path.clone());
            let submit = cx.subscribe(&input, move |this, input, _: &InputEvent, cx| {
                let text = input.read(cx).text().to_string();
                let Some(ui) = this.widgets.get_mut(&owner) else { return };
                let Some(handler) = ui.fields.get(&key).and_then(|f| f.submit.clone()) else { return };
                ui.model.send(Outgoing::submit(&handler, &text));
                this.pump_widget(&owner, cx);
            });
            let ui = self.widgets.get_mut(item).expect("the widget is still there");
            ui.fields.insert(
                path,
                Field { input, echo: InputEcho::default(), last: shown, action: node.action, submit: node.submit, _watch: watch, _submit: submit },
            );
        }
    }

    /// Sends the next click that waits. The host answers the widget as it is now, which replaces the one shown, and the next click
    /// goes after it.
    fn pump_widget(&mut self, item: &str, cx: &mut Context<Self>) {
        let (thread, agent) = {
            let state = self.state.read(cx);
            (state.chat().thread_id().map(str::to_string), state.pets.selected_agent())
        };
        let Some(ui) = self.widgets.get_mut(item) else { return };
        let Some((event, revision)) = ui.model.take_next() else { return };
        let Some(thread) = thread else {
            ui.model.apply_click(Err("This chat is not saved yet, so the widget cannot reach the host.".into()));
            cx.notify();
            return;
        };
        let owner = item.to_string();
        let asked = item.to_string();
        self.on_host(
            cx,
            move |client| {
                client
                    .chat_widget_click(&thread, &asked, &event.handler, event.value.as_deref(), revision, agent.as_deref())
                    .map_err(|e| host_message(&e))
            },
            move |this, result, cx| {
                let Some(ui) = this.widgets.get_mut(&owner) else { return };
                for link in ui.model.apply_click(result) {
                    open_in_browser(&link);
                }
                let more = ui.model.queue.busy();
                this.sync_widget_fields(&owner, cx);
                if more {
                    this.pump_widget(&owner, cx);
                }
            },
        );
    }

    fn on_widget_action(&mut self, item: &str, action: NodeAction, cx: &mut Context<Self>) {
        let Some(ui) = self.widgets.get_mut(item) else { return };
        match action {
            NodeAction::Click(handler) => {
                ui.model.send(Outgoing::click(&handler));
                self.pump_widget(item, cx);
            }
            NodeAction::Control { path, handler, value } => {
                ui.model.set_control(&path, &value);
                if let Some(handler) = handler {
                    ui.model.send(Outgoing::change(&handler, &value));
                    self.pump_widget(item, cx);
                }
                cx.notify();
            }
            other => {
                if ui.local.apply(&other) {
                    cx.notify();
                }
            }
        }
    }

    /// The card of a message with a widget: its title, the tree, and the host's words when a click did nothing. Built from the saved
    /// tree only.
    pub(super) fn widget_row(
        &self,
        id: &str,
        title: Option<&str>,
        time: Option<String>,
        window: &Window,
        cx: &mut Context<Self>,
    ) -> gpui::Div {
        let p = ui::palette();
        let Some(widget) = self.widgets.get(id) else { return div() };
        let weak = cx.entity().downgrade();
        let owner = id.to_string();
        let sink: Sink = Rc::new(move |action, _, app| {
            weak.update(app, |this, cx| this.on_widget_action(&owner, action, cx)).ok();
        });
        let controls = &widget.model.controls;
        let field = |path: &str| widget.fields.get(path).map(|f| f.input.clone());
        let picture = |_: &str| None;
        let value = |path: &str, node: &Node| controls.value(path, node);
        let prefix = format!("w{id}-");
        let env = NodeEnv { sink, prefix: &prefix, local: &widget.local, field: &field, picture: &picture, value: &value, terminal: &|_| None };
        let tree: AnyElement = node_view::draw(&env, &widget.model.widget().tree, "0", window);
        let card = card_frame()
            .p(px(12.0))
            .flex()
            .flex_col()
            .gap_2()
            .when_some(title, |c, title| {
                c.child(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(SharedString::from(title.to_string())))
            })
            .child(tree)
            .when_some(widget.model.problem.clone(), |c, problem| {
                c.child(div().text_size(crate::ui::tpx(10.0)).text_color(rgb(p.warn)).whitespace_normal().child(SharedString::from(problem)))
            });
        div()
            .flex_none()
            .w_full()
            .flex()
            .gap_2()
            .child(self.avatar(cx, 20.0))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .max_w(px(620.0))
                    .flex()
                    .flex_col()
                    .gap_0p5()
                    .child(card)
                    .children(time_label(time)),
            )
    }
}
