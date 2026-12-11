//! World sidebar, card grid, action bar, previews, and backup list views.
const std = @import("std");
const dvui = @import("dvui");
const config = @import("../../core/config.zig");
const worlds = @import("../../core/worlds.zig");
const worlds_manager = @import("../../application/worlds_manager.zig");
const theme = @import("../theme.zig");
const components = @import("../components.zig");
const i18n = @import("../i18n.zig");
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
    if (doc.instances.len == 0) components.emptyState(@src(), i18n.t().worlds.no_instances);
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
        components.title(@src(), i18n.t().worlds.title);
        if (selectedInstance(doc)) |instance| {
            const subtitle = i18n.fmt(i18n.t().worlds.subtitle_fmt, .{ .instance = instance.name, .count = snapshot.worlds.len });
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
        dvui.labelNoFmt(@src(), if (snapshot.loading) i18n.t().worlds.loading_worlds else i18n.t().worlds.processing_worlds, .{ .align_y = 0.5 }, .{
            .font = theme.captionFont(),
            .color_text = .{ .color = theme.colors.muted },
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = .{ .w = theme.spacing.row_gap },
            .background = false,
        });
        if (components.iconButton(@src(), i18n.t().worlds.cancel_task, dvui.entypo.cross, .{ .standalone = true, .tag = "world-cancel", .enabled = enabled })) ui.cancel_queued = true;
    }
    actions.deinit();
}

fn worldMode(world: worlds.World) []const u8 {
    const w = i18n.t().worlds;
    if (world.metadata.hardcore orelse false) return w.mode_hardcore;
    return switch (world.metadata.game_type orelse -1) {
        0 => w.mode_survival,
        1 => w.mode_creative,
        2 => w.mode_adventure,
        3 => w.mode_spectator,
        else => w.mode_unknown,
    };
}
fn worldStatus(world: worlds.World) ?[]const u8 {
    const w = i18n.t().worlds;
    return switch (world.access) {
        .in_use => w.status_playing,
        .unavailable => w.status_lock_unavailable,
        .available => if (world.metadata_status != .valid) w.status_unreadable else null,
    };
}

fn drawContextMenuItem(id_extra: usize, tag: []const u8, label: []const u8, icon_bytes: []const u8, item_h: f32, enabled: bool, destructive: bool) bool {
    var btn: dvui.ButtonWidget = undefined;
    btn.init(@src(), .{ .grayed = !enabled, .draw_focus = enabled }, .{
        .id_extra = id_extra,
        .tag = tag,
        .role = .menu_item,
        .label = .{ .text = label },
        .expand = .horizontal,
        .min_size_content = .{ .h = item_h },
        .max_size_content = .height(item_h),
        .padding = R.all(0),
        .margin = R.all(0),
        .border = R.all(0),
        .corners = .all(theme.controlRadius()),
        .color_fill = .{ .color = theme.style.colors.transparent },
        .color_fill_hover = .{ .color = if (enabled) theme.style.colors.pressed_surface else theme.style.colors.transparent },
    });
    if (enabled) btn.processEvents();
    theme.surface.buttonBackground(&btn);
    const fg = if (!enabled) theme.colors.muted else if (destructive) theme.colors.danger else theme.colors.foreground;
    {
        const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .both,
            .padding = .{ .x = 12, .w = 12 },
            .margin = R.all(0),
            .background = false,
        });
        defer row.deinit();
        components.fixedIcon(@src(), label, icon_bytes, 15, .{
            .color_text = .{ .color = fg },
            .margin = .{ .w = 10 },
        });
        dvui.labelNoFmt(@src(), label, .{ .align_y = 0.5 }, .{
            .font = theme.bodyFont(),
            .color_text = .{ .color = fg },
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
            .role = .none,
        });
    }
    const clicked = enabled and btn.clicked();
    btn.deinit();
    return clicked;
}

fn drawContextMenu(ui: *Ui, doc: *const config.Document, source: config.Instance, live_worlds: []const worlds.World, enabled: bool, can_view: bool) void {
    if (!ui.context_open) return;
    if (!can_view) {
        ui.closeContextMenu();
        return;
    }

    if (!ui.context_opened_frame) {
        for (dvui.events()) |*event| {
            if (event.evt == .key and event.evt.key.action == .down and event.evt.key.code == .escape) {
                ui.closeContextMenu();
                return;
            }
            if (event.evt == .mouse and event.evt.mouse.action == .press and !ui.context_menu_rect.empty() and !ui.context_menu_rect.contains(event.evt.mouse.p)) {
                ui.closeContextMenu();
                return;
            }
        }
    }
    ui.context_opened_frame = false;

    const target_folder = ui.context_folder orelse {
        ui.closeContextMenu();
        return;
    };
    const world: worlds.World = blk: {
        for (live_worlds) |item| {
            if (std.mem.eql(u8, item.folder, target_folder)) break :blk item;
        }
        ui.closeContextMenu();
        return;
    };

    const can_mutate = enabled and world.access == .available;
    const screen = dvui.windowRect();
    const margin: f32 = 8;
    const item_h: f32 = 36;
    const divider_h: f32 = 9;
    const pad: f32 = 6;
    const chrome_h: f32 = pad * 2 + 2;
    const menu_w: f32 = 176;
    const menu_h: f32 = item_h * 6 + divider_h + chrome_h;

    const x = std.math.clamp(ui.context_pos.x, screen.x + margin, @max(screen.x + margin, screen.x + screen.w - margin - menu_w));
    const y = if (ui.context_pos.y + menu_h <= screen.y + screen.h - margin)
        ui.context_pos.y
    else if (ui.context_pos.y - menu_h >= screen.y + margin)
        ui.context_pos.y - menu_h
    else
        std.math.clamp(ui.context_pos.y, screen.y + margin, @max(screen.y + margin, screen.y + screen.h - margin - menu_h));

    var floating: dvui.FloatingWidget = undefined;
    floating.init(@src(), .{}, .{
        .rect = .{ .x = x, .y = y, .w = menu_w, .h = menu_h },
        .tag = "worlds-context-menu",
        .role = .menu,
        .label = .{ .text = i18n.t().worlds.actions_role },
        .border = R.all(1),
        .corners = .all(theme.controlRadius()),
        .padding = R.all(pad),
        .margin = R.all(0),
        .background = false,
        .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_border = .{ .color = theme.colors.control_outline },
    });
    defer floating.deinit();
    theme.popupBackground(floating.data());
    ui.context_menu_rect = floating.data().borderRectScale().r;

    const menu_col = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .both,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer menu_col.deinit();

    if (drawContextMenuItem(0, "world-backup", i18n.t().worlds.action_backup, dvui.entypo.box, item_h, can_mutate, false)) {
        ui.queueRequest(source, .{ .backup = world.folder }) catch |err| {
            ui.failure = err;
        };
        ui.closeContextMenu();
        return;
    }
    if (drawContextMenuItem(1, "world-copy", i18n.t().worlds.action_copy, dvui.entypo.copy, item_h, can_mutate and doc.instances.len > 1, false)) {
        ui.openWorld(.copy, source, world) catch |err| {
            ui.failure = err;
        };
        ui.closeContextMenu();
        return;
    }
    if (drawContextMenuItem(2, "world-rename", i18n.t().worlds.action_rename, dvui.entypo.pencil, item_h, can_mutate and world.metadata_status == .valid, false)) {
        ui.openWorld(.rename_display, source, world) catch |err| {
            ui.failure = err;
        };
        ui.closeContextMenu();
        return;
    }
    if (drawContextMenuItem(3, "world-rename-folder", i18n.t().worlds.action_rename_folder, dvui.entypo.documents, item_h, can_mutate, false)) {
        ui.openWorld(.rename_folder, source, world) catch |err| {
            ui.failure = err;
        };
        ui.closeContextMenu();
        return;
    }
    if (drawContextMenuItem(4, "world-open", i18n.t().worlds.action_open_dir, dvui.entypo.folder, item_h, can_view, false)) {
        ui.queueDirectoryOpen(source, world.folder) catch |err| {
            ui.failure = err;
        };
        ui.closeContextMenu();
        return;
    }

    const divider = dvui.box(@src(), .{}, .{
        .expand = .horizontal,
        .min_size_content = .{ .h = 1 },
        .max_size_content = .height(1),
        .padding = R.all(0),
        .margin = .{ .x = 8, .y = 4, .w = 8, .h = 4 },
        .background = true,
        .color_fill = .{ .color = theme.colors.outline },
        .role = .none,
    });
    divider.deinit();

    if (drawContextMenuItem(5, "world-delete", i18n.t().common.delete, dvui.entypo.trash, item_h, can_mutate, true)) {
        ui.openWorld(.delete, source, world) catch |err| {
            ui.failure = err;
        };
        ui.closeContextMenu();
        return;
    }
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
        if (components.shouldAlert(ui.failure, &ui.alerted_failure)) |err| components.alert(@src(), i18n.t().worlds.op_failed_title, failureText(err));
        if (components.shouldAlert(snapshot.failure, &ui.alerted_snapshot_failure)) |err| components.alert(@src(), i18n.t().worlds.load_failed_title, failureText(err));
        components.emptyState(@src(), if (doc.instances.len == 0) i18n.t().worlds.no_instances else if (ui.entry_refresh_pending) i18n.t().worlds.loading_worlds else i18n.t().worlds.select_instance_hint);
        return;
    };
    const desired = selectedInstance(doc);
    const current = if (desired) |v| sameInstance(v, source) else false;
    if (!current) {
        components.text(@src(), i18n.t().worlds.switching_instance, theme.colors.muted);
        return;
    }
    const can_view = controls_enabled and !ui.select_queued and ui.draft == null;
    const enabled = can_view and !snapshot.worker_active;
    var selected_world: ?worlds.World = null;
    for (snapshot.worlds) |world| {
        if (sameId(ui.selected_world, world.folder)) {
            selected_world = world;
            break;
        }
    }
    drawBackups(ui, source, selected_world, snapshot.backups, snapshot.worlds, enabled);
    {
        const scroll = components.scrollBody(@src());
        defer scroll.deinit();
        if (components.shouldAlert(ui.failure, &ui.alerted_failure)) |err| components.alert(@src(), i18n.t().worlds.op_failed_title, failureText(err));
        if (components.shouldAlert(snapshot.failure, &ui.alerted_snapshot_failure)) |err| components.alert(@src(), i18n.t().worlds.load_failed_title, failureText(err));
        if (snapshot.worlds.len == 0 and !snapshot.loading) components.emptyState(@src(), i18n.t().worlds.empty_worlds);
        var budget: usize = preview_limit;
        {
            const minimum_width = worldCardMinWidth();
            var grid = card_grid.init(@src(), snapshot.worlds.len, .{ .min_width = minimum_width, .max_columns = 2, .row_height = theme.style.cards.world_height, .tag = "world-card-grid" });
            defer grid.deinit();
            for (snapshot.worlds, 0..) |world, index| {
                const selected = sameId(ui.selected_world, world.folder);
                if (selected) selected_world = world;
                const slot = grid.cell(@src(), index, world.folder);
                if (drawWorldCard(@src(), world, snapshot.previews, &budget, grid.cardWidth(index), minimum_width, selected, can_view, false)) {
                    ui.selectWorld(world.folder) catch |err| {
                        ui.failure = err;
                    };
                    selected_world = world;
                }
                if (can_view) {
                    const card_rect = slot.data().borderRectScale().r;
                    for (dvui.events()) |*event| {
                        if (!event.handled and event.evt == .mouse and event.evt.mouse.action == .press and event.evt.mouse.button == .right and card_rect.contains(event.evt.mouse.p)) {
                            event.handle(@src(), slot.data());
                            ui.selectWorld(world.folder) catch |err| {
                                ui.failure = err;
                            };
                            selected_world = world;
                            const window_scale = dvui.windowRectScale();
                            const pos: dvui.Point.Natural = .cast(window_scale.pointFromPhysical(event.evt.mouse.p));
                            ui.openContextMenu(world.folder, pos) catch |err| {
                                ui.failure = err;
                            };
                            break;
                        }
                    }
                }
                slot.deinit();
            }
        }
    }
    drawContextMenu(ui, doc, source, snapshot.worlds, enabled, can_view);
}

fn backupMatchesFilter(backup: worlds.Backup, selected_world: ?worlds.World, live_worlds: []const worlds.World) bool {
    if (selected_world) |world| {
        const folder = backup.source_folder orelse return false;
        return std.mem.eql(u8, folder, world.folder);
    }
    // When no world is selected, surface only orphaned backups (deleted/renamed worlds) so they remain restorable.
    const folder = backup.source_folder orelse return true;
    for (live_worlds) |world| {
        if (std.mem.eql(u8, world.folder, folder)) return false;
    }
    return true;
}

fn drawBackups(ui: *Ui, source: config.Instance, selected_world: ?worlds.World, backups: []const worlds.Backup, live_worlds: []const worlds.World, enabled: bool) void {
    var count: usize = 0;
    for (backups) |backup| {
        if (backupMatchesFilter(backup, selected_world, live_worlds)) count += 1;
    }
    if (count == 0) return;

    // Reserve the backup dock before the world list expands into the remaining space.
    const compact_height = dvui.windowRect().h < theme.style.layout.compact_height;
    const panel_title = if (selected_world != null) i18n.fmt(i18n.t().worlds.backups_title_fmt, .{ .count = count }) else i18n.fmt(i18n.t().worlds.deleted_backups_title_fmt, .{ .count = count });
    const section = components.disclosurePanel(@src(), "world-backups-toggle", panel_title, &ui.backups_expanded, .{ .tag = "world-backups", .gravity_y = 1, .margin = .{ .y = if (compact_height) theme.spacing.detail_gap else theme.spacing.section_gap } });
    defer section.deinit();
    const compact = section.data().contentRect().w < theme.style.layout.world_compact_width;
    if (!ui.backups_expanded) return;

    // At the minimum supported window height, keep both scroll regions usable.
    const recovery_height: f32 = if (compact_height) theme.style.layout.recovery_compact_height else @min(theme.style.layout.recovery_max_height, dvui.windowRect().h * theme.style.layout.recovery_height_share);
    const list = components.scrollArea(@src(), .{ .horizontal = .none }, .{ .tag = "world-recovery-list", .expand = .horizontal, .max_size_content = .{ .w = 0, .h = recovery_height }, .padding = R.all(0), .margin = R.all(0), .background = false });
    defer list.deinit();
    for (backups) |backup| {
        if (!backupMatchesFilter(backup, selected_world, live_worlds)) continue;
        const row = theme.surface.box(@src(), .{ .dir = .horizontal }, .{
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
                i18n.fmt(i18n.t().worlds.backup_record_fmt, .{ .op = operationText(backup.operation), .id = backup.id });
            dvui.labelNoFmt(@src(), caption, .{ .ellipsize = true }, .{ .font = theme.captionFont(), .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = R.all(0), .background = false, .color_text = .{ .color = theme.colors.muted } });
            if (backup.part == .overwritten) components.hint(@src(), if (compact) i18n.t().worlds.part_overwritten_compact else i18n.t().worlds.part_overwritten);
            if (!sameId(backup.source_instance, source.id) and backup.source_instance != null) components.hint(@src(), i18n.fmt(i18n.t().worlds.source_instance_fmt, .{ .id = backup.source_instance.? }));
            if (!backupRestorable(backup)) components.hint(@src(), i18n.t().worlds.backup_unrestorable);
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
        const restore_clicked = components.button(@src(), i18n.t().common.restore, .{ .tag = restore_tag, .placement = .footer, .min_width = theme.style.sizing.list_action_width, .enabled = can_restore });
        if (restore_clicked) ui.openBackup(source, backup) catch |err| {
            ui.failure = err;
        };
        restore.deinit();
        row.deinit();
    }
}

pub const PickerAction = union(enum) {
    none,
    select: ?[]const u8,
};

fn worldCardMinWidth() f32 {
    const text_inset = theme.style.cards.world_preview + 2 * theme.spacing.panel_compact_padding + theme.spacing.card_gap + theme.sizing.selection_diameter + theme.spacing.detail_gap;
    return @max(theme.style.layout.world_min_width, text_inset + theme.captionFont().textSize(i18n.t().worlds.last_played_sample).w);
}

fn drawWorldCard(
    src: std.builtin.SourceLocation,
    world: worlds.World,
    previews: []const worlds_manager.Preview,
    budget: *usize,
    card_width: f32,
    minimum_width: f32,
    selected: bool,
    enabled: bool,
    show_check: bool,
) bool {
    const date = if (world.metadata.last_played_ms) |ms| timestamp(ms) else i18n.t().worlds.unknown;
    const full_description = if (world.access == .in_use)
        i18n.fmt(i18n.t().worlds.card_desc_compact_fmt, .{ .folder = world.folder, .mode = worldMode(world) })
    else
        i18n.fmt(i18n.t().worlds.card_desc_fmt, .{ .folder = world.folder, .mode = worldMode(world), .date = date });
    const description = if (card_width < minimum_width)
        if (world.access == .in_use)
            fmt("{s}\n{s}", .{ world.folder, worldMode(world) })
        else
            fmt("{s}\n{s}\n{s}", .{ world.folder, worldMode(world), date })
    else
        full_description;
    return components.selectionCard(src, world.folder, world.displayName(), .{
        .selected = selected,
        .enabled = enabled,
        .width = card_width,
        .stretch = true,
        .bounded_text = true,
        .height = theme.style.cards.world_height,
        .tooltip = full_description,
        .avatar_text = i18n.t().worlds.avatar_letter,
        .avatar_source = previewSource(world.folder, previews, budget),
        .avatar_size = theme.style.cards.world_preview,
        .avatar_radius = theme.controlRadius(),
        .avatar_tag = fmt("world-preview-{s}", .{world.folder}),
        .description = description,
        .status = worldStatus(world),
        .status_color = theme.colors.warning,
        .tag = fmt("world-card-{s}", .{world.folder}),
        .show_check = show_check,
    });
}

/// Shared launch-target world card for the Home sidebar.
pub fn drawSidebarTarget(
    src: std.builtin.SourceLocation,
    doc: *const config.Document,
    instance: config.Instance,
    manager: *worlds_manager.Manager,
    width: f32,
    active: bool,
) bool {
    const snapshot = manager.snapshot();
    const matched = if (snapshot.instance) |current| sameInstance(current, instance) else false;
    var title: []const u8 = i18n.t().worlds.choose_world;
    var description: []const u8 = if (!matched or snapshot.loading)
        i18n.t().worlds.loading_worlds
    else if (snapshot.worlds.len == 0)
        i18n.t().worlds.no_worlds
    else
        i18n.t().worlds.no_auto_join;
    var avatar_source: ?dvui.ImageSource = null;
    var avatar_text: ?[]const u8 = null;
    var avatar_tag: ?[]const u8 = null;
    if (doc.selected_world) |folder| {
        title = folder;
        description = i18n.t().worlds.auto_join_desc;
        avatar_text = i18n.t().worlds.avatar_letter;
        avatar_tag = fmt("sidebar-world-preview-{s}", .{folder});
        if (matched) {
            var budget: usize = preview_limit;
            for (snapshot.worlds) |world| {
                if (!std.mem.eql(u8, world.folder, folder)) continue;
                title = world.displayName();
                avatar_source = previewSource(world.folder, snapshot.previews, &budget);
                break;
            }
        }
    }
    return components.selectionCard(src, "sidebar-world-target", title, .{
        .selected = active,
        .width = width,
        .description = description,
        .avatar_text = avatar_text,
        .avatar_source = avatar_source,
        .avatar_size = theme.style.cards.avatar,
        .avatar_radius = theme.controlRadius(),
        .avatar_tag = avatar_tag,
        .tag = "sidebar-world-target",
        .show_check = false,
        .nested = true,
    });
}

/// Right-side world picker for Quick Play Singleplayer, reusing the world management card grid.
pub fn drawPicker(
    doc: *const config.Document,
    instance: config.Instance,
    manager: *worlds_manager.Manager,
    enabled: bool,
    failure: ?anyerror,
) PickerAction {
    components.title(@src(), i18n.t().worlds.choose_world);
    return drawPickerBody(doc.selected_world, instance, manager, enabled, failure);
}

/// Reusable world picker body for both the legacy panel and full-screen overlay modals.
pub fn drawPickerBody(
    selected_world: ?[]const u8,
    instance: config.Instance,
    manager: *worlds_manager.Manager,
    enabled: bool,
    failure: ?anyerror,
) PickerAction {
    const snapshot = manager.snapshot();
    const matched = if (snapshot.instance) |current| sameInstance(current, instance) else false;
    components.hint(@src(), i18n.fmt(i18n.t().worlds.picker_hint_fmt, .{ .instance = instance.name }));
    if (failure) |err| components.hint(@src(), i18n.fmt(i18n.t().worlds.select_failed_fmt, .{ .err = @errorName(err) }));
    _ = dvui.spacer(@src(), .{ .min_size_content = .{ .h = theme.spacing.row_gap } });
    const scroll = components.scrollBody(@src());
    defer scroll.deinit();
    var action: PickerAction = .none;
    const width = dvui.parentGet().data().contentRect().w;
    if (components.selectionCard(@src(), "world-picker-none", i18n.t().worlds.no_auto_join, .{
        .selected = selected_world == null,
        .enabled = enabled,
        .width = width,
        .description = i18n.t().worlds.stay_main_menu_desc,
        .tag = "world-picker-none",
        .show_check = true,
    })) action = .{ .select = null };
    _ = dvui.spacer(@src(), .{ .min_size_content = .{ .h = theme.spacing.card_gap } });
    if (!matched or snapshot.loading) {
        components.hint(@src(), i18n.t().worlds.loading_worlds);
    } else if (snapshot.failure) |err| {
        components.hint(@src(), i18n.fmt(i18n.t().worlds.load_failed_fmt, .{ .err = failureText(err) }));
    } else if (snapshot.worlds.len == 0) {
        components.emptyState(@src(), i18n.t().worlds.empty_worlds);
    } else {
        var budget: usize = preview_limit;
        const minimum_width = worldCardMinWidth();
        var grid = card_grid.init(@src(), snapshot.worlds.len, .{
            .min_width = minimum_width,
            .max_columns = 2,
            .row_height = theme.style.cards.world_height,
            .tag = "world-picker-grid",
        });
        defer grid.deinit();
        for (snapshot.worlds, 0..) |world, index| {
            const slot = grid.cell(@src(), index, world.folder);
            defer slot.deinit();
            const selected = sameId(selected_world, world.folder);
            if (drawWorldCard(@src(), world, snapshot.previews, &budget, grid.cardWidth(index), minimum_width, selected, enabled, true)) {
                action = .{ .select = world.folder };
            }
        }
    }
    if (!enabled) components.hint(@src(), i18n.t().worlds.picker_locked_hint);
    return action;
}
