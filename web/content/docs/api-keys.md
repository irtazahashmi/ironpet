---
title: API keys
description: One list of saved API keys, and a drop-down on every setting that needs one.
section: Features
order: 21
---

**Settings → API keys** lists every key you saved, by title, with the features that use it. The key itself stays in your Keychain, in the one item ironpet uses for everything it saves (`ironpet`). The Telegram bot token is listed too, with Telegram as its feature, and no other feature offers it. `config.json` holds only each key's id and title, and which key each feature uses (`apiKeys`).

## Pick a key

These settings have an API key drop-down:

- Voice server (voice notes, spoken replies, meeting summaries and Telegram voice notes)
- The built-in agent's Anthropic, OpenAI and OpenRouter keys, in Settings and in onboarding
- Desktop agent. With no key picked it uses the built-in agent's key for the same provider.
- Composio

Each drop-down lists the saved keys by title, **No key selected**, and **Add new key…**. Add new key asks for a title and the value, saves it and selects it in that drop-down. Several features can use the same key.

## Change a key

- **Replace…** swaps the value. Every feature that uses the key uses the new value at its next request, with no restart.
- **Rename…** changes the title. Titles are unique, ignoring capitals.
- **Remove** asks first and names the features that use the key. Afterwards those features show **No key selected**.

An empty title, an empty value or a title that is already taken is refused with a message, and nothing is saved.

## Keys from earlier versions

The first time a newer version starts, it moves each key an older version saved into the list and selects it where it was used. Titles are "Voice server", "Anthropic (built-in agent)", "OpenAI (built-in agent)", "OpenRouter (built-in agent)" and "Composio". ironpet deletes the old Keychain item only after the new one is written and read back. If a step fails, the old item stays, the feature keeps using it, and the move runs again at the next start. A Composio browser sign-in and the Telegram bot token are not API keys in this list and stay where they were.

## Keychain access needed

ironpet reads its Keychain item once per run, without a dialog at launch. After an update macOS can ask for your permission before it hands the item over. Then Settings shows "Keychain access needed" with one button, Allow Keychain access. Press it once, and answer the macOS dialog. Telegram, sync with your other Macs and the key list start by themselves afterwards. If you refuse, ironpet does not ask again until you press the button.
