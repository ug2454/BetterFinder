#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --disable-sandbox
mkdir -p dist/BetterFinder.app/Contents/MacOS
mkdir -p dist/BetterFinder.app/Contents/Resources
cp .build/release/BetterFinder dist/BetterFinder.app/Contents/MacOS/BetterFinder
cp Resources/Info.plist dist/BetterFinder.app/Contents/Info.plist
cp Resources/AppIcon.icns dist/BetterFinder.app/Contents/Resources/AppIcon.icns
# Prefer a valid local signing identity (e.g. Apple Development) so macOS TCC preserves permissions (Full Disk Access, Mic) across rebuilds. Fallback to ad-hoc.
SIGN_IDENTITY=$(security find-identity -v -p codesigning | grep -m1 "Apple Development" | awk -F '"' '{print $2}' || true)
if [ -z "$SIGN_IDENTITY" ]; then
    SIGN_IDENTITY=$(security find-identity -v -p codesigning | grep -m1 -E '^[[:space:]]*[0-9]+\)' | awk -F '"' '{print $2}' || true)
fi
if [ -n "$SIGN_IDENTITY" ]; then
    printf 'Signing with identity: %s\n' "$SIGN_IDENTITY"
    codesign --force --deep --sign "$SIGN_IDENTITY" dist/BetterFinder.app
else
    printf 'No codesigning identity found in keychain, falling back to ad-hoc signature\n'
    codesign --force --deep --sign - dist/BetterFinder.app
fi
touch dist/BetterFinder.app
printf 'Built: %s/dist/BetterFinder.app\n' "$PWD"
