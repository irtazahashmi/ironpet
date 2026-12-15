---
title: Linux app
description: The ironpet desktop shell on Linux, with a tray icon that uses the StatusNotifierItem protocol.
section: Features
order: 14.6
---

The Linux app is the same desktop shell as the [Windows app](/docs/windows/), built for Linux. It does not run the agent itself. It talks to the ironpet host.

Nobody has run the Linux app on a real desktop yet. KDE, GNOME with the AppIndicator extension, and X11 and Wayland sessions are all untested. The app builds and its tests pass on a Linux server in CI, and that is all that has been checked.

## Tray

The app shows a tray icon through StatusNotifierItem, the protocol that AppIndicator also uses. The icon is a blue circle. Its menu has the same entries as on Windows:

- Chat
- Tasks
- Automations
- Hide pet, or Show pet when the pet window is closed
- Quit

The tray needs a session D-Bus and a desktop that shows StatusNotifierItem icons.

- KDE Plasma shows them without any setup.
- Plain GNOME does not. Install the AppIndicator extension (AppIndicator and KStatusNotifierItem Support) and enable it, then start the app again.
- Without a StatusNotifierItem host or a session bus, the app keeps running without a tray icon. It prints one line to stderr that says why. Open the chat from the pet window instead.
