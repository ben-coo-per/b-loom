#!/bin/sh
# Builds b-loom.app, signs it and installs it in /Applications.
# Signing with a real identity (not ad hoc) is what lets macOS remember the
# Screen Recording, Camera and Microphone permissions across rebuilds.
set -eu
cd "$(dirname "$0")"

IDENTITY="${BLOOM_SIGN_IDENTITY:-$(sed -n 's/^BLOOM_SIGN_IDENTITY=//p' ../.env 2>/dev/null || true)}"
IDENTITY="${IDENTITY:-Developer ID Application}"
APP="${BLOOM_APP:-/Applications/b-loom.app}"

swift build -c release
BIN="$(swift build -c release --show-bin-path)/Bloom"

STAGE="$(mktemp -d)/b-loom.app"
mkdir -p "$STAGE/Contents/MacOS"
cp Info.plist "$STAGE/Contents/Info.plist"
cp "$BIN" "$STAGE/Contents/MacOS/b-loom"
codesign --force --sign "$IDENTITY" "$STAGE"

rm -rf "$APP"
ditto "$STAGE" "$APP"
echo "installed $APP"
