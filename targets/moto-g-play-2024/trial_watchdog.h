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

/* USB status mark_result, from Storage's reply to a request to mark the slot
 * (storage.rs "OTAK": 0 marked before, 1 marked now, 2 held, as this start
 * is only a try and the next restart goes back): 0 none yet, 1 or 2 marked,
 * 3 refused or failed, 4 held. */
enum { TRIAL_MARK_FAILED = 3, TRIAL_MARK_HELD = 4 };
static inline unsigned trial_mark_result(_Bool ok, unsigned answer) {
  if (!ok || answer > 2) return TRIAL_MARK_FAILED;
  return answer == 2 ? TRIAL_MARK_HELD : 1 + answer;
}

/* `mark`: the last such result. It is first asked after 20 s of health. A
 * try that got that far has proved as much as a marked slot: it runs for as
 * long as its owner likes. Only a slot known to be on trial has a time
 * limit. A proven slot or an image started by `fastboot boot` has none, and
 * there a refused mark must not reset a phone that works. On a trial it is a
 * failure: the request is repeated, and the limit ends a start that cannot
 * be marked. */
static inline enum trial_watchdog_do trial_watchdog_step(struct trial_watchdog *w, unsigned long long now,
                                                         unsigned long long ticks_per_second,
                                                         _Bool on_trial, unsigned mark) {
  if (on_trial) w->trial = 1;
  if (mark == 1 || mark == 2 || mark == TRIAL_MARK_HELD || (mark && !w->trial)) return TRIAL_WATCHDOG_OFF;
  if (!w->first) w->first = now;
  if (w->trial && now - w->first > TRIAL_LIMIT_S * ticks_per_second) w->late = 1;
  return w->late ? TRIAL_WATCHDOG_BITE : TRIAL_WATCHDOG_PET;
}
