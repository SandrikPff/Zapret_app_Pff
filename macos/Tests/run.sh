#!/bin/bash
set -euo pipefail
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
xcrun swiftc -swift-version 5 -parse-as-library -D ZAPRET_TEST "$root/macos/Sources/Storage.swift" \
    "$root/macos/Sources/Releases.swift" "$root/macos/Sources/Engine.swift" "$root/macos/Sources/SystemProxy.swift" \
    "$root/macos/Sources/SocksHandshake.swift" "$root/macos/Tests/Smoke.swift" -o "$work/smoke"
ZAPRET_SMOKE_HOME="$work/data" "$work/smoke" "$root/dist/macos/Zapret_app_Pff-macOS.dmg" "${1:---all}"
