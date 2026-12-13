/* Freestanding UFS / ext4 Qualcomm firmware loader with pinned SHA-256 verification.
 *
 * Loads wlanmdsp.mbn, adsp.{mdt,bNN}, and modem.{mdt,bNN} directly from the
 * active slot's UFS `modem_{a,b}` (NON-HLOS.bin) ext4 `/image/` directory,
 * verifies ELF/MBN structure and SHA-256 digests against a pinned FGFW1
 * manifest, and stages verified segments straight into DRAM targets without
 * staging intermediate copies in APPS_PA.
 */
#pragma once

#include <stddef.h>
#include <stdint.h>
#include "fg_mmu.h"

#define FG_FW_MANIFEST_MAGIC 0x57464746u /* "FGFW" */
#define FG_FW_MANIFEST_VERSION 1u
#define FG_FW_MANIFEST_MAX_ENTRIES 16u
#define FG_FW_FLAG_ALLOW_ANY_SIGNED 1u

#define FG_UFS_BLOCK_SIZE 4096u
#define FG_UFS_RUN_BLOCKS 64u /* 256 KiB per PRDT entry (<= 18-bit UFSHCI PRD limit) */
#define FG_UFS_MAX_SEGS 40u

#define FG_MODEM_BASE 0x4ab00000u
#define FG_MODEM_END  0x51400000u
#define FG_MODEM_MDT_SIZE 9100u
#define FG_MODEM_MAX_SEGS 32u
#define FG_MODEM_PERIPH 4u

#define FG_ADSP_BASE 0x53800000u
#define FG_ADSP_END  0x55600000u
#define FG_ADSP_MDT_SIZE 9580u
#define FG_ADSP_MAX_SEGS 37u
#define FG_ADSP_PERIPH 1u

#define FG_IPA_FW_BASE 0x55600000u
#define FG_IPA_FW_LIMIT 0x00010000u
#define FG_IPA_PAS_ID 15u
#define FG_IPA_MAX_SEGS 16u
#define FG_IPA_BLOB_MAGIC 0x46415049u /* "IPAF" */

enum {
    FG_UFS_FW_OK = 0,
    FG_UFS_FW_ERR_ARGS = -1,
    FG_UFS_FW_ERR_MANIFEST = -2,
    FG_UFS_FW_ERR_UFS_READY = -3,
    FG_UFS_FW_ERR_NO_MODEM_PART = -4,
    FG_UFS_FW_ERR_EXT4_MOUNT = -5,
    FG_UFS_FW_ERR_IMAGE_DIR = -6,
    FG_UFS_FW_ERR_WLANMDSP = -7,
    FG_UFS_FW_ERR_MDT = -8,
    FG_UFS_FW_ERR_ALLOWLIST = -9,
    FG_UFS_FW_ERR_PAS_PREPARE = -10,
    FG_UFS_FW_ERR_ADSP_LOAD = -11,
    FG_UFS_FW_ERR_MODEM_LOAD = -12,
    FG_UFS_FW_ERR_HASH_MISMATCH = -13,
};

struct FgFwManifestEntry {
    uint8_t label[16];
    uint8_t modem_mdt_sha256[32];
    uint8_t modem_sha256[32];
    uint8_t adsp_mdt_sha256[32];
    uint8_t adsp_sha256[32];
    uint8_t wlanmdsp_sha256[32];
    uint32_t wlanmdsp_size;
    uint32_t flags;
};

struct FgFwManifestHeader {
    uint32_t magic;
    uint32_t version;
    uint32_t count;
    uint32_t flags;
};

struct FgDspSeg {
    uint32_t paddr;
    uint32_t memsz;
    uint32_t filesz;
    uint32_t file_index;
};

struct FgDspLayout {
    uint32_t magic;
    uint32_t base;
    uint32_t end;
    uint32_t span;
    uint32_t mdt_size;
    uint32_t num_segs;
    struct FgDspSeg segs[FG_UFS_MAX_SEGS];
};

struct FgUfsFwPart {
    uint32_t lun;
    uint32_t first_lba;
    uint64_t bytes;
    uint8_t type_guid[16];
    uint8_t slot_attr;
    int found;
    int inactive_guid;
};

struct FgUfsFwSlots {
    struct FgUfsFwPart boot_a;
    struct FgUfsFwPart boot_b;
    struct FgUfsFwPart modem_a;
    struct FgUfsFwPart modem_b;
    struct FgUfsFwPart modem_plain;
    int prefer_b;
};

/**
 * Block-read backend (`4096 B` LBAs). Must read `count` (`1..FG_UFS_RUN_BLOCKS`)
 * contiguous blocks into `dst` (cache-coherent for CPU access on return).
 * Returns 0 on success, negative on failure.
 */
typedef int (*fg_ufs_read_blocks_fn)(void *ctx, uint32_t lun, uint32_t lba,
                                     uint32_t count, void *dst);

/** Optional watchdog pet callback invoked between large transfers. */
typedef void (*fg_ufs_pet_fn)(void *ctx);

/** Logger callback matching loader's `logx(tag, val)`. */
typedef void (*fg_ufs_log_fn)(const char *tag, unsigned long value);

/**
 * Optional PAS prepare callback invoked AFTER metadata + wlanmdsp verification
 * and BEFORE writing segment payloads to `[base, base + span)`.
 * Returns 0 on success, non-zero on error.
 */
typedef int (*fg_ufs_pas_prepare_fn)(void *ctx, uint32_t peripheral,
                                     const uint8_t *mdt, uint32_t mdt_size,
                                     uint32_t base, uint32_t span);

struct FgUfsFwIo {
    fg_ufs_read_blocks_fn read_blocks;
    fg_ufs_pet_fn pet_wdt;
    void *ctx;
    uint8_t *run_buf;      /* FG_UFS_RUN_BLOCKS * 4096 bytes (256 KiB) */
    uint8_t *ext4_scratch; /* 8 KiB ext4 metadata scratch */
    uint8_t *gpt_buf;      /* 20 KiB GPT scan buffer (4 KiB hdr + 16 KiB entries) */
};

struct FgUfsFwRequest {
    const uint8_t *manifest;
    uint32_t manifest_bytes;

    uint8_t *wlanmdsp_dst;
    uint32_t wlanmdsp_cap;

    uint8_t *modem_dst; /* NULL -> write directly to physical segment PA */
    uint32_t modem_cap; /* ignored when modem_dst == NULL; used to check PA bounds on host */

    uint8_t *adsp_dst;  /* NULL -> write directly to physical segment PA */
    uint32_t adsp_cap;

    uint8_t *ipa_blob_dst; /* Optional buffer for packed "IPAF" blob from image/ipa_fws.* */
    uint32_t ipa_blob_cap;

    uint8_t *stage_buf; /* Optional scratch staging (e.g. APPS_PA 96 MiB) so full */
    uint32_t stage_cap; /* FGFW1 SHA-256 verification completes BEFORE pas_prepare(). */

    fg_ufs_pas_prepare_fn pas_prepare;
    void *pas_ctx;

    const uint8_t *image_stamp; /* Optional: the running image's 40-byte FGIMAGE1 stamp */

    fg_ufs_log_fn log;
    int want_modem;
    int want_adsp;
    int want_wlanmdsp;
    int want_ipa;
};

struct FgUfsFwResult {
    int status;
    uint32_t loaded_lun;
    uint32_t slots_tried;
    int matched_entry;
    int used_fallback_slot;
    uint32_t wlanmdsp_size;
    uint32_t ipa_blob_size;
    uint32_t modem_span;
    uint32_t modem_segs;
    uint32_t adsp_span;
    uint32_t adsp_segs;
    uint32_t modem_mdt_sha32;
    uint32_t modem_sha32;
    uint32_t wlanmdsp_sha32;
    uint8_t allow_any_signed;
    uint8_t slot_trial; /* image_stamp is in the active boot slot, not marked successful; kept on any status */
    char matched_label[16];
    uint8_t modem_mdt_head[FG_MODEM_MDT_SIZE];
    uint8_t adsp_mdt_head[FG_ADSP_MDT_SIZE];
};

/** Parse and validate `FGFW1` manifest blob. Returns 0 on valid header & size. */
int fg_fw_manifest_validate(const uint8_t *blob, uint32_t len,
                            struct FgFwManifestHeader *hdr_out);

/** Read entry `idx` from a validated `FGFW1` manifest blob. */
int fg_fw_manifest_entry(const uint8_t *blob, uint32_t len, uint32_t idx,
                         struct FgFwManifestEntry *out);

/** Validate ELF32 Hexagon MDT and populate sorted segment layout (`MPSS`/`ADSP`). */
int fg_dsp_parse_mdt(const uint8_t *mdt, uint32_t mdt_len, int is_adsp,
                     struct FgDspLayout *out);

/** Compute canonical `MPSS`/`ADSP` bundle header + segment table size & bytes. */
uint32_t fg_dsp_encode_bundle_header(const struct FgDspLayout *layout,
                                     uint8_t *out, uint32_t cap);

/** Scan UFS LUN 0..5 GPTs and determine active-slot modem order. */
int fg_ufs_scan_slots(const struct FgUfsFwIo *io, struct FgUfsFwSlots *out);

/**
 * Load & strictly verify firmware from active/fallback `modem_{a,b}` ext4 `/image/`.
 * Zeroes partially loaded buffers and fails closed on any tamper/mismatch.
 */
int fg_ufs_load_firmware(const struct FgUfsFwIo *io,
                         const struct FgUfsFwRequest *req,
                         struct FgUfsFwResult *res);

/** Build isolated L1/L2/L3 identity page tables for bare-metal UFS firmware load. */
int fg_ufs_build_mmu_pt(struct FgPtPool *pt, uint64_t img0, uint64_t img1,
                        int dma_cached, const struct FgUfsFwRequest *req);

#ifndef FG_HOST_TEST
/**
 * Bare-metal hardware entrypoint: initializes temporary UFS DMA + early EL1
 * cacheable DRAM mapping (with strict DMA clean/invalidate maintenance),
 * runs `fg_ufs_load_firmware()`, cleans D-cache, disables temporary MMU/D-cache
 * cleanly, and zeroes temporary DMA scratch before returning.
 */
int fg_ufs_hw_load_firmware(const struct FgUfsFwRequest *req,
                            struct FgUfsFwResult *res);
#endif
