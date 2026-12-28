//! Wakes the main loop. The loop sleeps until something rings, instead of looking every 40 ms.
//!
//! Every thread that hands the main thread work (the backend worker and event threads, a clicked notification, a global hotkey, the tray
//! menu) sends through `Tx` or calls `ring`. The main loop awaits `Receiver::next` with a long timeout as a safety net.

use futures::channel::mpsc;
use std::sync::mpsc::{channel, Receiver, SendError, Sender};
use std::sync::OnceLock;

static BELL: OnceLock<mpsc::Sender<()>> = OnceLock::new();

/// Installs the bell and returns the end the main loop waits on. A second call returns a receiver that never rings.
pub fn install() -> mpsc::Receiver<()> {
    // One slot: a ring while the loop has not yet looked is the same as many rings, because the loop drains everything.
    let (tx, rx) = mpsc::channel(1);
    let _ = BELL.set(tx);
    rx
}

/// Wakes the main loop. Safe from any thread, and does nothing before `install`.
pub fn ring() {
    if let Some(bell) = BELL.get() {
        let _ = bell.clone().try_send(());
    }
}

/// A `std::sync::mpsc::Sender` that wakes the main loop after each send.
pub struct Tx<T>(Sender<T>);

impl<T> std::fmt::Debug for Tx<T> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Tx")
    }
}

impl<T> Clone for Tx<T> {
    fn clone(&self) -> Self {
        Self(self.0.clone())
    }
}

impl<T> Tx<T> {
    pub fn send(&self, value: T) -> Result<(), SendError<T>> {
        let sent = self.0.send(value);
        ring();
        sent
    }
}

/// Like `std::sync::mpsc::channel`, with a sender that rings.
pub fn wake_channel<T>() -> (Tx<T>, Receiver<T>) {
    let (tx, rx) = channel();
    (Tx(tx), rx)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_send_rings_the_bell_and_keeps_the_order() {
        let mut rx = install();
        let (tx, items) = wake_channel();
        tx.send(1).unwrap();
        tx.send(2).unwrap();
        // The receiver is woken by the sender, not by a timer. Other tests ring the same bell, so only the first ring is checked.
        assert!(rx.try_recv().is_ok());
        assert_eq!(items.try_iter().collect::<Vec<_>>(), vec![1, 2]);
    }
}
