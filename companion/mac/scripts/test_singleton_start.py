#!/usr/bin/env python3
"""No singleton of the Mac app may need itself to be made.

`AppDelegate.shared` is the host model, made once at launch. While `HostModel.init` runs it reads other
singletons (`MacChat.shared`, `Emulator.shared`, ...). If making one of those reads `AppDelegate.shared`, the
launch waits on its own start and libdispatch ends the app ("trying to lock recursively"): every host test, the
typecheck and the Xcode build passed while the built app could not start. This reads the shipped sources and
holds each singleton to two rules:

  1. what makes it (its `static let` initialiser, its `init`, its stored properties' initial values, and the
     members of its own type those call) never reads `AppDelegate.shared`;
  2. the singletons do not make each other in a ring.

It reads text, not the compiled program: a read that happens through another type's method, a free function or
a callback set elsewhere is not seen. check_app_starts.py, which the build scripts run on the app they
built, is what proves the built app starts.
"""
import functools
import pathlib
import re
import unittest

SOURCES = pathlib.Path(__file__).resolve().parent.parent / "VioletAgent"
HOST = "AppDelegate"  # AppDelegate.shared is the host model: made first, and it may read any other singleton

# Code that runs later, never while the singleton is being made.
DEFERRED = re.compile(r"(\bTask(\.detached)?\s*(\([^(){}]*\))?|\.async(After\s*\([^{}]*\))?(\s*\([^(){}]*\))?)\s*$")
TYPE_DECL = re.compile(r"\b(?:class|struct|enum|actor|extension)\s+([A-Za-z_][\w.]*)[^{};]*$")
MEMBER = re.compile(r"\b(?:func\s+([A-Za-z_]\w*)|(?:lazy\s+)?var\s+([A-Za-z_]\w*))")
INIT = re.compile(r"(?:convenience\s+|required\s+|override\s+)*init[?!]?\s*[(<]")
STORED = re.compile(r"(?:static\s+)?(let|var)\s+([A-Za-z_]\w*)\b[^={\n]*=")
SHARED_READ = re.compile(r"\b([A-Z]\w*)\.shared\b")


def blank(source: str) -> str:
    """The source with comments and string literals replaced by spaces, every offset kept."""
    out, i, n = list(source), 0, len(source)

    def wipe(a: int, b: int) -> None:
        for k in range(a, b):
            if out[k] != "\n":
                out[k] = " "

    while i < n:
        two = source[i:i + 2]
        if two == "//":
            j = source.find("\n", i)
            j = n if j < 0 else j
            wipe(i, j)
            i = j
        elif two == "/*":
            depth, j = 1, i + 2
            while j < n and depth:
                if source[j:j + 2] == "/*":
                    depth, j = depth + 1, j + 2
                elif source[j:j + 2] == "*/":
                    depth, j = depth - 1, j + 2
                else:
                    j += 1
            wipe(i, j)
            i = j
        elif source[i] == '"' or (source[i] == "#" and re.match(r'#+"', source[i:])):
            hashes = len(source[i:]) - len(source[i:].lstrip("#"))
            start = i + hashes
            triple = source[start:start + 3] == '"""'
            close = ('"""' if triple else '"') + "#" * hashes
            j = start + (3 if triple else 1)
            while j < n and not source.startswith(close, j):
                if source[j] == "\\" and not hashes:
                    j += 1
                elif source[j] == "\n" and not triple:
                    break
                j += 1
            j = min(n, j + len(close))
            wipe(i, j)
            i = j
        else:
            i += 1
    return "".join(out)


def close_of(text: str, open_at: int) -> int:
    """The offset just past the bracket that closes the one at `open_at`."""
    depth = 0
    for k in range(open_at, len(text)):
        c = text[k]
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
            if depth == 0:
                return k + 1
    return len(text)


def expression_end(text: str, start: int) -> int:
    """Where the expression that starts at `start` ends: the first line end outside every bracket."""
    depth = 0
    for k in range(start, len(text)):
        c = text[k]
        if c in "([{":
            depth += 1
        elif c in ")]}":
            if depth == 0:
                return k
            depth -= 1
        elif c == "\n" and depth == 0:
            rest = text[k + 1:].lstrip()
            if not rest.startswith((".", "??", "?", ":", "||", "&&", "+")):
                return k
    return len(text)


class Type:
    def __init__(self, name: str):
        self.name = name
        self.making: list[tuple[str, int, int]] = []    # (file, start, end) of code that runs to make one
        self.members: dict[str, list[tuple[str, int, int]]] = {}
        self.singleton = False


def read_types(texts: dict[str, str]) -> dict[str, Type]:
    types: dict[str, Type] = {}
    for file, text in texts.items():
        # every type body: (name, the offset after its "{", the offset of its "}")
        bodies = []
        for m in re.finditer(r"\{", text):
            line_start = text.rfind("\n", 0, m.start()) + 1
            # a declaration may span lines: look back to the previous statement end
            head_start = max(text.rfind(c, 0, m.start()) for c in "{};") + 1
            decl = TYPE_DECL.search(text[min(head_start, line_start):m.start()])
            if decl and not re.search(r"\bfunc\b|\bvar\b|\blet\b|\bcase\b|\breturn\b|=", text[min(head_start, line_start):decl.start()]):
                bodies.append((decl.group(1).split(".")[-1], m.end(), close_of(text, m.start()) - 1))
        for name, start, end in bodies:
            t = types.setdefault(name, Type(name))
            depth, k = 0, start
            while k < end:
                c = text[k]
                if c in "([{":
                    depth += 1
                elif c in ")]}":
                    depth -= 1
                elif depth == 0 and (k == start or not (text[k - 1].isalnum() or text[k - 1] in "_.")):
                    if INIT.match(text, k, end):
                        brace = text.find("{", k, end)
                        if brace >= 0:
                            stop = close_of(text, brace)
                            t.making.append((file, brace, stop))
                            k = stop
                            continue
                    stored = STORED.match(text, k, end)
                    before = text[text.rfind("\n", 0, k) + 1:k].split()
                    if stored and not (before and before[-1] == "lazy"):
                        is_static = text.startswith("static", k)
                        value = stored.end()
                        stop = expression_end(text, value)
                        if is_static:
                            if stored.group(2) == "shared":
                                t.singleton = True
                                t.making.append((file, value, stop))
                            else:
                                types.setdefault(f"{name}.{stored.group(2)}", Type(f"{name}.{stored.group(2)}")).making.append((file, value, stop))
                        else:
                            t.making.append((file, value, stop))
                        k = stop
                        continue
                    member = MEMBER.match(text, k, end)
                    line = text[k:min(end, text.find("\n", k) % (len(text) + 1))] if member else ""
                    if member and (member.group(1) or "{" in line or "=" in line):
                        brace = text.find("{", k, end)
                        eq = line.find("=")
                        eq = k + eq if eq >= 0 and (line.find("{") < 0 or eq < line.find("{")) else -1
                        if member.group(2) and eq >= 0:  # lazy var x = ...
                            stop = expression_end(text, eq + 1)
                            t.members.setdefault(member.group(2), []).append((file, eq + 1, stop))
                            k = stop
                            continue
                        if brace >= 0:
                            stop = close_of(text, brace)
                            t.members.setdefault(member.group(1) or member.group(2), []).append((file, brace, stop))
                            k = stop
                            continue
                k += 1
    return types


def deferred(text: str, start: int, at: int) -> bool:
    """Whether the code at `at` lies in a block (opened after `start`) that runs later."""
    opens = []
    for k in range(start, at):
        c = text[k]
        if c == "{":
            opens.append(k)
        elif c == "}" and opens:
            opens.pop()
    return any(DEFERRED.search(text[max(start, o - 200):o]) for o in opens)


def reads(texts: dict[str, str], t: Type) -> dict[str, str]:
    """The singletons read while one `t` is made: name -> where the first read is, for the message."""
    found: dict[str, str] = {}
    todo, seen = list(t.making), set()
    while todo:
        span = todo.pop()
        if span in seen:
            continue
        seen.add(span)
        file, start, end = span
        text = texts[file]
        for m in SHARED_READ.finditer(text, start, end):
            if not deferred(text, start, m.start()):
                found.setdefault(m.group(1), f"{file}:{text.count(chr(10), 0, m.start()) + 1}")
        body = text[start:end]
        for name, spans in t.members.items():
            for m in re.finditer(rf"(?<![\w.]){re.escape(name)}\b|\bself\.{re.escape(name)}\b", body):
                if not deferred(text, start, start + m.start()):
                    todo.extend(spans)
                    break
    return found


def problems(texts: dict[str, str]) -> list[str]:
    texts = {name: blank(text) for name, text in texts.items()}
    types = read_types(texts)
    owner = {name: t for name, t in types.items() if t.singleton}
    out = []
    # 1. a static value of any name whose initialiser reads the host model
    for name, t in types.items():
        if "." in name:
            for file, start, end in t.making:
                m = re.search(rf"\b{HOST}\.shared\b", texts[file][start:end])
                if m and not deferred(texts[file], start, start + m.start()):
                    out.append(f"{name} is made from {HOST}.shared ({file}:{texts[file].count(chr(10), 0, start) + 1})")
    graph = {name: reads(texts, t) for name, t in owner.items() if name != HOST}
    for name, found in graph.items():
        if HOST in found:
            out.append(f"making {name}.shared reads {HOST}.shared ({found[HOST]}): the host model reads singletons while it is made")
    # 2. a ring among the others
    def walk(name: str, path: list[str]) -> None:
        for nxt, where in graph.get(name, {}).items():
            if nxt == path[0]:
                ring = " -> ".join(f"{p}.shared" for p in path + [nxt])
                if min(path) == path[0]:
                    out.append(f"singletons make each other in a ring: {ring} ({where})")
            elif nxt in graph and nxt not in path:
                walk(nxt, path + [nxt])
    for name in graph:
        walk(name, [name])
    return sorted(set(out))


def shipped() -> dict[str, str]:
    return dict(_shipped())


@functools.lru_cache(maxsize=None)
def _shipped() -> tuple:
    return tuple(_read().items())


def _read() -> dict[str, str]:
    return {str(p.relative_to(SOURCES)): p.read_text(encoding="utf-8") for p in sorted(SOURCES.rglob("*.swift"))}


class SingletonStart(unittest.TestCase):
    def test_shipped_singletons_do_not_need_themselves(self):
        texts = shipped()
        types = read_types({n: blank(t) for n, t in texts.items()})
        made = {n for n, t in types.items() if t.singleton}
        # the reader found the singletons this is about, with the code that makes them
        for name in ("AppDelegate", "MacChat", "Emulator", "Shield", "HermeticToolchain"):
            self.assertIn(name, made)
        for name in ("MacChat", "Emulator", "HostModel"):
            self.assertTrue(types[name].making, name)
        self.assertEqual(problems(texts), [])

    def test_the_launch_crash_is_seen(self):
        # as shipped at cc5bf071: MacChat.shared made from the host model, which reads MacChat.shared in its init
        texts = shipped()
        chat = texts["MacChat.swift"]
        fixed = re.search(r"    static let shared: MacChat = \{.*?\n    \}\(\)\n", chat, re.S)
        self.assertIsNotNone(fixed)
        texts["MacChat.swift"] = chat.replace(fixed.group(0), (
            "    static let shared = MacChat(codexHome: AppDelegate.shared.codexHome,\n"
            '                                workspace: AppDelegate.shared.support.appendingPathComponent("mac-chat"))\n'))
        self.assertTrue(any("MacChat.shared reads AppDelegate.shared" in p for p in problems(texts)), problems(texts))

    def test_each_form_is_seen(self):
        base = "final class AppDelegate { static let shared = HostModel() }\nfinal class HostModel { init() { _ = A.shared } }\n"
        cases = {
            "in init": "final class A { static let shared = A()\n init() { _ = AppDelegate.shared.x } }",
            "in a stored property": "final class A { static let shared = A()\n let home = AppDelegate.shared.home\n init() {} }",
            "through its own method": "final class A { static let shared = A()\n init() { load() }\n func load() { _ = AppDelegate.shared } }",
            "through its own property": "final class A { static let shared = A()\n init() { _ = place }\n var place: Int { AppDelegate.shared.n } }",
            "in an extension": "final class A { static let shared = A()\n init() { load() } }\nextension A { func load() { _ = AppDelegate.shared } }",
            "made on first use": "final class A { static let shared = A()\n lazy var tools = Tools(home: AppDelegate.shared.home)\n init() { _ = tools } }",
            "another static": "enum Paths { static let chat = AppDelegate.shared.support }",
        }
        for what, source in cases.items():
            self.assertTrue(problems({"a.swift": base + source}), what)
        ring = ("final class A { static let shared = A()\n init() { _ = B.shared } }\n"
                "final class B { static let shared = B()\n init() { start() }\n func start() { _ = A.shared } }")
        self.assertTrue(any("ring" in p for p in problems({"a.swift": base + ring})))

    def test_what_runs_later_is_allowed(self):
        base = "final class AppDelegate { static let shared = HostModel() }\n"
        allowed = {
            "a task": "final class A { static let shared = A()\n init() { Task { @MainActor in _ = AppDelegate.shared } } }",
            "the next main turn": "final class A { static let shared = A()\n init() { DispatchQueue.main.async { [weak self] in _ = AppDelegate.shared } } }",
            "a method init does not call": "final class A { static let shared = A()\n init() {}\n func later() { _ = AppDelegate.shared } }",
            "a comment or a string": 'final class A { static let shared = A()\n init() { log("AppDelegate.shared") /* AppDelegate.shared */ } }',
        }
        for what, source in allowed.items():
            self.assertEqual(problems({"a.swift": base + source}), [], what)


if __name__ == "__main__":
    unittest.main()
