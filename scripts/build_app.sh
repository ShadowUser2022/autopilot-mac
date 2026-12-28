#!/bin/bash
# Builds a real Autopilot.app you can drag to the Dock. Output: dist/Autopilot.app
set -e
cd "$(dirname "$0")/../app"
swift build -c release
APP="../dist/Autopilot.app"
if [ -e "$APP" ]; then mv "$APP" "$HOME/.Trash/Autopilot-build-$(date +%s).app"; fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ../assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp .build/release/AutopilotMac "$APP/Contents/MacOS/Autopilot"
cat > "$APP/Contents/Info.plist" <<'PL'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Autopilot</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleIdentifier</key><string>local.autopilot-mac</string>
<key>CFBundleName</key><string>Autopilot</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.4.0</string>
<key>CFBundleVersion</key><string>0.4.0</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSMicrophoneUsageDescription</key><string>Autopilot uses the microphone when you press the talk shortcut, and for about 10 seconds after it asks you a question (dialogue window, never in Text only mode). Speech is transcribed on this Mac.</string>
<key>NSSpeechRecognitionUsageDescription</key><string>Autopilot can use Apple on-device speech recognition to understand your voice commands. Audio stays on this Mac.</string>
<key>NSAppleEventsUsageDescription</key><string>Autopilot uses Apple Events to inspect and operate web elements in Safari in the background without moving your physical mouse.</string>
</dict></plist>
PL
# Stable signature = macOS keeps Accessibility / Microphone / Speech permissions between rebuilds.
# Uses your Xcode "Apple Development" certificate if there is one (free personal team); otherwise ad-hoc (permissions reset on every build).
ID="${AUTOPILOT_SIGN_ID:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development/ {print $2; exit}')}"
if [ -n "$ID" ] && codesign --force --sign "$ID" "$APP" 2>/dev/null; then echo "Signed with certificate $ID"; else codesign --force --sign - "$APP"; echo "Signed ad-hoc (permissions will reset on rebuild)"; fi
echo "Built: $(cd "$(dirname "$APP")" && pwd)/Autopilot.app"
