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

test {
    _ = @import("logs_ops.zig");
    _ = @import("ops_automation.zig");
    _ = @import("vnc_ops.zig");
    _ = @import("ops_security.zig");
}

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

fn countKind(widget: canvas.Widget, kind: canvas.WidgetKind) usize {
    var total: usize = if (widget.kind == kind) 1 else 0;
    for (widget.children) |child| total += countKind(child, kind);
    return total;
}

test "workspace mosaic renders balanced, columns, and focus variants with live layout" {
    const four_servers = [_]servers.Server{
        .{ .id = "s1", .name = "web-1", .host = "10.0.0.1", .user = "ops" },
        .{ .id = "s2", .name = "web-2", .host = "10.0.0.2", .user = "ops" },
        .{ .id = "s3", .name = "db-1", .host = "10.0.0.3", .user = "ops" },
        .{ .id = "s4", .name = "cache-1", .host = "10.0.0.4", .user = "ops" },
    };

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.servers = &four_servers;
    var fx = Effects.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;

    // 1 pane -> single
    main.update(&model, .{ .open_server = "s1" }, &fx);
    try testing.expect(model.is_workspace_single());
    try testing.expectEqual(@as(usize, 1), model.slot_a0().len);

    // 2 panes balanced -> horizontal 50/50 split
    main.update(&model, .{ .open_server = "s2" }, &fx);
    try testing.expect(model.is_workspace_split_h());
    try testing.expectApproxEqAbs(@as(f32, 0.5), model.split_main(), 0.01);
    try testing.expectEqual(@as(u64, 1), model.slot_a0()[0].pane_id);
    try testing.expectEqual(@as(u64, 2), model.slot_b0()[0].pane_id);

    // 3 panes balanced -> 56/44 left + 2 stacked right
    main.update(&model, .{ .open_server = "s3" }, &fx);
    try testing.expect(model.is_workspace_split_h());
    try testing.expectApproxEqAbs(@as(f32, 0.56), model.split_main(), 0.01);
    try testing.expect(model.b_has_second());
    try testing.expectEqual(@as(u64, 1), model.slot_a0()[0].pane_id);
    try testing.expectEqual(@as(u64, 2), model.slot_b0()[0].pane_id);
    try testing.expectEqual(@as(u64, 3), model.slot_b1()[0].pane_id);

    // 4 panes balanced -> 2x2 grid (.split_v with two horizontal splits)
    main.update(&model, .{ .open_server = "s4" }, &fx);
    try testing.expect(model.is_workspace_split_v());
    try testing.expect(model.a_is_split_h());
    try testing.expect(model.b_is_split_h());
    try testing.expectEqual(@as(u64, 1), model.slot_a0()[0].pane_id);
    try testing.expectEqual(@as(u64, 2), model.slot_a1()[0].pane_id);
    try testing.expectEqual(@as(u64, 3), model.slot_b0()[0].pane_id);
    try testing.expectEqual(@as(u64, 4), model.slot_b1()[0].pane_id);

    // Every pane's terminal renders and lays out simultaneously with real area.
    const balanced_tree = try buildTree(arena, &model);
    try testing.expectEqual(@as(usize, 4), countKind(balanced_tree.root, .terminal));
    const nodes = try arena.alloc(canvas.WidgetLayoutNode, 8192);
    const balanced_layout = try canvas.layoutWidgetTree(balanced_tree.root, native_sdk.geometry.RectF.init(0, 0, 1280, 820), nodes);
    var laid_out_terminals: usize = 0;
    for (balanced_layout.nodes) |node| {
        if (node.widget.kind == .terminal) {
            try testing.expect(node.frame.width > 100);
            try testing.expect(node.frame.height > 100);
            laid_out_terminals += 1;
        }
    }
    try testing.expectEqual(@as(usize, 4), laid_out_terminals);

    // Layout picker -> Columns (4 columns via nested splits)
    main.update(&model, .choose_layout_columns, &fx);
    try testing.expect(model.layout_is_columns());
    try testing.expect(model.is_workspace_split_h());
    try testing.expect(model.a_is_split_h());
    try testing.expect(model.b_is_split_h());
    const cols_tree = try buildTree(arena, &model);
    try testing.expectEqual(@as(usize, 4), countKind(cols_tree.root, .terminal));

    // Layout picker -> Focus (64/36 main pane + 3 stacked right)
    main.update(&model, .choose_layout_focus, &fx);
    try testing.expect(model.layout_is_focus());
    try testing.expect(model.is_workspace_split_h());
    try testing.expectApproxEqAbs(@as(f32, 0.64), model.split_main(), 0.01);
    try testing.expect(model.b_has_third());
    try testing.expectEqual(@as(u64, 4), model.slot_b2()[0].pane_id);

    // Save as default and verify new workspaces adopt it.
    main.update(&model, .save_default_layout, &fx);
    try testing.expectEqualStrings("Current default", model.layout_default_label());
    for (0..4) |_| main.update(&model, .{ .close_tab = 0 }, &fx);
    main.update(&model, .{ .open_server = "s1" }, &fx);
    main.update(&model, .{ .open_server = "s2" }, &fx);
    try testing.expect(model.layout_is_focus());
    try testing.expectApproxEqAbs(@as(f32, 0.64), model.split_main(), 0.01);
}

test "focus mode isolates one pane while preserving all sessions and restores the mosaic" {
    var model = main.initialModel();
    model.servers = &sample_servers;
    var fx = Effects.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;

    main.update(&model, .{ .open_server = "1" }, &fx);
    main.update(&model, .{ .open_server = "2" }, &fx);
    model.tabs[0].session.state = .ready;
    model.tabs[1].session.state = .ready;
    try testing.expect(model.is_workspace_split_h());

    // Focus pane 2.
    main.update(&model, .{ .focus_pane = 2 }, &fx);
    try testing.expect(model.is_focused());
    try testing.expect(model.is_workspace_single());
    try testing.expectEqual(@as(u64, 2), model.slot_a0()[0].pane_id);
    try testing.expectEqual(app_module.LinkState.ready, model.tabs[0].session.state);
    try testing.expectEqual(app_module.LinkState.ready, model.tabs[1].session.state);

    // Exit focus restores the 2-pane horizontal split.
    main.update(&model, .exit_focus, &fx);
    try testing.expect(!model.is_focused());
    try testing.expect(model.is_workspace_split_h());
    try testing.expectEqual(@as(u64, 1), model.slot_a0()[0].pane_id);
    try testing.expectEqual(@as(u64, 2), model.slot_b0()[0].pane_id);
}

test "docking moves panes, groups into tabs, splits out, and preserves custom splits" {
    var model = main.initialModel();
    model.servers = &sample_servers;
    var fx = Effects.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;

    main.update(&model, .{ .open_server = "1" }, &fx);
    main.update(&model, .{ .open_server = "2" }, &fx);

    // Dock pane 2 above pane 1.
    main.update(&model, .{ .dock_action = app_module.workspace.encodeDockAction(2, 1, .top) }, &fx);
    try testing.expect(model.is_workspace_split_v());
    try testing.expectEqual(@as(u64, 2), model.slot_a0()[0].pane_id);
    try testing.expectEqual(@as(u64, 1), model.slot_b0()[0].pane_id);

    // Group pane 2 as a tab with pane 1.
    main.update(&model, .{ .dock_action = app_module.workspace.encodeDockAction(2, 1, .tab) }, &fx);
    try testing.expect(model.is_workspace_single());
    try testing.expect(model.slot_a0()[0].has_group_tabs);
    try testing.expectEqual(@as(usize, 2), model.slot_a0_tabs().len);
    try testing.expectEqual(@as(u64, 2), model.slot_a0()[0].pane_id);

    // Switching grouped tab changes active pane inside the group.
    main.update(&model, .{ .activate_pane = 1 }, &fx);
    try testing.expectEqual(@as(u64, 1), model.slot_a0()[0].pane_id);

    // Split pane 1 back out of the tab group.
    main.update(&model, .{ .split_out_pane = 1 }, &fx);
    try testing.expect(model.is_workspace_split_h());
    try testing.expect(!model.slot_a0()[0].has_group_tabs);
    try testing.expectEqual(@as(u64, 2), model.slot_a0()[0].pane_id);
    try testing.expectEqual(@as(u64, 1), model.slot_b0()[0].pane_id);

    // Resizing the main divider updates the fraction and clamps to [0.18, 0.82].
    main.update(&model, .{ .resize_main = 0.72 }, &fx);
    try testing.expectApproxEqAbs(@as(f32, 0.72), model.split_main(), 0.01);
    main.update(&model, .{ .resize_main = 0.95 }, &fx);
    try testing.expectApproxEqAbs(@as(f32, 0.82), model.split_main(), 0.01);
}

test "pointer drag-to-dock commits valid drops and leaves layout intact on cancel" {
    var model = main.initialModel();
    model.servers = &sample_servers;
    var fx = Effects.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;

    main.update(&model, .{ .open_server = "1" }, &fx);
    main.update(&model, .{ .open_server = "2" }, &fx);
    try testing.expect(model.is_workspace_split_h());

    // Hover over the center of pane 2 (right half of workspace).
    main.update(&model, .{ .pane_drag = .{
        .sourceId = 1,
        .phase = 0,
        .x = 1020,
        .y = 420,
        .viewWidth = 1280,
        .viewHeight = 820,
    } }, &fx);
    try testing.expectEqual(@as(u8, @intFromEnum(app_module.workspace.SlotId.b0)), model.drag_target_slot);
    try testing.expect(std.mem.indexOf(u8, model.workspace_footer_hint(), "Group as tabs") != null);

    // Cancel leaves layout untouched.
    main.update(&model, .{ .pane_drag = .{
        .sourceId = 1,
        .phase = 2,
        .x = 1020,
        .y = 420,
        .viewWidth = 1280,
        .viewHeight = 820,
    } }, &fx);
    try testing.expect(model.is_workspace_split_h());
    try testing.expectEqual(@as(u64, 0), model.dragging_pane_id);

    // Drop on the center of pane 2 groups pane 1 with pane 2.
    main.update(&model, .{ .pane_drag = .{
        .sourceId = 1,
        .phase = 1,
        .x = 1020,
        .y = 420,
        .viewWidth = 1280,
        .viewHeight = 820,
    } }, &fx);
    try testing.expect(model.is_workspace_single());
    try testing.expectEqual(@as(usize, 2), model.slot_a0_tabs().len);
}

test "duplicate pane opens an independent session and panes show independent views" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.servers = &sample_servers;
    var fx = Effects.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;

    main.update(&model, .{ .open_server = "1" }, &fx);
    main.update(&model, .{ .duplicate_pane = 1 }, &fx);
    try testing.expectEqual(@as(usize, 2), model.tabs_len);
    try testing.expectEqualStrings("1", model.tabs[0].server_id);
    try testing.expectEqualStrings("1", model.tabs[1].server_id);
    try testing.expect(model.tabs[0].session.terminal_key != model.tabs[1].session.terminal_key);

    // Pane 1 shows Terminal while Pane 2 shows Monitor simultaneously.
    main.update(&model, .{ .set_pane_monitor = 2 }, &fx);
    const tree = try buildTree(arena, &model);
    try testing.expectEqual(@as(usize, 1), countKind(tree.root, .terminal));
    _ = try expectByText(tree.root, .text, "SYSTEM MONITOR");
}

test "workspaces with more than four panes paginate and follow active tabs" {
    const ids = [_][]const u8{ "s1", "s2", "s3", "s4", "s5", "s6" };
    var storage: [ids.len]servers.Server = undefined;
    for (&storage, ids) |*server, id| {
        server.* = .{ .id = id, .name = id, .host = "10.0.0.1", .user = "ops" };
    }
    var model = main.initialModel();
    model.servers = &storage;
    var fx = Effects.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;

    for (ids) |id| main.update(&model, .{ .open_server = id }, &fx);
    try testing.expect(model.workspace_has_pages());
    try testing.expectEqual(@as(u32, 2), model.workspace_page_total());
    try testing.expectEqual(@as(u32, 2), model.workspace_page_number());
    try testing.expect(model.is_workspace_split_h());

    main.update(&model, .prev_workspace_page, &fx);
    try testing.expectEqual(@as(u32, 1), model.workspace_page_number());
    try testing.expect(model.is_workspace_split_v());

    // Activating tab 5 jumps back to page 2.
    main.update(&model, .{ .activate_tab = 5 }, &fx);
    try testing.expectEqual(@as(u32, 2), model.workspace_page_number());
}

test "sftp path helpers, files view, dialogs, and editor render cleanly" {
    var size_buf: [24]u8 = undefined;
    try testing.expectEqualStrings("42 B", app_module.sftp_ops.formatSize(42, &size_buf));
    try testing.expectEqualStrings("2.0 KB", app_module.sftp_ops.formatSize(2048, &size_buf));
    try testing.expectEqualStrings("1.5 MB", app_module.sftp_ops.formatSize(1572864, &size_buf));

    var join_buf: [128]u8 = undefined;
    try testing.expectEqualStrings("/var/log/app.log", app_module.sftp_ops.joinRemotePath("/var/log", "app.log", &join_buf));
    try testing.expectEqualStrings("/etc", app_module.sftp_ops.joinRemotePath("/", "etc", &join_buf));
    try testing.expectEqualStrings("/var", app_module.sftp_ops.parentRemotePath("/var/log"));
    try testing.expectEqualStrings("/", app_module.sftp_ops.parentRemotePath("/var"));
    try testing.expectEqualStrings("/", app_module.sftp_ops.parentRemotePath("/"));

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.servers = &sample_servers;
    var fx = Effects.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;

    main.update(&model, .{ .open_server = "1" }, &fx);
    main.update(&model, .{ .set_pane_files = 1 }, &fx);
    try testing.expect(model.is_files());
    var tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "REMOTE SFTP");

    // Open New folder dialog and verify dialog validation & rendering.
    main.update(&model, .{ .files_open_mkdir = 1 }, &fx);
    try testing.expect(model.files_dialog_visible());
    main.update(&model, .{ .files_dialog_input_edit = .{ .insert_text = "bad/name" } }, &fx);
    main.update(&model, .files_dialog_submit, &fx);
    try testing.expect(model.files_dialog_has_error());
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .dialog, "New folder");
    main.update(&model, .files_dialog_close, &fx);
    try testing.expect(!model.files_dialog_visible());

    // Open inline file editor and verify dirty state + rendering.
    model.file_editor_open = true;
    model.file_editor_pane_id = 1;
    model.file_editor_buffer.set("hello=world\n");
    main.update(&model, .{ .file_editor_edit = .{ .insert_text = "# edit\n" } }, &fx);
    try testing.expectEqualStrings("Unsaved changes", model.file_editor_status());
    tree = try buildTree(arena, &model);
    _ = try expectByLabel(tree.root, .textarea, "File contents");
    main.update(&model, .file_editor_close, &fx);
    try testing.expect(!model.file_editor_visible());
}

test "the Oars SFTP worker lists, creates, edits, renames, transfers, and deletes on dev sshd" {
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
    defer session.sftpShutdown();
    session.connect(io, host, port) catch |err| {
        if (!required and (err == error.ConnectionFailed or err == error.Timeout)) return error.SkipZigTest;
        return err;
    };
    try session.authPassword(io, user, password);

    const stop = std.atomic.Value(bool).init(false);
    const sftp_ops = app_module.sftp_ops;

    // 1. Resolve home directory via list(".").
    var home_resp = sftp_ops.execute(testing.allocator, io, &session, &stop, &.{ .key = 1, .kind = .list, .path = @constCast(".") });
    defer home_resp.deinit(testing.allocator);
    try testing.expect(home_resp.ok);
    try testing.expect(home_resp.resolved_path.len > 0);

    // 2. Create a disposable remote directory.
    var dir_buf: [128]u8 = undefined;
    const remote_dir = try std.fmt.bufPrint(&dir_buf, "/tmp/oars-native-sftp-{d}", .{std.Io.Timestamp.now(io, .real).nanoseconds});
    var mkdir_resp = sftp_ops.execute(testing.allocator, io, &session, &stop, &.{ .key = 2, .kind = .mkdir, .path = @constCast(remote_dir) });
    defer mkdir_resp.deinit(testing.allocator);
    try testing.expect(mkdir_resp.ok);

    defer {
        var cleanup = sftp_ops.execute(testing.allocator, io, &session, &stop, &.{ .key = 99, .kind = .remove, .path = @constCast(remote_dir) });
        cleanup.deinit(testing.allocator);
    }

    // 3. Save a text file atomically and read it back.
    var file_buf: [160]u8 = undefined;
    const remote_file = try std.fmt.bufPrint(&file_buf, "{s}/note.txt", .{remote_dir});
    var save_resp = sftp_ops.execute(testing.allocator, io, &session, &stop, &.{
        .key = 3,
        .kind = .save,
        .path = @constCast(remote_file),
        .data = @constCast("hello native sftp\n"),
    });
    defer save_resp.deinit(testing.allocator);
    try testing.expect(save_resp.ok);

    var read_resp = sftp_ops.execute(testing.allocator, io, &session, &stop, &.{ .key = 4, .kind = .read, .path = @constCast(remote_file) });
    defer read_resp.deinit(testing.allocator);
    try testing.expect(read_resp.ok);
    try testing.expectEqualStrings("hello native sftp\n", read_resp.file_data);

    // 4. Conflict detection refuses stale mtime saves.
    var conflict_resp = sftp_ops.execute(testing.allocator, io, &session, &stop, &.{
        .key = 5,
        .kind = .save,
        .path = @constCast(remote_file),
        .data = @constCast("overwrite"),
        .expected_mtime = read_resp.file_mtime + 100,
    });
    defer conflict_resp.deinit(testing.allocator);
    try testing.expect(!conflict_resp.ok);
    try testing.expect(std.mem.indexOf(u8, conflict_resp.error_text, "Conflict") != null);

    // 5. Rename and verify in listing.
    var renamed_buf: [160]u8 = undefined;
    const remote_renamed = try std.fmt.bufPrint(&renamed_buf, "{s}/renamed.txt", .{remote_dir});
    var rename_resp = sftp_ops.execute(testing.allocator, io, &session, &stop, &.{
        .key = 6,
        .kind = .rename,
        .path = @constCast(remote_file),
        .path2 = @constCast(remote_renamed),
    });
    defer rename_resp.deinit(testing.allocator);
    try testing.expect(rename_resp.ok);

    var list_resp = sftp_ops.execute(testing.allocator, io, &session, &stop, &.{ .key = 7, .kind = .list, .path = @constCast(remote_dir) });
    defer list_resp.deinit(testing.allocator);
    try testing.expect(list_resp.ok);
    try testing.expectEqual(@as(usize, 1), list_resp.entries.len);
    try testing.expectEqualStrings("renamed.txt", list_resp.entries[0].display);

    // 6. Download to local temp file, verify contents, then upload back under a new name.
    var local_buf: [160]u8 = undefined;
    const local_copy = try std.fmt.bufPrint(&local_buf, "/tmp/oars-native-dl-{d}.txt", .{std.Io.Timestamp.now(io, .real).nanoseconds});
    defer std.Io.Dir.deleteFileAbsolute(io, local_copy) catch {};

    var dl_resp = sftp_ops.execute(testing.allocator, io, &session, &stop, &.{
        .key = 8,
        .kind = .download,
        .path = @constCast(remote_renamed),
        .path2 = @constCast(local_copy),
    });
    defer dl_resp.deinit(testing.allocator);
    try testing.expect(dl_resp.ok);
    const dl_bytes = try std.Io.Dir.cwd().readFileAlloc(io, local_copy, testing.allocator, .limited(4096));
    defer testing.allocator.free(dl_bytes);
    try testing.expectEqualStrings("hello native sftp\n", dl_bytes);

    var uploaded_buf: [160]u8 = undefined;
    const remote_uploaded = try std.fmt.bufPrint(&uploaded_buf, "{s}/uploaded.txt", .{remote_dir});
    var ul_resp = sftp_ops.execute(testing.allocator, io, &session, &stop, &.{
        .key = 9,
        .kind = .upload,
        .path = @constCast(local_copy),
        .path2 = @constCast(remote_uploaded),
    });
    defer ul_resp.deinit(testing.allocator);
    try testing.expect(ul_resp.ok);

    var verify_ul = sftp_ops.execute(testing.allocator, io, &session, &stop, &.{ .key = 10, .kind = .read, .path = @constCast(remote_uploaded) });
    defer verify_ul.deinit(testing.allocator);
    try testing.expect(verify_ul.ok);
    try testing.expectEqualStrings("hello native sftp\n", verify_ul.file_data);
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
