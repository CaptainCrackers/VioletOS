//! Runtime routing policy.
//!
//! Everything Runtime decides about which client may reach which service, and
//! which reply goes back to which client, lives here. The code has no direct
//! effects: it talks to the outside world only through `Io`. The Runtime
//! process drives it with the real request cells and IPC (`process.rs`); the
//! host broker tests (`runtime/open/tests/broker_host.rs`) and Kani proofs
//! (`runtime/verify/`) drive the exact same module.
use crate::protocol::*;

// What is refused while the phone is locked (host-tested with the compositor).
#[path = "../system/compositor/gate.rs"]
pub mod gate;
const _: () = assert!(
    gate::EXECUTE == EXECUTE
        && gate::OPEN == OPEN
        && gate::QUIT == QUIT
        && gate::INSTALL == INSTALL
        && gate::REMOVE == REMOVE
        && gate::RELAY == RELAY
        && gate::PRESENT == PRESENT
        && gate::VOLUME == VOLUME
        && gate::PLAYBACK == PLAYBACK
        && gate::MICROPHONE == MICROPHONE
);

pub const LIFECYCLE: u32 = 7;
pub const TOUCH_LANE: u32 = 4;
pub const DISPLAY_LANE: u32 = 5;
pub const STORAGE_LANE: u32 = 6;
pub const RADIO_LANE: u32 = 7;
pub const POWER_LANE: u32 = 8;
pub const PACKAGE_LANE: u32 = 9;

const PRESENTER_MASK: u64 = 0xf;
pub const PRESENTATION_STATE_MASK: u64 = 0x1f;
const PRESENTATION_EXHAUSTED: u64 = u64::MAX & !PRESENTATION_STATE_MASK;
const _: () = assert!(APP_LAST as u64 <= PRESENTER_MASK);

/// Request cell layout within each lane:
/// - `1..=14`: client jobs (built-in apps, `OPEN_APPS = 9`, `FILES_BRIDGE = 3` on Storage)
/// - `16`: `CONTACT_CELL` on Touch lane; `PROFILE_SAMPLE_CELL` on Radio lane (`OPEN_APPS`)
/// - `17..=30`: per-client state streams (`stream_cell(who)`)
/// - `31`: startup diagnostics (`BOOT_SLOT`)
pub const CONTACT_CELL: u32 = 16;
pub const PROFILE_SAMPLE_CELL: u32 = 16;
pub const BOOT_SLOT: u32 = 31;
/// Owner of a request that carries no client's data.
pub const SYSTEM: u32 = 0;

pub fn stream_cell(client: u32) -> u32 {
    16 + client
}

/// Clients that hold full app/runtime identities (built-in apps and the Open Runtime).
pub fn is_client(id: u32) -> bool {
    is_app(id) || id == OPEN_APPS
}

/// Who may send `op` at all: built-in apps, the Open Runtime, and the file bridge.
/// The file bridge asks for Storage's lane (`GET` or `EXECUTE` with `APPSTORE`,
/// checked again in `dispatch`) and polls or forgets that job's ticket; it
/// subscribes to no stream.
pub fn admits(who: u32, op: u32, key: u32) -> bool {
    match who {
        FILES_BRIDGE => matches!(op, POLL | FORGET) || (matches!(op, GET | EXECUTE) && key == APPSTORE),
        _ => is_client(who),
    }
}

/// Where a reply's contents came from. Proof and test builds track it so the
/// model can check every reply; the Runtime image erases it.
#[cfg(any(kani, test))]
#[derive(Clone, Copy, Default, PartialEq, Eq, Debug)]
pub enum Origin {
    /// Computed by Runtime from its own state and the requester's input (or shared Audio state).
    #[default]
    Runtime,
    /// A service reply that holds no app's data (touch or disk diagnostics).
    System,
    /// A service reply to a request made on behalf of this client.
    App(u32),
    /// A touch sample read while this app was in the foreground.
    Touch(u32),
}
#[cfg(not(any(kani, test)))]
#[derive(Clone, Copy, Default)]
pub struct Origin;

#[derive(Clone, Copy, Default)]
pub struct Out {
    pub m: Message,
    pub origin: Origin,
}
impl Out {
    pub fn local(m: Message) -> Self {
        Self { m, origin: Origin::default() }
    }
    /// A worker result in the Runtime image, where origins are erased.
    #[cfg(not(any(kani, test)))]
    pub fn unlabelled(m: Message) -> Self {
        Self::local(m)
    }
    /// Contents of a system-only reply. Proofs check that it is one.
    fn system(self) -> Message {
        #[cfg(any(kani, test))]
        assert!(self.origin == Origin::System, "app data used as system status");
        self.m
    }
    /// The one deliberate cross-app flow: every app's STATUS shows whether
    /// the stopwatch checkpoint could be read at startup (DISK READY).
    fn stopwatch_checkpoint_loaded(self) -> bool {
        #[cfg(any(kani, test))]
        assert!(self.origin == Origin::App(WATCH), "unexpected disk probe source");
        self.m.op == OK
    }
}

pub trait Io {
    /// Publish a request in cell `index` of `lane`. False if the cell is busy.
    fn queue(&mut self, lane: u32, index: u32, owner: u32, m: Message) -> bool;
    /// Collect a completed cell, freeing it.
    fn take(&mut self, lane: u32, index: u32) -> Option<Out>;
    /// Cancel a pending cooperative auto-join continuation on the Radio lane (`OPEN_APPS` only).
    fn cancel_auto_join(&mut self);
    /// Direct call to the Audio service (or its published read snapshot for `GET`).
    fn audio(&mut self, m: Message) -> Message;
    /// Ask the supervisor to open or quit an app.
    fn lifecycle(&mut self, m: Message) -> Message;
    /// Read the supervisor's update record (launcher only).
    fn supervisor_status(&mut self) -> Message;
    fn heartbeat(&mut self, who: u32, focus: u32);
    fn publish_status(&mut self, status: &Message);
    /// Publish the display worker's current presentation token.
    fn publish_presenter(&mut self, token: u64);
    fn reply(&mut self, out: Out);
}

pub const STREAMS: usize = 6;
pub const STREAM_KEYS: [u32; STREAMS] = [CONTACT, RADIO, POWER, VOLUME, PLAYBACK, MICROPHONE];

#[derive(Default, Clone, Copy)]
pub struct Stream {
    pub id: u32,
    pub last: Option<(u32, u32)>,
}
#[derive(Default, Clone, Copy)]
pub struct Client {
    pub serial: u32,
    pub jobs: [Job; 7],
    pub streams: [Stream; STREAMS],
}
#[derive(Default, Clone, Copy)]
pub struct Job {
    pub ticket: u32,
    pub lane: u32,
    pub result: Out,
}

#[cfg(any(kani, test))]
const EMPTY_ORIGIN: Origin = Origin::Runtime;
#[cfg(not(any(kani, test)))]
const EMPTY_ORIGIN: Origin = Origin;

const EMPTY_MESSAGE: Message =
    Message { op: 0, key: 0, value: 0, arg: 0, data: [0; 32], tail: [0; 8] };
const EMPTY_OUT: Out = Out { m: EMPTY_MESSAGE, origin: EMPTY_ORIGIN };
const EMPTY_JOB: Job = Job { ticket: 0, lane: 0, result: EMPTY_OUT };
const EMPTY_STREAM: Stream = Stream { id: 0, last: None };
const EMPTY_CLIENT: Client =
    Client { serial: 0, jobs: [EMPTY_JOB; 7], streams: [EMPTY_STREAM; STREAMS] };

pub fn service(key: u32) -> u32 {
    match key {
        SAVE | FILE_LIST..=FILE_DELETE | APPSTORE => STORAGE_LANE,
        PRESENT => DISPLAY_LANE,
        SCAN | NETWORK | PROFILE | RADIO | RADIO_TEST | RELAY | WIFI_SECRET | LOCATION_FIX | CELLULAR => RADIO_LANE,
        POWER | POWER_KEY => POWER_LANE,
        CATALOG | INBOX | INSTALL | REMOVE => PACKAGE_LANE,
        _ => 0,
    }
}
pub fn job_slot(key: u32) -> usize {
    service(key).saturating_sub(3) as usize
}
/// The component whose inventory bit gates a key.
pub fn component(key: u32) -> u32 {
    match key {
        RADIO | NETWORK | PROFILE | RADIO_TEST | SCAN | RELAY | WIFI_SECRET | LOCATION_FIX | CELLULAR => RADIO_LANE,
        POWER | POWER_KEY => POWER_LANE,
        SAVE | FILE_LIST..=FILE_DELETE | APPSTORE => STORAGE_LANE,
        VOLUME | PLAYBACK | MICROPHONE => AUDIO_COMPONENT,
        _ => 0,
    }
}

fn ticket(c: &mut Client) -> u32 {
    c.serial = c.serial.wrapping_add(1).max(1);
    c.serial
}

#[derive(Default, Clone, Copy)]
pub struct Startup {
    pub touch_pending: bool,
    pub disk_pending: bool,
    pub disk_reason_pending: bool,
    pub disk_reason: Option<Message>,
}
impl Startup {
    fn begin(inventory: u32, io: &mut impl Io) -> Self {
        let touch_pending = io.queue(TOUCH_LANE, BOOT_SLOT, SYSTEM, Message::new(GET, STATUS, 0));
        let disk_pending = inventory & (1 << STORAGE_LANE) != 0
            && io.queue(STORAGE_LANE, BOOT_SLOT, WATCH, Message::new(GET, SAVE, 0));
        Self { touch_pending, disk_pending, disk_reason_pending: false, disk_reason: None }
    }
    fn update(&mut self, status: &mut Message, io: &mut impl Io) {
        if status.key == 0 {
            return;
        }
        if self.touch_pending {
            if let Some(r) = io.take(TOUCH_LANE, BOOT_SLOT) {
                status.put_text(&r.system().text());
                self.touch_pending = false;
            }
        }
        if self.disk_pending {
            if let Some(r) = io.take(STORAGE_LANE, BOOT_SLOT) {
                let loaded = r.stopwatch_checkpoint_loaded();
                status.arg = loaded as u32;
                self.disk_pending = false;
                if !loaded {
                    self.disk_reason_pending =
                        io.queue(STORAGE_LANE, BOOT_SLOT, SYSTEM, Message::new(GET, STATUS, 0));
                }
            }
        }
        if self.disk_reason_pending {
            if let Some(r) = io.take(STORAGE_LANE, BOOT_SLOT) {
                self.disk_reason = Some(r.system());
                self.disk_reason_pending = false;
            }
        }
        if self.touch_pending || self.disk_pending || self.disk_reason_pending {
            return;
        }
        if let Some(r) = self.disk_reason {
            if status.text().starts_with(b"TOUCH READY") && r.op == OK && r.text()[0] != 0 {
                status.put_text(&r.text());
            }
        }
        status.key = 0;
        io.publish_status(status);
    }
}

/// POLL PROFILE can return a numeric snapshot while the Open Runtime's Radio
/// ticket is BUSY. The worker uses its own cell (clients 1..14, streams 17..30).
/// A sample left by a completed ticket cannot describe a later operation.
pub fn busy_poll(who: u32, key: u32, job: &Job, sampled_ticket: &mut u32, io: &mut impl Io) -> Out {
    if who == OPEN_APPS && key == PROFILE && job.lane == RADIO_LANE {
        if let Some(mut profile) = io.take(RADIO_LANE, PROFILE_SAMPLE_CELL) {
            if *sampled_ticket == job.ticket
                && profile.m.op == OK
                && profile.m.arg & PROFILE_SWITCH != 0
            {
                profile.m.op = BUSY;
                return profile;
            }
        }
        if io.queue(RADIO_LANE, PROFILE_SAMPLE_CELL, OPEN_APPS, Message::new(GET, PROFILE, 0)) {
            *sampled_ticket = job.ticket;
        }
    }
    Out::local(Message::error(BUSY))
}

#[derive(Default)]
pub struct Runtime {
    pub inventory: u32,
    pub focus: u32,
    pub held: bool,
    pub asleep: bool,
    /// OPEN_APPS asked to keep hardware microphone capture running across
    /// screen-off (`MIC_KEEP_ASLEEP` on `EXECUTE MICROPHONE MIC_LISTEN`).
    /// Cleared on `MIC_OFF`, non-keep listen/record, or focus change.
    pub mic_keep_asleep: bool,
    /// The Open Runtime's lock screen is up (it says so with each GET FOCUS),
    /// or the phone slept and the Open Runtime has not answered since.
    pub locked: bool,
    /// The phone slept since the Open Runtime last asked for the focus: its
    /// next GET FOCUS is answered 0 (screen off, so it locks) even if awake.
    pub slept: bool,
    /// The outstanding touch sample, if any, was requested since the last
    /// focus change. A sample that is not fresh is discarded, never delivered.
    pub contact_fresh: bool,
    /// Focus generation, lock state, and presenter, published together.
    pub presentation: u64,
    /// Ticket ID that owns the in-flight Radio profile sample cell.
    pub sampled_ticket: u32,
    pub ready: Message,
    pub startup: Startup,
    pub clients: [Client; 15],
}
impl Runtime {
    pub fn start(inventory: u32, io: &mut impl Io) -> Self {
        let startup = Startup::begin(inventory, io);
        let mut ready = Message::result(0);
        ready.key = 1;
        ready.put_text(b"STARTING SERVICES");
        let mut rt = Self {
            inventory,
            focus: LAUNCHER,
            held: false,
            asleep: false,
            mic_keep_asleep: false,
            locked: false,
            slept: false,
            contact_fresh: false,
            presentation: 0,
            sampled_ticket: 0,
            ready,
            startup,
            clients: [EMPTY_CLIENT; 15],
        };
        rt.refresh_presenter(io);
        rt
    }
    pub fn presenter(&self) -> u32 {
        if self.asleep { 0 } else { self.focus }
    }
    pub fn presentation_state(&self) -> u64 {
        self.presenter() as u64 | ((self.locked as u64) << 4)
    }
    fn refresh_presenter(&mut self, io: &mut impl Io) {
        let state = self.presentation_state();
        if self.presentation & PRESENTATION_STATE_MASK != state {
            // Never reuse a generation. If it is exhausted, the worker refuses presents.
            let generation = self.presentation & !PRESENTATION_STATE_MASK;
            let next = generation.saturating_add(PRESENTATION_STATE_MASK + 1);
            self.presentation = (next & !PRESENTATION_STATE_MASK) | state;
            io.publish_presenter(self.presentation);
        }
    }
    fn set_focus(&mut self, app: u32, io: &mut impl Io) {
        self.focus = app;
        self.contact_fresh = false;
        self.refresh_presenter(io);
    }
    /// The screen goes off. A passcode locks then, so the phone counts as
    /// locked at once, not when the Open Runtime next polls.
    fn sleep(&mut self, io: &mut impl Io) {
        self.asleep = true;
        if !self.mic_keep_asleep {
            self.mic_off(io);
        }
        if self.inventory & (1 << OPEN_COMPONENT) != 0 {
            self.locked = true;
            self.slept = true;
        }
        self.refresh_presenter(io);
    }
    /// The screen comes on. Locked, it shows the open apps (the lock screen)
    /// from this moment: the built-in screen in front before sleep gets no
    /// touch, present or sound.
    fn wake(&mut self, io: &mut impl Io) {
        self.asleep = false;
        if self.locked && self.focus != OPEN_APPS {
            self.focus = OPEN_APPS;
            self.contact_fresh = false;
            self.mic_off(io);
        }
        self.refresh_presenter(io);
    }
    /// A built-in client's present is still with Display (lane 5). Finished
    /// ones are collected here for the client's POLL, as `run` would.
    pub(crate) fn presenting(&mut self, io: &mut impl Io) -> bool {
        let mut busy = false;
        let pslot = job_slot(PRESENT);
        let mut who: usize = 0;
        while who < 15 {
            let job = &mut self.clients[who].jobs[pslot];
            if who as u32 != OPEN_APPS && job.lane == DISPLAY_LANE {
                match io.take(DISPLAY_LANE, who as u32) {
                    Some(r) => {
                        job.result = r;
                        job.lane = 0;
                    }
                    None => busy = true,
                }
            }
            who += 1;
        }
        busy
    }
    /// The microphone belongs to the app on screen: it stops when focus moves or the phone sleeps.
    fn mic_off(&mut self, io: &mut impl Io) {
        self.mic_keep_asleep = false;
        if self.inventory & (1 << AUDIO_COMPONENT) != 0 {
            io.audio(Message::new(EXECUTE, MICROPHONE, MIC_OFF));
        }
    }
    pub fn contact(&mut self, who: u32, io: &mut impl Io) -> Out {
        // The Open Runtime's touches come from Display, which reads the
        // controller first and keeps those of the lock screen, the passcode
        // pad and the prompts (system/compositor/server.rs): none from here.
        if who != self.focus || who == OPEN_APPS {
            return Out::local(Message::error(EMPTY));
        }
        let event = match io.take(TOUCH_LANE, CONTACT_CELL) {
            Some(event) if self.contact_fresh => event,
            // Nothing ready, or a sample read while another app was in front.
            _ => {
                if io.queue(TOUCH_LANE, CONTACT_CELL, who, Message::new(GET, CONTACT, 0)) {
                    self.contact_fresh = true;
                }
                return Out::local(Message::error(EMPTY));
            }
        };
        if event.m.op != OK {
            return Out::local(Message::error(EMPTY));
        }
        let down = event.m.key != 0;
        let pressed = down && !self.held;
        self.held = down;
        if !pressed {
            return Out::local(Message::error(EMPTY));
        }
        if self.asleep {
            io.take(POWER_LANE, 0);
            io.queue(POWER_LANE, 0, who, Message::new(EXECUTE, POWER, 0));
            self.wake(io);
            return Out::local(Message::error(EMPTY));
        }
        event
    }
    fn sample(&mut self, lane: u32, who: u32, key: u32, io: &mut impl Io) -> Out {
        if let Some(r) = io.take(lane, stream_cell(who)) {
            return r;
        }
        io.queue(lane, stream_cell(who), who, Message::new(GET, key, 0));
        Out::local(Message::error(EMPTY))
    }
    fn forward(&mut self, who: u32, lane: u32, m: Message, io: &mut impl Io) -> Message {
        if !io.queue(lane, who, who, m) {
            return Message::error(OFFLINE);
        }
        self.clients[who as usize].jobs[(lane - 3) as usize].lane = lane;
        Message::error(BUSY)
    }
    pub fn dispatch(&mut self, who: u32, m: Message, io: &mut impl Io) -> Message {
        let comp = component(m.key);
        if comp != 0 && self.inventory & (1 << comp) == 0 {
            return Message::error(OFFLINE);
        }
        // The file bridge asks for Storage's lane, and for nothing else.
        if who == FILES_BRIDGE && m.key != APPSTORE {
            return Message::error(DENIED);
        }
        // Locked: nothing else comes to the front (system/compositor/gate.rs).
        if self.locked && gate::locked_refuses(m.op, m.key, who == OPEN_APPS) {
            return Message::error(DENIED);
        }
        match (m.op, m.key) {
            (GET, WHOAMI) => Message::result(who),
            // Which optional components are installed, one bit per component ID.
            (GET, INVENTORY) => Message::result(self.inventory),
            (GET, STATUS) => self.ready,
            (GET, 0x4057) if who == LAUNCHER => io.supervisor_status(),
            // The lock screen is the Open Runtime's: while it says it is up
            // (and the screen is on), the open apps are in front, so no
            // built-in screen is shown or touched behind the lock.
            (GET, FOCUS) if who == OPEN_APPS && self.inventory & (1 << OPEN_COMPONENT) != 0 => {
                // A sleep it has not seen: it hears 0 (and locks, if there is
                // a passcode) now, even if the phone is awake again. Its word
                // was chosen before that answer, so the lock stays until the
                // next poll says what it decided.
                if self.slept {
                    self.slept = false;
                    return Message::result(0);
                }
                self.locked = m.value == gate::LOCKED;
                if self.asleep {
                    self.refresh_presenter(io);
                } else {
                    self.wake(io);
                }
                // It draws the lock screen once it is in front: not before a
                // built-in app's present still with Display has finished.
                let hold = self.asleep || (self.locked && self.presenting(io));
                Message::result(if hold { 0 } else { self.focus })
            }
            (GET, FOCUS) => Message::result(if self.asleep { 0 } else { self.focus }),
            (GET, SURFACE) => Message::result(0x06000000),
            (GET, CATALOG | INBOX) | (EXECUTE, INSTALL | REMOVE) if who == LAUNCHER => {
                self.forward(who, PACKAGE_LANE, m, io)
            }
            // A full-system update's check or switch ("OTA1"/"OTA2"), or the
            // switch back to the previous system ("OTA4"), for the Open
            // Runtime's `update` commands; the supervisor decides.
            (EXECUTE, INSTALL)
                if who == OPEN_APPS && matches!(m.value, 0x3141_544f | 0x3241_544f | 0x3441_544f) =>
            {
                self.forward(who, PACKAGE_LANE, m, io)
            }
            // The Open Runtime is always running, so focus moves without a launch.
            (EXECUTE, OPEN)
                if who == LAUNCHER
                    && m.value == OPEN_APPS
                    && self.inventory & (1 << OPEN_COMPONENT) != 0 =>
            {
                self.set_focus(OPEN_APPS, io);
                Message::result(0)
            }
            (EXECUTE, OPEN)
                if (who == LAUNCHER && is_app(m.value))
                    || (is_client(who) && m.value == LAUNCHER) =>
            {
                let r = io.lifecycle(m);
                if r.op == OK {
                    self.set_focus(m.value, io);
                    self.mic_off(io);
                }
                r
            }
            (EXECUTE, QUIT) if who != LAUNCHER => {
                let r = io.lifecycle(Message::new(EXECUTE, QUIT, who));
                if r.op == OK {
                    self.set_focus(LAUNCHER, io);
                    self.mic_off(io);
                    let client = &mut self.clients[who as usize];
                    client.streams = [EMPTY_STREAM; STREAMS];
                    let mut slot = 0;
                    while slot < 7 {
                        client.jobs[slot].ticket = 0;
                        slot += 1;
                    }
                }
                r
            }
            // Storage's private files and checkpoints: not the Open
            // Runtime's while the file bridge runs (it uses none of them).
            (GET, FILE_LIST | FILE_READ)
            | (EXECUTE, FILE_WRITE | FILE_TRUNCATE | FILE_DELETE)
            | (GET | EXECUTE, SAVE)
                if who != OPEN_APPS || self.inventory & (1 << FILES_COMPONENT) == 0 =>
            {
                self.forward(who, STORAGE_LANE, m, io)
            }
            // Storage's window and lane are the file bridge's when it runs
            // (AArch64): the Open Runtime, which forwards /data's calls
            // there, holds no Storage capability (services/files).
            (GET | EXECUTE, APPSTORE)
                if who == FILES_BRIDGE || (who == OPEN_APPS && self.inventory & (1 << FILES_COMPONENT) == 0) =>
            {
                self.forward(who, STORAGE_LANE, m, io)
            }
            (EXECUTE, PRESENT) if who == self.focus && !self.asleep => {
                let mut req = Message::new(EXECUTE, PRESENT, who);
                req.arg = m.value;
                req.tail = self.presentation.to_le_bytes();
                self.forward(who, DISPLAY_LANE, req, io)
            }
            // The Open Runtime's Wi-Fi settings (the "wifi" commands in
            // /dev/violet/sys, which only /apps/wifi may use to join or leave).
            (GET, LOCATION_FIX)
                if who == OPEN_APPS
                    && (m.value == 0 || (self.focus == who && !self.asleep && !self.locked)) =>
            {
                self.forward(who, RADIO_LANE, m, io)
            }
            (GET, SCAN | PROFILE) | (EXECUTE, PROFILE) if who == OPEN_APPS => {
                self.forward(who, RADIO_LANE, m, io)
            }
            // A network's credential (WPA3 password, 802.1X sign-in) for its next join.
            (EXECUTE, WIFI_SECRET) if who == OPEN_APPS => self.forward(who, RADIO_LANE, m, io),
            // Cellular data status and configuration (Fogona Radio).
            (GET | EXECUTE, CELLULAR) if who == OPEN_APPS => {
                self.forward(who, RADIO_LANE, m, io)
            }
            (EXECUTE, RADIO) if who == OPEN_APPS && m.value == 1 => {
                self.forward(who, RADIO_LANE, m, io)
            }
            (GET, RADIO) => self.forward(who, RADIO_LANE, m, io),
            (EXECUTE, RADIO) if who == LAUNCHER => self.forward(who, RADIO_LANE, m, io),
            // Phone Internet: the Open Runtime asks for Settings (runtime/open/wifi.rs).
            (GET | EXECUTE, RELAY) if who == LAUNCHER || who == OPEN_APPS => {
                self.forward(who, RADIO_LANE, m, io)
            }
            // The raw power hardware (`power hw`): the Open Runtime only.
            (GET, POWER) if m.value & !0xff == POWER_HW && who != OPEN_APPS => {
                Message::error(DENIED)
            }
            // Suspend to RAM's monitor questions and its record (`power spm`): the same.
            (GET, POWER) if m.value & !0xff == POWER_SUSPEND && who != OPEN_APPS => {
                Message::error(DENIED)
            }
            (GET, POWER) => self.forward(who, POWER_LANE, m, io),
            (GET, VOLUME | PLAYBACK | MICROPHONE) => io.audio(m),
            // OPEN_APPS may always turn the microphone off, even while asleep,
            // so a background voice session ending with the screen off stops
            // hardware capture immediately.
            (EXECUTE, MICROPHONE) if who == OPEN_APPS && m.value == MIC_OFF => {
                self.mic_keep_asleep = false;
                io.audio(m)
            }
            // Volume is shared. Only the app on screen may change it, make sound
            // or listen.
            (EXECUTE, MICROPHONE) if who == self.focus && !self.asleep => {
                self.mic_keep_asleep =
                    who == OPEN_APPS && m.value == MIC_LISTEN && (m.arg & MIC_KEEP_ASLEEP != 0);
                io.audio(m)
            }
            (EXECUTE, VOLUME | PLAYBACK) if who == self.focus && !self.asleep => {
                io.audio(m)
            }
            (GET, POWER_KEY) if who == OPEN_APPS => self.forward(who, POWER_LANE, m, io),
            // Sleep (1), wake (0) and power off (2): the launcher, or the Open
            // Runtime when the power key is pressed or Home's power sheet is
            // confirmed (runtime/open/power.rs). Warm reboot (3): Open Runtime only.
            (EXECUTE, POWER) if (who == OPEN_APPS && m.value <= 3) || (who == LAUNCHER && m.value <= 2) => {
                if m.value == 1 {
                    self.sleep(io);
                } else {
                    self.wake(io);
                }
                self.forward(who, POWER_LANE, m, io)
            }
            // Wake locks for open apps (the Open Runtime names the app in arg).
            (EXECUTE, POWER) if who == OPEN_APPS && m.value & !0xff == POWER_LOCK => {
                self.forward(who, POWER_LANE, m, io)
            }
            // The governor's mode, from the Open Runtime.
            (EXECUTE, POWER) if who == OPEN_APPS && m.value & !0xff == POWER_DVFS => {
                self.forward(who, POWER_LANE, m, io)
            }
            // A haptic pattern on the motor, from the Open Runtime.
            (EXECUTE, POWER) if who == OPEN_APPS && m.value & !0xff == POWER_HAPTIC => {
                self.forward(who, POWER_LANE, m, io)
            }
            // Sleeps to RAM, automatic ones and the SPM's firmware choice.
            (EXECUTE, POWER)
                if who == OPEN_APPS
                    && matches!(
                        m.value & !0xff,
                        POWER_SUSPEND | POWER_SUSPEND_FIRMWARE | POWER_SUSPEND_AUTO
                    ) =>
            {
                self.forward(who, POWER_LANE, m, io)
            }
            _ => Message::error(DENIED),
        }
    }

    /// One iteration of the Runtime loop: advance startup diagnostics, then
    /// handle one request.
    pub fn handle(&mut self, who: u32, m: Message, io: &mut impl Io) {
        self.startup_step(io);
        self.serve(who, m, io);
    }
    pub fn startup_step(&mut self, io: &mut impl Io) {
        self.startup.update(&mut self.ready, io);
    }
    pub fn serve(&mut self, who: u32, m: Message, io: &mut impl Io) {
        if !admits(who, m.op, m.key) {
            io.reply(Out::local(Message::error(DENIED)));
            return;
        }
        self.serve_admitted(who, m, io);
    }
    pub fn serve_admitted(&mut self, who: u32, m: Message, io: &mut impl Io) {
        io.heartbeat(who, self.focus);
        match m.op {
            SUBSCRIBE => self.serve_subscribe(who, m, io),
            POLL | FORGET => self.serve_poll_or_forget(who, m, io),
            GET | EXECUTE => self.serve_request(who, m, io),
            _ => io.reply(Out::local(Message::error(INVALID))),
        }
    }
    pub(crate) fn serve_subscribe(&mut self, who: u32, m: Message, io: &mut impl Io) {
        let mut index = 0;
        while index < STREAMS && STREAM_KEYS[index] != m.key {
            index += 1;
        }
        if index == STREAMS {
            io.reply(Out::local(Message::error(INVALID)));
            return;
        }
        if m.key != CONTACT && self.inventory & (1 << component(m.key)) == 0 {
            io.reply(Out::local(Message::error(OFFLINE)));
        } else {
            let c = &mut self.clients[who as usize];
            if c.streams[index].id == 0 {
                let id = ticket(c);
                c.streams[index] = Stream { id, last: None };
            }
            io.reply(Out::local(Message::result(c.streams[index].id)));
        }
    }
    pub(crate) fn serve_poll_or_forget(&mut self, who: u32, m: Message, io: &mut impl Io) {
        if m.value == 0 {
            io.reply(Out::local(Message::error(INVALID)));
            return;
        }
        let i = who as usize;
        let mut index = 0;
        while index < STREAMS && self.clients[i].streams[index].id != m.value {
            index += 1;
        }
        if index < STREAMS {
            if m.op == FORGET {
                self.clients[i].streams[index] = EMPTY_STREAM;
                io.reply(Out::local(Message::result(0)));
                return;
            }
            let key = STREAM_KEYS[index];
            if key == CONTACT {
                let out = self.contact(who, io);
                io.reply(out);
                return;
            }
            let state = if matches!(key, VOLUME | PLAYBACK | MICROPHONE) {
                Out::local(io.audio(Message::new(GET, key, 0)))
            } else {
                self.sample(
                    if key == RADIO { RADIO_LANE } else { POWER_LANE },
                    who,
                    key,
                    io,
                )
            };
            let stream = &mut self.clients[i].streams[index];
            if state.m.op != OK {
                io.reply(state);
            } else if stream.last == Some((state.m.value, state.m.arg)) {
                io.reply(Out::local(Message::error(EMPTY)));
            } else {
                stream.last = Some((state.m.value, state.m.arg));
                io.reply(state);
            }
            return;
        }
        let mut slot = 0;
        while slot < 7 && self.clients[i].jobs[slot].ticket != m.value {
            slot += 1;
        }
        if slot == 7 {
            io.reply(Out::local(Message::error(INVALID)));
            return;
        }
        if who == OPEN_APPS
            && self.clients[i].jobs[slot].lane == RADIO_LANE
            && m.op == POLL
            && m.key == RADIO_CANCEL
        {
            io.cancel_auto_join();
        }
        let lane = self.clients[i].jobs[slot].lane;
        if lane != 0 {
            if let Some(r) = io.take(lane, who) {
                self.clients[i].jobs[slot].result = r;
                self.clients[i].jobs[slot].lane = 0;
            } else if m.op == POLL {
                let out = busy_poll(
                    who,
                    m.key,
                    &self.clients[i].jobs[slot],
                    &mut self.sampled_ticket,
                    io,
                );
                io.reply(out);
                return;
            }
        }
        let result = self.clients[i].jobs[slot].result;
        self.clients[i].jobs[slot].ticket = 0;
        if m.op == POLL {
            io.reply(result);
        } else {
            io.reply(Out::local(Message::result(0)));
        }
    }
    pub(crate) fn serve_request(&mut self, who: u32, m: Message, io: &mut impl Io) {
        let i = who as usize;
        let slot = job_slot(m.key);
        let job = &mut self.clients[i].jobs[slot];
        if job.ticket != 0 || (job.lane != 0 && io.take(job.lane, who).is_none()) {
            io.reply(Out::local(Message::error(BUSY)));
            return;
        }
        job.lane = 0;
        let id = ticket(&mut self.clients[i]);
        self.clients[i].jobs[slot].ticket = id;
        io.reply(Out::local(Message::result(id)));
        let r = self.dispatch(who, m, io);
        self.clients[i].jobs[slot].result = Out::local(r);
    }
}

/// Display worker: a request is valid only for the current focus generation
/// and the foreground client's own surface.
pub fn present_allowed(owner: u32, m: &Message, presentation: u64) -> bool {
    is_client(owner)
        && u64::from(owner) == presentation & PRESENTER_MASK
        && m.op == EXECUTE && m.key == PRESENT && m.value == owner
        && u64::from_le_bytes(m.tail) == presentation
        && presentation < PRESENTATION_EXHAUSTED
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum StorageRoute {
    Diagnostic,
    Checkpoint(u32),
    AppStore(u32),
    File(u32),
    Reject,
}
/// Storage worker: the disk region always comes from the request's owner,
/// which Runtime sets from the caller's badge, never from message contents.
/// `APPSTORE` is admitted only for `FILES_BRIDGE` or `OPEN_APPS`.
pub fn storage_route(owner: u32, m: &Message) -> StorageRoute {
    if m.key == STATUS {
        StorageRoute::Diagnostic
    } else if m.key == APPSTORE {
        if owner == FILES_BRIDGE || owner == OPEN_APPS {
            StorageRoute::AppStore(STORAGE_APPS + (m.op == EXECUTE) as u32)
        } else {
            StorageRoute::Reject
        }
    } else if !is_client(owner) {
        StorageRoute::Reject
    } else if m.key == SAVE {
        StorageRoute::Checkpoint(region(owner))
    } else {
        StorageRoute::File(STORAGE_FILE + region(owner))
    }
}
