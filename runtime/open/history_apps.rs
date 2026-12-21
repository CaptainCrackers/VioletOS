//! Time Machine versions are raw programs in the installed-app store.
//! Only the runtime passes a program from the authenticated archive. No
//! request from Settings supplies bytes, a manifest or a target path.
use super::{appstore, data, elf, policy, sys, Runtime};
use alloc::{string::String, vec::Vec};

const LIMIT: usize = 64 * 1024;

#[derive(PartialEq)]
enum Kind {
    Python,
    Native,
}

impl Runtime {
    /// Check both ends against the running image's ABI. Arbitrary interpreters,
    /// packages, compressed installers and filesystem bundles are out of scope.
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

    pub(super) fn history_apps(&self) -> Vec<(String, Vec<u8>)> {
        let mut remaining = LIMIT;
        let mut programs = Vec::new();
        for entry in &self.store.entries {
            if self.book.reserved(&entry.name) {
                continue;
            }
            let Some(bytes) = entry.history_program(self.fs.local(), remaining) else {
                continue;
            };
            if self.history_kind(&bytes).is_some() {
                remaining -= bytes.len();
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
        if self.book.reserved(name)
            || entry.history_program(self.fs.local(), LIMIT).as_deref() != Some(expected)
        {
            return Err("App changed since preview");
        }
        let kind = self
            .history_kind(expected)
            .ok_or("Unsupported installed version")?;
        if self.history_kind(program) != Some(kind)
            || policy::envelope(expected).0 != policy::envelope(program).0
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
        let mut bytes = program.to_vec();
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
