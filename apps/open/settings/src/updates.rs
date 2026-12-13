//! Settings › Updates: fetch a signed system update feed or bundle over HTTPS
//! and stage it in the phone's other boot slot.
//!
//! A bundle (tools/ota_bundle.py) is a 512-byte signed manifest and the system
//! image. A signed feed JSON (tools/ota_feed.py) carries the bundle's 128-byte
//! signed `VOT1` manifest inline (`manifest_hex`) and its HTTPS `bundle_url`.
//! Settings sends the manifest first and the supervisor checks it (signature,
//! this phone's target/layout, not older than the running system) before any
//! of the image is downloaded; then each 64 KiB goes to the inactive slot
//! through the Open Runtime's `update` commands (runtime/open/update.rs),
//! Storage reads it all back and hashes it, and the supervisor switches the
//! slot only if that read-back digest is the signed one. Settings itself
//! decides nothing: a bundle it got wrong is refused. The next start tries the
//! new system; it is kept once it has run healthy, and otherwise the phone
//! goes back to this one by itself.
//!
//! The server is set when the image is built (VIOLET_UPDATE_URL); a build
//! without one says so.
use std::sync::{Arc, Mutex};

use violet::device::{TOUCH_DOWN, TOUCH_MOVE, TOUCH_UP};
use violet::faceplate::{
    self as fp,
    parts::{self, Row, Tone, FULL},
    tokens::{layout, space},
    Typography,
};
use violet::{Canvas, Fonts};

use super::studio;

pub const URL: Option<&str> = option_env!("VIOLET_UPDATE_URL");
const PIECE: usize = 64 << 10;
const HASH_STEP: u32 = 2048;
/// Settings' own file, which no other app can write or read (runtime/open/update.rs `staging`).
const STAGING: &str = "/data/settings.ota-staging";
const INTERRUPTED_MSG: &str = "The download was interrupted. Tap Download and install to try again.";
const CLOCK_HINT_MSG: &str = "Couldn't verify the update server: the phone's clock is not set yet. Wait for Wi-Fi time sync and try again.";

#[derive(Clone, Debug, PartialEq)]
pub enum Phase {
    Idle,
    Checking,
    Downloading { done: u64, total: u64 },
    Verifying { done: u32, total: u32 },
    /// Already running the latest signed version advertised by the feed.
    UpToDate(u32),
    /// Staged: the next start runs this version.
    Ready(u32),
    Failed(String),
}

#[derive(Clone, Debug, PartialEq)]
pub enum Outcome {
    Staged(u32),
    UpToDate(u32),
}

/// What the supervisor's refusal codes mean (supervisor.c, ota_request).
pub fn refusal(code: u32) -> &'static str {
    match code {
        1 => "The update is damaged",
        2 => "The update is for another kind of phone",
        3 => "The update is not signed by a key this phone trusts",
        4 => "The update's signature is not valid",
        5 => "The update is older than this system",
        6 => "The update does not fit this phone",
        7 => "The downloaded system does not match its signature",
        8 => "Storage could not stage the update",
        10 => "Finish starting this system first: it can be updated once it has run without trouble for a moment",
        _ => "The phone could not switch to the update",
    }
}

/// Where the bundle comes from: the download, or a test's bytes.
pub trait Source {
    fn length(&self) -> u64;
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize>;
}
impl Source for crate::fetch::Download {
    fn length(&self) -> u64 {
        self.length
    }
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        crate::fetch::Download::read(self, buf)
    }
}

/// True when `url` points to a feed JSON rather than directly to a `.vota` bundle.
pub fn is_feed_url(url: &str) -> bool {
    match crate::fetch::split(url) {
        Ok((_, _, path)) => {
            let clean = path.split('?').next().unwrap_or(path);
            !clean.ends_with(".vota")
        }
        Err(_) => !url.ends_with(".vota"),
    }
}

/// Parsed signed update feed (tools/ota_feed.py schema 1).
#[derive(Clone, Debug, PartialEq)]
pub struct Feed {
    pub board: String,
    pub version: u32,
    pub bundle_url: String,
    pub bundle_size: u64,
    pub manifest: [u8; 512],
}

fn unhex_exact(s: &str, out: &mut [u8]) -> bool {
    if s.len() != out.len() * 2 {
        return false;
    }
    for (i, slot) in out.iter_mut().enumerate() {
        let Some(pair) = s.get(i * 2..i * 2 + 2) else { return false };
        let Ok(v) = u8::from_str_radix(pair, 16) else { return false };
        *slot = v;
    }
    true
}

fn skip_ws(b: &[u8], i: &mut usize) {
    while *i < b.len() && matches!(b[*i], b' ' | b'\t' | b'\r' | b'\n') {
        *i += 1;
    }
}

fn parse_json_str(b: &[u8], i: &mut usize) -> Option<String> {
    if b.get(*i) != Some(&b'"') {
        return None;
    }
    *i += 1;
    let mut out = String::new();
    while *i < b.len() {
        let c = b[*i];
        *i += 1;
        match c {
            b'"' => return Some(out),
            b'\\' => {
                let esc = *b.get(*i)?;
                *i += 1;
                match esc {
                    b'"' => out.push('"'),
                    b'\\' => out.push('\\'),
                    b'/' => out.push('/'),
                    b'n' => out.push('\n'),
                    b'r' => out.push('\r'),
                    b't' => out.push('\t'),
                    _ => return None,
                }
            }
            0x20..=0x7e => out.push(c as char),
            _ => return None,
        }
    }
    None
}

fn parse_json_u64(b: &[u8], i: &mut usize) -> Option<u64> {
    let start = *i;
    while *i < b.len() && b[*i].is_ascii_digit() {
        *i += 1;
    }
    if *i == start {
        return None;
    }
    core::str::from_utf8(&b[start..*i]).ok()?.parse().ok()
}

/// Parse and structurally validate a schema-1 update feed JSON document.
/// Cryptographic verification of `manifest` is performed by the supervisor.
pub fn parse_feed(bytes: &[u8]) -> Result<Feed, String> {
    let mut i = 0usize;
    skip_ws(bytes, &mut i);
    if bytes.get(i) != Some(&b'{') {
        return Err("The update feed is malformed".into());
    }
    i += 1;
    let mut schema: Option<u64> = None;
    let mut board: Option<String> = None;
    let mut version: Option<u64> = None;
    let mut bundle_url: Option<String> = None;
    let mut bundle_size: Option<u64> = None;
    let mut manifest_hex: Option<String> = None;

    skip_ws(bytes, &mut i);
    if bytes.get(i) == Some(&b'}') {
        return Err("The update feed is malformed".into());
    }
    loop {
        skip_ws(bytes, &mut i);
        let key = parse_json_str(bytes, &mut i).ok_or_else(|| "The update feed is malformed".to_string())?;
        skip_ws(bytes, &mut i);
        if bytes.get(i) != Some(&b':') {
            return Err("The update feed is malformed".into());
        }
        i += 1;
        skip_ws(bytes, &mut i);
        match key.as_str() {
            "schema" => schema = Some(parse_json_u64(bytes, &mut i).ok_or("The update feed is malformed")?),
            "version" => version = Some(parse_json_u64(bytes, &mut i).ok_or("The update feed is malformed")?),
            "bundle_size" => bundle_size = Some(parse_json_u64(bytes, &mut i).ok_or("The update feed is malformed")?),
            "board" => board = Some(parse_json_str(bytes, &mut i).ok_or("The update feed is malformed")?),
            "bundle_url" => bundle_url = Some(parse_json_str(bytes, &mut i).ok_or("The update feed is malformed")?),
            "manifest_hex" => manifest_hex = Some(parse_json_str(bytes, &mut i).ok_or("The update feed is malformed")?),
            _ => {
                // Skip other flat string/number fields (e.g. bundle_sha256).
                if bytes.get(i) == Some(&b'"') {
                    let _ = parse_json_str(bytes, &mut i).ok_or("The update feed is malformed")?;
                } else {
                    let _ = parse_json_u64(bytes, &mut i).ok_or("The update feed is malformed")?;
                }
            }
        }
        skip_ws(bytes, &mut i);
        match bytes.get(i) {
            Some(&b',') => i += 1,
            Some(&b'}') => {
                i += 1;
                break;
            }
            _ => return Err("The update feed is malformed".into()),
        }
    }
    skip_ws(bytes, &mut i);
    if i != bytes.len() {
        return Err("The update feed is malformed".into());
    }
    if schema != Some(1) {
        return Err("The update feed version is not supported".into());
    }
    let board = board.filter(|b| !b.is_empty()).ok_or("The update feed is malformed")?;
    let version: u32 = version.and_then(|v| u32::try_from(v).ok()).filter(|&v| v > 0).ok_or("The update feed is malformed")?;
    let bundle_url = bundle_url.ok_or("The update feed is malformed")?;
    crate::fetch::split(&bundle_url).map_err(|_| "The update feed URL must use HTTPS".to_string())?;
    let bundle_size = bundle_size.ok_or("The update feed is malformed")?;
    if bundle_size > crate::fetch::MAX_BUNDLE {
        return Err("The update does not fit this phone".into());
    }
    let manifest_hex = manifest_hex.ok_or("The update feed is malformed")?;
    let mut manifest = [0u8; 512];
    if !unhex_exact(&manifest_hex, &mut manifest[..128]) || &manifest[..4] != b"VOT1" {
        return Err("The update is damaged".into());
    }
    let m_version = u32::from_le_bytes([manifest[8], manifest[9], manifest[10], manifest[11]]);
    let image_len = u32::from_le_bytes([manifest[20], manifest[21], manifest[22], manifest[23]]);
    if m_version != version || image_len == 0 {
        return Err("The update is damaged".into());
    }
    let sectors = image_len.div_ceil(512);
    if bundle_size != 512 + 512 * u64::from(sectors) {
        return Err("The update is damaged".into());
    }
    Ok(Feed { board, version, bundle_url, bundle_size, manifest })
}

fn field(answer: &str, key: &str) -> Option<u32> {
    violet::fields(answer).get(key).and_then(|v| v.parse().ok())
}

pub fn format_download_error(err: &std::io::Error, clock_set: bool) -> String {
    if crate::fetch::is_tls_time_error(err) && !clock_set {
        return CLOCK_HINT_MSG.into();
    }
    if err.kind() == std::io::ErrorKind::UnexpectedEof {
        return INTERRUPTED_MSG.into();
    }
    format!("Couldn't download: {err}")
}

/// Loop reads from `src` until `want` bytes have been collected, so short TLS
/// records never trigger false sector-alignment or cut-off errors.
fn read_exact_chunk(src: &mut dyn Source, buf: &mut [u8], want: usize) -> Result<usize, String> {
    let mut got = 0usize;
    while got < want {
        let n = src.read(&mut buf[got..want]).map_err(|e| {
            if e.kind() == std::io::ErrorKind::UnexpectedEof {
                INTERRUPTED_MSG.to_string()
            } else {
                format!("Download failed: {e}")
            }
        })?;
        if n == 0 {
            return Err(INTERRUPTED_MSG.into());
        }
        got += n;
    }
    Ok(got)
}

// A zero capacity does not identify the cause. Storage also returns it when
// its disk cannot open, the running image cannot be matched, or target firmware
// validation fails. Do not claim that a physical slot is missing.
const UPDATE_STORAGE_UNAVAILABLE: &str =
    "Update storage unavailable. Connect to a Mac for repair";

fn check_slot_ready(sys: &mut dyn FnMut(&str) -> String) -> Result<u32, String> {
    let info = sys("update info");
    let slot = field(&info, "slot").unwrap_or(0);
    if slot < 2 {
        return Err(UPDATE_STORAGE_UNAVAILABLE.into());
    }
    // While this system is itself a trial, the other slot is the only one
    // known to start: Storage refuses to touch it.
    if field(&info, "trial") != Some(0) {
        return Err(refusal(10).into());
    }
    Ok(slot)
}

fn stream_hash_and_apply(
    src: &mut dyn Source,
    sectors: u32,
    sys: &mut dyn FnMut(&str) -> String,
    stage: &mut dyn FnMut(&[u8]) -> std::io::Result<()>,
    progress: &mut dyn FnMut(Phase),
) -> Result<u32, String> {
    let mut piece = vec![0u8; PIECE];
    let mut sector = 0u32;
    let total_bytes = 512 * u64::from(sectors);
    while sector < sectors {
        progress(Phase::Downloading { done: 512 * u64::from(sector), total: total_bytes });
        let want = PIECE.min((sectors - sector) as usize * 512);
        let n = read_exact_chunk(src, &mut piece, want)?;
        if n == 0 || n % 512 != 0 {
            return Err(INTERRUPTED_MSG.into());
        }
        stage(&piece[..n]).map_err(|e| format!("Couldn't stage: {e}"))?;
        if !sys(&format!("update write {sector}")).starts_with("ok") {
            return Err(refusal(8).into());
        }
        sector += (n / 512) as u32;
    }
    let mut hashed = 0;
    while hashed < sectors {
        progress(Phase::Verifying { done: hashed, total: sectors });
        let n = (sectors - hashed).min(HASH_STEP);
        let answer = sys(&format!("update hash {hashed} {n}"));
        if answer.strip_prefix("ok ").and_then(|v| v.trim().parse::<u32>().ok()) != Some(hashed + n) {
            return Err(refusal(8).into());
        }
        hashed += n;
    }
    let applied = sys("update apply");
    if !applied.starts_with("ok") {
        return Err(refusal(field(&applied, "refused").unwrap_or(9)).into());
    }
    Ok(field(&applied, "version").unwrap_or(0))
}

/// Direct `.vota` bundle install: `sys` is /dev/violet/sys, `stage` writes the
/// next piece where the runtime takes it from. Returns the staged version.
pub fn install(
    src: &mut dyn Source,
    sys: &mut dyn FnMut(&str) -> String,
    stage: &mut dyn FnMut(&[u8]) -> std::io::Result<()>,
    progress: &mut dyn FnMut(Phase),
) -> Result<u32, String> {
    let slot = check_slot_ready(sys)?;
    if src.length() < 1024 {
        return Err("The update is damaged".into());
    }
    let mut manifest = [0u8; 512];
    read_exact_chunk(src, &mut manifest, 512).map_err(|_| "The update is damaged".to_string())?;
    let image_len = u32::from_le_bytes([manifest[20], manifest[21], manifest[22], manifest[23]]);
    let sectors = image_len.div_ceil(512);
    if image_len == 0 || src.length() != 512 + 512 * u64::from(sectors) || sectors + 1 > slot {
        return Err("The update does not fit this phone".into());
    }
    // The supervisor checks the manifest before anything else is fetched.
    stage(&manifest).map_err(|e| format!("Couldn't stage: {e}"))?;
    if !sys("update manifest").starts_with("ok") {
        return Err(refusal(8).into());
    }
    let checked = sys("update check");
    if !checked.starts_with("ok") {
        return Err(refusal(field(&checked, "refused").unwrap_or(8)).into());
    }
    stream_hash_and_apply(src, sectors, sys, stage, progress)
}

/// Signed feed install: parse `feed_bytes`, verify its `VOT1` manifest through
/// the supervisor BEFORE downloading the bundle, return `Outcome::UpToDate` if
/// already running that version, otherwise stream `feed.bundle_url` and assert
/// its leading 512-byte manifest matches the verified feed manifest.
pub fn install_from_feed<S: Source>(
    feed_bytes: &[u8],
    open_bundle: &mut dyn FnMut(&str) -> Result<S, String>,
    sys: &mut dyn FnMut(&str) -> String,
    stage: &mut dyn FnMut(&[u8]) -> std::io::Result<()>,
    progress: &mut dyn FnMut(Phase),
) -> Result<Outcome, String> {
    let slot = check_slot_ready(sys)?;
    let feed = parse_feed(feed_bytes)?;
    let image_len = u32::from_le_bytes([feed.manifest[20], feed.manifest[21], feed.manifest[22], feed.manifest[23]]);
    let sectors = image_len.div_ceil(512);
    if sectors + 1 > slot {
        return Err("The update does not fit this phone".into());
    }
    // Supervisor cryptographically verifies the feed's VOT1 manifest before any bundle download.
    stage(&feed.manifest).map_err(|e| format!("Couldn't stage: {e}"))?;
    if !sys("update manifest").starts_with("ok") {
        return Err(refusal(8).into());
    }
    let checked = sys("update check");
    if !checked.starts_with("ok") {
        return Err(refusal(field(&checked, "refused").unwrap_or(8)).into());
    }
    if let Some(running) = field(&checked, "system") {
        if feed.version == running {
            return Ok(Outcome::UpToDate(running));
        }
    }
    let mut src = open_bundle(&feed.bundle_url)?;
    if src.length() != feed.bundle_size {
        return Err("The downloaded system does not match the update feed".into());
    }
    let mut stream_manifest = [0u8; 512];
    read_exact_chunk(&mut src, &mut stream_manifest, 512)?;
    if stream_manifest != feed.manifest {
        return Err("The downloaded system does not match its signature".into());
    }
    let v = stream_hash_and_apply(&mut src, sectors, sys, stage, progress)?;
    Ok(Outcome::Staged(v))
}

/// Run an update session with wakelock protection and guaranteed staging cleanup
/// on every Ok or Err exit path.
pub fn run_update<S: Source>(
    url: &str,
    fetch_feed: &mut dyn FnMut(&str) -> Result<Vec<u8>, String>,
    open_bundle: &mut dyn FnMut(&str) -> Result<S, String>,
    sys: &mut dyn FnMut(&str) -> String,
    stage: &mut dyn FnMut(&[u8]) -> std::io::Result<()>,
    cleanup: &mut dyn FnMut(),
    progress: &mut dyn FnMut(Phase),
) -> Result<Outcome, String> {
    cleanup();
    let _ = sys("wakelock 1");
    let result = if is_feed_url(url) {
        match fetch_feed(url) {
            Ok(bytes) => install_from_feed(&bytes, open_bundle, sys, stage, progress),
            Err(e) => Err(e),
        }
    } else {
        match open_bundle(url) {
            Ok(mut src) => install(&mut src, sys, stage, progress).map(Outcome::Staged),
            Err(e) => Err(e),
        }
    };
    cleanup();
    let _ = sys("wakelock 0");
    result
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CustomBuild {
    pub mac_name: String,
    pub title: String,
}

impl CustomBuild {
    pub fn parse_setting(raw: &str) -> Option<Self> {
        let s = raw.trim();
        if s.is_empty() || s == "-" || s.starts_with("error") {
            return None;
        }
        let mut parts = s.splitn(2, '|');
        let mac = parts.next()?.trim().replace('~', " ");
        let title = parts.next().unwrap_or("Personal build").trim().replace('~', " ");
        if mac.is_empty() || mac == "-" {
            return None;
        }
        Some(Self {
            mac_name: mac,
            title: if title.is_empty() || title == "-" { "Personal build".into() } else { title },
        })
    }

    pub fn read() -> Option<Self> {
        let raw = violet::sys("get agent.custom_os");
        if let Some(cb) = Self::parse_setting(&raw) {
            return Some(cb);
        }
        let body = std::fs::read_to_string("/data/custom_os.json").ok()?;
        let b = body.as_bytes();
        let mut i = 0;
        let mut mac_name = None;
        let mut title = None;
        skip_ws(b, &mut i);
        if b.get(i) != Some(&b'{') {
            return None;
        }
        i += 1;
        while i < b.len() {
            skip_ws(b, &mut i);
            if b.get(i) == Some(&b'}') {
                break;
            }
            let key = parse_json_str(b, &mut i)?;
            skip_ws(b, &mut i);
            if b.get(i) != Some(&b':') {
                break;
            }
            i += 1;
            skip_ws(b, &mut i);
            if b.get(i) == Some(&b'"') {
                let val = parse_json_str(b, &mut i)?;
                match key.as_str() {
                    "mac_name" => mac_name = Some(val),
                    "title" => title = Some(val),
                    _ => {}
                }
            } else {
                while i < b.len() && b[i] != b',' && b[i] != b'}' {
                    i += 1;
                }
            }
            skip_ws(b, &mut i);
            if b.get(i) == Some(&b',') {
                i += 1;
            }
        }
        let mac = mac_name.filter(|s| !s.trim().is_empty())?;
        Some(Self {
            mac_name: mac,
            title: title.filter(|s| !s.trim().is_empty()).unwrap_or_else(|| "Personal build".into()),
        })
    }
}

pub struct App {
    pub exit: bool,
    phase: Arc<Mutex<Phase>>,
    /// The running system's version, once the supervisor has said.
    system: Option<u32>,
    /// Which slot runs ("Running from slot A", or that update storage is unavailable), and whether
    /// it is still on trial.
    slot: String,
    trial: bool,
    pressed: bool,
    revert_pressed: bool,
    back: bool,
    /// Active personal Mac build (overlay or custom OS), kept strictly separate from Official VioletOS.
    custom_build: Option<CustomBuild>,
    cmd_seq: u32,
    /// How far its two keys have gone down: on the spring `press`, not in one frame. 0 the
    /// back key, 1 Download and install.
    presses: parts::Presses,
    fonts: Typography,
    /// (9 Dec) How many applications the image carries (/apps/.home), for the build's third part.
    apps: usize,
    /// The clock the ring turns on while a part of the build is fetched.
    born: std::time::Instant,
}

impl App {
    pub fn new() -> App {
        App {
            exit: false,
            phase: Arc::new(Mutex::new(Phase::Idle)),
            system: None,
            slot: String::new(),
            trial: false,
            pressed: false,
            revert_pressed: false,
            back: false,
            custom_build: None,
            cmd_seq: 0,
            presses: parts::Presses::default(),
            fonts: Typography::load(),
            apps: 0,
            born: std::time::Instant::now(),
        }
    }
    /// An update is staged: the next start runs it.
    pub fn ready(&self) -> bool {
        matches!(self.phase(), Phase::Ready(_))
    }
    fn phase(&self) -> Phase {
        self.phase.lock().unwrap().clone()
    }
    fn busy(&self) -> bool {
        matches!(self.phase(), Phase::Checking | Phase::Downloading { .. } | Phase::Verifying { .. })
    }
    pub fn enter(&mut self) {
        self.exit = false;
        self.pressed = false;
        self.revert_pressed = false;
        // (the page is seen anew: a key held as it went is at rest)
        self.presses.clear();
        let info = violet::sys("update info");
        let fields = violet::fields(&info);
        self.slot = match (fields.get("slot").map(String::as_str), fields.get("running")) {
            (Some("0") | None, _) => "Update storage unavailable".into(),
            (_, Some(r)) => format!("Running from slot {}", r.to_uppercase()),
            _ => String::new(),
        };
        self.trial = fields.get("trial").map(String::as_str) == Some("1");
        self.apps = std::fs::read_to_string("/apps/.home").unwrap_or_default().lines().filter(|l| !l.split('\t').next().unwrap_or("").trim().is_empty()).count();
        // A check with no update staged still says which version runs.
        self.system = field(&violet::sys("update check"), "system");
        self.custom_build = CustomBuild::read();
        println!("settings: updates, system={:?} {} custom={:?}", self.system, self.slot, self.custom_build);
    }
    pub fn animating(&self) -> bool {
        self.busy()
    }
    /// A key on its way down or back: it needs every frame until it rests.
    pub fn moving(&self) -> bool {
        self.presses.moving()
    }
    pub fn start(&mut self) {
        let Some(url) = URL else { return };
        if self.busy() {
            return;
        }
        *self.phase.lock().unwrap() = Phase::Checking;
        let _ = violet::sys("set ui.update dl|0|0");
        let phase = self.phase.clone();
        let last_pct = std::sync::atomic::AtomicU8::new(255);
        std::thread::spawn(move || {
            println!("settings: update from {url}");
            let set = |p: Phase| {
                match &p {
                    Phase::Downloading { done, total } => {
                        let pct = ((*done * 80) / (*total).max(1)).min(80) as u8;
                        if last_pct.swap(pct, std::sync::atomic::Ordering::Relaxed) != pct {
                            let _ = violet::sys(&format!("set ui.update dl|0|{pct}"));
                        }
                    }
                    Phase::Verifying { done, total } => {
                        let pct = (80 + (u64::from(*done) * 20) / u64::from(*total).max(1)).min(99) as u8;
                        if last_pct.swap(pct, std::sync::atomic::Ordering::Relaxed) != pct {
                            let _ = violet::sys(&format!("set ui.update ver|0|{pct}"));
                        }
                    }
                    Phase::Ready(v) => {
                        let _ = violet::sys(&format!("set ui.update ready|{v}"));
                    }
                    Phase::UpToDate(_) | Phase::Failed(_) => {
                        let _ = violet::sys("set ui.update -");
                    }
                    _ => {}
                }
                *phase.lock().unwrap() = p;
            };
            let clock_set = || violet::time::network_time().is_some();
            let result = run_update(
                url,
                &mut |u| crate::fetch::fetch_small(u).map_err(|e| format_download_error(&e, clock_set())),
                &mut |u| crate::fetch::Download::open(u).map_err(|e| format_download_error(&e, clock_set())),
                &mut |line| violet::sys(line),
                &mut |bytes| std::fs::write(STAGING, bytes),
                &mut || {
                    let _ = std::fs::remove_file(STAGING);
                },
                &mut |p| set(p),
            );
            match result {
                Ok(Outcome::Staged(v)) => {
                    println!("settings: update staged version={v}");
                    set(Phase::Ready(v));
                    // the update is ready (handset.js `update`)
                    violet::faceplate::feel::haptic("success");
                }
                Ok(Outcome::UpToDate(v)) => {
                    println!("settings: update up to date version={v}");
                    set(Phase::UpToDate(v));
                }
                Err(e) => {
                    println!("settings: update failed: {e}");
                    set(Phase::Failed(e));
                }
            }
        });
    }
    /// The page from its top: the list, the progress and its line, the note, and the key
    /// the page is for at the end of its body (handset.js `updates`). Logical pixels: the
    /// tops of the list, the progress, the line, the note and the key.
    fn plan(&self, phase: &Phase) -> (f32, Option<f32>, f32, f32, Option<f32>) {
        let f = &self.fonts;
        let gap = layout::STACK_LG;
        let mut y = if studio::on() { studio::PAGE_TOP } else { parts::title_top(true) + fp::t().readout_md.line + layout::STACK_MD };
        let list = y + studio::label_top() + parts::caption_style().line + layout::STACK_SM;
        y = list + studio::list_height_any(f, &self.rows()) + gap;
        let bar = matches!(phase, Phase::Checking | Phase::Downloading { .. } | Phase::Verifying { .. } | Phase::Ready(_)).then_some(y);
        if bar.is_some() {
            y += BAR + layout::STACK_MD;
        }
        let line = y;
        y += parts::wrap(f, fp::t().label, &line_of(phase).0, FULL - 2.0 * layout::PAD).len() as f32 * fp::t().label.line + gap;
        let note = y;
        y += parts::note_height(f, NOTE, FULL) + gap;
        let key = (URL.is_some() || matches!(phase, Phase::Ready(_))).then_some(y);
        (list, bar, line, note, key)
    }

    fn rows(&self) -> Vec<Row> {
        let version = Row::new("VioletOS").value(self.system.map_or(String::new(), |v| format!("version {v}")));
        let slot = if self.trial { Row::new(self.slot.clone()).caption("still on trial") } else { Row::new(self.slot.clone()) };
        if self.slot.is_empty() { vec![version] } else { vec![version, slot] }
    }

    fn on_key(&self, x: f32, y: f32) -> bool {
        if studio::on() {
            let phase = self.phase();
            let has_custom = self.custom_build.is_some();
            let (top, h) = build::card(&self.fonts, &build::card_words(&phase, URL.is_some()).1, has_custom);
            return build::pressable(&phase, URL.is_some()) && (studio::X..studio::X + studio::W).contains(&x) && (top..top + h).contains(&y);
        }
        let Some(top) = self.plan(&self.phase()).4 else { return false };
        (layout::MARGIN..layout::MARGIN + FULL).contains(&x) && y >= top && y < top + key_h()
    }

    fn on_revert_key(&self, x: f32, y: f32) -> bool {
        if self.custom_build.is_none() || self.busy() {
            return false;
        }
        if studio::on() {
            let (top, h) = build::custom_card();
            return (studio::X..studio::X + studio::W).contains(&x) && (top..top + h).contains(&y);
        }
        let phase = self.phase();
        let (_, _, _, note, key) = self.plan(&phase);
        let base = if let Some(ky) = key {
            ky + key_h() + layout::STACK_LG
        } else {
            note + parts::note_height(&self.fonts, NOTE, FULL) + layout::STACK_LG
        };
        let top = base + parts::caption_style().line + layout::STACK_SM + studio::ROW_TWO + layout::STACK_SM;
        (layout::MARGIN..layout::MARGIN + FULL).contains(&x) && y >= top && y < top + key_h()
    }

    fn revert_custom_os(&mut self) {
        self.cmd_seq = self.cmd_seq.wrapping_add(1);
        println!("settings: returning to official VioletOS (cmd_seq={})", self.cmd_seq);
        let _ = violet::sys("overlay revert");
        let _ = std::fs::remove_file("/data/custom_os.json");
        let _ = violet::sys("set agent.custom_os -");
        let _ = violet::sys(&format!("set agent.cmd {}:revert_custom_os", self.cmd_seq));
        self.custom_build = None;
        violet::faceplate::feel::haptic("success");
    }

    fn restart(&mut self) {
        println!("settings: update ready -> power reboot");
        let answer = violet::sys("power reboot");
        println!("settings: power reboot -> {answer}");
        if answer != "ok" {
            let fallback = violet::sys("power off");
            println!("settings: power reboot fallback power off -> {fallback}");
        }
    }
    pub fn touch(&mut self, kind: u16, x: i32, y: i32) {
        let (x, y) = (x as f32 / fp::SCALE, y as f32 / fp::SCALE);
        match kind {
            TOUCH_DOWN => {
                self.pressed = self.on_key(x, y) && !self.busy();
                self.revert_pressed = self.on_revert_key(x, y);
                self.back = studio::back_hit_any(x, y);
                // Download and install (strong) and the back key (square) are felt as they go down
                if self.pressed || self.revert_pressed || self.back {
                    violet::faceplate::feel::haptic("press");
                }
            }
            TOUCH_MOVE => {
                self.pressed &= self.on_key(x, y);
                self.revert_pressed &= self.on_revert_key(x, y);
                self.back &= studio::back_hit_any(x, y);
            }
            TOUCH_UP => {
                if self.back && studio::back_hit_any(x, y) && !self.busy() {
                    self.exit = true;
                } else if self.pressed && self.on_key(x, y) {
                    if matches!(self.phase(), Phase::Ready(_)) {
                        self.restart();
                    } else {
                        self.start();
                    }
                } else if self.revert_pressed && self.on_revert_key(x, y) {
                    self.revert_custom_os();
                }
                self.pressed = false;
                self.revert_pressed = false;
                self.back = false;
            }
            _ => {}
        }
    }

    /// Not busy downloading or installing: the left edge draws it back to the menu (as its
    /// back key does).
    pub fn at_top(&self) -> bool {
        !self.busy()
    }

    /// A finger that was this page's draws the page back now: nothing it touched is pressed.
    pub fn cancel_touch(&mut self) {
        self.pressed = false;
        self.revert_pressed = false;
        self.back = false;
    }

    pub fn draw(&self, c: &mut Canvas, _old: &Fonts) {
        let f = &self.fonts;
        let phase = self.phase();
        if studio::on() {
            // (9 Dec) in Studio the page is the build of the system the phone runs
            parts::ground(c);
            studio::head(c, f, "Updates", self.back, self.presses.travel(0, self.back));
            build::draw(
                c,
                f,
                &phase,
                self.system,
                self.apps,
                URL.is_some(),
                self.pressed,
                self.custom_build.as_ref(),
                self.revert_pressed,
                self.born.elapsed().as_secs_f64(),
            );
            fp::home_indicator(c);
            return;
        }
        parts::ground(c);
        studio::head(c, f, "Updates", self.back, self.presses.travel(0, self.back));
        let x = layout::MARGIN;
        let (list, bar, line, note, key) = self.plan(&phase);
        studio::label_any(c, f, "This system", x, list - parts::caption_style().line - layout::STACK_SM);
        studio::list_any(c, f, x, list, &self.rows(), None);
        let g = fp::g();
        if let Some(y) = bar {
            // fp-progress lg: level while it downloads (to 80) and verifies (80 to 100), full and
            // active when ready
            let (share, tone) = match &phase {
                Phase::Downloading { done, total } => (*done as f32 / (*total).max(1) as f32 * 0.8, fp::b().level),
                Phase::Verifying { done, total } => (0.8 + *done as f32 / (*total).max(1) as f32 * 0.2, fp::b().level),
                Phase::Ready(_) => (1.0, fp::b().active),
                _ => (0.0, fp::b().level),
            };
            let (bx, w) = (x + layout::PAD, FULL - 2.0 * layout::PAD);
            let trough = fp::bounds(bx, y, w, BAR);
            fp::inner(c, trough, parts::well(false));
            let clip = c.clip();
            c.set_clip(clip.intersect(fp::bounds(bx, y, w * share.clamp(0.0, 1.0), BAR)));
            fp::inner(c, trough, tone);
            c.set_clip(clip);
        }
        let (words, fault) = line_of(&phase);
        for (i, l) in parts::wrap(f, fp::t().label, &words, FULL - 2.0 * layout::PAD).iter().enumerate() {
            f.label(c, fp::t().label, l, x + layout::PAD, line + i as f32 * fp::t().label.line, if fault { g.fault } else { g.ink_2 });
        }
        parts::note(c, f, NOTE, x, note, FULL);
        if let (Some(y), true) = (key, studio::on()) {
            // (Studio: the key at the end of the body is the black one, 63 high, its picture before its word)
            let h = key_h();
            let busy = self.busy();
            fp::studio::key(c, f, x, y, FULL, h, if busy { "" } else { "Download and install" }, true, self.pressed, if busy { 0.0 } else { 20.0 }, |c, mx, my, side, ink| fp::icon(c, "download", mx, my, side, ink));
            if busy {
                super::faceplate::spinner(c, x + FULL / 2.0, y + h / 2.0, fp::tokens::size::ICON_MD, fp::studio::ON_KEY, fp::studio::KEY);
            }
        } else if let Some(y) = key {
            let h = fp::look().key;
            if self.busy() {
                // loading: the key keeps its tone and shows only the spinner
                parts::key_moving(c, f, x, y, FULL, h, "", None, Tone::Strong, false, self.presses.travel(1, false));
                let b = fp::b();
                super::faceplate::spinner(c, x + FULL / 2.0, y + h / 2.0, fp::tokens::size::ICON_MD, b.on_strong, b.strong);
            } else if matches!(phase, Phase::Ready(_)) {
                parts::large_key_moving(c, f, (x, y, FULL, h), "Restart to update", "power", Tone::Strong, self.pressed, self.presses.travel(1, self.pressed));
            } else {
                parts::large_key_moving(c, f, (x, y, FULL, h), "Download and install", "download", Tone::Strong, self.pressed, self.presses.travel(1, self.pressed));
            }
        }
        if let Some(cb) = &self.custom_build {
            let base = if let Some(ky) = key {
                ky + key_h() + layout::STACK_LG
            } else {
                note + parts::note_height(f, NOTE, FULL) + layout::STACK_LG
            };
            studio::label_any(c, f, "From your Mac", x, base);
            let row_y = base + parts::caption_style().line + layout::STACK_SM;
            let row = Row::new(format!("Custom build from {}", cb.mac_name)).caption(cb.title.clone());
            studio::list_any(c, f, x, row_y, &[row], None);
            let btn_y = row_y + studio::ROW_TWO + layout::STACK_SM;
            parts::key_moving(c, f, x, btn_y, FULL, key_h(), "Return to official VioletOS", None, Tone::Key, self.revert_pressed, 0.0);
        }
        fp::home_indicator(c);
    }
}

/// The height of the key the page is for (in Studio the black key of 63).
fn key_h() -> f32 {
    if studio::on() {
        studio::KEY_H
    } else {
        fp::look().key
    }
}

/// fp-progress size lg: 12 high (handoff/screens/updates-downloading.json).
const BAR: f32 = space::S12;
const NOTE: &str = "The new system starts as a trial. It is kept once it has run without trouble; if it does not start properly, the phone goes back to this one by itself.";

/// The line under the progress, and whether it reports a fault.
fn line_of(phase: &Phase) -> (String, bool) {
    match phase {
        Phase::Idle if URL.is_none() => ("This build has no update server".into(), false),
        Phase::Idle => ("Updates come signed by the system\u{2019}s own key".into(), false),
        Phase::Checking => ("Checking the update\u{2026}".into(), false),
        Phase::Downloading { done, total } => (format!("Downloading\u{2026} {}%", (done * 80 / (*total).max(1)).min(80)), false),
        Phase::Verifying { done, total } => (format!("Verifying\u{2026} {}%", (80 + u64::from(*done) * 20 / u64::from(*total).max(1)).min(99)), false),
        Phase::UpToDate(v) => (format!("VioletOS version {v} is up to date"), false),
        Phase::Ready(v) => (format!("Version {v} is ready. Tap to restart."), false),
        Phase::Failed(e) => (e.clone(), true),
    }
}

/// (9 Dec, faceplate 7858068: handset.js `updates` in Studio, os/looks.css `.hs-build`, `.hs-step`,
/// `.hs-done`, `interactions.updates`; reference owner-settings-updates) Settings › Updates in
/// Studio, the website's Build screen made the phone's page: the version as the page's figure,
/// the four parts of a build as rows 86 high (9 Dec: Settings' one rule, 14/20, 26 in), each a black disc with a white tick when done, a
/// turning ring while it is fetched, a grey disc while it waits; at the foot the black card that
/// says where the phone stands. What it shows is the update's own state (`Phase`): a download
/// fills the first four fifths of the parts, the check of what came the last fifth.
mod build {
    use super::{line_of, CustomBuild, Phase};
    use crate::studio;
    use violet::faceplate::{self as fp, interactions, studio as st, Style, Typography};
    use violet::{Canvas, Color, Rect};

    /// The figure's block (`.st-cellfig`), then 24, the parts, 24, the card. (9 Dec, the owner:
    /// "the containers don't follow consistent padding": a part and the card are rows of
    /// Settings, 86 high with their two lines, every line one line.)
    const STEP_H: f32 = studio::ROW_TWO;
    const STEP_H_COMPACT: f32 = 66.0;
    const CARD_H: f32 = studio::ROW_TWO;
    const CARD_H_COMPACT: f32 = 74.0;
    const CUSTOM_H: f32 = 76.0;
    const STACK: f32 = 24.0;
    const STACK_COMPACT: f32 = 14.0;
    /// A part's words 26 in, its disc 26 from its end; the card's disc 26 in, its words 18 after it.
    const STEP_IN: f32 = 26.0;
    const STEP_END: f32 = 26.0;
    const DISC: f32 = 32.0;
    const CARD_IN: f32 = 26.0;
    const CARD_DISC: f32 = 40.0;
    const CARD_GAP: f32 = 18.0;
    const RING: f32 = 28.0;
    /// The grey of a part that waits (#E0E0E0), the card's second line (white at .64).
    const WAITS: Color = 0xFFE0E0E0;
    const CARD_SOFT: Color = 0xA3FFFFFF;
    const WHITE: Color = 0xFFFF_FFFF;
    const WHITE_PRESSED: Color = 0xFFF2_F2F2;
    const DASH_INK: Color = 0xFF22_2222;

    fn stack(has_custom: bool) -> f32 {
        if has_custom { STACK_COMPACT } else { STACK }
    }

    fn step_h(has_custom: bool) -> f32 {
        if has_custom { STEP_H_COMPACT } else { STEP_H }
    }

    fn steps_top(has_custom: bool) -> f32 {
        studio::PAGE_TOP + studio::FIGURE_H + stack(has_custom)
    }

    fn card_top(has_custom: bool) -> f32 {
        steps_top(has_custom) + 4.0 * step_h(has_custom) + 3.0 * studio::seam() + stack(has_custom)
    }

    pub fn custom_card() -> (f32, f32) {
        let top = card_top(true) + CARD_H_COMPACT + STACK_COMPACT;
        (top, CUSTOM_H)
    }

    /// A part's name and what it is (14/20, the soft ink): -0.12 px of tracking.
    fn name_style() -> Style {
        Style { tracking_em: -0.12 / 14.0, ..st::text_style() }
    }

    fn what_style() -> Style {
        Style { tracking_em: -0.12 / 14.0, ..st::text_style() }
    }

    /// The card's first line and its second (14/20: one size of type, as every row).
    fn title_style() -> Style {
        Style { tracking_em: -0.12 / 14.0, ..st::text_style() }
    }

    fn card_w() -> f32 {
        studio::W - 2.0 * CARD_IN - CARD_DISC - CARD_GAP
    }

    /// How far the build has come, 0 to 1, and whether something is being fetched.
    fn progress(phase: &Phase) -> (f32, bool) {
        match phase {
            Phase::Checking => (0.0, true),
            Phase::Downloading { done, total } => (*done as f32 / (*total).max(1) as f32 * 0.8, true),
            Phase::Verifying { done, total } => (0.8 + *done as f32 / (*total).max(1) as f32 * 0.2, true),
            Phase::Ready(_) => (1.0, false),
            _ => (0.0, false),
        }
    }

    #[derive(Clone, Copy, PartialEq, Debug)]
    pub enum Step {
        Done,
        Busy,
        Waits,
    }

    /// Each part's state: all done when nothing is fetched (the system on the phone was built
    /// whole), else done up to the one being fetched, which turns, the rest waiting.
    pub fn steps(phase: &Phase) -> [Step; 4] {
        let (k, busy) = progress(phase);
        let at = ((k * 4.0).floor() as usize).min(3);
        std::array::from_fn(|j| if !busy || j < at { Step::Done } else if j == at { Step::Busy } else { Step::Waits })
    }

    /// The card's two lines, and its disc: a tick (done or ready), the ring (fetching), the
    /// download arrow (nothing asked yet: the card is the key that asks).
    pub fn card_words(phase: &Phase, server: bool) -> (&'static str, String, &'static str) {
        match phase {
            Phase::Ready(v) => ("Tap to restart", format!("Version {v} is ready to start"), "tick"),
            Phase::Checking | Phase::Downloading { .. } | Phase::Verifying { .. } => ("", "the phone keeps working meanwhile".into(), "ring"),
            Phase::Failed(e) if e == super::UPDATE_STORAGE_UNAVAILABLE =>
                ("Update storage unavailable", "Connect to a Mac for repair".into(), "download"),
            Phase::Failed(e) => ("Not updated", e.clone(), "download"),
            Phase::Idle if server => ("Download and install", "Violet OS, installed on this phone".into(), "download"),
            _ => ("Up to date", "Violet OS, installed on this phone".into(), "tick"),
        }
    }

    /// The card is the key that asks for an update (when there is a server and nothing is on its
    /// way) or restarts into a staged update once ready.
    pub fn pressable(phase: &Phase, server: bool) -> bool {
        matches!(phase, Phase::Ready(_))
            || (server && !matches!(phase, Phase::Checking | Phase::Downloading { .. } | Phase::Verifying { .. }))
    }

    /// The card's second line: one line, cut with "…" (a pill never grows).
    fn lines(f: &Typography, second: &str) -> Vec<String> {
        vec![fp::parts::one_line_text(f, what_style(), second, card_w())]
    }

    /// The card's top and height: a row's, 86 (or 74 when the lower personal build row is also shown).
    pub fn card(_f: &Typography, _second: &str, has_custom: bool) -> (f32, f32) {
        (card_top(has_custom), if has_custom { CARD_H_COMPACT } else { CARD_H })
    }

    fn draw_dashed_rect(cv: &mut Canvas, r: Rect, ink: Color) {
        let s = fp::SCALE;
        let stroke = (1.5 * s).max(1.5);
        let inset = stroke * 0.5 + 0.5;
        let x0 = r.x0 as f32 + inset;
        let y0 = r.y0 as f32 + inset;
        let x1 = r.x1 as f32 - inset;
        let y1 = r.y1 as f32 - inset;
        let rad = (st::ROW_RADIUS * s).min((x1 - x0) * 0.5).min((y1 - y0) * 0.5);
        let dash = 5.0 * s;
        let gap = 4.0 * s;
        let seg = |cv: &mut Canvas, ax: f32, ay: f32, bx: f32, by: f32| {
            let dx = bx - ax;
            let dy = by - ay;
            let len = (dx * dx + dy * dy).sqrt();
            if len < 0.5 {
                return;
            }
            let (ux, uy) = (dx / len, dy / len);
            let mut t = 0.0;
            while t < len {
                let end = (t + dash).min(len);
                cv.line(ax + ux * t, ay + uy * t, ax + ux * end, ay + uy * end, stroke, ink);
                t += dash + gap;
            }
        };
        seg(cv, x0 + rad, y0, x1 - rad, y0);
        seg(cv, x1, y0 + rad, x1, y1 - rad);
        seg(cv, x1 - rad, y1, x0 + rad, y1);
        seg(cv, x0, y1 - rad, x0, y0 + rad);
    }

    /// The tick of a done part: the design's path M6.5 12.5 l3.5 3.5 7.5-8 in a box of 18 (of 24),
    /// 2.2 of the box's units thick.
    fn tick(cv: &mut Canvas, cx: f32, cy: f32, ink: Color) {
        let s = fp::SCALE;
        let k = 18.0 / 24.0;
        let p = |x: f32, y: f32| ((cx - 9.0 + x * k) * s, (cy - 9.0 + y * k) * s);
        let (a, b, c) = (p(6.5, 12.5), p(10.0, 16.0), p(17.5, 8.0));
        let w = 2.2 * k * s;
        cv.line(a.0, a.1, b.0, b.1, w, ink);
        cv.line(b.0, b.1, c.0, c.1, w, ink);
    }

    #[allow(clippy::too_many_arguments)]
    pub fn draw(
        cv: &mut Canvas,
        f: &Typography,
        phase: &Phase,
        system: Option<u32>,
        apps: usize,
        server: bool,
        pressed: bool,
        custom_build: Option<&CustomBuild>,
        revert_pressed: bool,
        t: f64,
    ) {
        let s = fp::SCALE;
        let has_custom = custom_build.is_some();
        let busy = progress(phase).1;
        let version = match phase {
            Phase::Ready(v) | Phase::UpToDate(v) => v.to_string(),
            _ => system.map_or("\u{2013}".into(), |v| v.to_string()),
        };
        let say = if busy { "building the next Violet OS from its source" } else { "Violet OS, built from its source" };
        studio::figure(cv, f, studio::PAGE_TOP, &version, "", say);
        // the four parts
        let states = steps(phase);
        let (x, w) = (studio::X, studio::W);
        let sh = step_h(has_custom);
        let st_top = steps_top(has_custom);
        for (j, [name, what]) in interactions::updates::STEPS.iter().enumerate() {
            let top = st_top + j as f32 * (sh + studio::seam());
            st::tile(cv, x, top, w, sh, st::TILE);
            let what = what.replace("{apps}", &apps.to_string());
            let words = top + (sh - 40.0) / 2.0;
            let room = w - STEP_IN - STEP_END - DISC - 12.0;
            fp::parts::one_line(cv, f, name_style(), name, x + STEP_IN, words, room, st::INK);
            fp::parts::one_line(cv, f, what_style(), &what, x + STEP_IN, words + 20.0, room, st::SOFT);
            let (cx, cy) = (x + w - STEP_END - DISC / 2.0, top + sh / 2.0);
            match states[j] {
                Step::Done => {
                    cv.circle(cx * s, cy * s, DISC / 2.0 * s, st::KEY);
                    tick(cv, cx, cy, st::ON_KEY);
                }
                Step::Busy => fp::ring::draw(cv, cx, cy, RING, fp::ring::Mode::Load, t, st::INK),
                Step::Waits => cv.circle(cx * s, cy * s, DISC / 2.0 * s, WAITS),
            }
        }
        // the card at the foot
        let (first, second, mark) = card_words(phase, server);
        let first = if first.is_empty() { line_of(phase).0 } else { first.to_string() };
        let (top, h) = card(f, &second, has_custom);
        let down = pressed && pressable(phase, server);
        cv.round_rect(st::rect(x, top, w, h), st::ROW_RADIUS * s, if down { st::KEY_PRESSED } else { st::KEY });
        let (cx, cy) = (x + CARD_IN + CARD_DISC / 2.0, top + h / 2.0);
        match mark {
            "ring" => fp::ring::draw(cv, cx, cy, RING, fp::ring::Mode::Load, t, st::ON_KEY),
            _ => {
                cv.circle(cx * s, cy * s, CARD_DISC / 2.0 * s, st::ON_KEY);
                if mark == "tick" {
                    tick(cv, cx, cy, st::INK);
                } else {
                    fp::icon(cv, "download", cx - 9.0, cy - 9.0, 18.0, st::INK);
                }
            }
        }
        let tx = x + CARD_IN + CARD_DISC + CARD_GAP;
        let rows = lines(f, &second);
        let words = top + (h - 20.0 - 20.0 * rows.len() as f32) / 2.0;
        fp::parts::clip(cv, f, title_style(), &first, tx, words, card_w(), st::ON_KEY);
        for (i, line) in rows.iter().enumerate() {
            f.label(cv, what_style(), line, tx, words + 20.0 + 20.0 * i as f32, CARD_SOFT);
        }
        // Separate lower personal Mac build status + revert action (never mixed into Official VioletOS vN)
        if let Some(cb) = custom_build {
            let (ctop, ch) = custom_card();
            let cr = st::rect(x, ctop, w, ch);
            cv.round_rect(cr, st::ROW_RADIUS * s, if revert_pressed { WHITE_PRESSED } else { WHITE });
            draw_dashed_rect(cv, cr, DASH_INK);
            let room = w - 2.0 * STEP_IN;
            let heading = format!("Custom build from {}", cb.mac_name);
            let action = "Return to official VioletOS";
            let wy = ctop + (ch - 40.0) / 2.0;
            fp::parts::one_line(cv, f, name_style(), &heading, x + STEP_IN, wy, room, st::INK);
            fp::parts::one_line(cv, f, what_style(), action, x + STEP_IN, wy + 20.0, room, st::SOFT);
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn the_parts_follow_the_update() {
            use Step::*;
            assert_eq!(steps(&Phase::Idle), [Done; 4]);
            assert_eq!(steps(&Phase::Checking), [Busy, Waits, Waits, Waits]);
            assert_eq!(steps(&Phase::Downloading { done: 1, total: 2 }), [Done, Busy, Waits, Waits]);
            assert_eq!(steps(&Phase::Verifying { done: 1, total: 2 }), [Done, Done, Done, Busy]);
            assert_eq!(steps(&Phase::Ready(3)), [Done; 4]);
        }

        #[test]
        fn the_card_says_where_the_phone_stands() {
            let failed = Phase::Failed(super::super::UPDATE_STORAGE_UNAVAILABLE.into());
            let (title, hint, _) = card_words(&failed, true);
            assert_eq!(title, "Update storage unavailable");
            assert_eq!(hint, "Connect to a Mac for repair");
            assert_eq!(card_words(&Phase::Idle, false).0, "Up to date");
            assert_eq!(card_words(&Phase::UpToDate(2), true).0, "Up to date");
            assert_eq!(card_words(&Phase::Idle, true).0, "Download and install");
            assert_eq!(card_words(&Phase::Ready(3), true).0, "Tap to restart");
            assert_eq!(card_words(&Phase::Ready(3), true).1, "Version 3 is ready to start");
            assert!(pressable(&Phase::Idle, true) && pressable(&Phase::Failed("x".into()), true) && pressable(&Phase::UpToDate(2), true) && pressable(&Phase::Ready(3), true) && pressable(&Phase::Ready(3), false));
            assert!(!pressable(&Phase::Idle, false) && !pressable(&Phase::Checking, true));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Bytes {
        data: Vec<u8>,
        pos: usize,
        /// Optional cap on bytes returned per `read()` to exercise short-TLS-record reassembly.
        max_read: usize,
        /// Optional byte offset where the stream abruptly drops with UnexpectedEof.
        fail_at: Option<usize>,
    }
    impl Bytes {
        fn new(data: Vec<u8>) -> Self {
            Self { data, pos: 0, max_read: usize::MAX, fail_at: None }
        }
        fn chunked(data: Vec<u8>, max_read: usize) -> Self {
            Self { data, pos: 0, max_read, fail_at: None }
        }
        fn failing(data: Vec<u8>, fail_at: usize) -> Self {
            Self { data, pos: 0, max_read: usize::MAX, fail_at: Some(fail_at) }
        }
    }
    impl Source for Bytes {
        fn length(&self) -> u64 {
            self.data.len() as u64
        }
        fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
            if let Some(limit) = self.fail_at {
                if self.pos >= limit {
                    return Err(std::io::Error::new(std::io::ErrorKind::UnexpectedEof, "stream cut off"));
                }
                let n = buf.len().min(self.max_read).min(limit - self.pos).min(self.data.len() - self.pos);
                buf[..n].copy_from_slice(&self.data[self.pos..self.pos + n]);
                self.pos += n;
                return Ok(n);
            }
            let n = buf.len().min(self.max_read).min(self.data.len() - self.pos);
            buf[..n].copy_from_slice(&self.data[self.pos..self.pos + n]);
            self.pos += n;
            Ok(n)
        }
    }

    /// A virtual streaming source for huge Fogona-sized bundles (76 MiB) without
    /// allocating tens of megabytes in test RAM.
    struct VirtualBundle {
        manifest: [u8; 512],
        total_len: u64,
        pos: u64,
    }
    impl VirtualBundle {
        fn new(version: u32, image_len: u32) -> Self {
            let mut m = [0u8; 512];
            m[..4].copy_from_slice(b"VOT1");
            m[8..12].copy_from_slice(&version.to_le_bytes());
            m[12..16].copy_from_slice(b"FOGO");
            m[16..20].copy_from_slice(&3u32.to_le_bytes());
            m[20..24].copy_from_slice(&image_len.to_le_bytes());
            let sectors = image_len.div_ceil(512);
            Self { manifest: m, total_len: 512 + 512 * u64::from(sectors), pos: 0 }
        }
    }
    impl Source for VirtualBundle {
        fn length(&self) -> u64 {
            self.total_len
        }
        fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
            let rem = (self.total_len - self.pos) as usize;
            let n = buf.len().min(rem);
            for (k, slot) in buf[..n].iter_mut().enumerate() {
                let off = self.pos + k as u64;
                *slot = if off < 512 { self.manifest[off as usize] } else { (off & 0xff) as u8 };
            }
            self.pos += n as u64;
            Ok(n)
        }
    }

    fn hex(bytes: &[u8]) -> String {
        bytes.iter().map(|b| format!("{b:02x}")).collect()
    }

    fn bundle_with_version(version: u32, sectors: u32) -> Vec<u8> {
        let mut b = vec![0u8; 512 + 512 * sectors as usize];
        b[..4].copy_from_slice(b"VOT1");
        b[8..12].copy_from_slice(&version.to_le_bytes());
        b[12..16].copy_from_slice(b"FOGO");
        b[16..20].copy_from_slice(&3u32.to_le_bytes());
        b[20..24].copy_from_slice(&(sectors * 512 - 100).to_le_bytes());
        for (i, x) in b[512..].iter_mut().enumerate() {
            *x = i as u8;
        }
        b
    }

    fn bundle(sectors: u32) -> Vec<u8> {
        bundle_with_version(3, sectors)
    }

    fn feed_json_for(b: &[u8], board: &str, version: u32, url: &str) -> Vec<u8> {
        format!(
            "{{\"schema\":1,\"board\":\"{board}\",\"version\":{version},\"bundle_url\":\"{url}\",\"bundle_size\":{},\"bundle_sha256\":\"{}\",\"manifest_hex\":\"{}\"}}",
            b.len(),
            "0".repeat(64),
            hex(&b[..128]),
        )
        .into_bytes()
    }

    /// A model of the runtime's `update` and `wakelock` commands, recording what was written.
    struct Phone {
        log: Vec<String>,
        staged: Vec<u8>,
        slot: Vec<u8>,
        slot_sectors: u32,
        written_sectors: u32,
        manifest: Vec<u8>,
        check: String,
        apply: String,
        trial: bool,
        fail_write_at: Option<u32>,
        wakelock_held: bool,
        cleanups: u32,
    }
    impl Phone {
        fn new() -> Phone {
            Self::with_capacity(4096, true)
        }
        fn with_capacity(slot_sectors: u32, store_bytes: bool) -> Phone {
            Phone {
                log: vec![],
                staged: vec![],
                slot: if store_bytes { vec![0; slot_sectors as usize * 512] } else { vec![] },
                slot_sectors,
                written_sectors: 0,
                manifest: vec![],
                check: "ok version=3 system=2".into(),
                apply: "ok version=3 system=2".into(),
                trial: false,
                fail_write_at: None,
                wakelock_held: false,
                cleanups: 0,
            }
        }
        fn sys(&mut self, line: &str) -> String {
            self.log.push(line.to_string());
            let w: Vec<&str> = line.split_whitespace().collect();
            if w[0] == "wakelock" {
                self.wakelock_held = w.get(1) == Some(&"1");
                return "ok".into();
            }
            match w[1] {
                "info" => format!("slot={} running=a trial={}", self.slot_sectors, self.trial as u8),
                "manifest" => {
                    self.manifest = std::mem::take(&mut self.staged);
                    "ok 1".into()
                }
                "check" => self.check.clone(),
                "write" => {
                    let at: usize = w[2].parse().unwrap();
                    if self.fail_write_at == Some(at as u32) {
                        return "error write failed".into();
                    }
                    let data = std::mem::take(&mut self.staged);
                    if !self.slot.is_empty() {
                        self.slot[at * 512..at * 512 + data.len()].copy_from_slice(&data);
                    }
                    self.written_sectors += (data.len() / 512) as u32;
                    format!("ok {}", data.len() / 512)
                }
                "hash" => format!("ok {}", w[2].parse::<u32>().unwrap() + w[3].parse::<u32>().unwrap()),
                "apply" => self.apply.clone(),
                _ => "error".into(),
            }
        }
    }

    fn run(phone: &mut Phone, b: Vec<u8>) -> Result<u32, String> {
        let cell = std::cell::RefCell::new(phone);
        let mut phases = vec![];
        let r = install(
            &mut Bytes::new(b),
            &mut |l| cell.borrow_mut().sys(l),
            &mut |d| {
                cell.borrow_mut().staged = d.to_vec();
                Ok(())
            },
            &mut |p| phases.push(p),
        );
        assert!(phases.iter().all(|p| matches!(p, Phase::Downloading { .. } | Phase::Verifying { .. })));
        r
    }

    #[test]
    fn a_bundle_is_checked_first_then_written_hashed_and_applied() {
        let mut phone = Phone::new();
        let b = bundle(300);
        assert_eq!(run(&mut phone, b.clone()), Ok(3));
        assert_eq!(phone.manifest, b[..512].to_vec());
        assert_eq!(&phone.slot[..300 * 512], &b[512..]);
        let verbs: Vec<&str> = phone.log.iter().map(|l| l.split_whitespace().nth(1).unwrap()).collect();
        assert_eq!(&verbs[..4], ["info", "manifest", "check", "write"]);
        assert_eq!(verbs.last(), Some(&"apply"));
        assert_eq!(phone.log.iter().filter(|l| l.contains("write")).count(), 3, "64 KiB pieces: 128 + 128 + 44 sectors");
        assert!(phone.log.contains(&"update hash 0 300".to_string()));
    }

    #[test]
    fn refusals_stop_before_the_image_is_sent() {
        let mut phone = Phone::new();
        phone.check = "error refused=5 system=4".into();
        assert_eq!(run(&mut phone, bundle(10)), Err(refusal(5).into()));
        assert!(!phone.log.iter().any(|l| l.contains("write")));
        let mut phone = Phone::new();
        phone.apply = "error refused=7 system=2".into();
        assert_eq!(run(&mut phone, bundle(10)), Err(refusal(7).into()));
    }

    #[test]
    fn damaged_or_oversized_bundles_are_not_sent() {
        let mut phone = Phone::new();
        let mut b = bundle(10);
        b.truncate(b.len() - 512);
        assert!(run(&mut phone, b).is_err());
        assert_eq!(phone.log, ["update info"]);
        let mut phone = Phone::new();
        assert!(run(&mut phone, bundle(4096)).is_err(), "the slot's last sector holds the manifest");
        assert_eq!(phone.log, ["update info"]);
    }

    #[test]
    fn unavailable_update_storage_stops_before_downloading_or_staging() {
        for info in ["slot=0", "slot=1 running=a trial=0", "", "error storage offline"] {
            let mut calls = Vec::new();
            let result = install_from_feed::<Bytes>(
                b"not fetched yet",
                &mut |_| panic!("must not download a bundle without update storage"),
                &mut |line| { calls.push(line.to_string()); info.into() },
                &mut |_| panic!("must not stage a manifest without update storage"),
                &mut |_| {},
            );
            assert_eq!(result, Err(UPDATE_STORAGE_UNAVAILABLE.into()));
            assert_eq!(calls, ["update info"]);
        }
    }

    #[test]
    fn nothing_is_sent_while_this_system_is_a_trial() {
        let mut phone = Phone::new();
        phone.trial = true;
        assert_eq!(run(&mut phone, bundle(10)), Err(refusal(10).into()));
        assert_eq!(phone.log, ["update info"]);
        // A runtime that does not say counts as a trial too.
        let mut phone = Phone::new();
        let r = install(
            &mut Bytes::new(bundle(10)),
            &mut |l| {
                phone.log.push(l.into());
                "slot=4096 running=a".into()
            },
            &mut |_| Ok(()),
            &mut |_| {},
        );
        assert_eq!(r, Err(refusal(10).into()));
    }

    #[test]
    fn short_tls_reads_are_reassembled_into_sector_aligned_writes() {
        let mut phone = Phone::new();
        let b = bundle(200);
        let cell = std::cell::RefCell::new(&mut phone);
        // 137-byte reads never align with 512-byte sectors or 64 KiB pieces.
        let r = install(
            &mut Bytes::chunked(b.clone(), 137),
            &mut |l| cell.borrow_mut().sys(l),
            &mut |d| {
                cell.borrow_mut().staged = d.to_vec();
                Ok(())
            },
            &mut |_| {},
        );
        assert_eq!(r, Ok(3));
        assert_eq!(&phone.slot[..200 * 512], &b[512..]);
    }

    #[test]
    fn feed_precheck_up_to_date_skips_bundle_download() {
        let mut phone = Phone::new();
        phone.check = "ok version=2 system=2".into();
        let b = bundle_with_version(2, 16);
        let feed = feed_json_for(&b, "fogona", 2, "https://updates.violet.test/fogona-v2.vota");
        let cell = std::cell::RefCell::new(&mut phone);
        let mut opened = 0u32;
        let r = install_from_feed(
            &feed,
            &mut |_| -> Result<Bytes, String> {
                opened += 1;
                Ok(Bytes::new(b.clone()))
            },
            &mut |l| cell.borrow_mut().sys(l),
            &mut |d| {
                cell.borrow_mut().staged = d.to_vec();
                Ok(())
            },
            &mut |_| {},
        );
        assert_eq!(r, Ok(Outcome::UpToDate(2)));
        assert_eq!(opened, 0, "must not open bundle URL when already up to date");
    }

    #[test]
    fn feed_precheck_available_downloads_verifies_manifest_match_and_stages() {
        let mut phone = Phone::new();
        let b = bundle_with_version(3, 150);
        let feed = feed_json_for(&b, "fogona", 3, "https://updates.violet.test/fogona-v3.vota");
        let cell = std::cell::RefCell::new(&mut phone);
        let mut fetched_url = String::new();
        let r = install_from_feed(
            &feed,
            &mut |u| {
                fetched_url = u.to_string();
                Ok(Bytes::chunked(b.clone(), 4099))
            },
            &mut |l| cell.borrow_mut().sys(l),
            &mut |d| {
                cell.borrow_mut().staged = d.to_vec();
                Ok(())
            },
            &mut |_| {},
        );
        assert_eq!(r, Ok(Outcome::Staged(3)));
        assert_eq!(fetched_url, "https://updates.violet.test/fogona-v3.vota");
        assert_eq!(&phone.slot[..150 * 512], &b[512..]);
    }

    #[test]
    fn feed_rejects_mismatched_bundle_manifest_wrong_board_malformed_and_http() {
        // 1. Tampered/mismatched bundle manifest after feed pre-check
        let mut phone = Phone::new();
        let b = bundle_with_version(3, 16);
        let feed = feed_json_for(&b, "fogona", 3, "https://updates.violet.test/fogona-v3.vota");
        let mut swapped = b.clone();
        swapped[64] ^= 0x01;
        let cell = std::cell::RefCell::new(&mut phone);
        let r = install_from_feed(
            &feed,
            &mut |_| Ok(Bytes::new(swapped.clone())),
            &mut |l| cell.borrow_mut().sys(l),
            &mut |d| {
                cell.borrow_mut().staged = d.to_vec();
                Ok(())
            },
            &mut |_| {},
        );
        assert_eq!(r, Err(refusal(7).into()));
        assert!(!phone.log.iter().any(|l| l.contains("write")));

        // 2. Wrong board refused by supervisor before opening bundle
        let mut phone = Phone::new();
        phone.check = "error refused=2 system=2".into();
        let mut opened = false;
        let cell = std::cell::RefCell::new(&mut phone);
        let r = install_from_feed(
            &feed,
            &mut |_| -> Result<Bytes, String> {
                opened = true;
                Ok(Bytes::new(b.clone()))
            },
            &mut |l| cell.borrow_mut().sys(l),
            &mut |d| {
                cell.borrow_mut().staged = d.to_vec();
                Ok(())
            },
            &mut |_| {},
        );
        assert_eq!(r, Err(refusal(2).into()));
        assert!(!opened);

        // 3. Malformed feed JSON and http:// bundle_url
        assert!(parse_feed(b"not json").is_err());
        assert!(parse_feed(br#"{"schema":2}"#).is_err());
        let http_feed = feed_json_for(&b, "fogona", 3, "http://updates.violet.test/fogona-v3.vota");
        assert!(parse_feed(&http_feed).is_err());
    }

    #[test]
    fn wakelock_and_staging_cleanup_run_for_all_refusals_and_success() {
        let b = bundle_with_version(3, 16);
        let feed = feed_json_for(&b, "fogona", 3, "https://updates.violet.test/fogona-v3.vota");

        // Every refusal code 1..=10 releases wakelock and cleans staging.
        for code in 1..=10u32 {
            let mut phone = Phone::new();
            if code == 10 {
                phone.trial = true;
            } else if code == 7 || code == 9 {
                phone.apply = format!("error refused={code} system=2");
            } else {
                phone.check = format!("error refused={code} system=2");
            }
            let cell = std::cell::RefCell::new(&mut phone);
            let r = run_update(
                "https://updates.violet.test/feed.json",
                &mut |_| Ok(feed.clone()),
                &mut |_| Ok(Bytes::new(b.clone())),
                &mut |l| cell.borrow_mut().sys(l),
                &mut |d| {
                    cell.borrow_mut().staged = d.to_vec();
                    Ok(())
                },
                &mut || {
                    let mut p = cell.borrow_mut();
                    p.staged.clear();
                    p.cleanups += 1;
                },
                &mut |_| {},
            );
            assert_eq!(r, Err(refusal(code).into()), "code {code}");
            assert!(!phone.wakelock_held, "wakelock leaked on refusal {code}");
            assert_eq!(phone.log.first().map(String::as_str), Some("wakelock 1"));
            assert_eq!(phone.log.last().map(String::as_str), Some("wakelock 0"));
            assert!(phone.staged.is_empty());
            assert_eq!(phone.cleanups, 2);
        }

        // Success also acquires and releases wakelock + cleans staging.
        let mut phone = Phone::new();
        let cell = std::cell::RefCell::new(&mut phone);
        let r = run_update(
            "https://updates.violet.test/feed.json",
            &mut |_| Ok(feed.clone()),
            &mut |_| Ok(Bytes::new(b.clone())),
            &mut |l| cell.borrow_mut().sys(l),
            &mut |d| {
                cell.borrow_mut().staged = d.to_vec();
                Ok(())
            },
            &mut || {
                let mut p = cell.borrow_mut();
                p.staged.clear();
                p.cleanups += 1;
            },
            &mut |_| {},
        );
        assert_eq!(r, Ok(Outcome::Staged(3)));
        assert!(!phone.wakelock_held);
        assert_eq!(phone.log.first().map(String::as_str), Some("wakelock 1"));
        assert_eq!(phone.log.last().map(String::as_str), Some("wakelock 0"));
        assert_eq!(phone.cleanups, 2);
    }

    #[test]
    fn fogona_76_mib_virtual_bundle_stages_within_96_mib_slot() {
        let fogona_image_len: u32 = 79_200_256; // real Fogona daily boot.img size (~75.53 MiB)
        let slot_96_mib_sectors: u32 = (96 * 1024 * 1024) / 512;
        let expected_sectors = fogona_image_len.div_ceil(512);
        let vb = VirtualBundle::new(3, fogona_image_len);
        let feed = format!(
            "{{\"schema\":1,\"board\":\"fogona\",\"version\":3,\"bundle_url\":\"https://127.0.0.1:8443/fogona.vota\",\"bundle_size\":{},\"manifest_hex\":\"{}\"}}",
            vb.total_len,
            hex(&vb.manifest[..128]),
        )
        .into_bytes();

        let mut phone = Phone::with_capacity(slot_96_mib_sectors, false);
        let cell = std::cell::RefCell::new(&mut phone);
        let r = install_from_feed(
            &feed,
            &mut |_| Ok(VirtualBundle::new(3, fogona_image_len)),
            &mut |l| cell.borrow_mut().sys(l),
            &mut |d| {
                cell.borrow_mut().staged = d.to_vec();
                Ok(())
            },
            &mut |_| {},
        );
        assert_eq!(r, Ok(Outcome::Staged(3)));
        assert_eq!(phone.written_sectors, expected_sectors);
    }

    #[test]
    fn mid_download_and_mid_write_failures_recover_on_retry() {
        let b = bundle_with_version(3, 300);
        let mut phone = Phone::new();

        // 1. Mid-download UnexpectedEof cuts off transfer cleanly.
        {
            let cell = std::cell::RefCell::new(&mut phone);
            let r = run_update(
                "https://updates.violet.test/latest.vota",
                &mut |_| unreachable!(),
                &mut |_| Ok(Bytes::failing(b.clone(), 512 + 64 * 1024 + 1000)),
                &mut |l| cell.borrow_mut().sys(l),
                &mut |d| {
                    cell.borrow_mut().staged = d.to_vec();
                    Ok(())
                },
                &mut || {
                    cell.borrow_mut().staged.clear();
                },
                &mut |_| {},
            );
            assert_eq!(r, Err(INTERRUPTED_MSG.into()));
            assert!(!cell.borrow().wakelock_held);
            assert!(cell.borrow().staged.is_empty());
        }

        // 2. Mid-write Storage failure also fails cleanly without applying.
        phone.fail_write_at = Some(128);
        {
            let cell = std::cell::RefCell::new(&mut phone);
            let r = run_update(
                "https://updates.violet.test/latest.vota",
                &mut |_| unreachable!(),
                &mut |_| Ok(Bytes::new(b.clone())),
                &mut |l| cell.borrow_mut().sys(l),
                &mut |d| {
                    cell.borrow_mut().staged = d.to_vec();
                    Ok(())
                },
                &mut || {
                    cell.borrow_mut().staged.clear();
                },
                &mut |_| {},
            );
            assert_eq!(r, Err(refusal(8).into()));
            assert!(!cell.borrow().wakelock_held);
        }

        // 3. Retry succeeds cleanly and writes exact image bytes.
        phone.fail_write_at = None;
        {
            let cell = std::cell::RefCell::new(&mut phone);
            let r = run_update(
                "https://updates.violet.test/latest.vota",
                &mut |_| unreachable!(),
                &mut |_| Ok(Bytes::new(b.clone())),
                &mut |l| cell.borrow_mut().sys(l),
                &mut |d| {
                    cell.borrow_mut().staged = d.to_vec();
                    Ok(())
                },
                &mut || {
                    cell.borrow_mut().staged.clear();
                },
                &mut |_| {},
            );
            assert_eq!(r, Ok(Outcome::Staged(3)));
            assert!(!cell.borrow().wakelock_held);
        }
        assert_eq!(&phone.slot[..300 * 512], &b[512..]);
    }

    #[test]
    fn clock_not_set_tls_error_shows_hint() {
        let e = std::io::Error::other("invalid peer certificate: NotValidYet");
        assert_eq!(format_download_error(&e, false), CLOCK_HINT_MSG);
        assert!(format_download_error(&e, true).starts_with("Couldn't download:"));
        assert!(is_feed_url("https://192.168.1.5:8443/feed.json"));
        assert!(!is_feed_url("https://updates.violet.test/latest.vota"));
        assert!(!is_feed_url("https://updates.violet.test/latest.vota?t=1"));
    }

    /// SETTINGS_PREVIEW=dir also writes the Updates page in three states.
    #[test]
    fn preview() {
        let Ok(dir) = std::env::var("SETTINGS_PREVIEW") else { return };
        let fonts = Fonts::load();
        let mut c = Canvas::new(violet::W, violet::H);
        let mut app = App::new();
        app.system = Some(2);
        app.slot = "Running from slot A".into();
        for (name, phase) in [
            ("updates", Phase::Idle),
            ("updates-progress", Phase::Downloading { done: 6 << 20, total: 20 << 20 }),
            ("updates-ready", Phase::Ready(3)),
        ] {
            *app.phase.lock().unwrap() = phase;
            app.draw(&mut c, &fonts);
            let bytes: Vec<u8> = c.px.iter().flat_map(|p| [(p >> 16) as u8, (p >> 8) as u8, *p as u8, 255]).collect();
            std::fs::write(format!("{dir}/{name}.rgba"), bytes).unwrap();
        }
    }
}
