"""A stand-in for `codex app-server` as the voice bridge drives it. No account, network or model.

$FAKE_CODEX_DIR/state.json steers it and is read again for every request, so a test can change the account or
the model list under a running session. Every request it receives is added to $FAKE_CODEX_DIR/calls.jsonl.
"""
import json
import os
import signal
import sys
import time
from pathlib import Path

DIR = Path(os.environ["FAKE_CODEX_DIR"])


def state():
    return json.loads((DIR / "state.json").read_text())


def send(**message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


def note(method, params):
    with open(DIR / "calls.jsonl", "a") as f:
        f.write(json.dumps({"method": method, "params": params}) + "\n")


class Server:
    thread = "thread-" + str(os.getpid())
    turns = 0
    active = None

    def event(self, method, **params):
        send(method=method, params={"threadId": self.thread, **params})

    def end(self, status, error=None):
        turn, self.active = self.active, None
        self.event("turn/completed", turn={"id": turn, "status": status, "error": error})

    def answer(self, rid, method, p):
        now = state()
        if now.get("die_on") == method:
            os.kill(os.getpid(), signal.SIGKILL)
        if now.get("hang_on") == method:
            return None
        if now.get("slow_on") == method:
            time.sleep(1)
        if method == "initialize":
            return {"userAgent": "fake"}
        if method == "account/read":
            return now["account"]
        if method == "model/list":
            pages = now["pages"]
            n = int(p.get("cursor") or 0)
            data = [m for m in pages[n] if p.get("includeHidden") or not m.get("hidden") or now.get("leak_hidden")]
            return {"data": data, "nextCursor": str(n + 1) if n + 1 < len(pages) else None}
        if method == "config/read":
            return {"config": now["config"]}
        if method == "permissionProfile/list":
            return {"data": [{"id": "violet_voice", "allowed": True}]}
        if method == "mcpServerStatus/list":
            return {"data": []}
        if method == "thread/start":
            return {"thread": {"id": self.thread}, "model": p["model"], "serviceTier": p["serviceTier"],
                    "activePermissionProfile": {"id": "violet_voice"}, "runtimeWorkspaceRoots": []}
        if method == "turn/steer":
            return {"turnId": self.active}
        if method == "turn/interrupt":
            send(id=rid, result={})
            self.end("interrupted")
            return None
        if method == "turn/start":
            self.start(rid, p, now)
            return None
        raise ValueError("unsupported " + method)

    def start(self, rid, p, now):
        plan = (now.get("turns") or [{}])[min(self.turns, len(now.get("turns") or [{}]) - 1)]
        self.turns += 1
        self.active = f"turn-{self.turns}-{os.getpid()}"  # never another process's
        settings = {"threadSettings": {"model": plan.get("configured"), "effort": p.get("effort")}}
        if plan.get("configured") and plan.get("early"):
            self.event("thread/settings/updated", **settings)
        send(id=rid, result={"turn": {"id": self.active}})
        self.event("turn/started", turn={"id": self.active})
        if plan.get("configured") and not plan.get("early"):
            self.event("thread/settings/updated", **settings)
        if plan.get("reroute"):
            self.event("model/rerouted", turnId=self.active, fromModel=p["model"], toModel=plan["reroute"],
                       reason="highRiskCyberActivity")
        self.event("item/agentMessage/delta", turnId=self.active, itemId="m", delta=plan.get("text", "Hello."))
        if plan.get("tool"):
            send(id="tool-1", method="item/tool/call", params={
                "threadId": self.thread, "turnId": self.active, "callId": "call-1", **plan["tool"]})
        elif plan.get("error"):
            self.end("failed", {"message": "PRIVATE provider detail", "codexErrorInfo": plan["error"]})
        elif not plan.get("hold"):
            self.event("item/completed", turnId=self.active,
                       item={"type": "agentMessage", "text": plan.get("text", "Hello."), "phase": "final_answer"})
            self.end("completed")


def main():
    if sys.argv[1:] == ["--version"]:
        print("codex-cli 0.169.0")
        return
    note("argv", sys.argv[1:])
    server = Server()
    for line in sys.stdin:
        request = json.loads(line)
        method = request.get("method")
        if method is None:  # the bridge answered a tool call
            note("tool result", request.get("result"))
            server.end("completed")
        elif "id" in request:
            note(method, request.get("params"))
            result = server.answer(request["id"], method, request.get("params") or {})
            if result is not None:
                send(id=request["id"], result=result)


if __name__ == "__main__":
    main()
