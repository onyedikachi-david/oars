//! Automation & Deployment operations for Oars Native (`app/native/`).
//!
//! Wraps `core.scripts`, `core.broadcast`, `core.deploy`, and `core.preflight`
//! into ergonomic, self-contained helpers for:
//!   - Saved script library CRUD (`scripts.json` in Oars's shared data dir)
//!   - Shell-safe remote script command expansion (`bash -c` / `bash -n -c`)
//!   - Broadcast job planning & per-target fan-out result tracking
//!     (pending/checking/running/ok/failed/canceled/skipped, masked
//!     stdout/stderr capture, exit code, cancel)
//!   - Deployment profile store (`deployments.json`) & history (`deploy_runs.json`)
//!   - Preflight check command generation, probe output parsing & derivation
//!   - Deployment plan preview (offline profile preview & frozen preflight preview)
//!   - Step execution command builder (artifacts, process-group wrapper, cancel cmd)
//!   - Rollback state tracking & safe remote rollback action planner

const std = @import("std");
const builtin = @import("builtin");
const core = @import("oars_core");

pub const scripts = core.scripts;
pub const broadcast = core.broadcast;
pub const deploy = core.deploy;
pub const preflight = core.preflight;

const servers = core.servers;
const shellquote = core.shellquote;

pub const scripts_filename = "scripts.json";
pub const deployments_filename = "deployments.json";
pub const deploy_history_filename = "deploy_runs.json";
pub const max_target_output_bytes: usize = 256 * 1024;

// --- shared data-dir paths -------------------------------------------------

/// Joins `data_dir` and `filename` using the host path separator without
/// duplicating a trailing separator. Caller owns the returned slice.
pub fn joinDataPath(allocator: std.mem.Allocator, data_dir: []const u8, filename: []const u8) ![]u8 {
    if (data_dir.len == 0) return allocator.dupe(u8, filename);
    const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';
    const last = data_dir[data_dir.len - 1];
    if (last == '/' or last == '\\') {
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ data_dir, filename });
    }
    return std.fmt.allocPrint(allocator, "{s}{c}{s}", .{ data_dir, sep, filename });
}

/// Resolved store file paths inside Oars's shared data directory.
pub const DataPaths = struct {
    scripts_path: []u8,
    deployments_path: []u8,
    deploy_history_path: []u8,

    pub fn init(allocator: std.mem.Allocator, data_dir: []const u8) !DataPaths {
        const scripts_path = try joinDataPath(allocator, data_dir, scripts_filename);
        errdefer allocator.free(scripts_path);
        const deployments_path = try joinDataPath(allocator, data_dir, deployments_filename);
        errdefer allocator.free(deployments_path);
        const deploy_history_path = try joinDataPath(allocator, data_dir, deploy_history_filename);
        return .{
            .scripts_path = scripts_path,
            .deployments_path = deployments_path,
            .deploy_history_path = deploy_history_path,
        };
    }

    pub fn deinit(self: *DataPaths, allocator: std.mem.Allocator) void {
        allocator.free(self.scripts_path);
        allocator.free(self.deployments_path);
        allocator.free(self.deploy_history_path);
        self.* = undefined;
    }
};

fn nowNs(io: std.Io) i128 {
    return std.Io.Timestamp.now(io, .real).nanoseconds;
}

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(nowNs(io), std.time.ns_per_ms));
}

// --- script library & safe remote command builder --------------------------

pub const ScriptList = struct {
    items: []scripts.Script = &.{},
    quarantined: ?[]u8 = null,

    pub fn deinit(self: *ScriptList, allocator: std.mem.Allocator) void {
        for (self.items) |*item| scripts.deinit(allocator, item);
        if (self.items.len > 0) allocator.free(self.items);
        if (self.quarantined) |q| allocator.free(q);
        self.* = .{};
    }
};

pub const ScriptOpError = scripts.SaveError || scripts.ExpandError;

/// High-level wrapper around `core.scripts.Store` (`scripts.json`).
pub const ScriptLibrary = struct {
    allocator: std.mem.Allocator,
    store: scripts.Store,

    pub fn init(allocator: std.mem.Allocator, scripts_path: []const u8) ScriptLibrary {
        return .{
            .allocator = allocator,
            .store = .{ .allocator = allocator, .path = scripts_path },
        };
    }

    /// Loads all saved scripts as owned deep copies.
    pub fn list(self: *ScriptLibrary, io: std.Io) !ScriptList {
        var loaded = try self.store.loadParsed(io);
        defer loaded.deinit(self.allocator);

        var out: std.ArrayList(scripts.Script) = .empty;
        errdefer {
            for (out.items) |*s| scripts.deinit(self.allocator, s);
            out.deinit(self.allocator);
        }
        for (loaded.parsed.value) |item| {
            try out.append(self.allocator, try scripts.clone(self.allocator, item));
        }
        const quarantined = if (loaded.quarantined) |q| try self.allocator.dupe(u8, q) else null;
        return .{
            .items = try out.toOwnedSlice(self.allocator),
            .quarantined = quarantined,
        };
    }

    /// Finds one saved script by id (owned deep copy).
    pub fn get(self: *ScriptLibrary, io: std.Io, id: []const u8) scripts.SaveError!?scripts.Script {
        return self.store.find(io, id);
    }

    /// Creates a new script. Generates a unique id when `input.id` is null or empty.
    /// Validates both metadata and template placeholder syntax before saving.
    pub fn create(self: *ScriptLibrary, io: std.Io, input: scripts.ScriptInput) ScriptOpError!scripts.Script {
        try scripts.validateTemplate(self.allocator, input.body);
        const now = nowNs(io);
        var generated_id: ?[]const u8 = null;
        defer if (generated_id) |id| self.allocator.free(id);

        var effective = input;
        if (effective.id == null or effective.id.?.len == 0) {
            generated_id = try servers.makeId(self.allocator, now);
            effective.id = generated_id;
        }
        return self.store.saveScript(io, effective, now);
    }

    /// Updates an existing script by id, preserving `created_at`, `run_count`, and `last_run_at`.
    pub fn update(self: *ScriptLibrary, io: std.Io, id: []const u8, input: scripts.ScriptInput) ScriptOpError!scripts.Script {
        if (id.len == 0) return error.MissingId;
        try scripts.validateTemplate(self.allocator, input.body);
        var effective = input;
        effective.id = id;
        return self.store.saveScript(io, effective, nowNs(io));
    }

    /// Upserts a script: creates with a generated id when `input.id` is absent/empty,
    /// otherwise updates the matching record.
    pub fn save(self: *ScriptLibrary, io: std.Io, input: scripts.ScriptInput) ScriptOpError!scripts.Script {
        if (input.id) |id| {
            if (id.len > 0) return self.update(io, id, input);
        }
        return self.create(io, input);
    }

    /// Deletes a script by id. Returns whether the script existed.
    pub fn delete(self: *ScriptLibrary, io: std.Io, id: []const u8) scripts.SaveError!bool {
        return self.store.delete(io, id);
    }

    /// Increments `run_count` and updates `last_run_at` for a script.
    pub fn recordRun(self: *ScriptLibrary, io: std.Io, id: []const u8) void {
        self.store.touchRun(io, id, nowNs(io));
    }
};

/// Safe remote shell command pair (`bash -c` + `bash -n -c`) produced from a
/// script body and run-time parameter values, alongside secret-redacted copies.
pub const PreparedScriptCommand = struct {
    expanded: []u8,
    exec_command: []u8,
    check_command: []u8,
    redacted_body: []u8,
    redacted_command: []u8,
    names: []scripts.NameInfo = &.{},
    secrets: [][]const u8 = &.{},

    pub fn deinit(self: *PreparedScriptCommand, allocator: std.mem.Allocator) void {
        std.crypto.secureZero(u8, self.expanded);
        std.crypto.secureZero(u8, self.exec_command);
        std.crypto.secureZero(u8, self.check_command);
        allocator.free(self.expanded);
        allocator.free(self.exec_command);
        allocator.free(self.check_command);
        allocator.free(self.redacted_body);
        allocator.free(self.redacted_command);
        for (self.names) |n| allocator.free(n.name);
        if (self.names.len > 0) allocator.free(self.names);
        if (self.secrets.len > 0) {
            for (self.secrets) |s| {
                std.crypto.secureZero(u8, @constCast(s));
                allocator.free(s);
            }
            allocator.free(self.secrets);
        }
        self.* = undefined;
    }
};

/// Validates template placeholders in `body` without needing parameter values.
pub fn validateScriptBody(allocator: std.mem.Allocator, body: []const u8) scripts.ExpandError!void {
    return scripts.validateTemplate(allocator, body);
}

/// Extracts unique `{{name}}` placeholder names in first-use order after
/// validating all shell contexts via `core.scripts.validateTemplate`.
/// Caller owns both the outer slice and each name string.
pub fn extractPlaceholders(allocator: std.mem.Allocator, body: []const u8) scripts.ExpandError![][]u8 {
    try scripts.validateTemplate(allocator, body);
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |name| allocator.free(name);
        out.deinit(allocator);
    }
    var i: usize = 0;
    while (i + 1 < body.len) {
        if (body[i] == '{' and body[i + 1] == '{') {
            const close = std.mem.indexOfPos(u8, body, i + 2, "}}") orelse return error.UnterminatedPlaceholder;
            const name = body[i + 2 .. close];
            var seen = false;
            for (out.items) |existing| {
                if (std.mem.eql(u8, existing, name)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) {
                const owned = allocator.dupe(u8, name) catch return error.OutOfMemory;
                out.append(allocator, owned) catch {
                    allocator.free(owned);
                    return error.OutOfMemory;
                };
            }
            i = close + 2;
        } else {
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

/// Expands `body` with single-quoted parameter values and builds the exact
/// `bash -c` execution command, `bash -n -c` syntax-check command, and
/// secret-redacted display/audit command.
pub fn buildScriptCommand(
    allocator: std.mem.Allocator,
    body: []const u8,
    params: []const scripts.RunVar,
    missing_out: ?*[]const u8,
) scripts.ExpandError!PreparedScriptCommand {
    var exp = try scripts.expandTemplate(allocator, body, params, missing_out);
    errdefer exp.deinit(allocator);

    const exec_cmd = scripts.execString(allocator, exp.command) catch return error.OutOfMemory;
    errdefer allocator.free(exec_cmd);
    const check_cmd = scripts.checkString(allocator, exp.command) catch return error.OutOfMemory;
    errdefer allocator.free(check_cmd);
    const redacted_cmd = scripts.execString(allocator, exp.redacted) catch return error.OutOfMemory;
    errdefer allocator.free(redacted_cmd);

    // Transfer ownership of exp's slices into PreparedScriptCommand.
    const result = PreparedScriptCommand{
        .expanded = exp.command,
        .exec_command = exec_cmd,
        .check_command = check_cmd,
        .redacted_body = exp.redacted,
        .redacted_command = redacted_cmd,
        .names = exp.names,
        .secrets = exp.secrets,
    };
    return result;
}

// --- broadcast job planner & per-target result tracker ---------------------

pub const TargetStatus = enum(u8) {
    pending,
    checking,
    running,
    ok,
    failed,
    canceled,
    skipped,

    pub fn isTerminal(self: TargetStatus) bool {
        return switch (self) {
            .ok, .failed, .canceled, .skipped => true,
            .pending, .checking, .running => false,
        };
    }

    pub fn label(self: TargetStatus) []const u8 {
        return @tagName(self);
    }

    pub fn toCoreStatus(self: TargetStatus) broadcast.Status {
        return switch (self) {
            .pending => .queued,
            .checking => .checking,
            .running => .running,
            .ok => .done,
            .failed => .failed,
            .canceled => .canceled,
            .skipped => .skipped,
        };
    }

    pub fn fromCoreStatus(status: broadcast.Status) TargetStatus {
        return switch (status) {
            .queued => .pending,
            .checking => .checking,
            .running => .running,
            .done => .ok,
            .failed => .failed,
            .canceled => .canceled,
            .skipped => .skipped,
        };
    }
};

pub const BroadcastTargetSpec = struct {
    server_id: []const u8,
    server_name: []const u8 = "",
};

pub const TargetResult = struct {
    server_id: []u8,
    server_name: []u8,
    status: TargetStatus = .pending,
    exit_code: ?i32 = null,
    stdout: std.ArrayList(u8) = .empty,
    stderr: std.ArrayList(u8) = .empty,
    stdout_truncated: bool = false,
    stderr_truncated: bool = false,
    error_text: []u8 = &.{},
    started_at_ms: ?i64 = null,
    finished_at_ms: ?i64 = null,

    pub fn deinit(self: *TargetResult, allocator: std.mem.Allocator) void {
        allocator.free(self.server_id);
        allocator.free(self.server_name);
        self.stdout.deinit(allocator);
        self.stderr.deinit(allocator);
        if (self.error_text.len > 0) allocator.free(self.error_text);
        self.* = undefined;
    }

    fn setErrorText(self: *TargetResult, allocator: std.mem.Allocator, text: []const u8) !void {
        if (self.error_text.len > 0) {
            allocator.free(self.error_text);
            self.error_text = &.{};
        }
        if (text.len > 0) {
            self.error_text = try allocator.dupe(u8, text);
        }
    }
};

pub const BroadcastSummary = struct {
    total: usize = 0,
    pending: usize = 0,
    checking: usize = 0,
    running: usize = 0,
    ok: usize = 0,
    failed: usize = 0,
    canceled: usize = 0,
    skipped: usize = 0,
    all_terminal: bool = true,
};

fn maskStringList(allocator: std.mem.Allocator, text: []const u8, secrets: []const []const u8) ![]u8 {
    if (secrets.len == 0 or text.len == 0) return allocator.dupe(u8, text);
    var vals: std.ArrayList(deploy.SecretValue) = .empty;
    defer vals.deinit(allocator);
    for (secrets) |s| {
        if (s.len > 0) try vals.append(allocator, .{ .name = "", .value = s });
    }
    if (vals.items.len == 0) return allocator.dupe(u8, text);
    return deploy.maskSecrets(allocator, text, vals.items);
}

fn appendBounded(
    allocator: std.mem.Allocator,
    dest: *std.ArrayList(u8),
    truncated: *bool,
    data: []const u8,
) !void {
    if (data.len == 0 or truncated.*) return;
    const room = max_target_output_bytes -| dest.items.len;
    if (room == 0) {
        truncated.* = true;
        return;
    }
    if (data.len >= room) {
        try dest.appendSlice(allocator, data[0..room]);
        truncated.* = true;
    } else {
        try dest.appendSlice(allocator, data);
    }
}

/// One multi-server broadcast execution job with concurrency gating,
/// masked stdout/stderr capture, exit codes, and cancellation.
pub const BroadcastJob = struct {
    id: u32,
    script_id: []u8,
    script_name: []u8,
    exec_command: []u8,
    check_command: []u8,
    redacted_command: []u8,
    secrets: [][]const u8 = &.{},
    max_concurrent: usize = broadcast.max_concurrent,
    canceled: bool = false,
    created_at_ms: i64 = 0,
    targets: []TargetResult = &.{},

    pub fn deinit(self: *BroadcastJob, allocator: std.mem.Allocator) void {
        allocator.free(self.script_id);
        allocator.free(self.script_name);
        std.crypto.secureZero(u8, self.exec_command);
        std.crypto.secureZero(u8, self.check_command);
        allocator.free(self.exec_command);
        allocator.free(self.check_command);
        allocator.free(self.redacted_command);
        if (self.secrets.len > 0) {
            for (self.secrets) |s| {
                std.crypto.secureZero(u8, @constCast(s));
                allocator.free(s);
            }
            allocator.free(self.secrets);
        }
        for (self.targets) |*t| t.deinit(allocator);
        if (self.targets.len > 0) allocator.free(self.targets);
        self.* = undefined;
    }

    pub fn findTarget(self: *BroadcastJob, server_id: []const u8) ?*TargetResult {
        for (self.targets) |*t| {
            if (std.mem.eql(u8, t.server_id, server_id)) return t;
        }
        return null;
    }

    pub fn findTargetConst(self: *const BroadcastJob, server_id: []const u8) ?*const TargetResult {
        for (self.targets) |*t| {
            if (std.mem.eql(u8, t.server_id, server_id)) return t;
        }
        return null;
    }

    /// Number of targets currently occupying a concurrency slot (`checking` or `running`).
    pub fn inFlightCount(self: *const BroadcastJob) usize {
        var count: usize = 0;
        for (self.targets) |*t| {
            if (t.status == .checking or t.status == .running) count += 1;
        }
        return count;
    }

    /// Returns the next pending target that can start without exceeding `max_concurrent`.
    pub fn nextRunnableTarget(self: *BroadcastJob) ?*TargetResult {
        if (self.canceled) return null;
        if (self.inFlightCount() >= self.max_concurrent) return null;
        for (self.targets) |*t| {
            if (t.status == .pending) return t;
        }
        return null;
    }

    pub fn markChecking(self: *BroadcastJob, server_id: []const u8, now_ms: i64) bool {
        if (self.canceled) return false;
        const target = self.findTarget(server_id) orelse return false;
        if (target.status != .pending) return false;
        target.status = .checking;
        if (target.started_at_ms == null) target.started_at_ms = now_ms;
        return true;
    }

    pub fn markRunning(self: *BroadcastJob, server_id: []const u8, now_ms: i64) bool {
        if (self.canceled) return false;
        const target = self.findTarget(server_id) orelse return false;
        if (target.status != .pending and target.status != .checking) return false;
        target.status = .running;
        if (target.started_at_ms == null) target.started_at_ms = now_ms;
        return true;
    }

    pub fn appendStdout(self: *BroadcastJob, allocator: std.mem.Allocator, server_id: []const u8, chunk: []const u8) !void {
        const target = self.findTarget(server_id) orelse return error.TargetNotFound;
        const masked = try maskStringList(allocator, chunk, self.secrets);
        defer allocator.free(masked);
        try appendBounded(allocator, &target.stdout, &target.stdout_truncated, masked);
    }

    pub fn appendStderr(self: *BroadcastJob, allocator: std.mem.Allocator, server_id: []const u8, chunk: []const u8) !void {
        const target = self.findTarget(server_id) orelse return error.TargetNotFound;
        const masked = try maskStringList(allocator, chunk, self.secrets);
        defer allocator.free(masked);
        try appendBounded(allocator, &target.stderr, &target.stderr_truncated, masked);
    }

    /// Marks a target terminal with an exit code (`0` + empty error => `.ok`, otherwise `.failed`).
    pub fn completeTarget(
        self: *BroadcastJob,
        allocator: std.mem.Allocator,
        server_id: []const u8,
        exit_code: i32,
        error_text: []const u8,
        now_ms: i64,
    ) !bool {
        const target = self.findTarget(server_id) orelse return false;
        if (target.status.isTerminal()) return false;
        target.exit_code = exit_code;
        target.finished_at_ms = now_ms;
        if (error_text.len > 0) {
            const masked = try maskStringList(allocator, error_text, self.secrets);
            defer allocator.free(masked);
            try target.setErrorText(allocator, masked);
            target.status = .failed;
        } else if (exit_code == 0) {
            target.status = .ok;
        } else {
            target.status = .failed;
        }
        return true;
    }

    /// Marks a target `.failed` (with optional exit code, e.g. syntax check or transport error).
    pub fn failTarget(
        self: *BroadcastJob,
        allocator: std.mem.Allocator,
        server_id: []const u8,
        exit_code: ?i32,
        error_text: []const u8,
        now_ms: i64,
    ) !bool {
        const target = self.findTarget(server_id) orelse return false;
        if (target.status.isTerminal()) return false;
        target.exit_code = exit_code;
        target.finished_at_ms = now_ms;
        const masked = try maskStringList(allocator, error_text, self.secrets);
        defer allocator.free(masked);
        try target.setErrorText(allocator, masked);
        target.status = .failed;
        return true;
    }

    /// Marks a target `.skipped` (e.g. offline/unreachable when the broadcast began).
    pub fn skipTarget(
        self: *BroadcastJob,
        allocator: std.mem.Allocator,
        server_id: []const u8,
        reason: []const u8,
        now_ms: i64,
    ) !bool {
        const target = self.findTarget(server_id) orelse return false;
        if (target.status.isTerminal()) return false;
        target.finished_at_ms = now_ms;
        try target.setErrorText(allocator, reason);
        target.status = .skipped;
        return true;
    }

    /// Cancels a single non-terminal target.
    pub fn cancelTarget(self: *BroadcastJob, allocator: std.mem.Allocator, server_id: []const u8, now_ms: i64) !bool {
        const target = self.findTarget(server_id) orelse return false;
        if (target.status.isTerminal()) return false;
        const was_active = target.status == .checking or target.status == .running;
        target.status = .canceled;
        target.finished_at_ms = now_ms;
        if (was_active) {
            try target.setErrorText(allocator, "cancel requested");
        }
        return true;
    }

    /// Cancels all non-terminal targets while preserving already-terminal results.
    /// Returns the number of targets transitioned to `.canceled`.
    pub fn cancelAll(self: *BroadcastJob, allocator: std.mem.Allocator, now_ms: i64) !usize {
        self.canceled = true;
        var count: usize = 0;
        for (self.targets) |*t| {
            if (t.status.isTerminal()) continue;
            const was_active = t.status == .checking or t.status == .running;
            t.status = .canceled;
            t.finished_at_ms = now_ms;
            if (was_active) {
                try t.setErrorText(allocator, "cancel requested");
            }
            count += 1;
        }
        return count;
    }

    pub fn summary(self: *const BroadcastJob) BroadcastSummary {
        var s = BroadcastSummary{ .total = self.targets.len, .all_terminal = true };
        for (self.targets) |*t| {
            switch (t.status) {
                .pending => {
                    s.pending += 1;
                    s.all_terminal = false;
                },
                .checking => {
                    s.checking += 1;
                    s.all_terminal = false;
                },
                .running => {
                    s.running += 1;
                    s.all_terminal = false;
                },
                .ok => s.ok += 1,
                .failed => s.failed += 1,
                .canceled => s.canceled += 1,
                .skipped => s.skipped += 1,
            }
        }
        return s;
    }
};

pub const BroadcastError = error{
    NoServers,
    TooManyServers,
    TooManyActiveRuns,
    TooManyPreviews,
    PreviewNotFound,
    PreviewExpired,
    JobNotFound,
    OutOfMemory,
} || scripts.ExpandError;

/// Orchestrates two-phase broadcast previews (`core.broadcast.Previews`),
/// core run accounting (`core.broadcast.Runs`), and rich per-target result
/// tracking (`BroadcastJob`).
pub const BroadcastManager = struct {
    allocator: std.mem.Allocator,
    previews: broadcast.Previews,
    runs: broadcast.Runs,
    jobs: std.ArrayList(BroadcastJob) = .empty,

    pub fn init(allocator: std.mem.Allocator) BroadcastManager {
        return .{
            .allocator = allocator,
            .previews = .{ .allocator = allocator },
            .runs = .{ .allocator = allocator },
        };
    }

    pub fn deinit(self: *BroadcastManager) void {
        self.previews.deinit();
        self.runs.deinit();
        for (self.jobs.items) |*job| job.deinit(self.allocator);
        self.jobs.deinit(self.allocator);
    }

    /// Phase 1: validates & expands the script, deduplicates targets, and
    /// freezes a short-lived preview in `core.broadcast.Previews`.
    pub fn prepare(
        self: *BroadcastManager,
        io: std.Io,
        script_id: []const u8,
        script_name: []const u8,
        body: []const u8,
        params: []const scripts.RunVar,
        targets: []const BroadcastTargetSpec,
        destructive: bool,
        missing_out: ?*[]const u8,
    ) BroadcastError!u32 {
        var prepared = try buildScriptCommand(self.allocator, body, params, missing_out);
        defer prepared.deinit(self.allocator);

        var deduped_ids: std.ArrayList([]const u8) = .empty;
        defer deduped_ids.deinit(self.allocator);
        for (targets) |t| {
            if (t.server_id.len == 0) continue;
            var seen = false;
            for (deduped_ids.items) |existing| {
                if (std.mem.eql(u8, existing, t.server_id)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) try deduped_ids.append(self.allocator, t.server_id);
        }
        if (deduped_ids.items.len == 0) return error.NoServers;
        if (deduped_ids.items.len > broadcast.max_servers_per_broadcast) return error.TooManyServers;

        const now = nowNs(io);
        var preview = try broadcast.previewInit(
            self.allocator,
            script_id,
            script_name,
            prepared.exec_command,
            prepared.check_command,
            prepared.redacted_command,
            prepared.secrets,
            prepared.names,
            deduped_ids.items,
            destructive,
            now,
        );
        errdefer preview.deinit(self.allocator);

        self.previews.lock();
        defer self.previews.unlock();
        self.previews.expire(now);
        return self.previews.add(preview) catch |err| switch (err) {
            error.TooManyPreviews => return error.TooManyPreviews,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    pub fn getPreview(self: *BroadcastManager, preview_id: u32) ?*const broadcast.Preview {
        self.previews.lock();
        defer self.previews.unlock();
        return self.previews.get(preview_id);
    }

    pub fn cancelPreview(self: *BroadcastManager, preview_id: u32) bool {
        self.previews.lock();
        defer self.previews.unlock();
        return self.previews.remove(preview_id);
    }

    /// Phase 2: commits a prepared preview verbatim into `core.broadcast.Runs`
    /// and a tracked `BroadcastJob`. `display_names` may optionally supply
    /// friendly server labels matching preview server ids.
    pub fn commit(
        self: *BroadcastManager,
        io: std.Io,
        preview_id: u32,
        display_names: []const BroadcastTargetSpec,
    ) BroadcastError!u32 {
        const now_ns = nowNs(io);
        const now_ms = @as(i64, @intCast(@divTrunc(now_ns, std.time.ns_per_ms)));

        self.previews.lock();
        defer self.previews.unlock();
        const prev = self.previews.get(preview_id) orelse return error.PreviewNotFound;
        if (now_ns - prev.created_ns >= broadcast.preview_ttl_ns) {
            _ = self.previews.remove(preview_id);
            return error.PreviewExpired;
        }

        self.runs.lock();
        defer self.runs.unlock();
        if (self.runs.activeCount() >= broadcast.max_active_runs) return error.TooManyActiveRuns;

        const run_id = self.runs.start(
            prev.script_id,
            prev.script_name,
            prev.command,
            prev.check_command,
            prev.redacted_command,
            prev.secrets,
            prev.servers,
        ) catch |err| switch (err) {
            error.NoServers => return error.NoServers,
            error.OutOfMemory => return error.OutOfMemory,
        };

        var job = BroadcastJob{
            .id = run_id,
            .script_id = try self.allocator.dupe(u8, prev.script_id),
            .script_name = try self.allocator.dupe(u8, prev.script_name),
            .exec_command = try self.allocator.dupe(u8, prev.command),
            .check_command = try self.allocator.dupe(u8, prev.check_command),
            .redacted_command = try self.allocator.dupe(u8, prev.redacted_command),
            .created_at_ms = now_ms,
        };
        errdefer job.deinit(self.allocator);

        if (prev.secrets.len > 0) {
            const secret_buf = try self.allocator.alloc([]const u8, prev.secrets.len);
            var copied: usize = 0;
            errdefer {
                for (secret_buf[0..copied]) |s| self.allocator.free(s);
                self.allocator.free(secret_buf);
            }
            for (prev.secrets, 0..) |s, i| {
                secret_buf[i] = try self.allocator.dupe(u8, s);
                copied += 1;
            }
            job.secrets = secret_buf;
        }

        const target_buf = try self.allocator.alloc(TargetResult, prev.servers.len);
        var built: usize = 0;
        errdefer {
            for (target_buf[0..built]) |*t| t.deinit(self.allocator);
            self.allocator.free(target_buf);
        }
        for (prev.servers, 0..) |sid, i| {
            var friendly: []const u8 = sid;
            for (display_names) |spec| {
                if (std.mem.eql(u8, spec.server_id, sid) and spec.server_name.len > 0) {
                    friendly = spec.server_name;
                    break;
                }
            }
            target_buf[i] = .{
                .server_id = try self.allocator.dupe(u8, sid),
                .server_name = try self.allocator.dupe(u8, friendly),
            };
            built += 1;
        }
        job.targets = target_buf;

        try self.jobs.append(self.allocator, job);
        _ = self.previews.remove(preview_id);
        return run_id;
    }

    /// Convenience one-step planner (prepare + commit) when no separate confirmation
    /// round-trip is needed.
    pub fn planDirect(
        self: *BroadcastManager,
        io: std.Io,
        script_id: []const u8,
        script_name: []const u8,
        body: []const u8,
        params: []const scripts.RunVar,
        targets: []const BroadcastTargetSpec,
        missing_out: ?*[]const u8,
    ) BroadcastError!u32 {
        const preview_id = try self.prepare(io, script_id, script_name, body, params, targets, false, missing_out);
        errdefer _ = self.cancelPreview(preview_id);
        return self.commit(io, preview_id, targets);
    }

    pub fn getJob(self: *BroadcastManager, job_id: u32) ?*BroadcastJob {
        for (self.jobs.items) |*job| {
            if (job.id == job_id) return job;
        }
        return null;
    }

    /// Mirrors a `BroadcastJob`'s current target statuses back into the underlying
    /// `core.broadcast.Runs` record and evicts excess completed core runs.
    pub fn syncCoreRun(self: *BroadcastManager, job_id: u32) void {
        const job = self.getJob(job_id) orelse return;
        self.runs.lock();
        defer self.runs.unlock();
        const run = self.runs.get(job_id) orelse return;
        run.canceled = job.canceled;
        run.running = job.inFlightCount();
        for (job.targets) |*t| {
            if (run.findServer(t.server_id)) |s| {
                s.status = t.status.toCoreStatus();
                s.exit = t.exit_code;
            }
        }
        run.finished = run.allTerminal();
        self.runs.evictFinished();
    }

    /// Cancels a job and synchronizes its core run record.
    pub fn cancelJob(self: *BroadcastManager, io: std.Io, job_id: u32) !usize {
        const job = self.getJob(job_id) orelse return error.JobNotFound;
        const canceled_count = try job.cancelAll(self.allocator, nowMs(io));
        self.syncCoreRun(job_id);
        return canceled_count;
    }

    pub fn activeJobCount(self: *const BroadcastManager) usize {
        var active: usize = 0;
        for (self.jobs.items) |*job| {
            if (!job.summary().all_terminal) active += 1;
        }
        return active;
    }
};

// --- deployment profile store (`deployments.json`) & history ---------------

pub const ProfileList = struct {
    items: []deploy.App = &.{},
    quarantined: ?[]u8 = null,

    pub fn deinit(self: *ProfileList, allocator: std.mem.Allocator) void {
        for (self.items) |*app| deploy.deinit(allocator, app);
        if (self.items.len > 0) allocator.free(self.items);
        if (self.quarantined) |q| allocator.free(q);
        self.* = .{};
    }
};

pub const HistoryList = struct {
    items: []deploy.HistoryRecord = &.{},

    pub fn deinit(self: *HistoryList, allocator: std.mem.Allocator) void {
        for (self.items) |*r| freeHistoryRecord(allocator, r);
        if (self.items.len > 0) allocator.free(self.items);
        self.* = .{};
    }
};

fn freeHistoryRecord(allocator: std.mem.Allocator, r: *deploy.HistoryRecord) void {
    allocator.free(r.server_id);
    allocator.free(r.app_id);
    allocator.free(r.action);
    allocator.free(r.commit);
    for (r.steps) |*s| allocator.free(s.@"error");
    if (r.steps.len > 0) allocator.free(r.steps);
    allocator.free(r.output);
}

fn cloneHistoryRecord(allocator: std.mem.Allocator, rec: deploy.HistoryRecord) !deploy.HistoryRecord {
    var out = deploy.HistoryRecord{
        .id = rec.id,
        .server_id = try allocator.dupe(u8, rec.server_id),
        .app_id = try allocator.dupe(u8, rec.app_id),
        .status = rec.status,
        .action = try allocator.dupe(u8, rec.action),
        .commit = try allocator.dupe(u8, rec.commit),
        .started_at_ms = rec.started_at_ms,
        .finished_at_ms = rec.finished_at_ms,
        .output = try allocator.dupe(u8, rec.output),
        .truncated = rec.truncated,
    };
    errdefer freeHistoryRecord(allocator, &out);
    if (rec.steps.len > 0) {
        const steps = try allocator.alloc(deploy.HistoryStep, rec.steps.len);
        var built: usize = 0;
        errdefer {
            for (steps[0..built]) |*s| allocator.free(s.@"error");
            allocator.free(steps);
        }
        for (rec.steps, 0..) |s, i| {
            steps[i] = .{
                .id = s.id,
                .state = s.state,
                .exit = s.exit,
                .@"error" = try allocator.dupe(u8, s.@"error"),
            };
            built += 1;
        }
        out.steps = steps;
    }
    return out;
}

/// Persistent deployment profile store (`deployments.json`) + masked run history
/// (`deploy_runs.json`), wrapping `core.deploy.AppStore` and `core.deploy.HistoryStore`.
pub const DeploymentStore = struct {
    allocator: std.mem.Allocator,
    app_store: deploy.AppStore,
    history_store: deploy.HistoryStore,

    pub fn init(allocator: std.mem.Allocator, profiles_path: []const u8, history_path: []const u8) DeploymentStore {
        return .{
            .allocator = allocator,
            .app_store = .{ .allocator = allocator, .path = profiles_path },
            .history_store = .{ .allocator = allocator, .path = history_path },
        };
    }

    /// Lists saved deployment profiles (optionally filtered to one `server_id`).
    pub fn listProfiles(self: *DeploymentStore, io: std.Io, server_id_filter: ?[]const u8) !ProfileList {
        var loaded = try self.app_store.loadParsed(io);
        defer loaded.deinit(self.allocator);

        var out: std.ArrayList(deploy.App) = .empty;
        errdefer {
            for (out.items) |*a| deploy.deinit(self.allocator, a);
            out.deinit(self.allocator);
        }
        for (loaded.parsed.value) |app| {
            if (server_id_filter) |sid| {
                if (!std.mem.eql(u8, app.server_id, sid)) continue;
            }
            try out.append(self.allocator, try deploy.clone(self.allocator, app));
        }
        const quarantined = if (loaded.quarantined) |q| try self.allocator.dupe(u8, q) else null;
        return .{
            .items = try out.toOwnedSlice(self.allocator),
            .quarantined = quarantined,
        };
    }

    pub fn getProfile(self: *DeploymentStore, io: std.Io, id: []const u8) deploy.SaveError!?deploy.App {
        return self.app_store.find(io, id);
    }

    /// Creates or updates a deployment profile. Generates an id when `input.id` is absent/empty.
    pub fn saveProfile(self: *DeploymentStore, io: std.Io, input: deploy.AppInput) deploy.SaveError!deploy.App {
        const now_ns = nowNs(io);
        const now_ms = @as(i64, @intCast(@divTrunc(now_ns, std.time.ns_per_ms)));
        var generated_id: ?[]const u8 = null;
        defer if (generated_id) |id| self.allocator.free(id);

        var effective = input;
        if (effective.id == null or effective.id.?.len == 0) {
            generated_id = try servers.makeId(self.allocator, now_ns);
            effective.id = generated_id;
        }
        return self.app_store.saveApp(io, effective, now_ms);
    }

    pub fn deleteProfile(self: *DeploymentStore, io: std.Io, id: []const u8) deploy.SaveError!bool {
        return self.app_store.delete(io, id);
    }

    pub fn setSecretPresence(
        self: *DeploymentStore,
        io: std.Io,
        id: []const u8,
        names: []const []const u8,
        present: bool,
    ) deploy.SaveError!deploy.App {
        return self.app_store.setSecretPresence(io, id, names, present, nowMs(io));
    }

    pub fn recordRunHistory(self: *DeploymentStore, io: std.Io, run: *deploy.Run) void {
        self.history_store.append(io, run, nowMs(io));
    }

    pub fn listHistory(self: *DeploymentStore, io: std.Io, app_id_filter: ?[]const u8) !HistoryList {
        var loaded = try self.history_store.loadParsed(io);
        defer loaded.deinit(self.allocator);

        var out: std.ArrayList(deploy.HistoryRecord) = .empty;
        errdefer {
            for (out.items) |*r| freeHistoryRecord(self.allocator, r);
            out.deinit(self.allocator);
        }
        for (loaded.parsed.value) |rec| {
            if (app_id_filter) |aid| {
                if (!std.mem.eql(u8, rec.app_id, aid)) continue;
            }
            try out.append(self.allocator, try cloneHistoryRecord(self.allocator, rec));
        }
        return .{ .items = try out.toOwnedSlice(self.allocator) };
    }
};

// --- preflight check command generation & result parsing -------------------

pub const PreflightCheckCommands = struct {
    ids: [preflight.probe_count]preflight.ProbeId = .{ .system, .tools, .repo, .ports, .runtime },
    commands: [preflight.probe_count][]u8,

    pub fn deinit(self: *PreflightCheckCommands, allocator: std.mem.Allocator) void {
        for (self.commands) |cmd| allocator.free(cmd);
        self.* = undefined;
    }
};

/// Generates the five read-only preflight probe commands (`system`, `tools`,
/// `repo`, `ports`, `runtime`) for a deployment profile.
pub fn generatePreflightCommands(allocator: std.mem.Allocator, app: *const deploy.App) !PreflightCheckCommands {
    const cmds = try preflight.buildProbes(allocator, app);
    return .{ .commands = cmds };
}

pub const PreflightSummary = struct {
    status: preflight.Status,
    action: []const u8,
    blocker_count: usize,
    warning_count: usize,
    approval_count: usize,
    step_count: usize,
    ready_to_deploy: bool,
    target_fingerprint: u64,
};

/// Stateful preflight coordinator wrapping `core.preflight.Preflight`.
/// Feeds probe outputs into the matching parsers and derives blockers,
/// warnings, approvals, and the frozen mutation plan.
pub const PreflightSession = struct {
    record: preflight.Preflight,
    probe_completed: [preflight.probe_count]bool = .{ false, false, false, false, false },
    probe_exit_codes: [preflight.probe_count]?i32 = .{ null, null, null, null, null },

    pub fn init(allocator: std.mem.Allocator, io: std.Io, id: u32, app: *const deploy.App) !PreflightSession {
        const now_ms = nowMs(io);
        var cloned_app = try deploy.clone(allocator, app.*);
        errdefer deploy.deinit(allocator, &cloned_app);

        const server_id = try allocator.dupe(u8, app.server_id);
        errdefer allocator.free(server_id);
        const app_id = try allocator.dupe(u8, app.id);

        return .{
            .record = .{
                .id = id,
                .server_id = server_id,
                .app_id = app_id,
                .app = cloned_app,
                .app_revision = app.revision,
                .created_at_ms = now_ms,
                .expires_at_ms = now_ms + preflight.preflight_ttl_ms,
            },
        };
    }

    pub fn deinit(self: *PreflightSession, allocator: std.mem.Allocator) void {
        self.record.deinit(allocator);
        self.* = undefined;
    }

    /// Records the raw output of one probe and parses it into `self.record.facts`.
    pub fn recordProbeOutput(
        self: *PreflightSession,
        allocator: std.mem.Allocator,
        probe_id: preflight.ProbeId,
        exit_code: i32,
        output: []const u8,
    ) !void {
        const idx = @intFromEnum(probe_id);
        if (self.record.outputs[idx].len > 0) {
            allocator.free(self.record.outputs[idx]);
            self.record.outputs[idx] = &.{};
        }
        const cap = @min(output.len, preflight.max_probe_output);
        if (cap < output.len) self.record.output_truncated = true;
        self.record.outputs[idx] = try allocator.dupe(u8, output[0..cap]);
        self.probe_exit_codes[idx] = exit_code;
        self.probe_completed[idx] = true;

        switch (probe_id) {
            .system => {
                freeSystemFacts(allocator, &self.record.facts);
                try preflight.parseSystem(allocator, self.record.outputs[idx], &self.record.facts);
            },
            .tools => {
                freeToolFacts(allocator, &self.record.facts);
                try preflight.parseTools(allocator, self.record.outputs[idx], &self.record.facts);
            },
            .repo => {
                freeRepoFacts(allocator, &self.record.facts);
                try preflight.parseRepo(allocator, self.record.outputs[idx], &self.record.facts);
            },
            .ports => {
                freePortFacts(allocator, &self.record.facts);
                try preflight.parsePorts(allocator, self.record.outputs[idx], &self.record.facts);
            },
            .runtime => {
                freeRuntimeFacts(allocator, &self.record.facts);
                try preflight.parseRuntime(allocator, self.record.outputs[idx], &self.record.facts);
            },
        }
    }

    pub fn allProbesCompleted(self: *const PreflightSession) bool {
        for (self.probe_completed) |done| {
            if (!done) return false;
        }
        return true;
    }

    /// Derives blockers, warnings, approvals, config previews, and the frozen plan.
    pub fn finalize(self: *PreflightSession, allocator: std.mem.Allocator) !PreflightSummary {
        try preflight.derive(allocator, &self.record);
        return self.summary();
    }

    pub fn summary(self: *const PreflightSession) PreflightSummary {
        return .{
            .status = self.record.status,
            .action = self.record.action,
            .blocker_count = self.record.blockers.items.len,
            .warning_count = self.record.warnings.items.len,
            .approval_count = self.record.approvals.items.len,
            .step_count = self.record.steps.items.len,
            .ready_to_deploy = self.record.status == .ready and self.record.blockers.items.len == 0,
            .target_fingerprint = self.record.target_fingerprint,
        };
    }

    pub fn isExpired(self: *const PreflightSession, now_ms: i64) bool {
        return now_ms >= self.record.expires_at_ms;
    }
};

fn freeField(allocator: std.mem.Allocator, field: *[]const u8) void {
    if (field.len > 0) {
        allocator.free(field.*);
        field.* = "";
    }
}

fn freeSystemFacts(allocator: std.mem.Allocator, f: *preflight.Facts) void {
    freeField(allocator, &f.os_id);
    freeField(allocator, &f.os_version);
    freeField(allocator, &f.os_pretty);
    freeField(allocator, &f.arch);
    freeField(allocator, &f.libc);
    freeField(allocator, &f.uid);
    freeField(allocator, &f.user);
    freeField(allocator, &f.home);
    f.privilege = .unknown;
    f.disk_free_kb = 0;
}

fn freeToolFacts(allocator: std.mem.Allocator, f: *preflight.Facts) void {
    inline for (@typeInfo(preflight.Tools).@"struct".fields) |field| {
        const t = &@field(f.tools, field.name);
        freeField(allocator, &t.path);
        freeField(allocator, &t.version);
    }
}

fn freeRepoFacts(allocator: std.mem.Allocator, f: *preflight.Facts) void {
    f.repo.folder_exists = false;
    f.repo.is_git = false;
    f.repo.repo_accessible = false;
    f.repo.deploy_key_present = false;
    f.repo.known_hosts_present = false;
    freeField(allocator, &f.repo.origin);
    freeField(allocator, &f.repo.branch);
    freeField(allocator, &f.repo.dirty_files);
    freeField(allocator, &f.repo.head);
    freeField(allocator, &f.repo.remote_commit);
    freeField(allocator, &f.repo.scanned_host_keys);
    freeField(allocator, &f.repo.scanned_host_fingerprints);
    freeField(allocator, &f.repo.lockfiles);
    freeField(allocator, &f.repo.package_manager_field);
}

fn freePortFacts(allocator: std.mem.Allocator, f: *preflight.Facts) void {
    f.ports.app_port_in_use = false;
    f.ports.port_probe_ran = false;
    f.ports.nginx_site = "absent";
    f.ports.pm2_process_present = false;
    f.ports.http_listener = "unknown";
    f.ports.https_listener = "unknown";
    freeField(allocator, &f.ports.nginx_site_sha256);
    freeField(allocator, &f.ports.nginx_enabled);
    freeField(allocator, &f.ports.dns);
    freeField(allocator, &f.ports.local_addresses);
}

fn freeRuntimeFacts(allocator: std.mem.Allocator, f: *preflight.Facts) void {
    freeField(allocator, &f.node_version);
    freeField(allocator, &f.node_archive);
    freeField(allocator, &f.node_sha256);
    freeField(allocator, &f.node_url);
    freeField(allocator, &f.node_lts);
    freeField(allocator, &f.pm2_version);
    freeField(allocator, &f.pm2_integrity);
}

// --- deploy plan preview ---------------------------------------------------

pub const PreviewStep = struct {
    id: deploy.StepId,
    label: []u8,
    class: preflight.MutationClass,
    command: []u8,
    skipped: bool = false,
    skip_reason: []u8 = &.{},
    rollback_note: []u8 = &.{},

    pub fn deinit(self: *PreviewStep, allocator: std.mem.Allocator) void {
        allocator.free(self.label);
        allocator.free(self.command);
        if (self.skip_reason.len > 0) allocator.free(self.skip_reason);
        if (self.rollback_note.len > 0) allocator.free(self.rollback_note);
        self.* = undefined;
    }
};

pub const DeployPlanPreview = struct {
    app_id: []u8,
    app_name: []u8,
    action: []u8,
    ready: bool = false,
    steps: []PreviewStep = &.{},
    nginx_preview: []u8 = &.{},
    env_preview: []u8 = &.{},
    pm2_preview: []u8 = &.{},
    blockers: []preflight.Issue = &.{},
    warnings: []preflight.Issue = &.{},
    approvals: []preflight.Approval = &.{},

    pub fn deinit(self: *DeployPlanPreview, allocator: std.mem.Allocator) void {
        allocator.free(self.app_id);
        allocator.free(self.app_name);
        allocator.free(self.action);
        for (self.steps) |*s| s.deinit(allocator);
        if (self.steps.len > 0) allocator.free(self.steps);
        if (self.nginx_preview.len > 0) allocator.free(self.nginx_preview);
        if (self.env_preview.len > 0) allocator.free(self.env_preview);
        if (self.pm2_preview.len > 0) allocator.free(self.pm2_preview);
        for (self.blockers) |*b| b.deinit(allocator);
        if (self.blockers.len > 0) allocator.free(self.blockers);
        for (self.warnings) |*w| w.deinit(allocator);
        if (self.warnings.len > 0) allocator.free(self.warnings);
        for (self.approvals) |*a| a.deinit(allocator);
        if (self.approvals.len > 0) allocator.free(self.approvals);
        self.* = undefined;
    }
};

fn cloneIssues(allocator: std.mem.Allocator, src: []const preflight.Issue) ![]preflight.Issue {
    if (src.len == 0) return &.{};
    const buf = try allocator.alloc(preflight.Issue, src.len);
    var built: usize = 0;
    errdefer {
        for (buf[0..built]) |*item| item.deinit(allocator);
        allocator.free(buf);
    }
    for (src, 0..) |item, i| {
        buf[i] = .{
            .id = try allocator.dupe(u8, item.id),
            .message = try allocator.dupe(u8, item.message),
        };
        built += 1;
    }
    return buf;
}

fn cloneApprovals(allocator: std.mem.Allocator, src: []const preflight.Approval) ![]preflight.Approval {
    if (src.len == 0) return &.{};
    const buf = try allocator.alloc(preflight.Approval, src.len);
    var built: usize = 0;
    errdefer {
        for (buf[0..built]) |*item| item.deinit(allocator);
        allocator.free(buf);
    }
    for (src, 0..) |item, i| {
        buf[i] = .{
            .id = try allocator.dupe(u8, item.id),
            .label = try allocator.dupe(u8, item.label),
            .detail = try allocator.dupe(u8, item.detail),
        };
        built += 1;
    }
    return buf;
}

fn stepIdFromName(name: []const u8) deploy.StepId {
    if (std.mem.eql(u8, name, "clone")) return .clone;
    if (std.mem.eql(u8, name, "install")) return .install;
    if (std.mem.eql(u8, name, "build")) return .build;
    if (std.mem.eql(u8, name, "pm2")) return .pm2;
    if (std.mem.eql(u8, name, "nginx")) return .nginx;
    return .certbot;
}

/// Builds a UI-ready deployment plan preview from a finalized `PreflightSession`,
/// exposing the frozen commands, redacted config previews, blockers, warnings,
/// and required approvals.
pub fn previewFromPreflight(allocator: std.mem.Allocator, session: *const PreflightSession) !DeployPlanPreview {
    const p = &session.record;
    var out = DeployPlanPreview{
        .app_id = try allocator.dupe(u8, p.app.id),
        .app_name = try allocator.dupe(u8, p.app.name),
        .action = try allocator.dupe(u8, if (p.action.len > 0) p.action else "deploy"),
        .ready = p.status == .ready and p.blockers.items.len == 0,
    };
    errdefer out.deinit(allocator);

    if (p.steps.items.len > 0) {
        const buf = try allocator.alloc(PreviewStep, p.steps.items.len);
        var built: usize = 0;
        errdefer {
            for (buf[0..built]) |*s| s.deinit(allocator);
            allocator.free(buf);
        }
        for (p.steps.items, 0..) |step, i| {
            buf[i] = .{
                .id = stepIdFromName(step.id),
                .label = try allocator.dupe(u8, step.label),
                .class = step.class,
                .command = try allocator.dupe(u8, step.command),
                .skipped = step.skipped,
                .skip_reason = if (step.skip_reason.len > 0) try allocator.dupe(u8, step.skip_reason) else &.{},
                .rollback_note = if (step.rollback.len > 0) try allocator.dupe(u8, step.rollback) else &.{},
            };
            built += 1;
        }
        out.steps = buf;
    }

    if (p.nginx_preview.len > 0) out.nginx_preview = try allocator.dupe(u8, p.nginx_preview);
    if (p.env_preview.len > 0) out.env_preview = try allocator.dupe(u8, p.env_preview);
    if (p.pm2_preview.len > 0) out.pm2_preview = try allocator.dupe(u8, p.pm2_preview);
    out.blockers = try cloneIssues(allocator, p.blockers.items);
    out.warnings = try cloneIssues(allocator, p.warnings.items);
    out.approvals = try cloneApprovals(allocator, p.approvals.items);
    return out;
}

/// Builds an offline static deploy plan preview directly from a saved profile
/// (useful for inspecting planned steps and masked configs before SSH preflight).
pub fn previewFromProfile(allocator: std.mem.Allocator, app: *const deploy.App) !DeployPlanPreview {
    const plan = try deploy.buildPlan(allocator, app);
    defer {
        for (plan) |*s| s.deinit(allocator);
        allocator.free(plan);
    }

    var out = DeployPlanPreview{
        .app_id = try allocator.dupe(u8, app.id),
        .app_name = try allocator.dupe(u8, app.name),
        .action = try allocator.dupe(u8, "deploy"),
        .ready = false,
    };
    errdefer out.deinit(allocator);

    const classes = [_]preflight.MutationClass{ .files, .files, .files, .process, .service, .certificate };
    const skip_reasons = [_][]const u8{
        "",
        "no install step configured",
        "no build command configured",
        "static app — nginx serves files, no process",
        "",
        "SSL is disabled",
    };
    const rollback_notes = [_][]const u8{
        "git leaves the checkout untouched on a failed clone or non-fast-forward",
        "a failed frozen install leaves node_modules partial; the next run reinstalls",
        "a failed build leaves the running service and files untouched",
        "a failed startOrReload keeps the previous process generation",
        "the prior site file and enabled link are restored and nginx revalidated",
        "the backed-up Oars nginx config is restored and reloaded",
    };

    const steps = try allocator.alloc(PreviewStep, plan.len);
    var built: usize = 0;
    errdefer {
        for (steps[0..built]) |*s| s.deinit(allocator);
        allocator.free(steps);
    }
    for (plan, 0..) |ps, i| {
        const skipped = ps.command.len == 0;
        const idx = @intFromEnum(ps.id);
        steps[i] = .{
            .id = ps.id,
            .label = try allocator.dupe(u8, ps.label),
            .class = classes[idx],
            .command = try allocator.dupe(u8, ps.command),
            .skipped = skipped,
            .skip_reason = if (skipped and skip_reasons[idx].len > 0) try allocator.dupe(u8, skip_reasons[idx]) else &.{},
            .rollback_note = try allocator.dupe(u8, rollback_notes[idx]),
        };
        built += 1;
    }
    out.steps = steps;
    out.nginx_preview = try deploy.nginxConfig(allocator, app);

    var mask_secrets: std.ArrayList(deploy.SecretValue) = .empty;
    defer mask_secrets.deinit(allocator);
    var env_buf: std.ArrayList(u8) = .empty;
    defer env_buf.deinit(allocator);
    for (app.env_vars) |v| {
        if (v.secret) try mask_secrets.append(allocator, .{ .name = v.name, .value = "***" });
        try env_buf.appendSlice(allocator, v.name);
        try env_buf.append(allocator, '=');
        try env_buf.appendSlice(allocator, if (v.secret) "***" else v.value);
        try env_buf.append(allocator, '\n');
    }
    if (env_buf.items.len > 0) out.env_preview = try env_buf.toOwnedSlice(allocator);
    if (app.runtime.type == .node or app.runtime.type == .next) {
        out.pm2_preview = try deploy.ecosystemFile(allocator, app, mask_secrets.items);
    }
    return out;
}

// --- step execution command builder ----------------------------------------

/// A remote file that must be written via SFTP with `mode` before executing a deploy step.
pub const RemoteFileArtifact = struct {
    remote_path: []u8,
    content: []u8,
    mode: u32,
    sensitive: bool = false,

    pub fn deinit(self: *RemoteFileArtifact, allocator: std.mem.Allocator) void {
        if (self.sensitive and self.content.len > 0) {
            std.crypto.secureZero(u8, self.content);
        }
        allocator.free(self.remote_path);
        allocator.free(self.content);
        self.* = undefined;
    }
};

/// Everything an SSH worker needs to execute one deployment step safely:
/// pre-step SFTP artifacts, process-group-wrapped remote command, and verified cancel command.
pub const StepExecSpec = struct {
    step_id: deploy.StepId,
    label: []u8,
    skipped: bool = false,
    raw_command: []u8 = &.{},
    wrapped_command: []u8 = &.{},
    cancel_command: []u8 = &.{},
    cancel_token: []u8 = &.{},
    control_path: []u8 = &.{},
    artifacts: []RemoteFileArtifact = &.{},

    pub fn deinit(self: *StepExecSpec, allocator: std.mem.Allocator) void {
        allocator.free(self.label);
        if (self.raw_command.len > 0) allocator.free(self.raw_command);
        if (self.wrapped_command.len > 0) allocator.free(self.wrapped_command);
        if (self.cancel_command.len > 0) allocator.free(self.cancel_command);
        if (self.cancel_token.len > 0) {
            std.crypto.secureZero(u8, self.cancel_token);
            allocator.free(self.cancel_token);
        }
        if (self.control_path.len > 0) allocator.free(self.control_path);
        for (self.artifacts) |*a| a.deinit(allocator);
        if (self.artifacts.len > 0) allocator.free(self.artifacts);
        self.* = undefined;
    }
};

/// Builds the execution specification for a single deployment step:
///   - Generates required remote config artifacts (`.env` before install/build if not
///     already written, `.oars-pm2.json` before `pm2`, `.oars-nginx.<id>` before `nginx`)
///   - Wraps non-empty step commands with `deploy.wrapWithProcessGroup` using a fresh
///     cryptographically random cancel token
///   - Builds the matching verified `deploy.cancelCommand`
pub fn buildStepExecution(
    allocator: std.mem.Allocator,
    io: std.Io,
    app: *const deploy.App,
    step: *const deploy.PlanStep,
    secrets: []const deploy.SecretValue,
    node_interpreter: []const u8,
    env_already_written: bool,
) !StepExecSpec {
    var spec = StepExecSpec{
        .step_id = step.id,
        .label = try allocator.dupe(u8, step.label),
        .skipped = step.command.len == 0,
    };
    errdefer spec.deinit(allocator);

    if (spec.skipped) return spec;

    var artifacts: std.ArrayList(RemoteFileArtifact) = .empty;
    errdefer {
        for (artifacts.items) |*a| a.deinit(allocator);
        artifacts.deinit(allocator);
    }

    // `.env` is written once before install or build (whichever runs first).
    if (!env_already_written and (step.id == .install or step.id == .build) and app.env_vars.len > 0) {
        const env_path = try deploy.envFilePath(allocator, app.folder);
        errdefer allocator.free(env_path);
        const env_content = try deploy.envFile(allocator, app, secrets);
        errdefer allocator.free(env_content);
        try artifacts.append(allocator, .{
            .remote_path = env_path,
            .content = env_content,
            .mode = deploy.requiredMode(.env_file),
            .sensitive = true,
        });
    }

    switch (step.id) {
        .pm2 => {
            if (app.runtime.type == .node or app.runtime.type == .next) {
                const eco_path = try deploy.pm2EcosystemPath(allocator, app.folder);
                errdefer allocator.free(eco_path);
                const eco_content = if (node_interpreter.len > 0)
                    try deploy.ecosystemFileForInterpreter(allocator, app, secrets, node_interpreter)
                else
                    try deploy.ecosystemFile(allocator, app, secrets);
                errdefer allocator.free(eco_content);
                try artifacts.append(allocator, .{
                    .remote_path = eco_path,
                    .content = eco_content,
                    .mode = deploy.requiredMode(.pm2_ecosystem),
                    .sensitive = true,
                });
            }
        },
        .nginx => {
            const staged_path = try std.fmt.allocPrint(allocator, "{s}/.oars-nginx.{s}", .{ app.folder, app.id });
            errdefer allocator.free(staged_path);
            const nginx_content = try deploy.nginxConfig(allocator, app);
            errdefer allocator.free(nginx_content);
            try artifacts.append(allocator, .{
                .remote_path = staged_path,
                .content = nginx_content,
                .mode = deploy.requiredMode(.nginx_site),
                .sensitive = false,
            });
        },
        else => {},
    }

    spec.artifacts = try artifacts.toOwnedSlice(allocator);
    spec.raw_command = try allocator.dupe(u8, step.command);
    spec.cancel_token = try deploy.cancelToken(allocator, io);
    spec.control_path = try deploy.controlFilePath(allocator, spec.cancel_token);
    spec.wrapped_command = try deploy.wrapWithProcessGroup(allocator, step.command, spec.cancel_token, spec.control_path);
    spec.cancel_command = try deploy.cancelCommand(allocator, spec.control_path, spec.cancel_token);
    return spec;
}

// --- rollback state tracking -----------------------------------------------

pub const RollbackStatus = enum(u8) {
    idle,
    available,
    in_progress,
    succeeded,
    failed,
    not_needed,

    pub fn label(self: RollbackStatus) []const u8 {
        return @tagName(self);
    }
};

pub const RollbackActionStatus = enum(u8) {
    pending,
    running,
    ok,
    failed,
    skipped,
};

pub const RollbackAction = struct {
    id: []u8,
    label: []u8,
    command: []u8,
    status: RollbackActionStatus = .pending,
    exit_code: ?i32 = null,
    error_text: []u8 = &.{},

    pub fn deinit(self: *RollbackAction, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.label);
        allocator.free(self.command);
        if (self.error_text.len > 0) allocator.free(self.error_text);
        self.* = undefined;
    }
};

/// Tracks completed deployment steps and builds/tracks safe, shell-quoted
/// rollback actions whenever a step fails after mutations have begun.
pub const RollbackTracker = struct {
    app_id: []u8,
    folder: []u8,
    app_type: deploy.AppType,
    previous_commit: []u8,
    target_commit: []u8,
    had_previous_pm2: bool = false,
    had_previous_nginx: bool = false,
    status: RollbackStatus = .idle,
    failed_step: ?deploy.StepId = null,
    steps_completed: [6]bool = .{ false, false, false, false, false, false },
    actions: std.ArrayList(RollbackAction) = .empty,

    pub fn init(
        allocator: std.mem.Allocator,
        app: *const deploy.App,
        previous_commit: []const u8,
        target_commit: []const u8,
        had_previous_pm2: bool,
        had_previous_nginx: bool,
    ) !RollbackTracker {
        const app_id = try allocator.dupe(u8, app.id);
        errdefer allocator.free(app_id);
        const folder = try allocator.dupe(u8, app.folder);
        errdefer allocator.free(folder);
        const prev = try allocator.dupe(u8, previous_commit);
        errdefer allocator.free(prev);
        const target = try allocator.dupe(u8, target_commit);
        return .{
            .app_id = app_id,
            .folder = folder,
            .app_type = app.runtime.type,
            .previous_commit = prev,
            .target_commit = target,
            .had_previous_pm2 = had_previous_pm2,
            .had_previous_nginx = had_previous_nginx,
        };
    }

    pub fn initFromPreflight(allocator: std.mem.Allocator, session: *const PreflightSession) !RollbackTracker {
        const f = &session.record.facts;
        return init(
            allocator,
            &session.record.app,
            f.repo.head,
            f.repo.remote_commit,
            f.ports.pm2_process_present,
            std.mem.eql(u8, f.ports.nginx_site, "ours"),
        );
    }

    pub fn deinit(self: *RollbackTracker, allocator: std.mem.Allocator) void {
        allocator.free(self.app_id);
        allocator.free(self.folder);
        allocator.free(self.previous_commit);
        allocator.free(self.target_commit);
        for (self.actions.items) |*a| a.deinit(allocator);
        self.actions.deinit(allocator);
        self.* = undefined;
    }

    pub fn recordStepSuccess(self: *RollbackTracker, step: deploy.StepId) void {
        self.steps_completed[@intFromEnum(step)] = true;
    }

    fn appendAction(
        self: *RollbackTracker,
        allocator: std.mem.Allocator,
        id: []const u8,
        label: []const u8,
        command: []const u8,
    ) !void {
        const owned_id = try allocator.dupe(u8, id);
        errdefer allocator.free(owned_id);
        const owned_label = try allocator.dupe(u8, label);
        errdefer allocator.free(owned_label);
        const owned_cmd = try allocator.dupe(u8, command);
        errdefer allocator.free(owned_cmd);
        try self.actions.append(allocator, .{
            .id = owned_id,
            .label = owned_label,
            .command = owned_cmd,
        });
    }

    /// Records a failed deployment step and constructs the ordered list of safe
    /// remote rollback commands for any mutations that already landed.
    pub fn recordStepFailure(self: *RollbackTracker, allocator: std.mem.Allocator, step: deploy.StepId) !void {
        self.failed_step = step;
        for (self.actions.items) |*a| a.deinit(allocator);
        self.actions.clearRetainingCapacity();

        const q_folder = try shellquote.quote(allocator, self.folder);
        defer allocator.free(q_folder);

        // 1. Clean up any leftover staged nginx file if nginx failed or was attempted.
        if (step == .nginx or self.steps_completed[@intFromEnum(deploy.StepId.nginx)]) {
            const staged = try std.fmt.allocPrint(allocator, "{s}/.oars-nginx.{s}", .{ self.folder, self.app_id });
            defer allocator.free(staged);
            const q_staged = try shellquote.quote(allocator, staged);
            defer allocator.free(q_staged);
            const cmd = try std.fmt.allocPrint(allocator, "rm -f {s}", .{q_staged});
            defer allocator.free(cmd);
            try self.appendAction(allocator, "cleanup_staged_nginx", "Clean up staged Nginx file", cmd);
        }

        // 2. If certbot failed after nginx succeeded on a fresh install with no prior nginx site,
        //    offer disabling/removing the newly installed Oars-owned site and reloading nginx.
        if (step == .certbot and self.steps_completed[@intFromEnum(deploy.StepId.nginx)] and !self.had_previous_nginx) {
            const avail = try deploy.nginxAvailablePath(allocator, self.app_id);
            defer allocator.free(avail);
            const enabled = try deploy.nginxEnabledPath(allocator, self.app_id);
            defer allocator.free(enabled);
            const marker = try deploy.nginxOwnershipMarker(allocator, self.app_id);
            defer allocator.free(marker);
            const q_avail = try shellquote.quote(allocator, avail);
            defer allocator.free(q_avail);
            const q_enabled = try shellquote.quote(allocator, enabled);
            defer allocator.free(q_enabled);
            const q_marker = try shellquote.quote(allocator, marker);
            defer allocator.free(q_marker);
            const cmd = try std.fmt.allocPrint(
                allocator,
                "as_root() {{ if [ \"$(id -u)\" = 0 ]; then \"$@\"; else sudo -n \"$@\"; fi; }}; if [ -f {s} ] && head -n 1 {s} | grep -Fx -- {s} >/dev/null; then as_root rm -f {s} {s} && as_root nginx -t && as_root nginx -s reload; fi",
                .{ q_avail, q_avail, q_marker, q_enabled, q_avail },
            );
            defer allocator.free(cmd);
            try self.appendAction(allocator, "remove_new_nginx_site", "Remove newly added Nginx site", cmd);
        }

        // 3. If clone succeeded and there was a prior commit, check out the previous commit.
        if (self.steps_completed[@intFromEnum(deploy.StepId.clone)] and self.previous_commit.len > 0) {
            const q_prev = try shellquote.quote(allocator, self.previous_commit);
            defer allocator.free(q_prev);
            const cmd = try std.fmt.allocPrint(
                allocator,
                "git -C {s} checkout --detach {s}",
                .{ q_folder, q_prev },
            );
            defer allocator.free(cmd);
            try self.appendAction(allocator, "checkout_previous_commit", "Restore previous Git commit", cmd);
        }

        // 4. If PM2 was mutated on a node/next app, either reload the previous process
        //    or delete a newly started process that failed downstream.
        if ((self.app_type == .node or self.app_type == .next) and self.steps_completed[@intFromEnum(deploy.StepId.pm2)]) {
            const proc = try deploy.pm2ProcessName(allocator, self.app_id);
            defer allocator.free(proc);
            const q_proc = try shellquote.quote(allocator, proc);
            defer allocator.free(q_proc);
            if (self.had_previous_pm2) {
                const cmd = try std.fmt.allocPrint(allocator, "pm2 reload {s}", .{q_proc});
                defer allocator.free(cmd);
                try self.appendAction(allocator, "reload_previous_pm2", "Reload previous PM2 process", cmd);
            } else {
                const cmd = try std.fmt.allocPrint(allocator, "pm2 delete {s}", .{q_proc});
                defer allocator.free(cmd);
                try self.appendAction(allocator, "delete_new_pm2", "Stop newly created PM2 process", cmd);
            }
        }

        self.status = if (self.actions.items.len > 0) .available else .not_needed;
    }

    pub fn canRollback(self: *const RollbackTracker) bool {
        return self.status == .available or self.status == .in_progress;
    }

    pub fn nextPendingAction(self: *RollbackTracker) ?*RollbackAction {
        if (!self.canRollback()) return null;
        for (self.actions.items) |*a| {
            if (a.status == .pending) return a;
        }
        return null;
    }

    pub fn markActionRunning(self: *RollbackTracker, action_id: []const u8) bool {
        for (self.actions.items) |*a| {
            if (std.mem.eql(u8, a.id, action_id)) {
                if (a.status != .pending) return false;
                a.status = .running;
                self.status = .in_progress;
                return true;
            }
        }
        return false;
    }

    pub fn completeAction(
        self: *RollbackTracker,
        allocator: std.mem.Allocator,
        action_id: []const u8,
        exit_code: i32,
        error_text: []const u8,
    ) !bool {
        for (self.actions.items) |*a| {
            if (!std.mem.eql(u8, a.id, action_id)) continue;
            a.exit_code = exit_code;
            if (a.error_text.len > 0) {
                allocator.free(a.error_text);
                a.error_text = &.{};
            }
            if (error_text.len > 0) {
                a.error_text = try allocator.dupe(u8, error_text);
                a.status = .failed;
                self.status = .failed;
                return true;
            }
            if (exit_code == 0) {
                a.status = .ok;
                self.markSucceededIfComplete();
            } else {
                a.status = .failed;
                self.status = .failed;
            }
            return true;
        }
        return false;
    }

    pub fn markSucceededIfComplete(self: *RollbackTracker) void {
        if (self.actions.items.len == 0) return;
        for (self.actions.items) |*a| {
            if (a.status == .failed) {
                self.status = .failed;
                return;
            }
            if (a.status != .ok and a.status != .skipped) return;
        }
        self.status = .succeeded;
    }
};

// --- tests -----------------------------------------------------------------

const testing = std.testing;

fn testTempDir(io: std.Io, buf: []u8, tag: []const u8) ![]const u8 {
    const tmp = if (builtin.os.tag == .windows)
        "."
    else if (std.c.getenv("TMPDIR")) |value|
        std.mem.span(value)
    else
        "/tmp";
    const now: u64 = @intCast(@as(u128, @bitCast(nowNs(io))) & 0xffff_ffff_ffff_ffff);
    const dir = try std.fmt.bufPrint(buf, "{s}/oars-auto-{s}-{x}", .{ tmp, tag, now });
    try std.Io.Dir.cwd().createDirPath(io, dir);
    return dir;
}

fn sampleProfileInput(id: ?[]const u8) deploy.AppInput {
    return .{
        .id = id,
        .server_id = "srv-1",
        .name = "storefront",
        .environment = "production",
        .folder = "/home/deploy/storefront",
        .repo = .{
            .url = "https://example.com/acme/storefront.git",
            .transport = "https",
            .branch = "main",
        },
        .runtime = .{
            .node_version = "24",
            .type = "next",
            .package_manager = "npm",
            .install = "",
            .build = "npm run build",
            .entry = "node_modules/next/dist/bin/next",
            .args = "start -p 3000",
            .build_folder = ".next",
        },
        .env_vars = &.{
            .{ .name = "NODE_ENV", .secret = false, .value = "production" },
            .{ .name = "DATABASE_URL", .secret = true, .has_value = true },
        },
        .domains = &.{"storefront.example.com"},
        .ssl = true,
        .email = "ops@example.com",
        .app_port = 3000,
    };
}

test "DataPaths resolves shared data-dir JSON filenames cleanly" {
    const allocator = testing.allocator;
    var paths = try DataPaths.init(allocator, "/var/lib/oars/");
    defer paths.deinit(allocator);
    try testing.expectEqualStrings("/var/lib/oars/scripts.json", paths.scripts_path);
    try testing.expectEqualStrings("/var/lib/oars/deployments.json", paths.deployments_path);
    try testing.expectEqualStrings("/var/lib/oars/deploy_runs.json", paths.deploy_history_path);

    const joined = try joinDataPath(allocator, "/Users/test/oars", scripts_filename);
    defer allocator.free(joined);
    try testing.expect(std.mem.endsWith(u8, joined, "scripts.json"));
}

test "ScriptLibrary CRUD lifecycle and safe command builder" {
    const allocator = testing.allocator;
    const io = std.testing.io;
    var dir_buf: [512]u8 = undefined;
    const dir = try testTempDir(io, &dir_buf, "scripts");
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var paths = try DataPaths.init(allocator, dir);
    defer paths.deinit(allocator);
    var lib = ScriptLibrary.init(allocator, paths.scripts_path);

    // Create with generated id.
    var created = try lib.create(io, .{
        .name = "Restart service",
        .description = "Restarts a systemd unit and verifies status",
        .tags = &.{ "ops", "systemd" },
        .color = "#22c55e",
        .body = "systemctl restart {{service}} && curl -H {{token}} http://127.0.0.1/health",
        .variables = &.{
            .{ .name = "service", .label = "Service" },
            .{ .name = "token", .label = "Auth Token", .secret_default = true },
        },
    });
    defer scripts.deinit(allocator, &created);
    try testing.expect(created.id.len > 0);
    try testing.expectEqualStrings("Restart service", created.name);

    // Rejects ambiguous placeholder at save time.
    try testing.expectError(error.AmbiguousPlaceholder, lib.create(io, .{
        .name = "Bad",
        .body = "echo \"{{service}}\"",
    }));

    // Extract placeholders in first-use order.
    const names = try extractPlaceholders(allocator, created.body);
    defer {
        for (names) |n| allocator.free(n);
        allocator.free(names);
    }
    try testing.expectEqual(@as(usize, 2), names.len);
    try testing.expectEqualStrings("service", names[0]);
    try testing.expectEqualStrings("token", names[1]);

    // Build safe remote shell execution command (with shell-injection attempt + secret masking).
    const params = [_]scripts.RunVar{
        .{ .name = "service", .value = "nginx; rm -rf /" },
        .{ .name = "token", .value = "Bearer super-secret-xyz", .secret = true },
    };
    var cmd = try buildScriptCommand(allocator, created.body, &params, null);
    defer cmd.deinit(allocator);
    try testing.expect(std.mem.startsWith(u8, cmd.exec_command, "bash -c '"));
    try testing.expect(std.mem.startsWith(u8, cmd.check_command, "bash -n -c '"));
    try testing.expectEqualStrings(cmd.exec_command["bash -c ".len..], cmd.check_command["bash -n -c ".len..]);
    try testing.expect(std.mem.indexOf(u8, cmd.expanded, "'nginx; rm -rf /'") != null);
    try testing.expect(std.mem.indexOf(u8, cmd.redacted_body, "super-secret-xyz") == null);
    try testing.expect(std.mem.indexOf(u8, cmd.redacted_command, "super-secret-xyz") == null);
    try testing.expect(std.mem.indexOf(u8, cmd.redacted_body, "***") != null);

    // Record run, update, list, delete.
    lib.recordRun(io, created.id);
    var updated = try lib.update(io, created.id, .{
        .name = "Restart service v2",
        .body = "systemctl restart {{service}}",
    });
    defer scripts.deinit(allocator, &updated);
    try testing.expectEqual(@as(u64, 1), updated.run_count);
    try testing.expectEqualStrings("Restart service v2", updated.name);

    var listed = try lib.list(io);
    defer listed.deinit(allocator);
    try testing.expectEqual(@as(usize, 1), listed.items.len);
    try testing.expectEqualStrings(created.id, listed.items[0].id);

    try testing.expect(try lib.delete(io, created.id));
    try testing.expect((try lib.get(io, created.id)) == null);
}

test "BroadcastManager plans, gates concurrency, masks stdout/stderr, and cancels" {
    const allocator = testing.allocator;
    const io = std.testing.io;
    var mgr = BroadcastManager.init(allocator);
    defer mgr.deinit();

    const targets = [_]BroadcastTargetSpec{
        .{ .server_id = "s1", .server_name = "prod-web-1" },
        .{ .server_id = "s2", .server_name = "prod-web-2" },
        .{ .server_id = "s1", .server_name = "duplicate" },
        .{ .server_id = "s3", .server_name = "prod-web-3" },
        .{ .server_id = "s4", .server_name = "prod-web-4" },
        .{ .server_id = "s5", .server_name = "prod-web-5" },
    };
    const params = [_]scripts.RunVar{
        .{ .name = "api_key", .value = "sk-live-secret-99", .secret = true },
    };

    const preview_id = try mgr.prepare(io, "sc-1", "Health check", "curl -H {{api_key}} http://localhost/health", &params, &targets, false, null);
    const preview = mgr.getPreview(preview_id).?;
    try testing.expectEqual(@as(usize, 5), preview.servers.len);
    try testing.expect(std.mem.indexOf(u8, preview.redacted_command, "sk-live-secret-99") == null);

    const job_id = try mgr.commit(io, preview_id, &targets);
    try testing.expect(mgr.getPreview(preview_id) == null);
    try testing.expectEqual(@as(usize, 1), mgr.activeJobCount());

    const job = mgr.getJob(job_id).?;
    try testing.expectEqual(@as(usize, 5), job.targets.len);
    try testing.expectEqualStrings("prod-web-1", job.targets[0].server_name);

    // Concurrency limit: at most 4 in-flight (broadcast.max_concurrent).
    var started: usize = 0;
    while (job.nextRunnableTarget()) |next| {
        try testing.expect(job.markRunning(next.server_id, 1_000));
        started += 1;
    }
    try testing.expectEqual(broadcast.max_concurrent, started);
    try testing.expect(job.nextRunnableTarget() == null);

    // Stdout/stderr capture masks secrets automatically.
    try job.appendStdout(allocator, "s1", "ok using sk-live-secret-99\n");
    try job.appendStderr(allocator, "s2", "warn: rejected sk-live-secret-99\n");
    try testing.expectEqualStrings("ok using ***\n", job.findTargetConst("s1").?.stdout.items);
    try testing.expectEqualStrings("warn: rejected ***\n", job.findTargetConst("s2").?.stderr.items);

    // Complete s1 (ok) and s2 (failed).
    try testing.expect(try job.completeTarget(allocator, "s1", 0, "", 2_000));
    try testing.expect(try job.completeTarget(allocator, "s2", 1, "exit 1", 2_100));
    try testing.expectEqual(TargetStatus.ok, job.findTargetConst("s1").?.status);
    try testing.expectEqual(@as(?i32, 0), job.findTargetConst("s1").?.exit_code);
    try testing.expectEqual(TargetStatus.failed, job.findTargetConst("s2").?.status);
    try testing.expectEqual(@as(?i32, 1), job.findTargetConst("s2").?.exit_code);

    // Cancel remaining (s3 running, s4 running, s5 pending); s1 & s2 stay terminal.
    const canceled = try mgr.cancelJob(io, job_id);
    try testing.expectEqual(@as(usize, 3), canceled);
    const sum = job.summary();
    try testing.expect(sum.all_terminal);
    try testing.expectEqual(@as(usize, 1), sum.ok);
    try testing.expectEqual(@as(usize, 1), sum.failed);
    try testing.expectEqual(@as(usize, 3), sum.canceled);
    try testing.expectEqualStrings("cancel requested", job.findTargetConst("s3").?.error_text);
    try testing.expectEqualStrings("", job.findTargetConst("s5").?.error_text);
    try testing.expectEqual(@as(usize, 0), mgr.activeJobCount());
}

test "DeploymentStore, PreflightSession, preview, step execution, and RollbackTracker end-to-end" {
    const allocator = testing.allocator;
    const io = std.testing.io;
    var dir_buf: [512]u8 = undefined;
    const dir = try testTempDir(io, &dir_buf, "deploy");
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var paths = try DataPaths.init(allocator, dir);
    defer paths.deinit(allocator);
    var store = DeploymentStore.init(allocator, paths.deployments_path, paths.deploy_history_path);

    // 1. Save & list deployment profile in deployments.json.
    var saved = try store.saveProfile(io, sampleProfileInput(null));
    defer deploy.deinit(allocator, &saved);
    try testing.expect(saved.id.len > 0);
    try testing.expectEqual(@as(u64, 1), saved.revision);

    var profiles = try store.listProfiles(io, "srv-1");
    defer profiles.deinit(allocator);
    try testing.expectEqual(@as(usize, 1), profiles.items.len);

    // 2. Offline profile preview masks secrets.
    var offline_preview = try previewFromProfile(allocator, &saved);
    defer offline_preview.deinit(allocator);
    try testing.expectEqual(@as(usize, 6), offline_preview.steps.len);
    try testing.expect(std.mem.indexOf(u8, offline_preview.env_preview, "DATABASE_URL=***") != null);
    try testing.expect(std.mem.indexOf(u8, offline_preview.nginx_preview, "proxy_pass http://127.0.0.1:3000;") != null);

    // 3. Preflight command generation + probe parsing + derivation.
    var probes = try generatePreflightCommands(allocator, &saved);
    defer probes.deinit(allocator);
    try testing.expectEqual(@as(usize, preflight.probe_count), probes.commands.len);
    try testing.expect(std.mem.indexOf(u8, probes.commands[0], "@os") != null);

    var session = try PreflightSession.init(allocator, io, 1, &saved);
    defer session.deinit(allocator);
    try session.recordProbeOutput(allocator, .system, 0,
        \\@os
        \\ID=ubuntu
        \\VERSION_ID="24.04"
        \\PRETTY_NAME="Ubuntu 24.04 LTS"
        \\@arch
        \\x86_64
        \\@libc
        \\ldd (Ubuntu GLIBC 2.39) 2.39
        \\@uid
        \\0
        \\@user
        \\deploy
        \\@home
        \\/home/deploy
        \\@priv
        \\root
        \\@disk
        \\/dev/vda1 1000000 1000 999000 1% /home
    );
    try session.recordProbeOutput(allocator, .tools, 0,
        \\git=/usr/bin/git
        \\curl=/usr/bin/curl
        \\wget=
        \\tar=/usr/bin/tar
        \\xz=/usr/bin/xz
        \\sha256sum=/usr/bin/sha256sum
        \\readlink=/usr/bin/readlink
        \\ss=/usr/bin/ss
        \\node=
        \\npm=
        \\corepack=
        \\pm2=
        \\nginx=/usr/sbin/nginx
        \\certbot=/usr/bin/certbot
        \\dig=/usr/bin/dig
        \\@ver
        \\git=2.43.0
    );
    try session.recordProbeOutput(allocator, .repo, 0,
        \\@exists
        \\yes
        \\@gitdir
        \\yes
        \\@origin
        \\https://example.com/acme/storefront.git
        \\@branch
        \\main
        \\@dirty
        \\@head
        \\1111111111111111111111111111111111111111
        \\@key
        \\missing
        \\@knownhosts
        \\missing
        \\@remote
        \\2222222222222222222222222222222222222222 refs/heads/main
        \\@hostkeys
        \\@hostfingerprints
        \\@lockfiles
        \\aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  package-lock.json
    );
    try session.recordProbeOutput(allocator, .ports, 0,
        \\@port
        \\inuse
        \\@webports
        \\80=nginx
        \\443=nginx
        \\@site
        \\# oars:app=existing schema=1
        \\@sitehash
        \\0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
        \\@enabled
        \\linked
        \\@pm2proc
        \\present
        \\@dns
        \\== storefront.example.com
        \\203.0.113.10
        \\@addrs
        \\203.0.113.10
    );
    try session.recordProbeOutput(allocator, .runtime, 0,
        \\@node
        \\version=v24.13.0
        \\archive=node-v24.13.0-linux-x64.tar.xz
        \\sha256=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
        \\url=https://nodejs.org/dist/v24.13.0/node-v24.13.0-linux-x64.tar.xz
        \\lts=Krypton
        \\@pm2
        \\version=7.0.3
        \\integrity=sha512-reviewed
    );
    try testing.expect(session.allProbesCompleted());
    const psum = try session.finalize(allocator);
    try testing.expect(psum.ready_to_deploy);
    try testing.expectEqualStrings("update", psum.action);

    var preflight_preview = try previewFromPreflight(allocator, &session);
    defer preflight_preview.deinit(allocator);
    try testing.expect(preflight_preview.ready);
    try testing.expectEqual(@as(usize, 6), preflight_preview.steps.len);

    // 4. Step execution command builder produces artifacts, process-group wrapper, and cancel command.
    const secrets = [_]deploy.SecretValue{
        .{ .name = "DATABASE_URL", .value = "postgres://top-secret" },
    };
    var install_exec = try buildStepExecution(
        allocator,
        io,
        &saved,
        &session.record.plan[@intFromEnum(deploy.StepId.install)],
        &secrets,
        "/home/deploy/.local/share/oars/node/v24.13.0/bin/node",
        false,
    );
    defer install_exec.deinit(allocator);
    try testing.expect(!install_exec.skipped);
    try testing.expectEqual(@as(usize, 1), install_exec.artifacts.len);
    try testing.expect(std.mem.endsWith(u8, install_exec.artifacts[0].remote_path, "/.env"));
    try testing.expectEqual(@as(u32, 0o600), install_exec.artifacts[0].mode);
    try testing.expect(std.mem.indexOf(u8, install_exec.wrapped_command, "setsid") != null);
    try testing.expect(std.mem.indexOf(u8, install_exec.cancel_command, "kill -TERM") != null);

    var pm2_exec = try buildStepExecution(
        allocator,
        io,
        &saved,
        &session.record.plan[@intFromEnum(deploy.StepId.pm2)],
        &secrets,
        "/home/deploy/.local/share/oars/node/v24.13.0/bin/node",
        true,
    );
    defer pm2_exec.deinit(allocator);
    try testing.expectEqual(@as(usize, 1), pm2_exec.artifacts.len);
    try testing.expect(std.mem.endsWith(u8, pm2_exec.artifacts[0].remote_path, "/.oars-pm2.json"));
    try testing.expect(std.mem.indexOf(u8, pm2_exec.artifacts[0].content, "/home/deploy/.local/share/oars/node/v24.13.0/bin/node") != null);

    // 5. Rollback tracker records progress, builds safe rollback actions on failure, and tracks completion.
    var rb = try RollbackTracker.initFromPreflight(allocator, &session);
    defer rb.deinit(allocator);
    rb.recordStepSuccess(.clone);
    rb.recordStepSuccess(.install);
    rb.recordStepSuccess(.build);
    rb.recordStepSuccess(.pm2);
    try rb.recordStepFailure(allocator, .nginx);
    try testing.expectEqual(RollbackStatus.available, rb.status);
    try testing.expect(rb.canRollback());
    try testing.expectEqual(@as(usize, 3), rb.actions.items.len);

    while (rb.nextPendingAction()) |action| {
        try testing.expect(rb.markActionRunning(action.id));
        try testing.expect(try rb.completeAction(allocator, action.id, 0, ""));
    }
    try testing.expectEqual(RollbackStatus.succeeded, rb.status);

    try testing.expect(try store.deleteProfile(io, saved.id));
    try testing.expect((try store.getProfile(io, saved.id)) == null);
}

test "BroadcastManager planDirect handles skip, fail, single-target cancel, and output truncation" {
    const allocator = testing.allocator;
    const io = std.testing.io;
    var mgr = BroadcastManager.init(allocator);
    defer mgr.deinit();

    const targets = [_]BroadcastTargetSpec{
        .{ .server_id = "s1", .server_name = "web-1" },
        .{ .server_id = "s2", .server_name = "web-2" },
        .{ .server_id = "s3" },
    };
    const job_id = try mgr.planDirect(io, "sc-2", "Uptime", "uptime", &.{}, &targets, null);
    const job = mgr.getJob(job_id).?;
    try testing.expectEqualStrings("s3", job.findTargetConst("s3").?.server_name);

    try testing.expect(try job.skipTarget(allocator, "s1", "server offline", 100));
    try testing.expect(job.markChecking("s2", 110));
    try testing.expect(try job.failTarget(allocator, "s2", 2, "bash syntax error", 120));
    try testing.expect(job.markRunning("s3", 130));
    try testing.expect(try job.cancelTarget(allocator, "s3", 140));

    // Verify bounded output capture caps at max_target_output_bytes.
    const big_chunk = try allocator.alloc(u8, max_target_output_bytes + 64);
    defer allocator.free(big_chunk);
    @memset(big_chunk, 'x');
    try job.appendStdout(allocator, "s3", big_chunk);
    try testing.expectEqual(max_target_output_bytes, job.findTargetConst("s3").?.stdout.items.len);
    try testing.expect(job.findTargetConst("s3").?.stdout_truncated);

    mgr.syncCoreRun(job_id);
    const sum = job.summary();
    try testing.expect(sum.all_terminal);
    try testing.expectEqual(@as(usize, 1), sum.skipped);
    try testing.expectEqual(@as(usize, 1), sum.failed);
    try testing.expectEqual(@as(usize, 1), sum.canceled);
    try testing.expectEqual(@as(usize, 0), mgr.activeJobCount());
}

test "PreflightSession reports blockers on unsupported OS and supports probe retry without leaks" {
    const allocator = testing.allocator;
    const io = std.testing.io;
    var app = try deploy.clone(allocator, .{
        .id = "app-blocked",
        .server_id = "srv-2",
        .name = "Blocked App",
        .folder = "/srv/blocked",
        .repo = .{ .url = "https://example.com/blocked.git", .transport = .https, .branch = "main" },
        .runtime = .{ .node_version = "24", .type = .node, .entry = "index.js" },
        .app_port = 4000,
    });
    defer deploy.deinit(allocator, &app);

    var session = try PreflightSession.init(allocator, io, 2, &app);
    defer session.deinit(allocator);

    // Record system probe twice to verify retry frees prior facts without leaking.
    try session.recordProbeOutput(allocator, .system, 0, "@os\nID=alpine\nVERSION_ID=\"3.19\"\nPRETTY_NAME=\"Alpine 3.19\"\n@arch\nx86_64\n@libc\nmusl libc\n@priv\nnone\n");
    try session.recordProbeOutput(allocator, .system, 0, "@os\nID=alpine\nVERSION_ID=\"3.20\"\nPRETTY_NAME=\"Alpine 3.20\"\n@arch\nx86_64\n@libc\nmusl libc\n@priv\nnone\n");
    const sum = try session.finalize(allocator);
    try testing.expectEqual(preflight.Status.blocked, sum.status);
    try testing.expect(!sum.ready_to_deploy);
    try testing.expect(sum.blocker_count >= 3);

    var preview = try previewFromPreflight(allocator, &session);
    defer preview.deinit(allocator);
    try testing.expect(!preview.ready);
    try testing.expect(preview.blockers.len == sum.blocker_count);
}

test "RollbackTracker handles fresh deploy certbot failure, pre-mutation failure, and failed rollback action" {
    const allocator = testing.allocator;
    var app = try deploy.clone(allocator, .{
        .id = "fresh-app",
        .server_id = "srv-3",
        .name = "Fresh",
        .folder = "/srv/fresh",
        .repo = .{ .url = "https://example.com/fresh.git", .transport = .https, .branch = "main" },
        .runtime = .{ .node_version = "24", .type = .node, .entry = "server.js" },
        .app_port = 3000,
    });
    defer deploy.deinit(allocator, &app);

    // Failure on clone before anything succeeded requires no rollback.
    var rb_early = try RollbackTracker.init(allocator, &app, "", "aaaa", false, false);
    defer rb_early.deinit(allocator);
    try rb_early.recordStepFailure(allocator, .clone);
    try testing.expectEqual(RollbackStatus.not_needed, rb_early.status);
    try testing.expect(!rb_early.canRollback());

    // Fresh deploy that succeeded through nginx and failed on certbot.
    var rb_fresh = try RollbackTracker.init(allocator, &app, "", "bbbb", false, false);
    defer rb_fresh.deinit(allocator);
    rb_fresh.recordStepSuccess(.clone);
    rb_fresh.recordStepSuccess(.install);
    rb_fresh.recordStepSuccess(.build);
    rb_fresh.recordStepSuccess(.pm2);
    rb_fresh.recordStepSuccess(.nginx);
    try rb_fresh.recordStepFailure(allocator, .certbot);
    try testing.expectEqual(RollbackStatus.available, rb_fresh.status);
    try testing.expectEqual(@as(usize, 3), rb_fresh.actions.items.len);
    try testing.expectEqualStrings("cleanup_staged_nginx", rb_fresh.actions.items[0].id);
    try testing.expectEqualStrings("remove_new_nginx_site", rb_fresh.actions.items[1].id);
    try testing.expectEqualStrings("delete_new_pm2", rb_fresh.actions.items[2].id);

    // A failing rollback action marks tracker status `.failed`.
    const first = rb_fresh.nextPendingAction().?;
    try testing.expect(rb_fresh.markActionRunning(first.id));
    try testing.expect(try rb_fresh.completeAction(allocator, first.id, 1, "permission denied"));
    try testing.expectEqual(RollbackStatus.failed, rb_fresh.status);
}

test "DeploymentStore persists secret presence flags and filtered deploy history" {
    const allocator = testing.allocator;
    const io = std.testing.io;
    var dir_buf: [512]u8 = undefined;
    const dir = try testTempDir(io, &dir_buf, "deploy-hist");
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var paths = try DataPaths.init(allocator, dir);
    defer paths.deinit(allocator);
    var store = DeploymentStore.init(allocator, paths.deployments_path, paths.deploy_history_path);

    var profile = try store.saveProfile(io, sampleProfileInput("prof-1"));
    defer deploy.deinit(allocator, &profile);
    try testing.expect(!profile.env_vars[1].has_value);

    var updated = try store.setSecretPresence(io, "prof-1", &.{"DATABASE_URL"}, true);
    defer deploy.deinit(allocator, &updated);
    try testing.expect(updated.env_vars[1].has_value);
    try testing.expectEqual(@as(u64, 2), updated.revision);

    var run = deploy.Run{
        .id = 42,
        .server_id = try allocator.dupe(u8, "srv-1"),
        .app_id = try allocator.dupe(u8, "prof-1"),
        .app_name = try allocator.dupe(u8, "storefront"),
        .app = try deploy.clone(allocator, updated),
        .action = try allocator.dupe(u8, "deploy"),
        .commit = try allocator.dupe(u8, "deadbeef"),
        .status = .done,
        .started_at_ms = nowMs(io) - 500,
        .finished_at_ms = nowMs(io),
    };
    defer run.deinit(allocator);
    try run.output.appendSlice(allocator, "deploy complete");
    store.recordRunHistory(io, &run);

    var hist = try store.listHistory(io, "prof-1");
    defer hist.deinit(allocator);
    try testing.expectEqual(@as(usize, 1), hist.items.len);
    try testing.expectEqualStrings("deadbeef", hist.items[0].commit);
    try testing.expectEqualStrings("deploy complete", hist.items[0].output);

    var other = try store.listHistory(io, "other-app");
    defer other.deinit(allocator);
    try testing.expectEqual(@as(usize, 0), other.items.len);
}
