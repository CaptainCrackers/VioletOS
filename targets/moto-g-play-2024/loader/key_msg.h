/* Messages of the phone's KeyMint and Gatekeeper application (keymaster64).
 *
 * A request is [command u32 LE][CBOR map]; a reply is [status i32 LE]
 * [length u32 LE][CBOR map]. The layouts follow what the stock
 * libqtikeymint.so and libgatekeeper send. Pure code with no hardware access,
 * so ../test_key_msg.c runs it on the host. */
#pragma once
#include <stdint.h>

enum {
    KM_GET_VERSION  = 0x00000200u,
    KM_SET_VERSION  = 0x00000207u,
    KM_DATE_SUPPORT = 0x00000215u,
    KM_CONFIGURE    = 0x00002116u,
    KM_GENERATE_KEY = 0x00003108u,
    KM_BEGIN        = 0x0000310fu,
    KM_FINISH       = 0x00003112u,
    KM_HAL_VERSION  = 0x00003121u,
    GK_ENROLL       = 0x00021001u,
    GK_VERIFY       = 0x00021002u,

    /* Map keys. */
    KEY_UID = 0x03, KEY_CHALLENGE = 0x04, KEY_HANDLE = 0x06, KEY_NEW_PASSWORD = 0x08,
    KEY_PASSWORD = 0x09, KEY_INTEGER = 0x0b, KEY_TOKEN_MAC = 0x10,
    KEY_PARAM_COUNT = 0x16, KEY_BLOB = 0x17, KEY_OPERATION = 0x22, KEY_INPUT = 0x23,
    KEY_OUTPUT = 0x24, KEY_ATTEST = 0x33, KEY_NOT_BEFORE = 0x34, KEY_NOT_AFTER = 0x35,
    KEY_ISSUER = 0x36,

    /* Android KeyMint tags (type << 28 | number) and the values used here. */
    TAG_PURPOSE = 0x20000001, TAG_ALGORITHM = 0x10000002, TAG_KEY_SIZE = 0x30000003,
    TAG_DIGEST = 0x20000005, TAG_MIN_MAC_LENGTH = 0x30000008,
    TAG_NO_AUTH_REQUIRED = 0x700001f7, TAG_MAC_LENGTH = 0x300003eb,
    TAG_OS_VERSION = 0x300002c1, TAG_OS_PATCHLEVEL = 0x300002c2, TAG_VENDOR_PATCHLEVEL = 0x300002ce,
    TAG_MIN_SECONDS_BETWEEN_OPS = 0x30000193, TAG_MAX_USES_PER_BOOT = 0x30000194,
    PURPOSE_SIGN = 2, ALGORITHM_HMAC = 128, DIGEST_SHA_2_256 = 4,
};

/* ---- Writing. `bad` sticks once anything does not fit. ---- */
struct km_out {
    uint8_t *buf;
    uint32_t cap, len;
    int bad;
};

static inline void km_byte(struct km_out *o, uint8_t b) {
    if (o->len >= o->cap) { o->bad = 1; return; }
    o->buf[o->len++] = b;
}

static inline void km_head(struct km_out *o, uint8_t major, uint64_t v) {
    uint32_t extra = v < 24u ? 0u : v <= 0xffu ? 1u : v <= 0xffffu ? 2u : v <= 0xffffffffu ? 4u : 8u;
    uint8_t info = extra == 0u ? (uint8_t)v : extra == 1u ? 24u : extra == 2u ? 25u : extra == 4u ? 26u : 27u;
    km_byte(o, (uint8_t)(major << 5) | info);
    while (extra--) km_byte(o, (uint8_t)(v >> (extra * 8u)));
}

static inline void km_start(struct km_out *o, uint8_t *buf, uint32_t cap, uint32_t command, uint32_t pairs) {
    o->buf = buf; o->cap = cap; o->len = 0; o->bad = 0;
    for (uint32_t i = 0; i < 4u; ++i) km_byte(o, (uint8_t)(command >> (i * 8u)));
    km_head(o, 5u, pairs);
}

static inline void km_uint(struct km_out *o, uint32_t key, uint64_t v) {
    km_head(o, 0u, key);
    km_head(o, 0u, v);
}

static inline void km_true(struct km_out *o, uint32_t key) {
    km_head(o, 0u, key);
    km_byte(o, 0xf5u);
}

static inline void km_bytes(struct km_out *o, uint32_t key, const uint8_t *p, uint32_t n) {
    km_head(o, 0u, key);
    km_head(o, 2u, n);
    for (uint32_t i = 0; i < n; ++i) km_byte(o, p[i]);
}

static inline void km_tm(struct km_out *o, uint32_t key, const uint16_t tm[9]) {
    km_head(o, 0u, key);
    km_head(o, 4u, 9u);
    for (uint32_t i = 0; i < 9u; ++i) km_head(o, 0u, tm[i]);
}

/* A 256-bit HMAC-SHA256 key that never leaves the secure world in the clear.
 * Deliberately without rollback resistance or a use limit: those are the tags
 * that make the application write to secure storage. `limit` may add one that
 * it keeps in memory (seconds between uses, or uses per boot); 0 for none. */
static inline void km_generate(struct km_out *o, uint8_t *buf, uint32_t cap, uint32_t limit, uint32_t amount) {
    static const uint16_t from[9] = {0, 0, 0, 1, 0, 100, 6, 0, 0};       /* 2000-01-01 */
    static const uint16_t until[9] = {59, 59, 23, 31, 11, 149, 5, 364, 0}; /* 2049-12-31 */
    km_start(o, buf, cap, KM_GENERATE_KEY, limit ? 11u : 10u);
    km_uint(o, KEY_PARAM_COUNT, limit ? 7u : 6u);
    km_uint(o, TAG_PURPOSE, PURPOSE_SIGN);
    km_uint(o, TAG_ALGORITHM, ALGORITHM_HMAC);
    km_uint(o, TAG_KEY_SIZE, 256u);
    km_uint(o, TAG_DIGEST, DIGEST_SHA_2_256);
    km_uint(o, TAG_MIN_MAC_LENGTH, 256u);
    km_true(o, TAG_NO_AUTH_REQUIRED);
    if (limit) km_uint(o, limit, amount);
    /* No attestation, but the stock library always sends the empty fields. */
    km_head(o, 0u, KEY_ATTEST);
    km_head(o, 5u, 3u);
    km_bytes(o, KEY_BLOB, buf, 0u);
    km_uint(o, KEY_PARAM_COUNT, 0u);
    km_bytes(o, KEY_ISSUER, buf, 0u);
    km_tm(o, KEY_NOT_BEFORE, from);
    km_tm(o, KEY_NOT_AFTER, until);
}

static inline void km_begin(struct km_out *o, uint8_t *buf, uint32_t cap, const uint8_t *blob, uint32_t n) {
    km_start(o, buf, cap, KM_BEGIN, 5u);
    km_uint(o, KEY_PARAM_COUNT, 3u);
    km_uint(o, TAG_DIGEST, DIGEST_SHA_2_256);
    km_uint(o, TAG_MAC_LENGTH, 256u);
    km_uint(o, TAG_PURPOSE, PURPOSE_SIGN);
    km_bytes(o, KEY_BLOB, blob, n);
}

static inline void km_finish(struct km_out *o, uint8_t *buf, uint32_t cap, uint64_t operation,
                             const uint8_t *in, uint32_t n) {
    km_start(o, buf, cap, KM_FINISH, 2u);
    km_uint(o, KEY_OPERATION, operation);
    km_bytes(o, KEY_INPUT, in, n);
}

static inline void km_hal_version(struct km_out *o, uint8_t *buf, uint32_t cap) {
    km_start(o, buf, cap, KM_HAL_VERSION, 1u);
    km_uint(o, KEY_INTEGER, 200u); /* KeyMint 2 */
}

/* The system's version and patch dates. No key is made before this, and every
 * key is bound to these values: they must not change between images. */
static inline void km_configure(struct km_out *o, uint8_t *buf, uint32_t cap, uint32_t version,
                                uint32_t patch, uint32_t vendor_patch) {
    km_start(o, buf, cap, KM_CONFIGURE, 4u);
    km_uint(o, KEY_PARAM_COUNT, 3u);
    km_uint(o, TAG_OS_VERSION, version);
    km_uint(o, TAG_OS_PATCHLEVEL, patch);
    km_uint(o, TAG_VENDOR_PATCHLEVEL, vendor_patch);
}

static inline void gk_enroll(struct km_out *o, uint8_t *buf, uint32_t cap, uint32_t uid,
                             const uint8_t *password, uint32_t n) {
    km_start(o, buf, cap, GK_ENROLL, 2u);
    km_uint(o, KEY_UID, uid);
    km_bytes(o, KEY_NEW_PASSWORD, password, n);
}

static inline void gk_verify(struct km_out *o, uint8_t *buf, uint32_t cap, uint32_t uid, uint64_t challenge,
                             const uint8_t *handle, uint32_t hn, const uint8_t *password, uint32_t pn) {
    km_start(o, buf, cap, GK_VERIFY, 4u);
    km_uint(o, KEY_UID, uid);
    km_uint(o, KEY_CHALLENGE, challenge);
    km_bytes(o, KEY_HANDLE, handle, hn);
    km_bytes(o, KEY_PASSWORD, password, pn);
}

/* ---- Reading. Every length is checked against what is left. ---- */
static inline int km_read_head(const uint8_t *p, uint32_t n, uint32_t *at, uint8_t *major, uint64_t *v) {
    if (*at >= n) return -1;
    uint8_t b = p[(*at)++], info = b & 31u;
    *major = b >> 5;
    if (info < 24u) { *v = info; return 0; }
    if (info > 27u) return -1;
    uint32_t extra = 1u << (info - 24u);
    if (extra > n - *at) return -1;
    *v = 0;
    while (extra--) *v = (*v << 8) | p[(*at)++];
    return 0;
}

static inline int km_skip(const uint8_t *p, uint32_t n, uint32_t *at, int depth) {
    uint8_t major;
    uint64_t v;
    if (depth > 6 || km_read_head(p, n, at, &major, &v)) return -1;
    if (major == 2u || major == 3u) {
        if (v > n - *at) return -1;
        *at += (uint32_t)v;
    } else if (major == 4u || major == 5u) {
        if (v > n) return -1;
        for (uint64_t i = 0; i < v * (major - 3u); ++i)
            if (km_skip(p, n, at, depth + 1)) return -1;
    } else if (major == 6u) {
        return km_skip(p, n, at, depth + 1);
    }
    return 0;
}

/* Finds `key` in the reply map `p`. For a byte string, *value is its length
 * and *off where it starts; for a number, *value is the number. 0 if found. */
static inline int km_find(const uint8_t *p, uint32_t n, uint32_t key, uint8_t want, uint64_t *value, uint32_t *off) {
    uint32_t at = 0;
    uint8_t major;
    uint64_t pairs, k, v;
    if (km_read_head(p, n, &at, &major, &pairs) || major != 5u) return -1;
    if (pairs > n) return -1;
    for (uint64_t i = 0; i < pairs; ++i) {
        if (km_read_head(p, n, &at, &major, &k)) return -1;
        if (major != 0u || k != key) {
            /* A map key may itself be a negative number, which is one head. */
            if (major > 1u || km_skip(p, n, &at, 0)) return -1;
            continue;
        }
        if (km_read_head(p, n, &at, &major, &v) || major != want) return -1;
        if (want == 2u && v > n - at) return -1;
        *value = v;
        if (off) *off = at;
        return 0;
    }
    return -1;
}

static inline int km_same(const uint8_t *a, const uint8_t *b, uint32_t n) {
    uint8_t d = 0;
    for (uint32_t i = 0; i < n; ++i) d |= a[i] ^ b[i];
    return d == 0;
}
