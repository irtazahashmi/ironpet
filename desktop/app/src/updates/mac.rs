//! macOS: Sparkle, loaded at run time from `Contents/Frameworks/Sparkle.framework` of the app's bundle (`package_mac.sh` puts it there
//! and `sign_mac.sh` signs it). Loading it by path means the app links no Sparkle code and runs without it, for example from
//! `cargo run`, where updates are simply off.
//!
//! Sparkle finds, downloads, verifies the EdDSA signature against `SUPublicEDKey` and installs. The delegate here only answers its two
//! questions: never ask the person about checking (Settings, General, Updates decides, as in the Swift app) and whether an offered update
//! is for this app (`ironpet_shell_core::updates::judge`).

use std::cell::RefCell;
use std::ffi::{c_char, CStr};
use std::path::PathBuf;

use ironpet_shell_core::desktop_settings::DesktopSettings;
use ironpet_shell_core::updates::{judge, Offer, Verdict};
use objc2::rc::Retained;
use objc2::runtime::{AnyClass, AnyObject, Bool, NSObject};
use objc2::{class, define_class, msg_send, DefinedClass};
use objc2_foundation::NSString;

use super::{settings_now, View};
use crate::notifier::Notifier;

struct Ivars {
    /// `CFBundleVersion` of the running app: an update must have a higher build.
    running_build: u64,
    /// The schema of the bundled server's database (`IronPetSchemaVersion`).
    schema: Option<u64>,
}

define_class!(
    /// Sparkle's delegate.
    #[unsafe(super(NSObject))]
    #[name = "IronPetDesktopUpdaterDelegate"]
    #[ivars = Ivars]
    struct Delegate;

    impl Delegate {
        /// Sparkle has downloaded an update and will install it when the app quits. This keeps the block that installs it now, for
        /// "Restart and update". Sparkle allows the block only when the delegate answers YES, as the Swift app does. Sparkle still
        /// installs on quit, and holds further update cycles until then. The block is copied, because Sparkle's is valid only
        /// during this call.
        #[unsafe(method(updater:willInstallUpdateOnQuit:immediateInstallationBlock:))]
        fn will_install_on_quit(&self, _updater: *mut AnyObject, item: *mut AnyObject, block: &block2::DynBlock<dyn Fn()>) -> Bool {
            let version = offer_of(item).version;
            READY.with(|r| *r.borrow_mut() = Some(Ready { version, install: block.copy() }));
            Bool::YES
        }

        /// Settings, General, Updates is where the person chooses, so Sparkle never asks on its own.
        #[unsafe(method(updaterShouldPromptForPermissionToCheckForUpdates:))]
        fn should_prompt(&self, _updater: *mut AnyObject) -> Bool {
            Bool::NO
        }

        /// Refuses an update that is not this app's: another app's archive, an older database schema, or a build that is not newer.
        /// Sparkle shows the error's text and installs nothing.
        #[unsafe(method(updater:shouldProceedWithUpdate:updateCheck:error:))]
        fn should_proceed(&self, _updater: *mut AnyObject, item: *mut AnyObject, _check: isize, error: *mut *mut AnyObject) -> Bool {
            let offer = offer_of(item);
            let ivars = self.ivars();
            match judge(&offer, ivars.running_build, ivars.schema) {
                Verdict::Accept => Bool::YES,
                Verdict::Refuse(message) => {
                    if !error.is_null() {
                        // SAFETY: Sparkle passes the address of an NSError pointer to fill, or null.
                        unsafe { *error = make_error(&message) };
                    }
                    Bool::NO
                }
            }
        }
    }
);

impl Delegate {
    fn new(running_build: u64, schema: Option<u64>) -> Retained<Self> {
        use objc2::AnyThread;
        let this = Self::alloc().set_ivars(Ivars { running_build, schema });
        // SAFETY: NSObject's designated initializer.
        unsafe { msg_send![super(this), init] }
    }
}

/// The text of an NSString, or None for nil.
fn text_of(object: *mut AnyObject) -> Option<String> {
    if object.is_null() {
        return None;
    }
    // SAFETY: `object` is an NSString answered by Sparkle's item, valid for this call.
    let bytes: *const c_char = unsafe { msg_send![object, UTF8String] };
    // SAFETY: UTF8String is a NUL-terminated string that lives as long as the object.
    (!bytes.is_null()).then(|| unsafe { CStr::from_ptr(bytes) }.to_string_lossy().into_owned())
}

/// What Sparkle's appcast item says: the enclosure address, `sparkle:version`, `ironpet:schemaVersion` and the displayed version.
fn offer_of(item: *mut AnyObject) -> Offer {
    if item.is_null() {
        return Offer { enclosure_url: String::new(), build: None, schema: None, version: String::new() };
    }
    // SAFETY: `item` is a SUAppcastItem, valid for this call, and each selector is in its public interface.
    unsafe {
        let url: *mut AnyObject = msg_send![item, fileURL];
        let address: *mut AnyObject = if url.is_null() { std::ptr::null_mut() } else { msg_send![url, absoluteString] };
        let build: *mut AnyObject = msg_send![item, versionString];
        let version: *mut AnyObject = msg_send![item, displayVersionString];
        let properties: *mut AnyObject = msg_send![item, propertiesDictionary];
        let key = NSString::from_str("ironpet:schemaVersion");
        let schema: *mut AnyObject = if properties.is_null() { std::ptr::null_mut() } else { msg_send![properties, objectForKey: &*key] };
        Offer {
            enclosure_url: text_of(address).unwrap_or_default(),
            build: text_of(build).and_then(|t| t.trim().parse().ok()),
            schema: text_of(schema).and_then(|t| t.trim().parse().ok()),
            version: text_of(version).unwrap_or_default(),
        }
    }
}

/// An NSError whose description is `message`, which Sparkle shows to the person. Autoreleased, as Sparkle's out parameter expects.
fn make_error(message: &str) -> *mut AnyObject {
    let text = NSString::from_str(message);
    let key = NSString::from_str("NSLocalizedDescription");
    let domain = NSString::from_str("ai.ironpet.desktop.update");
    // SAFETY: plain Foundation class methods with valid arguments.
    unsafe {
        let info: Retained<AnyObject> = msg_send![class!(NSDictionary), dictionaryWithObject: &*text, forKey: &*key];
        let error: Retained<AnyObject> = msg_send![class!(NSError), errorWithDomain: &*domain, code: 1isize, userInfo: &*info];
        Retained::autorelease_ptr(error)
    }
}

fn bundle_string(key: &str) -> Option<String> {
    let key = NSString::from_str(key);
    // SAFETY: `mainBundle` and `objectForInfoDictionaryKey:` are plain Foundation calls.
    unsafe {
        let bundle: *mut AnyObject = msg_send![class!(NSBundle), mainBundle];
        let value: *mut AnyObject = msg_send![bundle, objectForInfoDictionaryKey: &*key];
        if value.is_null() {
            return None;
        }
        let is_string: Bool = msg_send![value, isKindOfClass: class!(NSString)];
        is_string.as_bool().then(|| text_of(value)).flatten()
    }
}

struct Running {
    controller: Retained<AnyObject>,
    /// Kept alive: Sparkle holds its delegate weakly.
    _delegate: Retained<Delegate>,
}

/// A downloaded update: its version and the block that installs it and relaunches.
struct Ready {
    version: String,
    install: block2::RcBlock<dyn Fn()>,
}

thread_local! {
    /// The update that waits for a restart. Main thread only, like `RUNNING`.
    static READY: RefCell<Option<Ready>> = const { RefCell::new(None) };
    /// Sparkle is started and used on the main thread only.
    static RUNNING: RefCell<Option<Running>> = const { RefCell::new(None) };
    static OFF: RefCell<Option<String>> = const { RefCell::new(None) };
}

fn framework_path() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    if !ironpet_shell_core::login_item::in_app_bundle(&exe) {
        return None;
    }
    // <name>.app/Contents/MacOS/<program> -> <name>.app/Contents/Frameworks/Sparkle.framework
    Some(exe.parent()?.parent()?.join("Frameworks").join("Sparkle.framework"))
}

/// Why updates are off for this build, or None to start Sparkle.
fn start_sparkle() -> Result<Running, String> {
    let framework = framework_path().ok_or("This copy does not run from the app, so it does not update itself.")?;
    if bundle_string("SUPublicEDKey").is_none_or(|k| k.trim().is_empty()) {
        return Err("This build has no update signing key, so it does not update itself.".into());
    }
    let build = bundle_string("CFBundleVersion").and_then(|b| b.trim().parse::<u64>().ok()).ok_or("The app's build number is missing.")?;
    let schema = bundle_string("IronPetSchemaVersion").and_then(|s| s.trim().parse::<u64>().ok());
    let path = NSString::from_str(&framework.to_string_lossy());
    // SAFETY: NSBundle calls with a valid path string. Loading the framework registers Sparkle's classes with the runtime.
    let loaded: bool = unsafe {
        let bundle: *mut AnyObject = msg_send![class!(NSBundle), bundleWithPath: &*path];
        if bundle.is_null() {
            false
        } else {
            let ok: Bool = msg_send![bundle, load];
            ok.as_bool()
        }
    };
    if !loaded {
        return Err("Sparkle.framework is missing from the app, so it does not update itself.".into());
    }
    let class = AnyClass::get(c"SPUStandardUpdaterController").ok_or("Sparkle.framework has no SPUStandardUpdaterController.")?;
    let delegate = Delegate::new(build, schema);
    // SAFETY: SPUStandardUpdaterController's documented initializer. Sparkle starts only after `startUpdater`, so the two settings
    // are in place before its first check. The delegate outlives the controller (both are kept in `Running`).
    let controller: Retained<AnyObject> = unsafe {
        let allocated: *mut AnyObject = msg_send![class, alloc];
        let nil: *mut AnyObject = std::ptr::null_mut();
        let controller: *mut AnyObject = msg_send![allocated, initWithStartingUpdater: Bool::NO, updaterDelegate: &*delegate, userDriverDelegate: nil];
        Retained::from_raw(controller).ok_or("Sparkle could not make its updater.")?
    };
    let running = Running { controller, _delegate: delegate };
    set_switches(&running, &settings_now());
    // SAFETY: the controller is a SPUStandardUpdaterController.
    unsafe {
        let _: () = msg_send![&*running.controller, startUpdater];
    }
    Ok(running)
}

fn set_switches(running: &Running, settings: &DesktopSettings) {
    let check = !settings.updates_off;
    let download = check && !settings.updates_install_off;
    // SAFETY: `updater` is the controller's SPUUpdater, and both setters take a BOOL.
    unsafe {
        let updater: *mut AnyObject = msg_send![&*running.controller, updater];
        if updater.is_null() {
            return;
        }
        let _: () = msg_send![updater, setAutomaticallyChecksForUpdates: Bool::new(check)];
        let _: () = msg_send![updater, setAutomaticallyDownloadsUpdates: Bool::new(download)];
    }
}

/// Starts Sparkle on the main thread, before the menu is built. A build that cannot update says why in Settings.
pub fn start(_notifier: Notifier) {
    match start_sparkle() {
        Ok(running) => RUNNING.with(|r| *r.borrow_mut() = Some(running)),
        Err(reason) => OFF.with(|o| *o.borrow_mut() = Some(reason)),
    }
}

pub fn view() -> View {
    let version = bundle_string("CFBundleShortVersionString").unwrap_or_default();
    let running = RUNNING.with(|r| r.borrow().is_some());
    let off = if running { None } else { Some(OFF.with(|o| o.borrow().clone()).unwrap_or_else(|| "Updates have not started.".into())) };
    let ready = READY.with(|r| r.borrow().as_ref().map(|r| r.version.clone()));
    View::Sparkle { version, off, ready }
}

/// "Restart and update": runs Sparkle's block once. It installs the downloaded update, quits the app through `NSApp` and opens the
/// new version. Nothing happens when no update is ready.
pub fn install_now() {
    // Taken out first, so a second press cannot run it again and the call runs with no borrow held.
    let ready = READY.with(|r| r.borrow_mut().take());
    if let Some(ready) = ready {
        ready.install.call(());
    }
}

/// Applies the two switches of Settings. Sparkle keeps its own copy in the app's defaults, which this overwrites at every change.
pub fn apply(settings: &DesktopSettings) {
    RUNNING.with(|r| {
        if let Some(running) = r.borrow().as_ref() {
            set_switches(running, settings);
        }
    });
}

/// "Check for Updates...": Sparkle shows its own window with the version, the notes and Install Update.
pub fn check_now() {
    RUNNING.with(|r| {
        if let Some(running) = r.borrow().as_ref() {
            // SAFETY: `checkForUpdates:` takes the sender, which may be nil.
            unsafe {
                let nil: *mut AnyObject = std::ptr::null_mut();
                let _: () = msg_send![&*running.controller, checkForUpdates: nil];
            }
        }
    });
}

/// The end-to-end check's "Check for Updates...": asks Sparkle for a check without its window. With automatic downloads on, Sparkle
/// downloads the update and calls the delegate's `updater:willInstallUpdateOnQuit:immediateInstallationBlock:`, which fills `READY`.
/// `check_now` would open Sparkle's window and wait for a click.
#[cfg(feature = "e2e-hooks")]
pub fn check_in_background() {
    RUNNING.with(|r| {
        if let Some(running) = r.borrow().as_ref() {
            // SAFETY: `updater` is the controller's SPUUpdater, and `checkForUpdatesInBackground` takes no argument.
            unsafe {
                let updater: *mut AnyObject = msg_send![&*running.controller, updater];
                if !updater.is_null() {
                    let _: () = msg_send![updater, checkForUpdatesInBackground];
                }
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dictionary() -> Retained<AnyObject> {
        // SAFETY: a plain Foundation class method.
        unsafe { msg_send![class!(NSMutableDictionary), dictionary] }
    }

    fn put(dictionary: &AnyObject, key: &str, value: &AnyObject) {
        let key = NSString::from_str(key);
        // SAFETY: NSMutableDictionary's setter with an NSString key.
        unsafe {
            let _: () = msg_send![dictionary, setObject: value, forKey: &*key];
        }
    }

    /// A Sparkle appcast item as Sparkle itself parses one, with the fields this app reads.
    fn item(archive: &str, build: &str, schema: &str) -> Option<Retained<AnyObject>> {
        let class = AnyClass::get(c"SUAppcastItem")?;
        let enclosure = dictionary();
        let url = NSString::from_str(&format!("https://github.com/irtazahashmi/ironpet/releases/download/v1.3.0/{archive}"));
        put(&enclosure, "url", &url);
        put(&enclosure, "length", &NSString::from_str("100"));
        put(&enclosure, "type", &NSString::from_str("application/octet-stream"));
        put(&enclosure, "sparkle:edSignature", &NSString::from_str("c2lnbmF0dXJl"));
        let root = dictionary();
        put(&root, "enclosure", &enclosure);
        put(&root, "title", &NSString::from_str("IronPet Desktop 1.3.0"));
        put(&root, "sparkle:version", &NSString::from_str(build));
        put(&root, "sparkle:shortVersionString", &NSString::from_str("1.3.0"));
        put(&root, "ironpet:schemaVersion", &NSString::from_str(schema));
        // SAFETY: SUAppcastItem's deprecated but public initializer, which a test may use; its failure out parameter may be nil.
        unsafe {
            let allocated: *mut AnyObject = msg_send![class, alloc];
            let reason: *mut *mut AnyObject = std::ptr::null_mut();
            let made: *mut AnyObject = msg_send![allocated, initWithDictionary: &*root, failureReason: reason];
            Retained::from_raw(made)
        }
    }

    fn load_sparkle() -> bool {
        let Some(path) = std::env::var_os("IRONPET_SPARKLE_FRAMEWORK") else { return false };
        let path = NSString::from_str(&path.to_string_lossy());
        // SAFETY: NSBundle calls with a valid path string.
        unsafe {
            let bundle: *mut AnyObject = msg_send![class!(NSBundle), bundleWithPath: &*path];
            let ok: Bool = msg_send![bundle, load];
            !bundle.is_null() && ok.as_bool()
        }
    }

    /// The selectors this file sends are plain strings to the compiler. With the real Sparkle.framework (`IRONPET_SPARKLE_FRAMEWORK`, a
    /// path to it) this checks them: the item is read, and the delegate accepts the desktop archive and refuses a Swift archive, an older
    /// schema and a build that is not higher, with an NSError to show.
    #[test]
    fn the_delegate_reads_a_real_sparkle_item() {
        if !load_sparkle() {
            eprintln!("skipped: set IRONPET_SPARKLE_FRAMEWORK to Sparkle.framework to run this test");
            return;
        }
        let good = item("IronPet-Desktop-1.3.0.zip", "78", "7").expect("Sparkle made no item");
        let offer = offer_of(Retained::as_ptr(&good) as *mut AnyObject);
        assert_eq!(offer.enclosure_url, "https://github.com/irtazahashmi/ironpet/releases/download/v1.3.0/IronPet-Desktop-1.3.0.zip");
        assert_eq!((offer.build, offer.schema, offer.version.as_str()), (Some(78), Some(7), "1.3.0"));

        let delegate = Delegate::new(77, Some(7));
        let ask = |item: &AnyObject| -> (bool, Option<String>) {
            let mut error: *mut AnyObject = std::ptr::null_mut();
            let nil: *mut AnyObject = std::ptr::null_mut();
            // SAFETY: the method's selector and types are the ones `define_class!` registered.
            let proceed: Bool = unsafe { msg_send![&*delegate, updater: nil, shouldProceedWithUpdate: item, updateCheck: 0isize, error: &mut error] };
            let text = (!error.is_null()).then(|| {
                // SAFETY: `error` is the NSError the delegate made.
                let description: *mut AnyObject = unsafe { msg_send![error, localizedDescription] };
                text_of(description).unwrap_or_default()
            });
            (proceed.as_bool(), text)
        };
        assert_eq!(ask(&good), (true, None));
        let (proceed, text) = ask(&item("IronPet-1.3.0.zip", "99", "7").unwrap());
        assert!(!proceed && text.is_some_and(|t| t.contains("not for IronPet Desktop")), "a Swift archive was taken");
        let (proceed, text) = ask(&item("IronPet-Desktop-1.3.0.zip", "78", "6").unwrap());
        assert!(!proceed && text.is_some_and(|t| t.contains("older than the data")), "an older schema was taken");
        let (proceed, _) = ask(&item("IronPet-Desktop-1.3.0.zip", "77", "7").unwrap());
        assert!(!proceed, "a build that is not higher was taken");
        // An update that was downloaded: the delegate keeps Sparkle's block, answers YES, and "Restart and update" runs the block once.
        assert!(matches!(view(), View::Sparkle { ready: None, .. }));
        let runs = std::rc::Rc::new(std::cell::Cell::new(0));
        let counter = runs.clone();
        let block = block2::RcBlock::new(move || counter.set(counter.get() + 1));
        let nil: *mut AnyObject = std::ptr::null_mut();
        // SAFETY: the method's selector and types are the ones `define_class!` registered.
        let on_quit: Bool = unsafe {
            msg_send![&*delegate, updater: nil, willInstallUpdateOnQuit: Retained::as_ptr(&good) as *mut AnyObject, immediateInstallationBlock: &*block]
        };
        assert!(on_quit.as_bool(), "Sparkle only allows the install block when the delegate answers YES");
        drop(block);
        assert!(matches!(view(), View::Sparkle { ready: Some(v), .. } if v == "1.3.0"));
        install_now();
        install_now();
        assert_eq!(runs.get(), 1, "the block did not run exactly once");
        assert!(matches!(view(), View::Sparkle { ready: None, .. }));
        // SAFETY: the selector answers a BOOL and takes the updater, which the delegate ignores.
        let prompts: Bool = unsafe { msg_send![&*delegate, updaterShouldPromptForPermissionToCheckForUpdates: std::ptr::null_mut::<AnyObject>()] };
        assert!(!prompts.as_bool(), "Sparkle would ask the person about checking");

        // The controller and the two switches, without starting it: nothing is checked or downloaded.
        let class = AnyClass::get(c"SPUStandardUpdaterController").expect("no SPUStandardUpdaterController");
        // SAFETY: the same calls as `start_sparkle`, except that Sparkle is not started.
        let controller: Retained<AnyObject> = unsafe {
            let allocated: *mut AnyObject = msg_send![class, alloc];
            let nil: *mut AnyObject = std::ptr::null_mut();
            let made: *mut AnyObject = msg_send![allocated, initWithStartingUpdater: Bool::NO, updaterDelegate: &*delegate, userDriverDelegate: nil];
            Retained::from_raw(made).expect("no controller")
        };
        let running = Running { controller, _delegate: delegate };
        let read = |selector_check: fn(*mut AnyObject) -> bool| {
            // SAFETY: `updater` answers the controller's SPUUpdater.
            let updater: *mut AnyObject = unsafe { msg_send![&*running.controller, updater] };
            selector_check(updater)
        };
        let checks = |updater: *mut AnyObject| -> bool {
            // SAFETY: a BOOL property of SPUUpdater.
            let on: Bool = unsafe { msg_send![updater, automaticallyChecksForUpdates] };
            on.as_bool()
        };
        let downloads = |updater: *mut AnyObject| -> bool {
            // SAFETY: a BOOL property of SPUUpdater.
            let on: Bool = unsafe { msg_send![updater, automaticallyDownloadsUpdates] };
            on.as_bool()
        };
        set_switches(&running, &DesktopSettings { updates_off: true, ..DesktopSettings::default() });
        assert!(!read(checks) && !read(downloads), "updates_off did not turn both off");
        set_switches(&running, &DesktopSettings { updates_install_off: true, ..DesktopSettings::default() });
        assert!(read(checks) && !read(downloads), "updates_install_off did not turn only the download off");
        set_switches(&running, &DesktopSettings::default());
        assert!(read(checks) && read(downloads), "the default is not both on");
        // The end-to-end check sends `checkForUpdatesInBackground`, which only the real SPUUpdater can answer.
        // SAFETY: `updater` answers the controller's SPUUpdater, and `respondsToSelector:` answers a BOOL for any object.
        let responds: Bool = unsafe {
            let updater: *mut AnyObject = msg_send![&*running.controller, updater];
            msg_send![updater, respondsToSelector: objc2::sel!(checkForUpdatesInBackground)]
        };
        assert!(responds.as_bool(), "SPUUpdater has no checkForUpdatesInBackground");
    }
}
