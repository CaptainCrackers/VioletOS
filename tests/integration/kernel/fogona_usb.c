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
