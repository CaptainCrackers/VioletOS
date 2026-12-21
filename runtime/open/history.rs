//! Owner-only, local history. Only this module resolves paths. The checkpoint is
//! encrypted by VioletFS. Sentinel authenticates the complete record digest.
//! A durable undo record precedes the intent. Until the intent is durably gone
//! a restart rolls the affected participants back, before Home can launch.
use super::{data, history_format::*, policy, sha256, Runtime};
use alloc::{format, string::String, vec::Vec};

const NOTES: [&str; 2] = ["/data/notes.faceplate.0", "/data/notes.faceplate.1"];
const HOME: &str = "/data/home.layout";
const PENDING: &str = "/data/.history-intent";
const STAGE: &str = "/data/.history-stage";
const SEAL: &str = "history-v1";
const IO: &str = "Could not save. Check free space.";
const CHANGED: &str = "Data changed. Review again.";
const CORRUPT: &str = "Checkpoint failed verification";
fn path(i: usize) -> String {
    format!("/data/.history-{i}")
}
fn hex(data: &[u8]) -> String {
    use core::fmt::Write;
    let mut s = String::new();
    for b in sha256(data) {
        let _ = write!(s, "{b:02x}");
    }
    s
}
fn allowed(k: &str, v: &str) -> bool {
    match k {
        "fp.reduce" | "fp.haptics" => matches!(v, "on" | "off"),
        "fp.theme" => {
            !v.is_empty()
                && v.len() <= 32
                && v.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        }
        "fp.form" => matches!(v, "studio" | "faceplate"),
        "time.city" => v.parse::<u16>().is_ok(),
        "time.24h" => matches!(v, "0" | "1" | "on" | "off" | "true" | "false"),
        _ => false,
    }
}
fn select(text: &str) -> Result<Vec<u8>> {
    let mut out = String::new();
    for key in PREFS {
        if let Some((k, v)) = text
            .lines()
            .filter_map(|l| l.split_once('='))
            .find(|(k, _)| k == key)
        {
            if !allowed(k, v) {
                return Err(BAD);
            }
            out.push_str(&format!("{k}={v}\n"));
        }
    }
    Ok(out.into_bytes())
}
fn merge(text: &str, selected: &[u8], layout: bool) -> Result<String> {
    let add = core::str::from_utf8(selected).map_err(|_| BAD)?;
    if select(add)? != selected {
        return Err(BAD);
    }
    let mut out = String::new();
    let mut rev = 0;
    for line in text.lines() {
        if let Some((k, v)) = line.split_once('=') {
            if k == "fp.rev" {
                rev = v.parse::<u64>().unwrap_or(0);
                continue;
            }
            if PREFS.contains(&k) || layout && k == "twin.layout_rev" {
                continue;
            }
        }
        out.push_str(line);
        out.push('\n');
    }
    out.push_str(add);
    let next = rev.wrapping_add(1);
    out.push_str(&format!("fp.rev={next}\n"));
    if layout {
        out.push_str(&format!("twin.layout_rev={next}\n"))
    }
    if out.len() > super::twin::MAX_PREFS_BYTES {
        return Err(IO);
    }
    Ok(out)
}
fn protected(bytes: &[u8]) -> Result<Vec<u8>> {
    let mut b = policy::seal_state(SEAL, &sha256(bytes))
        .ok_or(IO)?
        .into_bytes();
    b.push(b'\n');
    b.extend_from_slice(bytes);
    Ok(b)
}
fn verified(b: &[u8]) -> Result<&[u8]> {
    let i = b.iter().position(|&b| b == b'\n').ok_or(CORRUPT)?;
    let payload = &b[i + 1..];
    if policy::unseal_state(SEAL, &b[..i]).as_deref() != Some(&sha256(payload)[..]) {
        return Err(CORRUPT);
    }
    Ok(payload)
}
impl Runtime {
    fn history_read(&self, p: &str) -> Result<Vec<u8>> {
        if let Some(stat) = self.fs.stat(p) {
            if stat.size > LIMIT as u64 {
                return Err("Checkpoint too large");
            }
            self.fs
                .with(p, |b| b.to_vec())
                .filter(|b| b.len() as u64 == stat.size)
                .ok_or(IO)
        } else {
            #[cfg(any(not(target_os = "none"), target_arch = "aarch64"))]
            if !self.fs.absent(p) {
                return Err(IO);
            }
            Ok(Vec::new())
        }
    }
    fn history_current(&self) -> Result<Snapshot> {
        let prefs = self.history_read(super::manifest::SETTINGS)?;
        let mut current = Snapshot {
            notes: [self.history_read(NOTES[0])?, self.history_read(NOTES[1])?],
            home: self.history_read(HOME)?,
            prefs: select(core::str::from_utf8(&prefs).map_err(|_| BAD)?)?,
            ..Default::default()
        };
        // Always budget for Notes, Home, settings and the Sentinel seal
        // first. Extra versions must not make this checkpoint too large.
        if !self.store.entries.is_empty() {
            let room = LIMIT.saturating_sub(current.encode()?.len() + 512);
            current.apps = self.history_apps(room);
        }
        Ok(current)
    }
    fn history_record(&self, slot: usize) -> Result<Option<Snapshot>> {
        let b = self.history_read(&path(slot))?;
        if b.is_empty() {
            return Ok(None);
        }
        let s = Snapshot::decode(verified(&b)?)?;
        Ok(Some(s))
    }
    fn history_write(&mut self, p: &str, bytes: &[u8]) -> Result<()> {
        if bytes.is_empty() {
            if self.fs.stat(p).is_some() {
                self.fs.unlink(p, false).map_err(|_| IO)?
            }
        } else if !self.fs.replace(STAGE, bytes, 0) || self.fs.rename(STAGE, p).is_err() {
            let _ = self.fs.unlink(STAGE, false);
            return Err(IO);
        }
        Ok(())
    }
    fn history_sync(&mut self) -> Result<()> {
        data::sync(&mut self.fs).then_some(()).ok_or(IO)
    }
    fn history_durable(&mut self, p: &str, bytes: &[u8]) -> Result<()> {
        let before = self.history_read(p)?;
        if self
            .history_write(p, bytes)
            .and_then(|_| self.history_sync())
            .is_err()
        {
            self.history_write(p, &before)?;
            self.history_sync()?;
            return Err(IO);
        }
        Ok(())
    }
    fn history_save(&mut self, mut s: Snapshot, slot: usize, seq: u64, date: i64) -> Result<()> {
        s.date = date;
        s.seq = seq;
        let b = protected(&s.encode()?)?;
        if b.len() > LIMIT {
            return Err("Checkpoint too large");
        }
        self.history_durable(&path(slot), &b)
    }
    fn history_apply(&mut self, mask: u8, note: &[u8], past: &Snapshot) -> Result<()> {
        let n = (mask & 1) as usize;
        if mask & 2 != 0 {
            self.history_write(NOTES[n], note)?
        }
        if mask & 4 != 0 {
            self.history_write(HOME, &past.home)?
        }
        if mask & 12 != 0 {
            let raw = self.history_read(super::manifest::SETTINGS)?;
            let merged = merge(
                core::str::from_utf8(&raw).map_err(|_| BAD)?,
                &past.prefs,
                mask & 4 != 0,
            )?;
            self.history_write(super::manifest::SETTINGS, merged.as_bytes())?;
        }
        self.history_sync()
    }
    fn history_rollback(&mut self) -> Result<()> {
        let b = self.history_read(PENDING)?;
        if b.is_empty() {
            return Ok(());
        }
        let marker = verified(&b)?;
        if marker.len() != 9 {
            return Err(CORRUPT);
        }
        let mask = marker[0];
        let before = self.history_record(UNDO)?.ok_or(CORRUPT)?;
        if before.seq.to_le_bytes() != marker[1..] {
            return Err(CORRUPT);
        }
        self.history_apply(mask, &before.notes[(mask & 1) as usize], &before)?;
        self.history_durable(PENDING, &[])
    }
    pub(super) fn history_recover(&mut self) -> bool {
        if self.history_rollback().is_err() {
            crate::log!("history: unable to recover pending restore");
            return false;
        }
        true
    }
    pub(super) fn history_command(
        &mut self,
        i: usize,
        words: core::str::SplitWhitespace<'_>,
    ) -> String {
        if !self.history_authorized(i) {
            return String::from("error Unlock Time Machine again");
        }
        match self.history_run(words) {
            Ok(answer) => answer,
            Err(e) => format!("error {e}"),
        }
    }
    fn history_run(&mut self, mut words: core::str::SplitWhitespace<'_>) -> Result<String> {
        let verb = words.next().ok_or(BAD)?;
        let index = words.next().ok_or(BAD)?.parse::<usize>().map_err(|_| BAD)?;
        if index > LIVE {
            return Err(BAD);
        }
        self.history_rollback()?;
        if verb == "read" {
            let mut s = if index == LIVE {
                self.history_current()?
            } else if let Some(s) = self.history_record(index)? {
                s
            } else {
                return Ok(String::from("empty"));
            };
            let id = hex(&s.encode()?);
            for (name, app) in &mut s.apps {
                *app = super::history_apps::digest(name, app)
                    .ok_or(CORRUPT)?
                    .to_vec()
            }
            if !self.fs.replace(WINDOW, &s.encode()?, 0) {
                return Err(IO);
            }
            return Ok(format!("ok {id}"));
        }
        let date = words.next().ok_or(BAD)?.parse::<i64>().map_err(|_| BAD)?;
        self.history_sync()?;
        let current = self.history_current()?;
        let mut next = 1;
        let mut oldest = (u64::MAX, 0);
        for j in 0..=UNDO {
            let seq = self.history_record(j)?.map_or(0, |s| s.seq);
            if j != UNDO {
                oldest = oldest.min((seq, j))
            }
            next = next.max(seq.checked_add(1).ok_or(BAD)?);
        }
        if verb == "save" {
            self.history_save(current, oldest.1, next, date)?;
            return Ok(String::from("ok"));
        }
        if index == LIVE {
            return Err(BAD);
        }
        let past = self.history_record(index)?.ok_or(CHANGED)?;
        if words.next() != Some(&hex(&current.encode()?))
            || words.next() != Some(&hex(&past.encode()?))
        {
            return Err(CHANGED);
        }
        if verb == "app" {
            let name = words.next().ok_or(BAD)?;
            let find = |s: &Snapshot| {
                s.apps
                    .iter()
                    .find(|(n, _)| n == name)
                    .map(|(_, b)| b.clone())
                    .ok_or(BAD)
            };
            let old = find(&past)?;
            let installed = find(&current)?;
            self.history_preflight(name, &installed, &old)?;
            self.history_save(current, UNDO, next, date)?;
            self.history_install(name, &installed, &old)?;
            return Ok(String::from("ok"));
        }
        let mut mask = match verb {
            "notes" => 0,
            "full" if past.apps == current.apps => {
                ((past.home != current.home) as u8) * 4 | ((past.prefs != current.prefs) as u8) * 8
            }
            _ => return Err(BAD),
        };
        let mut note = Vec::new();
        match words.next() {
            Some(k @ ("0" | "1")) => {
                mask |= 2 + u8::from(k == "1");
                note = self.history_read(WINDOW)?;
                if note.is_empty() {
                    return Err(BAD);
                }
            }
            Some("-") if mask != 0 => (),
            _ => return Err(BAD),
        }
        self.history_save(current, UNDO, next, date)?;
        let mut marker = Vec::from([mask]);
        marker.extend_from_slice(&next.to_le_bytes());
        self.history_durable(PENDING, &protected(&marker)?)?;
        if self
            .history_apply(mask, &note, &past)
            .and_then(|_| self.history_durable(PENDING, &[]))
            .is_err()
        {
            self.history_rollback()?;
            return Err(IO);
        }
        if mask & 12 != 0 {
            for key in PREFS {
                let value = self.setting(key).unwrap_or_else(|| String::from("0"));
                Self::sync_trusted_ui_setting(key, &value);
            }
            self.apps_changed();
        }
        Ok(String::from("ok"))
    }
}
