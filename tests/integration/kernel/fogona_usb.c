// The shipped USB scheduling decision, exercised by the core 0 model.
#include "usb_schedule.h"
unsigned violet_fogona_usb_priority(unsigned timekeeper_ready, unsigned polling_priority) {
  return fg_usb_priority(timekeeper_ready, polling_priority);
}
// The shipped watchdog decision (README "Going back by itself").
#include "trial_watchdog.h"
int violet_fogona_trial_watchdog(struct trial_watchdog *w, unsigned long long now, unsigned long long second,
                                 _Bool on_trial, unsigned mark) {
  return trial_watchdog_step(w, now, second, on_trial, mark);
}
unsigned violet_fogona_mark_result(_Bool ok, unsigned answer) { return trial_mark_result(ok, answer); }
// The shipped check of what a computer on the cable may ask (README "USB access").
#include "usb_access.h"
int violet_fogona_usb_may(unsigned bm, unsigned b, unsigned value, unsigned word, _Bool test) {
  return fg_usb_may(bm, b, value, word, test);
}
unsigned violet_fogona_usb_lift(unsigned sample, unsigned word, _Bool test) { return fg_usb_lift(sample, word, test); }
int violet_fogona_usb_touched(unsigned last, unsigned next, _Bool test) { return fg_usb_touched(last, next, test); }
int violet_fogona_usb_test_image(void) { return FG_USB_TEST_IMAGE; }
// The text anyone may read, with every field there and full of a marker; `faults`: as a test
// image fills it (fogona_supervisor.h fg_build_health).
unsigned violet_fogona_usb_health(unsigned char *dst, unsigned cap, unsigned word, _Bool faults) {
  static const volatile unsigned words[6] = {1, 2, 3, 4, 5, 6};
  struct fg_usb_health h;
  __builtin_memset(&h, 0xa5, sizeof h);
  h.word = word;
  h.last_fault = h.open_fault = faults ? words : 0;
  h.healthy = h.has_previous = h.has_previous_usb = h.has_battery = h.has_heat = 1;
  return fg_usb_health_text(dst, cap, &h);
}
// The shipped care of the control endpoint's transfers, on a model of the controller: one
// transfer resource for each direction, numbered from 0.
#define FG_DEPCMD_FAILED ((0xfu << 12) | (1u << 10))
static _Bool usb_taken[2], usb_broken;
static unsigned fg_depcmd(unsigned ep, unsigned cmd, unsigned p0, unsigned p1, unsigned p2) {
  (void)p0, (void)p1, (void)p2;
  if ((cmd & 0xfu) == 6) {
    if (usb_taken[ep] || usb_broken) return 1u << 12;
    usb_taken[ep] = 1;
    return ep << 16;
  }
  if ((cmd & 0xfu) == 8 && ((cmd >> 16) & 0x7fu) == ep) usb_taken[ep] = 0;
  return 0;
}
static void fg_usb_delay_us(unsigned us) { (void)us; }
#include "usb_ep0.h"
void violet_fogona_ep0_reset(_Bool broken) {
  usb_broken = broken;
  usb_taken[0] = usb_taken[1] = 0;
  fg_ep0_active[0] = fg_ep0_active[1] = 0;
}
_Bool violet_fogona_ep0_start(unsigned ep) { return fg_ep0_start(ep, 0, 0), fg_ep0_active[ep]; }
void violet_fogona_ep0_end(unsigned ep) { fg_ep0_end(ep); }
_Bool violet_fogona_ep0_stuck(_Bool idle) { return fg_ep0_stuck(idle); }
_Bool violet_fogona_ep0_needs_empty(unsigned sent, unsigned asked) { return fg_ep0_needs_empty(sent, asked); }
