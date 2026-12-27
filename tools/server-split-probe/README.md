# Server split probe

A kit that measures what changes when the ironpet server runs as its own process on a Mac, instead of inside the app. It answers issue #1272 with numbers from the real operating system, not from documentation. It does not contain server code. One small program (`probe.swift`) stands in for the server in every case that depends only on code signing and process attribution.

```
tools/server-split-probe/measure.sh [--identity NAME] [--bundle-id ID] [--with-tcc] [--only S1,S4]
```

It builds and signs the probe bundles, runs the scenarios, writes `results/RESULTS.md`, `results/results.json` and `results/evidence/`, and removes everything it made, also after Ctrl-C. `results/` is not committed.

## Launch methods

| Id | What it is |
|---|---|
| L0 | The app starts the server as a detached child. No launchd. |
| L1a | An SMAppService agent whose program is a separate binary in `Contents/MacOS`, signed with its own identifier. |
| L1b | The same, signed with the app's identifier. |
| L2 | An SMAppService agent that runs the app's own main executable with `--server`. |
| L3 | A helper app in `Contents/Library/LoginItems`, registered with `SMAppService.loginItem(identifier:)`. |

Agents have `KeepAlive {SuccessfulExit: false}`, `RunAtLoad` and `AssociatedBundleIdentifiers`. If SMAppService refuses a bundle, the kit retries once from `~/Applications/`, then falls back to `launchctl bootstrap` of a plist in the scratch folder. Each row says which path ran. The kit never approves anything in System Settings.

## Scenarios

| Id | Measures |
|---|---|
| S1 | Keychain reads by the server: K1 same binary as the saver, K2 other binary with default access, K3 other binary on the item's access list, K4 the app passes the value over the socket and the server saves its own item, restarts and reads it back. |
| S2 | A v1 bundle (one process, saves an item and a data file) replaced by a v2 bundle with a server agent at the same path and bundle id. Can v2 read v1's item and file, and what does replacing do to a running agent. |
| S3 | Listing a Full Disk Access folder, directly and through a child `/bin/ls`: result, tccd log, responsible process. `--with-tcc` runs it. `--tcc-prompts` adds Desktop, Documents and Downloads. |
| S4 | `kill -9` of the server: does it start again, after how many seconds, how long the client loop saw it down. A clean exit 0 must not restart it. |
| S5 | A full stop (unregister or bootout, client closed) with a child `/bin/sleep 600`, and `kill -9` of the server alone. The child is started two ways, `Foundation.Process` and `posix_spawn`. |
| S6 | What a registered agent or login item shows without a restart: SMAppService status, `launchctl print`, notification log lines. A real restart is not done here. |
| S7 | The cleanup report. |

## How to read a row

Every row names the signature of the binary it ran: ad hoc with the cdhash, or the identity's Authority and team, plus the code identifier.

An ad hoc designated requirement is the cdhash of that one binary. So rows that compare two different binaries, or a build with its update, fail under ad hoc for that reason alone. They are marked "ad hoc: not valid for a release". Rows that compare a process with itself are valid under any signature. The rows that change under a Developer ID signature are K2, K3 and K4 for L1a, L1b and L3, and the S2 reads of v1's item.

## Rules the kit follows

- Items live in a throwaway keychain file in the scratch folder. It is never on the search list. The login keychain and the services `ironpet` and `ironpet.*` are never touched.
- Every read sets `kSecUseAuthenticationUIFail` and turns user interaction off for the process. With only the first, a read of another binary's item showed a Keychain dialog in a test run.
- Ports 47960 to 47969, bundle ids `dev.ironpet.proto1272.probe*`. The kit refuses another bundle id unless `PROBE_ALLOW_ANY_BUNDLE_ID=1` is set, which is for a Mac or VM set aside for it.
- The probe server listens on 127.0.0.1 without a token and lists any folder a local process asks for. It runs only while a measurement runs. Do not start it by hand on a shared Mac.
- No sudo, no restart, no logout. Nobody answers a macOS dialog.
- Folder access dialogs (Desktop, Documents, Downloads) stay on screen after the process that asked has exited. Without `--tcc-prompts` the kit asks only for the Full Disk Access folder, which gives EPERM and no dialog.
- `SMAppService` writes an enabled record for each label into launchd's disabled-services map (`launchctl print gui/<uid>`). Only root can remove it, so the cleanup counts those separately.

## Rerun with a Developer ID signature

This Mac has no signing identity, so the release rows need a rerun elsewhere. The identity itself never moves.

1. In the account that holds the identity: `IDENTITY="Developer ID Application: Name (TEAM)" tools/server-split-probe/measure.sh --build-only /tmp/probe-signed`. This builds and signs every piece with the hardened runtime and `Resources/IronPet.entitlements`. Add `--bundle-id dev.ironpet.app` with `PROBE_ALLOW_ANY_BUNDLE_ID=1` to test the release identifier.
2. Copy only `/tmp/probe-signed` (the bundles, not the identity) to a second macOS account or a VM, together with this folder.
3. There: `tools/server-split-probe/measure.sh --bundles /tmp/probe-signed --with-tcc` (the same options as in step 1 for the bundle id).
4. For the restart rows: `measure.sh --bundles /tmp/probe-signed --register-only`, restart the Mac or log in again, then `measure.sh --bundles /tmp/probe-signed --after-login`. The second command reports whether each registered server came back, then cleans up.

`--dry-run` prints every build and codesign command and runs nothing. `test_measure_args.sh` checks the argument handling that way, without an identity.

## Files

- `probe.swift`: app mode, server mode and a small tool mode, compiled with `swiftc`. There is no Swift package, so the root build and CI do not change.
- `measure.sh`: build, sign, run, clean up, write results.
- `test_measure_args.sh`: dry-run checks of the options and the codesign commands.
