#!/usr/bin/env bash
# Package Oars Native for Windows into:
#   1. Portable zip:      oars-native-v<ver>-windows-<arch>.zip
#   2. NSIS setup exe:    oars-native-v<ver>-windows-<arch>-setup.exe
#   3. Windows MSI:       oars-native-v<ver>-windows-<arch>.msi
#
# Usage: scripts/package-windows.sh <pkg_dir> <release_dir> <version> <arch>
set -euo pipefail

if [ "$#" -ne 4 ]; then
  echo "usage: $0 <pkg_dir> <release_dir> <version> <arch>" >&2
  exit 1
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PKG_DIR="$(cd "$1" && pwd)"
RELEASE_DIR="$2"
VERSION="${3#v}"
ARCH="$4"
LABEL="v${VERSION}"

if [ ! -f "$PKG_DIR/bin/oars-native.exe" ]; then
  echo "missing $PKG_DIR/bin/oars-native.exe" >&2
  exit 1
fi

mkdir -p "$RELEASE_DIR"
RELEASE_ABS="$(cd "$RELEASE_DIR" && pwd)"

PKG_PARENT="$(dirname "$PKG_DIR")"
PKG_BASE="$(basename "$PKG_DIR")"

# 1. Portable ZIP
ZIP_VER="$RELEASE_ABS/oars-native-${LABEL}-windows-${ARCH}.zip"
ZIP_LATEST="$RELEASE_ABS/oars-native-windows-${ARCH}.zip"
rm -f "$ZIP_VER" "$ZIP_LATEST"
(
  cd "$PKG_PARENT"
  zip -rq "$ZIP_VER" "$PKG_BASE"
)
cp "$ZIP_VER" "$ZIP_LATEST"

# 2. NSIS Setup Installer (.exe)
EXE_VER="$RELEASE_ABS/oars-native-${LABEL}-windows-${ARCH}-setup.exe"
EXE_LATEST="$RELEASE_ABS/oars-native-windows-${ARCH}-setup.exe"
rm -f "$EXE_VER" "$EXE_LATEST"
makensis \
  -DVERSION="$VERSION" \
  -DARCH="$ARCH" \
  -DPKG_DIR="$PKG_DIR" \
  -DOUT_FILE="$EXE_VER" \
  "$ROOT/packaging/windows/oars-installer.nsi"
file "$EXE_VER" | grep -iqE 'PE32|MS Windows'
cp "$EXE_VER" "$EXE_LATEST"

# 3. Windows MSI (.msi) via wixl
MSI_VER="$RELEASE_ABS/oars-native-${LABEL}-windows-${ARCH}.msi"
MSI_LATEST="$RELEASE_ABS/oars-native-windows-${ARCH}.msi"
rm -f "$MSI_VER" "$MSI_LATEST"
WIXL_ARCH="x64"
if [ "$ARCH" = "arm64" ]; then
  WIXL_ARCH="arm64"
fi
if ! wixl \
  -a "$WIXL_ARCH" \
  -D "Version=$VERSION" \
  -D "PkgDir=$PKG_DIR" \
  -o "$MSI_VER" \
  "$ROOT/packaging/windows/oars.wxs"; then
  if [ "$WIXL_ARCH" = "arm64" ]; then
    echo "wixl -a arm64 unsupported on this version; falling back to -a x64" >&2
    wixl \
      -a x64 \
      -D "Version=$VERSION" \
      -D "PkgDir=$PKG_DIR" \
      -o "$MSI_VER" \
      "$ROOT/packaging/windows/oars.wxs"
  else
    exit 1
  fi
fi
file "$MSI_VER" | grep -iqE 'Composite Document File|MSI|Windows Installer'
cp "$MSI_VER" "$MSI_LATEST"

ls -lh "$ZIP_VER" "$EXE_VER" "$MSI_VER"
