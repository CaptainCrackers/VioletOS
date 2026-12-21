//! A private project never executes inside Agent. The OS launches the preview
//! as its own unprivileged application, with its own data and consent identity.
use super::{json, secure, Agent, Value};
use std::{
    fs,
    io::{Read, Write},
    sync::mpsc,
    time::Instant,
};
use violet::{
    device,
    faceplate::{self as fp, studio as st, Typography},
    keyboard::{self, Key, Keyboard},
    Canvas, Fonts,
};

const INBOX: &str = "/tmp/.store-copy";
const MAX: usize = 512 * 1024;

#[derive(PartialEq, Clone, Copy)]
enum Step {
    Source,
    Edit,
    Build,
    Review,
    Installed,
    Account,
    Confirm,
    Creating,
    Native,
    Error,
}

pub struct Editor {
    job: Value,
    id: String,
    label: String,
    step: Step,
    status: String,
    keys: Keyboard,
    typing: bool,
    down: Option<(i32, i32)>,
    source: Option<mpsc::Receiver<Result<Value, String>>>,
    since: Instant,
    account: String,
    destination: String,
    built: Vec<u8>,
    preview: Option<String>,
}

fn string<'a>(v: &'a Value, k: &str) -> &'a str {
    v[k].as_str().unwrap_or_default()
}
fn slug(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 100
        && s != "."
        && s != ".."
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
}

// A GitHub identifier has no spaces. Preserve each character, especially the
// unique suffix a person must see before creating a public repository.
fn name_lines(text: &str, fits: impl Fn(&str) -> bool) -> Vec<String> {
    let mut lines = Vec::new();
    let mut line = String::new();
    for ch in text.chars() {
        line.push(ch);
        if !fits(&line) && line.len() > ch.len_utf8() {
            line.pop();
            lines.push(std::mem::take(&mut line));
            line.push(ch);
        }
    }
    lines.push(line);
    lines
}

fn review_rows(cv: &mut Canvas, f: &Typography, account: &str, destination: &str, repo: &str) {
    let fields = [
        ("GitHub account", account),
        ("Destination repository", destination),
        ("Visibility", "Public · Anyone can see this"),
        ("Upstream source", repo),
    ];
    let mut size = 16.;
    loop {
        let style = fp::Style {
            size,
            line: size + 4.,
            ..fp::t().title
        };
        let rows = fields
            .map(|(caption, value)| (caption, name_lines(value, |s| f.width(style, s) <= 280.)));
        let lines: usize = rows.iter().map(|(_, values)| values.len()).sum();
        let extra = (lines - rows.len()) as f32 * style.line;
        let height = ((392. - extra) / rows.len() as f32).min(82.);
        if height < style.line + 42. && size > 9. {
            size -= 1.;
            continue;
        }
        let mut y = 211.;
        for (caption, values) in rows {
            let h = height + (values.len() - 1) as f32 * style.line;
            st::tile(cv, 20., y, 320., h, st::TILE);
            let pad = (height - style.line - 24.) / 2.;
            f.label(cv, fp::t().caption, caption, 40., y + pad, st::TILE_INK);
            for (i, value) in values.iter().enumerate() {
                f.label(
                    cv,
                    style,
                    value,
                    40.,
                    y + pad + 24. + i as f32 * style.line,
                    st::INK,
                );
            }
            y += h + 8.;
        }
        break;
    }
}
fn valid(v: &Value) -> bool {
    let repo = string(v, "repo");
    let commit = string(v, "commit");
    repo.split_once('/')
        .is_some_and(|(a, b)| slug(a) && slug(b))
        && commit.len() == 40
        && commit.bytes().all(|b| b.is_ascii_hexdigit())
        && super::secure_name(string(v, "original"))
}
fn digest(bytes: &[u8]) -> String {
    secure::hex(&secure::sha256(&[bytes]))
}
fn path(id: &str) -> String {
    format!("/data/agent.{}", &id[2..])
}

fn save(id: &str, job: &Value) -> Result<(), String> {
    let temp = "/data/agent.remix";
    let mut file = fs::File::create(temp).map_err(|_| "Cannot save project")?;
    file.write_all(job.to_string().as_bytes())
        .and_then(|_| file.sync_all())
        .map_err(|_| "Cannot save project")?;
    drop(file);
    fs::rename(temp, path(id)).map_err(|_| "Cannot save project".into())
}
fn fetch(job: &Value, file: &str, limit: usize) -> Result<Option<String>, String> {
    let url = format!(
        "https://raw.githubusercontent.com/{}/{}/{}",
        string(job, "repo"),
        string(job, "commit"),
        file
    );
    let (code, len, stream) = violet::http::get_stream(&url, &[("User-Agent", "VioletOS")])
        .map_err(|_| "Offline. Try again")?;
    if code == 404 {
        return Ok(None);
    }
    if matches!(code, 403 | 429) {
        return Err("GitHub rate limit. Try later".into());
    }
    if code != 200 || len.is_some_and(|n| n > limit as u64) {
        return Err("Source unavailable or too large".into());
    }
    let mut text = String::new();
    stream
        .take(limit as u64 + 1)
        .read_to_string(&mut text)
        .map_err(|_| "Source download failed")?;
    if text.len() > limit || len.is_some_and(|n| n != text.len() as u64) {
        return Err("Incomplete source".into());
    }
    Ok(Some(text))
}

fn load(mut job: Value, id: &str) -> Result<Value, String> {
    match fs::read(path(id)) {
        Ok(raw) => {
            let old: Value =
                serde_json::from_slice(&raw).map_err(|_| "Saved copy unreadable. Kept intact")?;
            if !valid(&old) || old["repo"] != job["repo"] || old["fork"] != job["fork"] {
                return Err("Name already used. Saved copy kept".into());
            }
            return Ok(old);
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
        Err(_) => return Err("Cannot read saved copy".into()),
    }
    let Some(src) = fetch(&job, "main.py", MAX)? else {
        return Ok(job);
    };
    if !(src.starts_with("#!/bin/python3\n") || src.starts_with("#!/usr/bin/env python3\n")) {
        return Err("Unsupported script".into());
    }
    let manifest = fetch(&job, "manifest.txt", 2048)?.unwrap_or_default();
    job["source"] = json!(src);
    job["manifest"] = json!(manifest);
    job["label"] = json!(format!(
        "My {}",
        string(&job, "title").chars().take(16).collect::<String>()
    ));
    save(id, &job)?;
    Ok(job)
}

/// Edit a literal title, never code or a storage key. The package also gets
/// its own display name when the original draws no literal title.
fn build(job: &Value, label: &str) -> Result<Vec<u8>, String> {
    if label.trim().is_empty() || label.len() > 48 || label.chars().any(char::is_control) {
        return Err("Choose a shorter title".into());
    }
    let src = string(job, "source");
    let (_, body) = src.split_once('\n').ok_or("Missing main.py")?;
    let mut program = String::from("#!/bin/python3\n");
    let quoted = json!(label).to_string();
    let mut changed = false;
    for line in body.split_inclusive('\n') {
        let trimmed = line.trim();
        if !changed
            && ["TITLE", "APP_TITLE"].iter().any(|key| {
                trimmed
                    .strip_prefix(key)
                    .is_some_and(|rest| rest.trim_start().starts_with('='))
            })
            && !line.starts_with(char::is_whitespace)
            && trimmed.split_once('=').is_some_and(|(_, v)| {
                let v = v.trim();
                v.len() >= 2
                    && ['"', '\'']
                        .iter()
                        .any(|&c| v.starts_with(c) && v.ends_with(c) && v.matches(c).count() == 2)
            })
        {
            program.push_str(line.split_once('=').unwrap().0);
            program.push_str("= ");
            program.push_str(&quoted);
            program.push('\n');
            changed = true;
        } else {
            program.push_str(line);
        }
    }
    program.push_str(&format!(
        "\n# Adapted from https://github.com/{}/tree/{}\n",
        string(job, "repo"),
        string(job, "commit")
    ));
    let mut bytes = program.into_bytes();
    let m = string(job, "manifest");
    if !m.trim().is_empty() {
        if m.len() > 2048
            || !m.lines().all(|l| {
                let t = l.split('#').next().unwrap().trim();
                t.is_empty()
                    || t.strip_prefix("caps:").is_some_and(|caps| {
                        caps.split_whitespace().all(|c| {
                            matches!(
                                c,
                                "net" | "mic" | "audio-out" | "bluetooth" | "camera" | "llm"
                            )
                        })
                    })
            })
        {
            return Err("Unsupported permissions".into());
        }
        bytes.extend_from_slice(m.as_bytes());
        bytes.extend_from_slice(&(m.len() as u16).to_le_bytes());
        bytes.extend_from_slice(b"VMF1");
    }
    Ok(bytes)
}

fn install(id: &str, title: &str, bytes: &[u8]) -> Result<(), String> {
    if !super::secure_name(id) || id.len() > 12 || bytes.is_empty() {
        return Err("Invalid copy".into());
    }
    let hash = digest(bytes);
    let tmp = format!("/tmp/get-{hash}");
    fs::write(&tmp, bytes).map_err(|_| "Couldn’t stage copy")?;
    // Never use the replace operation, even if the name was claimed during build.
    let result = violet::sys(&format!("install-app {id} {hash} {title}"));
    let _ = fs::remove_file(tmp);
    if result.trim() == "ok" {
        Ok(())
    } else {
        Err(result)
    }
}

impl Editor {
    fn receive() -> Option<Self> {
        let bytes = fs::read(INBOX).ok()?;
        let _ = fs::remove_file(INBOX);
        if bytes.len() > 4096 {
            return None;
        }
        let job: Value = serde_json::from_slice(&bytes).ok()?;
        if !valid(&job) {
            return None;
        }
        let fork = job["fork"] == true;
        let hash =
            digest(format!("{}:{fork}", string(&job, "repo").to_ascii_lowercase()).as_bytes());
        let id = format!("my{}", &hash[..9]);
        if id == string(&job, "original") {
            return None;
        }
        let mut e = Self {
            job,
            id,
            label: String::new(),
            step: if fork { Step::Account } else { Step::Source },
            keys: Keyboard::with_action("done"),
            typing: false,
            status: String::new(),
            down: None,
            source: None,
            account: String::new(),
            destination: String::new(),
            built: vec![],
            preview: None,
            since: Instant::now(),
        };
        if !fork {
            e.download();
        }
        Some(e)
    }
    fn download(&mut self) {
        let (tx, rx) = mpsc::channel();
        let (job, id) = (self.job.clone(), self.id.clone());
        self.step = Step::Source;
        self.source = Some(rx);
        std::thread::spawn(move || {
            let _ = tx.send(load(job, &id));
        });
    }
    fn fail(&mut self, why: &str) {
        self.step = Step::Error;
        self.status = why.into();
    }
    pub fn poll(&mut self) -> bool {
        if matches!(self.step, Step::Account | Step::Creating)
            && self.since.elapsed().as_secs() > 30
        {
            self.fail("Check GitHub on your paired Mac");
            return true;
        }
        if let Some(res) = self.source.as_ref().and_then(|rx| rx.try_recv().ok()) {
            self.source = None;
            match res {
                Err(msg) => self.fail(&msg),
                Ok(v) => {
                    self.job = v;
                    self.label = string(&self.job, "label").into();
                    self.step = if self.job["source"].is_string() {
                        Step::Edit
                    } else {
                        Step::Native
                    };
                    self.status.clear();
                }
            }
            return true;
        }
        false
    }
    fn github(&self, confirm: bool) -> Value {
        json!({"t":"store_fork","repo":self.job["repo"],"commit":self.job["commit"],"confirm":confirm,"account":self.account,"destination":self.destination,"visibility":"public"})
    }
    pub fn response(&mut self, v: &Value) {
        if !matches!(self.step, Step::Account | Step::Creating)
            || v["repo"] != self.job["repo"]
            || v["commit"] != self.job["commit"]
        {
            return;
        }
        let account = string(v, "account");
        let destination = string(v, "destination");
        if !slug(account)
            || account.len() > 39
            || !slug(destination)
            || v["visibility"] != "public"
            || v["ok"] != true
        {
            self.fail("GitHub unavailable. Check account");
            return;
        }
        if self.step == Step::Account && v["created"] == false {
            self.account = account.into();
            self.destination = destination.into();
            self.step = Step::Confirm;
        } else if self.step == Step::Creating
            && v["created"] == true
            && account == self.account
            && destination == self.destination
        {
            self.job["destination"] = json!(format!("{account}/{destination}"));
            self.download();
        }
    }
    fn suggestion(&self) -> String {
        format!(
            "{} Plus",
            string(&self.job, "title")
                .chars()
                .take(16)
                .collect::<String>()
        )
    }
    fn key(&mut self, key: Key) {
        if key == Key::Go {
            self.typing = false;
        } else {
            self.keys.press(key, &mut self.label, 22);
        }
    }

    fn action(&mut self) -> Result<(), String> {
        match self.step {
            Step::Edit => {
                let built = build(&self.job, self.label.trim())?;
                self.job["label"] = json!(self.label.trim());
                self.job["edited"] = json!(digest(&built));
                save(&self.id, &self.job)?;
                self.built = built;
                self.step = Step::Build;
            }
            Step::Build => {
                let preview = format!("pv{}", &digest(&self.built)[..9]);
                if preview == string(&self.job, "original") {
                    return Err("Preview name unavailable".into());
                }
                install(&preview, "Preview", &self.built)?;
                self.preview = Some(preview.clone());
                let reply = violet::sys(&format!("open /apps/{preview}"));
                if reply.trim() != "ok" {
                    return Err(reply);
                }
                self.step = Step::Review;
            }
            Step::Review => {
                install(&self.id, self.label.trim(), &self.built)?;
                self.step = Step::Installed;
                fp::feel::haptic("success");
            }
            Step::Installed => {
                let result = violet::sys(&format!("open /apps/{}", self.id));
                if result.trim() != "ok" {
                    return Err(result);
                }
            }
            Step::Error if self.job["fork"] != true => self.download(),
            _ => {}
        }
        Ok(())
    }

    fn cleanup(&mut self) {
        if let Some(id) = self.preview.take() {
            // Remove only the unchanged preview we launched.
            if fs::read(format!("/apps/{id}")).ok().as_deref() == Some(self.built.as_slice()) {
                let _ = violet::sys(&format!("uninstall {id}"));
            }
        }
    }
    pub fn draw(&self, cv: &mut Canvas, f: &Typography, fonts: &Fonts) {
        st::page(cv);
        let title = fp::Style {
            size: 30.,
            line: 38.,
            ..fp::t().title
        };
        let cancel = if self.step == Step::Creating {
            ""
        } else if self.step == Step::Installed || self.job["destination"].is_string() {
            "Done"
        } else {
            "Cancel"
        };
        st::words(cv, f, cancel, 20., 52., 80., st::INK);
        st::name(cv, f, "Violet Agent", 51.);
        let (heading, hint, button) = match self.step {
            Step::Source => ("Private copy", "Fetching the pinned source…", ""),
            Step::Account => (
                "GitHub fork",
                "Checking the account on your paired Mac…",
                "",
            ),
            Step::Confirm => (
                "Review fork",
                "This creates a public GitHub repository.",
                "Create public fork",
            ),
            Step::Creating => ("Creating fork", "Waiting for GitHub…", ""),
            Step::Edit => ("Edit your copy", "Tap the title to change it.", "Build"),
            Step::Build => (
                "Build ready",
                "Try a temporary app with its own data.",
                "Preview",
            ),
            Step::Review => (
                "Install your copy",
                "Your original app and its data stay separate.",
                "Install alongside",
            ),
            Step::Installed => ("Installed", "Your copy has its own space on Home.", "Open"),
            Step::Native => (
                "Native project",
                "Continue in the paired builder to compile this source.",
                "Prepare request",
            ),
            Step::Error => (
                "Couldn’t continue",
                "Your original is unchanged.",
                if self.job["fork"] == true {
                    ""
                } else {
                    "Retry"
                },
            ),
        };
        f.label(cv, title, heading, 20., 112., st::INK);
        for (i, line) in fp::parts::wrap(f, st::text_style(), hint, 320.)
            .iter()
            .enumerate()
        {
            st::words(cv, f, line, 20., 162. + i as f32 * 21., 320., st::TILE_INK);
        }
        let row = |cv: &mut Canvas, y: f32, cap: &str, value: &str| {
            st::tile(cv, 20., y, 320., 82., st::TILE);
            f.label(cv, fp::t().caption, cap, 40., y + 14., st::TILE_INK);
            fp::parts::clip(cv, f, fp::t().title, value, 40., y + 40., 280., st::INK);
        };
        if self.step == Step::Confirm {
            review_rows(
                cv,
                f,
                &self.account,
                &self.destination,
                string(&self.job, "repo"),
            );
        } else {
            row(
                cv,
                224.,
                "App title",
                if self.label.is_empty() {
                    if self.typing {
                        "|"
                    } else {
                        string(&self.job, "title")
                    }
                } else {
                    &self.label
                },
            );
            if self.step == Step::Edit && !self.typing {
                row(cv, 312., "Try a new title", &self.suggestion());
            } else if matches!(self.step, Step::Build | Step::Review | Step::Installed) {
                row(cv, 312., "New package", &self.id);
                st::words(
                    cv,
                    f,
                    &format!(
                        "{} bytes · {}",
                        self.built.len(),
                        &digest(&self.built)[..12]
                    ),
                    20.,
                    411.,
                    320.,
                    st::TILE_INK,
                );
                if self.step == Step::Build {
                    st::words(
                        cv,
                        f,
                        "Return to Agent after previewing.",
                        20.,
                        444.,
                        320.,
                        st::TILE_INK,
                    );
                }
            }
        }
        if self.step != Step::Confirm {
            row(cv, 494., "Upstream source", string(&self.job, "repo"));
        }
        st::words(
            cv,
            f,
            &format!(
                "{} · {}",
                &string(&self.job, "commit")[..12],
                string(&self.job, "license")
            ),
            20.,
            if self.step == Step::Confirm {
                632.
            } else {
                588.
            },
            320.,
            st::TILE_INK,
        );
        if !self.status.is_empty() {
            for (i, line) in fp::parts::wrap(f, st::text_style(), &self.status, 320.)
                .iter()
                .take(2)
                .enumerate()
            {
                st::words(cv, f, line, 20., 616. + i as f32 * 20., 320., st::INK);
            }
        }
        if !button.is_empty() {
            cv.round_rect(
                st::rect(20., 668., 320., 64.),
                64.,
                if self.down.is_some_and(|(_, y)| y >= 1336) {
                    st::KEY_PRESSED
                } else {
                    st::KEY
                },
            );
            f.label_mid(cv, fp::t().title, button, 20., 340., 688., st::GROUND);
        }
        if self.typing {
            self.keys.draw_grey(cv, fonts);
        } else {
            fp::home_indicator(cv);
        }
    }
}

impl Agent {
    pub fn receive_copy(&mut self) {
        if let Some(e) = self.editor.as_mut() {
            e.cleanup();
        }
        if let Some(mut e) = Editor::receive() {
            if e.step == Step::Account {
                if self.session.is_some() {
                    self.send_json(e.github(false));
                } else {
                    e.fail("Connect your Mac to review a fork");
                }
            }
            self.editor = Some(e);
        }
    }

    pub fn edit_event(&mut self, event: &violet::Event) {
        let Some(mut e) = self.editor.take() else {
            return;
        };
        let (x, y) = (event.x, event.y);
        if e.typing && keyboard::from_event(event).is_some() {
            e.key(keyboard::from_event(event).unwrap());
        } else if e.typing && y >= keyboard::TOP {
            for key in e.keys.touch(event.kind, x, y, &e.label) {
                e.key(key);
            }
        } else if event.kind == device::TOUCH_DOWN {
            e.down = Some((x, y));
        } else if event.kind == device::TOUCH_UP
            && e.down
                .take()
                .is_some_and(|(a, b)| (x - a).abs().max((y - b).abs()) < 24)
        {
            if e.step != Step::Creating && x < 198 && (64..198).contains(&y) {
                e.cleanup();
                self.dirty = true;
                return;
            }
            if e.typing {
                e.typing = false;
            } else if e.step == Step::Edit && (448..612).contains(&y) {
                e.typing = true;
                e.keys.stand();
            } else if e.step == Step::Edit && (624..788).contains(&y) {
                e.label = e.suggestion();
                fp::feel::haptic("tick");
            } else if (40..680).contains(&x) && (1336..1464).contains(&y) {
                e.status.clear();
                fp::feel::haptic("press");
                if e.step == Step::Confirm {
                    if self.session.is_some() {
                        self.send_json(e.github(true));
                        e.step = Step::Creating;
                        e.since = Instant::now();
                    } else {
                        e.fail("Paired Mac disconnected");
                    }
                } else if e.step == Step::Native {
                    self.composer.draft=format!("Make a private app copy from {}@{} using get_github_app. Use a new package {} only if unused. Preserve attribution, license and commit in .violet-source.json. Keep existing projects intact. Ask me what to edit, build and preview before I approve installation alongside the original. Do not publish.",string(&e.job,"repo"),string(&e.job,"commit"),e.id);
                    self.composer.typing = true;
                    self.dirty = true;
                    return;
                } else if let Err(msg) = e.action() {
                    e.status = msg;
                }
            }
        }
        self.editor = Some(e);
        self.dirty = true;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn job() -> Value {
        json!({"repo":"example/counter","original":"counter","commit":"a".repeat(40),"source":"#!/bin/python3\nTITLE = \"Count\"\nviolet.save('n', 3)\n"})
    }

    #[test]
    fn edit_changes_only_the_label_and_preserves_the_pin() {
        let v = job();
        let out = String::from_utf8(build(&v, "Alice's \"total\"").unwrap()).unwrap();
        assert!(out.contains(r#"TITLE = "Alice's \"total\"""#));
        assert!(out.contains("violet.save('n', 3)"));
        assert!(out.contains(&format!("example/counter/tree/{}", "a".repeat(40))));
        assert_eq!(v, job());
    }

    #[test]
    fn review_never_elides_the_fork_suffix() {
        let repo = format!("{}/{}-violet", "W".repeat(39), "W".repeat(93));
        let lines = name_lines(&repo, |s| s.len() <= 21);
        assert!(lines.iter().all(|line| line.len() <= 21));
        assert_eq!(lines.concat(), repo);
    }

    #[test]
    fn rejects_unsafe_jobs_and_privileged_manifests() {
        let mut v = job();
        assert!(valid(&v));
        v["repo"] = json!("owner/../other");
        assert!(!valid(&v));
        v = job();
        v["commit"] = json!("main");
        assert!(!valid(&v));
        v = job();
        v["manifest"] = json!("caps: system");
        assert!(build(&v, "My app").is_err());
    }
}
