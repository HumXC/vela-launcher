const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const tasks = @import("../core/tasks.zig");
const theme = @import("theme.zig");
const components = @import("components.zig");
const i18n = @import("i18n.zig");
const R = dvui.Rect;
const recent_limit = 3;

pub fn localizeTitleAlloc(a: std.mem.Allocator, raw: []const u8) []const u8 {
    const tr = i18n.t().tasks;
    if (std.mem.startsWith(u8, raw, "安装资源 · ")) {
        return i18n.fmtAlloc(a, tr.title_install_content_fmt, .{ .target = raw["安装资源 · ".len..] });
    }
    if (std.mem.eql(u8, raw, "导入整合包")) return tr.title_import_pack;
    if (std.mem.startsWith(u8, raw, "恢复资源安装 · ")) {
        return i18n.fmtAlloc(a, tr.title_recover_content_fmt, .{ .target = raw["恢复资源安装 · ".len..] });
    }
    if (std.mem.startsWith(u8, raw, "运行游戏 · ")) {
        return i18n.fmtAlloc(a, tr.title_launch_game_fmt, .{ .target = raw["运行游戏 · ".len..] });
    }
    if (std.mem.eql(u8, raw, "运行游戏")) return tr.title_launch_game;
    if (std.mem.startsWith(u8, raw, "创建实例 · ")) {
        return i18n.fmtAlloc(a, tr.title_create_instance_fmt, .{ .target = raw["创建实例 · ".len..] });
    }
    if (std.mem.startsWith(u8, raw, "删除实例 · ")) {
        return i18n.fmtAlloc(a, tr.title_delete_instance_fmt, .{ .target = raw["删除实例 · ".len..] });
    }
    if (std.mem.startsWith(u8, raw, "下载 Java ")) {
        return i18n.fmtAlloc(a, tr.title_download_java_fmt, .{ .rest = raw["下载 Java ".len..] });
    }
    if (std.mem.eql(u8, raw, "备份存档")) return tr.title_backup_world;
    if (std.mem.eql(u8, raw, "复制存档")) return tr.title_copy_world;
    if (std.mem.eql(u8, raw, "修改存档名称")) return tr.title_rename_world_display;
    if (std.mem.eql(u8, raw, "重命名存档目录")) return tr.title_rename_world_folder;
    if (std.mem.eql(u8, raw, "恢复存档")) return tr.title_restore_world;
    if (std.mem.eql(u8, raw, "备份并删除存档")) return tr.title_delete_world;
    return raw;
}

fn localizeTitle(raw: []const u8) []const u8 {
    return localizeTitleAlloc(dvui.currentWindow().arena(), raw);
}

pub const Options = struct {
    max_visible_rows: u8 = 2,
    compact: bool = false,
};

pub const Summary = struct {
    active_count: usize = 0,
    finished_count: usize = 0,
    failed_count: usize = 0,
    top_title: ?[]const u8 = null,
    top_state: ?tasks.State = null,
    top_progress: tasks.Progress = .{ .stage = .queued, .completed = 0, .total = null },
};

pub fn summarize(registry: *const tasks.Registry) Summary {
    const entries = registry.tasks();
    var out: Summary = .{};
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const entry = entries[i];
        if (!entry.primary) continue;
        const is_act = active(entry.state);
        if (is_act) {
            out.active_count += 1;
            if (out.top_title == null or (out.top_state != null and !active(out.top_state.?))) {
                out.top_title = localizeTitle(entry.title);
                out.top_state = entry.state;
                out.top_progress = entry.progress();
            }
        } else {
            out.finished_count += 1;
            if (out.top_title == null) {
                out.top_title = localizeTitle(entry.title);
                out.top_state = entry.state;
                out.top_progress = entry.progress();
            }
        }
        if (entry.state == .failed) out.failed_count += 1;
    }
    return out;
}

pub fn formatStripStatus(summary: Summary) []const u8 {
    const tr = i18n.t().tasks;
    const st = summary.top_state orelse return tr.idle;
    if (active(st)) {
        if (summary.top_progress.total) |total| {
            if (total > 0) {
                const pct: usize = @intFromFloat(@round(fraction(summary.top_progress) * 100));
                return components.fmt("{s} · {d}%", .{ stageName(summary.top_progress.stage), pct });
            }
        }
        return components.fmt("{s} · {s}", .{ stateName(st), stageName(summary.top_progress.stage) });
    }
    return stateName(st);
}

pub const DrawerAction = union(enum) {
    open_instance: []const u8,
    open_logs: ?[]const u8,
    resume_task: struct { task_id: u64, persistence_key: []const u8 },
    abandon_task: struct { task_id: u64, persistence_key: ?[]const u8 },
};

fn active(state: tasks.State) bool {
    return switch (state) {
        .queued, .running, .paused, .canceling => true,
        .canceled, .succeeded, .failed => false,
    };
}

fn stateName(state: tasks.State) []const u8 {
    const t = i18n.t().tasks;
    return switch (state) {
        .queued => t.state_queued,
        .running => t.state_running,
        .paused => t.state_paused,
        .canceling => t.state_canceling,
        .canceled => t.state_canceled,
        .succeeded => t.state_succeeded,
        .failed => t.state_failed,
    };
}

fn stageName(stage: tasks.Stage) []const u8 {
    const t = i18n.t().tasks;
    return switch (stage) {
        .queued => t.stage_queued,
        .metadata => t.stage_metadata,
        .downloading => t.stage_downloading,
        .verifying => t.stage_verifying,
        .extracting => t.stage_extracting,
        .installing => t.stage_installing,
        .scanning => t.stage_scanning,
        .backing_up => t.stage_backing_up,
        .restoring => t.stage_restoring,
        .copying => t.stage_copying,
        .launching => t.stage_launching,
        .playing => t.stage_playing,
        .finalizing => t.stage_finalizing,
    };
}

fn fraction(progress: tasks.Progress) f32 {
    const total = progress.total orelse return 0;
    if (total == 0) return 0;
    return @as(f32, @floatFromInt(@min(progress.completed, total))) / @as(f32, @floatFromInt(total));
}

fn rowFont(options: Options) dvui.Font {
    _ = options;
    return theme.bodyFont();
}

fn rowHeight(options: Options) f32 {
    const body = rowFont(options);
    return 2 * body.lineHeight() + theme.captionFont().textHeight() + theme.spacing.panel_padding;
}

fn drawRow(task: *tasks.Task, options: Options) !bool {
    const body = rowFont(options);
    const small = theme.captionFont();
    const height = rowHeight(options);
    const title_height = 2 * body.lineHeight();
    const arena = dvui.currentWindow().arena();
    const row = dvui.box(@src(), .{}, .{ .tag = try std.fmt.allocPrint(arena, "task-{d}-row", .{task.id}), .id_extra = @truncate(task.id), .expand = .horizontal, .min_size_content = .{ .h = height }, .max_size_content = .height(height), .padding = R.all(0), .margin = R.all(0) });
    defer row.deinit();
    const width = row.data().contentRect().w;
    const details_width = @max(0, width - theme.sizing.task_icon_button - theme.spacing.list_row_padding);
    // Explicit tracks keep wrapped titles from taking space reserved for status and controls.
    {
        const display_title = localizeTitleAlloc(arena, task.title);
        var end: usize = display_title.len;
        _ = body.textSizeEx(display_title, .{ .max_width = details_width, .end_idx = &end, .end_metric = .before });
        const text = if (end > 0 and end < display_title.len and display_title[end - 1] != '\n') blk: {
            const space = std.mem.lastIndexOfScalar(u8, display_title[0..end], ' ');
            const split = if (space) |index| if (index > 0) index else end else end;
            const next = split + @intFromBool(display_title[split] == ' ');
            break :blk try std.fmt.allocPrint(arena, "{s}\n{s}", .{ display_title[0..split], display_title[next..] });
        } else display_title;
        dvui.labelNoFmt(@src(), text, .{}, .{ .tag = try std.fmt.allocPrint(arena, "task-{d}-title", .{task.id}), .rect = .{ .x = 0, .y = theme.spacing.list_row_padding / 2, .w = details_width, .h = title_height }, .font = body, .padding = R.all(0), .margin = R.all(0) });
    }
    const progress = task.progress();
    const tr = i18n.t().tasks;
    const status = if (task.state == .failed)
        i18n.fmtAlloc(arena, tr.failed_reason, .{ .reason = if (task.failure) |failure| @errorName(failure) else tr.unknown_error })
    else if (active(task.state))
        if (progress.total) |total|
            try std.fmt.allocPrint(arena, "{s} · {s} · {d}/{d}", .{ stateName(task.state), stageName(progress.stage), progress.completed, total })
        else
            try std.fmt.allocPrint(arena, "{s} · {s} · {d}", .{ stateName(task.state), stageName(progress.stage), progress.completed })
    else
        stateName(task.state);
    dvui.labelNoFmt(@src(), status, .{}, .{ .tag = try std.fmt.allocPrint(arena, "task-{d}-status", .{task.id}), .rect = .{ .x = 0, .y = theme.spacing.row_gap + title_height, .w = details_width, .h = small.textHeight() }, .font = small, .color_text = .{ .color = if (task.state == .failed) theme.colors.danger else theme.colors.muted }, .padding = R.all(0), .margin = R.all(0) });
    dvui.progress(@src(), .{ .percent = if (task.state == .succeeded) 1 else fraction(progress), .color = if (task.state == .failed) theme.colors.danger else null }, .{ .tag = try std.fmt.allocPrint(arena, "task-{d}-progress", .{task.id}), .rect = .{ .x = 0, .y = height - theme.spacing.list_row_padding, .w = details_width, .h = theme.style.feedback.compact_progress_height }, .padding = R.all(0), .margin = R.all(0), .border = R.all(0), .corners = .all(theme.style.feedback.compact_progress_height / 2) });
    const side = theme.sizing.task_icon_button;
    const bounds: R = .{ .x = @max(0, width - side), .y = (height - side) / 2, .w = side, .h = side };
    if (task.state == .queued or task.state == .running)
        return components.iconButton(@src(), tr.cancel_task, dvui.entypo.cross, .{ .variant = .ghost, .rect = bounds, .size = side, .tag = try std.fmt.allocPrint(arena, "task-{d}-cancel", .{task.id}) });
    if (!active(task.state))
        return components.iconButton(@src(), tr.dismiss_notice, dvui.entypo.cross, .{ .variant = .ghost, .rect = bounds, .size = side, .tag = try std.fmt.allocPrint(arena, "task-{d}-dismiss", .{task.id}) });
    return false;
}

const Counts = struct { active: usize = 0, recent: usize = 0 };
fn counts(entries: []const *tasks.Task) Counts {
    var result: Counts = .{};
    for (entries) |entry| {
        if (active(entry.state)) result.active += 1 else result.recent = @min(recent_limit, result.recent + 1);
    }
    return result;
}

fn viewportSize(total: usize, height: f32, options: Options) struct { min: f32, max: f32 } {
    const budget = @max(@as(usize, 1), options.max_visible_rows);
    return .{ .min = @as(f32, @floatFromInt(@min(total, budget))) * height, .max = @as(f32, @floatFromInt(budget)) * height };
}

/// Main thread only. Draw all active tasks and the three newest terminal entries.
pub fn draw(registry: *tasks.Registry) !void {
    try drawWithOptions(registry, .{});
}

/// The viewport budget never limits task history or active entries.
/// Cancellation and dismissal run after every section widget closes; IDs outlive row borrows.
pub fn drawWithOptions(registry: *tasks.Registry, options: Options) !void {
    const entries = registry.tasks();
    const count = counts(entries);
    const Action = union(enum) { cancel: u64, dismiss: u64 };
    var actions: std.ArrayList(Action) = .empty;
    const arena = dvui.currentWindow().arena();
    {
        const section = dvui.box(@src(), .{}, .{ .tag = "task-section", .expand = .horizontal, .padding = R.all(0), .margin = .{ .y = if (options.compact) theme.spacing.row_gap else theme.spacing.group_gap } });
        defer section.deinit();
        const tr = i18n.t().tasks;
        dvui.labelNoFmt(@src(), tr.section_heading, .{}, .{ .tag = "task-heading", .font = theme.headingFont(), .expand = .horizontal, .padding = R.all(0), .margin = .{ .h = if (options.compact) theme.spacing.detail_gap else theme.spacing.row_gap } });
        const total = count.active + count.recent;
        if (total == 0) {
            dvui.labelNoFmt(@src(), tr.no_tasks, .{}, .{ .color_text = .{ .color = theme.colors.muted }, .padding = R.all(0), .margin = R.all(0) });
        } else {
            const height = rowHeight(options);
            const size = viewportSize(total, height, options);
            const scroll = components.scrollArea(@src(), .{}, .{ .tag = "task-viewport", .expand = .horizontal, .min_size_content = .{ .h = size.min }, .max_size_content = .height(size.max), .background = false, .border = R.all(0), .padding = R.all(0), .margin = R.all(0) });
            defer scroll.deinit();
            // Overscan one row in each direction, keeping widgets bounded by viewport size.
            const first = @min(total, @as(usize, @intFromFloat(@floor(@max(0, scroll.si.viewport.y) / height))) -| 1);
            const visible = @as(usize, @intFromFloat(@ceil(@max(height, scroll.si.viewport.h) / height))) + 3;
            const end = @min(total, first +| visible);
            if (first > 0) _ = dvui.spacer(@src(), .{ .min_size_content = .{ .h = @as(f32, @floatFromInt(first)) * height } });
            var row_index: usize = 0;
            var recent: usize = 0;
            for ([_]bool{ true, false }) |show_active| {
                var index = entries.len;
                while (index > 0) {
                    index -= 1;
                    const entry = entries[index];
                    if (active(entry.state) != show_active) continue;
                    if (!show_active) {
                        if (recent == recent_limit) break;
                        recent += 1;
                    }
                    if (row_index >= first and row_index < end) {
                        if (try drawRow(entry, options)) {
                            const action: Action = if (active(entry.state)) .{ .cancel = entry.id } else .{ .dismiss = entry.id };
                            try actions.append(arena, action);
                        }
                    }
                    row_index += 1;
                }
            }
            if (end < total) _ = dvui.spacer(@src(), .{ .min_size_content = .{ .h = @as(f32, @floatFromInt(total - end)) * height } });
        }
    }
    for (actions.items) |action| switch (action) {
        .cancel => |id| _ = registry.cancel(id),
        .dismiss => |id| _ = registry.dismiss(id),
    };
}

const DrawerCardItem = struct {
    id: u64,
    title: []const u8,
    state: tasks.State,
    progress: tasks.Progress,
    capabilities: tasks.Capabilities = .{},
    action_kind: tasks.ActionKind = .none,
    action_target: ?[]const u8 = null,
    failure_name: ?[]const u8,
};

const CardClick = enum { none, close, pause, resume_task, open_action };

fn drawSubtleIconButton(src: std.builtin.SourceLocation, tip: []const u8, tag: []const u8, icon: []const u8, side: f32, icon_size: f32) bool {
    var btn: dvui.ButtonWidget = undefined;
    btn.init(src, .{ .draw_focus = false }, .{
        .tag = tag,
        .label = .{ .text = tip },
        .gravity_x = 1,
        .gravity_y = 0.5,
        .min_size_content = dvui.Size.all(side),
        .max_size_content = .size(dvui.Size.all(side)),
        .padding = R.all(0),
        .margin = .{ .x = 4 },
        .border = R.all(0),
        .corners = .all(side / 2),
        .background = true,
        .color_fill = .{ .color = theme.style.colors.transparent },
        .color_fill_hover = .{ .color = theme.colors.selected_surface },
        .color_fill_press = .{ .color = theme.colors.pressed_surface },
    });
    btn.processEvents();
    theme.surface.buttonBackground(&btn);
    components.fixedIcon(@src(), tip, icon, icon_size, .{
        .gravity_x = 0.5,
        .gravity_y = 0.5,
        .color_text = .{ .color = if (btn.hovered() or btn.pressed()) theme.colors.foreground else theme.colors.muted },
    });
    const clicked = btn.clicked();
    const id = btn.data().id;
    const rect = btn.data().borderRectScale().r;
    btn.deinit();
    components.tooltip(src, id, rect, tip);
    return clicked;
}

fn drawDrawerCard(item: DrawerCardItem, id_extra: usize) CardClick {
    const is_active = active(item.state);
    const card = theme.panel(@src(), .{ .dir = .vertical }, .{
        .id_extra = id_extra,
        .tag = components.fmt("task-drawer-card-{d}", .{item.id}),
        .expand = .horizontal,
        .max_size_content = .width(0),
        .padding = .{ .x = 12, .w = 12, .y = 10, .h = 10 },
        .margin = .{ .h = 8 },
        .border = R.all(1),
        .corners = .all(theme.cardRadius()),
        .background = true,
        .color_fill = .{ .color = theme.colors.surface },
        .color_border = .{ .color = if (item.state == .failed) theme.colors.danger else theme.colors.outline },
    });
    defer card.deinit();

    const tr = i18n.t().tasks;
    const status_text = if (item.state == .failed)
        i18n.fmt(tr.failed_reason, .{ .reason = item.failure_name orelse tr.unknown_error })
    else if (item.state == .paused)
        tr.paused_hint
    else if (is_active)
        if (item.progress.total) |total|
            components.fmt("{s} · {s} ({d}/{d})", .{ stateName(item.state), stageName(item.progress.stage), item.progress.completed, total })
        else
            components.fmt("{s} · {s}", .{ stateName(item.state), stageName(item.progress.stage) })
    else
        stateName(item.state);
    const status_color = switch (item.state) {
        .failed => theme.colors.danger,
        .succeeded => theme.colors.accent,
        else => theme.colors.muted,
    };

    var result: CardClick = .none;
    if (is_active) {
        const top_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = .{ .h = 4 },
            .background = false,
        });
        if (item.capabilities.cancelable and (item.state == .queued or item.state == .running or item.state == .paused)) {
            const close_tip = if (item.action_kind == .open_logs) tr.stop_game else if (item.state == .paused) tr.abandon_task else tr.cancel_task;
            if (drawSubtleIconButton(@src(), close_tip, components.fmt("task-drawer-cancel-{d}", .{item.id}), dvui.entypo.cross, 24, 13)) result = .close;
        }
        if (item.action_kind == .open_logs) {
            if (drawSubtleIconButton(@src(), tr.view_logs, components.fmt("task-drawer-logs-{d}", .{item.id}), dvui.entypo.list, 24, 13)) result = .open_action;
        }
        if (item.capabilities.pausable) {
            if (item.state == .paused) {
                if (drawSubtleIconButton(@src(), tr.resume_task, components.fmt("task-drawer-resume-{d}", .{item.id}), dvui.entypo.controller_play, 24, 13)) result = .resume_task;
            } else if (item.state == .running or item.state == .queued) {
                const pause_icon = if (@hasDecl(dvui.entypo, "controller_pause")) dvui.entypo.controller_pause else dvui.entypo.controller_stop;
                if (drawSubtleIconButton(@src(), tr.pause_task, components.fmt("task-drawer-pause-{d}", .{item.id}), pause_icon, 24, 13)) result = .pause;
            }
        }
        dvui.labelNoFmt(@src(), item.title, .{ .ellipsize = true, .align_y = 0.5 }, .{
            .font = theme.bodyFont(),
            .expand = .horizontal,
            .max_size_content = .width(0),
            .gravity_y = 0.5,
            .background = false,
            .padding = R.all(0),
            .margin = R.all(0),
        });
        top_row.deinit();

        const meta_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = .{ .h = 8 },
            .background = false,
        });
        if (item.progress.total) |total| {
            if (total > 0) {
                const pct: usize = @intFromFloat(@round(fraction(item.progress) * 100));
                dvui.labelNoFmt(@src(), components.fmt("{d}%", .{pct}), .{ .align_y = 0.5 }, .{
                    .font = theme.captionFont(),
                    .gravity_x = 1,
                    .gravity_y = 0.5,
                    .color_text = .{ .color = theme.colors.accent },
                    .background = false,
                    .padding = R.all(0),
                    .margin = .{ .x = 8 },
                });
            }
        }
        dvui.labelNoFmt(@src(), status_text, .{ .ellipsize = true, .align_y = 0.5 }, .{
            .font = theme.captionFont(),
            .expand = .horizontal,
            .max_size_content = .width(0),
            .gravity_y = 0.5,
            .color_text = .{ .color = status_color },
            .background = false,
            .padding = R.all(0),
            .margin = R.all(0),
        });
        meta_row.deinit();

        if (!item.capabilities.indeterminate and item.state != .paused) {
            dvui.progress(@src(), .{
                .percent = fraction(item.progress),
                .color = theme.colors.accent,
            }, .{
                .expand = .horizontal,
                .min_size_content = .height(6),
                .max_size_content = .height(6),
                .padding = R.all(0),
                .margin = R.all(0),
                .border = R.all(0),
                .corners = .all(3),
            });
        }
    } else {
        const body_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        if (drawSubtleIconButton(@src(), tr.dismiss_record, components.fmt("task-drawer-dismiss-{d}", .{item.id}), dvui.entypo.cross, 24, 13)) result = .close;
        const info_col = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        dvui.labelNoFmt(@src(), item.title, .{ .ellipsize = true }, .{
            .font = theme.bodyFont(),
            .expand = .horizontal,
            .max_size_content = .width(0),
            .background = false,
            .padding = R.all(0),
            .margin = .{ .h = 4 },
        });
        dvui.labelNoFmt(@src(), status_text, .{ .ellipsize = true }, .{
            .font = theme.captionFont(),
            .expand = .horizontal,
            .max_size_content = .width(0),
            .color_text = .{ .color = status_color },
            .background = false,
            .padding = R.all(0),
            .margin = R.all(0),
        });
        info_col.deinit();
        body_row.deinit();
        if ((item.state == .succeeded or (item.state == .failed and item.action_kind == .open_logs)) and item.action_kind != .none) {
            const action_label = switch (item.action_kind) {
                .open_instance => tr.open_instance,
                .open_logs => tr.view_logs,
                .none => "",
            };
            const action_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = R.all(0),
                .margin = .{ .y = 8 },
                .background = false,
            });
            if (components.button(@src(), action_label, .{
                .gravity_x = 1,
                .min_width = 0,
                .tag = components.fmt("task-drawer-open-{d}", .{item.id}),
            })) result = .open_action;
            action_row.deinit();
        }
    }

    return result;
}

pub const EmbeddedResult = struct {
    action: ?DrawerAction = null,
    scrollable: bool = false,
};

/// Renders the embedded background task list directly inside a Home workspace tile.
pub fn drawEmbeddedContent(registry: *tasks.Registry, tile_id: u32, inner_w: f32, inner_h: f32, interactive: bool) EmbeddedResult {
    if (builtin.is_test) return .{};

    const entries = registry.tasks();
    var active_count: usize = 0;
    var finished_count: usize = 0;
    for (entries) |entry| {
        if (!entry.primary) continue;
        if (active(entry.state)) active_count += 1 else finished_count += 1;
    }

    const Action = union(enum) { cancel: u64, pause: u64, dismiss: u64, clear_finished };
    var pending_action: ?Action = null;
    var nav_action: ?DrawerAction = null;
    const tr = i18n.t().tasks;

    // Header row
    {
        const header_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = .{ .h = 6 },
            .background = false,
        });
        defer header_row.deinit();

        if (finished_count > 0 and interactive) {
            if (drawSubtleIconButton(@src(), tr.clear_finished, components.fmt("task-tile-clear-{d}", .{tile_id}), dvui.entypo.trash, 24, 13)) {
                pending_action = .clear_finished;
            }
        }

        const title_col = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer title_col.deinit();

        dvui.labelNoFmt(@src(), tr.title, .{ .ellipsize = true }, .{
            .font = if (inner_w >= 180) theme.headingFont() else theme.bodyFont(),
            .expand = .horizontal,
            .max_size_content = .width(0),
            .background = false,
            .padding = R.all(0),
            .margin = R.all(0),
        });
        if (inner_h >= 120) {
            const subtitle = if (active_count > 0)
                i18n.fmt(tr.active_count, .{ .count = active_count })
            else
                tr.idle;
            dvui.labelNoFmt(@src(), subtitle, .{ .ellipsize = true }, .{
                .font = theme.captionFont(),
                .expand = .horizontal,
                .max_size_content = .width(0),
                .color_text = .{ .color = if (active_count > 0) theme.colors.accent else theme.colors.muted },
                .background = false,
                .padding = R.all(0),
                .margin = .{ .y = 1 },
            });
        }
    }

    const divider = dvui.box(@src(), .{}, .{
        .expand = .horizontal,
        .min_size_content = .{ .h = 1 },
        .max_size_content = .height(1),
        .padding = R.all(0),
        .margin = .{ .h = 6 },
        .background = true,
        .color_fill = .{ .color = theme.colors.outline },
        .role = .none,
    });
    divider.deinit();

    const has_items = active_count > 0 or finished_count > 0;
    const scrollable = blk: {
        const scroll = components.scrollArea(@src(), .{
            .vertical = if (has_items) .auto else .none,
            .horizontal = .none,
        }, .{
            .id_extra = tile_id,
            .expand = .both,
            .background = false,
            .padding = R.all(0),
            .margin = R.all(0),
            .border = R.all(0),
        });
        const si = scroll.si;
        {
            defer scroll.deinit();

            if (!has_items) {
                dvui.labelNoFmt(@src(), tr.empty, .{ .align_x = 0.5 }, .{
                    .font = theme.captionFont(),
                    .expand = .horizontal,
                    .color_text = .{ .color = theme.colors.muted },
                    .padding = .{ .y = 16, .h = 8 },
                    .margin = R.all(0),
                    .background = false,
                });
            } else {
                if (active_count > 0) {
                    if (finished_count > 0) {
                        dvui.labelNoFmt(@src(), i18n.fmt(tr.section_active, .{ .count = active_count }), .{}, .{
                            .font = theme.captionFont(),
                            .color_text = .{ .color = theme.colors.muted },
                            .background = false,
                            .padding = R.all(0),
                            .margin = .{ .h = 4 },
                        });
                    }
                    var i = entries.len;
                    while (i > 0) {
                        i -= 1;
                        const entry = entries[i];
                        if (!entry.primary or !active(entry.state)) continue;
                        const click = drawDrawerCard(.{
                            .id = entry.id,
                            .title = localizeTitle(entry.title),
                            .state = entry.state,
                            .progress = entry.progress(),
                            .capabilities = entry.capabilities,
                            .action_kind = entry.action_kind,
                            .action_target = entry.action_target,
                            .failure_name = if (entry.failure) |f| @errorName(f) else null,
                        }, @truncate(entry.id));
                        if (!interactive) continue;
                        switch (click) {
                            .close => {
                                if (entry.state == .paused) {
                                    nav_action = .{ .abandon_task = .{ .task_id = entry.id, .persistence_key = entry.persistence_key } };
                                } else {
                                    pending_action = .{ .cancel = entry.id };
                                }
                            },
                            .pause => pending_action = .{ .pause = entry.id },
                            .resume_task => {
                                if (entry.persistence_key) |key| {
                                    nav_action = .{ .resume_task = .{ .task_id = entry.id, .persistence_key = key } };
                                }
                            },
                            .open_action => {
                                if (entry.action_kind == .open_logs) {
                                    nav_action = .{ .open_logs = if (entry.action_target) |t| @as([]const u8, t) else null };
                                }
                            },
                            .none => {},
                        }
                    }
                }

                if (finished_count > 0) {
                    if (active_count > 0) {
                        dvui.labelNoFmt(@src(), i18n.fmt(tr.section_finished, .{ .count = finished_count }), .{}, .{
                            .font = theme.captionFont(),
                            .color_text = .{ .color = theme.colors.muted },
                            .background = false,
                            .padding = R.all(0),
                            .margin = .{ .y = 4, .h = 4 },
                        });
                    }
                    var i = entries.len;
                    while (i > 0) {
                        i -= 1;
                        const entry = entries[i];
                        if (!entry.primary or active(entry.state)) continue;
                        const click = drawDrawerCard(.{
                            .id = entry.id,
                            .title = localizeTitle(entry.title),
                            .state = entry.state,
                            .progress = entry.progress(),
                            .capabilities = entry.capabilities,
                            .action_kind = entry.action_kind,
                            .action_target = entry.action_target,
                            .failure_name = if (entry.failure) |f| @errorName(f) else null,
                        }, @truncate(entry.id));
                        if (!interactive) continue;
                        switch (click) {
                            .close => pending_action = .{ .dismiss = entry.id },
                            .pause, .resume_task => {},
                            .open_action => {
                                switch (entry.action_kind) {
                                    .open_instance => if (entry.action_target) |target| {
                                        nav_action = .{ .open_instance = target };
                                    },
                                    .open_logs => {
                                        nav_action = .{ .open_logs = if (entry.action_target) |t| @as([]const u8, t) else null };
                                    },
                                    .none => {},
                                }
                            },
                            .none => {},
                        }
                    }
                }
            }
        }
        break :blk has_items and si.scrollMax(.vertical) > 0.5;
    };

    if (pending_action) |act| {
        switch (act) {
            .cancel => |id| _ = registry.cancel(id),
            .pause => |id| _ = registry.pause(id),
            .dismiss => |id| _ = registry.dismiss(id),
            .clear_finished => registry.pruneFinished(0),
        }
    }
    return .{ .action = nav_action, .scrollable = scrollable };
}

test "task rows distinguish every outcome and cap only finished history" {
    var registry = tasks.Registry.init(std.testing.allocator);
    defer registry.deinit();
    for (0..20) |_| {
        const task = try registry.create(.game_install, "version");
        try registry.start(task);
        registry.finish(task, .succeeded);
    }
    const queued = try registry.create(.java_scan, "scan");
    const running = try registry.create(.java_download, "download");
    try registry.start(running);
    const canceling = try registry.create(.save_backup, "backup");
    try registry.start(canceling);
    _ = registry.cancel(canceling.id);
    const count = counts(registry.tasks());
    try std.testing.expectEqual(@as(usize, 3), count.active);
    try std.testing.expectEqual(@as(usize, recent_limit), count.recent);
    try std.testing.expect(active(queued.state));
    try std.testing.expect(active(running.state));
    try std.testing.expect(active(canceling.state));
    inline for (std.meta.tags(tasks.State)) |state| try std.testing.expect(stateName(state).len > 0);
    inline for (std.meta.tags(tasks.Stage)) |stage| try std.testing.expect(stageName(stage).len > 0);
    try std.testing.expect(!std.mem.eql(u8, stateName(.failed), stateName(.canceled)));
    try std.testing.expect(!std.mem.eql(u8, stateName(.canceled), stateName(.succeeded)));
}

test "task progress fraction handles unknown empty and clamped totals" {
    try std.testing.expectEqual(@as(f32, 0), fraction(.{ .stage = .downloading, .completed = 8, .total = null }));
    try std.testing.expectEqual(@as(f32, 0), fraction(.{ .stage = .downloading, .completed = 0, .total = 0 }));
    try std.testing.expectEqual(@as(f32, 0.5), fraction(.{ .stage = .downloading, .completed = 5, .total = 10 }));
    try std.testing.expectEqual(@as(f32, 1), fraction(.{ .stage = .downloading, .completed = 15, .total = 10 }));
}

test "compact task viewport preserves every active row and stable dimensions" {
    var registry = tasks.Registry.init(std.testing.allocator);
    defer registry.deinit();
    for (0..20) |_| _ = try registry.create(.java_scan, "scan");
    for (0..5) |_| {
        const task = try registry.create(.game_install, "version");
        try registry.start(task);
        registry.finish(task, .succeeded);
    }
    const before = counts(registry.tasks());
    try std.testing.expectEqual(@as(usize, 20), before.active);
    try std.testing.expectEqual(@as(usize, 3), before.recent);
    const compact = viewportSize(before.active + before.recent, 90, .{ .max_visible_rows = 1 });
    try std.testing.expectEqual(@as(f32, 90), compact.min);
    try std.testing.expectEqual(compact.min, compact.max);
    registry.tasks()[0].report(.scanning, 999, null);
    const after = counts(registry.tasks());
    try std.testing.expectEqual(before, after);
    const updated = viewportSize(after.active + after.recent, 90, .{ .max_visible_rows = 1 });
    try std.testing.expectEqual(compact, updated);
    const defaults = viewportSize(23, 90, .{});
    try std.testing.expectEqual(@as(f32, 180), defaults.min);
    try std.testing.expectEqual(defaults.min, defaults.max);
    const zero_budget = viewportSize(23, 90, .{ .max_visible_rows = 0 });
    try std.testing.expectEqual(compact, zero_budget);
    const single = viewportSize(1, 90, .{});
    try std.testing.expectEqual(@as(f32, 90), single.min);
    try std.testing.expectEqual(@as(f32, 180), single.max);
}

test "tasks_view localizes canonical background task titles in zh_cn and en_us" {
    const prev = i18n.configured();
    defer i18n.set(prev);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    i18n.set(.en_us);
    try std.testing.expectEqualStrings("Create instance · Fabric 1.21", localizeTitleAlloc(a, "创建实例 · Fabric 1.21"));
    try std.testing.expectEqualStrings("Download Java 21 · Azul Zulu CA", localizeTitleAlloc(a, "下载 Java 21 · Azul Zulu CA"));
    try std.testing.expectEqualStrings("Backup world", localizeTitleAlloc(a, "备份存档"));
    try std.testing.expectEqualStrings("Custom task", localizeTitleAlloc(a, "Custom task"));

    i18n.set(.zh_cn);
    try std.testing.expectEqualStrings("创建实例 · Fabric 1.21", localizeTitleAlloc(a, "创建实例 · Fabric 1.21"));
    try std.testing.expectEqualStrings("备份存档", localizeTitleAlloc(a, "备份存档"));
}
