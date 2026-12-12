---
title: Windows app
description: The ironpet desktop shell for Windows, with a tray icon, the pet on your desktop and a chat window.
section: Features
order: 14.5
---

The Windows app shows your pet on the desktop and opens a chat window with the agent. It does not run the agent itself. It talks to the ironpet host on the same PC, the program that runs the agents and keeps your data.

## What you see

- **The pet.** A transparent window without a border that stays above other windows. It plays the idle animation of your pet's sprite sheet. Drag it to move it. Click it to open the chat.
- **The tray icon.** Right-click it for Chat, Show pet or Hide pet, and Quit. Quit closes the pet, the chat and the tray icon.
- **The chat window.** Type a message and press Enter. The reply appears as the agent writes it. Escape stops the running turn.

The pet's sprite sheet comes from the host, so the pet you chose on your Mac or in the host's settings is the one you see.

## Pair it once

The first start needs the pairing link the host shows. Start the app with it:

```
ironpet.exe --pair "ironpet://pair?u=http://127.0.0.1:PORT&c=CODE"
```

You can set `IRONPET_PAIR_LINK` instead of the flag. The host asks you to allow the device. After you allow it, the app stores the pairing in `%APPDATA%\IronPet\desktop-pairing.json`, and later starts reconnect without a link. Windows encrypts the token in that file for your account, so the file does not work on another account or another PC. If the host forgets the device, the next start asks for a link again.

The app only connects to a host on the same PC (`127.0.0.1`, `[::1]` or `localhost`, over plain HTTP). It refuses any other address.

## What is not in this version

Tasks, automations, notifications and a global hotkey come in a later version. So does signing the installer.
