#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
export BLOOD_JOBS=1 BLOOD_THREADS=1
export MACOSX_DEPLOYMENT_TARGET=15.0
engine=../engine/dist/darwin-arm64/jiojoin-engine
test -x "$engine" || { echo "Run bun run engine:build in the repository root first." >&2; exit 1; }
codesign --verify --strict "$engine"
blood build jio.main -o JioJoin
bundle="JioJoin Blood.app"
mkdir -p "$bundle/Contents/MacOS"
cp "$engine" "$bundle/Contents/MacOS/jiojoin-engine"
cp JioJoin "$bundle/Contents/MacOS/JioJoin"
cp scripts/Info.plist "$bundle/Contents/Info.plist"
bash ../scripts/mac-icon.sh "$bundle"
codesign -fs - "$bundle"
codesign --verify --deep --strict "$bundle"
