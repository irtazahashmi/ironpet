//! Settings, Connect apps: one catalogue of apps with Direct or Through Composio on each tile, the Composio step on the first Composio
//! Connect, the connected list with custom servers and the Composio account row at its end. The model and every rule are in
//! `ironpet_shell_core::connections`, which mirrors the Mac's `ConnectAppsModel`, `ConnectFlow` and `CustomServerForm`. This file
//! draws them and wires the clicks. The host runs each sign-in and keeps each secret, and this app opens the pages the host names.

use gpui::{div, prelude::*, px, rgb, Context, Div, Entity};
use ironpet_shell_core::connections::{
    Control as TileControl, CustomServerForm, EnvRow, FlowState, FormAuth, FormKind, LocalState,
    Outcome, Route, Tile, FOOTER, LOCAL_EMPTY, LOCAL_TITLE,
};

use super::{button, framed, glyph, heading, id, line, muted, segment, segmented, text_line};
use crate::settings_view::{Effect, SettingsView};
use crate::text_input::TextInput;
use crate::ui;

/// The fields of the custom server form. Their text is copied into the model on every change, so the model's rules (what is missing,
/// whether Save is on) always read what is on screen.
pub(in crate::settings_view) struct ConnectInputs {
    name: Entity<TextInput>,
    address: Entity<TextInput>,
    token: Entity<TextInput>,
    header_name: Entity<TextInput>,
    header_value: Entity<TextInput>,
    command: Entity<TextInput>,
    arguments: Entity<TextInput>,
    /// One name and one masked value per environment variable.
    environment: Vec<(Entity<TextInput>, Entity<TextInput>)>,
    /// The command's "Run this command?" question is open.
    asking: bool,
}

const SAVED_SECRET: &str = "Saved. Leave blank to keep it";

fn field(cx: &mut Context<SettingsView>, make: impl FnOnce(&mut Context<TextInput>) -> TextInput) -> Entity<TextInput> {
    let entity = cx.new(make);
    cx.observe(&entity, |this, _, cx| this.sync_connect_form(cx)).detach();
    entity
}

impl ConnectInputs {
    pub(in crate::settings_view) fn new(cx: &mut Context<SettingsView>) -> Self {
        Self {
            name: field(cx, |cx| TextInput::new("My server", cx)),
            address: field(cx, |cx| TextInput::new("https://example.com/mcp", cx)),
            token: field(cx, |cx| TextInput::masked("Token", cx)),
            header_name: field(cx, |cx| TextInput::new("X-Api-Key", cx)),
            header_value: field(cx, |cx| TextInput::masked("Header value", cx)),
            command: field(cx, |cx| TextInput::new("npx", cx)),
            arguments: field(cx, |cx| TextInput::new("-y @example/mcp-server", cx)),
            environment: Vec::new(),
            asking: false,
        }
    }
}

impl SettingsView {
    // MARK: Actions

    /// "Continue with Composio" and "Use key" in the Composio step take the key from the one Composio key field.
    pub(in crate::settings_view) fn use_step_key(&mut self, cx: &mut Context<Self>) {
        // A key is never kept in the screen.
        let key = self.inputs.composio_key.update(cx, |input, cx| input.take_text(cx));
        self.composio_key_open = false;
        self.run_pages(cx, move |pages, client| match pages.connections.use_api_key(client, &key) {
            Some(url) => Effect::Open(url),
            None => Effect::None,
        });
    }

    fn continue_with_composio(&mut self, cx: &mut Context<Self>) {
        self.run_pages(cx, |pages, client| match pages.connections.continue_with_composio(client) {
            Some(url) => Effect::Open(url),
            None => Effect::None,
        });
    }

    fn cancel_flow(&mut self, cx: &mut Context<Self>) {
        self.composio_key_open = false;
        self.run_pages(cx, |pages, client| {
            pages.connections.cancel_flow(client);
            Effect::None
        });
    }

    fn connect_app(&mut self, slug: String, cx: &mut Context<Self>) {
        self.composio_key_open = false;
        self.run_pages(cx, move |pages, client| {
            pages.connections.dismiss_flow();
            match pages.connections.start_connect(client, &slug) {
                Some(url) => Effect::Open(url),
                None => Effect::None,
            }
        });
    }

    /// Opens Settings, Connect apps, at an app's step: a "Connect <App>" link of a chat.
    pub fn open_connect(&mut self, slug: &str, cx: &mut Context<Self>) {
        self.open_tab(ironpet_shell_core::setup::SettingsTab::Connections, cx);
        self.connect_app(slug.to_string(), cx);
    }

    fn disconnect_app(&mut self, slug: String, route: Route, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| match pages.connections.disconnect(client, &slug, route) {
            Some(url) => Effect::Open(url.to_string()),
            None => Effect::None,
        });
    }

    /// Reads the matches for the search text, when it changed.
    pub(in crate::settings_view) fn search_apps(&mut self, text: String, cx: &mut Context<Self>) {
        if text == self.pages.connections.query() {
            return;
        }
        self.run_pages(cx, move |pages, client| {
            pages.connections.set_query(client, &text);
            Effect::None
        });
    }

    /// Reads the connected status again, for when the window gets focus back after the person approved an app in the browser.
    pub(in crate::settings_view) fn recheck_apps(&mut self, cx: &mut Context<Self>) {
        if self.tab != ironpet_shell_core::setup::SettingsTab::Connections {
            return;
        }
        self.run_pages(cx, |pages, client| {
            pages.connections.load(client, true);
            Effect::None
        });
    }

    fn open_form(&mut self, editing: Option<String>, cx: &mut Context<Self>) {
        self.pages.connections.open_form(editing.as_deref());
        self.inputs.connect.asking = false;
        self.load_form_inputs(cx);
        cx.notify();
    }

    fn close_form(&mut self, cx: &mut Context<Self>) {
        self.pages.connections.close_form();
        self.inputs.connect.asking = false;
        cx.notify();
    }

    /// Puts the form's fields in the inputs, with a hint on each secret the host already holds.
    fn load_form_inputs(&mut self, cx: &mut Context<Self>) {
        let Some(form) = self.pages.connections.form().cloned() else { return };
        let set = |input: &Entity<TextInput>, text: &str, cx: &mut Context<Self>| input.update(cx, |i, cx| i.set_text(text, cx));
        let inputs = &self.inputs.connect;
        set(&inputs.name, &form.name, cx);
        set(&inputs.address, &form.address, cx);
        set(&inputs.token, "", cx);
        set(&inputs.header_name, &form.header_name, cx);
        set(&inputs.header_value, "", cx);
        set(&inputs.command, &form.command, cx);
        set(&inputs.arguments, &form.arguments, cx);
        let keep = form.keeps_secret();
        for input in [&inputs.token, &inputs.header_value] {
            input.update(cx, |i, cx| i.set_placeholder(if keep { SAVED_SECRET } else { "Value" }, cx));
        }
        self.inputs.connect.environment.clear();
        for row in &form.environment {
            self.add_environment_input(&row.name, form.keeps_environment(&row.name), cx);
        }
    }

    fn add_environment_input(&mut self, name: &str, keeps: bool, cx: &mut Context<Self>) {
        let name_input = field(cx, |cx| TextInput::new("API_TOKEN", cx));
        let value_input = field(cx, |cx| TextInput::masked(if keeps { SAVED_SECRET } else { "Value" }, cx));
        name_input.update(cx, |i, cx| i.set_text(name, cx));
        self.inputs.connect.environment.push((name_input, value_input));
    }

    fn add_environment_row(&mut self, cx: &mut Context<Self>) {
        self.add_environment_input("", false, cx);
        self.sync_connect_form(cx);
    }

    fn remove_environment_row(&mut self, ix: usize, cx: &mut Context<Self>) {
        if ix < self.inputs.connect.environment.len() {
            self.inputs.connect.environment.remove(ix);
        }
        self.sync_connect_form(cx);
    }

    /// Copies what the inputs hold into the model's form.
    pub(in crate::settings_view) fn sync_connect_form(&mut self, cx: &mut Context<Self>) {
        let inputs = &self.inputs.connect;
        let text = |input: &Entity<TextInput>| input.read(cx).text().to_string();
        let Some(form) = self.pages.connections.form_mut() else { return };
        form.name = text(&inputs.name);
        form.address = text(&inputs.address);
        form.token = text(&inputs.token);
        form.header_name = text(&inputs.header_name);
        form.header_value = text(&inputs.header_value);
        form.command = text(&inputs.command);
        form.arguments = text(&inputs.arguments);
        form.environment = inputs.environment.iter().map(|(n, v)| EnvRow { name: text(n), value: text(v) }).collect();
        cx.notify();
    }

    fn edit_form(&mut self, cx: &mut Context<Self>, change: impl FnOnce(&mut CustomServerForm)) {
        if let Some(form) = self.pages.connections.form_mut() {
            change(form);
        }
        // A secret field with a saved value keeps its hint only while the address and sign-in still match.
        if let Some(form) = self.pages.connections.form().cloned() {
            let keep = form.keeps_secret();
            for input in [&self.inputs.connect.token, &self.inputs.connect.header_value] {
                input.update(cx, |i, cx| i.set_placeholder(if keep { SAVED_SECRET } else { "Value" }, cx));
            }
        }
        cx.notify();
    }

    fn test_custom(&mut self, cx: &mut Context<Self>) {
        self.sync_connect_form(cx);
        if self.pages.connections.form().is_some_and(|f| f.needs_confirmation()) {
            self.inputs.connect.asking = true;
            cx.notify();
            return;
        }
        self.run_pages(cx, |pages, client| {
            if let Some(form) = pages.connections.form_mut() {
                form.test(client);
            }
            Effect::None
        });
    }

    fn confirm_and_test(&mut self, cx: &mut Context<Self>) {
        self.inputs.connect.asking = false;
        self.edit_form(cx, |form| form.confirm_command());
        self.test_custom(cx);
    }

    fn save_custom(&mut self, cx: &mut Context<Self>) {
        self.sync_connect_form(cx);
        self.run_pages(cx, |pages, client| match pages.connections.save_form(client) {
            Some(url) => Effect::Open(url),
            None => Effect::None,
        });
    }

    /// Fills the form's fields from the model, with a masked value in the secret fields, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_connect_form(&mut self, cx: &mut Context<Self>) {
        self.load_form_inputs(cx);
        let inputs = &self.inputs.connect;
        inputs.token.update(cx, |i, cx| i.set_text("sample-token", cx));
        for (_, value) in &inputs.environment {
            value.update(cx, |i, cx| i.set_text("sample-value", cx));
        }
        self.sync_connect_form(cx);
    }

    // MARK: Drawing

    /// The icon of an app, or a grey square with its first letter when none is bundled.
    fn app_icon(slug: &str, name: &str, cx: &gpui::App) -> gpui::AnyElement {
        let p = ui::palette();
        match crate::app_icons::icon(slug, cx) {
            Some((image, white)) => div()
                .size(px(28.0))
                .flex_none()
                .rounded(px(7.0))
                .overflow_hidden()
                .when(white, |d| d.bg(rgb(0x212121)).p(px(4.0)))
                .child(gpui::img(image).size_full())
                .into_any_element(),
            None => div()
                .size(px(28.0))
                .flex_none()
                .rounded(px(7.0))
                .bg(rgb(p.field_bg))
                .flex()
                .items_center()
                .justify_center()
                .text_size(crate::ui::tpx(13.0))
                .font_weight(gpui::FontWeight::SEMIBOLD)
                .text_color(rgb(p.muted))
                .child(crate::app_icons::initial(name))
                .into_any_element(),
        }
    }

    /// One app: icon, name, Direct or Through Composio, one-line description, the sign-in mark and the Connect or Disconnect control.
    fn app_tile(&self, tile: &Tile, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let slug = tile.slug.clone();
        let route = tile.route;
        let model = &self.pages.connections;
        let opening = model.flow_busy() && model.flow_slug() == Some(tile.slug.as_str());
        let control: gpui::AnyElement = match tile.control {
            TileControl::Connected => button(id("disconnect", &tile.slug), "Disconnect", p.text)
                .on_click(cx.listener(move |this, _, _, cx| this.disconnect_app(slug.clone(), route, cx)))
                .into_any_element(),
            TileControl::Connect if opening => button(id("connect", &tile.slug), "Opening\u{2026}", p.muted).into_any_element(),
            TileControl::Connect => button(id("connect", &tile.slug), "Connect", p.text)
                .on_click(cx.listener(move |this, _, _, cx| this.connect_app(slug.clone(), cx)))
                .into_any_element(),
        };
        let note: gpui::AnyElement = match (tile.connected, tile.mark) {
            (true, _) => div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.good)).child("\u{2713} Connected").into_any_element(),
            (false, Some(mark)) => div().text_size(crate::ui::tpx(10.5)).text_color(rgb(p.warn)).child(mark).into_any_element(),
            (false, None) => div().into_any_element(),
        };
        div()
            .flex_1()
            .min_w(px(0.0))
            .flex()
            .flex_col()
            .gap_1p5()
            .p_2p5()
            .rounded_md()
            .bg(crate::ui::card_fill())
            .child(
                div()
                    .flex()
                    .gap_2()
                    .child(Self::app_icon(&tile.slug, &tile.name, cx))
                    .child(
                        div()
                            .flex_1()
                            .min_w(px(0.0))
                            .flex()
                            .flex_col()
                            .child(div().overflow_hidden().whitespace_nowrap().text_ellipsis().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::MEDIUM).child(tile.name.clone()))
                            .child(div().text_size(crate::ui::tpx(10.5)).text_color(rgb(p.muted)).child(tile.route_label()))
                            .children(tile.description.clone().map(muted)),
                    ),
            )
            .child(div().flex().items_center().gap_2().child(div().flex_1().min_w(px(0.0)).child(note)).child(control))
    }

    /// Tiles two to a row, as the Mac's grid draws them.
    fn tile_grid(&self, tiles: &[Tile], cx: &mut Context<Self>) -> Div {
        let mut grid = div().flex().flex_col().gap_2();
        for pair in tiles.chunks(2) {
            let mut row = div().flex().gap_2();
            for tile in pair {
                row = row.child(self.app_tile(tile, cx));
            }
            if pair.len() == 1 {
                row = row.child(div().flex_1());
            }
            grid = grid.child(row);
        }
        grid
    }

    pub(in crate::settings_view) fn connections_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        if !self.pages.connections.loaded() {
            return vec![muted("Loading\u{2026}")];
        }
        let mut sections = vec![self.apps_section(cx)];
        sections.extend(self.local_section(cx));
        sections.push(div().pt_2().child(muted(FOOTER)));
        sections
    }

    /// The Composio step: what Composio is, then "Continue with Composio" or an API key. After the Composio sign-in the flow goes on to
    /// the app's own page, so Connect is not pressed twice.
    fn composio_step(&self, cx: &mut Context<Self>) -> Option<Div> {
        let p = ui::palette();
        let model = &self.pages.connections;
        let step = model.flow_step()?;
        let waiting = matches!(model.flow(), FlowState::SigningInComposio(_));
        let using_key = self.composio_key_open;
        let mut card = div()
            .flex()
            .flex_col()
            .gap_2()
            .p_3()
            .rounded_md()
            .bg(crate::ui::card_fill())
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .children(model.flow_slug().map(|slug| Self::app_icon(slug, &model.flow_app_name(), cx)))
                    .child(div().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(step.title.clone())),
            )
            .child(div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).whitespace_normal().child(step.body.clone()));
        if waiting {
            card = card.child(text_line(model.flow_message().unwrap_or_default()));
        } else if using_key {
            card = card.child(div().flex().items_center().gap_2().child(framed(self.inputs.composio_key.clone())));
        }
        let mut buttons = div().flex().justify_end().gap_2();
        buttons = buttons.child(button("step-cancel", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| this.cancel_flow(cx))));
        if !waiting {
            if using_key {
                let typed = !self.inputs.composio_key.read(cx).text().trim().is_empty();
                let mut use_key = button("step-use-key", "Use key", if typed { p.accent } else { p.muted });
                if typed {
                    use_key = use_key.on_click(cx.listener(|this, _, _, cx| this.use_step_key(cx)));
                }
                buttons = buttons
                    .child(button("step-back", "Back", p.text).on_click(cx.listener(|this, _, _, cx| {
                        this.composio_key_open = false;
                        cx.notify();
                    })))
                    .child(use_key);
            } else {
                buttons = buttons
                    .child(button("step-api-key", step.api_key_title, p.text).on_click(cx.listener(|this, _, _, cx| {
                        this.composio_key_open = true;
                        cx.notify();
                    })))
                    .child(button("step-continue", step.continue_title, p.accent).on_click(cx.listener(|this, _, _, cx| this.continue_with_composio(cx))));
            }
        }
        Some(card.child(buttons))
    }

    /// The Apps part of Connect apps: the search field, the connected count, the chips and the grid, then the connected list.
    fn apps_section(&self, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let connections = &self.pages.connections;
        let mut body = div().flex().flex_col().gap_3();
        if let Some(step) = self.composio_step(cx) {
            body = body.child(step);
        }
        if let Some(form) = self.custom_form(cx) {
            body = body.child(form);
        }
        let showing = connections.show_connected();
        let search = div()
            .flex()
            .items_center()
            .gap_2()
            .child(framed(self.inputs.apps_search.clone()))
            .child(
                button("apps-connected", connections.connected_title(), if showing { p.accent } else { p.text }).on_click(cx.listener(move |this, _, _, cx| {
                    this.run_pages(cx, move |pages, _| {
                        pages.connections.set_show_connected(!showing);
                        Effect::None
                    })
                })),
            );
        body = body.child(search);
        if showing {
            body = body.child(self.connected_list(cx));
        } else if connections.is_searching() {
            let results = connections.results();
            if results.is_empty() {
                body = body.child(muted(format!("No app matches \"{}\".", connections.query().trim())));
            } else {
                body = body.child(self.tile_grid(&results, cx));
            }
        } else {
            let mut chips = div().flex().flex_wrap().gap_1p5();
            for chip in connections.chips() {
                let chosen = connections.category() == chip;
                let label = chip.unwrap_or("All").to_string();
                let key = chip.map(str::to_string);
                chips = chips.child(
                    segment(id("apps-chip", chip.unwrap_or("all")), label, chosen, true)
                        .bg(rgb(if chosen { p.accent } else { p.field_bg }))
                        .text_color(rgb(if chosen { p.on_accent } else { p.text }))
                        .rounded_full()
                        .on_click(cx.listener(move |this, _, _, cx| {
                            let key = key.clone();
                            this.run_pages(cx, move |pages, _| {
                                pages.connections.set_category(key.as_deref());
                                Effect::None
                            })
                        })),
                );
            }
            body = body.child(chips);
            let sections = connections.sections();
            if sections.is_empty() {
                body = body.child(muted("Loading\u{2026}"));
            }
            for section in sections {
                let category = section.category.clone();
                let mut head = div().flex().items_center().child(div().flex_1().child(muted(section.category.clone())));
                if section.has_more() {
                    head = head.child(button(id("apps-view-all", &section.category), "View all", p.accent).on_click(cx.listener(move |this, _, _, cx| {
                        let category = category.clone();
                        this.run_pages(cx, move |pages, _| {
                            pages.connections.expand(&category);
                            Effect::None
                        })
                    })));
                }
                body = body.child(div().flex().flex_col().gap_1p5().child(head).child(self.tile_grid(&section.tiles[..section.shown], cx)));
            }
        }
        let message = connections.flow_message().filter(|_| !connections.flow_shows_step()).or(connections.custom_sign_in_message()).or(connections.problem().map(str::to_string));
        if let Some(message) = message {
            let failed = matches!(connections.flow(), FlowState::Failed(..)) || connections.problem().is_some();
            body = body.child(div().text_size(crate::ui::tpx(11.5)).text_color(rgb(if failed { p.warn } else { p.muted })).child(message));
        }
        let header = div()
            .flex()
            .items_center()
            .gap_2()
            .child(div().flex_1().child(heading("Apps")))
            .child(button("add-custom-header", "Add custom server", p.accent).on_click(cx.listener(|this, _, _, cx| this.open_form(None, cx))))
            .child(button("composio-refresh", "Refresh", p.accent).on_click(cx.listener(|this, _, _, cx| {
                this.run_pages(cx, |pages, client| {
                    pages.connections.load(client, true);
                    Effect::None
                })
            })));
        div().flex().flex_col().gap_2().child(header).child(body)
    }

    /// The connected list: each app with its way (Direct or Through Composio), the custom servers, and the Composio account at the end.
    fn connected_list(&self, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let model = &self.pages.connections;
        let rows = model.connected_rows();
        let custom = model.custom_rows();
        let mut list = div().flex().flex_col();
        if rows.is_empty() && custom.is_empty() {
            list = list.child(text_line(if model.status().loading { "Loading\u{2026}" } else { "No app is connected yet." }));
        }
        for row in rows {
            let (slug, route) = (row.slug.clone(), row.route);
            list = list.child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .py_2()
                    .child(Self::app_icon(&row.slug, &row.name, cx))
                    .child(
                        div()
                            .flex_1()
                            .min_w(px(0.0))
                            .flex()
                            .flex_col()
                            .child(div().text_size(crate::ui::tpx(12.0)).child(row.name.clone()))
                            .child(div().text_size(crate::ui::tpx(10.5)).text_color(rgb(p.muted)).child(row.route_label()))
                            .children(row.accounts.iter().map(|a| muted(a.clone()))),
                    )
                    .child(button(id("disconnect", &row.slug), "Disconnect", p.text).on_click(cx.listener(move |this, _, _, cx| this.disconnect_app(slug.clone(), route, cx)))),
            );
        }
        for row in custom {
            let (toggle_id, edit_id, remove_id) = (row.id.clone(), row.id.clone(), row.id.clone());
            let enabled = row.enabled;
            let asking = model.removing() == Some(row.id.as_str());
            let mut item = div().flex().flex_col().gap_1p5().py_2().child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(
                        div()
                            .size(px(28.0))
                            .flex_none()
                            .rounded(px(7.0))
                            .bg(rgb(p.field_bg))
                            .flex()
                            .items_center()
                            .justify_center()
                            .text_size(crate::ui::tpx(13.0))
                            .text_color(rgb(p.muted))
                            .child(if row.is_command { ">_" } else { "\u{2630}" }),
                    )
                    .child(
                        div()
                            .flex_1()
                            .min_w(px(0.0))
                            .flex()
                            .flex_col()
                            .child(div().text_size(crate::ui::tpx(12.0)).child(row.name.clone()))
                            .child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(if row.problem.is_some() { p.warn } else { p.muted })).whitespace_normal().child(row.status())),
                    )
                    .child(button(id("custom-toggle", &row.id), row.toggle_title(), p.text).on_click(cx.listener(move |this, _, _, cx| {
                        let id = toggle_id.clone();
                        this.run_pages(cx, move |pages, client| {
                            pages.connections.set_enabled(client, &id, !enabled);
                            Effect::None
                        })
                    })))
                    .child(button(id("custom-edit", &row.id), "Edit", p.text).on_click(cx.listener(move |this, _, _, cx| this.open_form(Some(edit_id.clone()), cx))))
                    .child(button(id("custom-remove", &row.id), "Remove", p.text).on_click(cx.listener(move |this, _, _, cx| {
                        this.pages.connections.ask_remove(Some(&remove_id));
                        cx.notify();
                    }))),
            );
            if asking {
                let confirm_id = row.id.clone();
                item = item.child(
                    div()
                        .flex()
                        .items_center()
                        .gap_2()
                        .child(div().flex_1().text_size(crate::ui::tpx(11.5)).child(format!("Remove {} and delete its saved values?", row.name)))
                        .child(button("custom-remove-cancel", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| {
                            this.pages.connections.ask_remove(None);
                            cx.notify();
                        })))
                        .child(button("custom-remove-confirm", "Remove", p.bad).on_click(cx.listener(move |this, _, _, cx| {
                            let id = confirm_id.clone();
                            this.run_pages(cx, move |pages, client| {
                                pages.connections.remove_custom(client, &id);
                                Effect::None
                            })
                        }))),
                );
            }
            list = list.child(item);
        }
        list = list.child(div().py_2().flex().child(button("add-custom", "Add custom server", p.accent).on_click(cx.listener(|this, _, _, cx| this.open_form(None, cx)))));
        if let Some(account) = model.composio_row() {
            let mut row = div().flex().flex_col().gap_2().py_2().child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(glyph("icons/user.svg", 16.0, p.muted))
                    .child(
                        div()
                            .flex_1()
                            .min_w(px(0.0))
                            .flex()
                            .flex_col()
                            .child(div().text_size(crate::ui::tpx(12.0)).child("Composio account"))
                            .child(muted(account.account.clone()))
                            .children(account.uses_api_key.then(|| muted("Signed in with an API key"))),
                    )
                    .child(button("composio-sign-out", "Sign out", if model.confirming_sign_out() { p.muted } else { p.text }).on_click(cx.listener(|this, _, _, cx| {
                        this.pages.connections.set_confirming_sign_out(true);
                        cx.notify();
                    }))),
            );
            if account.uses_api_key {
                // The key it signs in with is one of the saved keys, as on the Mac.
                if let Some(picker) = self.api_key_picker("composio", "API key", cx) {
                    row = row.child(picker);
                }
            }
            if model.confirming_sign_out() {
                row = row.child(
                    div()
                        .flex()
                        .flex_col()
                        .gap_1p5()
                        .p_2p5()
                        .rounded_md()
                        .bg(crate::ui::card_fill())
                        .child(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(account.sign_out_title()))
                        .child(muted(account.sign_out_message()))
                        .child(
                            div()
                                .flex()
                                .justify_end()
                                .gap_2()
                                .child(button("composio-sign-out-cancel", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| {
                                    this.pages.connections.set_confirming_sign_out(false);
                                    cx.notify();
                                })))
                                .child(button("composio-sign-out-confirm", "Sign out", p.bad).on_click(cx.listener(|this, _, _, cx| {
                                    this.run_pages(cx, |pages, client| {
                                        pages.connections.sign_out(client);
                                        Effect::None
                                    })
                                }))),
                        ),
                );
            }
            list = list.child(row);
        }
        list
    }

    /// The group "On this computer": the local commands of this computer, which the server's agents use once "Connections on this
    /// computer" is on under Permissions. Shown only while the server is on another computer.
    fn local_section(&self, cx: &mut Context<Self>) -> Option<Div> {
        let p = ui::palette();
        let model = &self.pages.connections;
        let local = model.local()?;
        let mut body = div().flex().flex_col().child(muted(local.note()));
        if let Some(keeping) = &local.keeping {
            body = body.child(div().pt_1().child(muted(keeping.clone())));
        }
        if let Some(text) = local.omitted_text() {
            body = body.child(
                div()
                    .pt_1()
                    .text_size(crate::ui::tpx(11.5))
                    .text_color(rgb(p.warn))
                    .child(text),
            );
        }
        if local.servers.is_empty() {
            body = body.child(div().py_2().child(muted(LOCAL_EMPTY)));
        }
        for row in &local.servers {
            let (toggle_id, edit_id, remove_id) = (row.id.clone(), row.id.clone(), row.id.clone());
            let enabled = row.enabled;
            let asking = model.local_removing() == Some(row.id.as_str());
            let warn = matches!(row.state, LocalState::Stopped(_));
            let mut details = div()
                .flex_1()
                .min_w(px(0.0))
                .flex()
                .flex_col()
                .child(div().text_size(crate::ui::tpx(12.0)).child(row.name.clone()))
                .child(
                    div()
                        .text_size(crate::ui::tpx(11.0))
                        .font_family(crate::chat_view::MONO)
                        .text_color(rgb(p.muted))
                        .whitespace_normal()
                        .child(row.command_line.clone()),
                )
                .child(
                    div()
                        .text_size(crate::ui::tpx(11.0))
                        .text_color(rgb(if warn { p.warn } else { p.muted }))
                        .whitespace_normal()
                        .child(row.state_text.clone()),
                );
            if !row.environment_names.is_empty() {
                details = details.child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(
                    format!(
                        "Environment: {} (values saved)",
                        row.environment_names.join(", ")
                    ),
                ));
            }
            let mut item = div().flex().flex_col().gap_1p5().py_2().child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(
                        div()
                            .size(px(28.0))
                            .flex_none()
                            .rounded(px(7.0))
                            .bg(rgb(p.field_bg))
                            .flex()
                            .items_center()
                            .justify_center()
                            .text_size(crate::ui::tpx(13.0))
                            .text_color(rgb(p.muted))
                            .child(">_"),
                    )
                    .child(details)
                    .child(
                        button(id("local-toggle", &row.id), row.toggle_title(), p.text).on_click(
                            cx.listener(move |this, _, _, cx| {
                                let id = toggle_id.clone();
                                this.run_pages(cx, move |pages, client| {
                                    pages.connections.set_local_enabled(client, &id, !enabled);
                                    Effect::None
                                })
                            }),
                        ),
                    )
                    .child(button(id("local-edit", &row.id), "Edit", p.text).on_click(
                        cx.listener(move |this, _, _, cx| {
                            this.open_local_form(edit_id.clone(), cx)
                        }),
                    ))
                    .child(
                        button(id("local-remove", &row.id), "Remove", p.text).on_click(
                            cx.listener(move |this, _, _, cx| {
                                this.pages.connections.ask_remove_local(Some(&remove_id));
                                cx.notify();
                            }),
                        ),
                    ),
            );
            if asking {
                let confirm_id = row.id.clone();
                item = item.child(
                    div()
                        .flex()
                        .items_center()
                        .gap_2()
                        .child(
                            div()
                                .flex_1()
                                .text_size(crate::ui::tpx(11.5))
                                .child(format!("Remove {} and delete its saved values?", row.name)),
                        )
                        .child(button("local-remove-cancel", "Cancel", p.text).on_click(
                            cx.listener(|this, _, _, cx| {
                                this.pages.connections.ask_remove_local(None);
                                cx.notify();
                            }),
                        ))
                        .child(button("local-remove-confirm", "Remove", p.bad).on_click(
                            cx.listener(move |this, _, _, cx| {
                                let id = confirm_id.clone();
                                this.run_pages(cx, move |pages, client| {
                                    pages.connections.remove_local(client, &id);
                                    Effect::None
                                })
                            }),
                        )),
                );
            }
            body = body.child(item);
        }
        body = body.child(div().py_2().flex().child(
            button("add-local", "Add local command", p.accent).on_click(cx.listener(
                |this, _, _, cx| {
                    this.open_form(None, cx);
                    this.edit_form(cx, |form| form.kind = FormKind::Command);
                },
            )),
        ));
        Some(
            div()
                .flex()
                .flex_col()
                .gap_2()
                .child(heading(LOCAL_TITLE))
                .child(body),
        )
    }

    fn open_local_form(&mut self, id: String, cx: &mut Context<Self>) {
        self.pages.connections.open_local_form(&id);
        self.inputs.connect.asking = false;
        self.load_form_inputs(cx);
        cx.notify();
    }

    /// The form for adding or editing a custom server: Test shows the tools or the error, Save stays off until the fields as they are
    /// now passed the test, and a command shows its full line and asks before it first runs.
    fn custom_form(&self, cx: &mut Context<Self>) -> Option<Div> {
        let p = ui::palette();
        let form = self.pages.connections.form()?;
        let inputs = &self.inputs.connect;
        let labelled = |label: &'static str, input: &Entity<TextInput>| line(label, None, div().w(px(280.0)).flex().child(framed(input.clone())));
        let mut card = div()
            .flex()
            .flex_col()
            .gap_1p5()
            .p_3()
            .rounded_md()
            .bg(crate::ui::card_fill())
            .child(div().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(form.title()))
            .child(labelled("Name", &inputs.name));
        let kinds = [FormKind::Remote, FormKind::Command].map(|kind| {
            segment(id("custom-kind", kind.title()), kind.title(), form.kind == kind, true).on_click(cx.listener(move |this, _, _, cx| this.edit_form(cx, |f| f.kind = kind)))
        });
        if !form.is_editing_local() {
            card = card.child(line("Connect by", None, segmented(kinds.into())));
        }
        if form.kind == FormKind::Remote {
            card = card.child(labelled("Address", &inputs.address));
            let auths = FormAuth::CHOICES.map(|auth| {
                segment(id("custom-auth", auth.title()), auth.title(), form.auth == auth, true).on_click(cx.listener(move |this, _, _, cx| this.edit_form(cx, |f| f.auth = auth)))
            });
            card = card.child(line("Sign-in", None, segmented(auths.into())));
            match form.auth {
                FormAuth::Token => card = card.child(labelled("Token", &inputs.token)),
                FormAuth::Header => card = card.child(labelled("Header name", &inputs.header_name)).child(labelled("Header value", &inputs.header_value)),
                FormAuth::OAuth => card = card.child(muted("The server's own sign-in page opens in your browser when you press Save. The host keeps the tokens.")),
                FormAuth::None => {}
            }
            if matches!(form.auth, FormAuth::Token | FormAuth::Header) {
                card = card.child(muted("The value goes to the host's secret store, not to a settings file."));
            }
        } else {
            card = card.child(labelled("Command", &inputs.command)).child(labelled("Arguments", &inputs.arguments));
            for (ix, (name, value)) in inputs.environment.iter().enumerate() {
                card = card.child(
                    div()
                        .flex()
                        .items_center()
                        .gap_2()
                        .py_1()
                        .child(div().w(px(150.0)).flex().child(framed(name.clone())))
                        .child(framed(value.clone()))
                        .child(button(id("custom-env-remove", &ix.to_string()), "Remove", p.text).on_click(cx.listener(move |this, _, _, cx| this.remove_environment_row(ix, cx)))),
                );
            }
            card = card.child(
                div().flex().child(
                    button("custom-env-add", "Add environment value", p.text)
                        .on_click(cx.listener(|this, _, _, cx| this.add_environment_row(cx))),
                ),
            );
            if let Some(command_line) = form
                .command_line()
                .filter(|_| !form.command.trim().is_empty())
            {
                card = card
                    .child(muted(if form.is_local() {
                        "ironpet will run, on this computer:"
                    } else {
                        "ironpet will run:"
                    }))
                    .child(
                        div()
                            .p_2()
                            .rounded_md()
                            .bg(crate::ui::field_fill())
                            .font_family(crate::chat_view::MONO)
                            .text_size(crate::ui::tpx(11.5))
                            .whitespace_normal()
                            .child(command_line),
                    );
            }
            card = card.child(muted(form.environment_note()));
        }
        // Test
        if inputs.asking {
            card = card.child(
                div()
                    .flex()
                    .flex_col()
                    .gap_1p5()
                    .child(
                        div()
                            .text_size(crate::ui::tpx(12.0))
                            .font_weight(gpui::FontWeight::SEMIBOLD)
                            .child(form.confirm_title()),
                    )
                    .child(muted(
                        "It runs with your user's permissions, once now to list its tools.",
                    ))
                    .child(
                        div()
                            .flex()
                            .gap_2()
                            .child(button("custom-run-cancel", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| {
                                this.inputs.connect.asking = false;
                                cx.notify();
                            })))
                            .child(button("custom-run-test", "Run and test", p.accent).on_click(cx.listener(|this, _, _, cx| this.confirm_and_test(cx)))),
                    ),
            );
        } else {
            let mut test = button("custom-test", "Test", if form.can_test() { p.text } else { p.muted });
            if form.can_test() {
                test = test.on_click(cx.listener(|this, _, _, cx| this.test_custom(cx)));
            }
            let mut row = div().flex().items_center().gap_2().child(test);
            if !form.tests_before_saving() {
                row = row.child(muted("Signing in is the test. It runs when you press Save."));
            }
            card = card.child(row);
            match form.visible_outcome() {
                Outcome::Tools(tools) => {
                    let title = if tools.is_empty() {
                        "Connected. The server lists no tools.".to_string()
                    } else {
                        format!("Found {} {}", tools.len(), if tools.len() == 1 { "tool" } else { "tools" })
                    };
                    card = card.child(div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.good)).child(title));
                    for tool in tools.iter().take(8) {
                        card = card.child(
                            div()
                                .flex()
                                .flex_col()
                                .child(div().text_size(crate::ui::tpx(11.5)).font_family(crate::chat_view::MONO).child(tool.name.clone()))
                                .children(tool.description.clone().map(|d| div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).overflow_hidden().whitespace_nowrap().text_ellipsis().child(d))),
                        );
                    }
                    if tools.len() > 8 {
                        card = card.child(muted(format!("and {} more", tools.len() - 8)));
                    }
                }
                Outcome::Failed(message) => card = card.child(div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.warn)).whitespace_normal().child(message)),
                Outcome::Untested | Outcome::Testing => {}
            }
            if form.visible_outcome() == Outcome::Testing {
                card = card.child(muted("Testing\u{2026}"));
            }
            if let Some(error) = form.validation_error().filter(|_| !(form.name.is_empty() && form.address.is_empty() && form.command.is_empty())) {
                card = card.child(muted(error));
            }
        }
        if let Some(error) = form.save_error() {
            card = card.child(div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.warn)).whitespace_normal().child(error.to_string()));
        }
        let mut save = button("custom-save", form.save_title(), if form.can_save() { p.accent } else { p.muted });
        if form.can_save() {
            save = save.on_click(cx.listener(|this, _, _, cx| this.save_custom(cx)));
        }
        Some(
            card.child(
                div()
                    .flex()
                    .justify_end()
                    .gap_2()
                    .child(button("custom-cancel", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| this.close_form(cx))))
                    .child(save),
            ),
        )
    }
}
