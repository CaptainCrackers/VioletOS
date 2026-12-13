/* Can VioletOS keep a key in this phone's secure world? (build.py --key-probe)
 *
 * Runs once in the EL1 loader, before seL4, from a `fastboot boot` RAM trial.
 * It asks the resident keymaster64 application for an HMAC key, uses it, and
 * prints the wrapped key to the RAM log. A second image, built with
 * --key-probe-saved and that log, checks after a real restart that the same
 * wrapped key still gives the same answer, and that an altered one is refused.
 * It then does the same for a Gatekeeper password handle and its wrong guesses.
 *
 * Nothing is written to storage: this file has no UFS code, the RPMB listener
 * it answers with is fp_probe.c's stub, which refuses, the file listener is
 * RAM, and Storage in this image never opens the disk (ufs.rs, no_disk).
 * The key and password are for this test alone, so the log may show them. */

#define FP_PROBE_LIBRARY /* the QSEE calls and listeners, without the fingerprint probe */
#pragma clang diagnostic ignored "-Wunused-function"
#include "fp_probe.c"
#include "key_msg.h"
#include "key_probe_saved.h" /* written by build.py; empty arrays for the first run */

enum {
    /* One buffer as stock sends it: the request, then the reply. */
    KP_REQ = FP_SHM_REQ_BUF,
    KP_REQ_CAP = 0x4000u,
    KP_RSP = KP_REQ + KP_REQ_CAP,
    KP_RSP_CAP = 0x6000u,
    KP_UID = 9999u, /* the fingerprint service's own Gatekeeper user, never Android's 0 */
};

static uint8_t kp_req[KP_REQ_CAP];
static uint8_t kp_rsp[KP_RSP_CAP];
static uint8_t kp_blob[4096];
static uint8_t kp_handle[256];

static void kp_hex(const char *label, const uint8_t *p, uint32_t n) {
    static const char digit[] = "0123456789abcdef";
    char line[65];
    for (uint32_t at = 0; at < n; at += 32u) {
        uint32_t k = 0;
        for (uint32_t i = at; i < n && i < at + 32u; ++i) {
            line[k++] = digit[p[i] >> 4];
            line[k++] = digit[p[i] & 15u];
        }
        line[k] = '\0';
        g_logs(label);
        g_logs(line);
        g_logs("\n");
    }
}

static void kp_verdict(const char *what, int ok) {
    g_logs(ok ? "kp: PASS " : "kp: FAIL ");
    g_logs(what);
    g_logs("\n");
}

/* Sends one message. Returns the application's status and the reply map in
 * kp_rsp, or -9999 if the call itself failed. */
static int32_t kp_send(uint32_t app, const char *name, const uint8_t *req, uint32_t len, uint32_t *map_len) {
    struct qsee_res res = {0};
    *map_len = 0;
    if (!len || len > KP_REQ_CAP) return -9999;
    fp_zero(KP_REQ, KP_REQ_CAP);
    fp_zero(KP_RSP, KP_RSP_CAP);
    fp_copy(KP_REQ, req, len);
    uint32_t rpmb = g_lis_rpmb_hits, files = g_lis_gpfs_hits;
    qsee_app_send_buf(app, KP_REQ, len, KP_RSP, KP_RSP_CAP, 0, 0, 0, &res);
    fp_fence();
    int32_t status = (int32_t)fp_r32(KP_RSP);
    uint32_t n = fp_r32(KP_RSP + 4u);
    g_logs("kp: ");
    g_logs(name);
    g_logx(" status ", (uint32_t)status);
    if (g_lis_rpmb_hits != rpmb) g_logx("kp:   asked for RPMB (refused) x", g_lis_rpmb_hits - rpmb);
    if (g_lis_gpfs_hits != files) g_logx("kp:   asked for a file (RAM) x", g_lis_gpfs_hits - files);
    if (res.smc_ret || res.result) {
        g_logx("kp:   call failed ", (res.smc_ret << 32) | (res.result & 0xffffffffu));
        return -9999;
    }
    if (n > KP_RSP_CAP - 8u) n = 0;
    for (uint32_t i = 0; i < n; ++i) kp_rsp[i] = *(const volatile uint8_t *)(uintptr_t)(KP_RSP + 8u + i);
    *map_len = n;
    return status;
}

/* HMAC-SHA256 of `message` under the wrapped key. 0 if `mac` was filled. */
static int32_t kp_sign(uint32_t app, const uint8_t *blob, uint32_t blob_len, const char *message, uint8_t mac[32]) {
    struct km_out o;
    uint32_t n, at, len = 0;
    uint64_t operation, size;
    km_begin(&o, kp_req, sizeof(kp_req), blob, blob_len);
    if (o.bad) return -9998;
    int32_t st = kp_send(app, "begin", kp_req, o.len, &n);
    if (st) return st;
    if (km_find(kp_rsp, n, KEY_OPERATION, 0u, &operation, 0)) return -9997;
    while (message[len]) ++len;
    km_finish(&o, kp_req, sizeof(kp_req), operation, (const uint8_t *)message, len);
    st = kp_send(app, "finish", kp_req, o.len, &n);
    if (st) return st;
    if (km_find(kp_rsp, n, KEY_OUTPUT, 2u, &size, &at) || size != 32u) return -9996;
    for (uint32_t i = 0; i < 32u; ++i) mac[i] = kp_rsp[at + i];
    return 0;
}

static uint32_t kp_take(uint32_t map_len, uint32_t key, uint8_t *dst, uint32_t cap) {
    uint64_t size;
    uint32_t at;
    if (km_find(kp_rsp, map_len, key, 2u, &size, &at) || !size || size > cap) return 0;
    for (uint32_t i = 0; i < size; ++i) dst[i] = kp_rsp[at + i];
    return (uint32_t)size;
}

/* The application itself said no (a failed call or a bad reply is not a no). */
static int kp_said_no(int32_t st) { return st != 0 && st > -9990; }

static const char KP_MESSAGE[] = "VioletOS storage key trial";

static void kp_key_trial(uint32_t app) {
    struct km_out o;
    uint32_t n, blob_len = sizeof(kp_saved_blob) - 1u;
    uint8_t mac[32], again[32], other[32];
    int saved = blob_len != 0u && blob_len <= sizeof(kp_blob);

    if (saved) {
        for (uint32_t i = 0; i < blob_len; ++i) kp_blob[i] = kp_saved_blob[i];
        g_logs("kp: using the key saved before the restart\n");
    } else {
        km_generate(&o, kp_req, sizeof(kp_req), 0u, 0u);
        int32_t st = kp_send(app, "generate", kp_req, o.len, &n);
        blob_len = st ? 0u : kp_take(n, KEY_BLOB, kp_blob, sizeof(kp_blob));
        kp_verdict("secure world made a key", blob_len != 0u);
        if (!blob_len) {
            if (!st) kp_hex("kp: reply ", kp_rsp, n < 256u ? n : 256u);
            return;
        }
        g_logx("kp: blob_len ", blob_len);
        kp_hex("kp: blob ", kp_blob, blob_len);
    }

    int32_t st = kp_sign(app, kp_blob, blob_len, KP_MESSAGE, mac);
    kp_verdict("key answers", st == 0);
    if (st) return;
    kp_hex("kp: mac ", mac, 32u);
    if (saved) kp_verdict("same answer as before the restart",
                          sizeof(kp_saved_mac) - 1u == 32u && km_same(mac, kp_saved_mac, 32u));
    kp_verdict("same answer twice",
               kp_sign(app, kp_blob, blob_len, KP_MESSAGE, again) == 0 && km_same(mac, again, 32u));
    kp_verdict("another message, another answer",
               kp_sign(app, kp_blob, blob_len, "VioletOS storage key trial 2", other) == 0 && !km_same(mac, other, 32u));

    /* One flipped bit in the middle, then at the end: both must be refused,
     * by the application's own status and not by a failed call. */
    uint32_t spots[2] = {blob_len / 2u, blob_len - 1u};
    for (int i = 0; i < 2; ++i) {
        kp_blob[spots[i]] ^= 1u;
        st = kp_sign(app, kp_blob, blob_len, KP_MESSAGE, other);
        kp_verdict(i ? "altered end refused" : "altered middle refused", kp_said_no(st));
        kp_blob[spots[i]] ^= 1u;
    }
    kp_verdict("original still answers",
               kp_sign(app, kp_blob, blob_len, KP_MESSAGE, again) == 0 && km_same(mac, again, 32u));
}

/* Limits the application keeps in memory, so without secure storage: a key
 * that must rest between uses, and one good for a few uses per boot. */
static void kp_limit_trial(uint32_t app) {
    struct km_out o;
    uint32_t n, len;
    uint8_t mac[32];

    km_generate(&o, kp_req, sizeof(kp_req), TAG_MIN_SECONDS_BETWEEN_OPS, 4u);
    int32_t st = kp_send(app, "generate (4 s between uses)", kp_req, o.len, &n);
    len = st ? 0u : kp_take(n, KEY_BLOB, kp_blob, sizeof(kp_blob));
    kp_verdict("made a key that must rest", len != 0u);
    if (len && !kp_sign(app, kp_blob, len, KP_MESSAGE, mac)) {
        kp_verdict("second use at once refused", kp_said_no(kp_sign(app, kp_blob, len, KP_MESSAGE, mac)));
        for (int i = 0; i < 50; ++i) { fp_delay_us(100000); fp_wdt_pet(); }
        kp_verdict("works again after the rest", kp_sign(app, kp_blob, len, KP_MESSAGE, mac) == 0);
    }

    km_generate(&o, kp_req, sizeof(kp_req), TAG_MAX_USES_PER_BOOT, 3u);
    st = kp_send(app, "generate (3 uses per boot)", kp_req, o.len, &n);
    len = st ? 0u : kp_take(n, KEY_BLOB, kp_blob, sizeof(kp_blob));
    kp_verdict("made a key with 3 uses per boot", len != 0u);
    if (!len) return;
    int used = 0;
    while (used < 6 && kp_sign(app, kp_blob, len, KP_MESSAGE, mac) == 0) ++used;
    g_logx("kp: uses allowed ", (uint32_t)used);
    kp_verdict("fourth use refused", used == 3 && kp_said_no(kp_sign(app, kp_blob, len, KP_MESSAGE, mac)));
}

static int32_t kp_guess(uint32_t app, const char *name, uint32_t handle_len, const char *password, uint32_t len) {
    struct km_out o;
    uint32_t n;
    gk_verify(&o, kp_req, sizeof(kp_req), KP_UID, 1u, kp_handle, handle_len, (const uint8_t *)password, len);
    if (o.bad) return -9998;
    int32_t st = kp_send(app, name, kp_req, o.len, &n);
    if (st) {
        if (n) kp_hex("kp:   reply ", kp_rsp, n < 64u ? n : 64u);
        return st;
    }
    /* Accepted means a signed token for this challenge, not just a zero. */
    uint64_t v;
    if (km_find(kp_rsp, n, KEY_CHALLENGE, 0u, &v, 0) || v != 1u) return -9997;
    if (km_find(kp_rsp, n, KEY_TOKEN_MAC, 2u, &v, 0) || v != 32u) return -9996;
    return 0;
}

static void kp_guess_trial(uint32_t app) {
    struct km_out o;
    uint32_t n, handle_len = sizeof(kp_saved_handle) - 1u;
    if (handle_len && handle_len <= sizeof(kp_handle)) {
        for (uint32_t i = 0; i < handle_len; ++i) kp_handle[i] = kp_saved_handle[i];
        g_logs("kp: using the password handle saved before the restart\n");
    } else {
        gk_enroll(&o, kp_req, sizeof(kp_req), KP_UID, (const uint8_t *)"violet-trial", 12u);
        int32_t st = kp_send(app, "enroll", kp_req, o.len, &n);
        handle_len = st ? 0u : kp_take(n, KEY_HANDLE, kp_handle, sizeof(kp_handle));
        kp_verdict("password enrolled", handle_len != 0u);
        if (!handle_len) return;
        kp_hex("kp: handle ", kp_handle, handle_len);
    }
    /* After a restart this also shows whether the last boot's wrong guesses
     * are remembered: accepted at once means they are not. */
    int32_t first = kp_guess(app, "verify right", handle_len, "violet-trial", 12u);
    g_logx("kp: right password, first try ", (uint32_t)first);
    if (first) {
        /* Without one accepted try, a refusal below would prove nothing. */
        g_logs("kp: UNKNOWN wrong guesses not judged, the right password was not accepted first\n");
        return;
    }
    kp_verdict("right password accepted", 1);
    int refused = 1;
    for (int i = 0; i < 8; ++i) {
        fp_wdt_pet();
        if (!kp_said_no(kp_guess(app, "verify wrong", handle_len, "wrong-trial!", 12u))) refused = 0;
    }
    kp_verdict("wrong passwords refused", refused);
    /* Accepted a moment ago; refused right after eight wrong ones is a wait. */
    kp_verdict("right password made to wait after wrong ones",
               kp_said_no(kp_guess(app, "verify right", handle_len, "violet-trial", 12u)));
}

void fogona_key_probe(fp_log_str_fn logs, fp_log_hex_fn logx) {
    struct qsee_res res = {0};
    struct km_out o;
    uint32_t n;
    g_logs = logs;
    g_logx = logx;
    g_logs("=== kp: secure key trial start ===\n");
    fp_wdt_arm();

    qsee_smc_raw(SCM_SHMBRIDGE_ENABLE, 0u, 0, 0, 0, 0, &res);
    qsee_smc_raw(SCM_SHMBRIDGE_CREATE, 0x04u, (uint64_t)FP_SHM_BASE | 0x6ull, (uint64_t)FP_SHM_BASE | 0x6ull,
                 (uint64_t)FP_SHM_SIZE | (1ull << 9), 3ull /* VMID_HLOS */, &res);
    if (res.smc_ret || res.result) {
        g_logx("kp: FAIL shared memory ", (res.smc_ret << 32) | (res.result & 0xffffffffu));
        fp_wdt_disarm();
        return;
    }
    uint64_t bridge = res.resp_type;
    /* The secure world's own messages, to explain a refusal. Like the
     * fingerprint probe's, this page stays shared: nothing unregisters it. */
    fp_zero(FP_SHM_QSEE_LOG, 4096u);
    qsee_smc_raw(SCM_SHMBRIDGE_CREATE, 0x04u, (uint64_t)FP_SHM_QSEE_LOG | 0x6ull, (uint64_t)FP_SHM_QSEE_LOG | 0x6ull,
                 (uint64_t)FP_QSEE_LOG_SIZE | (1ull << 9), 3ull /* VMID_HLOS */, &res);
    if (!res.smc_ret && !res.result)
        qsee_smc_raw(QSEOS_REGISTER_LOG, 0x22u, FP_SHM_QSEE_LOG, FP_QSEE_LOG_SIZE, 0, 0, &res);
    qsee_register_listeners();

    uint32_t app = qsee_app_lookup("keymaster64");
    if (!app) {
        kp_verdict("keymaster64 found", 0);
    } else {
        /* The stock service's own opening: versions, then KeyMint 2. */
        static const uint32_t hello[6] = {KM_SET_VERSION, 4u, 5u, 4u, 5u, 0u};
        static const uint32_t ask = KM_GET_VERSION;
        (void)kp_send(app, "get version", (const uint8_t *)&ask, 4u, &n);
        for (uint32_t i = 1; i < 5u; ++i) g_logx("kp:   version ", fp_r32(KP_RSP + 4u * i));
        (void)kp_send(app, "set version", (const uint8_t *)hello, sizeof(hello), &n);
        km_hal_version(&o, kp_req, sizeof(kp_req));
        (void)kp_send(app, "keymint version", kp_req, o.len, &n);
        static const uint32_t dates[3] = {KM_DATE_SUPPORT, 0u, 0u};
        (void)kp_send(app, "date support", (const uint8_t *)dates, sizeof(dates), &n);
        uint32_t day = fp_r32(KP_RSP + 4u) & 0xffu;
        g_logx("kp:   takes full dates ", day);
        /* The factory release's values (README, U1TFS34.100-35-14-1-21). */
        uint32_t patch = day ? 20260801u : 202608u;
        km_configure(&o, kp_req, sizeof(kp_req), 140000u, patch, patch);
        int32_t ready = kp_send(app, "configure", kp_req, o.len, &n);
        kp_verdict("configured", ready == 0);
        if (!ready) {
            kp_key_trial(app);
            kp_limit_trial(app);
            kp_guess_trial(app);
        }
        fp_dump_qsee_and_tz_log();
    }

    qsee_deregister_listeners();
    qsee_smc_raw(SCM_SHMBRIDGE_DELETE, 0x01u, bridge, 0, 0, 0, &res);
    g_logx("kp: listener hits rpmb/files ", ((uint64_t)g_lis_rpmb_hits << 32) | g_lis_gpfs_hits);
    fp_wdt_disarm();
    g_logs("=== kp: secure key trial end ===\n");
}
