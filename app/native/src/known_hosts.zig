const std = @import("std");
const builtin = @import("builtin");

pub const Entry = struct {
    host: []const u8,
    port: u16,
    algorithm: []const u8,
    fingerprint: []const u8,
};

pub const Check = struct {
    found: bool = false,
    changed: bool = false,
    old_fingerprint: [64]u8 = undefined,
    old_len: usize = 0,
};

pub const Error = error{CorruptKnownHosts};

fn matches(entry: Entry, host: []const u8, port: u16) bool {
    return entry.port == port and std.ascii.eqlIgnoreCase(entry.host, host);
}

fn load(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !?std.json.Parsed([]Entry) {
    const content = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(content);
    return std.json.parseFromSlice([]Entry, allocator, content, .{ .allocate = .alloc_always }) catch return error.CorruptKnownHosts;
}

pub fn check(io: std.Io, allocator: std.mem.Allocator, path: []const u8, host: []const u8, port: u16, fingerprint: []const u8) !Check {
    var parsed = (try load(io, allocator, path)) orelse return .{};
    defer parsed.deinit();

    for (parsed.value) |entry| {
        if (!matches(entry, host, port)) continue;
        var result: Check = .{ .found = true };
        if (!std.mem.eql(u8, entry.fingerprint, fingerprint)) {
            result.changed = true;
            const count = @min(entry.fingerprint.len, result.old_fingerprint.len);
            @memcpy(result.old_fingerprint[0..count], entry.fingerprint[0..count]);
            result.old_len = count;
        }
        return result;
    }
    return .{};
}

pub fn save(io: std.Io, allocator: std.mem.Allocator, path: []const u8, host: []const u8, port: u16, algorithm: []const u8, fingerprint: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(io, dir);

    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(allocator);

    var parsed_opt = try load(io, allocator, path);
    defer if (parsed_opt) |*parsed| parsed.deinit();

    var replaced = false;
    if (parsed_opt) |*parsed| {
        for (parsed.value) |entry| {
            if (matches(entry, host, port)) {
                try entries.append(allocator, .{ .host = host, .port = port, .algorithm = algorithm, .fingerprint = fingerprint });
                replaced = true;
            } else {
                try entries.append(allocator, entry);
            }
        }
    }
    if (!replaced) {
        try entries.append(allocator, .{ .host = host, .port = port, .algorithm = algorithm, .fingerprint = fingerprint });
    }

    var buffer: [256 * 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    std.json.Stringify.value(entries.items, .{ .whitespace = .indent_2 }, &writer) catch return error.SerializeFailed;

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

fn testPath(io: std.Io, buffer: []u8) ![]const u8 {
    const tmp = if (std.c.getenv("TMPDIR")) |value| std.mem.span(value) else "/tmp";
    const random: u64 = @intCast(std.Io.Timestamp.now(io, .real).nanoseconds);
    const dir = try std.fmt.bufPrint(buffer, "{s}/known-hosts-{x}", .{ tmp, random });
    try std.Io.Dir.cwd().createDirPath(io, dir);
    return dir;
}

test "known hosts store checks, updates, and detects changes" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const allocator = std.testing.allocator;
    var dir_buffer: [1024]u8 = undefined;
    const dir = try testPath(io, &dir_buffer);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var path_buffer: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/known_hosts.json", .{dir});

    const first = "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    const second = "SHA256:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB";

    try std.testing.expect(!(try check(io, allocator, path, "example.com", 22, first)).found);
    try save(io, allocator, path, "example.com", 22, "Ed25519", first);

    const matching = try check(io, allocator, path, "example.com", 22, first);
    try std.testing.expect(matching.found);
    try std.testing.expect(!matching.changed);

    const changed = try check(io, allocator, path, "EXAMPLE.COM", 22, second);
    try std.testing.expect(changed.found);
    try std.testing.expect(changed.changed);
    try std.testing.expectEqualStrings(first, changed.old_fingerprint[0..changed.old_len]);

    try save(io, allocator, path, "example.com", 22, "Ed25519", second);
    const updated = try check(io, allocator, path, "example.com", 22, second);
    try std.testing.expect(updated.found);
    try std.testing.expect(!updated.changed);

    try save(io, allocator, path, "other.example", 2222, "RSA", first);
    const other = try check(io, allocator, path, "other.example", 2222, first);
    try std.testing.expect(other.found);
    try std.testing.expect(!other.changed);
}
