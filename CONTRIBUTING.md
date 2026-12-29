# Contributing

Thanks for helping out! Bug reports, ideas and pull requests are all welcome. For anything bigger than a small fix, please open an issue first so we can agree on the approach before you spend time on it.

## Setup

You need macOS 14+, the Xcode command line tools (Swift 5.10+; full Xcode with the macOS 27 SDK, since SwiftUI's macros ship only with Xcode), npm and Bun (to bundle the ACP adapters in `sidecar/`), and at least one agent CLI (for example `cursor-agent` or `claude`) to try the chat.

```bash
git clone https://github.com/irtazahashmi/ironpet.git
cd ironpet
./scripts/install.sh      # build, install to /Applications and start
```

The [README](README.md) is the overview. Features and every `config.json` key are documented on [ironpet.ai/docs](https://ironpet.ai/docs/), from the Markdown in `web/content/docs/`; [SPEC.md](SPEC.md) the design and the reasons behind it, and [SECURITY.md](SECURITY.md) what the app reads and writes.

## Making changes

```bash
swift build               # debug build
swift test                # unit tests: config parsing, shortcuts, hook install/uninstall
./scripts/clean_test_defaults.sh  # list leftover test plists in ~/Library/Preferences; add --delete to remove them
# UI tests (windows, rendered views, scroll layout) skip when CI is set, so they run here, not on CI:
# run them locally before merging chat, window or settings changes.
./scripts/install.sh      # release build, install, restart
./scripts/screenshots.sh  # render the README screenshots from sample data
./scripts/videos.sh       # render the website's clips from sample data
```

Tests get their `UserDefaults` suites from `makeTestDefaults` (in `TestDefaults.swift`), never from `UserDefaults(suiteName:)`, so a test run leaves no plist in `~/Library/Preferences`. `TestDefaultsIsolationTests` fails on a direct call.

`MainThreadIOGuardTests` fails when main-thread code calls the database, a file or JSON directly, for example `database.read {`, `Data(contentsOf:`, `.write(to:`, `JSONDecoder()` or `JSONSerialization.`. A file is main-thread code when it has `@MainActor`, a `View` or `App`, `ObservableObject`, `@Observable`, or an AppKit or UIKit delegate or controller. The failure names each call as `<path>:<line>`.

`Tests/IronPetCoreTests/MainThreadIOAllowList.txt` counts the calls that exist today, one `<count> <path>` line per file, sorted by path. The list only gets shorter. A higher count fails, and so does a count that is too low, until you lower the line or remove it at 0. Put new IO in a file without a main-thread marker, such as a plain struct whose methods run inside `Database.readInBackground`, `writeInBackground` or `enqueueWrite`. The scan sees only calls written in the file itself. A main-thread call into a synchronous wrapper in another file shows up at runtime, through `MainThreadIOProbe.record { ... }` in a test and the DEBUG probe log.

Check your change in the installed app, not just with `swift build`. Things like global hotkeys, Screen Recording and notifications only behave properly from `/Applications/IronPet.app`, signed with the `ironpet-dev` identity that `install.sh` creates.

### Run CI locally

```bash
scripts/local_ci.sh              # the commit you are on (HEAD)
scripts/local_ci.sh <commit>     # any commit, also one from before the runner existed
scripts/local_ci.sh --parts linux-core <commit>   # only the named parts
scripts/local_ci.sh --all        # every part, whatever the change touches
scripts/local_ci.sh --status <commit>   # exit 0 only when a green, complete report exists for exactly that commit
```

The runner tests commits, not your working tree. It stops with exit code 3 and a list of files when a tracked file is changed, a change is staged, or an untracked file is not ignored. It checks the commit out into its own folders under `~/Library/Caches/ironpet-local-ci/work/<part>/`, one per part, and keeps them between runs so builds are incremental. Only one run happens on a Mac at a time. A second run waits and prints the pid and commit of the first.

Which parts run follows CI. A commit on `origin/main` runs every part. Any other commit runs what `scripts/ci_changes.sh` of that commit says for the files changed since the merge base with `origin/main`, plus the `paths` filters of `windows.yml` and `linux-desktop.yml`. The Linux core part runs when the Mac part does. A part CI would skip is reported as "skipped (not needed by this change)" and counts as green. The `scripts` part is skipped when `mac` runs, because the Mac part's "Check scripts" step covers it.

| Part | What it runs | From |
|---|---|---|
| `mac` | `swift build`, `swift test`, the bundle with its three checks, "Check scripts" | `ci.yml`, job `test` |
| `scripts` | script syntax checks | `ci.yml`, job `scripts` |
| `ios` | `xcodegen generate`, `build-for-testing`, the watch build, the unit tests and the whole `IronPetRemoteUITests` target on one simulator | `ci.yml`, job `ios` |
| `linux-core` | `swift build --target IronPetCore` and the nine `swift test --filter` runs in `swift:6.1-noble` | `ci.yml`, job `linux` |
| `linux-desktop` | `cargo build -p ironpet-desktop --locked` and `cargo test --workspace --locked` in `ubuntu:24.04` | `linux-desktop.yml` |
| `windows` | a Windows machine reached over SSH, set in local configuration. Until it is set up the part reports "not run" | `windows.yml` |

Every part runs to its end even when another fails. Every `xcodebuild`, `swift build` and `swift test` goes through `buildslot --`, and the simulator steps through `simslot --`, which add the destination themselves. The runner does not pass a simulator id.

The exit code is 0 when every needed part passed or was skipped, 1 when a part failed (a part with no `result.json`, because it crashed or was killed, counts as failed), and 2 when nothing failed but a needed part did not run. "Not run" is never green.

The report is `report.md` and `report.json` in `~/.local/state/ironpet-local-ci/runs/<UTC time>-<first 8 characters of the commit>/`, next to one log folder per part. The first line is "green" or "not green" and the commit. The report lists each part's status, reason and wall time, the time of each step, the failing tests (from the xcresult bundles for the iPhone part, from the XCTest and cargo output for the others), the local Xcode, Swift, macOS, Docker image and Rust versions, and the blob of each workflow file at the commit next to the blob the runner mirrors. A "DIFFERENT" there means a workflow changed after the runner was written, so compare the steps. Local settings are shell variables in `~/.config/ironpet-local-ci/config`: `MAC_DEVELOPER_DIR` and `IOS_DEVELOPER_DIR` pick an Xcode for the Mac and iPhone parts. `scripts/test_local_ci.sh` checks the runner with fake parts. The "Check scripts" steps of `ci.yml` run every `scripts/test_local_ci*.sh`, so a part that adds its own test file needs no workflow change.

The Linux parts run in containers that copy how GitHub runs a `container:` job: `tail -f /dev/null` is PID 1, the checkout is at `/__w/ironpet/ironpet`, the user is root, `CI=true` and `GITHUB_ACTIONS=true` are set, and each step is a `docker exec`. The build folders are docker volumes, so no Mac build folder gets in. Container names start with `ironpet-local-ci-` and are removed when the run ends, also on Ctrl-C. The runner builds two images once, `ironpet-local-ci/swift:6.1-noble` (the apt line of CI) and `ironpet-local-ci/desktop:ubuntu-24.04` (the apt packages of `linux-desktop.yml` and rustup).

#### Why `RemoteShellTests` passed locally and failed on Linux in CI

`testALongRunKeepsRunningReadsOnlyNewOutputAndStopsWithItsChild` and `testStoppingADeviceEndsItsCommandsAndForgetsThem` (commit 4e9ce176) check that a stopped command's child is gone with `kill(pid, 0)`. GitHub starts a container job with `tail -f /dev/null` as PID 1. `tail` never calls `wait`, so a killed child whose parent died is reparented to it and stays a zombie, and `kill(pid, 0)` keeps succeeding. On macOS, launchd reaps it, so the tests passed there. The same tests fail in a plain `docker run <image> swift test --filter RemoteShellTests` on colima too, because the `swift` process that is PID 1 does not reap either. They pass with `docker run --init`, whose PID 1 reaps. The runner does not add `--init`: it copies GitHub's layout, so a test that depends on reaping fails here as it does in CI. `scripts/local_ci.sh --parts linux-core 4e9ce176` reproduces the failure of both tests.

#### What a local run does not show

- Mac part. CI runs macOS 15.8 with Xcode 16.4 (Swift 6.1.2, the macOS 15.5 SDK) on 3 cores. This Mac runs macOS 27.3 with Xcode 27.3 (Swift 6.4.4, the macOS 27.3 SDK). Swift 6.2 to 6.4 language features and compiler fixes compile here and fail in CI. Linux and Windows on Swift 6.1 catch that only for `IronPetCore`, `IronPetKit` and `IronPetHost`, not for the AppKit target. APIs of the macOS 26 and 27 SDKs compile here and fail in CI. Warnings and concurrency diagnostics differ. AppKit, SwiftUI, Foundation formatting, Keychain and TCC behave differently between macOS 15 and 27, so a test that asserts exact output can pass on one only. Timing differs under this Mac's load.
- iPhone part. CI uses Xcode 26.5 with the iOS 26.5 SDK. Locally it is Xcode 27.3 with the iOS 27.3 and watchOS 27.3 SDKs, on the same iOS 26.5 simulator runtime. UIKit and SwiftUI switch behaviour on the SDK an app is linked with (layout, bar and glass styling, keyboard and menu presentation), so element positions and hittability in a UI test can differ. iOS 27 SDK APIs compile here and fail in CI. The OS behaviour matches, because the runtime is 26.5 in both. Set `IOS_DEVELOPER_DIR` to a side-by-side Xcode 26.5 to close the gap.
- Tools. Node 24 here and 22 in CI, XcodeGen 2.43.0 and Bun 1.4.4 as in CI (the runner downloads both, checking the checksum), and the local Python 3 against the runner's.
- Linux. The local Docker VM is aarch64 and CI is x86_64, so the runner uses the native arm64 image: Swift under emulation is too slow and crashes. Architecture-specific behaviour is not covered. The desktop part builds in a container, where CI uses the runner VM, so its Rust version is whatever rustup installed when the image was built; the report prints it.
- Windows. See "Windows app" below.

#### iPhone UI tests in shards

CI runs the whole `IronPetRemoteUITests` target on one simulator. The local `ios` part splits it into `IOS_UI_SHARDS` shards (default 2, set in `~/.config/ironpet-local-ci/config`) and runs them at the same time, each as `simslot -- xcodebuild test-without-building` on its own simulator slot, all from the one build. A shard with no free slot waits like any simslot job. No shard names a simulator. The shards share no port or file. The mock Mac of each test (`MockIronPetServer`) asks the system for a free port (port 0), and each simulator has its own app sandbox.

The part reads the classes from the built bundle, so no list needs editing. It enumerates the classes of the built bundle with `-enumerate-tests` and compares them with the `XCTestCase` classes in `iOS/IronPetRemoteUITests/*.swift`. A difference fails the step. Then `scripts/local_ci/ios_shards.py` puts the classes longest first into the shortest shard, using the class times of the last local run (`~/Library/Caches/ironpet-local-ci/ios-ui-durations.json`). A class with no recorded time counts as the median, so a new class gets a shard without any edit.

A test that did not run fails the step. After the shards finish, every enumerated test must have a result in exactly one shard's result bundle. A shard that crashed, timed out or lost its simulator, a bundle that is missing, zero tests, or a test with no result fails the step, even when `xcodebuild` exited 0. The unit tests get the same check in the "Unit tests ran" step. A test that skips itself counts as run, and the count is printed. The report shows each shard's time, estimate and classes, and lists the failing tests of all shards together. `scripts/test_local_ci_ios.sh` checks the planner and these failure cases with fake results.

Measured on 2026-12-27 on this Mac (4 simulator slots, shared with other agents), the UI step only, 76 tests, all green:

| Shards | Runs (UI step wall time) | Load average at start |
|---|---|---|
| 1 | 2418 s, 2453 s | 6, 10 |
| 2 | 1847 s, 1945 s | 65, 99 |
| 3 | 946 s, 1616 s | 39, 133 |

Other agents caused the load and I could not control it, so the rows are not like for like. With 3 shards the run at the lowest load took 946 s, 39% of the single shard time, and in the run at load 133 one shard waited and took 1407 s. No test failed only at a higher shard count. The default stays 2, which leaves two slots for other agents. Set `IOS_UI_SHARDS=3` when the Mac is quiet.

#### Windows machine for the Windows part

The `windows` part runs the steps of `windows.yml` on a Windows machine that you reach over SSH. Nothing about the machine is in the repo. Two lines of `~/.config/ironpet-local-ci/config` name it, and an alias in `~/.ssh/config` holds its address, user and key:

```sh
WINDOWS_SSH_HOST=<alias from ~/.ssh/config>
WINDOWS_DIR=C:/<your folder on the machine>    # forward slashes, no spaces
```

Optional keys: `WINDOWS_BASH` (the path of Git Bash when `bash` on the SSH path is not it, for example WSL's), `WINDOWS_JOBS` (a job limit for `swift build`, `swift test` and cargo on a machine with little memory), `WINDOWS_LOCK_LIMIT` (seconds after which a held lock is stale, 5400), `WINDOWS_STEP_LIMIT` (the time limit of every step in seconds, 1200), `WINDOWS_ONLY_STEPS` (an extended regex on the step names, see below), `WINDOWS_BUSY_PATTERN` (an extended regex of process and scheduled task names of another project that uses the same machine; the run waits while one runs), `WINDOWS_SSH_OPTS` and `WINDOWS_SSH`. Without the two main keys, or when the machine does not answer an SSH connection within 10 seconds, the part is "not run" with that reason, the report starts with "not green" and the exit code is 2.

Set the machine up once, with everything in your own folder:

- OpenSSH server, with a key login for your user. Git for Windows, whose `bash` and `cygpath` the steps use.
- Swift 6.1-RELEASE for Windows (what `compnerd/gha-setup-swift` installs in CI), with the Visual Studio 2022 Build Tools and the Windows SDK it needs.
- vcpkg in `<WINDOWS_DIR>/vcpkg` with `vcpkg install "sqlite3[fts5,json1]:x64-windows"`. The part sets `VCPKG_SQLITE` to `<WINDOWS_DIR>\vcpkg\installed\x64-windows`.
- Rust through rustup at the version of the `windows-2022` image, which was 1.100.1 in image 20261213.394.1 (the "Included Software" link in the job log lists it), with the `rustfmt` component. `RUSTUP_HOME` and `CARGO_HOME` point into your folder.
- CMake and a `libclang.dll`, which the desktop build of whisper-rs needs (the `windows-2022` image has both). Unpack the portable CMake zip into your folder. The Swift toolchain ships a `libclang.dll`, so set `LIBCLANG_PATH` to its `usr\bin` folder.
- Python 3.12 (the minor version of `windows-2022`), installed for one user into your folder, with `python3.exe` next to `python.exe` and its folder put on `PATH` by `env.sh`. The Toolchain step fails when `python3` is missing, and the report shows its version.
- `<WINDOWS_DIR>/env.sh`, a bash file that every step sources first. It puts the toolchains on `PATH` and sets the variables the Swift installer and the Build Tools need.

Every run copies the exact commit into a git clone at `<WINDOWS_DIR>/src` (an incremental bundle over SSH, `core.autocrlf` off in that clone, so the golden files keep their LF line endings). `git clean` removes everything untracked except `.build` and `desktop/target`, which stay between runs. Then it runs the steps of `windows.yml` in order through `bash -l -s` with `CI=true` and `GITHUB_ACTIONS=true`: toolchain check, vcpkg SQLite, core build, host build, core tests, desktop build, desktop tests, host smoke test and the phone pairing test. Each step stops after 20 minutes (1.5 times its time in CI, and not less than 20 minutes), so a hang fails its own step and the later steps still run. A failed core build skips the host build and the core tests, a failed desktop build skips the desktop tests, and the other steps still run. A `swift test` on Windows writes nothing until it ends when its output is a pipe, so a step cut by its limit has an empty log. The part then runs each host test alone with a 100 second limit and names the one that gets no result as `(hung: no result within its limit)` in the failing tests. The report lists each step with its time, the failing tests, the compiler errors of a failed build, and the Swift, Rust, cargo, vcpkg SQLite and Git versions of the machine. The alias, the folder and the user name are replaced by `<windows>`, `<dir>` and `<user>` in every log.

Two runs never use the machine at once. A run takes the folder `<WINDOWS_DIR>/lock`, which holds the run id, the commit and the start time. A second run prints that line and polls every 10 seconds. A lock older than `WINDOWS_LOCK_LIMIT` is taken over. The lock is removed when the run ends and on Ctrl-C. A dropped SSH connection (`ServerAliveInterval` 30 seconds) fails the step with "connection lost".

`scripts/test_local_ci_windows.sh` checks all of this with a fake `ssh` and runs in the "Check scripts" steps of `ci.yml`.

What differs from `windows-2022`: CI has 4 cores and 16 GB, the machine has fewer, so a link of `IronPetCoreTests` or the desktop build can run out of memory (set `WINDOWS_JOBS`). CI is Windows Server 2022 with Visual Studio 2022 Enterprise, the machine is Windows 11 with the Build Tools, so MSVC and SDK minor versions can differ. CI runs the steps in an interactive runner session, the part runs them in a non-interactive SSH session, so a test that needs a desktop session behaves differently. CI uses the global git config, the part uses the clone's own. CI starts with an empty `%LOCALAPPDATA%`, which is where the host keeps its data when `IRONPET_ROOT` is not set, so the part points `LOCALAPPDATA` at an empty folder in your folder before every test run. The machine runs Windows Defender real-time protection, which `windows-2022` does not, so a build in a clean folder is slower than in CI, and raising `WINDOWS_STEP_LIMIT` is needed for the first build after a toolchain change. Measured on the first runs of `main`: warm builds took about 1 minute each, the desktop build 1 minute and the desktop tests 1.5 minutes. `HTTPBehaviourTests.testASocketRefusedByTheRateLimitIsAnsweredWith429` never ended on this machine until its test client waited after each close (see the SwiftNIO bug in "Windows app"), and the two 413 tests of the same class failed once under load, so a run here can fail a test that CI passes. CI restores caches, the part keeps `.build` and `desktop/target` on disk, so a run after a toolchain change should delete them.

To run one step while you work on it, set `WINDOWS_ONLY_STEPS` to an extended regex on the step names, for example `WINDOWS_ONLY_STEPS='^Test the desktop' scripts/local_ci.sh --parts windows`. Only the matching steps run, next to Toolchain and Install SQLite, and the others show as skipped. A partial run is never green: the part is "not run" with the reason "partial run: steps matching ... only" when the steps pass (the run exits with 2), and "failed" when one fails. Leave the variable out of the local config, and set it for a single command.

#### Local times next to CI

Three runs of `scripts/local_ci.sh --all` one after another on commit 261d78a3 were all green, with the same parts and statuses each time (`scripts` is skipped because the `mac` part runs its steps). Times are in seconds. The Windows machine ran the Windows 11 setup described above. The Mac, iPhone and Linux core times of CI come from the `ci.yml` run on `d825332a`, the nearest earlier commit with a finished run (the `ci.yml` run on 261d78a3 was cancelled by the next push). The 8 commits between them change source files, so these CI times are not for the same tree. The Windows and Linux desktop times come from the runs on 261d78a3 itself.

| Part and step | Run 1 | Run 2 | Run 3 | CI |
|---|---|---|---|---|
| mac (CI job `test`) | 1067 | 1107 | 1274 | 2460 |
| mac, Build | 25 | 28 | 29 | 257 |
| mac, Unit tests | 728 | 706 | 752 | 1374 |
| mac, Bundle the app | 263 | 322 | 439 | 652 |
| mac, Check scripts | 51 | 50 | 53 | 53 |
| ios (CI job `ios`) | 1428 | 1423 | 1515 | 5592 |
| ios, Build for testing | 17 | 15 | 26 | 916 |
| ios, Build the watch app | 5 | 7 | 5 | 216 |
| ios, Unit tests | 174 | 171 | 200 | 417 |
| ios, UI tests (2 shards in parallel locally, one job in CI) | 1212 | 1212 | 1264 | 3957 |
| linux-core (CI job `linux`) | 280 | 270 | 254 | 407 |
| linux-core, Build the core | 58 | 57 | 59 | 75 |
| linux-core, Core tests | 220 | 212 | 194 | 277 |
| linux-desktop | 30 | 32 | 31 | 162 |
| linux-desktop, Build the desktop shell | 1 | 0 | 1 | 30 |
| linux-desktop, Test the desktop shell | 29 | 31 | 29 | 50 |
| windows | 886 | 883 | 882 | 2067 |
| windows, Build the core | 63 | 58 | 58 | 321 |
| windows, Build the host | 58 | 56 | 58 | 46 |
| windows, Core tests | 532 | 534 | 536 | 966 |
| windows, Build the desktop shell | 4 | 2 | 2 | 62 |
| windows, Test the desktop shell | 51 | 52 | 52 | 91 |
| windows, Host smoke test | 143 | 150 | 144 | 337 |
| Whole run (CI: longest job, `ios`) | 1433 | 1424 | 1516 | 5592 |

The load average at the start of each run was 1.4, 4.3 and 30. Other agents use the same Mac, so run 3 is slower in the `mac` part (Bundle the app 439 against 263) and is not like for like with run 1. A run needs 24 to 25 minutes against 93 minutes for CI's longest job. The machines and toolchains differ (see "What a local run does not show"), so the numbers show the order of magnitude and do not predict CI's time on a pull request.

#### Known failures

On the Windows 11 test machine `HTTPBehaviourTests.testAChunkedBodyLargerThanTheCapIsRefusedWith413` stalls in about 1 run in 5 or 6 (#1283). A run where it fails is "not green, known failure #1283", not green. Do not skip, repeat or weaken the test to get a green run. All three runs above passed it.

### Website

`web/` is the ironpet.ai site: Next.js with a static export, docs and blog posts as Markdown in `web/content/`, and the FAQ in `web/content/faq.json`. It needs Node 22 or newer.

```bash
cd web
npm ci
npm run dev     # http://localhost:3000
npm run build   # static site in web/out
```

Both commands first copy `docs/screenshots/` and the app icon into `web/public/`, so the site uses the README's screenshots. Ghost's sprite sheet, `web/public/pet/ghost.webp`, is committed because the site builds on Linux; after changing `tools/make_pet.swift`, regenerate it with `web/scripts/make-pet.sh` (needs `cwebp`). The download links read the latest GitHub release at build time.

Merging a change to `web/` does not publish it. To update ironpet.ai, open Actions → **Deploy website** → Run workflow on `main`. It builds the site on a GitHub runner and uploads `web/out` to Netlify with a pinned Netlify CLI; untick **production** to get a draft deploy with its own URL first, and the job summary links to the result. `web/netlify.toml` makes Netlify skip the builds it would otherwise start for every push and pull request, so the site costs Netlify credits only when someone runs the workflow. It runs only from `main`. Setup, once:

- Create a **GitHub environment** named `website`, limited to the branch `main`, with no required reviewers, before the first run (a workflow that names a missing environment creates it with no restrictions).
- Create a Netlify personal access token (Netlify → User settings → Applications → Personal access tokens) and add it with `gh secret set NETLIFY_AUTH_TOKEN --env website`.
- Optionally, in Netlify's Project configuration → Build & deploy → Continuous deployment, choose **Stop builds**, so Netlify doesn't even start the builds it would skip.
- For website analytics on `ironpet.ai`, run `web/supabase/website_analytics.sql` in your Supabase project's SQL Editor, then add `NEXT_PUBLIC_SUPABASE_URL` (environment variable) and `NEXT_PUBLIC_SUPABASE_ANON_KEY` (environment secret) to the `website` GitHub Actions environment (or `web/.env.local` for local testing). When unset, analytics silently no-ops.

The homepage clips in `web/public/videos/` (an MP4 and a JPEG poster each) are committed too. `./scripts/videos.sh` renders them with `IronPet --render-videos` from the same sample data as the screenshots: the window clips open a real ironpet window on screen and record it as its sample stores change, so leave the Mac alone for the minute it takes. `./scripts/videos.sh chat agents` renders only those clips. Re-render a clip when the view it shows changes.

### iOS app

`iOS/project.yml` describes the Xcode project (app plus the `IronPetWidget` and `IronPetShare` extensions). `xcodegen generate` in `iOS/` writes it, and the tests run on one destination. CI uses an iPhone 17 simulator with iOS 26.5 on Xcode 26.5 (`IOS_DESTINATION` and `DEVELOPER_DIR` in `.github/workflows/ci.yml`), and the `macos-26` runner image provides both without a download. A push to `main` runs one `ios` job on one macOS runner. It starts `scripts/ios_boot_simulator.sh` in the background, which waits up to 10 minutes for the iPhone 17 device to appear (it creates the device when the runtime is installed but the device is missing), boots it and exports `SIM_UDID`. While that runs, the job generates the project and compiles the app and its tests once with `xcodebuild build-for-testing` against `generic/platform=iOS Simulator`, so the build needs no installed simulator. It then waits for the boot and runs the unit tests and the whole `IronPetRemoteUITests` target with `xcodebuild test-without-building -xctestrun` on `IOS_DESTINATION`, each with `-retry-tests-on-failure -test-iterations 2`. A new UI test class runs without a list to update. Every UI test log line starts with the elapsed seconds, and the `ios-xcresult` artifact (unit and UI result bundles) is uploaded on every run that is not cancelled, so the log and the artifact show where the time goes and which test failed.

A pull request splits that work, so the iPhone tests finish sooner. The `ios-build` job boots the simulator, builds once with `build-for-testing`, uploads the built products as the `ios-products` artifact and lists every UI test. Two `ios-ui` jobs (shards) download the products and run `test-without-building`, each on its own macOS runner. Shard 1 runs the unit tests first. A planner, `scripts/ios_ui_shards.py`, puts whole UI classes into shards by their duration on the last green `main` run, so the shards take about the same time. `ios-ui-check` fails when the shards together missed a UI test or ran one twice, and the required `build` check waits for every shard. All UI tests still run on every pull request, and a new UI test class needs no list. `IOS_UI_SHARDS` in `.github/workflows/ci.yml` sets the shard count: 2 is the default, and 3 adds a separate `ios-unit` job for the unit tests. A shard that fails shows in the run as `ios-ui (shard N)`, and each shard uploads its own `ios-ui-N-xcresult` artifact.

GitHub allows at most 5 macOS jobs at once on this account, and a job over the limit queues. A pull request run uses 3 macOS jobs with 2 shards (build and two shards) and 5 with 3 shards plus the unit job, so two shards leave room for a run on `main` and for other pull requests. Five shards in one run made other runs wait 40 minutes or more, which is why one `ios` job once replaced them. Pushes to `main` keep the single `ios` job for the same reason.

Run the tests on the same destination before you push:

```sh
export IOS_DESTINATION="platform=iOS Simulator,name=iPhone 17,OS=26.5"
xcodebuild test -project iOS/IronPetRemote.xcodeproj -scheme IronPetRemote -destination "$IOS_DESTINATION" -only-testing:IronPetRemoteTests
xcodebuild test -project iOS/IronPetRemote.xcodeproj -scheme IronPetRemote -destination "$IOS_DESTINATION" -only-testing:IronPetRemoteUITests/<Class>
```

Run the second command for each UI class your change touches. `xcrun simctl list runtimes` must show iOS 26.5. If a device named iPhone 17 does not exist on it, create one with `xcrun simctl create "iPhone 17" com.apple.CoreSimulator.SimDeviceType.iPhone-17 com.apple.CoreSimulator.SimRuntime.iOS-26-5`. The Mac side is tested by `swift test`, which also runs the IronPetKit tests.

`./scripts/ios_testflight.sh` archives the app and uploads it to TestFlight. On your Mac it signs with the Apple account signed in to Xcode, which must be on the team in `project.yml`; with `ASC_KEY_FILE`, `ASC_KEY_ID` and `ASC_ISSUER_ID` all set it signs with that App Store Connect API key instead, through Apple's cloud-managed signing, which is what the workflow below does. Either way it needs the `dev.ironpet.app` app to exist in App Store Connect. The App Group `group.dev.ironpet.app` must be enabled for the app and the widget extension on that team so the Home Screen widget can read the pet snapshot. Each upload needs a higher build number; the script uses the UTC time unless you pass one. The app icon comes from `swift tools/make_icon.swift <pet.png> iOS/IronPetRemote/Assets.xcassets/AppIcon.appiconset/icon-1024.png --ios`.

#### Uploading from GitHub

`.github/workflows/testflight.yml` does the same on a GitHub runner, so a build no longer needs one person's Mac. Open Actions → **TestFlight iOS** → Run workflow on `main`. The run starts right away (the `testflight` environment has no required reviewers), archives with Xcode 27.2 on GitHub's `xcode-27` runner image and uploads. App Store Connect requires the iOS 27 SDK from April 2027 (warning ITMS-90725 until then), which is why it is not the `macos-15` image that stops at Xcode 26; use a release Xcode, never a beta, and move the pin when Apple asks for a newer one. The build number is the UTC time, as in the script, so it is always above the earlier ones; a run number would be lower than the builds already uploaded and be rejected. The version is the `VERSION` file, which the script passes to `xcodebuild` as `MARKETING_VERSION`, so a release needs no edit to `project.yml`. The job summary shows both, and the build appears in TestFlight once App Store Connect has processed it. It runs only from `main`, never for pull requests or tags.

It signs with an App Store Connect API key, so no certificate or provisioning profile is stored. The archive still signs with a development certificate, which Xcode creates through the key because the runner's keychain is empty; `scripts/ios_revoke_certificates.py` revokes it when the script exits, matched by serial number, so the account never fills up with certificates whose private keys left with the runner. If that revoke fails, the run fails even after a successful upload, and the log says to revoke the certificate by hand in developer.apple.com → Certificates (it is named "Created via API"). The same happens for a local upload with the key set. Set this up once, before the first run:

- Create a **GitHub environment** named `testflight` (Settings → Environments → New environment). Under *Deployment branches and tags* choose *Selected branches and tags* and add the branch `main`. There are no required reviewers on this environment so manual and agent-dispatched runs do not pause waiting for approval; anyone with write access can start a run on `main` and reach the key, so only give write access to people you trust with it. Create the environment before the first run, because a workflow that names a missing environment creates it with no restrictions. The secrets go in this environment, not in the repository's own secrets, for the same reason as the Mac build: a repository secret reaches every workflow a collaborator pushes on any branch.
- Create an App Store Connect API key for iOS (App Store Connect → Users and Access → Integrations → Team Keys) with the **Admin** role, which cloud-managed distribution signing needs; if the first run fails with a signing error, a lower role is the likely cause. Keep it apart from the Mac notarization key, which only needs Developer. The `.p8` downloads only once.
- Add three secrets: `base64 -i AuthKey_XXXX.p8 | gh secret set ASC_KEY_P8 --env testflight`, then `gh secret set ASC_KEY_ID --env testflight` and `gh secret set ASC_ISSUER_ID --env testflight` (the issuer ID is shown above the keys).

### Releasing the Mac app

`.github/workflows/release.yml` (shown as **Release macOS** in the Actions tab) builds the Mac app and attaches a `.dmg` and its `.sha256` to a **draft** GitHub Release. Push a tag that is on `main` (`git tag v0.1.0 && git push origin v0.1.0`), or run the workflow from the Actions tab on `main` with a version (it refuses other branches, tags that are not on `main`, and a version whose tag already points at another commit). The build is Apple Silicon only, because GitHub's macOS runners are arm64. Then review the draft on the Releases page and publish it; publishing a draft that a manual run made creates the tag, and the run that tag starts skips itself. After publishing, bump the Homebrew cask by hand in [homebrew-ironpet](https://github.com/irtazahashmi/homebrew-ironpet) (its README lists the steps). The repository is public, so a published release is a public download. The version comes from the tag and the build number is the run number. The `VERSION` file at the repo root holds the version the app reports in dev builds too: bump it in a commit on `main` before tagging, and the workflow refuses any tag or input that does not match it. A published release is never rebuilt: bump the version instead.

Without secrets the build is signed ad hoc and named `IronPet-<version>-unsigned.dmg`. Once the certificate secret exists the workflow insists on a notarized build: a certificate that does not validate, or missing notary secrets, fail the run instead of quietly producing a weaker file. To sign and notarize it, the account holder first creates a GitHub **environment** named `release` (Settings → Environments → New environment), and under *Deployment branches and tags* chooses *Selected branches and tags* and adds the branch `main` and the tag pattern `v*`. The secrets go in that environment, not in the repository's own secrets: a repository secret reaches every workflow a collaborator pushes on any branch, whatever `release.yml` checks, while the environment admits only `main` and `v*` tags. There are no required reviewers on this environment so tagged and dispatched releases run without waiting for approval; set up the tag ruleset below before adding the first secret, and only give write access to people you trust with the signing secrets:

- A tag ruleset (Settings → Rules → Rulesets → New tag ruleset): target `v*`, tick *Restrict creations*, *Restrict updates* and *Restrict deletions*, and add the *Write*, *Maintain* and *Admin* repository roles to the bypass list. Collaborators with write access can then push release tags; people without write cannot.

Create the environment before the first run, because a workflow that names a missing environment creates it with no restrictions. Then add five secrets, each from a file with `base64 -i <file> | gh secret set <NAME> --env release` (or `gh secret set <NAME> --env release` for the plain ones):

- `MACOS_CERT_P12` and `MACOS_CERT_PASSWORD`: a **Developer ID Application** certificate. Create it in Xcode → Settings → Accounts → Manage Certificates → + → Developer ID Application, then export it from Keychain Access as a `.p12` with a password.
- `NOTARY_KEY_P8`, `NOTARY_KEY_ID` and `NOTARY_ISSUER_ID`: an App Store Connect API key with the Developer role or higher (App Store Connect → Users and Access → Integrations). The `.p8` downloads only once.

#### Auto-update keys (Sparkle)

Installed apps update themselves through [Sparkle](https://sparkle-project.org). Each release carries `IronPet-<version>.zip` and `appcast.xml` next to the DMG, and the app reads `https://github.com/irtazahashmi/ironpet/releases/latest/download/appcast.xml`. That URL resolves only to a **published** release, so a draft reaches nobody. Sparkle installs an update only if its EdDSA signature verifies against the public key inside the running app, so the key pair is created once and kept:

1. Make the pair on a Mac you trust: `swift package resolve`, then `.build/artifacts/sparkle/Sparkle/bin/generate_keys`. It stores the private key in your login Keychain and prints the public key.
2. Export the private key to a file: `.build/artifacts/sparkle/Sparkle/bin/generate_keys -x sparkle_private_key`. The file holds the base64 of a 32-byte seed. Back it up in a password manager. Losing it means every installed app has to be reinstalled by hand once, because no update signed with a new key would verify.
3. Put the private key in the `release` environment as a secret: `gh secret set SPARKLE_ED_PRIVATE_KEY --env release < sparkle_private_key`. Then delete the file. The secret is only read by the "Sign the update and write appcast.xml" step.
4. Put the public key in the same environment as a **variable**, not a secret: `gh variable set SPARKLE_PUBLIC_ED_KEY --env release --body '<public key>'`. The build writes it into `Info.plist` as `SUPublicEDKey`. `scripts/make_appcast.sh` derives the public half of the private key and stops the run when it differs from the one in the app, so a mismatch fails the release instead of shipping updates no app accepts.

Do this before the first release you want installed apps to pick up. Apps built before the key existed have no `SUPublicEDKey` and cannot update themselves, so they need one manual install. Without the secret the appcast step prints a notice and the release is as before. Never commit the private key. Add the key and variable only after the `release` environment restrictions and tag ruleset above are in place, because the secret is as sensitive as the signing certificate: whoever can sign an update can run code on every Mac that has the app.

Updates are checked once a day and downloaded in the background. A downloaded update waits while an agent turn, a voice note or a meeting recording is running, and installs when they end or when the user clicks the badge on the pet (Settings → General → Updates has the switches and Check now). A build from `scripts/install.sh` never checks or installs. To try an update locally, build an older and a newer version with `IRONPET_SPARKLE_PUBLIC_KEY` set, make an appcast with `scripts/make_appcast.sh <zip> --url-base http://127.0.0.1:8000`, serve the folder, and start the older build with `IRONPET_APPCAST_URL=http://127.0.0.1:8000/appcast.xml` (a dev build honours this variable; a release build ignores it).

`./scripts/release_mac.sh <version> [build]` does the same on your Mac and writes to `dist/`, using the certificate in your login keychain and either `NOTARY_PROFILE` (saved with `xcrun notarytool store-credentials`) or the three `NOTARY_*` variables. It needs the toolchain the workflow uses, Xcode 16.4: a newer Swift links the app to libraries that macOS 14 and 15 lack, and the script stops with an error when it sees that (`IRONPET_ALLOW_NEW_TOOLCHAIN=1` lets it through for a file you will only run on macOS 26 or later, and the notes say so). Most of the time, let the workflow build it. Hardened runtime needs the entitlements in `Resources/IronPet.entitlements`; add one there when a new feature needs a protected resource such as the camera or calendars, or a notarized build loses it silently.

### Releasing the Windows app

A release run of `release.yml` also builds `IronPet-<version>-windows-x64-unsigned.zip` and attaches it to the same draft, when a Windows app path changed since the previous release. The `windows-changes` job runs `desktop/release/windows_changed.sh <version>`. The previous release is the highest `v*` tag that is an ancestor of the commit, leaving out the tag being built. A change to `Sources/IronPetHost/**`, `Tests/IronPetHostTests/**`, `desktop/**` or `.github/workflows/windows.yml` between that tag and the commit starts the build, and so does a repository with no earlier tag. A change only to shared code such as `Sources/IronPetCore/**` does not, so the Windows download stays at the version that last changed the app. Otherwise the Windows jobs are skipped and the release is the Mac release alone. `desktop/release/test_windows_changed.sh` checks the rule on sample repositories.

`release-windows.yml` builds the zip on `windows-2022` and publishes nothing. The `publish-windows` job in `release.yml`, which runs after `publish`, uploads the zip to the draft. None of the three Windows jobs has a signing secret or an environment, and the Mac jobs are as they were. The zip holds `IronPetHost.exe`, `ironpet.exe`, `ironpet-front.exe`, the DLLs they load (the Swift runtime, `sqlite3.dll` and the Visual C++ runtime), the six pet sheets in `pets\`, the chat adapters `claude.mjs`, `codex.mjs` and `pi.mjs` in `acp\` (built by the workflow's `assets` job from `sidecar/` with Bun, and looked up by `ACPRuntime.adapterFile` next to `IronPetHost.exe`), and `IronPet.cmd`, which only starts the app (the app starts the server). `desktop/release/package.sh` copies the DLLs by reading each executable's imports, and `desktop/release/test_package.sh` checks that walk with a fake `objdump`. The workflow builds `IronPetHost.exe` first and exports `IRONPET_SCHEMA` from `IronPetHost.exe --schema-version` before it builds `ironpet.exe`, which reads it at build time to tell a newer database from its own. `desktop/release/check_schema.sh <host>` prints the number to export. It takes it from the host when `IRONPET_SCHEMA` is unset, and stops the job before `cargo` (and `package.sh` repeats it) when `--schema-version` fails or prints no positive integer, or a set `IRONPET_SCHEMA` is not a positive integer or differs from the host's. Before the upload, the workflow unzips the file into a fresh folder, sets `PATH` to the system folders only, starts `IronPetHost.exe` and sends it a GET on its loopback port, and then runs `desktop/release/check_chat.sh` on the unzipped `IronPetHost.exe` under Git Bash, which sends one message with a stub `claude` (a `claude.cmd` as well, because the host runs only a PATHEXT file) first on `PATH` and fails, naming the adapter, when the reply says the adapter is missing.

To try the build without a release, run **Release Windows** from the Actions tab on any branch. It builds the zip and keeps it as the `windows-dist` artifact for 7 days. A pull request that changes `.github/workflows/release-windows.yml`, `desktop/release/check_chat.sh` or `desktop/release/package.sh` runs the workflow too, under the version in the `VERSION` file.

### Releasing the Linux app

Every release run of `release.yml` also builds `IronPet-<version>-linux-amd64.deb` and `IronPet-<version>-linux-amd64.deb.sha256` and attaches both to the same draft. The build runs for every release, not only when a Linux path changed, so the Linux download never lags behind the Mac one.

The `linux` job calls `release-linux.yml`, which first builds `IronPetHost` in a `swift:6.1-noble` container (`swift build -c release --product IronPetHost --static-swift-stdlib`), builds the desktop app and `ironpet-front` with `desktop/release/linux/build_app.sh` (which sets `IRONPET_SCHEMA` from `IronPetHost --schema-version` when it is unset, and stops before `cargo` when that fails or a set `IRONPET_SCHEMA` is not a positive integer or differs from the host's), builds the chat adapters with `scripts/build_adapters.sh adapters` (npm and Bun, as in the Windows build), packages everything with `ACP_DIR=<adapters> PETS_DIR=<pets> HOST_BINARY=<IronPetHost> FRONT_BINARY=<ironpet-front> desktop/release/linux/package_deb.sh <binary> <version> <out-dir>` (the package installs the server and the front in `/usr/lib/ironpet`, where the app looks for them, and `claude.mjs`, `codex.mjs` and `pi.mjs` in `/usr/lib/ironpet/acp`, where the server looks for the chat adapters; the script stops with the adapter's path when one is missing or empty, before any other work, and the six pet sheets `ghost.png`, `mochi.png`, `hamster.png`, `panda.png`, `bunny.png` and `cat.png` in `/usr/lib/ironpet/pets`, beside `IronPetHost`, where the gallery finds them; `desktop/release/check_pets_dir.sh` stops the script with the sheet's path when one is missing, empty or not a PNG, before any other work) and checks the package with `desktop/release/linux/check_deb.sh <deb>`. `tools/make_pet.swift` needs AppKit, so a `pets` job on a `macos-15` runner draws the sheets with `scripts/draw_pets.sh pets` and the `linux` job downloads them (`linux-pets`, kept one day) and passes them as `PETS_DIR`. The `publish-linux` job in `release.yml` runs after `publish` and uploads the two files to the draft. It checks out nothing and refuses a release that is no longer a draft. None of the Linux jobs has a secret or an environment. Only `publish-linux` waits for `linux`, so a failed Linux build leaves the Mac and Windows files attached. When `publish-linux` fails, the release notes still have the Linux line, so whoever reviews the draft removes that line before publishing. After the check, the workflow extracts the adapters with `dpkg-deb -x` and runs `desktop/release/check_acp.sh` on them on the runner (`node --check` on each, and `initialize` answered by the Claude Code and Pi adapters with their CLIs stubbed), because the check container has apt's Node 18. `check_deb.sh` itself runs `desktop/release/check_chat.sh` on the installed server, and `desktop/release/check_pets.sh /usr/lib/ironpet/IronPetHost --folder /usr/lib/ironpet/pets --restart`, which starts it on a temporary data folder, pairs, and fails unless the gallery lists Ghost, Mochi, Hamster, Panda, Bunny and Cat from that folder and a picked Bunny is still the pet after a restart. The shell tests are `desktop/release/test_check_pets.sh`. A pull request that changes `desktop/release/linux/**`, `sidecar/**`, the adapter scripts or `release-linux.yml` runs the workflow too, with the version from `VERSION`, and its `linux-dist` artifact holds the package. To try the build without a release, run **Release Linux** from the Actions tab.

The package is a `.deb` and not an AppImage. Ubuntu 24.04 does not install `libfuse2`, which every AppImage needs, and `sudo apt install ./file.deb` installs the libraries the package declares, including the Vulkan driver that GPUI needs and an AppImage cannot carry. The `Depends` line has the libraries `dpkg-shlibdeps` finds in the binary and the ones the app opens with `dlopen`, which it cannot see (the list and the reason for each entry are in `package_deb.sh`). After a change to the desktop app's dependencies, find new `dlopen` libraries by running the app with `LD_DEBUG=libs` in a clean `ubuntu:24.04` container.

`GGML_NATIVE=OFF` is set for the release build. whisper.cpp otherwise compiles for the CPU of the runner, which can have AVX-512, and the app then stops with an illegal instruction on a CPU without it. `check_deb.sh` fails when `objdump -d` finds a zmm register. The package needs an x86_64 CPU with AVX2.

To build and check the package on your own machine (Docker is the only tool the check needs; the build container needs the packages of `linux-desktop.yml` and Rust, and `package_deb.sh` needs `dpkg-dev`, so run the build and the packaging in an `ubuntu:24.04` container too):

```bash
# in a container with the build packages, dpkg-dev and Rust, from the repository root
(cd desktop && GGML_NATIVE=OFF cargo build --release -p ironpet-desktop --locked)
./scripts/build_adapters.sh adapters
# on a Mac (AppKit), then copy the folder to where you package
./scripts/draw_pets.sh pets
ACP_DIR=adapters PETS_DIR=pets ./desktop/release/linux/package_deb.sh desktop/target/release/ironpet "$(cat VERSION)" dist
# on the machine with Docker
./desktop/release/linux/check_deb.sh dist/IronPet-*-linux-*.deb
```

`check_deb.sh` installs the package in a fresh `ubuntu:24.04` container and checks the files, `ldd` (for the server and the front too: a library must come from a package of a clean `ubuntu:24.04` or from `Depends`), that `IronPetHost --help` and `ironpet-front --help` print their usage, that the package is at most 80 MB, `Installed-Size` at most 250 MB and `IronPetHost` at most 130 MB (every size is printed), the desktop entry and the zmm count (x86_64 only). It then starts the app under Xvfb with the lavapipe Vulkan driver and under `weston --backend=headless`, and fails when the app is gone after 15 seconds, prints "panicked", has opened no window, has not started `IronPetHost` or has not written its pairing file. A window is found with `xwininfo` by its `WM_CLASS` of `ai.ironpet.desktop` under Xvfb, and by `set_app_id("ai.ironpet.desktop")` in the Wayland trace under weston. An app that has no display backend (see `desktop/app/Cargo.toml`, the features of `gpui_platform`) idles with no window and would pass the first two checks, which is why the window is checked. weston's headless backend has no input device and so no `wl_seat`, which GPUI needs, so the app stops there with "does not provide wl_seat". The script says so and skips the Wayland start, and the run on a real Wayland desktop covers it. `release-linux.yml` also fails before the build when `cargo tree` does not show the `wayland` and `x11` features of `gpui_platform`. On a Mac, Docker runs `arm64` containers, so the package is an `arm64` one, which has no zmm check.

### Releasing the desktop app for macOS

A release run of `release.yml` also builds `IronPet-Desktop-<version>-macos-arm64.dmg` and its `.sha256`, the desktop app as `IronPet Desktop.app`, and attaches them to the same draft. The display name, the bundle id and the file prefix are in `desktop/release/macos/names.sh`, which the scripts and the workflow steps source. The docs text and the release notes in `scripts/release_mac.sh` say the name in words, and `desktop/release/macos/test_sign_mac.sh` fails when `web/content/docs/windows.md` does not contain it, so a rename edits those and the test tells you what is left.

Three jobs do it, after the Mac jobs, and no other job waits for them, so a failed desktop build leaves the Mac, Windows and Linux files on the draft.

- `desktop-mac` calls `release-mac-desktop.yml`, which runs `desktop/release/macos/build_mac.sh` with `MACOSX_DEPLOYMENT_TARGET=14.0`: it builds `IronPetHost` with SwiftPM in release mode, exports `IRONPET_SCHEMA` from `IronPetHost --schema-version` (the build stops before `cargo build` when it is set to another number), builds `ironpet` and `ironpet-front` for `aarch64-apple-darwin`, and makes the bundle with `package_mac.sh` (`IronPetHost` and `ironpet-front` in `Contents/MacOS` next to `ironpet`, each signed ad hoc with its identifier). `package_mac.sh` also needs `PETS_DIR`, the folder with the six pet sheets, and copies them to `Contents/Resources/pets` (the server reads `Bundle.main.resourceURL`, which is that folder for the bundled server) before it signs; `build_mac.sh` draws them with `scripts/draw_pets.sh` into `<out-dir>/pets` unless `PETS_DIR` is set, and `check_mac.sh` fails with the sheet's path when one is missing, empty or not a PNG, before it verifies the signature. Before it builds anything, `build_mac.sh` builds the chat adapters with `scripts/build_adapters.sh` (npm and Bun) into `<out-dir>/acp-build`, unless `ACP_DIR` names a folder that has them. `package_mac.sh` needs `ACP_DIR`, stops with the adapter's path when `claude.mjs`, `codex.mjs` or `pi.mjs` is missing or empty, and copies them to `Contents/Resources/acp`, never to `Contents/MacOS`, where codesign takes every file for code. `check_mac.sh` checks the bundle, including that the three adapters are there and not empty (it never starts one, because the signing job calls it with secrets in place), the server's size (90 MB at most) and that no binary loads a library outside the system and the bundle, and the workflow uploads it as `desktop-mac-app`. Where no secret exists, the workflow then runs `desktop/release/check_acp.sh` on the bundle's adapters (`node --check` on each, and `initialize` answered by the Claude Code and Pi adapters with their CLIs stubbed) and `desktop/release/check_chat.sh` on the bundled `IronPetHost`, which sends one message with a stub `claude` first on `PATH` and fails when the reply says the adapter is missing. `test_check_acp.sh` tests the stop with fake adapters. Next to it the workflow runs `desktop/release/check_pets.sh "<app>/Contents/MacOS/IronPetHost" --folder "<app>/Contents/Resources/pets" --restart` (the gallery lists the six pets from the bundle, and a picked Bunny survives a restart), and `test_check_pets.sh`. To check the pets on your own machine, build the bundle with `desktop/release/macos/build_mac.sh <version> <build-number> <out-dir>` (it draws the sheets itself, or use `./scripts/draw_pets.sh <dir>` and `PETS_DIR=<dir>`), then run `desktop/release/check_pets.sh <app>/Contents/MacOS/IronPetHost --folder <app>/Contents/Resources/pets --restart` from a folder outside the checkout. To see a real answer on your own machine, run `desktop/release/check_chat.sh <IronPetHost> --real` with `claude` installed. The same workflow runs for a pull request that changes `desktop/release/macos/**`, `sidecar/**` or the adapter scripts. It has no secret and no environment.
- `desktop-mac-sign` runs in the `release` environment with the same secrets as the `mac` job and no others. It runs only the repository's scripts and Apple's tools: `sign_mac.sh` signs `IronPetHost` (`ai.ironpet.desktop.server`, `IronPetHost.entitlements`) and `ironpet-front` (`ai.ironpet.desktop.front`, `ironpet-front.entitlements`) first and the app after them, never with `--deep`, each with the hardened runtime and a timestamp, the app with `IronPet-Desktop.entitlements` (the microphone and calendars, nothing else), makes the DMG with an Applications link, notarizes and staples it, and checks that the designated requirement names `ai.ironpet.desktop` and the team. That requirement is what the Keychain item of the pairing grants access to, so a signed update keeps access with no prompt. The keychain and the key files are deleted in an `if: always()` step before the upload. Without the certificate the job ships `-unsigned.dmg` with the ad hoc signature, and with the certificate but no notary key it fails.
- `publish-desktop-mac` adds the DMG and the checksum to the draft. It checks out nothing.

`sign_mac.sh` also refuses to sign with a Developer ID a bundle that holds `IronPetHost` while any row of `docs/release-checks/1289.md` is `open`, and prints each open row, so `desktop-mac-sign` fails and the Swift app's release, which does not use these scripts, is not held back. Set a row to `passed` only after the check ran on a signed build, with the build, the date and the evidence in the row. The one way past the guard is a test build (`IRONPET_TEST_BUILD=1` with a version like `0.1.15-test.3`), which `sign_mac.sh` signs and notarizes while it prints each open row as a warning, and for which it makes no update archive. `release.yml` refuses a version with `-test.`, so a test build is never released. `test_release_checks.sh` tests the guard on fixture files and `test_build_mac.sh` the schema rule of `build_mac.sh`.

`test_sign_mac.sh` runs `sign_mac.sh` with stubbed `codesign`, `xcrun`, `spctl` and `hdiutil` for the signed, unsigned and failing cases, and with the real tools and the ad hoc identity. A Developer ID is never used outside the workflow, so what only a real release shows is how Gatekeeper treats the downloaded file, that the attach step works and that an update asks nothing of the Keychain. Check those at the first release and at the first update after it.

#### Test builds of the desktop app

`.github/workflows/test-build-mac-desktop.yml` ("Test build of the macOS desktop app") makes a signed, notarized and stapled build for the checks of `docs/release-checks/1289.md`. Start it from the Actions tab on `main`; it fails on any other ref and takes no input. The version is the `VERSION` file plus `-test.<run number>` (for example `0.1.15-test.3`). `release-mac-desktop.yml` builds the bundle, and the `sign` job, the only one in the `release` environment, runs `sign_mac.sh` with `IRONPET_TEST_BUILD=1`. The artifact `desktop-mac-test-build` holds `IronPet-Desktop-<version>-macos-arm64.dmg` and its `.sha256` for 14 days. The workflow makes no release, tag, appcast or update archive, and every job has `contents: read`. `test_test_build_workflow.sh` checks that. A row of `docs/release-checks/1289.md` is checked on such a build, and its Build cell names the version.

#### Updates of the desktop app

The macOS desktop app updates itself with Sparkle from its own feed, and the Swift app's feed and archive are unchanged.

| | Swift app | Desktop app |
|---|---|---|
| Bundle id | `dev.ironpet.app` | `ai.ironpet.desktop` |
| `SUFeedURL` | `.../releases/latest/download/appcast.xml` | `.../releases/latest/download/appcast-desktop.xml` |
| Archive | `IronPet-<version>.zip` | `IronPet-Desktop-<version>.zip` |
| `SUPublicEDKey` | the key of the `SPARKLE_PUBLIC_ED_KEY` variable | the same key, no key of its own |

No new key exists. `sign_mac.sh` writes the public key from `IRONPET_SPARKLE_PUBLIC_KEY` (the repository variable `SPARKLE_PUBLIC_ED_KEY`, read by the `desktop-mac-sign` job) into `Info.plist`, because the variable lives in the `release` environment and `release-mac-desktop.yml` has none. `package_mac.sh` copies `Sparkle.framework` from the SwiftPM artifacts without its XPC services, and `sign_mac.sh` signs `Autoupdate`, `Updater.app` and the framework from the inside out with the app's identity and the hardened runtime, before the server, the front and the app. With a Developer ID it also writes `IronPet-Desktop-<version>.zip` next to the DMG.

The `desktop-mac-appcast` job holds the existing `SPARKLE_ED_PRIVATE_KEY` secret in the `release` environment and no certificate or notary key. It runs `scripts/make_appcast.sh` with `--feed-name appcast-desktop.xml --archive-name 'IronPet-Desktop-@VERSION@.zip' --title 'IronPet Desktop'`, which refuses an archive with another name, so neither app's archive can enter the other's feed. Without the secret or without a Developer ID build the job prints a notice and writes no feed. `publish-desktop-mac` uploads the zip and `appcast-desktop.xml` together, and only to the draft: `releases/latest/download` resolves to a published release, so a draft reaches nobody. The Swift step "Sign the update and write appcast.xml" is not changed.

The Rust app starts `SPUStandardUpdaterController` from `desktop/app/src/updates/mac.rs`, which loads the framework from the bundle at run time. Its delegate never asks about checking, and refuses an item (`ironpet_shell_core::updates::judge`) whose archive name does not start with `IronPet-Desktop-`, whose build is not higher than the running one, or whose `ironpet:schemaVersion` is older than the bundled server's (`IronPetSchemaVersion` in `Info.plist`, the same rule as `UpdatePolicy.downgradeRefusal`). After an update replaces the bundle, the app's version check replaces a running server of the old version at the next start. The app's version and build come from `IRONPET_VERSION` and `IRONPET_BUILD` at build time (`build_mac.sh` sets them from its arguments; `ironpet --version` prints them, and `check_version.sh` compares that with the bundle's Info.plist, or with `IronPetHost.version` on Linux and Windows). Two release versions that differ, or the same one with different builds, replace a running server. A "dev" version on either side never does. Settings, General, Updates holds "Check for updates automatically" and "Download and install updates automatically" (`updates_off` and `updates_install_off` in `desktop-settings.json`), and the app menu has Check for Updates. A copy that does not run from a bundle, or has no `SUPublicEDKey`, shows why under Updates.

Tests: `scripts/test_make_appcast.sh` (both feeds, with a key made by `openssl genpkey -algorithm ed25519` in a temporary folder; Sparkle's `generate_keys` and the release key are never used), `desktop/release/macos/test_update_keys.sh` and `check_updates.sh` (feeds, bundle ids, keys, framework), `test_sign_mac.sh` (signing order, the zip) and the unit tests in `desktop/shell-core/src/updates.rs`. A real update on a Mac with a Developer ID is row 8 of `docs/release-checks/1289.md` and has not run.

On Windows and Linux the app installs nothing. At start and once a day a thread asks `https://api.github.com/repos/irtazahashmi/ironpet/releases/latest`, compares the tag with the app's `APP_VERSION` (`IRONPET_VERSION`, set to the release version by `release-windows.yml` and `release-linux.yml` while the app builds; a build without it is "dev" and never looks) and shows a notification and a row with the release page when the tag is higher. The switch is `updates_off`.

### Windows app

The Windows app (the `IronPetHost` executable and the `desktop/` shell) has its own workflow, `.github/workflows/windows.yml`. It installs the Swift 6.1 toolchain for Windows with `compnerd/gha-setup-swift`, builds `IronPetCore` and runs `IronPetCoreTests` on `windows-2022`. It runs when a file the Windows app builds changes: `Sources/IronPetHost/**`, `Tests/IronPetHostTests/**`, `desktop/**`, `.github/workflows/windows.yml`, and the shared code it compiles (`Sources/IronPetCore/**`, `Sources/IronPetKit/**`, `Sources/CSQLite/**`, `Tests/IronPetCoreTests/**`, `Package.swift`, `Package.resolved`, `Vendor/**`). Pushes to `feat/271-*` run it too. A change that touches only the Windows-only paths starts no Mac or iOS job in `ci.yml`, and `build` still reports success.

The desktop shell also has `.github/workflows/linux-desktop.yml`. It installs the system packages GPUI, cpal and whisper-rs need on `ubuntu-24.04`, then runs `cargo build -p ironpet-desktop --locked` and `cargo test --workspace --locked` in `desktop/`, with the cargo cache keyed on `desktop/Cargo.lock`. It runs when `desktop/**` or the workflow file changes, and it is a normal blocking job. It has not run on a real Linux desktop (KDE, GNOME, X11 or Wayland sessions).

The desktop app keeps its pairing token in the Keychain on macOS and in the Secret Service on Linux (`desktop/shell-core/src/secret.rs`). No test may reach either one by accident. `PairingStore::system` and `LocalStore::system` (the environment values of the connections on this computer, in the same store) are the only constructors that open the default keychain or the session bus, only app code calls them (`device_tools::service::global()` for the second), never a test, and tests use `PairingStore::with_store` and `LocalStore::with_store` with a `MemoryStore` or a throwaway keychain. `LocalStore::new` and `ToolService::new` keep the values in a plain file and never reach a system store. The Mac tests that use a real keychain make a file in a temp folder with a random password, turn the prompts off and delete it when they end. The GitHub Linux runner has no Secret Service, so the tests that need one are `#[ignore]` in `desktop/shell-core/tests/secret_service.rs`. Run them in an `ubuntu:24.04` container with the apt packages of `linux-desktop.yml` plus `dbus`, `gnome-keyring` and `python3-dbus`, with the commands in the file comment. `IRONPET_DESKTOP_KEYCHAIN` points a run of the app at another keychain file, and an `e2e-hooks` build on macOS refuses to start without it.

`ci.yml` takes its rules from `scripts/ci_changes.sh`, and `./scripts/test_ci_changes.sh` checks them on sample file lists (the `changes` job runs it). When you add a Windows-only path, add it to `is_windows_only` there and to both `paths` lists in `windows.yml`. A `desktop/` path goes in both `paths` lists of `linux-desktop.yml` too.

SwiftNIO 2.105's Windows poll selector has a bug that affects the host. It removes the poll entry of a closed socket at the next poll that returns events, and that cleanup deletes the registration of a new socket that reused the same handle number in between. The new connection then never gets its events, and later the event loop spins one core on the stale entry. A close followed by an accept or connect in one event loop tick triggers it, so a host with connection churn can hit it. It is open upstream as [swift-nio#3832](https://github.com/apple/swift-nio/issues/3832), with fixes proposed in [#3835](https://github.com/apple/swift-nio/pull/3835) and [#3706](https://github.com/apple/swift-nio/pull/3706). The host has no workaround and `Package.resolved` is not pinned to a fork. Update SwiftNIO once a release has a fix. The host tests wait one event loop round trip after closing a socket (`TestSocket.closeAndSettle`), which is how `testASocketRefusedByTheRateLimitIsAnsweredWith429` passes on Windows 11.

CSQLite gets SQLite from vcpkg, which the Windows runner image already has (`vcpkg install "sqlite3[fts5,json1]:x64-windows"`, because the capture index needs FTS5). The build passes the include folder with `-Xcc -I...` and the library folder with `-Xlinker -LIBPATH:...`, and the test run puts vcpkg's `bin` on `PATH` for `sqlite3.dll`. vcpkg was chosen over a vendored amalgamation because it adds no 9 MB source file to the repository and no C target to `Package.swift`. To build on your own Windows machine, install SQLite the same way and pass the same flags.

### End-to-end tests

`python3 scripts/e2e.py [scenario ...]` relaunches the installed app with `--test-mode` and drives it through test-only endpoints and the real windows. Most scenarios run real `cursor-agent` and Claude Code turns, so they use your agent quota and need both signed in, with both agents turned on under Settings → General. The `setup` and `settings` scenarios click through the native windows using accessibility, so your terminal needs Accessibility permission and you shouldn't type while they run. Scenarios that change `config.json` or the hook files restore your copies afterwards.

`IRONPET_ROOT=<made-up folder>/ironpet python3 scripts/switch_check.py` builds the Swift app, the server and the desktop app (through `buildslot`), starts them, and runs the switch from the Swift app to the desktop app with its server on a made-up data folder, a test keychain and a free port: it seeds the Swift app, closes it, lets the desktop app take over, and opens the Swift app again. It refuses the real `~/.ironpet`, a folder that is not empty and port 47380, deletes both folders when every step passes (unless `--keep`), keeps the folders and names the step when one fails, and writes `before.json` and `after.json` to the artefacts folder. `scripts/test_switch_check.py` tests its pure parts. The desktop app is built with the `e2e-hooks` feature, `IRONPET_SCHEMA` from `IronPetHost --schema-version` and `IRONPET_VERSION` from `VERSION`. With `IRONPET_E2E_TAKEOVER=1` its take-over screen presses its own buttons (answering that the old login item stays, so no old app is uninstalled), and the e2e script commands `quit` and `quit-and-stop` end the app the two ways. The Swift app's `POST /test/quit` closes it. The check never clicks, and it uses no Accessibility or screen automation.

Run the scenarios related to your change, and mention which ones you ran in the pull request. `mcp` and `sentry` only run when named, because they need a Langfuse or Sentry MCP signed in with `cursor-agent`.

## Guidelines

- **Safety first.** ironpet edits other tools' config files and starts agents that can change files. Changes to hooks, approvals, Auto mode or anything that writes outside `~/.ironpet` need tests and a note in SECURITY.md. New integrations that touch the network or credentials are off by default.
- **Settings** go in `Config` (`Support/Config.swift`) with a safe default, plus a control on a Settings page if most people would want to change them. Document new keys in `web/content/docs/configuration.md`, and the feature on its page in `web/content/docs/`.
- **Composio app catalogue.** `scripts/gen_composio_catalog.py` regenerates `Resources/composio/catalog.json` and `Composio/ComposioCatalogData.swift` from `https://docs.composio.dev/toolkits.md` (or a local copy, or the existing `catalog.json`, which applies a `picked.json` change with no network), and with `--icons` downloads the missing picked icons from `logos.composio.dev` into `Resources/app-icons/`. Only the script makes these requests. The app makes none at run time. The picked apps are in `Resources/composio/picked.json`; an app with `route: direct` and an https `url` connects to its own MCP server, and `python3 scripts/check_mcp_registration.py` checks that a server accepts IronPet's client registration and sign-in page before it gets that route, and the Windows and Linux app lists their icons in `desktop/app/src/app_icons.rs`.
- **Agent catalog and skills.** `scripts/gen_agent_catalog.py` regenerates the agent list in `Chat/ACP/AgentCatalogData.swift` from the ACP registry. To add a bundled agent skill, make `skills/<name>/SKILL.md` (frontmatter with `name`, the same as the folder, and `description`), then run `python3 scripts/gen_skills.py`, which compiles the skills into the app. A test fails if you forget.
- **Style.** Follow the code around your change. Keep functions small, comment the *why* rather than the *what*, and don't add dependencies without discussing it first.
- **Commits and PRs.** Keep each PR focused on one thing. Describe what changed, why, and how you tested it; include a screenshot for UI changes. CI picks jobs from the paths you touch: Mac build/test/bundle when `Sources/`, `Tests/`, `Package.swift`, adapters or related scripts change; iOS when `iOS/` or `IronPetKit` change; script syntax alone when only other files under `scripts/` change. Docs-only PRs (README, SPEC, SECURITY, …) skip those runners; the required `build` check still passes.

## Reporting bugs

Use the bug report template. Please leave tokens, chat contents and anything private out of issues. Report security problems privately (see [SECURITY.md](SECURITY.md)).

By contributing, you agree that your contributions are licensed under the [MIT License](LICENSE).
