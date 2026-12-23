# Violet Agent for Windows (community alpha)

A native Windows companion for VioletOS, built with Rust and egui. The companion compiles the handset's existing cryptography and relay code directly so both peers use the same encrypted protocol. It remains a development build pending physical handset testing.

[See the emulator running typed chat, local dictation and an Ollama acceptance test](docs/emulator-chat.png). The image was captured from a separate test profile containing synthetic messages.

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

From the source checkout, run `python companion/windows/package_windows.py` on x64 Windows. The script builds the locked release executables, packages the required host tools, launchers and dependency license notices, and writes a ZIP and SHA-256 checksum under `companion/windows/target/distributions/`. Extract the ZIP and start `Violet Agent.cmd`. Python 3.12 and the optional setup launchers are required only for the emulator and local voice. This is an unsigned community alpha package.

## Run the real phone emulator

With Python 3.12 installed, prepare the portable emulator and build the companion:

```powershell
python -m pip install -r companion/windows/emulator-requirements.txt
python -B companion/windows/prepare_emulator.py
cargo build --locked --release --manifest-path companion/windows/Cargo.toml --features desktop --bins
python -B companion/windows/emulator.py --launch-companion
```

The preparation tool checks release and archive hashes and extracts the official VioletOS AArch64 guest from Violet's published Mac release. The native Windows QEMU host boots that guest with touch, display and networking. A local Chariot relay and isolated emulator profile keep the virtual phone separate from a physical handset.

Exercise the actual guest, including an app installation, framebuffer and touch checks, and an encrypted conversation:

```powershell
python -B companion/windows/emulator.py --state companion/windows/target/acceptance --acceptance --screenshot companion/windows/target/acceptance.png
```

## Local AI

Start Ollama locally and have at least one model installed. Select it from the desktop provider menu or use `serve --ollama MODEL`. The companion connects only to the loopback Ollama API and does not download models. The emulator acceptance run also supports `--local-model MODEL` to exercise a local model through the real guest.

Click the emulated phone screen to focus the host keyboard. Click the bottom-centre home indicator or the Home button (Ctrl+H) to return to the app grid. Type normally, use Backspace, Return, Tab and arrow keys, or paste text with Ctrl+V. Input is sent through VioletOS’s existing VSHM keyboard command ring and respects guest lock-screen restrictions.

## Phone apps and local AI

On the desktop Connection page, opt in to **Allow phone apps to use the local model**, then start local Ollama. The CLI equivalent is `serve --ollama MODEL --app-model`; the interactive emulator also accepts `--conversation MODEL --app-model`. Phone apps with the existing `llm` capability can request text, structured JSON, or images using the Violet SDK. Vision requests need a vision-capable installed Ollama model. Requests are isolated from chat history, use no tools, and never read files or retrieve external schemas. The companion validates returned JSON against the submitted schema, bounds uploads and concurrent requests, and cancels work when the app or phone disconnects. A new conversation request takes priority over background app inference. The cloud provider does not enable app-model access, and Ollama model metadata is checked before each request to prevent forwarding app data through remote model aliases.

The fixture in `test.ps1` exercises the encrypted app request protocol without AI inference. To validate the real guest SDK and permission dialog, run the emulator on an isolated test profile:

```powershell
python -B companion/windows/emulator.py --state companion/windows/target/app-model-acceptance --app-model-acceptance --screenshot companion/windows/target/app-model-acceptance.png
```

Add `--local-model MODEL` to use an installed vision-capable Ollama model. With an installed vision model, set `VIOLET_WINDOWS_OLLAMA_MODEL` to its name and run:

```powershell
cargo test --locked --manifest-path companion/windows/Cargo.toml local_ollama_app_schema_vision_smoke -- --ignored
```

## Local voice

Prepare the isolated English Whisper runtime and Windows speech synthesizer once:

```powershell
python -B companion/windows/prepare_voice.py
```

In the desktop companion, enable **local speech** and select a voice before starting a provider. In the emulator viewer, enable its host microphone and speaker, then start a voice conversation on the virtual handset. The viewer prefers the Windows WASAPI audio endpoints, lets you select the input and output, and displays a live microphone level. The microphone opens only when the guest asks for capture. The CLI equivalent is `serve --ollama MODEL --voice` or `serve --echo-test --voice`. Recognition and synthesis run locally. The selected AI provider determines where conversation text is processed.

Run a synthetic voice round-trip on the real guest without physical audio devices:

```powershell
python -B companion/windows/emulator.py --state companion/windows/target/voice-acceptance --voice-acceptance --screenshot companion/windows/target/voice-acceptance.png
```

For a direct local voice session, choose an installed Ollama model:

```powershell
python -B companion/windows/emulator.py --conversation qwen3:30b-instruct --live-audio
```

Tap the orange voice button on the guest to start talking. Speak while Violet is replying to interrupt. The companion pauses playback when it detects sustained speech, rejects recognizable echoes of its own reply and resumes playback when the interruption is rejected. Confirmed new speech stops the old reply and cancels an active model request. The Windows emulator also passes its actual speaker PCM to WebRTC acoustic echo cancellation before sending microphone audio to the guest. The canceller uses the reported audio-device latency and retains overlapping speech for interruptions. The handset's own noise/echo gate remains in use. Headphones reduce acoustic coupling on challenging speaker/microphone setups.

The local model preloads in the background while the phone connects, avoiding a cold load when possible. Ollama replies stream directly to the phone and Windows conversation as they are generated. Speech phrases are queued before the full answer finishes. The prepared voice runtime includes Kokoro, a neural English voice running locally on CPU. Models are checksum-verified and remain loaded during the conversation. To use Windows speech instead, set `VIOLET_WINDOWS_TTS=sapi` before launching. To choose a different installed Kokoro voice, set `VIOLET_WINDOWS_TTS_VOICE` (default `af_heart`).

The current speech model recognizes English and has a 20-second utterance limit. The real guest interruption acceptance test injects a second independent phrase during playback:

```powershell
python -B companion/windows/emulator.py --state companion/windows/target/barge-test --barge-acceptance --screenshot companion/windows/target/barge-test/acceptance.png
```

Tap the separate microphone icon next to the orange voice button for dictation. Tap the check mark when finished to turn speech into an editable draft, then use Return or the send button. Dictation is local and accepts up to 90 seconds; the normal 20-second conversational endpoint remains independent. Physical-device acceptance remains outstanding.

## Build a Python app on Windows

Python 3.12 and the repository's SDK are sufficient to package a Python app without WSL or a handset. The builder validates syntax and uses Violet's existing VMF1 envelope implementation. With trusted source, `--check` also runs the app against the upstream fake screen, touch and data interfaces.

For example, package the upstream counter app:

```powershell
python -B companion/windows/build_python.py tools/agent-workspace/pyexample companion/windows/target/packages/counter --check
```

For a multi-file app containing `main.py`, optional `manifest.txt`, Python helper modules and assets, build the upstream VBDL1 bundle format:

```powershell
python -B companion/windows/build_python.py path/to/app companion/windows/target/packages/myapp.vbdl --bundle --check
```

Use **Build Python bundle…** in the desktop Apps page to select a source folder and output file without a terminal. The bundle mounts its files together on the phone. The builder uses the upstream packer, rejects linked paths, validates Python syntax, and checks trusted app code with all its bundled files available. The companion validates the bundle entrypoint, handset architecture and payload checksums before transferring it. The current handset relay accepts packages up to 8 MiB, including bundle alignment.

In the desktop app, open Apps and install the generated package as `counter` with title `Counter`. The companion automatically provisions a matching Python runtime when a handset reports it missing, or when a Python app requests network access and the handset lacks HTTPS-capable Python. Prepare the official AArch64 runtime once with `python -B companion/windows/prepare_python_runtime.py` after preparing the guest bundle. This verifies the bundle and builds the existing Violet VGZ1 package without executing handset binaries. Use **Install Python runtime** in Apps or `install-python` to provision explicitly. If the handset stages the replacement for its next boot, the companion displays the required restart. For AArch32 or a developer runtime, set `VIOLET_WINDOWS_PYTHON_PACKAGE` to a trusted matching VGZ1 package from `tools/build_python_package.py`. Native Rust and C apps can also be built on Windows.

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

The script builds the GUI, runs Rust and Python tests, and starts the real upstream Chariot server on loopback. With a prepared AArch64 runtime, set `VIOLET_WINDOWS_TEST_PYTHON_RUNTIME=1` before running the script to exercise the full runtime transfer and restart receipt over both relay modes. Both WebSocket and HTTP polling are tested with a synthetic handset. The integration fixture scans a real desktop invitation, completes the encrypted handshake, reconnects, verifies a multi-chunk install, exercises acknowledged phone and desktop chat, replays completed replies, resets a conversation and unpairs. It uses deterministic test content and an echo provider.

The optional cloud provider requires `OPENAI_API_KEY` and `OPENAI_MODEL` in the companion environment. It uses the OpenAI Responses API with tools disabled and no host files or workspace supplied to the model. The previous Codex CLI mode has been removed. The native tests use synthetic responses instead of making paid API requests.

See the repository's [contribution guide](../../CONTRIBUTING.md) and [Violet Agent protocol](../../docs/agent-protocol.md). This test harness does not need a full seL4 image or a macOS build. The existing upstream OS test workflows are separate.

## Remaining work

- Real handset pairing and app-install acceptance, including phones with the currently shipped firmware.
- Physical handset direct UDP, voice/dictation and app-model acceptance on real networks and devices.
- Native app generation by AI and wider natural-language build intents.
- Published Windows release feed, signed Windows installer and broader Mac feature parity. The portable ZIP supports verified side-by-side startup updates.

The GUI, encrypted relay and app packaging are working development components. This is a community alpha pending real-device acceptance.

### Native ARM app builds

Install Rust through rustup and use Python 3.12 to prepare the cross-compilers. The preparation script installs the Rust ARM musl targets and downloads a checksum-verified Zig C compiler.

```powershell
python -B companion/windows/prepare_native.py --arch both
python -B companion/windows/build_native.py companion/windows/tests/native_rust companion/windows/target/rust-check.pkg --arch aarch64
python -B companion/windows/build_native.py targets/qemu/open-test-apps/chello companion/windows/target/c-check.pkg --arch aarch64
```

Use `--arch aarch32` for a 32-bit handset. A Rust project needs a Cargo.toml, and a C project is built from its top-level `.c` files. Rust packages with multiple binaries can select one with `--bin NAME`. Build trusted source only, as Cargo build scripts execute on the host. An optional `manifest.txt` is packaged using the usual Violet VMF1 envelope. Each output is checked by the upstream ELF validator for the target architecture and static PIE security requirements before it is saved. Select **Build native ARM64…** or **Build native ARM32…** in the Apps page to build from a folder and select the package for installation. The source checkout includes the Violet Rust SDK and sample app.
### Generate an app with local AI

Select an installed local Ollama model in Connection, open Apps, expand **Generate with local AI**, describe an app, and select a new bundle filename. The generator asks the selected model for a single Python source file, validates its syntax, and builds a VBDL1 package. It also saves an editable `.source/main.py` directory next to the package. Review that source before installing or opening the app on the handset. Generated code runs only after explicit installation and launch on the guest. The generator sends the app description to loopback Ollama, rejects cloud model aliases and tool calls, and does not execute the generated code on Windows.

```powershell
'A touch counter with a large number and reset button' | python -B companion/windows/generate_app.py counter.vbdl --model qwen3.8-obliterated:27b
```
### Portable Windows updates

When Python 3.12 is available, launch through `Violet Agent.cmd` to check the fork's stable Windows releases automatically. New packages must use tag `windows-vMAJOR.MINOR.PATCH`, include `violet-agent-windows-x64.zip`, carry a SHA-256 asset digest in GitHub's release API, and have matching version metadata created by the Windows packager. The updater validates the archive length, SHA-256, safe members and version, then stages it beside the old version. It starts the newest successfully installed version and falls back if the updated executable immediately fails to start. The existing installation and profile under LocalAppData are retained. Optional emulator, local voice and native build dependencies are installation-specific. The original Setup launchers prepare the current healthy version, including after an update. If the release feed is unavailable, the current version launches offline. Without Python 3.12 the original launcher still starts the companion directly.

To prepare a release, bump the companion Cargo package version, build the portable ZIP with `python -B companion/windows/package_windows.py`, and attach it and its `.zip.sha256` file to a stable Windows release with the matching tag. The updater trusts the pinned fork's HTTPS GitHub release feed and release asset digest. Windows packages are currently unsigned community alpha builds.
### Conversational app building and debugging

Start the companion with a local Ollama model and a paired phone or emulator. In the phone or desktop conversation, say or type **Build me an app: a focus timer**. Explicit build requests are queued using the same durable conversation journal as chat. The companion generates and syntax-checks a Python bundle, applies bounded syntax repairs, installs it through the authenticated phone link, and reports the installation result. The generated source and package remain in the companion profile's `generated-apps` directory. Generated code is never executed on Windows.

To investigate a Python app's runtime failure, run the isolated emulator debugger with a source file and a new output directory. It installs and launches each attempt on a separate guest, exercises touch, collects new Python tracebacks, asks the selected local model for a correction, and repeats up to the configured limit. Packages, screenshots and diagnostics are retained for review. Passing means no Python traceback was observed during the short startup and touch check, not that every app feature was verified.

```powershell
python -B companion/windows/debug_app.py path/to/main.py companion/windows/target/debug-result --model qwen3.8-obliterated:27b
```

The **Open phone emulator** launcher now brings up an embedded phone panel beside the companion workspace. The live framebuffer, pointer, keyboard, Home button and optional host audio use the same guest transports as the separate viewer. To use the original separate windows, pass `--launch-companion --separate-viewer` to `emulator.py`.

The conversation composer includes voice status, microphone level, interruption and end-call controls. Voice uses the paired handset or embedded emulator's audio transport. With the embedded phone, start voice chat and tap the Agent microphone. Mute stops host microphone capture.

### Standalone PC chat

Open the companion directly, select **PC chat** in Connection & models, discover installed local Ollama models and choose **Start PC chat**. No phone or emulator is needed. PC conversations and archives use a separate Windows DPAPI-protected profile. Select **Voice chat** in the composer to opt into the PC's default microphone and speaker, with local recognition, speech synthesis, echo cancellation and interruptions. Use **End voice** to release the audio devices while keeping the text conversation. Run `prepare_voice.py` to install the required local speech and audio dependencies first.

Launch directly into PC chat using `violet-desktop.exe --pc-chat MODEL` with the name of an installed local model.

Standalone PC chat also accepts explicit conversational build requests. For example, send **Build me an app: a touch counter**. Violet generates a local Python package, checks its syntax, and retains the complete source in the PC conversation's build folder. Expand **Review generated Python source** in the build card and choose **Use package in Your apps** to stage it for later installation. Review the package before connecting and installing on a phone; no generated source executes on Windows.

**Community apps** discovers public GitHub repositories tagged `violetos`. Select the handset architecture, download a compatible stable release with a published SHA-256 digest, and review the staged package in Your apps before installing. Python release assets are packaged for the guest without executing their code on Windows. Catalog requests and package preparation run in the background.
### Workspace

The Windows workspace has Agent and Violet phone tabs, an optional navigation rail and resizable phone panel, current and archived chats, a Your apps page with live build stages, and grouped connection settings. The theme menu supports system, light and dark appearance and remembers the choice for the current companion profile. Press Enter to send a conversation message, or Shift+Enter to add a line.

Missions displays the upstream mission index bundled with this build and its snapshot date. Filter open missions by app, OS or security, read their details, or open the corresponding GitHub issue. An open app mission can draft a conversational build request for review in the composer. Sending the request starts the existing local app builder. OS and security missions are browse-only.
