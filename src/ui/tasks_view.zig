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

const DrawerState = struct {
    open: bool = false,
    target_open: bool = false,
    slide_from: f32 = 0,
    slide_to: f32 = 0,
    right_inset: f32 = 0,
    blur_gen: u32 = 0,
    drawer_rect: ?dvui.Rect.Physical = null,
    tab_rect: ?dvui.Rect.Physical = null,
};

pub fn drawerRightInset() f32 {
    if (builtin.is_test) return 0;
    const drawer_id = dvui.currentWindow().data().id.update("vela-task-drawer");
    const state = dvui.dataGetPtrDefault(null, drawer_id, "_vela_task_drawer", DrawerState, .{});
    return state.right_inset;
}

fn animLerp(id: dvui.Id, name: []const u8, from: f32, to: f32) f32 {
    const progress = if (dvui.animationGet(id, name)) |a| a.value() else 1.0;
    return from + (to - from) * progress;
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
        return components.iconButton(@src(), tr.cancel_task, dvui.entypo.cross, .{ .rect = bounds, .size = side, .tag = try std.fmt.allocPrint(arena, "task-{d}-cancel", .{task.id}) });
    if (!active(task.state))
        return components.iconButton(@src(), tr.dismiss_notice, dvui.entypo.cross, .{ .rect = bounds, .size = side, .tag = try std.fmt.allocPrint(arena, "task-{d}-dismiss", .{task.id}) });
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
    const card = dvui.box(@src(), .{ .dir = .vertical }, .{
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

/// Global right-edge pull-tab and slide-out background task drawer.
pub fn drawDrawer(registry: *tasks.Registry) !?DrawerAction {
    if (builtin.is_test) return null;

    const screen = dvui.windowRect();
    if (screen.w < 240 or screen.h < 200) return null;

    const drawer_id = dvui.currentWindow().data().id.update("vela-task-drawer");
    const state = dvui.dataGetPtrDefault(null, drawer_id, "_vela_task_drawer", DrawerState, .{});

    const entries = registry.tasks();

    var active_count: usize = 0;
    var finished_count: usize = 0;
    var failed_count: usize = 0;
    for (entries) |entry| {
        if (!entry.primary) continue;
        if (active(entry.state)) active_count += 1 else finished_count += 1;
        if (entry.state == .failed) failed_count += 1;
    }

    // Close drawer on Escape or outside click when open.
    if (state.open) {
        for (dvui.events()) |event| {
            if (event.evt == .key and event.evt.key.action == .down and event.evt.key.code == .escape) {
                state.open = false;
                break;
            }
            if (event.evt == .mouse and event.evt.mouse.action == .press) {
                const in_drawer = if (state.drawer_rect) |rect| rect.contains(event.evt.mouse.p) else false;
                const in_tab = if (state.tab_rect) |rect| rect.contains(event.evt.mouse.p) else false;
                if (!in_drawer and !in_tab) {
                    state.open = false;
                    break;
                }
            }
        }
    }

    const current_t = animLerp(drawer_id, "task-drawer-slide", state.slide_from, state.slide_to);
    if (state.open != state.target_open) {
        if (state.open and current_t <= 0.01) state.blur_gen +%= 1;
        state.target_open = state.open;
        state.slide_from = current_t;
        state.slide_to = if (state.open) 1.0 else 0.0;
        dvui.animation(drawer_id, "task-drawer-slide", .{ .end_time = 200_000, .easing = dvui.easing.outCubic });
    }
    const slide_t = std.math.clamp(animLerp(drawer_id, "task-drawer-slide", state.slide_from, state.slide_to), 0, 1);

    const drawer_margin: f32 = theme.spacing.page_margin;
    const drawer_w: f32 = @min(@as(f32, 344), @max(240, screen.w - 48));
    const drawer_h: f32 = @max(180, screen.h - 2 * drawer_margin);
    const drawer_x: f32 = @round(screen.x + screen.w - (drawer_w + drawer_margin) * slide_t);
    const drawer_y: f32 = screen.y + drawer_margin;
    state.right_inset = if (slide_t > 0.01) (drawer_w + drawer_margin) * slide_t else 0;

    const Action = union(enum) { cancel: u64, pause: u64, dismiss: u64, clear_finished };
    var pending_action: ?Action = null;
    var nav_action: ?DrawerAction = null;

    // 1. Slide-out glass drawer panel (drawn before the pull-tab so the handle
    //    is never captured into the single-shot cached backdrop texture).
    if (slide_t <= 0.01) {
        state.drawer_rect = null;
    } else {
        const drawer_radius = theme.sidebarRadius();
        var drawer_float: dvui.FloatingWidget = undefined;
        drawer_float.init(@src(), .{}, .{
            .rect = .{ .x = drawer_x, .y = drawer_y, .w = drawer_w, .h = drawer_h },
            .tag = "task-drawer-panel",
            .border = R.all(1),
            .corners = .all(drawer_radius),
            .padding = R.all(theme.spacing.sidebar_padding),
            .margin = R.all(0),
            .background = false,
            .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
            .color_border = .{ .color = theme.colors.outline },
        });
        defer drawer_float.deinit();
        const win_rs = dvui.windowRectScale();
        const final_x: f32 = @round(screen.x + screen.w - (drawer_w + drawer_margin));
        const capture_region = win_rs.rectToRectScale(.{
            .x = final_x,
            .y = drawer_y,
            .w = @max(drawer_w, screen.x + screen.w - final_x),
            .h = drawer_h,
        }).r;
        theme.floatingPanelBackgroundCached(drawer_float.data(), dvui.CornerRect.all(drawer_radius), theme.colors.outline, .{
            .id = drawer_id,
            .generation = state.blur_gen,
            .capture_region = capture_region,
        });
        state.drawer_rect = drawer_float.data().borderRectScale().r;

        // Header row
        {
            const header_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = R.all(0),
                .margin = .{ .h = 10 },
                .background = false,
            });
            defer header_row.deinit();

            const tr = i18n.t().tasks;
            if (finished_count > 0) {
                if (drawSubtleIconButton(@src(), tr.clear_finished, "task-drawer-clear", dvui.entypo.trash, 28, 14)) {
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
            dvui.labelNoFmt(@src(), tr.title, .{ .ellipsize = true }, .{
                .font = theme.headingFont(),
                .expand = .horizontal,
                .max_size_content = .width(0),
                .background = false,
                .padding = R.all(0),
                .margin = R.all(0),
            });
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
                .margin = .{ .y = 2 },
            });
            title_col.deinit();
        }

        const divider = dvui.box(@src(), .{}, .{
            .expand = .horizontal,
            .min_size_content = .{ .h = 1 },
            .max_size_content = .height(1),
            .padding = R.all(0),
            .margin = .{ .h = 10 },
            .background = true,
            .color_fill = .{ .color = theme.colors.outline },
            .role = .none,
        });
        divider.deinit();

        const scroll = components.scrollBody(@src());
        defer scroll.deinit();

        const tr = i18n.t().tasks;
        if (active_count == 0 and finished_count == 0) {
            dvui.labelNoFmt(@src(), tr.empty, .{ .align_x = 0.5 }, .{
                .expand = .horizontal,
                .color_text = .{ .color = theme.colors.muted },
                .padding = .{ .y = 24, .h = 12 },
                .margin = R.all(0),
                .background = false,
            });
        } else {
            if (active_count > 0) {
                dvui.labelNoFmt(@src(), i18n.fmt(tr.section_active, .{ .count = active_count }), .{}, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = theme.colors.muted },
                    .background = false,
                    .padding = R.all(0),
                    .margin = .{ .h = 6 },
                });
                var i = entries.len;
                while (i > 0) {
                    i -= 1;
                    const entry = entries[i];
                    if (!entry.primary or !active(entry.state)) continue;
                    switch (drawDrawerCard(.{
                        .id = entry.id,
                        .title = localizeTitle(entry.title),
                        .state = entry.state,
                        .progress = entry.progress(),
                        .capabilities = entry.capabilities,
                        .action_kind = entry.action_kind,
                        .action_target = entry.action_target,
                        .failure_name = if (entry.failure) |f| @errorName(f) else null,
                    }, @truncate(entry.id))) {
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
                                state.open = false;
                            }
                        },
                        .none => {},
                    }
                }
            }

            if (finished_count > 0) {
                dvui.labelNoFmt(@src(), i18n.fmt(tr.section_finished, .{ .count = finished_count }), .{}, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = theme.colors.muted },
                    .background = false,
                    .padding = R.all(0),
                    .margin = .{ .y = if (active_count > 0) 6 else 0, .h = 6 },
                });
                var i = entries.len;
                while (i > 0) {
                    i -= 1;
                    const entry = entries[i];
                    if (!entry.primary or active(entry.state)) continue;
                    switch (drawDrawerCard(.{
                        .id = entry.id,
                        .title = localizeTitle(entry.title),
                        .state = entry.state,
                        .progress = entry.progress(),
                        .capabilities = entry.capabilities,
                        .action_kind = entry.action_kind,
                        .action_target = entry.action_target,
                        .failure_name = if (entry.failure) |f| @errorName(f) else null,
                    }, @truncate(entry.id))) {
                        .close => pending_action = .{ .dismiss = entry.id },
                        .pause, .resume_task => {},
                        .open_action => {
                            switch (entry.action_kind) {
                                .open_instance => if (entry.action_target) |target| {
                                    nav_action = .{ .open_instance = target };
                                    state.open = false;
                                },
                                .open_logs => {
                                    nav_action = .{ .open_logs = if (entry.action_target) |t| @as([]const u8, t) else null };
                                    state.open = false;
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

    // 2. Edge-docked pull-tab handle
    const tab_w: f32 = 24;
    const tab_h: f32 = 54;
    const tab_edge_inset: f32 = 4;
    const tab_gap: f32 = 6 * slide_t;
    const tab_x: f32 = @round(@max(screen.x + 4, @min(screen.x + screen.w - tab_w - tab_edge_inset, drawer_x - tab_w - tab_gap)));
    const tab_y: f32 = screen.y + (screen.h - tab_h) / 2;

    {
        const tab_radius: f32 = tab_w / 2;
        const tab_border = if (active_count > 0) theme.colors.accent else if (failed_count > 0) theme.colors.danger else theme.colors.outline;
        var tab_float: dvui.FloatingWidget = undefined;
        tab_float.init(@src(), .{}, .{
            .rect = .{ .x = tab_x, .y = tab_y, .w = tab_w, .h = tab_h },
            .tag = "task-drawer-handle",
            .border = R.all(1),
            .corners = .all(tab_radius),
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
            .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
            .color_border = .{ .color = tab_border },
        });
        defer tab_float.deinit();
        theme.floatingPanelBackground(tab_float.data(), dvui.CornerRect.all(tab_radius), tab_border, false);
        state.tab_rect = tab_float.data().borderRectScale().r;

        const tr = i18n.t().tasks;
        const tip = if (active_count > 0)
            i18n.fmt(tr.tab_active, .{ .count = active_count })
        else if (failed_count > 0)
            i18n.fmt(tr.tab_failed, .{ .count = failed_count })
        else
            tr.title;

        var handle_btn: dvui.ButtonWidget = undefined;
        handle_btn.init(@src(), .{ .draw_focus = false }, .{
            .tag = "task-drawer-toggle",
            .label = .{ .text = tip },
            .expand = .both,
            .padding = R.all(0),
            .margin = R.all(0),
            .border = R.all(0),
            .corners = .all(tab_radius - 1),
            .background = true,
            .color_fill = .{ .color = theme.style.colors.transparent },
            .color_fill_hover = .{ .color = theme.colors.selected_surface },
            .color_fill_press = .{ .color = theme.colors.pressed_surface },
        });
        handle_btn.processEvents();
        theme.surface.buttonBackground(&handle_btn);

        const icon_color = if (active_count > 0)
            theme.colors.accent
        else if (failed_count > 0)
            theme.colors.danger
        else
            theme.colors.foreground;

        if (state.open) {
            components.fixedIcon(@src(), tr.collapse_drawer, dvui.entypo.chevron_right, 15, .{
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .color_text = .{ .color = icon_color },
            });
        } else if (active_count > 0) {
            dvui.labelNoFmt(@src(), components.fmt("{d}", .{active_count}), .{ .align_x = 0.5, .align_y = 0.5 }, .{
                .font = theme.bodyFont(),
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .color_text = .{ .color = theme.colors.accent },
                .background = false,
                .padding = R.all(0),
                .margin = R.all(0),
            });
        } else {
            components.fixedIcon(@src(), tr.expand_drawer, dvui.entypo.chevron_left, 15, .{
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .color_text = .{ .color = icon_color },
            });
        }

        const btn_id = handle_btn.data().id;
        const btn_rect = handle_btn.data().borderRectScale().r;
        const toggled = handle_btn.clicked();
        handle_btn.deinit();
        components.tooltip(@src(), btn_id, btn_rect, tip);
        if (toggled) state.open = !state.open;
    }

    if (pending_action) |act| {
        switch (act) {
            .cancel => |id| _ = registry.cancel(id),
            .pause => |id| _ = registry.pause(id),
            .dismiss => |id| _ = registry.dismiss(id),
            .clear_finished => registry.pruneFinished(0),
        }
    }
    return nav_action;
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
