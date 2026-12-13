/* Phase 1 read-only / zero-flash RAM-boot fingerprint probe for Moto G Play 2024 (fogona).
 *
 * Compiled and invoked from loader.c ONLY when -DFOGONA_FP_PROBE (--fp-probe) is set.
 * Runs at EL1 with MMU/D-cache off (identity-mapped physical addresses) before seL4 starts:
 *   1. Passive strictly read-only UFS `persist` GPT + ext4 scan (/fps/vendor_id,
 *      /fps/last_vendor_id). ZERO UFS write commands; saves/restores UFSHCI queue regs
 *      under AP hardware watchdog guard.
 *   2. Normal-World TLMM GPIO liveness: ONLY touches GPIO 83 (IRQ, 0x00553000),
 *      GPIO 104 (RST, 0x00968000), GPIO 108 (LDO_EN, 0x0096c000).
 *      NEVER touches TZ-locked GPIOs 14..17 or QUPv3 SE5 (0x04a94000).
 *   3. Qualcomm SM6225 QSEE 5.10 SHMBridge + QSEECOM live SMC probe:
 *      - Registers one 8 MiB 4 MiB-aligned SHMBridge at 0xf2400000..0xf2bfffff
 *        (strictly free uncached DRAM, <4 GiB, zero overlap with loader/seL4/pstore/TZ/ADSP/modem/2G pool).
 *      - Registers optional 4 KiB QSEE log ring (0x72000106) and inspects IMEM 0x0c125720 on error.
 *      - Runs APP_LOOKUP for commonlib64, keymaster64, fpctzapp, fngap64.
 *      - Starts the detected signed TA (fpctzapp or fngap64; falls back if persist is absent),
 *        executes its minimal HWID query (FPC1520: INIT + readHardwareID + build info;
 *        Chipone ICNF7318: PRE_INIT + optional Keymaster HMAC key + INIT + GET_TEE_INFO + READ_REG),
 *        logs the response (and embedded fpCoreTA / QSEE / TZ logs on error), shuts down the TA,
 *        and deletes the SHMBridge cleanly.
 *   4. Always falls through to normal seL4 boot so `fogona-host log` is readable and
 *      `--timeout-sec 60` + AP hardware watchdog auto-reboot back to normal VioletOS.
 */

#include <stdint.h>
#include "fp_ext4.h"

typedef void (*fp_log_str_fn)(const char *);
typedef void (*fp_log_hex_fn)(const char *, unsigned long);

extern unsigned long read_counter(void);
extern unsigned long read_cntfrq(void);

extern const uint8_t fp_fpc_ta_blob[], fp_fpc_ta_blob_end[];
extern const uint8_t fp_chipone_ta_blob[], fp_chipone_ta_blob_end[];

/* --------------------------------------------------------------------------
 * Dedicated clean DRAM scratch layout: 0xf2000000..0xf2c00fff (12 MiB + 4 KiB)
 * Free on fogona (Bank 2 0xc0000000..0x1_40000000; clear of 2 GiB pool at
 * 0xc8000000..0xefffffff, Camera at 0xf0000000..0xf0ffffff, and kernel RAM at 0xf4000000).
 * -------------------------------------------------------------------------- */
enum {
    FP_UFS_TRD       = 0xf2000000u, /* 4 KiB UFSHCI Transfer Request Descriptor */
    FP_UFS_UCD       = 0xf2001000u, /* 4 KiB UFSHCI Command Descriptor + PRDT */
    FP_UFS_DATA      = 0xf2002000u, /* 4 KiB UFSHCI single-block DMA target */
    FP_EXT4_SCRATCH  = 0xf2004000u, /* 8 KiB ext4 working buffer */
    FP_GPT_BUF       = 0xf2008000u, /* 16 KiB GPT entry table copy */

    /* 8 MiB contiguous SHMBridge region (4 MiB aligned, < 4 GiB). */
    FP_SHM_BASE      = 0xf2400000u,
    FP_SHM_SIZE      = 0x00800000u, /* 8 MiB: 0xf2400000..0xf2bfffff */

    FP_SHM_FW_BUF    = 0xf2400000u, /* 4 MiB TA split-ELF load buffer */
    FP_SHM_FW_MAX    = 0x00400000u,

    /* 1 MiB shared req/rsp area (Chipone uses 0x40040 req + 0x44080 rsp = 0x840c0). */
    FP_SHM_REQ_BUF   = 0xf2800000u,
    FP_CHIP_REQ_LEN  = 0x00040040u, /* 262,208 B */
    FP_CHIP_RSP_BUF  = 0xf2840040u, /* immediately follows req_buf (64 B aligned) */
    FP_CHIP_RSP_LEN  = 0x00044080u, /* 278,656 B */

    /* FPC1520 send_modified_cmd buffers (64 B req/rsp + 4 KiB payload). */
    FP_FPC_REQ_BUF   = 0xf2800000u,
    FP_FPC_RSP_BUF   = 0xf2800040u,
    FP_FPC_REQ_LEN   = 0x00000040u,
    FP_FPC_RSP_LEN   = 0x00000040u,
    FP_SHM_FPC_PAY   = 0xf2900000u, /* 4 KiB-aligned FPC payload buffer */
    FP_FPC_PAY_SIZE  = 0x00001000u,

    /* Keymaster64 get_auth_token_key buffer (0x40 req + 0x3c0 rsp) + Gatekeeper CBOR buf. */
    FP_SHM_KM_REQ    = 0xf2910000u,
    FP_SHM_KM_RSP    = 0xf2910040u,
    FP_KM_REQ_LEN    = 0x00000040u,
    FP_KM_RSP_LEN    = 0x000003c0u,
    FP_SHM_GK_REQ    = 0xf2911000u,
    FP_SHM_GK_RSP    = 0xf2911200u,
    FP_GK_RSP_LEN    = 0x00000200u,

    /* Control / metadata buffers inside 8 MiB main SHMBridge. */
    FP_SHM_NAME_BUF  = 0xf2920000u, /* 4 KiB app name lookup string */
    FP_SHM_EXT_ARGS  = 0xf2921000u, /* 4 KiB SMC ext_args[7] */
    FP_SHM_SGLIST    = 0xf2922000u, /* 4 KiB APP_SEND_WHITELIST sglist */

    /* QSEE 5.10 listener shared buffers (4 KiB-aligned inside 8 MiB SHMBridge). */
    FP_SHM_LIS_RPMB  = 0xf2940000u, /* 20 KiB: listener 0x2000 (RPMB stub -> zero UFS touch) */
    FP_LIS_RPMB_LEN  = 0x00005000u,
    FP_SHM_LIS_TIME  = 0xf2950000u, /* 20 KiB: listener 0x000B (Time) */
    FP_LIS_TIME_LEN  = 0x00005000u,
    FP_SHM_LIS_GPFS  = 0xf2980000u, /* 512 KiB: listener 0x7000 (in-RAM GPFS/SFS) */
    FP_LIS_GPFS_LEN  = 0x00080000u,

    /* In-RAM virtual GPFS backing store in clean Normal-World DRAM (outside SHMBridge). */
    FP_GPFS_VFS_PA   = 0xf2020000u, /* 8 slots x 64 KiB = ~528 KiB (ends < 0xf20b0000) */

    /* Dedicated persistent 4 KiB SHMBridge for REGISTER_QSEE_LOG (never deleted,
     * since QSEE has no unregister-log call and retains this pointer). */
    FP_SHM_QSEE_LOG  = 0xf2c00000u,
    FP_QSEE_LOG_SIZE = 0x00001000u,

    /* Hardware addresses (verified against fogona handoff.dts & pinctrl-khaje.c). */
    FP_AP_WDT        = 0x0f017000u,
    FP_AP_WDT_HZ     = 32765u,
    FP_UFS_HCI       = 0x04804000u,
    FP_UFS_BLOCK     = 4096u,

    /* Normal-World TLMM GPIOs ONLY (NEVER touch TZ GPIOs 14..17 or SE5 0x04a94000). */
    FP_GPIO_IRQ      = 0x00553000u, /* GPIO 83 (WEST tile 0x00500000 + 83*0x1000) */
    FP_GPIO_RST      = 0x00968000u, /* GPIO 104 (SOUTH tile 0x00900000 + 104*0x1000) */
    FP_GPIO_LDO      = 0x0096c000u, /* GPIO 108 (SOUTH tile 0x00900000 + 108*0x1000) */

    FP_IMEM_TZ_DIAG  = 0x0c125720u, /* IMEM pointer to 0x3000-byte struct tzdbg_t */
};

enum {
    FP_VENDOR_UNKNOWN = 0,
    FP_VENDOR_FPC     = 1,
    FP_VENDOR_CHIPONE = 2,
};

/* Qualcomm SM6225 QSEE 5.10 + SHMBridge 64-bit SMCCC IDs. */
enum {
    SCM_SHMBRIDGE_ENABLE   = 0x42000c1cu,
    SCM_SHMBRIDGE_DELETE   = 0x42000c1du,
    SCM_SHMBRIDGE_CREATE   = 0x42000c1eu,
    SCM_WAITQ_RESUME       = 0x42002402u,
    SCM_WAITQ_ACK          = 0x42002403u,

    QSEOS_APP_START        = 0x72000101u,
    QSEOS_APP_SHUTDOWN     = 0x72000102u,
    QSEOS_APP_LOOKUP       = 0x72000103u,
    QSEOS_REGISTER_LOG     = 0x72000106u,
    QSEOS_LISTENER_REG_LEG = 0x72000201u,
    QSEOS_LISTENER_DEREG   = 0x72000202u,
    QSEOS_LISTENER_RESP    = 0x72000203u,
    QSEOS_APP_SEND         = 0x70000001u,
    QSEOS_APP_SEND_WL      = 0x70000006u,

    QSEE_LID_TIME          = 0x000bu,
    QSEE_LID_RPMB          = 0x2000u,
    QSEE_LID_GPFS          = 0x7000u,
};

static fp_log_str_fn g_logs;
static fp_log_hex_fn g_logx;

static inline void fp_fence(void) { __asm__ volatile("dsb sy" ::: "memory"); }

static inline uint32_t fp_r32(uint64_t a) {
    uint32_t v = *(volatile uint32_t *)a;
    fp_fence();
    return v;
}
static inline void fp_w32(uint64_t a, uint32_t v) {
    fp_fence();
    *(volatile uint32_t *)a = v;
    fp_fence();
}

static void fp_delay_us(uint64_t us) {
    uint64_t hz = read_cntfrq();
    if (!hz) hz = 19200000ul;
    uint64_t ticks = (hz * us) / 1000000ul;
    uint64_t start = read_counter();
    if (!ticks) ticks = 1ul;
    while (read_counter() - start < ticks) {}
}

static void fp_zero(uint64_t dst, uint64_t len) {
    if ((dst & 7ul) == 0) {
        volatile uint64_t *d64 = (volatile uint64_t *)dst;
        uint64_t words = len >> 3;
        for (uint64_t i = 0; i < words; ++i) d64[i] = 0;
        dst += words << 3;
        len &= 7ul;
    }
    volatile uint8_t *p = (volatile uint8_t *)dst;
    for (uint64_t i = 0; i < len; ++i) p[i] = 0;
    fp_fence();
}

static void fp_copy(uint64_t dst, const uint8_t *src, uint64_t len) {
    if (((dst | (uint64_t)src) & 7ul) == 0) {
        volatile uint64_t *d64 = (volatile uint64_t *)dst;
        const uint64_t *s64 = (const uint64_t *)src;
        uint64_t words = len >> 3;
        for (uint64_t i = 0; i < words; ++i) d64[i] = s64[i];
        dst += words << 3;
        src += words << 3;
        len &= 7ul;
    }
    volatile uint8_t *d = (volatile uint8_t *)dst;
    for (uint64_t i = 0; i < len; ++i) d[i] = src[i];
    fp_fence();
}

static int fp_wdt_armed;
static void fp_wdt_arm(void) {
    if (fp_r32(FP_AP_WDT + 8u) & 1u) return; /* already armed externally */
    fp_w32(FP_AP_WDT + 4u, 1u);
    fp_w32(FP_AP_WDT + 0x10u, 8u * FP_AP_WDT_HZ);
    fp_w32(FP_AP_WDT + 0x14u, 12u * FP_AP_WDT_HZ);
    fp_w32(FP_AP_WDT + 8u, 1u);
    fp_wdt_armed = (fp_r32(FP_AP_WDT + 8u) & 1u) != 0;
}
static void fp_wdt_pet(void) {
    if (fp_wdt_armed) fp_w32(FP_AP_WDT + 4u, 1u);
}
static void fp_wdt_disarm(void) {
    if (fp_wdt_armed) {
        fp_w32(FP_AP_WDT + 8u, 0u);
        fp_wdt_armed = 0;
    }
}

static void fp_log_ascii_line(const char *prefix, const volatile uint8_t *buf, int len) {
    char tmp[80];
    int n = len;
    if (n < 0) n = 0;
    if (n > 64) n = 64;
    for (int i = 0; i < n; ++i) {
        uint8_t c = buf[i];
        if (c == '\r' || c == '\n' || c == 0) { n = i; break; }
        tmp[i] = (c >= 0x20 && c < 0x7f) ? (char)c : '.';
    }
    tmp[n] = '\0';
    g_logs(prefix);
    g_logs(tmp);
    g_logs("\n");
}

static void fp_log_ascii_block(const char *header, const volatile uint8_t *buf, uint32_t len) {
    if (!len) return;
    if (len > 1024u) {
        buf += (len - 1024u);
        len = 1024u;
    }
    int any = 0;
    for (uint32_t i = 0; i < len; ++i) {
        if (buf[i] >= 0x20 && buf[i] < 0x7f) { any = 1; break; }
    }
    if (!any) return;
    g_logs(header);
    char line[96];
    unsigned pos = 0;
    for (uint32_t i = 0; i < len; ++i) {
        uint8_t c = buf[i];
        if (!c || c == '\r') continue;
        if (c == '\n' || pos >= sizeof(line) - 1u) {
            line[pos] = '\0';
            if (pos) { g_logs("  "); g_logs(line); g_logs("\n"); }
            pos = 0;
            if (c != '\n' && c >= 0x20 && c < 0x7f) line[pos++] = (char)c;
        } else if (c >= 0x20 && c < 0x7f) {
            line[pos++] = (char)c;
        }
    }
    if (pos) { line[pos] = '\0'; g_logs("  "); g_logs(line); g_logs("\n"); }
}

/* ==========================================================================
 * PART 1: Passive strictly read-only UFS `persist` GPT + ext4 reader
 * ========================================================================== */
struct fp_ufs_part {
    uint32_t lun;
    uint32_t first_lba;
    uint64_t bytes;
    uint32_t cached_lba;
    int cache_valid;
};

static uint64_t fp_le(const volatile uint8_t *p, unsigned n) {
    uint64_t v = 0;
    while (n) v = (v << 8) | p[--n];
    return v;
}

static uint32_t fp_crc32(const volatile uint8_t *p, unsigned n, int gpt_hdr) {
    uint32_t sum = ~0u;
    for (unsigned i = 0; i < n; ++i) {
        sum ^= (gpt_hdr && i >= 16u && i < 20u) ? 0u : p[i];
        for (unsigned b = 0; b < 8u; ++b)
            sum = (sum >> 1) ^ ((0u - (sum & 1u)) & 0xedb88320u);
    }
    return ~sum;
}

/* Strictly READ-ONLY SCSI READ(10) (opcode 0x28) of one 4 KiB UFS block. */
static int fp_ufs_read_block(uint32_t lun, uint32_t lba) {
    /* Never touch TRD/UCD while a previous slot-0 DMA is still in flight. */
    if (fp_r32(FP_UFS_HCI + 0x58u) & 1u) return 0;

    volatile uint32_t *trd = (volatile uint32_t *)(uintptr_t)FP_UFS_TRD;
    volatile uint8_t *ucd = (volatile uint8_t *)(uintptr_t)FP_UFS_UCD;
    volatile uint32_t *prdt = (volatile uint32_t *)(uintptr_t)(FP_UFS_UCD + 1024u);

    for (unsigned i = 0; i < (2u * FP_UFS_BLOCK) / 4u; ++i) trd[i] = 0;
    trd[0] = 0x15000000u; /* DD=2 (Device-to-System read), CT=1 (UFS), INT=1 */
    trd[2] = 15u;         /* OCS = invalid until completed */
    trd[4] = FP_UFS_UCD;
    trd[6] = (128u << 16) | 128u;
    trd[7] = (256u << 16) | 1u;

    ucd[0] = 1u;          /* COMMAND UPIU */
    ucd[1] = 0x40u;       /* R=1 (Read), W=0 */
    ucd[2] = (uint8_t)lun;
    ucd[14] = 0x10u;      /* Expected data transfer length = 4096 (BE at 12..15) */
    ucd[16] = 0x28u;      /* SCSI READ(10) — strictly read-only */
    ucd[18] = (uint8_t)(lba >> 24);
    ucd[19] = (uint8_t)(lba >> 16);
    ucd[20] = (uint8_t)(lba >> 8);
    ucd[21] = (uint8_t)lba;
    ucd[24] = 1u;         /* Transfer length = 1 block (4 KiB) */

    prdt[0] = FP_UFS_DATA;
    prdt[3] = FP_UFS_BLOCK - 1u;

    fp_fence();
    fp_w32(FP_UFS_HCI + 0x58u, 1u); /* UTRLDBR slot 0 */

    uint64_t hz = read_cntfrq();
    if (!hz) hz = 19200000ul;
    uint64_t deadline = read_counter() + hz / 2u;
    while (fp_r32(FP_UFS_HCI + 0x58u) & 1u) {
        if (read_counter() >= deadline) return 0;
    }
    fp_fence();
    return (trd[2] & 15u) == 0u && ucd[512] == 0x21u && ucd[518] == 0u && ucd[519] == 0u;
}

static int fp_gpt_name_eq(const uint8_t *utf16, const char *ascii) {
    for (; *ascii; ++ascii, utf16 += 2) {
        if (utf16[0] != (uint8_t)*ascii || utf16[1] != 0u) return 0;
    }
    return utf16[0] == 0u && utf16[1] == 0u;
}

static int fp_ufs_find_persist_lun(uint32_t lun, struct fp_ufs_part *out) {
    const volatile uint8_t *data = (const volatile uint8_t *)(uintptr_t)FP_UFS_DATA;
    if (!fp_ufs_read_block(lun, 1u)) return 0;
    if (fp_le(data, 8u) != 0x5452415020494645ull) return 0; /* "EFI PART" */

    uint32_t hdr_sz = (uint32_t)fp_le(data + 12u, 4u);
    if (hdr_sz < 92u || hdr_sz > FP_UFS_BLOCK) return 0;
    if (fp_crc32(data, hdr_sz, 1) != (uint32_t)fp_le(data + 16u, 4u)) return 0;

    uint64_t first_u = fp_le(data + 40u, 8u);
    uint64_t last_u = fp_le(data + 48u, 8u);
    uint64_t table = fp_le(data + 72u, 8u);
    uint32_t count = (uint32_t)fp_le(data + 80u, 4u);
    uint32_t esize = (uint32_t)fp_le(data + 84u, 4u);
    uint32_t ecrc = (uint32_t)fp_le(data + 88u, 4u);

    if (table < 2u || table > 0xffffffffull || first_u < table || last_u > 0xffffffffull ||
        last_u < first_u || count == 0u || count > 128u || esize != 128u) {
        return 0;
    }
    uint32_t total = count * esize;
    if (total > 16384u || total > (first_u - table) * FP_UFS_BLOCK) return 0;

    uint8_t *gpt = (uint8_t *)(uintptr_t)FP_GPT_BUF;
    for (uint32_t off = 0; off < total; off += FP_UFS_BLOCK) {
        uint32_t n = total - off;
        if (n > FP_UFS_BLOCK) n = FP_UFS_BLOCK;
        if (!fp_ufs_read_block(lun, (uint32_t)(table + off / FP_UFS_BLOCK))) return 0;
        for (uint32_t i = 0; i < n; ++i) gpt[off + i] = data[i];
    }
    if (fp_crc32(gpt, total, 0) != ecrc) return 0;

    for (uint32_t i = 0; i < count; ++i) {
        const uint8_t *e = gpt + i * 128u;
        if (!fp_gpt_name_eq(e + 56u, "persist")) continue;
        uint64_t first = fp_le(e + 32u, 8u);
        uint64_t last = fp_le(e + 40u, 8u);
        if (first < first_u || last < first || last > last_u || last > 0xffffffffull) return 0;
        out->lun = lun;
        out->first_lba = (uint32_t)first;
        out->bytes = (last - first + 1ull) * FP_UFS_BLOCK;
        out->cached_lba = 0;
        out->cache_valid = 0;
        return 1;
    }
    return 0;
}

static int fp_persist_read_bytes(void *ctx, uint64_t byte_off, void *dst, uint32_t len) {
    struct fp_ufs_part *p = (struct fp_ufs_part *)ctx;
    if (!p || len == 0u) return 0;
    if (byte_off > p->bytes || len > p->bytes - byte_off) return -1;

    uint8_t *out = (uint8_t *)dst;
    const volatile uint8_t *data = (const volatile uint8_t *)(uintptr_t)FP_UFS_DATA;
    uint32_t done = 0;
    while (done < len) {
        uint64_t cur = byte_off + done;
        uint32_t blk = (uint32_t)(cur / FP_UFS_BLOCK);
        uint32_t in_blk = (uint32_t)(cur % FP_UFS_BLOCK);
        uint32_t chunk = FP_UFS_BLOCK - in_blk;
        if (chunk > len - done) chunk = len - done;

        uint32_t lba = p->first_lba + blk;
        if (!p->cache_valid || p->cached_lba != lba) {
            fp_wdt_pet();
            if (!fp_ufs_read_block(p->lun, lba)) return -2;
            p->cached_lba = lba;
            p->cache_valid = 1;
        }
        for (uint32_t i = 0; i < chunk; ++i) out[done + i] = data[in_blk + i];
        done += chunk;
    }
    return 0;
}

static int fp_contains_ci(const uint8_t *buf, int len, const char *needle) {
    int nlen = 0;
    while (needle[nlen]) ++nlen;
    if (nlen == 0 || len < nlen) return 0;
    for (int i = 0; i <= len - nlen; ++i) {
        int ok = 1;
        for (int j = 0; j < nlen; ++j) {
            uint8_t a = buf[i + j];
            uint8_t b = (uint8_t)needle[j];
            if (a >= 'A' && a <= 'Z') a = (uint8_t)(a - 'A' + 'a');
            if (b >= 'A' && b <= 'Z') b = (uint8_t)(b - 'A' + 'a');
            if (a != b) { ok = 0; break; }
        }
        if (ok) return 1;
    }
    return 0;
}

static int fp_probe_persist_ufs(void) {
    int vendor = FP_VENDOR_UNKNOWN;
    uint32_t hcs = fp_r32(FP_UFS_HCI + 0x30u);
    uint32_t dbr = fp_r32(FP_UFS_HCI + 0x58u);
    if ((hcs & 3u) != 3u || dbr != 0u) {
        g_logx("fp: ufs_not_ready ", ((uint64_t)dbr << 32) | hcs);
        return vendor;
    }

    fp_wdt_arm();
    uint32_t old_base = fp_r32(FP_UFS_HCI + 0x50u);
    uint32_t old_high = fp_r32(FP_UFS_HCI + 0x54u);
    uint32_t old_run  = fp_r32(FP_UFS_HCI + 0x60u);
    fp_w32(FP_UFS_HCI + 0x60u, 0u);
    fp_w32(FP_UFS_HCI + 0x50u, FP_UFS_TRD);
    fp_w32(FP_UFS_HCI + 0x54u, 0u);
    fp_w32(FP_UFS_HCI + 0x60u, 1u);

    struct fp_ufs_part persist = {0};
    int found = 0;
    for (uint32_t lun = 0; lun < 6u && !found; ++lun) {
        if (fp_r32(FP_UFS_HCI + 0x58u) & 1u) break;
        fp_wdt_pet();
        if (fp_ufs_find_persist_lun(lun, &persist)) found = 1;
    }

    if (!found) {
        g_logs("fp: persist partition not found\n");
    } else {
        g_logx("fp: persist_lun   ", persist.lun);
        g_logx("fp: persist_lba   ", persist.first_lba);
        g_logx("fp: persist_bytes ", persist.bytes);

        struct fp_ext4_fs fs;
        int mr = fp_ext4_mount(&fs, fp_persist_read_bytes, &persist, persist.bytes,
                               (uint8_t *)(uintptr_t)FP_EXT4_SCRATCH);
        g_logx("fp: persist_ext4  ", (uint64_t)(int64_t)mr);
        if (mr == 0) {
            uint8_t buf[64];
            int n = fp_ext4_read_path(&fs, "/fps/vendor_id", buf, sizeof(buf));
            g_logx("fp: vendor_id_rc  ", (uint64_t)(int64_t)n);
            if (n > 0) {
                fp_log_ascii_line("fp: vendor_id     ", buf, n);
                if (fp_contains_ci(buf, n, "fpc")) vendor = FP_VENDOR_FPC;
                else if (fp_contains_ci(buf, n, "chipone") || fp_contains_ci(buf, n, "icnf"))
                    vendor = FP_VENDOR_CHIPONE;
            }
            int n2 = fp_ext4_read_path(&fs, "/fps/last_vendor_id", buf, sizeof(buf));
            g_logx("fp: last_vid_rc   ", (uint64_t)(int64_t)n2);
            if (n2 > 0) {
                fp_log_ascii_line("fp: last_vid      ", buf, n2);
                if (vendor == FP_VENDOR_UNKNOWN) {
                    if (fp_contains_ci(buf, n2, "fpc")) vendor = FP_VENDOR_FPC;
                    else if (fp_contains_ci(buf, n2, "chipone") || fp_contains_ci(buf, n2, "icnf"))
                        vendor = FP_VENDOR_CHIPONE;
                }
            }
        }
    }

    /* Restore UFSHCI queue registers only if no transfer is stuck in flight. */
    if (fp_r32(FP_UFS_HCI + 0x58u) == 0u) {
        fp_w32(FP_UFS_HCI + 0x60u, 0u);
        fp_w32(FP_UFS_HCI + 0x50u, old_base);
        fp_w32(FP_UFS_HCI + 0x54u, old_high);
        fp_w32(FP_UFS_HCI + 0x60u, old_run);
    } else {
        g_logs("fp: ufs transfer still pending!\n");
    }
    fp_wdt_disarm();
    return vendor;
}

/* ==========================================================================
 * PART 2: Normal-World TLMM GPIO liveness (GPIO 83 IRQ, 104 RST, 108 LDO_EN)
 * ========================================================================== */
static void fp_probe_gpio_power_reset(void) {
    uint32_t c83  = fp_r32(FP_GPIO_IRQ + 0u),  io83  = fp_r32(FP_GPIO_IRQ + 4u);
    uint32_t c104 = fp_r32(FP_GPIO_RST + 0u),  io104 = fp_r32(FP_GPIO_RST + 4u);
    uint32_t c108 = fp_r32(FP_GPIO_LDO + 0u),  io108 = fp_r32(FP_GPIO_LDO + 4u);

    g_logx("fp: gpio83_init   ", ((uint64_t)c83 << 32) | io83);
    g_logx("fp: gpio104_init  ", ((uint64_t)c104 << 32) | io104);
    g_logx("fp: gpio108_init  ", ((uint64_t)c108 << 32) | io108);

    /* Configure GPIO 83 (IRQ): input, func 0, 2mA, bias-disable (no EGPIO on GPIO 83). */
    fp_w32(FP_GPIO_IRQ + 0u, 0x000u);

    /* Hold GPIO 104 (RESET) low before raising power.
     * Bit 12 (0x1000) = EGPIO_ENABLE routes the pin to APSS TLMM on Khaje (egpio_present=bit 11). */
    fp_w32(FP_GPIO_RST + 4u, 0u);
    fp_w32(FP_GPIO_RST + 0u, 0x12c0u); /* EGPIO_ENABLE | OE | 8mA | func 0 | no-pull */
    fp_w32(FP_GPIO_RST + 4u, 0u);

    /* Drive GPIO 108 (LDO_EN) high and settle 12 ms (matches stock fpc1020_power_on). */
    fp_w32(FP_GPIO_LDO + 4u, 2u);
    fp_w32(FP_GPIO_LDO + 0u, 0x1200u); /* EGPIO_ENABLE | OE | 2mA | func 0 | no-pull */
    fp_w32(FP_GPIO_LDO + 4u, 2u);
    fp_delay_us(12000);

    g_logx("fp: gpio108_pwr   ", ((uint64_t)fp_r32(FP_GPIO_LDO + 0u) << 32) | fp_r32(FP_GPIO_LDO + 4u));
    g_logx("fp: gpio104_pwr   ", ((uint64_t)fp_r32(FP_GPIO_RST + 0u) << 32) | fp_r32(FP_GPIO_RST + 4u));
    g_logx("fp: gpio83_pwr    ", fp_r32(FP_GPIO_IRQ + 4u));

    /* Stock fpc1020_mmi.ko hw_reset_set: RST=1 (200 us) -> RST=0 (5 ms) -> RST=1 (5 ms). */
    fp_w32(FP_GPIO_RST + 4u, 2u);
    fp_delay_us(200);

    fp_w32(FP_GPIO_RST + 4u, 0u);
    fp_delay_us(5000);
    g_logx("fp: gpio104_lo    ", ((uint64_t)fp_r32(FP_GPIO_RST + 0u) << 32) | fp_r32(FP_GPIO_RST + 4u));
    g_logx("fp: gpio83_rst_lo ", fp_r32(FP_GPIO_IRQ + 4u));

    fp_w32(FP_GPIO_RST + 4u, 2u);
    fp_delay_us(5000);
    g_logx("fp: gpio104_hi    ", ((uint64_t)fp_r32(FP_GPIO_RST + 0u) << 32) | fp_r32(FP_GPIO_RST + 4u));
    g_logx("fp: gpio83_rst_hi ", fp_r32(FP_GPIO_IRQ + 4u));
}

/* ==========================================================================
 * PART 3: Qualcomm SM6225 SHMBridge + QSEECOM 64-bit SMCCC Transport
 * ========================================================================== */
struct qsee_res {
    uint64_t smc_ret;
    uint64_t result;
    uint64_t resp_type;
    uint64_t data;
};

static void fp_smc64(uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3,
                     uint64_t a4, uint64_t a5, uint64_t a6,
                     uint64_t *r0, uint64_t *r1, uint64_t *r2, uint64_t *r3, uint64_t *r6) {
    register uint64_t x0 __asm__("x0") = a0;
    register uint64_t x1 __asm__("x1") = a1;
    register uint64_t x2 __asm__("x2") = a2;
    register uint64_t x3 __asm__("x3") = a3;
    register uint64_t x4 __asm__("x4") = a4;
    register uint64_t x5 __asm__("x5") = a5;
    register uint64_t x6 __asm__("x6") = a6;
    register uint64_t x7 __asm__("x7") = 0;
    __asm__ volatile("dsb sy; smc #0"
                     : "+r"(x0), "+r"(x1), "+r"(x2), "+r"(x3),
                       "+r"(x4), "+r"(x5), "+r"(x6), "+r"(x7)
                     :: "memory", "cc");
    *r0 = x0;
    *r1 = x1;
    *r2 = x2;
    *r3 = x3;
    *r6 = x6;
}

static int qsee_smc_raw(uint64_t x0, uint64_t x1, uint64_t x2, uint64_t x3,
                        uint64_t x4, uint64_t x5, struct qsee_res *out) {
    uint64_t orig[6] = { x0, x1, x2, x3, x4, x5 };
    for (int busy = 0; busy < 20; ++busy) {
        fp_wdt_pet();
        uint64_t cur[6] = { orig[0], orig[1], orig[2], orig[3], orig[4], orig[5] };
        uint64_t r0 = 0, r1 = 0, r2 = 0, r3 = 0, r6 = 0;
        for (int wq = 0; wq < 50; ++wq) {
            fp_wdt_pet();
            uint64_t a0 = cur[0];
            r6 = 0;
            for (int intr = 0; intr < 200; ++intr) {
                fp_smc64(a0, cur[1], cur[2], cur[3], cur[4], cur[5], r6,
                         &r0, &r1, &r2, &r3, &r6);
                if ((int64_t)r0 == 1) {
                    a0 = 1u; /* QCOM_SCM_INTERRUPTED */
                    continue;
                }
                break;
            }
            if ((int64_t)r0 == 2) {
                /* QCOM_SCM_WAITQ_SLEEP */
                fp_delay_us(2000);
                cur[0] = SCM_WAITQ_RESUME;
                cur[1] = 1u;
                cur[2] = r2;
                cur[3] = cur[4] = cur[5] = 0;
                continue;
            }
            if ((int64_t)r0 == 3) {
                /* QCOM_SCM_WAITQ_WAKE -> ACK */
                cur[0] = SCM_WAITQ_ACK;
                cur[1] = 1u;
                cur[2] = r2;
                cur[3] = cur[4] = cur[5] = 0;
                continue;
            }
            break;
        }
        if ((int64_t)r0 == -12 || (r0 == 0 && (int32_t)r1 == -315)) {
            out->smc_ret = r0;
            out->result = r1;
            out->resp_type = r2;
            out->data = r3;
            fp_delay_us(30000);
            continue;
        }
        out->smc_ret = r0;
        out->result = r1;
        out->resp_type = r2;
        out->data = r3;
        return ((int64_t)r0 == 0) ? 0 : -1;
    }
    return -1;
}

/* ==========================================================================
 * PART 3B: Phase 1c In-RAM QSEE 5.10 Listeners (0x2000 RPMB stub, 0x7000 GPFS, 0x000B Time)
 * Strictly ZERO writes to real UFS or hardware RPMB LUN 0xC4!
 * ========================================================================== */
enum {
    FP_GPFS_MAX_SLOTS = 8u,
    FP_GPFS_MAX_FILE  = 65536u,
};

struct fp_gpfs_slot {
    uint32_t used;
    uint32_t is_persist;
    uint32_t len;
    uint32_t pad;
    char     path[256];
    uint8_t  data[FP_GPFS_MAX_FILE];
};

static uint32_t g_lis_reg_mask;
static uint32_t g_lis_rpmb_hits;
static uint32_t g_lis_gpfs_hits;
static uint32_t g_lis_time_hits;
static uint32_t g_lis_unk_hits;

static void fp_gpfs_vfs_reset(void) {
    volatile struct fp_gpfs_slot *slots = (volatile struct fp_gpfs_slot *)(uintptr_t)FP_GPFS_VFS_PA;
    for (uint32_t i = 0; i < FP_GPFS_MAX_SLOTS; ++i) {
        slots[i].used = 0u;
        slots[i].is_persist = 0u;
        slots[i].len = 0u;
        slots[i].path[0] = '\0';
    }
    fp_fence();
}

static int fp_cstr_eq(const char *a, const volatile char *b) {
    for (uint32_t i = 0; i < 256u; ++i) {
        char ca = a[i];
        char cb = b[i];
        if (ca != cb) return 0;
        if (ca == '\0') return 1;
    }
    return 1;
}

static void fp_copy_path_from_buf(char dst[256], uint64_t src_pa) {
    const volatile uint8_t *s = (const volatile uint8_t *)(uintptr_t)src_pa;
    for (uint32_t i = 0; i < 255u; ++i) {
        dst[i] = (char)s[i];
        if (dst[i] == '\0') return;
    }
    dst[255] = '\0';
}

static int fp_gpfs_find(uint32_t is_persist, const char path[256]) {
    volatile struct fp_gpfs_slot *slots = (volatile struct fp_gpfs_slot *)(uintptr_t)FP_GPFS_VFS_PA;
    for (uint32_t i = 0; i < FP_GPFS_MAX_SLOTS; ++i) {
        if (slots[i].used && slots[i].is_persist == is_persist &&
            fp_cstr_eq(path, slots[i].path)) {
            return (int)i;
        }
    }
    return -1;
}

static int fp_lis_handle_rpmb(void) {
    uint64_t base = FP_SHM_LIS_RPMB;
    uint32_t cmd = fp_r32(base + 0x00u);
    uint32_t ver = fp_r32(base + 0x04u);
    ++g_lis_rpmb_hits;
    g_logx("fp: lis_rpmb_cmd  ", ((uint64_t)ver << 32) | cmd);

    /* NEVER issue any UFS / RPMB LUN 0xC4 commands!
     * For 0x101 (TZ_CM_CMD_RPMB_INIT), status is at +0x08; write -21 (0xffffffeb).
     * For 0x102/0x103/0x104, status is at +0x04; write -1. */
    fp_zero(base, 64u);
    if (cmd == 0x101u) {
        fp_w32(base + 0x00u, 0x101u);
        fp_w32(base + 0x04u, (ver >= 2u) ? 2u : 1u);
        fp_w32(base + 0x08u, (uint32_t)(int32_t)-21);
        fp_w32(base + 0x0cu, 0u);
        fp_w32(base + 0x10u, 0u);
        fp_w32(base + 0x14u, 0u);
    } else if (cmd == 0x102u || cmd == 0x103u) {
        fp_w32(base + 0x00u, cmd);
        fp_w32(base + 0x04u, (uint32_t)(int32_t)-1);
        fp_w32(base + 0x08u, 0u);
        fp_w32(base + 0x0cu, 20u);
        fp_w32(base + 0x10u, 1u);
    } else if (cmd == 0x104u) {
        fp_w32(base + 0x00u, 0x104u);
        fp_w32(base + 0x04u, (uint32_t)(int32_t)-1);
        fp_w32(base + 0x08u, 0u);
        fp_w32(base + 0x0cu, 16u);
    } else {
        fp_w32(base + 0x00u, cmd);
        fp_w32(base + 0x04u, (uint32_t)(int32_t)-1);
    }
    return 1;
}

static int fp_lis_handle_gpfs(void) {
    uint64_t base = FP_SHM_LIS_GPFS;
    uint32_t cmd = fp_r32(base + 0x00u);
    ++g_lis_gpfs_hits;

    volatile struct fp_gpfs_slot *slots = (volatile struct fp_gpfs_slot *)(uintptr_t)FP_GPFS_VFS_PA;
    if (cmd == 12u) {
        /* GPFS_VERSION: rsp { u32 cmd=12, u32 version=2, i32 err=0 } */
        g_logx("fp: lis_gpfs_ver  ", cmd);
        fp_w32(base + 0x00u, 12u);
        fp_w32(base + 0x04u, 2u);
        fp_w32(base + 0x08u, 0u);
        return 1;
    }

    uint32_t is_persist = (cmd >= 8u && cmd <= 11u) ? 1u : 0u;
    if (cmd == 4u || cmd == 8u) {
        /* DATA_READ / PERSIST_READ */
        char path[256];
        fp_copy_path_from_buf(path, base + 0x04u);
        int32_t off = (int32_t)fp_r32(base + 0x104u);
        uint32_t count = fp_r32(base + 0x108u);
        g_logx("fp: lis_gpfs_rd   ", ((uint64_t)cmd << 32) | count);
        fp_log_ascii_line("fp: gpfs_path     ", (const volatile uint8_t *)path, 64);

        int idx = fp_gpfs_find(is_persist, path);
        if (idx < 0) {
            fp_w32(base + 0x00u, cmd);
            fp_w32(base + 0x04u, 2u); /* positive ENOENT */
            fp_w32(base + 0x08u, 0u);
            return 1;
        }
        if (off < 0) {
            fp_w32(base + 0x00u, cmd);
            fp_w32(base + 0x04u, 22u); /* positive EINVAL */
            fp_w32(base + 0x08u, 0u);
            return 1;
        }
        uint32_t uoff = (uint32_t)off;
        uint32_t flen = slots[idx].len;
        uint32_t n = 0u;
        if (uoff < flen) {
            n = flen - uoff;
            if (n > count) n = count;
            if (n > 500u * 1024u) n = 500u * 1024u;
            volatile uint8_t *dst = (volatile uint8_t *)(uintptr_t)(base + 0x0cu);
            const volatile uint8_t *src = &slots[idx].data[uoff];
            for (uint32_t i = 0; i < n; ++i) dst[i] = src[i];
        }
        fp_w32(base + 0x00u, cmd);
        fp_w32(base + 0x04u, 0u);
        fp_w32(base + 0x08u, n);
        return 1;
    }

    if (cmd == 5u || cmd == 9u) {
        /* DATA_WRITE / PERSIST_WRITE */
        char path[256];
        fp_copy_path_from_buf(path, base + 0x04u);
        int32_t off = (int32_t)fp_r32(base + 0x104u);
        uint32_t count = fp_r32(base + 0x108u);
        g_logx("fp: lis_gpfs_wr   ", ((uint64_t)cmd << 32) | count);
        fp_log_ascii_line("fp: gpfs_path     ", (const volatile uint8_t *)path, 64);

        if (off < 0 || (uint64_t)(uint32_t)off + count > FP_GPFS_MAX_FILE ||
            count > FP_LIS_GPFS_LEN - 0x110u) {
            fp_w32(base + 0x00u, cmd);
            fp_w32(base + 0x04u, 28u); /* positive ENOSPC */
            fp_w32(base + 0x08u, 0u);
            return 1;
        }
        int idx = fp_gpfs_find(is_persist, path);
        if (idx < 0) {
            for (uint32_t i = 0; i < FP_GPFS_MAX_SLOTS; ++i) {
                if (!slots[i].used) { idx = (int)i; break; }
            }
            if (idx < 0) {
                fp_w32(base + 0x00u, cmd);
                fp_w32(base + 0x04u, 28u);
                fp_w32(base + 0x08u, 0u);
                return 1;
            }
            slots[idx].used = 1u;
            slots[idx].is_persist = is_persist;
            slots[idx].len = 0u;
            for (uint32_t i = 0; i < 256u; ++i) slots[idx].path[i] = path[i];
        }
        uint32_t uoff = (uint32_t)off;
        if (uoff > slots[idx].len) {
            for (uint32_t i = slots[idx].len; i < uoff; ++i) slots[idx].data[i] = 0u;
        }
        const volatile uint8_t *src = (const volatile uint8_t *)(uintptr_t)(base + 0x110u);
        volatile uint8_t *dst = &slots[idx].data[uoff];
        for (uint32_t i = 0; i < count; ++i) dst[i] = src[i];
        if (uoff + count > slots[idx].len) slots[idx].len = uoff + count;
        fp_fence();
        fp_w32(base + 0x00u, cmd);
        fp_w32(base + 0x04u, 0u);
        fp_w32(base + 0x08u, count);
        return 1;
    }

    if (cmd == 6u || cmd == 10u) {
        /* DATA_REMOVE / PERSIST_REMOVE */
        char path[256];
        fp_copy_path_from_buf(path, base + 0x04u);
        g_logx("fp: lis_gpfs_rm   ", cmd);
        int idx = fp_gpfs_find(is_persist, path);
        if (idx >= 0) {
            slots[idx].used = 0u;
            fp_w32(base + 0x00u, cmd);
            fp_w32(base + 0x04u, 0u);
        } else {
            fp_w32(base + 0x00u, cmd);
            fp_w32(base + 0x04u, 2u); /* ENOENT */
        }
        return 1;
    }

    if (cmd == 7u || cmd == 11u) {
        /* DATA_RENAME / PERSIST_RENAME */
        char from[256], to[256];
        fp_copy_path_from_buf(from, base + 0x04u);
        fp_copy_path_from_buf(to, base + 0x104u);
        g_logx("fp: lis_gpfs_ren  ", cmd);
        int src_idx = fp_gpfs_find(is_persist, from);
        if (src_idx < 0) {
            fp_w32(base + 0x00u, cmd);
            fp_w32(base + 0x04u, 2u); /* ENOENT */
            return 1;
        }
        int dst_idx = fp_gpfs_find(is_persist, to);
        if (dst_idx >= 0 && dst_idx != src_idx) slots[dst_idx].used = 0u;
        for (uint32_t i = 0; i < 256u; ++i) slots[src_idx].path[i] = to[i];
        fp_w32(base + 0x00u, cmd);
        fp_w32(base + 0x04u, 0u);
        return 1;
    }

    g_logx("fp: lis_gpfs_unk  ", cmd);
    fp_w32(base + 0x00u, cmd);
    fp_w32(base + 0x04u, 22u); /* EINVAL */
    return 1;
}

static int fp_lis_handle_time(void) {
    uint64_t base = FP_SHM_LIS_TIME;
    uint32_t cmd = fp_r32(base + 0x00u);
    ++g_lis_time_hits;
    g_logx("fp: lis_time_cmd  ", cmd);
    if (cmd == 0x302u) {
        fp_w32(base + 0x00u, 0x302u);
        fp_w32(base + 0x04u, 1764600000u);
        fp_w32(base + 0x08u, 0u);
        fp_w32(base + 0x0cu, 0u);
    } else if (cmd == 0x304u) {
        uint64_t hz = read_cntfrq();
        if (!hz) hz = 19200000ul;
        uint64_t ms = (read_counter() * 1000ul) / hz;
        fp_w32(base + 0x00u, 0x304u);
        /* Two aligned 32-bit stores avoid alignment fault when MMU is off. */
        fp_w32(base + 0x04u, (uint32_t)(ms & 0xffffffffu));
        fp_w32(base + 0x08u, (uint32_t)(ms >> 32));
    } else {
        fp_w32(base + 0x00u, cmd);
        fp_w32(base + 0x04u, 0u);
    }
    return 1;
}

static int qsee_register_one_listener(uint32_t lid, uint64_t buf_pa, uint32_t buf_len, uint32_t bit) {
    fp_zero(buf_pa, buf_len);
    struct qsee_res res = {0};
    /* MUST use legacy 0x72000201 (is_smcinvoke=0) so TZ returns synchronous
     * result=1/resp_type=0xEE02 to APP_SEND instead of blocking on smcinvoke (#44). */
    qsee_smc_raw(QSEOS_LISTENER_REG_LEG, 0x83u, lid, buf_pa, buf_len, 0, &res);
    g_logx("fp: lis_reg_res   ", ((uint64_t)lid << 32) |
           (((res.smc_ret & 0xffffu) << 16) | (res.result & 0xffffu)));
    if (res.smc_ret == 0 && res.result == 0) {
        g_lis_reg_mask |= bit;
        return 0;
    }
    return -1;
}

static void qsee_register_listeners(void) {
    g_lis_reg_mask = 0u;
    g_lis_rpmb_hits = 0u;
    g_lis_gpfs_hits = 0u;
    g_lis_time_hits = 0u;
    g_lis_unk_hits = 0u;
    fp_gpfs_vfs_reset();

    (void)qsee_register_one_listener(QSEE_LID_RPMB, FP_SHM_LIS_RPMB, FP_LIS_RPMB_LEN, 1u);
    (void)qsee_register_one_listener(QSEE_LID_GPFS, FP_SHM_LIS_GPFS, FP_LIS_GPFS_LEN, 2u);
    (void)qsee_register_one_listener(QSEE_LID_TIME, FP_SHM_LIS_TIME, FP_LIS_TIME_LEN, 4u);
}

static void qsee_deregister_listeners(void) {
    struct qsee_res res = {0};
    if (g_lis_reg_mask & 4u) {
        qsee_smc_raw(QSEOS_LISTENER_DEREG, 0x01u, QSEE_LID_TIME, 0, 0, 0, &res);
    }
    if (g_lis_reg_mask & 2u) {
        qsee_smc_raw(QSEOS_LISTENER_DEREG, 0x01u, QSEE_LID_GPFS, 0, 0, 0, &res);
    }
    if (g_lis_reg_mask & 1u) {
        qsee_smc_raw(QSEOS_LISTENER_DEREG, 0x01u, QSEE_LID_RPMB, 0, 0, 0, &res);
    }
    g_logx("fp: lis_dereg_msk ", g_lis_reg_mask);
    g_lis_reg_mask = 0u;
}

static void qsee_handle_incomplete(const char *tag, struct qsee_res *res) {
    for (int round = 0; round < 64; ++round) {
        fp_wdt_pet();
        if (res->smc_ret != 0 || res->result != 1u) break;
        if (res->resp_type != 0xEE02u) {
            g_logs("fp: ");
            g_logs(tag);
            g_logx("_incomp_typ ", ((uint64_t)(res->resp_type & 0xffffffffu) << 32) | (res->data & 0xffffffffu));
            break;
        }
        uint32_t lid = (uint32_t)res->data;
        fp_fence();
        int handled = 0;
        if (lid == QSEE_LID_RPMB && (g_lis_reg_mask & 1u)) {
            handled = fp_lis_handle_rpmb();
        } else if (lid == QSEE_LID_GPFS && (g_lis_reg_mask & 2u)) {
            handled = fp_lis_handle_gpfs();
        } else if (lid == QSEE_LID_TIME && (g_lis_reg_mask & 4u)) {
            handled = fp_lis_handle_time();
        } else {
            ++g_lis_unk_hits;
            g_logs("fp: ");
            g_logs(tag);
            g_logx("_unk_lid ", lid);
        }
        fp_fence();
        uint64_t status = handled ? 0ull : 0xffffffffull;
        if (qsee_smc_raw(QSEOS_LISTENER_RESP, 0x02u, lid, status, 0, 0, res) != 0) break;
    }
}

static void fp_dump_qsee_and_tz_log(void) {
    /* 1. Optional REGISTER_QSEE_LOG ring at FP_SHM_QSEE_LOG (4 KiB). */
    const volatile uint32_t *qlog = (const volatile uint32_t *)(uintptr_t)FP_SHM_QSEE_LOG;
    g_logx("fp: qsee_log_hdr  ", ((uint64_t)qlog[1] << 32) | qlog[0]);
    fp_log_ascii_block("fp: --- qsee_log ---\n",
                       (const volatile uint8_t *)(uintptr_t)(FP_SHM_QSEE_LOG + 8u), 1024u);

    /* 2. IMEM 0x0c125720 TZ diag pointer (strictly validated before deref). */
    uint32_t diag_pa = fp_r32(FP_IMEM_TZ_DIAG);
    g_logx("fp: tz_diag_pa    ", diag_pa);
    int safe_pa = (diag_pa != 0u) && ((diag_pa & 3u) == 0u) &&
                  ((diag_pa >= 0x0c100000u && diag_pa <= 0x0c125000u) ||
                   (diag_pa >= 0x45000000u && diag_pa < 0x5ff00000u) ||
                   (diag_pa >= 0x80000000u && diag_pa < 0xfff00000u));
    if (!safe_pa) return;

    const volatile uint32_t *hdr = (const volatile uint32_t *)(uintptr_t)diag_pa;
    uint32_t magic = hdr[0], ver = hdr[1], ring_off = hdr[7], ring_len = hdr[8];
    g_logx("fp: tz_diag_mag   ", ((uint64_t)ver << 32) | magic);
    g_logx("fp: tz_diag_ring  ", ((uint64_t)ring_off << 32) | ring_len);
    if (ring_off >= 0x24u && ring_off < 0x2f00u && ring_len >= 16u &&
        ring_off + ring_len <= 0x3000u) {
        const volatile uint8_t *ring = (const volatile uint8_t *)(uintptr_t)(diag_pa + ring_off);
        uint16_t wrap = (uint16_t)ring[0] | ((uint16_t)ring[1] << 8);
        uint16_t woff = (uint16_t)ring[2] | ((uint16_t)ring[3] << 8);
        g_logx("fp: tz_ring_pos   ", ((uint64_t)wrap << 16) | woff);
        const volatile uint8_t *buf = ring + 4u;
        uint32_t cap = ring_len - 4u;
        if (cap > 0u && woff <= cap) {
            uint32_t show = cap < 512u ? cap : 512u;
            uint32_t start = (woff >= show) ? (woff - show) : (wrap ? cap - (show - woff) : 0u);
            uint32_t cnt = (wrap || woff >= show) ? show : woff;
            if (cnt > 0u) {
                uint8_t tail[512];
                for (uint32_t i = 0; i < cnt; ++i) tail[i] = buf[(start + i) % cap];
                fp_log_ascii_block("fp: --- tz_ring_tail ---\n", tail, cnt);
            }
        }
    }
}

static uint32_t qsee_app_lookup(const char *name) {
    uint32_t n = 0;
    while (name[n] && n < 63u) ++n;
    fp_zero(FP_SHM_NAME_BUF, 64u);
    fp_copy(FP_SHM_NAME_BUF, (const uint8_t *)name, n);

    struct qsee_res res = {0};
    qsee_smc_raw(QSEOS_APP_LOOKUP, 0x22u, FP_SHM_NAME_BUF, n, 0, 0, &res);
    g_logs("fp: lookup "); g_logs(name);
    g_logx(" smc/res ", ((uint64_t)(res.smc_ret & 0xffffffffu) << 32) | (res.result & 0xffffffffu));
    g_logx("    type/id  ", ((uint64_t)(res.resp_type & 0xffffffffu) << 32) | (res.data & 0xffffffffu));
    if (res.smc_ret == 0 && res.result == 0 && res.resp_type == 0xEE01u) {
        return (uint32_t)res.data;
    }
    return 0;
}

static uint32_t qsee_app_start(const char *tag, const uint8_t *blob, const uint8_t *blob_end) {
    uint64_t blen = (uint64_t)(blob_end - blob);
    if (blen < 16u || blob[0] != 'F' || blob[1] != 'P' || blob[2] != 'T' || blob[3] != 'A') {
        g_logx("fp: bad_fpta_blob ", blen);
        return 0;
    }
    uint32_t mdt_len = fp_ext4_u32(blob + 4u);
    uint32_t total_len = fp_ext4_u32(blob + 8u);
    if (mdt_len == 0u || total_len < mdt_len || (uint64_t)total_len + 16u != blen ||
        total_len > FP_SHM_FW_MAX) {
        g_logx("fp: bad_fpta_len  ", ((uint64_t)mdt_len << 32) | total_len);
        return 0;
    }
    g_logs("fp: starting TA "); g_logs(tag); g_logs("\n");
    g_logx("fp: ta_mdt_total  ", ((uint64_t)mdt_len << 32) | total_len);
    fp_copy(FP_SHM_FW_BUF, blob + 16u, total_len);

    struct qsee_res res = {0};
    qsee_smc_raw(QSEOS_APP_START, 0x03u, mdt_len, total_len, FP_SHM_FW_BUF, 0, &res);
    qsee_handle_incomplete("start", &res);
    g_logx("fp: start_smc_res ", ((uint64_t)(res.smc_ret & 0xffffffffu) << 32) | (res.result & 0xffffffffu));
    g_logx("fp: start_typ_id  ", ((uint64_t)(res.resp_type & 0xffffffffu) << 32) | (res.data & 0xffffffffu));
    if (res.smc_ret == 0 && res.result == 0 && res.resp_type == 0xEE01u) {
        return (uint32_t)res.data;
    }
    return 0;
}

static void qsee_app_shutdown(uint32_t app_id) {
    if (!app_id) return;
    struct qsee_res res = {0};
    qsee_smc_raw(QSEOS_APP_SHUTDOWN, 0x01u, app_id, 0, 0, 0, &res);
    g_logx("fp: shutdown_res  ", ((uint64_t)(res.smc_ret & 0xffffffffu) << 32) | (res.result & 0xffffffffu));
}

static int qsee_app_send_buf(uint32_t app_id, uint64_t req_pa, uint32_t req_len,
                             uint64_t rsp_pa, uint32_t rsp_len,
                             int use_whitelist, uint32_t sg_flags, uint32_t sg_size,
                             struct qsee_res *res) {
    volatile uint64_t *ext = (volatile uint64_t *)(uintptr_t)FP_SHM_EXT_ARGS;
    for (int i = 0; i < 8; ++i) ext[i] = 0;
    ext[0] = rsp_pa;
    ext[1] = rsp_len;
    if (use_whitelist) {
        fp_zero(FP_SHM_SGLIST, 64u);
        volatile uint32_t *sg = (volatile uint32_t *)(uintptr_t)FP_SHM_SGLIST;
        sg[0] = sg_flags;
        sg[1] = sg_size;
        ext[2] = FP_SHM_SGLIST;
        ext[3] = 32u;
    }
    fp_fence();
    uint64_t smc_id = use_whitelist ? QSEOS_APP_SEND_WL : QSEOS_APP_SEND;
    uint64_t arginfo = use_whitelist ? 0x8887u : 0x0885u;
    int rc = qsee_smc_raw(smc_id, arginfo, app_id, req_pa, req_len, FP_SHM_EXT_ARGS, res);
    qsee_handle_incomplete("send", res);
    return rc;
}

/* ==========================================================================
 * PART 4A: FPC1520 (`fpctzapp`) Minimal Init + ReadHardwareID + BuildInfo
 * ========================================================================== */
static int fpc_send_cmd(uint32_t app_id, uint32_t group_id, uint32_t cmd_id,
                        uint32_t extra_off, uint32_t extra_val, int *use_wl_inout) {
    fp_zero(FP_FPC_REQ_BUF, FP_FPC_REQ_LEN + FP_FPC_RSP_LEN);
    fp_zero(FP_SHM_FPC_PAY, FP_FPC_PAY_SIZE);

    volatile uint32_t *pay = (volatile uint32_t *)(uintptr_t)FP_SHM_FPC_PAY;
    pay[0] = group_id;
    pay[1] = cmd_id;
    if (extra_off >= 8u && extra_off + 4u <= FP_FPC_PAY_SIZE) {
        pay[extra_off / 4u] = extra_val;
    }

    volatile uint32_t *req = (volatile uint32_t *)(uintptr_t)FP_FPC_REQ_BUF;
    req[0] = FP_FPC_PAY_SIZE;
    req[1] = FP_SHM_FPC_PAY; /* payload_pa < 4 GiB; req[2]=0 keeps u64 at +4 identical */
    fp_fence();

    struct qsee_res res = {0};
    int wl = *use_wl_inout;
    uint32_t sg_flags = (1u << 31) | 4u; /* single buffer at req+4, 32-bit PA */
    qsee_app_send_buf(app_id, FP_FPC_REQ_BUF, FP_FPC_REQ_LEN,
                      FP_FPC_RSP_BUF, FP_FPC_RSP_LEN, wl, sg_flags, FP_FPC_PAY_SIZE, &res);

    int32_t fpc_st = (int32_t)fp_r32(FP_FPC_RSP_BUF);
    /* Retry via APP_SEND_WHITELIST only on QSEE transport failure (not TA error codes). */
    if (!wl && (res.smc_ret != 0 || res.result != 0)) {
        g_logx("fp: fpc_plain_fail ", ((uint64_t)(res.smc_ret & 0xffffffffu) << 32) | (res.result & 0xffffffffu));
        fp_zero(FP_FPC_RSP_BUF, FP_FPC_RSP_LEN);
        fp_zero(FP_SHM_FPC_PAY, FP_FPC_PAY_SIZE);
        pay[0] = group_id;
        pay[1] = cmd_id;
        if (extra_off >= 8u && extra_off + 4u <= FP_FPC_PAY_SIZE) pay[extra_off / 4u] = extra_val;
        req[0] = FP_FPC_PAY_SIZE;
        req[1] = FP_SHM_FPC_PAY;
        fp_fence();
        qsee_app_send_buf(app_id, FP_FPC_REQ_BUF, FP_FPC_REQ_LEN,
                          FP_FPC_RSP_BUF, FP_FPC_RSP_LEN, 1, sg_flags, FP_FPC_PAY_SIZE, &res);
        fpc_st = (int32_t)fp_r32(FP_FPC_RSP_BUF);
        if (res.smc_ret == 0 && res.result == 0) *use_wl_inout = 1;
    }

    g_logx("fp: fpc_cmd_grp   ", ((uint64_t)group_id << 32) | cmd_id);
    g_logx("fp: fpc_smc_res   ", ((uint64_t)(res.smc_ret & 0xffffffffu) << 32) | (res.result & 0xffffffffu));
    g_logx("fp: fpc_rsp_stat  ", (uint64_t)(uint32_t)fpc_st);
    return (res.smc_ret == 0 && res.result == 0 && fpc_st == 0) ? 0 : -1;
}

static void fpc_log_build_info(uint32_t app_id, int *use_wl) {
    /* Build Info: group 0x0c, cmd 0x01, len 0x400 at +0x14 (runs even if INIT fails). */
    const volatile uint8_t *p = (const volatile uint8_t *)(uintptr_t)FP_SHM_FPC_PAY;
    const volatile uint32_t *p32 = (const volatile uint32_t *)(uintptr_t)FP_SHM_FPC_PAY;
    if (fpc_send_cmd(app_id, 0x0cu, 0x01u, 0x14u, 0x400u, use_wl) == 0) {
        g_logx("fp: fpc_bi_hdr23  ", ((uint64_t)p32[3] << 32) | p32[2]);
        g_logx("fp: fpc_bi_hdr45  ", ((uint64_t)p32[5] << 32) | p32[4]);
        fp_log_ascii_line("fp: fpc_buildinfo ", p + 0x18, 64);
        if (p[0x18] == 0u) {
            fp_log_ascii_block("fp: --- fpc_buildinfo_raw ---\n", p + 0x08, 256u);
        }
    }
}

static int fpc_send_pay(uint32_t app_id, uint32_t group_id, uint32_t cmd_id,
                        const uint8_t *extra, uint32_t extra_off, uint32_t extra_len,
                        int *use_wl_inout, int32_t *fpc_st_out) {
    fp_zero(FP_FPC_REQ_BUF, FP_FPC_REQ_LEN + FP_FPC_RSP_LEN);
    fp_zero(FP_SHM_FPC_PAY, FP_FPC_PAY_SIZE);

    volatile uint32_t *pay = (volatile uint32_t *)(uintptr_t)FP_SHM_FPC_PAY;
    pay[0] = group_id;
    pay[1] = cmd_id;
    if (extra && extra_len > 0u && extra_off >= 8u &&
        extra_off + extra_len <= FP_FPC_PAY_SIZE) {
        volatile uint8_t *pd = (volatile uint8_t *)(uintptr_t)(FP_SHM_FPC_PAY + extra_off);
        for (uint32_t i = 0; i < extra_len; ++i) pd[i] = extra[i];
    }

    volatile uint32_t *req = (volatile uint32_t *)(uintptr_t)FP_FPC_REQ_BUF;
    req[0] = FP_FPC_PAY_SIZE;
    req[1] = FP_SHM_FPC_PAY;
    fp_fence();

    struct qsee_res res = {0};
    int wl = *use_wl_inout;
    uint32_t sg_flags = (1u << 31) | 4u;
    qsee_app_send_buf(app_id, FP_FPC_REQ_BUF, FP_FPC_REQ_LEN,
                      FP_FPC_RSP_BUF, FP_FPC_RSP_LEN, wl, sg_flags, FP_FPC_PAY_SIZE, &res);

    int32_t fpc_st = (int32_t)fp_r32(FP_FPC_RSP_BUF);
    if (!wl && (res.smc_ret != 0 || res.result != 0)) {
        fp_zero(FP_FPC_RSP_BUF, FP_FPC_RSP_LEN);
        fp_zero(FP_SHM_FPC_PAY, FP_FPC_PAY_SIZE);
        pay[0] = group_id;
        pay[1] = cmd_id;
        if (extra && extra_len > 0u && extra_off >= 8u &&
            extra_off + extra_len <= FP_FPC_PAY_SIZE) {
            volatile uint8_t *pd = (volatile uint8_t *)(uintptr_t)(FP_SHM_FPC_PAY + extra_off);
            for (uint32_t i = 0; i < extra_len; ++i) pd[i] = extra[i];
        }
        req[0] = FP_FPC_PAY_SIZE;
        req[1] = FP_SHM_FPC_PAY;
        fp_fence();
        qsee_app_send_buf(app_id, FP_FPC_REQ_BUF, FP_FPC_REQ_LEN,
                          FP_FPC_RSP_BUF, FP_FPC_RSP_LEN, 1, sg_flags, FP_FPC_PAY_SIZE, &res);
        fpc_st = (int32_t)fp_r32(FP_FPC_RSP_BUF);
        if (res.smc_ret == 0 && res.result == 0) *use_wl_inout = 1;
    }

    if (fpc_st_out) *fpc_st_out = fpc_st;
    g_logx("fp: fpc_cmd_grp   ", ((uint64_t)group_id << 32) | cmd_id);
    g_logx("fp: fpc_smc_res   ", ((uint64_t)(res.smc_ret & 0xffffffffu) << 32) | (res.result & 0xffffffffu));
    g_logx("fp: fpc_rsp_stat  ", (uint64_t)(uint32_t)fpc_st);
    return (res.smc_ret == 0 && res.result == 0 && fpc_st == 0) ? 0 : -1;
}

static void fp_put_le32(uint8_t *dst, uint32_t v) {
    dst[0] = (uint8_t)(v & 0xffu);
    dst[1] = (uint8_t)((v >> 8) & 0xffu);
    dst[2] = (uint8_t)((v >> 16) & 0xffu);
    dst[3] = (uint8_t)((v >> 24) & 0xffu);
}

static void fp_put_le64(uint8_t *dst, uint64_t v) {
    for (uint32_t i = 0; i < 8u; ++i) dst[i] = (uint8_t)((v >> (i * 8u)) & 0xffu);
}

static int cbor_read_head(const uint8_t *buf, uint32_t len, uint32_t *pos,
                          uint8_t *maj_out, uint64_t *val_out) {
    if (*pos >= len) return -1;
    uint8_t b = buf[(*pos)++];
    uint8_t maj = b >> 5;
    uint8_t ai = b & 0x1fu;
    uint64_t v = 0;
    if (ai < 24u) {
        v = ai;
    } else if (ai == 24u) {
        if (*pos + 1u > len) return -1;
        v = buf[(*pos)++];
    } else if (ai == 25u) {
        if (*pos + 2u > len) return -1;
        v = ((uint64_t)buf[*pos] << 8) | buf[*pos + 1u];
        *pos += 2u;
    } else if (ai == 26u) {
        if (*pos + 4u > len) return -1;
        v = ((uint64_t)buf[*pos] << 24) | ((uint64_t)buf[*pos + 1u] << 16) |
            ((uint64_t)buf[*pos + 2u] << 8) | buf[*pos + 3u];
        *pos += 4u;
    } else if (ai == 27u) {
        if (*pos + 8u > len) return -1;
        for (uint32_t i = 0; i < 8u; ++i) v = (v << 8) | buf[(*pos)++];
    } else {
        return -2;
    }
    *maj_out = maj;
    *val_out = v;
    return 0;
}

static int cbor_skip_item(const uint8_t *buf, uint32_t len, uint32_t *pos, int depth) {
    if (depth > 4) return -1;
    uint8_t maj = 0;
    uint64_t v = 0;
    if (cbor_read_head(buf, len, pos, &maj, &v) != 0) return -1;
    if (maj == 0u || maj == 1u || maj == 7u) return 0;
    if (maj == 2u || maj == 3u) {
        if (v > (uint64_t)(len - *pos)) return -1;
        *pos += (uint32_t)v;
        return 0;
    }
    if (maj == 4u) {
        if (v > 64u) return -1;
        for (uint64_t i = 0; i < v; ++i) {
            if (cbor_skip_item(buf, len, pos, depth + 1) != 0) return -1;
        }
        return 0;
    }
    if (maj == 5u) {
        if (v > 64u) return -1;
        for (uint64_t i = 0; i < v * 2u; ++i) {
            if (cbor_skip_item(buf, len, pos, depth + 1) != 0) return -1;
        }
        return 0;
    }
    if (maj == 6u) {
        return cbor_skip_item(buf, len, pos, depth + 1);
    }
    return -1;
}

static int km_send_cbor(uint32_t km_app_id, const uint8_t *req_bytes, uint32_t req_len,
                        int32_t *status_out, uint8_t *cbor_out, uint32_t cbor_cap,
                        uint32_t *cbor_len_out) {
    fp_zero(FP_SHM_GK_REQ, 256u);
    fp_zero(FP_SHM_GK_RSP, FP_GK_RSP_LEN);
    volatile uint8_t *rdst = (volatile uint8_t *)(uintptr_t)FP_SHM_GK_REQ;
    for (uint32_t i = 0; i < req_len; ++i) rdst[i] = req_bytes[i];
    fp_fence();

    struct qsee_res res = {0};
    qsee_app_send_buf(km_app_id, FP_SHM_GK_REQ, req_len,
                      FP_SHM_GK_RSP, FP_GK_RSP_LEN, 0, 0, 0, &res);
    if (res.smc_ret != 0 || res.result != 0) {
        fp_zero(FP_SHM_GK_RSP, FP_GK_RSP_LEN);
        qsee_app_send_buf(km_app_id, FP_SHM_GK_REQ, req_len,
                          FP_SHM_GK_RSP, FP_GK_RSP_LEN, 1, 0, 0, &res);
    }
    int32_t st = (int32_t)fp_r32(FP_SHM_GK_RSP + 0x00u);
    uint32_t clen = fp_r32(FP_SHM_GK_RSP + 0x04u);
    if (status_out) *status_out = st;
    if (cbor_len_out) *cbor_len_out = clen;
    if (res.smc_ret != 0 || res.result != 0) return -1;
    if (clen > FP_GK_RSP_LEN - 8u) clen = FP_GK_RSP_LEN - 8u;
    if (clen > cbor_cap) clen = cbor_cap;
    const volatile uint8_t *csrc = (const volatile uint8_t *)(uintptr_t)(FP_SHM_GK_RSP + 8u);
    for (uint32_t i = 0; i < clen; ++i) cbor_out[i] = csrc[i];
    return 0;
}

static int fp_probe_fpc_phase1c(uint32_t app_id, uint32_t km_app_id, int *use_wl) {
    g_logs("=== fp: Phase 1c Gatekeeper HAT + Bio probe start ===\n");
    const volatile uint8_t *p = (const volatile uint8_t *)(uintptr_t)FP_SHM_FPC_PAY;
    int all_ok = 1;

    /* 1c-A: keymaster64 KM_GET_AUTH_TOKEN_KEY (0x205) -> fpctzapp 0x3/0x05 (SET_SHARED_KEY). */
    if (!km_app_id) {
        g_logs("fp: no keymaster64 app_id\n");
        return -1;
    }
    fp_zero(FP_SHM_KM_REQ, FP_KM_REQ_LEN + FP_KM_RSP_LEN);
    volatile uint32_t *km_req = (volatile uint32_t *)(uintptr_t)FP_SHM_KM_REQ;
    km_req[0] = 0x205u;
    km_req[1] = 0x02u;
    fp_fence();

    struct qsee_res km_res = {0};
    qsee_app_send_buf(km_app_id, FP_SHM_KM_REQ, FP_KM_REQ_LEN,
                      FP_SHM_KM_RSP, FP_KM_RSP_LEN, 0, 0, 0, &km_res);
    int32_t km_st = (int32_t)fp_r32(FP_SHM_KM_RSP + 0x00u);
    uint32_t km_off = fp_r32(FP_SHM_KM_RSP + 0x04u);
    uint32_t km_len = fp_r32(FP_SHM_KM_RSP + 0x08u);
    g_logx("fp: km205_res     ", ((uint64_t)(km_res.result & 0xffffffffu) << 32) | (uint32_t)km_st);
    g_logx("fp: km205_offlen  ", ((uint64_t)km_off << 32) | km_len);

    if (km_res.smc_ret == 0 && km_res.result == 0 && km_st == 0 &&
        km_len > 0u && km_len <= 0x380u && km_off <= FP_KM_RSP_LEN &&
        km_len <= FP_KM_RSP_LEN - km_off) {
        uint8_t key_extra[4u + 0x380u];
        fp_put_le32(key_extra, km_len);
        const volatile uint8_t *ksrc = (const volatile uint8_t *)(uintptr_t)(FP_SHM_KM_RSP + km_off);
        for (uint32_t i = 0; i < km_len; ++i) key_extra[4u + i] = ksrc[i];
        int32_t set_st = -1;
        if (fpc_send_pay(app_id, 0x03u, 0x05u, key_extra, 0x08u, 4u + km_len, use_wl, &set_st) != 0) {
            all_ok = 0;
        }
        g_logx("fp: fpc_set_key   ", (uint64_t)(uint32_t)set_st);
    } else {
        all_ok = 0;
    }

    /* 1c-B: Level 2 BIO_INIT (0xb/0x00), SET_ACTIVE_GROUP (0xb/0x0a), LOAD_EMPTY_DB (0xb/0x07),
     *       GET_DB_SIZE (0x4/0x06), GET_ENROL_CHALLENGE (0x3/0x02). */
    if (fpc_send_cmd(app_id, 0x0bu, 0x00u, 0, 0, use_wl) != 0) all_ok = 0;
    if (fpc_send_cmd(app_id, 0x0bu, 0x0au, 0x08u, 0u, use_wl) != 0) all_ok = 0;
    if (fpc_send_cmd(app_id, 0x0bu, 0x07u, 0, 0, use_wl) != 0) all_ok = 0;

    if (fpc_send_cmd(app_id, 0x04u, 0x06u, 0, 0, use_wl) == 0) {
        uint32_t dbsz = (uint32_t)fp_le(p + 0x08u, 4u);
        g_logx("fp: fpc_empty_db  ", dbsz);
    } else {
        all_ok = 0;
    }

    uint64_t challenge = 0;
    if (fpc_send_cmd(app_id, 0x03u, 0x02u, 0, 0, use_wl) == 0) {
        challenge = fp_le(p + 0x08u, 8u);
        g_logx("fp: fpc_enr_chal  ", challenge);
    } else {
        all_ok = 0;
    }

    /* 1c-C: keymaster64 GK_NEW_ENROLL (0x00021001) — exact 15-byte req (uid=0, pw="violet"). */
    uint8_t enr_req[15];
    enr_req[0] = 0x01u; enr_req[1] = 0x10u; enr_req[2] = 0x02u; enr_req[3] = 0x00u;
    enr_req[4] = 0xa2u; enr_req[5] = 0x03u; enr_req[6] = 0x00u; enr_req[7] = 0x08u;
    enr_req[8] = 0x46u; enr_req[9] = 'v';   enr_req[10] = 'i';  enr_req[11] = 'o';
    enr_req[12] = 'l';  enr_req[13] = 'e';  enr_req[14] = 't';

    int32_t gk_enr_st = -1;
    uint32_t gk_enr_clen = 0;
    uint8_t cbor[512];
    int trc = km_send_cbor(km_app_id, enr_req, sizeof(enr_req),
                           &gk_enr_st, cbor, sizeof(cbor), &gk_enr_clen);
    g_logx("fp: gk_enr_st     ", ((uint64_t)(uint32_t)trc << 32) | (uint32_t)gk_enr_st);
    g_logx("fp: gk_enr_clen   ", gk_enr_clen);
    g_logx("fp: lis_hits_rg   ", ((uint64_t)g_lis_rpmb_hits << 32) | g_lis_gpfs_hits);
    g_logx("fp: lis_hits_tu   ", ((uint64_t)g_lis_time_hits << 32) | g_lis_unk_hits);

    uint8_t pw_handle[128];
    uint32_t pw_handle_len = 0;
    if (trc == 0 && gk_enr_st == 0 && gk_enr_clen > 0u && gk_enr_clen <= sizeof(cbor)) {
        uint32_t pos = 0;
        uint8_t maj = 0;
        uint64_t npairs = 0;
        if (cbor_read_head(cbor, gk_enr_clen, &pos, &maj, &npairs) == 0 && maj == 5u && npairs <= 32u) {
            for (uint64_t i = 0; i < npairs; ++i) {
                uint8_t kmaj = 0;
                uint64_t key = 0;
                if (cbor_read_head(cbor, gk_enr_clen, &pos, &kmaj, &key) != 0) break;
                if (kmaj == 0u && key == 6u) {
                    uint8_t vmaj = 0;
                    uint64_t vlen = 0;
                    if (cbor_read_head(cbor, gk_enr_clen, &pos, &vmaj, &vlen) == 0 &&
                        vmaj == 2u && vlen > 0u && vlen <= sizeof(pw_handle) &&
                        vlen <= (uint64_t)(gk_enr_clen - pos)) {
                        for (uint32_t j = 0; j < (uint32_t)vlen; ++j) pw_handle[j] = cbor[pos + j];
                        pw_handle_len = (uint32_t)vlen;
                        pos += (uint32_t)vlen;
                    } else {
                        break;
                    }
                } else {
                    if (cbor_skip_item(cbor, gk_enr_clen, &pos, 0) != 0) break;
                }
            }
        }
    }
    g_logx("fp: gk_handle_len ", pw_handle_len);

    if (pw_handle_len == 0u || challenge == 0ull) {
        fp_dump_qsee_and_tz_log();
        g_logs("=== fp: Phase 1c Gatekeeper HAT probe ended (no handle/chal) ===\n");
        return -2;
    }

    /* 1c-D: keymaster64 GK_NEW_VERIFY (0x00021002) with challenge + enrolled_password_handle. */
    uint8_t ver_req[256];
    uint32_t vpos = 0;
    ver_req[vpos++] = 0x02u; ver_req[vpos++] = 0x10u; ver_req[vpos++] = 0x02u; ver_req[vpos++] = 0x00u;
    ver_req[vpos++] = 0xa4u; /* map(4): keys 3, 4, 6, 9 */
    ver_req[vpos++] = 0x03u; ver_req[vpos++] = 0x00u; /* 3: uid=0 */
    ver_req[vpos++] = 0x04u; ver_req[vpos++] = 0x1bu; /* 4: u64 challenge BE */
    for (int s = 56; s >= 0; s -= 8) ver_req[vpos++] = (uint8_t)((challenge >> s) & 0xffu);
    ver_req[vpos++] = 0x06u; /* 6: bstr pw_handle */
    if (pw_handle_len < 24u) {
        ver_req[vpos++] = (uint8_t)(0x40u | pw_handle_len);
    } else {
        ver_req[vpos++] = 0x58u;
        ver_req[vpos++] = (uint8_t)pw_handle_len;
    }
    for (uint32_t i = 0; i < pw_handle_len; ++i) ver_req[vpos++] = pw_handle[i];
    ver_req[vpos++] = 0x09u; ver_req[vpos++] = 0x46u; /* 9: bstr(6) "violet" */
    ver_req[vpos++] = 'v'; ver_req[vpos++] = 'i'; ver_req[vpos++] = 'o';
    ver_req[vpos++] = 'l'; ver_req[vpos++] = 'e'; ver_req[vpos++] = 't';

    int32_t gk_ver_st = -1;
    uint32_t gk_ver_clen = 0;
    trc = km_send_cbor(km_app_id, ver_req, vpos, &gk_ver_st, cbor, sizeof(cbor), &gk_ver_clen);
    g_logx("fp: gk_ver_st     ", ((uint64_t)(uint32_t)trc << 32) | (uint32_t)gk_ver_st);
    g_logx("fp: gk_ver_clen   ", gk_ver_clen);

    uint64_t k11 = 0, k4 = 0, k12 = 0, k13 = 0, k14 = 0, k15 = 0;
    uint8_t k16[32];
    for (int i = 0; i < 32; ++i) k16[i] = 0;
    uint32_t seen = 0;
    if (trc == 0 && gk_ver_st == 0 && gk_ver_clen > 0u && gk_ver_clen <= sizeof(cbor)) {
        uint32_t pos = 0;
        uint8_t maj = 0;
        uint64_t npairs = 0;
        if (cbor_read_head(cbor, gk_ver_clen, &pos, &maj, &npairs) == 0 && maj == 5u && npairs <= 32u) {
            for (uint64_t i = 0; i < npairs; ++i) {
                uint8_t kmaj = 0;
                uint64_t key = 0;
                if (cbor_read_head(cbor, gk_ver_clen, &pos, &kmaj, &key) != 0) break;
                if (kmaj == 0u && (key == 11u || key == 4u || key == 12u ||
                                   key == 13u || key == 14u || key == 15u)) {
                    uint8_t vmaj = 0;
                    uint64_t v = 0;
                    if (cbor_read_head(cbor, gk_ver_clen, &pos, &vmaj, &v) != 0 || vmaj != 0u) break;
                    if (key == 11u) { k11 = v; seen |= 0x01u; }
                    else if (key == 4u)  { k4  = v; seen |= 0x02u; }
                    else if (key == 12u) { k12 = v; seen |= 0x04u; }
                    else if (key == 13u) { k13 = v; seen |= 0x08u; }
                    else if (key == 14u) { k14 = v; seen |= 0x10u; }
                    else if (key == 15u) { k15 = v; seen |= 0x20u; }
                } else if (kmaj == 0u && key == 16u) {
                    uint8_t vmaj = 0;
                    uint64_t vlen = 0;
                    if (cbor_read_head(cbor, gk_ver_clen, &pos, &vmaj, &vlen) == 0 &&
                        vmaj == 2u && vlen == 32u && vlen <= (uint64_t)(gk_ver_clen - pos)) {
                        for (uint32_t j = 0; j < 32u; ++j) k16[j] = cbor[pos + j];
                        pos += 32u;
                        seen |= 0x40u;
                    } else {
                        break;
                    }
                } else {
                    if (cbor_skip_item(cbor, gk_ver_clen, &pos, 0) != 0) break;
                }
            }
        }
    }
    g_logx("fp: gk_hat_seen   ", seen);
    g_logx("fp: hat_ver_type  ", (k11 << 32) | (k14 & 0xffffffffu));
    g_logx("fp: hat_chal      ", k4);
    g_logx("fp: hat_uid       ", k12);
    g_logx("fp: hat_ts        ", k15);

    if (seen != 0x7fu) {
        fp_dump_qsee_and_tz_log();
        g_logs("=== fp: Phase 1c Gatekeeper HAT decode incomplete ===\n");
        return -3;
    }

    /* Reconstruct 69-byte HAT in native little-endian (NO extra bswap per #41). */
    uint8_t auth_extra[4u + 69u];
    fp_put_le32(auth_extra, 69u);
    uint8_t *hat = auth_extra + 4u;
    hat[0] = (uint8_t)k11;
    fp_put_le64(hat + 1u,  k4);
    fp_put_le64(hat + 9u,  k12);
    fp_put_le64(hat + 17u, k13);
    fp_put_le32(hat + 25u, (uint32_t)k14);
    fp_put_le64(hat + 29u, k15);
    for (uint32_t i = 0; i < 32u; ++i) hat[37u + i] = k16[i];

    /* 1c-E: fpctzapp 0x3/0x03 (AUTHORIZE_ENROL) + 0xb/0x01 (BEGIN_ENROL) + 0xb/0x08 (GET_IDS). */
    int32_t auth_st = -1;
    int auth_rc = fpc_send_pay(app_id, 0x03u, 0x03u, auth_extra, 0x08u, sizeof(auth_extra),
                               use_wl, &auth_st);
    g_logx("fp: fpc_auth_st   ", (uint64_t)(uint32_t)auth_st);

    if (auth_rc == 0) {
        int32_t beg_st = -1;
        (void)fpc_send_pay(app_id, 0x0bu, 0x01u, 0, 0, 0, use_wl, &beg_st);
        g_logx("fp: fpc_beg_enr   ", (uint64_t)(uint32_t)beg_st);
        (void)fpc_send_cmd(app_id, 0x0bu, 0x08u, 0x08u, 5u, use_wl);
        g_logx("fp: fpc_ids_cnt   ", fp_le(p + 0x08u, 4u));
        (void)fpc_send_cmd(app_id, 0x0bu, 0x07u, 0, 0, use_wl);
    } else {
        fp_dump_qsee_and_tz_log();
        all_ok = 0;
    }

    g_logs("=== fp: Phase 1c Gatekeeper HAT + Bio probe end ===\n");
    return (all_ok && auth_rc == 0) ? 0 : -4;
}

static int fp_probe_fpc(uint32_t app_id, uint32_t km_app_id) {
    int use_wl = 0;
    const volatile uint8_t *p = (const volatile uint8_t *)(uintptr_t)FP_SHM_FPC_PAY;
    const volatile uint32_t *p32 = (const volatile uint32_t *)(uintptr_t)FP_SHM_FPC_PAY;

    /* 1. Sensor Init: group 0x0a, cmd 0x00 (retry once after 10 ms on transient status). */
    int rc = fpc_send_cmd(app_id, 0x0au, 0x00u, 0, 0, &use_wl);
    if (rc != 0) {
        fp_delay_us(10000);
        rc = fpc_send_cmd(app_id, 0x0au, 0x00u, 0, 0, &use_wl);
    }

    /* Always query TA build info for diagnostics even if sensor INIT failed. */
    fpc_log_build_info(app_id, &use_wl);
    if (rc != 0) return -1;

    /* 2. Read Hardware ID / OTP: group 0x0a, cmd 0x06. */
    if (fpc_send_cmd(app_id, 0x0au, 0x06u, 0, 0, &use_wl) != 0) return -2;

    g_logx("fp: fpc_pay_0_1   ", ((uint64_t)p32[1] << 32) | p32[0]);
    g_logx("fp: fpc_pay_2_3   ", ((uint64_t)p32[3] << 32) | p32[2]);
    g_logx("fp: fpc_pay_4_5   ", ((uint64_t)p32[5] << 32) | p32[4]);
    uint16_t hwid = (uint16_t)p[0x08] | ((uint16_t)p[0x09] << 8);
    uint8_t wafer_id = p[0x12];
    uint16_t wx = (uint16_t)p[0x14] | ((uint16_t)p[0x15] << 8);
    uint16_t wy = (uint16_t)p[0x16] | ((uint16_t)p[0x17] << 8);
    g_logx("fp: fpc_hwid      ", hwid);
    g_logx("fp: fpc_wafer     ", ((uint64_t)wafer_id << 32) | ((uint64_t)wx << 16) | wy);
    fp_log_ascii_line("fp: fpc_lot       ", p + 0x0a, 8);
    fp_log_ascii_line("fp: fpc_product   ", p + 0x18, 48);

    /* 3. Phase 1c Gatekeeper HAT + in-RAM listener + Level 2 bio init probe. */
    int p1c_rc = fp_probe_fpc_phase1c(app_id, km_app_id, &use_wl);
    g_logx("fp: phase1c_rc    ", (uint64_t)(int64_t)p1c_rc);

    /* 4. Non-blocking finger-detect arming (WAKEUP_SETUP 0x0a/0x03) + read GPIO 83
     *    + clean DEEP_SLEEP (0x0a/0x05) per #20/#30 (avoid blocking 0x04/0x0b). */
    g_logx("fp: gpio83_pre_wk ", fp_r32(FP_GPIO_IRQ + 4u));
    (void)fpc_send_cmd(app_id, 0x0au, 0x03u, 0, 0, &use_wl);
    g_logx("fp: fpc_wk_pay23  ", ((uint64_t)p32[3] << 32) | p32[2]);
    fp_delay_us(2000);
    g_logx("fp: gpio83_post_wk", fp_r32(FP_GPIO_IRQ + 4u));

    (void)fpc_send_cmd(app_id, 0x0au, 0x05u, 0, 0, &use_wl);
    g_logx("fp: gpio83_sleep  ", fp_r32(FP_GPIO_IRQ + 4u));

    return (hwid != 0u && hwid != 0xffffu) ? 0 : -3;
}

/* ==========================================================================
 * PART 4B: Chipone ICNF7318 (`fngap64`) PRE_INIT + KM + INIT + GET_TEE_INFO
 * ========================================================================== */
static uint32_t g_chip_seq;

static int chipone_send(uint32_t app_id, uint32_t cmd_len, uint32_t cmd_id,
                        int has_p0, uint32_t p0, const uint8_t *extra, uint32_t extra_off,
                        uint32_t extra_len, int *use_wl_inout) {
    fp_zero(FP_SHM_REQ_BUF, 4096u);
    if (cmd_len + 16u > 4096u && cmd_len + 16u <= FP_CHIP_REQ_LEN) {
        fp_zero(FP_SHM_REQ_BUF + 4096u, (cmd_len + 16u) - 4096u);
    }
    fp_zero(FP_CHIP_RSP_BUF, 0x4200u); /* clear rsp header + log + start of payload */

    volatile uint32_t *req = (volatile uint32_t *)(uintptr_t)FP_SHM_REQ_BUF;
    req[0] = cmd_len;
    req[1] = ++g_chip_seq;
    req[2] = 0u;
    req[3] = 0u;
    req[4] = cmd_id;
    if (has_p0) req[5] = p0;
    if (extra && extra_len > 0u && (uint64_t)extra_off + extra_len <= FP_CHIP_REQ_LEN) {
        fp_copy(FP_SHM_REQ_BUF + extra_off, extra, extra_len);
    }
    fp_fence();

    struct qsee_res res = {0};
    int wl = use_wl_inout ? *use_wl_inout : 0;
    qsee_app_send_buf(app_id, FP_SHM_REQ_BUF, FP_CHIP_REQ_LEN,
                      FP_CHIP_RSP_BUF, FP_CHIP_RSP_LEN, wl, 0, 0, &res);
    if (!wl && (res.smc_ret != 0 || res.result != 0)) {
        g_logx("fp: chip_plain_fl ", ((uint64_t)(res.smc_ret & 0xffffffffu) << 32) | (res.result & 0xffffffffu));
        fp_zero(FP_CHIP_RSP_BUF, 0x4200u);
        qsee_app_send_buf(app_id, FP_SHM_REQ_BUF, FP_CHIP_REQ_LEN,
                          FP_CHIP_RSP_BUF, FP_CHIP_RSP_LEN, 1, 0, 0, &res);
        if (res.smc_ret == 0 && res.result == 0 && use_wl_inout) *use_wl_inout = 1;
    }

    int32_t rsp_code = (int32_t)fp_r32(FP_CHIP_RSP_BUF + 0x00u);
    uint32_t rsp_len = fp_r32(FP_CHIP_RSP_BUF + 0x04u);
    uint32_t log_bytes = fp_r32(FP_CHIP_RSP_BUF + 0x48u);

    g_logx("fp: chip_cmd      ", cmd_id);
    g_logx("fp: chip_smc_res  ", ((uint64_t)(res.smc_ret & 0xffffffffu) << 32) | (res.result & 0xffffffffu));
    g_logx("fp: chip_rsp_code ", ((uint64_t)rsp_len << 32) | (uint32_t)rsp_code);

    if ((res.smc_ret != 0 || res.result != 0 || rsp_code != 0) && log_bytes > 0u) {
        if (log_bytes > 0x4000u) log_bytes = 0x4000u;
        fp_log_ascii_block("fp: --- fpCoreTA log ---\n",
                           (const volatile uint8_t *)(uintptr_t)(FP_CHIP_RSP_BUF + 0x50u),
                           log_bytes);
    }
    return (res.smc_ret == 0 && res.result == 0 && rsp_code == 0) ? 0 : -1;
}

static void chipone_try_keymaster_key(uint32_t km_app_id, uint32_t fp_app_id, int *use_wl) {
    if (!km_app_id) return;
    fp_zero(FP_SHM_KM_REQ, FP_KM_REQ_LEN + FP_KM_RSP_LEN);
    volatile uint32_t *km_req = (volatile uint32_t *)(uintptr_t)FP_SHM_KM_REQ;
    km_req[0] = 0x205u; /* KM_GET_AUTH_TOKEN_KEY */
    km_req[1] = 0x02u;
    fp_fence();

    struct qsee_res res = {0};
    qsee_app_send_buf(km_app_id, FP_SHM_KM_REQ, FP_KM_REQ_LEN,
                      FP_SHM_KM_RSP, FP_KM_RSP_LEN, *use_wl, 0, 0, &res);
    if (!*use_wl && (res.smc_ret != 0 || res.result != 0)) {
        fp_zero(FP_SHM_KM_RSP, FP_KM_RSP_LEN);
        qsee_app_send_buf(km_app_id, FP_SHM_KM_REQ, FP_KM_REQ_LEN,
                          FP_SHM_KM_RSP, FP_KM_RSP_LEN, 1, 0, 0, &res);
    }
    int32_t km_st = (int32_t)fp_r32(FP_SHM_KM_RSP + 0x00u);
    uint32_t km_off = fp_r32(FP_SHM_KM_RSP + 0x04u);
    uint32_t km_len = fp_r32(FP_SHM_KM_RSP + 0x08u);
    g_logx("fp: km_key_res    ", ((uint64_t)(res.result & 0xffffffffu) << 32) | (uint32_t)km_st);
    g_logx("fp: km_key_offlen ", ((uint64_t)km_off << 32) | km_len);

    if (res.smc_ret == 0 && res.result == 0 && km_st == 0 &&
        km_len > 0u && km_len <= 0x380u && km_off <= FP_KM_RSP_LEN &&
        km_len <= FP_KM_RSP_LEN - km_off) {
        /* TCI_FP_CMD_SET_AUTH_TOKEN_KEY: cmd_len = 0xc818, payload at +0x10:
         * { u32 0x23, u32 0, u32 0, u32 km_len, key_bytes[km_len] }. */
        uint8_t key_hdr[12];
        for (int i = 0; i < 8; ++i) key_hdr[i] = 0;
        key_hdr[8]  = (uint8_t)(km_len & 0xffu);
        key_hdr[9]  = (uint8_t)((km_len >> 8) & 0xffu);
        key_hdr[10] = (uint8_t)((km_len >> 16) & 0xffu);
        key_hdr[11] = (uint8_t)((km_len >> 24) & 0xffu);

        fp_zero(FP_SHM_REQ_BUF, 0xc828u);
        fp_zero(FP_CHIP_RSP_BUF, 0x4200u);
        volatile uint32_t *req = (volatile uint32_t *)(uintptr_t)FP_SHM_REQ_BUF;
        req[0] = 0xc818u;
        req[1] = ++g_chip_seq;
        req[4] = 0x23u;
        fp_copy(FP_SHM_REQ_BUF + 0x14u, key_hdr, 12u);
        fp_copy(FP_SHM_REQ_BUF + 0x20u,
                (const uint8_t *)(uintptr_t)(FP_SHM_KM_RSP + km_off), km_len);
        fp_fence();
        qsee_app_send_buf(fp_app_id, FP_SHM_REQ_BUF, FP_CHIP_REQ_LEN,
                          FP_CHIP_RSP_BUF, FP_CHIP_RSP_LEN, *use_wl, 0, 0, &res);
        int32_t set_rc = (int32_t)fp_r32(FP_CHIP_RSP_BUF + 0x00u);
        g_logx("fp: chip_set_km   ", ((uint64_t)(res.result & 0xffffffffu) << 32) | (uint32_t)set_rc);
    }
}

static int fp_probe_chipone(uint32_t app_id, uint32_t km_app_id) {
    g_chip_seq = 0;
    int use_wl = 0;
    /* Clear entire Chipone req + rsp buffers once so QSEE never sees stale DRAM. */
    fp_zero(FP_SHM_REQ_BUF, FP_CHIP_REQ_LEN + FP_CHIP_RSP_LEN);
    const volatile uint8_t *pay = (const volatile uint8_t *)(uintptr_t)(FP_CHIP_RSP_BUF + 0x4080u);

    /* 1. TCI_FP_CMD_PRE_INIT (0x33, cmd_len = 4). */
    if (chipone_send(app_id, 4u, 0x33u, 0, 0, 0, 0, 0, &use_wl) == 0) {
        uint64_t feat = fp_le(pay + 0x08u, 8u);
        g_logx("fp: chip_features ", feat);
    }

    /* 2. Pass keymaster64 encapsulated auth token key if resident. */
    chipone_try_keymaster_key(km_app_id, app_id, &use_wl);

    /* 3. TCI_FP_CMD_INIT (0x00, cmd_len = 8, param0 = 0x08). */
    if (chipone_send(app_id, 8u, 0x00u, 1, 0x08u, 0, 0, 0, &use_wl) != 0) {
        return -1;
    }

    /* 4. TCI_FP_CMD_GET_TEE_INFO (0x1e, cmd_len = 4). */
    if (chipone_send(app_id, 4u, 0x1eu, 0, 0, 0, 0, 0, &use_wl) != 0) {
        return -2;
    }
    uint32_t chip_rev  = (uint32_t)fp_le(pay + 0x04u, 4u);
    uint32_t chip_hwid = (uint32_t)fp_le(pay + 0x08u, 4u);
    uint32_t sensor_id = (uint32_t)fp_le(pay + 0x0cu, 4u);
    uint32_t cac_mode  = (uint32_t)fp_le(pay + 0xe4u, 4u);
    uint32_t enrol_cnt = (uint32_t)fp_le(pay + 0xe8u, 4u);
    uint32_t cal_done  = (uint32_t)fp_le(pay + 0xecu, 4u);
    g_logx("fp: chip_rev      ", chip_rev);
    g_logx("fp: chip_hwid     ", chip_hwid);
    g_logx("fp: chip_sensorid ", sensor_id);
    g_logx("fp: chip_cac_cal  ", ((uint64_t)cac_mode << 32) | ((uint64_t)enrol_cnt << 16) | (cal_done & 0xffffu));
    fp_log_ascii_line("fp: chip_algo     ", pay + 0x1cu, 48);
    fp_log_ascii_line("fp: chip_ver      ", pay + 0x5cu, 48);
    fp_log_ascii_line("fp: chip_commit   ", pay + 0x9cu, 48);

    /* 5. Optional TCI_FP_CMD_READ_REG (0x1d) of reg 0x00 and 0x1c. */
    if (chipone_send(app_id, 8u, 0x1du, 1, 0x00u, 0, 0, 0, &use_wl) == 0) {
        g_logx("fp: chip_reg00    ", fp_le(pay + 0x04u, 4u));
    }
    if (chipone_send(app_id, 8u, 0x1du, 1, 0x1cu, 0, 0, 0, &use_wl) == 0) {
        g_logx("fp: chip_reg1c    ", fp_le(pay + 0x04u, 4u));
    }
    return (chip_hwid != 0u && chip_hwid != 0xffffffffu) ? 0 : -3;
}

static int fp_run_one_vendor(int vendor, uint32_t existing_id, uint32_t km_app_id) {
    uint32_t app_id = existing_id;
    int started_here = 0;
    if (!app_id) {
        if (vendor == FP_VENDOR_FPC) {
            app_id = qsee_app_start("fpctzapp", fp_fpc_ta_blob, fp_fpc_ta_blob_end);
        } else {
            app_id = qsee_app_start("fngap64", fp_chipone_ta_blob, fp_chipone_ta_blob_end);
        }
        started_here = (app_id != 0u);
    }
    if (!app_id) return -1;

    int rc = (vendor == FP_VENDOR_FPC) ? fp_probe_fpc(app_id, km_app_id)
                                       : fp_probe_chipone(app_id, km_app_id);
    if (started_here) qsee_app_shutdown(app_id);
    return rc;
}

#ifndef FP_PROBE_LIBRARY /* loader/key_probe.c takes the calls above, not this */
void fogona_fp_probe(fp_log_str_fn logs, fp_log_hex_fn logx) {
    g_logs = logs;
    g_logx = logx;

    g_logs("=== fp: Phase 1 probe start ===\n");

    /* 1. Passive strictly read-only UFS `persist` detection. */
    int vendor = fp_probe_persist_ufs();
    g_logx("fp: detected_ic   ", (uint64_t)vendor);

    /* 2. Normal-World GPIO 83/104/108 power + reset liveness. */
    fp_probe_gpio_power_reset();

    /* 3. SHMBridge + QSEECOM probe under AP hardware watchdog protection. */
    fp_wdt_arm();
    fp_zero(FP_SHM_QSEE_LOG, 4096u);

    struct qsee_res res = {0};
    qsee_smc_raw(SCM_SHMBRIDGE_ENABLE, 0u, 0, 0, 0, 0, &res);
    g_logx("fp: shmb_en_res   ", ((uint64_t)(res.smc_ret & 0xffffffffu) << 32) | (res.result & 0xffffffffu));

    qsee_smc_raw(SCM_SHMBRIDGE_CREATE, 0x04u,
                 (uint64_t)FP_SHM_BASE | 0x6ull,
                 (uint64_t)FP_SHM_BASE | 0x6ull,
                 (uint64_t)FP_SHM_SIZE | (1ull << 9),
                 3ull /* VMID_HLOS */, &res);
    g_logx("fp: shmb_cr_res   ", ((uint64_t)(res.smc_ret & 0xffffffffu) << 32) | (res.result & 0xffffffffu));
    g_logx("fp: shmb_handle   ", res.resp_type);
    int have_shm = (res.smc_ret == 0 && res.result == 0);
    uint64_t shm_handle = have_shm ? res.resp_type : 0ull;

    /* Dedicated 4 KiB SHMBridge for QSEE log ring (retained permanently; never deleted). */
    qsee_smc_raw(SCM_SHMBRIDGE_CREATE, 0x04u,
                 (uint64_t)FP_SHM_QSEE_LOG | 0x6ull,
                 (uint64_t)FP_SHM_QSEE_LOG | 0x6ull,
                 (uint64_t)FP_QSEE_LOG_SIZE | (1ull << 9),
                 3ull /* VMID_HLOS */, &res);
    int have_log_shm = (res.smc_ret == 0 && res.result == 0);
    g_logx("fp: log_shmb_res  ", ((uint64_t)(res.smc_ret & 0xffffffffu) << 32) | (res.result & 0xffffffffu));
    if (have_log_shm || !have_shm) {
        qsee_smc_raw(QSEOS_REGISTER_LOG, 0x22u, FP_SHM_QSEE_LOG, FP_QSEE_LOG_SIZE, 0, 0, &res);
        g_logx("fp: qseelog_reg   ", ((uint64_t)(res.smc_ret & 0xffffffffu) << 32) | (res.result & 0xffffffffu));
    }

    /* Register in-RAM QSEE 5.10 listeners (0x2000 RPMB zero-UFS stub, 0x7000 GPFS, 0x000B Time). */
    if (have_shm) {
        qsee_register_listeners();
    }

    /* Check what UEFI/TZ already has loaded. */
    (void)qsee_app_lookup("cmnlib64");
    (void)qsee_app_lookup("commonlib64");
    uint32_t km_id   = qsee_app_lookup("keymaster64");
    uint32_t fpc_id  = qsee_app_lookup("fpctzapp");
    uint32_t chip_id = qsee_app_lookup("fngap64");

    int ok = 0;
    if (vendor == FP_VENDOR_FPC) {
        ok = (fp_run_one_vendor(FP_VENDOR_FPC, fpc_id, km_id) == 0);
    } else if (vendor == FP_VENDOR_CHIPONE) {
        ok = (fp_run_one_vendor(FP_VENDOR_CHIPONE, chip_id, km_id) == 0);
    } else {
        /* Unknown persist vendor: try FPC first, then Chipone (matches stock init script). */
        ok = (fp_run_one_vendor(FP_VENDOR_FPC, fpc_id, km_id) == 0);
        if (!ok) {
            fp_probe_gpio_power_reset();
            ok = (fp_run_one_vendor(FP_VENDOR_CHIPONE, chip_id, km_id) == 0);
        }
    }

    if (!ok) fp_dump_qsee_and_tz_log();

    /* Deregister listeners cleanly BEFORE deleting the SHMBridge! */
    qsee_deregister_listeners();

    /* Power down sensor cleanly keeping EGPIO_ENABLE (bit 12) set so OUT=0 latches,
     * then delete the 8 MiB main SHMBridge before entering seL4. */
    fp_w32(FP_GPIO_RST + 0u, 0x12c0u);
    fp_w32(FP_GPIO_RST + 4u, 0u);
    fp_delay_us(1000);
    fp_w32(FP_GPIO_LDO + 0u, 0x1200u);
    fp_w32(FP_GPIO_LDO + 4u, 0u);
    if (have_shm) {
        qsee_smc_raw(SCM_SHMBRIDGE_DELETE, 0x01u, shm_handle, 0, 0, 0, &res);
        g_logx("fp: shmb_del_res  ", ((uint64_t)(res.smc_ret & 0xffffffffu) << 32) | (res.result & 0xffffffffu));
    }
    fp_wdt_disarm();
    g_logs("=== fp: Phase 1 probe end ===\n");
}
#endif
