/* Host test of the supervisor's actual retained-memory writer. */
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "crash_history.h"
#include "usb_access.h"

int main(int argc, char **argv) {
    (void)fg_usb_health_text; /* Other request handler from usb_access.h. */
    /* The archive is opt-in even on a developer image. Other log chunks
     * keep their original access policy. */
    for (unsigned test = 0; test < 2; ++test) {
        assert(fg_usb_may(0xc0, 0x52, 0xffff, 0, test) != FG_USB_YES);
        for (unsigned bits = 0; bits < 8; ++bits)
            assert((fg_usb_may(0xc0, 0x52, 0xffff, FG_USB_TAG | bits, test) == FG_USB_YES) == (bits == 7));
    }
    struct fg_history ring = {0};
    assert(!fg_history_valid(&ring));
    fg_history_clear(&ring);
    assert(fg_history_valid(&ring) && ring.count == 0 && ring.next == 0);
    for (unsigned i = 0; i < 10; ++i) {
        fg_history_append(&ring, (struct fg_record){
            i, FG_HISTORY_FAULT, 3, 5, 0x123456789ull + i, 0x200000009ull});
        assert(fg_history_valid(&ring));
    }
    assert(ring.next == 2 && ring.count == 8);
    assert(ring.records[1].boot == 9 && ring.records[2].boot == 2);
    if (argc == 2) {
        FILE *file = fopen(argv[1], "wb");
        assert(file && fwrite(&ring, 1, sizeof(ring), file) == sizeof(ring));
        assert(fclose(file) == 0);
    }
    struct fg_history before = ring;
    ring.magic = 0;
    assert(!fg_history_valid(&ring));
    ring = before;
    ring.next = UINT32_MAX;
    assert(!fg_history_valid(&ring));
    ring = before;
    ring.records[0].pc ^= 1;
    assert(!fg_history_valid(&ring));
    fg_history_append(&ring, (struct fg_record){11, FG_HISTORY_STOP, 0, 0, 0, 123});
    assert(fg_history_valid(&ring) && ring.count == 1 && ring.records[0].lr == 123);
    fg_history_clear(&ring);
    assert(fg_history_valid(&ring) && ring.count == 0 && ring.next == 0);
    struct fg_record zero = {0};
    for (unsigned i = 0; i < FG_HISTORY_SLOTS; ++i)
        assert(!memcmp(&ring.records[i], &zero, sizeof(zero)));
    for (unsigned kind = FG_HISTORY_RESTART; kind <= FG_HISTORY_BOOTLOADER; ++kind) {
        fg_history_append(&ring, (struct fg_record){12, kind, 0, 0, 0, 0});
        assert(fg_history_valid(&ring));
    }
    puts("crash history: ok");
    return 0;
}
