#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
NATIVE="$ROOT/.native-sdk/bin/native"
APP="$ROOT/app/native"
AUTOMATION="$ROOT/.zig-cache/native-sdk-automation"
LOG="${TMPDIR:-/tmp}/oars-native-ssh-smoke.log"
DATA_DIR="$(mktemp -d "${TMPDIR:-/tmp}/oars-native-data.XXXXXX")"
export OARS_NATIVE_DATA_DIR="$DATA_DIR"

if [ ! -x "$NATIVE" ]; then
    echo "run scripts/native-sdk-setup.sh first" >&2
    exit 1
fi

if [ -f "$ROOT/scripts/.dev-sshd.env" ]; then
    set -a
    # shellcheck disable=SC1091
    source "$ROOT/scripts/.dev-sshd.env"
    set +a
fi

if [ -z "${OARS_TEST_SSH_HOST:-}" ]; then
    echo "start the dev sshd with scripts/dev-sshd.sh up" >&2
    exit 1
fi

DEV_PASSWORD="${OARS_TEST_SSH_PASSWORD:-}"
DEV_PASSPHRASE="${OARS_TEST_SSH_PASSPHRASE:-}"
unset OARS_TEST_SSH_PASSWORD OARS_TEST_SSH_PASSPHRASE

python3 - "$DATA_DIR/servers.json" <<'PY_PROFILES'
import json
import os
import sys

host = os.environ["OARS_TEST_SSH_HOST"]
port = int(os.environ["OARS_TEST_SSH_PORT"])
user = os.environ["OARS_TEST_SSH_USER"]
key_path = os.environ.get("OARS_TEST_SSH_KEY_PATH", "")

def profile(profile_id, auth_method, key_path="", key_has_passphrase=False):
    return {
        "id": profile_id,
        "name": profile_id,
        "host": host,
        "port": port,
        "user": user,
        "auth_method": auth_method,
        "key_path": key_path,
        "key_has_passphrase": key_has_passphrase,
        "host_fingerprint": None,
        "history_shell": "off",
        "group": "",
        "tags": [],
        "via_server_id": None,
        "created_at": 0,
        "updated_at": 0,
    }

profiles = [
    profile("dev-password", "password"),
    profile("dev-key", "key", key_path, True),
]
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(profiles, handle)
PY_PROFILES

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
    if command -v security >/dev/null 2>&1; then
        security delete-generic-password -s app.getoars.native -a dev-password >/dev/null 2>&1 || true
        security delete-generic-password -s app.getoars.native -a dev-key >/dev/null 2>&1 || true
    fi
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

"$NATIVE" automate snapshot >/dev/null
PROFILE_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=listitem name="dev-password".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
if [ -z "$PROFILE_ID" ]; then
    echo "could not find the password profile" >&2
    exit 1
fi
"$NATIVE" automate widget-click main-canvas "$PROFILE_ID" >/dev/null

CONNECT_ID=""
TERMINAL_ID=""
DISCONNECT_ID=""
SETTINGS_ID=""
TERMINAL_TAB_ID=""
MONITOR_TAB_ID=""
for _ in $(seq 1 100); do
    "$NATIVE" automate snapshot >/dev/null 2>&1 || true
    CONNECT_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Connect".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
    TERMINAL_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=textbox name="Terminal".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
    SETTINGS_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=listitem name="Settings".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
    TERMINAL_TAB_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=tab name="Terminal".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
    MONITOR_TAB_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=tab name="Monitor".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
    [ -n "$CONNECT_ID" ] && [ -n "$TERMINAL_ID" ] && [ -n "$SETTINGS_ID" ] && [ -n "$TERMINAL_TAB_ID" ] && [ -n "$MONITOR_TAB_ID" ] && break
    sleep 0.1
done

if [ -z "$CONNECT_ID" ] || [ -z "$TERMINAL_ID" ] || [ -z "$SETTINGS_ID" ] || [ -z "$TERMINAL_TAB_ID" ] || [ -z "$MONITOR_TAB_ID" ]; then
    echo "could not find the native shell controls" >&2
    cat "$AUTOMATION/snapshot.txt" >&2
    exit 1
fi

save_credential() {
    local secret="$1"
    "$NATIVE" automate widget-click main-canvas "$SETTINGS_ID" >/dev/null
    local input_id=""
    local save_id=""
    for _ in $(seq 1 100); do
        "$NATIVE" automate snapshot >/dev/null 2>&1 || true
        input_id="$(sed -n 's/.*#\([0-9][0-9]*\) role=textbox name="Password or key passphrase".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
        save_id="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Save credential".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
        [ -n "$input_id" ] && [ -n "$save_id" ] && break
        sleep 0.1
    done
    if [ -z "$input_id" ]; then
        echo "could not find the credential input" >&2
        exit 1
    fi
    "$NATIVE" automate widget-click main-canvas "$input_id" >/dev/null
    "$NATIVE" automate widget-key main-canvas p "$secret" >/dev/null
    sleep 0.3
    "$NATIVE" automate snapshot >/dev/null
    for _ in $(seq 1 100); do
        save_id="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Save credential".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
        [ -n "$save_id" ] && break
        sleep 0.1
        "$NATIVE" automate snapshot >/dev/null 2>&1 || true
    done
    if [ -z "$save_id" ]; then
        echo "could not find the save credential button" >&2
        exit 1
    fi
    "$NATIVE" automate widget-click main-canvas "$save_id" >/dev/null
    "$NATIVE" automate assert "Credential saved" >/dev/null
    "$NATIVE" automate snapshot >/dev/null
    CLOSE_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Close".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
    if [ -n "$CLOSE_ID" ]; then
        "$NATIVE" automate widget-click main-canvas "$CLOSE_ID" >/dev/null
    fi
    sleep 0.2
    "$NATIVE" automate snapshot >/dev/null
    TERMINAL_TAB_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=tab name="Terminal".*/\1/p' "$AUTOMATION/snapshot.txt" | tail -1)"
    if [ -n "$TERMINAL_TAB_ID" ]; then
        "$NATIVE" automate widget-click main-canvas "$TERMINAL_TAB_ID" >/dev/null
    fi
    sleep 0.2
    "$NATIVE" automate snapshot >/dev/null
    TERMINAL_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=textbox name="Terminal".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
}

save_credential "$DEV_PASSWORD"

"$NATIVE" automate widget-click main-canvas "$CONNECT_ID" >/dev/null

TRUST_ID=""
for _ in $(seq 1 100); do
    "$NATIVE" automate snapshot >/dev/null 2>&1 || true
    TRUST_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Trust and connect".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
    [ -n "$TRUST_ID" ] && break
    grep -q "Connected" "$AUTOMATION/snapshot.txt" && break
    sleep 0.1
done

if [ -n "$TRUST_ID" ]; then
    "$NATIVE" automate widget-click main-canvas "$TRUST_ID" >/dev/null
fi

"$NATIVE" automate assert "Connected" >/dev/null
sleep 0.3
"$NATIVE" automate widget-click main-canvas "$TERMINAL_ID" >/dev/null
sleep 0.1
"$NATIVE" automate widget-action main-canvas "$TERMINAL_ID" focus >/dev/null
"$NATIVE" automate widget-key main-canvas e "echo OARS_UI_OK" >/dev/null
"$NATIVE" automate widget-key main-canvas enter >/dev/null
"$NATIVE" automate assert "OARS_UI_OK" >/dev/null
"$NATIVE" automate widget-click main-canvas "$MONITOR_TAB_ID" >/dev/null
"$NATIVE" automate assert "Top processes" >/dev/null
sleep 3
"$NATIVE" automate snapshot >/dev/null
grep -q "CPU" "$AUTOMATION/snapshot.txt" || {
    echo "monitor did not show the CPU panel" >&2
    exit 1
}
grep -q "Load " "$AUTOMATION/snapshot.txt" || {
    echo "monitor did not receive the probe" >&2
    exit 1
}

# Verify live SFTP Files browser: browse, create folder, delete folder, toggle Local pane.
FILES_TAB_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=tab name="Files".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
if [ -z "$FILES_TAB_ID" ]; then
    echo "could not find Files tab button" >&2
    exit 1
fi
"$NATIVE" automate widget-click main-canvas "$FILES_TAB_ID" >/dev/null
"$NATIVE" automate assert "REMOTE SFTP" >/dev/null
sleep 0.5
"$NATIVE" automate snapshot >/dev/null
NEW_FOLDER_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="New folder".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
if [ -z "$NEW_FOLDER_ID" ]; then
    echo "could not find New folder button" >&2
    cat "$AUTOMATION/snapshot.txt" >&2
    exit 1
fi
"$NATIVE" automate widget-click main-canvas "$NEW_FOLDER_ID" >/dev/null
sleep 0.2
"$NATIVE" automate snapshot >/dev/null
FOLDER_INPUT_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=textbox name="Name or path".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
CREATE_BTN_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Create folder".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
SMOKE_DIR="oars-smoke-$$"
"$NATIVE" automate widget-click main-canvas "$FOLDER_INPUT_ID" >/dev/null
"$NATIVE" automate widget-key main-canvas o "$SMOKE_DIR" >/dev/null
sleep 0.2
"$NATIVE" automate widget-click main-canvas "$CREATE_BTN_ID" >/dev/null
"$NATIVE" automate assert "$SMOKE_DIR" >/dev/null

"$NATIVE" automate snapshot >/dev/null
DELETE_DIR_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Delete item".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
if [ -z "$DELETE_DIR_ID" ]; then
    echo "could not find delete button for $SMOKE_DIR" >&2
    cat "$AUTOMATION/snapshot.txt" >&2
    exit 1
fi
"$NATIVE" automate widget-click main-canvas "$DELETE_DIR_ID" >/dev/null
sleep 0.2
"$NATIVE" automate snapshot >/dev/null
CONFIRM_DEL_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Delete permanently".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
"$NATIVE" automate widget-click main-canvas "$CONFIRM_DEL_ID" >/dev/null
"$NATIVE" automate assert "Deleted" >/dev/null

"$NATIVE" automate snapshot >/dev/null
LOCAL_BTN_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Local files".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
"$NATIVE" automate widget-click main-canvas "$LOCAL_BTN_ID" >/dev/null
"$NATIVE" automate assert "LOCAL" >/dev/null
"$NATIVE" automate snapshot >/dev/null
HIDE_LOCAL_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Hide local".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
if [ -n "$HIDE_LOCAL_ID" ]; then
    "$NATIVE" automate widget-click main-canvas "$HIDE_LOCAL_ID" >/dev/null
fi

"$NATIVE" automate assert 'role=button name="Disconnect"' >/dev/null
"$NATIVE" automate snapshot >/dev/null
DISCONNECT_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Disconnect".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
"$NATIVE" automate widget-click main-canvas "$DISCONNECT_ID" >/dev/null
"$NATIVE" automate assert "Disconnected" >/dev/null

if [ ! -s "$DATA_DIR/known_hosts.json" ]; then
    echo "known host was not saved" >&2
    exit 1
fi
grep -q "$OARS_TEST_SSH_HOST" "$DATA_DIR/known_hosts.json" || {
    echo "known host does not contain the target host" >&2
    exit 1
}

"$NATIVE" automate assert 'role=button name="Connect"' >/dev/null
"$NATIVE" automate snapshot >/dev/null
CONNECT_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Connect".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
"$NATIVE" automate widget-click main-canvas "$CONNECT_ID" >/dev/null
"$NATIVE" automate assert 'role=button name="Disconnect"' >/dev/null
"$NATIVE" automate snapshot >/dev/null
if grep -q 'name="Trust and connect"' "$AUTOMATION/snapshot.txt"; then
    echo "known host was not reused on the second connection" >&2
    exit 1
fi
DISCONNECT_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Disconnect".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
"$NATIVE" automate widget-click main-canvas "$DISCONNECT_ID" >/dev/null
"$NATIVE" automate assert "Disconnected" >/dev/null

python3 - "$DATA_DIR/known_hosts.json" <<'PY_JSON'
import json
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    entries = json.load(handle)
entries[0]["fingerprint"] = "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
with open(path, "w", encoding="utf-8") as handle:
    json.dump(entries, handle)
PY_JSON

"$NATIVE" automate assert 'role=button name="Connect"' >/dev/null
"$NATIVE" automate snapshot >/dev/null
CONNECT_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Connect".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
"$NATIVE" automate widget-click main-canvas "$CONNECT_ID" >/dev/null
TRUST_ID=""
for _ in $(seq 1 100); do
    "$NATIVE" automate snapshot >/dev/null 2>&1 || true
    TRUST_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Trust and connect".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
    [ -n "$TRUST_ID" ] && break
    sleep 0.1
done
if [ -z "$TRUST_ID" ]; then
    echo "changed host key did not prompt for trust" >&2
    exit 1
fi
grep -q "The host key changed" "$AUTOMATION/snapshot.txt" || {
    echo "changed host key prompt did not include the warning" >&2
    exit 1
}
"$NATIVE" automate widget-click main-canvas "$TRUST_ID" >/dev/null
"$NATIVE" automate assert 'role=button name="Disconnect"' >/dev/null
"$NATIVE" automate snapshot >/dev/null
DISCONNECT_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Disconnect".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
"$NATIVE" automate widget-click main-canvas "$DISCONNECT_ID" >/dev/null
"$NATIVE" automate assert "Disconnected" >/dev/null

"$NATIVE" automate snapshot >/dev/null
KEY_PROFILE_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=listitem name="dev-key".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
if [ -z "$KEY_PROFILE_ID" ]; then
    echo "could not find the key profile" >&2
    exit 1
fi

"$NATIVE" automate widget-click main-canvas "$KEY_PROFILE_ID" >/dev/null
sleep 0.3
"$NATIVE" automate snapshot >/dev/null
grep -q 'role=listitem name="dev-key".*state=.*selected' "$AUTOMATION/snapshot.txt" || {
    echo "key profile was not selected" >&2
    exit 1
}

# Verify both panes are rendered side-by-side in the mosaic workspace.
CONNECT_COUNT="$(grep -c 'role=button name="Connect"' "$AUTOMATION/snapshot.txt" || true)"
if [ "$CONNECT_COUNT" -lt 2 ]; then
    echo "expected two panes in the mosaic layout, found $CONNECT_COUNT Connect buttons" >&2
    cat "$AUTOMATION/snapshot.txt" >&2
    exit 1
fi

# Verify layout picker and focus mode toggle cleanly.
LAYOUT_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Choose workspace layout".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
if [ -z "$LAYOUT_ID" ]; then
    echo "could not find the layout picker button" >&2
    cat "$AUTOMATION/snapshot.txt" >&2
    exit 1
fi
"$NATIVE" automate widget-click main-canvas "$LAYOUT_ID" >/dev/null
sleep 0.2
"$NATIVE" automate snapshot >/dev/null
COLUMNS_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=menuitem name="Columns — Keep every server at the same height".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
if [ -z "$COLUMNS_ID" ]; then
    echo "layout picker did not open Columns option" >&2
    cat "$AUTOMATION/snapshot.txt" >&2
    exit 1
fi
"$NATIVE" automate widget-click main-canvas "$COLUMNS_ID" >/dev/null
"$NATIVE" automate assert "Columns layout" >/dev/null

"$NATIVE" automate snapshot >/dev/null
FOCUS_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Focus pane".*/\1/p' "$AUTOMATION/snapshot.txt" | tail -1)"
if [ -z "$FOCUS_ID" ]; then
    echo "could not find the Focus pane button" >&2
    cat "$AUTOMATION/snapshot.txt" >&2
    exit 1
fi
"$NATIVE" automate widget-click main-canvas "$FOCUS_ID" >/dev/null
"$NATIVE" automate assert "Exit focus" >/dev/null
"$NATIVE" automate snapshot >/dev/null
EXIT_FOCUS_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Exit focus".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
"$NATIVE" automate widget-click main-canvas "$EXIT_FOCUS_ID" >/dev/null
sleep 0.2

save_credential "$DEV_PASSPHRASE"
"$NATIVE" automate snapshot >/dev/null
KEY_CONNECT_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Connect".*/\1/p' "$AUTOMATION/snapshot.txt" | tail -1)"
TERMINAL_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=textbox name="Terminal".*/\1/p' "$AUTOMATION/snapshot.txt" | head -1)"
"$NATIVE" automate widget-click main-canvas "$KEY_CONNECT_ID" >/dev/null
"$NATIVE" automate assert 'role=button name="Disconnect"' >/dev/null
sleep 0.3
"$NATIVE" automate widget-click main-canvas "$TERMINAL_ID" >/dev/null
"$NATIVE" automate widget-action main-canvas "$TERMINAL_ID" focus >/dev/null
"$NATIVE" automate widget-key main-canvas k "echo OARS_KEY_OK" >/dev/null
"$NATIVE" automate widget-key main-canvas enter >/dev/null
"$NATIVE" automate assert "OARS_KEY_OK" >/dev/null
"$NATIVE" automate snapshot >/dev/null
KEY_DISCONNECT_ID="$(sed -n 's/.*#\([0-9][0-9]*\) role=button name="Disconnect".*/\1/p' "$AUTOMATION/snapshot.txt" | tail -1)"
"$NATIVE" automate widget-click main-canvas "$KEY_DISCONNECT_ID" >/dev/null
"$NATIVE" automate assert "Disconnected" >/dev/null

echo "native SSH terminal smoke test passed"
