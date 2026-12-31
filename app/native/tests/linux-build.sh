#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"

docker run --rm -v "$ROOT:/work" -w /work ubuntu:24.04 bash -lc '
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends ca-certificates curl xz-utils pkg-config libgtk-4-dev libwebkitgtk-6.0-dev libsecret-1-0 libgstreamer1.0-0 xvfb dbus-x11
curl -fsSL https://ziglang.org/download/0.16.0/zig-aarch64-linux-0.16.0.tar.xz -o /tmp/zig.tar.xz
tar -C /opt -xf /tmp/zig.tar.xz
ln -sf /opt/zig-aarch64-linux-0.16.0/zig /usr/local/bin/zig
cd /work/app/native
zig build -Dplatform=linux -Doptimize=Debug --summary all
export OARS_NATIVE_DATA_DIR=/tmp/oars-linux-data
timeout 5s dbus-run-session -- xvfb-run -a zig-out/bin/oars-native >/tmp/oars-linux-run.log 2>&1 || true
grep -q "gpu_surface_frame" /tmp/oars-linux-run.log
'
