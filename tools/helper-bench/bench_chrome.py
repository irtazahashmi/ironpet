"""Chrome for the benchmark: its own data folder with the profiles "Bench A" and "Bench B", started with a DevTools port, never signed
in, and never with the user's own Chrome data (S699, S703, S704)."""
import json
import os

CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
DEBUG_PORT = 9333
PROFILES = {"Profile 1": "Bench A", "Profile 2": "Bench B"}
DEFAULT_DATA = os.path.expanduser("~/Library/Application Support/Google/Chrome")


def check_data_folder(folder):
    """Refuses the user's own Chrome data folder, or anything inside it."""
    real = os.path.realpath(folder)
    default = os.path.realpath(DEFAULT_DATA)
    if real == default or real.startswith(default + os.sep):
        raise ValueError("the benchmark never uses the user's own Chrome data folder")


def launch_args(data_folder, profile=None, urls=()):
    """The arguments Chrome always starts with: the bench data folder, the DevTools port, and no first-run, default-browser or sync prompts."""
    check_data_folder(data_folder)
    args = [CHROME, f"--user-data-dir={data_folder}", f"--remote-debugging-port={DEBUG_PORT}", "--no-first-run",
            "--no-default-browser-check", "--disable-sync"]
    if profile:
        args.append(f"--profile-directory={profile}")
    return args + list(urls)


def _json(value):
    return json.dumps(value, indent=2, sort_keys=True) + "\n"


def local_state():
    cache = {directory: {"name": name, "is_using_default_name": False, "avatar_icon": "chrome://theme/IDR_PROFILE_AVATAR_26"}
             for directory, name in PROFILES.items()}
    return {"profile": {"info_cache": cache, "last_used": "Profile 1", "profiles_order": list(PROFILES)}}


def preferences(name):
    return {"browser": {"has_seen_welcome_page": True, "should_reset_check_default_browser": False},
            "signin": {"allowed": False}, "sync_promo": {"show_on_first_run_allowed": False},
            "profile": {"name": name, "using_default_name": False}}


def setup(data_folder):
    """Writes what Chrome needs before it is ever started: the First Run marker, Local State with both profiles, and each profile's
    Preferences with sign-in off. Returns the files it wrote; running it again writes nothing (S703)."""
    check_data_folder(data_folder)
    wanted = {os.path.join(data_folder, "First Run"): "", os.path.join(data_folder, "Local State"): _json(local_state())}
    for directory, name in PROFILES.items():
        wanted[os.path.join(data_folder, directory, "Preferences")] = _json(preferences(name))
    written = []
    for path, text in wanted.items():
        try:
            with open(path) as handle:
                if handle.read() == text:
                    continue
        except OSError:
            pass
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as out:
            out.write(text)
        written.append(path)
    return written


def profiles_exist(data_folder):
    try:
        with open(os.path.join(data_folder, "Local State")) as handle:
            cache = json.load(handle)["profile"]["info_cache"]
    except (OSError, ValueError, KeyError):
        return False
    return all(cache.get(d, {}).get("name") == n for d, n in PROFILES.items()) and all(
        os.path.exists(os.path.join(data_folder, d, "Preferences")) for d in PROFILES)


def profile_paths_ok(read_profile_path):
    """`read_profile_path(profile_directory)` opens chrome://version in that profile over CDP and returns its "Profile Path". Both must end
    in their own folder, or test 13 is scored "environment" (S704)."""
    try:
        return all(str(read_profile_path(d)).rstrip("/").endswith(d) for d in PROFILES)
    except (OSError, RuntimeError, ConnectionError):
        return False
