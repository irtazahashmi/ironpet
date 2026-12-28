//! Shortcuts through the XDG GlobalShortcuts portal, for Wayland. A thread owns a D-Bus session with the portal: it asks for every
//! combination as a preferred trigger, publishes the trigger the desktop bound (the person may have been asked, and may have chosen
//! another), and sends each press to `poll`. Dropping `Portal` closes the session, which releases the bindings.

use std::collections::HashMap;
use crate::signal::{wake_channel, Tx};
use std::sync::mpsc::Receiver;

use ashpd::desktop::global_shortcuts::{GlobalShortcuts, NewShortcut};
use futures_util::StreamExt;
use ironpet_shell_core::hotkey::Hotkey;
use ironpet_shell_core::shortcut_backend::{bound_display, choose, from_portal_id, portal_id, portal_trigger, Backend, Session};
use ironpet_shell_core::shortcuts::{Press, Shortcut};

use super::Pressed;
use crate::shortcut_status;

pub struct Portal {
    presses: Receiver<Pressed>,
    stop: Option<tokio::sync::oneshot::Sender<()>>,
}

impl Portal {
    /// Starts the portal thread and returns at once. The answer of the portal reaches Settings through `shortcut_status`.
    pub fn start(requests: Vec<(Shortcut, Hotkey)>) -> Self {
        let (tx, presses) = wake_channel();
        let (stop, stopped) = tokio::sync::oneshot::channel();
        let spawned = std::thread::Builder::new().name("ironpet-portal".into()).spawn(move || {
            let ids: Vec<&'static str> = requests.iter().map(|(s, _)| portal_id(*s)).collect();
            let runtime = match tokio::runtime::Builder::new_current_thread().build() {
                Ok(runtime) => runtime,
                Err(e) => {
                    eprintln!("ironpet: no global shortcuts, the portal thread cannot start: {e}");
                    shortcut_status::set(Backend::Unavailable, ids, HashMap::new());
                    return;
                }
            };
            runtime.block_on(async {
                if let Err(e) = run(requests, ids.clone(), tx, stopped).await {
                    eprintln!("ironpet: no global shortcuts through the portal: {e}");
                    // The portal is missing or refused: the same as having no portal on a Wayland session.
                    shortcut_status::set(choose(Session::Wayland, false), ids, HashMap::new());
                }
            });
        });
        if let Err(e) = spawned {
            eprintln!("ironpet: no global shortcuts, the portal thread cannot start: {e}");
            shortcut_status::set(Backend::Unavailable, Vec::new(), HashMap::new());
        }
        Self { presses, stop: Some(stop) }
    }

    pub fn poll(&self) -> Vec<Pressed> {
        self.presses.try_iter().collect()
    }
}

impl Drop for Portal {
    fn drop(&mut self) {
        if let Some(stop) = self.stop.take() {
            let _ = stop.send(());
        }
    }
}

async fn run(
    requests: Vec<(Shortcut, Hotkey)>,
    ids: Vec<&'static str>,
    tx: Tx<Pressed>,
    mut stopped: tokio::sync::oneshot::Receiver<()>,
) -> Result<(), ashpd::Error> {
    // The proxy fails when the desktop has no GlobalShortcuts portal.
    let proxy = GlobalShortcuts::new().await?;
    let session = proxy.create_session(Default::default()).await?;
    let mut activated = proxy.receive_activated().await?;
    let mut deactivated = proxy.receive_deactivated().await?;
    let shortcuts: Vec<NewShortcut> = requests
        .iter()
        .map(|(shortcut, hotkey)| {
            let trigger = portal_trigger(hotkey);
            NewShortcut::new(portal_id(*shortcut), shortcut.title()).preferred_trigger(trigger.as_deref())
        })
        .collect();
    let bound = proxy.bind_shortcuts(&session, &shortcuts, None, Default::default()).await?.response()?;
    let mut shown = HashMap::new();
    for shortcut in bound.shortcuts() {
        let Some(id) = ids.iter().copied().find(|id| *id == shortcut.id()) else { continue };
        if let Some(text) = bound_display(shortcut.trigger_description()) {
            shown.insert(id, text);
        }
    }
    shortcut_status::set(Backend::Portal, ids, shown);
    loop {
        tokio::select! {
            _ = &mut stopped => break,
            Some(event) = activated.next() => send(&tx, event.shortcut_id(), true),
            Some(event) = deactivated.next() => send(&tx, event.shortcut_id(), false),
            else => break,
        }
    }
    let _ = session.close().await;
    Ok(())
}

fn send(tx: &Tx<Pressed>, id: &str, down: bool) {
    let pressed = match from_portal_id(id) {
        Some(Shortcut::OpenChat) if down => Pressed::Chat,
        Some(Shortcut::OpenChat) | None => return,
        Some(shortcut) => Pressed::Voice(Press { shortcut, down }),
    };
    let _ = tx.send(pressed);
}
