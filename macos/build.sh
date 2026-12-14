#!/bin/bash
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
version="${1:-1.1.1}"
output="${2:-$root/dist/macos}"
if ! [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Expected a version in X.Y.Z format." >&2
    exit 2
fi
if [[ "$(uname -s)" != Darwin ]]; then
    echo "Build on macOS with Xcode or Command Line Tools installed." >&2
    exit 2
fi

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
app="$work/image/Zapret_app_Pff.app"
login="$app/Contents/Library/LoginItems/ZapretLogin.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$login/Contents/MacOS" "$output"
output="$(cd -- "$output" && pwd)"
cp "$root/macos/Support/Info.plist" "$app/Contents/Info.plist"
cp "$root/macos/Support/Login-Info.plist" "$login/Contents/Info.plist"
for plist in "$app/Contents/Info.plist" "$login/Contents/Info.plist"; do
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $version" "$plist"
done

sdk="$(xcrun --sdk macosx --show-sdk-path)"
for arch in arm64 x86_64; do
    xcrun clang -c -O2 -isysroot "$sdk" -target "$arch-apple-macos14.0" \
        "$root/macos/Support/FlowsealAuthorization.c" -o "$work/FlowsealAuthorization-$arch.o"
    xcrun swiftc -swift-version 5 -parse-as-library -O -sdk "$sdk" -target "$arch-apple-macos14.0" \
        -import-objc-header "$root/macos/Support/FlowsealAuthorization.h" \
        "$root"/macos/Sources/*.swift "$work/FlowsealAuthorization-$arch.o" -o "$work/Zapret_app_Pff-$arch"
    xcrun swiftc -swift-version 5 -parse-as-library -O -sdk "$sdk" -target "$arch-apple-macos14.0" \
        "$root/macos/Support/Login.swift" -o "$work/ZapretLogin-$arch"
    xcrun swiftc -swift-version 5 -parse-as-library -O -sdk "$sdk" -target "$arch-apple-macos14.0" \
        "$root/macos/Sources/"{Storage,Releases,FlowsealPackage,FlowsealProtocol}.swift \
        "$root/macos/Helper/FlowsealControl.swift" -o "$work/FlowsealControl-$arch"
done
xcrun lipo -create "$work/Zapret_app_Pff-arm64" "$work/Zapret_app_Pff-x86_64" -output "$app/Contents/MacOS/Zapret_app_Pff"
xcrun lipo -create "$work/FlowsealControl-arm64" "$work/FlowsealControl-x86_64" -output "$app/Contents/MacOS/FlowsealControl"
xcrun lipo -create "$work/ZapretLogin-arm64" "$work/ZapretLogin-x86_64" -output "$login/Contents/MacOS/ZapretLogin"

iconset="$work/AppIcon.iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$root/docs/logo.png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z "$double" "$double" "$root/docs/logo.png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
cp "$root/LICENSE" "$app/Contents/Resources/LICENSE.txt"
codesign --force --sign - "$app/Contents/MacOS/FlowsealControl"
codesign --force --sign - "$login"
codesign --force --sign - "$app"
codesign --verify --deep --strict --verbose=2 "$app"
xcrun lipo "$app/Contents/MacOS/Zapret_app_Pff" -verify_arch arm64 x86_64
xcrun lipo "$login/Contents/MacOS/ZapretLogin" -verify_arch arm64 x86_64
xcrun lipo "$app/Contents/MacOS/FlowsealControl" -verify_arch arm64 x86_64
ln -s /Applications "$work/image/Applications"
hdiutil create -quiet -ov -format UDZO -volname Zapret_app_Pff -srcfolder "$work/image" "$output/Zapret_app_Pff-macOS.dmg"
hdiutil verify "$output/Zapret_app_Pff-macOS.dmg"
cd "$output"
shasum -a 256 Zapret_app_Pff-macOS.dmg > Zapret_app_Pff-macOS.dmg.sha256
cat Zapret_app_Pff-macOS.dmg.sha256
