#!/bin/zsh
# Builds DockShakeBridge.app and opens it at login.
#   ./install.sh            build, install, start
#   ./install.sh uninstall  stop and remove
set -euo pipefail
cd "${0:A:h}"

LABEL=local.nicholas.dock-shake-bridge
DEST="$HOME/Library/Application Support/DockShakeBridge"
APP="$DEST/DockShakeBridge.app"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
pkill -f "DockShakeBridge.app/Contents/MacOS/dock-shake-bridge" 2>/dev/null || true
pkill -f "$DEST/dock-shake-bridge" 2>/dev/null || true

if [[ "${1:-}" == uninstall ]]; then
  rm -f "$PLIST"
  rm -rf "$DEST"
  echo "removed"
  exit 0
fi

swiftc -O -swift-version 5 main.swift -o dock-shake-bridge
rm -rf "$DEST"
mkdir -p "$APP/Contents/MacOS"
cp dock-shake-bridge "$APP/Contents/MacOS/dock-shake-bridge"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$LABEL</string>
  <key>CFBundleName</key><string>DockShakeBridge</string>
  <key>CFBundleExecutable</key><string>dock-shake-bridge</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
</dict>
</plist>
EOF
codesign --force --sign - "$APP"

# At login, launchd asks LaunchServices to open the app, so it runs as an
# ordinary (invisible) app rather than as a bare launchd process.
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/usr/bin/open</string><string>-g</string><string>-j</string><string>$APP</string></array>
  <key>RunAtLoad</key><true/>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
</dict>
</plist>
EOF

launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "installed: $APP (opened at login by LaunchAgent $LABEL)"
