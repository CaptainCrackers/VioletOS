# Violet Agent for Windows (development)

A community companion for VioletOS aimed at native Windows support. This project starts with the encrypted handset link, using the exact Rust implementations shipped in VioletOS. It is a protocol foundation and development test harness. Phone pairing and the desktop UI are upcoming milestones.

## Development

Install Rust for Windows (the MSVC toolchain and its C build tools) and Python 3. From the repository root:

```powershell
cargo test --manifest-path companion/windows/Cargo.toml
```

The tests include the existing VioletOS handset crypto and transport tests and a desktop-side authenticated handshake test. For a live transport check, start the upstream relay in a separate terminal:

```powershell
python tools/chariot-relay/relay.py --host 127.0.0.1 --port 8787
```

Then run:

```powershell
$env:VIOLET_WINDOWS_TEST_RELAY = "http://127.0.0.1:8787"
cargo test --manifest-path companion/windows/Cargo.toml relay_round_trip -- --ignored
```

Repeat with `--poll-only` on the relay to exercise Chariot's HTTP fallback. The test exchanges encrypted records in both directions between synthetic phone and desktop identities. No handset is required.

## Roadmap

1. Securely pair a real phone using its QR invitation and persist its identity through Windows protected storage. Reconnect across network changes and support explicit unpairing.
2. Implement handset hello, typed messages and durable acknowledgement semantics. Connect a user-selected AI provider, initially Codex.
3. Port the app-building pipeline and transfer a known-good example through the authenticated session.
4. Build a Windows desktop interface, installer and Windows CI checks.
5. Add speech, local model support and emulator integration in separate contributions.

Protocol documentation: [Violet Agent protocol](../../docs/agent-protocol.md). The relay wire role remains `mac` for compatibility with existing handsets. Contributions should follow the repository's [contribution guide](../../CONTRIBUTING.md).
