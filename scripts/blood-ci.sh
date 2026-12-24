#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
toolchain="$(mktemp -d)"
trap 'rm -rf "$toolchain"' EXIT
archive=blood-0.0.19-macos-arm64.tar.gz
curl --fail --location --retry 3 "https://github.com/anomalyco/blood/releases/download/v0.0.19/$archive" -o "$toolchain/$archive"
echo "7cbb55dae59d7224e2d1fb1c6a204a4d360105c258f7a8a0e463637ced922128  $toolchain/$archive" | shasum -a 256 -c -
tar -xzf "$toolchain/$archive" -C "$toolchain"
export PATH="$toolchain:$PATH" BLOOD_JOBS=1 BLOOD_THREADS=1
cd blood
blood pkg fetch
blood check
blood test --show-output
blood lint app/*.blood core/*.blood
sh scripts/build-mac.sh
mkdir -p dist
ditto -c -k --keepParent "JioJoin Blood.app" dist/JioJoin-Blood-macos-arm64.zip
# Desktop will only hand its trusted identifier to this exact build.
digest=$(shasum -a 256 "JioJoin Blood.app/Contents/MacOS/JioJoin" | cut -d' ' -f1)
echo "JIOJOIN_BLOOD_SHA256=$digest" >> "$GITHUB_ENV"
