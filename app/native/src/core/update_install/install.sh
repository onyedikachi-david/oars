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
    # Replace only what the package ships, so other files in the folder stay.
    for item in "$new"/*; do
        name="${item##*/}"
        current="$OARS_UPDATE_TARGET/$name"
        if { [ ! -e "$current" ] || mv "$current" "$old/$name"; } && mv "$item" "$current"; then
            continue
        fi
        for saved in "$old"/*; do
            [ -e "$saved" ] || continue
            rm -rf "$OARS_UPDATE_TARGET/${saved##*/}"
            mv "$saved" "$OARS_UPDATE_TARGET/" || exit 1
        done
        fail
    done
fi

rm -rf "$stage"
rm -f "$OARS_UPDATE_FILE" "$OARS_UPDATE_DIR/install-failed"
relaunch
