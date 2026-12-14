//! Screenshot management view: sidebar instance filter, searchable/sortable thumbnail grid,
//! multi-select batch export/delete, and full-resolution lightbox preview with
//! Copy (clipboard), Open (default app), Reveal (file manager), Rename, Export, and Delete.
const std = @import("std");
const dvui = @import("dvui");
const config = @import("../core/config.zig");
const instances = @import("../core/instances.zig");
const screenshots_core = @import("../core/screenshots.zig");
const screenshots_manager = @import("../application/screenshots_manager.zig");
const components = @import("components.zig");
const card_grid = @import("card_grid.zig");
const file_picker = @import("file_picker.zig");
const theme = @import("theme.zig");
const toast = @import("toast.zig");
const i18n = @import("i18n.zig");
const screenshots_media = @import("screenshots_media.zig");
const home_media = @import("home_tiles/media.zig");

const R = dvui.Rect;
const fmt = components.fmt;

pub const SortOrder = enum {
    newest,
    oldest,
    largest,
};

pub fn copySafeUtf8(dst: []u8, src: ?[]const u8) usize {
    @memset(dst, 0);
    const value = src orelse return 0;
    var n = @min(dst.len, value.len);
    if (n < value.len) {
        while (n > 0 and (value[n] & 0xC0) == 0x80) : (n -= 1) {}
    }
    @memcpy(dst[0..n], value[0..n]);
    return n;
}

pub const Ui = struct {
    allocator: std.mem.Allocator,
    selected_instance_buf: [200]u8 = @splat(0),
    selected_instance_len: usize = 0,
    highlight_path_buf: [1024]u8 = @splat(0),
    highlight_path_len: usize = 0,
    search_buf: [128]u8 = @splat(0),
    search_len: usize = 0,
    sort_order: SortOrder = .newest,
    multi_select: bool = false,
    selected_paths: std.StringHashMapUnmanaged(void) = .empty,

    // Lightbox modal state
    preview_path_buf: [1024]u8 = @splat(0),
    preview_path_len: usize = 0,

    // Rename modal state
    rename_open: bool = false,
    rename_path_buf: [1024]u8 = @splat(0),
    rename_path_len: usize = 0,
    rename_buf: [256]u8 = @splat(0),
    rename_len: usize = 0,

    // Delete confirmation modal state
    delete_open: bool = false,
    delete_is_batch: bool = false,
    delete_path_buf: [1024]u8 = @splat(0),
    delete_path_len: usize = 0,

    // Export folder picker state
    export_ticket: ?file_picker.Ticket = null,
    export_is_batch: bool = false,
    export_path_buf: [1024]u8 = @splat(0),
    export_path_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator) Ui {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Ui) void {
        self.clearSelection();
        self.selected_paths.deinit(self.allocator);
    }

    pub fn selectedInstanceId(self: *const Ui) ?[]const u8 {
        return if (self.selected_instance_len > 0) self.selected_instance_buf[0..self.selected_instance_len] else null;
    }

    pub fn highlightPath(self: *const Ui) ?[]const u8 {
        return if (self.highlight_path_len > 0) self.highlight_path_buf[0..self.highlight_path_len] else null;
    }

    pub fn previewPath(self: *const Ui) ?[]const u8 {
        return if (self.preview_path_len > 0) self.preview_path_buf[0..self.preview_path_len] else null;
    }

    pub fn focusTarget(self: *Ui, instance_id: ?[]const u8, path: ?[]const u8) void {
        self.selected_instance_len = copySafeUtf8(&self.selected_instance_buf, instance_id);
        self.highlight_path_len = copySafeUtf8(&self.highlight_path_buf, path);
        self.preview_path_len = 0;
        self.search_len = copySafeUtf8(&self.search_buf, null);
        self.multi_select = false;
        self.clearSelection();
    }

    pub fn clearSelection(self: *Ui) void {
        var it = self.selected_paths.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.selected_paths.clearRetainingCapacity();
    }

    fn toggleSelected(self: *Ui, path: []const u8) void {
        if (self.selected_paths.fetchRemove(path)) |kv| {
            self.allocator.free(kv.key);
        } else {
            const copy = self.allocator.dupe(u8, path) catch return;
            self.selected_paths.put(self.allocator, copy, {}) catch {
                self.allocator.free(copy);
            };
        }
    }

    fn isSelected(self: *const Ui, path: []const u8) bool {
        return self.selected_paths.contains(path);
    }

    fn openPreview(self: *Ui, path: []const u8) void {
        self.preview_path_len = copySafeUtf8(&self.preview_path_buf, path);
        self.highlight_path_len = copySafeUtf8(&self.highlight_path_buf, path);
    }

    fn openRename(self: *Ui, path: []const u8) void {
        self.rename_open = true;
        self.rename_path_len = copySafeUtf8(&self.rename_path_buf, path);
        self.rename_len = copySafeUtf8(&self.rename_buf, std.fs.path.basename(path));
    }

    fn openDeleteSingle(self: *Ui, path: []const u8) void {
        self.delete_open = true;
        self.delete_is_batch = false;
        self.delete_path_len = copySafeUtf8(&self.delete_path_buf, path);
    }

    fn openDeleteBatch(self: *Ui) void {
        if (self.selected_paths.count() == 0) return;
        self.delete_open = true;
        self.delete_is_batch = true;
        self.delete_path_len = 0;
    }
};

fn formatFileSize(bytes: u64) []const u8 {
    if (bytes >= 1024 * 1024) {
        const mb: f64 = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
        return fmt("{d:.1} MB", .{mb});
    } else if (bytes >= 1024) {
        const kb: f64 = @as(f64, @floatFromInt(bytes)) / 1024.0;
        return fmt("{d:.0} KB", .{kb});
    }
    return fmt("{d} B", .{bytes});
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn collectFiltered(
    arena: std.mem.Allocator,
    entries: []const screenshots_core.Entry,
    instance_id: ?[]const u8,
    query: []const u8,
    sort_order: SortOrder,
) []const screenshots_core.Entry {
    var list: std.ArrayList(screenshots_core.Entry) = .empty;
    const trimmed_q = std.mem.trim(u8, query, " \t\r\n");
    for (entries) |e| {
        if (instance_id) |want_id| {
            if (!std.mem.eql(u8, e.instance_id, want_id)) continue;
        }
        if (trimmed_q.len > 0) {
            if (!containsIgnoreCase(e.file_name, trimmed_q) and !containsIgnoreCase(e.instance_name, trimmed_q)) continue;
        }
        list.append(arena, e) catch break;
    }
    switch (sort_order) {
        .newest => {}, // already sorted newest-first from scanner
        .oldest => std.mem.reverse(screenshots_core.Entry, list.items),
        .largest => std.mem.sort(screenshots_core.Entry, list.items, {}, struct {
            fn cmp(_: void, a: screenshots_core.Entry, b: screenshots_core.Entry) bool {
                if (a.size_bytes != b.size_bytes) return a.size_bytes > b.size_bytes;
                return a.mtime_ns > b.mtime_ns;
            }
        }.cmp),
    }
    return list.items;
}

fn countForInstance(entries: []const screenshots_core.Entry, instance_id: []const u8) usize {
    var n: usize = 0;
    for (entries) |e| {
        if (std.mem.eql(u8, e.instance_id, instance_id)) n += 1;
    }
    return n;
}

pub fn drawSidebar(
    ui: *Ui,
    doc: *const config.Document,
    mgr: *screenshots_manager.Manager,
    enabled: bool,
) void {
    mgr.ensureLoaded(doc);
    const snap = mgr.snapshot();
    const s_t = i18n.t().screenshots;
    const cur_inst = ui.selectedInstanceId();

    const scroll = components.scrollBody(@src());
    defer scroll.deinit();

    // "All Screenshots" item
    const all_label = fmt("{s} ({d})", .{ s_t.all_screenshots, snap.entries.len });
    if (components.sidebarItem(@src(), "screenshots-filter-all", all_label, .{
        .icon = if (@hasDecl(dvui.entypo, "images")) dvui.entypo.images else dvui.entypo.image,
        .selected = cur_inst == null,
        .enabled = enabled,
    })) {
        ui.selected_instance_len = 0;
        ui.clearSelection();
    }

    if (doc.instances.len == 0) {
        dvui.labelNoFmt(@src(), s_t.no_instances, .{}, .{
            .font = theme.captionFont(),
            .color_text = .{ .color = theme.colors.muted },
            .margin = .{ .x = 8, .y = 8 },
            .background = false,
        });
        return;
    }

    for (doc.instances, 0..) |inst, i| {
        const cnt = countForInstance(snap.entries, inst.id);
        const label = fmt("{s} ({d})", .{ inst.name, cnt });
        const selected = if (cur_inst) |cid| std.mem.eql(u8, cid, inst.id) else false;
        if (components.sidebarItem(@src(), fmt("screenshots-filter-{d}", .{i}), label, .{
            .icon = dvui.entypo.box,
            .selected = selected,
            .enabled = enabled,
        })) {
            ui.selected_instance_len = copySafeUtf8(&ui.selected_instance_buf, inst.id);
            ui.clearSelection();
        }
    }
}

fn pollExportPicker(ui: *Ui, mgr: *screenshots_manager.Manager, picker_opt: ?*file_picker.Service) void {
    const ticket = ui.export_ticket orelse return;
    const picker = picker_opt orelse {
        ui.export_ticket = null;
        return;
    };
    var res = picker.take(ticket) orelse return;
    defer res.deinit();
    ui.export_ticket = null;
    const dest_dir = res.path orelse return;
    if (dest_dir.len == 0) return;

    const s_t = i18n.t().screenshots;
    const arena = dvui.currentWindow().arena();
    if (ui.export_is_batch) {
        var paths_list: std.ArrayList([]const u8) = .empty;
        var it = ui.selected_paths.keyIterator();
        while (it.next()) |k| paths_list.append(arena, k.*) catch break;
        const copied = mgr.exportFiles(paths_list.items, dest_dir);
        if (copied > 0) {
            toast.success(fmt("{s} ({d})", .{ s_t.export_done, copied }));
            ui.multi_select = false;
            ui.clearSelection();
        } else {
            toast.warning(s_t.export_failed);
        }
    } else if (ui.export_path_len > 0) {
        const single = [_][]const u8{ui.export_path_buf[0..ui.export_path_len]};
        if (mgr.exportFiles(&single, dest_dir) > 0) {
            toast.success(s_t.export_done);
        } else {
            toast.warning(s_t.export_failed);
        }
    }
}

pub fn drawContent(
    ui: *Ui,
    doc: *const config.Document,
    mgr: *screenshots_manager.Manager,
    paths: ?*const instances.Paths,
    picker: ?*file_picker.Service,
    enabled: bool,
) void {
    mgr.ensureLoaded(doc);
    pollExportPicker(ui, mgr, picker);
    _ = screenshots_media.poll();

    const snap = mgr.snapshot();
    const s_t = i18n.t().screenshots;
    const arena = dvui.currentWindow().arena();
    const active_io: ?std.Io = if (dvui.App.main_init) |mi| mi.io else null;
    const cur_inst = ui.selectedInstanceId();

    // Header row: page title + toolbar buttons
    {
        const header = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .padding = R.all(0),
            .margin = .{ .h = theme.spacing.card_gap },
            .background = false,
        });
        defer header.deinit();

        const actions = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .gravity_x = 1.0,
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        {
            defer actions.deinit();

            const multi_icon = if (ui.multi_select) dvui.entypo.check else dvui.entypo.list;
            if (components.iconButton(@src(), if (ui.multi_select) s_t.exit_multi_select else s_t.multi_select, multi_icon, .{
                .variant = .outlined,
                .standalone = true,
                .selected = ui.multi_select,
                .enabled = enabled and snap.entries.len > 0,
                .size = 30,
                .tag = "screenshots-multi-toggle",
            })) {
                ui.multi_select = !ui.multi_select;
                if (!ui.multi_select) ui.clearSelection();
            }

            if (cur_inst != null and paths != null) {
                if (components.iconButton(@src(), s_t.open_folder, dvui.entypo.folder, .{
                    .variant = .outlined,
                    .standalone = true,
                    .enabled = enabled,
                    .size = 30,
                    .tag = "screenshots-open-dir",
                })) {
                    for (doc.instances) |inst| {
                        if (std.mem.eql(u8, inst.id, cur_inst.?)) {
                            if (paths.?.instancePath(inst, "screenshots")) |dir_p| {
                                defer paths.?.allocator.free(dir_p);
                                if (!home_media.openFolder(arena, dir_p)) {
                                    toast.warning(i18n.t().home.folder_open_failed);
                                }
                            } else |_| {
                                toast.warning(i18n.t().home.folder_open_failed);
                            }
                            break;
                        }
                    }
                }
            }

            const refresh_icon = if (@hasDecl(dvui.entypo, "cw")) dvui.entypo.cw else dvui.entypo.cycle;
            if (components.iconButton(@src(), s_t.refresh, refresh_icon, .{
                .variant = .outlined,
                .standalone = true,
                .enabled = enabled and !snap.scanning,
                .size = 30,
                .tag = "screenshots-refresh",
            })) {
                mgr.refresh(doc);
            }
        }

        const title_text = if (cur_inst) |cid| blk: {
            for (doc.instances) |inst| {
                if (std.mem.eql(u8, inst.id, cid)) break :blk fmt("{s} · {s}", .{ s_t.title, inst.name });
            }
            break :blk s_t.title;
        } else s_t.title;
        components.title(@src(), title_text);
    }

    // Filter + Sort toolbar (standalone blurred controls directly on wallpaper, no extra outer panel)
    const filtered = collectFiltered(arena, snap.entries, cur_inst, ui.search_buf[0..ui.search_len], ui.sort_order);
    {
        const bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .padding = R.all(0),
            .margin = .{ .h = theme.spacing.card_gap },
            .background = false,
        });
        defer bar.deinit();

        // Sort dropdown on the right
        const sort_labels = [_][]const u8{ s_t.sort_newest, s_t.sort_oldest, s_t.sort_largest };
        var sort_idx: usize = @intFromEnum(ui.sort_order);
        const sort_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .gravity_x = 1.0,
            .gravity_y = 0.5,
            .min_size_content = .{ .w = 136 },
            .padding = R.all(0),
            .margin = .{ .x = 8 },
            .background = false,
        });
        {
            defer sort_box.deinit();
            if (components.dropdown(@src(), s_t.sort_newest, &sort_labels, .{ .choice = &sort_idx }, .{}, .{
                .tag = "screenshots-sort",
                .margin = R.all(0),
                .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
            })) {
                ui.sort_order = @enumFromInt(sort_idx);
            }
        }

        // Search input (uses components.entryOptions + EntryPlaceholder for exact vertical centering & blur)
        var entry: dvui.TextEntryWidget = undefined;
        entry.init(@src(), .{
            .text = .{ .buffer = &ui.search_buf },
        }, components.entryOptions(s_t.search_placeholder, .{
            .tag = "screenshots-search",
            .gap_after = 0,
            .standalone = true,
        }).override(.{
            .gravity_y = 0.5,
        }));
        entry.processEvents();
        theme.drawEntry(&entry, true);
        const placeholder = components.EntryPlaceholder.capture(&entry, false);
        theme.deinitEntry(&entry);
        placeholder.draw(@src(), s_t.search_placeholder);
        ui.search_len = std.mem.indexOfScalar(u8, &ui.search_buf, 0) orelse ui.search_buf.len;
    }

    if (ui.multi_select) {
        const batch_bar = theme.panel(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .padding = .{ .x = 12, .w = 12, .y = 8, .h = 8 },
            .margin = .{ .h = theme.spacing.card_gap },
            .border = R.all(1),
            .corners = .all(theme.controlRadius()),
            .background = true,
            .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
            .color_border = .{ .color = theme.colors.control_outline },
        });
        defer batch_bar.deinit();

        const sel_count = ui.selected_paths.count();
        dvui.labelNoFmt(@src(), fmt("{d} / {d}", .{ sel_count, filtered.len }), .{ .align_y = 0.5 }, .{
            .font = theme.bodyFont(),
            .gravity_y = 0.5,
            .margin = .{ .w = 10 },
            .background = false,
        });

        if (components.button(@src(), if (sel_count == filtered.len and filtered.len > 0) s_t.clear_selection else s_t.select_all, .{
            .enabled = enabled and filtered.len > 0,
            .placement = .footer,
            .min_width = 0,
            .tag = "screenshots-select-all",
        })) {
            if (sel_count == filtered.len) {
                ui.clearSelection();
            } else {
                for (filtered) |e| {
                    if (!ui.isSelected(e.path)) ui.toggleSelected(e.path);
                }
            }
        }

        _ = dvui.spacer(@src(), .{ .min_size_content = .width(8) });
        if (components.button(@src(), s_t.batch_export, .{
            .enabled = enabled and sel_count > 0 and picker != null and ui.export_ticket == null,
            .placement = .footer,
            .min_width = 0,
            .tag = "screenshots-batch-export",
        })) {
            if (picker) |p| {
                if (p.request(.{ .kind = .folder, .title = s_t.export_title })) |ticket| {
                    ui.export_ticket = ticket;
                    ui.export_is_batch = true;
                } else |_| {}
            }
        }

        _ = dvui.spacer(@src(), .{ .min_size_content = .width(8) });
        if (components.button(@src(), s_t.batch_delete, .{
            .enabled = enabled and sel_count > 0,
            .placement = .footer,
            .destructive = true,
            .min_width = 0,
            .tag = "screenshots-batch-delete",
        })) {
            ui.openDeleteBatch();
        }
    }

    const scroll = components.scrollBody(@src());
    defer scroll.deinit();

    if (!snap.loaded and snap.scanning) {
        components.emptyState(@src(), i18n.t().common.loading);
        return;
    }

    if (filtered.len == 0) {
        const msg = if (ui.search_len > 0)
            s_t.empty_search
        else if (cur_inst != null)
            s_t.empty_instance
        else
            s_t.empty_all;
        components.emptyState(@src(), msg);
        return;
    }

    var grid = card_grid.init(@src(), filtered.len, .{
        .min_width = 230,
        .row_height = 192,
        .tag = "screenshots-grid",
    });
    defer grid.deinit();

    const hl_path = ui.highlightPath();
    for (filtered, 0..) |item, idx| {
        const cell = grid.cell(@src(), idx, item.file_name);
        defer cell.deinit();

        const is_highlighted = if (hl_path) |hp| std.mem.eql(u8, hp, item.path) else false;
        const is_checked = ui.multi_select and ui.isSelected(item.path);
        const border_col = if (is_checked or is_highlighted) theme.colors.accent else theme.colors.control_outline;

        var btn: dvui.ButtonWidget = undefined;
        btn.init(@src(), .{ .draw_focus = false }, .{
            .id_extra = idx,
            .tag = fmt("screenshot-card-{d}", .{idx}),
            .expand = .both,
            .padding = R.all(0),
            .margin = R.all(0),
            .border = R.all(if (is_checked or is_highlighted) 2 else 1),
            .corners = .all(theme.cardRadius()),
            .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
            .color_border = .{ .color = border_col },
            .label = .{ .text = item.file_name },
        });
        components.buttonState(&btn, enabled, true);

        const body = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        {
            defer body.deinit();

            // Thumbnail area (explicit height so card_grid measures the full card instead of collapsing to footer height)
            const thumb_box = dvui.box(@src(), .{}, .{
                .expand = .horizontal,
                .min_size_content = .{ .h = 136 },
                .max_size_content = .height(136),
                .padding = R.all(1),
                .margin = R.all(0),
                .background = false,
            });
            const thumb_rs = thumb_box.data().contentRectScale();
            if (screenshots_media.requestImage(active_io, item.path, .thumb)) |img| {
                screenshots_media.renderImage(img, thumb_rs, true, @max(0.0, theme.cardRadius() - 2.0));
            } else {
                const icon_glyph = if (@hasDecl(dvui.entypo, "image")) dvui.entypo.image else dvui.entypo.images;
                components.fixedIcon(@src(), item.file_name, icon_glyph, 22.0, .{
                    .gravity_x = 0.5,
                    .gravity_y = 0.5,
                    .color_text = .{ .color = theme.colors.muted },
                    .background = false,
                });
            }
            thumb_box.deinit();

            // Footer metadata bar
            const meta = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .padding = .{ .x = 10, .w = 10, .y = 6, .h = 7 },
                .margin = R.all(0),
                .background = false,
            });
            defer meta.deinit();

            dvui.labelNoFmt(@src(), item.file_name, .{ .ellipsize = true }, .{
                .font = theme.bodyFont(),
                .color_text = .{ .color = theme.colors.foreground },
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });

            const sub = if (cur_inst == null)
                fmt("{s} · {s}", .{ item.instance_name, item.date_label })
            else
                fmt("{s} · {s}", .{ item.date_label, formatFileSize(item.size_bytes) });
            dvui.labelNoFmt(@src(), sub, .{ .ellipsize = true }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = if (is_checked) theme.colors.accent else theme.colors.muted },
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = R.all(0),
                .margin = .{ .y = 2 },
                .background = false,
            });
        }

        const clicked = enabled and btn.clicked();
        btn.deinit();

        if (clicked) {
            if (ui.multi_select) {
                ui.toggleSelected(item.path);
            } else {
                ui.openPreview(item.path);
            }
        }
    }
}

pub fn drawModals(
    ui: *Ui,
    doc: *const config.Document,
    mgr: *screenshots_manager.Manager,
    picker: ?*file_picker.Service,
    enabled: bool,
) void {
    const s_t = i18n.t().screenshots;
    const snap = mgr.snapshot();
    const arena = dvui.currentWindow().arena();
    const active_io: ?std.Io = if (dvui.App.main_init) |mi| mi.io else null;

    // 1. Lightbox preview modal
    if (ui.previewPath()) |cur_path| {
        const filtered = collectFiltered(arena, snap.entries, ui.selectedInstanceId(), ui.search_buf[0..ui.search_len], ui.sort_order);
        var cur_idx: ?usize = null;
        for (filtered, 0..) |e, i| {
            if (std.mem.eql(u8, e.path, cur_path)) {
                cur_idx = i;
                break;
            }
        }
        if (cur_idx == null) {
            ui.preview_path_len = 0;
        } else {
            const idx = cur_idx.?;
            const entry = filtered[idx];
            var open = true;
            const window = components.fullscreenModal(@src(), entry.file_name, &open, .{
                .tag = "screenshot-preview-modal",
                .allow_dismiss = !ui.rename_open and !ui.delete_open,
            });
            defer window.deinit();

            // Action bar: Copy, Open, Reveal, Rename, Export, Delete + Prev/Next
            {
                const bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
                    .expand = .horizontal,
                    .padding = R.all(0),
                    .margin = .{ .h = 10 },
                    .background = false,
                });
                defer bar.deinit();

                const right_btns = dvui.box(@src(), .{ .dir = .horizontal }, .{
                    .gravity_x = 1.0,
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
                {
                    defer right_btns.deinit();

                    const copy_icon = if (@hasDecl(dvui.entypo, "copy")) dvui.entypo.copy else dvui.entypo.clipboard;
                    if (components.iconButton(@src(), s_t.action_copy, copy_icon, .{
                        .variant = .ghost,
                        .enabled = enabled,
                        .size = 28,
                        .tag = "screenshot-preview-copy",
                    })) {
                        screenshots_media.copyWithToast(mgr, active_io, entry.path);
                    }

                    const open_icon = if (@hasDecl(dvui.entypo, "popup")) dvui.entypo.popup else dvui.entypo.export_icon;
                    if (components.iconButton(@src(), s_t.action_open, open_icon, .{
                        .variant = .ghost,
                        .enabled = enabled,
                        .size = 28,
                        .tag = "screenshot-preview-open",
                    })) {
                        screenshots_media.openWithToast(arena, entry.path);
                    }

                    if (components.iconButton(@src(), s_t.action_reveal, dvui.entypo.folder, .{
                        .variant = .ghost,
                        .enabled = enabled,
                        .size = 28,
                        .tag = "screenshot-preview-reveal",
                    })) {
                        screenshots_media.revealWithToast(mgr, arena, entry.path);
                    }

                    if (components.iconButton(@src(), s_t.action_rename, dvui.entypo.edit, .{
                        .variant = .ghost,
                        .enabled = enabled,
                        .size = 28,
                        .tag = "screenshot-preview-rename",
                    })) {
                        ui.openRename(entry.path);
                    }

                    const export_icon = if (@hasDecl(dvui.entypo, "download")) dvui.entypo.download else dvui.entypo.save;
                    if (components.iconButton(@src(), s_t.action_export, export_icon, .{
                        .variant = .ghost,
                        .enabled = enabled and picker != null and ui.export_ticket == null,
                        .size = 28,
                        .tag = "screenshot-preview-export",
                    })) {
                        if (picker) |p| {
                            if (p.request(.{ .kind = .folder, .title = s_t.export_title })) |ticket| {
                                ui.export_ticket = ticket;
                                ui.export_is_batch = false;
                                ui.export_path_len = copySafeUtf8(&ui.export_path_buf, entry.path);
                            } else |_| {}
                        }
                    }

                    if (components.iconButton(@src(), s_t.action_delete, dvui.entypo.trash, .{
                        .variant = .ghost,
                        .enabled = enabled,
                        .size = 28,
                        .tag = "screenshot-preview-delete",
                    })) {
                        ui.openDeleteSingle(entry.path);
                    }
                }

                // Metadata + prev/next on left
                if (filtered.len > 1) {
                    if (components.iconButton(@src(), "prev", dvui.entypo.chevron_small_left, .{
                        .variant = .ghost,
                        .enabled = enabled,
                        .size = 26,
                        .tag = "screenshot-preview-prev",
                    })) {
                        const prev_i = if (idx == 0) filtered.len - 1 else idx - 1;
                        ui.openPreview(filtered[prev_i].path);
                    }
                    dvui.labelNoFmt(@src(), fmt("{d}/{d}", .{ idx + 1, filtered.len }), .{ .align_y = 0.5 }, .{
                        .font = theme.captionFont(),
                        .color_text = .{ .color = theme.colors.muted },
                        .gravity_y = 0.5,
                        .margin = .{ .x = 4, .w = 4 },
                        .background = false,
                    });
                    if (components.iconButton(@src(), "next", dvui.entypo.chevron_small_right, .{
                        .variant = .ghost,
                        .enabled = enabled,
                        .size = 26,
                        .tag = "screenshot-preview-next",
                    })) {
                        const next_i = (idx + 1) % filtered.len;
                        ui.openPreview(filtered[next_i].path);
                    }
                    _ = dvui.spacer(@src(), .{ .min_size_content = .width(8) });
                }

                const loaded_opt = screenshots_media.requestImage(active_io, entry.path, .preview);
                const meta_str = if (loaded_opt) |img|
                    fmt("{s} · {s} · {d}×{d} · {s}", .{ entry.instance_name, entry.date_label, img.orig_width, img.orig_height, formatFileSize(entry.size_bytes) })
                else
                    fmt("{s} · {s} · {s}", .{ entry.instance_name, entry.date_label, formatFileSize(entry.size_bytes) });
                dvui.labelNoFmt(@src(), meta_str, .{ .ellipsize = true, .align_y = 0.5 }, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = theme.colors.muted },
                    .expand = .horizontal,
                    .gravity_y = 0.5,
                    .max_size_content = .width(0),
                    .background = false,
                });
            }

            // Image preview canvas
            const canvas = theme.surface.box(@src(), .{}, .{
                .expand = .both,
                .padding = R.all(4),
                .margin = R.all(0),
                .border = R.all(1),
                .corners = .all(theme.controlRadius()),
                .background = true,
                .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
                .color_border = .{ .color = theme.colors.control_outline },
            });
            if (screenshots_media.handleFlipEvents(
                canvas.data(),
                enabled and !ui.rename_open and !ui.delete_open,
                enabled and !ui.rename_open and !ui.delete_open,
                idx,
                filtered.len,
            )) |next_idx| {
                ui.openPreview(filtered[next_idx].path);
                dvui.refresh(null, @src(), null);
            }
            const canvas_rs = canvas.data().contentRectScale();
            if (screenshots_media.requestImage(active_io, entry.path, .preview)) |img| {
                screenshots_media.renderImage(img, canvas_rs, false, @max(0.0, theme.controlRadius() - 2.0));
            } else if (screenshots_media.requestImage(active_io, entry.path, .thumb)) |thumb| {
                screenshots_media.renderImage(thumb, canvas_rs, false, @max(0.0, theme.controlRadius() - 2.0));
            } else {
                dvui.labelNoFmt(@src(), i18n.t().common.loading, .{ .align_x = 0.5, .align_y = 0.5 }, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = theme.colors.muted },
                    .expand = .both,
                    .background = false,
                });
            }
            canvas.deinit();

            if (!open) ui.preview_path_len = 0;
        }
    }

    // 2. Rename modal
    if (ui.rename_open) {
        var open = true;
        const window = components.modalWithClose(@src(), s_t.rename_title, 420, &open);
        defer window.deinit();

        const trimmed = std.mem.trim(u8, ui.rename_buf[0..ui.rename_len], " \t\r\n");
        const valid = screenshots_core.validateNewFileName(trimmed);
        const action = components.modalFormActions(@src(), .{
            .save_enabled = enabled and valid,
        });

        _ = components.field(@src(), s_t.rename_label, &ui.rename_buf, .{
            .tag = "screenshot-rename-input",
            .gap_after = theme.spacing.field_gap,
        });
        ui.rename_len = std.mem.indexOfScalar(u8, &ui.rename_buf, 0) orelse ui.rename_buf.len;

        switch (action) {
            .save => {
                const old_path = ui.rename_path_buf[0..ui.rename_path_len];
                if (mgr.renameFile(doc, old_path, trimmed)) |new_path| {
                    defer mgr.allocator.free(new_path);
                    screenshots_media.invalidatePath(old_path);
                    screenshots_media.invalidatePath(new_path);
                    if (ui.previewPath()) |pp| {
                        if (std.mem.eql(u8, pp, old_path)) ui.openPreview(new_path);
                    }
                    ui.highlight_path_len = copySafeUtf8(&ui.highlight_path_buf, new_path);
                    ui.rename_open = false;
                } else |err| {
                    toast.warning(if (err == error.PathAlreadyExists) s_t.rename_exists else s_t.rename_failed);
                }
            },
            .cancel => ui.rename_open = false,
            .none => if (!open) {
                ui.rename_open = false;
            },
        }
    }

    // 3. Delete confirmation modal
    if (ui.delete_open) {
        var open = true;
        const window = components.modalWithClose(@src(), s_t.delete_title, 420, &open);
        defer window.deinit();

        const action = components.modalFormActions(@src(), .{
            .save_label = i18n.t().common.delete,
            .save_enabled = enabled,
        });

        const prompt = if (ui.delete_is_batch)
            fmt("{s} ({d})", .{ s_t.delete_confirm_multi, ui.selected_paths.count() })
        else
            s_t.delete_confirm_single;
        dvui.labelNoFmt(@src(), prompt, .{}, .{
            .font = theme.bodyFont(),
            .color_text = .{ .color = theme.colors.foreground },
            .margin = .{ .h = theme.spacing.field_gap },
            .background = false,
        });

        switch (action) {
            .save => {
                if (ui.delete_is_batch) {
                    var paths_list: std.ArrayList([]const u8) = .empty;
                    var it = ui.selected_paths.keyIterator();
                    while (it.next()) |k| paths_list.append(arena, k.*) catch break;
                    const deleted = mgr.deleteFiles(doc, paths_list.items);
                    for (paths_list.items) |p| screenshots_media.invalidatePath(p);
                    if (deleted > 0) {
                        toast.success(fmt("{s} ({d})", .{ s_t.delete_done, deleted }));
                        ui.multi_select = false;
                        ui.clearSelection();
                    } else {
                        toast.warning(s_t.delete_failed);
                    }
                } else {
                    const target_path = ui.delete_path_buf[0..ui.delete_path_len];
                    if (mgr.deleteFile(doc, target_path)) |_| {
                        screenshots_media.invalidatePath(target_path);
                        if (ui.selected_paths.fetchRemove(target_path)) |kv| {
                            ui.allocator.free(kv.key);
                        }
                        if (ui.highlightPath()) |hp| {
                            if (std.mem.eql(u8, hp, target_path)) ui.highlight_path_len = 0;
                        }
                        if (ui.previewPath()) |pp| {
                            if (std.mem.eql(u8, pp, target_path)) ui.preview_path_len = 0;
                        }
                        toast.success(s_t.delete_done);
                    } else |_| {
                        toast.warning(s_t.delete_failed);
                    }
                }
                ui.delete_open = false;
            },
            .cancel => ui.delete_open = false,
            .none => if (!open) {
                ui.delete_open = false;
            },
        }
    }
}
