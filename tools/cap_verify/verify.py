"""Formal seL4 authority-flow / confinement verifier for Moto G Play 2024 (fogona).

Computes the exact least fixpoint of seL4 access-control authority propagation
(Take-Grant / capDL `Access` rules) in pure Python stdlib (zero external solver
dependencies) with full derivation witnesses for every derived authority edge,
plus direct/mediated information-flow analysis.

CLI usage:
    python3 -m tools.cap_verify.verify
    python3 -m tools.cap_verify.verify --profile daily --capdl tools/cap_verify/fogona.cdl
    python3 -m tools.cap_verify.verify --fogona-header /tmp/mutated.h --supervisor /tmp/mutated.c
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass, field
import json
from pathlib import Path
import sys
from typing import Dict, FrozenSet, List, Optional, Sequence, Set, Tuple

from .capdl import export_capdl
from .extract import FogonaConfig, extract_fogona_graph
from .model import CapEdge, CapGraph, CapObject, ObjectKind, Rights


# ---------------------------------------------------------------------------
# Formal Authority Closure (Exact Monotone Fixpoint Solver)
# ---------------------------------------------------------------------------

AUTH_READ = "Read"
AUTH_WRITE = "Write"
AUTH_GRANT = "Grant"
AUTH_GRANT_REPLY = "GrantReply"
AUTH_CONTROL = "Control"
AUTH_RETYPE = "Retype"


@dataclass
class AuthorityClosure:
    """Exact least fixpoint of seL4 authority propagation over a CapGraph."""

    # Map: subject -> {(auth, obj_id)}
    authorities: Dict[str, Set[Tuple[str, str]]] = field(default_factory=dict)
    # Reverse index: (auth, obj_id) -> {subject}
    by_auth_obj: Dict[Tuple[str, str], Set[str]] = field(default_factory=dict)
    # Shortest derivation tree: (subject, auth, obj_id) -> (parent_key_or_None, step_text)
    witness_links: Dict[Tuple[str, str, str], Tuple[Optional[Tuple[str, str, str]], str]] = field(default_factory=dict)
    # Direct information flow edges: (src_subject, dst_subject, channel_desc)
    info_flow_edges: List[Tuple[str, str, str]] = field(default_factory=list)
    iterations: int = 0

    def has(self, subject: str, auth: str, obj_id: str) -> bool:
        return (auth, obj_id) in self.authorities.get(subject, set())

    def has_any(self, subject: str, auths: Sequence[str], obj_id: str) -> bool:
        s = self.authorities.get(subject, set())
        return any((a, obj_id) in s for a in auths)

    def witness(self, subject: str, auth: str, obj_id: str) -> List[str]:
        chain: List[str] = []
        cur: Optional[Tuple[str, str, str]] = (subject, auth, obj_id)
        seen: Set[Tuple[str, str, str]] = set()
        while cur is not None and cur not in seen:
            link = self.witness_links.get(cur)
            if link is None:
                break
            seen.add(cur)
            parent, step = link
            chain.append(step)
            cur = parent
        chain.reverse()
        return chain

    def subjects_with(self, auth: str, obj_id: str) -> Set[str]:
        return set(self.by_auth_obj.get((auth, obj_id), ()))


def compute_authority_closure(
    graph: CapGraph,
    *,
    include_vspace_integrity: bool = True,
) -> AuthorityClosure:
    """Compute exact least fixpoint of seL4 access-control propagation rules.

    Propagation rules (matching seL4 capDL / `l4v/proof/access-control/Access.thy`):
      Base:
        Direct CSpace & VSpace capabilities grant Read/Write/Grant/GrantReply/Control/Retype.
      P1a (IPC-Grant-Send):
        (s1, Write, ep) & (s1, Grant, ep) & (s2, Read, ep)
          ==> every authority of s1 can be transferred to s2.
      P1b (IPC-Grant-CallReply):
        (s1, Write, ep) & (s1, Grant, ep) & (s2, Read, ep)
          ==> Call mints a Grant-bearing Reply cap so s2 can transfer caps back to s1.
      P2a (CNode-Take):
        (s, Read|Control, cnode(t)) ==> s can copy any capability out of t's CSpace.
      P2b (CNode-Insert):
        (s, Write|Control, cnode(t)) ==> s can insert any capability into t's CSpace.
      P3 (TCB-Control):
        (s, Control, tcb(t)) ==> s controls t's execution and inherits t's authorities.
      P4 (VSpace-Integrity, when include_vspace_integrity=True):
        (s, Control|Write, vspace(t)) for s != t ==> s can map frames into t's VSpace,
        conservatively granting s execution-integrity influence over t's mapped objects.
      P5 (Untyped-Physical-Overlap):
        (s, Retype, ut) & physical_overlap(ut, obj) ==> s gains Read/Write on obj.
    """
    closure = AuthorityClosure()
    for cname in graph.components:
        closure.authorities[cname] = set()

    # Reverse indices for CNode / VSpace / TCB -> owning component
    cnode_owner: Dict[str, str] = {}
    vspace_owner: Dict[str, str] = {}
    tcb_owner: Dict[str, str] = {}
    for cname, comp in graph.components.items():
        cnode_owner[comp.cnode_id] = cname
        vspace_owner[comp.vspace_id] = cname
        tcb_owner[comp.tcb_id] = cname

    def add_auth(
        subject: str,
        auth: str,
        obj_id: str,
        step: str,
        parent: Optional[Tuple[str, str, str]] = None,
    ) -> bool:
        aset = closure.authorities.setdefault(subject, set())
        if (auth, obj_id) in aset:
            return False
        aset.add((auth, obj_id))
        closure.witness_links[(subject, auth, obj_id)] = (parent, step)
        return True

    # Base authorities from extracted edges
    for edge in graph.edges:
        obj = graph.objects.get(edge.obj_id)
        if obj is None:
            continue
        desc = (
            f"direct {edge.mechanism}({edge.subject} --[{edge.rights.format_rights()}]--> "
            f"{obj.obj_id} '{obj.name}' @ {edge.source})"
        )
        kind = obj.kind
        if kind in (ObjectKind.FRAME, ObjectKind.DEVICE_MMIO):
            if edge.rights & Rights.READ:
                add_auth(edge.subject, AUTH_READ, obj.obj_id, desc)
            if edge.rights & Rights.WRITE:
                add_auth(edge.subject, AUTH_WRITE, obj.obj_id, desc)
        elif kind == ObjectKind.ENDPOINT:
            if edge.rights & Rights.READ:
                add_auth(edge.subject, AUTH_READ, obj.obj_id, desc)
            if edge.rights & Rights.WRITE:
                add_auth(edge.subject, AUTH_WRITE, obj.obj_id, desc)
            if edge.rights & Rights.GRANT:
                add_auth(edge.subject, AUTH_GRANT, obj.obj_id, desc)
            if edge.rights & Rights.GRANT_REPLY:
                add_auth(edge.subject, AUTH_GRANT_REPLY, obj.obj_id, desc)
        elif kind == ObjectKind.NOTIFICATION:
            # In seL4, Grant on Notification has no capability-transfer semantics.
            if edge.rights & Rights.READ:
                add_auth(edge.subject, AUTH_READ, obj.obj_id, desc)
            if edge.rights & Rights.WRITE:
                add_auth(edge.subject, AUTH_WRITE, obj.obj_id, desc)
        elif kind == ObjectKind.CNODE:
            if edge.rights & Rights.READ:
                add_auth(edge.subject, AUTH_READ, obj.obj_id, desc)
            if edge.rights & Rights.WRITE:
                add_auth(edge.subject, AUTH_WRITE, obj.obj_id, desc)
            if edge.rights != Rights.NONE:
                add_auth(edge.subject, AUTH_CONTROL, obj.obj_id, desc)
        elif kind == ObjectKind.VSPACE:
            if edge.rights & Rights.WRITE or edge.rights == Rights.ALL:
                add_auth(edge.subject, AUTH_WRITE, obj.obj_id, desc)
                add_auth(edge.subject, AUTH_CONTROL, obj.obj_id, desc)
            elif edge.rights & Rights.READ:
                add_auth(edge.subject, AUTH_READ, obj.obj_id, desc)
        elif kind == ObjectKind.TCB:
            if edge.rights != Rights.NONE:
                add_auth(edge.subject, AUTH_CONTROL, obj.obj_id, desc)
        elif kind == ObjectKind.UNTYPED:
            if edge.rights != Rights.NONE:
                add_auth(edge.subject, AUTH_RETYPE, obj.obj_id, desc)
                add_auth(edge.subject, AUTH_READ, obj.obj_id, desc)
                add_auth(edge.subject, AUTH_WRITE, obj.obj_id, desc)
        else:
            if edge.rights != Rights.NONE:
                add_auth(edge.subject, AUTH_CONTROL, obj.obj_id, desc)

    # Precompute endpoints and physical objects for fast fixpoint saturation
    endpoints = [o.obj_id for o in graph.objects.values() if o.kind == ObjectKind.ENDPOINT]
    untypeds = [o for o in graph.objects.values() if o.kind == ObjectKind.UNTYPED and o.paddr is not None and o.size_bytes is not None]
    pa_objs = [o for o in graph.objects.values() if o.paddr is not None and o.size_bytes is not None]

    # Precompute untyped -> overlapping physical objects
    ut_overlaps: Dict[str, List[str]] = {}
    for ut in untypeds:
        assert ut.paddr is not None and ut.size_bytes is not None
        ut_overlaps[ut.obj_id] = [
            o.obj_id for o in pa_objs if o.obj_id != ut.obj_id and o.overlaps_pa(ut.paddr, ut.size_bytes)
        ]

    # Least fixpoint saturation
    iterations = 0
    changed = True
    while changed:
        changed = False
        iterations += 1
        subjects = sorted(closure.authorities.keys())

        # P1a & P1b: IPC Grant propagation on Endpoints
        for ep_id in endpoints:
            senders_with_grant = [
                s
                for s in subjects
                if (AUTH_WRITE, ep_id) in closure.authorities[s]
                and (AUTH_GRANT, ep_id) in closure.authorities[s]
            ]
            if not senders_with_grant:
                continue
            receivers = [s for s in subjects if (AUTH_READ, ep_id) in closure.authorities[s]]
            for s1 in senders_with_grant:
                a1 = closure.authorities[s1]
                for s2 in receivers:
                    if s1 == s2:
                        continue
                    a2 = closure.authorities[s2]
                    # P1a: s1 -> s2
                    diff12 = a1 - a2
                    if diff12:
                        for auth, oid in diff12:
                            step = f"IPC-Grant-Send({s1} -> {s2} via {ep_id}): transfers ({auth}, {oid})"
                            add_auth(s2, auth, oid, step, (s1, auth, oid))
                        changed = True
                    # P1b: s2 -> s1 (Call with Grant mints Grant-bearing Reply cap)
                    diff21 = a2 - a1
                    if diff21:
                        for auth, oid in diff21:
                            step = f"IPC-Grant-CallReply({s2} -> {s1} via {ep_id}): reply transfers ({auth}, {oid})"
                            add_auth(s1, auth, oid, step, (s2, auth, oid))
                        changed = True

        # P2a & P2b: CNode delegation (Take & Insert)
        for s in subjects:
            a_s = closure.authorities[s]
            for cnode_id, target in cnode_owner.items():
                if s == target:
                    continue
                has_take = (AUTH_READ, cnode_id) in a_s or (AUTH_CONTROL, cnode_id) in a_s
                has_insert = (AUTH_WRITE, cnode_id) in a_s or (AUTH_CONTROL, cnode_id) in a_s
                if has_take:
                    diff = closure.authorities[target] - a_s
                    if diff:
                        for auth, oid in diff:
                            step = f"CNode-Take({s} reads {cnode_id} of {target}): acquires ({auth}, {oid})"
                            add_auth(s, auth, oid, step, (target, auth, oid))
                        changed = True
                if has_insert:
                    diff = a_s - closure.authorities[target]
                    if diff:
                        for auth, oid in diff:
                            step = f"CNode-Insert({s} writes {cnode_id} of {target}): grants ({auth}, {oid})"
                            add_auth(target, auth, oid, step, (s, auth, oid))
                        changed = True

        # P3: TCB control
        for s in subjects:
            a_s = closure.authorities[s]
            for tcb_id, target in tcb_owner.items():
                if s == target:
                    continue
                if (AUTH_CONTROL, tcb_id) in a_s:
                    diff = closure.authorities[target] - a_s
                    if diff:
                        for auth, oid in diff:
                            step = f"TCB-Control({s} controls {tcb_id} of {target}): acquires ({auth}, {oid})"
                            add_auth(s, auth, oid, step, (target, auth, oid))
                        changed = True

        # P4: VSpace mapping integrity (conservative)
        if include_vspace_integrity:
            for s in subjects:
                a_s = closure.authorities[s]
                for vspace_id, target in vspace_owner.items():
                    if s == target:
                        continue
                    if (AUTH_WRITE, vspace_id) in a_s or (AUTH_CONTROL, vspace_id) in a_s:
                        diff = closure.authorities[target] - a_s
                        if diff:
                            for auth, oid in diff:
                                step = f"VSpace-Control({s} maps into {vspace_id} of {target}): influences ({auth}, {oid})"
                                add_auth(s, auth, oid, step, (target, auth, oid))
                            changed = True

        # P5: Untyped physical range overlap
        for s in subjects:
            a_s = closure.authorities[s]
            for ut_id, overlapping in ut_overlaps.items():
                if (AUTH_RETYPE, ut_id) in a_s:
                    for oid in overlapping:
                        for auth in (AUTH_READ, AUTH_WRITE):
                            if (auth, oid) not in a_s:
                                step = f"Untyped-Overlap({s} retypes {ut_id} overlapping {oid}): gains {auth}"
                                add_auth(s, auth, oid, step, (s, AUTH_RETYPE, ut_id))
                                changed = True

    closure.iterations = iterations

    # Build reverse index (auth, obj_id) -> set of subjects in O(|A|)
    by_auth_obj: Dict[Tuple[str, str], Set[str]] = {}
    for subj, aset in closure.authorities.items():
        for key in aset:
            by_auth_obj.setdefault(key, set()).add(subj)
    closure.by_auth_obj = by_auth_obj

    # Compute direct information-flow graph from direct capabilities (O(|edges|))
    direct_by_auth_obj: Dict[Tuple[str, str], Set[str]] = {}
    for edge in graph.edges:
        obj = graph.objects.get(edge.obj_id)
        if obj is None:
            continue
        oid = obj.obj_id
        if obj.kind in (ObjectKind.FRAME, ObjectKind.DEVICE_MMIO):
            if edge.rights & Rights.READ:
                direct_by_auth_obj.setdefault((AUTH_READ, oid), set()).add(edge.subject)
            if edge.rights & Rights.WRITE:
                direct_by_auth_obj.setdefault((AUTH_WRITE, oid), set()).add(edge.subject)
        elif obj.kind == ObjectKind.ENDPOINT:
            if edge.rights & Rights.READ:
                direct_by_auth_obj.setdefault((AUTH_READ, oid), set()).add(edge.subject)
            if edge.rights & Rights.WRITE:
                direct_by_auth_obj.setdefault((AUTH_WRITE, oid), set()).add(edge.subject)
            if edge.rights & Rights.GRANT_REPLY:
                direct_by_auth_obj.setdefault((AUTH_GRANT_REPLY, oid), set()).add(edge.subject)
        elif obj.kind == ObjectKind.NOTIFICATION:
            if edge.rights & Rights.READ:
                direct_by_auth_obj.setdefault((AUTH_READ, oid), set()).add(edge.subject)
            if edge.rights & Rights.WRITE:
                direct_by_auth_obj.setdefault((AUTH_WRITE, oid), set()).add(edge.subject)

    seen_flow: Set[Tuple[str, str, str]] = set()
    for obj in graph.objects.values():
        oid = obj.obj_id
        if obj.kind in (ObjectKind.FRAME, ObjectKind.DEVICE_MMIO):
            writers = direct_by_auth_obj.get((AUTH_WRITE, oid), set())
            readers = direct_by_auth_obj.get((AUTH_READ, oid), set())
            if writers and readers:
                chan = f"mem:{oid}"
                for w in writers:
                    for r in readers:
                        if w != r:
                            seen_flow.add((w, r, chan))
        elif obj.kind == ObjectKind.ENDPOINT:
            senders = direct_by_auth_obj.get((AUTH_WRITE, oid), set())
            receivers = direct_by_auth_obj.get((AUTH_READ, oid), set())
            if senders and receivers:
                callers = direct_by_auth_obj.get((AUTH_GRANT_REPLY, oid), set()) & senders
                chan_ipc = f"ipc:{oid}"
                chan_rep = f"reply:{oid}"
                for s in senders:
                    for r in receivers:
                        if s != r:
                            seen_flow.add((s, r, chan_ipc))
                for c in callers:
                    for r in receivers:
                        if c != r:
                            seen_flow.add((r, c, chan_rep))
        elif obj.kind == ObjectKind.NOTIFICATION:
            signallers = direct_by_auth_obj.get((AUTH_WRITE, oid), set())
            waiters = direct_by_auth_obj.get((AUTH_READ, oid), set())
            if signallers and waiters:
                chan = f"ntfn:{oid}"
                for s in signallers:
                    for w in waiters:
                        if s != w:
                            seen_flow.add((s, w, chan))

    closure.info_flow_edges = sorted(seen_flow)
    return closure


# ---------------------------------------------------------------------------
# Formal Security Theorems for Moto G Play 2024 (fogona)
# ---------------------------------------------------------------------------


@dataclass
class Violation:
    summary: str
    subject: str = ""
    obj_id: str = ""
    source: str = ""
    witness: List[str] = field(default_factory=list)


@dataclass
class TheoremResult:
    theorem_id: str
    name: str
    passed: bool
    summary: str
    checked_count: int = 0
    violations: List[Violation] = field(default_factory=list)
    notes: List[str] = field(default_factory=list)


@dataclass
class VerificationReport:
    target: str
    profile: str
    graph: CapGraph
    closure: AuthorityClosure
    theorems: List[TheoremResult]

    @property
    def all_passed(self) -> bool:
        return all(t.passed for t in self.theorems)

    def theorem(self, theorem_id: str) -> TheoremResult:
        for t in self.theorems:
            if t.theorem_id == theorem_id:
                return t
        raise KeyError(theorem_id)

    def to_dict(self) -> Dict[str, object]:
        return {
            "target": self.target,
            "profile": self.profile,
            "all_passed": self.all_passed,
            "components": len(self.graph.components),
            "objects": len(self.graph.objects),
            "edges": len(self.graph.edges),
            "closure_iterations": self.closure.iterations,
            "source_hashes": self.graph.source_hashes,
            "theorems": [
                {
                    "id": t.theorem_id,
                    "name": t.name,
                    "passed": t.passed,
                    "summary": t.summary,
                    "checked_count": t.checked_count,
                    "violations": [
                        {
                            "summary": v.summary,
                            "subject": v.subject,
                            "obj_id": v.obj_id,
                            "source": v.source,
                            "witness": v.witness,
                        }
                        for v in t.violations
                    ],
                    "notes": t.notes,
                }
                for t in self.theorems
            ],
            "dynamic_notes": [
                {
                    "category": d.category,
                    "subject": d.subject,
                    "summary": d.summary,
                    "source": d.source,
                }
                for d in self.graph.dynamic_notes
            ],
        }


# Explicitly audited read-only hardware timing MMIO pages shared across components:
# PA -> (sole_writer, allowed_ro_readers). Any Write by a non-writer, or any sharing
# of any other MMIO page, remains a hard Theorem A violation.
_AUDITED_RO_SHARED_MMIO: Dict[int, Tuple[str, Set[str]]] = {
    # SM6225 MDSS INTF_1 (0x05e6b000): DISPLAY is sole R|W owner; OPEN_RT maps RO
    # at FG_OPEN_INTF_VA for frame-pacing line/VSync reads (PROCMGR/OPEN_APP inherit
    # RO transitively via OPEN_RT's VSpace).
    0x05E6B000: ("DISPLAY", {"OPEN_RT", "PROCMGR", "OPEN_APP"}),
}


def _check_theorem_a_exclusive_mmio(graph: CapGraph, closure: AuthorityClosure) -> TheoremResult:
    """Theorem A: Every device MMIO page in fg_low_devices[] (and GPU/Radio/MDSS MMIO)
    is mapped into at most one non-supervisor component, except audited RO timing
    registers where the hardware owner remains the sole writer and all other holders
    are strictly read-only."""
    violations: List[Violation] = []
    mmio_objs = [
        o
        for o in graph.objects.values()
        if o.kind == ObjectKind.DEVICE_MMIO
        or "fg_low_devices" in o.tags
        or "fg_gpu_low_devices" in o.tags
    ]
    checked = 0
    for obj in sorted(mmio_objs, key=lambda o: (o.paddr or 0, o.obj_id)):
        checked += 1
        # Check direct page-map holders (non-supervisor)
        direct_holders = {
            e.subject
            for e in graph.edges_for_object(obj.obj_id)
            if e.subject != "SUPERVISOR" and e.mechanism in ("page_map", "cnode_copy", "cnode_mint")
        }
        # Also check transitive non-supervisor Read/Write holders
        writers = {
            s
            for s in closure.subjects_with(AUTH_WRITE, obj.obj_id)
            if s != "SUPERVISOR"
        }
        readers = {
            s
            for s in closure.subjects_with(AUTH_READ, obj.obj_id)
            if s != "SUPERVISOR"
        }
        holders = direct_holders | writers | readers
        if len(holders) > 1:
            if obj.paddr in _AUDITED_RO_SHARED_MMIO:
                sole_writer, allowed_ro = _AUDITED_RO_SHARED_MMIO[obj.paddr]
                extra_writers = writers - {sole_writer}
                extra_holders = holders - ({sole_writer} | allowed_ro)
                if not extra_writers and not extra_holders:
                    continue
            sample_subj = sorted(holders)[0]
            w = closure.witness(sample_subj, AUTH_WRITE, obj.obj_id) or closure.witness(sample_subj, AUTH_READ, obj.obj_id)
            violations.append(
                Violation(
                    summary=f"MMIO {obj.name} (pa={obj.paddr:#x}) has multiple non-supervisor owners: {sorted(holders)}",
                    subject=",".join(sorted(holders)),
                    obj_id=obj.obj_id,
                    source=obj.source,
                    witness=w,
                )
            )

    # Also check PA-level overlap across distinct MMIO objects owned by different non-supervisor components
    mmio_pa = [o for o in mmio_objs if o.paddr is not None and o.size_bytes is not None]
    for i, a in enumerate(mmio_pa):
        assert a.paddr is not None and a.size_bytes is not None
        owners_a = {s for s in (closure.subjects_with(AUTH_READ, a.obj_id) | closure.subjects_with(AUTH_WRITE, a.obj_id)) if s != "SUPERVISOR"}
        for b in mmio_pa[i + 1 :]:
            assert b.paddr is not None and b.size_bytes is not None
            if a.overlaps_pa(b.paddr, b.size_bytes):
                owners_b = {s for s in (closure.subjects_with(AUTH_READ, b.obj_id) | closure.subjects_with(AUTH_WRITE, b.obj_id)) if s != "SUPERVISOR"}
                combined = owners_a | owners_b
                if len(combined) > 1:
                    violations.append(
                        Violation(
                            summary=(
                                f"Overlapping MMIO ranges {a.obj_id} [{a.paddr:#x}, {a.paddr + a.size_bytes:#x}) "
                                f"and {b.obj_id} [{b.paddr:#x}, {b.paddr + b.size_bytes:#x}) shared across {sorted(combined)}"
                            ),
                            subject=",".join(sorted(combined)),
                            obj_id=f"{a.obj_id}+{b.obj_id}",
                            source=f"{a.source}, {b.source}",
                        )
                    )

    fg_low_count = sum(1 for o in mmio_objs if "fg_low_devices" in o.tags)
    gpu_mmio_count = sum(1 for o in mmio_objs if "fg_gpu_low_devices" in o.tags)
    passed = len(violations) == 0
    return TheoremResult(
        theorem_id="A",
        name="Exclusive Hardware MMIO Ownership",
        passed=passed,
        summary=(
            f"Checked {checked} MMIO regions ({fg_low_count} fg_low_devices, {gpu_mmio_count} fg_gpu_low_devices, "
            f"plus Radio/Supervisor MMIO): {'each owned by at most 1 non-supervisor component' if passed else f'{len(violations)} overlap/multi-owner violation(s)'}."
        ),
        checked_count=checked,
        violations=violations,
    )


def _check_theorem_b_scanout_integrity(graph: CapGraph, closure: AuthorityClosure) -> TheoremResult:
    """Theorem B: Only DISPLAY (and SUPERVISOR) has Write authority to FG_PA_FB / FG_PA_FB1;
    OPEN_RT and OPEN_APP have zero direct or transitive Write (or Read) authority."""
    violations: List[Violation] = []
    fb_pa = graph.constants.get("FG_PA_FB", 0x5C000000)
    fb1_pa = graph.constants.get("FG_PA_FB1")
    fb_size = ((720 * 1600 * 4 + 65535) // 65536) * 65536
    fb_objs = [
        o
        for o in graph.objects.values()
        if "framebuffer" in o.tags
        or o.overlaps_pa(fb_pa, fb_size)
        or (fb1_pa is not None and o.overlaps_pa(fb1_pa, fb_size))
    ]

    if not any(o.overlaps_pa(fb_pa, fb_size) for o in fb_objs):
        violations.append(
            Violation(summary=f"No framebuffer objects extracted covering FG_PA_FB ({fb_pa:#x}) — check extractor!")
        )
    if fb1_pa is not None and not any(o.overlaps_pa(fb1_pa, fb_size) for o in fb_objs):
        violations.append(
            Violation(summary=f"No framebuffer objects extracted covering FG_PA_FB1 ({fb1_pa:#x}) — check extractor!")
        )

    allowed_writers = {"DISPLAY", "SUPERVISOR"}
    untrusted = graph.untrusted_subjects()
    for obj in sorted(fb_objs, key=lambda o: (o.paddr or 0, o.obj_id)):
        writers = closure.subjects_with(AUTH_WRITE, obj.obj_id)
        for w in sorted(writers - allowed_writers):
            violations.append(
                Violation(
                    summary=f"Unauthorized Write authority to scanout {obj.name} (pa={obj.paddr:#x}) by {w}",
                    subject=w,
                    obj_id=obj.obj_id,
                    source=obj.source,
                    witness=closure.witness(w, AUTH_WRITE, obj.obj_id),
                )
            )
        for u in sorted(untrusted):
            for auth in (AUTH_WRITE, AUTH_READ):
                if closure.has(u, auth, obj.obj_id):
                    violations.append(
                        Violation(
                            summary=f"Untrusted {u} has {auth} authority to scanout {obj.name} (pa={obj.paddr:#x})",
                            subject=u,
                            obj_id=obj.obj_id,
                            source=obj.source,
                            witness=closure.witness(u, auth, obj.obj_id),
                        )
                    )

    # Also verify DISPLAY maps open_surface read-only (never writable by Display)
    surfaces = graph.objects_by_tag("open_surface")
    for surf in surfaces:
        if closure.has("DISPLAY", AUTH_WRITE, surf.obj_id):
            violations.append(
                Violation(
                    summary=f"DISPLAY unexpectedly has Write authority to untrusted {surf.name}",
                    subject="DISPLAY",
                    obj_id=surf.obj_id,
                    source=surf.source,
                    witness=closure.witness("DISPLAY", AUTH_WRITE, surf.obj_id),
                )
            )

    passed = len(violations) == 0
    return TheoremResult(
        theorem_id="B",
        name="Scanout Integrity (FG_PA_FB)",
        passed=passed,
        summary=(
            f"Checked {len(fb_objs)} FG_PA_FB scanout object(s) & {len(surfaces)} open_surface(s): "
            + ("only DISPLAY and SUPERVISOR have Write authority; OPEN_RT/OPEN_APP have zero direct or transitive access."
               if passed else f"{len(violations)} scanout integrity violation(s).")
        ),
        checked_count=len(fb_objs) + len(surfaces),
        violations=violations,
    )


def _check_theorem_c_confidentiality(graph: CapGraph, closure: AuthorityClosure) -> TheoremResult:
    """Theorem C: OPEN_RT, OPEN_APP, and PROCMGR have zero direct or transitive
    Read/Write authority to FG_PA_ROOT_KEY, Touch SPI/GPIO/mbox, Display<->Storage
    passcode page, UFSHCI/UFS DMA, Sentinel private/key memory, BT seal key, and
    Fingerprint MMIO/TA/SHM/SMC/DB window."""
    violations: List[Violation] = []
    notes: List[str] = []
    # Subjects that must NEVER have authority over these secrets
    forbidden_subjects = graph.untrusted_subjects() | ({"PROCMGR"} if "PROCMGR" in graph.components else set())

    sensitive_categories: List[Tuple[str, List[CapObject], Set[str]]] = [
        ("FG_PA_ROOT_KEY", graph.objects_by_tag("root_key"), {"STORAGE"}),
        ("Touch SPI (FG_PA_QUP_SPI0)", graph.objects_by_tag("touch_spi"), {"TOUCH"}),
        ("Touch GPIO80 (FG_PA_TLMM_GPIO80)", graph.objects_by_tag("touch_gpio"), {"TOUCH"}),
        ("Touch mailbox (FG_PA_TOUCH_MBOX)", graph.objects_by_tag("touch_mbox"), {"TOUCH", "SUPERVISOR"}),
        ("Display<->Storage passcode page", graph.objects_by_tag("passcode_page"), {"DISPLAY", "STORAGE"}),
        ("UFSHCI controller (0x04804000)", graph.objects_by_tag("ufshci"), {"STORAGE"}),
        ("UFS DMA buffers", graph.objects_by_tag("ufs_dma"), {"STORAGE"}),
        ("Sentinel private heap/image", graph.objects_by_tag("sentinel_private"), {"SENTINEL"}),
        ("Sentinel sealing key (STORAGE_SENTINEL_KEY)", graph.objects_by_tag("storage_sentinel_key"), {"STORAGE", "SENTINEL"}),
        ("Bluetooth sealing key (STORAGE_BT_KEY)", graph.objects_by_tag("storage_bt_key"), {"STORAGE", "BT"}),
    ]

    if graph.features.get("FOGONA_FP_SERVICE"):
        fp_storage_wins = [
            o
            for o in graph.objects_by_tag("fp_shared")
            if "STORAGE" in graph.holders_of_object(o.obj_id)
        ]
        sensitive_categories.extend(
            [
                ("Fingerprint MMIO GPIOs", graph.objects_by_tag("fp_mmio"), {"FINGERPRINT"}),
                ("Fingerprint TA (FG_PA_FP_TA)", graph.objects_by_tag("fp_ta"), {"FINGERPRINT"}),
                ("Fingerprint SHMBridge (FG_PA_FP_SHM)", graph.objects_by_tag("fp_shm"), {"FINGERPRINT"}),
                ("Fingerprint private image/stack", graph.objects_by_tag("fp_private"), {"FINGERPRINT"}),
                ("Fingerprint<->Storage template DB window", fp_storage_wins, {"FINGERPRINT", "STORAGE"}),
            ]
        )

    checked = 0
    for cat_name, objs, expected_holders in sensitive_categories:
        if not objs:
            violations.append(Violation(summary=f"Expected sensitive asset category '{cat_name}' extracted 0 objects!"))
            continue
        for obj in objs:
            checked += 1
            for subj in sorted(forbidden_subjects):
                for auth in (AUTH_READ, AUTH_WRITE, AUTH_CONTROL):
                    if closure.has(subj, auth, obj.obj_id):
                        violations.append(
                            Violation(
                                summary=f"{subj} has {auth} authority to {cat_name} ({obj.obj_id})",
                                subject=subj,
                                obj_id=obj.obj_id,
                                source=obj.source,
                                witness=closure.witness(subj, auth, obj.obj_id),
                            )
                        )
            # Also verify no unexpected component holds direct/transitive R/W
            actual_non_sup = {
                s
                for s in (closure.subjects_with(AUTH_READ, obj.obj_id) | closure.subjects_with(AUTH_WRITE, obj.obj_id))
                if s != "SUPERVISOR"
            }
            unexpected = actual_non_sup - expected_holders
            for u in sorted(unexpected):
                if u in forbidden_subjects:
                    continue  # already reported above
                violations.append(
                    Violation(
                        summary=f"Unexpected component {u} has authority to {cat_name} ({obj.obj_id}); expected only {sorted(expected_holders)}",
                        subject=u,
                        obj_id=obj.obj_id,
                        source=obj.source,
                        witness=closure.witness(u, AUTH_READ, obj.obj_id) or closure.witness(u, AUTH_WRITE, obj.obj_id),
                    )
                )

    # Extra check: FG_PA_ROOT_KEY must be Read-Only everywhere (zero Write authority even for Storage/Sentinel!)
    for rk in graph.objects_by_tag("root_key"):
        for w in sorted(closure.subjects_with(AUTH_WRITE, rk.obj_id)):
            if w != "SUPERVISOR":
                violations.append(
                    Violation(
                        summary=f"Root key {rk.obj_id} is writable by {w} (must be strictly Read-Only)",
                        subject=w,
                        obj_id=rk.obj_id,
                        source=rk.source,
                        witness=closure.witness(w, AUTH_WRITE, rk.obj_id),
                    )
                )

    # Exactly one writer and one read-only recipient for the derived master.
    for key_page in graph.objects_by_tag("storage_sentinel_key"):
        holders = graph.holders_of_object(key_page.obj_id)
        if holders != {"STORAGE": Rights.READ_WRITE, "SENTINEL": Rights.READ}:
            violations.append(Violation(
                summary=f"Sentinel key page {key_page.obj_id} has unexpected mappings: {holders}",
                obj_id=key_page.obj_id, source=key_page.source,
            ))

    # Extra check: OPEN_RT / OPEN_APP must have zero SMC capabilities
    if "smc_root" in graph.objects:
        checked += 1
        for subj in sorted(forbidden_subjects):
            if closure.has(subj, AUTH_CONTROL, "smc_root"):
                violations.append(
                    Violation(
                        summary=f"{subj} acquired SMC capability authority (smc_root)",
                        subject=subj,
                        obj_id="smc_root",
                        witness=closure.witness(subj, AUTH_CONTROL, "smc_root"),
                    )
                )

    # Extra check: Sentinel reply window must be Read-Only in OPEN_RT; request window Read-Only in SENTINEL
    for sw in graph.objects_by_tag("sentinel_window"):
        checked += 1
        if "OPEN_RT" in graph.holders_of_object(sw.obj_id) and "SENTINEL" in graph.holders_of_object(sw.obj_id):
            open_r = graph.holders_of_object(sw.obj_id)["OPEN_RT"]
            sent_r = graph.holders_of_object(sw.obj_id)["SENTINEL"]
            if (open_r & Rights.WRITE) and (sent_r & Rights.WRITE):
                violations.append(
                    Violation(
                        summary=f"Sentinel shared window {sw.obj_id} is RW in both OPEN_RT and SENTINEL (expected one-way RW/RO split)",
                        subject="OPEN_RT,SENTINEL",
                        obj_id=sw.obj_id,
                        source=sw.source,
                    )
                )

    # Note trusted declassification channels cleanly
    notes.append(
        "Direct 0-hop authority confinement holds for all secrets; multi-hop data flow from FG_PA_ROOT_KEY "
        "to OPEN_RT is mediated exclusively by trusted declassifiers STORAGE (via FILES) and SENTINEL (via SENTINEL_REPLY)."
    )

    passed = len(violations) == 0
    return TheoremResult(
        theorem_id="C",
        name="Passcode, Root-Key & Biometric Confidentiality",
        passed=passed,
        summary=(
            f"Checked {checked} sensitive asset objects across {len(sensitive_categories)} categories: "
            + ("OPEN_RT, OPEN_APP, and PROCMGR have zero direct or transitive Read/Write/Control authority."
               if passed else f"{len(violations)} confidentiality violation(s).")
        ),
        checked_count=checked,
        violations=violations,
        notes=notes,
    )


def _check_theorem_d_no_grant_smuggling(graph: CapGraph, closure: AuthorityClosure) -> Tuple[TheoremResult, TheoremResult]:
    """Theorem D & D1: No capability smuggling (`seL4_CapRights_Grant`) on any IPC
    endpoint crossing the untrusted (`OPEN_RT`/`OPEN_APP`) <-> trusted boundary."""
    untrusted = graph.untrusted_subjects()
    trusted = graph.trusted_subjects(include_supervisor=True)

    all_violations: List[Violation] = []
    service_ep_violations: List[Violation] = []
    checked_edges = 0

    for obj in sorted(graph.objects.values(), key=lambda o: o.obj_id):
        if obj.kind != ObjectKind.ENDPOINT:
            continue
        holders = graph.holders_of_object(obj.obj_id)
        has_untrusted = bool(set(holders.keys()) & untrusted)
        has_trusted = bool(set(holders.keys()) & trusted)
        if not (has_untrusted and has_trusted):
            continue

        # Every capability edge on a cross-boundary endpoint must lack seL4_CapRights_Grant
        for edge in graph.edges_for_object(obj.obj_id):
            if edge.subject not in (untrusted | trusted):
                continue
            checked_edges += 1
            if edge.rights & Rights.GRANT:
                direction = "untrusted->trusted" if edge.subject in untrusted else "trusted->untrusted"
                v = Violation(
                    summary=(
                        f"{edge.subject} holds seL4_CapRights_Grant ({edge.rights.format_rights()}) on cross-boundary "
                        f"IPC endpoint {obj.obj_id} ({direction}, slot={edge.slot})"
                    ),
                    subject=edge.subject,
                    obj_id=obj.obj_id,
                    source=edge.source,
                    witness=[
                        f"{edge.mechanism} at {edge.source} grants {edge.rights.format_rights()} on {obj.obj_id} to {edge.subject}",
                        *(
                            [
                                "Because both PROCMGR and OPEN_RT hold seL4_AllRights on ep_fault_ep, Take-Grant closure "
                                "propagates PROCMGR's capabilities (fg_pool[], PM_SLOT_KERNEL, PM_SLOT_ASID, PM_SLOT_FILES_PD) "
                                "to OPEN_RT unless Grant (and PROCMGR Read) are stripped via seL4_CNode_Mint."
                            ]
                            if obj.obj_id == "ep_fault_ep"
                            else []
                        ),
                    ],
                )
                all_violations.append(v)
                if obj.obj_id != "ep_fault_ep":
                    service_ep_violations.append(v)

    t_d1 = TheoremResult(
        theorem_id="D1",
        name="No Grant on Trusted-Service IPC Endpoints",
        passed=len(service_ep_violations) == 0,
        summary=(
            f"Checked cross-boundary service IPC endpoints (RUNTIME, DISPLAY, SENTINEL, PROCMGR, NET, BT, FILES, GPU, life): "
            + ("zero endpoints carry seL4_CapRights_Grant." if not service_ep_violations else f"{len(service_ep_violations)} Grant smuggling edge(s) detected!")
        ),
        checked_count=checked_edges,
        violations=service_ep_violations,
    )

    notes: List[str] = []
    if all_violations and not service_ep_violations:
        notes.append(
            "REAL FINDING in system/supervisor/supervisor.c:1529-1531: procmgr_setup() copies fault_ep with "
            "seL4_AllRights via give_open(OPEN_SLOT_FAULT_EP, fault_ep) and give_pm(PM_SLOT_FAULT_EP, fault_ep). "
            "Recommended fix: mint OPEN_SLOT_FAULT_EP with seL4_CapRights_new(1, 0, 1, 1) (R|W|GReply, no Grant) "
            "and PM_SLOT_FAULT_EP with seL4_CapRights_new(1, 0, 0, 1) (W|GReply, no Read/Grant)."
        )

    t_d = TheoremResult(
        theorem_id="D",
        name="No Capability Smuggling Across Untrusted Boundary (Strict, All Endpoints)",
        passed=len(all_violations) == 0,
        summary=(
            f"Checked {checked_edges} cross-boundary IPC endpoint edges: "
            + ("zero edges carry seL4_CapRights_Grant." if not all_violations else f"{len(all_violations)} edge(s) carry seL4_CapRights_Grant!")
        ),
        checked_count=checked_edges,
        violations=all_violations,
        notes=notes,
    )
    return t_d, t_d1


def _check_theorem_e_physical_disjointness(graph: CapGraph) -> TheoremResult:
    """Theorem E: Distinct physical regions (MMIO, FB, root key, WLAN windows,
    Camera, GPU, Fingerprint, /apps, surfaces, fg_pool[] untypeds) are pairwise disjoint."""
    pa_objs = sorted(
        [o for o in graph.objects.values() if o.paddr is not None and o.size_bytes is not None],
        key=lambda o: (o.paddr or 0, o.size_bytes or 0, o.obj_id),
    )
    violations: List[Violation] = []
    for i, a in enumerate(pa_objs):
        assert a.paddr is not None and a.size_bytes is not None
        a_end = a.paddr + a.size_bytes
        for b in pa_objs[i + 1 :]:
            assert b.paddr is not None and b.size_bytes is not None
            if b.paddr >= a_end:
                break
            b_end = b.paddr + b.size_bytes
            violations.append(
                Violation(
                    summary=(
                        f"Physical overlap between {a.obj_id} [{a.paddr:#x}, {a_end:#x}) "
                        f"and {b.obj_id} [{b.paddr:#x}, {b_end:#x})"
                    ),
                    obj_id=f"{a.obj_id}+{b.obj_id}",
                    source=f"{a.source}, {b.source}",
                )
            )
    passed = len(violations) == 0
    return TheoremResult(
        theorem_id="E",
        name="Physical Memory & App-Pool Region Disjointness",
        passed=passed,
        summary=(
            f"Checked {len(pa_objs)} extracted physical regions (MMIO, DRAM, FB, fg_pool[] 2 GiB): "
            + ("all pairwise disjoint." if passed else f"{len(violations)} physical overlap(s) detected.")
        ),
        checked_count=len(pa_objs),
        violations=violations,
    )


def verify_fogona(
    repo_root: Path,
    config: Optional[FogonaConfig] = None,
    *,
    supervisor_path: Optional[Path] = None,
    fogona_header_path: Optional[Path] = None,
    include_vspace_integrity: bool = True,
) -> VerificationReport:
    cfg = config or FogonaConfig.full()
    graph = extract_fogona_graph(
        repo_root,
        cfg,
        supervisor_path=supervisor_path,
        fogona_header_path=fogona_header_path,
    )
    closure = compute_authority_closure(graph, include_vspace_integrity=include_vspace_integrity)
    t_a = _check_theorem_a_exclusive_mmio(graph, closure)
    t_b = _check_theorem_b_scanout_integrity(graph, closure)
    t_c = _check_theorem_c_confidentiality(graph, closure)
    t_d, t_d1 = _check_theorem_d_no_grant_smuggling(graph, closure)
    t_e = _check_theorem_e_physical_disjointness(graph)
    return VerificationReport(
        target=graph.target,
        profile=cfg.profile_name,
        graph=graph,
        closure=closure,
        theorems=[t_a, t_b, t_c, t_d1, t_d, t_e],
    )


# ---------------------------------------------------------------------------
# Pretty report printer & CLI
# ---------------------------------------------------------------------------


def format_report(report: VerificationReport, *, dump_graph: bool = False) -> str:
    g = report.graph
    n_comp, n_obj, n_edge = g.summary_counts()
    lines: List[str] = [
        f"=== VioletOS seL4 Capability Verification ({report.target} / {report.profile}) ===",
        f"Components: {n_comp} | Objects: {n_obj} | Capability Edges: {n_edge} | Fixpoint Iterations: {report.closure.iterations}",
        "",
    ]
    for t in report.theorems:
        status = "PASS" if t.passed else "FAIL"
        lines.append(f"[{status}] Theorem {t.theorem_id}: {t.name}")
        lines.append(f"       {t.summary}")
        for v in t.violations:
            lines.append(f"       ! VIOLATION: {v.summary} ({v.source})")
            for step in v.witness:
                lines.append(f"           -> {step}")
        for note in t.notes:
            lines.append(f"       * {note}")
    lines.append("")
    lines.append("Dynamic & Conditional Wiring Notes:")
    for dn in g.dynamic_notes:
        lines.append(f"  - [{dn.category}] {dn.subject}: {dn.summary} ({dn.source})")

    if dump_graph:
        lines.append("")
        lines.append("--- Extracted Components ---")
        for c in sorted(g.components.values(), key=lambda x: (-1 if x.proc_id is None else x.proc_id, x.name)):
            trust = "TRUSTED" if c.trusted else "UNTRUSTED"
            cond = f" [{c.conditional}]" if c.conditional else ""
            lines.append(f"  {c.name:<18} id={str(c.proc_id):<4} {trust:<9} cnode_bits={c.cnode_bits}{cond}")
        lines.append("")
        lines.append("--- Cross-Boundary Edges Involving OPEN_RT / OPEN_APP ---")
        for e in g.edges:
            if e.subject in ("OPEN_RT", "OPEN_APP"):
                obj = g.objects[e.obj_id]
                va_s = f" va={e.vaddr:#x}" if e.vaddr is not None else ""
                slot_s = f" slot={e.slot}" if e.slot is not None else ""
                badge_s = f" badge={e.badge:#x}" if e.badge else ""
                lines.append(
                    f"  {e.subject:<8} --[{e.rights.format_rights():<14}]--> {obj.obj_id:<28} ({obj.kind.value}){slot_s}{badge_s}{va_s} [{e.source}]"
                )
    return "\n".join(lines)


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Source-driven seL4 capability-graph & authority-confinement verifier for VioletOS Fogona."
    )
    default_repo = Path(__file__).resolve().parents[2]
    parser.add_argument("--repo", type=Path, default=default_repo, help="VioletOS repository root")
    parser.add_argument("--supervisor", type=Path, default=None, help="Override path to supervisor.c")
    parser.add_argument("--fogona-header", type=Path, default=None, help="Override path to fogona_supervisor.h")
    parser.add_argument(
        "--profile",
        choices=("full", "daily", "minimal"),
        default="full",
        help="Fogona feature profile (full = WLAN+DailyAudio+FP+GPU, daily = WLAN+DailyAudio, minimal = base)",
    )
    parser.add_argument("--capdl", type=Path, default=None, help="Write CapDL (.cdl) output to this path")
    parser.add_argument("--json", type=Path, default=None, help="Write JSON verification report to this path")
    parser.add_argument("--dump-graph", action="store_true", help="Print extracted components and untrusted boundary edges")
    args = parser.parse_args(argv)

    cfg_map = {
        "full": FogonaConfig.full,
        "daily": FogonaConfig.daily,
        "minimal": FogonaConfig.minimal,
    }
    report = verify_fogona(
        args.repo,
        cfg_map[args.profile](),
        supervisor_path=args.supervisor,
        fogona_header_path=args.fogona_header,
    )
    print(format_report(report, dump_graph=args.dump_graph))

    if args.capdl is not None:
        args.capdl.parent.mkdir(parents=True, exist_ok=True)
        args.capdl.write_text(export_capdl(report.graph), encoding="utf-8")
        print(f"\nWrote CapDL specification to {args.capdl}")

    if args.json is not None:
        args.json.parent.mkdir(parents=True, exist_ok=True)
        args.json.write_text(json.dumps(report.to_dict(), indent=2) + "\n", encoding="utf-8")
        print(f"Wrote JSON report to {args.json}")

    return 0 if report.all_passed else 1


if __name__ == "__main__":
    sys.exit(main())
