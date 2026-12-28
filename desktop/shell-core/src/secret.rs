//! Keeps the pairing token. On macOS it is an item of this app in the Keychain, on Linux an item in the Secret Service. On Windows
//! the token stays in the pairing file, encrypted with DPAPI for the current user, so the file is useless to another account or
//! another PC. Linux without a Secret Service keeps the token in the file with mode 0600, as an older build did everywhere.

use std::io;
use std::sync::Mutex;

/// A way to turn the token into bytes that are safe to leave on disk.
pub trait Protector: Send + Sync {
    /// False when the store should write the token as plain text (and rely on file permissions).
    fn encrypts(&self) -> bool;
    fn protect(&self, plain: &[u8]) -> io::Result<Vec<u8>>;
    fn unprotect(&self, data: &[u8]) -> io::Result<Vec<u8>>;
}

/// No encryption. The file mode is the protection.
pub struct Plain;

impl Protector for Plain {
    fn encrypts(&self) -> bool {
        false
    }
    fn protect(&self, plain: &[u8]) -> io::Result<Vec<u8>> {
        Ok(plain.to_vec())
    }
    fn unprotect(&self, data: &[u8]) -> io::Result<Vec<u8>> {
        Ok(data.to_vec())
    }
}

/// How the pairing token is kept.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TokenKeeping {
    /// An item of this app in the macOS Keychain.
    Keychain,
    /// An item in the Secret Service of the Linux session.
    SecretService,
    /// In the pairing file, encrypted with DPAPI.
    Dpapi,
    /// In the pairing file with mode 0600. `reason` is why no store is used.
    File { reason: FileReason },
    /// The file still holds a plain token and a store is available. The move into the store failed or has not run yet.
    MovePending,
}

/// Why the token is in a file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FileReason {
    /// Linux with no Secret Service on the session bus.
    NoSecretService,
    /// A store that keeps the token in the file for no stated reason (tests and tools).
    Plain,
}

impl TokenKeeping {
    /// The `token_in` value of the pairing file, or `None` when the file holds the token.
    pub fn token_in(&self) -> Option<&'static str> {
        match self {
            Self::Keychain => Some("keychain"),
            Self::SecretService => Some("secret_service"),
            _ => None,
        }
    }

    /// The name of the store as a person reads it.
    pub fn store_name(&self) -> &'static str {
        match self {
            Self::Keychain => "Keychain",
            Self::SecretService => "Secret Service",
            Self::Dpapi => "Windows data protection",
            Self::File { .. } | Self::MovePending => "pairing file",
        }
    }

    /// The line Settings shows under the "On this computer" servers, about their environment values. `MovePending` names no store
    /// here, because the variant does not know it. `values_move_pending` gives the full line.
    pub fn values_description(&self) -> String {
        match self {
            Self::Keychain => "Environment values are in the Keychain.".into(),
            Self::SecretService => "Environment values are in the Secret Service.".into(),
            Self::Dpapi => "Environment values are in a file, encrypted for your Windows account.".into(),
            Self::File { reason: FileReason::NoSecretService } => {
                "Environment values are in a file only your user can read, because no Secret Service is running.".into()
            }
            Self::File { reason: FileReason::Plain } => "Environment values are in a file only your user can read.".into(),
            Self::MovePending => Self::values_move_pending(&Self::MovePending),
        }
    }

    /// The line when some environment values are still in the file and `store` is available.
    pub fn values_move_pending(store: &TokenKeeping) -> String {
        let name = match store {
            Self::MovePending => "secure store",
            other => other.store_name(),
        };
        format!("Environment values are still in a file. Moving them to the {name} failed, and the app tries again at the next start.")
    }

    /// The line Settings shows under the server rows.
    pub fn description(&self) -> String {
        match self {
            Self::Keychain => "The pairing token is in the Keychain.".into(),
            Self::SecretService => "The pairing token is in the Secret Service.".into(),
            Self::Dpapi => "The pairing token is in a file, encrypted for your Windows account.".into(),
            Self::File { reason: FileReason::NoSecretService } => {
                "The pairing token is in a file only your user can read, because no Secret Service is running.".into()
            }
            Self::File { reason: FileReason::Plain } => "The pairing token is in a file only your user can read.".into(),
            Self::MovePending => {
                "The pairing token is still in the pairing file. Moving it to the secure store failed, and the app tries again at the next start.".into()
            }
        }
    }
}

/// Why a store did not do what was asked. The texts hold the system's own status or message, never the secret.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StoreError {
    /// The store is locked and the person did not unlock it.
    Locked(String),
    /// The store refused access to this app.
    Refused(String),
    /// The store is missing, did not answer, or failed.
    Unavailable(String),
}

impl StoreError {
    pub fn reason(&self) -> &str {
        match self {
            Self::Locked(r) | Self::Refused(r) | Self::Unavailable(r) => r,
        }
    }

    /// The line the app shows when the stored pairing cannot be read. The pairing stays, and the next start tries again.
    pub fn start_notice(&self, store: &str) -> String {
        match self {
            Self::Locked(r) | Self::Refused(r) => {
                format!("The pairing token is in the {store}, which is locked or refused access: {r}. The pairing is kept. Unlock it and try again.")
            }
            Self::Unavailable(r) => format!("The pairing token is in the {store}, which cannot be reached: {r}. The pairing is kept. Try again."),
        }
    }
}

impl std::fmt::Display for StoreError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Locked(r) => write!(f, "locked: {r}"),
            Self::Refused(r) => write!(f, "refused: {r}"),
            Self::Unavailable(r) => write!(f, "unavailable: {r}"),
        }
    }
}

impl std::error::Error for StoreError {}

/// Where the token of one pairing lives. `account` is the device id.
pub trait SecretStore: Send + Sync {
    fn kind(&self) -> TokenKeeping;
    fn put(&self, account: &str, secret: &str) -> Result<(), StoreError>;
    /// `Ok(None)` when there is no item for `account`.
    fn get(&self, account: &str) -> Result<Option<String>, StoreError>;
    /// Deleting an item that is not there is not an error.
    fn delete(&self, account: &str) -> Result<(), StoreError>;
    /// The file holds the token, so the store is not asked for it.
    fn in_file(&self) -> bool {
        self.kind().token_in().is_none()
    }
    /// The protector for the token in the file. Only a store that keeps the token in the file has one.
    fn protector(&self) -> Option<&dyn Protector> {
        None
    }
}

/// A store that several owners share, so a test keeps a handle on the store that a `LocalStore` or `PairingStore` owns.
impl<T: SecretStore + ?Sized> SecretStore for std::sync::Arc<T> {
    fn kind(&self) -> TokenKeeping {
        (**self).kind()
    }
    fn put(&self, account: &str, secret: &str) -> Result<(), StoreError> {
        (**self).put(account, secret)
    }
    fn get(&self, account: &str) -> Result<Option<String>, StoreError> {
        (**self).get(account)
    }
    fn delete(&self, account: &str) -> Result<(), StoreError> {
        (**self).delete(account)
    }
    fn in_file(&self) -> bool {
        (**self).in_file()
    }
    fn protector(&self) -> Option<&dyn Protector> {
        (**self).protector()
    }
}

/// Keeps the token in the pairing file, as DPAPI does on Windows and as the file with mode 0600 does elsewhere.
pub struct FileStore {
    protector: Box<dyn Protector>,
    kind: TokenKeeping,
}

impl FileStore {
    pub fn new(protector: Box<dyn Protector>, kind: TokenKeeping) -> Self {
        Self { protector, kind }
    }

    pub fn plain(reason: FileReason) -> Self {
        Self::new(Box::new(Plain), TokenKeeping::File { reason })
    }
}

impl SecretStore for FileStore {
    fn kind(&self) -> TokenKeeping {
        self.kind.clone()
    }
    fn put(&self, _: &str, _: &str) -> Result<(), StoreError> {
        Ok(())
    }
    fn get(&self, _: &str) -> Result<Option<String>, StoreError> {
        Ok(None)
    }
    fn delete(&self, _: &str) -> Result<(), StoreError> {
        Ok(())
    }
    fn protector(&self) -> Option<&dyn Protector> {
        Some(&*self.protector)
    }
}

/// A store in memory, with a switch for each way a real store fails. For tests on every platform.
#[derive(Default)]
pub struct MemoryStore {
    items: Mutex<std::collections::HashMap<String, String>>,
    fail: Mutex<Option<StoreError>>,
    fail_delete: Mutex<Option<StoreError>>,
    service: bool,
}

impl MemoryStore {
    pub fn new() -> Self {
        Self::default()
    }

    /// A store that reports itself as the Secret Service.
    pub fn secret_service() -> Self {
        Self { service: true, ..Self::default() }
    }

    /// Every put, get and delete fails with `error` until `None`.
    pub fn fail_with(&self, error: Option<StoreError>) {
        *self.fail.lock().unwrap() = error;
    }

    /// Only delete fails with `error`.
    pub fn fail_delete_with(&self, error: Option<StoreError>) {
        *self.fail_delete.lock().unwrap() = error;
    }

    pub fn accounts(&self) -> Vec<String> {
        let mut accounts: Vec<String> = self.items.lock().unwrap().keys().cloned().collect();
        accounts.sort();
        accounts
    }

    pub fn peek(&self, account: &str) -> Option<String> {
        self.items.lock().unwrap().get(account).cloned()
    }

    /// Puts an item without going through `fail_with`.
    pub fn seed(&self, account: &str, secret: &str) {
        self.items.lock().unwrap().insert(account.to_string(), secret.to_string());
    }

    fn check(&self) -> Result<(), StoreError> {
        match self.fail.lock().unwrap().clone() {
            Some(e) => Err(e),
            None => Ok(()),
        }
    }
}

impl SecretStore for MemoryStore {
    fn kind(&self) -> TokenKeeping {
        if self.service {
            TokenKeeping::SecretService
        } else {
            TokenKeeping::Keychain
        }
    }
    fn put(&self, account: &str, secret: &str) -> Result<(), StoreError> {
        self.check()?;
        self.seed(account, secret);
        Ok(())
    }
    fn get(&self, account: &str) -> Result<Option<String>, StoreError> {
        self.check()?;
        Ok(self.peek(account))
    }
    fn delete(&self, account: &str) -> Result<(), StoreError> {
        self.check()?;
        if let Some(e) = self.fail_delete.lock().unwrap().clone() {
            return Err(e);
        }
        self.items.lock().unwrap().remove(account);
        Ok(())
    }
}

/// The service name of the Keychain items and the `kind` attribute of the Secret Service items of the pairing.
pub const SERVICE: &str = "ironpet.desktop-pairing";

/// The start of the account of an environment-values item of a connection on this computer. The pairing token's account is a device id.
pub const CONNECTION_ACCOUNT_PREFIX: &str = "device-connection:";

/// The account of the environment values of the local server `id`.
pub fn connection_account(id: &str) -> String {
    format!("{CONNECTION_ACCOUNT_PREFIX}{id}")
}

/// The store of this platform: the Keychain on macOS, the Secret Service on Linux when one runs, DPAPI on Windows. This is the only
/// place that reaches the default keychain or the session bus, and only app code calls it, never a test.
pub fn system_store() -> Box<dyn SecretStore> {
    #[cfg(target_os = "macos")]
    {
        Box::new(keychain::Keychain::system())
    }
    #[cfg(target_os = "linux")]
    {
        // One probe per process, so a Settings page that asks again does not wait for the bus again.
        static RUNNING: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
        if *RUNNING.get_or_init(|| secret_service::SecretService::probe().is_ok()) {
            Box::new(secret_service::SecretService::new())
        } else {
            Box::new(FileStore::plain(FileReason::NoSecretService))
        }
    }
    #[cfg(windows)]
    {
        Box::new(FileStore::new(Box::new(dpapi::Dpapi), TokenKeeping::Dpapi))
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
    {
        Box::new(FileStore::plain(FileReason::Plain))
    }
}

/// The SHA-256 of a token as hex, for a check that two tokens are the same without printing either.
pub fn sha256_hex(text: &str) -> String {
    use sha2::{Digest, Sha256};
    to_hex(&Sha256::digest(text.as_bytes()))
}

pub fn to_hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

pub fn from_hex(text: &str) -> Option<Vec<u8>> {
    if text.len() & 1 == 1 || !text.is_ascii() {
        return None;
    }
    (0..text.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&text[i..i + 2], 16).ok())
        .collect()
}

/// Whether the text of a Secret Service connection error means no service runs: no session bus, no owner of
/// `org.freedesktop.secrets` and nothing to start it. A locked or refusing service gives other texts, and those are not "not running".
pub fn secret_service_not_running(error: &str) -> bool {
    [
        "ServiceUnknown",
        "NameHasNoOwner",
        "was not provided by any .service files",
        "DBUS_SESSION_BUS_ADDRESS",
        "No such file or directory",
        "Connection refused",
        "no session bus",
    ]
    .iter()
    .any(|needle| error.contains(needle))
}

#[cfg(target_os = "macos")]
pub mod keychain {
    use security_framework::base::Error as SfError;
    use security_framework::os::macos::keychain::SecKeychain;

    use super::{SecretStore, StoreError, TokenKeeping, SERVICE};

    /// The environment variable that points an e2e or test build at another keychain file (a throwaway one for a check).
    pub const KEYCHAIN_ENV: &str = "IRONPET_DESKTOP_KEYCHAIN";

    const ITEM_NOT_FOUND: i32 = -25300;
    const INTERACTION_NOT_ALLOWED: i32 = -25308;
    const USER_CANCELED: i32 = -128;
    const AUTH_FAILED: i32 = -25293;

    /// Generic password items of this app in a macOS keychain, through the legacy keychain API. An item gets the default access:
    /// only the app that made it reads it without a prompt.
    pub struct Keychain {
        keychain: Result<SecKeychain, StoreError>,
    }

    impl Keychain {
        /// The default keychain. In an `e2e-hooks` or test build, the keychain named by `IRONPET_DESKTOP_KEYCHAIN` when it is set. A
        /// release build ignores the variable.
        pub fn system() -> Self {
            #[cfg(any(test, feature = "e2e-hooks"))]
            let named = std::env::var_os(KEYCHAIN_ENV).filter(|v| !v.is_empty());
            #[cfg(not(any(test, feature = "e2e-hooks")))]
            let named: Option<std::ffi::OsString> = None;
            let keychain = match named {
                Some(path) => SecKeychain::open(path),
                None => SecKeychain::default(),
            };
            Self { keychain: keychain.map_err(|e| map(&e)) }
        }

        pub fn with_keychain(keychain: SecKeychain) -> Self {
            Self { keychain: Ok(keychain) }
        }

        fn keychain(&self) -> Result<&SecKeychain, StoreError> {
            self.keychain.as_ref().map_err(Clone::clone)
        }
    }

    /// Turns the keychain's own prompts off for the rest of this process, so a locked keychain gives an error and not a dialog. The
    /// end-to-end build calls this, because nobody is there to answer.
    pub fn disable_user_interaction_for_good() {
        if let Ok(lock) = SecKeychain::disable_user_interaction() {
            std::mem::forget(lock);
        }
    }

    fn map(error: &SfError) -> StoreError {
        let code = error.code();
        let text = format!("{} (status {code})", error.message().unwrap_or_else(|| "Keychain error".into()));
        match code {
            INTERACTION_NOT_ALLOWED => StoreError::Locked(text),
            USER_CANCELED | AUTH_FAILED => StoreError::Refused(text),
            _ => StoreError::Unavailable(text),
        }
    }

    impl SecretStore for Keychain {
        fn kind(&self) -> TokenKeeping {
            TokenKeeping::Keychain
        }

        fn put(&self, account: &str, secret: &str) -> Result<(), StoreError> {
            self.keychain()?.set_generic_password(SERVICE, account, secret.as_bytes()).map_err(|e| map(&e))
        }

        fn get(&self, account: &str) -> Result<Option<String>, StoreError> {
            match self.keychain()?.find_generic_password(SERVICE, account) {
                Ok((password, _)) => String::from_utf8(password.to_owned())
                    .map(Some)
                    .map_err(|_| StoreError::Unavailable("the item is not text".into())),
                Err(e) if e.code() == ITEM_NOT_FOUND => Ok(None),
                Err(e) => Err(map(&e)),
            }
        }

        fn delete(&self, account: &str) -> Result<(), StoreError> {
            let keychain = self.keychain()?;
            let item = match keychain.find_generic_password(SERVICE, account) {
                Ok((_, item)) => item,
                Err(e) if e.code() == ITEM_NOT_FOUND => return Ok(()),
                Err(e) => return Err(map(&e)),
            };
            item.delete();
            // `delete` reports nothing, so look again.
            match keychain.find_generic_password(SERVICE, account) {
                Err(e) if e.code() == ITEM_NOT_FOUND => Ok(()),
                Err(e) => Err(map(&e)),
                Ok(_) => Err(StoreError::Unavailable("the Keychain item could not be deleted".into())),
            }
        }
    }
}

#[cfg(target_os = "linux")]
pub mod secret_service {
    use std::collections::HashMap;
    use std::sync::mpsc;
    use std::time::Duration;

    use oo7::dbus::{Collection, Error as DbusError, Service, ServiceError};

    use super::{secret_service_not_running, SecretStore, StoreError, TokenKeeping, CONNECTION_ACCOUNT_PREFIX};

    const PAIRING_LABEL: &str = "IronPet pairing token";
    const CONNECTION_LABEL: &str = "IronPet connection values";

    /// The label of the item of `account`.
    pub fn label(account: &str) -> &'static str {
        if account.starts_with(CONNECTION_ACCOUNT_PREFIX) {
            CONNECTION_LABEL
        } else {
            PAIRING_LABEL
        }
    }

    /// Items of this app in the default collection of the Secret Service, over an encrypted session. The caller is synchronous, so
    /// each call runs on its own thread and gives up after `timeout`, which keeps a hung bus from freezing the start. A locked
    /// collection gets an unlock prompt, and the person has `unlock_timeout` to answer it.
    pub struct SecretService {
        timeout: Duration,
        unlock_timeout: Duration,
    }

    impl SecretService {
        pub fn new() -> Self {
            Self { timeout: Duration::from_secs(10), unlock_timeout: Duration::from_secs(120) }
        }

        pub fn with_timeouts(timeout: Duration, unlock_timeout: Duration) -> Self {
            Self { timeout, unlock_timeout }
        }

        /// A service that is running, or `Unavailable` when no session bus or no Secret Service exists. A service that is locked or
        /// refuses is still a service: the error shows later, on use, and the token is never moved to a file because of it.
        pub fn probe() -> Result<Self, StoreError> {
            let this = Self::new();
            match run(this.timeout, async { Service::encrypted().await.map(|_| ()) }) {
                Err(StoreError::Unavailable(text)) if secret_service_not_running(&text) => Err(StoreError::Unavailable(text)),
                // Running, or a hung bus or another failure that the first real call reports.
                _ => Ok(this),
            }
        }
    }

    impl Default for SecretService {
        fn default() -> Self {
            Self::new()
        }
    }

    fn classify(error: &DbusError) -> StoreError {
        let text = error.to_string();
        match error {
            DbusError::Service(ServiceError::IsLocked(_)) => StoreError::Locked(text),
            DbusError::Dismissed => StoreError::Locked("the unlock prompt was dismissed or not answered".into()),
            _ if text.contains("AccessDenied") || text.contains("PermissionDenied") => StoreError::Refused(text),
            _ => StoreError::Unavailable(text),
        }
    }

    fn run<T: Send + 'static>(timeout: Duration, future: impl std::future::Future<Output = Result<T, DbusError>> + Send + 'static) -> Result<T, StoreError> {
        let (tx, rx) = mpsc::channel();
        std::thread::spawn(move || {
            let _ = tx.send(async_io::block_on(future).map_err(|e| classify(&e)));
        });
        rx.recv_timeout(timeout).unwrap_or_else(|_| Err(StoreError::Unavailable("the Secret Service did not answer in time".into())))
    }

    /// The pairing keeps the attributes an earlier build gave it, so its items are found. A connection's values get their own kind.
    pub fn attributes(account: &str) -> HashMap<&str, &str> {
        if account.starts_with(CONNECTION_ACCOUNT_PREFIX) {
            HashMap::from([("application", "ironpet"), ("kind", "device-connection"), ("account", account)])
        } else {
            HashMap::from([("application", "ironpet"), ("kind", "desktop-pairing"), ("device_id", account)])
        }
    }

    async fn open(unlock_timeout: Duration) -> Result<(Service, Collection), DbusError> {
        let service = Service::encrypted().await?;
        let collection = service.default_collection().await?;
        if collection.is_locked().await? {
            // The prompt belongs to the person. A prompt nobody answers must not hold the app for ever.
            futures_lite::future::or(collection.unlock(None), async {
                async_io::Timer::after(unlock_timeout).await;
                Err(DbusError::Dismissed)
            })
            .await?;
        }
        Ok((service, collection))
    }

    impl SecretStore for SecretService {
        fn kind(&self) -> TokenKeeping {
            TokenKeeping::SecretService
        }

        fn put(&self, account: &str, secret: &str) -> Result<(), StoreError> {
            let (account, secret, unlock) = (account.to_string(), secret.to_string(), self.unlock_timeout);
            run(self.timeout + self.unlock_timeout, async move {
                let (_service, collection) = open(unlock).await?;
                collection.create_item(label(&account), &attributes(&account), secret.as_str(), true, None).await.map(|_| ())
            })
        }

        fn get(&self, account: &str) -> Result<Option<String>, StoreError> {
            let (account, unlock) = (account.to_string(), self.unlock_timeout);
            let bytes = run(self.timeout + self.unlock_timeout, async move {
                let (_service, collection) = open(unlock).await?;
                let items = collection.search_items(&attributes(&account)).await?;
                let Some(item) = items.first() else {
                    return Ok(None);
                };
                let secret = item.secret().await?;
                Ok(Some(secret.as_bytes().to_vec()))
            })?;
            bytes.map(|b| String::from_utf8(b).map_err(|_| StoreError::Unavailable("the stored item is not text".to_string()))).transpose()
        }

        fn delete(&self, account: &str) -> Result<(), StoreError> {
            let (account, unlock) = (account.to_string(), self.unlock_timeout);
            run(self.timeout + self.unlock_timeout, async move {
                let (_service, collection) = open(unlock).await?;
                for item in collection.search_items(&attributes(&account)).await? {
                    item.delete(None).await?;
                }
                Ok(())
            })
        }
    }
}

#[cfg(windows)]
pub mod dpapi {
    use std::io;
    use std::ptr::{null, null_mut};

    use windows_sys::Win32::Foundation::LocalFree;
    use windows_sys::Win32::Security::Cryptography::{
        CryptProtectData, CryptUnprotectData, CRYPT_INTEGER_BLOB,
    };

    use super::Protector;

    /// Windows Data Protection API, bound to the signed-in user.
    pub struct Dpapi;

    fn blob(data: &[u8]) -> CRYPT_INTEGER_BLOB {
        CRYPT_INTEGER_BLOB {
            cbData: data.len() as u32,
            pbData: data.as_ptr() as *mut u8,
        }
    }

    /// Copies the result out of the system buffer and frees that buffer.
    unsafe fn take(out: CRYPT_INTEGER_BLOB) -> Vec<u8> {
        let bytes = std::slice::from_raw_parts(out.pbData, out.cbData as usize).to_vec();
        LocalFree(out.pbData as *mut core::ffi::c_void);
        bytes
    }

    impl Protector for Dpapi {
        fn encrypts(&self) -> bool {
            true
        }

        fn protect(&self, plain: &[u8]) -> io::Result<Vec<u8>> {
            let input = blob(plain);
            let mut out = CRYPT_INTEGER_BLOB {
                cbData: 0,
                pbData: null_mut(),
            };
            // SAFETY: `input` points at `plain` for the call. On success `out` holds a LocalAlloc buffer that `take` frees.
            let ok =
                unsafe { CryptProtectData(&input, null(), null(), null(), null(), 0, &mut out) };
            if ok == 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(unsafe { take(out) })
        }

        fn unprotect(&self, data: &[u8]) -> io::Result<Vec<u8>> {
            let input = blob(data);
            let mut out = CRYPT_INTEGER_BLOB {
                cbData: 0,
                pbData: null_mut(),
            };
            // SAFETY: as in `protect`.
            let ok = unsafe {
                CryptUnprotectData(&input, null_mut(), null(), null(), null(), 0, &mut out)
            };
            if ok == 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(unsafe { take(out) })
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn dpapi_round_trips_and_hides_the_text() {
            let secret = b"tok-123-secret";
            let sealed = Dpapi.protect(secret).unwrap();
            assert_ne!(sealed.as_slice(), secret.as_slice());
            assert!(!sealed.windows(secret.len()).any(|w| w == secret));
            assert_eq!(Dpapi.unprotect(&sealed).unwrap(), secret);
        }

        #[test]
        fn dpapi_refuses_garbage() {
            assert!(Dpapi.unprotect(b"not a dpapi blob").is_err());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hex_round_trips() {
        assert_eq!(to_hex(&[0, 15, 255]), "000fff");
        assert_eq!(from_hex("000fff"), Some(vec![0, 15, 255]));
        assert_eq!(from_hex("abc"), None);
        assert_eq!(from_hex("zz"), None);
    }

    #[test]
    fn a_secret_service_error_text_decides_whether_a_service_runs() {
        assert!(secret_service_not_running("org.freedesktop.DBus.Error.ServiceUnknown: The name is not activatable"));
        assert!(secret_service_not_running("org.freedesktop.DBus.Error.NameHasNoOwner"));
        assert!(secret_service_not_running("I/O error: No such file or directory"));
        assert!(!secret_service_not_running("service error org.freedesktop.Secret.Error.IsLocked"));
        assert!(!secret_service_not_running("Prompt was dismissed"));
    }

    #[test]
    fn a_memory_store_fails_the_way_it_is_told_to() {
        let store = MemoryStore::new();
        store.put("a", "secret-1").unwrap();
        store.fail_with(Some(StoreError::Locked("l".into())));
        assert_eq!(store.get("a"), Err(StoreError::Locked("l".into())));
        store.fail_with(None);
        store.fail_delete_with(Some(StoreError::Refused("r".into())));
        assert_eq!(store.get("a").unwrap().as_deref(), Some("secret-1"));
        assert_eq!(store.delete("a"), Err(StoreError::Refused("r".into())));
        store.fail_delete_with(None);
        store.delete("a").unwrap();
        assert_eq!(store.get("a").unwrap(), None);
    }

    #[test]
    fn the_wording_of_each_way_of_keeping_the_token() {
        assert_eq!(TokenKeeping::Keychain.description(), "The pairing token is in the Keychain.");
        assert_eq!(TokenKeeping::SecretService.description(), "The pairing token is in the Secret Service.");
        assert!(TokenKeeping::File { reason: FileReason::NoSecretService }.description().contains("because no Secret Service is running."));
        assert!(!TokenKeeping::MovePending.description().contains('\u{2014}'));
        assert_eq!(TokenKeeping::Keychain.values_description(), "Environment values are in the Keychain.");
        assert_eq!(TokenKeeping::SecretService.values_description(), "Environment values are in the Secret Service.");
        assert_eq!(TokenKeeping::Dpapi.values_description(), "Environment values are in a file, encrypted for your Windows account.");
        assert_eq!(
            TokenKeeping::File { reason: FileReason::NoSecretService }.values_description(),
            "Environment values are in a file only your user can read, because no Secret Service is running."
        );
        assert_eq!(TokenKeeping::File { reason: FileReason::Plain }.values_description(), "Environment values are in a file only your user can read.");
        assert_eq!(
            TokenKeeping::values_move_pending(&TokenKeeping::Keychain),
            "Environment values are still in a file. Moving them to the Keychain failed, and the app tries again at the next start."
        );
        assert!(TokenKeeping::values_move_pending(&TokenKeeping::SecretService).contains("to the Secret Service failed"));
        assert!(!TokenKeeping::MovePending.values_description().contains("pairing file"));
        assert_eq!(connection_account("lc-1"), "device-connection:lc-1");
        assert_eq!(sha256_hex("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    }
}

/// Tests against a real keychain: a throwaway file in a temp folder, with a random password and the prompts turned off. Never the
/// login keychain.
#[cfg(all(test, target_os = "macos"))]
mod keychain_tests {
    use super::keychain::Keychain;
    use super::*;
    use crate::pairing::{reconnect, Pairing, PairingStore, Reconnect};
    use security_framework::os::macos::keychain::{CreateOptions, SecKeychain};

    /// A keychain file that is deleted when the guard drops, also when the test fails.
    struct Throwaway {
        dir: std::path::PathBuf,
        path: std::path::PathBuf,
        keychain: Option<SecKeychain>,
    }

    impl Throwaway {
        fn new() -> Self {
            // No prompt may ever appear in a test: a locked keychain gives an error.
            SecKeychain::disable_user_interaction().map(std::mem::forget).unwrap();
            let seed = format!("{:?}{}", std::time::SystemTime::now(), std::process::id());
            let dir = std::env::temp_dir().join(format!("ironpet-kc-{}", &sha256_hex(&seed)[..16]));
            std::fs::create_dir_all(&dir).unwrap();
            let path = dir.join("throwaway.keychain-db");
            let password = sha256_hex(&format!("pw{seed}"));
            let keychain = CreateOptions::new().password(&password).create(&path).expect("create the throwaway keychain");
            Self { dir, path, keychain: Some(keychain) }
        }

        fn store(&self) -> Keychain {
            Keychain::with_keychain(self.keychain.clone().unwrap())
        }

        fn lock(&self) {
            let status = std::process::Command::new("security").arg("lock-keychain").arg(&self.path).status().unwrap();
            assert!(status.success());
        }
    }

    impl Drop for Throwaway {
        fn drop(&mut self) {
            self.keychain = None;
            let _ = std::process::Command::new("security").arg("delete-keychain").arg(&self.path).status();
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }

    const TOKEN: &str = "kc-token-known-6602";

    fn pairing() -> Pairing {
        Pairing { base_url: "http://127.0.0.1:1".into(), token: TOKEN.into(), device_id: "dev_kc".into(), node_id: None, host_name: None, fingerprint: None, pairing_id: None }
    }

    fn all_bytes(dir: &std::path::Path) -> Vec<u8> {
        let mut all = Vec::new();
        for entry in std::fs::read_dir(dir).unwrap() {
            all.extend(std::fs::read(entry.unwrap().path()).unwrap());
        }
        all
    }

    #[test]
    fn the_keychain_puts_gets_replaces_and_deletes_an_item() {
        let kc = Throwaway::new();
        let store = kc.store();
        assert_eq!(store.get("dev_a").unwrap(), None);
        store.put("dev_a", "one").unwrap();
        assert_eq!(store.get("dev_a").unwrap().as_deref(), Some("one"));
        store.put("dev_a", "two").unwrap();
        assert_eq!(store.get("dev_a").unwrap().as_deref(), Some("two"));
        store.delete("dev_a").unwrap();
        assert_eq!(store.get("dev_a").unwrap(), None);
        store.delete("dev_a").unwrap();
    }

    #[test]
    fn connection_values_in_the_keychain_are_put_read_replaced_and_deleted_next_to_a_pairing_item() {
        use crate::device_tools::local_servers::LocalStore;
        const VALUE: &str = "sk-test-connection-4821";
        let kc = Throwaway::new();
        kc.store().put("dev_kc", TOKEN).unwrap();
        let dir = tempfile::tempdir().unwrap();
        // An older build left the value in the file. The move puts it in the keychain, and the server still reads it.
        let draft = serde_json::json!({"name": "Notes", "command": "npx", "environment": {"API_KEY": VALUE}});
        let old = LocalStore::new(dir.path()).save(&draft).unwrap();
        let store = LocalStore::with_store(dir.path(), Box::new(kc.store()));
        assert_eq!(store.migrate().moved, 1);
        assert!(!all_bytes(dir.path()).windows(VALUE.len()).any(|w| w == VALUE.as_bytes()));
        let account = connection_account(&old.id);
        assert!(kc.store().get(&account).unwrap().unwrap().contains(VALUE));
        assert_eq!(store.environment(&old.id).unwrap().get("API_KEY").map(String::as_str), Some(VALUE));
        // A new server, then a replaced value.
        let saved = store.save(&draft).unwrap();
        let mut edit = serde_json::json!({"name": "Notes", "command": "npx", "environment": {"API_KEY": "other-made-up-value"}});
        edit["id"] = serde_json::json!(saved.id);
        store.save(&edit).unwrap();
        assert_eq!(store.environment(&saved.id).unwrap().get("API_KEY").map(String::as_str), Some("other-made-up-value"));
        // Removing deletes the items and leaves the pairing alone.
        store.remove(&saved.id).unwrap();
        store.remove(&old.id).unwrap();
        assert_eq!(kc.store().get(&connection_account(&saved.id)).unwrap(), None);
        assert_eq!(kc.store().get(&account).unwrap(), None);
        assert_eq!(kc.store().get("dev_kc").unwrap().as_deref(), Some(TOKEN));
        // A locked keychain keeps the server and its record on remove.
        let again = store.save(&draft).unwrap();
        kc.lock();
        assert!(store.environment(&again.id).is_err());
        assert!(store.remove(&again.id).unwrap_err().ends_with("The server was not removed. Try again."));
        assert_eq!(store.list().len(), 1);
    }

    #[test]
    fn a_pairing_saved_to_the_keychain_is_not_in_the_files_and_loads_back() {
        let kc = Throwaway::new();
        let dir = tempfile::tempdir().unwrap();
        let store = PairingStore::with_store(dir.path().join("p.json"), Box::new(kc.store()));
        store.save(&pairing()).unwrap();
        assert!(!all_bytes(dir.path()).windows(TOKEN.len()).any(|w| w == TOKEN.as_bytes()));
        assert_eq!(store.load().unwrap(), Some(pairing()));
        assert_eq!(kc.store().get("dev_kc").unwrap().as_deref(), Some(TOKEN));
        store.clear().unwrap();
        assert_eq!(kc.store().get("dev_kc").unwrap(), None);
        assert!(all_bytes(dir.path()).is_empty());
    }

    #[test]
    fn a_plain_file_moves_into_the_keychain_and_the_device_stays_paired() {
        let fake = crate::client::fake::serve(vec![(200, r#"{"id":"dev_kc"}"#)]);
        let kc = Throwaway::new();
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("p.json");
        let p = Pairing { base_url: fake.url.clone(), ..pairing() };
        PairingStore::with_store(&path, Box::new(FileStore::plain(FileReason::Plain))).save(&p).unwrap();
        let store = PairingStore::with_store(&path, Box::new(kc.store()));
        assert!(matches!(reconnect(&store), Reconnect::Connected(c) if c.token == TOKEN));
        assert!(!all_bytes(dir.path()).windows(TOKEN.len()).any(|w| w == TOKEN.as_bytes()));
        assert_eq!(kc.store().get("dev_kc").unwrap().as_deref(), Some(TOKEN));
        assert_eq!(fake.seen.lock().unwrap()[0].header("authorization"), Some(format!("Bearer {TOKEN}").as_str()));
    }

    #[test]
    fn a_locked_keychain_with_the_prompts_off_keeps_the_pairing_and_says_why() {
        let kc = Throwaway::new();
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("p.json");
        let store = PairingStore::with_store(&path, Box::new(kc.store()));
        store.save(&pairing()).unwrap();
        let before = std::fs::read(&path).unwrap();
        kc.lock();
        // With the prompts off a locked keychain answers "interaction not allowed" or "authentication failed", and both are errors.
        assert!(matches!(kc.store().get("dev_kc"), Err(StoreError::Locked(_) | StoreError::Refused(_))), "{:?}", kc.store().get("dev_kc"));
        let Reconnect::StoreUnavailable(message) = reconnect(&store) else { panic!("not StoreUnavailable") };
        assert!(message.starts_with("The pairing token is in the Keychain, which is locked or refused access: "), "{message}");
        assert!(message.ends_with("The pairing is kept. Unlock it and try again."), "{message}");
        assert!(!message.contains(TOKEN));
        assert_eq!(std::fs::read(&path).unwrap(), before);
        // A new pairing in a locked keychain writes nothing and does not fall back to the file.
        let other = tempfile::tempdir().unwrap();
        let fresh = PairingStore::with_store(other.path().join("p.json"), Box::new(kc.store()));
        assert!(fresh.save(&pairing()).is_err());
        assert!(all_bytes(other.path()).is_empty());
    }
}
