/* Freestanding UFS / ext4 Qualcomm firmware loader with pinned SHA-256 verification. */
#include "ufs_fw.h"
#include "fg_mmu.h"
#include "fg_sha256.h"
#include "fp_ext4.h"

/* Silence -Wunused-function from fp_ext4.h without altering shared header. */
__attribute__((unused)) static const void *fg_keep_fp_ext4_read_path =
    (const void *)&fp_ext4_read_path;

#define FG_FW_ENTRY_BYTES 184u
#define FG_FW_HEADER_BYTES 16u

/* Qualcomm SM6225 INACTIVE_TYPE_GUID (slot_health.rs). */
static const uint8_t fg_inactive_guid[16] = {
    0xd4, 0x6c, 0x03, 0x77, 0xd5, 0x03, 0xbb, 0x42,
    0x8e, 0xd1, 0x37, 0xe5, 0xa8, 0x8b, 0xaa, 0x34,
};

static inline uint16_t fg_le16(const uint8_t *p)
{
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static inline uint32_t fg_le32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static inline uint64_t fg_le64(const uint8_t *p)
{
    return (uint64_t)fg_le32(p) | ((uint64_t)fg_le32(p + 4u) << 32);
}

static inline uint64_t fg_be64(const uint8_t p[8])
{
    return ((uint64_t)p[0] << 56) | ((uint64_t)p[1] << 48) |
           ((uint64_t)p[2] << 40) | ((uint64_t)p[3] << 32) |
           ((uint64_t)p[4] << 24) | ((uint64_t)p[5] << 16) |
           ((uint64_t)p[6] << 8)  | (uint64_t)p[7];
}

static inline void fg_put_le32(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
    p[2] = (uint8_t)(v >> 16);
    p[3] = (uint8_t)(v >> 24);
}

typedef uint64_t __attribute__((may_alias)) fg_u64_alias;

static void fg_copy_bytes(uint8_t *dst, const uint8_t *src, uint32_t len)
{
    uint32_t i = 0u;
    if ((((uintptr_t)dst | (uintptr_t)src) & 7u) == 0u) {
        fg_u64_alias *d8 = (fg_u64_alias *)(void *)dst;
        const fg_u64_alias *s8 = (const fg_u64_alias *)(const void *)src;
        uint32_t n8 = len >> 3;
        for (uint32_t j = 0u; j < n8; ++j) d8[j] = s8[j];
        i = n8 << 3;
    }
    for (; i < len; ++i) dst[i] = src[i];
}

static void fg_zero_bytes(uint8_t *dst, uint32_t len)
{
    uint32_t i = 0u;
    while (i < len && (((uintptr_t)dst + i) & 7u) != 0u) {
        dst[i++] = 0u;
    }
    if (len - i >= 8u) {
        fg_u64_alias *d8 = (fg_u64_alias *)(void *)(dst + i);
        uint32_t n8 = (len - i) >> 3;
        for (uint32_t j = 0u; j < n8; ++j) d8[j] = 0ull;
        i += n8 << 3;
    }
    for (; i < len; ++i) dst[i] = 0u;
}

static int fg_memeq(const uint8_t *a, const uint8_t *b, uint32_t len)
{
    for (uint32_t i = 0; i < len; ++i) {
        if (a[i] != b[i]) return 0;
    }
    return 1;
}

static uint32_t fg_crc32(const uint8_t *p, uint32_t n, int gpt_hdr)
{
    uint32_t sum = ~0u;
    for (uint32_t i = 0; i < n; ++i) {
        uint8_t byte = (gpt_hdr && i >= 16u && i < 20u) ? 0u : p[i];
        sum ^= byte;
        for (unsigned b = 0; b < 8u; ++b) {
            sum = (sum >> 1) ^ ((0u - (sum & 1u)) & 0xedb88320u);
        }
    }
    return ~sum;
}

static int fg_gpt_name_eq(const uint8_t *utf16, const char *ascii)
{
    for (unsigned i = 0; i < 36u; ++i, utf16 += 2) {
        if (!ascii[i]) return utf16[0] == 0u && utf16[1] == 0u;
        if (utf16[0] != (uint8_t)ascii[i] || utf16[1] != 0u) return 0;
    }
    return 0;
}

static void fg_format_seg_name(char out[24], const char *prefix, uint32_t index)
{
    uint32_t pos = 0;
    while (prefix[pos] && pos < 16u) {
        out[pos] = prefix[pos];
        ++pos;
    }
    out[pos++] = '.';
    out[pos++] = 'b';
    out[pos++] = (char)('0' + (index / 10u) % 10u);
    out[pos++] = (char)('0' + (index % 10u));
    out[pos] = 0;
}

static void fg_log(const struct FgUfsFwRequest *req, const char *tag, unsigned long val)
{
    if (req && req->log) req->log(tag, val);
}

int fg_fw_manifest_validate(const uint8_t *blob, uint32_t len,
                            struct FgFwManifestHeader *hdr_out)
{
    if (!blob || len < FG_FW_HEADER_BYTES) return -1;
    uint32_t magic = fg_le32(blob + 0u);
    uint32_t version = fg_le32(blob + 4u);
    uint32_t count = fg_le32(blob + 8u);
    uint32_t flags = fg_le32(blob + 12u);
    if (magic != FG_FW_MANIFEST_MAGIC || version != FG_FW_MANIFEST_VERSION) return -2;
    if (count > FG_FW_MANIFEST_MAX_ENTRIES) return -3;
    if (count == 0u && (flags & FG_FW_FLAG_ALLOW_ANY_SIGNED) == 0u) return -4;
    if ((uint64_t)FG_FW_HEADER_BYTES + (uint64_t)count * FG_FW_ENTRY_BYTES != (uint64_t)len) {
        return -5;
    }
    if (hdr_out) {
        hdr_out->magic = magic;
        hdr_out->version = version;
        hdr_out->count = count;
        hdr_out->flags = flags;
    }
    return 0;
}

int fg_fw_manifest_entry(const uint8_t *blob, uint32_t len, uint32_t idx,
                         struct FgFwManifestEntry *out)
{
    struct FgFwManifestHeader hdr;
    if (!out || fg_fw_manifest_validate(blob, len, &hdr) != 0 || idx >= hdr.count) return -1;
    const uint8_t *e = blob + FG_FW_HEADER_BYTES + idx * FG_FW_ENTRY_BYTES;
    fg_copy_bytes(out->label, e + 0u, 16u);
    fg_copy_bytes(out->modem_mdt_sha256, e + 16u, 32u);
    fg_copy_bytes(out->modem_sha256, e + 48u, 32u);
    fg_copy_bytes(out->adsp_mdt_sha256, e + 80u, 32u);
    fg_copy_bytes(out->adsp_sha256, e + 112u, 32u);
    fg_copy_bytes(out->wlanmdsp_sha256, e + 144u, 32u);
    out->wlanmdsp_size = fg_le32(e + 176u);
    out->flags = fg_le32(e + 180u);
    return 0;
}

int fg_dsp_parse_mdt(const uint8_t *mdt, uint32_t mdt_len, int is_adsp,
                     struct FgDspLayout *out)
{
    if (!mdt || !out) return -1;
    uint32_t base = is_adsp ? FG_ADSP_BASE : FG_MODEM_BASE;
    uint32_t end = is_adsp ? FG_ADSP_END : FG_MODEM_END;
    uint32_t expected_mdt = is_adsp ? FG_ADSP_MDT_SIZE : FG_MODEM_MDT_SIZE;
    uint32_t max_segs = is_adsp ? FG_ADSP_MAX_SEGS : FG_MODEM_MAX_SEGS;
    uint32_t magic = is_adsp ? 0x50534441u : 0x5353504du;

    if (mdt_len != expected_mdt || mdt_len < 52u) return -2;
    if (mdt[0] != 0x7fu || mdt[1] != 'E' || mdt[2] != 'L' || mdt[3] != 'F' ||
        mdt[4] != 1u || mdt[5] != 1u || mdt[6] != 1u || fg_le16(mdt + 18u) != 164u) {
        return -3;
    }
    uint32_t table = fg_le32(mdt + 28u);
    uint16_t width = fg_le16(mdt + 42u);
    uint16_t count = fg_le16(mdt + 44u);
    if (table != 52u || width != 32u || count == 0u || count > max_segs ||
        table + (uint32_t)width * (uint32_t)count > mdt_len) {
        return -4;
    }

    fg_zero_bytes((uint8_t *)out, sizeof(*out));
    out->magic = magic;
    out->base = base;
    out->end = end;
    out->mdt_size = mdt_len;

    for (uint16_t i = 0; i < count; ++i) {
        const uint8_t *ph = mdt + table + (uint32_t)i * width;
        uint32_t kind = fg_le32(ph + 0u);
        uint32_t pa = fg_le32(ph + 12u);
        uint32_t filesz = fg_le32(ph + 16u);
        uint32_t memsz = fg_le32(ph + 20u);
        uint32_t flags = fg_le32(ph + 24u);
        if (kind != 1u) continue;
        if (memsz == 0u || filesz > memsz || pa < base || pa >= end || memsz > end - pa) {
            return -5;
        }
        if ((flags & (1u << 27)) == 0u) return -6;
        for (uint32_t j = 0; j < out->num_segs; ++j) {
            uint32_t opa = out->segs[j].paddr;
            uint32_t omem = out->segs[j].memsz;
            if ((uint64_t)pa < (uint64_t)opa + omem && (uint64_t)opa < (uint64_t)pa + memsz) {
                return -7;
            }
        }
        if (out->num_segs >= FG_UFS_MAX_SEGS) return -8;
        out->segs[out->num_segs].paddr = pa;
        out->segs[out->num_segs].memsz = memsz;
        out->segs[out->num_segs].filesz = filesz;
        out->segs[out->num_segs].file_index = i;
        out->num_segs++;
    }
    if (out->num_segs == 0u) return -9;

    /* Insertion sort segments ascending by physical address (matches modem_firmware.py). */
    for (uint32_t i = 1u; i < out->num_segs; ++i) {
        struct FgDspSeg key = out->segs[i];
        uint32_t j = i;
        while (j > 0u && out->segs[j - 1u].paddr > key.paddr) {
            out->segs[j] = out->segs[j - 1u];
            --j;
        }
        out->segs[j] = key;
    }
    if (out->segs[0].paddr != base) return -10;

    uint32_t max_end = base;
    for (uint32_t i = 0; i < out->num_segs; ++i) {
        uint32_t seg_end = out->segs[i].paddr + out->segs[i].memsz;
        if (seg_end > max_end) max_end = seg_end;
    }
    out->span = (max_end - base + 4095u) & ~4095u;
    return 0;
}

uint32_t fg_dsp_encode_bundle_header(const struct FgDspLayout *layout,
                                     uint8_t *out, uint32_t cap)
{
    if (!layout || !out) return 0u;
    uint32_t header_sz = 16u + 16u * layout->num_segs;
    if (cap < header_sz) return 0u;

    uint32_t offset = header_sz + layout->mdt_size;
    fg_put_le32(out + 0u, layout->magic);
    fg_put_le32(out + 4u, layout->num_segs);
    fg_put_le32(out + 8u, header_sz);
    fg_put_le32(out + 12u, layout->mdt_size);
    for (uint32_t i = 0; i < layout->num_segs; ++i) {
        uint8_t *rec = out + 16u + 16u * i;
        fg_put_le32(rec + 0u, layout->segs[i].paddr);
        fg_put_le32(rec + 4u, layout->segs[i].memsz);
        fg_put_le32(rec + 8u, offset);
        fg_put_le32(rec + 12u, layout->segs[i].filesz);
        offset += layout->segs[i].filesz;
    }
    return header_sz;
}

static int fg_check_wlanmdsp_elf(const uint8_t *buf, uint32_t len)
{
    if (!buf || len < 52u) return -1;
    if (buf[0] != 0x7fu || buf[1] != 'E' || buf[2] != 'L' || buf[3] != 'F' ||
        buf[4] != 1u || buf[5] != 1u || buf[6] != 1u || fg_le16(buf + 18u) != 164u) {
        return -2;
    }
    uint32_t phoff = fg_le32(buf + 28u);
    uint16_t phentsize = fg_le16(buf + 42u);
    uint16_t phnum = fg_le16(buf + 44u);
    if (phentsize != 32u || phnum == 0u || phnum > 32u ||
        (uint64_t)phoff + (uint64_t)phentsize * phnum > len) {
        return -3;
    }
    int has_hash_seg = 0;
    for (uint16_t i = 0; i < phnum; ++i) {
        const uint8_t *ph = buf + phoff + (uint32_t)i * phentsize;
        uint32_t p_type = fg_le32(ph + 0u);
        uint32_t p_offset = fg_le32(ph + 4u);
        uint32_t p_filesz = fg_le32(ph + 16u);
        uint32_t p_flags = fg_le32(ph + 24u);
        if ((uint64_t)p_offset + p_filesz > len) return -4;
        /* Qualcomm MBN hash-table + cert segment is PT_NULL (0) with QCOM type=2 (bits 26:24). */
        if (p_type == 0u && (p_flags & 0x07000000u) == 0x02000000u && p_filesz >= 40u) {
            has_hash_seg = 1;
        }
    }
    return has_hash_seg ? 0 : -5;
}

int fg_ufs_scan_slots(const struct FgUfsFwIo *io, struct FgUfsFwSlots *out)
{
    if (!io || !io->read_blocks || !io->gpt_buf || !out) return -1;
    fg_zero_bytes((uint8_t *)out, sizeof(*out));
    uint8_t *hdr = io->gpt_buf;
    uint8_t *gpt = io->gpt_buf + FG_UFS_BLOCK_SIZE;

    for (uint32_t lun = 0u; lun < 6u; ++lun) {
        if (io->read_blocks(io->ctx, lun, 1u, 1u, hdr) != 0) continue;
        if (fg_le64(hdr + 0u) != 0x5452415020494645ull) continue;

        uint32_t hdr_sz = fg_le32(hdr + 12u);
        if (hdr_sz < 92u || hdr_sz > FG_UFS_BLOCK_SIZE) continue;
        if (fg_crc32(hdr, hdr_sz, 1) != fg_le32(hdr + 16u)) continue;

        uint64_t first_u = fg_le64(hdr + 40u);
        uint64_t last_u = fg_le64(hdr + 48u);
        uint64_t table = fg_le64(hdr + 72u);
        uint32_t count = fg_le32(hdr + 80u);
        uint32_t esize = fg_le32(hdr + 84u);
        uint32_t ecrc = fg_le32(hdr + 88u);
        if (table < 2u || table > 0xffffffffull || first_u < table || last_u > 0xffffffffull ||
            last_u < first_u || count == 0u || count > 128u || esize != 128u) {
            continue;
        }
        uint32_t total = count * esize;
        uint32_t blocks = (total + FG_UFS_BLOCK_SIZE - 1u) / FG_UFS_BLOCK_SIZE;
        if (blocks > 4u || (uint64_t)blocks > first_u - table) continue;
        if (io->read_blocks(io->ctx, lun, (uint32_t)table, blocks, gpt) != 0) continue;
        if (fg_crc32(gpt, total, 0) != ecrc) continue;

        for (uint32_t i = 0; i < count; ++i) {
            const uint8_t *e = gpt + i * 128u;
            uint64_t first = fg_le64(e + 32u);
            uint64_t last = fg_le64(e + 40u);
            if (first < first_u || last < first || last > last_u || last > 0xffffffffull) continue;

            struct FgUfsFwPart *target = 0;
            if (!out->boot_a.found && fg_gpt_name_eq(e + 56u, "boot_a")) target = &out->boot_a;
            else if (!out->boot_b.found && fg_gpt_name_eq(e + 56u, "boot_b")) target = &out->boot_b;
            else if (!out->modem_a.found && fg_gpt_name_eq(e + 56u, "modem_a")) target = &out->modem_a;
            else if (!out->modem_b.found && fg_gpt_name_eq(e + 56u, "modem_b")) target = &out->modem_b;
            else if (!out->modem_plain.found && fg_gpt_name_eq(e + 56u, "modem")) target = &out->modem_plain;
            if (!target) continue;

            target->lun = lun;
            target->first_lba = (uint32_t)first;
            target->bytes = (last - first + 1ull) * FG_UFS_BLOCK_SIZE;
            fg_copy_bytes(target->type_guid, e + 0u, 16u);
            target->inactive_guid = fg_memeq(target->type_guid, fg_inactive_guid, 16u);
            target->slot_attr = e[54];
            target->found = 1;
        }
    }

    int b_wins = 0;
    if (out->boot_b.found) {
        if (!out->boot_a.found) {
            b_wins = 1;
        } else if (out->boot_b.inactive_guid != out->boot_a.inactive_guid) {
            b_wins = !out->boot_b.inactive_guid;
        } else {
            int a_active = (out->boot_a.slot_attr & 0x80u) == 0u && (out->boot_a.slot_attr & 0x04u) != 0u;
            int b_active = (out->boot_b.slot_attr & 0x80u) == 0u && (out->boot_b.slot_attr & 0x04u) != 0u;
            if (b_active != a_active) {
                b_wins = b_active;
            } else {
                uint8_t a_pri = (out->boot_a.slot_attr & 0x80u) ? 0u : (out->boot_a.slot_attr & 0x03u);
                uint8_t b_pri = (out->boot_b.slot_attr & 0x80u) ? 0u : (out->boot_b.slot_attr & 0x03u);
                b_wins = b_pri > a_pri;
            }
        }
    }
    out->prefer_b = b_wins;
    return (out->modem_a.found || out->modem_b.found || out->modem_plain.found) ? 0 : -2;
}

struct FgExt4Ctx {
    const struct FgUfsFwIo *io;
    const struct FgUfsFwPart *part;
};

static int fg_ext4_read_cb(void *vctx, uint64_t byte_off, void *dst, uint32_t len)
{
    struct FgExt4Ctx *c = (struct FgExt4Ctx *)vctx;
    if (!c || !c->io || !c->part || !c->part->found || !dst) return -1;
    if (byte_off > c->part->bytes || (uint64_t)len > c->part->bytes - byte_off) return -2;

    uint8_t *out = (uint8_t *)dst;
    uint32_t copied = 0u;
    while (copied < len) {
        uint64_t cur = byte_off + copied;
        uint32_t rel_lba = (uint32_t)(cur / FG_UFS_BLOCK_SIZE);
        uint32_t blk_off = (uint32_t)(cur % FG_UFS_BLOCK_SIZE);
        uint32_t take = FG_UFS_BLOCK_SIZE - blk_off;
        if (take > len - copied) take = len - copied;
        if (blk_off == 0u && take == FG_UFS_BLOCK_SIZE) {
            uint32_t full_blks = (len - copied) / FG_UFS_BLOCK_SIZE;
            if (full_blks > FG_UFS_RUN_BLOCKS) full_blks = FG_UFS_RUN_BLOCKS;
            if (c->io->read_blocks(c->io->ctx, c->part->lun,
                                   c->part->first_lba + rel_lba,
                                   full_blks, c->io->run_buf) != 0) {
                return -3;
            }
            uint32_t bytes = full_blks * FG_UFS_BLOCK_SIZE;
            fg_copy_bytes(out + copied, c->io->run_buf, bytes);
            copied += bytes;
        } else {
            if (c->io->read_blocks(c->io->ctx, c->part->lun,
                                   c->part->first_lba + rel_lba,
                                   1u, c->io->run_buf) != 0) {
                return -4;
            }
            fg_copy_bytes(out + copied, c->io->run_buf + blk_off, take);
            copied += take;
        }
    }
    return 0;
}

static int fg_emit_zeroes(uint8_t *dst, uint32_t *written, uint32_t total,
                          uint32_t count, fg_sha256_ctx *sha, const struct FgUfsFwIo *io)
{
    uint32_t done = 0u;
    uint32_t zlen = 4096u;
    if (zlen > FG_UFS_RUN_BLOCKS * FG_UFS_BLOCK_SIZE) zlen = FG_UFS_BLOCK_SIZE;
    if (count > 0u) fg_zero_bytes(io->run_buf, zlen);
    while (done < count) {
        uint32_t chunk = count - done;
        if (chunk > zlen) chunk = zlen;
        if (sha) fg_sha256_update(sha, io->run_buf, chunk);
        if (dst) {
            if (*written > total || chunk > total - *written) return -1;
            fg_zero_bytes(dst + *written, chunk);
        }
        *written += chunk;
        done += chunk;
    }
    return 0;
}

static int fg_stream_phys_run(const struct FgExt4Ctx *ctx, uint64_t pblk,
                              uint32_t blocks, uint32_t blk_sz,
                              uint8_t *dst, uint32_t *written, uint32_t file_size,
                              fg_sha256_ctx *sha)
{
    uint32_t ufs_per_fs = blk_sz / FG_UFS_BLOCK_SIZE;
    if (ufs_per_fs == 0u || blk_sz % FG_UFS_BLOCK_SIZE != 0u) return -1;

    uint64_t ufs_start = pblk * ufs_per_fs;
    uint64_t ufs_left = (uint64_t)blocks * ufs_per_fs;
    while (ufs_left > 0u && *written < file_size) {
        if (ctx->io->pet_wdt) ctx->io->pet_wdt(ctx->io->ctx);
        uint32_t chunk_blks = ufs_left > FG_UFS_RUN_BLOCKS ? FG_UFS_RUN_BLOCKS : (uint32_t)ufs_left;
        if (ufs_start > 0xffffffffull) return -2;
        if (ctx->io->read_blocks(ctx->io->ctx, ctx->part->lun,
                                 ctx->part->first_lba + (uint32_t)ufs_start,
                                 chunk_blks, ctx->io->run_buf) != 0) {
            return -3;
        }
        uint32_t chunk_bytes = chunk_blks * FG_UFS_BLOCK_SIZE;
        uint32_t rem = file_size - *written;
        uint32_t take = chunk_bytes < rem ? chunk_bytes : rem;
        if (sha) fg_sha256_update(sha, ctx->io->run_buf, take);
        if (dst) fg_copy_bytes(dst + *written, ctx->io->run_buf, take);
        *written += take;
        ufs_start += chunk_blks;
        ufs_left -= chunk_blks;
    }
    return 0;
}

static int fg_walk_extent_node(const struct fp_ext4_fs *fs, const struct FgExt4Ctx *ctx,
                               const uint8_t *node, uint32_t node_bytes, unsigned level,
                               uint32_t file_size, uint32_t *expected_lbn,
                               uint8_t *dst, uint32_t *written, fg_sha256_ctx *sha)
{
    if (level > 5u || fp_ext4_u16(node + 0u) != 0xf30au) return -1;
    uint16_t entries = fp_ext4_u16(node + 2u);
    uint16_t depth = fp_ext4_u16(node + 6u);
    if (12u + (uint32_t)entries * 12u > node_bytes) return -2;

    if (depth == 0u) {
        for (uint16_t i = 0; i < entries && *written < file_size; ++i) {
            const uint8_t *e = node + 12u + (uint32_t)i * 12u;
            uint32_t ee_blk = fp_ext4_u32(e + 0u);
            uint16_t ee_len = fp_ext4_u16(e + 4u);
            uint16_t ee_hi = fp_ext4_u16(e + 6u);
            uint32_t ee_lo = fp_ext4_u32(e + 8u);
            int unwritten = ee_len > 32768u;
            uint32_t rlen = unwritten ? (uint32_t)(ee_len - 32768u) : (uint32_t)ee_len;
            uint64_t pblk = ((uint64_t)ee_hi << 32) | ee_lo;

            if (rlen == 0u || ee_blk < *expected_lbn) return -3;
            if (ee_blk > *expected_lbn) {
                uint64_t gap_bytes = (uint64_t)(ee_blk - *expected_lbn) * fs->blk_sz;
                uint32_t rem = file_size - *written;
                uint32_t z = gap_bytes < rem ? (uint32_t)gap_bytes : rem;
                if (fg_emit_zeroes(dst, written, file_size, z, sha, ctx->io) != 0) return -4;
            }
            if (*written >= file_size) break;

            if (unwritten) {
                uint64_t ubytes = (uint64_t)rlen * fs->blk_sz;
                uint32_t rem = file_size - *written;
                uint32_t z = ubytes < rem ? (uint32_t)ubytes : rem;
                if (fg_emit_zeroes(dst, written, file_size, z, sha, ctx->io) != 0) return -5;
            } else {
                if (pblk >= fs->blocks_count || rlen > fs->blocks_count - pblk) return -6;
                if (fg_stream_phys_run(ctx, pblk, rlen, fs->blk_sz,
                                       dst, written, file_size, sha) != 0) {
                    return -7;
                }
            }
            *expected_lbn = ee_blk + rlen;
        }
        return 0;
    }

    /* Internal extent index node: allocate temporary block copy on stack (4 KiB max). */
    uint8_t child_buf[FG_UFS_BLOCK_SIZE];
    for (uint16_t i = 0; i < entries && *written < file_size; ++i) {
        const uint8_t *ix = node + 12u + (uint32_t)i * 12u;
        uint64_t next_blk = ((uint64_t)fp_ext4_u16(ix + 8u) << 32) | fp_ext4_u32(ix + 4u);
        if (next_blk >= fs->blocks_count) return -8;
        if (fs->read(fs->ctx, next_blk * fs->blk_sz, child_buf, fs->blk_sz) != 0) return -9;
        int rc = fg_walk_extent_node(fs, ctx, child_buf, fs->blk_sz, level + 1u,
                                     file_size, expected_lbn, dst, written, sha);
        if (rc != 0) return rc;
    }
    return 0;
}

static int fg_stream_ext4_file(const struct fp_ext4_fs *fs, const struct FgExt4Ctx *ctx,
                               uint32_t dir_ino, const char *name,
                               uint8_t *dst, uint32_t dst_cap, uint32_t *out_bytes,
                               fg_sha256_ctx *sha)
{
    if (out_bytes) *out_bytes = 0u;
    uint32_t name_len = 0u;
    while (name[name_len]) ++name_len;
    uint32_t ino = 0u;
    if (fp_ext4_lookup_in_dir(fs, dir_ino, name, name_len, &ino) != 0) return -1;

    uint8_t inode_raw[128];
    if (fp_ext4_read_inode(fs, ino, inode_raw) != 0) return -2;
    uint16_t mode = fp_ext4_u16(inode_raw + 0x00u);
    if ((mode & 0xf000u) != 0x8000u) return -3;
    uint32_t sz_lo = fp_ext4_u32(inode_raw + 0x04u);
    uint32_t sz_hi = fp_ext4_u32(inode_raw + 0x6cu);
    if (sz_hi != 0u || (dst && sz_lo > dst_cap)) return -4;

    uint32_t flags = fp_ext4_u32(inode_raw + 0x20u);
    uint32_t written = 0u;
    int rc = 0;
    if (flags & 0x00080000u) {
        uint32_t expected_lbn = 0u;
        rc = fg_walk_extent_node(fs, ctx, inode_raw + 0x28u, 60u, 0u,
                                 sz_lo, &expected_lbn, dst, &written, sha);
        if (rc != 0) {
            if (out_bytes) *out_bytes = written;
            return -5;
        }
        if (written < sz_lo) {
            if (fg_emit_zeroes(dst, &written, sz_lo, sz_lo - written, sha, ctx->io) != 0) {
                if (out_bytes) *out_bytes = written;
                return -6;
            }
        }
    } else {
        uint32_t nblocks = (sz_lo + fs->blk_sz - 1u) / fs->blk_sz;
        for (uint32_t lbn = 0u; lbn < nblocks; ++lbn) {
            uint64_t pblk = 0u;
            if (fp_ext4_map_block(fs, inode_raw, lbn, &pblk) != 0) {
                if (out_bytes) *out_bytes = written;
                return -7;
            }
            uint32_t rem = sz_lo - written;
            uint32_t take = fs->blk_sz < rem ? fs->blk_sz : rem;
            if (pblk == 0u) {
                if (fg_emit_zeroes(dst, &written, sz_lo, take, sha, ctx->io) != 0) {
                    if (out_bytes) *out_bytes = written;
                    return -8;
                }
            } else {
                if (fg_stream_phys_run(ctx, pblk, 1u, fs->blk_sz,
                                       dst, &written, sz_lo, sha) != 0) {
                    if (out_bytes) *out_bytes = written;
                    return -9;
                }
            }
        }
    }

    if (out_bytes) *out_bytes = written;
    return (written == sz_lo) ? 0 : -10;
}

static uint8_t *fg_dsp_target_ptr(uint8_t *override_dst, uint32_t override_cap,
                                  uint32_t base, uint32_t pa, uint32_t size)
{
    if (override_dst) {
        uint32_t rel = pa - base;
        if (pa < base || rel > override_cap || size > override_cap - rel) return 0;
        return override_dst + rel;
    }
    return (uint8_t *)(uintptr_t)pa;
}

static void fg_wipe_dsp_region(uint8_t *override_dst, uint32_t override_cap,
                               const struct FgDspLayout *layout)
{
    if (!layout || !layout->num_segs || !layout->span) return;
    if (override_dst) {
        uint32_t n = layout->span < override_cap ? layout->span : override_cap;
        fg_zero_bytes(override_dst, n);
    } else {
        fg_zero_bytes((uint8_t *)(uintptr_t)layout->base, layout->span);
    }
}

static int fg_verify_mdt_b00_b01(const struct fp_ext4_fs *fs, const struct FgExt4Ctx *ctx,
                                 uint32_t dir_ino, const char *prefix,
                                 const uint8_t *mdt, uint32_t mdt_len)
{
    uint32_t b00_len = 0u, b01_len = 0u;
    uint8_t b00[16384];
    char name[24];
    if (mdt_len > sizeof(b00)) return -1;
    fg_format_seg_name(name, prefix, 0u);
    if (fg_stream_ext4_file(fs, ctx, dir_ino, name, b00, sizeof(b00), &b00_len, 0) != 0) {
        return -2;
    }
    if (b00_len > mdt_len) return -3;
    fg_format_seg_name(name, prefix, 1u);
    if (fg_stream_ext4_file(fs, ctx, dir_ino, name, b00 + b00_len, sizeof(b00) - b00_len, &b01_len, 0) != 0) {
        return -4;
    }
    if (b00_len + b01_len != mdt_len || !fg_memeq(b00, mdt, mdt_len)) return -5;
    return 0;
}

static int fg_load_dsp_segments(const struct fp_ext4_fs *fs, const struct FgExt4Ctx *ctx,
                                uint32_t dir_ino, const char *prefix,
                                const struct FgDspLayout *layout,
                                const uint8_t *mdt, uint32_t mdt_len,
                                uint8_t *override_dst, uint32_t override_cap,
                                uint8_t out_sha256[32])
{
    uint8_t bundle_hdr[640];
    uint32_t bh_len = fg_dsp_encode_bundle_header(layout, bundle_hdr, sizeof(bundle_hdr));
    if (bh_len == 0u) return -1;

    fg_sha256_ctx sha;
    fg_sha256_init(&sha);
    fg_sha256_update(&sha, bundle_hdr, bh_len);
    fg_sha256_update(&sha, mdt, mdt_len);

    for (uint32_t i = 0; i < layout->num_segs; ++i) {
        const struct FgDspSeg *seg = &layout->segs[i];
        uint8_t *dst = fg_dsp_target_ptr(override_dst, override_cap,
                                         layout->base, seg->paddr, seg->memsz);
        if (!dst) return -2;

        if (seg->filesz > 0u) {
            char seg_name[24];
            uint32_t got = 0u;
            fg_format_seg_name(seg_name, prefix, seg->file_index);
            if (fg_stream_ext4_file(fs, ctx, dir_ino, seg_name,
                                    dst, seg->filesz, &got, &sha) != 0 ||
                got != seg->filesz) {
                return -3;
            }
        }
        if (seg->memsz > seg->filesz) {
            fg_zero_bytes(dst + seg->filesz, seg->memsz - seg->filesz);
        }
    }

    fg_sha256_final(&sha, out_sha256);
    return 0;
}

static int fg_dsp_check_targets_and_size(const struct FgDspLayout *layout,
                                         uint8_t *override_dst, uint32_t override_cap,
                                         uint64_t *filesz_total_out)
{
    uint64_t total = 0ull;
    for (uint32_t i = 0u; i < layout->num_segs; ++i) {
        const struct FgDspSeg *seg = &layout->segs[i];
        if (!fg_dsp_target_ptr(override_dst, override_cap, layout->base, seg->paddr, seg->memsz)) {
            return -1;
        }
        if (seg->filesz > UINT64_MAX - total) return -1;
        total += seg->filesz;
    }
    if (filesz_total_out) *filesz_total_out = total;
    return 0;
}

static int fg_stage_dsp_segments(const struct fp_ext4_fs *fs, const struct FgExt4Ctx *ctx,
                                 uint32_t dir_ino, const char *prefix,
                                 const struct FgDspLayout *layout,
                                 const uint8_t *mdt, uint32_t mdt_len,
                                 uint8_t *stage_dst, uint32_t stage_cap,
                                 uint32_t *stage_written_out, uint8_t out_sha256[32])
{
    uint8_t bundle_hdr[640];
    uint32_t bh_len = fg_dsp_encode_bundle_header(layout, bundle_hdr, sizeof(bundle_hdr));
    if (bh_len == 0u) return -1;

    fg_sha256_ctx sha;
    fg_sha256_init(&sha);
    fg_sha256_update(&sha, bundle_hdr, bh_len);
    fg_sha256_update(&sha, mdt, mdt_len);

    uint32_t off = 0u;
    for (uint32_t i = 0u; i < layout->num_segs; ++i) {
        const struct FgDspSeg *seg = &layout->segs[i];
        if (seg->filesz > 0u) {
            if (stage_dst && (off > stage_cap || seg->filesz > stage_cap - off)) return -2;
            char seg_name[24];
            uint32_t got = 0u;
            fg_format_seg_name(seg_name, prefix, seg->file_index);
            uint8_t *dst = stage_dst ? (stage_dst + off) : (uint8_t *)0;
            if (fg_stream_ext4_file(fs, ctx, dir_ino, seg_name,
                                    dst, seg->filesz, &got, &sha) != 0 ||
                got != seg->filesz) {
                if (stage_written_out) *stage_written_out = off + got;
                return -3;
            }
            off += seg->filesz;
        }
    }

    if (stage_written_out) *stage_written_out = off;
    fg_sha256_final(&sha, out_sha256);
    return 0;
}

static int fg_commit_staged_dsp(const struct FgDspLayout *layout,
                                const uint8_t *stage_in, uint32_t stage_len,
                                uint8_t *override_dst, uint32_t override_cap)
{
    uint32_t off = 0u;
    for (uint32_t i = 0u; i < layout->num_segs; ++i) {
        const struct FgDspSeg *seg = &layout->segs[i];
        uint8_t *dst = fg_dsp_target_ptr(override_dst, override_cap,
                                         layout->base, seg->paddr, seg->memsz);
        if (!dst) return -1;
        if (seg->filesz > 0u) {
            if (off > stage_len || seg->filesz > stage_len - off) return -2;
            fg_copy_bytes(dst, stage_in + off, seg->filesz);
            off += seg->filesz;
        }
        if (seg->memsz > seg->filesz) {
            fg_zero_bytes(dst + seg->filesz, seg->memsz - seg->filesz);
        }
    }
    return 0;
}

/* Pack image/ipa_fws.{mdt,bNN} from UFS modem ext4 into the loader's "IPAF" blob format
 * (matches targets/moto-g-play-2024/ipa_firmware.py). Returns 0 on success, <0 if absent/invalid. */
static int fg_ufs_pack_ipa_blob(const struct fp_ext4_fs *fs, const struct FgExt4Ctx *ctx,
                                uint32_t image_ino, uint8_t *dst, uint32_t cap,
                                uint32_t *size_out)
{
    if (!dst || !size_out || cap < 24u + 16u * FG_IPA_MAX_SEGS + 52u) return -1;
    *size_out = 0u;

    /* Temporarily read ipa_fws.mdt at the tail of dst or directly after max header+records. */
    uint32_t mdt_tmp_off = 24u + 16u * FG_IPA_MAX_SEGS;
    uint32_t mdt_len = 0u;
    if (fg_stream_ext4_file(fs, ctx, image_ino, "ipa_fws.mdt",
                            dst + mdt_tmp_off, cap - mdt_tmp_off, &mdt_len, NULL) != 0) {
        return -2;
    }
    const uint8_t *mdt_tmp = dst + mdt_tmp_off;
    if (mdt_len < 52u ||
        mdt_tmp[0] != 0x7fu || mdt_tmp[1] != 'E' || mdt_tmp[2] != 'L' || mdt_tmp[3] != 'F' ||
        mdt_tmp[4] != 1u || fg_le16(mdt_tmp + 16u) != 2u || fg_le16(mdt_tmp + 18u) != 164u) {
        return -3;
    }
    uint32_t phoff = fg_le32(mdt_tmp + 28u);
    uint16_t phentsize = fg_le16(mdt_tmp + 42u);
    uint16_t phnum = fg_le16(mdt_tmp + 44u);
    if (phentsize != 32u || phnum == 0u || phoff + (uint32_t)phnum * 32u > mdt_len) {
        return -4;
    }

    struct {
        uint32_t target_pa;
        uint32_t memsz;
        uint32_t filesz;
        uint16_t idx;
    } segs[FG_IPA_MAX_SEGS];
    uint32_t nseg = 0u;
    uint32_t min_end = 0u;
    for (uint16_t i = 0u; i < phnum; ++i) {
        const uint8_t *ph = mdt_tmp + phoff + (uint32_t)i * 32u;
        uint32_t ptype = fg_le32(ph + 0u);
        uint32_t pa = fg_le32(ph + 12u);
        uint32_t fsz = fg_le32(ph + 16u);
        uint32_t msz = fg_le32(ph + 20u);
        if (ptype != 1u || (fsz == 0u && msz == 0u)) continue;
        if (fsz > msz || nseg >= FG_IPA_MAX_SEGS) return -5;
        uint32_t target_pa = (pa >= FG_IPA_FW_BASE) ? pa : (FG_IPA_FW_BASE + pa);
        if (target_pa < FG_IPA_FW_BASE ||
            (uint64_t)(target_pa - FG_IPA_FW_BASE) + msz > FG_IPA_FW_LIMIT) {
            return -6;
        }
        uint32_t seg_end = (target_pa - FG_IPA_FW_BASE) + msz;
        if (seg_end > min_end) min_end = seg_end;
        segs[nseg].target_pa = target_pa;
        segs[nseg].memsz = msz;
        segs[nseg].filesz = fsz;
        segs[nseg].idx = i;
        nseg++;
    }
    if (nseg == 0u) return -7;

    uint32_t span = (min_end + 0xfffu) & ~0xfffu;
    if (span == 0u || span > FG_IPA_FW_LIMIT) return -8;

    uint32_t mdt_off = 24u + nseg * 16u;
    if (mdt_off + mdt_len > cap) return -9;
    /* Compact MDT down from mdt_tmp_off to mdt_off (mdt_off <= mdt_tmp_off, forward copy safe). */
    for (uint32_t i = 0u; i < mdt_len; ++i) dst[mdt_off + i] = dst[mdt_tmp_off + i];

    uint32_t cur = mdt_off + mdt_len;
    fg_put_le32(dst + 0u, FG_IPA_BLOB_MAGIC);
    fg_put_le32(dst + 4u, mdt_len);
    fg_put_le32(dst + 8u, nseg);
    fg_put_le32(dst + 12u, FG_IPA_FW_BASE);
    fg_put_le32(dst + 16u, span);
    fg_put_le32(dst + 20u, FG_IPA_PAS_ID);

    for (uint32_t i = 0u; i < nseg; ++i) {
        uint32_t seg_off = cur;
        uint32_t fsz = segs[i].filesz;
        if (fsz > 0u) {
            if (cur + fsz > cap) return -10;
            char name[16];
            name[0] = 'i'; name[1] = 'p'; name[2] = 'a'; name[3] = '_';
            name[4] = 'f'; name[5] = 'w'; name[6] = 's'; name[7] = '.';
            name[8] = 'b';
            name[9] = (char)('0' + (segs[i].idx / 10u));
            name[10] = (char)('0' + (segs[i].idx % 10u));
            name[11] = '\0';
            uint32_t got = 0u;
            if (fg_stream_ext4_file(fs, ctx, image_ino, name,
                                    dst + cur, cap - cur, &got, NULL) != 0 || got != fsz) {
                return -11;
            }
            cur += fsz;
        }
        uint8_t *rec = dst + 24u + i * 16u;
        fg_put_le32(rec + 0u, segs[i].target_pa);
        fg_put_le32(rec + 4u, segs[i].memsz);
        fg_put_le32(rec + 8u, seg_off);
        fg_put_le32(rec + 12u, fsz);
    }
    *size_out = cur;
    return 0;
}

static void fg_log_mismatch(const struct FgUfsFwRequest *req, const char *kind,
                            uint32_t wlan_sz, const uint8_t wlan_sha[32],
                            const uint8_t modem_mdt_sha[32], const uint8_t modem_sha[32],
                            const uint8_t adsp_mdt_sha[32], const uint8_t adsp_sha[32],
                            int has_full)
{
    fg_log(req, kind, (unsigned long)wlan_sz);
    if (req->want_wlanmdsp) fg_log(req, "ufs_fw: wlan_sha  ", (unsigned long)fg_be64(wlan_sha));
    if (req->want_modem) {
        fg_log(req, "ufs_fw: m_mdt_sha ", (unsigned long)fg_be64(modem_mdt_sha));
        if (has_full) fg_log(req, "ufs_fw: modem_sha ", (unsigned long)fg_be64(modem_sha));
    }
    if (req->want_adsp) {
        fg_log(req, "ufs_fw: a_mdt_sha ", (unsigned long)fg_be64(adsp_mdt_sha));
        if (has_full) fg_log(req, "ufs_fw: adsp_sha  ", (unsigned long)fg_be64(adsp_sha));
    }
}

static int fg_try_slot(const struct FgUfsFwIo *io, const struct FgUfsFwRequest *req,
                       const struct FgFwManifestHeader *mhdr,
                       const struct FgUfsFwPart *part, struct FgUfsFwResult *res,
                       int *pas_called_out)
{
    struct FgExt4Ctx ctx = { io, part };
    struct fp_ext4_fs fs;
    if (fp_ext4_mount(&fs, fg_ext4_read_cb, &ctx, part->bytes, io->ext4_scratch) != 0) {
        return FG_UFS_FW_ERR_EXT4_MOUNT;
    }

    uint32_t image_ino = 0u;
    if (fp_ext4_lookup_in_dir(&fs, 2u, "image", 5u, &image_ino) != 0) {
        return FG_UFS_FW_ERR_IMAGE_DIR;
    }

    uint8_t wlan_sha[32] = {0}, modem_mdt_sha[32] = {0}, adsp_mdt_sha[32] = {0};
    uint8_t modem_sha[32] = {0}, adsp_sha[32] = {0};
    uint32_t wlan_sz = 0u;

    /* 1. Verify wlanmdsp.mbn (~3.8 MiB) & ELF/MBN signature segment first. */
    if (req->want_wlanmdsp) {
        if (!req->wlanmdsp_dst || req->wlanmdsp_cap == 0u) return FG_UFS_FW_ERR_ARGS;
        fg_sha256_ctx wsha;
        fg_sha256_init(&wsha);
        if (fg_stream_ext4_file(&fs, &ctx, image_ino, "wlanmdsp.mbn",
                                req->wlanmdsp_dst, req->wlanmdsp_cap, &wlan_sz, &wsha) != 0 ||
            fg_check_wlanmdsp_elf(req->wlanmdsp_dst, wlan_sz) != 0) {
            fg_zero_bytes(req->wlanmdsp_dst, wlan_sz ? wlan_sz : 0u);
            return FG_UFS_FW_ERR_WLANMDSP;
        }
        fg_sha256_final(&wsha, wlan_sha);
    }

    /* 2. Parse & validate modem.mdt and adsp.mdt headers + target bounds BEFORE any PAS SMC. */
    struct FgDspLayout modem_layout = {0}, adsp_layout = {0};
    uint32_t m_mdt_len = 0u, a_mdt_len = 0u;
    uint64_t m_total = 0ull, a_total = 0ull;
    if (req->want_modem) {
        if (fg_stream_ext4_file(&fs, &ctx, image_ino, "modem.mdt",
                                res->modem_mdt_head, FG_MODEM_MDT_SIZE, &m_mdt_len, 0) != 0 ||
            fg_dsp_parse_mdt(res->modem_mdt_head, m_mdt_len, 0, &modem_layout) != 0 ||
            fg_verify_mdt_b00_b01(&fs, &ctx, image_ino, "modem", res->modem_mdt_head, m_mdt_len) != 0 ||
            fg_dsp_check_targets_and_size(&modem_layout, req->modem_dst, req->modem_cap, &m_total) != 0) {
            if (req->want_wlanmdsp) fg_zero_bytes(req->wlanmdsp_dst, wlan_sz);
            return FG_UFS_FW_ERR_MDT;
        }
        fg_sha256_bytes(res->modem_mdt_head, m_mdt_len, modem_mdt_sha);
    }
    if (req->want_adsp) {
        if (fg_stream_ext4_file(&fs, &ctx, image_ino, "adsp.mdt",
                                res->adsp_mdt_head, FG_ADSP_MDT_SIZE, &a_mdt_len, 0) != 0 ||
            fg_dsp_parse_mdt(res->adsp_mdt_head, a_mdt_len, 1, &adsp_layout) != 0 ||
            fg_verify_mdt_b00_b01(&fs, &ctx, image_ino, "adsp", res->adsp_mdt_head, a_mdt_len) != 0 ||
            fg_dsp_check_targets_and_size(&adsp_layout, req->adsp_dst, req->adsp_cap, &a_total) != 0) {
            if (req->want_wlanmdsp) fg_zero_bytes(req->wlanmdsp_dst, wlan_sz);
            return FG_UFS_FW_ERR_MDT;
        }
        fg_sha256_bytes(res->adsp_mdt_head, a_mdt_len, adsp_mdt_sha);
    }

    /* 3. Fast pre-check against FGFW1 headers before streaming 65+ MiB of segments. */
    struct FgFwManifestEntry ment;
    int hdr_match = -1;
    for (uint32_t i = 0u; i < mhdr->count; ++i) {
        if (fg_fw_manifest_entry(req->manifest, req->manifest_bytes, i, &ment) != 0) continue;
        if (req->want_wlanmdsp &&
            (wlan_sz != ment.wlanmdsp_size || !fg_sha256_eq(wlan_sha, ment.wlanmdsp_sha256))) {
            continue;
        }
        if (req->want_modem && !fg_sha256_eq(modem_mdt_sha, ment.modem_mdt_sha256)) {
            continue;
        }
        if (req->want_adsp && !fg_sha256_eq(adsp_mdt_sha, ment.adsp_mdt_sha256)) {
            continue;
        }
        hdr_match = (int)i;
        break;
    }
    if (hdr_match < 0 && (mhdr->flags & FG_FW_FLAG_ALLOW_ANY_SIGNED) == 0u) {
        fg_log_mismatch(req, "ufs_fw: allow wl_sz ", wlan_sz, wlan_sha,
                        modem_mdt_sha, modem_sha, adsp_mdt_sha, adsp_sha, 0);
        if (req->want_wlanmdsp) fg_zero_bytes(req->wlanmdsp_dst, wlan_sz);
        return FG_UFS_FW_ERR_ALLOWLIST;
    }

    /* 4. Read & hash all DSP segments into staging buffer (or hash-only pass if !stage_buf)
     * BEFORE touching MODEM_BASE/ADSP_BASE or invoking pas_prepare(). */
    int use_stage = (req->stage_buf != (uint8_t *)0 &&
                     m_total <= (uint64_t)UINT32_MAX &&
                     a_total <= (uint64_t)UINT32_MAX - m_total &&
                     m_total + a_total <= (uint64_t)req->stage_cap);
    uint32_t m_stage_len = 0u, a_stage_len = 0u;
    uint32_t stage_dirty = 0u;

    if (req->want_modem) {
        uint8_t *m_stage = use_stage ? req->stage_buf : (uint8_t *)0;
        uint32_t m_cap = use_stage ? (uint32_t)m_total : 0u;
        uint32_t wr = 0u;
        int rc = fg_stage_dsp_segments(&fs, &ctx, image_ino, "modem", &modem_layout,
                                       res->modem_mdt_head, m_mdt_len,
                                       m_stage, m_cap, &wr, modem_sha);
        if (use_stage && wr > stage_dirty) stage_dirty = wr;
        if (rc != 0) {
            if (use_stage && stage_dirty) fg_zero_bytes(req->stage_buf, stage_dirty);
            if (req->want_wlanmdsp) fg_zero_bytes(req->wlanmdsp_dst, wlan_sz);
            return FG_UFS_FW_ERR_MODEM_LOAD;
        }
        m_stage_len = wr;
    }
    if (req->want_adsp) {
        uint8_t *a_stage = use_stage ? (req->stage_buf + m_stage_len) : (uint8_t *)0;
        uint32_t a_cap = use_stage ? (uint32_t)a_total : 0u;
        uint32_t wr = 0u;
        int rc = fg_stage_dsp_segments(&fs, &ctx, image_ino, "adsp", &adsp_layout,
                                       res->adsp_mdt_head, a_mdt_len,
                                       a_stage, a_cap, &wr, adsp_sha);
        if (use_stage && m_stage_len + wr > stage_dirty) stage_dirty = m_stage_len + wr;
        if (rc != 0) {
            if (use_stage && stage_dirty) fg_zero_bytes(req->stage_buf, stage_dirty);
            if (req->want_wlanmdsp) fg_zero_bytes(req->wlanmdsp_dst, wlan_sz);
            return FG_UFS_FW_ERR_ADSP_LOAD;
        }
        a_stage_len = wr;
    }

    /* 5. Lockstep FULL SHA-256 verification across all requested blobs BEFORE calling pas_prepare(). */
    int matched = -1;
    for (uint32_t i = 0u; i < mhdr->count; ++i) {
        if (fg_fw_manifest_entry(req->manifest, req->manifest_bytes, i, &ment) != 0) continue;
        if (req->want_wlanmdsp &&
            (wlan_sz != ment.wlanmdsp_size || !fg_sha256_eq(wlan_sha, ment.wlanmdsp_sha256))) {
            continue;
        }
        if (req->want_modem &&
            (!fg_sha256_eq(modem_mdt_sha, ment.modem_mdt_sha256) ||
             !fg_sha256_eq(modem_sha, ment.modem_sha256))) {
            continue;
        }
        if (req->want_adsp &&
            (!fg_sha256_eq(adsp_mdt_sha, ment.adsp_mdt_sha256) ||
             !fg_sha256_eq(adsp_sha, ment.adsp_sha256))) {
            continue;
        }
        matched = (int)i;
        break;
    }
    if (matched < 0 && (mhdr->flags & FG_FW_FLAG_ALLOW_ANY_SIGNED) == 0u) {
        fg_log_mismatch(req, "ufs_fw: hash wl_sz  ", wlan_sz, wlan_sha,
                        modem_mdt_sha, modem_sha, adsp_mdt_sha, adsp_sha, 1);
        if (use_stage && stage_dirty) fg_zero_bytes(req->stage_buf, stage_dirty);
        if (req->want_wlanmdsp) fg_zero_bytes(req->wlanmdsp_dst, wlan_sz);
        return FG_UFS_FW_ERR_HASH_MISMATCH;
    }

    /* 6. Verified: invoke PAS INIT_IMAGE + MEM_SETUP, commit segments, zero staging buffer. */
    if (req->want_modem) {
        if (req->pas_prepare) {
            *pas_called_out = 1;
            if (req->pas_prepare(req->pas_ctx, FG_MODEM_PERIPH,
                                 res->modem_mdt_head, m_mdt_len,
                                 modem_layout.base, modem_layout.span) != 0) {
                if (use_stage && stage_dirty) fg_zero_bytes(req->stage_buf, stage_dirty);
                if (req->want_wlanmdsp) fg_zero_bytes(req->wlanmdsp_dst, wlan_sz);
                return FG_UFS_FW_ERR_PAS_PREPARE;
            }
        }
        if (use_stage) {
            if (fg_commit_staged_dsp(&modem_layout, req->stage_buf, m_stage_len,
                                     req->modem_dst, req->modem_cap) != 0) {
                fg_wipe_dsp_region(req->modem_dst, req->modem_cap, &modem_layout);
                fg_zero_bytes(req->stage_buf, stage_dirty);
                if (req->want_wlanmdsp) fg_zero_bytes(req->wlanmdsp_dst, wlan_sz);
                return FG_UFS_FW_ERR_MODEM_LOAD;
            }
        } else {
            uint8_t modem_sha2[32];
            if (fg_load_dsp_segments(&fs, &ctx, image_ino, "modem", &modem_layout,
                                     res->modem_mdt_head, m_mdt_len,
                                     req->modem_dst, req->modem_cap, modem_sha2) != 0) {
                fg_wipe_dsp_region(req->modem_dst, req->modem_cap, &modem_layout);
                if (req->want_wlanmdsp) fg_zero_bytes(req->wlanmdsp_dst, wlan_sz);
                return FG_UFS_FW_ERR_MODEM_LOAD;
            }
            if (!fg_sha256_eq(modem_sha2, modem_sha)) {
                fg_wipe_dsp_region(req->modem_dst, req->modem_cap, &modem_layout);
                if (req->want_wlanmdsp) fg_zero_bytes(req->wlanmdsp_dst, wlan_sz);
                return FG_UFS_FW_ERR_HASH_MISMATCH;
            }
        }
        res->modem_span = modem_layout.span;
        res->modem_segs = modem_layout.num_segs;
    }

    if (req->want_adsp) {
        if (req->pas_prepare) {
            *pas_called_out = 1;
            if (req->pas_prepare(req->pas_ctx, FG_ADSP_PERIPH,
                                 res->adsp_mdt_head, a_mdt_len,
                                 adsp_layout.base, adsp_layout.span) != 0) {
                if (req->want_modem) fg_wipe_dsp_region(req->modem_dst, req->modem_cap, &modem_layout);
                if (use_stage && stage_dirty) fg_zero_bytes(req->stage_buf, stage_dirty);
                if (req->want_wlanmdsp) fg_zero_bytes(req->wlanmdsp_dst, wlan_sz);
                return FG_UFS_FW_ERR_PAS_PREPARE;
            }
        }
        if (use_stage) {
            if (fg_commit_staged_dsp(&adsp_layout, req->stage_buf + m_stage_len, a_stage_len,
                                     req->adsp_dst, req->adsp_cap) != 0) {
                fg_wipe_dsp_region(req->adsp_dst, req->adsp_cap, &adsp_layout);
                if (req->want_modem) fg_wipe_dsp_region(req->modem_dst, req->modem_cap, &modem_layout);
                fg_zero_bytes(req->stage_buf, stage_dirty);
                if (req->want_wlanmdsp) fg_zero_bytes(req->wlanmdsp_dst, wlan_sz);
                return FG_UFS_FW_ERR_ADSP_LOAD;
            }
        } else {
            uint8_t adsp_sha2[32];
            if (fg_load_dsp_segments(&fs, &ctx, image_ino, "adsp", &adsp_layout,
                                     res->adsp_mdt_head, a_mdt_len,
                                     req->adsp_dst, req->adsp_cap, adsp_sha2) != 0) {
                fg_wipe_dsp_region(req->adsp_dst, req->adsp_cap, &adsp_layout);
                if (req->want_modem) fg_wipe_dsp_region(req->modem_dst, req->modem_cap, &modem_layout);
                if (req->want_wlanmdsp) fg_zero_bytes(req->wlanmdsp_dst, wlan_sz);
                return FG_UFS_FW_ERR_ADSP_LOAD;
            }
            if (!fg_sha256_eq(adsp_sha2, adsp_sha)) {
                fg_wipe_dsp_region(req->adsp_dst, req->adsp_cap, &adsp_layout);
                if (req->want_modem) fg_wipe_dsp_region(req->modem_dst, req->modem_cap, &modem_layout);
                if (req->want_wlanmdsp) fg_zero_bytes(req->wlanmdsp_dst, wlan_sz);
                return FG_UFS_FW_ERR_HASH_MISMATCH;
            }
        }
        res->adsp_span = adsp_layout.span;
        res->adsp_segs = adsp_layout.num_segs;
    }

    if (use_stage && stage_dirty) fg_zero_bytes(req->stage_buf, stage_dirty);

    res->ipa_blob_size = 0u;
    if (req->want_ipa && req->ipa_blob_dst && req->ipa_blob_cap > 0u) {
        uint32_t ipa_sz = 0u;
        int ipa_rc = fg_ufs_pack_ipa_blob(&fs, &ctx, image_ino,
                                          req->ipa_blob_dst, req->ipa_blob_cap, &ipa_sz);
        if (ipa_rc == 0) {
            res->ipa_blob_size = ipa_sz;
            fg_log(req, "ufs_fw: ipa_fws   ", ipa_sz);
        } else {
            fg_log(req, "ufs_fw: ipa_skip  ", (unsigned long)(long)ipa_rc);
        }
    }

    res->loaded_lun = part->lun;
    res->matched_entry = matched;
    res->wlanmdsp_size = wlan_sz;
    res->modem_mdt_sha32 = req->want_modem ? (uint32_t)(fg_be64(modem_mdt_sha) >> 32) : 0u;
    res->modem_sha32 = req->want_modem ? (uint32_t)(fg_be64(modem_sha) >> 32) : 0u;
    res->wlanmdsp_sha32 = req->want_wlanmdsp ? (uint32_t)(fg_be64(wlan_sha) >> 32) : 0u;
    res->allow_any_signed = (uint8_t)((mhdr->flags & FG_FW_FLAG_ALLOW_ANY_SIGNED) != 0u);
    fg_zero_bytes((uint8_t *)res->matched_label, sizeof(res->matched_label));
    if (matched >= 0) {
        struct FgFwManifestEntry me;
        if (fg_fw_manifest_entry(req->manifest, req->manifest_bytes, (uint32_t)matched, &me) == 0)
            fg_copy_bytes((uint8_t *)res->matched_label, me.label, sizeof(res->matched_label));
    } else if (res->allow_any_signed) {
        fg_copy_bytes((uint8_t *)res->matched_label, (const uint8_t *)"allow-any", 10u);
    }
    return FG_UFS_FW_OK;
}

/* As slot_health.rs detect_running_slot_luns: one active slot, holding the
 * running image, not marked successful. 0 whenever in doubt. */
static int fg_running_on_trial(const struct FgUfsFwIo *io, const struct FgUfsFwSlots *slots,
                               const uint8_t *stamp)
{
    int a = slots->boot_a.found && (slots->boot_a.slot_attr & 0x84u) == 0x04u;
    int b = slots->boot_b.found && (slots->boot_b.slot_attr & 0x84u) == 0x04u;
    const struct FgUfsFwPart *run = a ? &slots->boot_a : &slots->boot_b;
    if (!stamp || a == b || (run->slot_attr & 0x40u) != 0u || run->bytes < 2u * FG_UFS_BLOCK_SIZE) return 0;
    /* The boot image's header is one block; the stamp is 64 bytes into the kernel. */
    return io->read_blocks(io->ctx, run->lun, run->first_lba + 1u, 1u, io->gpt_buf) == 0 &&
           fg_memeq(io->gpt_buf + 64u, stamp, 40u);
}

int fg_ufs_load_firmware(const struct FgUfsFwIo *io,
                         const struct FgUfsFwRequest *req,
                         struct FgUfsFwResult *res)
{
    if (!io || !io->read_blocks || !io->run_buf || !io->ext4_scratch || !io->gpt_buf ||
        !req || !res) {
        return FG_UFS_FW_ERR_ARGS;
    }
    fg_zero_bytes((uint8_t *)res, sizeof(*res));
    res->matched_entry = -1;

    struct FgFwManifestHeader mhdr;
    if (fg_fw_manifest_validate(req->manifest, req->manifest_bytes, &mhdr) != 0) {
        res->status = FG_UFS_FW_ERR_MANIFEST;
        return res->status;
    }

    struct FgUfsFwSlots slots;
    int scanned = fg_ufs_scan_slots(io, &slots);
    res->slot_trial = (uint8_t)fg_running_on_trial(io, &slots, req->image_stamp);
    fg_log(req, "ufs_fw: slot on trial ", res->slot_trial);
    if (scanned != 0) {
        res->status = FG_UFS_FW_ERR_NO_MODEM_PART;
        return res->status;
    }

    const struct FgUfsFwPart *cands[3] = {
        slots.prefer_b ? &slots.modem_b : &slots.modem_a,
        slots.prefer_b ? &slots.modem_a : &slots.modem_b,
        &slots.modem_plain,
    };

    int last_err = FG_UFS_FW_ERR_NO_MODEM_PART;
    for (unsigned i = 0u; i < 3u; ++i) {
        if (!cands[i]->found) continue;
        res->slots_tried++;
        res->modem_span = 0u;
        res->modem_segs = 0u;
        res->adsp_span = 0u;
        res->adsp_segs = 0u;
        res->wlanmdsp_size = 0u;
        res->matched_entry = -1;
        res->modem_mdt_sha32 = 0u;
        res->modem_sha32 = 0u;
        res->wlanmdsp_sha32 = 0u;
        res->allow_any_signed = 0u;
        fg_zero_bytes((uint8_t *)res->matched_label, sizeof(res->matched_label));
        fg_log(req, "ufs_fw: trying lun ", cands[i]->lun);
        int pas_called = 0;
        int err = fg_try_slot(io, req, &mhdr, cands[i], res, &pas_called);
        if (err == FG_UFS_FW_OK) {
            res->used_fallback_slot = (res->slots_tried > 1u);
            res->status = FG_UFS_FW_OK;
            fg_log(req, "ufs_fw: verified slot ", res->loaded_lun);
            return FG_UFS_FW_OK;
        }
        res->modem_span = 0u;
        res->modem_segs = 0u;
        res->adsp_span = 0u;
        res->adsp_segs = 0u;
        res->wlanmdsp_size = 0u;
        res->matched_entry = -1;
        res->modem_mdt_sha32 = 0u;
        res->modem_sha32 = 0u;
        res->wlanmdsp_sha32 = 0u;
        res->allow_any_signed = 0u;
        fg_zero_bytes((uint8_t *)res->matched_label, sizeof(res->matched_label));
        fg_log(req, "ufs_fw: slot rejected ", (unsigned long)(-err));
        last_err = err;
        /* Never re-enter PAS MEM_SETUP on another slot after PAS has already been touched. */
        if (pas_called) break;
    }

    res->status = last_err;
    return last_err;
}

enum {
    HW_UFS_HCI         = 0x04804000u,
    HW_AP_WDT          = 0x0f017000u,
    HW_AP_WDT_HZ       = 32765u,
    HW_DMA_BASE        = 0xc6600000u, /* Lower FG_WLAN_DMA (wiped on exit) */
    HW_UFS_TRD         = HW_DMA_BASE + 0x00000u,
    HW_UFS_UCD         = HW_DMA_BASE + 0x01000u,
    HW_UFS_EXT4        = HW_DMA_BASE + 0x02000u,
    HW_UFS_GPT         = HW_DMA_BASE + 0x04000u, /* 20 KiB: 0x04000..0x08fff */
    HW_UFS_RUN_BUF     = HW_DMA_BASE + 0x10000u, /* 256 KiB: 0x10000..0x4ffff */
    HW_DMA_WIPE_BYTES  = 0x50000u,
};

#define HW_WLAN_FW_BASE   0xc7000000ull
#define HW_WLAN_FW_BYTES  0x00800000ull
#define HW_PSTORE_BASE    0xaf000000ull
#define HW_PSTORE_BYTES   0x00010000ull
#define HW_PAS_META_BASE  0xc5a00000ull
#define HW_PAS_META_BYTES 0x00008000ull

int fg_ufs_build_mmu_pt(struct FgPtPool *pt, uint64_t img0, uint64_t img1,
                        int dma_cached, const struct FgUfsFwRequest *req)
{
    if (!pt) return -1;
    fg_pt_reset(pt);

    /* 0x00000000..0x3fffffff: Device-nGnRnE (UFSHCI, AP_WDT), non-exec.
     * Everything in 0x40000000..0xffffffff starts unmapped (0) so HYP, fb32, SMEM,
     * IPA, and unused DRAM stay completely inaccessible to speculative fills/fetches. */
    uint64_t run_attr = dma_cached ? FG_MMU_ATTR_WB_DATA : FG_MMU_ATTR_NC_DATA;
    int map_err = 0;
    map_err |= fg_pt_map_range(pt, 0ull, 0x40000000ull, FG_MMU_ATTR_DEV);
    map_err |= fg_pt_map_range(pt, img0, img1, FG_MMU_ATTR_WB_RWX);
    map_err |= fg_pt_map_range(pt, HW_PSTORE_BASE, HW_PSTORE_BASE + HW_PSTORE_BYTES, FG_MMU_ATTR_NC_DATA);
    map_err |= fg_pt_map_range(pt, HW_PAS_META_BASE, HW_PAS_META_BASE + HW_PAS_META_BYTES, FG_MMU_ATTR_NC_DATA);
    map_err |= fg_pt_map_range(pt, HW_DMA_BASE, HW_UFS_RUN_BUF, FG_MMU_ATTR_NC_DATA);
    map_err |= fg_pt_map_range(pt, HW_UFS_RUN_BUF, HW_UFS_RUN_BUF + 0x40000ull, run_attr);
    if (!req || req->want_modem) {
        uint64_t b = (req && req->modem_dst) ? (uint64_t)(uintptr_t)req->modem_dst : FG_MODEM_BASE;
        uint64_t cap = (req && req->modem_dst) ? req->modem_cap : (FG_MODEM_END - FG_MODEM_BASE);
        if (cap) map_err |= fg_pt_map_range(pt, b, b + cap, FG_MMU_ATTR_WB_DATA);
    }
    if (!req || req->want_adsp) {
        uint64_t b = (req && req->adsp_dst) ? (uint64_t)(uintptr_t)req->adsp_dst : FG_ADSP_BASE;
        uint64_t cap = (req && req->adsp_dst) ? req->adsp_cap : (FG_ADSP_END - FG_ADSP_BASE);
        if (cap) map_err |= fg_pt_map_range(pt, b, b + cap, FG_MMU_ATTR_WB_DATA);
    }
    if (!req || req->want_wlanmdsp) {
        map_err |= fg_pt_map_range(pt, HW_WLAN_FW_BASE, HW_WLAN_FW_BASE + HW_WLAN_FW_BYTES, FG_MMU_ATTR_WB_DATA);
        if (req && req->wlanmdsp_dst && req->wlanmdsp_cap) {
            uint64_t b = (uint64_t)(uintptr_t)req->wlanmdsp_dst;
            map_err |= fg_pt_map_range(pt, b, b + req->wlanmdsp_cap, FG_MMU_ATTR_WB_DATA);
        }
    }
    if (req && req->stage_buf && req->stage_cap) {
        uint64_t b = (uint64_t)(uintptr_t)req->stage_buf;
        map_err |= fg_pt_map_range(pt, b, b + req->stage_cap, FG_MMU_ATTR_WB_DATA);
    }
    if (req && req->want_ipa && req->ipa_blob_dst && req->ipa_blob_cap) {
        uint64_t b = (uint64_t)(uintptr_t)req->ipa_blob_dst;
        map_err |= fg_pt_map_range(pt, b, b + req->ipa_blob_cap, FG_MMU_ATTR_WB_DATA);
    }
    return map_err;
}

#ifndef FG_HOST_TEST
/* Bare-metal SM6225 UFSHCI multi-block READ(10) + temporary EL1 cache helper. */
static struct FgPtPool hw_pt __attribute__((aligned(4096)));

static inline void hw_dsb(void) { __asm__ volatile("dsb sy" ::: "memory"); }

static inline uint32_t hw_r32(uint64_t addr)
{
    uint32_t v = *(volatile uint32_t *)(uintptr_t)addr;
    hw_dsb();
    return v;
}

static inline void hw_w32(uint64_t addr, uint32_t v)
{
    hw_dsb();
    *(volatile uint32_t *)(uintptr_t)addr = v;
    hw_dsb();
}

static uint64_t hw_cntfrq(void)
{
    uint64_t v;
    __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(v));
    return v ? v : 19200000ull;
}

static uint64_t hw_cntvct(void)
{
    uint64_t a, b;
    __asm__ volatile("mrs %0, cntvct_el0; mrs %1, cntvct_el0" : "=r"(a), "=r"(b));
    return (((a ^ b) >> 32) & 1ull) ? a : b;
}

static uint64_t hw_current_el(void)
{
    uint64_t el;
    __asm__ volatile("mrs %0, CurrentEL" : "=r"(el));
    return (el >> 2) & 3ull;
}

static void hw_inv_range(uint64_t start, uint64_t end)
{
    for (uint64_t a = start & ~63ull; a < end; a += 64ull) {
        __asm__ volatile("dc ivac, %0" ::"r"(a) : "memory");
    }
    hw_dsb();
}

static void hw_clean_inv_range(uint64_t start, uint64_t end)
{
    for (uint64_t a = start & ~63ull; a < end; a += 64ull) {
        __asm__ volatile("dc civac, %0" ::"r"(a) : "memory");
    }
    hw_dsb();
}

struct HwCacheSaved {
    int el1_mmu_on;
    int icache_only;
    uint64_t sctlr;
    uint64_t mair;
    uint64_t tcr;
    uint64_t ttbr0;
};

struct HwCacheExitRange {
    uint64_t start;
    uint64_t end;
};

struct HwCacheExitArgs {
    uint64_t sctlr;
    uint64_t mair;
    uint64_t tcr;
    uint64_t ttbr0;
    uint64_t count;
    uint64_t reserved;
    struct HwCacheExitRange ranges[8];
};

_Static_assert(offsetof(struct HwCacheExitArgs, sctlr) == 0x00, "HwCacheExitArgs sctlr");
_Static_assert(offsetof(struct HwCacheExitArgs, mair) == 0x08, "HwCacheExitArgs mair");
_Static_assert(offsetof(struct HwCacheExitArgs, tcr) == 0x10, "HwCacheExitArgs tcr");
_Static_assert(offsetof(struct HwCacheExitArgs, ttbr0) == 0x18, "HwCacheExitArgs ttbr0");
_Static_assert(offsetof(struct HwCacheExitArgs, count) == 0x20, "HwCacheExitArgs count");
_Static_assert(offsetof(struct HwCacheExitArgs, ranges) == 0x30, "HwCacheExitArgs ranges");
_Static_assert(sizeof(struct HwCacheExitRange) == 16, "HwCacheExitRange size");

extern void fg_ufs_cache_off(const struct HwCacheExitArgs *args);

static void hw_cache_enter(struct HwCacheSaved *sv, int dma_cached,
                           const struct FgUfsFwRequest *req)
{
    fg_zero_bytes((uint8_t *)sv, sizeof(*sv));
    uint64_t el = hw_current_el();
    if (el != 1ull) {
        uint64_t s2;
        __asm__ volatile("mrs %0, sctlr_el2" : "=r"(s2));
        sv->sctlr = s2;
        sv->icache_only = 1;
        if ((s2 & (1ull << 12)) == 0ull) {
            __asm__ volatile("ic iallu; dsb sy; isb" ::: "memory");
            __asm__ volatile("msr sctlr_el2, %0; isb" :: "r"(s2 | (1ull << 12)) : "memory");
        }
        return;
    }

    uint64_t s1;
    __asm__ volatile("mrs %0, sctlr_el1" : "=r"(s1));
    sv->sctlr = s1;
    if ((s1 & 1ull) != 0ull) return;

    __asm__ volatile("mrs %0, mair_el1" : "=r"(sv->mair));
    __asm__ volatile("mrs %0, tcr_el1" : "=r"(sv->tcr));
    __asm__ volatile("mrs %0, ttbr0_el1" : "=r"(sv->ttbr0));

    extern uint8_t _start[], _image_end[];
    if (fg_ufs_build_mmu_pt(&hw_pt, (uint64_t)_start, (uint64_t)_image_end,
                            dma_cached, req) != 0) {
        return;
    }

    uint64_t mmfr0;
    __asm__ volatile("mrs %0, id_aa64mmfr0_el1" : "=r"(mmfr0));
    uint64_t ips = mmfr0 & 0xfull;
    if (ips > 5ull) ips = 5ull;
    uint64_t tcr = 16ull | (1ull << 8) | (1ull << 10) | (3ull << 12) |
                   (1ull << 23) | (ips << 32) |
                   ((((mmfr0 >> 4) & 0xfull) == 2ull) ? (1ull << 36) : 0ull);

    /* Invalidate every WB-mapped region while C=0 so stale clean lines cannot shadow DRAM. */
    if (!req || req->want_modem) hw_inv_range(FG_MODEM_BASE, FG_MODEM_END);
    if (!req || req->want_adsp) hw_inv_range(FG_ADSP_BASE, FG_ADSP_END);
    if (!req || req->want_wlanmdsp) hw_inv_range(HW_WLAN_FW_BASE, HW_WLAN_FW_BASE + HW_WLAN_FW_BYTES);
    if (req && req->modem_dst && req->modem_cap) {
        uint64_t b = (uint64_t)(uintptr_t)req->modem_dst;
        hw_inv_range(b, b + req->modem_cap);
    }
    if (req && req->adsp_dst && req->adsp_cap) {
        uint64_t b = (uint64_t)(uintptr_t)req->adsp_dst;
        hw_inv_range(b, b + req->adsp_cap);
    }
    if (req && req->wlanmdsp_dst && req->wlanmdsp_cap) {
        uint64_t b = (uint64_t)(uintptr_t)req->wlanmdsp_dst;
        hw_inv_range(b, b + req->wlanmdsp_cap);
    }
    if (req && req->stage_buf && req->stage_cap) {
        uint64_t b = (uint64_t)(uintptr_t)req->stage_buf;
        hw_inv_range(b, b + req->stage_cap);
    }
    if (req && req->want_ipa && req->ipa_blob_dst && req->ipa_blob_cap) {
        uint64_t b = (uint64_t)(uintptr_t)req->ipa_blob_dst;
        hw_inv_range(b, b + req->ipa_blob_cap);
    }
    if (dma_cached) hw_inv_range(HW_UFS_RUN_BUF, HW_UFS_RUN_BUF + 0x40000ull);
    hw_inv_range((uint64_t)_start, (uint64_t)_image_end);
    __asm__ volatile("tlbi vmalle1; ic iallu; dsb sy; isb" ::: "memory");

    __asm__ volatile(
        "msr mair_el1, %0\n"
        "msr tcr_el1, %1\n"
        "msr ttbr0_el1, %2\n"
        "isb\n"
        "msr sctlr_el1, %3\n"
        "isb\n"
        :: "r"(FG_MAIR_VALUE), "r"(tcr), "r"((uint64_t)(uintptr_t)hw_pt.l0),
           "r"(s1 | (1ull << 0) | (1ull << 2) | (1ull << 12))
        : "memory");
    sv->el1_mmu_on = 1;
}

static void hw_push_range(struct HwCacheExitArgs *args, uint64_t start, uint64_t end)
{
    if (start < end && args->count < 8u) {
        args->ranges[args->count].start = start;
        args->ranges[args->count].end = end;
        args->count++;
    }
}

static void hw_cache_exit(const struct HwCacheSaved *sv, const struct FgUfsFwRequest *req,
                          const struct FgUfsFwResult *res, int dma_cached)
{
    if (sv->icache_only) {
        __asm__ volatile("dsb sy; msr sctlr_el2, %0; ic iallu; dsb sy; isb"
                         :: "r"(sv->sctlr) : "memory");
        return;
    }
    if (!sv->el1_mmu_on) return;

    extern uint8_t _start[], _image_end[];
    struct HwCacheExitArgs args;
    fg_zero_bytes((uint8_t *)&args, sizeof(args));
    args.sctlr = sv->sctlr;
    args.mair = sv->mair;
    args.tcr = sv->tcr;
    args.ttbr0 = sv->ttbr0;

    if (res && res->slots_tried > 0u) {
        if (req && req->want_modem) {
            uint64_t b = req->modem_dst ? (uint64_t)(uintptr_t)req->modem_dst : FG_MODEM_BASE;
            uint64_t len = (res->status == FG_UFS_FW_OK && res->slots_tried == 1u && res->modem_span)
                               ? res->modem_span
                               : (req->modem_dst ? req->modem_cap : (FG_MODEM_END - FG_MODEM_BASE));
            hw_push_range(&args, b, b + len);
        }
        if (req && req->want_adsp) {
            uint64_t b = req->adsp_dst ? (uint64_t)(uintptr_t)req->adsp_dst : FG_ADSP_BASE;
            uint64_t len = (res->status == FG_UFS_FW_OK && res->slots_tried == 1u && res->adsp_span)
                               ? res->adsp_span
                               : (req->adsp_dst ? req->adsp_cap : (FG_ADSP_END - FG_ADSP_BASE));
            hw_push_range(&args, b, b + len);
        }
        if (req && req->wlanmdsp_dst && req->wlanmdsp_cap) {
            hw_push_range(&args, HW_WLAN_FW_BASE, HW_WLAN_FW_BASE + HW_WLAN_FW_BYTES);
            uint64_t wb = (uint64_t)(uintptr_t)req->wlanmdsp_dst;
            if (wb < HW_WLAN_FW_BASE || wb + req->wlanmdsp_cap > HW_WLAN_FW_BASE + HW_WLAN_FW_BYTES) {
                hw_push_range(&args, wb, wb + req->wlanmdsp_cap);
            }
        }
        if (req && req->stage_buf && req->stage_cap) {
            uint64_t sb = (uint64_t)(uintptr_t)req->stage_buf;
            hw_push_range(&args, sb, sb + req->stage_cap);
        }
        if (req && req->want_ipa && req->ipa_blob_dst && req->ipa_blob_cap) {
            uint64_t ib = (uint64_t)(uintptr_t)req->ipa_blob_dst;
            hw_push_range(&args, ib, ib + req->ipa_blob_cap);
        }
    }
    if (dma_cached) hw_push_range(&args, HW_UFS_RUN_BUF, HW_UFS_RUN_BUF + 0x40000ull);
    /* Always flush loader code/data/stack last in register-only asm after SCTLR_EL1.C=0. */
    hw_push_range(&args, (uint64_t)_start, (uint64_t)_image_end);

    fg_ufs_cache_off(&args);
}

struct HwUfsCtx {
    int dma_cached;
    int wdt_armed;
};

/* Whoever armed it: the loader does first (loader.c wdt_arm). */
static void hw_wdt_pet(void *vctx)
{
    (void)vctx;
    hw_w32(HW_AP_WDT + 4u, 1u);
}

static int hw_ufs_read_blocks(void *vctx, uint32_t lun, uint32_t lba,
                              uint32_t count, void *dst)
{
    struct HwUfsCtx *c = (struct HwUfsCtx *)vctx;
    if (count == 0u || count > FG_UFS_RUN_BLOCKS || !dst) return -1;
    if (hw_r32(HW_UFS_HCI + 0x58u) & 1u) return -2;

    uint32_t bytes = count * FG_UFS_BLOCK_SIZE;
    uint64_t buf_pa = (uint64_t)(uintptr_t)dst;
    if (c && c->dma_cached) hw_clean_inv_range(buf_pa, buf_pa + bytes);

    volatile uint32_t *trd = (volatile uint32_t *)(uintptr_t)HW_UFS_TRD;
    volatile uint8_t *ucd = (volatile uint8_t *)(uintptr_t)HW_UFS_UCD;
    volatile uint32_t *prdt = (volatile uint32_t *)(uintptr_t)(HW_UFS_UCD + 1024u);

    for (unsigned i = 0u; i < (2u * FG_UFS_BLOCK_SIZE) / 4u; ++i) trd[i] = 0u;
    trd[0] = 0x15000000u; /* DD=2 (read), CT=1 (UFS), INT=1 */
    trd[2] = 15u;
    trd[4] = HW_UFS_UCD;
    trd[6] = (128u << 16) | 128u;
    trd[7] = (256u << 16) | 1u;

    ucd[0] = 1u;
    ucd[1] = 0x40u; /* R=1, W=0 */
    ucd[2] = (uint8_t)lun;
    ucd[12] = (uint8_t)(bytes >> 24);
    ucd[13] = (uint8_t)(bytes >> 16);
    ucd[14] = (uint8_t)(bytes >> 8);
    ucd[15] = (uint8_t)bytes;
    ucd[16] = 0x28u; /* SCSI READ(10) - read-only */
    ucd[18] = (uint8_t)(lba >> 24);
    ucd[19] = (uint8_t)(lba >> 16);
    ucd[20] = (uint8_t)(lba >> 8);
    ucd[21] = (uint8_t)lba;
    ucd[23] = (uint8_t)(count >> 8);
    ucd[24] = (uint8_t)(count & 0xffu);

    prdt[0] = (uint32_t)(buf_pa & 0xffffffffull);
    prdt[1] = (uint32_t)(buf_pa >> 32);
    prdt[2] = 0u;
    prdt[3] = bytes - 1u;

    hw_dsb();
    hw_w32(HW_UFS_HCI + 0x58u, 1u);

    uint64_t hz = hw_cntfrq();
    uint64_t deadline = hw_cntvct() + 2ull * hz;
    while (hw_r32(HW_UFS_HCI + 0x58u) & 1u) {
        if (hw_cntvct() >= deadline) return -3;
    }
    hw_dsb();
    if (c && c->dma_cached) hw_inv_range(buf_pa, buf_pa + bytes);

    int ok = (trd[2] & 15u) == 0u && ucd[512] == 0x21u && ucd[518] == 0u && ucd[519] == 0u;
    return ok ? 0 : -4;
}

int fg_ufs_hw_load_firmware(const struct FgUfsFwRequest *req,
                            struct FgUfsFwResult *res)
{
    if (!req || !res) return FG_UFS_FW_ERR_ARGS;
    fg_zero_bytes((uint8_t *)res, sizeof(*res));

    uint32_t hcs = hw_r32(HW_UFS_HCI + 0x30u);
    uint32_t dbr = hw_r32(HW_UFS_HCI + 0x58u);
    if ((hcs & 3u) != 3u || dbr != 0u) {
        res->status = FG_UFS_FW_ERR_UFS_READY;
        return res->status;
    }

    struct HwUfsCtx ctx = {0};
    if (hw_r32(HW_AP_WDT + 8u) == 0u) {
        hw_w32(HW_AP_WDT + 4u, 1u);
        hw_w32(HW_AP_WDT + 16u, 8u * HW_AP_WDT_HZ);
        hw_w32(HW_AP_WDT + 20u, 12u * HW_AP_WDT_HZ);
        hw_w32(HW_AP_WDT + 8u, 1u);
        ctx.wdt_armed = (hw_r32(HW_AP_WDT + 8u) & 1u) != 0u;
    }

    uint32_t old_base = hw_r32(HW_UFS_HCI + 0x50u);
    uint32_t old_high = hw_r32(HW_UFS_HCI + 0x54u);
    uint32_t old_run = hw_r32(HW_UFS_HCI + 0x60u);
    hw_w32(HW_UFS_HCI + 0x60u, 0u);
    hw_w32(HW_UFS_HCI + 0x50u, HW_UFS_TRD);
    hw_w32(HW_UFS_HCI + 0x54u, 0u);
    hw_w32(HW_UFS_HCI + 0x60u, 1u);

    struct HwCacheSaved saved;
    ctx.dma_cached = (hw_current_el() == 1ull);
    hw_cache_enter(&saved, ctx.dma_cached, req);
    ctx.dma_cached = saved.el1_mmu_on;

    struct FgUfsFwIo io = {
        .read_blocks = hw_ufs_read_blocks,
        .pet_wdt = hw_wdt_pet,
        .ctx = &ctx,
        .run_buf = (uint8_t *)(uintptr_t)HW_UFS_RUN_BUF,
        .ext4_scratch = (uint8_t *)(uintptr_t)HW_UFS_EXT4,
        .gpt_buf = (uint8_t *)(uintptr_t)HW_UFS_GPT,
    };
    int rc = fg_ufs_load_firmware(&io, req, res);

    hw_cache_exit(&saved, req, res, ctx.dma_cached);

    if (hw_r32(HW_UFS_HCI + 0x58u) == 0u) {
        hw_w32(HW_UFS_HCI + 0x60u, 0u);
        hw_w32(HW_UFS_HCI + 0x50u, old_base);
        hw_w32(HW_UFS_HCI + 0x54u, old_high);
        hw_w32(HW_UFS_HCI + 0x60u, old_run);
    }
    if (ctx.wdt_armed) hw_w32(HW_AP_WDT + 8u, 0u);

    fg_zero_bytes((uint8_t *)(uintptr_t)HW_DMA_BASE, HW_DMA_WIPE_BYTES);
    hw_dsb();
    return rc;
}
#endif
