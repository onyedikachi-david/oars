const std = @import("std");
const runner = @import("runner");
const app = @import("app.zig");

pub const Model = app.Model;
pub const Msg = app.Msg;
pub const Effects = app.Effects;
pub const AppUi = app.AppUi;
pub const app_markup = app.app_markup;
pub const update = app.update;
pub const initialModel = app.initialModel;
pub const mobileOptions = app.mobileOptions;

pub fn main(init: std.process.Init) !void {
    app.prepare(init);

    const app_state = try app.OarsApp.create(std.heap.page_allocator, .{
        .name = "oars-native",
        .scene = app.shell_scene,
        .canvas_label = app.canvas_label,
        .update_fx = app.update,
        .init_fx = app.initFx,
        .tokens_fn = app.appTokens,
        .on_key = app.onKey,
        .on_chrome = app.onChrome,
        .on_appearance = app.onAppearance,
        .markup = .{ .source = app.app_markup, .watch_path = "src/app.native", .io = init.io },
    });

    app.setAppHandle(app_state);
    app_state.model = app.initialModel();
    app.loadInitialProfiles(&app_state.model);
    app.attachTerminalTransport(app_state);

    defer {
        app.shutdown();
        app_state.destroy();
        app.releaseArena();
        app.finishUpdates();
    }

    try runner.runWithOptions(app_state.app(), .{
        .app_name = "oars-native",
        .window_title = "Oars",
        .bundle_id = "app.getoars.native",
        .icon_path = "assets/icon.png",
        .default_frame = app.geometry.RectF.init(0, 0, app.window_width, app.window_height),
        // app.json has one style for every platform; the scene picks per platform.
        .titlebar = app.startup_titlebar,
        .js_window_api = false,
        .security = .{
            .permissions = &app.app_permissions,
            .navigation = .{ .allowed_origins = &.{ "zero://inline", "zero://app" } },
        },
    }, init);
}

test {
    _ = @import("tests.zig");
}
