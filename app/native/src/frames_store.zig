const std = @import("std");
const builtin = @import("builtin");
const workspace = @import("workspace_layout.zig");

pub const max_frames: usize = 16;
pub const max_frame_panes: usize = workspace.max_panes;

pub const Error = error{
    CorruptFrames,
    SerializeFailed,
    EmptyName,
    EmptyPanes,
};

pub const FramePane = struct {
    server_id_buf: [64]u8 = [_]u8{0} ** 64,
    server_id_len: usize = 0,
    route_buf: [24]u8 = [_]u8{0} ** 24,
    route_len: usize = 0,

    pub fn init(server_id: []const u8, route: []const u8) FramePane {
        var pane: FramePane = .{};
        const sid_len = @min(server_id.len, pane.server_id_buf.len);
        @memcpy(pane.server_id_buf[0..sid_len], server_id[0..sid_len]);
        pane.server_id_len = sid_len;
        const r_len = @min(route.len, pane.route_buf.len);
        @memcpy(pane.route_buf[0..r_len], route[0..r_len]);
        pane.route_len = r_len;
        return pane;
    }

    pub fn serverId(self: *const FramePane) []const u8 {
        return self.server_id_buf[0..self.server_id_len];
    }

    pub fn routeName(self: *const FramePane) []const u8 {
        return self.route_buf[0..self.route_len];
    }
};

pub const SavedFrame = struct {
    name_buf: [64]u8 = [_]u8{0} ** 64,
    name_len: usize = 0,
    layout_variant: workspace.Variant = .balanced,
    panes: [max_frame_panes]FramePane = [_]FramePane{.{}} ** max_frame_panes,
    panes_len: usize = 0,
    main_split: f32 = 0.5,
    sub_a_split: f32 = 0.5,
    sub_b_split: f32 = 0.5,

    pub fn name(self: *const SavedFrame) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn setName(self: *SavedFrame, raw: []const u8) void {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        const count = @min(trimmed.len, self.name_buf.len);
        @memcpy(self.name_buf[0..count], trimmed[0..count]);
        self.name_len = count;
    }

    pub fn addPane(self: *SavedFrame, server_id: []const u8, route: []const u8) void {
        if (self.panes_len >= max_frame_panes or server_id.len == 0) return;
        self.panes[self.panes_len] = FramePane.init(server_id, route);
        self.panes_len += 1;
    }

    pub fn summary(self: *const SavedFrame, buf: []u8) []const u8 {
        const plural = if (self.panes_len == 1) "pane" else "panes";
        return std.fmt.bufPrint(buf, "{s} · {d} {s}", .{
            self.layout_variant.label(),
            self.panes_len,
            plural,
        }) catch self.layout_variant.label();
    }
};

pub const FrameList = struct {
    items: [max_frames]SavedFrame = [_]SavedFrame{.{}} ** max_frames,
    len: usize = 0,

    pub fn slice(self: *const FrameList) []const SavedFrame {
        return self.items[0..self.len];
    }

    pub fn findByName(self: *const FrameList, target_name: []const u8) ?usize {
        for (self.items[0..self.len], 0..) |*item, idx| {
            if (std.ascii.eqlIgnoreCase(item.name(), target_name)) return idx;
        }
        return null;
    }

    pub fn upsert(self: *FrameList, frame: SavedFrame) !void {
        if (frame.name_len == 0) return error.EmptyName;
        if (frame.panes_len == 0) return error.EmptyPanes;
        if (self.findByName(frame.name())) |idx| {
            self.items[idx] = frame;
            return;
        }
        if (self.len >= max_frames) {
            // Evict the oldest frame to make room for the newest saved frame.
            var i: usize = 1;
            while (i < self.len) : (i += 1) {
                self.items[i - 1] = self.items[i];
            }
            self.items[max_frames - 1] = frame;
            return;
        }
        self.items[self.len] = frame;
        self.len += 1;
    }

    pub fn removeAt(self: *FrameList, index: usize) bool {
        if (index >= self.len) return false;
        var i = index;
        while (i + 1 < self.len) : (i += 1) {
            self.items[i] = self.items[i + 1];
        }
        self.len -= 1;
        self.items[self.len] = .{};
        return true;
    }

    pub fn removeByName(self: *FrameList, target_name: []const u8) bool {
        const idx = self.findByName(target_name) orelse return false;
        return self.removeAt(idx);
    }
};

const JsonPane = struct {
    server_id: []const u8,
    route: []const u8,
};

const JsonFrame = struct {
    name: []const u8,
    layout: []const u8 = "balanced",
    panes: []const JsonPane = &.{},
    main_split: f32 = 0.5,
    sub_a_split: f32 = 0.5,
    sub_b_split: f32 = 0.5,
};

fn parseVariant(raw: []const u8) workspace.Variant {
    if (std.ascii.eqlIgnoreCase(raw, "columns")) return .columns;
    if (std.ascii.eqlIgnoreCase(raw, "focus")) return .focus;
    return .balanced;
}

fn variantSlug(variant: workspace.Variant) []const u8 {
    return switch (variant) {
        .balanced => "balanced",
        .columns => "columns",
        .focus => "focus",
    };
}

fn clampSplit(value: f32) f32 {
    if (!std.math.isFinite(value)) return 0.5;
    return std.math.clamp(value, workspace.min_split_fraction, workspace.max_split_fraction);
}

fn quarantineCorruptFile(io: std.Io, path: []const u8) void {
    var corrupt_buf: [2048]u8 = undefined;
    const corrupt_path = std.fmt.bufPrint(&corrupt_buf, "{s}.corrupt", .{path}) catch return;
    std.Io.Dir.cwd().deleteFile(io, corrupt_path) catch {};
    std.Io.Dir.renameAbsolute(path, corrupt_path, io) catch {};
}

pub fn load(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !FrameList {
    const content = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(512 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer allocator.free(content);

    var parsed = std.json.parseFromSlice([]JsonFrame, allocator, content, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch {
        quarantineCorruptFile(io, path);
        return error.CorruptFrames;
    };
    defer parsed.deinit();

    var list: FrameList = .{};
    for (parsed.value) |entry| {
        var frame: SavedFrame = .{
            .layout_variant = parseVariant(entry.layout),
            .main_split = clampSplit(entry.main_split),
            .sub_a_split = clampSplit(entry.sub_a_split),
            .sub_b_split = clampSplit(entry.sub_b_split),
        };
        frame.setName(entry.name);
        for (entry.panes) |p| {
            frame.addPane(p.server_id, p.route);
        }
        if (frame.name_len > 0 and frame.panes_len > 0) {
            list.upsert(frame) catch {};
        }
    }
    return list;
}

pub fn save(io: std.Io, allocator: std.mem.Allocator, path: []const u8, list: *const FrameList) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(io, dir);

    var json_frames: std.ArrayList(JsonFrame) = .empty;
    defer json_frames.deinit(allocator);
    var pane_storage: [max_frames][max_frame_panes]JsonPane = undefined;

    for (list.items[0..list.len], 0..) |*frame, f_idx| {
        var p_idx: usize = 0;
        while (p_idx < frame.panes_len) : (p_idx += 1) {
            pane_storage[f_idx][p_idx] = .{
                .server_id = frame.panes[p_idx].serverId(),
                .route = frame.panes[p_idx].routeName(),
            };
        }
        try json_frames.append(allocator, .{
            .name = frame.name(),
            .layout = variantSlug(frame.layout_variant),
            .panes = pane_storage[f_idx][0..frame.panes_len],
            .main_split = clampSplit(frame.main_split),
            .sub_a_split = clampSplit(frame.sub_a_split),
            .sub_b_split = clampSplit(frame.sub_b_split),
        });
    }

    var buffer: [128 * 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    std.json.Stringify.value(json_frames.items, .{ .whitespace = .indent_2 }, &writer) catch return error.SerializeFailed;

    var temp_buffer: [2048]u8 = undefined;
    const temp_path = try std.fmt.bufPrint(&temp_buffer, "{s}.tmp", .{path});
    cwd.deleteFile(io, temp_path) catch {};
    var file = if (comptime builtin.os.tag == .windows)
        try cwd.createFile(io, temp_path, .{ .exclusive = true })
    else
        try cwd.createFile(io, temp_path, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    var closed = false;
    defer if (!closed) file.close(io);
    try file.writeStreamingAll(io, writer.buffered());
    try file.sync(io);
    file.close(io);
    closed = true;
    try std.Io.Dir.renameAbsolute(temp_path, path, io);
}

fn testDir(io: std.Io, buffer: []u8) ![]const u8 {
    const tmp = if (std.c.getenv("TMPDIR")) |value| std.mem.span(value) else "/tmp";
    const random: u64 = @intCast(std.Io.Timestamp.now(io, .real).nanoseconds);
    const dir = try std.fmt.bufPrint(buffer, "{s}/oars-frames-{x}", .{ tmp, random });
    try std.Io.Dir.cwd().createDirPath(io, dir);
    return dir;
}

test "frames store saves, loads, upserts, removes, and quarantines corrupt files" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const allocator = std.testing.allocator;

    var dir_buf: [1024]u8 = undefined;
    const dir = try testDir(io, &dir_buf);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var path_buf: [1024]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/frames.json", .{dir});

    const initial = try load(io, allocator, path);
    try std.testing.expectEqual(@as(usize, 0), initial.len);

    var list: FrameList = .{};
    var prod: SavedFrame = .{ .layout_variant = .focus, .main_split = 0.62 };
    prod.setName("Prod Triage");
    prod.addPane("srv-1", "terminal");
    prod.addPane("srv-2", "logs");
    try list.upsert(prod);

    var db: SavedFrame = .{ .layout_variant = .columns };
    db.setName("DB Fleet");
    db.addPane("srv-2", "monitor");
    try list.upsert(db);

    try save(io, allocator, path, &list);

    const loaded = try load(io, allocator, path);
    try std.testing.expectEqual(@as(usize, 2), loaded.len);
    try std.testing.expectEqualStrings("Prod Triage", loaded.items[0].name());
    try std.testing.expectEqual(workspace.Variant.focus, loaded.items[0].layout_variant);
    try std.testing.expectApproxEqAbs(@as(f32, 0.62), loaded.items[0].main_split, 0.001);
    try std.testing.expectEqual(@as(usize, 2), loaded.items[0].panes_len);
    try std.testing.expectEqualStrings("logs", loaded.items[0].panes[1].routeName());

    // Case-insensitive upsert replaces existing frame.
    var updated = loaded;
    var prod_v2: SavedFrame = .{ .layout_variant = .balanced };
    prod_v2.setName("prod triage");
    prod_v2.addPane("srv-1", "files");
    try updated.upsert(prod_v2);
    try std.testing.expectEqual(@as(usize, 2), updated.len);
    try std.testing.expectEqual(workspace.Variant.balanced, updated.items[0].layout_variant);
    try std.testing.expectEqualStrings("files", updated.items[0].panes[0].routeName());

    try std.testing.expect(updated.removeByName("DB Fleet"));
    try std.testing.expectEqual(@as(usize, 1), updated.len);

    // Corrupt file is quarantined instead of silently discarded.
    {
        var corrupt_file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        defer corrupt_file.close(io);
        try corrupt_file.writeStreamingAll(io, "{not valid json");
    }
    try std.testing.expectError(error.CorruptFrames, load(io, allocator, path));
    var quarantine_buf: [1024]u8 = undefined;
    const quarantine_path = try std.fmt.bufPrint(&quarantine_buf, "{s}.corrupt", .{path});
    const quarantined = try std.Io.Dir.cwd().readFileAlloc(io, quarantine_path, allocator, .limited(1024));
    defer allocator.free(quarantined);
    try std.testing.expectEqualStrings("{not valid json", quarantined);
}
