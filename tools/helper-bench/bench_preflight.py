"""The preflight: eleven checks in a fixed order, one `[ok]` or `[fail]` line each, no secrets, stopping at the first fail with that check's
exit code (S700). `[warn]` lines report a state that does not stop the run."""
import bench_ledger

EXIT_OK, EXIT_FAILED, EXIT_USAGE, EXIT_GRANT, EXIT_KEYCHAIN, EXIT_BUDGET, EXIT_LOCKED, EXIT_KEY, EXIT_ENVIRONMENT = range(9)

REAL_DISPLAY = (3440, 1440)
PRICED_MODEL = "claude-sonnet-5-5"
LOCK_MESSAGE = "the Mac is locked: unlock it over Screen Sharing, then say go again"
GRANT_MESSAGE = ("IronPet Bench lost its Screen Recording or Accessibility grant, or its signature differs from the granted one "
                 "(dev.ironpet.bench). Ask for a grant again; no test was run. On macOS 27.3 the Accessibility grant is under "
                 "System Settings > System & App Protection Override, not under Privacy & Security > Accessibility; Screen Recording "
                 "is under Privacy & Security > Screen & System Audio Recording")


class Env:
    """What the preflight asks of the machine. The runner implements it for the real Mac; the tests implement it with stubs."""
    def lock_held(self): raise NotImplementedError
    def display_size(self): raise NotImplementedError
    def session(self): raise NotImplementedError               # {"locked": bool, "onConsole": bool}
    def key_file(self): raise NotImplementedError              # {"exists", "regular", "owner_ok", "mode"} from stat only
    def app_present(self): raise NotImplementedError
    def requirement_ok(self): raise NotImplementedError
    def start_app(self): raise NotImplementedError             # starts the bench app when it does not run; True when its endpoint answers
    def permissions(self): raise NotImplementedError           # GET /test/desktop/permissions
    def chrome_present(self): raise NotImplementedError
    def profiles_exist(self): raise NotImplementedError
    def voices_present(self): raise NotImplementedError        # None when all are there, else the missing name
    def wavs_present(self): raise NotImplementedError
    def saved_price(self): raise NotImplementedError           # waits up to 60 s for the app's own price fetch; True when the model has a price
    def ledger(self): raise NotImplementedError


def run(env, next_cap, out=print):
    """Returns the exit code of the first failed check, or 0."""
    def fail(name, why, code):
        out(f"[fail] {name}: {why}")
        return code

    if env.lock_held():
        return fail("bench lock", "another benchmark run holds the lock", EXIT_ENVIRONMENT)
    out("[ok] bench lock is free")

    size = env.display_size()
    session = env.session()
    if tuple(size) != REAL_DISPLAY:
        return fail("display", f"the display is {size[0]} x {size[1]}, not the real {REAL_DISPLAY[0]} x {REAL_DISPLAY[1]} one", EXIT_ENVIRONMENT)
    if not session.get("onConsole"):
        return fail("display", "the session is not on the console", EXIT_ENVIRONMENT)
    out(f"[ok] display is {size[0]} x {size[1]} on the console")

    if session.get("locked"):
        return fail("session", LOCK_MESSAGE, EXIT_LOCKED)
    out("[ok] session is not locked")

    key = env.key_file()
    if not key.get("exists"):
        return fail("key file", "the key file is missing", EXIT_KEY)
    if not key.get("regular") or not key.get("owner_ok") or key.get("mode") != 0o600:
        return fail("key file", f"the key file must be a plain file of this user in mode 600, it is mode {key.get('mode', 0):o}", EXIT_KEY)
    out("[ok] key file is mode 600")

    if not env.app_present():
        return fail("bench app", "the bench app is not at its path", EXIT_GRANT)
    if not env.requirement_ok():
        return fail("bench app", "the signature differs from the granted one. " + GRANT_MESSAGE, EXIT_GRANT)
    out("[ok] bench app and its requirement match")

    if not env.start_app():
        return fail("bench app endpoint", "the bench app did not start or its endpoint does not answer", EXIT_ENVIRONMENT)
    out("[ok] bench app endpoint answers")

    grants = env.permissions()
    missing = [name for name, label in (("ax", "Accessibility"), ("screen", "Screen Recording"), ("postEvent", "event posting"))
               if not grants.get(name)]
    if missing:
        return fail("grants", ", ".join(missing) + " not granted. " + GRANT_MESSAGE, EXIT_GRANT)
    if grants.get("screenLocked"):
        return fail("session", LOCK_MESSAGE, EXIT_LOCKED)
    if not grants.get("keyLoaded"):
        return fail("grants", "the app did not load the key from its key file, or the API rejected it", EXIT_KEY)
    calendar = grants.get("calendar", "unknown")
    out(f"[ok] Accessibility, Screen Recording and event posting are granted, the key is loaded, Calendar access is {calendar}")
    if calendar != "fullAccess":
        out(f"[warn] Calendar access is {calendar}: test 9 reads the Bench Meeting event through EventKit in the bench app, and EventKit "
            "needs its own Calendar access (System Settings > Privacy & Security > Calendars, IronPet Bench), which the Screen Recording "
            "and Accessibility grants do not cover. Until it is granted, test 9 is scored environment.")

    if not env.chrome_present() or not env.profiles_exist():
        return fail("chrome", "Chrome or the bench profiles Bench A and Bench B are missing; run bench.py --setup-chrome", EXIT_ENVIRONMENT)
    out("[ok] Chrome and both bench profiles are there")

    absent = env.voices_present()
    if absent:
        return fail("voices", f"the voice {absent} is missing", EXIT_ENVIRONMENT)
    if not env.wavs_present():
        return fail("wavs", "the spoken requests are not made; run bench.py --make-wavs", EXIT_ENVIRONMENT)
    out("[ok] voices and WAV files are there")

    if not env.saved_price():
        return fail("saved price", f"no saved price for {PRICED_MODEL} in the bench root: the helper's money limit would not apply", EXIT_ENVIRONMENT)
    out("[ok] the app has a saved price for " + PRICED_MODEL)

    try:
        bench_ledger.check_gate(env.ledger(), "next", next_cap)
    except bench_ledger.BudgetExceeded as error:
        return fail("budget", str(error), EXIT_BUDGET)
    out("[ok] the budget covers the next test")
    return EXIT_OK
