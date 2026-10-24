# Native SDK patches

These patches apply to `vercel-labs/native` at `v0.11.0`. They remove the two blockers found during the migration research.

Apply them with `scripts/native-sdk-setup.sh`, or manually from the Native SDK checkout:

```sh
git apply /path/to/oars/native/patches/0001-live-media-surface.patch
git apply /path/to/oars/native/patches/0002-external-terminal-transport.patch
```

## 0001 - live media-surface compositing

Live software pixel hosts (Linux GTK, iOS, Android) already render each frame through the CPU reference renderer. `media-surface` textures are marked `presentation_only`, and the deterministic renderer skips them so goldens, screenshots, and replay marks never depend on producer output.

The patch adds an opt-in `ReferenceRenderSurface.withPresentationImages(true)` and enables it only on the live pixel presentation path. Deterministic screenshots and goldens keep the placeholder.

Production change: 22 insertions, 4 deletions, plus a regression test.

Evidence:

```sh
cd /path/to/native-sdk
zig build test-canvas --summary all
# 3/3 steps succeeded; 1142/1142 tests passed
```

The test renders a presentation-only texture twice: the deterministic surface keeps the clear color, the live surface composites the texture.

## 0003 - mobile app imports

The mobile embed library roots its `app` module at the mobile entry and imports only `native_sdk`. An app written with its own Zig modules cannot add those imports, and a desktop `main` that imports `runner` cannot serve as the mobile entry.

The patch adds `AppOptions.mobile_main`, `AppOptions.mobile_imports`, `AppOptions.mobile_imports_fn`, and `MobileLibOptions.mobile_imports`. The factory runs after the target and optimize mode are resolved, so an app can build a target-matched core module for iOS and Android.

Oars uses it to load `src/app.zig` as the mobile entry and import `oars_core`.

Evidence:

```sh
cd app/native
zig build lib -Dtarget=aarch64-ios --summary all
# 4/4 steps succeeded; lib/liboars-native.a installed
```

## 0002 - external terminal transport

The terminal widget and `ghostty-vt` are already transport-agnostic. Output enters through `notePtyEvent` / `Session.feedOutput`; input leaves through a small `PtyGateway` (`write` and `resize`). The patch adds:

- `TerminalSessions.feedExternal(key, bytes)` and `feedExternalExit(key)`.
- An `ExternalTransport` callback table.
- A dispatching gateway: external keys go to the app transport, local PTY keys stay on the effects path.
- `UiApp.setTerminalTransport`, `UiApp.feedTerminalBytes`, and `UiApp.feedTerminalExit`.
- A test covering feed, input, resize, and exit.

The built-in terminal widget, grid painter, selection, IME, scrollback, and `ghostty-vt` are unchanged.

Evidence:

```sh
cd /path/to/native-sdk/examples/workbench
zig build test --summary all
# 35/35 steps succeeded; 27/27 tests passed
```

The workbench test build needs Node 24 and the `@native-sdk/core` toolchain. The app itself does not.

## Upstream status

`0001` and `0002` are committed and pushed to the fork `onyedikachi-david/native`, rebased on current `vercel-labs/native` `main`:

| Branch | Commit | Test | Compare |
|---|---|---|---|
| `oars/live-media-surface` | `d8340aea` | `zig build test-canvas` 1148/1148 | https://github.com/vercel-labs/native/compare/main...onyedikachi-david:native:oars/live-media-surface?expand=1 |
| `oars/external-terminal-transport` | `237b7402` | `examples/workbench` tests 27/27 | https://github.com/vercel-labs/native/compare/main...onyedikachi-david:native:oars/external-terminal-transport?expand=1 |

`0003` is local only. It is applied by `scripts/native-sdk-setup.sh`; it has not been pushed to the fork yet.

Pull requests are not opened yet. Open them from the compare links, or ask for them to be opened.

If upstream accepts the changes, drop the local patches. If not, keep them in the pinned fork and rebase them monthly against the chosen Native SDK release.

## Rules

- Pin Native SDK exactly. Do not track `main`.
- Keep each patch small and covered by a test.
- Re-run both test commands after every rebase.
- Do not change the deterministic reference policy for screenshots or goldens.
- Do not add a fork-only API to Oars code without a removal plan.
