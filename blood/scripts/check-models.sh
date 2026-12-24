#!/bin/sh
# Each deliberately broken implementation must fail one model, without
# altering the checkout. Run after blood pkg fetch and blood test.
set -eu
cd "$(dirname "$0")/.."
root=$PWD
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -R app core workspace.blood package.lock "$work/"
mkdir "$work/.blood"
cp -R .blood/pkgs "$work/.blood/"
cd "$work"
export BLOOD_NO_VERDICT_CACHE=1 BLOOD_JOBS=1 BLOOD_THREADS=1
blood test -k exhaust --show-output >baseline
grep -q 'executed=3 passed=3 failed=0' baseline || { cat baseline; exit 1; }

check_mutation() {
    label=$1
    sed "$2" "$root/core/core.blood" >core/core.blood
    if cmp -s core/core.blood "$root/core/core.blood"; then
        echo "Mutation no longer matches $label" >&2
        exit 1
    fi
    if blood test -k exhaust --show-output >result 2>&1 ||
        ! grep -q 'executed=3 passed=2 failed=1 skipped=0 refused=0' result; then
        echo "Unexpected verification result for $label" >&2
        cat result >&2
        exit 1
    fi
    echo "Detected $label"
}

check_mutation 'pinned mic disabling output following' 's/Output && r\.output_pin/Output \&\& (r.input_pin || r.output_pin)/'
check_mutation 'stale ID during open' 's/r\.stale = false/r.stale = true/'
check_mutation 'unreachable playback' 's/r\.step = \.Playing/r.step = .Opening/'
check_mutation 'unreachable registration' 's/l = Line { status: \.Online }/l = Line { status: .Registering }/'
check_mutation 'swap leaving the previous dialog audible' 's/c\.bridge = 3 - c\.bridge/c.bridge = c.bridge/'
