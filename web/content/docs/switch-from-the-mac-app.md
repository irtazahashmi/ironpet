---
title: Switch from the Mac app
description: Close the IronPet Mac app, open IronPet Desktop, and go on with the same chats, settings, saved keys and paired phones. What the take-over screen does, and how to go back.
section: Basics
order: 1.5
---

IronPet Desktop carries its own server. On a Mac it can open the data folder the IronPet Mac app uses, `~/.ironpet`, so you close the old app, open the new one and go on with the same chats, Inbox, automations, memory, dashboards, settings and pets. You do not copy anything, and you do not run both apps at once.

## Switch

1. **Close the IronPet Mac app.** Right-click the pet and choose Quit ironpet. If the old app is still open when IronPet Desktop starts, the desktop app shows "Close the old app first" and starts no server. Close the old app and press Try again.
2. **Install IronPet Desktop.** Open the `IronPet-Desktop-<version>-macos-arm64.dmg` from the release page and drag IronPet Desktop to Applications. See [Windows app, On a Mac](/docs/windows/#on-a-mac) for the file names and for what an unsigned file needs.
3. **Open it from Applications and follow the take-over screen.** It appears the first time the app finds data in `~/.ironpet` that it has not opened before.

## The take-over screen

The screen has three steps.

**Use your IronPet data.** It says what happens: the app uses the chats, Inbox, automations and settings of the old app as they are, makes a backup first, and the old app has to stay closed while the desktop app runs. One switch, on by default, reads "Stop the old IronPet app from opening at login". Press Continue.

**The backup.** Before it writes anything, the server copies the whole folder to `~/.ironpet-backup-<date>-<time>`, next to `~/.ironpet`. Each database is copied with SQLite's online backup, so the copy is whole even while a write is half done. The server then checks each database copy, and compares the number of files and their size with the original. It needs the size of your data plus 10% in free space.

- If the backup fails, the server removes the partial copy, writes nothing in `~/.ironpet` and opens nothing. The window says why. Your data is as it was, and the old app still opens it.
- If the backup works, the window shows its path. Keep it until you are sure about the switch.
- The server records the first open in `~/.ironpet/server-opened.json` (version, database schema, date and backup path). With that file present it makes no second backup.
- If the data was written by a newer ironpet than the desktop app knows, the server stops before the backup and the window says to update IronPet Desktop. Nothing is changed.

**Use your saved keys.** The old app kept your API keys, the Telegram token, the Composio sign-in and the voice key in one Keychain item named `ironpet`. The desktop app's server reads that item once and keeps the values in an item of its own, `ai.ironpet.server`. The window says how many Keychain prompts to expect, normally one.

- macOS shows a dialog that names IronPetHost, the server inside IronPet Desktop, and asks for your login password. **Click Allow, not Always Allow.** Allow changes nothing in the old item. Always Allow adds the server to the old item's access list, which the take-over leaves alone.
- After the import the server reads only its own item, so macOS does not ask again at later starts or after an update of the same signed app.
- The old item stays where it is. Nothing deletes or changes it.
- A key you refuse in the dialog stays in the old app, and the server asks again at its next start. You can also add it in Settings, API keys.
- Your login password goes to macOS and nowhere else. IronPet never sees it.

When the keys are in, the screen switches the old app's login item off and removes its agent hooks, if you left the switch on. It runs the old app's own `--uninstall` command, which removes the login item and the hooks of the old app and nothing else. Then press Open ironpet.

## What carries over

| What | How |
| --- | --- |
| Chats, Inbox, automations, memory, dashboards, pets, settings | The same files in `~/.ironpet`, opened in place |
| Settings this version does not know | Kept in `config.json` when the server saves it, so a newer old app still finds them |
| Saved keys | Read once from the old Keychain item (above) |
| Paired iPhones | They keep working with no new pairing. The desktop app uses the same certificate (`~/.ironpet/remote/identity.key`), the same device tokens and the same address and port the old app listened on |
| Agent hooks and the login item | The take-over removes the old app's login item and hooks when you leave the switch on. The server installs hooks for the agents you track, as the old app did, so the pet shows their sessions. The old app puts its own hooks back when you open it again |

The desktop app's phone front announces the computer on the local network as the old app did, so a new phone lists it under Pair with another server and a paired phone finds it again after its address changes. macOS asks once whether the app may use the local network.

## What the desktop app does on a Mac

The desktop app has the features of the Mac app, with the differences on each feature's page in its Systems line. The server holds the Mac engines (on-device speech, screen history, meeting recording, the voice agent, the terminal), so they keep running when you close the window. macOS asks for each permission again, once, under the name IronPet Desktop, because a grant given to the old app does not carry over. [What macOS asks for in IronPet Desktop](/docs/privacy/#what-macos-asks-for-in-ironpet-desktop) lists them.

## Telegram

Telegram lets one program read a bot's messages at a time. The old app and the desktop app share the lock on `~/.ironpet`, so only one of them runs, and so only one polls the bot. If the old app ran in the last seconds, Telegram may answer one conflict to the first poll of the new app. It tries again by itself.

## Never both at once

Both apps open the same folder, and each takes the lock `~/.ironpet/instance.lock` before it opens anything. While one holds it, the other cannot start its server.

- Opening the old app while the desktop app's server runs does nothing visible: it finds the lock held and exits.
- Opening the desktop app while the old app runs shows "Close the old app first". A server of the desktop app itself that is still closing does not: the app waits up to 60 seconds for it, then starts a new one.
- When the take-over switched the old login item off, the old app does not open itself at login. If you kept it on, close the old app after each login before you use the desktop app.

The desktop app's server keeps running after you close the window, so your agents, automations and paired phones keep working. Choose **Quit and stop the server** in the app's menu to stop the server, the phone front and every agent process it started. Then the old app can open the folder again.

## Go back to the Mac app

1. Choose **Quit and stop the server** in IronPet Desktop.
2. Open the IronPet Mac app. It opens `~/.ironpet` as the desktop app left it, and puts its agent hooks back when **Track coding agents** is on.
3. Turn **Launch at login** on again in its Settings if you want it.

This works with no loss when the two apps are the same version. If the desktop app is newer and its server changed the database to a newer schema, the old Mac app refuses to open it and says so. Then either update the Mac app to the same version, or restore the backup. The backup holds the data as it was when you switched, so what you did in the desktop app since then is not in it.

To restore the backup, quit both apps, move `~/.ironpet` aside (do not delete it yet), and rename `~/.ironpet-backup-<date>-<time>` to `~/.ironpet`. The backup does not hold `instance.lock`, `port` or `token`, which the apps write again at their next start.

## Going back to the Swift app

Two things to know before you open the old app again.

- The old app drops config keys it does not know when it writes `config.json`. Settings that only IronPet Desktop has are lost on the way back. The backup next to `~/.ironpet` still has them, so copy a setting from there if you need it.
- After the server stops, the old app's listener cannot use port 47380 for up to 30 seconds, and the old app then shows its phone connection as failed. Wait half a minute after **Quit and stop the server** before you open the old app.

## What the backup holds

Every file of `~/.ironpet` except the three that belong to a running instance (`instance.lock`, `port`, `token`) and socket files: the databases, `config.json`, `automations.json`, prompts, dashboards, pets, meeting audio, screenshots and the phone certificate. It does not hold the Keychain items, which are not files in that folder. The old Keychain item stays as it is, so going back needs no key restore.
