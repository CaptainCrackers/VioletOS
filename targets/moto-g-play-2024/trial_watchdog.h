#pragma once

/* When the AP watchdog that the loader armed is served, left alone or
 * switched off (README "Going back by itself"). Pure: the supervisor's
 * health check calls it every 100 ms, the host tests call it too. */
enum { TRIAL_LIMIT_S = 15 * 60 };
/* "TRIA", Storage's word that the running image is in a slot not yet marked
 * successful (services/storage/storage.rs READY_PAGE, word 7). */
enum { TRIAL_WORD = 7, TRIAL_MARK = 0x41495254 };

enum trial_watchdog_do {
  TRIAL_WATCHDOG_PET,
  TRIAL_WATCHDOG_OFF,  /* the start proved healthy: never again a reset by it */
  TRIAL_WATCHDOG_BITE, /* leave it alone: it resets the phone */
};

/* Outlives a rebuild of the components, so a system that keeps failing
 * cannot restart its time. */
struct trial_watchdog {
  unsigned long long first;
  _Bool trial, late;
};

/* `mark`: the last answer to a request to mark the slot (USB status
 * mark_result): 0 none yet, 1 or 2 marked, 3 refused or failed. It is first
 * asked after 20 s of health. Only a slot known to be on trial has a time
 * limit. A proven slot or an image started by `fastboot boot` has none, and
 * there a refused mark must not reset a phone that works. On a trial it is a
 * failure: the request is repeated, and the limit ends a start that cannot
 * be marked. */
static inline enum trial_watchdog_do trial_watchdog_step(struct trial_watchdog *w, unsigned long long now,
                                                         unsigned long long ticks_per_second,
                                                         _Bool on_trial, unsigned mark) {
  if (on_trial) w->trial = 1;
  if (mark == 1 || mark == 2 || (mark && !w->trial)) return TRIAL_WATCHDOG_OFF;
  if (!w->first) w->first = now;
  if (w->trial && now - w->first > TRIAL_LIMIT_S * ticks_per_second) w->late = 1;
  return w->late ? TRIAL_WATCHDOG_BITE : TRIAL_WATCHDOG_PET;
}
