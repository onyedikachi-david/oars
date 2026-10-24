#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
NATIVE="$ROOT/.native-sdk/bin/native"
APP="$ROOT/app/native"
AUTOMATION="$ROOT/.zig-cache/native-sdk-automation"
LOG="${TMPDIR:-/tmp}/oars-native-profile-editor.log"
DATA_DIR="$(mktemp -d "${TMPDIR:-/tmp}/oars-native-profiles.XXXXXX")"
export OARS_NATIVE_DATA_DIR="$DATA_DIR"

if [ ! -x "$NATIVE" ]; then
    echo "run scripts/native-sdk-setup.sh first" >&2
    exit 1
fi

cd "$ROOT"
"$NATIVE" build "$APP" -Dautomation=true >/dev/null

rm -rf "$AUTOMATION"
"$APP/zig-out/bin/oars-native" >"$LOG" 2>&1 &
APP_PID=$!
cleanup() {
    kill "$APP_PID" >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do
        kill -0 "$APP_PID" >/dev/null 2>&1 || break
        sleep 0.1
    done
    kill -9 "$APP_PID" >/dev/null 2>&1 || true
    wait "$APP_PID" 2>/dev/null || true
    rm -rf "$DATA_DIR"
}
trap cleanup EXIT

for _ in $(seq 1 100); do
    [ -f "$AUTOMATION/snapshot.txt" ] && break
    sleep 0.1
done
[ -f "$AUTOMATION/snapshot.txt" ] || {
    echo "app did not publish an automation snapshot" >&2
    cat "$LOG" >&2 || true
    exit 1
}

type_text() {
    local label="$1"
    local text="$2"
    "$NATIVE" automate snapshot >/dev/null
    local id
    id="$(sed -n "s/.*#\\([0-9][0-9]*\\) role=textbox name=\"$label\".*/\\1/p" "$AUTOMATION/snapshot.txt" | head -1)"
    if [ -z "$id" ]; then
        echo "could not find the $label input" >&2
        exit 1
    fi
    "$NATIVE" automate widget-click main-canvas "$id" >/dev/null
    "$NATIVE" automate widget-key main-canvas x "$text" >/dev/null
}

"$NATIVE" automate snapshot >/dev/null
ADD_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Add server".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
if [ -z "$ADD_ID" ]; then
    echo "could not find the Add button" >&2
    exit 1
fi
"$NATIVE" automate widget-click main-canvas "$ADD_ID" >/dev/null
sleep 0.3

type_text "Name" "test-profile"
type_text "Host" "example.com"
type_text "User" "root"

"$NATIVE" automate snapshot >/dev/null
SAVE_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Save profile".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
[ -n "$SAVE_ID" ] || {
    echo "could not find the Save profile button" >&2
    exit 1
}
"$NATIVE" automate widget-click main-canvas "$SAVE_ID" >/dev/null
"$NATIVE" automate assert "Profile saved" >/dev/null
"$NATIVE" automate snapshot >/dev/null
grep -q 'role=listitem name="test-profile"' "$AUTOMATION/snapshot.txt" || {
    echo "the new profile is not in the fleet list" >&2
    exit 1
}

PROFILE_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=listitem name="test-profile".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
"$NATIVE" automate widget-click main-canvas "$PROFILE_ID" >/dev/null
"$NATIVE" automate snapshot >/dev/null
"$NATIVE" automate widget-context-press main-canvas "$PROFILE_ID" >/dev/null
"$NATIVE" automate widget-context-menu main-canvas "$PROFILE_ID" 1 >/dev/null
sleep 0.3
"$NATIVE" automate snapshot >/dev/null
SAVE_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Save profile".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
[ -n "$SAVE_ID" ] || {
    echo "the editor did not open for the selected profile" >&2
    exit 1
}
"$NATIVE" automate widget-click main-canvas "$SAVE_ID" >/dev/null
"$NATIVE" automate assert "Profile saved" >/dev/null

"$NATIVE" automate snapshot >/dev/null
PROFILE_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=listitem name="test-profile".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
"$NATIVE" automate widget-click main-canvas "$PROFILE_ID" >/dev/null
"$NATIVE" automate snapshot >/dev/null
"$NATIVE" automate widget-context-press main-canvas "$PROFILE_ID" >/dev/null
"$NATIVE" automate widget-context-menu main-canvas "$PROFILE_ID" 1 >/dev/null
sleep 0.3
"$NATIVE" automate snapshot >/dev/null
DELETE_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Delete".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
[ -n "$DELETE_ID" ] || {
    echo "could not find the Delete button" >&2
    exit 1
}
"$NATIVE" automate widget-click main-canvas "$DELETE_ID" >/dev/null
"$NATIVE" automate snapshot >/dev/null
CONFIRM_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Confirm delete".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
[ -n "$CONFIRM_ID" ] || {
    echo "could not find the Confirm delete button" >&2
    exit 1
}
"$NATIVE" automate widget-click main-canvas "$CONFIRM_ID" >/dev/null
"$NATIVE" automate assert "Profile deleted" >/dev/null
"$NATIVE" automate snapshot >/dev/null
if grep -q 'role=listitem name="test-profile"' "$AUTOMATION/snapshot.txt"; then
    echo "the profile was not removed from the fleet list" >&2
    exit 1
fi

if [ -s "$DATA_DIR/servers.json" ] && grep -q "test-profile" "$DATA_DIR/servers.json"; then
    echo "the profile was not removed from servers.json" >&2
    exit 1
fi

echo "native profile editor smoke test passed"
