const std = @import("std");
const native_sdk = @import("native_sdk");
const core = @import("oars_core");
const monitor = core.monitor;
const core_smoke = @import("core_smoke.zig");
const known_hosts = @import("known_hosts.zig");
const openssh = core.openssh;
const servers = core.servers;
const ssh = core.ssh;

pub const panic = std.debug.FullPanic(native_sdk.debug.capturePanic);

const canvas = native_sdk.canvas;
pub const geometry = native_sdk.geometry;

pub const canvas_label = "main-canvas";
pub const window_width: f32 = 1280;
pub const window_height: f32 = 820;
const drain_timer_key: u64 = 1;

var data_dir_storage: [1024]u8 = undefined;
var data_dir: []const u8 = "";
var known_hosts_path_buf: [2048]u8 = undefined;
var known_hosts_path: []const u8 = "";
var servers_path_buf: [2048]u8 = undefined;
var servers_path: []const u8 = "";
var app_io: std.Io = undefined;
var profile_arena: std.heap.ArenaAllocator = undefined;
var profile_arena_ready = false;
var profile_store: servers.Store = undefined;

pub const app_permissions = [_][]const u8{ native_sdk.security.permission_command, native_sdk.security.permission_view, native_sdk.security.permission_credentials };
const shell_views = [_]native_sdk.ShellView{
    .{ .label = canvas_label, .kind = .gpu_surface, .fill = true, .role = "Oars workspace", .accessibility_label = "Oars workspace", .gpu_backend = .metal, .gpu_pixel_format = .bgra8_unorm, .gpu_present_mode = .timer, .gpu_alpha_mode = .@"opaque", .gpu_color_space = .srgb, .gpu_vsync = true },
};
const shell_windows = [_]native_sdk.ShellWindow{.{
    .label = "main",
    .title = "Oars",
    .width = window_width,
    .height = window_height,
    .min_width = 960,
    .min_height = 600,
    .views = &shell_views,
}};
pub const shell_scene: native_sdk.ShellConfig = .{ .windows = &shell_windows };

pub const Route = enum { terminal, files, monitor, logs, scripts, deploy, keys, backups, ai, vnc, history, agent, settings };

pub const Section = enum { overview, servers, activity, automation, security, backups, ai_context };
pub const SettingsSection = enum { appearance, terminal, updates, data, credentials };

pub const max_tabs: usize = 16;
pub const max_terminal_keys: usize = max_tabs;
const max_retired_connections: usize = 64;

pub const LinkState = enum { offline, connecting, ready, attention, failed };

const PendingAuth = enum { none, password, passphrase };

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
    monitor_pending: bool = false,
    monitor_key: u64 = 0,
    monitor_ticks: u32 = 0,
    monitor_loaded: bool = false,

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
};

pub const Msg = union(enum) {
    select_server: []const u8,
    ping_core,
    feed_demo,
    connect_ssh,
    disconnect_ssh,
    open_add_profile,
    open_edit_profile,
    close_editor,
    editor_name_edit: canvas.TextInputEvent,
    editor_host_edit: canvas.TextInputEvent,
    editor_user_edit: canvas.TextInputEvent,
    editor_port_edit: canvas.TextInputEvent,
    editor_key_edit: canvas.TextInputEvent,
    editor_group_edit: canvas.TextInputEvent,
    editor_tags_edit: canvas.TextInputEvent,
    editor_auth_password,
    editor_auth_key,
    editor_auth_agent,
    editor_toggle_passphrase,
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
    theme_light,
    theme_dark,
    toggle_theme,
    shell_notice,
    toggle_sidebar,
    fleet_filter_edit: canvas.TextInputEvent,
    toggle_group: u8,
    show_section: []const u8,
    toggle_pane_menu,
    open_palette,
    close_palette,
    palette_edit: canvas.TextInputEvent,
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
    open_server: []const u8,
    edit_server: []const u8,
    activate_tab: usize,
    close_tab: usize,
    choose_view: []const u8,
    toggle_views_menu,
    refresh_profiles,
    drain: native_sdk.EffectTimer,

    pub const view_unbound = .{ "drain", "credential_result", "choose_view", "show_section", "open_edit_profile", "ping_core", "feed_demo", "select_server" };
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
    dark: bool = true,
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
    editor_group_buffer: canvas.TextBuffer(96) = .{},
    editor_tags_buffer: canvas.TextBuffer(192) = .{},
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

    pub const view_unbound = .{ "route", "ping_len", "ping_buffer", "connection_note", "connection_note_len", "trust_visible", "trust_terminal_key", "trust_changed", "trust_port", "trust_fingerprint_buf", "trust_fingerprint_len", "trust_old_buf", "trust_old_len", "trust_algorithm_buf", "trust_algorithm_len", "trust_host_buf", "trust_host_len", "password_buffer", "editor_auth", "editor_original_buf", "editor_original_len", "editor_name_buffer", "editor_host_buffer", "editor_user_buffer", "editor_port_buffer", "editor_key_buffer", "editor_group_buffer", "editor_tags_buffer", "editor_error_buf", "editor_error_len", "section", "tabs", "tab_rows", "tabs_len", "active_tab", "terminal_key_used", "next_credential_key", "fleet_rows", "fleet_rows_len", "fleet_filter", "group_collapsed", "settings_open", "settings_section", "sidebar_collapsed", "views_menu_open", "pane_menu_open", "palette_open", "palette_query", "toast_buf", "toast_len", "toast_ticks", "dark", "is_settings", "is_agent", "is_scripts", "is_deploy", "is_keys", "is_backups", "is_ai", "is_vnc", "is_history", "core_note" };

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
        return if (model.sidebar_collapsed) 72 else 248;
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

    pub fn is_light(model: *const Model) bool {
        return !model.dark;
    }

    pub fn is_dark(model: *const Model) bool {
        return model.dark;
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
    rebuildTabs(model);
    rebuildFleetRows(model);
}

fn setSection(model: *Model, section: Section) void {
    model.section = section;
    model.active_tab = max_tabs;
    model.views_menu_open = false;
    model.palette_open = false;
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
    model.views_menu_open = false;
    model.pane_menu_open = false;
    model.palette_open = false;
    if (findTabIndex(model, id)) |index| {
        model.tabs[index].view = view;
        model.active_tab = index;
        model.selected = id;
        refreshShell(model);
        return;
    }
    if (model.tabs_len == model.tabs.len) {
        model.status_line = "All 16 panes are open";
        return;
    }
    const key = allocateTerminalKey(model) orelse {
        model.status_line = "No terminal session available";
        return;
    };
    model.tabs[model.tabs_len] = .{
        .server_id = server.id,
        .view = view,
        .session = .{ .terminal_key = key },
    };
    model.active_tab = model.tabs_len;
    model.tabs_len += 1;
    model.selected = id;
    refreshShell(model);
}

fn activateTab(model: *Model, index: usize) void {
    if (index >= model.tabs_len) return;
    model.active_tab = index;
    model.selected = model.tabs[index].server_id;
    model.route = model.tabs[index].view;
    model.views_menu_open = false;
    model.pane_menu_open = false;
    model.palette_open = false;
    refreshShell(model);
}

fn closeTab(model: *Model, index: usize) void {
    if (index >= model.tabs_len) return;
    const closing_active = index == model.active_tab;
    const session = &model.tabs[index].session;
    const key = session.terminal_key;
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
    refreshShell(model);
}

fn setView(model: *Model, view: Route) void {
    if (!model.has_active_tab()) return;
    const index = model.active_tab;
    model.tabs[index].view = view;
    model.route = view;
    model.views_menu_open = false;
    model.pane_menu_open = false;
    model.palette_open = false;
    if (view == .monitor and model.tabs[index].session.state == .ready) requestMonitor(model);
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
}

const Auth = union(enum) {
    password: []u8,
    key: struct {
        path: []u8,
        passphrase: []u8,
    },
};

const AuthKind = enum { password, key };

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

    fn create(allocator: std.mem.Allocator) !*Connection {
        const self = try allocator.create(Connection);
        self.* = .{ .allocator = allocator };
        return self;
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

    fn run(self: *Connection, host: []const u8, port: u16, user: []const u8, auth: Auth, profile_fingerprint: ?[]const u8) void {
        defer self.finished.store(true, .release);
        defer switch (auth) {
            .password => |secret| self.allocator.free(secret),
            .key => |key| {
                self.allocator.free(key.path);
                self.allocator.free(key.passphrase);
            },
        };

        var threaded = std.Io.Threaded.init(self.allocator, .{});
        defer threaded.deinit();
        const io = threaded.io();

        var session = ssh.Session.init(self.allocator) catch {
            self.setError("ssh init failed");
            return;
        };
        defer session.disconnect(io);
        session.setStop(Connection.stopRequested, self);

        session.connect(io, host, port) catch |err| {
            self.setError(@errorName(err));
            return;
        };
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

        var read_buffer: [4096]u8 = undefined;
        while (!self.stop.load(.acquire)) {
            var worked = false;

            self.processExec(io, &session);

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
        if (force or connection.finished.load(.acquire)) {
            if (connection.thread) |thread| thread.join();
            std.heap.page_allocator.destroy(connection);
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
    if (retired_connections_len == retired_connections.len) {
        const oldest = retired_connections[0].?;
        if (oldest.thread) |thread| thread.join();
        std.heap.page_allocator.destroy(oldest);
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
        .password => |secret| std.heap.page_allocator.free(secret),
        .key => |key| {
            std.heap.page_allocator.free(key.path);
            std.heap.page_allocator.free(key.passphrase);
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
    };

    const connection = Connection.create(allocator) catch {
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
    session.setState(.connecting, "Connecting...");
    if (isActiveSession(model, session)) model.status_line = "Connecting...";
    refreshShell(model);

    const profile_fingerprint = if (profile.host_fingerprint) |value| if (value.len > 0) value else null else null;
    connection.thread = std.Thread.spawn(.{}, Connection.run, .{ connection, profile.host, profile.port, profile.user, auth, profile_fingerprint }) catch {
        unregisterTransport(session.terminal_key, connection);
        session.connection = null;
        freeAuth(auth);
        std.heap.page_allocator.destroy(connection);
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
        .agent => model.status_line = "SSH agent auth is not wired yet",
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
    noticeSession(model, session, "Monitor updated");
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
    model.editor_group_buffer.clear();
    model.editor_tags_buffer.clear();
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
    model.editor_open = true;
    model.status_line = "Edit profile";
}

fn saveProfile(model: *Model) void {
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
        .via_server_id = if (existing) |value| value.via_server_id else null,
        .created_at = if (existing) |value| value.created_at else now_s,
        .updated_at = now_s,
    };

    profile_store.upsert(app_io, server) catch {
        setEditorError(model, "Cannot save the profile");
        return;
    };

    reloadProfiles(model);
    if (findServer(model, id).id.len == 0) {
        model.selected = if (model.servers.len > 0) model.servers[0].id else "";
    } else {
        model.selected = id;
    }
    resetEditor(model);
    model.status_line = "Profile saved";
    showToast(model, "Profile saved");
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
    reloadProfiles(model);
    resetEditor(model);
    model.status_line = "Profile deleted";
    showToast(model, "Profile deleted");
}

fn handleCredentialResult(model: *Model, result: native_sdk.EffectCredentialsResult) void {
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
    }

    if (model.tabs[tab_index].view == .monitor and session.state == .ready and !session.monitor_pending) {
        session.monitor_ticks +%= 1;
        if (session.monitor_ticks % 125 == 0) requestMonitorForSession(model, session);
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
        session.clearPendingCredential();
        if (app_handle) |app| app.feedTerminalExit(session.terminal_key);
        if (model.trust_visible and model.trust_terminal_key == session.terminal_key) {
            model.trust_visible = false;
            model.trust_terminal_key = 0;
        }
        session.setState(if (error_message.len > 0) .failed else .offline, note);
        if (isActiveSession(model, session)) model.status_line = note;
        if (connection.thread) |thread| thread.join();
        std.heap.page_allocator.destroy(connection);
        refresh_needed.* = true;
    }
}

pub fn update(model: *Model, msg: Msg, fx: *Effects) void {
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
        .save_password => savePassword(model, fx),
        .forget_password => forgetPassword(model, fx),
        .password_edit => |edit| model.password_buffer.apply(edit),
        .credential_result => |result| handleCredentialResult(model, result),
        .disconnect_ssh => {
            if (model.activeSessionMut()) |session| {
                retireSessionConnection(model, session, "Disconnected");
                model.status_line = "Disconnected";
                refreshShell(model);
            } else {
                model.status_line = "No server tab";
            }
        },
        .open_add_profile => openAddProfile(model),
        .open_edit_profile => openEditProfile(model),
        .close_editor => resetEditor(model),
        .editor_name_edit => |edit| model.editor_name_buffer.apply(edit),
        .editor_host_edit => |edit| model.editor_host_buffer.apply(edit),
        .editor_user_edit => |edit| model.editor_user_buffer.apply(edit),
        .editor_port_edit => |edit| model.editor_port_buffer.apply(edit),
        .editor_key_edit => |edit| model.editor_key_buffer.apply(edit),
        .editor_group_edit => |edit| model.editor_group_buffer.apply(edit),
        .editor_tags_edit => |edit| model.editor_tags_buffer.apply(edit),
        .editor_auth_password => {
            model.editor_auth = .password;
            model.editor_key_has_passphrase = false;
        },
        .editor_auth_key => model.editor_auth = .key,
        .editor_auth_agent => {
            model.editor_auth = .agent;
            model.editor_key_has_passphrase = false;
        },
        .editor_toggle_passphrase => model.editor_key_has_passphrase = !model.editor_key_has_passphrase,
        .save_profile => saveProfile(model),
        .delete_profile => deleteProfile(model, false),
        .confirm_delete_profile => deleteProfile(model, true),
        .trust_accept => {
            const key = model.trust_terminal_key;
            model.trust_visible = false;
            model.trust_terminal_key = 0;
            if (findSessionByKey(model, key)) |session| {
                if (session.connection) |connection| {
                    connection.decideTrust(true);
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
                    if (isActiveSession(model, session)) model.status_line = "Host key rejected";
                }
            }
        },
        .drain => |timer| {
            if (timer.outcome != .fired) return;
            if (model.toast_len > 0) {
                model.toast_ticks +%= 1;
                if (model.toast_ticks > 150) model.toast_len = 0;
            }
            var refresh_needed = false;
            var index: usize = 0;
            while (index < model.tabs_len) : (index += 1) {
                drainSession(model, index, &refresh_needed);
            }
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
        .settings_data => model.settings_section = .data,
        .settings_credentials => model.settings_section = .credentials,
        .close_settings => model.settings_open = false,
        .toggle_theme => model.dark = !model.dark,
        .theme_light => model.dark = false,
        .theme_dark => model.dark = true,
        .shell_notice => showToast(model, "Multi-pane layout arrives with multi-session support"),
        .toggle_sidebar => model.sidebar_collapsed = !model.sidebar_collapsed,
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
        .toggle_views_menu => model.views_menu_open = !model.views_menu_open,
        .toggle_pane_menu => model.pane_menu_open = !model.pane_menu_open,
        .open_palette => {
            model.palette_open = true;
            model.palette_query.clear();
            model.views_menu_open = false;
            model.pane_menu_open = false;
        },
        .close_palette => model.palette_open = false,
        .palette_edit => |edit| model.palette_query.apply(edit),
        .refresh_profiles => {
            reloadProfiles(model);
            model.status_line = "Fleet refreshed";
            showToast(model, "Fleet refreshed");
        },
    }
}

pub fn onKey(keyboard: canvas.WidgetKeyboardEvent) ?Msg {
    if (keyboard.phase != .key_down) return null;
    if (keyboard.modifiers.hasCommandModifier() and std.ascii.eqlIgnoreCase(keyboard.key, "k")) return .open_palette;
    if (keyboard.modifiers.hasCommandModifier() and std.mem.eql(u8, keyboard.key, ",")) return .open_settings;
    if (std.mem.eql(u8, keyboard.key, "escape")) {
        if (app_handle) |app| {
            if (app.model.palette_open) return .close_palette;
            if (app.model.settings_open) return .close_settings;
            if (app.model.editor_open) return .close_editor;
            if (app.model.trust_visible) return .trust_reject;
            if (app.model.views_menu_open) return .toggle_views_menu;
            if (app.model.pane_menu_open) return .toggle_pane_menu;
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
};

const dark_palette = Palette{
    .background = canvas.Color.rgb8(0x17, 0x13, 0x0e),
    .surface = canvas.Color.rgb8(0x21, 0x1c, 0x16),
    .surface_subtle = canvas.Color.rgb8(0x0f, 0x0b, 0x07),
    .surface_pressed = canvas.Color.rgb8(0x2f, 0x29, 0x23),
    .text = canvas.Color.rgb8(0xe8, 0xe1, 0xcf),
    .text_muted = canvas.Color.rgb8(0xa0, 0x97, 0x89),
    .border = canvas.Color.rgb8(0x4e, 0x46, 0x3d),
    .accent = canvas.Color.rgb8(0xca, 0x9b, 0x54),
    .accent_text = canvas.Color.rgb8(0x17, 0x13, 0x0e),
    .destructive = canvas.Color.rgb8(0xda, 0x6e, 0x5a),
    .success = canvas.Color.rgb8(0x3f, 0xc1, 0x68),
    .warning = canvas.Color.rgb8(0xea, 0xab, 0x05),
    .info = canvas.Color.rgb8(0x00, 0xca, 0xab),
};

const light_palette = Palette{
    .background = canvas.Color.rgb8(0xf8, 0xf6, 0xf4),
    .surface = canvas.Color.rgb8(0xff, 0xff, 0xff),
    .surface_subtle = canvas.Color.rgb8(0xf1, 0xee, 0xea),
    .surface_pressed = canvas.Color.rgb8(0xee, 0xeb, 0xe7),
    .text = canvas.Color.rgb8(0x1e, 0x1a, 0x15),
    .text_muted = canvas.Color.rgb8(0x68, 0x62, 0x5c),
    .border = canvas.Color.rgb8(0xda, 0xd7, 0xd3),
    .accent = canvas.Color.rgb8(0x9c, 0x70, 0x3a),
    .accent_text = canvas.Color.rgb8(0xfd, 0xfb, 0xf9),
    .destructive = canvas.Color.rgb8(0xcf, 0x42, 0x38),
    .success = canvas.Color.rgb8(0x2a, 0x90, 0x4b),
    .warning = canvas.Color.rgb8(0xc3, 0x8e, 0x01),
    .info = canvas.Color.rgb8(0x00, 0x94, 0x7a),
};

pub fn appTokens(model: *const Model) canvas.DesignTokens {
    var tokens = canvas.DesignTokens.theme(.{ .color_scheme = if (model.dark) .dark else .light });
    const palette = if (model.dark) dark_palette else light_palette;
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
    tokens.radius = .{ .sm = 5, .md = 7, .lg = 9, .xl = 12, .none = 0 };
    tokens.typography.heading_size = 36;
    tokens.typography.display_size = 42;
    tokens.density = .regular;
    return tokens;
}

pub fn initFx(model: *Model, fx: *Effects) void {
    app_handle = @fieldParentPtr("model", model);
    fx.startTimer(.{
        .key = drain_timer_key,
        .interval_ms = 16,
        .mode = .repeating,
        .on_fire = Effects.timerMsg(.drain),
    });
}

pub const AppUi = canvas.Ui(Msg);
pub const app_markup = @embedFile("app.native");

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
        .markup = .{ .source = app_markup },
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
    profile_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    profile_arena_ready = true;
    profile_store = .{ .allocator = profile_arena.allocator(), .path = servers_path };
}

pub fn loadInitialProfiles(model: *Model) void {
    reloadProfiles(model);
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
                std.heap.page_allocator.destroy(connection);
            }
            session.deinit();
            model.tabs[index] = .{};
        }
        model.tabs_len = 0;
        model.active_tab = max_tabs;
        model.trust_visible = false;
        model.trust_terminal_key = 0;
    }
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
