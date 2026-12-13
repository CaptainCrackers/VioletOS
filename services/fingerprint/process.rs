//! Isolated Fingerprint and key store seL4 service (component ID 30), the one process that talks to
//! the secure world's applications.
//!
//! First of all, and in every image of the Moto G Play 2024, it serves Display the phone's hardware
//! key store on the key page (`0x0933_0000`; keypage.rs, keymint.rs). That does not need the sensor:
//! with the sensor or its secure application missing or failed, keys are still served. An image
//! without the application (no `--fp-service`, cfg `fp_service`) does only this, never touches the
//! sensor and leaves the state page empty, as if there were no fingerprint service.
//!
//! Owns the FPC1520 sensor exclusively (via `fingerprint_backend` -> TLMM GPIOs
//! 83/104/108 + uncached SHMBridge + least-privilege badged SMC caps), persists
//! its TrustZone-encrypted template DB blob privately to Storage (`/.fp.db`) on
//! a dedicated 64 KiB window (`0x0931_0000`, slot 5), and serves:
//!   - Level 1: real-time capacitive Finger-ID button (down/up/tap/hold) on
//!     `FP_STATE_PAGE` (`0x0932_0000`), consumed by Open Runtime `/dev/violet/events`
//!     and Supervisor USB telemetry (`fogona-host status`).
//!   - Level 2: enroll / identify / delete / status commands submitted via
//!     `FP_CMD_PAGE` (`0x0930_0000`) from Open Runtime (`/dev/violet/bio`,
//!     Sentinel `Cap::Biometrics`) or Supervisor USB diagnostics (`fogona-host fp`).
//!
//! Security invariant: raw images and raw templates NEVER leave this process or
//! TrustZone. Only state words, progress counters, and integer template IDs are
//! published on `FP_STATE_PAGE`.

#[path = "keymint.rs"]
pub mod keymint;
#[path = "keypage.rs"]
mod keypage;
#[path = "../storage/vfsproto.rs"]
mod vfsproto;

use core::sync::atomic::{fence, Ordering};

use crate::fingerprint_backend::{self as board, Board};
use crate::protocol::{delay_ms, Message, OK, STORAGE_APPS};

// Shared pages mapped by fogona_supervisor.h into FINGERPRINT.
const CMD_PAGE: *mut u32 = 0x0930_0000 as *mut u32;
const STORAGE_WIN: *mut u8 = 0x0931_0000 as *mut u8;
const STATE_PAGE: *mut u32 = 0x0932_0000 as *mut u32;
const KEY_PAGE: *mut u8 = 0x0933_0000 as *mut u8; // Display's and this process's alone

const STORAGE_SLOT: u32 = 5;
const DB_PATH: &[u8] = b".fp.db";
const DB_TMP_PATH: &[u8] = b".fp.db.tmp";

pub const MAGIC: u32 = 0x3130_5046; // "FP01"

// FP_STATE_PAGE word indices (matches runtime/open/device.rs & fogona_supervisor.h).
pub const W_MAGIC: usize = 0;
pub const W_STATE: usize = 1;
pub const W_HWID: usize = 2;
pub const W_GPIO83: usize = 3;
pub const W_TOUCH_DOWN: usize = 4;
pub const W_TOUCH_SEQ: usize = 5;
pub const W_LAST_GESTURE: usize = 6;
pub const W_HOLD_MS: usize = 7;
pub const W_ENROLLED_CNT: usize = 8;
pub const W_ENROLLED_ID0: usize = 9; // ..=13 (5 IDs)
pub const W_OP_SEQ: usize = 14;
pub const W_OP_KIND: usize = 15;
pub const W_OP_STATUS: usize = 16;
pub const W_ENROL_REM: usize = 17;
pub const W_ENROL_STEPS: usize = 18;
pub const W_LAST_ID: usize = 19;
pub const W_MATCH_SCORE: usize = 20;
pub const W_DB_BYTES: usize = 21;
pub const W_DB_SAVED: usize = 22;
pub const W_LAST_ERR: usize = 23;
pub const W_APP_ID: usize = 24;
pub const W_KM_READY: usize = 25;
pub const W_HAT_READY: usize = 26;
pub const W_EVENT_SEQ: usize = 27;

// States (W_STATE).
const ST_OFF: u32 = 0;
const ST_INIT: u32 = 1;
const ST_WAKEUP: u32 = 2;
const ST_TOUCHED: u32 = 3;
const ST_ENROLLING: u32 = 4;
const ST_IDENTIFYING: u32 = 5;
const ST_SLEEP: u32 = 6;
const ST_ERROR: u32 = 7;

// Gestures (W_LAST_GESTURE).
const GEST_NONE: u32 = 0;
const GEST_DOWN: u32 = 1;
const GEST_TAP: u32 = 2;
const GEST_HOLD: u32 = 3;

// Operation kinds (W_OP_KIND).
const OP_NONE: u32 = 0;
const OP_ENROL: u32 = 1;
const OP_IDENTIFY: u32 = 2;
const OP_DELETE: u32 = 3;
const OP_CLEAR: u32 = 4;
const OP_SLEEP: u32 = 5;

// Operation status codes (W_OP_STATUS).
const OS_IDLE: u32 = 0;
const OS_WAIT_FINGER: u32 = 1;
const OS_PROGRESS: u32 = 2;
const OS_DONE: u32 = 3;
const OS_MATCH: u32 = 4;
const OS_NOMATCH: u32 = 5;
const OS_BAD_QUALITY: u32 = 6;
const OS_CANCELED: u32 = 7;
const OS_ERROR: u32 = 8;

// FP_CMD_PAGE word indices (Open Runtime writes 0..2; Supervisor USB writes 16..18).
const C_SEQ: usize = 0;
const C_OP: usize = 1;
const C_ARG: usize = 2;
const C_USB_SEQ: usize = 16;
const C_USB_OP: usize = 17;
const C_USB_ARG: usize = 18;

// Command opcodes (C_OP / C_USB_OP).
const CMD_WAKEUP_ARM: u32 = 1;
const CMD_ENROL_START: u32 = 2;
const CMD_ENROL_CANCEL: u32 = 3;
const CMD_IDENTIFY_START: u32 = 4;
const CMD_IDENTIFY_STOP: u32 = 5;
const CMD_DELETE_ID: u32 = 6;
const CMD_DELETE_ALL: u32 = 7;
const CMD_DEEP_SLEEP: u32 = 8;
const CMD_RELOAD_IDS: u32 = 9;

const HOLD_THRESHOLD_MS: u32 = 450;

#[inline(always)]
fn st_set(i: usize, v: u32) {
    unsafe { STATE_PAGE.add(i).write_volatile(v) };
}

#[inline(always)]
fn cmd_get(i: usize) -> u32 {
    unsafe { CMD_PAGE.add(i).read_volatile() }
}

// ---- Private Storage (`/.fp.db`) persistence client ----

struct DbStore {
    epoch: u32,
    loaded_from_disk: bool,
    pending_save: bool,
    db_bytes: usize,
}

impl DbStore {
    const fn new() -> Self {
        Self {
            epoch: 0,
            loaded_from_disk: false,
            pending_save: false,
            db_bytes: 0,
        }
    }

    fn call_vfs(&self, req: &vfsproto::Req, path: &[u8], data: &[u8]) -> Option<vfsproto::Answer> {
        let len = unsafe { vfsproto::encode_raw(STORAGE_WIN, req, path, data) };
        if len == 0 {
            return None;
        }
        fence(Ordering::Release);
        let m = Message::new(STORAGE_APPS + 1, 0, vfsproto::VFS).with_arg(len as u32);
        let r = m.call(STORAGE_SLOT);
        fence(Ordering::Acquire);
        if r.op != OK {
            return None;
        }
        Some(unsafe { vfsproto::answer_raw(STORAGE_WIN) })
    }

    fn hello(&mut self) -> bool {
        let req = vfsproto::Req { op: vfsproto::HELLO, ..vfsproto::Req::default() };
        if let Some(a) = self.call_vfs(&req, b"", b"") {
            if a.status == 0 && a.epoch != 0 {
                self.epoch = a.epoch;
                return true;
            }
        }
        false
    }

    /// Try to read `/.fp.db` into `board.db_scratch_mut(...)` and import into fpctzapp.
    fn try_load(&mut self, board: &mut Board) -> bool {
        if self.loaded_from_disk {
            return true;
        }
        if !self.hello() {
            return false;
        }
        let stat_req = vfsproto::Req {
            op: vfsproto::STAT,
            epoch: self.epoch,
            ..vfsproto::Req::default()
        };
        let Some(sa) = self.call_vfs(&stat_req, DB_PATH, b"") else {
            return false;
        };
        if sa.status == vfsproto::ENOENT {
            // Volume is open and no DB saved yet.
            self.loaded_from_disk = true;
            return true;
        }
        if sa.status != 0 || sa.len < 16 {
            return false;
        }
        let size = unsafe {
            let reply = core::slice::from_raw_parts(STORAGE_WIN.add(vfsproto::REPLY), 16);
            vfsproto::le64(reply, 8) as usize
        };
        if size == 0 || size > board::DB_MAX_BYTES {
            self.loaded_from_disk = true;
            return true;
        }
        let mut off = 0usize;
        while off < size {
            let want = (size - off).min(vfsproto::DATA_MAX);
            // NOTE: vfs.rs READ takes requested byte count in `r.mode`, not `r.len`!
            let rreq = vfsproto::Req {
                op: vfsproto::READ,
                offset: off as u64,
                mode: want as u32,
                epoch: self.epoch,
                ..vfsproto::Req::default()
            };
            let Some(ra) = self.call_vfs(&rreq, DB_PATH, b"") else {
                return false;
            };
            if ra.status != 0 || ra.len == 0 {
                return false;
            }
            let got = ra.len.min(size - off);
            let src = unsafe { core::slice::from_raw_parts(STORAGE_WIN.add(vfsproto::REPLY), got) };
            board.db_scratch_write(off, src);
            off += got;
        }
        if board.import_db_blob(size) {
            self.db_bytes = size;
            self.loaded_from_disk = true;
            true
        } else {
            false
        }
    }

    fn remove_file(&mut self) -> bool {
        if !self.hello() {
            return false;
        }
        let rreq = vfsproto::Req {
            op: vfsproto::REMOVE,
            epoch: self.epoch,
            ..vfsproto::Req::default()
        };
        let Some(ra) = self.call_vfs(&rreq, DB_PATH, b"") else {
            return false;
        };
        if ra.status != 0 && ra.status != vfsproto::ENOENT {
            return false;
        }
        let creq = vfsproto::Req {
            op: vfsproto::COMMIT,
            epoch: self.epoch,
            ..vfsproto::Req::default()
        };
        if let Some(ca) = self.call_vfs(&creq, b"", b"") {
            if ca.status == 0 {
                self.db_bytes = 0;
                self.pending_save = false;
                return true;
            }
        }
        false
    }

    /// Export encrypted DB blob from fpctzapp and write to Storage `/.fp.db`.
    fn save_from_ta(&mut self, board: &mut Board) -> bool {
        let Some(total) = board.export_db_blob() else {
            return false;
        };
        self.db_bytes = total;
        self.pending_save = true;
        self.flush_pending(board)
    }

    fn flush_pending(&mut self, board: &Board) -> bool {
        if !self.pending_save || self.db_bytes == 0 {
            return !self.pending_save;
        }
        if !self.hello() {
            return false;
        }
        let total = self.db_bytes.min(board::DB_MAX_BYTES);
        // Stream encrypted DB (500 KiB..3.5 MiB for 1..5 fingers) via chunked WRITE
        // to `.fp.db.tmp` + atomic RENAME -> `.fp.db` + COMMIT. Avoids touching VFS's
        // single global `put_active` slot so concurrent Open Runtime PUTs never race.
        let max_chunk = vfsproto::DATA_MAX.min(vfsproto::WINDOW - vfsproto::HEAD - DB_TMP_PATH.len());
        let mut off = 0usize;
        while off < total {
            let chunk = (total - off).min(max_chunk);
            let flags = if off == 0 { vfsproto::CREATE | vfsproto::TRUNC } else { 0 };
            let head: [u32; 10] = [
                vfsproto::WRITE,
                flags,
                off as u32,
                (off as u64 >> 32) as u32,
                chunk as u32,
                0o600,
                0,
                self.epoch,
                DB_TMP_PATH.len() as u32,
                0,
            ];
            let req_len = vfsproto::HEAD + DB_TMP_PATH.len() + chunk;
            unsafe {
                core::ptr::copy_nonoverlapping(head.as_ptr() as *const u8, STORAGE_WIN, vfsproto::HEAD);
                core::ptr::copy_nonoverlapping(DB_TMP_PATH.as_ptr(), STORAGE_WIN.add(vfsproto::HEAD), DB_TMP_PATH.len());
                let dst = core::slice::from_raw_parts_mut(STORAGE_WIN.add(vfsproto::HEAD + DB_TMP_PATH.len()), chunk);
                board.db_scratch_read(off, dst);
            }
            fence(Ordering::Release);
            let r = Message::new(STORAGE_APPS + 1, 0, vfsproto::VFS)
                .with_arg(req_len as u32)
                .call(STORAGE_SLOT);
            fence(Ordering::Acquire);
            if r.op != OK {
                return false;
            }
            let a = unsafe { vfsproto::answer_raw(STORAGE_WIN) };
            if a.status != 0 || a.value == 0 {
                return false;
            }
            off += (a.value as usize).min(chunk);
        }
        // Atomic rename `.fp.db.tmp` -> `.fp.db`.
        let rreq = vfsproto::Req {
            op: vfsproto::RENAME,
            epoch: self.epoch,
            ..vfsproto::Req::default()
        };
        let win = unsafe { core::slice::from_raw_parts_mut(STORAGE_WIN, vfsproto::WINDOW) };
        let Some(rlen) = vfsproto::encode(win, &rreq, DB_TMP_PATH, DB_PATH, b"", b"") else {
            return false;
        };
        fence(Ordering::Release);
        let r = Message::new(STORAGE_APPS + 1, 0, vfsproto::VFS)
            .with_arg(rlen as u32)
            .call(STORAGE_SLOT);
        fence(Ordering::Acquire);
        if r.op != OK {
            return false;
        }
        let ra = unsafe { vfsproto::answer_raw(STORAGE_WIN) };
        if ra.status != 0 {
            return false;
        }
        let creq = vfsproto::Req {
            op: vfsproto::COMMIT,
            epoch: self.epoch,
            ..vfsproto::Req::default()
        };
        if let Some(a) = self.call_vfs(&creq, b"", b"") {
            if a.status == 0 {
                self.pending_save = false;
                return true;
            }
        }
        false
    }
}

/// The phone's hardware key store, as Display asks for it on the key page.
struct Keys {
    page: keypage::Page,
    store: keymint::KeyStore,
}

impl Keys {
    const fn new() -> Self {
        Self { page: unsafe { keypage::Page::new(KEY_PAGE) }, store: keymint::KeyStore::new() }
    }
    /// Open the way to the key store, once, and say on the page whether it answers.
    fn open(&mut self, board: &mut Board) {
        let cold = board.open_world();
        let configured = board.configured();
        let ready = self.store.open(board, configured);
        if ready {
            board.set_configured();
        }
        self.page.announce(ready, cold);
    }
    fn serve(&mut self, board: &mut Board) {
        self.store.serve(&self.page, board)
    }
    /// All this process does without a sensor that works.
    fn serve_only(&mut self, board: &mut Board) -> ! {
        loop {
            self.serve(board);
            unsafe { delay_ms(20) };
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Mode {
    Wakeup,
    Touched,
    Enrolling { wait_lift: bool },
    Identifying { wait_lift: bool },
    Sleep,
}

struct Service {
    board: Board,
    store: DbStore,
    mode: Mode,
    touch_down: bool,
    touch_seq: u32,
    touch_start_ms: u32,
    last_gesture: u32,
    hold_ms: u32,
    ids: [u32; 5],
    id_count: usize,
    rt_seq: u32,
    usb_seq: u32,
    op_seq: u32,
    op_kind: u32,
    op_status: u32,
    enrol_rem: u32,
    enrol_steps: u32,
    last_id: u32,
    match_score: u32,
    event_seq: u32,
    storage_retry_ms: u32,
}

impl Service {
    const fn new() -> Self {
        Self {
            board: Board::new(),
            store: DbStore::new(),
            mode: Mode::Sleep,
            touch_down: false,
            touch_seq: 0,
            touch_start_ms: 0,
            last_gesture: GEST_NONE,
            hold_ms: 0,
            ids: [0; 5],
            id_count: 0,
            rt_seq: 0,
            usb_seq: 0,
            op_seq: 0,
            op_kind: OP_NONE,
            op_status: OS_IDLE,
            enrol_rem: 0,
            enrol_steps: 0,
            last_id: 0,
            match_score: 0,
            event_seq: 0,
            storage_retry_ms: 0,
        }
    }

    fn state_code(&self) -> u32 {
        match self.mode {
            Mode::Wakeup => ST_WAKEUP,
            Mode::Touched => ST_TOUCHED,
            Mode::Enrolling { .. } => ST_ENROLLING,
            Mode::Identifying { .. } => ST_IDENTIFYING,
            Mode::Sleep => ST_SLEEP,
        }
    }

    fn publish(&self) {
        st_set(W_STATE, self.state_code());
        st_set(W_HWID, self.board.hwid);
        st_set(W_GPIO83, self.board.gpio83());
        st_set(W_TOUCH_DOWN, self.touch_down as u32);
        st_set(W_LAST_GESTURE, self.last_gesture);
        st_set(W_HOLD_MS, self.hold_ms);
        st_set(W_ENROLLED_CNT, self.id_count as u32);
        for i in 0..5 {
            st_set(W_ENROLLED_ID0 + i, self.ids[i]);
        }
        st_set(W_OP_KIND, self.op_kind);
        st_set(W_OP_STATUS, self.op_status);
        st_set(W_ENROL_REM, self.enrol_rem);
        st_set(W_ENROL_STEPS, self.enrol_steps);
        st_set(W_LAST_ID, self.last_id);
        st_set(W_MATCH_SCORE, self.match_score);
        st_set(W_DB_BYTES, self.store.db_bytes as u32);
        st_set(W_DB_SAVED, (!self.store.pending_save && self.store.loaded_from_disk) as u32);
        st_set(W_LAST_ERR, self.board.last_err);
        st_set(W_APP_ID, self.board.app_id);
        st_set(W_KM_READY, self.board.km_key_set as u32);
        st_set(W_HAT_READY, self.board.hat_ready as u32);
        fence(Ordering::Release);
        st_set(W_TOUCH_SEQ, self.touch_seq);
        st_set(W_OP_SEQ, self.op_seq);
        st_set(W_EVENT_SEQ, self.event_seq);
        st_set(W_MAGIC, MAGIC);
        fence(Ordering::Release);
    }

    fn refresh_ids(&mut self) {
        self.id_count = self.board.get_ids(&mut self.ids);
    }

    fn arm_wakeup(&mut self) {
        self.touch_down = false;
        if self.board.wakeup_setup() == 0 {
            self.mode = Mode::Wakeup;
        } else {
            self.mode = Mode::Sleep;
        }
    }

    fn bump_event(&mut self) {
        self.event_seq = self.event_seq.wrapping_add(1);
    }

    fn ensure_db_loaded(&mut self) {
        if !self.store.loaded_from_disk && self.store.try_load(&mut self.board) {
            self.refresh_ids();
            self.bump_event();
        }
    }

    fn handle_cmd(&mut self, op: u32, arg: u32) {
        self.op_seq = self.op_seq.wrapping_add(1);
        match op {
            CMD_WAKEUP_ARM => {
                self.op_kind = OP_NONE;
                self.op_status = OS_IDLE;
                self.arm_wakeup();
            }
            CMD_ENROL_START => {
                self.ensure_db_loaded();
                self.board.last_err = 0;
                self.op_kind = OP_ENROL;
                self.enrol_steps = 0;
                self.enrol_rem = 0;
                self.last_id = 0;
                // Authorize enrollment in TrustZone via Gatekeeper HAT (isolated uid=9999).
                let hat_rc = self.board.authorize_enrol_via_gatekeeper();
                if hat_rc == 0 && self.board.begin_enrol() == 0 && self.board.wakeup_setup() == 0 {
                    self.op_status = OS_WAIT_FINGER;
                    self.mode = Mode::Enrolling { wait_lift: false };
                } else {
                    self.op_status = OS_ERROR;
                    self.arm_wakeup();
                }
                self.bump_event();
            }
            CMD_ENROL_CANCEL => {
                if matches!(self.mode, Mode::Enrolling { .. }) {
                    let saved_err = self.board.last_err;
                    let _ = self.board.end_enrol();
                    self.board.last_err = saved_err;
                }
                self.op_kind = OP_ENROL;
                self.op_status = OS_CANCELED;
                self.arm_wakeup();
                self.bump_event();
            }
            CMD_IDENTIFY_START => {
                self.ensure_db_loaded();
                self.board.last_err = 0;
                self.op_kind = OP_IDENTIFY;
                self.last_id = 0;
                self.match_score = 0;
                if self.board.wakeup_setup() == 0 {
                    self.op_status = OS_WAIT_FINGER;
                    self.mode = Mode::Identifying { wait_lift: false };
                } else {
                    self.op_status = OS_ERROR;
                    self.arm_wakeup();
                }
                self.bump_event();
            }
            CMD_IDENTIFY_STOP => {
                self.op_kind = OP_IDENTIFY;
                self.op_status = OS_CANCELED;
                self.arm_wakeup();
                self.bump_event();
            }
            CMD_DELETE_ID => {
                self.ensure_db_loaded();
                self.op_kind = OP_DELETE;
                if self.board.delete_template(arg) == 0 {
                    self.refresh_ids();
                    let _ = self.store.save_from_ta(&mut self.board);
                    self.op_status = OS_DONE;
                } else {
                    self.op_status = OS_ERROR;
                }
                self.arm_wakeup();
                self.bump_event();
            }
            CMD_DELETE_ALL => {
                self.op_kind = OP_CLEAR;
                if self.board.load_empty_db() == 0 {
                    self.refresh_ids();
                    if !self.store.save_from_ta(&mut self.board) {
                        let _ = self.store.remove_file();
                    }
                    self.store.loaded_from_disk = true;
                    self.op_status = OS_DONE;
                } else {
                    self.op_status = OS_ERROR;
                }
                self.arm_wakeup();
                self.bump_event();
            }
            CMD_DEEP_SLEEP => {
                self.op_kind = OP_SLEEP;
                let _ = self.board.deep_sleep();
                self.touch_down = false;
                self.mode = Mode::Sleep;
                self.op_status = OS_DONE;
                self.bump_event();
            }
            CMD_RELOAD_IDS => {
                self.ensure_db_loaded();
                self.refresh_ids();
                self.bump_event();
            }
            _ => {}
        }
    }

    fn poll_commands(&mut self) {
        fence(Ordering::Acquire);
        let seq = cmd_get(C_SEQ);
        if seq != self.rt_seq {
            let op = cmd_get(C_OP);
            let arg = cmd_get(C_ARG);
            self.rt_seq = seq;
            self.handle_cmd(op, arg);
        }
        let useq = cmd_get(C_USB_SEQ);
        if useq != self.usb_seq {
            let op = cmd_get(C_USB_OP);
            let arg = cmd_get(C_USB_ARG);
            self.usb_seq = useq;
            self.handle_cmd(op, arg);
        }
    }

    fn poll_storage(&mut self) {
        let now = board::now_ms();
        if now.wrapping_sub(self.storage_retry_ms) < 500 {
            return;
        }
        self.storage_retry_ms = now;
        if !self.store.loaded_from_disk && !matches!(self.mode, Mode::Enrolling { .. }) {
            if self.store.try_load(&mut self.board) {
                self.refresh_ids();
                self.bump_event();
            }
        } else if self.store.pending_save {
            let _ = self.store.flush_pending(&self.board);
        }
    }

    fn poll_sensor(&mut self) {
        match self.mode {
            Mode::Sleep => {}
            Mode::Wakeup => {
                if self.board.gpio83() == 0 {
                    return;
                }
                match self.board.qualify_finger_down() {
                    1 => {
                        // Verified capacitive finger down!
                        self.touch_down = true;
                        self.touch_start_ms = board::now_ms();
                        self.hold_ms = 0;
                        self.last_gesture = GEST_DOWN;
                        self.touch_seq = self.touch_seq.wrapping_add(1);
                        let _ = self.board.finger_lost_wakeup_setup();
                        self.mode = Mode::Touched;
                    }
                    _ => {
                        // Spurious wakeup -> re-arm hardware finger-down IRQ.
                        let _ = self.board.wakeup_setup();
                    }
                }
            }
            Mode::Touched => {
                let elapsed = board::now_ms().wrapping_sub(self.touch_start_ms);
                self.hold_ms = elapsed;
                let lifted = self.board.check_finger_lost() == 1;
                if lifted {
                    self.touch_down = false;
                    self.last_gesture = if elapsed >= HOLD_THRESHOLD_MS { GEST_HOLD } else { GEST_TAP };
                    self.touch_seq = self.touch_seq.wrapping_add(1);
                    self.arm_wakeup();
                }
            }
            Mode::Enrolling { wait_lift } => {
                if wait_lift {
                    if self.board.check_finger_lost() == 1 {
                        let _ = self.board.wakeup_setup();
                        self.mode = Mode::Enrolling { wait_lift: false };
                        self.op_status = OS_WAIT_FINGER;
                        self.bump_event();
                    }
                    return;
                }
                if self.board.gpio83() == 0 {
                    return;
                }
                if self.board.capture_image(true) != 0 {
                    let _ = self.board.wakeup_setup();
                    return;
                }
                let (st, rem) = self.board.enrol_step();
                self.enrol_rem = rem;
                self.enrol_steps = self.enrol_steps.wrapping_add(1);
                if st == 0 && rem == 0 {
                    let (est, new_id) = self.board.end_enrol();
                    if est == 0 && new_id != 0 {
                        self.last_id = new_id;
                        self.board.last_err = 0;
                        self.refresh_ids();
                        let _ = self.store.save_from_ta(&mut self.board);
                        self.op_status = OS_DONE;
                    } else {
                        self.op_status = OS_ERROR;
                    }
                    self.arm_wakeup();
                } else if st == 0 || st == 6 || st == 7 || st == 8 || st == 9 || st == 10 {
                    self.op_status = if st == 0 || st == 6 { OS_PROGRESS } else { OS_BAD_QUALITY };
                    let _ = self.board.finger_lost_wakeup_setup();
                    self.mode = Mode::Enrolling { wait_lift: true };
                } else {
                    let _ = self.board.end_enrol();
                    self.op_status = OS_ERROR;
                    self.arm_wakeup();
                }
                self.bump_event();
            }
            Mode::Identifying { wait_lift } => {
                if wait_lift {
                    if self.board.check_finger_lost() == 1 {
                        let _ = self.board.wakeup_setup();
                        self.mode = Mode::Identifying { wait_lift: false };
                    }
                    return;
                }
                if self.board.gpio83() == 0 {
                    return;
                }
                if self.board.capture_image(true) != 0 {
                    let _ = self.board.wakeup_setup();
                    return;
                }
                let (st, bio_result, id, score) = self.board.identify();
                if st == 0 {
                    // Bio Engine stays in WAIT_UPDATE (state 2) whenever 0xb/0x04 returns 0
                    // (both MATCH and NO_MATCH with pending adaptive/anti-spoof update).
                    // Always run 0xb/0x05 to return state 2 -> 1 (prevents 0xf11fc064).
                    let db_changed = self.board.update_template();
                    if db_changed {
                        let _ = self.store.save_from_ta(&mut self.board);
                    }
                    if id != 0 && bio_result == 1 {
                        self.last_id = id;
                        self.match_score = score;
                        self.board.last_err = 0;
                        self.op_status = OS_MATCH;
                    } else if bio_result == 0 {
                        self.last_id = 0;
                        self.match_score = score;
                        self.op_status = OS_BAD_QUALITY;
                    } else {
                        self.last_id = 0;
                        self.match_score = score;
                        self.board.last_err = 0;
                        self.op_status = OS_NOMATCH;
                    }
                } else if st == 4 {
                    // TA already returned bio engine to IDLE (state 1).
                    self.last_id = 0;
                    self.match_score = score;
                    self.op_status = if bio_result == 2 { OS_NOMATCH } else { OS_BAD_QUALITY };
                } else {
                    // Defensive state recovery (0xb/0x05 is a safe no-op in IDLE).
                    let saved_err = self.board.last_err;
                    let _ = self.board.update_template();
                    self.board.last_err = saved_err;
                    self.op_status = OS_ERROR;
                }
                let _ = self.board.finger_lost_wakeup_setup();
                self.mode = Mode::Identifying { wait_lift: true };
                self.bump_event();
            }
        }
    }
}

pub fn run() -> ! {
    let mut svc = Service::new();
    let mut keys = Keys::new();
    if !cfg!(fp_service) {
        keys.open(&mut svc.board);
        keys.serve_only(&mut svc.board);
    }

    st_set(W_STATE, ST_INIT);
    st_set(W_MAGIC, MAGIC);
    fence(Ordering::Release);

    keys.open(&mut svc.board);
    if svc.board.init_sensor(&mut |board| keys.serve(board)) {
        svc.refresh_ids();
        svc.arm_wakeup();
    } else {
        st_set(W_STATE, ST_ERROR);
        st_set(W_LAST_ERR, svc.board.last_err);
        st_set(W_MAGIC, MAGIC);
        fence(Ordering::Release);
        keys.serve_only(&mut svc.board);
    }

    svc.publish();
    loop {
        keys.serve(&mut svc.board);
        svc.poll_commands();
        svc.poll_sensor();
        svc.poll_storage();
        svc.publish();
        let sleep_ms = match svc.mode {
            Mode::Touched | Mode::Enrolling { wait_lift: true } | Mode::Identifying { wait_lift: true } => 20,
            Mode::Wakeup | Mode::Enrolling { .. } | Mode::Identifying { .. } => 15,
            Mode::Sleep => 50,
        };
        unsafe { delay_ms(sleep_ms) };
    }
}
