//! Everything the ironpet desktop shell does that is not drawing: the protocol client, the pairing store, the sprite
//! atlas, the chat, tasks and automations models, the notification mapping, the hotkey setting and the tray menu model. It speaks only the HTTP and WebSocket API in `docs/protocol.md`.

pub mod atlas;
pub mod automation_editor;
pub mod browse;
pub mod automations;
pub mod background;
pub mod chat;
pub mod chat_options;
pub mod client;
pub mod connections;
pub mod dashboards;
pub mod data_actions;
pub mod desktop_settings;
pub mod devices;
pub mod events;
pub mod host_parts;
pub mod hotkey;
pub mod inbox;
pub mod job_updates;
pub mod memory;
pub mod menu;
pub mod models;
pub mod nav;
pub mod notifications;
pub mod notify;
pub mod onboarding_steps;
pub mod pages;
pub mod pet_records;
pub mod pairing;
pub mod prompts;
pub mod qr;
pub mod screen;
pub mod secret;
pub mod settings_form;
pub mod setup;
pub mod shortcuts;
pub mod speech_models;
pub mod tasks;
pub mod telegram;
pub mod theme;
pub mod timeline;
pub mod tricks;
pub mod transcript;
pub mod turn_detector;
pub mod transcripts;
pub mod usage;
pub mod wake_model;
pub mod wake_phrase;
pub mod wake_word;
pub mod voice;
pub mod voice_activity;
pub mod voice_page;
pub mod voice_link;
pub mod writing_style;

/// The client kind this app sends when it pairs.
pub const CLIENT_KIND: &str = "windows";
