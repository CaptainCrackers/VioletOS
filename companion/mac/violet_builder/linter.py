"""Pre-flight static linter, parser, and auto-fixer for generated Python and Rust apps."""
from __future__ import annotations

import ast
import json
import re
from dataclasses import dataclass


@dataclass
class ParsedOutput:
    name: str
    title: str
    lang: str
    caps: list[str]
    code: str


_FENCE_RE = re.compile(r"```([a-zA-Z0-9_-]*)\n(.*?)```", re.DOTALL)
_SLUG_RE = re.compile(r"[^a-z0-9_-]+")


def sanitize_name(raw: str, fallback: str = "app") -> str:
    slug = _SLUG_RE.sub("", (raw or "").lower().replace(" ", "-"))[:12].strip("-_")
    return slug or fallback[:12]


def parse_model_output(text: str, default_lang: str, fallback_name: str = "app", fallback_title: str = "App") -> ParsedOutput:
    """Extract META JSON + CODE block from a single-shot Inkling response."""
    blocks = _FENCE_RE.findall(text or "")
    meta: dict = {}
    code = ""
    lang = default_lang

    for tag, body in blocks:
        t = tag.strip().lower()
        b = body.strip()
        if t == "json" and not meta:
            try:
                parsed = json.loads(b)
                if isinstance(parsed, dict):
                    meta = parsed
            except ValueError:
                pass
        elif t in ("python", "py"):
            code = b
            lang = "python"
        elif t in ("rust", "rs"):
            code = b
            lang = "rust"
        elif not code and ("import violet" in b or "def " in b or "fn main" in b):
            code = b
            if "fn main" in b:
                lang = "rust"
            elif "import violet" in b or "ui.run(" in b:
                lang = "python"

    # Fallback if model emitted raw code without fences
    if not code and text:
        stripped = text.strip()
        if "fn main" in stripped:
            code = stripped
            lang = "rust"
        elif "import violet" in stripped or "ui.run(" in stripped:
            code = stripped
            lang = "python"

    name = sanitize_name(str(meta.get("name") or fallback_name), fallback_name)
    title = str(meta.get("title") or fallback_title).strip() or fallback_title
    raw_caps = meta.get("caps") or []
    caps = [str(c).strip() for c in raw_caps if str(c).strip() in ("net", "mic", "camera", "audio-out", "bluetooth")]
    return ParsedOutput(name=name, title=title, lang=lang, caps=caps, code=code)


def lint_and_fix_python(code: str, caps: list[str]) -> tuple[str, list[str], str | None]:
    """Deterministically fix common Inkling Python slips before spawning build_python."""
    if not code.strip():
        return code, caps, "Empty Python source"

    fixed = code.strip() + "\n"

    # 1. The look comes from studio (inlined into the app by ./build, so it works whatever violet.py the
    #    phone has). Code written for violet.ui moves onto it; `import violet` stays for https_request, beep.
    fixed = _onto_studio(fixed)
    has_import_violet = bool(re.search(r"(?m)^\s*import\s+violet\b", fixed))
    has_studio = bool(re.search(r"(?m)^\s*from\s+studio\s+import\b", fixed))
    uses_studio = bool(re.search(r"\bui\.|\bJournal\(", fixed))
    header = ""
    if not has_import_violet:
        header += "import violet\n"
    if uses_studio and not has_studio:
        header += "from studio import ui, Journal\n"
    if header:
        fixed = re.sub(r"^#!/bin/python3\s*\n", "", fixed)
        fixed = _after_preamble(fixed, header)

    if not fixed.startswith("#!/bin/python3"):
        fixed = "#!/bin/python3\n" + fixed

    # 2. Auto-detect required capabilities
    caps_out = list(dict.fromkeys(caps))
    if "https_request" in fixed and "net" not in caps_out:
        caps_out.append("net")
    if ("violet.beep(" in fixed or "violet.play(" in fixed) and "audio-out" not in caps_out:
        caps_out.append("audio-out")

    # 3. Fast AST syntax validation
    try:
        compile(fixed, "main.py", "exec")   # also catches a misplaced `from __future__`
    except SyntaxError as exc:
        return fixed, caps_out, f"SyntaxError at line {exc.lineno}: {exc.msg}"

    return fixed, caps_out, None


_STUDIO_NAMES = {"ui", "Journal", "GROUND", "TILE", "TILE_DOWN", "INK", "SOFT", "FAINT", "KEY", "BACKGROUND",
                 "PANEL", "MUTED", "ACCENT", "GREEN", "RED", "BLACK", "WHITE", "rgb"}


def _after_preamble(code: str, header: str) -> str:
    """Put header lines after a module docstring and `from __future__` imports, which must come first."""
    try:
        body = ast.parse(code).body
    except SyntaxError:
        return header + "\n" + code
    i = 0
    if body and isinstance(body[0], ast.Expr) and isinstance(getattr(body[0], "value", None), ast.Constant) \
            and isinstance(body[0].value.value, str):
        i = 1
    while i < len(body) and isinstance(body[i], ast.ImportFrom) and body[i].module == "__future__":
        i += 1
    if i == 0:
        return header + "\n" + code
    lines = code.splitlines(keepends=True)
    end = body[i - 1].end_lineno
    return "".join(lines[:end]) + header + "".join(lines[end:])


def _onto_studio(code: str) -> str:
    """Rewrite violet.ui code to the studio module: the same widgets in Violet's look."""
    try:
        tree = ast.parse(code)
    except SyntaxError:
        tree = None
    if tree is not None:
        lines = code.splitlines(keepends=True)
        # whole statements, however many lines they take; from the end so line numbers hold
        for node in sorted((n for n in tree.body if isinstance(n, ast.ImportFrom) and n.module == "violet"
                            and not n.level), key=lambda n: -n.lineno):
            names = [a.name + (f" as {a.asname}" if a.asname else "") for a in node.names]
            ours = [n for n in names if n.split(" as ")[0] in _STUDIO_NAMES]
            rest = [n for n in names if n not in ours]
            if not any(n.split(" as ")[0] in ("ui", "Journal") for n in ours):
                continue
            first, last = node.lineno - 1, node.end_lineno - 1
            if node.col_offset != 0 or lines[first][:node.col_offset].strip() or \
                    lines[last].rstrip("\r\n")[node.end_col_offset:].strip(" ;"):
                continue            # shares a line with other code: leave it
            new = ([f"from violet import {', '.join(rest)}\n"] if rest else []) + [f"from studio import {', '.join(ours)}\n"]
            lines[first:last + 1] = new
        code = "".join(lines)
    if re.search(r"\bviolet\.(ui|Journal)\b", code):
        code = re.sub(r"\bviolet\.(ui|Journal)\b", r"\1", code)
        if not re.search(r"(?m)^\s*from\s+studio\s+import\b", code):
            code = re.sub(r"(?m)^(import\s+violet\b.*)$", r"\1\nfrom studio import ui, Journal", code, count=1)
    return code


def lint_and_fix_rust(code: str, caps: list[str]) -> tuple[str, list[str], str | None]:
    """Deterministically validate and fix common Rust slips before spawning cargo."""
    if not code.strip():
        return code, caps, "Empty Rust source"

    fixed = code.strip() + "\n"
    if "fn main" not in fixed:
        return fixed, caps, "Missing fn main() in Rust source"

    caps_out = list(dict.fromkeys(caps))
    if ("violet::http" in fixed or "http::get" in fixed or "http::post" in fixed) and "net" not in caps_out:
        caps_out.append("net")

    return fixed, caps_out, None


def route_language(request: str) -> str:
    """Choose Python (fastest) by default, or Rust when requested / needed for 60fps games/BLE/camera."""
    low = request.lower()
    if re.search(r"\brust\b", low):
        return "rust"
    if re.search(r"\bpython\b", low):
        return "python"
    if any(k in low for k in ("60fps", "60 fps", "bluetooth", "ble ", "camera", "snake", "pong", "breakout", "arcade")):
        return "rust"
    return "python"
