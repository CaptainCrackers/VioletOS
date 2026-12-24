#pragma once

/* What a computer on the cable may ask of the running system (README "USB
 * access"). Off is the rule: whatever is not allowed here is refused, and so
 * is everything but finding, checking and restarting the phone until Display
 * has said that USB access is on. Pure: the USB worker (fogona_supervisor.h)
 * calls it for every vendor request, the host tests call it too. */

/* For TEST IMAGES ONLY (build.py VIOLET_TEST_USB_PROMPTS, refused in a
 * release): a computer may also see and answer the phone's own questions and
 * its passcode pad, with USB access on; and read why a start failed, before
 * Display has said anything. The mark is how tools/ota_bundle.py knows such an
 * image, and does not sign it with the release key. */
#ifdef FOGONA_USB_TEST_PROMPTS
#define FG_USB_TEST_IMAGE 1
#define FG_USB_TEST_MARK "VIOLETUSBTESTIMAGE"
#else
#define FG_USB_TEST_IMAGE 0
#define FG_USB_TEST_MARK ""
#endif

/* Display's word in its status page (runtime/protocol.rs USB_WORD, USB_*).
 * Every bit is a permission, so a blank page or another value allows nothing. */
enum { FG_USB_WORD = 451 };
enum {
  FG_USB_TAG = 0x55534200u,
  FG_USB_ON = 1u,       /* turned on, and /data is open */
  FG_USB_UNLOCKED = 2u, /* not locked behind a passcode */
  FG_USB_CLEAR = 4u,    /* no passcode pad and no question on the glass */
  FG_USB_SETUP = 8u,    /* not set up yet: no passcode, /data open */
};
/* The word of the install control page that counts injected touches: the Open
 * Runtime does not take an update agreed to with one (trusted_ui.rs). */
enum { FG_USB_TOUCHES = 56 };

enum fg_usb_answer { FG_USB_REFUSE, FG_USB_HEALTH, FG_USB_YES };

/* Display has said nothing (it has not started, or the system is stopping). */
static inline _Bool fg_usb_silent(unsigned word) { return (word & 0xffffff00u) != FG_USB_TAG; }

static inline unsigned fg_usb_bits(unsigned word) {
  return fg_usb_silent(word) ? 0u : word & 0xffu;
}

/* The answer to one vendor request. FG_USB_HEALTH: the short text below in
 * place of the whole status. */
static inline enum fg_usb_answer fg_usb_may(unsigned bmReq, unsigned bReq, unsigned wVal, unsigned word, _Bool test) {
  unsigned bits = fg_usb_bits(word);
  _Bool on = (bits & FG_USB_ON) && ((bits & FG_USB_UNLOCKED) || test);
  _Bool glass = on && ((bits & FG_USB_CLEAR) || test);
  _Bool setup = (bits & FG_USB_SETUP) && (bits & FG_USB_UNLOCKED);
  _Bool ok = 0;
  if (bmReq == 0xc0u) switch (bReq) {
    case 0x51: return on ? FG_USB_YES : FG_USB_HEALTH;
    case 0x48: ok = on || setup; break; /* installs: the serials */
    case 0x52:
      /* VCH1 includes code addresses. Require positive, unlocked consent
       * even on the test image; the legacy log keeps its existing policy. */
      if (wVal == 0xffffu)
        ok = (bits & (FG_USB_ON | FG_USB_UNLOCKED | FG_USB_CLEAR)) ==
             (FG_USB_ON | FG_USB_UNLOCKED | FG_USB_CLEAR);
      else
        ok = on || (test && fg_usb_silent(word));
      break; /* the kernel's log */
    case 0x57: ok = on; break; /* Wi-Fi counters */
    case 0x55: ok = glass; break; /* the screen */
  }
  if (bmReq == 0x40u) switch (bReq) {
    case 0x5e: case 0x5f: ok = 1; break; /* restart: holding the keys does the same */
    case 0x49: case 0x4a: case 0x4b: ok = on || setup; break; /* installs: the Open Runtime asks again */
    case 0x4e: ok = on; break; /* the audio bench */
    case 0x54: ok = glass; break; /* a touch */
    case 0x56: /* the fingerprint service; 2, 6 and 7 say whose finger opens the phone */
      ok = wVal == 2u || wVal == 6u || wVal == 7u ? on && test
         : on && (wVal == 1u || (wVal >= 3u && wVal <= 5u) || wVal == 8u || wVal == 9u);
      break;
  }
  return ok ? FG_USB_YES : FG_USB_REFUSE;
}

/* A finger held down from the cable (`sample`, the Touch mailbox) when it may
 * no longer touch: the same place, lifted. Otherwise 0, nothing to do. */
static inline unsigned fg_usb_lift(unsigned sample, unsigned word, _Bool test) {
  if ((sample >> 30) != 3u || fg_usb_may(0x40u, 0x54u, 0, word, test) == FG_USB_YES) return 0;
  return sample & ~(1u << 30);
}

/* Whether putting `next` in the Touch mailbox after `last` is a touch of the
 * cable's that the Open Runtime has to hear of: anything sent, and the end of
 * a finger held down, however it ends (a lift, a bus reset, the cable gone). */
static inline _Bool fg_usb_touched(unsigned last, unsigned next, _Bool test) {
  return !test && ((next >> 31) || (last >> 30) == 3u);
}

/* usb_access in the status: 0 off, or not known before /data is open; 1 on;
 * 2 on and waiting for the phone to be unlocked. */
static inline unsigned fg_usb_state(unsigned word) {
  unsigned bits = fg_usb_bits(word);
  return !(bits & FG_USB_ON) ? 0u : bits & FG_USB_UNLOCKED ? 1u : 2u;
}

static unsigned fg_append_str(unsigned char *dst, unsigned pos, unsigned cap, const char *s) {
  while (*s && pos < cap) dst[pos++] = (unsigned char)*s++;
  return pos;
}
static unsigned fg_append_hex(unsigned char *dst, unsigned pos, unsigned cap, unsigned long v) {
  static const char d[] = "0123456789abcdef";
  pos = fg_append_str(dst, pos, cap, "0x");
  int started = 0;
  for (int sh = 60; sh >= 0 && pos < cap; sh -= 4) {
    unsigned x = (unsigned)((v >> sh) & 15u);
    if (x || started || sh == 0) { dst[pos++] = (unsigned char)d[x]; started = 1; }
  }
  return pos;
}
static unsigned fg_append_kv(unsigned char *dst, unsigned pos, unsigned cap, const char *k, unsigned long v) {
  pos = fg_append_str(dst, pos, cap, k);
  pos = fg_append_hex(dst, pos, cap, v);
  if (pos < cap) dst[pos++] = '\n';
  return pos;
}

/* The whole status has these four too (fg_build_status). */
static unsigned fg_usb_lines(unsigned char *dst, unsigned p, unsigned cap, unsigned word, unsigned healthy) {
  p = fg_append_kv(dst, p, cap, "healthy      ", healthy);
  p = fg_append_kv(dst, p, cap, "usb_access   ", fg_usb_state(word));
  p = fg_append_kv(dst, p, cap, "usb_private  ", !fg_usb_silent(word) && !(word & FG_USB_CLEAR));
  p = fg_append_kv(dst, p, cap, "usb_test_image ", FG_USB_TEST_IMAGE);
  if (!FG_USB_TEST_IMAGE) return p;
  p = fg_append_str(dst, p, cap, "usb_test_mark " FG_USB_TEST_MARK);
  return fg_append_str(dst, p, cap, "\n");
}

/* The status anyone may read: whether the phone works, and what to turn on.
 * No log, no name or number of this phone, no sensor and no address. */
#define FG_USB_HEALTH_PREVIOUS(X) \
  X("prev_epoch   ", prev_epoch) X("prev_usb     ", prev_usb) X("prev_stage   ", prev_stage)
#define FG_USB_HEALTH_PREVIOUS_USB(X) \
  X("prev_wire    ", prev_wire) X("prev_usb_phase ", prev_usb_phase) X("prev_usb_reset ", prev_usb_reset) \
  X("prev_usb_connect ", prev_usb_connect) X("prev_usb_setup ", prev_usb_setup) \
  X("prev_usb_cmd_error ", prev_usb_cmd_error)
#define FG_USB_HEALTH_SLOT(X) \
  X("mark_attempts ", mark_attempts) X("mark_result ", mark_result) X("watchdog_on ", watchdog_on) \
  X("slot_trial ", slot_trial)
#define FG_USB_HEALTH_BATTERY(X) \
  X("battery_sample ", battery_sample) X("battery_temp ", battery_temp) X("battery_ma   ", battery_ma)
#define FG_USB_HEALTH_HEAT(X) X("tsens_big_mc   ", tsens_big_mc) X("tsens_little_mc ", tsens_little_mc)
#define FG_USB_HEALTH_NOW(X) \
  X("reboot_error ", reboot_error) X("wire_stage   ", wire_stage) X("tk_ready     ", tk_ready) \
  X("usb_phase    ", usb_phase) X("usb_reset    ", usb_reset) X("usb_connect  ", usb_connect) \
  X("usb_setup    ", usb_setup) X("usb_cmd_error ", usb_cmd_error) X("usb_reinit   ", usb_reinit) \
  X("started_mask ", started_mask) X("generation   ", generation) X("check_line   ", check_line) \
  X("check_err    ", check_err) X("stop_caller  ", stop_caller) X("last_fault0  ", last_fault0) \
  X("open_fault0  ", open_fault0)
#define FG_USB_FIELD(key, name) unsigned long name;
struct fg_usb_health {
  unsigned word, healthy;
  _Bool has_previous, has_previous_usb, has_battery, has_heat;
  /* All six words of the last fault and of the Open Runtime's: in a test image
   * only (else NULL), and told only while Display is silent. */
  const volatile unsigned *last_fault, *open_fault;
  FG_USB_HEALTH_PREVIOUS(FG_USB_FIELD) FG_USB_HEALTH_PREVIOUS_USB(FG_USB_FIELD) FG_USB_HEALTH_SLOT(FG_USB_FIELD)
  FG_USB_HEALTH_BATTERY(FG_USB_FIELD) FG_USB_HEALTH_HEAT(FG_USB_FIELD) FG_USB_HEALTH_NOW(FG_USB_FIELD)
};
#undef FG_USB_FIELD

static unsigned fg_usb_health_text(unsigned char *dst, unsigned cap, const struct fg_usb_health *h) {
#define FG_USB_LINE(key, name) p = fg_append_kv(dst, p, cap, key, h->name);
  unsigned p = fg_append_str(dst, 0, cap, "=== VioletOS AArch64 (fogona) ===\n");
  if (h->has_previous) { FG_USB_HEALTH_PREVIOUS(FG_USB_LINE) }
  if (h->has_previous_usb) { FG_USB_HEALTH_PREVIOUS_USB(FG_USB_LINE) }
  FG_USB_HEALTH_SLOT(FG_USB_LINE)
  if (h->has_battery) { FG_USB_HEALTH_BATTERY(FG_USB_LINE) }
  if (h->has_heat) { FG_USB_HEALTH_HEAT(FG_USB_LINE) }
  FG_USB_HEALTH_NOW(FG_USB_LINE)
#undef FG_USB_LINE
  for (unsigned i = 1; i < 6 && fg_usb_silent(h->word) && h->last_fault && h->open_fault; i++) {
    char last[] = "last_fault0  ", open[] = "open_fault0  ";
    last[10] = open[10] = (char)('0' + i);
    p = fg_append_kv(dst, p, cap, last, h->last_fault[i]);
    p = fg_append_kv(dst, p, cap, open, h->open_fault[i]);
  }
  return fg_usb_lines(dst, p, cap, h->word, h->healthy);
}
