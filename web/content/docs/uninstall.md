---
title: Uninstall
description: Remove ironpet, its agent hooks and, if you want, all of its data.
section: Reference
order: 19
---

How you remove ironpet depends on how you installed it. Each way removes only ironpet's own hook entries, so your other hooks stay.

## Installed from the DMG

1. Quit ironpet (right-click your pet → Quit ironpet).
2. Remove its hooks and login item:

   ```bash
   /Applications/IronPet.app/Contents/MacOS/IronPet --uninstall
   ```

3. Drag IronPet from Applications to the Trash.
4. Delete the Keychain items ironpet saved, if any, and the stored voiceprints:

   ```bash
   for name in ironpet ironpet.sentry ironpet.api-keys ironpet.builtin-agent ironpet.composio ironpet.voice ironpet.voiceprints ironpet.telegram ironpet.sync-peer ironpet.sync-peer.forget; do
     while security delete-generic-password -s "$name" >/dev/null 2>&1; do :; done
   done
   rm -rf ~/Library/Application\ Support/IronPet
   ```

5. Delete the preferences with `defaults delete dev.ironpet.app`, and delete `~/.ironpet` if you don't want to keep your settings, chats and notes.

## IronPet Desktop after a switch

If you moved from the Mac app to IronPet Desktop, choose **Quit and stop the server** first, so no server or agent process keeps running. The take-over also left a backup folder, `~/.ironpet-backup-<date>-<time>`, next to `~/.ironpet`. Delete it when you no longer need it. See [Switch from the Mac app](/docs/switch-from-the-mac-app/).

## Built from source

```bash
./scripts/uninstall.sh            # asks before deleting ~/.ironpet and the signing identity
./scripts/uninstall.sh --purge    # deletes everything without asking
```

`--yes` does the same as `--purge`. The script:

- quits ironpet,
- removes only ironpet's entries from the agents' configs (such as `~/.cursor/hooks.json`, `~/.claude/settings.json`, `~/.codex/hooks.json` and `~/.gemini/settings.json`), so your other hooks stay,
- deletes the two files ironpet owns, Copilot's `ironpet.json` and Pi's `ironpet.ts`,
- removes the login item and the app,
- deletes the Sentry token, the voice API key, the Telegram bot token, the voiceprint key and the tokens of paired Macs (`ironpet.sync-peer`, `ironpet.sync-peer.forget`) from the Keychain, with the stored voiceprints,
- deletes the app's preferences and the hook bridge in `~/.ironpet` (`bin/` and `port`),
- asks before deleting the rest of `~/.ironpet` (settings, saved chats, memory, screenshots) and the local `ironpet-dev` code signing identity.

It keeps:

- the `*.ironpet-backup` files, since they're your configs from before ironpet,
- MCP sign-ins copied by **Share MCP sign-ins across folders**, which stay in `~/.cursor/projects/*/mcp-auth.json` until you sign out of those servers.

## With Homebrew

If you installed the notarized release with Homebrew (`brew install --cask irtazahashmi/ironpet/ironpet`, Apple Silicon only):

```bash
brew uninstall --cask ironpet
```

Add `--zap` to delete its preferences too. See the [tap](https://github.com/irtazahashmi/homebrew-ironpet) for details.

## Removing your data by hand

All of ironpet's data is in `~/.ironpet`. Delete the folder to erase it. See [Your data](/docs/your-data/) for what's inside.

To stop watching agents without uninstalling, turn off **Track coding agents** in Settings → General. That removes ironpet's hooks from every agent.

ironpet keeps every key and token in one Keychain item. Remove a single key in Settings → API keys, or all of them from the terminal:

```bash
security delete-generic-password -s ironpet
```
