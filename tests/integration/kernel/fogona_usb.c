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
