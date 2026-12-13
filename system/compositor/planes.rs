//! Hardware layers: when the Open Runtime's surface may be scanned by the
//! display engine itself instead of being copied into scanout, and how a
//! layer of the handset's display engine (MediaTek DISP_OVL0) is set up for
//! it. Plain Rust with no hardware in it: Display (services/display) does
//! the register writes, the host tests check the rules.
//!
//! The rule is the copy's rule (scene.rs `client_region`): the layer shows
//! the client's rows only, never the band's, only while the Open Runtime is
//! in front at its own scale, the screen is on and nothing of the system
//! covers it. Scanout, which Display alone writes, is the layer under it;
//! with the layer off the panel shows scanout alone, as before.
use super::scene::{Rect, Scene, W};

/// The rows of the screen the Open Runtime's surface may be shown on as a
/// hardware layer now, or None: `client` must be in front, unscaled, the
/// screen on and uncovered.
pub fn open_layer_rows(scene: &Scene, client: u32) -> Option<Rect> {
    if client == 0 || scene.front() != client || scene.scale() != (1, 1) || scene.covered() || !scene.is_on() {
        return None;
    }
    let r = scene.client_region();
    (!r.is_empty() && r.x0 == 0 && r.x1 == W).then_some(r)
}

/// First row that needs clearing when the alpha plane grows. Before painting,
/// only the current front is authoritative. The other buffer may still contain
/// an older, taller overlay. Once scanout_wrote marks the back dirty, the rows
/// prepared there this frame must survive the second sync at commit. Arming a
/// flip clears dirty, and writing an opaque screen resets its clean height.
pub fn alpha_clear_start(band: u32, front_clean: u32, back_clean: u32, dirty: bool) -> u32 {
    band.max(front_clean).max(if dirty { back_clean } else { 0 })
}

/// Whether DISP_OVL0 is Display's to write (services/display/process.rs
/// `probe`): from the supervisor's record of the M4U, on a page Display maps
/// read-only (supervisor.c `m4u_state`: PT_BASE, the protect page, the
/// display ports translated), and larb0's four display ports as Display
/// reads them. The supervisor maps DISP_OVL0 writable only when all four
/// translate through its table (0xf); anything less and Display never
/// writes it and copies the Open Runtime's rows instead, so a layer address
/// can never read memory outside the table.
pub fn confined(record: [u32; 3], larb_ports: [u32; 4]) -> bool {
    record[0] != 0 && record[1] != 0 && record[2] == 0xf && larb_ports.iter().all(|p| p & 1 == 1)
}

/// DISP_OVL0's registers (MT6765: four layers, layer 0 at the bottom; the
/// layout of MT8183's in Linux's drm/mediatek mtk_disp_ovl.c).
pub mod ovl {
    pub const LAYERS: usize = 4;
    pub const EN: usize = 0x00c;
    pub const ROI_SIZE: usize = 0x020;
    /// Bit n: layer n is blended.
    pub const SRC_CON: usize = 0x02c;
    pub const fn con(n: usize) -> usize {
        0x030 + 0x20 * n
    }
    pub const fn srckey(n: usize) -> usize {
        0x034 + 0x20 * n
    }
    /// Height << 16 | width, in pixels.
    pub const fn src_size(n: usize) -> usize {
        0x038 + 0x20 * n
    }
    /// Where on the screen the layer starts: y << 16 | x.
    pub const fn offset(n: usize) -> usize {
        0x03c + 0x20 * n
    }
    /// Bytes per source row (low 16 bits).
    pub const fn pitch(n: usize) -> usize {
        0x044 + 0x20 * n
    }
    pub const fn clip(n: usize) -> usize {
        0x04c + 0x20 * n
    }
    /// Bit 0: the layer's memory reader runs.
    pub const fn rdma_ctrl(n: usize) -> usize {
        0x0c0 + 0x20 * n
    }
    pub const fn rdma_gmc(n: usize) -> usize {
        0x0c8 + 0x20 * n
    }
    /// The reader's FIFO (size in bits 16-27); the bootloader sets it for
    /// the layers it uses.
    pub const fn rdma_fifo(n: usize) -> usize {
        0x0d0 + 0x20 * n
    }
    /// The physical address of the layer's first pixel.
    pub const fn addr(n: usize) -> usize {
        0xf40 + 0x20 * n
    }
    /// CON: alpha blending on.
    pub const CON_AEN: u32 = 1 << 8;
}

/// The engine as Display finds it at start, read back: the ROI, which layers
/// are on, layer 0 (which shows scanout) and every layer's address.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Engine {
    pub en: u32,
    pub roi: u32,
    pub src_con: u32,
    pub con0: u32,
    pub srckey0: u32,
    pub size0: u32,
    pub offset0: u32,
    pub pitch0: u32,
    pub rdma0: u32,
    pub gmc0: u32,
    pub fifo0: u32,
    /// Each layer's ADDR: layer 0's is scanout.
    pub addr: [u32; ovl::LAYERS],
}

impl Engine {
    pub fn read(r: &mut impl FnMut(usize) -> u32) -> Engine {
        use ovl::*;
        Engine {
            en: r(EN),
            roi: r(ROI_SIZE),
            src_con: r(SRC_CON),
            con0: r(con(0)),
            srckey0: r(srckey(0)),
            size0: r(src_size(0)),
            offset0: r(offset(0)),
            pitch0: r(pitch(0)),
            rdma0: r(rdma_ctrl(0)),
            gmc0: r(rdma_gmc(0)),
            fifo0: r(rdma_fifo(0)),
            addr: [r(addr(0)), r(addr(1)), r(addr(2)), r(addr(3))],
        }
    }

    /// The layers (a mask; never layer 0) that are on and read memory in
    /// `pa..pa + bytes`: ones an earlier Display turned on for the Open
    /// Runtime's surface. The supervisor restarts every process after a
    /// fault or a catalog update and leaves the engine as it was, so such a
    /// layer would go on showing the surface over the lock screen and the
    /// prompts the new Display draws in scanout.
    pub fn left_on(&self, pa: u32, bytes: u32) -> u32 {
        (1..ovl::LAYERS)
            .filter(|&n| self.src_con & (1 << n) != 0 && self.addr[n].wrapping_sub(pa) < bytes)
            .fold(0, |m, n| m | 1 << n)
    }

    /// The writes that turn off every layer `left_on` names (SRC_CON first,
    /// then their readers), and the engine as it reads after them.
    pub fn reclaim(&self, pa: u32, bytes: u32) -> (Engine, Program) {
        let stale = self.left_on(pa, bytes);
        let mut p = Program::default();
        if stale != 0 {
            p.push(ovl::SRC_CON, self.src_con & !stale);
            for n in (1..ovl::LAYERS).filter(|&n| stale & (1 << n) != 0) {
                p.push(ovl::rdma_ctrl(n), 0);
            }
        }
        (Engine { src_con: self.src_con & !stale, ..*self }, p)
    }

    /// The layer for the Open Runtime, if the engine is as expected: running,
    /// a w x h ROI, layer 0 on and showing scanout (`scanout_pa`) whole, w
    /// pixels of 4 bytes a row. The highest layer that is off, so it goes
    /// over scanout and over whatever else the bootloader left on. Display
    /// asks this of the engine after `reclaim`, so a layer an earlier
    /// Display left on is free again (layer 3, on the handset).
    pub fn free_layer(&self, scanout_pa: u32, w: u32, h: u32) -> Option<usize> {
        let ok = self.en & 1 != 0
            && self.roi == (h << 16 | w)
            && self.src_con & 1 != 0
            && self.rdma0 & 1 != 0
            && self.addr[0] == scanout_pa
            && self.size0 == (h << 16 | w)
            && self.offset0 == 0
            && self.pitch0 & 0xffff == w * 4;
        if !ok {
            return None;
        }
        (1..ovl::LAYERS).rev().find(|&n| self.src_con & (1 << n) == 0)
    }

    /// The writes, in order, that show rows `rows` of a surface at physical
    /// `surface_pa` (scanout's size and format) on layer `n`, over the same
    /// rows of the screen; or, with None, that turn layer `n` off.
    /// `src_con_now` is SRC_CON as it reads now. The layer copies layer 0's
    /// format, reader settings and pitch, and is opaque. Layer 0 is never
    /// written.
    pub fn program(&self, n: usize, rows: Option<Rect>, surface_pa: u32, src_con_now: u32) -> Program {
        use ovl::*;
        let mut p = Program::default();
        if n == 0 || n >= LAYERS {
            return p;
        }
        match rows {
            Some(r) => {
                let stride = self.pitch0 & 0xffff;
                p.push(addr(n), surface_pa + r.y0 * stride + r.x0 * 4);
                p.push(pitch(n), self.pitch0);
                p.push(src_size(n), (r.y1 - r.y0) << 16 | (r.x1 - r.x0));
                p.push(offset(n), r.y0 << 16 | r.x0);
                p.push(clip(n), 0);
                p.push(srckey(n), self.srckey0);
                p.push(con(n), self.con0 & !CON_AEN);
                p.push(rdma_gmc(n), self.gmc0);
                p.push(rdma_fifo(n), self.fifo0);
                p.push(rdma_ctrl(n), self.rdma0);
                p.push(SRC_CON, src_con_now | 1 << n);
            }
            None => {
                p.push(SRC_CON, src_con_now & !(1 << n));
                p.push(rdma_ctrl(n), 0);
            }
        }
        p
    }
}

impl Engine {
    /// The writes that make layer `n` read one pixel at `address`, fully
    /// transparent, in the band's corner: a read the panel never shows, to
    /// see what the M4U does with an address outside its table (a fault,
    /// recorded in its registers). `program(n, None, ..)` turns it off.
    pub fn probe(&self, n: usize, address: u32, src_con_now: u32) -> Program {
        use ovl::*;
        let mut p = Program::default();
        if n == 0 || n >= LAYERS {
            return p;
        }
        p.push(addr(n), address);
        p.push(pitch(n), 4);
        p.push(src_size(n), 1 << 16 | 1);
        p.push(offset(n), 0);
        p.push(clip(n), 0);
        p.push(srckey(n), self.srckey0);
        // Alpha blending on with a constant alpha of 0: nothing of it shows.
        p.push(con(n), self.con0 & !0xff | CON_AEN);
        p.push(rdma_gmc(n), self.gmc0);
        p.push(rdma_fifo(n), self.fifo0);
        p.push(rdma_ctrl(n), self.rdma0);
        p.push(SRC_CON, src_con_now | 1 << n);
        p
    }
}

/// Register writes: (offset in DISP_OVL0's page, value), in order.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Program {
    pub writes: [(usize, u32); 11],
    pub len: usize,
}

impl Program {
    fn push(&mut self, reg: usize, value: u32) {
        if let Some(w) = self.writes.get_mut(self.len) {
            *w = (reg, value);
            self.len += 1;
        }
    }
    pub fn iter(&self) -> impl Iterator<Item = &(usize, u32)> {
        self.writes[..self.len].iter()
    }
}
