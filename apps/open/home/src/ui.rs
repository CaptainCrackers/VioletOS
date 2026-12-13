//! Home's state: the applications, the agent's state, the hit indices. Home itself is drawn
//! by bento.rs; the old categorized grid's layout stays below for its tests.
use std::collections::HashSet;

use violet::{Fonts, Rect, W};

use crate::clock::Local;

pub fn center_baseline(face: &violet::Face, r: Rect) -> i32 {
    r.y0 + r.height() / 2 + (face.size() * 0.35) as i32
}

// Special hit indices (above apps.len())
pub const PILL: usize = usize::MAX;
/// Hits below this are tiles; those from it on have names of their own.
pub const FIXED: usize = usize::MAX - 63;
pub const LOCK: usize = usize::MAX - 1;
pub const MIC: usize = usize::MAX - 2;
pub const MIC_END: usize = usize::MAX - 3;
pub const MIC_OPEN: usize = usize::MAX - 4;
pub const WIFI: usize = usize::MAX - 5;
pub const SETUP: usize = usize::MAX - 9;
/// (9 Dec) The build on Home: the black tile first on Home while the Mac builds an app (build.rs).
pub const BUILD: usize = usize::MAX - 10;
/// (9 Dec) The agent's key at the foot of Home (key.rs), and the bar's microphone in it.
pub const AGENT_KEY: usize = usize::MAX - 11;
pub const AGENT_MIC: usize = usize::MAX - 12;
/// Compact Studio update card right under the header when an OTA update is available/downloading/ready.
pub const UPDATE: usize = usize::MAX - 13;
/// Personal "From your Mac" staged offer card right below `UPDATE`, and its right-edge `×` dismiss target.
pub const MAC_OFFER: usize = usize::MAX - 14;
pub const MAC_OFFER_DISMISS: usize = usize::MAX - 15;

/// Apps that ship in /apps (kept for test compatibility).
pub const BUILT_IN: [(&str, &str); 5] = [
    ("ladybird", "Ladybird"),
    ("agent", "Agent"),
    ("music", "Music"),
    ("bitchat", "Bitchat"),
    ("settings", "Settings"),
];

#[derive(Clone, PartialEq)]
pub struct App {
    pub name: String,
    pub title: String,
}

impl App {
    pub fn path(&self) -> String {
        format!("/apps/{}", self.name)
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Default)]
pub enum WifiStatus {
    #[default]
    Off,
    Loading,
    Connected,
}

#[derive(Clone, Default, PartialEq)]
pub struct Shield {
    pub known: bool,
    /// The link to the Mac is on (Settings › Phone Link; off by default).
    pub on: bool,
    pub linked: bool,
    pub warnings: u32,
}

#[derive(Clone, Copy, PartialEq, Eq, Default)]
pub enum AgentPhase {
    #[default]
    Idle,
    Connecting,
    Listening,
    Muted,
    Speaking,
}

#[derive(Clone, Default, PartialEq)]
pub struct AgentUi {
    pub paired: bool,
    pub phase: AgentPhase,
    pub level: u8,
    pub line: String,
    /// (9 Dec) It thinks (agent.isle's third word, as the island has it): the agent's key says so.
    pub thinking: bool,
}

impl AgentUi {
    pub fn active(&self) -> bool {
        self.phase != AgentPhase::Idle
    }
    pub fn parse(ui_val: &str, line_val: &str, linked_fallback: bool) -> Self {
        let mut parts = ui_val.trim().split('|');
        let paired_s = parts.next().unwrap_or("");
        let phase_s = parts.next().unwrap_or("");
        let level_s = parts.next().unwrap_or("0");
        let paired = match paired_s {
            "1" => true,
            "0" => false,
            _ => linked_fallback,
        };
        let phase = match phase_s {
            "connecting" => AgentPhase::Connecting,
            "listening" => AgentPhase::Listening,
            "muted" => AgentPhase::Muted,
            "speaking" => AgentPhase::Speaking,
            _ => AgentPhase::Idle,
        };
        let level = level_s.parse::<u8>().unwrap_or(0).min(100);
        let line = line_val.trim().replace('~', " ");
        Self { paired, phase, level, line, thinking: false }
    }
}

/// First-run step shown at the foot of Home until the phone is online and paired.
#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub enum Setup {
    Wifi,
    Pair,
    #[default]
    Ready,
}

impl Setup {
    /// Decide what Home should ask for next. Wi-Fi comes first unless there is no
    /// usable Wi-Fi radio or the phone is already online via Phone Internet; once
    /// online, ask to pair until the runtime reports `paired=1`.
    pub fn needed(w: &violet::wifi::State, paired: Option<bool>) -> Self {
        Self::needed_for(w, paired, false)
    }

    /// Same as `needed`, except in QEMU/emulator mode (`emulator=1` from `@sys status`),
    /// where `virtio-net` provides connectivity and Preview runs inside the Mac app, so
    /// physical-handset Wi-Fi and Mac-pairing onboarding cards are suppressed.
    pub fn needed_for(w: &violet::wifi::State, paired: Option<bool>, emulator: bool) -> Self {
        if emulator {
            return Self::Ready;
        }
        let can_wifi = !w.link.is_empty() && w.link != "unavailable";
        if can_wifi && w.connected == 0 && !w.hosting {
            return Self::Wifi;
        }
        if paired == Some(false) {
            return Self::Pair;
        }
        Self::Ready
    }
}

#[derive(Clone)]
pub struct State {
    pub now: Option<Local>,
    pub apps: Vec<App>,
    pub running: HashSet<String>,
    pub pressed: Option<usize>,
    pub launch_error: Option<String>,
    pub notice: Option<String>,
    pub can_lock: bool,
    pub shield: Shield,
    pub wifi: WifiStatus,
    /// (9 Dec) The network being joined or joined (its name, as the radio has it), and whether
    /// the radio is joining one now (the first run's key turns its ring).
    pub wifi_name: String,
    pub wifi_joining: bool,
    pub battery: i32,
    pub charging: bool,
    pub listening: bool,
    pub agent: AgentUi,
    pub setup: Setup,
    pub anim_tick: u32,
    pub row_scroll: [i32; CATEGORY_COUNT],
    pub sheet: Option<crate::sheet::Sheet>,
    /// (9 Dec) The app the Mac is building for the phone, as the agent tells it (build.rs).
    pub build: Option<violet::faceplate::building::Build>,
    /// (9 Dec) The app last built and installed, and when Home heard it was (key.rs `installed`).
    pub built: Option<(String, std::time::Instant)>,
    /// System OTA update banner right under the header (`update_card.rs`).
    pub update: Option<crate::update_card::Banner>,
    /// Personal "From your Mac" staged offer card (`mac_offer.rs`).
    pub mac_offer: Option<crate::mac_offer::Offer>,
    /// Confirmation sheet for installing a personal OS build (`mac_offer.rs`).
    pub offer_sheet: Option<crate::mac_offer::ConfirmSheet>,
}

impl State {
    /// True while Home should show the onboarding card (hidden during an active
    /// voice conversation so Wi-Fi blips mid-call do not interrupt the user).
    pub fn setup_shown(&self) -> bool {
        self.setup != Setup::Ready && !self.agent.active()
    }
}

/// Parse `/apps/.home` lines ("name<TAB>title"), hiding internal/dock-removed apps.
pub fn apps(listing: &str) -> Vec<App> {
    let mut seen = HashSet::new();
    let mut found = Vec::new();
    for line in listing.lines() {
        let Some((name, title)) = line.split_once('\t') else { continue };
        let name = name.trim();
        let title = title.trim();
        // (9 Dec) in Studio bitchat is Messages, designed (faceplate os/apps/messages.js): it is on Home
        if name.is_empty() || name == "home" || (name == "bitchat" && !violet::faceplate::studio::on()) || !seen.insert(name.to_string()) {
            continue;
        }
        found.push(App { name: name.to_string(), title: title.to_string() });
    }
    // Prefer built-in `music` (Faceplate Music + Locomo) over legacy `/data` `locomo` when both are present.
    if found.iter().any(|a| a.name == "music") {
        found.retain(|a| a.name != "locomo");
    }
    // Prefer built-in `store` over legacy `/data` `violet-repos` when both are present.
    if found.iter().any(|a| a.name == "store") {
        found.retain(|a| a.name != "violet-repos");
    }
    // Home's order (round 25: the Arcade after Maps, its games after it when their owner puts
    // them on Home; round 29: Community is installed, not the system's own, so it comes after
    // the Store and Settings, as os/shell.js's CORE leaves it out), followed by the handset's
    // remaining applications.
    let mut out = Vec::with_capacity(found.len());
    // Clean-boot Studio order: Missions (full-width black), Apps (store), Arcade, Settings,
    // followed by any other installed apps.
    const STUDIO_ORDER: [&str; 22] = ["missions", "store", "violet-repos", "arcade", "settings", "locomo", "music", "recorder", "compass", "calculator", "notes", "faceplate-notes", "health",
        "myviolet", "maps", "chess", "meld", "hypernova", "moonlander", "pixels", "community", "ladybird"];
    const CLASSIC_ORDER: [&str; 18] = ["music", "locomo", "recorder", "calculator", "compass", "notes", "maps", "arcade", "chess", "meld", "health", "pixels",
        "violet-repos", "store", "settings", "community", "ladybird", "missions"];
    let order: &[&str] = if violet::faceplate::studio::on() { &STUDIO_ORDER } else { &CLASSIC_ORDER };
    for &name in order {
        if let Some(pos) = found.iter().position(|a| a.name == name) {
            out.push(found.remove(pos));
        }
    }
    out.extend(found);
    out
}

/// Editorial display label for known apps.
pub fn display_label(a: &App) -> &str {
    match a.name.as_str() {
        "locomo" | "music" => "Music",
        "afterglow" => "TV",
        "kino" => "Kino",
        "podcasts" => "Podcasts",
        "books" => "Books",
        "violet-repos" | "store" => if violet::faceplate::studio::on() { "Apps" } else { "Store" },
        "agent" => "Agent",
        "obskura" => "Camera",
        "buzz" => "Chat",
        "bitchat" => "Messages",
        "settings" => "Settings",
        "missions" => "Missions",
        // the games' names, as the Arcade prints them (games.rs)
        game if crate::games::is_game(game) => crate::games::name(game).unwrap_or(if a.title.is_empty() { &a.name } else { &a.title }),
        _ => if a.title.is_empty() { &a.name } else { &a.title },
    }
}

pub const CATEGORY_COUNT: usize = 5;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Category {
    ListenWatchLearn = 0,
    Play = 1,
    Work = 2,
    Personal = 3,
    People = 4,
}

impl Category {
    pub const ALL: [(Category, &'static str); CATEGORY_COUNT] = [
        (Category::ListenWatchLearn, "LISTEN, WATCH & LEARN"),
        (Category::Play, "PLAY"),
        (Category::Work, "WORK"),
        (Category::Personal, "PERSONAL"),
        (Category::People, "PEOPLE"),
    ];

    pub fn index(self) -> usize {
        self as usize
    }
}

pub fn category_of(name: &str) -> Category {
    match name {
        "locomo" | "music" | "afterglow" | "kino" | "podcasts" | "books" | "ladybird" | "news"
        | "radio" | "wiki" | "reader" => Category::ListenWatchLearn,
        "hypernova" | "moonlander" | "orbit" | "stack" | "meld" | "bastion" | "skybreak"
        | "violetcity" | "dice" | "scorekeeper" => Category::Play,
        "agent" | "violet-repos" | "notes" | "calendar" | "mail" | "tasks" | "docs" | "terminal"
        | "files" | "calculator" | "tips" | "wifispeed" | "example" | "missions" => Category::Work,
        "buzz" | "phone" | "contacts" | "messages" | "signal" | "social" | "chat" => Category::People,
        _ => Category::Personal,
    }
}

fn rank_in_category(name: &str) -> usize {
    match name {
        // LISTEN, WATCH & LEARN
        "locomo" | "music" => 0,
        "afterglow" => 1,
        "kino" => 2,
        "podcasts" => 3,
        "books" => 4,
        "ladybird" => 5,
        // PLAY
        "hypernova" => 0,
        "moonlander" => 1,
        "orbit" => 2,
        "stack" => 3,
        "meld" => 4,
        "bastion" => 5,
        "skybreak" => 6,
        "violetcity" => 7,
        // WORK
        "agent" => 0,
        "violet-repos" => 1,
        "notes" => 2,
        // PERSONAL
        "obskura" => 0,
        "settings" => 1,
        "photosync" => 2,
        "themes" => 3,
        "sounds" => 4,
        // PEOPLE
        "buzz" => 0,
        "phone" => 1,
        "contacts" => 2,
        _ => 20,
    }
}

pub struct Section {
    pub label: &'static str,
    pub band: Rect,
    pub max_scroll: i32,
    pub items: Vec<(usize, Rect)>, // (index into state.apps, scrolled icon rect)
}

const PAD_X: i32 = 30;
const TILE_SZ: i32 = 128;
const COL_GAP: i32 = 28;
const TILE_STEP: i32 = TILE_SZ + COL_GAP; // 156 px; 4 tiles = 30..626, 5th peeks 66 px at right edge!
const SEC_HEADER_H: i32 = 30;
const ROW_STRIDE: i32 = 210;
const FIRST_ROW_Y: i32 = 128;

pub fn wifi_rect() -> Rect {
    Rect::new(430, 76, 472, 110)
}

pub fn pill_rect() -> Rect {
    Rect::new(480, 76, W as i32 - 32, 110)
}

pub fn lock_rect() -> Rect {
    Rect::new(W as i32 - 28 - 104, 114, W as i32 - 28, 140)
}

pub fn mic_center() -> (i32, i32) {
    (W as i32 / 2, 1418)
}

pub fn mic_rect() -> Rect {
    let (cx, cy) = mic_center();
    Rect::new(cx - 94, cy - 94, cx + 94, cy + 94)
}

pub fn mic_end_rect() -> Rect {
    let (cx, cy) = mic_center();
    Rect::new(cx + 114, cy - 38, cx + 190, cy + 38)
}

/// Dedicated status strip directly above the mic button for status & messages from the Agent.
pub fn transcript_rect() -> Rect {
    Rect::new(32, 1192, W as i32 - 32, 1276)
}

pub fn mic_open_rect() -> Rect {
    let tr = transcript_rect();
    Rect::new(tr.x1 - 110, tr.y0 + 20, tr.x1 - 14, tr.y1 - 20)
}

fn max_scroll_for(count: usize) -> i32 {
    if count == 0 {
        return 0;
    }
    let n = count as i32;
    let content_w = PAD_X + n * TILE_SZ + (n - 1) * COL_GAP + PAD_X;
    (content_w - W as i32).max(0)
}

pub fn layout(apps: &[App], row_scroll: &[i32; CATEGORY_COUNT]) -> Vec<Section> {
    let mut y = FIRST_ROW_Y;
    let mut sections = Vec::with_capacity(CATEGORY_COUNT);
    for (cat, label) in Category::ALL {
        let mut idxs: Vec<usize> = apps
            .iter()
            .enumerate()
            .filter(|(_, a)| category_of(&a.name) == cat)
            .map(|(i, _)| i)
            .collect();
        if idxs.is_empty() {
            continue;
        }
        idxs.sort_by_key(|&i| (rank_in_category(&apps[i].name), i));
        let max_scroll = max_scroll_for(idxs.len());
        let scroll = row_scroll[cat.index()].clamp(0, max_scroll);
        let header_y = y;
        let tile_y0 = header_y + SEC_HEADER_H;
        let mut items = Vec::with_capacity(idxs.len());
        for (slot, app_idx) in idxs.into_iter().enumerate() {
            let x0 = PAD_X + (slot as i32) * TILE_STEP - scroll;
            items.push((app_idx, Rect::new(x0, tile_y0, x0 + TILE_SZ, tile_y0 + TILE_SZ)));
        }
        let band = Rect::new(0, header_y, W as i32, header_y + ROW_STRIDE);
        y += ROW_STRIDE;
        sections.push(Section { label, band, max_scroll, items });
    }
    sections
}

#[cfg(test)]
pub fn tile_rect(i: usize, apps: &[App]) -> Rect {
    tile_rect_scrolled(i, apps, &[0; CATEGORY_COUNT])
}

pub fn tile_rect_scrolled(i: usize, apps: &[App], row_scroll: &[i32; CATEGORY_COUNT]) -> Rect {
    for sec in layout(apps, row_scroll) {
        for (idx, r) in sec.items {
            if idx == i {
                return r;
            }
        }
    }
    Rect::new(PAD_X, FIRST_ROW_Y + SEC_HEADER_H, PAD_X + TILE_SZ, FIRST_ROW_Y + SEC_HEADER_H + TILE_SZ)
}

pub fn hit(s: &State, x: i32, y: i32) -> Option<usize> {
    if wifi_rect().contains(x, y) {
        return Some(WIFI);
    }
    if pill_rect().contains(x, y) {
        return Some(PILL);
    }
    if s.can_lock && lock_rect().contains(x, y) {
        return Some(LOCK);
    }
    if s.agent.active() && mic_end_rect().contains(x, y) {
        return Some(MIC_END);
    }
    if mic_open_rect().contains(x, y) || transcript_rect().contains(x, y) {
        return Some(MIC_OPEN);
    }
    if mic_rect().contains(x, y) {
        return Some(MIC);
    }
    for sec in layout(&s.apps, &s.row_scroll) {
        if y < sec.band.y0 || y >= sec.band.y1 {
            continue;
        }
        for (idx, r) in sec.items {
            // Only tiles visible within the horizontal screen bounds can be tapped.
            let visible_x0 = (r.x0 - 8).max(0);
            let visible_x1 = (r.x1 + 8).min(W as i32);
            if visible_x1 <= visible_x0 {
                continue;
            }
            let tap = Rect::new(visible_x0, r.y0 - 4, visible_x1, r.y1 + 34);
            if tap.contains(x, y) {
                return Some(idx);
            }
        }
    }
    None
}

/// The pictures of applications on Home are drawn by bento.rs; the photographs the old Home
/// could load for a tile are not used by the Faceplate design, so nothing is loaded here.
pub struct Art;

impl Art {
    pub fn new() -> Self {
        Self
    }

    pub fn prepare(&mut self, _fonts: &Fonts, _apps: &[App]) {}
}
