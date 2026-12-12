//! Protects the pairing token at rest. On Windows the token is encrypted with DPAPI for the current user, so the file is useless
//! to another account or another PC. Elsewhere the store writes the file with mode 0600 and keeps the token in it as is.

use std::io;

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

/// The protector of this platform: DPAPI on Windows, none elsewhere.
pub fn platform_protector() -> Box<dyn Protector> {
    #[cfg(windows)]
    {
        Box::new(dpapi::Dpapi)
    }
    #[cfg(not(windows))]
    {
        Box::new(Plain)
    }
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
}
