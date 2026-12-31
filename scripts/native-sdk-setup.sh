#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SDK_DIR="$ROOT/.native-sdk"
SRC="$SDK_DIR/source"
VERSION="v0.11.0"

if ! command -v zig >/dev/null 2>&1; then
    echo "zig 0.16 is required" >&2
    exit 1
fi

mkdir -p "$SDK_DIR"

if [ ! -d "$SRC/.git" ]; then
    git clone --depth 1 --branch "$VERSION" https://github.com/vercel-labs/native.git "$SRC"
else
    git -C "$SRC" fetch --depth 1 origin "refs/tags/$VERSION:refs/tags/$VERSION"
    git -C "$SRC" checkout -f "$VERSION"
fi

for patch in "$ROOT"/native/patches/*.patch; do
    [ -e "$patch" ] || continue
    if git -C "$SRC" apply --reverse --check "$patch" >/dev/null 2>&1; then
        echo "already applied: $(basename "$patch")"
    elif git -C "$SRC" apply --check "$patch" >/dev/null 2>&1; then
        git -C "$SRC" apply "$patch"
        echo "applied: $(basename "$patch")"
    else
        echo "cannot apply: $(basename "$patch")" >&2
        exit 1
    fi
done

(
    cd "$SRC"
    zig build cli -Doptimize=Debug -Dcpu=baseline
)

mkdir -p "$SDK_DIR/bin"
cat > "$SDK_DIR/bin/native" <<EOF
#!/bin/sh
exec "$SRC/zig-out/bin/native" "\$@"
EOF
chmod +x "$SDK_DIR/bin/native"

echo "Native SDK ready: $SDK_DIR/bin/native"
echo "Run: $SDK_DIR/bin/native dev $ROOT/app/native"
