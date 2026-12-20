#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_SRC="$ROOT/build/LidAwake.app"
APP_DST="/Applications/LidAwake.app"
HELPER_ID="com.vladimirpodgornyi.LidAwake.helper"
PLIST_DST="/Library/LaunchDaemons/$HELPER_ID.plist"

if [[ ! -d "$APP_SRC" ]]; then
    echo "ERROR: $APP_SRC not found. Run scripts/build-app.sh first." >&2
    exit 1
fi

# Stop running app if any
pkill -x LidAwake 2>/dev/null || true
sleep 0.5

# Install app bundle (owned by the calling user so future UI rebuilds don't need sudo)
rm -rf "$APP_DST"
cp -R "$APP_SRC" "$APP_DST"
if [[ -n "${SUDO_USER:-}" ]]; then
    chown -R "$SUDO_USER:staff" "$APP_DST"
fi

# Install LaunchDaemon plist pointing directly to the helper binary
cat > "$PLIST_DST" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>com.vladimirpodgornyi.LidAwake.helper</string>
	<key>ProgramArguments</key>
	<array>
		<string>/Applications/LidAwake.app/Contents/MacOS/LidAwakeHelper</string>
	</array>
	<key>MachServices</key>
	<dict>
		<key>com.vladimirpodgornyi.LidAwake.helper</key>
		<true/>
	</dict>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<dict>
		<key>SuccessfulExit</key>
		<false/>
	</dict>
</dict>
</plist>
EOF

chown root:wheel "$PLIST_DST"
chmod 644 "$PLIST_DST"

# Reload daemon
launchctl bootout "system/$HELPER_ID" 2>/dev/null || true
sleep 0.3
launchctl bootstrap system "$PLIST_DST"
launchctl kickstart -k "system/$HELPER_ID" 2>/dev/null || true

echo "Installed $APP_DST and loaded $HELPER_ID"
