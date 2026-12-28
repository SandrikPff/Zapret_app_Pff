#!/bin/bash
set -euo pipefail
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
xcrun swiftc -swift-version 5 -parse-as-library -D ZAPRET_TEST \
    "$root/macos/Sources/"{Storage,Releases,Engine,FlowsealPackage,FlowsealProtocol}.swift \
    "$root/macos/Tests/Smoke.swift" -o "$work/smoke"
ZAPRET_SMOKE_HOME="$work/data" "$work/smoke" "$root/dist/macos/Zapret_app_Pff-macOS.dmg" "${1:---all}"
if [[ "${2:-}" == "--network" ]]; then
    xcrun swiftc -swift-version 5 -parse-as-library \
        "$root/macos/Sources/"{Storage,Releases,FlowsealPackage,FlowsealProtocol}.swift \
        "$root/macos/Helper/FlowsealControl.swift" -o "$work/FlowsealControl"
    python3 "$root/macos/Tests/FlowsealBridge.py" "$work/FlowsealControl" "$work/data"
fi
