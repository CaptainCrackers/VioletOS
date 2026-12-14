"""Observe an already connected Fogona through the numeric wifi-health USB page.

The phone answers it only while Settings, USB access is on (and the phone unlocked)."""
import argparse
from collections import Counter
import json
import math
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time

sys.path.append(str(Path(__file__).resolve().parents[2] / "tools"))
import usb_access


FAILURES = (
    "wifi_link_lost", "wifi_transport_lost", "wifi_dhcp_fail", "wifi_auth_fail",
    "wifi_assoc_fail", "wifi_eapol_fail", "wifi_key_install_fail", "wifi_stop_timeouts",
    "wifi_peer_disconnect", "wifi_kickout",
)
REPLIES = "wifi_rekeys"
WITNESS = "wifi_gtk_install_seen"
OPTIONAL_FAILURES = ("modem_state_changes",)
COUNTERS = (*FAILURES, REPLIES, "wifi_dhcp_ok", "wifi_tx_submitted", "wifi_rx_delivered")
REQUIRED = {*COUNTERS, "wifi_stage"}
ALLOWED = REQUIRED | {WITNESS, "wifi_keepalive_submissions", *OPTIONAL_FAILURES}
NUMBER = re.compile(rb"(?:0[xX][0-9a-fA-F]{1,8}|[0-9]{1,10})")


def parse_page(raw):
    """Ignore other fields, including the event ring. Never echo raw USB text."""
    page = {}
    for line in raw.splitlines():
        fields = line.split()
        if not fields:
            continue
        name = fields[0].decode("ascii", errors="replace")
        if name not in ALLOWED:
            continue
        if name in page or len(fields) != 2 or not NUMBER.fullmatch(fields[1]):
            raise ValueError("invalid_counter")
        number = fields[1]
        value = int(number, 16 if number.lower().startswith(b"0x") else 10)
        if value > 0xffffffff or (name == WITNESS and value > 1):
            raise ValueError("invalid_counter")
        page[name] = value
    if not REQUIRED <= page.keys():
        raise ValueError("missing_counters")
    return page


class Soak:
    def __init__(self, max_gap):
        self.max_gap = max_gap
        self.last_time = None
        self.first_time = None
        self.previous = None
        self.samples = self.intervals = 0
        self.issues = Counter()
        self.deltas = Counter()
        self.witnessed = False
        self.seen_sticky_set = False
        self.baseline_witness = None

    def observe(self, stamp, page=None, error=None):
        """All deltas belong to successive valid samples of the same connection."""
        if not math.isfinite(stamp) or (self.last_time is not None and stamp <= self.last_time):
            self.issues["clock"] += 1
            self.previous = None
            return
        if self.first_time is None:
            self.first_time = stamp
        if self.last_time is not None and stamp - self.last_time > self.max_gap:
            self.issues["gap"] += 1
            self.previous = None
        self.last_time = stamp
        previous, self.previous = self.previous, page
        if page is None:
            self.issues[error or "read_failed"] += 1
            return
        if self.samples == 0:
            self.baseline_witness = page.get(WITNESS)
        self.samples += 1
        self.seen_sticky_set |= page.get(WITNESS) == 1
        if page["wifi_stage"] != 6 or page["wifi_dhcp_ok"] == 0:
            self.issues["no_connected_lease"] += 1
        if previous is None:
            return
        if previous.keys() != page.keys():
            self.issues["schema_changed"] += 1
            return
        counts = page.keys() - {"wifi_stage"}
        if any(page[k] < previous[k] for k in counts):
            self.issues["counter_reset_or_wrap"] += 1
            return
        delta = {k: page[k] - previous[k] for k in counts}
        self.deltas.update({k: v for k, v in delta.items() if k != WITNESS})
        self.intervals += 1
        if delta["wifi_dhcp_ok"]:
            self.issues["lease_changed"] += 1
        if (previous["wifi_stage"] == page["wifi_stage"] == 6 and previous["wifi_dhcp_ok"] > 0
                and not delta["wifi_dhcp_ok"] and not any(delta.get(k) for k in FAILURES + OPTIONAL_FAILURES)
                and delta.get(WITNESS) == 1):
            self.witnessed = True

    def result(self):
        failures = {k: self.deltas[k] for k in FAILURES + OPTIONAL_FAILURES if self.deltas[k]}
        if self.witnessed:
            gtk = "confirmed_during_interval"
        elif self.baseline_witness == 1:
            gtk = "already_confirmed_before_baseline"
        elif self.seen_sticky_set:
            gtk = "confirmation_time_unattributed"
        elif self.baseline_witness == 0:
            gtk = "no_new_confirmation_observed"
        else:
            gtk = "confirmation_field_absent"
        if failures:
            outcome = "failure_observed"
        elif self.issues or not self.intervals:
            outcome = "incomplete"
        elif self.witnessed:
            outcome = "stable_with_confirmed_group_install"
        elif self.deltas[REPLIES]:
            outcome = "stable_with_group_reply_submissions"
        elif self.deltas["wifi_rx_delivered"] or self.deltas["wifi_tx_submitted"]:
            outcome = "stable_no_observed_rekey"
        else:
            outcome = "no_counter_progress"
        return {"outcome": outcome, "samples": self.samples, "intervals": self.intervals,
                "elapsed_s": round(self.last_time - self.first_time, 3) if self.first_time is not None else 0,
                "gtk": gtk, "group_reply_submissions": self.deltas[REPLIES],
                "rx_delivered": self.deltas["wifi_rx_delivered"], "tx_submitted": self.deltas["wifi_tx_submitted"],
                "keepalive_config_submissions": self.deltas.get("wifi_keepalive_submissions"),
                "failures": failures, "observation_issues": dict(self.issues)}


def read_page(host, location):
    proc = subprocess.run([host, "--location", location, "wifi-health"], stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL, timeout=4, check=True)
    return parse_page(proc.stdout)


def needed(host, location):
    """What to do on the phone before it answers, or None."""
    try:
        proc = subprocess.run([host, "--location", location, "status"], stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL, timeout=40)
    except (OSError, subprocess.SubprocessError):
        return None
    return usb_access.needed(proc.stdout)


def clock():
    return time.clock_gettime(getattr(time, "CLOCK_BOOTTIME", time.CLOCK_MONOTONIC))


def run(host, location, seconds, interval):
    # Anchor the requested window to the first completed read, including failed reads.
    refused = needed(host, location)
    if refused:
        print(refused, file=sys.stderr)
        return usb_access.REFUSED
    soak = Soak(max_gap=2 * interval)
    deadline = None
    while True:
        page, error = None, None
        try:
            page = read_page(host, location)
        except subprocess.CalledProcessError as exc:
            error = "usb_access_refused" if exc.returncode == usb_access.REFUSED else "usb_read_failed"
        except (OSError, subprocess.SubprocessError):
            error = "usb_read_failed"
        except ValueError as exc:
            error = str(exc)  # parse_page supplies only fixed error codes.
        stamp = clock()
        soak.observe(stamp, page, error)
        if deadline is None:
            deadline = stamp + seconds
        if stamp >= deadline:
            break
        time.sleep(min(interval, deadline - stamp))
    result = soak.result()
    print(json.dumps(result, sort_keys=True))
    if result["outcome"] == "failure_observed":
        return 1
    return 0 if result["outcome"].startswith("stable_") else 2


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", default="fogona-host", help="Fogona USB host executable")
    parser.add_argument("--location", required=True, help="verified Fogona USB location, as 0x plus hex digits")
    parser.add_argument("--seconds", type=int, required=True, help="observation duration")
    parser.add_argument("--interval", type=int, default=30, help="seconds between reads (default 30)")
    a = parser.parse_args()
    if not re.fullmatch(r"0[xX][0-9a-fA-F]{1,8}", a.location) or int(a.location, 16) == 0:
        parser.error("a nonzero hexadecimal USB location is required")
    if not 1 <= a.interval <= a.seconds:
        parser.error("duration must be at least one interval, and the interval at least one second")
    if shutil.which(a.host) is None:
        parser.error("Fogona USB host executable unavailable")
    raise SystemExit(run(a.host, a.location, a.seconds, a.interval))
