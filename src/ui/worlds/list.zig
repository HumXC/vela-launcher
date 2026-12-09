//! World sidebar, card grid, action bar, previews, and backup list views.
const std = @import("std");
const dvui = @import("dvui");
const config = @import("../../core/config.zig");
const worlds = @import("../../core/worlds.zig");
const worlds_manager = @import("../../application/worlds_manager.zig");
const theme = @import("../theme.zig");
const components = @import("../components.zig");
const card_grid = @import("../card_grid.zig");
const state = @import("state.zig");
const R = dvui.Rect;
const preview_limit = 4 * 1024 * 1024;

const Ui = state.Ui;
const selectedInstance = state.selectedInstance;
const sameInstance = state.sameInstance;
const sameId = state.sameId;
const fmt = state.fmt;
const failureText = state.failureText;
const operationText = state.operationText;
const timestamp = state.timestamp;
const backupRestorable = state.backupRestorable;

pub const Dimensions = struct { width: u32, height: u32 };
// Bound encoded and decoded storage before stb is allowed to allocate pixels.
pub fn pngDimensions(bytes: []const u8) !Dimensions {
    if (bytes.len > preview_limit or bytes.len < 45 or !std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return error.InvalidPreview;
    var offset: usize = 8;
    var dimensions: ?Dimensions = null;
    var pixels = false;
    while (offset <= bytes.len - 12) {
        const length: usize = std.mem.readInt(u32, bytes[offset..][0..4], .big);
        if (length > bytes.len - offset - 12) return error.InvalidPreview;
        const kind = bytes[offset + 4 ..][0..4];
        const payload = bytes[offset + 8 ..][0..length];
        const crc = std.mem.readInt(u32, bytes[offset + 8 + length ..][0..4], .big);
        if (std.hash.Crc32.hash(bytes[offset + 4 ..][0 .. length + 4]) != crc) return error.InvalidPreview;
        if (dimensions == null) {
            if (!std.mem.eql(u8, kind, "IHDR") or length != 13) return error.InvalidPreview;
            const width = std.mem.readInt(u32, payload[0..4], .big);
            const height = std.mem.readInt(u32, payload[4..8], .big);
            if (width == 0 or height == 0 or width > 4096 or height > 4096 or @as(u64, width) * height * 4 > preview_limit) return error.PreviewTooLarge;
            dimensions = .{ .width = width, .height = height };
        } else if (std.mem.eql(u8, kind, "IHDR")) return error.InvalidPreview;
        if (std.mem.eql(u8, kind, "IDAT") and length != 0) pixels = true;
        offset += length + 12;
        if (std.mem.eql(u8, kind, "IEND")) {
            if (length != 0 or !pixels or offset != bytes.len) return error.InvalidPreview;
            return dimensions orelse error.InvalidPreview;
        }
    }
    return error.InvalidPreview;
}
fn previewSource(folder: []const u8, previews: []const worlds_manager.Preview, budget: *usize) ?dvui.ImageSource {
    for (previews) |preview| {
        if (!std.mem.eql(u8, preview.folder, folder)) continue;
        const dimensions = pngDimensions(preview.png) catch return null;
        const required: usize = @as(usize, dimensions.width) * dimensions.height * 4;
        if (required > budget.*) return null;
        budget.* -= required;
        const decoded = dvui.Color.PMAImage.fromImageFile("world-preview", dvui.currentWindow().arena(), preview.png) catch return null;
        if (decoded.width != dimensions.width or decoded.height != dimensions.height or decoded.pma.len != required / 4) return null;
        return .{ .pixelsPMA = .{ .rgba = decoded.pma, .width = decoded.width, .height = decoded.height, .invalidation = .bytes } };
    }
    return null;
}

fn sidebarEnabled(ui: *const Ui, snapshot: worlds_manager.Snapshot, enabled: bool) bool {
    return enabled and !snapshot.worker_active and ui.draft == null and !ui.select_queued and
        ui.requests.items.len == 0 and ui.directory_open == null and !ui.refresh_queued and !ui.cancel_queued;
}

pub fn queueSidebarSelect(ui: *Ui, id: []const u8, snapshot: worlds_manager.Snapshot, enabled: bool) !void {
    if (sidebarEnabled(ui, snapshot, enabled)) try ui.queueSelect(id);
}

pub fn drawSidebar(ui: *Ui, doc: *const config.Document, manager: *worlds_manager.Manager, enabled: bool) void {
    const snapshot = manager.snapshot();
    const allowed = sidebarEnabled(ui, snapshot, enabled);
    const scroll = components.scrollBody(@src());
    defer scroll.deinit();
    if (doc.instances.len == 0) components.emptyState(@src(), "尚无实例");
    for (doc.instances) |instance| {
        const selected = sameId(doc.selected_instance, instance.id);
        if (components.sidebarInstanceItem(@src(), instance, .{ .selected = selected, .enabled = allowed }) and !selected) queueSidebarSelect(ui, instance.id, snapshot, enabled) catch |err| {
            ui.failure = err;
        };
    }
}

fn drawHeader(ui: *Ui, doc: *const config.Document, snapshot: worlds_manager.Snapshot, enabled: bool) void {
    const header = dvui.box(@src(), .{}, .{ .expand = .horizontal, .padding = R.all(0), .margin = .{ .h = if (dvui.windowRect().h < theme.style.layout.compact_height) theme.spacing.row_gap else theme.spacing.page_title_gap }, .background = false });
    defer header.deinit();
    const actions = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .min_size_content = .{ .h = theme.sizing.control_height }, .padding = R.all(0), .margin = R.all(0), .background = false });
    {
        const heading = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .background = false });
        components.title(@src(), "存档");
        if (selectedInstance(doc)) |instance| {
            const subtitle = fmt("{s} · {d} 个存档", .{ instance.name, snapshot.worlds.len });
            if (header.data().contentRect().w < theme.style.layout.world_compact_width)
                components.hint(@src(), subtitle)
            else
                components.text(@src(), subtitle, theme.colors.muted);
        }
        heading.deinit();
    }
    if (snapshot.worker_active) {
        const task = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_y = 0.5, .padding = R.all(0), .margin = .{ .x = theme.spacing.row_gap }, .background = false });
        defer task.deinit();
        dvui.labelNoFmt(@src(), if (snapshot.loading) "正在读取存档…" else "正在处理存档…", .{ .align_y = 0.5 }, .{
            .font = theme.captionFont(),
            .color_text = .{ .color = theme.colors.muted },
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = .{ .w = theme.spacing.row_gap },
            .background = false,
        });
        if (components.iconButton(@src(), "取消当前任务", dvui.entypo.cross, .{ .standalone = true, .tag = "world-cancel", .enabled = enabled })) ui.cancel_queued = true;
    }
    actions.deinit();
}


fn worldMode(world: worlds.World) []const u8 {
    if (world.metadata.hardcore orelse false) return "极限模式";
    return switch (world.metadata.game_type orelse -1) {
        0 => "生存模式",
        1 => "创造模式",
        2 => "冒险模式",
        3 => "旁观模式",
        else => "游戏模式未知",
    };
}
fn worldStatus(world: worlds.World) ?[]const u8 {
    return switch (world.access) {
        .in_use => "正在游玩",
        .unavailable => "无法确认使用状态",
        .available => if (world.metadata_status != .valid) "存档信息无法读取" else null,
    };
}

fn drawWorldActions(ui: *Ui, doc: *const config.Document, source: config.Instance, world: worlds.World, enabled: bool, can_view: bool) void {
    const section = dvui.box(@src(), .{}, .{ .tag = "world-selected-actions", .expand = .horizontal, .gravity_y = 1, .padding = .{ .y = if (dvui.windowRect().h < theme.style.layout.compact_height) theme.spacing.row_gap else theme.spacing.footer_gap }, .margin = R.all(0), .background = false });
    defer section.deinit();
    const compact = section.data().contentRect().w < theme.style.layout.world_compact_width;
    const action_size = if (section.data().contentRect().w < theme.style.layout.world_compact_actions_width) theme.sizing.compact_icon_button else theme.sizing.control_height;
    const actions = dvui.flexbox(@src(), .{ .justify_content = .start }, .{ .expand = .horizontal, .padding = R.all(0), .margin = R.all(0), .background = false });
    defer actions.deinit();
    const backup_clicked = if (compact) components.iconButton(@src(), "备份", dvui.entypo.box, .{ .standalone = true, .tag = "world-backup", .enabled = enabled, .size = action_size }) else components.button(@src(), "备份", .{ .standalone = true, .tag = "world-backup", .enabled = enabled });
    if (backup_clicked) ui.queueRequest(source, .{ .backup = world.folder }) catch |err| {
        ui.failure = err;
    };
    const copy_clicked = if (compact) components.iconButton(@src(), "复制到实例", dvui.entypo.copy, .{ .standalone = true, .tag = "world-copy", .enabled = enabled and doc.instances.len > 1, .size = action_size }) else components.button(@src(), "复制到实例", .{ .standalone = true, .tag = "world-copy", .enabled = enabled and doc.instances.len > 1 });
    if (copy_clicked) ui.openWorld(.copy, source, world) catch |err| {
        ui.failure = err;
    };
    const rename_clicked = if (compact) components.iconButton(@src(), "重命名", dvui.entypo.pencil, .{ .standalone = true, .tag = "world-rename", .enabled = enabled and world.metadata_status == .valid, .size = action_size }) else components.button(@src(), "重命名", .{ .standalone = true, .tag = "world-rename", .enabled = enabled and world.metadata_status == .valid });
    if (rename_clicked) ui.openWorld(.rename_display, source, world) catch |err| {
        ui.failure = err;
    };
    const folder_clicked = if (compact) components.iconButton(@src(), "修改文件夹名称", dvui.entypo.documents, .{ .standalone = true, .tag = "world-rename-folder", .enabled = enabled, .size = action_size }) else components.button(@src(), "修改文件夹", .{ .standalone = true, .tag = "world-rename-folder", .enabled = enabled });
    if (folder_clicked) ui.openWorld(.rename_folder, source, world) catch |err| {
        ui.failure = err;
    };
    const open_clicked = if (compact) components.iconButton(@src(), "打开存档目录", dvui.entypo.folder, .{ .standalone = true, .tag = "world-open", .enabled = can_view, .size = action_size }) else components.button(@src(), "打开目录", .{ .standalone = true, .tag = "world-open", .enabled = can_view });
    if (open_clicked) ui.queueDirectoryOpen(source, world.folder) catch |err| {
        ui.failure = err;
    };
    const delete_clicked = if (compact) components.iconButton(@src(), "删除", dvui.entypo.trash, .{ .standalone = true, .destructive = true, .tag = "world-delete", .enabled = enabled, .size = action_size }) else components.button(@src(), "删除", .{ .standalone = true, .tag = "world-delete", .destructive = true, .enabled = enabled });
    if (delete_clicked) ui.openWorld(.delete, source, world) catch |err| {
        ui.failure = err;
    };
}
pub fn drawWithEnabled(ui: *Ui, doc: *const config.Document, manager: *worlds_manager.Manager, controls_enabled: bool) !void {
    const snapshot = manager.snapshot();
    if (ui.return_refresh_after_ns) |after_ns| {
        if (dvui.frameTimeNS() >= after_ns and !snapshot.worker_active and ui.draft == null) {
            for (dvui.events()) |event| {
                if (event.evt == .mouse and (event.evt.mouse.action == .press or event.evt.mouse.action == .focus)) {
                    ui.return_refresh_after_ns = null;
                    ui.entry_refresh_pending = true;
                    break;
                }
            }
        }
    }
    const root = dvui.box(@src(), .{}, .{ .tag = "worlds-page", .expand = .both, .padding = R.all(0), .margin = R.all(0), .background = false });
    defer root.deinit();
    drawHeader(ui, doc, snapshot, controls_enabled);
    const source = snapshot.instance orelse {
        if (components.shouldAlert(ui.failure, &ui.alerted_failure)) |err| components.alert(@src(), "操作失败", failureText(err));
        if (components.shouldAlert(snapshot.failure, &ui.alerted_snapshot_failure)) |err| components.alert(@src(), "读取存档失败", failureText(err));
        components.emptyState(@src(), if (doc.instances.len == 0) "尚无实例" else if (ui.entry_refresh_pending) "正在读取存档…" else "从左侧选择一个实例");
        return;
    };
    const desired = selectedInstance(doc);
    const current = if (desired) |v| sameInstance(v, source) else false;
    const running = manager.isRunning(source.id);
    if (!current) {
        components.text(@src(), "正在切换实例…", theme.colors.muted);
        return;
    }
    const can_view = controls_enabled and !ui.select_queued and ui.draft == null;
    const enabled = can_view and !running and !snapshot.worker_active;
    var selected_world: ?worlds.World = null;
    for (snapshot.worlds) |world| {
        if (sameId(ui.selected_world, world.folder)) {
            selected_world = world;
            break;
        }
    }
    // Reserve the action bar before the scrolling content uses the remaining height.
    if (selected_world) |world| drawWorldActions(ui, doc, source, world, enabled and world.access == .available, can_view);
    drawBackups(ui, source, snapshot.backups, snapshot.worlds, enabled);
    const scroll = components.scrollBody(@src());
    defer scroll.deinit();
    if (components.shouldAlert(ui.failure, &ui.alerted_failure)) |err| components.alert(@src(), "操作失败", failureText(err));
    if (components.shouldAlert(snapshot.failure, &ui.alerted_snapshot_failure)) |err| components.alert(@src(), "读取存档失败", failureText(err));
    if (running) components.text(@src(), "实例正在运行，可以查看存档，修改操作暂不可用", theme.colors.warning);
    if (snapshot.worlds.len == 0 and !snapshot.loading) components.emptyState(@src(), "此实例还没有存档");
    var budget: usize = preview_limit;
    {
        const text_inset = theme.style.cards.world_preview + 2 * theme.spacing.panel_compact_padding + theme.spacing.card_gap + theme.sizing.selection_diameter + theme.spacing.detail_gap;
        const minimum_width = @max(theme.style.layout.world_min_width, text_inset + theme.captionFont().textSize("最后游玩：2026-10-07 13:42").w);
        var grid = card_grid.init(@src(), snapshot.worlds.len, .{ .min_width = minimum_width, .max_columns = 2, .row_height = theme.style.cards.world_height, .tag = "world-card-grid" });
        defer grid.deinit();
        for (snapshot.worlds, 0..) |world, index| {
            const selected = sameId(ui.selected_world, world.folder);
            if (selected) selected_world = world;
            const slot = grid.cell(@src(), index, world.folder);
            const card_width = grid.cardWidth(index);
            const date = if (world.metadata.last_played_ms) |ms| timestamp(ms) else "未知";
            const full_description = if (world.access == .in_use)
                fmt("文件夹：{s} · {s}", .{ world.folder, worldMode(world) })
            else
                fmt("文件夹：{s} · {s}\n最后游玩：{s}", .{ world.folder, worldMode(world), date });
            const description = if (card_width < minimum_width)
                if (world.access == .in_use)
                    fmt("{s}\n{s}", .{ world.folder, worldMode(world) })
                else
                    fmt("{s}\n{s}\n{s}", .{ world.folder, worldMode(world), date })
            else
                full_description;
            if (components.selectionCard(@src(), world.folder, world.displayName(), .{
                .selected = selected,
                .enabled = can_view,
                .width = card_width,
                .stretch = true,
                .bounded_text = true,
                .height = theme.style.cards.world_height,
                .tooltip = full_description,
                .avatar_text = "存",
                .avatar_source = previewSource(world.folder, snapshot.previews, &budget),
                .avatar_size = theme.style.cards.world_preview,
                .avatar_radius = theme.controlRadius(),
                .avatar_tag = fmt("world-preview-{s}", .{world.folder}),
                .description = description,
                .status = worldStatus(world),
                .status_color = if (world.access == .in_use) theme.colors.accent else theme.colors.warning,
                .tag = fmt("world-card-{s}", .{world.folder}),
                .show_check = false,
            })) {
                ui.selectWorld(world.folder) catch |err| {
                    ui.failure = err;
                };
                selected_world = world;
            }
            slot.deinit();
        }
    }
}

fn drawBackups(ui: *Ui, source: config.Instance, backups: []const worlds.Backup, live_worlds: []const worlds.World, enabled: bool) void {
    // The repository belongs to the selected instance; manifest provenance and live
    // world selection must not hide deleted worlds, old folders or damaged records.
    const count = backups.len;
    if (count == 0) return;

    // Reserve the backup dock before the world list expands into the remaining space.
    const compact_height = dvui.windowRect().h < theme.style.layout.compact_height;
    const section = components.disclosurePanel(@src(), "world-backups-toggle", fmt("备份 · {d}", .{count}), &ui.backups_expanded, .{ .tag = "world-backups", .gravity_y = 1, .margin = .{ .y = if (compact_height) theme.spacing.detail_gap else theme.spacing.section_gap } });
    defer section.deinit();
    const compact = section.data().contentRect().w < theme.style.layout.world_compact_width;
    if (!ui.backups_expanded) return;

    // At the minimum supported window height, keep both scroll regions usable.
    const recovery_height: f32 = if (compact_height) theme.style.layout.recovery_compact_height else @min(theme.style.layout.recovery_max_height, dvui.windowRect().h * theme.style.layout.recovery_height_share);
    const list = components.scrollArea(@src(), .{ .horizontal = .none }, .{ .tag = "world-recovery-list", .expand = .horizontal, .max_size_content = .{ .w = 0, .h = recovery_height }, .padding = R.all(0), .margin = R.all(0), .background = false });
    defer list.deinit();
    for (backups) |backup| {
        const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = @as(usize, @truncate(std.hash.Wyhash.hash(@backingInt(backup.part), backup.id))),
            .tag = fmt("world-backup-item-{s}-{s}", .{ backup.id, @tagName(backup.part) }),
            .expand = .horizontal,
            .padding = .{ .x = theme.spacing.panel_compact_padding - theme.sizing.control_border, .y = theme.spacing.row_gap - theme.sizing.control_border, .w = theme.spacing.panel_compact_padding - theme.sizing.control_border, .h = theme.spacing.row_gap - theme.sizing.control_border },
            .margin = .{ .h = theme.spacing.row_gap },
            .border = R.all(theme.sizing.control_border),
            .color_border = .{ .color = theme.colors.outline },
            .corners = .all(theme.cardRadius()),
            .background = true,
            .color_fill = .{ .color = theme.colors.sidebar },
        });
        {
            const info = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .gravity_y = 0.5, .padding = R.all(0), .margin = .{ .w = if (compact) theme.spacing.row_gap else theme.spacing.card_gap }, .background = false });
            dvui.labelNoFmt(@src(), timestamp(backup.created_ms), .{ .ellipsize = true }, .{ .font = theme.bodyFont(), .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = .{ .h = theme.spacing.detail_gap }, .background = false });
            const caption = if (backup.source_folder) |folder|
                fmt("{s} · {s}", .{ folder, operationText(backup.operation) })
            else
                fmt("{s} · 记录：{s}", .{ operationText(backup.operation), backup.id });
            dvui.labelNoFmt(@src(), caption, .{ .ellipsize = true }, .{ .font = theme.captionFont(), .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = R.all(0), .background = false, .color_text = .{ .color = theme.colors.muted } });
            if (backup.part == .overwritten) components.hint(@src(), if (compact) "已替换" else "被替换数据");
            if (!sameId(backup.source_instance, source.id) and backup.source_instance != null) components.hint(@src(), fmt("来源实例：{s}", .{backup.source_instance.?}));
            if (!backupRestorable(backup)) components.hint(@src(), "备份信息不可用，无法安全恢复");
            const info_id = info.data().id;
            const info_rect = info.data().borderRectScale().r;
            info.deinit();
            components.tooltip(@src(), info_id, info_rect, fmt("{s}\n{s}", .{ timestamp(backup.created_ms), caption }));
        }
        const restore = dvui.box(@src(), .{}, .{ .gravity_y = 0.5, .padding = R.all(0), .margin = R.all(0), .background = false });
        const restore_tag = fmt("world-restore-{s}-{s}", .{ backup.id, @tagName(backup.part) });
        const target_available = blk: {
            const folder = backup.source_folder orelse break :blk true;
            for (live_worlds) |world| {
                if (std.mem.eql(u8, world.folder, folder)) break :blk world.access == .available;
            }
            break :blk true;
        };
        const can_restore = enabled and backupRestorable(backup) and target_available;
        const restore_clicked = components.button(@src(), "恢复", .{ .tag = restore_tag, .placement = .footer, .min_width = theme.style.sizing.list_action_width, .enabled = can_restore });
        if (restore_clicked) ui.openBackup(source, backup) catch |err| {
            ui.failure = err;
        };
        restore.deinit();
        row.deinit();
    }
}
