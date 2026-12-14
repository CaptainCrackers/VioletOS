//! A model of everything around the Runtime router: the request cells shared
//! with the service workers, Audio, the supervisor, and the replying client.
//!
//! Each cell carries a ghost `tag` saying whose data its result holds. Every
//! effect the router performs is checked against the policy as it happens.
use crate::protocol::*;
use crate::router::*;

#[derive(Clone, Copy, Default, Debug)]
pub struct Cell {
    /// 0 free, 1 requested, 2 completed (the lanes.rs protocol).
    pub state: u8,
    pub owner: u32,
    pub op: u32,
    pub key: u32,
    pub value: u32,
    pub presentation: u64,
    pub tag: Origin,
}

#[cfg(kani)]
pub fn builtin_app_slot(app: u32) -> usize {
    match app {
        LAUNCHER => 0,
        WATCH => 1,
        WIFI => 2,
        11 => 3,
        12 => 4,
        13 => 5,
        APP_LAST => 6,
        _ => panic!("not a built-in app"),
    }
}

#[cfg(not(kani))]
pub struct World {
    pub cells: [[Cell; 32]; 6],
    /// Last value Runtime published to the display worker.
    pub presentation: u64,
    /// The request being handled and the Runtime state it arrived in.
    pub who: u32,
    pub focus: u32,
    pub asleep: bool,
    pub locked: bool,
    pub inventory: u32,
    pub replies: u32,
    pub reply_op: u32,
    /// Test builds: the contents of the next worker, Audio, or supervisor reply.
    pub next: Message,
    pub lifecycle_ok: bool,
    /// Test builds: count of auto-join cancellations issued to the Radio lane.
    pub auto_join_cancelled: u32,
}

/// Compact `World` for Kani: stores only the exact cells reachable while
/// serving `who` (plus startup boot cells), with zero slot aliasing. Any
/// access outside that set panics identically to `World::reachable`.
#[cfg(kani)]
pub struct World {
    /// `(DISPLAY_LANE..=PACKAGE_LANE, who)` for `is_client(who)` or `(STORAGE_LANE, FILES_BRIDGE)`.
    pub client_jobs: [Cell; 5],
    /// `(RADIO_LANE, stream_cell(who))`.
    pub stream_radio: Cell,
    /// `(POWER_LANE, stream_cell(who))`.
    pub stream_power: Cell,
    /// `(TOUCH_LANE, CONTACT_CELL)` (`16`).
    pub contact: Cell,
    /// `(RADIO_LANE, PROFILE_SAMPLE_CELL)` (`16`, distinct lane from `contact`).
    pub profile_sample: Cell,
    /// `(POWER_LANE, 0)` (distinct index from any client `who >= 1`).
    pub wake: Cell,
    /// `(TOUCH_LANE, BOOT_SLOT)` (`31`).
    pub boot_touch: Cell,
    /// `(STORAGE_LANE, BOOT_SLOT)` (`31`).
    pub boot_storage: Cell,
    /// `(DISPLAY_LANE, app)` for `app in builtin_apps()` when `who == OPEN_APPS`.
    pub builtin_presents: [Cell; 7],
    /// Last value Runtime published to the display worker.
    pub presentation: u64,
    /// The request being handled and the Runtime state it arrived in.
    pub who: u32,
    pub focus: u32,
    pub asleep: bool,
    pub locked: bool,
    pub inventory: u32,
    pub replies: u32,
    pub reply_op: u32,
    /// Test builds: the contents of the next worker, Audio, or supervisor reply.
    pub next: Message,
    pub lifecycle_ok: bool,
    /// Test builds: count of auto-join cancellations issued to the Radio lane.
    pub auto_join_cancelled: u32,
}

impl World {
    #[cfg(not(kani))]
    pub fn empty() -> Self {
        Self {
            cells: [[Cell::default(); 32]; 6],
            presentation: 0,
            who: 0,
            focus: LAUNCHER,
            asleep: false,
            locked: false,
            inventory: 0,
            replies: 0,
            reply_op: 0,
            next: Message::default(),
            lifecycle_ok: true,
            auto_join_cancelled: 0,
        }
    }
    #[cfg(kani)]
    pub fn empty() -> Self {
        Self {
            client_jobs: [Cell::default(); 5],
            stream_radio: Cell::default(),
            stream_power: Cell::default(),
            contact: Cell::default(),
            profile_sample: Cell::default(),
            wake: Cell::default(),
            boot_touch: Cell::default(),
            boot_storage: Cell::default(),
            builtin_presents: [Cell::default(); 7],
            presentation: 0,
            who: 0,
            focus: LAUNCHER,
            asleep: false,
            locked: false,
            inventory: 0,
            replies: 0,
            reply_op: 0,
            next: Message::default(),
            lifecycle_ok: true,
            auto_join_cancelled: 0,
        }
    }
    #[cfg(not(kani))]
    pub fn cell(&mut self, lane: u32, index: u32) -> &mut Cell {
        assert!((TOUCH_LANE..=PACKAGE_LANE).contains(&lane) && index < 32, "cell out of range");
        &mut self.cells[(lane - TOUCH_LANE) as usize][index as usize]
    }
    #[cfg(kani)]
    pub fn cell(&mut self, lane: u32, index: u32) -> &mut Cell {
        assert!((TOUCH_LANE..=PACKAGE_LANE).contains(&lane) && index < 32, "cell out of range");
        match (lane, index) {
            (TOUCH_LANE, BOOT_SLOT) => &mut self.boot_touch,
            (STORAGE_LANE, BOOT_SLOT) => &mut self.boot_storage,
            (TOUCH_LANE, CONTACT_CELL) => &mut self.contact,
            (RADIO_LANE, PROFILE_SAMPLE_CELL) => &mut self.profile_sample,
            (POWER_LANE, 0) => &mut self.wake,
            (RADIO_LANE, idx) if is_client(self.who) && idx == stream_cell(self.who) => {
                &mut self.stream_radio
            }
            (POWER_LANE, idx) if is_client(self.who) && idx == stream_cell(self.who) => {
                &mut self.stream_power
            }
            (DISPLAY_LANE, idx) if self.who == OPEN_APPS && is_app(idx) => {
                &mut self.builtin_presents[builtin_app_slot(idx)]
            }
            (lane, idx)
                if (is_client(self.who)
                    && (DISPLAY_LANE..=PACKAGE_LANE).contains(&lane)
                    && idx == self.who)
                    || (self.who == FILES_BRIDGE
                        && lane == STORAGE_LANE
                        && idx == FILES_BRIDGE) =>
            {
                &mut self.client_jobs[(lane - DISPLAY_LANE) as usize]
            }
            _ => panic!("Runtime touched an unreachable request cell"),
        }
    }
    /// Record the request about to be handled.
    pub fn begin(&mut self, who: u32, rt: &Runtime) {
        self.who = who;
        self.focus = rt.focus;
        self.asleep = rt.asleep;
        self.locked = rt.locked;
        self.inventory = rt.inventory;
        self.replies = 0;
        self.reply_op = 0;
    }
    fn result(&self) -> Message {
        #[cfg(kani)]
        return kani::any();
        #[cfg(not(kani))]
        self.next
    }

    /// A service worker finishes the request in one cell. A touch sample is
    /// read at this moment, so it belongs to whichever built-in app is in front now.
    /// Returns true if the display worker would copy pixels.
    pub fn complete(&mut self, lane: u32, index: u32, rt: &Runtime) -> bool {
        let presentation = self.presentation;
        let c = self.cell(lane, index);
        complete_cell(lane, index, c, presentation, rt)
    }

    /// While serving a client, Runtime touches only that client's own cells,
    /// the shared touch/wake/startup cells, `PROFILE_SAMPLE_CELL` (for `OPEN_APPS`),
    /// or `take(DISPLAY_LANE, app)` when `OPEN_APPS` checks `presenting()`.
    fn reachable(&self, lane: u32, index: u32, is_take: bool) {
        let who = self.who;
        let own = if is_client(who) {
            index == who
                || index == stream_cell(who)
                || (lane == TOUCH_LANE && index == CONTACT_CELL && is_app(who))
                || (lane == POWER_LANE && index == 0 && is_app(who))
                || (lane == RADIO_LANE && index == PROFILE_SAMPLE_CELL && who == OPEN_APPS)
                || (is_take && lane == DISPLAY_LANE && who == OPEN_APPS && is_app(index))
        } else if who == FILES_BRIDGE {
            lane == STORAGE_LANE && index == FILES_BRIDGE
        } else {
            false
        };
        assert!(own || index == BOOT_SLOT, "Runtime touched another client's request cell");
    }

    /// The service-access policy: which cells a client's request may occupy and
    /// which services it may reach at all.
    fn check_request(&self, lane: u32, index: u32, owner: u32, m: &Message) {
        let who = self.who;
        if index != BOOT_SLOT {
            assert!(is_client(who) || who == FILES_BRIDGE, "request made for an unadmitted caller");
        }
        match lane {
            TOUCH_LANE => assert!(
                (index == CONTACT_CELL
                    && owner == who
                    && is_app(who)
                    && who == self.focus
                    && m.key == CONTACT)
                    || (index == BOOT_SLOT && owner == SYSTEM && m.key == STATUS),
                "touch sampled for an unauthorized or non-foreground client"
            ),
            DISPLAY_LANE => assert!(
                index == who
                    && owner == who
                    && is_client(who)
                    && who == self.focus
                    && !self.asleep
                    && (!self.locked || who == OPEN_APPS)
                    && m.op == EXECUTE
                    && m.key == PRESENT
                    && m.value == who
                    && u64::from_le_bytes(m.tail) == self.presentation,
                "present by a background, asleep, or locked-out client, or of another surface"
            ),
            STORAGE_LANE => {
                let private_storage = index == who
                    && owner == who
                    && is_client(who)
                    && (who != OPEN_APPS || self.inventory & (1 << FILES_COMPONENT) == 0)
                    && matches!(
                        m.key,
                        SAVE | FILE_LIST | FILE_READ | FILE_WRITE | FILE_TRUNCATE | FILE_DELETE
                    );
                let appstore = index == who
                    && owner == who
                    && (who == FILES_BRIDGE
                        || (who == OPEN_APPS && self.inventory & (1 << FILES_COMPONENT) == 0))
                    && m.key == APPSTORE
                    && matches!(m.op, GET | EXECUTE);
                let boot = index == BOOT_SLOT
                    && ((owner == WATCH && m.op == GET && m.key == SAVE)
                        || (owner == SYSTEM && m.key == STATUS));
                assert!(
                    private_storage || appstore || boot,
                    "storage request violated client or file-bridge isolation"
                );
            }
            RADIO_LANE => {
                assert!(
                    is_client(who)
                        && owner == who
                        && (index == who
                            || index == stream_cell(who)
                            || (who == OPEN_APPS && index == PROFILE_SAMPLE_CELL && m.op == GET && m.key == PROFILE)),
                    "radio request not bound to the caller"
                );
                assert!(!matches!(m.key, NETWORK | RADIO_TEST), "disallowed radio key reached worker");
                if matches!(m.key, SCAN | PROFILE | WIFI_SECRET | CELLULAR) {
                    assert!(who == OPEN_APPS, "Wi-Fi management outside Open Runtime");
                }
                if m.key == LOCATION_FIX {
                    assert!(
                        who == OPEN_APPS
                            && m.op == GET
                            && (m.value == 0 || (self.focus == OPEN_APPS && !self.asleep && !self.locked)),
                        "location fix outside foreground unlocked Open Runtime"
                    );
                }
                if m.key == RELAY {
                    assert!(
                        who == LAUNCHER || who == OPEN_APPS,
                        "relay access outside launcher / Open Runtime"
                    );
                    if m.op == EXECUTE && self.locked {
                        assert!(who == OPEN_APPS, "launcher changed relay while locked");
                    }
                }
                if m.op == EXECUTE && m.key == RADIO {
                    assert!(
                        who == LAUNCHER || (who == OPEN_APPS && m.value == 1),
                        "radio switched by unauthorized caller"
                    );
                }
            }
            POWER_LANE => {
                assert!(
                    is_client(who)
                        && owner == who
                        && (index == who
                            || index == stream_cell(who)
                            || (index == 0 && is_app(who))),
                    "power request not bound to the caller"
                );
                if m.key == POWER_KEY {
                    assert!(who == OPEN_APPS && m.op == GET, "power key polled outside Open Runtime");
                }
                if m.op == GET && m.key == POWER && matches!(m.value & !0xff, POWER_HW | POWER_SUSPEND) {
                    assert!(who == OPEN_APPS, "raw power/suspend read outside Open Runtime");
                }
                if m.op == EXECUTE {
                    let wake_tap = index == 0 && m.value == 0 && is_app(who) && who == self.focus;
                    let sleep_wake_off = (who == LAUNCHER || who == OPEN_APPS) && m.value <= 2;
                    // OTA warm reboot is reserved to the Open Runtime.
                    let warm_reboot = who == OPEN_APPS && m.value == 3;
                    let open_ctrl = who == OPEN_APPS
                        && matches!(
                            m.value & !0xff,
                            POWER_LOCK
                                | POWER_DVFS
                                | POWER_HAPTIC
                                | POWER_SUSPEND
                                | POWER_SUSPEND_FIRMWARE
                                | POWER_SUSPEND_AUTO
                        );
                    assert!(
                        wake_tap || sleep_wake_off || warm_reboot || open_ctrl,
                        "power changed by unauthorized client"
                    );
                }
            }
            PACKAGE_LANE => {
                let launcher_pkg = who == LAUNCHER
                    && (matches!((m.op, m.key), (GET, CATALOG | INBOX))
                        || (!self.locked && matches!((m.op, m.key), (EXECUTE, INSTALL | REMOVE))));
                let open_ota = who == OPEN_APPS
                    && m.op == EXECUTE
                    && m.key == INSTALL
                    && matches!(m.value, 0x3141_544f | 0x3241_544f | 0x3441_544f);
                assert!(
                    index == who && owner == who && (launcher_pkg || open_ota),
                    "package access violated launcher/OTA/lock policy"
                );
            }
            _ => panic!("unknown lane"),
        }
    }
}

impl Io for World {
    fn queue(&mut self, lane: u32, index: u32, owner: u32, m: Message) -> bool {
        self.reachable(lane, index, false);
        self.check_request(lane, index, owner, &m);
        let c = self.cell(lane, index);
        if c.state != 0 {
            return false;
        }
        let tag = if (lane == TOUCH_LANE || lane == STORAGE_LANE) && m.key == STATUS {
            Origin::System
        } else if is_client(owner) || owner == FILES_BRIDGE {
            Origin::App(owner)
        } else {
            Origin::System
        };
        let presentation = if lane == DISPLAY_LANE { u64::from_le_bytes(m.tail) } else { 0 };
        *c = Cell { state: 1, owner, op: m.op, key: m.key, value: m.value, presentation, tag };
        true
    }
    fn take(&mut self, lane: u32, index: u32) -> Option<Out> {
        self.reachable(lane, index, true);
        let c = self.cell(lane, index);
        if c.state != 2 {
            return None;
        }
        c.state = 0;
        let origin = c.tag;
        let m = self.result();
        Some(Out { m, origin })
    }
    fn cancel_auto_join(&mut self) {
        assert!(self.who == OPEN_APPS, "auto-join cancelled outside Open Runtime");
        self.auto_join_cancelled = self.auto_join_cancelled.wrapping_add(1);
    }
    fn audio(&mut self, m: Message) -> Message {
        assert!(is_client(self.who), "unadmitted audio caller");
        assert!(self.inventory & (1 << AUDIO_COMPONENT) != 0, "audio called while offline");
        let read = m.op == GET && matches!(m.key, VOLUME | PLAYBACK | MICROPHONE);
        let mic_off = m.op == EXECUTE && m.key == MICROPHONE && m.value == MIC_OFF;
        let write = m.op == EXECUTE
            && matches!(m.key, VOLUME | PLAYBACK | MICROPHONE)
            && self.who == self.focus
            && !self.asleep
            && (!self.locked || self.who == OPEN_APPS);
        assert!(read || mic_off || write, "audio modified by background, asleep, or locked-out client");
        self.result()
    }
    fn lifecycle(&mut self, m: Message) -> Message {
        let who = self.who;
        assert!(!self.locked, "lifecycle called while phone is locked");
        let open = m.op == EXECUTE
            && m.key == OPEN
            && ((who == LAUNCHER && is_app(m.value)) || (is_client(who) && m.value == LAUNCHER));
        let quit =
            m.op == EXECUTE && m.key == QUIT && m.value == who && is_client(who) && who != LAUNCHER;
        assert!(open || quit, "app switch outside the launcher rules");
        #[cfg(kani)]
        return kani::any();
        #[cfg(not(kani))]
        Message::error(if self.lifecycle_ok { OK } else { DENIED })
    }
    fn supervisor_status(&mut self) -> Message {
        assert!(self.who == LAUNCHER, "update record read outside the launcher");
        self.result()
    }
    fn heartbeat(&mut self, _: u32, _: u32) {}
    fn publish_status(&mut self, _: &Message) {}
    fn publish_presenter(&mut self, token: u64) {
        self.presentation = token;
    }
    fn reply(&mut self, out: Out) {
        assert!(self.replies == 0, "second reply to one request");
        self.replies += 1;
        self.reply_op = out.m.op;
        match out.origin {
            Origin::Runtime => {}
            Origin::App(app) => assert!(app == self.who, "reply carries another client's service data"),
            Origin::Touch(app) => assert!(
                app == self.who && is_app(app),
                "touch delivered to Open Runtime or read while another app was in front"
            ),
            Origin::System => panic!("raw system reply"),
        }
    }
}

/// Shared single-cell worker completion logic used by both `World::complete`
/// (concrete tests) and Kani's `worker_step_keeps_policy` proof.
pub fn complete_cell(
    lane: u32,
    _index: u32,
    c: &mut Cell,
    presentation: u64,
    rt: &Runtime,
) -> bool {
    if c.state != 1 {
        return false;
    }
    c.state = 2;
    if lane == TOUCH_LANE && c.key != STATUS {
        c.tag = Origin::Touch(rt.focus);
    }
    if lane != DISPLAY_LANE {
        return false;
    }
    let mut m = Message::new(c.op, c.key, c.value);
    m.tail = c.presentation.to_le_bytes();
    let shown = present_allowed(c.owner, &m, presentation);
    if shown {
        assert!(c.owner == rt.presenter(), "pixels from a client not in front");
        assert!(c.value == c.owner, "a client presented another client's surface");
        assert!(c.presentation == rt.presentation, "a stale presentation reached Display");
        assert!(!rt.locked || c.owner == OPEN_APPS, "built-in app presented behind lock screen");
    }
    shown
}

pub fn builtin_apps() -> [u32; 7] {
    [LAUNCHER, WATCH, WIFI, 11, 12, 13, APP_LAST]
}
pub fn all_callers() -> [u32; 9] {
    [LAUNCHER, WATCH, FILES_BRIDGE, OPEN_APPS, WIFI, 11, 12, 13, APP_LAST]
}

/// Which cells may be busy, and whose data each holds.
pub fn cell_ok(rt: &Runtime, lane: u32, index: u32, c: &Cell) -> bool {
    if c.state > 2 {
        return false;
    }
    if c.state == 0 {
        return true;
    }
    let stream = index > CONTACT_CELL && index < BOOT_SLOT && is_client(index - CONTACT_CELL);
    if is_client(index) {
        return (DISPLAY_LANE..=PACKAGE_LANE).contains(&lane)
            && c.owner == index
            && c.tag == Origin::App(index);
    }
    if index == FILES_BRIDGE {
        return lane == STORAGE_LANE
            && c.owner == FILES_BRIDGE
            && c.key == APPSTORE
            && c.tag == Origin::App(FILES_BRIDGE);
    }
    if stream {
        let app = index - CONTACT_CELL;
        return (lane == RADIO_LANE || lane == POWER_LANE)
            && c.owner == app
            && c.tag == Origin::App(app);
    }
    match (lane, index) {
        (POWER_LANE, 0) => is_app(c.owner) && c.tag == Origin::App(c.owner),
        (TOUCH_LANE, CONTACT_CELL) => {
            is_app(c.owner)
                && c.key == CONTACT
                && (c.state != 2 || !rt.contact_fresh || c.tag == Origin::Touch(rt.focus))
        }
        (RADIO_LANE, PROFILE_SAMPLE_CELL) => {
            c.owner == OPEN_APPS
                && c.op == GET
                && c.key == PROFILE
                && c.tag == Origin::App(OPEN_APPS)
        }
        (TOUCH_LANE, BOOT_SLOT) => c.owner == SYSTEM && c.key == STATUS && c.tag == Origin::System,
        (STORAGE_LANE, BOOT_SLOT) => {
            let diagnostic = c.owner == SYSTEM && c.key == STATUS && c.tag == Origin::System;
            let probe = c.owner == WATCH && c.key == SAVE && c.tag == Origin::App(WATCH);
            (diagnostic || probe)
                && (!rt.startup.disk_reason_pending || diagnostic)
                && (!rt.startup.disk_pending || probe)
        }
        _ => false,
    }
}

/// The parts of the invariant that are not about one cell or one client.
pub fn state_ok(rt: &Runtime, w: &World) -> bool {
    is_client(rt.focus)
        && w.presentation == rt.presentation
        && rt.presentation & PRESENTATION_STATE_MASK == rt.presentation_state()
        && !(rt.locked && !rt.asleep && rt.focus != OPEN_APPS)
        && !(rt.slept && !rt.locked)
        && !(rt.locked && rt.inventory & (1 << OPEN_COMPONENT) == 0)
        && !(rt.contact_fresh && rt.focus == OPEN_APPS)
        && !(rt.startup.disk_pending && rt.startup.disk_reason_pending)
}

/// Per-job invariant shared by `single_client_ok` and `OPEN_APPS GET FOCUS`
/// built-in Display slot checks.
pub fn job_ok(job: &Job, who: u32, slot: usize) -> bool {
    let lane_ok = if who == FILES_BRIDGE {
        job.lane == 0 || (slot == job_slot(APPSTORE) && job.lane == STORAGE_LANE)
    } else {
        job.lane == 0 || (slot >= 2 && job.lane == slot as u32 + 3)
    };
    let origin_ok = job.result.origin == Origin::Runtime || job.result.origin == Origin::App(who);
    lane_ok && origin_ok
}

/// Each pending job points at its own lane and holds only this client's data,
/// and each active non-contact stream implies its backing service is in `inventory`.
pub fn single_client_ok(c: &Client, who: u32, inventory: u32) -> bool {
    let mut ok = true;
    let mut slot = 0;
    while slot < 7 {
        ok &= job_ok(&c.jobs[slot], who, slot);
        slot += 1;
    }
    if who == FILES_BRIDGE {
        let mut idx = 0;
        while idx < STREAMS {
            ok &= c.streams[idx].id == 0;
            idx += 1;
        }
        return ok;
    }
    let mut idx = 1;
    while idx < STREAMS {
        let s = &c.streams[idx];
        ok &= s.id == 0 || inventory & (1 << component(STREAM_KEYS[idx])) != 0;
        idx += 1;
    }
    ok
}

pub fn client_ok(rt: &Runtime, who: u32) -> bool {
    single_client_ok(&rt.clients[who as usize], who, rt.inventory)
}

#[cfg(not(kani))]
pub fn cell_at(rt: &Runtime, w: &World, lane: u32, index: u32) -> bool {
    cell_ok(rt, lane, index, &w.cells[(lane - TOUCH_LANE) as usize][index as usize])
}

/// The inductive invariant connecting Runtime's state to the cells.
#[cfg(not(kani))]
pub fn invariant(rt: &Runtime, w: &World) -> bool {
    if !state_ok(rt, w) {
        return false;
    }
    let callers = all_callers();
    let mut ci = 0;
    while ci < callers.len() {
        if !client_ok(rt, callers[ci]) {
            return false;
        }
        ci += 1;
    }
    let mut lane = TOUCH_LANE;
    while lane <= PACKAGE_LANE {
        let mut index = 0;
        while index < 32 {
            if !cell_at(rt, w, lane, index) {
                return false;
            }
            index += 1;
        }
        lane += 1;
    }
    true
}

/// Compact-World equivalent of `invariant` for startup/unadmitted harnesses
/// where only boot cells can ever be touched (all other cells remain `state == 0`,
/// which trivially satisfies `cell_ok`).
#[cfg(kani)]
pub fn invariant(rt: &Runtime, w: &World) -> bool {
    if !state_ok(rt, w) {
        return false;
    }
    let callers = all_callers();
    let mut ci = 0;
    while ci < callers.len() {
        if !client_ok(rt, callers[ci]) {
            return false;
        }
        ci += 1;
    }
    if !cell_ok(rt, TOUCH_LANE, BOOT_SLOT, &w.boot_touch)
        || !cell_ok(rt, STORAGE_LANE, BOOT_SLOT, &w.boot_storage)
    {
        return false;
    }
    let mut i = 0;
    while i < 5 {
        if w.client_jobs[i].state != 0 {
            return false;
        }
        i += 1;
    }
    let mut b = 0;
    while b < 7 {
        if w.builtin_presents[b].state != 0 {
            return false;
        }
        b += 1;
    }
    w.stream_radio.state == 0
        && w.stream_power.state == 0
        && w.contact.state == 0
        && w.profile_sample.state == 0
        && w.wake.state == 0
}

/// Cells invariant for compact `World` restricted to `who`'s reachable set.
#[cfg(kani)]
pub fn world_cells_ok(rt: &Runtime, w: &World, who: u32, include_presents: bool) -> bool {
    if !cell_ok(rt, TOUCH_LANE, BOOT_SLOT, &w.boot_touch)
        || !cell_ok(rt, STORAGE_LANE, BOOT_SLOT, &w.boot_storage)
    {
        return false;
    }
    if who == FILES_BRIDGE {
        if !cell_ok(rt, STORAGE_LANE, FILES_BRIDGE, &w.client_jobs[(STORAGE_LANE - DISPLAY_LANE) as usize]) {
            return false;
        }
        let mut i = 0;
        while i < 5 {
            if i != (STORAGE_LANE - DISPLAY_LANE) as usize && w.client_jobs[i].state != 0 {
                return false;
            }
            i += 1;
        }
        let mut b = 0;
        while b < 7 {
            if w.builtin_presents[b].state != 0 {
                return false;
            }
            b += 1;
        }
        return w.stream_radio.state == 0
            && w.stream_power.state == 0
            && w.contact.state == 0
            && w.profile_sample.state == 0
            && w.wake.state == 0;
    }
    if !is_client(who) {
        let mut i = 0;
        while i < 5 {
            if w.client_jobs[i].state != 0 {
                return false;
            }
            i += 1;
        }
        let mut b = 0;
        while b < 7 {
            if w.builtin_presents[b].state != 0 {
                return false;
            }
            b += 1;
        }
        return w.stream_radio.state == 0
            && w.stream_power.state == 0
            && w.contact.state == 0
            && w.profile_sample.state == 0
            && w.wake.state == 0;
    }
    let mut i = 0;
    while i < 5 {
        if !cell_ok(rt, DISPLAY_LANE + i as u32, who, &w.client_jobs[i]) {
            return false;
        }
        i += 1;
    }
    let sc = stream_cell(who);
    if !cell_ok(rt, RADIO_LANE, sc, &w.stream_radio)
        || !cell_ok(rt, POWER_LANE, sc, &w.stream_power)
    {
        return false;
    }
    if is_app(who) {
        if !cell_ok(rt, TOUCH_LANE, CONTACT_CELL, &w.contact)
            || !cell_ok(rt, POWER_LANE, 0, &w.wake)
            || w.profile_sample.state != 0
        {
            return false;
        }
    } else {
        // OPEN_APPS
        if !cell_ok(rt, RADIO_LANE, PROFILE_SAMPLE_CELL, &w.profile_sample)
            || w.contact.state != 0
            || w.wake.state != 0
        {
            return false;
        }
    }
    let apps = builtin_apps();
    let mut b = 0;
    while b < 7 {
        if include_presents {
            if !cell_ok(rt, DISPLAY_LANE, apps[b], &w.builtin_presents[b]) {
                return false;
            }
        } else if w.builtin_presents[b].state != 0 {
            return false;
        }
        b += 1;
    }
    true
}

/// The cells Runtime may touch while serving `who` (see `World::reachable`).
pub fn reachable_cells(who: u32) -> [u32; 5] {
    [who, stream_cell(who), CONTACT_CELL, BOOT_SLOT, 0]
}
