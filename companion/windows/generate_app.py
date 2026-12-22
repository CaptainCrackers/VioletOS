"""Generate a Violet Python app using local Ollama inference and package it safely."""
from __future__ import annotations

import argparse
import ast
import json
import os
from pathlib import Path
import sys
import tempfile
from urllib.request import build_opener, HTTPRedirectHandler, ProxyHandler, Request

from build_python import build

MAX_RESPONSE = 512 * 1024
MAX_SOURCE = 128 * 1024
BASE_URL = "http://127.0.0.1:11434"
SYSTEM = """Create a single self-contained Python 3 app for VioletOS. Return JSON with exactly one string field, main_py, containing the complete Python source. Do not use Markdown. No third-party dependencies, host APIs, network calls or shell commands. The guest is a 720x1600 touchscreen with the `violet` module. Use `screen = violet.Screen()`, `violet.rgb(r,g,b)`, `screen.fill(color)`, `screen.rect(x,y,w,h,color,radius=0)`, `screen.circle(cx,cy,r,color)`, `screen.line(x0,y0,x1,y1,color,width=4)`, `screen.text(x,y,s,size=40,color=color,bold=False)`, `screen.text_center(x,y,w,s,size=40,color=color,bold=False)`, `screen.show()`; `for event in violet.events():` receives touch events with event.down, event.x, event.y. Redraw on touch and leave the event loop running. Keep the UI readable and use only guest Python standard library and violet."""


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def request(path: str, payload: dict) -> dict:
    data = json.dumps(payload).encode("utf-8")
    opener = build_opener(ProxyHandler({}), NoRedirect())
    with opener.open(Request(BASE_URL + path, data=data, headers={"Content-Type": "application/json"}), timeout=240) as reply:
        contents = reply.read(MAX_RESPONSE + 1)
    if len(contents) > MAX_RESPONSE:
        raise ValueError("Local model response exceeds the size limit")
    result = json.loads(contents)
    if not isinstance(result, dict):
        raise ValueError("Invalid local model response")
    return result


def generate(model: str, prompt: str) -> str:
    if not model.strip() or not prompt.strip() or len(prompt) > 8000:
        raise ValueError("Choose an Ollama model and describe the app in at most 8000 characters")
    metadata = request("/api/show", {"model": model})
    if (metadata.get("remote_host") or metadata.get("remote_model") or
            not isinstance(metadata.get("model_info"), dict) or not metadata["model_info"]):
        raise ValueError("App generation requires a model with local weights")
    response = request("/api/chat", {"model": model, "stream": False, "think": False,
        "format": {"type": "object", "properties": {"main_py": {"type": "string"}},
                   "required": ["main_py"], "additionalProperties": False},
        "messages": [{"role": "system", "content": SYSTEM}, {"role": "user", "content": prompt}],
        "options": {"temperature": 0.2, "num_predict": 4096}})
    message = response.get("message", {})
    if not response.get("done") or message.get("tool_calls"):
        raise ValueError("Local model did not return a complete tool-free app")
    document = json.loads(message.get("content", ""))
    if not isinstance(document, dict) or set(document) != {"main_py"} or not isinstance(document["main_py"], str):
        raise ValueError("Local model returned invalid app source JSON")
    return document["main_py"]


def package_source(source: str, output: Path) -> Path:
    if not source.strip() or len(source.encode("utf-8")) > MAX_SOURCE:
        raise ValueError("Generated app is empty or exceeds the source size limit")
    ast.parse(source, filename="main.py")
    output = output.resolve()
    if output.suffix.lower() != ".vbdl":
        raise ValueError("Choose a .vbdl output file")
    source_dir = output.with_suffix(".source")
    if output.exists() or source_dir.exists():
        raise FileExistsError("Choose a new package name to preserve previous generated apps")
    output.parent.mkdir(parents=True, exist_ok=True)
    # Model output only becomes a fixed source filename. Never run it on the host.
    with tempfile.TemporaryDirectory(dir=output.parent) as workspace:
        stage = Path(workspace) / "source"
        stage.mkdir()
        (stage / "main.py").write_text(source, encoding="utf-8")
        staged_package = build(stage, Path(workspace) / "app.vbdl", bundle=True)
        stage.rename(source_dir)
        # Windows rename and POSIX hard-link both publish without overwriting.
        if os.name == "nt":
            staged_package.rename(output)
        else:
            os.link(staged_package, output)
    return output


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--model", required=True)
    args = parser.parse_args()
    prompt = sys.stdin.read(8001)
    print(package_source(generate(args.model, prompt), args.output))


if __name__ == "__main__":
    main()
