use crate::{secure, Error, Result};
use serde::{Deserialize, Serialize};
use std::fs::{self, File, OpenOptions};
use std::io::{ErrorKind, Write};
use std::path::{Path, PathBuf};

#[derive(Clone, Serialize, Deserialize)]
pub struct Peer {
    pub key: [u8; 32],
    pub relay: String,
    pub name: String,
    pub confirmed: bool,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Profile {
    pub seed: [u8; 32],
    pub peer: Option<Peer>,
    #[serde(default)]
    pub chat: crate::chat::Journal,
}

impl Profile {
    pub fn fresh() -> Self {
        Self {
            seed: secure::random(),
            peer: None,
            chat: Default::default(),
        }
    }

    pub fn identity(&self) -> secure::Identity {
        secure::Identity::from_seed(self.seed)
    }
}

/// One process owns a profile. The file is protected by Windows DPAPI under
/// the current user's credentials and replaced atomically on the same volume.
pub struct Store {
    root: PathBuf,
    _lock: File,
}

impl Store {
    pub fn open(root: PathBuf) -> Result<Self> {
        fs::create_dir_all(&root)?;
        let lock = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(root.join("profile.lock"))?;
        fs2::FileExt::try_lock_exclusive(&lock)
            .map_err(|_| Error::from("Another Violet companion is using this profile."))?;
        Ok(Self { root, _lock: lock })
    }

    pub fn default_path() -> Result<PathBuf> {
        let root = std::env::var_os("LOCALAPPDATA").ok_or("LOCALAPPDATA is unavailable")?;
        Ok(PathBuf::from(root).join("Violet Agent Windows"))
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    pub fn load(&self) -> Result<Profile> {
        match fs::read(self.root.join("profile.dpapi")) {
            Ok(protected) => {
                let plain = zeroize::Zeroizing::new(protect(&protected, false)?);
                Ok(serde_json::from_slice(&plain)?)
            }
            Err(e) if e.kind() == ErrorKind::NotFound => {
                let profile = Profile::fresh();
                self.save(&profile)?;
                Ok(profile)
            }
            Err(e) => Err(e.into()),
        }
    }

    pub fn save(&self, profile: &Profile) -> Result<()> {
        let plain = zeroize::Zeroizing::new(serde_json::to_vec(profile)?);
        let protected = protect(&plain, true)?;
        let next = self.root.join("profile.next");
        let mut file = File::create(&next)?;
        file.write_all(&protected)?;
        file.sync_all()?;
        drop(file);
        fs::rename(&next, self.root.join("profile.dpapi"))?;
        Ok(())
    }
}

#[cfg(windows)]
fn protect(input: &[u8], encrypt: bool) -> Result<Vec<u8>> {
    use windows_sys::Win32::Foundation::LocalFree;
    use windows_sys::Win32::Security::Cryptography::{
        CryptProtectData, CryptUnprotectData, CRYPTPROTECT_UI_FORBIDDEN, CRYPT_INTEGER_BLOB,
    };
    let bytes = u32::try_from(input.len())?;
    let source = CRYPT_INTEGER_BLOB {
        cbData: bytes,
        pbData: input.as_ptr() as *mut u8,
    };
    let mut output = CRYPT_INTEGER_BLOB {
        cbData: 0,
        pbData: std::ptr::null_mut(),
    };
    let ok = unsafe {
        if encrypt {
            CryptProtectData(
                &source,
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null_mut(),
                std::ptr::null(),
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut output,
            )
        } else {
            CryptUnprotectData(
                &source,
                std::ptr::null_mut(),
                std::ptr::null(),
                std::ptr::null_mut(),
                std::ptr::null(),
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut output,
            )
        }
    };
    if ok == 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    // DPAPI allocates its output with LocalAlloc. Copy it before freeing.
    let decoded =
        unsafe { std::slice::from_raw_parts(output.pbData, output.cbData as usize).to_vec() };
    unsafe {
        if !encrypt {
            zeroize::Zeroize::zeroize(std::slice::from_raw_parts_mut(
                output.pbData,
                output.cbData as usize,
            ));
        }
        LocalFree(output.pbData.cast());
    }
    Ok(decoded)
}

#[cfg(not(windows))]
fn protect(_: &[u8], _: bool) -> Result<Vec<u8>> {
    Err("Profile storage requires Windows DPAPI.".into())
}

#[cfg(all(test, windows))]
mod tests {
    use super::*;
    #[test]
    fn encrypted_profile_survives_reopen_and_locks() {
        let dir = std::env::temp_dir().join(format!(
            "violet-test-{}",
            secure::hex(&secure::random::<8>())
        ));
        let store = Store::open(dir.clone()).unwrap();
        let mut profile = store.load().unwrap();
        profile.peer = Some(Peer {
            key: [7; 32],
            relay: "http://127.0.0.1:8787".into(),
            name: "Test handset".into(),
            confirmed: true,
        });
        store.save(&profile).unwrap();
        assert!(Store::open(dir.clone()).is_err());
        let raw = fs::read(dir.join("profile.dpapi")).unwrap();
        assert!(!raw
            .windows(b"Test handset".len())
            .any(|w| w == b"Test handset"));
        drop(store);
        let store = Store::open(dir.clone()).unwrap();
        let loaded = store.load().unwrap();
        assert_eq!(loaded.seed, profile.seed);
        assert_eq!(loaded.peer.unwrap().key, [7; 32]);
        drop(store);
        fs::remove_dir_all(dir).unwrap();
    }
}
