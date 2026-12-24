/* A pretend phone behind libusb.h, for tools/test_usb_access.py. It answers as the
 * Moto G Play's USB worker does, by the worker's own check (usb_access.h), or as the
 * Moto G Pure's where the tool needs it; the tools under test are the real ones.
 *
 *   FAKE_PRODUCT   "VioletOS Fogona" (default) or "VioletOS Diagnostics"
 *   FAKE_STATES    MS:WORD:HEALTHY,...: Display's word (hex) and the health flag from
 *                  each moment on, by the clock that the tool's own usleep moves
 *   FAKE_OLD       an image from before USB access: no such lines, and nothing asked
 *   FAKE_TEST      the status says it is a test image (VIOLET_TEST_USB_PROMPTS)
 *   FAKE_KEY       the phone has a publishing key already
 *   FAKE_OFF_AT    HEX or HEX:N: USB access goes off with the Nth request of that number
 *   FAKE_NO_BULK   control writes only
 *   FAKE_LOG       a file with one line for every request, and every block taken */
#include "libusb.h"
#include "usb_access.h"
#include "crash_history.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

struct fake_device { int unused; };
struct fake_handle { int unused; };
static struct fake_device phone;
static struct fake_handle opened;
static unsigned long now_us;
static int off;
static unsigned serial, done, result, landed;
static int key_there = -1;

int usleep(useconds_t us) { now_us += us; return 0; } /* -Dusleep=fake_usleep in every file */

static int env(const char *name) { const char *v = getenv(name); return v && *v; }
static int pure(void) { const char *v = getenv("FAKE_PRODUCT"); return v && !strcmp(v, "VioletOS Diagnostics"); }

static void note(const char *what, const void *data, int n) {
    const char *path = getenv("FAKE_LOG");
    FILE *f = path ? fopen(path, "ab") : NULL;
    if (!f) return;
    fprintf(f, "%s", what);
    if (n > 0) { fputc(' ', f); fwrite(data, 1, (size_t)n, f); }
    fputc('\n', f);
    fclose(f);
}

static void state(unsigned *word, unsigned *healthy) {
    const char *s = getenv("FAKE_STATES");
    *word = *healthy = 0;
    while (s && *s) {
        char *end;
        unsigned long ms = strtoul(s, &end, 10);
        if (*end != ':' || ms * 1000 > now_us) break;
        *word = (unsigned)strtoul(end + 1, &end, 16);
        *healthy = (unsigned)strtoul(end + 1, &end, 10);
        s = *end == ',' ? end + 1 : end;
    }
    if (off) *word = FG_USB_TAG | FG_USB_UNLOCKED | FG_USB_CLEAR;
}

/* The always-open requests of the Moto G Pure (services/usb-diagnostics/gate.rs, which has
 * its own tests); the rest as on the Play. */
static int allowed(unsigned bm, unsigned b, unsigned value, unsigned word) {
    unsigned bits = fg_usb_bits(word);
    if (env("FAKE_OLD")) return 1;
    if (!pure()) return fg_usb_may(bm, b, value, word, 0) != FG_USB_REFUSE;
    if ((bm == 0xc0 && (b == 0x46 || b == 0x62 || b == 0x64 || b == 0x6d)) ||
        (bm == 0x40 && (b == 0x65 || b == 0x6e || b == 0x70))) return 1;
    if ((bits & 3) == 3) return b != 0x47 || (bits & FG_USB_CLEAR);
    return ((bm == 0xc0 && b == 0x48) || (bm == 0x40 && b >= 0x49 && b <= 0x4b)) && (bits & (FG_USB_SETUP | FG_USB_UNLOCKED)) == 10;
}

static void goes_off(unsigned b) {
    static unsigned long seen;
    const char *at = getenv("FAKE_OFF_AT"), *nth = at ? strchr(at, ':') : NULL;
    if (at && strtoul(at, NULL, 16) == b && ++seen == (nth ? strtoul(nth + 1, NULL, 10) : 1)) off = 1;
}

static unsigned status_text(unsigned char *out, unsigned cap, unsigned word, unsigned healthy) {
    unsigned n;
    if (env("FAKE_OLD") || fg_usb_may(0xc0, 0x51, 0, word, 0) == FG_USB_YES) {
        n = fg_append_str(out, 0, cap, "=== VioletOS AArch64 (fogona) ===\n");
        if (!env("FAKE_OLD")) n = fg_usb_lines(out, n, cap, word, healthy);
        if (env("FAKE_OLD") || (word & FG_USB_CLEAR)) n = fg_append_str(out, n, cap, "touch_down 0x0\ntouch_xy 0x10\n");
        n = fg_append_str(out, n, cap, "open_fault0 0x0\nlast_fault0 0x0\n--- open log ---\nusb_access 0x0\nhome: shown\n");
        return n;
    }
    struct fg_usb_health h = {.word = word, .healthy = healthy, .has_battery = 1, .battery_temp = 0x1e};
    return fg_usb_health_text(out, cap, &h);
}

/* The Open Runtime's rule (runtime/open/sysui.rs usb_install, which has its own tests). */
static void commit(unsigned word, const unsigned char *c, int n) {
    unsigned offset, len, bits = fg_usb_bits(word);
    char name[200] = {0}, line[260];
    memcpy(&offset, c, 4);
    memcpy(&len, c + 4, 4);
    memcpy(name, c + 8, (size_t)(n - 8));
    int key = !strncmp(name, "data/.publish-", 14), on = env("FAKE_OLD") || (bits & 3) == 3;
    if (key_there < 0) key_there = env("FAKE_KEY");
    int ok = on || (key && (bits & FG_USB_SETUP) && ((offset == 65 && !len) || (!offset && len == 65 && (!key_there || env("FAKE_SAME_KEY")))));
    if (ok && key && !offset) key_there = 1;
    serial++;
    done = serial;
    result = ok ? 0 : 2;
    snprintf(line, sizeof line, "%s %s %u+%u of %u", ok ? "taken" : "not taken", name, offset, len, landed);
    note(line, NULL, 0);
    landed = 0;
}

int libusb_control_transfer(libusb_device_handle *h, uint8_t bm, uint8_t b, uint16_t value, uint16_t index,
                            unsigned char *data, uint16_t length, unsigned timeout) {
    (void)h; (void)timeout;
    unsigned word, healthy;
    char line[40];
    state(&word, &healthy);
    int ok = allowed(bm, b, value, word), n = length;
    snprintf(line, sizeof line, "%02x %02x %s", bm, b, ok ? "yes" : "no");
    if (b != 0x48 && b != 0x55) note(line, NULL, 0);
    if (!ok || (b == 0x51 && env("FAKE_STALL"))) return LIBUSB_ERROR_PIPE;
    goes_off(b);
    if (bm == 0xc0) memset(data, 0, length);
    if (bm == 0xc0 && b == 0x48) {
        unsigned s[3] = {serial, done, result};
        memcpy(data, s, 12);
        n = 12;
    } else if (bm == 0xc0 && b == 0x46 && pure()) {
        unsigned w = env("FAKE_OLD") ? 0 : word, magic = 0x31534456;
        if (index == 28) memcpy(data + 12, &w, 4);
        /* gate.rs status_word: the rest are zeros unless it may see the screen */
        if (index == 0 && !env("FAKE_OLD") && (w & 7) == 7) memcpy(data, &magic, 4);
    } else if (bm == 0xc0 && b == 0x52 && value == 0xffff && !pure()) {
        if (env("FAKE_OLD") || length < sizeof(struct fg_history)) return 0;
        struct fg_history history = {0};
        fg_history_clear(&history);
        fg_history_append(&history, (struct fg_record){
            9, FG_HISTORY_FAULT, 7, 5, 0x100000004ull, 0x200000008ull});
        memcpy(data, &history, sizeof(history));
        n = (int)sizeof(history);
    } else if (bm == 0xc0 && (b == 0x51 || b == 0x52 || b == 0x57) && !pure()) {
        static unsigned char out[4096];
        unsigned all = b == 0x51 ? status_text(out, sizeof out, word, healthy)
                                 : fg_append_str(out, 0, sizeof out, b == 0x52 ? "kernel log\n" : "wifi_stage 0x6\n");
        unsigned from = value * 256u;
        n = from >= all ? 0 : (int)(all - from);
        if (n > length) n = length;
        char *test = b == 0x51 && env("FAKE_TEST") ? strstr((char *)out, "usb_test_image 0x0") : NULL;
        if (test) test[17] = '1';
        memcpy(data, out + from, (size_t)n);
    } else if (bm == 0x40 && b == 0x4e) {
        return LIBUSB_ERROR_PIPE; /* no audio bench in this image */
    } else if (bm == 0x40 && b == 0x4a) {
        landed += length;
    } else if (bm == 0x40 && b == 0x49) {
        unsigned late;
        state(&late, &healthy);
        if (allowed(0x40, 0x49, 0, late)) commit(word, data, length); /* the worker asks again */
    }
    return n;
}

int libusb_bulk_transfer(libusb_device_handle *h, unsigned char ep, unsigned char *data, int n, int *sent, unsigned timeout) {
    (void)h; (void)ep; (void)data; (void)timeout;
    landed += (unsigned)n;
    *sent = n;
    return 0;
}

int libusb_init(libusb_context **c) { *c = NULL; return 0; }
void libusb_exit(libusb_context *c) { (void)c; }
ssize_t libusb_get_device_list(libusb_context *c, libusb_device ***list) {
    static libusb_device *all[] = {&phone, NULL};
    (void)c;
    *list = all;
    return 1;
}
void libusb_free_device_list(libusb_device **list, int unref) { (void)list; (void)unref; }
int libusb_get_device_descriptor(libusb_device *d, struct libusb_device_descriptor *out) {
    (void)d;
    *out = (struct libusb_device_descriptor){0x1209, 1, 2};
    return 0;
}
uint8_t libusb_get_bus_number(libusb_device *d) { (void)d; return 4; }
int libusb_get_port_numbers(libusb_device *d, uint8_t *p, int n) { (void)d; (void)n; p[0] = 1; return 1; }
int libusb_open(libusb_device *d, libusb_device_handle **h) { (void)d; *h = &opened; return 0; }
void libusb_close(libusb_device_handle *h) { (void)h; }
libusb_device *libusb_get_device(libusb_device_handle *h) { (void)h; return &phone; }
int libusb_get_string_descriptor_ascii(libusb_device_handle *h, uint8_t i, unsigned char *out, int n) {
    (void)h; (void)i;
    return snprintf((char *)out, (size_t)n, "%s", pure() ? "VioletOS Diagnostics" : "VioletOS Fogona");
}
int libusb_get_configuration(libusb_device_handle *h, int *c) { (void)h; *c = 1; return 0; }
int libusb_set_configuration(libusb_device_handle *h, int c) { (void)h; (void)c; return 0; }
int libusb_get_active_config_descriptor(libusb_device *d, struct libusb_config_descriptor **out) {
    static const struct libusb_endpoint_descriptor ep = {0x01, 2, 512};
    static struct libusb_interface_descriptor alt;
    static const struct libusb_interface i = {&alt, 1};
    static struct libusb_config_descriptor c = {1, &i};
    (void)d;
    alt = (struct libusb_interface_descriptor){env("FAKE_NO_BULK") ? 0 : 1, &ep};
    *out = &c;
    return 0;
}
void libusb_free_config_descriptor(struct libusb_config_descriptor *c) { (void)c; }
int libusb_claim_interface(libusb_device_handle *h, int i) { (void)h; (void)i; return 0; }
int libusb_release_interface(libusb_device_handle *h, int i) { (void)h; (void)i; return 0; }
const char *libusb_error_name(int rc) {
    return rc == LIBUSB_ERROR_PIPE ? "LIBUSB_ERROR_PIPE" : rc == LIBUSB_ERROR_TIMEOUT ? "LIBUSB_ERROR_TIMEOUT"
         : rc == LIBUSB_ERROR_IO ? "LIBUSB_ERROR_IO" : rc == LIBUSB_ERROR_INVALID_PARAM ? "LIBUSB_ERROR_INVALID_PARAM" : "LIBUSB_ERROR";
}
