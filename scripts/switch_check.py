#!/usr/bin/env python3
"""End-to-end check of the switch from the Swift app to the desktop app with its server, on a made-up data folder (#1289).

  IRONPET_ROOT=/tmp/ironpet-switch/ironpet python3 scripts/switch_check.py [--keep] [--artifacts DIR]

Steps: build, seed the Swift app, close it, show the lock rule, take over with the desktop app, quit it two ways, open the
Swift app on the same folder again. It prints one PASS or FAIL line per step and exits 1 on the first failed step, keeping
the folders. It never touches ~/.ironpet, a real Keychain item, an installed app or port 47380.

The pure parts (refusal rules, snapshot comparison, step runner) are tested in scripts/test_switch_check.py. The steps that
start processes need the other parts of #1289 (server, take-over, desktop app) and run on the integrated branch.
"""
import argparse
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

REAL_PORT = 47380
BUNDLE_ID = "dev.ironpet.test1289"
APP_NAME = "IronPet Switch Test"
SWIFT_SERVICE = "ironpet.test1289"
SWIFT_LEGACY_SERVICE = "ironpet.test1289.voice"  # the Swift app's old item `ironpet.voice`, renamed as IRONPET_SWIFT_SERVICE renames it
SERVER_SERVICE = "ai.ironpet.server.test1289"
MADE_UP_SECRET = "made-up-secret-1289"
UNKNOWN_KEY = "switchCheckUnknownKey"
EXIT_LOCKED = 3
REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))

# Fields of the snapshot that may differ between before.json and after.json, each with the reason. A path is the dotted key
# path, "*" stands for any list index or key.
ALLOWED_DIFFERENCES = {
    "chat_current.epoch": "the open chat gets a new epoch when the other app takes over the folder",
    "chat_current.seq": "the event counter of a running app starts at 0 in a new process",
    "chat_current.folder_label": "the Swift app's open chat sits in a scratch folder; the server's chat has no folder until one is chosen",
    "chat_current.options.agents": "the agents on offer belong to the app: the Swift test build offers its stub, the server offers the agents it finds",
    "chat_current.options.agents.*.id": "same as chat_current.options.agents",
    "chat_current.options.agents.*.name": "same as chat_current.options.agents",
    "pet.sprite": "the Swift app draws the pet and reports its sheet; the server has no pet window",
    "pet.tricks": "the tricks are the pet window's; the server lists none",
    "automations.automations.*.next_run": "an interval counts from the start of the process that runs it",
    "server.started_at": "each app run has its own start time",
    "device.last_seen": "the phone was seen again after the switch",
    "devices.*.last_seen": "the phone was seen again after the switch",
}


# ---------------------------------------------------------------- pure parts

def refusal(environ, ports, home=None):
    """Returns why the check must not start, or None. It never starts anything itself."""
    root = environ.get("IRONPET_ROOT")
    if not root:
        return "IRONPET_ROOT is not set; the check runs on a made-up folder only"
    home = os.path.realpath(home or os.path.expanduser("~"))
    real = os.path.join(home, ".ironpet")
    resolved = os.path.realpath(root)
    if resolved.lower() == real.lower() or resolved.lower().startswith(real.lower() + os.sep):
        return f"IRONPET_ROOT resolves to {real}, the real data folder"
    if os.path.isdir(resolved) and os.listdir(resolved):
        return f"{resolved} is not empty; the check seeds the folder and deletes it afterwards, so it needs a new one"
    if REAL_PORT in [int(p) for p in ports if p is not None]:
        return f"port {REAL_PORT} belongs to the installed app"
    return None


def key_names(value):
    """Replaces every leaf by its type name, so a snapshot can record that a key exists without its value."""
    if isinstance(value, dict):
        return {k: key_names(v) for k, v in value.items()}
    if isinstance(value, list):
        return [key_names(v) for v in value]
    return type(value).__name__


def _matches(path, pattern):
    a, b = path.split("."), pattern.split(".")
    return len(a) == len(b) and all(y == "*" or x == y for x, y in zip(a, b))


def diff(before, after, allowed=None, path=""):
    """Lists the paths where two snapshots differ, leaving out the ones in `allowed` (a dict of pattern to reason)."""
    allowed = ALLOWED_DIFFERENCES if allowed is None else allowed
    found = []
    if isinstance(before, dict) and isinstance(after, dict):
        for key in sorted(set(before) | set(after)):
            sub = f"{path}.{key}" if path else str(key)
            if key not in before or key not in after:
                found.append(sub)
            else:
                found += diff(before[key], after[key], allowed, sub)
    elif isinstance(before, list) and isinstance(after, list):
        if len(before) != len(after):
            found.append(path or "<root>")
        for i, (x, y) in enumerate(zip(before, after)):
            found += diff(x, y, allowed, f"{path}.{i}" if path else str(i))
    elif before != after:
        found.append(path or "<root>")
    return [p for p in found if not any(_matches(p, pat) for pat in allowed)]


def without_next_run(value):
    """`value` with every `next_run` key removed, at any depth."""
    if isinstance(value, dict):
        return {k: without_next_run(v) for k, v in value.items() if k != "next_run"}
    if isinstance(value, list):
        return [without_next_run(v) for v in value]
    return value


def contains(after, before_part):
    """True when everything in `before_part` is still in `after`: dicts by key, lists by element, scalars by equality."""
    if isinstance(before_part, dict):
        return isinstance(after, dict) and all(k in after and contains(after[k], v) for k, v in before_part.items())
    if isinstance(before_part, list):
        return isinstance(after, list) and all(any(contains(a, v) for a in after) for v in before_part)
    return before_part == after


class StepFailed(Exception):
    pass


def run_steps(steps, report=print):
    """Runs (name, function) pairs in order. A function passes by returning without raising. The first failure stops the run,
    because every step builds on the one before. Returns (exit code, names of the passed steps, the failed step or None)."""
    passed = []
    for name, step in steps:
        try:
            detail = step()
        except Exception as e:  # any error is a failed step, and it names the step
            report(f"FAIL {name}: {e}")
            return 1, passed, name
        passed.append(name)
        report(f"PASS {name}" + (f" ({detail})" if isinstance(detail, str) and detail else ""))
    return 0, passed, None


# ---------------------------------------------------------------- processes and HTTP

def expect(cond, message):
    if not cond:
        raise StepFailed(message)


def wait(predicate, timeout=20, interval=0.3):
    end = time.time() + timeout
    while time.time() < end:
        try:
            value = predicate()
        except (OSError, ValueError):  # not listening yet, or no JSON yet
            value = None
        if value:
            return value
        time.sleep(interval)
    return None


def http(method, base, path, body=None, token=None, headers=None, timeout=10):
    h = {"Content-Type": "application/json", **(headers or {})}
    if token:
        h["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(base + path, data=json.dumps(body).encode() if body is not None else None, method=method, headers=h)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read() or b"{}")
        except ValueError:
            return e.code, {}


def lan_address():
    """This computer's non-loopback address, found as the desktop app's `lan_address()` finds it, or None."""
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.connect(("192.0.2.1", 9))
            ip = sock.getsockname()[0]
    except OSError:
        return None
    return None if ip.startswith("127.") or ip == "0.0.0.0" else ip


def front_listen_of(front_pid_text):
    """The `--listen` value in the second line of a front.pid file (the pid, then the arguments), or None."""
    lines = front_pid_text.splitlines()
    args = lines[1].split() if len(lines) > 1 else []
    return args[args.index("--listen") + 1] if "--listen" in args and args.index("--listen") + 1 < len(args) else None


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    expect(port != REAL_PORT, "the free port is the real port")
    return port


class Proc:
    """A child process with its own log file; stopping it sends SIGTERM, then SIGKILL."""

    def __init__(self, name, argv, env, logdir):
        self.name = name
        self.log = open(os.path.join(logdir, f"{name}.log"), "w")
        self.p = subprocess.Popen(argv, env=env, stdout=self.log, stderr=subprocess.STDOUT, start_new_session=True)

    def alive(self):
        return self.p.poll() is None

    def stop(self, timeout=10):
        if self.alive():
            try:
                self.p.terminate()
                self.p.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                self.p.kill()
                self.p.wait()
        self.log.close()


def port_is_bindable(port):
    """True when a new listener can take 127.0.0.1:`port`. Right after a server stopped, connections it closed first keep the port in
    TIME_WAIT for up to 30 s, and the Swift app's listener (no SO_REUSEADDR) fails with "Address already in use"."""
    with socket.socket() as s:
        try:
            s.bind(("127.0.0.1", port))
            return True
        except OSError:
            return False


def matching_processes(ps_output, markers, skip_pid):
    """PIDs of the `ps -axo pid=,command=` lines that run one of the markers (built executable paths), except `skip_pid`."""
    found = []
    for line in ps_output.splitlines():
        parts = line.split(None, 1)
        if len(parts) == 2 and parts[0] != str(skip_pid) and any(parts[1] == m or parts[1].startswith(m + " ") for m in markers):
            found.append(parts[0])
    return found


def test_processes_left(markers):
    """PIDs of running processes started from the built test executables. The root and the keychain reach a process through
    its environment, not its command line, so the executable paths are what can be matched."""
    out = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout
    return matching_processes(out, markers, os.getpid())


def lock_is_free(root):
    """The folder's lock is a flock on `<root>/instance.lock` (main.swift); free when a non-blocking exclusive lock succeeds."""
    import fcntl
    path = os.path.join(root, "instance.lock")
    if not os.path.exists(path):
        return True
    with open(path, "a+") as f:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(f, fcntl.LOCK_UN)
            return True
        except OSError:
            return False


# ---------------------------------------------------------------- the check

class Check:
    def __init__(self, args, port):
        self.args = args
        self.tmp = tempfile.mkdtemp(prefix="ironpet-switch-")
        self.root = os.environ["IRONPET_ROOT"]
        self.desktop_config = os.path.join(self.tmp, "desktop")
        self.keychain = os.path.join(self.tmp, "test.keychain-db")
        self.art = args.artifacts or os.path.join(self.tmp, "artifacts")
        os.makedirs(self.art, exist_ok=True)
        os.makedirs(self.desktop_config, exist_ok=True)
        self.port = port
        self.front_port = free_port()
        # The address the Swift app's remote API names. The server's phone answer carries it, so the desktop app's front must listen
        # there. With the loopback address the front would collide with the host's own API on the same port.
        self.lan = lan_address()
        self.front_listen = None
        self.procs = []
        self.phone = {}  # base_url, pin, token of the fake phone
        self.exe = {
            "server": os.path.join(REPO, ".build", "debug", "IronPetHost"),
            "front": os.path.join(REPO, "desktop", "target", "debug", "ironpet-front"),
            "desktop": os.path.join(REPO, "desktop", "target", "debug", "ironpet"),
            "stub": os.path.join(REPO, ".build", "debug", "IronPetStubAgent"),
        }
        self.backup = None
        self.baseline = set(test_processes_left(self.exe_markers()))  # the user's own processes from these paths

    # --- helpers
    def env(self, **extra):
        return {**os.environ, "IRONPET_ROOT": self.root,
                "IRONPET_SWIFT_KEYCHAIN": self.keychain, "IRONPET_SERVER_KEYCHAIN": self.keychain, "IRONPET_DESKTOP_KEYCHAIN": self.keychain,
                "IRONPET_SWIFT_SERVICE": SWIFT_SERVICE, "IRONPET_SERVER_SERVICE": SERVER_SERVICE,
                "IRONPET_DESKTOP_CONFIG": self.desktop_config, "IRONPET_PORT": str(self.port),
                # With a LAN address the front must take its port from the phone answer or the remembered port, so none is forced.
                **({} if self.lan else {"IRONPET_FRONT_PORT": str(self.front_port)}), **extra}

    def spawn(self, name, argv, **extra):
        proc = Proc(name, argv, self.env(**extra), self.art)
        self.procs.append(proc)
        return proc

    def build(self, *argv):
        out = subprocess.run(["buildslot", "--", *argv], cwd=REPO, capture_output=True, text=True)
        open(os.path.join(self.art, "build.log"), "a").write(f"$ {' '.join(argv)}\n{out.stdout}{out.stderr}\n")
        expect(out.returncode == 0, f"{' '.join(argv)} failed, see build.log in {self.art}")

    def control(self, method, path, body=None):
        """The Swift app's test routes: `<root>/port` and `<root>/token` (the hook server, loopback)."""
        port = open(f"{self.root}/port").read().strip()
        token = open(f"{self.root}/token").read().strip()
        return http(method, f"http://127.0.0.1:{port}", path, body, headers={"X-Ironpet-Token": token})[1]

    def api(self, method, path, body=None, token=None):
        """The phone's calls. The server limits the rate of a token, so a "rate_limited" answer waits and asks again."""
        for _ in range(12):
            status, answer = http(method, self.phone["local"], path, body, token=token or self.phone["token"])
            if not (isinstance(answer, dict) and isinstance(answer.get("error"), dict) and answer["error"].get("code") == "rate_limited"):
                return status, answer
            time.sleep(2)
        return status, answer

    def write_config(self, extra=None):
        os.makedirs(self.root, exist_ok=True)
        config = {"remote": {"enabled": True, "port": self.port, "address": self.lan or "127.0.0.1"}, **(extra or {})}
        json.dump(config, open(f"{self.root}/config.json", "w"))

    def start_swift(self, name):
        exe = os.path.join(REPO, ".build", "debug", "IronPet")
        for stale in ("port", "token"):
            if os.path.exists(f"{self.root}/{stale}"):
                os.remove(f"{self.root}/{stale}")
        # The debug build has no bundle, so it finds Sparkle through DYLD_FRAMEWORK_PATH (scripts/bundle.sh copies the same folder).
        frameworks = subprocess.run(["find", os.path.join(REPO, ".build", "artifacts"), "-path", "*macos-arm64_x86_64/Sparkle.framework", "-type", "d"],
                                    capture_output=True, text=True).stdout.split("\n")[0]
        expect(frameworks, "Sparkle.framework is not in .build/artifacts; run swift build first")
        proc = self.spawn(name, [exe, "--test-mode"], DYLD_FRAMEWORK_PATH=os.path.dirname(frameworks))
        ok = wait(lambda: os.path.exists(f"{self.root}/port") and os.path.exists(f"{self.root}/token"), 40)
        expect(ok, f"the Swift app wrote no port and token file, see {name}.log")
        expect(wait(lambda: self.control("GET", "/test/remote").get("running"), 30), "the Swift app's remote API is not listening")
        return proc

    def quit_swift(self, proc):
        try:
            self.control("POST", "/test/quit")
        except (OSError, ValueError):
            pass
        if not wait(lambda: not proc.alive(), 15):
            proc.stop()  # the quit route is missing or stuck; the lock decides below
        expect(wait(lambda: lock_is_free(self.root), 10), "the lock is still held after the Swift app quit")

    def snapshot(self):
        """Everything the check compares, read through the API with the phone's token. Values of keys never written: names only."""
        get = lambda path: self.api("GET", path)[1]
        threads = get("/v1/chat/threads")
        return {
            "chat_threads": threads,
            "chat_current": get("/v1/chat/current"),
            "inbox": get("/v1/suggestions"),
            "automations": get("/v1/automations"),
            "memory": get("/v1/memory"),
            "dashboards": get("/v1/dashboards"),
            "settings": get("/v1/settings"),
            "pet": get("/v1/pet"),
            "device": get("/v1/devices/me"),
            "config_keys": key_names(json.load(open(f"{self.root}/config.json"))),
            "keychain": {"service": SWIFT_LEGACY_SERVICE, "item": "present" if self.keychain_item(SWIFT_LEGACY_SERVICE, "api-key") else "missing"},
        }

    def keychain_item(self, service, account="secrets"):
        out = subprocess.run(["security", "find-generic-password", "-s", service, "-a", account, self.keychain], capture_output=True, text=True)
        return out.returncode == 0

    def exe_markers(self):
        return [os.path.join(REPO, ".build", "debug", "IronPet"), *self.exe.values()]

    def leftover(self):
        return [pid for pid in test_processes_left(self.exe_markers()) if pid not in self.baseline]

    # --- steps
    def step_build(self):
        # `swift build` makes a bare executable, so the bundle id and name matter only to scripts/bundle.sh and are not used here.
        self.build("swift", "build", "--product", "IronPet")
        self.build("swift", "build", "--product", "IronPetHost")
        self.build("swift", "build", "--product", "IronPetStubAgent")
        # The desktop app reads the server's schema and its own version at build time (shell-core/src/bundled_server.rs). The schema
        # comes from the host just built, the version from the VERSION file, as build_mac.sh does. `e2e-hooks` makes the app use the
        # test keychain named by IRONPET_DESKTOP_KEYCHAIN and read IRONPET_E2E_SCRIPT and IRONPET_E2E_TAKEOVER.
        schema = subprocess.run([self.exe["server"], "--schema-version"], capture_output=True, text=True).stdout.strip()
        expect(schema.isdigit() and int(schema) > 0, f"IronPetHost --schema-version printed {schema!r}")
        version = open(os.path.join(REPO, "VERSION")).read().strip()
        os.environ.update(IRONPET_SCHEMA=schema, IRONPET_VERSION=version)
        self.build("cargo", "build", "--manifest-path", os.path.join(REPO, "desktop", "Cargo.toml"),
                   "--features", "e2e-hooks", "-p", "ironpet-desktop", "-p", "ironpet-front")
        for name, path in self.exe.items():
            expect(os.path.exists(path), f"the {name} executable is missing: {path}")
        return f"schema {schema}, version {version}"

    def step_seed_old_app(self):
        subprocess.run(["security", "create-keychain", "-p", "", self.keychain], check=True, capture_output=True)
        subprocess.run(["security", "set-keychain-settings", self.keychain], check=True, capture_output=True)  # no auto-lock
        subprocess.run(["security", "unlock-keychain", "-p", "", self.keychain], check=True, capture_output=True)
        # -A: any program reads the made-up item without a dialog. The keychain is the script's own, and nobody is there to click.
        subprocess.run(["security", "add-generic-password", "-s", SWIFT_LEGACY_SERVICE, "-a", "api-key", "-w", MADE_UP_SECRET, "-A", "-U", self.keychain],
                       check=True, capture_output=True)
        self.write_config()
        self.swift = self.start_swift("swift-1")
        # Pair the fake phone: a code from the test route, POST /v1/pair, Allow on the bubble, poll for the token.
        local = f"http://127.0.0.1:{self.port}"
        code = self.control("POST", "/test/remote/code")
        status, pair = http("POST", local, "/v1/pair", {"code": code["code"], "device_name": "Switch check phone"})
        expect(status == 202, f"pairing answered {status}")
        self.control("POST", "/test/automations/bubble", {"id": f"remote-pairing:{pair['pairing_id']}", "button": "Allow"})
        _, poll = http("GET", local, f"/v1/pair/{pair['pairing_id']}", headers={"X-Pairing-Secret": pair["secret"]})
        expect(poll.get("status") == "allowed" and poll.get("token"), "the phone was not allowed")
        self.phone = {"local": local, "base_url": f"http://127.0.0.1:{self.port}", "pin": code.get("fingerprint", ""), "token": poll["token"]}
        json.dump({k: v for k, v in self.phone.items() if k != "token"} | {"token_length": len(self.phone["token"])},
                  open(f"{self.art}/phone.json", "w"))
        # Chats: two threads, answered by the stub agent.
        self.control("POST", "/test/chat/stub", {"answer": "Hello from the stub agent."})
        for text in ("first thread", "second thread"):
            self.api("POST", "/v1/chat/new", {})
            status = self.api("POST", "/v1/chat/current/messages", {"text": text})[0]
            expect(status == 200, f"a chat message answered {status}")
            expect(wait(lambda: any(i["kind"] == "assistant" for i in self.api("GET", "/v1/chat/current")[1].get("items", []))), "no stub answer")
        self.api("POST", "/v1/chat/new", {})  # saves the second thread; the open chat is empty again
        expect(wait(lambda: len(self.api("GET", "/v1/chat/threads")[1].get("threads", [])) >= 2, 30), "the two chat threads are not in the history")
        # Inbox: three items.
        for title in ("Call the plumber", "Pay the invoice", "Book the dentist"):
            expect(self.api("POST", "/v1/suggestions/manual", {"title": title})[0] in (200, 201), f"inbox item {title} was refused")
        # Automations: two, one paused.
        for name in ("Stretch", "Water"):
            definition = {"id": name.lower(), "name": name, "trigger": {"type": "interval", "minutes": 60, "clock": "wall"},
                          "action": {"type": "bubble", "title": name, "body": f"{name} time"}}
            expect(self.api("POST", "/v1/automations", definition)[0] == 201, f"automation {name} was refused")
        expect(self.api("POST", "/v1/automations/water/pause", {})[0] == 200, "pausing the second automation failed")
        # A memory page and a dashboard, through the bench seed route (no phone route writes them), and a changed setting.
        seeded = self.control("POST", "/test/bench/seed", {"dashboards": 1, "memory": 1})
        expect(seeded.get("ok") is True, f"the memory and dashboard seed answered {seeded}")
        self.api("PATCH", "/v1/settings", {"pet": {"name": "Switch Pet"}})
        # A custom pet sheet: a one-pixel PNG under pets/, as the pet importer would store it.
        os.makedirs(f"{self.root}/pets/switch-pet", exist_ok=True)
        open(f"{self.root}/pets/switch-pet/sheet.png", "wb").write(bytes.fromhex(
            "89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000d49444154789c6360f8cf00000301010018dd8db00000000049454e44ae426082"))
        self.before = self.snapshot()
        json.dump(self.before, open(f"{self.art}/before.json", "w"), indent=2, sort_keys=True)
        expect(len(self.before["chat_threads"].get("threads", [])) >= 2, "fewer than two chat threads were seeded")
        expect(len(self.before["inbox"].get("suggestions", [])) >= 3, "fewer than three inbox items were seeded")
        return f"before.json has {len(self.before)} sections"

    def desktop(self, method, path, body):
        """Routes only the Mac's own client may call: the hook-server control token."""
        return self.control(method, path, body)

    def step_close_old_app(self):
        self.quit_swift(self.swift)
        # A key no version knows, written into the closed app's config.json: the Swift app rewrites the file without keys it does
        # not know, so the check adds it after the Swift app has quit and expects the server to leave it alone.
        config = json.load(open(f"{self.root}/config.json"))
        config[UNKNOWN_KEY] = {"keep": True}
        json.dump(config, open(f"{self.root}/config.json", "w"))
        self.before["config_keys"] = key_names(config)
        json.dump(self.before, open(f"{self.art}/before.json", "w"), indent=2, sort_keys=True)
        # What the backup must hold: every file of the closed app, except the ones that only a running app has.
        self.before_files = [os.path.relpath(os.path.join(d, f), self.root) for d, _, fs in os.walk(self.root) for f in fs
                             if f not in ("port", "token", "instance.lock", "ironpet.db-wal", "ironpet.db-shm")]  # the backup folds the WAL into ironpet.db
        expect(not self.leftover(), f"test processes are still running: {self.leftover()}")

    def step_lock_rule(self):
        second = self.start_swift("swift-2")
        server = subprocess.run([self.exe["server"], "--port", str(free_port())], env=self.env(), capture_output=True, text=True, timeout=30)
        open(f"{self.art}/server-while-swift-runs.log", "w").write(server.stdout + server.stderr)
        expect(server.returncode == EXIT_LOCKED, f"the server exited with {server.returncode}, not {EXIT_LOCKED}")
        self.quit_swift(second)

    def start_desktop(self, name, last_command):
        """Starts the desktop app (the e2e-hooks build) with a script that waits for a flag file and then runs `last_command`.
        Nobody clicks: IRONPET_E2E_TAKEOVER makes the take-over screen press its own buttons, answering "do not stop the old
        login item", so no old app is uninstalled. Returns the process and the flag file that releases the script."""
        flag = os.path.join(self.tmp, f"{name}.go")
        script = os.path.join(self.tmp, f"{name}.e2e")
        open(script, "w").write(f"wait-file {flag}\n{last_command}\n")
        env = {"IRONPET_SERVER_EXE": self.exe["server"], "IRONPET_FRONT_EXE": self.exe["front"], "IRONPET_E2E_TAKEOVER": "1",
               "IRONPET_E2E_SCRIPT": script, "IRONPET_E2E_OUT": self.art}
        return self.spawn(name, [self.exe["desktop"]], **env), flag

    def step_take_over(self):
        before_dirs = set(os.listdir(os.path.dirname(self.root)))
        self.desktop_proc, self.desktop_flag = self.start_desktop("desktop-1", "quit")
        expect(wait(lambda: os.path.exists(f"{self.root}/server-opened.json"), 120), "no server-opened.json after the take-over")
        backups = [d for d in set(os.listdir(os.path.dirname(self.root))) - before_dirs if d.startswith(os.path.basename(self.root) + "-backup")
                   or d.startswith(".ironpet-backup")]
        expect(len(backups) == 1, f"expected one backup folder next to {self.root}, found {backups}")
        backup = self.backup = os.path.join(os.path.dirname(self.root), backups[0])
        missing = [f for f in self.before_files if not os.path.exists(os.path.join(backup, f))]
        expect(not missing, f"the backup lacks {missing[:5]}")
        expect(wait(lambda: json.load(open(f"{self.root}/server-opened.json")).get("keys_imported"), 60), "server-opened.json does not record the key import")
        expect(self.keychain_item(SERVER_SERVICE), "the server's own Keychain item was not written")
        # The API now answers from the server, on the same port.
        expect(wait(lambda: self.api("GET", "/v1/suggestions")[0] == 200, 60), "the old phone token does not work on the server")
        self.after = self.snapshot()
        json.dump(self.after, open(f"{self.art}/after.json", "w"), indent=2, sort_keys=True)
        changed = diff(self.before, self.after)
        expect(not changed, f"after.json differs from before.json at {changed[:8]}")
        expect(UNKNOWN_KEY in json.load(open(f"{self.root}/config.json")), "the unknown config key is gone")
        # Continue: a chat turn, the phone's inbox, one automation run.
        status = self.api("POST", "/v1/chat/current/messages", {"text": "after the switch"})[0]
        expect(status == 200, f"a chat turn answered {status}")
        expect(wait(lambda: any("after the switch" in json.dumps(i) for i in self.api("GET", "/v1/chat/current")[1].get("items", []))), "the new turn is not in the chat")
        expect(self.api("GET", "/v1/suggestions")[0] == 200, "the phone cannot read its inbox")
        expect(self.api("POST", "/v1/automations/stretch/run-now", {})[0] == 200, "the automation did not run")
        return f"backup {backups[0]}"

    def read_front_listen(self):
        try:
            return front_listen_of(open(os.path.join(self.desktop_config, "front.pid")).read())
        except OSError:
            return None

    def expect_front_on_swift_port(self, when):
        want = f"{self.lan}:{self.port}"
        expect(wait(lambda: self.read_front_listen() == want, 60), f"{when}: front.pid names --listen {self.read_front_listen()}, not {want}")
        def connects():
            try:
                with socket.create_connection((self.lan, self.port), timeout=5):
                    return True
            except OSError:
                return False
        expect(wait(connects, 30), f"{when}: nothing accepts a connection on {want}")
        return want

    def step_front_after_take_over(self):
        if not self.lan:
            return "SKIP: this computer has no non-loopback address"
        self.front_listen = self.expect_front_on_swift_port("after the take-over")
        path = os.path.join(self.desktop_config, "desktop-settings.json")
        saved = json.load(open(path)) if os.path.exists(path) else {}
        expect(not saved.get("remote_enabled", False), "the Remote API switch is on after the take-over, it should stay off")
        return f"front listens on {self.front_listen}"

    def step_front_after_restart(self):
        if not self.lan:
            return "SKIP: this computer has no non-loopback address"
        # The restart at login: the server starts while the app applies the front, and the switch is on.
        path = os.path.join(self.desktop_config, "desktop-settings.json")
        settings = json.load(open(path)) if os.path.exists(path) else {}
        settings["remote_enabled"] = True
        json.dump(settings, open(path, "w"))
        again, flag = self.start_desktop("desktop-3", "quit-and-stop")
        want = self.expect_front_on_swift_port("after the restart")
        expect(want == self.front_listen, f"the front listens on {want} after the restart, it did on {self.front_listen} before")
        time.sleep(3)  # the script is waiting for its flag by now
        open(flag, "w").close()
        expect(wait(lambda: not again.alive(), 30), "the desktop app did not quit after Quit and stop the server")
        expect(wait(lambda: not self.leftover(), 30), f"processes left: {self.leftover()}")
        return f"front listens on {want} again"

    def step_quit_two_ways(self):
        # Plain Quit (the e2e script's `quit`): the app goes, the server stays, an automation still runs.
        open(self.desktop_flag, "w").close()
        expect(wait(lambda: not self.desktop_proc.alive(), 30), "the desktop app did not quit")
        expect(self.api("GET", "/v1/suggestions")[0] == 200, "the server stopped with the app")
        expect(self.api("POST", "/v1/automations/stretch/run-now", {})[0] == 200, "no automation ran after plain Quit")
        # Quit and stop the server (the e2e script's `quit-and-stop`, the menu item's action): no test process is left.
        again, flag = self.start_desktop("desktop-2", "quit-and-stop")
        expect(wait(lambda: self.api("GET", "/v1/suggestions")[0] == 200, 60), "the server is not answering for the second desktop run")
        time.sleep(3)  # the script is waiting for its flag by now
        open(flag, "w").close()
        expect(wait(lambda: not again.alive(), 30), "the desktop app did not quit after Quit and stop the server")
        expect(wait(lambda: not self.leftover(), 30), f"processes left: {self.leftover()}")

    def step_back_to_swift(self):
        expect(wait(lambda: port_is_bindable(self.port), 90, 1), f"port {self.port} stays taken after the server stopped")
        self.swift = self.start_swift("swift-3")
        expect(wait(lambda: self.api("GET", "/v1/suggestions")[0] == 200, 20), "the old phone token no longer works in the Swift app")
        back = self.snapshot()
        json.dump(back, open(f"{self.art}/back.json", "w"), indent=2, sort_keys=True)
        for section in ("chat_threads", "inbox", "automations", "memory", "dashboards", "settings"):
            # An interval automation counts from the start of the process that runs it, so next_run is not data.
            expect(contains(without_next_run(back[section]), without_next_run(self.after[section])), f"the Swift app lost data in {section}")
        self.quit_swift(self.swift)

    def run(self):
        steps = [
            ("1 build", self.step_build),
            ("2 old app, seeded", self.step_seed_old_app),
            ("3 old app closed", self.step_close_old_app),
            ("4 lock rule", self.step_lock_rule),
            ("5 take-over", self.step_take_over),
            ("5b front on the Swift app's port", self.step_front_after_take_over),
            ("6 quit two ways", self.step_quit_two_ways),
            ("6b front after a restart", self.step_front_after_restart),
            ("7 back to the Swift app", self.step_back_to_swift),
        ]
        code, failed = 1, None
        try:
            code, _, failed = run_steps(steps)
        finally:  # also on Ctrl-C: no child process outlives the run
            for proc in reversed(self.procs):
                proc.stop()
            for pid in self.leftover():  # the server the desktop app started
                try:
                    os.kill(int(pid), signal.SIGTERM)
                except OSError:
                    pass
            subprocess.run(["security", "delete-keychain", self.keychain], capture_output=True)
        print(f"artefacts: {self.art}")
        if code == 0 and not self.args.keep:
            shutil.rmtree(self.tmp, ignore_errors=True)
            shutil.rmtree(self.root, ignore_errors=True)
            if self.backup:
                shutil.rmtree(self.backup, ignore_errors=True)
        else:
            print(f"kept: {self.tmp} and {self.root}" + (f" (failed at step {failed})" if failed else ""))
        return code


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--keep", action="store_true", help="keep the temporary folders when every step passes")
    parser.add_argument("--artifacts", help="folder for before.json, after.json and the logs")
    args = parser.parse_args(argv)
    port = free_port()
    refused = refusal(os.environ, [port])
    if refused:
        print(f"REFUSED {refused}")
        return 2
    return Check(args, port).run()


if __name__ == "__main__":
    sys.exit(main())
