/* Host unit tests for Fogona UFS firmware offload (ufs_fw.c + lz4.c + BearSSL SHA-256). */
#define FG_HOST_TEST 1

#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "loader/fg_sha256.h"
#include "loader/lz4.h"
#include "loader/ufs_fw.h"

static void put16(uint8_t *p, uint16_t v)
{
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
}

static void put32(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
    p[2] = (uint8_t)(v >> 16);
    p[3] = (uint8_t)(v >> 24);
}

static void put64(uint8_t *p, uint64_t v)
{
    put32(p, (uint32_t)v);
    put32(p + 4, (uint32_t)(v >> 32));
}

static uint32_t host_crc32(const uint8_t *p, uint32_t n)
{
    uint32_t sum = ~0u;
    for (uint32_t i = 0; i < n; ++i) {
        sum ^= p[i];
        for (unsigned b = 0; b < 8u; ++b) {
            sum = (sum >> 1) ^ ((0u - (sum & 1u)) & 0xedb88320u);
        }
    }
    return ~sum;
}

static const uint8_t TEST_INACTIVE_GUID[16] = {
    0xd4, 0x6c, 0x03, 0x77, 0xd5, 0x03, 0xbb, 0x42,
    0x8e, 0xd1, 0x37, 0xe5, 0xa8, 0x8b, 0xaa, 0x34,
};
static const uint8_t TEST_ACTIVE_GUID[16] = {
    0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,
    0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x01,
};

/* Synthetic 6-LUN UFS model (each LUN up to 1024 blocks = 4 MiB in host test). */
#define TEST_LUNS 6u
#define TEST_LUN_BLOCKS 1024u
#define TEST_BLK 4096u

struct FakeUfs {
    uint8_t *luns[TEST_LUNS];
    uint32_t read_calls;
    uint32_t max_burst_blocks;
    uint64_t total_blocks_read;
    int fail_lun;
};

static int fake_ufs_read(void *vctx, uint32_t lun, uint32_t lba, uint32_t count, void *dst)
{
    struct FakeUfs *u = (struct FakeUfs *)vctx;
    if (lun >= TEST_LUNS || count == 0u || count > FG_UFS_RUN_BLOCKS) return -1;
    if ((int)lun == u->fail_lun) return -2;
    if ((uint64_t)lba + count > TEST_LUN_BLOCKS) return -3;
    u->read_calls++;
    if (count > u->max_burst_blocks) u->max_burst_blocks = count;
    u->total_blocks_read += count;
    memcpy(dst, u->luns[lun] + (size_t)lba * TEST_BLK, (size_t)count * TEST_BLK);
    return 0;
}

static void gpt_set_entry(uint8_t *table, uint32_t idx, const uint8_t guid[16],
                          uint32_t first_lba, uint32_t last_lba, uint8_t attr54,
                          const char *name)
{
    uint8_t *e = table + idx * 128u;
    memset(e, 0, 128u);
    memcpy(e, guid, 16u);
    e[16] = (uint8_t)(idx + 1u); /* unique GUID */
    put64(e + 32u, first_lba);
    put64(e + 40u, last_lba);
    e[54] = attr54;
    for (size_t i = 0; name[i] && i < 35u; ++i) {
        e[56u + 2u * i] = (uint8_t)name[i];
    }
}

static void gpt_finalize(uint8_t *lun_buf, uint32_t lun_blocks, uint32_t entry_count)
{
    uint8_t *hdr = lun_buf + TEST_BLK;
    uint8_t *table = lun_buf + 2u * TEST_BLK;
    memset(hdr, 0, TEST_BLK);
    memcpy(hdr, "EFI PART", 8u);
    put32(hdr + 8u, 0x00010000u);
    put32(hdr + 12u, 92u);
    put64(hdr + 24u, 1u);
    put64(hdr + 32u, lun_blocks - 1u);
    put64(hdr + 40u, 34u);
    put64(hdr + 48u, lun_blocks - 34u);
    put64(hdr + 72u, 2u);
    put32(hdr + 80u, entry_count);
    put32(hdr + 84u, 128u);
    uint32_t ecrc = host_crc32(table, entry_count * 128u);
    put32(hdr + 88u, ecrc);
    put32(hdr + 16u, 0u);
    uint32_t hcrc = host_crc32(hdr, 92u);
    put32(hdr + 16u, hcrc);
}

/* Minimal ext4 builder for testing extent depth=0, depth=1, multi-block runs, and holes. */
struct Ext4Builder {
    uint8_t *part;
    uint32_t part_blocks;
    uint32_t next_free_blk;
    uint32_t next_ino;
    uint32_t image_dir_pos;
    uint32_t image_dir_blk;
};

static void ext4_init(struct Ext4Builder *b, uint8_t *part, uint32_t blocks)
{
    memset(part, 0, (size_t)blocks * TEST_BLK);
    b->part = part;
    b->part_blocks = blocks;
    /* Layout: blk 0=boot/sb(@1024), blk 1=GDT, blk 2..5=inode table(128 inodes * 128B = 4 blks),
     * blk 6=root dir, blk 7=/image dir, blk 8+=data */
    b->next_free_blk = 8u;
    b->next_ino = 12u;
    b->image_dir_blk = 7u;
    b->image_dir_pos = 0u;

    uint8_t *sb = part + 1024u;
    put32(sb + 0x00u, 128u);      /* inodes_count */
    put32(sb + 0x04u, blocks);    /* blocks_count_lo */
    put32(sb + 0x14u, 0u);        /* first_data_block */
    put32(sb + 0x18u, 2u);        /* log_block_size -> 4096 */
    put32(sb + 0x20u, blocks);    /* blocks_per_group */
    put32(sb + 0x28u, 128u);      /* inodes_per_group */
    put32(sb + 0x4cu, 1u);        /* rev */
    put16(sb + 0x38u, 0xef53u);   /* magic */
    put16(sb + 0x58u, 128u);      /* inode_size */
    put32(sb + 0x60u, 0x2c2u);    /* incompat: FILETYPE|EXTENTS|64BIT|FLEX_BG */
    put16(sb + 0xfeu, 64u);       /* desc_size */

    /* Group 0 descriptor at blk 1 (offset 4096): itable at blk 2. */
    uint8_t *gd = part + TEST_BLK;
    put32(gd + 0x08u, 2u);

    /* Root inode (#2 -> index 1) -> blk 6. */
    uint8_t *root_ino = part + 2u * TEST_BLK + 1u * 128u;
    put16(root_ino + 0x00u, 0x41edu);
    put32(root_ino + 0x04u, TEST_BLK);
    put32(root_ino + 0x20u, 0x80000u);
    uint8_t *reh = root_ino + 0x28u;
    put16(reh + 0u, 0xf30au); put16(reh + 2u, 1u); put16(reh + 4u, 4u); put16(reh + 6u, 0u);
    put32(reh + 12u, 0u); put16(reh + 16u, 1u); put16(reh + 18u, 0u); put32(reh + 20u, 6u);

    uint8_t *rdir = part + 6u * TEST_BLK;
    put32(rdir + 0u, 2u); put16(rdir + 4u, 12u); rdir[6] = 1u; rdir[7] = 2u; rdir[8] = '.';
    put32(rdir + 12u, 2u); put16(rdir + 16u, 12u); rdir[18] = 2u; rdir[19] = 2u; rdir[20] = '.'; rdir[21] = '.';
    put32(rdir + 24u, 11u); put16(rdir + 28u, TEST_BLK - 24u); rdir[30] = 5u; rdir[31] = 2u;
    memcpy(rdir + 32u, "image", 5u);

    /* /image inode (#11 -> index 10) -> blk 7. */
    uint8_t *img_ino = part + 2u * TEST_BLK + 10u * 128u;
    put16(img_ino + 0x00u, 0x41edu);
    put32(img_ino + 0x04u, TEST_BLK);
    put32(img_ino + 0x20u, 0x80000u);
    uint8_t *ieh = img_ino + 0x28u;
    put16(ieh + 0u, 0xf30au); put16(ieh + 2u, 1u); put16(ieh + 4u, 4u); put16(ieh + 6u, 0u);
    put32(ieh + 12u, 0u); put16(ieh + 16u, 1u); put16(ieh + 18u, 0u); put32(ieh + 20u, 7u);

    uint8_t *idir = part + 7u * TEST_BLK;
    put32(idir + 0u, 11u); put16(idir + 4u, 12u); idir[6] = 1u; idir[7] = 2u; idir[8] = '.';
    put32(idir + 12u, 2u); put16(idir + 16u, TEST_BLK - 12u); idir[18] = 2u; idir[19] = 2u; idir[20] = '.'; idir[21] = '.';
    b->image_dir_pos = 12u;
}

static void ext4_add_dir_entry(struct Ext4Builder *b, uint32_t ino, const char *name)
{
    uint8_t *idir = b->part + b->image_dir_blk * TEST_BLK;
    uint32_t prev_pos = b->image_dir_pos;
    uint16_t prev_nlen = idir[prev_pos + 6u];
    uint16_t prev_min = (uint16_t)((8u + prev_nlen + 3u) & ~3u);
    uint16_t prev_rec = (uint16_t)(idir[prev_pos + 4u] | (idir[prev_pos + 5u] << 8));
    put16(idir + prev_pos + 4u, prev_min);

    uint32_t cur_pos = prev_pos + prev_min;
    uint16_t rem = prev_rec - prev_min;
    size_t nlen = strlen(name);
    assert(nlen < 64u && rem >= 8u + nlen);
    put32(idir + cur_pos + 0u, ino);
    put16(idir + cur_pos + 4u, rem);
    idir[cur_pos + 6u] = (uint8_t)nlen;
    idir[cur_pos + 7u] = 1u;
    memcpy(idir + cur_pos + 8u, name, nlen);
    b->image_dir_pos = cur_pos;
}

static void ext4_add_file(struct Ext4Builder *b, const char *name,
                          const uint8_t *data, uint32_t len, int use_depth1)
{
    uint32_t ino = b->next_ino++;
    assert(ino < 128u);
    ext4_add_dir_entry(b, ino, name);

    uint32_t nblks = (len + TEST_BLK - 1u) / TEST_BLK;
    if (nblks == 0u) nblks = 1u;
    uint32_t pblk = b->next_free_blk;
    assert(pblk + nblks + (use_depth1 ? 1u : 0u) <= b->part_blocks);
    if (len > 0u) memcpy(b->part + (size_t)pblk * TEST_BLK, data, len);
    b->next_free_blk += nblks;

    uint8_t *inop = b->part + 2u * TEST_BLK + (ino - 1u) * 128u;
    put16(inop + 0x00u, 0x81a4u);
    put32(inop + 0x04u, len);
    put32(inop + 0x20u, 0x80000u);
    uint8_t *eh = inop + 0x28u;

    if (!use_depth1) {
        put16(eh + 0u, 0xf30au); put16(eh + 2u, 1u); put16(eh + 4u, 4u); put16(eh + 6u, 0u);
        put32(eh + 12u, 0u);
        put16(eh + 16u, (uint16_t)nblks);
        put16(eh + 18u, 0u);
        put32(eh + 20u, pblk);
    } else {
        /* Split across two extents inside a depth=1 leaf block to exercise extent tree walk. */
        uint32_t leaf_blk = b->next_free_blk++;
        put16(eh + 0u, 0xf30au); put16(eh + 2u, 1u); put16(eh + 4u, 4u); put16(eh + 6u, 1u);
        put32(eh + 12u, 0u); put32(eh + 16u, leaf_blk); put16(eh + 20u, 0u);

        uint8_t *leaf = b->part + (size_t)leaf_blk * TEST_BLK;
        uint32_t split = nblks / 2u;
        if (split == 0u) {
            put16(leaf + 0u, 0xf30au); put16(leaf + 2u, 1u); put16(leaf + 4u, 340u); put16(leaf + 6u, 0u);
            put32(leaf + 12u, 0u); put16(leaf + 16u, (uint16_t)nblks); put16(leaf + 18u, 0u); put32(leaf + 20u, pblk);
        } else {
            put16(leaf + 0u, 0xf30au); put16(leaf + 2u, 2u); put16(leaf + 4u, 340u); put16(leaf + 6u, 0u);
            put32(leaf + 12u, 0u); put16(leaf + 16u, (uint16_t)split); put16(leaf + 18u, 0u); put32(leaf + 20u, pblk);
            put32(leaf + 24u, split); put16(leaf + 28u, (uint16_t)(nblks - split)); put16(leaf + 30u, 0u); put32(leaf + 32u, pblk + split);
        }
    }
}

/* Build valid synthetic Hexagon ELF32 mdt + b00 + b01 + PT_LOAD segments + MPSS/ADSP hash. */
struct SyntheticDsp {
    uint8_t *mdt;
    uint32_t mdt_len;
    uint8_t b00[1024];
    uint32_t b00_len;
    uint8_t *b01;
    uint32_t b01_len;
    uint8_t *seg2;
    uint32_t seg2_len;
    uint8_t *seg3;
    uint32_t seg3_len;
    uint8_t mdt_sha[32];
    uint8_t packed_sha[32];
};

static void make_synthetic_dsp(struct SyntheticDsp *d, int is_adsp, uint8_t fill_seed,
                               int large_seg2)
{
    uint32_t base = is_adsp ? FG_ADSP_BASE : FG_MODEM_BASE;
    d->mdt_len = is_adsp ? FG_ADSP_MDT_SIZE : FG_MODEM_MDT_SIZE;
    d->mdt = (uint8_t *)calloc(1, d->mdt_len);
    d->b00_len = 1024u;
    d->b01_len = d->mdt_len - d->b00_len;
    d->seg2_len = large_seg2 ? (70u * TEST_BLK + 123u) : 12345u; /* > 64 blocks + unaligned tail */
    d->seg3_len = 3077u;
    d->seg2 = (uint8_t *)malloc(d->seg2_len);
    d->seg3 = (uint8_t *)malloc(d->seg3_len);
    for (uint32_t i = 0; i < d->seg2_len; ++i) d->seg2[i] = (uint8_t)(fill_seed + (i * 13u));
    for (uint32_t i = 0; i < d->seg3_len; ++i) d->seg3[i] = (uint8_t)(fill_seed ^ (i * 7u));

    /* ELF header + 4 program headers (b00, b01, seg2@base+0x20000 out-of-order, seg3@base) */
    uint8_t *m = d->mdt;
    m[0] = 0x7fu; m[1] = 'E'; m[2] = 'L'; m[3] = 'F'; m[4] = 1u; m[5] = 1u; m[6] = 1u;
    put16(m + 18u, 164u);
    put32(m + 28u, 52u);
    put16(m + 42u, 32u);
    put16(m + 44u, 4u);

    /* PH[0]: PT_NULL */
    put32(m + 52u, 0u); put32(m + 52u + 16u, d->b00_len);
    /* PH[1]: PT_NULL QCOM hash */
    put32(m + 84u, 0u); put32(m + 84u + 16u, d->b01_len); put32(m + 84u + 24u, 0x02200000u);
    /* PH[2]: higher PA segment (tests sorting!) */
    put32(m + 116u, 1u);
    put32(m + 116u + 12u, base + 0x200000u);
    put32(m + 116u + 16u, d->seg2_len);
    put32(m + 116u + 20u, d->seg2_len + 0x1000u);
    put32(m + 116u + 24u, (1u << 27) | 5u);
    /* PH[3]: lowest PA == base */
    put32(m + 148u, 1u);
    put32(m + 148u + 12u, base);
    put32(m + 148u + 16u, d->seg3_len);
    put32(m + 148u + 20u, 0x10000u);
    put32(m + 148u + 24u, (1u << 27) | 6u);

    for (uint32_t i = 256u; i < d->mdt_len; ++i) m[i] = (uint8_t)(fill_seed + i);
    memcpy(d->b00, m, d->b00_len);
    d->b01 = m + d->b00_len;

    fg_sha256_bytes(m, d->mdt_len, d->mdt_sha);

    struct FgDspLayout layout;
    assert(fg_dsp_parse_mdt(m, d->mdt_len, is_adsp, &layout) == 0);
    assert(layout.num_segs == 2u);
    assert(layout.segs[0].paddr == base);
    assert(layout.segs[1].paddr == base + 0x200000u);

    uint8_t bh[128];
    uint32_t bh_len = fg_dsp_encode_bundle_header(&layout, bh, sizeof(bh));
    assert(bh_len == 48u);
    fg_sha256_ctx ctx;
    fg_sha256_init(&ctx);
    fg_sha256_update(&ctx, bh, bh_len);
    fg_sha256_update(&ctx, m, d->mdt_len);
    fg_sha256_update(&ctx, d->seg3, d->seg3_len); /* sorted PA order: seg3 first, seg2 second */
    fg_sha256_update(&ctx, d->seg2, d->seg2_len);
    fg_sha256_final(&ctx, d->packed_sha);
}

static void make_synthetic_wlanmdsp(uint8_t **out_buf, uint32_t *out_len,
                                    uint8_t out_sha[32], uint8_t seed)
{
    uint32_t len = 128u * 1024u + 516u; /* > 1 UFS extent chunk + unaligned tail */
    uint8_t *w = (uint8_t *)calloc(1, len);
    w[0] = 0x7fu; w[1] = 'E'; w[2] = 'L'; w[3] = 'F'; w[4] = 1u; w[5] = 1u; w[6] = 1u;
    put16(w + 18u, 164u);
    put32(w + 28u, 52u);
    put16(w + 42u, 32u);
    put16(w + 44u, 3u);
    /* PT[1]: MBN hash-table segment flags 0x02200000 */
    put32(w + 84u, 0u);
    put32(w + 84u + 4u, 0x1000u);
    put32(w + 84u + 16u, 0x200u);
    put32(w + 84u + 24u, 0x02200000u);
    /* PT[2]: PT_LOAD */
    put32(w + 116u, 1u);
    put32(w + 116u + 4u, 0x2000u);
    put32(w + 116u + 16u, len - 0x2000u);
    put32(w + 116u + 24u, 5u);
    for (uint32_t i = 0x2000u; i < len; ++i) w[i] = (uint8_t)(seed + i * 3u);
    *out_buf = w;
    *out_len = len;
    fg_sha256_bytes(w, len, out_sha);
}

static void populate_modem_ext4(uint8_t *part, uint32_t blocks,
                                const struct SyntheticDsp *modem,
                                const struct SyntheticDsp *adsp,
                                const uint8_t *wlan, uint32_t wlan_len,
                                int depth1_for_big)
{
    struct Ext4Builder eb;
    ext4_init(&eb, part, blocks);
    ext4_add_file(&eb, "wlanmdsp.mbn", wlan, wlan_len, depth1_for_big);
    ext4_add_file(&eb, "modem.mdt", modem->mdt, modem->mdt_len, 0);
    ext4_add_file(&eb, "modem.b00", modem->b00, modem->b00_len, 0);
    ext4_add_file(&eb, "modem.b01", modem->b01, modem->b01_len, 0);
    ext4_add_file(&eb, "modem.b02", modem->seg2, modem->seg2_len, depth1_for_big);
    ext4_add_file(&eb, "modem.b03", modem->seg3, modem->seg3_len, 0);
    ext4_add_file(&eb, "adsp.mdt", adsp->mdt, adsp->mdt_len, 0);
    ext4_add_file(&eb, "adsp.b00", adsp->b00, adsp->b00_len, 0);
    ext4_add_file(&eb, "adsp.b01", adsp->b01, adsp->b01_len, 0);
    ext4_add_file(&eb, "adsp.b02", adsp->seg2, adsp->seg2_len, 0);
    ext4_add_file(&eb, "adsp.b03", adsp->seg3, adsp->seg3_len, 0);
}

struct ManifestItem {
    const char *label;
    const struct SyntheticDsp *m;
    const struct SyntheticDsp *a;
    const uint8_t *wsha;
    uint32_t wlen;
};

static uint8_t *build_manifest_blob(const struct ManifestItem *items, uint32_t count,
                                    uint32_t flags, uint32_t *out_len)
{
    uint32_t len = 16u + count * 184u;
    uint8_t *b = (uint8_t *)calloc(1, len);
    put32(b + 0u, FG_FW_MANIFEST_MAGIC);
    put32(b + 4u, FG_FW_MANIFEST_VERSION);
    put32(b + 8u, count);
    put32(b + 12u, flags);
    for (uint32_t i = 0; i < count; ++i) {
        uint8_t *e = b + 16u + i * 184u;
        memcpy(e, items[i].label, strlen(items[i].label));
        memcpy(e + 16u, items[i].m->mdt_sha, 32u);
        memcpy(e + 48u, items[i].m->packed_sha, 32u);
        memcpy(e + 80u, items[i].a->mdt_sha, 32u);
        memcpy(e + 112u, items[i].a->packed_sha, 32u);
        memcpy(e + 144u, items[i].wsha, 32u);
        put32(e + 176u, items[i].wlen);
    }
    *out_len = len;
    return b;
}

struct PasTrace {
    int calls;
    uint32_t periphs[16];
    uint32_t bases[16];
    uint32_t spans[16];
    uint8_t mdt0_bytes[16][32];
    int fail_periph;
};

static int test_pas_prepare(void *vctx, uint32_t periph, const uint8_t *mdt,
                            uint32_t mdt_size, uint32_t base, uint32_t span)
{
    struct PasTrace *t = (struct PasTrace *)vctx;
    assert(mdt && mdt_size >= 32u);
    if (t->fail_periph == (int)periph) return -1;
    assert(t->calls < 16);
    t->periphs[t->calls] = periph;
    t->bases[t->calls] = base;
    t->spans[t->calls] = span;
    memcpy(t->mdt0_bytes[t->calls], mdt, 32u);
    t->calls++;
    return 0;
}

static uint32_t g_log_allow_wl_sz;
static uint64_t g_log_wlan_sha;
static uint64_t g_log_modem_sha;
static int g_log_hash_seen;

static void test_fw_log(const char *tag, unsigned long value)
{
    if (strcmp(tag, "ufs_fw: allow wl_sz ") == 0) g_log_allow_wl_sz = (uint32_t)value;
    else if (strcmp(tag, "ufs_fw: hash wl_sz  ") == 0) g_log_hash_seen = 1;
    else if (strcmp(tag, "ufs_fw: wlan_sha  ") == 0) g_log_wlan_sha = (uint64_t)value;
    else if (strcmp(tag, "ufs_fw: modem_sha ") == 0) g_log_modem_sha = (uint64_t)value;
}

static void test_lz4_decoder(void)
{
    /* Compressed block: literal "ABCDE" (5) + match (offset=4, len=6 -> "BCDEBC") + trailing lit "XYZ" (3). */
    const uint8_t block[] = {
        (5u << 4) | 2u, 'A', 'B', 'C', 'D', 'E', 4u, 0u,
        (3u << 4) | 0u, 'X', 'Y', 'Z'
    };
    uint8_t dst[64];
    size_t out_len = 0;
    assert(fg_lz4_decompress_block(block, sizeof(block), dst, sizeof(dst), &out_len) == 0);
    assert(out_len == 14u);
    assert(memcmp(dst, "ABCDEBCDEBCXYZ", 14u) == 0);

    /* Overlapping RLE match: literal "R" + offset=1, match_len=4+16 (ext=1). */
    const uint8_t rle[] = {(1u << 4) | 15u, 'R', 1u, 0u, 1u};
    assert(fg_lz4_decompress_block(rle, sizeof(rle), dst, sizeof(dst), &out_len) == 0);
    assert(out_len == 21u);
    for (size_t i = 0; i < 21u; ++i) assert(dst[i] == 'R');

    /* Tampered/corrupt inputs rejected cleanly. */
    const uint8_t bad_off0[] = {(1u << 4) | 0u, 'A', 0u, 0u};
    assert(fg_lz4_decompress_block(bad_off0, sizeof(bad_off0), dst, sizeof(dst), &out_len) < 0);
    const uint8_t bad_oob[] = {(1u << 4) | 0u, 'A', 5u, 0u};
    assert(fg_lz4_decompress_block(bad_oob, sizeof(bad_oob), dst, sizeof(dst), &out_len) < 0);
    assert(fg_lz4_decompress_block(rle, sizeof(rle), dst, 10u, &out_len) < 0);

    /* FGZ4 stream with 1 compressed chunk + 1 uncompressed raw chunk. */
    uint8_t stream[128];
    uint32_t pos = 0;
    put32(stream + 0u, FG_LZ4_MAGIC);
    put32(stream + 4u, 21u + 5u);
    put32(stream + 8u, 21u);
    put32(stream + 12u, 0u);
    pos = 16u;
    put32(stream + pos, sizeof(rle)); pos += 4u;
    memcpy(stream + pos, rle, sizeof(rle)); pos += sizeof(rle);
    put32(stream + pos, 5u); pos += 4u;
    memcpy(stream + pos, "HELLO", 5u); pos += 5u;

    assert(fg_lz4_stream_size(stream, pos) == 26u);
    assert(fg_lz4_decompress_stream(stream, pos, dst, sizeof(dst), &out_len) == 0);
    assert(out_len == 26u);
    assert(memcmp(dst + 21u, "HELLO", 5u) == 0);

    /* Trailing byte must fail. */
    stream[pos] = 0u;
    assert(fg_lz4_decompress_stream(stream, pos + 1u, dst, sizeof(dst), &out_len) < 0);
}

static void test_mdt_validation(void)
{
    struct SyntheticDsp m;
    make_synthetic_dsp(&m, 0, 0x11u, 0);

    /* Corrupt non-relocatable flag -> fail. */
    uint8_t bad[FG_MODEM_MDT_SIZE];
    memcpy(bad, m.mdt, m.mdt_len);
    put32(bad + 116u + 24u, 5u);
    struct FgDspLayout layout;
    assert(fg_dsp_parse_mdt(bad, m.mdt_len, 0, &layout) < 0);

    /* Overlap two segments -> fail. */
    memcpy(bad, m.mdt, m.mdt_len);
    put32(bad + 116u + 12u, FG_MODEM_BASE + 0x1000u);
    assert(fg_dsp_parse_mdt(bad, m.mdt_len, 0, &layout) < 0);

    /* Segment out of upper bound -> fail. */
    memcpy(bad, m.mdt, m.mdt_len);
    put32(bad + 116u + 12u, FG_MODEM_END - 0x100u);
    assert(fg_dsp_parse_mdt(bad, m.mdt_len, 0, &layout) < 0);

    /* Wrong first address -> fail. */
    memcpy(bad, m.mdt, m.mdt_len);
    put32(bad + 148u + 12u, FG_MODEM_BASE + 0x1000u);
    assert(fg_dsp_parse_mdt(bad, m.mdt_len, 0, &layout) < 0);

    free(m.mdt); free(m.seg2); free(m.seg3);
}

int main(void)
{
    test_lz4_decoder();
    test_mdt_validation();

    struct SyntheticDsp m14, a14, m21, a21;
    make_synthetic_dsp(&m14, 0, 0x10u, 1);
    make_synthetic_dsp(&a14, 1, 0x20u, 0);
    make_synthetic_dsp(&m21, 0, 0x30u, 1);
    make_synthetic_dsp(&a21, 1, 0x40u, 0);

    uint8_t *w14 = NULL, *w21 = NULL;
    uint32_t w14_len = 0, w21_len = 0;
    uint8_t w14_sha[32], w21_sha[32];
    make_synthetic_wlanmdsp(&w14, &w14_len, w14_sha, 0x55u);
    make_synthetic_wlanmdsp(&w21, &w21_len, w21_sha, 0x99u);

    const struct ManifestItem items[2] = {
        {"retus-14", &m14, &a14, w14_sha, w14_len},
        {"retus-21", &m21, &a21, w21_sha, w21_len},
    };
    uint32_t man_len = 0;
    uint8_t *man = build_manifest_blob(items, 2u, 0u, &man_len);

    struct FakeUfs ufs = {.fail_lun = -1};
    for (uint32_t l = 0; l < TEST_LUNS; ++l) {
        ufs.luns[l] = (uint8_t *)calloc(TEST_LUN_BLOCKS, TEST_BLK);
    }

    const uint32_t MODEM_PART_FIRST = 40u;
    const uint32_t MODEM_PART_BLKS = 400u;

    /* Populate LUN 3 (slot A = -14) and LUN 5 (slot B = -21). */
    gpt_set_entry(ufs.luns[3] + 2u * TEST_BLK, 0u, TEST_ACTIVE_GUID,
                  MODEM_PART_FIRST, MODEM_PART_FIRST + MODEM_PART_BLKS - 1u, 0u, "modem_a");
    gpt_set_entry(ufs.luns[3] + 2u * TEST_BLK, 1u, TEST_ACTIVE_GUID,
                  500u, 531u, 0x7fu, "boot_a");
    gpt_finalize(ufs.luns[3], TEST_LUN_BLOCKS, 2u);
    populate_modem_ext4(ufs.luns[3] + MODEM_PART_FIRST * TEST_BLK, MODEM_PART_BLKS,
                        &m14, &a14, w14, w14_len, 1);

    gpt_set_entry(ufs.luns[5] + 2u * TEST_BLK, 0u, TEST_INACTIVE_GUID,
                  MODEM_PART_FIRST, MODEM_PART_FIRST + MODEM_PART_BLKS - 1u, 0u, "modem_b");
    gpt_set_entry(ufs.luns[5] + 2u * TEST_BLK, 1u, TEST_INACTIVE_GUID,
                  500u, 531u, 0x3au, "boot_b");
    gpt_finalize(ufs.luns[5], TEST_LUN_BLOCKS, 2u);
    populate_modem_ext4(ufs.luns[5] + MODEM_PART_FIRST * TEST_BLK, MODEM_PART_BLKS,
                        &m21, &a21, w21, w21_len, 1);

    uint8_t *run_buf = (uint8_t *)malloc(FG_UFS_RUN_BLOCKS * TEST_BLK);
    uint8_t ext4_scratch[8192];
    uint8_t gpt_buf[20480];
    uint8_t *wlan_dst = (uint8_t *)calloc(1, 512u * 1024u);
    uint8_t *modem_dst = (uint8_t *)calloc(1, 4u * 1024u * 1024u);
    uint8_t *adsp_dst = (uint8_t *)calloc(1, 4u * 1024u * 1024u);
    uint8_t *stage_buf = (uint8_t *)calloc(1, 8u * 1024u * 1024u);

    struct FgUfsFwIo io = {fake_ufs_read, NULL, &ufs, run_buf, ext4_scratch, gpt_buf};
    struct PasTrace pas = {.fail_periph = -1};
    struct FgUfsFwRequest req = {
        .manifest = man, .manifest_bytes = man_len,
        .wlanmdsp_dst = wlan_dst, .wlanmdsp_cap = 512u * 1024u,
        .modem_dst = modem_dst, .modem_cap = 4u * 1024u * 1024u,
        .adsp_dst = adsp_dst, .adsp_cap = 4u * 1024u * 1024u,
        .stage_buf = stage_buf, .stage_cap = 8u * 1024u * 1024u,
        .pas_prepare = test_pas_prepare, .pas_ctx = &pas,
        .log = test_fw_log,
        .want_modem = 1, .want_adsp = 1, .want_wlanmdsp = 1,
    };
    struct FgUfsFwResult res;

    /* Case A: Active slot A (-14), multi-block extent > 64 blocks + depth=1 extent tree. */
    assert(fg_ufs_load_firmware(&io, &req, &res) == FG_UFS_FW_OK);
    assert(res.loaded_lun == 3u && res.matched_entry == 0 && res.used_fallback_slot == 0);
    assert(res.wlanmdsp_size == w14_len);
    assert(memcmp(wlan_dst, w14, w14_len) == 0);
    assert(memcmp(modem_dst, m14.seg3, m14.seg3_len) == 0);
    assert(memcmp(modem_dst + 0x200000u, m14.seg2, m14.seg2_len) == 0);
    assert(memcmp(adsp_dst, a14.seg3, a14.seg3_len) == 0);
    assert(memcmp(adsp_dst + 0x200000u, a14.seg2, a14.seg2_len) == 0);
    assert(pas.calls == 2 && pas.periphs[0] == FG_MODEM_PERIPH && pas.periphs[1] == FG_ADSP_PERIPH);
    assert(ufs.max_burst_blocks > 1u);

    /* Case B: Switch active slot to B (-21 via GPT active Type GUID + attr 0x04). */
    gpt_set_entry(ufs.luns[3] + 2u * TEST_BLK, 1u, TEST_INACTIVE_GUID, 500u, 531u, 0x3au, "boot_a");
    gpt_finalize(ufs.luns[3], TEST_LUN_BLOCKS, 2u);
    gpt_set_entry(ufs.luns[5] + 2u * TEST_BLK, 0u, TEST_ACTIVE_GUID,
                  MODEM_PART_FIRST, MODEM_PART_FIRST + MODEM_PART_BLKS - 1u, 0u, "modem_b");
    gpt_set_entry(ufs.luns[5] + 2u * TEST_BLK, 1u, TEST_ACTIVE_GUID, 500u, 531u, 0x37u, "boot_b");
    gpt_finalize(ufs.luns[5], TEST_LUN_BLOCKS, 2u);
    pas.calls = 0;
    assert(fg_ufs_load_firmware(&io, &req, &res) == FG_UFS_FW_OK);
    assert(res.loaded_lun == 5u && res.matched_entry == 1 && res.used_fallback_slot == 0);
    assert(memcmp(wlan_dst, w21, w21_len) == 0);
    assert(memcmp(modem_dst + 0x200000u, m21.seg2, m21.seg2_len) == 0);

    /* Case C: Tamper wlanmdsp on active slot B -> fast reject on B & clean fallback to slot A (-14)! */
    ufs.luns[5][(MODEM_PART_FIRST + 8u) * TEST_BLK + 0x2005u] ^= 0xffu;
    pas.calls = 0;
    assert(fg_ufs_load_firmware(&io, &req, &res) == FG_UFS_FW_OK);
    assert(res.loaded_lun == 3u && res.matched_entry == 0 && res.used_fallback_slot == 1);
    assert(pas.calls == 2); /* slot B was rejected BEFORE calling PAS */
    assert(memcmp(wlan_dst, w14, w14_len) == 0);

    /* Case D: Lockstep check — cross-mix -21 modem.mdt into -14 slot A -> reject both slots, zero all buffers! */
    populate_modem_ext4(ufs.luns[3] + MODEM_PART_FIRST * TEST_BLK, MODEM_PART_BLKS,
                        &m21, &a14, w14, w14_len, 1);
    pas.calls = 0;
    g_log_allow_wl_sz = 0u;
    g_log_wlan_sha = 0ull;
    assert(fg_ufs_load_firmware(&io, &req, &res) == FG_UFS_FW_ERR_ALLOWLIST);
    assert(pas.calls == 0);
    assert(g_log_allow_wl_sz == w14_len && g_log_wlan_sha != 0ull);
    for (uint32_t i = 0; i < w14_len; ++i) assert(wlan_dst[i] == 0u);

    /* Case E: Mid-stream modem.b02 payload tamper -> fail closed HASH_MISMATCH BEFORE PAS or writing MODEM/ADSP, wiping stage + wlan! */
    populate_modem_ext4(ufs.luns[3] + MODEM_PART_FIRST * TEST_BLK, MODEM_PART_BLKS,
                        &m14, &a14, w14, w14_len, 0);
    /* Flip 1 byte in ext4 data blocks of LUN 3 after wlan + mdts (find matching byte from m14.seg2). */
    int flipped = 0;
    for (uint32_t blk = MODEM_PART_FIRST + 8u; blk < MODEM_PART_FIRST + MODEM_PART_BLKS - 20u; ++blk) {
        uint8_t *p = ufs.luns[3] + blk * TEST_BLK;
        if (memcmp(p, m14.seg2, 256u) == 0) {
            p[123] ^= 0x01u;
            flipped = 1;
            break;
        }
    }
    assert(flipped == 1);
    memset(modem_dst, 0x5a, 4u * 1024u * 1024u);
    ufs.fail_lun = 5;
    pas.calls = 0;
    g_log_hash_seen = 0;
    g_log_modem_sha = 0ull;
    assert(fg_ufs_load_firmware(&io, &req, &res) == FG_UFS_FW_ERR_HASH_MISMATCH);
    assert(pas.calls == 0); /* NEVER call PAS on failed FGFW1 digest */
    assert(g_log_hash_seen == 1 && g_log_modem_sha != 0ull);
    for (uint32_t i = 0; i < w14_len; ++i) assert(wlan_dst[i] == 0u);
    for (uint32_t i = 0; i < m14.seg2_len; ++i) assert(modem_dst[0x200000u + i] == 0x5au);
    for (uint32_t i = 0; i < 8u * 1024u * 1024u; ++i) assert(stage_buf[i] == 0u);

    /* Case F: Unknown build fails strict mode (count=0 without flag -> ERR_MANIFEST), succeeds with ALLOW_ANY_SIGNED! */
    ufs.fail_lun = -1;
    populate_modem_ext4(ufs.luns[3] + MODEM_PART_FIRST * TEST_BLK, MODEM_PART_BLKS,
                        &m14, &a14, w14, w14_len, 0);
    uint8_t *bad_empty_man = build_manifest_blob(items, 0u, 0u, &man_len);
    req.manifest = bad_empty_man; req.manifest_bytes = man_len;
    pas.calls = 0;
    assert(fg_ufs_load_firmware(&io, &req, &res) == FG_UFS_FW_ERR_MANIFEST);
    free(bad_empty_man);

    uint8_t *any_man = build_manifest_blob(items, 0u, FG_FW_FLAG_ALLOW_ANY_SIGNED, &man_len);
    req.manifest = any_man; req.manifest_bytes = man_len;
    pas.calls = 0;
    assert(fg_ufs_load_firmware(&io, &req, &res) == FG_UFS_FW_OK);
    assert(res.matched_entry == -1);
    free(any_man);

    /* Case G: Corrupt LUN 5 GPT header CRC -> ignores LUN 5 cleanly and uses LUN 3! */
    req.manifest = man; req.manifest_bytes = 16u + 2u * 184u;
    ufs.luns[5][TEST_BLK + 64u] ^= 0xffu;
    pas.calls = 0;
    assert(fg_ufs_load_firmware(&io, &req, &res) == FG_UFS_FW_OK);
    assert(res.loaded_lun == 3u && res.matched_entry == 0);

    /* Case H: Sparse unwritten extent (`ee_len > 32768`) + gap between extents produces exact zeroes. */
    struct SyntheticDsp ms;
    make_synthetic_dsp(&ms, 0, 0x77u, 0);
    memset(ms.seg2 + TEST_BLK, 0, TEST_BLK); /* middle block is sparse/unwritten zeroes */
    struct FgDspLayout ms_lay;
    assert(fg_dsp_parse_mdt(ms.mdt, ms.mdt_len, 0, &ms_lay) == 0);
    uint8_t ms_bh[128];
    uint32_t ms_bh_len = fg_dsp_encode_bundle_header(&ms_lay, ms_bh, sizeof(ms_bh));
    fg_sha256_ctx ms_ctx;
    fg_sha256_init(&ms_ctx);
    fg_sha256_update(&ms_ctx, ms_bh, ms_bh_len);
    fg_sha256_update(&ms_ctx, ms.mdt, ms.mdt_len);
    fg_sha256_update(&ms_ctx, ms.seg3, ms.seg3_len);
    fg_sha256_update(&ms_ctx, ms.seg2, ms.seg2_len);
    fg_sha256_final(&ms_ctx, ms.packed_sha);

    struct Ext4Builder eb;
    uint8_t *part3 = ufs.luns[3] + MODEM_PART_FIRST * TEST_BLK;
    ext4_init(&eb, part3, MODEM_PART_BLKS);
    ext4_add_file(&eb, "wlanmdsp.mbn", w14, w14_len, 0);
    ext4_add_file(&eb, "modem.mdt", ms.mdt, ms.mdt_len, 0);
    ext4_add_file(&eb, "modem.b00", ms.b00, ms.b00_len, 0);
    ext4_add_file(&eb, "modem.b01", ms.b01, ms.b01_len, 0);
    ext4_add_file(&eb, "modem.b03", ms.seg3, ms.seg3_len, 0);
    ext4_add_file(&eb, "adsp.mdt", a14.mdt, a14.mdt_len, 0);
    ext4_add_file(&eb, "adsp.b00", a14.b00, a14.b00_len, 0);
    ext4_add_file(&eb, "adsp.b01", a14.b01, a14.b01_len, 0);
    ext4_add_file(&eb, "adsp.b02", a14.seg2, a14.seg2_len, 0);
    ext4_add_file(&eb, "adsp.b03", a14.seg3, a14.seg3_len, 0);
    /* Custom modem.b02 inode with 3 extents: lbn0(real), lbn1(unwritten 0x8001), lbn2..end(real). */
    {
        uint32_t ino = eb.next_ino++;
        ext4_add_dir_entry(&eb, ino, "modem.b02");
        uint32_t pb0 = eb.next_free_blk++;
        uint32_t rem_len = ms.seg2_len - 2u * TEST_BLK;
        uint32_t rem_blks = (rem_len + TEST_BLK - 1u) / TEST_BLK;
        uint32_t pb2 = eb.next_free_blk;
        eb.next_free_blk += rem_blks;
        memcpy(part3 + pb0 * TEST_BLK, ms.seg2, TEST_BLK);
        memcpy(part3 + pb2 * TEST_BLK, ms.seg2 + 2u * TEST_BLK, rem_len);
        uint8_t *inop = part3 + 2u * TEST_BLK + (ino - 1u) * 128u;
        put16(inop + 0x00u, 0x81a4u); put32(inop + 0x04u, ms.seg2_len); put32(inop + 0x20u, 0x80000u);
        uint8_t *eh = inop + 0x28u;
        put16(eh + 0u, 0xf30au); put16(eh + 2u, 3u); put16(eh + 4u, 4u); put16(eh + 6u, 0u);
        put32(eh + 12u, 0u); put16(eh + 16u, 1u); put16(eh + 18u, 0u); put32(eh + 20u, pb0);
        put32(eh + 24u, 1u); put16(eh + 28u, 0x8001u); put16(eh + 30u, 0u); put32(eh + 32u, 0u);
        put32(eh + 36u, 2u); put16(eh + 40u, (uint16_t)rem_blks); put16(eh + 42u, 0u); put32(eh + 44u, pb2);
    }
    const struct ManifestItem sparse_item = {"sparse", &ms, &a14, w14_sha, w14_len};
    uint8_t *sparse_man = build_manifest_blob(&sparse_item, 1u, 0u, &man_len);
    req.manifest = sparse_man; req.manifest_bytes = man_len;
    pas.calls = 0;
    assert(fg_ufs_load_firmware(&io, &req, &res) == FG_UFS_FW_OK);
    assert(memcmp(modem_dst + 0x200000u, ms.seg2, ms.seg2_len) == 0);
    free(sparse_man); free(ms.mdt); free(ms.seg2); free(ms.seg3);

    /* Case I: Active slot B (-21) has valid headers but corrupted modem.b02 (FGFW1 mismatch);
     * verify pas_prepare is NEVER called for B and IS called ONLY for fallback slot A (-14),
     * both with staging buffer (1-pass) and without staging buffer (2-pass). */
    gpt_set_entry(ufs.luns[5] + 2u * TEST_BLK, 0u, TEST_ACTIVE_GUID,
                  MODEM_PART_FIRST, MODEM_PART_FIRST + MODEM_PART_BLKS - 1u, 0u, "modem_b");
    gpt_set_entry(ufs.luns[5] + 2u * TEST_BLK, 1u, TEST_ACTIVE_GUID, 500u, 531u, 0x37u, "boot_b");
    gpt_finalize(ufs.luns[5], TEST_LUN_BLOCKS, 2u);
    populate_modem_ext4(ufs.luns[3] + MODEM_PART_FIRST * TEST_BLK, MODEM_PART_BLKS,
                        &m14, &a14, w14, w14_len, 0);
    populate_modem_ext4(ufs.luns[5] + MODEM_PART_FIRST * TEST_BLK, MODEM_PART_BLKS,
                        &m21, &a21, w21, w21_len, 1);
    int b_flipped = 0;
    for (uint32_t blk = MODEM_PART_FIRST + 8u; blk < MODEM_PART_FIRST + MODEM_PART_BLKS - 20u; ++blk) {
        uint8_t *p = ufs.luns[5] + blk * TEST_BLK;
        if (memcmp(p, m21.seg2, 256u) == 0) {
            p[77] ^= 0x80u;
            b_flipped = 1;
            break;
        }
    }
    assert(b_flipped == 1);
    req.manifest = man; req.manifest_bytes = 16u + 2u * 184u;

    /* I.1: Staged APPS_PA path */
    pas.calls = 0;
    assert(fg_ufs_load_firmware(&io, &req, &res) == FG_UFS_FW_OK);
    assert(res.loaded_lun == 3u && res.matched_entry == 0 && res.used_fallback_slot == 1);
    assert(pas.calls == 2 && pas.periphs[0] == FG_MODEM_PERIPH && pas.periphs[1] == FG_ADSP_PERIPH);
    assert(memcmp(pas.mdt0_bytes[0], m14.mdt, 32u) == 0);
    assert(memcmp(pas.mdt0_bytes[1], a14.mdt, 32u) == 0);
    assert(memcmp(modem_dst + 0x200000u, m14.seg2, m14.seg2_len) == 0);
    for (uint32_t i = 0; i < 8u * 1024u * 1024u; ++i) assert(stage_buf[i] == 0u);

    /* I.2: Unstaged fallback (!stage_buf) still runs full SHA-256 before PAS */
    req.stage_buf = NULL; req.stage_cap = 0u;
    pas.calls = 0;
    assert(fg_ufs_load_firmware(&io, &req, &res) == FG_UFS_FW_OK);
    assert(res.loaded_lun == 3u && res.used_fallback_slot == 1);
    assert(pas.calls == 2 && pas.periphs[0] == FG_MODEM_PERIPH && pas.periphs[1] == FG_ADSP_PERIPH);
    assert(memcmp(pas.mdt0_bytes[0], m14.mdt, 32u) == 0);

    /* The trial word: only this image, in the one active slot, not marked yet. */
    {
        uint8_t stamp[40] = "FGIMAGE1", other[40] = "FGIMAGE1";
        memset(stamp + 8, 0x5b, 32u);
        memset(other + 8, 0xa5, 32u);
        memcpy(ufs.luns[5] + 501u * TEST_BLK + 64u, stamp, 40u);
        memcpy(ufs.luns[3] + 501u * TEST_BLK + 64u, other, 40u);
        const struct { const uint8_t *stamp; uint8_t a, b; int trial; } cases[] = {
            {stamp, 0x7au, 0x37u, 1}, /* as Storage leaves an update */
            {stamp, 0x7au, 0x07u, 1}, /* the last try spent by this start */
            {stamp, 0x7au, 0x77u, 0}, /* marked */
            {other, 0x7au, 0x37u, 0}, /* fastboot boot, or the other slot's image */
            {NULL, 0x7au, 0x37u, 0},
            {stamp, 0x7fu, 0x37u, 0}, /* two active slots */
            {stamp, 0x7au, 0xb7u, 0}, /* unbootable */
            {other, 0x37u, 0x7au, 1}, /* the same with A on trial */
        };
        for (unsigned i = 0; i < sizeof(cases) / sizeof(*cases); ++i) {
            gpt_set_entry(ufs.luns[3] + 2u * TEST_BLK, 1u, TEST_ACTIVE_GUID, 500u, 531u, cases[i].a, "boot_a");
            gpt_finalize(ufs.luns[3], TEST_LUN_BLOCKS, 2u);
            gpt_set_entry(ufs.luns[5] + 2u * TEST_BLK, 1u, TEST_ACTIVE_GUID, 500u, 531u, cases[i].b, "boot_b");
            gpt_finalize(ufs.luns[5], TEST_LUN_BLOCKS, 2u);
            req.image_stamp = cases[i].stamp;
            pas.calls = 0;
            assert(fg_ufs_load_firmware(&io, &req, &res) == FG_UFS_FW_OK);
            assert(res.slot_trial == cases[i].trial);
        }
        /* Known also when the modem's firmware is refused; not when the slot's LUN cannot be read. */
        gpt_set_entry(ufs.luns[3] + 2u * TEST_BLK, 1u, TEST_INACTIVE_GUID, 500u, 531u, 0x7au, "boot_a");
        gpt_finalize(ufs.luns[3], TEST_LUN_BLOCKS, 2u);
        gpt_set_entry(ufs.luns[5] + 2u * TEST_BLK, 1u, TEST_ACTIVE_GUID, 500u, 531u, 0x37u, "boot_b");
        gpt_finalize(ufs.luns[5], TEST_LUN_BLOCKS, 2u);
        req.image_stamp = stamp;
        req.wlanmdsp_cap = 1u;
        pas.calls = 0;
        assert(fg_ufs_load_firmware(&io, &req, &res) != FG_UFS_FW_OK && res.slot_trial == 1);
        req.wlanmdsp_cap = 512u * 1024u;
        ufs.fail_lun = 5;
        assert(fg_ufs_load_firmware(&io, &req, &res) == FG_UFS_FW_OK && res.slot_trial == 0);
        ufs.fail_lun = -1;
        req.image_stamp = NULL;
    }

    /* Case J: Once pas_prepare IS entered and fails on ADSP, do NOT re-enter PAS on another slot. */
    populate_modem_ext4(ufs.luns[5] + MODEM_PART_FIRST * TEST_BLK, MODEM_PART_BLKS,
                        &m21, &a21, w21, w21_len, 1);
    req.stage_buf = stage_buf; req.stage_cap = 8u * 1024u * 1024u;
    pas.calls = 0;
    pas.fail_periph = FG_ADSP_PERIPH;
    assert(fg_ufs_load_firmware(&io, &req, &res) == FG_UFS_FW_ERR_PAS_PREPARE);
    assert(res.slots_tried == 1u && pas.calls == 1);

    /* Case K: Verify fg_ufs_build_mmu_pt() leaves HYP, SMEM, fb32, <0x4ab00000, etc. UNMAPPED! */
    {
        static struct FgPtPool test_pt __attribute__((aligned(4096)));
        struct FgPtPool *pt = &test_pt;
        struct FgUfsFwRequest hw_req = {
            .wlanmdsp_dst = (uint8_t *)(uintptr_t)0xc7010000ull, .wlanmdsp_cap = 0x7f0000u,
            .stage_buf = (uint8_t *)(uintptr_t)0xd0000000ull, .stage_cap = 0x06000000u,
            .want_modem = 1, .want_adsp = 1, .want_wlanmdsp = 1,
        };
        assert(fg_ufs_build_mmu_pt(pt, 0x40000000ull, 0x40275000ull, 1, &hw_req) == 0);
        assert(pt->l2_used <= FG_PT_MAX_L2 && pt->l3_used <= FG_PT_MAX_L3);
        uint64_t pte = 0;
        #define WALK_PA(addr, out_pte) do { \
            uint64_t _a = (uint64_t)(addr); \
            uint64_t _l1 = pt->l1[_a >> 30]; \
            if ((_l1 & 3ull) == FG_PTE_BLOCK) { (out_pte) = _l1; } \
            else if ((_l1 & 3ull) == FG_PTE_TABLE) { \
                const uint64_t *_t2 = (const uint64_t *)(uintptr_t)(_l1 & 0x0000fffffffff000ull); \
                uint64_t _l2 = _t2[(_a >> 21) & 511ull]; \
                if ((_l2 & 3ull) == FG_PTE_BLOCK) { (out_pte) = _l2; } \
                else if ((_l2 & 3ull) == FG_PTE_TABLE) { \
                    const uint64_t *_t3 = (const uint64_t *)(uintptr_t)(_l2 & 0x0000fffffffff000ull); \
                    (out_pte) = _t3[(_a >> 12) & 511ull]; \
                } else { (out_pte) = 0ull; } \
            } else { (out_pte) = 0ull; } \
        } while (0)
        #define ASSERT_ATTR(addr, want) do { \
            WALK_PA((addr), pte); \
            assert((pte & 3ull) != 0ull); \
            assert((pte & ~0x0000fffffffff003ull) == (want)); \
        } while (0)
        #define ASSERT_UNMAPPED(addr) do { WALK_PA((addr), pte); assert(pte == 0ull); } while (0)

        ASSERT_ATTR(0x04804000ull, FG_MMU_ATTR_DEV);
        ASSERT_ATTR(0x40000000ull, FG_MMU_ATTR_WB_RWX);
        ASSERT_ATTR(0x40274000ull, FG_MMU_ATTR_WB_RWX);
        ASSERT_UNMAPPED(0x40275000ull);
        ASSERT_UNMAPPED(0x45700000ull); /* HYP */
        ASSERT_UNMAPPED(0x46000000ull); /* SMEM */
        ASSERT_UNMAPPED(0x4aaff000ull); /* 4 KiB before FG_MODEM_BASE (L3 split!) */
        ASSERT_ATTR(0x4ab00000ull, FG_MMU_ATTR_WB_DATA);
        ASSERT_ATTR(0x513ff000ull, FG_MMU_ATTR_WB_DATA);
        ASSERT_UNMAPPED(0x51400000ull);
        ASSERT_ATTR(0x53800000ull, FG_MMU_ATTR_WB_DATA);
        ASSERT_ATTR(0x555ff000ull, FG_MMU_ATTR_WB_DATA);
        ASSERT_UNMAPPED(0x55600000ull);
        ASSERT_UNMAPPED(0x5c000000ull); /* fb32 */
        ASSERT_ATTR(0xaf000000ull, FG_MMU_ATTR_NC_DATA); /* pstore */
        ASSERT_UNMAPPED(0xaf010000ull);
        ASSERT_ATTR(0xc5a00000ull, FG_MMU_ATTR_NC_DATA); /* PAS metadata */
        ASSERT_ATTR(0xc5a04000ull, FG_MMU_ATTR_NC_DATA);
        ASSERT_UNMAPPED(0xc5a08000ull);
        ASSERT_ATTR(0xc6600000ull, FG_MMU_ATTR_NC_DATA); /* TRD/UCD/GPT */
        ASSERT_ATTR(0xc6610000ull, FG_MMU_ATTR_WB_DATA); /* HW_UFS_RUN_BUF */
        ASSERT_UNMAPPED(0xc6650000ull);
        ASSERT_UNMAPPED(0xc6802000ull); /* FG_WLAN_HANDOFF */
        ASSERT_ATTR(0xc7000000ull, FG_MMU_ATTR_WB_DATA); /* WLAN FW */
        ASSERT_ATTR(0xd0000000ull, FG_MMU_ATTR_WB_DATA); /* APPS_PA staging */
        ASSERT_UNMAPPED(0xd6000000ull);

        /* Verify optional ipa_blob_dst gets WB mapping when want_ipa is set. */
        hw_req.want_ipa = 1;
        hw_req.ipa_blob_dst = (uint8_t *)(uintptr_t)0xc6890000ull;
        hw_req.ipa_blob_cap = 0x10000u;
        assert(fg_ufs_build_mmu_pt(pt, 0x40000000ull, 0x40275000ull, 1, &hw_req) == 0);
        ASSERT_ATTR(0xc6890000ull, FG_MMU_ATTR_WB_DATA);
        ASSERT_UNMAPPED(0xc68a0000ull);
        #undef WALK_PA
        #undef ASSERT_ATTR
        #undef ASSERT_UNMAPPED
    }

    /* Case L: UFS ipa_fws.{mdt,bNN} packing into "IPAF" blob (both absent and present). */
    {
        uint8_t ipa_blob[65536];
        memset(ipa_blob, 0, sizeof(ipa_blob));
        pas.fail_periph = -1;
        pas.calls = 0;
        req.want_ipa = 1;
        req.ipa_blob_dst = ipa_blob;
        req.ipa_blob_cap = sizeof(ipa_blob);
        assert(fg_ufs_load_firmware(&io, &req, &res) == FG_UFS_FW_OK);
        assert(res.ipa_blob_size == 0u); /* absent ipa_fws is non-fatal */

        /* Now populate slot B with synthetic image/ipa_fws.{mdt,b02,b03}. */
        uint8_t ipa_mdt[256];
        memset(ipa_mdt, 0, sizeof(ipa_mdt));
        ipa_mdt[0] = 0x7fu; ipa_mdt[1] = 'E'; ipa_mdt[2] = 'L'; ipa_mdt[3] = 'F';
        ipa_mdt[4] = 1u; ipa_mdt[5] = 1u; ipa_mdt[6] = 1u;
        put16(ipa_mdt + 16u, 2u);   /* ET_EXEC */
        put16(ipa_mdt + 18u, 164u); /* EM_QDSP6 */
        put32(ipa_mdt + 28u, 52u);  /* phoff */
        put16(ipa_mdt + 42u, 32u);  /* phentsize */
        put16(ipa_mdt + 44u, 4u);   /* phnum */
        /* PH[0], PH[1]: PT_NULL; PH[2]: relocatable pa=0, fsz=64, msz=0x4000; PH[3]: pa=0x4000, fsz=32, msz=0x80 */
        put32(ipa_mdt + 52u + 2u * 32u + 0u, 1u);
        put32(ipa_mdt + 52u + 2u * 32u + 12u, 0x00000000u);
        put32(ipa_mdt + 52u + 2u * 32u + 16u, 64u);
        put32(ipa_mdt + 52u + 2u * 32u + 20u, 0x4000u);
        put32(ipa_mdt + 52u + 3u * 32u + 0u, 1u);
        put32(ipa_mdt + 52u + 3u * 32u + 12u, 0x00004000u);
        put32(ipa_mdt + 52u + 3u * 32u + 16u, 32u);
        put32(ipa_mdt + 52u + 3u * 32u + 20u, 0x80u);
        uint8_t ipa_b02[64], ipa_b03[32];
        for (unsigned i = 0; i < sizeof(ipa_b02); ++i) ipa_b02[i] = (uint8_t)(0x40u + i);
        for (unsigned i = 0; i < sizeof(ipa_b03); ++i) ipa_b03[i] = (uint8_t)(0xa0u + i);

        struct Ext4Builder eb;
        ext4_init(&eb, ufs.luns[5] + MODEM_PART_FIRST * TEST_BLK, MODEM_PART_BLKS);
        ext4_add_file(&eb, "wlanmdsp.mbn", w21, w21_len, 1);
        ext4_add_file(&eb, "modem.mdt", m21.mdt, m21.mdt_len, 0);
        ext4_add_file(&eb, "modem.b00", m21.b00, m21.b00_len, 0);
        ext4_add_file(&eb, "modem.b01", m21.b01, m21.b01_len, 0);
        ext4_add_file(&eb, "modem.b02", m21.seg2, m21.seg2_len, 1);
        ext4_add_file(&eb, "modem.b03", m21.seg3, m21.seg3_len, 0);
        ext4_add_file(&eb, "adsp.mdt", a21.mdt, a21.mdt_len, 0);
        ext4_add_file(&eb, "adsp.b00", a21.b00, a21.b00_len, 0);
        ext4_add_file(&eb, "adsp.b01", a21.b01, a21.b01_len, 0);
        ext4_add_file(&eb, "adsp.b02", a21.seg2, a21.seg2_len, 0);
        ext4_add_file(&eb, "adsp.b03", a21.seg3, a21.seg3_len, 0);
        ext4_add_file(&eb, "ipa_fws.mdt", ipa_mdt, sizeof(ipa_mdt), 0);
        ext4_add_file(&eb, "ipa_fws.b02", ipa_b02, sizeof(ipa_b02), 0);
        ext4_add_file(&eb, "ipa_fws.b03", ipa_b03, sizeof(ipa_b03), 0);

        pas.calls = 0;
        assert(fg_ufs_load_firmware(&io, &req, &res) == FG_UFS_FW_OK);
        assert(res.ipa_blob_size == 24u + 2u * 16u + sizeof(ipa_mdt) + sizeof(ipa_b02) + sizeof(ipa_b03));
        const uint32_t *hdr = (const uint32_t *)ipa_blob;
        assert(hdr[0] == FG_IPA_BLOB_MAGIC);
        assert(hdr[1] == sizeof(ipa_mdt));
        assert(hdr[2] == 2u);
        assert(hdr[3] == FG_IPA_FW_BASE);
        assert(hdr[4] == 0x5000u);
        assert(hdr[5] == FG_IPA_PAS_ID);
        assert(hdr[6] == FG_IPA_FW_BASE && hdr[7] == 0x4000u && hdr[9] == sizeof(ipa_b02));
        assert(hdr[10] == FG_IPA_FW_BASE + 0x4000u && hdr[11] == 0x80u && hdr[13] == sizeof(ipa_b03));
        assert(memcmp(ipa_blob + 24u + 32u, ipa_mdt, sizeof(ipa_mdt)) == 0);
        assert(memcmp(ipa_blob + hdr[8], ipa_b02, sizeof(ipa_b02)) == 0);
        assert(memcmp(ipa_blob + hdr[12], ipa_b03, sizeof(ipa_b03)) == 0);
    }

    free(man);
    for (uint32_t l = 0; l < TEST_LUNS; ++l) free(ufs.luns[l]);
    free(run_buf); free(wlan_dst); free(modem_dst); free(adsp_dst); free(stage_buf);
    free(w14); free(w21);
    free(m14.mdt); free(m14.seg2); free(m14.seg3);
    free(a14.mdt); free(a14.seg2); free(a14.seg3);
    free(m21.mdt); free(m21.seg2); free(m21.seg3);
    free(a21.mdt); free(a21.seg2); free(a21.seg3);

    printf("test_ufs_fw: ALL TESTS PASSED\n");
    return 0;
}
