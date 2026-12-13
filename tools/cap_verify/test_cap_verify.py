"""Unit tests and live source-mutation tests for tools/cap_verify.

Run cleanly from the repository root in <2s:
    python3 -m unittest tools/cap_verify/test_cap_verify.py
    python3 -m unittest discover -s tools/cap_verify -p 'test_*.py'
"""
from __future__ import annotations

import contextlib
import io
import json
import multiprocessing
import os
from pathlib import Path
import re
import tempfile
import unittest

from tools.cap_verify.capdl import export_capdl
from tools.cap_verify.extract import ExprError, FogonaConfig, eval_c_expr, extract_fogona_graph, preprocess_c
from tools.cap_verify.model import ObjectKind, Rights
from tools.cap_verify.verify import AUTH_CONTROL, AUTH_READ, AUTH_WRITE, main as cli_main, verify_fogona

REPO_ROOT = Path(__file__).resolve().parents[2]
SUPERVISOR_C = REPO_ROOT / "system/supervisor/supervisor.c"
FOGONA_H = REPO_ROOT / "targets/moto-g-play-2024/fogona_supervisor.h"
COMMITTED_CDL = Path(__file__).resolve().parent / "fogona.cdl"


def _write_temp(tmpdir: str, name: str, content: str) -> Path:
    p = Path(tmpdir) / name
    p.write_text(content, encoding="utf-8")
    return p


class TestPreprocessorAndExpr(unittest.TestCase):
    """Low-level tests for C preprocessor and safe constant expression evaluator."""

    def test_preprocess_preserves_line_numbers(self) -> None:
        src = (
            "int a = 1;\n"
            "#ifdef ENABLED\n"
            "int b = 2;\n"
            "#else\n"
            "int b = 99;\n"
            "#endif\n"
            "/* multi\n"
            "   line comment */\n"
            "int c = 3;\n"
        )
        pp, _, _ = preprocess_c(src, {"ENABLED": 1})
        lines = pp.splitlines()
        self.assertEqual(lines[0], "int a = 1;")
        self.assertEqual(lines[2], "int b = 2;")
        self.assertEqual(lines[4], "")
        self.assertEqual(lines[8], "int c = 3;")

    def test_eval_c_expr_operators(self) -> None:
        env = {"PAGE": 4096, "BASE": 0x100000, "VM_AARCH64": 1}
        self.assertEqual(eval_c_expr("BASE + 4u * PAGE", env), 0x104000)
        self.assertEqual(eval_c_expr("VM_AARCH64 ? 21 : 20", env), 21)
        self.assertEqual(eval_c_expr("1u << 26", env), 1 << 26)
        self.assertEqual(eval_c_expr("!0", env), 1)
        self.assertEqual(eval_c_expr("!1", env), 0)

    def test_sel4_cap_rights_new_bit_order(self) -> None:
        # seL4_CapRights_new(allowGrantReply, allowGrant, allowRead, allowWrite)
        self.assertEqual(Rights.from_sel4_new(0, 0, 1, 0), Rights.READ)
        self.assertEqual(Rights.from_sel4_new(0, 0, 0, 1), Rights.WRITE)
        self.assertEqual(Rights.from_sel4_new(1, 0, 0, 1), Rights.SEND_CALL)
        self.assertEqual(Rights.from_sel4_new(0, 1, 0, 0), Rights.GRANT)
        self.assertEqual(Rights.from_sel4_new(1, 1, 1, 1), Rights.ALL)


class TestRealFogonaExtraction(unittest.TestCase):
    """Verify exact extraction directly from shipped fogona_supervisor.h & supervisor.c."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.full_report = verify_fogona(REPO_ROOT, FogonaConfig.full())
        cls.daily_report = verify_fogona(REPO_ROOT, FogonaConfig.daily())
        cls.minimal_report = verify_fogona(REPO_ROOT, FogonaConfig.minimal())

    def test_full_profile_components_and_assets(self) -> None:
        graph = self.full_report.graph
        expected_comps = {
            "SUPERVISOR",
            "LAUNCHER",
            "WATCH",
            "RUNTIME",
            "TOUCH",
            "DISPLAY",
            "STORAGE",
            "RADIO",
            "POWER",
            "PACKAGES",
            "WIFI",
            "AUDIO",
            "BT",
            "OPEN_RT",
            "CAMERA",
            "SENTINEL",
            "PROCMGR",
            "NET",
            "FILES",
            "FINGERPRINT",
            "GPU",
            "OPEN_APP",
        }
        self.assertTrue(expected_comps.issubset(set(graph.components.keys())))

        # Verify exact 2.0 GiB fg_pool[] extraction (6 pieces)
        pools = graph.objects_by_tag("app_pool")
        self.assertEqual(len(pools), 6)
        total_pool_bytes = sum(o.size_bytes or 0 for o in pools)
        self.assertEqual(total_pool_bytes, 2 * 1024 * 1024 * 1024)

        # Verify FG_PA_ROOT_KEY is RO in STORAGE and SENTINEL only
        rks = graph.objects_by_tag("root_key")
        self.assertEqual(len(rks), 1)
        self.assertEqual(rks[0].paddr, 0xC5013000)
        rk_holders = graph.holders_of_object(rks[0].obj_id)
        self.assertEqual(rk_holders, {"STORAGE": Rights.READ, "SENTINEL": Rights.READ})

        # Verify Fingerprint 14 badged SMC caps + Power 2 badged SMC caps (power-off + PSCI SYSTEM_RESET)
        smc_edges = [e for e in graph.edges if e.obj_id == "smc_root" and e.subject != "SUPERVISOR"]
        fp_smcs = [e for e in smc_edges if e.subject == "FINGERPRINT"]
        pwr_smcs = [e for e in smc_edges if e.subject == "POWER"]
        self.assertEqual(len(fp_smcs), 14)
        self.assertEqual(len(pwr_smcs), 2)
        self.assertEqual({e.badge for e in pwr_smcs}, {0xC2000902, 0x84000009})

        # Verify open_surface RW in OPEN_RT and RO in DISPLAY
        surfs = graph.objects_by_tag("open_surface")
        self.assertEqual(len(surfs), 2)
        for s in surfs:
            h = graph.holders_of_object(s.obj_id)
            self.assertEqual(h.get("OPEN_RT"), Rights.READ_WRITE)
            self.assertEqual(h.get("DISPLAY"), Rights.READ)

    def test_key_page_is_displays_and_the_key_services_alone(self) -> None:
        for report in (self.full_report, self.daily_report, self.minimal_report):
            pages = report.graph.objects_by_tag("key_page")
            self.assertEqual(len(pages), 1)
            self.assertEqual(pages[0].size_bytes, 4096)
            self.assertEqual(
                report.graph.holders_of_object(pages[0].obj_id),
                {"DISPLAY": Rights.READ_WRITE, "FINGERPRINT": Rights.READ_WRITE},
            )
            maps = {e.subject: (e.vaddr, e.cached) for e in report.graph.edges if e.obj_id == pages[0].obj_id and e.vaddr}
            self.assertEqual(maps, {"DISPLAY": (0x09814000, True), "FINGERPRINT": (0x09330000, True)})
            # Nothing else of either process is mapped there.
            for subject, (va, _) in maps.items():
                there = [e for e in report.graph.edges if e.subject == subject and e.vaddr and va <= e.vaddr < va + 4096]
                self.assertEqual(len(there), 1, subject)

    def test_key_service_without_the_sensor(self) -> None:
        """An image without the sensor's secure application keeps component 30, its SMC caps and
        shared memory, and maps neither the sensor's GPIOs nor the application's staging area."""
        for report in (self.daily_report, self.minimal_report):
            graph = report.graph
            self.assertIn("FINGERPRINT", graph.components)
            smcs = [e for e in graph.edges if e.obj_id == "smc_root" and e.subject == "FINGERPRINT"]
            self.assertEqual(len(smcs), 14)
            self.assertEqual(set(graph.holders_of_object(graph.objects_by_tag("fp_shm")[0].obj_id)) - {"SUPERVISOR"}, {"FINGERPRINT"})
            self.assertEqual(graph.objects_by_tag("fp_ta"), [])
            self.assertEqual(graph.objects_by_tag("fp_mmio"), [])
        trial = extract_fogona_graph(REPO_ROOT, FogonaConfig(key_service=False, fp_service=False, wlan_loader=False, daily_audio=False, gpu=False))
        self.assertNotIn("FINGERPRINT", trial.components)

    def test_conditional_profiles_exclude_disabled_services(self) -> None:
        daily = self.daily_report.graph
        self.assertNotIn("GPU", daily.components)
        self.assertGreater(len(daily.objects_by_tag("radio_window")), 5)

        minimal = self.minimal_report.graph
        self.assertNotIn("GPU", minimal.components)
        self.assertEqual(len(minimal.objects_by_tag("radio_window")), 0)

    def test_real_fogona_all_theorems_pass(self) -> None:
        """All 6 theorems (A, B, C, D1, D, E) must PASS across full, daily, and minimal profiles."""
        for report in (self.full_report, self.daily_report, self.minimal_report):
            self.assertTrue(
                report.all_passed,
                f"{report.profile}: expected all theorems PASS, failed: {[t.theorem_id for t in report.theorems if not t.passed]}",
            )
            for tid in ("A", "B", "C", "D1", "D", "E"):
                self.assertTrue(report.theorem(tid).passed, f"{report.profile}: Theorem {tid} failed")
            # Verify exact least-privilege rights on ep_fault_ep (no Grant on either side, no Read on PROCMGR)
            fep_holders = report.graph.holders_of_object("ep_fault_ep")
            self.assertEqual(fep_holders["OPEN_RT"], Rights.READ | Rights.WRITE | Rights.GRANT_REPLY)
            self.assertEqual(fep_holders["PROCMGR"], Rights.WRITE | Rights.GRANT_REPLY)
            self.assertFalse(report.closure.has("OPEN_RT", AUTH_READ, "phys_0xc5013000_0x1000"))

    def test_mutation_fault_ep_all_rights_regression_caught(self) -> None:
        """Regression test: reverting procmgr_setup() to copy fault_ep with seL4_AllRights must fail Theorem D."""
        src = SUPERVISOR_C.read_text(encoding="utf-8")
        old = (
            "  check(seL4_CNode_Copy(t->caps, OPEN_SLOT_FAULT_EP, OPEN_BITS, seL4_CapInitThreadCNode, fault_ep, SEL4_DEPTH,\n"
            "                        seL4_CapRights_new(1, 0, 1, 1)));\n"
            "  check(seL4_CNode_Copy(pm->caps, PM_SLOT_FAULT_EP, PROCMGR_BITS, seL4_CapInitThreadCNode, fault_ep, SEL4_DEPTH,\n"
            "                        seL4_CapRights_new(1, 0, 0, 1)));"
        )
        regression = (
            "  give_open(OPEN_SLOT_FAULT_EP, fault_ep);\n"
            "  give_pm(PM_SLOT_FAULT_EP, fault_ep);"
        )
        self.assertIn(old, src)
        with tempfile.TemporaryDirectory() as tmp:
            sup_regressed = _write_temp(tmp, "supervisor.c", src.replace(old, regression, 1))
            report = verify_fogona(REPO_ROOT, FogonaConfig.full(), supervisor_path=sup_regressed)
            self.assertFalse(report.all_passed)
            t_d = report.theorem("D")
            self.assertFalse(t_d.passed)
            self.assertEqual({v.obj_id for v in t_d.violations}, {"ep_fault_ep"})
            self.assertEqual({v.subject for v in t_d.violations}, {"OPEN_RT", "PROCMGR"})


def _run_mutation_worker(task):
    key, kind, old, new, anchor, mode = task
    src_path = SUPERVISOR_C if kind == "sup" else FOGONA_H
    src = src_path.read_text(encoding="utf-8")
    if mode == "replace":
        assert old in src, f"{key}: anchor/old missing"
        mutated = src.replace(old, new, 1)
    else:
        assert anchor in src, f"{key}: anchor missing"
        mutated = src.replace(anchor, new, 1)
    with tempfile.TemporaryDirectory() as tmp:
        p = _write_temp(tmp, src_path.name, mutated)
        try:
            kwargs = {"supervisor_path": p} if kind == "sup" else {"fogona_header_path": p}
            report = verify_fogona(REPO_ROOT, FogonaConfig.full(), **kwargs)
            return key, ("ok", report)
        except Exception as exc:
            return key, ("err", type(exc), str(exc))


class TestLiveSourceMutationDetection(unittest.TestCase):
    """Negative/mutation tests proving the verifier catches real leaks injected into
    copies of fogona_supervisor.h and supervisor.c (no hardcoded graphs!)."""

    @classmethod
    def setUpClass(cls) -> None:
        sup_tasks = [
            ("1a", "sup", "seL4_CapRights_new(!server, 0, server, !server)", "seL4_CapRights_new(!server, 1, server, !server)", None, "replace"),
            ("1b", "sup", "grant(&procs[OPEN_RT].task, OPEN_SLOT_SENTINEL, procs[SENTINEL].ep, OPEN_RUNTIME_BADGE, false);", "give_open(OPEN_SLOT_SENTINEL, procs[SENTINEL].ep);", None, "replace"),
            ("5", "sup", None, "map_shared(window, d, 0x09810000, seL4_AllRights);\n      map_shared(window, &procs[OPEN_RT].task, 0x09810000, seL4_CanRead);", "map_shared(window, d, 0x09810000, seL4_AllRights);", "anchor"),
            ("11", "sup", None, "map_shared(keys, &procs[DISPLAY].task, DISPLAY_KEYS_VA, seL4_AllRights);\n    map_shared(keys, &procs[OPEN_RT].task, 0x09814000, seL4_CanRead);", "map_shared(keys, &procs[DISPLAY].task, DISPLAY_KEYS_VA, seL4_AllRights);", "anchor"),
            ("7", "sup",
             "  check(\n      seL4_ARM_Page_Map(copy, t->pd, va, rights,\n                        seL4_ARM_Default_VMAttributes | seL4_ARM_ExecuteNever));",
             "  check(\n      seL4_ARM_Page_Map(copy, t->pd, va, seL4_AllRights,\n                        seL4_ARM_Default_VMAttributes | seL4_ARM_ExecuteNever));",
             None, "replace"),
        ]
        fg_2a_anchor = "if (d.pa == FG_PA_ROOT_KEY && procs[SENTINEL].task.pd) {"
        fg_2a_leak = (
            "if (d.pa == FG_PA_ROOT_KEY && procs[OPEN_RT].task.pd) {\n"
            "      seL4_CPtr leak_copy = next_slot++;\n"
            "      check(seL4_CNode_Copy(seL4_CapInitThreadCNode, leak_copy, SEL4_DEPTH,\n"
            "                            seL4_CapInitThreadCNode, d.frame, SEL4_DEPTH, seL4_CanRead));\n"
            "      check(seL4_ARM_Page_Map(leak_copy, procs[OPEN_RT].task.pd, 0x09320000,\n"
            "                              seL4_CanRead, ram_attrs));\n"
            "    }\n    " + fg_2a_anchor
        )
        fg_3b_anchor = "check(seL4_ARM_Page_Map(d.frame + k, t->pd, d.va + ((seL4_Word)k << d.piece_bits),"
        fg_3b_leak = (
            "if (d.pa == FG_PA_QUP_SPI0) {\n"
            "        seL4_CPtr mmio_leak = next_slot++;\n"
            "        check(seL4_CNode_Copy(seL4_CapInitThreadCNode, mmio_leak, SEL4_DEPTH,\n"
            "                              seL4_CapInitThreadCNode, d.frame + k, SEL4_DEPTH, seL4_AllRights));\n"
            "        check(seL4_ARM_Page_Map(mmio_leak, procs[OPEN_RT].task.pd, 0x09900000u,\n"
            "                                seL4_AllRights, seL4_ARM_ExecuteNever));\n"
            "      }\n      " + fg_3b_anchor
        )
        fg_4_anchor = "check(seL4_ARM_Page_Map(copy, disp->pd, 0x08000000u + k * fg_fb_step,"
        fg_4_leak = (
            "seL4_CPtr fb_leak = next_slot++;\n"
            "    check(seL4_CNode_Copy(seL4_CapInitThreadCNode, fb_leak, SEL4_DEPTH,\n"
            "                          seL4_CapInitThreadCNode, fg_fb_first + k, SEL4_DEPTH, seL4_AllRights));\n"
            "    check(seL4_ARM_Page_Map(fb_leak, procs[OPEN_RT].task.pd, 0x09a00000u,\n"
            "                            seL4_AllRights, seL4_ARM_ExecuteNever));\n    " + fg_4_anchor
        )
        fg_10_anchor = "check(seL4_ARM_Page_Map(copy, disp->pd, 0x08800000u + off + k * WINDOW_STEP,"
        fg_10_leak = (
            "seL4_CPtr fb1_leak = next_slot++;\n"
            "      check(seL4_CNode_Copy(seL4_CapInitThreadCNode, fb1_leak, SEL4_DEPTH,\n"
            "                            seL4_CapInitThreadCNode, WINDOW_FIRST + k, SEL4_DEPTH, seL4_AllRights));\n"
            "      check(seL4_ARM_Page_Map(fb1_leak, procs[OPEN_RT].task.pd, 0x09a10000u,\n"
            "                              seL4_AllRights, seL4_ARM_ExecuteNever));\n      " + fg_10_anchor
        )
        fg_tasks = [
            ("2a", "fg", None, fg_2a_leak, fg_2a_anchor, "anchor"),
            ("2b", "fg", "{STORAGE, FG_PA_ROOT_KEY, 0x0b004000u, 0},", "{STORAGE, FG_PA_ROOT_KEY, 0x0b004000u, 0},\n    {OPEN_RT, FG_PA_ROOT_KEY, 0x09320000u, 0},", None, "replace"),
            ("3a", "fg", "{STORAGE, 0x04804000u,           0x0a004000u, 0},", "{STORAGE, 0x04804000u,           0x0a004000u, 0},\n    {DISPLAY, 0x04804000u,           0x09850000u, 0},", None, "replace"),
            ("3b", "fg", None, fg_3b_leak, fg_3b_anchor, "anchor"),
            ("4", "fg", None, fg_4_leak, fg_4_anchor, "anchor"),
            ("6", "fg", "{0x0c8000000ull, 27},", "{0x0c4000000ull, 27},", None, "replace"),
            ("8", "fg", "for (unsigned off = 0x1c00000u; off < 0x3000000u; off += 0x200000u)", "for (unsigned off = 0x1400000u; off < 0x3000000u; off += 0x200000u)", None, "replace"),
            ("9", "fg", "for (unsigned off = 0x1c00000u; off < 0x3000000u; off += 0x200000u)", "for (unsigned off = 0x1c00000u; off != 0x3000000u; off *= 2u)", None, "replace"),
            ("10", "fg", None, fg_10_leak, fg_10_anchor, "anchor"),
        ]
        tasks = sup_tasks + fg_tasks
        workers = min(len(tasks), os.cpu_count() or 4)
        if hasattr(os, "fork") and workers > 1:
            ctx = multiprocessing.get_context("fork")
            with ctx.Pool(workers) as pool:
                cls._results = dict(pool.map(_run_mutation_worker, tasks))
        else:
            cls._results = dict(map(_run_mutation_worker, tasks))

    def _report(self, key: str):
        kind, val = self._results[key][:2]
        if kind == "err":
            raise val(self._results[key][2])
        return val

    def test_mutation_1a_grant_in_grant_helper_caught(self) -> None:
        """Injecting Grant into supervisor.c grant() must fail D1, D, B (via DISPLAY), and C (via SENTINEL)."""
        report = self._report("1a")
        self.assertFalse(report.theorem("D1").passed)
        self.assertFalse(report.theorem("D").passed)
        # Transitive Take-Grant via DISPLAY & SENTINEL must ALSO break B & C!
        self.assertFalse(report.theorem("B").passed)
        self.assertFalse(report.theorem("C").passed)

    def test_mutation_1b_grant_on_sentinel_endpoint_caught(self) -> None:
        """Giving OPEN_RT Grant on procs[SENTINEL].ep must fail D1, D, AND C (transitive root key leak!)."""
        report = self._report("1b")
        self.assertFalse(report.theorem("D1").passed)
        self.assertTrue(any(v.obj_id == "ep_sentinel" for v in report.theorem("D1").violations))
        self.assertFalse(report.theorem("C").passed)
        self.assertTrue(
            any("FG_PA_ROOT_KEY" in v.summary and v.subject == "OPEN_RT" for v in report.theorem("C").violations)
        )

    def test_mutation_2a_root_key_mapped_into_open_rt_code_caught(self) -> None:
        """Mapping FG_PA_ROOT_KEY into OPEN_RT inside fogona_map_devices() must fail Theorem C."""
        report = self._report("2a")
        self.assertFalse(report.theorem("C").passed)
        self.assertTrue(
            any("FG_PA_ROOT_KEY" in v.summary and v.subject == "OPEN_RT" for v in report.theorem("C").violations)
        )

    def test_mutation_2b_root_key_in_fg_ram_devices_table_caught(self) -> None:
        """Adding {OPEN_RT, FG_PA_ROOT_KEY, ...} into fg_ram_devices[] must fail Theorem C."""
        report = self._report("2b")
        self.assertFalse(report.theorem("C").passed)
        self.assertTrue(
            any("FG_PA_ROOT_KEY" in v.summary and v.subject == "OPEN_RT" for v in report.theorem("C").violations)
        )

    def test_mutation_3a_duplicate_mmio_owner_in_fg_low_devices_caught(self) -> None:
        """Mapping UFSHCI (0x04804000) into both STORAGE and DISPLAY in fg_low_devices[] must fail Theorem A."""
        report = self._report("3a")
        self.assertFalse(report.theorem("A").passed)
        self.assertTrue(
            any("0x4804000" in v.summary and "DISPLAY" in v.summary and "STORAGE" in v.summary for v in report.theorem("A").violations)
        )

    def test_mutation_3b_duplicate_mmio_owner_via_map_code_caught(self) -> None:
        """Sharing Touch SPI MMIO (FG_PA_QUP_SPI0) with OPEN_RT in fogona_map_devices() must fail A & C."""
        report = self._report("3b")
        self.assertFalse(report.theorem("A").passed)
        self.assertFalse(report.theorem("C").passed)

    def test_mutation_4_scanout_fb_write_to_open_rt_caught(self) -> None:
        """Giving OPEN_RT write access to FG_PA_FB inside fogona_display_map() must fail Theorem B."""
        report = self._report("4")
        self.assertFalse(report.theorem("B").passed)
        self.assertTrue(
            any(v.subject == "OPEN_RT" and "Write" in v.summary for v in report.theorem("B").violations)
        )

    def test_mutation_5_passcode_page_leak_to_open_rt_caught(self) -> None:
        """Mapping Display<->Storage passcode page into OPEN_RT must fail Theorem C."""
        report = self._report("5")
        self.assertFalse(report.theorem("C").passed)
        self.assertTrue(
            any("passcode page" in v.summary and v.subject == "OPEN_RT" for v in report.theorem("C").violations)
        )

    def test_mutation_11_key_page_leak_to_open_rt_caught(self) -> None:
        """Mapping the Display<->Fingerprint key page into OPEN_RT must fail Theorem C."""
        report = self._report("11")
        self.assertFalse(report.theorem("C").passed)
        self.assertTrue(
            any("key page" in v.summary and v.subject == "OPEN_RT" for v in report.theorem("C").violations)
        )

    def test_mutation_6_pool_overlap_with_root_key_caught(self) -> None:
        """Overlapping fg_pool[] untyped with FG_PA_ROOT_KEY must fail Theorems C and E."""
        report = self._report("6")
        self.assertFalse(report.theorem("E").passed)
        self.assertFalse(report.theorem("C").passed)

    def test_mutation_7_map_shared_all_rights_caught(self) -> None:
        """Mutating map_shared() in supervisor.c to ignore `rights` and pass seL4_AllRights
        must make OPEN_RT writable on SENTINEL_REPLY and fail Theorem C."""
        report = self._report("7")
        self.assertFalse(report.all_passed)
        self.assertFalse(report.theorem("C").passed)
        self.assertTrue(
            any("Sentinel" in v.summary and "OPEN_RT" in v.subject for v in report.theorem("C").violations)
        )

    def test_mutation_8_gpu_pool_loop_overlap_fp_shm_caught(self) -> None:
        """Changing the GPU pool loop start from 0x1c00000u to 0x1400000u (0xf2400000..0xf3ffffff)
        overlaps Fingerprint SHM (0xf2400000..0xf2bfffff) and must fail Theorem E."""
        report = self._report("8")
        self.assertFalse(report.all_passed)
        self.assertFalse(report.theorem("E").passed)
        self.assertTrue(
            any("0xf2400000" in v.summary for v in report.theorem("E").violations)
        )

    def test_mutation_9_gpu_loop_unparseable_fails_closed(self) -> None:
        """An unrepresentable GPU DRAM loop step/condition must fail closed (raise ExprError)
        rather than silently emitting hardcoded ranges."""
        with self.assertRaises(ExprError):
            self._report("9")

    def test_mutation_10_second_framebuffer_leak_caught(self) -> None:
        """Leaking the second scanout framebuffer (FG_PA_FB1) to OPEN_RT must fail Theorem B."""
        report = self._report("10")
        self.assertFalse(report.theorem("B").passed)
        self.assertTrue(
            any(v.subject == "OPEN_RT" and "0x5c600000" in v.summary for v in report.theorem("B").violations)
        )


class TestCapDLExportAndCLI(unittest.TestCase):
    """Validate CapDL (.cdl) export syntax, referential integrity, and CLI."""

    def test_capdl_referential_integrity_and_freshness(self) -> None:
        graph = extract_fogona_graph(REPO_ROOT, FogonaConfig.full())
        cdl = export_capdl(graph)
        self.assertIn("arch aarch64", cdl)
        self.assertIn("objects {", cdl)
        self.assertIn("caps {", cdl)

        objs = set(re.findall(r"^\s{2}([A-Za-z_]\w*)\s*=", cdl, re.M))
        caps_section = cdl.split("caps {", 1)[1]
        refs = set(
            re.findall(r"^\s{4}(?:0x[0-9a-fA-F]+|cspace|vspace|bound_notification):\s*([A-Za-z_]\w*)", caps_section, re.M)
        )
        containers = set(re.findall(r"^\s{2}([A-Za-z_]\w*)\s*\{", caps_section, re.M))
        self.assertEqual(refs - objs, set(), "CapDL references undeclared objects")
        self.assertEqual(containers - objs, set(), "CapDL uses undeclared containers")
        self.assertEqual(re.findall(r"^\s{4}0x00000000:.*", caps_section, re.M), [], "Found unresolved 0x0 VAs in CapDL")
        # Every extracted graph object must appear in CapDL
        self.assertEqual(len(objs), len(graph.objects))
        # Committed fogona.cdl must stay in sync with real sources
        self.assertTrue(COMMITTED_CDL.is_file(), "tools/cap_verify/fogona.cdl missing")
        self.assertEqual(COMMITTED_CDL.read_text(encoding="utf-8"), cdl)

    def test_cli_json_and_exit_codes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            json_out = Path(tmp) / "report.json"
            cdl_out = Path(tmp) / "out.cdl"
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                rc = cli_main(["--repo", str(REPO_ROOT), "--profile", "full", "--json", str(json_out), "--capdl", str(cdl_out)])
            self.assertEqual(rc, 0)  # all 6 theorems PASS on patched repo
            self.assertIn("[PASS] Theorem D:", buf.getvalue())
            data = json.loads(json_out.read_text(encoding="utf-8"))
            self.assertEqual(data["target"], "moto-g-play-2024-fogona")
            self.assertTrue(data["all_passed"])
            self.assertTrue(cdl_out.is_file())


if __name__ == "__main__":
    unittest.main()
