import contextlib
import io
import json
import unittest
from unittest.mock import patch

import wifi_soak as w


def sample(**updates):
    return {**dict.fromkeys(w.COUNTERS, 0), "wifi_stage": 6, "wifi_dhcp_ok": 1, **updates}


def observe(*pages):
    soak = w.Soak(max_gap=3)
    for stamp, page in enumerate(pages):
        soak.observe(stamp, page)
    return soak.result()


class SoakTests(unittest.TestCase):
    def test_whitelist_and_strict_numbers(self):
        page = sample(wifi_gtk_install_seen=0, wifi_rx_delivered=33)
        raw = b"unknown omitted\n" + b"\n".join(f"{k} 0x{v:x}".encode() for k,v in page.items())
        self.assertEqual(w.parse_page(raw), page)
        for suffix in (b"\nwifi_stage 6", b"\nwifi_stage extra 6"):
            with self.assertRaises(ValueError):
                w.parse_page(raw + suffix)
        for bad in (b"-4", b"0x100000000", b"4294967296", b"1e4", b"2 extra"):
            with self.assertRaisesRegex(ValueError, "^invalid_counter$"):
                w.parse_page(raw.replace(b"wifi_rx_delivered 0x21", b"wifi_rx_delivered " + bad))
        with self.assertRaisesRegex(ValueError, "^invalid_counter$"):
            w.parse_page(raw.replace(b"wifi_gtk_install_seen 0x0", b"wifi_gtk_install_seen 2"))
        with self.assertRaisesRegex(ValueError, "^missing_counters$"):
            w.parse_page(b"wifi_stage 6")

    def test_historical_events_are_baseline_only(self):
        a = sample(wifi_rekeys=18, wifi_gtk_install_seen=1, wifi_key_install_fail=4)
        r = observe(a, {**a, "wifi_rx_delivered": 3})
        self.assertEqual(r["outcome"], "stable_no_observed_rekey")
        self.assertEqual(r["gtk"], "already_confirmed_before_baseline")
        self.assertEqual((r["group_reply_submissions"], r["failures"]), (0, {}))

    def test_live_witness_requires_no_submission_order(self):
        a = sample(wifi_gtk_install_seen=0)
        r = observe(a, {**a, w.WITNESS: 1})
        self.assertEqual(r["outcome"], "stable_with_confirmed_group_install")
        self.assertEqual(r["gtk"], "confirmed_during_interval")
        self.assertEqual(r["group_reply_submissions"], 0)

    def test_legacy_submissions_and_keepalive_are_separate(self):
        a = sample(wifi_keepalive_submissions=1)
        r = observe(a, {**a, w.REPLIES: 2, "wifi_keepalive_submissions": 2})
        self.assertEqual(r["outcome"], "stable_with_group_reply_submissions")
        self.assertEqual(r["gtk"], "confirmation_field_absent")
        self.assertEqual(r["keepalive_config_submissions"], 1)
        r = observe(a, {**a, "wifi_keepalive_submissions": 2})
        self.assertEqual(r["outcome"], "no_counter_progress")

    def test_failure_or_new_lease_invalidates_simultaneous_witness(self):
        a = sample(wifi_gtk_install_seen=0)
        for key in (*w.FAILURES, "wifi_dhcp_ok", "wifi_stage"):
            b = {**a, w.WITNESS: 1, key: 2}
            r = observe(a,b)
            self.assertNotEqual(r["gtk"], "confirmed_during_interval")
            self.assertEqual(r["outcome"], "failure_observed" if key in w.FAILURES else "incomplete")
        self.assertEqual(observe(sample(wifi_dhcp_ok=0), a)["outcome"], "incomplete")

    def test_resets_wraps_and_changed_schema_do_not_bridge(self):
        a = sample(wifi_gtk_install_seen=0, wifi_tx_submitted=0xffffffff)
        for b in ({**a, w.WITNESS: 1, "wifi_tx_submitted": 0},
                  {k:v for k,v in a.items() if k != w.WITNESS}):
            r = observe(a,b)
            self.assertEqual(r["outcome"], "incomplete")
            self.assertNotEqual(r["gtk"], "confirmed_during_interval")
            self.assertEqual(r["intervals"], 0)
        self.assertIn("counter_reset_or_wrap", observe({**a,w.WITNESS:1},a)["observation_issues"])

    def test_clock_and_gap_invalidate_comparisons(self):
        for stamp, issue in [(10,"clock"), (9,"clock"), (float("nan"),"clock"), (13.01,"gap")]:
            s = w.Soak(3)
            s.observe(10,sample(wifi_gtk_install_seen=0))
            s.observe(stamp,sample(wifi_gtk_install_seen=1))
            r=s.result()
            self.assertEqual(r["outcome"],"incomplete")
            self.assertIn(issue,r["observation_issues"])
            self.assertNotEqual(r["gtk"],"confirmed_during_interval")
        self.assertEqual(observe(sample(),sample())["outcome"], "no_counter_progress")
        self.assertEqual(observe(sample())["outcome"], "incomplete")

    def test_bad_read_breaks_chain_even_if_counters_increase(self):
        s=w.Soak(3)
        s.observe(1,sample(wifi_gtk_install_seen=0))
        s.observe(2,None,"usb_read_failed")
        s.observe(3,sample(wifi_gtk_install_seen=1,wifi_rekeys=8))
        r=s.result()
        self.assertEqual(r["observation_issues"], {"usb_read_failed": 1})
        self.assertEqual(r["intervals"],0)
        self.assertEqual(r["group_reply_submissions"],0)
        self.assertEqual(r["gtk"],"confirmation_time_unattributed")

    def test_only_explicit_location_and_health_command(self):
        raw=b"\n".join(f"{k} {v}".encode() for k,v in sample().items())
        with patch.object(w.subprocess,"run") as call:
            call.return_value.stdout=raw
            self.assertEqual(w.read_page("fogona-host","0xabc"),sample())
            self.assertEqual(call.call_args.args[0],["fogona-host","--location","0xabc","wifi-health"])
            self.assertEqual(call.call_args.kwargs["stderr"],w.subprocess.DEVNULL)

    def test_run_covers_first_read_to_final_sample_without_hardware(self):
        values=iter([500.,530.,545.])
        pages=[sample(),sample(wifi_rx_delivered=2),sample(wifi_rx_delivered=3)]
        output=io.StringIO()
        with patch.object(w,"read_page",side_effect=pages),patch.object(w,"needed",return_value=None), \
             patch.object(w,"clock",side_effect=values), \
             patch.object(w.time,"sleep") as sleep,contextlib.redirect_stdout(output):
            self.assertEqual(w.run("unused","0x1",45,30),0)
        self.assertEqual([c.args[0] for c in sleep.call_args_list],[30,15])
        self.assertEqual(json.loads(output.getvalue())["elapsed_s"],45)

    def test_a_phone_that_keeps_the_computer_out_stops_the_soak_at_the_start(self):
        said=io.StringIO()
        status=b"healthy      0x1\nusb_access   0x0\n"
        with patch.object(w.subprocess,"run") as call,patch.object(w,"read_page") as read, \
             contextlib.redirect_stderr(said):
            call.return_value.stdout=status
            self.assertEqual(w.run("fogona-host","0xabc",45,30),4)
            read.assert_not_called()
        self.assertEqual(said.getvalue().strip(),w.usb_access.OFF)

    def test_access_lost_during_the_soak_is_named_and_breaks_the_chain(self):
        output=io.StringIO()
        gone=w.subprocess.CalledProcessError(4,"fogona-host")
        with patch.object(w,"read_page",side_effect=[sample(),gone,sample()]), \
             patch.object(w,"needed",return_value=None),patch.object(w,"clock",side_effect=iter([0.,30.,60.])), \
             patch.object(w.time,"sleep"),contextlib.redirect_stdout(output):
            self.assertEqual(w.run("unused","0x1",60,30),2)
        self.assertEqual(json.loads(output.getvalue())["observation_issues"],{"usb_access_refused":1})

    def test_modem_state_changes_fails_soak_and_blocks_witness(self):
        base = sample(modem_state_changes=0, **{w.WITNESS: 0})
        crashed = sample(
            modem_state_changes=1,
            wifi_tx_submitted=5,
            wifi_rx_delivered=5,
            **{w.WITNESS: 1},
        )
        r = observe(base, crashed)
        self.assertEqual(r["outcome"], "failure_observed")
        self.assertEqual(r["failures"], {"modem_state_changes": 1})
        self.assertNotEqual(r["gtk"], "confirmed_during_interval")
        raw = "\n".join(f"{k} 0x{v:x}" for k, v in crashed.items()).encode("ascii")
        self.assertEqual(w.parse_page(raw), crashed)


if __name__ == "__main__":
    unittest.main()
