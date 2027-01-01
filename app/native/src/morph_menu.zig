const std = @import("std");

/// MorphGlass-inspired material presets for floating glass menus and drips.
/// Maps cleanly onto Native SDK control tokens and localized blur/refraction
/// when running on macOS Metal, while maintaining crisp fallback on CPU hosts.
pub const GlassLook = enum {
    liquid_glass,
    frosted,
    smoke,
    solid,

    pub fn label(self: GlassLook) []const u8 {
        return switch (self) {
            .liquid_glass => "Liquid glass",
            .frosted => "Frosted",
            .smoke => "Smoke",
            .solid => "Solid",
        };
    }

    pub fn description(self: GlassLook) []const u8 {
        return switch (self) {
            .liquid_glass => "Clear glass with edge refraction and specular rim.",
            .frosted => "Softer frosted tint, calm over dense terminal output.",
            .smoke => "Dark obsidian glass for crisp legibility over bright panes.",
            .solid => "Opaque elevated surface with zero translucency.",
        };
    }

    pub fn blurRadius(self: GlassLook) f32 {
        return switch (self) {
            .liquid_glass => 14.0,
            .frosted => 28.0,
            .smoke => 20.0,
            .solid => 0.0,
        };
    }
};

/// Where the Oars Drip tray is docked (mirrors MorphGlass drag-to-side).
pub const DripDockEdge = enum {
    top,
    left,
    right,

    pub fn label(self: DripDockEdge) []const u8 {
        return switch (self) {
            .top => "Top bar",
            .left => "Left edge",
            .right => "Right edge",
        };
    }

    pub fn whisperText(self: DripDockEdge) []const u8 {
        return switch (self) {
            .top => "Docked back to the top bar",
            .left => "Touch the left edge for it",
            .right => "Touch the right edge for it",
        };
    }
};

/// Active MorphGlass menu surface across the workspace.
pub const Surface = enum {
    closed,
    top_drip,
    status_drip,
    edge_drawer,
    layout_frames,
    pane_actions,
    pane_views,
    palette,
};

/// In-place morphed sub-view inside the active menu surface (zero modal jumps).
pub const SubView = enum {
    root,
    drip_servers,
    drip_frames,
    drip_layouts,
    pane_dock,
    save_frame,
};

/// Hover-intent trigger kinds for bar drips and edge-docked drawer.
pub const HoverTrigger = enum {
    none,
    top_drip,
    status_drip,
    edge_drawer,
};

pub const HoverAction = enum {
    none,
    open_top_drip,
    open_status_drip,
    open_edge_drawer,
    close_surface,
};

/// Damped harmonic oscillator matching MorphGlass's crisp spring settle (~220ms).
/// Auto-settles cleanly so Oars Native returns to DrainMode.off (0% idle CPU).
pub const Spring1D = struct {
    pos: f32 = 0,
    vel: f32 = 0,
    target: f32 = 0,
    stiffness: f32 = 320.0,
    damping: f32 = 26.0,
    settled: bool = true,

    pub fn init(value: f32) Spring1D {
        return .{ .pos = value, .vel = 0, .target = value, .settled = true };
    }

    pub fn snap(self: *Spring1D, value: f32) void {
        self.pos = value;
        self.vel = 0;
        self.target = value;
        self.settled = true;
    }

    pub fn setTarget(self: *Spring1D, next_target: f32, reduce_motion: bool) void {
        self.target = next_target;
        if (reduce_motion or @abs(self.pos - next_target) < 0.25) {
            self.pos = next_target;
            self.vel = 0;
            self.settled = true;
            return;
        }
        self.settled = false;
    }

    pub fn step(self: *Spring1D, dt_sec: f32) bool {
        if (self.settled) return false;
        const dt = std.math.clamp(dt_sec, 0.001, 0.032);
        const displacement = self.pos - self.target;
        const accel = -self.stiffness * displacement - self.damping * self.vel;
        self.vel += accel * dt;
        self.pos += self.vel * dt;
        if (@abs(self.pos - self.target) < 0.25 and @abs(self.vel) < 1.0) {
            self.pos = self.target;
            self.vel = 0;
            self.settled = true;
        }
        return true;
    }
};

/// Hover-intent state with dwell, leave-grace, and sibling warm-handoff window.
pub const HoverIntent = struct {
    pub const dwell_ms: u32 = 180;
    pub const leave_grace_ms: u32 = 150;
    pub const warm_window_ms: u32 = 400;

    pending_trigger: HoverTrigger = .none,
    pending_ms: u32 = 0,
    leave_pending: bool = false,
    leave_ms: u32 = 0,
    warm_remaining_ms: u32 = 0,
    pointer_inside_surface: bool = false,
    pointer_inside_trigger: HoverTrigger = .none,

    pub fn isPending(self: *const HoverIntent) bool {
        return self.pending_trigger != .none or self.leave_pending or self.warm_remaining_ms > 0;
    }

    pub fn onTriggerEnter(self: *HoverIntent, trigger: HoverTrigger, hover_enabled: bool, surface_open: bool) HoverAction {
        self.pointer_inside_trigger = trigger;
        self.leave_pending = false;
        self.leave_ms = 0;
        if (!hover_enabled and trigger != .edge_drawer) return .none;
        // Inside the warm window (or sliding between open top-bar pills), switch immediately.
        if (surface_open or self.warm_remaining_ms > 0 or trigger == .edge_drawer) {
            self.pending_trigger = .none;
            self.pending_ms = 0;
            return actionForTrigger(trigger);
        }
        self.pending_trigger = trigger;
        self.pending_ms = 0;
        return .none;
    }

    pub fn onTriggerLeave(self: *HoverIntent, trigger: HoverTrigger, is_hover_surface: bool) void {
        if (self.pointer_inside_trigger == trigger) {
            self.pointer_inside_trigger = .none;
        }
        if (self.pending_trigger == trigger) {
            self.pending_trigger = .none;
            self.pending_ms = 0;
        }
        if (is_hover_surface and !self.pointer_inside_surface) {
            self.leave_pending = true;
            self.leave_ms = 0;
        }
    }

    pub fn onSurfaceEnter(self: *HoverIntent) void {
        self.pointer_inside_surface = true;
        self.leave_pending = false;
        self.leave_ms = 0;
    }

    pub fn onSurfaceLeave(self: *HoverIntent, is_hover_surface: bool) void {
        self.pointer_inside_surface = false;
        if (is_hover_surface and self.pointer_inside_trigger == .none) {
            self.leave_pending = true;
            self.leave_ms = 0;
        }
    }

    pub fn reset(self: *HoverIntent, arm_warm_window: bool) void {
        self.pending_trigger = .none;
        self.pending_ms = 0;
        self.leave_pending = false;
        self.leave_ms = 0;
        self.pointer_inside_surface = false;
        self.pointer_inside_trigger = .none;
        if (arm_warm_window) self.warm_remaining_ms = warm_window_ms;
    }

    pub fn tick(self: *HoverIntent, dt_ms: u32) HoverAction {
        if (self.warm_remaining_ms > 0) {
            self.warm_remaining_ms = if (self.warm_remaining_ms > dt_ms) self.warm_remaining_ms - dt_ms else 0;
        }
        if (self.pending_trigger != .none) {
            self.pending_ms +|= dt_ms;
            if (self.pending_ms >= dwell_ms) {
                const trigger = self.pending_trigger;
                self.pending_trigger = .none;
                self.pending_ms = 0;
                return actionForTrigger(trigger);
            }
        }
        if (self.leave_pending) {
            self.leave_ms +|= dt_ms;
            if (self.leave_ms >= leave_grace_ms) {
                self.leave_pending = false;
                self.leave_ms = 0;
                self.warm_remaining_ms = warm_window_ms;
                return .close_surface;
            }
        }
        return .none;
    }

    fn actionForTrigger(trigger: HoverTrigger) HoverAction {
        return switch (trigger) {
            .none => .none,
            .top_drip => .open_top_drip,
            .status_drip => .open_status_drip,
            .edge_drawer => .open_edge_drawer,
        };
    }
};

/// Resolve which window edge a dragged drip handle snaps to (mirrors drag.mp4).
pub fn resolveDropEdge(x: f32, y: f32, view_width: f32, view_height: f32, current: DripDockEdge) DripDockEdge {
    _ = view_height;
    const edge_zone: f32 = 96.0;
    const top_zone: f32 = 84.0;
    if (view_width > edge_zone * 2.5) {
        if (x <= edge_zone) return .left;
        if (x >= view_width - edge_zone) return .right;
    }
    if (y <= top_zone) return .top;
    return current;
}

/// Case-insensitive fuzzy scorer for MorphGlass zero-chrome type-to-find.
/// Returns null on no match, or a positive rank (higher = stronger match).
pub fn fuzzyMatchScore(query: []const u8, label: []const u8, keywords: []const u8) ?i32 {
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed.len == 0) return 0;

    const primary = scoreHaystack(trimmed, label);
    const secondary = if (keywords.len > 0) scoreHaystack(trimmed, keywords) else null;

    if (primary) |p| {
        if (secondary) |s| return @max(p + 20, s);
        return p + 20;
    }
    return secondary;
}

fn scoreHaystack(query: []const u8, haystack: []const u8) ?i32 {
    if (haystack.len == 0 or query.len > haystack.len) return null;

    // Exact prefix check.
    var is_prefix = true;
    for (query, 0..) |qc, i| {
        if (std.ascii.toLower(qc) != std.ascii.toLower(haystack[i])) {
            is_prefix = false;
            break;
        }
    }
    if (is_prefix) return 120 - @as(i32, @intCast(@min(haystack.len, 60)));

    // Contiguous substring check.
    var start: usize = 0;
    while (start + query.len <= haystack.len) : (start += 1) {
        var all_match = true;
        for (query, 0..) |qc, offset| {
            if (std.ascii.toLower(qc) != std.ascii.toLower(haystack[start + offset])) {
                all_match = false;
                break;
            }
        }
        if (all_match) {
            const word_boundary: i32 = if (start == 0 or haystack[start - 1] == ' ' or haystack[start - 1] == '-' or haystack[start - 1] == '_') 18 else 0;
            return 75 + word_boundary - @as(i32, @intCast(@min(start, 40)));
        }
    }

    // Ordered fuzzy subsequence with consecutive-character bonus.
    var qi: usize = 0;
    var score: i32 = 15;
    var prev_match: ?usize = null;
    for (haystack, 0..) |hc, hi| {
        if (qi >= query.len) break;
        if (std.ascii.toLower(hc) == std.ascii.toLower(query[qi])) {
            if (prev_match) |pm| {
                if (hi == pm + 1) score += 8;
            }
            if (hi == 0 or haystack[hi - 1] == ' ' or haystack[hi - 1] == '-') score += 6;
            prev_match = hi;
            qi += 1;
        }
    }
    if (qi == query.len) return score;
    return null;
}

/// Core MorphGlass menu state owned by `Model`.
pub const State = struct {
    surface: Surface = .closed,
    subview: SubView = .root,
    dock_edge: DripDockEdge = .top,
    glass_look: GlassLook = .liquid_glass,
    hover_drip_enabled: bool = true,
    opened_by_hover: bool = false,
    reduce_motion: bool = false,
    high_contrast: bool = false,

    // Target entity context (pane id or selected peer inside Dock sub-view).
    target_pane_id: u64 = 0,
    dock_peer_index: usize = 0,

    // Zero-chrome type-to-find query & roving keyboard selection.
    query_buf: [64]u8 = [_]u8{0} ** 64,
    query_len: usize = 0,
    highlighted_index: usize = 0,

    // Drag-to-edge live state (mirrors drag.mp4).
    dragging_handle: bool = false,
    drag_x: f32 = 0,
    drag_y: f32 = 0,
    drag_preview_edge: DripDockEdge = .top,
    whisper_buf: [64]u8 = [_]u8{0} ** 64,
    whisper_len: usize = 0,
    whisper_ticks_ms: u32 = 0,

    // Double-tap Option/Alt contextual trigger detector (320ms window).
    alt_tap_window_ms: u32 = 0,

    // Spring-driven geometry for smooth in-place morph transitions across menus and shell chrome.
    width_spring: Spring1D = Spring1D.init(360),
    height_spring: Spring1D = Spring1D.init(180),
    sidebar_spring: Spring1D = Spring1D.init(216.0),
    palette_height_spring: Spring1D = Spring1D.init(340.0),

    hover: HoverIntent = .{},

    pub fn query(self: *const State) []const u8 {
        return self.query_buf[0..self.query_len];
    }

    pub fn whisper(self: *const State) []const u8 {
        return self.whisper_buf[0..self.whisper_len];
    }

    pub fn effectiveLook(self: *const State) GlassLook {
        if (self.high_contrast) return .solid;
        return self.glass_look;
    }

    pub fn clearQuery(self: *State) void {
        self.query_len = 0;
        self.highlighted_index = 0;
    }

    pub fn appendQueryChar(self: *State, ch: u8) bool {
        if (self.query_len >= self.query_buf.len) return false;
        self.query_buf[self.query_len] = ch;
        self.query_len += 1;
        self.highlighted_index = 0;
        return true;
    }

    pub fn popQueryChar(self: *State) bool {
        if (self.query_len == 0) return false;
        self.query_len -= 1;
        self.highlighted_index = 0;
        return true;
    }

    pub fn setQueryText(self: *State, text: []const u8) void {
        const count = @min(text.len, self.query_buf.len);
        @memcpy(self.query_buf[0..count], text[0..count]);
        self.query_len = count;
        self.highlighted_index = 0;
    }

    pub fn setWhisper(self: *State, text: []const u8) void {
        const count = @min(text.len, self.whisper_buf.len);
        @memcpy(self.whisper_buf[0..count], text[0..count]);
        self.whisper_len = count;
        self.whisper_ticks_ms = 2400;
    }

    pub fn open(self: *State, next_surface: Surface, subview: SubView, pane_id: u64, by_hover: bool, target_w: f32, target_h: f32) void {
        const was_closed = self.surface == .closed;
        self.surface = next_surface;
        self.subview = subview;
        self.target_pane_id = pane_id;
        self.opened_by_hover = by_hover;
        self.dock_peer_index = 0;
        self.clearQuery();
        if (was_closed) {
            // Start slightly tucked so the spring extends outward like MorphGlass drips.
            if (self.reduce_motion) {
                self.width_spring.snap(target_w);
                self.height_spring.snap(target_h);
            } else {
                self.width_spring.snap(@max(160.0, target_w * 0.92));
                self.height_spring.snap(@max(44.0, target_h * 0.72));
                self.width_spring.setTarget(target_w, false);
                self.height_spring.setTarget(target_h, false);
            }
        } else {
            self.morphSize(target_w, target_h);
        }
    }

    pub fn morphSize(self: *State, target_w: f32, target_h: f32) void {
        self.width_spring.setTarget(target_w, self.reduce_motion);
        self.height_spring.setTarget(target_h, self.reduce_motion);
    }

    pub fn setSidebarExpanded(self: *State, expanded: bool) void {
        self.sidebar_spring.setTarget(if (expanded) 216.0 else 60.0, self.reduce_motion);
    }

    pub fn setPaletteTargetHeight(self: *State, target_h: f32, snap_immediately: bool) void {
        if (snap_immediately or self.reduce_motion) {
            self.palette_height_spring.snap(target_h);
        } else {
            self.palette_height_spring.setTarget(target_h, false);
        }
    }

    pub fn snapAllSprings(self: *State) void {
        self.width_spring.snap(self.width_spring.target);
        self.height_spring.snap(self.height_spring.target);
        self.sidebar_spring.snap(self.sidebar_spring.target);
        self.palette_height_spring.snap(self.palette_height_spring.target);
    }

    pub fn close(self: *State, arm_warm_window: bool) void {
        self.surface = .closed;
        self.subview = .root;
        self.target_pane_id = 0;
        self.opened_by_hover = false;
        self.dragging_handle = false;
        self.clearQuery();
        self.hover.reset(arm_warm_window);
        self.width_spring.settled = true;
        self.height_spring.settled = true;
    }

    pub fn setSubView(self: *State, next: SubView, target_w: f32, target_h: f32) void {
        self.subview = next;
        self.highlighted_index = 0;
        self.morphSize(target_w, target_h);
    }

    pub fn noteAltTap(self: *State) bool {
        if (self.alt_tap_window_ms > 0) {
            self.alt_tap_window_ms = 0;
            return true;
        }
        self.alt_tap_window_ms = 320;
        return false;
    }

    pub fn isAnimating(self: *const State) bool {
        return !self.width_spring.settled or
            !self.height_spring.settled or
            !self.sidebar_spring.settled or
            !self.palette_height_spring.settled;
    }

    pub fn needsFastTimer(self: *const State) bool {
        return self.isAnimating() or
            self.hover.isPending() or
            self.alt_tap_window_ms > 0 or
            self.whisper_ticks_ms > 0;
    }

    pub fn tick(self: *State, dt_ms: u32) HoverAction {
        const dt_sec = @as(f32, @floatFromInt(dt_ms)) / 1000.0;
        _ = self.width_spring.step(dt_sec);
        _ = self.height_spring.step(dt_sec);
        _ = self.sidebar_spring.step(dt_sec);
        _ = self.palette_height_spring.step(dt_sec);

        if (self.alt_tap_window_ms > 0) {
            self.alt_tap_window_ms = if (self.alt_tap_window_ms > dt_ms) self.alt_tap_window_ms - dt_ms else 0;
        }
        if (self.whisper_ticks_ms > 0) {
            self.whisper_ticks_ms = if (self.whisper_ticks_ms > dt_ms) self.whisper_ticks_ms - dt_ms else 0;
            if (self.whisper_ticks_ms == 0) self.whisper_len = 0;
        }
        return self.hover.tick(dt_ms);
    }
};

test "Spring1D converges to target and settles to zero idle cost" {
    var spring = Spring1D.init(100);
    spring.setTarget(240, false);
    try std.testing.expect(!spring.settled);

    var steps: usize = 0;
    while (!spring.settled and steps < 200) : (steps += 1) {
        _ = spring.step(0.016);
    }
    try std.testing.expect(spring.settled);
    try std.testing.expectApproxEqAbs(@as(f32, 240.0), spring.pos, 0.01);
    try std.testing.expect(steps > 5 and steps < 80);

    // Reduced motion snaps instantaneously.
    spring.setTarget(120, true);
    try std.testing.expect(spring.settled);
    try std.testing.expectApproxEqAbs(@as(f32, 120.0), spring.pos, 0.001);
}

test "HoverIntent handles dwell, leave grace, and warm sibling handoff" {
    var hover: HoverIntent = .{};

    // Initial enter arms dwell without opening immediately.
    try std.testing.expectEqual(HoverAction.none, hover.onTriggerEnter(.top_drip, true, false));
    try std.testing.expectEqual(HoverAction.none, hover.tick(100));
    try std.testing.expectEqual(HoverAction.open_top_drip, hover.tick(100));

    // Leaving trigger arms leave grace; entering surface cancels collapse.
    hover.onTriggerLeave(.top_drip, true);
    try std.testing.expectEqual(HoverAction.none, hover.tick(80));
    hover.onSurfaceEnter();
    try std.testing.expectEqual(HoverAction.none, hover.tick(200));

    // Leaving surface closes after grace and opens 400ms warm window.
    hover.onSurfaceLeave(true);
    try std.testing.expectEqual(HoverAction.close_surface, hover.tick(160));
    try std.testing.expect(hover.warm_remaining_ms > 0);

    // Entering sibling status trigger during warm window opens immediately with 0ms dwell.
    try std.testing.expectEqual(HoverAction.open_status_drip, hover.onTriggerEnter(.status_drip, true, false));
}

test "fuzzyMatchScore ranks prefix > substring > subsequence and rejects misses" {
    const prefix = fuzzyMatchScore("term", "Terminal", "shell ssh").?;
    const substr = fuzzyMatchScore("min", "Terminal", "shell ssh").?;
    const subseq = fuzzyMatchScore("tml", "Terminal", "shell ssh").?;
    try std.testing.expect(prefix > substr);
    try std.testing.expect(substr > subseq);
    try std.testing.expect(fuzzyMatchScore("xyz", "Terminal", "shell ssh") == null);
    try std.testing.expect(fuzzyMatchScore("ssh", "Terminal", "shell ssh") != null);
}

test "resolveDropEdge snaps left, right, and top zones cleanly" {
    try std.testing.expectEqual(DripDockEdge.left, resolveDropEdge(32, 340, 1140, 720, .top));
    try std.testing.expectEqual(DripDockEdge.right, resolveDropEdge(1100, 340, 1140, 720, .top));
    try std.testing.expectEqual(DripDockEdge.top, resolveDropEdge(560, 40, 1140, 720, .left));
    try std.testing.expectEqual(DripDockEdge.left, resolveDropEdge(560, 360, 1140, 720, .left));
}

test "State double-tap Alt detector fires within 320ms window and expires cleanly" {
    var st: State = .{};
    try std.testing.expect(!st.noteAltTap());
    try std.testing.expect(st.needsFastTimer());
    _ = st.tick(150);
    try std.testing.expect(st.noteAltTap());
    try std.testing.expect(!st.needsFastTimer());

    // Expired tap starts a fresh window.
    try std.testing.expect(!st.noteAltTap());
    _ = st.tick(350);
    try std.testing.expect(!st.noteAltTap());
}
