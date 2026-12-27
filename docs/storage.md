# Storage layout

IronPet keeps all local data under `~/.ironpet` (`%LOCALAPPDATA%\IronPet` on Windows), following one rule:

1. **Settings** go in `~/.ironpet/config.json`.
2. **Secrets** go in the macOS Keychain (never in `config.json`, SQLite, or logs).
3. **Things the user writes or edits** stay as files in `~/.ironpet`: automations (`automations.json`), dashboards (`dashboards/`), prompts (`prompts/`), pets (`pet/`), and exported memory pages.
4. **Generated and runtime data** goes in `~/.ironpet/ironpet.db`. Sensitive columns (such as synced voiceprints and word-list change-log entries) are encrypted with a Keychain key.
5. **Only `~/.ironpet` is used.** Nothing new goes into `~/Library/Application Support/IronPet` or the `IronPet` UserDefaults domain.

## Current layout

| Data | Location | Notes |
| --- | --- | --- |
| User settings, pet origins (`pet.origin`, `pet.agentOrigins`), `window.sidebarCollapsed`, `onboardingDone` | `~/.ironpet/config.json` | Overlaid on defaults; validated and clamped on load. |
| API keys, local server token, voiceprint encryption key | Keychain | Never written to `~/.ironpet`. |
| Automations, dashboards, prompts, custom pets | `~/.ironpet/` | Hand-editable files. |
| On-device speech models (WhisperKit) | `~/.ironpet/models/` | Migrated from `~/Library/Application Support/IronPet/`. |
| Meeting audio (`audio.m4a`, `*.wav`) | `~/.ironpet/meetings/<id>/` | Audio stays as files; transcripts, summaries, notes, titles, and speaker suggestions live in `ironpet.db`. |
| Chat threads (`chat_threads`, `chat_thread_items`), meetings (`meetings`), known voices (`known_voices`, AES-GCM encrypted centroids), chat draft (`chat_draft`), cached models (`chat_cached_models`), the host's open chat per agent (`chat_open_thread`), desktop price cache (`desktop_price_cache`), writing rules & cursors (`writing_rules`, `writing_rule_tombstones`, `writing_style_state`), inbox, memory, notifications, activity, usage, screen captures, journal, word list, pairing & sync state | `~/.ironpet/ironpet.db` | SQLite in WAL mode with ordered `AppMigrations` (migrations 651–656). |
| Scratch workspaces ("No project" chat, reflection/journal/reply-draft runs) | `~/.ironpet/scratch/` | Ephemeral working directories. |
| One-time pre-migration backups | `~/.ironpet/.migration-backup/` | Created only when migrating legacy files or UserDefaults keys on launch. |

## Migrations

Every storage migration follows the same four-step rule on launch:

1. **Back up** the source file or UserDefaults keys into `~/.ironpet/.migration-backup/`.
2. **Copy** into `config.json` or `ironpet.db`.
3. **Verify** by reading the migrated value back from its new home.
4. **Delete** the source only after verification succeeds.

If a migration fails partway, the source stays intact and the next launch retries without data loss.
