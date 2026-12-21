use crate::{
    chat::{self, Journal, Outcome, Turn},
    secure, Error, Result,
};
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

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ArchivedConversation {
    pub scope: String,
    pub ended_at: u64,
    pub turns: Vec<Turn>,
}

#[derive(Clone, Debug, Serialize)]
pub struct ArchiveSummary {
    pub scope: String,
    pub title: String,
    pub ended_at: u64,
    pub turns: usize,
}

impl ArchivedConversation {
    fn summary(&self) -> ArchiveSummary {
        ArchiveSummary {
            scope: self.scope.clone(),
            title: self
                .turns
                .first()
                .map(|turn| turn.text.chars().take(64).collect())
                .unwrap_or_default(),
            ended_at: self.ended_at,
            turns: self.turns.len(),
        }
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
        write_encrypted(&self.root.join("profile.dpapi"), profile)
    }

    fn archive_path(&self, scope: &str) -> Result<PathBuf> {
        if !chat::valid_id(scope) {
            return Err("Invalid conversation identifier".into());
        }
        // Hex encoding preserves case-sensitive scope identity on NTFS.
        Ok(self
            .root
            .join("archives")
            .join(format!("{}.dpapi", secure::hex(scope.as_bytes()))))
    }

    /// Commit the old conversation first, then atomically replace the active
    /// profile. An interruption between those writes leaves the old profile
    /// intact; its still-active scope will not appear in the archive list.
    pub fn reset_conversation(&self, profile: &mut Profile, scope: &str) -> Result<()> {
        profile.chat.validate_reset(scope).map_err(Error::from)?;
        if profile.chat.scope == scope {
            return Ok(());
        }
        if !profile.chat.scope.is_empty() && !profile.chat.turns.is_empty() {
            let mut turns = profile.chat.turns.clone();
            for turn in &mut turns {
                if matches!(turn.outcome, Outcome::Queued | Outcome::Running) {
                    turn.outcome =
                        Outcome::Failed("Conversation ended before a reply completed.".into());
                }
            }
            let archive = ArchivedConversation {
                scope: profile.chat.scope.clone(),
                ended_at: std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)?
                    .as_secs(),
                turns,
            };
            let path = self.archive_path(&archive.scope)?;
            fs::create_dir_all(path.parent().ok_or("Archive directory unavailable")?)?;
            write_encrypted(&path, &archive)?;
        }
        let mut next = Journal {
            scope: profile.chat.scope.clone(),
            retired: profile.chat.retired.clone(),
            turns: Vec::new(),
        };
        next.reset(scope).map_err(Error::from)?;
        let previous = std::mem::replace(&mut profile.chat, next);
        if let Err(error) = self.save(profile) {
            profile.chat = previous;
            return Err(error);
        }
        Ok(())
    }

    pub fn read_archive(&self, profile: &Profile, scope: &str) -> Result<ArchivedConversation> {
        if !profile.chat.retired.iter().any(|id| id == scope) {
            return Err("Conversation is not archived in this profile".into());
        }
        let protected = fs::read(self.archive_path(scope)?)?;
        let plain = zeroize::Zeroizing::new(protect(&protected, false)?);
        let archive: ArchivedConversation = serde_json::from_slice(&plain)?;
        if archive.scope != scope {
            return Err("Conversation archive identifier mismatch".into());
        }
        Ok(archive)
    }

    pub fn list_archives(&self, profile: &Profile) -> Result<Vec<ArchiveSummary>> {
        let mut list = Vec::new();
        for scope in profile.chat.retired.iter().rev() {
            // Existing profiles may contain retired scopes from before archives existed.
            if self.archive_path(scope)?.is_file() {
                list.push(self.read_archive(profile, scope)?.summary());
            }
        }
        Ok(list)
    }

    pub fn forget_peer(&self, profile: &mut Profile) -> Result<()> {
        // Persist revoked pairing first, making the old archive inaccessible
        // even if removal is interrupted. Preserve the previous profile on a save error.
        let previous = profile.clone();
        profile.peer = None;
        profile.chat = Journal::default();
        if let Err(error) = self.save(profile) {
            *profile = previous;
            return Err(error);
        }
        let directory = self.root.join("archives");
        match fs::read_dir(&directory) {
            Ok(entries) => {
                for entry in entries {
                    let entry = entry?;
                    let path = entry.path();
                    let owned = entry.file_type()?.is_file()
                        && matches!(
                            path.extension().and_then(|s| s.to_str()),
                            Some("dpapi" | "next")
                        )
                        && path.file_stem().and_then(|s| s.to_str()).is_some_and(|s| {
                            matches!(s.len(), 64 | 72) && s.bytes().all(|b| b.is_ascii_hexdigit())
                        });
                    if owned {
                        fs::remove_file(path)?;
                    }
                }
            }
            Err(error) if error.kind() == ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
        Ok(())
    }
}

/// Shared transactional write for all DPAPI-protected profile records.
fn write_encrypted(path: &Path, value: &impl Serialize) -> Result<()> {
    let plain = zeroize::Zeroizing::new(serde_json::to_vec(value)?);
    let protected = protect(&plain, true)?;
    let next = path.with_extension("next");
    let mut file = File::create(&next)?;
    file.write_all(&protected)?;
    file.sync_all()?;
    drop(file);
    fs::rename(&next, path)?;
    Ok(())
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
    fn archives_survive_reopen_and_are_removed_on_unpair() {
        let dir = std::env::temp_dir().join(format!(
            "violet-archive-test-{}",
            secure::hex(&secure::random::<8>())
        ));
        let first = "a".repeat(32);
        let second = "b".repeat(32);
        let store = Store::open(dir.clone()).unwrap();
        let mut profile = store.load().unwrap();
        store.reset_conversation(&mut profile, &first).unwrap();
        profile
            .chat
            .accept(&first, &"c".repeat(32), "Private question")
            .unwrap();
        profile.chat.turns[0].outcome = Outcome::Done("Private answer".into());
        profile
            .chat
            .accept(&first, &"d".repeat(32), "Pending question")
            .unwrap();
        store.save(&profile).unwrap();
        store.reset_conversation(&mut profile, &second).unwrap();
        assert!(profile.chat.turns.is_empty());
        assert!(store.reset_conversation(&mut profile, &first).is_err());
        let raw = fs::read(store.archive_path(&first).unwrap()).unwrap();
        assert!(!raw
            .windows(b"Private question".len())
            .any(|w| w == b"Private question"));
        drop(store);
        let store = Store::open(dir.clone()).unwrap();
        let mut profile = store.load().unwrap();
        let summaries = store.list_archives(&profile).unwrap();
        assert_eq!(summaries.len(), 1);
        assert_eq!(summaries[0].scope, first);
        let archive = store.read_archive(&profile, &first).unwrap();
        assert_eq!(
            archive.turns[0].outcome,
            Outcome::Done("Private answer".into())
        );
        assert!(matches!(archive.turns[1].outcome, Outcome::Failed(_)));
        store.forget_peer(&mut profile).unwrap();
        assert!(store.list_archives(&profile).unwrap().is_empty());
        assert!(!store.archive_path(&first).unwrap().exists());
        drop(store);
        fs::remove_dir_all(dir).unwrap();
    }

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
