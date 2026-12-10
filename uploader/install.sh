#!/bin/sh
# Builds b-loom, installs it in ~/.local/bin with its settings, and restarts
# the background agent.
set -eu
cd "$(dirname "$0")"

ENV_FILE="../.env"
[ -f "$ENV_FILE" ] || { echo "missing .env: copy .env.example to .env and fill it in" >&2; exit 1; }
SIGN_IDENTITY="${BLOOM_SIGN_IDENTITY:-$(sed -n 's/^BLOOM_SIGN_IDENTITY=//p' "$ENV_FILE")}"
SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application}"

BIN="$HOME/.local/bin/b-loom"
CONFIG="$HOME/.config/b-loom"
NAME="xyz.bencooper.bloom"
AGENT="$HOME/Library/LaunchAgents/$NAME.plist"
LABEL="gui/$(id -u)/$NAME"

go vet ./...
go build -o b-loom .
# Signed with a real identity so macOS keeps the Downloads-folder permission
# across rebuilds; an unsigned build is asked again every time it changes.
codesign --force --sign "$SIGN_IDENTITY" --identifier "$NAME.agent" b-loom

# Replace the file, never overwrite it in place: macOS caches a binary's code
# signature by file, and kills the next launch of one that changed under it.
mkdir -p "$(dirname "$BIN")" "$CONFIG"
cp b-loom "$BIN.new"
mv -f "$BIN.new" "$BIN"
install -m 600 "$ENV_FILE" "$CONFIG/.env"

cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$NAME</string>
	<key>ProgramArguments</key>
	<array>
		<string>$BIN</string>
		<string>watch</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>ThrottleInterval</key>
	<integer>30</integer>
	<key>StandardOutPath</key>
	<string>$HOME/Library/Logs/b-loom.log</string>
	<key>StandardErrorPath</key>
	<string>$HOME/Library/Logs/b-loom.log</string>
</dict>
</plist>
PLIST
launchctl bootout "$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$AGENT"
echo "installed $BIN and restarted the agent"
