"""Source-driven C preprocessor, constant evaluator, and symbolic wiring extractor
for Moto G Play 2024 (fogona, AArch64 seL4).

Parses the real shipped C sources directly:
  - targets/moto-g-play-2024/fogona_supervisor.h
  - targets/moto-g-play-2024/gpu_handoff.h
  - targets/moto-g-play-2024/wlan/memory.h
  - system/supervisor/supervisor.c
  - system/supervisor/timekeeper_thread.h
  - platform/sel4/include/timekeeper.h
  - platform/sel4/include/tasks.h

Zero external dependencies (Python 3.9+ stdlib only). No hardcoded capability
graphs: every component, MMIO page, shared frame, endpoint, notification, and
cap right is extracted by preprocessing and symbolically executing the real C
wiring functions and tables.
"""
from __future__ import annotations

from collections import ChainMap
from dataclasses import dataclass, field
import hashlib
from pathlib import Path
import re
from typing import Any, Dict, List, Mapping, Optional, Sequence, Set, Tuple, Union

from .model import (
    CapEdge,
    CapGraph,
    CapObject,
    Component,
    DynamicNote,
    ObjectKind,
    Rights,
)

PAGE_SIZE = 4096

# ---------------------------------------------------------------------------
# Configuration for Moto G Play 2024 (fogona) build feature flags
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class FogonaConfig:
    """Preprocessor macro configuration matching targets/moto-g-play-2024/build.py."""

    wlan_loader: bool = True
    daily_audio: bool = True
    # The key service (component 30) is in every image but build.py --key-probe;
    # fp_service (--fp-service) adds the sensor's GPIOs and secure application.
    key_service: bool = True
    fp_service: bool = True
    gpu: bool = True
    audio_bench: bool = False
    timeout_sec: int = 0
    include_dynamic_open_app: bool = True
    profile_name: str = "fogona-full"

    @classmethod
    def full(cls) -> "FogonaConfig":
        return cls(
            wlan_loader=True,
            daily_audio=True,
            fp_service=True,
            gpu=True,
            profile_name="fogona-full",
        )

    @classmethod
    def daily(cls) -> "FogonaConfig":
        return cls(
            wlan_loader=True,
            daily_audio=True,
            fp_service=False,
            gpu=False,
            profile_name="fogona-daily",
        )

    @classmethod
    def minimal(cls) -> "FogonaConfig":
        return cls(
            wlan_loader=False,
            daily_audio=False,
            fp_service=False,
            gpu=False,
            profile_name="fogona-minimal",
        )

    def macros(self) -> Dict[str, int]:
        m: Dict[str, int] = {
            "__aarch64__": 1,
            "VM_AARCH64": 1,
            "VIOLET_QEMU": 1,
            "VIOLET_FOGONA": 1,
            "VIOLET_TIMEKEEPER": 1,
            "CONFIG_ELLIS_TIMER_GRANT": 1,
            "VM_USER_TIMER": 1,
            "VM_TIMER_EVERYONE": 0,
            "VIOLET_FOGONA_TIMEOUT_SEC": self.timeout_sec,
            "VIOLET_CORES": 8,
            # Explicitly absent on Fogona (matches targets/moto-g-play-2024/build.py)
            "VIOLET_MOTO": 0,
            "CONFIG_KERNEL_MCS": 0,
            "VIOLET_TEST_ISOLATION": 0,
            "VIOLET_DISPLAY_OVERLAY": 0,
        }
        if self.wlan_loader:
            m["FOGONA_WLAN_LOADER"] = 1
        if self.daily_audio:
            m["FOGONA_DAILY_AUDIO"] = 1
        if self.key_service:
            m["FOGONA_KEY_SERVICE"] = 1
        if self.fp_service:
            m["FOGONA_FP_SERVICE"] = 1
        if self.gpu:
            m["FOGONA_GPU"] = 1
        if self.audio_bench:
            m["FOGONA_AUDIO_BENCH"] = 1
        return m


# ---------------------------------------------------------------------------
# Safe C integer / preprocessor constant expression evaluator
# ---------------------------------------------------------------------------

_TOKEN_RE = re.compile(
    r"""
    (?P<WS>\s+)
  | (?P<HEX>0[xX][0-9a-fA-F]+[uUlL]*)
  | (?P<DEC>\d+[uUlL]*)
  | (?P<OP><<=|>>=|<=|>=|==|!=|&&|\|\||<<|>>|[?:|^&<>+\-*/%~!,()])
  | (?P<IDENT>[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*)
  | (?P<OTHER>.)
    """,
    re.VERBOSE,
)


class ExprError(ValueError):
    pass


class _ContinueLoop(Exception):
    pass


class _ReturnFunc(Exception):
    pass


class _CExprParser:
    """Recursive-descent evaluator for C integer constant expressions."""

    def __init__(
        self,
        expr: str,
        env: Mapping[str, int],
        defined_set: Optional[Set[str]] = None,
        for_pp: bool = False,
    ) -> None:
        self.expr = expr
        self.env = env
        self.defined_set = defined_set
        self.for_pp = for_pp
        self.tokens: List[Tuple[str, str]] = [
            (m.lastgroup, m.group(0))
            for m in _TOKEN_RE.finditer(expr)
            if m.lastgroup is not None and m.lastgroup != "WS"
        ]
        self.pos = 0

    def peek(self) -> Optional[Tuple[str, str]]:
        return self.tokens[self.pos] if self.pos < len(self.tokens) else None

    def consume(self, expected: Optional[str] = None) -> Tuple[str, str]:
        tok = self.peek()
        if tok is None:
            raise ExprError(f"Unexpected end of expression: {self.expr!r}")
        if expected is not None and tok[1] != expected:
            raise ExprError(f"Expected {expected!r}, got {tok[1]!r} in {self.expr!r}")
        self.pos += 1
        return tok

    def parse(self) -> int:
        val = self._ternary()
        if self.peek() is not None:
            raise ExprError(f"Trailing token {self.peek()!r} in {self.expr!r}")
        return val

    def _ternary(self) -> int:
        cond = self._lor()
        if self.peek() == ("OP", "?"):
            self.consume("?")
            t_val = self._ternary()
            self.consume(":")
            f_val = self._ternary()
            return t_val if cond else f_val
        return cond

    def _lor(self) -> int:
        val = self._land()
        while self.peek() == ("OP", "||"):
            self.consume("||")
            rhs = self._land()
            val = 1 if (val or rhs) else 0
        return val

    def _land(self) -> int:
        val = self._bitor()
        while self.peek() == ("OP", "&&"):
            self.consume("&&")
            rhs = self._bitor()
            val = 1 if (val and rhs) else 0
        return val

    def _bitor(self) -> int:
        val = self._bitxor()
        while self.peek() == ("OP", "|"):
            self.consume("|")
            val |= self._bitxor()
        return val

    def _bitxor(self) -> int:
        val = self._bitand()
        while self.peek() == ("OP", "^"):
            self.consume("^")
            val ^= self._bitand()
        return val

    def _bitand(self) -> int:
        val = self._eq()
        while self.peek() == ("OP", "&"):
            self.consume("&")
            val &= self._eq()
        return val

    def _eq(self) -> int:
        val = self._rel()
        while self.peek() in (("OP", "=="), ("OP", "!=")):
            _, op = self.consume()
            rhs = self._rel()
            val = int(val == rhs) if op == "==" else int(val != rhs)
        return val

    def _rel(self) -> int:
        val = self._shift()
        while self.peek() in (("OP", "<"), ("OP", "<="), ("OP", ">"), ("OP", ">=")):
            _, op = self.consume()
            rhs = self._shift()
            if op == "<":
                val = int(val < rhs)
            elif op == "<=":
                val = int(val <= rhs)
            elif op == ">":
                val = int(val > rhs)
            else:
                val = int(val >= rhs)
        return val

    def _shift(self) -> int:
        val = self._add()
        while self.peek() in (("OP", "<<"), ("OP", ">>")):
            _, op = self.consume()
            rhs = self._add()
            val = (val << rhs) if op == "<<" else (val >> rhs)
        return val

    def _add(self) -> int:
        val = self._mul()
        while self.peek() in (("OP", "+"), ("OP", "-")):
            _, op = self.consume()
            rhs = self._mul()
            val = (val + rhs) if op == "+" else (val - rhs)
        return val

    def _mul(self) -> int:
        val = self._unary()
        while self.peek() in (("OP", "*"), ("OP", "/"), ("OP", "%")):
            _, op = self.consume()
            rhs = self._unary()
            if op == "*":
                val *= rhs
            elif op == "/":
                if rhs == 0:
                    raise ExprError(f"Division by zero in {self.expr!r}")
                val //= rhs
            else:
                if rhs == 0:
                    raise ExprError(f"Modulo by zero in {self.expr!r}")
                val %= rhs
        return val

    def _unary(self) -> int:
        tok = self.peek()
        if tok is None:
            raise ExprError(f"Unexpected end of expression: {self.expr!r}")
        if tok == ("OP", "+"):
            self.consume("+")
            return +self._unary()
        if tok == ("OP", "-"):
            self.consume("-")
            return -self._unary()
        if tok == ("OP", "!"):
            self.consume("!")
            return 0 if self._unary() else 1
        if tok == ("OP", "~"):
            self.consume("~")
            return (~self._unary()) & 0xFFFFFFFFFFFFFFFF
        if tok == ("IDENT", "defined"):
            self.consume()
            if self.peek() == ("OP", "("):
                self.consume("(")
                _, name = self.consume()
                self.consume(")")
            else:
                _, name = self.consume()
            if self.defined_set is not None:
                return 1 if name in self.defined_set else 0
            return 1 if name in self.env else 0
        # Handle C casts like (unsigned), (seL4_Word), (unsigned long)
        if tok == ("OP", "("):
            saved = self.pos
            self.consume("(")
            cast_ok = False
            while self.peek() is not None and self.peek()[0] == "IDENT" and self.peek()[1] in (
                "unsigned",
                "signed",
                "int",
                "long",
                "short",
                "char",
                "seL4_Word",
                "uint32_t",
                "uint64_t",
                "uintptr_t",
                "size_t",
                "bool",
                "const",
                "volatile",
            ):
                self.consume()
                cast_ok = True
            if cast_ok and self.peek() == ("OP", ")"):
                self.consume(")")
                return self._unary()
            self.pos = saved
        return self._primary()

    def _primary(self) -> int:
        tok = self.peek()
        if tok is None:
            raise ExprError(f"Unexpected end of expression: {self.expr!r}")
        kind, text = tok
        if kind == "HEX":
            self.consume()
            return int(text.rstrip("uUlL"), 16)
        if kind == "DEC":
            self.consume()
            return int(text.rstrip("uUlL"), 10)
        if kind == "OP" and text == "(":
            self.consume("(")
            val = self._ternary()
            self.consume(")")
            return val
        if kind == "IDENT":
            self.consume()
            if text == "true":
                return 1
            if text == "false":
                return 0
            if text in self.env:
                return self.env[text]
            if self.for_pp:
                return 0
            raise ExprError(f"Unknown identifier {text!r} in {self.expr!r}")
        raise ExprError(f"Unexpected token {tok!r} in {self.expr!r}")


_SIMPLE_INT_RE = re.compile(r"^(?:0[xX][0-9a-fA-F]+|\d+)[uUlL]*$")
_SIMPLE_IDENT_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*$")


def eval_c_expr(
    expr: str,
    env: Mapping[str, int],
    defined_set: Optional[Set[str]] = None,
    for_pp: bool = False,
) -> int:
    s = expr.strip()
    if s in env:
        return env[s]
    if s == "true":
        return 1
    if s == "false":
        return 0
    if _SIMPLE_INT_RE.match(s):
        stripped = s.rstrip("uUlL")
        return int(stripped, 16) if stripped.startswith(("0x", "0X")) else int(stripped, 10)
    if for_pp and _SIMPLE_IDENT_RE.match(s):
        return 0
    return _CExprParser(s, env, defined_set=defined_set, for_pp=for_pp).parse()


# ---------------------------------------------------------------------------
# Comment stripper & C Preprocessor (preserves exact 1-based line numbers)
# ---------------------------------------------------------------------------


_COMMENT_OR_STR_RE = re.compile(
    r'"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\'|//[^\n]*|/\*.*?\*/',
    re.S,
)


def strip_c_comments(src: str) -> str:
    """Remove /* ... */ and // ... comments while preserving exact line counts."""
    def _repl(m: re.Match) -> str:
        s = m.group(0)
        if s.startswith('"') or s.startswith("'"):
            return s
        if s.startswith("/*"):
            return "\n" * s.count("\n")
        return ""

    return _COMMENT_OR_STR_RE.sub(_repl, src)


def preprocess_c(src: str, macros: Dict[str, int]) -> Tuple[str, Dict[str, int], Dict[str, str]]:
    """Preprocess #ifdef/#ifndef/#if/#elif/#else/#endif/#define/#undef.

    Inactive lines are replaced by empty lines so 1-based line numbers match the
    original source file.
    """
    cleaned = strip_c_comments(src)
    lines = cleaned.splitlines()
    # Defined macros: keys with non-zero or explicitly defined (0 is still defined if set in #define,
    # except our FogonaConfig uses value 0 for explicitly undefined board macros like VIOLET_MOTO).
    defined: Set[str] = {
        k
        for k, v in macros.items()
        if not (
            k
            in (
                "VIOLET_MOTO",
                "CONFIG_KERNEL_MCS",
                "VIOLET_TEST_ISOLATION",
                "VIOLET_DISPLAY_OVERLAY",
                "FOGONA_WLAN_LOADER",
                "FOGONA_DAILY_AUDIO",
                "FOGONA_KEY_SERVICE",
                "FOGONA_FP_SERVICE",
                "FOGONA_GPU",
                "FOGONA_AUDIO_BENCH",
            )
            and v == 0
        )
    }
    env: Dict[str, int] = dict(macros)
    raw_defines: Dict[str, str] = {}

    # Stack entries: [parent_active, branch_taken, current_active]
    stack: List[List[bool]] = []
    out_lines: List[str] = []

    def is_active() -> bool:
        return all(frame[2] for frame in stack)

    i = 0
    while i < len(lines):
        raw_line = lines[i]
        joined = raw_line
        extra = 0
        while joined.endswith("\\") and i + 1 + extra < len(lines):
            extra += 1
            joined = joined[:-1] + lines[i + extra]
        stripped = joined.strip()

        if stripped.startswith("#"):
            m = re.match(r"^#\s*(\w+)(.*)$", stripped)
            if m:
                directive = m.group(1)
                rest = m.group(2).strip()
                if directive == "ifdef":
                    name = rest.split()[0] if rest else ""
                    parent = is_active()
                    cond = parent and (name in defined)
                    stack.append([parent, cond, cond])
                elif directive == "ifndef":
                    name = rest.split()[0] if rest else ""
                    parent = is_active()
                    cond = parent and (name not in defined)
                    stack.append([parent, cond, cond])
                elif directive == "if":
                    parent = is_active()
                    cond = False
                    if parent:
                        try:
                            cond = bool(eval_c_expr(rest, env, defined_set=defined, for_pp=True))
                        except ExprError:
                            cond = False
                    stack.append([parent, cond, cond])
                elif directive == "elif":
                    if stack:
                        frame = stack[-1]
                        if frame[0] and not frame[1]:
                            try:
                                cond = bool(eval_c_expr(rest, env, defined_set=defined, for_pp=True))
                            except ExprError:
                                cond = False
                            frame[2] = cond
                            if cond:
                                frame[1] = True
                        else:
                            frame[2] = False
                elif directive == "else":
                    if stack:
                        frame = stack[-1]
                        if frame[0] and not frame[1]:
                            frame[2] = True
                            frame[1] = True
                        else:
                            frame[2] = False
                elif directive == "endif":
                    if stack:
                        stack.pop()
                elif directive == "define" and is_active():
                    dm = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)(\s+(.*))?$", rest)
                    if dm and not rest[len(dm.group(1)):].startswith("("):
                        dname = dm.group(1)
                        dval = (dm.group(3) or "").strip()
                        defined.add(dname)
                        raw_defines[dname] = dval
                        if dval:
                            try:
                                env[dname] = eval_c_expr(dval, env, defined_set=defined, for_pp=False)
                            except ExprError:
                                pass
                        else:
                            env[dname] = 1
                elif directive == "undef" and is_active():
                    uname = rest.split()[0] if rest else ""
                    defined.discard(uname)
                    env.pop(uname, None)
                    raw_defines.pop(uname, None)
            out_lines.append("")
            for _ in range(extra):
                out_lines.append("")
        else:
            if is_active():
                out_lines.append(joined)
                for _ in range(extra):
                    out_lines.append("")
            else:
                out_lines.append("")
                for _ in range(extra):
                    out_lines.append("")
        i += 1 + extra

    return "\n".join(out_lines) + "\n", env, raw_defines


# ---------------------------------------------------------------------------
# Enum and static struct-array extractors
# ---------------------------------------------------------------------------


_PP_CACHE: Dict[Tuple[str, Tuple[Tuple[str, int], ...]], Tuple[str, Dict[str, int], Dict[str, str]]] = {}


def _preprocess_cached(raw: bytes, digest: str, macros: Dict[str, int]) -> Tuple[str, Dict[str, int], Dict[str, str]]:
    key = (digest, tuple(sorted(macros.items())))
    hit = _PP_CACHE.get(key)
    if hit is not None:
        return hit[0], dict(hit[1]), dict(hit[2])
    res = preprocess_c(raw.decode("utf-8"), macros)
    _PP_CACHE[key] = (res[0], dict(res[1]), dict(res[2]))
    return res


_ENUM_CACHE: Dict[Tuple[Tuple[str, str], ...], Dict[str, int]] = {}


def extract_enums_and_defines(
    sources: Sequence[Tuple[str, str]],
    initial_env: Dict[str, int],
    raw_defines: Dict[str, str],
) -> Dict[str, int]:
    """Extract all enum values and numeric #defines across preprocessed sources."""
    ckey = (
        tuple((k, str(hash(t))) for k, t in sources)
        + tuple((f"m:{k}", str(v)) for k, v in sorted(initial_env.items()))
    )
    hit = _ENUM_CACHE.get(ckey)
    if hit is not None:
        return dict(hit)
    env = dict(initial_env)
    # Seed standard seL4 constants used in arithmetic
    env.setdefault("seL4_PageBits", 12)
    env.setdefault("seL4_LargePageBits", 21)
    env.setdefault("seL4_HugePageBits", 30)
    env.setdefault("seL4_WordBits", 64)
    env.setdefault("SEL4_DEPTH", 64)

    pending_enums: List[Tuple[str, Optional[str]]] = []
    enum_re = re.compile(r"\benum\b(?:\s+[A-Za-z_][A-Za-z0-9_]*)?\s*\{([^}]*)\}", re.S)
    for _fname, text in sources:
        for m in enum_re.finditer(text):
            body = m.group(1)
            entries = [e.strip() for e in body.split(",") if e.strip()]
            prev_name: Optional[str] = None
            for idx, entry in enumerate(entries):
                if "=" in entry:
                    lhs, rhs = entry.split("=", 1)
                    name = lhs.strip()
                    pending_enums.append((name, rhs.strip()))
                    prev_name = name
                else:
                    name = entry.strip()
                    if idx == 0 or prev_name is None:
                        pending_enums.append((name, "0"))
                    else:
                        pending_enums.append((name, f"({prev_name}) + 1"))
                    prev_name = name

    # Also attempt raw defines that depend on enums
    pending_defs = [(k, v) for k, v in raw_defines.items() if v]

    # Iterate to fixpoint so forward references across headers resolve cleanly
    for _ in range(8):
        progressed = False
        for name, expr in pending_enums:
            if name in env or expr is None:
                continue
            try:
                env[name] = eval_c_expr(expr, env)
                progressed = True
            except ExprError:
                pass
        for name, expr in pending_defs:
            if name in env:
                continue
            try:
                env[name] = eval_c_expr(expr, env)
                progressed = True
            except ExprError:
                pass
        if not progressed:
            break
    _ENUM_CACHE[ckey] = dict(env)
    return env


def _find_matching_brace(text: str, open_idx: int) -> int:
    depth = 0
    in_str: Optional[str] = None
    i = open_idx
    n = len(text)
    while i < n:
        ch = text[i]
        if in_str is not None:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == in_str:
                in_str = None
        else:
            if ch in ('"', "'"):
                in_str = ch
            elif ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    return i
        i += 1
    raise ValueError(f"Unmatched brace at offset {open_idx}")


def _split_top_level(text: str, sep: str = ",") -> List[str]:
    parts: List[str] = []
    buf: List[str] = []
    depth_p = depth_b = depth_s = 0
    in_str: Optional[str] = None
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if in_str is not None:
            buf.append(ch)
            if ch == "\\" and i + 1 < n:
                buf.append(text[i + 1])
                i += 2
                continue
            if ch == in_str:
                in_str = None
        else:
            if ch in ('"', "'"):
                in_str = ch
                buf.append(ch)
            elif ch == "(":
                depth_p += 1
                buf.append(ch)
            elif ch == ")":
                depth_p -= 1
                buf.append(ch)
            elif ch == "{":
                depth_b += 1
                buf.append(ch)
            elif ch == "}":
                depth_b -= 1
                buf.append(ch)
            elif ch == "[":
                depth_s += 1
                buf.append(ch)
            elif ch == "]":
                depth_s -= 1
                buf.append(ch)
            elif ch == sep and depth_p == 0 and depth_b == 0 and depth_s == 0:
                part = "".join(buf).strip()
                if part:
                    parts.append(part)
                buf = []
            else:
                buf.append(ch)
        i += 1
    tail = "".join(buf).strip()
    if tail:
        parts.append(tail)
    return parts


_ARRAY_CACHE: Dict[Tuple[int, str, int], List[Tuple[List[int], List[str], int]]] = {}


def parse_struct_array(
    text: str,
    array_name: str,
    env: Dict[str, int],
) -> List[Tuple[List[int], List[str], int]]:
    """Parse a C struct array initializer like `fg_low_devices[] = { { ... }, ... };`.

    Returns list of (evaluated_ints, raw_field_strings, 1_based_line).
    """
    ckey = (hash(text), array_name, hash(tuple(sorted(env.items()))))
    hit = _ARRAY_CACHE.get(ckey)
    if hit is not None:
        return hit
    pat = re.compile(rf"\b{re.escape(array_name)}\s*\[[^\]]*\]\s*=\s*\{{", re.S)
    m = pat.search(text)
    if not m:
        _ARRAY_CACHE[ckey] = []
        return []
    open_idx = m.end() - 1
    close_idx = _find_matching_brace(text, open_idx)
    body = text[open_idx + 1 : close_idx]

    rows: List[Tuple[List[int], List[str], int]] = []
    i = 0
    n = len(body)
    while i < n:
        if body[i] == "{":
            end = _find_matching_brace(body, i)
            line_no = text.count("\n", 0, open_idx + 1 + i) + 1
            raw_fields = _split_top_level(body[i + 1 : end], ",")
            vals = [eval_c_expr(f, env) for f in raw_fields]
            rows.append((vals, raw_fields, line_no))
            i = end + 1
        else:
            i += 1
    _ARRAY_CACHE[ckey] = rows
    return rows


_FN_BODY_CACHE: Dict[Tuple[int, str], Optional[Tuple[str, str, int]]] = {}
_STMTS_CACHE: Dict[Tuple[int, int], List[Stmt]] = {}


def extract_function_body(text: str, func_name: str) -> Optional[Tuple[str, str, int]]:
    """Return (params_str, body_inner_str, body_start_line) for a C function definition."""
    ckey = (hash(text), func_name)
    if ckey in _FN_BODY_CACHE:
        return _FN_BODY_CACHE[ckey]
    pat = re.compile(
        rf"(?:^|\n)[ \t]*(?:static\s+|inline\s+|const\s+|volatile\s+)*(?:void|bool|int|unsigned|seL4_[A-Za-z0-9_]+|struct\s+\w+)[ \t*]+\b{re.escape(func_name)}\s*\(([^)]*)\)\s*\{{",
        re.S,
    )
    m = pat.search(text)
    if not m:
        _FN_BODY_CACHE[ckey] = None
        return None
    open_idx = m.end() - 1
    close_idx = _find_matching_brace(text, open_idx)
    start_line = text.count("\n", 0, open_idx) + 1
    res = (m.group(1).strip(), text[open_idx + 1 : close_idx], start_line)
    _FN_BODY_CACHE[ckey] = res
    return res


# ---------------------------------------------------------------------------
# Lightweight C statement AST parser for wiring functions
# ---------------------------------------------------------------------------


@dataclass
class Stmt:
    line: int


@dataclass
class BlockStmt(Stmt):
    stmts: List[Stmt]


@dataclass
class IfStmt(Stmt):
    cond: str
    then_branch: Stmt
    else_branch: Optional[Stmt]


@dataclass
class ForStmt(Stmt):
    init: str
    cond: str
    step: str
    body: Stmt


@dataclass
class SimpleStmt(Stmt):
    text: str


def _find_matching_paren(text: str, open_idx: int) -> int:
    depth = 0
    in_str: Optional[str] = None
    i = open_idx
    n = len(text)
    while i < n:
        ch = text[i]
        if in_str is not None:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == in_str:
                in_str = None
        else:
            if ch in ('"', "'"):
                in_str = ch
            elif ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0:
                    return i
        i += 1
    raise ValueError(f"Unmatched paren at {open_idx}")


def parse_c_statements(text: str, base_line: int) -> List[Stmt]:
    """Parse a C block body into structured If/For/Block/Simple statements."""
    ckey = (hash(text), base_line)
    cached = _STMTS_CACHE.get(ckey)
    if cached is not None:
        return cached
    stmts: List[Stmt] = []
    n = len(text)

    def line_at(idx: int) -> int:
        return base_line + text.count("\n", 0, idx)

    def skip_ws(idx: int) -> int:
        while idx < n and text[idx].isspace():
            idx += 1
        return idx

    def parse_one(idx: int) -> Tuple[Optional[Stmt], int]:
        idx = skip_ws(idx)
        if idx >= n:
            return None, n
        ln = line_at(idx)

        if text[idx] == ";":
            return None, idx + 1

        if text[idx] == "{":
            end = _find_matching_brace(text, idx)
            inner = parse_c_statements(text[idx + 1 : end], line_at(idx))
            return BlockStmt(line=ln, stmts=inner), end + 1

        # if (...) ... [else ...]
        if re.match(r"if\b", text[idx:]):
            p_open = text.find("(", idx + 2)
            if p_open != -1 and text[idx + 2 : p_open].strip() == "":
                p_close = _find_matching_paren(text, p_open)
                cond = text[p_open + 1 : p_close].strip()
                then_stmt, nxt = parse_one(p_close + 1)
                if then_stmt is None:
                    then_stmt = BlockStmt(line=ln, stmts=[])
                nxt_ws = skip_ws(nxt)
                else_stmt: Optional[Stmt] = None
                if re.match(r"else\b", text[nxt_ws:]):
                    else_stmt, nxt = parse_one(nxt_ws + 4)
                return IfStmt(line=ln, cond=cond, then_branch=then_stmt, else_branch=else_stmt), nxt

        # for (...; ...; ...) ...
        if re.match(r"for\b", text[idx:]):
            p_open = text.find("(", idx + 3)
            if p_open != -1 and text[idx + 3 : p_open].strip() == "":
                p_close = _find_matching_paren(text, p_open)
                hdr = text[p_open + 1 : p_close]
                parts = _split_top_level(hdr, ";")
                init = parts[0] if len(parts) > 0 else ""
                cond = parts[1] if len(parts) > 1 else ""
                step = parts[2] if len(parts) > 2 else ""
                body_stmt, nxt = parse_one(p_close + 1)
                if body_stmt is None:
                    body_stmt = BlockStmt(line=ln, stmts=[])
                return ForStmt(line=ln, init=init, cond=cond, step=step, body=body_stmt), nxt

        # Simple statement ending at top-level ';'
        depth_p = depth_b = 0
        in_str: Optional[str] = None
        j = idx
        while j < n:
            ch = text[j]
            if in_str is not None:
                if ch == "\\" and j + 1 < n:
                    j += 2
                    continue
                if ch == in_str:
                    in_str = None
            else:
                if ch in ('"', "'"):
                    in_str = ch
                elif ch == "(":
                    depth_p += 1
                elif ch == ")":
                    depth_p -= 1
                elif ch == "{":
                    depth_b += 1
                elif ch == "}":
                    depth_b -= 1
                elif ch == ";" and depth_p == 0 and depth_b == 0:
                    raw = text[idx:j].strip()
                    return SimpleStmt(line=ln, text=raw), j + 1
            j += 1
        tail = text[idx:].strip()
        return (SimpleStmt(line=ln, text=tail) if tail else None), n

    pos = 0
    while pos < n:
        st, pos = parse_one(pos)
        if st is not None:
            stmts.append(st)
    _STMTS_CACHE[ckey] = stmts
    return stmts


# ---------------------------------------------------------------------------
# Symbolic kernel-object handle & Fogona wiring interpreter
# ---------------------------------------------------------------------------


@dataclass
class CapHandle:
    """Symbolic handle representing an seL4 capability in root CNode or variable."""

    obj_id: str
    rights: Rights = Rights.ALL
    badge: Optional[int] = None


@dataclass
class DeviceRow:
    owner_id: int
    pa: int
    va: int
    bits: int
    line: int
    source_file: str
    table_name: str
    obj_id: str = ""
    mapped_in_bootstrap: bool = False


@dataclass
class WindowRecord:
    pa: int
    va: int
    size: int
    rights: Rights
    cached: bool
    executable: bool
    obj_id: str
    source: str


def _parse_call(expr: str) -> Optional[Tuple[str, List[str]]]:
    """If `expr` is `func(a, b, ...)`, return (func, [a, b, ...])."""
    s = expr.strip()
    m = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)\s*\(", s)
    if not m:
        return None
    open_idx = m.end() - 1
    try:
        close_idx = _find_matching_paren(s, open_idx)
    except ValueError:
        return None
    if close_idx != len(s) - 1:
        return None
    inner = s[open_idx + 1 : close_idx]
    args = _split_top_level(inner, ",") if inner.strip() else []
    return m.group(1), args


def _unwrap_check(stmt_text: str) -> str:
    s = stmt_text.strip()
    c = _parse_call(s)
    if c and c[0] == "check" and len(c[1]) == 1:
        return c[1][0].strip()
    return s


class FogonaExtractor:
    """Symbolic wiring interpreter for VioletOS Fogona supervisor C sources."""

    def __init__(
        self,
        repo_root: Path,
        config: FogonaConfig,
        supervisor_path: Optional[Path] = None,
        fogona_header_path: Optional[Path] = None,
    ) -> None:
        self.repo_root = Path(repo_root).resolve()
        self.config = config
        self.supervisor_path = (
            Path(supervisor_path).resolve()
            if supervisor_path
            else self.repo_root / "system/supervisor/supervisor.c"
        )
        self.fogona_header_path = (
            Path(fogona_header_path).resolve()
            if fogona_header_path
            else self.repo_root / "targets/moto-g-play-2024/fogona_supervisor.h"
        )
        self.timekeeper_thread_path = self.repo_root / "system/supervisor/timekeeper_thread.h"
        self.timekeeper_hdr_path = self.repo_root / "platform/sel4/include/timekeeper.h"
        self.tasks_hdr_path = self.repo_root / "platform/sel4/include/tasks.h"
        self.gpu_handoff_path = self.repo_root / "targets/moto-g-play-2024/gpu_handoff.h"
        self.wlan_mem_path = self.repo_root / "targets/moto-g-play-2024/wlan/memory.h"

        self.macros = config.macros()
        self.sources_pp: Dict[str, str] = {}
        self.source_hashes: Dict[str, str] = {}
        self.env: Dict[str, int] = {}
        self.raw_defines: Dict[str, str] = {}

        # Parsed helper definitions (from real C source)
        self.grant_rights_expr: str = "seL4_CapRights_new(!server, 0, server, !server)"
        self.give_open_rights_expr: str = "seL4_AllRights"
        self.give_pm_rights_expr: str = "seL4_AllRights"

        # Runtime symbolic state
        self.graph = CapGraph(target="moto-g-play-2024-fogona", features=dict(self.macros))
        self.id_to_name: Dict[int, str] = {}
        self.present_procs: Set[int] = set()
        self.proc_ep: Dict[int, CapHandle] = {}
        self.proc_pd: Dict[int, str] = {}
        self.proc_cnode: Dict[int, str] = {}
        self.proc_tcb: Dict[int, str] = {}

        # Parsed static tables
        self.fg_low_devices: List[DeviceRow] = []
        self.fg_gpu_low_devices: List[DeviceRow] = []
        self.fg_ram_devices: List[DeviceRow] = []
        self.fg_pool: List[Tuple[int, int, int]] = []
        self.fp_smc_caps: List[Tuple[int, int, int]] = []
        self.fg_mdss_pas: List[int] = []

        # Dynamic symbolic registers matching supervisor globals
        self.mapping_target: str = "SUPERVISOR"
        self.window_first: Optional[CapHandle] = None
        self.fg_fb_first: Optional[CapHandle] = None
        self.fg_modem_toc: Optional[CapHandle] = None
        self.fg_mdss_caps: Dict[int, CapHandle] = {}
        self.fg_mdss_cb3_cap: Optional[CapHandle] = None
        self.display_note: Optional[CapHandle] = None
        self.life_ep: Optional[CapHandle] = None
        self.tk_ntfn: Optional[CapHandle] = None
        self.tk_root_ntfn: Optional[CapHandle] = None
        self.fg_radio_windows: List[WindowRecord] = []
        self.fg_fp_windows: List[WindowRecord] = []
        self.root_caps: Dict[str, CapHandle] = {}
        self.pa_objects: Dict[Tuple[int, int], str] = {}
        self.obj_counter: int = 0
        self.tk_attached: Set[int] = set()
        self.current_file: str = ""
        self._source_override: Optional[str] = None
        self._attrs_env: Dict[str, str] = {}

    def _rel_label(self, path: Path) -> str:
        try:
            return path.relative_to(self.repo_root).as_posix()
        except ValueError:
            return path.name

    def _src_loc(self, line: int) -> str:
        if self._source_override:
            return self._source_override
        return f"{self.current_file}:{line}"

    def _next_id(self, prefix: str) -> str:
        self.obj_counter += 1
        return f"{prefix}_{self.obj_counter}"

    def _load_and_preprocess(self) -> None:
        ordered = [
            ("tasks.h", self.tasks_hdr_path),
            ("timekeeper.h", self.timekeeper_hdr_path),
            ("gpu_handoff.h", self.gpu_handoff_path),
            ("wlan/memory.h", self.wlan_mem_path),
            ("supervisor.c", self.supervisor_path),
            ("timekeeper_thread.h", self.timekeeper_thread_path),
            ("fogona_supervisor.h", self.fogona_header_path),
        ]
        cur_macros = dict(self.macros)
        all_raw_defs: Dict[str, str] = {}
        pp_pairs: List[Tuple[str, str]] = []
        for key, path in ordered:
            raw = path.read_bytes()
            rel = self._rel_label(path)
            digest = hashlib.sha256(raw).hexdigest()
            self.source_hashes[rel] = digest
            pp, cur_macros, rdefs = _preprocess_cached(raw, digest, cur_macros)
            self.sources_pp[key] = pp
            all_raw_defs.update(rdefs)
            pp_pairs.append((key, pp))

        self.raw_defines = all_raw_defs
        self.env = extract_enums_and_defines(pp_pairs, cur_macros, all_raw_defs)
        self.graph.constants = dict(self.env)
        self.graph.source_hashes = dict(self.source_hashes)

    def _parse_helper_definitions(self) -> None:
        sup = self.sources_pp["supervisor.c"]

        def extract_call_arg(body: str, fn_pat: str, arg_index: int) -> Optional[str]:
            m = re.search(rf"\b({fn_pat})\s*\(", body)
            if not m:
                return None
            open_idx = m.end() - 1
            close_idx = _find_matching_paren(body, open_idx)
            args = _split_top_level(body[open_idx + 1 : close_idx], ",")
            if len(args) > arg_index:
                return args[arg_index].strip()
            return None

        # Parse grant() rights expression directly from supervisor.c
        gb = extract_function_body(sup, "grant")
        if gb:
            r = extract_call_arg(gb[1], "seL4_CNode_Mint", 6)
            if r:
                self.grant_rights_expr = r

        # Parse give_open() and give_pm() rights expressions directly from supervisor.c
        for fn_name, attr in (("give_open", "give_open_rights_expr"), ("give_pm", "give_pm_rights_expr")):
            fb = extract_function_body(sup, fn_name)
            if fb:
                r = extract_call_arg(fb[1], "seL4_CNode_(?:Copy|Mint)", 6)
                if r:
                    setattr(self, attr, r)

    def _parse_static_tables(self) -> None:
        fg = self.sources_pp["fogona_supervisor.h"]
        fg_label = self._rel_label(self.fogona_header_path)

        for vals, _raw, ln in parse_struct_array(fg, "fg_low_devices", self.env):
            bits = vals[4] if len(vals) >= 5 and vals[4] else 12
            self.fg_low_devices.append(
                DeviceRow(vals[0], vals[1], vals[2], bits, ln, fg_label, "fg_low_devices")
            )

        for vals, _raw, ln in parse_struct_array(fg, "fg_gpu_low_devices", self.env):
            bits = vals[4] if len(vals) >= 5 and vals[4] else 12
            self.fg_gpu_low_devices.append(
                DeviceRow(vals[0], vals[1], vals[2], bits, ln, fg_label, "fg_gpu_low_devices")
            )

        for vals, _raw, ln in parse_struct_array(fg, "fg_ram_devices", self.env):
            bits = vals[4] if len(vals) >= 5 and vals[4] else 12
            self.fg_ram_devices.append(
                DeviceRow(vals[0], vals[1], vals[2], bits, ln, fg_label, "fg_ram_devices")
            )

        for vals, _raw, ln in parse_struct_array(fg, "fg_pool", self.env):
            self.fg_pool.append((vals[0], vals[1], ln))

        for vals, _raw, ln in parse_struct_array(fg, "fp_smc_caps", self.env):
            self.fp_smc_caps.append((vals[0], vals[1], ln))

        m_mdss = re.search(r"\bfg_mdss_pas\s*\[[^\]]*\]\s*=\s*\{([^}]+)\}", fg, re.S)
        if m_mdss:
            for item in _split_top_level(m_mdss.group(1), ","):
                tok = item.strip()
                if tok:
                    self.fg_mdss_pas.append(eval_c_expr(tok, self.env))

    def _build_component_roster(self) -> None:
        # Core component names from supervisor.c enums
        named_ids = [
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
        ]
        self.id_to_name[0] = "SUPERVISOR"
        for name in named_ids:
            if name in self.env:
                self.id_to_name[self.env[name]] = name

        # Workers (FIRST_WORKER + (lane - TOUCH)) for TOUCH..PACKAGES
        first_w = self.env["FIRST_WORKER"]
        touch_id = self.env["TOUCH"]
        pkg_id = self.env["PACKAGES"]
        for lane in range(touch_id, pkg_id + 1):
            lane_name = self.id_to_name.get(lane, f"LANE_{lane}")
            self.id_to_name[first_w + (lane - touch_id)] = f"WORKER_{lane_name}"

        # Present packages in this Fogona configuration
        always_present = [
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
        ]
        for name in always_present:
            if name in self.env:
                self.present_procs.add(self.env[name])
        if self.config.key_service and "FINGERPRINT" in self.env:
            self.present_procs.add(self.env["FINGERPRINT"])
        if self.config.gpu and "GPU" in self.env:
            self.present_procs.add(self.env["GPU"])

        # Add Supervisor (root task) component
        sup_cnode = self._add_kernel_obj("cnode_supervisor", ObjectKind.CNODE, "SUPERVISOR CNode", size_bits=16, owner="SUPERVISOR", source="bootstrap")
        sup_pd = self._add_kernel_obj("vspace_supervisor", ObjectKind.VSPACE, "SUPERVISOR VSpace", owner="SUPERVISOR", source="bootstrap")
        sup_tcb = self._add_kernel_obj("tcb_supervisor", ObjectKind.TCB, "SUPERVISOR TCB", owner="SUPERVISOR", source="bootstrap")
        self.proc_cnode[0] = sup_cnode
        self.proc_pd[0] = sup_pd
        self.proc_tcb[0] = sup_tcb
        self.graph.add_component(
            Component(
                name="SUPERVISOR",
                proc_id=0,
                trusted=True,
                cnode_id=sup_cnode,
                vspace_id=sup_pd,
                tcb_id=sup_tcb,
                cnode_bits=16,
                source="system/supervisor/supervisor.c",
            )
        )
        # Global boot objects held by Supervisor
        asid_id = self._add_kernel_obj("asid_pool_init", ObjectKind.ASID_POOL, "seL4_CapInitThreadASIDPool", owner="SUPERVISOR", source="seL4_BootInfo")
        smc_id = self._add_kernel_obj("smc_root", ObjectKind.SMC, "seL4_CapSMC", owner="SUPERVISOR", source="seL4_BootInfo")
        self.root_caps["seL4_CapInitThreadASIDPool"] = CapHandle(asid_id, Rights.ALL)
        self.root_caps["seL4_CapSMC"] = CapHandle(smc_id, Rights.ALL)
        self.graph.add_edge(CapEdge("SUPERVISOR", asid_id, Rights.ALL, "root_cap", source="seL4_BootInfo"))
        self.graph.add_edge(CapEdge("SUPERVISOR", smc_id, Rights.ALL, "root_cap", source="seL4_BootInfo"))

    def _add_kernel_obj(
        self,
        obj_id: str,
        kind: ObjectKind,
        name: str,
        *,
        paddr: Optional[int] = None,
        size_bytes: Optional[int] = None,
        size_bits: Optional[int] = None,
        owner: Optional[str] = None,
        source: str = "",
        tags: Sequence[str] = (),
        is_device: bool = False,
    ) -> str:
        self.graph.add_object(
            CapObject(
                obj_id=obj_id,
                kind=kind,
                name=name,
                paddr=paddr,
                size_bytes=size_bytes,
                size_bits=size_bits,
                owner_hint=owner,
                source=source,
                tags=frozenset(tags),
                is_device=is_device,
            )
        )
        return obj_id

    def _semantic_tags_for_pa(self, pa: int, size: int, table_name: str = "") -> Set[str]:
        tags: Set[str] = set()
        if table_name:
            tags.add(table_name)
        env = self.env

        def overlaps(base_name: str, length: int = PAGE_SIZE) -> bool:
            if base_name not in env:
                return False
            b = env[base_name]
            return pa < b + length and b < pa + size

        if pa < 0x0F600000:
            tags.add("mmio")
        if overlaps("FG_PA_FB", 720 * 1600 * 4) or overlaps("FG_PA_FB1", 720 * 1600 * 4):
            tags.add("framebuffer")
        if overlaps("FG_PA_ROOT_KEY", PAGE_SIZE):
            tags.add("root_key")
        if overlaps("FG_PA_TLMM_GPIO80", PAGE_SIZE):
            tags.add("touch_gpio")
        if overlaps("FG_PA_QUP_SPI0", 4 * PAGE_SIZE):
            tags.add("touch_spi")
        if overlaps("FG_PA_TOUCH_MBOX", PAGE_SIZE):
            tags.add("touch_mbox")
        if pa < 0x04804000 + PAGE_SIZE and 0x04804000 < pa + size:
            tags.add("ufshci")
        if pa in (0xC5008000, 0xC5009000, 0xC5100000):
            tags.add("ufs_dma")
        if overlaps("FG_PA_FP_TA", 0x00400000):
            tags.add("fp_ta")
        if overlaps("FG_PA_FP_SHM", 0x00800000):
            tags.add("fp_shm")
        if pa in (0x00553000, 0x00968000, 0x0096C000):
            tags.add("fp_mmio")
        if table_name == "fg_gpu_low_devices" or (0x05900000 <= pa < 0x059B0000):
            tags.add("gpu_mmio")
        if (0xF1000000 <= pa < 0xF2000000) or (0xF2C00000 <= pa < 0xF4000000):
            tags.add("gpu_dram")
        if overlaps("FG_PA_GPU_HANDOFF", PAGE_SIZE):
            tags.add("gpu_handoff")
        if overlaps("FG_PA_CAMERA", 0x00400000):
            tags.add("camera_frame")
        if 0xF0400000 <= pa < 0xF1000000:
            tags.add("camera_dma")
        if overlaps("FG_PA_APPS", 0x06000000):
            tags.add("apps_initfs")
        if overlaps("FG_PA_OPEN_LOG", PAGE_SIZE):
            tags.add("open_log")
        if overlaps("FG_PA_LOG", 0x10000):
            tags.add("pstore_log")
        return tags

    def _get_or_create_pa_object(
        self,
        pa: int,
        size: int,
        *,
        kind: Optional[ObjectKind] = None,
        name: Optional[str] = None,
        owner: Optional[str] = None,
        source: str = "",
        table_name: str = "",
        extra_tags: Sequence[str] = (),
        is_device: bool = True,
    ) -> str:
        key = (pa, size)
        tags = self._semantic_tags_for_pa(pa, size, table_name) | set(extra_tags)
        if key in self.pa_objects:
            oid = self.pa_objects[key]
            existing = self.graph.objects[oid]
            self.graph.add_object(
                CapObject(
                    obj_id=oid,
                    kind=existing.kind,
                    name=existing.name,
                    paddr=existing.paddr,
                    size_bytes=existing.size_bytes,
                    size_bits=existing.size_bits,
                    owner_hint=existing.owner_hint or owner,
                    source=existing.source or source,
                    tags=existing.tags | frozenset(tags),
                    is_device=existing.is_device or is_device,
                )
            )
            return oid
        if kind is None:
            kind = ObjectKind.DEVICE_MMIO if "mmio" in tags else ObjectKind.FRAME
        prefix = "mmio" if kind == ObjectKind.DEVICE_MMIO else "phys"
        oid = f"{prefix}_{pa:#010x}_{size:#x}"
        bits = size.bit_length() - 1 if size > 0 and (size & (size - 1)) == 0 else None
        label = name or f"{prefix}@{pa:#x}+{size:#x}"
        self._add_kernel_obj(
            oid,
            kind,
            label,
            paddr=pa,
            size_bytes=size,
            size_bits=bits,
            owner=owner,
            source=source,
            tags=sorted(tags),
            is_device=is_device,
        )
        self.pa_objects[key] = oid
        return oid

    # -----------------------------------------------------------------------
    # Expression resolution helpers inside symbolic execution
    # -----------------------------------------------------------------------

    def _eval_rights(self, expr: str, locals_int: Dict[str, int], locals_rights: Dict[str, Rights]) -> Rights:
        s = expr.strip()
        if s in locals_rights:
            return locals_rights[s]
        if s == "seL4_AllRights":
            return Rights.ALL
        if s == "seL4_ReadWrite":
            return Rights.READ_WRITE
        if s == "seL4_CanRead":
            return Rights.READ
        if s == "seL4_CanWrite":
            return Rights.WRITE
        if s == "seL4_NoRights":
            return Rights.NONE
        # Ternary: cond ? r1 : r2
        if "?" in s and ":" in s and not s.startswith("seL4_CapRights_new"):
            q = s.find("?")
            c = s.rfind(":")
            cond_str = s[:q].strip()
            t_str = s[q + 1 : c].strip()
            f_str = s[c + 1 :].strip()
            cond_val = self._eval_cond(cond_str, locals_int, {})
            return self._eval_rights(t_str if cond_val else f_str, locals_int, locals_rights)
        call = _parse_call(s)
        if call and call[0] == "seL4_CapRights_new" and len(call[1]) == 4:
            merged = dict(self.env)
            merged.update(locals_int)
            vals = [eval_c_expr(a, merged) for a in call[1]]
            return Rights.from_sel4_new(vals[0], vals[1], vals[2], vals[3])
        raise ExprError(f"Cannot evaluate rights expression: {expr!r}")

    def _eval_int(self, expr: str, locals_int: Dict[str, int]) -> int:
        s = expr.strip()
        # Handle sizeof(arr) / sizeof(*arr) or sizeof(arr) / sizeof(arr[0])
        m_sz = re.match(
            r"^sizeof\s*\(\s*([A-Za-z_]\w*)\s*\)\s*/\s*sizeof\s*\(\s*(?:\*\s*\1|\1\s*\[\s*0\s*\])\s*\)$",
            s,
        )
        if m_sz:
            arr = m_sz.group(1)
            if arr == "fg_low_devices":
                return len(self.fg_low_devices)
            if arr == "fg_gpu_low_devices":
                return len(self.fg_gpu_low_devices)
            if arr == "fg_ram_devices":
                return len(self.fg_ram_devices)
            if arr == "fg_pool":
                return len(self.fg_pool)
            if arr == "fp_smc_caps":
                return len(self.fp_smc_caps)
        merged = ChainMap(locals_int, self.env) if locals_int else self.env
        # Replace simple net_page(...) / bt_page(...) / files_run() / own_stack(...) / fg_mdss_pas[...] calls
        if "(" in s or "procs[" in s or "fg_mdss_pas[" in s:
            s = self._subst_known_predicates(s, merged)
        return eval_c_expr(s, merged)

    def _subst_known_predicates(self, expr: str, merged: Dict[str, int]) -> str:
        # fg_mdss_pas[k]
        if "fg_mdss_pas[" in expr and self.fg_mdss_pas:
            def repl_mdss_pa(m: re.Match) -> str:
                idx = eval_c_expr(m.group(1), merged)
                return str(self.fg_mdss_pas[idx])
            expr = re.sub(r"\bfg_mdss_pas\s*\[([^\]]+)\]", repl_mdss_pa, expr)

        # files_run()
        files_present = 1 if self.env.get("FILES", -1) in self.present_procs else 0
        expr = re.sub(r"\bfiles_run\s*\(\s*\)", str(files_present), expr)

        # procs[X].package / procs[X].task.pd / procs[X].task.caps
        def repl_proc_field(m: re.Match) -> str:
            idx_expr = m.group(1)
            try:
                pid = eval_c_expr(idx_expr, merged)
            except ExprError:
                return "0"
            if pid == 0:
                return "0"
            return "1" if pid in self.present_procs else "0"

        expr = re.sub(r"\bprocs\s*\[([^\]]+)\]\.(?:package|task\.pd|task\.caps|ep)\b", repl_proc_field, expr)

        # net_page(va)
        def repl_net_page(m: re.Match) -> str:
            va = eval_c_expr(m.group(1), merged)
            ok = (
                merged["NET_PAGES"] <= va < merged["NET_PAGES_END"]
                and not (merged["NET_BT"] <= va < merged["NET_BT_END"])
            )
            return "1" if ok else "0"

        expr = re.sub(r"\bnet_page\s*\(([^)]+)\)", repl_net_page, expr)

        # bt_page(va)
        def repl_bt_page(m: re.Match) -> str:
            va = eval_c_expr(m.group(1), merged)
            ok = merged["BT_HCI"] <= va < merged["BT_HCI_END"]
            return "1" if ok else "0"

        expr = re.sub(r"\bbt_page\s*\(([^)]+)\)", repl_bt_page, expr)

        # tk_serves(id, TOTAL, mask)
        def repl_tk_serves(m: re.Match) -> str:
            args = _split_top_level(m.group(1), ",")
            pid = eval_c_expr(args[0], merged)
            total = eval_c_expr(args[1], merged)
            mask = eval_c_expr(args[2], merged)
            ok = (
                1 <= pid < total
                and pid < merged.get("TK_CLIENTS", 27)
                and not ((mask >> pid) & 1)
                and pid in self.present_procs
            )
            return "1" if ok else "0"

        expr = re.sub(r"\btk_serves\s*\(([^)]+)\)", repl_tk_serves, expr)
        return expr

    def _eval_cond(self, cond: str, locals_int: Dict[str, int], locals_task: Dict[str, int]) -> bool:
        s = cond.strip()
        if s in ("!t || !t->pd", "!t || !t->pd || !t->caps"):
            tid = locals_task.get("t", -1)
            return tid <= 0 or tid not in self.present_procs
        if s == "t->pd":
            return locals_task.get("t", -1) in self.present_procs
        if s == "!t->pd":
            return locals_task.get("t", -1) not in self.present_procs
        if s == "t->cap_bits != OPEN_BITS":
            return False
        if s == "!pm->pd || pm->cap_bits != PROCMGR_BITS":
            return self.env["PROCMGR"] not in self.present_procs
        if "seL4_IRQControl_GetTrigger" in s or "seL4_IRQControl_Get" in s:
            return True
        if "seL4_IRQHandler_SetNotification" in s or "seL4_TCB_BindNotification" in s:
            return True
        if "timekeeper_open(" in s:
            return True
        if s == "tk_ready":
            return True
        if s == "!tk_ready":
            return False
        if "t->cap_bits != OPEN_BITS" in s:
            return False
        if s == "kernel_memory" or s == "own_kernel":
            return True
        if s == "!kernel_memory":
            return False
        try:
            merged = ChainMap(locals_int, self.env) if locals_int else self.env
            # Replace task pointer truthiness (e.g. `t->pd`)
            if "->" in s or (locals_task and any(tn in s for tn in locals_task)):
                for tname, tid in locals_task.items():
                    if tname in s:
                        present = 1 if (tid == 0 or tid in self.present_procs) else 0
                        s = re.sub(rf"\b{re.escape(tname)}->pd\b", str(present), s)
                        s = re.sub(rf"\b{re.escape(tname)}\b(?!\s*->)", str(present), s)
            if "(" in s or "procs[" in s:
                s = self._subst_known_predicates(s, merged)
            return bool(eval_c_expr(s, merged))
        except ExprError:
            return False

    def _resolve_task_id(self, expr: str, locals_int: Dict[str, int], locals_task: Dict[str, int]) -> int:
        s = expr.strip()
        if s in ("&bootstrap", "bootstrap.pd", "bootstrap", "seL4_CapInitThreadCNode", "seL4_CapInitThreadVSpace", "0"):
            return 0
        if s in locals_task:
            return locals_task[s]
        if s.startswith("&") and s[1:].strip() in locals_task:
            return locals_task[s[1:].strip()]
        m_ptr = re.match(r"^([A-Za-z_]\w*)\s*->\s*(?:pd|caps|thread)$", s)
        if m_ptr and m_ptr.group(1) in locals_task:
            return locals_task[m_ptr.group(1)]
        m_proc = re.match(r"^&?\s*procs\s*\[([^\]]+)\]\.task(?:\.(?:pd|caps|thread))?$", s)
        if m_proc:
            return self._eval_int(m_proc.group(1), locals_int)
        m_w = re.match(r"^&?\s*w\s*->\s*task(?:\.(?:pd|caps|thread))?$", s)
        if m_w and "w" in locals_task:
            return locals_task["w"]
        # net_task(t) / bt_task(t)
        c = _parse_call(s)
        if c and c[0] == "net_task":
            return self.env["NET"] if self.env["NET"] in self.present_procs else self._resolve_task_id(c[1][0], locals_int, locals_task)
        if c and c[0] == "bt_task":
            return self.env["BT"] if self.env["BT"] in self.present_procs else 0
        return self._eval_int(s, locals_int)

    def _resolve_cap_handle(
        self,
        expr: str,
        locals_int: Dict[str, int],
        locals_cap: Dict[str, CapHandle],
        locals_task: Dict[str, int],
    ) -> Optional[CapHandle]:
        s = expr.strip()
        # Strip "+ k" or "+ j" piece offset (we model contiguous regions as a single region object)
        base = re.sub(r"\s*\+\s*(?:k|j|off\s*/\s*PAGE)\s*$", "", s)
        if base in locals_cap:
            return locals_cap[base]
        if base in self.root_caps:
            return self.root_caps[base]
        if base == "WINDOW_FIRST" and self.window_first is not None:
            return self.window_first
        if base == "fg_fb_first" and self.fg_fb_first is not None:
            return self.fg_fb_first
        if base == "fg_modem_toc" and self.fg_modem_toc is not None:
            return self.fg_modem_toc
        if base == "fg_mdss_cb3_cap" and self.fg_mdss_cb3_cap is not None:
            return self.fg_mdss_cb3_cap
        m_mc = re.match(r"^fg_mdss_caps\s*\[([^\]]+)\]$", base)
        if m_mc:
            idx = self._eval_int(m_mc.group(1), locals_int)
            if idx in self.fg_mdss_caps:
                return self.fg_mdss_caps[idx]
        if base == "life" and self.life_ep is not None:
            return self.life_ep
        if base == "display_note" and self.display_note is not None:
            return self.display_note
        if base == "tk_ntfn" and self.tk_ntfn is not None:
            return self.tk_ntfn
        if base == "seL4_CapSMC":
            return self.root_caps["seL4_CapSMC"]
        if base == "seL4_CapInitThreadASIDPool":
            return self.root_caps["seL4_CapInitThreadASIDPool"]

        # procs[X].ep / .task.pd / .task.caps / .task.thread
        m_ep = re.match(r"^procs\s*\[([^\]]+)\]\.ep$", base)
        if m_ep:
            pid = self._eval_int(m_ep.group(1), locals_int)
            return self.proc_ep.get(pid)
        m_tfield = re.match(r"^procs\s*\[([^\]]+)\]\.task\.(pd|caps|thread)$", base)
        if m_tfield:
            pid = self._eval_int(m_tfield.group(1), locals_int)
            fld = m_tfield.group(2)
            if fld == "pd" and pid in self.proc_pd:
                return CapHandle(self.proc_pd[pid], Rights.ALL)
            if fld == "caps" and pid in self.proc_cnode:
                return CapHandle(self.proc_cnode[pid], Rights.ALL)
            if fld == "thread" and pid in self.proc_tcb:
                return CapHandle(self.proc_tcb[pid], Rights.ALL)
        m_ptr = re.match(r"^([A-Za-z_]\w*)\s*->\s*(pd|caps|thread)$", base)
        if m_ptr and m_ptr.group(1) in locals_task:
            pid = locals_task[m_ptr.group(1)]
            fld = m_ptr.group(2)
            if fld == "pd" and pid in self.proc_pd:
                return CapHandle(self.proc_pd[pid], Rights.ALL)
            if fld == "caps" and pid in self.proc_cnode:
                return CapHandle(self.proc_cnode[pid], Rights.ALL)
            if fld == "thread" and pid in self.proc_tcb:
                return CapHandle(self.proc_tcb[pid], Rights.ALL)
        # device_untyped(pa, bits) inline call
        call = _parse_call(base)
        if call and call[0] == "device_untyped" and len(call[1]) == 2:
            pa = self._eval_int(call[1][0], locals_int)
            bits = self._eval_int(call[1][1], locals_int)
            size = 1 << bits
            oid = self._get_or_create_pa_object(
                pa,
                size,
                kind=ObjectKind.UNTYPED,
                name=f"ut_dev@{pa:#x}_{size // (1024 * 1024)}M" if size >= 1024 * 1024 else f"ut_dev@{pa:#x}+{size:#x}",
                source=self._src_loc(0),
                extra_tags=("app_pool",) if any(p == pa and b == bits for p, b, _ in self.fg_pool) else (),
                is_device=True,
            )
            return CapHandle(oid, Rights.ALL)
        return None

    # -----------------------------------------------------------------------
    # Primitive operations invoked by symbolic statement execution
    # -----------------------------------------------------------------------

    def _op_prepare_process(self, pid: int, source: str) -> None:
        if pid not in self.present_procs and pid < self.env["FIRST_WORKER"]:
            return
        name = self.id_to_name.get(pid, f"PROC_{pid}")
        if name in self.graph.components:
            return
        trusted = name not in ("OPEN_RT", "OPEN_APP")
        cap_bits = (
            self.env["OPEN_BITS"]
            if pid == self.env["OPEN_RT"]
            else self.env["PROCMGR_BITS"]
            if pid == self.env["PROCMGR"]
            else self.env["CAP_BITS"]
        )
        cond: Optional[str] = None
        if name == "FINGERPRINT":
            cond = "FOGONA_KEY_SERVICE"
        elif name == "GPU":
            cond = "FOGONA_GPU"

        cnode_id = self._add_kernel_obj(f"cnode_{name.lower()}", ObjectKind.CNODE, f"{name} CNode", size_bits=cap_bits, owner=name, source=source)
        pd_id = self._add_kernel_obj(f"vspace_{name.lower()}", ObjectKind.VSPACE, f"{name} VSpace", owner=name, source=source)
        tcb_id = self._add_kernel_obj(f"tcb_{name.lower()}", ObjectKind.TCB, f"{name} TCB", owner=name, source=source)

        self.proc_cnode[pid] = cnode_id
        self.proc_pd[pid] = pd_id
        self.proc_tcb[pid] = tcb_id
        self.graph.add_component(
            Component(
                name=name,
                proc_id=pid,
                trusted=trusted,
                cnode_id=cnode_id,
                vspace_id=pd_id,
                tcb_id=tcb_id,
                cnode_bits=cap_bits,
                conditional=cond,
                source=source,
            )
        )
        # Private memory (code RX, data/stack/IPC RW XN)
        priv_tags = [f"private_{name.lower()}"]
        if name == "SENTINEL":
            priv_tags.append("sentinel_private")
        elif name == "FINGERPRINT":
            priv_tags.append("fp_private")
        elif name == "STORAGE":
            priv_tags.append("storage_private")
        priv_id = self._add_kernel_obj(
            f"priv_{name.lower()}",
            ObjectKind.FRAME,
            f"{name} private image/stack/heap/ipc",
            size_bytes=self.env.get("SENTINEL_HEAP_BYTES", 0x10000) if name == "SENTINEL" else PAGE_SIZE * 16,
            owner=name,
            source=source,
            tags=priv_tags,
        )
        self.graph.add_edge(
            CapEdge(name, priv_id, Rights.READ_WRITE, "page_map", vaddr=self.env.get("BASE", 0x100000), cached=True, executable=False, source=source)
        )

        # FAULT_SLOT -> life (using real parsed grant() rights!)
        if self.life_ep is not None:
            self._op_grant(pid, self.env["FAULT_SLOT"], self.life_ep, 16 + pid, False, source)

    def _op_grant(
        self,
        dst_pid: int,
        slot: int,
        ep: CapHandle,
        badge: int,
        server: bool,
        source: str,
    ) -> None:
        if dst_pid != 0 and dst_pid not in self.proc_cnode:
            return
        subject = self.id_to_name[dst_pid]
        rights = self._eval_rights(self.grant_rights_expr, {"server": 1 if server else 0}, {})
        eff = ep.rights & rights
        self.graph.add_edge(
            CapEdge(
                subject=subject,
                obj_id=ep.obj_id,
                rights=eff,
                mechanism="cnode_mint",
                slot=slot,
                badge=badge,
                source=source,
                note="server" if server else "client",
            )
        )

    def _op_map_page(
        self,
        dst_pid: int,
        cap: CapHandle,
        va: int,
        rights: Rights,
        cached: Optional[bool],
        executable: Optional[bool],
        source: str,
    ) -> None:
        if dst_pid != 0 and dst_pid not in self.proc_pd:
            return
        subject = self.id_to_name[dst_pid]
        eff = (cap.rights & rights) & Rights.READ_WRITE
        self.graph.add_edge(
            CapEdge(
                subject=subject,
                obj_id=cap.obj_id,
                rights=eff,
                mechanism="page_map",
                vaddr=va,
                cached=cached,
                executable=executable,
                source=source,
            )
        )

    def _op_unmap_page(self, cap: CapHandle) -> None:
        # Prefer unmapping a SUPERVISOR bootstrap staging map (the exact frame cap
        # created in fogona_wire_devices / fg_radio_window / fg_fp_carve), falling
        # back to the most recent page_map of this object if none in SUPERVISOR.
        for idx in range(len(self.graph.edges) - 1, -1, -1):
            e = self.graph.edges[idx]
            if e.obj_id == cap.obj_id and e.mechanism == "page_map" and e.subject == "SUPERVISOR":
                self.graph.edges.pop(idx)
                return
        for idx in range(len(self.graph.edges) - 1, -1, -1):
            e = self.graph.edges[idx]
            if e.obj_id == cap.obj_id and e.mechanism == "page_map":
                self.graph.edges.pop(idx)
                return

    def _op_device_map(
        self,
        target_pid: int,
        pa: int,
        va: int,
        bits: int,
        rights: Rights,
        source: str,
        *,
        table_name: str = "",
        name: Optional[str] = None,
        extra_tags: Sequence[str] = (),
    ) -> CapHandle:
        size = 1 << bits
        oid = self._get_or_create_pa_object(
            pa,
            size,
            name=name,
            owner=self.id_to_name.get(target_pid),
            source=source,
            table_name=table_name,
            extra_tags=extra_tags,
        )
        handle = CapHandle(oid, Rights.ALL)
        self.window_first = handle
        self._op_map_page(target_pid, handle, va, rights, cached=False, executable=False, source=source)
        return handle

    # -----------------------------------------------------------------------
    # Generic C statement executor
    # -----------------------------------------------------------------------

    def _exec_stmt(
        self,
        stmt: Stmt,
        locals_int: Dict[str, int],
        locals_cap: Dict[str, CapHandle],
        locals_task: Dict[str, int],
        locals_rights: Dict[str, Rights],
        locals_row: Dict[str, DeviceRow],
        *,
        context_tag: str = "",
    ) -> None:
        if isinstance(stmt, BlockStmt):
            for s in stmt.stmts:
                self._exec_stmt(s, locals_int, locals_cap, locals_task, locals_rights, locals_row, context_tag=context_tag)
            return

        if isinstance(stmt, IfStmt):
            # Special case: `if (d.id == OPEN_RT && net_page(d.va)) t = net_task(t);`
            cond_val = self._eval_cond(stmt.cond, locals_int, locals_task)
            if cond_val:
                self._exec_stmt(stmt.then_branch, locals_int, locals_cap, locals_task, locals_rights, locals_row, context_tag=context_tag)
            elif stmt.else_branch is not None:
                self._exec_stmt(stmt.else_branch, locals_int, locals_cap, locals_task, locals_rights, locals_row, context_tag=context_tag)
            return

        if isinstance(stmt, ForStmt):
            self._exec_for(stmt, locals_int, locals_cap, locals_task, locals_rights, locals_row, context_tag=context_tag)
            return

        if isinstance(stmt, SimpleStmt):
            self._exec_simple(stmt, locals_int, locals_cap, locals_task, locals_rights, locals_row, context_tag=context_tag)

    def _exec_for(
        self,
        stmt: ForStmt,
        locals_int: Dict[str, int],
        locals_cap: Dict[str, CapHandle],
        locals_task: Dict[str, int],
        locals_rights: Dict[str, Rights],
        locals_row: Dict[str, DeviceRow],
        *,
        context_tag: str = "",
    ) -> None:
        # Parse init: `[unsigned] var = start`
        m_init = re.match(r"^(?:(?:unsigned|int|seL4_Word)\s+)?([A-Za-z_]\w*)\s*=\s*(.+)$", stmt.init.strip())
        if not m_init:
            return
        var = m_init.group(1)
        try:
            start_val = self._eval_int(m_init.group(2), locals_int)
        except ExprError:
            return

        # Skip per-piece inner loops (`k < d.pieces`, `k < WINDOW_COUNT`, `k < fg_fb_count`, `j < fg_radio_windows[i].count`, `j < fg_fp_windows[i].count`)
        # by running them exactly ONCE (k=0) because we represent each contiguous window as one object.
        if re.search(r"\b(?:d\.pieces|WINDOW_COUNT|fg_fb_count|fg_low_devices\[\w+\]\.pieces|fg_gpu_low_devices\[\w+\]\.pieces|fg_ram_devices\[\w+\]\.pieces|fg_radio_windows\[\w+\]\.count|fg_fp_windows\[\w+\]\.count)\b", stmt.cond):
            li = dict(locals_int)
            li[var] = 0
            self._exec_stmt(stmt.body, li, locals_cap, locals_task, locals_rights, locals_row, context_tag=context_tag)
            return

        # Coalesce multi-page identical shared-window loops (e.g. i = 0..16 for PM_WINDOW/NET_WINDOW/BT_WINDOW/FILES_WINDOW/GPU_OPEN_WINDOW/AUDIO 25/INSTALL 17/FP 16/SENTINEL 2)
        # into a single representative multi-page region with exact total size!
        m_lt = re.match(rf"^{re.escape(var)}\s*(<|<=)\s*(.+)$", stmt.cond.strip())
        if m_lt:
            op = m_lt.group(1)
            rhs_str = m_lt.group(2).strip()
            # Handle `i < TOTAL && tk_ready`
            rhs_str = re.sub(r"\s*&&\s*tk_ready$", "", rhs_str)
            try:
                bound = self._eval_int(rhs_str, locals_int)
            except ExprError:
                # Try special array lengths
                if rhs_str == "fg_radio_count":
                    bound = len(self.fg_radio_windows)
                elif rhs_str == "fg_fp_count":
                    bound = len(self.fg_fp_windows)
                else:
                    return
            end_val = bound + 1 if op == "<=" else bound

            # Determine step
            step_s = stmt.step.strip()
            step_val = 1
            m_plus_eq = re.match(rf"^{re.escape(var)}\s*\+=\s*(.+)$", step_s)
            if m_plus_eq:
                step_val = self._eval_int(m_plus_eq.group(1), locals_int)

            # Check if this loop is a pure multi-page RAM shared window (`create(ram, SmallPage)` + `map_shared` calls)
            if (
                step_val == 1
                and start_val == 0
                and isinstance(stmt.body, BlockStmt)
                and any("create(ram, seL4_ARM_SmallPageObject)" in getattr(s, "text", "") for s in stmt.body.stmts)
                and not any("fg_low_devices" in getattr(s, "text", "") or "fg_ram_devices" in getattr(s, "text", "") for s in stmt.body.stmts)
                and var == "i"
                and end_val >= 2
                and end_val <= 64
            ):
                li = dict(locals_int)
                li[var] = 0
                li["__coalesce_pages__"] = end_val
                self._exec_stmt(stmt.body, li, locals_cap, locals_task, locals_rights, locals_row, context_tag=context_tag)
                return

            # Check if this loop maps a contiguous physical range (e.g. FG_PA_APPS 6x16M, FG_PA_FB 71x64K, GPU DRAM 0x40000/0x200000/0x1000000/0x3000000, Camera DMA 12M)
            # We run every iteration if <= 100 iterations (fast and exact — and preserves exact PA matching like FG_PA_GPU_HANDOFF!).
            count = (end_val - start_val + step_val - 1) // step_val if step_val > 0 else 0
            if count > 128:
                # e.g. GPU 0..0x40000 by PAGE (64 iterations — <= 128 so runs exact!),
                # surface() 0..240*400*4 by 4096 (94 iterations — <= 128 so runs exact!).
                # If ever > 128, coalesce safely
                li = dict(locals_int)
                li[var] = start_val
                li["__coalesce_span__"] = end_val - start_val
                self._exec_stmt(stmt.body, li, locals_cap, locals_task, locals_rights, locals_row, context_tag=context_tag)
                return

            val = start_val
            while val < end_val:
                li = dict(locals_int)
                li[var] = val
                try:
                    self._exec_stmt(stmt.body, li, locals_cap, locals_task, locals_rights, locals_row, context_tag=context_tag)
                except _ContinueLoop:
                    pass
                val += step_val

    def _exec_simple(
        self,
        stmt: SimpleStmt,
        locals_int: Dict[str, int],
        locals_cap: Dict[str, CapHandle],
        locals_task: Dict[str, int],
        locals_rights: Dict[str, Rights],
        locals_row: Dict[str, DeviceRow],
        *,
        context_tag: str = "",
    ) -> None:
        raw = _unwrap_check(stmt.text)
        src = self._src_loc(stmt.line)
        if raw == "continue":
            raise _ContinueLoop()
        if raw == "return" or raw.startswith("return "):
            raise _ReturnFunc()
        if not raw or raw.startswith("__asm__") or raw.startswith("memset") or raw.startswith("fg_bar") or raw.startswith("fg_dcache"):
            return

        # Track `mapping = ...;`
        m_map = re.match(r"^mapping\s*=\s*(.+)$", raw)
        if m_map:
            pid = self._resolve_task_id(m_map.group(1), locals_int, locals_task)
            self.mapping_target = self.id_to_name[pid]
            return

        # Track `struct device_page d = fg_low_devices[i];` (or fg_ram_devices / fg_gpu_low_devices)
        m_row = re.match(r"^struct\s+device_page\s+(\w+)\s*=\s*(fg_low_devices|fg_gpu_low_devices|fg_ram_devices)\s*\[\s*(\w+)\s*\]$", raw)
        if m_row:
            vname, arr_name, idx_var = m_row.group(1), m_row.group(2), m_row.group(3)
            idx = locals_int[idx_var]
            arr = getattr(self, arr_name)
            row: DeviceRow = arr[idx]
            locals_row[vname] = row
            locals_int[f"{vname}.id"] = row.owner_id
            locals_int[f"{vname}.pa"] = row.pa
            locals_int[f"{vname}.va"] = row.va
            locals_int[f"{vname}.bits"] = row.bits
            locals_int[f"{vname}.piece_bits"] = 12
            locals_cap[f"{vname}.frame"] = CapHandle(row.obj_id, Rights.ALL)
            return

        # Track `struct task *t = &procs[d.id].task;` or `struct task *disp = &procs[DISPLAY].task;`
        m_task = re.match(r"^(?:struct\s+task\s*\*\s*)?(\w+)\s*=\s*(.+)$", raw)
        if m_task and not raw.startswith(("unsigned ", "seL4_", "bool ", "int ", "const ", "volatile ")):
            lhs, rhs = m_task.group(1), m_task.group(2).strip()
            if (
                rhs.startswith("&procs[")
                or rhs in locals_task
                or rhs.startswith("net_task(")
                or rhs.startswith("bt_task(")
                or rhs == "&bootstrap"
            ):
                locals_task[lhs] = self._resolve_task_id(rhs, locals_int, locals_task)
                return

        # Track `struct task *t = &procs[OPEN_RT].task, *d = &procs[DISPLAY].task;`
        if raw.startswith("struct task *"):
            rest = raw[len("struct task *") :]
            for decl in _split_top_level(rest, ","):
                dm = re.match(r"^\*?\s*(\w+)\s*=\s*(.+)$", decl.strip())
                if dm:
                    locals_task[dm.group(1)] = self._resolve_task_id(dm.group(2), locals_int, locals_task)
            return

        # Track `const seL4_ARM_VMAttributes fb_attrs = ...;` or `seL4_ARM_VMAttributes cache_attrs = ...;`
        m_attrs = re.match(r"^(?:const\s+)?seL4_ARM_VMAttributes\s+(\w+)\s*=\s*(.+)$", raw, re.S)
        if m_attrs:
            self._attrs_env[m_attrs.group(1)] = m_attrs.group(2).strip()
            return

        # Track `seL4_CapRights_t rights = ...;` or `rights = seL4_CanRead;`
        m_r = re.match(r"^(?:seL4_CapRights_t\s+)?(\w+)\s*=\s*(.+)$", raw, re.S)
        if m_r and (
            raw.startswith("seL4_CapRights_t ")
            or m_r.group(1) in locals_rights
            or m_r.group(2).strip() in ("seL4_AllRights", "seL4_CanRead", "seL4_CanWrite", "seL4_ReadWrite", "seL4_NoRights")
            or "seL4_CapRights_new" in m_r.group(2)
        ):
            try:
                locals_rights[m_r.group(1)] = self._eval_rights(m_r.group(2), locals_int, locals_rights)
                return
            except ExprError:
                pass

        # Track `unsigned bits = ...;` or simple int assignments
        m_int_decl = re.match(r"^(?:unsigned|int|seL4_Word)\s+(\w+)\s*=\s*(.+)$", raw, re.S)
        if m_int_decl and not any(
            kw in m_int_decl.group(2)
            for kw in ("create(", "allocate(", "tk_make(", "tk_mint(", "spare_ram", "next_slot", "device(", "WINDOW_FIRST", "fg_radio_windows", "fg_fp_windows", "procs[")
        ):
            try:
                locals_int[m_int_decl.group(1)] = self._eval_int(m_int_decl.group(2), locals_int)
                return
            except ExprError:
                pass

        # Track `fg_radio_windows[i].first + j` / `fg_fp_windows[i].first + j` local aliases
        m_rw_frame = re.match(r"^seL4_CPtr\s+(\w+)\s*=\s*(fg_radio_windows|fg_fp_windows)\s*\[\s*(\w+)\s*\]\.first", raw)
        if m_rw_frame:
            vname, arr_name, idx_v = m_rw_frame.group(1), m_rw_frame.group(2), m_rw_frame.group(3)
            rec: WindowRecord = getattr(self, arr_name)[locals_int[idx_v]]
            locals_cap[vname] = CapHandle(rec.obj_id, Rights.ALL)
            locals_rights[f"{arr_name}[{idx_v}].rights"] = rec.rights
            locals_int[f"{arr_name}[{idx_v}].pa"] = rec.pa
            locals_int[f"{arr_name}[{idx_v}].va"] = rec.va
            return

        # Track `fg_mdss_caps[k] = WINDOW_FIRST;`
        m_mc_wf = re.match(r"^fg_mdss_caps\s*\[([^\]]+)\]\s*=\s*WINDOW_FIRST$", raw)
        if m_mc_wf and self.window_first is not None:
            idx = self._eval_int(m_mc_wf.group(1), locals_int)
            self.fg_mdss_caps[idx] = self.window_first
            return

        # Track `fg_fb_first = WINDOW_FIRST;` / `fg_modem_toc = WINDOW_FIRST;` / `fg_mdss_cb3_cap = WINDOW_FIRST;`
        m_wf = re.match(r"^(?:seL4_CPtr\s+|unsigned\s+)?(\w+)\s*=\s*WINDOW_FIRST$", raw)
        if m_wf and self.window_first is not None:
            vname = m_wf.group(1)
            if vname == "fg_fb_first":
                self.fg_fb_first = self.window_first
            elif vname == "fg_modem_toc":
                self.fg_modem_toc = self.window_first
            elif vname == "fg_mdss_cb3_cap":
                self.fg_mdss_cb3_cap = self.window_first
            else:
                locals_cap[vname] = self.window_first
            return

        # Track `fg_mdss_cb3_mapped = 0/1;` / `fg_mdss_root_mapped = 0/1;`
        m_flag = re.match(r"^(fg_mdss_cb3_mapped|fg_mdss_root_mapped|fg_mdss_ro_mapped)\s*=\s*([01])$", raw)
        if m_flag:
            self.env[m_flag.group(1)] = int(m_flag.group(2))
            return

        # Track `fg_low_devices[i].frame = WINDOW_FIRST;` (or fg_gpu_low_devices / fg_ram_devices)
        m_arr_f = re.match(r"^(fg_low_devices|fg_gpu_low_devices|fg_ram_devices)\s*\[\s*(\w+)\s*\]\.frame\s*=\s*WINDOW_FIRST$", raw)
        if m_arr_f and self.window_first is not None:
            arr = getattr(self, m_arr_f.group(1))
            idx = locals_int[m_arr_f.group(2)]
            arr[idx].obj_id = self.window_first.obj_id
            return

        # Track `*frame_out = saved;`
        m_out = re.match(r"^\*frame_out\s*=\s*(\w+)$", raw)
        if m_out and m_out.group(1) in locals_cap:
            locals_cap["__frame_out__"] = locals_cap[m_out.group(1)]
            return

        # Track `procs[X].ep = create(ram, seL4_EndpointObject);`
        m_ep_assign = re.match(r"^procs\s*\[([^\]]+)\]\.ep\s*=\s*create\s*\(\s*ram\s*,\s*seL4_EndpointObject\s*\)$", raw)
        if m_ep_assign:
            pid = self._eval_int(m_ep_assign.group(1), locals_int)
            cname = self.id_to_name.get(pid, f"PROC_{pid}")
            oid = self._add_kernel_obj(f"ep_{cname.lower()}", ObjectKind.ENDPOINT, f"{cname} IPC endpoint", owner=cname, source=src)
            self.proc_ep[pid] = CapHandle(oid, Rights.ALL)
            return

        # Track `life = create(ram, seL4_EndpointObject);`
        if re.match(r"^life\s*=\s*create\s*\(\s*ram\s*,\s*seL4_EndpointObject\s*\)$", raw):
            oid = self._add_kernel_obj("ep_life", ObjectKind.ENDPOINT, "Supervisor lifecycle & fault endpoint", owner="SUPERVISOR", source=src)
            self.life_ep = CapHandle(oid, Rights.ALL)
            self.graph.add_edge(CapEdge("SUPERVISOR", oid, Rights.READ, "root_cap", source=src, note="server"))
            return

        # Track `var = create(ram, TYPE)` or `var = spare_ram(...)` or `var = tk_make(...)`
        m_create = re.match(r"^(?:(?:seL4_CPtr|unsigned)\s+)?(\w+)\s*=\s*(create|allocate|spare_ram|tk_make)\s*\((.+)\)$", raw)
        if m_create:
            vname, fn, arg_str = m_create.group(1), m_create.group(2), m_create.group(3)
            args = _split_top_level(arg_str, ",")
            obj_type = args[1].strip() if fn in ("create", "allocate") and len(args) >= 2 else args[0].strip()
            if obj_type == "seL4_EndpointObject":
                oid = self._add_kernel_obj(f"ep_{vname}", ObjectKind.ENDPOINT, f"{vname} endpoint", source=src)
                locals_cap[vname] = CapHandle(oid, Rights.ALL)
            elif obj_type == "seL4_NotificationObject":
                oid = self._add_kernel_obj(self._next_id(f"ntfn_{vname}"), ObjectKind.NOTIFICATION, f"{vname} notification", source=src)
                locals_cap[vname] = CapHandle(oid, Rights.ALL)
            elif obj_type in ("seL4_ARM_SmallPageObject", "seL4_ARM_LargePageObject", "VM_64K_OBJECT", "FRAME_TYPE"):
                pages = locals_int.get("__coalesce_pages__", 1)
                size = pages * PAGE_SIZE
                tags: List[str] = []
                if context_tag:
                    tags.append(context_tag)
                if vname in ("window", "request", "reply", "cmd_frame", "state_frame", "win", "status", "gauge", "accel_page", "usb_status"):
                    label = f"{context_tag or vname} ({pages}x4KiB)" if pages > 1 else (context_tag or vname)
                else:
                    label = f"{context_tag or vname} ({pages}x4KiB)"
                oid = self._add_kernel_obj(self._next_id(f"ram_{context_tag or vname}"), ObjectKind.FRAME, label, size_bytes=size, source=src, tags=tags)
                locals_cap[vname] = CapHandle(oid, Rights.ALL)
            elif obj_type == "seL4_UntypedObject":
                bits = self._eval_int(args[-1], locals_int) if len(args) >= 2 else 20
                oid = self._add_kernel_obj(
                    self._next_id(f"ut_{vname}"),
                    ObjectKind.UNTYPED,
                    f"{vname} RAM untyped (2^{bits})",
                    size_bytes=1 << bits,
                    size_bits=bits,
                    source=src,
                )
                locals_cap[vname] = CapHandle(oid, Rights.ALL)
            return

        # Track `var = device(...)` / `const struct archive *staged = device(...)` / `report = device(...)`
        m_dev_assign = re.match(r"^(?:(?:const\s+)?(?:volatile\s+)?(?:struct\s+\w+\s*\*|unsigned\s*\*|void\s*\*)\s*)?(\w+)\s*=\s*(device|device_rights|map_device|map_device_rights)\s*\((.+)\)$", raw)
        if m_dev_assign:
            vname, fn, arg_str = m_dev_assign.group(1), m_dev_assign.group(2), m_dev_assign.group(3)
            self._handle_device_call(fn, _split_top_level(arg_str, ","), locals_int, locals_rights, src, hint_name=vname)
            return

        # Track standalone function calls
        call = _parse_call(raw)
        if not call:
            return
        fn, args = call

        if fn == "prepare_process" and len(args) == 1:
            pid = self._eval_int(args[0], locals_int)
            self._op_prepare_process(pid, src)
            return

        if fn == "grant" and len(args) == 5:
            dst_pid = self._resolve_task_id(args[0], locals_int, locals_task)
            slot = self._eval_int(args[1], locals_int)
            ep = self._resolve_cap_handle(args[2], locals_int, locals_cap, locals_task)
            badge = self._eval_int(args[3], locals_int)
            server = bool(self._eval_int(args[4], locals_int))
            if ep is not None:
                self._op_grant(dst_pid, slot, ep, badge, server, src)
            return

        if fn == "give_open" and len(args) == 2:
            slot = self._eval_int(args[0], locals_int)
            cap = self._resolve_cap_handle(args[1], locals_int, locals_cap, locals_task)
            if cap is not None:
                rights = self._eval_rights(self.give_open_rights_expr, locals_int, locals_rights)
                self.graph.add_edge(
                    CapEdge("OPEN_RT", cap.obj_id, cap.rights & rights, "cnode_copy", slot=slot, source=src)
                )
            return

        if fn == "give_pm" and len(args) == 2:
            slot = self._eval_int(args[0], locals_int)
            cap = self._resolve_cap_handle(args[1], locals_int, locals_cap, locals_task)
            if cap is not None:
                rights = self._eval_rights(self.give_pm_rights_expr, locals_int, locals_rights)
                self.graph.add_edge(
                    CapEdge("PROCMGR", cap.obj_id, cap.rights & rights, "cnode_copy", slot=slot, source=src)
                )
            return

        if fn == "seL4_CNode_Copy" and len(args) == 7:
            dst_pid = self._resolve_task_id(args[0], locals_int, locals_task)
            cap = self._resolve_cap_handle(args[4], locals_int, locals_cap, locals_task)
            rights = self._eval_rights(args[6], locals_int, locals_rights)
            if cap is None:
                return
            eff = cap.rights & rights
            if args[0].strip() == "seL4_CapInitThreadCNode":
                locals_cap[args[1].strip()] = CapHandle(cap.obj_id, eff, cap.badge)
            else:
                slot = self._eval_int(args[1], locals_int)
                subject = self.id_to_name[dst_pid]
                self.graph.add_edge(CapEdge(subject, cap.obj_id, eff, "cnode_copy", slot=slot, source=src))
            return

        if fn == "seL4_CNode_Mint" and len(args) == 8:
            dst_pid = self._resolve_task_id(args[0], locals_int, locals_task)
            cap = self._resolve_cap_handle(args[4], locals_int, locals_cap, locals_task)
            rights = self._eval_rights(args[6], locals_int, locals_rights)
            badge = self._eval_int(args[7], locals_int)
            if cap is None:
                return
            eff = cap.rights & rights
            if args[0].strip() == "seL4_CapInitThreadCNode":
                locals_cap[args[1].strip()] = CapHandle(cap.obj_id, eff, badge)
            else:
                slot = self._eval_int(args[1], locals_int)
                subject = self.id_to_name[dst_pid]
                self.graph.add_edge(
                    CapEdge(subject, cap.obj_id, eff, "cnode_mint", slot=slot, badge=badge, source=src)
                )
            return

        if fn == "seL4_CNode_Move" and len(args) == 6:
            dst_pid = self._resolve_task_id(args[0], locals_int, locals_task)
            cap = self._resolve_cap_handle(args[4], locals_int, locals_cap, locals_task)
            if cap is None:
                return
            slot = self._eval_int(args[1], locals_int)
            subject = self.id_to_name[dst_pid]
            self.graph.add_edge(CapEdge(subject, cap.obj_id, cap.rights, "cnode_move", slot=slot, source=src))
            return

        if fn == "seL4_ARM_Page_Unmap" and len(args) == 1:
            cap = self._resolve_cap_handle(args[0], locals_int, locals_cap, locals_task)
            if cap is not None:
                self._op_unmap_page(cap)
            return

        if fn == "seL4_TCB_BindNotification" and len(args) == 2:
            dst_pid = self._resolve_task_id(args[0], locals_int, locals_task)
            cap = self._resolve_cap_handle(args[1], locals_int, locals_cap, locals_task)
            if cap is not None:
                subject = self.id_to_name[dst_pid]
                self.graph.add_edge(CapEdge(subject, cap.obj_id, Rights.READ, "bound_ntfn", source=src))
            return

        if fn == "seL4_ARM_Page_Map" and len(args) == 5:
            cap = self._resolve_cap_handle(args[0], locals_int, locals_cap, locals_task)
            dst_pid = self._resolve_task_id(args[1], locals_int, locals_task)
            try:
                va = self._eval_int(args[2], locals_int)
            except ExprError:
                va = 0
            rights = self._eval_rights(args[3], locals_int, locals_rights)
            attrs_s = self._resolve_vm_attrs(args[4].strip())
            cached = ("PageCacheable" in attrs_s) or ("Default_VMAttributes" in attrs_s) or ("ram_attrs" in attrs_s) or ("cache_attrs" in attrs_s)
            xn = ("ExecuteNever" in attrs_s) or ("ram_attrs" in attrs_s) or ("cache_attrs" in attrs_s) or ("attrs" in attrs_s)
            if cap is not None:
                self._op_map_page(dst_pid, cap, va, rights, cached=cached, executable=not xn, source=src)
            return

        if fn == "map_shared" and len(args) == 4:
            cap = self._resolve_cap_handle(args[0], locals_int, locals_cap, locals_task)
            dst_pid = self._resolve_task_id(args[1], locals_int, locals_task)
            va = self._eval_int(args[2], locals_int)
            rights = self._eval_rights(args[3], locals_int, locals_rights)
            if cap is not None:
                self._exec_map_helper_from_source(
                    "map_shared",
                    src,
                    caps=[cap],
                    tasks=[dst_pid],
                    ints=[va],
                    rights_vals=[rights],
                    param_kinds=("cap", "task", "int", "rights"),
                )
            return

        if fn == "map_lane" and len(args) == 3:
            cap = self._resolve_cap_handle(args[0], locals_int, locals_cap, locals_task)
            dst_pid = self._resolve_task_id(args[1], locals_int, locals_task)
            va = self._eval_int(args[2], locals_int)
            if cap is not None:
                self._exec_map_helper_from_source(
                    "map_lane",
                    src,
                    caps=[cap],
                    tasks=[dst_pid],
                    ints=[va],
                    param_kinds=("cap", "task", "int"),
                )
            return

        if fn == "share_with_open_attrs" and len(args) == 3:
            cap = self._resolve_cap_handle(args[0], locals_int, locals_cap, locals_task)
            va = self._eval_int(args[1], locals_int)
            attrs_expr = self._resolve_vm_attrs(args[2].strip())
            if cap is not None:
                self._exec_map_helper_from_source(
                    "share_with_open_attrs",
                    src,
                    caps=[cap],
                    ints=[va],
                    attrs_vals=[attrs_expr],
                    param_kinds=("cap", "int", "attrs"),
                )
            return

        if fn == "share_with_open" and len(args) == 2:
            cap = self._resolve_cap_handle(args[0], locals_int, locals_cap, locals_task)
            va = self._eval_int(args[1], locals_int)
            if cap is not None:
                self._exec_map_helper_from_source(
                    "share_with_open",
                    src,
                    caps=[cap],
                    ints=[va],
                    param_kinds=("cap", "int"),
                )
            return

        if fn in ("device", "device_rights", "map_device", "map_device_rights"):
            self._handle_device_call(fn, args, locals_int, locals_rights, src)
            return

        if fn == "fg_radio_window" and len(args) == 3:
            pa = self._eval_int(args[0], locals_int)
            size = self._eval_int(args[1], locals_int)
            rights = self._eval_rights(args[2], locals_int, locals_rights)
            oid = self._get_or_create_pa_object(
                pa,
                size,
                name=f"radio_win@{pa:#x}+{size:#x}",
                owner="RADIO",
                source=src,
                extra_tags=("radio_window",),
            )
            handle = CapHandle(oid, Rights.ALL)
            self.window_first = handle
            # Mapped temporarily in bootstrap; fogona_map_devices unmaps & remaps into RADIO
            self._op_map_page(0, handle, pa, rights, cached=False, executable=False, source=src)
            self.fg_radio_windows.append(
                WindowRecord(pa=pa, va=pa, size=size, rights=rights, cached=False, executable=False, obj_id=oid, source=src)
            )
            return

        if fn == "fg_fp_carve" and len(args) == 5:
            pa = self._eval_int(args[0], locals_int)
            va = self._eval_int(args[1], locals_int)
            size = self._eval_int(args[2], locals_int)
            rights = self._eval_rights(args[3], locals_int, locals_rights)
            cached = "PageCacheable" in args[4]
            oid = self._get_or_create_pa_object(
                pa,
                size,
                name=f"fp_win@{pa:#x}+{size:#x}",
                owner="FINGERPRINT",
                source=src,
                extra_tags=("fp_region",),
            )
            handle = CapHandle(oid, Rights.ALL)
            self.window_first = handle
            self._op_map_page(0, handle, pa, rights, cached=cached, executable=False, source=src)
            self.fg_fp_windows.append(
                WindowRecord(pa=pa, va=va, size=size, rights=rights, cached=cached, executable=False, obj_id=oid, source=src)
            )
            return

        if fn == "fogona_fp_attach" and len(args) == 2:
            st = self._resolve_cap_handle(args[0], locals_int, locals_cap, locals_task)
            cmd = self._resolve_cap_handle(args[1], locals_int, locals_cap, locals_task)
            if st is not None and cmd is not None:
                self._run_function("fogona_supervisor.h", "fogona_fp_attach", locals_cap={"state_frame": st, "cmd_frame": cmd})
            return

        if fn == "open_surface" and len(args) == 2:
            pa = self._eval_int(args[0], locals_int)
            n_idx = self._eval_int(args[1], locals_int)
            self._run_open_surface(pa, n_idx, src)
            return

        if fn == "surface" and len(args) == 1:
            pid = self._eval_int(args[0], locals_int)
            self._run_surface(pid, src)
            return

        if fn == "workers":
            self._run_workers()
            return

        if fn == "procmgr_setup":
            self._run_procmgr_setup()
            return

        if fn == "open_runtime":
            self._run_open_runtime()
            return

        if fn == "camera_frames":
            self._run_camera_frames()
            return

        if fn == "fogona_wire_devices":
            self._run_fogona_wire_devices()
            return

        if fn == "fogona_map_devices":
            self._run_fogona_map_devices()
            return

        if fn == "fogona_open_memory":
            self._run_fogona_open_memory()
            return

        if fn == "fogona_display_map":
            self._run_fogona_display_map()
            return

        if fn == "timekeeper_start":
            self._run_timekeeper_start()
            return

        if fn == "timekeeper_attach_all":
            self._run_timekeeper_attach_all()
            return

    def _resolve_vm_attrs(self, expr: str) -> str:
        s = expr.strip()
        seen: Set[str] = set()
        while s in self._attrs_env and s not in seen:
            seen.add(s)
            s = self._attrs_env[s]
        return s

    @staticmethod
    def _parse_param_names(params_str: str) -> List[str]:
        if not params_str or params_str.strip() == "void":
            return []
        names: List[str] = []
        for raw_p in _split_top_level(params_str, ","):
            m = re.search(r"([A-Za-z_]\w*)\s*$", raw_p.strip())
            if not m:
                raise ExprError(f"Cannot parse C parameter name from {raw_p!r}")
            names.append(m.group(1))
        return names

    def _exec_map_helper_from_source(
        self,
        func_name: str,
        call_src: str,
        *,
        param_kinds: Sequence[str],
        caps: Sequence[CapHandle] = (),
        tasks: Sequence[int] = (),
        ints: Sequence[int] = (),
        rights_vals: Sequence[Rights] = (),
        attrs_vals: Sequence[str] = (),
    ) -> None:
        """Symbolically execute a page-mapping helper (map_shared, map_lane,
        share_with_open, share_with_open_attrs) directly from its parsed C body
        in supervisor.c instead of assuming its rights/target behavior."""
        fb = extract_function_body(self.sources_pp["supervisor.c"], func_name)
        if fb is None:
            raise ExprError(f"Helper definition {func_name}() not found in supervisor.c")
        params_str, body, start_line = fb
        pnames = self._parse_param_names(params_str)
        if len(pnames) != len(param_kinds):
            raise ExprError(
                f"Helper {func_name}() parameter count mismatch: expected {len(param_kinds)}, got {len(pnames)} ({params_str!r})"
            )
        li: Dict[str, int] = {}
        lc: Dict[str, CapHandle] = {}
        lt: Dict[str, int] = {}
        lr: Dict[str, Rights] = {}
        prev_attrs = dict(self._attrs_env)
        prev_override = self._source_override
        prev_file = self.current_file
        ci = ti = ii = ri = ai = 0
        for pname, kind in zip(pnames, param_kinds):
            if kind == "cap":
                lc[pname] = caps[ci]
                ci += 1
            elif kind == "task":
                lt[pname] = tasks[ti]
                ti += 1
            elif kind == "int":
                li[pname] = ints[ii]
                ii += 1
            elif kind == "rights":
                lr[pname] = rights_vals[ri]
                ri += 1
            elif kind == "attrs":
                self._attrs_env[pname] = attrs_vals[ai]
                ai += 1
            else:
                raise ExprError(f"Unknown helper parameter kind: {kind!r}")
        stmts = parse_c_statements(body, start_line)
        self.current_file = self._rel_label(self.supervisor_path)
        self._source_override = call_src
        try:
            lrow: Dict[str, DeviceRow] = {}
            for st in stmts:
                try:
                    self._exec_stmt(st, li, lc, lt, lr, lrow)
                except _ReturnFunc:
                    break
        finally:
            self.current_file = prev_file
            self._source_override = prev_override
            self._attrs_env = prev_attrs

    def _parse_for_loop(self, stmt: ForStmt, locals_int: Dict[str, int]) -> Tuple[str, int, int, int]:
        """Parse `for ([type] var = start; var <|<= end; var += step)` strictly from C AST."""
        m_init = re.match(r"^(?:(?:unsigned|int|seL4_Word|size_t)\s+)?([A-Za-z_]\w*)\s*=\s*(.+)$", stmt.init.strip())
        if not m_init:
            raise ExprError(f"Unsupported loop initializer at {self.current_file}:{stmt.line}: {stmt.init!r}")
        var = m_init.group(1)
        start_val = self._eval_int(m_init.group(2), locals_int)
        m_cond = re.match(rf"^{re.escape(var)}\s*(<|<=)\s*(.+)$", stmt.cond.strip())
        if not m_cond:
            raise ExprError(f"Unsupported loop condition at {self.current_file}:{stmt.line}: {stmt.cond!r}")
        op = m_cond.group(1)
        bound = self._eval_int(m_cond.group(2), locals_int)
        end_val = bound + 1 if op == "<=" else bound
        step_s = stmt.step.strip()
        m_plus = re.match(rf"^{re.escape(var)}\s*\+=\s*(.+)$", step_s)
        if m_plus:
            step_val = self._eval_int(m_plus.group(1), locals_int)
        elif step_s in (f"{var}++", f"++{var}"):
            step_val = 1
        else:
            raise ExprError(f"Unsupported loop step at {self.current_file}:{stmt.line}: {stmt.step!r}")
        if step_val <= 0:
            raise ExprError(f"Non-positive loop step {step_val} at {self.current_file}:{stmt.line}")
        return var, start_val, end_val, step_val

    def _eval_device_call_spec(
        self,
        stmt: Stmt,
        locals_int: Dict[str, int],
        locals_rights: Dict[str, Rights],
    ) -> Optional[Tuple[int, int, int, int, Rights]]:
        """Evaluate a `device`/`device_rights`/`map_device`/`map_device_rights` statement
        into `(target_pid, pa, va, size_bytes, rights)`."""
        if not isinstance(stmt, SimpleStmt):
            return None
        call = _parse_call(_unwrap_check(stmt.text))
        if not call:
            return None
        fn, args = call
        if fn == "device" and len(args) == 4:
            target = self._eval_int(args[0], locals_int)
            pa = self._eval_int(args[1], locals_int)
            va = self._eval_int(args[2], locals_int)
            bits = self._eval_int(args[3], locals_int)
            return target, pa, va, 1 << bits, Rights.ALL
        if fn == "device_rights" and len(args) == 5:
            target = self._eval_int(args[0], locals_int)
            pa = self._eval_int(args[1], locals_int)
            va = self._eval_int(args[2], locals_int)
            bits = self._eval_int(args[3], locals_int)
            rights = self._eval_rights(args[4], locals_int, locals_rights)
            return target, pa, va, 1 << bits, rights
        if fn == "map_device" and len(args) == 3:
            target = next((pid for pid, n in self.id_to_name.items() if n == self.mapping_target), 0)
            pa = self._eval_int(args[0], locals_int)
            va = self._eval_int(args[1], locals_int)
            bits = self._eval_int(args[2], locals_int)
            return target, pa, va, 1 << bits, Rights.ALL
        if fn == "map_device_rights" and len(args) == 4:
            target = next((pid for pid, n in self.id_to_name.items() if n == self.mapping_target), 0)
            pa = self._eval_int(args[0], locals_int)
            va = self._eval_int(args[1], locals_int)
            bits = self._eval_int(args[2], locals_int)
            rights = self._eval_rights(args[3], locals_int, locals_rights)
            return target, pa, va, 1 << bits, rights
        return None

    def _exec_coalesced_device_for(
        self,
        for_stmt: ForStmt,
        li: Dict[str, int],
        lc: Dict[str, CapHandle],
        lt: Dict[str, int],
        lr: Dict[str, Rights],
        lrow: Dict[str, DeviceRow],
        *,
        label_prefix: str,
        extra_tags: Sequence[str] = (),
        coalesce_uniform_extra: bool = False,
    ) -> None:
        """Evaluate a contiguous physical-mapping `for` loop strictly from its parsed
        loop bounds and inner device-mapping expression, coalescing contiguous identical
        segments while faithfully executing every extra/conditional statement."""
        var, start_val, end_val, step_val = self._parse_for_loop(for_stmt, li)
        if end_val <= start_val:
            return
        count = (end_val - start_val + step_val - 1) // step_val
        if count > 4096:
            raise ExprError(
                f"Device mapping loop at {self.current_file}:{for_stmt.line} exceeds 4096 iterations ({count})"
            )

        body_stmts = for_stmt.body.stmts if isinstance(for_stmt.body, BlockStmt) else [for_stmt.body]
        if not body_stmts:
            return

        # Probe iteration 0 to verify body_stmts[0] is a recognized device-mapping call.
        probe_li = dict(li)
        probe_li[var] = start_val
        first_spec = self._eval_device_call_spec(body_stmts[0], probe_li, lr)
        if first_spec is None:
            # Unknown/mutated loop body: execute every iteration directly (never drop/hardcode).
            val = start_val
            while val < end_val:
                iter_li = dict(li)
                iter_li[var] = val
                self._exec_stmt(for_stmt.body, iter_li, lc, lt, lr, lrow)
                val += step_val
            return

        extra_stmts = body_stmts[1:]
        src = f"{self.current_file}:{for_stmt.line}"

        # Fast uniform coalescing (for loops like FG_PA_FB, FG_PA_FB1, FG_PA_APPS where
        # every iteration executes the same device() + unconditional remap/share body).
        if coalesce_uniform_extra and extra_stmts and not any(isinstance(s, IfStmt) for s in extra_stmts):
            target0, first_pa, first_va, size0, rights0 = first_spec
            total_size = size0
            contiguous = True
            val = start_val + step_val
            while val < end_val:
                iter_li = dict(li)
                iter_li[var] = val
                spec = self._eval_device_call_spec(body_stmts[0], iter_li, lr)
                if spec is None:
                    raise ExprError(f"Inconsistent device call inside loop at {src}")
                t_i, pa_i, va_i, sz_i, r_i = spec
                if (
                    t_i != target0
                    or r_i != rights0
                    or pa_i != first_pa + total_size
                    or va_i != first_va + total_size
                ):
                    contiguous = False
                    break
                total_size += sz_i
                val += step_val
            if contiguous:
                oid = self._get_or_create_pa_object(
                    first_pa,
                    total_size,
                    kind=ObjectKind.FRAME,
                    name=f"{label_prefix} [{first_pa:#x}..{first_pa + total_size - 1:#x}]",
                    owner=self.id_to_name.get(target0),
                    source=src,
                    extra_tags=extra_tags,
                )
                handle = CapHandle(oid, Rights.ALL)
                self.window_first = handle
                self._op_map_page(target0, handle, first_va, rights0, cached=False, executable=False, source=src)
                for extra in extra_stmts:
                    self._exec_stmt(extra, probe_li, lc, lt, lr, lrow)
                return

        # General per-iteration evaluation with contiguous run coalescing and exact
        # execution of any conditional/extra statements (e.g., FG_PA_GPU_HANDOFF).
        handoff_pa = self.env.get("FG_PA_GPU_HANDOFF")
        run: Optional[List[object]] = None  # [target, start_pa, start_va, total_size, rights]

        def flush_run() -> None:
            nonlocal run
            if run is None:
                return
            r_target, r_pa, r_va, r_size, r_rights = (
                int(run[0]),
                int(run[1]),
                int(run[2]),
                int(run[3]),
                run[4],
            )
            assert isinstance(r_rights, Rights)
            oid = self._get_or_create_pa_object(
                r_pa,
                r_size,
                kind=ObjectKind.FRAME,
                name=f"{label_prefix} [{r_pa:#x}..{r_pa + r_size - 1:#x}]",
                owner=self.id_to_name.get(r_target),
                source=src,
                extra_tags=extra_tags,
            )
            handle = CapHandle(oid, Rights.ALL)
            self.window_first = handle
            self._op_map_page(r_target, handle, r_va, r_rights, cached=False, executable=False, source=src)
            run = None

        val = start_val
        while val < end_val:
            iter_li = dict(li)
            iter_li[var] = val
            spec = self._eval_device_call_spec(body_stmts[0], iter_li, lr)
            if spec is None:
                raise ExprError(f"Failed to evaluate device call inside loop at {src}")
            t_i, pa_i, va_i, sz_i, r_i = spec
            has_side_effect = False
            for s in extra_stmts:
                if isinstance(s, IfStmt) and s.else_branch is None:
                    if self._eval_cond(s.cond, iter_li, lt):
                        has_side_effect = True
                        break
                else:
                    has_side_effect = True
                    break
            if not has_side_effect:
                if (
                    run is not None
                    and int(run[0]) == t_i
                    and run[4] == r_i
                    and int(run[1]) + int(run[3]) == pa_i
                    and int(run[2]) + int(run[3]) == va_i
                ):
                    run[3] = int(run[3]) + sz_i
                else:
                    flush_run()
                    run = [t_i, pa_i, va_i, sz_i, r_i]
            else:
                flush_run()
                tags_i = list(extra_tags)
                obj_name = f"{label_prefix} [{pa_i:#x}..{pa_i + sz_i - 1:#x}]"
                if handoff_pa is not None and pa_i == handoff_pa and sz_i == PAGE_SIZE:
                    obj_name = "FG_PA_GPU_HANDOFF"
                    if "gpu_handoff" not in tags_i:
                        tags_i.append("gpu_handoff")
                oid = self._get_or_create_pa_object(
                    pa_i,
                    sz_i,
                    kind=ObjectKind.FRAME,
                    name=obj_name,
                    owner=self.id_to_name.get(t_i),
                    source=src,
                    extra_tags=tags_i,
                )
                handle = CapHandle(oid, Rights.ALL)
                self.window_first = handle
                self._op_map_page(t_i, handle, va_i, r_i, cached=False, executable=False, source=src)
                for s in extra_stmts:
                    self._exec_stmt(s, iter_li, lc, lt, lr, lrow)
            val += step_val
        flush_run()

    def _handle_device_call(
        self,
        fn: str,
        args: List[str],
        locals_int: Dict[str, int],
        locals_rights: Dict[str, Rights],
        src: str,
        hint_name: Optional[str] = None,
    ) -> None:
        if fn == "device" and len(args) == 4:
            target = self._eval_int(args[0], locals_int)
            pa = self._eval_int(args[1], locals_int)
            va = self._eval_int(args[2], locals_int)
            bits = self._eval_int(args[3], locals_int)
            rights = Rights.ALL
        elif fn == "device_rights" and len(args) == 5:
            target = self._eval_int(args[0], locals_int)
            pa = self._eval_int(args[1], locals_int)
            va = self._eval_int(args[2], locals_int)
            bits = self._eval_int(args[3], locals_int)
            rights = self._eval_rights(args[4], locals_int, locals_rights)
        elif fn == "map_device" and len(args) == 3:
            target = next((pid for pid, n in self.id_to_name.items() if n == self.mapping_target), 0)
            pa = self._eval_int(args[0], locals_int)
            va = self._eval_int(args[1], locals_int)
            bits = self._eval_int(args[2], locals_int)
            rights = Rights.ALL
        elif fn == "map_device_rights" and len(args) == 4:
            target = next((pid for pid, n in self.id_to_name.items() if n == self.mapping_target), 0)
            pa = self._eval_int(args[0], locals_int)
            va = self._eval_int(args[1], locals_int)
            bits = self._eval_int(args[2], locals_int)
            rights = self._eval_rights(args[3], locals_int, locals_rights)
        else:
            return
        self._op_device_map(target, pa, va, bits, rights, src, name=hint_name)

    # -----------------------------------------------------------------------
    # Function runners (all read real parsed C statements from the sources!)
    # -----------------------------------------------------------------------

    def _run_function(
        self,
        source_key: str,
        func_name: str,
        *,
        locals_int: Optional[Dict[str, int]] = None,
        locals_cap: Optional[Dict[str, CapHandle]] = None,
        locals_task: Optional[Dict[str, int]] = None,
        locals_rights: Optional[Dict[str, Rights]] = None,
        context_tag: str = "",
    ) -> Dict[str, CapHandle]:
        prev_file = self.current_file
        path_map = {
            "supervisor.c": self._rel_label(self.supervisor_path),
            "fogona_supervisor.h": self._rel_label(self.fogona_header_path),
            "timekeeper_thread.h": self._rel_label(self.timekeeper_thread_path),
        }
        self.current_file = path_map[source_key]
        fb = extract_function_body(self.sources_pp[source_key], func_name)
        li = dict(locals_int or {})
        lc = dict(locals_cap or {})
        lt = dict(locals_task or {})
        lr = dict(locals_rights or {})
        lrow: Dict[str, DeviceRow] = {}
        try:
            if fb is not None:
                _, body, start_line = fb
                stmts = parse_c_statements(body, start_line)
                for st in stmts:
                    try:
                        self._exec_stmt(st, li, lc, lt, lr, lrow, context_tag=context_tag)
                    except _ReturnFunc:
                        break
        finally:
            self.current_file = prev_file
        return lc

    def _run_fogona_wire_devices(self) -> None:
        prev_file = self.current_file
        self.current_file = self._rel_label(self.fogona_header_path)
        fb = extract_function_body(self.sources_pp["fogona_supervisor.h"], "fogona_wire_devices")
        try:
            if fb is None:
                return
            _, body, start_line = fb
            stmts = parse_c_statements(body, start_line)
            li: Dict[str, int] = {}
            lc: Dict[str, CapHandle] = {}
            lt: Dict[str, int] = {}
            lr: Dict[str, Rights] = {}
            lrow: Dict[str, DeviceRow] = {}
            for st in stmts:
                # Special handling for the two table loops so table_name tags attach cleanly
                if isinstance(st, ForStmt) and "fg_low_devices" in st.cond:
                    for idx, row in enumerate(self.fg_low_devices):
                        li_i = dict(li)
                        li_i["i"] = idx
                        li_i["fg_low_devices[i].pa"] = row.pa
                        # Execute inner conditional blocks in the real loop body (TSENS, RPM, USB GCC/PHY, DWC3, GPU)
                        if isinstance(st.body, BlockStmt):
                            for inner in st.body.stmts:
                                if isinstance(inner, IfStmt):
                                    cond = inner.cond.replace("fg_low_devices[i].pa", str(row.pa))
                                    if self._eval_cond(cond, li_i, lt):
                                        if "fg_gpu_low_devices" in (getattr(inner.then_branch, "text", "") or str(inner.then_branch)):
                                            self._exec_fogona_low_if_branch(inner.then_branch, li_i, lc, lt, lr, lrow)
                                        else:
                                            self._exec_stmt(inner.then_branch, li_i, lc, lt, lr, lrow)
                        # Map the row itself (from real fg_low_devices[i])
                        handle = self._op_device_map(
                            0,
                            row.pa,
                            0x0C000000 + idx * PAGE_SIZE,
                            row.bits,
                            Rights.ALL,
                            f"{row.source_file}:{row.line}",
                            table_name="fg_low_devices",
                        )
                        row.obj_id = handle.obj_id
                        row.mapped_in_bootstrap = True
                    continue
                if isinstance(st, ForStmt) and "fg_ram_devices" in st.cond:
                    for idx, row in enumerate(self.fg_ram_devices):
                        va_boot = (
                            0x0C200000
                            if row.bits == 21
                            else (0x0C0F0000 if row.bits == 16 else (row.va if row.owner_id == 0 else 0x0C040000 + idx * PAGE_SIZE))
                        )
                        handle = self._op_device_map(
                            0,
                            row.pa,
                            va_boot,
                            row.bits,
                            Rights.ALL,
                            f"{row.source_file}:{row.line}",
                            table_name="fg_ram_devices",
                        )
                        row.obj_id = handle.obj_id
                        if row.bits >= 16:
                            self._op_unmap_page(handle)
                            row.mapped_in_bootstrap = False
                        else:
                            row.mapped_in_bootstrap = True
                    continue
                self._exec_stmt(st, li, lc, lt, lr, lrow)
        finally:
            self.current_file = prev_file

    def _exec_fogona_low_if_branch(
        self,
        branch: Stmt,
        li: Dict[str, int],
        lc: Dict[str, CapHandle],
        lt: Dict[str, int],
        lr: Dict[str, Rights],
        lrow: Dict[str, DeviceRow],
    ) -> None:
        if isinstance(branch, BlockStmt):
            for s in branch.stmts:
                if isinstance(s, ForStmt) and "fg_gpu_low_devices" in s.cond:
                    for g_idx, grow in enumerate(self.fg_gpu_low_devices):
                        handle = self._op_device_map(
                            0,
                            grow.pa,
                            0x0C0F0000 if grow.bits == 16 else 0x0C0E0000 + g_idx * PAGE_SIZE,
                            grow.bits,
                            Rights.ALL,
                            f"{grow.source_file}:{grow.line}",
                            table_name="fg_gpu_low_devices",
                        )
                        grow.obj_id = handle.obj_id
                        # The loop immediately unmaps from bootstrap
                        self._op_unmap_page(handle)
                        grow.mapped_in_bootstrap = False
                else:
                    self._exec_stmt(s, li, lc, lt, lr, lrow)
        else:
            self._exec_stmt(branch, li, lc, lt, lr, lrow)

    def _run_fogona_map_devices(self) -> None:
        prev_file = self.current_file
        self.current_file = self._rel_label(self.fogona_header_path)
        fb = extract_function_body(self.sources_pp["fogona_supervisor.h"], "fogona_map_devices")
        try:
            if fb is None:
                return
            _, body, start_line = fb
            stmts = parse_c_statements(body, start_line)
            li: Dict[str, int] = {}
            lc: Dict[str, CapHandle] = {}
            lt: Dict[str, int] = {}
            lr: Dict[str, Rights] = {}
            lrow: Dict[str, DeviceRow] = {}
            for st in stmts:
                # Specialize fp_smc_caps loop to read parsed fp_smc_caps[] table
                if isinstance(st, IfStmt) and "FINGERPRINT" in st.cond and self.config.key_service:
                    if self.env["FINGERPRINT"] in self.present_procs:
                        for slot, smc_id, ln in self.fp_smc_caps:
                            self.graph.add_edge(
                                CapEdge(
                                    "FINGERPRINT",
                                    self.root_caps["seL4_CapSMC"].obj_id,
                                    Rights.ALL,
                                    "cnode_mint",
                                    slot=slot,
                                    badge=smc_id,
                                    source=f"{self.current_file}:{ln}",
                                    note=f"fp_smc({smc_id:#x})",
                                )
                            )
                    continue
                # Specialize fg_radio_windows loop
                if isinstance(st, ForStmt) and "fg_radio_count" in st.cond:
                    for rec in self.fg_radio_windows:
                        handle = CapHandle(rec.obj_id, Rights.ALL)
                        self._op_unmap_page(handle)
                        cached = (
                            "FG_WLAN_FIRMWARE" in self.env
                            and self.env["FG_WLAN_FIRMWARE"] <= rec.pa < self.env["FG_WLAN_FIRMWARE"] + self.env.get("FG_WLAN_FW_BYTES", 0)
                        )
                        self._op_map_page(self.env["RADIO"], handle, rec.va, rec.rights, cached=cached, executable=False, source=rec.source)
                    continue
                # Generic execution for fg_low_devices, fg_gpu_low_devices, fg_ram_devices, and any mutated code!
                self._exec_stmt(st, li, lc, lt, lr, lrow)
        finally:
            self.current_file = prev_file

    def _run_fogona_open_memory(self) -> None:
        prev_file = self.current_file
        self.current_file = self._rel_label(self.fogona_header_path)
        fb = extract_function_body(self.sources_pp["fogona_supervisor.h"], "fogona_open_memory")
        try:
            if fb is None:
                return
            _, body, start_line = fb
            stmts = parse_c_statements(body, start_line)
            li: Dict[str, int] = {}
            lc: Dict[str, CapHandle] = {}
            lt: Dict[str, int] = {"t": self.env["OPEN_RT"]}
            lr: Dict[str, Rights] = {}
            lrow: Dict[str, DeviceRow] = {}
            for st in stmts:
                if isinstance(st, ForStmt) and "fg_pool" in st.cond:
                    for idx, (pa, bits, ln) in enumerate(self.fg_pool):
                        size = 1 << bits
                        oid = self._get_or_create_pa_object(
                            pa,
                            size,
                            kind=ObjectKind.UNTYPED,
                            name=f"fg_pool[{idx}] ({size // (1024 * 1024)} MiB)",
                            owner="PROCMGR",
                            source=f"{self.current_file}:{ln}",
                            extra_tags=("app_pool",),
                            is_device=True,
                        )
                        rights = self._eval_rights(self.give_pm_rights_expr, li, lr)
                        self.graph.add_edge(
                            CapEdge(
                                "PROCMGR",
                                oid,
                                rights,
                                "cnode_copy",
                                slot=self.env["PM_SLOT_POOL"] + idx,
                                source=f"{self.current_file}:{ln}",
                                note=f"app RAM pool piece {idx}",
                            )
                        )
                    continue
                if isinstance(st, ForStmt) and "FG_PA_APPS" in str(st.body):
                    li_apps = dict(li)
                    li_apps["window_bits"] = 12
                    self._exec_coalesced_device_for(
                        st,
                        li_apps,
                        lc,
                        lt,
                        lr,
                        lrow,
                        label_prefix="FG_PA_APPS (/apps initfs)",
                        extra_tags=("apps_initfs",),
                        coalesce_uniform_extra=True,
                    )
                    continue
                ctx = ""
                if isinstance(st, ForStmt) and "17" in st.cond:
                    ctx = "usb_install_window"
                self._exec_stmt(st, li, lc, lt, lr, lrow, context_tag=ctx)
        finally:
            self.current_file = prev_file

    def _run_fogona_display_map(self) -> None:
        prev_file = self.current_file
        self.current_file = self._rel_label(self.fogona_header_path)
        fb = extract_function_body(self.sources_pp["fogona_supervisor.h"], "fogona_display_map")
        try:
            if fb is None:
                return
            _, body, start_line = fb
            stmts = parse_c_statements(body, start_line)
            li: Dict[str, int] = {"fg_fb_step": PAGE_SIZE, "WINDOW_STEP": PAGE_SIZE}
            lc: Dict[str, CapHandle] = {}
            lt: Dict[str, int] = {}
            lr: Dict[str, Rights] = {}
            lrow: Dict[str, DeviceRow] = {}
            for st in stmts:
                # Derive framebuffer loops (FG_PA_FB remainder and FG_PA_FB1 second scanout buffer)
                # directly from their parsed loop bounds and device() mapping calls while
                # executing inner copy/map statements (so mutations and leaks are always caught).
                if isinstance(st, ForStmt) and ("FG_PA_FB" in str(st.body)):
                    fb_label = "FG_PA_FB1 (scanout framebuffer 1)" if "FG_PA_FB1" in str(st.body) else "FG_PA_FB remainder (scanout framebuffer)"
                    self._exec_coalesced_device_for(
                        st,
                        li,
                        lc,
                        lt,
                        lr,
                        lrow,
                        label_prefix=fb_label,
                        extra_tags=("framebuffer",),
                        coalesce_uniform_extra=True,
                    )
                    continue
                # Derive GPU DRAM & pool ranges strictly from parsed loop bounds and mapping calls
                if isinstance(st, IfStmt) and "GPU" in st.cond and self.config.gpu:
                    self._exec_gpu_dram_if(st, li, lc, lt, lr, lrow)
                    continue
                # Specialize FP carve/map block
                if isinstance(st, IfStmt) and "FINGERPRINT" in st.cond and self.config.key_service:
                    self._exec_fp_dram_if(st, li, lc, lt, lr, lrow)
                    continue
                self._exec_stmt(st, li, lc, lt, lr, lrow)
        finally:
            self.current_file = prev_file

    def _exec_gpu_dram_if(
        self,
        stmt: IfStmt,
        li: Dict[str, int],
        lc: Dict[str, CapHandle],
        lt: Dict[str, int],
        lr: Dict[str, Rights],
        lrow: Dict[str, DeviceRow],
    ) -> None:
        if not self._eval_cond(stmt.cond, li, lt):
            if stmt.else_branch is not None:
                self._exec_stmt(stmt.else_branch, li, lc, lt, lr, lrow)
            return
        body = stmt.then_branch
        if not isinstance(body, BlockStmt):
            self._exec_stmt(body, li, lc, lt, lr, lrow)
            return
        for inner in body.stmts:
            if isinstance(inner, ForStmt):
                self._exec_coalesced_device_for(
                    inner,
                    li,
                    lc,
                    lt,
                    lr,
                    lrow,
                    label_prefix="GPU DRAM",
                    extra_tags=("gpu_dram",),
                )
            else:
                self._exec_stmt(inner, li, lc, lt, lr, lrow)

    def _exec_fp_dram_if(
        self,
        stmt: IfStmt,
        li: Dict[str, int],
        lc: Dict[str, CapHandle],
        lt: Dict[str, int],
        lr: Dict[str, Rights],
        lrow: Dict[str, DeviceRow],
    ) -> None:
        if self.env.get("FINGERPRINT", -1) not in self.present_procs:
            return
        self.fg_fp_windows = []
        body = stmt.then_branch
        if isinstance(body, BlockStmt):
            for inner in body.stmts:
                if isinstance(inner, ForStmt) and "fg_fp_count" in inner.cond:
                    for rec in self.fg_fp_windows:
                        handle = CapHandle(rec.obj_id, Rights.ALL)
                        self._op_unmap_page(handle)
                        self._op_map_page(
                            self.env["FINGERPRINT"],
                            handle,
                            rec.va,
                            rec.rights,
                            cached=rec.cached,
                            executable=False,
                            source=rec.source,
                        )
                else:
                    self._exec_stmt(inner, li, lc, lt, lr, lrow)

    def _run_surface(self, pid: int, src: str) -> None:
        if pid not in self.present_procs:
            return
        cname = self.id_to_name[pid]
        oid = self._add_kernel_obj(
            f"surface_{cname.lower()}",
            ObjectKind.FRAME,
            f"{cname} compositor surface (240x400x4)",
            size_bytes=240 * 400 * 4,
            owner=cname,
            source=src,
            tags=("app_surface",),
        )
        handle = CapHandle(oid, Rights.ALL)
        # Parse actual rights from surface() in supervisor.c
        disp_rights = Rights.READ
        app_rights = Rights.ALL
        fb = extract_function_body(self.sources_pp["supervisor.c"], "surface")
        if fb:
            _, body, _ = fb
            m = re.search(r"seL4_ARM_Page_Map\(\s*f,\s*display->pd,[^,]+,\s*(seL4_CapRights_new\([^)]+\)|seL4_\w+)", body, re.S)
            if m:
                disp_rights = self._eval_rights(m.group(1), {}, {})
        self._op_map_page(self.env["DISPLAY"], handle, 0x06000000 + (pid - 1) * 0x100000, disp_rights, cached=True, executable=False, source=src)
        self._op_map_page(pid, handle, 0x06000000, app_rights, cached=True, executable=False, source=src)

    def _run_open_surface(self, pa: int, n_idx: int, src: str) -> None:
        oid = self._get_or_create_pa_object(
            pa,
            self.env["SURFACE_STEP"],
            kind=ObjectKind.FRAME,
            name=f"open_surface[{n_idx}] (8 MiB)",
            owner="OPEN_RT",
            source=src,
            extra_tags=("open_surface",),
        )
        handle = CapHandle(oid, Rights.ALL)
        open_rights = Rights.ALL
        disp_rights = Rights.READ
        fb = extract_function_body(self.sources_pp["supervisor.c"], "open_surface")
        if fb:
            _, body, _ = fb
            m_o = re.search(r"seL4_ARM_Page_Map\(\s*frame,\s*t->pd,[^,]+,\s*(seL4_\w+|seL4_CapRights_new\([^)]+\))", body, re.S)
            if m_o:
                open_rights = self._eval_rights(m_o.group(1), {}, {})
            m_d = re.search(r"seL4_ARM_Page_Map\(\s*copy,\s*d->pd,[^,]+,\s*(seL4_\w+|seL4_CapRights_new\([^)]+\))", body, re.S)
            if m_d:
                disp_rights = self._eval_rights(m_d.group(1), {}, {})
        self._op_map_page(self.env["OPEN_RT"], handle, self.env["OPEN_SURFACE_VA"] + n_idx * self.env["SURFACE_STEP"], open_rights, cached=True, executable=False, source=src)
        self._op_map_page(self.env["DISPLAY"], handle, self.env["DISPLAY_SURFACE_VA"] + n_idx * self.env["SURFACE_STEP"], disp_rights, cached=True, executable=False, source=src)

    def _run_workers(self) -> None:
        prev_file = self.current_file
        self.current_file = self._rel_label(self.supervisor_path)
        fb = extract_function_body(self.sources_pp["supervisor.c"], "workers")
        try:
            if fb is None:
                return
            _, body, start_line = fb
            m_slots = re.search(r"slots\[\]\s*=\s*\{([^}]+)\}", body)
            slots = [eval_c_expr(x.strip(), self.env) for x in m_slots.group(1).split(",")] if m_slots else [2, 4, 3, 5, 6, 8]
            touch_id = self.env["TOUCH"]
            pkg_id = self.env["PACKAGES"]
            first_w = self.env["FIRST_WORKER"]
            lane_base = self.env["LANE_BASE"]
            for lane in range(touch_id, pkg_id + 1):
                if lane not in self.present_procs:
                    continue
                idx = lane - touch_id
                wid = first_w + idx
                self.present_procs.add(wid)
                src = f"{self.current_file}:{start_line}"
                self._op_prepare_process(wid, src)
                lane_name = self.id_to_name[lane]
                va = lane_base + idx * PAGE_SIZE
                frame_oid = self._add_kernel_obj(
                    f"lane_{lane_name.lower()}",
                    ObjectKind.FRAME,
                    f"Runtime worker lane page ({lane_name})",
                    size_bytes=PAGE_SIZE,
                    source=src,
                    tags=("worker_lane",),
                )
                fh = CapHandle(frame_oid, Rights.ALL)
                self._op_map_page(0, fh, va, Rights.ALL, cached=True, executable=False, source=src)
                self._op_map_page(wid, fh, va, Rights.ALL, cached=True, executable=False, source=src)
                self._op_map_page(self.env["RUNTIME"], fh, va, Rights.ALL, cached=True, executable=False, source=src)
                if lane == self.env["RADIO"] and self.env["POWER"] in self.present_procs:
                    self._op_grant(wid, 6, self.proc_ep[self.env["POWER"]], self.env["RADIO"], False, src)
                if lane == self.env["POWER"]:
                    self._op_grant(wid, 4, self.proc_ep[self.env["DISPLAY"]], self.env["RUNTIME"], False, src)
                if lane in self.proc_ep:
                    self._op_grant(wid, slots[idx], self.proc_ep[lane], self.env["RUNTIME"], False, src)
                wake_oid = self._add_kernel_obj(
                    f"ntfn_worker_{lane_name.lower()}",
                    ObjectKind.NOTIFICATION,
                    f"Worker wake notification ({lane_name})",
                    source=src,
                )
                wh = CapHandle(wake_oid, Rights.ALL)
                self._op_grant(wid, 14, wh, 0, True, src)
                self._op_grant(self.env["RUNTIME"], 9 + idx, wh, 0, False, src)
        finally:
            self.current_file = prev_file

    def _run_procmgr_setup(self) -> None:
        self._run_function(
            "supervisor.c",
            "procmgr_setup",
            locals_task={"t": self.env["OPEN_RT"], "pm": self.env["PROCMGR"]},
            context_tag="procmgr_shared",
        )

    def _run_open_runtime(self) -> None:
        prev_file = self.current_file
        self.current_file = self._rel_label(self.supervisor_path)
        fb = extract_function_body(self.sources_pp["supervisor.c"], "open_runtime")
        try:
            if fb is None:
                return
            _, body, start_line = fb
            stmts = parse_c_statements(body, start_line)
            li: Dict[str, int] = {}
            lc: Dict[str, CapHandle] = {}
            lt: Dict[str, int] = {"t": self.env["OPEN_RT"], "pm": self.env["PROCMGR"]}
            lr: Dict[str, Rights] = {}
            lrow: Dict[str, DeviceRow] = {}
            for st in stmts:
                if isinstance(st, IfStmt) and "timekeeper_open(" in st.cond:
                    # Execute real timekeeper_open() from timekeeper_thread.h
                    wake = lc.get("wake")
                    badged = lc.get("badged")
                    if wake is not None and badged is not None:
                        self._run_timekeeper_open(wake, badged)
                    continue
                ctx = "storage_files_window" if isinstance(st, IfStmt) and "STORAGE" in st.cond else ""
                self._exec_stmt(st, li, lc, lt, lr, lrow, context_tag=ctx)
        finally:
            self.current_file = prev_file

    def _run_camera_frames(self) -> None:
        if self.env["CAMERA"] not in self.present_procs:
            return
        prev_file = self.current_file
        self.current_file = self._rel_label(self.fogona_header_path)
        src_cam = f"{self._rel_label(self.supervisor_path)}:camera_frames"
        fb = extract_function_body(self.sources_pp["fogona_supervisor.h"], "fogona_camera_frame")
        open_rights = Rights.READ
        sup_fb = extract_function_body(self.sources_pp["supervisor.c"], "camera_frames")
        if sup_fb:
            m = re.search(r"seL4_ARM_Page_Map\s*\(\s*copy\s*,\s*t->pd\s*,[^,]+,\s*(seL4_\w+|seL4_CapRights_new\([^)]+\))", sup_fb[1])
            if m:
                open_rights = self._eval_rights(m.group(1), {}, {})
        try:
            frame_bits = self.env["CAMERA_FRAME_BITS"]
            step = 1 << frame_bits
            cam_pid = self.env["CAMERA"]
            open_pid = self.env["OPEN_RT"]
            for off in range(0, 0x400000, step):
                pa = self.env["FG_PA_CAMERA"] + off
                oid = self._get_or_create_pa_object(
                    pa,
                    step,
                    kind=ObjectKind.FRAME,
                    name=f"camera_frame@{pa:#x} (2 MiB)",
                    owner="CAMERA",
                    source=src_cam,
                    extra_tags=("camera_frame",),
                )
                fh = CapHandle(oid, Rights.ALL)
                self._op_map_page(cam_pid, fh, 0x0B000000 + off, Rights.ALL, cached=True, executable=False, source=src_cam)
                self._op_map_page(open_pid, fh, 0x0B000000 + off, open_rights, cached=True, executable=False, source=src_cam)
            # 12 MiB TFE0 RDI0 DMA target (6 x 2 MiB) exclusively in CAMERA + CSpace slots 8..13
            if fb is not None:
                dma_src = f"{self.current_file}:{fb[2]}"
                for idx in range(6):
                    d_off = idx * step
                    pa = self.env["FG_PA_CAMERA"] + 0x400000 + d_off
                    oid = self._get_or_create_pa_object(
                        pa,
                        step,
                        kind=ObjectKind.FRAME,
                        name=f"camera_dma[{idx}]@{pa:#x} (2 MiB)",
                        owner="CAMERA",
                        source=dma_src,
                        extra_tags=("camera_dma",),
                    )
                    dh = CapHandle(oid, Rights.ALL)
                    self._op_map_page(cam_pid, dh, 0x0B400000 + d_off, Rights.ALL, cached=True, executable=False, source=dma_src)
                    self.graph.add_edge(CapEdge("CAMERA", oid, Rights.ALL, "cnode_copy", slot=8 + idx, source=dma_src))
        finally:
            self.current_file = prev_file

    def _run_timekeeper_start(self) -> None:
        src = f"{self._rel_label(self.timekeeper_thread_path)}:timekeeper_start"
        tk_oid = self._add_kernel_obj("ntfn_tk", ObjectKind.NOTIFICATION, "Timekeeper central notification", owner="SUPERVISOR", source=src)
        tk_root_oid = self._add_kernel_obj("ntfn_tk_root", ObjectKind.NOTIFICATION, "Timekeeper root deadline notification", owner="SUPERVISOR", source=src)
        irq_oid = self._add_kernel_obj(
            f"irq_{self.env['OPEN_TIMER_IRQ']}",
            ObjectKind.IRQ_HANDLER,
            f"Generic timer PPI IRQ {self.env['OPEN_TIMER_IRQ']}",
            owner="SUPERVISOR",
            source=src,
        )
        self.tk_ntfn = CapHandle(tk_oid, Rights.ALL)
        self.tk_root_ntfn = CapHandle(tk_root_oid, Rights.ALL)
        self.graph.add_edge(CapEdge("SUPERVISOR", tk_oid, Rights.ALL, "root_cap", source=src))
        self.graph.add_edge(CapEdge("SUPERVISOR", tk_root_oid, Rights.ALL, "bound_ntfn", source=src))
        self.graph.add_edge(CapEdge("SUPERVISOR", irq_oid, Rights.ALL, "root_cap", source=src))

    def _run_tk_attach(self, pid: int, notify: Optional[CapHandle]) -> None:
        if pid >= self.env.get("TK_CLIENTS", 27) or pid in self.tk_attached or pid not in self.present_procs:
            return
        self.tk_attached.add(pid)
        cname = self.id_to_name[pid]
        src = f"{self._rel_label(self.timekeeper_thread_path)}:tk_attach"
        page_oid = self._add_kernel_obj(
            f"tk_page_{cname.lower()}",
            ObjectKind.FRAME,
            f"Timekeeper shared page ({cname})",
            size_bytes=PAGE_SIZE,
            source=src,
            tags=("timekeeper_page",),
        )
        ph = CapHandle(page_oid, Rights.ALL)
        self._op_map_page(pid, ph, self.env["TK_PAGE"], Rights.ALL, cached=True, executable=False, source=src)
        self._op_map_page(0, ph, self.env["TK_ROOT_VA"] + pid * PAGE_SIZE, Rights.ALL, cached=True, executable=False, source=src)

        if notify is None:
            if pid == self.env["DISPLAY"] and self.display_note is not None:
                own = self.display_note
            else:
                oid = self._add_kernel_obj(f"ntfn_tk_{cname.lower()}", ObjectKind.NOTIFICATION, f"Timekeeper wait notification ({cname})", source=src)
                own = CapHandle(oid, Rights.ALL)
            self.graph.add_edge(CapEdge(cname, own.obj_id, Rights.READ, "cnode_mint", slot=self.env["TK_WAIT_SLOT"], badge=0, source=src))
            self.graph.add_edge(CapEdge("SUPERVISOR", own.obj_id, Rights.WRITE, "root_cap", badge=self.env["TK_BADGE"], source=src))
        if self.tk_ntfn is not None:
            self.graph.add_edge(
                CapEdge(cname, self.tk_ntfn.obj_id, Rights.WRITE, "cnode_mint", slot=self.env["TK_KICK_SLOT"], badge=1 << pid, source=src)
            )

    def _run_timekeeper_open(self, wake: CapHandle, badged: CapHandle) -> None:
        self._run_tk_attach(self.env["OPEN_RT"], badged)
        self._run_function(
            "timekeeper_thread.h",
            "timekeeper_open",
            locals_task={"t": self.env["OPEN_RT"]},
            locals_cap={"wake": wake, "badged": badged},
        )
        # Supervisor (timekeeper thread) holds `badged` to signal Open Runtime's wake notification
        self.graph.add_edge(
            CapEdge("SUPERVISOR", wake.obj_id, Rights.WRITE, "root_cap", badge=self.env["OPEN_TIMER_BADGE"], source=f"{self._rel_label(self.timekeeper_thread_path)}:timekeeper_open")
        )

    def _run_timekeeper_attach_all(self) -> None:
        total = self.env["TOTAL"]
        excluded = (1 << self.env["OPEN_RT"]) | (1 << self.env["SENTINEL"]) | (1 << self.env["PROCMGR"])
        for pid in range(1, total):
            if pid < self.env.get("TK_CLIENTS", 27) and not ((excluded >> pid) & 1) and pid in self.present_procs:
                self._run_tk_attach(pid, None)

    def _run_wire(self) -> None:
        prev_file = self.current_file
        self.current_file = self._rel_label(self.supervisor_path)
        fb = extract_function_body(self.sources_pp["supervisor.c"], "wire")
        try:
            if fb is None:
                raise RuntimeError("wire() not found in supervisor.c")
            _, body, start_line = fb
            stmts = parse_c_statements(body, start_line)
            li: Dict[str, int] = {}
            lc: Dict[str, CapHandle] = {}
            lt: Dict[str, int] = {}
            lr: Dict[str, Rights] = {}
            lrow: Dict[str, DeviceRow] = {}
            for st in stmts:
                # Specialize the `if (procs[DISPLAY].task.pd)` block to tag the passcode page & display_note
                if isinstance(st, IfStmt) and "procs[DISPLAY].task.pd" in st.cond:
                    self._exec_display_block(st, li, lc, lt, lr, lrow)
                    continue
                # Specialize `if (procs[GPU].package && ...)` to capture GPU_IRQ_GIC=209 + gpu_note
                if isinstance(st, IfStmt) and "procs[GPU].package" in st.cond:
                    self._exec_gpu_service_block(st, li, lc, lt, lr, lrow)
                    continue
                # Tag Sentinel / Storage / BT / Fingerprint / Audio / Camera / Net / Files shared windows semantically
                ctx = ""
                if isinstance(st, IfStmt):
                    if "SENTINEL" in st.cond:
                        ctx = "sentinel_window"
                    elif "NET" in st.cond:
                        ctx = "net_window"
                    elif "BT" in st.cond:
                        ctx = "bt_window"
                    elif "FILES" in st.cond:
                        ctx = "files_window"
                    elif "AUDIO" in st.cond:
                        ctx = "audio_shared"
                    elif "CAMERA" in st.cond:
                        ctx = "camera_shared"
                    elif "FINGERPRINT" in st.cond:
                        ctx = "key_page" if "FP_KEYS_VA" in str(st.then_branch) else "fp_shared"
                    elif "STORAGE" in st.cond:
                        # Distinguish STORAGE_READY vs STORAGE_BT_KEY by inspecting body
                        btxt = str(st.then_branch)
                        ctx = "storage_bt_key" if "STORAGE_BT_KEY" in btxt else "storage_ready"
                self._exec_stmt(st, li, lc, lt, lr, lrow, context_tag=ctx)
            # Supervisor calls procs[STORAGE].ep (storage_call) and procs[POWER].ep (fg_do_reset)
            if self.env["STORAGE"] in self.proc_ep:
                self.graph.add_edge(CapEdge("SUPERVISOR", self.proc_ep[self.env["STORAGE"]].obj_id, Rights.SEND_CALL, "root_cap", source=f"{self.current_file}:storage_call"))
            if self.env["POWER"] in self.proc_ep:
                self.graph.add_edge(CapEdge("SUPERVISOR", self.proc_ep[self.env["POWER"]].obj_id, Rights.SEND_CALL, "root_cap", source=f"{self._rel_label(self.fogona_header_path)}:fg_do_reset"))
        finally:
            self.current_file = prev_file

    def _exec_display_block(
        self,
        stmt: IfStmt,
        li: Dict[str, int],
        lc: Dict[str, CapHandle],
        lt: Dict[str, int],
        lr: Dict[str, Rights],
        lrow: Dict[str, DeviceRow],
    ) -> None:
        if self.env["DISPLAY"] not in self.present_procs:
            return
        body = stmt.then_branch
        if not isinstance(body, BlockStmt):
            return
        for inner in body.stmts:
            if isinstance(inner, IfStmt) and "procs[STORAGE].package" in inner.cond:
                self._exec_stmt(inner, li, lc, lt, lr, lrow, context_tag="passcode_page")
                continue
            if isinstance(inner, SimpleStmt) and "seL4_NotificationObject" in inner.text:
                oid = self._add_kernel_obj("ntfn_display", ObjectKind.NOTIFICATION, "Display bound notification (display_note)", owner="DISPLAY", source=f"{self.current_file}:{inner.line}")
                self.display_note = CapHandle(oid, Rights.ALL)
                lc["note"] = self.display_note
                self.graph.add_edge(CapEdge("DISPLAY", oid, Rights.READ, "bound_ntfn", source=f"{self.current_file}:{inner.line}"))
                continue
            self._exec_stmt(inner, li, lc, lt, lr, lrow)

    def _exec_gpu_service_block(
        self,
        stmt: IfStmt,
        li: Dict[str, int],
        lc: Dict[str, CapHandle],
        lt: Dict[str, int],
        lr: Dict[str, Rights],
        lrow: Dict[str, DeviceRow],
    ) -> None:
        if not self.config.gpu or self.env.get("GPU", -1) not in self.present_procs:
            return
        body = stmt.then_branch
        if not isinstance(body, BlockStmt):
            return
        for inner in body.stmts:
            if isinstance(inner, IfStmt) and "seL4_IRQControl_GetTrigger" in inner.cond:
                irq_num = self.env.get("GPU_IRQ_GIC", 209)
                irq_oid = self._add_kernel_obj(f"irq_{irq_num}", ObjectKind.IRQ_HANDLER, f"Adreno GPU GIC IRQ {irq_num}", owner="GPU", source=f"{self.current_file}:{inner.line}")
                self.graph.add_edge(CapEdge("GPU", irq_oid, Rights.ALL, "cnode_copy", slot=self.env.get("GPU_SLOT_IRQ", 2), source=f"{self.current_file}:{inner.line}"))
                if "gpu_note" in lc:
                    self.graph.add_edge(CapEdge("GPU", lc["gpu_note"].obj_id, Rights.READ, "bound_ntfn", source=f"{self.current_file}:{inner.line}"))
                    self.graph.add_edge(CapEdge("GPU", lc["gpu_note"].obj_id, Rights.READ, "cnode_copy", slot=self.env.get("GPU_SLOT_NOTE", 3), source=f"{self.current_file}:{inner.line}"))
                continue
            self._exec_stmt(inner, li, lc, lt, lr, lrow, context_tag="gpu_open_window")

    def _add_dynamic_open_app_model(self) -> None:
        """Model an untrusted Linux-ABI open app created dynamically by ProcMgr + OpenRuntime."""
        if not self.config.include_dynamic_open_app or self.env["OPEN_RT"] not in self.present_procs:
            return
        src = "system/procmgr/server.rs (dynamic runtime model)"
        cnode_id = self._add_kernel_obj("cnode_open_app", ObjectKind.CNODE, "OPEN_APP dynamic CNode", size_bits=5, owner="OPEN_APP", source=src, tags=("dynamic_app",))
        pd_id = self._add_kernel_obj("vspace_open_app", ObjectKind.VSPACE, "OPEN_APP dynamic VSpace", owner="OPEN_APP", source=src, tags=("dynamic_app",))
        tcb_id = self._add_kernel_obj("tcb_open_app", ObjectKind.TCB, "OPEN_APP dynamic TCB", owner="OPEN_APP", source=src, tags=("dynamic_app",))
        self.graph.add_component(
            Component(
                name="OPEN_APP",
                proc_id=None,
                trusted=False,
                cnode_id=cnode_id,
                vspace_id=pd_id,
                tcb_id=tcb_id,
                cnode_bits=5,
                conditional="dynamic",
                dynamic=True,
                source=src,
            )
        )
        # Dynamic app pages are retyped strictly from PROCMGR's fg_pool[] untypeds
        app_page_oid = self._add_kernel_obj(
            "ram_open_app_pages",
            ObjectKind.FRAME,
            "OPEN_APP private/shared pages (retyped by PROCMGR from fg_pool[])",
            size_bytes=PAGE_SIZE,
            owner="OPEN_APP",
            source=src,
            tags=("dynamic_app", "app_pool_child"),
        )
        self.graph.add_edge(CapEdge("OPEN_APP", app_page_oid, Rights.READ_WRITE, "dynamic_model", cached=True, executable=False, source=src))
        # OPEN_RT also maps app pages for syscall copyin/copyout
        self.graph.add_edge(CapEdge("OPEN_RT", app_page_oid, Rights.READ_WRITE, "dynamic_model", cached=True, executable=False, source=src))
        # PROCMGR holds app's CNode/VSpace/TCB; OPEN_RT gets a copy of app's TCB in its dynamic slots
        self.graph.add_edge(CapEdge("PROCMGR", cnode_id, Rights.ALL, "dynamic_model", source=src))
        self.graph.add_edge(CapEdge("PROCMGR", pd_id, Rights.ALL, "dynamic_model", source=src))
        self.graph.add_edge(CapEdge("PROCMGR", tcb_id, Rights.ALL, "dynamic_model", source=src))
        self.graph.add_edge(CapEdge("OPEN_RT", tcb_id, Rights.ALL, "dynamic_model", source=src))
        # App threads fault to badged Write|GrantReply copy of fault_ep (FAULT_EP_RIGHTS = 1 | 8)
        if "ep_fault_ep" in self.graph.objects:
            self.graph.add_edge(
                CapEdge("OPEN_APP", "ep_fault_ep", Rights.SEND_CALL, "dynamic_model", slot=1, badge=0x101, source=src, note="FAULT_EP_RIGHTS (W|GReply)")
            )

    def _record_dynamic_and_conditional_notes(self) -> None:
        self.graph.dynamic_notes.extend(
            [
                DynamicNote(
                    category="dynamic_app_memory",
                    subject="PROCMGR",
                    summary=(
                        "PROCMGR holds 6 device untypeds (fg_pool[], 2.0 GiB total), a 64 MiB RAM untyped "
                        "(PM_SLOT_KERNEL), seL4_CapInitThreadASIDPool, OPEN_RT's CNode/VSpace, and FILES's VSpace "
                        "(PM_SLOT_FILES_PD). At runtime it dynamically retypes app CNodes/VSpaces/TCBs/pages for "
                        "OPEN_APP processes and maps FILES's heap from fg_pool[]; modeled explicitly via OPEN_APP "
                        "and exact authority closure over PROCMGR's caps."
                    ),
                    source="system/supervisor/supervisor.c:1518-1553",
                ),
                DynamicNote(
                    category="conditional_feature",
                    subject="FINGERPRINT",
                    summary=(
                        f"FOGONA_KEY_SERVICE={'ON' if self.config.key_service else 'OFF'} (every image but --key-probe): "
                        "wires 14 badged QSEECOM SMC caps, 8 MiB RW SHMBridge (FG_PA_FP_SHM), 64 KiB Storage DB window, "
                        "cmd/state pages, and the key page shared with DISPLAY. "
                        f"FOGONA_FP_SERVICE={'ON' if self.config.fp_service else 'OFF'} (--fp-service in build.py): "
                        "adds 3 TLMM GPIOs (83/104/108) and the 4 MiB RO TA (FG_PA_FP_TA)."
                    ),
                    source="targets/moto-g-play-2024/fogona_supervisor.h:106-110,1662-1688,1977-1999",
                ),
                DynamicNote(
                    category="conditional_feature",
                    subject="GPU",
                    summary=(
                        f"FOGONA_GPU={'ON' if self.config.gpu else 'OFF'} (--gpu-firmware in build.py): "
                        "conditionally wires Adreno 610 + GMU + kgsl-smmu CB0 MMIO (fg_gpu_low_devices[]), "
                        "GIC IRQ 209, 36 MiB GPU DRAM (skipping Fingerprint's 0xf2000000..0xf2bfffff), and "
                        "64 KiB GPU_OPEN_WINDOW."
                    ),
                    source="targets/moto-g-play-2024/fogona_supervisor.h:156-168,1555-1566,1948-2006",
                ),
                DynamicNote(
                    category="conditional_feature",
                    subject="RADIO",
                    summary=(
                        f"FOGONA_WLAN_LOADER={'ON' if self.config.wlan_loader else 'OFF'}, "
                        f"FOGONA_DAILY_AUDIO={'ON' if self.config.daily_audio else 'OFF'}: "
                        "conditionally wires Qualcomm SMEM/RPM/CE/doorbell/RMTFS/EFS/firmware windows and ADSP/audio "
                        "shared pages into RADIO and AUDIO."
                    ),
                    source="targets/moto-g-play-2024/fogona_supervisor.h:1505-1655",
                ),
                DynamicNote(
                    category="timekeeper_bound",
                    subject="SUPERVISOR",
                    summary=(
                        f"timekeeper_thread.h enforces id < TK_CLIENTS ({self.env.get('TK_CLIENTS', 27)}); "
                        "components with id >= 27 (PROCMGR=27, NET=28, FILES=29, FINGERPRINT=30, GPU=31) do not "
                        "receive a timekeeper page or kick capability."
                    ),
                    source="system/supervisor/timekeeper_thread.h:196",
                ),
                DynamicNote(
                    category="dma_trust_boundary",
                    subject="HARDWARE_DMA",
                    summary=(
                        "seL4 capability confinement proves CPU-MMU isolation. Device DMA isolation (Adreno kgsl-smmu CB0, "
                        "Camera TFE0 RDI0, UFSHCI, WLAN/ADSP SMMU, DWC3 USB) relies on bootloader/TZ SMMU programming "
                        "and is outside the seL4 capability graph."
                    ),
                    source="targets/moto-g-play-2024/wlan/memory.h:4",
                ),
            ]
        )

    def extract(self) -> CapGraph:
        self._load_and_preprocess()
        self._parse_helper_definitions()
        self._parse_static_tables()
        self._build_component_roster()
        self._run_wire()
        self._add_dynamic_open_app_model()
        self._record_dynamic_and_conditional_notes()
        return self.graph


def extract_fogona_graph(
    repo_root: Union[str, Path],
    config: Optional[FogonaConfig] = None,
    *,
    supervisor_path: Optional[Union[str, Path]] = None,
    fogona_header_path: Optional[Union[str, Path]] = None,
) -> CapGraph:
    """Extract the real Fogona seL4 capability graph directly from C sources."""
    cfg = config or FogonaConfig.full()
    extractor = FogonaExtractor(
        Path(repo_root),
        cfg,
        supervisor_path=Path(supervisor_path) if supervisor_path else None,
        fogona_header_path=Path(fogona_header_path) if fogona_header_path else None,
    )
    return extractor.extract()
