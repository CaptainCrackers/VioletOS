#include "memory.h"
#include "smem_mmi_info.h"
#ifdef FOGONA_EMBED_LZ4
#include "../loader/lz4.h"
#endif

typedef void (*Logger)(const char *, unsigned long);
extern unsigned long read_counter(void), read_cntfrq(void);
extern const uint8_t rfs_fsg_blob[], rfs_fsg_blob_end[];
extern const uint8_t wlan_dsp_blob[], wlan_dsp_blob_end[];
extern const uint8_t wlan_board_blob[], wlan_board_blob_end[];
extern const uint8_t wlan_regdb_blob[], wlan_regdb_blob_end[];

static volatile uint32_t *word(unsigned long address)
{
    return (volatile uint32_t *)address;
}

static void fence(void) { __asm__ volatile("dsb sy" ::: "memory"); }
static void dma_write(unsigned long address, unsigned value) { *word(address) = value; fence(); }
static void wlan_word64(unsigned long address, unsigned long value)
{
    *(volatile unsigned long *)address = value;
    fence();
}

enum {
    WLAN_SMMU = 0x0c600000,
    WLAN_DMA_PA = FG_WLAN_DMA,
    WLAN_DMA_IOVA = 0xa0000000u,
    WLAN_DMA_BYTES = 0x200000,
    WLAN_DMA_L1 = 0xc6800000,
    WLAN_DMA_L2 = 0xc6801000,
};
static unsigned wlan_context_base;
#include "wlan_dma.inc"

enum { AP_WDT = 0x0f017000, AP_WDT_HZ = 32765 };
/* Covers one step. The loader normally has it armed already (loader.c
 * wdt_arm): then the step only starts with the whole time, and it stays armed. */
static int own_ap_watchdog;
static int arm_ap_watchdog(void)
{
    dma_write(AP_WDT + 4, 1);
    own_ap_watchdog = !(*word(AP_WDT + 8) & 1);
    if (!own_ap_watchdog) return 1;
    dma_write(AP_WDT + 16, 8 * AP_WDT_HZ);
    dma_write(AP_WDT + 20, 12 * AP_WDT_HZ);
    dma_write(AP_WDT + 8, 1);
    return *word(AP_WDT + 8) & 1;
}
static void disarm_ap_watchdog(void)
{
    if (own_ap_watchdog) dma_write(AP_WDT + 8, 0);
    else dma_write(AP_WDT + 4, 1);
}

void live_usb_poll(void) {}

#define fs1 ((uint8_t *)(uintptr_t)FG_WLAN_EFS)
#define fs2 (fs1 + FG_WLAN_FS_BYTES)
#define fsc (fs2 + FG_WLAN_FS_BYTES)
static unsigned rfs_sizes[3];
#include "efs-stock-ufs.inc"
#include "rfs_preseed_ufs.inc"

static unsigned be32(const uint8_t *p)
{
    return (unsigned)p[0] << 24 | (unsigned)p[1] << 16 | (unsigned)p[2] << 8 | p[3];
}

static unsigned le32_u8(const uint8_t *p)
{
    return (unsigned)p[0] | (unsigned)p[1] << 8 | (unsigned)p[2] << 16 | (unsigned)p[3] << 24;
}

static unsigned long be64_u8(const uint8_t *p)
{
    return ((unsigned long)be32(p) << 32) | (unsigned long)be32(p + 4);
}

static int chosen_str_eq(const uint8_t *p, unsigned max, const char *lit)
{
    unsigned i = 0;
    while (i < max && lit[i] && p[i] == (uint8_t)lit[i]) ++i;
    return !lit[i] && i < max && p[i] == 0;
}

static unsigned chosen_append_cstr(char *dst, unsigned pos, unsigned cap, const char *s)
{
    while (*s && pos + 1u < cap) dst[pos++] = *s++;
    dst[pos] = 0;
    return pos;
}

static void chosen_log_u64(const char *tag, const uint8_t *name, unsigned nmax,
                           unsigned long val, Logger log_value)
{
    char line[96];
    unsigned pos = chosen_append_cstr(line, 0u, sizeof(line), tag);
    for (unsigned i = 0; i < nmax && name[i] && pos + 2u < sizeof(line); ++i)
        line[pos++] = (name[i] >= 0x20u && name[i] < 0x7fu) ? (char)name[i] : '.';
    pos = chosen_append_cstr(line, pos, sizeof(line), " ");
    log_value(line, val);
}

static void chosen_log_slices(const char *tag, const uint8_t *name, unsigned nmax,
                              const uint8_t *data, unsigned len, unsigned max_slices,
                              Logger log_value)
{
    if (!log_value || !len) return;
    unsigned off = 0u;
    for (unsigned s = 0u; s < max_slices && off < len; ++s) {
        char line[128];
        unsigned pos = chosen_append_cstr(line, 0u, sizeof(line), tag);
        for (unsigned i = 0; i < nmax && name[i] && i < 24u && pos + 8u < sizeof(line); ++i)
            line[pos++] = (name[i] >= 0x20u && name[i] < 0x7fu) ? (char)name[i] : '.';
        pos = chosen_append_cstr(line, pos, sizeof(line), "=");
        unsigned take = 0u;
        while (off + take < len && take < 64u && pos + 8u < sizeof(line)) {
            uint8_t c = data[off + take++];
            if (c == 0u) c = '|';
            else if (c == '\n' || c == '\r' || c == '\t') c = ' ';
            else if (c < 0x20u || c >= 0x7fu) c = '.';
            line[pos++] = (char)c;
        }
        pos = chosen_append_cstr(line, pos, sizeof(line), " @");
        log_value(line, off);
        off += take;
    }
}

static int chosen_is_ascii_text(const uint8_t *p, unsigned len)
{
    if (!len) return 0;
    unsigned n = len;
    while (n > 0u && p[n - 1u] == 0u) --n;
    if (!n) return 0;
    for (unsigned i = 0u; i < n; ++i) {
        uint8_t c = p[i];
        if (!(c == 0u || c == '\n' || c == '\r' || c == '\t' || (c >= 0x20u && c < 0x7fu)))
            return 0;
    }
    return 1;
}

static void chosen_probe_fdt(const uint8_t *fdt, Logger log_value)
{
    if (!log_value || !fdt || (uintptr_t)fdt < 0x40000000ul ||
        (uintptr_t)fdt >= 0xc0000000ul || be32(fdt) != 0xd00dfeedu)
        return;
    unsigned size = be32(fdt + 4), structure = be32(fdt + 8), strings = be32(fdt + 12);
    unsigned string_size = be32(fdt + 32), struct_size = be32(fdt + 36);
    if (size < 40u || size > 4u * 1024u * 1024u || structure < 40u || structure > size ||
        struct_size > size - structure || strings < 40u || strings > size ||
        string_size > size - strings)
        return;
    const uint8_t *p = fdt + structure, *end = p + struct_size;
    const uint8_t *strtab = fdt + strings;
    unsigned depth = 0u, chosen = 0u, props_logged = 0u;
    unsigned long initrd0 = 0ul, initrd1 = 0ul;
    int has_rd0 = 0, has_rd1 = 0;

    while ((unsigned long)(end - p) >= 4u) {
        unsigned tag = be32(p);
        p += 4;
        if (tag == 1u) {
            unsigned len = 0u;
            while (p + len < end && p[len]) ++len;
            unsigned aligned = (len + 4u) & ~3u;
            if (p + len >= end || aligned > (unsigned long)(end - p)) return;
            ++depth;
            if (depth == 2u && len == 6u && chosen_str_eq(p, len + 1u, "chosen")) chosen = 1u;
            else if (chosen && depth == 3u && props_logged++ < 40u)
                chosen_log_u64("chosen: node ", p, len + 1u, depth, log_value);
            p += aligned;
        } else if (tag == 2u) {
            if (!depth) return;
            if (depth == 2u) chosen = 0u;
            --depth;
        } else if (tag == 3u) {
            if ((unsigned long)(end - p) < 8u) return;
            unsigned len = be32(p), name = be32(p + 4);
            p += 8;
            unsigned long aligned = ((unsigned long)len + 3ul) & ~3ul;
            if (aligned > (unsigned long)(end - p)) return;
            if (chosen && depth == 2u && name < string_size && props_logged++ < 40u) {
                const uint8_t *pname = strtab + name;
                unsigned pmax = string_size - name;
                if (chosen_str_eq(pname, pmax, "rng-seed")) {
                    chosen_log_u64("chosen: prop ", pname, pmax, len, log_value);
                } else {
                    if (chosen_str_eq(pname, pmax, "linux,initrd-start") && (len == 4u || len == 8u)) {
                        initrd0 = (len == 8u) ? be64_u8(p) : (unsigned long)be32(p);
                        has_rd0 = 1;
                    } else if (chosen_str_eq(pname, pmax, "linux,initrd-end") && (len == 4u || len == 8u)) {
                        initrd1 = (len == 8u) ? be64_u8(p) : (unsigned long)be32(p);
                        has_rd1 = 1;
                    }
                    if (len == 4u || len == 8u) {
                        unsigned long val = (len == 8u) ? be64_u8(p) : (unsigned long)be32(p);
                        chosen_log_u64("chosen: int ", pname, pmax, val, log_value);
                    }
                    if (chosen_is_ascii_text(p, len)) {
                        unsigned nlen = len;
                        while (nlen > 0u && p[nlen - 1u] == 0u) --nlen;
                        chosen_log_slices("str ", pname, pmax, p, nlen, 4u, log_value);
                    } else if (len != 4u && len != 8u) {
                        chosen_log_u64("chosen: bin ", pname, pmax, len, log_value);
                    }
                }
            }
            p += aligned;
        } else if (tag == 9u) {
            break;
        } else if (tag != 4u) {
            return;
        }
    }
    if (has_rd0 && has_rd1 && initrd0 >= 0x40000000ul && initrd0 < initrd1 &&
        initrd1 <= 0xc0000000ul && (initrd1 - initrd0) <= 0x06000000ul) {
        unsigned long rd_sz = initrd1 - initrd0;
        log_value("chosen: initrd_sz ", rd_sz);
        if (rd_sz >= 20ul) {
            const uint8_t *rd_end = (const uint8_t *)(uintptr_t)initrd1;
            static const char bc_magic[13] = "#BOOTCONFIG\n";
            int is_bc = 1;
            for (unsigned i = 0u; i < 12u; ++i)
                if (rd_end[-12 + (int)i] != (uint8_t)bc_magic[i]) is_bc = 0;
            if (is_bc) {
                unsigned bc_sz = le32_u8(rd_end - 20);
                log_value("chosen: bootcfg   ", bc_sz);
                if (bc_sz > 0u && (unsigned long)bc_sz <= rd_sz - 20ul)
                    chosen_log_slices("bc ", (const uint8_t *)"cfg", 4u,
                                      rd_end - 20 - bc_sz, bc_sz, 8u, log_value);
            } else {
                log_value("chosen: rdtail    ", be64_u8(rd_end - 8));
            }
        }
    }
}

/* Fogona ABL supplies /chosen/rng-seed. Consume it before entering seL4 and
 * leave the copy only in the private Radio handoff page. */
static int boot_seed(uint8_t *fdt, volatile uint8_t *out)
{
    if ((uintptr_t)fdt < 0x40000000ul || (uintptr_t)fdt >= 0x50000000ul ||
        be32(fdt) != 0xd00dfeedu)
        return 0;
    unsigned size = be32(fdt + 4), structure = be32(fdt + 8), strings = be32(fdt + 12);
    unsigned string_size = be32(fdt + 32), struct_size = be32(fdt + 36);
    if (size < 40 || size > 4 * 1024 * 1024 || structure > size ||
        struct_size > size - structure || strings > size || string_size > size - strings)
        return 0;
    uint8_t *p = fdt + structure, *end = p + struct_size;
    unsigned depth = 0, chosen = 0;
    while ((unsigned long)(end - p) >= 4) {
        unsigned tag = be32(p);
        p += 4;
        if (tag == 1) {
            unsigned len = 0;
            while (p + len < end && p[len]) ++len;
            unsigned aligned = (len + 4) & ~3u;
            if (aligned > (unsigned long)(end - p)) return 0;
            ++depth;
            if (depth == 2 && len == 6 && p[0]=='c' && p[1]=='h' && p[2]=='o' &&
                p[3]=='s' && p[4]=='e' && p[5]=='n') chosen = 1;
            p += aligned;
        } else if (tag == 2) {
            if (!depth) return 0;
            if (depth == 2) chosen = 0;
            --depth;
        } else if (tag == 3) {
            if ((unsigned long)(end - p) < 8) return 0;
            unsigned len = be32(p), name = be32(p + 4);
            p += 8;
            if (len > (unsigned long)(end - p) || ((len + 3) & ~3u) > (unsigned long)(end - p))
                return 0;
            static const char required[] = "rng-seed";
            const uint8_t *property = name <= string_size && sizeof(required) <= string_size - name
                                      ? fdt + strings + name : 0;
            unsigned match = 0;
            if (property)
                while (match < sizeof(required) && property[match] == required[match]) ++match;
            if (chosen && depth == 2 && match == sizeof(required) && len >= 64) {
                unsigned bits = 0, different = 0;
                for (unsigned i = 0; i < 64; ++i) {
                    bits |= p[i];
                    different |= p[i] ^ p[0];
                }
                if (!bits || !different) return 0;
                for (unsigned i = 0; i < 64; ++i) out[i] = p[i];
                for (unsigned i = 0; i < len; ++i) ((volatile uint8_t *)p)[i] = 0;
                return 1;
            }
            p += (len + 3) & ~3u;
        } else if (tag != 4) {
            return 0;
        }
    }
    return 0;
}

int fg_wlan_prepare(uint8_t *fdt, Logger log_value)
{
    volatile struct FgWlanHandoff *state = (void *)(uintptr_t)FG_WLAN_HANDOFF;
    if (!arm_ap_watchdog()) return 0;
    int dma = wlan_dma_context(log_value);
    disarm_ap_watchdog();
    if (!dma || !snapshot_modem_efs(log_value)) return 0;
    rfs_preseed_probe_ufs(log_value);
    const unsigned embedded_indices[3] = {FG_WLAN_FSG, FG_WLAN_BOARD, FG_WLAN_REGDB};
    const uint8_t *const emb_starts[] = {rfs_fsg_blob, wlan_board_blob, wlan_regdb_blob};
    const uint8_t *const emb_ends[] = {rfs_fsg_blob_end, wlan_board_blob_end, wlan_regdb_blob_end};
    unsigned used = 0;
    for (unsigned k = 0; k < 3u; ++k) {
        unsigned idx = embedded_indices[k];
        unsigned long size = (unsigned long)(emb_ends[k] - emb_starts[k]);
        if (!size || size > FG_WLAN_FW_BYTES - used) return 0;
        volatile uint8_t *to = (void *)(uintptr_t)(FG_WLAN_FIRMWARE + used);
        for (unsigned j = 0; j < size; ++j) to[j] = emb_starts[k][j];
        state->blobs[idx].offset = used;
        state->blobs[idx].size = (uint32_t)size;
        used += (unsigned)size;
    }
    used = (used + 15u) & ~15u;
    if (used > FG_WLAN_FW_BYTES) return 0;
#ifdef FOGONA_UFS_FIRMWARE
    /* Leave remaining FG_WLAN_FIRMWARE tail reserved for UFS-loaded wlanmdsp.mbn. */
    state->blobs[FG_WLAN_DSP].offset = used;
    state->blobs[FG_WLAN_DSP].size = 0u;
#elif defined(FOGONA_EMBED_LZ4)
    {
        unsigned long raw_len = (unsigned long)(wlan_dsp_blob_end - wlan_dsp_blob);
        size_t decoded = 0u;
        if (!raw_len ||
            fg_lz4_decompress_stream(wlan_dsp_blob, raw_len,
                                     (uint8_t *)(uintptr_t)(FG_WLAN_FIRMWARE + used),
                                     FG_WLAN_FW_BYTES - used, &decoded) != 0 ||
            decoded == 0u) {
            return 0;
        }
        state->blobs[FG_WLAN_DSP].offset = used;
        state->blobs[FG_WLAN_DSP].size = (uint32_t)decoded;
        used += (unsigned)decoded;
    }
#else
    {
        unsigned long size = (unsigned long)(wlan_dsp_blob_end - wlan_dsp_blob);
        if (!size || size > FG_WLAN_FW_BYTES - used) return 0;
        volatile uint8_t *to = (void *)(uintptr_t)(FG_WLAN_FIRMWARE + used);
        for (unsigned j = 0; j < size; ++j) to[j] = wlan_dsp_blob[j];
        state->blobs[FG_WLAN_DSP].offset = used;
        state->blobs[FG_WLAN_DSP].size = (uint32_t)size;
        used += (unsigned)size;
    }
#endif
    for (unsigned i = 0; i < 3; ++i) state->efs_bytes[i] = rfs_sizes[i];
    volatile uint64_t *dma_buffer = (void *)(uintptr_t)FG_WLAN_DMA;
    for (unsigned i = 0; i < WLAN_DMA_BYTES / 8; ++i) dma_buffer[i] = 0;
    {
        struct FgMmiSmemDiag mmi_diag;
        struct FgCellDiagHandoff cd;
        uint8_t *cdp = (uint8_t *)&cd;
        chosen_probe_fdt(fdt, log_value);
        (void)fg_smem_publish_mmi_info(fdt, (uintptr_t)FG_WLAN_SMEM,
                                       (uintptr_t)FG_WLAN_LOCK, &mmi_diag, log_value);
        {
            const uint8_t *vals[3] = {mmi_diag.device, mmi_diag.radio_str, mmi_diag.carrier};
            const char *tags[3] = {"dev", "rad", "car"};
            for (unsigned k = 0u; k < 3u; ++k) {
                unsigned n = 0u;
                while (n < 16u && vals[k][n]) ++n;
                if (n) chosen_log_slices("mmi ", (const uint8_t *)tags[k], 4u, vals[k], n, 1u, log_value);
            }
        }
        for (unsigned i = 0; i < sizeof(cd); ++i) cdp[i] = 0u;
        cd.magic = FG_CELL_DIAG_HANDOFF_MAGIC;
        cd.mmi_smem_status = mmi_diag.status;
        cd.mmi_smem_rev = mmi_diag.system_rev;
        cd.mmi_smem_radio = mmi_diag.radio;
        for (unsigned i = 0; i < sizeof(cd.mmi_smem_dev) && i < sizeof(mmi_diag.device); ++i)
            cd.mmi_smem_dev[i] = mmi_diag.device[i];
        volatile uint8_t *dst_cd =
            (volatile uint8_t *)(uintptr_t)(FG_WLAN_HANDOFF + FG_CELL_DIAG_HANDOFF_OFFSET);
        for (unsigned i = 0; i < sizeof(cd); ++i) dst_cd[i] = cdp[i];
    }
    int seeded = boot_seed(fdt, state->seed);
    log_value("wlan: boot entropy available ", seeded);
    return seeded;
}

static void codec_update(unsigned addr, unsigned mask, unsigned value)
{
    dma_write(addr, (*word(addr) & ~mask) | (value & mask));
}

static void codec_wait_us(unsigned us)
{
    unsigned long end = read_counter() + read_cntfrq() * us / 1000000;
    while (read_counter() < end) {}
}

static void codec_bus(unsigned macro, unsigned bus, unsigned hctl, void (*log)(const char *, unsigned long))
{
    codec_update(macro, 3, 3);
    codec_update(macro + 4, 3, 1);
    codec_update(macro + 8, 2, 2);
    codec_update(macro + 8, 1, 1);
    codec_update(macro + 8, 2, 0);
    codec_update(hctl, 2, 0);
    codec_wait_us(505);
    dma_write(bus + 0x101c, (47 << 16) | (1 << 3));
    dma_write(bus + 0x500, 1);
    codec_update(bus + 0x1048, 0x3e0000, 0x3e0000);
    dma_write(bus + 0x314, 3);
    dma_write(bus + 0x1044, 2);
    dma_write(bus + 4, 2);
    dma_write(bus + 4, 3);
    codec_wait_us(35000);
    codec_update(bus + 0x314, 0x80000000, 0x80000000);
    log("codec: bus/state ", ((unsigned long)bus<<32)|*word(bus+0x1090));
    log("codec: device ID ", ((unsigned long)*word(bus+0x538)<<32)|*word(bus+0x53c));

}

#include "../wcd937x.h"

/* Idle amps stay muted while the RX SoundWire paths are clocked. */
static void codec_swr_write(unsigned bus, unsigned dev, unsigned reg, unsigned data)
{
    unsigned id = dev == 15 ? 15 : (wcd_id = wcd_id % 14 + 1);
    dma_write(bus + 0x300, (data << 24) | (dev << 20) | (id << 16) | reg);
    codec_wait_us(250);
}

static unsigned codec_rx_ports(void)
{
    const unsigned bus = 0x0a610000;
    unsigned bank = 1 ^ (*word(bus + 0x104c) & 1);
    /* Bengali IDP 48 kHz WCD937x port table: stereo PDM, Class H and compander. */
    static const unsigned ports[][7] = {
        {3, 3, 0, 1, 1, 0xff, 0xff},
        {1, 31, 0, 7, 0, 0x36, 0},
        {3, 31, 11, 4, 0, 0xff, 1}
    };
    for (unsigned i = 0; i < 3; ++i) {
        const unsigned *p = ports[i];
        unsigned slave = 0x120 + i * 256 + bank * 16;
        unsigned master = bus + 0x1124 + i * 256 + bank * 64;
        codec_swr_write(bus, 1, slave, p[0]);
        codec_swr_write(bus, 1, slave + 2, p[1]);
        codec_swr_write(bus, 1, slave + 4, p[2]);
        codec_swr_write(bus, 1, slave + 5, p[2]);
        codec_swr_write(bus, 1, 0x103 + i * 256, p[3]);
        codec_swr_write(bus, 1, slave + 8, p[4]);
        if (p[5] != 0xff) codec_swr_write(bus, 1, slave + 6, p[5]);
        if (p[6] != 0xff) codec_swr_write(bus, 1, slave + 7, p[6]);
        dma_write(master, p[0] << 24 | p[2] << 16 | p[2] << 8 | p[1]);
        dma_write(master + 4, p[4]);
        dma_write(bus + 0x112c + i * 256, p[3]);
        dma_write(master + 16, p[5] == 0xff ? 0xf0 : 0x63);
        if (p[6] != 0xff) dma_write(master + 20, p[6]);
    }
    dma_write(bus + 0x101c + 64 * bank, (5 << 16) | 0xf);
    codec_swr_write(bus, 15, 0x60 + bank * 16, 0xf);
    codec_wait_us(2000);
    return (*word(bus + 0x104c) & 1) == bank;
}

static int codec_detector(void)
{
    unsigned v16, v17, trim, chip;
    if (!wcd_read(0x3403, &chip) || chip != 10 ||
        !wcd_read(0x34c0, &v16) || !wcd_read(0x34c1, &v17) || !wcd_read(0x34cd, &trim)) return 0;
    if (!wcd_update(0x3103, 0x8e, 0x80 | ((v16 == 2 || v17 > 9) ? trim & 14 : 14))) return 0;
    codec_wait_us(1010);
    if (!wcd_update(0x3103, 0x40, 0x40)) return 0;
    codec_wait_us(1010);
    if (!wcd_update(0x312a, 0x10, 0) || !wcd_update(0x3029, 0xf0, 0x80) ||
        !wcd_update(0x3001, 0x80, 0x80) || !wcd_update(0x3001, 0x40, 0x40)) return 0;
    codec_wait_us(10010);
    return wcd_update(0x3001, 0x40, 0) && wcd_update(0x31b1, 31, 6) &&
           wcd_update(0x3014, 0x9d, 0x9d) && wcd_update(0x3122, 15, 6) &&
           wcd_update(0x3015, 1, 1) && wcd_update(0x3120, 0x83, 0x82);
}

/* Read the LPASS controllers only after a successful PRM clock grant. */
void fg_codec_identify(void (*log_value)(const char *, unsigned long))
{
    if (!arm_ap_watchdog()) return;
    /* Motorola's codec reset is TLMM GPIO92, asserted low. */
    dma_write(0x0055c004, 0);
    codec_update(0x0055c000, 0x3ff, (1<<9)|(7<<6));
    codec_wait_us(1200);
    dma_write(0x0055c004, 2);
    codec_wait_us(5500);
    /* RETUS LPI drive, keeper on data lanes, and fast edges on both buses. */
    codec_update(0x0a95a000, 0x3f3f, 0x3f3f);
    codec_update(0x0a730000, 1, 1);
    codec_update(0x0a730004, 3, 3);
    codec_update(0x0a730004, 3, 1);
    codec_update(0x0a730080, 2, 2);
    /* Bolero 2.1 supplies microphone clocks in the VA macro. */
    for (unsigned i = 0; i < 3; ++i) codec_update(0x0a7300d0 + 4*i, 0xee, 0xcc);
    for (unsigned i=0; i<6; ++i)
        codec_update(0x0a7c0000 + 0x1000*i, 0x3ff, (4<<6)|(1<<2) | (i % 3 ? 2 : 0));
    codec_bus(0x0a600100, 0x0a610000, 0x0a6a9098, log_value);
    codec_bus(0x0a730000, 0x0a740000, 0x0a7ec100, log_value);
    volatile struct FgWlanHandoff *h = (void *)(uintptr_t)FG_WLAN_HANDOFF;
    h->codec_ready = codec_detector(); /* bit 0: onboard microphone */
    if (h->codec_ready && codec_rx_ports()) h->codec_ready |= 2; /* wired route */
    log_value("codec: detector initialized ", h->codec_ready);
    disarm_ap_watchdog();
}
