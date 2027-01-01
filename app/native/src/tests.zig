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
    _ = @import("ai_ops.zig");
    _ = @import("morph_menu.zig");
    _ = @import("frames_store.zig");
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
    var set_loader = canvas.ui_markup.SourceSetLoader{ .set = &app_module.app_markup_sources };
    var diagnostic: canvas.ui_markup.MarkupErrorInfo = .{};
    const document = canvas.ui_markup.resolveImports(arena, "app.native", main.app_markup, set_loader.loader(), &diagnostic) catch |err| {
        std.debug.print("app.native import resolve failed ({s}:{d}:{d}): {s}\n", .{ diagnostic.path, diagnostic.line, diagnostic.column, diagnostic.message });
        return err;
    };
    var view = AppMarkup.fromDocument(try canvas.ui_markup.canonicalize(arena, document));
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
    _ = try expectByText(tree.root, .text, "Live resource use");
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

test "logs view renders Liquid Glass workspace and supports group, level, line count, search, custom path, and follow" {
    try app_module.verifyLogsChannelQueueForTest();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    defer app_module.deinitModelViews(&model);
    model.servers = &sample_servers;
    var fx = Effects.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;

    main.update(&model, .{ .open_server = "1" }, &fx);
    main.update(&model, .{ .set_pane_logs = 1 }, &fx);
    try testing.expect(model.is_logs());
    try testing.expect(model.slot_a0()[0].is_logs);

    // Empty Logs view builds cleanly with zero markup errors.
    var tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "LOG SOURCES");
    _ = try expectByText(tree.root, .text, "LOG STREAM");

    // Populate discovered sources and parsed log lines on tab 0's session.
    const alloc = std.heap.page_allocator;
    const raw_scan =
        "%BEGIN_DATE%\n1754000200\n%BEGIN_SCAN%\n" ++
        "/var/log/nginx/error.log\x00" ++ "4096\x00" ++ "1754000180\x00" ++ "640\x00" ++
        "/home/app/.pm2/logs/api-err.log\x00" ++ "1024\x00" ++ "1754000190\x00" ++ "644\x00" ++
        "/var/log/auth.log\x00" ++ "2048\x00" ++ "1754000100\x00" ++ "640\x00" ++
        "/srv/custom/worker.log\x00" ++ "512\x00" ++ "1754000195\x00" ++ "644\x00";
    model.tabs[0].session.logs_sources = try app_module.logs_ops.parseSources(alloc, raw_scan, "1\n1\n0\n1\n", 50);
    const raw_lines =
        "2026-01-01 INFO server listening on :8080\n" ++
        "2026-01-01 WARN cache miss ratio elevated\n" ++
        "2026-01-01 ERROR database pool exhausted\n" ++
        "2026-01-01 DEBUG request trace id=42\n" ++
        "plain startup line\n";
    model.tabs[0].session.logs_read_output = try app_module.logs_ops.parseLines(alloc, "/var/log/nginx/error.log", raw_lines, false, 200);

    // Select source 0 and verify view sync.
    main.update(&model, .{ .logs_select_source = 0 }, &fx);
    try testing.expectEqual(@as(usize, 4), model.logs_source_rows().len);
    try testing.expectEqual(@as(usize, 5), model.logs_line_rows().len);
    try testing.expect(model.slot_a0()[0].logs_has_selected);
    try testing.expectEqualStrings("/var/log/nginx/error.log", model.slot_a0()[0].logs_selected_path);

    // Group filtering pills.
    main.update(&model, .{ .logs_group_web = 1 }, &fx);
    try testing.expectEqual(@as(usize, 1), model.logs_source_rows().len);
    try testing.expect(model.slot_a0()[0].logs_group_web);
    main.update(&model, .{ .logs_group_runtime = 1 }, &fx);
    try testing.expectEqual(@as(usize, 1), model.logs_source_rows().len);
    main.update(&model, .{ .logs_group_system = 1 }, &fx);
    try testing.expectEqual(@as(usize, 1), model.logs_source_rows().len);
    main.update(&model, .{ .logs_group_custom = 1 }, &fx);
    try testing.expectEqual(@as(usize, 1), model.logs_source_rows().len);
    main.update(&model, .{ .logs_group_all = 1 }, &fx);
    try testing.expectEqual(@as(usize, 4), model.logs_source_rows().len);

    // Level filtering pills.
    main.update(&model, .{ .logs_level_err = 1 }, &fx);
    try testing.expectEqual(@as(usize, 1), model.logs_line_rows().len);
    try testing.expect(model.logs_line_rows()[0].is_err);
    main.update(&model, .{ .logs_level_warn = 1 }, &fx);
    try testing.expectEqual(@as(usize, 1), model.logs_line_rows().len);
    try testing.expect(model.logs_line_rows()[0].is_warn);
    main.update(&model, .{ .logs_level_info = 1 }, &fx);
    try testing.expectEqual(@as(usize, 1), model.logs_line_rows().len);
    try testing.expect(model.logs_line_rows()[0].is_info);
    main.update(&model, .{ .logs_level_debug = 1 }, &fx);
    try testing.expectEqual(@as(usize, 1), model.logs_line_rows().len);
    try testing.expect(model.logs_line_rows()[0].is_debug);
    main.update(&model, .{ .logs_level_all = 1 }, &fx);
    try testing.expectEqual(@as(usize, 5), model.logs_line_rows().len);

    // Live search filter over loaded lines.
    main.update(&model, .{ .logs_search_edit = .{ .insert_text = "database" } }, &fx);
    try testing.expectEqual(@as(usize, 1), model.logs_line_rows().len);
    try testing.expect(std.mem.indexOf(u8, model.logs_line_rows()[0].text, "database") != null);
    model.logs_search_buffer.clear();
    main.update(&model, .{ .logs_search_edit = .{ .insert_text = "" } }, &fx);
    try testing.expectEqual(@as(usize, 5), model.logs_line_rows().len);

    // Line count switching (200 / 500 / 1000).
    main.update(&model, .{ .logs_lines_500 = 1 }, &fx);
    try testing.expect(model.slot_a0()[0].logs_lines_500);
    main.update(&model, .{ .logs_lines_1000 = 1 }, &fx);
    try testing.expect(model.slot_a0()[0].logs_lines_1000);
    main.update(&model, .{ .logs_lines_200 = 1 }, &fx);
    try testing.expect(model.slot_a0()[0].logs_lines_200);

    // Follow toggle.
    main.update(&model, .{ .logs_toggle_follow = 1 }, &fx);
    try testing.expect(model.slot_a0()[0].logs_following);
    try testing.expectEqualStrings("Following", model.slot_a0()[0].logs_follow_label);
    main.update(&model, .{ .logs_toggle_follow = 1 }, &fx);
    try testing.expect(!model.slot_a0()[0].logs_following);
    try testing.expectEqualStrings("Follow", model.slot_a0()[0].logs_follow_label);

    // Custom log path validation + addition.
    main.update(&model, .{ .logs_custom_path_edit = .{ .insert_text = "relative/bad.log" } }, &fx);
    main.update(&model, .{ .logs_add_custom_path = 1 }, &fx);
    try testing.expect(model.slot_a0()[0].logs_has_error);
    model.logs_custom_path_buffer.clear();
    main.update(&model, .{ .logs_custom_path_edit = .{ .insert_text = "/srv/app/extra.log" } }, &fx);
    main.update(&model, .{ .logs_add_custom_path = 1 }, &fx);
    try testing.expect(!model.slot_a0()[0].logs_has_error);
    try testing.expectEqualStrings("/srv/app/extra.log", model.slot_a0()[0].logs_selected_path);
    try testing.expectEqualStrings("", model.logs_custom_path_text());

    // Build & lay out populated Liquid Glass Logs workspace.
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "2026-01-01 ERROR database pool exhausted");
    const nodes = try arena.alloc(canvas.WidgetLayoutNode, 8192);
    const layout = try canvas.layoutWidgetTree(tree.root, native_sdk.geometry.RectF.init(0, 0, 1280, 820), nodes);
    try testing.expect(layout.nodes.len > 0);

    main.update(&model, .{ .close_tab = 0 }, &fx);
}

test "history and audit journal wire into Overview, Activity, per-server History, replay, export, and clear" {
    const io = testing.io;
    const now = std.Io.Timestamp.now(io, .real).nanoseconds;
    var dir_buf: [160]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, "/tmp/oars-native-history-test-{d}", .{now});
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    try app_module.initHistoryJournalForDir(io, dir);
    defer app_module.deinitHistoryJournal();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    defer app_module.deinitModelViews(&model);
    model.servers = &sample_servers;
    var fx = Effects.init(testing.allocator);
    defer fx.deinit();
    fx.executor = .fake;

    // Record clean & secret-bearing commands across two servers + audit entries.
    app_module.recordHistoryCommand(&model, .{
        .server_id = "1",
        .kind = "exec",
        .command = "systemctl reload nginx",
        .exit = 0,
        .duration_ms = 25,
        .output_snippet = "reloaded ok",
    });
    app_module.recordHistoryCommand(&model, .{
        .server_id = "1",
        .kind = "exec",
        .command = "export API_KEY=topsecret999 && curl https://internal.local",
        .exit = 1,
        .duration_ms = 110,
        .output_snippet = "unauthorized",
    });
    app_module.recordHistoryCommand(&model, .{
        .server_id = "2",
        .kind = "exec",
        .command = "pg_isready",
        .exit = 0,
        .duration_ms = 8,
    });
    app_module.recordAuditEvent(&model, "ssh.connect", "1", "", "ok", "10.0.0.11");
    app_module.recordAuditEvent(&model, "logs.clear", "2", "/var/log/syslog", "ok", "Truncated remote log");

    // 1. Overview Recent Activity card shows live entries instead of static placeholder.
    main.update(&model, .show_overview, &fx);
    try testing.expect(!model.recent_activity_empty());
    try testing.expect(model.recent_activity_rows().len >= 2);
    var tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "Recent activity");
    _ = try expectByText(tree.root, .text, "ssh.connect");

    // 2. Top-level Activity section renders Commands & Audit tabs and filters by search.
    main.update(&model, .show_activity, &fx);
    try testing.expectEqual(@as(usize, 3), model.history_rows().len);
    try testing.expectEqual(@as(usize, 2), model.audit_rows().len);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "systemctl reload nginx");

    main.update(&model, .{ .history_search_edit = .{ .insert_text = "nginx" } }, &fx);
    try testing.expectEqual(@as(usize, 1), model.history_rows().len);
    model.history_search_buffer.clear();
    main.update(&model, .{ .history_search_edit = .{ .insert_text = "" } }, &fx);
    try testing.expectEqual(@as(usize, 3), model.history_rows().len);

    main.update(&model, .history_tab_audit, &fx);
    try testing.expect(model.history_showing_audit());
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "logs.clear");
    main.update(&model, .history_tab_commands, &fx);

    // 3. Per-server History pane view scopes automatically to server "1".
    main.update(&model, .{ .open_server = "1" }, &fx);
    main.update(&model, .{ .set_pane_history = 1 }, &fx);
    try testing.expect(model.is_history());
    try testing.expect(model.slot_a0()[0].is_history);
    try testing.expectEqual(@as(usize, 2), model.history_rows().len);
    try testing.expectEqual(@as(usize, 1), model.audit_rows().len);

    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "COMMAND HISTORY");
    _ = try expectByText(tree.root, .text, "Scoped to prod-web-1");

    // Verify Command Palette includes History when a tab is open.
    main.update(&model, .open_palette, &fx);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .list_item, "History");
    main.update(&model, .close_palette, &fx);

    // 4. Redaction-aware Replay: redacted command warns and refuses auto-replay.
    var redacted_idx: ?usize = null;
    var clean_idx: ?usize = null;
    for (model.history_rows(), 0..) |row, idx| {
        if (row.redacted) redacted_idx = idx;
        if (std.mem.eql(u8, row.command, "systemctl reload nginx")) clean_idx = idx;
    }
    try testing.expect(redacted_idx != null);
    try testing.expect(clean_idx != null);

    try app_module.attachMockConnectionForTest(&model, 0);
    defer app_module.detachMockConnectionForTest(&model, 0);

    main.update(&model, .{ .history_replay = redacted_idx.? }, &fx);
    try testing.expect(model.is_history());
    try testing.expect(std.mem.indexOf(u8, model.toast_text(), "secrets") != null);

    // Clean command replays directly into connected SSH PTY, switches to Terminal, and logs audit.
    main.update(&model, .{ .history_replay = clean_idx.? }, &fx);
    try testing.expect(model.is_terminal());
    var pty_buf: [256]u8 = undefined;
    const sent = app_module.takeMockConnectionInputForTest(&model, 0, &pty_buf);
    try testing.expectEqualStrings("systemctl reload nginx\r", sent);

    // Switch back to History and verify history.replay audit entry was recorded.
    main.update(&model, .{ .set_pane_history = 1 }, &fx);
    try testing.expectEqual(@as(usize, 2), model.audit_rows().len);
    try testing.expectEqualStrings("history.replay", model.audit_rows()[0].action_type);

    // 5. Export CSV and JSON write redacted files into data/exports with toast path.
    main.update(&model, .history_export_csv, &fx);
    try testing.expect(std.mem.startsWith(u8, model.toast_text(), "Exported "));
    const csv_path_start = std.mem.indexOf(u8, model.toast_text(), " to ").? + 4;
    const csv_path = model.toast_text()[csv_path_start..];
    const csv_bytes = try std.Io.Dir.cwd().readFileAlloc(io, csv_path, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(csv_bytes);
    try testing.expect(std.mem.startsWith(u8, csv_bytes, "id,operation_id,timestamp_ns,"));
    try testing.expect(std.mem.indexOf(u8, csv_bytes, "topsecret999") == null);

    main.update(&model, .history_export_json, &fx);
    const json_path_start = std.mem.indexOf(u8, model.toast_text(), " to ").? + 4;
    const json_path = model.toast_text()[json_path_start..];
    const json_bytes = try std.Io.Dir.cwd().readFileAlloc(io, json_path, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(json_bytes);
    try testing.expect(std.mem.startsWith(u8, json_bytes, "[{"));
    try testing.expect(std.mem.indexOf(u8, json_bytes, "topsecret999") == null);

    // 6. Two-step Clear confirmation clears the journal cleanly.
    main.update(&model, .history_clear, &fx);
    try testing.expectEqualStrings("Confirm clear", model.history_clear_label());
    try testing.expect(!model.history_rows_empty());
    main.update(&model, .history_clear, &fx);
    try testing.expect(model.history_rows_empty());
    try testing.expectEqualStrings("Command history cleared", model.toast_text());

    // Audit tab clear works too.
    main.update(&model, .history_tab_audit, &fx);
    try testing.expect(!model.audit_rows_empty());
    main.update(&model, .history_clear, &fx);
    main.update(&model, .history_clear, &fx);
    try testing.expect(model.audit_rows_empty());
    try testing.expectEqualStrings("Audit trail cleared", model.toast_text());

    app_module.detachMockConnectionForTest(&model, 0);
    main.update(&model, .{ .close_tab = 0 }, &fx);
}

test "ops_cmd channel, scripts CRUD, broadcast, deploy profiles, and automation Liquid Glass views render cleanly" {
    try app_module.verifyOpsCmdChannelQueueForTest();

    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir_path);

    try app_module.initAutomationStoresForDir(io, dir_path);
    defer app_module.deinitAutomationStores();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.servers = &sample_servers;
    var fx = Effects.init(arena);

    // 1. Top-level Automation section renders Scripts and Deploy tabs.
    main.update(&model, .show_automation, &fx);
    var tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .button, "New Script");

    // 2. Create a saved script via editor modal.
    main.update(&model, .scripts_open_new, &fx);
    main.update(&model, .{ .scripts_editor_name_edit = .{ .insert_text = "Restart Nginx" } }, &fx);
    main.update(&model, .{ .scripts_editor_desc_edit = .{ .insert_text = "Reloads nginx safely" } }, &fx);
    main.update(&model, .{ .scripts_editor_body_edit = .{ .insert_text = "sudo systemctl reload nginx" } }, &fx);
    main.update(&model, .scripts_editor_save, &fx);
    try testing.expect(!model.script_editor_visible());
    try testing.expectEqual(@as(usize, 1), model.scripts_rows().len);

    // 3. Open server tab, switch to Scripts view, and render cleanly.
    main.update(&model, .{ .open_server = "1" }, &fx);
    main.update(&model, .{ .set_pane_scripts = 1 }, &fx);
    try testing.expect(model.slot_a0()[0].is_scripts);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "Restart Nginx");

    // Verify Command Palette includes Scripts and Deploy.
    main.update(&model, .open_palette, &fx);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .list_item, "Scripts");
    _ = try expectByText(tree.root, .list_item, "Deploy");
    main.update(&model, .close_palette, &fx);

    // 4. Switch to Deploy view, create a deployment profile, and verify plan preview renders.
    main.update(&model, .{ .set_pane_deploy = 1 }, &fx);
    try testing.expect(model.slot_a0()[0].is_deploy);
    main.update(&model, .deploy_open_new, &fx);
    main.update(&model, .{ .deploy_editor_name_edit = .{ .insert_text = "api-web" } }, &fx);
    main.update(&model, .{ .deploy_editor_repo_edit = .{ .insert_text = "https://github.com/example/api-web.git" } }, &fx);
    main.update(&model, .{ .deploy_editor_folder_edit = .{ .insert_text = "/srv/api-web" } }, &fx);
    main.update(&model, .{ .deploy_editor_domain_edit = .{ .insert_text = "api.example.com" } }, &fx);
    main.update(&model, .deploy_editor_save, &fx);
    try testing.expect(!model.deploy_editor_visible());
    try testing.expectEqual(@as(usize, 1), model.deploy_profile_rows().len);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "api-web");

    // 5. Switch Automation section to Deploy tab and render cleanly.
    main.update(&model, .{ .close_tab = 0 }, &fx);
    main.update(&model, .show_automation, &fx);
    main.update(&model, .automation_tab_deploy, &fx);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "api-web");
}

test "Slice 3.3: SSH Keys and Access Management wire into Keys pane and Security section with reviewed plans and export" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir_path);

    try app_module.initHistoryJournalForDir(io, dir_path);
    defer app_module.deinitHistoryJournal();
    try app_module.initSecurityStoresForDir(io, dir_path);
    defer app_module.deinitSecurityStores();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    defer app_module.deinitModelViews(&model);
    model.servers = &sample_servers;
    var fx = Effects.init(arena);

    // 1. Open server tab, switch to Keys pane, and verify Command Palette has Keys & Backups.
    main.update(&model, .{ .open_server = "1" }, &fx);
    main.update(&model, .open_palette, &fx);
    var tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .list_item, "Keys");
    _ = try expectByText(tree.root, .list_item, "Backups");
    main.update(&model, .close_palette, &fx);

    main.update(&model, .{ .set_pane_keys = 1 }, &fx);
    try testing.expect(model.is_keys());
    try testing.expect(model.slot_a0()[0].is_keys);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "AUTHORIZED KEYS");

    // 2. Attach mock connection and scan authorized_keys over .keys_op.
    try app_module.attachMockConnectionForTest(&model, 0);
    defer app_module.detachMockConnectionForTest(&model, 0);

    main.update(&model, .{ .keys_scan_pane = 1 }, &fx);
    var scan_req = app_module.takeMockConnectionOpsCmdForTest(&model, 0) orelse return error.MissingRequest;
    defer scan_req.deinit(std.heap.page_allocator);
    try testing.expectEqual(app_module.OpsCmdTag.keys_op, scan_req.tag);
    try testing.expectEqualStrings("read_keys", scan_req.item_id);

    const sample_ak =
        "# managed\n" ++
        "restrict,command=\"internal-sftp -R\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBs5Tnge2MIGi6Zcyo04aosYAQ+iwk4hKYUNpIHkyMQt alice@laptop\n" ++
        "bad-key-line\n";
    try app_module.completeMockConnectionOpsCmdForTest(&model, 0, scan_req.key, .keys_op, "read_keys", true, 0, sample_ak, "");
    main.update(&model, .{ .drain = .{ .key = 1, .outcome = .fired } }, &fx);
    try testing.expectEqual(@as(usize, 2), model.keys_rows().len);
    try testing.expectEqualStrings("ssh-ed25519", model.keys_rows()[0].key_type);
    try testing.expectEqualStrings("alice@laptop", model.keys_rows()[0].comment);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "alice@laptop");

    // 3. Generate local Ed25519 keypair, build Add Key plan, and apply over .keys_op.
    main.update(&model, .{ .keys_comment_edit = .{ .insert_text = "ops@oars-test" } }, &fx);
    main.update(&model, .keys_generate_ed25519, &fx);
    try testing.expect(std.mem.startsWith(u8, model.keys_pubkey_text(), "ssh-ed25519 "));
    try testing.expect(std.mem.indexOf(u8, model.toast_text(), "SHA256:") != null);

    main.update(&model, .keys_plan_add, &fx);
    try testing.expect(model.keys_plan_visible());
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "REVIEWED KEY MUTATION PLAN");

    main.update(&model, .keys_apply_plan, &fx);
    var add_req = app_module.takeMockConnectionOpsCmdForTest(&model, 0) orelse return error.MissingRequest;
    defer add_req.deinit(std.heap.page_allocator);
    try testing.expectEqual(app_module.OpsCmdTag.keys_op, add_req.tag);
    try testing.expectEqualStrings("apply_add", add_req.item_id);
    try app_module.completeMockConnectionOpsCmdForTest(&model, 0, add_req.key, .keys_op, "apply_add", true, 0, "", "");
    main.update(&model, .{ .drain = .{ .key = 1, .outcome = .fired } }, &fx);
    try testing.expect(!model.keys_plan_visible());
    try testing.expectEqual(@as(usize, 3), model.keys_rows().len);

    // 4. Plan revoke and rotate previews cleanly.
    main.update(&model, .{ .keys_plan_revoke = 0 }, &fx);
    try testing.expect(model.keys_plan_visible());
    main.update(&model, .keys_cancel_plan, &fx);
    try testing.expect(!model.keys_plan_visible());

    main.update(&model, .{ .keys_plan_rotate = 0 }, &fx);
    try testing.expect(model.keys_plan_visible());
    main.update(&model, .keys_cancel_plan, &fx);

    // 5. Switch to Access & SSHD tab, audit access, parse users & sshd posture, harden SSHD, and export CSV/JSON.
    main.update(&model, .security_tab_access, &fx);
    try testing.expect(model.security_showing_access());
    main.update(&model, .{ .access_audit_pane = 1 }, &fx);
    var audit_req = app_module.takeMockConnectionOpsCmdForTest(&model, 0) orelse return error.MissingRequest;
    defer audit_req.deinit(std.heap.page_allocator);
    try testing.expectEqual(app_module.OpsCmdTag.access_op, audit_req.tag);
    try testing.expectEqualStrings("probe", audit_req.item_id);

    const probe_out =
        "%BEGIN_PASSWD%\n" ++
        "root:x:0:0:root:/root:/bin/bash\n" ++
        "daemon:x:1:1:daemon:/usr/sbin:/usr/sbin/nologin\n" ++
        "deploy:x:1000:1000:Deploy:/home/deploy:/bin/bash\n" ++
        "%BEGIN_SUDO%\n" ++
        "User deploy may run:\n" ++
        " (ALL : ALL) NOPASSWD: ALL\n" ++
        "%BEGIN_SSHD%\n" ++
        "permitrootlogin yes\n" ++
        "passwordauthentication yes\n" ++
        "pubkeyauthentication yes\n" ++
        "authorizedkeysfile .ssh/authorized_keys\n";
    try app_module.completeMockConnectionOpsCmdForTest(&model, 0, audit_req.key, .access_op, "probe", true, 0, probe_out, "");
    main.update(&model, .{ .drain = .{ .key = 1, .outcome = .fired } }, &fx);

    try testing.expectEqual(@as(usize, 2), model.access_user_rows().len);
    try testing.expectEqualStrings("yes", model.access_permit_root_text());
    try testing.expectEqualStrings("yes", model.access_password_auth_text());
    try testing.expect(model.access_has_sshd_warnings());
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "SSHD AUDIT POSTURE");
    _ = try expectByText(tree.root, .text, "deploy");

    // Reviewed Harden SSHD plan preview + apply.
    main.update(&model, .access_plan_harden, &fx);
    try testing.expect(model.access_plan_visible());
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "REVIEWED ACCESS PLAN");
    main.update(&model, .access_apply_plan, &fx);
    for (0..3) |step_i| {
        var step_req = app_module.takeMockConnectionOpsCmdForTest(&model, 0) orelse return error.MissingRequest;
        defer step_req.deinit(std.heap.page_allocator);
        var id_buf: [24]u8 = undefined;
        const expected_id = try std.fmt.bufPrint(&id_buf, "plan_step:{d}", .{step_i});
        try testing.expectEqualStrings(expected_id, step_req.item_id);
        try app_module.completeMockConnectionOpsCmdForTest(&model, 0, step_req.key, .access_op, expected_id, true, 0, "", "");
        main.update(&model, .{ .drain = .{ .key = 1, .outcome = .fired } }, &fx);
    }
    try testing.expect(!model.access_plan_visible());

    // CSV & JSON access map export write valid files.
    main.update(&model, .access_export_csv, &fx);
    try testing.expect(std.mem.startsWith(u8, model.toast_text(), "Exported access map to "));
    const csv_path = model.toast_text()["Exported access map to ".len..];
    const csv_bytes = try std.Io.Dir.cwd().readFileAlloc(io, csv_path, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(csv_bytes);
    try testing.expect(csv_bytes.len > 0);

    main.update(&model, .access_export_json, &fx);
    const json_path = model.toast_text()["Exported access map to ".len..];
    const json_bytes = try std.Io.Dir.cwd().readFileAlloc(io, json_path, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(json_bytes);
    try testing.expect(json_bytes.len > 0);

    // 6. Top-level Security section renders cleanly on both tabs.
    app_module.detachMockConnectionForTest(&model, 0);
    main.update(&model, .{ .close_tab = 0 }, &fx);
    main.update(&model, .show_security, &fx);
    try testing.expect(model.is_security());
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "SSHD AUDIT POSTURE");
    main.update(&model, .security_tab_keys, &fx);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "AUTHORIZED KEYS");
}

test "Slice 3.3: Backups CRUD, modal, rclone probe/run/verify/restore, and Backups views render cleanly" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir_path);

    try app_module.initHistoryJournalForDir(io, dir_path);
    defer app_module.deinitHistoryJournal();
    try app_module.initSecurityStoresForDir(io, dir_path);
    defer app_module.deinitSecurityStores();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    defer app_module.deinitModelViews(&model);
    model.servers = &sample_servers;
    var fx = Effects.init(arena);

    // 1. Open server tab and switch to Backups pane.
    main.update(&model, .{ .open_server = "1" }, &fx);
    main.update(&model, .{ .set_pane_backups = 1 }, &fx);
    try testing.expect(model.is_backups());
    try testing.expect(model.slot_a0()[0].is_backups);
    var tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "BACKUPS (RCLONE)");

    // 2. Create a backup job through the modal dialog.
    main.update(&model, .backup_open_new, &fx);
    try testing.expect(model.backup_editor_visible());
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .dialog, "Backup job");
    main.update(&model, .{ .backup_editor_name_edit = .{ .insert_text = "nightly-pg" } }, &fx);
    model.backup_editor_source.clear();
    main.update(&model, .{ .backup_editor_source_edit = .{ .insert_text = "/var/backups/pg" } }, &fx);
    main.update(&model, .backup_editor_provider_s3, &fx);
    main.update(&model, .{ .backup_editor_bucket_edit = .{ .insert_text = "acme-pg-backups" } }, &fx);
    main.update(&model, .backup_editor_schedule_daily, &fx);
    main.update(&model, .backup_editor_save, &fx);
    try testing.expect(!model.backup_editor_visible());
    try testing.expectEqual(@as(usize, 1), model.backup_job_rows().len);
    try testing.expectEqualStrings("nightly-pg", model.backup_job_rows()[0].name);
    try testing.expectEqualStrings("Daily", model.backup_job_rows()[0].schedule_label);

    // 3. Probe rclone, run backup, verify, and restore over mock .backup_op.
    try app_module.attachMockConnectionForTest(&model, 0);
    defer app_module.detachMockConnectionForTest(&model, 0);

    main.update(&model, .{ .backup_probe_pane = 1 }, &fx);
    var probe_req = app_module.takeMockConnectionOpsCmdForTest(&model, 0) orelse return error.MissingRequest;
    defer probe_req.deinit(std.heap.page_allocator);
    try testing.expectEqual(app_module.OpsCmdTag.backup_op, probe_req.tag);
    try testing.expectEqualStrings("probe", probe_req.item_id);
    try app_module.completeMockConnectionOpsCmdForTest(&model, 0, probe_req.key, .backup_op, "probe", true, 0, "%BEGIN_RCLONE%\nrclone v1.67.0\n%BEGIN_CRON%\n%BEGIN_CONF%\nPRESENT\n", "");
    main.update(&model, .{ .drain = .{ .key = 1, .outcome = .fired } }, &fx);
    try testing.expect(std.mem.indexOf(u8, model.backup_probe_status_text(), "rclone v1.67.0") != null);

    main.update(&model, .backup_run_now, &fx);
    var run_req = app_module.takeMockConnectionOpsCmdForTest(&model, 0) orelse return error.MissingRequest;
    defer run_req.deinit(std.heap.page_allocator);
    try testing.expectEqualStrings("run", run_req.item_id);
    const rclone_stats = "{\"level\":\"notice\",\"msg\":\"stats\",\"stats\":{\"bytes\":512,\"totalBytes\":1024,\"speed\":256.5,\"eta\":2,\"transfers\":1,\"totalTransfers\":2,\"errors\":0}}\n";
    try app_module.completeMockConnectionOpsCmdForTest(&model, 0, run_req.key, .backup_op, "run", true, 0, rclone_stats, "");
    main.update(&model, .{ .drain = .{ .key = 1, .outcome = .fired } }, &fx);
    try testing.expectEqual(@as(u32, 50), model.backup_progress_pct());
    try testing.expectEqualStrings("50% (1/2 files)", model.backup_progress_status_text());

    main.update(&model, .backup_verify, &fx);
    var ver_req = app_module.takeMockConnectionOpsCmdForTest(&model, 0) orelse return error.MissingRequest;
    defer ver_req.deinit(std.heap.page_allocator);
    try testing.expectEqualStrings("verify", ver_req.item_id);
    try app_module.completeMockConnectionOpsCmdForTest(&model, 0, ver_req.key, .backup_op, "verify", true, 0, "", "");
    main.update(&model, .{ .drain = .{ .key = 1, .outcome = .fired } }, &fx);

    main.update(&model, .backup_restore, &fx);
    var rst_req = app_module.takeMockConnectionOpsCmdForTest(&model, 0) orelse return error.MissingRequest;
    defer rst_req.deinit(std.heap.page_allocator);
    try testing.expectEqualStrings("restore", rst_req.item_id);
    try app_module.completeMockConnectionOpsCmdForTest(&model, 0, rst_req.key, .backup_op, "restore", true, 0, "", "");
    main.update(&model, .{ .drain = .{ .key = 1, .outcome = .fired } }, &fx);

    // 4. Top-level Backups section renders configured jobs cleanly.
    app_module.detachMockConnectionForTest(&model, 0);
    main.update(&model, .{ .close_tab = 0 }, &fx);
    main.update(&model, .show_backups_section, &fx);
    try testing.expect(model.is_backups_section());
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "FLEET BACKUP JOBS");
    _ = try expectByText(tree.root, .text, "nightly-pg");

    // 5. Two-step delete backup job from editor.
    main.update(&model, .backup_open_edit, &fx);
    main.update(&model, .backup_editor_delete, &fx);
    try testing.expect(model.backup_editor_confirm_delete_shown());
    main.update(&model, .backup_editor_confirm_delete, &fx);
    try testing.expectEqual(@as(usize, 0), model.backup_job_rows().len);
}

test "Slice 3.3: Settings Vault export/preview/import round-trip, Updates check, and Overview/Servers Fleet Rollups" {
    const io = testing.io;
    var src_tmp = testing.tmpDir(.{});
    defer src_tmp.cleanup();
    var dst_tmp = testing.tmpDir(.{});
    defer dst_tmp.cleanup();
    const src_dir = try src_tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(src_dir);
    const dst_dir = try dst_tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dst_dir);

    // Seed source servers.json for vault export.
    const src_servers = try std.fs.path.join(testing.allocator, &.{ src_dir, "servers.json" });
    defer testing.allocator.free(src_servers);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = src_servers,
        .data = "[{\"id\":\"v1\",\"host\":\"10.10.0.5\",\"port\":22,\"user\":\"ops\",\"auth_method\":\"key\"}]",
    });

    try app_module.initHistoryJournalForDir(io, src_dir);
    defer app_module.deinitHistoryJournal();
    try app_module.initSecurityStoresForDir(io, src_dir);
    defer app_module.deinitSecurityStores();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const grouped_servers = [_]servers.Server{
        .{ .id = "p1", .name = "prod-api-1", .host = "10.0.1.1", .user = "deploy", .group = "production" },
        .{ .id = "p2", .name = "prod-api-2", .host = "10.0.1.2", .user = "deploy", .group = "production" },
        .{ .id = "st1", .name = "staging-web", .host = "10.0.2.1", .user = "ops", .group = "staging" },
        .{ .id = "u1", .name = "sandbox", .host = "10.0.9.1", .user = "dev", .group = "" },
    };

    var model = main.initialModel();
    defer app_module.deinitModelViews(&model);
    model.servers = &grouped_servers;
    var fx = Effects.init(arena);

    // 1. Fleet Group Rollups on Overview & Servers.
    main.update(&model, .{ .open_server = "p1" }, &fx);
    model.tabs[0].session.state = .ready;
    main.update(&model, .{ .open_server = "p2" }, &fx);
    model.tabs[1].session.state = .failed;
    main.update(&model, .show_overview, &fx);
    try testing.expectEqual(@as(usize, 3), model.group_rollup_rows().len);
    try testing.expectEqualStrings("production", model.group_rollup_rows()[0].name);
    try testing.expectEqual(@as(u32, 2), model.group_rollup_rows()[0].total);
    try testing.expectEqual(@as(u32, 1), model.group_rollup_rows()[0].connected);
    try testing.expectEqual(@as(u32, 1), model.group_rollup_rows()[0].failed);
    var tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "Fleet groups");
    _ = try expectByText(tree.root, .badge, "Group health rollups");

    // Clicking production rollup filters Servers view to production group.
    main.update(&model, .{ .overview_filter_group = 0 }, &fx);
    try testing.expect(model.is_servers());
    try testing.expect(model.servers_group_filter_active());
    try testing.expectEqual(@as(usize, 2), model.servers_list_rows().len);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "prod-api-1");
    main.update(&model, .servers_clear_group_filter, &fx);
    try testing.expectEqual(@as(usize, 4), model.servers_list_rows().len);

    // 2. Settings -> Updates release check (up-to-date and update-available).
    main.update(&model, .open_settings, &fx);
    main.update(&model, .settings_updates, &fx);
    try testing.expectEqualStrings("0.1.0", model.updates_current_version());
    main.update(&model, .updates_check_now, &fx);
    try testing.expect(!model.updates_has_available());
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .button, "Check for updates");

    const feed_path = try std.fs.path.join(testing.allocator, &.{ src_dir, "release-feed.json" });
    defer testing.allocator.free(feed_path);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = feed_path,
        .data = "{\"schema_version\":1,\"version\":\"0.4.0\"}",
    });
    main.update(&model, .updates_check_now, &fx);
    try testing.expect(model.updates_has_available());
    try testing.expectEqualStrings("0.4.0", model.updates_latest_version_text());
    main.update(&model, .updates_channel_beta, &fx);
    try testing.expect(model.updates_is_beta());
    main.update(&model, .updates_toggle_auto_check, &fx);
    try testing.expect(!model.updates_auto_check_enabled());
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "v0.4.0 (Available)");

    // 3. Settings -> Data Encrypted Vault export -> preview -> import round-trip.
    main.update(&model, .settings_data, &fx);
    const vault_file = try std.fs.path.join(testing.allocator, &.{ dst_dir, "roundtrip.oarsvault" });
    defer testing.allocator.free(vault_file);
    model.vault_path_buf.set(vault_file);
    model.vault_password_buf.set("correct horse battery staple");
    main.update(&model, .vault_export, &fx);
    try testing.expect(!model.vault_has_error());
    try testing.expect(std.mem.indexOf(u8, model.vault_status_text(), "Exported") != null);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "Encrypted Vault (.oarsvault)");

    // Switch target data dir to dst_dir, preview import, render preview, then apply import.
    try app_module.initSecurityStoresForDir(io, dst_dir);
    main.update(&model, .vault_preview_import, &fx);
    try testing.expect(model.vault_has_preview());
    try testing.expect(model.vault_preview_rows().len > 0);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "VAULT IMPORT PREVIEW");

    main.update(&model, .vault_apply_import, &fx);
    try testing.expect(!model.vault_has_preview());
    try testing.expectEqualStrings("", model.vault_password_text());
    const imported_servers = try std.fs.path.join(testing.allocator, &.{ dst_dir, "servers.json" });
    defer testing.allocator.free(imported_servers);
    const imported_bytes = try std.Io.Dir.cwd().readFileAlloc(io, imported_servers, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(imported_bytes);
    try testing.expect(std.mem.indexOf(u8, imported_bytes, "10.10.0.5") != null);

    main.update(&model, .close_settings, &fx);
}

const TestMockExaHttp = struct {
    body: []const u8,
    eu_header: []const u8 = "",
    calls: usize = 0,

    fn postJson(
        context: ?*anyopaque,
        allocator: std.mem.Allocator,
        _: std.Io,
        _: []const u8,
        _: *const app_module.ai_ops.ai.credentials.SecretBuffer,
        _: []const u8,
        _: usize,
        _: *app_module.ai_ops.ai.transport.Cancellation,
        _: app_module.ai_ops.ai.transport.Timeouts,
    ) app_module.ai_ops.ai.transport.Error!app_module.ai_ops.ai.transport.JsonResponse {
        const self: *TestMockExaHttp = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        var resp = app_module.ai_ops.ai.transport.JsonResponse{
            .status = 200,
            .body = allocator.dupe(u8, self.body) catch return error.OutOfMemory,
        };
        const ct = "application/json";
        @memcpy(resp.content_type[0..ct.len], ct);
        resp.content_type_len = ct.len;
        const rid = "req-ui-test-1";
        @memcpy(resp.provider_request_id[0..rid.len], rid);
        resp.provider_request_id_len = rid.len;
        const eu_len = @min(self.eu_header.len, resp.exa_processing_region.len);
        @memcpy(resp.exa_processing_region[0..eu_len], self.eu_header[0..eu_len]);
        resp.exa_processing_region_len = eu_len;
        return resp;
    }

    fn transport(self: *TestMockExaHttp) app_module.ai_ops.ai.exa.HttpTransport {
        return .{ .context = self, .post_json_fn = postJson };
    }
};

test "Slice 3.4: Settings AI & Exa provider CRUD, OS keychain isolation, US/EU Exa config, and Command Palette AI" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir_path);

    try app_module.initAiWorkspaceForDir(io, dir_path);
    defer app_module.deinitAiWorkspace();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    defer app_module.deinitModelViews(&model);
    model.servers = &sample_servers;
    var fx = Effects.init(arena);
    fx.executor = .fake;

    // 1. Open Settings directly to AI & Exa and render cleanly.
    main.update(&model, .open_ai_settings, &fx);
    try testing.expect(model.settings_visible());
    try testing.expect(model.settings_is_ai_exa());
    var tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "AI PROVIDERS (ai.json)");
    _ = try expectByText(tree.root, .text, "EXA WEB & DOCS RETRIEVAL (BYOK, OPT-IN)");

    // 2. Add provider #1 (OpenAI Responses + Native function + OS keychain API key).
    main.update(&model, .ai_provider_new, &fx);
    model.ai_provider_name_buf.set("OpenAI Prod");
    model.ai_provider_base_url_buf.set("https://api.openai.com/v1");
    model.ai_provider_model_buf.set("gpt-5");
    model.ai_provider_apikey_buf.set("sk-secret-never-in-json-12345");
    main.update(&model, .ai_provider_adapter_responses, &fx);
    main.update(&model, .ai_provider_tool_native, &fx);
    main.update(&model, .ai_provider_save, &fx);
    try testing.expect(!model.ai_provider_has_error());
    try testing.expectEqual(@as(usize, 1), model.ai_provider_rows().len);
    try testing.expectEqualStrings("OpenAI Prod", model.ai_provider_rows()[0].name);
    try testing.expect(model.ai_provider_rows()[0].has_key);
    try testing.expectEqualStrings("", model.ai_provider_apikey_text());

    // Verify API key is NEVER written to ai.json!
    const ai_json_path = try std.fs.path.join(testing.allocator, &.{ dir_path, "ai.json" });
    defer testing.allocator.free(ai_json_path);
    const ai_json_bytes = try std.Io.Dir.cwd().readFileAlloc(io, ai_json_path, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(ai_json_bytes);
    try testing.expect(std.mem.indexOf(u8, ai_json_bytes, "sk-secret-never-in-json-12345") == null);

    // 3. Add provider #2 (Chat Completions + Structured), select #1, then delete #2.
    main.update(&model, .ai_provider_new, &fx);
    model.ai_provider_name_buf.set("Local Gateway");
    model.ai_provider_base_url_buf.set("https://llm.example.com/v1");
    model.ai_provider_model_buf.set("llama-3.3");
    main.update(&model, .ai_provider_adapter_chat, &fx);
    main.update(&model, .ai_provider_tool_structured, &fx);
    main.update(&model, .ai_provider_save, &fx);
    try testing.expectEqual(@as(usize, 2), model.ai_provider_rows().len);
    main.update(&model, .{ .ai_provider_select = 0 }, &fx);
    try testing.expect(std.mem.indexOf(u8, model.ai_selected_provider_label(), "OpenAI Prod") != null);
    main.update(&model, .{ .ai_provider_edit_row = 1 }, &fx);
    main.update(&model, .ai_provider_delete, &fx);
    try testing.expectEqual(@as(usize, 1), model.ai_provider_rows().len);

    // 4. Configure Exa BYOK: enable, switch to EU residency, Lite -> Auto, default domains, OS keychain key.
    main.update(&model, .exa_toggle_enabled, &fx);
    try testing.expect(model.exa_enabled());
    main.update(&model, .exa_region_eu, &fx);
    try testing.expect(model.exa_is_eu());
    try testing.expectEqualStrings("EU · api.eu.exa.ai", model.exa_region_label());
    main.update(&model, .exa_mode_lite, &fx);
    try testing.expect(model.exa_is_lite());
    main.update(&model, .exa_mode_auto, &fx);
    try testing.expect(model.exa_is_auto());
    model.exa_default_domains_buf.set("nginx.org, docs.docker.com");
    main.update(&model, .exa_save_config, &fx);
    model.exa_apikey_buf.set("exa-eu-secret-key-9999");
    main.update(&model, .exa_save_key, &fx);
    try testing.expectEqualStrings("", model.exa_apikey_text());
    try testing.expect(std.mem.indexOf(u8, model.exa_status_badge(), "EU ZDR") != null);

    // Verify Exa API key is NEVER written to exa.json!
    const exa_json_path = try std.fs.path.join(testing.allocator, &.{ dir_path, "exa.json" });
    defer testing.allocator.free(exa_json_path);
    const exa_json_bytes = try std.Io.Dir.cwd().readFileAlloc(io, exa_json_path, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(exa_json_bytes);
    try testing.expect(std.mem.indexOf(u8, exa_json_bytes, "exa-eu-secret-key-9999") == null);

    // Test Exa connection via background worker with mock EU ZDR transport.
    const ws = app_module.getAiWorkspaceForTest().?;
    var mock_exa = TestMockExaHttp{
        .body = "{\"requestId\":\"req-ui-test-1\",\"results\":[{\"title\":\"Linux uname\",\"url\":\"https://man7.org/linux/man-pages/man1/uname.1.html\",\"highlights\":[\"uname prints system info\"]}]}",
        .eu_header = "eu",
    };
    ws.exa_http = mock_exa.transport();
    main.update(&model, .exa_test_connection, &fx);
    app_module.waitForExaWorkerForTest(&model);
    try testing.expect(!model.exa_is_testing());
    try testing.expect(std.mem.indexOf(u8, model.exa_test_status_text(), "EU ZDR") != null);

    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .button, "Test Exa");
    main.update(&model, .close_settings, &fx);

    // 5. Command Palette includes AI view when a server tab is open.
    main.update(&model, .{ .open_server = "1" }, &fx);
    main.update(&model, .open_palette, &fx);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .list_item, "AI");
    main.update(&model, .show_ai, &fx);
    try testing.expect(model.slot_a0()[0].is_ai);
    main.update(&model, .{ .close_tab = 0 }, &fx);
}

test "Slice 3.4: AI pane, AI Context, Exa leak guard + redaction, excerpt attach, reviewed command & Phase 2 Exa proposals" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir_path);

    try app_module.initHistoryJournalForDir(io, dir_path);
    defer app_module.deinitHistoryJournal();
    try app_module.initAiWorkspaceForDir(io, dir_path);
    defer app_module.deinitAiWorkspace();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    defer app_module.deinitModelViews(&model);
    model.servers = &sample_servers;
    var fx = Effects.init(arena);
    fx.executor = .fake;

    // Seed Exa enabled + key bound + mock Exa transport.
    const ws = app_module.getAiWorkspaceForTest().?;
    var exa_cfg = try ws.saveExaConfig(.{ .enabled = true, .region = .us, .default_type = .auto });
    exa_cfg.deinit(ws.allocator);
    var bound_cfg = try ws.injectExaSecret("exa-live-test-key");
    bound_cfg.deinit(ws.allocator);

    var mock_exa = TestMockExaHttp{
        .body = "{\"requestId\":\"req-search-1\",\"results\":[{\"title\":\"Nginx HTTP/2 Module\",\"url\":\"https://nginx.org/en/docs/http/ngx_http_v2_module.html\",\"highlights\":[\"Use the http2 directive instead of listen ... http2.\"]}],\"costDollars\":{\"total\":0.007}}",
    };
    ws.exa_http = mock_exa.transport();

    // 1. Top-level AI Context section renders cleanly.
    main.update(&model, .show_ai_context, &fx);
    try testing.expect(model.is_ai_context());
    var tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "AI ASSISTANT & EXA RETRIEVAL");
    _ = try expectByText(tree.root, .text, "EXA PHASE 1 — DOCS & ADVISORY LOOKUP");

    // 2. Jump directly into server "1" AI pane and render Liquid Glass layout.
    main.update(&model, .{ .open_server_ai = "1" }, &fx);
    try testing.expect(model.slot_a0()[0].is_ai);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "Ask about prod-web-1");
    _ = try expectByText(tree.root, .text, "Shared context");
    _ = try expectByText(tree.root, .text, "Conversation");

    // 3. Exa Phase 1 Leak Scanner Guard blocks sensitive query, then Redact & Search succeeds.
    model.exa_query_buf.set("nginx 502 error on prod-web-1 10.0.0.11 password=topsecret");
    main.update(&model, .exa_run_lookup, &fx);
    try testing.expect(model.exa_leak_warning_visible());
    try testing.expect(model.exa_leak_rows().len >= 2);
    try testing.expectEqual(@as(usize, 0), mock_exa.calls);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "Leak scanner guard");
    _ = try expectByText(tree.root, .button, "Redact & Search");
    _ = try expectByText(tree.root, .button, "Send anyway");

    main.update(&model, .exa_redact_and_run, &fx);
    app_module.waitForExaWorkerForTest(&model);
    try testing.expect(!model.exa_leak_warning_visible());
    try testing.expect(std.mem.indexOf(u8, model.exa_query_text(), "[REDACTED]") != null);
    try testing.expectEqual(@as(usize, 1), mock_exa.calls);
    try testing.expectEqual(@as(usize, 1), model.exa_result_rows().len);
    try testing.expectEqualStrings("Nginx HTTP/2 Module", model.exa_result_rows()[0].title);

    // 4. Attach Exa result to reviewed context, verify disclosure resets, then clear.
    main.update(&model, .ai_toggle_disclosure, &fx);
    try testing.expect(model.ai_disclosure_accepted());
    main.update(&model, .{ .exa_attach_result = 0 }, &fx);
    try testing.expectEqual(@as(usize, 1), model.ai_attached_excerpt_rows().len);
    try testing.expect(!model.ai_disclosure_accepted());
    try testing.expect(std.mem.indexOf(u8, model.ai_web_budget_text(), "1/5 excerpts") != null);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "Nginx HTTP/2 Module");
    main.update(&model, .ai_clear_excerpts, &fx);
    try testing.expect(model.ai_attached_excerpts_empty());

    // 5. Reviewed Command Proposal (19): destructive flagging, SHA-256 verification, OpsCmd execution + audit journal.
    try app_module.attachMockConnectionForTest(&model, 0);
    defer app_module.detachMockConnectionForTest(&model, 0);

    app_module.setAiCommandProposalForTest(
        &model,
        "prop-rm-1",
        "rm -rf /tmp/nginx-cache/*",
        "Clear stale proxy cache files.",
        false,
        false,
    );
    try testing.expect(model.ai_cmd_proposal_visible());
    try testing.expect(model.ai_cmd_proposal_is_destructive());
    try testing.expect(model.ai_cmd_proposal_hash_valid());
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "Reviewed command proposal");
    _ = try expectByText(tree.root, .text, "Destructive command — review carefully before approving");

    // Refuses without explicit destructive acknowledgement.
    main.update(&model, .ai_cmd_proposal_approve, &fx);
    try testing.expect(model.ai_has_error());
    try testing.expect(!model.ai_cmd_proposal_is_running());

    // Acknowledge destructive warning and approve -> dispatches over .ai_command OpsCmd.
    main.update(&model, .ai_toggle_destructive_ack, &fx);
    main.update(&model, .ai_cmd_proposal_approve, &fx);
    try testing.expect(model.ai_cmd_proposal_is_running());
    var cmd_req = app_module.takeMockConnectionOpsCmdForTest(&model, 0) orelse return error.MissingRequest;
    defer cmd_req.deinit(std.heap.page_allocator);
    try testing.expectEqual(app_module.OpsCmdTag.ai_command, cmd_req.tag);
    try testing.expectEqualStrings("prop-rm-1", cmd_req.item_id);
    try testing.expectEqualStrings("rm -rf /tmp/nginx-cache/*", cmd_req.command);

    // Complete remote command and drain -> feeds transcript, history journal, and audit trail!
    try app_module.completeMockConnectionOpsCmdForTest(&model, 0, cmd_req.key, .ai_command, "prop-rm-1", true, 0, "removed 4 cached files\n", "");
    main.update(&model, .{ .drain = .{ .key = 1, .outcome = .fired } }, &fx);
    try testing.expect(!model.ai_cmd_proposal_visible());
    try testing.expect(!model.ai_cmd_proposal_is_running());
    try testing.expect(model.ai_transcript_rows().len >= 2);
    main.update(&model, .history_refresh, &fx);
    try testing.expect(model.history_rows().len >= 1);
    try testing.expectEqualStrings("ai", model.history_rows()[0].kind);
    try testing.expect(model.audit_rows().len >= 2);

    // 6. Phase 2 Reviewed Exa Tool Proposal: leak detect -> redact -> approve -> attach; plus reject flow.
    const args_json = "{\"query\":\"nginx 1.26 http2 on 10.0.0.11\",\"objective\":\"Verify nginx HTTP/2 directive syntax\",\"include_domains\":[\"nginx.org\"],\"max_age_hours\":null}";
    try app_module.proposeAiWebToolForTest(&model, "turn-1", "call_exa_1", "search_web_docs", args_json);
    try testing.expect(model.ai_web_proposal_visible());
    try testing.expect(model.ai_web_proposal_leaks_detected());
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "Reviewed Exa lookup · search_web_docs");

    main.update(&model, .ai_web_proposal_redact, &fx);
    try testing.expect(!model.ai_web_proposal_leaks_detected());
    main.update(&model, .ai_web_proposal_approve, &fx);
    app_module.waitForExaWorkerForTest(&model);
    try testing.expect(!model.ai_web_proposal_visible());
    try testing.expectEqual(@as(usize, 2), mock_exa.calls);
    try testing.expectEqual(@as(usize, 1), model.ai_attached_excerpt_rows().len);

    // Reject lifecycle for Phase 2 fetch_web_page proposal.
    const fetch_args = "{\"urls\":[\"https://nginx.org/en/docs/http/ngx_http_v2_module.html\"],\"objective\":\"Read official nginx docs\",\"max_age_hours\":null}";
    try app_module.proposeAiWebToolForTest(&model, "turn-2", "call_exa_2", "fetch_web_page", fetch_args);
    try testing.expect(model.ai_web_proposal_visible());
    main.update(&model, .ai_web_proposal_reject, &fx);
    try testing.expect(!model.ai_web_proposal_visible());

    app_module.detachMockConnectionForTest(&model, 0);
    main.update(&model, .{ .close_tab = 0 }, &fx);
}

fn containsSubstringInTree(widget: canvas.Widget, needle: []const u8) bool {
    if (std.mem.indexOf(u8, widget.text, needle) != null) return true;
    for (widget.children) |child| {
        if (containsSubstringInTree(child, needle)) return true;
    }
    return false;
}

test "Slice 3.5: Remote Desktop VNC (12) probe, start, media-surface connected view, scaling, fullscreen, clipboard, and journal" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir_path);

    try app_module.initHistoryJournalForDir(io, dir_path);
    defer app_module.deinitHistoryJournal();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    defer app_module.deinitModelViews(&model);
    model.servers = &sample_servers;
    var fx = Effects.init(arena);
    fx.executor = .fake;

    main.update(&model, .{ .open_server = "1" }, &fx);
    try app_module.attachMockConnectionForTest(&model, 0);
    defer app_module.detachMockConnectionForTest(&model, 0);

    // 1. Switch pane to VNC and verify disconnected Liquid Glass view renders cleanly.
    main.update(&model, .{ .set_pane_vnc = 1 }, &fx);
    try testing.expect(model.slot_a0()[0].is_vnc);
    try testing.expect(model.slot_a0()[0].vnc_disconnected);
    try testing.expect(model.slot_a0()[0].vnc_surface_key != 0);
    var tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "Remote desktop tunnel · prod-web-1");
    _ = try expectByText(tree.root, .button, "Probe");
    _ = try expectByText(tree.root, .button, "Start VNC");
    _ = try expectByText(tree.root, .button, "Connect");

    // 2. Display/port parsing (`:2` -> port 5902, display 2).
    model.vnc_port_input.clear();
    main.update(&model, .{ .vnc_port_edit = .{ .insert_text = ":2" } }, &fx);
    try testing.expectEqual(@as(u16, 5902), model.slot_a0()[0].vnc_host_port);
    try testing.expectEqual(@as(u16, 2), model.slot_a0()[0].vnc_display);

    // 3. Probe VNC dispatches core.vnc.probeCommand over .vnc_op and parses probe output + setupPlan.
    main.update(&model, .{ .vnc_probe_pane = 1 }, &fx);
    try testing.expect(model.slot_a0()[0].vnc_probing);
    var probe_req = app_module.takeMockConnectionOpsCmdForTest(&model, 0) orelse return error.MissingRequest;
    defer probe_req.deinit(std.heap.page_allocator);
    try testing.expectEqual(app_module.OpsCmdTag.vnc_op, probe_req.tag);
    try testing.expectEqualStrings("probe", probe_req.item_id);
    try testing.expect(std.mem.indexOf(u8, probe_req.command, "BEGIN_VNC_PROBE") != null);

    const probe_out =
        "%BEGIN_VNC_PROBE%\n" ++
        "x11vnc=0\n" ++
        "tigervnc=1\n" ++
        "xvnc=1\n" ++
        "xfce=0\nxfce_ready=0\n" ++
        "gnome=1\nplasma=1\nmate=1\nlxqt=1\n" ++
        "display_present=0\ndisplay_accessible=0\ndisplay_managed=0\n" ++
        "window_manager_running=0\ndesktop_surface_running=0\ndesktop_panel_running=0\ndesktop_running=0\n" ++
        "setup_state=ready\n" ++
        "LISTEN 0 128 127.0.0.1:5901 0.0.0.0:* users:((\"x11vnc\",pid=42,fd=5))\n" ++
        "listeners_checked=0\n" ++
        "%END_VNC_PROBE%\n";
    try app_module.completeMockConnectionOpsCmdForTest(&model, 0, probe_req.key, .vnc_op, "probe", true, 0, probe_out, "");
    main.update(&model, .{ .drain = .{ .key = 1, .outcome = .fired } }, &fx);
    try testing.expect(!model.slot_a0()[0].vnc_probing);
    try testing.expect(model.slot_a0()[0].vnc_probe_done);
    try testing.expectEqual(@as(u16, 5901), model.slot_a0()[0].vnc_host_port);
    try testing.expect(std.mem.indexOf(u8, model.slot_a0()[0].vnc_probe_summary, "x11vnc: installed") != null);
    try testing.expect(std.mem.indexOf(u8, model.slot_a0()[0].vnc_probe_summary, "5901") != null);
    try testing.expect(model.slot_a0()[0].vnc_has_setup_plan);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "Setup plan");

    // 4. Start VNC requires password, then sends secureStartCommand with password only on stdin (never in command).
    main.update(&model, .{ .vnc_start_pane = 1 }, &fx);
    try testing.expect(model.slot_a0()[0].vnc_has_error);

    main.update(&model, .{ .vnc_password_edit = .{ .insert_text = "s3cretVnc" } }, &fx);
    main.update(&model, .{ .vnc_start_pane = 1 }, &fx);
    var start_req = app_module.takeMockConnectionOpsCmdForTest(&model, 0) orelse return error.MissingRequest;
    defer start_req.deinit(std.heap.page_allocator);
    try testing.expectEqual(app_module.OpsCmdTag.vnc_op, start_req.tag);
    try testing.expectEqualStrings("start", start_req.item_id);
    try testing.expect(std.mem.indexOf(u8, start_req.command, "s3cretVnc") == null);
    try testing.expect(std.mem.indexOf(u8, start_req.stdin_data, "s3cretVnc\ns3cretVnc\ny\n") != null);
    try app_module.completeMockConnectionOpsCmdForTest(&model, 0, start_req.key, .vnc_op, "start", true, 0, "", "");
    main.update(&model, .{ .drain = .{ .key = 1, .outcome = .fired } }, &fx);
    try testing.expect(!model.slot_a0()[0].vnc_starting);

    // 5. Connect VNC clears ephemeral password, transitions to connected <media-surface> viewport!
    main.update(&model, .{ .vnc_connect_pane = 1 }, &fx);
    try testing.expectEqualStrings("", model.vnc_password_text());
    app_module.setVncConnectedForTest(&model, 0, "prod-web-1:1 (XFCE)", 1280, 800);
    try testing.expect(model.slot_a0()[0].vnc_connected);
    tree = try buildTree(arena, &model);
    try testing.expectEqual(@as(usize, 1), countKind(tree.root, .media_surface));
    _ = try expectByText(tree.root, .text, "prod-web-1:1 (XFCE)");
    _ = try expectByText(tree.root, .button, "Disconnect");

    // 6. Scale Fit / 1:1, Fullscreen toggle, Ctrl+Alt+Del, Clipboard sync, and Disconnect VNC.
    main.update(&model, .{ .vnc_toggle_scale_pane = 1 }, &fx);
    try testing.expect(!model.slot_a0()[0].vnc_scale_fit);
    try testing.expectEqualStrings("1:1", model.slot_a0()[0].vnc_scale_label);
    main.update(&model, .{ .vnc_toggle_fullscreen_pane = 1 }, &fx);
    try testing.expect(model.slot_a0()[0].vnc_fullscreen);
    try testing.expect(model.is_focused());
    main.update(&model, .{ .vnc_send_ctrl_alt_del_pane = 1 }, &fx);

    main.update(&model, .{ .vnc_clipboard_edit = .{ .insert_text = "copied-from-oars" } }, &fx);
    main.update(&model, .{ .vnc_send_clipboard_pane = 1 }, &fx);
    try testing.expectEqualStrings("copied-from-oars", model.slot_a0()[0].vnc_remote_clipboard);
    model.vnc_clipboard_input.clear();
    main.update(&model, .{ .vnc_copy_clipboard_pane = 1 }, &fx);
    try testing.expectEqualStrings("copied-from-oars", model.vnc_clipboard_text());

    main.update(&model, .{ .vnc_disconnect_pane = 1 }, &fx);
    try testing.expect(!model.slot_a0()[0].vnc_connected);
    try testing.expect(!model.slot_a0()[0].vnc_fullscreen);

    // 7. History journal recorded VNC probe, start, connect, ctrl_alt_del, and disconnect events.
    main.update(&model, .history_refresh, &fx);
    try testing.expect(model.history_rows().len >= 2);
    try testing.expect(model.audit_rows().len >= 4);
}

test "Slice 3.5: SSH Agent & Jump Hosts (18) pane, Profile Editor jump-host persistence, and AuthKind.agent dispatch" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir_path);

    try app_module.initHistoryJournalForDir(io, dir_path);
    defer app_module.deinitHistoryJournal();
    try app_module.initProfilesForDir(io, dir_path);
    defer app_module.releaseArena();

    // Seed bastion + target profiles on disk.
    const servers_json = try std.fs.path.join(testing.allocator, &.{ dir_path, "servers.json" });
    defer testing.allocator.free(servers_json);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = servers_json,
        .data =
            \\[{"id":"bastion-1","name":"bastion-edge","host":"10.0.0.1","port":22,"user":"ops","auth_method":"agent"},
            \\ {"id":"target-1","name":"prod-private","host":"127.0.0.1","port":1,"user":"deploy","auth_method":"agent"}]
        ,
    });

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    defer app_module.deinitModelViews(&model);
    app_module.loadInitialProfiles(&model);
    var fx = Effects.init(arena);
    fx.executor = .fake;

    try testing.expectEqual(@as(usize, 2), model.servers.len);

    // 1. Open target-1 in Agent pane and verify local agent discovery & direct route render cleanly.
    main.update(&model, .{ .open_server = "target-1" }, &fx);
    main.update(&model, .{ .set_pane_agent = 1 }, &fx);
    try testing.expect(model.slot_a0()[0].is_agent);
    try testing.expectEqualStrings("SSH Agent", model.slot_a0()[0].server_auth_label);
    try testing.expect(std.mem.indexOf(u8, model.jump_route_summary(), "Direct SSH connection") != null);

    // Inject mock agent identities and verify UI renders key type, fingerprint, and comment.
    try app_module.injectAgentIdentitiesForTest(
        &model,
        "/tmp/test-ssh-agent.sock",
        "ssh-ed25519",
        "SHA256:oarsAgentKeyFingerprintTest1234567890",
        "ops@workstation",
    );
    var tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "LOCAL SSH AGENT");
    _ = try expectByText(tree.root, .text, "JUMP HOST (PROXYJUMP) CHAIN");
    _ = try expectByText(tree.root, .text, "SHA256:oarsAgentKeyFingerprintTest1234567890");
    _ = try expectByText(tree.root, .text, "ops@workstation");

    // 2. Edit target-1 in Server Profile Editor, cycle jump host to bastion-edge, save & verify persistence!
    main.update(&model, .{ .edit_pane_profile = 1 }, &fx);
    try testing.expect(model.editor_open);
    try testing.expectEqualStrings("None (Direct)", model.editor_via_label());
    main.update(&model, .editor_cycle_via, &fx);
    try testing.expectEqualStrings("bastion-edge", model.editor_via_label());
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "JUMP HOST (BASTION)");
    _ = try expectByText(tree.root, .text, "bastion-edge");
    main.update(&model, .save_profile, &fx);
    try testing.expect(!model.editor_open);

    // Verify servers.json persisted via_server_id = "bastion-1" and Agent pane displays multi-hop chain!
    const persisted = try std.Io.Dir.cwd().readFileAlloc(io, servers_json, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(persisted);
    try testing.expect(std.mem.indexOf(u8, persisted, "\"via_server_id\"") != null);
    try testing.expect(std.mem.indexOf(u8, persisted, "\"bastion-1\"") != null);
    try testing.expect(model.slot_a0()[0].jump_has_via);
    try testing.expectEqualStrings("bastion-edge", model.slot_a0()[0].jump_via_name);
    try testing.expect(std.mem.indexOf(u8, model.jump_route_summary(), "Local -> bastion-edge -> prod-private") != null);
    try testing.expectEqual(@as(usize, 3), model.jump_hop_rows().len);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "Local -> bastion-edge -> prod-private");

    // 3. Clear jump host right from Agent pane -> back to Direct SSH!
    main.update(&model, .{ .jump_clear_pane = 1 }, &fx);
    try testing.expect(!model.slot_a0()[0].jump_has_via);
    try testing.expect(std.mem.indexOf(u8, model.jump_route_summary(), "Direct SSH connection") != null);

    // 4. Verify AuthKind.agent dispatches immediately on connect_ssh without requesting a password credential!
    main.update(&model, .connect_ssh, &fx);
    try testing.expect(app_module.isAgentAuthDispatchedForTest(&model, 0));
    main.update(&model, .disconnect_ssh, &fx);
    main.update(&model, .{ .close_tab = 0 }, &fx);
    app_module.reapRetiredConnectionsForTest();
}

test "Slice 3.5: Terminal Settings controls update Model and appTokens, and all 12 routes + Command Palette render with zero placeholders" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    defer app_module.deinitModelViews(&model);
    model.servers = &sample_servers;
    var fx = Effects.init(arena);
    fx.executor = .fake;

    // 1. Settings -> Terminal live controls update state and appTokens().typography.label_size.
    main.update(&model, .open_settings, &fx);
    main.update(&model, .settings_terminal, &fx);
    try testing.expect(model.settings_is_terminal());
    try testing.expectEqual(@as(u8, 14), model.terminal_font_size_value());
    try testing.expectApproxEqAbs(@as(f32, 14.0), app_module.appTokens(&model).typography.label_size, 0.01);

    main.update(&model, .terminal_font_16, &fx);
    try testing.expect(model.terminal_font_is_16());
    try testing.expectApproxEqAbs(@as(f32, 16.0), app_module.appTokens(&model).typography.label_size, 0.01);

    main.update(&model, .terminal_font_12, &fx);
    try testing.expect(model.terminal_font_is_12());
    try testing.expectApproxEqAbs(@as(f32, 12.0), app_module.appTokens(&model).typography.label_size, 0.01);

    main.update(&model, .terminal_cursor_bar, &fx);
    try testing.expect(model.terminal_cursor_is_bar());
    main.update(&model, .terminal_cursor_underline, &fx);
    try testing.expect(model.terminal_cursor_is_underline());

    main.update(&model, .terminal_scrollback_50000, &fx);
    try testing.expect(model.terminal_scrollback_is_50000());
    main.update(&model, .terminal_scrollback_2000, &fx);
    try testing.expect(model.terminal_scrollback_is_2000());

    main.update(&model, .terminal_toggle_copy_on_select, &fx);
    try testing.expect(model.terminal_copy_on_select_enabled());
    main.update(&model, .terminal_toggle_visual_bell, &fx);
    try testing.expect(!model.terminal_visual_bell_enabled());

    var tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "FONT SIZE");
    _ = try expectByText(tree.root, .text, "CURSOR STYLE");
    _ = try expectByText(tree.root, .text, "SCROLLBACK LIMIT");
    _ = try expectByText(tree.root, .switch_control, "Copy on select");
    _ = try expectByText(tree.root, .switch_control, "Visual bell flash");
    try testing.expect(!containsSubstringInTree(tree.root, "arrives with"));
    main.update(&model, .close_settings, &fx);

    // 2. Command Palette includes VNC and Agent (and all 12 server views).
    main.update(&model, .{ .open_server = "1" }, &fx);
    main.update(&model, .open_palette, &fx);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .list_item, "VNC");
    _ = try expectByText(tree.root, .list_item, "Agent");
    _ = try expectByText(tree.root, .list_item, "Terminal");
    _ = try expectByText(tree.root, .list_item, "AI");
    main.update(&model, .close_palette, &fx);

    // 3. Every single one of the 12 server views renders & lays out cleanly with ZERO placeholder text!
    const all_view_msgs = [_]Msg{
        .show_terminal,
        .show_monitor,
        .show_files,
        .show_logs,
        .show_scripts,
        .show_deploy,
        .show_keys,
        .show_backups_view,
        .show_ai,
        .show_vnc,
        .show_history,
        .show_agent,
    };
    const layout_nodes = try arena.alloc(canvas.WidgetLayoutNode, 8192);
    for (all_view_msgs) |view_msg| {
        main.update(&model, view_msg, &fx);
        const view_tree = try buildTree(arena, &model);
        try testing.expect(!containsSubstringInTree(view_tree.root, "next migration slice"));
        const layout = try canvas.layoutWidgetTree(view_tree.root, native_sdk.geometry.RectF.init(0, 0, 1280, 820), layout_nodes);
        try testing.expect(layout.nodes.len > 0);
    }

    main.update(&model, .{ .close_tab = 0 }, &fx);
}

test "window chrome updates header height and leading/trailing insets cleanly" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    defer app_module.deinitModelViews(&model);
    model.servers = &sample_servers;
    var fx = Effects.init(arena);
    fx.executor = .fake;

    // Default macOS tall hidden-inset chrome before first host report.
    try testing.expectApproxEqAbs(@as(f32, 52.0), model.header_height(), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 76.0), model.chrome_leading(), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.0), model.chrome_trailing(), 0.01);

    // macOS tall titlebar update via onChrome.
    const mac_msg = app_module.onChrome(.{
        .insets = .{ .top = 56.0, .left = 78.0, .right = 0.0, .bottom = 0.0 },
    }) orelse return error.MissingChromeMsg;
    main.update(&model, mac_msg, &fx);
    try testing.expectApproxEqAbs(@as(f32, 56.0), model.header_height(), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 78.0), model.chrome_leading(), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.0), model.chrome_trailing(), 0.01);

    // Windows caption cluster update clamps header_height to the 52pt natural floor.
    const win_msg = app_module.onChrome(.{
        .insets = .{ .top = 36.0, .left = 0.0, .right = 138.0, .bottom = 0.0 },
    }) orelse return error.MissingChromeMsg;
    main.update(&model, win_msg, &fx);
    try testing.expectApproxEqAbs(@as(f32, 52.0), model.header_height(), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.0), model.chrome_leading(), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 138.0), model.chrome_trailing(), 0.01);

    // Verify Liquid Glass concentric radius ladder & refined desktop typography tokens.
    const tokens = app_module.appTokens(&model);
    try testing.expectApproxEqAbs(@as(f32, 6.0), tokens.radius.sm, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 8.0), tokens.radius.md, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 12.0), tokens.radius.lg, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 16.0), tokens.radius.xl, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 12.5), tokens.typography.body_size, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 12.0), tokens.typography.button_size, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 15.0), tokens.typography.title_size, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 22.0), tokens.typography.heading_size, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 30.0), tokens.typography.display_size, 0.01);

    // Both expanded and collapsed sidebar states build and lay out cleanly under unified chrome.
    const layout_nodes = try arena.alloc(canvas.WidgetLayoutNode, 8192);
    const expanded_tree = try buildTree(arena, &model);
    _ = try expectByText(expanded_tree.root, .text, "LOCAL OPS");
    _ = try expectByText(expanded_tree.root, .text, "Quick actions");
    const expanded_layout = try canvas.layoutWidgetTree(expanded_tree.root, native_sdk.geometry.RectF.init(0, 0, 1280, 820), layout_nodes);
    try testing.expect(expanded_layout.nodes.len > 0);

    main.update(&model, .toggle_sidebar, &fx);
    try testing.expect(!model.sidebar_expanded());
    const collapsed_tree = try buildTree(arena, &model);
    const collapsed_layout = try canvas.layoutWidgetTree(collapsed_tree.root, native_sdk.geometry.RectF.init(0, 0, 1280, 820), layout_nodes);
    try testing.expect(collapsed_layout.nodes.len > 0);
}

test "drain timer is demand-driven and stays off when idle" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.servers = &sample_servers;
    var fx = Effects.init(arena);
    fx.executor = .fake;

    // 1. Idle model keeps drain timer completely off (0 Hz, zero idle CPU wakeups).
    main.update(&model, .show_overview, &fx);
    try testing.expectEqual(app_module.DrainMode.off, model.drain_timer_mode);
    try testing.expectEqual(@as(usize, 0), fx.pendingTimerCount());

    // 2. Showing a toast starts the slow 250ms timer, then cancels it once expired.
    main.update(&model, .refresh_profiles, &fx);
    try testing.expectEqual(app_module.DrainMode.slow, model.drain_timer_mode);
    try testing.expectEqual(@as(usize, 1), fx.pendingTimerCount());
    try testing.expectEqual(@as(u32, 250), fx.pendingTimerAt(0).?.interval_ms);

    var ticks: usize = 0;
    while (ticks < 12) : (ticks += 1) {
        main.update(&model, .{ .drain = .{ .key = 1, .outcome = .fired } }, &fx);
    }
    try testing.expect(!model.toast_visible());
    try testing.expectEqual(app_module.DrainMode.off, model.drain_timer_mode);

    // 3. Active SSH connection escalates to 16ms fast timer and cancels back to off when detached.
    main.update(&model, .{ .open_server = "1" }, &fx);
    try app_module.attachMockConnectionForTest(&model, 0);
    main.update(&model, .show_terminal, &fx);
    try testing.expectEqual(app_module.DrainMode.fast, model.drain_timer_mode);

    app_module.detachMockConnectionForTest(&model, 0);
    main.update(&model, .{ .close_tab = 0 }, &fx);
    try testing.expectEqual(app_module.DrainMode.off, model.drain_timer_mode);
}

test "dialogs stay fixed height without hover alpha flicker, scrim blur is off, sidebar is compact, and VNC is on the quick-view bar" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.servers = &sample_servers;
    var fx = Effects.init(arena);
    fx.executor = .fake;

    // 1. Opaque content surfaces (surface/surface_subtle/surface_pressed) + pinned MorphGlass dialog tokens across rest/hover/press (prevents hover/click translucency bleed) + scrim blur disabled.
    const light_tokens = app_module.appTokens(&model);
    try testing.expectApproxEqAbs(@as(f32, 1.0), light_tokens.colors.surface.a, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 1.0), light_tokens.colors.surface_subtle.a, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 1.0), light_tokens.colors.surface_pressed.a, 0.001);
    try testing.expectEqualDeep(light_tokens.controls.dialog.background.?, light_tokens.controls.dialog.hover_background.?);
    try testing.expectEqualDeep(light_tokens.controls.dialog.background.?, light_tokens.controls.dialog.pressed_background.?);
    try testing.expectApproxEqAbs(@as(f32, 0.0), light_tokens.blur.scrim, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.14), light_tokens.scroll.deceleration_per_second, 0.001);

    main.update(&model, .theme_dark, &fx);
    const dark_tokens = app_module.appTokens(&model);
    try testing.expectApproxEqAbs(@as(f32, 1.0), dark_tokens.colors.surface.a, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 1.0), dark_tokens.colors.surface_subtle.a, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 1.0), dark_tokens.colors.surface_pressed.a, 0.001);
    try testing.expectEqualDeep(dark_tokens.controls.dialog.background.?, dark_tokens.controls.dialog.hover_background.?);
    try testing.expectEqualDeep(dark_tokens.controls.dialog.background.?, dark_tokens.controls.dialog.pressed_background.?);
    try testing.expectApproxEqAbs(@as(f32, 0.0), dark_tokens.blur.scrim, 0.001);
    main.update(&model, .theme_light, &fx);

    // 2. Compact sidebar widths (216 expanded, 60 collapsed).
    try testing.expectApproxEqAbs(@as(f32, 216.0), model.sidebar_width(), 0.01);
    main.update(&model, .toggle_sidebar, &fx);
    try testing.expectApproxEqAbs(@as(f32, 60.0), model.sidebar_width(), 0.01);
    main.update(&model, .toggle_sidebar, &fx);

    // 3. Server profile dialog keeps identical height across Password -> Key -> Agent AND keeps Save/Cancel strictly inside the dialog frame.
    const layout_nodes = try arena.alloc(canvas.WidgetLayoutNode, 8192);
    const viewport = native_sdk.geometry.RectF.init(0, 0, app_module.window_width, app_module.window_height);

    main.update(&model, .open_add_profile, &fx);
    const pw_tree = try buildTree(arena, &model);
    const pw_layout = try canvas.layoutWidgetTree(pw_tree.root, viewport, layout_nodes);
    var pw_dialog_rect: ?native_sdk.geometry.RectF = null;
    var pw_save_rect: ?native_sdk.geometry.RectF = null;
    for (pw_layout.nodes) |node| {
        if (node.widget.kind == .dialog and pw_dialog_rect == null) pw_dialog_rect = node.frame;
        if (node.widget.kind == .button and std.mem.eql(u8, node.widget.text, "Save profile")) pw_save_rect = node.frame;
    }
    try testing.expect(pw_dialog_rect != null);
    try testing.expect(pw_save_rect != null);
    try testing.expect(pw_save_rect.?.y + pw_save_rect.?.height <= pw_dialog_rect.?.y + pw_dialog_rect.?.height - 8.0);

    main.update(&model, .editor_auth_key, &fx);
    const key_tree = try buildTree(arena, &model);
    const key_layout = try canvas.layoutWidgetTree(key_tree.root, viewport, layout_nodes);
    var key_dialog_rect: ?native_sdk.geometry.RectF = null;
    var key_save_rect: ?native_sdk.geometry.RectF = null;
    for (key_layout.nodes) |node| {
        if (node.widget.kind == .dialog and key_dialog_rect == null) key_dialog_rect = node.frame;
        if (node.widget.kind == .button and std.mem.eql(u8, node.widget.text, "Save profile")) key_save_rect = node.frame;
    }
    try testing.expect(key_dialog_rect != null);
    try testing.expect(key_save_rect != null);
    try testing.expectApproxEqAbs(pw_dialog_rect.?.y, key_dialog_rect.?.y, 0.5);
    try testing.expectApproxEqAbs(pw_dialog_rect.?.height, key_dialog_rect.?.height, 0.5);
    try testing.expect(key_save_rect.?.y + key_save_rect.?.height <= key_dialog_rect.?.y + key_dialog_rect.?.height - 8.0);
    main.update(&model, .close_editor, &fx);

    // 4. Settings dialog keeps identical height across Appearance -> AI & Exa tabs.
    main.update(&model, .open_settings, &fx);
    main.update(&model, .settings_appearance, &fx);
    const app_settings_tree = try buildTree(arena, &model);
    const app_settings_layout = try canvas.layoutWidgetTree(app_settings_tree.root, viewport, layout_nodes);
    var app_settings_rect: ?native_sdk.geometry.RectF = null;
    for (app_settings_layout.nodes) |node| {
        if (node.widget.kind == .dialog) {
            app_settings_rect = node.frame;
            break;
        }
    }
    try testing.expect(app_settings_rect != null);

    main.update(&model, .settings_ai_exa, &fx);
    const ai_settings_tree = try buildTree(arena, &model);
    const ai_settings_layout = try canvas.layoutWidgetTree(ai_settings_tree.root, viewport, layout_nodes);
    var ai_settings_rect: ?native_sdk.geometry.RectF = null;
    for (ai_settings_layout.nodes) |node| {
        if (node.widget.kind == .dialog) {
            ai_settings_rect = node.frame;
            break;
        }
    }
    try testing.expect(ai_settings_rect != null);
    try testing.expectApproxEqAbs(app_settings_rect.?.y, ai_settings_rect.?.y, 0.5);
    try testing.expectApproxEqAbs(app_settings_rect.?.height, ai_settings_rect.?.height, 0.5);
    main.update(&model, .close_settings, &fx);

    // 5. Opening a server pane surfaces VNC and AI directly in the pane quick-view segmented bar.
    main.update(&model, .{ .open_server = "1" }, &fx);
    const server_tree = try buildTree(arena, &model);
    _ = try expectByText(server_tree.root, .segmented_control, "VNC");
    _ = try expectByText(server_tree.root, .segmented_control, "AI");

    // 6. Conditional disclosure: Password/Key/Passphrase inputs appear strictly for their active mode; Jump Host hides with 0 candidates; Exa & AI provider forms hide until toggled/opened.
    var empty_model = main.initialModel();
    main.update(&empty_model, .open_add_profile, &fx);
    try testing.expect(!empty_model.editor_has_jump_candidates());
    try testing.expectApproxEqAbs(@as(f32, 492.0), empty_model.editor_dialog_height(), 0.01);
    try testing.expect(empty_model.editor_is_password());
    try testing.expect(!empty_model.editor_is_key());
    try testing.expect(!empty_model.editor_passphrase_visible());

    // Toggling Key + Key has a passphrase reveals the passphrase input and keeps Save profile inside the compact 492px frame.
    main.update(&empty_model, .editor_auth_key, &fx);
    try testing.expect(!empty_model.editor_passphrase_visible());
    main.update(&empty_model, .editor_toggle_passphrase, &fx);
    try testing.expect(empty_model.editor_passphrase_visible());
    const pass_tree = try buildTree(arena, &empty_model);
    const pass_layout = try canvas.layoutWidgetTree(pass_tree.root, viewport, layout_nodes);
    var pass_dialog_rect: ?native_sdk.geometry.RectF = null;
    var pass_save_rect: ?native_sdk.geometry.RectF = null;
    for (pass_layout.nodes) |node| {
        if (node.widget.kind == .dialog and pass_dialog_rect == null) pass_dialog_rect = node.frame;
        if (node.widget.kind == .button and std.mem.eql(u8, node.widget.text, "Save profile")) pass_save_rect = node.frame;
    }
    try testing.expect(pass_dialog_rect != null);
    try testing.expect(pass_save_rect != null);
    try testing.expect(pass_save_rect.?.y + pass_save_rect.?.height <= pass_dialog_rect.?.y + pass_dialog_rect.?.height - 8.0);

    try testing.expect(!empty_model.ai_provider_form_visible());
    try testing.expect(!empty_model.exa_enabled());
    main.update(&empty_model, .ai_provider_new, &fx);
    try testing.expect(empty_model.ai_provider_form_visible());
    main.update(&empty_model, .ai_provider_cancel, &fx);
    try testing.expect(!empty_model.ai_provider_form_visible());
}

test "theme follows system appearance on startup and live changes unless manually overridden" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    var fx = Effects.init(arena);
    fx.executor = .fake;

    // Starts in System mode.
    try testing.expect(model.is_system_theme());
    try testing.expect(!model.dark);

    // OS dark appearance updates resolved theme while in System mode.
    const dark_ev = app_module.onAppearance(.{ .color_scheme = .dark }) orelse return error.MissingAppearanceMsg;
    main.update(&model, dark_ev, &fx);
    try testing.expect(model.is_system_theme());
    try testing.expect(model.dark);

    // OS light appearance switches back automatically.
    const light_ev = app_module.onAppearance(.{ .color_scheme = .light }) orelse return error.MissingAppearanceMsg;
    main.update(&model, light_ev, &fx);
    try testing.expect(!model.dark);

    // Manual override pins Dark even when OS reports Light.
    main.update(&model, .theme_dark, &fx);
    try testing.expect(model.is_dark());
    try testing.expect(!model.is_system_theme());
    main.update(&model, light_ev, &fx);
    try testing.expect(model.dark);

    // Returning to System mode immediately syncs to the last reported OS appearance (Light).
    main.update(&model, .theme_system, &fx);
    try testing.expect(model.is_system_theme());
    try testing.expect(!model.dark);
}

fn findPopoverByContour(widget: canvas.Widget, contour: canvas.SurfaceContour) ?canvas.Widget {
    if (widget.kind == .popover and widget.style.surface_contour == contour) return widget;
    for (widget.children) |child| {
        if (findPopoverByContour(child, contour)) |found| return found;
    }
    return null;
}

test "MorphGlass: top drip, status drip, hover-intent dwell/warm handoff, and in-place subviews" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.servers = &sample_servers;
    var fx = Effects.init(arena);
    fx.executor = .fake;

    // Hovering over the top drip trigger arms dwell (does not open immediately) and activates fast drain timer.
    main.update(&model, .hover_enter_top_drip, &fx);
    try testing.expect(!model.top_drip_shown());
    try testing.expect(model.morph.needsFastTimer());

    // Tick past the 180ms dwell threshold (12 x 16ms = 192ms).
    var step: usize = 0;
    while (step < 12) : (step += 1) {
        main.update(&model, .{ .drain = .{ .key = 1, .outcome = .fired } }, &fx);
    }
    try testing.expect(model.top_drip_shown());
    try testing.expect(model.morph.opened_by_hover);

    // Build tree and verify the popover carries the liquid meniscus `drip_top` contour and root action tiles.
    var tree = try buildTree(arena, &model);
    try testing.expect(findPopoverByContour(tree.root, .drip_top) != null);
    _ = try expectByLabel(tree.root, .list_item, "Servers");
    _ = try expectByLabel(tree.root, .list_item, "Frames");
    _ = try expectByLabel(tree.root, .list_item, "Quick Find");

    // In-place morph to Servers subview keeps the same drip open and pins it against hover collapse.
    main.update(&model, .drip_show_servers, &fx);
    try testing.expect(model.top_drip_shown());
    try testing.expect(model.drip_is_servers());
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "prod-web-1");
    _ = try expectByText(tree.root, .text, "staging-db");

    // Back to root and close cleanly.
    main.update(&model, .drip_back_root, &fx);
    try testing.expect(model.drip_is_root());
    main.update(&model, .close_morph_menu, &fx);
    try testing.expect(!model.top_drip_shown());

    // Hovering status drip -> open -> leave grace closes -> sibling warm handoff opens top drip immediately (0ms dwell).
    main.update(&model, .hover_enter_status_drip, &fx);
    step = 0;
    while (step < 12) : (step += 1) {
        main.update(&model, .{ .drain = .{ .key = 1, .outcome = .fired } }, &fx);
    }
    try testing.expect(model.status_drip_shown());
    tree = try buildTree(arena, &model);
    try testing.expect(findPopoverByContour(tree.root, .drip_top) != null);

    main.update(&model, .hover_leave_status_drip, &fx);
    step = 0;
    while (step < 11) : (step += 1) {
        main.update(&model, .{ .drain = .{ .key = 1, .outcome = .fired } }, &fx);
    }
    try testing.expect(!model.status_drip_shown());

    // Warm window active -> entering top drip opens immediately without waiting for dwell.
    main.update(&model, .hover_enter_top_drip, &fx);
    try testing.expect(model.top_drip_shown());
}

test "MorphGlass: drag-to-edge docking, onboarding whisper, edge drawer contours, and top re-dock" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.servers = &sample_servers;
    var fx = Effects.init(arena);
    fx.executor = .fake;

    // Live drag toward left window edge shows drag pill hint.
    main.update(&model, .{ .drip_drag = .{
        .sourceId = 1,
        .phase = 0,
        .x = 24,
        .y = 320,
        .viewWidth = 1140,
        .viewHeight = 720,
    } }, &fx);
    try testing.expect(model.drip_is_dragging());
    try testing.expect(model.edge_dock_overlay_visible());

    // Drop on left edge docks drawer with `edge_left` contour and onboarding whisper.
    main.update(&model, .{ .drip_drag = .{
        .sourceId = 1,
        .phase = 1,
        .x = 24,
        .y = 320,
        .viewWidth = 1140,
        .viewHeight = 720,
    } }, &fx);
    try testing.expect(model.drip_docked_left());
    try testing.expect(model.edge_drawer_shown());
    try testing.expect(model.morph_whisper_visible());
    try testing.expectEqualStrings("Touch the left edge for it", model.morph_whisper_text());

    var tree = try buildTree(arena, &model);
    try testing.expect(findPopoverByContour(tree.root, .edge_left) != null);

    // Dock to right edge verifies `edge_right` contour and right whisper.
    main.update(&model, .dock_drip_right, &fx);
    try testing.expect(model.drip_docked_right());
    try testing.expectEqualStrings("Touch the right edge for it", model.morph_whisper_text());
    tree = try buildTree(arena, &model);
    try testing.expect(findPopoverByContour(tree.root, .edge_right) != null);

    // Re-dock to top bar restores top drip.
    main.update(&model, .dock_drip_top, &fx);
    try testing.expect(model.drip_docked_top());
    try testing.expect(model.top_drip_shown());
}

test "MorphGlass: pane actions in-place Dock subview morph and deduplicated More server tools menu" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.servers = &sample_servers;
    var fx = Effects.init(arena);
    fx.executor = .fake;

    main.update(&model, .{ .open_server = "1" }, &fx);
    main.update(&model, .{ .open_server = "2" }, &fx);
    const pane_id = model.tabs[0].session.terminal_key;

    // Open pane actions menu -> verify `bridge_right` contour and root width target 260.
    main.update(&model, .{ .toggle_pane_menu_for = pane_id }, &fx);
    try testing.expectEqual(pane_id, model.pane_menu_pane_id);
    try testing.expect(!model.pane_menu_is_dock_subview());
    var tree = try buildTree(arena, &model);
    try testing.expect(findPopoverByContour(tree.root, .bridge_right) != null);
    _ = try expectByText(tree.root, .menu_item, "Dock with another pane...");

    // Morph in-place to Dock subview -> width target expands to 312 and shows directional dock controls.
    main.update(&model, .pane_menu_show_dock, &fx);
    try testing.expect(model.pane_menu_is_dock_subview());
    try testing.expectApproxEqAbs(@as(f32, 312.0), model.morph.width_spring.target, 0.01);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .button, "Left");
    _ = try expectByText(tree.root, .button, "Group");

    // Back returns to root without closing the popover.
    main.update(&model, .pane_menu_back_root, &fx);
    try testing.expect(!model.pane_menu_is_dock_subview());
    try testing.expectEqual(pane_id, model.pane_menu_pane_id);

    // Open deduplicated More tools menu -> shows Operations/Access items (Scripts, Deploy, Keys, Agent).
    main.update(&model, .{ .toggle_views_menu_for = pane_id }, &fx);
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .menu_item, "Scripts");
    _ = try expectByText(tree.root, .menu_item, "Deploy");
    _ = try expectByText(tree.root, .menu_item, "Keys");
    _ = try expectByText(tree.root, .menu_item, "Agent");
}

test "MorphGlass: Saved Workspace Frames save/load/delete and actionable Undo layout toast" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.servers = &sample_servers;
    var fx = Effects.init(arena);
    fx.executor = .fake;

    // Open two servers in Columns layout.
    main.update(&model, .{ .open_server = "1" }, &fx);
    main.update(&model, .{ .open_server = "2" }, &fx);
    main.update(&model, .choose_layout_columns, &fx);
    try testing.expect(model.layout_is_columns());
    try testing.expect(model.toast_has_action());
    try testing.expectEqualStrings("Undo", model.toast_action_label());

    // Undo layout restores Balanced immediately via the toast action pill.
    main.update(&model, .toast_trigger_action, &fx);
    try testing.expect(model.layout_is_balanced());

    // Switch to Focus and save a Frame through the layout popover's in-place Save Frame morph.
    main.update(&model, .choose_layout_focus, &fx);
    main.update(&model, .toggle_layout_menu, &fx);
    main.update(&model, .open_save_frame_form, &fx);
    try testing.expect(model.layout_menu_is_save_frame());
    const tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .button, "Save frame");

    model.frame_name_buffer.set("Prod Triage");
    main.update(&model, .save_workspace_frame, &fx);
    try testing.expectEqual(@as(usize, 1), model.saved_frame_rows().len);
    try testing.expectEqualStrings("Prod Triage", model.saved_frame_rows()[0].name);

    // Close second tab and change layout to Balanced, then restore the saved frame.
    main.update(&model, .{ .close_tab = 1 }, &fx);
    main.update(&model, .choose_layout_balanced, &fx);
    try testing.expectEqual(@as(usize, 1), model.tabs_len);

    main.update(&model, .{ .load_saved_frame = 0 }, &fx);
    try testing.expectEqual(@as(usize, 2), model.tabs_len);
    try testing.expect(model.layout_is_focus());

    // Delete saved frame cleans up the list.
    main.update(&model, .{ .delete_saved_frame = 0 }, &fx);
    try testing.expect(model.saved_frames_empty());
}

test "MorphGlass: live fuzzy Command Palette filtering, Glass Look tokens, OS a11y, and zero-idle CPU settle" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.servers = &sample_servers;
    var fx = Effects.init(arena);
    fx.executor = .fake;

    // 1. Live fuzzy palette filtering shrinks height and ranks matching servers/actions.
    main.update(&model, .{ .open_server = "1" }, &fx);
    main.update(&model, .open_palette, &fx);
    const full_height = model.palette_list_height();
    main.update(&model, .{ .palette_edit = .{ .insert_text = "stag" } }, &fx);
    try testing.expectEqual(@as(usize, 1), model.palette_server_rows().len);
    try testing.expectEqualStrings("staging-db", model.palette_server_rows()[0].name);
    try testing.expect(model.palette_list_height() < full_height);
    const tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .list_item, "staging-db");
    main.update(&model, .close_palette, &fx);

    // 2. Glass Look material presets update localized popover blur tokens while preserving scrim = 0.
    const liquid_tokens = app_module.appTokens(&model);
    try testing.expectApproxEqAbs(@as(f32, 14.0), liquid_tokens.blur.md, 0.01);
    try testing.expectEqual(@as(f32, 0.0), liquid_tokens.blur.scrim);

    main.update(&model, .set_glass_look_frosted, &fx);
    try testing.expect(model.glass_look_is_frosted());
    const frosted_tokens = app_module.appTokens(&model);
    try testing.expectApproxEqAbs(@as(f32, 28.0), frosted_tokens.blur.md, 0.01);
    try testing.expectEqual(@as(f32, 0.0), frosted_tokens.blur.scrim);

    main.update(&model, .set_glass_look_solid, &fx);
    try testing.expect(model.glass_look_is_solid());
    const solid_tokens = app_module.appTokens(&model);
    try testing.expectEqual(@as(f32, 0.0), solid_tokens.blur.md);
    try testing.expectEqual(@as(f32, 0.0), solid_tokens.blur.sm);

    // 3. OS high_contrast forces solid glass; OS reduce_motion snaps springs instantaneously.
    main.update(&model, .set_glass_look_liquid, &fx);
    const a11y_ev = app_module.onAppearance(.{ .color_scheme = .dark, .reduce_motion = true, .high_contrast = true }) orelse return error.MissingAppearanceMsg;
    main.update(&model, a11y_ev, &fx);
    const hc_tokens = app_module.appTokens(&model);
    try testing.expectEqual(@as(f32, 0.0), hc_tokens.blur.md);
    main.update(&model, .toggle_top_drip, &fx);
    try testing.expect(!model.morph.isAnimating());
    main.update(&model, .close_morph_menu, &fx);

    // 4. With reduce_motion off, springs settle cleanly and drain_timer_mode returns to idle (.off) once toast clears.
    const normal_ev = app_module.onAppearance(.{ .color_scheme = .dark, .reduce_motion = false, .high_contrast = false }) orelse return error.MissingAppearanceMsg;
    main.update(&model, normal_ev, &fx);
    main.update(&model, .dismiss_toast, &fx);
    main.update(&model, .toggle_top_drip, &fx);
    try testing.expect(model.morph.isAnimating());

    var ticks: usize = 0;
    while (model.morph.needsFastTimer() and ticks < 120) : (ticks += 1) {
        main.update(&model, .{ .drain = .{ .key = 1, .outcome = .fired } }, &fx);
    }
    try testing.expect(!model.morph.needsFastTimer());
    try testing.expectEqual(app_module.DrainMode.off, model.drain_timer_mode);
}

fn findWidgetByKindWithBlur(widget: canvas.Widget, kind: canvas.WidgetKind, blur: canvas.BlurTokenRef) ?canvas.Widget {
    if (widget.kind == kind and widget.backdrop_blur_token == blur) return widget;
    for (widget.children) |child| {
        if (findWidgetByKindWithBlur(child, kind, blur)) |found| return found;
    }
    return null;
}

test "MorphGlass whole-app: spring sidebar, Enter-to-run glass palette, glass dialogs/toast, and unified Look tokens" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.servers = &sample_servers;
    var fx = Effects.init(arena);
    fx.executor = .fake;

    // 1. Sidebar glides smoothly via sidebar_spring while preserving logical sidebar_width target.
    try testing.expectApproxEqAbs(@as(f32, 216.0), model.sidebar_animated_width(), 0.01);
    main.update(&model, .toggle_sidebar, &fx);
    try testing.expectApproxEqAbs(@as(f32, 60.0), model.sidebar_width(), 0.01);
    try testing.expect(model.morph.isAnimating());
    var steps: usize = 0;
    while (model.morph.isAnimating() and steps < 120) : (steps += 1) {
        main.update(&model, .{ .drain = .{ .key = 1, .outcome = .fired } }, &fx);
    }
    try testing.expect(!model.morph.isAnimating());
    try testing.expectApproxEqAbs(@as(f32, 60.0), model.sidebar_animated_width(), 0.5);
    try testing.expectEqual(app_module.DrainMode.off, model.drain_timer_mode);

    // 2. Command Palette renders as a backdrop-blur="md" MorphGlass dialog, reports empty matches, and Enter/Run executes top match.
    main.update(&model, .open_palette, &fx);
    var tree = try buildTree(arena, &model);
    try testing.expect(findWidgetByKindWithBlur(tree.root, .dialog, .md) != null);

    main.update(&model, .{ .palette_edit = .{ .insert_text = "zzzznohit" } }, &fx);
    try testing.expect(model.palette_no_matches());
    main.update(&model, .{ .palette_edit = .clear }, &fx);
    main.update(&model, .{ .palette_edit = .{ .insert_text = "stag" } }, &fx);
    try testing.expect(!model.palette_no_matches());
    main.update(&model, .palette_submit, &fx);
    try testing.expect(!model.palette_open);
    try testing.expectEqualStrings("2", model.selected);

    // 3. Settings and Server Profile dialogs carry localized backdrop-blur="md", and toast floats as backdrop-blur="sm" card.
    main.update(&model, .open_settings, &fx);
    tree = try buildTree(arena, &model);
    try testing.expect(findWidgetByKindWithBlur(tree.root, .dialog, .md) != null);
    main.update(&model, .close_settings, &fx);

    main.update(&model, .set_glass_look_frosted, &fx);
    tree = try buildTree(arena, &model);
    try testing.expect(findWidgetByKindWithBlur(tree.root, .card, .sm) != null);

    // 4. Unified appTokens: dialogs stay invariant across hover/press, segmented controls use vibrant accent pills in glass looks and revert cleanly in Solid.
    const glass_tokens = app_module.appTokens(&model);
    try testing.expectEqual(glass_tokens.controls.dialog.background, glass_tokens.controls.dialog.hover_background);
    try testing.expect(glass_tokens.controls.dialog.background.?.a < 1.0);
    try testing.expectEqual(glass_tokens.colors.accent, glass_tokens.controls.segmented_control.active_background.?);
    try testing.expectEqual(@as(f32, 0.0), glass_tokens.blur.scrim);

    main.update(&model, .set_glass_look_solid, &fx);
    const solid_tokens = app_module.appTokens(&model);
    try testing.expectEqual(@as(f32, 1.0), solid_tokens.controls.dialog.background.?.a);
    try testing.expectEqual(solid_tokens.colors.surface, solid_tokens.controls.segmented_control.active_background.?);
}


