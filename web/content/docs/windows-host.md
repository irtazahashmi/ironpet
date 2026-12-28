---
title: Windows host
description: Run ironpet's core on Windows without a Mac, and pair the desktop app, an iPhone or the command line with it.
section: Features
order: 30
---

`IronPetHost` is a program that runs ironpet's core on Windows. It has no window. It keeps your chats, Inbox, tasks and automations, reopens the chat that was open when it last stopped, starts your agent CLIs, and serves the same local API as the Mac app. The desktop app for Windows, an iPhone and the command line all pair with it the way they pair with a Mac.

The host runs on macOS and Linux as well, which is how it is tested. Voice, meetings, screen capture, desktop control and the terminal card of a dashboard are not part of it.

## Where it keeps data

| System | Folder |
|---|---|
| Windows | `%LOCALAPPDATA%\IronPet` |
| macOS and Linux | `~/.ironpet` |

Set the environment variable `IRONPET_ROOT` to use another folder. The host creates it on the first start.

## Starting it

```
IronPetHost [--port N] [--bind 127.0.0.1|none] [--name NAME] [--auto-allow]
```

- The port is `remote.port` from `config.json`, the same default as the Mac app. `--port` overrides it.
- The host listens for plain HTTP on `127.0.0.1` only. The desktop app and the command line use that. `--bind` accepts only `127.0.0.1` or `none`, and any other address is an error.
- The host has no HTTPS of its own, so an iPhone cannot pair with it directly. It writes its self-signed certificate (`cert.der`) and private key (`key.pem`) to the `tls` folder in the data folder, for the desktop app's TLS front (see below). The key file is readable by your user only.

When it is listening, it prints one line you can wait for, a pairing link and the certificate folder:

```
ironpet host listening port=47380 secure=none kind=windows front=47381
pairing loopback ironpet://pair?u=http%3A%2F%2F127.0.0.1%3A47380&c=...
tls folder C:\Users\you\AppData\Local\IronPet\tls
```

`front=none` means the host has no front port. When it tried to bind one and failed, the line before it names the port and the system error.

A code works once.

## Pairing an iPhone

An iPhone pairs over HTTPS and pins the host's certificate. The desktop app does the TLS part. While it runs, it listens on port 47382 on every network interface, ends TLS with the host's certificate and forwards the traffic to the host on `127.0.0.1`. The host never listens on the network. Set `IRONPET_FRONT_PORT` to use another port.

Phone pairing on Windows needs the desktop app running. When you quit the app, nothing listens on port 47382 and a phone cannot pair or reach the host. Start the host once before the app, because the app reads the certificate the host wrote.

To pair a phone, give the app the pairing link the host printed. It prints the link for the phone, with this PC's address, port 47382 and the certificate's fingerprint:

```
ironpet --phone-link "ironpet://pair?u=http%3A%2F%2F127.0.0.1%3A47380&c=..."
ironpet://pair?u=https%3A%2F%2F192.168.1.20%3A47382&c=...&f=...
```

Open that link on the iPhone, or turn it into a QR code. `IRONPET_LAN_HOST` replaces the address when the PC has several. Windows Defender Firewall asks once whether to allow the app on private networks. Allow it, or the phone times out.

Without a display, run `ironpet-front` instead of the app. It is the same front: `ironpet-front [--tls-folder DIR] [--host-port N] [--listen ADDR:PORT]` prints `front listening addr=... fingerprint=...` and runs until you stop it, and `ironpet-front link <link>` prints the phone link.

## Allowing a device

The host asks before it pairs a device. A request prints a line with its id, and you type `allow <id>` or `deny <id>` on the host's standard input. `--auto-allow` skips the question, and the host refuses to start with it when `--bind` names a network address. Use it only for a test on one machine.

### Full control for a desktop app on another computer

The desktop app on the same computer as the host can change its settings, prompts, writing rules and automations. A desktop app on another computer cannot until you turn on **Full control** for that device. Turn it on from the desktop app on the host's computer, or in **Settings → Devices** of the Mac app when the host is a Mac. Without it, the desktop app's call is refused with `desktop_only`, and the message names the device. Full control does not include Screen text or **Run commands and change files**, and a device that has it cannot pair devices, change who may reach the host or turn Full control on for anyone.

## Agents

The host starts agent CLIs the way the Mac app does, through ACP. It finds them on `PATH`, including `.exe` and `.cmd` files, and it does not read a login shell. Claude Code and Codex need Node 22 or newer, because ironpet drives them through its bundled adapters. The host tries every `node` on `PATH` in order and uses the first that is new enough. When there is none, the chat of a paired Windows app offers to download Node.js (`node-v24.22.1-win-x64.zip` from nodejs.org, 38 MB, 94 MB once unpacked). The host checks the download against the published SHA-256 and keeps only `node.exe` in its `runtime` folder.

### Composio tools

While you are signed in to Composio, the host gives its agents Composio's tools through ironpet's own MCP server, the way the Mac app does. Every agent session gets one MCP entry, which runs `IronPetHost mcp`. That bridge posts to a second listener the host opens on a free port of `127.0.0.1`, which serves the MCP routes only. The host writes the port to `port` (it leaves the file alone when it names a port that answers, as when the Mac app shares the folder, and removes it on exit only while it holds the host's own port) and a random token to `token` in its data folder, and the listener answers 401 to a request without the token. The host lists Composio's tools there and passes each call to Composio with the credential it holds, so no agent session is given the credential, and it is in no process argument. Anyone who can read the data folder's `token` file can call these tools. On Windows the file inherits the folder's access list, which is the current user's profile. On macOS and Linux the host creates it with mode 0600.

## Shell commands in automations

A Windows machine has no `sh`. A shell source or shell action in an automation runs with `cmd.exe /d /s /c`, so write it in cmd syntax. PowerShell is not used. Poll and stream automations run the same way.

On Windows, stopping a stream ends the shell process but not a program it started, because the host has no process groups.

## Port, lock and agent processes

The port is `--port`, else the `IRONPET_PORT` environment variable, else `remote.port` from `config.json`. The host retries a busy port for 10 seconds, then exits with the reason. When the host starts without `--name`, it names itself from `remote.machineName`, or from the computer name, and makes no network lookup of its own.

On macOS and Linux the host takes `instance.lock` in the data folder and exits with status 3 when another ironpet holds it. On Windows the lock does nothing yet.

The host records each agent process group in `agent-groups.json` and stops them on quit or SIGTERM. After a crash the next start stops the groups the dead host left. Windows has no process groups here, so on Windows this does nothing.
