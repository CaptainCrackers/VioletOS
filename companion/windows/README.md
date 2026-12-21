# Violet Agent for Windows (community alpha)

A native Windows companion for VioletOS, built with Rust and egui. The companion compiles the handset's existing cryptography and relay code directly so both peers use the same encrypted protocol. It remains a development build pending physical handset testing.

## Run the desktop application

Install Rust for Windows with a working C toolchain, then from the VioletOS repository root run:

```powershell
cargo run --locked --manifest-path companion/windows/Cargo.toml --features desktop --bin violet-desktop
```

For a standalone release build:

```powershell
cargo build --locked --release --manifest-path companion/windows/Cargo.toml --features desktop --bins
```

Open `companion/windows/target/release/violet-desktop.exe`.

- **Connection** — generate a QR invitation and scan it from Violet Agent on the phone, or paste an invitation displayed by the phone. The companion saves the peer and key with Windows DPAPI under `%LOCALAPPDATA%/Violet Agent Windows`.
- **Conversation** — start local Ollama or the optional OpenAI API provider to send and receive typed messages from either device. The echo test exercises the same protocol without calling an AI provider. OpenAI API mode sends conversation context to the API account and can incur usage charges.
- **History** — starting a new conversation archives the typed and transcribed voice turns under the current Windows user’s DPAPI protection. Browse previous conversations from the desktop History page or the CLI with `history` and `history CONVERSATION_ID`. Forgetting the handset clears its archives. Conversations retired before this feature was installed cannot be recovered.
- **Apps** — stop the chat companion, refresh the phone's app inventory, open or uninstall installed apps, and select an existing compatible ARM ELF or packaged Violet Python app. Uninstalling permanently removes that app and its data after confirmation. The companion checks the handset's reported architecture and Python capability, sends the program and waits for the matching receipt.

The relay is the official Chariot endpoint by default, with WebSocket and HTTP-polling fallback. After the paired handset offers direct candidates, the companion also negotiates the existing authenticated UDP path. App transfers and chat can use that path, with unacknowledged encrypted records returned to the relay on loss. Set `VIOLET_AGENT_STUN=off` to opt out of direct negotiation. The wire role is still `mac` for compatibility with existing handsets. Only one process may use each profile. An alternate development profile can be passed as `--profile DIRECTORY` to either executable.

## Build a portable Windows package

From the source checkout, run `python companion/windows/package_windows.py` on x64 Windows. The script builds the locked release executables, packages the required host tools, launchers and dependency license notices, and writes a ZIP and SHA-256 checksum under `companion/windows/target/distributions/`. Extract the ZIP and start `Violet Agent.cmd`. Python 3.12 and the optional setup launcher are required only for local voice. This is an unsigned community alpha package.

## Local AI

Start Ollama locally and have at least one model installed. Select it from the desktop provider menu or use `serve --ollama MODEL`. The companion connects only to the loopback Ollama API and does not download models.

## Phone apps and local AI

On the desktop Connection page, opt in to **Allow phone apps to use the local model**, then start local Ollama. The CLI equivalent is `serve --ollama MODEL --app-model`. Phone apps with the existing `llm` capability can request text, structured JSON, or images using the Violet SDK. Vision requests need a vision-capable installed Ollama model. Requests are isolated from chat history, use no tools, and never read files or retrieve external schemas. The companion validates returned JSON against the submitted schema, bounds uploads and concurrent requests, and cancels work when the app or phone disconnects. A new conversation request takes priority over background app inference. The cloud provider does not enable app-model access, and Ollama model metadata is checked before each request to prevent forwarding app data through remote model aliases.

The fixture in `test.ps1` exercises the encrypted app request protocol without AI inference. With an installed vision model, set `VIOLET_WINDOWS_OLLAMA_MODEL` to its name and run:

```powershell
cargo test --locked --manifest-path companion/windows/Cargo.toml local_ollama_app_schema_vision_smoke -- --ignored
```

## Local voice

Prepare the isolated English Whisper runtime and Windows speech synthesizer once:

```powershell
python -B companion/windows/prepare_voice.py
```

In the desktop companion, enable **local speech** and select a voice before starting a provider. The CLI equivalent is `serve --ollama MODEL --voice` or `serve --echo-test --voice`. Recognition and synthesis run locally. The selected AI provider determines where conversation text is processed.

Start voice on the handset. Sustained speech during a reply pauses playback, and a confirmed interruption stops the previous reply and cancels its active model request. Recognizable echoes are rejected and playback resumes.

The local model preloads in the background while the phone connects, avoiding a cold load when possible. Ollama replies stream directly to the phone and Windows conversation as they are generated. Speech phrases are queued before the full answer finishes. The prepared voice runtime includes Kokoro, a neural English voice running locally on CPU. Models are checksum-verified and remain loaded during the conversation. To use Windows speech instead, set `VIOLET_WINDOWS_TTS=sapi` before launching. To choose a different installed Kokoro voice, set `VIOLET_WINDOWS_TTS_VOICE` (default `af_heart`).

The current speech model recognizes English and has a 20-second utterance limit.

Tap the separate microphone icon next to the orange voice button for dictation. Tap the check mark when finished to turn speech into an editable draft, then use Return or the send button. Dictation is local and accepts up to 90 seconds; the normal 20-second conversational endpoint remains independent. Physical-device acceptance remains outstanding.

## Build a Python app on Windows

Python 3.12 and the repository's SDK are sufficient to package a Python app without WSL or a handset. The builder validates syntax and uses Violet's existing VMF1 envelope implementation. With trusted source, `--check` also runs the app against the upstream fake screen, touch and data interfaces.

For example, package the upstream counter app:

```powershell
python -B companion/windows/build_python.py tools/agent-workspace/pyexample companion/windows/target/packages/counter --check
```

In the desktop app, open Apps and install the generated package as `counter` with title `Counter`. The handset must already have its official Python runtime installed. Native ARM Rust and C builds currently require a separately prepared toolchain. This alpha transfers native packages but does not yet provision that toolchain.

## Command-line companion

```powershell
cargo run --locked --manifest-path companion/windows/Cargo.toml -- --help
cargo run --locked --manifest-path companion/windows/Cargo.toml -- pair
cargo run --locked --manifest-path companion/windows/Cargo.toml -- serve --openai
```

The CLI additionally exposes `pair-code`, `status`, `apps`, `open NAME`, `install NAME TITLE FILE`, `uninstall NAME`, `unpair` and `forget`. Pairing confirms only after an authenticated phone hello. The single-phone profile is protected using DPAPI, and accepted chat requests are persisted before acknowledging or dispatching them. Interrupted requests are failed explicitly on recovery. Duplicate requests replay saved outcomes.

## Contribute and test

Run the native Windows test suite from the repository root:

```powershell
powershell -ExecutionPolicy Bypass -File companion/windows/test.ps1
```

The script builds the GUI, runs Rust and Python tests, and starts the real upstream Chariot server on loopback. Both WebSocket and HTTP polling are tested with a synthetic handset. The integration fixture scans a real desktop invitation, completes the encrypted handshake, reconnects, verifies a multi-chunk install, exercises acknowledged phone and desktop chat, replays completed replies, resets a conversation and unpairs. It uses deterministic test content and an echo provider.

The optional cloud provider requires `OPENAI_API_KEY` and `OPENAI_MODEL` in the companion environment. It uses the OpenAI Responses API with tools disabled and no host files or workspace supplied to the model. The previous Codex CLI mode has been removed. The native tests use synthetic responses instead of making paid API requests.

See the repository's [contribution guide](../../CONTRIBUTING.md) and [Violet Agent protocol](../../docs/agent-protocol.md). This test harness does not need a full seL4 image or a macOS build. The existing upstream OS test workflows are separate.

## Remaining work

- Real handset pairing and app-install acceptance, including phones with the currently shipped firmware.
- Physical handset direct UDP, voice/dictation and app-model acceptance on real networks and devices.
- Automatic Python runtime provisioning, native app toolchain and agent-driven app building.
- Automatic upgrades, signed Windows installer and broader Mac feature parity. A portable ZIP build is available for alpha testers.

The GUI, encrypted relay and app packaging are working development components. This is a community alpha pending real-device acceptance.
