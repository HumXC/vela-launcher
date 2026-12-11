//! Intent-only local content body. Snapshot pointers are borrowed for this frame only.
const std = @import("std");
const dvui = @import("dvui");
const local = @import("../core/local_content.zig");
const theme = @import("theme.zig");
const style = @import("style.zig");
const components = @import("components.zig");
const i18n = @import("i18n.zig");
const card_grid = @import("card_grid.zig");
const local_time = @import("local_time.zig");
const resource_download = @import("resource_download_state.zig");
const resource_menu = @import("resource_type_menu.zig");
const error_text = @import("error_text.zig");
const content_updates_modal = @import("content_updates_modal.zig");
const A = std.mem.Allocator;
const R = dvui.Rect;

const inventory = @import("../application/mods_snapshot.zig");
const Row = inventory.Row;
const Snapshot = inventory.Snapshot;
pub const Intent = union(enum) {
    refresh,
    list_view: bool,
    toggle: struct { paths: []const []const u8, enabled: bool },
    delete: []const []const u8,
    back,
};
pub const Filter = enum { all, enabled, disabled };
pub const Sort = enum { name_ascending, name_descending, newest, oldest };

const InventoryVersion = inventory.InventoryVersion;

const DerivedRows = struct {
    indices: []usize = &.{},
    count: usize = 0,
    version: ?InventoryVersion = null,
    search: [513]u8 = @splat(0),
    kind: local.Kind = .mod,
    filter: Filter = .all,
    sort: Sort = .name_ascending,
    rebuilds: usize = 0,

    fn deinit(self: *DerivedRows, a: A) void {
        a.free(self.indices);
        self.* = .{};
    }

    fn get(self: *DerivedRows, ui: *const Ui, snapshot: Snapshot) ![]const usize {
        if (snapshot.inventory) |version| if (self.version) |previous| {
            if (std.meta.eql(version, previous) and self.indices.len == snapshot.rows.len and
                self.kind == ui.kind and self.filter == ui.filter and self.sort == ui.sort and
                std.mem.eql(u8, &self.search, &ui.search)) return self.indices[0..self.count];
        };
        // Invalidate before allocation: a failed rebuild must never expose stale indices.
        self.version = null;
        if (self.indices.len != snapshot.rows.len) {
            const next = try ui.allocator.alloc(usize, snapshot.rows.len);
            ui.allocator.free(self.indices);
            self.indices = next;
        }
        self.count = 0;
        for (snapshot.rows, 0..) |row, index| if (matches(ui, row)) {
            self.indices[self.count] = index;
            self.count += 1;
        };
        const Order = struct {
            rows: []const Row,
            sort: Sort,
            fn before(context: @This(), lhs: usize, rhs: usize) bool {
                return lessThan(context.sort, context.rows[lhs], context.rows[rhs]);
            }
        };
        std.mem.sort(usize, self.indices[0..self.count], Order{ .rows = snapshot.rows, .sort = ui.sort }, Order.before);
        self.search = ui.search;
        self.kind = ui.kind;
        self.filter = ui.filter;
        self.sort = ui.sort;
        self.version = snapshot.inventory;
        self.rebuilds +%= 1;
        return self.indices[0..self.count];
    }
};

pub const Ui = struct {
    allocator: A,
    derived: DerivedRows = .{},
    acquisition: resource_download.Ui,
    resource_menu: resource_menu.State = .{},
    resource_menu_route: resource_download.Route = .local,
    selected_paths: std.ArrayList([]u8) = .empty,
    selection_anchor: ?[]u8 = null,
    filter_after_toggle: ?Filter = null,
    kind: local.Kind = .mod,
    pending: ?Intent = null,
    search: [513]u8 = @splat(0),
    filter: Filter = .all,
    sort: Sort = .name_ascending,
    list: bool = false,
    info_path: ?[]const u8 = null,
    info_open: bool = false,
    confirm_delete_open: bool = false,
    updates: content_updates_modal.State,
    updates_available_count: usize = 0,
    updates_checking: bool = false,
    updates_check_requested: bool = false,
    locate_path: ?[]const u8 = null,
    locate_settle: u8 = 0,
    failure: ?anyerror = null,
    alerted_failure: ?anyerror = null,
    alerted_snapshot_failure: ?anyerror = null,

    pub fn init(a: A) !Ui {
        return .{ .allocator = a, .acquisition = resource_download.Ui.init(a), .updates = content_updates_modal.State.init(a) };
    }
    pub fn deinit(self: *Ui) void {
        self.clearIntent();
        self.updates.deinit();
        self.acquisition.deinit();
        self.derived.deinit(self.allocator);
        self.clearSelection();
        self.selected_paths.deinit(self.allocator);
        if (self.info_path) |path| self.allocator.free(path);
        if (self.locate_path) |path| self.allocator.free(path);
        self.* = undefined;
    }
    pub fn isSelected(self: *const Ui, path: []const u8) bool {
        const key = selectionKey(path);
        for (self.selected_paths.items) |selected| {
            if (std.mem.eql(u8, selected, key)) return true;
        }
        return false;
    }
    pub fn clearSelection(self: *Ui) void {
        for (self.selected_paths.items) |path| self.allocator.free(path);
        self.selected_paths.clearRetainingCapacity();
        if (self.selection_anchor) |anchor| self.allocator.free(anchor);
        self.selection_anchor = null;
        if (self.locate_path) |old| self.allocator.free(old);
        self.locate_path = null;
        self.locate_settle = 0;
    }
    fn setAnchor(self: *Ui, key: []const u8) !void {
        const next = try self.allocator.dupe(u8, key);
        if (self.selection_anchor) |old| self.allocator.free(old);
        self.selection_anchor = next;
    }
    fn addSelectedKey(self: *Ui, key: []const u8) !void {
        for (self.selected_paths.items) |existing| {
            if (std.mem.eql(u8, existing, key)) return;
        }
        const owned = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned);
        try self.selected_paths.append(self.allocator, owned);
    }
    pub fn selectPath(self: *Ui, path: ?[]const u8) !void {
        if (path == null) {
            self.clearSelection();
            return;
        }
        const key = selectionKey(path.?);
        const owned = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned);
        const anchor = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(anchor);
        for (self.selected_paths.items) |old| self.allocator.free(old);
        self.selected_paths.clearRetainingCapacity();
        try self.selected_paths.append(self.allocator, owned);
        if (self.selection_anchor) |old| self.allocator.free(old);
        self.selection_anchor = anchor;
    }
    pub fn toggleSelectPath(self: *Ui, path: []const u8) !void {
        const key = selectionKey(path);
        for (self.selected_paths.items, 0..) |existing, i| {
            if (std.mem.eql(u8, existing, key)) {
                try self.setAnchor(key);
                self.allocator.free(self.selected_paths.orderedRemove(i));
                return;
            }
        }
        try self.addSelectedKey(key);
        try self.setAnchor(key);
    }
    pub fn selectRangeTo(self: *Ui, snapshot: Snapshot, visible_rows: []const usize, target_path: []const u8, additive: bool) !void {
        const target_key = selectionKey(target_path);
        const target_pos = for (visible_rows, 0..) |row_idx, pos| {
            if (std.mem.eql(u8, selectionKey(snapshot.rows[row_idx].entry.path), target_key)) break pos;
        } else return if (additive) self.addSelectedKey(target_key) else self.selectPath(target_path);
        const anchor_pos: ?usize = if (self.selection_anchor) |anchor| for (visible_rows, 0..) |row_idx, pos| {
            if (std.mem.eql(u8, selectionKey(snapshot.rows[row_idx].entry.path), anchor)) break pos;
        } else null else null;
        const start_pos = anchor_pos orelse {
            if (additive) {
                try self.addSelectedKey(target_key);
                try self.setAnchor(target_key);
                return;
            }
            return self.selectPath(target_path);
        };
        const lo = @min(start_pos, target_pos);
        const hi = @max(start_pos, target_pos);
        if (!additive) {
            for (self.selected_paths.items) |old| self.allocator.free(old);
            self.selected_paths.clearRetainingCapacity();
        }
        for (visible_rows[lo .. hi + 1]) |row_idx| {
            try self.addSelectedKey(selectionKey(snapshot.rows[row_idx].entry.path));
        }
    }
    pub fn pruneSelection(self: *Ui, rows: []const Row) void {
        var i: usize = 0;
        while (i < self.selected_paths.items.len) {
            if (findPath(rows, self.selected_paths.items[i]) != null) {
                i += 1;
            } else {
                self.allocator.free(self.selected_paths.orderedRemove(i));
            }
        }
        if (self.selection_anchor) |anchor| {
            if (findPath(rows, anchor) == null) {
                self.allocator.free(anchor);
                self.selection_anchor = null;
            }
        }
    }
    /// Queue a copy, preserving the first unconsumed action.
    pub fn queue(self: *Ui, intent: Intent) !void {
        if (self.pending != null) return error.IntentPending;
        self.pending = switch (intent) {
            .toggle => |value| .{ .toggle = .{ .paths = try dupePaths(self.allocator, value.paths), .enabled = value.enabled } },
            .delete => |paths| .{ .delete = try dupePaths(self.allocator, paths) },
            .refresh => .refresh,
            .list_view => |list| .{ .list_view = list },
            .back => .back,
        };
    }
    /// Transfer ownership. Call deinitIntent after processing, before Ui.deinit.
    pub fn takeIntent(self: *Ui) ?Intent {
        const value = self.pending;
        self.pending = null;
        return value;
    }
    pub fn deinitIntent(self: *Ui, intent: Intent) void {
        switch (intent) {
            .toggle => |value| freePaths(self.allocator, value.paths),
            .delete => |paths| freePaths(self.allocator, paths),
            else => {},
        }
    }
    pub fn clearIntent(self: *Ui) void {
        if (self.takeIntent()) |value| self.deinitIntent(value);
    }
    fn openInfo(self: *Ui, path: []const u8) !void {
        const next = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(next);
        if (!self.isSelected(path)) try self.selectPath(path);
        if (self.info_path) |old| self.allocator.free(old);
        self.info_path = next;
        self.info_open = true;
    }
    fn locate(self: *Ui, row: Row) !void {
        const next = try self.allocator.dupe(u8, row.entry.path);
        errdefer self.allocator.free(next);
        try self.selectPath(row.entry.path);
        if (self.locate_path) |old| self.allocator.free(old);
        self.locate_path = next;
        // Grid rows and scroll bounds are measured across successive frames.
        self.locate_settle = 2;
        self.kind = row.entry.kind;
        self.filter = if (row.entry.enabled) .enabled else .disabled;
        @memset(&self.search, 0);
        self.info_open = false;
    }
};

fn dupePaths(a: A, paths: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, paths.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |item| a.free(item);
        a.free(out);
    }
    for (paths, 0..) |path, i| {
        out[i] = try a.dupe(u8, path);
        filled += 1;
    }
    return out;
}
fn freePaths(a: A, paths: []const []const u8) void {
    for (paths) |item| a.free(item);
    a.free(paths);
}
const SelectionSummary = struct {
    total: usize = 0,
    mod_count: usize = 0,
    enabled_mod_count: usize = 0,
    disabled_mod_count: usize = 0,
    first_row: ?Row = null,
};
fn summarizeSelection(ui: *const Ui, rows: []const Row) SelectionSummary {
    var summary: SelectionSummary = .{};
    for (rows) |row| {
        if (!ui.isSelected(row.entry.path)) continue;
        if (summary.first_row == null) summary.first_row = row;
        summary.total += 1;
        if (row.entry.kind == .mod) {
            summary.mod_count += 1;
            if (row.entry.enabled) summary.enabled_mod_count += 1 else summary.disabled_mod_count += 1;
        }
    }
    return summary;
}
fn collectSelectedPaths(ui: *const Ui, a: A, rows: []const Row, mod_only: bool) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (rows) |row| {
        if (!ui.isSelected(row.entry.path)) continue;
        if (mod_only and row.entry.kind != .mod) continue;
        try list.append(a, row.entry.path);
    }
    return try list.toOwnedSlice(a);
}
fn selectionKey(path: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, path, ".jar.disabled")) path[0 .. path.len - ".disabled".len] else path;
}
fn samePath(path: ?[]const u8, other: []const u8) bool {
    return if (path) |value| std.mem.eql(u8, selectionKey(value), selectionKey(other)) else false;
}
fn findPath(rows: []const Row, path: ?[]const u8) ?Row {
    for (rows) |row| if (samePath(path, row.entry.path)) return row;
    return null;
}
fn containsInsensitive(value: []const u8, needle: []const u8) bool {
    if (needle.len > value.len) return false;
    for (0..value.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(value[i..][0..needle.len], needle)) return true;
    }
    return false;
}
fn matches(ui: *const Ui, row: Row) bool {
    const entry = row.entry;
    if (entry.kind != ui.kind) return false;
    if (ui.filter == .enabled and !entry.enabled or ui.filter == .disabled and entry.enabled) return false;
    const query = std.mem.trim(u8, std.mem.sliceTo(&ui.search, 0), " \t\r\n");
    if (containsInsensitive(entry.name, query) or containsInsensitive(entry.path, query)) return true;
    for (entry.mod_ids) |id| if (containsInsensitive(id, query)) return true;
    return false;
}
fn lessThan(sort: Sort, lhs: Row, rhs: Row) bool {
    const a = lhs.entry;
    const b = rhs.entry;
    if (sort == .newest or sort == .oldest) {
        if (a.mtime_ms != b.mtime_ms) return if (sort == .newest) a.mtime_ms > b.mtime_ms else a.mtime_ms < b.mtime_ms;
    }
    const order = std.ascii.orderIgnoreCase(a.name, b.name);
    if (order != .eq) return if (sort == .name_descending) order == .gt else order == .lt;
    return std.mem.order(u8, a.path, b.path) == .lt;
}
fn dependencyTarget(rows: []const Row, id: []const u8) ?Row {
    for (rows) |row| {
        if (row.entry.kind != .mod) continue;
        for (row.entry.mod_ids) |mod_id| if (std.mem.eql(u8, mod_id, id)) return row;
    }
    return null;
}
fn kindTitle(kind: local.Kind) []const u8 {
    return switch (kind) {
        .mod => i18n.t().mods.kind_mod,
        .resourcepack => i18n.t().mods.kind_resourcepack,
        .shader => i18n.t().mods.kind_shader,
    };
}

fn modsErrorText(err: anyerror) []const u8 {
    return switch (err) {
        error.ContentControlsLocked => i18n.t().mods.err_controls_locked,
        error.IntentPending => i18n.t().mods.err_intent_pending,
        error.HomepageOpenFailed => i18n.t().mods.err_homepage_open_failed,
        error.NoSelectedInstance => i18n.t().mods.err_no_selected_instance,
        else => error_text.common(err) orelse error_text.formatFallback(dvui.currentWindow().arena(), err),
    };
}
const frameFmt = components.fmt;
fn caption(src: std.builtin.SourceLocation, value: []const u8, font: dvui.Font, rect: ?R) void {
    const width = if (rect) |r| r.w else dvui.parentGet().data().contentRect().w;
    dvui.labelNoFmt(src, components.ellipsize(value, font, @max(0, width)), .{}, .{
        .rect = rect,
        .font = font,
        .expand = if (rect == null) .horizontal else .none,
        .max_size_content = .width(0),
        .color_text = .{ .color = theme.colors.muted },
        .padding = .all(0),
        .margin = .all(0),
        .background = false,
    });
}

/// Draw only the main body; the app owns the instance sidebar and routing.
pub fn draw(ui: *Ui, snapshot: Snapshot) void {
    const root = dvui.box(@src(), .{}, .{ .tag = "mods-page", .expand = .both, .max_size_content = .width(0), .padding = .all(0), .margin = .all(0), .background = false });
    defer root.deinit();
    {
        const header = dvui.box(@src(), .{}, .{ .tag = "mods-header", .expand = .horizontal, .max_size_content = .width(0), .padding = .all(0), .margin = .{ .h = if (dvui.windowRect().h < style.layout.compact_height) theme.spacing.row_gap else theme.spacing.page_title_gap }, .background = false });
        defer header.deinit();
        components.title(@src(), snapshot.title orelse kindTitle(ui.kind));
        if (snapshot.subtitle) |value| {
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.detail_gap) });
            components.hint(@src(), value);
        }
    }
    if (!snapshot.busy) {
        ui.pruneSelection(snapshot.rows);
        if (ui.filter_after_toggle) |filter| {
            if (snapshot.failure == null) ui.filter = filter;
            ui.filter_after_toggle = null;
        }
    }
    drawSearch(ui);
    drawToolbar(ui);
    // Reserve the footer before the scrolling rows consume remaining height.
    drawFooter(ui, snapshot);
    const scroll = components.scrollBody(@src());
    defer scroll.deinit();
    if (components.shouldAlert(snapshot.failure, &ui.alerted_snapshot_failure)) |err| components.alert(@src(), i18n.t().mods.load_failed_title, modsErrorText(err));
    if (components.shouldAlert(ui.failure, &ui.alerted_failure)) |err| components.alert(@src(), i18n.t().mods.op_failed_title, modsErrorText(err));
    if (snapshot.recovery_required) components.text(@src(), i18n.t().mods.recovery_required_warn, theme.colors.warning);
    if (snapshot.truncated) components.text(@src(), i18n.t().mods.truncated_warn, theme.colors.warning);
    const rows = ui.derived.get(ui, snapshot) catch |err| {
        ui.failure = err;
        return;
    };
    if (rows.len == 0 and !snapshot.busy and snapshot.failure == null and !snapshot.truncated) components.emptyState(@src(), if (snapshot.rows.len == 0) i18n.t().mods.empty_local else i18n.t().mods.empty_filtered);
    if (ui.list) {
        for (rows) |index| drawCard(ui, snapshot, rows, snapshot.rows[index], dvui.parentGet().data().contentRect().w, true);
    } else {
        var grid = card_grid.init(@src(), rows.len, .{ .min_width = 280, .max_columns = 3, .row_height = 128, .tag = "mods-card-grid" });
        defer grid.deinit();
        for (rows, 0..) |index, i| {
            const row = snapshot.rows[index];
            const cell = grid.cell(@src(), i, selectionKey(row.entry.path));
            drawCard(ui, snapshot, rows, row, grid.cardWidth(i), false);
            cell.deinit();
        }
    }
    if (!ui.info_open and !ui.updates.open and !ui.confirm_delete_open and ui.selected_paths.items.len > 0) {
        for (dvui.events()) |*event| {
            if (event.handled) continue;
            if (event.evt == .key and event.evt.key.action == .down and event.evt.key.code == .escape) {
                event.handle(@src(), root.data());
                ui.clearSelection();
                break;
            }
        }
    }
}
fn drawSearch(ui: *Ui) void {
    const compact = dvui.windowRect().h < style.layout.compact_height;
    const font = theme.bodyFont();
    const height = if (compact) style.sizing.compact_icon_button else style.sizing.control_height;
    const inset_y = @max(0, (height - 2 - font.textHeight()) / 2);
    var input: dvui.TextEntryWidget = undefined;
    input.init(@src(), .{ .text = .{ .buffer = &ui.search } }, theme.controlOptions(font.textHeight()).override(.{
        .tag = "mods-search",
        .label = .{ .text = i18n.t().mods.search_label },
        .expand = .horizontal,
        .max_size_content = .width(0),
        .min_size_content = .height(@max(0, height - 2 * (inset_y + 1))),
        .padding = .{ .x = 16, .w = 16, .y = inset_y, .h = inset_y },
        .margin = .{ .h = style.spacing.row_gap },
        .background = false,
        .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_border = .{ .color = dvui.Color.transparent },
    }));
    input.processEvents();
    theme.drawEntry(&input, true);
    const placeholder = components.EntryPlaceholder.capture(&input, false);
    theme.deinitEntry(&input);
    placeholder.draw(@src(), i18n.t().mods.search_placeholder);
}
fn drawToolbar(ui: *Ui) void {
    const width = dvui.parentGet().data().contentRect().w;
    const narrow = width < 650;
    const compact = dvui.windowRect().h < style.layout.compact_height;
    const height = if (compact) style.sizing.compact_icon_button else style.sizing.control_height;
    var sort_index: usize = @backingInt(ui.sort);
    const track = dvui.box(@src(), .{ .dir = if (narrow) .vertical else .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = .all(0), .margin = .{ .h = if (compact) 8 else style.spacing.card_gap }, .background = false });
    defer track.deinit();
    const filters = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = .all(0), .margin = .{ .h = if (narrow) 8 else 0 }, .background = false });
    for ([_][]const u8{ i18n.t().mods.filter_all, i18n.t().mods.filter_enabled, i18n.t().mods.filter_disabled }, 0..) |label, i| {
        const item = dvui.box(@src(), .{}, .{ .id_extra = i, .expand = if (narrow) .horizontal else .none, .padding = .all(0), .margin = .{ .w = if (i < 2) 8 else 0 }, .background = false });
        defer item.deinit();
        const value: Filter = @fromBackingInt(@intCast(i));
        if (components.tabButton(@src(), label, .{
            .tag = frameFmt("mods-filter-{d}", .{i}),
            .selected = ui.filter == value,
            .expand = narrow,
            .height = height,
            .min_width = if (narrow) 0 else 104,
            .padding_x = 16,
            .center_label = true,
        })) ui.filter = value;
    }
    filters.deinit();
    const controls = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = if (narrow) .horizontal else .none, .gravity_x = if (narrow) 0 else 1, .padding = .all(0), .margin = .all(0), .background = false });
    defer controls.deinit();
    const sort_geometry = theme.controlGeometry(theme.bodyFont().lineHeight(), height, 0, 16, 1);
    const sort_items = [_][]const u8{ i18n.t().mods.sort_name_asc, i18n.t().mods.sort_name_desc, i18n.t().mods.sort_mtime_newest, i18n.t().mods.sort_mtime_oldest };
    _ = components.standaloneDropdown(@src(), i18n.t().mods.sort_label, &sort_items, .{ .choice = &sort_index }, .{}, .{ .tag = "mods-sort", .expand = if (narrow) .horizontal else .none, .min_size_content = .{ .w = if (narrow) 0 else 180, .h = height }, .max_size_content = .width(if (narrow) 0 else 180), .padding = sort_geometry.padding, .margin = .{ .w = 8 } });
    if (components.iconButton(@src(), i18n.t().mods.view_grid, dvui.entypo.grid, .{ .standalone = true, .selected = !ui.list, .size = height, .tag = "mods-grid" })) ui.queue(.{ .list_view = false }) catch |err| {
        ui.failure = err;
    };
    if (components.iconButton(@src(), i18n.t().mods.view_list, dvui.entypo.list, .{ .standalone = true, .selected = ui.list, .size = height, .tag = "mods-list" })) ui.queue(.{ .list_view = true }) catch |err| {
        ui.failure = err;
    };
    ui.sort = @fromBackingInt(@intCast(sort_index));
}
fn drawFooter(ui: *Ui, snapshot: Snapshot) void {
    const compact = dvui.windowRect().h < style.layout.compact_height;
    const footer = dvui.box(@src(), .{}, .{ .expand = .horizontal, .gravity_y = 1, .padding = .{ .y = if (compact) 8 else style.spacing.footer_gap }, .margin = .all(0), .background = false });
    defer footer.deinit();
    const gap = theme.spacing.action_gap;
    const narrow = dvui.parentGet().data().contentRect().w < 640;
    const actions = dvui.box(@src(), .{ .dir = if (narrow) .vertical else .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = .all(0), .margin = .all(0), .background = false });
    defer actions.deinit();
    const available = actions.data().contentRect().w;
    const left = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = .all(0), .margin = .{ .h = if (narrow) gap else 0, .w = if (narrow) 0 else gap }, .background = false });
    const summary = summarizeSelection(ui, snapshot.rows);
    const modal_open = ui.info_open or ui.updates.open or ui.confirm_delete_open;
    const allowed = snapshot.can_mutate and !snapshot.busy and !snapshot.recovery_required and ui.pending == null and !modal_open;
    const has_selection = summary.total > 0;
    const can_toggle = summary.mod_count > 0;
    const target_enabled = summary.enabled_mod_count == 0;
    const toggle_base = if (can_toggle and target_enabled) i18n.t().mods.action_enable else i18n.t().mods.action_disable;
    const toggle_label = if (can_toggle)
        i18n.fmt(i18n.t().mods.action_count_fmt, .{ .label = toggle_base, .count = summary.mod_count })
    else
        toggle_base;
    const toggle_hint: ?[]const u8 = if (!has_selection)
        i18n.t().mods.hint_select_first
    else if (!can_toggle)
        i18n.t().mods.hint_mod_only
    else if (snapshot.recovery_required)
        i18n.t().mods.hint_recovery_required
    else if (!snapshot.can_mutate)
        i18n.t().mods.hint_cannot_mutate
    else
        null;
    const delete_label = if (has_selection)
        i18n.fmt(i18n.t().mods.action_count_fmt, .{ .label = i18n.t().common.delete, .count = summary.total })
    else
        i18n.t().common.delete;
    const delete_hint: ?[]const u8 = if (!has_selection)
        i18n.t().mods.hint_select_first
    else if (snapshot.recovery_required)
        i18n.t().mods.hint_recovery_required
    else if (!snapshot.can_mutate)
        i18n.t().mods.hint_cannot_mutate
    else
        null;
    const width = if (narrow) @max(0, (available - 3 * gap) / 4) else @min(theme.footerButtonWidth(available), 124);
    if (components.button(@src(), toggle_label, .{ .enabled = allowed and can_toggle, .primary = allowed and can_toggle, .placement = .footer, .standalone = true, .min_width = width, .tooltip = toggle_hint, .tag = "mods-toggle" })) {
        const paths = collectSelectedPaths(ui, dvui.currentWindow().arena(), snapshot.rows, true) catch |err| {
            ui.failure = err;
            return;
        };
        if (paths.len > 0) ui.queue(.{ .toggle = .{ .paths = paths, .enabled = target_enabled } }) catch |err| {
            ui.failure = err;
        };
    }
    _ = dvui.spacer(@src(), .{ .min_size_content = .width(gap) });
    if (components.button(@src(), delete_label, .{ .enabled = allowed and has_selection, .destructive = true, .placement = .footer, .standalone = true, .min_width = width, .tooltip = delete_hint, .tag = "mods-delete" })) {
        ui.confirm_delete_open = true;
    }
    _ = dvui.spacer(@src(), .{ .min_size_content = .width(gap) });
    if (components.button(@src(), i18n.t().mods.refresh, .{ .enabled = !snapshot.busy and ui.pending == null and !modal_open, .placement = .footer, .standalone = true, .min_width = width, .tag = "mods-refresh" })) ui.queue(.refresh) catch |err| {
        ui.failure = err;
    };
    _ = dvui.spacer(@src(), .{ .min_size_content = .width(gap) });
    const update_label: []const u8 = if (ui.updates_checking)
        i18n.t().mods.checking_updates
    else if (ui.updates_available_count > 0)
        i18n.fmt(i18n.t().mods.updates_available_fmt, .{ .count = ui.updates_available_count })
    else
        i18n.t().mods.check_updates;
    if (components.button(@src(), update_label, .{
        .enabled = !snapshot.busy and ui.pending == null and !modal_open,
        .primary = ui.updates_available_count > 0 and !ui.updates_checking,
        .placement = .footer,
        .standalone = true,
        .min_width = width,
        .tag = "mods-check-updates",
    })) {
        ui.updates.open = true;
        ui.updates_check_requested = true;
    }
    left.deinit();
    if (components.button(@src(), switch (ui.kind) {
        .mod => i18n.t().mods.get_mod,
        .resourcepack => i18n.t().mods.get_resourcepack,
        .shader => i18n.t().mods.get_shader,
    }, .{ .enabled = snapshot.can_mutate and !snapshot.busy and !modal_open, .primary = true, .placement = .footer, .standalone = true, .gravity_x = if (narrow) 0 else 1, .min_width = if (narrow) available else width, .tag = "mods-download" })) ui.acquisition.open();
}
fn drawCard(ui: *Ui, snapshot: Snapshot, visible_rows: []const usize, row: Row, width: f32, list: bool) void {
    const entry = row.entry;
    const selected = ui.isSelected(entry.path);
    const height: f32 = if (list) 56 else 128;
    const inset_x: f32 = @min(23, @max(0, (width - 26) / 2));
    const inset_y: f32 = if (list) 0 else 20;
    const content_width = @max(0, width - 2 * (inset_x + 1));
    const content_height = height - 2 * (inset_y + 1);
    var card: dvui.ButtonWidget = undefined;
    card.init(@src(), .{ .draw_focus = false }, .{
        .id_extra = @truncate(std.hash.Wyhash.hash(0, selectionKey(entry.path))),
        .tag = frameFmt("mods-row-{s}", .{entry.path}),
        .label = .{ .text = entry.name },
        .expand = .horizontal,
        .min_size_content = .{ .w = content_width, .h = content_height },
        .max_size_content = .{ .w = content_width, .h = content_height },
        .padding = .{ .x = inset_x, .w = inset_x, .y = inset_y, .h = inset_y },
        .margin = .{ .h = if (list) 8 else 0 },
        .border = .all(1),
        .corners = .all(if (list) theme.controlRadius() else theme.cardRadius()),
        .color_border = .{ .color = if (selected) theme.colors.accent else theme.colors.outline },
        .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_fill_hover = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_fill_press = .{ .color = theme.panelColor(theme.colors.surface) },
    });
    defer card.deinit();
    const visible = !card.data().borderRectScale().r.intersect(dvui.clipGet()).empty();
    if (card.data().accesskit_node()) |node| dvui.AccessKit.nodeSetSelected(node, selected);
    // Keep each fixed-size card registered for layout, keyboard navigation and locate.
    // Offscreen artwork must not evict visible icons from the bounded decode cache.
    if (visible or card.focused()) {
        card.processHover();
        theme.buttonBackground(&card, .{ .material = true });
        if (selected or card.hovered() or card.focused()) {
            if (infoButton(ui, .{ .x = @max(0, content_width - 24), .y = if (list) (content_height - 24) / 2 else content_height - 24, .w = 24, .h = 24 }, entry.path)) ui.openInfo(entry.path) catch |err| {
                ui.failure = err;
            };
        }
        const title_font = theme.fontSized(18);
        var buffer: [16]u8 = undefined;
        const date = local_time.format(&buffer, entry.mtime_ms) orelse i18n.t().mods.unknown;
        if (list) {
            localIcon(ui, entry.icon_png, 32, .{ .y = (content_height - 32) / 2, .w = 32, .h = 32 }, entry.enabled);
            const usable = @max(0, content_width - 32 - 44);
            const title_w = usable * 0.44;
            const version_w = usable * 0.24;
            rowLabel(@src(), entry.name, title_font, .{ .x = 44, .y = 0, .w = @max(0, title_w - 8), .h = content_height }, theme.colors.foreground);
            versionCaption(@src(), entry.version orelse i18n.t().mods.version_unknown, entry.enabled, .{ .x = 44 + title_w, .w = @max(0, version_w - 8), .h = content_height });
            rowLabel(@src(), date, theme.fontSized(14), .{ .x = 44 + title_w + version_w, .w = usable - title_w - version_w, .h = content_height }, theme.colors.muted);
        } else {
            localIcon(ui, entry.icon_png, 48, .{ .w = 48, .h = 48 }, entry.enabled);
            rowLabel(@src(), entry.name, title_font, .{ .x = 64, .w = @max(0, content_width - 64), .h = 28 }, theme.colors.foreground);
            versionCaption(@src(), entry.version orelse i18n.t().mods.version_unknown, entry.enabled, .{ .x = 64, .y = 36, .w = @max(0, content_width - 64), .h = 24 });
            caption(@src(), date, theme.fontSized(14), .{ .y = 64, .w = @max(0, content_width - 32), .h = 20 });
        }
    }
    // Capture modifier keys from the triggering mouse release before ButtonWidget consumes it.
    var click_mod = dvui.currentWindow().modifiers;
    for (dvui.events()) |*event| {
        if (event.handled) continue;
        if (event.evt == .mouse and event.evt.mouse.action == .release and event.evt.mouse.button == .left) {
            if (dvui.eventMatch(event, .{ .id = card.data().id, .r = card.data().borderRectScale().r })) {
                click_mod = event.evt.mouse.mod;
                break;
            }
        }
    }
    // Children receive events first so clicking info never also selects/toggles the card.
    card.processEvents();
    if (card.focused()) theme.surface.outline(card.data(), 1, .{ .color = card.data().options.themeGet().focus });
    if (card.clicked()) {
        const ctrl = click_mod.control() or click_mod.command();
        const shift = click_mod.shift();
        const result = if (shift)
            ui.selectRangeTo(snapshot, visible_rows, entry.path, ctrl)
        else if (ctrl)
            ui.toggleSelectPath(entry.path)
        else
            ui.selectPath(entry.path);
        result catch |err| {
            ui.failure = err;
        };
    }
    if (samePath(ui.locate_path, entry.path)) {
        if (ui.locate_settle > 0) {
            ui.locate_settle -= 1;
            dvui.refresh(null, @src(), card.data().id);
        } else {
            var target = card.data().borderRectScale().r;
            // A tall card must reveal its heading in a short viewport.
            if (dvui.ScrollContainerWidget.current()) |scroll| target.h = @min(target.h, scroll.data().contentRectScale().r.h);
            dvui.scrollTo(.{ .screen_rect = target, .over_scroll = true });
            ui.allocator.free(ui.locate_path.?);
            ui.locate_path = null;
        }
    }
    if (visible) components.tooltip(@src(), card.data().id, card.data().borderRectScale().r, frameFmt("{s}\n{s}{s}", .{ entry.name, entry.path, if (entry.parse_failure != null) i18n.t().mods.metadata_parse_failed_suffix else "" }));
}
fn versionCaption(src: std.builtin.SourceLocation, value: []const u8, enabled: bool, rect: R) void {
    if (enabled) return rowLabel(src, value, theme.bodyFont(), rect, theme.colors.muted);
    const line = dvui.box(src, .{ .dir = .horizontal }, .{ .rect = rect, .padding = .all(0), .margin = .all(0), .background = false });
    defer line.deinit();
    dvui.labelNoFmt(@src(), components.ellipsize(value, theme.bodyFont(), @max(0, rect.w - 64)), .{}, .{ .font = theme.bodyFont(), .gravity_y = 0.5, .padding = .all(0), .margin = .{ .w = 8 }, .color_text = .{ .color = theme.colors.muted } });
    dvui.labelNoFmt(@src(), i18n.t().mods.disabled_badge, .{}, .{ .font = theme.fontSized(14), .gravity_y = 0.5, .padding = .all(0), .margin = .all(0), .color_text = .{ .color = theme.colors.muted } });
}
fn rowLabel(src: std.builtin.SourceLocation, value: []const u8, font: dvui.Font, rect: R, color: dvui.Color) void {
    dvui.labelNoFmt(src, components.ellipsize(value, font, rect.w), .{ .align_y = 0.5 }, .{ .rect = rect, .font = font, .padding = .all(0), .margin = .all(0), .background = false, .color_text = .{ .color = color }, .role = .none });
}
fn infoButton(ui: *Ui, rect: R, path: []const u8) bool {
    var button: dvui.ButtonWidget = undefined;
    button.init(@src(), .{ .draw_focus = false }, .{ .rect = rect, .tag = frameFmt("mods-info-{s}", .{path}), .label = .{ .text = i18n.t().mods.view_info }, .min_size_content = .all(24), .max_size_content = .size(.all(24)), .padding = .all(0), .margin = .all(0), .border = .all(0), .background = false, .color_text = .{ .color = theme.colors.accent } });
    defer button.deinit();
    button.processEvents();
    dvui.icon(@src(), i18n.t().mods.view_info, dvui.entypo.info_with_circle, .{}, .{ .min_size_content = .all(24), .max_size_content = .size(.all(24)), .padding = .all(0), .margin = .all(0), .role = .none, .color_text = .{ .color = theme.colors.accent } });
    if (button.focused()) {
        theme.surface.outline(button.data(), 1, .{ .color = button.data().options.themeGet().focus });
        // Keep the pure icon visible when keyboard focus moves from the card.
        if (!ui.isSelected(path)) ui.selectPath(path) catch |err| {
            ui.failure = err;
        };
    }
    return button.clicked();
}

fn legitimateHomepage(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) return false;
    if (uri.host == null or uri.host.?.isEmpty() or uri.user != null or uri.password != null) return false;
    for (url) |byte| if (byte <= 32 or byte == 127) return false;
    return true;
}
fn localIcon(ui: *Ui, bytes: ?[]const u8, size: f32, rect: ?R, enabled: bool) void {
    const bitmap = if (ui.acquisition.icons) |*cache| if (bytes) |png| (if (enabled) cache.local(png) else cache.localDisabled(png)) else null else null;
    if (!enabled and bitmap == null) {
        dvui.icon(@src(), i18n.t().mods.mod_icon, dvui.entypo.archive, .{}, .{ .rect = rect, .min_size_content = .all(size), .max_size_content = .size(.all(size)), .padding = .all(0), .margin = .all(0), .color_text = .{ .color = theme.colors.muted } });
    } else @import("resource_icons.zig").draw(@src(), bitmap, size, rect);
}
fn drawDeleteDialog(ui: *Ui, snapshot: Snapshot) void {
    const summary = summarizeSelection(ui, snapshot.rows);
    if (summary.total == 0) {
        ui.confirm_delete_open = false;
        return;
    }
    const modal = components.modalWithClose(@src(), i18n.t().mods.delete_modal_title, 220, &ui.confirm_delete_open);
    defer modal.deinit();
    if (!ui.confirm_delete_open) return;
    const allowed = snapshot.can_mutate and !snapshot.busy and !snapshot.recovery_required and ui.pending == null;
    const actions = components.modalActions(@src(), 2);
    const cancel = actions.action(@src(), 0, i18n.t().common.cancel, .{ .tag = "mods-delete-cancel" });
    const confirm = actions.action(@src(), 1, i18n.t().common.delete, .{ .enabled = allowed, .primary = true, .destructive = true, .tag = "mods-delete-confirm" });
    actions.deinit();
    const message = if (summary.total == 1)
        i18n.fmt(i18n.t().mods.delete_confirm_single_fmt, .{ .name = summary.first_row.?.entry.name })
    else
        i18n.fmt(i18n.t().mods.delete_confirm_multi_fmt, .{ .count = summary.total, .kind = kindTitle(ui.kind) });
    components.text(@src(), message, theme.colors.foreground);
    if (cancel) {
        ui.confirm_delete_open = false;
    } else if (confirm) {
        const paths = collectSelectedPaths(ui, dvui.currentWindow().arena(), snapshot.rows, false) catch |err| {
            ui.failure = err;
            return;
        };
        if (paths.len > 0) ui.queue(.{ .delete = paths }) catch |err| {
            ui.failure = err;
            return;
        };
        ui.confirm_delete_open = false;
    }
}
pub fn drawDialogs(ui: *Ui, snapshot: Snapshot) void {
    if (ui.confirm_delete_open) {
        drawDeleteDialog(ui, snapshot);
        return;
    }
    if (!ui.info_open) return;
    const row = findPath(snapshot.rows, ui.info_path) orelse {
        ui.info_open = false;
        return;
    };
    const entry = row.entry;
    const compact = dvui.windowRect().h < style.layout.compact_height;
    const modal = components.modalWithClose(@src(), i18n.fmt(i18n.t().mods.info_title_fmt, .{ .kind = kindTitle(entry.kind) }), 512, &ui.info_open);
    defer modal.deinit();
    {
        const actions = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 1, .padding = .{ .y = 16 }, .margin = .all(0), .background = false });
        defer actions.deinit();
        const homepage = if (entry.homepage) |url| if (legitimateHomepage(url)) url else null else null;
        if (!@import("resource_links.zig").draw(entry.name, homepage, null, "mods")) ui.failure = error.HomepageOpenFailed;
        if (components.button(@src(), i18n.t().common.close, .{ .primary = true, .placement = .footer, .gravity_x = 1, .min_width = 124, .tag = "mods-info-close" })) ui.info_open = false;
    }
    {
        const heading = dvui.box(@src(), .{}, .{ .expand = .horizontal, .min_size_content = .height(64), .max_size_content = .height(64), .padding = .all(0), .margin = .{ .h = if (compact) 16 else 40 }, .background = false });
        defer heading.deinit();
        localIcon(ui, entry.icon_png, 64, .{ .x = 0, .y = 0, .w = 64, .h = 64 }, true);
        const width = @max(0, heading.data().contentRect().w - 88);
        dvui.labelNoFmt(@src(), components.ellipsize(entry.name, theme.headingFont(), width), .{}, .{ .rect = .{ .x = 88, .y = 4, .w = width, .h = 28 }, .font = theme.headingFont(), .color_text = .{ .color = theme.colors.foreground }, .padding = .all(0), .margin = .all(0), .background = false });
        dvui.labelNoFmt(@src(), components.ellipsize(entry.version orelse i18n.t().mods.version_unknown, theme.bodyFont(), width), .{}, .{ .rect = .{ .x = 88, .y = 40, .w = width, .h = 24 }, .font = theme.bodyFont(), .color_text = .{ .color = theme.colors.muted }, .padding = .all(0), .margin = .all(0), .background = false });
    }
    dvui.labelNoFmt(@src(), i18n.t().mods.dependencies_heading, .{}, .{ .font = theme.headingFont(), .min_size_content = .height(24), .expand = .horizontal, .padding = .all(0), .margin = .{ .h = if (compact) 8 else 16 }, .background = false, .color_text = .{ .color = theme.colors.foreground } });
    const dependencies_frame = theme.panel(@src(), .{}, .{ .expand = .both, .max_size_content = .width(0), .padding = .{ .x = 8, .w = 8, .y = 4, .h = 4 }, .margin = .{ .h = if (compact) 8 else 24 }, .border = .all(1), .corners = .all(theme.cardRadius()), .background = true, .color_fill = .{ .color = theme.colors.inset }, .color_border = .{ .color = theme.colors.outline } });
    defer dependencies_frame.deinit();
    const dependencies = components.scrollArea(@src(), .{ .horizontal = .none }, .{ .expand = .both, .max_size_content = .width(0), .padding = .all(0), .margin = .all(0), .border = .all(0), .background = false, .tag = "mods-dependencies" });
    defer dependencies.deinit();
    if (entry.dependencies.len == 0) components.hint(@src(), if (entry.parse_failure != null) i18n.t().mods.deps_unreadable else i18n.t().mods.deps_none);
    for (entry.dependencies, 0..) |dependency, i| {
        const target = dependencyTarget(snapshot.rows, dependency.id);
        const name = if (target) |match| match.entry.name else if (std.mem.eql(u8, dependency.id, "fabricloader")) "Fabric Loader" else if (std.mem.eql(u8, dependency.id, "minecraft")) "Minecraft" else dependency.id;
        const version = if (target) |match| match.entry.version orelse dependency.version orelse i18n.t().mods.any_version else dependency.version orelse i18n.t().mods.any_version;
        var track: dvui.ButtonWidget = undefined;
        track.init(@src(), .{ .draw_focus = target != null }, .{ .id_extra = i, .tag = frameFmt("mods-dependency-{d}", .{i}), .label = .{ .text = frameFmt("{s}{s}", .{ if (target != null) i18n.t().mods.locate_prefix else "", name }) }, .role = if (target != null) .button else .none, .tab_index = if (target != null) null else 0, .expand = .horizontal, .min_size_content = .height(56), .max_size_content = .width(0), .padding = .{ .x = 12, .w = 4 }, .margin = .all(0), .border = .all(0), .corners = .all(theme.controlRadius()), .background = true, .color_fill = .{ .color = theme.style.colors.transparent }, .color_fill_hover = .{ .color = if (target != null) theme.colors.selected_surface else theme.style.colors.transparent }, .color_fill_press = .{ .color = if (target != null) theme.colors.pressed_surface else theme.style.colors.transparent } });
        defer track.deinit();
        if (target != null) {
            track.processHover();
        }
        theme.surface.buttonBackground(&track);
        const width = track.data().contentRect().w;
        const arrow_x = @max(0, width - 48);
        const version_width = @min(192, @max(0, width * 0.36));
        const version_x = @max(0, arrow_x - 20 - version_width);
        const name_width = @max(0, version_x - 16);
        const display_name = frameFmt("{s}{s}", .{ name, if (dependency.optional) i18n.t().mods.optional_suffix else "" });
        const name_font = theme.bodyFont();
        const version_font = theme.captionFont();
        dvui.labelNoFmt(@src(), components.ellipsize(display_name, name_font, name_width), .{}, .{ .rect = .{ .x = 0, .y = (56 - name_font.textHeight()) / 2, .w = name_width, .h = name_font.textHeight() }, .font = name_font, .padding = .all(0), .margin = .all(0), .background = false, .color_text = .{ .color = theme.colors.foreground } });
        dvui.labelNoFmt(@src(), components.ellipsize(version, version_font, version_width), .{}, .{ .rect = .{ .x = version_x, .y = (56 - version_font.textHeight()) / 2, .w = version_width, .h = version_font.textHeight() }, .font = version_font, .padding = .all(0), .margin = .all(0), .background = false, .color_text = .{ .color = theme.colors.muted } });
        if (target) |match| {
            const arrow = dvui.box(@src(), .{}, .{ .rect = .{ .x = arrow_x, .y = 4, .w = 48, .h = 48 }, .padding = .all(0), .margin = .all(0), .border = .all(0), .corners = .all(theme.controlRadius()), .background = false, .color_border = .{ .color = if (track.hovered() or track.focused()) theme.colors.accent else theme.colors.outline } });
            if (components.iconButton(@src(), i18n.t().mods.locate_mod, dvui.entypo.chevron_small_right, .{ .size = 48, .selected = true, .tag = frameFmt("mods-dependency-arrow-{d}", .{i}) })) ui.locate(match) catch |err| {
                ui.failure = err;
            };
            arrow.deinit();
            track.processEvents();
            if (track.clicked()) ui.locate(match) catch |err| {
                ui.failure = err;
            };
        }
        if (i + 1 < entry.dependencies.len) {
            const divider = dvui.box(@src(), .{}, .{ .rect = .{ .x = 0, .y = 55, .w = @max(0, width - 8), .h = 1 }, .padding = .all(0), .margin = .all(0), .background = true, .color_fill = .{ .color = theme.colors.outline }, .role = .none });
            divider.deinit();
        }
        components.tooltip(@src(), track.data().id, track.data().borderRectScale().r, i18n.fmt(i18n.t().mods.requires_fmt, .{ .name = name, .version = dependency.version orelse i18n.t().mods.any_version }));
    }
}

test "mods view owns selected and transferred intent paths" {
    var ui = try Ui.init(std.testing.allocator);
    defer ui.deinit();
    var path = [_]u8{ 'a', '.', 'j', 'a', 'r' };
    try ui.selectPath(&path);
    try ui.queue(.{ .toggle = .{ .paths = &.{&path}, .enabled = false } });
    path[0] = 'b';
    try std.testing.expect(ui.isSelected("a.jar"));
    try std.testing.expectEqual(@as(usize, 1), ui.selected_paths.items.len);
    try std.testing.expectError(error.IntentPending, ui.queue(.refresh));
    const intent = ui.takeIntent().?;
    defer ui.deinitIntent(intent);
    try std.testing.expect(ui.pending == null);
    try std.testing.expectEqual(@as(usize, 1), intent.toggle.paths.len);
    try std.testing.expectEqualStrings("a.jar", intent.toggle.paths[0]);
    try ui.queue(.{ .delete = &.{&path} });
    path[0] = 'c';
    const del = ui.takeIntent().?;
    defer ui.deinitIntent(del);
    try std.testing.expectEqual(@as(usize, 1), del.delete.len);
    try std.testing.expectEqualStrings("b.jar", del.delete[0]);
}
test "mods view multi-selection supports ctrl toggle shift range and pruning" {
    var ui = try Ui.init(std.testing.allocator);
    defer ui.deinit();
    const a: local.Entry = .{ .path = "mods/a.jar", .physical_path = "mods/a.jar", .name = "Alpha", .enabled = true };
    const b: local.Entry = .{ .path = "mods/b.jar.disabled", .physical_path = "mods/b.jar.disabled", .name = "Beta", .enabled = false };
    const c: local.Entry = .{ .path = "mods/c.jar", .physical_path = "mods/c.jar", .name = "Gamma", .enabled = true };
    const d: local.Entry = .{ .path = "mods/d.jar", .physical_path = "mods/d.jar", .name = "Delta", .enabled = true };
    const rows = [_]Row{ .{ .entry = &a }, .{ .entry = &b }, .{ .entry = &c }, .{ .entry = &d } };
    const snapshot: Snapshot = .{ .rows = &rows, .inventory = .{ .source = 1, .revision = 1 } };
    const visible = try ui.derived.get(&ui, snapshot);
    // Name ascending: Alpha (0), Beta (1), Delta (3), Gamma (2)
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 3, 2 }, visible);

    // Plain click sets single selection and anchor.
    try ui.selectPath(a.path);
    try std.testing.expectEqual(@as(usize, 1), ui.selected_paths.items.len);
    try std.testing.expect(ui.isSelected(a.path));

    // Ctrl-click adds Gamma and moves anchor to Gamma.
    try ui.toggleSelectPath(c.path);
    try std.testing.expectEqual(@as(usize, 2), ui.selected_paths.items.len);
    try std.testing.expect(ui.isSelected(a.path) and ui.isSelected(c.path));

    // Shift-click on Beta selects contiguous visible range [Beta, Delta, Gamma].
    try ui.selectRangeTo(snapshot, visible, b.path, false);
    try std.testing.expectEqual(@as(usize, 3), ui.selected_paths.items.len);
    try std.testing.expect(!ui.isSelected(a.path));
    try std.testing.expect(ui.isSelected(b.path) and ui.isSelected(d.path) and ui.isSelected(c.path));
    const summary = summarizeSelection(&ui, snapshot.rows);
    try std.testing.expectEqual(@as(usize, 3), summary.total);
    try std.testing.expectEqual(@as(usize, 3), summary.mod_count);
    try std.testing.expectEqual(@as(usize, 2), summary.enabled_mod_count);
    try std.testing.expectEqual(@as(usize, 1), summary.disabled_mod_count);

    // Ctrl-click removes Delta.
    try ui.toggleSelectPath(d.path);
    try std.testing.expectEqual(@as(usize, 2), ui.selected_paths.items.len);
    try std.testing.expect(!ui.isSelected(d.path));

    // Pruning drops entries that are no longer present in snapshot.
    const remaining = [_]Row{.{ .entry = &b }};
    ui.pruneSelection(&remaining);
    try std.testing.expectEqual(@as(usize, 1), ui.selected_paths.items.len);
    try std.testing.expect(ui.isSelected(b.path));
    try std.testing.expect(!ui.isSelected(c.path));
}
test "mods view resolves dependency IDs rather than display names" {
    const first: local.Entry = .{ .path = "a.jar", .physical_path = "a.jar", .name = "sodium", .mod_ids = &.{"other"} };
    const second: local.Entry = .{ .path = "b.jar", .physical_path = "b.jar", .name = "Translated name", .mod_ids = &.{"sodium"} };
    const rows = [_]Row{ .{ .entry = &first }, .{ .entry = &second } };
    try std.testing.expectEqualStrings("b.jar", dependencyTarget(&rows, "sodium").?.entry.path);
    try std.testing.expect(dependencyTarget(&rows, "Translated name") == null);
}
test "mods derived rows reuse indices and invalidate in-place edits and query changes" {
    var ui = try Ui.init(std.testing.allocator);
    defer ui.deinit();
    var alpha: local.Entry = .{ .path = "a.jar", .physical_path = "a.jar", .name = "Alpha", .mtime_ms = 1 };
    const beta: local.Entry = .{ .path = "b.jar", .physical_path = "b.jar", .name = "Beta", .mtime_ms = 2 };
    const rows = [_]Row{ .{ .entry = &beta }, .{ .entry = &alpha } };
    var snapshot: Snapshot = .{ .rows = &rows, .inventory = .{ .source = 1, .revision = 1 } };
    try std.testing.expectEqualSlices(usize, &.{ 1, 0 }, try ui.derived.get(&ui, snapshot));
    const allocation = ui.derived.indices.ptr;
    for (0..100) |_| _ = try ui.derived.get(&ui, snapshot);
    try std.testing.expectEqual(@as(usize, 1), ui.derived.rebuilds);
    try std.testing.expect(allocation == ui.derived.indices.ptr);
    ui.sort = .newest;
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, try ui.derived.get(&ui, snapshot));
    ui.filter = .enabled;
    _ = try ui.derived.get(&ui, snapshot);
    alpha.enabled = false;
    snapshot.inventory.?.revision += 1;
    try std.testing.expectEqualSlices(usize, &.{0}, try ui.derived.get(&ui, snapshot));
    ui.filter = .all;
    @memcpy(ui.search[0..5], "ALPHA");
    try std.testing.expectEqualSlices(usize, &.{1}, try ui.derived.get(&ui, snapshot));
    ui.kind = .shader;
    try std.testing.expectEqual(@as(usize, 0), (try ui.derived.get(&ui, snapshot)).len);
    ui.kind = .mod;
    @memset(&ui.search, 0);
    // A new source may reuse the same revision and row count, with different order.
    const replacement = [_]Row{ .{ .entry = &alpha }, .{ .entry = &beta } };
    snapshot.rows = &replacement;
    snapshot.inventory.?.source = 2;
    try std.testing.expectEqualSlices(usize, &.{ 1, 0 }, try ui.derived.get(&ui, snapshot));
    // Managed state is read from the current frame, not retained in the cache.
    const before = ui.derived.rebuilds;
    _ = try ui.derived.get(&ui, snapshot);
    try std.testing.expectEqual(before, ui.derived.rebuilds);
    snapshot.rows = &.{};
    snapshot.inventory.?.revision += 1;
    _ = try ui.derived.get(&ui, snapshot);
    try std.testing.expectEqual(@as(usize, 0), ui.derived.indices.len);
}

test "mods derived rows failed growth cannot reuse stale cache and releases allocations" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    var ui = try Ui.init(failing.allocator());
    defer ui.deinit();
    const entry: local.Entry = .{ .path = "a.jar", .physical_path = "a.jar", .name = "Alpha" };
    const rows = [_]Row{ .{ .entry = &entry }, .{ .entry = &entry } };
    var snapshot: Snapshot = .{ .rows = rows[0..1], .inventory = .{ .source = 1, .revision = 1 } };
    _ = try ui.derived.get(&ui, snapshot);
    snapshot.rows = &rows;
    snapshot.inventory.?.revision += 1;
    try std.testing.expectError(error.OutOfMemory, ui.derived.get(&ui, snapshot));
    try std.testing.expect(ui.derived.version == null);
    // Returning to a smaller inventory must rebuild, even after the failed allocation.
    snapshot.rows = rows[0..1];
    try std.testing.expectEqualSlices(usize, &.{0}, try ui.derived.get(&ui, snapshot));
    try std.testing.expectEqual(@as(usize, 2), ui.derived.rebuilds);
    // Without a version contract even identical slice addresses must not hit cache.
    snapshot.inventory = null;
    _ = try ui.derived.get(&ui, snapshot);
    _ = try ui.derived.get(&ui, snapshot);
    try std.testing.expectEqual(@as(usize, 4), ui.derived.rebuilds);
}

test "mods view search state filter and deterministic sort" {
    var ui = try Ui.init(std.testing.allocator);
    defer ui.deinit();
    const a: local.Entry = .{ .path = "z.jar", .physical_path = "z.jar", .name = "Alpha", .mod_ids = &.{"real_id"}, .mtime_ms = 10 };
    const b: local.Entry = .{ .path = "a.jar", .physical_path = "a.jar", .name = "alpha", .enabled = false, .mtime_ms = 20 };
    @memcpy(ui.search[0..7], "REAL_ID");
    try std.testing.expect(matches(&ui, .{ .entry = &a }));
    try std.testing.expect(!matches(&ui, .{ .entry = &b }));
    ui.filter = .disabled;
    try std.testing.expect(!matches(&ui, .{ .entry = &a }));
    try std.testing.expect(lessThan(.newest, .{ .entry = &b }, .{ .entry = &a }));
    try std.testing.expect(lessThan(.name_ascending, .{ .entry = &b }, .{ .entry = &a }));
    try std.testing.expect(legitimateHomepage("https://example.org/project"));
    try std.testing.expect(!legitimateHomepage("file:///tmp/content"));
    try std.testing.expect(!legitimateHomepage("https://user:pass@example.org"));
}

test "mods view drawing declarations compile" {
    var ui = try Ui.init(std.testing.allocator);
    defer ui.deinit();
    // Analyze lazy drawing bodies without opening a native window in pure tests.
    var render = false;
    std.mem.doNotOptimizeAway(&render);
    if (render) {
        draw(&ui, .{});
        drawDialogs(&ui, .{});
    }
}

test "UI layout large mods lists only touch visible icons during resize and locate" {
    if (dvui.Backend.kind != .testing) return error.SkipZigTest;
    const Fixture = struct {
        var ui: Ui = undefined;
        var rows: [256]Row = undefined;
        fn frame() !dvui.App.Result {
            draw(&ui, .{ .rows = &rows, .inventory = .{ .source = 1, .revision = 1 } });
            return .ok;
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var entries: [256]local.Entry = undefined;
    for (&entries, &Fixture.rows, 0..) |*entry, *row, i| {
        const path = try std.fmt.allocPrint(a, "mod-{d:0>4}.jar", .{i});
        // Unique invalid artwork also exercises the cache's negative entries.
        entry.* = .{ .path = path, .physical_path = path, .name = path, .icon_png = path };
        row.* = .{ .entry = entry };
    }
    for ([_]bool{ true, false }) |list| {
        Fixture.ui = try Ui.init(std.testing.allocator);
        defer Fixture.ui.deinit();
        Fixture.ui.list = list;
        Fixture.ui.acquisition.icons = @import("resource_icons.zig").Manager.init(std.testing.allocator, std.testing.io);
        var window = try dvui.testing.init(.{ .window_size = .{ .w = 1000, .h = 720 } });
        defer window.deinit();
        for ([_]f32{ 1000, 620, 1280 }) |width| {
            window.backend.size = .{ .w = width, .h = 720 };
            window.backend.size_pixels = .{ .w = width, .h = 720 };
            try dvui.testing.settle(Fixture.frame);
            const before = Fixture.ui.acquisition.icons.?.clock;
            _ = try dvui.testing.step(Fixture.frame);
            const visits = Fixture.ui.acquisition.icons.?.clock - before;
            try std.testing.expectEqual(@as(usize, 1), Fixture.ui.derived.rebuilds);
            try std.testing.expect(visits > 0);
            try std.testing.expect(visits < 48);
        }
        const first_y = (try dvui.testing.tagGet("mods-row-mod-0000.jar")).rect.y;
        try dvui.testing.moveTo("mods-row-mod-0000.jar");
        for (0..8) |_| {
            _ = try window.window.addEventMouseWheel(-96, .vertical, null);
            const start_clock = Fixture.ui.acquisition.icons.?.clock;
            _ = try dvui.testing.step(Fixture.frame);
            try std.testing.expect(Fixture.ui.acquisition.icons.?.clock - start_clock < 48);
        }
        try dvui.testing.settle(Fixture.frame);
        try std.testing.expect((try dvui.testing.tagGet("mods-row-mod-0000.jar")).rect.y < first_y);
        Fixture.ui.locate_path = try std.testing.allocator.dupe(u8, entries[255].path);
        Fixture.ui.locate_settle = 2;
        try dvui.testing.settle(Fixture.frame);
        try std.testing.expect(Fixture.ui.locate_path == null);
        const last = try dvui.testing.tagGet("mods-row-mod-0255.jar");
        try std.testing.expect(last.rect.y < 720 and last.rect.y + last.rect.h > 0);
        const before = Fixture.ui.acquisition.icons.?.clock;
        _ = try dvui.testing.step(Fixture.frame);
        try std.testing.expect(Fixture.ui.acquisition.icons.?.clock - before < 48);
    }
}

test "resource cache performance baseline" {
    const enabled = std.testing.environ.getAlloc(std.testing.allocator, "VELA_RESOURCE_BENCH") catch return error.SkipZigTest;
    defer std.testing.allocator.free(enabled);
    const iterations = 200;
    for ([_]usize{ 256, 1024, 4096 }) |count| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const entries = try a.alloc(local.Entry, count);
        const rows = try a.alloc(Row, count);
        for (entries, rows, 0..) |*entry, *row, index| {
            const name = try std.fmt.allocPrint(a, "mod-{d:0>5}.jar", .{count - index});
            entry.* = .{ .name = name, .path = name, .physical_path = name };
            row.* = .{ .entry = entry };
        }
        var allocations = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var ui = try Ui.init(allocations.allocator());
        defer ui.deinit();
        var snapshot: Snapshot = .{ .rows = rows, .inventory = .{ .source = 1, .revision = 1 } };
        _ = try ui.derived.get(&ui, snapshot);
        const before_allocations = allocations.alloc_index;
        const cached_start = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
        for (0..iterations) |_| std.mem.doNotOptimizeAway(try ui.derived.get(&ui, snapshot));
        const cached_ns = std.Io.Clock.awake.now(std.testing.io).nanoseconds - cached_start;
        try std.testing.expectEqual(before_allocations, allocations.alloc_index);
        try std.testing.expectEqual(@as(usize, 1), ui.derived.rebuilds);
        snapshot.inventory = null;
        const rebuild_start = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
        for (0..iterations) |_| std.mem.doNotOptimizeAway(try ui.derived.get(&ui, snapshot));
        const rebuild_ns = std.Io.Clock.awake.now(std.testing.io).nanoseconds - rebuild_start;
        std.debug.print("RESOURCE_BASELINE rows={d} iterations={d} cached_ns={d} rebuild_ns={d} retained_index_bytes={d} cached_allocations=0\n", .{ count, iterations, cached_ns, rebuild_ns, ui.derived.indices.len * @sizeOf(usize) });
        snapshot.rows = &.{};
        _ = try ui.derived.get(&ui, snapshot);
        try std.testing.expectEqual(@as(usize, 0), ui.derived.indices.len);
    }
}
