//! Display as the phone has it: the shipped compositor and trusted system UI
//! (system/compositor: server.rs, trusted.rs, ui.rs, scene.rs, display.rs,
//! blit.rs), unchanged, over a fake board: scanout and the Open Runtime's
//! surface as arrays, the touch controller's state (what Touch would sample),
//! the system font, and the page Display shares with Storage, served by the
//! shipped Storage as Display's (crate::storage `serve_display`, mount.rs
//! `may`). The Open Runtime reaches it the way the phone's does: a call on
//! its Display capability (kernel::ipc, slot SLOT_DISPLAY), badged as the
//! Open Runtime; Runtime's worker blanks the screen with POWER 1.
use crate::kernel::clock;
use crate::protocol::*;
use std::cell::RefCell;
use std::collections::VecDeque;

#[path = "../../system/compositor/blit.rs"]
pub mod blit;
#[path = "../../system/compositor/display.rs"]
pub mod display;
#[path = "../../system/compositor/planes.rs"]
pub mod planes;
#[path = "../../system/compositor/scene.rs"]
pub mod scene;
#[path = "../../system/compositor/trusted.rs"]
pub mod trusted;
#[path = "../../system/compositor/ui.rs"]
pub mod ui;
#[path = "../../system/compositor/server.rs"]
pub mod server;

use display::{Hardware, CLASSIC_W, PIXELS, TAIL_WORDS};
use scene::{Rect, W};

/// runtime/open/sys.rs SLOT_DISPLAY: the Open Runtime's capability to Display.
pub const SLOT_DISPLAY: u32 = 14;

/// The phone's hardware key store behind the shipped page
/// (services/fingerprint/keypage.rs), as Display sees it: its answers are
/// the page's, its secret never leaves it. It belongs to the phone, not to a
/// boot: `World::reboot` keeps it, `set_key_store` gives the phone one.
#[derive(Clone)]
pub struct KeyStore {
    pub phone: [u8; 32],
    /// This is the key service's first life since the phone started.
    pub cold: bool,
    /// It answers nothing at all.
    pub silent: bool,
    /// It takes no key it made before (other firmware).
    pub refuses: bool,
    pub made: u32,
    pub used_ns: Option<u64>,
    pub uses: u32,
}
impl KeyStore {
    pub fn new(phone: u8) -> KeyStore {
        KeyStore { phone: [phone; 32], cold: true, silent: false, refuses: false, made: 0, used_ns: None, uses: 0 }
    }
    fn mac(&self, parts: &[&[u8]]) -> [u8; 32] {
        crate::storage::crypt::hmac(&self.phone, parts)
    }
    /// The service's side of the page (services/fingerprint/process.rs).
    fn serve(&mut self, page: &server::keypage::Page) {
        use server::keypage::*;
        page.announce(true, self.cold);
        if self.silent {
            return;
        }
        let Some(r) = page.take() else { return };
        let now = clock::now_ns();
        let mut a = Answer::fail(FAILED);
        let mut blob = r.blob[..r.len].to_vec();
        if r.op == MAKE {
            self.made += 1;
            blob = [&self.made.to_le_bytes()[..], &[0x5e; 154]].concat();
            let seal = self.mac(&[b"seal", &blob]);
            blob.extend(seal);
            self.used_ns = None;
        }
        let (body, seal) = blob.split_at(blob.len().saturating_sub(32));
        if r.op == 0 {
            // Withdrawn: FAILED.
        } else if self.refuses && r.op == USE || seal != self.mac(&[b"seal", body]) {
            a.status = REFUSED;
        } else if let Some(left) = self.used_ns.map(|t| (INTERVAL as u64 * 1_000_000_000).saturating_sub(now - t)).filter(|&l| l > 0) {
            a.status = TOO_SOON;
            a.wait = left.div_ceil(1_000_000_000) as u32;
        } else {
            a.status = DONE;
            a.mac = self.mac(&[&blob, &r.message]);
            self.used_ns = Some(now);
            self.uses += 1;
            if r.op == MAKE {
                a.blob[..blob.len()].copy_from_slice(&blob);
                a.len = blob.len();
            }
        }
        page.answer(r.seq, &a);
    }
}
thread_local!(static KEY_STORE: RefCell<Option<KeyStore>> = const { RefCell::new(None) });
pub fn set_key_store(k: Option<KeyStore>) {
    KEY_STORE.with(|s| *s.borrow_mut() = k);
}
pub fn key_store<R>(f: impl FnOnce(&mut KeyStore) -> R) -> R {
    KEY_STORE.with(|s| f(s.borrow_mut().as_mut().expect("the phone has a key store")))
}

pub struct Board {
    /// Scanout: the frame, then the tail words.
    pub screen: Vec<u32>,
    /// The Open Runtime's surfaces (sys.rs FRAMEBUFFER and FRAMEBUFFER1 on
    /// the phone). The World's present draws into `surface` alone and hands
    /// it over as surface 0; scenarios/swap.rs draws into both.
    pub surface: Vec<u32>,
    pub surface1: Vec<u32>,
    /// The handset's hardware layer (planes.rs), when a scenario gives the
    /// board one: the rows and the surface it shows, and whether Display
    /// asked for the end of the panel's frame.
    pub layer_capable: bool,
    pub layer: Option<Rect>,
    pub layer_buf: usize,
    pub frame_wanted: bool,
    /// Where a finger is on the glass now.
    pub finger: Option<(i32, i32)>,
    /// Multi-touch snapshot override when set (None delegates to `self.sample()`).
    pub mt_sample: Option<server::TouchSample>,
    /// Touch's interrupt ring (the handset's): reports not yet read.
    pub ring: VecDeque<(i32, i32, bool)>,
    pub ring_live: bool,
    /// Display said a recovery code was coming, with none on the screen yet.
    pub code_coming: bool,
    window: Vec<u8>,
    key_page: Vec<u32>,
}

impl Hardware for Board {
    fn classic_row(&mut self, _client: u32, _y: usize, out: &mut [u32; CLASSIC_W]) {
        out.fill(0);
    }
    fn scanout(&mut self) -> &mut [u32] {
        &mut self.screen
    }
    fn ticks(&mut self) -> u32 {
        (clock::now_ns() / 1000) as u32
    }
    fn ticks_per_ms(&mut self) -> u32 {
        1000
    }
    fn open_rows(&mut self, buf: usize, r: Rect) {
        for y in r.y0..r.y1 {
            let (a, b) = ((y * W + r.x0) as usize, (y * W + r.x1) as usize);
            let src = if buf == 1 { &self.surface1 } else { &self.surface };
            self.screen[a..b].copy_from_slice(&src[a..b]);
        }
    }
    fn open_surface(&mut self, buf: usize) -> Option<&[u32]> {
        self.layer_capable.then_some(if buf == 1 { &self.surface1 } else { &self.surface })
    }
    fn has_open_layer(&mut self) -> bool {
        self.layer_capable
    }
    fn open_layer(&mut self, rows: Option<Rect>, buf: usize) -> bool {
        assert!(self.layer_capable);
        assert!(rows.is_none() || self.layer.is_none() || self.frame_wanted, "the layer changed surfaces mid-frame");
        self.layer = rows;
        self.layer_buf = buf;
        true
    }
    fn want_frame_done(&mut self, on: bool) {
        self.frame_wanted = on;
    }
    fn glyph(&self, c: u8) -> Option<[u8; 5]> {
        font().iter().find(|(a, _)| *a == c).map(|(_, g)| *g)
    }
}

impl server::Board for Board {
    fn now_ns(&mut self) -> u64 {
        clock::now_ns()
    }
    fn code_coming(&mut self) {
        self.code_coming = true;
    }
    fn ring_next(&mut self) -> Option<(i32, i32, bool)> {
        self.ring.pop_front()
    }
    fn ring_live(&mut self) -> bool {
        self.ring_live
    }
    fn sample(&mut self) -> Option<(i32, i32, bool)> {
        Some(match self.finger {
            Some((x, y)) => (x, y, true),
            // QEMU's controller reports a lift at 0, 0.
            None => (0, 0, false),
        })
    }
    fn sample_multi(&mut self) -> Option<server::TouchSample> {
        if let Some(s) = self.mt_sample {
            return Some(s);
        }
        let (x, y, down) = self.sample()?;
        let mut s = server::TouchSample { x, y, down, any_down: down, primary_id: 0, count: usize::from(down), slots: [server::TouchSlot::default(); TOUCH_SLOTS] };
        if down {
            s.slots[0] = server::TouchSlot { id: 0, x, y, ev: 2, p: 0, down: true };
        }
        Some(s)
    }
    fn key_window(&mut self) -> &mut [u8] {
        &mut self.window
    }
    fn key_send(&mut self, len: usize) -> u32 {
        crate::storage::serve_display(&mut self.window, len)
    }
    fn key_page(&mut self) -> Option<server::keypage::Page> {
        KEY_STORE.with(|s| {
            let mut s = s.borrow_mut();
            let store = s.as_mut()?;
            // Safety: one page, Display's and the key store's here, as long as the board.
            let page = unsafe { server::keypage::Page::new(self.key_page.as_mut_ptr().cast()) };
            store.serve(&page);
            Some(page)
        })
    }
    fn kdf_iterations(&mut self) -> u32 {
        // The phone times kdf::PROBE iterations on its clock; this clock
        // stands still, so the key block's least count.
        1000
    }
}

/// The system font (src/glyphs.h), as the image build reads it.
fn font() -> &'static [(u8, [u8; 5])] {
    use std::sync::OnceLock;
    static FONT: OnceLock<Vec<(u8, [u8; 5])>> = OnceLock::new();
    FONT.get_or_init(|| {
        let h = include_str!("../../src/glyphs.h");
        let start = h.find("alphabet[] = \"").unwrap() + 14;
        let alphabet: Vec<u8> = h[start..].bytes().take_while(|&b| b != b'"').collect();
        let rows: Vec<[u8; 5]> = h
            .split('{')
            .skip(1)
            .filter_map(|part| {
                let nums: Vec<u8> = part.split('}').next()?.split(',').filter_map(|n| n.trim().parse().ok()).collect();
                (nums.len() == 5).then(|| [nums[0], nums[1], nums[2], nums[3], nums[4]])
            })
            .collect();
        alphabet.into_iter().zip(rows).collect()
    })
}

thread_local!(static DISPLAY: RefCell<Option<(server::Display, Board)>> = const { RefCell::new(None) });

/// Display starts with the phone (a boot: nothing of the last one is kept),
/// behind the Open Runtime's capability.
pub fn start() {
    // The secure world starts again too, and its clock with it.
    KEY_STORE.with(|s| {
        if let Some(k) = s.borrow_mut().as_mut() {
            k.used_ns = None;
        }
    });
    let board = Board {
        screen: vec![0; PIXELS + TAIL_WORDS],
        surface: vec![0; PIXELS],
        surface1: vec![0; PIXELS],
        layer_capable: false,
        layer: None,
        layer_buf: 0,
        frame_wanted: false,
        finger: None,
        mt_sample: None,
        ring: VecDeque::new(),
        ring_live: false,
        code_coming: false,
        window: vec![0; 4096],
        key_page: vec![0; 1024],
    };
    DISPLAY.with(|d| *d.borrow_mut() = Some((server::Display::new(), board)));
    crate::kernel::ipc::serve(SLOT_DISPLAY, |m| with(|d, b| d.call(b, server::OPEN, m)));
}
pub fn with<R>(f: impl FnOnce(&mut server::Display, &mut Board) -> R) -> R {
    DISPLAY.with(|d| {
        let mut d = d.borrow_mut();
        let (display, board) = d.as_mut().expect("Display runs");
        f(display, board)
    })
}
/// Runtime's worker blanks the screen before it goes off (lanes.rs, lane 8).
pub fn blank() {
    with(|d, b| d.call(b, server::RUNTIME_BADGE, Message::new(EXECUTE, POWER, 1)));
}
/// What the panel shows at (x, y): scanout, or a surface where the hardware
/// layer is on.
pub fn pixel(x: usize, y: usize) -> u32 {
    with(|_, b| match b.layer {
        Some(r) if r.contains(x as i32, y as i32) => if b.layer_buf == 1 { b.surface1[y * W as usize + x] } else { b.surface[y * W as usize + x] },
        _ => b.screen[y * W as usize + x],
    })
}
