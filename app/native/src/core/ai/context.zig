//! Reviewed server-context assembly, caching, and probe helpers.
//!
//! Decoupled from WebView `sessions.zig`: `app/native/` populates an explicit
//! `ServerContextSnapshot` (hostname, OS release, monitor summary, log excerpt,
//! and attached Exa web excerpts) from its `Session`.

const std = @import("std");
const shellquote = @import("../shellquote.zig");
const monitor = @import("../monitor.zig");
const types = @import("types.zig");
const events = @import("events.zig");

pub const cache_ttl_ms: i64 = 5_000;
pub const max_operations: usize = 32;
pub const max_snapshots: usize = 16;
pub const max_active_logs: usize = 10;

pub const State = enum {
    queued,
    running,
    cancel_requested,
    ready,
    failed,
    canceled,

    pub fn terminal(self: State) bool {
        return self == .ready or self == .failed or self == .canceled;
    }
};

pub const WebExcerptKind = enum {
    search_highlight,
    fetched_page,

    pub fn jsonName(self: WebExcerptKind) []const u8 {
        return switch (self) {
            .search_highlight => "search_highlight",
            .fetched_page => "fetched_page",
        };
    }
};

/// Lightweight borrowed reference to one reviewed external web/docs excerpt.
pub const WebExcerptRef = struct {
    url: []const u8,
    title: []const u8 = "",
    published_date: ?[]const u8 = null,
    source_kind: WebExcerptKind = .search_highlight,
    freshness: ?[]const u8 = null,
    excerpt: []const u8,
};

/// Explicit, UI-agnostic snapshot populated by `app/native/` from a `Session`.
pub const ServerContextSnapshot = struct {
    server_id: []const u8,
    hostname: []const u8 = "",
    os_release: []const u8 = "",
    monitor_summary: []const u8 = "",
    log_source: ?[]const u8 = null,
    log_excerpt: []const u8 = "",
    web_excerpts: []const WebExcerptRef = &.{},
    web_notices: []const []const u8 = &.{},
    partial: bool = false,
};

pub const SerializedContext = struct {
    context_json: []u8,
    context_hash: []u8,
    web_bytes: usize,
    web_truncated: bool,

    pub fn deinit(self: *SerializedContext, allocator: std.mem.Allocator) void {
        allocator.free(self.context_json);
        allocator.free(self.context_hash);
    }
};

/// Serializes `ServerContextSnapshot` into bounded, sanitized JSON for
/// provider turns. Enforces `max_log_tail_bytes` on log excerpts and
/// `max_exa_attached_bytes` (`16 KiB`) across all attached web excerpts.
pub fn serializeContextSnapshot(allocator: std.mem.Allocator, snapshot: ServerContextSnapshot) !SerializedContext {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const writer = &out.writer;

    try writer.writeAll("{\"server_id\":");
    try writeSanitizedJsonString(writer, snapshot.server_id, 128);
    try writer.writeAll(",\"hostname\":");
    try writeSanitizedJsonString(writer, snapshot.hostname, 256);
    try writer.writeAll(",\"os_release\":");
    try writeSanitizedJsonString(writer, snapshot.os_release, 256);
    try writer.writeAll(",\"monitor_summary\":");
    try writeSanitizedJsonString(writer, snapshot.monitor_summary, 4096);
    try writer.writeAll(",\"partial\":");
    try writer.writeAll(if (snapshot.partial) "true" else "false");

    if (snapshot.log_source) |log_source| {
        try writer.writeAll(",\"log\":{\"source\":");
        try writeSanitizedJsonString(writer, log_source, 512);
        try writer.writeAll(",\"excerpt\":");
        try writeSanitizedJsonString(writer, snapshot.log_excerpt, types.max_log_tail_bytes);
        try writer.writeAll("}");
    } else {
        try writer.writeAll(",\"log\":null");
    }

    var web_bytes: usize = 0;
    var web_truncated = false;
    try writer.writeAll(",\"web_sources\":[");
    const max_sources = @min(snapshot.web_excerpts.len, types.max_exa_attached_sources);
    if (snapshot.web_excerpts.len > types.max_exa_attached_sources) web_truncated = true;
    var emitted: usize = 0;
    for (snapshot.web_excerpts[0..max_sources]) |item| {
        const remaining = types.max_exa_attached_bytes -| web_bytes;
        if (remaining < 128) {
            web_truncated = true;
            break;
        }
        var entry_buf: std.Io.Writer.Allocating = .init(allocator);
        defer entry_buf.deinit();
        const ew = &entry_buf.writer;
        try ew.writeAll("{\"url\":");
        try writeSanitizedJsonString(ew, item.url, types.max_exa_url_bytes);
        try ew.writeAll(",\"title\":");
        try writeSanitizedJsonString(ew, item.title, 256);
        if (item.published_date) |date| {
            try ew.writeAll(",\"published_date\":");
            try writeSanitizedJsonString(ew, date, 64);
        } else {
            try ew.writeAll(",\"published_date\":null");
        }
        try ew.writeAll(",\"source_kind\":");
        try writeSanitizedJsonString(ew, item.source_kind.jsonName(), 32);
        if (item.freshness) |fresh| {
            try ew.writeAll(",\"freshness\":");
            try writeSanitizedJsonString(ew, fresh, 32);
        } else {
            try ew.writeAll(",\"freshness\":null");
        }
        try ew.writeAll(",\"untrusted\":true,\"excerpt\":");
        const overhead = entry_buf.writer.buffered().len + 4;
        const excerpt_budget = remaining -| overhead;
        if (item.excerpt.len > excerpt_budget) web_truncated = true;
        try writeSanitizedJsonString(ew, item.excerpt, excerpt_budget);
        try ew.writeAll("}");

        const entry_slice = entry_buf.writer.buffered();
        if (web_bytes + entry_slice.len > types.max_exa_attached_bytes) {
            web_truncated = true;
            break;
        }
        if (emitted > 0) try writer.writeByte(',');
        try writer.writeAll(entry_slice);
        web_bytes += entry_slice.len;
        emitted += 1;
    }
    try writer.writeAll("]");

    if (snapshot.web_notices.len > 0) {
        try writer.writeAll(",\"web_notices\":[");
        for (snapshot.web_notices, 0..) |notice, idx| {
            if (idx > 0) try writer.writeByte(',');
            try writeSanitizedJsonString(writer, notice, 512);
        }
        try writer.writeAll("]");
    }
    try writer.writeAll("}");

    const context_json = try out.toOwnedSlice();
    errdefer allocator.free(context_json);
    const context_hash = try hashContextJson(allocator, context_json);
    return .{
        .context_json = context_json,
        .context_hash = context_hash,
        .web_bytes = web_bytes,
        .web_truncated = web_truncated,
    };
}

pub fn hashContextJson(allocator: std.mem.Allocator, context_json: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(context_json, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return allocator.dupe(u8, &hex);
}

pub const Snapshot = struct {
    server_id: []const u8,
    context_json: []const u8,
    partial: bool,
    updated_at_ms: i64,

    pub fn deinit(self: *Snapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.server_id);
        allocator.free(self.context_json);
    }
};

pub const GetResult = struct {
    snapshot: Snapshot,
    stale: bool,
};

pub const ContextOutcome = struct {
    mutex: std.atomic.Mutex = .unlocked,
    done: bool = false,
    canceled: bool = false,
    disconnected: bool = false,
    abandoned: bool = false,
    message_buf: [256]u8 = [_]u8{0} ** 256,
    message_len: usize = 0,

    pub fn complete(self: *ContextOutcome, text: []const u8, canceled: bool, disconnected: bool) void {
        lockSpin(&self.mutex);
        defer self.mutex.unlock();
        const copy_len = @min(text.len, self.message_buf.len);
        @memcpy(self.message_buf[0..copy_len], text[0..copy_len]);
        self.message_len = copy_len;
        self.canceled = canceled;
        self.disconnected = disconnected;
        self.done = true;
    }

    pub fn abandon(self: *ContextOutcome) bool {
        lockSpin(&self.mutex);
        defer self.mutex.unlock();
        self.abandoned = true;
        return self.done;
    }

    pub fn message(self: *const ContextOutcome) []const u8 {
        return self.message_buf[0..self.message_len];
    }
};

pub const Operation = struct {
    allocator: std.mem.Allocator,
    id: []const u8,
    server_id: []const u8,
    state: State,
    created_at_ms: i64,
    outcome: ?*ContextOutcome = null,
    stream: events.Stream,

    fn deinit(self: *Operation) void {
        if (self.outcome) |outcome| {
            if (outcome.abandon()) self.allocator.destroy(outcome);
        }
        self.stream.deinit();
        self.allocator.free(self.id);
        self.allocator.free(self.server_id);
        self.allocator.destroy(self);
    }
};

pub const Admission = struct {
    operation: *Operation,
    admitted: bool,
    state: State,
};

pub const Error = error{
    InvalidOperationId,
    InvalidServerId,
    OperationConflict,
    Busy,
    LimitExceeded,
    NotFound,
    OutOfMemory,
};

pub const Registry = struct {
    allocator: std.mem.Allocator,
    mutex: std.atomic.Mutex = .unlocked,
    operations: std.ArrayList(*Operation) = .empty,
    snapshots: std.ArrayList(Snapshot) = .empty,

    pub fn deinit(self: *Registry) void {
        lockSpin(&self.mutex);
        for (self.operations.items) |operation| operation.deinit();
        self.operations.deinit(self.allocator);
        for (self.snapshots.items) |*snapshot| snapshot.deinit(self.allocator);
        self.snapshots.deinit(self.allocator);
        self.mutex.unlock();
    }

    pub fn admit(self: *Registry, operation_id: []const u8, server_id: []const u8, outcome: ?*ContextOutcome, now_ms: i64) Error!Admission {
        if (!types.validOperationId(operation_id)) return error.InvalidOperationId;
        if (server_id.len == 0 or server_id.len > 128) return error.InvalidServerId;
        lockSpin(&self.mutex);
        defer self.mutex.unlock();
        for (self.operations.items) |operation| {
            if (std.mem.eql(u8, operation.id, operation_id)) {
                if (!std.mem.eql(u8, operation.server_id, server_id)) return error.OperationConflict;
                return .{ .operation = operation, .admitted = false, .state = operation.state };
            }
            if (!operation.state.terminal() and std.mem.eql(u8, operation.server_id, server_id)) return error.Busy;
        }
        try self.makeRoomLocked();
        const operation = self.allocator.create(Operation) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(operation);
        const id = self.allocator.dupe(u8, operation_id) catch return error.OutOfMemory;
        errdefer self.allocator.free(id);
        const server = self.allocator.dupe(u8, server_id) catch return error.OutOfMemory;
        errdefer self.allocator.free(server);
        var stream = events.Stream.init(self.allocator, operation_id) catch return error.OutOfMemory;
        errdefer stream.deinit();
        var payload_buf: [96]u8 = undefined;
        const payload = std.fmt.bufPrint(&payload_buf, "{{\"state\":\"running\",\"started_at_ms\":{d}}}", .{now_ms}) catch return error.OutOfMemory;
        stream.append("context.refresh_started", payload) catch return error.OutOfMemory;
        operation.* = .{
            .allocator = self.allocator,
            .id = id,
            .server_id = server,
            .state = .running,
            .created_at_ms = now_ms,
            .outcome = outcome,
            .stream = stream,
        };
        self.operations.append(self.allocator, operation) catch return error.OutOfMemory;
        return .{ .operation = operation, .admitted = true, .state = operation.state };
    }

    fn makeRoomLocked(self: *Registry) Error!void {
        if (self.operations.items.len < max_operations) return;
        for (self.operations.items, 0..) |operation, index| {
            if (!operation.state.terminal()) continue;
            _ = self.operations.orderedRemove(index);
            operation.deinit();
            return;
        }
        return error.LimitExceeded;
    }

    pub fn putSnapshot(self: *Registry, server_id: []const u8, context_json: []const u8, partial: bool, now_ms: i64) Error!void {
        if (server_id.len == 0 or server_id.len > 128) return error.InvalidServerId;
        lockSpin(&self.mutex);
        defer self.mutex.unlock();
        try self.putSnapshotLocked(server_id, context_json, partial, now_ms);
    }

    pub fn putServerSnapshot(self: *Registry, snapshot: ServerContextSnapshot, now_ms: i64) Error!SerializedContext {
        if (snapshot.server_id.len == 0 or snapshot.server_id.len > 128) return error.InvalidServerId;
        var serialized = serializeContextSnapshot(self.allocator, snapshot) catch return error.OutOfMemory;
        errdefer serialized.deinit(self.allocator);
        try self.putSnapshot(snapshot.server_id, serialized.context_json, snapshot.partial, now_ms);
        return serialized;
    }

    pub fn invalidate(self: *Registry, server_id: []const u8) void {
        lockSpin(&self.mutex);
        defer self.mutex.unlock();
        for (self.snapshots.items, 0..) |*current, index| {
            if (!std.mem.eql(u8, current.server_id, server_id)) continue;
            var removed = self.snapshots.orderedRemove(index);
            removed.deinit(self.allocator);
            return;
        }
    }

    fn putSnapshotLocked(self: *Registry, server_id: []const u8, context_json: []const u8, partial: bool, now_ms: i64) Error!void {
        const server_copy = self.allocator.dupe(u8, server_id) catch return error.OutOfMemory;
        errdefer self.allocator.free(server_copy);
        const json_copy = self.allocator.dupe(u8, context_json) catch return error.OutOfMemory;
        errdefer self.allocator.free(json_copy);
        const snapshot = Snapshot{ .server_id = server_copy, .context_json = json_copy, .partial = partial, .updated_at_ms = now_ms };
        for (self.snapshots.items, 0..) |*current, index| {
            if (!std.mem.eql(u8, current.server_id, server_id)) continue;
            var old = self.snapshots.items[index];
            self.snapshots.items[index] = snapshot;
            old.deinit(self.allocator);
            return;
        }
        if (self.snapshots.items.len >= max_snapshots) {
            var oldest: usize = 0;
            for (self.snapshots.items, 0..) |current, index| if (current.updated_at_ms < self.snapshots.items[oldest].updated_at_ms) {
                oldest = index;
            };
            var removed = self.snapshots.orderedRemove(oldest);
            removed.deinit(self.allocator);
        }
        self.snapshots.append(self.allocator, snapshot) catch return error.OutOfMemory;
    }

    pub fn get(self: *Registry, server_id: []const u8, now_ms: i64) Error!?GetResult {
        lockSpin(&self.mutex);
        defer self.mutex.unlock();
        for (self.snapshots.items) |snapshot| {
            if (!std.mem.eql(u8, snapshot.server_id, server_id)) continue;
            const server_copy = self.allocator.dupe(u8, snapshot.server_id) catch return error.OutOfMemory;
            errdefer self.allocator.free(server_copy);
            const json_copy = self.allocator.dupe(u8, snapshot.context_json) catch return error.OutOfMemory;
            return .{
                .snapshot = .{ .server_id = server_copy, .context_json = json_copy, .partial = snapshot.partial, .updated_at_ms = snapshot.updated_at_ms },
                .stale = now_ms - snapshot.updated_at_ms >= cache_ttl_ms,
            };
        }
        return null;
    }

    pub fn poll(self: *Registry, operation_id: []const u8, cursor: u64, rewind: bool) Error!struct { poll: events.Poll, state: State } {
        lockSpin(&self.mutex);
        defer self.mutex.unlock();
        const operation = self.findLocked(operation_id) orelse return error.NotFound;
        const poll_result = operation.stream.poll(self.allocator, cursor, rewind) catch return error.OutOfMemory;
        return .{ .poll = poll_result, .state = operation.state };
    }

    fn findLocked(self: *Registry, operation_id: []const u8) ?*Operation {
        for (self.operations.items) |operation| if (std.mem.eql(u8, operation.id, operation_id)) return operation;
        return null;
    }
};

// --- Server probe helpers (ported from src/ai.zig) -------------------------

pub const LogProbe = struct {
    path: []const u8,
    last_write: u64,
};

pub const ProbeParse = struct {
    os: []const u8 = "",
    hostname: []const u8 = "",
    logs: []const LogProbe = &.{},
};

pub const LogInfo = struct {
    path: []const u8,
    last_write: u64,

    pub fn deinit(self: *LogInfo, allocator: std.mem.Allocator) void {
        if (self.path.len > 0) allocator.free(self.path);
    }
};

pub fn buildProbeCommand(allocator: std.mem.Allocator, log_paths: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "printf '%%BEGIN_OS%%\\n'; (grep -m1 '^PRETTY_NAME=' /etc/os-release 2>/dev/null || uname -sr); printf '%%BEGIN_HOSTNAME%%\\n'; cat /proc/sys/kernel/hostname 2>/dev/null; printf '%%BEGIN_LOGS%%\\n'; for p in ");
    for (log_paths) |path| {
        const q = try shellquote.quote(allocator, path);
        defer allocator.free(q);
        try out.append(allocator, ' ');
        try out.appendSlice(allocator, q);
    }
    try out.appendSlice(allocator, "; do stat -c '%Y %n' \"$p\" 2>/dev/null; done; true; ");
    try out.appendSlice(allocator, monitor.probe_command);
    return out.toOwnedSlice(allocator);
}

fn cleanOsLine(line: []const u8) []const u8 {
    var s = std.mem.trim(u8, line, " \t\r");
    if (std.mem.startsWith(u8, s, "PRETTY_NAME=")) s = s["PRETTY_NAME=".len..];
    s = std.mem.trim(u8, s, "\"");
    return std.mem.trim(u8, s, " \t\r");
}

pub fn parseProbeOutput(allocator: std.mem.Allocator, text: []const u8) !ProbeParse {
    var logs: std.ArrayList(LogProbe) = .empty;
    errdefer logs.deinit(allocator);
    var result = ProbeParse{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    var section: enum { none, os, hostname, logs } = .none;
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.eql(u8, trimmed, "%BEGIN_OS%")) {
            section = .os;
            continue;
        }
        if (std.mem.eql(u8, trimmed, "%BEGIN_HOSTNAME%")) {
            section = .hostname;
            continue;
        }
        if (std.mem.eql(u8, trimmed, "%BEGIN_LOGS%")) {
            section = .logs;
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "%BEGIN_") and std.mem.endsWith(u8, trimmed, "%")) {
            section = .none;
            continue;
        }
        if (trimmed.len == 0) continue;
        switch (section) {
            .none => {},
            .os => if (result.os.len == 0) {
                result.os = cleanOsLine(trimmed);
            },
            .hostname => if (result.hostname.len == 0) {
                result.hostname = trimmed;
            },
            .logs => {
                const sp = std.mem.indexOfScalar(u8, trimmed, ' ') orelse continue;
                const epoch = std.fmt.parseInt(u64, trimmed[0..sp], 10) catch continue;
                try logs.append(allocator, .{ .path = std.mem.trim(u8, trimmed[sp + 1 ..], " \t"), .last_write = epoch });
            },
        }
    }
    result.logs = try logs.toOwnedSlice(allocator);
    return result;
}

fn lessByWriteDesc(_: void, a: LogInfo, b: LogInfo) bool {
    return a.last_write > b.last_write;
}

pub fn buildActiveLogs(
    allocator: std.mem.Allocator,
    parsed: []const LogProbe,
    configured: []const []const u8,
    cap: usize,
) ![]LogInfo {
    var out: std.ArrayList(LogInfo) = .empty;
    errdefer {
        for (out.items) |*l| l.deinit(allocator);
        out.deinit(allocator);
    }
    for (parsed) |lp| {
        for (configured) |c| {
            if (std.mem.eql(u8, lp.path, c)) {
                try out.append(allocator, .{ .path = try allocator.dupe(u8, lp.path), .last_write = lp.last_write });
                break;
            }
        }
    }
    std.mem.sort(LogInfo, out.items, {}, lessByWriteDesc);
    if (out.items.len > cap) {
        for (out.items[cap..]) |*l| l.deinit(allocator);
        out.items.len = cap;
    }
    return out.toOwnedSlice(allocator);
}

fn writeSanitizedJsonString(writer: *std.Io.Writer, value: []const u8, max_bytes: usize) !void {
    try writer.writeByte('"');
    const limit = truncateUtf8Boundary(value, max_bytes);
    for (value[0..limit]) |ch| switch (ch) {
        0 => {}, // strip NUL bytes
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        else => if (ch < 0x20 or ch == 0x7f) {
            // strip unsafe control characters
        } else {
            try writer.writeByte(ch);
        },
    };
    try writer.writeByte('"');
}

fn truncateUtf8Boundary(value: []const u8, max_bytes: usize) usize {
    if (value.len <= max_bytes) return value.len;
    var end = max_bytes;
    while (end > 0 and (value[end] & 0b1100_0000) == 0b1000_0000) : (end -= 1) {}
    return end;
}

fn lockSpin(mutex: *std.atomic.Mutex) void {
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
}

test "context cache stores snapshots and labels stale snapshots" {
    const allocator = std.testing.allocator;
    var registry = Registry{ .allocator = allocator };
    defer registry.deinit();
    try std.testing.expect((try registry.get("s1", 0)) == null);

    var serialized = try registry.putServerSnapshot(.{
        .server_id = "s1",
        .hostname = "web-01",
        .os_release = "Ubuntu 24.04 LTS",
        .monitor_summary = "CPU 12% RAM 40%",
    }, 100);
    defer serialized.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 64), serialized.context_hash.len);

    var fresh = (try registry.get("s1", 101)).?;
    defer fresh.snapshot.deinit(allocator);
    try std.testing.expect(!fresh.stale);
    try std.testing.expect(std.mem.indexOf(u8, fresh.snapshot.context_json, "Ubuntu 24.04 LTS") != null);

    var stale = (try registry.get("s1", 5_100)).?;
    defer stale.snapshot.deinit(allocator);
    try std.testing.expect(stale.stale);
}

test "serializeContextSnapshot caps attached web excerpts at 16 KiB and strips NUL" {
    const allocator = std.testing.allocator;
    const huge = try allocator.alloc(u8, 20 * 1024);
    defer allocator.free(huge);
    @memset(huge, 'A');
    huge[10] = 0; // NUL byte must be stripped

    const excerpts = [_]WebExcerptRef{
        .{
            .url = "https://nginx.org/en/docs/http/ngx_http_v2_module.html",
            .title = "Nginx HTTP/2 docs",
            .published_date = "2025-01-01",
            .source_kind = .search_highlight,
            .excerpt = huge,
        },
    };
    var serialized = try serializeContextSnapshot(allocator, .{
        .server_id = "s1",
        .hostname = "web-01",
        .web_excerpts = &excerpts,
        .web_notices = &.{"RESTRICTIONS_RELAXED"},
    });
    defer serialized.deinit(allocator);

    try std.testing.expect(serialized.web_truncated);
    try std.testing.expect(serialized.web_bytes <= types.max_exa_attached_bytes);
    try std.testing.expect(std.mem.indexOfScalar(u8, serialized.context_json, 0) == null);
    try std.testing.expect(std.mem.indexOf(u8, serialized.context_json, "\"untrusted\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, serialized.context_json, "RESTRICTIONS_RELAXED") != null);
}
