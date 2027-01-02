# Runs after Oars exits. All input arrives in OARS_UPDATE_* variables.
set -u

relaunch() {
    [ "$OARS_UPDATE_RELAUNCH" = 1 ] || return 0
    if [ "$OARS_UPDATE_KIND" = mac_app ]; then
        open "$OARS_UPDATE_TARGET"
    else
        "$OARS_UPDATE_EXE" >/dev/null 2>&1 &
    fi
}

fail() {
    printf '%s' "$OARS_UPDATE_VERSION" >"$OARS_UPDATE_DIR/install-failed"
    rm -rf "$stage"
    relaunch
    exit 1
}

if [ "$OARS_UPDATE_KIND" = mac_app ]; then
    stage="$(dirname "$OARS_UPDATE_TARGET")/.oars-update"
else
    stage="$OARS_UPDATE_TARGET/.oars-update"
fi
new="$stage/new"
old="$stage/old"

tries=0
while kill -0 "$OARS_UPDATE_PID" 2>/dev/null; do
    tries=$((tries + 1))
    [ "$tries" -lt 1200 ] || exit 1
    sleep 0.1
done

# Two closing windows each start a helper. The link names its owner, so a lock
# left by an interrupted helper can be told apart from one in use.
lock="$stage.lock"
tries=0
until ln -sn "$$" "$lock" 2>/dev/null; do
    owner="$(readlink "$lock" 2>/dev/null)"
    if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then
        # Only the helper holding this claim may remove the dead owner's lock, and
        # only while it is still that lock: another helper may have replaced it.
        if ln -sn "$$" "$lock.$owner" 2>/dev/null; then
            [ "$(readlink "$lock" 2>/dev/null)" != "$owner" ] || rm -f "$lock"
            rm -f "$lock.$owner"
        fi
    fi
    tries=$((tries + 1))
    [ "$tries" -lt 600 ] || exit 1
    sleep 0.1
done
trap 'rm -f "$lock"' EXIT

# The other helper already installed this package.
if [ ! -f "$OARS_UPDATE_FILE" ]; then
    relaunch
    exit 0
fi

rm -rf "$stage"
mkdir -p "$new" "$old" || fail

if [ "$OARS_UPDATE_KIND" = mac_app ]; then
    ditto -x -k "$OARS_UPDATE_FILE" "$new" || fail
    [ -x "$new/oars-native.app/Contents/MacOS/oars-native" ] || fail
    mv "$OARS_UPDATE_TARGET" "$old/app" || fail
    if ! mv "$new/oars-native.app" "$OARS_UPDATE_TARGET"; then
        rm -rf "$OARS_UPDATE_TARGET"
        # Keep the old copy on disk if it cannot be put back.
        mv "$old/app" "$OARS_UPDATE_TARGET" || exit 1
        fail
    fi
else
    tar -xzf "$OARS_UPDATE_FILE" -C "$new" --strip-components=1 || fail
    [ -x "$new/bin/oars-native" ] || fail
    # Replace only the files the package ships, so any others stay.
    (cd "$new" && find . ! -type d) >"$stage/files" || fail
    while IFS= read -r name; do
        current="$OARS_UPDATE_TARGET/$name"
        if mkdir -p "$(dirname "$current")" "$(dirname "$old/$name")" &&
            { [ ! -e "$current" ] || mv "$current" "$old/$name"; } &&
            mv "$new/$name" "$current"; then
            continue
        fi
        # Put back every file moved so far and drop the ones that were added.
        while IFS= read -r name; do
            current="$OARS_UPDATE_TARGET/$name"
            if [ -e "$old/$name" ]; then
                mv -f "$old/$name" "$current" || exit 1
            elif [ ! -e "$new/$name" ]; then
                rm -f "$current"
            fi
        done <"$stage/files"
        fail
    done <"$stage/files"
fi

rm -rf "$stage"
rm -f "$OARS_UPDATE_FILE" "$OARS_UPDATE_DIR/install-failed"
relaunch
