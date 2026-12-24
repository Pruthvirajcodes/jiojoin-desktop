#!/bin/sh
# Blood 0.0.19 rejects Debian 13's multiarch asm symlinks. Use only libc
# and kernel headers for the fake UI backend, with no GUI dependencies.
set -eu
cd "$(dirname "$0")/.."
prefix=$(mktemp -d)
trap 'rm -rf "$prefix"' EXIT
mkdir "$prefix/bin" "$prefix/include"
(
    cd /usr/include
    dpkg-query -L libc6-dev linux-libc-dev | sed -n 's|^/usr/include/||p' |
        while read -r name; do
            if test -f "$name"; then echo "$name"; fi
        done | xargs -r cp --parents -L -t "$prefix/include"
)
cat >"$prefix/bin/clang" <<'DRIVER'
#!/bin/sh
headers=$(dirname "$0")/../include
exec /usr/bin/clang -nostdlibinc -isystem "$headers" -isystem "$headers/x86_64-linux-gnu" "$@"
DRIVER
chmod +x "$prefix/bin/clang"
BLOOD_CC="$prefix/bin/clang" blood test --show-output "$@"
