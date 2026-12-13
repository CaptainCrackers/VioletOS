//! Compact Studio Home card shown right under the header whenever a signed
//! VioletOS system update is available, downloading, or staged and ready to
//! restart. Mirrors `build.rs`: occupies `room()` above the bento tiles and
//! scrolls with them.
use std::cell::Cell;
use std::io::Read;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use violet::faceplate::{self as fp, parts, studio as st, tokens::layout, Typography};
use violet::{Canvas, Color, Rect};

/// Card height (Studio standard 64 pt row; 76 pt while showing the 3 pt progress bar).
pub const HEIGHT: f32 = 64.0;
pub const HEIGHT_PROGRESS: f32 = 76.0;
const RADIUS: f32 = st::ROW_RADIUS;
const ICON_X: f32 = 20.0;
const ICON_SIZE: f32 = 30.0;
const WORDS_X: f32 = 62.0;
const WORDS_RIGHT: f32 = 40.0;
const LINE_IN: f32 = 20.0;
const LINE_UP: f32 = 10.0;
const LINE_H: f32 = 3.0;
const CHEVRON_RIGHT: f32 = 20.0;
/// Subtle 3-frame hand-drawn squiggly boil interval (ms).
pub const BOIL_EVERY: f64 = 260.0;

const TRACK: Color = 0xFFD6D6D6;
const STAGING: &str = "/data/home.ota-staging";
const PIECE: usize = 64 << 10;
const HASH_STEP: u32 = 2048;

static IN_FLIGHT: AtomicBool = AtomicBool::new(false);

pub const UPDATE_URL: Option<&str> = option_env!("VIOLET_UPDATE_URL");
pub const SYSTEM_VERSION: Option<&str> = option_env!("VIOLET_SYSTEM_VERSION");

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Banner {
    /// A newer signed system version is advertised by the OTA feed.
    Available(u32),
    /// User just tapped install; fetching feed, verifying manifest, and opening stream.
    Starting(u32),
    /// Currently downloading the update (0-80% of the single loader).
    Downloading { version: u32, pct: u8 },
    /// Currently verifying the staged image (80-99% of the single loader).
    Verifying { version: u32, pct: u8 },
    /// Staged the update into the inactive A/B slot and ready to restart.
    Ready(u32),
    /// In-place OTA failed (e.g. offline); tapping retries.
    Failed(u32),
}

impl Banner {
    pub fn height(&self) -> f32 {
        match self {
            Banner::Starting(_) | Banner::Downloading { .. } | Banner::Verifying { .. } => HEIGHT_PROGRESS,
            Banner::Available(_) | Banner::Ready(_) | Banner::Failed(_) => HEIGHT,
        }
    }

    pub fn parse_setting(raw: &str) -> Option<Self> {
        let s = raw.trim();
        if s.is_empty() || s == "-" {
            return None;
        }
        let mut parts = s.split('|');
        match parts.next()? {
            "avail" => Some(Banner::Available(parts.next()?.parse().ok()?)),
            "start" => Some(Banner::Starting(parts.next()?.parse().ok()?)),
            "dl" => {
                let version = parts.next()?.parse().ok()?;
                let pct = parts.next()?.parse::<u8>().ok()?.min(100);
                Some(Banner::Downloading { version, pct })
            }
            "ver" => {
                let version = parts.next()?.parse().ok()?;
                let pct = parts.next()?.parse::<u8>().ok()?.min(100);
                Some(Banner::Verifying { version, pct })
            }
            "ready" => Some(Banner::Ready(parts.next()?.parse().ok()?)),
            "err" => Some(Banner::Failed(parts.next()?.parse().ok()?)),
            _ => None,
        }
    }

    #[cfg(test)]
    pub fn format_setting(&self) -> String {
        match *self {
            Banner::Available(v) => format!("avail|{v}"),
            Banner::Starting(v) => format!("start|{v}"),
            Banner::Downloading { version, pct } => format!("dl|{version}|{}", pct.min(100)),
            Banner::Verifying { version, pct } => format!("ver|{version}|{}", pct.min(100)),
            Banner::Ready(v) => format!("ready|{v}"),
            Banner::Failed(v) => format!("err|{v}"),
        }
    }
}

thread_local! {
    /// Height currently reserved by the update card above Home's tiles (`0.0` when hidden).
    static RESERVED: Cell<f32> = const { Cell::new(0.0) };
}

pub fn shown() -> bool {
    RESERVED.with(Cell::get) > 0.0
}

pub fn show(banner: Option<&Banner>) -> bool {
    let next = banner.map_or(0.0, Banner::height);
    let prev = RESERVED.with(|r| r.replace(next));
    (prev - next).abs() > 0.5
}

pub fn room() -> f32 {
    let h = RESERVED.with(Cell::get);
    if h > 0.0 {
        h + layout::SEAM
    } else {
        0.0
    }
}

pub fn rest(top: f32) -> Rect {
    let h = RESERVED.with(Cell::get).max(HEIGHT);
    fp::bounds(
        layout::MARGIN,
        top,
        fp::tokens::device::HANDSET.width - 2.0 * layout::MARGIN,
        h,
    )
}

pub fn frame(ms: f64) -> u8 {
    if fp::look().settings.is("reduce", "on") {
        return 0;
    }
    ((ms.max(0.0) / BOIL_EVERY).floor() as u64 % 3) as u8
}

pub fn next(ms: f64) -> Option<f64> {
    if fp::look().settings.is("reduce", "on") {
        return None;
    }
    Some(BOIL_EVERY - ms.max(0.0).rem_euclid(BOIL_EVERY))
}

pub fn icon_area(r: Rect) -> Rect {
    let s = fp::SCALE;
    let x0 = r.x0 + ((ICON_X - 4.0) * s).round() as i32;
    let y0 = r.y0 + (((HEIGHT - ICON_SIZE) * 0.5 - 4.0) * s).round() as i32;
    let side = ((ICON_SIZE + 8.0) * s).round() as i32;
    Rect::new(x0, y0, x0 + side, y0 + side)
}

/// Extract the numeric `version` field from a schema-1 OTA `feed.json`.
pub fn parse_feed_version(body: &str) -> Option<u32> {
    let v: serde_json::Value = serde_json::from_str(body).ok()?;
    let ver = v.get("version")?.as_u64()?;
    u32::try_from(ver).ok()
}

pub fn current_system_version() -> Option<u32> {
    SYSTEM_VERSION.and_then(|s| s.trim().parse::<u32>().ok())
}

/// Resolve the effective banner from `ui.update` (published by Settings while
/// downloading/ready) and the background feed check's discovered version.
pub fn resolve(setting: &str, discovered: Option<u32>, current: Option<u32>) -> Option<Banner> {
    if let Some(b) = Banner::parse_setting(setting) {
        // Ignore stale ready/avail/failed banners if the running system already caught up.
        if let Some(cur) = current {
            match b {
                // (the official system over the Mac's, of the same version: Settings says so)
                Banner::Ready(_) if setting.trim().ends_with("|again") => {}
                Banner::Available(v) | Banner::Ready(v) | Banner::Failed(v) if v <= cur => return None,
                _ => {}
            }
        }
        return Some(b);
    }
    match (discovered, current) {
        (Some(v), Some(cur)) if v > cur => Some(Banner::Available(v)),
        _ => None,
    }
}

/// Spawn a quiet background thread that checks `VIOLET_UPDATE_URL` for a newer
/// signed system version. Never blocks Home's UI loop.
pub fn spawn_checker() -> Arc<Mutex<Option<u32>>> {
    let latest: Arc<Mutex<Option<u32>>> = Arc::new(Mutex::new(None));
    let (Some(url), Some(cur)) = (UPDATE_URL, current_system_version()) else {
        return latest;
    };
    if !url.starts_with("https://") {
        return latest;
    }
    let out = Arc::clone(&latest);
    std::thread::spawn(move || {
        // Wait briefly for network + NTP after boot before the first probe.
        std::thread::sleep(Duration::from_secs(6));
        let mut backoff = 15u64;
        loop {
            match violet::http::request_with_limit("GET", url, &[("User-Agent", "VioletOS-Home/1.0")], &[], 16 << 10) {
                Ok(resp) if resp.status == 200 => {
                    if let Some(ver) = parse_feed_version(&resp.text()) {
                        let next = (ver > cur).then_some(ver);
                        *out.lock().unwrap() = next;
                    }
                    // Checked cleanly; re-check every 15 minutes.
                    std::thread::sleep(Duration::from_secs(15 * 60));
                }
                _ => {
                    std::thread::sleep(Duration::from_secs(backoff));
                    backoff = (backoff * 2).min(300);
                }
            }
        }
    });
    latest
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

fn read_exact_or_eof(r: &mut dyn Read, buf: &mut [u8]) -> std::io::Result<usize> {
    let mut got = 0;
    while got < buf.len() {
        match r.read(&mut buf[got..])? {
            0 => break,
            n => got += n,
        }
    }
    Ok(got)
}

fn run_in_place_ota(url: &str) -> Result<u32, String> {
    let info = violet::sys("update info");
    let slot_sectors: u64 = violet::fields(&info)
        .get("slot")
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    if slot_sectors == 0 {
        return Err("updates unavailable on this slot".into());
    }
    let resp = violet::http::request_with_limit("GET", url, &[("User-Agent", "VioletOS-Home/1.0")], &[], 16 << 10)
        .map_err(|e| format!("feed fetch failed: {e}"))?;
    if resp.status != 200 {
        return Err(format!("feed HTTP {}", resp.status));
    }
    let v: serde_json::Value = serde_json::from_str(&resp.text()).map_err(|_| "malformed feed".to_string())?;
    let version = v.get("version").and_then(|x| x.as_u64()).and_then(|x| u32::try_from(x).ok()).ok_or("missing version")?;
    let bundle_url = v.get("bundle_url").and_then(|x| x.as_str()).ok_or("missing bundle_url")?;
    let bundle_size = v.get("bundle_size").and_then(|x| x.as_u64()).ok_or("missing bundle_size")?;
    let manifest_hex = v.get("manifest_hex").and_then(|x| x.as_str()).ok_or("missing manifest_hex")?;
    if !bundle_url.starts_with("https://") || bundle_size <= 512 || (bundle_size - 512) % 512 != 0 {
        return Err("invalid bundle metadata".into());
    }
    let image_bytes = bundle_size - 512;
    let total_sectors = (image_bytes / 512) as u32;
    if u64::from(total_sectors) > slot_sectors {
        return Err("update does not fit slot".into());
    }

    let mut manifest = [0u8; 512];
    if !unhex_exact(manifest_hex, &mut manifest[..128]) {
        return Err("invalid manifest_hex".into());
    }
    std::fs::write(STAGING, manifest).map_err(|e| format!("stage manifest: {e}"))?;
    let m_ans = violet::sys("update manifest");
    if !m_ans.trim().starts_with("ok") {
        return Err(format!("update manifest: {}", m_ans.trim()));
    }
    let chk = violet::sys("update check");
    if !chk.trim().starts_with("ok") {
        return Err(format!("update check: {}", chk.trim()));
    }

    let (status, content_len, mut reader) =
        violet::http::get_stream(bundle_url, &[("User-Agent", "VioletOS-Home/1.0")])
            .map_err(|e| format!("bundle fetch failed: {e}"))?;
    if status != 200 {
        return Err(format!("bundle HTTP {status}"));
    }
    if let Some(cl) = content_len {
        if cl != bundle_size {
            return Err("bundle size mismatch".into());
        }
    }
    // Verify the bundle's 512-byte header matches the checked feed manifest.
    let mut header = [0u8; 512];
    if read_exact_or_eof(&mut *reader, &mut header).map_err(|e| format!("read header: {e}"))? != 512 {
        return Err("truncated bundle header".into());
    }
    if header[..128] != manifest[..128] {
        return Err("bundle manifest mismatch".into());
    }

    let mut buf = vec![0u8; PIECE];
    let mut written: u64 = 0;
    let mut last_pct: u8 = 0;
    let _ = violet::sys(&format!("set ui.update dl|{version}|0"));
    while written < image_bytes {
        let want = ((image_bytes - written) as usize).min(PIECE);
        let got = read_exact_or_eof(&mut *reader, &mut buf[..want]).map_err(|e| format!("read bundle: {e}"))?;
        if got == 0 {
            return Err("download interrupted".into());
        }
        if got % 512 != 0 {
            return Err("unaligned bundle piece".into());
        }
        std::fs::write(STAGING, &buf[..got]).map_err(|e| format!("stage piece: {e}"))?;
        let sector = (written / 512) as u32;
        let w_ans = violet::sys(&format!("update write {sector}"));
        if !w_ans.trim().starts_with("ok") {
            return Err(format!("update write: {}", w_ans.trim()));
        }
        written += got as u64;
        let pct = ((written * 80) / image_bytes.max(1)).min(80) as u8;
        if pct != last_pct {
            last_pct = pct;
            let _ = violet::sys(&format!("set ui.update dl|{version}|{pct}"));
        }
    }
    let _ = std::fs::remove_file(STAGING);

    // Full read-back SHA-256 verification (80-99% of the single loader).
    let mut hashed: u32 = 0;
    while hashed < total_sectors {
        let step = (total_sectors - hashed).min(HASH_STEP);
        let h_ans = violet::sys(&format!("update hash {hashed} {step}"));
        if !h_ans.trim().starts_with("ok") {
            return Err(format!("update hash: {}", h_ans.trim()));
        }
        hashed += step;
        let pct = (80 + (u64::from(hashed) * 20) / u64::from(total_sectors).max(1)).min(99) as u8;
        if pct != last_pct {
            last_pct = pct;
            let _ = violet::sys(&format!("set ui.update ver|{version}|{pct}"));
        }
    }

    let apply = violet::sys("update apply");
    if !apply.trim().starts_with("ok") {
        return Err(format!("update apply: {}", apply.trim()));
    }
    Ok(version)
}

/// Start downloading, verifying, and staging the OTA update right on Home
/// without navigating away to Settings.
pub fn start_in_place_update(version_hint: u32) {
    let Some(url) = UPDATE_URL else { return };
    if IN_FLIGHT.swap(true, Ordering::SeqCst) {
        return;
    }
    let _ = violet::sys(&format!("set ui.update start|{version_hint}"));
    std::thread::spawn(move || {
        let _ = violet::sys("wakelock 1");
        let res = run_in_place_ota(url);
        let _ = std::fs::remove_file(STAGING);
        let _ = violet::sys("wakelock 0");
        IN_FLIGHT.store(false, Ordering::SeqCst);
        match res {
            Ok(v) => {
                println!("home: in-place OTA staged version={v}");
                let _ = violet::sys(&format!("set ui.update ready|{v}"));
                violet::haptic("success");
            }
            Err(e) => {
                println!("home: in-place OTA failed: {e}");
                let _ = violet::sys(&format!("set ui.update err|{version_hint}"));
                violet::haptic("error");
            }
        }
    });
}

/// Draw a hand-drawn squiggly update mark (broken circular halo + downward arrow)
/// matching Studio's rough-marker aesthetic with subtle 3-frame boil.
pub(crate) fn draw_squiggly_icon(cv: &mut Canvas, x: f32, y: f32, size: f32, ink: Color, boil: u8) {
    let s = fp::SCALE;
    let k = size / 36.0;
    let stroke = (2.6 * k * s).max(1.5);

    // Deterministic micro-jitter per boil frame (<= 0.55 logical pt)
    let j = |idx: usize| -> (f32, f32) {
        let h = ((idx as u32).wrapping_mul(37) ^ (boil as u32).wrapping_mul(101)) % 9;
        let dx = ((h % 3) as f32 - 1.0) * 0.42;
        let dy = ((h / 3) as f32 - 1.0) * 0.42;
        (dx, dy)
    };
    let pt = |px: f32, py: f32, idx: usize| -> (f32, f32) {
        let (dx, dy) = j(idx);
        ((x + (px + dx) * k) * s, (y + (py + dy) * k) * s)
    };

    // Organic squiggly outer halo (open slightly on the lower-left like a quick marker stroke)
    let halo: [(f32, f32); 13] = [
        (7.8, 16.8),
        (8.6, 11.4),
        (13.0, 7.6),
        (18.6, 6.8),
        (24.4, 8.2),
        (28.2, 12.6),
        (29.0, 18.2),
        (27.6, 23.8),
        (23.4, 27.8),
        (17.8, 29.0),
        (12.4, 27.6),
        (8.8, 24.4),
        (7.8, 21.4),
    ];
    for i in 0..halo.len() - 1 {
        let a = pt(halo[i].0, halo[i].1, i);
        let b = pt(halo[i + 1].0, halo[i + 1].1, i + 1);
        cv.line(a.0, a.1, b.0, b.1, stroke, ink);
    }

    // Slightly curved vertical arrow stem
    let stem: [(f32, f32); 4] = [(18.2, 11.4), (17.9, 15.2), (18.3, 19.0), (18.0, 22.6)];
    for i in 0..stem.len() - 1 {
        let a = pt(stem[i].0, stem[i].1, 20 + i);
        let b = pt(stem[i + 1].0, stem[i + 1].1, 21 + i);
        cv.line(a.0, a.1, b.0, b.1, stroke, ink);
    }

    // Hand-drawn arrowhead
    let head: [(f32, f32); 5] = [
        (13.5, 18.6),
        (15.8, 20.8),
        (18.1, 23.0),
        (20.5, 20.7),
        (22.8, 18.3),
    ];
    for i in 0..head.len() - 1 {
        let a = pt(head[i].0, head[i].1, 30 + i);
        let b = pt(head[i + 1].0, head[i + 1].1, 31 + i);
        cv.line(a.0, a.1, b.0, b.1, stroke, ink);
    }
}

fn draw_chevron(cv: &mut Canvas, cx: f32, cy: f32, ink: Color) {
    let s = fp::SCALE;
    let w = 1.8 * s;
    cv.line((cx - 2.5) * s, (cy - 4.5) * s, (cx + 2.0) * s, cy * s, w, ink);
    cv.line((cx + 2.0) * s, cy * s, (cx - 2.5) * s, (cy + 4.5) * s, w, ink);
}

#[cfg(test)]
pub fn waiting_fits(f: &Typography, waits: &str) -> bool {
    let w = (rest(0.0).width() as f32 / fp::SCALE - WORDS_X - WORDS_RIGHT).max(40.0);
    f.width(st::text_style(), waits) <= w
}

/// `waits`: what has to be done before it can be installed (mac_offer.rs `update_waits`).
pub fn draw(
    cv: &mut Canvas,
    f: &Typography,
    banner: &Banner,
    r: Rect,
    visible: Rect,
    pressed: bool,
    ms: f64,
    waits: Option<&str>,
) {
    let s = fp::SCALE;
    let clip = cv.clip();
    cv.set_clip(clip.intersect(visible));

    let fill = if pressed { st::PRESSED } else { st::TILE };
    cv.round_rect(r, RADIUS * s, fill);

    let x0 = r.x0 as f32 / s;
    let y0 = r.y0 as f32 / s;
    let w = (r.x1 - r.x0) as f32 / s;

    let hand = crate::hand::words(crate::hand::Card::Update);
    let waits = waits.filter(|_| matches!(banner, Banner::Available(_) | Banner::Failed(_)));
    let (title, sub, pct): (&str, String, Option<u8>) = match *banner {
        Banner::Available(_) | Banner::Failed(_) if waits.is_some() => ("Update available", waits.unwrap_or_default().into(), None),
        Banner::Available(_) | Banner::Failed(_) if hand.is_some() => {
            let (title, line) = hand.unwrap_or_default();
            (title, line.into(), None)
        }
        Banner::Available(v) => ("Update available", format!("VioletOS {v} \u{00B7} Tap to install"), None),
        Banner::Starting(_) => ("Updating VioletOS", "Starting\u{2026}".to_string(), Some(0)),
        Banner::Downloading { pct, .. } => ("Updating VioletOS", format!("Downloading\u{2026} {pct}%"), Some(pct)),
        Banner::Verifying { pct, .. } => ("Updating VioletOS", format!("Verifying\u{2026} {pct}%"), Some(pct)),
        Banner::Ready(_) => ("Tap to restart", "VioletOS Fogona is ready".to_string(), None),
        Banner::Failed(v) => ("Couldn\u{2019}t start update", format!("VioletOS {v} \u{00B7} Tap to retry"), None),
    };

    let icon_y = y0 + (HEIGHT - ICON_SIZE) * 0.5;
    draw_squiggly_icon(cv, x0 + ICON_X, icon_y, ICON_SIZE, st::INK, frame(ms));

    let text_w = (w - WORDS_X - WORDS_RIGHT).max(40.0);
    let style = st::text_style();
    parts::clip(cv, f, style, title, x0 + WORDS_X, y0 + 13.0, text_w, st::INK);
    parts::clip(cv, f, style, &sub, x0 + WORDS_X, y0 + 33.0, text_w, st::SOFT);

    if let Some(pct) = pct {
        let bar_x = x0 + LINE_IN;
        let bar_w = (w - 2.0 * LINE_IN).max(20.0);
        let bar_y = y0 + HEIGHT_PROGRESS - LINE_UP - LINE_H;
        let track = fp::bounds(bar_x, bar_y, bar_w, LINE_H);
        cv.round_rect(track, (LINE_H * 0.5) * s, TRACK);
        let fill_w = (bar_w * (pct as f32 / 100.0)).max(LINE_H);
        let done = fp::bounds(bar_x, bar_y, fill_w.min(bar_w), LINE_H);
        cv.round_rect(done, (LINE_H * 0.5) * s, st::INK);
    } else if waits.is_none() {
        draw_chevron(cv, x0 + w - CHEVRON_RIGHT, y0 + HEIGHT * 0.5, st::FAINT);
    }

    cv.set_clip(clip);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_feed_version_and_setting_roundtrip() {
        let json = r#"{"schema":1,"board":"fogona","version":5,"bundle_url":"https://downloads.tellviolet.com/os/fogona/fogona-v5.vota"}"#;
        assert_eq!(parse_feed_version(json), Some(5));
        assert_eq!(parse_feed_version("not json"), None);

        for b in [
            Banner::Available(5),
            Banner::Starting(5),
            Banner::Downloading { version: 5, pct: 42 },
            Banner::Verifying { version: 5, pct: 88 },
            Banner::Ready(5),
            Banner::Failed(5),
        ] {
            let s = b.format_setting();
            assert_eq!(Banner::parse_setting(&s), Some(b));
        }
        assert_eq!(Banner::parse_setting("-"), None);
    }

    #[test]
    fn resolve_prefers_live_settings_state_and_hides_stale() {
        assert_eq!(resolve("", Some(5), Some(4)), Some(Banner::Available(5)));
        assert_eq!(resolve("", Some(4), Some(4)), None);
        assert_eq!(resolve("start|5", Some(5), Some(4)), Some(Banner::Starting(5)));
        assert_eq!(resolve("dl|5|60", Some(5), Some(4)), Some(Banner::Downloading { version: 5, pct: 60 }));
        assert_eq!(resolve("ready|5", Some(5), Some(4)), Some(Banner::Ready(5)));
        assert_eq!(resolve("err|5", Some(5), Some(4)), Some(Banner::Failed(5)));
        // Once running version catches up to 5, stale ready|5 and err|5 hide automatically.
        assert_eq!(resolve("ready|5", Some(5), Some(5)), None);
        assert_eq!(resolve("ready|5|again", None, Some(5)), Some(Banner::Ready(5)));
        assert_eq!(resolve("err|5", Some(5), Some(5)), None);
    }
}
