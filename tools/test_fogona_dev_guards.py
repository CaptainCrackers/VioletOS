"""Developer helpers must never infer a handset or accept remote failures."""
from subprocess import CompletedProcess
import unittest
from unittest.mock import patch

import moto
import violet_dev


class DeveloperGuards(unittest.TestCase):
    def test_no_default_serial(self):
        with patch.object(moto, "SERIAL", ""), patch.object(moto, "run") as run:
            with self.assertRaises(SystemExit):
                moto.to_bootloader()
            run.assert_not_called()

    def test_exact_unambiguous_fastboot_only(self):
        for listing in ("TEST2 fastboot", "TEST fastboot\nPEER fastboot"):
            with patch.object(moto, "SERIAL", "TEST"), patch.object(moto, "run", return_value=(0, listing)), \
                    patch.object(moto, "host") as host:
                with self.assertRaises(SystemExit):
                    moto.to_bootloader()
                host.assert_not_called()

    def test_generic_usb_serial_cannot_trigger_reboot(self):
        with patch.object(moto, "SERIAL", "TEST"), patch.object(moto, "run", return_value=(0, "")), \
                patch.object(moto, "host", return_value="androidboot.serialno=TEST2 boot") as host:
            with self.assertRaises(SystemExit):
                moto.to_bootloader()
            host.assert_called_once_with("log")

    def test_remote_failed_after_okay_is_not_success(self):
        failure = "Sending 'boot_a' OKAY\nWriting 'boot_a' FAILED (remote: refused)"
        with patch.object(moto, "SERIAL", "TEST"), patch.object(moto, "run", return_value=(0, failure)):
            with self.assertRaises(SystemExit):
                moto.fastboot("flash", "boot_a", "image")
        argv = ["fastboot", "-s", "TEST", "flash", "boot_a", "image"]
        with patch.object(violet_dev.subprocess, "run", return_value=CompletedProcess(argv, 0, "", failure)):
            with self.assertRaises(violet_dev.DevToolError):
                violet_dev._run_safe_fastboot(argv)


if __name__ == "__main__":
    unittest.main()
