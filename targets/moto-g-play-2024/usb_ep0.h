#pragma once

/* The transfers of the control endpoint, EP0 OUT (0) and EP0 IN (1). Each has
 * one transfer resource in the controller: Start Transfer takes it and
 * answers with its index, completion or End Transfer gives it back, and a
 * start while it is taken is refused. The includer brings fg_depcmd,
 * fg_usb_delay_us and FG_DEPCMD_FAILED; the host tests bring a model. */
static unsigned fg_ep0_rsc[2], fg_ep0_active[2], fg_ep0_refused;

static void fg_ep0_end(unsigned ep) {
  if (!fg_ep0_active[ep]) return;
  /* Index 0 is a transfer like any other (EP0 OUT has it). Left running, it
   * keeps its resource, and no request is answered from then on, also after
   * the cable was out. */
  fg_depcmd(ep, 8 | (1u << 11) | (fg_ep0_rsc[ep] << 16), 0, 0, 0);
  fg_usb_delay_us(100);
  fg_ep0_active[ep] = 0;
}
static void fg_ep0_start(unsigned ep, unsigned trb_high, unsigned trb_low) {
  unsigned r = fg_depcmd(ep, 6, trb_high, trb_low, 0);
  fg_ep0_active[ep] = !(r & FG_DEPCMD_FAILED);
  if (fg_ep0_active[ep]) fg_ep0_rsc[ep] = (r >> 16) & 0x7fu;
}

/* Asked every half second, after a try to wait for the next request when none
 * is under way (`idle`): true once four tries in a row were refused. Then only
 * a reset of the controller brings USB back. */
enum { FG_EP0_REFUSALS = 4 };
static _Bool fg_ep0_stuck(_Bool idle) {
  if (!idle || fg_ep0_active[0]) fg_ep0_refused = 0;
  else if (++fg_ep0_refused >= FG_EP0_REFUSALS) {
    fg_ep0_refused = 0;
    return 1;
  }
  return 0;
}

/* An answer shorter than what was asked ends with a packet that is not full.
 * When its length fills whole packets, an empty one has to follow, or the
 * computer keeps waiting for the rest. */
static inline _Bool fg_ep0_needs_empty(unsigned sent, unsigned asked) {
  return sent && sent < asked && !(sent & 63u);
}
