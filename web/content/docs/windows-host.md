---
title: Windows host
description: Run ironpet's core on Windows without a Mac, and pair the desktop app, an iPhone or the command line with it.
section: Features
order: 30
---

`IronPetHost` is a program that runs ironpet's core on Windows. It has no window. It keeps your chats, Inbox, tasks and automations, starts your agent CLIs, and serves the same local API as the Mac app. The desktop app for Windows, an iPhone and the command line all pair with it the way they pair with a Mac.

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
- The host has no HTTPS yet, so an iPhone cannot pair with it directly. It writes its self-signed certificate (`cert.der`) and private key (`key.pem`) to the `tls` folder in the data folder, for a front that terminates TLS. The key file is readable by your user only.

When it is listening, it prints one line you can wait for, a pairing link and the certificate folder:

```
ironpet host listening port=47380 secure=none kind=windows
pairing loopback ironpet://pair?u=http%3A%2F%2F127.0.0.1%3A47380&c=...
tls folder C:\Users\you\AppData\Local\IronPet\tls
```

A code works once.

## Allowing a device

The host asks before it pairs a device. A request prints a line with its id, and you type `allow <id>` or `deny <id>` on the host's standard input. `--auto-allow` skips the question, and the host refuses to start with it when `--bind` names a network address. Use it only for a test on one machine.

## Agents

The host starts agent CLIs the way the Mac app does, through ACP. It finds them on `PATH`, including `.exe` and `.cmd` files, and it does not read a login shell. Claude Code and Codex need Node 22 or newer on `PATH`, because ironpet drives them through its bundled adapters.

## Shell commands in automations

A Windows machine has no `sh`. A shell source or shell action in an automation runs with `cmd.exe /d /s /c`, so write it in cmd syntax. PowerShell is not used. Poll and stream automations run the same way.

On Windows, stopping a stream ends the shell process but not a program it started, because the host has no process groups.
