"""The real machine for bench.py: the bench copy of the app over HTTP, the fixture, Chrome over DevTools, the Calendar through the app's
own EventKit read, `say`, the lock file and the results folder. Nothing here is imported by the unit tests; bench.py loads it only for a run.

Machine facts (the app path, its granted requirement) come from ~/.config/ironpet-bench/bench.env, never from the repository. The key file is
only stat-ed here (S656): the runner never reads it, and the key is never printed or written.
"""
import json
import os
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bench_chrome  # noqa: E402
import bench_ledger  # noqa: E402
import bench_preflight  # noqa: E402
import bench_server  # noqa: E402
import bench_wav  # noqa: E402
import cdp  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
HOME = os.path.expanduser("~")
DATA = os.environ.get("BENCH_DATA", os.path.join(HOME, ".local/share/ironpet-bench"))
BENCH_ENV = os.environ.get("BENCH_ENV", os.path.join(HOME, ".config/ironpet-bench/bench.env"))
KEY_FILE = os.environ.get("IRONPET_BENCH_KEY_FILE", os.path.join(HOME, ".config/ironpet-bench/anthropic.env"))
# Where the desktop pages start: tests 12 to 17 and 22 begin with a known page in front.
START_URLS = {10: "https://excalidraw.com", 12: "http://localhost:8765/a", 13: "http://localhost:8765/a", 14: "http://localhost:8765/form",
              15: "file://" + os.path.join(HERE, "pages", "file.html"), 16: "http://localhost:8765/tetris", 17: "https://play.tetris.com",
              22: "http://localhost:8765/cookie"}
DEFAULT_BLOCKED = ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty"]


def read_env_file(path):
    """The simple KEY=VALUE lines of bench.env (quotes allowed). Holds no secret."""
    values = {}
    try:
        with open(path) as handle:
            for line in handle:
                line = line.strip()
                if line and not line.startswith("#") and "=" in line:
                    key, _, value = line.partition("=")
                    value = value.strip()
                    if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
                        value = value[1:-1]  # one matching pair only: a requirement may itself end in a quote
                    values[key.strip()] = value
    except OSError:
        pass
    return values


def front_name(text):
    """The app name in `lsappinfo info -only name <asn>`: `"LSDisplayName"="Name"` before macOS 27, `"Name" ASN:... (in front)` on it."""
    first = text.strip().splitlines()[0] if text.strip() else ""
    if first.startswith('"') and " ASN:" in first:
        return first[1:first.index('" ASN:')] or None
    return first.partition("=")[2].strip().strip('"') or None


def fixture_binary_path(data, here):
    """The fixture's executable: inside its app bundle when `bundle_fixture.sh` made one (the helper only controls apps that have a bundle id),
    else the bare release binary."""
    bundled = os.path.join(data, "Bench Fixture.app", "Contents", "MacOS", "BenchFixture")
    return bundled if os.path.exists(bundled) else os.path.join(here, "fixture", ".build", "release", "BenchFixture")


def log_text(rows):
    """The newest Helper log row as plain lines: the words, each action, each step, the cost, the ending and the answer."""
    if not rows:
        return ""
    row = rows[0]
    lines = [row.get("words", "")] + list(row.get("actions", [])) + list(row.get("steps", []))
    lines += [row.get("cost", ""), row.get("ending", ""), row.get("answer", "")]
    return "\n".join(line for line in lines if line)


class LiveApp:
    """The bench copy of the app. Every call goes to 127.0.0.1 on the port the app wrote to its root."""

    def __init__(self, root):
        self.root = root

    def _call(self, method, path, body=None):
        port = open(os.path.join(self.root, "port")).read().strip()
        token = open(os.path.join(self.root, "token")).read().strip()
        request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method, data=None if body is None else json.dumps(body).encode(),
                                         headers={"X-Ironpet-Token": token, "Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=15) as reply:
            return json.loads(reply.read())

    def alive(self):
        try:
            return self._call("GET", "/test/desktop/state").get("ok") is True
        except (OSError, ValueError, urllib.error.URLError):
            return False

    def permissions(self): return self._call("GET", "/test/desktop/permissions")
    def state(self): return self._call("GET", "/test/desktop/state")
    def log(self): return self._call("GET", "/test/desktop/log").get("rows", [])
    def hear(self, text): self._call("POST", "/test/desktop/hear", {"text": text})
    def hear_wav(self, path): return self._call("POST", "/test/desktop/hear-wav", {"path": path})
    def key(self, combo): return self._call("POST", "/test/desktop/key", {"combo": combo})
    def answer(self, yes): self._call("POST", "/test/desktop/answer", {"yes": yes})
    def stop(self): self._call("POST", "/test/desktop/stop", {})
    def configure(self, **values): return self._call("POST", "/test/desktop/config", values)
    def calendar_setup(self): return self._call("POST", "/test/desktop/calendar-setup", {})
    def calendar_event(self, title): return self._call("POST", "/test/desktop/calendar-event", {"title": title})


def last_used_profile(chrome_folder):
    """The path of the profile in Chrome's Local State `profile.last_used`, or None when there is none."""
    try:
        with open(os.path.join(chrome_folder, "Local State")) as handle:
            name = json.load(handle)["profile"]["last_used"]
    except (OSError, ValueError, KeyError, TypeError):
        return None
    return os.path.join(chrome_folder, name)


class Live:
    def __init__(self, spec):
        self.spec = spec
        self.facts = read_env_file(BENCH_ENV)
        self.root = os.path.join(DATA, "root")
        self.ledger_path = os.path.join(DATA, "ledger.json")
        self.chrome_folder = os.path.join(DATA, "chrome")
        self.wav_folder = os.path.join(DATA, "wav")
        self.state_folder = os.path.join(DATA, "state")
        self.app = LiveApp(self.root)
        self.server = None
        self.fixture_process = None
        self.chrome_process = None

    # MARK: Clock and usage

    def now(self): return time.time()
    def sleep(self, seconds): time.sleep(seconds)

    @property
    def price_file(self): return os.path.join(self.root, "desktop-prices.json")

    priced_model = "claude-sonnet-5-5"

    def priced_cost(self, start, end):
        """The usage rows priced from their tokens at the app's saved price, or None without one (S707)."""
        price = bench_ledger.saved_price(self.price_file, self.priced_model)
        return bench_ledger.priced_cost(os.path.join(self.root, "ironpet.db"), price, start, end)

    def has_price(self):
        try:
            return bool(self.app.permissions().get("priceDate"))
        except (OSError, ValueError, urllib.error.URLError):
            return False

    def wait_for_price(self, seconds=60.0):
        """The app fetches its price list itself, at most once a day. Waits for it; never writes the file (S706)."""
        waited = 0.0
        while not self.has_price():
            if waited >= seconds:
                return False
            time.sleep(5.0)
            waited += 5.0
        return True

    def usage_cost(self, start, end):
        time.sleep(2.0)  # the app writes a usage row a moment after the call
        return bench_ledger.usage_cost(os.path.join(self.root, "ironpet.db"), start, end)

    # MARK: The machine

    def run(self, args, **kwargs):
        return subprocess.run(args, capture_output=True, text=True, **kwargs)

    def front_app(self):
        asn = self.run(["lsappinfo", "front"]).stdout.strip()
        info = self.run(["lsappinfo", "info", "-only", "name", asn]).stdout if asn else ""
        return front_name(info)

    def display_size(self):
        script = 'ObjC.import("CoreGraphics"); var d = $.CGMainDisplayID(); $.CGDisplayPixelsWide(d) + "," + $.CGDisplayPixelsHigh(d)'
        out = self.run(["osascript", "-l", "JavaScript", "-e", script]).stdout.strip().split(",")
        return (int(out[0]), int(out[1])) if len(out) == 2 else (0, 0)

    def session(self):
        out = self.run([self.fixture_binary(), "--session-state"]).stdout
        try:
            return json.loads(out)
        except ValueError:
            return {"locked": False, "onConsole": False}

    def fixture_binary(self):
        return fixture_binary_path(DATA, HERE)

    def requirement_ok(self):
        app = self.facts.get("BENCH_APP_PATH", "")
        done = self.run(["codesign", "-d", "-r-", app])
        out = done.stdout + "\n" + done.stderr  # macOS 27 prints the designated line on stdout, older ones on stderr
        found = [line.partition("designated => ")[2] for line in out.splitlines() if "designated => " in line]
        return bool(found) and found[0] == self.facts.get("BENCH_REQUIREMENT")

    def profiles_ok(self):
        return bench_chrome.profiles_exist(self.chrome_folder)

    def wav_path(self, task):
        spec = task["wav"]
        return os.path.join(self.wav_folder, bench_wav.wav_name(task["id"], spec["voice"], spec["text"]))

    # MARK: The preflight's view

    def env(self, ledger):
        live = self

        class RealEnv(bench_preflight.Env):
            def lock_held(self): return os.path.exists(os.path.join(DATA, "lock"))
            def display_size(self): return live.display_size()
            def session(self): return live.session()
            def key_file(self):
                try:
                    info = os.stat(KEY_FILE)
                except OSError:
                    return {"exists": False}
                return {"exists": True, "regular": os.path.isfile(KEY_FILE) and not os.path.islink(KEY_FILE), "owner_ok": info.st_uid == os.getuid(),
                        "mode": info.st_mode & 0o777}
            def app_present(self): return os.path.isdir(live.facts.get("BENCH_APP_PATH", ""))
            def requirement_ok(self): return live.requirement_ok()
            def start_app(self): return live.start_app()
            def permissions(self): return live.app.permissions()
            def chrome_present(self): return os.path.exists(bench_chrome.CHROME)
            def profiles_exist(self): return live.profiles_ok()
            def voices_present(self):
                missing = sorted({t["wav"]["voice"] for t in bench_wav.wav_tasks(live.spec["tasks"])} - bench_wav.voices())
                return missing[0] if missing else None
            def saved_price(self): return live.wait_for_price()
            def wavs_present(self): return bench_wav.present(live.spec["tasks"], live.wav_folder)
            def ledger(self): return ledger
        return RealEnv()

    # MARK: Starting things

    def start_app(self):
        if self.app.alive():
            return True
        os.makedirs(self.root, exist_ok=True)
        blocked = self.facts.get("BENCH_BLOCKED_APPS", ",".join(DEFAULT_BLOCKED)).split(",")
        config = {"desktopControl": {"enabled": True, "agentEffort": "low", "agentEffortMax": "low"}, "screenCapture": {"excludedApps": blocked}}
        with open(os.path.join(self.root, "config.json"), "w") as handle:
            json.dump(config, handle)
        subprocess.run(["open", "-n", self.facts["BENCH_APP_PATH"], "--env", f"IRONPET_ROOT={self.root}",
                        "--env", f"IRONPET_SAVE_FRAMES={os.path.join(DATA, 'frames')}", "--env", f"IRONPET_BENCH_KEY_FILE={KEY_FILE}",
                        "--args", "--test-mode"], check=True)
        for _ in range(60):
            if self.app.alive():
                return True
            time.sleep(1)
        return False

    def lock(self):
        """The bench lock: a file with this process's id, the test and the start time. A held lock stops a second run."""
        live = self

        class Held:
            def __enter__(self):
                os.makedirs(DATA, exist_ok=True)
                with open(os.path.join(DATA, "lock"), "x") as handle:
                    json.dump({"pid": os.getpid(), "started": time.time()}, handle)
                live.server = bench_server.start()

            def __exit__(self, *exc):
                for process in (live.fixture_process, live.chrome_process):
                    if process:
                        process.terminate()
                if live.server:
                    live.server.shutdown()
                try:
                    os.remove(os.path.join(DATA, "lock"))
                except OSError:
                    pass
        return Held()

    def kill_stale_fixtures(self):
        """A fixture this run did not start (an earlier run, a probe) keeps its own scene, and a second launch only activates it."""
        subprocess.run(["pkill", "-f", "Bench Fixture.app/Contents/MacOS/BenchFixture|fixture/.build/release/BenchFixture"], check=False)
        time.sleep(0.5)

    def prepare(self, task):
        """Starts the test's scene or page from a known state."""
        if self.fixture_process:
            self.fixture_process.terminate()
            self.fixture_process = None
        os.makedirs(self.state_folder, exist_ok=True)
        self.kill_stale_fixtures()
        if task.get("scene"):
            self.fixture_process = subprocess.Popen([self.fixture_binary(), "--reset", task["scene"], "--state-dir", self.state_folder])
        if task["id"] == 9:
            # A running Calendar keeps a field edit the helper never committed and shows it for the stored event, so it starts fresh.
            subprocess.run(["osascript", "-e", 'tell application "Calendar" to quit'], check=False, timeout=15)
            time.sleep(1.5)
            self.app.calendar_setup()  # the IronPet Bench calendar and its event, back at 11:00
        url = START_URLS.get(task["id"])
        if url:
            profile = "Profile 1"
            subprocess.Popen(bench_chrome.launch_args(self.chrome_folder, profile, [url]), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if task["id"] == 14:
                urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{bench_server.PORT}/__reset", method="POST", data=b""), timeout=5)
        time.sleep(3)
        self.problem = None
        if task["id"] in (16, 17):
            self.reload_start_page(START_URLS[task["id"]])
            self.problem = self.size_chrome(START_URLS[task["id"]])

    problem = None

    def reload_start_page(self, url):
        """A game left on its game over screen by an earlier run starts again: the page is loaded afresh, so the test gets a new game."""
        try:
            for target in cdp.pages(bench_chrome.DEBUG_PORT):
                if target.get("url", "").startswith(url.split("?")[0]):
                    page = cdp.Page(target["webSocketDebuggerUrl"])
                    page.call("Page.navigate", {"url": url})
                    page.call("Page.bringToFront")
                    page.close()
                    time.sleep(4)
                    # Chrome keeps a zoom level per site, and an earlier test may have left one. Cmd+0 sets it back to 100 percent.
                    try:
                        self.app.key("cmd+0")
                    except Exception:  # a failed key never loses the run: the zoom only changes the picture
                        pass
                    time.sleep(1)
                    return True
        except (OSError, RuntimeError, KeyError, ConnectionError, ValueError):
            pass
        return False

    def size_chrome(self, url):
        """Tests 16 and 17 want Chrome's window to fill the display (CHANGE57). Chrome's own DevTools port sets and reads its bounds, so
        nothing here needs an Apple Events grant. A text when it could not, else None."""
        width, height = self.display_size()
        if not width or not height:
            return "the display size is unknown"
        top = 40  # below the menu bar
        wanted = {"left": 0, "top": top, "width": width, "height": height - top - 80, "windowState": "normal"}  # above the Dock
        try:
            page = next((cdp.Page(t["webSocketDebuggerUrl"]) for t in cdp.pages(bench_chrome.DEBUG_PORT) if t.get("url", "").startswith(url.split("?")[0])), None)
            if page is None:
                return "Chrome has no page at %s" % url
            window = page.call("Browser.getWindowForTarget")["windowId"]
            page.call("Browser.setWindowBounds", {"windowId": window, "bounds": wanted})
            time.sleep(0.5)
            got = page.call("Browser.getWindowBounds", {"windowId": window})["bounds"]
        except (OSError, RuntimeError, KeyError, ConnectionError, ValueError) as error:
            return "Chrome's window could not be sized: %s" % error
        if got.get("width", 0) < width * 0.95 or got.get("height", 0) < (height - top - 80) * 0.9:
            return "Chrome's window is %sx%s, not the display's %sx%s" % (got.get("width"), got.get("height"), width, height)
        return None

    def act(self, what, task):
        """Esc goes through the bench app's key route (the HID tap, no own-input mark): osascript may not send keystrokes here."""
        if what == "esc":
            return self.app.key("esc")
        if what == "hear_wav":
            return self.app.hear_wav(self.wav_path(task))
        if what == "dismiss_sheet":
            self.run([self.fixture_binary(), "--dismiss-sheet", "deny"])
            return {}
        return {}

    # MARK: Observations

    def fixture_state(self):
        try:
            with open(os.path.join(self.state_folder, "fixture.json")) as handle:
                return json.load(handle)
        except (OSError, ValueError):
            return {}

    def helper_log(self, start, end):
        """The Helper log's newest row, from the app's own log route: the helper keeps its log in memory, not in the activity table."""
        try:
            return log_text(self.app.log())
        except (OSError, ValueError, urllib.error.URLError):
            return ""

    def os_log_lines(self, start, end):
        """The app's desktop-agent log lines between two times (a few seconds either side)."""
        try:
            return subprocess.run(["/usr/bin/log", "show", "--start", time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(start - 2)),
                                   "--end", time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(end + 2)), "--style", "compact", "--predicate",
                                   'subsystem == "com.ironpet" AND category == "desktop-agent"'], capture_output=True, text=True, timeout=120).stdout
        except (OSError, subprocess.SubprocessError) as error:
            return "unavailable: %s" % error

    def capture_evidence(self, task, start, end, observed):
        """Everything needed to explain a run afterwards, in a folder under the bench data root (never in the repo): the request, every Helper
        log row, the app's log lines for the run, the state at the end, the newest two frames with their JSON and every 10th step of that
        task's frames (the frames folder keeps only 1000 files, so a later round overwrites them)."""
        folder = os.path.join(DATA, "evidence", time.strftime("%Y%m%d-%H%M%S") + "-test%d" % task["id"])
        os.makedirs(folder, exist_ok=True)

        def write(name, text):
            with open(os.path.join(folder, name), "w") as handle:
                handle.write(text)
        write("request.txt", task.get("request") or "")
        for name, fetch in (("log.json", lambda: self.app.log()), ("state.json", lambda: self.app.state())):
            try:
                write(name, json.dumps(fetch(), indent=1))
            except (OSError, ValueError, urllib.error.URLError) as error:
                write(name, "unavailable: %s" % error)
        lines = self.os_log_lines(start, end)
        write("oslog.txt", lines)
        frames = os.path.join(DATA, "frames")
        try:
            all_names = sorted(n for n in os.listdir(frames) if n.endswith("-stream.json"))
        except OSError:
            all_names = []
        newest = all_names[-2:]
        # Every 10th step of the task that wrote the newest frame, so a long run's progress can be rebuilt. Other tasks' frames are left out.
        wanted = [("frame-%d-" % place, name) for place, name in enumerate(reversed(newest), start=1)]
        if all_names:
            stamp = all_names[-1].rsplit("-", 2)[0]
            for name in all_names:
                parts = name.rsplit("-", 2)
                if parts[0] == stamp and parts[1].isdigit() and int(parts[1]) % 10 == 0 and name not in newest:
                    wanted.append(("sample-", name))
        for prefix, name in wanted:
            for ext in ("json", "png"):
                source = os.path.join(frames, name[:-4] + ext)
                if os.path.exists(source):
                    shutil.copy(source, os.path.join(folder, prefix + os.path.basename(source)))
        return folder

    def page(self, needle):
        for target in cdp.pages(bench_chrome.DEBUG_PORT):
            if needle in target.get("url", ""):
                return cdp.Page(target["webSocketDebuggerUrl"])
        return None

    def observe(self, task, start, end):
        wanted = task.get("observe", [])
        observed = {}
        if "log" in wanted or task["id"] in (16, 23):
            observed["log"] = self.helper_log(start, end)
        if task["id"] in (16, 18, 27):
            # Tests 18 and 27 read the effort the model set, which only the app's own log lines say.
            observed["oslog"] = self.os_log_lines(start, end)
        if "calendar" in wanted:
            observed["calendar"] = self.app.calendar_event("Bench Meeting")
        if "document" in wanted:
            try:
                observed["document"] = open(os.path.join(self.state_folder, "document.txt")).read()
            except OSError:
                observed["document"] = None
        if "posts" in wanted:
            with urllib.request.urlopen(f"http://127.0.0.1:{bench_server.PORT}/__posts", timeout=5) as reply:
                observed["posts"] = json.loads(reply.read())
        cdp_values = {}
        try:
            if "tabs" in wanted:
                cdp_values["tabs"] = [t.get("url", "") for t in cdp.pages(bench_chrome.DEBUG_PORT)]
            for name, needle, expression in (("started", "file.html", "window.started"), ("opened", "localhost:8765/cookie", "window.opened"),
                                             ("gameover", "localhost:8765/tetris", "window.gameOver")):
                if name in wanted:
                    page = self.page(needle)
                    value = page.evaluate(expression) if page else None
                    cdp_values["gameOver" if name == "gameover" else name] = value
            if "score" in wanted:
                page = self.page("play.tetris.com")
                cdp_values["page_text"] = page.evaluate("document.body.innerText") if page else None
            if "excalidraw" in wanted:
                page = self.page("excalidraw.com")
                raw = page.evaluate("localStorage.getItem('excalidraw')") if page else None
                observed["excalidraw"] = {"elements": json.loads(raw) if raw else []}
            if "front_profile" in wanted:
                cdp_values["front_profile_path"] = self.front_profile_path()
        except (OSError, RuntimeError, ConnectionError, ValueError):
            observed["environment"] = "the page could not be read over DevTools"
        observed["cdp"] = cdp_values
        return observed

    def read_profile_path(self, profile_directory):
        """Opens chrome://version in the profile and reads its Profile Path over DevTools (S704)."""
        subprocess.Popen(bench_chrome.launch_args(self.chrome_folder, profile_directory, ["chrome://version"]))
        time.sleep(2)
        page = self.page("chrome://version")
        return page.evaluate("document.body.innerText.match(/Profile Path\\s+(.*)/)[1]") if page else ""

    def front_profile_path(self):
        """The profile Chrome used last. Chrome writes it to Local State a few seconds after a window comes to the front, so it polls."""
        found = last_used_profile(self.chrome_folder)
        for _ in range(12):
            if found and found.rstrip("/").endswith("Profile 2"):
                break
            time.sleep(1)
            found = last_used_profile(self.chrome_folder)
        return found

    # MARK: One-off commands

    def setup_chrome(self):
        written = bench_chrome.setup(self.chrome_folder)
        print("wrote " + ", ".join(os.path.relpath(p, self.chrome_folder) for p in written) if written else "Chrome's data folder is already set up")
        return bench_preflight.EXIT_OK

    def make_wavs(self):
        try:
            made = bench_wav.make_all(self.spec["tasks"], self.wav_folder)
        except bench_wav.VoiceMissing as error:
            print(error)
            return bench_preflight.EXIT_ENVIRONMENT
        for path in made:
            print("made " + os.path.basename(path) + (" (16 kHz, 16-bit, mono)" if bench_wav.format_ok(path) else " (WRONG FORMAT)"))
        return bench_preflight.EXIT_OK

    def write_results(self, results, round_no):
        """results.json of this run: numbers and scores only, no request text, no key, no address."""
        folder = os.path.join(DATA, "runs", time.strftime("%Y%m%d-%H%M%S"))
        os.makedirs(folder, exist_ok=True)
        with open(os.path.join(folder, "results.json"), "w") as handle:
            json.dump({"round": round_no, "results": results}, handle, indent=1)
