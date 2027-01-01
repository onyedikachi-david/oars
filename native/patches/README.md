# Native SDK patches

These patches apply to `vercel-labs/native` at `v0.11.0`. They remove the blockers found during the migration research.

Apply all of them with `scripts/native-sdk-setup.sh`, or manually from the Native SDK checkout:

```sh
for patch in /path/to/oars/native/patches/*.patch; do git apply "$patch"; done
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

## 0004 - terminal session capacity

The runtime-owned terminal session store sized its table from
`effects.max_effect_ptys` (4 local PTY effect slots), so external SSH
sessions could not cover the workspace's 16 panes. The patch raises
`terminal_session.max_sessions` to `@max(16, effects.max_effect_ptys)` and
re-exports `terminal_sessions_enabled` and `max_terminal_sessions` from the
SDK root.

Oars opens up to 16 tabs, each with its own external terminal session.

Evidence:

```sh
cd app/native
zig build test-terminal-session-store --summary all
# 12/12 steps succeeded; 14/14 tests passed
```

The new SDK test opens eight external sessions beyond the local PTY
effect table, checks each one resolves its own grid, then exits and
respawns one key while the others keep their content. The app's
`build.zig` adds this step and runs it with `native test` because the app
opts into the real ghostty-backed `terminal_vt`.

## 0005 - linux libsecret schema ABI

`gtk_host.c` defined `native_sdk_secret_schema_t` with only `name`, `flags`,
and `attributes[32]`, omitting `libsecret`'s trailing private fields
(`gint reserved` and `gpointer reserved1..reserved7`), and placed
`native_sdk_credential_schema` in `.rodata` (`static const`). When
`libsecret`'s `_secret_schema_ref_if_nonstatic` inspected `schema->reserved`
past the end of the struct, it read non-zero adjacent bytes and attempted an
atomic increment inside read-only memory, causing a `SIGSEGV` on the first
credential lookup on Linux.

The patch appends the missing `reserved` and `reserved1..reserved7` fields
(zero-initialized so `libsecret` treats the schema as static) and guards
`native_sdk_load_secret_api` with `g_once_init_enter`/`g_once_init_leave` so
concurrent credential worker threads cannot race during `dlopen`/`dlsym`.

## 0006 - liquid glass surface contours

Floating MorphGlass menus (`<popover>` and `<menu-surface>`) attach visually to
their host bar or window edge via liquid meniscus flares and shoulder bridges
instead of detached rectangles, and glass-enabled dialogs/cards (`backdrop-blur="sm|md"`)
carry the same directional specular rim.

The patch adds:

- `SurfaceContour` (`rounded`, `drip_top`, `edge_left`, `edge_right`,
  `bridge_left`, `bridge_right`) packed into `WidgetStyle`'s existing 3-byte
  padding hole so `@sizeOf(Widget)` stays pinned at `792` bytes.
- Declarative `surface-contour` markup attribute (code `106` in `ui_schema.zig`)
  forwarded through `ElementOptions.surface_contour` and tracked by
  `widgetStylesEqual`.
- Cubic-Bezier meniscus and bridge `FillPath` contours plus a 3-layer
  directional specular `LinearGradient` `StrokePath` rim in
  `widget_render_surfaces.zig` (leaving the default `.rounded` path bit-for-bit
  unchanged), plus opt-in directional specular rims on `<dialog>`, `<drawer>`,
  `<sheet>`, and `<card>` surfaces when `backdrop-blur != none`.
- Regression tests in `widget_builtin_tests.zig` verifying default `.rounded`
  popovers and plain dialogs stay unchanged while contoured popovers and
  `backdrop-blur` dialogs emit the specular rim.

Evidence:

```sh
cd /path/to/native-sdk
zig build test-canvas --summary all
# 3/3 steps succeeded; 1143/1145 tests passed (2 skipped)
```

## 0007 - cross-platform localized glass refraction

Adds localized Liquid Glass backdrop blur, chroma saturation boost, and
perimeter edge refraction across **macOS**, **Linux / mobile**, and **Windows**
while keeping deterministic reference goldens untouched and `tokens.blur.scrim = 0`:

- **macOS (`src/platform/macos/appkit_host.m`)**: Adds a zero-readback Metal GPU
  fragment pipeline (`native_sdk_liquid_glass_fragment`) performing a 17-tap
  dual-ring Kawase blur, 1.45x chroma saturation lift, and perimeter SDF edge
  refraction via `MTLBlitCommandEncoder`, avoiding `waitUntilCompleted` CPU
  readback stalls (retaining CPU `vImage` fallback for transformed blurs).
- **Linux / Mobile (`src/primitives/canvas/reference_blur.zig`,
  `src/primitives/canvas/reference.zig`)**: Adds `referenceLiquidGlassSample`
  with identical 17-tap Kawase + perimeter SDF refraction + chroma lift on live
  pixel hosts (`composite_presentation_images == true`, cutting CPU blur taps
  by ~50x compared to full Gaussian gather) under a dedicated memo tag so
  deterministic golden/screenshot renders remain byte-for-byte identical.
  Covered by a unit test in `reference_blur.zig`.
- **Windows (`src/platform/windows/gpu_surface_renderer.cpp`)**: Extends the
  Direct2D `resumeAndDrawBlur` pass with 4-edge perimeter refraction bevels and
  a directional specular sheen gradient using pure `d2d1.h` APIs.

Oars pairs this with localized popover/dialog/toast blur tokens (`blur.sm` /
`blur.md`) while keeping `tokens.blur.scrim = 0` so full-window modals stay
60–120 FPS.

## Upstream status

`0001` and `0002` are committed and pushed to the fork `onyedikachi-david/native`, rebased on current `vercel-labs/native` `main`:

| Branch | Commit | Test | Compare |
|---|---|---|---|
| `oars/live-media-surface` | `d8340aea` | `zig build test-canvas` 1148/1148 | https://github.com/vercel-labs/native/compare/main...onyedikachi-david:native:oars/live-media-surface?expand=1 |
| `oars/external-terminal-transport` | `237b7402` | `examples/workbench` tests 27/27 | https://github.com/vercel-labs/native/compare/main...onyedikachi-david:native:oars/external-terminal-transport?expand=1 |

`0003`, `0004`, `0005`, `0006`, and `0007` are local only. They are applied by `scripts/native-sdk-setup.sh`; they have not been pushed to the fork yet.

Pull requests are not opened yet. Open them from the compare links, or ask for them to be opened.

If upstream accepts the changes, drop the local patches. If not, keep them in the pinned fork and rebase them monthly against the chosen Native SDK release.

## Rules

- Pin Native SDK exactly. Do not track `main`.
- Keep each patch small and covered by a test.
- Re-run both test commands after every rebase.
- Do not change the deterministic reference policy for screenshots or goldens.
- Do not add a fork-only API to Oars code without a removal plan.
