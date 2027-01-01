const std = @import("std");
const builtin = @import("builtin");
const native_sdk = @import("native_sdk");
const core = @import("oars_core");
const monitor = core.monitor;
const core_smoke = @import("core_smoke.zig");
const known_hosts = @import("known_hosts.zig");
const openssh = core.openssh;
const servers = core.servers;
const ssh = core.ssh;
const localfs = core.localfs;
const sftpmod = core.sftp;
const logsmod = core.logs;
const scriptsmod = core.scripts;
const deploymod = core.deploy;
const preflightmod = core.preflight;
pub const workspace = @import("workspace_layout.zig");
pub const sftp_ops = @import("sftp_ops.zig");
pub const logs_ops = @import("logs_ops.zig");
pub const ops_automation = @import("ops_automation.zig");
pub const ops_security = @import("ops_security.zig");
pub const ai_ops = @import("ai_ops.zig");
pub const vnc_ops = @import("vnc_ops.zig");
pub const morph_menu = @import("morph_menu.zig");
pub const frames_store = @import("frames_store.zig");
const backupmod = core.backup;
const accessmod = core.access;
const vaultmod = core.vault;
const vncmod = core.vnc;
const agentmod = core.agent;

pub const panic = std.debug.FullPanic(native_sdk.debug.capturePanic);

const canvas = native_sdk.canvas;
pub const geometry = native_sdk.geometry;

pub const canvas_label = "main-canvas";
pub const window_width: f32 = 1140;
pub const window_height: f32 = 720;
const drain_timer_key: u64 = 1;

var data_dir_storage: [1024]u8 = undefined;
var data_dir: []const u8 = "";
var known_hosts_path_buf: [2048]u8 = undefined;
var known_hosts_path: []const u8 = "";
var servers_path_buf: [2048]u8 = undefined;
var servers_path: []const u8 = "";
var frames_path_buf: [2048]u8 = undefined;
var frames_path: []const u8 = "";
var app_io: std.Io = undefined;
var profile_arena: std.heap.ArenaAllocator = undefined;
var profile_arena_ready = false;
var profile_store: servers.Store = undefined;
var history_journal: ?logs_ops.HistoryJournal = null;
var history_io_ready = false;
var automation_paths: ?ops_automation.DataPaths = null;
var script_library: ?ops_automation.ScriptLibrary = null;
var broadcast_manager: ?ops_automation.BroadcastManager = null;
var deployment_store: ?ops_automation.DeploymentStore = null;
var automation_io_ready = false;
var preflight_next_id: u32 = 1;
var deploy_run_next_id: u32 = 1;
var security_io_ready = false;
var security_data_dir_buf: [1024]u8 = undefined;
var security_data_dir: []const u8 = "";
var backup_jobs_path_buf: [2048]u8 = undefined;
var backup_jobs_path: []const u8 = "";
var ai_workspace: ?*ai_ops.Workspace = null;
var ai_io_ready = false;
var ai_op_counter: u64 = 1;
var exa_worker: ?*ExaWorker = null;

pub const OpsCmdTag = enum {
    script_run,
    broadcast_run,
    deploy_preflight,
    deploy_step,
    deploy_rollback,
    keys_op,
    access_op,
    backup_op,
    ai_command,
    vnc_op,
};

pub const OpsCmdRequest = struct {
    key: u64 = 0,
    tag: OpsCmdTag = .script_run,
    item_id: []u8 = &.{},
    command: []u8 = &.{},
    stdin_data: []u8 = &.{},
    max_bytes: usize = 256 * 1024,

    pub fn deinit(self: *OpsCmdRequest, allocator: std.mem.Allocator) void {
        if (self.item_id.len > 0) allocator.free(self.item_id);
        if (self.command.len > 0) {
            std.crypto.secureZero(u8, self.command);
            allocator.free(self.command);
        }
        if (self.stdin_data.len > 0) {
            std.crypto.secureZero(u8, self.stdin_data);
            allocator.free(self.stdin_data);
        }
        self.* = .{};
    }
};

pub const OpsCmdResponse = struct {
    key: u64 = 0,
    tag: OpsCmdTag = .script_run,
    item_id: []u8 = &.{},
    ok: bool = false,
    exit_code: i32 = -1,
    output: []u8 = &.{},
    error_text: []u8 = &.{},

    pub fn deinit(self: *OpsCmdResponse, allocator: std.mem.Allocator) void {
        if (self.item_id.len > 0) allocator.free(self.item_id);
        if (self.output.len > 0) allocator.free(self.output);
        if (self.error_text.len > 0) allocator.free(self.error_text);
        self.* = .{};
    }
};

pub const app_permissions = [_][]const u8{ native_sdk.security.permission_command, native_sdk.security.permission_view, native_sdk.security.permission_credentials };
const shell_views = [_]native_sdk.ShellView{
    .{ .label = canvas_label, .kind = .gpu_surface, .fill = true, .role = "Oars workspace", .accessibility_label = "Oars workspace", .gpu_backend = .metal, .gpu_pixel_format = .bgra8_unorm, .gpu_present_mode = .timer, .gpu_alpha_mode = .@"opaque", .gpu_color_space = .srgb, .gpu_vsync = true },
};
const shell_windows = [_]native_sdk.ShellWindow{.{
    .label = "main",
    .title = "Oars",
    .titlebar = if (builtin.os.tag == .windows) .standard else .hidden_inset_tall,
    .width = window_width,
    .height = window_height,
    .min_width = 960,
    .min_height = 600,
    .views = &shell_views,
}};
pub const shell_scene: native_sdk.ShellConfig = .{ .windows = &shell_windows };

pub const Route = enum { terminal, files, monitor, logs, scripts, deploy, keys, backups, ai, vnc, history, agent, settings };

pub const Section = enum { overview, servers, activity, automation, security, backups, ai_context };
pub const SettingsSection = enum { appearance, terminal, updates, data, credentials, ai_exa };
pub const ThemePreference = enum { system, light, dark };
pub const TerminalCursorStyle = enum { block, bar, underline };

pub const max_tabs: usize = 16;
pub const max_terminal_keys: usize = max_tabs;
const max_retired_connections: usize = 64;

pub const LinkState = enum { offline, connecting, ready, attention, failed };

const PendingAuth = enum { none, password, passphrase };

pub const DrainMode = enum { off, slow, fast };

const Session = struct {
    terminal_key: u64 = 0,
    connection: ?*Connection = null,
    state: LinkState = .offline,
    status_buf: [192]u8 = [_]u8{0} ** 192,
    status_len: usize = 0,
    trust_shown: bool = false,
    pending_auth: PendingAuth = .none,
    pending_profile_buf: [64]u8 = [_]u8{0} ** 64,
    pending_profile_len: usize = 0,
    pending_credential_key: u64 = 0,
    monitor_snapshot: monitor.Snapshot = .{},
    monitor_cpu_sample: ?monitor.CpuSample = null,
    monitor_cpu_history: [60]f32 = [_]f32{std.math.nan(f32)} ** 60,
    monitor_mem_history: [60]f32 = [_]f32{std.math.nan(f32)} ** 60,
    monitor_disk_history: [60]f32 = [_]f32{std.math.nan(f32)} ** 60,
    monitor_sample_count: u32 = 0,
    monitor_pending: bool = false,
    monitor_key: u64 = 0,
    monitor_ticks: u32 = 0,
    monitor_loaded: bool = false,
    files_path_buf: [1024]u8 = [_]u8{0} ** 1024,
    files_path_len: usize = 0,
    files_entries: []sftp_ops.RemoteEntry = &.{},
    files_rows: []RemoteFileRow = &.{},
    files_error_buf: [256]u8 = [_]u8{0} ** 256,
    files_error_len: usize = 0,
    files_loading: bool = false,
    files_loaded: bool = false,
    files_truncated: bool = false,
    files_show_hidden: bool = false,
    files_pending_key: u64 = 0,
    files_pending_op: sftp_ops.OpKind = .list,
    files_last_path_buf: [1024]u8 = [_]u8{0} ** 1024,
    files_last_path_len: usize = 0,
    logs_sources: logs_ops.SourceList = .{},
    logs_custom_paths: [][]u8 = &.{},
    logs_selected_path_buf: [1024]u8 = [_]u8{0} ** 1024,
    logs_selected_path_len: usize = 0,
    logs_read_output: logs_ops.ReadOutput = .{},
    logs_error_buf: [256]u8 = [_]u8{0} ** 256,
    logs_error_len: usize = 0,
    logs_loading: bool = false,
    logs_loaded: bool = false,
    logs_line_count: u32 = logs_ops.default_read_lines,
    logs_group_filter: logs_ops.SourceGroup = .all,
    logs_level_filter: logs_ops.LogLevel = .all,
    logs_following: bool = false,
    logs_follow_ticks: u32 = 0,
    logs_pending_key: u64 = 0,
    logs_pending_op: logs_ops.OpKind = .scan,
    logs_search_query_buf: [128]u8 = [_]u8{0} ** 128,
    logs_search_query_len: usize = 0,
    vnc_surface_key: u64 = 0,
    vnc_connected: bool = false,
    vnc_connecting: bool = false,
    vnc_host_port: u16 = 5900,
    vnc_display: u16 = 1,
    vnc_desktop_name_buf: [256]u8 = [_]u8{0} ** 256,
    vnc_desktop_name_len: usize = 0,
    vnc_width: u16 = 0,
    vnc_height: u16 = 0,
    vnc_scale_fit: bool = true,
    vnc_fullscreen: bool = false,
    vnc_probe_summary_buf: [512]u8 = [_]u8{0} ** 512,
    vnc_probe_summary_len: usize = 0,
    vnc_setup_plan_buf: [512]u8 = [_]u8{0} ** 512,
    vnc_setup_plan_len: usize = 0,
    vnc_error_buf: [256]u8 = [_]u8{0} ** 256,
    vnc_error_len: usize = 0,
    vnc_clipboard_buf: [1024]u8 = [_]u8{0} ** 1024,
    vnc_clipboard_len: usize = 0,
    vnc_probing: bool = false,
    vnc_starting: bool = false,
    vnc_probe_done: bool = false,
    vnc_pending_key: u64 = 0,
    vnc_frames: u64 = 0,
    vnc_media_sink: native_sdk.platform.VideoFrameSink = .{},
    vnc_media_sink_acquired: bool = false,

    fn vncDesktopName(self: *const Session) []const u8 {
        return self.vnc_desktop_name_buf[0..self.vnc_desktop_name_len];
    }

    fn setVncDesktopName(self: *Session, name: []const u8) void {
        const len = @min(name.len, self.vnc_desktop_name_buf.len);
        @memcpy(self.vnc_desktop_name_buf[0..len], name[0..len]);
        self.vnc_desktop_name_len = len;
    }

    fn vncProbeSummary(self: *const Session) []const u8 {
        if (self.vnc_probe_summary_len == 0) return "Click Probe to inspect remote VNC servers, displays, and desktop readiness.";
        return self.vnc_probe_summary_buf[0..self.vnc_probe_summary_len];
    }

    fn setVncProbeSummary(self: *Session, text: []const u8) void {
        const len = @min(text.len, self.vnc_probe_summary_buf.len);
        @memcpy(self.vnc_probe_summary_buf[0..len], text[0..len]);
        self.vnc_probe_summary_len = len;
    }

    fn vncSetupPlan(self: *const Session) []const u8 {
        return self.vnc_setup_plan_buf[0..self.vnc_setup_plan_len];
    }

    fn setVncSetupPlan(self: *Session, text: []const u8) void {
        const len = @min(text.len, self.vnc_setup_plan_buf.len);
        @memcpy(self.vnc_setup_plan_buf[0..len], text[0..len]);
        self.vnc_setup_plan_len = len;
    }

    fn vncError(self: *const Session) []const u8 {
        return self.vnc_error_buf[0..self.vnc_error_len];
    }

    fn setVncError(self: *Session, text: []const u8) void {
        const len = @min(text.len, self.vnc_error_buf.len);
        @memcpy(self.vnc_error_buf[0..len], text[0..len]);
        self.vnc_error_len = len;
    }

    fn vncClipboard(self: *const Session) []const u8 {
        return self.vnc_clipboard_buf[0..self.vnc_clipboard_len];
    }

    fn setVncClipboard(self: *Session, text: []const u8) void {
        const len = @min(text.len, self.vnc_clipboard_buf.len);
        @memcpy(self.vnc_clipboard_buf[0..len], text[0..len]);
        self.vnc_clipboard_len = len;
    }

    fn setFilesLastPath(self: *Session, path: []const u8) void {
        const len = @min(path.len, self.files_last_path_buf.len);
        @memcpy(self.files_last_path_buf[0..len], path[0..len]);
        self.files_last_path_len = len;
    }

    fn filesLastPath(self: *const Session) []const u8 {
        return self.files_last_path_buf[0..self.files_last_path_len];
    }

    fn logsSelectedPath(self: *const Session) []const u8 {
        return self.logs_selected_path_buf[0..self.logs_selected_path_len];
    }

    fn setLogsSelectedPath(self: *Session, path: []const u8) void {
        const len = @min(path.len, self.logs_selected_path_buf.len);
        @memcpy(self.logs_selected_path_buf[0..len], path[0..len]);
        self.logs_selected_path_len = len;
    }

    fn logsError(self: *const Session) []const u8 {
        return self.logs_error_buf[0..self.logs_error_len];
    }

    fn setLogsError(self: *Session, msg: []const u8) void {
        const len = @min(msg.len, self.logs_error_buf.len);
        @memcpy(self.logs_error_buf[0..len], msg[0..len]);
        self.logs_error_len = len;
    }

    fn logsSearchQuery(self: *const Session) []const u8 {
        return self.logs_search_query_buf[0..self.logs_search_query_len];
    }

    fn setLogsSearchQuery(self: *Session, q: []const u8) void {
        const len = @min(q.len, self.logs_search_query_buf.len);
        @memcpy(self.logs_search_query_buf[0..len], q[0..len]);
        self.logs_search_query_len = len;
    }

    fn selectedLogSource(self: *const Session) ?*const logs_ops.SourceRow {
        const path = self.logsSelectedPath();
        if (path.len == 0) return null;
        for (self.logs_sources.rows) |*row| {
            if (std.mem.eql(u8, row.path, path)) return row;
        }
        return null;
    }

    fn addCustomLogPath(self: *Session, path: []const u8) !bool {
        try logsmod.validatePath(path);
        for (self.logs_custom_paths) |existing| {
            if (std.mem.eql(u8, existing, path)) return false;
        }
        const alloc = std.heap.page_allocator;
        const copy = try alloc.dupe(u8, path);
        errdefer alloc.free(copy);
        var next = try alloc.alloc([]u8, self.logs_custom_paths.len + 1);
        if (self.logs_custom_paths.len > 0) {
            @memcpy(next[0..self.logs_custom_paths.len], self.logs_custom_paths);
            alloc.free(self.logs_custom_paths);
        }
        next[next.len - 1] = copy;
        self.logs_custom_paths = next;
        return true;
    }

    fn clearLogsCustomPaths(self: *Session) void {
        const alloc = std.heap.page_allocator;
        for (self.logs_custom_paths) |p| alloc.free(p);
        if (self.logs_custom_paths.len > 0) alloc.free(self.logs_custom_paths);
        self.logs_custom_paths = &.{};
    }

    fn filesPath(self: *const Session) []const u8 {
        return if (self.files_path_len == 0) "." else self.files_path_buf[0..self.files_path_len];
    }

    fn setFilesPath(self: *Session, path: []const u8) void {
        const len = @min(path.len, self.files_path_buf.len);
        @memcpy(self.files_path_buf[0..len], path[0..len]);
        self.files_path_len = len;
    }

    fn filesError(self: *const Session) []const u8 {
        return self.files_error_buf[0..self.files_error_len];
    }

    fn setFilesError(self: *Session, msg: []const u8) void {
        const len = @min(msg.len, self.files_error_buf.len);
        @memcpy(self.files_error_buf[0..len], msg[0..len]);
        self.files_error_len = len;
    }

    fn clearFilesRows(self: *Session) void {
        const alloc = std.heap.page_allocator;
        for (self.files_rows) |row| {
            if (row.size_text.len > 0) alloc.free(row.size_text);
            if (row.mode_text.len > 0) alloc.free(row.mode_text);
        }
        if (self.files_rows.len > 0) alloc.free(self.files_rows);
        self.files_rows = &.{};
    }

    fn clearFilesEntries(self: *Session) void {
        const alloc = std.heap.page_allocator;
        self.clearFilesRows();
        for (self.files_entries) |*entry| entry.deinit(alloc);
        if (self.files_entries.len > 0) alloc.free(self.files_entries);
        self.files_entries = &.{};
    }

    fn rebuildFilesRows(self: *Session) void {
        self.clearFilesRows();
        const alloc = std.heap.page_allocator;
        var list: std.ArrayList(RemoteFileRow) = .empty;
        for (self.files_entries, 0..) |entry, idx| {
            if (!self.files_show_hidden and entry.display.len > 0 and entry.display[0] == '.') continue;
            var size_buf: [24]u8 = undefined;
            const size_str = if (entry.kind == .dir) "Folder" else sftp_ops.formatSize(entry.size, &size_buf);
            const owned_size = alloc.dupe(u8, size_str) catch continue;
            const owned_mode = alloc.dupe(u8, &entry.mode) catch {
                alloc.free(owned_size);
                continue;
            };
            const icon: []const u8 = switch (entry.kind) {
                .dir => "folder",
                .file => "file-text",
                .symlink, .other => "chevron-right",
            };
            list.append(alloc, .{
                .action_id = (@as(u32, @intCast(self.terminal_key & 0xffff)) << 16) | @as(u32, @intCast(idx & 0xffff)),
                .name = entry.display,
                .size_text = owned_size,
                .mode_text = owned_mode,
                .icon = icon,
                .is_dir = entry.kind == .dir,
                .is_file = entry.kind == .file,
            }) catch {
                alloc.free(owned_size);
                alloc.free(owned_mode);
            };
        }
        self.files_rows = list.toOwnedSlice(alloc) catch &.{};
    }

    fn status(self: *const Session) []const u8 {
        if (self.status_len == 0) return "Offline";
        return self.status_buf[0..self.status_len];
    }

    fn setStatus(self: *Session, message: []const u8) void {
        const length = @min(message.len, self.status_buf.len);
        @memcpy(self.status_buf[0..length], message[0..length]);
        self.status_len = length;
    }

    fn setState(self: *Session, state: LinkState, message: []const u8) void {
        self.state = state;
        self.setStatus(message);
    }

    fn recordMonitorSample(self: *Session) void {
        const cpu_val: f32 = @max(0, @min(100, self.monitor_snapshot.cpu.utilization_pct orelse 0));
        const mem_val: f32 = if (self.monitor_snapshot.mem.total_bytes > 0)
            @floatCast(@min(100.0, (@as(f64, @floatFromInt(self.monitor_snapshot.mem.used_bytes)) * 100.0) / @as(f64, @floatFromInt(self.monitor_snapshot.mem.total_bytes))))
        else
            0;
        const disk_val: f32 = if (self.monitor_snapshot.disk.total_bytes > 0)
            @floatCast(@min(100.0, (@as(f64, @floatFromInt(self.monitor_snapshot.disk.used_bytes)) * 100.0) / @as(f64, @floatFromInt(self.monitor_snapshot.disk.total_bytes))))
        else
            0;
        var i: usize = 0;
        while (i + 1 < self.monitor_cpu_history.len) : (i += 1) {
            self.monitor_cpu_history[i] = self.monitor_cpu_history[i + 1];
            self.monitor_mem_history[i] = self.monitor_mem_history[i + 1];
            self.monitor_disk_history[i] = self.monitor_disk_history[i + 1];
        }
        self.monitor_cpu_history[self.monitor_cpu_history.len - 1] = cpu_val;
        self.monitor_mem_history[self.monitor_mem_history.len - 1] = mem_val;
        self.monitor_disk_history[self.monitor_disk_history.len - 1] = disk_val;
        self.monitor_sample_count +|= 1;
    }

    fn clearPendingCredential(self: *Session) void {
        self.pending_auth = .none;
        self.pending_profile_len = 0;
        self.pending_credential_key = 0;
    }

    fn deinit(self: *Session) void {
        if (self.monitor_snapshot.processes.len > 0) {
            self.monitor_snapshot.deinit(std.heap.page_allocator);
        }
        self.monitor_snapshot = .{};
        self.monitor_pending = false;
        self.monitor_key = 0;
        self.monitor_loaded = false;
        self.monitor_cpu_sample = null;
        self.monitor_cpu_history = [_]f32{std.math.nan(f32)} ** 60;
        self.monitor_mem_history = [_]f32{std.math.nan(f32)} ** 60;
        self.monitor_disk_history = [_]f32{std.math.nan(f32)} ** 60;
        self.monitor_sample_count = 0;
        self.clearFilesEntries();
        self.files_path_len = 0;
        self.files_error_len = 0;
        self.files_loading = false;
        self.files_loaded = false;
        self.files_truncated = false;
        self.files_pending_key = 0;
        self.files_last_path_len = 0;
        const alloc = std.heap.page_allocator;
        self.logs_sources.deinit(alloc);
        self.clearLogsCustomPaths();
        self.logs_read_output.deinit(alloc);
        self.logs_selected_path_len = 0;
        self.logs_error_len = 0;
        self.logs_loading = false;
        self.logs_loaded = false;
        self.logs_following = false;
        self.logs_follow_ticks = 0;
        self.logs_pending_key = 0;
        self.logs_search_query_len = 0;
        self.vnc_connected = false;
        self.vnc_connecting = false;
        self.vnc_probing = false;
        self.vnc_starting = false;
        self.vnc_probe_done = false;
        self.vnc_pending_key = 0;
        self.vnc_desktop_name_len = 0;
        self.vnc_probe_summary_len = 0;
        self.vnc_setup_plan_len = 0;
        self.vnc_error_len = 0;
        self.vnc_clipboard_len = 0;
        self.vnc_width = 0;
        self.vnc_height = 0;
        self.vnc_frames = 0;
        self.vnc_media_sink = .{};
        self.vnc_media_sink_acquired = false;
    }
};

pub const TabSlot = struct {
    server_id: []const u8 = "",
    view: Route = .terminal,
    session: Session = .{},
};

pub const Tab = struct {
    server_id: []const u8 = "",
    name: []const u8 = "",
    view: Route = .terminal,
    active: bool = false,
    index: usize = 0,
    state: LinkState = .offline,
    status: []const u8 = "Offline",
    ready: bool = false,
    connecting: bool = false,
    attention: bool = false,
    failed: bool = false,
};

pub const FleetRow = struct {
    index: u32 = 0,
    group_index: u8 = 0,
    is_group: bool = false,
    collapsed: bool = false,
    name: []const u8 = "",
    host: []const u8 = "",
    user: []const u8 = "",
    port: u16 = 22,
    server_id: []const u8 = "",
    status: []const u8 = "",
    state: LinkState = .offline,
    selected: bool = false,
    ready: bool = false,
    connecting: bool = false,
    attention: bool = false,
    failed: bool = false,
    count: u32 = 0,
    online: u32 = 0,
    errors: u32 = 0,

    pub fn chevron_icon(self: *const FleetRow) []const u8 {
        return if (self.collapsed) "chevron-right" else "chevron-down";
    }

    pub fn rollup_text(self: *const FleetRow, arena: std.mem.Allocator) []const u8 {
        if (self.errors > 0) {
            return std.fmt.allocPrint(arena, "{d} online · {d} err · {d}", .{ self.online, self.errors, self.count }) catch "";
        }
        return std.fmt.allocPrint(arena, "{d} online · {d}", .{ self.online, self.count }) catch "";
    }
};

pub const ProcessViewRow = struct {
    pid: u32 = 0,
    pid_text: []const u8 = "",
    name: []const u8 = "",
    cpu_text: []const u8 = "--",
    mem_text: []const u8 = "--",
};

fn formatBytesHuman(arena: std.mem.Allocator, bytes: u64) []const u8 {
    if (bytes == 0) return "0 B";
    const gib: f64 = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0 * 1024.0);
    if (gib >= 1.0) return std.fmt.allocPrint(arena, "{d:.1} GiB", .{gib}) catch "0 GiB";
    const mib: f64 = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
    if (mib >= 1.0) return std.fmt.allocPrint(arena, "{d:.0} MiB", .{mib}) catch "0 MiB";
    const kib: f64 = @as(f64, @floatFromInt(bytes)) / 1024.0;
    if (kib >= 1.0) return std.fmt.allocPrint(arena, "{d:.0} KiB", .{kib}) catch "0 KiB";
    return std.fmt.allocPrint(arena, "{d} B", .{bytes}) catch "0 B";
}

fn formatUptimeHuman(arena: std.mem.Allocator, seconds: u64) []const u8 {
    if (seconds == 0) return "--";
    const days = seconds / 86400;
    const hours = (seconds % 86400) / 3600;
    const mins = (seconds % 3600) / 60;
    if (days > 0) {
        if (hours > 0) return std.fmt.allocPrint(arena, "{d}d {d}h", .{ days, hours }) catch "--";
        return std.fmt.allocPrint(arena, "{d}d", .{days}) catch "--";
    }
    if (hours > 0) return std.fmt.allocPrint(arena, "{d}h {d}m", .{ hours, mins }) catch "--";
    if (mins > 0) return std.fmt.allocPrint(arena, "{d}m", .{mins}) catch "--";
    return std.fmt.allocPrint(arena, "{d}s", .{seconds}) catch "--";
}

pub const PaneDragEvent = struct {
    sourceId: u64 = 0,
    phase: u8 = 0,
    x: f32 = 0,
    y: f32 = 0,
    viewWidth: f32 = 0,
    viewHeight: f32 = 0,
};

pub const PaneView = struct {
    pane_id: u64 = 0,
    tab_index: usize = 0,
    server_id: []const u8 = "",
    name: []const u8 = "",
    host: []const u8 = "",
    user: []const u8 = "",
    port: u16 = 22,
    terminal_key: u64 = 0,
    terminal_label: []const u8 = "Terminal",
    active: bool = false,
    show_active_bar: bool = false,
    focused: bool = false,
    connected: bool = false,
    disconnected: bool = true,
    connecting: bool = false,
    attention: bool = false,
    failed: bool = false,
    status_text: []const u8 = "Disconnected",
    route_title: []const u8 = "Terminal",
    focus_label: []const u8 = "Focus pane",
    is_terminal: bool = true,
    is_monitor: bool = false,
    is_files: bool = false,
    is_logs: bool = false,
    is_scripts: bool = false,
    is_deploy: bool = false,
    is_keys: bool = false,
    is_backups: bool = false,
    is_ai: bool = false,
    is_vnc: bool = false,
    is_history: bool = false,
    is_agent: bool = false,
    vnc_surface_key: u64 = 0,
    vnc_label: []const u8 = "Remote Desktop VNC",
    vnc_connected: bool = false,
    vnc_connecting: bool = false,
    vnc_disconnected: bool = true,
    vnc_probing: bool = false,
    vnc_starting: bool = false,
    vnc_scale_fit: bool = true,
    vnc_scale_label: []const u8 = "Fit",
    vnc_fullscreen: bool = false,
    vnc_fullscreen_label: []const u8 = "Fullscreen",
    vnc_host_port: u16 = 5900,
    vnc_display: u16 = 1,
    vnc_width: u16 = 0,
    vnc_height: u16 = 0,
    vnc_desktop_name: []const u8 = "",
    vnc_has_desktop_name: bool = false,
    vnc_probe_done: bool = false,
    vnc_probe_summary: []const u8 = "Click Probe to inspect remote VNC servers, displays, and desktop readiness.",
    vnc_setup_plan: []const u8 = "",
    vnc_has_setup_plan: bool = false,
    vnc_has_error: bool = false,
    vnc_error_text: []const u8 = "",
    vnc_remote_clipboard: []const u8 = "",
    vnc_has_remote_clipboard: bool = false,
    vnc_frames: u64 = 0,
    server_auth_label: []const u8 = "Password",
    jump_has_via: bool = false,
    jump_via_name: []const u8 = "None (Direct)",
    views_menu_shown: bool = false,
    pane_menu_shown: bool = false,
    has_group_tabs: bool = false,
    has_peers: bool = false,
    can_duplicate: bool = true,
    drop_highlighted: bool = false,
    monitor_loaded: bool = false,
    monitor_has_error: bool = false,
    monitor_error_text: []const u8 = "",
    monitor_cpu_percent: u32 = 0,
    monitor_mem_percent: u32 = 0,
    monitor_disk_percent: u32 = 0,
    monitor_cpu_fraction: f32 = 0,
    monitor_mem_fraction: f32 = 0,
    monitor_disk_fraction: f32 = 0,
    monitor_cores: u32 = 0,
    monitor_load_1: f32 = 0,
    monitor_load_5: f32 = 0,
    monitor_load_15: f32 = 0,
    monitor_uptime_seconds: u64 = 0,
    monitor_mem_used_bytes: u64 = 0,
    monitor_mem_total_bytes: u64 = 0,
    monitor_mem_avail_bytes: u64 = 0,
    monitor_swap_used_bytes: u64 = 0,
    monitor_swap_total_bytes: u64 = 0,
    monitor_disk_used_bytes: u64 = 0,
    monitor_disk_total_bytes: u64 = 0,
    monitor_disk_avail_bytes: u64 = 0,
    monitor_sample_count: u32 = 0,
    monitor_has_samples: bool = false,
    monitor_overall_healthy: bool = true,
    monitor_overall_watch: bool = false,
    monitor_overall_high: bool = false,
    monitor_cpu_healthy: bool = true,
    monitor_cpu_watch: bool = false,
    monitor_cpu_high: bool = false,
    monitor_mem_healthy: bool = true,
    monitor_mem_watch: bool = false,
    monitor_mem_high: bool = false,
    monitor_disk_healthy: bool = true,
    monitor_disk_watch: bool = false,
    monitor_disk_high: bool = false,
    files_path: []const u8 = ".",
    files_loading: bool = false,
    files_has_error: bool = false,
    files_error_text: []const u8 = "",
    files_empty: bool = true,
    files_empty_text: []const u8 = "Connect to browse remote files over SFTP.",
    files_show_hidden: bool = false,
    files_hidden_label: []const u8 = "Show hidden",
    files_count: u32 = 0,
    logs_loading: bool = false,
    logs_has_error: bool = false,
    logs_error_text: []const u8 = "",
    logs_selected_path: []const u8 = "",
    logs_has_selected: bool = false,
    logs_sources_count: u32 = 0,
    logs_lines_count: u32 = 0,
    logs_sources_empty: bool = true,
    logs_sources_empty_text: []const u8 = "Connect and scan to discover remote log files.",
    logs_lines_empty: bool = true,
    logs_lines_empty_text: []const u8 = "Select a log source to inspect its lines.",
    logs_binary: bool = false,
    logs_limited: bool = false,
    logs_following: bool = false,
    logs_follow_label: []const u8 = "Follow",
    logs_group_all: bool = true,
    logs_group_web: bool = false,
    logs_group_runtime: bool = false,
    logs_group_system: bool = false,
    logs_group_custom: bool = false,
    logs_level_all: bool = true,
    logs_level_err: bool = false,
    logs_level_warn: bool = false,
    logs_level_info: bool = false,
    logs_level_debug: bool = false,
    logs_lines_200: bool = true,
    logs_lines_500: bool = false,
    logs_lines_1000: bool = false,

    pub fn monitor_uptime_text(self: *const PaneView, arena: std.mem.Allocator) []const u8 {
        return formatUptimeHuman(arena, self.monitor_uptime_seconds);
    }

    pub fn monitor_cpu_subtitle(self: *const PaneView, arena: std.mem.Allocator) []const u8 {
        if (!self.monitor_loaded) return "Waiting for probe";
        const up = formatUptimeHuman(arena, self.monitor_uptime_seconds);
        return std.fmt.allocPrint(arena, "{d} cores · Uptime {s}", .{ self.monitor_cores, up }) catch "Waiting for probe";
    }

    pub fn monitor_mem_summary(self: *const PaneView, arena: std.mem.Allocator) []const u8 {
        if (self.monitor_mem_total_bytes == 0) return "Waiting for probe";
        const used = formatBytesHuman(arena, self.monitor_mem_used_bytes);
        const total = formatBytesHuman(arena, self.monitor_mem_total_bytes);
        return std.fmt.allocPrint(arena, "{s} of {s} used", .{ used, total }) catch "Waiting for probe";
    }

    pub fn monitor_mem_avail_text(self: *const PaneView, arena: std.mem.Allocator) []const u8 {
        return if (self.monitor_mem_total_bytes == 0) "--" else formatBytesHuman(arena, self.monitor_mem_avail_bytes);
    }

    pub fn monitor_swap_used_text(self: *const PaneView, arena: std.mem.Allocator) []const u8 {
        return if (self.monitor_mem_total_bytes == 0) "--" else formatBytesHuman(arena, self.monitor_swap_used_bytes);
    }

    pub fn monitor_swap_total_text(self: *const PaneView, arena: std.mem.Allocator) []const u8 {
        return if (self.monitor_mem_total_bytes == 0) "--" else formatBytesHuman(arena, self.monitor_swap_total_bytes);
    }

    pub fn monitor_disk_summary(self: *const PaneView, arena: std.mem.Allocator) []const u8 {
        if (self.monitor_disk_total_bytes == 0) return "Waiting for probe";
        const used = formatBytesHuman(arena, self.monitor_disk_used_bytes);
        const total = formatBytesHuman(arena, self.monitor_disk_total_bytes);
        return std.fmt.allocPrint(arena, "{s} of {s} used", .{ used, total }) catch "Waiting for probe";
    }

    pub fn monitor_disk_avail_text(self: *const PaneView, arena: std.mem.Allocator) []const u8 {
        return if (self.monitor_disk_total_bytes == 0) "--" else formatBytesHuman(arena, self.monitor_disk_avail_bytes);
    }

    pub fn monitor_load_1_text(self: *const PaneView, arena: std.mem.Allocator) []const u8 {
        return std.fmt.allocPrint(arena, "{d:.2}", .{self.monitor_load_1}) catch "0.00";
    }

    pub fn monitor_load_5_text(self: *const PaneView, arena: std.mem.Allocator) []const u8 {
        return std.fmt.allocPrint(arena, "{d:.2}", .{self.monitor_load_5}) catch "0.00";
    }

    pub fn monitor_load_15_text(self: *const PaneView, arena: std.mem.Allocator) []const u8 {
        return std.fmt.allocPrint(arena, "{d:.2}", .{self.monitor_load_15}) catch "0.00";
    }

    pub fn monitor_overall_label(self: *const PaneView) []const u8 {
        if (self.monitor_overall_high) return "High";
        if (self.monitor_overall_watch) return "Watch";
        return "Healthy";
    }

    pub fn monitor_cpu_state_label(self: *const PaneView) []const u8 {
        if (self.monitor_cpu_high) return "High";
        if (self.monitor_cpu_watch) return "Watch";
        return "Healthy";
    }

    pub fn monitor_mem_state_label(self: *const PaneView) []const u8 {
        if (self.monitor_mem_high) return "High";
        if (self.monitor_mem_watch) return "Watch";
        return "Healthy";
    }

    pub fn monitor_disk_state_label(self: *const PaneView) []const u8 {
        if (self.monitor_disk_high) return "High";
        if (self.monitor_disk_watch) return "Watch";
        return "Healthy";
    }
};

pub const GroupTabView = struct {
    pane_id: u64 = 0,
    name: []const u8 = "",
    active: bool = false,
    ready: bool = false,
    attention: bool = false,
    failed: bool = false,
};

pub const PeerDockView = struct {
    pane_id: u64 = 0,
    name: []const u8 = "",
    left_code: u32 = 0,
    right_code: u32 = 0,
    top_code: u32 = 0,
    bottom_code: u32 = 0,
    tab_code: u32 = 0,
};

pub const RemoteFileRow = struct {
    action_id: u32 = 0,
    name: []const u8 = "",
    size_text: []const u8 = "",
    mode_text: []const u8 = "",
    icon: []const u8 = "file-text",
    is_dir: bool = false,
    is_file: bool = false,
};

pub const LocalFileRow = struct {
    index: usize = 0,
    name: []const u8 = "",
    size_text: []const u8 = "",
    icon: []const u8 = "file-text",
    is_dir: bool = false,
    is_file: bool = false,
};

pub const LogSourceViewRow = struct {
    index: usize = 0,
    path: []const u8 = "",
    name: []const u8 = "",
    group: []const u8 = "",
    size_text: []const u8 = "",
    age_text: []const u8 = "",
    readable: bool = true,
    selected: bool = false,
};

pub const LogLineViewRow = struct {
    index: usize = 0,
    number: u32 = 0,
    text: []const u8 = "",
    is_err: bool = false,
    is_warn: bool = false,
    is_info: bool = false,
    is_debug: bool = false,
};

pub const HistoryViewRow = struct {
    index: usize = 0,
    id: []u8 = &.{},
    server_id: []u8 = &.{},
    server_name: []u8 = &.{},
    kind: []u8 = &.{},
    command: []u8 = &.{},
    output_snippet: []u8 = &.{},
    exit_text: []u8 = &.{},
    duration_text: []u8 = &.{},
    time_text: []u8 = &.{},
    has_snippet: bool = false,
    exit_ok: bool = false,
    exit_failed: bool = false,
    redacted: bool = false,
};

pub const AuditViewRow = struct {
    index: usize = 0,
    id: []u8 = &.{},
    action_type: []u8 = &.{},
    target: []u8 = &.{},
    commands: []u8 = &.{},
    result: []u8 = &.{},
    detail: []u8 = &.{},
    time_text: []u8 = &.{},
    has_detail: bool = false,
    has_commands: bool = false,
    result_ok: bool = true,
    result_failed: bool = false,
};

pub const RecentActivityRow = struct {
    index: usize = 0,
    title: []u8 = &.{},
    subtitle: []u8 = &.{},
    badge: []u8 = &.{},
    is_ok: bool = true,
    is_failed: bool = false,
};

pub const ScriptViewRow = struct {
    index: usize = 0,
    id: []u8 = &.{},
    name: []u8 = &.{},
    description: []u8 = &.{},
    body_preview: []u8 = &.{},
    last_run_text: []u8 = &.{},
    run_count: u64 = 0,
    selected: bool = false,
};

pub const BroadcastTargetViewRow = struct {
    index: usize = 0,
    server_id: []u8 = &.{},
    server_name: []u8 = &.{},
    status_label: []u8 = &.{},
    exit_text: []u8 = &.{},
    output_preview: []u8 = &.{},
    is_running: bool = false,
    is_ok: bool = false,
    is_failed: bool = false,
    is_canceled: bool = false,
    has_output: bool = false,
};

pub const DeployProfileViewRow = struct {
    index: usize = 0,
    id: []u8 = &.{},
    server_id: []u8 = &.{},
    server_name: []u8 = &.{},
    name: []u8 = &.{},
    app_type: []u8 = &.{},
    repo_branch: []u8 = &.{},
    folder: []u8 = &.{},
    domain_port: []u8 = &.{},
    selected: bool = false,
};

pub const DeployPlanStepViewRow = struct {
    index: usize = 0,
    label: []u8 = &.{},
    mutation_class: []u8 = &.{},
    command_preview: []u8 = &.{},
    status_label: []u8 = &.{},
    is_running: bool = false,
    is_ok: bool = false,
    is_failed: bool = false,
    is_skipped: bool = false,
};

pub const DeployIssueViewRow = struct {
    index: usize = 0,
    kind_label: []u8 = &.{},
    title: []u8 = &.{},
    detail: []u8 = &.{},
    is_blocker: bool = false,
    is_warning: bool = false,
    is_approval: bool = false,
};

pub const DeployHistoryViewRow = struct {
    index: usize = 0,
    app_name: []u8 = &.{},
    action: []u8 = &.{},
    status: []u8 = &.{},
    time_text: []u8 = &.{},
    is_ok: bool = false,
    is_failed: bool = false,
};

pub const SshKeyViewRow = struct {
    index: usize = 0,
    key_type: []u8 = &.{},
    bits_text: []u8 = &.{},
    fingerprint: []u8 = &.{},
    comment: []u8 = &.{},
    options: []u8 = &.{},
    policy_level: []u8 = &.{},
    policy_detail: []u8 = &.{},
    parsed: bool = true,
    has_options: bool = false,
    is_strong: bool = false,
    is_weak: bool = false,
};

pub const RemoteUserViewRow = struct {
    index: usize = 0,
    name: []u8 = &.{},
    uid_text: []u8 = &.{},
    home: []u8 = &.{},
    shell: []u8 = &.{},
    sudo: []u8 = &.{},
    is_sudo_full: bool = false,
    is_sudo_limited: bool = false,
    is_sudo_none: bool = false,
};

pub const SshdWarningViewRow = struct {
    index: usize = 0,
    text: []u8 = &.{},
};

pub const AccessPlanItemRow = struct {
    index: usize = 0,
    text: []u8 = &.{},
};

pub const BackupJobViewRow = struct {
    index: usize = 0,
    id: []u8 = &.{},
    server_id: []u8 = &.{},
    server_name: []u8 = &.{},
    name: []u8 = &.{},
    source_path: []u8 = &.{},
    provider_label: []u8 = &.{},
    destination_text: []u8 = &.{},
    schedule_label: []u8 = &.{},
    transfer_label: []u8 = &.{},
    selected: bool = false,
};

pub const VaultSectionPreviewRow = struct {
    index: usize = 0,
    name: []u8 = &.{},
    summary_text: []u8 = &.{},
    has_conflicts: bool = false,
};

pub const GroupRollupRow = struct {
    index: usize = 0,
    name: []u8 = &.{},
    total: u32 = 0,
    connected: u32 = 0,
    offline: u32 = 0,
    failed: u32 = 0,
    attention: u32 = 0,
    has_failed: bool = false,
    has_attention: bool = false,
    is_active: bool = false,
};

pub const ServerListRow = struct {
    index: usize = 0,
    id: []const u8 = "",
    name: []const u8 = "",
    host: []const u8 = "",
    user: []const u8 = "",
    port: u16 = 22,
    group_name: []const u8 = "",
    has_group: bool = false,
    status_label: []const u8 = "Offline",
    is_ready: bool = false,
    is_attention: bool = false,
    is_failed: bool = false,
};

pub const AiProviderViewRow = struct {
    index: usize = 0,
    id: []u8 = &.{},
    name: []u8 = &.{},
    model: []u8 = &.{},
    adapter_label: []u8 = &.{},
    tool_mode_label: []u8 = &.{},
    test_status_label: []u8 = &.{},
    cred_label: []u8 = &.{},
    selected: bool = false,
    test_passed: bool = false,
    test_failed: bool = false,
    has_key: bool = false,
};

pub const AiAttachedExcerptRow = struct {
    index: usize = 0,
    title: []u8 = &.{},
    url: []u8 = &.{},
    source_kind: []u8 = &.{},
    size_text: []u8 = &.{},
};

pub const AgentIdentityViewRow = struct {
    index: usize = 0,
    key_type: []u8 = &.{},
    fingerprint: []u8 = &.{},
    comment: []u8 = &.{},
};

pub const JumpHopViewRow = struct {
    index: usize = 0,
    step_text: []u8 = &.{},
    name: []u8 = &.{},
    endpoint: []u8 = &.{},
    auth_label: []u8 = &.{},
    is_target: bool = false,
    is_local: bool = false,
};

pub const ExaLeakViewRow = struct {
    index: usize = 0,
    kind_label: []u8 = &.{},
    matched: []u8 = &.{},
    reason: []u8 = &.{},
};

pub const ExaResultViewRow = struct {
    index: usize = 0,
    title: []u8 = &.{},
    url: []u8 = &.{},
    domain: []u8 = &.{},
    excerpt: []u8 = &.{},
    freshness: []u8 = &.{},
    has_freshness: bool = false,
};

pub const AiTranscriptViewRow = struct {
    index: usize = 0,
    role_label: []u8 = &.{},
    text: []u8 = &.{},
    command: []u8 = &.{},
    has_command: bool = false,
    is_user: bool = false,
    is_assistant: bool = false,
    is_proposal: bool = false,
    is_web_tool: bool = false,
    is_system: bool = false,
    destructive: bool = false,
};

const AiCredOpKind = enum {
    none,
    provider_set,
    provider_get,
    provider_delete,
    exa_set,
    exa_get,
    exa_delete,
};

const AiPendingCred = struct {
    key: u64 = 0,
    kind: AiCredOpKind = .none,
    provider_id_buf: [96]u8 = [_]u8{0} ** 96,
    provider_id_len: usize = 0,
};

const ExaStoredResult = struct {
    url: []u8,
    title: []u8,
    published_date: ?[]u8 = null,
    source_kind: ai_ops.ai.exa.WebExcerptKind = .search_highlight,
    source_freshness: ?[]u8 = null,
    excerpt: []u8,

    fn deinit(self: *ExaStoredResult, allocator: std.mem.Allocator) void {
        allocator.free(self.url);
        allocator.free(self.title);
        if (self.published_date) |v| allocator.free(v);
        if (self.source_freshness) |v| allocator.free(v);
        allocator.free(self.excerpt);
    }
};

const ExaJobKind = enum { test_connection, search, fetch_urls, web_tool_proposal };

const ExaWorker = struct {
    allocator: std.mem.Allocator,
    ws: *ai_ops.Workspace,
    kind: ExaJobKind,
    secret: ai_ops.ai.credentials.SecretBuffer = .{},
    query: []u8 = &.{},
    domains: [][]u8 = &.{},
    urls: [][]u8 = &.{},
    proposal_id: []u8 = &.{},
    edited_query: ?[]u8 = null,
    cancellation: ai_ops.ai.transport.Cancellation = .{},
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    ok: bool = false,
    error_buf: [256]u8 = [_]u8{0} ** 256,
    error_len: usize = 0,
    test_result: ?ai_ops.ai.exa.TestResult = null,
    search_response: ?ai_ops.ai.exa.SearchResponse = null,
    contents_response: ?ai_ops.ai.exa.ContentsResponse = null,
    thread: ?std.Thread = null,

    fn setError(self: *ExaWorker, msg: []const u8) void {
        const n = @min(msg.len, self.error_buf.len);
        if (n > 0) @memcpy(self.error_buf[0..n], msg[0..n]);
        self.error_len = n;
    }

    fn errorText(self: *const ExaWorker) []const u8 {
        return self.error_buf[0..self.error_len];
    }

    fn deinitAndDestroy(self: *ExaWorker) void {
        self.cancellation.cancel();
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        self.secret.clear();
        const alloc = self.allocator;
        if (self.query.len > 0) alloc.free(self.query);
        for (self.domains) |d| alloc.free(d);
        if (self.domains.len > 0) alloc.free(self.domains);
        for (self.urls) |u| alloc.free(u);
        if (self.urls.len > 0) alloc.free(self.urls);
        if (self.proposal_id.len > 0) alloc.free(self.proposal_id);
        if (self.edited_query) |q| alloc.free(q);
        if (self.test_result) |*r| r.deinit(alloc);
        if (self.search_response) |*r| r.deinit(alloc);
        if (self.contents_response) |*r| r.deinit(alloc);
        alloc.destroy(self);
    }
};

pub const FilesDialogKind = enum { none, mkdir, rename, delete, goto_path };

pub const Msg = union(enum) {
    select_server: []const u8,
    ping_core,
    feed_demo,
    connect_ssh,
    disconnect_ssh,
    connect_pane: u64,
    disconnect_pane: u64,
    activate_pane: u64,
    focus_pane: u64,
    exit_focus,
    close_pane: u64,
    edit_pane_profile: u64,
    open_settings_pane: u64,
    duplicate_pane: u64,
    toggle_pane_menu_for: u64,
    toggle_views_menu_for: u64,
    monitor_refresh_pane: u64,
    set_pane_terminal: u64,
    set_pane_monitor: u64,
    set_pane_files: u64,
    set_pane_logs: u64,
    set_pane_scripts: u64,
    set_pane_deploy: u64,
    set_pane_keys: u64,
    set_pane_backups: u64,
    set_pane_ai: u64,
    set_pane_vnc: u64,
    set_pane_history: u64,
    set_pane_agent: u64,
    dock_action: u32,
    split_out_pane: u64,
    pane_drag: PaneDragEvent,
    toggle_layout_menu,
    close_layout_menu,
    choose_layout_balanced,
    choose_layout_columns,
    choose_layout_focus,
    save_default_layout,
    resize_main: f32,
    resize_a: f32,
    resize_b: f32,
    prev_workspace_page,
    next_workspace_page,
    files_refresh_pane: u64,
    files_up_pane: u64,
    files_home_pane: u64,
    files_toggle_hidden_pane: u64,
    files_open_item: u32,
    files_download_item: u32,
    files_rename_item: u32,
    files_delete_item: u32,
    files_open_mkdir: u64,
    files_open_goto: u64,
    files_dialog_input_edit: canvas.TextInputEvent,
    files_dialog_submit,
    files_dialog_close,
    file_editor_edit: canvas.TextInputEvent,
    file_editor_save,
    file_editor_close,
    toggle_local_files,
    local_open_entry: usize,
    local_go_up,
    local_refresh,
    logs_scan_pane: u64,
    logs_refresh_pane: u64,
    logs_select_source: usize,
    logs_group_all: u64,
    logs_group_web: u64,
    logs_group_runtime: u64,
    logs_group_system: u64,
    logs_group_custom: u64,
    logs_custom_path_edit: canvas.TextInputEvent,
    logs_add_custom_path: u64,
    logs_search_edit: canvas.TextInputEvent,
    logs_search_submit: u64,
    logs_level_all: u64,
    logs_level_err: u64,
    logs_level_warn: u64,
    logs_level_info: u64,
    logs_level_debug: u64,
    logs_lines_200: u64,
    logs_lines_500: u64,
    logs_lines_1000: u64,
    logs_toggle_follow: u64,
    logs_clear_source: u64,
    history_tab_commands,
    history_tab_audit,
    history_search_edit: canvas.TextInputEvent,
    history_refresh,
    history_replay: usize,
    history_export_csv,
    history_export_json,
    history_clear,
    automation_tab_scripts,
    automation_tab_deploy,
    scripts_select: usize,
    scripts_open_new,
    scripts_open_edit: usize,
    scripts_editor_close,
    scripts_editor_name_edit: canvas.TextInputEvent,
    scripts_editor_desc_edit: canvas.TextInputEvent,
    scripts_editor_body_edit: canvas.TextInputEvent,
    scripts_editor_save,
    scripts_editor_delete,
    scripts_editor_confirm_delete,
    scripts_run_pane: u64,
    scripts_broadcast_selected,
    scripts_broadcast_cancel,
    deploy_select: usize,
    deploy_open_new,
    deploy_open_edit,
    deploy_editor_close,
    deploy_editor_name_edit: canvas.TextInputEvent,
    deploy_editor_type_node,
    deploy_editor_type_static,
    deploy_editor_type_custom,
    deploy_editor_repo_edit: canvas.TextInputEvent,
    deploy_editor_branch_edit: canvas.TextInputEvent,
    deploy_editor_folder_edit: canvas.TextInputEvent,
    deploy_editor_domain_edit: canvas.TextInputEvent,
    deploy_editor_port_edit: canvas.TextInputEvent,
    deploy_editor_build_edit: canvas.TextInputEvent,
    deploy_editor_start_edit: canvas.TextInputEvent,
    deploy_editor_save,
    deploy_editor_delete,
    deploy_editor_confirm_delete,
    deploy_preflight,
    deploy_run,
    deploy_rollback,
    security_tab_keys,
    security_tab_access,
    keys_source_path_edit: canvas.TextInputEvent,
    keys_scan_pane: u64,
    keys_scan_selected,
    keys_comment_edit: canvas.TextInputEvent,
    keys_pubkey_edit: canvas.TextInputEvent,
    keys_options_edit: canvas.TextInputEvent,
    keys_generate_ed25519,
    keys_plan_add,
    keys_plan_revoke: usize,
    keys_plan_rotate: usize,
    keys_apply_plan,
    keys_cancel_plan,
    access_audit_pane: u64,
    access_audit_selected,
    access_username_edit: canvas.TextInputEvent,
    access_pubkey_edit: canvas.TextInputEvent,
    access_offboard_fp_edit: canvas.TextInputEvent,
    access_toggle_readonly_sftp,
    access_toggle_create_user,
    access_toggle_lock_account,
    access_toggle_harden_password,
    access_toggle_harden_root,
    access_toggle_harden_max_tries,
    access_plan_onboard,
    access_plan_offboard,
    access_plan_harden,
    access_apply_plan,
    access_cancel_plan,
    access_export_csv,
    access_export_json,
    backup_select: usize,
    backup_open_new,
    backup_open_edit,
    backup_editor_close,
    backup_editor_name_edit: canvas.TextInputEvent,
    backup_editor_source_edit: canvas.TextInputEvent,
    backup_editor_bucket_edit: canvas.TextInputEvent,
    backup_editor_endpoint_edit: canvas.TextInputEvent,
    backup_editor_provider_s3,
    backup_editor_provider_b2,
    backup_editor_provider_sftp,
    backup_editor_provider_local,
    backup_editor_schedule_manual,
    backup_editor_schedule_daily,
    backup_editor_schedule_weekly,
    backup_editor_save,
    backup_editor_delete,
    backup_editor_confirm_delete,
    backup_probe_pane: u64,
    backup_probe_selected,
    backup_run_now,
    backup_verify,
    backup_restore_dir_edit: canvas.TextInputEvent,
    backup_restore,
    vault_path_edit: canvas.TextInputEvent,
    vault_password_edit: canvas.TextInputEvent,
    vault_export,
    vault_preview_import,
    vault_apply_import,
    updates_channel_stable,
    updates_channel_beta,
    updates_toggle_auto_check,
    updates_check_now,
    overview_filter_group: usize,
    servers_clear_group_filter,
    open_add_profile,
    open_edit_profile,
    close_editor,
    editor_name_edit: canvas.TextInputEvent,
    editor_host_edit: canvas.TextInputEvent,
    editor_user_edit: canvas.TextInputEvent,
    editor_port_edit: canvas.TextInputEvent,
    editor_key_edit: canvas.TextInputEvent,
    editor_secret_edit: canvas.TextInputEvent,
    editor_group_edit: canvas.TextInputEvent,
    editor_tags_edit: canvas.TextInputEvent,
    editor_auth_password,
    editor_auth_key,
    editor_auth_agent,
    editor_toggle_passphrase,
    editor_cycle_via,
    editor_clear_via,
    save_profile,
    delete_profile,
    confirm_delete_profile,
    save_password,
    forget_password,
    password_edit: canvas.TextInputEvent,
    credential_result: native_sdk.EffectCredentialsResult,
    trust_accept,
    trust_reject,
    show_terminal,
    show_files,
    show_monitor,
    monitor_refresh,
    show_logs,
    open_settings,
    close_settings,
    settings_appearance,
    settings_terminal,
    settings_updates,
    settings_data,
    settings_credentials,
    settings_ai_exa,
    open_ai_settings,
    open_server_ai: []const u8,
    ai_provider_new,
    ai_provider_cancel,
    ai_provider_select: usize,
    ai_provider_edit_row: usize,
    ai_provider_name_edit: canvas.TextInputEvent,
    ai_provider_base_url_edit: canvas.TextInputEvent,
    ai_provider_model_edit: canvas.TextInputEvent,
    ai_provider_apikey_edit: canvas.TextInputEvent,
    ai_provider_adapter_responses,
    ai_provider_adapter_chat,
    ai_provider_tool_native,
    ai_provider_tool_structured,
    ai_provider_save,
    ai_provider_delete,
    ai_provider_save_key,
    ai_provider_forget_key,
    ai_provider_test,
    exa_toggle_enabled,
    exa_region_us,
    exa_region_eu,
    exa_mode_auto,
    exa_mode_lite,
    exa_default_domains_edit: canvas.TextInputEvent,
    exa_save_config,
    exa_apikey_edit: canvas.TextInputEvent,
    exa_save_key,
    exa_forget_key,
    exa_test_connection,
    ai_toggle_disclosure,
    ai_toggle_include_logs,
    ai_remove_excerpt: usize,
    ai_clear_excerpts,
    exa_lookup_mode_search,
    exa_lookup_mode_fetch,
    exa_query_edit: canvas.TextInputEvent,
    exa_domains_edit: canvas.TextInputEvent,
    exa_run_lookup,
    exa_cancel_lookup,
    exa_redact_and_run,
    exa_send_anyway,
    exa_dismiss_leak_warning,
    exa_attach_result: usize,
    ai_composer_edit: canvas.TextInputEvent,
    ai_prompt_disk,
    ai_prompt_services,
    ai_prompt_load,
    ai_send_message,
    ai_cancel_turn,
    ai_clear_chat,
    ai_cmd_proposal_edit: canvas.TextInputEvent,
    ai_toggle_destructive_ack,
    ai_cmd_proposal_approve,
    ai_cmd_proposal_reject,
    ai_web_proposal_edit: canvas.TextInputEvent,
    ai_web_proposal_redact,
    ai_web_proposal_approve,
    ai_web_proposal_reject,
    theme_system,
    theme_light,
    theme_dark,
    toggle_theme,
    system_appearance_changed: native_sdk.platform.Appearance,
    shell_notice,
    toggle_sidebar,
    fleet_filter_edit: canvas.TextInputEvent,
    toggle_group: u8,
    show_section: []const u8,
    toggle_pane_menu,
    open_palette,
    close_palette,
    palette_edit: canvas.TextInputEvent,
    palette_submit,
    show_overview,
    show_servers,
    show_activity,
    show_automation,
    show_security,
    show_backups_section,
    show_ai_context,
    show_scripts,
    show_deploy,
    show_keys,
    show_backups_view,
    show_ai,
    show_vnc,
    show_history,
    show_agent,
    vnc_port_edit: canvas.TextInputEvent,
    vnc_password_edit: canvas.TextInputEvent,
    vnc_clipboard_edit: canvas.TextInputEvent,
    vnc_probe_pane: u64,
    vnc_start_pane: u64,
    vnc_connect_pane: u64,
    vnc_disconnect_pane: u64,
    vnc_toggle_scale_pane: u64,
    vnc_toggle_fullscreen_pane: u64,
    vnc_send_ctrl_alt_del_pane: u64,
    vnc_send_clipboard_pane: u64,
    vnc_copy_clipboard_pane: u64,
    agent_custom_socket_edit: canvas.TextInputEvent,
    agent_refresh,
    jump_cycle_pane: u64,
    jump_clear_pane: u64,
    terminal_font_12,
    terminal_font_13,
    terminal_font_14,
    terminal_font_15,
    terminal_font_16,
    terminal_cursor_block,
    terminal_cursor_bar,
    terminal_cursor_underline,
    terminal_scrollback_2000,
    terminal_scrollback_10000,
    terminal_scrollback_50000,
    terminal_toggle_copy_on_select,
    terminal_toggle_visual_bell,
    open_server: []const u8,
    edit_server: []const u8,
    activate_tab: usize,
    close_tab: usize,
    choose_view: []const u8,
    toggle_views_menu,
    refresh_profiles,
    toggle_status_drip,
    hover_enter_status_drip,
    hover_leave_status_drip,
    status_drip_primary_action,
    toggle_top_drip,
    hover_enter_top_drip,
    hover_leave_top_drip,
    hover_enter_morph_surface,
    hover_leave_morph_surface,
    close_morph_menu,
    drip_show_servers,
    drip_open_terminal,
    drip_open_files,
    drip_show_frames,
    drip_show_layouts,
    drip_back_root,
    drip_drag: PaneDragEvent,
    dock_drip_top,
    dock_drip_left,
    dock_drip_right,
    toggle_edge_drawer,
    hover_enter_edge_drawer,
    hover_leave_edge_drawer,
    open_save_frame_form,
    close_save_frame_form,
    frame_name_edit: canvas.TextInputEvent,
    save_workspace_frame,
    load_saved_frame: usize,
    delete_saved_frame: usize,
    pane_menu_show_dock,
    pane_menu_back_root,
    set_glass_look_liquid,
    set_glass_look_frosted,
    set_glass_look_smoke,
    set_glass_look_solid,
    toggle_hover_drip,
    toast_trigger_action,
    dismiss_toast,
    morph_alt_tap,
    chrome_changed: native_sdk.platform.WindowChrome,
    drain: native_sdk.EffectTimer,

    pub const view_unbound = .{
        "drain",
        "chrome_changed",
        "system_appearance_changed",
        "credential_result",
        "choose_view",
        "show_section",
        "open_edit_profile",
        "ping_core",
        "feed_demo",
        "select_server",
        "connect_ssh",
        "disconnect_ssh",
        "monitor_refresh",
        "shell_notice",
        "toggle_pane_menu",
        "toggle_views_menu",
        "morph_alt_tap",
    };
};

pub const SavedFrameRow = struct {
    index: usize = 0,
    name: []const u8 = "",
    summary: []const u8 = "",
    summary_buf: [64]u8 = [_]u8{0} ** 64,
};

pub const ToastActionKind = enum {
    none,
    undo_layout,
};

pub const Model = struct {
    servers: []const servers.Server = &.{},
    selected: []const u8 = "",
    route: Route = .terminal,
    section: Section = .overview,
    tabs: [max_tabs]TabSlot = [_]TabSlot{.{}} ** max_tabs,
    tab_rows: [max_tabs]Tab = [_]Tab{.{}} ** max_tabs,
    tabs_len: usize = 0,
    active_tab: usize = max_tabs,
    terminal_key_used: [max_terminal_keys]bool = [_]bool{false} ** max_terminal_keys,
    next_credential_key: u64 = 10,
    workspace_layout: workspace.Layout = .{},
    workspace_plan: workspace.PagePlan = .{},
    layout_variant: workspace.Variant = .balanced,
    default_layout_variant: workspace.Variant = .balanced,
    layout_custom: bool = false,
    layout_menu_open: bool = false,
    focused_pane_id: u64 = 0,
    workspace_page: usize = 0,
    views_menu_pane_id: u64 = 0,
    pane_menu_pane_id: u64 = 0,
    dragging_pane_id: u64 = 0,
    drag_target_slot: u8 = 255,
    drag_hint_buf: [160]u8 = undefined,
    drag_hint_len: usize = 0,
    slot_panes: [workspace.slot_count][1]PaneView = [_][1]PaneView{.{.{}}} ** workspace.slot_count,
    slot_pane_lens: [workspace.slot_count]usize = [_]usize{0} ** workspace.slot_count,
    slot_tab_indices: [workspace.slot_count]usize = [_]usize{max_tabs} ** workspace.slot_count,
    slot_group_tabs: [workspace.slot_count][max_tabs]GroupTabView = [_][max_tabs]GroupTabView{[_]GroupTabView{.{}} ** max_tabs} ** workspace.slot_count,
    slot_group_tab_lens: [workspace.slot_count]usize = [_]usize{0} ** workspace.slot_count,
    slot_peers: [workspace.slot_count][max_tabs]PeerDockView = [_][max_tabs]PeerDockView{[_]PeerDockView{.{}} ** max_tabs} ** workspace.slot_count,
    slot_peer_lens: [workspace.slot_count]usize = [_]usize{0} ** workspace.slot_count,
    fleet_rows: [128]FleetRow = [_]FleetRow{.{}} ** 128,
    fleet_rows_len: usize = 0,
    fleet_filter: canvas.TextBuffer(64) = .{},
    group_collapsed: [16]bool = [_]bool{false} ** 16,
    settings_open: bool = false,
    settings_section: SettingsSection = .appearance,
    sidebar_collapsed: bool = false,
    views_menu_open: bool = false,
    pane_menu_open: bool = false,
    palette_open: bool = false,
    palette_query: canvas.TextBuffer(64) = .{},
    toast_buf: [256]u8 = undefined,
    toast_len: usize = 0,
    toast_ticks: u32 = 0,
    toast_action_kind: ToastActionKind = .none,
    toast_action_label_buf: [32]u8 = [_]u8{0} ** 32,
    toast_action_label_len: usize = 0,
    prev_layout_variant: workspace.Variant = .balanced,
    morph: morph_menu.State = .{},
    saved_frames: frames_store.FrameList = .{},
    saved_frame_rows_buf: [frames_store.max_frames]SavedFrameRow = [_]SavedFrameRow{.{}} ** frames_store.max_frames,
    saved_frame_rows_len: usize = 0,
    frame_name_buffer: canvas.TextBuffer(64) = .{},
    frame_save_error_buf: [128]u8 = [_]u8{0} ** 128,
    frame_save_error_len: usize = 0,
    palette_server_rows_buf: [64]servers.Server = undefined,
    palette_server_rows_len: usize = 0,
    drip_telemetry_primary_buf: [128]u8 = [_]u8{0} ** 128,
    drip_telemetry_primary_len: usize = 0,
    drip_telemetry_secondary_buf: [96]u8 = [_]u8{0} ** 96,
    drip_telemetry_secondary_len: usize = 0,
    status_drip_summary_buf: [160]u8 = [_]u8{0} ** 160,
    status_drip_summary_len: usize = 0,
    saved_frames_count_buf: [32]u8 = [_]u8{0} ** 32,
    saved_frames_count_len: usize = 0,
    drip_drag_hint_buf: [128]u8 = [_]u8{0} ** 128,
    drip_drag_hint_len: usize = 0,
    drain_timer_mode: DrainMode = .off,
    theme_pref: ThemePreference = .system,
    system_dark: bool = false,
    dark: bool = false,
    status_line: []const u8 = "Ready",
    password_buffer: canvas.TextBuffer(128) = .{},
    editor_open: bool = false,
    editor_confirm_delete: bool = false,
    editor_key_has_passphrase: bool = false,
    editor_auth: servers.AuthMethod = .password,
    editor_original_buf: [64]u8 = undefined,
    editor_original_len: usize = 0,
    editor_name_buffer: canvas.TextBuffer(64) = .{},
    editor_host_buffer: canvas.TextBuffer(128) = .{},
    editor_user_buffer: canvas.TextBuffer(64) = .{},
    editor_port_buffer: canvas.TextBuffer(8) = .{},
    editor_key_buffer: canvas.TextBuffer(256) = .{},
    editor_secret_buffer: canvas.TextBuffer(256) = .{},
    editor_group_buffer: canvas.TextBuffer(96) = .{},
    editor_tags_buffer: canvas.TextBuffer(192) = .{},
    editor_via_id_buf: [64]u8 = [_]u8{0} ** 64,
    editor_via_id_len: usize = 0,
    editor_error_buf: [256]u8 = undefined,
    editor_error_len: usize = 0,
    ping_buffer: [256]u8 = undefined,
    ping_len: usize = 0,
    connection_note: [256]u8 = undefined,
    connection_note_len: usize = 0,
    trust_visible: bool = false,
    trust_terminal_key: u64 = 0,
    trust_changed: bool = false,
    trust_port: u16 = 22,
    trust_fingerprint_buf: [64]u8 = undefined,
    trust_fingerprint_len: usize = 0,
    trust_old_buf: [64]u8 = undefined,
    trust_old_len: usize = 0,
    trust_algorithm_buf: [32]u8 = undefined,
    trust_algorithm_len: usize = 0,
    trust_host_buf: [256]u8 = undefined,
    trust_host_len: usize = 0,
    local_files_open: bool = false,
    local_dir_buf: [1024]u8 = [_]u8{0} ** 1024,
    local_dir_len: usize = 0,
    local_listing: ?localfs.Listing = null,
    local_rows: []LocalFileRow = &.{},
    local_error_buf: [256]u8 = [_]u8{0} ** 256,
    local_error_len: usize = 0,
    files_dialog_kind: FilesDialogKind = .none,
    files_dialog_pane_id: u64 = 0,
    files_dialog_input: canvas.TextBuffer(256) = .{},
    files_dialog_target_buf: [1024]u8 = [_]u8{0} ** 1024,
    files_dialog_target_len: usize = 0,
    files_dialog_error_buf: [256]u8 = [_]u8{0} ** 256,
    files_dialog_error_len: usize = 0,
    file_editor_open: bool = false,
    file_editor_pane_id: u64 = 0,
    file_editor_path_buf: [1024]u8 = [_]u8{0} ** 1024,
    file_editor_path_len: usize = 0,
    file_editor_mtime: u64 = 0,
    file_editor_saving: bool = false,
    file_editor_dirty: bool = false,
    file_editor_error_buf: [256]u8 = [_]u8{0} ** 256,
    file_editor_error_len: usize = 0,
    file_editor_buffer: canvas.TextBuffer(32 * 1024) = .{},
    logs_search_buffer: canvas.TextBuffer(128) = .{},
    logs_custom_path_buffer: canvas.TextBuffer(256) = .{},
    history_search_buffer: canvas.TextBuffer(128) = .{},
    history_tab_is_audit: bool = false,
    history_confirm_clear: bool = false,
    logs_source_rows_data: []LogSourceViewRow = &.{},
    logs_line_rows_data: []LogLineViewRow = &.{},
    history_rows_data: []HistoryViewRow = &.{},
    audit_rows_data: []AuditViewRow = &.{},
    recent_activity_rows_data: []RecentActivityRow = &.{},
    automation_tab_is_deploy: bool = false,
    scripts_list: ops_automation.ScriptList = .{},
    scripts_rows_data: []ScriptViewRow = &.{},
    selected_script_id_buf: [64]u8 = [_]u8{0} ** 64,
    selected_script_id_len: usize = 0,
    script_editor_open: bool = false,
    script_editor_confirm_delete: bool = false,
    script_editor_id_buf: [64]u8 = [_]u8{0} ** 64,
    script_editor_id_len: usize = 0,
    script_editor_name: canvas.TextBuffer(128) = .{},
    script_editor_description: canvas.TextBuffer(256) = .{},
    script_editor_body: canvas.TextBuffer(16 * 1024) = .{},
    script_editor_error_buf: [256]u8 = [_]u8{0} ** 256,
    script_editor_error_len: usize = 0,
    script_run_active: bool = false,
    script_run_pending_key: u64 = 0,
    script_run_pane_id: u64 = 0,
    script_run_script_name_buf: [128]u8 = [_]u8{0} ** 128,
    script_run_script_name_len: usize = 0,
    script_run_server_name_buf: [128]u8 = [_]u8{0} ** 128,
    script_run_server_name_len: usize = 0,
    script_run_header_buf: [256]u8 = [_]u8{0} ** 256,
    script_run_header_len: usize = 0,
    script_run_status_buf: [96]u8 = [_]u8{0} ** 96,
    script_run_status_len: usize = 0,
    script_run_command_buf: [512]u8 = [_]u8{0} ** 512,
    script_run_command_len: usize = 0,
    script_run_exit_code: ?i32 = null,
    script_run_ok_flag: bool = false,
    script_run_failed_flag: bool = false,
    script_run_output_buf: [8192]u8 = [_]u8{0} ** 8192,
    script_run_output_len: usize = 0,
    script_run_error_buf: [256]u8 = [_]u8{0} ** 256,
    script_run_error_len: usize = 0,
    active_broadcast_job_id: u32 = 0,
    broadcast_rows_data: []BroadcastTargetViewRow = &.{},
    broadcast_summary_buf: [160]u8 = [_]u8{0} ** 160,
    broadcast_summary_len: usize = 0,
    broadcast_running: bool = false,
    broadcast_script_name_buf: [128]u8 = [_]u8{0} ** 128,
    broadcast_script_name_len: usize = 0,
    deploy_profiles_list: ops_automation.ProfileList = .{},
    deploy_profile_rows_data: []DeployProfileViewRow = &.{},
    selected_deploy_id_buf: [64]u8 = [_]u8{0} ** 64,
    selected_deploy_id_len: usize = 0,
    selected_deploy_meta_buf: [256]u8 = [_]u8{0} ** 256,
    selected_deploy_meta_len: usize = 0,
    deploy_editor_open: bool = false,
    deploy_editor_confirm_delete: bool = false,
    deploy_editor_id_buf: [64]u8 = [_]u8{0} ** 64,
    deploy_editor_id_len: usize = 0,
    deploy_editor_server_id_buf: [64]u8 = [_]u8{0} ** 64,
    deploy_editor_server_id_len: usize = 0,
    deploy_editor_type: u8 = 0,
    deploy_editor_name: canvas.TextBuffer(128) = .{},
    deploy_editor_repo: canvas.TextBuffer(256) = .{},
    deploy_editor_branch: canvas.TextBuffer(64) = .{},
    deploy_editor_folder: canvas.TextBuffer(256) = .{},
    deploy_editor_domain: canvas.TextBuffer(128) = .{},
    deploy_editor_port: canvas.TextBuffer(16) = .{},
    deploy_editor_build: canvas.TextBuffer(256) = .{},
    deploy_editor_start: canvas.TextBuffer(256) = .{},
    deploy_editor_error_buf: [256]u8 = [_]u8{0} ** 256,
    deploy_editor_error_len: usize = 0,
    deploy_preflight_session: ?ops_automation.PreflightSession = null,
    deploy_preflight_cmds: ?ops_automation.PreflightCheckCommands = null,
    deploy_preflight_running: bool = false,
    deploy_preflight_probe_index: usize = 0,
    deploy_preflight_pane_id: u64 = 0,
    deploy_preflight_status_buf: [160]u8 = [_]u8{0} ** 160,
    deploy_preflight_status_len: usize = 0,
    deploy_preflight_ready: bool = false,
    deploy_plan_preview: ?ops_automation.DeployPlanPreview = null,
    deploy_step_states: [6]deploymod.StepState = [_]deploymod.StepState{.pending} ** 6,
    deploy_plan_rows_data: []DeployPlanStepViewRow = &.{},
    deploy_issue_rows_data: []DeployIssueViewRow = &.{},
    deploy_history_rows_data: []DeployHistoryViewRow = &.{},
    deploy_run_active: bool = false,
    deploy_run_step_index: usize = 0,
    deploy_run_pane_id: u64 = 0,
    deploy_run_env_written: bool = false,
    deploy_run_started_ms: i64 = 0,
    deploy_run_output_buf: [8192]u8 = [_]u8{0} ** 8192,
    deploy_run_output_len: usize = 0,
    deploy_run_status_buf: [160]u8 = [_]u8{0} ** 160,
    deploy_run_status_len: usize = 0,
    deploy_rollback_tracker: ?ops_automation.RollbackTracker = null,
    deploy_rollback_running: bool = false,
    deploy_rollback_pane_id: u64 = 0,
    deploy_rollback_status_buf: [160]u8 = [_]u8{0} ** 160,
    deploy_rollback_status_len: usize = 0,
    security_tab_is_access: bool = false,
    keys_source_path: canvas.TextBuffer(256) = .{},
    keys_comment_buf: canvas.TextBuffer(128) = .{},
    keys_pubkey_buf: canvas.TextBuffer(2048) = .{},
    keys_options_buf: canvas.TextBuffer(256) = .{},
    keys_raw_content: []u8 = &.{},
    keys_file_sha256_buf: [80]u8 = [_]u8{0} ** 80,
    keys_file_sha256_len: usize = 0,
    keys_view_data: ?ops_security.AuthorizedKeysView = null,
    keys_rows_data: []SshKeyViewRow = &.{},
    keys_scanning: bool = false,
    keys_applying: bool = false,
    keys_status_buf: [192]u8 = [_]u8{0} ** 192,
    keys_status_len: usize = 0,
    keys_error_buf: [256]u8 = [_]u8{0} ** 256,
    keys_error_len: usize = 0,
    keys_pending_plan: ?ops_security.KeyMutationPlan = null,
    keys_plan_summary_buf: [256]u8 = [_]u8{0} ** 256,
    keys_plan_summary_len: usize = 0,
    keys_plan_pane_id: u64 = 0,
    keys_last_generated_fp_buf: [96]u8 = [_]u8{0} ** 96,
    keys_last_generated_fp_len: usize = 0,
    access_auditing: bool = false,
    access_applying: bool = false,
    access_status_buf: [192]u8 = [_]u8{0} ** 192,
    access_status_len: usize = 0,
    access_error_buf: [256]u8 = [_]u8{0} ** 256,
    access_error_len: usize = 0,
    access_users_report: ?ops_security.RemoteUsersReport = null,
    access_sshd_audit: ?ops_security.SshdAuditSummary = null,
    access_user_rows_data: []RemoteUserViewRow = &.{},
    access_sshd_warning_rows_data: []SshdWarningViewRow = &.{},
    access_permit_root_buf: [64]u8 = [_]u8{0} ** 64,
    access_permit_root_len: usize = 0,
    access_password_auth_buf: [64]u8 = [_]u8{0} ** 64,
    access_password_auth_len: usize = 0,
    access_pubkey_auth_buf: [64]u8 = [_]u8{0} ** 64,
    access_pubkey_auth_len: usize = 0,
    access_username_buf: canvas.TextBuffer(64) = .{},
    access_pubkey_buf: canvas.TextBuffer(2048) = .{},
    access_offboard_fp_buf: canvas.TextBuffer(128) = .{},
    access_readonly_sftp: bool = false,
    access_create_user: bool = true,
    access_lock_account: bool = false,
    access_harden_password: bool = true,
    access_harden_root: bool = true,
    access_harden_max_tries: bool = true,
    access_pending_plan: ?ops_security.ReviewedAccessPlan = null,
    access_plan_step_index: usize = 0,
    access_plan_pane_id: u64 = 0,
    access_plan_effect_rows_data: []AccessPlanItemRow = &.{},
    access_plan_command_rows_data: []AccessPlanItemRow = &.{},
    access_plan_warning_rows_data: []AccessPlanItemRow = &.{},
    backup_jobs_list: []backupmod.Job = &.{},
    backup_job_rows_data: []BackupJobViewRow = &.{},
    selected_backup_id_buf: [128]u8 = [_]u8{0} ** 128,
    selected_backup_id_len: usize = 0,
    selected_backup_meta_buf: [256]u8 = [_]u8{0} ** 256,
    selected_backup_meta_len: usize = 0,
    backup_editor_open: bool = false,
    backup_editor_confirm_delete: bool = false,
    backup_editor_id_buf: [128]u8 = [_]u8{0} ** 128,
    backup_editor_id_len: usize = 0,
    backup_editor_server_id_buf: [64]u8 = [_]u8{0} ** 64,
    backup_editor_server_id_len: usize = 0,
    backup_editor_revision: u64 = 0,
    backup_editor_provider: u8 = 0,
    backup_editor_schedule: u8 = 0,
    backup_editor_name: canvas.TextBuffer(96) = .{},
    backup_editor_source: canvas.TextBuffer(256) = .{},
    backup_editor_bucket: canvas.TextBuffer(256) = .{},
    backup_editor_endpoint: canvas.TextBuffer(256) = .{},
    backup_editor_error_buf: [256]u8 = [_]u8{0} ** 256,
    backup_editor_error_len: usize = 0,
    backup_restore_dir: canvas.TextBuffer(256) = .{},
    backup_probe_status_buf: [192]u8 = [_]u8{0} ** 192,
    backup_probe_status_len: usize = 0,
    backup_running: bool = false,
    backup_progress_status_buf: [192]u8 = [_]u8{0} ** 192,
    backup_progress_status_len: usize = 0,
    backup_progress_percent: u32 = 0,
    backup_output_buf: [4096]u8 = [_]u8{0} ** 4096,
    backup_output_len: usize = 0,
    backup_error_buf: [256]u8 = [_]u8{0} ** 256,
    backup_error_len: usize = 0,
    vault_path_buf: canvas.TextBuffer(512) = .{},
    vault_password_buf: canvas.TextBuffer(128) = .{},
    vault_status_buf: [256]u8 = [_]u8{0} ** 256,
    vault_status_len: usize = 0,
    vault_error_buf: [256]u8 = [_]u8{0} ** 256,
    vault_error_len: usize = 0,
    vault_import_preview: ?ops_security.VaultImportPreview = null,
    vault_preview_rows_data: []VaultSectionPreviewRow = &.{},
    updates_channel_is_beta: bool = false,
    updates_auto_check: bool = true,
    updates_available: bool = false,
    updates_latest_version_buf: [64]u8 = [_]u8{0} ** 64,
    updates_latest_version_len: usize = 0,
    updates_status_buf: [192]u8 = [_]u8{0} ** 192,
    updates_status_len: usize = 0,
    updates_notes_buf: [384]u8 = [_]u8{0} ** 384,
    updates_notes_len: usize = 0,
    group_rollup_rows_data: []GroupRollupRow = &.{},
    servers_group_filter_buf: [96]u8 = [_]u8{0} ** 96,
    servers_group_filter_len: usize = 0,
    servers_list_rows_data: []ServerListRow = &.{},
    ai_cred_pending: [8]AiPendingCred = [_]AiPendingCred{.{}} ** 8,
    ai_providers_list: []ai_ops.ai.provider.Public = &.{},
    ai_provider_rows_data: []AiProviderViewRow = &.{},
    ai_selected_provider_id_buf: [96]u8 = [_]u8{0} ** 96,
    ai_selected_provider_id_len: usize = 0,
    ai_selected_provider_label_buf: [160]u8 = [_]u8{0} ** 160,
    ai_selected_provider_label_len: usize = 0,
    ai_provider_editing_id_buf: [96]u8 = [_]u8{0} ** 96,
    ai_provider_editing_id_len: usize = 0,
    ai_provider_editing_rev: u64 = 0,
    ai_provider_form_open: bool = false,
    ai_provider_adapter_is_chat: bool = false,
    ai_provider_tool_is_native: bool = true,
    ai_provider_name_buf: canvas.TextBuffer(96) = .{},
    ai_provider_base_url_buf: canvas.TextBuffer(512) = .{},
    ai_provider_model_buf: canvas.TextBuffer(256) = .{},
    ai_provider_apikey_buf: canvas.TextBuffer(512) = .{},
    ai_provider_status_buf: [256]u8 = [_]u8{0} ** 256,
    ai_provider_status_len: usize = 0,
    ai_provider_error_buf: [256]u8 = [_]u8{0} ** 256,
    ai_provider_error_len: usize = 0,
    ai_provider_test_op_buf: [64]u8 = [_]u8{0} ** 64,
    ai_provider_test_op_len: usize = 0,
    ai_provider_test_cursor: u64 = 0,
    ai_provider_test_running: bool = false,
    ai_provider_test_status_buf: [256]u8 = [_]u8{0} ** 256,
    ai_provider_test_status_len: usize = 0,
    exa_enabled_flag: bool = false,
    exa_region_is_eu: bool = false,
    exa_mode_is_lite: bool = false,
    exa_key_bound: bool = false,
    exa_default_domains_buf: canvas.TextBuffer(256) = .{},
    exa_apikey_buf: canvas.TextBuffer(512) = .{},
    exa_config_status_buf: [256]u8 = [_]u8{0} ** 256,
    exa_config_status_len: usize = 0,
    exa_test_status_buf: [256]u8 = [_]u8{0} ** 256,
    exa_test_status_len: usize = 0,
    exa_test_running: bool = false,
    ai_disclosure_accepted_flag: bool = false,
    ai_include_logs_flag: bool = true,
    ai_context_server_buf: [192]u8 = [_]u8{0} ** 192,
    ai_context_server_len: usize = 0,
    ai_context_monitor_buf: [192]u8 = [_]u8{0} ** 192,
    ai_context_monitor_len: usize = 0,
    ai_context_logs_buf: [192]u8 = [_]u8{0} ** 192,
    ai_context_logs_len: usize = 0,
    ai_web_budget_buf: [128]u8 = [_]u8{0} ** 128,
    ai_web_budget_len: usize = 0,
    ai_attached_excerpt_rows_data: []AiAttachedExcerptRow = &.{},
    exa_lookup_is_fetch: bool = false,
    exa_query_buf: canvas.TextBuffer(512) = .{},
    exa_domains_buf: canvas.TextBuffer(256) = .{},
    exa_lookup_running: bool = false,
    exa_lookup_status_buf: [256]u8 = [_]u8{0} ** 256,
    exa_lookup_status_len: usize = 0,
    exa_lookup_error_buf: [256]u8 = [_]u8{0} ** 256,
    exa_lookup_error_len: usize = 0,
    exa_leak_warning_open: bool = false,
    exa_leak_rows_data: []ExaLeakViewRow = &.{},
    exa_result_rows_data: []ExaResultViewRow = &.{},
    exa_stored_results: []ExaStoredResult = &.{},
    ai_transcript_rows_data: []AiTranscriptViewRow = &.{},
    ai_composer_buf: canvas.TextBuffer(4096) = .{},
    ai_turn_running: bool = false,
    ai_active_turn_id_buf: [96]u8 = [_]u8{0} ** 96,
    ai_active_turn_id_len: usize = 0,
    ai_active_turn_cursor: u64 = 0,
    ai_turn_status_buf: [256]u8 = [_]u8{0} ** 256,
    ai_turn_status_len: usize = 0,
    ai_error_buf: [256]u8 = [_]u8{0} ** 256,
    ai_error_len: usize = 0,
    ai_cmd_proposal_active: bool = false,
    ai_cmd_proposal_id_buf: [96]u8 = [_]u8{0} ** 96,
    ai_cmd_proposal_id_len: usize = 0,
    ai_cmd_proposal_revision: u64 = 1,
    ai_cmd_proposal_from_coordinator: bool = false,
    ai_cmd_proposal_command: canvas.TextBuffer(2048) = .{},
    ai_cmd_proposal_sha256_buf: [64]u8 = [_]u8{0} ** 64,
    ai_cmd_proposal_sha256_len: usize = 0,
    ai_cmd_proposal_rationale_buf: [512]u8 = [_]u8{0} ** 512,
    ai_cmd_proposal_rationale_len: usize = 0,
    ai_cmd_proposal_model_destructive: bool = false,
    ai_cmd_proposal_destructive: bool = false,
    ai_cmd_proposal_needs_sudo: bool = false,
    ai_cmd_destructive_ack: bool = false,
    ai_cmd_proposal_running: bool = false,
    ai_cmd_proposal_pending_key: u64 = 0,
    ai_cmd_proposal_pane_id: u64 = 0,
    ai_cmd_proposal_exec_cmd_buf: [2048]u8 = [_]u8{0} ** 2048,
    ai_cmd_proposal_exec_cmd_len: usize = 0,
    ai_web_proposal_active: bool = false,
    ai_web_proposal_id_buf: [96]u8 = [_]u8{0} ** 96,
    ai_web_proposal_id_len: usize = 0,
    ai_web_proposal_kind_buf: [32]u8 = [_]u8{0} ** 32,
    ai_web_proposal_kind_len: usize = 0,
    ai_web_proposal_is_fetch: bool = false,
    ai_web_proposal_objective_buf: [512]u8 = [_]u8{0} ** 512,
    ai_web_proposal_objective_len: usize = 0,
    ai_web_proposal_input: canvas.TextBuffer(1024) = .{},
    ai_web_proposal_has_leaks: bool = false,
    ai_web_proposal_leak_summary_buf: [384]u8 = [_]u8{0} ** 384,
    ai_web_proposal_leak_summary_len: usize = 0,
    ai_web_proposal_running: bool = false,
    vnc_port_input: canvas.TextBuffer(32) = .{},
    vnc_password_input: canvas.TextBuffer(128) = .{},
    vnc_clipboard_input: canvas.TextBuffer(1024) = .{},
    agent_available: bool = false,
    agent_probed: bool = false,
    agent_socket_path_buf: [512]u8 = [_]u8{0} ** 512,
    agent_socket_path_len: usize = 0,
    agent_error_buf: [256]u8 = [_]u8{0} ** 256,
    agent_error_len: usize = 0,
    agent_custom_socket_buf: canvas.TextBuffer(256) = .{},
    agent_identity_rows_data: []AgentIdentityViewRow = &.{},
    jump_hop_rows_data: []JumpHopViewRow = &.{},
    jump_route_summary_buf: [512]u8 = [_]u8{0} ** 512,
    jump_route_summary_len: usize = 0,
    jump_chain_error_buf: [256]u8 = [_]u8{0} ** 256,
    jump_chain_error_len: usize = 0,
    terminal_font_size: u8 = 14,
    terminal_cursor_style: TerminalCursorStyle = .block,
    terminal_scrollback_limit: u32 = 10_000,
    terminal_copy_on_select: bool = false,
    terminal_visual_bell: bool = true,
    chrome_top: f32 = if (builtin.os.tag == .windows) 44 else 52,
    chrome_leading_inset: f32 = if (builtin.os.tag == .windows) 0 else 76,
    chrome_trailing_inset: f32 = 0,

    pub const view_unbound = .{
        "route",
        "chrome_top",
        "chrome_leading_inset",
        "chrome_trailing_inset",
        "editor_via_id_buf",
        "editor_via_id_len",
        "vnc_port_input",
        "vnc_password_input",
        "vnc_clipboard_input",
        "agent_available",
        "agent_probed",
        "agent_socket_path_buf",
        "agent_socket_path_len",
        "agent_error_buf",
        "agent_error_len",
        "agent_custom_socket_buf",
        "agent_identity_rows_data",
        "jump_hop_rows_data",
        "jump_route_summary_buf",
        "jump_route_summary_len",
        "jump_chain_error_buf",
        "jump_chain_error_len",
        "terminal_font_size",
        "terminal_cursor_style",
        "terminal_scrollback_limit",
        "terminal_copy_on_select",
        "terminal_visual_bell",
        "ai_cred_pending",
        "ai_providers_list",
        "ai_provider_rows_data",
        "ai_selected_provider_id_buf",
        "ai_selected_provider_id_len",
        "ai_selected_provider_label_buf",
        "ai_selected_provider_label_len",
        "ai_provider_editing_id_buf",
        "ai_provider_editing_id_len",
        "ai_provider_editing_rev",
        "ai_provider_form_open",
        "ai_provider_adapter_is_chat",
        "ai_provider_tool_is_native",
        "ai_provider_name_buf",
        "ai_provider_base_url_buf",
        "ai_provider_model_buf",
        "ai_provider_apikey_buf",
        "ai_provider_status_buf",
        "ai_provider_status_len",
        "ai_provider_error_buf",
        "ai_provider_error_len",
        "ai_provider_test_op_buf",
        "ai_provider_test_op_len",
        "ai_provider_test_cursor",
        "ai_provider_test_running",
        "ai_provider_test_status_buf",
        "ai_provider_test_status_len",
        "exa_enabled_flag",
        "exa_region_is_eu",
        "exa_mode_is_lite",
        "exa_key_bound",
        "exa_default_domains_buf",
        "exa_apikey_buf",
        "exa_config_status_buf",
        "exa_config_status_len",
        "exa_test_status_buf",
        "exa_test_status_len",
        "exa_test_running",
        "ai_disclosure_accepted_flag",
        "ai_include_logs_flag",
        "ai_context_server_buf",
        "ai_context_server_len",
        "ai_context_monitor_buf",
        "ai_context_monitor_len",
        "ai_context_logs_buf",
        "ai_context_logs_len",
        "ai_web_budget_buf",
        "ai_web_budget_len",
        "ai_attached_excerpt_rows_data",
        "exa_lookup_is_fetch",
        "exa_query_buf",
        "exa_domains_buf",
        "exa_lookup_running",
        "exa_lookup_status_buf",
        "exa_lookup_status_len",
        "exa_lookup_error_buf",
        "exa_lookup_error_len",
        "exa_leak_warning_open",
        "exa_leak_rows_data",
        "exa_result_rows_data",
        "exa_stored_results",
        "ai_transcript_rows_data",
        "ai_composer_buf",
        "ai_turn_running",
        "ai_active_turn_id_buf",
        "ai_active_turn_id_len",
        "ai_active_turn_cursor",
        "ai_turn_status_buf",
        "ai_turn_status_len",
        "ai_error_buf",
        "ai_error_len",
        "ai_cmd_proposal_active",
        "ai_cmd_proposal_id_buf",
        "ai_cmd_proposal_id_len",
        "ai_cmd_proposal_revision",
        "ai_cmd_proposal_from_coordinator",
        "ai_cmd_proposal_command",
        "ai_cmd_proposal_sha256_buf",
        "ai_cmd_proposal_sha256_len",
        "ai_cmd_proposal_rationale_buf",
        "ai_cmd_proposal_rationale_len",
        "ai_cmd_proposal_model_destructive",
        "ai_cmd_proposal_destructive",
        "ai_cmd_proposal_needs_sudo",
        "ai_cmd_destructive_ack",
        "ai_cmd_proposal_running",
        "ai_cmd_proposal_pending_key",
        "ai_cmd_proposal_pane_id",
        "ai_cmd_proposal_exec_cmd_buf",
        "ai_cmd_proposal_exec_cmd_len",
        "ai_web_proposal_active",
        "ai_web_proposal_id_buf",
        "ai_web_proposal_id_len",
        "ai_web_proposal_kind_buf",
        "ai_web_proposal_kind_len",
        "ai_web_proposal_is_fetch",
        "ai_web_proposal_objective_buf",
        "ai_web_proposal_objective_len",
        "ai_web_proposal_input",
        "ai_web_proposal_has_leaks",
        "ai_web_proposal_leak_summary_buf",
        "ai_web_proposal_leak_summary_len",
        "ai_web_proposal_running",
        "security_tab_is_access",
        "keys_source_path",
        "keys_comment_buf",
        "keys_pubkey_buf",
        "keys_options_buf",
        "keys_raw_content",
        "keys_file_sha256_buf",
        "keys_file_sha256_len",
        "keys_view_data",
        "keys_rows_data",
        "keys_scanning",
        "keys_applying",
        "keys_status_buf",
        "keys_status_len",
        "keys_error_buf",
        "keys_error_len",
        "keys_pending_plan",
        "keys_plan_summary_buf",
        "keys_plan_summary_len",
        "keys_plan_pane_id",
        "keys_last_generated_fp_buf",
        "keys_last_generated_fp_len",
        "access_auditing",
        "access_applying",
        "access_status_buf",
        "access_status_len",
        "access_error_buf",
        "access_error_len",
        "access_users_report",
        "access_sshd_audit",
        "access_user_rows_data",
        "access_sshd_warning_rows_data",
        "access_permit_root_buf",
        "access_permit_root_len",
        "access_password_auth_buf",
        "access_password_auth_len",
        "access_pubkey_auth_buf",
        "access_pubkey_auth_len",
        "access_username_buf",
        "access_pubkey_buf",
        "access_offboard_fp_buf",
        "access_readonly_sftp",
        "access_create_user",
        "access_lock_account",
        "access_harden_password",
        "access_harden_root",
        "access_harden_max_tries",
        "access_pending_plan",
        "access_plan_step_index",
        "access_plan_pane_id",
        "access_plan_effect_rows_data",
        "access_plan_command_rows_data",
        "access_plan_warning_rows_data",
        "backup_jobs_list",
        "backup_job_rows_data",
        "selected_backup_id_buf",
        "selected_backup_id_len",
        "selected_backup_meta_buf",
        "selected_backup_meta_len",
        "backup_editor_open",
        "backup_editor_confirm_delete",
        "backup_editor_id_buf",
        "backup_editor_id_len",
        "backup_editor_server_id_buf",
        "backup_editor_server_id_len",
        "backup_editor_revision",
        "backup_editor_provider",
        "backup_editor_schedule",
        "backup_editor_name",
        "backup_editor_source",
        "backup_editor_bucket",
        "backup_editor_endpoint",
        "backup_editor_error_buf",
        "backup_editor_error_len",
        "backup_restore_dir",
        "backup_probe_status_buf",
        "backup_probe_status_len",
        "backup_running",
        "backup_progress_status_buf",
        "backup_progress_status_len",
        "backup_progress_percent",
        "backup_output_buf",
        "backup_output_len",
        "backup_error_buf",
        "backup_error_len",
        "vault_path_buf",
        "vault_password_buf",
        "vault_status_buf",
        "vault_status_len",
        "vault_error_buf",
        "vault_error_len",
        "vault_import_preview",
        "vault_preview_rows_data",
        "updates_channel_is_beta",
        "updates_auto_check",
        "updates_available",
        "updates_latest_version_buf",
        "updates_latest_version_len",
        "updates_status_buf",
        "updates_status_len",
        "updates_notes_buf",
        "updates_notes_len",
        "group_rollup_rows_data",
        "servers_group_filter_buf",
        "servers_group_filter_len",
        "servers_list_rows_data",
        "automation_tab_is_deploy",
        "scripts_list",
        "scripts_rows_data",
        "selected_script_id_buf",
        "selected_script_id_len",
        "script_editor_open",
        "script_editor_confirm_delete",
        "script_editor_id_buf",
        "script_editor_id_len",
        "script_editor_name",
        "script_editor_description",
        "script_editor_body",
        "script_editor_error_buf",
        "script_editor_error_len",
        "script_run_active",
        "script_run_pending_key",
        "script_run_pane_id",
        "script_run_script_name_buf",
        "script_run_script_name_len",
        "script_run_server_name_buf",
        "script_run_server_name_len",
        "script_run_header_buf",
        "script_run_header_len",
        "script_run_status_buf",
        "script_run_status_len",
        "script_run_command_buf",
        "script_run_command_len",
        "script_run_exit_code",
        "script_run_ok_flag",
        "script_run_failed_flag",
        "script_run_output_buf",
        "script_run_output_len",
        "script_run_error_buf",
        "script_run_error_len",
        "active_broadcast_job_id",
        "broadcast_rows_data",
        "broadcast_summary_buf",
        "broadcast_summary_len",
        "broadcast_running",
        "broadcast_script_name_buf",
        "broadcast_script_name_len",
        "deploy_profiles_list",
        "deploy_profile_rows_data",
        "selected_deploy_id_buf",
        "selected_deploy_id_len",
        "selected_deploy_meta_buf",
        "selected_deploy_meta_len",
        "deploy_editor_open",
        "deploy_editor_confirm_delete",
        "deploy_editor_id_buf",
        "deploy_editor_id_len",
        "deploy_editor_server_id_buf",
        "deploy_editor_server_id_len",
        "deploy_editor_type",
        "deploy_editor_name",
        "deploy_editor_repo",
        "deploy_editor_branch",
        "deploy_editor_folder",
        "deploy_editor_domain",
        "deploy_editor_port",
        "deploy_editor_build",
        "deploy_editor_start",
        "deploy_editor_error_buf",
        "deploy_editor_error_len",
        "deploy_preflight_session",
        "deploy_preflight_cmds",
        "deploy_preflight_running",
        "deploy_preflight_probe_index",
        "deploy_preflight_pane_id",
        "deploy_preflight_status_buf",
        "deploy_preflight_status_len",
        "deploy_preflight_ready",
        "deploy_plan_preview",
        "deploy_step_states",
        "deploy_plan_rows_data",
        "deploy_issue_rows_data",
        "deploy_history_rows_data",
        "deploy_run_active",
        "deploy_run_step_index",
        "deploy_run_pane_id",
        "deploy_run_env_written",
        "deploy_run_started_ms",
        "deploy_run_output_buf",
        "deploy_run_output_len",
        "deploy_run_status_buf",
        "deploy_run_status_len",
        "deploy_rollback_tracker",
        "deploy_rollback_running",
        "deploy_rollback_pane_id",
        "deploy_rollback_status_buf",
        "deploy_rollback_status_len",
        "logs_search_buffer",
        "logs_custom_path_buffer",
        "history_search_buffer",
        "history_tab_is_audit",
        "history_confirm_clear",
        "logs_source_rows_data",
        "logs_line_rows_data",
        "history_rows_data",
        "audit_rows_data",
        "recent_activity_rows_data",
        "ping_len",
        "ping_buffer",
        "connection_note",
        "connection_note_len",
        "trust_visible",
        "trust_terminal_key",
        "trust_changed",
        "trust_port",
        "trust_fingerprint_buf",
        "trust_fingerprint_len",
        "trust_old_buf",
        "trust_old_len",
        "trust_algorithm_buf",
        "trust_algorithm_len",
        "trust_host_buf",
        "trust_host_len",
        "local_files_open",
        "local_dir_buf",
        "local_dir_len",
        "local_listing",
        "local_rows",
        "local_error_buf",
        "local_error_len",
        "files_dialog_kind",
        "files_dialog_pane_id",
        "files_dialog_input",
        "files_dialog_target_buf",
        "files_dialog_target_len",
        "files_dialog_error_buf",
        "files_dialog_error_len",
        "file_editor_open",
        "file_editor_pane_id",
        "file_editor_path_buf",
        "file_editor_path_len",
        "file_editor_mtime",
        "file_editor_saving",
        "file_editor_dirty",
        "file_editor_error_buf",
        "file_editor_error_len",
        "file_editor_buffer",
        "password_buffer",
        "editor_auth",
        "editor_original_buf",
        "editor_original_len",
        "editor_name_buffer",
        "editor_host_buffer",
        "editor_user_buffer",
        "editor_port_buffer",
        "editor_key_buffer",
        "editor_secret_buffer",
        "editor_group_buffer",
        "editor_tags_buffer",
        "editor_error_buf",
        "editor_error_len",
        "section",
        "tabs",
        "tab_rows",
        "tabs_len",
        "active_tab",
        "terminal_key_used",
        "next_credential_key",
        "workspace_layout",
        "workspace_plan",
        "layout_variant",
        "default_layout_variant",
        "layout_custom",
        "layout_menu_open",
        "focused_pane_id",
        "workspace_page",
        "views_menu_pane_id",
        "pane_menu_pane_id",
        "dragging_pane_id",
        "drag_target_slot",
        "drag_hint_buf",
        "drag_hint_len",
        "slot_panes",
        "slot_pane_lens",
        "slot_tab_indices",
        "slot_group_tabs",
        "slot_group_tab_lens",
        "slot_peers",
        "slot_peer_lens",
        "fleet_rows",
        "fleet_rows_len",
        "fleet_filter",
        "group_collapsed",
        "settings_open",
        "settings_section",
        "sidebar_collapsed",
        "views_menu_open",
        "pane_menu_open",
        "palette_open",
        "palette_query",
        "toast_buf",
        "toast_len",
        "toast_ticks",
        "toast_action_kind",
        "toast_action_label_buf",
        "toast_action_label_len",
        "prev_layout_variant",
        "morph",
        "saved_frames",
        "saved_frame_rows_buf",
        "saved_frame_rows_len",
        "frame_name_buffer",
        "frame_save_error_buf",
        "frame_save_error_len",
        "palette_server_rows_buf",
        "palette_server_rows_len",
        "drip_telemetry_primary_buf",
        "drip_telemetry_primary_len",
        "drip_telemetry_secondary_buf",
        "drip_telemetry_secondary_len",
        "status_drip_summary_buf",
        "status_drip_summary_len",
        "saved_frames_count_buf",
        "saved_frames_count_len",
        "drip_drag_hint_buf",
        "drip_drag_hint_len",
        "drain_timer_mode",
        "theme_pref",
        "system_dark",
        "dark",
        "is_settings",
        "is_agent",
        "is_scripts",
        "is_deploy",
        "is_keys",
        "is_backups",
        "is_ai",
        "is_vnc",
        "is_history",
        "core_note",
        "terminal_key",
        "status_text",
        "route_title",
        "active_tab_index",
        "selected_port",
        "views_menu_shown",
        "pane_menu_shown",
        "is_terminal",
        "is_files",
        "is_monitor",
        "is_logs",
        "monitor_has_error",
        "monitor_error_text",
        "monitor_cpu_percent",
        "monitor_mem_percent",
        "monitor_disk_percent",
        "monitor_cores",
        "monitor_load_1",
        "monitor_uptime_seconds",
        "monitor_processes",
        "section_eyebrow",
        "sidebar_width",
        "palette_list_height",
    };

    fn activeSlot(model: *const Model) ?*const TabSlot {
        if (model.active_tab >= model.tabs_len) return null;
        return &model.tabs[model.active_tab];
    }

    fn activeSlotMut(model: *Model) ?*TabSlot {
        if (model.active_tab >= model.tabs_len) return null;
        return &model.tabs[model.active_tab];
    }

    fn activeSession(model: *const Model) ?*const Session {
        const slot = model.activeSlot() orelse return null;
        return &slot.session;
    }

    fn activeSessionMut(model: *Model) ?*Session {
        const slot = model.activeSlotMut() orelse return null;
        return &slot.session;
    }

    pub fn selected_name(model: *const Model) []const u8 {
        return findServer(model, model.selected).name;
    }

    pub fn selected_host(model: *const Model) []const u8 {
        return findServer(model, model.selected).host;
    }

    pub fn selected_user(model: *const Model) []const u8 {
        return findServer(model, model.selected).user;
    }

    pub fn connected(model: *const Model) bool {
        const session = model.activeSession() orelse return false;
        return session.state == .ready;
    }

    pub fn terminal_key(model: *const Model) u64 {
        const session = model.activeSession() orelse return 0;
        return session.terminal_key;
    }

    pub fn status_text(model: *const Model) []const u8 {
        return if (model.connected()) "Connected" else "Disconnected";
    }

    pub fn core_note(model: *const Model) []const u8 {
        return if (model.ping_len == 0) "Zig core linked" else model.ping_buffer[0..model.ping_len];
    }

    pub fn route_title(model: *const Model) []const u8 {
        return switch (model.route) {
            .terminal => "Terminal",
            .files => "Files",
            .monitor => "Monitor",
            .logs => "Logs",
            .scripts => "Scripts",
            .deploy => "Deploy",
            .keys => "Keys",
            .backups => "Backups",
            .ai => "AI",
            .vnc => "VNC",
            .history => "History",
            .agent => "Agent",
            .settings => "Settings",
        };
    }

    pub fn has_active_tab(model: *const Model) bool {
        return model.active_tab < model.tabs_len;
    }

    pub fn has_tabs(model: *const Model) bool {
        return model.tabs_len > 0;
    }

    pub fn tab_count(model: *const Model) u32 {
        return @intCast(model.tabs_len);
    }

    pub fn active_tab_index(model: *const Model) usize {
        return if (model.active_tab < model.tabs_len) model.active_tab else 0;
    }

    pub fn tabs_view(model: *const Model) []const Tab {
        return model.tab_rows[0..model.tabs_len];
    }

    pub fn fleet_rows_view(model: *const Model) []const FleetRow {
        return model.fleet_rows[0..model.fleet_rows_len];
    }

    pub fn fleet_filter_text(model: *const Model) []const u8 {
        return model.fleet_filter.text();
    }

    pub fn fleet_empty(model: *const Model) bool {
        return model.fleet_rows_len == 0;
    }

    pub fn fleet_empty_text(model: *const Model) []const u8 {
        if (model.servers.len == 0) return "No connection profiles yet.";
        return "No matches.";
    }

    pub fn fleet_count_text(model: *const Model) []const u8 {
        return if (model.servers.len == 1) "profile" else "profiles";
    }

    pub fn fleet_count(model: *const Model) u32 {
        return @intCast(model.servers.len);
    }

    pub fn online_count(model: *const Model) u32 {
        var count: u32 = 0;
        for (model.servers) |server| {
            if (serverLinkState(model, server) == .ready) count += 1;
        }
        return count;
    }

    pub fn offline_count(model: *const Model) u32 {
        const online = model.online_count();
        const failures = model.failed_count();
        const total = online + failures;
        return if (total >= model.servers.len) 0 else @intCast(model.servers.len - total);
    }

    pub fn failed_count(model: *const Model) u32 {
        var count: u32 = 0;
        for (model.servers) |server| {
            if (serverLinkState(model, server) == .failed) count += 1;
        }
        return count;
    }

    pub fn top_status_text(model: *const Model) []const u8 {
        if (model.has_active_tab()) return model.status_text();
        if (model.servers.len == 0) return "No servers";
        const online = model.online_count();
        if (online == 1) return "1 connected";
        if (online > 1) return "Fleet connected";
        return "Fleet idle";
    }

    pub fn breadcrumb_primary(model: *const Model) []const u8 {
        return if (model.has_active_tab()) model.selected_name() else model.section_title();
    }

    pub fn breadcrumb_view(model: *const Model) []const u8 {
        return if (model.has_active_tab()) model.route_title() else "";
    }

    pub fn selected_port(model: *const Model) u16 {
        return findServer(model, model.selected).port;
    }

    pub fn section_title(model: *const Model) []const u8 {
        return switch (model.section) {
            .overview => "Overview",
            .servers => "Servers",
            .activity => "Activity",
            .automation => "Automation",
            .security => "Security",
            .backups => "Backups",
            .ai_context => "AI Context",
        };
    }

    pub fn section_eyebrow(model: *const Model) []const u8 {
        return switch (model.section) {
            .overview => "FLEET OVERVIEW",
            .servers => "FLEET",
            .activity => "HISTORY & AUDIT",
            .automation => "SCRIPTS & DEPLOYMENTS",
            .security => "FLEET SECURITY",
            .backups => "DATA PROTECTION",
            .ai_context => "REMOTE ACCESS & AI",
        };
    }

    pub fn section_description(model: *const Model) []const u8 {
        return switch (model.section) {
            .overview => if (model.servers.len == 0) "No servers yet. Add one to get started." else "Connection profiles, live state, and recent activity.",
            .servers => "Every connection profile in this workspace.",
            .activity => "A durable local journal of commands, sessions, and system changes.",
            .automation => "Run repeatable operations across one server or the entire fleet.",
            .security => "Keep identities, keys, and access policy visible and controlled.",
            .backups => "Manage server backup jobs, review recent runs, and restore data.",
            .ai_context => "Local provider configuration and the context available to your assistant.",
        };
    }

    pub fn is_overview(model: *const Model) bool {
        return !model.has_active_tab() and model.section == .overview;
    }
    pub fn is_servers(model: *const Model) bool {
        return !model.has_active_tab() and model.section == .servers;
    }
    pub fn is_activity(model: *const Model) bool {
        return !model.has_active_tab() and model.section == .activity;
    }
    pub fn is_automation(model: *const Model) bool {
        return !model.has_active_tab() and model.section == .automation;
    }
    pub fn is_security(model: *const Model) bool {
        return !model.has_active_tab() and model.section == .security;
    }
    pub fn is_backups_section(model: *const Model) bool {
        return !model.has_active_tab() and model.section == .backups;
    }
    pub fn is_ai_context(model: *const Model) bool {
        return !model.has_active_tab() and model.section == .ai_context;
    }

    pub fn theme_icon(model: *const Model) []const u8 {
        return if (model.dark) "sun" else "moon";
    }

    pub fn theme_label(model: *const Model) []const u8 {
        return if (model.dark) "Switch to light mode" else "Switch to dark mode";
    }

    pub fn settings_visible(model: *const Model) bool {
        return model.settings_open;
    }

    pub fn settings_is_appearance(model: *const Model) bool {
        return model.settings_section == .appearance;
    }

    pub fn settings_is_terminal(model: *const Model) bool {
        return model.settings_section == .terminal;
    }

    pub fn settings_is_updates(model: *const Model) bool {
        return model.settings_section == .updates;
    }

    pub fn settings_is_data(model: *const Model) bool {
        return model.settings_section == .data;
    }

    pub fn settings_is_credentials(model: *const Model) bool {
        return model.settings_section == .credentials;
    }

    pub fn settings_is_ai_exa(model: *const Model) bool {
        return model.settings_section == .ai_exa;
    }

    pub fn views_menu_shown(model: *const Model) bool {
        return model.views_menu_open;
    }

    pub fn pane_menu_shown(model: *const Model) bool {
        return model.pane_menu_open;
    }

    pub fn palette_shown(model: *const Model) bool {
        return model.palette_open;
    }

    pub fn palette_query_text(model: *const Model) []const u8 {
        return model.palette_query.text();
    }

    pub fn palette_has_query(model: *const Model) bool {
        return std.mem.trim(u8, model.palette_query.text(), " \t\r\n").len > 0;
    }

    fn paletteMatch(model: *const Model, label: []const u8, keywords: []const u8) bool {
        return morph_menu.fuzzyMatchScore(model.palette_query.text(), label, keywords) != null;
    }

    pub fn palette_match_add_server(model: *const Model) bool {
        return model.paletteMatch("Add server", "new profile host ssh");
    }
    pub fn palette_match_overview(model: *const Model) bool {
        return model.paletteMatch("Overview", "dashboard home fleet");
    }
    pub fn palette_match_servers(model: *const Model) bool {
        return model.paletteMatch("Servers", "fleet list profiles");
    }
    pub fn palette_match_activity(model: *const Model) bool {
        return model.paletteMatch("Activity", "audit events log");
    }
    pub fn palette_match_automation(model: *const Model) bool {
        return model.paletteMatch("Automation", "scripts deploy broadcast");
    }
    pub fn palette_match_security(model: *const Model) bool {
        return model.paletteMatch("Security", "keys sshd access audit");
    }
    pub fn palette_match_backups(model: *const Model) bool {
        return model.paletteMatch("Backups", "rclone snapshots restore");
    }
    pub fn palette_match_ai_context(model: *const Model) bool {
        return model.paletteMatch("AI Context", "exa docs retrieval");
    }
    pub fn palette_match_settings(model: *const Model) bool {
        return model.paletteMatch("Settings", "preferences theme credentials glass");
    }
    pub fn palette_match_theme(model: *const Model) bool {
        return model.paletteMatch("Toggle theme", "dark light appearance");
    }
    pub fn palette_show_actions(model: *const Model) bool {
        return model.palette_match_add_server() or model.palette_match_overview() or model.palette_match_servers() or
            model.palette_match_activity() or model.palette_match_automation() or model.palette_match_security() or
            model.palette_match_backups() or model.palette_match_ai_context() or model.palette_match_settings() or
            model.palette_match_theme();
    }

    pub fn palette_match_monitor(model: *const Model) bool {
        return model.paletteMatch("Monitor", "cpu memory disk processes");
    }
    pub fn palette_match_terminal(model: *const Model) bool {
        return model.paletteMatch("Terminal", "shell ssh pty");
    }
    pub fn palette_match_files(model: *const Model) bool {
        return model.paletteMatch("Files", "sftp upload download");
    }
    pub fn palette_match_logs(model: *const Model) bool {
        return model.paletteMatch("Logs", "journalctl tail search");
    }
    pub fn palette_match_scripts(model: *const Model) bool {
        return model.paletteMatch("Scripts", "run broadcast automation");
    }
    pub fn palette_match_deploy(model: *const Model) bool {
        return model.paletteMatch("Deploy", "release preflight rollback");
    }
    pub fn palette_match_keys(model: *const Model) bool {
        return model.paletteMatch("Keys", "ssh authorized_keys rotate");
    }
    pub fn palette_match_backups_view(model: *const Model) bool {
        return model.paletteMatch("Backups", "rclone verify restore");
    }
    pub fn palette_match_ai(model: *const Model) bool {
        return model.paletteMatch("AI", "assistant chat commands");
    }
    pub fn palette_match_vnc(model: *const Model) bool {
        return model.paletteMatch("VNC", "remote desktop screen");
    }
    pub fn palette_match_history(model: *const Model) bool {
        return model.paletteMatch("History", "replay audit commands");
    }
    pub fn palette_match_agent(model: *const Model) bool {
        return model.paletteMatch("Agent", "ssh-agent jump host bastion");
    }
    pub fn palette_show_views(model: *const Model) bool {
        return model.palette_match_monitor() or model.palette_match_terminal() or model.palette_match_files() or
            model.palette_match_logs() or model.palette_match_scripts() or model.palette_match_deploy() or
            model.palette_match_keys() or model.palette_match_backups_view() or model.palette_match_ai() or
            model.palette_match_vnc() or model.palette_match_history() or model.palette_match_agent();
    }

    pub fn palette_server_rows(model: *const Model) []const servers.Server {
        if (!model.palette_has_query()) return model.servers;
        return model.palette_server_rows_buf[0..model.palette_server_rows_len];
    }

    pub fn palette_list_height(model: *const Model) f32 {
        var count: usize = 0;
        if (model.palette_match_add_server()) count += 1;
        if (model.palette_match_overview()) count += 1;
        if (model.palette_match_servers()) count += 1;
        if (model.palette_match_activity()) count += 1;
        if (model.palette_match_automation()) count += 1;
        if (model.palette_match_security()) count += 1;
        if (model.palette_match_backups()) count += 1;
        if (model.palette_match_ai_context()) count += 1;
        if (model.palette_match_settings()) count += 1;
        if (model.palette_match_theme()) count += 1;
        if (model.has_active_tab()) {
            if (model.palette_match_monitor()) count += 1;
            if (model.palette_match_terminal()) count += 1;
            if (model.palette_match_files()) count += 1;
            if (model.palette_match_logs()) count += 1;
            if (model.palette_match_scripts()) count += 1;
            if (model.palette_match_deploy()) count += 1;
            if (model.palette_match_keys()) count += 1;
            if (model.palette_match_backups_view()) count += 1;
            if (model.palette_match_ai()) count += 1;
            if (model.palette_match_vnc()) count += 1;
            if (model.palette_match_history()) count += 1;
            if (model.palette_match_agent()) count += 1;
        }
        count += model.saved_frame_rows_len;
        count += model.palette_server_rows().len;
        const desired = @as(f32, @floatFromInt(@max(count, 2))) * 34.0 + 42.0;
        return std.math.clamp(desired, 120.0, 380.0);
    }

    pub fn palette_animated_height(model: *const Model) f32 {
        return std.math.clamp(model.morph.palette_height_spring.pos, 110.0, 380.0);
    }

    pub fn palette_no_matches(model: *const Model) bool {
        if (!model.palette_has_query()) return false;
        if (model.palette_show_actions()) return false;
        if (model.has_active_tab() and model.palette_show_views()) return false;
        if (model.palette_server_rows().len > 0) return false;
        for (model.saved_frame_rows()) |fr| {
            if (morph_menu.fuzzyMatchScore(model.palette_query.text(), fr.name, fr.summary) != null) return false;
        }
        return true;
    }

    pub fn status_drip_shown(model: *const Model) bool {
        return model.morph.surface == .status_drip;
    }

    pub fn status_drip_summary(model: *const Model) []const u8 {
        if (model.status_drip_summary_len > 0) return model.status_drip_summary_buf[0..model.status_drip_summary_len];
        return "Fleet ready · Click a server to connect";
    }

    pub fn status_drip_cta_label(model: *const Model) []const u8 {
        return if (model.has_active_tab()) "Monitor" else "Servers";
    }

    pub fn top_drip_shown(model: *const Model) bool {
        return model.morph.surface == .top_drip;
    }

    pub fn morph_panel_width(model: *const Model) f32 {
        return std.math.clamp(model.morph.width_spring.pos, 236.0, 460.0);
    }

    pub fn drip_telemetry_primary(model: *const Model) []const u8 {
        if (model.drip_telemetry_primary_len > 0) return model.drip_telemetry_primary_buf[0..model.drip_telemetry_primary_len];
        return "Oars local workspace";
    }

    pub fn drip_telemetry_secondary(model: *const Model) []const u8 {
        if (model.drip_telemetry_secondary_len > 0) return model.drip_telemetry_secondary_buf[0..model.drip_telemetry_secondary_len];
        return "Ready";
    }

    pub fn drip_is_root(model: *const Model) bool {
        return model.morph.subview == .root;
    }

    pub fn drip_is_servers(model: *const Model) bool {
        return model.morph.subview == .drip_servers;
    }

    pub fn drip_is_frames(model: *const Model) bool {
        return model.morph.subview == .drip_frames;
    }

    pub fn drip_is_layouts(model: *const Model) bool {
        return model.morph.subview == .drip_layouts;
    }

    pub fn saved_frames_empty(model: *const Model) bool {
        return model.saved_frame_rows_len == 0;
    }

    pub fn saved_frames_nonempty(model: *const Model) bool {
        return model.saved_frame_rows_len > 0;
    }

    pub fn saved_frame_rows(model: *const Model) []const SavedFrameRow {
        return model.saved_frame_rows_buf[0..model.saved_frame_rows_len];
    }

    pub fn saved_frames_count_label(model: *const Model) []const u8 {
        if (model.saved_frames_count_len > 0) return model.saved_frames_count_buf[0..model.saved_frames_count_len];
        return "0 frames";
    }

    pub fn frame_name_text(model: *const Model) []const u8 {
        return model.frame_name_buffer.text();
    }

    pub fn frame_save_has_error(model: *const Model) bool {
        return model.frame_save_error_len > 0;
    }

    pub fn frame_save_error_text(model: *const Model) []const u8 {
        return model.frame_save_error_buf[0..model.frame_save_error_len];
    }

    pub fn drip_drag_id(_: *const Model) u64 {
        return 1;
    }

    pub fn drip_is_dragging(model: *const Model) bool {
        return model.morph.dragging_handle;
    }

    pub fn drip_drag_hint(model: *const Model) []const u8 {
        if (model.drip_drag_hint_len > 0) return model.drip_drag_hint_buf[0..model.drip_drag_hint_len];
        return "Drop at left or right edge to dock · Top bar re-attaches";
    }

    pub fn drip_docked_top(model: *const Model) bool {
        return model.morph.dock_edge == .top;
    }

    pub fn drip_docked_left(model: *const Model) bool {
        return model.morph.dock_edge == .left;
    }

    pub fn drip_docked_right(model: *const Model) bool {
        return model.morph.dock_edge == .right;
    }

    pub fn edge_drawer_shown(model: *const Model) bool {
        return model.morph.surface == .edge_drawer;
    }

    pub fn edge_dock_overlay_visible(model: *const Model) bool {
        return model.morph.dragging_handle or model.morph.dock_edge != .top;
    }

    pub fn morph_whisper_visible(model: *const Model) bool {
        return model.morph.whisper_len > 0;
    }

    pub fn morph_whisper_text(model: *const Model) []const u8 {
        return model.morph.whisper();
    }

    pub fn layout_menu_is_save_frame(model: *const Model) bool {
        return model.layout_menu_open and model.morph.subview == .save_frame;
    }

    pub fn pane_menu_is_dock_subview(model: *const Model) bool {
        return model.pane_menu_pane_id != 0 and model.morph.subview == .pane_dock;
    }

    pub fn glass_look_is_liquid(model: *const Model) bool {
        return model.morph.glass_look == .liquid_glass;
    }

    pub fn glass_look_is_frosted(model: *const Model) bool {
        return model.morph.glass_look == .frosted;
    }

    pub fn glass_look_is_smoke(model: *const Model) bool {
        return model.morph.glass_look == .smoke;
    }

    pub fn glass_look_is_solid(model: *const Model) bool {
        return model.morph.glass_look == .solid;
    }

    pub fn glass_look_description(model: *const Model) []const u8 {
        return model.morph.glass_look.description();
    }

    pub fn hover_drip_enabled(model: *const Model) bool {
        return model.morph.hover_drip_enabled;
    }

    pub fn toast_has_action(model: *const Model) bool {
        return model.toast_action_kind != .none and model.toast_action_label_len > 0;
    }

    pub fn toast_action_label(model: *const Model) []const u8 {
        return model.toast_action_label_buf[0..model.toast_action_label_len];
    }

    pub fn toast_visible(model: *const Model) bool {
        return model.toast_len > 0;
    }

    pub fn toast_text(model: *const Model) []const u8 {
        return model.toast_buf[0..model.toast_len];
    }

    pub fn sidebar_expanded(model: *const Model) bool {
        return !model.sidebar_collapsed;
    }

    pub fn sidebar_width(model: *const Model) f32 {
        return if (model.sidebar_collapsed) 60 else 216;
    }

    pub fn sidebar_animated_width(model: *const Model) f32 {
        return std.math.clamp(model.morph.sidebar_spring.pos, 60.0, 216.0);
    }

    pub fn header_height(model: *const Model) f32 {
        return @max(40.0, model.chrome_top);
    }

    pub fn chrome_leading(model: *const Model) f32 {
        return model.chrome_leading_inset;
    }

    pub fn chrome_trailing(model: *const Model) f32 {
        return model.chrome_trailing_inset;
    }

    pub fn settings_shortcut(_: *const Model) []const u8 {
        return if (builtin.os.tag == .macos) "Cmd+," else "Ctrl+,";
    }

    pub fn is_terminal(model: *const Model) bool {
        return model.route == .terminal;
    }

    pub fn is_files(model: *const Model) bool {
        return model.route == .files;
    }

    pub fn is_monitor(model: *const Model) bool {
        return model.route == .monitor;
    }

    pub fn is_logs(model: *const Model) bool {
        return model.route == .logs;
    }

    pub fn is_scripts(model: *const Model) bool {
        return model.route == .scripts;
    }

    pub fn is_deploy(model: *const Model) bool {
        return model.route == .deploy;
    }

    pub fn is_keys(model: *const Model) bool {
        return model.route == .keys;
    }

    pub fn is_backups(model: *const Model) bool {
        return model.route == .backups;
    }

    pub fn is_ai(model: *const Model) bool {
        return model.route == .ai;
    }

    pub fn is_vnc(model: *const Model) bool {
        return model.route == .vnc;
    }

    pub fn is_history(model: *const Model) bool {
        return model.route == .history;
    }

    pub fn is_agent(model: *const Model) bool {
        return model.route == .agent;
    }

    pub fn is_settings(model: *const Model) bool {
        return model.settings_open;
    }

    pub fn is_system_theme(model: *const Model) bool {
        return model.theme_pref == .system;
    }

    pub fn is_light(model: *const Model) bool {
        return model.theme_pref == .light;
    }

    pub fn is_dark(model: *const Model) bool {
        return model.theme_pref == .dark;
    }

    pub fn trust_fingerprint(model: *const Model) []const u8 {
        return model.trust_fingerprint_buf[0..model.trust_fingerprint_len];
    }

    pub fn trust_old_fingerprint(model: *const Model) []const u8 {
        return model.trust_old_buf[0..model.trust_old_len];
    }

    pub fn trust_algorithm(model: *const Model) []const u8 {
        return model.trust_algorithm_buf[0..model.trust_algorithm_len];
    }

    pub fn trust_host(model: *const Model) []const u8 {
        return model.trust_host_buf[0..model.trust_host_len];
    }

    pub fn password_text(model: *const Model) []const u8 {
        return model.password_buffer.text();
    }

    pub fn editor_name_text(model: *const Model) []const u8 {
        return model.editor_name_buffer.text();
    }

    pub fn editor_host_text(model: *const Model) []const u8 {
        return model.editor_host_buffer.text();
    }

    pub fn editor_user_text(model: *const Model) []const u8 {
        return model.editor_user_buffer.text();
    }

    pub fn editor_port_text(model: *const Model) []const u8 {
        return model.editor_port_buffer.text();
    }

    pub fn editor_key_text(model: *const Model) []const u8 {
        return model.editor_key_buffer.text();
    }

    pub fn editor_secret_text(model: *const Model) []const u8 {
        return model.editor_secret_buffer.text();
    }

    pub fn editor_passphrase_visible(model: *const Model) bool {
        return model.editor_auth == .key and model.editor_key_has_passphrase;
    }

    pub fn editor_dialog_height(model: *const Model) f32 {
        return if (model.editor_has_jump_candidates()) 572.0 else 492.0;
    }

    pub fn editor_group_text(model: *const Model) []const u8 {
        return model.editor_group_buffer.text();
    }

    pub fn editor_tags_text(model: *const Model) []const u8 {
        return model.editor_tags_buffer.text();
    }

    pub fn editor_is_password(model: *const Model) bool {
        return model.editor_auth == .password;
    }

    pub fn editor_is_key(model: *const Model) bool {
        return model.editor_auth == .key;
    }

    pub fn editor_is_agent(model: *const Model) bool {
        return model.editor_auth == .agent;
    }

    pub fn editor_has_via(model: *const Model) bool {
        return model.editor_via_id_len > 0;
    }

    pub fn editor_has_jump_candidates(model: *const Model) bool {
        if (model.editor_via_id_len > 0) return true;
        const orig = model.editor_original_buf[0..model.editor_original_len];
        for (model.servers) |srv| {
            if (orig.len == 0 or !std.mem.eql(u8, srv.id, orig)) return true;
        }
        return false;
    }

    pub fn editor_via_label(model: *const Model) []const u8 {
        if (model.editor_via_id_len == 0) return "None (Direct)";
        const via_id = model.editor_via_id_buf[0..model.editor_via_id_len];
        const found = findServer(model, via_id);
        return if (found.id.len > 0) found.name else via_id;
    }

    pub fn editor_editing(model: *const Model) bool {
        return model.editor_original_len > 0;
    }

    pub fn editor_has_error(model: *const Model) bool {
        return model.editor_error_len > 0;
    }

    pub fn editor_error(model: *const Model) []const u8 {
        return model.editor_error_buf[0..model.editor_error_len];
    }

    pub fn monitor_has_error(model: *const Model) bool {
        const session = model.activeSession() orelse return false;
        return session.monitor_snapshot.probe_error != null;
    }

    pub fn monitor_error_text(model: *const Model) []const u8 {
        const session = model.activeSession() orelse return "";
        return session.monitor_snapshot.probe_error orelse "";
    }

    pub fn monitor_cpu_percent(model: *const Model) u32 {
        const session = model.activeSession() orelse return 0;
        const value = session.monitor_snapshot.cpu.utilization_pct orelse 0;
        return @intFromFloat(@round(@max(0, @min(100, value))));
    }

    pub fn monitor_mem_percent(model: *const Model) u32 {
        const session = model.activeSession() orelse return 0;
        const used = session.monitor_snapshot.mem.used_bytes;
        const total = session.monitor_snapshot.mem.total_bytes;
        if (total == 0) return 0;
        return @intCast(@min(100, used * 100 / total));
    }

    pub fn monitor_disk_percent(model: *const Model) u32 {
        const session = model.activeSession() orelse return 0;
        const used = session.monitor_snapshot.disk.used_bytes;
        const total = session.monitor_snapshot.disk.total_bytes;
        if (total == 0) return 0;
        return @intCast(@min(100, used * 100 / total));
    }

    pub fn monitor_cores(model: *const Model) u32 {
        const session = model.activeSession() orelse return 0;
        return session.monitor_snapshot.cpu.cores;
    }

    pub fn monitor_load_1(model: *const Model) f32 {
        const session = model.activeSession() orelse return 0;
        return session.monitor_snapshot.cpu.load_1;
    }

    pub fn monitor_uptime_seconds(model: *const Model) u64 {
        const session = model.activeSession() orelse return 0;
        return session.monitor_snapshot.cpu.uptime_sec;
    }

    pub fn monitor_processes(model: *const Model) []const monitor.Process {
        const session = model.activeSession() orelse return &.{};
        return session.monitor_snapshot.processes;
    }

    pub fn is_workspace_single(model: *const Model) bool {
        return model.workspace_plan.mode == .single;
    }

    pub fn is_workspace_split_h(model: *const Model) bool {
        return model.workspace_plan.mode == .split_h;
    }

    pub fn is_workspace_split_v(model: *const Model) bool {
        return model.workspace_plan.mode == .split_v;
    }

    pub fn split_main(model: *const Model) f32 {
        return model.workspace_plan.main_fraction;
    }

    pub fn split_a(model: *const Model) f32 {
        return model.workspace_plan.a_fraction;
    }

    pub fn split_b(model: *const Model) f32 {
        return model.workspace_plan.b_fraction;
    }

    pub fn a_is_split_h(model: *const Model) bool {
        return model.workspace_plan.a_split_h;
    }

    pub fn a_has_second(model: *const Model) bool {
        return model.workspace_plan.a_count >= 2;
    }

    pub fn a_has_third(model: *const Model) bool {
        return model.workspace_plan.a_count >= 3;
    }

    pub fn a_grow_0(model: *const Model) f32 {
        return model.workspace_plan.a_grow[0];
    }

    pub fn a_grow_1(model: *const Model) f32 {
        return model.workspace_plan.a_grow[1];
    }

    pub fn a_grow_2(model: *const Model) f32 {
        return model.workspace_plan.a_grow[2];
    }

    pub fn b_is_split_h(model: *const Model) bool {
        return model.workspace_plan.b_split_h;
    }

    pub fn b_has_second(model: *const Model) bool {
        return model.workspace_plan.b_count >= 2;
    }

    pub fn b_has_third(model: *const Model) bool {
        return model.workspace_plan.b_count >= 3;
    }

    pub fn b_grow_0(model: *const Model) f32 {
        return model.workspace_plan.b_grow[0];
    }

    pub fn b_grow_1(model: *const Model) f32 {
        return model.workspace_plan.b_grow[1];
    }

    pub fn b_grow_2(model: *const Model) f32 {
        return model.workspace_plan.b_grow[2];
    }

    pub fn v_has_second(model: *const Model) bool {
        return model.workspace_plan.v_band_count >= 2;
    }

    pub fn v_has_third(model: *const Model) bool {
        return model.workspace_plan.v_band_count >= 3;
    }

    pub fn v_has_fourth(model: *const Model) bool {
        return model.workspace_plan.v_band_count >= 4;
    }

    pub fn v_grow_0(model: *const Model) f32 {
        return model.workspace_plan.v_grow[0];
    }

    pub fn v_grow_1(model: *const Model) f32 {
        return model.workspace_plan.v_grow[1];
    }

    pub fn v_grow_2(model: *const Model) f32 {
        return model.workspace_plan.v_grow[2];
    }

    pub fn v_grow_3(model: *const Model) f32 {
        return model.workspace_plan.v_grow[3];
    }

    fn slotPaneSlice(model: *const Model, slot: workspace.SlotId) []const PaneView {
        const index = @intFromEnum(slot);
        return model.slot_panes[index][0..model.slot_pane_lens[index]];
    }

    fn slotGroupTabsSlice(model: *const Model, slot: workspace.SlotId) []const GroupTabView {
        const index = @intFromEnum(slot);
        return model.slot_group_tabs[index][0..model.slot_group_tab_lens[index]];
    }

    fn slotPeersSlice(model: *const Model, slot: workspace.SlotId) []const PeerDockView {
        const index = @intFromEnum(slot);
        return model.slot_peers[index][0..model.slot_peer_lens[index]];
    }

    fn slotProcessesSlice(model: *const Model, slot: workspace.SlotId, arena: std.mem.Allocator) []const ProcessViewRow {
        const tab_index = model.slot_tab_indices[@intFromEnum(slot)];
        if (tab_index >= model.tabs_len) return &.{};
        const procs = model.tabs[tab_index].session.monitor_snapshot.processes;
        if (procs.len == 0) return &.{};
        const out = arena.alloc(ProcessViewRow, procs.len) catch return &.{};
        for (procs, 0..) |proc, i| {
            out[i] = .{
                .pid = proc.pid,
                .pid_text = std.fmt.allocPrint(arena, "{d}", .{proc.pid}) catch "",
                .name = proc.name,
                .cpu_text = if (proc.cpu) |v| (std.fmt.allocPrint(arena, "{d:.1}%", .{v}) catch "--") else "--",
                .mem_text = if (proc.mem) |v| (std.fmt.allocPrint(arena, "{d:.1}%", .{v}) catch "--") else "--",
            };
        }
        return out;
    }

    fn slotCpuSeries(model: *const Model, slot: workspace.SlotId) []const f32 {
        const tab_index = model.slot_tab_indices[@intFromEnum(slot)];
        if (tab_index >= model.tabs_len) return &.{};
        return &model.tabs[tab_index].session.monitor_cpu_history;
    }

    fn slotMemSeries(model: *const Model, slot: workspace.SlotId) []const f32 {
        const tab_index = model.slot_tab_indices[@intFromEnum(slot)];
        if (tab_index >= model.tabs_len) return &.{};
        return &model.tabs[tab_index].session.monitor_mem_history;
    }

    fn slotDiskSeries(model: *const Model, slot: workspace.SlotId) []const f32 {
        const tab_index = model.slot_tab_indices[@intFromEnum(slot)];
        if (tab_index >= model.tabs_len) return &.{};
        return &model.tabs[tab_index].session.monitor_disk_history;
    }

    pub fn slot_a0(model: *const Model) []const PaneView {
        return model.slotPaneSlice(.a0);
    }
    pub fn slot_a1(model: *const Model) []const PaneView {
        return model.slotPaneSlice(.a1);
    }
    pub fn slot_a2(model: *const Model) []const PaneView {
        return model.slotPaneSlice(.a2);
    }
    pub fn slot_b0(model: *const Model) []const PaneView {
        return model.slotPaneSlice(.b0);
    }
    pub fn slot_b1(model: *const Model) []const PaneView {
        return model.slotPaneSlice(.b1);
    }
    pub fn slot_b2(model: *const Model) []const PaneView {
        return model.slotPaneSlice(.b2);
    }

    pub fn slot_a0_tabs(model: *const Model) []const GroupTabView {
        return model.slotGroupTabsSlice(.a0);
    }
    pub fn slot_a1_tabs(model: *const Model) []const GroupTabView {
        return model.slotGroupTabsSlice(.a1);
    }
    pub fn slot_a2_tabs(model: *const Model) []const GroupTabView {
        return model.slotGroupTabsSlice(.a2);
    }
    pub fn slot_b0_tabs(model: *const Model) []const GroupTabView {
        return model.slotGroupTabsSlice(.b0);
    }
    pub fn slot_b1_tabs(model: *const Model) []const GroupTabView {
        return model.slotGroupTabsSlice(.b1);
    }
    pub fn slot_b2_tabs(model: *const Model) []const GroupTabView {
        return model.slotGroupTabsSlice(.b2);
    }

    pub fn slot_a0_peers(model: *const Model) []const PeerDockView {
        return model.slotPeersSlice(.a0);
    }
    pub fn slot_a1_peers(model: *const Model) []const PeerDockView {
        return model.slotPeersSlice(.a1);
    }
    pub fn slot_a2_peers(model: *const Model) []const PeerDockView {
        return model.slotPeersSlice(.a2);
    }
    pub fn slot_b0_peers(model: *const Model) []const PeerDockView {
        return model.slotPeersSlice(.b0);
    }
    pub fn slot_b1_peers(model: *const Model) []const PeerDockView {
        return model.slotPeersSlice(.b1);
    }
    pub fn slot_b2_peers(model: *const Model) []const PeerDockView {
        return model.slotPeersSlice(.b2);
    }

    pub fn slot_a0_processes(model: *const Model, arena: std.mem.Allocator) []const ProcessViewRow {
        return model.slotProcessesSlice(.a0, arena);
    }
    pub fn slot_a1_processes(model: *const Model, arena: std.mem.Allocator) []const ProcessViewRow {
        return model.slotProcessesSlice(.a1, arena);
    }
    pub fn slot_a2_processes(model: *const Model, arena: std.mem.Allocator) []const ProcessViewRow {
        return model.slotProcessesSlice(.a2, arena);
    }
    pub fn slot_b0_processes(model: *const Model, arena: std.mem.Allocator) []const ProcessViewRow {
        return model.slotProcessesSlice(.b0, arena);
    }
    pub fn slot_b1_processes(model: *const Model, arena: std.mem.Allocator) []const ProcessViewRow {
        return model.slotProcessesSlice(.b1, arena);
    }
    pub fn slot_b2_processes(model: *const Model, arena: std.mem.Allocator) []const ProcessViewRow {
        return model.slotProcessesSlice(.b2, arena);
    }

    pub fn slot_a0_cpu_series(model: *const Model) []const f32 {
        return model.slotCpuSeries(.a0);
    }
    pub fn slot_a1_cpu_series(model: *const Model) []const f32 {
        return model.slotCpuSeries(.a1);
    }
    pub fn slot_a2_cpu_series(model: *const Model) []const f32 {
        return model.slotCpuSeries(.a2);
    }
    pub fn slot_b0_cpu_series(model: *const Model) []const f32 {
        return model.slotCpuSeries(.b0);
    }
    pub fn slot_b1_cpu_series(model: *const Model) []const f32 {
        return model.slotCpuSeries(.b1);
    }
    pub fn slot_b2_cpu_series(model: *const Model) []const f32 {
        return model.slotCpuSeries(.b2);
    }

    pub fn slot_a0_mem_series(model: *const Model) []const f32 {
        return model.slotMemSeries(.a0);
    }
    pub fn slot_a1_mem_series(model: *const Model) []const f32 {
        return model.slotMemSeries(.a1);
    }
    pub fn slot_a2_mem_series(model: *const Model) []const f32 {
        return model.slotMemSeries(.a2);
    }
    pub fn slot_b0_mem_series(model: *const Model) []const f32 {
        return model.slotMemSeries(.b0);
    }
    pub fn slot_b1_mem_series(model: *const Model) []const f32 {
        return model.slotMemSeries(.b1);
    }
    pub fn slot_b2_mem_series(model: *const Model) []const f32 {
        return model.slotMemSeries(.b2);
    }

    pub fn slot_a0_disk_series(model: *const Model) []const f32 {
        return model.slotDiskSeries(.a0);
    }
    pub fn slot_a1_disk_series(model: *const Model) []const f32 {
        return model.slotDiskSeries(.a1);
    }
    pub fn slot_a2_disk_series(model: *const Model) []const f32 {
        return model.slotDiskSeries(.a2);
    }
    pub fn slot_b0_disk_series(model: *const Model) []const f32 {
        return model.slotDiskSeries(.b0);
    }
    pub fn slot_b1_disk_series(model: *const Model) []const f32 {
        return model.slotDiskSeries(.b1);
    }
    pub fn slot_b2_disk_series(model: *const Model) []const f32 {
        return model.slotDiskSeries(.b2);
    }

    fn slotFilesSlice(model: *const Model, slot: workspace.SlotId) []const RemoteFileRow {
        const tab_index = model.slot_tab_indices[@intFromEnum(slot)];
        if (tab_index >= model.tabs_len) return &.{};
        return model.tabs[tab_index].session.files_rows;
    }

    pub fn slot_a0_files(model: *const Model) []const RemoteFileRow {
        return model.slotFilesSlice(.a0);
    }
    pub fn slot_a1_files(model: *const Model) []const RemoteFileRow {
        return model.slotFilesSlice(.a1);
    }
    pub fn slot_a2_files(model: *const Model) []const RemoteFileRow {
        return model.slotFilesSlice(.a2);
    }
    pub fn slot_b0_files(model: *const Model) []const RemoteFileRow {
        return model.slotFilesSlice(.b0);
    }
    pub fn slot_b1_files(model: *const Model) []const RemoteFileRow {
        return model.slotFilesSlice(.b1);
    }
    pub fn slot_b2_files(model: *const Model) []const RemoteFileRow {
        return model.slotFilesSlice(.b2);
    }

    pub fn local_files_shown(model: *const Model) bool {
        return model.local_files_open;
    }

    pub fn local_toggle_label(model: *const Model) []const u8 {
        return if (model.local_files_open) "Hide local" else "Local files";
    }

    pub fn local_dir_path(model: *const Model) []const u8 {
        return if (model.local_dir_len == 0) "/" else model.local_dir_buf[0..model.local_dir_len];
    }

    pub fn local_files_rows(model: *const Model) []const LocalFileRow {
        return model.local_rows;
    }

    pub fn local_files_empty(model: *const Model) bool {
        return model.local_rows.len == 0;
    }

    pub fn local_has_error(model: *const Model) bool {
        return model.local_error_len > 0;
    }

    pub fn local_error_text(model: *const Model) []const u8 {
        return model.local_error_buf[0..model.local_error_len];
    }

    pub fn files_dialog_visible(model: *const Model) bool {
        return model.files_dialog_kind != .none;
    }

    pub fn files_dialog_title(model: *const Model) []const u8 {
        return switch (model.files_dialog_kind) {
            .none => "",
            .mkdir => "New folder",
            .rename => "Rename",
            .delete => "Delete remote item",
            .goto_path => "Go to remote path",
        };
    }

    pub fn files_dialog_prompt(model: *const Model) []const u8 {
        return switch (model.files_dialog_kind) {
            .none => "",
            .mkdir => "Create a new folder in the current remote directory.",
            .rename => "Enter the new name for this item.",
            .delete => "This permanently removes the remote file or folder.",
            .goto_path => "Enter an absolute or relative remote directory path.",
        };
    }

    pub fn files_dialog_needs_input(model: *const Model) bool {
        return model.files_dialog_kind != .none and model.files_dialog_kind != .delete;
    }

    pub fn files_dialog_is_delete(model: *const Model) bool {
        return model.files_dialog_kind == .delete;
    }

    pub fn files_dialog_target(model: *const Model) []const u8 {
        return model.files_dialog_target_buf[0..model.files_dialog_target_len];
    }

    pub fn files_dialog_input_text(model: *const Model) []const u8 {
        return model.files_dialog_input.text();
    }

    pub fn files_dialog_submit_label(model: *const Model) []const u8 {
        return switch (model.files_dialog_kind) {
            .none => "OK",
            .mkdir => "Create folder",
            .rename => "Rename",
            .delete => "Delete permanently",
            .goto_path => "Go",
        };
    }

    pub fn files_dialog_has_error(model: *const Model) bool {
        return model.files_dialog_error_len > 0;
    }

    pub fn files_dialog_error(model: *const Model) []const u8 {
        return model.files_dialog_error_buf[0..model.files_dialog_error_len];
    }

    pub fn file_editor_visible(model: *const Model) bool {
        return model.file_editor_open;
    }

    pub fn file_editor_path(model: *const Model) []const u8 {
        return model.file_editor_path_buf[0..model.file_editor_path_len];
    }

    pub fn file_editor_text(model: *const Model) []const u8 {
        return model.file_editor_buffer.text();
    }

    pub fn file_editor_has_error(model: *const Model) bool {
        return model.file_editor_error_len > 0;
    }

    pub fn file_editor_error(model: *const Model) []const u8 {
        return model.file_editor_error_buf[0..model.file_editor_error_len];
    }

    pub fn file_editor_status(model: *const Model) []const u8 {
        if (model.file_editor_saving) return "Saving...";
        if (model.file_editor_dirty) return "Unsaved changes";
        return "Saved";
    }

    pub fn layout_menu_shown(model: *const Model) bool {
        return model.layout_menu_open;
    }

    pub fn layout_is_balanced(model: *const Model) bool {
        return model.layout_variant == .balanced;
    }

    pub fn layout_is_columns(model: *const Model) bool {
        return model.layout_variant == .columns;
    }

    pub fn layout_is_focus(model: *const Model) bool {
        return model.layout_variant == .focus;
    }

    pub fn layout_default_label(model: *const Model) []const u8 {
        return if (model.layout_variant == model.default_layout_variant) "Current default" else "Use as default";
    }

    pub fn layout_variant_label(model: *const Model) []const u8 {
        return model.layout_variant.label();
    }

    pub fn is_focused(model: *const Model) bool {
        return model.focused_pane_id != 0;
    }

    pub fn workspace_has_pages(model: *const Model) bool {
        return !model.is_focused() and model.workspace_plan.page_count > 1;
    }

    pub fn workspace_page_number(model: *const Model) u32 {
        return @intCast(model.workspace_plan.page_index + 1);
    }

    pub fn workspace_page_total(model: *const Model) u32 {
        return @intCast(@max(1, model.workspace_plan.page_count));
    }

    pub fn workspace_footer_hint(model: *const Model) []const u8 {
        if (model.drag_hint_len > 0) return model.drag_hint_buf[0..model.drag_hint_len];
        if (model.focused_pane_id != 0) return "Focus mode · Press Escape or click Exit focus to restore workspace";
        return "Drag a header to split or group · Double-click to focus";
    }

    pub fn logs_source_rows(model: *const Model) []const LogSourceViewRow {
        return model.logs_source_rows_data;
    }

    pub fn logs_line_rows(model: *const Model) []const LogLineViewRow {
        return model.logs_line_rows_data;
    }

    pub fn logs_search_text(model: *const Model) []const u8 {
        return model.logs_search_buffer.text();
    }

    pub fn logs_custom_path_text(model: *const Model) []const u8 {
        return model.logs_custom_path_buffer.text();
    }

    pub fn history_rows(model: *const Model) []const HistoryViewRow {
        return model.history_rows_data;
    }

    pub fn audit_rows(model: *const Model) []const AuditViewRow {
        return model.audit_rows_data;
    }

    pub fn recent_activity_rows(model: *const Model) []const RecentActivityRow {
        return model.recent_activity_rows_data;
    }

    pub fn history_search_text(model: *const Model) []const u8 {
        return model.history_search_buffer.text();
    }

    pub fn history_showing_commands(model: *const Model) bool {
        return !model.history_tab_is_audit;
    }

    pub fn history_showing_audit(model: *const Model) bool {
        return model.history_tab_is_audit;
    }

    pub fn history_rows_empty(model: *const Model) bool {
        return model.history_rows_data.len == 0;
    }

    pub fn audit_rows_empty(model: *const Model) bool {
        return model.audit_rows_data.len == 0;
    }

    pub fn recent_activity_empty(model: *const Model) bool {
        return model.recent_activity_rows_data.len == 0;
    }

    pub fn history_count(model: *const Model) u32 {
        return @intCast(model.history_rows_data.len);
    }

    pub fn audit_count(model: *const Model) u32 {
        return @intCast(model.audit_rows_data.len);
    }

    pub fn history_clear_label(model: *const Model) []const u8 {
        if (model.history_confirm_clear) return "Confirm clear";
        return if (model.history_tab_is_audit) "Clear audit" else "Clear history";
    }

    pub fn automation_showing_scripts(model: *const Model) bool {
        return !model.automation_tab_is_deploy;
    }

    pub fn automation_showing_deploy(model: *const Model) bool {
        return model.automation_tab_is_deploy;
    }

    pub fn scripts_rows(model: *const Model) []const ScriptViewRow {
        return model.scripts_rows_data;
    }

    pub fn scripts_empty(model: *const Model) bool {
        return model.scripts_rows_data.len == 0;
    }

    pub fn scripts_count(model: *const Model) u32 {
        return @intCast(model.scripts_rows_data.len);
    }

    pub fn selected_script_present(model: *const Model) bool {
        return findSelectedScript(model) != null;
    }

    pub fn selected_script_name(model: *const Model) []const u8 {
        const sc = findSelectedScript(model) orelse return "No script selected";
        return sc.name;
    }

    pub fn selected_script_desc(model: *const Model) []const u8 {
        const sc = findSelectedScript(model) orelse return "Create or select a saved script to run on a server or broadcast across your fleet.";
        return if (sc.description.len > 0) sc.description else "Shell script ready to execute over SSH.";
    }

    pub fn selected_script_body(model: *const Model) []const u8 {
        const sc = findSelectedScript(model) orelse return "";
        return sc.body;
    }

    pub fn script_run_visible(model: *const Model) bool {
        return model.script_run_active or model.script_run_header_len > 0;
    }

    pub fn script_run_running(model: *const Model) bool {
        return model.script_run_active;
    }

    pub fn script_run_ok(model: *const Model) bool {
        return !model.script_run_active and model.script_run_ok_flag;
    }

    pub fn script_run_failed(model: *const Model) bool {
        return !model.script_run_active and model.script_run_failed_flag;
    }

    pub fn script_run_header(model: *const Model) []const u8 {
        return model.script_run_header_buf[0..model.script_run_header_len];
    }

    pub fn script_run_status_text(model: *const Model) []const u8 {
        if (model.script_run_status_len > 0) return model.script_run_status_buf[0..model.script_run_status_len];
        return if (model.script_run_active) "Running..." else "Idle";
    }

    pub fn script_run_has_output(model: *const Model) bool {
        return model.script_run_output_len > 0;
    }

    pub fn script_run_output(model: *const Model) []const u8 {
        return model.script_run_output_buf[0..model.script_run_output_len];
    }

    pub fn script_run_has_error(model: *const Model) bool {
        return model.script_run_error_len > 0;
    }

    pub fn script_run_error(model: *const Model) []const u8 {
        return model.script_run_error_buf[0..model.script_run_error_len];
    }

    pub fn script_editor_visible(model: *const Model) bool {
        return model.script_editor_open;
    }

    pub fn script_editor_editing(model: *const Model) bool {
        return model.script_editor_id_len > 0;
    }

    pub fn script_editor_confirm_delete_shown(model: *const Model) bool {
        return model.script_editor_confirm_delete;
    }

    pub fn script_editor_name_text(model: *const Model) []const u8 {
        return model.script_editor_name.text();
    }

    pub fn script_editor_desc_text(model: *const Model) []const u8 {
        return model.script_editor_description.text();
    }

    pub fn script_editor_body_text(model: *const Model) []const u8 {
        return model.script_editor_body.text();
    }

    pub fn script_editor_has_error(model: *const Model) bool {
        return model.script_editor_error_len > 0;
    }

    pub fn script_editor_error(model: *const Model) []const u8 {
        return model.script_editor_error_buf[0..model.script_editor_error_len];
    }

    pub fn broadcast_visible(model: *const Model) bool {
        return model.active_broadcast_job_id != 0 and model.broadcast_rows_data.len > 0;
    }

    pub fn broadcast_is_running(model: *const Model) bool {
        return model.broadcast_running;
    }

    pub fn broadcast_script_name(model: *const Model) []const u8 {
        return model.broadcast_script_name_buf[0..model.broadcast_script_name_len];
    }

    pub fn broadcast_summary_text(model: *const Model) []const u8 {
        return if (model.broadcast_summary_len > 0)
            model.broadcast_summary_buf[0..model.broadcast_summary_len]
        else
            "No broadcast run yet.";
    }

    pub fn broadcast_rows(model: *const Model) []const BroadcastTargetViewRow {
        return model.broadcast_rows_data;
    }

    pub fn deploy_profile_rows(model: *const Model) []const DeployProfileViewRow {
        return model.deploy_profile_rows_data;
    }

    pub fn deploy_profiles_empty(model: *const Model) bool {
        return model.deploy_profile_rows_data.len == 0;
    }

    pub fn deploy_profiles_count(model: *const Model) u32 {
        return @intCast(model.deploy_profile_rows_data.len);
    }

    pub fn selected_deploy_present(model: *const Model) bool {
        return findSelectedDeployProfile(model) != null;
    }

    pub fn selected_deploy_name(model: *const Model) []const u8 {
        const app = findSelectedDeployProfile(model) orelse return "No deployment profile selected";
        return app.name;
    }

    pub fn selected_deploy_meta(model: *const Model) []const u8 {
        if (model.selected_deploy_meta_len > 0) return model.selected_deploy_meta_buf[0..model.selected_deploy_meta_len];
        return "Create a deployment profile to preview steps, run preflight checks, and deploy.";
    }

    pub fn deploy_preflight_is_running(model: *const Model) bool {
        return model.deploy_preflight_running;
    }

    pub fn deploy_preflight_is_ready(model: *const Model) bool {
        return model.deploy_preflight_ready;
    }

    pub fn deploy_preflight_status_text(model: *const Model) []const u8 {
        if (model.deploy_preflight_status_len > 0) return model.deploy_preflight_status_buf[0..model.deploy_preflight_status_len];
        return "Run Preflight Check to verify OS, tools, repository, ports, and runtime.";
    }

    pub fn deploy_issue_rows(model: *const Model) []const DeployIssueViewRow {
        return model.deploy_issue_rows_data;
    }

    pub fn deploy_has_issues(model: *const Model) bool {
        return model.deploy_issue_rows_data.len > 0;
    }

    pub fn deploy_plan_rows(model: *const Model) []const DeployPlanStepViewRow {
        return model.deploy_plan_rows_data;
    }

    pub fn deploy_plan_empty(model: *const Model) bool {
        return model.deploy_plan_rows_data.len == 0;
    }

    pub fn deploy_run_is_active(model: *const Model) bool {
        return model.deploy_run_active;
    }

    pub fn deploy_run_status_text(model: *const Model) []const u8 {
        if (model.deploy_run_status_len > 0) return model.deploy_run_status_buf[0..model.deploy_run_status_len];
        return "Ready to deploy";
    }

    pub fn deploy_run_has_output(model: *const Model) bool {
        return model.deploy_run_output_len > 0;
    }

    pub fn deploy_run_output(model: *const Model) []const u8 {
        return model.deploy_run_output_buf[0..model.deploy_run_output_len];
    }

    pub fn deploy_can_rollback(model: *const Model) bool {
        if (model.deploy_rollback_tracker) |*rb| return rb.canRollback();
        return false;
    }

    pub fn deploy_rollback_is_running(model: *const Model) bool {
        return model.deploy_rollback_running;
    }

    pub fn deploy_rollback_has_status(model: *const Model) bool {
        return model.deploy_rollback_status_len > 0;
    }

    pub fn deploy_rollback_status_text(model: *const Model) []const u8 {
        return model.deploy_rollback_status_buf[0..model.deploy_rollback_status_len];
    }

    pub fn deploy_history_rows(model: *const Model) []const DeployHistoryViewRow {
        return model.deploy_history_rows_data;
    }

    pub fn deploy_history_empty(model: *const Model) bool {
        return model.deploy_history_rows_data.len == 0;
    }

    pub fn deploy_editor_visible(model: *const Model) bool {
        return model.deploy_editor_open;
    }

    pub fn deploy_editor_editing(model: *const Model) bool {
        return model.deploy_editor_id_len > 0;
    }

    pub fn deploy_editor_confirm_delete_shown(model: *const Model) bool {
        return model.deploy_editor_confirm_delete;
    }

    pub fn deploy_editor_name_text(model: *const Model) []const u8 {
        return model.deploy_editor_name.text();
    }

    pub fn deploy_editor_is_node(model: *const Model) bool {
        return model.deploy_editor_type == 0;
    }

    pub fn deploy_editor_is_static(model: *const Model) bool {
        return model.deploy_editor_type == 1;
    }

    pub fn deploy_editor_is_custom(model: *const Model) bool {
        return model.deploy_editor_type == 2;
    }

    pub fn deploy_editor_needs_port(model: *const Model) bool {
        return model.deploy_editor_type != 1;
    }

    pub fn deploy_editor_repo_text(model: *const Model) []const u8 {
        return model.deploy_editor_repo.text();
    }

    pub fn deploy_editor_branch_text(model: *const Model) []const u8 {
        return model.deploy_editor_branch.text();
    }

    pub fn deploy_editor_folder_text(model: *const Model) []const u8 {
        return model.deploy_editor_folder.text();
    }

    pub fn deploy_editor_domain_text(model: *const Model) []const u8 {
        return model.deploy_editor_domain.text();
    }

    pub fn deploy_editor_port_text(model: *const Model) []const u8 {
        return model.deploy_editor_port.text();
    }

    pub fn deploy_editor_build_text(model: *const Model) []const u8 {
        return model.deploy_editor_build.text();
    }

    pub fn deploy_editor_start_text(model: *const Model) []const u8 {
        return model.deploy_editor_start.text();
    }

    pub fn deploy_editor_start_label(model: *const Model) []const u8 {
        return switch (model.deploy_editor_type) {
            1 => "Build output folder (e.g. dist)",
            2 => "Start command (e.g. npm start)",
            else => "Entry file (e.g. index.js)",
        };
    }

    pub fn deploy_editor_has_error(model: *const Model) bool {
        return model.deploy_editor_error_len > 0;
    }

    pub fn deploy_editor_error(model: *const Model) []const u8 {
        return model.deploy_editor_error_buf[0..model.deploy_editor_error_len];
    }

    // --- Slice 3.3: Security (Keys & Access), Backups, Vault, Updates, Fleet Rollups ---

    pub fn security_showing_keys(model: *const Model) bool {
        return !model.security_tab_is_access;
    }

    pub fn security_showing_access(model: *const Model) bool {
        return model.security_tab_is_access;
    }

    pub fn keys_source_path_text(model: *const Model) []const u8 {
        return model.keys_source_path.text();
    }

    pub fn keys_comment_text(model: *const Model) []const u8 {
        return model.keys_comment_buf.text();
    }

    pub fn keys_pubkey_text(model: *const Model) []const u8 {
        return model.keys_pubkey_buf.text();
    }

    pub fn keys_options_text(model: *const Model) []const u8 {
        return model.keys_options_buf.text();
    }

    pub fn keys_rows(model: *const Model) []const SshKeyViewRow {
        return model.keys_rows_data;
    }

    pub fn keys_empty(model: *const Model) bool {
        return model.keys_rows_data.len == 0;
    }

    pub fn keys_count(model: *const Model) u32 {
        return @intCast(model.keys_rows_data.len);
    }

    pub fn keys_is_scanning(model: *const Model) bool {
        return model.keys_scanning;
    }

    pub fn keys_is_applying(model: *const Model) bool {
        return model.keys_applying;
    }

    pub fn keys_status_text(model: *const Model) []const u8 {
        if (model.keys_status_len > 0) return model.keys_status_buf[0..model.keys_status_len];
        return "Click Scan keys to read remote authorized_keys.";
    }

    pub fn keys_has_error(model: *const Model) bool {
        return model.keys_error_len > 0;
    }

    pub fn keys_error_text(model: *const Model) []const u8 {
        return model.keys_error_buf[0..model.keys_error_len];
    }

    pub fn keys_plan_visible(model: *const Model) bool {
        return model.keys_pending_plan != null;
    }

    pub fn keys_plan_summary(model: *const Model) []const u8 {
        return model.keys_plan_summary_buf[0..model.keys_plan_summary_len];
    }

    pub fn keys_plan_command(model: *const Model) []const u8 {
        if (model.keys_pending_plan) |*plan| return singleLinePreview(plan.command, 220);
        return "";
    }

    pub fn keys_plan_fingerprint(model: *const Model) []const u8 {
        if (model.keys_pending_plan) |*plan| return plan.fingerprint_sha256;
        return "";
    }

    pub fn access_is_auditing(model: *const Model) bool {
        return model.access_auditing;
    }

    pub fn access_is_applying(model: *const Model) bool {
        return model.access_applying;
    }

    pub fn access_status_text(model: *const Model) []const u8 {
        if (model.access_status_len > 0) return model.access_status_buf[0..model.access_status_len];
        return "Click Audit access to inspect remote login accounts, sudo policy, and sshd configuration.";
    }

    pub fn access_has_error(model: *const Model) bool {
        return model.access_error_len > 0;
    }

    pub fn access_error_text(model: *const Model) []const u8 {
        return model.access_error_buf[0..model.access_error_len];
    }

    pub fn access_user_rows(model: *const Model) []const RemoteUserViewRow {
        return model.access_user_rows_data;
    }

    pub fn access_users_empty(model: *const Model) bool {
        return model.access_user_rows_data.len == 0;
    }

    pub fn access_users_count(model: *const Model) u32 {
        return @intCast(model.access_user_rows_data.len);
    }

    pub fn access_permit_root_text(model: *const Model) []const u8 {
        return if (model.access_permit_root_len > 0) model.access_permit_root_buf[0..model.access_permit_root_len] else "Unknown";
    }

    pub fn access_password_auth_text(model: *const Model) []const u8 {
        return if (model.access_password_auth_len > 0) model.access_password_auth_buf[0..model.access_password_auth_len] else "Unknown";
    }

    pub fn access_pubkey_auth_text(model: *const Model) []const u8 {
        return if (model.access_pubkey_auth_len > 0) model.access_pubkey_auth_buf[0..model.access_pubkey_auth_len] else "Unknown";
    }

    pub fn access_sshd_warning_rows(model: *const Model) []const SshdWarningViewRow {
        return model.access_sshd_warning_rows_data;
    }

    pub fn access_has_sshd_warnings(model: *const Model) bool {
        return model.access_sshd_warning_rows_data.len > 0;
    }

    pub fn access_username_text(model: *const Model) []const u8 {
        return model.access_username_buf.text();
    }

    pub fn access_pubkey_text(model: *const Model) []const u8 {
        return model.access_pubkey_buf.text();
    }

    pub fn access_offboard_fp_text(model: *const Model) []const u8 {
        return model.access_offboard_fp_buf.text();
    }

    pub fn access_is_readonly_sftp(model: *const Model) bool {
        return model.access_readonly_sftp;
    }

    pub fn access_is_create_user(model: *const Model) bool {
        return model.access_create_user;
    }

    pub fn access_is_lock_account(model: *const Model) bool {
        return model.access_lock_account;
    }

    pub fn access_is_harden_password(model: *const Model) bool {
        return model.access_harden_password;
    }

    pub fn access_is_harden_root(model: *const Model) bool {
        return model.access_harden_root;
    }

    pub fn access_is_harden_max_tries(model: *const Model) bool {
        return model.access_harden_max_tries;
    }

    pub fn access_plan_visible(model: *const Model) bool {
        return model.access_pending_plan != null;
    }

    pub fn access_plan_summary(model: *const Model) []const u8 {
        if (model.access_pending_plan) |*p| return p.summary;
        return "";
    }

    pub fn access_plan_requires_root(model: *const Model) bool {
        if (model.access_pending_plan) |*p| return p.requires_root;
        return false;
    }

    pub fn access_plan_effect_rows(model: *const Model) []const AccessPlanItemRow {
        return model.access_plan_effect_rows_data;
    }

    pub fn access_plan_command_rows(model: *const Model) []const AccessPlanItemRow {
        return model.access_plan_command_rows_data;
    }

    pub fn access_plan_warning_rows(model: *const Model) []const AccessPlanItemRow {
        return model.access_plan_warning_rows_data;
    }

    pub fn access_plan_has_warnings(model: *const Model) bool {
        return model.access_plan_warning_rows_data.len > 0;
    }

    pub fn backup_job_rows(model: *const Model) []const BackupJobViewRow {
        return model.backup_job_rows_data;
    }

    pub fn backup_jobs_empty(model: *const Model) bool {
        return model.backup_job_rows_data.len == 0;
    }

    pub fn backup_jobs_count(model: *const Model) u32 {
        return @intCast(model.backup_job_rows_data.len);
    }

    pub fn selected_backup_present(model: *const Model) bool {
        return findSelectedBackupJob(model) != null;
    }

    pub fn selected_backup_name(model: *const Model) []const u8 {
        const job = findSelectedBackupJob(model) orelse return "No backup job selected";
        return job.name;
    }

    pub fn selected_backup_meta(model: *const Model) []const u8 {
        if (model.selected_backup_meta_len > 0) return model.selected_backup_meta_buf[0..model.selected_backup_meta_len];
        return "Create a backup job to run rclone sync/copy, verify integrity, or restore data.";
    }

    pub fn backup_probe_status_text(model: *const Model) []const u8 {
        if (model.backup_probe_status_len > 0) return model.backup_probe_status_buf[0..model.backup_probe_status_len];
        return "Click Probe rclone to check rclone version, cron schedule, and config.";
    }

    pub fn backup_is_running(model: *const Model) bool {
        return model.backup_running;
    }

    pub fn backup_progress_status_text(model: *const Model) []const u8 {
        if (model.backup_progress_status_len > 0) return model.backup_progress_status_buf[0..model.backup_progress_status_len];
        return "Idle";
    }

    pub fn backup_progress_pct(model: *const Model) u32 {
        return model.backup_progress_percent;
    }

    pub fn backup_has_output(model: *const Model) bool {
        return model.backup_output_len > 0;
    }

    pub fn backup_output_text(model: *const Model) []const u8 {
        return model.backup_output_buf[0..model.backup_output_len];
    }

    pub fn backup_has_error(model: *const Model) bool {
        return model.backup_error_len > 0;
    }

    pub fn backup_error_text(model: *const Model) []const u8 {
        return model.backup_error_buf[0..model.backup_error_len];
    }

    pub fn backup_restore_dir_text(model: *const Model) []const u8 {
        return model.backup_restore_dir.text();
    }

    pub fn backup_editor_visible(model: *const Model) bool {
        return model.backup_editor_open;
    }

    pub fn backup_editor_editing(model: *const Model) bool {
        return model.backup_editor_id_len > 0;
    }

    pub fn backup_editor_confirm_delete_shown(model: *const Model) bool {
        return model.backup_editor_confirm_delete;
    }

    pub fn backup_editor_name_text(model: *const Model) []const u8 {
        return model.backup_editor_name.text();
    }

    pub fn backup_editor_source_text(model: *const Model) []const u8 {
        return model.backup_editor_source.text();
    }

    pub fn backup_editor_bucket_text(model: *const Model) []const u8 {
        return model.backup_editor_bucket.text();
    }

    pub fn backup_editor_endpoint_text(model: *const Model) []const u8 {
        return model.backup_editor_endpoint.text();
    }

    pub fn backup_editor_is_s3(model: *const Model) bool {
        return model.backup_editor_provider == 0;
    }

    pub fn backup_editor_is_b2(model: *const Model) bool {
        return model.backup_editor_provider == 1;
    }

    pub fn backup_editor_is_sftp(model: *const Model) bool {
        return model.backup_editor_provider == 2;
    }

    pub fn backup_editor_is_local(model: *const Model) bool {
        return model.backup_editor_provider == 3;
    }

    pub fn backup_editor_is_manual(model: *const Model) bool {
        return model.backup_editor_schedule == 0;
    }

    pub fn backup_editor_is_daily(model: *const Model) bool {
        return model.backup_editor_schedule == 1;
    }

    pub fn backup_editor_is_weekly(model: *const Model) bool {
        return model.backup_editor_schedule == 2;
    }

    pub fn backup_editor_has_error(model: *const Model) bool {
        return model.backup_editor_error_len > 0;
    }

    pub fn backup_editor_error(model: *const Model) []const u8 {
        return model.backup_editor_error_buf[0..model.backup_editor_error_len];
    }

    pub fn vault_path_text(model: *const Model) []const u8 {
        return model.vault_path_buf.text();
    }

    pub fn vault_password_text(model: *const Model) []const u8 {
        return model.vault_password_buf.text();
    }

    pub fn vault_status_text(model: *const Model) []const u8 {
        if (model.vault_status_len > 0) return model.vault_status_buf[0..model.vault_status_len];
        return "AES-256-GCM + PBKDF2-SHA256 encrypted configuration vault. OS keychain credentials are never exported.";
    }

    pub fn vault_has_error(model: *const Model) bool {
        return model.vault_error_len > 0;
    }

    pub fn vault_error_text(model: *const Model) []const u8 {
        return model.vault_error_buf[0..model.vault_error_len];
    }

    pub fn vault_has_preview(model: *const Model) bool {
        return model.vault_import_preview != null and model.vault_preview_rows_data.len > 0;
    }

    pub fn vault_preview_rows(model: *const Model) []const VaultSectionPreviewRow {
        return model.vault_preview_rows_data;
    }

    pub fn updates_current_version(_: *const Model) []const u8 {
        return ops_security.currentVersion();
    }

    pub fn updates_is_stable(model: *const Model) bool {
        return !model.updates_channel_is_beta;
    }

    pub fn updates_is_beta(model: *const Model) bool {
        return model.updates_channel_is_beta;
    }

    pub fn updates_auto_check_enabled(model: *const Model) bool {
        return model.updates_auto_check;
    }

    pub fn updates_has_available(model: *const Model) bool {
        return model.updates_available;
    }

    pub fn updates_latest_version_text(model: *const Model) []const u8 {
        return if (model.updates_latest_version_len > 0)
            model.updates_latest_version_buf[0..model.updates_latest_version_len]
        else
            ops_security.currentVersion();
    }

    pub fn updates_status_text(model: *const Model) []const u8 {
        if (model.updates_status_len > 0) return model.updates_status_buf[0..model.updates_status_len];
        return "Ready to check release feed.";
    }

    pub fn updates_has_notes(model: *const Model) bool {
        return model.updates_notes_len > 0;
    }

    pub fn updates_notes_text(model: *const Model) []const u8 {
        return model.updates_notes_buf[0..model.updates_notes_len];
    }

    pub fn group_rollup_rows(model: *const Model) []const GroupRollupRow {
        return model.group_rollup_rows_data;
    }

    pub fn group_rollups_empty(model: *const Model) bool {
        return model.group_rollup_rows_data.len == 0;
    }

    pub fn servers_group_filter_active(model: *const Model) bool {
        return model.servers_group_filter_len > 0;
    }

    pub fn servers_group_filter_text(model: *const Model) []const u8 {
        return model.servers_group_filter_buf[0..model.servers_group_filter_len];
    }

    pub fn servers_list_rows(model: *const Model) []const ServerListRow {
        return model.servers_list_rows_data;
    }

    // --- Slice 3.4: AI Assistant, Reviewed Tools & Exa getters ---

    pub fn ai_provider_rows(model: *const Model) []const AiProviderViewRow {
        return model.ai_provider_rows_data;
    }

    pub fn ai_providers_empty(model: *const Model) bool {
        return model.ai_provider_rows_data.len == 0;
    }

    pub fn ai_providers_count(model: *const Model) u32 {
        return @intCast(model.ai_provider_rows_data.len);
    }

    pub fn ai_selected_provider_label(model: *const Model) []const u8 {
        if (model.ai_selected_provider_label_len > 0) return model.ai_selected_provider_label_buf[0..model.ai_selected_provider_label_len];
        return "No provider configured";
    }

    pub fn ai_has_selected_provider(model: *const Model) bool {
        return model.ai_selected_provider_id_len > 0;
    }

    pub fn ai_no_provider(model: *const Model) bool {
        return model.ai_selected_provider_id_len == 0;
    }

    pub fn ai_cannot_send(model: *const Model) bool {
        return model.ai_selected_provider_id_len == 0 or model.ai_turn_running;
    }

    pub fn ai_disclosure_note(model: *const Model, arena: std.mem.Allocator) []const u8 {
        if (model.ai_selected_provider_id_len == 0) {
            return "Configure an AI provider in Settings before sending prompts.";
        }
        return std.fmt.allocPrint(arena, "Only the reviewed snapshot and attached excerpts above are sent to {s}.", .{model.ai_selected_provider_label()}) catch "Only the reviewed snapshot and attached excerpts above are sent.";
    }

    pub fn ai_provider_editing(model: *const Model) bool {
        return model.ai_provider_editing_id_len > 0;
    }

    pub fn ai_provider_form_visible(model: *const Model) bool {
        return model.ai_provider_form_open;
    }

    pub fn ai_provider_is_responses(model: *const Model) bool {
        return !model.ai_provider_adapter_is_chat;
    }

    pub fn ai_provider_is_chat(model: *const Model) bool {
        return model.ai_provider_adapter_is_chat;
    }

    pub fn ai_provider_is_tool_native(model: *const Model) bool {
        return model.ai_provider_tool_is_native;
    }

    pub fn ai_provider_is_tool_structured(model: *const Model) bool {
        return !model.ai_provider_tool_is_native;
    }

    pub fn ai_provider_name_text(model: *const Model) []const u8 {
        return model.ai_provider_name_buf.text();
    }

    pub fn ai_provider_base_url_text(model: *const Model) []const u8 {
        return model.ai_provider_base_url_buf.text();
    }

    pub fn ai_provider_model_text(model: *const Model) []const u8 {
        return model.ai_provider_model_buf.text();
    }

    pub fn ai_provider_apikey_text(model: *const Model) []const u8 {
        return model.ai_provider_apikey_buf.text();
    }

    pub fn ai_provider_status_text(model: *const Model) []const u8 {
        if (model.ai_provider_status_len > 0) return model.ai_provider_status_buf[0..model.ai_provider_status_len];
        return "Save a provider and bind its API key in OS keychain.";
    }

    pub fn ai_provider_has_error(model: *const Model) bool {
        return model.ai_provider_error_len > 0;
    }

    pub fn ai_provider_error_text(model: *const Model) []const u8 {
        return model.ai_provider_error_buf[0..model.ai_provider_error_len];
    }

    pub fn ai_provider_is_testing(model: *const Model) bool {
        return model.ai_provider_test_running;
    }

    pub fn ai_provider_test_status_text(model: *const Model) []const u8 {
        if (model.ai_provider_test_status_len > 0) return model.ai_provider_test_status_buf[0..model.ai_provider_test_status_len];
        return "Not tested yet.";
    }

    pub fn exa_enabled(model: *const Model) bool {
        return model.exa_enabled_flag;
    }

    pub fn exa_is_us(model: *const Model) bool {
        return !model.exa_region_is_eu;
    }

    pub fn exa_is_eu(model: *const Model) bool {
        return model.exa_region_is_eu;
    }

    pub fn exa_region_label(model: *const Model) []const u8 {
        return if (model.exa_region_is_eu) "EU · api.eu.exa.ai" else "Global · api.exa.ai";
    }

    pub fn exa_is_auto(model: *const Model) bool {
        return !model.exa_mode_is_lite;
    }

    pub fn exa_is_lite(model: *const Model) bool {
        return model.exa_mode_is_lite;
    }

    pub fn exa_default_domains_text(model: *const Model) []const u8 {
        return model.exa_default_domains_buf.text();
    }

    pub fn exa_apikey_text(model: *const Model) []const u8 {
        return model.exa_apikey_buf.text();
    }

    pub fn exa_key_status_text(model: *const Model) []const u8 {
        return if (model.exa_key_bound) "Exa API key bound to current region in OS keychain" else "No Exa API key bound for this region";
    }

    pub fn exa_status_badge(model: *const Model) []const u8 {
        if (!model.exa_enabled_flag) return "Exa: Off";
        if (!model.exa_key_bound) return "Exa: Key required";
        return if (model.exa_region_is_eu) "Exa: EU ZDR" else "Exa: Global";
    }

    pub fn exa_config_status_text(model: *const Model) []const u8 {
        if (model.exa_config_status_len > 0) return model.exa_config_status_buf[0..model.exa_config_status_len];
        return "Opt-in BYOK web & docs retrieval.";
    }

    pub fn exa_test_status_text(model: *const Model) []const u8 {
        if (model.exa_test_status_len > 0) return model.exa_test_status_buf[0..model.exa_test_status_len];
        return "Not tested yet.";
    }

    pub fn exa_is_testing(model: *const Model) bool {
        return model.exa_test_running;
    }

    pub fn ai_disclosure_accepted(model: *const Model) bool {
        return model.ai_disclosure_accepted_flag;
    }

    pub fn ai_include_logs(model: *const Model) bool {
        return model.ai_include_logs_flag;
    }

    pub fn ai_context_server_summary(model: *const Model) []const u8 {
        if (model.ai_context_server_len > 0) return model.ai_context_server_buf[0..model.ai_context_server_len];
        return "No active server selected";
    }

    pub fn ai_context_monitor_summary(model: *const Model) []const u8 {
        if (model.ai_context_monitor_len > 0) return model.ai_context_monitor_buf[0..model.ai_context_monitor_len];
        return "Monitor snapshot not yet collected";
    }

    pub fn ai_context_logs_summary(model: *const Model) []const u8 {
        if (!model.ai_include_logs_flag) return "Log excerpt excluded";
        if (model.ai_context_logs_len > 0) return model.ai_context_logs_buf[0..model.ai_context_logs_len];
        return "No recent log lines loaded";
    }

    pub fn ai_web_budget_text(model: *const Model) []const u8 {
        if (model.ai_web_budget_len > 0) return model.ai_web_budget_buf[0..model.ai_web_budget_len];
        return "0/5 excerpts · 0 B / 16 KiB cap";
    }

    pub fn ai_attached_excerpt_rows(model: *const Model) []const AiAttachedExcerptRow {
        return model.ai_attached_excerpt_rows_data;
    }

    pub fn ai_attached_excerpts_empty(model: *const Model) bool {
        return model.ai_attached_excerpt_rows_data.len == 0;
    }

    pub fn exa_is_search_mode(model: *const Model) bool {
        return !model.exa_lookup_is_fetch;
    }

    pub fn exa_is_fetch_mode(model: *const Model) bool {
        return model.exa_lookup_is_fetch;
    }

    pub fn exa_query_text(model: *const Model) []const u8 {
        return model.exa_query_buf.text();
    }

    pub fn exa_query_placeholder(model: *const Model) []const u8 {
        return if (model.exa_lookup_is_fetch) "https://nginx.org/en/docs/..." else "Search docs, CVEs, error messages...";
    }

    pub fn exa_lookup_button_label(model: *const Model) []const u8 {
        return if (model.exa_lookup_is_fetch) "Fetch URL" else "Search Docs";
    }

    pub fn exa_domains_text(model: *const Model) []const u8 {
        return model.exa_domains_buf.text();
    }

    pub fn exa_is_lookup_running(model: *const Model) bool {
        return model.exa_lookup_running;
    }

    pub fn exa_lookup_status_text(model: *const Model) []const u8 {
        if (model.exa_lookup_status_len > 0) return model.exa_lookup_status_buf[0..model.exa_lookup_status_len];
        return "Search official docs or fetch a public https:// page.";
    }

    pub fn exa_lookup_has_error(model: *const Model) bool {
        return model.exa_lookup_error_len > 0;
    }

    pub fn exa_lookup_error_text(model: *const Model) []const u8 {
        return model.exa_lookup_error_buf[0..model.exa_lookup_error_len];
    }

    pub fn exa_leak_warning_visible(model: *const Model) bool {
        return model.exa_leak_warning_open and model.exa_leak_rows_data.len > 0;
    }

    pub fn exa_leak_rows(model: *const Model) []const ExaLeakViewRow {
        return model.exa_leak_rows_data;
    }

    pub fn exa_result_rows(model: *const Model) []const ExaResultViewRow {
        return model.exa_result_rows_data;
    }

    pub fn exa_results_empty(model: *const Model) bool {
        return model.exa_result_rows_data.len == 0;
    }

    pub fn ai_transcript_rows(model: *const Model) []const AiTranscriptViewRow {
        return model.ai_transcript_rows_data;
    }

    pub fn ai_transcript_empty(model: *const Model) bool {
        return model.ai_transcript_rows_data.len == 0;
    }

    pub fn ai_composer_text(model: *const Model) []const u8 {
        return model.ai_composer_buf.text();
    }

    pub fn ai_is_turn_running(model: *const Model) bool {
        return model.ai_turn_running;
    }

    pub fn ai_turn_status_text(model: *const Model) []const u8 {
        if (model.ai_turn_status_len > 0) return model.ai_turn_status_buf[0..model.ai_turn_status_len];
        return "Ready";
    }

    pub fn ai_has_error(model: *const Model) bool {
        return model.ai_error_len > 0;
    }

    pub fn ai_error_text(model: *const Model) []const u8 {
        return model.ai_error_buf[0..model.ai_error_len];
    }

    pub fn ai_cmd_proposal_visible(model: *const Model) bool {
        return model.ai_cmd_proposal_active;
    }

    pub fn ai_cmd_proposal_input_text(model: *const Model) []const u8 {
        return model.ai_cmd_proposal_command.text();
    }

    pub fn ai_cmd_proposal_rationale(model: *const Model) []const u8 {
        if (model.ai_cmd_proposal_rationale_len > 0) return model.ai_cmd_proposal_rationale_buf[0..model.ai_cmd_proposal_rationale_len];
        return "Proposed server command awaiting operator approval.";
    }

    pub fn ai_cmd_proposal_hash_valid(model: *const Model) bool {
        if (model.ai_cmd_proposal_sha256_len != 64) return false;
        return ai_ops.Workspace.verifyProposalCommand(
            model.ai_cmd_proposal_command.text(),
            model.ai_cmd_proposal_sha256_buf[0..model.ai_cmd_proposal_sha256_len],
        );
    }

    pub fn ai_cmd_proposal_hash_short(model: *const Model) []const u8 {
        if (model.ai_cmd_proposal_sha256_len >= 12) return model.ai_cmd_proposal_sha256_buf[0..12];
        return "unverified";
    }

    pub fn ai_cmd_proposal_is_destructive(model: *const Model) bool {
        return model.ai_cmd_proposal_destructive;
    }

    pub fn ai_cmd_proposal_is_sudo(model: *const Model) bool {
        return model.ai_cmd_proposal_needs_sudo;
    }

    pub fn ai_cmd_destructive_acknowledged(model: *const Model) bool {
        return model.ai_cmd_destructive_ack;
    }

    pub fn ai_cmd_proposal_is_running(model: *const Model) bool {
        return model.ai_cmd_proposal_running;
    }

    pub fn ai_web_proposal_visible(model: *const Model) bool {
        return model.ai_web_proposal_active;
    }

    pub fn ai_web_proposal_kind_label(model: *const Model) []const u8 {
        if (model.ai_web_proposal_kind_len > 0) return model.ai_web_proposal_kind_buf[0..model.ai_web_proposal_kind_len];
        return "search_web_docs";
    }

    pub fn ai_web_proposal_objective(model: *const Model) []const u8 {
        if (model.ai_web_proposal_objective_len > 0) return model.ai_web_proposal_objective_buf[0..model.ai_web_proposal_objective_len];
        return "Model requested external documentation lookup.";
    }

    pub fn ai_web_proposal_input_text(model: *const Model) []const u8 {
        return model.ai_web_proposal_input.text();
    }

    pub fn ai_web_proposal_input_label(model: *const Model) []const u8 {
        return if (model.ai_web_proposal_is_fetch) "URLs to fetch (comma-separated https://)" else "Search query";
    }

    pub fn ai_web_proposal_leaks_detected(model: *const Model) bool {
        return model.ai_web_proposal_has_leaks;
    }

    pub fn ai_web_proposal_leak_summary(model: *const Model) []const u8 {
        if (model.ai_web_proposal_leak_summary_len > 0) return model.ai_web_proposal_leak_summary_buf[0..model.ai_web_proposal_leak_summary_len];
        return "No sensitive hostnames, private IPs, or secrets detected.";
    }

    pub fn ai_web_proposal_is_running(model: *const Model) bool {
        return model.ai_web_proposal_running;
    }

    // --- Slice 3.5: VNC (12), SSH Agent & Jump Hosts (18), Terminal Settings ---

    pub fn vnc_port_text(model: *const Model) []const u8 {
        return model.vnc_port_input.text();
    }

    pub fn vnc_password_text(model: *const Model) []const u8 {
        return model.vnc_password_input.text();
    }

    pub fn vnc_clipboard_text(model: *const Model) []const u8 {
        return model.vnc_clipboard_input.text();
    }

    pub fn agent_is_available(model: *const Model) bool {
        return model.agent_available;
    }

    pub fn agent_status_label(model: *const Model) []const u8 {
        if (!model.agent_probed) return "Not checked";
        return if (model.agent_available) "Reachable" else "Unavailable";
    }

    pub fn agent_socket_path_text(model: *const Model) []const u8 {
        if (model.agent_socket_path_len > 0) return model.agent_socket_path_buf[0..model.agent_socket_path_len];
        return "SSH_AUTH_SOCK not detected";
    }

    pub fn agent_custom_socket_text(model: *const Model) []const u8 {
        return model.agent_custom_socket_buf.text();
    }

    pub fn agent_has_error(model: *const Model) bool {
        return model.agent_error_len > 0;
    }

    pub fn agent_error_text(model: *const Model) []const u8 {
        return model.agent_error_buf[0..model.agent_error_len];
    }

    pub fn agent_identities_count(model: *const Model) u32 {
        return @intCast(model.agent_identity_rows_data.len);
    }

    pub fn agent_identities_empty(model: *const Model) bool {
        return model.agent_identity_rows_data.len == 0;
    }

    pub fn agent_identity_rows(model: *const Model) []const AgentIdentityViewRow {
        return model.agent_identity_rows_data;
    }

    pub fn jump_hop_rows(model: *const Model) []const JumpHopViewRow {
        return model.jump_hop_rows_data;
    }

    pub fn jump_route_summary(model: *const Model) []const u8 {
        if (model.jump_route_summary_len > 0) return model.jump_route_summary_buf[0..model.jump_route_summary_len];
        return "Direct SSH connection";
    }

    pub fn jump_has_error(model: *const Model) bool {
        return model.jump_chain_error_len > 0;
    }

    pub fn jump_error_text(model: *const Model) []const u8 {
        return model.jump_chain_error_buf[0..model.jump_chain_error_len];
    }

    pub fn terminal_font_is_12(model: *const Model) bool {
        return model.terminal_font_size == 12;
    }

    pub fn terminal_font_is_13(model: *const Model) bool {
        return model.terminal_font_size == 13;
    }

    pub fn terminal_font_is_14(model: *const Model) bool {
        return model.terminal_font_size == 14;
    }

    pub fn terminal_font_is_15(model: *const Model) bool {
        return model.terminal_font_size == 15;
    }

    pub fn terminal_font_is_16(model: *const Model) bool {
        return model.terminal_font_size == 16;
    }

    pub fn terminal_font_size_value(model: *const Model) u8 {
        return model.terminal_font_size;
    }

    pub fn terminal_cursor_is_block(model: *const Model) bool {
        return model.terminal_cursor_style == .block;
    }

    pub fn terminal_cursor_is_bar(model: *const Model) bool {
        return model.terminal_cursor_style == .bar;
    }

    pub fn terminal_cursor_is_underline(model: *const Model) bool {
        return model.terminal_cursor_style == .underline;
    }

    pub fn terminal_scrollback_is_2000(model: *const Model) bool {
        return model.terminal_scrollback_limit == 2_000;
    }

    pub fn terminal_scrollback_is_10000(model: *const Model) bool {
        return model.terminal_scrollback_limit == 10_000;
    }

    pub fn terminal_scrollback_is_50000(model: *const Model) bool {
        return model.terminal_scrollback_limit == 50_000;
    }

    pub fn terminal_copy_on_select_enabled(model: *const Model) bool {
        return model.terminal_copy_on_select;
    }

    pub fn terminal_visual_bell_enabled(model: *const Model) bool {
        return model.terminal_visual_bell;
    }
};

pub const Effects = native_sdk.Effects(Msg);

const empty_server = servers.Server{ .id = "", .name = "No server", .host = "", .user = "" };

fn findServer(model: *const Model, id: []const u8) *const servers.Server {
    for (model.servers) |*server| {
        if (std.mem.eql(u8, server.id, id)) return server;
    }
    return &empty_server;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var start: usize = 0;
    while (start + needle.len <= haystack.len) : (start += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[start..][0..needle.len], needle)) return true;
    }
    return false;
}

fn serverMatchesFilter(server: servers.Server, filter: []const u8) bool {
    if (filter.len == 0) return true;
    if (containsIgnoreCase(server.name, filter)) return true;
    if (containsIgnoreCase(server.host, filter)) return true;
    if (containsIgnoreCase(server.group, filter)) return true;
    for (server.tags) |tag| {
        if (containsIgnoreCase(tag, filter)) return true;
    }
    return false;
}

fn findTabIndex(model: *const Model, server_id: []const u8) ?usize {
    for (0..model.tabs_len) |index| {
        if (std.mem.eql(u8, model.tabs[index].server_id, server_id)) return index;
    }
    return null;
}

fn findTabByPaneId(model: *const Model, pane_id: u64) ?usize {
    if (pane_id == 0) return null;
    for (0..model.tabs_len) |index| {
        if (model.tabs[index].session.terminal_key == pane_id) return index;
    }
    return null;
}

fn routeTitle(route: Route) []const u8 {
    return switch (route) {
        .terminal => "Terminal",
        .files => "Files",
        .monitor => "Monitor",
        .logs => "Logs",
        .scripts => "Scripts",
        .deploy => "Deploy",
        .keys => "Keys",
        .backups => "Backups",
        .ai => "AI",
        .vnc => "VNC",
        .history => "History",
        .agent => "Agent",
        .settings => "Settings",
    };
}

fn syncWorkspaceLayout(model: *Model) void {
    if (model.tabs_len == 0) {
        model.workspace_layout = .{};
        model.workspace_plan = .{};
        model.focused_pane_id = 0;
        model.workspace_page = 0;
        model.layout_custom = false;
        return;
    }

    var keys: [max_tabs]u64 = undefined;
    for (0..model.tabs_len) |i| keys[i] = model.tabs[i].session.terminal_key;
    const open_keys = keys[0..model.tabs_len];

    if (model.layout_custom and !model.workspace_layout.isEmpty()) {
        model.workspace_layout = model.workspace_layout.reconcile(open_keys, model.layout_variant);
    } else {
        model.workspace_layout = workspace.Layout.build(open_keys, model.layout_variant);
    }

    if (model.focused_pane_id != 0 and (model.tabs_len <= 1 or findTabByPaneId(model, model.focused_pane_id) == null)) {
        model.focused_pane_id = 0;
    }

    if (model.activeSlot()) |slot| {
        model.workspace_layout.activatePane(slot.session.terminal_key);
        model.workspace_page = model.workspace_layout.findPageForPane(slot.session.terminal_key);
    }
}

fn buildPaneView(model: *const Model, tab_index: usize, group: workspace.GroupInfo, slot_index: usize) PaneView {
    const slot = &model.tabs[tab_index];
    const server = findServer(model, slot.server_id);
    const session = &slot.session;
    const pane_id = session.terminal_key;
    const active = tab_index == model.active_tab;
    const focused = model.focused_pane_id != 0 and model.focused_pane_id == pane_id;
    const cpu_pct: u32 = @intFromFloat(@round(@max(0, @min(100, session.monitor_snapshot.cpu.utilization_pct orelse 0))));
    const mem_pct: u32 = if (session.monitor_snapshot.mem.total_bytes > 0)
        @intCast(@min(100, session.monitor_snapshot.mem.used_bytes * 100 / session.monitor_snapshot.mem.total_bytes))
    else
        0;
    const disk_pct: u32 = if (session.monitor_snapshot.disk.total_bytes > 0)
        @intCast(@min(100, session.monitor_snapshot.disk.used_bytes * 100 / session.monitor_snapshot.disk.total_bytes))
    else
        0;

    return .{
        .pane_id = pane_id,
        .tab_index = tab_index,
        .server_id = slot.server_id,
        .name = server.name,
        .host = server.host,
        .user = server.user,
        .port = server.port,
        .terminal_key = pane_id,
        .terminal_label = if (active or model.tabs_len == 1) "Terminal" else server.name,
        .active = active,
        .show_active_bar = active and model.tabs_len > 1,
        .focused = focused,
        .connected = session.state == .ready,
        .disconnected = session.state != .ready,
        .connecting = session.state == .connecting,
        .attention = session.state == .attention,
        .failed = session.state == .failed,
        .status_text = if (session.state == .ready) "Connected" else "Disconnected",
        .route_title = routeTitle(slot.view),
        .focus_label = if (focused) "Exit focus" else "Focus pane",
        .is_terminal = slot.view == .terminal,
        .is_monitor = slot.view == .monitor,
        .is_files = slot.view == .files,
        .is_logs = slot.view == .logs,
        .is_scripts = slot.view == .scripts,
        .is_deploy = slot.view == .deploy,
        .is_keys = slot.view == .keys,
        .is_backups = slot.view == .backups,
        .is_ai = slot.view == .ai,
        .is_vnc = slot.view == .vnc,
        .is_history = slot.view == .history,
        .is_agent = slot.view == .agent,
        .vnc_surface_key = if (session.vnc_surface_key != 0) session.vnc_surface_key else 1000 + pane_id,
        .vnc_label = if (session.vnc_desktop_name_len > 0) session.vncDesktopName() else server.name,
        .vnc_connected = session.vnc_connected,
        .vnc_connecting = session.vnc_connecting,
        .vnc_disconnected = !session.vnc_connected and !session.vnc_connecting,
        .vnc_probing = session.vnc_probing,
        .vnc_starting = session.vnc_starting,
        .vnc_scale_fit = session.vnc_scale_fit,
        .vnc_scale_label = if (session.vnc_scale_fit) "Fit" else "1:1",
        .vnc_fullscreen = session.vnc_fullscreen,
        .vnc_fullscreen_label = if (session.vnc_fullscreen) "Exit Fullscreen" else "Fullscreen",
        .vnc_host_port = session.vnc_host_port,
        .vnc_display = session.vnc_display,
        .vnc_width = session.vnc_width,
        .vnc_height = session.vnc_height,
        .vnc_desktop_name = if (session.vnc_desktop_name_len > 0) session.vncDesktopName() else server.name,
        .vnc_has_desktop_name = session.vnc_desktop_name_len > 0,
        .vnc_probe_done = session.vnc_probe_done,
        .vnc_probe_summary = session.vncProbeSummary(),
        .vnc_setup_plan = session.vncSetupPlan(),
        .vnc_has_setup_plan = session.vnc_setup_plan_len > 0,
        .vnc_has_error = session.vnc_error_len > 0,
        .vnc_error_text = session.vncError(),
        .vnc_remote_clipboard = session.vncClipboard(),
        .vnc_has_remote_clipboard = session.vnc_clipboard_len > 0,
        .vnc_frames = session.vnc_frames,
        .server_auth_label = switch (server.auth_method) {
            .password => "Password",
            .key => "Private Key",
            .agent => "SSH Agent",
        },
        .jump_has_via = if (server.via_server_id) |vid| vid.len > 0 else false,
        .jump_via_name = blk: {
            if (server.via_server_id) |vid| {
                if (vid.len > 0) {
                    const via_srv = findServer(model, vid);
                    break :blk if (via_srv.id.len > 0) via_srv.name else vid;
                }
            }
            break :blk "None (Direct)";
        },
        .views_menu_shown = model.views_menu_pane_id == pane_id,
        .pane_menu_shown = model.pane_menu_pane_id == pane_id,
        .has_group_tabs = group.len > 1 and !focused,
        .has_peers = model.tabs_len > 1,
        .can_duplicate = model.tabs_len < max_tabs,
        .drop_highlighted = model.dragging_pane_id != 0 and model.drag_target_slot == slot_index,
        .monitor_loaded = session.monitor_loaded,
        .monitor_has_error = session.monitor_snapshot.probe_error != null,
        .monitor_error_text = session.monitor_snapshot.probe_error orelse "",
        .monitor_cpu_percent = cpu_pct,
        .monitor_mem_percent = mem_pct,
        .monitor_disk_percent = disk_pct,
        .monitor_cpu_fraction = @as(f32, @floatFromInt(cpu_pct)) / 100.0,
        .monitor_mem_fraction = @as(f32, @floatFromInt(mem_pct)) / 100.0,
        .monitor_disk_fraction = @as(f32, @floatFromInt(disk_pct)) / 100.0,
        .monitor_cores = session.monitor_snapshot.cpu.cores,
        .monitor_load_1 = session.monitor_snapshot.cpu.load_1,
        .monitor_load_5 = session.monitor_snapshot.cpu.load_5,
        .monitor_load_15 = session.monitor_snapshot.cpu.load_15,
        .monitor_uptime_seconds = session.monitor_snapshot.cpu.uptime_sec,
        .monitor_mem_used_bytes = session.monitor_snapshot.mem.used_bytes,
        .monitor_mem_total_bytes = session.monitor_snapshot.mem.total_bytes,
        .monitor_mem_avail_bytes = session.monitor_snapshot.mem.available_bytes,
        .monitor_swap_used_bytes = session.monitor_snapshot.mem.swap_used_bytes,
        .monitor_swap_total_bytes = session.monitor_snapshot.mem.swap_total_bytes,
        .monitor_disk_used_bytes = session.monitor_snapshot.disk.used_bytes,
        .monitor_disk_total_bytes = session.monitor_snapshot.disk.total_bytes,
        .monitor_disk_avail_bytes = session.monitor_snapshot.disk.available_bytes,
        .monitor_sample_count = session.monitor_sample_count,
        .monitor_has_samples = session.monitor_sample_count > 0,
        .monitor_overall_high = cpu_pct >= 90 or mem_pct >= 90 or disk_pct >= 90,
        .monitor_overall_watch = !(cpu_pct >= 90 or mem_pct >= 90 or disk_pct >= 90) and (cpu_pct >= 70 or mem_pct >= 75 or disk_pct >= 80),
        .monitor_overall_healthy = cpu_pct < 70 and mem_pct < 75 and disk_pct < 80,
        .monitor_cpu_high = cpu_pct >= 90,
        .monitor_cpu_watch = cpu_pct >= 70 and cpu_pct < 90,
        .monitor_cpu_healthy = cpu_pct < 70,
        .monitor_mem_high = mem_pct >= 90,
        .monitor_mem_watch = mem_pct >= 75 and mem_pct < 90,
        .monitor_mem_healthy = mem_pct < 75,
        .monitor_disk_high = disk_pct >= 90,
        .monitor_disk_watch = disk_pct >= 80 and disk_pct < 90,
        .monitor_disk_healthy = disk_pct < 80,
        .files_path = session.filesPath(),
        .files_loading = session.files_loading,
        .files_has_error = session.files_error_len > 0,
        .files_error_text = session.filesError(),
        .files_empty = session.files_rows.len == 0,
        .files_empty_text = if (session.state != .ready)
            "Connect to browse remote files over SFTP."
        else if (session.files_loading)
            "Loading directory..."
        else
            "This directory is empty.",
        .files_show_hidden = session.files_show_hidden,
        .files_hidden_label = if (session.files_show_hidden) "Hide dotfiles" else "Show hidden",
        .files_count = @intCast(session.files_rows.len),
        .logs_loading = session.logs_loading,
        .logs_has_error = session.logs_error_len > 0,
        .logs_error_text = session.logsError(),
        .logs_selected_path = session.logsSelectedPath(),
        .logs_has_selected = session.logs_selected_path_len > 0,
        .logs_sources_count = if (active) @intCast(model.logs_source_rows_data.len) else @intCast(session.logs_sources.rows.len),
        .logs_lines_count = if (active) @intCast(model.logs_line_rows_data.len) else @intCast(session.logs_read_output.lines.len),
        .logs_sources_empty = if (active) model.logs_source_rows_data.len == 0 else session.logs_sources.rows.len == 0,
        .logs_sources_empty_text = if (session.state != .ready and session.logs_sources.rows.len == 0)
            "Connect and click Scan to discover remote log files."
        else if (session.logs_loading)
            "Scanning log sources..."
        else if (session.logs_sources.rows.len > 0)
            "No log sources match the selected group."
        else
            "No log sources discovered yet.",
        .logs_lines_empty = if (active) model.logs_line_rows_data.len == 0 else session.logs_read_output.lines.len == 0,
        .logs_lines_empty_text = if (session.logs_selected_path_len == 0)
            "Select a log source on the left to inspect its lines."
        else if (session.logs_loading)
            "Loading log lines..."
        else if (session.logs_read_output.lines.len > 0)
            "No lines match the active level or search filter."
        else
            "Log file is empty.",
        .logs_binary = session.logs_read_output.binary,
        .logs_limited = session.logs_read_output.limited,
        .logs_following = session.logs_following,
        .logs_follow_label = if (session.logs_following) "Following" else "Follow",
        .logs_group_all = session.logs_group_filter == .all,
        .logs_group_web = session.logs_group_filter == .web,
        .logs_group_runtime = session.logs_group_filter == .runtime,
        .logs_group_system = session.logs_group_filter == .system,
        .logs_group_custom = session.logs_group_filter == .custom,
        .logs_level_all = session.logs_level_filter == .all,
        .logs_level_err = session.logs_level_filter == .err,
        .logs_level_warn = session.logs_level_filter == .warn,
        .logs_level_info = session.logs_level_filter == .info,
        .logs_level_debug = session.logs_level_filter == .debug,
        .logs_lines_200 = session.logs_line_count == 200,
        .logs_lines_500 = session.logs_line_count == 500,
        .logs_lines_1000 = session.logs_line_count == 1000,
    };
}

fn rebuildWorkspaceSlots(model: *Model) void {
    const focused: ?u64 = if (model.focused_pane_id != 0) model.focused_pane_id else null;
    model.workspace_plan = model.workspace_layout.planPage(model.workspace_page, focused);
    model.workspace_page = model.workspace_plan.page_index;

    for (0..workspace.slot_count) |slot_index| {
        model.slot_pane_lens[slot_index] = 0;
        model.slot_tab_indices[slot_index] = max_tabs;
        model.slot_group_tab_lens[slot_index] = 0;
        model.slot_peer_lens[slot_index] = 0;

        const group = model.workspace_plan.slots[slot_index];
        if (group.len == 0) continue;

        const active_pane_id = group.activePaneId();
        const tab_index = findTabByPaneId(model, active_pane_id) orelse continue;
        model.slot_panes[slot_index][0] = buildPaneView(model, tab_index, group, slot_index);
        model.slot_pane_lens[slot_index] = 1;
        model.slot_tab_indices[slot_index] = tab_index;

        if (group.len > 1 and focused == null) {
            var g_len: usize = 0;
            for (group.pane_ids[0..group.len]) |member_id| {
                const member_tab = findTabByPaneId(model, member_id) orelse continue;
                const state = model.tabs[member_tab].session.state;
                model.slot_group_tabs[slot_index][g_len] = .{
                    .pane_id = member_id,
                    .name = findServer(model, model.tabs[member_tab].server_id).name,
                    .active = member_id == active_pane_id,
                    .ready = state == .ready,
                    .attention = state == .attention,
                    .failed = state == .failed,
                };
                g_len += 1;
            }
            model.slot_group_tab_lens[slot_index] = g_len;
        }

        var p_len: usize = 0;
        for (0..model.tabs_len) |peer_index| {
            const peer_id = model.tabs[peer_index].session.terminal_key;
            if (peer_id == active_pane_id) continue;
            model.slot_peers[slot_index][p_len] = .{
                .pane_id = peer_id,
                .name = findServer(model, model.tabs[peer_index].server_id).name,
                .left_code = workspace.encodeDockAction(active_pane_id, peer_id, .left),
                .right_code = workspace.encodeDockAction(active_pane_id, peer_id, .right),
                .top_code = workspace.encodeDockAction(active_pane_id, peer_id, .top),
                .bottom_code = workspace.encodeDockAction(active_pane_id, peer_id, .bottom),
                .tab_code = workspace.encodeDockAction(active_pane_id, peer_id, .tab),
            };
            p_len += 1;
        }
        model.slot_peer_lens[slot_index] = p_len;
    }
}

fn findSessionByKey(model: *Model, key: u64) ?*Session {
    if (key == 0) return null;
    for (0..model.tabs_len) |index| {
        if (model.tabs[index].session.terminal_key == key) return &model.tabs[index].session;
    }
    return null;
}

fn isActiveSession(model: *const Model, session: *const Session) bool {
    const slot = model.activeSlot() orelse return false;
    return slot.session.terminal_key == session.terminal_key;
}

fn noticeSession(model: *Model, session: *Session, message: []const u8) void {
    session.setStatus(message);
    if (isActiveSession(model, session)) model.status_line = message;
}

fn failSession(model: *Model, session: *Session, message: []const u8) void {
    session.setState(.failed, message);
    if (isActiveSession(model, session)) model.status_line = message;
}

fn allocateTerminalKey(model: *Model) ?u64 {
    for (&model.terminal_key_used, 0..) |*used, index| {
        if (used.*) continue;
        used.* = true;
        return @intCast(index + 1);
    }
    return null;
}

fn releaseTerminalKey(model: *Model, key: u64) void {
    if (key == 0 or key > model.terminal_key_used.len) return;
    model.terminal_key_used[@intCast(key - 1)] = false;
}

fn serverLinkState(model: *const Model, server: servers.Server) LinkState {
    const index = findTabIndex(model, server.id) orelse return .offline;
    return model.tabs[index].session.state;
}

fn linkStateLabel(state: LinkState) []const u8 {
    return switch (state) {
        .offline => "Offline",
        .connecting => "Connecting",
        .ready => "Connected",
        .attention => "Needs attention",
        .failed => "Failed",
    };
}

fn rebuildTabs(model: *Model) void {
    for (0..model.tabs_len) |index| {
        const slot = model.tabs[index];
        var tab = Tab{
            .server_id = slot.server_id,
            .name = findServer(model, slot.server_id).name,
            .view = slot.view,
            .active = index == model.active_tab,
            .index = index,
            .state = slot.session.state,
        };
        tab.status = linkStateLabel(tab.state);
        tab.ready = tab.state == .ready;
        tab.connecting = tab.state == .connecting;
        tab.attention = tab.state == .attention;
        tab.failed = tab.state == .failed;
        model.tab_rows[index] = tab;
    }
}

const GroupBuild = struct {
    name: []const u8,
    count: u32 = 0,
    online: u32 = 0,
    errors: u32 = 0,
};

fn rebuildFleetRows(model: *Model) void {
    const filter = model.fleet_filter.text();
    var groups: [16]GroupBuild = undefined;
    var group_count: usize = 0;

    for (model.servers) |server| {
        if (!serverMatchesFilter(server, filter)) continue;
        const group_name = if (server.group.len > 0) server.group else "Ungrouped";
        var found: ?usize = null;
        for (groups[0..group_count], 0..) |group, index| {
            if (std.mem.eql(u8, group.name, group_name)) {
                found = index;
                break;
            }
        }
        if (found == null) {
            if (group_count == groups.len) continue;
            groups[group_count] = .{ .name = group_name };
            found = group_count;
            group_count += 1;
        }
        const index = found.?;
        groups[index].count += 1;
        const state = serverLinkState(model, server);
        if (state == .ready) groups[index].online += 1;
        if (state == .attention or state == .failed) groups[index].errors += 1;
    }

    // Stable, readable group order: named groups alphabetically, then
    // Ungrouped, matching the React fleet.
    var i: usize = 1;
    while (i < group_count) : (i += 1) {
        var j = i;
        while (j > 0) {
            const left = groups[j - 1].name;
            const right = groups[j].name;
            const left_ungrouped = std.mem.eql(u8, left, "Ungrouped");
            const right_ungrouped = std.mem.eql(u8, right, "Ungrouped");
            const swap = if (left_ungrouped != right_ungrouped) left_ungrouped else std.mem.order(u8, left, right) == .gt;
            if (!swap) break;
            std.mem.swap(GroupBuild, &groups[j - 1], &groups[j]);
            j -= 1;
        }
    }

    var length: usize = 0;
    for (groups[0..group_count], 0..) |group, group_index| {
        if (length == model.fleet_rows.len) break;
        const collapsed = model.group_collapsed[group_index];
        model.fleet_rows[length] = .{
            .index = @intCast(length),
            .group_index = @intCast(group_index),
            .is_group = true,
            .collapsed = collapsed,
            .name = group.name,
            .count = group.count,
            .online = group.online,
            .errors = group.errors,
        };
        length += 1;
        if (collapsed) continue;

        for (model.servers) |*server| {
            if (!serverMatchesFilter(server.*, filter)) continue;
            const server_group = if (server.group.len > 0) server.group else "Ungrouped";
            if (!std.mem.eql(u8, server_group, group.name)) continue;
            if (length == model.fleet_rows.len) break;
            const state = serverLinkState(model, server.*);
            model.fleet_rows[length] = .{
                .index = @intCast(length),
                .group_index = @intCast(group_index),
                .name = server.name,
                .host = server.host,
                .user = server.user,
                .port = server.port,
                .server_id = server.id,
                .status = linkStateLabel(state),
                .state = state,
                .selected = std.mem.eql(u8, model.selected, server.id),
                .ready = state == .ready,
                .connecting = state == .connecting,
                .attention = state == .attention,
                .failed = state == .failed,
            };
            length += 1;
        }
    }
    model.fleet_rows_len = length;
}

fn refreshShell(model: *Model) void {
    syncActiveLogsView(model);
    rebuildTabs(model);
    rebuildFleetRows(model);
    rebuildFleetRollups(model);
    rebuildWorkspaceSlots(model);
    rebuildMorphTelemetry(model);
    rebuildSavedFrameRows(model);
    if (model.palette_open) rebuildPaletteServers(model);
}

fn closeWorkspaceMenus(model: *Model) void {
    model.views_menu_open = false;
    model.pane_menu_open = false;
    model.views_menu_pane_id = 0;
    model.pane_menu_pane_id = 0;
    model.layout_menu_open = false;
    model.morph.close(false);
}

fn rebuildMorphTelemetry(model: *Model) void {
    var primary_buf: [128]u8 = undefined;
    var secondary_buf: [128]u8 = undefined;
    var status_buf: [128]u8 = undefined;

    if (model.active_tab < model.tabs_len) {
        const slot = &model.tabs[model.active_tab];
        const srv = findServer(model, slot.server_id);
        const primary = if (srv.host.len > 0)
            std.fmt.bufPrint(&primary_buf, "{s} · {s}", .{ srv.name, srv.host }) catch srv.name
        else
            srv.name;
        copyIntoBuf(&model.drip_telemetry_primary_buf, &model.drip_telemetry_primary_len, primary);

        const state_label = linkStateLabel(slot.session.state);
        const secondary = if (slot.session.monitor_loaded) blk: {
            const cpu_pct: u32 = @intFromFloat(@round(std.math.clamp(slot.session.monitor_snapshot.cpu.utilization_pct orelse 0.0, 0.0, 100.0)));
            const mem_pct: u32 = if (slot.session.monitor_snapshot.mem.total_bytes > 0)
                @intCast(@min(@as(u64, 100), (slot.session.monitor_snapshot.mem.used_bytes * 100) / slot.session.monitor_snapshot.mem.total_bytes))
            else
                0;
            break :blk std.fmt.bufPrint(&secondary_buf, "CPU {d}% · Mem {d}% · {s}", .{ cpu_pct, mem_pct, state_label }) catch state_label;
        } else std.fmt.bufPrint(&secondary_buf, "{s} · {s}", .{ routeTitle(slot.view), state_label }) catch state_label;
        copyIntoBuf(&model.drip_telemetry_secondary_buf, &model.drip_telemetry_secondary_len, secondary);
    } else {
        const primary = if (model.servers.len == 0)
            "Oars local workspace"
        else if (model.servers.len == 1)
            "1 server in fleet"
        else
            std.fmt.bufPrint(&primary_buf, "{d} servers in fleet", .{model.servers.len}) catch "Oars fleet";
        copyIntoBuf(&model.drip_telemetry_primary_buf, &model.drip_telemetry_primary_len, primary);

        const secondary = std.fmt.bufPrint(&secondary_buf, "{s} · {s}", .{
            model.layout_variant.label(),
            model.morph.effectiveLook().label(),
        }) catch model.layout_variant.label();
        copyIntoBuf(&model.drip_telemetry_secondary_buf, &model.drip_telemetry_secondary_len, secondary);
    }

    if (model.tabs_len > 0) {
        var ready_count: usize = 0;
        var idx: usize = 0;
        while (idx < model.tabs_len) : (idx += 1) {
            if (model.tabs[idx].session.state == .ready) ready_count += 1;
        }
        const status_text = std.fmt.bufPrint(&status_buf, "{d}/{d} connected · {s} layout", .{
            ready_count,
            model.tabs_len,
            model.layout_variant.label(),
        }) catch "Workspace active";
        copyIntoBuf(&model.status_drip_summary_buf, &model.status_drip_summary_len, status_text);
    } else {
        const status_text = if (model.servers.len == 0)
            "No saved servers · Add a server to start"
        else if (model.servers.len == 1)
            "1 saved server · Ready to connect"
        else
            std.fmt.bufPrint(&status_buf, "{d} saved servers · Ready to connect", .{model.servers.len}) catch "Fleet ready";
        copyIntoBuf(&model.status_drip_summary_buf, &model.status_drip_summary_len, status_text);
    }
}

fn rebuildSavedFrameRows(model: *Model) void {
    const count = @min(model.saved_frames.len, frames_store.max_frames);
    var idx: usize = 0;
    while (idx < count) : (idx += 1) {
        const frame = &model.saved_frames.items[idx];
        var row = &model.saved_frame_rows_buf[idx];
        row.index = idx;
        row.name = frame.name();
        row.summary = frame.summary(&row.summary_buf);
    }
    model.saved_frame_rows_len = count;
    var count_buf: [32]u8 = undefined;
    const count_label = if (count == 1)
        "1 frame"
    else
        std.fmt.bufPrint(&count_buf, "{d} frames", .{count}) catch "0 frames";
    copyIntoBuf(&model.saved_frames_count_buf, &model.saved_frames_count_len, count_label);
}

fn rebuildPaletteServers(model: *Model) void {
    const query = std.mem.trim(u8, model.palette_query.text(), " \t\r\n");
    if (query.len == 0) {
        model.palette_server_rows_len = 0;
        return;
    }
    const Scored = struct {
        server: servers.Server,
        score: i32,
    };
    var scored: [64]Scored = undefined;
    var count: usize = 0;
    for (model.servers) |srv| {
        if (count >= scored.len) break;
        var kw_buf: [192]u8 = undefined;
        const keywords = std.fmt.bufPrint(&kw_buf, "{s} {s} {s}", .{ srv.host, srv.user, srv.group }) catch srv.host;
        if (morph_menu.fuzzyMatchScore(query, srv.name, keywords)) |score| {
            scored[count] = .{ .server = srv, .score = score };
            count += 1;
        }
    }
    // Insertion sort descending by score so prefix matches rise to the top.
    var i: usize = 1;
    while (i < count) : (i += 1) {
        const item = scored[i];
        var j = i;
        while (j > 0 and scored[j - 1].score < item.score) : (j -= 1) {
            scored[j] = scored[j - 1];
        }
        scored[j] = item;
    }
    for (scored[0..count], 0..) |entry, idx| {
        model.palette_server_rows_buf[idx] = entry.server;
    }
    model.palette_server_rows_len = count;
}

fn executeTopPaletteMatch(model: *Model) void {
    const query = std.mem.trim(u8, model.palette_query.text(), " \t\r\n");
    if (query.len == 0) return;

    const Target = union(enum) {
        none,
        add_server,
        settings,
        toggle_theme,
        section: Section,
        view: Route,
        saved_frame: usize,
        server: []const u8,
    };

    var best_score: i32 = std.math.minInt(i32);
    var best_target: Target = .none;

    const ActionCandidate = struct { label: []const u8, keywords: []const u8, target: Target };
    const action_candidates = [_]ActionCandidate{
        .{ .label = "Add server", .keywords = "new profile host ssh", .target = .add_server },
        .{ .label = "Overview", .keywords = "dashboard home fleet", .target = .{ .section = .overview } },
        .{ .label = "Servers", .keywords = "fleet list profiles", .target = .{ .section = .servers } },
        .{ .label = "Activity", .keywords = "audit events log", .target = .{ .section = .activity } },
        .{ .label = "Automation", .keywords = "scripts deploy broadcast", .target = .{ .section = .automation } },
        .{ .label = "Security", .keywords = "keys sshd access audit", .target = .{ .section = .security } },
        .{ .label = "Backups", .keywords = "rclone snapshots restore", .target = .{ .section = .backups } },
        .{ .label = "AI Context", .keywords = "exa docs retrieval", .target = .{ .section = .ai_context } },
        .{ .label = "Settings", .keywords = "preferences theme credentials glass", .target = .settings },
        .{ .label = "Toggle theme", .keywords = "dark light appearance", .target = .toggle_theme },
    };
    for (action_candidates) |cand| {
        if (morph_menu.fuzzyMatchScore(query, cand.label, cand.keywords)) |score| {
            if (score > best_score) {
                best_score = score;
                best_target = cand.target;
            }
        }
    }

    if (model.has_active_tab()) {
        const view_candidates = [_]ActionCandidate{
            .{ .label = "Monitor", .keywords = "cpu memory disk processes", .target = .{ .view = .monitor } },
            .{ .label = "Terminal", .keywords = "shell ssh pty", .target = .{ .view = .terminal } },
            .{ .label = "Files", .keywords = "sftp upload download", .target = .{ .view = .files } },
            .{ .label = "Logs", .keywords = "journalctl tail search", .target = .{ .view = .logs } },
            .{ .label = "Scripts", .keywords = "run broadcast automation", .target = .{ .view = .scripts } },
            .{ .label = "Deploy", .keywords = "release preflight rollback", .target = .{ .view = .deploy } },
            .{ .label = "Keys", .keywords = "ssh authorized_keys rotate", .target = .{ .view = .keys } },
            .{ .label = "Backups", .keywords = "rclone verify restore", .target = .{ .view = .backups } },
            .{ .label = "AI", .keywords = "assistant chat commands", .target = .{ .view = .ai } },
            .{ .label = "VNC", .keywords = "remote desktop screen", .target = .{ .view = .vnc } },
            .{ .label = "History", .keywords = "replay audit commands", .target = .{ .view = .history } },
            .{ .label = "Agent", .keywords = "ssh-agent jump host bastion", .target = .{ .view = .agent } },
        };
        for (view_candidates) |cand| {
            if (morph_menu.fuzzyMatchScore(query, cand.label, cand.keywords)) |score| {
                if (score > best_score) {
                    best_score = score;
                    best_target = cand.target;
                }
            }
        }
    }

    for (model.saved_frame_rows()) |fr| {
        if (morph_menu.fuzzyMatchScore(query, fr.name, fr.summary)) |score| {
            if (score > best_score) {
                best_score = score;
                best_target = .{ .saved_frame = fr.index };
            }
        }
    }

    for (model.palette_server_rows()) |srv| {
        var kw_buf: [192]u8 = undefined;
        const keywords = std.fmt.bufPrint(&kw_buf, "{s} {s} {s}", .{ srv.host, srv.user, srv.group }) catch srv.host;
        if (morph_menu.fuzzyMatchScore(query, srv.name, keywords)) |score| {
            if (score > best_score) {
                best_score = score;
                best_target = .{ .server = srv.id };
            }
        }
    }

    switch (best_target) {
        .none => return,
        .add_server => {
            model.palette_open = false;
            openAddProfile(model);
        },
        .settings => {
            model.palette_open = false;
            model.settings_open = true;
            model.settings_section = if (model.has_active_tab()) .credentials else .appearance;
            model.status_line = "Settings";
            if (model.morph.surface == .palette) model.morph.close(false);
        },
        .toggle_theme => {
            model.palette_open = false;
            const next_dark = !model.dark;
            model.theme_pref = if (next_dark) .dark else .light;
            model.dark = next_dark;
            if (model.morph.surface == .palette) model.morph.close(false);
        },
        .section => |sec| setSection(model, sec),
        .view => |route| {
            model.palette_open = false;
            setView(model, route);
        },
        .saved_frame => |idx| loadSavedWorkspaceFrame(model, idx),
        .server => |id| openTab(model, id, .terminal),
    }
}

fn reloadSavedFrames(model: *Model) void {
    if (history_io_ready and frames_path.len > 0) {
        model.saved_frames = frames_store.load(app_io, std.heap.page_allocator, frames_path) catch .{};
    }
    rebuildSavedFrameRows(model);
}

fn persistSavedFrames(model: *Model) void {
    if (history_io_ready and frames_path.len > 0) {
        frames_store.save(app_io, std.heap.page_allocator, frames_path, &model.saved_frames) catch {};
    }
}

fn openSaveFrameForm(model: *Model) void {
    model.frame_name_buffer.clear();
    model.frame_save_error_len = 0;
    if (model.layout_menu_open) {
        model.morph.surface = .layout_frames;
        model.morph.setSubView(.save_frame, 328.0, 224.0);
    } else {
        model.views_menu_pane_id = 0;
        model.views_menu_open = false;
        model.pane_menu_pane_id = 0;
        model.pane_menu_open = false;
        model.morph.open(.top_drip, .save_frame, 0, false, 340.0, 224.0);
    }
    refreshShell(model);
}

fn saveCurrentWorkspaceFrame(model: *Model) void {
    const raw_name = std.mem.trim(u8, model.frame_name_buffer.text(), " \t\r\n");
    if (raw_name.len == 0) {
        copyIntoBuf(&model.frame_save_error_buf, &model.frame_save_error_len, "Enter a name for this frame.");
        return;
    }
    if (model.tabs_len == 0) {
        copyIntoBuf(&model.frame_save_error_buf, &model.frame_save_error_len, "Open at least one server pane first.");
        return;
    }
    var frame: frames_store.SavedFrame = .{
        .layout_variant = model.layout_variant,
        .main_split = model.workspace_plan.main_fraction,
        .sub_a_split = model.workspace_plan.a_fraction,
        .sub_b_split = model.workspace_plan.b_fraction,
    };
    frame.setName(raw_name);
    var idx: usize = 0;
    while (idx < model.tabs_len) : (idx += 1) {
        frame.addPane(model.tabs[idx].server_id, @tagName(model.tabs[idx].view));
    }
    model.saved_frames.upsert(frame) catch {
        copyIntoBuf(&model.frame_save_error_buf, &model.frame_save_error_len, "Could not save workspace frame.");
        return;
    };
    persistSavedFrames(model);
    model.frame_name_buffer.clear();
    model.frame_save_error_len = 0;
    closeWorkspaceMenus(model);
    refreshShell(model);
    var toast_buf: [96]u8 = undefined;
    const msg = std.fmt.bufPrint(&toast_buf, "Saved frame \"{s}\"", .{frame.name()}) catch "Saved workspace frame";
    showToast(model, msg);
}

fn loadSavedWorkspaceFrame(model: *Model, index: usize) void {
    if (index >= model.saved_frames.len) return;
    const frame = model.saved_frames.items[index];
    model.prev_layout_variant = model.layout_variant;
    model.palette_open = false;
    closeWorkspaceMenus(model);

    // Close existing tabs not present in the target frame so the workspace restores cleanly.
    var existing = model.tabs_len;
    while (existing > 0) {
        existing -= 1;
        const sid = model.tabs[existing].server_id;
        var keep = false;
        var p_idx: usize = 0;
        while (p_idx < frame.panes_len) : (p_idx += 1) {
            if (std.mem.eql(u8, frame.panes[p_idx].serverId(), sid)) {
                keep = true;
                break;
            }
        }
        if (!keep) closeTab(model, existing);
    }

    var opened: usize = 0;
    var p_idx: usize = 0;
    while (p_idx < frame.panes_len) : (p_idx += 1) {
        const pane = &frame.panes[p_idx];
        const srv = findServer(model, pane.serverId());
        if (srv.id.len == 0) continue;
        const route = parseRoute(pane.routeName()) orelse .terminal;
        openTab(model, srv.id, route);
        opened += 1;
    }

    if (opened == 0) {
        showToast(model, "None of this frame's servers exist in your fleet");
        refreshShell(model);
        return;
    }

    model.layout_variant = frame.layout_variant;
    model.layout_custom = false;
    model.focused_pane_id = 0;
    syncWorkspaceLayout(model);
    if (model.workspace_plan.main_split_node != workspace.invalid_node) {
        model.workspace_layout.setPageSplitFraction(model.workspace_page, model.workspace_plan.main_split_node, frame.main_split);
    }
    if (model.workspace_plan.a_split_node != workspace.invalid_node and model.workspace_plan.a_split_node != model.workspace_plan.main_split_node) {
        model.workspace_layout.setPageSplitFraction(model.workspace_page, model.workspace_plan.a_split_node, frame.sub_a_split);
    }
    if (model.workspace_plan.b_split_node != workspace.invalid_node and model.workspace_plan.b_split_node != model.workspace_plan.main_split_node) {
        model.workspace_layout.setPageSplitFraction(model.workspace_page, model.workspace_plan.b_split_node, frame.sub_b_split);
    }
    refreshShell(model);
    var toast_buf: [96]u8 = undefined;
    const msg = std.fmt.bufPrint(&toast_buf, "Loaded frame \"{s}\"", .{frame.name()}) catch "Loaded workspace frame";
    showToastWithAction(model, msg, .undo_layout, "Undo");
}

fn deleteSavedWorkspaceFrame(model: *Model, index: usize) void {
    if (!model.saved_frames.removeAt(index)) return;
    persistSavedFrames(model);
    refreshShell(model);
    showToast(model, "Saved frame deleted");
}

fn dockDripToEdge(model: *Model, edge: morph_menu.DripDockEdge) void {
    model.views_menu_pane_id = 0;
    model.views_menu_open = false;
    model.pane_menu_pane_id = 0;
    model.pane_menu_open = false;
    model.layout_menu_open = false;
    model.morph.dock_edge = edge;
    model.morph.dragging_handle = false;
    model.drip_drag_hint_len = 0;
    model.morph.setWhisper(edge.whisperText());
    if (edge == .top) {
        model.morph.open(.top_drip, .root, 0, false, 360.0, 178.0);
    } else {
        model.morph.open(.edge_drawer, .root, 0, false, 272.0, 320.0);
    }
    showToast(model, edge.whisperText());
    refreshShell(model);
}

fn handleDripDrag(model: *Model, event: PaneDragEvent) void {
    if (event.phase == 2) {
        model.morph.dragging_handle = false;
        model.drip_drag_hint_len = 0;
        refreshShell(model);
        return;
    }
    const preview = morph_menu.resolveDropEdge(event.x, event.y, event.viewWidth, event.viewHeight, model.morph.dock_edge);
    if (event.phase == 0) {
        model.morph.dragging_handle = true;
        model.morph.drag_x = event.x;
        model.morph.drag_y = event.y;
        model.morph.drag_preview_edge = preview;
        const hint = switch (preview) {
            .left => "Release to dock Oars menu at the left edge",
            .right => "Release to dock Oars menu at the right edge",
            .top => "Release to keep Oars menu in the top bar",
        };
        copyIntoBuf(&model.drip_drag_hint_buf, &model.drip_drag_hint_len, hint);
        refreshShell(model);
        return;
    }
    model.morph.dragging_handle = false;
    model.drip_drag_hint_len = 0;
    dockDripToEdge(model, preview);
}

fn applyMorphHoverAction(model: *Model, action: morph_menu.HoverAction) void {
    switch (action) {
        .none => {},
        .open_top_drip => {
            model.views_menu_pane_id = 0;
            model.views_menu_open = false;
            model.pane_menu_pane_id = 0;
            model.pane_menu_open = false;
            model.layout_menu_open = false;
            model.morph.open(.top_drip, .root, 0, true, 360.0, 178.0);
            refreshShell(model);
        },
        .open_status_drip => {
            model.views_menu_pane_id = 0;
            model.views_menu_open = false;
            model.pane_menu_pane_id = 0;
            model.pane_menu_open = false;
            model.layout_menu_open = false;
            model.morph.open(.status_drip, .root, 0, true, 290.0, 56.0);
            refreshShell(model);
        },
        .open_edge_drawer => {
            model.views_menu_pane_id = 0;
            model.views_menu_open = false;
            model.pane_menu_pane_id = 0;
            model.pane_menu_open = false;
            model.layout_menu_open = false;
            model.morph.open(.edge_drawer, .root, 0, true, 272.0, 320.0);
            refreshShell(model);
        },
        .close_surface => {
            if (model.morph.opened_by_hover) {
                model.morph.close(true);
                refreshShell(model);
            }
        },
    }
}

fn setSection(model: *Model, section: Section) void {
    model.section = section;
    model.active_tab = max_tabs;
    model.focused_pane_id = 0;
    model.palette_open = false;
    model.history_confirm_clear = false;
    closeWorkspaceMenus(model);
    if (section == .overview or section == .activity) {
        rebuildHistoryAndAuditViews(model);
    }
    if (section == .automation) {
        reloadScripts(model);
        reloadDeployProfiles(model);
        rebuildBroadcastView(model);
    }
    if (section == .security) {
        ensureKeysSourcePath(model);
    }
    if (section == .backups) {
        ensureBackupRestoreDir(model);
        reloadBackupJobs(model);
    }
    if (section == .ai_context) {
        reloadAiWorkspaceState(model);
        syncAiContextSummary(model);
    }
    refreshShell(model);
}

fn parseSection(name: []const u8) ?Section {
    inline for (@typeInfo(Section).@"enum".fields) |field| {
        if (std.mem.eql(u8, name, field.name)) return @field(Section, field.name);
    }
    return null;
}

fn parseRoute(name: []const u8) ?Route {
    inline for (@typeInfo(Route).@"enum".fields) |field| {
        if (std.mem.eql(u8, name, field.name)) return @field(Route, field.name);
    }
    return null;
}

fn openTab(model: *Model, id: []const u8, view: Route) void {
    const server = findServer(model, id);
    if (server.id.len == 0) return;
    model.route = view;
    model.palette_open = false;
    closeWorkspaceMenus(model);
    if (findTabIndex(model, id)) |index| {
        model.tabs[index].view = view;
        model.active_tab = index;
        model.selected = id;
        const pane_id = model.tabs[index].session.terminal_key;
        if (model.focused_pane_id != 0) model.focused_pane_id = pane_id;
        model.workspace_layout.activatePane(pane_id);
        model.workspace_page = model.workspace_layout.findPageForPane(pane_id);
        refreshShell(model);
        return;
    }
    if (model.tabs_len == model.tabs.len) {
        model.status_line = "All 16 panes are open";
        return;
    }
    if (model.tabs_len == 0) {
        model.layout_variant = model.default_layout_variant;
        model.layout_custom = false;
    }
    const key = allocateTerminalKey(model) orelse {
        model.status_line = "No terminal session available";
        return;
    };
    model.tabs[model.tabs_len] = .{
        .server_id = server.id,
        .view = view,
        .session = .{ .terminal_key = key, .vnc_surface_key = 1000 + key },
    };
    model.active_tab = model.tabs_len;
    model.tabs_len += 1;
    model.selected = id;
    if (model.focused_pane_id != 0) model.focused_pane_id = key;
    syncWorkspaceLayout(model);
    refreshShell(model);
}

fn duplicatePane(model: *Model, source_pane_id: u64) void {
    const source_index = findTabByPaneId(model, source_pane_id) orelse return;
    const server_id = model.tabs[source_index].server_id;
    const server = findServer(model, server_id);
    if (server.id.len == 0) return;
    closeWorkspaceMenus(model);
    if (model.tabs_len == model.tabs.len) {
        model.status_line = "All 16 panes are open";
        showToast(model, "All 16 panes are open");
        return;
    }
    const key = allocateTerminalKey(model) orelse {
        model.status_line = "No terminal session available";
        return;
    };
    model.tabs[model.tabs_len] = .{
        .server_id = server.id,
        .view = .terminal,
        .session = .{ .terminal_key = key, .vnc_surface_key = 1000 + key },
    };
    model.active_tab = model.tabs_len;
    model.tabs_len += 1;
    model.selected = server.id;
    model.route = .terminal;
    model.focused_pane_id = 0;
    syncWorkspaceLayout(model);
    refreshShell(model);
    showToast(model, "Opened another view");
}

fn activateTab(model: *Model, index: usize) void {
    if (index >= model.tabs_len) return;
    model.active_tab = index;
    model.selected = model.tabs[index].server_id;
    model.route = model.tabs[index].view;
    model.palette_open = false;
    model.history_confirm_clear = false;
    model.logs_search_buffer.set(model.tabs[index].session.logsSearchQuery());
    closeWorkspaceMenus(model);
    const pane_id = model.tabs[index].session.terminal_key;
    if (model.focused_pane_id != 0) model.focused_pane_id = pane_id;
    model.workspace_layout.activatePane(pane_id);
    model.workspace_page = model.workspace_layout.findPageForPane(pane_id);
    if (model.tabs[index].view == .history) rebuildHistoryAndAuditViews(model);
    if (model.tabs[index].view == .scripts) {
        reloadScripts(model);
        rebuildBroadcastView(model);
    }
    if (model.tabs[index].view == .deploy) {
        reloadDeployProfiles(model);
    }
    if (model.tabs[index].view == .keys) {
        ensureKeysSourcePath(model);
    }
    if (model.tabs[index].view == .backups) {
        ensureBackupRestoreDir(model);
        reloadBackupJobs(model);
    }
    if (model.tabs[index].view == .vnc) {
        syncVncPortInputFromSession(model, &model.tabs[index].session);
    }
    if (model.tabs[index].view == .agent) {
        if (!model.agent_probed) refreshLocalAgent(model, false);
        rebuildJumpChainView(model);
    }
    refreshShell(model);
}

fn activatePaneById(model: *Model, pane_id: u64) void {
    const index = findTabByPaneId(model, pane_id) orelse return;
    activateTab(model, index);
}

fn closeTab(model: *Model, index: usize) void {
    if (index >= model.tabs_len) return;
    const closing_active = index == model.active_tab;
    const session = &model.tabs[index].session;
    const key = session.terminal_key;
    if (model.focused_pane_id == key) model.focused_pane_id = 0;
    if (model.views_menu_pane_id == key) model.views_menu_pane_id = 0;
    if (model.pane_menu_pane_id == key) model.pane_menu_pane_id = 0;
    if (model.files_dialog_pane_id == key) model.files_dialog_kind = .none;
    if (model.file_editor_pane_id == key) model.file_editor_open = false;
    clearLogsViewRows(model);
    retireSessionConnection(model, session, "");
    session.deinit();
    releaseTerminalKey(model, key);
    model.tabs[index].session = .{};

    var cursor = index;
    while (cursor + 1 < model.tabs_len) : (cursor += 1) model.tabs[cursor] = model.tabs[cursor + 1];
    model.tabs_len -= 1;
    model.tabs[model.tabs_len] = .{};
    if (model.tabs_len == 0) {
        model.active_tab = max_tabs;
        model.selected = "";
        model.settings_open = false;
        model.section = .overview;
    } else if (closing_active) {
        model.active_tab = @min(index, model.tabs_len - 1);
        model.selected = model.tabs[model.active_tab].server_id;
        model.route = model.tabs[model.active_tab].view;
    } else if (index < model.active_tab) {
        model.active_tab -= 1;
    }
    syncWorkspaceLayout(model);
    refreshShell(model);
}

fn setViewForTab(model: *Model, index: usize, view: Route) void {
    if (index >= model.tabs_len) return;
    model.active_tab = index;
    model.selected = model.tabs[index].server_id;
    model.tabs[index].view = view;
    model.route = view;
    model.palette_open = false;
    closeWorkspaceMenus(model);
    if (view == .monitor and model.tabs[index].session.state == .ready) {
        requestMonitorForSession(model, &model.tabs[index].session);
    }
    if (view == .files and model.tabs[index].session.state == .ready and !model.tabs[index].session.files_loaded) {
        requestSftpList(model, &model.tabs[index].session, model.tabs[index].session.filesPath());
    }
    if (view == .logs) {
        model.logs_search_buffer.set(model.tabs[index].session.logsSearchQuery());
        if (model.tabs[index].session.state == .ready and !model.tabs[index].session.logs_loaded and model.tabs[index].session.logs_pending_key == 0) {
            requestLogsScan(model, &model.tabs[index].session);
        }
    }
    if (view == .history) {
        model.history_confirm_clear = false;
        rebuildHistoryAndAuditViews(model);
    }
    if (view == .scripts) {
        reloadScripts(model);
        rebuildBroadcastView(model);
    }
    if (view == .deploy) {
        reloadDeployProfiles(model);
    }
    if (view == .keys) {
        ensureKeysSourcePath(model);
    }
    if (view == .backups) {
        ensureBackupRestoreDir(model);
        reloadBackupJobs(model);
    }
    if (view == .ai) {
        reloadAiWorkspaceState(model);
        syncAiContextSummary(model);
    }
    if (view == .vnc) {
        syncVncPortInputFromSession(model, &model.tabs[index].session);
    }
    if (view == .agent) {
        if (!model.agent_probed) refreshLocalAgent(model, false);
        rebuildJumpChainView(model);
    }
    refreshShell(model);
}

fn setView(model: *Model, view: Route) void {
    if (!model.has_active_tab()) return;
    setViewForTab(model, model.active_tab, view);
}

fn setViewForPane(model: *Model, pane_id: u64, view: Route) void {
    const index = findTabByPaneId(model, pane_id) orelse return;
    setViewForTab(model, index, view);
}

fn toggleFocusPane(model: *Model, pane_id: u64) void {
    const index = findTabByPaneId(model, pane_id) orelse return;
    closeWorkspaceMenus(model);
    if (model.focused_pane_id == pane_id) {
        model.focused_pane_id = 0;
        model.status_line = "Exited focus mode";
        showToast(model, "Exited focus mode");
    } else {
        model.active_tab = index;
        model.selected = model.tabs[index].server_id;
        model.route = model.tabs[index].view;
        model.focused_pane_id = pane_id;
        model.workspace_layout.activatePane(pane_id);
        model.status_line = "Focus mode";
        showToast(model, "Focus mode");
    }
    refreshShell(model);
}

fn setLayoutVariant(model: *Model, variant: workspace.Variant) void {
    model.prev_layout_variant = model.layout_variant;
    model.layout_variant = variant;
    model.layout_custom = false;
    model.focused_pane_id = 0;
    closeWorkspaceMenus(model);
    syncWorkspaceLayout(model);
    refreshShell(model);
    var buf: [64]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "{s} layout", .{variant.label()}) catch variant.label();
    showToastWithAction(model, msg, .undo_layout, "Undo");
}

fn saveDefaultLayout(model: *Model) void {
    model.default_layout_variant = model.layout_variant;
    model.layout_menu_open = false;
    showToast(model, "Default layout saved");
}

fn applyDock(model: *Model, source_pane: u64, target_pane: u64, position: workspace.DockPosition) void {
    if (source_pane == 0 or target_pane == 0 or source_pane == target_pane) return;
    closeWorkspaceMenus(model);
    model.focused_pane_id = 0;
    model.workspace_layout = model.workspace_layout.dock(source_pane, target_pane, position);
    model.layout_custom = true;
    if (findTabByPaneId(model, source_pane)) |index| {
        model.active_tab = index;
        model.selected = model.tabs[index].server_id;
        model.route = model.tabs[index].view;
    }
    model.workspace_layout.activatePane(source_pane);
    model.workspace_page = model.workspace_layout.findPageForPane(source_pane);
    model.status_line = "Pane moved";
    showToast(model, "Pane moved");
    refreshShell(model);
}

fn splitOutPane(model: *Model, pane_id: u64) void {
    closeWorkspaceMenus(model);
    model.focused_pane_id = 0;
    model.workspace_layout = model.workspace_layout.splitOutOfGroup(pane_id);
    model.layout_custom = true;
    if (findTabByPaneId(model, pane_id)) |index| {
        model.active_tab = index;
        model.selected = model.tabs[index].server_id;
        model.route = model.tabs[index].view;
    }
    model.workspace_page = model.workspace_layout.findPageForPane(pane_id);
    model.status_line = "Pane split out";
    showToast(model, "Pane split out");
    refreshShell(model);
}

fn clearDragState(model: *Model) void {
    model.dragging_pane_id = 0;
    model.drag_target_slot = 255;
    model.drag_hint_len = 0;
}

fn setDragHint(model: *Model, message: []const u8) void {
    const len = @min(message.len, model.drag_hint_buf.len);
    @memcpy(model.drag_hint_buf[0..len], message[0..len]);
    model.drag_hint_len = len;
}

fn handlePaneDrag(model: *Model, event: PaneDragEvent) void {
    if (model.focused_pane_id != 0 or model.tabs_len < 2) {
        clearDragState(model);
        return;
    }
    // Phase 2 = cancel (Escape / capture lost / window blur).
    if (event.phase == 2) {
        const was_dragging = model.dragging_pane_id != 0;
        clearDragState(model);
        if (was_dragging) {
            model.status_line = "Move cancelled. Layout unchanged.";
            showToast(model, "Move cancelled. Layout unchanged.");
        }
        refreshShell(model);
        return;
    }

    const ws_x = model.sidebar_width() + 1.0;
    const ws_y: f32 = model.header_height() + 1.0 + 38.0 + 1.0;
    const ws_w = @max(1.0, event.viewWidth - ws_x);
    const ws_h = @max(1.0, event.viewHeight - ws_y - 34.0);
    const nx = (event.x - ws_x) / ws_w;
    const ny = (event.y - ws_y) / ws_h;
    const target = workspace.dropTargetAt(&model.workspace_plan, event.sourceId, nx, ny);

    // Phase 0 = live drag move.
    if (event.phase == 0) {
        model.dragging_pane_id = event.sourceId;
        if (target) |dest| {
            model.drag_target_slot = @intFromEnum(dest.slot);
            const target_name = if (findTabByPaneId(model, dest.target_pane_id)) |idx|
                findServer(model, model.tabs[idx].server_id).name
            else
                "pane";
            var buf: [160]u8 = undefined;
            const hint = std.fmt.bufPrint(&buf, "{s}: {s} · Escape cancels", .{ dest.position.caption(), target_name }) catch dest.position.caption();
            setDragHint(model, hint);
        } else {
            model.drag_target_slot = 255;
            setDragHint(model, "Drop at an edge to split, or in the center to group · Escape cancels");
        }
        refreshShell(model);
        return;
    }

    // Phase 1 = drop commit.
    if (event.phase == 1) {
        clearDragState(model);
        if (target) |dest| {
            applyDock(model, event.sourceId, dest.target_pane_id, dest.position);
        } else {
            model.status_line = "Move cancelled. Layout unchanged.";
            showToast(model, "Move cancelled. Layout unchanged.");
            refreshShell(model);
        }
    }
}

fn resizeMainSplit(model: *Model, fraction: f32) void {
    const split_node = model.workspace_plan.main_split_node;
    if (split_node == workspace.invalid_node) return;
    model.workspace_layout.setPageSplitFraction(model.workspace_page, split_node, fraction);
    model.layout_custom = true;
    refreshShell(model);
}

fn resizeSubSplit(model: *Model, is_a: bool, fraction: f32) void {
    const split_node = if (is_a) model.workspace_plan.a_split_node else model.workspace_plan.b_split_node;
    if (split_node == workspace.invalid_node) return;
    if (split_node == model.workspace_plan.main_split_node) {
        // Flattened 3-col ([0]|[1|2]) or 4-col ([0|1]|[2|3]) on root row.
        if (is_a) {
            model.workspace_layout.setPagePairFraction(model.workspace_page, split_node, 0, 1, fraction);
        } else if (model.workspace_plan.a_split_h) {
            model.workspace_layout.setPagePairFraction(model.workspace_page, split_node, 2, 3, fraction);
        } else {
            model.workspace_layout.setPagePairFraction(model.workspace_page, split_node, 1, 2, fraction);
        }
    } else {
        model.workspace_layout.setPageSplitFraction(model.workspace_page, split_node, fraction);
    }
    model.layout_custom = true;
    refreshShell(model);
}

fn devEnv(name: [*:0]const u8) ?[]const u8 {
    const value = std.c.getenv(name) orelse return null;
    return std.mem.span(value);
}

fn resolveDataPaths(init: std.process.Init) void {
    var data_buffer: [1024]u8 = undefined;
    var resolved_dir: []const u8 = "";

    if (init.environ_map.get("OARS_NATIVE_DATA_DIR")) |override| {
        resolved_dir = override;
    } else {
        const env = native_sdk.app_dirs.Env{
            .home = init.environ_map.get("HOME"),
            .xdg_data_home = init.environ_map.get("XDG_DATA_HOME"),
            .local_app_data = init.environ_map.get("LOCALAPPDATA"),
            .app_data = init.environ_map.get("APPDATA"),
            .temp = init.environ_map.get("TEMP"),
            .tmp = init.environ_map.get("TMP"),
            .tmpdir = init.environ_map.get("TMPDIR"),
        };
        if (native_sdk.app_dirs.resolveOne(.{ .name = "Oars Native" }, native_sdk.app_dirs.currentPlatform(), env, .data, &data_buffer)) |resolved| {
            resolved_dir = resolved;
        } else |_| {
            const home = init.environ_map.get("HOME") orelse return;
            resolved_dir = std.fmt.bufPrint(&data_buffer, "{s}/.oars-native", .{home}) catch return;
        }
    }

    std.Io.Dir.cwd().createDirPath(init.io, resolved_dir) catch {};
    var absolute_buffer: [1024]u8 = undefined;
    if (std.Io.Dir.cwd().realPathFile(init.io, resolved_dir, &absolute_buffer)) |length| {
        @memcpy(data_dir_storage[0..length], absolute_buffer[0..length]);
        data_dir = data_dir_storage[0..length];
    } else |_| {
        const length = @min(resolved_dir.len, data_dir_storage.len);
        @memcpy(data_dir_storage[0..length], resolved_dir[0..length]);
        data_dir = data_dir_storage[0..length];
    }

    known_hosts_path = native_sdk.app_dirs.join(native_sdk.app_dirs.currentPlatform(), &known_hosts_path_buf, &.{ data_dir, "known_hosts.json" }) catch "";
    servers_path = native_sdk.app_dirs.join(native_sdk.app_dirs.currentPlatform(), &servers_path_buf, &.{ data_dir, "servers.json" }) catch "";
    frames_path = native_sdk.app_dirs.join(native_sdk.app_dirs.currentPlatform(), &frames_path_buf, &.{ data_dir, "frames.json" }) catch "";
}

const Auth = union(enum) {
    password: []u8,
    key: struct {
        path: []u8,
        passphrase: []u8,
    },
    agent: struct {
        socket_path: ?[]u8 = null,
        fingerprint: ?[]u8 = null,
    },
};

pub const AuthKind = enum { password, key, agent };

const VncMediaSinkAdapter = struct {
    sink: native_sdk.platform.VideoFrameSink,

    pub fn pushFrame(self: VncMediaSinkAdapter, width: usize, height: usize, rgba8: []const u8) anyerror!void {
        return self.sink.push(width, height, rgba8);
    }
};

const VncSnapshot = struct {
    state: vnc_ops.VncState = .offline,
    width: u16 = 0,
    height: u16 = 0,
    frames: u64 = 0,
    desktop_name_len: usize = 0,
    error_len: usize = 0,
    server_clip_dirty: bool = false,
    server_clip_len: usize = 0,
};

const JumpHopResolveCtx = struct {
    allocator: std.mem.Allocator,
    home: ?[]const u8,
    explicit_agent_socket: ?[]const u8,
    allocated_paths: std.ArrayList([]u8) = .empty,

    fn deinit(self: *JumpHopResolveCtx) void {
        for (self.allocated_paths.items) |p| self.allocator.free(p);
        self.allocated_paths.deinit(self.allocator);
    }

    fn resolve(ctx_ptr: ?*anyopaque, server: *const servers.Server) ?vnc_ops.HopAuth {
        const self: *JumpHopResolveCtx = @ptrCast(@alignCast(ctx_ptr orelse return null));
        return switch (server.auth_method) {
            .agent => .{ .agent = .{ .socket_path = self.explicit_agent_socket } },
            .key => blk: {
                if (server.key_path.len == 0) break :blk null;
                const expanded = servers.expandHome(self.allocator, server.key_path, self.home) catch break :blk null;
                self.allocated_paths.append(self.allocator, @constCast(expanded)) catch {
                    self.allocator.free(expanded);
                    break :blk null;
                };
                break :blk .{ .key = .{
                    .path = expanded,
                    .passphrase = devEnv("OARS_TEST_SSH_PASSPHRASE") orelse "",
                } };
            },
            .password => blk: {
                const pw = devEnv("OARS_TEST_SSH_PASSWORD") orelse break :blk null;
                break :blk .{ .password = pw };
            },
        };
    }
};

const Connection = struct {
    allocator: std.mem.Allocator,
    thread: ?std.Thread = null,
    connected: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    output_mutex: std.atomic.Mutex = .unlocked,
    output: [64 * 1024]u8 = undefined,
    output_start: usize = 0,
    output_len: usize = 0,
    input_mutex: std.atomic.Mutex = .unlocked,
    input: [16 * 1024]u8 = undefined,
    input_start: usize = 0,
    input_len: usize = 0,
    resize_mutex: std.atomic.Mutex = .unlocked,
    resize_pending: bool = false,
    resize_cols: u16 = 80,
    resize_rows: u16 = 24,
    error_buf: [256]u8 = undefined,
    error_len: usize = 0,
    trust_mutex: std.atomic.Mutex = .unlocked,
    trust_pending: bool = false,
    trust_decided: bool = false,
    trust_accept: bool = false,
    trust_changed: bool = false,
    trust_fingerprint: [64]u8 = undefined,
    trust_fingerprint_len: usize = 0,
    trust_old: [64]u8 = undefined,
    trust_old_len: usize = 0,
    trust_algorithm: []const u8 = "",
    trust_host: []const u8 = "",
    trust_port: u16 = 22,
    request_mutex: std.atomic.Mutex = .unlocked,
    request_pending: bool = false,
    request_ready: bool = false,
    request_key: u64 = 0,
    request_next_key: u64 = 1,
    request_command: [1024]u8 = undefined,
    request_command_len: usize = 0,
    response: [64 * 1024]u8 = undefined,
    response_len: usize = 0,
    response_ok: bool = false,
    response_key: u64 = 0,
    response_error: [128]u8 = undefined,
    response_error_len: usize = 0,
    sftp_mutex: std.atomic.Mutex = .unlocked,
    sftp_request: ?sftp_ops.Request = null,
    sftp_response: ?sftp_ops.Response = null,
    sftp_next_key: u64 = 1,
    logs_mutex: std.atomic.Mutex = .unlocked,
    logs_request: ?logs_ops.Request = null,
    logs_response: ?logs_ops.Response = null,
    logs_next_key: u64 = 1,
    ops_mutex: std.atomic.Mutex = .unlocked,
    ops_request: ?OpsCmdRequest = null,
    ops_response: ?OpsCmdResponse = null,
    ops_next_key: u64 = 1,
    vnc_mutex: std.atomic.Mutex = .unlocked,
    vnc_want_connect: bool = false,
    vnc_want_disconnect: bool = false,
    vnc_target_port: u16 = 5900,
    vnc_password_buf: [128]u8 = [_]u8{0} ** 128,
    vnc_password_len: usize = 0,
    vnc_sink: native_sdk.platform.VideoFrameSink = .{},
    vnc_has_sink: bool = false,
    vnc_state: vnc_ops.VncState = .offline,
    vnc_width: u16 = 0,
    vnc_height: u16 = 0,
    vnc_frames: u64 = 0,
    vnc_desktop_name_buf: [256]u8 = [_]u8{0} ** 256,
    vnc_desktop_name_len: usize = 0,
    vnc_error_buf: [256]u8 = [_]u8{0} ** 256,
    vnc_error_len: usize = 0,
    vnc_server_clip_buf: [1024]u8 = [_]u8{0} ** 1024,
    vnc_server_clip_len: usize = 0,
    vnc_server_clip_dirty: bool = false,
    vnc_input_queue: vnc_ops.InputQueue = undefined,
    vnc_input_queue_ready: bool = false,

    fn create(allocator: std.mem.Allocator) !*Connection {
        const self = try allocator.create(Connection);
        self.* = .{ .allocator = allocator };
        self.vnc_input_queue = vnc_ops.InputQueue.init(allocator);
        self.vnc_input_queue_ready = true;
        return self;
    }

    fn destroy(self: *Connection) void {
        if (self.sftp_request) |*req| req.deinit(self.allocator);
        if (self.sftp_response) |*resp| resp.deinit(self.allocator);
        if (self.logs_request) |*req| req.deinit(self.allocator);
        if (self.logs_response) |*resp| resp.deinit(self.allocator);
        if (self.ops_request) |*req| req.deinit(self.allocator);
        if (self.ops_response) |*resp| resp.deinit(self.allocator);
        std.crypto.secureZero(u8, &self.vnc_password_buf);
        if (self.vnc_input_queue_ready) {
            self.vnc_input_queue.deinit();
            self.vnc_input_queue_ready = false;
        }
        self.allocator.destroy(self);
    }

    pub fn requestVncConnect(self: *Connection, port: u16, password: []const u8, sink: ?native_sdk.platform.VideoFrameSink) void {
        lockSpin(&self.vnc_mutex);
        defer self.vnc_mutex.unlock();
        self.vnc_target_port = port;
        std.crypto.secureZero(u8, &self.vnc_password_buf);
        const plen = @min(password.len, self.vnc_password_buf.len);
        if (plen > 0) @memcpy(self.vnc_password_buf[0..plen], password[0..plen]);
        self.vnc_password_len = plen;
        if (sink) |s| {
            self.vnc_sink = s;
            self.vnc_has_sink = true;
        } else {
            self.vnc_sink = .{};
            self.vnc_has_sink = false;
        }
        self.vnc_error_len = 0;
        self.vnc_want_disconnect = false;
        self.vnc_want_connect = true;
        self.vnc_state = .connecting;
    }

    pub fn requestVncDisconnect(self: *Connection) void {
        lockSpin(&self.vnc_mutex);
        defer self.vnc_mutex.unlock();
        self.vnc_want_connect = false;
        self.vnc_want_disconnect = true;
        self.vnc_has_sink = false;
        self.vnc_sink = .{};
        std.crypto.secureZero(u8, &self.vnc_password_buf);
        self.vnc_password_len = 0;
        self.vnc_state = .offline;
    }

    pub fn pushVncCtrlAltDel(self: *Connection) void {
        if (!self.vnc_input_queue_ready) return;
        _ = self.vnc_input_queue.pushKey(true, vnc_ops.Keysym.control_l);
        _ = self.vnc_input_queue.pushKey(true, vnc_ops.Keysym.alt_l);
        _ = self.vnc_input_queue.pushKey(true, vnc_ops.Keysym.delete);
        _ = self.vnc_input_queue.pushKey(false, vnc_ops.Keysym.delete);
        _ = self.vnc_input_queue.pushKey(false, vnc_ops.Keysym.alt_l);
        _ = self.vnc_input_queue.pushKey(false, vnc_ops.Keysym.control_l);
    }

    pub fn pushVncClipboard(self: *Connection, text: []const u8) bool {
        if (!self.vnc_input_queue_ready) return false;
        return self.vnc_input_queue.pushCutText(text);
    }

    pub fn pushVncPointer(self: *Connection, button_mask: u8, x: u16, y: u16) bool {
        if (!self.vnc_input_queue_ready) return false;
        return self.vnc_input_queue.pushPointer(button_mask, x, y);
    }

    pub fn pushVncKey(self: *Connection, down: bool, keysym: u32) bool {
        if (!self.vnc_input_queue_ready) return false;
        return self.vnc_input_queue.pushKey(down, keysym);
    }

    fn pollVncSnapshot(
        self: *Connection,
        desktop_out: []u8,
        error_out: []u8,
        clip_out: []u8,
    ) VncSnapshot {
        lockSpin(&self.vnc_mutex);
        defer self.vnc_mutex.unlock();
        var snap = VncSnapshot{
            .state = self.vnc_state,
            .width = self.vnc_width,
            .height = self.vnc_height,
            .frames = self.vnc_frames,
        };
        const dlen = @min(self.vnc_desktop_name_len, desktop_out.len);
        if (dlen > 0) @memcpy(desktop_out[0..dlen], self.vnc_desktop_name_buf[0..dlen]);
        snap.desktop_name_len = dlen;
        const elen = @min(self.vnc_error_len, error_out.len);
        if (elen > 0) @memcpy(error_out[0..elen], self.vnc_error_buf[0..elen]);
        snap.error_len = elen;
        if (self.vnc_server_clip_dirty) {
            const clen = @min(self.vnc_server_clip_len, clip_out.len);
            if (clen > 0) @memcpy(clip_out[0..clen], self.vnc_server_clip_buf[0..clen]);
            snap.server_clip_dirty = true;
            snap.server_clip_len = clen;
            self.vnc_server_clip_dirty = false;
        }
        return snap;
    }

    fn setVncWorkerError(self: *Connection, msg: []const u8) void {
        lockSpin(&self.vnc_mutex);
        defer self.vnc_mutex.unlock();
        const len = @min(msg.len, self.vnc_error_buf.len);
        if (len > 0) @memcpy(self.vnc_error_buf[0..len], msg[0..len]);
        self.vnc_error_len = len;
        self.vnc_state = .failed;
    }

    fn processVnc(self: *Connection, io: std.Io, session: *ssh.Session, client_slot: *?vnc_ops.VncClient) bool {
        var want_disconnect = false;
        var want_connect = false;
        var port: u16 = 5900;
        var pass_buf: [128]u8 = [_]u8{0} ** 128;
        var pass_len: usize = 0;
        var has_sink = false;
        var sink: native_sdk.platform.VideoFrameSink = .{};

        {
            lockSpin(&self.vnc_mutex);
            defer self.vnc_mutex.unlock();
            if (self.vnc_want_disconnect) {
                want_disconnect = true;
                self.vnc_want_disconnect = false;
            }
            if (self.vnc_want_connect) {
                want_connect = true;
                self.vnc_want_connect = false;
                port = self.vnc_target_port;
                pass_len = self.vnc_password_len;
                if (pass_len > 0) @memcpy(pass_buf[0..pass_len], self.vnc_password_buf[0..pass_len]);
                std.crypto.secureZero(u8, &self.vnc_password_buf);
                self.vnc_password_len = 0;
            }
            has_sink = self.vnc_has_sink;
            sink = self.vnc_sink;
        }
        defer std.crypto.secureZero(u8, &pass_buf);

        if (want_disconnect) {
            if (client_slot.*) |*vc| {
                vc.deinit(io);
                client_slot.* = null;
            }
            lockSpin(&self.vnc_mutex);
            self.vnc_state = .offline;
            self.vnc_width = 0;
            self.vnc_height = 0;
            self.vnc_desktop_name_len = 0;
            self.vnc_mutex.unlock();
            return true;
        }

        if (want_connect) {
            if (client_slot.*) |*vc| {
                vc.deinit(io);
                client_slot.* = null;
            }
            const transport = vnc_ops.Transport.openSshTunnel(session, io, "127.0.0.1", port) catch |err| {
                var ebuf: [128]u8 = undefined;
                const emsg = std.fmt.bufPrint(&ebuf, "VNC tunnel to 127.0.0.1:{d} failed ({s})", .{ port, @errorName(err) }) catch "VNC tunnel failed";
                self.setVncWorkerError(emsg);
                return true;
            };
            const pwd_opt: ?[]const u8 = if (pass_len > 0) pass_buf[0..pass_len] else null;
            const vc = vnc_ops.VncClient.connect(self.allocator, io, transport, .{
                .remote_host = "127.0.0.1",
                .remote_port = port,
                .password = pwd_opt,
                .shared = true,
                .pixel_order = .rgba8,
            }, &self.stop) catch |err| {
                var ebuf: [128]u8 = undefined;
                const emsg = std.fmt.bufPrint(&ebuf, "VNC handshake failed ({s})", .{@errorName(err)}) catch "VNC handshake failed";
                self.setVncWorkerError(emsg);
                return true;
            };
            client_slot.* = vc;
            const live = &(client_slot.*.?);
            lockSpin(&self.vnc_mutex);
            self.vnc_state = .connected;
            self.vnc_width = live.framebuffer.width;
            self.vnc_height = live.framebuffer.height;
            self.vnc_frames = live.frames_received;
            const dname = live.desktopName();
            const dlen = @min(dname.len, self.vnc_desktop_name_buf.len);
            if (dlen > 0) @memcpy(self.vnc_desktop_name_buf[0..dlen], dname[0..dlen]);
            self.vnc_desktop_name_len = dlen;
            self.vnc_error_len = 0;
            self.vnc_mutex.unlock();
            return true;
        }

        const vc = if (client_slot.*) |*live| live else return false;
        const ev = if (has_sink)
            vnc_ops.pumpVncClient(vc, &self.vnc_input_queue, io, VncMediaSinkAdapter{ .sink = sink })
        else
            vnc_ops.pumpVncClient(vc, &self.vnc_input_queue, io, null);

        const event = ev catch |err| {
            vc.deinit(io);
            client_slot.* = null;
            var ebuf: [128]u8 = undefined;
            const emsg = std.fmt.bufPrint(&ebuf, "VNC stream error ({s})", .{@errorName(err)}) catch "VNC stream closed";
            self.setVncWorkerError(emsg);
            return true;
        };

        switch (event) {
            .none => return false,
            .eof => {
                vc.deinit(io);
                client_slot.* = null;
                self.setVncWorkerError("Remote VNC server closed the connection");
                return true;
            },
            .framebuffer_update, .desktop_resized => {
                lockSpin(&self.vnc_mutex);
                self.vnc_width = vc.framebuffer.width;
                self.vnc_height = vc.framebuffer.height;
                self.vnc_frames = vc.frames_received;
                self.vnc_mutex.unlock();
                return true;
            },
            .server_cut_text => {
                if (vc.takeServerClipboard(self.allocator) catch null) |clip| {
                    defer self.allocator.free(clip);
                    lockSpin(&self.vnc_mutex);
                    const clen = @min(clip.len, self.vnc_server_clip_buf.len);
                    if (clen > 0) @memcpy(self.vnc_server_clip_buf[0..clen], clip[0..clen]);
                    self.vnc_server_clip_len = clen;
                    self.vnc_server_clip_dirty = true;
                    self.vnc_mutex.unlock();
                }
                return true;
            },
            .bell, .colour_map => return true,
        }
    }

    pub fn sendOpsCmd(
        self: *Connection,
        tag: OpsCmdTag,
        item_id: []const u8,
        command: []const u8,
        max_bytes: usize,
    ) !u64 {
        return self.sendOpsCmdWithStdin(tag, item_id, command, "", max_bytes);
    }

    pub fn sendOpsCmdWithStdin(
        self: *Connection,
        tag: OpsCmdTag,
        item_id: []const u8,
        command: []const u8,
        stdin_data: []const u8,
        max_bytes: usize,
    ) !u64 {
        lockSpin(&self.ops_mutex);
        defer self.ops_mutex.unlock();
        if (self.ops_request != null or self.ops_response != null) return error.Busy;
        const owned_item: []u8 = if (item_id.len > 0) try self.allocator.dupe(u8, item_id) else &.{};
        errdefer if (owned_item.len > 0) self.allocator.free(owned_item);
        const owned_cmd: []u8 = if (command.len > 0) try self.allocator.dupe(u8, command) else &.{};
        errdefer if (owned_cmd.len > 0) {
            std.crypto.secureZero(u8, owned_cmd);
            self.allocator.free(owned_cmd);
        };
        const owned_stdin: []u8 = if (stdin_data.len > 0) try self.allocator.dupe(u8, stdin_data) else &.{};
        errdefer if (owned_stdin.len > 0) {
            std.crypto.secureZero(u8, owned_stdin);
            self.allocator.free(owned_stdin);
        };
        const key = self.ops_next_key;
        self.ops_next_key +%= 1;
        self.ops_request = .{
            .key = key,
            .tag = tag,
            .item_id = owned_item,
            .command = owned_cmd,
            .stdin_data = owned_stdin,
            .max_bytes = if (max_bytes == 0) 256 * 1024 else max_bytes,
        };
        return key;
    }

    pub fn takeOpsCmdRequest(self: *Connection) ?OpsCmdRequest {
        lockSpin(&self.ops_mutex);
        defer self.ops_mutex.unlock();
        const req = self.ops_request orelse return null;
        self.ops_request = null;
        return req;
    }

    pub fn setOpsCmdResponse(self: *Connection, response: OpsCmdResponse) void {
        lockSpin(&self.ops_mutex);
        defer self.ops_mutex.unlock();
        if (self.ops_response) |*old| old.deinit(self.allocator);
        self.ops_response = response;
    }

    pub fn takeOpsCmdResponse(self: *Connection) ?OpsCmdResponse {
        lockSpin(&self.ops_mutex);
        defer self.ops_mutex.unlock();
        const resp = self.ops_response orelse return null;
        self.ops_response = null;
        return resp;
    }

    fn isOpsCmdBusy(self: *Connection) bool {
        lockSpin(&self.ops_mutex);
        defer self.ops_mutex.unlock();
        return self.ops_request != null or self.ops_response != null;
    }

    fn drainChannelStderr(
        allocator: std.mem.Allocator,
        channel: *ssh.Channel,
        out: *std.ArrayList(u8),
        max_bytes: usize,
    ) bool {
        var err_buf: [4096]u8 = undefined;
        var read_any = false;
        while (out.items.len < max_bytes) {
            const rc = ssh.c.libssh2_channel_read_ex(channel.raw, ssh.c.SSH_EXTENDED_DATA_STDERR, &err_buf, err_buf.len);
            if (rc <= 0) break;
            read_any = true;
            const n: usize = @intCast(rc);
            const room = max_bytes - out.items.len;
            const take = @min(n, room);
            out.appendSlice(allocator, err_buf[0..take]) catch break;
        }
        return read_any;
    }

    pub fn processOpsCmd(self: *Connection, io: std.Io, session: *ssh.Session) bool {
        var req = self.takeOpsCmdRequest() orelse return false;
        defer req.deinit(self.allocator);

        const item_copy: []u8 = if (req.item_id.len > 0) self.allocator.dupe(u8, req.item_id) catch &.{} else &.{};
        var resp = OpsCmdResponse{
            .key = req.key,
            .tag = req.tag,
            .item_id = item_copy,
            .ok = false,
            .exit_code = -1,
        };

        const channel = session.openChannel(io) catch {
            resp.error_text = self.allocator.dupe(u8, "Cannot open SSH exec channel") catch &.{};
            self.setOpsCmdResponse(resp);
            return true;
        };
        defer channel.close(io);

        channel.exec(io, req.command) catch {
            resp.error_text = self.allocator.dupe(u8, "Cannot start remote command") catch &.{};
            self.setOpsCmdResponse(resp);
            return true;
        };

        if (req.stdin_data.len > 0) {
            var written_total: usize = 0;
            const stdin_deadline = std.Io.Timestamp.now(io, .real).nanoseconds + 10 * std.time.ns_per_s;
            while (written_total < req.stdin_data.len and !self.stop.load(.acquire)) {
                const n = channel.write(req.stdin_data[written_total..]);
                if (n > 0) {
                    written_total += n;
                } else {
                    if (std.Io.Timestamp.now(io, .real).nanoseconds >= stdin_deadline) break;
                    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
                }
            }
            channel.sendEof();
        }

        const max_bytes = if (req.max_bytes == 0) 256 * 1024 else req.max_bytes;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);

        var read_buf: [8192]u8 = undefined;
        const timeout_ns: i128 = 60 * std.time.ns_per_s;
        const deadline = std.Io.Timestamp.now(io, .real).nanoseconds + timeout_ns;
        var canceled = false;
        var timed_out = false;

        while (true) {
            if (self.stop.load(.acquire)) {
                canceled = true;
                break;
            }
            const stderr_got = drainChannelStderr(self.allocator, channel, &out, max_bytes);
            switch (channel.read(&read_buf)) {
                .data => |count| {
                    const room = max_bytes -| out.items.len;
                    if (room > 0) {
                        const take = @min(count, room);
                        out.appendSlice(self.allocator, read_buf[0..take]) catch {};
                    }
                    if (out.items.len >= max_bytes) break;
                },
                .again => {
                    if (stderr_got) continue;
                    if (std.Io.Timestamp.now(io, .real).nanoseconds >= deadline) {
                        timed_out = true;
                        break;
                    }
                    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
                },
                .eof => {
                    _ = drainChannelStderr(self.allocator, channel, &out, max_bytes);
                    break;
                },
            }
        }

        resp.output = out.toOwnedSlice(self.allocator) catch &.{};
        if (canceled) {
            resp.ok = false;
            resp.error_text = self.allocator.dupe(u8, "Command canceled") catch &.{};
        } else if (timed_out) {
            resp.ok = false;
            resp.error_text = self.allocator.dupe(u8, "Command timed out") catch &.{};
        } else {
            channel.waitEof(io) catch {};
            resp.exit_code = channel.exitStatus();
            resp.ok = true;
        }
        self.setOpsCmdResponse(resp);
        return true;
    }

    fn sendSftp(
        self: *Connection,
        kind: sftp_ops.OpKind,
        path: []const u8,
        path2: []const u8,
        data: []const u8,
        expected_mtime: ?u64,
    ) !u64 {
        lockSpin(&self.sftp_mutex);
        defer self.sftp_mutex.unlock();
        if (self.sftp_request != null or self.sftp_response != null) return error.Busy;
        const owned_path: []u8 = if (path.len > 0) try self.allocator.dupe(u8, path) else &.{};
        errdefer if (owned_path.len > 0) self.allocator.free(owned_path);
        const owned_path2: []u8 = if (path2.len > 0) try self.allocator.dupe(u8, path2) else &.{};
        errdefer if (owned_path2.len > 0) self.allocator.free(owned_path2);
        const owned_data: []u8 = if (data.len > 0) try self.allocator.dupe(u8, data) else &.{};
        errdefer if (owned_data.len > 0) self.allocator.free(owned_data);
        const key = self.sftp_next_key;
        self.sftp_next_key +%= 1;
        self.sftp_request = .{
            .key = key,
            .kind = kind,
            .path = owned_path,
            .path2 = owned_path2,
            .data = owned_data,
            .expected_mtime = expected_mtime,
        };
        return key;
    }

    fn takeSftpRequest(self: *Connection) ?sftp_ops.Request {
        lockSpin(&self.sftp_mutex);
        defer self.sftp_mutex.unlock();
        const req = self.sftp_request orelse return null;
        self.sftp_request = null;
        return req;
    }

    fn setSftpResponse(self: *Connection, response: sftp_ops.Response) void {
        lockSpin(&self.sftp_mutex);
        defer self.sftp_mutex.unlock();
        if (self.sftp_response) |*old| old.deinit(self.allocator);
        self.sftp_response = response;
    }

    fn takeSftpResponse(self: *Connection) ?sftp_ops.Response {
        lockSpin(&self.sftp_mutex);
        defer self.sftp_mutex.unlock();
        const resp = self.sftp_response orelse return null;
        self.sftp_response = null;
        return resp;
    }

    fn processSftp(self: *Connection, io: std.Io, session: *ssh.Session) bool {
        var req = self.takeSftpRequest() orelse return false;
        defer req.deinit(self.allocator);
        const resp = sftp_ops.execute(self.allocator, io, session, &self.stop, &req);
        self.setSftpResponse(resp);
        return true;
    }

    fn sendLogs(
        self: *Connection,
        kind: logs_ops.OpKind,
        path: []const u8,
        query: []const u8,
        lines: u32,
        extra_paths: []const []const u8,
        expected_size: u64,
        expected_mtime: u64,
        expected_mode: u32,
    ) !u64 {
        lockSpin(&self.logs_mutex);
        defer self.logs_mutex.unlock();
        if (self.logs_request != null or self.logs_response != null) return error.Busy;
        const owned_path: []u8 = if (path.len > 0) try self.allocator.dupe(u8, path) else &.{};
        errdefer if (owned_path.len > 0) self.allocator.free(owned_path);
        const owned_query: []u8 = if (query.len > 0) try self.allocator.dupe(u8, query) else &.{};
        errdefer if (owned_query.len > 0) self.allocator.free(owned_query);

        var owned_extra: [][]u8 = &.{};
        if (extra_paths.len > 0) {
            owned_extra = try self.allocator.alloc([]u8, extra_paths.len);
            var copied: usize = 0;
            errdefer {
                for (owned_extra[0..copied]) |item| self.allocator.free(item);
                self.allocator.free(owned_extra);
            }
            for (extra_paths, 0..) |p, idx| {
                owned_extra[idx] = try self.allocator.dupe(u8, p);
                copied += 1;
            }
        }

        const key = self.logs_next_key;
        self.logs_next_key +%= 1;
        self.logs_request = .{
            .key = key,
            .kind = kind,
            .path = owned_path,
            .query = owned_query,
            .lines = lines,
            .extra_paths = owned_extra,
            .expected_size = expected_size,
            .expected_mtime = expected_mtime,
            .expected_mode = expected_mode,
        };
        return key;
    }

    fn takeLogsRequest(self: *Connection) ?logs_ops.Request {
        lockSpin(&self.logs_mutex);
        defer self.logs_mutex.unlock();
        const req = self.logs_request orelse return null;
        self.logs_request = null;
        return req;
    }

    fn setLogsResponse(self: *Connection, response: logs_ops.Response) void {
        lockSpin(&self.logs_mutex);
        defer self.logs_mutex.unlock();
        if (self.logs_response) |*old| old.deinit(self.allocator);
        self.logs_response = response;
    }

    fn takeLogsResponse(self: *Connection) ?logs_ops.Response {
        lockSpin(&self.logs_mutex);
        defer self.logs_mutex.unlock();
        const resp = self.logs_response orelse return null;
        self.logs_response = null;
        return resp;
    }

    fn processLogs(self: *Connection, io: std.Io, session: *ssh.Session) bool {
        var req = self.takeLogsRequest() orelse return false;
        defer req.deinit(self.allocator);
        const resp = logs_ops.execute(self.allocator, io, session, &self.stop, &req);
        self.setLogsResponse(resp);
        return true;
    }

    fn lockSpin(mutex: *std.atomic.Mutex) void {
        while (!mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn pushOutput(self: *Connection, bytes: []const u8) void {
        lockSpin(&self.output_mutex);
        defer self.output_mutex.unlock();
        for (bytes) |byte| {
            if (self.output_len == self.output.len) {
                self.output_start = (self.output_start + 1) % self.output.len;
                self.output_len -= 1;
            }
            const index = (self.output_start + self.output_len) % self.output.len;
            self.output[index] = byte;
            self.output_len += 1;
        }
    }

    fn takeOutput(self: *Connection, out: []u8) usize {
        lockSpin(&self.output_mutex);
        defer self.output_mutex.unlock();
        const count = @min(self.output_len, out.len);
        var index: usize = 0;
        while (index < count) : (index += 1) {
            out[index] = self.output[(self.output_start + index) % self.output.len];
        }
        self.output_start = (self.output_start + count) % self.output.len;
        self.output_len -= count;
        return count;
    }

    fn pushInput(self: *Connection, bytes: []const u8) void {
        lockSpin(&self.input_mutex);
        defer self.input_mutex.unlock();
        for (bytes) |byte| {
            if (self.input_len == self.input.len) {
                self.input_start = (self.input_start + 1) % self.input.len;
                self.input_len -= 1;
            }
            const index = (self.input_start + self.input_len) % self.input.len;
            self.input[index] = byte;
            self.input_len += 1;
        }
    }

    fn takeInput(self: *Connection, out: []u8) usize {
        lockSpin(&self.input_mutex);
        defer self.input_mutex.unlock();
        const count = @min(self.input_len, out.len);
        var index: usize = 0;
        while (index < count) : (index += 1) {
            out[index] = self.input[(self.input_start + index) % self.input.len];
        }
        self.input_start = (self.input_start + count) % self.input.len;
        self.input_len -= count;
        return count;
    }

    fn setResize(self: *Connection, cols: u16, rows: u16) void {
        lockSpin(&self.resize_mutex);
        defer self.resize_mutex.unlock();
        self.resize_cols = cols;
        self.resize_rows = rows;
        self.resize_pending = true;
    }

    fn takeResize(self: *Connection) ?struct { cols: u16, rows: u16 } {
        lockSpin(&self.resize_mutex);
        defer self.resize_mutex.unlock();
        if (!self.resize_pending) return null;
        self.resize_pending = false;
        return .{ .cols = self.resize_cols, .rows = self.resize_rows };
    }

    fn setError(self: *Connection, message: []const u8) void {
        const count = @min(message.len, self.error_buf.len);
        @memcpy(self.error_buf[0..count], message[0..count]);
        self.error_len = count;
    }

    fn errorText(self: *const Connection) []const u8 {
        return self.error_buf[0..self.error_len];
    }

    fn setTrustPrompt(self: *Connection, host: []const u8, port: u16, fingerprint: []const u8, algorithm: []const u8, old: ?[]const u8) void {
        lockSpin(&self.trust_mutex);
        defer self.trust_mutex.unlock();
        self.trust_pending = true;
        self.trust_decided = false;
        self.trust_accept = false;
        self.trust_host = host;
        self.trust_port = port;
        self.trust_algorithm = algorithm;
        const count = @min(fingerprint.len, self.trust_fingerprint.len);
        @memcpy(self.trust_fingerprint[0..count], fingerprint[0..count]);
        self.trust_fingerprint_len = count;
        self.trust_old_len = 0;
        self.trust_changed = false;
        if (old) |old_fingerprint| {
            const old_count = @min(old_fingerprint.len, self.trust_old.len);
            @memcpy(self.trust_old[0..old_count], old_fingerprint[0..old_count]);
            self.trust_old_len = old_count;
            self.trust_changed = true;
        }
    }

    fn trustPending(self: *Connection) bool {
        lockSpin(&self.trust_mutex);
        defer self.trust_mutex.unlock();
        return self.trust_pending;
    }

    fn trustChanged(self: *Connection) bool {
        lockSpin(&self.trust_mutex);
        defer self.trust_mutex.unlock();
        return self.trust_changed;
    }

    fn copyTrustFingerprint(self: *Connection, out: []u8) []const u8 {
        lockSpin(&self.trust_mutex);
        defer self.trust_mutex.unlock();
        const count = @min(self.trust_fingerprint_len, out.len);
        @memcpy(out[0..count], self.trust_fingerprint[0..count]);
        return out[0..count];
    }

    fn copyTrustOld(self: *Connection, out: []u8) []const u8 {
        lockSpin(&self.trust_mutex);
        defer self.trust_mutex.unlock();
        const count = @min(self.trust_old_len, out.len);
        @memcpy(out[0..count], self.trust_old[0..count]);
        return out[0..count];
    }

    fn trustAlgorithm(self: *Connection) []const u8 {
        lockSpin(&self.trust_mutex);
        defer self.trust_mutex.unlock();
        return self.trust_algorithm;
    }

    fn trustHost(self: *Connection) []const u8 {
        lockSpin(&self.trust_mutex);
        defer self.trust_mutex.unlock();
        return self.trust_host;
    }

    fn trustPort(self: *Connection) u16 {
        lockSpin(&self.trust_mutex);
        defer self.trust_mutex.unlock();
        return self.trust_port;
    }

    fn decideTrust(self: *Connection, accept: bool) void {
        lockSpin(&self.trust_mutex);
        defer self.trust_mutex.unlock();
        self.trust_accept = accept;
        self.trust_decided = true;
    }

    fn waitTrust(self: *Connection, io: std.Io) bool {
        while (true) {
            lockSpin(&self.trust_mutex);
            const decided = self.trust_decided;
            const accept = self.trust_accept;
            self.trust_mutex.unlock();
            if (decided) return accept;
            if (self.stop.load(.acquire)) return false;
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
        }
    }

    fn clearTrust(self: *Connection) void {
        lockSpin(&self.trust_mutex);
        defer self.trust_mutex.unlock();
        self.trust_pending = false;
        self.trust_decided = false;
        self.trust_accept = false;
    }

    fn sendExec(self: *Connection, command: []const u8) !u64 {
        lockSpin(&self.request_mutex);
        defer self.request_mutex.unlock();
        if (self.request_pending or self.request_ready) return error.Busy;
        if (command.len > self.request_command.len) return error.OutOfBounds;
        @memcpy(self.request_command[0..command.len], command);
        self.request_command_len = command.len;
        self.request_key = self.request_next_key;
        self.request_next_key +%= 1;
        self.request_pending = true;
        return self.request_key;
    }

    const Request = struct { key: u64, len: usize };

    fn takeRequest(self: *Connection, output: []u8) ?Request {
        lockSpin(&self.request_mutex);
        defer self.request_mutex.unlock();
        if (!self.request_pending) return null;
        const len = @min(self.request_command_len, output.len);
        @memcpy(output[0..len], self.request_command[0..len]);
        self.request_pending = false;
        return .{ .key = self.request_key, .len = len };
    }

    const Response = struct {
        key: u64,
        ok: bool,
        data: []const u8,
        error_text: []const u8,
    };

    fn takeResponse(self: *Connection, output: []u8, error_output: []u8) ?Response {
        lockSpin(&self.request_mutex);
        defer self.request_mutex.unlock();
        if (!self.request_ready) return null;
        const len = @min(self.response_len, output.len);
        @memcpy(output[0..len], self.response[0..len]);
        const error_len = @min(self.response_error_len, error_output.len);
        @memcpy(error_output[0..error_len], self.response_error[0..error_len]);
        self.request_ready = false;
        return .{
            .key = self.response_key,
            .ok = self.response_ok,
            .data = output[0..len],
            .error_text = error_output[0..error_len],
        };
    }

    fn setResponse(self: *Connection, key: u64, ok: bool, data: []const u8, error_text: []const u8) void {
        lockSpin(&self.request_mutex);
        defer self.request_mutex.unlock();
        const len = @min(data.len, self.response.len);
        @memcpy(self.response[0..len], data[0..len]);
        self.response_len = len;
        const error_len = @min(error_text.len, self.response_error.len);
        @memcpy(self.response_error[0..error_len], error_text[0..error_len]);
        self.response_error_len = error_len;
        self.response_key = key;
        self.response_ok = ok;
        self.request_ready = true;
    }

    fn processExec(self: *Connection, io: std.Io, session: *ssh.Session) void {
        var command_buffer: [1024]u8 = undefined;
        const request = self.takeRequest(&command_buffer) orelse return;
        var response_buffer: [64 * 1024]u8 = undefined;
        var response_len: usize = 0;
        var ok = true;
        var error_text: []const u8 = "";

        const channel = session.openChannel(io) catch {
            self.setResponse(request.key, false, "", "cannot open a command channel");
            return;
        };
        defer channel.close(io);

        channel.exec(io, command_buffer[0..request.len]) catch {
            self.setResponse(request.key, false, "", "cannot start the command");
            return;
        };

        var read_buffer: [8192]u8 = undefined;
        const deadline = std.Io.Timestamp.now(io, .real).nanoseconds + 15 * std.time.ns_per_s;
        while (true) {
            switch (channel.read(&read_buffer)) {
                .data => |count| {
                    const available = response_buffer.len - response_len;
                    const copy_len = @min(count, available);
                    @memcpy(response_buffer[response_len..][0..copy_len], read_buffer[0..copy_len]);
                    response_len += copy_len;
                    if (copy_len < count) break;
                },
                .again => {
                    if (std.Io.Timestamp.now(io, .real).nanoseconds >= deadline) {
                        ok = false;
                        error_text = "command timed out";
                        break;
                    }
                    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
                },
                .eof => break,
            }
        }

        self.setResponse(request.key, ok, response_buffer[0..response_len], error_text);
    }

    fn stopRequested(context: ?*anyopaque) bool {
        const self: *Connection = @ptrCast(@alignCast(context.?));
        return self.stop.load(.acquire);
    }

    fn authKey(self: *Connection, io: std.Io, session: *ssh.Session, user: []const u8, path: []const u8, passphrase: []const u8) !void {
        const key_bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .limited(256 * 1024));
        defer self.allocator.free(key_bytes);

        var public_owned: ?[]u8 = null;
        defer if (public_owned) |bytes| self.allocator.free(bytes);
        var public_bytes: []const u8 = "";
        var public_path_buffer: [2048]u8 = undefined;
        if (std.fmt.bufPrint(&public_path_buffer, "{s}.pub", .{path})) |public_path| {
            public_owned = std.Io.Dir.cwd().readFileAlloc(io, public_path, self.allocator, .limited(64 * 1024)) catch null;
            if (public_owned) |bytes| public_bytes = bytes;
        } else |_| {}

        const user_z = try self.allocator.dupeZ(u8, user);
        defer self.allocator.free(user_z);

        if (openssh.parse(self.allocator, key_bytes, passphrase)) |parsed_value| {
            var parsed = parsed_value;
            defer parsed.deinit(self.allocator);
            if (parsed.ed25519_seed) |seed| {
                const key_pair = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
                try session.authEd25519(io, user_z, parsed.public_wire, &key_pair);
            } else {
                try session.authKeyMemory(io, user, public_bytes, key_bytes, passphrase);
            }
        } else |parse_error| switch (parse_error) {
            error.NotOpenSsh => try session.authKeyMemory(io, user, public_bytes, key_bytes, passphrase),
            else => return parse_error,
        }
    }

    fn run(
        self: *Connection,
        host: []const u8,
        port: u16,
        user: []const u8,
        auth: Auth,
        profile_fingerprint: ?[]const u8,
        jump_chain_in: vnc_ops.JumpChain,
        jump_agent_socket: ?[]u8,
    ) void {
        defer self.finished.store(true, .release);
        defer freeAuth(auth);
        var jump_chain = jump_chain_in;
        defer jump_chain.deinit(self.allocator);
        defer if (jump_agent_socket) |s| self.allocator.free(s);

        var threaded = std.Io.Threaded.init(self.allocator, .{});
        defer threaded.deinit();
        const io = threaded.io();

        var jump_stack: ?vnc_ops.JumpTunnelStack = null;
        defer if (jump_stack) |*stack| stack.deinit(io);

        var session = ssh.Session.init(self.allocator) catch {
            self.setError("ssh init failed");
            return;
        };
        defer session.disconnect(io);
        defer session.sftpShutdown();
        session.setStop(Connection.stopRequested, self);

        if (jump_chain.hops.len > 0) {
            var hop_ctx = JumpHopResolveCtx{
                .allocator = self.allocator,
                .home = devEnv("HOME"),
                .explicit_agent_socket = jump_agent_socket,
            };
            defer hop_ctx.deinit();
            const jump_res = vnc_ops.connectThroughChain(
                self.allocator,
                io,
                &jump_chain,
                host,
                port,
                JumpHopResolveCtx.resolve,
                &hop_ctx,
                &self.stop,
            ) catch |err| {
                self.setError(@errorName(err));
                return;
            };
            jump_stack = jump_res.stack;
            session.connectFd(io, jump_res.target_fd) catch |err| {
                self.setError(@errorName(err));
                return;
            };
        } else {
            session.connect(io, host, port) catch |err| {
                self.setError(@errorName(err));
                return;
            };
        }
        if (self.stop.load(.acquire)) return;

        if (known_hosts_path.len == 0) {
            self.setError("known_hosts path unavailable");
            return;
        }

        var fingerprint_buffer: [64]u8 = undefined;
        const fingerprint = session.hostKeyFingerprint(&fingerprint_buffer) catch {
            self.setError("host key unavailable");
            return;
        };
        const algorithm = session.hostKeyAlgorithm() catch .unknown;
        const known = known_hosts.check(io, self.allocator, known_hosts_path, host, port, fingerprint) catch |err| {
            self.setError(@errorName(err));
            return;
        };

        var prompt = false;
        var old_fingerprint: ?[]const u8 = null;
        if (known.found) {
            if (known.changed) {
                prompt = true;
                old_fingerprint = known.old_fingerprint[0..known.old_len];
            }
        } else if (profile_fingerprint) |stored_fingerprint| {
            if (std.mem.eql(u8, stored_fingerprint, fingerprint)) {
                known_hosts.save(io, self.allocator, known_hosts_path, host, port, algorithm.label(), fingerprint) catch |err| {
                    self.setError(@errorName(err));
                    return;
                };
            } else {
                prompt = true;
                old_fingerprint = stored_fingerprint;
            }
        } else {
            prompt = true;
        }

        if (prompt) {
            self.setTrustPrompt(host, port, fingerprint, algorithm.label(), old_fingerprint);
            if (!self.waitTrust(io)) {
                self.clearTrust();
                self.setError("host key not trusted");
                return;
            }
            known_hosts.save(io, self.allocator, known_hosts_path, host, port, algorithm.label(), fingerprint) catch |err| {
                self.clearTrust();
                self.setError(@errorName(err));
                return;
            };
        }
        self.clearTrust();

        switch (auth) {
            .password => |password| session.authPassword(io, user, password) catch |err| {
                self.setError(@errorName(err));
                return;
            },
            .key => |key| self.authKey(io, &session, user, key.path, key.passphrase) catch |err| {
                self.setError(@errorName(err));
                return;
            },
            .agent => |a| vnc_ops.authenticateWithAgent(self.allocator, io, &session, user, a.socket_path, a.fingerprint, &self.stop) catch |err| {
                self.setError(@errorName(err));
                return;
            },
        }

        const channel = session.openChannel(io) catch |err| {
            self.setError(@errorName(err));
            return;
        };
        defer channel.close(io);

        channel.requestPty(io, 100, 32) catch |err| {
            self.setError(@errorName(err));
            return;
        };
        channel.shell(io) catch |err| {
            self.setError(@errorName(err));
            return;
        };

        self.connected.store(true, .release);

        var vnc_client: ?vnc_ops.VncClient = null;
        defer if (vnc_client) |*vc| vc.deinit(io);

        var read_buffer: [4096]u8 = undefined;
        while (!self.stop.load(.acquire)) {
            var worked = false;

            self.processExec(io, &session);
            if (self.processSftp(io, &session)) worked = true;
            if (self.processLogs(io, &session)) worked = true;
            if (self.processOpsCmd(io, &session)) worked = true;
            if (self.processVnc(io, &session, &vnc_client)) worked = true;

            if (self.takeResize()) |size| {
                channel.resizePty(io, @intCast(size.cols), @intCast(size.rows)) catch {};
                worked = true;
            }

            var input_buffer: [4096]u8 = undefined;
            const input_count = self.takeInput(&input_buffer);
            if (input_count > 0) {
                var offset: usize = 0;
                while (offset < input_count) {
                    const written = channel.write(input_buffer[offset..input_count]);
                    if (written == 0) break;
                    offset += written;
                }
                if (offset < input_count) self.pushInput(input_buffer[offset..input_count]);
                worked = true;
            }

            var read_any = false;
            while (true) {
                switch (channel.read(&read_buffer)) {
                    .data => |count| {
                        self.pushOutput(read_buffer[0..count]);
                        read_any = true;
                    },
                    .again => break,
                    .eof => return,
                }
            }

            if (!worked and !read_any) {
                std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
            }
        }
    }
};

var transport_connections: [max_terminal_keys]?*Connection = [_]?*Connection{null} ** max_terminal_keys;
var retired_connections: [max_retired_connections]?*Connection = [_]?*Connection{null} ** max_retired_connections;
var retired_connections_len: usize = 0;

fn registerTransport(key: u64, connection: *Connection) void {
    if (key == 0 or key > transport_connections.len) return;
    transport_connections[@intCast(key - 1)] = connection;
}

fn unregisterTransport(key: u64, connection: *Connection) void {
    if (key == 0 or key > transport_connections.len) return;
    const index: usize = @intCast(key - 1);
    if (transport_connections[index] == connection) transport_connections[index] = null;
}

fn connectionForKey(key: u64) ?*Connection {
    if (key == 0 or key > transport_connections.len) return null;
    return transport_connections[@intCast(key - 1)];
}

fn reapRetiredConnections(force: bool) void {
    var kept: usize = 0;
    for (retired_connections[0..retired_connections_len]) |maybe_connection| {
        const connection = maybe_connection orelse continue;
        if (force or connection.thread == null or connection.finished.load(.acquire)) {
            if (connection.thread) |thread| thread.join();
            connection.destroy();
            continue;
        }
        retired_connections[kept] = connection;
        kept += 1;
    }
    for (retired_connections[kept..retired_connections_len]) |*slot| slot.* = null;
    retired_connections_len = kept;
}

fn enqueueRetired(connection: *Connection) void {
    reapRetiredConnections(false);
    if (connection.thread == null) {
        connection.destroy();
        return;
    }
    if (retired_connections_len == retired_connections.len) {
        const oldest = retired_connections[0].?;
        if (oldest.thread) |thread| thread.join();
        oldest.destroy();
        var index: usize = 1;
        while (index < retired_connections_len) : (index += 1) {
            retired_connections[index - 1] = retired_connections[index];
        }
        retired_connections_len -= 1;
    }
    retired_connections[retired_connections_len] = connection;
    retired_connections_len += 1;
}

fn retireSessionConnection(model: *Model, session: *Session, status: []const u8) void {
    if (model.trust_visible and model.trust_terminal_key == session.terminal_key) {
        model.trust_visible = false;
        model.trust_terminal_key = 0;
    }
    if (session.connection) |connection| {
        connection.stop.store(true, .release);
        unregisterTransport(session.terminal_key, connection);
        session.connection = null;
        enqueueRetired(connection);
    }
    if (app_handle) |app| app.feedTerminalExit(session.terminal_key);
    session.trust_shown = false;
    session.monitor_pending = false;
    session.logs_pending_key = 0;
    session.logs_loading = false;
    session.logs_following = false;
    releaseSessionVncMediaSink(session, null);
    session.vnc_connected = false;
    session.vnc_connecting = false;
    session.vnc_probing = false;
    session.vnc_starting = false;
    session.vnc_pending_key = 0;
    session.clearPendingCredential();
    if (status.len > 0) {
        session.setState(.offline, status);
    } else {
        session.state = .offline;
        session.status_len = 0;
    }
}

const TerminalTransport = struct {
    fn write(_: *anyopaque, key: u64, bytes: []const u8) bool {
        const connection = connectionForKey(key) orelse return false;
        connection.pushInput(bytes);
        return true;
    }

    fn resize(_: *anyopaque, key: u64, cols: u16, rows: u16) void {
        const connection = connectionForKey(key) orelse return;
        connection.setResize(cols, rows);
    }
};

fn reloadProfiles(model: *Model) void {
    if (!profile_arena_ready) return;
    const loaded = profile_store.loadParsed(app_io) catch null;
    model.servers = if (loaded) |value| value.parsed.value else &.{};
    if (model.servers.len == 0) {
        model.selected = "";
        refreshShell(model);
        return;
    }
    if (findServer(model, model.selected).id.len == 0) {
        model.selected = model.servers[0].id;
    }
    refreshShell(model);
}

fn credentialAccount(buffer: []u8, profile_id: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{s}", .{profile_id}) catch "";
}

fn freeAuth(auth: Auth) void {
    switch (auth) {
        .password => |secret| {
            std.crypto.secureZero(u8, secret);
            std.heap.page_allocator.free(secret);
        },
        .key => |key| {
            std.heap.page_allocator.free(key.path);
            std.crypto.secureZero(u8, key.passphrase);
            std.heap.page_allocator.free(key.passphrase);
        },
        .agent => |a| {
            if (a.socket_path) |s| std.heap.page_allocator.free(s);
            if (a.fingerprint) |fp| std.heap.page_allocator.free(fp);
        },
    }
}

fn nextCredentialKey(model: *Model) u64 {
    const key = model.next_credential_key;
    model.next_credential_key +%= 1;
    return key;
}

fn requestCredential(model: *Model, fx: *Effects, tab_index: usize, profile: *const servers.Server, pending: PendingAuth) void {
    const session = &model.tabs[tab_index].session;
    var buffer: [320]u8 = undefined;
    const account = credentialAccount(&buffer, profile.id);
    if (account.len == 0) {
        noticeSession(model, session, "Cannot build the credential key");
        return;
    }

    const length = @min(profile.id.len, session.pending_profile_buf.len);
    @memcpy(session.pending_profile_buf[0..length], profile.id[0..length]);
    session.pending_profile_len = length;
    session.pending_auth = pending;
    const key = nextCredentialKey(model);
    session.pending_credential_key = key;
    noticeSession(model, session, if (pending == .password) "Unlocking password..." else "Unlocking key passphrase...");

    fx.credentialsGet(.{
        .key = key,
        .credential_key = account,
        .on_result = Effects.credentialsMsg(.credential_result),
    });
}

fn startConnection(model: *Model, tab_index: usize, profile: *const servers.Server, kind: AuthKind, secret: []const u8) void {
    if (tab_index >= model.tabs_len) return;
    const session = &model.tabs[tab_index].session;
    if (session.connection != null) {
        noticeSession(model, session, "Already connected");
        return;
    }

    const allocator = std.heap.page_allocator;
    const auth: Auth = switch (kind) {
        .password => .{ .password = allocator.dupe(u8, secret) catch {
            noticeSession(model, session, "Cannot allocate the credential");
            return;
        } },
        .key => blk: {
            if (profile.key_path.len == 0) {
                noticeSession(model, session, "Profile has no private key path");
                return;
            }
            const home = devEnv("HOME");
            const path = servers.expandHome(allocator, profile.key_path, home) catch {
                noticeSession(model, session, "Cannot prepare the key path");
                return;
            };
            const passphrase = allocator.dupe(u8, secret) catch {
                allocator.free(path);
                noticeSession(model, session, "Cannot allocate the key passphrase");
                return;
            };
            break :blk .{ .key = .{ .path = @constCast(path), .passphrase = passphrase } };
        },
        .agent => blk: {
            const sock_copy: ?[]u8 = if (secret.len > 0) allocator.dupe(u8, secret) catch {
                noticeSession(model, session, "Cannot allocate agent socket path");
                return;
            } else null;
            break :blk .{ .agent = .{ .socket_path = sock_copy, .fingerprint = null } };
        },
    };

    var jump_chain = vnc_ops.resolveJumpChain(allocator, profile.*, model.servers) catch |err| {
        freeAuth(auth);
        const msg = switch (err) {
            error.SelfLink => "Server cannot jump through itself",
            error.Cycle => "Jump host cycle detected",
            error.ChainTooDeep => "Jump host chain exceeds 3 hops",
            error.MissingVia => "Configured jump host was not found",
            else => "Cannot resolve jump host chain",
        };
        failSession(model, session, msg);
        refreshShell(model);
        return;
    };

    const custom_sock_trim = std.mem.trim(u8, model.agent_custom_socket_buf.text(), " \t\r\n");
    const jump_agent_socket: ?[]u8 = if (custom_sock_trim.len > 0) allocator.dupe(u8, custom_sock_trim) catch null else null;

    const connection = Connection.create(allocator) catch {
        jump_chain.deinit(allocator);
        if (jump_agent_socket) |s| allocator.free(s);
        freeAuth(auth);
        noticeSession(model, session, "Cannot allocate connection");
        return;
    };
    session.connection = connection;
    registerTransport(session.terminal_key, connection);
    session.trust_shown = false;
    session.monitor_pending = false;
    session.monitor_key = 0;
    session.clearPendingCredential();
    session.setState(.connecting, if (jump_chain.hops.len > 0) "Connecting via jump host..." else "Connecting...");
    if (isActiveSession(model, session)) model.status_line = if (jump_chain.hops.len > 0) "Connecting via jump host..." else "Connecting...";
    refreshShell(model);

    const profile_fingerprint = if (profile.host_fingerprint) |value| if (value.len > 0) value else null else null;
    connection.thread = std.Thread.spawn(.{}, Connection.run, .{ connection, profile.host, profile.port, profile.user, auth, profile_fingerprint, jump_chain, jump_agent_socket }) catch {
        unregisterTransport(session.terminal_key, connection);
        session.connection = null;
        jump_chain.deinit(allocator);
        if (jump_agent_socket) |s| allocator.free(s);
        freeAuth(auth);
        connection.destroy();
        failSession(model, session, "Cannot start SSH worker");
        refreshShell(model);
        return;
    };
}

fn connectSsh(model: *Model, fx: *Effects) void {
    if (!model.has_active_tab()) {
        model.status_line = "Open a server tab first";
        return;
    }
    const tab_index = model.active_tab;
    const session = &model.tabs[tab_index].session;
    if (session.connection != null) {
        model.status_line = "Already connected";
        return;
    }
    if (session.pending_auth != .none) {
        model.status_line = "Credential request already pending";
        return;
    }

    const profile = findServer(model, model.tabs[tab_index].server_id);
    if (profile.id.len == 0) {
        model.status_line = "Select a server profile";
        return;
    }

    switch (profile.auth_method) {
        .password => requestCredential(model, fx, tab_index, profile, .password),
        .key => {
            if (profile.key_has_passphrase) {
                requestCredential(model, fx, tab_index, profile, .passphrase);
            } else {
                startConnection(model, tab_index, profile, .key, "");
            }
        },
        .agent => {
            const custom_sock = std.mem.trim(u8, model.agent_custom_socket_buf.text(), " \t\r\n");
            startConnection(model, tab_index, profile, .agent, custom_sock);
        },
    }
}

fn savePassword(model: *Model, fx: *Effects) void {
    if (model.activeSession()) |session| {
        if (session.pending_auth != .none) {
            model.status_line = "Wait for the pending credential request";
            return;
        }
    }
    const profile = findServer(model, model.selected);
    if (profile.id.len == 0) {
        model.status_line = "Select a server profile";
        return;
    }
    const secret = model.password_buffer.text();
    if (secret.len == 0) {
        model.status_line = "Enter a credential first";
        return;
    }

    var buffer: [320]u8 = undefined;
    const account = credentialAccount(&buffer, profile.id);
    fx.credentialsSet(.{
        .key = nextCredentialKey(model),
        .credential_key = account,
        .secret = secret,
        .on_result = Effects.credentialsMsg(.credential_result),
    });
    model.status_line = "Saving credential...";
}

fn forgetPassword(model: *Model, fx: *Effects) void {
    if (model.activeSession()) |session| {
        if (session.pending_auth != .none) {
            model.status_line = "Wait for the pending credential request";
            return;
        }
    }
    const profile = findServer(model, model.selected);
    if (profile.id.len == 0) {
        model.status_line = "Select a server profile";
        return;
    }

    var buffer: [320]u8 = undefined;
    const account = credentialAccount(&buffer, profile.id);
    fx.credentialsDelete(.{
        .key = nextCredentialKey(model),
        .credential_key = account,
        .on_result = Effects.credentialsMsg(.credential_result),
    });
    model.status_line = "Removing credential...";
}

fn showToast(model: *Model, message: []const u8) void {
    if (message.len == 0) return;
    const length = @min(message.len, model.toast_buf.len);
    @memcpy(model.toast_buf[0..length], message[0..length]);
    model.toast_len = length;
    model.toast_ticks = 0;
    model.toast_action_kind = .none;
    model.toast_action_label_len = 0;
}

fn showToastWithAction(model: *Model, message: []const u8, kind: ToastActionKind, label: []const u8) void {
    showToast(model, message);
    model.toast_action_kind = kind;
    copyIntoBuf(&model.toast_action_label_buf, &model.toast_action_label_len, label);
}

fn requestMonitorForSession(model: *Model, session: *Session) void {
    if (session.monitor_pending) return;
    const connection = session.connection orelse {
        noticeSession(model, session, "Connect first");
        return;
    };
    const key = connection.sendExec(monitor.probe_command) catch |err| {
        noticeSession(model, session, if (err == error.Busy) "Monitor request already pending" else "Cannot start the monitor probe");
        return;
    };
    session.monitor_key = key;
    session.monitor_pending = true;
}

fn requestMonitor(model: *Model) void {
    const session = model.activeSessionMut() orelse {
        model.status_line = "Connect first";
        return;
    };
    requestMonitorForSession(model, session);
}

fn handleMonitorResponse(model: *Model, session: *Session, response: Connection.Response) void {
    if (response.key != session.monitor_key) return;
    session.monitor_pending = false;
    if (!response.ok) {
        noticeSession(model, session, if (response.error_text.len > 0) response.error_text else "Monitor probe failed");
        return;
    }

    const result = monitor.parseProbeOutput(std.heap.page_allocator, response.data, session.monitor_cpu_sample);
    if (session.monitor_snapshot.processes.len > 0) session.monitor_snapshot.deinit(std.heap.page_allocator);
    session.monitor_snapshot = result.snapshot;
    if (result.cpu_sample) |sample| session.monitor_cpu_sample = sample;
    session.monitor_loaded = true;
    session.recordMonitorSample();
    noticeSession(model, session, "Monitor updated");
}

fn clearLocalRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.local_rows) |row| {
        if (row.size_text.len > 0) alloc.free(row.size_text);
    }
    if (model.local_rows.len > 0) alloc.free(model.local_rows);
    model.local_rows = &.{};
    if (model.local_listing) |*listing| {
        listing.deinit(alloc);
        model.local_listing = null;
    }
}

fn setLocalError(model: *Model, message: []const u8) void {
    const len = @min(message.len, model.local_error_buf.len);
    @memcpy(model.local_error_buf[0..len], message[0..len]);
    model.local_error_len = len;
}

fn ensureLocalDir(model: *Model) void {
    if (model.local_dir_len > 0) return;
    const initial = devEnv("HOME") orelse "/tmp";
    const len = @min(initial.len, model.local_dir_buf.len);
    @memcpy(model.local_dir_buf[0..len], initial[0..len]);
    model.local_dir_len = len;
}

fn reloadLocalFiles(model: *Model) void {
    ensureLocalDir(model);
    clearLocalRows(model);
    model.local_error_len = 0;
    const alloc = std.heap.page_allocator;
    const dir_path = model.local_dir_path();
    const listing = localfs.list(alloc, app_io, dir_path) catch {
        setLocalError(model, "Cannot list local directory");
        return;
    };
    model.local_listing = listing;
    var rows: std.ArrayList(LocalFileRow) = .empty;
    for (listing.entries, 0..) |entry, idx| {
        if (entry.name.len > 0 and entry.name[0] == '.') continue;
        var size_buf: [24]u8 = undefined;
        const size_str = if (entry.kind == .dir) "Folder" else sftp_ops.formatSize(entry.size, &size_buf);
        const owned_size = alloc.dupe(u8, size_str) catch continue;
        const icon: []const u8 = switch (entry.kind) {
            .dir => "folder",
            .file => "file-text",
            .symlink, .other => "chevron-right",
        };
        rows.append(alloc, .{
            .index = idx,
            .name = entry.name,
            .size_text = owned_size,
            .icon = icon,
            .is_dir = entry.kind == .dir,
            .is_file = entry.kind == .file,
        }) catch {
            alloc.free(owned_size);
        };
    }
    model.local_rows = rows.toOwnedSlice(alloc) catch &.{};
}

fn setLocalDir(model: *Model, path: []const u8) void {
    const len = @min(path.len, model.local_dir_buf.len);
    @memcpy(model.local_dir_buf[0..len], path[0..len]);
    model.local_dir_len = len;
    reloadLocalFiles(model);
}

fn dispatchSftp(
    model: *Model,
    session: *Session,
    kind: sftp_ops.OpKind,
    path: []const u8,
    path2: []const u8,
    data: []const u8,
    expected_mtime: ?u64,
) bool {
    const connection = session.connection orelse {
        session.setFilesError("Connect first to use SFTP");
        noticeSession(model, session, "Connect first");
        return false;
    };
    if (session.files_pending_key != 0) {
        noticeSession(model, session, "An SFTP operation is already running");
        return false;
    }
    const key = connection.sendSftp(kind, path, path2, data, expected_mtime) catch |err| {
        const msg = if (err == error.Busy) "SFTP worker is busy" else "Cannot start SFTP request";
        session.setFilesError(msg);
        noticeSession(model, session, msg);
        return false;
    };
    session.files_pending_key = key;
    session.files_pending_op = kind;
    session.setFilesLastPath(path);
    session.files_loading = true;
    session.files_error_len = 0;
    return true;
}

fn requestSftpList(model: *Model, session: *Session, path: []const u8) void {
    _ = dispatchSftp(model, session, .list, path, "", "", null);
}

fn decodeFileAction(code: u32) struct { pane_id: u64, entry_index: usize } {
    return .{
        .pane_id = (code >> 16) & 0xffff,
        .entry_index = code & 0xffff,
    };
}

fn setFilesDialogError(model: *Model, message: []const u8) void {
    const len = @min(message.len, model.files_dialog_error_buf.len);
    @memcpy(model.files_dialog_error_buf[0..len], message[0..len]);
    model.files_dialog_error_len = len;
}

fn setFileEditorError(model: *Model, message: []const u8) void {
    const len = @min(message.len, model.file_editor_error_buf.len);
    @memcpy(model.file_editor_error_buf[0..len], message[0..len]);
    model.file_editor_error_len = len;
}

fn openFilesDialog(model: *Model, kind: FilesDialogKind, pane_id: u64, initial_input: []const u8, target_path: []const u8) void {
    closeWorkspaceMenus(model);
    model.files_dialog_kind = kind;
    model.files_dialog_pane_id = pane_id;
    model.files_dialog_input.set(initial_input);
    const len = @min(target_path.len, model.files_dialog_target_buf.len);
    @memcpy(model.files_dialog_target_buf[0..len], target_path[0..len]);
    model.files_dialog_target_len = len;
    model.files_dialog_error_len = 0;
    refreshShell(model);
}

fn submitFilesDialog(model: *Model) void {
    const kind = model.files_dialog_kind;
    if (kind == .none) return;
    const tab_index = findTabByPaneId(model, model.files_dialog_pane_id) orelse {
        model.files_dialog_kind = .none;
        return;
    };
    const session = &model.tabs[tab_index].session;
    const input = std.mem.trim(u8, model.files_dialog_input.text(), " \t\r\n");

    switch (kind) {
        .none => {},
        .mkdir => {
            if (input.len == 0 or std.mem.indexOfAny(u8, input, "/\\") != null) {
                setFilesDialogError(model, "Enter a folder name without slashes");
                return;
            }
            var full_buf: [2048]u8 = undefined;
            const full_path = sftp_ops.joinRemotePath(session.filesPath(), input, &full_buf);
            if (dispatchSftp(model, session, .mkdir, full_path, "", "", null)) {
                model.files_dialog_kind = .none;
                refreshShell(model);
            }
        },
        .rename => {
            if (input.len == 0 or std.mem.indexOfAny(u8, input, "/\\") != null) {
                setFilesDialogError(model, "Enter a new name without slashes");
                return;
            }
            const from_path = model.files_dialog_target();
            const parent = sftp_ops.parentRemotePath(from_path);
            var to_buf: [2048]u8 = undefined;
            const to_path = sftp_ops.joinRemotePath(parent, input, &to_buf);
            if (dispatchSftp(model, session, .rename, from_path, to_path, "", null)) {
                model.files_dialog_kind = .none;
                refreshShell(model);
            }
        },
        .delete => {
            const target_path = model.files_dialog_target();
            if (dispatchSftp(model, session, .remove, target_path, "", "", null)) {
                model.files_dialog_kind = .none;
                refreshShell(model);
            }
        },
        .goto_path => {
            if (input.len == 0) {
                setFilesDialogError(model, "Enter a remote directory path");
                return;
            }
            sftpmod.validatePath(input) catch {
                setFilesDialogError(model, "Path contains invalid characters");
                return;
            };
            if (dispatchSftp(model, session, .list, input, "", "", null)) {
                model.files_dialog_kind = .none;
                refreshShell(model);
            }
        },
    }
}

fn handleSftpResponse(model: *Model, session: *Session, resp_value: sftp_ops.Response) void {
    var resp = resp_value;
    const alloc = std.heap.page_allocator;
    defer resp.deinit(alloc);

    if (resp.key != session.files_pending_key) return;
    session.files_pending_key = 0;
    session.files_loading = false;

    if (!resp.ok) {
        const err_msg = if (resp.error_text.len > 0) resp.error_text else "SFTP operation failed";
        if (resp.kind == .save and model.file_editor_open and model.file_editor_pane_id == session.terminal_key) {
            model.file_editor_saving = false;
            setFileEditorError(model, err_msg);
        } else {
            session.setFilesError(err_msg);
        }
        noticeSession(model, session, err_msg);
        showToast(model, err_msg);
        return;
    }

    switch (resp.kind) {
        .list => {
            session.clearFilesEntries();
            session.setFilesPath(resp.resolved_path);
            session.files_entries = resp.entries;
            resp.entries = &.{};
            session.files_truncated = resp.truncated;
            session.files_loaded = true;
            session.files_error_len = 0;
            session.rebuildFilesRows();
            noticeSession(model, session, "Directory loaded");
        },
        .read => {
            model.file_editor_open = true;
            model.file_editor_pane_id = session.terminal_key;
            const path_len = @min(resp.resolved_path.len, model.file_editor_path_buf.len);
            @memcpy(model.file_editor_path_buf[0..path_len], resp.resolved_path[0..path_len]);
            model.file_editor_path_len = path_len;
            model.file_editor_mtime = resp.file_mtime;
            model.file_editor_saving = false;
            model.file_editor_dirty = false;
            model.file_editor_error_len = 0;
            model.file_editor_buffer.set(resp.file_data);
            noticeSession(model, session, "File opened");
        },
        .save => {
            if (model.file_editor_open and model.file_editor_pane_id == session.terminal_key) {
                model.file_editor_mtime = resp.file_mtime;
                model.file_editor_saving = false;
                model.file_editor_dirty = false;
                model.file_editor_error_len = 0;
            }
            recordAuditEvent(model, "sftp.save", findServerIdForSession(model, session), session.filesLastPath(), "ok", "Saved remote file");
            noticeSession(model, session, "File saved");
            showToast(model, "File saved");
            requestSftpList(model, session, session.filesPath());
        },
        .mkdir => {
            noticeSession(model, session, "Folder created");
            showToast(model, "Folder created");
            requestSftpList(model, session, session.filesPath());
        },
        .rename => {
            noticeSession(model, session, "Renamed");
            showToast(model, "Renamed");
            requestSftpList(model, session, session.filesPath());
        },
        .remove => {
            recordAuditEvent(model, "sftp.delete", findServerIdForSession(model, session), session.filesLastPath(), "ok", "Deleted remote item");
            noticeSession(model, session, "Deleted");
            showToast(model, "Deleted");
            requestSftpList(model, session, session.filesPath());
        },
        .upload => {
            noticeSession(model, session, "Upload complete");
            showToast(model, "Upload complete");
            requestSftpList(model, session, session.filesPath());
        },
        .download => {
            noticeSession(model, session, "Download complete");
            showToast(model, "Download complete");
            if (model.local_files_open) reloadLocalFiles(model);
        },
    }
}

fn findServerIdForSession(model: *const Model, session: *const Session) []const u8 {
    for (0..model.tabs_len) |i| {
        if (model.tabs[i].session.terminal_key == session.terminal_key) return model.tabs[i].server_id;
    }
    return "";
}

fn clearLogsViewRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    if (model.logs_source_rows_data.len > 0) alloc.free(model.logs_source_rows_data);
    model.logs_source_rows_data = &.{};
    if (model.logs_line_rows_data.len > 0) alloc.free(model.logs_line_rows_data);
    model.logs_line_rows_data = &.{};
}

fn syncActiveLogsView(model: *Model) void {
    clearLogsViewRows(model);
    const session = model.activeSession() orelse return;
    const alloc = std.heap.page_allocator;

    if (session.logs_sources.rows.len > 0) {
        const matched = logs_ops.filterSources(alloc, session.logs_sources.rows, session.logs_group_filter, "") catch &.{};
        defer if (matched.len > 0) alloc.free(matched);
        if (matched.len > 0) {
            if (alloc.alloc(LogSourceViewRow, matched.len)) |rows| {
                const selected_path = session.logsSelectedPath();
                for (matched, 0..) |src_idx, out_idx| {
                    const src = &session.logs_sources.rows[src_idx];
                    rows[out_idx] = .{
                        .index = src_idx,
                        .path = src.path,
                        .name = src.name,
                        .group = src.group,
                        .size_text = src.sizeText(),
                        .age_text = src.ageText(),
                        .readable = src.readable,
                        .selected = selected_path.len > 0 and std.mem.eql(u8, src.path, selected_path),
                    };
                }
                model.logs_source_rows_data = rows;
            } else |_| {}
        }
    }

    if (session.logs_read_output.lines.len > 0 and !session.logs_read_output.binary) {
        const query = std.mem.trim(u8, session.logsSearchQuery(), " \t\r\n");
        const matched = logs_ops.filterLines(alloc, session.logs_read_output.lines, .{
            .level = session.logs_level_filter,
            .query = query,
            .case_sensitive = false,
        }) catch &.{};
        defer if (matched.len > 0) alloc.free(matched);
        if (matched.len > 0) {
            if (alloc.alloc(LogLineViewRow, matched.len)) |rows| {
                for (matched, 0..) |line_idx, out_idx| {
                    const line = &session.logs_read_output.lines[line_idx];
                    rows[out_idx] = .{
                        .index = out_idx,
                        .number = line.number,
                        .text = line.text,
                        .is_err = line.level == .err,
                        .is_warn = line.level == .warn,
                        .is_info = line.level == .info,
                        .is_debug = line.level == .debug or line.level == .trace,
                    };
                }
                model.logs_line_rows_data = rows;
            } else |_| {}
        }
    }
}

fn dispatchLogs(
    model: *Model,
    session: *Session,
    kind: logs_ops.OpKind,
    path: []const u8,
    query: []const u8,
    lines: u32,
    expected_size: u64,
    expected_mtime: u64,
    expected_mode: u32,
) bool {
    const connection = session.connection orelse {
        session.setLogsError("Connect first to inspect remote logs");
        noticeSession(model, session, "Connect first");
        return false;
    };
    if (session.logs_pending_key != 0) {
        noticeSession(model, session, "A log operation is already running");
        return false;
    }
    var extra_buf: [64][]const u8 = undefined;
    var extra_len: usize = 0;
    if (kind == .scan) {
        for (session.logs_custom_paths) |p| {
            if (extra_len == extra_buf.len) break;
            extra_buf[extra_len] = p;
            extra_len += 1;
        }
    }
    const key = connection.sendLogs(
        kind,
        path,
        query,
        lines,
        extra_buf[0..extra_len],
        expected_size,
        expected_mtime,
        expected_mode,
    ) catch |err| {
        const msg = if (err == error.Busy) "Logs worker is busy" else "Cannot start logs request";
        session.setLogsError(msg);
        noticeSession(model, session, msg);
        return false;
    };
    session.logs_pending_key = key;
    session.logs_pending_op = kind;
    session.logs_loading = true;
    session.logs_error_len = 0;
    return true;
}

fn requestLogsScan(model: *Model, session: *Session) void {
    _ = dispatchLogs(model, session, .scan, "", "", session.logs_line_count, 0, 0, 0);
}

fn requestLogsRead(model: *Model, session: *Session) void {
    const path = session.logsSelectedPath();
    if (path.len == 0) return;
    const count = logs_ops.normalizeLineCount(session.logs_line_count);
    _ = dispatchLogs(model, session, .read, path, "", count, 0, 0, 0);
}

fn requestLogsSearch(model: *Model, session: *Session, query: []const u8) void {
    const path = session.logsSelectedPath();
    if (path.len == 0) return;
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed.len == 0) {
        requestLogsRead(model, session);
        return;
    }
    _ = dispatchLogs(model, session, .search, path, trimmed, session.logs_line_count, 0, 0, 0);
}

fn requestLogsClear(model: *Model, session: *Session) void {
    const src = session.selectedLogSource() orelse {
        session.setLogsError("Select a scanned log source before clearing");
        showToast(model, "Select a scanned log source first");
        return;
    };
    if (!src.readable) {
        session.setLogsError("Log file is not readable");
        showToast(model, "Log file is not readable");
        return;
    }
    _ = dispatchLogs(model, session, .clear, src.path, "", session.logs_line_count, src.size, src.mtime_epoch, src.mode);
}

fn handleLogsResponse(model: *Model, session: *Session, resp_value: logs_ops.Response) void {
    var resp = resp_value;
    const alloc = std.heap.page_allocator;
    defer resp.deinit(alloc);

    if (resp.key != session.logs_pending_key) return;
    session.logs_pending_key = 0;
    session.logs_loading = false;

    if (!resp.ok) {
        const err_msg = if (resp.error_text.len > 0) resp.error_text else "Log operation failed";
        session.setLogsError(err_msg);
        noticeSession(model, session, err_msg);
        showToast(model, err_msg);
        return;
    }

    switch (resp.kind) {
        .scan => {
            clearLogsViewRows(model);
            session.logs_sources.deinit(alloc);
            session.logs_sources = resp.sources;
            resp.sources = .{};
            session.logs_loaded = true;
            session.logs_error_len = 0;
            noticeSession(model, session, "Log sources discovered");
            if (session.logs_selected_path_len == 0) {
                for (session.logs_sources.rows) |*src| {
                    if (src.readable) {
                        session.setLogsSelectedPath(src.path);
                        requestLogsRead(model, session);
                        break;
                    }
                }
            }
        },
        .read, .search => {
            clearLogsViewRows(model);
            session.logs_read_output.deinit(alloc);
            session.logs_read_output = resp.read_output;
            resp.read_output = .{};
            session.logs_error_len = 0;
            noticeSession(model, session, if (resp.kind == .search) "Log search complete" else "Log lines loaded");
        },
        .clear => {
            recordAuditEvent(model, "logs.clear", findServerIdForSession(model, session), session.logsSelectedPath(), "ok", "Truncated remote log");
            noticeSession(model, session, "Log file cleared");
            showToast(model, "Log file cleared");
            requestLogsRead(model, session);
        },
    }
}

pub fn initHistoryJournalForDir(io: std.Io, dir: []const u8) !void {
    if (history_journal) |*j| j.deinit();
    app_io = io;
    history_io_ready = true;
    const len = @min(dir.len, data_dir_storage.len);
    @memcpy(data_dir_storage[0..len], dir[0..len]);
    data_dir = data_dir_storage[0..len];
    history_journal = try logs_ops.HistoryJournal.init(std.heap.page_allocator, data_dir);
}

pub fn deinitHistoryJournal() void {
    if (history_journal) |*j| {
        j.deinit();
        history_journal = null;
    }
    history_io_ready = false;
}

fn clearHistoryViewRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.history_rows_data) |row| {
        if (row.id.len > 0) alloc.free(row.id);
        if (row.server_id.len > 0) alloc.free(row.server_id);
        if (row.server_name.len > 0) alloc.free(row.server_name);
        if (row.kind.len > 0) alloc.free(row.kind);
        if (row.command.len > 0) alloc.free(row.command);
        if (row.output_snippet.len > 0) alloc.free(row.output_snippet);
        if (row.exit_text.len > 0) alloc.free(row.exit_text);
        if (row.duration_text.len > 0) alloc.free(row.duration_text);
        if (row.time_text.len > 0) alloc.free(row.time_text);
    }
    if (model.history_rows_data.len > 0) alloc.free(model.history_rows_data);
    model.history_rows_data = &.{};
}

fn clearAuditViewRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.audit_rows_data) |row| {
        if (row.id.len > 0) alloc.free(row.id);
        if (row.action_type.len > 0) alloc.free(row.action_type);
        if (row.target.len > 0) alloc.free(row.target);
        if (row.commands.len > 0) alloc.free(row.commands);
        if (row.result.len > 0) alloc.free(row.result);
        if (row.detail.len > 0) alloc.free(row.detail);
        if (row.time_text.len > 0) alloc.free(row.time_text);
    }
    if (model.audit_rows_data.len > 0) alloc.free(model.audit_rows_data);
    model.audit_rows_data = &.{};
}

fn clearRecentActivityRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.recent_activity_rows_data) |row| {
        if (row.title.len > 0) alloc.free(row.title);
        if (row.subtitle.len > 0) alloc.free(row.subtitle);
        if (row.badge.len > 0) alloc.free(row.badge);
    }
    if (model.recent_activity_rows_data.len > 0) alloc.free(model.recent_activity_rows_data);
    model.recent_activity_rows_data = &.{};
}

pub fn deinitModelViews(model: *Model) void {
    clearLogsViewRows(model);
    clearHistoryViewRows(model);
    clearAuditViewRows(model);
    clearRecentActivityRows(model);
    clearLocalRows(model);
    deinitAutomationModelViews(model);
    deinitSecurityModelViews(model);
    deinitAiModelViews(model);
    deinitVncAndAgentViews(model);
}

// --- Slice 3.2: Scripts, Broadcast & Deployment wiring ---------------------

pub fn initAutomationStoresForDir(io: std.Io, dir: []const u8) !void {
    deinitAutomationStores();
    app_io = io;
    automation_io_ready = true;
    const alloc = std.heap.page_allocator;
    const paths = try ops_automation.DataPaths.init(alloc, dir);
    automation_paths = paths;
    script_library = ops_automation.ScriptLibrary.init(alloc, automation_paths.?.scripts_path);
    broadcast_manager = ops_automation.BroadcastManager.init(alloc);
    deployment_store = ops_automation.DeploymentStore.init(alloc, automation_paths.?.deployments_path, automation_paths.?.deploy_history_path);
}

pub fn deinitAutomationStores() void {
    const alloc = std.heap.page_allocator;
    if (broadcast_manager) |*mgr| {
        mgr.deinit();
        broadcast_manager = null;
    }
    script_library = null;
    deployment_store = null;
    if (automation_paths) |*paths| {
        paths.deinit(alloc);
        automation_paths = null;
    }
    automation_io_ready = false;
}

fn ensureBroadcastManager() *ops_automation.BroadcastManager {
    if (broadcast_manager == null) {
        broadcast_manager = ops_automation.BroadcastManager.init(std.heap.page_allocator);
    }
    return &(broadcast_manager.?);
}

fn automationNowMs() i64 {
    if (!automation_io_ready and !history_io_ready) return 0;
    return @intCast(@divTrunc(std.Io.Timestamp.now(app_io, .real).nanoseconds, std.time.ns_per_ms));
}

fn copyIntoBuf(dest: []u8, len_out: *usize, src: []const u8) void {
    const n = @min(src.len, dest.len);
    if (n > 0) @memcpy(dest[0..n], src[0..n]);
    len_out.* = n;
}

fn appendIntoBuf(dest: []u8, len_out: *usize, src: []const u8) void {
    if (src.len == 0 or len_out.* >= dest.len) return;
    const room = dest.len - len_out.*;
    const n = @min(src.len, room);
    @memcpy(dest[len_out.*..][0..n], src[0..n]);
    len_out.* += n;
}

fn singleLinePreview(text: []const u8, max_len: usize) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const nl = std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len;
    const line = trimmed[0..nl];
    return line[0..@min(line.len, max_len)];
}

fn clearScriptsViewRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.scripts_rows_data) |row| {
        if (row.id.len > 0) alloc.free(row.id);
        if (row.name.len > 0) alloc.free(row.name);
        if (row.description.len > 0) alloc.free(row.description);
        if (row.body_preview.len > 0) alloc.free(row.body_preview);
        if (row.last_run_text.len > 0) alloc.free(row.last_run_text);
    }
    if (model.scripts_rows_data.len > 0) alloc.free(model.scripts_rows_data);
    model.scripts_rows_data = &.{};
}

fn clearBroadcastViewRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.broadcast_rows_data) |row| {
        if (row.server_id.len > 0) alloc.free(row.server_id);
        if (row.server_name.len > 0) alloc.free(row.server_name);
        if (row.status_label.len > 0) alloc.free(row.status_label);
        if (row.exit_text.len > 0) alloc.free(row.exit_text);
        if (row.output_preview.len > 0) alloc.free(row.output_preview);
    }
    if (model.broadcast_rows_data.len > 0) alloc.free(model.broadcast_rows_data);
    model.broadcast_rows_data = &.{};
}

fn clearDeployProfileRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.deploy_profile_rows_data) |row| {
        if (row.id.len > 0) alloc.free(row.id);
        if (row.server_id.len > 0) alloc.free(row.server_id);
        if (row.server_name.len > 0) alloc.free(row.server_name);
        if (row.name.len > 0) alloc.free(row.name);
        if (row.app_type.len > 0) alloc.free(row.app_type);
        if (row.repo_branch.len > 0) alloc.free(row.repo_branch);
        if (row.folder.len > 0) alloc.free(row.folder);
        if (row.domain_port.len > 0) alloc.free(row.domain_port);
    }
    if (model.deploy_profile_rows_data.len > 0) alloc.free(model.deploy_profile_rows_data);
    model.deploy_profile_rows_data = &.{};
}

fn clearDeployPlanRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.deploy_plan_rows_data) |row| {
        if (row.label.len > 0) alloc.free(row.label);
        if (row.mutation_class.len > 0) alloc.free(row.mutation_class);
        if (row.command_preview.len > 0) alloc.free(row.command_preview);
        if (row.status_label.len > 0) alloc.free(row.status_label);
    }
    if (model.deploy_plan_rows_data.len > 0) alloc.free(model.deploy_plan_rows_data);
    model.deploy_plan_rows_data = &.{};
}

fn clearDeployIssueRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.deploy_issue_rows_data) |row| {
        if (row.kind_label.len > 0) alloc.free(row.kind_label);
        if (row.title.len > 0) alloc.free(row.title);
        if (row.detail.len > 0) alloc.free(row.detail);
    }
    if (model.deploy_issue_rows_data.len > 0) alloc.free(model.deploy_issue_rows_data);
    model.deploy_issue_rows_data = &.{};
}

fn clearDeployHistoryRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.deploy_history_rows_data) |row| {
        if (row.app_name.len > 0) alloc.free(row.app_name);
        if (row.action.len > 0) alloc.free(row.action);
        if (row.status.len > 0) alloc.free(row.status);
        if (row.time_text.len > 0) alloc.free(row.time_text);
    }
    if (model.deploy_history_rows_data.len > 0) alloc.free(model.deploy_history_rows_data);
    model.deploy_history_rows_data = &.{};
}

fn clearDeployPreflightAndPlan(model: *Model) void {
    const alloc = std.heap.page_allocator;
    if (model.deploy_preflight_session) |*s| {
        s.deinit(alloc);
        model.deploy_preflight_session = null;
    }
    if (model.deploy_preflight_cmds) |*c| {
        c.deinit(alloc);
        model.deploy_preflight_cmds = null;
    }
    if (model.deploy_plan_preview) |*p| {
        p.deinit(alloc);
        model.deploy_plan_preview = null;
    }
    if (model.deploy_rollback_tracker) |*rb| {
        rb.deinit(alloc);
        model.deploy_rollback_tracker = null;
    }
    model.deploy_preflight_running = false;
    model.deploy_preflight_ready = false;
    model.deploy_preflight_status_len = 0;
    model.deploy_run_active = false;
    model.deploy_run_status_len = 0;
    model.deploy_run_output_len = 0;
    model.deploy_rollback_running = false;
    model.deploy_rollback_status_len = 0;
    model.deploy_step_states = [_]deploymod.StepState{.pending} ** 6;
    clearDeployPlanRows(model);
    clearDeployIssueRows(model);
}

fn deinitAutomationModelViews(model: *Model) void {
    const alloc = std.heap.page_allocator;
    clearScriptsViewRows(model);
    model.scripts_list.deinit(alloc);
    clearBroadcastViewRows(model);
    clearDeployProfileRows(model);
    model.deploy_profiles_list.deinit(alloc);
    clearDeployPreflightAndPlan(model);
    clearDeployHistoryRows(model);
}

fn selectedScriptId(model: *const Model) []const u8 {
    return model.selected_script_id_buf[0..model.selected_script_id_len];
}

fn findSelectedScript(model: *const Model) ?*const scriptsmod.Script {
    const sel = selectedScriptId(model);
    if (sel.len > 0) {
        for (model.scripts_list.items) |*sc| {
            if (std.mem.eql(u8, sc.id, sel)) return sc;
        }
    }
    if (model.scripts_list.items.len > 0) return &model.scripts_list.items[0];
    return null;
}

fn rebuildScriptsViewRows(model: *Model) void {
    clearScriptsViewRows(model);
    const alloc = std.heap.page_allocator;
    if (model.scripts_list.items.len == 0) {
        model.selected_script_id_len = 0;
        return;
    }
    const sel = findSelectedScript(model);
    if (sel) |sc| {
        copyIntoBuf(&model.selected_script_id_buf, &model.selected_script_id_len, sc.id);
    }

    var rows: std.ArrayList(ScriptViewRow) = .empty;
    for (model.scripts_list.items, 0..) |sc, idx| {
        var last_buf: [64]u8 = undefined;
        const last_str = if (sc.run_count == 0)
            "Never run"
        else if (sc.last_run_at) |ts_ns| blk: {
            var rel_buf: [32]u8 = undefined;
            const rel = if (automation_io_ready or history_io_ready) formatTimestampRelative(app_io, ts_ns, &rel_buf) else "recently";
            break :blk std.fmt.bufPrint(&last_buf, "{d} runs · {s}", .{ sc.run_count, rel }) catch "Run recorded";
        } else std.fmt.bufPrint(&last_buf, "{d} runs", .{sc.run_count}) catch "Run recorded";

        const desc = if (sc.description.len > 0) singleLinePreview(sc.description, 96) else singleLinePreview(sc.body, 72);
        const body_prev = singleLinePreview(sc.body, 96);

        rows.append(alloc, .{
            .index = idx,
            .id = alloc.dupe(u8, sc.id) catch &.{},
            .name = alloc.dupe(u8, sc.name) catch &.{},
            .description = alloc.dupe(u8, desc) catch &.{},
            .body_preview = alloc.dupe(u8, body_prev) catch &.{},
            .last_run_text = alloc.dupe(u8, last_str) catch &.{},
            .run_count = sc.run_count,
            .selected = std.mem.eql(u8, sc.id, selectedScriptId(model)),
        }) catch {};
    }
    model.scripts_rows_data = rows.toOwnedSlice(alloc) catch &.{};
}

pub fn reloadScripts(model: *Model) void {
    const alloc = std.heap.page_allocator;
    clearScriptsViewRows(model);
    model.scripts_list.deinit(alloc);
    if (automation_io_ready) {
        if (script_library) |*lib| {
            model.scripts_list = lib.list(app_io) catch .{};
        }
    }
    rebuildScriptsViewRows(model);
}

fn resetScriptEditor(model: *Model) void {
    model.script_editor_open = false;
    model.script_editor_confirm_delete = false;
    model.script_editor_id_len = 0;
    model.script_editor_name.clear();
    model.script_editor_description.clear();
    model.script_editor_body.clear();
    model.script_editor_error_len = 0;
}

fn openNewScriptEditor(model: *Model) void {
    closeWorkspaceMenus(model);
    model.palette_open = false;
    resetScriptEditor(model);
    model.script_editor_open = true;
}

fn openEditScriptEditor(model: *Model, index: usize) void {
    if (index >= model.scripts_list.items.len) return;
    closeWorkspaceMenus(model);
    model.palette_open = false;
    resetScriptEditor(model);
    const sc = &model.scripts_list.items[index];
    copyIntoBuf(&model.script_editor_id_buf, &model.script_editor_id_len, sc.id);
    model.script_editor_name.set(sc.name);
    model.script_editor_description.set(sc.description);
    model.script_editor_body.set(sc.body);
    model.script_editor_open = true;
}

fn saveScriptFromEditor(model: *Model) void {
    if (!automation_io_ready or script_library == null) {
        copyIntoBuf(&model.script_editor_error_buf, &model.script_editor_error_len, "Script library is not initialized");
        return;
    }
    const name = std.mem.trim(u8, model.script_editor_name.text(), " \t\r\n");
    const desc = std.mem.trim(u8, model.script_editor_description.text(), " \t\r\n");
    const body = model.script_editor_body.text();
    if (name.len == 0) {
        copyIntoBuf(&model.script_editor_error_buf, &model.script_editor_error_len, "Enter a script name");
        return;
    }
    if (std.mem.trim(u8, body, " \t\r\n").len == 0) {
        copyIntoBuf(&model.script_editor_error_buf, &model.script_editor_error_len, "Enter a shell script body");
        return;
    }

    const edit_id: ?[]const u8 = if (model.script_editor_id_len > 0) model.script_editor_id_buf[0..model.script_editor_id_len] else null;
    const lib = &(script_library.?);
    var saved = lib.save(app_io, .{
        .id = edit_id,
        .name = name,
        .description = desc,
        .body = body,
    }) catch |err| {
        const msg = switch (err) {
            error.MissingName, error.InvalidName, error.NameTooLong => "Script name is invalid",
            error.EmptyBody, error.BodyTooLarge => "Script body is invalid or too large",
            error.AmbiguousPlaceholder, error.InvalidPlaceholderName, error.UnterminatedPlaceholder => "Invalid {{placeholder}} syntax in shell body",
            else => "Failed to save script",
        };
        copyIntoBuf(&model.script_editor_error_buf, &model.script_editor_error_len, msg);
        return;
    };
    defer scriptsmod.deinit(std.heap.page_allocator, &saved);

    copyIntoBuf(&model.selected_script_id_buf, &model.selected_script_id_len, saved.id);
    recordAuditEvent(model, "scripts.save", saved.id, "", "ok", saved.name);
    resetScriptEditor(model);
    reloadScripts(model);
    model.status_line = "Script saved";
    showToast(model, "Script saved");
    refreshShell(model);
}

fn deleteScriptFromEditor(model: *Model, confirm: bool) void {
    if (model.script_editor_id_len == 0) return;
    if (!confirm) {
        model.script_editor_confirm_delete = true;
        return;
    }
    if (!automation_io_ready or script_library == null) return;
    const id = model.script_editor_id_buf[0..model.script_editor_id_len];
    const lib = &(script_library.?);
    _ = lib.delete(app_io, id) catch {
        copyIntoBuf(&model.script_editor_error_buf, &model.script_editor_error_len, "Failed to delete script");
        return;
    };
    recordAuditEvent(model, "scripts.delete", id, "", "ok", "Deleted saved script");
    if (std.mem.eql(u8, selectedScriptId(model), id)) {
        model.selected_script_id_len = 0;
    }
    resetScriptEditor(model);
    reloadScripts(model);
    model.status_line = "Script deleted";
    showToast(model, "Script deleted");
    refreshShell(model);
}

fn runSelectedScriptOnPane(model: *Model, pane_id: u64) void {
    const sc = findSelectedScript(model) orelse {
        showToast(model, "Select or create a script first");
        return;
    };
    const tab_idx = findTabByPaneId(model, pane_id) orelse (if (model.has_active_tab()) model.active_tab else null) orelse {
        showToast(model, "Open and connect a server first");
        return;
    };
    const session = &model.tabs[tab_idx].session;
    const conn = session.connection orelse {
        copyIntoBuf(&model.script_run_error_buf, &model.script_run_error_len, "Connect to the server before running a script");
        showToast(model, "Connect to the server first");
        return;
    };
    if (session.state != .ready) {
        copyIntoBuf(&model.script_run_error_buf, &model.script_run_error_len, "Wait for SSH connection to finish");
        showToast(model, "Server is not connected");
        return;
    }

    const alloc = std.heap.page_allocator;
    var prepared = ops_automation.buildScriptCommand(alloc, sc.body, &.{}, null) catch |err| {
        const msg = switch (err) {
            error.MissingVariable => "Script has unresolved {{variables}}",
            error.AmbiguousPlaceholder, error.InvalidPlaceholderName, error.UnterminatedPlaceholder => "Script template syntax error",
            else => "Failed to prepare script command",
        };
        copyIntoBuf(&model.script_run_error_buf, &model.script_run_error_len, msg);
        showToast(model, msg);
        return;
    };
    defer prepared.deinit(alloc);

    const key = conn.sendOpsCmd(.script_run, sc.id, prepared.exec_command, ops_automation.max_target_output_bytes) catch |err| {
        const msg = if (err == error.Busy) "Another remote command is already running on this server" else "Cannot start script command";
        copyIntoBuf(&model.script_run_error_buf, &model.script_run_error_len, msg);
        showToast(model, msg);
        return;
    };

    const server = findServer(model, model.tabs[tab_idx].server_id);
    model.script_run_active = true;
    model.script_run_pending_key = key;
    model.script_run_pane_id = session.terminal_key;
    copyIntoBuf(&model.script_run_script_name_buf, &model.script_run_script_name_len, sc.name);
    copyIntoBuf(&model.script_run_server_name_buf, &model.script_run_server_name_len, server.name);
    var hdr_buf: [256]u8 = undefined;
    const hdr = std.fmt.bufPrint(&hdr_buf, "{s} on {s}", .{ sc.name, server.name }) catch sc.name;
    copyIntoBuf(&model.script_run_header_buf, &model.script_run_header_len, hdr);
    copyIntoBuf(&model.script_run_status_buf, &model.script_run_status_len, "Running...");
    copyIntoBuf(&model.script_run_command_buf, &model.script_run_command_len, prepared.redacted_command);
    model.script_run_exit_code = null;
    model.script_run_ok_flag = false;
    model.script_run_failed_flag = false;
    model.script_run_output_len = 0;
    model.script_run_error_len = 0;

    if (automation_io_ready) {
        if (script_library) |*lib| {
            lib.recordRun(app_io, sc.id);
            reloadScripts(model);
        }
    }
    model.status_line = "Running script...";
    refreshShell(model);
}

fn handleScriptRunResponse(model: *Model, tab_index: usize, resp: *const OpsCmdResponse) void {
    const server_id = model.tabs[tab_index].server_id;
    const cmd_text = if (model.script_run_command_len > 0)
        model.script_run_command_buf[0..model.script_run_command_len]
    else
        resp.item_id;

    if (model.script_run_active and resp.key == model.script_run_pending_key) {
        model.script_run_active = false;
        model.script_run_pending_key = 0;
        copyIntoBuf(&model.script_run_output_buf, &model.script_run_output_len, resp.output);
        if (resp.ok) {
            model.script_run_exit_code = resp.exit_code;
            model.script_run_ok_flag = resp.exit_code == 0;
            model.script_run_failed_flag = resp.exit_code != 0;
            var st_buf: [96]u8 = undefined;
            const st = std.fmt.bufPrint(&st_buf, "Exit {d}", .{resp.exit_code}) catch "Completed";
            copyIntoBuf(&model.script_run_status_buf, &model.script_run_status_len, st);
            model.script_run_error_len = 0;
        } else {
            model.script_run_exit_code = null;
            model.script_run_ok_flag = false;
            model.script_run_failed_flag = true;
            const err_msg = if (resp.error_text.len > 0) resp.error_text else "Script execution failed";
            copyIntoBuf(&model.script_run_status_buf, &model.script_run_status_len, "Failed");
            copyIntoBuf(&model.script_run_error_buf, &model.script_run_error_len, err_msg);
        }
    }

    const snippet = singleLinePreview(if (resp.output.len > 0) resp.output else resp.error_text, 160);
    recordHistoryCommand(model, .{
        .server_id = server_id,
        .kind = "script",
        .command = cmd_text,
        .exit = if (resp.ok) resp.exit_code else null,
        .output_snippet = snippet,
    });
    recordAuditEvent(
        model,
        "scripts.run",
        server_id,
        cmd_text,
        if (resp.ok and resp.exit_code == 0) "ok" else "error",
        model.script_run_script_name_buf[0..model.script_run_script_name_len],
    );
    showToast(model, if (resp.ok and resp.exit_code == 0) "Script finished (exit 0)" else "Script finished with errors");
}

fn findConnectedTabForServer(model: *const Model, server_id: []const u8) ?usize {
    for (0..model.tabs_len) |i| {
        if (std.mem.eql(u8, model.tabs[i].server_id, server_id) and
            model.tabs[i].session.state == .ready and
            model.tabs[i].session.connection != null)
        {
            return i;
        }
    }
    return null;
}

fn rebuildBroadcastView(model: *Model) void {
    clearBroadcastViewRows(model);
    const mgr = &(broadcast_manager orelse {
        model.broadcast_running = false;
        model.broadcast_summary_len = 0;
        return;
    });
    const job = mgr.getJob(model.active_broadcast_job_id) orelse {
        model.broadcast_running = false;
        model.broadcast_summary_len = 0;
        return;
    };

    const sum = job.summary();
    model.broadcast_running = !sum.all_terminal;
    copyIntoBuf(&model.broadcast_script_name_buf, &model.broadcast_script_name_len, job.script_name);
    var sum_buf: [160]u8 = undefined;
    const sum_str = std.fmt.bufPrint(
        &sum_buf,
        "{d} total · {d} ok · {d} running · {d} failed · {d} skipped · {d} canceled",
        .{ sum.total, sum.ok, sum.running + sum.checking + sum.pending, sum.failed, sum.skipped, sum.canceled },
    ) catch "Broadcast active";
    copyIntoBuf(&model.broadcast_summary_buf, &model.broadcast_summary_len, sum_str);

    const alloc = std.heap.page_allocator;
    var rows: std.ArrayList(BroadcastTargetViewRow) = .empty;
    for (job.targets, 0..) |*t, idx| {
        var exit_buf: [24]u8 = undefined;
        const exit_str = if (t.exit_code) |code|
            (std.fmt.bufPrint(&exit_buf, "exit {d}", .{code}) catch "")
        else
            "";
        const preview_src = if (t.stdout.items.len > 0)
            t.stdout.items
        else if (t.stderr.items.len > 0)
            t.stderr.items
        else
            t.error_text;
        const preview = singleLinePreview(preview_src, 140);

        rows.append(alloc, .{
            .index = idx,
            .server_id = alloc.dupe(u8, t.server_id) catch &.{},
            .server_name = alloc.dupe(u8, t.server_name) catch &.{},
            .status_label = alloc.dupe(u8, t.status.label()) catch &.{},
            .exit_text = alloc.dupe(u8, exit_str) catch &.{},
            .output_preview = alloc.dupe(u8, preview) catch &.{},
            .is_running = t.status == .running or t.status == .checking or t.status == .pending,
            .is_ok = t.status == .ok,
            .is_failed = t.status == .failed,
            .is_canceled = t.status == .canceled or t.status == .skipped,
            .has_output = preview.len > 0,
        }) catch {};
    }
    model.broadcast_rows_data = rows.toOwnedSlice(alloc) catch &.{};
}

fn pumpBroadcastJob(model: *Model) void {
    if (model.active_broadcast_job_id == 0) return;
    const mgr = &(broadcast_manager orelse return);
    const job = mgr.getJob(model.active_broadcast_job_id) orelse return;
    if (job.canceled) return;

    const alloc = std.heap.page_allocator;
    const now_ms = automationNowMs();
    var dispatched_any = false;

    for (job.targets) |*target| {
        if (target.status != .pending) continue;
        if (job.inFlightCount() >= job.max_concurrent) break;
        const tab_idx = findConnectedTabForServer(model, target.server_id) orelse {
            _ = job.skipTarget(alloc, target.server_id, "server offline", now_ms) catch {};
            dispatched_any = true;
            continue;
        };
        const conn = model.tabs[tab_idx].session.connection orelse {
            _ = job.skipTarget(alloc, target.server_id, "server offline", now_ms) catch {};
            dispatched_any = true;
            continue;
        };
        if (conn.isOpsCmdBusy()) continue;

        var item_buf: [128]u8 = undefined;
        const item_id = std.fmt.bufPrint(&item_buf, "{d}:{s}", .{ job.id, target.server_id }) catch continue;
        _ = conn.sendOpsCmd(.broadcast_run, item_id, job.exec_command, ops_automation.max_target_output_bytes) catch continue;
        _ = job.markRunning(target.server_id, now_ms);
        dispatched_any = true;
    }

    if (dispatched_any) {
        mgr.syncCoreRun(job.id);
        rebuildBroadcastView(model);
    }
}

fn startBroadcastForSelectedScript(model: *Model) void {
    const sc = findSelectedScript(model) orelse {
        showToast(model, "Select or create a script first");
        return;
    };
    const alloc = std.heap.page_allocator;
    var specs: std.ArrayList(ops_automation.BroadcastTargetSpec) = .empty;
    defer specs.deinit(alloc);

    if (model.servers.len > 0) {
        for (model.servers) |srv| {
            specs.append(alloc, .{ .server_id = srv.id, .server_name = srv.name }) catch {};
        }
    } else {
        for (0..model.tabs_len) |i| {
            const sid = model.tabs[i].server_id;
            const srv = findServer(model, sid);
            specs.append(alloc, .{ .server_id = sid, .server_name = srv.name }) catch {};
        }
    }

    if (specs.items.len == 0) {
        showToast(model, "Add a server first to broadcast");
        return;
    }

    const mgr = ensureBroadcastManager();
    var fallback_io = std.Io.Threaded.init(alloc, .{});
    defer fallback_io.deinit();
    const io = if (automation_io_ready or history_io_ready) app_io else fallback_io.io();

    const job_id = mgr.planDirect(io, sc.id, sc.name, sc.body, &.{}, specs.items, null) catch |err| {
        const msg = switch (err) {
            error.NoServers => "No target servers available",
            error.TooManyActiveRuns => "Too many active broadcasts running",
            error.MissingVariable => "Script has unresolved {{variables}}",
            else => "Failed to start broadcast",
        };
        showToast(model, msg);
        return;
    };

    model.active_broadcast_job_id = job_id;
    if (automation_io_ready) {
        if (script_library) |*lib| {
            lib.recordRun(app_io, sc.id);
            reloadScripts(model);
        }
    }
    recordAuditEvent(model, "broadcast.start", "fleet", sc.name, "ok", "Started multi-server broadcast");
    pumpBroadcastJob(model);
    rebuildBroadcastView(model);
    model.status_line = "Broadcast started";
    showToast(model, "Broadcast started across fleet");
    refreshShell(model);
}

fn cancelActiveBroadcast(model: *Model) void {
    if (model.active_broadcast_job_id == 0) return;
    const mgr = &(broadcast_manager orelse return);
    const alloc = std.heap.page_allocator;
    var fallback_io = std.Io.Threaded.init(alloc, .{});
    defer fallback_io.deinit();
    const io = if (automation_io_ready or history_io_ready) app_io else fallback_io.io();

    const canceled_count = mgr.cancelJob(io, model.active_broadcast_job_id) catch 0;
    recordAuditEvent(model, "broadcast.cancel", "fleet", model.broadcast_script_name(), "ok", "Broadcast canceled");
    rebuildBroadcastView(model);
    var msg_buf: [64]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "Broadcast canceled ({d} targets)", .{canceled_count}) catch "Broadcast canceled";
    model.status_line = "Broadcast canceled";
    showToast(model, msg);
    refreshShell(model);
}

fn handleBroadcastRunResponse(model: *Model, tab_index: usize, resp: *const OpsCmdResponse) void {
    const mgr = &(broadcast_manager orelse return);
    const sep = std.mem.indexOfScalar(u8, resp.item_id, ':') orelse return;
    const job_id = std.fmt.parseInt(u32, resp.item_id[0..sep], 10) catch return;
    const server_id = resp.item_id[sep + 1 ..];
    const job = mgr.getJob(job_id) orelse return;

    const alloc = std.heap.page_allocator;
    const now_ms = automationNowMs();
    if (resp.output.len > 0) {
        job.appendStdout(alloc, server_id, resp.output) catch {};
    }
    if (resp.ok) {
        _ = job.completeTarget(alloc, server_id, resp.exit_code, "", now_ms) catch {};
    } else {
        const err_msg = if (resp.error_text.len > 0) resp.error_text else "Broadcast target failed";
        _ = job.failTarget(alloc, server_id, null, err_msg, now_ms) catch {};
    }
    mgr.syncCoreRun(job_id);

    const snippet = singleLinePreview(if (resp.output.len > 0) resp.output else resp.error_text, 160);
    recordHistoryCommand(model, .{
        .server_id = if (server_id.len > 0) server_id else model.tabs[tab_index].server_id,
        .kind = "broadcast",
        .command = job.redacted_command,
        .exit = if (resp.ok) resp.exit_code else null,
        .output_snippet = snippet,
    });
    recordAuditEvent(
        model,
        "broadcast.target",
        server_id,
        job.redacted_command,
        if (resp.ok and resp.exit_code == 0) "ok" else "error",
        job.script_name,
    );

    pumpBroadcastJob(model);
    rebuildBroadcastView(model);
}

// --- Deployment (07) wiring ------------------------------------------------

fn selectedDeployId(model: *const Model) []const u8 {
    return model.selected_deploy_id_buf[0..model.selected_deploy_id_len];
}

fn findSelectedDeployProfile(model: *const Model) ?*const deploymod.App {
    const sel = selectedDeployId(model);
    if (sel.len > 0) {
        for (model.deploy_profiles_list.items) |*app| {
            if (std.mem.eql(u8, app.id, sel)) return app;
        }
    }
    if (model.deploy_profiles_list.items.len > 0) return &model.deploy_profiles_list.items[0];
    return null;
}

fn appTypeDisplayLabel(app: *const deploymod.App) []const u8 {
    return switch (app.runtime.type) {
        .static, .react => "static",
        .next => "next",
        .node => if (app.runtime.start_command.len > 0) "custom" else "node",
    };
}

fn stepStateLabel(state: deploymod.StepState) []const u8 {
    return switch (state) {
        .pending => "Pending",
        .running => "Running",
        .cancel_requested => "Canceling",
        .canceled => "Canceled",
        .success => "Done",
        .failed => "Failed",
        .skipped => "Skipped",
    };
}

fn rebuildDeployPlanRowsFromPreview(model: *Model) void {
    clearDeployPlanRows(model);
    clearDeployIssueRows(model);
    const preview = &(model.deploy_plan_preview orelse return);
    const alloc = std.heap.page_allocator;

    var steps: std.ArrayList(DeployPlanStepViewRow) = .empty;
    for (preview.steps, 0..) |step, idx| {
        const state = if (idx < model.deploy_step_states.len)
            (if (step.skipped and model.deploy_step_states[idx] == .pending) .skipped else model.deploy_step_states[idx])
        else if (step.skipped)
            deploymod.StepState.skipped
        else
            deploymod.StepState.pending;
        const cmd_preview = if (step.skipped)
            (if (step.skip_reason.len > 0) step.skip_reason else "Skipped")
        else
            singleLinePreview(step.command, 140);

        steps.append(alloc, .{
            .index = idx,
            .label = alloc.dupe(u8, step.label) catch &.{},
            .mutation_class = alloc.dupe(u8, @tagName(step.class)) catch &.{},
            .command_preview = alloc.dupe(u8, cmd_preview) catch &.{},
            .status_label = alloc.dupe(u8, stepStateLabel(state)) catch &.{},
            .is_running = state == .running,
            .is_ok = state == .success,
            .is_failed = state == .failed,
            .is_skipped = state == .skipped or state == .canceled,
        }) catch {};
    }
    model.deploy_plan_rows_data = steps.toOwnedSlice(alloc) catch &.{};

    var issues: std.ArrayList(DeployIssueViewRow) = .empty;
    for (preview.blockers) |b| {
        issues.append(alloc, .{
            .index = issues.items.len,
            .kind_label = alloc.dupe(u8, "Blocker") catch &.{},
            .title = alloc.dupe(u8, b.id) catch &.{},
            .detail = alloc.dupe(u8, b.message) catch &.{},
            .is_blocker = true,
        }) catch {};
    }
    for (preview.warnings) |w| {
        issues.append(alloc, .{
            .index = issues.items.len,
            .kind_label = alloc.dupe(u8, "Warning") catch &.{},
            .title = alloc.dupe(u8, w.id) catch &.{},
            .detail = alloc.dupe(u8, w.message) catch &.{},
            .is_warning = true,
        }) catch {};
    }
    for (preview.approvals) |a| {
        issues.append(alloc, .{
            .index = issues.items.len,
            .kind_label = alloc.dupe(u8, "Approval") catch &.{},
            .title = alloc.dupe(u8, a.label) catch &.{},
            .detail = alloc.dupe(u8, a.detail) catch &.{},
            .is_approval = true,
        }) catch {};
    }
    model.deploy_issue_rows_data = issues.toOwnedSlice(alloc) catch &.{};
}

fn reloadDeployHistory(model: *Model, app_id: ?[]const u8) void {
    clearDeployHistoryRows(model);
    if (!automation_io_ready) return;
    const store = &(deployment_store orelse return);
    const alloc = std.heap.page_allocator;
    var hist = store.listHistory(app_io, app_id) catch return;
    defer hist.deinit(alloc);

    var rows: std.ArrayList(DeployHistoryViewRow) = .empty;
    var i: usize = hist.items.len;
    while (i > 0) {
        i -= 1;
        const rec = &hist.items[i];
        var time_buf: [32]u8 = undefined;
        const ts_ns: i64 = rec.started_at_ms *| std.time.ns_per_ms;
        const time_str = formatTimestampRelative(app_io, ts_ns, &time_buf);
        var app_label: []const u8 = rec.app_id;
        for (model.deploy_profiles_list.items) |*a| {
            if (std.mem.eql(u8, a.id, rec.app_id)) {
                app_label = a.name;
                break;
            }
        }
        rows.append(alloc, .{
            .index = rows.items.len,
            .app_name = alloc.dupe(u8, app_label) catch &.{},
            .action = alloc.dupe(u8, rec.action) catch &.{},
            .status = alloc.dupe(u8, rec.status.jsonName()) catch &.{},
            .time_text = alloc.dupe(u8, time_str) catch &.{},
            .is_ok = rec.status == .done,
            .is_failed = rec.status == .failed or rec.status == .interrupted,
        }) catch {};
        if (rows.items.len >= 10) break;
    }
    model.deploy_history_rows_data = rows.toOwnedSlice(alloc) catch &.{};
}

fn syncSelectedDeployPreview(model: *Model) void {
    const alloc = std.heap.page_allocator;
    const app = findSelectedDeployProfile(model) orelse {
        model.selected_deploy_id_len = 0;
        model.selected_deploy_meta_len = 0;
        clearDeployPreflightAndPlan(model);
        clearDeployHistoryRows(model);
        return;
    };

    copyIntoBuf(&model.selected_deploy_id_buf, &model.selected_deploy_id_len, app.id);
    var meta_buf: [256]u8 = undefined;
    const srv_name = resolveServerLabel(model, app.server_id);
    const domain = if (app.domains.len > 0) app.domains[0] else "no domain";
    const meta = std.fmt.bufPrint(
        &meta_buf,
        "{s} · {s} · {s} ({s}) · {s}:{d}",
        .{ srv_name, appTypeDisplayLabel(app), app.folder, app.repo.branch, domain, app.app_port },
    ) catch app.folder;
    copyIntoBuf(&model.selected_deploy_meta_buf, &model.selected_deploy_meta_len, meta);

    // If the currently cached plan preview belongs to a different app, rebuild offline preview.
    const same_app = if (model.deploy_plan_preview) |*p| std.mem.eql(u8, p.app_id, app.id) else false;
    if (!same_app) {
        clearDeployPreflightAndPlan(model);
        if (ops_automation.previewFromProfile(alloc, app)) |preview| {
            model.deploy_plan_preview = preview;
            for (model.deploy_plan_preview.?.steps, 0..) |step, idx| {
                if (idx < model.deploy_step_states.len) {
                    model.deploy_step_states[idx] = if (step.skipped) .skipped else .pending;
                }
            }
            rebuildDeployPlanRowsFromPreview(model);
        } else |_| {}
    }
    reloadDeployHistory(model, app.id);
}

pub fn reloadDeployProfiles(model: *Model) void {
    const alloc = std.heap.page_allocator;
    clearDeployProfileRows(model);
    model.deploy_profiles_list.deinit(alloc);

    const server_filter: ?[]const u8 = if (model.has_active_tab() and model.route == .deploy and model.selected.len > 0)
        model.selected
    else
        null;

    if (automation_io_ready) {
        if (deployment_store) |*store| {
            model.deploy_profiles_list = store.listProfiles(app_io, server_filter) catch .{};
        }
    }

    var rows: std.ArrayList(DeployProfileViewRow) = .empty;
    const sel = findSelectedDeployProfile(model);
    if (sel) |app| {
        copyIntoBuf(&model.selected_deploy_id_buf, &model.selected_deploy_id_len, app.id);
    } else {
        model.selected_deploy_id_len = 0;
    }

    for (model.deploy_profiles_list.items, 0..) |*app, idx| {
        var repo_buf: [160]u8 = undefined;
        const repo_branch = std.fmt.bufPrint(&repo_buf, "{s} ({s})", .{ singleLinePreview(app.repo.url, 48), app.repo.branch }) catch app.repo.branch;
        var dom_buf: [160]u8 = undefined;
        const dom_port = if (app.domains.len > 0)
            (std.fmt.bufPrint(&dom_buf, "{s} · :{d}", .{ app.domains[0], app.app_port }) catch app.domains[0])
        else
            (std.fmt.bufPrint(&dom_buf, "port :{d}", .{app.app_port}) catch "");

        rows.append(alloc, .{
            .index = idx,
            .id = alloc.dupe(u8, app.id) catch &.{},
            .server_id = alloc.dupe(u8, app.server_id) catch &.{},
            .server_name = alloc.dupe(u8, resolveServerLabel(model, app.server_id)) catch &.{},
            .name = alloc.dupe(u8, app.name) catch &.{},
            .app_type = alloc.dupe(u8, appTypeDisplayLabel(app)) catch &.{},
            .repo_branch = alloc.dupe(u8, repo_branch) catch &.{},
            .folder = alloc.dupe(u8, app.folder) catch &.{},
            .domain_port = alloc.dupe(u8, dom_port) catch &.{},
            .selected = std.mem.eql(u8, app.id, selectedDeployId(model)),
        }) catch {};
    }
    model.deploy_profile_rows_data = rows.toOwnedSlice(alloc) catch &.{};
    syncSelectedDeployPreview(model);
}

fn resetDeployEditor(model: *Model) void {
    model.deploy_editor_open = false;
    model.deploy_editor_confirm_delete = false;
    model.deploy_editor_id_len = 0;
    model.deploy_editor_server_id_len = 0;
    model.deploy_editor_type = 0;
    model.deploy_editor_name.clear();
    model.deploy_editor_repo.clear();
    model.deploy_editor_branch.clear();
    model.deploy_editor_folder.clear();
    model.deploy_editor_domain.clear();
    model.deploy_editor_port.clear();
    model.deploy_editor_build.clear();
    model.deploy_editor_start.clear();
    model.deploy_editor_error_len = 0;
}

fn openNewDeployEditor(model: *Model) void {
    closeWorkspaceMenus(model);
    model.palette_open = false;
    resetDeployEditor(model);
    const sid = if (model.selected.len > 0) model.selected else if (model.servers.len > 0) model.servers[0].id else "local";
    copyIntoBuf(&model.deploy_editor_server_id_buf, &model.deploy_editor_server_id_len, sid);
    model.deploy_editor_type = 0;
    model.deploy_editor_branch.set("main");
    model.deploy_editor_port.set("3000");
    model.deploy_editor_start.set("index.js");
    model.deploy_editor_open = true;
}

fn openEditDeployEditor(model: *Model) void {
    const app = findSelectedDeployProfile(model) orelse {
        showToast(model, "Select a deployment profile first");
        return;
    };
    closeWorkspaceMenus(model);
    model.palette_open = false;
    resetDeployEditor(model);
    copyIntoBuf(&model.deploy_editor_id_buf, &model.deploy_editor_id_len, app.id);
    copyIntoBuf(&model.deploy_editor_server_id_buf, &model.deploy_editor_server_id_len, app.server_id);
    model.deploy_editor_name.set(app.name);
    model.deploy_editor_repo.set(app.repo.url);
    model.deploy_editor_branch.set(app.repo.branch);
    model.deploy_editor_folder.set(app.folder);
    if (app.domains.len > 0) model.deploy_editor_domain.set(app.domains[0]);
    var port_buf: [16]u8 = undefined;
    model.deploy_editor_port.set(std.fmt.bufPrint(&port_buf, "{d}", .{app.app_port}) catch "3000");
    model.deploy_editor_build.set(app.runtime.build);
    if (app.runtime.type == .static or app.runtime.type == .react) {
        model.deploy_editor_type = 1;
        model.deploy_editor_start.set(app.runtime.build_folder);
    } else if (app.runtime.start_command.len > 0) {
        model.deploy_editor_type = 2;
        model.deploy_editor_start.set(app.runtime.start_command);
    } else {
        model.deploy_editor_type = 0;
        model.deploy_editor_start.set(app.runtime.entry);
    }
    model.deploy_editor_open = true;
}

fn saveDeployFromEditor(model: *Model) void {
    if (!automation_io_ready or deployment_store == null) {
        copyIntoBuf(&model.deploy_editor_error_buf, &model.deploy_editor_error_len, "Deployment store is not initialized");
        return;
    }
    const name = std.mem.trim(u8, model.deploy_editor_name.text(), " \t\r\n");
    const repo_url = std.mem.trim(u8, model.deploy_editor_repo.text(), " \t\r\n");
    const branch_raw = std.mem.trim(u8, model.deploy_editor_branch.text(), " \t\r\n");
    const branch = if (branch_raw.len > 0) branch_raw else "main";
    const folder = std.mem.trim(u8, model.deploy_editor_folder.text(), " \t\r\n");
    const domain = std.mem.trim(u8, model.deploy_editor_domain.text(), " \t\r\n");
    const port_raw = std.mem.trim(u8, model.deploy_editor_port.text(), " \t\r\n");
    const build_cmd = std.mem.trim(u8, model.deploy_editor_build.text(), " \t\r\n");
    const start_raw = std.mem.trim(u8, model.deploy_editor_start.text(), " \t\r\n");

    const port = if (port_raw.len == 0) @as(u16, 3000) else (std.fmt.parseInt(u16, port_raw, 10) catch {
        copyIntoBuf(&model.deploy_editor_error_buf, &model.deploy_editor_error_len, "Enter a valid port number");
        return;
    });

    const transport: []const u8 = if (std.mem.startsWith(u8, repo_url, "git@") or std.mem.startsWith(u8, repo_url, "ssh://"))
        "ssh"
    else
        "https";

    const server_id = if (model.deploy_editor_server_id_len > 0)
        model.deploy_editor_server_id_buf[0..model.deploy_editor_server_id_len]
    else if (model.selected.len > 0)
        model.selected
    else if (model.servers.len > 0)
        model.servers[0].id
    else
        "local";

    const edit_id: ?[]const u8 = if (model.deploy_editor_id_len > 0) model.deploy_editor_id_buf[0..model.deploy_editor_id_len] else null;
    var domain_arr = [_][]const u8{domain};
    const domains: []const []const u8 = if (domain.len > 0) domain_arr[0..1] else &.{};

    const runtime_input: deploymod.RuntimeInput = switch (model.deploy_editor_type) {
        1 => .{
            .node_version = "22",
            .type = "static",
            .package_manager = "auto",
            .build = build_cmd,
            .build_folder = if (start_raw.len > 0) start_raw else "dist",
        },
        2 => .{
            .node_version = "22",
            .type = "node",
            .package_manager = "auto",
            .build = build_cmd,
            .start_command = if (start_raw.len > 0) start_raw else "npm start",
        },
        else => .{
            .node_version = "22",
            .type = "node",
            .package_manager = "auto",
            .build = build_cmd,
            .entry = if (start_raw.len > 0) start_raw else "index.js",
        },
    };

    const store = &(deployment_store.?);
    var saved = store.saveProfile(app_io, .{
        .id = edit_id,
        .server_id = server_id,
        .name = name,
        .folder = folder,
        .repo = .{
            .url = repo_url,
            .transport = transport,
            .branch = branch,
        },
        .runtime = runtime_input,
        .domains = domains,
        .app_port = port,
    }) catch |err| {
        const msg = switch (err) {
            error.MissingName, error.InvalidName => "Enter a valid app name",
            error.MissingFolder, error.InvalidFolder => "Remote folder must be an absolute path without trailing slash (e.g. /srv/app)",
            error.InvalidRepo, error.InvalidTransport, error.UnsupportedTransport => "Enter a valid https:// or ssh/git@ repository URL",
            error.InvalidBranch => "Enter a valid Git branch",
            error.InvalidDomain => "Enter a valid domain name (e.g. app.example.com)",
            error.InvalidPort => "Enter a valid app port (1-65535)",
            error.MissingEntry, error.InvalidEntry => "Enter a relative entry path (e.g. index.js)",
            error.MissingBuildFolder, error.InvalidBuildFolder => "Enter a relative build folder (e.g. dist)",
            else => "Failed to save deployment profile",
        };
        copyIntoBuf(&model.deploy_editor_error_buf, &model.deploy_editor_error_len, msg);
        return;
    };
    defer deploymod.deinit(std.heap.page_allocator, &saved);

    copyIntoBuf(&model.selected_deploy_id_buf, &model.selected_deploy_id_len, saved.id);
    clearDeployPreflightAndPlan(model);
    recordAuditEvent(model, "deploy.save_app", server_id, "", "ok", saved.name);
    resetDeployEditor(model);
    reloadDeployProfiles(model);
    model.status_line = "Deployment profile saved";
    showToast(model, "Deployment profile saved");
    refreshShell(model);
}

fn deleteDeployFromEditor(model: *Model, confirm: bool) void {
    if (model.deploy_editor_id_len == 0) return;
    if (!confirm) {
        model.deploy_editor_confirm_delete = true;
        return;
    }
    if (!automation_io_ready or deployment_store == null) return;
    const id = model.deploy_editor_id_buf[0..model.deploy_editor_id_len];
    const store = &(deployment_store.?);
    _ = store.deleteProfile(app_io, id) catch {
        copyIntoBuf(&model.deploy_editor_error_buf, &model.deploy_editor_error_len, "Failed to delete deployment profile");
        return;
    };
    recordAuditEvent(model, "deploy.delete_app", id, "", "ok", "Deleted deployment profile");
    if (std.mem.eql(u8, selectedDeployId(model), id)) {
        model.selected_deploy_id_len = 0;
    }
    clearDeployPreflightAndPlan(model);
    resetDeployEditor(model);
    reloadDeployProfiles(model);
    model.status_line = "Deployment profile deleted";
    showToast(model, "Deployment profile deleted");
    refreshShell(model);
}

fn resolveDeployConnectionTab(model: *const Model, app: *const deploymod.App) ?usize {
    if (findConnectedTabForServer(model, app.server_id)) |idx| return idx;
    if (model.has_active_tab()) {
        const s = &model.tabs[model.active_tab].session;
        if (s.state == .ready and s.connection != null) return model.active_tab;
    }
    return null;
}

fn dispatchPreflightProbe(model: *Model, probe_idx: usize) void {
    const cmds = &(model.deploy_preflight_cmds orelse return);
    if (probe_idx >= preflightmod.probe_count) return;
    const tab_idx = findTabByPaneId(model, model.deploy_preflight_pane_id) orelse {
        model.deploy_preflight_running = false;
        copyIntoBuf(&model.deploy_preflight_status_buf, &model.deploy_preflight_status_len, "Connection closed during preflight");
        return;
    };
    const conn = model.tabs[tab_idx].session.connection orelse {
        model.deploy_preflight_running = false;
        copyIntoBuf(&model.deploy_preflight_status_buf, &model.deploy_preflight_status_len, "Connection closed during preflight");
        return;
    };

    var id_buf: [16]u8 = undefined;
    const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{probe_idx}) catch "0";
    _ = conn.sendOpsCmd(.deploy_preflight, id_str, cmds.commands[probe_idx], preflightmod.max_probe_output) catch {
        model.deploy_preflight_running = false;
        copyIntoBuf(&model.deploy_preflight_status_buf, &model.deploy_preflight_status_len, "Failed to dispatch preflight probe");
        return;
    };
    model.deploy_preflight_probe_index = probe_idx;
    var st_buf: [96]u8 = undefined;
    const st = std.fmt.bufPrint(&st_buf, "Running preflight probe {d}/{d}...", .{ probe_idx + 1, preflightmod.probe_count }) catch "Running preflight...";
    copyIntoBuf(&model.deploy_preflight_status_buf, &model.deploy_preflight_status_len, st);
}

fn startDeployPreflight(model: *Model) void {
    const app = findSelectedDeployProfile(model) orelse {
        showToast(model, "Select or create a deployment profile first");
        return;
    };
    const tab_idx = resolveDeployConnectionTab(model, app) orelse {
        copyIntoBuf(&model.deploy_preflight_status_buf, &model.deploy_preflight_status_len, "Connect to the server before running preflight");
        showToast(model, "Connect to the server first");
        return;
    };

    const alloc = std.heap.page_allocator;
    var fallback_io = std.Io.Threaded.init(alloc, .{});
    defer fallback_io.deinit();
    const io = if (automation_io_ready or history_io_ready) app_io else fallback_io.io();

    const cmds = ops_automation.generatePreflightCommands(alloc, app) catch {
        showToast(model, "Failed to generate preflight probes");
        return;
    };
    const session = ops_automation.PreflightSession.init(alloc, io, preflight_next_id, app) catch {
        var c = cmds;
        c.deinit(alloc);
        showToast(model, "Failed to start preflight session");
        return;
    };
    preflight_next_id +%= 1;

    if (model.deploy_preflight_session) |*old| old.deinit(alloc);
    if (model.deploy_preflight_cmds) |*old| old.deinit(alloc);
    model.deploy_preflight_session = session;
    model.deploy_preflight_cmds = cmds;
    model.deploy_preflight_running = true;
    model.deploy_preflight_ready = false;
    model.deploy_preflight_pane_id = model.tabs[tab_idx].session.terminal_key;

    dispatchPreflightProbe(model, 0);
    model.status_line = "Running preflight check...";
    refreshShell(model);
}

fn handleDeployPreflightResponse(model: *Model, tab_index: usize, resp: *const OpsCmdResponse) void {
    const session = &(model.deploy_preflight_session orelse return);
    const probe_idx = std.fmt.parseInt(usize, resp.item_id, 10) catch model.deploy_preflight_probe_index;
    if (probe_idx >= preflightmod.probe_count) return;
    const alloc = std.heap.page_allocator;
    const probe_id: preflightmod.ProbeId = @enumFromInt(probe_idx);

    session.recordProbeOutput(alloc, probe_id, if (resp.ok) resp.exit_code else -1, resp.output) catch {};

    if (probe_idx + 1 < preflightmod.probe_count) {
        dispatchPreflightProbe(model, probe_idx + 1);
        return;
    }

    model.deploy_preflight_running = false;
    const sum = session.finalize(alloc) catch {
        copyIntoBuf(&model.deploy_preflight_status_buf, &model.deploy_preflight_status_len, "Preflight derivation failed");
        return;
    };
    model.deploy_preflight_ready = sum.ready_to_deploy;

    var st_buf: [160]u8 = undefined;
    const st = std.fmt.bufPrint(
        &st_buf,
        "{s} ({s}) · {d} blockers · {d} warnings · {d} approvals",
        .{ if (sum.ready_to_deploy) "Ready" else "Blocked", sum.action, sum.blocker_count, sum.warning_count, sum.approval_count },
    ) catch "Preflight complete";
    copyIntoBuf(&model.deploy_preflight_status_buf, &model.deploy_preflight_status_len, st);

    if (ops_automation.previewFromPreflight(alloc, session)) |preview| {
        if (model.deploy_plan_preview) |*old| old.deinit(alloc);
        model.deploy_plan_preview = preview;
        for (model.deploy_plan_preview.?.steps, 0..) |step, idx| {
            if (idx < model.deploy_step_states.len) {
                model.deploy_step_states[idx] = if (step.skipped) .skipped else .pending;
            }
        }
        rebuildDeployPlanRowsFromPreview(model);
    } else |_| {}

    recordAuditEvent(
        model,
        "deploy.preflight",
        model.tabs[tab_index].server_id,
        session.record.app.name,
        if (sum.ready_to_deploy) "ok" else "blocked",
        model.deploy_preflight_status_text(),
    );
    showToast(model, if (sum.ready_to_deploy) "Preflight passed — ready to deploy" else "Preflight found blockers");
}

fn recordCompletedDeployRun(model: *Model, app: *const deploymod.App, status: deploymod.RunStatus) void {
    if (!automation_io_ready) return;
    const store = &(deployment_store orelse return);
    const alloc = std.heap.page_allocator;
    const cloned_app = deploymod.clone(alloc, app.*) catch return;

    var run = deploymod.Run{
        .id = deploy_run_next_id,
        .server_id = alloc.dupe(u8, app.server_id) catch {
            var a = cloned_app;
            deploymod.deinit(alloc, &a);
            return;
        },
        .app_id = alloc.dupe(u8, app.id) catch &.{},
        .app_name = alloc.dupe(u8, app.name) catch &.{},
        .app = cloned_app,
        .status = status,
        .action = alloc.dupe(u8, if (model.deploy_plan_preview) |*p| p.action else "deploy") catch &.{},
        .commit = alloc.dupe(u8, "") catch &.{},
        .node_release = alloc.dupe(u8, "") catch &.{},
        .node_interpreter = alloc.dupe(u8, "") catch &.{},
        .started_at_ms = model.deploy_run_started_ms,
        .finished_at_ms = automationNowMs(),
    };
    deploy_run_next_id +%= 1;
    defer run.deinit(alloc);

    if (model.deploy_plan_preview) |*preview| {
        for (preview.steps, 0..) |step, idx| {
            const st = if (idx < model.deploy_step_states.len) model.deploy_step_states[idx] else .pending;
            run.steps.append(alloc, .{
                .id = step.id,
                .label = alloc.dupe(u8, step.label) catch &.{},
                .command = alloc.dupe(u8, step.command) catch &.{},
                .state = st,
                .exit = if (st == .success) 0 else if (st == .failed) 1 else null,
            }) catch {};
        }
    }
    if (model.deploy_run_output_len > 0) {
        run.output.appendSlice(alloc, model.deploy_run_output_buf[0..model.deploy_run_output_len]) catch {};
    }

    store.recordRunHistory(app_io, &run);
    reloadDeployHistory(model, app.id);
}

fn dispatchNextDeployStep(model: *Model, start_index: usize) void {
    const app = findSelectedDeployProfile(model) orelse {
        model.deploy_run_active = false;
        return;
    };
    const preview = &(model.deploy_plan_preview orelse {
        model.deploy_run_active = false;
        return;
    });
    const tab_idx = findTabByPaneId(model, model.deploy_run_pane_id) orelse {
        model.deploy_run_active = false;
        copyIntoBuf(&model.deploy_run_status_buf, &model.deploy_run_status_len, "Connection closed during deployment");
        return;
    };
    const conn = model.tabs[tab_idx].session.connection orelse {
        model.deploy_run_active = false;
        copyIntoBuf(&model.deploy_run_status_buf, &model.deploy_run_status_len, "Connection closed during deployment");
        return;
    };

    const alloc = std.heap.page_allocator;
    var fallback_io = std.Io.Threaded.init(alloc, .{});
    defer fallback_io.deinit();
    const io = if (automation_io_ready or history_io_ready) app_io else fallback_io.io();

    var idx = start_index;
    while (idx < preview.steps.len and idx < model.deploy_step_states.len) : (idx += 1) {
        const step = &preview.steps[idx];
        if (step.skipped or step.command.len == 0) {
            model.deploy_step_states[idx] = .skipped;
            continue;
        }

        const plan_step = deploymod.PlanStep{
            .id = step.id,
            .label = step.label,
            .command = step.command,
        };
        var spec = ops_automation.buildStepExecution(
            alloc,
            io,
            app,
            &plan_step,
            &.{},
            "",
            model.deploy_run_env_written,
        ) catch {
            model.deploy_step_states[idx] = .failed;
            model.deploy_run_active = false;
            copyIntoBuf(&model.deploy_run_status_buf, &model.deploy_run_status_len, "Failed to build step command");
            rebuildDeployPlanRowsFromPreview(model);
            return;
        };
        defer spec.deinit(alloc);

        if (step.id == .install or step.id == .build) {
            model.deploy_run_env_written = true;
        }

        var id_buf: [16]u8 = undefined;
        const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{idx}) catch "0";
        _ = conn.sendOpsCmd(.deploy_step, id_str, spec.wrapped_command, ops_automation.max_target_output_bytes) catch {
            model.deploy_step_states[idx] = .failed;
            model.deploy_run_active = false;
            copyIntoBuf(&model.deploy_run_status_buf, &model.deploy_run_status_len, "Failed to dispatch deployment step");
            rebuildDeployPlanRowsFromPreview(model);
            return;
        };

        model.deploy_run_step_index = idx;
        model.deploy_step_states[idx] = .running;
        var st_buf: [160]u8 = undefined;
        const st = std.fmt.bufPrint(&st_buf, "Running step {d}/{d}: {s}", .{ idx + 1, preview.steps.len, step.label }) catch "Running step...";
        copyIntoBuf(&model.deploy_run_status_buf, &model.deploy_run_status_len, st);
        rebuildDeployPlanRowsFromPreview(model);
        return;
    }

    // All steps completed!
    model.deploy_run_active = false;
    copyIntoBuf(&model.deploy_run_status_buf, &model.deploy_run_status_len, "Deployment succeeded");
    rebuildDeployPlanRowsFromPreview(model);
    recordCompletedDeployRun(model, app, .done);
    recordAuditEvent(model, "deploy.complete", app.server_id, app.name, "ok", "Deployment succeeded");
    showToast(model, "Deployment succeeded");
}

fn startDeployRun(model: *Model) void {
    const app = findSelectedDeployProfile(model) orelse {
        showToast(model, "Select or create a deployment profile first");
        return;
    };
    const tab_idx = resolveDeployConnectionTab(model, app) orelse {
        copyIntoBuf(&model.deploy_run_status_buf, &model.deploy_run_status_len, "Connect to the server before deploying");
        showToast(model, "Connect to the server first");
        return;
    };
    const alloc = std.heap.page_allocator;

    if (model.deploy_plan_preview == null) {
        model.deploy_plan_preview = ops_automation.previewFromProfile(alloc, app) catch {
            showToast(model, "Failed to build deployment plan");
            return;
        };
    }

    if (model.deploy_rollback_tracker) |*old| old.deinit(alloc);
    if (model.deploy_preflight_session) |*pf| {
        model.deploy_rollback_tracker = ops_automation.RollbackTracker.initFromPreflight(alloc, pf) catch null;
    } else {
        model.deploy_rollback_tracker = ops_automation.RollbackTracker.init(alloc, app, "", "", false, false) catch null;
    }

    model.deploy_step_states = [_]deploymod.StepState{.pending} ** 6;
    model.deploy_run_active = true;
    model.deploy_run_step_index = 0;
    model.deploy_run_pane_id = model.tabs[tab_idx].session.terminal_key;
    model.deploy_run_env_written = false;
    model.deploy_run_started_ms = automationNowMs();
    model.deploy_run_output_len = 0;
    model.deploy_rollback_running = false;
    model.deploy_rollback_status_len = 0;

    recordAuditEvent(model, "deploy.start", app.server_id, app.name, "ok", "Started deployment");
    dispatchNextDeployStep(model, 0);
    model.status_line = "Deployment running...";
    refreshShell(model);
}

fn handleDeployStepResponse(model: *Model, tab_index: usize, resp: *const OpsCmdResponse) void {
    const app = findSelectedDeployProfile(model) orelse return;
    const preview = &(model.deploy_plan_preview orelse return);
    const step_idx = std.fmt.parseInt(usize, resp.item_id, 10) catch model.deploy_run_step_index;
    if (step_idx >= preview.steps.len or step_idx >= model.deploy_step_states.len) return;
    const step = &preview.steps[step_idx];
    const alloc = std.heap.page_allocator;

    if (resp.output.len > 0) {
        if (model.deploy_run_output_len > 0) appendIntoBuf(&model.deploy_run_output_buf, &model.deploy_run_output_len, "\n");
        appendIntoBuf(&model.deploy_run_output_buf, &model.deploy_run_output_len, resp.output);
    }

    const snippet = singleLinePreview(if (resp.output.len > 0) resp.output else resp.error_text, 160);
    recordHistoryCommand(model, .{
        .server_id = model.tabs[tab_index].server_id,
        .kind = "deploy",
        .command = step.command,
        .exit = if (resp.ok) resp.exit_code else null,
        .output_snippet = snippet,
    });
    recordAuditEvent(
        model,
        "deploy.step",
        model.tabs[tab_index].server_id,
        step.label,
        if (resp.ok and resp.exit_code == 0) "ok" else "error",
        snippet,
    );

    if (resp.ok and resp.exit_code == 0) {
        model.deploy_step_states[step_idx] = .success;
        if (model.deploy_rollback_tracker) |*rb| {
            rb.recordStepSuccess(step.id);
        }
        dispatchNextDeployStep(model, step_idx + 1);
    } else {
        model.deploy_step_states[step_idx] = .failed;
        model.deploy_run_active = false;
        var st_buf: [160]u8 = undefined;
        const st = std.fmt.bufPrint(&st_buf, "Step failed: {s} (exit {d})", .{ step.label, resp.exit_code }) catch "Deployment failed";
        copyIntoBuf(&model.deploy_run_status_buf, &model.deploy_run_status_len, st);
        if (model.deploy_rollback_tracker) |*rb| {
            rb.recordStepFailure(alloc, step.id) catch {};
            if (rb.canRollback()) {
                copyIntoBuf(&model.deploy_rollback_status_buf, &model.deploy_rollback_status_len, "Rollback available for completed mutations");
            }
        }
        rebuildDeployPlanRowsFromPreview(model);
        recordCompletedDeployRun(model, app, .failed);
        recordAuditEvent(model, "deploy.failed", app.server_id, app.name, "error", st);
        showToast(model, "Deployment step failed");
    }
}

fn dispatchNextRollbackAction(model: *Model) void {
    const rb = &(model.deploy_rollback_tracker orelse {
        model.deploy_rollback_running = false;
        return;
    });
    const action = rb.nextPendingAction() orelse {
        model.deploy_rollback_running = false;
        rb.markSucceededIfComplete();
        const st = if (rb.status == .succeeded) "Rollback completed cleanly" else "Rollback finished";
        copyIntoBuf(&model.deploy_rollback_status_buf, &model.deploy_rollback_status_len, st);
        showToast(model, st);
        return;
    };
    const tab_idx = findTabByPaneId(model, model.deploy_rollback_pane_id) orelse {
        model.deploy_rollback_running = false;
        copyIntoBuf(&model.deploy_rollback_status_buf, &model.deploy_rollback_status_len, "Connection closed during rollback");
        return;
    };
    const conn = model.tabs[tab_idx].session.connection orelse {
        model.deploy_rollback_running = false;
        copyIntoBuf(&model.deploy_rollback_status_buf, &model.deploy_rollback_status_len, "Connection closed during rollback");
        return;
    };

    _ = rb.markActionRunning(action.id);
    _ = conn.sendOpsCmd(.deploy_rollback, action.id, action.command, 64 * 1024) catch {
        model.deploy_rollback_running = false;
        copyIntoBuf(&model.deploy_rollback_status_buf, &model.deploy_rollback_status_len, "Failed to dispatch rollback action");
        return;
    };
    var st_buf: [160]u8 = undefined;
    const st = std.fmt.bufPrint(&st_buf, "Rolling back: {s}...", .{action.label}) catch "Rolling back...";
    copyIntoBuf(&model.deploy_rollback_status_buf, &model.deploy_rollback_status_len, st);
}

fn startDeployRollback(model: *Model) void {
    const app = findSelectedDeployProfile(model) orelse return;
    const rb = &(model.deploy_rollback_tracker orelse {
        showToast(model, "No rollback actions available");
        return;
    });
    if (!rb.canRollback()) {
        showToast(model, "Rollback not available");
        return;
    }
    const tab_idx = resolveDeployConnectionTab(model, app) orelse {
        showToast(model, "Connect to the server first to run rollback");
        return;
    };
    model.deploy_rollback_running = true;
    model.deploy_rollback_pane_id = model.tabs[tab_idx].session.terminal_key;
    dispatchNextRollbackAction(model);
    refreshShell(model);
}

fn handleDeployRollbackResponse(model: *Model, tab_index: usize, resp: *const OpsCmdResponse) void {
    const rb = &(model.deploy_rollback_tracker orelse return);
    const alloc = std.heap.page_allocator;
    const err_text = if (resp.ok) "" else (if (resp.error_text.len > 0) resp.error_text else "Rollback action failed");
    _ = rb.completeAction(alloc, resp.item_id, if (resp.ok) resp.exit_code else -1, err_text) catch {};

    const snippet = singleLinePreview(if (resp.output.len > 0) resp.output else err_text, 160);
    recordHistoryCommand(model, .{
        .server_id = model.tabs[tab_index].server_id,
        .kind = "rollback",
        .command = resp.item_id,
        .exit = if (resp.ok) resp.exit_code else null,
        .output_snippet = snippet,
    });
    recordAuditEvent(
        model,
        "deploy.rollback",
        model.tabs[tab_index].server_id,
        resp.item_id,
        if (resp.ok and resp.exit_code == 0) "ok" else "error",
        snippet,
    );

    if (rb.status == .failed) {
        model.deploy_rollback_running = false;
        copyIntoBuf(&model.deploy_rollback_status_buf, &model.deploy_rollback_status_len, "Rollback failed");
        showToast(model, "Rollback action failed");
    } else {
        dispatchNextRollbackAction(model);
    }
}

fn handleOpsCmdResponse(model: *Model, tab_index: usize, resp_value: OpsCmdResponse) void {
    var resp = resp_value;
    const alloc = std.heap.page_allocator;
    defer resp.deinit(alloc);

    switch (resp.tag) {
        .script_run => handleScriptRunResponse(model, tab_index, &resp),
        .broadcast_run => handleBroadcastRunResponse(model, tab_index, &resp),
        .deploy_preflight => handleDeployPreflightResponse(model, tab_index, &resp),
        .deploy_step => handleDeployStepResponse(model, tab_index, &resp),
        .deploy_rollback => handleDeployRollbackResponse(model, tab_index, &resp),
        .keys_op => handleKeysOpResponse(model, tab_index, &resp),
        .access_op => handleAccessOpResponse(model, tab_index, &resp),
        .backup_op => handleBackupOpResponse(model, tab_index, &resp),
        .ai_command => handleAiCommandResponse(model, tab_index, &resp),
        .vnc_op => handleVncOpResponse(model, tab_index, &resp),
    }
}

// --- Slice 3.3: Security (08/09), Backups (10), Vault (17), Updates (20), Fleet Rollups (14) ---

pub fn initSecurityStoresForDir(io: std.Io, dir: []const u8) !void {
    deinitSecurityStores();
    app_io = io;
    security_io_ready = true;
    const len = @min(dir.len, security_data_dir_buf.len);
    @memcpy(security_data_dir_buf[0..len], dir[0..len]);
    security_data_dir = security_data_dir_buf[0..len];
    if (data_dir.len == 0) {
        const dlen = @min(dir.len, data_dir_storage.len);
        @memcpy(data_dir_storage[0..dlen], dir[0..dlen]);
        data_dir = data_dir_storage[0..dlen];
    }
    std.Io.Dir.cwd().createDirPath(io, security_data_dir) catch {};
    backup_jobs_path = std.fmt.bufPrint(&backup_jobs_path_buf, "{s}/backups.json", .{security_data_dir}) catch "";
}

pub fn deinitSecurityStores() void {
    security_io_ready = false;
    security_data_dir = "";
    backup_jobs_path = "";
}

fn effectiveSecurityDir() []const u8 {
    if (security_data_dir.len > 0) return security_data_dir;
    if (data_dir.len > 0) return data_dir;
    return "";
}

fn effectiveBackupJobsPath() []const u8 {
    if (backup_jobs_path.len > 0) return backup_jobs_path;
    const dir = effectiveSecurityDir();
    if (dir.len == 0) return "";
    backup_jobs_path = std.fmt.bufPrint(&backup_jobs_path_buf, "{s}/backups.json", .{dir}) catch "";
    return backup_jobs_path;
}

fn securityNowNs() i64 {
    if (!security_io_ready and !history_io_ready and !automation_io_ready) return 1_000_000_000;
    return @intCast(std.Io.Timestamp.now(app_io, .real).nanoseconds);
}

fn clearKeysViewRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.keys_rows_data) |row| {
        if (row.key_type.len > 0) alloc.free(row.key_type);
        if (row.bits_text.len > 0) alloc.free(row.bits_text);
        if (row.fingerprint.len > 0) alloc.free(row.fingerprint);
        if (row.comment.len > 0) alloc.free(row.comment);
        if (row.options.len > 0) alloc.free(row.options);
        if (row.policy_level.len > 0) alloc.free(row.policy_level);
        if (row.policy_detail.len > 0) alloc.free(row.policy_detail);
    }
    if (model.keys_rows_data.len > 0) alloc.free(model.keys_rows_data);
    model.keys_rows_data = &.{};
}

fn clearAccessUserRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.access_user_rows_data) |row| {
        if (row.name.len > 0) alloc.free(row.name);
        if (row.uid_text.len > 0) alloc.free(row.uid_text);
        if (row.home.len > 0) alloc.free(row.home);
        if (row.shell.len > 0) alloc.free(row.shell);
        if (row.sudo.len > 0) alloc.free(row.sudo);
    }
    if (model.access_user_rows_data.len > 0) alloc.free(model.access_user_rows_data);
    model.access_user_rows_data = &.{};
}

fn clearAccessSshdWarningRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.access_sshd_warning_rows_data) |row| {
        if (row.text.len > 0) alloc.free(row.text);
    }
    if (model.access_sshd_warning_rows_data.len > 0) alloc.free(model.access_sshd_warning_rows_data);
    model.access_sshd_warning_rows_data = &.{};
}

fn clearAccessPlanItemRows(rows: *[]AccessPlanItemRow) void {
    const alloc = std.heap.page_allocator;
    for (rows.*) |row| {
        if (row.text.len > 0) alloc.free(row.text);
    }
    if (rows.*.len > 0) alloc.free(rows.*);
    rows.* = &.{};
}

fn clearAccessPendingPlan(model: *Model) void {
    const alloc = std.heap.page_allocator;
    if (model.access_pending_plan) |*p| {
        p.deinit(alloc);
        model.access_pending_plan = null;
    }
    clearAccessPlanItemRows(&model.access_plan_effect_rows_data);
    clearAccessPlanItemRows(&model.access_plan_command_rows_data);
    clearAccessPlanItemRows(&model.access_plan_warning_rows_data);
    model.access_plan_step_index = 0;
    model.access_applying = false;
}

fn clearBackupJobRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.backup_job_rows_data) |row| {
        if (row.id.len > 0) alloc.free(row.id);
        if (row.server_id.len > 0) alloc.free(row.server_id);
        if (row.server_name.len > 0) alloc.free(row.server_name);
        if (row.name.len > 0) alloc.free(row.name);
        if (row.source_path.len > 0) alloc.free(row.source_path);
        if (row.provider_label.len > 0) alloc.free(row.provider_label);
        if (row.destination_text.len > 0) alloc.free(row.destination_text);
        if (row.schedule_label.len > 0) alloc.free(row.schedule_label);
        if (row.transfer_label.len > 0) alloc.free(row.transfer_label);
    }
    if (model.backup_job_rows_data.len > 0) alloc.free(model.backup_job_rows_data);
    model.backup_job_rows_data = &.{};
}

fn clearBackupJobsList(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.backup_jobs_list) |*job| job.deinit(alloc);
    if (model.backup_jobs_list.len > 0) alloc.free(model.backup_jobs_list);
    model.backup_jobs_list = &.{};
}

fn clearVaultPreview(model: *Model) void {
    const alloc = std.heap.page_allocator;
    if (model.vault_import_preview) |*p| {
        p.deinit(alloc);
        model.vault_import_preview = null;
    }
    for (model.vault_preview_rows_data) |row| {
        if (row.name.len > 0) alloc.free(row.name);
        if (row.summary_text.len > 0) alloc.free(row.summary_text);
    }
    if (model.vault_preview_rows_data.len > 0) alloc.free(model.vault_preview_rows_data);
    model.vault_preview_rows_data = &.{};
}

fn clearGroupRollupRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.group_rollup_rows_data) |row| {
        if (row.name.len > 0) alloc.free(row.name);
    }
    if (model.group_rollup_rows_data.len > 0) alloc.free(model.group_rollup_rows_data);
    model.group_rollup_rows_data = &.{};
    if (model.servers_list_rows_data.len > 0) alloc.free(model.servers_list_rows_data);
    model.servers_list_rows_data = &.{};
}

fn deinitSecurityModelViews(model: *Model) void {
    const alloc = std.heap.page_allocator;
    clearKeysViewRows(model);
    if (model.keys_view_data) |*v| {
        v.deinit(alloc);
        model.keys_view_data = null;
    }
    if (model.keys_raw_content.len > 0) {
        alloc.free(model.keys_raw_content);
        model.keys_raw_content = &.{};
    }
    if (model.keys_pending_plan) |*p| {
        p.deinit(alloc);
        model.keys_pending_plan = null;
    }
    clearAccessUserRows(model);
    clearAccessSshdWarningRows(model);
    clearAccessPendingPlan(model);
    if (model.access_users_report) |*r| {
        r.deinit(alloc);
        model.access_users_report = null;
    }
    if (model.access_sshd_audit) |*s| {
        s.deinit(alloc);
        model.access_sshd_audit = null;
    }
    clearBackupJobRows(model);
    clearBackupJobsList(model);
    clearVaultPreview(model);
    clearGroupRollupRows(model);
}

// --- Fleet Rollups (14) ----------------------------------------------------

const RollupAccum = struct {
    name: []const u8,
    total: u32 = 0,
    connected: u32 = 0,
    failed: u32 = 0,
    attention: u32 = 0,
};

fn rebuildFleetRollups(model: *Model) void {
    clearGroupRollupRows(model);
    const alloc = std.heap.page_allocator;
    if (model.servers.len == 0) return;

    var groups: [32]RollupAccum = undefined;
    var group_count: usize = 0;

    for (model.servers) |srv| {
        const gname = if (srv.group.len > 0) srv.group else "Ungrouped";
        var found: ?usize = null;
        for (groups[0..group_count], 0..) |g, i| {
            if (std.mem.eql(u8, g.name, gname)) {
                found = i;
                break;
            }
        }
        if (found == null) {
            if (group_count >= groups.len) continue;
            groups[group_count] = .{ .name = gname };
            found = group_count;
            group_count += 1;
        }
        const idx = found.?;
        groups[idx].total += 1;
        switch (serverLinkState(model, srv)) {
            .ready => groups[idx].connected += 1,
            .failed => groups[idx].failed += 1,
            .attention => groups[idx].attention += 1,
            .offline, .connecting => {},
        }
    }

    // Named groups alphabetically, Ungrouped last.
    var i: usize = 1;
    while (i < group_count) : (i += 1) {
        var j = i;
        while (j > 0) {
            const left = groups[j - 1].name;
            const right = groups[j].name;
            const left_un = std.mem.eql(u8, left, "Ungrouped");
            const right_un = std.mem.eql(u8, right, "Ungrouped");
            const swap = if (left_un != right_un) left_un else std.mem.order(u8, left, right) == .gt;
            if (!swap) break;
            std.mem.swap(RollupAccum, &groups[j - 1], &groups[j]);
            j -= 1;
        }
    }

    const active_filter = model.servers_group_filter_text();
    var rollup_list: std.ArrayList(GroupRollupRow) = .empty;
    for (groups[0..group_count], 0..) |g, idx| {
        const non_offline = g.connected + g.failed + g.attention;
        const offline = if (non_offline >= g.total) 0 else g.total - non_offline;
        rollup_list.append(alloc, .{
            .index = idx,
            .name = alloc.dupe(u8, g.name) catch &.{},
            .total = g.total,
            .connected = g.connected,
            .offline = offline,
            .failed = g.failed,
            .attention = g.attention,
            .has_failed = g.failed > 0,
            .has_attention = g.attention > 0,
            .is_active = active_filter.len > 0 and std.mem.eql(u8, active_filter, g.name),
        }) catch {};
    }
    model.group_rollup_rows_data = rollup_list.toOwnedSlice(alloc) catch &.{};

    var srv_list: std.ArrayList(ServerListRow) = .empty;
    for (model.servers) |srv| {
        const gname = if (srv.group.len > 0) srv.group else "Ungrouped";
        if (active_filter.len > 0 and !std.mem.eql(u8, active_filter, gname)) continue;
        const state = serverLinkState(model, srv);
        srv_list.append(alloc, .{
            .index = srv_list.items.len,
            .id = srv.id,
            .name = srv.name,
            .host = srv.host,
            .user = srv.user,
            .port = srv.port,
            .group_name = gname,
            .has_group = srv.group.len > 0,
            .status_label = linkStateLabel(state),
            .is_ready = state == .ready,
            .is_attention = state == .attention,
            .is_failed = state == .failed,
        }) catch {};
    }
    model.servers_list_rows_data = srv_list.toOwnedSlice(alloc) catch &.{};
}

// --- SSH Keys (08) & Access Management (09) --------------------------------

fn resolveSecurityConnectionTab(model: *const Model, preferred_pane_id: u64) ?usize {
    if (preferred_pane_id != 0) {
        if (findTabByPaneId(model, preferred_pane_id)) |idx| {
            const s = &model.tabs[idx].session;
            if (s.state == .ready and s.connection != null) return idx;
        }
    }
    if (model.has_active_tab()) {
        const s = &model.tabs[model.active_tab].session;
        if (s.state == .ready and s.connection != null) return model.active_tab;
    }
    if (model.selected.len > 0) {
        if (findConnectedTabForServer(model, model.selected)) |idx| return idx;
    }
    for (0..model.tabs_len) |i| {
        if (model.tabs[i].session.state == .ready and model.tabs[i].session.connection != null) return i;
    }
    return null;
}

fn ensureKeysSourcePath(model: *Model) void {
    if (model.keys_source_path.text().len > 0) return;
    const srv = if (model.selected.len > 0) findServer(model, model.selected) else if (model.servers.len > 0) &model.servers[0] else &empty_server;
    if (srv.user.len == 0 or std.mem.eql(u8, srv.user, "root")) {
        model.keys_source_path.set("/root/.ssh/authorized_keys");
    } else {
        var buf: [256]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "/home/{s}/.ssh/authorized_keys", .{srv.user}) catch "/root/.ssh/authorized_keys";
        model.keys_source_path.set(p);
    }
}

fn applyParsedAuthorizedKeys(model: *Model, source_path: []const u8, content: []const u8) void {
    const alloc = std.heap.page_allocator;
    clearKeysViewRows(model);
    if (model.keys_view_data) |*old| {
        old.deinit(alloc);
        model.keys_view_data = null;
    }
    if (model.keys_raw_content.len > 0) {
        alloc.free(model.keys_raw_content);
        model.keys_raw_content = &.{};
    }

    const raw_copy: []u8 = alloc.dupe(u8, content) catch &.{};
    model.keys_raw_content = raw_copy;

    const parsed = ops_security.parseAuthorizedKeys(alloc, source_path, content) catch {
        copyIntoBuf(&model.keys_error_buf, &model.keys_error_len, "Failed to parse authorized_keys output");
        return;
    };
    copyIntoBuf(&model.keys_file_sha256_buf, &model.keys_file_sha256_len, parsed.file_sha256);

    var rows: std.ArrayList(SshKeyViewRow) = .empty;
    for (parsed.keys, 0..) |*k, idx| {
        var bits_buf: [24]u8 = undefined;
        const bits_str = if (k.bits) |b| (std.fmt.bufPrint(&bits_buf, "{d} bit", .{b}) catch "") else "";
        const fp = if (k.fingerprint_sha256.len > 0) k.fingerprint_sha256 else "(unparsed line)";
        const ktype = if (k.key_type.len > 0) k.key_type else "malformed";
        const strong = k.parsed and (std.mem.eql(u8, k.policy_level, "role_forced") or std.mem.eql(u8, k.policy_level, "restricted"));
        const weak = !k.parsed or std.mem.eql(u8, k.policy_level, "weak");

        rows.append(alloc, .{
            .index = idx,
            .key_type = alloc.dupe(u8, ktype) catch &.{},
            .bits_text = alloc.dupe(u8, bits_str) catch &.{},
            .fingerprint = alloc.dupe(u8, fp) catch &.{},
            .comment = alloc.dupe(u8, if (k.comment.len > 0) k.comment else "(no comment)") catch &.{},
            .options = alloc.dupe(u8, k.options) catch &.{},
            .policy_level = alloc.dupe(u8, k.policy_level) catch &.{},
            .policy_detail = alloc.dupe(u8, k.policy_detail) catch &.{},
            .parsed = k.parsed,
            .has_options = k.options.len > 0,
            .is_strong = strong,
            .is_weak = weak,
        }) catch {};
    }
    model.keys_rows_data = rows.toOwnedSlice(alloc) catch &.{};
    var st_buf: [192]u8 = undefined;
    const st = std.fmt.bufPrint(&st_buf, "{d} valid keys · {d} malformed · {s}", .{ parsed.valid_count, parsed.malformed_count, source_path }) catch "Keys scanned";
    copyIntoBuf(&model.keys_status_buf, &model.keys_status_len, st);
    model.keys_error_len = 0;
    model.keys_view_data = parsed;
}

fn startKeysScan(model: *Model, pane_id: u64) void {
    ensureKeysSourcePath(model);
    const source_path = std.mem.trim(u8, model.keys_source_path.text(), " \t\r\n");
    const tab_idx = resolveSecurityConnectionTab(model, pane_id) orelse {
        copyIntoBuf(&model.keys_error_buf, &model.keys_error_len, "Connect to a server first to scan authorized_keys");
        showToast(model, "Connect to a server first");
        return;
    };
    const conn = model.tabs[tab_idx].session.connection orelse return;
    const alloc = std.heap.page_allocator;
    const cmd = ops_security.buildReadAuthorizedKeysCommand(alloc, source_path) catch {
        copyIntoBuf(&model.keys_error_buf, &model.keys_error_len, "Invalid authorized_keys path");
        return;
    };
    defer alloc.free(cmd);

    _ = conn.sendOpsCmd(.keys_op, "read_keys", cmd, 256 * 1024) catch |err| {
        const msg = if (err == error.Busy) "Another remote operation is already running" else "Cannot start key scan";
        copyIntoBuf(&model.keys_error_buf, &model.keys_error_len, msg);
        showToast(model, msg);
        return;
    };
    model.keys_scanning = true;
    model.keys_error_len = 0;
    copyIntoBuf(&model.keys_status_buf, &model.keys_status_len, "Scanning remote authorized_keys...");
    refreshShell(model);
}

fn generateLocalEd25519Key(model: *Model) void {
    const alloc = std.heap.page_allocator;
    var fallback_io = std.Io.Threaded.init(alloc, .{});
    defer fallback_io.deinit();
    const io = if (security_io_ready or history_io_ready or automation_io_ready) app_io else fallback_io.io();

    const base_dir = effectiveSecurityDir();
    var keys_dir_buf: [1024]u8 = undefined;
    const keys_dir = if (base_dir.len > 0)
        (std.fmt.bufPrint(&keys_dir_buf, "{s}/keys", .{base_dir}) catch "/tmp/oars-native-keys")
    else
        "/tmp/oars-native-keys";
    std.Io.Dir.cwd().createDirPath(io, keys_dir) catch {};

    const ts = std.Io.Timestamp.now(io, .real).nanoseconds;
    var dest_buf: [1280]u8 = undefined;
    const dest_path = std.fmt.bufPrint(&dest_buf, "{s}/oars-ed25519-{d}", .{ keys_dir, ts }) catch {
        copyIntoBuf(&model.keys_error_buf, &model.keys_error_len, "Cannot build key destination path");
        return;
    };

    const comment_raw = std.mem.trim(u8, model.keys_comment_buf.text(), " \t\r\n");
    const comment_opt: ?[]const u8 = if (comment_raw.len > 0) comment_raw else "oars-generated";

    const gen = ops_security.generateEd25519Keypair(io, alloc, dest_path, comment_opt, null, null) catch |err| {
        var err_buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "Key generation failed ({s})", .{@errorName(err)}) catch "Key generation failed";
        copyIntoBuf(&model.keys_error_buf, &model.keys_error_len, msg);
        showToast(model, msg);
        return;
    };
    defer {
        alloc.free(gen.public_key);
        alloc.free(gen.private_path);
        alloc.free(gen.fingerprint_sha256);
    }

    model.keys_pubkey_buf.set(gen.public_key);
    model.access_pubkey_buf.set(gen.public_key);
    copyIntoBuf(&model.keys_last_generated_fp_buf, &model.keys_last_generated_fp_len, gen.fingerprint_sha256);
    model.keys_error_len = 0;

    var st_buf: [192]u8 = undefined;
    const st = std.fmt.bufPrint(&st_buf, "Generated Ed25519 key ({s})", .{gen.fingerprint_sha256}) catch "Generated Ed25519 key";
    copyIntoBuf(&model.keys_status_buf, &model.keys_status_len, st);
    recordAuditEvent(model, "sshkeys.generate", if (model.selected.len > 0) model.selected else "local", gen.private_path, "ok", gen.fingerprint_sha256);
    showToast(model, st);
    refreshShell(model);
}

fn setKeysPendingPlan(model: *Model, plan: ops_security.KeyMutationPlan, summary: []const u8) void {
    const alloc = std.heap.page_allocator;
    if (model.keys_pending_plan) |*old| old.deinit(alloc);
    model.keys_pending_plan = plan;
    copyIntoBuf(&model.keys_plan_summary_buf, &model.keys_plan_summary_len, summary);
    model.keys_error_len = 0;
    refreshShell(model);
}

fn planAddKey(model: *Model) void {
    ensureKeysSourcePath(model);
    const source_path = std.mem.trim(u8, model.keys_source_path.text(), " \t\r\n");
    const pubkey = std.mem.trim(u8, model.keys_pubkey_buf.text(), " \t\r\n");
    if (pubkey.len == 0) {
        copyIntoBuf(&model.keys_error_buf, &model.keys_error_len, "Paste or generate a public key first");
        return;
    }
    const comment_raw = std.mem.trim(u8, model.keys_comment_buf.text(), " \t\r\n");
    const comment_opt: ?[]const u8 = if (comment_raw.len > 0) comment_raw else null;
    const opts_raw = std.mem.trim(u8, model.keys_options_buf.text(), " \t\r\n");
    const opts_opt: ?[]const u8 = if (opts_raw.len > 0) opts_raw else null;

    const alloc = std.heap.page_allocator;
    const plan = ops_security.buildAddKeyPlan(alloc, source_path, model.keys_raw_content, pubkey, comment_opt, opts_opt) catch |err| {
        const msg = switch (err) {
            error.DuplicateKey => "That SSH key fingerprint is already authorized",
            error.InvalidKey => "Public key format is invalid",
            error.InvalidPath => "Authorized keys path is invalid",
            else => "Could not build add-key plan",
        };
        copyIntoBuf(&model.keys_error_buf, &model.keys_error_len, msg);
        return;
    };

    var sum_buf: [256]u8 = undefined;
    const sum = std.fmt.bufPrint(&sum_buf, "Add key {s} -> {s}", .{ plan.fingerprint_sha256, plan.source_path }) catch "Add SSH key";
    setKeysPendingPlan(model, plan, sum);
}

fn planRevokeKey(model: *Model, row_idx: usize) void {
    const view = &(model.keys_view_data orelse {
        copyIntoBuf(&model.keys_error_buf, &model.keys_error_len, "Scan authorized_keys before revoking a key");
        return;
    });
    if (row_idx >= view.keys.len) return;
    const k = &view.keys[row_idx];
    if (!k.parsed) {
        copyIntoBuf(&model.keys_error_buf, &model.keys_error_len, "Cannot mutate malformed key line");
        return;
    }

    const alloc = std.heap.page_allocator;
    const plan = ops_security.buildRevokeKeyPlan(
        alloc,
        view.source_path,
        model.keys_raw_content,
        view.file_sha256,
        k.fingerprint_sha256,
        k.line_hash,
    ) catch |err| {
        const msg = switch (err) {
            error.Conflict => "Remote authorized_keys changed; scan again before revoking",
            error.KeyNotFound => "Key fingerprint no longer present",
            else => "Could not build revoke-key plan",
        };
        copyIntoBuf(&model.keys_error_buf, &model.keys_error_len, msg);
        return;
    };

    var sum_buf: [256]u8 = undefined;
    const sum = std.fmt.bufPrint(&sum_buf, "Revoke key {s} from {s}", .{ plan.fingerprint_sha256, plan.source_path }) catch "Revoke SSH key";
    setKeysPendingPlan(model, plan, sum);
}

fn planRotateKey(model: *Model, row_idx: usize) void {
    const view = &(model.keys_view_data orelse {
        copyIntoBuf(&model.keys_error_buf, &model.keys_error_len, "Scan authorized_keys before rotating a key");
        return;
    });
    if (row_idx >= view.keys.len) return;
    const k = &view.keys[row_idx];
    if (!k.parsed) {
        copyIntoBuf(&model.keys_error_buf, &model.keys_error_len, "Cannot rotate malformed key line");
        return;
    }
    const replacement = std.mem.trim(u8, model.keys_pubkey_buf.text(), " \t\r\n");
    if (replacement.len == 0) {
        copyIntoBuf(&model.keys_error_buf, &model.keys_error_len, "Generate or paste a replacement public key above first");
        return;
    }
    const comment_raw = std.mem.trim(u8, model.keys_comment_buf.text(), " \t\r\n");
    const comment_opt: ?[]const u8 = if (comment_raw.len > 0) comment_raw else null;

    const alloc = std.heap.page_allocator;
    const plan = ops_security.buildRotateKeyPlan(
        alloc,
        view.source_path,
        model.keys_raw_content,
        view.file_sha256,
        k.fingerprint_sha256,
        k.line_hash,
        replacement,
        comment_opt,
        true,
    ) catch |err| {
        const msg = switch (err) {
            error.Conflict => "Remote authorized_keys changed; scan again before rotating",
            error.InvalidKey => "Replacement public key is invalid",
            error.KeyNotFound => "Original key fingerprint not found",
            else => "Could not build rotate-key plan",
        };
        copyIntoBuf(&model.keys_error_buf, &model.keys_error_len, msg);
        return;
    };

    var sum_buf: [256]u8 = undefined;
    const sum = std.fmt.bufPrint(&sum_buf, "Rotate {s} -> {s}", .{ k.fingerprint_sha256, plan.fingerprint_sha256 }) catch "Rotate SSH key";
    setKeysPendingPlan(model, plan, sum);
}

fn applyKeysPendingPlan(model: *Model) void {
    const plan = &(model.keys_pending_plan orelse return);
    const tab_idx = resolveSecurityConnectionTab(model, model.keys_plan_pane_id) orelse {
        copyIntoBuf(&model.keys_error_buf, &model.keys_error_len, "Connect to a server first to apply key plan");
        showToast(model, "Connect to a server first");
        return;
    };
    const conn = model.tabs[tab_idx].session.connection orelse return;
    var item_buf: [32]u8 = undefined;
    const item_id = std.fmt.bufPrint(&item_buf, "apply_{s}", .{plan.action.jsonName()}) catch "apply_add";
    _ = conn.sendOpsCmd(.keys_op, item_id, plan.command, 64 * 1024) catch |err| {
        const msg = if (err == error.Busy) "Another remote command is already running" else "Cannot dispatch key mutation";
        copyIntoBuf(&model.keys_error_buf, &model.keys_error_len, msg);
        showToast(model, msg);
        return;
    };
    model.keys_applying = true;
    model.keys_plan_pane_id = model.tabs[tab_idx].session.terminal_key;
    copyIntoBuf(&model.keys_status_buf, &model.keys_status_len, "Applying reviewed key mutation...");
    refreshShell(model);
}

fn handleKeysOpResponse(model: *Model, tab_index: usize, resp: *const OpsCmdResponse) void {
    const server_id = model.tabs[tab_index].server_id;
    const alloc = std.heap.page_allocator;

    if (std.mem.eql(u8, resp.item_id, "read_keys")) {
        model.keys_scanning = false;
        if (!resp.ok) {
            const msg = if (resp.error_text.len > 0) resp.error_text else "Failed to read authorized_keys";
            copyIntoBuf(&model.keys_error_buf, &model.keys_error_len, msg);
            showToast(model, msg);
            return;
        }
        ensureKeysSourcePath(model);
        applyParsedAuthorizedKeys(model, std.mem.trim(u8, model.keys_source_path.text(), " \t\r\n"), resp.output);
        recordAuditEvent(model, "sshkeys.scan", server_id, model.keys_source_path.text(), "ok", model.keys_status_text());
        showToast(model, "Authorized keys scanned");
        return;
    }

    if (std.mem.startsWith(u8, resp.item_id, "apply_")) {
        model.keys_applying = false;
        const ok = resp.ok and resp.exit_code == 0;
        const action_name = resp.item_id["apply_".len..];
        var audit_type_buf: [48]u8 = undefined;
        const audit_type = std.fmt.bufPrint(&audit_type_buf, "sshkeys.{s}", .{action_name}) catch "sshkeys.mutate";

        if (ok) {
            if (model.keys_pending_plan) |*plan| {
                const updated = alloc.dupe(u8, plan.updated_content) catch null;
                const src = alloc.dupe(u8, plan.source_path) catch null;
                const fp = alloc.dupe(u8, plan.fingerprint_sha256) catch null;
                const cmd_copy = alloc.dupe(u8, singleLinePreview(plan.command, 160)) catch null;
                defer {
                    if (updated) |u| alloc.free(u);
                    if (src) |s| alloc.free(s);
                    if (fp) |f| alloc.free(f);
                    if (cmd_copy) |c| alloc.free(c);
                }
                plan.deinit(alloc);
                model.keys_pending_plan = null;
                model.keys_plan_summary_len = 0;

                if (updated != null and src != null) {
                    applyParsedAuthorizedKeys(model, src.?, updated.?);
                }
                recordHistoryCommand(model, .{
                    .server_id = server_id,
                    .kind = "sshkeys",
                    .command = cmd_copy orelse audit_type,
                    .exit = resp.exit_code,
                    .output_snippet = fp orelse "updated authorized_keys",
                });
                recordAuditEvent(model, audit_type, server_id, src orelse "", "ok", fp orelse "applied key mutation");
            }
            showToast(model, "SSH key mutation applied");
        } else {
            const err_msg = if (resp.error_text.len > 0) resp.error_text else if (resp.output.len > 0) singleLinePreview(resp.output, 160) else "Key mutation failed";
            copyIntoBuf(&model.keys_error_buf, &model.keys_error_len, err_msg);
            recordAuditEvent(model, audit_type, server_id, "", "error", err_msg);
            showToast(model, err_msg);
        }
    }
}

// --- Access & SSHD (09) ----------------------------------------------------

fn extractSection(output: []const u8, marker: []const u8, next_marker: ?[]const u8) []const u8 {
    const start_idx = std.mem.indexOf(u8, output, marker) orelse return "";
    var body = output[start_idx + marker.len ..];
    if (body.len > 0 and body[0] == '\r') body = body[1..];
    if (body.len > 0 and body[0] == '\n') body = body[1..];
    if (next_marker) |nm| {
        if (std.mem.indexOf(u8, body, nm)) |end_idx| {
            return body[0..end_idx];
        }
    }
    return body;
}

fn findSshdDirectiveValue(sshd_output: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, sshd_output, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len <= key.len) continue;
        if (!std.ascii.eqlIgnoreCase(line[0..key.len], key)) continue;
        if (line[key.len] != ' ' and line[key.len] != '\t') continue;
        return std.mem.trim(u8, line[key.len..], " \t");
    }
    return null;
}

fn parseAndApplyAccessAudit(model: *Model, connected_user: []const u8, output: []const u8) void {
    const alloc = std.heap.page_allocator;
    clearAccessUserRows(model);
    clearAccessSshdWarningRows(model);
    if (model.access_users_report) |*old| {
        old.deinit(alloc);
        model.access_users_report = null;
    }
    if (model.access_sshd_audit) |*old| {
        old.deinit(alloc);
        model.access_sshd_audit = null;
    }

    const passwd_sec = extractSection(output, "%BEGIN_PASSWD%", "%BEGIN_SUDO%");
    const sudo_sec = extractSection(output, "%BEGIN_SUDO%", "%BEGIN_SSHD%");
    const sshd_sec = extractSection(output, "%BEGIN_SSHD%", null);

    const users_report = ops_security.parseRemoteUsers(alloc, passwd_sec, connected_user, 0, sudo_sec) catch {
        copyIntoBuf(&model.access_error_buf, &model.access_error_len, "Failed to parse remote users output");
        return;
    };

    var user_home: []const u8 = "/root";
    var user_uid: ?u32 = null;
    var u_rows: std.ArrayList(RemoteUserViewRow) = .empty;
    for (users_report.users, 0..) |*u, idx| {
        if (std.mem.eql(u8, u.name, connected_user)) {
            user_home = u.home;
            user_uid = u.uid;
        }
        var uid_buf: [24]u8 = undefined;
        const uid_str = std.fmt.bufPrint(&uid_buf, "uid {d}", .{u.uid}) catch "";
        u_rows.append(alloc, .{
            .index = idx,
            .name = alloc.dupe(u8, u.name) catch &.{},
            .uid_text = alloc.dupe(u8, uid_str) catch &.{},
            .home = alloc.dupe(u8, u.home) catch &.{},
            .shell = alloc.dupe(u8, u.shell) catch &.{},
            .sudo = alloc.dupe(u8, u.sudo) catch &.{},
            .is_sudo_full = std.mem.eql(u8, u.sudo, accessmod.sudo_yes),
            .is_sudo_limited = std.mem.eql(u8, u.sudo, accessmod.sudo_limited),
            .is_sudo_none = std.mem.eql(u8, u.sudo, accessmod.sudo_no),
        }) catch {};
    }
    model.access_user_rows_data = u_rows.toOwnedSlice(alloc) catch &.{};

    const permit_root = findSshdDirectiveValue(sshd_sec, "permitrootlogin") orelse "unknown";
    const password_auth = findSshdDirectiveValue(sshd_sec, "passwordauthentication") orelse "unknown";
    copyIntoBuf(&model.access_permit_root_buf, &model.access_permit_root_len, permit_root);
    copyIntoBuf(&model.access_password_auth_buf, &model.access_password_auth_len, password_auth);

    var warn_rows: std.ArrayList(SshdWarningViewRow) = .empty;
    if (std.ascii.eqlIgnoreCase(permit_root, "yes")) {
        warn_rows.append(alloc, .{
            .index = warn_rows.items.len,
            .text = alloc.dupe(u8, "PermitRootLogin is set to yes (consider prohibit-password or no)") catch &.{},
        }) catch {};
    }
    if (std.ascii.eqlIgnoreCase(password_auth, "yes")) {
        warn_rows.append(alloc, .{
            .index = warn_rows.items.len,
            .text = alloc.dupe(u8, "PasswordAuthentication is enabled (consider disabling for key-only login)") catch &.{},
        }) catch {};
    }

    if (ops_security.parseSshdPolicy(alloc, sshd_sec, connected_user, user_uid, user_home)) |audit| {
        const pubkey_str = if (audit.pubkey_authentication) |v| (if (v) "yes" else "no") else "unknown";
        copyIntoBuf(&model.access_pubkey_auth_buf, &model.access_pubkey_auth_len, pubkey_str);
        for (audit.warnings) |w| {
            warn_rows.append(alloc, .{
                .index = warn_rows.items.len,
                .text = alloc.dupe(u8, w) catch &.{},
            }) catch {};
        }
        model.access_sshd_audit = audit;
    } else |_| {
        copyIntoBuf(&model.access_pubkey_auth_buf, &model.access_pubkey_auth_len, "unknown");
    }

    model.access_sshd_warning_rows_data = warn_rows.toOwnedSlice(alloc) catch &.{};
    var st_buf: [192]u8 = undefined;
    const st = std.fmt.bufPrint(&st_buf, "{d} login users · {d} nologin skipped · {d} SSHD warnings", .{
        users_report.users.len,
        users_report.skipped_nologin.len,
        model.access_sshd_warning_rows_data.len,
    }) catch "Access audit complete";
    copyIntoBuf(&model.access_status_buf, &model.access_status_len, st);
    model.access_error_len = 0;
    model.access_users_report = users_report;
}

fn startAccessAudit(model: *Model, pane_id: u64) void {
    const tab_idx = resolveSecurityConnectionTab(model, pane_id) orelse {
        copyIntoBuf(&model.access_error_buf, &model.access_error_len, "Connect to a server first to audit access and sshd");
        showToast(model, "Connect to a server first");
        return;
    };
    const conn = model.tabs[tab_idx].session.connection orelse return;
    const srv = findServer(model, model.tabs[tab_idx].server_id);
    const user = if (srv.user.len > 0) srv.user else "root";
    const alloc = std.heap.page_allocator;
    const cmd = ops_security.buildAccessProbeCommand(alloc, user) catch {
        copyIntoBuf(&model.access_error_buf, &model.access_error_len, "Invalid username for access probe");
        return;
    };
    defer alloc.free(cmd);

    _ = conn.sendOpsCmd(.access_op, "probe", cmd, 256 * 1024) catch |err| {
        const msg = if (err == error.Busy) "Another remote operation is already running" else "Cannot start access audit";
        copyIntoBuf(&model.access_error_buf, &model.access_error_len, msg);
        showToast(model, msg);
        return;
    };
    model.access_auditing = true;
    model.access_error_len = 0;
    copyIntoBuf(&model.access_status_buf, &model.access_status_len, "Auditing remote users, sudo policy, and sshd...");
    refreshShell(model);
}

fn setAccessPendingPlan(model: *Model, plan: ops_security.ReviewedAccessPlan) void {
    const alloc = std.heap.page_allocator;
    clearAccessPendingPlan(model);

    var effects: std.ArrayList(AccessPlanItemRow) = .empty;
    for (plan.effects, 0..) |e, idx| {
        effects.append(alloc, .{ .index = idx, .text = alloc.dupe(u8, e) catch &.{} }) catch {};
    }
    var cmds: std.ArrayList(AccessPlanItemRow) = .empty;
    for (plan.commands, 0..) |c, idx| {
        cmds.append(alloc, .{ .index = idx, .text = alloc.dupe(u8, singleLinePreview(c, 220)) catch &.{} }) catch {};
    }
    var warns: std.ArrayList(AccessPlanItemRow) = .empty;
    for (plan.warnings, 0..) |w, idx| {
        warns.append(alloc, .{ .index = idx, .text = alloc.dupe(u8, w) catch &.{} }) catch {};
    }

    model.access_plan_effect_rows_data = effects.toOwnedSlice(alloc) catch &.{};
    model.access_plan_command_rows_data = cmds.toOwnedSlice(alloc) catch &.{};
    model.access_plan_warning_rows_data = warns.toOwnedSlice(alloc) catch &.{};
    model.access_pending_plan = plan;
    model.access_error_len = 0;
    refreshShell(model);
}

fn planAccessOnboard(model: *Model) void {
    const username = std.mem.trim(u8, model.access_username_buf.text(), " \t\r\n");
    const pubkey_src = if (std.mem.trim(u8, model.access_pubkey_buf.text(), " \t\r\n").len > 0)
        std.mem.trim(u8, model.access_pubkey_buf.text(), " \t\r\n")
    else
        std.mem.trim(u8, model.keys_pubkey_buf.text(), " \t\r\n");
    if (username.len == 0) {
        copyIntoBuf(&model.access_error_buf, &model.access_error_len, "Enter a username to onboard");
        return;
    }
    if (pubkey_src.len == 0) {
        copyIntoBuf(&model.access_error_buf, &model.access_error_len, "Enter or generate a public key for onboarding");
        return;
    }
    const alloc = std.heap.page_allocator;
    const plan = ops_security.buildOnboardPlan(
        alloc,
        username,
        pubkey_src,
        model.access_readonly_sftp,
        "internal-sftp -R",
        model.access_create_user,
    ) catch |err| {
        const msg = switch (err) {
            error.InvalidUser => "Username contains invalid characters",
            error.InvalidKey => "Public key format is invalid",
            else => "Could not build onboarding plan",
        };
        copyIntoBuf(&model.access_error_buf, &model.access_error_len, msg);
        return;
    };
    setAccessPendingPlan(model, plan);
}

fn planAccessOffboard(model: *Model) void {
    const username = std.mem.trim(u8, model.access_username_buf.text(), " \t\r\n");
    const fp = std.mem.trim(u8, model.access_offboard_fp_buf.text(), " \t\r\n");
    if (username.len == 0) {
        copyIntoBuf(&model.access_error_buf, &model.access_error_len, "Enter a username to offboard");
        return;
    }
    if (fp.len == 0) {
        copyIntoBuf(&model.access_error_buf, &model.access_error_len, "Enter the SHA256:... key fingerprint to revoke");
        return;
    }
    const alloc = std.heap.page_allocator;
    const plan = ops_security.buildOffboardPlan(alloc, username, fp, model.access_lock_account) catch |err| {
        const msg = switch (err) {
            error.InvalidUser => "Username is invalid",
            error.InvalidFingerprint => "Fingerprint must be a valid SHA256:... digest",
            else => "Could not build offboarding plan",
        };
        copyIntoBuf(&model.access_error_buf, &model.access_error_len, msg);
        return;
    };
    setAccessPendingPlan(model, plan);
}

fn planAccessHarden(model: *Model) void {
    var rules_buf: [4]ops_security.HardeningRule = undefined;
    var count: usize = 0;
    if (model.access_harden_password) {
        rules_buf[count] = .disable_password_auth;
        count += 1;
    }
    if (model.access_harden_root) {
        rules_buf[count] = .disable_root_password;
        count += 1;
    }
    if (model.access_harden_max_tries) {
        rules_buf[count] = .set_max_auth_tries;
        count += 1;
    }
    if (count == 0) {
        copyIntoBuf(&model.access_error_buf, &model.access_error_len, "Enable at least one SSHD hardening rule");
        return;
    }
    const alloc = std.heap.page_allocator;
    const plan = ops_security.buildPolicyHardeningPlan(alloc, rules_buf[0..count], "99-oars-hardening") catch {
        copyIntoBuf(&model.access_error_buf, &model.access_error_len, "Could not build SSHD hardening plan");
        return;
    };
    setAccessPendingPlan(model, plan);
}

fn dispatchNextAccessPlanStep(model: *Model, step_idx: usize) void {
    const plan = &(model.access_pending_plan orelse {
        model.access_applying = false;
        return;
    });
    if (step_idx >= plan.commands.len) {
        const tab_idx = findTabByPaneId(model, model.access_plan_pane_id);
        const srv_id = if (tab_idx) |i| model.tabs[i].server_id else model.selected;
        var audit_type_buf: [48]u8 = undefined;
        const audit_type = std.fmt.bufPrint(&audit_type_buf, "access.{s}", .{plan.kind.jsonName()}) catch "access.apply";
        recordAuditEvent(model, audit_type, srv_id, plan.target_user, "ok", plan.summary);
        clearAccessPendingPlan(model);
        copyIntoBuf(&model.access_status_buf, &model.access_status_len, "Reviewed access plan applied cleanly");
        showToast(model, "Access plan applied");
        return;
    }

    const tab_idx = findTabByPaneId(model, model.access_plan_pane_id) orelse {
        model.access_applying = false;
        copyIntoBuf(&model.access_error_buf, &model.access_error_len, "Connection closed while applying access plan");
        return;
    };
    const conn = model.tabs[tab_idx].session.connection orelse {
        model.access_applying = false;
        copyIntoBuf(&model.access_error_buf, &model.access_error_len, "Connection closed while applying access plan");
        return;
    };

    var id_buf: [32]u8 = undefined;
    const item_id = std.fmt.bufPrint(&id_buf, "plan_step:{d}", .{step_idx}) catch "plan_step:0";
    _ = conn.sendOpsCmd(.access_op, item_id, plan.commands[step_idx], 64 * 1024) catch {
        model.access_applying = false;
        copyIntoBuf(&model.access_error_buf, &model.access_error_len, "Failed to dispatch access plan step");
        return;
    };
    model.access_plan_step_index = step_idx;
    var st_buf: [160]u8 = undefined;
    const st = std.fmt.bufPrint(&st_buf, "Applying access step {d}/{d}...", .{ step_idx + 1, plan.commands.len }) catch "Applying access plan...";
    copyIntoBuf(&model.access_status_buf, &model.access_status_len, st);
}

fn applyAccessPendingPlan(model: *Model) void {
    if (model.access_pending_plan == null) return;
    const tab_idx = resolveSecurityConnectionTab(model, 0) orelse {
        copyIntoBuf(&model.access_error_buf, &model.access_error_len, "Connect to a server first to apply access plan");
        showToast(model, "Connect to a server first");
        return;
    };
    model.access_applying = true;
    model.access_plan_pane_id = model.tabs[tab_idx].session.terminal_key;
    dispatchNextAccessPlanStep(model, 0);
    refreshShell(model);
}

fn handleAccessOpResponse(model: *Model, tab_index: usize, resp: *const OpsCmdResponse) void {
    const server_id = model.tabs[tab_index].server_id;
    const srv = findServer(model, server_id);
    if (std.mem.eql(u8, resp.item_id, "probe")) {
        model.access_auditing = false;
        if (!resp.ok) {
            const msg = if (resp.error_text.len > 0) resp.error_text else "Access audit failed";
            copyIntoBuf(&model.access_error_buf, &model.access_error_len, msg);
            showToast(model, msg);
            return;
        }
        parseAndApplyAccessAudit(model, if (srv.user.len > 0) srv.user else "root", resp.output);
        recordAuditEvent(model, "access.audit", server_id, "", "ok", model.access_status_text());
        showToast(model, "Access & SSHD audit complete");
        return;
    }

    if (std.mem.startsWith(u8, resp.item_id, "plan_step:")) {
        const idx = std.fmt.parseInt(usize, resp.item_id["plan_step:".len..], 10) catch model.access_plan_step_index;
        const snippet = singleLinePreview(if (resp.output.len > 0) resp.output else resp.error_text, 160);
        recordHistoryCommand(model, .{
            .server_id = server_id,
            .kind = "access",
            .command = resp.item_id,
            .exit = if (resp.ok) resp.exit_code else null,
            .output_snippet = snippet,
        });
        if (resp.ok and resp.exit_code == 0) {
            dispatchNextAccessPlanStep(model, idx + 1);
        } else {
            model.access_applying = false;
            const err_msg = if (resp.error_text.len > 0) resp.error_text else if (snippet.len > 0) snippet else "Access plan step failed";
            copyIntoBuf(&model.access_error_buf, &model.access_error_len, err_msg);
            recordAuditEvent(model, "access.apply", server_id, resp.item_id, "error", err_msg);
            showToast(model, err_msg);
        }
    }
}

fn exportAccessMap(model: *Model, as_json: bool) void {
    const dir = effectiveSecurityDir();
    if (dir.len == 0) {
        showToast(model, "Data directory unavailable for export");
        return;
    }
    const alloc = std.heap.page_allocator;
    var fallback_io = std.Io.Threaded.init(alloc, .{});
    defer fallback_io.deinit();
    const io = if (security_io_ready or history_io_ready or automation_io_ready) app_io else fallback_io.io();

    const srv = if (model.selected.len > 0) findServer(model, model.selected) else if (model.servers.len > 0) &model.servers[0] else &empty_server;
    var server_scans = alloc.alloc(accessmod.ServerScan, 1) catch return;
    server_scans[0] = .{
        .server_id = alloc.dupe(u8, if (srv.id.len > 0) srv.id else "local") catch &.{},
        .name = alloc.dupe(u8, srv.name) catch &.{},
        .host = alloc.dupe(u8, srv.host) catch &.{},
        .phase = .done,
        .done = true,
        .coverage = alloc.dupe(u8, accessmod.coverage_complete) catch null,
    };
    if (model.access_users_report) |*rep| {
        for (rep.users) |u| {
            server_scans[0].accounts.append(alloc, .{
                .user = alloc.dupe(u8, u.name) catch &.{},
                .home = alloc.dupe(u8, u.home) catch &.{},
                .uid = u.uid,
                .read = true,
                .sudo = alloc.dupe(u8, u.sudo) catch null,
            }) catch {};
        }
    }
    if (model.keys_view_data) |*kv| {
        const key_user = if (srv.user.len > 0) srv.user else "root";
        for (kv.keys) |k| {
            if (!k.parsed) continue;
            server_scans[0].grants.append(alloc, .{
                .fingerprint = alloc.dupe(u8, k.fingerprint_sha256) catch &.{},
                .user = alloc.dupe(u8, key_user) catch &.{},
                .sudo = alloc.dupe(u8, accessmod.sudo_unknown) catch &.{},
                .comment = alloc.dupe(u8, k.comment) catch &.{},
                .line_hash = alloc.dupe(u8, k.line_hash) catch &.{},
                .source_path = alloc.dupe(u8, kv.source_path) catch &.{},
                .file_sha256 = alloc.dupe(u8, kv.file_sha256) catch &.{},
                .options = alloc.dupe(u8, k.options) catch &.{},
            }) catch {};
        }
    }

    var scan = accessmod.Scan{
        .id = alloc.dupe(u8, "native-export") catch &.{},
        .servers = server_scans,
    };
    defer scan.deinit(alloc);

    var map = ops_security.buildAccessMap(alloc, &.{&scan}, &.{}) catch {
        showToast(model, "Failed to build access map");
        return;
    };
    defer map.deinit(alloc);

    const payload = (if (as_json)
        ops_security.exportAccessJson(alloc, &map)
    else
        ops_security.exportAccessCsv(alloc, &map)) catch {
        showToast(model, "Failed to serialize access map");
        return;
    };
    defer alloc.free(payload);

    var exports_dir_buf: [1280]u8 = undefined;
    const exports_dir = std.fmt.bufPrint(&exports_dir_buf, "{s}/exports", .{dir}) catch return;
    std.Io.Dir.cwd().createDirPath(io, exports_dir) catch {};

    const ts_sec: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s));
    const ext = if (as_json) "json" else "csv";
    var path_buf: [2048]u8 = undefined;
    const out_path = std.fmt.bufPrint(&path_buf, "{s}/access-map-{d}.{s}", .{ exports_dir, ts_sec, ext }) catch return;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = payload }) catch {
        showToast(model, "Failed to write access map export");
        return;
    };

    recordAuditEvent(model, "access.export", if (srv.id.len > 0) srv.id else "fleet", out_path, "ok", ext);
    var msg_buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "Exported access map to {s}", .{out_path}) catch "Exported access map";
    showToast(model, msg);
}

// --- Backups (10) ----------------------------------------------------------

fn ensureBackupRestoreDir(model: *Model) void {
    if (model.backup_restore_dir.text().len == 0) {
        model.backup_restore_dir.set("/tmp/oars-restore");
    }
}

fn selectedBackupId(model: *const Model) []const u8 {
    return model.selected_backup_id_buf[0..model.selected_backup_id_len];
}

fn findSelectedBackupJob(model: *const Model) ?*const backupmod.Job {
    const sel = selectedBackupId(model);
    if (sel.len > 0) {
        for (model.backup_jobs_list) |*job| {
            if (std.mem.eql(u8, job.id, sel)) return job;
        }
    }
    if (model.backup_jobs_list.len > 0) return &model.backup_jobs_list[0];
    return null;
}

fn backupProviderLabel(provider: []const u8) []const u8 {
    if (std.mem.eql(u8, provider, "aws")) return "S3";
    if (std.mem.eql(u8, provider, "b2_s3")) return "B2";
    if (std.mem.eql(u8, provider, "r2")) return "SFTP / R2";
    if (std.mem.eql(u8, provider, "minio")) return "Local / MinIO";
    return provider;
}

fn backupProviderCode(provider: []const u8) u8 {
    if (std.mem.eql(u8, provider, "b2_s3")) return 1;
    if (std.mem.eql(u8, provider, "r2")) return 2;
    if (std.mem.eql(u8, provider, "minio")) return 3;
    return 0;
}

fn backupScheduleLabel(sched: backupmod.Schedule) []const u8 {
    if (std.mem.eql(u8, sched.mode, "manual") or !sched.enabled) return "Manual";
    if (std.mem.eql(u8, sched.mode, "interval")) {
        if (std.mem.eql(u8, sched.unit, "days") and sched.every == 7) return "Weekly";
        if (std.mem.eql(u8, sched.unit, "hours") and sched.every == 24) return "Daily";
        return "Scheduled";
    }
    return "Custom cron";
}

fn backupScheduleCode(sched: backupmod.Schedule) u8 {
    if (std.mem.eql(u8, sched.mode, "interval") and sched.enabled) {
        if (std.mem.eql(u8, sched.unit, "days") and sched.every == 7) return 2;
        return 1;
    }
    return 0;
}

fn syncSelectedBackupMeta(model: *Model) void {
    const job = findSelectedBackupJob(model) orelse {
        model.selected_backup_id_len = 0;
        model.selected_backup_meta_len = 0;
        return;
    };
    copyIntoBuf(&model.selected_backup_id_buf, &model.selected_backup_id_len, job.id);
    var meta_buf: [256]u8 = undefined;
    const srv_name = resolveServerLabel(model, job.server_id);
    const meta = std.fmt.bufPrint(&meta_buf, "{s} · {s} -> {s}:{s} · {s}", .{
        srv_name,
        job.source_path,
        backupProviderLabel(job.destination.provider),
        job.destination.bucket,
        backupScheduleLabel(job.schedule),
    }) catch job.source_path;
    copyIntoBuf(&model.selected_backup_meta_buf, &model.selected_backup_meta_len, meta);
}

pub fn reloadBackupJobs(model: *Model) void {
    const alloc = std.heap.page_allocator;
    clearBackupJobRows(model);
    clearBackupJobsList(model);

    const path = effectiveBackupJobsPath();
    if (path.len > 0 and (security_io_ready or history_io_ready or automation_io_ready)) {
        const server_filter: ?[]const u8 = if (model.has_active_tab() and model.route == .backups and model.selected.len > 0)
            model.selected
        else
            null;
        model.backup_jobs_list = ops_security.listBackupJobs(alloc, app_io, path, server_filter) catch &.{};
    }

    if (findSelectedBackupJob(model)) |job| {
        copyIntoBuf(&model.selected_backup_id_buf, &model.selected_backup_id_len, job.id);
    } else {
        model.selected_backup_id_len = 0;
    }

    var rows: std.ArrayList(BackupJobViewRow) = .empty;
    for (model.backup_jobs_list, 0..) |job, idx| {
        var dest_buf: [256]u8 = undefined;
        const dest_text = if (job.destination.prefix.len > 0)
            (std.fmt.bufPrint(&dest_buf, "{s}/{s}", .{ job.destination.bucket, job.destination.prefix }) catch job.destination.bucket)
        else
            job.destination.bucket;
        rows.append(alloc, .{
            .index = idx,
            .id = alloc.dupe(u8, job.id) catch &.{},
            .server_id = alloc.dupe(u8, job.server_id) catch &.{},
            .server_name = alloc.dupe(u8, resolveServerLabel(model, job.server_id)) catch &.{},
            .name = alloc.dupe(u8, job.name) catch &.{},
            .source_path = alloc.dupe(u8, job.source_path) catch &.{},
            .provider_label = alloc.dupe(u8, backupProviderLabel(job.destination.provider)) catch &.{},
            .destination_text = alloc.dupe(u8, dest_text) catch &.{},
            .schedule_label = alloc.dupe(u8, backupScheduleLabel(job.schedule)) catch &.{},
            .transfer_label = alloc.dupe(u8, job.transfer.jsonName()) catch &.{},
            .selected = std.mem.eql(u8, job.id, selectedBackupId(model)),
        }) catch {};
    }
    model.backup_job_rows_data = rows.toOwnedSlice(alloc) catch &.{};
    syncSelectedBackupMeta(model);
}

fn resetBackupEditor(model: *Model) void {
    model.backup_editor_open = false;
    model.backup_editor_confirm_delete = false;
    model.backup_editor_id_len = 0;
    model.backup_editor_server_id_len = 0;
    model.backup_editor_revision = 0;
    model.backup_editor_provider = 0;
    model.backup_editor_schedule = 0;
    model.backup_editor_name.clear();
    model.backup_editor_source.clear();
    model.backup_editor_bucket.clear();
    model.backup_editor_endpoint.clear();
    model.backup_editor_error_len = 0;
}

fn openNewBackupEditor(model: *Model) void {
    closeWorkspaceMenus(model);
    model.palette_open = false;
    resetBackupEditor(model);
    const sid = if (model.selected.len > 0) model.selected else if (model.servers.len > 0) model.servers[0].id else "local";
    copyIntoBuf(&model.backup_editor_server_id_buf, &model.backup_editor_server_id_len, sid);
    model.backup_editor_source.set("/var/backups");
    model.backup_editor_open = true;
}

fn openEditBackupEditor(model: *Model) void {
    const job = findSelectedBackupJob(model) orelse {
        showToast(model, "Select a backup job first");
        return;
    };
    closeWorkspaceMenus(model);
    model.palette_open = false;
    resetBackupEditor(model);
    copyIntoBuf(&model.backup_editor_id_buf, &model.backup_editor_id_len, job.id);
    copyIntoBuf(&model.backup_editor_server_id_buf, &model.backup_editor_server_id_len, job.server_id);
    model.backup_editor_revision = job.revision;
    model.backup_editor_provider = backupProviderCode(job.destination.provider);
    model.backup_editor_schedule = backupScheduleCode(job.schedule);
    model.backup_editor_name.set(job.name);
    model.backup_editor_source.set(job.source_path);
    model.backup_editor_bucket.set(job.destination.bucket);
    model.backup_editor_endpoint.set(job.destination.endpoint);
    model.backup_editor_open = true;
}

fn saveBackupFromEditor(model: *Model) void {
    const jobs_path = effectiveBackupJobsPath();
    if (jobs_path.len == 0 or (!security_io_ready and !history_io_ready and !automation_io_ready)) {
        copyIntoBuf(&model.backup_editor_error_buf, &model.backup_editor_error_len, "Backup store is not initialized");
        return;
    }
    const name = std.mem.trim(u8, model.backup_editor_name.text(), " \t\r\n");
    const source = std.mem.trim(u8, model.backup_editor_source.text(), " \t\r\n");
    const bucket = std.mem.trim(u8, model.backup_editor_bucket.text(), " \t\r\n");
    const endpoint_raw = std.mem.trim(u8, model.backup_editor_endpoint.text(), " \t\r\n");

    const provider_name: []const u8 = switch (model.backup_editor_provider) {
        1 => "b2_s3",
        2 => "r2",
        3 => "minio",
        else => "aws",
    };
    const default_endpoint: []const u8 = switch (model.backup_editor_provider) {
        1 => "https://s3.us-west-004.backblazeb2.com",
        2 => "https://account.r2.cloudflarestorage.com",
        3 => "http://127.0.0.1:9000",
        else => "",
    };
    const endpoint = if (endpoint_raw.len > 0) endpoint_raw else default_endpoint;
    const region: []const u8 = if (model.backup_editor_provider == 0) "us-east-1" else "";

    const schedule: backupmod.Schedule = switch (model.backup_editor_schedule) {
        1 => .{ .mode = "interval", .enabled = true, .every = 24, .unit = "hours", .anchor_epoch_sec = 1700000000 },
        2 => .{ .mode = "interval", .enabled = true, .every = 7, .unit = "days", .anchor_epoch_sec = 1700000000 },
        else => .{ .mode = "manual", .enabled = false },
    };

    const server_id = if (model.backup_editor_server_id_len > 0)
        model.backup_editor_server_id_buf[0..model.backup_editor_server_id_len]
    else if (model.selected.len > 0)
        model.selected
    else if (model.servers.len > 0)
        model.servers[0].id
    else
        "local";

    const edit_id: ?[]const u8 = if (model.backup_editor_id_len > 0) model.backup_editor_id_buf[0..model.backup_editor_id_len] else null;
    const expected_rev: ?u64 = if (edit_id != null and model.backup_editor_revision > 0) model.backup_editor_revision else null;

    var saved = ops_security.saveBackupJob(std.heap.page_allocator, app_io, jobs_path, .{
        .id = edit_id,
        .server_id = server_id,
        .name = name,
        .source_path = source,
        .destination = .{
            .type = "s3",
            .provider = provider_name,
            .bucket = bucket,
            .endpoint = endpoint,
            .region = region,
        },
        .transfer = "copy",
        .schedule = schedule,
    }, expected_rev, securityNowNs()) catch |err| {
        const msg = switch (err) {
            error.MissingName, error.InvalidName => "Enter a valid backup job name",
            error.MissingSource, error.InvalidSource => "Source path must be an absolute path starting with '/'",
            error.InvalidBucket => "Enter a valid bucket or destination name (no spaces or slashes)",
            error.InvalidEndpoint => "Endpoint must start with https:// (or http:// for Local/MinIO)",
            error.RevConflict => "Backup job was modified concurrently; reload and retry",
            else => "Failed to save backup job",
        };
        copyIntoBuf(&model.backup_editor_error_buf, &model.backup_editor_error_len, msg);
        return;
    };
    defer saved.deinit(std.heap.page_allocator);

    copyIntoBuf(&model.selected_backup_id_buf, &model.selected_backup_id_len, saved.id);
    recordAuditEvent(model, "backup.save_job", server_id, source, "ok", saved.name);
    resetBackupEditor(model);
    reloadBackupJobs(model);
    model.status_line = "Backup job saved";
    showToast(model, "Backup job saved");
    refreshShell(model);
}

fn deleteBackupFromEditor(model: *Model, confirm: bool) void {
    if (model.backup_editor_id_len == 0) return;
    if (!confirm) {
        model.backup_editor_confirm_delete = true;
        return;
    }
    const jobs_path = effectiveBackupJobsPath();
    if (jobs_path.len == 0) return;
    const id = model.backup_editor_id_buf[0..model.backup_editor_id_len];
    const rev: ?u64 = if (model.backup_editor_revision > 0) model.backup_editor_revision else null;
    _ = ops_security.deleteBackupJob(std.heap.page_allocator, app_io, jobs_path, id, rev) catch {
        copyIntoBuf(&model.backup_editor_error_buf, &model.backup_editor_error_len, "Failed to delete backup job");
        return;
    };
    recordAuditEvent(model, "backup.delete_job", id, "", "ok", "Deleted backup job");
    if (std.mem.eql(u8, selectedBackupId(model), id)) model.selected_backup_id_len = 0;
    resetBackupEditor(model);
    reloadBackupJobs(model);
    model.status_line = "Backup job deleted";
    showToast(model, "Backup job deleted");
    refreshShell(model);
}

fn startBackupProbe(model: *Model, pane_id: u64) void {
    const tab_idx = resolveSecurityConnectionTab(model, pane_id) orelse {
        copyIntoBuf(&model.backup_error_buf, &model.backup_error_len, "Connect to a server first to probe rclone");
        showToast(model, "Connect to a server first");
        return;
    };
    const conn = model.tabs[tab_idx].session.connection orelse return;
    const alloc = std.heap.page_allocator;
    const cmd = ops_security.buildRcloneProbeCommand(alloc) catch return;
    defer alloc.free(cmd);

    _ = conn.sendOpsCmd(.backup_op, "probe", cmd, 64 * 1024) catch |err| {
        const msg = if (err == error.Busy) "Another remote command is already running" else "Cannot start rclone probe";
        copyIntoBuf(&model.backup_error_buf, &model.backup_error_len, msg);
        showToast(model, msg);
        return;
    };
    model.backup_running = true;
    model.backup_error_len = 0;
    copyIntoBuf(&model.backup_probe_status_buf, &model.backup_probe_status_len, "Probing remote rclone, crontab, and config...");
    refreshShell(model);
}

fn dispatchBackupJobOp(model: *Model, op: enum { run, verify, restore }) void {
    const job = findSelectedBackupJob(model) orelse {
        showToast(model, "Select or create a backup job first");
        return;
    };
    const tab_idx = findConnectedTabForServer(model, job.server_id) orelse resolveSecurityConnectionTab(model, 0) orelse {
        copyIntoBuf(&model.backup_error_buf, &model.backup_error_len, "Connect to the target server before running backup actions");
        showToast(model, "Connect to the server first");
        return;
    };
    const conn = model.tabs[tab_idx].session.connection orelse return;
    const alloc = std.heap.page_allocator;

    var plan = switch (op) {
        .run => ops_security.buildRcloneRunCommand(alloc, job, null, false),
        .verify => ops_security.buildRcloneVerifyCommand(alloc, job, null),
        .restore => blk: {
            ensureBackupRestoreDir(model);
            const rdir = std.mem.trim(u8, model.backup_restore_dir.text(), " \t\r\n");
            break :blk ops_security.buildRcloneRestoreCommand(alloc, job, rdir, null, false);
        },
    } catch |err| {
        const msg = if (err == error.InvalidRestoreDir) "Restore directory must be an absolute path starting with '/'" else "Failed to build rclone command";
        copyIntoBuf(&model.backup_error_buf, &model.backup_error_len, msg);
        showToast(model, msg);
        return;
    };
    defer plan.deinit(alloc);

    const item_id = switch (op) {
        .run => "run",
        .verify => "verify",
        .restore => "restore",
    };
    _ = conn.sendOpsCmd(.backup_op, item_id, plan.command, 256 * 1024) catch |err| {
        const msg = if (err == error.Busy) "Another remote command is already running" else "Cannot start backup operation";
        copyIntoBuf(&model.backup_error_buf, &model.backup_error_len, msg);
        showToast(model, msg);
        return;
    };
    model.backup_running = true;
    model.backup_error_len = 0;
    model.backup_output_len = 0;
    model.backup_progress_percent = 0;
    copyIntoBuf(&model.backup_progress_status_buf, &model.backup_progress_status_len, plan.description);
    refreshShell(model);
}

fn handleBackupOpResponse(model: *Model, tab_index: usize, resp: *const OpsCmdResponse) void {
    const server_id = model.tabs[tab_index].server_id;
    const alloc = std.heap.page_allocator;
    model.backup_running = false;

    if (std.mem.eql(u8, resp.item_id, "probe")) {
        if (!resp.ok) {
            const err_msg = if (resp.error_text.len > 0) resp.error_text else "rclone probe failed";
            copyIntoBuf(&model.backup_error_buf, &model.backup_error_len, err_msg);
            showToast(model, err_msg);
            return;
        }
        const rclone_sec = singleLinePreview(extractSection(resp.output, "%BEGIN_RCLONE%", "%BEGIN_CRON%"), 80);
        const conf_sec = singleLinePreview(extractSection(resp.output, "%BEGIN_CONF%", null), 32);
        var st_buf: [192]u8 = undefined;
        const st = std.fmt.bufPrint(&st_buf, "rclone: {s} · config: {s}", .{
            if (rclone_sec.len > 0) rclone_sec else "missing",
            if (conf_sec.len > 0) conf_sec else "ABSENT",
        }) catch "Probe complete";
        copyIntoBuf(&model.backup_probe_status_buf, &model.backup_probe_status_len, st);
        model.backup_error_len = 0;
        recordAuditEvent(model, "backup.probe", server_id, "", "ok", st);
        showToast(model, "rclone probe complete");
        return;
    }

    copyIntoBuf(&model.backup_output_buf, &model.backup_output_len, resp.output);
    var prog = ops_security.parseRcloneProgress(alloc, resp.output) catch null;
    defer if (prog) |*p| p.deinit(alloc);

    if (prog) |*p| {
        model.backup_progress_percent = p.percent;
        copyIntoBuf(&model.backup_progress_status_buf, &model.backup_progress_status_len, p.status_text);
        if (p.has_error) {
            copyIntoBuf(&model.backup_error_buf, &model.backup_error_len, p.last_error);
        } else {
            model.backup_error_len = 0;
        }
    } else if (!resp.ok or resp.exit_code != 0) {
        const err_msg = if (resp.error_text.len > 0) resp.error_text else "Backup operation failed";
        copyIntoBuf(&model.backup_error_buf, &model.backup_error_len, err_msg);
        copyIntoBuf(&model.backup_progress_status_buf, &model.backup_progress_status_len, "Failed");
    } else {
        model.backup_progress_percent = 100;
        copyIntoBuf(&model.backup_progress_status_buf, &model.backup_progress_status_len, "Completed");
        model.backup_error_len = 0;
    }

    var audit_type_buf: [48]u8 = undefined;
    const audit_type = std.fmt.bufPrint(&audit_type_buf, "backup.{s}", .{resp.item_id}) catch "backup.op";
    const ok = resp.ok and resp.exit_code == 0 and (prog == null or !prog.?.has_error);
    recordHistoryCommand(model, .{
        .server_id = server_id,
        .kind = "backup",
        .command = audit_type,
        .exit = if (resp.ok) resp.exit_code else null,
        .output_snippet = model.backup_progress_status_text(),
    });
    recordAuditEvent(model, audit_type, server_id, model.selected_backup_name(), if (ok) "ok" else "error", model.backup_progress_status_text());
    showToast(model, if (ok) "Backup operation completed" else "Backup operation finished with errors");
}

// --- Vault Encrypted Export/Import (17) ------------------------------------

fn ensureVaultDefaultPath(model: *Model) void {
    if (model.vault_path_buf.text().len > 0) return;
    const dir = effectiveSecurityDir();
    if (dir.len > 0) {
        var buf: [512]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "{s}/oars-backup.oarsvault", .{dir}) catch "/tmp/oars-backup.oarsvault";
        model.vault_path_buf.set(p);
    } else {
        model.vault_path_buf.set("/tmp/oars-backup.oarsvault");
    }
}

fn exportEncryptedVaultNow(model: *Model) void {
    ensureVaultDefaultPath(model);
    const dir = effectiveSecurityDir();
    if (dir.len == 0) {
        copyIntoBuf(&model.vault_error_buf, &model.vault_error_len, "Data directory is not initialized");
        return;
    }
    const vault_path = std.mem.trim(u8, model.vault_path_buf.text(), " \t\r\n");
    const password = model.vault_password_buf.text();
    if (vault_path.len == 0) {
        copyIntoBuf(&model.vault_error_buf, &model.vault_error_len, "Enter a destination .oarsvault path");
        return;
    }

    const alloc = std.heap.page_allocator;
    var fallback_io = std.Io.Threaded.init(alloc, .{});
    defer fallback_io.deinit();
    const io = if (security_io_ready or history_io_ready or automation_io_ready) app_io else fallback_io.io();

    var sections = ops_security.defaultConfigSections(alloc, dir) catch {
        copyIntoBuf(&model.vault_error_buf, &model.vault_error_len, "Failed to resolve config sections");
        return;
    };
    defer sections.deinit(alloc);

    const summary = ops_security.exportEncryptedVault(io, alloc, sections.items, vault_path, password) catch |err| {
        const msg = switch (err) {
            error.PasswordTooShort => "Vault password must be at least 12 characters",
            error.WriteFailed => "Failed to write encrypted vault file",
            else => "Encrypted vault export failed",
        };
        copyIntoBuf(&model.vault_error_buf, &model.vault_error_len, msg);
        showToast(model, msg);
        return;
    };

    model.vault_error_len = 0;
    var st_buf: [256]u8 = undefined;
    const st = std.fmt.bufPrint(&st_buf, "Exported {d} sections ({d} records) to encrypted vault (OS credentials excluded)", .{
        summary.section_count,
        summary.total_records,
    }) catch "Encrypted vault exported";
    copyIntoBuf(&model.vault_status_buf, &model.vault_status_len, st);
    recordAuditEvent(model, "vault.export", "workspace", vault_path, "ok", st);
    showToast(model, "Encrypted vault exported");
}

fn previewVaultImportNow(model: *Model) void {
    ensureVaultDefaultPath(model);
    const dir = effectiveSecurityDir();
    if (dir.len == 0) {
        copyIntoBuf(&model.vault_error_buf, &model.vault_error_len, "Data directory is not initialized");
        return;
    }
    const vault_path = std.mem.trim(u8, model.vault_path_buf.text(), " \t\r\n");
    const password = model.vault_password_buf.text();
    if (vault_path.len == 0 or password.len == 0) {
        copyIntoBuf(&model.vault_error_buf, &model.vault_error_len, "Enter vault file path and password");
        return;
    }

    const alloc = std.heap.page_allocator;
    var fallback_io = std.Io.Threaded.init(alloc, .{});
    defer fallback_io.deinit();
    const io = if (security_io_ready or history_io_ready or automation_io_ready) app_io else fallback_io.io();

    var sections = ops_security.defaultConfigSections(alloc, dir) catch return;
    defer sections.deinit(alloc);

    clearVaultPreview(model);
    const preview = ops_security.previewEncryptedVaultImport(io, alloc, vault_path, password, sections.items) catch |err| {
        const msg = switch (err) {
            error.AuthFailed => "Decryption failed: wrong password or tampered vault file",
            error.FileMissing => "Vault file not found at specified path",
            error.NotAVault => "File is not a valid .oarsvault archive",
            else => "Failed to preview vault import",
        };
        copyIntoBuf(&model.vault_error_buf, &model.vault_error_len, msg);
        showToast(model, msg);
        return;
    };

    var rows: std.ArrayList(VaultSectionPreviewRow) = .empty;
    for (preview.preview.reports.items, 0..) |*rep, idx| {
        var sum_buf: [160]u8 = undefined;
        const sum_str = std.fmt.bufPrint(&sum_buf, "{d} incoming · {d} new · {d} updated · {d} conflicts", .{
            rep.incoming,
            rep.new,
            rep.updated,
            rep.conflicts.items.len,
        }) catch "";
        rows.append(alloc, .{
            .index = idx,
            .name = alloc.dupe(u8, rep.name) catch &.{},
            .summary_text = alloc.dupe(u8, sum_str) catch &.{},
            .has_conflicts = rep.conflicts.items.len > 0,
        }) catch {};
    }
    model.vault_preview_rows_data = rows.toOwnedSlice(alloc) catch &.{};
    model.vault_import_preview = preview;
    model.vault_error_len = 0;

    var st_buf: [256]u8 = undefined;
    const st = std.fmt.bufPrint(&st_buf, "Preview ready: {d} sections authenticated. Review counts and click Apply import.", .{
        model.vault_preview_rows_data.len,
    }) catch "Vault preview ready";
    copyIntoBuf(&model.vault_status_buf, &model.vault_status_len, st);
    showToast(model, "Vault import preview ready");
}

fn applyVaultImportNow(model: *Model) void {
    const dir = effectiveSecurityDir();
    if (dir.len == 0) return;
    const preview = &(model.vault_import_preview orelse {
        copyIntoBuf(&model.vault_error_buf, &model.vault_error_len, "Preview an encrypted vault before applying import");
        return;
    });

    const alloc = std.heap.page_allocator;
    var fallback_io = std.Io.Threaded.init(alloc, .{});
    defer fallback_io.deinit();
    const io = if (security_io_ready or history_io_ready or automation_io_ready) app_io else fallback_io.io();

    var sections = ops_security.defaultConfigSections(alloc, dir) catch return;
    defer sections.deinit(alloc);

    var res = ops_security.applyVaultImport(io, alloc, preview, sections.items, .{}) catch |err| {
        var err_buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "Vault import failed ({s})", .{@errorName(err)}) catch "Vault import failed";
        copyIntoBuf(&model.vault_error_buf, &model.vault_error_len, msg);
        showToast(model, msg);
        return;
    };
    defer res.deinit(alloc);

    const applied_notes = res.notes.items.len;
    clearVaultPreview(model);
    model.vault_password_buf.clear();
    model.vault_error_len = 0;

    reloadProfiles(model);
    reloadScripts(model);
    reloadDeployProfiles(model);
    reloadBackupJobs(model);

    var st_buf: [256]u8 = undefined;
    const st = std.fmt.bufPrint(&st_buf, "Vault import applied ({d} store updates). Stores reloaded.", .{applied_notes}) catch "Vault import applied";
    copyIntoBuf(&model.vault_status_buf, &model.vault_status_len, st);
    recordAuditEvent(model, "vault.import", "workspace", model.vault_path_text(), "ok", st);
    showToast(model, "Vault imported and stores reloaded");
    refreshShell(model);
}

// --- Updates (20) ----------------------------------------------------------

fn checkForUpdatesNow(model: *Model) void {
    const alloc = std.heap.page_allocator;
    const channel_name: []const u8 = if (model.updates_channel_is_beta) "Beta" else "Stable";
    const feed_filename: []const u8 = if (model.updates_channel_is_beta) "release-feed-beta.json" else "release-feed.json";

    var owned_feed: ?[]u8 = null;
    defer if (owned_feed) |f| alloc.free(f);

    const dir = effectiveSecurityDir();
    if (dir.len > 0 and (security_io_ready or history_io_ready or automation_io_ready)) {
        var pbuf: [1280]u8 = undefined;
        if (std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ dir, feed_filename })) |feed_path| {
            owned_feed = std.Io.Dir.cwd().readFileAlloc(app_io, feed_path, alloc, .limited(64 * 1024)) catch null;
        } else |_| {}
    }

    const fallback_feed = "{\"schema_version\":1,\"version\":\"0.1.0\"}";
    const feed_json = owned_feed orelse fallback_feed;

    var res = ops_security.checkReleaseFeed(alloc, feed_json, ops_security.currentVersion()) catch {
        copyIntoBuf(&model.updates_status_buf, &model.updates_status_len, "Release feed payload invalid");
        showToast(model, "Release feed check failed");
        return;
    };
    defer res.deinit(alloc);

    model.updates_available = res.update_available;
    copyIntoBuf(&model.updates_latest_version_buf, &model.updates_latest_version_len, res.latest_version);

    var st_buf: [192]u8 = undefined;
    var notes_buf: [384]u8 = undefined;
    if (res.update_available) {
        const st = std.fmt.bufPrint(&st_buf, "Update available: v{s} ({s} channel)", .{ res.latest_version, channel_name }) catch "Update available";
        const notes = std.fmt.bufPrint(&notes_buf, "New {s} release v{s} is ready (current v{s}). Download from verified release channel.", .{
            channel_name,
            res.latest_version,
            res.current_version,
        }) catch "New release available.";
        copyIntoBuf(&model.updates_status_buf, &model.updates_status_len, st);
        copyIntoBuf(&model.updates_notes_buf, &model.updates_notes_len, notes);
        showToast(model, st);
    } else {
        const st = std.fmt.bufPrint(&st_buf, "You are up to date on v{s} ({s} channel)", .{ res.current_version, channel_name }) catch "Up to date";
        const notes = std.fmt.bufPrint(&notes_buf, "Checked {s} release feed (schema v1). Latest version v{s} matches installed build.", .{
            channel_name,
            res.latest_version,
        }) catch "Up to date.";
        copyIntoBuf(&model.updates_status_buf, &model.updates_status_len, st);
        copyIntoBuf(&model.updates_notes_buf, &model.updates_notes_len, notes);
        showToast(model, "Oars is up to date");
    }
    recordAuditEvent(model, "updates.check", "app", channel_name, "ok", model.updates_status_text());
}

fn formatTimestampRelative(io: std.Io, ts_ns: i64, buf: *[32]u8) []const u8 {
    if (ts_ns <= 0) return "just now";
    const now_ns: i128 = std.Io.Timestamp.now(io, .real).nanoseconds;
    const entry_ns: i128 = ts_ns;
    if (now_ns <= entry_ns) return "just now";
    const diff_sec_i128 = @divTrunc(now_ns - entry_ns, std.time.ns_per_s);
    if (diff_sec_i128 < 5) return "just now";
    const diff_sec: u64 = @intCast(diff_sec_i128);
    var age_buf: [24]u8 = undefined;
    const age = logs_ops.formatAge(diff_sec, &age_buf);
    const len = @min(age.len, buf.len);
    @memcpy(buf[0..len], age[0..len]);
    return buf[0..len];
}

fn resolveServerLabel(model: *const Model, server_id: []const u8) []const u8 {
    if (server_id.len == 0) return "workspace";
    const found = findServer(model, server_id);
    if (found.id.len > 0) return found.name;
    return server_id;
}

pub fn recordHistoryCommand(model: *Model, input: logs_ops.CommandRecordInput) void {
    if (!history_io_ready) return;
    const journal = &(history_journal orelse return);
    _ = journal.recordCommand(app_io, input) catch return;
    rebuildHistoryAndAuditViews(model);
}

pub fn recordAuditEvent(
    model: *Model,
    action_type: []const u8,
    target: []const u8,
    commands: []const u8,
    result: []const u8,
    detail: []const u8,
) void {
    if (!history_io_ready) return;
    const journal = &(history_journal orelse return);
    journal.recordAudit(app_io, .{
        .action_type = action_type,
        .target = target,
        .commands = commands,
        .result = result,
        .detail = detail,
    }) catch return;
    rebuildHistoryAndAuditViews(model);
}

pub fn rebuildHistoryAndAuditViews(model: *Model) void {
    clearHistoryViewRows(model);
    clearAuditViewRows(model);
    clearRecentActivityRows(model);

    if (!history_io_ready) return;
    const journal = &(history_journal orelse return);
    const alloc = std.heap.page_allocator;

    const scoped_server: ?[]const u8 = if (model.has_active_tab() and model.route == .history and model.selected.len > 0)
        model.selected
    else
        null;
    const query_trimmed = std.mem.trim(u8, model.history_search_buffer.text(), " \t\r\n");
    const query: ?[]const u8 = if (query_trimmed.len > 0) query_trimmed else null;

    if (journal.queryHistory(app_io, .{
        .server_id = scoped_server,
        .query = query,
        .limit = 200,
    })) |entries| {
        defer logs_ops.freeHistoryEntries(alloc, entries);
        var list: std.ArrayList(HistoryViewRow) = .empty;
        for (entries, 0..) |entry, idx| {
            var exit_buf: [24]u8 = undefined;
            const exit_str = if (entry.exit) |code|
                (std.fmt.bufPrint(&exit_buf, "exit {d}", .{code}) catch "")
            else
                "—";
            var dur_buf: [24]u8 = undefined;
            const dur_str = if (entry.duration_ms) |ms|
                (std.fmt.bufPrint(&dur_buf, "{d}ms", .{ms}) catch "")
            else
                "";
            var time_buf: [32]u8 = undefined;
            const time_str = formatTimestampRelative(app_io, entry.ts, &time_buf);

            list.append(alloc, .{
                .index = idx,
                .id = alloc.dupe(u8, entry.id) catch &.{},
                .server_id = alloc.dupe(u8, entry.server_id) catch &.{},
                .server_name = alloc.dupe(u8, resolveServerLabel(model, entry.server_id)) catch &.{},
                .kind = alloc.dupe(u8, entry.kind) catch &.{},
                .command = alloc.dupe(u8, entry.command) catch &.{},
                .output_snippet = alloc.dupe(u8, entry.output_snippet) catch &.{},
                .exit_text = alloc.dupe(u8, exit_str) catch &.{},
                .duration_text = alloc.dupe(u8, dur_str) catch &.{},
                .time_text = alloc.dupe(u8, time_str) catch &.{},
                .has_snippet = entry.output_snippet.len > 0,
                .exit_ok = if (entry.exit) |code| code == 0 else false,
                .exit_failed = if (entry.exit) |code| code != 0 else false,
                .redacted = entry.redacted,
            }) catch {};
        }
        model.history_rows_data = list.toOwnedSlice(alloc) catch &.{};
    } else |_| {}

    if (journal.queryAudit(app_io, .{
        .target = scoped_server,
        .query = query,
        .limit = 200,
    })) |entries| {
        defer logs_ops.freeAuditEntries(alloc, entries);
        var list: std.ArrayList(AuditViewRow) = .empty;
        for (entries, 0..) |entry, idx| {
            var time_buf: [32]u8 = undefined;
            const time_str = formatTimestampRelative(app_io, entry.ts, &time_buf);
            const ok = std.ascii.eqlIgnoreCase(entry.result, "ok") or std.ascii.eqlIgnoreCase(entry.result, "success");
            const failed = !ok and entry.result.len > 0;
            list.append(alloc, .{
                .index = idx,
                .id = alloc.dupe(u8, entry.id) catch &.{},
                .action_type = alloc.dupe(u8, entry.type) catch &.{},
                .target = alloc.dupe(u8, resolveServerLabel(model, entry.target)) catch &.{},
                .commands = alloc.dupe(u8, entry.commands) catch &.{},
                .result = alloc.dupe(u8, entry.result) catch &.{},
                .detail = alloc.dupe(u8, entry.detail) catch &.{},
                .time_text = alloc.dupe(u8, time_str) catch &.{},
                .has_detail = entry.detail.len > 0,
                .has_commands = entry.commands.len > 0,
                .result_ok = ok,
                .result_failed = failed,
            }) catch {};
        }
        model.audit_rows_data = list.toOwnedSlice(alloc) catch &.{};
    } else |_| {}

    // Build Overview Recent Activity rows (up to 6 most recent global audit + history items).
    var recent: std.ArrayList(RecentActivityRow) = .empty;
    if (journal.queryAudit(app_io, .{ .limit = 6 })) |audits| {
        defer logs_ops.freeAuditEntries(alloc, audits);
        for (audits) |entry| {
            if (recent.items.len >= 6) break;
            var time_buf: [32]u8 = undefined;
            const time_str = formatTimestampRelative(app_io, entry.ts, &time_buf);
            const sub = if (entry.detail.len > 0) entry.detail else resolveServerLabel(model, entry.target);
            const ok = std.ascii.eqlIgnoreCase(entry.result, "ok") or std.ascii.eqlIgnoreCase(entry.result, "success");
            recent.append(alloc, .{
                .index = recent.items.len,
                .title = alloc.dupe(u8, entry.type) catch &.{},
                .subtitle = alloc.dupe(u8, sub) catch &.{},
                .badge = alloc.dupe(u8, time_str) catch &.{},
                .is_ok = ok,
                .is_failed = !ok,
            }) catch {};
        }
    } else |_| {}

    if (recent.items.len < 6) {
        if (journal.queryHistory(app_io, .{ .limit = 6 - recent.items.len })) |cmds| {
            defer logs_ops.freeHistoryEntries(alloc, cmds);
            for (cmds) |entry| {
                if (recent.items.len >= 6) break;
                var time_buf: [32]u8 = undefined;
                const time_str = formatTimestampRelative(app_io, entry.ts, &time_buf);
                recent.append(alloc, .{
                    .index = recent.items.len,
                    .title = alloc.dupe(u8, entry.command) catch &.{},
                    .subtitle = alloc.dupe(u8, resolveServerLabel(model, entry.server_id)) catch &.{},
                    .badge = alloc.dupe(u8, time_str) catch &.{},
                    .is_ok = if (entry.exit) |c| c == 0 else true,
                    .is_failed = if (entry.exit) |c| c != 0 else false,
                }) catch {};
            }
        } else |_| {}
    }
    model.recent_activity_rows_data = recent.toOwnedSlice(alloc) catch &.{};
}

fn replayHistoryEntry(model: *Model, row_index: usize) void {
    if (row_index >= model.history_rows_data.len) return;
    if (!history_io_ready) {
        showToast(model, "History journal is not ready");
        return;
    }
    const journal = &(history_journal orelse {
        showToast(model, "History journal is not ready");
        return;
    });
    const alloc = std.heap.page_allocator;
    const row = &model.history_rows_data[row_index];

    var replay = (journal.buildReplay(app_io, row.id) catch null) orelse {
        showToast(model, "History entry not found");
        return;
    };
    defer replay.deinit(alloc);

    if (replay.redacted) {
        model.status_line = "Redacted command cannot auto-replay";
        showToast(model, "Command contains masked secrets; review before running");
        return;
    }

    var target_tab: ?usize = null;
    if (model.has_active_tab()) {
        const active_session = &model.tabs[model.active_tab].session;
        if (active_session.state == .ready and active_session.connection != null) {
            target_tab = model.active_tab;
        }
    }
    if (target_tab == null and replay.server_id.len > 0) {
        if (findTabIndex(model, replay.server_id)) |idx| {
            if (model.tabs[idx].session.state == .ready and model.tabs[idx].session.connection != null) {
                target_tab = idx;
            }
        }
    }

    const tab_idx = target_tab orelse {
        model.status_line = "Connect to the server first to replay";
        showToast(model, "Connect to the server first to replay commands");
        return;
    };
    const session = &model.tabs[tab_idx].session;
    const conn = session.connection orelse {
        showToast(model, "Connect to the server first to replay commands");
        return;
    };

    conn.pushInput(replay.command);
    conn.pushInput("\r");
    recordAuditEvent(model, "history.replay", model.tabs[tab_idx].server_id, replay.command, "ok", "Replayed command into terminal");
    setViewForTab(model, tab_idx, .terminal);
    model.status_line = "Command replayed to terminal";
    showToast(model, "Command replayed to terminal");
}

fn exportHistoryOrAudit(model: *Model, format: logs_ops.ExportFormat) void {
    if (!history_io_ready or data_dir.len == 0) {
        showToast(model, "Journal storage unavailable");
        return;
    }
    const journal = &(history_journal orelse {
        showToast(model, "Journal storage unavailable");
        return;
    });

    const kind_name = if (model.history_tab_is_audit) "audit" else "history";
    const ext = if (format == .csv) "csv" else "json";
    const ts_sec: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(app_io, .real).nanoseconds, std.time.ns_per_s));
    var path_buf: [2048]u8 = undefined;
    const export_path = std.fmt.bufPrint(&path_buf, "{s}/exports/{s}-{d}.{s}", .{ data_dir, kind_name, ts_sec, ext }) catch {
        showToast(model, "Cannot build export path");
        return;
    };

    const scoped_server: ?[]const u8 = if (model.has_active_tab() and model.route == .history and model.selected.len > 0)
        model.selected
    else
        null;
    const query_trimmed = std.mem.trim(u8, model.history_search_buffer.text(), " \t\r\n");
    const query: ?[]const u8 = if (query_trimmed.len > 0) query_trimmed else null;

    const count = if (model.history_tab_is_audit)
        (journal.exportAudit(app_io, export_path, format, .{
            .target = scoped_server,
            .query = query,
            .limit = 10_000,
        }) catch {
            showToast(model, "Export failed");
            return;
        })
    else
        (journal.exportHistory(app_io, export_path, format, .{
            .server_id = scoped_server,
            .query = query,
            .limit = 10_000,
        }) catch {
            showToast(model, "Export failed");
            return;
        });

    var msg_buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "Exported {d} rows to {s}", .{ count, export_path }) catch "Export saved";
    model.status_line = "Export saved";
    showToast(model, msg);
}

fn clearHistoryOrAudit(model: *Model) void {
    if (!history_io_ready) {
        showToast(model, "Journal storage unavailable");
        return;
    }
    const journal = &(history_journal orelse {
        showToast(model, "Journal storage unavailable");
        return;
    });
    if (!model.history_confirm_clear) {
        model.history_confirm_clear = true;
        showToast(model, "Click Confirm clear to erase entries");
        return;
    }
    model.history_confirm_clear = false;
    if (model.history_tab_is_audit) {
        journal.clearAudit(app_io) catch {
            showToast(model, "Failed to clear audit trail");
            return;
        };
        rebuildHistoryAndAuditViews(model);
        model.status_line = "Audit trail cleared";
        showToast(model, "Audit trail cleared");
    } else {
        journal.clearHistory(app_io) catch {
            showToast(model, "Failed to clear history");
            return;
        };
        rebuildHistoryAndAuditViews(model);
        model.status_line = "Command history cleared";
        showToast(model, "Command history cleared");
    }
}

fn setEditorError(model: *Model, message: []const u8) void {
    const length = @min(message.len, model.editor_error_buf.len);
    @memcpy(model.editor_error_buf[0..length], message[0..length]);
    model.editor_error_len = length;
}

fn resetEditor(model: *Model) void {
    model.editor_open = false;
    model.editor_confirm_delete = false;
    model.editor_key_has_passphrase = false;
    model.editor_auth = .password;
    model.editor_original_len = 0;
    model.editor_name_buffer.clear();
    model.editor_host_buffer.clear();
    model.editor_user_buffer.clear();
    model.editor_port_buffer.clear();
    model.editor_key_buffer.clear();
    model.editor_secret_buffer.clear();
    model.editor_group_buffer.clear();
    model.editor_tags_buffer.clear();
    model.editor_via_id_len = 0;
    model.editor_error_len = 0;
}

fn openAddProfile(model: *Model) void {
    model.palette_open = false;
    resetEditor(model);
    model.editor_port_buffer.set("22");
    model.editor_open = true;
    model.status_line = "New profile";
}

fn openEditProfile(model: *Model) void {
    model.palette_open = false;
    const profile = findServer(model, model.selected);
    if (profile.id.len == 0) {
        model.status_line = "Select a server profile";
        return;
    }

    resetEditor(model);
    const length = @min(profile.id.len, model.editor_original_buf.len);
    @memcpy(model.editor_original_buf[0..length], profile.id[0..length]);
    model.editor_original_len = length;
    model.editor_name_buffer.set(profile.name);
    model.editor_host_buffer.set(profile.host);
    model.editor_user_buffer.set(profile.user);
    var port_buffer: [8]u8 = undefined;
    model.editor_port_buffer.set(std.fmt.bufPrint(&port_buffer, "{d}", .{profile.port}) catch "22");
    model.editor_key_buffer.set(profile.key_path);
    model.editor_group_buffer.set(profile.group);
    model.editor_tags_buffer.clear();
    for (profile.tags, 0..) |tag, index| {
        if (index > 0) model.editor_tags_buffer.apply(.{ .insert_text = ", " });
        model.editor_tags_buffer.apply(.{ .insert_text = tag });
    }
    model.editor_auth = profile.auth_method;
    model.editor_key_has_passphrase = profile.key_has_passphrase;
    if (profile.via_server_id) |via_id| {
        copyIntoBuf(&model.editor_via_id_buf, &model.editor_via_id_len, via_id);
    } else {
        model.editor_via_id_len = 0;
    }
    model.editor_open = true;
    model.status_line = "Edit profile";
}

fn saveProfile(model: *Model, fx: *Effects) void {
    const name = model.editor_name_buffer.text();
    const host = model.editor_host_buffer.text();
    const user = model.editor_user_buffer.text();
    const port_text = model.editor_port_buffer.text();
    const key_path = model.editor_key_buffer.text();

    if (std.mem.trim(u8, name, " \t").len == 0) {
        setEditorError(model, "Enter a profile name");
        return;
    }
    if (std.mem.trim(u8, host, " \t").len == 0) {
        setEditorError(model, "Enter a host");
        return;
    }
    if (std.mem.trim(u8, user, " \t").len == 0) {
        setEditorError(model, "Enter a user");
        return;
    }
    const port = std.fmt.parseInt(u16, port_text, 10) catch {
        setEditorError(model, "Enter a valid port");
        return;
    };
    if (port == 0) {
        setEditorError(model, "Enter a valid port");
        return;
    }
    if (model.editor_auth == .key and std.mem.trim(u8, key_path, " \t").len == 0) {
        setEditorError(model, "Enter the private key path");
        return;
    }

    const editing = model.editor_original_len > 0;
    const original = model.editor_original_buf[0..model.editor_original_len];
    var existing: ?*const servers.Server = null;
    if (editing) {
        const found = findServer(model, original);
        if (found.id.len == 0) {
            setEditorError(model, "The profile no longer exists");
            return;
        }
        existing = found;
    }

    const group = servers.validateGroup(model.editor_group_buffer.text()) catch {
        setEditorError(model, "Group must be one or two names, like production or production/api");
        return;
    };
    var raw_tags: std.ArrayList([]const u8) = .empty;
    var tag_iter = std.mem.splitScalar(u8, model.editor_tags_buffer.text(), ',');
    while (tag_iter.next()) |tag| {
        raw_tags.append(profile_arena.allocator(), std.mem.trim(u8, tag, " \t")) catch {
            setEditorError(model, "Cannot store the tags");
            return;
        };
    }
    const tag_slice = servers.normalizeTags(profile_arena.allocator(), raw_tags.items) catch {
        setEditorError(model, "Tags cannot contain control characters");
        return;
    };

    const now_ns = std.Io.Timestamp.now(app_io, .real).nanoseconds;
    const now_s: i64 = @intCast(@divTrunc(now_ns, std.time.ns_per_s));
    const id = if (editing) original else servers.makeId(profile_arena.allocator(), now_ns) catch {
        setEditorError(model, "Cannot create a profile id");
        return;
    };

    const via_slice: ?[]const u8 = if (model.editor_via_id_len > 0)
        model.editor_via_id_buf[0..model.editor_via_id_len]
    else
        null;

    const server = servers.Server{
        .id = id,
        .name = name,
        .host = host,
        .port = port,
        .user = user,
        .auth_method = model.editor_auth,
        .key_path = if (model.editor_auth == .key) key_path else "",
        .key_has_passphrase = model.editor_auth == .key and model.editor_key_has_passphrase,
        .host_fingerprint = if (existing) |value| value.host_fingerprint else null,
        .history_shell = if (existing) |value| value.history_shell else .off,
        .group = group,
        .tags = tag_slice,
        .via_server_id = via_slice,
        .created_at = if (existing) |value| value.created_at else now_s,
        .updated_at = now_s,
    };

    servers.validateViaChain(server, model.servers) catch |err| {
        const msg = switch (err) {
            error.SelfLink => "A server cannot use itself as a jump host",
            error.MissingVia => "Selected jump host no longer exists",
            error.ChainTooDeep => "Jump host chain cannot exceed 3 hops",
            error.Cycle => "Jump host chain would create a cycle",
        };
        setEditorError(model, msg);
        return;
    };

    profile_store.upsert(app_io, server) catch {
        setEditorError(model, "Cannot save the profile");
        return;
    };

    const secret = model.editor_secret_buffer.text();
    if (secret.len > 0 and (model.editor_auth == .password or (model.editor_auth == .key and model.editor_key_has_passphrase))) {
        var acct_buf: [320]u8 = undefined;
        const account = credentialAccount(&acct_buf, id);
        fx.credentialsSet(.{
            .key = nextCredentialKey(model),
            .credential_key = account,
            .secret = secret,
            .on_result = Effects.credentialsMsg(.credential_result),
        });
    }

    reloadProfiles(model);
    if (findServer(model, id).id.len == 0) {
        model.selected = if (model.servers.len > 0) model.servers[0].id else "";
    } else {
        model.selected = id;
    }
    rebuildJumpChainView(model);
    recordAuditEvent(model, "profile.save", id, "", "ok", name);
    resetEditor(model);
    model.status_line = "Profile saved";
    showToast(model, "Profile saved");
}

fn editorCycleVia(model: *Model) void {
    const self_id = model.editor_original_buf[0..model.editor_original_len];
    const current = model.editor_via_id_buf[0..model.editor_via_id_len];
    var found_current = current.len == 0;
    for (model.servers) |srv| {
        if (self_id.len > 0 and std.mem.eql(u8, srv.id, self_id)) continue;
        if (found_current) {
            copyIntoBuf(&model.editor_via_id_buf, &model.editor_via_id_len, srv.id);
            model.editor_error_len = 0;
            return;
        }
        if (std.mem.eql(u8, srv.id, current)) found_current = true;
    }
    // Wrap back around to Direct (None)
    model.editor_via_id_len = 0;
    model.editor_error_len = 0;
}

// --- Slice 3.5: VNC (12), SSH Agent & Jump Hosts (18), Terminal Settings ---

pub fn initProfilesForDir(io: std.Io, dir: []const u8) !void {
    if (profile_arena_ready) {
        profile_arena.deinit();
        profile_arena_ready = false;
    }
    app_io = io;
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    servers_path = std.fmt.bufPrint(&servers_path_buf, "{s}/servers.json", .{dir}) catch return error.NoSpaceLeft;
    profile_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    profile_arena_ready = true;
    profile_store = .{ .allocator = profile_arena.allocator(), .path = servers_path };
}

fn clearAgentIdentityRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.agent_identity_rows_data) |row| {
        if (row.key_type.len > 0) alloc.free(row.key_type);
        if (row.fingerprint.len > 0) alloc.free(row.fingerprint);
        if (row.comment.len > 0) alloc.free(row.comment);
    }
    if (model.agent_identity_rows_data.len > 0) alloc.free(model.agent_identity_rows_data);
    model.agent_identity_rows_data = &.{};
}

fn clearJumpHopRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.jump_hop_rows_data) |row| {
        if (row.step_text.len > 0) alloc.free(row.step_text);
        if (row.name.len > 0) alloc.free(row.name);
        if (row.endpoint.len > 0) alloc.free(row.endpoint);
        if (row.auth_label.len > 0) alloc.free(row.auth_label);
    }
    if (model.jump_hop_rows_data.len > 0) alloc.free(model.jump_hop_rows_data);
    model.jump_hop_rows_data = &.{};
}

fn deinitVncAndAgentViews(model: *Model) void {
    clearAgentIdentityRows(model);
    clearJumpHopRows(model);
}

fn parseVncPortOrDisplay(raw: []const u8, fallback_port: u16, fallback_display: u16) struct { port: u16, display: u16 } {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .{ .port = fallback_port, .display = fallback_display };
    if (trimmed[0] == ':') {
        const disp = std.fmt.parseInt(u16, trimmed[1..], 10) catch return .{ .port = fallback_port, .display = fallback_display };
        if (disp <= vncmod.max_setup_display) {
            return .{ .port = 5900 + disp, .display = disp };
        }
        return .{ .port = fallback_port, .display = fallback_display };
    }
    const val = std.fmt.parseInt(u16, trimmed, 10) catch return .{ .port = fallback_port, .display = fallback_display };
    if (val >= 5900 and val <= 5999) {
        return .{ .port = val, .display = val - 5900 };
    }
    if (val <= vncmod.max_setup_display) {
        return .{ .port = 5900 + val, .display = val };
    }
    if (val > 0) {
        return .{ .port = val, .display = fallback_display };
    }
    return .{ .port = fallback_port, .display = fallback_display };
}

fn syncVncPortInputFromSession(model: *Model, session: *const Session) void {
    var buf: [16]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{session.vnc_host_port}) catch "5900";
    model.vnc_port_input.set(text);
}

fn applyVncPortInputToSession(model: *Model, session: *Session) void {
    const parsed = parseVncPortOrDisplay(model.vnc_port_input.text(), session.vnc_host_port, session.vnc_display);
    session.vnc_host_port = parsed.port;
    session.vnc_display = parsed.display;
}

fn releaseSessionVncMediaSink(session: *Session, fx_opt: ?*Effects) void {
    if (!session.vnc_media_sink_acquired) return;
    if (fx_opt) |fx| {
        if (fx.media_surfaces) |ms| {
            ms.release_fn(ms.context, session.vnc_media_sink);
        }
    } else if (app_handle) |app| {
        if (app.effects.media_surfaces) |ms| {
            ms.release_fn(ms.context, session.vnc_media_sink);
        }
    }
    session.vnc_media_sink = .{};
    session.vnc_media_sink_acquired = false;
}

fn acquireSessionVncMediaSink(session: *Session, fx: *Effects) ?native_sdk.platform.VideoFrameSink {
    if (session.vnc_media_sink_acquired) return session.vnc_media_sink;
    const surface_id = if (session.vnc_surface_key != 0) session.vnc_surface_key else 1000 + session.terminal_key;
    session.vnc_surface_key = surface_id;
    const ms = fx.media_surfaces orelse (if (app_handle) |app| app.effects.media_surfaces else null) orelse return null;
    const sink = ms.acquire_fn(ms.context, surface_id) catch return null;
    session.vnc_media_sink = sink;
    session.vnc_media_sink_acquired = true;
    return sink;
}

fn vncProbeForPane(model: *Model, pane_id: u64) void {
    const tab_index = findTabByPaneId(model, pane_id) orelse return;
    activateTab(model, tab_index);
    const session = &model.tabs[tab_index].session;
    applyVncPortInputToSession(model, session);
    const conn = session.connection orelse {
        session.setVncError("Connect to SSH first before probing VNC.");
        showToast(model, "Connect to SSH first");
        refreshShell(model);
        return;
    };
    const alloc = std.heap.page_allocator;
    const cmd = vncmod.probeCommand(alloc, session.vnc_display) catch {
        session.setVncError("Invalid VNC display (must be :0 to :99).");
        refreshShell(model);
        return;
    };
    defer alloc.free(cmd);

    const key = conn.sendOpsCmd(.vnc_op, "probe", cmd, 128 * 1024) catch {
        session.setVncError("Another remote operation is currently running.");
        refreshShell(model);
        return;
    };
    session.vnc_pending_key = key;
    session.vnc_probing = true;
    session.vnc_error_len = 0;
    model.status_line = "Probing remote VNC...";
    recordAuditEvent(model, "vnc.probe", model.tabs[tab_index].server_id, "probe", "started", "Inspecting remote VNC server and displays");
    refreshShell(model);
}

fn vncStartForPane(model: *Model, pane_id: u64) void {
    const tab_index = findTabByPaneId(model, pane_id) orelse return;
    activateTab(model, tab_index);
    const session = &model.tabs[tab_index].session;
    applyVncPortInputToSession(model, session);
    const conn = session.connection orelse {
        session.setVncError("Connect to SSH first before starting VNC.");
        showToast(model, "Connect to SSH first");
        refreshShell(model);
        return;
    };
    const password = model.vnc_password_input.text();
    if (password.len == 0) {
        session.setVncError("Enter a VNC password above before starting x11vnc (password is piped via stdin, never on the command line).");
        refreshShell(model);
        return;
    }

    const alloc = std.heap.page_allocator;
    const cmd = vncmod.secureStartCommand(alloc, session.vnc_display, false) catch {
        session.setVncError("Invalid VNC display (must be :0 to :99).");
        refreshShell(model);
        return;
    };
    defer alloc.free(cmd);

    const stdin_buf = alloc.alloc(u8, password.len * 2 + 4) catch {
        session.setVncError("Out of memory preparing VNC password stdin.");
        refreshShell(model);
        return;
    };
    defer {
        std.crypto.secureZero(u8, stdin_buf);
        alloc.free(stdin_buf);
    }
    @memcpy(stdin_buf[0..password.len], password);
    stdin_buf[password.len] = '\n';
    @memcpy(stdin_buf[password.len + 1 ..][0..password.len], password);
    stdin_buf[password.len * 2 + 1] = '\n';
    stdin_buf[password.len * 2 + 2] = 'y';
    stdin_buf[password.len * 2 + 3] = '\n';

    const key = conn.sendOpsCmdWithStdin(.vnc_op, "start", cmd, stdin_buf, 128 * 1024) catch {
        session.setVncError("Another remote operation is currently running.");
        refreshShell(model);
        return;
    };
    session.vnc_pending_key = key;
    session.vnc_starting = true;
    session.vnc_error_len = 0;
    model.status_line = "Starting remote VNC server...";
    var detail_buf: [64]u8 = undefined;
    const detail = std.fmt.bufPrint(&detail_buf, "display :{d} (port {d})", .{ session.vnc_display, session.vnc_host_port }) catch "start";
    recordAuditEvent(model, "vnc.start", model.tabs[tab_index].server_id, "secureStartCommand", "started", detail);
    refreshShell(model);
}

fn handleVncOpResponse(model: *Model, tab_index: usize, resp: *const OpsCmdResponse) void {
    if (tab_index >= model.tabs_len) return;
    const session = &model.tabs[tab_index].session;
    const server_id = model.tabs[tab_index].server_id;
    const alloc = std.heap.page_allocator;

    if (std.mem.eql(u8, resp.item_id, "probe")) {
        session.vnc_probing = false;
        session.vnc_pending_key = 0;
        if (!resp.ok) {
            const msg = if (resp.error_text.len > 0) resp.error_text else "VNC probe command failed";
            session.setVncError(msg);
            recordAuditEvent(model, "vnc.probe", server_id, "probe", "error", msg);
            return;
        }
        var parsed = vncmod.parseProbeOutput(alloc, resp.output) catch {
            session.setVncError("Could not parse VNC probe output from remote host.");
            recordAuditEvent(model, "vnc.probe", server_id, "probe", "error", "invalid probe output");
            return;
        };
        defer parsed.deinit(alloc);

        session.vnc_probe_done = true;
        session.vnc_error_len = 0;

        var summary_buf: [512]u8 = undefined;
        var summary_len: usize = 0;
        const header = std.fmt.bufPrint(
            &summary_buf,
            "x11vnc: {s} · TigerVNC/Xvnc: {s} · Desktop: {s} ({s}) · Display :{d} {s}",
            .{
                if (parsed.x11vnc) "installed" else "missing",
                if (parsed.tigervnc) "installed" else "missing",
                if (parsed.desktop_name.len > 0) parsed.desktop_name else "none",
                if (parsed.desktop_running) "running" else "stopped",
                session.vnc_display,
                if (parsed.display_present) "active" else "inactive",
            },
        ) catch "VNC probe complete";
        summary_len = header.len;
        if (parsed.listening.len > 0) {
            appendIntoBuf(&summary_buf, &summary_len, " · Listening: ");
            for (parsed.listening, 0..) |lp, idx| {
                var pbuf: [40]u8 = undefined;
                const pstr = if (lp.process.len > 0)
                    std.fmt.bufPrint(&pbuf, "{s}{d}({s})", .{ if (idx > 0) ", " else "", lp.port, lp.process }) catch ""
                else
                    std.fmt.bufPrint(&pbuf, "{s}{d}", .{ if (idx > 0) ", " else "", lp.port }) catch "";
                appendIntoBuf(&summary_buf, &summary_len, pstr);
            }
            // Auto-select first discovered VNC port if current port isn't listening
            session.vnc_host_port = parsed.listening[0].port;
            if (parsed.listening[0].port >= 5900 and parsed.listening[0].port <= 5999) {
                session.vnc_display = parsed.listening[0].port - 5900;
            }
            syncVncPortInputFromSession(model, session);
        } else {
            appendIntoBuf(&summary_buf, &summary_len, " · No active VNC listeners on 5900-5999");
        }
        session.setVncProbeSummary(summary_buf[0..summary_len]);

        // Compute setup plan guidance via core.vnc.setupPlan
        var plan = vncmod.setupPlan(
            alloc,
            "ID=ubuntu\n",
            session.vnc_display,
            parsed.x11vnc,
            parsed.xfce_ready,
            parsed.desktop_running,
            !parsed.desktop_installed,
        );
        defer plan.deinit(alloc);
        var plan_buf: [512]u8 = undefined;
        const plan_str = if (plan.plan.len > 0)
            std.fmt.bufPrint(&plan_buf, "Plan ({s}): {s} | Start: {s}", .{ plan.action, plan.plan, plan.hint }) catch plan.hint
        else
            std.fmt.bufPrint(&plan_buf, "Ready ({s}): {s}", .{ plan.action, plan.hint }) catch plan.hint;
        session.setVncSetupPlan(plan_str);

        recordHistoryCommand(model, .{
            .server_id = server_id,
            .kind = "vnc",
            .command = "vnc probe",
            .output_snippet = session.vncProbeSummary(),
            .exit = resp.exit_code,
            .duration_ms = 0,
        });
        recordAuditEvent(model, "vnc.probe", server_id, "probe", "ok", session.vncProbeSummary());
        model.status_line = "VNC probe complete";
        showToast(model, "VNC probe complete");
        return;
    }

    if (std.mem.eql(u8, resp.item_id, "start")) {
        session.vnc_starting = false;
        session.vnc_pending_key = 0;
        if (!resp.ok or resp.exit_code != 0) {
            const detail = if (resp.error_text.len > 0) resp.error_text else if (resp.output.len > 0) singleLinePreview(resp.output, 200) else "Failed to start VNC server";
            session.setVncError(detail);
            recordAuditEvent(model, "vnc.start", server_id, "secureStartCommand", "error", detail);
            return;
        }
        session.vnc_error_len = 0;
        var msg_buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "VNC started on :{d} (127.0.0.1:{d}). Click Connect VNC.", .{ session.vnc_display, session.vnc_host_port }) catch "VNC started";
        session.setVncProbeSummary(msg);
        recordHistoryCommand(model, .{
            .server_id = server_id,
            .kind = "vnc",
            .command = "vnc start (loopback)",
            .output_snippet = msg,
            .exit = resp.exit_code,
            .duration_ms = 0,
        });
        recordAuditEvent(model, "vnc.start", server_id, "secureStartCommand", "ok", msg);
        model.status_line = "Remote VNC started";
        showToast(model, "Remote VNC started");
    }
}

fn vncConnectForPane(model: *Model, fx: *Effects, pane_id: u64) void {
    const tab_index = findTabByPaneId(model, pane_id) orelse return;
    activateTab(model, tab_index);
    const session = &model.tabs[tab_index].session;
    applyVncPortInputToSession(model, session);
    const conn = session.connection orelse {
        session.setVncError("Connect to SSH first to open the encrypted VNC tunnel.");
        showToast(model, "Connect to SSH first");
        refreshShell(model);
        return;
    };
    const sink = acquireSessionVncMediaSink(session, fx);
    const password = model.vnc_password_input.text();
    conn.requestVncConnect(session.vnc_host_port, password, sink);
    // Ephemeral password: clear UI buffer immediately after handing off to tunnel
    model.vnc_password_input.clear();
    session.vnc_connecting = true;
    session.vnc_connected = false;
    session.vnc_error_len = 0;
    model.status_line = "Connecting VNC tunnel...";
    var detail_buf: [64]u8 = undefined;
    const detail = std.fmt.bufPrint(&detail_buf, "127.0.0.1:{d}", .{session.vnc_host_port}) catch "vnc";
    recordAuditEvent(model, "vnc.connect", model.tabs[tab_index].server_id, "direct-tcpip", "started", detail);
    refreshShell(model);
}

fn vncDisconnectForPane(model: *Model, fx: *Effects, pane_id: u64) void {
    const tab_index = findTabByPaneId(model, pane_id) orelse return;
    const session = &model.tabs[tab_index].session;
    if (session.connection) |conn| {
        conn.requestVncDisconnect();
    }
    releaseSessionVncMediaSink(session, fx);
    session.vnc_connected = false;
    session.vnc_connecting = false;
    session.vnc_fullscreen = false;
    session.vnc_error_len = 0;
    model.status_line = "VNC disconnected";
    recordAuditEvent(model, "vnc.disconnect", model.tabs[tab_index].server_id, "direct-tcpip", "ok", "User disconnected VNC");
    showToast(model, "VNC disconnected");
    refreshShell(model);
}

fn vncToggleScaleForPane(model: *Model, pane_id: u64) void {
    const tab_index = findTabByPaneId(model, pane_id) orelse return;
    const session = &model.tabs[tab_index].session;
    session.vnc_scale_fit = !session.vnc_scale_fit;
    showToast(model, if (session.vnc_scale_fit) "VNC scaling: Fit to pane" else "VNC scaling: 1:1 native");
    refreshShell(model);
}

fn vncToggleFullscreenForPane(model: *Model, pane_id: u64) void {
    const tab_index = findTabByPaneId(model, pane_id) orelse return;
    const session = &model.tabs[tab_index].session;
    session.vnc_fullscreen = !session.vnc_fullscreen;
    if (session.vnc_fullscreen) {
        model.focused_pane_id = pane_id;
    } else if (model.focused_pane_id == pane_id) {
        model.focused_pane_id = 0;
    }
    refreshShell(model);
}

fn vncSendCtrlAltDelForPane(model: *Model, pane_id: u64) void {
    const tab_index = findTabByPaneId(model, pane_id) orelse return;
    const session = &model.tabs[tab_index].session;
    if (!session.vnc_connected) {
        showToast(model, "Connect VNC first");
        return;
    }
    if (session.connection) |conn| {
        conn.pushVncCtrlAltDel();
        recordAuditEvent(model, "vnc.ctrl_alt_del", model.tabs[tab_index].server_id, "key_event", "ok", "Sent Ctrl+Alt+Del");
        showToast(model, "Sent Ctrl+Alt+Del");
    }
}

fn vncSendClipboardForPane(model: *Model, pane_id: u64) void {
    const tab_index = findTabByPaneId(model, pane_id) orelse return;
    const session = &model.tabs[tab_index].session;
    const text = model.vnc_clipboard_input.text();
    if (text.len == 0) {
        showToast(model, "Enter clipboard text first");
        return;
    }
    session.setVncClipboard(text);
    if (session.connection) |conn| {
        _ = conn.pushVncClipboard(text);
    }
    showToast(model, "Sent clipboard to remote desktop");
    refreshShell(model);
}

fn vncCopyClipboardForPane(model: *Model, pane_id: u64) void {
    const tab_index = findTabByPaneId(model, pane_id) orelse return;
    const session = &model.tabs[tab_index].session;
    if (session.vnc_clipboard_len == 0) {
        showToast(model, "No remote clipboard text received yet");
        return;
    }
    model.vnc_clipboard_input.set(session.vncClipboard());
    showToast(model, "Copied remote clipboard into input");
    refreshShell(model);
}

fn drainVncSession(model: *Model, tab_index: usize, refresh_needed: *bool) void {
    const session = &model.tabs[tab_index].session;
    const conn = session.connection orelse return;
    var dname_buf: [256]u8 = undefined;
    var err_buf: [256]u8 = undefined;
    var clip_buf: [1024]u8 = undefined;
    const snap = conn.pollVncSnapshot(&dname_buf, &err_buf, &clip_buf);

    const was_connected = session.vnc_connected;
    const was_connecting = session.vnc_connecting;
    const now_connected = snap.state == .connected;
    const now_connecting = snap.state == .connecting;

    if (now_connected != was_connected or now_connecting != was_connecting or snap.width != session.vnc_width or snap.height != session.vnc_height or snap.frames != session.vnc_frames) {
        session.vnc_connected = now_connected;
        session.vnc_connecting = now_connecting;
        session.vnc_width = snap.width;
        session.vnc_height = snap.height;
        session.vnc_frames = snap.frames;
        if (snap.desktop_name_len > 0) session.setVncDesktopName(dname_buf[0..snap.desktop_name_len]);
        refresh_needed.* = true;

        if (now_connected and !was_connected) {
            session.vnc_error_len = 0;
            model.status_line = "VNC connected";
            recordAuditEvent(model, "vnc.connect", model.tabs[tab_index].server_id, "rfb", "ok", session.vncDesktopName());
            showToast(model, "VNC connected");
        }
    }

    if (snap.state == .failed and snap.error_len > 0) {
        const err_msg = err_buf[0..snap.error_len];
        if (!std.mem.eql(u8, session.vncError(), err_msg)) {
            session.setVncError(err_msg);
            session.vnc_connected = false;
            session.vnc_connecting = false;
            model.status_line = "VNC connection failed";
            releaseSessionVncMediaSink(session, null);
            recordAuditEvent(model, "vnc.connect", model.tabs[tab_index].server_id, "rfb", "error", err_msg);
            refresh_needed.* = true;
        }
    }

    if (snap.server_clip_dirty) {
        session.setVncClipboard(clip_buf[0..snap.server_clip_len]);
        refresh_needed.* = true;
    }
}

fn refreshLocalAgent(model: *Model, show_toast: bool) void {
    const alloc = std.heap.page_allocator;
    clearAgentIdentityRows(model);
    const custom = std.mem.trim(u8, model.agent_custom_socket_buf.text(), " \t\r\n");
    const explicit: ?[]const u8 = if (custom.len > 0) custom else null;

    var status = vnc_ops.discoverAgent(alloc, explicit);
    defer status.deinit(alloc);

    model.agent_probed = true;
    model.agent_available = status.available;
    copyIntoBuf(&model.agent_socket_path_buf, &model.agent_socket_path_len, status.socket_path);
    copyIntoBuf(&model.agent_error_buf, &model.agent_error_len, status.error_text);

    if (status.identities.len > 0) {
        var rows: std.ArrayList(AgentIdentityViewRow) = .empty;
        for (status.identities, 0..) |id, idx| {
            const kt = alloc.dupe(u8, if (id.kind.len > 0) id.kind else "ssh-key") catch continue;
            const fp = alloc.dupe(u8, id.fingerprint_sha256) catch {
                alloc.free(kt);
                continue;
            };
            const cmt = alloc.dupe(u8, if (id.comment.len > 0) id.comment else "(no comment)") catch {
                alloc.free(kt);
                alloc.free(fp);
                continue;
            };
            rows.append(alloc, .{
                .index = idx,
                .key_type = kt,
                .fingerprint = fp,
                .comment = cmt,
            }) catch {
                alloc.free(kt);
                alloc.free(fp);
                alloc.free(cmt);
            };
        }
        model.agent_identity_rows_data = rows.toOwnedSlice(alloc) catch &.{};
    }

    if (show_toast) {
        if (model.agent_available) {
            var buf: [64]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "SSH agent ready ({d} keys)", .{model.agent_identity_rows_data.len}) catch "SSH agent ready";
            showToast(model, msg);
        } else {
            showToast(model, "SSH agent unavailable");
        }
    }
    refreshShell(model);
}

fn authMethodLabel(method: servers.AuthMethod) []const u8 {
    return switch (method) {
        .password => "Password",
        .key => "Key",
        .agent => "Agent",
    };
}

fn rebuildJumpChainView(model: *Model) void {
    const alloc = std.heap.page_allocator;
    clearJumpHopRows(model);
    model.jump_chain_error_len = 0;

    const slot = model.activeSlot() orelse {
        copyIntoBuf(&model.jump_route_summary_buf, &model.jump_route_summary_len, "Open a server tab to view its jump-host route.");
        return;
    };
    const target = findServer(model, slot.server_id);
    if (target.id.len == 0) {
        copyIntoBuf(&model.jump_route_summary_buf, &model.jump_route_summary_len, "Direct SSH connection");
        return;
    }

    var chain = vnc_ops.resolveJumpChain(alloc, target.*, model.servers) catch |err| {
        const msg = switch (err) {
            error.SelfLink => "Invalid jump chain: server references itself.",
            error.MissingVia => "Invalid jump chain: configured jump host was not found.",
            error.ChainTooDeep => "Invalid jump chain: maximum depth is 3 jump hops.",
            error.Cycle => "Invalid jump chain: cycle detected between jump hosts.",
            else => "Could not resolve jump host chain.",
        };
        copyIntoBuf(&model.jump_chain_error_buf, &model.jump_chain_error_len, msg);
        copyIntoBuf(&model.jump_route_summary_buf, &model.jump_route_summary_len, "Invalid jump chain");
        return;
    };
    defer chain.deinit(alloc);

    var rows: std.ArrayList(JumpHopViewRow) = .empty;
    var route_buf: [512]u8 = undefined;
    var route_len: usize = 0;

    if (chain.hops.len == 0) {
        copyIntoBuf(&model.jump_route_summary_buf, &model.jump_route_summary_len, "Direct SSH connection (no jump host)");
    } else {
        appendIntoBuf(&route_buf, &route_len, "Local");
        for (chain.hops) |hop| {
            appendIntoBuf(&route_buf, &route_len, " -> ");
            appendIntoBuf(&route_buf, &route_len, hop.name);
        }
        appendIntoBuf(&route_buf, &route_len, " -> ");
        appendIntoBuf(&route_buf, &route_len, target.name);
        copyIntoBuf(&model.jump_route_summary_buf, &model.jump_route_summary_len, route_buf[0..route_len]);
    }

    // Step 0: Local workstation
    {
        const st = alloc.dupe(u8, "Local") catch "";
        const nm = alloc.dupe(u8, "This workstation") catch "";
        const ep = alloc.dupe(u8, if (model.agent_available) "Local SSH Agent ready" else "Local SSH client") catch "";
        const al = alloc.dupe(u8, "Origin") catch "";
        rows.append(alloc, .{
            .index = 0,
            .step_text = @constCast(st),
            .name = @constCast(nm),
            .endpoint = @constCast(ep),
            .auth_label = @constCast(al),
            .is_local = true,
        }) catch {};
    }

    // Bastion hops in connect order (outermost -> innermost)
    for (chain.hops, 0..) |hop, i| {
        var sbuf: [24]u8 = undefined;
        const step_str = std.fmt.bufPrint(&sbuf, "Hop {d}", .{i + 1}) catch "Hop";
        var ebuf: [256]u8 = undefined;
        const ep_str = std.fmt.bufPrint(&ebuf, "{s}@{s}:{d}", .{ hop.user, hop.host, hop.port }) catch hop.host;
        rows.append(alloc, .{
            .index = i + 1,
            .step_text = alloc.dupe(u8, step_str) catch &.{},
            .name = alloc.dupe(u8, hop.name) catch &.{},
            .endpoint = alloc.dupe(u8, ep_str) catch &.{},
            .auth_label = alloc.dupe(u8, authMethodLabel(hop.auth_method)) catch &.{},
        }) catch {};
    }

    // Final target
    {
        var ebuf: [256]u8 = undefined;
        const ep_str = std.fmt.bufPrint(&ebuf, "{s}@{s}:{d}", .{ target.user, target.host, target.port }) catch target.host;
        rows.append(alloc, .{
            .index = chain.hops.len + 1,
            .step_text = alloc.dupe(u8, "Target") catch &.{},
            .name = alloc.dupe(u8, target.name) catch &.{},
            .endpoint = alloc.dupe(u8, ep_str) catch &.{},
            .auth_label = alloc.dupe(u8, authMethodLabel(target.auth_method)) catch &.{},
            .is_target = true,
        }) catch {};
    }

    model.jump_hop_rows_data = rows.toOwnedSlice(alloc) catch &.{};
}

fn updateJumpHostForPane(model: *Model, pane_id: u64, next_via_id: ?[]const u8) void {
    const tab_index = findTabByPaneId(model, pane_id) orelse return;
    const target_id = model.tabs[tab_index].server_id;
    const existing = findServer(model, target_id);
    if (existing.id.len == 0) return;

    var updated = existing.*;
    updated.via_server_id = next_via_id;

    servers.validateViaChain(updated, model.servers) catch |err| {
        const msg = switch (err) {
            error.SelfLink => "Server cannot jump through itself",
            error.MissingVia => "Jump host not found",
            error.ChainTooDeep => "Jump host chain cannot exceed 3 hops",
            error.Cycle => "Jump host chain would create a cycle",
        };
        copyIntoBuf(&model.jump_chain_error_buf, &model.jump_chain_error_len, msg);
        showToast(model, msg);
        refreshShell(model);
        return;
    };

    if (profile_arena_ready) {
        const now_ns = std.Io.Timestamp.now(app_io, .real).nanoseconds;
        updated.updated_at = @intCast(@divTrunc(now_ns, std.time.ns_per_s));
        profile_store.upsert(app_io, updated) catch {
            showToast(model, "Cannot persist jump host setting");
            return;
        };
        reloadProfiles(model);
    }
    rebuildJumpChainView(model);
    recordAuditEvent(model, "jump_host.update", target_id, "", "ok", next_via_id orelse "direct");
    showToast(model, if (next_via_id != null) "Jump host updated" else "Switched to direct SSH");
    refreshShell(model);
}

fn cycleJumpHostForPane(model: *Model, pane_id: u64) void {
    const tab_index = findTabByPaneId(model, pane_id) orelse return;
    const target = findServer(model, model.tabs[tab_index].server_id);
    if (target.id.len == 0) return;

    const current = target.via_server_id orelse "";
    var found_current = current.len == 0;
    for (model.servers) |srv| {
        if (std.mem.eql(u8, srv.id, target.id)) continue;
        if (found_current) {
            var candidate = target.*;
            candidate.via_server_id = srv.id;
            if (servers.validateViaChain(candidate, model.servers)) |_| {
                updateJumpHostForPane(model, pane_id, srv.id);
                return;
            } else |_| continue;
        }
        if (std.mem.eql(u8, srv.id, current)) found_current = true;
    }
    updateJumpHostForPane(model, pane_id, null);
}

pub fn setVncConnectedForTest(model: *Model, tab_index: usize, desktop_name: []const u8, width: u16, height: u16) void {
    if (tab_index >= model.tabs_len) return;
    const session = &model.tabs[tab_index].session;
    session.vnc_connected = true;
    session.vnc_connecting = false;
    session.vnc_width = width;
    session.vnc_height = height;
    session.setVncDesktopName(desktop_name);
    session.vnc_frames += 1;
    refreshShell(model);
}

pub fn injectAgentIdentitiesForTest(model: *Model, socket_path: []const u8, key_type: []const u8, fingerprint: []const u8, comment: []const u8) !void {
    const alloc = std.heap.page_allocator;
    clearAgentIdentityRows(model);
    model.agent_probed = true;
    model.agent_available = true;
    copyIntoBuf(&model.agent_socket_path_buf, &model.agent_socket_path_len, socket_path);
    model.agent_error_len = 0;
    var rows = try alloc.alloc(AgentIdentityViewRow, 1);
    rows[0] = .{
        .index = 0,
        .key_type = try alloc.dupe(u8, key_type),
        .fingerprint = try alloc.dupe(u8, fingerprint),
        .comment = try alloc.dupe(u8, comment),
    };
    model.agent_identity_rows_data = rows;
    refreshShell(model);
}

pub fn isAgentAuthDispatchedForTest(model: *const Model, tab_index: usize) bool {
    if (tab_index >= model.tabs_len) return false;
    const session = &model.tabs[tab_index].session;
    return session.connection != null and session.pending_auth == .none;
}

fn deleteProfile(model: *Model, confirm: bool) void {
    if (model.editor_original_len == 0) return;
    if (!confirm) {
        model.editor_confirm_delete = true;
        return;
    }

    const id = model.editor_original_buf[0..model.editor_original_len];
    profile_store.delete(app_io, id) catch {
        setEditorError(model, "Cannot delete the profile");
        return;
    };
    recordAuditEvent(model, "profile.delete", id, "", "ok", "Deleted server profile");
    reloadProfiles(model);
    resetEditor(model);
    model.status_line = "Profile deleted";
    showToast(model, "Profile deleted");
}

// --- Slice 3.4: AI Assistant (11), Reviewed Tools (19) & Exa Retrieval ---

pub fn initAiWorkspaceForDir(io: std.Io, dir: []const u8) !void {
    deinitAiWorkspace();
    app_io = io;
    ai_io_ready = true;
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    const ws = try ai_ops.Workspace.init(std.heap.page_allocator, io, dir);
    ws.start(true);
    ai_workspace = ws;
}

pub fn deinitAiWorkspace() void {
    if (exa_worker) |worker| {
        worker.deinitAndDestroy();
        exa_worker = null;
    }
    if (ai_workspace) |ws| {
        ws.deinit();
        ai_workspace = null;
    }
    ai_io_ready = false;
}

pub fn getAiWorkspaceForTest() ?*ai_ops.Workspace {
    return ai_workspace;
}

fn nextAiOpId(buf: []u8, prefix: []const u8) []const u8 {
    const id = ai_op_counter;
    ai_op_counter += 1;
    return std.fmt.bufPrint(buf, "{s}-{d}", .{ prefix, id }) catch prefix;
}

fn aiProviderCredentialAccount(buf: []u8, provider_id: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "ai:provider:{s}", .{provider_id}) catch "ai:provider";
}

fn recordAiPendingCred(model: *Model, key: u64, kind: AiCredOpKind, provider_id: []const u8) void {
    for (&model.ai_cred_pending) |*slot| {
        if (slot.kind == .none) {
            slot.key = key;
            slot.kind = kind;
            copyIntoBuf(&slot.provider_id_buf, &slot.provider_id_len, provider_id);
            return;
        }
    }
    // Overwrite slot 0 if all 8 slots were full.
    model.ai_cred_pending[0].key = key;
    model.ai_cred_pending[0].kind = kind;
    copyIntoBuf(&model.ai_cred_pending[0].provider_id_buf, &model.ai_cred_pending[0].provider_id_len, provider_id);
}

fn takeAiPendingCred(model: *Model, key: u64) ?AiPendingCred {
    for (&model.ai_cred_pending) |*slot| {
        if (slot.kind != .none and slot.key == key) {
            const copy = slot.*;
            slot.* = .{};
            return copy;
        }
    }
    return null;
}

fn clearAiProviderRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.ai_provider_rows_data) |row| {
        if (row.id.len > 0) alloc.free(row.id);
        if (row.name.len > 0) alloc.free(row.name);
        if (row.model.len > 0) alloc.free(row.model);
        if (row.adapter_label.len > 0) alloc.free(row.adapter_label);
        if (row.tool_mode_label.len > 0) alloc.free(row.tool_mode_label);
        if (row.test_status_label.len > 0) alloc.free(row.test_status_label);
        if (row.cred_label.len > 0) alloc.free(row.cred_label);
    }
    if (model.ai_provider_rows_data.len > 0) alloc.free(model.ai_provider_rows_data);
    model.ai_provider_rows_data = &.{};
}

fn clearAiAttachedExcerptRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.ai_attached_excerpt_rows_data) |row| {
        if (row.title.len > 0) alloc.free(row.title);
        if (row.url.len > 0) alloc.free(row.url);
        if (row.source_kind.len > 0) alloc.free(row.source_kind);
        if (row.size_text.len > 0) alloc.free(row.size_text);
    }
    if (model.ai_attached_excerpt_rows_data.len > 0) alloc.free(model.ai_attached_excerpt_rows_data);
    model.ai_attached_excerpt_rows_data = &.{};
}

fn clearExaLeakRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.exa_leak_rows_data) |row| {
        if (row.kind_label.len > 0) alloc.free(row.kind_label);
        if (row.matched.len > 0) alloc.free(row.matched);
        if (row.reason.len > 0) alloc.free(row.reason);
    }
    if (model.exa_leak_rows_data.len > 0) alloc.free(model.exa_leak_rows_data);
    model.exa_leak_rows_data = &.{};
}

fn clearExaResultRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.exa_result_rows_data) |row| {
        if (row.title.len > 0) alloc.free(row.title);
        if (row.url.len > 0) alloc.free(row.url);
        if (row.domain.len > 0) alloc.free(row.domain);
        if (row.excerpt.len > 0) alloc.free(row.excerpt);
        if (row.freshness.len > 0) alloc.free(row.freshness);
    }
    if (model.exa_result_rows_data.len > 0) alloc.free(model.exa_result_rows_data);
    model.exa_result_rows_data = &.{};
    for (model.exa_stored_results) |*sr| sr.deinit(alloc);
    if (model.exa_stored_results.len > 0) alloc.free(model.exa_stored_results);
    model.exa_stored_results = &.{};
}

fn clearAiTranscriptRows(model: *Model) void {
    const alloc = std.heap.page_allocator;
    for (model.ai_transcript_rows_data) |row| {
        if (row.role_label.len > 0) alloc.free(row.role_label);
        if (row.text.len > 0) alloc.free(row.text);
        if (row.command.len > 0) alloc.free(row.command);
    }
    if (model.ai_transcript_rows_data.len > 0) alloc.free(model.ai_transcript_rows_data);
    model.ai_transcript_rows_data = &.{};
}

fn deinitAiModelViews(model: *Model) void {
    const alloc = std.heap.page_allocator;
    if (model.ai_providers_list.len > 0) {
        ai_ops.ai.provider.deinitList(alloc, model.ai_providers_list);
        model.ai_providers_list = &.{};
    }
    clearAiProviderRows(model);
    clearAiAttachedExcerptRows(model);
    clearExaLeakRows(model);
    clearExaResultRows(model);
    clearAiTranscriptRows(model);
}

fn extractDomainFromUrl(url: []const u8) []const u8 {
    var rest = url;
    if (std.mem.indexOf(u8, rest, "://")) |idx| {
        rest = rest[idx + 3 ..];
    }
    const end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    return rest[0..end];
}

fn parseCommaList(alloc: std.mem.Allocator, raw: []const u8, max_items: usize) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |item| alloc.free(item);
        out.deinit(alloc);
    }
    var it = std.mem.tokenizeAny(u8, raw, ",;\r\n ");
    while (it.next()) |tok| {
        const trimmed = std.mem.trim(u8, tok, " \t\r\n");
        if (trimmed.len == 0) continue;
        if (out.items.len >= max_items) break;
        try out.append(alloc, try alloc.dupe(u8, trimmed));
    }
    return out.toOwnedSlice(alloc);
}

fn reloadAiProviders(model: *Model) void {
    const alloc = std.heap.page_allocator;
    if (model.ai_providers_list.len > 0) {
        ai_ops.ai.provider.deinitList(alloc, model.ai_providers_list);
        model.ai_providers_list = &.{};
    }
    clearAiProviderRows(model);

    const ws = ai_workspace orelse {
        model.ai_selected_provider_label_len = 0;
        return;
    };

    const list = ws.listProviders() catch return;
    model.ai_providers_list = list;

    // Ensure selected provider stays valid or auto-select first provider.
    var selected_valid = false;
    const current_sel = model.ai_selected_provider_id_buf[0..model.ai_selected_provider_id_len];
    for (list) |p| {
        if (current_sel.len > 0 and std.mem.eql(u8, p.id, current_sel)) {
            selected_valid = true;
            break;
        }
    }
    if (!selected_valid and list.len > 0) {
        copyIntoBuf(&model.ai_selected_provider_id_buf, &model.ai_selected_provider_id_len, list[0].id);
        ws.selectProvider(list[0].id) catch {};
    } else if (list.len == 0) {
        model.ai_selected_provider_id_len = 0;
    }

    const active_id = model.ai_selected_provider_id_buf[0..model.ai_selected_provider_id_len];
    model.ai_selected_provider_label_len = 0;

    var rows: std.ArrayList(AiProviderViewRow) = .empty;
    for (list, 0..) |p, idx| {
        const is_sel = active_id.len > 0 and std.mem.eql(u8, p.id, active_id);
        if (is_sel) {
            var lbl_buf: [160]u8 = undefined;
            const lbl = std.fmt.bufPrint(&lbl_buf, "{s} · {s}", .{ p.name, p.model }) catch p.name;
            copyIntoBuf(&model.ai_selected_provider_label_buf, &model.ai_selected_provider_label_len, lbl);
        }
        const cred_status = ws.providerCredentialStatus(p.id) catch ai_ops.ai.credentials.Status.missing;
        const has_key = cred_status == .configured;
        const adapter_str: []const u8 = if (p.adapter == .openai_responses) "Responses" else "Chat Completions";
        const tool_str: []const u8 = if (p.tool_mode == .native_function) "Native tools" else "Structured";
        const test_str: []const u8 = switch (p.test_status) {
            .passed => "Passed",
            .failed => "Failed",
            .stale => "Stale",
            .untested => "Untested",
        };
        const cred_str: []const u8 = if (has_key) "Key set" else "No key";

        rows.append(alloc, .{
            .index = idx,
            .id = alloc.dupe(u8, p.id) catch continue,
            .name = alloc.dupe(u8, p.name) catch continue,
            .model = alloc.dupe(u8, p.model) catch continue,
            .adapter_label = alloc.dupe(u8, adapter_str) catch continue,
            .tool_mode_label = alloc.dupe(u8, tool_str) catch continue,
            .test_status_label = alloc.dupe(u8, test_str) catch continue,
            .cred_label = alloc.dupe(u8, cred_str) catch continue,
            .selected = is_sel,
            .test_passed = p.test_status == .passed,
            .test_failed = p.test_status == .failed,
            .has_key = has_key,
        }) catch {};
    }
    model.ai_provider_rows_data = rows.toOwnedSlice(alloc) catch &.{};
}

fn reloadExaConfig(model: *Model) void {
    const ws = ai_workspace orelse return;
    var cfg = ws.loadExaConfig() catch return;
    defer cfg.deinit(ws.allocator);

    model.exa_enabled_flag = cfg.enabled;
    model.exa_region_is_eu = cfg.region == .eu;
    model.exa_mode_is_lite = cfg.default_type == .lite;
    model.exa_key_bound = cfg.isCredentialBound();

    var dom_buf: [256]u8 = undefined;
    var dom_len: usize = 0;
    for (cfg.default_domains, 0..) |d, idx| {
        if (idx > 0) appendIntoBuf(&dom_buf, &dom_len, ", ");
        appendIntoBuf(&dom_buf, &dom_len, d);
    }
    model.exa_default_domains_buf.set(dom_buf[0..dom_len]);

    const status_str: []const u8 = switch (cfg.test_status) {
        .passed => "Last Exa connection test passed.",
        .failed => "Last Exa connection test failed.",
        .stale => "Exa region/key changed — re-test connection.",
        .untested => "Exa connection not tested yet.",
    };
    if (model.exa_test_status_len == 0) {
        copyIntoBuf(&model.exa_test_status_buf, &model.exa_test_status_len, status_str);
    }
}

fn rebuildAiAttachedExcerpts(model: *Model) void {
    clearAiAttachedExcerptRows(model);
    const ws = ai_workspace orelse {
        copyIntoBuf(&model.ai_web_budget_buf, &model.ai_web_budget_len, "0/5 excerpts · 0 B / 16 KiB cap");
        return;
    };
    const alloc = std.heap.page_allocator;
    var rows: std.ArrayList(AiAttachedExcerptRow) = .empty;
    var total_bytes: usize = 0;
    for (ws.attached_web_excerpts.items, 0..) |item, idx| {
        const bytes = item.url.len + item.title.len + item.excerpt.len;
        total_bytes += bytes;
        var sz_buf: [24]u8 = undefined;
        const sz_str = sftp_ops.formatSize(bytes, &sz_buf);
        const kind_str: []const u8 = if (item.source_kind == .search_highlight) "Search" else "Page";
        rows.append(alloc, .{
            .index = idx,
            .title = alloc.dupe(u8, if (item.title.len > 0) item.title else extractDomainFromUrl(item.url)) catch continue,
            .url = alloc.dupe(u8, item.url) catch continue,
            .source_kind = alloc.dupe(u8, kind_str) catch continue,
            .size_text = alloc.dupe(u8, sz_str) catch continue,
        }) catch {};
    }
    model.ai_attached_excerpt_rows_data = rows.toOwnedSlice(alloc) catch &.{};
    model.ai_disclosure_accepted_flag = ws.disclosure_accepted;

    var total_sz_buf: [24]u8 = undefined;
    const total_sz = sftp_ops.formatSize(total_bytes, &total_sz_buf);
    var budget_buf: [128]u8 = undefined;
    const budget = std.fmt.bufPrint(&budget_buf, "{d}/{d} excerpts · {s} / 16 KiB cap", .{
        ws.attached_web_excerpts.items.len,
        ai_ops.ai.types.max_exa_attached_sources,
        total_sz,
    }) catch "0/5 excerpts · 0 B / 16 KiB cap";
    copyIntoBuf(&model.ai_web_budget_buf, &model.ai_web_budget_len, budget);
}

fn rebuildAiTranscriptRows(model: *Model) void {
    clearAiTranscriptRows(model);
    const ws = ai_workspace orelse return;
    const alloc = std.heap.page_allocator;
    var rows: std.ArrayList(AiTranscriptViewRow) = .empty;
    for (ws.transcript.items, 0..) |entry, idx| {
        const role_label: []const u8 = switch (entry.role) {
            .user => "OPERATOR",
            .assistant => "ASSISTANT",
            .proposal => "COMMAND PROPOSAL",
            .question => "QUESTION",
            .web_tool => "EXA WEB TOOL",
            .system_notice => "SYSTEM",
        };
        const cmd_slice = entry.command orelse "";
        rows.append(alloc, .{
            .index = idx,
            .role_label = alloc.dupe(u8, role_label) catch continue,
            .text = alloc.dupe(u8, entry.text) catch continue,
            .command = if (cmd_slice.len > 0) (alloc.dupe(u8, cmd_slice) catch continue) else &.{},
            .has_command = cmd_slice.len > 0,
            .is_user = entry.role == .user,
            .is_assistant = entry.role == .assistant or entry.role == .question,
            .is_proposal = entry.role == .proposal,
            .is_web_tool = entry.role == .web_tool,
            .is_system = entry.role == .system_notice,
            .destructive = entry.destructive,
        }) catch {};
    }
    model.ai_transcript_rows_data = rows.toOwnedSlice(alloc) catch &.{};
}

fn syncAiContextSummary(model: *Model) void {
    if (model.activeSlot()) |slot| {
        const srv = findServer(model, slot.server_id);
        const session = &slot.session;
        var sbuf: [192]u8 = undefined;
        const sline = std.fmt.bufPrint(&sbuf, "{s} ({s}@{s}:{d}) · {s}", .{
            srv.name,
            srv.user,
            srv.host,
            srv.port,
            if (session.state == .ready) "Connected" else "Offline",
        }) catch srv.name;
        copyIntoBuf(&model.ai_context_server_buf, &model.ai_context_server_len, sline);

        const cpu_pct: u32 = @intFromFloat(@round(@max(0, @min(100, session.monitor_snapshot.cpu.utilization_pct orelse 0))));
        const mem_pct: u32 = if (session.monitor_snapshot.mem.total_bytes > 0)
            @intCast(@min(100, session.monitor_snapshot.mem.used_bytes * 100 / session.monitor_snapshot.mem.total_bytes))
        else
            0;
        const disk_pct: u32 = if (session.monitor_snapshot.disk.total_bytes > 0)
            @intCast(@min(100, session.monitor_snapshot.disk.used_bytes * 100 / session.monitor_snapshot.disk.total_bytes))
        else
            0;
        var mbuf: [192]u8 = undefined;
        const mline = std.fmt.bufPrint(&mbuf, "CPU {d}% ({d} cores) · Mem {d}% · Disk {d}% · Load {d:.2}", .{
            cpu_pct,
            session.monitor_snapshot.cpu.cores,
            mem_pct,
            disk_pct,
            session.monitor_snapshot.cpu.load_1,
        }) catch "Monitor snapshot ready";
        copyIntoBuf(&model.ai_context_monitor_buf, &model.ai_context_monitor_len, mline);

        if (session.logs_read_output.lines.len > 0) {
            var lbuf: [192]u8 = undefined;
            const lline = std.fmt.bufPrint(&lbuf, "{s} ({d} lines loaded)", .{
                session.logsSelectedPath(),
                session.logs_read_output.lines.len,
            }) catch "Recent logs ready";
            copyIntoBuf(&model.ai_context_logs_buf, &model.ai_context_logs_len, lline);
        } else {
            copyIntoBuf(&model.ai_context_logs_buf, &model.ai_context_logs_len, "No recent log lines loaded");
        }
    } else {
        copyIntoBuf(&model.ai_context_server_buf, &model.ai_context_server_len, "No active server tab open");
        copyIntoBuf(&model.ai_context_monitor_buf, &model.ai_context_monitor_len, "Open a server pane to include live telemetry");
        copyIntoBuf(&model.ai_context_logs_buf, &model.ai_context_logs_len, "No recent log lines loaded");
    }
    rebuildAiAttachedExcerpts(model);
}

fn reloadAiWorkspaceState(model: *Model) void {
    reloadAiProviders(model);
    reloadExaConfig(model);
    rebuildAiAttachedExcerpts(model);
    rebuildAiTranscriptRows(model);
    syncAiContextSummary(model);
}

fn requestStoredAiCredentials(model: *Model, fx: *Effects) void {
    // Load Exa API key from OS keychain.
    const exa_key = nextCredentialKey(model);
    recordAiPendingCred(model, exa_key, .exa_get, "");
    fx.credentialsGet(.{
        .key = exa_key,
        .credential_key = ai_ops.ai.credentials.exa_account,
        .on_result = Effects.credentialsMsg(.credential_result),
    });

    // Load API keys for configured AI providers (up to 6 at startup to fit pending slots).
    var count: usize = 0;
    for (model.ai_providers_list) |p| {
        if (count >= 6) break;
        const k = nextCredentialKey(model);
        var acct_buf: [160]u8 = undefined;
        const acct = aiProviderCredentialAccount(&acct_buf, p.id);
        recordAiPendingCred(model, k, .provider_get, p.id);
        fx.credentialsGet(.{
            .key = k,
            .credential_key = acct,
            .on_result = Effects.credentialsMsg(.credential_result),
        });
        count += 1;
    }
}

fn resetAiProviderForm(model: *Model) void {
    model.ai_provider_editing_id_len = 0;
    model.ai_provider_editing_rev = 0;
    model.ai_provider_form_open = false;
    model.ai_provider_adapter_is_chat = false;
    model.ai_provider_tool_is_native = true;
    model.ai_provider_name_buf.clear();
    model.ai_provider_base_url_buf.set("https://api.openai.com/v1");
    model.ai_provider_model_buf.set("gpt-5");
    model.ai_provider_apikey_buf.clear();
    model.ai_provider_error_len = 0;
    copyIntoBuf(&model.ai_provider_status_buf, &model.ai_provider_status_len, "Creating new AI provider.");
}

fn loadAiProviderIntoForm(model: *Model, index: usize) void {
    if (index >= model.ai_providers_list.len) return;
    const p = model.ai_providers_list[index];
    copyIntoBuf(&model.ai_provider_editing_id_buf, &model.ai_provider_editing_id_len, p.id);
    model.ai_provider_editing_rev = p.revision;
    model.ai_provider_adapter_is_chat = p.adapter == .openai_chat_completions;
    model.ai_provider_tool_is_native = p.tool_mode == .native_function;
    model.ai_provider_name_buf.set(p.name);
    model.ai_provider_base_url_buf.set(p.base_url);
    model.ai_provider_model_buf.set(p.model);
    model.ai_provider_apikey_buf.clear();
    model.ai_provider_error_len = 0;
    var sbuf: [256]u8 = undefined;
    const sline = std.fmt.bufPrint(&sbuf, "Editing provider \"{s}\" (rev {d}).", .{ p.name, p.revision }) catch "Editing provider.";
    copyIntoBuf(&model.ai_provider_status_buf, &model.ai_provider_status_len, sline);
}

fn selectAiProviderByIndex(model: *Model, index: usize) void {
    if (index >= model.ai_providers_list.len) return;
    const p = model.ai_providers_list[index];
    copyIntoBuf(&model.ai_selected_provider_id_buf, &model.ai_selected_provider_id_len, p.id);
    if (ai_workspace) |ws| {
        ws.selectProvider(p.id) catch {};
        model.ai_disclosure_accepted_flag = ws.disclosure_accepted;
    }
    loadAiProviderIntoForm(model, index);
    reloadAiProviders(model);
    showToast(model, "Selected AI provider");
}

fn saveAiProvider(model: *Model, fx: *Effects) void {
    const ws = ai_workspace orelse {
        copyIntoBuf(&model.ai_provider_error_buf, &model.ai_provider_error_len, "AI workspace not initialized");
        return;
    };
    const name = std.mem.trim(u8, model.ai_provider_name_buf.text(), " \t\r\n");
    const base_url = std.mem.trim(u8, model.ai_provider_base_url_buf.text(), " \t\r\n");
    const model_name = std.mem.trim(u8, model.ai_provider_model_buf.text(), " \t\r\n");
    if (name.len == 0 or base_url.len == 0 or model_name.len == 0) {
        copyIntoBuf(&model.ai_provider_error_buf, &model.ai_provider_error_len, "Name, base URL, and model are required.");
        return;
    }

    var op_buf: [64]u8 = undefined;
    const op_id = nextAiOpId(&op_buf, "save-prov");
    const editing_id: ?[]const u8 = if (model.ai_provider_editing_id_len > 0)
        model.ai_provider_editing_id_buf[0..model.ai_provider_editing_id_len]
    else
        null;
    const expected_rev: ?u64 = if (editing_id != null) model.ai_provider_editing_rev else null;

    const adapter: ai_ops.ai.provider.Adapter = if (model.ai_provider_adapter_is_chat) .openai_chat_completions else .openai_responses;
    const tool_mode: ai_ops.ai.types.ToolMode = if (model.ai_provider_tool_is_native) .native_function else .structured_result;
    const instruction_role: ?ai_ops.ai.provider.InstructionRole = if (adapter == .openai_chat_completions and tool_mode == .structured_result) .system else null;
    const structured_output: ?ai_ops.ai.provider.StructuredOutput = if (adapter == .openai_chat_completions and tool_mode == .structured_result) .json_schema else null;

    var saved = ws.saveProvider(op_id, .{
        .id = editing_id,
        .name = name,
        .adapter = adapter,
        .tool_mode = tool_mode,
        .base_url = base_url,
        .model = model_name,
        .instruction_role = instruction_role,
        .structured_output = structured_output,
    }, expected_rev) catch |err| {
        var ebuf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&ebuf, "Failed to save provider: {s}", .{@errorName(err)}) catch "Failed to save provider";
        copyIntoBuf(&model.ai_provider_error_buf, &model.ai_provider_error_len, msg);
        return;
    };
    defer saved.deinit(ws.allocator);

    model.ai_provider_error_len = 0;
    copyIntoBuf(&model.ai_provider_editing_id_buf, &model.ai_provider_editing_id_len, saved.id);
    model.ai_provider_editing_rev = saved.revision;
    copyIntoBuf(&model.ai_selected_provider_id_buf, &model.ai_selected_provider_id_len, saved.id);
    ws.selectProvider(saved.id) catch {};

    // If operator also entered an API key in the form, store it via OS keychain right away.
    const api_key = std.mem.trim(u8, model.ai_provider_apikey_buf.text(), " \t\r\n");
    if (api_key.len > 0) {
        saveAiProviderKeyForId(model, fx, saved.id, api_key);
    }

    reloadAiProviders(model);
    model.ai_provider_form_open = false;
    copyIntoBuf(&model.ai_provider_status_buf, &model.ai_provider_status_len, "Provider saved to ai.json (metadata only).");
    showToast(model, "AI provider saved");
}

fn saveAiProviderKeyForId(model: *Model, fx: *Effects, provider_id: []const u8, secret: []const u8) void {
    const ws = ai_workspace orelse return;
    ws.injectProviderSecret(provider_id, secret) catch |err| {
        var ebuf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&ebuf, "Failed to bind key: {s}", .{@errorName(err)}) catch "Failed to bind key";
        copyIntoBuf(&model.ai_provider_error_buf, &model.ai_provider_error_len, msg);
        return;
    };
    var acct_buf: [160]u8 = undefined;
    const acct = aiProviderCredentialAccount(&acct_buf, provider_id);
    const key = nextCredentialKey(model);
    recordAiPendingCred(model, key, .provider_set, provider_id);
    fx.credentialsSet(.{
        .key = key,
        .credential_key = acct,
        .secret = secret,
        .on_result = Effects.credentialsMsg(.credential_result),
    });
    model.ai_provider_apikey_buf.clear();
    model.ai_provider_error_len = 0;
    copyIntoBuf(&model.ai_provider_status_buf, &model.ai_provider_status_len, "Provider API key saved to OS keychain.");
    reloadAiProviders(model);
}

fn saveAiProviderKey(model: *Model, fx: *Effects) void {
    const pid = if (model.ai_provider_editing_id_len > 0)
        model.ai_provider_editing_id_buf[0..model.ai_provider_editing_id_len]
    else if (model.ai_selected_provider_id_len > 0)
        model.ai_selected_provider_id_buf[0..model.ai_selected_provider_id_len]
    else {
        copyIntoBuf(&model.ai_provider_error_buf, &model.ai_provider_error_len, "Save or select a provider before saving its API key.");
        return;
    };
    const secret = std.mem.trim(u8, model.ai_provider_apikey_buf.text(), " \t\r\n");
    if (secret.len == 0) {
        copyIntoBuf(&model.ai_provider_error_buf, &model.ai_provider_error_len, "Enter an API key first.");
        return;
    }
    saveAiProviderKeyForId(model, fx, pid, secret);
    showToast(model, "Provider API key saved");
}

fn forgetAiProviderKey(model: *Model, fx: *Effects) void {
    const ws = ai_workspace orelse return;
    const pid = if (model.ai_provider_editing_id_len > 0)
        model.ai_provider_editing_id_buf[0..model.ai_provider_editing_id_len]
    else if (model.ai_selected_provider_id_len > 0)
        model.ai_selected_provider_id_buf[0..model.ai_selected_provider_id_len]
    else
        return;
    ws.deleteProviderSecret(pid) catch {};
    var acct_buf: [160]u8 = undefined;
    const acct = aiProviderCredentialAccount(&acct_buf, pid);
    const key = nextCredentialKey(model);
    recordAiPendingCred(model, key, .provider_delete, pid);
    fx.credentialsDelete(.{
        .key = key,
        .credential_key = acct,
        .on_result = Effects.credentialsMsg(.credential_result),
    });
    model.ai_provider_apikey_buf.clear();
    reloadAiProviders(model);
    copyIntoBuf(&model.ai_provider_status_buf, &model.ai_provider_status_len, "Provider API key removed from OS keychain.");
    showToast(model, "Provider key removed");
}

fn deleteAiProvider(model: *Model, fx: *Effects) void {
    const ws = ai_workspace orelse return;
    const pid = if (model.ai_provider_editing_id_len > 0)
        model.ai_provider_editing_id_buf[0..model.ai_provider_editing_id_len]
    else if (model.ai_selected_provider_id_len > 0)
        model.ai_selected_provider_id_buf[0..model.ai_selected_provider_id_len]
    else
        return;

    var rev: u64 = model.ai_provider_editing_rev;
    if (rev == 0) {
        for (model.ai_providers_list) |p| {
            if (std.mem.eql(u8, p.id, pid)) {
                rev = p.revision;
                break;
            }
        }
    }
    var op_buf: [64]u8 = undefined;
    const op_id = nextAiOpId(&op_buf, "del-prov");
    ws.deleteProvider(op_id, pid, rev) catch |err| {
        var ebuf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&ebuf, "Failed to delete provider: {s}", .{@errorName(err)}) catch "Failed to delete provider";
        copyIntoBuf(&model.ai_provider_error_buf, &model.ai_provider_error_len, msg);
        return;
    };

    var acct_buf: [160]u8 = undefined;
    const acct = aiProviderCredentialAccount(&acct_buf, pid);
    const key = nextCredentialKey(model);
    recordAiPendingCred(model, key, .provider_delete, pid);
    fx.credentialsDelete(.{
        .key = key,
        .credential_key = acct,
        .on_result = Effects.credentialsMsg(.credential_result),
    });

    resetAiProviderForm(model);
    reloadAiProviders(model);
    copyIntoBuf(&model.ai_provider_status_buf, &model.ai_provider_status_len, "Provider deleted.");
    showToast(model, "AI provider deleted");
}

fn startAiProviderTest(model: *Model) void {
    const ws = ai_workspace orelse return;
    const pid = if (model.ai_provider_editing_id_len > 0)
        model.ai_provider_editing_id_buf[0..model.ai_provider_editing_id_len]
    else if (model.ai_selected_provider_id_len > 0)
        model.ai_selected_provider_id_buf[0..model.ai_selected_provider_id_len]
    else {
        copyIntoBuf(&model.ai_provider_test_status_buf, &model.ai_provider_test_status_len, "Select or save a provider first.");
        return;
    };
    var op_buf: [64]u8 = undefined;
    const op_id = nextAiOpId(&op_buf, "test-prov");
    _ = ws.startProviderTest(op_id, pid) catch |err| {
        var ebuf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&ebuf, "Provider test could not start: {s}", .{@errorName(err)}) catch "Provider test failed to start";
        copyIntoBuf(&model.ai_provider_test_status_buf, &model.ai_provider_test_status_len, msg);
        return;
    };
    copyIntoBuf(&model.ai_provider_test_op_buf, &model.ai_provider_test_op_len, op_id);
    model.ai_provider_test_cursor = 0;
    model.ai_provider_test_running = true;
    copyIntoBuf(&model.ai_provider_test_status_buf, &model.ai_provider_test_status_len, "Testing provider connectivity...");
}

fn saveExaConfig(model: *Model) void {
    const ws = ai_workspace orelse return;
    const alloc = std.heap.page_allocator;
    const owned_domains = parseCommaList(alloc, model.exa_default_domains_buf.text(), ai_ops.ai.types.max_exa_domains) catch {
        copyIntoBuf(&model.exa_config_status_buf, &model.exa_config_status_len, "Invalid default domains.");
        return;
    };
    defer {
        for (owned_domains) |d| alloc.free(d);
        if (owned_domains.len > 0) alloc.free(owned_domains);
    }
    const domain_slices = alloc.alloc([]const u8, owned_domains.len) catch return;
    defer if (domain_slices.len > 0) alloc.free(domain_slices);
    for (owned_domains, 0..) |d, i| domain_slices[i] = d;

    var saved = ws.saveExaConfig(.{
        .enabled = model.exa_enabled_flag,
        .region = if (model.exa_region_is_eu) .eu else .us,
        .default_type = if (model.exa_mode_is_lite) .lite else .auto,
        .max_results = 5,
        .max_chars_per_result = 1500,
        .default_domains = domain_slices,
    }) catch |err| {
        var ebuf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&ebuf, "Failed to save Exa config: {s}", .{@errorName(err)}) catch "Failed to save Exa config";
        copyIntoBuf(&model.exa_config_status_buf, &model.exa_config_status_len, msg);
        return;
    };
    defer saved.deinit(ws.allocator);

    model.exa_key_bound = saved.isCredentialBound();
    const note = if (model.exa_region_is_eu and !model.exa_key_bound)
        "Saved EU Residency (api.eu.exa.ai) — re-save EU Exa API key to confirm region binding."
    else if (model.exa_region_is_eu)
        "Saved Exa config (EU Residency · api.eu.exa.ai)."
    else
        "Saved Exa config (Global · api.exa.ai).";
    copyIntoBuf(&model.exa_config_status_buf, &model.exa_config_status_len, note);
    showToast(model, "Exa config saved");
}

fn saveExaApiKey(model: *Model, fx: *Effects) void {
    const ws = ai_workspace orelse return;
    const secret = std.mem.trim(u8, model.exa_apikey_buf.text(), " \t\r\n");
    if (secret.len == 0) {
        copyIntoBuf(&model.exa_config_status_buf, &model.exa_config_status_len, "Enter an Exa API key first.");
        return;
    }
    var bound = ws.injectExaSecret(secret) catch |err| {
        var ebuf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&ebuf, "Failed to bind Exa key: {s}", .{@errorName(err)}) catch "Failed to bind Exa key";
        copyIntoBuf(&model.exa_config_status_buf, &model.exa_config_status_len, msg);
        return;
    };
    defer bound.deinit(ws.allocator);

    const key = nextCredentialKey(model);
    recordAiPendingCred(model, key, .exa_set, "");
    fx.credentialsSet(.{
        .key = key,
        .credential_key = ai_ops.ai.credentials.exa_account,
        .secret = secret,
        .on_result = Effects.credentialsMsg(.credential_result),
    });
    model.exa_apikey_buf.clear();
    model.exa_key_bound = bound.isCredentialBound();
    copyIntoBuf(&model.exa_config_status_buf, &model.exa_config_status_len, "Exa API key saved to OS keychain and bound to current region.");
    showToast(model, "Exa API key saved");
}

fn forgetExaApiKey(model: *Model, fx: *Effects) void {
    const ws = ai_workspace orelse return;
    var unbound = ws.deleteExaSecret() catch null;
    if (unbound) |*c| c.deinit(ws.allocator);

    const key = nextCredentialKey(model);
    recordAiPendingCred(model, key, .exa_delete, "");
    fx.credentialsDelete(.{
        .key = key,
        .credential_key = ai_ops.ai.credentials.exa_account,
        .on_result = Effects.credentialsMsg(.credential_result),
    });
    model.exa_apikey_buf.clear();
    model.exa_key_bound = false;
    copyIntoBuf(&model.exa_config_status_buf, &model.exa_config_status_len, "Exa API key removed from OS keychain.");
    showToast(model, "Exa API key forgotten");
}

fn exaWorkerMain(worker: *ExaWorker) void {
    const ws = worker.ws;
    defer worker.secret.clear();
    switch (worker.kind) {
        .test_connection => {
            if (ws.testExaConnectionWithSecret(&worker.secret, &worker.cancellation)) |res| {
                worker.test_result = res;
                worker.ok = true;
            } else |err| {
                worker.ok = false;
                worker.setError(@errorName(err));
            }
        },
        .search => {
            const alloc = worker.allocator;
            const domain_slices = alloc.alloc([]const u8, worker.domains.len) catch {
                worker.ok = false;
                worker.setError("OutOfMemory");
                worker.done.store(true, .release);
                return;
            };
            defer if (domain_slices.len > 0) alloc.free(domain_slices);
            for (worker.domains, 0..) |d, i| domain_slices[i] = d;

            var cfg = ws.loadExaConfig() catch ai_ops.ai.exa.ExaConfig{};
            defer cfg.deinit(ws.allocator);

            if (ws.searchWebWithSecret(&worker.secret, .{
                .query = worker.query,
                .search_type = cfg.default_type,
                .num_results = cfg.max_results,
                .max_characters = cfg.max_chars_per_result,
                .include_domains = domain_slices,
            }, &worker.cancellation)) |resp| {
                worker.search_response = resp;
                worker.ok = true;
            } else |err| {
                worker.ok = false;
                worker.setError(@errorName(err));
            }
        },
        .fetch_urls => {
            const alloc = worker.allocator;
            const url_slices = alloc.alloc([]const u8, worker.urls.len) catch {
                worker.ok = false;
                worker.setError("OutOfMemory");
                worker.done.store(true, .release);
                return;
            };
            defer if (url_slices.len > 0) alloc.free(url_slices);
            for (worker.urls, 0..) |u, i| url_slices[i] = u;

            if (ws.fetchWebUrlsWithSecret(&worker.secret, .{
                .urls = url_slices,
                .view = .highlights,
                .max_characters = 4000,
            }, &worker.cancellation)) |resp| {
                worker.contents_response = resp;
                worker.ok = true;
            } else |err| {
                worker.ok = false;
                worker.setError(@errorName(err));
            }
        },
        .web_tool_proposal => {
            if (ws.approveAndExecuteWebToolWithSecret(&worker.secret, worker.proposal_id, worker.edited_query, &worker.cancellation)) |_| {
                worker.ok = true;
            } else |err| {
                worker.ok = false;
                worker.setError(@errorName(err));
            }
        },
    }
    worker.done.store(true, .release);
}

fn spawnExaWorker(model: *Model, worker: *ExaWorker) bool {
    if (exa_worker != null) {
        worker.deinitAndDestroy();
        copyIntoBuf(&model.exa_lookup_error_buf, &model.exa_lookup_error_len, "An Exa request is already running.");
        return false;
    }
    worker.secret = worker.ws.copyExaSecret() catch |err| {
        worker.deinitAndDestroy();
        var ebuf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&ebuf, "Exa API key unavailable: {s}", .{@errorName(err)}) catch "Exa API key unavailable";
        copyIntoBuf(&model.exa_lookup_error_buf, &model.exa_lookup_error_len, msg);
        copyIntoBuf(&model.exa_test_status_buf, &model.exa_test_status_len, msg);
        return false;
    };
    worker.thread = std.Thread.spawn(.{}, exaWorkerMain, .{worker}) catch |err| {
        worker.deinitAndDestroy();
        var ebuf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&ebuf, "Failed to start Exa worker: {s}", .{@errorName(err)}) catch "Failed to start Exa worker";
        copyIntoBuf(&model.exa_lookup_error_buf, &model.exa_lookup_error_len, msg);
        return false;
    };
    exa_worker = worker;
    return true;
}

fn startExaTestConnection(model: *Model) void {
    const ws = ai_workspace orelse return;
    if (exa_worker != null) {
        copyIntoBuf(&model.exa_test_status_buf, &model.exa_test_status_len, "Wait for active Exa request to finish.");
        return;
    }
    const alloc = std.heap.page_allocator;
    const worker = alloc.create(ExaWorker) catch return;
    worker.* = .{ .allocator = alloc, .ws = ws, .kind = .test_connection };
    if (spawnExaWorker(model, worker)) {
        model.exa_test_running = true;
        copyIntoBuf(&model.exa_test_status_buf, &model.exa_test_status_len, "Testing Exa connection...");
    }
}

fn activeServerHostInfo(model: *const Model) struct { name: ?[]const u8, host: ?[]const u8 } {
    if (model.activeSlot()) |slot| {
        const srv = findServer(model, slot.server_id);
        return .{
            .name = if (srv.name.len > 0) srv.name else null,
            .host = if (srv.host.len > 0) srv.host else null,
        };
    }
    return .{ .name = null, .host = null };
}

fn leakKindLabel(kind: ai_ops.ai.exa.LeakKind) []const u8 {
    return switch (kind) {
        .private_ip => "Private IP",
        .internal_hostname => "Internal Host",
        .active_server_host => "Active Server",
        .secret_pem => "PEM Private Key",
        .secret_jwt => "JWT Token",
        .secret_token => "API Token",
        .secret_assignment => "Credential",
    };
}

fn runExaLookupWithGuard(model: *Model, bypass_leak_guard: bool) void {
    const ws = ai_workspace orelse {
        copyIntoBuf(&model.exa_lookup_error_buf, &model.exa_lookup_error_len, "AI workspace not initialized.");
        return;
    };
    const raw_query = std.mem.trim(u8, model.exa_query_buf.text(), " \t\r\n");
    if (raw_query.len == 0) {
        copyIntoBuf(&model.exa_lookup_error_buf, &model.exa_lookup_error_len, "Enter a search query or public https:// URL.");
        return;
    }
    model.exa_lookup_error_len = 0;

    if (!bypass_leak_guard) {
        const info = activeServerHostInfo(model);
        var report = ws.scanExaQuery(raw_query, info.name, info.host) catch {
            copyIntoBuf(&model.exa_lookup_error_buf, &model.exa_lookup_error_len, "Leak scan failed.");
            return;
        };
        defer report.deinit(ws.allocator);

        if (report.hasLeaks()) {
            clearExaLeakRows(model);
            const alloc = std.heap.page_allocator;
            var rows: std.ArrayList(ExaLeakViewRow) = .empty;
            for (report.findings, 0..) |f, idx| {
                rows.append(alloc, .{
                    .index = idx,
                    .kind_label = alloc.dupe(u8, leakKindLabel(f.kind)) catch continue,
                    .matched = alloc.dupe(u8, f.matched) catch continue,
                    .reason = alloc.dupe(u8, f.reason) catch continue,
                }) catch {};
            }
            model.exa_leak_rows_data = rows.toOwnedSlice(alloc) catch &.{};
            model.exa_leak_warning_open = true;
            copyIntoBuf(&model.exa_lookup_status_buf, &model.exa_lookup_status_len, "Query blocked by local leak scanner — redact or confirm before sending.");
            return;
        }
    }

    model.exa_leak_warning_open = false;
    clearExaLeakRows(model);

    const alloc = std.heap.page_allocator;
    const worker = alloc.create(ExaWorker) catch return;
    if (model.exa_lookup_is_fetch) {
        const urls = parseCommaList(alloc, raw_query, ai_ops.ai.types.max_exa_urls_per_fetch) catch {
            alloc.destroy(worker);
            copyIntoBuf(&model.exa_lookup_error_buf, &model.exa_lookup_error_len, "Failed to parse URLs.");
            return;
        };
        worker.* = .{
            .allocator = alloc,
            .ws = ws,
            .kind = .fetch_urls,
            .urls = urls,
        };
        if (spawnExaWorker(model, worker)) {
            model.exa_lookup_running = true;
            copyIntoBuf(&model.exa_lookup_status_buf, &model.exa_lookup_status_len, "Fetching URL contents via Exa...");
        }
    } else {
        const qcopy = alloc.dupe(u8, raw_query) catch {
            alloc.destroy(worker);
            return;
        };
        const domains: [][]u8 = parseCommaList(alloc, model.exa_domains_buf.text(), ai_ops.ai.types.max_exa_domains) catch &.{};
        worker.* = .{
            .allocator = alloc,
            .ws = ws,
            .kind = .search,
            .query = qcopy,
            .domains = domains,
        };
        if (spawnExaWorker(model, worker)) {
            model.exa_lookup_running = true;
            copyIntoBuf(&model.exa_lookup_status_buf, &model.exa_lookup_status_len, "Searching Exa web & docs...");
        }
    }
}

fn redactAndRunExaLookup(model: *Model) void {
    const ws = ai_workspace orelse return;
    const info = activeServerHostInfo(model);
    const redacted = ws.redactExaQuery(model.exa_query_buf.text(), info.name, info.host) catch return;
    defer ws.allocator.free(redacted);
    model.exa_query_buf.set(redacted);
    model.exa_leak_warning_open = false;
    clearExaLeakRows(model);
    runExaLookupWithGuard(model, true);
}

fn cancelActiveExaWorker(model: *Model) void {
    if (exa_worker) |worker| {
        worker.cancellation.cancel();
        copyIntoBuf(&model.exa_lookup_status_buf, &model.exa_lookup_status_len, "Canceling Exa request...");
    }
}

fn joinExaHighlightsPreview(alloc: std.mem.Allocator, highlights: []const []const u8, fallback_text: ?[]const u8) ![]u8 {
    if (highlights.len == 0) {
        return alloc.dupe(u8, fallback_text orelse "");
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (highlights, 0..) |h, idx| {
        if (idx > 0) try out.appendSlice(alloc, " ... ");
        try out.appendSlice(alloc, h);
    }
    return out.toOwnedSlice(alloc);
}

fn populateExaSearchResults(model: *Model, resp: *const ai_ops.ai.exa.SearchResponse) void {
    clearExaResultRows(model);
    const alloc = std.heap.page_allocator;
    var rows: std.ArrayList(ExaResultViewRow) = .empty;
    var stored: std.ArrayList(ExaStoredResult) = .empty;

    for (resp.results, 0..) |r, idx| {
        const full_excerpt = joinExaHighlightsPreview(alloc, r.highlights, r.text) catch continue;
        const preview = singleLinePreview(full_excerpt, 240);
        const domain = extractDomainFromUrl(r.url);
        const title = if (r.title.len > 0) r.title else domain;

        stored.append(alloc, .{
            .url = alloc.dupe(u8, r.url) catch {
                alloc.free(full_excerpt);
                continue;
            },
            .title = alloc.dupe(u8, title) catch {
                alloc.free(full_excerpt);
                continue;
            },
            .published_date = if (r.published_date) |d| (alloc.dupe(u8, d) catch null) else null,
            .source_kind = .search_highlight,
            .source_freshness = null,
            .excerpt = full_excerpt,
        }) catch {
            alloc.free(full_excerpt);
            continue;
        };

        rows.append(alloc, .{
            .index = idx,
            .title = alloc.dupe(u8, title) catch continue,
            .url = alloc.dupe(u8, r.url) catch continue,
            .domain = alloc.dupe(u8, domain) catch continue,
            .excerpt = alloc.dupe(u8, preview) catch continue,
            .freshness = if (resp.from_cache) (alloc.dupe(u8, "cached") catch &.{}) else &.{},
            .has_freshness = resp.from_cache,
        }) catch {};
    }
    model.exa_stored_results = stored.toOwnedSlice(alloc) catch &.{};
    model.exa_result_rows_data = rows.toOwnedSlice(alloc) catch &.{};

    var sbuf: [256]u8 = undefined;
    const status = if (resp.cost_dollars) |cost|
        std.fmt.bufPrint(&sbuf, "Found {d} results (${d:.4}){s}", .{ resp.results.len, cost, if (resp.from_cache) " · cached" else "" }) catch "Search complete"
    else
        std.fmt.bufPrint(&sbuf, "Found {d} results{s}", .{ resp.results.len, if (resp.from_cache) " · cached" else "" }) catch "Search complete";
    copyIntoBuf(&model.exa_lookup_status_buf, &model.exa_lookup_status_len, status);
}

fn populateExaContentsResults(model: *Model, resp: *const ai_ops.ai.exa.ContentsResponse) void {
    clearExaResultRows(model);
    const alloc = std.heap.page_allocator;
    var rows: std.ArrayList(ExaResultViewRow) = .empty;
    var stored: std.ArrayList(ExaStoredResult) = .empty;

    for (resp.results, 0..) |r, idx| {
        const full_excerpt = joinExaHighlightsPreview(alloc, r.highlights, r.text) catch continue;
        const preview = singleLinePreview(full_excerpt, 240);
        const domain = extractDomainFromUrl(r.url);
        const title = if (r.title.len > 0) r.title else domain;
        const fresh: ?[]const u8 = if (idx < resp.statuses.len) resp.statuses[idx].source else null;

        stored.append(alloc, .{
            .url = alloc.dupe(u8, r.url) catch {
                alloc.free(full_excerpt);
                continue;
            },
            .title = alloc.dupe(u8, title) catch {
                alloc.free(full_excerpt);
                continue;
            },
            .published_date = if (r.published_date) |d| (alloc.dupe(u8, d) catch null) else null,
            .source_kind = .fetched_page,
            .source_freshness = if (fresh) |f| (alloc.dupe(u8, f) catch null) else null,
            .excerpt = full_excerpt,
        }) catch {
            alloc.free(full_excerpt);
            continue;
        };

        rows.append(alloc, .{
            .index = idx,
            .title = alloc.dupe(u8, title) catch continue,
            .url = alloc.dupe(u8, r.url) catch continue,
            .domain = alloc.dupe(u8, domain) catch continue,
            .excerpt = alloc.dupe(u8, preview) catch continue,
            .freshness = if (fresh) |f| (alloc.dupe(u8, f) catch &.{}) else &.{},
            .has_freshness = fresh != null,
        }) catch {};
    }
    model.exa_stored_results = stored.toOwnedSlice(alloc) catch &.{};
    model.exa_result_rows_data = rows.toOwnedSlice(alloc) catch &.{};

    var sbuf: [256]u8 = undefined;
    const status = std.fmt.bufPrint(&sbuf, "Fetched {d} page(s) via Exa /contents", .{resp.results.len}) catch "Fetch complete";
    copyIntoBuf(&model.exa_lookup_status_buf, &model.exa_lookup_status_len, status);
}

fn attachExaResultByIndex(model: *Model, index: usize) void {
    const ws = ai_workspace orelse return;
    if (index >= model.exa_stored_results.len) return;
    const sr = &model.exa_stored_results[index];
    const excerpt = ai_ops.ai.exa.WebExcerpt{
        .url = sr.url,
        .title = sr.title,
        .published_date = sr.published_date,
        .source_kind = sr.source_kind,
        .source_freshness = sr.source_freshness,
        .excerpt = sr.excerpt,
    };
    ws.attachWebExcerpt(excerpt) catch |err| {
        var ebuf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&ebuf, "Cannot attach excerpt: {s}", .{@errorName(err)}) catch "Cannot attach excerpt";
        copyIntoBuf(&model.exa_lookup_error_buf, &model.exa_lookup_error_len, msg);
        return;
    };
    rebuildAiAttachedExcerpts(model);
    showToast(model, "Attached web excerpt to reviewed context");
}

fn computeCommandSha256Into(cmd: []const u8, dest: *[64]u8, len_out: *usize) void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(cmd, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    @memcpy(dest[0..64], &hex);
    len_out.* = 64;
}

fn buildCurrentServerContextSnapshot(model: *const Model, log_buf: []u8) ai_ops.ai.context.ServerContextSnapshot {
    if (model.activeSlot()) |slot| {
        const srv = findServer(model, slot.server_id);
        const session = &slot.session;
        var log_len: usize = 0;
        var log_source: ?[]const u8 = null;
        if (model.ai_include_logs_flag and session.logs_read_output.lines.len > 0) {
            log_source = session.logsSelectedPath();
            const start = if (session.logs_read_output.lines.len > 40) session.logs_read_output.lines.len - 40 else 0;
            for (session.logs_read_output.lines[start..]) |line| {
                appendIntoBuf(log_buf, &log_len, line.text);
                appendIntoBuf(log_buf, &log_len, "\n");
            }
        }
        return .{
            .server_id = srv.id,
            .hostname = srv.name,
            .os_release = "",
            .monitor_summary = model.ai_context_monitor_summary(),
            .log_source = log_source,
            .log_excerpt = log_buf[0..log_len],
            .partial = session.state != .ready,
        };
    }
    return .{
        .server_id = "local",
        .hostname = "workspace",
        .monitor_summary = model.ai_context_monitor_summary(),
        .partial = true,
    };
}

fn sendAiComposerMessage(model: *Model) void {
    const ws = ai_workspace orelse {
        copyIntoBuf(&model.ai_error_buf, &model.ai_error_len, "AI workspace is not initialized.");
        return;
    };
    const msg_text = std.mem.trim(u8, model.ai_composer_buf.text(), " \t\r\n");
    if (msg_text.len == 0) return;
    if (model.ai_turn_running) {
        copyIntoBuf(&model.ai_error_buf, &model.ai_error_len, "Wait for the current turn to complete or cancel it.");
        return;
    }
    if (!model.ai_disclosure_accepted_flag) {
        copyIntoBuf(&model.ai_error_buf, &model.ai_error_len, "Confirm 'Context reviewed before sending' in the Reviewed Context panel first.");
        return;
    }
    if (model.ai_selected_provider_id_len == 0) {
        copyIntoBuf(&model.ai_error_buf, &model.ai_error_len, "Configure and select an AI provider in Settings -> AI & Exa.");
        return;
    }

    ws.setDisclosureAccepted(true);
    syncAiContextSummary(model);

    var log_excerpt_buf: [8192]u8 = undefined;
    const snap = buildCurrentServerContextSnapshot(model, &log_excerpt_buf);
    const conn_id: u64 = if (model.activeSession()) |s| s.terminal_key else 0;
    const provider_id = model.ai_selected_provider_id_buf[0..model.ai_selected_provider_id_len];

    var op_buf: [64]u8 = undefined;
    const op_id = nextAiOpId(&op_buf, "turn");

    const admission = ws.startTurn(op_id, provider_id, conn_id, msg_text, snap) catch |err| {
        var ebuf: [256]u8 = undefined;
        const emsg = std.fmt.bufPrint(&ebuf, "Could not start AI turn: {s}", .{@errorName(err)}) catch "Could not start AI turn";
        copyIntoBuf(&model.ai_error_buf, &model.ai_error_len, emsg);
        return;
    };

    model.ai_error_len = 0;
    model.ai_composer_buf.clear();
    copyIntoBuf(&model.ai_active_turn_id_buf, &model.ai_active_turn_id_len, admission.turn_id);
    model.ai_active_turn_cursor = 0;
    model.ai_turn_running = true;
    copyIntoBuf(&model.ai_turn_status_buf, &model.ai_turn_status_len, "Thinking...");
    rebuildAiTranscriptRows(model);
}

fn cancelActiveAiTurn(model: *Model) void {
    const ws = ai_workspace orelse return;
    if (!model.ai_turn_running or model.ai_active_turn_id_len == 0) return;
    _ = ws.cancelTurn(model.ai_active_turn_id_buf[0..model.ai_active_turn_id_len]) catch {};
    copyIntoBuf(&model.ai_turn_status_buf, &model.ai_turn_status_len, "Canceling turn...");
}

fn clearAiConversation(model: *Model) void {
    if (ai_workspace) |ws| {
        for (ws.transcript.items) |*t| t.deinit(ws.allocator);
        ws.transcript.clearRetainingCapacity();
        if (ws.active_thread_id) |tid| {
            ws.allocator.free(tid);
            ws.active_thread_id = null;
        }
        for (ws.web_tool_proposals.items) |*p| p.deinit(ws.allocator);
        ws.web_tool_proposals.clearRetainingCapacity();
    }
    model.ai_cmd_proposal_active = false;
    model.ai_cmd_proposal_running = false;
    model.ai_web_proposal_active = false;
    model.ai_web_proposal_running = false;
    model.ai_error_len = 0;
    copyIntoBuf(&model.ai_turn_status_buf, &model.ai_turn_status_len, "Conversation cleared");
    rebuildAiTranscriptRows(model);
}

pub fn setAiCommandProposalForTest(
    model: *Model,
    proposal_id: []const u8,
    command: []const u8,
    rationale: []const u8,
    model_destructive: bool,
    needs_sudo: bool,
) void {
    activateAiCommandProposal(model, proposal_id, 1, false, command, null, rationale, model_destructive, needs_sudo);
}

fn activateAiCommandProposal(
    model: *Model,
    proposal_id: []const u8,
    revision: u64,
    from_coordinator: bool,
    command: []const u8,
    provided_sha256: ?[]const u8,
    rationale: []const u8,
    model_destructive: bool,
    needs_sudo: bool,
) void {
    copyIntoBuf(&model.ai_cmd_proposal_id_buf, &model.ai_cmd_proposal_id_len, proposal_id);
    model.ai_cmd_proposal_revision = revision;
    model.ai_cmd_proposal_from_coordinator = from_coordinator;
    model.ai_cmd_proposal_command.set(command);
    if (provided_sha256) |h| {
        copyIntoBuf(&model.ai_cmd_proposal_sha256_buf, &model.ai_cmd_proposal_sha256_len, h);
    } else {
        computeCommandSha256Into(command, &model.ai_cmd_proposal_sha256_buf, &model.ai_cmd_proposal_sha256_len);
    }
    copyIntoBuf(&model.ai_cmd_proposal_rationale_buf, &model.ai_cmd_proposal_rationale_len, rationale);
    model.ai_cmd_proposal_model_destructive = model_destructive;
    model.ai_cmd_proposal_destructive = model_destructive or ai_ops.Workspace.isDestructiveCommand(command);
    model.ai_cmd_proposal_needs_sudo = needs_sudo;
    model.ai_cmd_destructive_ack = false;
    model.ai_cmd_proposal_running = false;
    model.ai_cmd_proposal_active = true;
    model.ai_error_len = 0;

    if (ai_workspace) |ws| {
        ws.appendTranscript(
            .proposal,
            rationale,
            command,
            model.ai_cmd_proposal_sha256_buf[0..model.ai_cmd_proposal_sha256_len],
            model.ai_cmd_proposal_destructive,
            needs_sudo,
        ) catch {};
        rebuildAiTranscriptRows(model);
    }
}

fn editAiCommandProposal(model: *Model, edit: canvas.TextInputEvent) void {
    model.ai_cmd_proposal_command.apply(edit);
    const cmd = model.ai_cmd_proposal_command.text();
    model.ai_cmd_proposal_destructive = model.ai_cmd_proposal_model_destructive or ai_ops.Workspace.isDestructiveCommand(cmd);
    if (model.ai_cmd_proposal_destructive) model.ai_cmd_destructive_ack = false;
    computeCommandSha256Into(cmd, &model.ai_cmd_proposal_sha256_buf, &model.ai_cmd_proposal_sha256_len);
    if (model.ai_cmd_proposal_from_coordinator) {
        if (ai_workspace) |ws| {
            var op_buf: [64]u8 = undefined;
            const op_id = nextAiOpId(&op_buf, "edit-prop");
            if (ws.editCommandProposal(op_id, model.ai_cmd_proposal_id_buf[0..model.ai_cmd_proposal_id_len], model.ai_cmd_proposal_revision, cmd)) |frozen_val| {
                var frozen = frozen_val;
                defer frozen.deinit(ws.allocator);
                model.ai_cmd_proposal_revision = frozen.revision;
                copyIntoBuf(&model.ai_cmd_proposal_sha256_buf, &model.ai_cmd_proposal_sha256_len, frozen.command_sha256);
            } else |_| {}
        }
    }
}

fn approveAiCommandProposal(model: *Model) void {
    if (!model.ai_cmd_proposal_active or model.ai_cmd_proposal_running) return;
    const cmd = std.mem.trim(u8, model.ai_cmd_proposal_command.text(), " \t\r\n");
    if (cmd.len == 0) {
        copyIntoBuf(&model.ai_error_buf, &model.ai_error_len, "Command cannot be empty.");
        return;
    }
    const expected_sha = model.ai_cmd_proposal_sha256_buf[0..model.ai_cmd_proposal_sha256_len];
    if (!ai_ops.Workspace.verifyProposalCommand(model.ai_cmd_proposal_command.text(), expected_sha)) {
        copyIntoBuf(&model.ai_error_buf, &model.ai_error_len, "Proposal SHA-256 verification failed — command does not match reviewed hash.");
        return;
    }
    if ((model.ai_cmd_proposal_destructive or ai_ops.Workspace.isDestructiveCommand(cmd)) and !model.ai_cmd_destructive_ack) {
        copyIntoBuf(&model.ai_error_buf, &model.ai_error_len, "Destructive command detected — toggle the acknowledgement switch before running.");
        return;
    }
    const slot = model.activeSlotMut() orelse {
        copyIntoBuf(&model.ai_error_buf, &model.ai_error_len, "Open a server tab to execute an approved command.");
        return;
    };
    const conn = slot.session.connection orelse {
        copyIntoBuf(&model.ai_error_buf, &model.ai_error_len, "Connect to this server first to execute approved commands.");
        return;
    };
    if (slot.session.state != .ready) {
        copyIntoBuf(&model.ai_error_buf, &model.ai_error_len, "Wait until the SSH connection is ready.");
        return;
    }

    const proposal_id = model.ai_cmd_proposal_id_buf[0..model.ai_cmd_proposal_id_len];
    if (model.ai_cmd_proposal_from_coordinator) {
        if (ai_workspace) |ws| {
            var op_buf: [64]u8 = undefined;
            const op_id = nextAiOpId(&op_buf, "approve-prop");
            _ = ws.approveCommandProposal(op_id, proposal_id, model.ai_cmd_proposal_revision, expected_sha, model.ai_cmd_destructive_ack, slot.session.terminal_key) catch {};
        }
    }

    const key = conn.sendOpsCmd(.ai_command, proposal_id, cmd, 64 * 1024) catch |err| {
        var ebuf: [256]u8 = undefined;
        const emsg = std.fmt.bufPrint(&ebuf, "Failed to dispatch command: {s}", .{@errorName(err)}) catch "Failed to dispatch command";
        copyIntoBuf(&model.ai_error_buf, &model.ai_error_len, emsg);
        return;
    };

    model.ai_error_len = 0;
    model.ai_cmd_proposal_running = true;
    model.ai_cmd_proposal_pending_key = key;
    model.ai_cmd_proposal_pane_id = slot.session.terminal_key;
    copyIntoBuf(&model.ai_cmd_proposal_exec_cmd_buf, &model.ai_cmd_proposal_exec_cmd_len, cmd);
    recordAuditEvent(model, "ai.command_approve", slot.server_id, cmd, "approved", proposal_id);
    copyIntoBuf(&model.ai_turn_status_buf, &model.ai_turn_status_len, "Running approved command on server...");
}

fn rejectAiCommandProposal(model: *Model) void {
    if (!model.ai_cmd_proposal_active) return;
    const proposal_id = model.ai_cmd_proposal_id_buf[0..model.ai_cmd_proposal_id_len];
    const cmd = model.ai_cmd_proposal_command.text();
    if (model.ai_cmd_proposal_from_coordinator) {
        if (ai_workspace) |ws| {
            var op_buf: [64]u8 = undefined;
            const op_id = nextAiOpId(&op_buf, "reject-prop");
            _ = ws.cancelCommandProposal(op_id, proposal_id, model.ai_cmd_proposal_revision) catch {};
        }
    }
    const server_id = if (model.activeSlot()) |slot| slot.server_id else "";
    recordAuditEvent(model, "ai.command_reject", server_id, cmd, "rejected", proposal_id);
    model.ai_cmd_proposal_active = false;
    model.ai_cmd_proposal_running = false;
    model.ai_cmd_destructive_ack = false;
    if (ai_workspace) |ws| {
        ws.appendTranscript(.system_notice, "Operator rejected proposed command.", cmd, null, false, false) catch {};
        rebuildAiTranscriptRows(model);
    }
    showToast(model, "Command proposal rejected");
}

fn handleAiCommandResponse(model: *Model, tab_index: usize, resp: *const OpsCmdResponse) void {
    const server_id = if (tab_index < model.tabs_len) model.tabs[tab_index].server_id else "";
    const cmd = model.ai_cmd_proposal_exec_cmd_buf[0..model.ai_cmd_proposal_exec_cmd_len];
    const out_text = if (resp.output.len > 0) resp.output else resp.error_text;
    const snippet_cap = @min(out_text.len, 2048);
    const snippet = out_text[0..snippet_cap];

    model.ai_cmd_proposal_running = false;
    model.ai_cmd_proposal_active = false;
    model.ai_cmd_proposal_pending_key = 0;

    recordHistoryCommand(model, .{
        .server_id = server_id,
        .kind = "ai",
        .command = cmd,
        .exit = resp.exit_code,
        .duration_ms = 0,
        .output_snippet = singleLinePreview(snippet, 200),
    });

    var summary_buf: [4096]u8 = undefined;
    const summary = std.fmt.bufPrint(&summary_buf, "Command exited {d} ({s}):\n{s}", .{
        resp.exit_code,
        if (resp.ok and resp.exit_code == 0) "ok" else "error",
        if (snippet.len > 0) snippet else "(no output)",
    }) catch "Command completed";

    recordAuditEvent(
        model,
        "ai.command_exec",
        server_id,
        cmd,
        if (resp.ok and resp.exit_code == 0) "ok" else "error",
        singleLinePreview(snippet, 160),
    );

    if (ai_workspace) |ws| {
        ws.appendTranscript(.system_notice, summary, cmd, null, false, false) catch {};
        rebuildAiTranscriptRows(model);
    }

    var toast_buf: [96]u8 = undefined;
    const tmsg = std.fmt.bufPrint(&toast_buf, "AI command finished (exit {d})", .{resp.exit_code}) catch "AI command finished";
    copyIntoBuf(&model.ai_turn_status_buf, &model.ai_turn_status_len, tmsg);
    showToast(model, tmsg);
}

fn formatLeakSummaryInto(report: *const ai_ops.ai.exa.LeakReport, dest: []u8, len_out: *usize) void {
    len_out.* = 0;
    if (!report.hasLeaks()) {
        copyIntoBuf(dest, len_out, "No sensitive hostnames, private IPs, or secrets detected.");
        return;
    }
    for (report.findings, 0..) |f, idx| {
        if (idx > 0) appendIntoBuf(dest, len_out, "; ");
        appendIntoBuf(dest, len_out, leakKindLabel(f.kind));
        appendIntoBuf(dest, len_out, ": ");
        appendIntoBuf(dest, len_out, f.matched);
    }
}

pub fn proposeAiWebToolForTest(
    model: *Model,
    turn_id: []const u8,
    provider_call_id: []const u8,
    tool_name: []const u8,
    arguments_json: []const u8,
) !void {
    try activateAiWebToolProposal(model, turn_id, provider_call_id, tool_name, arguments_json);
}

fn activateAiWebToolProposal(
    model: *Model,
    turn_id: []const u8,
    provider_call_id: []const u8,
    tool_name: []const u8,
    arguments_json: []const u8,
) !void {
    const ws = ai_workspace orelse return error.NotStarted;
    const info = activeServerHostInfo(model);
    const prop = try ws.proposeWebTool(turn_id, provider_call_id, tool_name, arguments_json, info.name, info.host);

    copyIntoBuf(&model.ai_web_proposal_id_buf, &model.ai_web_proposal_id_len, prop.id);
    copyIntoBuf(&model.ai_web_proposal_kind_buf, &model.ai_web_proposal_kind_len, prop.kind.name());
    model.ai_web_proposal_is_fetch = prop.kind == .fetch_web_page;
    copyIntoBuf(&model.ai_web_proposal_objective_buf, &model.ai_web_proposal_objective_len, prop.objective);

    if (prop.kind == .fetch_web_page) {
        var ubuf: [1024]u8 = undefined;
        var ulen: usize = 0;
        for (prop.urls, 0..) |u, idx| {
            if (idx > 0) appendIntoBuf(&ubuf, &ulen, ", ");
            appendIntoBuf(&ubuf, &ulen, u);
        }
        model.ai_web_proposal_input.set(ubuf[0..ulen]);
    } else {
        model.ai_web_proposal_input.set(prop.query orelse "");
    }

    model.ai_web_proposal_has_leaks = prop.leak_report.hasLeaks();
    formatLeakSummaryInto(&prop.leak_report, &model.ai_web_proposal_leak_summary_buf, &model.ai_web_proposal_leak_summary_len);
    model.ai_web_proposal_running = false;
    model.ai_web_proposal_active = true;

    ws.appendTranscript(.web_tool, prop.objective, model.ai_web_proposal_input.text(), null, false, false) catch {};
    rebuildAiTranscriptRows(model);
}

fn editAiWebToolProposal(model: *Model, edit: canvas.TextInputEvent) void {
    model.ai_web_proposal_input.apply(edit);
    const ws = ai_workspace orelse return;
    const info = activeServerHostInfo(model);
    if (ws.scanExaQuery(model.ai_web_proposal_input.text(), info.name, info.host)) |report_val| {
        var report = report_val;
        defer report.deinit(ws.allocator);
        model.ai_web_proposal_has_leaks = report.hasLeaks();
        formatLeakSummaryInto(&report, &model.ai_web_proposal_leak_summary_buf, &model.ai_web_proposal_leak_summary_len);
    } else |_| {}
}

fn redactAiWebToolProposal(model: *Model) void {
    const ws = ai_workspace orelse return;
    const info = activeServerHostInfo(model);
    const redacted = ws.redactExaQuery(model.ai_web_proposal_input.text(), info.name, info.host) catch return;
    defer ws.allocator.free(redacted);
    model.ai_web_proposal_input.set(redacted);
    model.ai_web_proposal_has_leaks = false;
    copyIntoBuf(&model.ai_web_proposal_leak_summary_buf, &model.ai_web_proposal_leak_summary_len, "Redacted sensitive items from query.");
}

fn approveAiWebToolProposal(model: *Model) void {
    const ws = ai_workspace orelse return;
    if (!model.ai_web_proposal_active or model.ai_web_proposal_running) return;
    const pid = model.ai_web_proposal_id_buf[0..model.ai_web_proposal_id_len];
    const prop = ws.findWebToolProposal(pid) orelse {
        copyIntoBuf(&model.ai_error_buf, &model.ai_error_len, "Web tool proposal not found.");
        return;
    };

    const alloc = std.heap.page_allocator;
    const edited_text = std.mem.trim(u8, model.ai_web_proposal_input.text(), " \t\r\n");
    if (model.ai_web_proposal_is_fetch) {
        const new_urls = parseCommaList(ws.allocator, edited_text, ai_ops.ai.types.max_exa_urls_per_fetch) catch return;
        for (prop.urls) |u| ws.allocator.free(u);
        if (prop.urls.len > 0) ws.allocator.free(prop.urls);
        prop.urls = new_urls;
    }

    const worker = alloc.create(ExaWorker) catch return;
    worker.* = .{
        .allocator = alloc,
        .ws = ws,
        .kind = .web_tool_proposal,
        .proposal_id = alloc.dupe(u8, pid) catch {
            alloc.destroy(worker);
            return;
        },
        .edited_query = if (!model.ai_web_proposal_is_fetch and edited_text.len > 0)
            (alloc.dupe(u8, edited_text) catch null)
        else
            null,
    };
    if (spawnExaWorker(model, worker)) {
        model.ai_web_proposal_running = true;
        copyIntoBuf(&model.ai_turn_status_buf, &model.ai_turn_status_len, "Executing approved Exa web lookup...");
    }
}

fn rejectAiWebToolProposal(model: *Model) void {
    if (!model.ai_web_proposal_active) return;
    const pid = model.ai_web_proposal_id_buf[0..model.ai_web_proposal_id_len];
    if (ai_workspace) |ws| {
        ws.cancelWebToolProposal(pid) catch {};
        ws.appendTranscript(.system_notice, "Operator rejected Exa web tool proposal.", model.ai_web_proposal_input.text(), null, false, false) catch {};
        rebuildAiTranscriptRows(model);
    }
    const server_id = if (model.activeSlot()) |slot| slot.server_id else "";
    recordAuditEvent(model, "exa.tool_reject", server_id, model.ai_web_proposal_input.text(), "rejected", pid);
    model.ai_web_proposal_active = false;
    model.ai_web_proposal_running = false;
    showToast(model, "Exa web tool proposal rejected");
}

fn harvestExaWorker(model: *Model) bool {
    const worker = exa_worker orelse return false;
    if (!worker.done.load(.acquire)) return false;
    exa_worker = null;
    defer worker.deinitAndDestroy();

    switch (worker.kind) {
        .test_connection => {
            model.exa_test_running = false;
            if (worker.ok) {
                if (worker.test_result) |res| {
                    var sbuf: [256]u8 = undefined;
                    const msg = std.fmt.bufPrint(&sbuf, "Exa connection OK ({s} · req {s})", .{
                        if (res.region == .eu) "EU ZDR" else "Global",
                        res.request_id,
                    }) catch "Exa connection passed";
                    copyIntoBuf(&model.exa_test_status_buf, &model.exa_test_status_len, msg);
                } else {
                    copyIntoBuf(&model.exa_test_status_buf, &model.exa_test_status_len, "Exa connection passed.");
                }
                showToast(model, "Exa connection verified");
            } else {
                var ebuf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&ebuf, "Exa test failed: {s}", .{worker.errorText()}) catch "Exa test failed";
                copyIntoBuf(&model.exa_test_status_buf, &model.exa_test_status_len, msg);
            }
            reloadExaConfig(model);
        },
        .search => {
            model.exa_lookup_running = false;
            if (worker.ok) {
                if (worker.search_response) |*resp| {
                    populateExaSearchResults(model, resp);
                }
                model.exa_lookup_error_len = 0;
            } else {
                var ebuf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&ebuf, "Exa search failed: {s}", .{worker.errorText()}) catch "Exa search failed";
                copyIntoBuf(&model.exa_lookup_error_buf, &model.exa_lookup_error_len, msg);
                copyIntoBuf(&model.exa_lookup_status_buf, &model.exa_lookup_status_len, "Search failed.");
            }
        },
        .fetch_urls => {
            model.exa_lookup_running = false;
            if (worker.ok) {
                if (worker.contents_response) |*resp| {
                    populateExaContentsResults(model, resp);
                }
                model.exa_lookup_error_len = 0;
            } else {
                var ebuf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&ebuf, "Exa fetch failed: {s}", .{worker.errorText()}) catch "Exa fetch failed";
                copyIntoBuf(&model.exa_lookup_error_buf, &model.exa_lookup_error_len, msg);
                copyIntoBuf(&model.exa_lookup_status_buf, &model.exa_lookup_status_len, "Fetch failed.");
            }
        },
        .web_tool_proposal => {
            model.ai_web_proposal_running = false;
            if (worker.ok) {
                const ws = worker.ws;
                if (ws.findWebToolProposal(worker.proposal_id)) |prop| {
                    if (prop.result_context_text) |snippet| {
                        if (snippet.len > 0) {
                            const excerpt = ai_ops.ai.exa.WebExcerpt{
                                .url = if (prop.urls.len > 0) prop.urls[0] else @constCast("https://exa.ai/search"),
                                .title = prop.objective,
                                .source_kind = if (prop.kind == .fetch_web_page) .fetched_page else .search_highlight,
                                .excerpt = snippet,
                            };
                            ws.attachWebExcerpt(excerpt) catch {};
                            rebuildAiAttachedExcerpts(model);
                        }
                        ws.appendTranscript(.web_tool, if (snippet.len > 0) singleLinePreview(snippet, 400) else "Exa lookup completed.", prop.query, null, false, false) catch {};
                    } else {
                        ws.appendTranscript(.web_tool, "Exa lookup completed.", prop.query, null, false, false) catch {};
                    }
                    rebuildAiTranscriptRows(model);
                }
                const server_id = if (model.activeSlot()) |slot| slot.server_id else "";
                recordAuditEvent(model, "exa.tool_approve", server_id, worker.proposal_id, "ok", "Attached bounded web excerpts");
                model.ai_web_proposal_active = false;
                copyIntoBuf(&model.ai_turn_status_buf, &model.ai_turn_status_len, "Exa tool results attached to context.");
                showToast(model, "Exa lookup attached to context");
            } else {
                var ebuf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&ebuf, "Exa tool execution failed: {s}", .{worker.errorText()}) catch "Exa tool failed";
                copyIntoBuf(&model.ai_error_buf, &model.ai_error_len, msg);
            }
        },
    }
    return true;
}

pub fn waitForExaWorkerForTest(model: *Model) void {
    var spins: usize = 0;
    while (exa_worker != null and spins < 5000) : (spins += 1) {
        if (harvestExaWorker(model)) break;
        if (ai_io_ready) {
            std.Io.sleep(app_io, std.Io.Duration.fromMilliseconds(2), .awake) catch {};
        } else {
            std.atomic.spinLoopHint();
        }
    }
}

fn processAiTurnEvent(model: *Model, ws: *ai_ops.Workspace, event: *const ai_ops.ai.events.Event) void {
    const alloc = std.heap.page_allocator;
    if (std.mem.eql(u8, event.type, "assistant.message")) {
        const Payload = struct { message: ?[]const u8 = null, explanation: ?[]const u8 = null };
        if (std.json.parseFromSlice(Payload, alloc, event.payload_json, .{ .ignore_unknown_fields = true })) |parsed| {
            defer parsed.deinit();
            if (parsed.value.message) |m| {
                ws.appendTranscript(.assistant, m, null, null, false, false) catch {};
                rebuildAiTranscriptRows(model);
            }
        } else |_| {}
    } else if (std.mem.eql(u8, event.type, "question.ready")) {
        const Payload = struct { question: ?[]const u8 = null };
        if (std.json.parseFromSlice(Payload, alloc, event.payload_json, .{ .ignore_unknown_fields = true })) |parsed| {
            defer parsed.deinit();
            if (parsed.value.question) |q| {
                ws.appendTranscript(.question, q, null, null, false, false) catch {};
                rebuildAiTranscriptRows(model);
            }
        } else |_| {}
    } else if (std.mem.eql(u8, event.type, "proposal.ready")) {
        const PropObj = struct {
            id: ?[]const u8 = null,
            revision: ?u64 = null,
            command: ?[]const u8 = null,
            command_sha256: ?[]const u8 = null,
            explanation: ?[]const u8 = null,
            model_destructive: ?bool = null,
            needs_sudo: ?bool = null,
        };
        const Payload = struct { proposal: ?PropObj = null };
        if (std.json.parseFromSlice(Payload, alloc, event.payload_json, .{ .ignore_unknown_fields = true })) |parsed| {
            defer parsed.deinit();
            if (parsed.value.proposal) |p| {
                activateAiCommandProposal(
                    model,
                    p.id orelse "prop-1",
                    p.revision orelse 1,
                    true,
                    p.command orelse "",
                    p.command_sha256,
                    p.explanation orelse "Proposed command awaiting operator approval.",
                    p.model_destructive orelse false,
                    p.needs_sudo orelse false,
                );
            }
        } else |_| {}
    } else if (std.mem.eql(u8, event.type, "exa.proposal_ready")) {
        if (std.json.parseFromSlice(std.json.Value, alloc, event.payload_json, .{})) |parsed| {
            defer parsed.deinit();
            if (parsed.value == .object) {
                const obj = parsed.value.object;
                const tool_name = if (obj.get("tool_name")) |v| (if (v == .string) v.string else "search_web_docs") else "search_web_docs";
                const call_id = if (obj.get("provider_call_id")) |v| (if (v == .string) v.string else "call_exa") else "call_exa";
                if (obj.get("arguments")) |args_val| {
                    var out: std.Io.Writer.Allocating = .init(alloc);
                    defer out.deinit();
                    std.json.Stringify.value(args_val, .{}, &out.writer) catch return;
                    activateAiWebToolProposal(
                        model,
                        model.ai_active_turn_id_buf[0..model.ai_active_turn_id_len],
                        call_id,
                        tool_name,
                        out.writer.buffered(),
                    ) catch {};
                }
            }
        } else |_| {}
    } else if (std.mem.eql(u8, event.type, "turn.failed")) {
        const Payload = struct { @"error": ?[]const u8 = null };
        if (std.json.parseFromSlice(Payload, alloc, event.payload_json, .{ .ignore_unknown_fields = true })) |parsed| {
            defer parsed.deinit();
            copyIntoBuf(&model.ai_error_buf, &model.ai_error_len, parsed.value.@"error" orelse "AI turn failed.");
        } else |_| {
            copyIntoBuf(&model.ai_error_buf, &model.ai_error_len, "AI turn failed.");
        }
    }
}

fn pumpAiWorkspace(model: *Model, refresh_needed: *bool) void {
    if (harvestExaWorker(model)) {
        refresh_needed.* = true;
    }

    const ws = ai_workspace orelse return;

    if (model.ai_provider_test_running and model.ai_provider_test_op_len > 0) {
        const op_id = model.ai_provider_test_op_buf[0..model.ai_provider_test_op_len];
        if (ws.pollProviderTest(op_id, model.ai_provider_test_cursor, false)) |res_val| {
            var res = res_val;
            defer res.poll.deinit(ws.allocator);
            model.ai_provider_test_cursor = res.poll.cursor;
            if (res.state.terminal()) {
                model.ai_provider_test_running = false;
                const msg: []const u8 = switch (res.state) {
                    .passed => "Provider test passed.",
                    .failed => "Provider test failed — check base URL, model, and API key.",
                    .canceled => "Provider test canceled.",
                    else => "Provider test finished.",
                };
                copyIntoBuf(&model.ai_provider_test_status_buf, &model.ai_provider_test_status_len, msg);
                reloadAiProviders(model);
                refresh_needed.* = true;
            }
        } else |_| {
            model.ai_provider_test_running = false;
            refresh_needed.* = true;
        }
    }

    if (model.ai_turn_running and model.ai_active_turn_id_len > 0) {
        const turn_id = model.ai_active_turn_id_buf[0..model.ai_active_turn_id_len];
        if (ws.pollTurn(turn_id, model.ai_active_turn_cursor, false)) |res_val| {
            var res = res_val;
            defer res.poll.deinit(ws.allocator);
            model.ai_active_turn_cursor = res.poll.cursor;
            for (res.poll.events) |*ev| {
                processAiTurnEvent(model, ws, ev);
                refresh_needed.* = true;
            }
            if (res.state.terminal() or res.state == .awaiting_approval) {
                model.ai_turn_running = false;
                const st_msg: []const u8 = switch (res.state) {
                    .awaiting_approval => "Awaiting operator approval",
                    .completed => "Ready",
                    .canceled => "Turn canceled",
                    .failed, .interrupted, .recovery_required => "Turn failed",
                    else => "Ready",
                };
                copyIntoBuf(&model.ai_turn_status_buf, &model.ai_turn_status_len, st_msg);
                refresh_needed.* = true;
            }
        } else |_| {
            model.ai_turn_running = false;
            refresh_needed.* = true;
        }
    }
}

fn handleCredentialResult(model: *Model, result: native_sdk.EffectCredentialsResult) void {
    if (takeAiPendingCred(model, result.key)) |pending| {
        const pid = pending.provider_id_buf[0..pending.provider_id_len];
        switch (pending.kind) {
            .provider_get => {
                if (result.outcome == .ok and result.bytes.len > 0) {
                    if (ai_workspace) |ws| {
                        ws.injectProviderSecret(pid, result.bytes) catch {};
                        reloadAiProviders(model);
                    }
                }
            },
            .exa_get => {
                if (result.outcome == .ok and result.bytes.len > 0) {
                    if (ai_workspace) |ws| {
                        var cfg = ws.injectExaSecret(result.bytes) catch null;
                        if (cfg) |*c| c.deinit(ws.allocator);
                        reloadExaConfig(model);
                    }
                }
            },
            .provider_set => {
                if (result.outcome != .ok) {
                    copyIntoBuf(&model.ai_provider_error_buf, &model.ai_provider_error_len, "OS keychain rejected saving provider API key.");
                }
            },
            .exa_set => {
                if (result.outcome != .ok) {
                    copyIntoBuf(&model.exa_config_status_buf, &model.exa_config_status_len, "OS keychain rejected saving Exa API key.");
                }
            },
            .provider_delete, .exa_delete, .none => {},
        }
        return;
    }

    if (result.operation == .get) {
        var target_index: ?usize = null;
        for (0..model.tabs_len) |index| {
            const session = &model.tabs[index].session;
            if (session.pending_auth != .none and session.pending_credential_key == result.key) {
                target_index = index;
                break;
            }
        }
        const index = target_index orelse return;
        const session = &model.tabs[index].session;
        const pending = session.pending_auth;
        const profile = findServer(model, session.pending_profile_buf[0..session.pending_profile_len]);
        session.clearPendingCredential();
        if (profile.id.len == 0) {
            noticeSession(model, session, "The selected profile changed");
            return;
        }

        switch (result.outcome) {
            .ok => {
                const kind: AuthKind = if (pending == .password) .password else .key;
                startConnection(model, index, profile, kind, result.bytes);
            },
            .miss => {
                if (pending == .password) {
                    if (devEnv("OARS_TEST_SSH_PASSWORD")) |secret| {
                        startConnection(model, index, profile, .password, secret);
                    } else {
                        noticeSession(model, session, "No stored password. Save it in Settings.");
                    }
                } else {
                    if (devEnv("OARS_TEST_SSH_PASSPHRASE")) |secret| {
                        startConnection(model, index, profile, .key, secret);
                    } else {
                        noticeSession(model, session, "No stored key passphrase. Save it in Settings.");
                    }
                }
            },
            .locked => noticeSession(model, session, "Credential store is locked"),
            .denied => noticeSession(model, session, "Credential access denied"),
            .io_failed => noticeSession(model, session, "Credential store failed"),
            .over_bound, .rejected => noticeSession(model, session, "Credential request failed"),
        }
        return;
    }

    if (result.outcome == .ok) {
        if (result.operation == .set) {
            model.password_buffer.clear();
            model.status_line = "Credential saved";
            showToast(model, "Credential saved");
        } else {
            model.status_line = "Credential removed";
            showToast(model, "Credential removed");
        }
        return;
    }

    model.status_line = switch (result.outcome) {
        .miss => "Credential was not stored",
        .locked => "Credential store is locked",
        .denied => "Credential access denied",
        .io_failed => "Credential store failed",
        .over_bound, .rejected => "Credential request failed",
        .ok => "Credential request complete",
    };
}

fn drainSession(model: *Model, tab_index: usize, refresh_needed: *bool) void {
    const session = &model.tabs[tab_index].session;
    const connection = session.connection orelse return;

    if (session.trust_shown and !connection.trustPending()) session.trust_shown = false;

    if (connection.trustPending() and !session.trust_shown and !model.trust_visible) {
        model.trust_changed = connection.trustChanged();
        model.trust_fingerprint_len = connection.copyTrustFingerprint(&model.trust_fingerprint_buf).len;
        model.trust_old_len = connection.copyTrustOld(&model.trust_old_buf).len;
        const algorithm = connection.trustAlgorithm();
        const algorithm_len = @min(algorithm.len, model.trust_algorithm_buf.len);
        @memcpy(model.trust_algorithm_buf[0..algorithm_len], algorithm[0..algorithm_len]);
        model.trust_algorithm_len = algorithm_len;
        const host = connection.trustHost();
        const host_len = @min(host.len, model.trust_host_buf.len);
        @memcpy(model.trust_host_buf[0..host_len], host[0..host_len]);
        model.trust_host_len = host_len;
        model.trust_port = connection.trustPort();
        model.trust_visible = true;
        model.trust_terminal_key = session.terminal_key;
        session.trust_shown = true;
        session.setState(.attention, "Verify host key");
        if (isActiveSession(model, session)) model.status_line = "Verify host key";
        refresh_needed.* = true;
    }

    var response_data: [16 * 1024]u8 = undefined;
    var response_error: [128]u8 = undefined;
    if (connection.takeResponse(&response_data, &response_error)) |response| {
        handleMonitorResponse(model, session, response);
        refresh_needed.* = true;
    }

    if (connection.takeSftpResponse()) |sftp_response| {
        handleSftpResponse(model, session, sftp_response);
        refresh_needed.* = true;
    }

    if (connection.takeLogsResponse()) |logs_response| {
        handleLogsResponse(model, session, logs_response);
        refresh_needed.* = true;
    }

    if (connection.takeOpsCmdResponse()) |ops_response| {
        handleOpsCmdResponse(model, tab_index, ops_response);
        refresh_needed.* = true;
    }

    drainVncSession(model, tab_index, refresh_needed);

    if (model.tabs[tab_index].view == .monitor and session.state == .ready and !session.monitor_pending) {
        session.monitor_ticks +%= 1;
        if (session.monitor_ticks % 125 == 0) requestMonitorForSession(model, session);
    }

    if (model.tabs[tab_index].view == .logs and session.state == .ready and session.logs_following and session.logs_pending_key == 0 and session.logs_selected_path_len > 0) {
        session.logs_follow_ticks +%= 1;
        if (session.logs_follow_ticks % 125 == 0) requestLogsRead(model, session);
    }

    var output: [8192]u8 = undefined;
    const count = connection.takeOutput(&output);
    if (count > 0) {
        if (app_handle) |app| app.feedTerminalBytes(session.terminal_key, output[0..count]);
    }

    if (connection.connected.load(.acquire) and session.state != .ready) {
        session.setState(.ready, "Connected");
        if (isActiveSession(model, session)) model.status_line = "Connected";
        showToast(model, "Connected");
        const server = findServer(model, model.tabs[tab_index].server_id);
        recordAuditEvent(model, "ssh.connect", model.tabs[tab_index].server_id, "", "ok", server.host);
        if (model.tabs[tab_index].view == .files and !session.files_loaded) {
            requestSftpList(model, session, session.filesPath());
        }
        if (model.tabs[tab_index].view == .logs and !session.logs_loaded and session.logs_pending_key == 0) {
            requestLogsScan(model, session);
        }
        refresh_needed.* = true;
    }

    if (connection.finished.load(.acquire)) {
        const error_message = connection.errorText();
        const message = if (error_message.len > 0) error_message else "Disconnected";
        const length = @min(message.len, model.connection_note.len);
        @memcpy(model.connection_note[0..length], message[0..length]);
        model.connection_note_len = length;
        const note = model.connection_note[0..length];

        unregisterTransport(session.terminal_key, connection);
        session.connection = null;
        session.trust_shown = false;
        session.monitor_pending = false;
        session.logs_pending_key = 0;
        session.logs_loading = false;
        session.logs_following = false;
        session.clearPendingCredential();
        if (app_handle) |app| app.feedTerminalExit(session.terminal_key);
        if (model.trust_visible and model.trust_terminal_key == session.terminal_key) {
            model.trust_visible = false;
            model.trust_terminal_key = 0;
        }
        session.setState(if (error_message.len > 0) .failed else .offline, note);
        recordAuditEvent(
            model,
            "ssh.disconnect",
            model.tabs[tab_index].server_id,
            "",
            if (error_message.len > 0) "error" else "ok",
            note,
        );
        if (isActiveSession(model, session)) model.status_line = note;
        if (connection.thread) |thread| thread.join();
        connection.destroy();
        refresh_needed.* = true;
    }
}

pub fn update(model: *Model, msg: Msg, fx: *Effects) void {
    defer syncDrainTimer(model, fx);
    switch (msg) {
        .select_server => |id| {
            openTab(model, id, .terminal);
            model.status_line = "Selected";
        },
        .ping_core => {
            const quoted = core_smoke.quoteInto(&model.ping_buffer, model.selected_host());
            model.ping_len = quoted.len;
            model.status_line = "Core call complete";
        },
        .feed_demo => {
            if (model.activeSession()) |session| {
                if (app_handle) |app| {
                    app.feedTerminalBytes(session.terminal_key, "Oars native terminal\r\n$ ");
                    model.status_line = "Terminal output fed";
                }
            }
        },
        .connect_ssh => connectSsh(model, fx),
        .connect_pane => |pane_id| {
            activatePaneById(model, pane_id);
            connectSsh(model, fx);
        },
        .save_password => savePassword(model, fx),
        .forget_password => forgetPassword(model, fx),
        .password_edit => |edit| model.password_buffer.apply(edit),
        .credential_result => |result| handleCredentialResult(model, result),
        .disconnect_ssh => {
            if (model.activeSessionMut()) |session| {
                const sid = findServerIdForSession(model, session);
                retireSessionConnection(model, session, "Disconnected");
                recordAuditEvent(model, "ssh.disconnect", sid, "", "ok", "User disconnected");
                model.status_line = "Disconnected";
                refreshShell(model);
            } else {
                model.status_line = "No server tab";
            }
        },
        .disconnect_pane => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                const session = &model.tabs[index].session;
                const sid = model.tabs[index].server_id;
                retireSessionConnection(model, session, "Disconnected");
                recordAuditEvent(model, "ssh.disconnect", sid, "", "ok", "User disconnected");
                if (index == model.active_tab) model.status_line = "Disconnected";
                refreshShell(model);
            }
        },
        .activate_pane => |pane_id| activatePaneById(model, pane_id),
        .focus_pane => |pane_id| toggleFocusPane(model, pane_id),
        .exit_focus => {
            if (model.focused_pane_id != 0) {
                model.focused_pane_id = 0;
                model.status_line = "Exited focus mode";
                showToast(model, "Exited focus mode");
                refreshShell(model);
            }
        },
        .close_pane => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| closeTab(model, index);
        },
        .edit_pane_profile => |pane_id| {
            activatePaneById(model, pane_id);
            openEditProfile(model);
        },
        .open_settings_pane => |pane_id| {
            activatePaneById(model, pane_id);
            model.palette_open = false;
            model.settings_open = true;
            model.settings_section = .credentials;
            model.status_line = "Settings";
        },
        .duplicate_pane => |pane_id| duplicatePane(model, pane_id),
        .toggle_pane_menu_for => |pane_id| {
            model.views_menu_pane_id = 0;
            model.views_menu_open = false;
            model.layout_menu_open = false;
            model.pane_menu_pane_id = if (model.pane_menu_pane_id == pane_id) 0 else pane_id;
            model.pane_menu_open = model.pane_menu_pane_id != 0;
            if (model.pane_menu_open) {
                model.morph.open(.pane_actions, .root, pane_id, false, 260.0, 220.0);
            } else {
                model.morph.close(false);
            }
            refreshShell(model);
        },
        .toggle_views_menu_for => |pane_id| {
            model.pane_menu_pane_id = 0;
            model.pane_menu_open = false;
            model.layout_menu_open = false;
            model.views_menu_pane_id = if (model.views_menu_pane_id == pane_id) 0 else pane_id;
            model.views_menu_open = model.views_menu_pane_id != 0;
            if (model.views_menu_open) {
                model.morph.open(.pane_views, .root, pane_id, false, 236.0, 260.0);
            } else {
                model.morph.close(false);
            }
            refreshShell(model);
        },
        .monitor_refresh_pane => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                requestMonitorForSession(model, &model.tabs[index].session);
            }
        },
        .set_pane_terminal => |pane_id| setViewForPane(model, pane_id, .terminal),
        .set_pane_monitor => |pane_id| setViewForPane(model, pane_id, .monitor),
        .set_pane_files => |pane_id| setViewForPane(model, pane_id, .files),
        .set_pane_logs => |pane_id| setViewForPane(model, pane_id, .logs),
        .set_pane_scripts => |pane_id| setViewForPane(model, pane_id, .scripts),
        .set_pane_deploy => |pane_id| setViewForPane(model, pane_id, .deploy),
        .set_pane_keys => |pane_id| setViewForPane(model, pane_id, .keys),
        .set_pane_backups => |pane_id| setViewForPane(model, pane_id, .backups),
        .set_pane_ai => |pane_id| setViewForPane(model, pane_id, .ai),
        .set_pane_vnc => |pane_id| setViewForPane(model, pane_id, .vnc),
        .set_pane_history => |pane_id| setViewForPane(model, pane_id, .history),
        .set_pane_agent => |pane_id| setViewForPane(model, pane_id, .agent),
        .dock_action => |code| {
            if (workspace.decodeDockAction(code)) |action| {
                applyDock(model, action.source, action.target, action.position);
            }
        },
        .split_out_pane => |pane_id| splitOutPane(model, pane_id),
        .pane_drag => |event| handlePaneDrag(model, event),
        .toggle_layout_menu => {
            model.views_menu_pane_id = 0;
            model.views_menu_open = false;
            model.pane_menu_pane_id = 0;
            model.pane_menu_open = false;
            model.layout_menu_open = !model.layout_menu_open;
            if (model.layout_menu_open) {
                model.morph.open(.layout_frames, .root, 0, false, 310.0, 260.0);
            } else {
                model.morph.close(false);
            }
            refreshShell(model);
        },
        .close_layout_menu => {
            model.layout_menu_open = false;
            if (model.morph.surface == .layout_frames) model.morph.close(false);
        },
        .choose_layout_balanced => setLayoutVariant(model, .balanced),
        .choose_layout_columns => setLayoutVariant(model, .columns),
        .choose_layout_focus => setLayoutVariant(model, .focus),
        .save_default_layout => saveDefaultLayout(model),
        .resize_main => |fraction| resizeMainSplit(model, fraction),
        .resize_a => |fraction| resizeSubSplit(model, true, fraction),
        .resize_b => |fraction| resizeSubSplit(model, false, fraction),
        .prev_workspace_page => {
            if (model.workspace_page > 0) {
                model.workspace_page -= 1;
                refreshShell(model);
            }
        },
        .next_workspace_page => {
            if (model.workspace_page + 1 < model.workspace_plan.page_count) {
                model.workspace_page += 1;
                refreshShell(model);
            }
        },
        .files_refresh_pane => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                requestSftpList(model, &model.tabs[index].session, model.tabs[index].session.filesPath());
                refreshShell(model);
            }
        },
        .files_up_pane => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                const session = &model.tabs[index].session;
                const parent = sftp_ops.parentRemotePath(session.filesPath());
                requestSftpList(model, session, parent);
                refreshShell(model);
            }
        },
        .files_home_pane => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                requestSftpList(model, &model.tabs[index].session, ".");
                refreshShell(model);
            }
        },
        .files_toggle_hidden_pane => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                const session = &model.tabs[index].session;
                session.files_show_hidden = !session.files_show_hidden;
                session.rebuildFilesRows();
                refreshShell(model);
            }
        },
        .files_open_item => |code| {
            const action = decodeFileAction(code);
            if (findTabByPaneId(model, action.pane_id)) |index| {
                activateTab(model, index);
                const session = &model.tabs[index].session;
                if (action.entry_index < session.files_entries.len) {
                    const entry = &session.files_entries[action.entry_index];
                    var full_buf: [2048]u8 = undefined;
                    const full_path = sftp_ops.joinRemotePath(session.filesPath(), entry.name, &full_buf);
                    if (entry.kind == .dir) {
                        requestSftpList(model, session, full_path);
                    } else {
                        _ = dispatchSftp(model, session, .read, full_path, "", "", null);
                    }
                    refreshShell(model);
                }
            }
        },
        .files_download_item => |code| {
            const action = decodeFileAction(code);
            if (findTabByPaneId(model, action.pane_id)) |index| {
                const session = &model.tabs[index].session;
                if (action.entry_index < session.files_entries.len) {
                    const entry = &session.files_entries[action.entry_index];
                    if (entry.kind != .dir) {
                        ensureLocalDir(model);
                        var remote_buf: [2048]u8 = undefined;
                        var local_buf: [2048]u8 = undefined;
                        const remote_path = sftp_ops.joinRemotePath(session.filesPath(), entry.name, &remote_buf);
                        const local_path = std.fmt.bufPrint(&local_buf, "{s}/{s}", .{
                            std.mem.trimEnd(u8, model.local_dir_path(), "/"),
                            entry.display,
                        }) catch return;
                        _ = dispatchSftp(model, session, .download, remote_path, local_path, "", null);
                        refreshShell(model);
                    }
                }
            }
        },
        .files_rename_item => |code| {
            const action = decodeFileAction(code);
            if (findTabByPaneId(model, action.pane_id)) |index| {
                const session = &model.tabs[index].session;
                if (action.entry_index < session.files_entries.len) {
                    const entry = &session.files_entries[action.entry_index];
                    var full_buf: [2048]u8 = undefined;
                    const full_path = sftp_ops.joinRemotePath(session.filesPath(), entry.name, &full_buf);
                    openFilesDialog(model, .rename, action.pane_id, entry.display, full_path);
                }
            }
        },
        .files_delete_item => |code| {
            const action = decodeFileAction(code);
            if (findTabByPaneId(model, action.pane_id)) |index| {
                const session = &model.tabs[index].session;
                if (action.entry_index < session.files_entries.len) {
                    const entry = &session.files_entries[action.entry_index];
                    var full_buf: [2048]u8 = undefined;
                    const full_path = sftp_ops.joinRemotePath(session.filesPath(), entry.name, &full_buf);
                    openFilesDialog(model, .delete, action.pane_id, "", full_path);
                }
            }
        },
        .files_open_mkdir => |pane_id| openFilesDialog(model, .mkdir, pane_id, "", ""),
        .files_open_goto => |pane_id| {
            const current_path = if (findTabByPaneId(model, pane_id)) |index| model.tabs[index].session.filesPath() else ".";
            openFilesDialog(model, .goto_path, pane_id, current_path, "");
        },
        .files_dialog_input_edit => |edit| model.files_dialog_input.apply(edit),
        .files_dialog_submit => submitFilesDialog(model),
        .files_dialog_close => {
            model.files_dialog_kind = .none;
            model.files_dialog_error_len = 0;
        },
        .file_editor_edit => |edit| {
            model.file_editor_buffer.apply(edit);
            model.file_editor_dirty = true;
        },
        .file_editor_save => {
            if (!model.file_editor_open or model.file_editor_saving) return;
            if (findTabByPaneId(model, model.file_editor_pane_id)) |index| {
                const session = &model.tabs[index].session;
                const mtime: ?u64 = if (model.file_editor_mtime > 0) model.file_editor_mtime else null;
                if (dispatchSftp(model, session, .save, model.file_editor_path(), "", model.file_editor_buffer.text(), mtime)) {
                    model.file_editor_saving = true;
                    model.file_editor_error_len = 0;
                    refreshShell(model);
                }
            }
        },
        .file_editor_close => {
            model.file_editor_open = false;
            model.file_editor_saving = false;
            model.file_editor_error_len = 0;
        },
        .toggle_local_files => {
            model.local_files_open = !model.local_files_open;
            if (model.local_files_open) reloadLocalFiles(model);
            refreshShell(model);
        },
        .local_open_entry => |entry_index| {
            const listing = model.local_listing orelse return;
            if (entry_index >= listing.entries.len) return;
            const entry = listing.entries[entry_index];
            if (entry.kind == .dir) {
                var path_copy: [1024]u8 = undefined;
                const len = @min(entry.path.len, path_copy.len);
                @memcpy(path_copy[0..len], entry.path[0..len]);
                setLocalDir(model, path_copy[0..len]);
                refreshShell(model);
                return;
            }
            if (entry.kind == .file) {
                const session = model.activeSessionMut() orelse {
                    showToast(model, "Open and connect a server tab to upload");
                    return;
                };
                var remote_buf: [2048]u8 = undefined;
                const remote_path = sftp_ops.joinRemotePath(session.filesPath(), entry.name, &remote_buf);
                _ = dispatchSftp(model, session, .upload, entry.path, remote_path, "", null);
                refreshShell(model);
            }
        },
        .local_go_up => {
            ensureLocalDir(model);
            const parent = sftp_ops.parentRemotePath(model.local_dir_path());
            var copy: [1024]u8 = undefined;
            const len = @min(parent.len, copy.len);
            @memcpy(copy[0..len], parent[0..len]);
            setLocalDir(model, copy[0..len]);
            refreshShell(model);
        },
        .local_refresh => {
            reloadLocalFiles(model);
            refreshShell(model);
        },
        .logs_scan_pane => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                activateTab(model, index);
                requestLogsScan(model, &model.tabs[index].session);
                refreshShell(model);
            }
        },
        .logs_refresh_pane => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                activateTab(model, index);
                const session = &model.tabs[index].session;
                if (session.logs_selected_path_len > 0) {
                    requestLogsRead(model, session);
                } else {
                    requestLogsScan(model, session);
                }
                refreshShell(model);
            }
        },
        .logs_select_source => |source_idx| {
            if (model.activeSessionMut()) |session| {
                if (source_idx < session.logs_sources.rows.len) {
                    const src = &session.logs_sources.rows[source_idx];
                    session.setLogsSelectedPath(src.path);
                    session.logs_error_len = 0;
                    if (session.connection != null and session.state == .ready) {
                        requestLogsRead(model, session);
                    }
                    refreshShell(model);
                }
            }
        },
        .logs_group_all => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                activateTab(model, index);
                model.tabs[index].session.logs_group_filter = .all;
                refreshShell(model);
            }
        },
        .logs_group_web => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                activateTab(model, index);
                model.tabs[index].session.logs_group_filter = .web;
                refreshShell(model);
            }
        },
        .logs_group_runtime => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                activateTab(model, index);
                model.tabs[index].session.logs_group_filter = .runtime;
                refreshShell(model);
            }
        },
        .logs_group_system => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                activateTab(model, index);
                model.tabs[index].session.logs_group_filter = .system;
                refreshShell(model);
            }
        },
        .logs_group_custom => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                activateTab(model, index);
                model.tabs[index].session.logs_group_filter = .custom;
                refreshShell(model);
            }
        },
        .logs_custom_path_edit => |edit| model.logs_custom_path_buffer.apply(edit),
        .logs_add_custom_path => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                activateTab(model, index);
                const session = &model.tabs[index].session;
                const raw_path = std.mem.trim(u8, model.logs_custom_path_buffer.text(), " \t\r\n");
                if (raw_path.len == 0) {
                    session.setLogsError("Enter an absolute log path like /srv/app/error.log");
                    refreshShell(model);
                    return;
                }
                const added = session.addCustomLogPath(raw_path) catch |err| {
                    session.setLogsError(switch (err) {
                        error.RelativePath => "Custom log path must start with '/'",
                        error.TrailingSlash => "Custom log path must not end with '/'",
                        error.InvalidChar => "Custom log path contains invalid characters",
                        else => "Cannot add custom log path",
                    });
                    refreshShell(model);
                    return;
                };
                model.logs_custom_path_buffer.clear();
                session.logs_error_len = 0;
                session.setLogsSelectedPath(raw_path);
                if (added) {
                    showToast(model, "Custom log path added");
                }
                if (session.connection != null and session.state == .ready) {
                    requestLogsScan(model, session);
                }
                refreshShell(model);
            }
        },
        .logs_search_edit => |edit| {
            model.logs_search_buffer.apply(edit);
            if (model.activeSessionMut()) |session| {
                session.setLogsSearchQuery(model.logs_search_buffer.text());
            }
            refreshShell(model);
        },
        .logs_search_submit => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                activateTab(model, index);
                const session = &model.tabs[index].session;
                session.setLogsSearchQuery(model.logs_search_buffer.text());
                if (session.connection != null and session.state == .ready) {
                    requestLogsSearch(model, session, model.logs_search_buffer.text());
                }
                refreshShell(model);
            }
        },
        .logs_level_all => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                activateTab(model, index);
                model.tabs[index].session.logs_level_filter = .all;
                refreshShell(model);
            }
        },
        .logs_level_err => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                activateTab(model, index);
                model.tabs[index].session.logs_level_filter = .err;
                refreshShell(model);
            }
        },
        .logs_level_warn => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                activateTab(model, index);
                model.tabs[index].session.logs_level_filter = .warn;
                refreshShell(model);
            }
        },
        .logs_level_info => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                activateTab(model, index);
                model.tabs[index].session.logs_level_filter = .info;
                refreshShell(model);
            }
        },
        .logs_level_debug => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                activateTab(model, index);
                model.tabs[index].session.logs_level_filter = .debug;
                refreshShell(model);
            }
        },
        .logs_lines_200 => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                activateTab(model, index);
                const session = &model.tabs[index].session;
                session.logs_line_count = 200;
                if (session.connection != null and session.state == .ready and session.logs_selected_path_len > 0) {
                    requestLogsRead(model, session);
                }
                refreshShell(model);
            }
        },
        .logs_lines_500 => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                activateTab(model, index);
                const session = &model.tabs[index].session;
                session.logs_line_count = 500;
                if (session.connection != null and session.state == .ready and session.logs_selected_path_len > 0) {
                    requestLogsRead(model, session);
                }
                refreshShell(model);
            }
        },
        .logs_lines_1000 => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                activateTab(model, index);
                const session = &model.tabs[index].session;
                session.logs_line_count = 1000;
                if (session.connection != null and session.state == .ready and session.logs_selected_path_len > 0) {
                    requestLogsRead(model, session);
                }
                refreshShell(model);
            }
        },
        .logs_toggle_follow => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                activateTab(model, index);
                const session = &model.tabs[index].session;
                session.logs_following = !session.logs_following;
                session.logs_follow_ticks = 0;
                if (session.logs_following and session.connection != null and session.state == .ready and session.logs_selected_path_len > 0 and session.logs_pending_key == 0) {
                    requestLogsRead(model, session);
                }
                showToast(model, if (session.logs_following) "Live follow enabled" else "Live follow paused");
                refreshShell(model);
            }
        },
        .logs_clear_source => |pane_id| {
            if (findTabByPaneId(model, pane_id)) |index| {
                activateTab(model, index);
                requestLogsClear(model, &model.tabs[index].session);
                refreshShell(model);
            }
        },
        .history_tab_commands => {
            model.history_tab_is_audit = false;
            model.history_confirm_clear = false;
            rebuildHistoryAndAuditViews(model);
        },
        .history_tab_audit => {
            model.history_tab_is_audit = true;
            model.history_confirm_clear = false;
            rebuildHistoryAndAuditViews(model);
        },
        .history_search_edit => |edit| {
            model.history_search_buffer.apply(edit);
            model.history_confirm_clear = false;
            rebuildHistoryAndAuditViews(model);
        },
        .history_refresh => {
            model.history_confirm_clear = false;
            rebuildHistoryAndAuditViews(model);
            showToast(model, "Activity journal refreshed");
        },
        .history_replay => |row_index| replayHistoryEntry(model, row_index),
        .history_export_csv => exportHistoryOrAudit(model, .csv),
        .history_export_json => exportHistoryOrAudit(model, .json),
        .history_clear => clearHistoryOrAudit(model),
        .automation_tab_scripts => {
            model.automation_tab_is_deploy = false;
            reloadScripts(model);
            rebuildBroadcastView(model);
            refreshShell(model);
        },
        .automation_tab_deploy => {
            model.automation_tab_is_deploy = true;
            reloadDeployProfiles(model);
            refreshShell(model);
        },
        .scripts_select => |idx| {
            if (idx < model.scripts_list.items.len) {
                copyIntoBuf(&model.selected_script_id_buf, &model.selected_script_id_len, model.scripts_list.items[idx].id);
                rebuildScriptsViewRows(model);
                refreshShell(model);
            }
        },
        .scripts_open_new => openNewScriptEditor(model),
        .scripts_open_edit => |idx| openEditScriptEditor(model, idx),
        .scripts_editor_close => resetScriptEditor(model),
        .scripts_editor_name_edit => |edit| model.script_editor_name.apply(edit),
        .scripts_editor_desc_edit => |edit| model.script_editor_description.apply(edit),
        .scripts_editor_body_edit => |edit| model.script_editor_body.apply(edit),
        .scripts_editor_save => saveScriptFromEditor(model),
        .scripts_editor_delete => deleteScriptFromEditor(model, false),
        .scripts_editor_confirm_delete => deleteScriptFromEditor(model, true),
        .scripts_run_pane => |pane_id| runSelectedScriptOnPane(model, pane_id),
        .scripts_broadcast_selected => startBroadcastForSelectedScript(model),
        .scripts_broadcast_cancel => cancelActiveBroadcast(model),
        .deploy_select => |idx| {
            if (idx < model.deploy_profiles_list.items.len) {
                copyIntoBuf(&model.selected_deploy_id_buf, &model.selected_deploy_id_len, model.deploy_profiles_list.items[idx].id);
                reloadDeployProfiles(model);
                refreshShell(model);
            }
        },
        .deploy_open_new => openNewDeployEditor(model),
        .deploy_open_edit => openEditDeployEditor(model),
        .deploy_editor_close => resetDeployEditor(model),
        .deploy_editor_name_edit => |edit| model.deploy_editor_name.apply(edit),
        .deploy_editor_type_node => {
            model.deploy_editor_type = 0;
            if (model.deploy_editor_start.text().len == 0) model.deploy_editor_start.set("index.js");
        },
        .deploy_editor_type_static => {
            model.deploy_editor_type = 1;
            if (model.deploy_editor_start.text().len == 0 or std.mem.eql(u8, model.deploy_editor_start.text(), "index.js")) {
                model.deploy_editor_start.set("dist");
            }
        },
        .deploy_editor_type_custom => {
            model.deploy_editor_type = 2;
            if (model.deploy_editor_start.text().len == 0 or std.mem.eql(u8, model.deploy_editor_start.text(), "dist")) {
                model.deploy_editor_start.set("npm start");
            }
        },
        .deploy_editor_repo_edit => |edit| model.deploy_editor_repo.apply(edit),
        .deploy_editor_branch_edit => |edit| model.deploy_editor_branch.apply(edit),
        .deploy_editor_folder_edit => |edit| model.deploy_editor_folder.apply(edit),
        .deploy_editor_domain_edit => |edit| model.deploy_editor_domain.apply(edit),
        .deploy_editor_port_edit => |edit| model.deploy_editor_port.apply(edit),
        .deploy_editor_build_edit => |edit| model.deploy_editor_build.apply(edit),
        .deploy_editor_start_edit => |edit| model.deploy_editor_start.apply(edit),
        .deploy_editor_save => saveDeployFromEditor(model),
        .deploy_editor_delete => deleteDeployFromEditor(model, false),
        .deploy_editor_confirm_delete => deleteDeployFromEditor(model, true),
        .deploy_preflight => startDeployPreflight(model),
        .deploy_run => startDeployRun(model),
        .deploy_rollback => startDeployRollback(model),
        .security_tab_keys => {
            model.security_tab_is_access = false;
            ensureKeysSourcePath(model);
            refreshShell(model);
        },
        .security_tab_access => {
            model.security_tab_is_access = true;
            refreshShell(model);
        },
        .keys_source_path_edit => |edit| model.keys_source_path.apply(edit),
        .keys_scan_pane => |pane_id| startKeysScan(model, pane_id),
        .keys_scan_selected => startKeysScan(model, 0),
        .keys_comment_edit => |edit| model.keys_comment_buf.apply(edit),
        .keys_pubkey_edit => |edit| model.keys_pubkey_buf.apply(edit),
        .keys_options_edit => |edit| model.keys_options_buf.apply(edit),
        .keys_generate_ed25519 => generateLocalEd25519Key(model),
        .keys_plan_add => planAddKey(model),
        .keys_plan_revoke => |idx| planRevokeKey(model, idx),
        .keys_plan_rotate => |idx| planRotateKey(model, idx),
        .keys_apply_plan => applyKeysPendingPlan(model),
        .keys_cancel_plan => {
            if (model.keys_pending_plan) |*p| {
                p.deinit(std.heap.page_allocator);
                model.keys_pending_plan = null;
            }
            model.keys_plan_summary_len = 0;
            refreshShell(model);
        },
        .access_audit_pane => |pane_id| startAccessAudit(model, pane_id),
        .access_audit_selected => startAccessAudit(model, 0),
        .access_username_edit => |edit| model.access_username_buf.apply(edit),
        .access_pubkey_edit => |edit| model.access_pubkey_buf.apply(edit),
        .access_offboard_fp_edit => |edit| model.access_offboard_fp_buf.apply(edit),
        .access_toggle_readonly_sftp => model.access_readonly_sftp = !model.access_readonly_sftp,
        .access_toggle_create_user => model.access_create_user = !model.access_create_user,
        .access_toggle_lock_account => model.access_lock_account = !model.access_lock_account,
        .access_toggle_harden_password => model.access_harden_password = !model.access_harden_password,
        .access_toggle_harden_root => model.access_harden_root = !model.access_harden_root,
        .access_toggle_harden_max_tries => model.access_harden_max_tries = !model.access_harden_max_tries,
        .access_plan_onboard => planAccessOnboard(model),
        .access_plan_offboard => planAccessOffboard(model),
        .access_plan_harden => planAccessHarden(model),
        .access_apply_plan => applyAccessPendingPlan(model),
        .access_cancel_plan => {
            clearAccessPendingPlan(model);
            refreshShell(model);
        },
        .access_export_csv => exportAccessMap(model, false),
        .access_export_json => exportAccessMap(model, true),
        .backup_select => |idx| {
            if (idx < model.backup_jobs_list.len) {
                copyIntoBuf(&model.selected_backup_id_buf, &model.selected_backup_id_len, model.backup_jobs_list[idx].id);
                reloadBackupJobs(model);
                refreshShell(model);
            }
        },
        .backup_open_new => openNewBackupEditor(model),
        .backup_open_edit => openEditBackupEditor(model),
        .backup_editor_close => resetBackupEditor(model),
        .backup_editor_name_edit => |edit| model.backup_editor_name.apply(edit),
        .backup_editor_source_edit => |edit| model.backup_editor_source.apply(edit),
        .backup_editor_bucket_edit => |edit| model.backup_editor_bucket.apply(edit),
        .backup_editor_endpoint_edit => |edit| model.backup_editor_endpoint.apply(edit),
        .backup_editor_provider_s3 => model.backup_editor_provider = 0,
        .backup_editor_provider_b2 => model.backup_editor_provider = 1,
        .backup_editor_provider_sftp => model.backup_editor_provider = 2,
        .backup_editor_provider_local => model.backup_editor_provider = 3,
        .backup_editor_schedule_manual => model.backup_editor_schedule = 0,
        .backup_editor_schedule_daily => model.backup_editor_schedule = 1,
        .backup_editor_schedule_weekly => model.backup_editor_schedule = 2,
        .backup_editor_save => saveBackupFromEditor(model),
        .backup_editor_delete => deleteBackupFromEditor(model, false),
        .backup_editor_confirm_delete => deleteBackupFromEditor(model, true),
        .backup_probe_pane => |pane_id| startBackupProbe(model, pane_id),
        .backup_probe_selected => startBackupProbe(model, 0),
        .backup_run_now => dispatchBackupJobOp(model, .run),
        .backup_verify => dispatchBackupJobOp(model, .verify),
        .backup_restore_dir_edit => |edit| model.backup_restore_dir.apply(edit),
        .backup_restore => dispatchBackupJobOp(model, .restore),
        .vault_path_edit => |edit| model.vault_path_buf.apply(edit),
        .vault_password_edit => |edit| model.vault_password_buf.apply(edit),
        .vault_export => exportEncryptedVaultNow(model),
        .vault_preview_import => previewVaultImportNow(model),
        .vault_apply_import => applyVaultImportNow(model),
        .updates_channel_stable => {
            model.updates_channel_is_beta = false;
            showToast(model, "Update channel: Stable");
        },
        .updates_channel_beta => {
            model.updates_channel_is_beta = true;
            showToast(model, "Update channel: Beta");
        },
        .updates_toggle_auto_check => {
            model.updates_auto_check = !model.updates_auto_check;
        },
        .updates_check_now => checkForUpdatesNow(model),
        .overview_filter_group => |idx| {
            if (idx < model.group_rollup_rows_data.len) {
                const name = model.group_rollup_rows_data[idx].name;
                if (model.servers_group_filter_len > 0 and std.mem.eql(u8, model.servers_group_filter_text(), name)) {
                    model.servers_group_filter_len = 0;
                } else {
                    copyIntoBuf(&model.servers_group_filter_buf, &model.servers_group_filter_len, name);
                }
                setSection(model, .servers);
            }
        },
        .servers_clear_group_filter => {
            model.servers_group_filter_len = 0;
            refreshShell(model);
        },
        .open_add_profile => openAddProfile(model),
        .open_edit_profile => openEditProfile(model),
        .close_editor => resetEditor(model),
        .editor_name_edit => |edit| model.editor_name_buffer.apply(edit),
        .editor_host_edit => |edit| model.editor_host_buffer.apply(edit),
        .editor_user_edit => |edit| model.editor_user_buffer.apply(edit),
        .editor_port_edit => |edit| model.editor_port_buffer.apply(edit),
        .editor_key_edit => |edit| model.editor_key_buffer.apply(edit),
        .editor_secret_edit => |edit| model.editor_secret_buffer.apply(edit),
        .editor_group_edit => |edit| model.editor_group_buffer.apply(edit),
        .editor_tags_edit => |edit| model.editor_tags_buffer.apply(edit),
        .editor_auth_password => {
            model.editor_auth = .password;
            model.editor_key_has_passphrase = false;
            model.editor_secret_buffer.clear();
            model.editor_error_len = 0;
        },
        .editor_auth_key => {
            model.editor_auth = .key;
            model.editor_secret_buffer.clear();
            model.editor_error_len = 0;
        },
        .editor_auth_agent => {
            model.editor_auth = .agent;
            model.editor_key_has_passphrase = false;
            model.editor_secret_buffer.clear();
            model.editor_error_len = 0;
        },
        .editor_toggle_passphrase => {
            model.editor_key_has_passphrase = !model.editor_key_has_passphrase;
            if (!model.editor_key_has_passphrase) model.editor_secret_buffer.clear();
        },
        .editor_cycle_via => editorCycleVia(model),
        .editor_clear_via => {
            model.editor_via_id_len = 0;
            model.editor_error_len = 0;
        },
        .save_profile => saveProfile(model, fx),
        .delete_profile => deleteProfile(model, false),
        .confirm_delete_profile => deleteProfile(model, true),
        .trust_accept => {
            const key = model.trust_terminal_key;
            model.trust_visible = false;
            model.trust_terminal_key = 0;
            if (findSessionByKey(model, key)) |session| {
                if (session.connection) |connection| {
                    connection.decideTrust(true);
                    recordAuditEvent(model, "host.trust_accept", findServerIdForSession(model, session), "", "ok", model.trust_host());
                    if (session.state == .attention) session.setState(.connecting, "Saving host key...");
                    if (isActiveSession(model, session)) model.status_line = "Saving host key...";
                    refreshShell(model);
                }
            }
        },
        .trust_reject => {
            const key = model.trust_terminal_key;
            model.trust_visible = false;
            model.trust_terminal_key = 0;
            if (findSessionByKey(model, key)) |session| {
                if (session.connection) |connection| {
                    connection.decideTrust(false);
                    recordAuditEvent(model, "host.trust_reject", findServerIdForSession(model, session), "", "rejected", model.trust_host());
                    if (isActiveSession(model, session)) model.status_line = "Host key rejected";
                }
            }
        },
        .drain => |timer| {
            if (timer.outcome != .fired) return;
            const step_ms: u32 = if (model.drain_timer_mode == .slow) 250 else 16;
            if (model.toast_len > 0) {
                model.toast_ticks +|= step_ms;
                if (model.toast_ticks >= 2500) {
                    model.toast_len = 0;
                    model.toast_ticks = 0;
                    model.toast_action_kind = .none;
                    model.toast_action_label_len = 0;
                }
            }
            var refresh_needed = false;
            const morph_was_active = model.morph.isAnimating() or model.morph.whisper_len > 0;
            const hover_action = model.morph.tick(step_ms);
            if (hover_action != .none) {
                applyMorphHoverAction(model, hover_action);
            } else if (morph_was_active) {
                refresh_needed = true;
            }
            var index: usize = 0;
            while (index < model.tabs_len) : (index += 1) {
                drainSession(model, index, &refresh_needed);
            }
            if (model.broadcast_running) pumpBroadcastJob(model);
            pumpAiWorkspace(model, &refresh_needed);
            reapRetiredConnections(false);
            if (refresh_needed) refreshShell(model);
        },
        .show_terminal => setView(model, .terminal),
        .show_files => setView(model, .files),
        .show_monitor => setView(model, .monitor),
        .monitor_refresh => requestMonitor(model),
        .show_logs => setView(model, .logs),
        .open_settings => {
            model.palette_open = false;
            model.settings_open = true;
            model.settings_section = if (model.has_active_tab()) .credentials else .appearance;
            model.status_line = "Settings";
        },
        .settings_appearance => model.settings_section = .appearance,
        .settings_terminal => model.settings_section = .terminal,
        .settings_updates => model.settings_section = .updates,
        .settings_data => {
            model.settings_section = .data;
            ensureVaultDefaultPath(model);
        },
        .settings_credentials => model.settings_section = .credentials,
        .settings_ai_exa => {
            model.settings_section = .ai_exa;
            reloadAiWorkspaceState(model);
            if (model.ai_provider_editing_id_len == 0 and model.ai_providers_list.len > 0) {
                loadAiProviderIntoForm(model, 0);
            } else if (model.ai_providers_list.len == 0 and model.ai_provider_base_url_buf.text().len == 0) {
                resetAiProviderForm(model);
            }
        },
        .open_ai_settings => {
            model.palette_open = false;
            model.settings_open = true;
            model.settings_section = .ai_exa;
            reloadAiWorkspaceState(model);
            if (model.ai_provider_editing_id_len == 0 and model.ai_providers_list.len > 0) {
                loadAiProviderIntoForm(model, 0);
            } else if (model.ai_providers_list.len == 0 and model.ai_provider_base_url_buf.text().len == 0) {
                resetAiProviderForm(model);
            }
            model.status_line = "AI & Exa Settings";
        },
        .open_server_ai => |id| {
            openTab(model, id, .ai);
            reloadAiWorkspaceState(model);
            syncAiContextSummary(model);
        },
        .ai_provider_new => {
            resetAiProviderForm(model);
            model.ai_provider_form_open = true;
        },
        .ai_provider_cancel => {
            resetAiProviderForm(model);
        },
        .ai_provider_select => |idx| selectAiProviderByIndex(model, idx),
        .ai_provider_edit_row => |idx| {
            loadAiProviderIntoForm(model, idx);
            model.ai_provider_form_open = true;
        },
        .ai_provider_name_edit => |edit| model.ai_provider_name_buf.apply(edit),
        .ai_provider_base_url_edit => |edit| model.ai_provider_base_url_buf.apply(edit),
        .ai_provider_model_edit => |edit| model.ai_provider_model_buf.apply(edit),
        .ai_provider_apikey_edit => |edit| model.ai_provider_apikey_buf.apply(edit),
        .ai_provider_adapter_responses => model.ai_provider_adapter_is_chat = false,
        .ai_provider_adapter_chat => model.ai_provider_adapter_is_chat = true,
        .ai_provider_tool_native => model.ai_provider_tool_is_native = true,
        .ai_provider_tool_structured => model.ai_provider_tool_is_native = false,
        .ai_provider_save => saveAiProvider(model, fx),
        .ai_provider_delete => deleteAiProvider(model, fx),
        .ai_provider_save_key => saveAiProviderKey(model, fx),
        .ai_provider_forget_key => forgetAiProviderKey(model, fx),
        .ai_provider_test => startAiProviderTest(model),
        .exa_toggle_enabled => {
            model.exa_enabled_flag = !model.exa_enabled_flag;
            saveExaConfig(model);
        },
        .exa_region_us => {
            model.exa_region_is_eu = false;
            saveExaConfig(model);
        },
        .exa_region_eu => {
            model.exa_region_is_eu = true;
            saveExaConfig(model);
        },
        .exa_mode_auto => {
            model.exa_mode_is_lite = false;
            saveExaConfig(model);
        },
        .exa_mode_lite => {
            model.exa_mode_is_lite = true;
            saveExaConfig(model);
        },
        .exa_default_domains_edit => |edit| model.exa_default_domains_buf.apply(edit),
        .exa_save_config => saveExaConfig(model),
        .exa_apikey_edit => |edit| model.exa_apikey_buf.apply(edit),
        .exa_save_key => saveExaApiKey(model, fx),
        .exa_forget_key => forgetExaApiKey(model, fx),
        .exa_test_connection => startExaTestConnection(model),
        .ai_toggle_disclosure => {
            model.ai_disclosure_accepted_flag = !model.ai_disclosure_accepted_flag;
            if (ai_workspace) |ws| ws.setDisclosureAccepted(model.ai_disclosure_accepted_flag);
            model.ai_error_len = 0;
        },
        .ai_toggle_include_logs => {
            model.ai_include_logs_flag = !model.ai_include_logs_flag;
            if (ai_workspace) |ws| ws.setDisclosureAccepted(false);
            model.ai_disclosure_accepted_flag = false;
            syncAiContextSummary(model);
        },
        .ai_remove_excerpt => |idx| {
            if (ai_workspace) |ws| ws.removeWebExcerpt(idx);
            rebuildAiAttachedExcerpts(model);
        },
        .ai_clear_excerpts => {
            if (ai_workspace) |ws| ws.clearWebExcerpts();
            rebuildAiAttachedExcerpts(model);
            showToast(model, "Cleared attached web excerpts");
        },
        .exa_lookup_mode_search => {
            model.exa_lookup_is_fetch = false;
            model.exa_leak_warning_open = false;
        },
        .exa_lookup_mode_fetch => {
            model.exa_lookup_is_fetch = true;
            model.exa_leak_warning_open = false;
        },
        .exa_query_edit => |edit| {
            model.exa_query_buf.apply(edit);
            model.exa_leak_warning_open = false;
        },
        .exa_domains_edit => |edit| model.exa_domains_buf.apply(edit),
        .exa_run_lookup => runExaLookupWithGuard(model, false),
        .exa_cancel_lookup => cancelActiveExaWorker(model),
        .exa_redact_and_run => redactAndRunExaLookup(model),
        .exa_send_anyway => runExaLookupWithGuard(model, true),
        .exa_dismiss_leak_warning => {
            model.exa_leak_warning_open = false;
            clearExaLeakRows(model);
        },
        .exa_attach_result => |idx| attachExaResultByIndex(model, idx),
        .ai_composer_edit => |edit| model.ai_composer_buf.apply(edit),
        .ai_prompt_disk => model.ai_composer_buf.set("Why is this server low on disk space?"),
        .ai_prompt_services => model.ai_composer_buf.set("Check the services that need attention."),
        .ai_prompt_load => model.ai_composer_buf.set("Explain the recent load and memory pressure."),
        .ai_send_message => sendAiComposerMessage(model),
        .ai_cancel_turn => cancelActiveAiTurn(model),
        .ai_clear_chat => clearAiConversation(model),
        .ai_cmd_proposal_edit => |edit| editAiCommandProposal(model, edit),
        .ai_toggle_destructive_ack => {
            model.ai_cmd_destructive_ack = !model.ai_cmd_destructive_ack;
            model.ai_error_len = 0;
        },
        .ai_cmd_proposal_approve => approveAiCommandProposal(model),
        .ai_cmd_proposal_reject => rejectAiCommandProposal(model),
        .ai_web_proposal_edit => |edit| editAiWebToolProposal(model, edit),
        .ai_web_proposal_redact => redactAiWebToolProposal(model),
        .ai_web_proposal_approve => approveAiWebToolProposal(model),
        .ai_web_proposal_reject => rejectAiWebToolProposal(model),
        .close_settings => model.settings_open = false,
        .system_appearance_changed => |appearance| {
            const is_dark_os = appearance.color_scheme == .dark;
            model.system_dark = is_dark_os;
            if (model.theme_pref == .system) model.dark = is_dark_os;
            model.morph.reduce_motion = appearance.reduce_motion;
            model.morph.high_contrast = appearance.high_contrast;
            if (appearance.reduce_motion) {
                model.morph.snapAllSprings();
            }
            rebuildMorphTelemetry(model);
        },
        .toggle_theme => {
            const next_dark = !model.dark;
            model.theme_pref = if (next_dark) .dark else .light;
            model.dark = next_dark;
        },
        .theme_system => {
            model.theme_pref = .system;
            model.dark = model.system_dark;
        },
        .theme_light => {
            model.theme_pref = .light;
            model.dark = false;
        },
        .theme_dark => {
            model.theme_pref = .dark;
            model.dark = true;
        },
        .shell_notice => showToast(model, "Multi-pane layout arrives with multi-session support"),
        .toggle_sidebar => {
            model.sidebar_collapsed = !model.sidebar_collapsed;
            model.morph.setSidebarExpanded(!model.sidebar_collapsed);
        },
        .fleet_filter_edit => |edit| {
            model.fleet_filter.apply(edit);
            rebuildFleetRows(model);
        },
        .toggle_group => |index| {
            if (index < model.group_collapsed.len) model.group_collapsed[index] = !model.group_collapsed[index];
            rebuildFleetRows(model);
        },
        .show_section => |name| {
            const section = parseSection(name) orelse return;
            setSection(model, section);
        },
        .show_overview => setSection(model, .overview),
        .show_servers => setSection(model, .servers),
        .show_activity => setSection(model, .activity),
        .show_automation => setSection(model, .automation),
        .show_security => setSection(model, .security),
        .show_backups_section => setSection(model, .backups),
        .show_ai_context => setSection(model, .ai_context),
        .show_scripts => setView(model, .scripts),
        .show_deploy => setView(model, .deploy),
        .show_keys => setView(model, .keys),
        .show_backups_view => setView(model, .backups),
        .show_ai => setView(model, .ai),
        .show_vnc => setView(model, .vnc),
        .show_history => setView(model, .history),
        .show_agent => setView(model, .agent),
        .vnc_port_edit => |edit| {
            model.vnc_port_input.apply(edit);
            if (model.activeSessionMut()) |session| {
                applyVncPortInputToSession(model, session);
                refreshShell(model);
            }
        },
        .vnc_password_edit => |edit| model.vnc_password_input.apply(edit),
        .vnc_clipboard_edit => |edit| model.vnc_clipboard_input.apply(edit),
        .vnc_probe_pane => |pane_id| vncProbeForPane(model, pane_id),
        .vnc_start_pane => |pane_id| vncStartForPane(model, pane_id),
        .vnc_connect_pane => |pane_id| vncConnectForPane(model, fx, pane_id),
        .vnc_disconnect_pane => |pane_id| vncDisconnectForPane(model, fx, pane_id),
        .vnc_toggle_scale_pane => |pane_id| vncToggleScaleForPane(model, pane_id),
        .vnc_toggle_fullscreen_pane => |pane_id| vncToggleFullscreenForPane(model, pane_id),
        .vnc_send_ctrl_alt_del_pane => |pane_id| vncSendCtrlAltDelForPane(model, pane_id),
        .vnc_send_clipboard_pane => |pane_id| vncSendClipboardForPane(model, pane_id),
        .vnc_copy_clipboard_pane => |pane_id| vncCopyClipboardForPane(model, pane_id),
        .agent_custom_socket_edit => |edit| model.agent_custom_socket_buf.apply(edit),
        .agent_refresh => refreshLocalAgent(model, true),
        .jump_cycle_pane => |pane_id| cycleJumpHostForPane(model, pane_id),
        .jump_clear_pane => |pane_id| updateJumpHostForPane(model, pane_id, null),
        .terminal_font_12 => {
            model.terminal_font_size = 12;
            showToast(model, "Terminal font size: 12 px");
        },
        .terminal_font_13 => {
            model.terminal_font_size = 13;
            showToast(model, "Terminal font size: 13 px");
        },
        .terminal_font_14 => {
            model.terminal_font_size = 14;
            showToast(model, "Terminal font size: 14 px");
        },
        .terminal_font_15 => {
            model.terminal_font_size = 15;
            showToast(model, "Terminal font size: 15 px");
        },
        .terminal_font_16 => {
            model.terminal_font_size = 16;
            showToast(model, "Terminal font size: 16 px");
        },
        .terminal_cursor_block => {
            model.terminal_cursor_style = .block;
            showToast(model, "Terminal cursor: Block");
        },
        .terminal_cursor_bar => {
            model.terminal_cursor_style = .bar;
            showToast(model, "Terminal cursor: Bar");
        },
        .terminal_cursor_underline => {
            model.terminal_cursor_style = .underline;
            showToast(model, "Terminal cursor: Underline");
        },
        .terminal_scrollback_2000 => {
            model.terminal_scrollback_limit = 2_000;
            showToast(model, "Scrollback limit: 2,000 lines");
        },
        .terminal_scrollback_10000 => {
            model.terminal_scrollback_limit = 10_000;
            showToast(model, "Scrollback limit: 10,000 lines");
        },
        .terminal_scrollback_50000 => {
            model.terminal_scrollback_limit = 50_000;
            showToast(model, "Scrollback limit: 50,000 lines");
        },
        .terminal_toggle_copy_on_select => {
            model.terminal_copy_on_select = !model.terminal_copy_on_select;
        },
        .terminal_toggle_visual_bell => {
            model.terminal_visual_bell = !model.terminal_visual_bell;
        },
        .open_server => |id| openTab(model, id, .terminal),
        .edit_server => |id| {
            openTab(model, id, .terminal);
            openEditProfile(model);
        },
        .activate_tab => |index| activateTab(model, index),
        .close_tab => |index| closeTab(model, index),
        .choose_view => |name| {
            const view = parseRoute(name) orelse return;
            setView(model, view);
        },
        .toggle_views_menu => {
            model.pane_menu_pane_id = 0;
            model.pane_menu_open = false;
            model.layout_menu_open = false;
            if (model.activeSession()) |session| {
                model.views_menu_pane_id = if (model.views_menu_pane_id == session.terminal_key) 0 else session.terminal_key;
            } else {
                model.views_menu_pane_id = 0;
            }
            model.views_menu_open = model.views_menu_pane_id != 0;
            if (model.views_menu_open) {
                model.morph.open(.pane_views, .root, model.views_menu_pane_id, false, 236.0, 260.0);
            } else {
                model.morph.close(false);
            }
            refreshShell(model);
        },
        .toggle_pane_menu => {
            model.views_menu_pane_id = 0;
            model.views_menu_open = false;
            model.layout_menu_open = false;
            if (model.activeSession()) |session| {
                model.pane_menu_pane_id = if (model.pane_menu_pane_id == session.terminal_key) 0 else session.terminal_key;
            } else {
                model.pane_menu_pane_id = 0;
            }
            model.pane_menu_open = model.pane_menu_pane_id != 0;
            if (model.pane_menu_open) {
                model.morph.open(.pane_actions, .root, model.pane_menu_pane_id, false, 260.0, 220.0);
            } else {
                model.morph.close(false);
            }
            refreshShell(model);
        },
        .open_palette => {
            model.palette_open = true;
            model.palette_query.clear();
            closeWorkspaceMenus(model);
            model.morph.open(.palette, .root, 0, false, 540.0, 340.0);
            rebuildPaletteServers(model);
            model.morph.setPaletteTargetHeight(model.palette_list_height(), true);
            refreshShell(model);
        },
        .close_palette => {
            model.palette_open = false;
            if (model.morph.surface == .palette) model.morph.close(false);
        },
        .palette_edit => |edit| {
            model.palette_query.apply(edit);
            rebuildPaletteServers(model);
            model.morph.setPaletteTargetHeight(model.palette_list_height(), false);
        },
        .palette_submit => executeTopPaletteMatch(model),
        .refresh_profiles => {
            reloadProfiles(model);
            model.status_line = "Fleet refreshed";
            showToast(model, "Fleet refreshed");
        },
        .toggle_status_drip => {
            model.views_menu_pane_id = 0;
            model.views_menu_open = false;
            model.pane_menu_pane_id = 0;
            model.pane_menu_open = false;
            model.layout_menu_open = false;
            if (model.morph.surface == .status_drip) {
                model.morph.close(false);
            } else {
                model.morph.open(.status_drip, .root, 0, false, 290.0, 56.0);
            }
            refreshShell(model);
        },
        .hover_enter_status_drip => {
            const action = model.morph.hover.onTriggerEnter(.status_drip, model.morph.hover_drip_enabled, model.morph.surface != .closed);
            applyMorphHoverAction(model, action);
        },
        .hover_leave_status_drip => {
            model.morph.hover.onTriggerLeave(.status_drip, model.morph.opened_by_hover and model.morph.surface == .status_drip);
        },
        .status_drip_primary_action => {
            model.morph.close(false);
            if (model.has_active_tab()) {
                setView(model, .monitor);
            } else {
                setSection(model, .servers);
            }
        },
        .toggle_top_drip => {
            model.views_menu_pane_id = 0;
            model.views_menu_open = false;
            model.pane_menu_pane_id = 0;
            model.pane_menu_open = false;
            model.layout_menu_open = false;
            if (model.morph.surface == .top_drip) {
                model.morph.close(false);
            } else {
                model.morph.open(.top_drip, .root, 0, false, 360.0, 178.0);
            }
            refreshShell(model);
        },
        .hover_enter_top_drip => {
            const action = model.morph.hover.onTriggerEnter(.top_drip, model.morph.hover_drip_enabled, model.morph.surface != .closed);
            applyMorphHoverAction(model, action);
        },
        .hover_leave_top_drip => {
            model.morph.hover.onTriggerLeave(.top_drip, model.morph.opened_by_hover and model.morph.surface == .top_drip);
        },
        .hover_enter_morph_surface => {
            model.morph.hover.onSurfaceEnter();
        },
        .hover_leave_morph_surface => {
            model.morph.hover.onSurfaceLeave(model.morph.opened_by_hover);
        },
        .close_morph_menu => {
            model.morph.close(false);
            refreshShell(model);
        },
        .drip_show_servers => {
            model.morph.opened_by_hover = false;
            model.morph.setSubView(.drip_servers, 360.0, 290.0);
            refreshShell(model);
        },
        .drip_open_terminal => {
            closeWorkspaceMenus(model);
            if (model.has_active_tab()) {
                setView(model, .terminal);
            } else if (model.servers.len > 0) {
                openTab(model, model.servers[0].id, .terminal);
            } else {
                setSection(model, .servers);
            }
        },
        .drip_open_files => {
            closeWorkspaceMenus(model);
            if (model.has_active_tab()) {
                setView(model, .files);
            } else if (model.servers.len > 0) {
                openTab(model, model.servers[0].id, .files);
            } else {
                setSection(model, .servers);
            }
        },
        .drip_show_frames => {
            model.morph.opened_by_hover = false;
            model.morph.setSubView(.drip_frames, 360.0, 260.0);
            refreshShell(model);
        },
        .drip_show_layouts => {
            model.morph.opened_by_hover = false;
            model.morph.setSubView(.drip_layouts, 360.0, 210.0);
            refreshShell(model);
        },
        .drip_back_root => {
            model.morph.setSubView(.root, 360.0, 178.0);
            refreshShell(model);
        },
        .drip_drag => |event| handleDripDrag(model, event),
        .dock_drip_top => dockDripToEdge(model, .top),
        .dock_drip_left => dockDripToEdge(model, .left),
        .dock_drip_right => dockDripToEdge(model, .right),
        .toggle_edge_drawer => {
            model.views_menu_pane_id = 0;
            model.views_menu_open = false;
            model.pane_menu_pane_id = 0;
            model.pane_menu_open = false;
            model.layout_menu_open = false;
            if (model.morph.surface == .edge_drawer) {
                model.morph.close(false);
            } else {
                model.morph.open(.edge_drawer, .root, 0, false, 272.0, 320.0);
            }
            refreshShell(model);
        },
        .hover_enter_edge_drawer => {
            const action = model.morph.hover.onTriggerEnter(.edge_drawer, true, model.morph.surface != .closed);
            applyMorphHoverAction(model, action);
        },
        .hover_leave_edge_drawer => {
            model.morph.hover.onTriggerLeave(.edge_drawer, model.morph.opened_by_hover and model.morph.surface == .edge_drawer);
        },
        .open_save_frame_form => openSaveFrameForm(model),
        .close_save_frame_form => {
            model.frame_save_error_len = 0;
            if (model.layout_menu_open) {
                model.morph.setSubView(.root, 310.0, 260.0);
            } else {
                model.morph.setSubView(.drip_frames, 360.0, 260.0);
            }
            refreshShell(model);
        },
        .frame_name_edit => |edit| {
            model.frame_name_buffer.apply(edit);
            model.frame_save_error_len = 0;
        },
        .save_workspace_frame => saveCurrentWorkspaceFrame(model),
        .load_saved_frame => |idx| loadSavedWorkspaceFrame(model, idx),
        .delete_saved_frame => |idx| deleteSavedWorkspaceFrame(model, idx),
        .pane_menu_show_dock => {
            model.morph.setSubView(.pane_dock, 312.0, 260.0);
            refreshShell(model);
        },
        .pane_menu_back_root => {
            model.morph.setSubView(.root, 260.0, 220.0);
            refreshShell(model);
        },
        .set_glass_look_liquid => {
            model.morph.glass_look = .liquid_glass;
            refreshShell(model);
            showToast(model, "Glass look: Liquid glass");
        },
        .set_glass_look_frosted => {
            model.morph.glass_look = .frosted;
            refreshShell(model);
            showToast(model, "Glass look: Frosted");
        },
        .set_glass_look_smoke => {
            model.morph.glass_look = .smoke;
            refreshShell(model);
            showToast(model, "Glass look: Smoke");
        },
        .set_glass_look_solid => {
            model.morph.glass_look = .solid;
            refreshShell(model);
            showToast(model, "Glass look: Solid");
        },
        .toggle_hover_drip => {
            model.morph.hover_drip_enabled = !model.morph.hover_drip_enabled;
            if (!model.morph.hover_drip_enabled) model.morph.hover.reset(false);
            showToast(model, if (model.morph.hover_drip_enabled) "Hover-to-drip enabled" else "Hover-to-drip disabled");
        },
        .toast_trigger_action => {
            switch (model.toast_action_kind) {
                .none => {},
                .undo_layout => {
                    const restore = model.prev_layout_variant;
                    model.toast_len = 0;
                    model.toast_ticks = 0;
                    model.toast_action_kind = .none;
                    model.toast_action_label_len = 0;
                    model.layout_variant = restore;
                    model.layout_custom = false;
                    model.focused_pane_id = 0;
                    syncWorkspaceLayout(model);
                    refreshShell(model);
                    showToast(model, "Restored previous layout");
                },
            }
        },
        .dismiss_toast => {
            model.toast_len = 0;
            model.toast_ticks = 0;
            model.toast_action_kind = .none;
            model.toast_action_label_len = 0;
        },
        .morph_alt_tap => {
            if (model.morph.noteAltTap()) {
                if (model.morph.surface == .closed) {
                    model.views_menu_pane_id = 0;
                    model.views_menu_open = false;
                    model.pane_menu_pane_id = 0;
                    model.pane_menu_open = false;
                    model.layout_menu_open = false;
                    if (model.morph.dock_edge == .top) {
                        model.morph.open(.top_drip, .root, 0, false, 360.0, 178.0);
                    } else {
                        model.morph.open(.edge_drawer, .root, 0, false, 272.0, 320.0);
                    }
                } else {
                    model.morph.close(false);
                }
                refreshShell(model);
            }
        },
        .chrome_changed => |chrome| {
            const min_header: f32 = if (builtin.os.tag == .windows) 44.0 else 52.0;
            model.chrome_top = @max(min_header, chrome.insets.top);
            model.chrome_leading_inset = chrome.insets.left;
            model.chrome_trailing_inset = chrome.insets.right;
        },
    }
}

pub fn onChrome(chrome: native_sdk.platform.WindowChrome) ?Msg {
    return .{ .chrome_changed = chrome };
}

pub fn onAppearance(appearance: native_sdk.platform.Appearance) ?Msg {
    return .{ .system_appearance_changed = appearance };
}

pub fn onKey(keyboard: canvas.WidgetKeyboardEvent) ?Msg {
    if (keyboard.phase != .key_down) return null;
    if (keyboard.modifiers.hasCommandModifier() and std.ascii.eqlIgnoreCase(keyboard.key, "k")) return .open_palette;
    if (keyboard.modifiers.hasCommandModifier() and std.mem.eql(u8, keyboard.key, ",")) return .open_settings;
    if (!keyboard.modifiers.control and !keyboard.modifiers.super and !keyboard.modifiers.shift and
        (std.ascii.eqlIgnoreCase(keyboard.key, "alt") or std.ascii.eqlIgnoreCase(keyboard.key, "option")))
    {
        return .morph_alt_tap;
    }
    if (std.ascii.eqlIgnoreCase(keyboard.key, "enter") or std.ascii.eqlIgnoreCase(keyboard.key, "return")) {
        if (app_handle) |app| {
            if (app.model.palette_open and app.model.palette_has_query()) return .palette_submit;
        }
    }
    if (std.mem.eql(u8, keyboard.key, "escape")) {
        if (app_handle) |app| {
            if (app.model.palette_open) return .close_palette;
            if (app.model.script_editor_open) return .scripts_editor_close;
            if (app.model.deploy_editor_open) return .deploy_editor_close;
            if (app.model.backup_editor_open) return .backup_editor_close;
            if (app.model.file_editor_open) return .file_editor_close;
            if (app.model.files_dialog_kind != .none) return .files_dialog_close;
            if (app.model.settings_open) return .close_settings;
            if (app.model.editor_open) return .close_editor;
            if (app.model.trust_visible) return .trust_reject;
            if (app.model.layout_menu_open) {
                if (app.model.morph.subview == .save_frame) return .close_save_frame_form;
                return .close_layout_menu;
            }
            if (app.model.views_menu_pane_id != 0) return .{ .toggle_views_menu_for = app.model.views_menu_pane_id };
            if (app.model.pane_menu_pane_id != 0) {
                if (app.model.morph.subview == .pane_dock) return .pane_menu_back_root;
                return .{ .toggle_pane_menu_for = app.model.pane_menu_pane_id };
            }
            if (app.model.morph.surface != .closed) {
                if (app.model.morph.subview != .root) return .drip_back_root;
                return .close_morph_menu;
            }
            if (app.model.focused_pane_id != 0) return .exit_focus;
        }
    }
    return null;
}

const Palette = struct {
    background: canvas.Color,
    surface: canvas.Color,
    surface_subtle: canvas.Color,
    surface_pressed: canvas.Color,
    text: canvas.Color,
    text_muted: canvas.Color,
    border: canvas.Color,
    accent: canvas.Color,
    accent_text: canvas.Color,
    destructive: canvas.Color,
    success: canvas.Color,
    warning: canvas.Color,
    info: canvas.Color,
    shadow: canvas.Color,
    scrim: canvas.Color,
};

// Apple Liquid Glass — Dark obsidian material (opaque surfaces prevent hover/press alpha bleed)
const dark_palette = Palette{
    .background = canvas.Color.rgb8(0x0a, 0x0e, 0x15),
    .surface = canvas.Color.rgb8(0x15, 0x1c, 0x28),
    .surface_subtle = canvas.Color.rgb8(0x10, 0x16, 0x20),
    .surface_pressed = canvas.Color.rgb8(0x21, 0x2b, 0x3d),
    .text = canvas.Color.rgb8(0xf1, 0xf5, 0xf9),
    .text_muted = canvas.Color.rgb8(0x8e, 0x9d, 0xb5),
    .border = canvas.Color.rgba8(0xff, 0xff, 0xff, 0x24),
    .accent = canvas.Color.rgb8(0x0a, 0x84, 0xff),
    .accent_text = canvas.Color.rgb8(0xff, 0xff, 0xff),
    .destructive = canvas.Color.rgb8(0xff, 0x45, 0x3a),
    .success = canvas.Color.rgb8(0x30, 0xd1, 0x58),
    .warning = canvas.Color.rgb8(0xff, 0x9f, 0x0a),
    .info = canvas.Color.rgb8(0xbf, 0x5a, 0xf2),
    .shadow = canvas.Color.rgba8(0x00, 0x00, 0x00, 0x80),
    .scrim = canvas.Color.rgba8(0x04, 0x07, 0x0e, 0x6c),
};

// Apple Liquid Glass — Light porcelain material (opaque surfaces prevent hover/press alpha bleed)
const light_palette = Palette{
    .background = canvas.Color.rgb8(0xed, 0xf1, 0xf6),
    .surface = canvas.Color.rgb8(0xff, 0xff, 0xff),
    .surface_subtle = canvas.Color.rgb8(0xf4, 0xf7, 0xfb),
    .surface_pressed = canvas.Color.rgb8(0xe3, 0xe9, 0xf3),
    .text = canvas.Color.rgb8(0x0f, 0x17, 0x2a),
    .text_muted = canvas.Color.rgb8(0x5c, 0x6b, 0x7f),
    .border = canvas.Color.rgba8(0x0f, 0x17, 0x2a, 0x1c),
    .accent = canvas.Color.rgb8(0x00, 0x71, 0xe3),
    .accent_text = canvas.Color.rgb8(0xff, 0xff, 0xff),
    .destructive = canvas.Color.rgb8(0xff, 0x3b, 0x30),
    .success = canvas.Color.rgb8(0x28, 0xcd, 0x41),
    .warning = canvas.Color.rgb8(0xff, 0x95, 0x00),
    .info = canvas.Color.rgb8(0xaf, 0x52, 0xde),
    .shadow = canvas.Color.rgba8(0x0f, 0x17, 0x2a, 0x14),
    .scrim = canvas.Color.rgba8(0x0f, 0x17, 0x2a, 0x38),
};

pub fn appTokens(model: *const Model) canvas.DesignTokens {
    var tokens = canvas.DesignTokens.theme(.{ .color_scheme = if (model.dark) .dark else .light });
    const palette = if (model.dark) dark_palette else light_palette;
    const look = model.morph.effectiveLook();
    const accent_wash = if (model.dark)
        canvas.Color.rgba8(0x0a, 0x84, 0xff, 0x30)
    else
        canvas.Color.rgba8(0x00, 0x71, 0xe3, 0x1e);
    const hover_wash = if (model.dark)
        canvas.Color.rgba8(0xff, 0xff, 0xff, 0x10)
    else
        canvas.Color.rgba8(0x0f, 0x17, 0x2a, 0x0b);
    const pressed_wash = if (model.dark)
        canvas.Color.rgba8(0xff, 0xff, 0xff, 0x1a)
    else
        canvas.Color.rgba8(0x0f, 0x17, 0x2a, 0x14);
    const glass_bg = switch (look) {
        .liquid_glass => if (model.dark)
            canvas.Color.rgba8(0x16, 0x1e, 0x2c, 0xc2)
        else
            canvas.Color.rgba8(0xf8, 0xfa, 0xfd, 0xc8),
        .frosted => if (model.dark)
            canvas.Color.rgba8(0x17, 0x1f, 0x2e, 0xde)
        else
            canvas.Color.rgba8(0xf7, 0xf9, 0xfd, 0xe4),
        .smoke => if (model.dark)
            canvas.Color.rgba8(0x0b, 0x0f, 0x17, 0xee)
        else
            canvas.Color.rgba8(0xe4, 0xea, 0xf3, 0xf0),
        .solid => palette.surface,
    };
    const dialog_glass_bg = switch (look) {
        .liquid_glass => if (model.dark)
            canvas.Color.rgba8(0x14, 0x1b, 0x28, 0xde)
        else
            canvas.Color.rgba8(0xf8, 0xfa, 0xfd, 0xe0),
        .frosted => if (model.dark)
            canvas.Color.rgba8(0x15, 0x1c, 0x28, 0xeb)
        else
            canvas.Color.rgba8(0xf8, 0xfa, 0xfd, 0xed),
        .smoke => if (model.dark)
            canvas.Color.rgba8(0x0b, 0x0f, 0x17, 0xf2)
        else
            canvas.Color.rgba8(0xe6, 0xec, 0xf4, 0xf3),
        .solid => palette.surface,
    };
    const glass_border = switch (look) {
        .liquid_glass => if (model.dark)
            canvas.Color.rgba8(0xff, 0xff, 0xff, 0x38)
        else
            canvas.Color.rgba8(0x0f, 0x17, 0x2a, 0x24),
        .frosted => if (model.dark)
            canvas.Color.rgba8(0xff, 0xff, 0xff, 0x2c)
        else
            canvas.Color.rgba8(0x0f, 0x17, 0x2a, 0x20),
        .smoke => if (model.dark)
            canvas.Color.rgba8(0xff, 0xff, 0xff, 0x26)
        else
            canvas.Color.rgba8(0x0f, 0x17, 0x2a, 0x26),
        .solid => palette.border,
    };
    tokens.colors.background = palette.background;
    tokens.colors.surface = palette.surface;
    tokens.colors.surface_subtle = palette.surface_subtle;
    tokens.colors.surface_pressed = palette.surface_pressed;
    tokens.colors.text = palette.text;
    tokens.colors.text_muted = palette.text_muted;
    tokens.colors.border = palette.border;
    tokens.colors.accent = palette.accent;
    tokens.colors.accent_text = palette.accent_text;
    tokens.colors.destructive = palette.destructive;
    tokens.colors.success = palette.success;
    tokens.colors.warning = palette.warning;
    tokens.colors.info = palette.info;
    tokens.colors.focus_ring = palette.accent;
    tokens.colors.shadow = palette.shadow;
    tokens.colors.scrim = palette.scrim;
    tokens.spacing = .{ .xs = 4, .sm = 8, .md = 12, .lg = 16, .xl = 20 };
    tokens.radius = .{ .none = 0, .sm = 6, .md = 8, .lg = 12, .xl = 16 };
    // Floating MorphGlass dialogs and toast cards track GlassLook while staying invariant across rest/hover/press (never shifting opacity on pointer hover).
    tokens.controls.dialog = .{
        .background = dialog_glass_bg,
        .hover_background = dialog_glass_bg,
        .active_background = dialog_glass_bg,
        .pressed_background = dialog_glass_bg,
        .border = glass_border,
        .radius = tokens.radius.xl,
    };
    tokens.controls.card = .{
        .background = dialog_glass_bg,
        .hover_background = dialog_glass_bg,
        .active_background = dialog_glass_bg,
        .pressed_background = dialog_glass_bg,
        .border = glass_border,
        .radius = tokens.radius.lg,
    };
    const glass_surface_tokens = canvas.ControlVisualTokens{
        .background = glass_bg,
        .hover_background = glass_bg,
        .active_background = glass_bg,
        .pressed_background = glass_bg,
        .border = glass_border,
        .radius = tokens.radius.xl,
    };
    tokens.controls.popover = glass_surface_tokens;
    tokens.controls.menu_surface = glass_surface_tokens;
    tokens.controls.dropdown_menu = glass_surface_tokens;
    tokens.controls.menu_item = .{
        .hover_background = accent_wash,
        .active_background = palette.accent,
        .pressed_background = palette.accent,
        .active_foreground = palette.accent_text,
        .radius = tokens.radius.md,
    };
    tokens.controls.tabs = .{
        .background = palette.surface_subtle,
        .border = glass_border,
        .radius = tokens.radius.md,
    };
    tokens.controls.segmented_control = if (look == .solid) .{
        .active_background = palette.surface,
        .active_foreground = palette.text,
        .border = palette.border,
        .foreground = palette.text,
        .radius = tokens.radius.sm,
    } else .{
        .active_background = palette.accent,
        .active_foreground = palette.accent_text,
        .border = glass_border,
        .foreground = palette.text,
        .radius = tokens.radius.sm,
    };
    tokens.controls.list_item = .{
        .hover_background = hover_wash,
        .active_background = accent_wash,
        .pressed_background = pressed_wash,
        .radius = tokens.radius.md,
    };
    tokens.controls.toggle_button = .{
        .hover_background = hover_wash,
        .active_background = accent_wash,
        .pressed_background = pressed_wash,
        .border = palette.border,
        .radius = tokens.radius.md,
    };
    tokens.controls.button_secondary = .{
        .background = palette.surface,
        .hover_background = palette.surface_subtle,
        .active_background = palette.surface_pressed,
        .pressed_background = palette.surface_pressed,
        .border = palette.border,
    };
    tokens.controls.button_outline = .{
        .background = palette.surface,
        .hover_background = palette.surface_subtle,
        .active_background = palette.surface_pressed,
        .pressed_background = palette.surface_pressed,
        .border = palette.border,
    };
    tokens.controls.button_ghost = .{
        .hover_background = hover_wash,
        .pressed_background = pressed_wash,
    };
    tokens.controls.progress = .{
        .background = palette.surface_pressed,
        .active_background = palette.accent,
    };
    // Enable localized GPU/live glass blur on floating menus, palettes, dialogs, and toast pills while keeping full-window scrim blur at 0 for 60-120 FPS scrolling.
    const blur_md = look.blurRadius();
    tokens.blur = .{
        .none = 0,
        .sm = if (blur_md > 0) @max(8.0, blur_md * 0.65) else 0,
        .md = blur_md,
        .scrim = 0,
    };
    tokens.shadow = .{
        .none = .{ .y = 0, .blur = 0, .spread = 0 },
        .xs = .{ .y = 1, .blur = 2, .spread = 0 },
        .sm = .{ .y = 4, .blur = 14, .spread = -4 },
        .md = .{ .y = 16, .blur = 36, .spread = -8 },
    };
    tokens.motion = .{
        .fast_ms = 140,
        .normal_ms = 220,
        .slow_ms = 320,
        .easing = .spring,
        .spring = .{ .mass = 1, .stiffness = 280, .damping = 26 },
    };
    tokens.metrics.spinner_style = .segmented;
    tokens.metrics.control_height_sm = 26;
    tokens.metrics.control_height = 30;
    tokens.metrics.control_height_lg = 34;
    tokens.metrics.row_extent = 26;
    tokens.metrics.button_inset_sm = 8;
    tokens.metrics.button_inset = 10;
    tokens.metrics.button_inset_lg = 12;
    tokens.metrics.button_label_sm_step = 1.0;
    tokens.metrics.button_icon_gap = 5;
    tokens.metrics.icon_text_step = 1;
    tokens.scroll.wheel_multiplier = 1.0;
    tokens.scroll.deceleration_per_second = 0.14;
    tokens.scroll.stop_velocity = 4;
    tokens.scroll.overscroll = .rubber_band;
    tokens.typography.body_size = 12.5;
    tokens.typography.button_size = 12;
    tokens.typography.title_size = 15;
    tokens.typography.heading_size = 22;
    tokens.typography.display_size = 30;
    tokens.typography.label_size = @floatFromInt(model.terminal_font_size);
    tokens.density = .compact;
    return tokens;
}

fn desiredDrainMode(model: *const Model) DrainMode {
    if (model.broadcast_running or model.ai_provider_test_running or model.ai_turn_running or exa_worker != null or model.morph.needsFastTimer()) {
        return .fast;
    }
    var index: usize = 0;
    while (index < model.tabs_len) : (index += 1) {
        const s = &model.tabs[index].session;
        if (s.connection != null or s.pending_auth != .none or s.vnc_connected or s.vnc_connecting) {
            return .fast;
        }
    }
    if (model.toast_len > 0 or retired_connections_len > 0) return .slow;
    return .off;
}

fn syncDrainTimer(model: *Model, fx: *Effects) void {
    if (retired_connections_len > 0) reapRetiredConnections(false);
    const desired = desiredDrainMode(model);
    if (desired == model.drain_timer_mode) return;
    if (desired == .off) {
        fx.cancelTimer(drain_timer_key);
        model.drain_timer_mode = .off;
        return;
    }
    const interval_ms: u32 = switch (desired) {
        .fast => 16,
        .slow => 250,
        .off => unreachable,
    };
    fx.startTimer(.{
        .key = drain_timer_key,
        .interval_ms = interval_ms,
        .mode = .repeating,
        .on_fire = Effects.timerMsg(.drain),
    });
    model.drain_timer_mode = desired;
}

pub fn initFx(model: *Model, fx: *Effects) void {
    const app: *OarsApp = @fieldParentPtr("model", model);
    app_handle = app;
    model.system_dark = app.system_appearance.color_scheme == .dark;
    if (model.theme_pref == .system) model.dark = model.system_dark;
    model.morph.reduce_motion = app.system_appearance.reduce_motion;
    model.morph.high_contrast = app.system_appearance.high_contrast;
    syncDrainTimer(model, fx);
    if (ai_workspace != null) {
        requestStoredAiCredentials(model, fx);
    }
}

pub const AppUi = canvas.Ui(Msg);
pub const app_markup = @embedFile("app.native");
pub const app_markup_sources = [_]canvas.ui_markup.SourceFile{
    .{ .path = "components/morph_drip.native", .source = @embedFile("components/morph_drip.native") },
    .{ .path = "components/morph_menu.native", .source = @embedFile("components/morph_menu.native") },
};

pub const OarsApp = native_sdk.UiApp(Model, Msg);

pub fn mobileOptions() OarsApp.Options {
    return .{
        .name = "oars-native",
        .scene = shell_scene,
        .canvas_label = canvas_label,
        .update_fx = update,
        .init_fx = initFx,
        .tokens_fn = appTokens,
        .on_key = onKey,
        .on_chrome = onChrome,
        .on_appearance = onAppearance,
        .markup = .{ .source = app_markup, .sources = &app_markup_sources },
    };
}

var app_handle: ?*OarsApp = null;

pub fn initModel() Model {
    return .{};
}

pub fn initialModel() Model {
    return initModel();
}

pub fn prepare(init: std.process.Init) void {
    resolveDataPaths(init);
    app_io = init.io;
    history_io_ready = true;
    profile_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    profile_arena_ready = true;
    profile_store = .{ .allocator = profile_arena.allocator(), .path = servers_path };
    if (data_dir.len > 0) {
        if (history_journal) |*j| j.deinit();
        history_journal = logs_ops.HistoryJournal.init(std.heap.page_allocator, data_dir) catch null;
        initAutomationStoresForDir(init.io, data_dir) catch {};
        initSecurityStoresForDir(init.io, data_dir) catch {};
        initAiWorkspaceForDir(init.io, data_dir) catch {};
    }
}

pub fn loadInitialProfiles(model: *Model) void {
    reloadProfiles(model);
    rebuildHistoryAndAuditViews(model);
    reloadScripts(model);
    reloadDeployProfiles(model);
    reloadBackupJobs(model);
    ensureVaultDefaultPath(model);
    reloadAiWorkspaceState(model);
    reloadSavedFrames(model);
    rebuildMorphTelemetry(model);
}

pub fn setAppHandle(app: *OarsApp) void {
    app_handle = app;
}

pub fn attachTerminalTransport(app: *OarsApp) void {
    app.setTerminalTransport(.{
        .context = app,
        .write = TerminalTransport.write,
        .resize = TerminalTransport.resize,
    });
}

pub fn shutdown() void {
    if (app_handle) |app| {
        const model = &app.model;
        for (0..model.tabs_len) |index| {
            const session = &model.tabs[index].session;
            if (session.connection) |connection| {
                connection.stop.store(true, .release);
                unregisterTransport(session.terminal_key, connection);
                session.connection = null;
                if (connection.thread) |thread| thread.join();
                connection.destroy();
            }
            session.deinit();
            model.tabs[index] = .{};
        }
        deinitModelViews(model);
        model.tabs_len = 0;
        model.active_tab = max_tabs;
        model.trust_visible = false;
        model.trust_terminal_key = 0;
    }
    deinitHistoryJournal();
    deinitAutomationStores();
    deinitSecurityStores();
    deinitAiWorkspace();
    reapRetiredConnections(true);
    transport_connections = [_]?*Connection{null} ** max_terminal_keys;
    app_handle = null;
}

pub fn releaseArena() void {
    if (profile_arena_ready) {
        profile_arena.deinit();
        profile_arena_ready = false;
    }
}

pub fn attachMockConnectionForTest(model: *Model, tab_index: usize) !void {
    if (tab_index >= model.tabs_len) return error.InvalidTab;
    const session = &model.tabs[tab_index].session;
    const conn = try Connection.create(std.heap.page_allocator);
    session.connection = conn;
    session.state = .ready;
    registerTransport(session.terminal_key, conn);
    refreshShell(model);
}

pub fn takeMockConnectionInputForTest(model: *Model, tab_index: usize, out: []u8) []const u8 {
    if (tab_index >= model.tabs_len) return "";
    const conn = model.tabs[tab_index].session.connection orelse return "";
    const n = conn.takeInput(out);
    return out[0..n];
}

pub fn detachMockConnectionForTest(model: *Model, tab_index: usize) void {
    if (tab_index >= model.tabs_len) return;
    const session = &model.tabs[tab_index].session;
    if (session.connection) |conn| {
        unregisterTransport(session.terminal_key, conn);
        session.connection = null;
        conn.destroy();
    }
    session.state = .offline;
}

pub fn reapRetiredConnectionsForTest() void {
    reapRetiredConnections(true);
}

pub fn verifyLogsChannelQueueForTest() !void {
    const conn = try Connection.create(std.heap.page_allocator);
    defer conn.destroy();

    const key = try conn.sendLogs(.scan, "", "", 200, &.{"/srv/app/logs"}, 0, 0, 0);
    try std.testing.expectEqual(@as(u64, 1), key);
    try std.testing.expectError(error.Busy, conn.sendLogs(.read, "/var/log/syslog", "", 200, &.{}, 0, 0, 0));

    var req = conn.takeLogsRequest() orelse return error.MissingRequest;
    defer req.deinit(conn.allocator);
    try std.testing.expectEqual(key, req.key);
    try std.testing.expectEqual(logs_ops.OpKind.scan, req.kind);
    try std.testing.expectEqual(@as(usize, 1), req.extra_paths.len);
    try std.testing.expectEqualStrings("/srv/app/logs", req.extra_paths[0]);

    conn.setLogsResponse(.{ .key = key, .kind = .scan, .ok = true });
    var resp = conn.takeLogsResponse() orelse return error.MissingResponse;
    defer resp.deinit(conn.allocator);
    try std.testing.expect(resp.ok);
    try std.testing.expectEqual(key, resp.key);
}

pub fn verifyOpsCmdChannelQueueForTest() !void {
    const conn = try Connection.create(std.heap.page_allocator);
    defer conn.destroy();

    const key = try conn.sendOpsCmd(.script_run, "sc-42", "bash -c 'uptime'", 64 * 1024);
    try std.testing.expectEqual(@as(u64, 1), key);
    try std.testing.expectError(error.Busy, conn.sendOpsCmd(.deploy_step, "0", "echo hi", 4096));

    var req = conn.takeOpsCmdRequest() orelse return error.MissingRequest;
    defer req.deinit(conn.allocator);
    try std.testing.expectEqual(key, req.key);
    try std.testing.expectEqual(OpsCmdTag.script_run, req.tag);
    try std.testing.expectEqualStrings("sc-42", req.item_id);
    try std.testing.expectEqualStrings("bash -c 'uptime'", req.command);
    try std.testing.expectEqual(@as(usize, 64 * 1024), req.max_bytes);

    conn.setOpsCmdResponse(.{
        .key = key,
        .tag = .script_run,
        .item_id = try conn.allocator.dupe(u8, "sc-42"),
        .ok = true,
        .exit_code = 0,
        .output = try conn.allocator.dupe(u8, "up 12 days\n"),
    });
    var resp = conn.takeOpsCmdResponse() orelse return error.MissingResponse;
    defer resp.deinit(conn.allocator);
    try std.testing.expect(resp.ok);
    try std.testing.expectEqual(key, resp.key);
    try std.testing.expectEqual(OpsCmdTag.script_run, resp.tag);
    try std.testing.expectEqual(@as(i32, 0), resp.exit_code);
    try std.testing.expectEqualStrings("up 12 days\n", resp.output);
}

pub fn takeMockConnectionOpsCmdForTest(model: *Model, tab_index: usize) ?OpsCmdRequest {
    if (tab_index >= model.tabs_len) return null;
    const conn = model.tabs[tab_index].session.connection orelse return null;
    return conn.takeOpsCmdRequest();
}

pub fn completeMockConnectionOpsCmdForTest(
    model: *Model,
    tab_index: usize,
    key: u64,
    tag: OpsCmdTag,
    item_id: []const u8,
    ok: bool,
    exit_code: i32,
    output: []const u8,
    error_text: []const u8,
) !void {
    if (tab_index >= model.tabs_len) return error.InvalidTab;
    const conn = model.tabs[tab_index].session.connection orelse return error.NotConnected;
    conn.setOpsCmdResponse(.{
        .key = key,
        .tag = tag,
        .item_id = if (item_id.len > 0) try conn.allocator.dupe(u8, item_id) else &.{},
        .ok = ok,
        .exit_code = exit_code,
        .output = if (output.len > 0) try conn.allocator.dupe(u8, output) else &.{},
        .error_text = if (error_text.len > 0) try conn.allocator.dupe(u8, error_text) else &.{},
    });
}
