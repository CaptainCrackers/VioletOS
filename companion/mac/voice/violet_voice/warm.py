"""Load the shared speech models once, for the Mac itself (no phone's worker needed).

The Mac app runs this against the speech daemon's socket. The daemon keeps what it loads for every
later worker; this process only asks and leaves. Exit status 0: loaded. Anything else: not loaded,
and the reason is the one line on stderr (the daemon's own stderr has the detail).
"""
from __future__ import annotations

import sys

from .model_daemon import WorkerConnection
from .voice_identity import DEFAULT_VOICE


def warm(socket_path: str, voice: str = DEFAULT_VOICE, timeout: float = 30) -> None:
    connection = WorkerConnection.connect(socket_path, timeout=timeout)
    try:
        connection.call("load_listener")
        connection.call("load_voice", voice=voice)
    finally:
        connection.close()


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    if not args:
        print("usage: python -m violet_voice.warm SOCKET [VOICE]", file=sys.stderr)
        return 2
    try:
        warm(args[0], *args[1:2])
    except Exception as error:  # the app reads the status; the sentence is for its log
        print(f"speech models did not load: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
