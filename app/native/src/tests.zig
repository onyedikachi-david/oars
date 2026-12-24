const std = @import("std");
const native_sdk = @import("native_sdk");
const main = @import("main.zig");
const app_module = @import("app.zig");
const core = @import("oars_core");
const servers = core.servers;
const ssh = core.ssh;

const canvas = native_sdk.canvas;
const testing = std.testing;

const AppUi = main.AppUi;
const Model = main.Model;
const Msg = main.Msg;
const Effects = main.Effects;

const sample_servers = [_]servers.Server{
    .{ .id = "1", .name = "prod-web-1", .host = "10.0.0.11", .user = "deploy" },
    .{ .id = "2", .name = "staging-db", .host = "10.0.0.21", .user = "ops" },
};

const AppMarkup = canvas.MarkupView(Model, Msg);

fn devEnv(name: [*:0]const u8) ?[]const u8 {
    const value = std.c.getenv(name) orelse return null;
    return std.mem.span(value);
}

fn buildTree(arena: std.mem.Allocator, model: *const Model) !AppUi.Tree {
    var view = try AppMarkup.init(arena, main.app_markup);
    var ui = AppUi.init(arena);
    const node = view.build(&ui, model) catch |err| {
        if (err == error.MarkupBuild) {
            std.debug.print("app.native:{d}:{d}: {s}\n", .{ view.diagnostic.line, view.diagnostic.column, view.diagnostic.message });
        }
        return err;
    };
    return ui.finalize(node);
}

fn findByText(widget: canvas.Widget, kind: canvas.WidgetKind, text: []const u8) ?canvas.Widget {
    if (widget.kind == kind and std.mem.eql(u8, widget.text, text)) return widget;
    for (widget.children) |child| {
        if (findByText(child, kind, text)) |found| return found;
    }
    return null;
}

fn expectByText(widget: canvas.Widget, kind: canvas.WidgetKind, text: []const u8) !canvas.Widget {
    return findByText(widget, kind, text) orelse {
        std.debug.print("no {t} with text \"{s}\" in the view\n", .{ kind, text });
        return error.WidgetNotFound;
    };
}

fn findByLabel(widget: canvas.Widget, kind: canvas.WidgetKind, label: []const u8) ?canvas.Widget {
    if (widget.kind == kind and std.mem.eql(u8, widget.semantics.label, label)) return widget;
    for (widget.children) |child| {
        if (findByLabel(child, kind, label)) |found| return found;
    }
    return null;
}

fn expectByLabel(widget: canvas.Widget, kind: canvas.WidgetKind, label: []const u8) !canvas.Widget {
    return findByLabel(widget, kind, label) orelse {
        std.debug.print("no {t} with label \"{s}\" in the view\n", .{ kind, label });
        return error.WidgetNotFound;
    };
}

test "selecting a server updates the model and the view" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.servers = &sample_servers;
    model.selected = "1";
    var fx = Effects.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;
    main.update(&model, .{ .open_server = "1" }, &fx);
    var tree = try buildTree(arena, &model);
    const staging = try expectByLabel(tree.root, .list_item, "staging-db");

    main.update(&model, tree.msgForPointer(staging.id, .up).?, &fx);
    try testing.expectEqualStrings("2", model.selected);
    try testing.expectEqualStrings("staging-db", model.selected_name());
    try testing.expectEqualStrings("10.0.0.21", model.selected_host());
    try testing.expect(!model.connected());

    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "staging-db");
}

test "ping core calls the Zig core and reports the result" {
    var model = main.initialModel();
    model.servers = &sample_servers;
    model.selected = "1";
    var fx = Effects.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;
    main.update(&model, .ping_core, &fx);
    try testing.expect(std.mem.indexOf(u8, model.core_note(), "'10.0.0.11'") != null);
    try testing.expectEqualStrings("Core call complete", model.status_line);
}

test "the shell builds and lays out through the native engine" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.servers = &sample_servers;
    model.selected = "1";
    var fx = Effects.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;
    main.update(&model, .{ .open_server = "1" }, &fx);
    const tree = try buildTree(arena, &model);

    _ = try expectByText(tree.root, .text, "Oars");
    _ = try expectByText(tree.root, .text, "Fleet");
    _ = try expectByLabel(tree.root, .list_item, "prod-web-1");

    var nodes: [8192]canvas.WidgetLayoutNode = undefined;
    const layout = try canvas.layoutWidgetTree(tree.root, native_sdk.geometry.RectF.init(0, 0, 1280, 820), &nodes);
    try testing.expect(layout.nodes.len > 0);
}

test "routing switches through typed messages" {
    var model = main.initialModel();
    model.servers = &sample_servers;
    model.selected = "1";
    var fx = Effects.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;
    main.update(&model, .{ .open_server = "1" }, &fx);
    try testing.expect(model.is_terminal());

    main.update(&model, .show_files, &fx);
    try testing.expect(model.is_files());
    try testing.expectEqualStrings("Files", model.route_title());

    main.update(&model, .show_monitor, &fx);
    try testing.expect(model.is_monitor());

    main.update(&model, .show_logs, &fx);
    try testing.expect(model.is_logs());

    main.update(&model, .open_settings, &fx);
    try testing.expect(model.is_settings());
}

test "the Oars SSH module links into the native app" {
    ssh.initGlobal();
}

test "each tab owns its own terminal key and session state" {
    var model = main.initialModel();
    model.servers = &sample_servers;
    var fx = Effects.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;

    main.update(&model, .{ .open_server = "1" }, &fx);
    try testing.expectEqual(@as(usize, 1), model.tabs_len);
    try testing.expectEqual(@as(u64, 1), model.terminal_key());

    main.update(&model, .{ .open_server = "2" }, &fx);
    try testing.expectEqual(@as(usize, 2), model.tabs_len);
    try testing.expectEqual(@as(usize, 1), model.active_tab);
    try testing.expectEqual(@as(u64, 2), model.terminal_key());
    try testing.expectEqual(@as(u64, 1), model.tabs[0].session.terminal_key);
    try testing.expectEqual(@as(u64, 2), model.tabs[1].session.terminal_key);

    // Switching tabs keeps both sessions and reports the active one.
    model.tabs[0].session.state = .ready;
    main.update(&model, .{ .activate_tab = 0 }, &fx);
    try testing.expect(model.connected());
    try testing.expectEqualStrings("Connected", model.status_text());
    try testing.expectEqual(@as(u64, 1), model.terminal_key());
    main.update(&model, .{ .activate_tab = 1 }, &fx);
    try testing.expect(!model.connected());
    try testing.expectEqualStrings("Disconnected", model.status_text());

    // Closing a tab frees its key; the next session reuses it.
    main.update(&model, .{ .close_tab = 0 }, &fx);
    try testing.expectEqual(@as(usize, 1), model.tabs_len);
    try testing.expectEqualStrings("2", model.selected);
    try testing.expectEqual(@as(u64, 2), model.terminal_key());
    main.update(&model, .{ .open_server = "1" }, &fx);
    try testing.expectEqual(@as(usize, 2), model.tabs_len);
    try testing.expectEqual(@as(u64, 1), model.terminal_key());

    main.update(&model, .{ .close_tab = 1 }, &fx);
    main.update(&model, .{ .close_tab = 0 }, &fx);
    try testing.expectEqual(@as(usize, 0), model.tabs_len);
    try testing.expect(!model.has_active_tab());
    try testing.expectEqualStrings("", model.selected);
}

test "the native app enables the full multi-pane terminal session capacity" {
    try testing.expect(native_sdk.terminal_sessions_enabled);
    try testing.expect(native_sdk.max_terminal_sessions >= app_module.max_tabs);
}

test "disconnecting one tab leaves other tab sessions intact" {
    var model = main.initialModel();
    model.servers = &sample_servers;
    var fx = Effects.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;

    main.update(&model, .{ .open_server = "1" }, &fx);
    main.update(&model, .{ .open_server = "2" }, &fx);
    model.tabs[0].session.state = .ready;
    model.tabs[1].session.state = .ready;
    main.update(&model, .disconnect_ssh, &fx);

    try testing.expectEqual(app_module.LinkState.offline, model.tabs[1].session.state);
    try testing.expectEqual(app_module.LinkState.ready, model.tabs[0].session.state);
    try testing.expect(!model.connected());

    main.update(&model, .{ .activate_tab = 0 }, &fx);
    try testing.expect(model.connected());
    try testing.expectEqualStrings("Connected", model.status_text());
}

test "monitor state is read from the active tab session" {
    var model = main.initialModel();
    model.servers = &sample_servers;
    var fx = Effects.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;

    main.update(&model, .{ .open_server = "1" }, &fx);
    model.tabs[0].session.monitor_snapshot.cpu.cores = 4;
    model.tabs[0].session.monitor_snapshot.cpu.load_1 = 0.5;
    main.update(&model, .{ .open_server = "2" }, &fx);
    model.tabs[1].session.monitor_snapshot.cpu.cores = 12;
    model.tabs[1].session.monitor_snapshot.cpu.load_1 = 2.5;

    try testing.expectEqual(@as(u32, 12), model.monitor_cores());
    try testing.expectEqual(@as(f32, 2.5), model.monitor_load_1());
    main.update(&model, .{ .activate_tab = 0 }, &fx);
    try testing.expectEqual(@as(u32, 4), model.monitor_cores());
    try testing.expectEqual(@as(f32, 0.5), model.monitor_load_1());
}

test "credential results route to the session that requested them" {
    var model = main.initialModel();
    model.servers = &sample_servers;
    var fx = Effects.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;

    main.update(&model, .{ .open_server = "1" }, &fx);
    main.update(&model, .connect_ssh, &fx);
    const first_key = model.tabs[0].session.pending_credential_key;
    try testing.expect(first_key != 0);

    main.update(&model, .{ .open_server = "2" }, &fx);
    main.update(&model, .connect_ssh, &fx);
    const second_key = model.tabs[1].session.pending_credential_key;
    try testing.expect(second_key != 0);
    try testing.expect(first_key != second_key);

    main.update(&model, .{ .credential_result = .{
        .key = first_key,
        .operation = .get,
        .outcome = .locked,
    } }, &fx);
    try testing.expectEqual(@as(usize, 0), model.tabs[0].session.pending_profile_len);
    try testing.expectEqual(@as(usize, 0), model.tabs[0].session.pending_credential_key);
    try testing.expectEqual(second_key, model.tabs[1].session.pending_credential_key);
}

test "the workspace caps open panes at the terminal key pool size" {
    const ids = [_][]const u8{
        "s1", "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9",
        "s10", "s11", "s12", "s13", "s14", "s15", "s16", "s17",
    };
    var storage: [ids.len]servers.Server = undefined;
    for (&storage, ids) |*server, id| {
        server.* = .{ .id = id, .name = id, .host = "10.0.0.1", .user = "ops" };
    }
    var model = main.initialModel();
    model.servers = &storage;
    var fx = Effects.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;

    for (ids[0..16], 0..) |id, index| {
        main.update(&model, .{ .open_server = id }, &fx);
        try testing.expectEqual(@as(u64, @intCast(index + 1)), model.terminal_key());
    }
    try testing.expectEqual(@as(usize, 16), model.tabs_len);
    main.update(&model, .{ .open_server = ids[16] }, &fx);
    try testing.expectEqual(@as(usize, 16), model.tabs_len);
    try testing.expectEqualStrings("All 16 panes are open", model.status_line);
}

test "the Oars SSH core connects to the dev sshd" {
    const host = devEnv("OARS_TEST_SSH_HOST") orelse return error.SkipZigTest;
    const port_text = devEnv("OARS_TEST_SSH_PORT") orelse return error.SkipZigTest;
    const user = devEnv("OARS_TEST_SSH_USER") orelse return error.SkipZigTest;
    const password = devEnv("OARS_TEST_SSH_PASSWORD") orelse return error.SkipZigTest;
    const port = std.fmt.parseInt(u16, port_text, 10) catch return error.SkipZigTest;
    const required = devEnv("OARS_TEST_SSH_REQUIRED") != null;

    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var session = try ssh.Session.init(testing.allocator);
    defer session.disconnect(io);
    session.connect(io, host, port) catch |err| {
        if (!required and (err == error.ConnectionFailed or err == error.Timeout)) return error.SkipZigTest;
        return err;
    };
    try session.authPassword(io, user, password);

    const channel = try session.openChannel(io);
    defer channel.close(io);
    try channel.requestPty(io, 80, 24);
    try channel.shell(io);

    const command = "echo OARS_SSH_OK\r";
    var sent: usize = 0;
    while (sent < command.len) {
        const n = channel.write(command[sent..]);
        if (n == 0) {
            try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake);
            continue;
        }
        sent += n;
    }

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(testing.allocator);
    var buffer: [4096]u8 = undefined;
    const deadline = std.Io.Timestamp.now(io, .real).nanoseconds + 10 * std.time.ns_per_s;
    while (std.Io.Timestamp.now(io, .real).nanoseconds < deadline) {
        switch (channel.read(&buffer)) {
            .data => |n| {
                try output.appendSlice(testing.allocator, buffer[0..n]);
                if (std.mem.indexOf(u8, output.items, "OARS_SSH_OK") != null) break;
            },
            .again => try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(20), .awake),
            .eof => break,
        }
    }
    try testing.expect(std.mem.indexOf(u8, output.items, "OARS_SSH_OK") != null);
}
