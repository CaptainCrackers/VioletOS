#pragma once
#include "reset_trace.h"

/* Warm-reset data. Keep raw console bytes and fault message arguments private.
 * The cursor names the next slot. A reset mid-write invalidates the snapshot. */
#define FG_HISTORY_MAGIC 0x31484356u /* VCH1 */
#define FG_HISTORY_SLOTS 8u
#define FG_HISTORY_FAULT 1u
#define FG_HISTORY_STOP 2u
#define FG_HISTORY_RESTART 3u
#define FG_HISTORY_BOOTLOADER 4u
struct fg_record {
    uint32_t boot, reason, service, label;
    uint64_t pc, lr;
};
struct fg_history {
    uint32_t magic, next, count, check;
    struct fg_record records[FG_HISTORY_SLOTS];
};
_Static_assert(sizeof(struct fg_record) == 32, "crash ABI");
_Static_assert(sizeof(struct fg_history) == 272, "crash snapshot");
_Static_assert(FG_HISTORY_OFFSET + sizeof(struct fg_history) <= FG_TRACE_OFFSET, "history overlaps reset trace");

static inline uint32_t fg_history_check(const volatile struct fg_history *h) {
    /* Fixed bounds even when the previous boot left a torn record. */
    const volatile uint8_t *bytes = (const volatile uint8_t *)h;
    uint32_t check = 2166136261u;
    for (unsigned i = 16; i < sizeof(*h); ++i)
        check = (check ^ bytes[i]) * 16777619u;
    return check ^ (h->count << 8) ^ h->next;
}

static inline int fg_history_valid(const volatile struct fg_history *h) {
    if (h->magic != FG_HISTORY_MAGIC || h->next >= FG_HISTORY_SLOTS ||
        h->count > FG_HISTORY_SLOTS || (h->count < FG_HISTORY_SLOTS && h->next != h->count))
        return 0;
    for (unsigned i = 0; i < h->count; ++i)
        if (h->records[i].reason < FG_HISTORY_FAULT || h->records[i].reason > FG_HISTORY_BOOTLOADER)
            return 0;
    return h->check == fg_history_check(h);
}

static inline void fg_history_barrier(void) {
#ifdef __aarch64__
    __asm__ volatile("dsb sy" ::: "memory");
#endif
}

static inline void fg_history_publish(volatile struct fg_history *h) {
    h->check = fg_history_check(h);
    fg_history_barrier();
    h->magic = FG_HISTORY_MAGIC;
    fg_history_barrier();
}

static inline void fg_history_clear(volatile struct fg_history *h) {
    h->magic = 0;
    fg_history_barrier();
    h->next = h->count = 0;
    for (unsigned i = 0; i < FG_HISTORY_SLOTS; ++i)
        h->records[i] = (struct fg_record){0};
    fg_history_publish(h);
}

static inline void fg_history_append(volatile struct fg_history *h, struct fg_record record) {
    if (!fg_history_valid(h)) fg_history_clear(h);
    h->magic = 0;
    fg_history_barrier();
    h->records[h->next] = record;
    h->next = (h->next + 1) % FG_HISTORY_SLOTS;
    if (h->count < FG_HISTORY_SLOTS) h->count++;
    fg_history_publish(h);
}
