//! The trusted system UI's rules, as Display runs them (server.rs), with no
//! screen, kernel or heap in them: host-tested in tests/host.rs, in
//! runtime/open/tests/sysui_host.rs (which reaches them through sysui.rs)
//! and in tests/integration against the shipped Storage.
//!
//! - The band: the top BAND_H rows of the screen are Display's while the
//!   Open Runtime is in front; its surface never reaches them (scene.rs).
//! - Secure prompts (`Ask`), the passcode pad (`Pass`) and the lock screen
//!   own every touch while they are up: Display reads the touch controller
//!   first and the Open Runtime is handed none of these touches. A tap
//!   counts only if the finger came down after the overlay had been on
//!   screen for ARM_NS and lifted on the same button (`Taps`).
//! - The passcode: digits on the pad or a longer one on the keyboard,
//!   stretched by PBKDF2-HMAC-SHA-256 (kdf.rs, about a second per guess on
//!   the device) into the secret that opens Storage's key block. Storage
//!   counts each attempt on the disk before it checks it and refuses for a
//!   delay that doubles after FREE_ATTEMPTS failures (`backoff_secs`); the
//!   trusted UI keeps no record of its own (`Pass`, `Vault`). The digits and
//!   the secret never leave Display, except the secret to Storage.
//! - Hardware protection, if the owner turned it on: at start the passcode
//!   also needs a MAC of the phone's key store (`Vault::ask_store`), which
//!   gives one every 30 s at most. Turning it on shows a recovery code,
//!   once, and asks for it back; the lock screen takes that code when the
//!   passcode or the key store fails. The code is shown and typed here only.

pub const BAND_H: u32 = 72;
pub const WIDTH: u32 = 720;
pub const HEIGHT: u32 = 1600;

/// The rows y0..y1 of an app's present that may reach the screen: none while
/// an overlay is up, and never the band (scene.rs enforces the same in Display).
pub fn app_rows(y0: u32, y1: u32, covered: bool) -> Option<(u32, u32)> {
    // (the band is drawn over the app's own top rows on a board that copies them: they are
    // the app's too, and the beam is watched for them as well)
    let y0 = if cfg!(band_over_app) { y0 } else { y0.max(BAND_H) };
    (!covered && y0 < y1).then_some((y0, y1))
}

/// The capabilities a prompt may ask for (one bit each of policy.rs's
/// `Caps`: its CONSENT bits) and what the prompt says the app wants to do.
pub const CAP_NET: u32 = 1 << 0;
pub const CAP_MIC: u32 = 1 << 2;
pub const CAP_CAMERA: u32 = 1 << 4;
pub const CAP_BLUETOOTH: u32 = 1 << 3;
pub const CAP_HCI: u32 = 1 << 5;
/// Not a capability: pairing a Bluetooth device (services/bluetooth). The
/// prompt's title is the device's name, data[24..30] the six digits to
/// compare or type (PAIR_*), data[30] which.
pub const CAP_PAIR: u32 = 1 << 8;
/// User-granted installation of ordinary apps.
pub const CAP_INSTALL_APPS: u32 = 1 << 9;
/// Code memory it writes itself (a JavaScript JIT): policy.rs `Cap::Jit`.
pub const CAP_JIT: u32 = 1 << 10;
/// Requests to the paired Agent's model: policy.rs `Cap::Llm`.
pub const CAP_LLM: u32 = 1 << 12;
/// The phone's position, from the app in front only: policy.rs `Cap::Location`.
pub const CAP_LOCATION: u32 = 1 << 13;
/// Ephemeral one-shot screen capture of the foreground app for the paired Agent.
/// Not a manifest capability and never persisted in /data/.grants.
pub const CAP_SCREEN_ONCE: u32 = 1 << 14;
/// Ephemeral app-only screen share of the foreground app for the paired Agent.
/// Not a manifest capability and never persisted in /data/.grants.
pub const CAP_SCREEN_APP: u32 = 1 << 15;
pub const PAIR_NUMERIC: u8 = 1;
pub const PAIR_JUST_WORKS: u8 = 2;
pub const PAIR_PASSKEY: u8 = 3;
/// What a prompt asks an app to be allowed to do, the end of "Allow Compass to …?" (Faceplate
/// os/system.js `allow`, 9 December: the phone's eight things as sentences; and the agent's two
/// screen shares). The old look prints it in its capitals.
pub fn cap_words(cap: u32) -> Option<&'static str> {
    Some(match cap {
        CAP_INSTALL_APPS => "install apps",
        CAP_NET => "use the internet",
        CAP_MIC => "use the microphone",
        CAP_CAMERA => "use the camera",
        CAP_BLUETOOTH => "use Bluetooth",
        CAP_JIT => "run code it writes",
        CAP_LLM => "use the paired agent",
        CAP_LOCATION => "use where you are",
        CAP_SCREEN_ONCE => "share this screen once",
        CAP_SCREEN_APP => "share this app's screen",
        _ => return None,
    })
}
pub fn is_screen_share_cap(cap: u32) -> bool {
    cap == CAP_SCREEN_ONCE || cap == CAP_SCREEN_APP
}

/// A button on an overlay counts only for a press that began this long
/// after the overlay appeared (and after any finger already down lifted).
pub const ARM_NS: u64 = 400_000_000;
/// A prompt's buttons need more: the press must start after this long with
/// no finger on the glass at all (since the prompt appeared, and since the
/// last touch began or ended). Someone kept tapping where ALLOW will be (a
/// "tap fast" game) never reaches it; a person who reads the prompt does.
pub const QUIET_NS: u64 = 700_000_000;

/// Taps on an overlay's buttons. A button fires when the finger lifts on the
/// button it came down on; sliding off cancels.
#[derive(Default)]
pub struct Taps {
    /// When the overlay appeared, or (`quiet`) when a finger last came down or lifted.
    since_ns: u64,
    lifted: bool,
    pub held: bool,
    press: Option<u8>,
    /// Every touch restarts the wait (prompts), not only the overlay appearing (the keypad).
    quiet: bool,
}
impl Taps {
    /// The keypad's: armed ARM_NS after it appears.
    pub fn new(now: u64, finger_down: bool) -> Taps {
        Taps { since_ns: now, lifted: !finger_down, held: finger_down, press: None, quiet: false }
    }
    /// A prompt's: armed after QUIET_NS without any touch.
    pub fn prompt(now: u64, finger_down: bool) -> Taps {
        Taps { quiet: true, ..Taps::new(now, finger_down) }
    }
    pub fn touch(&mut self, target: Option<u8>, down: bool, now: u64) -> Option<u8> {
        let wait = if self.quiet { QUIET_NS } else { ARM_NS };
        match (down, self.held) {
            (true, false) => {
                self.held = true;
                let armed = self.lifted && now.wrapping_sub(self.since_ns) >= wait;
                if self.quiet {
                    self.since_ns = now;
                }
                self.press = target.filter(|_| armed);
                None
            }
            (true, true) => {
                if target != self.press {
                    self.press = None;
                }
                None
            }
            (false, true) => {
                self.held = false;
                self.lifted = true;
                if self.quiet {
                    self.since_ns = now;
                }
                self.press.take().filter(|&p| Some(p) == target)
            }
            (false, false) => {
                self.lifted = true;
                None
            }
        }
    }
}

// ---- the keypad and the keyboard ----

pub const KEY_W: u32 = 200;
pub const KEY_H: u32 = 140;
const GAP: u32 = 20;
const PAD_X: u32 = 40;
pub const PAD_Y: u32 = 800;
/// Key codes: 0-9 are digits; these are the others; a letter or sign of
/// the keyboard is its own ASCII code (letters in lower case).
pub const DEL: u8 = 10;
pub const OK: u8 = 11;
pub const CANCEL: u8 = 12;
/// Between the digit pad and the keyboard.
pub const SWITCH: u8 = 13;
/// The next letter in upper case.
pub const SHIFT: u8 = 14;
/// On the lock screen, where CANCEL is elsewhere: type the recovery code.
pub const RECOVER: u8 = 15;
/// Under the recovery code: it was written down.
pub const NEXT: u8 = 16;
/// The bar at the foot of a page, and the page's own CANCEL above it. Neither
/// is where the pad or the keyboard has OK: a page comes up in their place
/// when the key store answers, and may meet a tap meant for it.
pub const NEXT_RECT: [u32; 4] = CANCEL_RECT;
pub const PAGE_CANCEL_RECT: [u32; 4] = [PAD_X, PAD_Y + 3 * (KEY_H + GAP), KEY_W, KEY_H];
/// The keys of a page with nothing to type: the recovery code's two, or
/// the one under a notice.
pub fn page_keys(cancel: bool) -> impl Iterator<Item = (u8, [u32; 4])> {
    [(NEXT, NEXT_RECT), (CANCEL, PAGE_CANCEL_RECT)].into_iter().take(1 + cancel as usize)
}
/// The pad's keys in screen order: 1-9, then DEL 0 OK; CANCEL is a bar
/// below, SWITCH a key above.
const ORDER: [u8; 14] = [1, 2, 3, 4, 5, 6, 7, 8, 9, DEL, 0, OK, CANCEL, SWITCH];
const CANCEL_RECT: [u32; 4] = [PAD_X, PAD_Y + 4 * (KEY_H + GAP), WIDTH - 2 * PAD_X, 100];
const SWITCH_RECT: [u32; 4] = [PAD_X + 2 * (KEY_W + GAP), 630, KEY_W, 110];

/// x, y, width, height of the n-th key of the pad (ORDER).
pub fn pad_rect(n: usize) -> [u32; 4] {
    match n {
        12 => CANCEL_RECT,
        13 => SWITCH_RECT,
        _ => {
            let (col, row) = ((n % 3) as u32, (n / 3) as u32);
            [PAD_X + col * (KEY_W + GAP), PAD_Y + row * (KEY_H + GAP), KEY_W, KEY_H]
        }
    }
}
pub fn pad_key(n: usize) -> u8 {
    ORDER[n % ORDER.len()]
}
/// The pad's keys there are (with CANCEL when `cancel`).
pub fn pad_keys(cancel: bool) -> impl Iterator<Item = usize> {
    (0..12).chain(cancel.then_some(12)).chain(core::iter::once(13))
}
pub fn pad_hit(x: i32, y: i32, cancel: bool) -> Option<u8> {
    pad_keys(cancel).find(|&n| inside(pad_rect(n), x, y)).map(pad_key)
}
fn inside(r: [u32; 4], x: i32, y: i32) -> bool {
    x >= r[0] as i32 && y >= r[1] as i32 && x < (r[0] + r[2]) as i32 && y < (r[1] + r[3]) as i32
}

/// The keyboard: digits, letters and the signs the system font has (the
/// trusted UI draws only its own font: capitals, digits, `-./:`). Letters
/// are typed in lower case, in upper case after SHIFT.
const KB_ROWS: [&[u8]; 5] = [b"1234567890", b"qwertyuiop", b"asdfghjkl", b"zxcvbnm", b"-./:"];
const KB_Y: u32 = 760;
const KB_H: u32 = 110;
const KB_PITCH: u32 = 70;
const KB_W: u32 = 64;
/// Keys of the keyboard: 43, then CANCEL and SWITCH.
pub const KB_KEYS: usize = 10 + 10 + 9 + 9 + 5;
/// The n-th key of the keyboard and where it is.
pub fn kb_key(n: usize) -> (u8, [u32; 4]) {
    let row = |r: usize, x0: u32, i: usize| -> (u8, [u32; 4]) {
        let c = KB_ROWS[r][i];
        let code = if c.is_ascii_digit() { c - b'0' } else { c };
        (code, [x0 + i as u32 * KB_PITCH, KB_Y + r as u32 * (KB_H + 10), KB_W, KB_H])
    };
    match n {
        0..=9 => row(0, 10, n),
        10..=19 => row(1, 10, n - 10),
        20..=28 => row(2, 45, n - 20),
        29 => (SHIFT, [10, KB_Y + 3 * (KB_H + 10), 99, KB_H]),
        30..=36 => row(3, 115, n - 30),
        37 => (DEL, [605, KB_Y + 3 * (KB_H + 10), 105, KB_H]),
        38..=41 => row(4, 10, n - 38),
        42 => (OK, [290, KB_Y + 4 * (KB_H + 10), 420, KB_H]),
        43 => (CANCEL, CANCEL_RECT),
        _ => (SWITCH, SWITCH_RECT),
    }
}
/// The keyboard's keys there are (with CANCEL when `cancel`).
pub fn kb_keys(cancel: bool) -> impl Iterator<Item = usize> {
    (0..KB_KEYS).chain(cancel.then_some(KB_KEYS)).chain(core::iter::once(KB_KEYS + 1))
}
pub fn kb_hit(x: i32, y: i32, cancel: bool) -> Option<u8> {
    kb_keys(cancel).map(kb_key).find(|(_, r)| inside(*r, x, y)).map(|(k, _)| k)
}

/// The prompt's buttons: Deny on the left, Allow on the right.
pub const DENY: u8 = 0;
pub const ALLOW: u8 = 1;
pub const PROMPT_Y: u32 = 520;
pub const PROMPT_H: u32 = 560;
pub fn prompt_rect(button: u8) -> [u32; 4] {
    [if button == ALLOW { 380 } else { 80 }, PROMPT_Y + PROMPT_H - 180, 260, 130]
}
pub fn prompt_hit(x: i32, y: i32) -> Option<u8> {
    [DENY, ALLOW].into_iter().find(|&b| inside(prompt_rect(b), x, y))
}
/// Studio's keys (Faceplate os/system.js `allow` and `pairPrompt`): one under the other at the
/// foot of the card, 4 apart, the one that allows first, 320 x 63 (device px: scale 2). (9 Dec) A
/// pairing's are the Allow card's own (owner-pair): Pair where Allow is, Cancel where Don't allow.
pub fn studio_rect(button: u8) -> [u32; 4] {
    let (x, y, h) = (40, 1300, 126);
    [x, if button == ALLOW { y } else { y + h + 8 }, WIDTH - 2 * x, h]
}

// The screenshot confirmation is above the outlying keypad keys and uses
// different targets from ordinary permission and pairing prompts.
pub fn snapshot_rect(button: u8) -> [u32; 4] {
    [if button == ALLOW { 80 } else { 380 }, PROMPT_Y + 160, 260, 75]
}

/// `studio`: the confirmation is Studio's card, its keys where an Allow prompt's are.
pub fn snapshot_hit(x: i32, y: i32, studio: bool) -> Option<u8> {
    [DENY, ALLOW].into_iter().find(|&b| inside(if studio { studio_rect(b) } else { snapshot_rect(b) }, x, y))
}

// ---- the passcode ----
//
// The passcode is not kept by the trusted UI. Its PBKDF2 value (kdf.rs, in
// slices) is the key block's passcode secret: Storage counts the attempt on
// the disk, then unwraps the volume key with it (services/storage/mount.rs,
// crypt/keys.rs). "Right" means "the key block opened". At boot that is what
// opens /data; after a screen lock it is checked the same way.

/// SHA-256, PBKDF2 and the wipes of Storage's crypt module, unchanged.
#[path = "../../services/storage/crypt/sha.rs"]
#[allow(dead_code)]
mod sha;
#[path = "../../services/storage/crypt/kdf.rs"]
pub mod kdf;
#[allow(unused_imports)]
pub use sha::wipe;

/// Failures before any delay (crypt/keys.rs has the same schedule).
pub const FREE_ATTEMPTS: u32 = 5;
/// A phone with a passcode locks after this long without a touch.
pub const AUTO_LOCK_NS: u64 = 300_000_000_000;
/// Seconds to wait after `failures` wrong passcodes: 0 for the first five,
/// then 30 s doubling each time, at most an hour.
pub fn backoff_secs(failures: u32) -> u64 {
    if failures < FREE_ATTEMPTS {
        0
    } else {
        (30u64 << (failures - FREE_ATTEMPTS).min(7)).min(3600)
    }
}
/// The longest passcode the pad and the keyboard take, and the shortest.
pub const MAX_LEN: usize = 32;
pub const MIN_LEN: usize = 4;

/// What Storage said about the key block.
#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub enum State {
    /// The volume is open (and a passcode given was right).
    #[default]
    Open,
    /// A passcode is set; none was given.
    Locked,
    Wrong,
    /// Nothing is checked for `wait` seconds.
    Wait,
    /// Storage cannot open the volume at all (fail closed).
    Closed,
    /// A passcode change was cut short: either passcode may be in effect.
    Unsure,
}
#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub struct Info {
    pub state: State,
    pub pin_set: bool,
    pub alnum: bool,
    pub failures: u32,
    pub iterations: u32,
    pub wait: u64,
    pub salt: [u8; 16],
    /// The key block needs the phone's key store; `hw_mac`: for a passcode
    /// given now; `hw_staged`: from the next restart on.
    pub hw: bool,
    pub hw_mac: bool,
    pub hw_staged: bool,
    /// A recovery code can open the volume.
    pub recovery: bool,
}

/// What the phone's key store gave for a passcode: the MAC, and the sealed
/// key it was made with when that was made for it.
pub struct StoreKey {
    pub mac: [u8; 32],
    pub blob: [u8; 256],
    pub len: usize,
}
impl Drop for StoreKey {
    fn drop(&mut self) {
        sha::wipe(&mut self.mac);
    }
}
pub enum StoreAnswer {
    Ready(StoreKey),
    /// It gives no answer for this many seconds.
    Wait(u64),
    /// It does not take the volume's key any more.
    Refused,
    /// It failed or did not answer.
    Failed,
}
/// Seconds between two answers of the key store (services/fingerprint/keypage.rs).
pub const STORE_SECS: u64 = 30;
pub const CODE_LEN: usize = 24;

/// A new passcode for the key block.
pub struct NewSecret {
    pub secret: [u8; 32],
    pub salt: [u8; 16],
    pub iterations: u32,
    pub alnum: bool,
}
impl Drop for NewSecret {
    fn drop(&mut self) {
        sha::wipe(&mut self.secret);
    }
}

/// Storage's key block, as the trusted UI reaches it (server.rs over IPC;
/// the host tests over a model or the shipped Storage).
pub trait Vault {
    /// Open the volume with, or check, this passcode secret.
    fn unlock(&mut self, secret: &[u8; 32]) -> Info;
    /// Set or change (`new`) or remove (None) the passcode; `old` is the
    /// current one's secret if one is set.
    fn set(&mut self, old: Option<&[u8; 32]>, new: Option<&NewSecret>) -> Info;

    // Hardware protection: a phone without a key store has none of this.

    /// Whether there is a key store, and if so whether a key that works now
    /// has been through a restart of the phone.
    fn store(&mut self) -> Option<bool> {
        None
    }
    /// Ask the key store to MAC `challenge`: with a new key (`make`), or
    /// the volume's. False: it cannot be asked.
    fn ask_store(&mut self, _make: bool, _challenge: &[u8; 32], _now: u64) -> bool {
        false
    }
    /// Its answer; None: not yet.
    fn store_answer(&mut self, _now: u64) -> Option<StoreAnswer> {
        Some(StoreAnswer::Failed)
    }
    /// `unlock` with the key store's MAC.
    fn unlock_with(&mut self, secret: &[u8; 32], _mac: &[u8; 32]) -> Info {
        self.unlock(secret)
    }
    /// `set`, under the key store's new key.
    fn set_with(&mut self, _old: Option<&[u8; 32]>, _new: &NewSecret, _key: &StoreKey) -> Info {
        Info { state: State::Closed, ..Info::default() }
    }
    /// `set`, leaving the key store out of it from now on.
    fn unprotect(&mut self, old: Option<&[u8; 32]>, new: &NewSecret) -> Info {
        self.set(old, Some(new))
    }
    /// Begin to protect the volume: the recovery code to show.
    fn stage(&mut self, _secret: &[u8; 32], _key: &StoreKey) -> (Info, [u8; CODE_LEN]) {
        (Info { state: State::Closed, ..Info::default() }, [0; CODE_LEN])
    }
    /// The code as it was typed back.
    fn keep(&mut self, _code: &[u8]) -> Info {
        Info { state: State::Closed, ..Info::default() }
    }
    /// Open the volume with a recovery code. The next `set` needs no `old`.
    fn recover(&mut self, _code: &[u8]) -> Info {
        Info { state: State::Closed, ..Info::default() }
    }
    /// PBKDF2 iterations for a new passcode, timed now.
    fn iterations(&mut self) -> u32 {
        kdf::MIN_ITERATIONS
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Stored {
    None,
    /// Storage could not open the volume: the phone stays locked (fail closed).
    Damaged,
    /// A passcode is set: the key block's salt and count, and whether it
    /// was typed on the keyboard.
    Set { salt: [u8; 16], iterations: u32, alnum: bool },
}

/// What the pad is asking for.
#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Step {
    Unlock,
    /// The current passcode, before changing it (true) or turning it off.
    Current(bool),
    New,
    Confirm,
    /// The current passcode, before hardware protection goes on or off.
    Protect(bool),
    /// The recovery code on screen, once.
    ShowCode,
    /// The code, typed back.
    TypeCode,
    /// The code in the passcode's place, on the lock screen.
    Recover,
    /// Said once, when a new passcode left hardware protection behind (a
    /// recovery the key store did not answer in, or a switch still waiting
    /// for its restart): the passcode alone protects the volume now, and
    /// the recovery code opens nothing.
    Unprotected,
}
impl Step {
    /// A recovery code is on screen or being typed.
    pub fn code(self) -> bool {
        matches!(self, Step::ShowCode | Step::TypeCode | Step::Recover)
    }
}

/// What has been typed, wiped when cleared.
#[derive(Default)]
pub struct Entry {
    d: [u8; MAX_LEN],
    pub len: usize,
}
impl Entry {
    pub fn push(&mut self, c: u8) {
        if self.len < MAX_LEN {
            self.d[self.len] = c;
            self.len += 1;
        }
    }
    pub fn get(&self) -> &[u8] {
        &self.d[..self.len.min(MAX_LEN)]
    }
    pub fn clear(&mut self) {
        sha::wipe(&mut self.d);
        self.len = 0;
    }
}

/// Things the caller must do after a key or a slice of work (bits).
/// The passcode was set, changed or removed (`is_set` says which).
pub const CHANGED: u8 = 1;
pub const UNLOCKED: u8 = 4;
pub const DONE: u8 = 8;
pub const REDRAW: u8 = 16;
/// The volume opened just now: /data can be loaded.
pub const OPENED: u8 = 32;

#[derive(Clone, Copy, PartialEq)]
enum Job {
    Verify,
    Derive,
}

/// What the key store's answer is for.
#[derive(Clone, Copy, PartialEq)]
enum Want {
    /// The volume's passcode: nothing opens without it.
    Open,
    /// The same, to finish turning protection on; it opens without.
    Finish,
    /// A new passcode under protection.
    Set,
    /// To turn protection on.
    Stage,
}

/// What runs between two keys.
enum Task {
    Stretch(kdf::Pbkdf2, Job),
    /// Waiting for the key store, with the passcode's secret.
    Store([u8; 32], Want),
    /// The code in `digits`, to Storage.
    Code,
}
impl Drop for Task {
    fn drop(&mut self) {
        if let Task::Store(secret, _) = self {
            sha::wipe(secret);
        }
    }
}

pub struct Pass {
    pub stored: Stored,
    pub locked: bool,
    /// The volume is open (its key unwrapped): /data is there.
    pub opened: bool,
    /// No attempt is checked before this (monotonic ns).
    pub not_before: u64,
    pub step: Option<Step>,
    pub digits: Entry,
    first: Entry,
    /// The keyboard is on screen, not the digit pad.
    pub keyboard: bool,
    pub shift: bool,
    pub note: &'static str,
    job: Option<Task>,
    /// A salt for a new passcode, drawn when a change starts.
    pub salt: Option<[u8; 16]>,
    /// The current passcode's secret while it is being changed.
    old: Option<[u8; 32]>,
    /// The new passcode is not digits only.
    new_alnum: bool,
    /// PBKDF2 iterations for a new passcode (kdf::iterations_for, timed on
    /// this device when a change starts).
    pub new_iterations: u32,
    /// What Storage last said of hardware protection (Info).
    pub hw: bool,
    hw_mac: bool,
    pub hw_staged: bool,
    pub recovery: bool,
    /// The recovery code while it is shown.
    code: [u8; CODE_LEN],
    /// The code opened the volume: a new passcode is asked for, no old one.
    recovered: bool,
    /// A page came up by itself, not from a key: its keys wait for a glass
    /// at rest (server.rs `work`).
    pub page_new: bool,
}

impl Pass {
    pub fn new() -> Pass {
        Pass {
            stored: Stored::None,
            locked: false,
            opened: false,
            not_before: 0,
            step: None,
            digits: Entry::default(),
            first: Entry::default(),
            keyboard: false,
            shift: false,
            note: "",
            job: None,
            salt: None,
            old: None,
            new_alnum: false,
            new_iterations: kdf::MIN_ITERATIONS,
            hw: false,
            hw_mac: false,
            hw_staged: false,
            recovery: false,
            code: [0; CODE_LEN],
            recovered: false,
            page_new: false,
        }
    }

    /// Follow what Storage said of the key block (any answer but Closed).
    fn learn(&mut self, info: &Info, now: u64) {
        // (an answer after a disk error does not take the code's way in away)
        self.recovery = info.recovery || (self.recovery && info.state == State::Unsure);
        if info.state != State::Closed {
            (self.hw, self.hw_mac, self.hw_staged) = (info.hw, info.hw_mac, info.hw_staged);
        }
        match info.state {
            State::Closed => return,
            // A damaged key block that could not be written again says
            // nothing of a passcode: the phone must still lock.
            State::Unsure if !info.pin_set && matches!(self.stored, Stored::Damaged) => return,
            State::Wrong | State::Wait => self.not_before = now + info.wait * 1_000_000_000,
            _ => {}
        }
        self.stored = if info.pin_set { Stored::Set { salt: info.salt, iterations: info.iterations, alnum: info.alnum } } else { Stored::None };
    }

    /// At start, with Storage's answer to the first UNLOCK (None: Storage
    /// has no disk at all, so nothing was ever kept). A set passcode locks
    /// the phone before /data is opened; a volume Storage cannot open keeps
    /// it locked for good (fail closed).
    pub fn boot(&mut self, info: Option<Info>, now: u64) {
        match info {
            None => {
                self.stored = Stored::None;
                self.opened = true;
            }
            Some(i) if matches!(i.state, State::Closed | State::Unsure) => {
                self.stored = Stored::Damaged;
                self.recovery = i.recovery;
                self.lock();
                self.note = self.unreadable();
                return;
            }
            Some(i) => {
                self.learn(&i, now);
                self.opened = i.state == State::Open;
                // A delay that was running starts again in full (Storage's
                // own throttle does the same).
                self.not_before = now + backoff_secs(i.failures) * 1_000_000_000;
            }
        }
        if self.lock() {
            self.keyboard = matches!(self.stored, Stored::Set { alnum: true, .. });
        }
    }

    /// The volume's key cannot be read: what is left to do.
    fn unreadable(&self) -> &'static str {
        if self.recovery { "KEY LOST - USE RECOVERY CODE" } else { "STORAGE UNREADABLE - RESTART" }
    }

    /// No touch since `last_active` for AUTO_LOCK_NS: lock. True if it locked now.
    pub fn idle(&mut self, now: u64, last_active: u64) -> bool {
        !self.locked && now.saturating_sub(last_active) >= AUTO_LOCK_NS && self.lock()
    }

    pub fn is_set(&self) -> bool {
        !matches!(self.stored, Stored::None)
    }

    /// Lock now (screen off, boot, "lock"). False if there is no passcode.
    pub fn lock(&mut self) -> bool {
        if !self.is_set() {
            return false;
        }
        if !self.locked || self.step == Some(Step::Recover) {
            self.end();
            self.locked = true;
            self.step = Some(Step::Unlock);
            self.keyboard = matches!(self.stored, Stored::Set { alnum: true, .. });
        }
        true
    }

    /// Unlock on verified biometric match (only once the volume has already
    /// been opened by passcode since boot and no passcode check/entry runs).
    pub fn biometric_unlock(&mut self) -> bool {
        if !self.locked || !self.opened || self.step != Some(Step::Unlock) || self.job.is_some() {
            return false;
        }
        self.end();
        self.locked = false;
        true
    }

    fn end(&mut self) {
        self.step = None;
        self.job = None;
        self.salt = None;
        if let Some(o) = self.old.as_mut() {
            sha::wipe(o);
        }
        self.old = None;
        sha::wipe(&mut self.code);
        self.recovered = false;
        self.digits.clear();
        self.first.clear();
        self.shift = false;
        self.note = "";
    }

    pub fn busy(&self) -> bool {
        self.job.is_some()
    }

    /// Settings asked to set or change the passcode (`salt`: fresh random
    /// bytes), or to turn it off (None).
    pub fn begin(&mut self, salt: Option<[u8; 16]>) -> bool {
        if self.locked || self.step.is_some() || matches!(self.stored, Stored::Damaged) || (salt.is_none() && !self.is_set()) {
            return false;
        }
        self.step = Some(if self.is_set() { Step::Current(salt.is_some()) } else { Step::New });
        self.keyboard = matches!(self.stored, Stored::Set { alnum: true, .. });
        self.salt = salt;
        true
    }

    /// Settings asked to turn hardware protection on, or off again.
    pub fn protect(&mut self, on: bool) -> bool {
        if self.locked || self.step.is_some() || !matches!(self.stored, Stored::Set { .. }) || on == (self.hw || self.hw_staged) {
            return false;
        }
        self.step = Some(Step::Protect(on));
        self.keyboard = matches!(self.stored, Stored::Set { alnum: true, .. });
        true
    }

    /// The recovery code, while it is on screen.
    pub fn code(&self) -> Option<&[u8; CODE_LEN]> {
        (self.step == Some(Step::ShowCode)).then_some(&self.code)
    }

    /// What the bar at the foot of the keys does now.
    pub fn foot(&self) -> Option<u8> {
        match self.step? {
            Step::Unlock => self.recovery.then_some(RECOVER),
            // (a passcode nobody knows is not left behind)
            Step::New | Step::Confirm if self.recovered => None,
            Step::Unprotected => None,
            _ => Some(CANCEL),
        }
    }

    pub fn key(&mut self, k: u8, now: u64) -> u8 {
        let Some(step) = self.step else { return 0 };
        if self.job.is_some() || ((k == CANCEL || k == RECOVER) && self.foot() != Some(k)) {
            return 0;
        }
        match k {
            RECOVER => {
                self.digits.clear();
                self.step = Some(Step::Recover);
                self.keyboard = true;
            }
            CANCEL if step == Step::Recover => {
                self.lock();
            }
            NEXT if step == Step::ShowCode => {
                self.step = Some(Step::TypeCode);
                self.keyboard = true;
            }
            NEXT if step == Step::Unprotected => {
                self.end();
                return DONE | REDRAW;
            }
            _ if step == Step::Unprotected || (step == Step::ShowCode && k != CANCEL) => return 0,
            OK if step.code() => {
                if self.digits.get().iter().filter(|&&b| b != b'-').count() != CODE_LEN {
                    self.note = "THE CODE HAS 24 CHARACTERS";
                } else {
                    self.job = Some(Task::Code);
                    self.note = "CHECKING";
                }
                return REDRAW;
            }
            0..=9 => self.digits.push(b'0' + k),
            DEL => self.digits.len = self.digits.len.saturating_sub(1),
            SWITCH => self.keyboard = !self.keyboard,
            SHIFT => self.shift = !self.shift,
            CANCEL => {
                self.end();
                return DONE | REDRAW;
            }
            OK if self.digits.len < MIN_LEN => self.note = "AT LEAST 4",
            OK => return self.submit(step, now),
            c if c.is_ascii_lowercase() || b"-./:".contains(&c) => {
                self.digits.push(if self.shift { c.to_ascii_uppercase() } else { c });
                self.shift = false;
            }
            _ => return 0,
        }
        if k != OK {
            self.note = "";
        }
        REDRAW
    }

    fn submit(&mut self, step: Step, now: u64) -> u8 {
        match step {
            Step::Unlock | Step::Current(_) | Step::Protect(_) => {
                if now < self.not_before {
                    self.digits.clear();
                    self.note = "WAIT";
                    return REDRAW;
                }
                let Stored::Set { salt, iterations, .. } = self.stored else {
                    self.digits.clear();
                    self.note = self.unreadable();
                    return REDRAW;
                };
                self.job = Some(Task::Stretch(kdf::Pbkdf2::start(self.digits.get(), &salt, iterations), Job::Verify));
                self.digits.clear();
                self.note = "CHECKING";
                REDRAW
            }
            Step::New => {
                core::mem::swap(&mut self.first, &mut self.digits);
                self.digits.clear();
                self.note = "";
                self.step = Some(Step::Confirm);
                REDRAW
            }
            Step::Confirm => {
                let matched = self.first.get() == self.digits.get();
                let salt = self.salt.take();
                match salt.filter(|_| matched) {
                    Some(s) => {
                        self.new_alnum = !self.digits.get().iter().all(u8::is_ascii_digit);
                        self.job = Some(Task::Stretch(kdf::Pbkdf2::start(self.digits.get(), &s, self.new_iterations), Job::Derive));
                        self.salt = Some(s);
                        self.note = "SAVING";
                    }
                    None => {
                        self.salt = salt;
                        self.note = if matched { "NO RANDOM SALT" } else { "DID NOT MATCH" };
                        self.step = Some(Step::New);
                    }
                }
                self.digits.clear();
                self.first.clear();
                REDRAW
            }
            Step::ShowCode | Step::TypeCode | Step::Recover | Step::Unprotected => 0,
        }
    }

    /// Up to `n` PBKDF2 iterations of a running check; when it is done,
    /// Storage's key block decides (`vault`), after the key store where one
    /// is needed.
    pub fn work(&mut self, n: u32, now: u64, vault: &mut dyn Vault) -> u8 {
        let (mut secret, what) = match self.job.as_mut() {
            None => return 0,
            Some(Task::Code) => {
                self.job = None;
                return self.code_typed(now, vault);
            }
            Some(Task::Store(..)) => return self.store_said(now, vault),
            Some(Task::Stretch(job, what)) => match job.step(n) {
                None => return 0,
                Some(secret) => (secret, *what),
            },
        };
        self.job = None;
        // Whose MAC the passcode needs now, if any.
        let want = match (what, self.step) {
            (Job::Derive, _) if self.hw => Some(Want::Set),
            (Job::Derive, _) => None,
            (_, Some(Step::Protect(true))) => Some(Want::Stage),
            _ if self.hw_mac => Some(Want::Open),
            _ if self.hw_staged && !self.opened && vault.store() != Some(false) => Some(Want::Finish),
            _ => None,
        };
        let acts = match want {
            Some(w) if vault.ask_store(matches!(w, Want::Set | Want::Stage), &kdf::challenge(&secret), now) => {
                self.job = Some(Task::Store(secret, w));
                0
            }
            Some(w) => self.with_store(&secret, w, StoreAnswer::Failed, now, vault),
            None if what == Job::Derive => self.derived(&secret, None, now, vault),
            None => self.verified(&secret, None, now, vault),
        };
        sha::wipe(&mut secret);
        acts
    }

    /// Waiting for the key store and nothing else: no slice of work helps.
    pub fn waiting(&self) -> bool {
        matches!(self.job, Some(Task::Store(..)))
    }

    fn store_said(&mut self, now: u64, vault: &mut dyn Vault) -> u8 {
        let Some(answer) = vault.store_answer(now) else { return 0 };
        let Some(Task::Store(secret, want)) = self.job.as_mut() else { return 0 };
        let (mut secret, want) = (*secret, *want);
        self.job = None;
        let acts = self.with_store(&secret, want, answer, now, vault);
        sha::wipe(&mut secret);
        acts
    }

    fn with_store(&mut self, secret: &[u8; 32], want: Want, answer: StoreAnswer, now: u64, vault: &mut dyn Vault) -> u8 {
        match (want, answer) {
            (Want::Open, StoreAnswer::Ready(k)) => {
                let acts = self.verified(secret, Some(&k.mac), now, vault);
                if self.note == "WRONG PASSCODE" {
                    // The key store gives nothing sooner.
                    self.not_before = self.not_before.max(now + STORE_SECS * 1_000_000_000);
                }
                acts
            }
            (Want::Open, StoreAnswer::Wait(s)) => {
                self.not_before = self.not_before.max(now + s.clamp(1, STORE_SECS) * 1_000_000_000);
                self.note = "TYPE IT AGAIN";
                REDRAW
            }
            (Want::Open, StoreAnswer::Refused) => {
                self.note = if self.recovery { "KEY REFUSED - USE RECOVERY CODE" } else { "KEY REFUSED - RESTART" };
                REDRAW
            }
            (Want::Open, StoreAnswer::Failed) => {
                self.note = "KEY STORE SILENT - TRY AGAIN";
                REDRAW
            }
            // It opens without: protection is finished only when the key
            // store still knows its key after a restart of the phone.
            (Want::Finish, a) => {
                let cold = vault.store() == Some(true);
                let mac = match &a {
                    StoreAnswer::Ready(k) if cold => Some(&k.mac),
                    _ => None,
                };
                self.verified(secret, mac, now, vault)
            }
            (Want::Set, StoreAnswer::Ready(k)) => self.derived(secret, Some(&k), now, vault),
            // After a recovery the phone must get a passcode, key store or not.
            (Want::Set, _) if self.recovered => self.derived(secret, None, now, vault),
            (Want::Stage, StoreAnswer::Ready(k)) => {
                let (info, mut code) = vault.stage(secret, &k);
                self.learn(&info, now);
                if info.state == State::Open {
                    self.code = code;
                    self.step = Some(Step::ShowCode);
                    self.page_new = true;
                    self.note = "";
                } else {
                    self.note = Self::refusal(info.state, self.unreadable());
                }
                sha::wipe(&mut code);
                REDRAW
            }
            (Want::Set | Want::Stage, _) => {
                // Said on the pad it happened on, which stays up.
                let set = want == Want::Set;
                self.step = Some(if set { Step::New } else { Step::Protect(true) });
                if set {
                    self.note = "KEY STORE SILENT - NOT CHANGED";
                } else {
                    self.note = "KEY STORE SILENT - TRY AGAIN";
                }
                REDRAW
            }
        }
    }
    fn refusal(state: State, other: &'static str) -> &'static str {
        match state {
            State::Wrong => "WRONG PASSCODE",
            State::Wait => "WAIT",
            _ => other,
        }
    }

    /// The recovery code was typed, back after it was shown or at the lock screen.
    fn code_typed(&mut self, now: u64, vault: &mut dyn Vault) -> u8 {
        if self.step == Some(Step::TypeCode) {
            let info = vault.keep(self.digits.get());
            self.digits.clear();
            self.learn(&info, now);
            return match info.state {
                State::Open => {
                    self.end();
                    CHANGED | DONE | REDRAW
                }
                State::Wrong => {
                    self.step = Some(Step::ShowCode);
                    self.note = "THAT WAS NOT THE CODE";
                    REDRAW
                }
                _ => {
                    self.end();
                    self.note = "CANNOT SAVE - TRY AGAIN";
                    DONE | REDRAW
                }
            };
        }
        let info = vault.recover(self.digits.get());
        if info.state != State::Open {
            self.digits.clear();
            self.note = if info.state == State::Wrong { "THAT IS NOT THE CODE" } else { "STORAGE UNREADABLE - RESTART" };
            return REDRAW;
        }
        // Open. The passcode may be forgotten and its key gone: a new one
        // now. Its salt comes from the code, which nothing else knows, and
        // the old salt: Display has no random bytes.
        let old = match self.stored {
            Stored::Set { salt, .. } => salt,
            _ => [0; 16],
        };
        let mut salt = sha::hmac(self.digits.get(), &[b"violet passcode salt v1", &old]);
        self.salt = Some(salt[..16].try_into().unwrap());
        sha::wipe(&mut salt);
        self.digits.clear();
        // (a key block that could not be read was protected: it had a code)
        self.hw |= matches!(self.stored, Stored::Damaged);
        self.hw_mac = self.hw;
        self.new_iterations = vault.iterations();
        self.recovered = true;
        self.locked = false;
        self.keyboard = false;
        self.step = Some(Step::New);
        self.note = "";
        self.not_before = 0;
        let opened = !self.opened;
        self.opened = true;
        UNLOCKED | REDRAW | if opened { OPENED } else { 0 }
    }

    /// A new passcode's secret: into the key block, with the key store's
    /// new key where the volume is protected.
    fn derived(&mut self, secret: &[u8; 32], key: Option<&StoreKey>, now: u64, vault: &mut dyn Vault) -> u8 {
        let new = NewSecret { secret: *secret, salt: self.salt.take().unwrap_or([0; 16]), iterations: self.new_iterations, alnum: self.new_alnum };
        let info = match key {
            Some(k) => vault.set_with(self.old.as_ref(), &new, k),
            None if self.hw => vault.unprotect(self.old.as_ref(), &new),
            None => vault.set(self.old.as_ref(), Some(&new)),
        };
        let had = self.hw || self.hw_staged;
        self.learn(&info, now);
        let lost = had && !self.hw && !self.hw_staged;
        self.end();
        match info.state {
            State::Open if lost => {
                self.step = Some(Step::Unprotected);
                self.page_new = true;
                CHANGED | REDRAW
            }
            State::Open => CHANGED | DONE | REDRAW,
            State::Unsure => {
                self.note = "CHANGE NOT SURE - TRY BOTH";
                CHANGED | DONE | REDRAW
            }
            _ => {
                self.note = "CANNOT SAVE - TRY AGAIN";
                DONE | REDRAW
            }
        }
    }

    /// The passcode typed for the lock screen or before a change.
    fn verified(&mut self, secret: &[u8; 32], mac: Option<&[u8; 32]>, now: u64, vault: &mut dyn Vault) -> u8 {
        let info = match mac {
            Some(m) => vault.unlock_with(secret, m),
            None => vault.unlock(secret),
        };
        self.learn(&info, now);
        match info.state {
            State::Open => {}
            State::Wrong => {
                self.note = "WRONG PASSCODE";
                return REDRAW;
            }
            State::Wait => {
                self.note = "WAIT";
                return REDRAW;
            }
            _ => {
                self.note = self.unreadable();
                return REDRAW;
            }
        }
        self.note = "";
        match self.step {
            Some(Step::Current(true)) => {
                self.old = Some(*secret);
                self.step = Some(Step::New);
                REDRAW
            }
            Some(step @ (Step::Current(false) | Step::Protect(false))) => {
                let off = match (step, self.stored) {
                    // The same passcode again, without the key store.
                    (Step::Protect(_), Stored::Set { salt, iterations, alnum }) => vault.unprotect(Some(secret), &NewSecret { secret: *secret, salt, iterations, alnum }),
                    _ => vault.set(Some(secret), None),
                };
                self.learn(&off, now);
                self.end();
                if off.state == State::Open {
                    CHANGED | DONE | REDRAW
                } else {
                    self.note = "CANNOT SAVE - TRY AGAIN";
                    DONE | REDRAW
                }
            }
            _ => {
                self.end();
                self.locked = false;
                let opened = !self.opened;
                self.opened = true;
                UNLOCKED | REDRAW | if opened { OPENED } else { 0 }
            }
        }
    }

    /// What the passcode being typed is for, on Display's own word: the
    /// Open Runtime says which pad to raise, and the pads look alike.
    pub fn purpose(&self) -> &'static str {
        match self.step {
            Some(Step::Current(true)) => "TO CHANGE THE PASSCODE",
            Some(Step::Current(false)) => "TO TURN THE PASSCODE OFF",
            Some(Step::Protect(true)) => "TO TURN HARDWARE PROTECTION ON",
            Some(Step::Protect(false)) => "TO TURN HARDWARE PROTECTION OFF",
            _ => "ON THE SYSTEM KEYPAD",
        }
    }
    pub fn title(&self) -> &'static str {
        match self.step {
            Some(Step::Unlock) => "LOCKED",
            Some(Step::Current(_) | Step::Protect(_)) => "CURRENT PASSCODE",
            Some(Step::ShowCode | Step::Recover) => "RECOVERY CODE",
            Some(Step::TypeCode) => "TYPE THE CODE",
            Some(Step::New) => "NEW PASSCODE",
            Some(Step::Unprotected) => "PROTECTION IS OFF",
            Some(Step::Confirm) => "CONFIRM PASSCODE",
            None => "",
        }
    }
}

// ---- secure prompts ----
//
// Which answer is kept, for whom and for how long is the Open Runtime's
// (sysui.rs `Consent`, policy.rs): it asks Display to put a prompt up for
// the app in front. Display draws it, owns its touches, and hands back only
// the user's answer.

/// The longest app name a prompt or the band shows.
pub const TITLE: usize = 24;
/// The longest reason a prompt gives, and the longest name of a picture (runtime/open/sysui.rs
/// `manifest_why`, protocol SCREEN_PROMPT_WHY).
pub const WHY: usize = 96;
pub const PICTURE_NAME: usize = 16;

/// What a prompt says besides its title, as the Open Runtime gives it just before the prompt
/// (SCREEN_PROMPT_WHY): the name of the app's picture and why it asks, in Studio's type's codes
/// (printable ASCII, 0x92 ’ and 0xb7 ·; anything else is left out).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Words {
    pub pid: u32,
    pub picture: [u8; PICTURE_NAME],
    pub picture_len: usize,
    pub why: [u8; WHY],
    pub why_len: usize,
}
impl Words {
    pub const NONE: Words = Words { pid: 0, picture: [0; PICTURE_NAME], picture_len: 0, why: [0; WHY], why_len: 0 };
    /// Piece `k` of SCREEN_PROMPT_WHY for app `pid`: 0 the picture's name (and the words start
    /// afresh), 1, 2 and 3 why's 32-byte pieces in turn; a piece for another app, or out of
    /// turn, is not taken.
    pub fn take(&mut self, pid: u32, k: u32, data: &[u8; 32]) -> bool {
        let text = &data[..data.iter().position(|&b| b == 0).unwrap_or(32)];
        if k == 0 {
            *self = Words::NONE;
            self.pid = pid;
            for &b in text.iter().take(PICTURE_NAME) {
                if b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'_' {
                    self.picture[self.picture_len] = b;
                    self.picture_len += 1;
                }
            }
            return true;
        }
        if pid == 0 || pid != self.pid || k > 3 || self.why_len > (k as usize - 1) * 32 {
            return false;
        }
        self.why_len = self.why_len.max((k as usize - 1) * 32).min(WHY);
        for &b in text {
            if self.why_len < WHY && ((0x20..0x7f).contains(&b) || b == 0x92 || b == 0xb7) {
                self.why[self.why_len] = b;
                self.why_len += 1;
            }
        }
        true
    }
}

/// A prompt as Display shows it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Ask {
    pub pid: u32,
    /// One of the CAP_* bits.
    pub cap: u32,
    pub title: [u8; TITLE],
    pub len: usize,
    /// Not from the boot image: whatever title it chose, it is marked.
    pub installed: bool,
    /// CAP_PAIR: the six digits (ASCII; zeros for none) and which prompt (PAIR_*).
    pub code: [u8; 6],
    pub kind: u8,
    /// Who asked: 0 the Open Runtime, or the badge of the component that
    /// did (the Bluetooth service's pairing prompt). Only the asker may
    /// withdraw it, and its answer goes to the asker alone.
    pub by: u32,
    /// The app's picture and why it asks (Studio's prompts).
    pub words: Words,
}
impl Ask {
    /// The app's name as it may be drawn: the system font's letters only.
    pub fn new(pid: u32, cap: u32, name: &[u8], installed: bool) -> Ask {
        let mut title = [0u8; TITLE];
        let mut len = 0;
        for &b in name.iter().take_while(|&&b| b != 0).take(TITLE) {
            // (small letters kept for Studio's prompts; the old look prints capitals)
            title[len] = if b.is_ascii_lowercase() { b } else { clean(b) };
            len += 1;
        }
        Ask { pid, cap, title, len, installed, code: [0; 6], kind: 0, by: 0, words: Words::NONE }
    }
    /// A pairing prompt: the device's name, the digits and which prompt.
    pub fn pair(pid: u32, name: &[u8], code: &[u8], kind: u8) -> Ask {
        let mut a = Ask::new(pid, CAP_PAIR, name, false);
        for (d, &c) in a.code.iter_mut().zip(code) {
            *d = if c.is_ascii_digit() { c } else { 0 };
        }
        a.kind = if matches!(kind, PAIR_NUMERIC | PAIR_JUST_WORKS | PAIR_PASSKEY) { kind } else { PAIR_JUST_WORKS };
        a
    }
    pub fn title(&self) -> &[u8] {
        &self.title[..self.len.min(TITLE)]
    }
    /// Why the app asks, in its own words (empty: it gave none).
    pub fn why(&self) -> &[u8] {
        &self.words.why[..self.words.why_len.min(WHY)]
    }
    /// The name of the app's picture, if it was given one.
    pub fn picture(&self) -> Option<&[u8]> {
        (self.words.picture_len > 0).then(|| &self.words.picture[..self.words.picture_len.min(PICTURE_NAME)])
    }
}
/// A byte as the trusted UI draws it: capitals, digits, space and `-./:`.
pub fn clean(b: u8) -> u8 {
    let b = b.to_ascii_uppercase();
    if b.is_ascii_uppercase() || b.is_ascii_digit() || b" -./:".contains(&b) {
        b
    } else {
        b' '
    }
}

// ---- what the screen shows ----

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Mode {
    App = 0,
    Lock = 1,
    Entry = 2,
    Prompt = 3,
}
impl Mode {
    pub fn from(n: u32) -> Mode {
        match n & 3 {
            1 => Mode::Lock,
            2 => Mode::Entry,
            3 => Mode::Prompt,
            _ => Mode::App,
        }
    }
}

pub struct Ui {
    pub pass: Pass,
    /// The prompt up, if any.
    pub prompt: Option<Ask>,
    /// A separate consent sheet that temporarily covers even the lock UI.
    pub snapshot_prompt: bool,
    /// The user's last answer (pid, allowed), until the Open Runtime takes it,
    /// and who asked for that prompt (Ask `by`).
    pub answer: Option<(u32, bool)>,
    pub answer_by: u32,
    pub answer_cap: u32,
    pub taps: Taps,
    /// The overlay `taps` was armed for (`arm`, when it is drawn).
    armed: Mode,
    /// Prompts in Studio (the Open Runtime's SYNC: the look's `form`).
    pub studio: bool,
}

/// What the band shows, to redraw it when any of it changes: the overlay,
/// the app in front (its pid and its program, which an in-place execve
/// changes under the same pid), and the MIC and CAM indicators.
pub fn band_key(mode: Mode, pid: u32, path: &[u8], indicators: u32) -> [u32; 4] {
    let hash = path.iter().fold(0x811c_9dc5u32, |h, &b| (h ^ b as u32).wrapping_mul(0x0100_0193));
    [mode as u32 + 1, pid, indicators, hash]
}

impl Ui {
    pub fn new() -> Ui {
        Ui { pass: Pass::new(), prompt: None, snapshot_prompt: false, answer: None, answer_by: 0, answer_cap: 0, taps: Taps::default(), armed: Mode::App, studio: false }
    }
    /// The overlay now up has just been drawn: its buttons arm from `now`.
    /// `held`: a finger is on the glass.
    pub fn arm(&mut self, now: u64, held: bool) {
        self.armed = self.mode();
        self.taps = if self.armed == Mode::Prompt { Taps::prompt(now, held) } else { Taps::new(now, held) };
    }
    pub fn mode(&self) -> Mode {
        if self.snapshot_prompt {
            Mode::Prompt
        } else {
            self.underlying_mode()
        }
    }
    pub fn underlying_mode(&self) -> Mode {
        if self.pass.locked {
            Mode::Lock
        } else if self.pass.step.is_some() {
            Mode::Entry
        } else if self.prompt.is_some() {
            Mode::Prompt
        } else {
            Mode::App
        }
    }
    /// The Open Runtime asks for a prompt for the app in front. Refused
    /// while the phone is locked or the passcode pad is up, for a
    /// capability no prompt asks for, and while another app's is up.
    pub fn ask(&mut self, a: Ask) -> bool {
        let known = cap_words(a.cap).is_some() || a.cap == CAP_PAIR;
        if self.pass.locked || self.pass.step.is_some() || !known || a.pid == 0 {
            return false;
        }
        match &self.prompt {
            Some(p) if p.pid != a.pid || p.cap != a.cap || p.by != a.by => false,
            _ => {
                self.prompt = Some(a);
                true
            }
        }
    }
    /// The asking app went away or left the front (pid 0: whoever asked):
    /// no answer is kept. Only the Open Runtime's prompts (Ask `by` 0); the
    /// Bluetooth service's goes with `withdraw_by`.
    pub fn withdraw(&mut self, pid: u32) -> bool {
        let gone = self.prompt.as_ref().is_some_and(|p| p.by == 0 && (p.pid == pid || pid == 0));
        if gone {
            self.prompt = None;
        }
        gone
    }
    /// The prompt `by` asked for, if it is up, goes.
    pub fn withdraw_by(&mut self, by: u32) -> bool {
        let gone = self.prompt.as_ref().is_some_and(|p| p.by == by);
        if gone {
            self.prompt = None;
        }
        gone
    }
    /// A real touch while an overlay is up. Returns the pass bits, with
    /// REDRAW and DONE also for a prompt answered.
    pub fn touch(&mut self, x: i32, y: i32, down: bool, now: u64) -> u8 {
        let mode = self.mode();
        let foot = self.pass.foot();
        let target = match mode {
            Mode::Lock | Mode::Entry if matches!(self.pass.step, Some(Step::ShowCode | Step::Unprotected)) => page_keys(foot.is_some()).find(|(_, r)| inside(*r, x, y)).map(|(k, _)| k),
            Mode::Lock | Mode::Entry => {
                let hit = if self.pass.keyboard { kb_hit(x, y, foot.is_some()) } else { pad_hit(x, y, foot.is_some()) };
                if hit == Some(CANCEL) { foot } else { hit }
            }
            Mode::Prompt => match self.prompt {
                Some(_) if self.studio => [DENY, ALLOW].into_iter().find(|&b| inside(studio_rect(b), x, y)),
                _ => prompt_hit(x, y),
            },
            Mode::App => return 0,
        };
        // An overlay raised since the last was armed (and not drawn yet):
        // no button counts until it is shown and armed (`arm`); only the
        // finger is followed, so a press already down must lift first.
        if mode != self.armed {
            self.taps = Taps::new(now, down);
            return 0;
        }
        let Some(hit) = self.taps.touch(target, down, now) else { return 0 };
        let acts = if mode == Mode::Prompt {
            if let Some(p) = self.prompt.take() {
                self.answer = Some((p.pid, hit == ALLOW));
                self.answer_by = p.by;
                self.answer_cap = p.cap;
            }
            REDRAW | DONE
        } else {
            self.pass.key(hit, now)
        };
        // Closed: whatever comes up next is armed afresh.
        if self.mode() != mode {
            self.armed = Mode::App;
        }
        acts
    }
}

/// A number in decimal into `out` (no formatting code).
pub fn dec(mut n: u64, out: &mut [u8; 20]) -> &[u8] {
    let mut at = 20;
    loop {
        at -= 1;
        out[at] = b'0' + (n % 10) as u8;
        n /= 10;
        if n == 0 || at == 0 {
            break;
        }
    }
    &out[at..]
}
