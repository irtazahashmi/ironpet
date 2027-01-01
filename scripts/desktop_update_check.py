#!/usr/bin/env python3
"""Checks a real Sparkle update of IronPet Desktop before a release (#1348). Row 8 of docs/release-checks/1289.md.

  python3 -I scripts/desktop_update_check.py local   [--keep] [--artifacts DIR]
  python3 -I scripts/desktop_update_check.py compare OLD NEW          (each a .app or a .dmg)
  python3 -I scripts/desktop_update_check.py feed
  python3 -I scripts/desktop_update_check.py signed  --old OLD.dmg --new NEW.zip --key-file KEY     (only inside a VM)
  python3 -I scripts/desktop_update_check.py keygen  DIR

`local` builds two ad hoc copies of the desktop app (build N and N+1) under a test bundle id, serves a private feed on 127.0.0.1
with the newer archive signed by a throwaway key, and lets the old copy check, download and "Restart and update". Then it checks
that the server's data, the pairing and the Keychain items survived and that the new code satisfies the old one's designated
requirement. `compare` does the requirement check on two signed builds. `feed` reads the live Swift feed and fails when it lists a
desktop archive. `signed` is the same update on a Developer ID build, inside a VM. `keygen` makes the throwaway key.

It publishes nothing and never reads or uses the release key. It never touches /Applications, ~/.ironpet, the login keychain or
ports 47380 to 47382 (`refusal`). The pure parts are tested in scripts/test_desktop_update_check.py.
"""
import argparse
import base64
import json
import os
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
import xml.etree.ElementTree as ET

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # python3 -I leaves the script's folder off the path
import switch_check as sc  # noqa: E402  (diff, wait, free_port, Proc, expect, StepFailed, run_steps are reused)

REPO = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
BUNDLE_ID = "dev.ironpet.test1348"
APP_NAME = "IronPet Update Test"
REAL_BUNDLE_IDS = ("ai.ironpet.desktop", "dev.ironpet.app")
REAL_PORTS = (47380, 47381, 47382)
KEYCHAIN_SERVICE = "ironpet.desktop-pairing"  # the service of the pairing token (shell-core secret.rs)
SERVER_SERVICE = "ai.ironpet.server.test1348"  # the server's own item, renamed so it never meets the real one
MADE_UP_KEY = "made-up-key-1348"
UNKNOWN_KEY = "updateCheckUnknownKey"
LIVE_FEED = "https://github.com/irtazahashmi/ironpet/releases/latest/download/appcast.xml"
DESKTOP_ARCHIVE_PREFIX = "IronPet-Desktop-"
PROGRAMS = ("app", "server", "front")

# Fields of the snapshot that may differ after the update. Everything else is data and must be the same.
ALLOWED_DIFFERENCES = {
    "server.version": "the update installs a new version",
    "server.build": "the update installs a new build",
    "server.started_at": "each run of the server has its own start time",
    "chat_current.epoch": "the open chat gets a new epoch when the server restarts",
    "chat_current.seq": "the event counter of a running server starts at 0",
    "automations.automations.*.next_run": "an interval counts from the start of the process that runs it",
    "device.last_seen": "the app was seen again after the update",
    "devices.*.last_seen": "the app was seen again after the update",
}


class Refused(Exception):
    pass


# ---------------------------------------------------------------- pure parts

def refusal(bundle_id, ports, root=None, config_dir=None, keychain=None, install_dir=None, home=None):
    """Returns why the check must not start, or None. It never starts anything itself."""
    home = os.path.realpath(home or os.path.expanduser("~"))
    if bundle_id in REAL_BUNDLE_IDS:
        return f"bundle id {bundle_id} belongs to an installed app"
    if bundle_id != BUNDLE_ID and not bundle_id.startswith("dev.ironpet.test"):
        return f"bundle id {bundle_id} is not a test id (dev.ironpet.test...)"
    taken = [p for p in ports if p is not None and int(p) in REAL_PORTS]
    if taken:
        return f"port {taken[0]} belongs to the installed app"
    real = os.path.join(home, ".ironpet")
    for what, path in (("data folder", root), ("desktop config folder", config_dir)):
        if path is None:
            continue
        resolved = os.path.realpath(path)
        if resolved.lower() == real.lower() or resolved.lower().startswith(real.lower() + os.sep):
            return f"the {what} {resolved} is inside {real}"
    if keychain is not None:
        resolved = os.path.realpath(keychain)
        login = os.path.join(home, "Library", "Keychains")
        if resolved.startswith(login + os.sep) and os.path.basename(resolved).startswith("login"):
            return f"the keychain {resolved} is the login keychain"
        if not os.path.basename(resolved).endswith((".keychain-db", ".keychain")):
            return f"{resolved} is not a keychain file"
    if install_dir is not None:
        resolved = os.path.realpath(install_dir)
        if resolved == "/Applications" or resolved.startswith("/Applications/") or resolved.startswith(os.path.join(home, "Applications")):
            return f"the test copy would be installed in {resolved}, where the real apps live"
    return None


def inside_repo(path, repo=REPO):
    """True when `path` is the repository or a path in it, after resolving links."""
    resolved, root = os.path.realpath(path), os.path.realpath(repo)
    return resolved == root or resolved.startswith(root + os.sep)


def parse_feed(xml_text):
    """The enclosures of an appcast as (file name, url, version, build) tuples. Raises ValueError for text that is not XML."""
    try:
        root = ET.fromstring(xml_text)
    except ET.ParseError as e:
        raise ValueError(f"the feed is not XML: {e}")
    sparkle = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
    found = []
    for item in root.iter("item"):
        enclosure = item.find("enclosure")
        if enclosure is None:
            continue
        url = enclosure.get("url", "")
        version = item.findtext(f"{sparkle}shortVersionString") or item.findtext(f"{sparkle}version") or ""
        found.append((url.rsplit("/", 1)[-1], url, version, item.findtext(f"{sparkle}version") or ""))
    return found


def judge_feed(enclosures, swift_feed_url, desktop_feed_url):
    """Why the Swift feed is wrong for the desktop app, as a list of lines. Empty when it is fine."""
    problems = []
    if not enclosures:
        problems.append("the feed lists no enclosure, so there is nothing to compare")
    for name, url, _, _ in enclosures:
        if name.startswith(DESKTOP_ARCHIVE_PREFIX):
            problems.append(f"the Swift feed lists a desktop archive: {name} ({url})")
    if not swift_feed_url:
        problems.append("the Swift app's SUFeedURL could not be read from scripts/bundle.sh, so it cannot be compared")
    if not desktop_feed_url:
        problems.append("the desktop feed URL could not be read from names.sh, so it cannot be compared")
    if swift_feed_url and swift_feed_url == desktop_feed_url:
        problems.append(f"the Swift app's SUFeedURL equals the desktop feed URL {desktop_feed_url}")
    return problems


def swift_feed_url(bundle_sh_text):
    """SUFeedURL of the Info.plist template inside scripts/bundle.sh, or None."""
    match = re.search(r"<key>SUFeedURL</key>\s*<string>([^<]+)</string>", bundle_sh_text)
    return match.group(1).strip() if match else None


def desktop_feed_url(names_sh_text):
    """UPDATE_FEED_URL of names.sh with $UPDATE_FEED_NAME filled in, or None."""
    values = dict(re.findall(r'^([A-Z_]+)="([^"\n]*)"', names_sh_text, re.M))
    url = values.get("UPDATE_FEED_URL")
    if not url:
        return None
    return re.sub(r"\$\{?(\w+)\}?", lambda m: values.get(m.group(1), m.group(0)), url)


def requirement_of(codesign_r_output):
    """The designated requirement in the output of `codesign -d -r-`, or None."""
    for line in codesign_r_output.splitlines():
        line = line.strip()
        if line.startswith("# "):  # codesign prefixes a requirement it worked out itself (an ad hoc one) with "# "
            line = line[2:]
        if line.startswith("designated =>"):
            return line[len("designated =>"):].strip()
    return None


def identity_of(codesign_dv_output):
    """(identifier, team) from the output of `codesign -dv`. The team is None for an ad hoc signature, whose TeamIdentifier is 'not set'."""
    identifier = re.search(r"^Identifier=(.+)$", codesign_dv_output, re.M)
    team = re.search(r"^TeamIdentifier=(.+)$", codesign_dv_output, re.M)
    team_value = team.group(1).strip() if team else None
    return (identifier.group(1).strip() if identifier else None), (None if team_value in (None, "not set") else team_value)


def compare_row(name, old_path, new_path, run):
    """One program of the comparison. `run(argv)` returns (exit code, combined output); tests give it a stub of codesign.
    Returns {program, identifier, team, requirement, ok, detail}."""
    _, old_dv = run(["codesign", "-dv", old_path])
    _, old_r = run(["codesign", "-d", "-r-", old_path])
    identifier, team = identity_of(old_dv)
    requirement = requirement_of(old_r)
    row = {"program": name, "identifier": identifier, "team": team, "requirement": requirement, "ok": False, "detail": ""}
    if not requirement:
        row["detail"] = "the old build has no designated requirement"
        return row
    code, out = run(["codesign", "--verify", "-R=" + requirement, new_path])
    row["ok"] = code == 0
    row["detail"] = "the new build satisfies the old one's requirement" if code == 0 else (out.strip().splitlines() or ["codesign refused"])[-1]
    return row


def compare_builds(old_paths, new_paths, run):
    """`old_paths` and `new_paths` map app, server and front to a path. Returns (rows, all satisfied)."""
    rows = [compare_row(name, old_paths[name], new_paths[name], run) for name in PROGRAMS]
    return rows, all(r["ok"] for r in rows)


def format_rows(rows):
    lines = []
    for r in rows:
        lines.append(f"{'PASS' if r['ok'] else 'FAIL'} {r['program']}: identifier {r['identifier']}, team {r['team'] or 'none (ad hoc)'}, {r['detail']}")
    return "\n".join(lines)


def snapshot_diff(before, after):
    """The paths where two snapshots differ, leaving out the fields that change by design."""
    return sc.diff(before, after, ALLOWED_DIFFERENCES)


def ls_environment(root, config_dir, keychain, port, front_port, script, out, agents_dir=None):
    """The test environment the relaunched app gets from LaunchServices (LSEnvironment in its Info.plist)."""
    env = {
        "IRONPET_ROOT": root, "IRONPET_DESKTOP_CONFIG": config_dir,
        "IRONPET_DESKTOP_KEYCHAIN": keychain, "IRONPET_SERVER_KEYCHAIN": keychain, "IRONPET_SWIFT_KEYCHAIN": keychain,
        "IRONPET_SERVER_SERVICE": SERVER_SERVICE, "IRONPET_PORT": str(port), "IRONPET_FRONT_PORT": str(front_port),
        "IRONPET_E2E_SCRIPT": script, "IRONPET_E2E_OUT": out,
        # The first-start screen presses its own buttons, answering "do not stop the old login item" (e2e-hooks builds only).
        "IRONPET_E2E_TAKEOVER": "1",
    }
    if agents_dir:  # a folder with the stub agent as `cursor-agent`, so a chat turn is answered without credentials
        env["PATH"] = f"{agents_dir}:/usr/bin:/bin:/usr/sbin:/sbin"
    return env


def settings_seed():
    """desktop-settings.json of the made-up config folder: the answer to the first-start question "where does IronPet run", so the app
    starts the server that comes with it and no screen waits for a click."""
    return {"server_choice": "local"}


def phase_script(kind, flag_ready, flag_go, flag_done):
    """The e2e script of one phase. Phase 1 runs in the old app, phase 2 in the relaunched new app."""
    if kind == "before":
        return "\n".join([f"wait-file {flag_ready}", "check-updates", "wait-update-ready 180", "dump-updates", f"wait-file {flag_go}", "restart-to-update", ""])
    return "\n".join(["dump-updates", "wait 8", "dump", f"wait-file {flag_done}", "quit-and-stop", ""])


def loopback_pairing_code(host_log):
    """The code of the newest "pairing loopback ironpet://pair?u=...&c=CODE" line in host.log, or None. The server prints one at every
    start. The code works once for 300 seconds, and a code makes a phone token with no Allow click (docs/protocol.md, POST /v1/pair)."""
    codes = re.findall(r"pairing loopback \S*[?&]c=([\w-]+)", host_log)
    return codes[-1] if codes else None


def hypervisor_present(sysctl_output):
    """True when `sysctl -n kern.hv_vmm_present` printed 1."""
    return sysctl_output.strip() == "1"


def signed_plan(args, vm_output):
    """The steps `signed` runs, or raises Refused. Nothing has been touched when it raises."""
    if not hypervisor_present(vm_output):
        raise Refused("this is not a virtual machine (kern.hv_vmm_present is not 1); the signed check installs a real app and runs only in a VM")
    if not os.path.isfile(args.key_file):
        raise Refused(f"no key file at {args.key_file}")
    if inside_repo(args.key_file):
        raise Refused("the key file is inside the repository; keep the throwaway key outside it")
    for label, path, suffixes in (("--old", args.old, (".dmg",)), ("--new", args.new, (".zip",))):
        if not path.endswith(suffixes):
            raise Refused(f"{label} must be a {' or '.join(suffixes)} file, not {path}")
        if not os.path.isfile(path):
            raise Refused(f"{label}: no file at {path}")
    return ["install OLD", "set SUFeedURL", "serve NEW", "wait for Sparkle's check", "quit so Sparkle installs", "open again",
            "check version, server token and requirements"]


def sparkle_dirs(bundle_id, home):
    """The places Sparkle and the app keep state for a bundle id."""
    lib = os.path.join(home, "Library")
    return [os.path.join(lib, "Caches", bundle_id), os.path.join(lib, "Application Support", bundle_id),
            os.path.join(lib, "HTTPStorages", bundle_id), os.path.join(lib, "Preferences", bundle_id + ".plist")]


SPARKLE_STATE_KEYS = ("SULastCheckTime", "SUSkippedVersion")  # SUConstants.m: SULastCheckTimeKey, SUSkippedMinorVersionKey
FEED_WAIT = 120  # seconds Sparkle gets to read the feed before the script names the click
FEED_WAIT_AFTER_HINT = 300  # seconds it keeps waiting for the feed after that line
ARCHIVE_WAIT = 300
CLICK_HINT = ("Sparkle has not checked yet. In IronPet Desktop, open Settings > General and press Check now, "
              "then Install Update in Sparkle's window.")


def sparkle_reset_commands(bundle_id):
    """The `defaults delete` commands that make Sparkle 2 see no earlier check (a last check of distantPast), so the scheduled check
    fires at once. Only Sparkle's own keys are deleted, never the whole domain."""
    return [["defaults", "delete", bundle_id, key] for key in SPARKLE_STATE_KEYS]


def sparkle_keys(defaults_output):
    """The SU* lines of `defaults read <bundle id>` output."""
    return [line.strip() for line in defaults_output.splitlines() if line.strip().startswith("SU")]


def access_log_paths(log_text):
    """The request paths of the feed server's access log lines."""
    return re.findall(r'"GET (\S+) HTTP', log_text)


# ---------------------------------------------------------------- tools

def run_cmd(argv, **kw):
    p = subprocess.run(argv, capture_output=True, text=True, **kw)
    return p.returncode, (p.stdout or "") + (p.stderr or "")


def find_openssl():
    for candidate in ("openssl", "/opt/homebrew/bin/openssl", "/usr/local/bin/openssl"):
        exe = shutil.which(candidate)
        if exe and subprocess.run([exe, "genpkey", "-algorithm", "ed25519"], capture_output=True).returncode == 0:
            return exe
    return None


def make_keypair():
    """A new throwaway Ed25519 key as (private seed base64, public key base64), the way scripts/test_make_appcast.sh makes it."""
    openssl = find_openssl()
    if not openssl:
        raise Refused("no openssl with Ed25519 on this Mac (brew install openssl)")
    pem = subprocess.run([openssl, "genpkey", "-algorithm", "ed25519"], capture_output=True, check=True).stdout
    seed = subprocess.run([openssl, "pkey", "-outform", "DER"], input=pem, capture_output=True, check=True).stdout[-32:]
    public = subprocess.run([openssl, "pkey", "-pubout", "-outform", "DER"], input=pem, capture_output=True, check=True).stdout[-32:]
    return base64.b64encode(seed).decode(), base64.b64encode(public).decode()


def cmd_keygen(args):
    if inside_repo(args.dir):
        print(f"REFUSED {args.dir} is inside the repository; the private key must stay outside it", file=sys.stderr)
        return 2
    try:
        seed, public = make_keypair()
    except Refused as e:
        print(f"REFUSED {e}", file=sys.stderr)
        return 2
    os.makedirs(args.dir, exist_ok=True)
    path = os.path.join(args.dir, "update-test-key.private")
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError:
        print(f"REFUSED {path} exists; keygen does not overwrite a key. Use another folder.", file=sys.stderr)
        return 2
    with os.fdopen(fd, "w") as f:
        f.write(seed + "\n")
    print(f"private key: {path} (mode 0600; never commit it, never make it a GitHub secret)")
    print(f"update_test_key: {public}")
    return 0


# ---------------------------------------------------------------- compare

def mount_dmg(dmg, mountpoint):
    code, out = run_cmd(["hdiutil", "attach", dmg, "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mountpoint])
    if code != 0:
        raise Refused(f"could not mount {dmg}: {out.strip()}")


def programs_of(app):
    macos = os.path.join(app, "Contents", "MacOS")
    return {"app": app, "server": os.path.join(macos, "IronPetHost"), "front": os.path.join(macos, "ironpet-front")}


def cmd_compare(args):
    mounts, tmp = [], tempfile.mkdtemp(prefix="ironpet-compare-")
    try:
        apps = []
        for i, path in enumerate((args.old, args.new)):
            if path.rstrip("/").endswith(".app"):
                apps.append(path.rstrip("/"))
                continue
            if not path.endswith(".dmg"):
                print(f"REFUSED {path} is neither a .app nor a .dmg", file=sys.stderr)
                return 2
            mountpoint = os.path.join(tmp, f"mount{i}")
            os.makedirs(mountpoint)
            mount_dmg(path, mountpoint)
            mounts.append(mountpoint)
            found = [n for n in os.listdir(mountpoint) if n.endswith(".app")]
            if not found:
                print(f"REFUSED {path} holds no .app", file=sys.stderr)
                return 2
            apps.append(os.path.join(mountpoint, found[0]))
        rows, ok = compare_builds(programs_of(apps[0]), programs_of(apps[1]), run_cmd)
        print(format_rows(rows))
        print("PASS the new build satisfies the old build's designated requirement" if ok else "FAIL the new build does not satisfy the old build's designated requirement")
        return 0 if ok else 1
    except Refused as e:
        print(f"REFUSED {e}", file=sys.stderr)
        return 2
    finally:
        for mountpoint in mounts:
            run_cmd(["hdiutil", "detach", mountpoint, "-quiet"])
        shutil.rmtree(tmp, ignore_errors=True)


# ---------------------------------------------------------------- feed

def cmd_feed(args):
    try:
        with urllib.request.urlopen(args.url, timeout=30) as r:  # follows redirects
            text = r.read().decode("utf-8")
    except Exception as e:  # network or HTTP errors: the feed could not be read, which is a failure
        print(f"FAIL cannot read {args.url}: {e}")
        return 1
    try:
        enclosures = parse_feed(text)
    except ValueError as e:
        print(f"FAIL {e}")
        return 1
    for name, url, version, build in enclosures:
        print(f"enclosure {name} (version {version}, build {build}) {url}")
    swift = swift_feed_url(open(os.path.join(REPO, "scripts", "bundle.sh")).read())
    desktop = desktop_feed_url(open(os.path.join(REPO, "desktop", "release", "macos", "names.sh")).read())
    print(f"Swift SUFeedURL: {swift}\ndesktop feed:    {desktop}")
    problems = judge_feed(enclosures, swift, desktop)
    for p in problems:
        print(f"FAIL {p}")
    if not problems:
        print(f"PASS {len(enclosures)} enclosure(s), none named {DESKTOP_ARCHIVE_PREFIX}*, and the two feed URLs differ")
    return 1 if problems else 0


# ---------------------------------------------------------------- signed (inside a VM)

def cmd_signed(args):
    code, out = run_cmd(["sysctl", "-n", "kern.hv_vmm_present"])
    try:
        steps = signed_plan(args, out if code == 0 else "")
    except Refused as e:
        print(f"REFUSED {e}", file=sys.stderr)
        return 2
    return Signed(args, steps).run()


class Signed:
    """The update of a Developer ID build, inside a VM, with the real bundle id. Installs OLD in a temp folder, sets the feed in the
    app's defaults, serves NEW from 127.0.0.1, waits for Sparkle's check, quits so Sparkle installs on quit, opens the app again and
    compares the version, the server token and the requirement."""

    def __init__(self, args, steps):
        self.args, self.steps = args, steps
        self.tmp = tempfile.mkdtemp(prefix="ironpet-signed-")
        self.bundle = os.path.join(self.tmp, "Applications", "IronPet Desktop.app")
        self.real_id = "ai.ironpet.desktop"
        self.httpd = None

    def run(self):
        print("steps: " + "; ".join(self.steps))
        steps = [("1 install OLD", self.install_old), ("2 serve NEW", self.serve_new), ("3 old app opens and checks", self.first_run),
                 ("4 quit installs the update", self.quit_and_install), ("5 new app opens", self.second_run), ("6 requirement", self.requirements)]
        try:
            code, _, failed = sc.run_steps(steps)
        finally:
            run_cmd(["osascript", "-e", f'tell application id "{self.real_id}" to quit'])
            run_cmd(["defaults", "delete", self.real_id, "SUFeedURL"])
            for argv in sparkle_reset_commands(self.real_id):
                run_cmd(argv)
            if self.httpd:
                self.httpd.shutdown()
            shutil.rmtree(self.tmp, ignore_errors=True)
        return code

    def install_old(self):
        mount = os.path.join(self.tmp, "mount")
        os.makedirs(mount)
        mount_dmg(self.args.old, mount)
        try:
            os.makedirs(os.path.dirname(self.bundle))
            run_cmd(["ditto", os.path.join(mount, "IronPet Desktop.app"), self.bundle])
        finally:
            run_cmd(["hdiutil", "detach", mount, "-quiet"])
        self.old_version = plist_value(self.bundle, "CFBundleVersion")
        self.old_programs = programs_of(self.bundle)
        keep = os.path.join(self.tmp, "old-copy")
        run_cmd(["ditto", self.bundle, keep])
        self.old_copy = programs_of(keep)

    def serve_new(self):
        feed = os.path.join(self.tmp, "feed")
        os.makedirs(feed)
        shutil.copy(self.args.new, feed)
        self.port = sc.free_port()
        write_feed(feed, os.path.join(feed, os.path.basename(self.args.new)), self.args.key_file, f"http://127.0.0.1:{self.port}")
        self.httpd = serve(feed, self.port, os.path.join(self.tmp, "access.log"))
        run_cmd(["defaults", "write", self.real_id, "SUFeedURL", f"http://127.0.0.1:{self.port}/appcast-desktop.xml"])
        # An account that opened the old build before has a recent SULastCheckTime, and Sparkle then waits out its 24 hour interval.
        for argv in sparkle_reset_commands(self.real_id):
            run_cmd(argv)  # a key that is not set makes `defaults delete` fail, which is fine

    def first_run(self):
        # A new account asks "where does IronPet run" before it starts the server. The answer is written first, as the made-up config
        # of `local` does.
        settings = os.path.expanduser("~/Library/Application Support/ai.ironpet.desktop/desktop-settings.json")
        if not os.path.exists(settings):
            os.makedirs(os.path.dirname(settings), exist_ok=True)
            json.dump(settings_seed(), open(settings, "w"))
        host_log = os.path.expanduser("~/.ironpet/host.log")
        old_size = os.path.getsize(host_log) if os.path.exists(host_log) else 0  # host.log is appended to: only this start's code counts
        run_cmd(["open", "-a", self.bundle])

        def new_code():
            return os.path.exists(host_log) and loopback_pairing_code(open(host_log).read()[old_size:])
        sc.expect(sc.wait(new_code, 120), "the server printed no pairing code")
        self.token = self.pair_made_up_device()
        log = os.path.join(self.tmp, "access.log")
        self.wait_for_sparkle(log)

    def wait_for_sparkle(self, log):
        def read_feed():
            return "/appcast-desktop.xml" in open(log).read()
        read = sc.wait(read_feed, FEED_WAIT)
        if not read:
            print(CLICK_HINT)
            _, state = run_cmd(["defaults", "read", self.real_id])
            print("Sparkle's state in ai.ironpet.desktop's defaults:\n  " + "\n  ".join(sparkle_keys(state) or ["(no SU keys)"]))
            read = sc.wait(read_feed, FEED_WAIT_AFTER_HINT)
        sc.expect(read, "Sparkle did not read the feed")
        sc.expect(sc.wait(lambda: any(p.endswith(".zip") for p in access_log_paths(open(log).read())), ARCHIVE_WAIT),
                  "Sparkle did not download the archive")

    def quit_and_install(self):
        run_cmd(["osascript", "-e", f'tell application id "{self.real_id}" to quit'])
        sc.expect(sc.wait(lambda: plist_value(self.bundle, "CFBundleVersion") != self.old_version, 180), "the bundle did not change after quit")

    def second_run(self):
        run_cmd(["open", "-a", self.bundle])
        sc.expect(plist_value(self.bundle, "CFBundleVersion") != self.old_version, "the build number did not change")
        # The server answers with the token the made-up device got before the update. (~/.ironpet/token is the token of the agent
        # listener, not of the remote API, so it gets 401 from /v1/suggestions.)
        req = urllib.request.Request("http://127.0.0.1:47380/v1/suggestions", headers={"Authorization": f"Bearer {self.token}"})

        def answers():
            try:
                return urllib.request.urlopen(req, timeout=5).status == 200
            except OSError:
                return False
        sc.expect(sc.wait(answers, 120), "the server does not answer the token from before the update")

    def pair_made_up_device(self):
        """Pairs a made-up device with the "ask" flow. A first start runs the server with --auto-allow, so the ask is allowed at once.
        The loopback code in host.log cannot be used: the app pairs itself with it while it starts, and a code works once."""
        import hashlib
        import secrets
        base = "http://127.0.0.1:47380"
        nonce = secrets.token_hex(16)
        status, ask = sc.http("POST", base, "/v1/pair/ask", {"device_name": "Update check device", "nonce_commit": hashlib.sha256(nonce.encode()).hexdigest()})
        sc.expect(status == 202, f"the pairing request answered {status}: {ask}")
        headers = {"X-Pairing-Secret": ask["secret"]}
        status, answer = sc.http("POST", base, f"/v1/pair/{ask['pairing_id']}/reveal", {"nonce": nonce}, headers=headers)
        sc.expect(status == 200, f"the nonce reveal answered {status}: {answer}")
        poll = {}
        for _ in range(30):
            _, poll = sc.http("GET", base, f"/v1/pair/{ask['pairing_id']}", headers=headers)
            if poll.get("status") != "pending":
                break
            time.sleep(1)
        sc.expect(poll.get("status") == "allowed" and poll.get("token"), f"the made-up device was not allowed: {poll.get('status')}")
        return poll["token"]

    def requirements(self):
        rows, ok = compare_builds(self.old_copy, programs_of(self.bundle), run_cmd)
        print(format_rows(rows))
        sc.expect(ok, "the new build does not satisfy the old one's requirement")


def plist_value(app, key):
    with open(os.path.join(app, "Contents", "Info.plist"), "rb") as f:
        return str(plistlib.load(f).get(key, ""))


# ---------------------------------------------------------------- feed server and signing

def write_feed(folder, archive, key_file, url_base):
    """scripts/make_appcast.sh with the throwaway key in its environment only, so the feed is signed for the test app."""
    seed = open(key_file).read().strip()
    env = {**os.environ, "SPARKLE_ED_PRIVATE_KEY": seed}
    out = subprocess.run([os.path.join(REPO, "scripts", "make_appcast.sh"), archive, "--feed-name", "appcast-desktop.xml",
                          "--archive-name", "IronPet-Desktop-@VERSION@.zip", "--title", "IronPet Update Test", "--url-base", url_base,
                          "--out", os.path.join(folder, "appcast-desktop.xml")], env=env, capture_output=True, text=True)
    if out.returncode != 0:
        raise sc.StepFailed(f"make_appcast.sh failed: {out.stderr.strip() or out.stdout.strip()}")


def serve(folder, port, log_path):
    """A static server on 127.0.0.1 with an access log, in a thread. Returns the server (`shutdown()` stops it)."""
    import functools
    import http.server

    log = open(log_path, "a", buffering=1)

    class Handler(http.server.SimpleHTTPRequestHandler):
        def log_message(self, fmt, *a):
            log.write('%s - "%s" %s\n' % (self.client_address[0], self.requestline, a[1] if len(a) > 1 else ""))

    server = http.server.ThreadingHTTPServer(("127.0.0.1", port), functools.partial(Handler, directory=folder))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


# ---------------------------------------------------------------- local

class Local:
    def __init__(self, args):
        self.args = args
        self.tmp = os.path.realpath(tempfile.mkdtemp(prefix="ironpet-update-1348-"))
        self.root = os.path.join(self.tmp, "data", "ironpet")
        self.config = os.path.join(self.tmp, "desktop-config")
        self.keychain = os.path.join(self.tmp, "test.keychain-db")
        self.installed = os.path.join(self.tmp, "Applications")
        self.feed = os.path.join(self.tmp, "feed")
        self.out = os.path.join(self.tmp, "e2e-out")
        self.agents = os.path.join(self.tmp, "agents")
        self.art = os.path.realpath(args.artifacts) if args.artifacts else os.path.join(self.tmp, "artifacts")
        for d in (self.config, self.installed, self.feed, self.out, self.art, os.path.dirname(self.root)):
            os.makedirs(d, exist_ok=True)
        self.port, self.front_port = sc.free_port(), sc.free_port()
        self.http_port = sc.free_port()
        self.home = os.path.expanduser("~")
        self.bundle = os.path.join(self.installed, f"{APP_NAME}.app")
        self.procs = []
        self.httpd = None
        self.phone_token = None
        self.version = open(os.path.join(REPO, "VERSION")).read().strip()
        self.versions = (f"{self.version}-check.1", f"{self.version}-check.2")
        self.builds = (900001, 900002)
        self.ready_flag, self.go_flag, self.done_flag = (os.path.join(self.tmp, n) for n in ("ready", "go", "done"))
        self.script = os.path.join(self.tmp, "update.e2e")
        self.lsregistered = []

    # --- helpers
    def log(self, text):
        with open(os.path.join(self.art, "run.log"), "a") as f:
            f.write(text + "\n")

    def sh(self, argv, **kw):
        code, out = run_cmd(argv, **kw)
        self.log(f"$ {' '.join(argv)}\n{out}")
        return code, out

    def must(self, argv, **kw):
        code, out = self.sh(argv, **kw)
        sc.expect(code == 0, f"{' '.join(argv[:3])} failed: {out.strip()[-300:]}")
        return out

    def api(self, method, path, body=None, token=None):
        for _ in range(12):
            status, answer = sc.http(method, f"http://127.0.0.1:{self.port}", path, body, token=token or self.phone_token)
            if not (isinstance(answer, dict) and isinstance(answer.get("error"), dict) and answer["error"].get("code") == "rate_limited"):
                return status, answer
            time.sleep(2)
        return status, answer

    def pair_test_phone(self):
        """Pairs a made-up device with the server's "ask" flow (the server runs with --auto-allow), so the check holds a token of its
        own. The app's own token stays in the throwaway keychain, which this script never reads."""
        import hashlib
        import secrets
        base = f"http://127.0.0.1:{self.port}"
        nonce = secrets.token_hex(16)
        status, ask = sc.http("POST", base, "/v1/pair/ask", {"device_name": "Update check device", "nonce_commit": hashlib.sha256(nonce.encode()).hexdigest()})
        sc.expect(status == 202, f"the pairing request answered {status}: {ask}")
        headers = {"X-Pairing-Secret": ask["secret"]}
        status, answer = sc.http("POST", base, f"/v1/pair/{ask['pairing_id']}/reveal", {"nonce": nonce}, headers=headers)
        sc.expect(status == 200, f"the nonce reveal answered {status}: {answer}")
        poll = {}
        for _ in range(30):
            _, poll = sc.http("GET", base, f"/v1/pair/{ask['pairing_id']}", headers=headers)
            if poll.get("status") != "pending":
                break
            time.sleep(1)
        sc.expect(poll.get("status") == "allowed" and poll.get("token"), f"the check's device was not allowed: {poll.get('status')}")
        return poll["token"]

    def unlock_in_login_session(self):
        """Unlocks the throwaway keychain in the user's GUI session too. An app that LaunchServices starts (Sparkle's relaunch) lives
        there, and a keychain unlocked from this shell is still locked for it, so its reads would fail. A tiny app does it, because
        `open` starts it in that session. It touches no other keychain."""
        app = os.path.join(self.tmp, "unlock.app")
        macos = os.path.join(app, "Contents", "MacOS")
        os.makedirs(macos)
        marker = os.path.join(self.tmp, "unlocked")
        with open(os.path.join(macos, "unlock"), "w") as f:
            f.write(f'#!/bin/bash\n/usr/bin/security unlock-keychain -p "" "$1" && touch "{marker}"\n')
        os.chmod(os.path.join(macos, "unlock"), 0o755)
        with open(os.path.join(app, "Contents", "Info.plist"), "wb") as f:
            plistlib.dump({"CFBundleExecutable": "unlock", "CFBundleIdentifier": "dev.ironpet.test1348.unlock", "CFBundleName": "unlock",
                           "CFBundlePackageType": "APPL", "LSUIElement": True}, f)
        self.must(["codesign", "--force", "--sign", "-", app])
        self.sh(["open", "-n", "-a", app, "--args", self.keychain])
        sc.expect(sc.wait(lambda: os.path.exists(marker), 30), "the keychain could not be unlocked for apps that LaunchServices starts")

    def grant_desktop_scope(self):
        """The saved-keys routes answer only a desktop app (Full control). The check's device is made one in the throwaway database, the
        way the app's own device is, because Settings, Devices needs a click and the app's token is not readable here."""
        import sqlite3
        db = sqlite3.connect(os.path.join(self.root, "ironpet.db"), timeout=20)
        try:
            db.execute("UPDATE remote_devices SET kind='windows', scopes='desktop' WHERE name='Update check device'")
            db.commit()
        finally:
            db.close()

    def sh_quiet(self, argv):
        p = subprocess.run(argv, capture_output=True, text=True)
        return p.stdout.strip() if p.returncode == 0 else ""

    def app_pids(self):
        """PIDs of processes started from the test bundle, found by its path inside the temp folder."""
        out = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout
        found = []
        for line in out.splitlines():
            parts = line.split(None, 1)
            if len(parts) == 2 and parts[0] != str(os.getpid()) and parts[1].startswith(self.installed + os.sep):
                found.append(int(parts[0]))
        return found

    # --- steps
    def build(self):
        swift = ["buildslot", "--", "swift", "build", "--product", "IronPetHost"]
        self.must(swift, cwd=REPO)
        self.must(["buildslot", "--", "swift", "build", "--product", "IronPetStubAgent"], cwd=REPO)
        os.makedirs(self.agents, exist_ok=True)
        shutil.copy(os.path.join(REPO, ".build", "debug", "IronPetStubAgent"), os.path.join(self.agents, "cursor-agent"))
        host = os.path.join(REPO, ".build", "debug", "IronPetHost")
        schema = self.must([host, "--schema-version"]).strip()
        sc.expect(schema.isdigit() and int(schema) > 0, f"IronPetHost --schema-version printed {schema!r}")
        self.schema = schema
        self.seed, self.public = make_keypair()
        self.key_file = os.path.join(self.tmp, "update-test-key.private")
        fd = os.open(self.key_file, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(self.seed + "\n")
        self.bundles = []
        for i in range(2):
            env = {**os.environ, "IRONPET_VERSION": self.versions[i], "IRONPET_BUILD": str(self.builds[i]), "IRONPET_SCHEMA": schema}
            self.must(["buildslot", "--", "cargo", "build", "--manifest-path", os.path.join(REPO, "desktop", "Cargo.toml"), "--features", "e2e-hooks",
                       "-p", "ironpet-desktop", "-p", "ironpet-front"], env=env, cwd=REPO)
            binaries = os.path.join(self.tmp, f"bin{i + 1}")
            os.makedirs(binaries)
            for name in ("ironpet", "ironpet-front"):
                shutil.copy(os.path.join(REPO, "desktop", "target", "debug", name), binaries)
            shutil.copy(host, os.path.join(binaries, "IronPetHost"))
            self.bundles.append(self.package(i, binaries, env))
        return f"schema {schema}, builds {self.builds}, versions {self.versions}"

    def package(self, i, binaries, env):
        out = os.path.join(self.tmp, f"bundle{i + 1}")
        os.makedirs(out)
        acp, pets = os.path.join(self.tmp, "acp"), os.path.join(self.tmp, "pets")
        if not os.path.isdir(acp):
            os.makedirs(acp)
            os.makedirs(pets)
            for a in ("claude", "codex", "pi"):
                open(os.path.join(acp, f"{a}.mjs"), "w").write("export default 1\n")
            for p in ("ghost", "mochi", "hamster", "panda", "bunny", "cat"):
                open(os.path.join(pets, f"{p}.png"), "wb").write(b"\x89PNG\r\n\x1a\nmade-up")
        penv = {**env, "ACP_DIR": acp, "PETS_DIR": pets, "IRONPET_SPARKLE_PUBLIC_KEY": self.public}
        self.must([os.path.join(REPO, "desktop", "release", "macos", "package_mac.sh"), os.path.join(binaries, "ironpet"),
                   os.path.join(binaries, "IronPetHost"), os.path.join(binaries, "ironpet-front"), self.versions[i], str(self.builds[i]), out], env=penv)
        app = os.path.join(out, "IronPet Desktop.app")
        plist_path = os.path.join(app, "Contents", "Info.plist")
        with open(plist_path, "rb") as f:
            plist = plistlib.load(f)
        plist["CFBundleIdentifier"] = BUNDLE_ID
        plist["CFBundleName"] = APP_NAME
        plist["CFBundleDisplayName"] = APP_NAME
        plist["LSEnvironment"] = ls_environment(self.root, self.config, self.keychain, self.port, self.front_port, self.script, self.out, self.agents)
        with open(plist_path, "wb") as f:
            plistlib.dump(plist, f)
        self.resign(app)
        renamed = os.path.join(out, f"{APP_NAME}.app")
        os.rename(app, renamed)
        self.must(["codesign", "--verify", "--strict", "--deep", renamed])
        return renamed

    def resign(self, app):
        """Inside out, as package_mac.sh does, with the nested identifiers and the identifier-only requirement. Never --deep to sign."""
        b = os.path.join(app, "Contents", "Frameworks", "Sparkle.framework", "Versions", "B")
        for nested in (os.path.join(b, "Autoupdate"), os.path.join(b, "Updater.app"), os.path.join(app, "Contents", "Frameworks", "Sparkle.framework")):
            self.must(["codesign", "--force", "--sign", "-", nested])
        for name, ident in (("IronPetHost", "ai.ironpet.desktop.server"), ("ironpet-front", "ai.ironpet.desktop.front")):
            self.must(["codesign", "--force", "--sign", "-", "--identifier", ident, f"-r=designated => identifier \"{ident}\"",
                       os.path.join(app, "Contents", "MacOS", name)])
        # An explicit requirement: the identifier alone, so the new build satisfies it although its code hash differs.
        self.must(["codesign", "--force", "--sign", "-", f"-r=designated => identifier \"{BUNDLE_ID}\"", app])

    def prepare(self):
        sc.expect(refusal(BUNDLE_ID, [self.port, self.front_port], self.root, self.config, self.keychain, self.installed, self.home) is None,
                  "the check refused its own setup")
        self.must(["security", "create-keychain", "-p", "", self.keychain])
        self.must(["security", "set-keychain-settings", self.keychain])
        self.must(["security", "unlock-keychain", "-p", "", self.keychain])
        self.unlock_in_login_session()
        with open(os.path.join(self.config, "desktop-settings.json"), "w") as f:
            json.dump(settings_seed(), f)
        zip_path = os.path.join(self.feed, f"IronPet-Desktop-{self.versions[1]}.zip")
        self.must(["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", self.bundles[1], zip_path])
        write_feed(self.feed, zip_path, self.key_file, f"http://127.0.0.1:{self.http_port}")
        self.log_path = os.path.join(self.art, "access.log")
        open(self.log_path, "w").close()
        self.httpd = serve(self.feed, self.http_port, self.log_path)
        self.clean_state()
        self.must(["defaults", "write", BUNDLE_ID, "SUFeedURL", f"http://127.0.0.1:{self.http_port}/appcast-desktop.xml"])
        self.must(["ditto", self.bundles[0], self.bundle])
        self.sh([LSREGISTER, "-f", self.bundle])
        self.lsregistered.append(self.bundle)
        open(self.script, "w").write(phase_script("before", self.ready_flag, self.go_flag, self.done_flag))
        return f"feed on 127.0.0.1:{self.http_port}, app on {self.port}"

    def clean_state(self):
        self.sh(["defaults", "delete", BUNDLE_ID])
        for path in sparkle_dirs(BUNDLE_ID, self.home):
            if os.path.isdir(path):
                shutil.rmtree(path, ignore_errors=True)
            elif os.path.exists(path):
                os.remove(path)

    def first_run(self):
        # The first start runs the executable itself, with the same environment the relaunched app gets from LSEnvironment. Started
        # by `open`, a first start left its pairing to a window that never drew here, so nothing was paired. The relaunch after the
        # update goes through LaunchServices, as Sparkle does it, and needs no window because the pairing exists by then.
        env = {**os.environ, **ls_environment(self.root, self.config, self.keychain, self.port, self.front_port, self.script, self.out, self.agents)}
        log = open(os.path.join(self.art, "app-old.log"), "w")
        self.procs.append(sc.Proc.__new__(sc.Proc))
        proc = self.procs[-1]
        proc.name, proc.log = "old-app", log
        proc.p = subprocess.Popen([os.path.join(self.bundle, "Contents", "MacOS", "ironpet")], env=env, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        sc.expect(sc.wait(lambda: self.app_pids(), 30), "the old app did not start")
        sc.expect(sc.wait(lambda: os.path.exists(os.path.join(self.config, "desktop-pairing.json")), 150), "the old app wrote no pairing")
        sc.expect(sc.wait(lambda: os.path.exists(os.path.join(self.root, "host.log")), 60), "the server wrote no host.log")
        self.phone_token = self.pair_test_phone()
        self.grant_desktop_scope()
        sc.expect(self.api("GET", "/v1/suggestions")[0] == 200, "the server does not answer the check's token")
        self.seed_data()
        self.before = self.snapshot()
        sc.expect(self.before["chat_threads"].get("threads"), "no chat thread was seeded")
        sc.expect(any(a.get("id") == "stretch" for a in self.before["automations"].get("automations", [])), "the made-up automation is missing")
        sc.expect("Made-up key" in self.before["api_key_titles"], "the saved key is not listed")
        json.dump(self.before, open(os.path.join(self.art, "before.json"), "w"), indent=2, sort_keys=True)
        self.pairing_before = open(os.path.join(self.config, "desktop-pairing.json")).read()
        open(self.ready_flag, "w").close()
        sc.expect(sc.wait(lambda: os.path.exists(os.path.join(self.out, "updates.json")), 240), "no updates.json: Sparkle did not report a ready update")
        updates = json.load(open(os.path.join(self.out, "updates.json")))
        json.dump(updates, open(os.path.join(self.art, "updates-before.json"), "w"), indent=2)
        sc.expect(updates.get("ready") == self.versions[1], f"Sparkle's ready update is {updates.get('ready')!r}, want {self.versions[1]}")
        paths = access_log_paths(open(self.log_path).read())
        sc.expect(any(p.endswith("appcast-desktop.xml") for p in paths), f"the access log has no feed request: {paths}")
        sc.expect(any(p.endswith(".zip") for p in paths), f"the access log has no archive request: {paths}")
        return f"ready {updates['ready']}, requests {paths}"

    def seed_data(self):
        text = "made-up chat message for the update check"
        self.api("POST", "/v1/chat/new", {})
        self.api("POST", "/v1/chat/current/messages", {"text": text})
        sc.wait(lambda: any(i.get("kind") == "assistant" for i in self.api("GET", "/v1/chat/current")[1].get("items", [])), 30)
        self.api("POST", "/v1/chat/new", {})
        definition = {"id": "stretch", "name": "Stretch", "trigger": {"type": "interval", "minutes": 60, "clock": "wall"},
                      "action": {"type": "bubble", "title": "Stretch", "body": "Stretch time"}}
        sc.expect(self.api("POST", "/v1/automations", definition)[0] == 201, "the made-up automation was refused")
        status, _ = self.api("POST", "/v1/api-keys", {"title": "Made-up key", "value": MADE_UP_KEY})
        sc.expect(status == 200, f"saving the made-up key answered {status}")
        config_path = os.path.join(self.root, "config.json")
        config = json.load(open(config_path)) if os.path.exists(config_path) else {}
        config[UNKNOWN_KEY] = {"keep": True}
        json.dump(config, open(config_path, "w"))

    def snapshot(self):
        get = lambda path: self.api("GET", path)[1]
        keys = get("/v1/api-keys")
        return {
            "chat_threads": get("/v1/chat/threads"),
            "automations": get("/v1/automations"),
            "api_keys": keys,
            "api_key_titles": sorted(k.get("title", "") for k in (keys.get("keys") or []) if isinstance(k, dict)) if isinstance(keys, dict) else [],
            "config_keys": sc.key_names(json.load(open(os.path.join(self.root, "config.json")))),
            "pairing_file": sc_sha(open(os.path.join(self.config, "desktop-pairing.json")).read()),
            "keychain": {"pairing_token": "present" if self.sh_quiet(["security", "find-generic-password", "-s", KEYCHAIN_SERVICE, self.keychain]) else "missing"},
        }

    def update(self):
        # Phase 2 over the same file: the driver parses the script at its start, so the running app is not affected.
        open(self.script, "w").write(phase_script("after", self.ready_flag, self.go_flag, self.done_flag))
        os.remove(os.path.join(self.out, "updates.json"))
        open(self.go_flag, "w").close()
        sc.expect(sc.wait(lambda: plist_value(self.bundle, "CFBundleVersion") == str(self.builds[1]), 180), "the bundle's CFBundleVersion did not change")
        sc.expect(sc.wait(lambda: os.path.exists(os.path.join(self.out, "updates.json")), 180), "the relaunched app wrote no updates.json: it did not start with the test environment")
        after = json.load(open(os.path.join(self.out, "updates.json")))
        json.dump(after, open(os.path.join(self.art, "updates-after.json"), "w"), indent=2)
        sc.expect(after.get("version") == self.versions[1], f"the relaunched app reports {after.get('version')!r}, want {self.versions[1]}")
        return f"CFBundleVersion {self.builds[1]}, app reports {after['version']}"

    def check_data(self):
        sc.expect(sc.wait(lambda: self.api("GET", "/v1/suggestions")[0] == 200, 120), "the server does not answer the token from before the update")
        self.after = self.snapshot()
        json.dump(self.after, open(os.path.join(self.art, "after.json"), "w"), indent=2, sort_keys=True)
        changed = snapshot_diff(self.before, self.after)
        sc.expect(not changed, f"after.json differs from before.json at {changed[:8]}")
        sc.expect(UNKNOWN_KEY in json.load(open(os.path.join(self.root, "config.json"))), "the unknown config key is gone")
        # The relaunched app's own view (e2e `dump`): it read its pairing and token from the keychain with prompts off, and the server
        # answered its calls.
        dump_path = os.path.join(self.out, "dump.json")
        sc.expect(sc.wait(lambda: os.path.exists(dump_path), 60), "the relaunched app wrote no dump.json")
        dump = json.load(open(dump_path))
        shutil.copy(dump_path, os.path.join(self.art, "dump-after.json"))
        sc.expect(dump.get("pairing") is not None and not dump.get("connection_notice"), f"the relaunched app is not paired: {dump.get('connection_notice')}")
        sc.expect(all(v is not None for v in (dump.get("lists") or {}).values()) and dump.get("lists"), "the relaunched app could not read its lists from the server")
        sc.expect(open(os.path.join(self.config, "desktop-pairing.json")).read() == self.pairing_before, "desktop-pairing.json changed")

    def requirements(self):
        rows, ok = compare_builds(programs_of(self.bundles[0]), programs_of(self.bundle), run_cmd)
        self.rows = rows
        text = format_rows(rows)
        self.log(text)
        sc.expect(ok, "the new build does not satisfy the old one's requirement:\n" + text)
        return "app, server and front satisfy the old requirement"

    def stop_everything(self):
        open(self.done_flag, "w").close()
        sc.wait(lambda: not self.app_pids(), 30)
        for sig in (signal.SIGTERM, signal.SIGKILL):  # the relaunched test app and what it started, found by the bundle path in the temp folder
            for pid in self.app_pids():
                try:
                    os.kill(pid, sig)
                except OSError:
                    pass
            sc.wait(lambda: not self.app_pids(), 10)

    def cleanup(self):
        self.stop_everything()
        for proc in self.procs:
            proc.stop()
        if self.httpd:
            self.httpd.shutdown()
        self.sh(["security", "delete-keychain", self.keychain])
        self.clean_state()
        for path in self.lsregistered:
            self.sh([LSREGISTER, "-u", path])

    def run(self):
        steps = [("1 build two copies", self.build), ("2 prepare the feed and the old copy", self.prepare),
                 ("3 old app checks, downloads, is ready", self.first_run), ("4 restart and update", self.update),
                 ("5 data, token and pairing survive", self.check_data), ("6 requirements", self.requirements)]
        code, failed = 1, None
        try:
            code, passed, failed = sc.run_steps(steps, report=self.report)
        except KeyboardInterrupt:
            self.report("FAIL interrupted")
        finally:  # also on Ctrl-C
            self.cleanup()
        json.dump({"exit": code, "failed_step": failed, "versions": self.versions, "builds": self.builds, "requirements": getattr(self, "rows", None)},
                  open(os.path.join(self.art, "result.json"), "w"), indent=2)
        print(f"artefacts: {self.art}")
        if code == 0 and not self.args.keep:
            shutil.rmtree(self.tmp, ignore_errors=True)
        else:
            print(f"kept: {self.tmp}" + (f" (failed at step {failed})" if failed else ""))
        return code

    def report(self, line):
        print(line)
        self.log(line)


LSREGISTER = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"


def sc_sha(text):
    import hashlib
    return hashlib.sha256(text.encode()).hexdigest()


def cmd_local(args):
    if sys.platform != "darwin":
        print("REFUSED the local check runs on macOS only", file=sys.stderr)
        return 2
    check = Local(args)
    refused = refusal(BUNDLE_ID, [check.port, check.front_port, check.http_port], check.root, check.config, check.keychain, check.installed)
    if refused:
        print(f"REFUSED {refused}")
        shutil.rmtree(check.tmp, ignore_errors=True)
        return 2
    return check.run()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("local")
    p.add_argument("--keep", action="store_true", help="keep the temporary folders when every step passes")
    p.add_argument("--artifacts", help="folder for the logs and JSON files")
    p = sub.add_parser("compare")
    p.add_argument("old")
    p.add_argument("new")
    p = sub.add_parser("feed")
    p.add_argument("--url", default=LIVE_FEED)
    p = sub.add_parser("signed")
    p.add_argument("--old", required=True)
    p.add_argument("--new", required=True)
    p.add_argument("--key-file", required=True)
    p = sub.add_parser("keygen")
    p.add_argument("dir")
    args = parser.parse_args(argv)
    return {"local": cmd_local, "compare": cmd_compare, "feed": cmd_feed, "signed": cmd_signed, "keygen": cmd_keygen}[args.command](args)


if __name__ == "__main__":
    sys.exit(main())
