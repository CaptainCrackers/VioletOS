//! Faceplate browser chrome: top address capsule, bottom tactile dock,
//! loading bar, form input bar, overlay sheets (Tabs, Menu/Bookmarks/History,
//! Link actions, Security info), and native Faceplate error pages.
use crate::storage::{host_label, Store};
use crate::tabs::{ErrorInfo, Location, SecurityKind, Tab, TabManager};
use violet::clipboard::{Editor, Field};
use violet::faceplate::{
    self as fp,
    parts::{self, Tone, FULL, H, W},
    tokens::{layout, size, space},
    Typography,
};
use violet::{keyboard, Canvas, Color, Rect};

// Complete 9x9 Faceplate dot matrices for icons whose upstream dot bitmaps have gaps.
const REFRESH_DOTS: [u32; 9] = [
    0b000111100, // top arc
    0b011000010, // top-right arrowhead + left arc
    0b111100001, // arrowhead + left
    0b010000001, // arrow stem + left
    0b000000001, // left arc
    0b100000001, // right + left arc
    0b100000001, // right + left arc
    0b010000010, // bottom corners
    0b001111100, // bottom arc
];

const BOOKMARK_DOTS: [u32; 9] = [
    0b001111100,
    0b010000010,
    0b010000010,
    0b010000010,
    0b010000010,
    0b010000010,
    0b010010010,
    0b010101010,
    0b011000110,
];

/// Draw a Faceplate icon, substituting crisp 9x9 dot matrices for `refresh` and `bookmark`
/// when dot icons are active (delegating to `fp::icon` for line mode and all other glyphs).
pub fn draw_icon(cv: &mut Canvas, name: &str, x: f32, y: f32, side: f32, color: Color) {
    let is_line = fp::look().settings.is("icons", "line");
    if !is_line {
        let custom: Option<&[u32; 9]> = match name {
            "refresh" => Some(&REFRESH_DOTS),
            "bookmark" => Some(&BOOKMARK_DOTS),
            _ => None,
        };
        if let Some(rows) = custom {
            let mut how = fp::Dots::system();
            how.join = if fp::look().settings.is("join", "dots") { "" } else { "lines" };
            fp::matrix(cv, rows, 9, fp::snap(x), fp::snap(y), side, color, how);
            return;
        }
    }
    fp::icon(cv, name, x, y, side, color);
}

// ---------------------------------------------------------------- geometry (logical px)

pub const TOP_BAR_Y: f32 = 40.0; // safely below 36.0 (72 dev px) system status band
pub const TOP_BAR_H: f32 = 44.0;
pub const PROGRESS_Y: f32 = 85.0;
pub const PROGRESS_H: f32 = 2.5;
pub const VIEW_TOP: f32 = 90.0;

pub const DOCK_Y: f32 = 732.0; // safely above home indicator at y = 794..796
pub const DOCK_H: f32 = 52.0;
pub const VIEW_BOTTOM_IDLE: f32 = 726.0;

pub const FORM_BAR_H: f32 = 48.0;
pub const GLASS_PILL_W: f32 = 48.0;

/// Trust provenance badge shown in the address capsule when VioletGlass is configured.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GlassBadge {
    Hidden,
    Native,
    LiveVds,
    LiveCanvas,
}

impl GlassBadge {
    pub fn is_visible(self) -> bool {
        self != GlassBadge::Hidden
    }

    pub fn is_live(self) -> bool {
        matches!(self, GlassBadge::LiveVds | GlassBadge::LiveCanvas)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ChromeKey {
    Address,
    Security,
    ClearAddress,
    ReaderToggle,
    GlassToggle,
    ReloadStop,
    Back,
    Forward,
    Home,
    Tabs,
    Menu,
    FormClose,
    FormSubmit,
    ErrorRetry,
    ErrorHome,
}

impl ChromeKey {
    pub fn press_id(self) -> u64 {
        match self {
            ChromeKey::Address => 101,
            ChromeKey::Security => 102,
            ChromeKey::ClearAddress => 103,
            ChromeKey::ReaderToggle => 104,
            ChromeKey::ReloadStop => 105,
            ChromeKey::Back => 106,
            ChromeKey::Forward => 107,
            ChromeKey::Home => 108,
            ChromeKey::Tabs => 109,
            ChromeKey::Menu => 110,
            ChromeKey::FormClose => 111,
            ChromeKey::FormSubmit => 112,
            ChromeKey::ErrorRetry => 113,
            ChromeKey::ErrorHome => 114,
            ChromeKey::GlassToggle => 115,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MenuTab {
    Actions,
    Bookmarks,
    History,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Sheet {
    Tabs,
    Menu(MenuTab),
    Link { href: String, resolved: String },
    Security,
}

#[derive(Clone, Debug)]
pub enum SheetAction {
    CloseSheet,
    SwitchTab(usize),
    CloseTab(usize),
    NewTab,
    MenuSwitch(MenuTab),
    ToggleBookmark,
    ToggleReader,
    ToggleGlass,
    Reload,
    OpenSecurity,
    ClearHistoryAndCache,
    OpenUrl(String),
    RemoveBookmark(usize),
    LinkOpen(String),
    LinkOpenNewTab(String),
    LinkBookmark(String),
    LinkEdit(String),
}

#[derive(Clone, Debug)]
pub struct SheetHit {
    pub rect: Rect,
    pub action: SheetAction,
    pub press_id: u64,
}

/// Logical viewport bottom given keyboard `up` (0..1) and whether a page form input is active.
pub fn view_bottom(kb_up: f32, form_editing: bool) -> f32 {
    if kb_up <= 0.001 {
        VIEW_BOTTOM_IDLE
    } else {
        let kb_top = H - keyboard::HEIGHT * kb_up;
        let extra = if form_editing { FORM_BAR_H + space::S8 } else { space::S4 };
        (kb_top - extra).clamp(VIEW_TOP + 60.0, VIEW_BOTTOM_IDLE)
    }
}

/// Top-bar button rects in device px: (security, reader, glass, reload_or_clear, address_whole).
pub fn top_bar_frames(
    editing: bool,
    has_web: bool,
    has_reader: bool,
    has_glass: bool,
) -> (Rect, Option<Rect>, Option<Rect>, Option<Rect>, Rect) {
    let whole = fp::bounds(layout::MARGIN, TOP_BAR_Y, FULL, TOP_BAR_H);
    let sec = fp::bounds(layout::MARGIN, TOP_BAR_Y, 40.0, TOP_BAR_H);
    let right_btn = if editing || has_web {
        Some(fp::bounds(layout::MARGIN + FULL - 40.0, TOP_BAR_Y, 40.0, TOP_BAR_H))
    } else {
        None
    };
    let reload_left = layout::MARGIN + FULL - space::S4 - size::CONTROL_SM;
    let mut cursor = reload_left;
    let glass_btn = if !editing && has_web && has_glass {
        let gx = cursor - GLASS_PILL_W - space::S4;
        cursor = gx;
        Some(fp::bounds(gx - 2.0, TOP_BAR_Y, GLASS_PILL_W + 4.0, TOP_BAR_H))
    } else {
        None
    };
    let reader_btn = if !editing && has_web && has_reader {
        let rx = cursor - size::CONTROL_SM - space::S4;
        Some(fp::bounds(rx - 2.0, TOP_BAR_Y, size::CONTROL_SM + 4.0, TOP_BAR_H))
    } else {
        None
    };
    (sec, reader_btn, glass_btn, right_btn, whole)
}

pub fn address_field() -> Field {
    let style = fp::t().label;
    let left = layout::MARGIN + space::S12 + size::ICON_XS + space::S8;
    let right = layout::MARGIN + FULL - space::S8 - size::CONTROL_SM - space::S8;
    Field::new(style, left, TOP_BAR_Y + (TOP_BAR_H - style.line) / 2.0, right - left)
}

pub fn form_frame(kb_up: f32) -> Rect {
    let y = H - keyboard::HEIGHT * kb_up - FORM_BAR_H - space::S4;
    fp::bounds(layout::MARGIN + 40.0, y, FULL - 104.0, FORM_BAR_H)
}

pub fn form_field(kb_up: f32, password: bool) -> Field {
    let style = fp::t().label;
    let y = H - keyboard::HEIGHT * kb_up - FORM_BAR_H - space::S4;
    let left = layout::MARGIN + size::CONTROL_SM + space::S8 + space::S12;
    let right = layout::MARGIN + FULL - 58.0 - space::S8 - space::S12;
    Field::new(style, left, y + (FORM_BAR_H - style.line) / 2.0, right - left).password(password)
}

/// Bottom dock 5 button frames (logical x, y, w, h) in order: Back, Forward, Home, Tabs, Menu.
pub fn dock_frames() -> [(ChromeKey, f32, f32, f32, f32); 5] {
    let keys = [
        ChromeKey::Back,
        ChromeKey::Forward,
        ChromeKey::Home,
        ChromeKey::Tabs,
        ChromeKey::Menu,
    ];
    let count = keys.len() as f32;
    let gap = layout::SEAM;
    let w = (FULL - (count - 1.0) * gap) / count;
    let h = 44.0;
    let y = DOCK_Y + (DOCK_H - h) / 2.0;
    let mut out = [(ChromeKey::Back, 0.0, 0.0, 0.0, 0.0); 5];
    for (i, k) in keys.iter().enumerate() {
        out[i] = (*k, layout::MARGIN + i as f32 * (w + gap), y, w, h);
    }
    out
}

/// Hit-test the persistent top bar and bottom dock (in device pixels).
#[allow(clippy::too_many_arguments)]
pub fn hit_chrome(
    x: i32,
    y: i32,
    editing_addr: bool,
    editing_form: bool,
    kb_up: f32,
    has_web: bool,
    has_reader: bool,
    has_glass: bool,
) -> Option<ChromeKey> {
    let (sec, reader, glass, right, whole) = top_bar_frames(editing_addr, has_web, has_reader, has_glass);
    if whole.contains(x, y) {
        if editing_addr {
            if right.is_some_and(|r| r.contains(x, y)) {
                return Some(ChromeKey::ClearAddress);
            }
            return Some(ChromeKey::Address);
        }
        if sec.contains(x, y) {
            return Some(ChromeKey::Security);
        }
        if glass.is_some_and(|r| r.contains(x, y)) {
            return Some(ChromeKey::GlassToggle);
        }
        if reader.is_some_and(|r| r.contains(x, y)) {
            return Some(ChromeKey::ReaderToggle);
        }
        if right.is_some_and(|r| r.contains(x, y)) {
            return Some(ChromeKey::ReloadStop);
        }
        return Some(ChromeKey::Address);
    }

    if editing_form && kb_up > 0.2 {
        let bar_y = H - keyboard::HEIGHT * kb_up - FORM_BAR_H - space::S4;
        let close_r = fp::bounds(layout::MARGIN, bar_y, 40.0, FORM_BAR_H);
        let submit_r = fp::bounds(layout::MARGIN + FULL - 64.0, bar_y, 64.0, FORM_BAR_H);
        if close_r.contains(x, y) {
            return Some(ChromeKey::FormClose);
        }
        if submit_r.contains(x, y) {
            return Some(ChromeKey::FormSubmit);
        }
        return None;
    }

    if kb_up < 0.05 {
        for (k, bx, by, bw, bh) in dock_frames() {
            if fp::bounds(bx, by, bw, bh).contains(x, y) {
                return Some(k);
            }
        }
    }
    None
}

// ---------------------------------------------------------------- top bar + dock drawing

#[allow(clippy::too_many_arguments)]
pub fn draw_top_bar(
    cv: &mut Canvas,
    fonts: &Typography,
    tab: &Tab,
    editing_text: Option<(&str, &Editor)>,
    glass: GlassBadge,
    pressed: Option<u64>,
    presses: &parts::Presses,
    loading_phase: f32,
) {
    let g = fp::g();
    let b = fp::b();
    let t = fp::t();

    // Paint ground across the system band (0..36) and top bar zone (0..VIEW_TOP).
    cv.fill(fp::bounds(0.0, 0.0, W, VIEW_TOP), g.chassis);

    let editing = editing_text.is_some();
    let has_web = tab.location != Location::Start;
    let has_reader = tab.reader.is_some();

    let cap_rect = fp::bounds(layout::MARGIN, TOP_BAR_Y, FULL, TOP_BAR_H);
    let fill = if editing { parts::field_tone() } else { b.key };
    fp::plate(cv, cap_rect, fill);

    // Focus outline when editing address
    if editing {
        let line_y = TOP_BAR_Y + TOP_BAR_H - 1.5;
        cv.fill(
            fp::bounds(layout::MARGIN + space::S12, line_y, FULL - 2.0 * space::S12, 1.5),
            b.accent,
        );
    }

    // Left icon: security/search status
    let left_x = layout::MARGIN + space::S12;
    let icon_y = TOP_BAR_Y + (TOP_BAR_H - size::ICON_XS) / 2.0;
    if editing {
        fp::icon(cv, "search", left_x, icon_y, size::ICON_XS, b.ink_2);
    } else if tab.reader_mode {
        fp::icon(cv, "book", left_x, icon_y, size::ICON_XS, b.accent);
    } else {
        let (icon_name, icon_color) = match tab.security {
            SecurityKind::SecureHttps => ("lock", b.active),
            SecurityKind::InsecureHttp => ("unlock", b.caution),
            SecurityKind::Downgraded | SecurityKind::Error => ("warning", b.fault),
            SecurityKind::Internal => ("search", b.ink_3),
        };
        fp::icon(cv, icon_name, left_x, icon_y, size::ICON_XS, icon_color);
    }

    // Right buttons
    let mut text_right = layout::MARGIN + FULL - space::S12;
    if editing {
        let tr = presses.travel(ChromeKey::ClearAddress.press_id(), pressed == Some(ChromeKey::ClearAddress.press_id()));
        let bx = layout::MARGIN + FULL - space::S8 - size::CONTROL_SM;
        let by = TOP_BAR_Y + (TOP_BAR_H - size::CONTROL_SM) / 2.0;
        fp::plate(
            cv,
            fp::bounds(bx + tr, by + tr, size::CONTROL_SM - 2.0 * tr, size::CONTROL_SM - 2.0 * tr),
            parts::well(true),
        );
        fp::icon(
            cv,
            "close",
            bx + (size::CONTROL_SM - size::ICON_XS) / 2.0,
            by + (size::CONTROL_SM - size::ICON_XS) / 2.0,
            size::ICON_XS,
            b.ink_1,
        );
        text_right = bx - space::S8;
    } else if has_web {
        // Reload / Stop button
        let r_pid = ChromeKey::ReloadStop.press_id();
        let tr = presses.travel(r_pid, pressed == Some(r_pid));
        let bx = layout::MARGIN + FULL - space::S4 - size::CONTROL_SM;
        let by = TOP_BAR_Y + (TOP_BAR_H - size::CONTROL_SM) / 2.0;
        if pressed == Some(r_pid) {
            fp::plate(
                cv,
                fp::bounds(bx + tr, by + tr, size::CONTROL_SM - 2.0 * tr, size::CONTROL_SM - 2.0 * tr),
                b.key_pressed,
            );
        }
        let icon_name = if tab.loading_gen.is_some() { "close" } else { "refresh" };
        draw_icon(
            cv,
            icon_name,
            bx + (size::CONTROL_SM - size::ICON_XS) / 2.0,
            by + (size::CONTROL_SM - size::ICON_XS) / 2.0,
            size::ICON_XS,
            b.ink_2,
        );
        text_right = bx - space::S4;
        let mut cursor_x = bx;

        // VioletGlass explicit trust provenance pill ("Live" accent vs "Native" recessed)
        if glass.is_visible() {
            let gl_pid = ChromeKey::GlassToggle.press_id();
            let is_pressed = pressed == Some(gl_pid);
            let tr = presses.travel(gl_pid, is_pressed);
            let pill_h = 26.0;
            let gx = cursor_x - GLASS_PILL_W - space::S4;
            let gy = TOP_BAR_Y + (TOP_BAR_H - pill_h) / 2.0;
            let pill_rect = fp::bounds(gx + tr, gy + tr, GLASS_PILL_W - 2.0 * tr, pill_h - 2.0 * tr);
            let pill_r = (pill_h - 2.0 * tr) * fp::SCALE / 2.0;
            if glass.is_live() {
                let fill = if is_pressed { b.accent_pressed } else { b.accent_soft };
                let ink = if is_pressed { b.on_accent } else { b.accent };
                cv.round_rect(pill_rect, pill_r, fill);
                parts::lamp(cv, gx + 10.0, gy + pill_h / 2.0, 5.0, ink);
                fonts.label(
                    cv,
                    t.micro,
                    "Live",
                    gx + 17.0,
                    gy + (pill_h - t.micro.line) / 2.0,
                    ink,
                );
            } else {
                let fill = if is_pressed { b.key_pressed } else { parts::well(true) };
                cv.round_rect(pill_rect, pill_r, fill);
                fonts.label_mid(
                    cv,
                    t.micro,
                    "Native",
                    gx,
                    gx + GLASS_PILL_W,
                    gy + (pill_h - t.micro.line) / 2.0,
                    b.ink_2,
                );
            }
            cursor_x = gx;
            text_right = gx - space::S4;
        }

        // Reader Mode toggle button when article content exists
        if has_reader {
            let rd_pid = ChromeKey::ReaderToggle.press_id();
            let tr = presses.travel(rd_pid, pressed == Some(rd_pid));
            let rx = cursor_x - size::CONTROL_SM - space::S4;
            let ry = by;
            if tab.reader_mode || pressed == Some(rd_pid) {
                fp::inner(
                    cv,
                    fp::bounds(rx + tr, ry + tr, size::CONTROL_SM - 2.0 * tr, size::CONTROL_SM - 2.0 * tr),
                    if tab.reader_mode { b.accent_soft } else { b.key_pressed },
                );
            }
            fp::icon(
                cv,
                "book",
                rx + (size::CONTROL_SM - size::ICON_XS) / 2.0,
                ry + (size::CONTROL_SM - size::ICON_XS) / 2.0,
                size::ICON_XS,
                if tab.reader_mode { b.accent } else { b.ink_2 },
            );
            text_right = rx - space::S4;
        }
    }

    // Center text / URL input
    let text_x = left_x + size::ICON_XS + space::S8;
    let text_w = (text_right - text_x).max(40.0);
    let text_y = TOP_BAR_Y + (TOP_BAR_H - t.label.line) / 2.0;
    if let Some((typed, editor)) = editing_text {
        if typed.is_empty() {
            fonts.label(cv, t.label, "Search or enter URL", text_x, text_y, b.ink_3);
        }
        address_field().draw(cv, fonts, editor, typed, b.ink_1);
    } else if !tab.status.is_empty() {
        parts::clip(cv, fonts, t.label, &tab.status, text_x, text_y, text_w, b.ink_2);
    } else if has_web {
        let display = tab.location.display_host();
        parts::clip(cv, fonts, t.label, &display, text_x, text_y, text_w, b.ink_1);
    } else {
        parts::clip(cv, fonts, t.label, "Search or enter address", text_x, text_y, text_w, b.ink_3);
    }

    // Subtle loading progress bar under the address capsule
    if tab.loading_gen.is_some() {
        let track = fp::bounds(layout::MARGIN, PROGRESS_Y, FULL, PROGRESS_H);
        cv.round_rect(track, PROGRESS_H * fp::SCALE / 2.0, b.recess);
        let seg_w = FULL * 0.36;
        let travel = FULL + seg_w;
        let sx = layout::MARGIN + loading_phase.fract() * travel - seg_w;
        let clipped = fp::bounds(sx, PROGRESS_Y, seg_w, PROGRESS_H).intersect(track);
        if !clipped.is_empty() {
            cv.round_rect(clipped, PROGRESS_H * fp::SCALE / 2.0, b.accent);
        }
    } else if has_web && !tab.reader_mode {
        // Clean hairline separating chrome from web page
        parts::hairline(cv, 0.0, VIEW_TOP, W, g);
    }
}

/// Draw the bottom tactile Faceplate dock (hidden when keyboard is up).
pub fn draw_dock(
    cv: &mut Canvas,
    fonts: &Typography,
    tabs: &TabManager,
    pressed: Option<u64>,
    presses: &parts::Presses,
    kb_up: f32,
) {
    if kb_up > 0.05 {
        return;
    }
    let g = fp::g();
    let b = fp::b();
    let t = fp::t();
    let tab = tabs.current();

    // Fill ground below viewport to bottom of screen
    cv.fill(fp::bounds(0.0, VIEW_BOTTOM_IDLE, W, H - VIEW_BOTTOM_IDLE), g.chassis);
    if tab.location != Location::Start && !tab.reader_mode {
        parts::hairline(cv, 0.0, VIEW_BOTTOM_IDLE, W, g);
    }

    for (key, bx, by, bw, bh) in dock_frames() {
        let pid = key.press_id();
        let enabled = match key {
            ChromeKey::Back => tab.can_back(),
            ChromeKey::Forward => tab.can_forward(),
            _ => true,
        };
        let is_pressed = enabled && pressed == Some(pid);
        let tr = if enabled { presses.travel(pid, is_pressed) } else { 0.0 };
        let rect = fp::bounds(bx + tr, by + tr, bw - 2.0 * tr, bh - 2.0 * tr);

        let fill = if is_pressed { b.key_pressed } else { b.key };
        fp::plate(cv, rect, fill);

        let ink = if !enabled {
            b.ink_4
        } else if key == ChromeKey::Home && tab.location == Location::Start {
            b.accent
        } else {
            b.ink_1
        };

        let k = (bh - 2.0 * tr) / bh;
        let side = size::ICON_SM * k;
        let ix = bx + (bw - side) / 2.0;
        let iy = by + (bh - side) / 2.0;

        match key {
            ChromeKey::Back => fp::icon(cv, "chevron-left", ix, iy, side, ink),
            ChromeKey::Forward => fp::icon(cv, "chevron-right", ix, iy, side, ink),
            ChromeKey::Home => fp::icon(cv, "home", ix, iy, side, ink),
            ChromeKey::Tabs => {
                // Rounded square badge with live tab count
                let box_s = 20.0 * k;
                let tx = bx + (bw - box_s) / 2.0;
                let ty = by + (bh - box_s) / 2.0;
                fp::inner(cv, fp::bounds(tx, ty, box_s, box_s), parts::well(true));
                let count = tabs.tabs.len().to_string();
                fonts.label_mid(
                    cv,
                    t.micro,
                    &count,
                    tx,
                    tx + box_s,
                    ty + (box_s - t.micro.line) / 2.0,
                    ink,
                );
            }
            ChromeKey::Menu => fp::icon(cv, "more", ix, iy, side, ink),
            _ => {}
        }
    }

    fp::home_indicator(cv);
}

/// Draw the form-editing input bar riding cleanly above the keyboard.
pub fn draw_form_bar(
    cv: &mut Canvas,
    fonts: &Typography,
    placeholder: &str,
    value: &str,
    editor: &Editor,
    password: bool,
    kb_up: f32,
    pressed: Option<u64>,
    presses: &parts::Presses,
) {
    if kb_up <= 0.05 {
        return;
    }
    let g = fp::g();
    let b = fp::b();
    let t = fp::t();
    let kb_top = H - keyboard::HEIGHT * kb_up;
    let bar_y = kb_top - FORM_BAR_H - space::S4;

    cv.fill(fp::bounds(0.0, bar_y - space::S4, W, FORM_BAR_H + space::S8), g.chassis);
    parts::hairline(cv, 0.0, bar_y - space::S4, W, g);

    // Close button
    let close_pid = ChromeKey::FormClose.press_id();
    let tr_c = presses.travel(close_pid, pressed == Some(close_pid));
    let cx = layout::MARGIN;
    let cy = bar_y + (FORM_BAR_H - size::CONTROL_SM) / 2.0;
    fp::plate(
        cv,
        fp::bounds(cx + tr_c, cy + tr_c, size::CONTROL_SM - 2.0 * tr_c, size::CONTROL_SM - 2.0 * tr_c),
        if pressed == Some(close_pid) { b.key_pressed } else { b.key },
    );
    fp::icon(
        cv,
        "close",
        cx + (size::CONTROL_SM - size::ICON_XS) / 2.0,
        cy + (size::CONTROL_SM - size::ICON_XS) / 2.0,
        size::ICON_XS,
        b.ink_1,
    );

    // Submit button
    let sub_pid = ChromeKey::FormSubmit.press_id();
    let sub_w = 58.0;
    let sx = layout::MARGIN + FULL - sub_w;
    let sy = bar_y + (FORM_BAR_H - size::CONTROL_SM) / 2.0;
    let tr_s = presses.travel(sub_pid, pressed == Some(sub_pid));
    parts::key_moving(
        cv,
        fonts,
        sx,
        sy,
        sub_w,
        size::CONTROL_SM,
        "Go",
        None,
        Tone::Accent,
        pressed == Some(sub_pid),
        tr_s,
    );

    // Field plate in the middle
    let fx = cx + size::CONTROL_SM + space::S8;
    let fw = (sx - space::S8 - fx).max(40.0);
    fp::plate(cv, fp::bounds(fx, bar_y + 4.0, fw, FORM_BAR_H - 8.0), parts::field_tone());
    let text_y = bar_y + (FORM_BAR_H - t.label.line) / 2.0;
    if value.is_empty() {
        let ph = if placeholder.is_empty() { "Type here" } else { placeholder };
        parts::clip(cv, fonts, t.label, ph, fx + space::S12, text_y, fw - space::S24, b.ink_3);
    }
    form_field(kb_up, password).draw(cv, fonts, editor, value, b.ink_1);
}

// ---------------------------------------------------------------- Faceplate Error Page

/// Wrap text into at most `max_lines` lines within `max_w`, breaking long unspaced
/// tokens (such as URLs) at character boundaries and keeping any remainder on the
/// final line so `parts::clip` truncates it cleanly with an ellipsis.
fn wrap_card_lines(
    fonts: &Typography,
    style: fp::Style,
    text: &str,
    max_w: f32,
    max_lines: usize,
) -> Vec<String> {
    if max_lines == 0 {
        return Vec::new();
    }
    let mut lines: Vec<String> = Vec::new();
    for raw_line in parts::wrap(fonts, style, text, max_w) {
        if lines.len() >= max_lines {
            break;
        }
        if fonts.width(style, &raw_line) <= max_w {
            lines.push(raw_line);
            continue;
        }
        let mut rest = raw_line.as_str();
        while !rest.is_empty() {
            if lines.len() + 1 == max_lines || fonts.width(style, rest) <= max_w {
                lines.push(rest.to_string());
                break;
            }
            // Binary/linear prefix fit on char boundaries; prefer breaking right after `/`, `?`, `&`, `-`.
            let mut end = 0usize;
            let mut soft_end = 0usize;
            for (idx, ch) in rest.char_indices() {
                let next = idx + ch.len_utf8();
                if fonts.width(style, &rest[..next]) > max_w {
                    break;
                }
                end = next;
                if matches!(ch, '/' | '?' | '&' | '-' | '_' | '=') {
                    soft_end = next;
                }
            }
            if end == 0 {
                end = rest.chars().next().map_or(rest.len(), char::len_utf8);
            } else if soft_end > end / 2 {
                end = soft_end;
            }
            lines.push(rest[..end].to_string());
            rest = &rest[end..];
        }
    }
    lines
}

pub fn draw_error_page(
    cv: &mut Canvas,
    fonts: &Typography,
    err: &ErrorInfo,
    view_top: f32,
    view_bottom: f32,
    pressed: Option<u64>,
    presses: &parts::Presses,
) -> (Rect, Rect) {
    let g = fp::g();
    let b = fp::b();
    let t = fp::t();

    let clip = cv.clip();
    let vp = fp::bounds(0.0, view_top, W, view_bottom - view_top);
    cv.set_clip(clip.intersect(vp));
    cv.fill(vp, g.chassis);

    let mut y = view_top + space::S40;
    let card_x = layout::MARGIN;
    let card_w = FULL;

    // Icon badge
    let badge_s = 52.0;
    fp::tile(
        cv,
        fp::bounds(card_x + (card_w - badge_s) / 2.0, y, badge_s, badge_s),
        if err.is_tls { b.fault_soft } else { b.key },
    );
    fp::icon(
        cv,
        if err.is_tls { "shield" } else { "warning" },
        card_x + (card_w - size::ICON_MD) / 2.0,
        y + (badge_s - size::ICON_MD) / 2.0,
        size::ICON_MD,
        if err.is_tls { b.fault } else { b.caution },
    );
    y += badge_s + space::S20;

    fonts.label_mid(cv, t.title, &err.title, card_x, card_x + card_w, y, g.ink_1);
    y += t.title.line + space::S12;

    // Details plate
    let inner_w = card_w - 2.0 * layout::PAD_LG;
    let url_lines = wrap_card_lines(fonts, t.data, &err.url, inner_w, 3);
    let reason_lines = wrap_card_lines(fonts, t.body, &err.reason, inner_w, 5);
    let plate_h = layout::PAD_LG * 2.0
        + url_lines.len().max(1) as f32 * t.data.line
        + space::S12
        + reason_lines.len().max(1) as f32 * t.body.line;
    fp::tile(cv, fp::bounds(card_x, y, card_w, plate_h), b.key);
    let mut ty = y + layout::PAD_LG;
    for line in &url_lines {
        parts::clip(cv, fonts, t.data, line, card_x + layout::PAD_LG, ty, inner_w, b.ink_2);
        ty += t.data.line;
    }
    if url_lines.is_empty() {
        ty += t.data.line;
    }
    ty += space::S12;
    for line in &reason_lines {
        parts::clip(cv, fonts, t.body, line, card_x + layout::PAD_LG, ty, inner_w, b.ink_1);
        ty += t.body.line;
    }
    y += plate_h + space::S20;

    // Action keys: Try Again (Strong, with crisp refresh icon) + Start Page (Key)
    let btn_w = (FULL - layout::SEAM) / 2.0;
    let btn_h = size::CONTROL_MD;
    let retry_pid = ChromeKey::ErrorRetry.press_id();
    let home_pid = ChromeKey::ErrorHome.press_id();
    let retry_pressed = pressed == Some(retry_pid);
    let tr_r = presses.travel(retry_pid, retry_pressed);
    let (_, retry_ink) = parts::key_tones(Tone::Strong, retry_pressed);
    parts::key_plate(
        cv,
        fp::bounds(card_x + tr_r, y + tr_r, btn_w - 2.0 * tr_r, btn_h - 2.0 * tr_r),
        Tone::Strong,
        retry_pressed,
    );
    let k = (btn_h - 2.0 * tr_r) / btn_h;
    let icon_s = size::ICON_SM * k;
    let gap = space::S8 * k;
    let word = "Try Again";
    let label_st = fp::Style { size: t.label.size * k, line: t.label.line * k, ..t.label };
    let tw = fonts.width(label_st, word);
    let left = card_x + (btn_w - icon_s - gap - tw) / 2.0;
    draw_icon(cv, "refresh", left, y + (btn_h - icon_s) / 2.0, icon_s, retry_ink);
    fonts.label(cv, label_st, word, left + icon_s + gap, y + (btn_h - label_st.line) / 2.0, retry_ink);
    parts::key_moving(
        cv,
        fonts,
        card_x + btn_w + layout::SEAM,
        y,
        btn_w,
        btn_h,
        "Start Page",
        Some("home"),
        Tone::Key,
        pressed == Some(home_pid),
        presses.travel(home_pid, pressed == Some(home_pid)),
    );

    cv.set_clip(clip);
    (
        fp::bounds(card_x, y, btn_w, btn_h),
        fp::bounds(card_x + btn_w + layout::SEAM, y, btn_w, btn_h),
    )
}

// ---------------------------------------------------------------- Faceplate Overlay Sheets

#[allow(clippy::too_many_arguments)]
pub fn draw_sheet(
    cv: &mut Canvas,
    fonts: &Typography,
    sheet: &Sheet,
    tabs: &TabManager,
    store: &Store,
    blocked_total: u64,
    glass: GlassBadge,
    glass_host: Option<&str>,
    pressed: Option<u64>,
    presses: &parts::Presses,
) -> Vec<SheetHit> {
    let g = fp::g();
    let b = fp::b();
    let t = fp::t();
    let mut hits = Vec::new();

    // Scrim backdrop over entire screen below system band
    let scrim = g.scrim;
    let alpha = ((scrim >> 24) as f32 / 255.0).clamp(0.35, 0.72);
    cv.round_rect_alpha(fp::bounds(0.0, 0.0, W, H), 0.0, scrim, alpha);

    // Sheet container height depends on content
    let sheet_h: f32 = match sheet {
        Sheet::Tabs => (150.0 + tabs.tabs.len().min(6) as f32 * 60.0).min(560.0),
        Sheet::Menu(_) => 540.0,
        Sheet::Link { .. } => 360.0,
        Sheet::Security => 360.0,
    };
    let sheet_top = (H - sheet_h).max(TOP_BAR_Y + 40.0);
    let actual_h = H - sheet_top;

    // Backdrop dismiss hit target above sheet
    hits.push(SheetHit {
        rect: fp::bounds(0.0, 0.0, W, sheet_top),
        action: SheetAction::CloseSheet,
        press_id: 0,
    });

    // Sheet surface (ground tone, rounded top corners)
    let r = fp::look().corner.plate * fp::SCALE;
    cv.round_rect(fp::bounds(0.0, sheet_top, W, actual_h + 24.0), r, g.chassis);

    // Grab handle pill
    let grab_w = space::S32;
    let grab_h = space::S4;
    cv.round_rect(
        fp::bounds((W - grab_w) / 2.0, sheet_top + space::S8, grab_w, grab_h),
        grab_h * fp::SCALE / 2.0,
        g.line_strong,
    );

    // Header + Close square key
    let head_y = sheet_top + space::S20;
    let close_x = W - layout::MARGIN - size::CONTROL_SM;
    let close_pid = 5000u64;
    parts::square_key_moving(
        cv,
        close_x,
        head_y,
        "close",
        pressed == Some(close_pid),
        presses.travel(close_pid, pressed == Some(close_pid)),
    );
    hits.push(SheetHit {
        rect: fp::bounds(close_x - 6.0, head_y - 6.0, size::CONTROL_SM + 12.0, size::CONTROL_SM + 12.0),
        action: SheetAction::CloseSheet,
        press_id: close_pid,
    });

    let heading = match sheet {
        Sheet::Tabs => format!("Tabs ({})", tabs.tabs.len()),
        Sheet::Menu(_) => "Browser".into(),
        Sheet::Link { .. } => "Link".into(),
        Sheet::Security => "Connection".into(),
    };
    fonts.label(cv, t.title, &heading, layout::INSET, head_y + 2.0, g.ink_1);

    let body_y = head_y + size::CONTROL_SM + space::S16;

    match sheet {
        Sheet::Tabs => {
            let row_h = 56.0;
            let max_rows = ((H - body_y - 90.0) / (row_h + layout::SEAM)).floor().max(1.0) as usize;
            let mut y = body_y;
            for (i, tab) in tabs.tabs.iter().enumerate().take(max_rows) {
                let is_active = i == tabs.active;
                let pid = 6000 + i as u64;
                let cpid = 6500 + i as u64;
                let tr = presses.travel(pid, pressed == Some(pid));
                fp::tile(
                    cv,
                    fp::bounds(layout::MARGIN + tr, y + tr, FULL - 2.0 * tr, row_h - 2.0 * tr),
                    if pressed == Some(pid) { b.key_pressed } else { b.key },
                );
                if is_active {
                    parts::lamp(cv, layout::MARGIN + space::S16, y + row_h / 2.0, size::LAMP_SM, b.accent);
                }
                let tx = layout::MARGIN + if is_active { space::S32 } else { layout::PAD_LG };
                let tw = FULL - (tx - layout::MARGIN) - size::CONTROL_SM - space::S20;
                parts::clip(cv, fonts, t.label, &tab.label(), tx, y + 10.0, tw, b.ink_1);
                parts::clip(cv, fonts, t.micro, &tab.subtitle(), tx, y + 32.0, tw, b.ink_3);

                let cx = layout::MARGIN + FULL - space::S12 - size::CONTROL_SM;
                let cy = y + (row_h - size::CONTROL_SM) / 2.0;
                fp::plate(cv, fp::bounds(cx, cy, size::CONTROL_SM, size::CONTROL_SM), parts::well(true));
                fp::icon(
                    cv,
                    "close",
                    cx + (size::CONTROL_SM - size::ICON_XS) / 2.0,
                    cy + (size::CONTROL_SM - size::ICON_XS) / 2.0,
                    size::ICON_XS,
                    b.ink_2,
                );

                hits.push(SheetHit {
                    rect: fp::bounds(cx - 4.0, y, size::CONTROL_SM + 16.0, row_h),
                    action: SheetAction::CloseTab(i),
                    press_id: cpid,
                });
                hits.push(SheetHit {
                    rect: fp::bounds(layout::MARGIN, y, FULL - size::CONTROL_SM - 16.0, row_h),
                    action: SheetAction::SwitchTab(i),
                    press_id: pid,
                });
                y += row_h + layout::SEAM;
            }

            let new_y = H - space::S24 - size::CONTROL_MD;
            let npid = 6999u64;
            parts::key_moving(
                cv,
                fonts,
                layout::MARGIN,
                new_y,
                FULL,
                size::CONTROL_MD,
                "New Tab",
                Some("plus"),
                Tone::Strong,
                pressed == Some(npid),
                presses.travel(npid, pressed == Some(npid)),
            );
            hits.push(SheetHit {
                rect: fp::bounds(layout::MARGIN, new_y, FULL, size::CONTROL_MD),
                action: SheetAction::NewTab,
                press_id: npid,
            });
        }
        Sheet::Menu(active_tab) => {
            let seg_idx = match active_tab {
                MenuTab::Actions => 0,
                MenuTab::Bookmarks => 1,
                MenuTab::History => 2,
            };
            parts::segmented(
                cv,
                fonts,
                layout::MARGIN,
                body_y,
                FULL,
                &["Actions", "Bookmarks", "History"],
                seg_idx as f32,
                seg_idx,
                false,
            );
            let seg_w = FULL / 3.0;
            for (i, mt) in [MenuTab::Actions, MenuTab::Bookmarks, MenuTab::History].iter().enumerate() {
                hits.push(SheetHit {
                    rect: fp::bounds(layout::MARGIN + i as f32 * seg_w, body_y, seg_w, size::CONTROL_MD),
                    action: SheetAction::MenuSwitch(*mt),
                    press_id: 7000 + i as u64,
                });
            }

            let content_y = body_y + size::CONTROL_MD + space::S16;
            let tab = tabs.current();
            match active_tab {
                MenuTab::Actions => {
                    let is_web = tab.location != Location::Start;
                    let bookmarked = is_web && store.is_bookmarked(&tab.location.text());
                    let mut items: Vec<(String, &'static str, Option<String>, SheetAction, bool)> = Vec::new();
                    if is_web {
                        items.push((
                            if bookmarked { "Remove Bookmark".into() } else { "Bookmark Page".into() },
                            "bookmark",
                            None,
                            SheetAction::ToggleBookmark,
                            true,
                        ));
                        items.push((
                            if tab.reader_mode { "Exit Reader Mode".into() } else { "Reader Mode".into() },
                            "book",
                            if tab.reader.is_some() { None } else { Some("Unavailable".into()) },
                            SheetAction::ToggleReader,
                            tab.reader.is_some(),
                        ));
                        if glass.is_visible() {
                            items.push((
                                if glass.is_live() {
                                    "Switch to Native (0-JS)".into()
                                } else {
                                    "Open in Live Mode".into()
                                },
                                "globe",
                                Some(if glass.is_live() { "Live".into() } else { "Mac WKWebView".into() }),
                                SheetAction::ToggleGlass,
                                true,
                            ));
                        }
                        items.push(("Reload Page".into(), "refresh", None, SheetAction::Reload, true));
                    }
                    items.push((
                        "Privacy & Security".into(),
                        "shield",
                        Some(format!("{blocked_total} blocked")),
                        SheetAction::OpenSecurity,
                        true,
                    ));
                    items.push((
                        "Clear History & Cache".into(),
                        "trash",
                        Some(format!("{} visits", store.history.len())),
                        SheetAction::ClearHistoryAndCache,
                        true,
                    ));

                    let item_count = items.len();
                    let row_h = 52.0;
                    let plate_h = item_count as f32 * row_h;
                    fp::tile(cv, fp::bounds(layout::MARGIN, content_y, FULL, plate_h), b.key);
                    for (i, (label, icon_name, val, action, enabled)) in items.into_iter().enumerate() {
                        let ry = content_y + i as f32 * row_h;
                        let pid = 7100 + i as u64;
                        if enabled && pressed == Some(pid) {
                            let prev = cv.clip();
                            cv.set_clip(prev.intersect(fp::bounds(layout::MARGIN, ry, FULL, row_h)));
                            fp::tile(cv, fp::bounds(layout::MARGIN, content_y, FULL, plate_h), b.key_pressed);
                            cv.set_clip(prev);
                        }
                        let ink = if enabled { b.ink_1 } else { b.ink_4 };
                        draw_icon(
                            cv,
                            icon_name,
                            layout::MARGIN + layout::PAD_LG,
                            ry + (row_h - size::ICON_SM) / 2.0,
                            size::ICON_SM,
                            ink,
                        );
                        let lx = layout::MARGIN + layout::PAD_LG + size::ICON_SM + space::S12;
                        fonts.label(cv, t.label, &label, lx, ry + (row_h - t.label.line) / 2.0, ink);
                        if let Some(v) = val {
                            fonts.label_end(
                                cv,
                                t.caption,
                                &v,
                                layout::MARGIN + FULL - layout::PAD_LG,
                                ry + (row_h - t.caption.line) / 2.0,
                                b.ink_3,
                            );
                        }
                        if i + 1 < item_count {
                            parts::hairline(cv, layout::MARGIN + layout::PAD_LG, ry + row_h, FULL - 2.0 * layout::PAD_LG, b);
                        }
                        if enabled {
                            hits.push(SheetHit {
                                rect: fp::bounds(layout::MARGIN, ry, FULL, row_h),
                                action,
                                press_id: pid,
                            });
                        }
                    }
                }
                MenuTab::Bookmarks => {
                    if store.bookmarks.is_empty() {
                        fonts.label(cv, t.body, "No bookmarks saved yet.", layout::INSET, content_y + space::S12, g.ink_2);
                    } else {
                        let row_h = 52.0;
                        let max_n = ((H - content_y - space::S24) / row_h).floor().max(1.0) as usize;
                        let count = store.bookmarks.len().min(max_n);
                        let plate_h = count as f32 * row_h;
                        fp::tile(cv, fp::bounds(layout::MARGIN, content_y, FULL, plate_h), b.key);
                        for (i, bm) in store.bookmarks.iter().take(count).enumerate() {
                            let ry = content_y + i as f32 * row_h;
                            let pid = 7200 + i as u64;
                            let dpid = 7300 + i as u64;
                            if pressed == Some(pid) {
                                let prev = cv.clip();
                                cv.set_clip(prev.intersect(fp::bounds(layout::MARGIN, ry, FULL, row_h)));
                                fp::tile(cv, fp::bounds(layout::MARGIN, content_y, FULL, plate_h), b.key_pressed);
                                cv.set_clip(prev);
                            }
                            let left = layout::MARGIN + layout::PAD_LG;
                            let tw = FULL - 2.0 * layout::PAD_LG - size::CONTROL_SM - space::S8;
                            parts::clip(cv, fonts, t.label, &bm.title, left, ry + 8.0, tw, b.ink_1);
                            parts::clip(cv, fonts, t.micro, &host_label(&bm.url), left, ry + 28.0, tw, b.ink_3);

                            let dx = layout::MARGIN + FULL - layout::PAD - size::CONTROL_SM;
                            let dy = ry + (row_h - size::CONTROL_SM) / 2.0;
                            fp::icon(
                                cv,
                                "trash",
                                dx + (size::CONTROL_SM - size::ICON_XS) / 2.0,
                                dy + (size::CONTROL_SM - size::ICON_XS) / 2.0,
                                size::ICON_XS,
                                b.ink_3,
                            );
                            if i + 1 < count {
                                parts::hairline(cv, left, ry + row_h, FULL - 2.0 * layout::PAD_LG, b);
                            }
                            hits.push(SheetHit {
                                rect: fp::bounds(dx - 4.0, ry, size::CONTROL_SM + 12.0, row_h),
                                action: SheetAction::RemoveBookmark(i),
                                press_id: dpid,
                            });
                            hits.push(SheetHit {
                                rect: fp::bounds(layout::MARGIN, ry, FULL - size::CONTROL_SM - 16.0, row_h),
                                action: SheetAction::OpenUrl(bm.url.clone()),
                                press_id: pid,
                            });
                        }
                    }
                }
                MenuTab::History => {
                    if store.history.is_empty() {
                        fonts.label(cv, t.body, "No browsing history.", layout::INSET, content_y + space::S12, g.ink_2);
                    } else {
                        let row_h = 52.0;
                        let max_n = ((H - content_y - space::S24) / row_h).floor().max(1.0) as usize;
                        let count = store.history.len().min(max_n);
                        let plate_h = count as f32 * row_h;
                        fp::tile(cv, fp::bounds(layout::MARGIN, content_y, FULL, plate_h), b.key);
                        for (i, h) in store.history.iter().take(count).enumerate() {
                            let ry = content_y + i as f32 * row_h;
                            let pid = 7400 + i as u64;
                            if pressed == Some(pid) {
                                let prev = cv.clip();
                                cv.set_clip(prev.intersect(fp::bounds(layout::MARGIN, ry, FULL, row_h)));
                                fp::tile(cv, fp::bounds(layout::MARGIN, content_y, FULL, plate_h), b.key_pressed);
                                cv.set_clip(prev);
                            }
                            let left = layout::MARGIN + layout::PAD_LG;
                            let tw = FULL - 2.0 * layout::PAD_LG - size::ICON_XS - space::S8;
                            parts::clip(cv, fonts, t.label, &h.title, left, ry + 8.0, tw, b.ink_1);
                            parts::clip(cv, fonts, t.micro, &host_label(&h.url), left, ry + 28.0, tw, b.ink_3);
                            fp::icon(
                                cv,
                                "chevron-right",
                                layout::MARGIN + FULL - layout::PAD_LG - size::ICON_XS,
                                ry + (row_h - size::ICON_XS) / 2.0,
                                size::ICON_XS,
                                b.ink_3,
                            );
                            if i + 1 < count {
                                parts::hairline(cv, left, ry + row_h, FULL - 2.0 * layout::PAD_LG, b);
                            }
                            hits.push(SheetHit {
                                rect: fp::bounds(layout::MARGIN, ry, FULL, row_h),
                                action: SheetAction::OpenUrl(h.url.clone()),
                                press_id: pid,
                            });
                        }
                    }
                }
            }
        }
        Sheet::Link { resolved, .. } => {
            parts::clip(cv, fonts, t.data, resolved, layout::INSET, body_y, FULL - space::S24, g.ink_2);
            let list_y = body_y + t.data.line + space::S16;
            let actions = [
                ("Open Link", "arrow-up-right", SheetAction::LinkOpen(resolved.clone())),
                ("Open in New Tab", "plus", SheetAction::LinkOpenNewTab(resolved.clone())),
                ("Bookmark Link", "bookmark", SheetAction::LinkBookmark(resolved.clone())),
                ("Edit URL in Address Bar", "edit", SheetAction::LinkEdit(resolved.clone())),
            ];
            let row_h = 52.0;
            let plate_h = actions.len() as f32 * row_h;
            fp::tile(cv, fp::bounds(layout::MARGIN, list_y, FULL, plate_h), b.key);
            for (i, (label, icon_name, action)) in actions.into_iter().enumerate() {
                let ry = list_y + i as f32 * row_h;
                let pid = 8000 + i as u64;
                if pressed == Some(pid) {
                    let prev = cv.clip();
                    cv.set_clip(prev.intersect(fp::bounds(layout::MARGIN, ry, FULL, row_h)));
                    fp::tile(cv, fp::bounds(layout::MARGIN, list_y, FULL, plate_h), b.key_pressed);
                    cv.set_clip(prev);
                }
                draw_icon(
                    cv,
                    icon_name,
                    layout::MARGIN + layout::PAD_LG,
                    ry + (row_h - size::ICON_SM) / 2.0,
                    size::ICON_SM,
                    b.ink_1,
                );
                fonts.label(
                    cv,
                    t.label,
                    label,
                    layout::MARGIN + layout::PAD_LG + size::ICON_SM + space::S12,
                    ry + (row_h - t.label.line) / 2.0,
                    b.ink_1,
                );
                if i + 1 < 4 {
                    parts::hairline(cv, layout::MARGIN + layout::PAD_LG, ry + row_h, FULL - 2.0 * layout::PAD_LG, b);
                }
                hits.push(SheetHit {
                    rect: fp::bounds(layout::MARGIN, ry, FULL, row_h),
                    action,
                    press_id: pid,
                });
            }
        }
        Sheet::Security => {
            let tab = tabs.current();
            let (status_title, status_desc, status_color) = match tab.security {
                SecurityKind::SecureHttps => (
                    "HTTPS Verified",
                    "Encrypted connection verified against trusted root certificates.",
                    b.active,
                ),
                SecurityKind::InsecureHttp => (
                    "Plain HTTP",
                    "This connection is unencrypted. Avoid entering sensitive data.",
                    b.caution,
                ),
                SecurityKind::Downgraded => (
                    "Downgraded to HTTP",
                    "This site redirected from HTTPS to unencrypted HTTP.",
                    b.fault,
                ),
                SecurityKind::Error => (
                    "Connection Failed",
                    "The page could not be verified or loaded safely.",
                    b.fault,
                ),
                SecurityKind::Internal => (
                    "Local Start Page",
                    "Built-in Faceplate page rendered offline on VioletOS.",
                    b.active,
                ),
            };
            let card_h = 224.0;
            fp::tile(cv, fp::bounds(layout::MARGIN, body_y, FULL, card_h), b.key);
            let left = layout::MARGIN + layout::PAD_LG;
            parts::lamp(cv, left + 5.0, body_y + 24.0, size::LAMP_MD, status_color);
            fonts.label(cv, t.heading, status_title, left + 18.0, body_y + 13.0, b.ink_1);
            let lines = parts::wrap(fonts, t.body, status_desc, FULL - 2.0 * layout::PAD_LG);
            for (i, line) in lines.iter().take(3).enumerate() {
                fonts.label(cv, t.body, line, left, body_y + 48.0 + i as f32 * t.body.line, b.ink_2);
            }
            parts::hairline(cv, left, body_y + 124.0, FULL - 2.0 * layout::PAD_LG, b);
            fonts.label(cv, t.caption, "Renderer", left, body_y + 138.0, b.ink_2);
            let (engine_val, engine_ink) = match glass {
                GlassBadge::LiveVds => (
                    format!("VioletGlass VDS ({})", glass_host.unwrap_or("Mac")),
                    b.accent,
                ),
                GlassBadge::LiveCanvas => (
                    format!("VioletGlass Live ({})", glass_host.unwrap_or("Mac")),
                    b.accent,
                ),
                GlassBadge::Native | GlassBadge::Hidden => ("Local Phone (0-JS)".into(), b.ink_1),
            };
            fonts.label_end(cv, t.caption, &engine_val, layout::MARGIN + FULL - layout::PAD_LG, body_y + 138.0, engine_ink);
            parts::hairline(cv, left, body_y + 172.0, FULL - 2.0 * layout::PAD_LG, b);
            fonts.label(cv, t.caption, "Privacy Shield", left, body_y + 186.0, b.ink_2);
            let shield_val = if glass.is_live() {
                "Non-persistent session · Isolated".into()
            } else {
                format!("Scripts off · {blocked_total} trackers blocked")
            };
            fonts.label_end(cv, t.caption, &shield_val, layout::MARGIN + FULL - layout::PAD_LG, body_y + 186.0, b.ink_1);
        }
    }

    fp::home_indicator(cv);
    hits
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn error_card_wraps_and_clips_long_unspaced_url_inside_card() {
        fp::refresh();
        let fonts = Typography::load();
        let t = fp::t();
        let inner_w = FULL - 2.0 * layout::PAD_LG;
        let long_url = "http://blog.rongarret.info/2026/12/worst-car-rental-ever-in-the-history-of-the-universe-with-extra-long-slug-segment.html?ref=hn&utm=1234567890";
        let wrapped = wrap_card_lines(&fonts, t.data, long_url, inner_w, 3);
        assert_eq!(wrapped.len(), 3, "long URL should wrap cleanly across 3 lines");
        assert!(
            fonts.width(t.data, &wrapped[0]) <= inner_w,
            "line 0 must fit within card inner width"
        );
        assert!(
            fonts.width(t.data, &wrapped[1]) <= inner_w,
            "line 1 must fit within card inner width"
        );

        let mut cv = Canvas::new(violet::W, violet::H);
        let err = ErrorInfo {
            title: "Could Not Load Page".into(),
            url: long_url.into(),
            reason: "VioletGlass returned HTTP 502: http://blog.rongarret.info/2026/12/worst-car-rental-ever-unspaced-detail".into(),
            is_tls: false,
        };
        let presses = parts::Presses::default();
        draw_error_page(&mut cv, &fonts, &err, VIEW_TOP, VIEW_BOTTOM_IDLE, None, &presses);

        // Verify zero pixels leak into the right margin outside the rounded card!
        let ground = fp::g().chassis | 0xff00_0000;
        let card_right_px = fp::px(layout::MARGIN + FULL) + 2;
        for y in fp::px(VIEW_TOP)..fp::px(VIEW_BOTTOM_IDLE) {
            for x in card_right_px..violet::W as i32 {
                assert_eq!(
                    cv.get(x, y) | 0xff00_0000,
                    ground,
                    "error card text overflowed right margin at ({x}, {y})"
                );
            }
        }
    }
}
