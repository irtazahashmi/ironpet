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

## In the desktop app

The desktop app has the same **Settings → API keys** page, between Connect apps and Voice. The keys live in the secret store of the server's computer, never on the computer that shows the page, and no key's value goes back to the app after you save it. The footer of the page and the question before a removal name that computer, or say "this computer" when the server runs on the same one. A row shows no masked key, because the app never receives one.

Add key…, Replace… and Rename… open a card in the page instead of a sheet. A key field is cleared once the server has saved the key.

These desktop fields have the drop-down: the voice server's API key (Settings → Voice, Server), the Composio API key (Settings → Connect apps, when Composio is signed in with a key) and the Telegram bot token (Settings → Integrations). **Add new key…** opens the same card under the drop-down and selects the new key there.

A server that is too old for the list, or the Mac app's own server, gets a one-line reason on the page and no buttons. The Voice, Connect apps and Integrations fields keep their paste-and-save controls then.
