//! Native updater boundary and bounded release notification-feed parser.
//!
//! Pure Zig implementation without platform C updater linkage: version comparison, strict schema_version=1 release-feed
//! parsing, and JSON status serialization work identically across macOS,
//! Linux, Windows, and mobile targets.

const std = @import("std");

/// Set from app.json by build.zig.
pub const version: []const u8 = @import("build_options").version;
pub const state_names = [_][]const u8{
    "unavailable",
    "idle",
    "checking",
    "available",
    "downloading",
    "verifying",
    "ready",
    "blocked",
    "error",
};

pub const UpdateMode = enum(u8) {
    unavailable = 0,
    sparkle = 1,
    homebrew = 2,
    manual = 3,

    pub fn jsonName(self: UpdateMode) []const u8 {
        return @tagName(self);
    }
};

pub const UpdateState = enum(u8) {
    unavailable = 0,
    idle = 1,
    checking = 2,
    available = 3,
    downloading = 4,
    verifying = 5,
    ready = 6,
    blocked = 7,
    @"error" = 8,

    pub fn jsonName(self: UpdateState) []const u8 {
        return state_names[@intFromEnum(self)];
    }
};

pub const UpdateStatus = struct {
    mode: UpdateMode = .manual,
    state: UpdateState = .idle,
    automatic_checks: bool = false,
    automatic_downloads: bool = false,
    can_check: bool = true,
    can_resume: bool = false,
    can_install: bool = false,
    can_cancel: bool = false,
    install_when_idle: bool = false,
    downloaded_bytes: u64 = 0,
    total_bytes: u64 = 0,
    latest_version: []const u8 = "",
    message: []const u8 = "",
    release_notes: []const u8 = "",
};

pub fn parseVersion(value: []const u8) ![3]u32 {
    if (value.len == 0 or value.len > 32) return error.InvalidVersion;
    var parts = std.mem.splitScalar(u8, value, '.');
    var result: [3]u32 = undefined;
    for (&result) |*part| {
        const text = parts.next() orelse return error.InvalidVersion;
        if (text.len == 0 or (text.len > 1 and text[0] == '0')) return error.InvalidVersion;
        for (text) |ch| if (ch < '0' or ch > '9') return error.InvalidVersion;
        part.* = std.fmt.parseInt(u32, text, 10) catch return error.InvalidVersion;
    }
    if (parts.next() != null) return error.InvalidVersion;
    return result;
}

pub fn compareVersions(left: []const u8, right: []const u8) !std.math.Order {
    const a = try parseVersion(left);
    const b = try parseVersion(right);
    for (a, b) |l, r| {
        if (l < r) return .lt;
        if (l > r) return .gt;
    }
    return .eq;
}

pub fn newer(candidate: []const u8, current: []const u8) !bool {
    return (try compareVersions(candidate, current)) == .gt;
}

pub fn parseFeed(allocator: std.mem.Allocator, data: []const u8, current: []const u8, output: []u8) !bool {
    if (data.len > 128 * 1024) return error.FeedTooLarge;
    const Feed = struct { schema_version: u8, version: []const u8 };
    var parsed = try std.json.parseFromSlice(Feed, allocator, data, .{ .ignore_unknown_fields = false });
    defer parsed.deinit();
    if (parsed.value.schema_version != 1) return error.InvalidFeed;
    const found = try newer(parsed.value.version, current);
    if (parsed.value.version.len >= output.len) return error.InvalidVersion;
    @memcpy(output[0..parsed.value.version.len], parsed.value.version);
    output[parsed.value.version.len] = 0;
    return found;
}

pub fn feedCallback(_: ?*anyopaque, data: [*c]const u8, len: usize, out: [*c]u8, capacity: usize) callconv(.c) c_int {
    if (data == null or out == null) return -1;
    const found = parseFeed(std.heap.page_allocator, data[0..len], version, out[0..capacity]) catch return -1;
    return if (found) 1 else 0;
}

fn writeJsonString(w: *std.Io.Writer, value: []const u8) !void {
    try w.writeAll("\"");
    for (value) |ch| {
        switch (ch) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => if (ch < 0x20) try w.print("\\u{x:0>4}", .{ch}) else try w.writeByte(ch),
        }
    }
    try w.writeAll("\"");
}

pub fn writeStatusFrom(output: []u8, status: UpdateStatus, busy: bool) ![]const u8 {
    var writer = std.Io.Writer.fixed(output);
    try writer.writeAll("{\"mode\":");
    try writeJsonString(&writer, status.mode.jsonName());
    try writer.writeAll(",\"state\":");
    try writeJsonString(&writer, status.state.jsonName());
    try writer.writeAll(",\"current_version\":");
    try writeJsonString(&writer, version);
    try writer.writeAll(",\"latest_version\":");
    try writeJsonString(&writer, status.latest_version);
    try writer.writeAll(",\"error\":");
    try writeJsonString(&writer, if (std.unicode.utf8ValidateSlice(status.message)) status.message else "The update failed. Try again.");
    try writer.writeAll(",\"release_notes\":");
    try writeJsonString(&writer, if (std.unicode.utf8ValidateSlice(status.release_notes)) status.release_notes else "");
    try writer.print(",\"can_install\":{s},\"can_cancel\":{s},\"install_when_idle\":{s},\"downloaded_bytes\":{d},\"total_bytes\":{d}", .{
        boolText(status.can_install), boolText(status.can_cancel), boolText(status.install_when_idle), status.downloaded_bytes, status.total_bytes,
    });
    try writer.print(",\"automatic_checks\":{s},\"automatic_downloads\":{s},\"can_check\":{s},\"can_resume\":{s},\"busy\":{s}}}", .{
        boolText(status.automatic_checks), boolText(status.automatic_downloads), boolText(status.can_check), boolText(status.can_resume), boolText(busy),
    });
    return writer.buffered();
}

pub fn writeStatus(output: []u8, busy: bool) ![]const u8 {
    return writeStatusFrom(output, .{}, busy);
}

fn boolText(v: bool) []const u8 {
    return if (v) "true" else "false";
}

// --- tests -----------------------------------------------------------------

test "notification feed rejects invalid versions, schemas, and unexpected payloads" {
    var out: [64]u8 = undefined;
    try std.testing.expect(try parseFeed(std.testing.allocator, "{\"schema_version\":1,\"version\":\"0.7.0\"}", "0.6.0", &out));
    try std.testing.expectEqualStrings("0.7.0", std.mem.sliceTo(&out, 0));
    try std.testing.expect(!try parseFeed(std.testing.allocator, "{\"schema_version\":1,\"version\":\"0.5.0\"}", "0.6.0", &out));
    try std.testing.expectEqual(std.math.Order.eq, try compareVersions(version, version));
    for ([_][]const u8{ "1.0.0-beta", "01.0.0", "1.0", "1.0.0.1", "1.0.<script>", "4294967296.0.0" }) |bad| {
        try std.testing.expectError(error.InvalidVersion, parseVersion(bad));
    }
    try std.testing.expectError(error.InvalidFeed, parseFeed(std.testing.allocator, "{\"schema_version\":2,\"version\":\"1.0.0\"}", "0.6.0", &out));
    try std.testing.expectError(error.UnknownField, parseFeed(std.testing.allocator, "{\"schema_version\":1,\"version\":\"1.0.0\",\"url\":\"file:///tmp/run\"}", "0.6.0", &out));
}

test "writeStatus serializes native update status json" {
    var buf: [512]u8 = undefined;
    const json_str = try writeStatusFrom(&buf, .{
        .mode = .manual,
        .state = .available,
        .latest_version = "0.2.0",
        .can_check = true,
    }, false);
    try std.testing.expect(std.mem.indexOf(u8, json_str, "\"current_version\":\"" ++ version ++ "\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_str, "\"latest_version\":\"0.2.0\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_str, "\"state\":\"available\"") != null);
}
