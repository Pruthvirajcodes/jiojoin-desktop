#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(cd "$ROOT/.." && pwd)"
ENGINE_BIN="$REPO/engine/dist/darwin-arm64/jiojoin-engine"
APP="$ROOT/dist/JioJoin.app"

if [[ ! -x "$ENGINE_BIN" ]]; then
  echo "Missing $ENGINE_BIN — build it first with: bun run engine:build" >&2
  exit 1
fi

swift build --package-path "$ROOT" -c release -j "${JOBS:-1}"
BIN="$ROOT/.build/release/JioJoinMac"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/engine"
cp "$BIN" "$APP/Contents/MacOS/JioJoinMac"
cp "$ENGINE_BIN" "$APP/Contents/Resources/engine/jiojoin-engine"
chmod +x "$APP/Contents/MacOS/JioJoinMac" "$APP/Contents/Resources/engine/jiojoin-engine"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIconFile</key>
  <string>JioJoin</string>
  <key>CFBundleName</key>
  <string>JioJoin</string>
  <key>CFBundleDisplayName</key>
  <string>JioJoin</string>
  <key>CFBundleIdentifier</key>
  <string>com.jiojoin.mac</string>
  <key>CFBundleVersion</key>
  <string>2</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0.0</string>
  <key>CFBundleExecutable</key>
  <string>JioJoinMac</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>JioJoin needs microphone access for JioFiber voice calls.</string>
  <key>NSContactsUsageDescription</key>
  <string>JioJoin uses your local Contacts to display caller names on incoming calls.</string>
  <key>NSLocalNetworkUsageDescription</key>
  <string>JioJoin discovers your JioFiber router on your local Wi-Fi network.</string>
  <key>NSBonjourServices</key>
  <array>
    <string>_iduap._tcp</string>
    <string>_wifiMeshAP._tcp</string>
  </array>
</dict>
</plist>
PLIST

bash "$REPO/scripts/mac-icon.sh" "$APP"
codesign --force --sign - "$APP/Contents/Resources/engine/jiojoin-engine"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
echo "Built $APP ($(du -sh "$APP" | awk '{print $1}'))"
