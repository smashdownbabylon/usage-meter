#!/bin/zsh
# Builds UsageMeter.app into ~/Applications (internal disk, so it starts at login
# even before an external volume mounts) and installs the login LaunchAgent.
#
#   ./build.sh               build, install and (re)start the menu-bar app
#   ./build.sh --no-install  only build, into build/UsageMeter.app (used by CI)
set -euo pipefail
cd "$(dirname "$0")"
INSTALL=1
case "${1:-}" in
  "") ;;
  --no-install) INSTALL=0 ;;
  *) echo "usage: $0 [--no-install]" >&2; exit 2 ;;
esac
MIN_MACOS=15.0
LABEL=local.usage-meter.menubar
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
LOGS="$HOME/Library/Logs/usage-meter"
if [ "$INSTALL" = 1 ]; then APP="$HOME/Applications/UsageMeter.app"; else APP="$PWD/build/UsageMeter.app"; fi

if [ "$INSTALL" = 1 ]; then
  # Stop the running copy (menu-bar service or a manually opened one) before replacing it.
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  pkill -f "$APP/Contents/MacOS/UsageMeter" 2>/dev/null || true
fi
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 -parse-as-library -target "arm64-apple-macos$MIN_MACOS" \
  UsageMeter.swift -o "$APP/Contents/MacOS/UsageMeter"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>UsageMeter</string>
  <key>CFBundleIdentifier</key><string>local.usagemeter</string>
  <key>CFBundleExecutable</key><string>UsageMeter</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSMinimumSystemVersion</key><string>$MIN_MACOS</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "Built $APP"
[ "$INSTALL" = 1 ] || exit 0

# Start at login, and start now: a per-user LaunchAgent.
mkdir -p "$HOME/Library/LaunchAgents" "$LOGS"
cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$APP/Contents/MacOS/UsageMeter</string></array>
  <key>RunAtLoad</key><true/>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardErrorPath</key><string>$LOGS/launchd.log</string>
  <key>StandardOutPath</key><string>$LOGS/launchd.log</string>
</dict></plist>
PLIST
launchctl bootstrap "gui/$(id -u)" "$AGENT"
echo "Installed login item $AGENT"
