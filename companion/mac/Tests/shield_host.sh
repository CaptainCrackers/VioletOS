#!/usr/bin/env bash
# The Mac companion's Shield windows, rules and device sessions. Seconds; part of `make test-unit` on macOS with
# swiftc, skipped elsewhere.
set -euo pipefail
cd "$(dirname "$0")/../../.."
if [[ "$(uname)" != Darwin ]] || ! command -v swiftc >/dev/null; then
  echo "companion Shield tests: skipped (needs macOS and swiftc)"
  exit 0
fi
out=build/tests/companion-shield; mkdir -p "$out"
for t in ShieldRelayEvidence ShieldTier0; do
  swiftc companion/mac/VioletAgent/Shield/ShieldWindows.swift "companion/mac/Tests/$t.swift" -o "$out/$t"
  "$out/$t"
done
shield=companion/mac/VioletAgent/Shield
swiftc "$shield/../AgentIsolation.swift" "$shield/../Secure.swift" "$shield/../Store.swift" "$shield/ShieldWindows.swift" "$shield/ShieldChecker.swift" "$shield/ShieldSigner.swift" \
    companion/ios/App/Socks5Server.swift companion/mac/Tests/ShieldMultiDeviceHost.swift -o "$out/ShieldMultiDeviceHost"
"$out/ShieldMultiDeviceHost"
echo "companion Shield tests: passed"
