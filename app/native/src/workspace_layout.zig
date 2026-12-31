const std = @import("std");

pub const max_panes: usize = 16;
pub const page_size: usize = 4;
pub const max_pages: usize = 4;
pub const max_nodes: usize = 64;
pub const min_split_fraction: f32 = 0.18;
pub const max_split_fraction: f32 = 0.82;
pub const invalid_node: u8 = 255;

pub const Variant = enum {
    balanced,
    columns,
    focus,

    pub fn label(self: Variant) []const u8 {
        return switch (self) {
            .balanced => "Balanced",
            .columns => "Columns",
            .focus => "Focus",
        };
    }

    pub fn description(self: Variant) []const u8 {
        return switch (self) {
            .balanced => "Even space for side-by-side work.",
            .columns => "Keep every server at the same height.",
            .focus => "Give the first server more room.",
        };
    }
};

pub const Direction = enum { row, column };

pub const DockPosition = enum(u8) {
    left = 0,
    right = 1,
    top = 2,
    bottom = 3,
    tab = 4,
    tab_before = 5,
    tab_after = 6,

    pub fn caption(self: DockPosition) []const u8 {
        return switch (self) {
            .left => "Split left",
            .right => "Split right",
            .top => "Split above",
            .bottom => "Split below",
            .tab => "Group as tabs",
            .tab_before => "Insert tab before",
            .tab_after => "Insert tab after",
        };
    }
};

pub const NodeKind = enum { empty, leaf, tabs, split };

pub const Node = struct {
    kind: NodeKind = .empty,
    pane_id: u64 = 0,
    tab_ids: [max_panes]u64 = [_]u64{0} ** max_panes,
    tab_len: usize = 0,
    active_tab: usize = 0,
    direction: Direction = .row,
    children: [page_size]u8 = [_]u8{invalid_node} ** page_size,
    children_len: usize = 0,
    percentages: [page_size]f32 = [_]f32{ 0, 0, 0, 0 },
};

pub const GroupInfo = struct {
    node_index: u8 = invalid_node,
    pane_ids: [max_panes]u64 = [_]u64{0} ** max_panes,
    len: usize = 0,
    active_index: usize = 0,

    pub fn activePaneId(self: *const GroupInfo) u64 {
        if (self.len == 0) return 0;
        return self.pane_ids[@min(self.active_index, self.len - 1)];
    }

    pub fn contains(self: *const GroupInfo, pane_id: u64) bool {
        for (self.pane_ids[0..self.len]) |id| {
            if (id == pane_id) return true;
        }
        return false;
    }
};

pub const SlotId = enum(u8) {
    a0 = 0,
    a1 = 1,
    a2 = 2,
    b0 = 3,
    b1 = 4,
    b2 = 5,
};

pub const slot_count: usize = 6;

pub const RootMode = enum { empty, single, split_h, split_v };

pub const NormalizedRect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
};

/// Projection of the active workspace page (1..4 visible pane groups) into
/// concrete interactive splits and 6 role-addressed slots (at most 4 active).
pub const PagePlan = struct {
    mode: RootMode = .empty,
    page_index: usize = 0,
    page_count: usize = 0,

    main_split_node: u8 = invalid_node,
    main_fraction: f32 = 0.5,

    a_split_node: u8 = invalid_node,
    a_split_h: bool = false,
    a_fraction: f32 = 0.5,
    a_count: usize = 0,
    a_grow: [3]f32 = .{ 1, 1, 1 },

    b_split_node: u8 = invalid_node,
    b_split_h: bool = false,
    b_fraction: f32 = 0.5,
    b_count: usize = 0,
    b_grow: [3]f32 = .{ 1, 1, 1 },

    v_band_count: usize = 0,
    v_grow: [4]f32 = .{ 1, 1, 1, 1 },

    slots: [slot_count]GroupInfo = [_]GroupInfo{.{}} ** slot_count,
    rects: [slot_count]NormalizedRect = [_]NormalizedRect{.{}} ** slot_count,

    pub fn slotActive(self: *const PagePlan, id: SlotId) bool {
        return self.slots[@intFromEnum(id)].len > 0;
    }

    pub fn findSlotForPane(self: *const PagePlan, pane_id: u64) ?SlotId {
        for (self.slots, 0..) |group, index| {
            if (group.len > 0 and group.contains(pane_id)) return @enumFromInt(index);
        }
        return null;
    }
};

pub const DropTarget = struct {
    target_pane_id: u64,
    position: DockPosition,
    slot: SlotId,
};

pub const Layout = struct {
    nodes: [max_nodes]Node = [_]Node{.{}} ** max_nodes,
    len: usize = 0,
    root: u8 = invalid_node,

    pub fn isEmpty(self: *const Layout) bool {
        return self.root == invalid_node;
    }

    fn allocNode(self: *Layout, node: Node) u8 {
        std.debug.assert(self.len < max_nodes);
        const index: u8 = @intCast(self.len);
        self.nodes[index] = node;
        self.len += 1;
        return index;
    }

    fn allocLeaf(self: *Layout, pane_id: u64) u8 {
        return self.allocNode(.{ .kind = .leaf, .pane_id = pane_id });
    }

    fn allocTabs(self: *Layout, pane_ids: []const u64, active_tab: usize) u8 {
        var node = Node{ .kind = .tabs, .tab_len = @min(pane_ids.len, max_panes) };
        @memcpy(node.tab_ids[0..node.tab_len], pane_ids[0..node.tab_len]);
        node.active_tab = if (node.tab_len > 0) @min(active_tab, node.tab_len - 1) else 0;
        return self.allocNode(node);
    }

    fn allocSplit(self: *Layout, direction: Direction, children: []const u8, percentages: ?[]const f32) u8 {
        std.debug.assert(children.len > 0 and children.len <= page_size);
        var raw_pcts: [page_size]f32 = [_]f32{ 0, 0, 0, 0 };
        if (percentages) |pcts| {
            var total: f32 = 0;
            for (0..children.len) |i| {
                raw_pcts[i] = pcts[i];
                total += pcts[i];
            }
            if (total > 0) {
                for (0..children.len) |i| raw_pcts[i] = raw_pcts[i] * 100.0 / total;
            } else {
                const even = 100.0 / @as(f32, @floatFromInt(children.len));
                for (0..children.len) |i| raw_pcts[i] = even;
            }
        } else {
            const even = 100.0 / @as(f32, @floatFromInt(children.len));
            for (0..children.len) |i| raw_pcts[i] = even;
        }

        // Flatten direct same-direction split children when the combined
        // child count fits inside a page (<= 4). This keeps nested docking and
        // reconcile splits flat so every pane on a page stays directly visible
        // and resizable.
        var flat_children: [page_size]u8 = [_]u8{invalid_node} ** page_size;
        var flat_pcts: [page_size]f32 = [_]f32{ 0, 0, 0, 0 };
        var flat_len: usize = 0;
        var can_flatten = true;
        for (children, 0..) |child_idx, i| {
            const child = self.nodes[child_idx];
            if (child.kind == .split and child.direction == direction) {
                if (flat_len + child.children_len > page_size) {
                    can_flatten = false;
                    break;
                }
                for (0..child.children_len) |j| {
                    flat_children[flat_len] = child.children[j];
                    flat_pcts[flat_len] = raw_pcts[i] * child.percentages[j] / 100.0;
                    flat_len += 1;
                }
            } else {
                if (flat_len + 1 > page_size) {
                    can_flatten = false;
                    break;
                }
                flat_children[flat_len] = child_idx;
                flat_pcts[flat_len] = raw_pcts[i];
                flat_len += 1;
            }
        }

        var node = Node{
            .kind = .split,
            .direction = direction,
            .children_len = if (can_flatten) flat_len else children.len,
        };
        if (can_flatten) {
            @memcpy(node.children[0..flat_len], flat_children[0..flat_len]);
            @memcpy(node.percentages[0..flat_len], flat_pcts[0..flat_len]);
        } else {
            @memcpy(node.children[0..children.len], children);
            @memcpy(node.percentages[0..children.len], raw_pcts[0..children.len]);
        }
        return self.allocNode(node);
    }

    pub fn build(panes: []const u64, variant: Variant) Layout {
        var layout = Layout{};
        const count = @min(panes.len, max_panes);
        if (count == 0) return layout;
        layout.root = layout.buildNode(panes[0..count], variant);
        return layout;
    }

    fn buildNode(self: *Layout, panes: []const u64, variant: Variant) u8 {
        if (panes.len == 1) return self.allocLeaf(panes[0]);
        if (panes.len > page_size) {
            var page_roots: [max_pages]u8 = undefined;
            var page_count: usize = 0;
            var offset: usize = 0;
            while (offset < panes.len and page_count < max_pages) : (offset += page_size) {
                const end = @min(offset + page_size, panes.len);
                page_roots[page_count] = self.buildNode(panes[offset..end], variant);
                page_count += 1;
            }
            return if (page_count == 1) page_roots[0] else self.allocSplit(.column, page_roots[0..page_count], null);
        }

        if (variant == .columns) {
            var leaves: [page_size]u8 = undefined;
            for (panes, 0..) |id, i| leaves[i] = self.allocLeaf(id);
            return self.allocSplit(.row, leaves[0..panes.len], null);
        }

        if (variant == .focus) {
            const first = self.allocLeaf(panes[0]);
            const rest = if (panes.len == 2) self.allocLeaf(panes[1]) else blk: {
                var stacked: [page_size]u8 = undefined;
                for (panes[1..], 0..) |id, i| stacked[i] = self.allocLeaf(id);
                break :blk self.allocSplit(.column, stacked[0 .. panes.len - 1], null);
            };
            const children = [_]u8{ first, rest };
            const pcts = [_]f32{ 64.0, 36.0 };
            return self.allocSplit(.row, &children, &pcts);
        }

        // Balanced variant
        if (panes.len == 2) {
            const children = [_]u8{ self.allocLeaf(panes[0]), self.allocLeaf(panes[1]) };
            return self.allocSplit(.row, &children, null);
        }
        if (panes.len == 3) {
            const right_children = [_]u8{ self.allocLeaf(panes[1]), self.allocLeaf(panes[2]) };
            const right = self.allocSplit(.column, &right_children, null);
            const children = [_]u8{ self.allocLeaf(panes[0]), right };
            const pcts = [_]f32{ 56.0, 44.0 };
            return self.allocSplit(.row, &children, &pcts);
        }
        // 4 panes -> 2x2 grid
        const top_children = [_]u8{ self.allocLeaf(panes[0]), self.allocLeaf(panes[1]) };
        const bottom_children = [_]u8{ self.allocLeaf(panes[2]), self.allocLeaf(panes[3]) };
        const rows = [_]u8{
            self.allocSplit(.row, &top_children, null),
            self.allocSplit(.row, &bottom_children, null),
        };
        return self.allocSplit(.column, &rows, null);
    }

    pub fn collectKeys(self: *const Layout, out: *[max_panes]u64) usize {
        if (self.root == invalid_node) return 0;
        var count: usize = 0;
        self.collectKeysNode(self.root, out, &count);
        return count;
    }

    fn collectKeysNode(self: *const Layout, node_index: u8, out: *[max_panes]u64, count: *usize) void {
        if (node_index == invalid_node) return;
        const node = self.nodes[node_index];
        switch (node.kind) {
            .empty => {},
            .leaf => {
                if (count.* < max_panes) {
                    out[count.*] = node.pane_id;
                    count.* += 1;
                }
            },
            .tabs => {
                for (node.tab_ids[0..node.tab_len]) |id| {
                    if (count.* < max_panes) {
                        out[count.*] = id;
                        count.* += 1;
                    }
                }
            },
            .split => {
                for (node.children[0..node.children_len]) |child| {
                    self.collectKeysNode(child, out, count);
                }
            },
        }
    }

    pub fn collectVisibleGroups(self: *const Layout, out: *[max_panes]GroupInfo) usize {
        if (self.root == invalid_node) return 0;
        var count: usize = 0;
        self.collectGroupsNode(self.root, out, &count);
        return count;
    }

    fn collectGroupsNode(self: *const Layout, node_index: u8, out: *[max_panes]GroupInfo, count: *usize) void {
        if (node_index == invalid_node) return;
        const node = self.nodes[node_index];
        switch (node.kind) {
            .empty => {},
            .leaf => {
                if (count.* < max_panes) {
                    var info = GroupInfo{ .node_index = node_index, .len = 1, .active_index = 0 };
                    info.pane_ids[0] = node.pane_id;
                    out[count.*] = info;
                    count.* += 1;
                }
            },
            .tabs => {
                if (count.* < max_panes) {
                    var info = GroupInfo{
                        .node_index = node_index,
                        .len = node.tab_len,
                        .active_index = node.active_tab,
                    };
                    @memcpy(info.pane_ids[0..node.tab_len], node.tab_ids[0..node.tab_len]);
                    out[count.*] = info;
                    count.* += 1;
                }
            },
            .split => {
                for (node.children[0..node.children_len]) |child| {
                    self.collectGroupsNode(child, out, count);
                }
            },
        }
    }

    fn containsKey(keys: []const u64, needle: u64) bool {
        for (keys) |key| {
            if (key == needle) return true;
        }
        return false;
    }

    pub fn retain(self: *const Layout, valid_keys: []const u64) Layout {
        if (self.root == invalid_node or valid_keys.len == 0) return .{};
        var out = Layout{};
        out.root = retainNode(self, self.root, valid_keys, &out);
        return out;
    }

    fn retainNode(src: *const Layout, node_index: u8, valid_keys: []const u64, dst: *Layout) u8 {
        if (node_index == invalid_node) return invalid_node;
        const node = src.nodes[node_index];
        switch (node.kind) {
            .empty => return invalid_node,
            .leaf => return if (containsKey(valid_keys, node.pane_id)) dst.allocLeaf(node.pane_id) else invalid_node,
            .tabs => {
                var kept: [max_panes]u64 = undefined;
                var kept_len: usize = 0;
                const old_active = if (node.tab_len > 0) node.tab_ids[@min(node.active_tab, node.tab_len - 1)] else 0;
                var next_active: usize = 0;
                for (node.tab_ids[0..node.tab_len]) |id| {
                    if (!containsKey(valid_keys, id)) continue;
                    if (id == old_active) next_active = kept_len;
                    kept[kept_len] = id;
                    kept_len += 1;
                }
                if (kept_len == 0) return invalid_node;
                if (kept_len == 1) return dst.allocLeaf(kept[0]);
                return dst.allocTabs(kept[0..kept_len], next_active);
            },
            .split => {
                var kept_children: [page_size]u8 = undefined;
                var kept_pcts: [page_size]f32 = undefined;
                var kept_len: usize = 0;
                for (0..node.children_len) |i| {
                    const child = retainNode(src, node.children[i], valid_keys, dst);
                    if (child == invalid_node) continue;
                    kept_children[kept_len] = child;
                    kept_pcts[kept_len] = node.percentages[i];
                    kept_len += 1;
                }
                if (kept_len == 0) return invalid_node;
                if (kept_len == 1) return kept_children[0];
                return dst.allocSplit(node.direction, kept_children[0..kept_len], kept_pcts[0..kept_len]);
            },
        }
    }

    fn copyNode(src: *const Layout, node_index: u8, dst: *Layout) u8 {
        if (node_index == invalid_node) return invalid_node;
        const node = src.nodes[node_index];
        switch (node.kind) {
            .empty => return invalid_node,
            .leaf => return dst.allocLeaf(node.pane_id),
            .tabs => return dst.allocTabs(node.tab_ids[0..node.tab_len], node.active_tab),
            .split => {
                var children: [page_size]u8 = undefined;
                for (0..node.children_len) |i| {
                    children[i] = copyNode(src, node.children[i], dst);
                }
                return dst.allocSplit(node.direction, children[0..node.children_len], node.percentages[0..node.children_len]);
            },
        }
    }

    pub fn pages(self: *const Layout, out: *[max_pages]Layout) usize {
        var groups: [max_panes]GroupInfo = undefined;
        const group_count = self.collectVisibleGroups(&groups);
        if (group_count == 0) return 0;

        var page_count: usize = 0;
        var offset: usize = 0;
        while (offset < group_count and page_count < max_pages) : (offset += page_size) {
            const end = @min(offset + page_size, group_count);
            var page_keys: [max_panes]u64 = undefined;
            var page_keys_len: usize = 0;
            for (groups[offset..end]) |group| {
                for (group.pane_ids[0..group.len]) |id| {
                    if (page_keys_len < max_panes) {
                        page_keys[page_keys_len] = id;
                        page_keys_len += 1;
                    }
                }
            }
            const page = self.retain(page_keys[0..page_keys_len]);
            if (!page.isEmpty()) {
                out[page_count] = page;
                page_count += 1;
            }
        }
        return page_count;
    }

    pub fn combinePages(page_list: []const Layout) Layout {
        if (page_list.len == 0) return .{};
        if (page_list.len == 1) return page_list[0];
        var combined = Layout{};
        var roots: [max_pages]u8 = undefined;
        var count: usize = 0;
        for (page_list) |*page| {
            if (page.isEmpty() or count >= max_pages) continue;
            roots[count] = copyNode(page, page.root, &combined);
            count += 1;
        }
        if (count == 0) return .{};
        combined.root = if (count == 1) roots[0] else combined.allocSplit(.column, roots[0..count], null);
        return combined;
    }

    pub fn reconcile(self: *const Layout, open_keys: []const u64, variant: Variant) Layout {
        const admitted = open_keys[0..@min(open_keys.len, max_panes)];
        if (admitted.len == 0) return .{};
        var current = self.retain(admitted);
        if (current.isEmpty()) return Layout.build(admitted, variant);

        var existing: [max_panes]u64 = undefined;
        const existing_len = current.collectKeys(&existing);
        for (admitted) |key| {
            if (containsKey(existing[0..existing_len], key)) continue;
            var page_list: [max_pages]Layout = undefined;
            var page_count = current.pages(&page_list);
            if (page_count == 0) {
                current = Layout.build(&.{key}, variant);
                continue;
            }
            var last_groups: [max_panes]GroupInfo = undefined;
            const last_count = page_list[page_count - 1].collectVisibleGroups(&last_groups);
            if (last_count >= page_size and page_count < max_pages) {
                page_list[page_count] = Layout.build(&.{key}, variant);
                page_count += 1;
            } else {
                const last = &page_list[page_count - 1];
                const last_is_leaf = last.nodes[last.root].kind == .leaf;
                var next_last = Layout{};
                const copied = copyNode(last, last.root, &next_last);
                const new_leaf = next_last.allocLeaf(key);
                const children = [_]u8{ copied, new_leaf };
                const pcts = if (last_is_leaf) [_]f32{ 50.0, 50.0 } else [_]f32{ 65.0, 35.0 };
                next_last.root = next_last.allocSplit(.row, &children, &pcts);
                page_list[page_count - 1] = next_last;
            }
            current = combinePages(page_list[0..page_count]);
        }
        return current;
    }

    pub fn dock(self: *const Layout, source: u64, target: u64, position: DockPosition) Layout {
        if (source == 0 or target == 0 or source == target) return self.*;
        var all_keys: [max_panes]u64 = undefined;
        const key_count = self.collectKeys(&all_keys);
        if (!containsKey(all_keys[0..key_count], source) or !containsKey(all_keys[0..key_count], target)) {
            return self.*;
        }

        var without_source: [max_panes]u64 = undefined;
        var without_len: usize = 0;
        for (all_keys[0..key_count]) |key| {
            if (key == source) continue;
            without_source[without_len] = key;
            without_len += 1;
        }
        const remaining = self.retain(without_source[0..without_len]);
        if (remaining.isEmpty()) return self.*;

        var next = Layout{};
        next.root = insertDock(&remaining, remaining.root, source, target, position, &next);
        return next;
    }

    fn insertDock(src: *const Layout, node_index: u8, source: u64, target: u64, position: DockPosition, dst: *Layout) u8 {
        const node = src.nodes[node_index];
        switch (node.kind) {
            .empty => return invalid_node,
            .split => {
                var children: [page_size]u8 = undefined;
                for (0..node.children_len) |i| {
                    children[i] = insertDock(src, node.children[i], source, target, position, dst);
                }
                return dst.allocSplit(node.direction, children[0..node.children_len], node.percentages[0..node.children_len]);
            },
            .leaf => {
                if (node.pane_id != target) return dst.allocLeaf(node.pane_id);
                if (position == .tab or position == .tab_before or position == .tab_after) {
                    const tabs = if (position == .tab_before) [_]u64{ source, target } else [_]u64{ target, source };
                    const active: usize = if (position == .tab_before) 0 else 1;
                    return dst.allocTabs(&tabs, active);
                }
                const dir: Direction = if (position == .left or position == .right) .row else .column;
                const first_is_source = position == .left or position == .top;
                const src_leaf = dst.allocLeaf(source);
                const tgt_leaf = dst.allocLeaf(target);
                const children = if (first_is_source) [_]u8{ src_leaf, tgt_leaf } else [_]u8{ tgt_leaf, src_leaf };
                return dst.allocSplit(dir, &children, null);
            },
            .tabs => {
                var target_pos: ?usize = null;
                for (node.tab_ids[0..node.tab_len], 0..) |id, i| {
                    if (id == target) {
                        target_pos = i;
                        break;
                    }
                }
                if (target_pos == null) return dst.allocTabs(node.tab_ids[0..node.tab_len], node.active_tab);

                if (position == .tab or position == .tab_before or position == .tab_after) {
                    var tabs: [max_panes]u64 = undefined;
                    const insert_at = switch (position) {
                        .tab => node.tab_len,
                        .tab_before => target_pos.?,
                        .tab_after => target_pos.? + 1,
                        else => unreachable,
                    };
                    var out_len: usize = 0;
                    for (0..node.tab_len) |i| {
                        if (i == insert_at and out_len < max_panes) {
                            tabs[out_len] = source;
                            out_len += 1;
                        }
                        if (out_len < max_panes) {
                            tabs[out_len] = node.tab_ids[i];
                            out_len += 1;
                        }
                    }
                    if (insert_at >= node.tab_len and out_len < max_panes) {
                        tabs[out_len] = source;
                        out_len += 1;
                    }
                    return dst.allocTabs(tabs[0..out_len], @min(insert_at, out_len - 1));
                }

                const dir: Direction = if (position == .left or position == .right) .row else .column;
                const first_is_source = position == .left or position == .top;
                const src_leaf = dst.allocLeaf(source);
                const tgt_tabs = dst.allocTabs(node.tab_ids[0..node.tab_len], node.active_tab);
                const children = if (first_is_source) [_]u8{ src_leaf, tgt_tabs } else [_]u8{ tgt_tabs, src_leaf };
                return dst.allocSplit(dir, &children, null);
            },
        }
    }

    pub fn activatePane(self: *Layout, pane_id: u64) void {
        if (self.root == invalid_node) return;
        for (self.nodes[0..self.len]) |*node| {
            if (node.kind != .tabs) continue;
            for (node.tab_ids[0..node.tab_len], 0..) |id, i| {
                if (id == pane_id) {
                    node.active_tab = i;
                    return;
                }
            }
        }
    }

    pub fn findPageForPane(self: *const Layout, pane_id: u64) usize {
        var page_list: [max_pages]Layout = undefined;
        const count = self.pages(&page_list);
        for (page_list[0..count], 0..) |*page, page_index| {
            var keys: [max_panes]u64 = undefined;
            const len = page.collectKeys(&keys);
            if (containsKey(keys[0..len], pane_id)) return page_index;
        }
        return 0;
    }

    pub fn splitOutOfGroup(self: *const Layout, pane_id: u64) Layout {
        if (self.root == invalid_node) return self.*;
        for (self.nodes[0..self.len]) |node| {
            if (node.kind != .tabs or node.tab_len < 2) continue;
            var has_pane = false;
            var sibling: u64 = 0;
            for (node.tab_ids[0..node.tab_len]) |id| {
                if (id == pane_id) has_pane = true else if (sibling == 0) sibling = id;
            }
            if (has_pane and sibling != 0) {
                return self.dock(pane_id, sibling, .right);
            }
        }
        return self.*;
    }

    pub fn setPageSplitFraction(self: *Layout, page_index: usize, split_node: u8, fraction: f32) void {
        if (split_node == invalid_node) return;
        const clamped = std.math.clamp(fraction, min_split_fraction, max_split_fraction);
        var page_list: [max_pages]Layout = undefined;
        const count = self.pages(&page_list);
        if (page_index >= count) return;
        const page = &page_list[page_index];
        if (split_node >= page.len) return;
        const node = &page.nodes[split_node];
        if (node.kind != .split or node.children_len < 2) return;

        if (node.children_len == 2) {
            node.percentages[0] = clamped * 100.0;
            node.percentages[1] = (1.0 - clamped) * 100.0;
        } else if (node.children_len == 4) {
            // 4-column layout renders as [0 | 1] | [2 | 3]; the main divider
            // scales the left pair vs the right pair while preserving internal ratios.
            const left_target = clamped * 100.0;
            const right_target = 100.0 - left_target;
            const old_left = node.percentages[0] + node.percentages[1];
            const old_right = node.percentages[2] + node.percentages[3];
            if (old_left > 0) {
                node.percentages[0] = node.percentages[0] * left_target / old_left;
                node.percentages[1] = node.percentages[1] * left_target / old_left;
            } else {
                node.percentages[0] = left_target / 2.0;
                node.percentages[1] = left_target / 2.0;
            }
            if (old_right > 0) {
                node.percentages[2] = node.percentages[2] * right_target / old_right;
                node.percentages[3] = node.percentages[3] * right_target / old_right;
            } else {
                node.percentages[2] = right_target / 2.0;
                node.percentages[3] = right_target / 2.0;
            }
        } else {
            // 3-column layout renders as [0] | [1 | 2].
            const first_pct = clamped * 100.0;
            const rest_pct = 100.0 - first_pct;
            var old_rest: f32 = 0;
            for (1..node.children_len) |i| old_rest += node.percentages[i];
            node.percentages[0] = first_pct;
            for (1..node.children_len) |i| {
                node.percentages[i] = if (old_rest > 0) node.percentages[i] * rest_pct / old_rest else rest_pct / @as(f32, @floatFromInt(node.children_len - 1));
            }
        }
        self.* = combinePages(page_list[0..count]);
    }

    /// Resize a sub-split on a 3- or 4-child row (children[1] vs children[2], or
    /// children[0] vs children[1], or children[2] vs children[3]).
    pub fn setPagePairFraction(self: *Layout, page_index: usize, split_node: u8, first_child: usize, second_child: usize, fraction: f32) void {
        if (split_node == invalid_node) return;
        const clamped = std.math.clamp(fraction, min_split_fraction, max_split_fraction);
        var page_list: [max_pages]Layout = undefined;
        const count = self.pages(&page_list);
        if (page_index >= count) return;
        const page = &page_list[page_index];
        if (split_node >= page.len) return;
        const node = &page.nodes[split_node];
        if (node.kind != .split or second_child >= node.children_len or first_child >= second_child) return;

        const pair_total = node.percentages[first_child] + node.percentages[second_child];
        if (pair_total <= 0) return;
        node.percentages[first_child] = pair_total * clamped;
        node.percentages[second_child] = pair_total * (1.0 - clamped);
        self.* = combinePages(page_list[0..count]);
    }

    pub fn planPage(self: *const Layout, requested_page: usize, focused_pane: ?u64) PagePlan {
        var plan = PagePlan{};
        if (self.root == invalid_node) return plan;

        if (focused_pane) |pane_id| {
            var groups: [max_panes]GroupInfo = undefined;
            const group_count = self.collectVisibleGroups(&groups);
            for (groups[0..group_count]) |group| {
                if (group.contains(pane_id)) {
                    plan.mode = .single;
                    plan.page_index = 0;
                    plan.page_count = 1;
                    var single = GroupInfo{ .node_index = group.node_index, .len = 1, .active_index = 0 };
                    single.pane_ids[0] = pane_id;
                    plan.slots[@intFromEnum(SlotId.a0)] = single;
                    plan.rects[@intFromEnum(SlotId.a0)] = .{ .x = 0, .y = 0, .w = 1, .h = 1 };
                    return plan;
                }
            }
        }

        var page_list: [max_pages]Layout = undefined;
        const page_count = self.pages(&page_list);
        if (page_count == 0) return plan;
        const page_idx = @min(requested_page, page_count - 1);
        const page = &page_list[page_idx];
        plan.page_index = page_idx;
        plan.page_count = page_count;

        const root = page.nodes[page.root];
        switch (root.kind) {
            .empty => return plan,
            .leaf, .tabs => {
                plan.mode = .single;
                plan.slots[@intFromEnum(SlotId.a0)] = page.groupFromNode(page.root);
                plan.rects[@intFromEnum(SlotId.a0)] = .{ .x = 0, .y = 0, .w = 1, .h = 1 };
                return plan;
            },
            .split => {
                if (root.direction == .row) {
                    plan.mode = .split_h;
                    plan.main_split_node = page.root;
                    if (root.children_len == 2) {
                        plan.main_fraction = clampFraction(root.percentages[0] / 100.0);
                        fillBranch(page, root.children[0], &plan, true, .{ .x = 0, .y = 0, .w = plan.main_fraction, .h = 1 });
                        fillBranch(page, root.children[1], &plan, false, .{ .x = plan.main_fraction, .y = 0, .w = 1.0 - plan.main_fraction, .h = 1 });
                    } else if (root.children_len == 3) {
                        // [0] | [1 | 2]
                        plan.main_fraction = clampFraction(root.percentages[0] / 100.0);
                        plan.a_count = 1;
                        plan.slots[@intFromEnum(SlotId.a0)] = page.firstGroupIn(root.children[0]);
                        plan.rects[@intFromEnum(SlotId.a0)] = .{ .x = 0, .y = 0, .w = plan.main_fraction, .h = 1 };

                        const rest = root.percentages[1] + root.percentages[2];
                        plan.b_split_h = true;
                        plan.b_split_node = page.root;
                        plan.b_fraction = if (rest > 0) clampFraction(root.percentages[1] / rest) else 0.5;
                        plan.b_count = 2;
                        plan.slots[@intFromEnum(SlotId.b0)] = page.firstGroupIn(root.children[1]);
                        plan.slots[@intFromEnum(SlotId.b1)] = page.firstGroupIn(root.children[2]);
                        const rx = plan.main_fraction;
                        const rw = 1.0 - plan.main_fraction;
                        plan.rects[@intFromEnum(SlotId.b0)] = .{ .x = rx, .y = 0, .w = rw * plan.b_fraction, .h = 1 };
                        plan.rects[@intFromEnum(SlotId.b1)] = .{ .x = rx + rw * plan.b_fraction, .y = 0, .w = rw * (1.0 - plan.b_fraction), .h = 1 };
                    } else {
                        // 4 columns: [0 | 1] | [2 | 3]
                        const left_total = root.percentages[0] + root.percentages[1];
                        const right_total = root.percentages[2] + root.percentages[3];
                        plan.main_fraction = clampFraction(left_total / 100.0);

                        plan.a_split_h = true;
                        plan.a_split_node = page.root;
                        plan.a_fraction = if (left_total > 0) clampFraction(root.percentages[0] / left_total) else 0.5;
                        plan.a_count = 2;
                        plan.slots[@intFromEnum(SlotId.a0)] = page.firstGroupIn(root.children[0]);
                        plan.slots[@intFromEnum(SlotId.a1)] = page.firstGroupIn(root.children[1]);
                        plan.rects[@intFromEnum(SlotId.a0)] = .{ .x = 0, .y = 0, .w = plan.main_fraction * plan.a_fraction, .h = 1 };
                        plan.rects[@intFromEnum(SlotId.a1)] = .{ .x = plan.main_fraction * plan.a_fraction, .y = 0, .w = plan.main_fraction * (1.0 - plan.a_fraction), .h = 1 };

                        plan.b_split_h = true;
                        plan.b_split_node = page.root;
                        plan.b_fraction = if (right_total > 0) clampFraction(root.percentages[2] / right_total) else 0.5;
                        plan.b_count = 2;
                        plan.slots[@intFromEnum(SlotId.b0)] = page.firstGroupIn(root.children[2]);
                        plan.slots[@intFromEnum(SlotId.b1)] = page.firstGroupIn(root.children[3]);
                        const rx = plan.main_fraction;
                        const rw = 1.0 - plan.main_fraction;
                        plan.rects[@intFromEnum(SlotId.b0)] = .{ .x = rx, .y = 0, .w = rw * plan.b_fraction, .h = 1 };
                        plan.rects[@intFromEnum(SlotId.b1)] = .{ .x = rx + rw * plan.b_fraction, .y = 0, .w = rw * (1.0 - plan.b_fraction), .h = 1 };
                    }
                    return plan;
                }

                // Vertical root split (.column)
                plan.mode = .split_v;
                plan.main_split_node = page.root;
                var bands: [page_size]u8 = undefined;
                var band_pcts: [page_size]f32 = undefined;
                var band_count: usize = 0;
                flattenVerticalBands(page, page.root, 100.0, &bands, &band_pcts, &band_count);
                plan.v_band_count = band_count;

                var y_cursor: f32 = 0;
                for (0..band_count) |band_index| {
                    const h = band_pcts[band_index] / 100.0;
                    plan.v_grow[band_index] = @max(0.18, h);
                    const band_node = bands[band_index];
                    const band_rect = NormalizedRect{ .x = 0, .y = y_cursor, .w = 1, .h = h };
                    switch (band_index) {
                        0 => fillBand(page, band_node, &plan, true, band_rect),
                        1 => fillBand(page, band_node, &plan, false, band_rect),
                        2 => {
                            plan.slots[@intFromEnum(SlotId.a2)] = page.firstGroupIn(band_node);
                            plan.rects[@intFromEnum(SlotId.a2)] = band_rect;
                        },
                        3 => {
                            plan.slots[@intFromEnum(SlotId.b2)] = page.firstGroupIn(band_node);
                            plan.rects[@intFromEnum(SlotId.b2)] = band_rect;
                        },
                        else => {},
                    }
                    y_cursor += h;
                }
                return plan;
            },
        }
    }

    fn groupFromNode(self: *const Layout, node_index: u8) GroupInfo {
        const node = self.nodes[node_index];
        return switch (node.kind) {
            .leaf => blk: {
                var info = GroupInfo{ .node_index = node_index, .len = 1, .active_index = 0 };
                info.pane_ids[0] = node.pane_id;
                break :blk info;
            },
            .tabs => blk: {
                var info = GroupInfo{ .node_index = node_index, .len = node.tab_len, .active_index = node.active_tab };
                @memcpy(info.pane_ids[0..node.tab_len], node.tab_ids[0..node.tab_len]);
                break :blk info;
            },
            else => .{},
        };
    }

    fn firstGroupIn(self: *const Layout, node_index: u8) GroupInfo {
        const node = self.nodes[node_index];
        return switch (node.kind) {
            .leaf, .tabs => self.groupFromNode(node_index),
            .split => if (node.children_len > 0) self.firstGroupIn(node.children[0]) else .{},
            .empty => .{},
        };
    }

    fn flattenVerticalBands(self: *const Layout, node_index: u8, weight: f32, out_nodes: *[page_size]u8, out_pcts: *[page_size]f32, count: *usize) void {
        const node = self.nodes[node_index];
        if (node.kind == .split and node.direction == .column) {
            for (0..node.children_len) |i| {
                self.flattenVerticalBands(node.children[i], weight * node.percentages[i] / 100.0, out_nodes, out_pcts, count);
            }
            return;
        }
        if (count.* < page_size) {
            out_nodes[count.*] = node_index;
            out_pcts[count.*] = weight;
            count.* += 1;
        }
    }

    fn fillBand(page: *const Layout, band_node: u8, plan: *PagePlan, is_a: bool, rect: NormalizedRect) void {
        const node = page.nodes[band_node];
        const s0: usize = @intFromEnum(if (is_a) SlotId.a0 else SlotId.b0);
        const s1: usize = @intFromEnum(if (is_a) SlotId.a1 else SlotId.b1);
        if (node.kind == .split and node.direction == .row and node.children_len >= 2) {
            const frac = clampFraction(node.percentages[0] / 100.0);
            if (is_a) {
                plan.a_split_h = true;
                plan.a_split_node = band_node;
                plan.a_fraction = frac;
                plan.a_count = 2;
            } else {
                plan.b_split_h = true;
                plan.b_split_node = band_node;
                plan.b_fraction = frac;
                plan.b_count = 2;
            }
            plan.slots[s0] = page.firstGroupIn(node.children[0]);
            plan.slots[s1] = page.firstGroupIn(node.children[1]);
            plan.rects[s0] = .{ .x = rect.x, .y = rect.y, .w = rect.w * frac, .h = rect.h };
            plan.rects[s1] = .{ .x = rect.x + rect.w * frac, .y = rect.y, .w = rect.w * (1.0 - frac), .h = rect.h };
            return;
        }
        if (is_a) plan.a_count = 1 else plan.b_count = 1;
        plan.slots[s0] = page.firstGroupIn(band_node);
        plan.rects[s0] = rect;
    }

    fn fillBranch(page: *const Layout, branch_node: u8, plan: *PagePlan, is_a: bool, rect: NormalizedRect) void {
        const node = page.nodes[branch_node];
        const s0: usize = @intFromEnum(if (is_a) SlotId.a0 else SlotId.b0);
        const s1: usize = @intFromEnum(if (is_a) SlotId.a1 else SlotId.b1);
        const s2: usize = @intFromEnum(if (is_a) SlotId.a2 else SlotId.b2);
        if (node.kind == .split and node.direction == .row and node.children_len >= 2) {
            const frac = clampFraction(node.percentages[0] / 100.0);
            if (is_a) {
                plan.a_split_h = true;
                plan.a_split_node = branch_node;
                plan.a_fraction = frac;
                plan.a_count = 2;
            } else {
                plan.b_split_h = true;
                plan.b_split_node = branch_node;
                plan.b_fraction = frac;
                plan.b_count = 2;
            }
            plan.slots[s0] = page.firstGroupIn(node.children[0]);
            plan.slots[s1] = page.firstGroupIn(node.children[1]);
            plan.rects[s0] = .{ .x = rect.x, .y = rect.y, .w = rect.w * frac, .h = rect.h };
            plan.rects[s1] = .{ .x = rect.x + rect.w * frac, .y = rect.y, .w = rect.w * (1.0 - frac), .h = rect.h };
            return;
        }
        var items: [page_size]u8 = undefined;
        var pcts: [page_size]f32 = undefined;
        var item_count: usize = 0;
        page.flattenVerticalBands(branch_node, 100.0, &items, &pcts, &item_count);
        const used = @min(item_count, 3);
        if (is_a) plan.a_count = used else plan.b_count = used;
        const slot_indices = [_]usize{ s0, s1, s2 };
        var y_cursor = rect.y;
        for (0..used) |i| {
            const h_frac = pcts[i] / 100.0;
            if (is_a) plan.a_grow[i] = @max(0.18, h_frac) else plan.b_grow[i] = @max(0.18, h_frac);
            plan.slots[slot_indices[i]] = page.firstGroupIn(items[i]);
            plan.rects[slot_indices[i]] = .{ .x = rect.x, .y = y_cursor, .w = rect.w, .h = rect.h * h_frac };
            y_cursor += rect.h * h_frac;
        }
    }
};

fn clampFraction(value: f32) f32 {
    return std.math.clamp(value, min_split_fraction, max_split_fraction);
}

/// Maps a normalized workspace coordinate `(nx, ny)` in `[0..1] x [0..1]` onto
/// a drop target and edge/tab docking position, mirroring `workspaceDropPosition`
/// in `frontend/src/components/WorkspaceDocking.tsx`.
pub fn dropTargetAt(plan: *const PagePlan, source_pane: u64, nx: f32, ny: f32) ?DropTarget {
    if (nx < 0 or nx > 1 or ny < 0 or ny > 1) return null;
    for (plan.slots, 0..) |group, index| {
        if (group.len == 0) continue;
        const rect = plan.rects[index];
        if (rect.w <= 0 or rect.h <= 0) continue;
        if (nx < rect.x or nx > rect.x + rect.w or ny < rect.y or ny > rect.y + rect.h) continue;

        const rx = (nx - rect.x) / rect.w;
        const ry = (ny - rect.y) / rect.h;
        const pos = dropPositionInUnitRect(rx, ry);
        const active = group.activePaneId();
        if (active == source_pane) {
            // Pulling the active tab to an edge of its own tab group splits it out.
            if (pos == .tab or group.len < 2) return null;
            for (group.pane_ids[0..group.len]) |candidate| {
                if (candidate != source_pane) {
                    return .{ .target_pane_id = candidate, .position = pos, .slot = @enumFromInt(index) };
                }
            }
            return null;
        }
        return .{ .target_pane_id = active, .position = pos, .slot = @enumFromInt(index) };
    }
    return null;
}

pub fn dropPositionInUnitRect(rx: f32, ry: f32) DockPosition {
    const left_d = rx;
    const right_d = 1.0 - rx;
    const top_d = ry;
    const bottom_d = 1.0 - ry;
    var best_pos: DockPosition = .left;
    var best_d: f32 = left_d;
    if (right_d < best_d) {
        best_d = right_d;
        best_pos = .right;
    }
    if (top_d < best_d) {
        best_d = top_d;
        best_pos = .top;
    }
    if (bottom_d < best_d) {
        best_d = bottom_d;
        best_pos = .bottom;
    }
    return if (best_d < 0.25) best_pos else .tab;
}

pub fn encodeDockAction(source: u64, target: u64, position: DockPosition) u32 {
    return (@as(u32, @intCast(source & 0xff)) << 16) |
        (@as(u32, @intCast(target & 0xff)) << 8) |
        @as(u32, @intFromEnum(position));
}

pub const DecodedDockAction = struct {
    source: u64,
    target: u64,
    position: DockPosition,
};

pub fn decodeDockAction(code: u32) ?DecodedDockAction {
    const pos_raw: u8 = @intCast(code & 0xff);
    if (pos_raw > @intFromEnum(DockPosition.tab_after)) return null;
    return .{
        .source = (code >> 16) & 0xff,
        .target = (code >> 8) & 0xff,
        .position = @enumFromInt(pos_raw),
    };
}
