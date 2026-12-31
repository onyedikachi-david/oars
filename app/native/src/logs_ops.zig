//! Logs, Command History, and Audit operations for Oars Native.
//!
//! Bridges `core.logs`, `core.history`, `core.shellquote`, and `core.ssh`
//! following the same self-contained request/response + pure-helper pattern
//! as `sftp_ops.zig`:
//!   - Remote log discovery (`discoverSourcesCommand`, `readabilityProbeCommand`,
//!     `parseSources`, `filterSources`)
//!   - Remote log reading, fixed-string search, follow command construction,
//!     and line parsing/level classification/filtering (`readSourceCommand`,
//!     `searchSourceCommand`, `followCommand`, `parseLines`, `filterLines`)
//!   - Identity-bound remote log truncation + SSH exec worker entry point
//!     (`execute`, `FollowStream`)
//!   - Local Command History & Audit journal wrapper (`HistoryJournal`) with
//!     write-time secret redaction, filtering, CSV/JSON export, and replay
//!     request construction.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("oars_core");
const logs = core.logs;
const history = core.history;
const shellquote = core.shellquote;
const ssh = core.ssh;
const json = history.json;
const csv = history.csv;

pub const default_read_lines: u32 = 200;
pub const default_follow_lines: u32 = 100;
pub const default_search_matches: u32 = 500;
pub const allowed_read_lines = [_]u32{ 200, 500, 1000, 5000 };

pub const max_source_rows: usize = logs.max_entries;
pub const max_scan_bytes: usize = logs.max_scan_bytes;
pub const max_read_bytes: usize = 160 * 1024;
pub const max_search_bytes: usize = 160 * 1024;
pub const max_log_lines: usize = 5_000;
pub const max_line_display_bytes: usize = 1024;
pub const max_scan_cmd_bytes: usize = 256 * 1024;
pub const max_probe_cmd_bytes: usize = 128 * 1024;

const scan_timeout_ms: i64 = 20_000;
const exec_timeout_ms: i64 = 15_000;

/// Marker-delimited scan command (GNU `find -printf` with busybox `-print0` +
/// `stat` fallback joined by `||`, `%%` escapes safe for both busybox and GNU
/// printf, and trailing NUL so empty trees parse as zero records).
pub const scan_command_prefix =
    "printf '%%BEGIN_DATE%%\\n'; date +%s; printf '%%BEGIN_SCAN%%\\n'; find ";
pub const scan_command_middle =
    " -maxdepth 3 -type f -printf '%p\\0%s\\0%T@\\0%m\\0' 2>/dev/null || find ";
pub const scan_command_suffix =
    " -maxdepth 3 -type f -print0 2>/dev/null | while IFS= read -r -d '' p; do " ++
    "printf '%s\\0' \"$p\"; (stat -c '%s %Y %a' \"$p\" 2>/dev/null || printf '0 0 0\\n') | " ++
    "tr ' \\n' '\\000\\000'; done; printf '\\0'";

// --- log source discovery --------------------------------------------------

pub const SourceGroup = enum {
    all,
    web,
    runtime,
    system,
    custom,

    pub fn label(self: SourceGroup) []const u8 {
        return switch (self) {
            .all => "All",
            .web => "Web",
            .runtime => "Runtime",
            .system => "System",
            .custom => "Custom",
        };
    }

    pub fn fromName(name: []const u8) SourceGroup {
        if (std.ascii.eqlIgnoreCase(name, "web")) return .web;
        if (std.ascii.eqlIgnoreCase(name, "runtime")) return .runtime;
        if (std.ascii.eqlIgnoreCase(name, "system")) return .system;
        if (std.ascii.eqlIgnoreCase(name, "custom")) return .custom;
        return .all;
    }

    fn sortRank(self: SourceGroup) u8 {
        return switch (self) {
            .web => 0,
            .runtime => 1,
            .system => 2,
            .custom => 3,
            .all => 4,
        };
    }
};

pub const SourceRow = struct {
    path: []u8,
    name: []u8,
    /// Static group label from `core.logs.groupFor`: web | runtime | system | custom.
    group: []const u8,
    group_kind: SourceGroup,
    size: u64 = 0,
    size_buf: [24]u8 = @splat(0),
    size_len: usize = 0,
    mtime_epoch: u64 = 0,
    age_sec: u64 = 0,
    age_buf: [24]u8 = @splat(0),
    age_len: usize = 0,
    mode: u32 = 0,
    readable: bool = false,

    pub fn sizeText(self: *const SourceRow) []const u8 {
        return self.size_buf[0..self.size_len];
    }

    pub fn ageText(self: *const SourceRow) []const u8 {
        return self.age_buf[0..self.age_len];
    }

    pub fn deinit(self: *SourceRow, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.name);
    }
};

pub const SourceList = struct {
    rows: []SourceRow = &.{},
    partial: bool = false,
    /// Static reason string when `partial` is true.
    reason: []const u8 = "",

    pub fn deinit(self: *SourceList, allocator: std.mem.Allocator) void {
        for (self.rows) |*row| row.deinit(allocator);
        if (self.rows.len > 0) allocator.free(self.rows);
        self.* = .{};
    }
};

pub const CommandError = error{
    RelativePath,
    InvalidChar,
    TrailingSlash,
    InvalidLineCount,
    InvalidPattern,
    CommandTooLarge,
    OutOfMemory,
};

/// Builds the single-exec remote log discovery command covering `/var/log`
/// plus any validated user-added `extra_paths`. Caller frees the result.
pub fn discoverSourcesCommand(
    allocator: std.mem.Allocator,
    extra_paths: []const []const u8,
) CommandError![]u8 {
    var roots: std.ArrayList(u8) = .empty;
    defer roots.deinit(allocator);

    try roots.appendSlice(allocator, "'/var/log'");
    for (extra_paths) |path| {
        try logs.validatePath(path);
        const quoted = try shellquote.quote(allocator, path);
        defer allocator.free(quoted);
        const projected = scan_command_prefix.len + scan_command_middle.len + scan_command_suffix.len +
            (roots.items.len + 1 + quoted.len) * 2;
        if (projected > max_scan_cmd_bytes) return error.CommandTooLarge;
        try roots.append(allocator, ' ');
        try roots.appendSlice(allocator, quoted);
    }

    const total_len = scan_command_prefix.len + roots.items.len + scan_command_middle.len +
        roots.items.len + scan_command_suffix.len;
    if (total_len > max_scan_cmd_bytes) return error.CommandTooLarge;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, total_len);
    out.appendSliceAssumeCapacity(scan_command_prefix);
    out.appendSliceAssumeCapacity(roots.items);
    out.appendSliceAssumeCapacity(scan_command_middle);
    out.appendSliceAssumeCapacity(roots.items);
    out.appendSliceAssumeCapacity(scan_command_suffix);
    return out.toOwnedSlice(allocator);
}

/// Builds a batched `test -r` readability probe for up to `logs.max_probe_paths`
/// entries while staying within `max_probe_cmd_bytes`. Caller frees `command`.
pub const ProbeCommand = struct {
    command: []u8 = &.{},
    probed_count: usize = 0,

    pub fn deinit(self: *ProbeCommand, allocator: std.mem.Allocator) void {
        if (self.command.len > 0) allocator.free(self.command);
        self.* = .{};
    }
};

pub fn readabilityProbeCommand(
    allocator: std.mem.Allocator,
    entries: []const logs.ScanEntry,
) std.mem.Allocator.Error!ProbeCommand {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var probed: usize = 0;
    for (entries, 0..) |entry, idx| {
        if (idx >= logs.max_probe_paths) break;
        const quoted = try shellquote.quote(allocator, entry.path);
        defer allocator.free(quoted);
        const item_len = "test -r ".len + quoted.len + " && echo 1 || echo 0; ".len;
        if (out.items.len + item_len > max_probe_cmd_bytes) break;
        try out.appendSlice(allocator, "test -r ");
        try out.appendSlice(allocator, quoted);
        try out.appendSlice(allocator, " && echo 1 || echo 0; ");
        probed += 1;
    }

    return .{
        .command = try out.toOwnedSlice(allocator),
        .probed_count = probed,
    };
}

fn sourceRowLessThan(_: void, a: SourceRow, b: SourceRow) bool {
    const ra = a.group_kind.sortRank();
    const rb = b.group_kind.sortRank();
    if (ra != rb) return ra < rb;
    if (a.age_sec != b.age_sec) return a.age_sec < b.age_sec;
    return std.ascii.lessThanIgnoreCase(a.name, b.name);
}

/// Parses marker-delimited scan output (and optional readability probe output)
/// into bounded, formatted, deterministically sorted UI rows.
pub fn parseSources(
    allocator: std.mem.Allocator,
    scan_output: []const u8,
    readability_output: ?[]const u8,
    max_rows: usize,
) !SourceList {
    var scanned = try logs.parseScanOutput(allocator, scan_output);
    defer scanned.deinit(allocator);

    if (readability_output) |probe| {
        logs.applyReadability(scanned.entries, probe);
    }

    const cap = @min(if (max_rows == 0) max_source_rows else max_rows, max_source_rows);
    const keep = @min(scanned.entries.len, cap);

    var rows: std.ArrayList(SourceRow) = .empty;
    errdefer {
        for (rows.items) |*row| row.deinit(allocator);
        rows.deinit(allocator);
    }
    try rows.ensureTotalCapacity(allocator, scanned.entries.len);

    for (scanned.entries) |entry| {
        const path_copy = try allocator.dupe(u8, entry.path);
        errdefer allocator.free(path_copy);
        const name_copy = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(name_copy);

        var row = SourceRow{
            .path = path_copy,
            .name = name_copy,
            .group = entry.group,
            .group_kind = SourceGroup.fromName(entry.group),
            .size = entry.size,
            .mtime_epoch = entry.mtime_epoch,
            .age_sec = entry.age_sec,
            .mode = entry.mode,
            .readable = entry.readable,
        };
        const sz = formatSize(entry.size, &row.size_buf);
        row.size_len = sz.len;
        const age = formatAge(entry.age_sec, &row.age_buf);
        row.age_len = age.len;
        rows.appendAssumeCapacity(row);
    }

    std.mem.sort(SourceRow, rows.items, {}, sourceRowLessThan);

    var partial = scanned.partial;
    var reason = scanned.reason;
    if (rows.items.len > keep) {
        for (rows.items[keep..]) |*row| row.deinit(allocator);
        rows.shrinkRetainingCapacity(keep);
        partial = true;
        if (reason.len == 0) reason = "source list truncated to UI row cap";
    }

    return .{
        .rows = try rows.toOwnedSlice(allocator),
        .partial = partial,
        .reason = reason,
    };
}

/// Returns indices of `rows` matching `group` and case-insensitive substring
/// `query` (searched across name, path, and group). Caller frees the slice.
pub fn filterSources(
    allocator: std.mem.Allocator,
    rows: []const SourceRow,
    group: SourceGroup,
    query: []const u8,
) std.mem.Allocator.Error![]usize {
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    var matches: std.ArrayList(usize) = .empty;
    errdefer matches.deinit(allocator);

    for (rows, 0..) |row, idx| {
        if (group != .all and row.group_kind != group) continue;
        if (trimmed.len > 0) {
            if (!containsIgnoreCase(row.name, trimmed) and
                !containsIgnoreCase(row.path, trimmed) and
                !containsIgnoreCase(row.group, trimmed))
            {
                continue;
            }
        }
        try matches.append(allocator, idx);
    }
    return matches.toOwnedSlice(allocator);
}

// --- log reading, search, follow & line parsing ----------------------------

pub const LogLevel = enum {
    all,
    err,
    warn,
    info,
    debug,
    trace,
    plain,

    pub fn label(self: LogLevel) []const u8 {
        return switch (self) {
            .all => "All",
            .err => "Error",
            .warn => "Warn",
            .info => "Info",
            .debug => "Debug",
            .trace => "Trace",
            .plain => "Plain",
        };
    }

    /// Best-effort severity classifier for common syslog, nginx/apache,
    /// systemd, JSON, and structured runtime log lines.
    pub fn detect(line: []const u8) LogLevel {
        if (hasLevelToken(line, "FATAL") or
            hasLevelToken(line, "PANIC") or
            hasLevelToken(line, "CRIT") or
            hasLevelToken(line, "CRITICAL") or
            hasLevelToken(line, "EMERG") or
            hasLevelToken(line, "ALERT") or
            hasLevelToken(line, "ERROR") or
            hasLevelToken(line, "ERR"))
        {
            return .err;
        }
        if (hasLevelToken(line, "WARN") or hasLevelToken(line, "WARNING")) {
            return .warn;
        }
        if (hasLevelToken(line, "INFO") or hasLevelToken(line, "NOTICE")) {
            return .info;
        }
        if (hasLevelToken(line, "DEBUG") or hasLevelToken(line, "DBG")) {
            return .debug;
        }
        if (hasLevelToken(line, "TRACE")) {
            return .trace;
        }
        if (detectHttpStatusClass(line)) |status_level| return status_level;
        return .plain;
    }

    pub fn matchesFilter(self: LogLevel, filter: LogLevel) bool {
        if (filter == .all) return true;
        return self == filter;
    }
};

fn isTokenBoundary(ch: u8) bool {
    return !(std.ascii.isAlphanumeric(ch) or ch == '_');
}

fn hasLevelToken(line: []const u8, token: []const u8) bool {
    if (token.len == 0 or token.len > line.len) return false;
    var i: usize = 0;
    while (i + token.len <= line.len) : (i += 1) {
        if (!eqlIgnoreCase(line[i .. i + token.len], token)) continue;
        const left_ok = (i == 0) or isTokenBoundary(line[i - 1]);
        const right_ok = (i + token.len == line.len) or isTokenBoundary(line[i + token.len]);
        if (left_ok and right_ok) return true;
    }
    return false;
}

/// Detects HTTP access log status codes like `" 502 ` or `" 404 `.
fn detectHttpStatusClass(line: []const u8) ?LogLevel {
    var i: usize = 0;
    while (i + 5 < line.len) : (i += 1) {
        if (line[i] == '"' and line[i + 1] == ' ') {
            const d0 = line[i + 2];
            const d1 = line[i + 3];
            const d2 = line[i + 4];
            const after = line[i + 5];
            if (std.ascii.isDigit(d0) and std.ascii.isDigit(d1) and std.ascii.isDigit(d2) and
                (after == ' ' or after == '\t' or after == '\r'))
            {
                if (d0 == '5') return .err;
                if (d0 == '4') return .warn;
            }
        }
    }
    return null;
}

pub const LogLine = struct {
    number: u32,
    text: []u8,
    level: LogLevel,
    truncated: bool = false,

    pub fn deinit(self: *LogLine, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
    }
};

pub const ReadOutput = struct {
    path: []u8 = &.{},
    lines: []LogLine = &.{},
    binary: bool = false,
    limited: bool = false,

    pub fn deinit(self: *ReadOutput, allocator: std.mem.Allocator) void {
        if (self.path.len > 0) allocator.free(self.path);
        for (self.lines) |*line| line.deinit(allocator);
        if (self.lines.len > 0) allocator.free(self.lines);
        self.* = .{};
    }
};

pub const LineFilter = struct {
    level: LogLevel = .all,
    query: []const u8 = "",
    case_sensitive: bool = false,
};

pub fn isValidLineCount(lines: u32) bool {
    for (allowed_read_lines) |allowed| {
        if (lines == allowed) return true;
    }
    return false;
}

pub fn normalizeLineCount(lines: u32) u32 {
    if (lines <= 200) return 200;
    if (lines <= 500) return 500;
    if (lines <= 1000) return 1000;
    return 5000;
}

/// Builds `tail -n <lines> <quoted_path>` (spec 04 §5).
/// `lines` must be one of `{200, 500, 1000, 5000}`.
pub fn readSourceCommand(
    allocator: std.mem.Allocator,
    path: []const u8,
    lines: u32,
) CommandError![]u8 {
    try logs.validatePath(path);
    if (!isValidLineCount(lines)) return error.InvalidLineCount;
    const quoted = try shellquote.quote(allocator, path);
    defer allocator.free(quoted);
    return std.fmt.allocPrint(allocator, "tail -n {d} {s}", .{ lines, quoted });
}

/// Builds a bounded fixed-string remote search command:
/// `grep -F -n [-i] -m <cap> -- <quoted_pattern> <quoted_path> || true`
/// Uses `-F` and `--` so user text can never inject flags or regex DoS.
pub fn searchSourceCommand(
    allocator: std.mem.Allocator,
    path: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    max_matches: u32,
) CommandError![]u8 {
    try logs.validatePath(path);
    if (pattern.len == 0) return error.InvalidPattern;
    for (pattern) |ch| {
        if (ch < 0x20 or ch == 0x7f) return error.InvalidPattern;
    }
    const cap: u32 = if (max_matches == 0) default_search_matches else @min(max_matches, @as(u32, max_log_lines));
    const quoted_pattern = try shellquote.quote(allocator, pattern);
    defer allocator.free(quoted_pattern);
    const quoted_path = try shellquote.quote(allocator, path);
    defer allocator.free(quoted_path);
    const flags = if (case_insensitive) "-F -n -i" else "-F -n";
    return std.fmt.allocPrint(
        allocator,
        "grep {s} -m {d} -- {s} {s} || true",
        .{ flags, cap, quoted_pattern, quoted_path },
    );
}

/// Builds `tail -n <initial_lines> -F <quoted_path>` (name-follow with retry
/// so log rotation reopens the new file on both GNU and busybox).
pub fn followCommand(
    allocator: std.mem.Allocator,
    path: []const u8,
    initial_lines: u32,
) CommandError![]u8 {
    try logs.validatePath(path);
    const lines: u32 = if (initial_lines == 0)
        default_follow_lines
    else
        @min(initial_lines, @as(u32, max_log_lines));
    const quoted = try shellquote.quote(allocator, path);
    defer allocator.free(quoted);
    return std.fmt.allocPrint(allocator, "tail -n {d} -F {s}", .{ lines, quoted });
}

/// Safely truncates `slice` to at most `max_bytes` without splitting a UTF-8
/// scalar value.
fn utf8SafePrefix(slice: []const u8, max_bytes: usize) []const u8 {
    if (slice.len <= max_bytes) return slice;
    var end = max_bytes;
    while (end > 0 and (slice[end] & 0xC0) == 0x80) : (end -= 1) {}
    return slice[0..end];
}

/// Strips trailing `\r`, replaces unsafe control bytes with spaces, and caps
/// line length safely on a UTF-8 boundary.
fn sanitizeLine(
    allocator: std.mem.Allocator,
    raw_line: []const u8,
    max_bytes: usize,
) std.mem.Allocator.Error!struct { text: []u8, truncated: bool } {
    const trimmed = std.mem.trimEnd(u8, raw_line, "\r");
    const limit = if (max_bytes == 0) max_line_display_bytes else max_bytes;
    const truncated = trimmed.len > limit;
    const prefix = utf8SafePrefix(trimmed, limit);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, prefix.len + @as(usize, if (truncated) 3 else 0));
    for (prefix) |ch| {
        if (ch == '\t') {
            out.appendAssumeCapacity(' ');
        } else if (ch < 0x20 or ch == 0x7f) {
            out.appendAssumeCapacity(' ');
        } else {
            out.appendAssumeCapacity(ch);
        }
    }
    if (truncated) {
        out.appendSliceAssumeCapacity("...");
    }
    return .{
        .text = try out.toOwnedSlice(allocator),
        .truncated = truncated,
    };
}

/// Parses raw remote log output into bounded, level-classified, UTF-8-safe
/// `LogLine` rows. Binary output returns `binary: true` with empty `lines`.
pub fn parseLines(
    allocator: std.mem.Allocator,
    path: []const u8,
    raw: []const u8,
    was_limited: bool,
    max_lines: usize,
) std.mem.Allocator.Error!ReadOutput {
    const owned_path: []u8 = if (path.len > 0) try allocator.dupe(u8, path) else &.{};
    errdefer if (owned_path.len > 0) allocator.free(owned_path);

    if (logs.isBinaryContent(raw)) {
        return .{
            .path = owned_path,
            .lines = &.{},
            .binary = true,
            .limited = was_limited,
        };
    }

    const line_cap = @min(if (max_lines == 0) max_log_lines else max_lines, max_log_lines);
    var out: std.ArrayList(LogLine) = .empty;
    errdefer {
        for (out.items) |*l| l.deinit(allocator);
        out.deinit(allocator);
    }

    var limited = was_limited;
    var start: usize = 0;
    var line_num: u32 = 1;
    while (std.mem.indexOfScalarPos(u8, raw, start, '\n')) |nl| {
        if (out.items.len >= line_cap) {
            limited = true;
            break;
        }
        const raw_line = raw[start..nl];
        const clean = try sanitizeLine(allocator, raw_line, max_line_display_bytes);
        errdefer allocator.free(clean.text);
        try out.append(allocator, .{
            .number = line_num,
            .text = clean.text,
            .level = LogLevel.detect(clean.text),
            .truncated = clean.truncated,
        });
        line_num += 1;
        start = nl + 1;
    }

    if (start < raw.len) {
        if (out.items.len >= line_cap) {
            limited = true;
        } else {
            const raw_line = raw[start..];
            const clean = try sanitizeLine(allocator, raw_line, max_line_display_bytes);
            errdefer allocator.free(clean.text);
            try out.append(allocator, .{
                .number = line_num,
                .text = clean.text,
                .level = LogLevel.detect(clean.text),
                .truncated = clean.truncated,
            });
        }
    }

    return .{
        .path = owned_path,
        .lines = try out.toOwnedSlice(allocator),
        .binary = false,
        .limited = limited,
    };
}

/// Returns indices into `lines` matching `filter.level` and `filter.query`.
/// Caller frees the returned slice.
pub fn filterLines(
    allocator: std.mem.Allocator,
    lines: []const LogLine,
    filter: LineFilter,
) std.mem.Allocator.Error![]usize {
    const query = filter.query;
    var matches: std.ArrayList(usize) = .empty;
    errdefer matches.deinit(allocator);

    for (lines, 0..) |line, idx| {
        if (!line.level.matchesFilter(filter.level)) continue;
        if (query.len > 0) {
            const matched = if (filter.case_sensitive)
                std.mem.indexOf(u8, line.text, query) != null
            else
                containsIgnoreCase(line.text, query);
            if (!matched) continue;
        }
        try matches.append(allocator, idx);
    }
    return matches.toOwnedSlice(allocator);
}

// --- SSH worker request/response execution (matches sftp_ops.zig style) ----

pub const OpKind = enum {
    scan,
    read,
    search,
    clear,
};

pub const Request = struct {
    key: u64 = 0,
    kind: OpKind = .scan,
    path: []u8 = &.{},
    query: []u8 = &.{},
    lines: u32 = default_read_lines,
    case_insensitive: bool = true,
    max_matches: u32 = default_search_matches,
    extra_paths: [][]u8 = &.{},
    expected_size: u64 = 0,
    expected_mtime: u64 = 0,
    expected_mode: u32 = 0,

    pub fn deinit(self: *Request, allocator: std.mem.Allocator) void {
        if (self.path.len > 0) allocator.free(self.path);
        if (self.query.len > 0) allocator.free(self.query);
        for (self.extra_paths) |p| allocator.free(p);
        if (self.extra_paths.len > 0) allocator.free(self.extra_paths);
        self.* = .{};
    }
};

pub const Response = struct {
    key: u64 = 0,
    kind: OpKind = .scan,
    ok: bool = false,
    error_text: []u8 = &.{},
    sources: SourceList = .{},
    read_output: ReadOutput = .{},
    before_size: u64 = 0,
    after_size: u64 = 0,

    pub fn deinit(self: *Response, allocator: std.mem.Allocator) void {
        if (self.error_text.len > 0) allocator.free(self.error_text);
        self.sources.deinit(allocator);
        self.read_output.deinit(allocator);
        self.* = .{};
    }
};

const ExecOutcome = struct {
    output: []u8 = &.{},
    exit: i32 = -1,
    limited: bool = false,

    fn deinit(self: *ExecOutcome, allocator: std.mem.Allocator) void {
        if (self.output.len > 0) allocator.free(self.output);
        self.* = .{};
    }
};

fn deadlineFromNow(io: std.Io, timeout_ms: i64) i128 {
    return std.Io.Timestamp.now(io, .real).nanoseconds + timeout_ms * std.time.ns_per_ms;
}

fn retryWait(io: std.Io, stop: *const std.atomic.Value(bool), deadline: i128) bool {
    if (stop.load(.acquire)) return false;
    if (std.Io.Timestamp.now(io, .real).nanoseconds >= deadline) return false;
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
    return !stop.load(.acquire);
}

fn execCapture(
    allocator: std.mem.Allocator,
    io: std.Io,
    session: *ssh.Session,
    stop: *const std.atomic.Value(bool),
    command: []const u8,
    max_bytes: usize,
    timeout_ms: i64,
) !ExecOutcome {
    const channel = try session.openChannel(io);
    defer channel.close(io);
    try channel.exec(io, command);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var read_buf: [8192]u8 = undefined;
    var limited = false;
    const deadline = deadlineFromNow(io, timeout_ms);
    while (true) {
        if (stop.load(.acquire)) return error.Canceled;
        switch (channel.read(&read_buf)) {
            .data => |count| {
                const remaining = max_bytes - out.items.len;
                if (count > remaining) {
                    try out.appendSlice(allocator, read_buf[0..remaining]);
                    limited = true;
                    break;
                }
                try out.appendSlice(allocator, read_buf[0..count]);
            },
            .again => {
                if (!retryWait(io, stop, deadline)) {
                    return if (stop.load(.acquire)) error.Canceled else error.Timeout;
                }
            },
            .eof => break,
        }
    }

    return .{
        .output = try out.toOwnedSlice(allocator),
        .exit = channel.exitStatus(),
        .limited = limited,
    };
}

fn sftpFailMsg(allocator: std.mem.Allocator, session: *ssh.Session, prefix: []const u8) []u8 {
    var raw_buf: [256]u8 = undefined;
    const detail = session.lastErrorMessage(&raw_buf);
    if (detail.len > 0) {
        return std.fmt.allocPrint(allocator, "{s}: {s}", .{ prefix, detail }) catch (allocator.dupe(u8, prefix) catch &.{});
    }
    return allocator.dupe(u8, prefix) catch &.{};
}

fn matchesExpectedIdentity(
    attrs: ssh.c.LIBSSH2_SFTP_ATTRIBUTES,
    expected_size: u64,
    expected_mtime: u64,
    expected_mode: u32,
) bool {
    const actual_mode: u32 = @as(u32, @truncate(attrs.permissions)) & 0o7777;
    return attrs.filesize == expected_size and
        attrs.mtime == expected_mtime and
        actual_mode == (expected_mode & 0o7777);
}

fn executeClear(
    allocator: std.mem.Allocator,
    io: std.Io,
    session: *ssh.Session,
    stop: *const std.atomic.Value(bool),
    req: *const Request,
    resp: *Response,
) void {
    logs.validatePath(req.path) catch {
        resp.error_text = allocator.dupe(u8, "Invalid log path") catch &.{};
        return;
    };
    const sftp = session.sftpInit(io) catch {
        resp.error_text = allocator.dupe(u8, "SFTP subsystem unavailable") catch &.{};
        return;
    };
    const path_z = allocator.dupeZ(u8, req.path) catch {
        resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
        return;
    };
    defer allocator.free(path_z);

    const deadline = deadlineFromNow(io, exec_timeout_ms);

    var attrs: ssh.c.LIBSSH2_SFTP_ATTRIBUTES = undefined;
    while (true) {
        const rc = ssh.c.libssh2_sftp_stat_ex(sftp, path_z.ptr, @intCast(path_z.len), ssh.c.LIBSSH2_SFTP_LSTAT, &attrs);
        if (rc == 0) break;
        if (rc != ssh.c.LIBSSH2_ERROR_EAGAIN) {
            resp.error_text = sftpFailMsg(allocator, session, "Cannot inspect log file");
            return;
        }
        if (!retryWait(io, stop, deadline)) {
            resp.error_text = allocator.dupe(u8, "Timed out inspecting log file") catch &.{};
            return;
        }
    }

    const kind = attrs.permissions & ssh.c.LIBSSH2_SFTP_S_IFMT;
    if (kind == ssh.c.LIBSSH2_SFTP_S_IFLNK) {
        resp.error_text = allocator.dupe(u8, "Refusing to clear a symlink") catch &.{};
        return;
    }
    if (kind != ssh.c.LIBSSH2_SFTP_S_IFREG) {
        resp.error_text = allocator.dupe(u8, "Not a regular file") catch &.{};
        return;
    }
    if (!matchesExpectedIdentity(attrs, req.expected_size, req.expected_mtime, req.expected_mode)) {
        resp.error_text = allocator.dupe(u8, "File changed since preview; re-scan before clearing") catch &.{};
        return;
    }

    var handle: *ssh.c.LIBSSH2_SFTP_HANDLE = undefined;
    while (true) {
        if (ssh.c.libssh2_sftp_open_ex(
            sftp,
            path_z.ptr,
            @intCast(path_z.len),
            ssh.c.LIBSSH2_FXF_READ | ssh.c.LIBSSH2_FXF_WRITE,
            0,
            ssh.c.LIBSSH2_SFTP_OPENFILE,
        )) |h| {
            handle = h;
            break;
        }
        const rc = ssh.c.libssh2_session_last_errno(session.raw);
        if (rc != ssh.c.LIBSSH2_ERROR_EAGAIN) {
            resp.error_text = sftpFailMsg(allocator, session, "Cannot open log file");
            return;
        }
        if (!retryWait(io, stop, deadline)) {
            resp.error_text = allocator.dupe(u8, "Timed out opening log file") catch &.{};
            return;
        }
    }
    defer _ = ssh.c.libssh2_sftp_close_handle(handle);

    // Re-check identity on the open handle before truncating.
    while (true) {
        const rc = ssh.c.libssh2_sftp_fstat_ex(handle, &attrs, 0);
        if (rc == 0) break;
        if (rc != ssh.c.LIBSSH2_ERROR_EAGAIN) {
            resp.error_text = sftpFailMsg(allocator, session, "Cannot stat open log handle");
            return;
        }
        if (!retryWait(io, stop, deadline)) {
            resp.error_text = allocator.dupe(u8, "Timed out verifying log file") catch &.{};
            return;
        }
    }
    if (!matchesExpectedIdentity(attrs, req.expected_size, req.expected_mtime, req.expected_mode)) {
        resp.error_text = allocator.dupe(u8, "File changed since preview; re-scan before clearing") catch &.{};
        return;
    }

    const before_size = attrs.filesize;
    var set_attrs = std.mem.zeroes(ssh.c.LIBSSH2_SFTP_ATTRIBUTES);
    set_attrs.flags = ssh.c.LIBSSH2_SFTP_ATTR_SIZE;
    set_attrs.filesize = 0;

    while (true) {
        const rc = ssh.c.libssh2_sftp_fstat_ex(handle, &set_attrs, 1);
        if (rc == 0) break;
        if (rc != ssh.c.LIBSSH2_ERROR_EAGAIN) {
            resp.error_text = sftpFailMsg(allocator, session, "Cannot truncate log file");
            return;
        }
        if (!retryWait(io, stop, deadline)) {
            resp.error_text = allocator.dupe(u8, "Timed out truncating log file") catch &.{};
            return;
        }
    }

    resp.before_size = before_size;
    resp.after_size = 0;
    resp.ok = true;
}

/// Executes a remote log operation (`.scan`, `.read`, `.search`, `.clear`)
/// on an active `ssh.Session` worker thread. Always returns an owned `Response`.
pub fn execute(
    allocator: std.mem.Allocator,
    io: std.Io,
    session: *ssh.Session,
    stop: *const std.atomic.Value(bool),
    req: *const Request,
) Response {
    var resp = Response{ .key = req.key, .kind = req.kind };

    switch (req.kind) {
        .scan => {
            var extra_views: std.ArrayList([]const u8) = .empty;
            defer extra_views.deinit(allocator);
            for (req.extra_paths) |p| {
                extra_views.append(allocator, p) catch {
                    resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                    return resp;
                };
            }
            const cmd = discoverSourcesCommand(allocator, extra_views.items) catch |err| {
                resp.error_text = allocator.dupe(u8, switch (err) {
                    error.RelativePath => "Log source path must be absolute",
                    error.InvalidChar => "Log source path contains control characters",
                    error.TrailingSlash => "Log source path must not end with '/'",
                    error.CommandTooLarge => "Too many log source paths",
                    else => "Out of memory",
                }) catch &.{};
                return resp;
            };
            defer allocator.free(cmd);

            var outcome = execCapture(allocator, io, session, stop, cmd, max_scan_bytes, scan_timeout_ms) catch |err| {
                resp.error_text = allocator.dupe(u8, switch (err) {
                    error.Timeout => "Log scan timed out",
                    error.Canceled => "Log scan canceled",
                    else => "Log scan failed",
                }) catch &.{};
                return resp;
            };
            defer outcome.deinit(allocator);

            if (outcome.limited) {
                resp.error_text = allocator.dupe(u8, "Scan output exceeded the capture cap") catch &.{};
                return resp;
            }
            if (outcome.exit != 0 or outcome.output.len == 0) {
                resp.error_text = allocator.dupe(u8, "Log scan command failed") catch &.{};
                return resp;
            }

            // Probe readability for the discovered entries if any exist.
            var parsed_scan = logs.parseScanOutput(allocator, outcome.output) catch {
                resp.error_text = allocator.dupe(u8, "Scan output could not be parsed") catch &.{};
                return resp;
            };
            defer parsed_scan.deinit(allocator);

            var probe_output: ?[]u8 = null;
            defer if (probe_output) |p| allocator.free(p);

            var probe = readabilityProbeCommand(allocator, parsed_scan.entries) catch ProbeCommand{};
            defer probe.deinit(allocator);
            if (probe.probed_count > 0) {
                if (execCapture(allocator, io, session, stop, probe.command, 64 * 1024, exec_timeout_ms)) |po| {
                    probe_output = po.output;
                } else |_| {}
            }

            resp.sources = parseSources(allocator, outcome.output, probe_output, max_source_rows) catch {
                resp.error_text = allocator.dupe(u8, "Scan output could not be parsed") catch &.{};
                return resp;
            };
            resp.ok = true;
            return resp;
        },
        .read => {
            const cmd = readSourceCommand(allocator, req.path, req.lines) catch |err| {
                resp.error_text = allocator.dupe(u8, switch (err) {
                    error.RelativePath => "Path must be absolute",
                    error.InvalidChar => "Path contains control characters",
                    error.TrailingSlash => "Path must not end with '/'",
                    error.InvalidLineCount => "Line count must be 200, 500, 1000, or 5000",
                    else => "Out of memory",
                }) catch &.{};
                return resp;
            };
            defer allocator.free(cmd);

            var outcome = execCapture(allocator, io, session, stop, cmd, max_read_bytes, exec_timeout_ms) catch |err| {
                resp.error_text = allocator.dupe(u8, switch (err) {
                    error.Timeout => "Log read timed out",
                    error.Canceled => "Log read canceled",
                    else => "Log read failed",
                }) catch &.{};
                return resp;
            };
            defer outcome.deinit(allocator);

            if (outcome.exit != 0) {
                resp.error_text = allocator.dupe(u8, "Log file is missing or unreadable") catch &.{};
                return resp;
            }
            resp.read_output = parseLines(allocator, req.path, outcome.output, outcome.limited, max_log_lines) catch {
                resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                return resp;
            };
            resp.ok = true;
            return resp;
        },
        .search => {
            const cmd = searchSourceCommand(allocator, req.path, req.query, req.case_insensitive, req.max_matches) catch |err| {
                resp.error_text = allocator.dupe(u8, switch (err) {
                    error.RelativePath => "Path must be absolute",
                    error.InvalidChar => "Path contains control characters",
                    error.TrailingSlash => "Path must not end with '/'",
                    error.InvalidPattern => "Search query must be non-empty without control characters",
                    else => "Out of memory",
                }) catch &.{};
                return resp;
            };
            defer allocator.free(cmd);

            var outcome = execCapture(allocator, io, session, stop, cmd, max_search_bytes, exec_timeout_ms) catch |err| {
                resp.error_text = allocator.dupe(u8, switch (err) {
                    error.Timeout => "Log search timed out",
                    error.Canceled => "Log search canceled",
                    else => "Log search failed",
                }) catch &.{};
                return resp;
            };
            defer outcome.deinit(allocator);

            resp.read_output = parseLines(allocator, req.path, outcome.output, outcome.limited, max_log_lines) catch {
                resp.error_text = allocator.dupe(u8, "Out of memory") catch &.{};
                return resp;
            };
            resp.ok = true;
            return resp;
        },
        .clear => {
            executeClear(allocator, io, session, stop, req, &resp);
            return resp;
        },
    }
}

/// Non-blocking live follow channel (`tail -n N -F <path>`) intended to be
/// polled inside the SSH session worker loop alongside terminal I/O.
pub const FollowStream = struct {
    channel: ?*ssh.Channel = null,
    path: []u8 = &.{},

    pub fn start(
        allocator: std.mem.Allocator,
        io: std.Io,
        session: *ssh.Session,
        path: []const u8,
        initial_lines: u32,
    ) !FollowStream {
        const cmd = try followCommand(allocator, path, initial_lines);
        defer allocator.free(cmd);

        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);

        const channel = try session.openChannel(io);
        errdefer channel.close(io);
        try channel.exec(io, cmd);

        return .{
            .channel = channel,
            .path = owned_path,
        };
    }

    pub fn poll(self: *FollowStream, buf: []u8) ssh.Channel.ReadResult {
        const ch = self.channel orelse return .eof;
        return ch.readOpenStream(buf);
    }

    pub fn close(self: *FollowStream, allocator: std.mem.Allocator, io: std.Io) void {
        if (self.channel) |ch| {
            ch.close(io);
            self.channel = null;
        }
        if (self.path.len > 0) {
            allocator.free(self.path);
            self.path = &.{};
        }
    }
};

// --- local history & audit store wrapper -----------------------------------

pub const HistoryFilter = struct {
    server_id: ?[]const u8 = null,
    query: ?[]const u8 = null,
    kind: ?[]const u8 = null,
    limit: usize = 200,
};

pub const AuditFilter = struct {
    target: ?[]const u8 = null,
    action_type: ?[]const u8 = null,
    query: ?[]const u8 = null,
    limit: usize = 200,
};

pub const ExportFormat = enum {
    csv,
    json,
};

pub const ReplayRequest = struct {
    history_id: []u8,
    server_id: []u8,
    command: []u8,
    /// True when the stored command contains masked secret placeholders (`••••`),
    /// signaling the UI to let the user review/fill secrets before executing.
    redacted: bool,

    pub fn deinit(self: *ReplayRequest, allocator: std.mem.Allocator) void {
        allocator.free(self.history_id);
        allocator.free(self.server_id);
        allocator.free(self.command);
    }
};

pub const CommandRecordInput = struct {
    operation_id: []const u8 = "",
    server_id: []const u8,
    kind: []const u8 = "exec",
    command: []const u8,
    exit: ?i32 = null,
    duration_ms: ?i64 = null,
    output_snippet: []const u8 = "",
    secrets: []const []const u8 = &.{},
    /// Optional explicit timestamp (nanoseconds). When null, uses current time.
    ts: ?i64 = null,
};

pub const AuditRecordInput = struct {
    operation_id: []const u8 = "",
    action_type: []const u8,
    target: []const u8,
    commands: []const u8 = "",
    result: []const u8 = "ok",
    detail: []const u8 = "",
    secrets: []const []const u8 = &.{},
};

/// High-level wrapper managing the local `history.jsonl` and `audit.jsonl`
/// journals, enforcing write-time redaction, filtering, CSV/JSON export, and
/// command replay construction.
pub const HistoryJournal = struct {
    allocator: std.mem.Allocator,
    history_path: []u8,
    audit_path: []u8,
    history_store: history.HistoryStore,
    audit_store: history.AuditStore,

    pub fn init(allocator: std.mem.Allocator, data_dir: []const u8) !HistoryJournal {
        const h_path = try std.fs.path.join(allocator, &.{ data_dir, "history.jsonl" });
        errdefer allocator.free(h_path);
        const a_path = try std.fs.path.join(allocator, &.{ data_dir, "audit.jsonl" });
        errdefer allocator.free(a_path);
        return .{
            .allocator = allocator,
            .history_path = h_path,
            .audit_path = a_path,
            .history_store = .{ .allocator = allocator, .path = h_path },
            .audit_store = .{ .allocator = allocator, .path = a_path },
        };
    }

    pub fn initPaths(
        allocator: std.mem.Allocator,
        history_path: []const u8,
        audit_path: []const u8,
    ) !HistoryJournal {
        const h_path = try allocator.dupe(u8, history_path);
        errdefer allocator.free(h_path);
        const a_path = try allocator.dupe(u8, audit_path);
        errdefer allocator.free(a_path);
        return .{
            .allocator = allocator,
            .history_path = h_path,
            .audit_path = a_path,
            .history_store = .{ .allocator = allocator, .path = h_path },
            .audit_store = .{ .allocator = allocator, .path = a_path },
        };
    }

    pub fn deinit(self: *HistoryJournal) void {
        self.history_store.deinit();
        self.audit_store.deinit();
        self.allocator.free(self.history_path);
        self.allocator.free(self.audit_path);
    }

    /// Convenience wrapper over `core.history.patternMask`. Caller frees `text`.
    pub fn redactCommand(allocator: std.mem.Allocator, command: []const u8) !history.Redacted {
        return history.patternMask(allocator, command);
    }

    /// Redacts `input.command` (known secrets + `patternMask`) and
    /// `input.output_snippet` (known secrets, bounded to first two lines),
    /// then records into `history.jsonl`. Returns `true` if any text was masked.
    pub fn recordCommand(self: *HistoryJournal, io: std.Io, input: CommandRecordInput) !bool {
        const cmd_redacted = try history.redact(self.allocator, input.command, input.secrets);
        defer self.allocator.free(cmd_redacted.text);

        const snippet_src = firstTwoLines(input.output_snippet);
        const snip_redacted = if (input.secrets.len > 0)
            try history.exactMask(self.allocator, snippet_src, input.secrets)
        else
            history.Redacted{
                .text = try self.allocator.dupe(u8, snippet_src),
                .redacted = false,
            };
        defer self.allocator.free(snip_redacted.text);

        const any_redacted = cmd_redacted.redacted or snip_redacted.redacted;
        const ts: i64 = input.ts orelse @intCast(std.Io.Timestamp.now(io, .real).nanoseconds);

        try self.history_store.record(io, .{
            .id = "",
            .operation_id = input.operation_id,
            .ts = ts,
            .server_id = input.server_id,
            .kind = input.kind,
            .command = cmd_redacted.text,
            .exit = input.exit,
            .duration_ms = input.duration_ms,
            .output_snippet = snip_redacted.text,
            .redacted = any_redacted,
        });
        return any_redacted;
    }

    /// Redacts `input.commands` and `input.detail` via `core.history.redact`
    /// and appends an entry to `audit.jsonl`.
    pub fn recordAudit(self: *HistoryJournal, io: std.Io, input: AuditRecordInput) !void {
        const cmd_redacted = try history.redact(self.allocator, input.commands, input.secrets);
        defer self.allocator.free(cmd_redacted.text);

        const detail_redacted = try history.redact(self.allocator, input.detail, input.secrets);
        defer self.allocator.free(detail_redacted.text);

        try self.audit_store.appendFull(
            io,
            input.operation_id,
            input.action_type,
            input.target,
            cmd_redacted.text,
            input.result,
            detail_redacted.text,
        );
    }

    /// Queries command history (newest first), filtering by server, text query,
    /// and optional exact `kind`. Caller frees with `freeHistoryEntries`.
    pub fn queryHistory(
        self: *HistoryJournal,
        io: std.Io,
        filter: HistoryFilter,
    ) ![]history.HistoryEntry {
        const limit = if (filter.limit == 0) history.history_cap else filter.limit;
        const query = if (filter.query) |q| (if (q.len > 0) q else null) else null;
        const server_id = if (filter.server_id) |sid| (if (sid.len > 0) sid else null) else null;
        const kind = if (filter.kind) |k| (if (k.len > 0) k else null) else null;

        if (kind == null) {
            return self.history_store.list(io, server_id, query, limit);
        }

        const raw = try self.history_store.list(io, server_id, query, history.history_cap);
        defer freeHistoryEntries(self.allocator, raw);

        var out: std.ArrayList(history.HistoryEntry) = .empty;
        errdefer {
            for (out.items) |*e| e.deinit(self.allocator);
            out.deinit(self.allocator);
        }
        for (raw) |*entry| {
            if (!std.mem.eql(u8, entry.kind, kind.?)) continue;
            try out.append(self.allocator, try cloneHistoryEntry(self.allocator, entry));
            if (out.items.len >= limit) break;
        }
        return out.toOwnedSlice(self.allocator);
    }

    /// Queries audit entries (newest first), filtering by optional `target`,
    /// `action_type`, and case-insensitive `query`. Caller frees with `freeAuditEntries`.
    pub fn queryAudit(
        self: *HistoryJournal,
        io: std.Io,
        filter: AuditFilter,
    ) ![]history.AuditEntry {
        const limit = if (filter.limit == 0) history.audit_cap else filter.limit;
        const query = if (filter.query) |q| (if (q.len > 0) q else null) else null;
        const action_type = if (filter.action_type) |t| (if (t.len > 0) t else null) else null;
        const target = if (filter.target) |t| (if (t.len > 0) t else null) else null;

        if (target == null) {
            return self.audit_store.list(io, query, action_type, limit);
        }

        const raw = try self.audit_store.list(io, query, action_type, history.audit_cap);
        defer freeAuditEntries(self.allocator, raw);

        var out: std.ArrayList(history.AuditEntry) = .empty;
        errdefer {
            for (out.items) |*e| e.deinit(self.allocator);
            out.deinit(self.allocator);
        }
        for (raw) |*entry| {
            if (!std.mem.eql(u8, entry.target, target.?)) continue;
            try out.append(self.allocator, try cloneAuditEntry(self.allocator, entry));
            if (out.items.len >= limit) break;
        }
        return out.toOwnedSlice(self.allocator);
    }

    pub fn clearHistory(self: *HistoryJournal, io: std.Io) !void {
        try self.history_store.clear(io);
    }

    pub fn clearAudit(self: *HistoryJournal, io: std.Io) !void {
        try self.audit_store.clear(io);
    }

    /// Builds a `ReplayRequest` from a stored history entry id, or null if not found.
    pub fn buildReplay(
        self: *HistoryJournal,
        io: std.Io,
        history_id: []const u8,
    ) !?ReplayRequest {
        var entry = (try self.history_store.get(io, history_id)) orelse return null;
        defer entry.deinit(self.allocator);
        return try buildReplayFromEntry(self.allocator, &entry);
    }

    /// Pure helper constructing a `ReplayRequest` from a `HistoryEntry`.
    pub fn buildReplayFromEntry(
        allocator: std.mem.Allocator,
        entry: *const history.HistoryEntry,
    ) std.mem.Allocator.Error!ReplayRequest {
        const id = try allocator.dupe(u8, entry.id);
        errdefer allocator.free(id);
        const sid = try allocator.dupe(u8, entry.server_id);
        errdefer allocator.free(sid);
        const cmd = try allocator.dupe(u8, entry.command);
        return .{
            .history_id = id,
            .server_id = sid,
            .command = cmd,
            .redacted = entry.redacted,
        };
    }

    /// Exports filtered command history atomically as RFC 4180 CSV or JSON array.
    /// Returns the number of exported records.
    pub fn exportHistory(
        self: *HistoryJournal,
        io: std.Io,
        path: []const u8,
        format: ExportFormat,
        filter: HistoryFilter,
    ) !usize {
        const entries = try self.queryHistory(io, filter);
        defer freeHistoryEntries(self.allocator, entries);

        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();

        switch (format) {
            .csv => {
                try out.writer.writeAll("id,operation_id,timestamp_ns,server_id,kind,command,exit,duration_ms,redacted,output_snippet\r\n");
                for (entries) |entry| {
                    try csv.field(&out.writer, entry.id);
                    try out.writer.writeByte(',');
                    try csv.field(&out.writer, entry.operation_id);
                    try out.writer.print(",{d},", .{entry.ts});
                    try csv.field(&out.writer, entry.server_id);
                    try out.writer.writeByte(',');
                    try csv.field(&out.writer, entry.kind);
                    try out.writer.writeByte(',');
                    try csv.field(&out.writer, entry.command);
                    try out.writer.writeByte(',');
                    if (entry.exit) |code| try out.writer.print("{d}", .{code});
                    try out.writer.writeByte(',');
                    if (entry.duration_ms) |ms| try out.writer.print("{d}", .{ms});
                    try out.writer.writeAll(if (entry.redacted) ",true," else ",false,");
                    try csv.field(&out.writer, entry.output_snippet);
                    try out.writer.writeAll("\r\n");
                }
            },
            .json => {
                try out.writer.writeByte('[');
                for (entries, 0..) |entry, idx| {
                    if (idx > 0) try out.writer.writeByte(',');
                    try writeHistoryJsonObject(&out.writer, &entry);
                }
                try out.writer.writeAll("]\n");
            },
        }

        try writeFileAtomically(io, path, out.writer.buffered());
        return entries.len;
    }

    /// Exports filtered audit records atomically as RFC 4180 CSV or JSON array.
    /// Returns the number of exported records.
    pub fn exportAudit(
        self: *HistoryJournal,
        io: std.Io,
        path: []const u8,
        format: ExportFormat,
        filter: AuditFilter,
    ) !usize {
        if (format == .csv and filter.target == null and filter.action_type == null and
            (filter.query == null or filter.query.?.len == 0) and filter.limit >= history.audit_cap)
        {
            return self.audit_store.exportCsv(io, path);
        }

        const entries = try self.queryAudit(io, filter);
        defer freeAuditEntries(self.allocator, entries);

        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();

        switch (format) {
            .csv => {
                try out.writer.writeAll("id,operation_id,timestamp_ns,type,target,commands,result,detail\r\n");
                for (entries) |entry| {
                    try csv.field(&out.writer, entry.id);
                    try out.writer.writeByte(',');
                    try csv.field(&out.writer, entry.operation_id);
                    try out.writer.print(",{d},", .{entry.ts});
                    try csv.field(&out.writer, entry.type);
                    try out.writer.writeByte(',');
                    try csv.field(&out.writer, entry.target);
                    try out.writer.writeByte(',');
                    try csv.field(&out.writer, entry.commands);
                    try out.writer.writeByte(',');
                    try csv.field(&out.writer, entry.result);
                    try out.writer.writeByte(',');
                    try csv.field(&out.writer, entry.detail);
                    try out.writer.writeAll("\r\n");
                }
            },
            .json => {
                try out.writer.writeByte('[');
                for (entries, 0..) |entry, idx| {
                    if (idx > 0) try out.writer.writeByte(',');
                    try writeAuditJsonObject(&out.writer, &entry);
                }
                try out.writer.writeAll("]\n");
            },
        }

        try writeFileAtomically(io, path, out.writer.buffered());
        return entries.len;
    }
};

fn writeHistoryJsonObject(w: *std.Io.Writer, e: *const history.HistoryEntry) !void {
    try w.writeAll("{\"id\":");
    try json.writeJsonString(w, e.id);
    try w.writeAll(",\"operation_id\":");
    try json.writeJsonString(w, e.operation_id);
    try w.print(",\"ts\":{d},\"server_id\":", .{e.ts});
    try json.writeJsonString(w, e.server_id);
    try w.writeAll(",\"kind\":");
    try json.writeJsonString(w, e.kind);
    try w.writeAll(",\"command\":");
    try json.writeJsonString(w, e.command);
    try w.writeAll(",\"exit\":");
    if (e.exit) |exit| try w.print("{d}", .{exit}) else try w.writeAll("null");
    try w.writeAll(",\"duration_ms\":");
    if (e.duration_ms) |ms| try w.print("{d}", .{ms}) else try w.writeAll("null");
    try w.writeAll(",\"output_snippet\":");
    try json.writeJsonString(w, e.output_snippet);
    try w.writeAll(",\"redacted\":");
    try w.writeAll(if (e.redacted) "true" else "false");
    try w.writeByte('}');
}

fn writeAuditJsonObject(w: *std.Io.Writer, e: *const history.AuditEntry) !void {
    try w.writeAll("{\"id\":");
    try json.writeJsonString(w, e.id);
    try w.writeAll(",\"operation_id\":");
    try json.writeJsonString(w, e.operation_id);
    try w.print(",\"ts\":{d},\"type\":", .{e.ts});
    try json.writeJsonString(w, e.type);
    try w.writeAll(",\"target\":");
    try json.writeJsonString(w, e.target);
    try w.writeAll(",\"commands\":");
    try json.writeJsonString(w, e.commands);
    try w.writeAll(",\"result\":");
    try json.writeJsonString(w, e.result);
    try w.writeAll(",\"detail\":");
    try json.writeJsonString(w, e.detail);
    try w.writeByte('}');
}

fn writeFileAtomically(io: std.Io, path: []const u8, data: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(io, dir);
    var nonce: [12]u8 = undefined;
    try std.Io.randomSecure(io, &nonce);
    var tmp_buf: [4096]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp-{s}", .{ path, std.fmt.bytesToHex(nonce, .lower) });
    var file = try cwd.createFile(io, tmp, .{ .exclusive = true });
    defer cwd.deleteFile(io, tmp) catch {};
    {
        defer file.close(io);
        if (builtin.os.tag != .windows) {
            file.setPermissions(io, .fromMode(0o600)) catch {};
        }
        try file.writeStreamingAll(io, data);
        try file.sync(io);
    }
    try std.Io.Dir.renameAbsolute(tmp, path, io);
}

fn cloneHistoryEntry(allocator: std.mem.Allocator, src: *const history.HistoryEntry) !history.HistoryEntry {
    const id = try allocator.dupe(u8, src.id);
    errdefer allocator.free(id);
    const op = try allocator.dupe(u8, src.operation_id);
    errdefer allocator.free(op);
    const sid = try allocator.dupe(u8, src.server_id);
    errdefer allocator.free(sid);
    const kind = try allocator.dupe(u8, src.kind);
    errdefer allocator.free(kind);
    const cmd = try allocator.dupe(u8, src.command);
    errdefer allocator.free(cmd);
    const snip = try allocator.dupe(u8, src.output_snippet);
    return .{
        .id = id,
        .operation_id = op,
        .ts = src.ts,
        .server_id = sid,
        .kind = kind,
        .command = cmd,
        .exit = src.exit,
        .duration_ms = src.duration_ms,
        .output_snippet = snip,
        .redacted = src.redacted,
    };
}

fn cloneAuditEntry(allocator: std.mem.Allocator, src: *const history.AuditEntry) !history.AuditEntry {
    const id = try allocator.dupe(u8, src.id);
    errdefer allocator.free(id);
    const op = try allocator.dupe(u8, src.operation_id);
    errdefer allocator.free(op);
    const typ = try allocator.dupe(u8, src.type);
    errdefer allocator.free(typ);
    const target = try allocator.dupe(u8, src.target);
    errdefer allocator.free(target);
    const cmds = try allocator.dupe(u8, src.commands);
    errdefer allocator.free(cmds);
    const res = try allocator.dupe(u8, src.result);
    errdefer allocator.free(res);
    const detail = try allocator.dupe(u8, src.detail);
    return .{
        .id = id,
        .operation_id = op,
        .ts = src.ts,
        .type = typ,
        .target = target,
        .commands = cmds,
        .result = res,
        .detail = detail,
    };
}

pub fn freeHistoryEntries(allocator: std.mem.Allocator, entries: []history.HistoryEntry) void {
    for (entries) |*e| e.deinit(allocator);
    allocator.free(entries);
}

pub fn freeAuditEntries(allocator: std.mem.Allocator, entries: []history.AuditEntry) void {
    for (entries) |*e| e.deinit(allocator);
    allocator.free(entries);
}

// --- formatting & utility helpers ------------------------------------------

/// Returns a slice covering at most the first two non-empty lines of `text`,
/// bounded by `history.snippet_cap` without splitting UTF-8 codepoints.
pub fn firstTwoLines(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, "\r\n");
    if (trimmed.len == 0) return "";
    var end = trimmed.len;
    if (std.mem.indexOfScalar(u8, trimmed, '\n')) |first_nl| {
        if (std.mem.indexOfScalarPos(u8, trimmed, first_nl + 1, '\n')) |second_nl| {
            end = second_nl;
        }
    }
    return utf8SafePrefix(trimmed[0..end], history.snippet_cap);
}

pub fn formatSize(bytes: u64, out: *[24]u8) []const u8 {
    if (bytes < 1024) return std.fmt.bufPrint(out, "{d} B", .{bytes}) catch "0 B";
    if (bytes < 1024 * 1024) {
        const kb = @as(f64, @floatFromInt(bytes)) / 1024.0;
        return std.fmt.bufPrint(out, "{d:.1} KB", .{kb}) catch "0 KB";
    }
    if (bytes < 1024 * 1024 * 1024) {
        const mb = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
        return std.fmt.bufPrint(out, "{d:.1} MB", .{mb}) catch "0 MB";
    }
    const gb = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0 * 1024.0);
    return std.fmt.bufPrint(out, "{d:.1} GB", .{gb}) catch "0 GB";
}

pub fn formatAge(age_sec: u64, out: *[24]u8) []const u8 {
    if (age_sec < 60) return std.fmt.bufPrint(out, "{d}s ago", .{age_sec}) catch "0s ago";
    if (age_sec < 3600) return std.fmt.bufPrint(out, "{d}m ago", .{age_sec / 60}) catch "1m ago";
    if (age_sec < 86400) return std.fmt.bufPrint(out, "{d}h ago", .{age_sec / 3600}) catch "1h ago";
    return std.fmt.bufPrint(out, "{d}d ago", .{age_sec / 86400}) catch "1d ago";
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
    }
    return true;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

// --- tests -----------------------------------------------------------------

test "discoverSourcesCommand quotes extra paths safely and rejects bad paths" {
    const allocator = std.testing.allocator;

    const cmd = try discoverSourcesCommand(allocator, &.{ "/srv/app/logs", "/opt/it's/app.log" });
    defer allocator.free(cmd);

    try std.testing.expect(std.mem.indexOf(u8, cmd, "%%BEGIN_DATE%%") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "%%BEGIN_SCAN%%") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "'/var/log' '/srv/app/logs' '/opt/it'\\''s/app.log'") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "|| find ") != null);
    try std.testing.expect(std.mem.endsWith(u8, cmd, "printf '\\0'"));

    try std.testing.expectError(error.RelativePath, discoverSourcesCommand(allocator, &.{"var/log/app.log"}));
    try std.testing.expectError(error.TrailingSlash, discoverSourcesCommand(allocator, &.{"/var/log/"}));
    try std.testing.expectError(error.InvalidChar, discoverSourcesCommand(allocator, &.{"/var/log/a\nb.log"}));
}

test "parseSources produces bounded sorted UI rows with readability and filtering" {
    const allocator = std.testing.allocator;
    const raw_scan =
        "%BEGIN_DATE%\n1754000200\n%BEGIN_SCAN%\n" ++
        "/var/log/custom.log\x00" ++ "1024\x00" ++ "1754000190\x00" ++ "644\x00" ++
        "/var/log/nginx/error.log\x00" ++ "4096\x00" ++ "1754000150\x00" ++ "640\x00" ++
        "/var/log/auth.log\x00" ++ "2048\x00" ++ "1754000000\x00" ++ "640\x00" ++
        "/home/app/.pm2/logs/api-err.log\x00" ++ "512\x00" ++ "1754000180\x00" ++ "644\x00";

    var list = try parseSources(allocator, raw_scan, "1\n0\n1\n1\n", 10);
    defer list.deinit(allocator);

    try std.testing.expect(!list.partial);
    try std.testing.expectEqual(@as(usize, 4), list.rows.len);
    // Group order: web -> runtime -> system -> custom.
    try std.testing.expectEqual(SourceGroup.web, list.rows[0].group_kind);
    try std.testing.expectEqualStrings("Nginx · error", list.rows[0].name);
    try std.testing.expect(!list.rows[0].readable);
    try std.testing.expectEqualStrings("4.0 KB", list.rows[0].sizeText());
    try std.testing.expectEqualStrings("50s ago", list.rows[0].ageText());

    try std.testing.expectEqual(SourceGroup.runtime, list.rows[1].group_kind);
    try std.testing.expect(list.rows[1].readable);
    try std.testing.expectEqual(SourceGroup.system, list.rows[2].group_kind);
    try std.testing.expectEqual(SourceGroup.custom, list.rows[3].group_kind);

    // Filter by group and case-insensitive query.
    const web_only = try filterSources(allocator, list.rows, .web, "");
    defer allocator.free(web_only);
    try std.testing.expectEqual(@as(usize, 1), web_only.len);
    try std.testing.expectEqual(@as(usize, 0), web_only[0]);

    const search_api = try filterSources(allocator, list.rows, .all, "API-ERR");
    defer allocator.free(search_api);
    try std.testing.expectEqual(@as(usize, 1), search_api.len);
    try std.testing.expectEqual(@as(usize, 1), search_api[0]);

    // Bounded cap marks result partial.
    var capped = try parseSources(allocator, raw_scan, null, 2);
    defer capped.deinit(allocator);
    try std.testing.expect(capped.partial);
    try std.testing.expectEqual(@as(usize, 2), capped.rows.len);
}

test "read, search, and follow command builders validate and quote safely" {
    const allocator = std.testing.allocator;

    const read_cmd = try readSourceCommand(allocator, "/var/log/nginx/access.log", 500);
    defer allocator.free(read_cmd);
    try std.testing.expectEqualStrings("tail -n 500 '/var/log/nginx/access.log'", read_cmd);
    try std.testing.expectError(error.InvalidLineCount, readSourceCommand(allocator, "/var/log/a.log", 123));
    try std.testing.expectError(error.RelativePath, readSourceCommand(allocator, "a.log", 200));

    const search_cmd = try searchSourceCommand(allocator, "/var/log/app.log", "--evil 'quote'", true, 100);
    defer allocator.free(search_cmd);
    try std.testing.expectEqualStrings(
        "grep -F -n -i -m 100 -- '--evil '\\''quote'\\''' '/var/log/app.log' || true",
        search_cmd,
    );
    try std.testing.expectError(error.InvalidPattern, searchSourceCommand(allocator, "/var/log/app.log", "", true, 100));
    try std.testing.expectError(error.InvalidPattern, searchSourceCommand(allocator, "/var/log/app.log", "a\nb", true, 100));

    const follow_cmd = try followCommand(allocator, "/var/log/syslog", 0);
    defer allocator.free(follow_cmd);
    try std.testing.expectEqualStrings("tail -n 100 -F '/var/log/syslog'", follow_cmd);

    const follow_custom = try followCommand(allocator, "/var/log/syslog", 250);
    defer allocator.free(follow_custom);
    try std.testing.expectEqualStrings("tail -n 250 -F '/var/log/syslog'", follow_custom);
}

test "parseLines classifies levels, filters, detects binary, and truncates safely" {
    const allocator = std.testing.allocator;
    const raw =
        "2026-01-01 INFO server started\r\n" ++
        "2026-01-01 WARN cache miss ratio high\n" ++
        "2026-01-01 ERROR failed to connect to db\n" ++
        "127.0.0.1 - - \"GET /api HTTP/1.1\" 502 128\n" ++
        "2026-01-01 DEBUG handshake ok\n" ++
        "plain unlabeled line\n";

    var parsed = try parseLines(allocator, "/var/log/app.log", raw, false, 100);
    defer parsed.deinit(allocator);

    try std.testing.expect(!parsed.binary);
    try std.testing.expect(!parsed.limited);
    try std.testing.expectEqual(@as(usize, 6), parsed.lines.len);
    try std.testing.expectEqual(LogLevel.info, parsed.lines[0].level);
    try std.testing.expectEqual(LogLevel.warn, parsed.lines[1].level);
    try std.testing.expectEqual(LogLevel.err, parsed.lines[2].level);
    try std.testing.expectEqual(LogLevel.err, parsed.lines[3].level);
    try std.testing.expectEqual(LogLevel.debug, parsed.lines[4].level);
    try std.testing.expectEqual(LogLevel.plain, parsed.lines[5].level);

    const err_indices = try filterLines(allocator, parsed.lines, .{ .level = .err });
    defer allocator.free(err_indices);
    try std.testing.expectEqual(@as(usize, 2), err_indices.len);
    try std.testing.expectEqual(@as(usize, 2), err_indices[0]);
    try std.testing.expectEqual(@as(usize, 3), err_indices[1]);

    const query_indices = try filterLines(allocator, parsed.lines, .{ .level = .err, .query = "DB" });
    defer allocator.free(query_indices);
    try std.testing.expectEqual(@as(usize, 1), query_indices.len);
    try std.testing.expectEqual(@as(usize, 2), query_indices[0]);

    // Binary content is flagged and never rendered as lines.
    var bin = try parseLines(allocator, "/var/log/bin.log", "abc\x00def", false, 100);
    defer bin.deinit(allocator);
    try std.testing.expect(bin.binary);
    try std.testing.expectEqual(@as(usize, 0), bin.lines.len);

    // Overlong UTF-8 line truncates cleanly without invalid UTF-8 sequences.
    const long_line = try allocator.alloc(u8, max_line_display_bytes + 64);
    defer allocator.free(long_line);
    @memset(long_line, 'a');
    // Place a 2-byte UTF-8 char straddling the exact truncation boundary.
    long_line[max_line_display_bytes - 1] = 0xC3;
    long_line[max_line_display_bytes] = 0xA9;
    var trunc = try parseLines(allocator, "/var/log/long.log", long_line, false, 10);
    defer trunc.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), trunc.lines.len);
    try std.testing.expect(trunc.lines[0].truncated);
    try std.testing.expect(std.unicode.utf8ValidateSlice(trunc.lines[0].text));
    try std.testing.expect(std.mem.endsWith(u8, trunc.lines[0].text, "..."));
}

test "HistoryJournal records, redacts secrets, filters, builds replays, and exports CSV/JSON" {
    if (builtin.os.tag == .windows) return;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const now = std.Io.Timestamp.now(io, .real).nanoseconds;
    var dir_buf: [160]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, "/tmp/oars-logs-ops-test-{d}", .{now});
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var journal = try HistoryJournal.init(allocator, dir);
    defer journal.deinit();

    // Record a secret-bearing command and a clean command.
    const was_redacted = try journal.recordCommand(io, .{
        .operation_id = "op-1",
        .server_id = "srv-1",
        .kind = "exec",
        .command = "export TOKEN=supersecret123 && curl --password hunter2 https://api.local",
        .exit = 0,
        .duration_ms = 42,
        .output_snippet = "line 1\nline 2\nline 3 ignored",
        .ts = 100,
    });
    try std.testing.expect(was_redacted);

    const clean_redacted = try journal.recordCommand(io, .{
        .operation_id = "op-2",
        .server_id = "srv-2",
        .kind = "script",
        .command = "systemctl status nginx",
        .exit = 0,
        .duration_ms = 18,
        .output_snippet = "active (running)",
        .ts = 200,
    });
    try std.testing.expect(!clean_redacted);

    // Query with kind filter.
    const scripts = try journal.queryHistory(io, .{ .kind = "script" });
    defer freeHistoryEntries(allocator, scripts);
    try std.testing.expectEqual(@as(usize, 1), scripts.len);
    try std.testing.expectEqualStrings("systemctl status nginx", scripts[0].command);

    // Query by server and verify redaction + 2-line snippet cap.
    const s1 = try journal.queryHistory(io, .{ .server_id = "srv-1" });
    defer freeHistoryEntries(allocator, s1);
    try std.testing.expectEqual(@as(usize, 1), s1.len);
    try std.testing.expect(s1[0].redacted);
    try std.testing.expect(std.mem.indexOf(u8, s1[0].command, "supersecret123") == null);
    try std.testing.expect(std.mem.indexOf(u8, s1[0].command, "hunter2") == null);
    try std.testing.expectEqualStrings("line 1\nline 2", s1[0].output_snippet);

    // Replay request carries redacted flag and exact stored command.
    var replay = (try journal.buildReplay(io, s1[0].id)).?;
    defer replay.deinit(allocator);
    try std.testing.expectEqualStrings(s1[0].id, replay.history_id);
    try std.testing.expectEqualStrings("srv-1", replay.server_id);
    try std.testing.expect(replay.redacted);

    // Audit logging redacts secrets and supports target/type filtering.
    try journal.recordAudit(io, .{
        .operation_id = "op-1",
        .action_type = "logs.clear",
        .target = "srv-1",
        .commands = "PASSWORD=abc",
        .result = "ok",
        .detail = "=formula_test",
    });
    try journal.recordAudit(io, .{
        .operation_id = "op-2",
        .action_type = "deploy.run",
        .target = "srv-2",
        .result = "ok",
        .detail = "v1.2.3",
    });

    const audit_s1 = try journal.queryAudit(io, .{ .target = "srv-1", .action_type = "logs.clear" });
    defer freeAuditEntries(allocator, audit_s1);
    try std.testing.expectEqual(@as(usize, 1), audit_s1.len);
    try std.testing.expect(std.mem.indexOf(u8, audit_s1[0].commands, "abc") == null);

    // Export history CSV + JSON and audit CSV + JSON.
    var path_buf: [256]u8 = undefined;
    const h_csv = try std.fmt.bufPrint(&path_buf, "{s}/history.csv", .{dir});
    try std.testing.expectEqual(@as(usize, 2), try journal.exportHistory(io, h_csv, .csv, .{}));
    const h_csv_bytes = try std.Io.Dir.cwd().readFileAlloc(io, h_csv, allocator, .limited(64 * 1024));
    defer allocator.free(h_csv_bytes);
    try std.testing.expect(std.mem.startsWith(u8, h_csv_bytes, "id,operation_id,timestamp_ns,"));
    try std.testing.expect(std.mem.indexOf(u8, h_csv_bytes, "supersecret123") == null);

    const h_json = try std.fmt.bufPrint(&path_buf, "{s}/history.json", .{dir});
    try std.testing.expectEqual(@as(usize, 2), try journal.exportHistory(io, h_json, .json, .{}));
    const h_json_bytes = try std.Io.Dir.cwd().readFileAlloc(io, h_json, allocator, .limited(64 * 1024));
    defer allocator.free(h_json_bytes);
    try std.testing.expect(std.mem.startsWith(u8, h_json_bytes, "[{"));

    const a_csv = try std.fmt.bufPrint(&path_buf, "{s}/audit.csv", .{dir});
    try std.testing.expectEqual(@as(usize, 1), try journal.exportAudit(io, a_csv, .csv, .{ .target = "srv-1" }));
    const a_csv_bytes = try std.Io.Dir.cwd().readFileAlloc(io, a_csv, allocator, .limited(64 * 1024));
    defer allocator.free(a_csv_bytes);
    try std.testing.expect(std.mem.indexOf(u8, a_csv_bytes, "\"'=formula_test\"") != null);

    const a_json = try std.fmt.bufPrint(&path_buf, "{s}/audit.json", .{dir});
    try std.testing.expectEqual(@as(usize, 2), try journal.exportAudit(io, a_json, .json, .{}));
    const a_json_bytes = try std.Io.Dir.cwd().readFileAlloc(io, a_json, allocator, .limited(64 * 1024));
    defer allocator.free(a_json_bytes);
    try std.testing.expect(std.mem.indexOf(u8, a_json_bytes, "\"deploy.run\"") != null);
}
