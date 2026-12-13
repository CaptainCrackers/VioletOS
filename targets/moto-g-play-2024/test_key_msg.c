/* Host test of loader/key_msg.h: the bytes sent, and what the reader refuses.
 * cc -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined \
 *    targets/moto-g-play-2024/test_key_msg.c -o /tmp/t && /tmp/t */
#include "loader/key_msg.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* What the key service (services/fingerprint/keymint.rs) must send too. */
#define VECTOR(name, hex) static const char vector_##name[] = hex;
#include "../../services/fingerprint/tests/key_vectors.inc"

#define CHECK(x) do { if (!(x)) { printf("FAIL line %d: %s\n", __LINE__, #x); exit(1); } } while (0)

static uint8_t buf[4096];
static void expect(const struct km_out *o, const char *hex) {
    char got[8193] = "";
    for (uint32_t i = 0; i < o->len; ++i) snprintf(got + 2 * i, 3, "%02x", o->buf[i]);
    if (o->bad || strcmp(got, hex)) { printf("FAIL\n got  %s\n want %s\n", got, hex); exit(1); }
}

int main(int argc, char **argv) {
    (void)argv;
    struct km_out o;
    uint64_t v;
    uint32_t at;

    /* The fingerprint service's own enrolment and verification, known to work on the phone. */
    gk_enroll(&o, buf, sizeof buf, 9999, (const uint8_t *)"violet", 6);
    expect(&o, "01100200" "a2" "0319270f" "0846" "76696f6c6574");
    gk_verify(&o, buf, sizeof buf, 0, 0x0102030405060708ull, (const uint8_t *)"HH", 2, (const uint8_t *)"violet", 6);
    expect(&o, "02100200" "a4" "0300" "041b0102030405060708" "06424848" "0946" "76696f6c6574");

    km_hal_version(&o, buf, sizeof buf);
    expect(&o, "21310000" "a1" "0b18c8");
    km_configure(&o, buf, sizeof buf, 140000, 20260801, 20260801);
    expect(&o, "16210000" "a4" "1603" "1a300002c11a000222e0" "1a300002c21a013527c1" "1a300002ce1a013527c1");
    km_finish(&o, buf, sizeof buf, 0xffffffffffull, (const uint8_t *)"ab", 2);
    expect(&o, "12310000" "a2" "18221b000000ffffffffff" "1823426162");
    km_begin(&o, buf, sizeof buf, (const uint8_t *)"\x01\x02\x03", 3);
    expect(&o, "0f310000" "a5" "1603" "1a2000000504" "1a300003eb190100" "1a2000000102" "1743010203");
    km_generate(&o, buf, sizeof buf, 0, 0);
    expect(&o, "08310000" "aa" "1606" "1a2000000102" "1a100000021880" "1a30000003190100" "1a2000000504"
               "1a30000008190100" "1a700001f7f5" "1833a3" "1740" "1600" "183640"
               "183489" "0000000100186406" "0000" "183589" "183b183b17181f0b" "1895" "0519016c00");
    if (argc > 1) fwrite(buf, 1, o.len, stdout); /* for an independent decoder */

    /* Too small a buffer is an error, never an overrun. */
    for (uint32_t cap = 0; cap < o.len; ++cap) {
        uint8_t *small = malloc(cap ? cap : 1);
        struct km_out s;
        km_generate(&s, small, cap, 0, 0);
        CHECK(s.bad && s.len == cap);
        free(small);
    }

    km_generate(&o, buf, sizeof buf, TAG_MAX_USES_PER_BOOT, 3);
    CHECK(!o.bad && buf[4] == 0xab && buf[6] == 7); /* one more pair, one more parameter */
    CHECK(!km_find(buf + 4, o.len - 4, TAG_MAX_USES_PER_BOOT, 0, &v, 0) && v == 3);

    uint8_t sealed[190], message[32];
    for (int i = 0; i < 190; ++i) sealed[i] = (uint8_t)(i * 7 + 1);
    for (int i = 0; i < 32; ++i) message[i] = (uint8_t)(0xa0 + i);
    km_hal_version(&o, buf, sizeof buf);
    expect(&o, vector_hal_version);
    km_configure(&o, buf, sizeof buf, 140000, 202608, 202608);
    expect(&o, vector_configure);
    km_begin(&o, buf, sizeof buf, sealed, sizeof sealed);
    expect(&o, vector_begin);
    km_finish(&o, buf, sizeof buf, 0x0102030405060708ull, message, sizeof message);
    expect(&o, vector_finish);
    km_generate(&o, buf, sizeof buf, TAG_MIN_SECONDS_BETWEEN_OPS, 30);
    expect(&o, vector_generate);

    /* Replies: a blob after a nested map and a negative key. */
    static const uint8_t reply[] = {0xa4, 0x18, 0x33, 0xa1, 0x01, 0x82, 0x02, 0x03, 0x3a, 0x6f, 0xff, 0xfe, 0x40, 0xf5,
                                    0x17, 0x43, 9, 8, 7, 0x18, 0x22, 0x19, 0x01, 0x02};
    CHECK(!km_find(reply, sizeof reply, KEY_BLOB, 2, &v, &at) && v == 3 && reply[at] == 9);
    CHECK(!km_find(reply, sizeof reply, KEY_OPERATION, 0, &v, 0) && v == 0x102);
    CHECK(km_find(reply, sizeof reply, KEY_OPERATION, 2, &v, &at)); /* wrong kind */
    CHECK(km_find(reply, sizeof reply, KEY_OUTPUT, 2, &v, &at));    /* absent */
    for (uint32_t n = 0; n < sizeof reply; ++n) { /* cut short anywhere */
        uint8_t *cut = malloc(n ? n : 1);
        memcpy(cut, reply, n);
        CHECK(km_find(cut, n, KEY_OPERATION, 0, &v, 0));
        free(cut);
    }
    /* Absurd lengths and nesting. */
    static const uint8_t huge[] = {0xa1, 0x17, 0x5b, 255, 255, 255, 255, 255, 255, 255, 255, 1};
    CHECK(km_find(huge, sizeof huge, KEY_BLOB, 2, &v, &at));
    CHECK(km_find(huge, sizeof huge, KEY_OUTPUT, 2, &v, &at));
    uint8_t deep[64];
    memset(deep, 0x81, sizeof deep);
    deep[0] = 0xa1; deep[1] = 1;
    CHECK(km_find(deep, sizeof deep, KEY_BLOB, 2, &v, &at));
    srand(1);
    for (int r = 0; r < 2000000; ++r) {
        uint32_t n = (uint32_t)rand() % 48u;
        uint8_t *x = malloc(n ? n : 1);
        for (uint32_t i = 0; i < n; ++i) x[i] = (uint8_t)rand();
        if (n) x[0] = 0xa0u | (x[0] & 7u);
        if (!km_find(x, n, KEY_BLOB, 2, &v, &at)) CHECK(v <= n - at);
        free(x);
    }
    if (argc == 1) puts("key_msg: ok");
    return 0;
}
