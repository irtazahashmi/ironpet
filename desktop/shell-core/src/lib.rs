//! Everything the ironpet desktop shell does that is not drawing: the protocol client, the pairing store, the sprite
//! atlas, the chat model and the tray menu model. It speaks only the HTTP and WebSocket API in `docs/protocol.md`.

pub mod atlas;
pub mod chat;
pub mod client;
pub mod events;
pub mod menu;
pub mod models;
pub mod pairing;
pub mod secret;

/// The client kind this app sends when it pairs.
pub const CLIENT_KIND: &str = "windows";
