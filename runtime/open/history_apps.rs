//! Time Machine versions are small installed programs or single-app bundles.
//! Only the runtime passes a program from the authenticated archive. No
//! request from Settings supplies bytes, a manifest or a target path.
use super::{appstore, bundle, data, elf, policy, sha256, sys, Runtime};
use alloc::{string::String, vec::Vec};

const LIMIT: usize = 64 * 1024;
const CHUNK: usize = 1 << bundle::CHUNK_SHIFT;

/// Only the companion's single-executable shape, never a library tree,
/// symlink or package. The archive stores the metadata followed by code.
fn single(name: &str, program: &[u8]) -> Option<(bundle::BundleMeta, usize)> {
    let h = bundle::parse_header(program).ok()?;
    let end = h.metadata_end()? as usize;
    if !h.chunked()
        || h.entry_count != 1
        || h.total_size as usize != 2 * CHUNK
        || program.len() > LIMIT
        || end >= program.len()
    {
        return None;
    }
    let meta = bundle::parse_metadata(&program[..end]).ok()?;
    let file = meta.files.first()?;
    if file.flags != bundle::FLAG_EXEC
        || file.mode != 0o100755
        || file.path.strip_prefix("bin/")? != name
        || file.offset as usize != CHUNK
        || file.len as usize != program.len() - end
    {
        return None;
    }
    Some((meta, end))
}

/// Reproduce exactly the installable bytes, including both zero runs. Use
/// the same bytes for the digest in Settings and the copy-on-write install.
fn expand(name: &str, program: &[u8]) -> Option<Vec<u8>> {
    let (meta, end) = single(name, program)?;
    let mut bytes = Vec::new();
    bytes.try_reserve_exact(2 * CHUNK).ok()?;
    bytes.extend_from_slice(&program[..end]);
    bytes.resize(CHUNK, 0);
    bytes.extend_from_slice(&program[end..]);
    bytes.resize(2 * CHUNK, 0);
    bundle::check_chunk(&meta.header, &bytes[..end], 0, &bytes[CHUNK..]).then_some(bytes)
}

pub(super) fn digest(name: &str, program: &[u8]) -> Option<[u8; 32]> {
    if bundle::is_bundle(program) {
        Some(sha256(&expand(name, program)?))
    } else {
        Some(sha256(program))
    }
}

#[derive(PartialEq)]
enum Kind {
    Python,
    Native,
}

impl Runtime {
    /// Check both ends against the running image's ABI. Arbitrary interpreters,
    /// packages and compressed installers are out of scope.
    fn history_kind(&self, program: &[u8]) -> Option<Kind> {
        if program.len() > LIMIT {
            return None;
        }
        let (_, body) = policy::envelope(program);
        if body.starts_with(b"#!/bin/python3\n") {
            self.fs.contents("/bin/python3")?;
            core::str::from_utf8(body).ok()?;
            return Some(Kind::Python);
        }
        let plan = elf::plan(body).ok()?;
        if plan.interp {
            self.fs.image_contents(elf::LOADER)?;
        }
        Some(Kind::Native)
    }

    fn history_entry(&self, entry: &appstore::Entry, limit: usize) -> Option<Vec<u8>> {
        if entry.bundle {
            entry.history_bundle(self.fs.local(), &mut data::AppWindow, limit)
        } else {
            entry.history_program(self.fs.local(), limit)
        }
    }

    fn history_identity(&self, name: &str, program: &[u8]) -> Option<(Kind, bool, Option<String>)> {
        if bundle::is_bundle(program) {
            let (meta, end) = single(name, program)?;
            let body = &program[end..];
            if policy::envelope(body).0.is_some() {
                return None;
            }
            Some((self.history_kind(body)?, true, Some(meta.manifest)))
        } else {
            let manifest = policy::envelope(program).0.map(String::from);
            Some((self.history_kind(program)?, false, manifest))
        }
    }

    pub(super) fn history_apps(&self, mut room: usize) -> Vec<(String, Vec<u8>)> {
        let mut remaining = LIMIT;
        let mut programs = Vec::new();
        for entry in &self.store.entries {
            let overhead = 8 + entry.name.len();
            if programs.len() == 128 || room <= overhead || self.book.reserved(&entry.name) {
                continue;
            }
            let Some(bytes) = self.history_entry(entry, remaining.min(room - overhead)) else {
                continue;
            };
            if self.history_identity(&entry.name, &bytes).is_some() {
                remaining -= bytes.len();
                room -= overhead + bytes.len();
                programs.push((entry.name.clone(), bytes));
            }
        }
        programs
    }

    /// Fail before replacing Undo if the version cannot be restored.
    /// A running app, even a frozen one or a fork, must first be closed.
    pub(super) fn history_preflight(
        &self,
        name: &str,
        expected: &[u8],
        program: &[u8],
    ) -> Result<String, &'static str> {
        let entry = self
            .store
            .entries
            .iter()
            .find(|e| e.name == name)
            .ok_or("App no longer installed")?;
        if self.book.reserved(name) || self.history_entry(entry, LIMIT).as_deref() != Some(expected)
        {
            return Err("App changed since preview");
        }
        let identity = self
            .history_identity(name, expected)
            .ok_or("Unsupported installed version")?;
        if self.history_identity(name, program) != Some(identity)
            || (entry.bundle && expand(name, program).is_none())
        {
            return Err("Incompatible app version");
        }
        let path = appstore::app_path(name);
        if self
            .apps
            .iter()
            .flatten()
            .any(|a| a.owner == name || a.path == path)
        {
            return Err("Close the app before restoring");
        }
        // Grants live on another volume. Do not commit code while a persisted
        // decision could survive a power cut before the installer resets it.
        if self
            .consents(Some(name))
            .split_whitespace()
            .any(|s| !s.ends_with("=ask"))
        {
            return Err("Reset app permissions before restoring");
        }
        Ok(entry.title.clone())
    }

    /// After persisting the recovery point, recheck the active program
    /// immediately before invoking the ordinary copy-on-write installer.
    pub(super) fn history_install(
        &mut self,
        name: &str,
        expected: &[u8],
        program: &[u8],
    ) -> Result<(), &'static str> {
        let title = self.history_preflight(name, expected, program)?;
        let now = (self.clock(0) / 1_000_000_000) as u32;
        let _lowered = sys::Lowered::new();
        let mut bytes = if bundle::is_bundle(program) {
            expand(name, program).ok_or("Incompatible app bundle")?
        } else {
            program.to_vec()
        };
        self.store.install_bytes(
            self.fs.local_mut(),
            &mut data::AppWindow,
            name,
            &title,
            now,
            &mut bytes,
        )?;
        self.finish_app_change(name, false);
        Ok(())
    }
}
