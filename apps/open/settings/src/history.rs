//! Find a lost note, see exactly what changed and recover it. The nearest
//! surface in the Mac backup stack is the selection. Move its time ruler
//! within thumb reach and separate selection from confirmation as in Photos.
//! Studio header, depth stack with date, ruler, scope rows and one dark key.
//! The bottom 56 points always belong to the system swipe.
use crate::{
    history_diff as diff,
    history_format::{self as wire, Snapshot},
    studio,
};
use std::{
    fs,
    time::{Duration, Instant},
};
use violet::{
    device::{TOUCH_DOWN, TOUCH_MOVE, TOUCH_UP},
    faceplate::{
        self as fp,
        spring::{spring, Glide, Motion, Tracker},
        studio as st, Style, Typography,
    },
    Canvas,
};
type Result<T> = std::result::Result<T, String>;
const IO: &str = "Couldn’t read the checkpoint";
const TOP: f32 = 146.;
const STEP: f32 = 72.;
const SOFT: u32 = 0xff707070;
const KEY_Y: f32 = 678.;
struct Point {
    slot: usize,
    id: String,
    s: Snapshot,
    book: diff::Book,
}
impl Point {
    fn load(slot: usize) -> Result<Option<Self>> {
        let status = violet::sys(&format!("history read {slot}"));
        if status == "empty" {
            return Ok(None);
        }
        let id = status
            .strip_prefix("ok ")
            .ok_or_else(|| error(&status))?
            .to_owned();
        let bytes = fs::read(wire::WINDOW).map_err(|_| IO)?;
        let _ = fs::remove_file(wire::WINDOW);
        let s = Snapshot::decode(&bytes)?;
        let book = diff::read_book(&s.notes)?;
        Ok(Some(Self { slot, id, s, book }))
    }
}
fn error(s: &str) -> String {
    s.strip_prefix("error ").unwrap_or(IO).to_owned()
}
fn command(cmd: &str) -> Result<()> {
    let status = violet::sys(cmd);
    if status == "ok" {
        Ok(())
    } else {
        Err(error(&status))
    }
}
fn date(t: i64) -> (String, String) {
    let (y, m, d) = violet::time::civil(t.div_euclid(86400));
    let month = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ][(m - 1) as usize];
    let v = t.rem_euclid(86400);
    (
        format!("{d} {month} {y}"),
        format!("{:02}:{:02}:{:02}", v / 3600, v / 60 % 60, v % 60),
    )
}
#[derive(Clone, Copy, PartialEq, Debug)]
enum Page {
    Locked,
    Timeline,
    Notes,
    Versions,
    Preview,
    Confirm,
}
#[derive(Clone, Copy, PartialEq, Debug)]
enum Hit {
    Back,
    Unlock,
    Save,
    Previous,
    Next,
    Scrub,
    Notes,
    Full,
    Versions,
    Row(usize),
    All,
    Continue,
    Confirm,
    Cancel,
    None,
}
#[derive(Clone, Debug)]
enum Scope {
    One(i64),
    Notes,
    Full,
    App(String),
}
impl Scope {
    fn label(&self) -> &str {
        match self {
            Self::One(_) => "note",
            Self::Notes => "Notes",
            Self::Full => "checkpoint",
            Self::App(_) => "version",
        }
    }
    fn page(&self) -> Page {
        match self {
            Self::One(_) | Self::Notes => Page::Notes,
            Self::Full => Page::Timeline,
            Self::App(_) => Page::Versions,
        }
    }
}
struct Plan {
    scope: Scope,
    command: String,
    notes: Option<Vec<u8>>,
    lines: Vec<(String, bool)>,
    count: usize,
}
fn reduced() -> bool {
    fp::look().settings.is("reduce", "on")
}
fn wrap(f: &Typography, s: &str, head: bool, out: &mut Vec<(String, bool)>) {
    let style = if head { fp::t().title } else { fp::t().label };
    for line in s.split('\n') {
        let mut row = String::new();
        for c in line.chars() {
            row.push(c);
            if f.width(style, &row) > 292. {
                row.pop();
                let end = row
                    .char_indices()
                    .filter(|(_, c)| c.is_whitespace())
                    .map(|(i, c)| i + c.len_utf8())
                    .last()
                    .unwrap_or(row.len());
                let rest = row.split_off(end);
                out.push((std::mem::replace(&mut row, rest), head));
                row.push(c);
            }
        }
        out.push((row, head))
    }
}
fn digest(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}
impl Plan {
    fn new(f: &Typography, live: &Point, past: &Point, scope: Scope) -> Result<Self> {
        let mut changes = Vec::new();
        let mut notes = None;
        let mut slot = "-".to_string();
        let verb = match &scope {
            Scope::App(name) => {
                let version = |p: &Point| {
                    p.s.apps
                        .iter()
                        .find(|(n, _)| n == name)
                        .map(|(_, b)| digest(b))
                        .ok_or("No compatible installation")
                };
                let old = version(live)?;
                let new = version(past)?;
                if old != new {
                    changes.push((format!("Replace {name}"),format!("Installed SHA-256\n{old}\n\nSaved SHA-256\n{new}\n\nApp data stays as it is.")))
                }
                slot = name.clone();
                "app"
            }
            _ => {
                let one = if let Scope::One(id) = scope {
                    Some(id)
                } else {
                    None
                };
                let book = diff::merge(&live.book, &past.book, one)?;
                if book.notes != live.book.notes {
                    changes = diff::describe(&live.book, &book);
                    slot = (book.revision % 2).to_string();
                    notes =
                        Some(serde_json::to_vec(&(book.revision, &book.notes)).map_err(|_| IO)?);
                }
                if matches!(scope, Scope::Full) {
                    if live.s.apps != past.s.apps {
                        return Err("Restore matching app versions first".into());
                    }
                    changes.extend(diff::describe_home(&live.s.home, &past.s.home)?);
                    changes.extend(diff::describe_settings(&live.s.prefs, &past.s.prefs));
                    "full"
                } else {
                    "notes"
                }
            }
        };
        let count = changes.len();
        let mut lines = Vec::new();
        for (name, details) in changes {
            wrap(f, &name, true, &mut lines);
            wrap(f, &details, false, &mut lines);
            lines.push((String::new(), false));
        }
        let command = format!(
            "history {verb} {} {{date}} {} {} {slot}",
            past.slot, live.id, past.id
        );
        Ok(Self {
            scope,
            command,
            notes,
            lines,
            count,
        })
    }
    fn run(&self) -> Result<()> {
        if self.count == 0 {
            return Err("Nothing to restore".into());
        }
        if let Some(bytes) = &self.notes {
            fs::write(wire::WINDOW, bytes).map_err(|_| IO)?
        }
        let answer = command(
            &self
                .command
                .replace("{date}", &violet::time::now_utc().to_string()),
        );
        let _ = fs::remove_file(wire::WINDOW);
        answer
    }
}
pub struct History {
    f: Typography,
    page: Page,
    passcode: bool,
    waiting: bool,
    check: Instant,
    live: Option<Point>,
    past: Vec<Point>,
    index: usize,
    plan: Option<Plan>,
    rows: Vec<(Scope, String, String)>,
    message: String,
    pressed: Hit,
    down: (f32, f32),
    start: f32,
    drag: bool,
    tracker: Tracker,
    rail: Motion,
    scroll: Glide,
    sheet: Motion,
    closing: bool,
}
impl History {
    pub fn new() -> Self {
        Self {
            f: Typography::load(),
            page: Page::Locked,
            passcode: false,
            waiting: false,
            check: Instant::now(),
            live: None,
            past: vec![],
            index: 0,
            plan: None,
            rows: vec![],
            message: String::new(),
            pressed: Hit::None,
            down: (0., 0.),
            start: 0.,
            drag: false,
            tracker: Tracker::default(),
            rail: Motion::at(0.),
            scroll: Glide::at(0.),
            sheet: Motion::at(0.),
            closing: false,
        }
    }
    pub fn at_top(&self) -> bool {
        matches!(self.page, Page::Locked | Page::Timeline)
    }
    pub fn cancel(&mut self) {
        self.pressed = Hit::None;
        self.drag = false;
    }
    pub fn blur(&mut self) {
        self.page = Page::Locked;
        self.live = None;
        self.rail.set(0.);
        self.past.clear();
        self.rows.clear();
        self.plan = None;
        self.message.clear();
        self.cancel();
        self.scroll.set(0.);
        self.sheet.set(0.);
        self.closing = false;
    }
    pub fn close(&mut self) {
        self.blur();
        self.waiting = false;
        let _ = violet::sys("passcode forget");
    }
    pub fn enter(&mut self, set: bool) {
        self.passcode = set;
        if self.waiting {
            self.waiting = false;
            if violet::sys("passcode verified") == "ok" {
                if let Err(e) = self.refresh() {
                    self.message = e
                }
            } else if set {
                self.message = "Tap Unlock to open history".into()
            }
        }
    }
    fn refresh(&mut self) -> Result<()> {
        self.check = Instant::now();
        let live = Point::load(wire::LIVE)?.ok_or(IO)?;
        let mut points = Vec::new();
        for slot in 0..=wire::UNDO {
            if let Some(p) = Point::load(slot)? {
                points.push(p)
            }
        }
        points.sort_by_key(|p| p.s.seq);
        self.live = Some(live);
        self.past = points;
        self.index = self.past.len().saturating_sub(1);
        self.rail.set(self.index as f32);
        self.page = Page::Timeline;
        self.scroll.set(0.);
        self.plan = None;
        self.rows.clear();
        self.message.clear();
        Ok(())
    }
    fn choose(&mut self, page: Page) {
        self.page = page;
        self.scroll.set(0.);
        self.rows.clear();
        let live = self.live.as_ref().unwrap();
        let past = &self.past[self.index];
        if page == Page::Versions {
            for (name, bytes) in &past.s.apps {
                let state = match live.s.apps.iter().find(|(n, _)| n == name) {
                    Some((_, b)) if b == bytes => "Current version",
                    Some(_) => "Compare versions",
                    None => "Unavailable",
                };
                self.rows
                    .push((Scope::App(name.clone()), name.clone(), state.into()))
            }
        } else {
            for n in &past.book.notes {
                let state = match live.book.notes.iter().find(|p| p.0 == n.0) {
                    None => "Deleted",
                    Some(p) if p == n => "Unchanged",
                    _ => "Edited",
                };
                self.rows.push((
                    Scope::One(n.0),
                    n.2.lines().next().unwrap_or("Untitled").into(),
                    state.into(),
                ));
            }
            for n in &live.book.notes {
                if !past.book.notes.iter().any(|p| p.0 == n.0) {
                    self.rows.push((
                        Scope::One(n.0),
                        n.2.lines().next().unwrap_or("Untitled").into(),
                        "Added since · remove".into(),
                    ))
                }
            }
            self.rows.sort_by_key(|r| r.2 == "Unchanged");
        }
    }
    fn preview(&mut self, s: Scope) -> Result<()> {
        self.plan = Some(Plan::new(
            &self.f,
            self.live.as_ref().ok_or(IO)?,
            &self.past[self.index],
            s,
        )?);
        self.scroll.set(0.);
        self.page = Page::Preview;
        Ok(())
    }
    fn confirm(&mut self, on: bool) {
        self.closing = !on;
        self.page = Page::Confirm;
        if reduced() {
            self.sheet.set(on as u8 as f32);
            if !on {
                self.page = Page::Preview
            }
        } else {
            self.sheet.aim(on as u8 as f32)
        }
    }
    fn act(&mut self, hit: Hit) -> Result<bool> {
        self.message.clear();
        match hit {
            Hit::Back if self.at_top() => return Ok(true),
            Hit::Back if self.page == Page::Preview => {
                self.page = self.plan.take().unwrap().scope.page();
                self.scroll.set(0.);
            }
            Hit::Back => {
                self.page = Page::Timeline;
                self.scroll.set(0.)
            }
            Hit::Unlock => {
                command(if self.passcode {
                    "passcode history"
                } else {
                    "passcode set"
                })?;
                self.waiting = true
            }
            Hit::Save => {
                command(&format!("history save 0 {}", violet::time::now_utc()))?;
                self.refresh()?;
                self.message = "Checkpoint saved".into();
                fp::feel::haptic("success");
            }
            Hit::Previous => self.snap(self.index.saturating_sub(1) as f32, 0.),
            Hit::Next => self.snap((self.index + 1) as f32, 0.),
            Hit::Notes => self.choose(Page::Notes),
            Hit::Versions => self.choose(Page::Versions),
            Hit::Full => self.preview(Scope::Full)?,
            Hit::All => self.preview(Scope::Notes)?,
            Hit::Row(i) => self.preview(self.rows[i].0.clone())?,
            Hit::Continue => self.confirm(true),
            Hit::Cancel => self.confirm(false),
            Hit::Confirm => {
                let result = self.plan.as_ref().ok_or(IO)?.run();
                self.sheet.set(0.);
                self.page = Page::Preview;
                result?;
                fp::refresh();
                self.refresh()?;
                self.message = "Restored · Recovery point selected".into();
                fp::feel::haptic("success");
            }
            _ => (),
        }
        Ok(false)
    }
    fn hit(&self, x: f32, y: f32) -> Hit {
        if self.page == Page::Confirm {
            if self.closing {
                return Hit::None;
            }
            return if (445. ..508.).contains(&y) && (35. ..325.).contains(&x) {
                if x < 180. {
                    Hit::Cancel
                } else if self.sheet.value > 0.85 {
                    Hit::Confirm
                } else {
                    Hit::None
                }
            } else if !(291. ..524.).contains(&y) || !(20. ..340.).contains(&x) {
                Hit::Cancel
            } else {
                Hit::None
            };
        }
        if x <= 74. && (30. ..94.).contains(&y) {
            return Hit::Back;
        }
        if self.page == Page::Timeline
            && !self.past.is_empty()
            && x >= 277.
            && (30. ..94.).contains(&y)
        {
            return Hit::Save;
        }
        if y >= KEY_Y && y < 742. {
            return match self.page {
                Page::Locked => Hit::Unlock,
                Page::Timeline if self.past.is_empty() => Hit::Save,
                Page::Timeline => Hit::Full,
                Page::Notes => Hit::All,
                Page::Preview if self.plan.as_ref().is_some_and(|p| p.count > 0) => Hit::Continue,
                _ => Hit::None,
            };
        }
        if self.page == Page::Timeline && !self.past.is_empty() {
            return match y as i32 {
                350..=424 if self.past.len() > 1 => {
                    if x < 61. {
                        Hit::Previous
                    } else if x > 299. {
                        Hit::Next
                    } else {
                        Hit::Scrub
                    }
                }
                440..=525 => Hit::Notes,
                530..=615 => Hit::Versions,
                _ => Hit::None,
            };
        }
        if matches!(self.page, Page::Notes | Page::Versions) && (TOP..622.).contains(&y) {
            let i = ((y - TOP + self.scroll.value) / STEP) as usize;
            if i < self.rows.len() {
                return Hit::Row(i);
            }
        }
        Hit::None
    }
    fn max(&self) -> f32 {
        match self.page {
            Page::Preview => self
                .plan
                .as_ref()
                .map_or(0., |p| (p.lines.len() as f32 * 24. - 415.).max(0.)),
            Page::Notes | Page::Versions => (self.rows.len() as f32 * STEP - 466.).max(0.),
            _ => 0.,
        }
    }
    fn select(&mut self) {
        let ix = (self.rail.value.round() as usize).min(self.past.len().saturating_sub(1));
        if self.index != ix {
            self.index = ix;
            self.message.clear();
            fp::feel::haptic("tick");
        }
    }
    fn snap(&mut self, value: f32, v: f32) {
        let to = value
            .round()
            .clamp(0., self.past.len().saturating_sub(1) as f32);
        if reduced() {
            self.rail.set(to);
            self.select()
        } else {
            self.rail.to(to, v)
        }
    }
    pub fn touch(&mut self, kind: u16, x: i32, y: i32, t: u64) -> bool {
        let (x, y) = (x as f32 / fp::SCALE, y as f32 / fp::SCALE);
        let t = fp::scroll::stamp(t, Instant::now());
        if kind == TOUCH_DOWN {
            self.pressed = self.hit(x, y);
            self.down = (x, y);
            self.drag = false;
            self.tracker.start(t, x, y);
            self.start = self.scroll.value;
            self.scroll.set(self.start);
            if self.page == Page::Timeline {
                self.rail.set(self.index as f32)
            }
        } else {
            self.tracker.add(t, x, y)
        }
        if self.pressed == Hit::Scrub {
            let last = self.past.len().saturating_sub(1) as f32;
            let pos = ((x - 74.) / 212.).clamp(0., 1.) * last;
            self.rail.set(pos);
            self.select();
            if kind == TOUCH_UP {
                let v = (self.tracker.velocity().0 * last / 212.).clamp(-12., 12.);
                self.snap(pos + if reduced() { 0. } else { v * 0.055 }, v);
                self.cancel();
            }
        } else if self.max() > 0.
            && self.down.1 > TOP
            && self.down.1 < 622.
            && (kind == TOUCH_MOVE || kind == TOUCH_UP)
            && (self.drag || (y - self.down.1).abs() > 6.)
        {
            self.drag = true;
            self.pressed = Hit::None;
            self.scroll
                .set((self.start + self.down.1 - y).clamp(0., self.max()));
            if kind == TOUCH_UP {
                if !reduced() {
                    let v = -self.tracker.velocity().1;
                    self.scroll.release(
                        (self.scroll.value + v * 0.18).clamp(0., self.max()),
                        true,
                        v,
                        Instant::now(),
                    );
                }
                self.cancel();
            }
        } else if kind == TOUCH_UP {
            let hit = self.pressed;
            self.cancel();
            if hit != Hit::None && hit == self.hit(x, y) {
                match self.act(hit) {
                    Ok(exit) => return exit,
                    Err(e) => {
                        self.message = e;
                        fp::feel::haptic("error");
                    }
                }
            }
        }
        false
    }
    pub fn moving(&self) -> bool {
        self.rail.moving() || self.sheet.moving() || self.scroll.moving()
    }
    pub fn tick(&mut self) -> bool {
        if self.page != Page::Locked && self.check.elapsed() >= Duration::from_secs(1) {
            self.check = Instant::now();
            if violet::sys("passcode verified") != "ok" {
                self.blur();
                return true;
            }
        }
        let moving = self.moving();
        if moving {
            let now = Instant::now();
            // Measured UIKit seven-tick slider response, averaged across two moves.
            self.rail.advance(now, &spring(0.40, 0.80), 0.002);
            self.select();
            self.scroll.advance(now);
            self.sheet.advance(
                now,
                &spring(if self.closing { 0.25 } else { 0.33 }, 0.81),
                0.001,
            );
            if self.closing && !self.sheet.moving() {
                self.closing = false;
                self.page = Page::Preview
            }
        }
        moving
    }
    fn key(&self, c: &mut Canvas, hit: Hit, text: &str) {
        st::key(
            c,
            &self.f,
            12.,
            KEY_Y,
            336.,
            63.,
            text,
            true,
            self.pressed == hit,
            0.,
            |_, _, _, _, _| {},
        );
    }
    fn row(
        &self,
        c: &mut Canvas,
        y: f32,
        h: f32,
        hit: Hit,
        name: &str,
        detail: &str,
        icon: Option<&str>,
    ) {
        st::tile(
            c,
            12.,
            y,
            336.,
            h,
            if self.pressed == hit {
                st::CHOSEN
            } else {
                st::TILE
            },
        );
        let mut x = 36.;
        if let Some(mark) = icon {
            fp::icon(c, mark, x, y + h / 2. - 12., 24., st::INK);
            x += 36.
        }
        st::words(c, &self.f, name, x, y + h / 2. - 21., 299. - x, st::INK);
        st::words(c, &self.f, detail, x, y + h / 2. + 1., 299. - x, SOFT);
        fp::icon(c, "chevron-right", 306., y + h / 2. - 8., 16., SOFT);
    }
    fn intro(&self, c: &mut Canvas, locked: bool) {
        let f = &self.f;
        st::tile(c, 20., 177., 320., 175., st::TILE);
        fp::icon(
            c,
            if locked { "lock" } else { "clock" },
            149.,
            211.,
            62.,
            st::INK,
        );
        st::name(
            c,
            f,
            if locked {
                "Private history"
            } else {
                "No checkpoints yet"
            },
            294.,
        );
        for (i, (icon, label)) in [
            ("clock", "Six encrypted checkpoints"),
            ("grid", "Notes, Home and preferences"),
            ("check", "Review changes before restoring"),
        ]
        .iter()
        .enumerate()
        {
            let y = 401. + i as f32 * 62.;
            fp::icon(c, icon, 37., y, 22., st::INK);
            st::words(c, f, label, 76., y + 1., 255., st::INK);
        }
        if locked {
            self.key(
                c,
                Hit::Unlock,
                if self.passcode {
                    "Unlock"
                } else {
                    "Set a passcode"
                },
            )
        } else {
            self.key(c, Hit::Save, "Save checkpoint")
        }
    }
    fn timeline(&self, c: &mut Canvas) {
        let f = &self.f;
        let p = &self.past[self.index];
        let (d, t) = date(p.s.date);
        let last = self.past.len() - 1;
        st::round_key(c, 304., 38., self.pressed == Hit::Save);
        fp::icon(c, "plus", 316., 50., 20., st::INK);
        let shift = if reduced() {
            0.
        } else {
            (self.rail.value * std::f32::consts::PI).sin().abs() * 5.
        };
        for depth in (0..=self.index.min(3)).rev() {
            let w = 320. / (1. + depth as f32 * 0.125);
            let y = 174. - (320. - w) * 0.25 + shift;
            st::tile(c, 179. - w / 2., y - 1., w + 2., 157., st::GROUND);
            st::tile(
                c,
                180. - w / 2.,
                y,
                w,
                155.,
                if depth == 0 { st::TILE } else { 0xffdedede },
            );
        }
        let undo = p.slot == wire::UNDO;
        let kind = if undo { "Recovery point" } else { "Checkpoint" };
        st::words_centred(
            c,
            f,
            &format!("{kind}  ·  {} of {}", self.index + 1, last + 1),
            180.,
            196. + shift,
            SOFT,
        );
        let big = Style {
            size: 36.,
            line: 44.,
            ..fp::t().title
        };
        f.label_mid(c, big, &d, 15., 345., 225. + shift, st::INK);
        st::words_centred(c, f, &format!("{t} UTC"), 180., 279. + shift, SOFT);
        for (x, mark, on) in [
            (29., "chevron-left", self.index > 0),
            (311., "chevron-right", self.index < last),
        ] {
            fp::icon(c, mark, x, 376., 20., if on { st::INK } else { 0xffcccccc })
        }
        let n = last.max(1) * 6;
        for i in 0..=n {
            let x = 74. + 212. * i as f32 / n as f32;
            let h = if i % 6 == 0 { 26. } else { 12. };
            c.round_rect(
                st::rect(x - 1., 386. - h / 2., 2., h),
                2.,
                if h > 15. { SOFT } else { 0xffd3d3d3 },
            );
        }
        let at = if last == 0 {
            180.
        } else {
            74. + 212. * self.rail.value / last as f32
        };
        let (r, h) = if self.pressed == Hit::Scrub {
            (5., 27.)
        } else {
            (3., 21.)
        };
        c.round_rect(st::rect(at - r, 386. - h, 2. * r, 2. * h), r * 2., st::INK);
        let n = p.book.notes.len();
        self.row(
            c,
            440.,
            86.,
            Hit::Notes,
            "Notes",
            &format!(
                "{n} {} · Select one or all",
                if n == 1 { "note" } else { "notes" }
            ),
            Some("edit"),
        );
        self.row(
            c,
            530.,
            86.,
            Hit::Versions,
            "App versions",
            &format!("{} eligible", p.s.apps.len()),
            Some("grid"),
        );
        self.key(
            c,
            Hit::Full,
            if undo {
                "Review undo"
            } else {
                "Review full checkpoint"
            },
        );
    }
    fn preview_draw(&self, c: &mut Canvas) {
        let f = &self.f;
        let plan = self.plan.as_ref().unwrap();
        let (d, t) = date(self.past[self.index].s.date);
        let count = plan.count;
        st::tile(c, 12., TOP, 336., 62., st::TILE);
        st::words_centred(c, f, &format!("{d}  ·  {t} UTC"), 180., TOP + 21., st::INK);
        for (i, (line, head)) in plan.lines.iter().enumerate() {
            let y = 229. + 24. * i as f32 - self.scroll.value;
            if y < 209. {
                continue;
            }
            if y > 605. {
                break;
            }
            f.label(
                c,
                if *head { fp::t().title } else { fp::t().label },
                line,
                33.,
                y,
                if *head { st::INK } else { 0xff494949 },
            );
        }
        if self.max() > 0. {
            let h = 385. * 385. / (385. + self.max());
            c.round_rect(
                st::rect(
                    345.,
                    225. + (385. - h) * self.scroll.value / self.max(),
                    2.,
                    h,
                ),
                2.,
                0xffb3b3b3,
            )
        }
        if count == 0 {
            st::name(c, f, "Nothing would change", 356.);
            return;
        }
        if self.page != Page::Confirm {
            self.key(c, Hit::Continue, "Continue");
            return;
        }
        let at = self.sheet.value.clamp(0., 1.);
        // UIKit on iPhone, centered recovery confirmation. The outside edge
        // settles from 106% to rest, the backing darkens by 20%.
        let dim = 1. - 0.2 * at;
        for v in c.px.iter_mut() {
            *v = 0xff000000 | (((*v & 255) as f32 * dim) as u32) * 0x10101;
        }
        let grow = 10. * (1. - at);
        let y = 291. - grow * 0.7;
        c.round_rect(
            st::rect(20. - grow, y, 320. + 2. * grow, 233. + 1.4 * grow),
            58.,
            st::GROUND,
        );
        let scope = plan.scope.label();
        f.label(
            c,
            fp::t().title,
            &format!("Restore {scope}?"),
            46.,
            y + 24.,
            st::INK,
        );
        let n = if count == 1 {
            "1 change".into()
        } else {
            format!("{count} changes")
        };
        st::words(c, f, &format!("{n}  ·  {d}"), 46., y + 54., 270., SOFT);
        st::words(
            c,
            f,
            "Your current state will be saved",
            46.,
            y + 90.,
            270.,
            SOFT,
        );
        st::words(
            c,
            f,
            "as a recovery point first.",
            46.,
            y + 111.,
            270.,
            SOFT,
        );
        st::key(
            c,
            f,
            35.,
            445. + grow * 0.5,
            141.,
            63.,
            "Cancel",
            false,
            self.pressed == Hit::Cancel,
            0.,
            |_, _, _, _, _| {},
        );
        st::key(
            c,
            f,
            184.,
            445. + grow * 0.5,
            141.,
            63.,
            "Restore",
            true,
            self.pressed == Hit::Confirm,
            0.,
            |_, _, _, _, _| {},
        );
    }
    pub fn draw(&self, c: &mut Canvas) {
        let f = &self.f;
        st::page(c);
        let title = match self.page {
            Page::Notes => "Notes",
            Page::Versions => "App versions",
            Page::Preview | Page::Confirm => "Review changes",
            _ => "Time Machine",
        };
        studio::name(c, f, title, false);
        studio::back(c, self.pressed == Hit::Back, 0.);
        let mut help = "";
        match self.page {
            Page::Locked => self.intro(c, true),
            Page::Timeline if self.past.is_empty() => self.intro(c, false),
            Page::Timeline => {
                self.timeline(c);
                help = "Includes Notes, Home and preferences"
            }
            Page::Versions | Page::Notes => {
                for (i, (_, name, detail)) in self.rows.iter().enumerate() {
                    let y = TOP + i as f32 * STEP - self.scroll.value;
                    if y < 78. {
                        continue;
                    }
                    if y > 622. {
                        break;
                    }
                    self.row(c, y, 68., Hit::Row(i), name, detail, None);
                }
                c.fill(st::rect(0., 0., 360., TOP), st::GROUND);
                studio::name(c, f, title, false);
                studio::back(c, self.pressed == Hit::Back, 0.);
                c.fill(st::rect(0., 622., 360., 178.), st::GROUND);
                if self.rows.is_empty() {
                    st::words_centred(
                        c,
                        f,
                        if self.page == Page::Notes {
                            "No saved notes"
                        } else {
                            "No eligible app versions"
                        },
                        180.,
                        330.,
                        SOFT,
                    )
                }
                if self.page == Page::Notes {
                    self.key(c, Hit::All, "Review all Notes")
                } else {
                    help = "Only small, compatible installed apps"
                }
            }
            Page::Preview | Page::Confirm => self.preview_draw(c),
        }
        if self.page != Page::Confirm {
            let text = if self.message.is_empty() {
                help
            } else {
                &self.message
            };
            if !text.is_empty() {
                st::words_centred(c, f, &f.fit(fp::t().label, text, 324.), 180., 637., SOFT);
            }
        }
        fp::home_indicator(c);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn point(slot: usize, text: &str) -> Point {
        Point {
            slot,
            id: "id".into(),
            book: diff::Book {
                revision: 3,
                notes: vec![
                    (1, 1741147200, text.into()),
                    (2, 1740947200, "Radio".into()),
                ],
            },
            s: Snapshot {
                seq: slot as u64,
                date: 1741147200 + slot as i64 * 4842,
                ..Default::default()
            },
        }
    }
    fn shot(h: &History, name: &str) {
        let mut c = Canvas::new(violet::W, violet::H);
        h.draw(&mut c);
        if let Ok(dir) = std::env::var("VIOLET_HISTORY_SHOTS") {
            let mut bytes = format!("P6\n{} {}\n255\n", c.w, c.h).into_bytes();
            for pixel in c.px.iter() {
                bytes.extend_from_slice(&pixel.to_be_bytes()[1..])
            }
            fs::write(format!("{dir}/{name}.ppm"), bytes).unwrap();
        }
    }
    fn tap(h: &mut History, x: i32, y: i32) {
        assert!(!h.touch(TOUCH_DOWN, x * 2, y * 2, 1_000_000));
        assert!(!h.touch(TOUCH_UP, x * 2, y * 2, 1_050_000));
    }
    #[test]
    fn select_review_cancel_and_forget() {
        let _held = fp::look::hold_worn();
        let prior = fp::look().settings.clone();
        {
            fp::look::wear(fp::look::settings_from(&[
                ("form", "studio"),
                ("icons", "line"),
                ("reduce", "on"),
                ("haptics", "off"),
            ]));
        }
        let mut h = History::new();
        shot(&h, "locked");
        h.page = Page::Timeline;
        h.live = Some(point(wire::LIVE, "Water\nBring the red canister."));
        shot(&h, "empty");
        h.past = (0..4)
            .map(|i| {
                point(
                    i,
                    "Water\nPump behind the school works again. Bring the blue canister.",
                )
            })
            .collect();
        tap(&mut h, 286, 386);
        assert_eq!(h.index, 3);
        shot(&h, "browse");
        tap(&mut h, 90, 480);
        assert_eq!(h.page, Page::Notes);
        shot(&h, "notes");
        tap(&mut h, 120, 180);
        assert_eq!(h.page, Page::Preview);
        let p = h.plan.as_ref().unwrap();
        assert_eq!(p.count, 1);
        let (rev, data): (u64, Vec<diff::Note>) =
            serde_json::from_slice(p.notes.as_ref().unwrap()).unwrap();
        assert_eq!(rev, 4);
        assert_eq!(data[1], h.live.as_ref().unwrap().book.notes[1]);
        assert!(data[0].2.contains("blue"));
        shot(&h, "review");
        tap(&mut h, 160, 709);
        assert_eq!(h.page, Page::Confirm);
        assert!(!h.sheet.moving());
        shot(&h, "confirm");
        tap(&mut h, 75, 475);
        fp::look::wear(prior);
        assert_eq!(h.page, Page::Preview);
        h.blur();
        assert!(h.past.is_empty() && h.live.is_none() && h.plan.is_none() && h.rows.is_empty());
    }
    #[test]
    fn drag_interrupts_snap_and_incompatible_versions_block_full() {
        let mut h = History::new();
        h.page = Page::Timeline;
        h.past = (0..5).map(|i| point(i, "draft")).collect();
        let mut live = point(wire::LIVE, "new");
        live.s.apps.push(("example".into(), vec![1; 32]));
        h.live = Some(live);
        assert!(h.preview(Scope::Full).is_err());
        h.snap(4., 0.);
        h.touch(TOUCH_DOWN, 360, 774, 2_000_000);
        assert_eq!(h.index, 2);
        h.touch(TOUCH_MOVE, 148, 774, 2_100_000);
        h.touch(TOUCH_UP, 148, 774, 2_110_000);
        assert_eq!(h.index, 0);
        assert!(h.rail.target.abs() < 0.01);
        assert_eq!(h.hit(120., 776.), Hit::None);
    }
}
