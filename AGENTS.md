# AGENTS.md

Instructions for AI agents working in this repository: ironpet, a macOS desktop pet (Swift, AppKit and SwiftUI) that watches coding agents and chats with them. `README.md` is a short overview, the docs in `web/content/docs/` (published on ironpet.ai) explain every feature and setting, `SPEC.md` how it is built, and `CONTRIBUTING.md` how to build and test it.

## Workflows

| Task | Read first |
|---|---|
| A feature or a non-trivial fix | `.cursor/skills/dev-feature/SKILL.md` |
| Reviewing a diff, branch or PR | `.cursor/skills/dev-code-review/SKILL.md` |
| Opening a pull request | `.cursor/skills/dev-open-pr/SKILL.md` |
| Writing Swift | `.agents/skills/swift/SKILL.md` |
| Reviewing UI design | `.agents/skills/apple-design/SKILL.md` |

## Ground rules

- Ask before running `./scripts/install.sh`, `./scripts/uninstall.sh`, `./scripts/configure_sentry.sh` or `python3 scripts/e2e.py`. They replace the installed app, change `~/.ironpet` and agent hooks, and e2e takes over the keyboard and spends agent quota.
- Never type the user's Keychain or login password; the user answers those prompts.
- Never commit `~/.ironpet` content, tokens, `build/` or `.build/`.

## Where code goes

A feature with no UI lands in `IronPetCore` (`Sources/IronPetCore`), the Foundation-only target. UI code, listeners and Mac adapters stay in `Sources/IronPet`, and the UI calls only `IronPetAPI`, never a store. `Tests/IronPetCoreTests/ImportAllowListTests.swift` fails when a core file imports AppKit, SwiftUI or another Mac framework. `SPEC.md` ("Two targets") has the details.

## Testing

- Put a test at the cheapest level that fails without your change. A label, text, enabled state, VoiceOver value, network state or format is logic. Test it with a unit test on the model, store or formatter that computes it, in `iOS/IronPetRemoteTests` or `Tests/`.
- Write a UI test only when the bug needs the running app: navigation between screens, a gesture, the keyboard, paste, a system sheet, rotation or relaunch. Add steps to that screen's existing test before adding a method. Every method launches and pairs the app, which costs about 25 s per CI run. Dark mode alone does not justify a second method.
- UI tests find elements by accessibility identifier and scroll until the element is hittable, with a bounded loop and an assertion that names the element. Do not tap at normalized coordinates inside lists, assume an element is on the first screen, or compare frames to point constants.
- When you change a screen, run every UI class that opens it, on the CI destination (`IOS_DESTINATION` in `.github/workflows/ci.yml`, see CONTRIBUTING.md). Find them with `git grep -l '<identifier>' iOS/IronPetRemoteUITests`. Settings, for example, is opened by Standalone, Background, ChatTextSize, DemoMode and PhaseFour.

## Screenshots in pull requests

`gh` cannot upload images, so don't ask the user to drag them in. Render previews from sample data (`--render-previews`), push them to the `pr-screenshots` branch under `pr-<number>/`, and link them from a **Screenshots** section in the PR body. `pr-screenshots` shares no history with `main` and is never merged. The commands are in `.cursor/skills/dev-open-pr/SKILL.md` › Screenshots.
