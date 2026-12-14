
typedef unsigned long u64;
typedef unsigned int u32;
typedef unsigned short u16;
typedef unsigned char u8;

#define DWC3        0x04e00000ul
#define SPLASH_BASE 0x5c000000ul

#define GCTL        (DWC3 + 0xc110)
#define GSNPSID     (DWC3 + 0xc120)
#define GEVNTADRLO  (DWC3 + 0xc400)
#define GEVNTADRHI  (DWC3 + 0xc404)
#define GEVNTSIZ    (DWC3 + 0xc408)
#define GEVNTCOUNT  (DWC3 + 0xc40c)
#define DCFG        (DWC3 + 0xc700)
#define DCTL        (DWC3 + 0xc704)
#define DEVTEN      (DWC3 + 0xc708)
#define DSTS        (DWC3 + 0xc70c)
#define DALEPENA    (DWC3 + 0xc720)
#define DEPCMDPAR2(n) (DWC3 + 0xc800 + (u64)(n) * 0x10)
#define DEPCMDPAR1(n) (DWC3 + 0xc804 + (u64)(n) * 0x10)
#define DEPCMDPAR0(n) (DWC3 + 0xc808 + (u64)(n) * 0x10)
#define DEPCMD(n)     (DWC3 + 0xc80c + (u64)(n) * 0x10)

u64 read_counter(void);
u64 read_cntfrq(void);
void psci_reset(void);

static inline u32 rd32(u64 a) { return *(volatile u32 *)a; }
static inline void wr32(u64 a, u32 v) {
    __asm__ volatile("dsb sy" ::: "memory");
    *(volatile u32 *)a = v;
    __asm__ volatile("dsb sy" ::: "memory");
}

static char logbuf[65536];
static u32 loglen;

static void putc_(char c) {
    if (loglen < sizeof(logbuf) - 1) logbuf[loglen++] = c;
}
static void puts_(const char *s) { while (*s) putc_(*s++); }
static void puthex(u64 v) {
    static const char d[] = "0123456789abcdef";
    puts_("0x");
    int st = 0;
    for (int sh = 60; sh >= 0; sh -= 4) {
        u32 x = (u32)((v >> sh) & 15);
        if (x || st || sh == 0) { putc_(d[x]); st = 1; }
    }
}

/* --- DWC3 USB Device Mode (EP0 Control) --- */
struct dwc3_trb {
    u32 bpl, bph, size, ctrl;
} __attribute__((aligned(16)));

static u32 evt_buf[1024] __attribute__((aligned(4096)));
static struct dwc3_trb ep0_trbs[2] __attribute__((aligned(64)));
static u32 ep0_rsc[2];
static int ep0_active[2];
static u8 setup_buf[64] __attribute__((aligned(64)));
static u8 ep0_data_buf[4096] __attribute__((aligned(64)));

static u32 evt_pos = 0;
static int ep0_state = 0; /* 0=SETUP, 1=DATA_IN, 2=STATUS2, 3=STATUS3_OUT */
static u32 ep0_tx_len = 0, ep0_asked = 0;
static int reset_requested = 0;

static u32 depcmd(int ep, u32 cmd, u32 p0, u32 p1, u32 p2) {
    wr32(DEPCMDPAR2(ep), p2);
    wr32(DEPCMDPAR1(ep), p1);
    wr32(DEPCMDPAR0(ep), p0);
    wr32(DEPCMD(ep), cmd | (1u << 10));
    for (int i = 0; i < 1000000; i++) {
        u32 v = rd32(DEPCMD(ep));
        if (!(v & (1u << 10))) return v;
    }
    return 0xffffffffu;
}

static void ep0_cfg(u32 mps, u32 action) {
    /* action: 0=Init, 2=Modify */
    u32 p0 = (mps << 3) | (action << 30);
    u32 p1_out = (1u << 8) | (1u << 10) | (0u << 25);
    u32 p1_in  = (1u << 8) | (1u << 10) | (1u << 25);
    depcmd(0, 1, p0, p1_out, 0);
    depcmd(1, 1, p0, p1_in, 0);
}

static void ep0_end_if_active(int ep) {
    if (ep0_active[ep]) {
        u32 rsc = ep0_rsc[ep] & 0x7fu;
        depcmd(ep, 8u | (1u << 11) | (rsc << 16), 0, 0, 0); /* DEPENDXFER ForceRM */
        ep0_active[ep] = 0;
    }
}

static void ep0_start_trb(int ep, u64 buf_pa, u32 len, u32 trbctl) {
    struct dwc3_trb *t = &ep0_trbs[ep & 1];
    t->bpl = (u32)buf_pa;
    t->bph = (u32)(buf_pa >> 32);
    t->size = len & 0xffffffu;
    t->ctrl = 1u | (1u << 1) | (1u << 10) | (1u << 11) | (trbctl << 4);
    __asm__ volatile("dsb sy" ::: "memory");
    u64 tpa = (u64)t;
    u32 r = depcmd(ep, 6, (u32)(tpa >> 32), (u32)tpa, 0);
    ep0_rsc[ep & 1] = (r >> 16) & 0x7fu;
    ep0_active[ep & 1] = 1;
}

static void ep0_arm_setup(void) {
    ep0_state = 0;
    ep0_start_trb(0, (u64)setup_buf, 8, 2 /* CONTROL_SETUP */);
}

static const u8 dev_desc[] = {
    18, 1, 0x00, 0x02, 0xff, 0x00, 0x00, 64,
    0x09, 0x12, 0x01, 0x00, /* VID 0x1209, PID 0x0001 */
    0x00, 0x01, 1, 2, 3, 1
};
static const u8 cfg_desc[] = {
    9, 2, 18, 0, 1, 1, 0, 0xc0, 50,
    9, 4, 0, 0, 0, 0xff, 0x00, 0x00, 0
};
static const u8 str0[] = { 4, 3, 0x09, 0x04 };
static const u8 qual_desc[] = { 10, 6, 0x00, 0x02, 0xff, 0x00, 0x00, 64, 1, 0 };

static u32 make_str_desc(const char *s, u8 *dst) {
    u32 n = 0;
    while (s[n]) n++;
    dst[0] = (u8)(2 + 2 * n);
    dst[1] = 3;
    for (u32 i = 0; i < n; i++) {
        dst[2 + 2*i] = (u8)s[i];
        dst[3 + 2*i] = 0;
    }
    return 2 + 2 * n;
}

#ifdef FOGONA_JOIN
int fogona_usb_join_word(unsigned, unsigned);
int fogona_usb_join_commit(unsigned);
#ifdef FOGONA_WPA
int fogona_usb_secret_word(unsigned, unsigned);
int fogona_usb_secret_commit(void);
#endif
void fogona_station_failure(void) { psci_reset(); for (;;) __asm__ volatile("wfe"); }
#endif
#ifdef FOGONA_DIAGNOSE_PRODUCT
extern int reset_bootloader(void);
#endif
#ifdef FOGONA_RESET_PRODUCT
extern int reset_open(void);
extern int reset_bootloader(void);
static int reset_finished;
#elif defined(FOGONA_BACKUP)
extern int backup_read(u32, u8 *);
#endif
static void handle_setup(void) {
    u8 bmReq = setup_buf[0];
    u8 bReq  = setup_buf[1];
    u16 wVal = (u16)(setup_buf[2] | (setup_buf[3] << 8));
    u16 wIdx = (u16)(setup_buf[4] | (setup_buf[5] << 8));
    u16 wLen = (u16)(setup_buf[6] | (setup_buf[7] << 8));
    ep0_tx_len = 0;
    ep0_asked = wLen;
    (void)wIdx;

    if ((bmReq & 0x60) == 0x00) {
        /* Standard request */
        if (bReq == 5) { /* SET_ADDRESS */
            u32 dcfg = rd32(DCFG) & ~(0x7fu << 3);
            wr32(DCFG, dcfg | ((u32)(wVal & 0x7f) << 3));
            ep0_state = 2; /* STATUS2 on EP0 IN */
            return;
        }
        if (bReq == 9) { /* SET_CONFIGURATION */
            ep0_state = 2;
            return;
        }
        if (bReq == 6) { /* GET_DESCRIPTOR */
            u8 dtype = (u8)(wVal >> 8), didx = (u8)(wVal & 0xff);
            u32 len = 0;
            if (dtype == 1) {
                len = sizeof(dev_desc);
                for (u32 i = 0; i < len; i++) ep0_data_buf[i] = dev_desc[i];
            } else if (dtype == 2) {
                len = sizeof(cfg_desc);
                for (u32 i = 0; i < len; i++) ep0_data_buf[i] = cfg_desc[i];
            } else if (dtype == 6) {
                len = sizeof(qual_desc);
                for (u32 i = 0; i < len; i++) ep0_data_buf[i] = qual_desc[i];
            } else if (dtype == 3) {
                if (didx == 0) { len = sizeof(str0); for (u32 i = 0; i < len; i++) ep0_data_buf[i] = str0[i]; }
                else if (didx == 1) len = make_str_desc("VioletOS", ep0_data_buf);
#ifdef FOGONA_RESET_PRODUCT
                else if (didx == 2) len = make_str_desc(FOGONA_RESET_PRODUCT, ep0_data_buf);
#elif defined(FOGONA_DIAGNOSE_PRODUCT)
                else if (didx == 2) len = make_str_desc(FOGONA_DIAGNOSE_PRODUCT, ep0_data_buf);
#elif defined(FOGONA_BACKUP)
                else if (didx == 2) len = make_str_desc("VioletOS Fogona Backup", ep0_data_buf);
#else
                else if (didx == 2) len = make_str_desc("VioletOS Fogona", ep0_data_buf);
#endif
                else if (didx == 3) len = make_str_desc("FOGONA01", ep0_data_buf);
            }
            if (len > 0) {
                if (len > wLen) len = wLen;
                ep0_tx_len = len;
                ep0_state = 1;
                ep0_start_trb(1, (u64)ep0_data_buf, ep0_tx_len, 5);
                return;
            }
        }
        if (bReq == 0 && wLen == 2) { /* GET_STATUS */
            ep0_data_buf[0] = 1; ep0_data_buf[1] = 0;
            ep0_tx_len = 2; ep0_state = 1;
            ep0_start_trb(1, (u64)ep0_data_buf, 2, 5);
            return;
        }
    } else if ((bmReq & 0x60) == 0x40) {
#ifdef FOGONA_JOIN
        if (bmReq == 0x40 && !wLen && ((bReq == 0x55 && fogona_usb_join_word(wVal,wIdx)) ||
            (bReq == 0x56 && fogona_usb_join_commit(wVal)))) {
            ep0_state=2; return;
        }
#endif
#ifdef FOGONA_WPA
        if (bmReq == 0x40 && !wLen && ((bReq == 0x57 && fogona_usb_secret_word(wVal,wIdx)) ||
            (bReq == 0x58 && fogona_usb_secret_commit()))) {
            ep0_state=2; return;
        }
#endif
#if defined(FOGONA_BACKUP) && !defined(FOGONA_RESET_PRODUCT)
        if (bmReq == 0xc0 && bReq == 0x60 && wLen == sizeof(ep0_data_buf)
            && backup_read(((u32)wIdx << 16) | wVal, ep0_data_buf)) {
            ep0_tx_len = wLen;
            ep0_state = 1;
            ep0_start_trb(1, (u64)ep0_data_buf, wLen, 5);
            return;
        }
#endif
        /* Vendor request */
        if (bReq == 0x51 || bReq == 0x52) { /* Read log chunk: wValue = offset / 256 */
            u32 off = (u32)wVal * 256u;
            u32 avail = (off < loglen) ? (loglen - off) : 0;
            u32 len = avail;
            if (len > wLen) len = wLen;
            if (len > sizeof(ep0_data_buf)) len = sizeof(ep0_data_buf);
            for (u32 i = 0; i < len; i++) ep0_data_buf[i] = (u8)logbuf[off + i];
            ep0_tx_len = len;
            ep0_state = 1;
            ep0_start_trb(1, (u64)ep0_data_buf, ep0_tx_len, 5);
            return;
        }
#ifdef FOGONA_RESET_PRODUCT
        if (bmReq == 0x40 && !wLen && reset_finished
            && (bReq == 0x5f || (bReq == 0x5e && reset_bootloader()))) {
#elif defined(FOGONA_DIAGNOSE_PRODUCT)
        if (bmReq == 0x40 && !wLen && bReq == 0x5e && reset_bootloader()) {
#else
        if (bReq == 0x5f) { /* Reboot now */
#endif
            reset_requested = 1;
            ep0_state = 2;
            return;
        }
    }
    /* Unknown request -> STALL EP0 OUT and re-arm SETUP */
    depcmd(0, 4, 0, 0, 0);
    ep0_arm_setup();
}

static void dwc3_init(void) {
    /* Stop & device soft reset (keeps ABL's PHY & clocks intact) */
    wr32(DCTL, rd32(DCTL) & ~(1u << 31));
    for (int i = 0; i < 100000; i++) if (rd32(DSTS) & (1u << 22)) break;
    wr32(DCTL, (1u << 30));
    for (int i = 0; i < 1000000; i++) if (!(rd32(DCTL) & (1u << 30))) break;

    /* Ensure GCTL is Device mode (PRTCAPDIR=2) and disable clock gating */
    u32 gctl = rd32(GCTL);
    gctl = (gctl & ~(3u << 12)) | (2u << 12) | 1u;
    wr32(GCTL, gctl);

    /* Ensure HS/SS PHYs are not suspended */
    wr32(DWC3 + 0xc200, rd32(DWC3 + 0xc200) & ~(1u << 6));
    wr32(DWC3 + 0xc2c0, rd32(DWC3 + 0xc2c0) & ~(1u << 17));

    /* Qualcomm QSCRATCH: force UTMI_OTG_VBUS_VALID (bit 20) + SW_SESSVLD_SEL (bit 28) */
    puts_("QSCRATCH before: HS_PHY="); puthex(rd32(DWC3 + 0xf8810));
    puts_(" SS_PHY="); puthex(rd32(DWC3 + 0xf8830));
    puts_(" GEN="); puthex(rd32(DWC3 + 0xf8808)); puts_("\n");
    wr32(DWC3 + 0xf8810, rd32(DWC3 + 0xf8810) | (1u << 20) | (1u << 28));
    wr32(DWC3 + 0xf8830, rd32(DWC3 + 0xf8830) | (1u << 24));

    /* Event buffer */
    u64 epa = (u64)evt_buf;
    wr32(GEVNTADRLO, (u32)epa);
    wr32(GEVNTADRHI, (u32)(epa >> 32));
    wr32(GEVNTSIZ, sizeof(evt_buf));
    u32 cnt = rd32(GEVNTCOUNT) & 0xffffu;
    if (cnt) wr32(GEVNTCOUNT, cnt);
    evt_pos = 0;

    /* Device config: High Speed (0), DEVADDR=0, NUMP=1 */
    wr32(DCFG, (1u << 17) | 0u);
    wr32(DEVTEN, 0x07u); /* Disconnect, USB Reset, ConnectDone */

    /* Configure EP0 OUT (0) and EP0 IN (1) */
    depcmd(0, 9, 0, 0, 0); /* DEPSTARTCFG XferRscIdx=0 */
    ep0_cfg(64, 0);
    depcmd(0, 2, 1, 0, 0); /* DEPXFERCFG */
    depcmd(1, 2, 1, 0, 0);
    wr32(DALEPENA, 0x3u);

    ep0_arm_setup();

    /* RUN_STOP = 1 -> attach D+ pullup! */
    wr32(DCTL, rd32(DCTL) | (1u << 31));
}

void live_usb_poll(void) {
    u32 cnt = rd32(GEVNTCOUNT) & 0xfffcu;
    while (cnt >= 4) {
        __asm__ volatile("dsb sy" ::: "memory");
        u32 ev = evt_buf[evt_pos >> 2];
        evt_pos = (evt_pos + 4) & (sizeof(evt_buf) - 1);
        wr32(GEVNTCOUNT, 4);
        cnt -= 4;

        if (ev & 1u) {
            /* Device event */
            u32 type = (ev >> 8) & 0xfu;
            if (type == 1) { /* USB Reset */
                ep0_end_if_active(1);
                if (ep0_state != 0) ep0_end_if_active(0);
                wr32(DCFG, rd32(DCFG) & ~(0x7fu << 3));
                depcmd(0, 5, 0, 0, 0); /* clear stall */
                if (!ep0_active[0]) ep0_arm_setup();
            } else if (type == 2) { /* Connect Done */
                u32 spd = rd32(DSTS) & 7u;
                ep0_cfg(spd == 4 ? 512 : 64, 2 /* Modify */);
            }
        } else {
            /* Endpoint event */
            u32 ep = (ev >> 1) & 0x1fu;
            u32 type = (ev >> 6) & 0xfu;
            u32 status = (ev >> 12) & 0x3u;
            if (type == 1) { /* XferComplete */
                if (ep < 2) ep0_active[ep] = 0;
                if (ep == 0 && ep0_state == 0) {
                    handle_setup();
                } else if (ep == 1 && ep0_state == 1) {
                    if (ep0_tx_len && ep0_tx_len < ep0_asked && !(ep0_tx_len & 63u)) {
                        /* Shorter than asked and it fills its last packet: an
                         * empty one ends it, or the Mac waits for the rest. */
                        ep0_tx_len = 0;
                        ep0_start_trb(1, (u64)ep0_data_buf, 0, 5);
                    } else {
                        ep0_state = 3; /* wait for STATUS3 on EP0 OUT */
                    }
                } else if ((ep == 1 && ep0_state == 2) || (ep == 0 && ep0_state == 3)) {
                    if (reset_requested) {
                        wr32(DCTL, rd32(DCTL) & ~(1u << 31));
                        for (volatile int d = 0; d < 2000000; d++) {}
                        psci_reset();
                    }
                    ep0_arm_setup();
                }
            } else if (type == 3) { /* XferNotReady */
                if (ep == 1 && ep0_state == 2 && status == 2) {
                    ep0_start_trb(1, (u64)ep0_data_buf, 0, 3 /* CONTROL_STATUS2 */);
                } else if (ep == 0 && ep0_state == 3 && status == 2) {
                    ep0_start_trb(0, (u64)ep0_data_buf, 0, 4 /* CONTROL_STATUS3 */);
                }
            }
        }
    }
}


static void pump_for(u64 ticks) {
    u64 until = read_counter() + ticks;
    while (read_counter() < until) live_usb_poll();
}

void live_modem_log(const char *msg, u64 value) {
    puts_(msg);
    puthex(value);
    putc_('\n');
    pump_for(read_cntfrq() / 90);
}

void live_reason_text(const volatile u8 *reason, unsigned bytes) {
    puts_("modem fatal reason: ");
    if (bytes > 160) bytes = 160;
    for (unsigned i = 0; i < bytes; ++i) {
        unsigned c = reason[i];
        if (!c) break;
        putc_(c >= 32 && c < 127 ? (char)c : '.');
    }
    putc_('\n');
    pump_for(read_cntfrq() / 10);
}

extern __attribute__((visibility("hidden"))) const u8 modem_blob[], modem_blob_end[];
void fogona_modem_boot(const u8 *, u64, void (*)(const char *, u64));
static int usb_live;

void fault_report(u64 entry) {
    (void)entry;
    if (usb_live) {
        u64 current, esr, elr, far;
        __asm__ volatile("mrs %0, CurrentEL" : "=r"(current));
        if (current == 4)
            __asm__ volatile("mrs %0, esr_el1; mrs %1, elr_el1; mrs %2, far_el1"
                             : "=r"(esr), "=r"(elr), "=r"(far));
        else
            __asm__ volatile("mrs %0, esr_el2; mrs %1, elr_el2; mrs %2, far_el2"
                             : "=r"(esr), "=r"(elr), "=r"(far));
        live_modem_log("loader fault ESR ", esr);
        live_modem_log("loader fault ELR ", elr);
        live_modem_log("loader fault FAR ", far);
        pump_for(3 * read_cntfrq());
    }
    psci_reset();
    for (;;) __asm__ volatile("wfe");
}

#ifndef FOGONA_BACKUP
#include "power.inc"
#endif

void probe_main(u64 fdt, u64 entry, u64 img0, u64 img1) {
    u64 el = 0, midr = 0, mpidr = 0, pfr0 = 0, sctlr = 0;
    __asm__ volatile("mrs %0, CurrentEL" : "=r"(el));
    __asm__ volatile("mrs %0, midr_el1" : "=r"(midr));
    __asm__ volatile("mrs %0, mpidr_el1" : "=r"(mpidr));
    __asm__ volatile("mrs %0, id_aa64pfr0_el1" : "=r"(pfr0));
    __asm__ volatile("mrs %0, sctlr_el1" : "=r"(sctlr));

    puts_("=== VioletOS DWC3 Live Console on fogona (Moto G Play 2024) ===\n");
    puts_("EL="); puthex(el >> 2);
    puts_(" MIDR="); puthex(midr);
    puts_(" MPIDR="); puthex(mpidr);
    puts_(" PFR0="); puthex(pfr0);
    puts_(" SCTLR="); puthex(sctlr);
    puts_(" CNTFRQ="); puthex(read_cntfrq()); puts_("\n");
    puts_("img="); puthex(img0); puts_(".."); puthex(img1);
    puts_(" fdt="); puthex(fdt); puts_("\n");
    puts_("DWC3 GSNPSID="); puthex(rd32(GSNPSID));
    puts_(" GCTL="); puthex(rd32(GCTL));
    puts_(" DSTS="); puthex(rd32(DSTS)); puts_("\n");

    /* Paint violet + white stripes to splash_region @ 0x5c000000 */
    volatile u32 *fb = (volatile u32 *)SPLASH_BASE;
    for (u32 i = 0; i < 0x100000 / 4; i++) fb[i] = 0xffb030c0u;
    for (u32 i = 0x100000 / 4; i < 0x180000 / 4; i++) fb[i] = 0xffffffffu;
    __asm__ volatile("dsb sy" ::: "memory");
    puts_("splash_region painted @ 0x5c000000\n");


    dwc3_init();

    /* Serve USB for up to 35 seconds (or until Mac sends 0x5F reset) */
    u64 hz = read_cntfrq();
    if (!hz) hz = 19200000ul;
    usb_live = 1;
#ifndef FOGONA_DIAGNOSE_PRODUCT
    pump_for(3 * hz);
#endif
#if defined(FOGONA_WPA) || defined(FOGONA_DIAGNOSE_PRODUCT)
    if (img0 != 0x40000000ul) {
        live_modem_log("wrong probe load address ",img0);
        pump_for(2 * hz);
        psci_reset();
        for (;;) __asm__ volatile("wfe");
    }
#endif
#ifdef FOGONA_RESET_PRODUCT
    int ok = reset_open();
    reset_finished = 1;
    live_modem_log("reset result ", ok);
    for (;;) live_usb_poll();
#elif defined(FOGONA_DIAGNOSE_PRODUCT)
    extern int backup_open(void);
    live_modem_log("diagnose ready ", backup_open());
    // Never automatically boot an unproven slot after disconnect.
    for (;;) live_usb_poll();
#elif defined(FOGONA_BACKUP)
    extern int backup_open(void);
    live_modem_log("violetdata ready ", backup_open());
    u64 until = read_counter() + 1800 * hz;
#else
    live_modem_log("modem image bytes ", modem_blob_end - modem_blob);
    extern int rfs_prepare(void (*)(const char *, unsigned long));
    if (rfs_prepare(live_modem_log)) fogona_modem_boot(modem_blob, modem_blob_end - modem_blob, live_modem_log);
    live_modem_log("modem probe completed ", 0);
#ifdef FOGONA_WPA
    u64 until = entry + 120 * hz;
#else
    u64 until = entry + 65 * hz;
#endif
#endif
#if !defined(FOGONA_RESET_PRODUCT) && !defined(FOGONA_DIAGNOSE_PRODUCT)
    while (read_counter() < until) {
        live_usb_poll();
    }
    wr32(DCTL, rd32(DCTL) & ~(1u << 31));
    psci_reset();
    for (;;) __asm__ volatile("wfe");
#endif
}
