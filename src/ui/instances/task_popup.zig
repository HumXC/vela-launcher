const std = @import("std");
const dvui = @import("dvui");
const theme = @import("../theme.zig");
const components = @import("../components.zig");
const manager_module = @import("../../application/instances_manager.zig");
const task_view = @import("../instance_task_view.zig");
const inst_state = @import("state.zig");
const R = dvui.Rect;
const metrics = inst_state.metrics;
const Ui = inst_state.Ui;
const Draft = inst_state.Draft;
const text = inst_state.text;
const Action = inst_state.Action;
const Mode = inst_state.Mode;
const setText = inst_state.setText;
const settingsMode = inst_state.settingsMode;
const closeDeleteConfirmation = inst_state.closeDeleteConfirmation;
const failureMessage = inst_state.failureMessage;

const fmt = components.fmt;

fn deleteDismissalAllowed(ui: *const Ui) bool {
    return ui.mode == .delete_confirm and !ui.delete_confirmation_locked and
        !ui.submitted and ui.pending == null and !ui.navigation.isActive();
}

fn deleteConfirmationAllowed(ui: *const Ui, enabled: bool) bool {
    return enabled and deleteDismissalAllowed(ui);
}

fn durabilityMessage(operation: manager_module.Operation) []const u8 {
    return switch (operation) {
        .deleting => "删除已完成，但文件同步状态不确定。请检查实例目录，勿重复执行删除。",
        .renaming => "重命名已提交，但文件同步状态不确定；请保留恢复目录，勿重复执行。",
        else => "文件操作已提交，但文件同步状态不确定；请检查相关目录，勿重复执行。",
    };
}

fn deleteModalButton(src: std.builtin.SourceLocation, name: []const u8, tag: []const u8, enabled: bool, primary: bool, width: f32, focus_on_entry: bool) bool {
    const font = theme.bodyFont();
    const available = dvui.parentGet().data().contentRect().w;
    var control: dvui.ButtonWidget = undefined;
    control.init(src, .{ .grayed = !enabled, .draw_focus = enabled }, theme.footerButtonOptions(name, width).override(.{
        .tag = tag,
        .label = .{ .text = name },
        .rect = .{ .x = if (primary) @max(0, available - width) else 0, .y = 0, .w = width, .h = metrics.control_height },
        .style = if (primary and enabled) .highlight else .control,
        .tab_index = if (enabled) null else 0,
    }));
    defer control.deinit();
    if (enabled and focus_on_entry) dvui.focusWidget(control.data().id, null, null);
    components.buttonState(&control, enabled, false);
    var label_style = theme.foregroundOptions(control.style());
    if (!enabled) label_style.color_text = .{ .color = theme.colors.muted };
    const bounds = control.data().contentRect();
    const text_size = font.textSize(name);
    const label = dvui.textLayout(@src(), .{ .break_lines = false }, label_style.override(.{ .tag = fmt("{s}-label", .{tag}), .font = font, .rect = .{ .x = @max(0, (bounds.w - text_size.w) / 2), .y = @max(0, (bounds.h - text_size.h) / 2), .w = @min(bounds.w, text_size.w), .h = text_size.h }, .padding = R.all(0), .margin = R.all(0), .background = false }));
    label.addText(name, .{});
    label.deinit();
    return enabled and control.clicked();
}

fn deleteModalText(src: std.builtin.SourceLocation, tag: []const u8, message: []const u8, heading: bool) void {
    components.textBlock(src, message, .{
        .tag = tag,
        .role = .label,
        .tab_index = 0,
        .font = if (heading) theme.headingFont() else theme.bodyFont(),
        .color_text = .{ .color = if (heading) theme.colors.accent else theme.colors.muted },
        .margin = .{ .h = theme.spacing.card_gap },
    });
}

fn drawDeleteConfirmation(ui: *Ui, enabled: bool) void {
    const modal = components.modalPanel(@src(), "永久删除实例", theme.style.dialogs.instance_delete_height, null);
    const content_size = modal.data().contentRect().size();
    defer modal.deinit();
    dvui.tag("instance-delete-confirm-modal", .{ .id = modal.data().id, .rect = modal.data().borderRectScale().r, .visible = modal.data().visible() });
    const first_frame = dvui.firstFrame(modal.data().id);
    for (dvui.events()) |*event| {
        if (!dvui.eventMatch(event, .{ .id = modal.data().id, .focus_id = dvui.focusedWidgetIdInCurrentSubwindow(), .r = modal.data().rectScale().r })) continue;
        if (event.evt == .key and event.evt.key.action == .down and event.evt.key.code == .escape) {
            event.handle(@src(), modal.data());
            if (deleteDismissalAllowed(ui)) {
                ui.queue(.close, null);
                // State settles after rendering; request a frame without the closed modal.
                dvui.refresh(null, @src(), modal.data().id);
            }
        }
    }
    // Reserve the action row before the body so a small viewport can scroll the warning.
    {
        const actions = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .tag = "instance-delete-confirm-actions",
            .expand = .horizontal,
            .gravity_y = 1,
            .min_size_content = .{ .h = metrics.control_height },
            .max_size_content = .{ .w = content_size.w, .h = metrics.control_height },
            .padding = R.all(0),
            .margin = .{ .y = theme.style.dialogs.footer_gap },
            .background = false,
        });
        defer actions.deinit();
        const button_width = @min(theme.style.dialogs.action_width, theme.footerButtonWidth(actions.data().contentRect().w));
        if (deleteModalButton(@src(), "取消删除", "instance-delete-confirm-cancel", deleteDismissalAllowed(ui), false, button_width, first_frame)) ui.queue(.close, null);
        if (deleteModalButton(@src(), "永久删除", "instance-delete-confirm-submit", deleteConfirmationAllowed(ui, enabled), true, button_width, false)) ui.queue(.confirm, null);
    }
    const body = components.scrollArea(@src(), .{ .horizontal = .none }, .{
        .tag = "instance-delete-confirm-body",
        .expand = .both,
        .padding = R.all(0),
        .margin = R.all(0),
        .border = R.all(0),
        .background = false,
    });
    defer body.deinit();
    components.modalTitle(@src(), "永久删除实例", "instance-delete-confirm-title");
    const information = components.modalSection(@src(), .{ .min_height = 204, .gap_after = 0, .tag = "instance-delete-confirm-information" });
    defer information.deinit();
    deleteModalText(@src(), "instance-delete-confirm-warning", fmt("实例「{s}」目录内的存档、Mod 和配置将永久删除，无法恢复。", .{text(&ui.draft.original_name)}), false);
    deleteModalText(@src(), "instance-delete-confirm-servers", "绑定服务器将保留，仅解除与此实例的绑定。共享 Minecraft 资源、其他实例和外部服务器文件不受影响。", false);
    if (components.shouldAlert(ui.failure, &ui.alerted_failure)) |err| components.alert(@src(), "删除失败", failureMessage(err));
}

/// Synchronize globally before drawModal; presentation owns all retained text.
fn taskOperation(operation: manager_module.Operation) []const u8 {
    return switch (operation) {
        .creating => "安装实例",
        .renaming => "重命名实例",
        .deleting => "永久删除实例",
        else => "实例任务",
    };
}

fn taskStatus(ui: *const Ui) []const u8 {
    return switch (ui.task.phase) {
        .idle => "等待开始",
        .working => if (ui.task.operation == .deleting) "正在永久删除实例。" else "处理中",
        .awaiting_publication => if (ui.task.operation == .deleting) (if (ui.task.failure != null) "实例文件已删除，保存配置失败。" else "实例文件已删除，等待保存配置。") else if (ui.task.failure != null) "文件操作已完成，保存配置失败。" else "文件操作已完成，等待保存配置。",
        .failed => if (ui.task.admission_failure) "任务未能启动。" else "任务失败。",
        .canceled => "操作已取消。",
        .complete => switch (ui.task.operation) {
            .creating => "实例安装已完成。",
            .renaming => "实例已重命名。",
            .deleting => if (ui.task.durability_uncertain) "实例删除已完成，但文件同步状态不确定；服务器已保留并解除绑定。" else "实例已永久删除，服务器已保留并解除绑定。",
            else => "操作已完成。",
        },
    };
}

fn taskStage(stage: @import("../../core/tasks.zig").Stage) []const u8 {
    return switch (stage) {
        .queued => "等待",
        .metadata => "读取元数据",
        .downloading => "下载文件",
        .verifying => "校验文件",
        .extracting => "解压文件",
        .installing => "安装",
        .scanning => "扫描",
        .backing_up => "备份",
        .restoring => "恢复",
        .copying => "复制",
        .finalizing => "完成文件操作",
        .launching => "启动中",
        .playing => "运行中",
    };
}

fn taskFont() dvui.Font {
    return theme.bodyFont();
}

fn taskLabel(src: std.builtin.SourceLocation, tag: []const u8, value: []const u8, heading: bool) void {
    dvui.labelNoFmt(src, value, .{ .ellipsize = true }, .{
        .tag = tag,
        .label = .{ .text = value },
        .font = if (heading) theme.headingFont() else taskFont(),
        .color_text = .{ .color = theme.colors.muted },
        .expand = .horizontal,
        .max_size_content = .width(0),
        .padding = R.all(0),
        .margin = .{ .h = theme.spacing.row_gap },
        .background = false,
        .tab_index = 0,
    });
}

fn taskText(src: std.builtin.SourceLocation, tag: []const u8, value: []const u8) void {
    const layout = dvui.textLayout(src, .{}, .{
        .tag = tag,
        .label = .{ .text = value },
        .role = .label,
        .tab_index = 0,
        .font = taskFont(),
        .color_text = .{ .color = theme.colors.muted },
        .expand = .horizontal,
        .max_size_content = .width(0),
        .padding = R.all(0),
        .margin = .{ .h = 3 },
        .background = false,
    });
    layout.addText(value, .{});
    layout.deinit();
}

fn taskError(err: anyerror) []const u8 {
    return fmt("原因：{s}  错误代码：{s}", .{ if (std.mem.eql(u8, failureMessage(err), @errorName(err))) "任务未完成。" else failureMessage(err), @errorName(err) });
}

fn drawTaskPopup(ui: *Ui, _: bool) void {
    const deleting = ui.task.operation == .deleting;
    const compact_transfer = !deleting and dvui.windowRect().h < theme.style.layout.compact_height;
    const delete_error = ui.task.failure != null or ui.task.durability_uncertain or ui.task.recovery_directory != null or ui.task_can_retry;
    const height = if (deleting) (if (delete_error) theme.style.dialogs.instance_delete_task_error_height else theme.style.dialogs.instance_delete_task_height) else if (ui.task.failure != null) theme.style.dialogs.task_failed_height else theme.style.dialogs.task_height;
    const modal = components.modalPanel(@src(), "实例任务详情", height, null);
    const content_size = modal.data().contentRect().size();
    defer modal.deinit();
    dvui.tag("instance-task-modal", .{ .id = modal.data().id, .rect = modal.data().borderRectScale().r, .visible = modal.data().visible() });
    for (dvui.events()) |*event| {
        if (!dvui.eventMatch(event, .{ .id = modal.data().id, .focus_id = dvui.focusedWidgetIdInCurrentSubwindow(), .r = modal.data().rectScale().r })) continue;
        if (event.evt == .key and event.evt.key.action == .down and event.evt.key.code == .escape) {
            // The running task stays in front until its explicit cancellation.
            event.handle(@src(), modal.data());
        }
    }
    {
        const footer = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .tag = "instance-task-footer",
            .expand = .horizontal,
            .gravity_y = 1,
            .min_size_content = .{ .h = metrics.control_height },
            .max_size_content = .{ .w = content_size.w, .h = metrics.control_height },
            .padding = R.all(0),
            .margin = .{ .y = if (compact_transfer) theme.spacing.detail_gap else theme.style.dialogs.footer_gap },
            .background = false,
        });
        defer footer.deinit();
        const unfinished = ui.task.phase == .working or ui.task.phase == .awaiting_publication;
        const can_background = ui.task.phase == .working and ui.pending == null;
        const avail_w = footer.data().contentRect().w;
        const button_width = if (can_background)
            @min(theme.style.dialogs.task_action_width, @max(0, (avail_w - theme.spacing.action_gap) / 2))
        else
            @min(theme.style.dialogs.task_action_width, avail_w);
        const allowed = ui.pending == null and (!unfinished or ui.task_can_cancel);
        const finished_install = ui.task.operation == .creating and ui.task.phase == .complete;
        if (can_background and deleteModalButton(@src(), "后台运行", "instance-task-background", true, false, button_width, false)) ui.queue(.background_task, null);
        if (deleteModalButton(@src(), if (unfinished) "取消" else if (finished_install) "完成" else "关闭", if (unfinished) "instance-task-cancel" else "instance-task-close", allowed, true, button_width, dvui.firstFrame(modal.data().id))) ui.queue(if (unfinished) .cancel else .close_task, null);
    }
    const body = components.scrollArea(@src(), .{ .horizontal = .none, .vertical = if (deleting) .auto else .none }, .{
        .tag = "instance-task-body",
        .expand = .both,
        .max_size_content = .width(0),
        .padding = R.all(0),
        .margin = R.all(0),
        .border = R.all(0),
        .background = false,
    });
    defer body.deinit();
    const title = fmt("{s} · {s}", .{ taskOperation(ui.task.operation), ui.task.instance_name orelse "未知实例" });
    if (compact_transfer) taskLabel(@src(), "instance-task-operation", title, true) else components.modalTitle(@src(), title, "instance-task-operation");
    if (deleting) {
        // Deletion has no useful transfer telemetry; keep its result and recovery actions.
        taskText(@src(), "instance-task-status", taskStatus(ui));
        if (ui.task.failure) |err| if (err != error.Canceled) taskText(@src(), "instance-task-failure", taskError(err));
        if (ui.task_can_retry and components.button(@src(), "重试保存配置", .{ .tag = "instance-task-retry", .enabled = ui.pending == null })) ui.queue(.retry_publication, null);
        if (ui.task.durability_uncertain) taskText(@src(), "instance-task-durability", durabilityMessage(ui.task.operation));
        if (ui.task.recovery_directory) |path| taskText(@src(), "instance-task-recovery", fmt("恢复目录：{s}", .{path}));
        return;
    }
    const details = &ui.task.details;
    {
        const summary = if (compact_transfer)
            dvui.box(@src(), .{}, .{ .tag = "instance-task-summary", .expand = .horizontal, .margin = .{ .h = theme.spacing.detail_gap } })
        else
            components.modalSection(@src(), .{ .min_height = 132, .tag = "instance-task-summary" });
        defer summary.deinit();
        const status = taskStatus(ui);
        const heading = if (std.mem.endsWith(u8, status, "。")) status[0 .. status.len - "。".len] else status;
        taskLabel(@src(), "instance-task-status", fmt("{s} · {s}", .{ heading, taskStage(ui.task.details.stage) }), true);
        if (task_view.percent(details.completed, details.total)) |p| {
            taskLabel(@src(), "instance-task-progress", fmt("总体进度：{d}/{d} · {d:.1}%", .{ details.completed, details.total.?, p }), false);
        } else taskLabel(@src(), "instance-task-progress", fmt("总体进度：{d} · 总量未知", .{details.completed}), false);
        {
            const transfer = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = R.all(0), .background = false });
            defer transfer.deinit();
            var received_buffer: [64]u8 = undefined;
            var total_buffer: [64]u8 = undefined;
            var speed_buffer: [64]u8 = undefined;
            const received = task_view.formatBytes(&received_buffer, details.received) catch "—";
            const bytes = if (details.total_bytes) |total| fmt("传输：{s}/{s}", .{ received, task_view.formatBytes(&total_buffer, total) catch "—" }) else fmt("传输：{s}", .{received});
            taskLabel(@src(), "instance-task-bytes", bytes, false);
            const transfer_active = ui.task.phase == .working and (details.stage == .downloading or details.stage == .metadata);
            const speed = fmt("速度：{s}", .{task_view.formatSpeed(&speed_buffer, details.bytes_per_second, transfer_active) catch "—"});
            dvui.labelNoFmt(@src(), speed, .{ .ellipsize = true }, .{
                .tag = "instance-task-speed",
                .label = .{ .text = speed },
                .font = taskFont(),
                .color_text = .{ .color = theme.colors.muted },
                .expand = .none,
                .padding = R.all(0),
                .margin = .{ .x = 8, .h = 3 },
                .background = false,
                .tab_index = 0,
            });
        }
        if (ui.task.failure) |err| if (err != error.Canceled) taskText(@src(), "instance-task-failure", taskError(err));
        if (ui.task_can_retry and components.button(@src(), "重试保存配置", .{ .tag = "instance-task-retry", .enabled = ui.pending == null })) ui.queue(.retry_publication, null);
        if (ui.task.durability_uncertain) taskText(@src(), "instance-task-durability", durabilityMessage(ui.task.operation));
        if (ui.task.recovery_directory) |path| taskText(@src(), "instance-task-recovery", fmt("恢复目录：{s}", .{path}));
    }
    const file_panel = if (compact_transfer)
        dvui.box(@src(), .{}, .{ .tag = "instance-task-files-panel", .expand = .both })
    else
        components.modalSection(@src(), .{ .expand = true, .gap_after = 0, .tag = "instance-task-files-panel" });
    defer file_panel.deinit();
    const files = components.scrollArea(@src(), .{ .horizontal = .none }, .{
        .tag = "instance-task-files",
        .expand = .both,
        .max_size_content = .{ .w = 0, .h = 0 },
        .padding = R.all(0),
        .margin = R.all(0),
        .border = R.all(0),
        .background = false,
    });
    defer files.deinit();
    for (details.files[0..@min(details.file_count, details.files.len)], 0..) |*file, index| {
        const row = dvui.box(@src(), .{}, .{ .id_extra = index, .tag = fmt("instance-task-file-{d}", .{index}), .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = .{ .h = 8 }, .background = false });
        defer row.deinit();
        taskLabel(@src(), fmt("instance-task-file-name-{d}", .{index}), task_view.basename(if (file.path().len > 0) file.path() else file.name()), false);
        dvui.progress(@src(), .{ .percent = task_view.fraction(file.received, file.total), .color = theme.colors.accent }, .{
            .tag = fmt("instance-task-file-progress-{d}", .{index}),
            .label = .{ .text = if (details.stage == .verifying) "文件校验进度" else "文件下载进度" },
            .expand = .horizontal,
            .min_size_content = .height(theme.style.feedback.progress_height),
            .max_size_content = .{ .w = 0, .h = theme.style.feedback.progress_height },
            .padding = R.all(0),
            .margin = R.all(0),
            .border = R.all(0),
            .corners = .all(2),
            .color_fill = .{ .color = theme.colors.inset },
            .tab_index = 0,
        });
        if (file.failure) |err| if (err != error.Canceled and (ui.task.failure == null or ui.task.failure.? != err)) taskText(@src(), fmt("instance-task-file-failure-{d}", .{index}), taskError(err));
    }
    if (details.file_count == 0) taskText(@src(), "instance-task-no-files", "暂无文件详情。");
    if (details.omitted_files > 0) taskText(@src(), "instance-task-omitted", fmt("另有 {d} 个文件未显示，优先显示当前任务，其余为最近完成的文件。", .{details.omitted_files}));
}

/// Draw after page roots close; transitions remain deferred to finish.
pub fn drawModal(ui: *Ui, enabled: bool) void {
    if (ui.task.visible and ui.task.available()) {
        drawTaskPopup(ui, enabled);
        return;
    }
    if (ui.focus.pending) {
        ui.focus.pending = false;
        if (ui.focus.subwindow) |id| dvui.focusSubwindow(@fromBackingInt(@intCast(id)), null);
        if (ui.focus.widget) |id| dvui.focusWidget(@fromBackingInt(@intCast(id)), if (ui.focus.subwindow) |s| @fromBackingInt(@intCast(s)) else null, null);
    }
    if (!ui.navigation.isPrompting()) {
        if (ui.mode == .delete_confirm and !ui.submitted) drawDeleteConfirmation(ui, enabled);
        return;
    }
    const dialog = components.modal(@src(), "实例未保存更改确认", theme.style.dialogs.unsaved_height);
    defer dialog.deinit();
    {
        const actions = components.modalActions(@src(), 3);
        defer actions.deinit();
        const allowed = enabled and ui.pending == null and !ui.submitted;
        if (actions.action(@src(), 0, "保存并继续", .{ .enabled = allowed })) ui.queue(.save_navigation, null);
        if (actions.action(@src(), 1, "放弃更改", .{ .enabled = allowed })) ui.queue(.discard_navigation, null);
        if (actions.action(@src(), 2, "取消", .{ .enabled = allowed })) ui.queue(.cancel_navigation, null);
    }
    const body = components.scrollBody(@src());
    defer body.deinit();
    const information = components.modalSection(@src(), .{ .min_height = 68, .gap_after = 0 });
    defer information.deinit();
    components.text(@src(), "当前实例有未保存的更改。保存后继续，或放弃更改。", theme.colors.muted);
    if (ui.failure) |err| components.text(@src(), fmt("保存未完成：{s}", .{@errorName(err)}), theme.colors.accent);
}

test "deletion confirmation dismissal preserves dirty draft ownership and form focus" {
    var ui = Ui.init(std.testing.allocator);
    defer ui.deinit();
    ui.draft = try Draft.fromInstance(ui.allocator, .{ .id = "saved-id", .name = "Saved name", .minecraft_version = "1.21.1", .java_path = "/saved/java", .min_memory_mb = 512, .max_memory_mb = 2048 });
    try setText(&ui.draft.name, "Unsaved name");
    try setText(&ui.draft.java_path, "/unsaved/java");
    try setText(&ui.draft.min_memory, "768");
    try setText(&ui.draft.memory, "4096");
    ui.draft.debug_launch = true;
    ui.mode = .delete_confirm;
    ui.focus.widget = 41;
    ui.focus.subwindow = 7;
    const before = ui.draft;
    try std.testing.expect(ui.draft.dirty());
    try std.testing.expect(settingsMode(ui.mode));
    closeDeleteConfirmation(&ui);
    try std.testing.expectEqual(Mode.options, ui.mode);
    try std.testing.expectEqualDeep(before, ui.draft);
    try std.testing.expectEqual(@as(?u64, 41), ui.focus.widget);
    try std.testing.expectEqual(@as(?u64, 7), ui.focus.subwindow);
    try std.testing.expect(ui.focus.pending);
    try std.testing.expect(ui.draft.dirty());
    try std.testing.expect(ui.pending == null and !ui.submitted);
    try std.testing.expectEqualStrings("Saved name", text(&ui.draft.original_name));
}

test "deletion confirmation admission guards busy submitted pending and navigation state" {
    var ui = Ui.init(std.testing.allocator);
    defer ui.deinit();
    ui.mode = .delete_confirm;
    try std.testing.expect(deleteConfirmationAllowed(&ui, true));
    try std.testing.expect(!deleteConfirmationAllowed(&ui, false));
    // Global work admission can close while state-only dismissal remains available.
    try std.testing.expect(deleteDismissalAllowed(&ui));
    ui.delete_confirmation_locked = true;
    try std.testing.expect(!deleteConfirmationAllowed(&ui, true));
    ui.queue(.confirm, null);
    try std.testing.expect(ui.pending == null);
    ui.delete_confirmation_locked = false;
    ui.submitted = true;
    try std.testing.expect(!deleteConfirmationAllowed(&ui, true));
    ui.queue(.confirm, null);
    try std.testing.expect(ui.pending == null);
    ui.submitted = false;
    ui.queue(.close, "owned cancel intent");
    const cancel_text = ui.pending.?.text.?;
    ui.queue(.confirm, "must not replace cancellation");
    try std.testing.expectEqual(Action.close, ui.pending.?.action);
    try std.testing.expectEqual(cancel_text.ptr, ui.pending.?.text.?.ptr);
    try std.testing.expect(!deleteConfirmationAllowed(&ui, true));
    ui.allocator.free(cancel_text);
    ui.pending = null;
    ui.queue(.confirm, null);
    ui.queue(.confirm, "duplicate confirmation");
    try std.testing.expectEqual(Action.confirm, ui.pending.?.action);
    try std.testing.expect(ui.pending.?.text == null);
    ui.pending = null;
    ui.navigation = .{ .prompting = .{ .action = .leave } };
    try std.testing.expect(!deleteConfirmationAllowed(&ui, true));
    ui.navigation = .none;
    ui.mode = .options;
    try std.testing.expect(!deleteConfirmationAllowed(&ui, true));
    try std.testing.expect(settingsMode(ui.mode));
}

test "permanent deletion uncertainty does not promise recovery while rename retains it" {
    try std.testing.expectEqualStrings("删除未完成，部分文件可能已经删除。请检查实例目录。", failureMessage(error.PermanentDeletionIncomplete));
    try std.testing.expectEqualStrings("删除已完成，但文件同步状态不确定。请检查实例目录，勿重复执行删除。", durabilityMessage(.deleting));
    try std.testing.expect(std.mem.indexOf(u8, durabilityMessage(.deleting), "恢复") == null);
    try std.testing.expect(std.mem.indexOf(u8, durabilityMessage(.renaming), "恢复目录") != null);
    try std.testing.expect(std.mem.indexOf(u8, durabilityMessage(.creating), "恢复目录") == null);
}
