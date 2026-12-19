//! Live GitHub Issues fetcher & lightweight zero-dependency JSON parser for
//! `Immortal-Protocols/VioletOS` missions.
//!
//! Reuses the proven `violet::http` (rustls + webpki-roots) HTTPS transport
//! pattern from `apps/open/store/src/github.rs` so `missions` adds zero extra
//! crate dependencies.

use std::collections::BTreeSet;
use std::sync::mpsc::Sender;

use crate::model::{
    clean_mission_title, parse_form_fallback_meta, parse_mission_body, sort_and_rank_contributors,
    sort_missions, Category, Contributor, Mission, Tier,
};
use crate::store;

pub const REPO: &str = "Immortal-Protocols/VioletOS";
pub const MISSIONS_INDEX_URL: &str =
    "https://raw.githubusercontent.com/Immortal-Protocols/VioletOS/refs/heads/main/docs/missions.json";
pub const ISSUES_URL: &str =
    "https://api.github.com/repos/Immortal-Protocols/VioletOS/issues?labels=mission&state=all&per_page=100";
pub const LEADERBOARD_URL: &str =
    "https://raw.githubusercontent.com/Immortal-Protocols/VioletOS/main/docs/leaderboard.json";
pub const CONTRIBUTORS_URL: &str =
    "https://api.github.com/repos/Immortal-Protocols/VioletOS/contributors?per_page=30";

const MAX_REDIRECTS: usize = 5;
const ISSUES_PER_PAGE: usize = 100;
const MAX_ISSUE_PAGES: usize = 5;

/// Background fetch worker result delivered over an `mpsc` channel.
pub enum FetchMsg {
    Loaded(Result<Vec<Mission>, String>),
    Leaderboard(Result<Vec<Contributor>, String>),
}

// ---------------------------------------------------------------- lightweight JSON parser

pub mod json {
    #[derive(Clone, Debug, PartialEq)]
    pub enum Val {
        Null,
        Bool(bool),
        Num(f64),
        Str(String),
        Arr(Vec<Val>),
        Obj(Vec<(String, Val)>),
    }

    impl Val {
        pub fn get(&self, key: &str) -> Option<&Val> {
            match self {
                Val::Obj(pairs) => pairs.iter().find(|(k, _)| k == key).map(|(_, v)| v),
                _ => None,
            }
        }

        pub fn as_str(&self) -> Option<&str> {
            match self {
                Val::Str(s) => Some(s.as_str()),
                _ => None,
            }
        }

        pub fn as_bool(&self) -> Option<bool> {
            match self {
                Val::Bool(b) => Some(*b),
                _ => None,
            }
        }

        pub fn as_u64(&self) -> Option<u64> {
            match self {
                Val::Num(n) if *n >= 0.0 => Some(*n as u64),
                _ => None,
            }
        }

        pub fn as_arr(&self) -> Option<&[Val]> {
            match self {
                Val::Arr(a) => Some(a.as_slice()),
                _ => None,
            }
        }
    }

    struct Parser<'a> {
        b: &'a [u8],
        i: usize,
    }

    impl<'a> Parser<'a> {
        fn ws(&mut self) {
            while self.i < self.b.len() && self.b[self.i].is_ascii_whitespace() {
                self.i += 1;
            }
        }

        fn peek(&mut self) -> Option<u8> {
            self.ws();
            self.b.get(self.i).copied()
        }

        fn next(&mut self) -> Option<u8> {
            let c = self.b.get(self.i).copied()?;
            self.i += 1;
            Some(c)
        }

        fn expect(&mut self, want: u8) -> Result<(), String> {
            self.ws();
            match self.next() {
                Some(c) if c == want => Ok(()),
                _ => Err(format!("expected '{}' at {}", want as char, self.i)),
            }
        }

        fn parse_str(&mut self) -> Result<String, String> {
            self.expect(b'"')?;
            let mut out = String::new();
            while let Some(c) = self.next() {
                if c == b'"' {
                    return Ok(out);
                }
                if c == b'\\' {
                    let esc = self.next().ok_or("unterminated escape")?;
                    match esc {
                        b'"' => out.push('"'),
                        b'\\' => out.push('\\'),
                        b'/' => out.push('/'),
                        b'b' => out.push('\u{0008}'),
                        b'f' => out.push('\u{000c}'),
                        b'n' => out.push('\n'),
                        b'r' => out.push('\r'),
                        b't' => out.push('\t'),
                        b'u' => {
                            let code = self.hex4()?;
                            if (0xD800..=0xDBFF).contains(&code)
                                && self.b.get(self.i..self.i + 2) == Some(b"\\u")
                            {
                                self.i += 2;
                                let low = self.hex4()?;
                                if (0xDC00..=0xDFFF).contains(&low) {
                                    let cp = 0x10000
                                        + (((u32::from(code) - 0xD800) << 10)
                                            | (u32::from(low) - 0xDC00));
                                    if let Some(ch) = char::from_u32(cp) {
                                        out.push(ch);
                                        continue;
                                    }
                                }
                            }
                            out.push(char::from_u32(u32::from(code)).unwrap_or('\u{FFFD}'));
                        }
                        other => return Err(format!("bad escape \\{}", other as char)),
                    }
                } else if c < 0x80 {
                    out.push(c as char);
                } else {
                    let start = self.i - 1;
                    let width = if c & 0xE0 == 0xC0 {
                        2
                    } else if c & 0xF0 == 0xE0 {
                        3
                    } else {
                        4
                    };
                    let end = (start + width).min(self.b.len());
                    let s = std::str::from_utf8(&self.b[start..end])
                        .map_err(|_| "invalid utf8")?;
                    out.push_str(s);
                    self.i = end;
                }
            }
            Err("unterminated string".into())
        }

        fn hex4(&mut self) -> Result<u16, String> {
            let slice = self
                .b
                .get(self.i..self.i + 4)
                .ok_or("truncated \\u escape")?;
            self.i += 4;
            let s = std::str::from_utf8(slice).map_err(|_| "bad \\u")?;
            u16::from_str_radix(s, 16).map_err(|_| "bad \\u hex".into())
        }

        fn parse_num(&mut self) -> Result<Val, String> {
            let start = self.i;
            if self.b.get(self.i) == Some(&b'-') {
                self.i += 1;
            }
            while self.i < self.b.len()
                && matches!(
                    self.b[self.i],
                    b'0'..=b'9' | b'.' | b'e' | b'E' | b'+' | b'-'
                )
            {
                self.i += 1;
            }
            let s = std::str::from_utf8(&self.b[start..self.i]).map_err(|_| "bad num")?;
            let n = s.parse::<f64>().map_err(|_| format!("bad number {s}"))?;
            Ok(Val::Num(n))
        }

        fn parse_val(&mut self) -> Result<Val, String> {
            match self.peek().ok_or("unexpected eof")? {
                b'{' => {
                    self.i += 1;
                    let mut pairs = Vec::new();
                    if self.peek() == Some(b'}') {
                        self.i += 1;
                        return Ok(Val::Obj(pairs));
                    }
                    loop {
                        let k = self.parse_str()?;
                        self.expect(b':')?;
                        let v = self.parse_val()?;
                        pairs.push((k, v));
                        match self.peek() {
                            Some(b',') => self.i += 1,
                            Some(b'}') => {
                                self.i += 1;
                                break;
                            }
                            _ => return Err("expected , or }".into()),
                        }
                    }
                    Ok(Val::Obj(pairs))
                }
                b'[' => {
                    self.i += 1;
                    let mut items = Vec::new();
                    if self.peek() == Some(b']') {
                        self.i += 1;
                        return Ok(Val::Arr(items));
                    }
                    loop {
                        items.push(self.parse_val()?);
                        match self.peek() {
                            Some(b',') => self.i += 1,
                            Some(b']') => {
                                self.i += 1;
                                break;
                            }
                            _ => return Err("expected , or ]".into()),
                        }
                    }
                    Ok(Val::Arr(items))
                }
                b'"' => self.parse_str().map(Val::Str),
                b't' if self.b.get(self.i..self.i + 4) == Some(b"true") => {
                    self.i += 4;
                    Ok(Val::Bool(true))
                }
                b'f' if self.b.get(self.i..self.i + 5) == Some(b"false") => {
                    self.i += 5;
                    Ok(Val::Bool(false))
                }
                b'n' if self.b.get(self.i..self.i + 4) == Some(b"null") => {
                    self.i += 4;
                    Ok(Val::Null)
                }
                b'-' | b'0'..=b'9' => self.parse_num(),
                c => Err(format!("unexpected byte {}", c as char)),
            }
        }
    }

    pub fn parse(bytes: &[u8]) -> Result<Val, String> {
        let mut p = Parser { b: bytes, i: 0 };
        p.parse_val()
    }

    pub fn push_escaped(out: &mut String, s: &str) {
        out.push('"');
        for ch in s.chars() {
            match ch {
                '"' => out.push_str("\\\""),
                '\\' => out.push_str("\\\\"),
                '\n' => out.push_str("\\n"),
                '\r' => out.push_str("\\r"),
                '\t' => out.push_str("\\t"),
                c if c.is_control() => {
                    out.push_str(&format!("\\u{:04x}", c as u32));
                }
                c => out.push(c),
            }
        }
        out.push('"');
    }
}

// ---------------------------------------------------------------- GitHub Issues parsing

/// Parse a GitHub `/repos/.../issues` JSON array OR a pre-compiled
/// `docs/missions.json` (`{"missions":[...]}`) into `(missions, raw_item_count)`.
/// Pull requests (items with a non-null `"pull_request"` key) are skipped.
pub fn parse_issues_page(bytes: &[u8]) -> Result<(Vec<Mission>, usize), String> {
    let root = json::parse(bytes).map_err(|_| "Malformed GitHub JSON response".to_string())?;
    let items = root
        .as_arr()
        .or_else(|| root.get("missions").and_then(|v| v.as_arr()))
        .or_else(|| root.get("issues").and_then(|v| v.as_arr()))
        .ok_or_else(|| "Unexpected GitHub response format".to_string())?;

    let raw_count = items.len();
    let mut missions = Vec::with_capacity(raw_count);
    for item in items {
        // GitHub's /issues endpoint includes pull requests; skip them.
        if let Some(pr) = item.get("pull_request") {
            if !matches!(pr, json::Val::Null) {
                continue;
            }
        }

        let Some(number) = item.get("number").and_then(|v| v.as_u64()) else {
            continue;
        };
        let raw_title = item.get("title").and_then(|v| v.as_str()).unwrap_or("");
        let title = clean_mission_title(raw_title);
        let body = item.get("body").and_then(|v| v.as_str()).unwrap_or("");
        let state = item.get("state").and_then(|v| v.as_str()).unwrap_or("open");
        let closed = item
            .get("closed")
            .and_then(|v| v.as_bool())
            .unwrap_or_else(|| state.eq_ignore_ascii_case("closed"));
        let url = item
            .get("html_url")
            .and_then(|v| v.as_str())
            .or_else(|| item.get("url").and_then(|v| v.as_str()))
            .filter(|u| !u.is_empty())
            .map(String::from)
            .unwrap_or_else(|| format!("https://github.com/{REPO}/issues/{number}"));
        let updated_at = item
            .get("updated_at")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();

        let mut category: Option<Category> = item
            .get("category")
            .and_then(|v| v.as_str())
            .and_then(Category::from_key);
        let mut tier: Option<Tier> = item
            .get("tier")
            .and_then(|v| v.as_str())
            .and_then(Tier::from_key);
        let mut featured = item
            .get("featured")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);

        if let Some(labels) = item.get("labels").and_then(|v| v.as_arr()) {
            for label in labels {
                let name = label
                    .get("name")
                    .and_then(|v| v.as_str())
                    .or_else(|| label.as_str())
                    .unwrap_or("");
                let lower = name.trim().to_ascii_lowercase();
                match lower.as_str() {
                    "mission:app" => category = Some(Category::App),
                    "mission:os" => category = Some(Category::Os),
                    "mission:security" => category = Some(Category::Security),
                    "tier:small" => tier = Some(Tier::Small),
                    "tier:medium" => tier = Some(Tier::Medium),
                    "tier:boss" => tier = Some(Tier::Boss),
                    "featured" => featured = true,
                    _ => {}
                }
            }
        }

        let (fallback_cat, fallback_tier) = parse_form_fallback_meta(body);
        let category = category.or(fallback_cat).unwrap_or(Category::App);
        let tier = tier.or(fallback_tier).unwrap_or(Tier::Medium);

        let parsed = parse_mission_body(body);
        let summary = if parsed.summary.is_empty() {
            format!("{} mission #{}", category.label(), number)
        } else {
            parsed.summary
        };
        let goal = if parsed.goal.is_empty() {
            summary.clone()
        } else {
            parsed.goal
        };

        let mut mission = Mission {
            number,
            points: parsed.points,
            title,
            category,
            tier,
            featured,
            closed,
            summary,
            problem: parsed.problem,
            goal,
            criteria: parsed.criteria,
            hints: parsed.hints,
            url,
            updated_at,
        };
        crate::model::fill_original_briefing(&mut mission);
        missions.push(mission);
    }

    sort_missions(&mut missions);
    Ok((missions, raw_count))
}

/// Parse a GitHub `/repos/.../issues` JSON array OR `docs/missions.json`
/// (`{"missions":[...]}`) into sorted `Mission` records.
pub fn parse_issues_json(bytes: &[u8]) -> Result<Vec<Mission>, String> {
    parse_issues_page(bytes).map(|(missions, _)| missions)
}

/// Merge multiple paginated issue batches, deduplicating by issue number and
/// sorting cleanly.
pub fn merge_mission_pages(pages: Vec<Vec<Mission>>) -> Vec<Mission> {
    let mut seen = BTreeSet::new();
    let mut all = Vec::new();
    for page in pages {
        for mission in page {
            if seen.insert(mission.number) {
                all.push(mission);
            }
        }
    }
    sort_missions(&mut all);
    all
}

// ---------------------------------------------------------------- Leaderboard & Contributors parsing

fn read_str_vec(val: &json::Val, key: &str) -> Vec<String> {
    val.get(key)
        .and_then(|v| v.as_arr())
        .map(|arr| {
            arr.iter()
                .filter_map(|item| item.as_str().map(str::trim))
                .filter(|s| !s.is_empty())
                .map(String::from)
                .collect()
        })
        .unwrap_or_default()
}

fn title_case_stamp_id(id: &str) -> String {
    id.split(['_', '-'])
        .filter(|w| !w.is_empty())
        .map(|w| {
            let lower = w.to_ascii_lowercase();
            if lower == "pr" {
                return "PR".to_string();
            }
            let mut ch = lower.chars();
            match ch.next() {
                Some(first) => first.to_uppercase().collect::<String>() + ch.as_str(),
                None => String::new(),
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

fn read_stamps(val: &json::Val) -> Vec<String> {
    if let Some(arr) = val.get("stamps").and_then(|v| v.as_arr()) {
        let mut out = Vec::with_capacity(arr.len());
        for item in arr {
            if let Some(s) = item.as_str() {
                let t = s.trim();
                if !t.is_empty() {
                    out.push(t.to_string());
                }
            } else if let Some(name) = item.get("name").and_then(|v| v.as_str()) {
                let t = name.trim();
                if !t.is_empty() {
                    out.push(t.to_string());
                }
            } else if let Some(id) = item.get("id").and_then(|v| v.as_str()) {
                let t = title_case_stamp_id(id);
                if !t.is_empty() {
                    out.push(t);
                }
            }
        }
        if !out.is_empty() {
            return out;
        }
    }
    if let Some(arr) = val.get("stamp_ids").and_then(|v| v.as_arr()) {
        return arr
            .iter()
            .filter_map(|v| v.as_str())
            .map(title_case_stamp_id)
            .filter(|s| !s.is_empty())
            .collect();
    }
    Vec::new()
}

/// Parse `docs/leaderboard.json` (`{"contributors":[...]}` or bare array) into
/// sorted, 1-based ranked `Contributor` records.
pub fn parse_leaderboard_json(bytes: &[u8]) -> Result<Vec<Contributor>, String> {
    let root = json::parse(bytes).map_err(|_| "Malformed leaderboard JSON".to_string())?;
    let items = root
        .get("contributors")
        .and_then(|v| v.as_arr())
        .or_else(|| root.as_arr())
        .ok_or_else(|| "Missing contributors in leaderboard JSON".to_string())?;

    let mut out = Vec::with_capacity(items.len());
    for item in items {
        let handle = item
            .get("handle")
            .and_then(|v| v.as_str())
            .or_else(|| item.get("name").and_then(|v| v.as_str()))
            .or_else(|| item.get("login").and_then(|v| v.as_str()))
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let Some(handle) = handle else {
            continue;
        };
        let display_name = item
            .get("display_name")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(handle)
            .to_string();
        let contributions = item
            .get("contributions")
            .and_then(|v| v.as_u64())
            .or_else(|| item.get("n").and_then(|v| v.as_u64()))
            .unwrap_or(0) as u32;
        let pr_count = item
            .get("pr_count")
            .and_then(|v| v.as_u64())
            .unwrap_or(0) as u32;
        let points = item
            .get("points")
            .and_then(|v| v.as_u64())
            .map(|p| p as u32)
            .unwrap_or_else(|| contributions.saturating_mul(25));
        let areas = read_str_vec(item, "areas");
        let made = read_str_vec(item, "made");
        let stamps = read_stamps(item);
        let first = item
            .get("first")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_string();

        out.push(Contributor {
            rank: 0,
            handle: handle.to_string(),
            display_name,
            points,
            contributions,
            pr_count,
            areas,
            made,
            stamps,
            first,
        });
    }

    sort_and_rank_contributors(&mut out);
    Ok(out)
}

/// Parse GitHub `/repos/.../contributors` JSON array into ranked `Contributor`
/// records, skipping bots (`type == "Bot"`) and scoring `contributions * 25`.
pub fn parse_contributors_json(bytes: &[u8]) -> Result<Vec<Contributor>, String> {
    let root = json::parse(bytes).map_err(|_| "Malformed GitHub contributors JSON".to_string())?;
    let items = root
        .as_arr()
        .ok_or_else(|| "Unexpected GitHub contributors format".to_string())?;

    let mut out = Vec::with_capacity(items.len());
    for item in items {
        let kind = item.get("type").and_then(|v| v.as_str()).unwrap_or("");
        if kind.eq_ignore_ascii_case("bot") {
            continue;
        }
        let Some(handle) = item
            .get("login")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            continue;
        };
        if handle.ends_with("[bot]") {
            continue;
        }
        let contributions = item
            .get("contributions")
            .and_then(|v| v.as_u64())
            .unwrap_or(0) as u32;
        let points = contributions.saturating_mul(25);
        let commit_word = if contributions == 1 { "commit" } else { "commits" };
        out.push(Contributor {
            rank: 0,
            handle: handle.to_string(),
            display_name: handle.to_string(),
            points,
            contributions,
            pr_count: 0,
            areas: Vec::new(),
            made: vec![format!("{contributions} {commit_word} to VioletOS")],
            stamps: if contributions > 0 {
                vec!["First PR".to_string()]
            } else {
                Vec::new()
            },
            first: String::new(),
        });
    }

    sort_and_rank_contributors(&mut out);
    Ok(out)
}

/// Merge rich `leaderboard.json` entries with live GitHub `/contributors` rows.
/// Entries already present in `primary` keep their rich points/stamps/made/areas
/// (updating `contributions` if GitHub reports a higher count), while any new
/// GitHub contributors not yet in `primary` are appended and ranked.
pub fn merge_leaderboard(
    mut primary: Vec<Contributor>,
    github_contributors: Vec<Contributor>,
) -> Vec<Contributor> {
    for gh in github_contributors {
        if let Some(existing) = primary
            .iter_mut()
            .find(|c| c.handle.eq_ignore_ascii_case(&gh.handle))
        {
            if gh.contributions > existing.contributions {
                existing.contributions = gh.contributions;
            }
        } else {
            primary.push(gh);
        }
    }
    sort_and_rank_contributors(&mut primary);
    primary
}

// ---------------------------------------------------------------- HTTPS transport & worker

fn http_get_follow(
    url: &str,
    headers: &[(&str, &str)],
) -> Result<violet::http::Response, String> {
    let mut cur = url.to_string();
    for _ in 0..MAX_REDIRECTS {
        let resp = violet::http::get(&cur, headers)
            .map_err(|_| "Offline — check Wi-Fi and tap Retry".to_string())?;
        if matches!(resp.status, 301 | 302 | 303 | 307 | 308) {
            if let Some(loc) = resp.header("location") {
                if loc.starts_with("https://") {
                    cur = loc.to_string();
                    continue;
                }
                return Err("Unsafe HTTP redirect".into());
            }
        }
        return Ok(resp);
    }
    Err("Too many HTTP redirects".into())
}

fn fetch_missions_index() -> Result<Vec<Mission>, String> {
    let resp = http_get_follow(MISSIONS_INDEX_URL, &[("User-Agent", "VioletOS")])?;
    if resp.status != 200 {
        return Err(format!("Missions index returned HTTP {}", resp.status));
    }
    let missions = parse_issues_json(&resp.body)?;
    if missions.is_empty() {
        return Err("Missions index is empty".into());
    }
    Ok(missions)
}

fn fetch_missions_paginated() -> Result<Vec<Mission>, String> {
    let mut pages = Vec::new();
    for page in 1..=MAX_ISSUE_PAGES {
        let url = format!("{ISSUES_URL}&page={page}");
        let resp = http_get_follow(
            &url,
            &[
                ("User-Agent", "VioletOS"),
                ("Accept", "application/vnd.github+json"),
            ],
        )?;
        if resp.status == 403 || resp.status == 429 {
            if !pages.is_empty() {
                break;
            }
            return Err("GitHub rate limit reached — retry soon".into());
        }
        if resp.status != 200 {
            if !pages.is_empty() {
                break;
            }
            return Err(format!("GitHub returned HTTP {}", resp.status));
        }
        let (missions, raw_count) = parse_issues_page(&resp.body)?;
        pages.push(missions);
        if raw_count < ISSUES_PER_PAGE {
            break;
        }
    }
    Ok(merge_mission_pages(pages))
}

/// Fetch live missions over VioletOS HTTPS.
///
/// 1. First tries `docs/missions.json` (1 single request for 300–500+ missions,
///    zero GitHub API rate limit).
/// 2. Falls back to paginated live GitHub Issues API (`per_page=100`, up to 5
///    pages / 500 missions) if the index isn't published yet.
pub fn fetch_missions() -> Result<Vec<Mission>, String> {
    if let Ok(missions) = fetch_missions_index() {
        return Ok(missions);
    }
    fetch_missions_paginated()
}

/// Spawn a background thread that fetches live missions, updates the local
/// cache on success, and delivers `FetchMsg::Loaded` on `tx`.
pub fn spawn_fetch(tx: Sender<FetchMsg>) {
    std::thread::spawn(move || {
        let res = fetch_missions();
        if let Ok(ref missions) = res {
            let _ = store::save_cache(missions);
        }
        let _ = tx.send(FetchMsg::Loaded(res));
    });
}

fn fetch_raw_leaderboard() -> Result<Vec<Contributor>, String> {
    let resp = http_get_follow(LEADERBOARD_URL, &[("User-Agent", "VioletOS")])?;
    if resp.status != 200 {
        return Err(format!("Leaderboard returned HTTP {}", resp.status));
    }
    parse_leaderboard_json(&resp.body)
}

fn fetch_github_contributors() -> Result<Vec<Contributor>, String> {
    let resp = http_get_follow(
        CONTRIBUTORS_URL,
        &[
            ("User-Agent", "VioletOS"),
            ("Accept", "application/vnd.github+json"),
        ],
    )?;
    if resp.status == 403 || resp.status == 429 {
        return Err("GitHub rate limit reached — retry soon".into());
    }
    if resp.status != 200 {
        return Err(format!("GitHub returned HTTP {}", resp.status));
    }
    parse_contributors_json(&resp.body)
}

/// Fetch the live contributor leaderboard.
///
/// Tries `docs/leaderboard.json` on `Immortal-Protocols/VioletOS` for rich
/// points, Passport stamps, areas, and shipped highlights, AND merges/falls
/// back to the live GitHub `/contributors` endpoint so new contributors appear
/// automatically with zero accounts needed.
pub fn fetch_leaderboard() -> Result<Vec<Contributor>, String> {
    let rich = fetch_raw_leaderboard();
    let live = fetch_github_contributors();
    match (rich, live) {
        (Ok(primary), Ok(gh)) => Ok(merge_leaderboard(primary, gh)),
        (Ok(primary), Err(_)) => Ok(primary),
        (Err(_), Ok(gh)) => Ok(gh),
        (Err(_), Err(err)) => Err(err),
    }
}

/// Spawn a background thread that fetches the live contributor leaderboard,
/// updates the local leaderboard cache on success, and delivers
/// `FetchMsg::Leaderboard` on `tx`.
pub fn spawn_leaderboard_fetch(tx: Sender<FetchMsg>) {
    std::thread::spawn(move || {
        let res = fetch_leaderboard();
        if let Ok(ref contributors) = res {
            let _ = store::save_leaderboard_cache(contributors);
        }
        let _ = tx.send(FetchMsg::Leaderboard(res));
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_issues_skips_pull_requests_and_extracts_labels() {
        let sample = br###"[
            {
                "number": 180,
                "title": "Battery & Thermal Diagnostics",
                "state": "open",
                "html_url": "https://github.com/Immortal-Protocols/VioletOS/issues/180",
                "updated_at": "2026-12-06T06:10:00Z",
                "labels": [
                    {"name": "mission"},
                    {"name": "mission:os"},
                    {"name": "tier:medium"}
                ],
                "body": "## Summary\nLive voltage and thermal telemetry\n\n## Goal\nAdd a battery page to Settings.\n\n## Acceptance Criteria\n- [ ] Shows charge %\n- [ ] Builds cleanly\n\n## Hints\n- Inspect apps/open/settings/"
            },
            {
                "number": 184,
                "title": "PR that happens to have mission label",
                "state": "open",
                "pull_request": {"url": "https://api.github.com/repos/Immortal-Protocols/VioletOS/pulls/184"},
                "labels": [{"name": "mission"}, {"name": "mission:os"}],
                "body": "## Summary\nShould be skipped"
            },
            {
                "number": 178,
                "title": "[Mission] Focus Timer & Pomodoro",
                "state": "open",
                "html_url": "https://github.com/Immortal-Protocols/VioletOS/issues/178",
                "updated_at": "2026-12-06T06:00:00Z",
                "labels": [
                    {"name": "mission"},
                    {"name": "mission:app"},
                    {"name": "featured"},
                    {"name": "tier:small"}
                ],
                "body": "## Summary\nTactile Faceplate timer\n\n## Goal\nBuild a Pomodoro timer."
            },
            {
                "number": 175,
                "title": "Completed Security Audit",
                "state": "closed",
                "labels": [
                    {"name": "mission"},
                    {"name": "mission:security"},
                    {"name": "tier:boss"}
                ],
                "body": "Plain body describing the audit."
            }
        ]"###;

        let missions = parse_issues_json(sample).unwrap();
        assert_eq!(missions.len(), 3, "pull request must be filtered out");

        // Featured open issue #178 sorts first.
        assert_eq!(missions[0].number, 178);
        assert_eq!(missions[0].title, "Focus Timer & Pomodoro");
        assert_eq!(missions[0].category, Category::App);
        assert_eq!(missions[0].tier, Tier::Small);
        assert!(missions[0].featured);
        assert!(!missions[0].closed);

        // Next open issue #180.
        assert_eq!(missions[1].number, 180);
        assert_eq!(missions[1].category, Category::Os);
        assert_eq!(missions[1].tier, Tier::Medium);
        assert_eq!(missions[1].criteria, vec!["Shows charge %", "Builds cleanly"]);
        assert_eq!(missions[1].hints, vec!["Inspect apps/open/settings/"]);

        // Closed issue #175 sorts last.
        assert_eq!(missions[2].number, 175);
        assert_eq!(missions[2].category, Category::Security);
        assert_eq!(missions[2].tier, Tier::Boss);
        assert!(missions[2].closed);
        assert_eq!(missions[2].summary, "Plain body describing the audit.");
        assert_eq!(
            missions[2].url,
            "https://github.com/Immortal-Protocols/VioletOS/issues/175"
        );
    }

    #[test]
    fn rejects_malformed_or_non_array_json() {
        assert!(parse_issues_json(b"not json").is_err());
        assert!(parse_issues_json(b"{\"message\":\"rate limit\"}").is_err());
        assert_eq!(parse_issues_json(b"[]").unwrap().len(), 0);
    }

    #[test]
    fn handles_unicode_escapes_and_null_body() {
        let sample = br#"[
            {
                "number": 199,
                "title": "Rocket \uD83D\uDE80 Mission",
                "state": "open",
                "labels": [{"name": "mission"}, {"name": "mission:app"}],
                "body": null
            }
        ]"#;
        let missions = parse_issues_json(sample).unwrap();
        assert_eq!(missions.len(), 1);
        assert_eq!(missions[0].title, "Rocket 🚀 Mission");
        assert_eq!(missions[0].summary, "Apps mission #199");
        assert_eq!(missions[0].goal, "Apps mission #199");
    }

    #[test]
    fn parses_leaderboard_json_with_stamp_objects_and_strings() {
        let sample = br#"{
            "schema_version": "1.0.0",
            "contributors": [
                {
                    "handle": "wonderdawg",
                    "display_name": "Farb Nivi",
                    "points": 8686,
                    "n": 46,
                    "pr_count": 16,
                    "areas": ["hardware", "app"],
                    "made": ["Fogona SMP", "Kino app"],
                    "first": "nov 2026",
                    "stamps": [
                        {"id": "first_pr", "name": "First PR"},
                        {"id": "shipped", "name": "Shipped"}
                    ]
                },
                {
                    "handle": "nskpaun",
                    "display_name": "Nathan Spaun",
                    "points": 26176,
                    "n": 126,
                    "pr_count": 124,
                    "areas": ["hardware", "kernel", "radio"],
                    "made": ["AArch64 bring-up"],
                    "first": "nov 2026",
                    "stamps": ["First PR", "Red Team"]
                }
            ]
        }"#;

        let board = parse_leaderboard_json(sample).unwrap();
        assert_eq!(board.len(), 2);
        assert_eq!(board[0].handle, "nskpaun");
        assert_eq!(board[0].rank, 1);
        assert_eq!(board[0].points, 26176);
        assert_eq!(board[0].contributions, 126);
        assert_eq!(board[0].pr_count, 124);
        assert_eq!(board[0].stamps, vec!["First PR", "Red Team"]);

        assert_eq!(board[1].handle, "wonderdawg");
        assert_eq!(board[1].rank, 2);
        assert_eq!(board[1].display_name, "Farb Nivi");
        assert_eq!(board[1].stamps, vec!["First PR", "Shipped"]);
    }

    #[test]
    fn parses_github_contributors_skips_bots_and_merges_with_leaderboard() {
        let gh_sample = br#"[
            {"login": "dependabot[bot]", "type": "Bot", "contributions": 99},
            {"login": "nskpaun", "type": "User", "contributions": 540},
            {"login": "newbuilder", "type": "User", "contributions": 4}
        ]"#;
        let gh = parse_contributors_json(gh_sample).unwrap();
        assert_eq!(gh.len(), 2, "bots must be filtered out");
        assert_eq!(gh[0].handle, "nskpaun");
        assert_eq!(gh[0].points, 540 * 25);
        assert_eq!(gh[1].handle, "newbuilder");
        assert_eq!(gh[1].points, 100);
        assert_eq!(gh[1].rank, 2);

        let primary = vec![Contributor {
            rank: 1,
            handle: "nskpaun".into(),
            display_name: "Nathan Spaun".into(),
            points: 26176,
            contributions: 126,
            pr_count: 124,
            areas: vec!["kernel".into()],
            made: vec!["AArch64".into()],
            stamps: vec!["Red Team".into()],
            first: "nov 2026".into(),
        }];
        let merged = merge_leaderboard(primary, gh);
        assert_eq!(merged.len(), 2);
        assert_eq!(merged[0].handle, "nskpaun");
        assert_eq!(merged[0].points, 26176, "rich points preserved");
        assert_eq!(merged[0].contributions, 540, "live higher commit count merged");
        assert_eq!(merged[0].stamps, vec!["Red Team"]);
        assert_eq!(merged[1].handle, "newbuilder");
        assert_eq!(merged[1].rank, 2);
        assert_eq!(merged[1].points, 100);
    }

    #[test]
    fn parses_repo_docs_leaderboard_json() {
        let raw = include_bytes!("../../../../docs/leaderboard.json");
        let board = parse_leaderboard_json(raw).expect("docs/leaderboard.json must parse");
        let index = json::parse(raw).unwrap();
        let total: u64 = board.iter().map(|c| u64::from(c.points)).sum();
        assert!(!board.is_empty());
        assert_eq!(index.get("total_contributors").and_then(|v| v.as_u64()), Some(board.len() as u64));
        assert_eq!(index.get("total_points").and_then(|v| v.as_u64()), Some(total));
        assert!(board.windows(2).all(|pair| pair[0].points >= pair[1].points));
        for (i, row) in board.iter().enumerate() {
            assert_eq!(row.rank as usize, i + 1);
            assert!(!row.handle.is_empty());
        }
        assert!(board.iter().any(|c| c.stamps.iter().any(|s| s == "Red Team")));
    }

    #[test]
    fn parses_repo_docs_missions_index_and_scales_to_350_missions() {
        let raw = include_bytes!("../../../../docs/missions.json");
        let missions = parse_issues_json(raw).expect("docs/missions.json must parse");
        let index = json::parse(raw).expect("index must be valid JSON");
        assert_eq!(index.get("count").and_then(|count| count.as_u64()), Some(missions.len() as u64));
        assert_eq!(missions[0].number, 178, "featured #178 sorts first");
        assert!(missions[0].featured);
        assert_eq!(missions[0].category, Category::App);
        assert!(missions.iter().any(|m| m.category == Category::Os));
        assert!(missions.iter().any(|m| m.category == Category::Security));

        // Build a synthetic 350-mission {"missions":[...]} index to verify scale.
        let mut big = String::from("{\"missions\":[");
        for i in 1..=350u64 {
            if i > 1 {
                big.push(',');
            }
            let cat = match i % 3 {
                0 => "mission:security",
                1 => "mission:app",
                _ => "mission:os",
            };
            let tier = match i % 3 {
                0 => "tier:boss",
                1 => "tier:small",
                _ => "tier:medium",
            };
            big.push_str(&format!(
                "{{\"number\":{i},\"title\":\"Mission {i}\",\"state\":\"open\",\"labels\":[\"mission\",\"{cat}\",\"{tier}\"],\"body\":\"## Summary\\nHook {i}\\n\\n## Goal\\nBuild item {i}.\"}}"
            ));
        }
        big.push_str("]}");
        let (parsed, raw_count) = parse_issues_page(big.as_bytes()).unwrap();
        assert_eq!(raw_count, 350);
        assert_eq!(parsed.len(), 350);
        assert_eq!(parsed[0].number, 350);
        assert_eq!(parsed[349].number, 1);

        // Verify cross-page deduplication preserves unique issues.
        let p1 = parsed[..2].to_vec();
        let p2 = parsed[1..4].to_vec();
        let merged = merge_mission_pages(vec![p1, p2]);
        assert_eq!(merged.len(), 4);
    }
}
