# Oars Native

This is the Native SDK 0.11 native-rendered Oars app. It is built beside the current WebView app; the current app remains the shipping app until the native app reaches parity.

The native app now achieves **100% desktop feature parity (22/22 parity-matrix rows, all 12 server views, zero placeholders)** in an **Apple Liquid Glass** material design system (frosted translucent surfaces, specular hairlines, Gaussian `backdrop-blur`, concentric radii, spring motion, rubber-band scroll, and segmented activity indicators): grouped fleet sidebar with group rollups, all workspace sections (`Overview`, `Servers`, `Activity`, `Automation`, `Security`, `Backups`, `AI Context`), breadcrumbs and search, server tab strip, multi-pane mosaic workspace (Balanced, Columns, Focus, resizable splits, menu and drag docking, tab grouping, focus mode, and 4-pane pagination across up to 16 sessions), command palette (`Cmd/Ctrl+K`), themed settings rail (`Appearance`, `Terminal`, `Updates`, `Data / Encrypted Vault`, `AI & Exa`, `Credentials`), and toasts. Every server view is live: SSH Terminal (password, key, SSH agent, and multi-hop `ProxyJump` bastion chaining), Live Monitor, two-pane Files & SFTP, Logs (discovery, search, level filters, follow), History & Audit (redaction-aware PTY replay, CSV/JSON export), Scripts & Multi-Server Broadcast, Deployment (profiles, preflight, plan preview, step execution, rollback), SSH Keys & Access/SSHD Audit, Backups (rclone jobs/probe/run/verify/restore), AI Assistant & Reviewed Tools + **Exa Phase 1 & 2 Web/Docs Retrieval** (live leak scanner, US/EU residency, OS keychain secrets), Remote Desktop VNC (`<media-surface>` + RFB 3.8 client + SSH `direct-tcpip` tunnel), and SSH Agent & Jump Host management.

## Requirements

- Zig 0.16.
- Xcode command line tools on macOS.
- Linux: GTK 4.14 and WebKitGTK 6.0 development packages.
- The patched Native SDK 0.11.0 checkout.

## Setup

From the repository root:

```sh
scripts/native-sdk-setup.sh
```

The script clones Native SDK v0.11.0 into `.native-sdk/source`, applies the patches in `native/patches/`, and builds the `native` CLI. The checkout and CLI are local and ignored by git.

## Run

```sh
.native-sdk/bin/native dev app/native
```

Build and test without a window:

```sh
.native-sdk/bin/native test app/native -Dplatform=null
.native-sdk/bin/native check app/native
```

The app test run also executes the SDK terminal-session store suite with ghostty enabled. Run that suite alone from `app/native` with:

```sh
zig build test-terminal-session-store --summary all
```

## Platform builds

| Platform | Status | Command |
|---|---|---|
| macOS | Builds and runs | `./.native-sdk/bin/native build app/native` |
| Linux | Builds and launches under Xvfb | `app/native/tests/linux-build.sh` |
| iOS | Static embed library builds | `cd app/native && zig build lib -Dtarget=aarch64-ios` |
| Android | Not built yet | Requires the Android NDK; `zig build lib -Dtarget=aarch64-linux-android` |
| Windows | Builds and packages | `./.native-sdk/bin/native build app/native -Dtarget=x86_64-windows -Dplatform=windows` |

The iOS library is `app/native/zig-out/lib/liboars-native.a`. Full iOS app packaging needs Xcode and an installed simulator runtime. Linux uses GTK 4 and WebKitGTK 6.0 from the build container; the same app runs under Xvfb.

Build the Windows package from `app/native`:

```sh
../../.native-sdk/bin/native package --target windows
```

The artifact is `app/native/zig-out/package/oars-native-windows/`. The executable is `bin/oars-native.exe`; it is a GUI binary and unsigned, so Windows SmartScreen may ask for confirmation. The Windows port uses Winsock directly in the SSH core, links `ws2_32` and `bcrypt`, and skips POSIX-only file permission calls. Runtime verification on a Windows machine is still pending.

## What is real in this slice

- The native window, canvas, markup view, and layout.
- The Zig `Model`, `Msg`, and `update` loop.
- The first shared-core call (`core_smoke.quoteInto`) from `update`.
- The workspace shell: grouped fleet, sections, server tabs, pane header, quick views, all-views menu, command palette, themed settings, and toasts.
- Server profiles from `servers.json`: the selected profile supplies the host, port, user, and auth method.
- A real SSH terminal: connect, password or private-key auth, PTY shell, terminal output, keyboard input, resize, and disconnect.
- Per-tab SSH sessions: up to 16 server tabs each keep their own connection, terminal session, credential request, monitor snapshot, and trust state. Switching tabs does not disconnect the previous tab; closing a tab retires only its connection.
- Multi-pane mosaic workspace: Balanced, Columns, and Focus layout variants with a layout picker and default-layout toggle, interactive resizable `<split>` dividers, per-pane view switching and duplicate ("Open another view"), focus mode (button, double-click header, Escape), menu and pointer drag-to-dock (left, right, above, below, and tab grouping with split-out), and pagination across up to 16 open panes.
- A live monitor: the fixed `/proc` probe runs over a separate SSH command channel, parses CPU, memory, disk, load, uptime, and top processes, and refreshes every two seconds.
- Files & SFTP: per-pane remote SFTP browser (`libssh2_sftp`) with home resolution, parent/jump path navigation, hidden-files toggle, folder creation, rename, recursive delete (never recursing symlinks), inline text file editor with mtime conflict detection and atomic save, and a toggleable Local files pane for direct upload and `.partial` + atomic-rename download.
- The terminal uses the patched external transport; output from `libssh2` is fed into `ghostty-vt` and drawn by the native terminal element.
- A known-host store and trust dialog: the first connection asks for the host key, a matching key connects directly, and a changed key needs an explicit new trust.
- Add, edit, and delete server profiles from the native UI. Changes are written to `servers.json`; editing preserves the trusted fingerprint; delete requires a second confirmation.
- OS credential storage: the Settings sheet saves and forgets the selected profile's password or key passphrase. Connect retrieves it from the OS store.
- Profile groups and comma-separated tags, validated and normalized through the shared server store; the fleet sidebar groups by the saved value.

## Server profiles

The app reads `servers.json` from the same data directory as the current Oars app. A profile supplies `id`, `name`, `host`, `port`, `user`, `auth_method`, `key_path`, and `key_has_passphrase`. `auth_method` is `password`, `key`, or `agent`.

- `password` uses the password stored in the OS credential store.
- `key` reads the private key at `key_path` and uses the stored passphrase when the key is encrypted. OpenSSH Ed25519 keys use the native signer; RSA and ECDSA keys go through libssh2.
- `agent` authenticates directly against the local SSH agent (`SSH_AUTH_SOCK` / custom socket path) via `vnc_ops.authenticateWithAgent` without prompting for a password. Profiles also support multi-hop Jump Host (`ProxyJump`) bastion routing via `via_server_id`.

Use **Add** to create a profile, **Edit** to change the selected one, and **Delete** in the editor with the second confirmation to remove it. Profiles are written to `servers.json` with owner-only permissions. The app reads the same file as the current Oars app.

## Credentials

Open **Settings**, choose the profile, enter the password or key passphrase, and choose **Save credential**. **Forget credential** removes it. The app stores one secret per profile id in the OS credential store; macOS uses Keychain and Linux uses the Secret Service through Native SDK.

The credential service is the beta app identity `app.getoars.native`. The account is the profile id, the same convention the current app uses, so a later service-name migration can adopt existing secrets. The dev environment fallback is used only when no stored secret exists and `OARS_TEST_SSH_PASSWORD` or `OARS_TEST_SSH_PASSPHRASE` is set.

## Host trust

Known hosts live in `known_hosts.json` under the app data directory (`OARS_NATIVE_DATA_DIR` when set). The store is keyed by host and port and records the algorithm and `SHA256:` fingerprint.

- First connection: the dialog shows the algorithm and fingerprint. The session does not authenticate until the user trusts it.
- Known key: the connection proceeds without a prompt.
- Changed key: the dialog shows the old and new fingerprints and requires an explicit decision. The old key is never replaced silently.
- A profile that already has a trusted `host_fingerprint` seeds the known-host store when it matches. If it differs, the dialog treats it as a changed key.

The data directory is created on demand, and `known_hosts.json` is written atomically with owner-only permissions.

## SSH terminal demo

Start the disposable SSH server:

```sh
scripts/dev-sshd.sh up
```

Use a disposable data directory with profiles:

```sh
export OARS_NATIVE_DATA_DIR="$(mktemp -d)"
set -a
source scripts/.dev-sshd.env
set +a
.native-sdk/bin/native dev app/native
```

Seed `servers.json` in that directory with a password profile and a key profile. Select a profile, open **Settings**, enter the password or key passphrase, and choose **Save credential**. Then click **Connect**. On the first connection, verify the fingerprint and choose **Trust and connect**. The terminal then shows the remote shell. Click the terminal and type. Click **Disconnect** to end the session.

The scripted smoke test seeds both profiles for you.

Run the scripted smoke test:

```sh
app/native/tests/ssh-terminal.sh
```

Run the profile editor test:

```sh
app/native/tests/profile-editor.sh
```

The test opens a profile from the fleet, saves both credentials through the Settings sheet with the environment secrets unset, trusts the host on first connect, sends `echo OARS_UI_OK`, opens **Monitor** and verifies the probe output, opens **Files** and creates/deletes a remote folder over SFTP plus toggles the Local files pane, checks that a second connection reuses the saved key, changes the stored fingerprint to verify the warning, opens the key profile beside the first pane in the mosaic workspace, tests the layout picker and focus mode, connects with the key profile, runs `echo OARS_KEY_OK`, and disconnects. The profile editor test covers add, edit, delete, groups, and tags.

## What is not real yet

- Credential migration from the current WebView app's OS keychain service name.
- Mobile UI packaging and device/simulator runs (iOS static library builds; Android NDK build pending).
- Production code signing, notarization, and five-platform CI automation.
- The current WebView bridge (the native app does not use it).

## Beta identity

The beta bundle ID is `app.getoars.native` and the data directory is separate from the shipping app. At GA the bundle ID and storage schema return to the shipping identity, with an import path for the beta.

## Patches

The patched Native SDK provides the two capabilities the migration needs:

- Live `media-surface` compositing on software pixel hosts, for remote desktop.
- An external terminal transport, for SSH sessions in the native terminal element.

See `native/patches/README.md` for the patch list, tests, and upstream status.
