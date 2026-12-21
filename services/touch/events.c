#include <stddef.h>
#include "tasks.h"
#include "spi.h"
#include "mcs.h"
#include "watch.h"

enum { STATUS, SAMPLE, SAMPLE_MULTI, STATUS_BYTES = 40, MAX_MT_SLOTS = 6 };
#ifdef VIOLET_FOGONA
extern bool touch_sample_multi(unsigned *x, unsigned *y, bool *down, bool *any_down,
                               unsigned *primary_id, unsigned *slot_count,
                               unsigned *slot_words, unsigned max_slots);
extern bool touch_sample_multi_liveness(unsigned *x, unsigned *y, bool *down, bool *any_down,
                                        unsigned *primary_id, unsigned *slot_count,
                                        unsigned *slot_words, unsigned max_slots);
extern bool touch_sample_multi_irq(unsigned *x, unsigned *y, bool *down, bool *any_down,
                                   unsigned *primary_id, bool *handoff_up,
                                   unsigned *handoff_x, unsigned *handoff_y,
                                   unsigned *slot_count, unsigned *slot_words,
                                   unsigned max_slots);
extern bool touch_sample_inject(unsigned *x, unsigned *y, bool *down, bool *any_down,
                                unsigned *primary_id, unsigned *slot_count,
                                unsigned *slot_words, unsigned max_slots);
extern bool touch_irq_still_low(void);
#endif
#if defined(VIOLET_QEMU) && !defined(VIOLET_MOTO) && !defined(VIOLET_FOGONA)
extern bool touch_irq_dbl_mode(void);
extern void touch_irq_take_signals(bool *touch_wake, bool *shm_wake);
#endif
static seL4_MessageInfo_t message(unsigned words) {
    return seL4_MessageInfo_new(0,0,0,words);
}
/* Interrupt-driven touch (docs/8ms-frame-pipeline-rfc.md). On the handset
   the supervisor binds the controller's interrupt to this thread, maps a
   ring shared read-only with Display, and gives a capability that signals
   Display (supervisor.c): each report is read once, as it arrives, and
   Display routes it (system/compositor/server.rs), waking the Open Runtime
   only for touches on its rows. Display's samples still work. */
/* HEARTBEAT: the ring page's last word, the supervisor's heartbeat
   (supervisor.c TOUCH_HEARTBEAT), which gates the watchdog's kicks
   (platform/sel4/include/watchdog_gate.h). */
#ifdef VIOLET_FOGONA
enum { EVENT_PRIORITY = 151, INJECT_BADGE = 1u << 21 };
#else
enum { EVENT_PRIORITY = 150 };
#endif
enum { IRQ_SLOT = 9, OPEN_SLOT = 10, TCB_SLOT = 11, SHM_WAKE_SLOT = 12,
       IRQ_BADGE = 1u << 20, RING_CAP = 64,
       RING_GIVEN = 0x31515249 /* "IRQ1" */, RING_LIVE = 0x4556494c /* "LIVE" */,
       MT_MAGIC = 0x32544d52 /* "RMT2" */, MT_CAP = 32, MT_HDR = 260, MT_DATA = 264,
       MT_WORDS = 15, HEARTBEAT = 1023 };
#define ring ((volatile unsigned *)0x09007000)
static void push_meta_at(unsigned x, unsigned y, bool down, bool any_down, bool has_id, unsigned primary_id, unsigned stamped_ticks) {
    /* Word 0: the supervisor's mark, 1: LIVE, 2: samples written; then
       4 words a sample: x, y, flags, the counter's low word when latched.
       flags bit 0: down (compatible with Moto's 0/1 word),
             bit 1: any_down, bit 7: has_id, bits 11:8: primary_id. */
    unsigned flags = (down ? 1u : 0u)
                   | (any_down ? 2u : 0u)
                   | (has_id ? (0x80u | ((primary_id & 0xfu) << 8)) : 0u);
    unsigned n = ring[2];
    volatile unsigned *e = &ring[4 + 4 * (n % RING_CAP)];
    e[0] = x; e[1] = y; e[2] = flags; e[3] = stamped_ticks;
    __sync_synchronize();
    ring[2] = n + 1;
}
static void push_meta(unsigned x, unsigned y, bool down, bool any_down, bool has_id, unsigned primary_id) {
    push_meta_at(x, y, down, any_down, has_id, primary_id, ticks());
}
#ifdef VIOLET_FOGONA
static unsigned pack_mt_mr0(bool valid, bool down, bool any_down, unsigned count, unsigned primary_id) {
    return (valid ? 1u : 0u)
         | (down ? 2u : 0u)
         | (any_down ? 4u : 0u)
         | ((count & 0xfu) << 4)
         | ((primary_id & 0xfu) << 8);
}
static void push_mt(unsigned mr0, unsigned mr1, const unsigned *words, unsigned count, unsigned sample_ticks) {
    unsigned n = ring[MT_HDR + 1];
    volatile unsigned *e = &ring[MT_DATA + MT_WORDS * (n % MT_CAP)];
    e[0] = mr0;
    e[1] = mr1;
    /* The 14-word polling ABI is unchanged. Only the IRQ ring has word 14. */
    e[14] = sample_ticks;
    for (unsigned i = 0; i < MAX_MT_SLOTS; i++) {
        if (i < count) {
            e[2 + 2 * i] = words[2 * i];
            e[3 + 2 * i] = words[2 * i + 1];
        } else {
            e[2 + 2 * i] = 0;
            e[3 + 2 * i] = 0;
        }
    }
    __sync_synchronize();
    ring[MT_HDR + 1] = n + 1;
}
#endif
void touch_task(void) {
    clock_init();
    watchdog_attach((void *)0x09005000);
    char error[STATUS_BYTES];
    touch_initialize(error);
    bool irq = false, was_down = false;
    unsigned idle_irqs = 0, window_irqs = 0, window_start = ticks();
    unsigned last_x = ~0u, last_y = ~0u;
#ifdef VIOLET_FOGONA
    unsigned last_primary_id = 0, last_mt_mr0 = 0, last_mt_mr1 = 0;
    unsigned last_mt_words[2 * MAX_MT_SLOTS] = {0};
    bool mt_seen = false;
#endif
#if defined(VIOLET_MOTO) || defined(VIOLET_FOGONA) || (defined(VIOLET_QEMU) && !defined(VIOLET_FOGONA))
#ifdef VIOLET_MOTO
    /* The supervisor's mark says the ring's page is there, and with it the
       heartbeat: from now on the watchdog is kicked only while it moves. */
    if (!error[0] && ring[0] == RING_GIVEN)
        watchdog_heartbeat(&ring[HEARTBEAT]);
#endif
#if defined(VIOLET_QEMU) && !defined(VIOLET_MOTO) && !defined(VIOLET_FOGONA)
    irq = !error[0] && touch_irq_dbl_mode() && ring[0] == RING_GIVEN && touch_irq_start() && !seL4_IRQHandler_Ack(IRQ_SLOT);
#else
    irq = !error[0] && ring[0] == RING_GIVEN && touch_irq_start() && !seL4_IRQHandler_Ack(IRQ_SLOT);
#endif
    if (irq) {
        ring[2] = 0;
        ring[3] = 0;
#ifdef VIOLET_FOGONA
        ring[MT_HDR] = MT_MAGIC;
        ring[MT_HDR + 1] = 0;
        ring[MT_HDR + 2] = MT_CAP;
        ring[MT_HDR + 3] = 0;
#endif
        __sync_synchronize();
        ring[1] = RING_LIVE;
        seL4_TCB_SetPriority(TCB_SLOT, TCB_SLOT, EVENT_PRIORITY);
    }
#endif
    for (;;) {
        seL4_Word badge = 0;
        watch_note(WATCH_WAIT, TOUCH_EP, 0);
        IPC_RECV(TOUCH_EP, &badge, REPLY_SLOT);
        watch_note(WATCH_SERVE, (unsigned)badge, seL4_GetMR(0) << 24);
        watchdog_progress();
        bool handled_note = false;
        if (irq && (badge & IRQ_BADGE)) {
#if defined(VIOLET_QEMU) && !defined(VIOLET_MOTO) && !defined(VIOLET_FOGONA)
            if (touch_irq_dbl_mode()) {
                handled_note = true;
                ring[3] = ring[3] + 1;
                bool mine = touch_irq_take();
                if (!mine) {
                    if (++idle_irqs > 2000) {
                        touch_irq_stop();
                        ring[1] = 0;
                        irq = false;
                    } else {
                        seL4_IRQHandler_Ack(IRQ_SLOT);
                    }
                } else {
                    idle_irqs = 0;
                    window_irqs = 0;
                    (void)touch_irq_take();
                    bool tw = false, sw = false;
                    touch_irq_take_signals(&tw, &sw);
                    seL4_IRQHandler_Ack(IRQ_SLOT);
                    if (tw) seL4_Signal(OPEN_SLOT);
                    if (sw) seL4_Signal(SHM_WAKE_SLOT);
                }
                continue;
            }
#endif
            /* Latch hardware counter right at IRQ wakeup before SPI reads. */
            unsigned irq_ticks = ticks();
            handled_note = true;
            bool pushed = false;
            /* Word 3 counts interrupts. One that fires 2,000 times without a
               report is stuck: stop it, and the Open Runtime polls again. */
            ring[3] = ring[3] + 1;
            /* Also stuck: more than 1,000 in a second (the controller reports
               at most a few hundred times a second). */
            if (ticks() - window_start > ticks_per_ms * 1000) { window_start = ticks(); window_irqs = 0; }
            bool mine = touch_irq_take();
            if (!mine || ++window_irqs > 1000) {
                if (++idle_irqs > 2000 || window_irqs > 1000) {
                    touch_irq_stop();
                    ring[1] = 0;
                    irq = false;
                    /* Leave GIC IRQ masked (no Ack) so a stuck shared pin cannot storm. */
                } else {
                    seL4_IRQHandler_Ack(IRQ_SLOT);
                }
            } else {
                idle_irqs = 0;
#ifdef VIOLET_FOGONA
                for (unsigned round = 0; round < 8 && (round == 0 || touch_irq_take() || touch_irq_still_low()); round++) {
#else
                for (unsigned round = 0; round < 4 && (round == 0 || touch_irq_take()); round++) {
#endif
                    unsigned sample_ticks = round == 0 ? irq_ticks : ticks();
#ifdef VIOLET_FOGONA
                    unsigned x = 0, y = 0, primary_id = 0, count = 0, hx = 0, hy = 0;
                    bool down = false, any_down = false, handoff_up = false;
                    unsigned words[2 * MAX_MT_SLOTS] = {0};
                    if (!touch_sample_multi_irq(&x, &y, &down, &any_down, &primary_id,
                                                &handoff_up, &hx, &hy, &count, words, MAX_MT_SLOTS))
                        continue;
                    if (count > MAX_MT_SLOTS) count = MAX_MT_SLOTS;
                    if (handoff_up) {
                        push_meta_at(hx, hy, false, any_down, true, last_primary_id, sample_ticks);
                        was_down = false; last_x = hx; last_y = hy; pushed = true;
                    }
                    if (handoff_up || down != was_down || (down && (x != last_x || y != last_y))) {
                        push_meta_at(x, y, down, any_down, true, primary_id, sample_ticks);
                        was_down = down; last_x = x; last_y = y; last_primary_id = primary_id;
                        pushed = true;
                    }
                    unsigned mr0 = pack_mt_mr0(true, down, any_down, count, primary_id);
                    unsigned mr1 = (x & 0xffffu) | ((y & 0xffffu) << 16);
                    bool mt_diff = !mt_seen || mr0 != last_mt_mr0 || mr1 != last_mt_mr1;
                    for (unsigned i = 0; !mt_diff && i < 2 * count; i++) {
                        if (words[i] != last_mt_words[i]) mt_diff = true;
                    }
                    if (mt_diff) {
                        push_mt(mr0, mr1, words, count, sample_ticks);
                        last_mt_mr0 = mr0; last_mt_mr1 = mr1;
                        for (unsigned i = 0; i < 2 * count; i++) last_mt_words[i] = words[i];
                        mt_seen = true;
                        pushed = true;
                    }
#else
                    unsigned x = 0, y = 0; bool down = false;
                    if (!touch_sample(&x, &y, &down)) continue;
                    /* Only changes: a press, a finger that moved, a release. */
                    if (down == was_down && (!down || (x == last_x && y == last_y))) continue;
                    push_meta_at(x, y, down, false, false, 0, sample_ticks);
                    was_down = down; last_x = x; last_y = y; pushed = true;
#endif
                }
                seL4_IRQHandler_Ack(IRQ_SLOT);
                if (pushed) seL4_Signal(OPEN_SLOT);
            }
        }
#ifdef VIOLET_FOGONA
        if (irq && (badge & INJECT_BADGE)) {
            handled_note = true;
            unsigned x = 0, y = 0, primary_id = 0, count = 0;
            bool down = false, any_down = false;
            unsigned words[2 * MAX_MT_SLOTS] = {0};
            if (touch_sample_inject(&x, &y, &down, &any_down, &primary_id, &count, words, MAX_MT_SLOTS)) {
                bool pushed = false;
                if (count > MAX_MT_SLOTS) count = MAX_MT_SLOTS;
                if (down != was_down || (down && (x != last_x || y != last_y))) {
                    push_meta(x, y, down, any_down, true, primary_id);
                    was_down = down; last_x = x; last_y = y; last_primary_id = primary_id;
                    pushed = true;
                }
                unsigned mr0 = pack_mt_mr0(true, down, any_down, count, primary_id);
                unsigned mr1 = (x & 0xffffu) | ((y & 0xffffu) << 16);
                bool mt_diff = !mt_seen || mr0 != last_mt_mr0 || mr1 != last_mt_mr1;
                for (unsigned i = 0; !mt_diff && i < 2 * count; i++) {
                    if (words[i] != last_mt_words[i]) mt_diff = true;
                }
                if (mt_diff) {
                    push_mt(mr0, mr1, words, count, ticks());
                    last_mt_mr0 = mr0; last_mt_mr1 = mr1;
                    for (unsigned i = 0; i < 2 * count; i++) last_mt_words[i] = words[i];
                    mt_seen = true;
                    pushed = true;
                }
                if (pushed) seL4_Signal(OPEN_SLOT);
            }
        }
#endif
        if (handled_note) continue;
        if (seL4_GetMR(0) == STATUS) {
            unsigned i = 0;
            for (; error[i] && i < STATUS_BYTES-1; ++i) seL4_SetMR(i,error[i]);
            seL4_SetMR(i,0);
            IPC_REPLY(REPLY_SLOT, message(i+1));
        } else if (seL4_GetMR(0) == SAMPLE_MULTI) {
            unsigned x = 0, y = 0, primary_id = 0, count = 0;
            bool down = false, any_down = false;
            unsigned words[2 * MAX_MT_SLOTS] = {0};
#ifdef VIOLET_FOGONA
            bool valid = !error[0] && (irq
                ? touch_sample_multi_liveness(&x, &y, &down, &any_down,
                                              &primary_id, &count, words, MAX_MT_SLOTS)
                : touch_sample_multi(&x, &y, &down, &any_down,
                                     &primary_id, &count, words, MAX_MT_SLOTS));
#else
            bool valid = !error[0] && touch_sample(&x, &y, &down);
            any_down = down;
            if (valid && down) {
                count = 1;
                words[0] = (x & 0xffffu) | ((y & 0xffffu) << 16);
                words[1] = (1u << 8) | (2u << 16);
            }
#endif
            if (count > MAX_MT_SLOTS) count = MAX_MT_SLOTS;
            unsigned mr0 = (valid ? 1u : 0u)
                         | (down ? 2u : 0u)
                         | (any_down ? 4u : 0u)
                         | ((count & 0xfu) << 4)
                         | ((primary_id & 0xfu) << 8);
            seL4_SetMR(0, mr0);
            seL4_SetMR(1, (x & 0xffffu) | ((y & 0xffffu) << 16));
            for (unsigned i = 0; i < count; i++) {
                seL4_SetMR(2 + 2 * i, words[2 * i]);
                seL4_SetMR(3 + 2 * i, words[2 * i + 1]);
            }
            IPC_REPLY(REPLY_SLOT, message(2 + 2 * count));
        } else {
            unsigned x=0,y=0; bool down=false;
#ifdef VIOLET_FOGONA
            bool valid = !error[0] && (irq
                ? touch_sample_multi_liveness(&x, &y, &down, NULL, NULL, NULL, NULL, 0)
                : touch_sample(&x,&y,&down));
#else
            bool valid = !error[0] && touch_sample(&x,&y,&down);
#endif
            seL4_SetMR(0, valid | ((unsigned)down << 1));
            seL4_SetMR(1,x);
            seL4_SetMR(2,y);
            IPC_REPLY(REPLY_SLOT, message(3));
        }
    }
}
const char *touch_status(void) {
    static char status[STATUS_BYTES];
    seL4_SetMR(0,STATUS);
    unsigned length=seL4_MessageInfo_get_length(seL4_Call(TOUCH_CLIENT_EP,message(1)));
    if (!length || length>sizeof(status)) return "TOUCH IPC ERROR";
    for (unsigned i=0;i<length;i++) status[i]=seL4_GetMR(i);
    status[length-1]=0;
    return status[0]?status:NULL;
}
bool touch_event(unsigned *x,unsigned *y,bool *down) {
    seL4_SetMR(0,SAMPLE);
    if (seL4_MessageInfo_get_length(seL4_Call(TOUCH_CLIENT_EP,message(1)))!=3) return false;
    unsigned flags=seL4_GetMR(0);
    *down=(flags&2)!=0; *x=seL4_GetMR(1); *y=seL4_GetMR(2);
    return flags&1;
}
