#!/bin/zsh
# Builds ~/Applications/Thump.app (system EQ + bass booster in the menu bar) and starts it at login.
set -e
cd "$(dirname "$0")"
APP=~/Applications/Thump.app
mkdir -p .build
swiftc -O -swift-version 5 -target arm64-apple-macos26.0 main.swift -o .build/Thump
pkill -x Thump 2>/dev/null || true
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
cp .build/Thump "$APP/Contents/MacOS/Thump"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.sthavir.thump</string>
  <key>CFBundleName</key><string>Thump</string>
  <key>CFBundleExecutable</key><string>Thump</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppSleepDisabled</key><true/>
  <key>NSAudioCaptureUsageDescription</key><string>Thump runs your Mac's audio through its EQ and bass booster before it reaches the speakers.</string>
</dict></plist>
PLIST
# Apple Development cert keeps the System Audio Recording permission across rebuilds; else ad-hoc
SIGN_ID=$(security find-identity -v -p codesigning | grep -m1 "Apple Development" | awk '{print $2}')
codesign --force -s "${SIGN_ID:--}" "$APP"
[[ "$1" == "--no-launch" ]] && { echo "built $APP"; exit 0; }
PL=~/Library/LaunchAgents/com.sthavir.thump.plist
cat > $PL <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.sthavir.thump</string>
  <key>ProgramArguments</key><array><string>$APP/Contents/MacOS/Thump</string></array>
  <key>RunAtLoad</key><true/>
  <!-- relaunch after a crash (audio falls back to normal the moment it dies), not after Quit -->
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
PLIST
launchctl bootout gui/$(id -u)/com.sthavir.thump 2>/dev/null || true
launchctl bootstrap gui/$(id -u) $PL
echo "built $APP"
