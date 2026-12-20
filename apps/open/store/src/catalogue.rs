//! What the Store lists (os/apps/extra.js and os/apps/store.js, HANDOFF section 0, round 25):
//! the applications that could be fetched, each with its kind, who made it, a line about it,
//! what of the phone it may use and where it comes from, and the applications on the handset.
//!
//! What is real on the handset is used: which applications are here (`/apps/.home`) and what
//! an application of the image may use (its manifest's `caps:`, `/apps/.manifests`). The
//! rest of an entry is the design's catalogue (extra.js). How often something was fetched, its
//! size and its version are stand-ins in the design and the handset has none of them, so they
//! are not here at all: the page shows the design's own sign for a figure that is missing.
//! Nothing here draws or reads a clock, so all of it can be checked.

use crate::github::{self, RemoteRepo, RepoKind};

/// The kinds under the search field, pinned with it (`KINDS` in extra.js; 8 Dec: Mine, your own
/// applications made with Violet, second).
pub const KINDS: [&str; 6] = ["Top", "Mine", "Games", "Tools", "Media", "All"];
pub const TOP: usize = 0;
/// Your own applications (the kind Mine), opened from the first page's tile Yours in Studio.
pub const MINE: usize = 1;

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Kind {
    /// Yours: made with Violet (My Violet's list, ../../myviolet/src/mine.rs).
    Mine,
    Games,
    Tools,
    Media,
}

impl From<RepoKind> for Kind {
    fn from(k: RepoKind) -> Self {
        match k {
            RepoKind::Games => Kind::Games,
            RepoKind::Tools => Kind::Tools,
            RepoKind::Media => Kind::Media,
        }
    }
}

impl Kind {
    pub fn name(self) -> &'static str {
        match self {
            Kind::Mine => KINDS[1],
            Kind::Games => KINDS[2],
            Kind::Tools => KINDS[3],
            Kind::Media => KINDS[4],
        }
    }

    /// The kind chosen under the search field, if it is one (Top and All are not).
    pub fn chosen(index: usize) -> Option<Kind> {
        match index {
            1 => Some(Kind::Mine),
            2 => Some(Kind::Games),
            3 => Some(Kind::Tools),
            4 => Some(Kind::Media),
            _ => None,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Entry {
    /// The application's own name on the handset (what opens it), or the catalogue's name for
    /// one that is not here.
    pub id: String,
    /// What the Store knows it by while it is asked for and arrives: the catalogue's name,
    /// which stays the same when the application comes under a name of its own (Browser
    /// arrives as `ladybird`, Camera as `obskura`, Messages as `buzz`).
    pub key: String,
    pub title: String,
    pub picture: String,
    pub installed: bool,
    pub kind: Option<Kind>,
    /// Who made it ("by {maker}").
    pub maker: Option<String>,
    /// A line about it.
    pub line: Option<String>,
    /// What of the phone it may use, in the manifest's words (`caps:`).
    pub uses: Vec<String>,
    /// Where it comes from.
    pub from: Option<String>,
    /// (8 Dec, Studio) How often it was fetched: the design's stand-in figure (extra.js
    /// `fetched`), by which Studio's Top ranks and which its second line prints; 0 for an
    /// application the catalogue does not know.
    pub fetched: u32,
    /// (8 Dec) One of yours: when it was made, and whether its source is open.
    pub made: Option<(&'static str, bool)>,
    /// True when the handset image carries a manifest for this app in `/apps/.manifests`.
    pub built_in: bool,
    /// Size in bytes reported by `APPSTORE` (`violet::sys("installed")`), if Store/Agent installed it.
    pub installed_bytes: Option<u64>,
    /// True when Store/Agent installed this app (`installed_bytes.is_some()`) and it is not built in.
    pub removable: bool,
}

impl Entry {
    /// A game is held by the Arcade, not by Home (round 25).
    pub fn game(&self) -> bool {
        self.kind == Some(Kind::Games)
    }

    /// One of your own (Mine).
    pub fn mine(&self) -> bool {
        self.kind == Some(Kind::Mine)
    }
}

/// One application of the design's catalogue, and the names it may have on the handset.
struct Known {
    title: &'static str,
    picture: &'static str,
    ids: &'static [&'static str],
    kind: Kind,
    maker: &'static str,
    line: &'static str,
    uses: &'static [&'static str],
    from: Option<&'static str>,
    fetched: u32,
}

/// The maker of the phone's own games (extra.js `by`).
const WONDERDAWG: &str = "wonderdawg";
const AGENT: &str = "the agent";

/// The catalogue of extra.js, in its order, without the stand-ins (fetched, size, version).
const KNOWN: &[Known] = &[
    Known { title: "Weather", picture: "weather", ids: &["weather"], kind: Kind::Tools, maker: AGENT, line: "The sky over where you are, for the next hours and days.", uses: &["net", "location"], from: None, fetched: 18420 },
    Known { title: "Browser", picture: "browser", ids: &["ladybird", "browser"], kind: Kind::Tools, maker: "LadybirdBrowser", line: "The web, drawn by Ladybird.", uses: &["net"], from: Some("github.com/LadybirdBrowser/ladybird"), fetched: 15210 },
    Known { title: "Camera", picture: "camera", ids: &["obskura", "camera"], kind: Kind::Media, maker: AGENT, line: "Stills from the lens at the back, kept on the phone.", uses: &["camera"], from: Some("github.com/wonderdawg/violetos-obskura"), fetched: 12980 },
    Known { title: "Messages", picture: "messages", ids: &["buzz", "messages", "bitchat"], kind: Kind::Tools, maker: AGENT, line: "Letters to people near you, from phone to phone, without a network.", uses: &["net"], from: None, fetched: 9640 },
    // round 29: Community is not built yet (its first version was taken off); its tile on Home
    // opens its page here, "not built yet", and the agent's key
    Known { title: "Community", picture: "community", ids: &["community"], kind: Kind::Tools, maker: AGENT, line: "The people who build the system: where they are, who is at work now, and what each has given.", uses: &["net"], from: None, fetched: 6120 },
    Known { title: "Calendar", picture: "calendar", ids: &["calendar"], kind: Kind::Tools, maker: AGENT, line: "Days and what is planned for them.", uses: &[], from: None, fetched: 7310 },
    Known { title: "Moon Lander", picture: "moonlander", ids: &["moonlander"], kind: Kind::Games, maker: WONDERDAWG, line: "Bring the lander down on the pad with the fuel you have.", uses: &[], from: Some("github.com/wonderdawg/violetos-moonlander"), fetched: 21350 },
    Known { title: "Hypernova", picture: "hypernova", ids: &["hypernova"], kind: Kind::Games, maker: WONDERDAWG, line: "Hold out as the star comes apart around you.", uses: &[], from: Some("github.com/wonderdawg/violetos-hypernova"), fetched: 16870 },
    Known { title: "Orbit", picture: "orbit", ids: &["orbit"], kind: Kind::Games, maker: WONDERDAWG, line: "One touch changes your orbit. Miss what crosses it.", uses: &[], from: Some("github.com/wonderdawg/violetos-orbit"), fetched: 11240 },
    Known { title: "Stack", picture: "stack", ids: &["stack"], kind: Kind::Games, maker: WONDERDAWG, line: "Set each block squarely on the one before. What overhangs is lost.", uses: &[], from: Some("github.com/wonderdawg/violetos-stack"), fetched: 14530 },
    Known { title: "Bastion", picture: "bastion", ids: &["bastion"], kind: Kind::Games, maker: WONDERDAWG, line: "One tower, and everything that comes for it.", uses: &[], from: Some("github.com/wonderdawg/violetos-bastion"), fetched: 8120 },
    Known { title: "Skybreak", picture: "skybreak", ids: &["skybreak"], kind: Kind::Games, maker: WONDERDAWG, line: "Fly low and fast under what falls from the sky.", uses: &[], from: Some("github.com/nskpaun/skybreak-arena"), fetched: 6940 },
    Known { title: "Violet City", picture: "violetcity", ids: &["violetcity"], kind: Kind::Games, maker: WONDERDAWG, line: "A city that grows a block at a time.", uses: &[], from: Some("github.com/wonderdawg/violetos-violetcity"), fetched: 5410 },
    Known { title: "Dice", picture: "dice", ids: &["dice"], kind: Kind::Tools, maker: WONDERDAWG, line: "One to six dice, thrown by shaking the phone.", uses: &[], from: None, fetched: 4380 },
    Known { title: "Scorekeeper", picture: "scorekeeper", ids: &["scorekeeper"], kind: Kind::Tools, maker: WONDERDAWG, line: "The score of a game at the table, for up to six.", uses: &[], from: None, fetched: 3020 },
];

/// What an application of the image may use: the `caps:` of its block in `/apps/.manifests`
/// ("@NAME", then its checked manifest lines; tools/build_initfs.py `pack_manifests`). None
/// when the image has no manifest for it (an application that is not here, or one the agent
/// built, whose manifest travels inside its program).
pub fn caps_of(manifests: &str, id: &str) -> Option<Vec<String>> {
    let mut caps: Option<Vec<String>> = None;
    let mut mine = false;
    for line in manifests.lines() {
        if let Some(name) = line.strip_prefix('@') {
            mine = name.trim() == id;
            if mine {
                caps.get_or_insert_with(Vec::new);
            }
        } else if let (true, Some(list)) = (mine, caps.as_mut()) {
            if let Some(words) = line.split('#').next().unwrap_or("").trim().strip_prefix("caps:") {
                list.extend(words.replace(',', " ").split_whitespace().map(String::from));
            }
        }
    }
    caps
}

/// Whether `/apps/.manifests` declares an `@id` section for a built-in image app.
pub fn has_manifest(manifests: &str, id: &str) -> bool {
    manifests.lines().any(|line| line.strip_prefix('@').is_some_and(|name| name.trim() == id))
}

/// Parse `violet::sys("installed")` output (`NAME<TAB>BYTES<TAB>TITLE[\tpackage]`) into
/// per-app installed byte sizes, skipping `.free`, invalid lines, and `package` runtimes.
pub fn parse_installed_sizes(installed: &str) -> std::collections::HashMap<String, u64> {
    let mut sizes = std::collections::HashMap::new();
    for line in installed.lines() {
        let mut parts = line.split('\t');
        let Some(name) = parts.next() else { continue };
        let Some(bytes_str) = parts.next() else { continue };
        let Some(_title) = parts.next() else { continue };
        let flag = parts.next();
        if name.is_empty() || name.starts_with('.') || flag == Some("package") {
            continue;
        }
        if let Ok(bytes) = bytes_str.trim().parse::<u64>() {
            sizes.insert(name.to_string(), bytes);
        }
    }
    sizes
}

/// The catalogue from the applications on the handset ("NAME<TAB>TITLE" lines of
/// `/apps/.home`) and the image's manifests: the design's catalogue in its order, each one
/// that is here under its own name, then the rest of what is here by name.
pub fn build(home: &str, manifests: &str) -> Vec<Entry> {
    build_with_remote(home, manifests, &[])
}

/// Merge installed apps (`/apps/.home` + `/apps/.manifests`), curated `KNOWN` metadata, and
/// live/cached `topic:violetos` GitHub repositories without duplicates.
pub fn build_with_remote(home: &str, manifests: &str, remote: &[RemoteRepo]) -> Vec<Entry> {
    build_with_state(home, manifests, "", remote)
}

/// Only installed apps and release-verified remote repositories belong in the live Store.
pub fn build_installable(home: &str, manifests: &str, installed: &str, remote: &[RemoteRepo]) -> Vec<Entry> {
    build_with_state(home, manifests, installed, remote).into_iter().filter(|entry| {
        entry.installed || entry.from.as_deref().and_then(github::normalize_repo)
            .is_some_and(|repo| remote.iter().any(|r| r.full_name.eq_ignore_ascii_case(&repo)))
    }).collect()
}

/// Build the Store catalogue including `APPSTORE` installed byte sizes (`violet::sys("installed")`)
/// so removable Store/Agent-installed apps are distinguished from built-in image apps.
pub fn build_with_state(home: &str, manifests: &str, installed: &str, remote: &[RemoteRepo]) -> Vec<Entry> {
    let mut here: Vec<Entry> = Vec::new();
    for row in home.lines() {
        let Some((id, title)) = row.split_once('\t') else { continue };
        if id.is_empty() || id == "home" || id == "store" || id.starts_with('.') || !id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_') {
            continue;
        }
        if !here.iter().any(|e| e.id == id) {
            here.push(Entry { id: id.into(), key: id.into(), title: title.into(), picture: id.into(), installed: true, kind: None, maker: None, line: None, uses: Vec::new(), from: None, fetched: 0, made: None, built_in: false, installed_bytes: None, removable: false });
        }
    }
    here.sort_by_key(|e| e.title.to_lowercase());
    let mut consumed = vec![false; remote.len()];
    let mut out = Vec::new();
    for k in KNOWN {
        let found = here.iter().position(|e| k.ids.contains(&e.id.as_str()) || e.title.eq_ignore_ascii_case(k.title));
        let k_norm = k.from.and_then(github::normalize_repo);
        let r_idx = remote.iter().enumerate().position(|(i, r)| {
            !consumed[i]
                && (k_norm.as_ref().is_some_and(|kn| kn.eq_ignore_ascii_case(&r.full_name))
                    || k.ids.contains(&r.pkg_id.as_str()))
        });
        if let Some(i) = r_idx {
            consumed[i] = true;
        }
        let mut entry = found.map(|i| here.remove(i)).unwrap_or_else(|| Entry {
            id: k.picture.into(),
            key: k.picture.into(),
            title: k.title.into(),
            picture: k.picture.into(),
            installed: false,
            kind: None,
            maker: None,
            line: None,
            uses: Vec::new(),
            from: None,
            fetched: 0,
            made: None,
            built_in: false,
            installed_bytes: None,
            removable: false,
        });
        entry.key = k.picture.into();
        entry.title = k.title.into();
        entry.picture = k.picture.into();
        entry.kind = Some(k.kind);
        entry.maker = Some(k.maker.into());
        entry.line = Some(k.line.into());
        entry.uses = k.uses.iter().map(|u| u.to_string()).collect();
        entry.from = k
            .from
            .map(String::from)
            .or_else(|| r_idx.map(|i| format!("github.com/{}", remote[i].full_name)));
        entry.fetched = k.fetched;
        out.push(entry);
    }
    for (i, r) in remote.iter().enumerate() {
        if consumed[i] {
            continue;
        }
        let repo_norm = r.full_name.to_ascii_lowercase();
        let dup_repo = out.iter().any(|e| {
            e.from
                .as_deref()
                .and_then(github::normalize_repo)
                .is_some_and(|n| n.eq_ignore_ascii_case(&repo_norm))
        });
        if dup_repo || out.iter().any(|e| e.key == r.pkg_id) {
            continue;
        }
        let found = here
            .iter()
            .position(|e| e.id == r.pkg_id || (r.pkg_id == "app-store" && e.id == "violet-repos"));
        let mut entry = found.map(|idx| here.remove(idx)).unwrap_or_else(|| Entry {
            id: r.pkg_id.clone(),
            key: r.pkg_id.clone(),
            title: r.title.clone(),
            picture: r.pkg_id.clone(),
            installed: false,
            kind: None,
            maker: None,
            line: None,
            uses: Vec::new(),
            from: None,
            fetched: 0,
            made: None,
            built_in: false,
            installed_bytes: None,
            removable: false,
        });
        entry.key = r.pkg_id.clone();
        if entry.title.is_empty() || !entry.installed {
            entry.title = r.title.clone();
        }
        entry.picture = r.pkg_id.clone();
        entry.kind = Some(r.kind.into());
        entry.maker = Some(r.owner.clone());
        if !r.description.is_empty() {
            entry.line = Some(r.description.clone());
        }
        entry.from = Some(format!("github.com/{}", r.full_name));
        out.push(entry);
    }
    out.extend(here);
    let installed_sizes = parse_installed_sizes(installed);
    // what the image's manifest says comes before what the catalogue says
    for entry in out.iter_mut().filter(|e| e.installed) {
        // When Store::list() state is available (at least `.free\t...`), any
        // installed app without an APPSTORE entry is a built-in image app even
        // if it has no `@id` section in `/apps/.manifests` (e.g. `community`).
        let built_in = has_manifest(manifests, &entry.id)
            || (!installed.is_empty() && !installed_sizes.contains_key(&entry.id));
        entry.built_in = built_in;
        entry.installed_bytes = installed_sizes.get(&entry.id).copied();
        entry.removable = !built_in && entry.installed_bytes.is_some();
        if let Some(caps) = caps_of(manifests, &entry.id) {
            entry.uses = caps;
        }
    }
    out
}

/// The entries a search shows: those whose name holds what is typed, the earlier it stands
/// in the name the higher (`draw` in store.js); then those found by their identifier only.
pub fn narrowed<'a>(entries: &'a [Entry], query: &str) -> Vec<&'a Entry> {
    let q = query.trim().to_lowercase();
    if q.is_empty() {
        return entries.iter().collect();
    }
    let mut found: Vec<(usize, &Entry)> = entries
        .iter()
        .filter_map(|e| e.title.to_lowercase().find(&q).or_else(|| e.id.contains(&q).then_some(usize::MAX)).map(|at| (at, e)))
        .collect();
    found.sort_by_key(|(at, _)| *at);
    found.into_iter().map(|(_, e)| e).collect()
}

/// What the list shows, and whether each bar carries its place: searching looks through
/// everything; otherwise the kind that is chosen. Top is everything with its place. The design
/// orders Top by how often each was fetched; the handset has no such count, so Top keeps the
/// catalogue's own order (HANDOFF round 25, "For the port").
pub fn shown<'a>(entries: &'a [Entry], query: &str, kind: usize) -> (Vec<&'a Entry>, bool) {
    if !query.trim().is_empty() {
        return (narrowed(entries, query), false);
    }
    match Kind::chosen(kind) {
        Some(k) => (entries.iter().filter(|e| e.kind == Some(k)).collect(), false),
        // (Top and All are the Store's: your own are under Mine, and found by a search)
        None => (entries.iter().filter(|e| !e.mine()).collect(), kind == TOP),
    }
}

/// The fine line under a name: who made it, in a kind and in a search. In Top the design
/// prints how often it was fetched; there is no such figure on the handset, so the line is
/// left out there.
pub fn under_name(entry: &Entry, ranked: bool) -> Option<String> {
    if ranked {
        return None;
    }
    entry.maker.as_ref().map(|m| format!("by {m}").to_lowercase())
}

/// How often something was fetched, as store.js `count` writes it: "21k", "9.6k", "312".
pub fn count(n: u32) -> String {
    if n >= 1000 {
        let k = n as f64 / 1000.0;
        if n >= 10000 { format!("{}k", k.round()) } else { format!("{:.1}k", k) }
    } else {
        n.to_string()
    }
}

/// (8 Dec) Studio's Top: everything, the most fetched first (store.js `draw`); what the catalogue
/// does not know keeps its order after.
pub fn by_fetched<'a>(mut list: Vec<&'a Entry>) -> Vec<&'a Entry> {
    list.sort_by_key(|e| std::cmp::Reverse(e.fetched));
    list
}

/// A capability of the manifest in the phone's own words, with its picture (`USES` in
/// store.js). One the design does not name is shown by its word, with the picture for
/// "about" (the design's own fallback).
pub fn use_row(cap: &str) -> (&'static str, String) {
    match cap {
        "net" => ("wifi", "The network".into()),
        "location" => ("locate", "Where you are".into()),
        "mic" | "microphone" => ("mic", "The microphone".into()),
        "camera" => ("camera", "The camera".into()),
        "audio-out" => ("volume", "The loudspeaker".into()),
        other => ("info", other.into()),
    }
}

// ---------------------------------------------------------------- pictures

/// The pictures of 16 by 16 dots extra.js draws for the catalogue's applications that have
/// none in the system's art, by its own rules (`pic`): bit 0 is the leftmost column.
pub fn rule_picture(name: &str) -> Option<[u16; 16]> {
    type Rule = fn(f32, f32, f32, f32, f32) -> bool;
    fn between(v: f32, a: f32, b: f32) -> bool {
        v >= a && v <= b
    }
    let rule: Rule = match name {
        "moonlander" => |_, y, dx, _, _| {
            (between(y, 3.0, 7.0) && dx.hypot(y - 7.0) <= 4.6)
                || (between(y, 8.0, 9.0) && dx.abs() <= 4.5)
                || (between(y, 10.0, 12.0) && (dx.abs() - (2.5 + (y - 9.0))).abs() <= 0.6)
                || (y == 13.0 && (dx.abs() - 6.0).abs() <= 1.2)
                || (between(y, 11.0, 12.0) && dx.abs() <= 0.6)
        },
        "hypernova" => |_, _, dx, dy, d| {
            d <= 2.2 || (between(d, 4.0, 7.4) && (dx.abs() <= 0.6 || dy.abs() <= 0.6 || (dx.abs() - dy.abs()).abs() <= 0.6) && (d.round() as i32) % 2 == 0)
        },
        "orbit" => |x, y, dx, dy, d| d <= 2.3 || (dx.hypot(dy * 2.1) - 6.6).abs() <= 0.55 || (x - 13.0).hypot(y - 5.5) <= 1.2,
        "stack" => |x, y, _, _, _| {
            (between(y, 2.0, 4.0) && between(x, 5.0, 10.0)) || (between(y, 6.0, 8.0) && between(x, 3.0, 12.0)) || (between(y, 10.0, 13.0) && between(x, 1.0, 14.0))
        },
        "bastion" => |_, y, dx, _, _| {
            (between(y, 6.0, 13.0) && dx.abs() <= 5.5 && !(between(y, 9.0, 13.0) && dx.abs() <= 1.5))
                || (between(y, 2.0, 5.0) && [1.5f32, 5.5].iter().any(|c| (dx.abs() - c).abs() <= 0.6) && dx.abs() <= 6.0)
        },
        "skybreak" => |_, y, dx, _, _| between(y, 2.0, 12.0) && dx.abs() <= (y - 2.0) * 0.62 + 0.4 && !(y >= 9.0 && dx.abs() <= (y - 9.0) * 0.7),
        "violetcity" => |x, y, _, _, _| (between(x, 1.0, 4.0) && y >= 7.0) || (between(x, 6.0, 9.0) && y >= 2.0) || (between(x, 11.0, 14.0) && y >= 5.0),
        "dice" => |_, _, dx, dy, _| {
            let edge = dx.abs().max(dy.abs());
            edge <= 6.5 && !(edge <= 5.4 && ![(-3.0f32, -3.0f32), (3.0, -3.0), (0.0, 0.0), (-3.0, 3.0), (3.0, 3.0)].iter().any(|(a, b)| (dx - a).hypot(dy - b) <= 1.1))
        },
        "scorekeeper" => |x, y, _, _, _| {
            between(y, 3.0, 12.0)
                && ((between(x, 2.0, 6.0) && (y == 3.0 || y == 12.0 || x == 2.0 || x == 6.0))
                    || (between(x, 9.0, 13.0) && (x == 13.0 || y == 3.0 || y == 7.0 || y == 8.0 || y == 12.0 || (x == 9.0 && y >= 8.0))))
        },
        _ => return None,
    };
    let mut rows = [0u16; 16];
    for (y, row) in rows.iter_mut().enumerate() {
        for x in 0..16 {
            let (fx, fy) = (x as f32, y as f32);
            let (dx, dy) = (fx - 7.5, fy - 7.5);
            if rule(fx, fy, dx, dy, dx.hypot(dy)) {
                *row |= 1 << x;
            }
        }
    }
    Some(rows)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rows(text: &[&str]) -> [u16; 16] {
        let mut out = [0u16; 16];
        for (y, row) in text.iter().enumerate() {
            for (x, c) in row.chars().enumerate() {
                if c == '#' {
                    out[y] |= 1 << x;
                }
            }
        }
        out
    }

    const HOME: &str = "home\tHome\nstore\tStore\nladybird\tLadybird\nmusic\tMusic\nmoonlander\tMoon Lander\n.free\tx\nbad name\tBad\n";
    const MANIFESTS: &str = "@ladybird\n# a remark\ncaps: net\n@music\ncaps: net audio-out\ntmp: .locomo\n@notes\ncaps:\n";

    #[test]
    fn live_store_keeps_local_apps_without_offering_unreleased_curated_projects() {
        let all = build_installable(HOME, MANIFESTS, "", &[]);
        assert!(all.iter().all(|entry| entry.installed));
        for id in ["ladybird", "music", "moonlander"] {
            assert!(all.iter().any(|entry| entry.id == id), "{id}");
        }
        assert!(!all.iter().any(|entry| entry.id == "skybreak"));
    }

    #[test]
    fn the_catalogue_is_the_designs_in_its_order_then_what_is_here() {
        let all = build(HOME, MANIFESTS);
        let ids: Vec<_> = all.iter().map(|e| e.id.as_str()).collect();
        assert_eq!(&ids[..8], ["weather", "ladybird", "camera", "messages", "community", "calendar", "moonlander", "hypernova"]);
        assert_eq!(ids.last(), Some(&"music"), "the handset's own applications come after the catalogue");
        assert!(!ids.contains(&"home") && !ids.contains(&"store") && !ids.contains(&".free"));
        let browser = &all[1];
        assert_eq!((browser.title.as_str(), browser.picture.as_str(), browser.installed), ("Browser", "browser", true));
        assert_eq!((browser.id.as_str(), browser.key.as_str()), ("ladybird", "browser"), "it opens by its own name; the Store knows it by the catalogue's");
        assert!(all.iter().all(|e| all.iter().filter(|o| o.key == e.key).count() == 1), "one entry for each key");
        assert_eq!(browser.maker.as_deref(), Some("LadybirdBrowser"));
        assert_eq!(browser.from.as_deref(), Some("github.com/LadybirdBrowser/ladybird"));
        let lander = all.iter().find(|e| e.id == "moonlander").unwrap();
        assert!(lander.installed && lander.game());
        let music = all.iter().find(|e| e.id == "music").unwrap();
        assert_eq!((music.kind, music.maker.as_ref()), (None, None), "nothing is made up for an application the catalogue does not know");
    }

    #[test]
    fn what_it_may_use_is_the_manifests_where_the_image_has_one() {
        assert_eq!(caps_of(MANIFESTS, "music"), Some(vec!["net".to_string(), "audio-out".to_string()]));
        assert_eq!(caps_of(MANIFESTS, "notes"), Some(vec![]));
        assert_eq!(caps_of(MANIFESTS, "weather"), None);
        let all = build(HOME, MANIFESTS);
        assert_eq!(all.iter().find(|e| e.id == "music").unwrap().uses, ["net", "audio-out"]);
        assert_eq!(all[0].uses, ["net", "location"], "not here: the catalogue's word");
        assert_eq!(use_row("net"), ("wifi", "The network".to_string()));
        assert_eq!(use_row("mic"), ("mic", "The microphone".to_string()));
        assert_eq!(use_row("audio-out"), ("volume", "The loudspeaker".to_string()));
        assert_eq!(use_row("bluetooth"), ("info", "bluetooth".to_string()));
    }

    #[test]
    fn kinds_filter_top_ranks_and_a_search_looks_through_everything() {
        let all = build("", "");
        let names = |q: &str, k: usize| shown(&all, q, k).0.iter().map(|e| e.title.clone()).collect::<Vec<_>>();
        assert_eq!(names("", 2), ["Moon Lander", "Hypernova", "Orbit", "Stack", "Bastion", "Skybreak", "Violet City"]);
        assert_eq!(names("", 4), ["Camera"]);
        assert_eq!(names("", 3).len(), 7, "Tools: and Community, not built yet (round 29)");
        assert_eq!(names("", TOP), names("", 5), "no counts on the handset: Top keeps the catalogue's order");
        assert!(shown(&all, "", TOP).1 && !shown(&all, "", 5).1 && !shown(&all, "", 2).1);
        // a search ignores the kind, and its bars carry no place
        assert_eq!(names("ca", 1), ["Camera", "Calendar"]);
        assert!(!shown(&all, "ca", TOP).1);
        assert!(names("tides", TOP).is_empty());
    }

    #[test]
    fn under_a_name_stands_who_made_it_and_never_a_made_up_count() {
        let all = build("", "");
        assert_eq!(under_name(&all[0], false).as_deref(), Some("by the agent"));
        assert_eq!(under_name(&all[1], false).as_deref(), Some("by ladybirdbrowser"));
        assert_eq!(under_name(&all[0], true), None);
    }

    #[test]
    fn typing_narrows_the_list_the_earlier_match_first() {
        let all = build("", "");
        let five = &all[..6];
        let names = |q: &str| narrowed(five, q).iter().map(|e| e.title.as_str()).collect::<Vec<_>>();
        assert_eq!(names(""), ["Weather", "Browser", "Camera", "Messages", "Community", "Calendar"]);
        assert_eq!(names("ca"), ["Camera", "Calendar"]);
        assert_eq!(names("e"), ["Weather", "Messages", "Camera", "Calendar", "Browser"]);
        assert!(names("tides").is_empty());
    }

    #[test]
    fn the_pictures_follow_the_rules_of_extra_js() {
        // handoff/screens/store-page.json: the dots of Moon Lander
        let lander = rows(&[
            "................",
            "................",
            "................",
            "......####......",
            ".....######.....",
            "....########....",
            "....########....",
            "...##########...",
            "...##########...",
            "...##########...",
            "....#......#....",
            "...#...##...#...",
            "..#....##....#..",
            ".##..........##.",
            "................",
            "................",
        ]);
        assert_eq!(rule_picture("moonlander"), Some(lander));
        for name in ["hypernova", "orbit", "stack", "bastion", "skybreak", "violetcity", "dice", "scorekeeper"] {
            let rows = rule_picture(name).unwrap();
            assert!(rows.iter().map(|r| r.count_ones()).sum::<u32>() > 12, "{name} draws something");
        }
        assert_eq!(rule_picture("weather"), None, "the system's own pictures are the system's");
    }

    #[test]
    fn merges_remote_topic_repos_and_dedupes_known_and_installed() {
        let remote = vec![
            RemoteRepo {
                full_name: "wonderdawg/violetos-hypernova".into(),
                name: "violetos-hypernova".into(),
                owner: "wonderdawg".into(),
                description: "Star game".into(),
                stars: 20,
                topics: vec!["violetos".into()],
                default_branch: "main".into(),
                pkg_id: "hypernova".into(),
                title: "Hypernova".into(),
                kind: RepoKind::Games,
            },
            RemoteRepo {
                full_name: "wonderdawg/violetos-kino".into(),
                name: "violetos-kino".into(),
                owner: "wonderdawg".into(),
                description: "Movies on the phone".into(),
                stars: 18,
                topics: vec!["violetos".into()],
                default_branch: "main".into(),
                pkg_id: "kino".into(),
                title: "Kino".into(),
                kind: RepoKind::Media,
            },
            RemoteRepo {
                full_name: "nskpaun/wifispeed".into(),
                name: "wifispeed".into(),
                owner: "nskpaun".into(),
                description: "Measure Wi-Fi throughput".into(),
                stars: 5,
                topics: vec!["violetos".into()],
                default_branch: "main".into(),
                pkg_id: "wifispeed".into(),
                title: "WifiSpeed".into(),
                kind: RepoKind::Tools,
            },
        ];
        let all = build_with_remote("kino\tKino\n", "", &remote);
        assert_eq!(all.iter().filter(|e| e.key == "hypernova").count(), 1, "KNOWN entry is not duplicated");
        let hypernova = all.iter().find(|e| e.key == "hypernova").unwrap();
        assert_eq!(hypernova.from.as_deref(), Some("github.com/wonderdawg/violetos-hypernova"));
        let kino = all.iter().find(|e| e.key == "kino").unwrap();
        assert!(kino.installed);
        assert_eq!(kino.kind, Some(Kind::Media));
        assert_eq!(kino.from.as_deref(), Some("github.com/wonderdawg/violetos-kino"));
        let wifi = all.iter().find(|e| e.key == "wifispeed").unwrap();
        assert!(!wifi.installed);
        assert_eq!(wifi.kind, Some(Kind::Tools));
    }

    #[test]
    fn installed_state_distinguishes_built_in_vs_removable_and_merges_bitchat() {
        let home = "ladybird\tLadybird\nmoonlander\tMoon Lander\nbitchat\tbitchat\ncommunity\tCommunity\n";
        let manifests = "@ladybird\ncaps: net\n@bitchat\ncaps: hci\n";
        let installed = "python\t15406558\tPython\tpackage\nmoonlander\t262144\tMoon Lander\nladybird\t2999800\tLadybird\n.free\t1048576\t\n";
        let all = build_with_state(home, manifests, installed, &[]);

        let sizes = parse_installed_sizes(installed);
        assert_eq!(sizes.get("moonlander"), Some(&262144));
        assert!(!sizes.contains_key("python"));
        assert!(!sizes.contains_key(".free"));

        let browser = all.iter().find(|e| e.key == "browser").unwrap();
        assert!(browser.installed && browser.built_in);
        assert!(!browser.removable, "built-in image manifest overrides APPSTORE removability");

        let community = all.iter().find(|e| e.key == "community").unwrap();
        assert!(community.installed && community.built_in && !community.removable, "manifestless initfs apps with no APPSTORE entry stay built-in");

        let lander = all.iter().find(|e| e.key == "moonlander").unwrap();
        assert!(lander.installed && !lander.built_in && lander.removable);
        assert_eq!(lander.installed_bytes, Some(262144));

        assert_eq!(all.iter().filter(|e| e.id == "bitchat").count(), 1);
        let messages = all.iter().find(|e| e.key == "messages").unwrap();
        assert_eq!(messages.id, "bitchat");
        assert!(messages.installed && messages.built_in && !messages.removable);
        assert_eq!(messages.uses, ["hci"]);
    }
}
