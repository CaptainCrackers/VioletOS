#pragma once
#include <stdint.h>

/* Numeric heartbeat at the end of the reserved ramoops console. Each aligned
 * word is independent so a watchdog between stores can leave adjacent samples. */
/* Reserve a separate tail for structured records. The loader and the kernel
 * both reset the text console, but neither resets the history or heartbeat. */
#define FG_HISTORY_OFFSET 0xfc00u
#define FG_TRACE_OFFSET 0xffc0u
#define FG_TRACE_MAGIC 0x46545231u
#define FG_TRACE_VERSION 2u
struct fg_trace {
    uint32_t magic, version, tk, usb, enter, exit, stage, modem, console_bytes, epoch;
    uint32_t usb_phase, usb_reset, usb_connect, usb_setup, usb_cmd_error, wire_stage;
};
_Static_assert(sizeof(struct fg_trace) <= 0x10000 - FG_TRACE_OFFSET, "console reservation");
