#!/usr/bin/env bash
# Violet voice server Python environment (VAD, ASR, Smart-Turn, Phonon TTS):
#   companion/mac/voice/setup.sh     creates build/voice-env and downloads voice models
# Models go to the Hugging Face cache (~/.cache/huggingface).
# Optional ChatGPT mode uses Codex CLI (`codex login`) and Node; Violet Agent bundles both.
# Run from a checkout without the app, it uses `node` on PATH or VIOLET_NODE_BIN.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
env="${VOICE_ENV:-$repo/build/voice-env}"
python="${VOICE_PYTHON:-${ROSE_PYTHON:-$(command -v python3.12 || true)}}"
# Never cache bytecode in the signed application. Keep setup isolated from user site packages.
export PYTHONDONTWRITEBYTECODE=1 PYTHONNOUSERSITE=1
unset PYTHONHOME PYTHONPATH
progress_path="${VIOLET_MODEL_PROGRESS_PATH:-}"
child_pid=""

emit_progress() {
  [[ -n "$progress_path" ]] || return 0
  local phase="$1" title="$2" detail="$3" step="$4" error_msg="${5:-}" error_code="${6:-}"
  "$python" -B - "$progress_path" "$phase" "$title" "$detail" "$step" "$error_msg" "$error_code" <<'PY' 2>/dev/null || true
import json, sys, time
from pathlib import Path
path = Path(sys.argv[1])
payload = {
    "phase": sys.argv[2],
    "title": sys.argv[3],
    "detail": sys.argv[4],
    "step": int(sys.argv[5]),
    "stages": 3,
    "timestamp": time.time(),
}
if sys.argv[6]:
    payload["error"] = sys.argv[6]
if sys.argv[7]:
    payload["errorCode"] = sys.argv[7]
path.parent.mkdir(parents=True, exist_ok=True)
tmp = path.with_suffix(path.suffix + ".tmp")
tmp.write_text(json.dumps(payload), encoding="utf-8")
tmp.replace(path)
PY
}

on_cancel() {
  if [[ -n "$child_pid" ]] && kill -0 "$child_pid" 2>/dev/null; then
    kill -TERM "$child_pid" 2>/dev/null || true
    wait "$child_pid" 2>/dev/null || true
  fi
  emit_progress "cancelled" "Voice model setup cancelled" "Download stopped. Retry to resume from cached files." 1 "" "cancelled"
  exit 130
}

trap on_cancel TERM INT

run_step() {
  "$@" &
  child_pid=$!
  wait "$child_pid"
  local rc=$?
  child_pid=""
  return "$rc"
}

label="Speech"
[[ "${VIOLET_ENVIRONMENT_ONLY:-}" == "1" ]] && label="Inkling"
if [[ ! -x "$python" ]]; then
  echo "Speech runtime missing. Update Violet and retry." >&2
  exit 1
fi

# venv preserves existing interpreter aliases, even stale links into a moved app.
# Recreate only those links when switching to the signed Speech helper, keeping packages.
if [[ "$python" == */python-speech && -f "$env/pyvenv.cfg" && ! "$env/bin/python" -ef "$python" ]]; then
  for alias in python python3 python3.12 python-speech; do
    if [[ -L "$env/bin/$alias" ]]; then
      unlink "$env/bin/$alias"
    fi
  done
fi

# A cancelled venv creation may leave a valid interpreter without pip.
if [[ ! -x "$env/bin/python" ]] || ! "$env/bin/python" -B -m pip --version >/dev/null 2>&1; then
  emit_progress "preparing" "Preparing $label" "Setting up the local Python tools…" 1
  run_step "$python" -B -m venv "$env"
fi

emit_progress "installing" "Installing $label" "Installing the Python packages…" 1
run_step "$env/bin/python" -B -m pip install --disable-pip-version-check --only-binary=:all: -q -r "$here/requirements.txt"

# Detect native extension loading failures before downloading models or marking Speech ready.
run_step "$env/bin/python" -B -c 'import mlx.core, numpy, soundfile, cryptography.hazmat.bindings._rust'
if [[ "${VIOLET_ENVIRONMENT_ONLY:-}" == "1" ]]; then
  # Inkling without Voice: the environment, and none of the speech weights.
  echo "Violet Python environment ready: $env"
  exit 0
fi
run_step "$env/bin/python" -B "$here/violet_voice/download_models.py"
echo "Violet voice environment ready: $env"
