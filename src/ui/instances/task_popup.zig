const std = @import("std");
const dvui = @import("dvui");
const theme = @import("../theme.zig");
const components = @import("../components.zig");
const i18n = @import("../i18n.zig");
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
        .deleting => i18n.t().instances.durability_deleting,
        .renaming => i18n.t().instances.durability_renaming,
        else => i18n.t().instances.durability_other,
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
    const modal = components.modalPanel(@src(), i18n.t().instances.delete_modal_title, theme.style.dialogs.instance_delete_height, null);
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
        if (deleteModalButton(@src(), i18n.t().instances.cancel_delete, "instance-delete-confirm-cancel", deleteDismissalAllowed(ui), false, button_width, first_frame)) ui.queue(.close, null);
        if (deleteModalButton(@src(), i18n.t().instances.confirm_permanent_delete, "instance-delete-confirm-submit", deleteConfirmationAllowed(ui, enabled), true, button_width, false)) ui.queue(.confirm, null);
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
    components.modalTitle(@src(), i18n.t().instances.delete_modal_title, "instance-delete-confirm-title");
    const information = components.modalSection(@src(), .{ .min_height = 204, .gap_after = 0, .tag = "instance-delete-confirm-information" });
    defer information.deinit();
    deleteModalText(@src(), "instance-delete-confirm-warning", i18n.fmt(i18n.t().instances.delete_warning_fmt, .{ .name = text(&ui.draft.original_name) }), false);
    deleteModalText(@src(), "instance-delete-confirm-servers", i18n.t().instances.delete_servers_note, false);
    if (components.shouldAlert(ui.failure, &ui.alerted_failure)) |err| components.alert(@src(), i18n.t().instances.delete_failed_title, failureMessage(err));
}

/// Synchronize globally before drawModal; presentation owns all retained text.
fn taskOperation(operation: manager_module.Operation) []const u8 {
    return switch (operation) {
        .creating => i18n.t().instances.op_creating,
        .renaming => i18n.t().instances.op_renaming,
        .deleting => i18n.t().instances.op_deleting,
        else => i18n.t().instances.op_other,
    };
}

fn taskStatus(ui: *const Ui) []const u8 {
    return switch (ui.task.phase) {
        .idle => i18n.t().instances.status_idle,
        .working => if (ui.task.operation == .deleting) i18n.t().instances.status_deleting else i18n.t().instances.status_working,
        .awaiting_publication => if (ui.task.operation == .deleting) (if (ui.task.failure != null) i18n.t().instances.status_delete_save_failed else i18n.t().instances.status_delete_awaiting_save) else if (ui.task.failure != null) i18n.t().instances.status_op_save_failed else i18n.t().instances.status_op_awaiting_save,
        .failed => if (ui.task.admission_failure) i18n.t().instances.status_admission_failed else i18n.t().instances.status_failed,
        .canceled => i18n.t().instances.status_canceled,
        .complete => switch (ui.task.operation) {
            .creating => i18n.t().instances.status_created,
            .renaming => i18n.t().instances.status_renamed,
            .deleting => if (ui.task.durability_uncertain) i18n.t().instances.status_deleted_uncertain else i18n.t().instances.status_deleted,
            else => i18n.t().instances.status_completed,
        },
    };
}

fn taskStage(stage: @import("../../core/tasks.zig").Stage) []const u8 {
    return switch (stage) {
        .queued => i18n.t().instances.stage_queued,
        .metadata => i18n.t().instances.stage_metadata,
        .downloading => i18n.t().instances.stage_downloading,
        .verifying => i18n.t().instances.stage_verifying,
        .extracting => i18n.t().instances.stage_extracting,
        .installing => i18n.t().instances.stage_installing,
        .scanning => i18n.t().instances.stage_scanning,
        .backing_up => i18n.t().instances.stage_backing_up,
        .restoring => i18n.t().instances.stage_restoring,
        .copying => i18n.t().instances.stage_copying,
        .finalizing => i18n.t().instances.stage_finalizing,
        .launching => i18n.t().instances.stage_launching,
        .playing => i18n.t().instances.stage_playing,
    };
}

fn taskError(err: anyerror) []const u8 {
    return i18n.fmt(i18n.t().instances.task_error_fmt, .{ .reason = if (std.mem.eql(u8, failureMessage(err), @errorName(err))) i18n.t().instances.task_not_completed else failureMessage(err), .code = @errorName(err) });
}

fn drawTaskPopup(ui: *Ui, _: bool) void {
    const task_modal = components.task_modal;
    const deleting = ui.task.operation == .deleting;
    const delete_error = ui.task.failure != null or ui.task.durability_uncertain or ui.task.recovery_directory != null or ui.task_can_retry;
    const height = if (deleting)
        (if (delete_error) theme.style.dialogs.instance_delete_task_error_height else theme.style.dialogs.instance_delete_task_height)
    else
        task_modal.default_height;

    const unfinished = ui.task.phase == .working or ui.task.phase == .awaiting_publication;
    const can_background = ui.task.phase == .working and ui.pending == null;
    const allowed = ui.pending == null and (!unfinished or ui.task_can_cancel);
    const finished_install = ui.task.operation == .creating and ui.task.phase == .complete;

    var esc_triggered = false;
    const allow_esc = can_background or (!unfinished and allowed);
    const modal = task_modal.open(@src(), i18n.t().instances.task_modal_title, height, "instance-task-modal", if (allow_esc) &esc_triggered else null);
    defer modal.deinit();
    if (esc_triggered) {
        if (can_background) ui.queue(.background_task, null) else ui.queue(.close_task, null);
    }

    if (can_background) {
        const footer = task_modal.beginFooter(@src(), 2);
        defer footer.deinit();
        if (footer.action(@src(), 0, i18n.t().common.cancel, .{ .enabled = allowed, .tag = "instance-task-cancel" })) ui.queue(.cancel, null);
        if (footer.action(@src(), 1, i18n.t().instances.run_in_background, .{ .enabled = true, .primary = true, .tag = "instance-task-background" })) ui.queue(.background_task, null);
    } else {
        const footer = task_modal.beginFooter(@src(), 1);
        defer footer.deinit();
        const label = if (unfinished) i18n.t().common.cancel else if (finished_install) i18n.t().instances.done else i18n.t().common.close;
        const tag = if (unfinished) "instance-task-cancel" else "instance-task-close";
        if (footer.action(@src(), 0, label, .{ .enabled = allowed, .primary = !unfinished, .tag = tag })) ui.queue(if (unfinished) .cancel else .close_task, null);
    }

    const failed = ui.task.phase == .failed;
    task_modal.drawHeader(@src(), .{
        .title = taskOperation(ui.task.operation),
        .title_color = if (failed) theme.colors.danger else null,
        .title_tag = "instance-task-operation",
        .subtitle = ui.task.instance_name orelse i18n.t().instances.unknown_instance,
    });

    if (deleting) {
        const summary = task_modal.beginSummary(@src(), .{
            .stage = taskStatus(ui),
            .stage_color = if (failed) theme.colors.danger else if (ui.task.phase == .complete) theme.colors.accent else theme.colors.foreground,
            .stage_tag = "instance-task-status",
            .gap_after = 0,
            .tag = "instance-task-summary",
        });
        defer summary.deinit();
        if (ui.task.failure) |err| if (err != error.Canceled) task_modal.summaryNote(@src(), "instance-task-failure", taskError(err), theme.colors.danger);
        if (ui.task_can_retry and components.button(@src(), i18n.t().instances.retry_save_config, .{ .tag = "instance-task-retry", .enabled = ui.pending == null })) ui.queue(.retry_publication, null);
        if (ui.task.durability_uncertain) task_modal.summaryNote(@src(), "instance-task-durability", durabilityMessage(ui.task.operation), theme.colors.warning);
        if (ui.task.recovery_directory) |path| task_modal.summaryNote(@src(), "instance-task-recovery", i18n.fmt(i18n.t().instances.recovery_dir_fmt, .{ .path = path }), theme.colors.muted);
        return;
    }

    const details = &ui.task.details;
    const status = taskStatus(ui);
    const heading = if (std.mem.endsWith(u8, status, "。"))
        status[0 .. status.len - "。".len]
    else if (std.mem.endsWith(u8, status, "."))
        status[0 .. status.len - 1]
    else
        status;

    const overall_pct: f32 = if (ui.task.phase == .complete)
        1.0
    else if (details.total) |total|
        task_view.fraction(details.completed, total)
    else if (details.total_bytes) |total|
        task_view.fraction(details.received, total)
    else
        0.0;

    const right_metric = if (task_view.percent(details.completed, details.total)) |p| blk: {
        var pct_buf: [16]u8 = undefined;
        const pct = std.fmt.bufPrint(&pct_buf, "{d:.1}", .{p}) catch "0.0";
        break :blk i18n.fmt(i18n.t().instances.overall_progress_fmt, .{ .completed = details.completed, .total = details.total.?, .percent = pct });
    } else i18n.fmt(i18n.t().instances.overall_progress_unknown_fmt, .{ .completed = details.completed });

    var received_buffer: [64]u8 = undefined;
    var total_buffer: [64]u8 = undefined;
    var speed_buffer: [64]u8 = undefined;
    const received = task_view.formatBytes(&received_buffer, details.received) catch "—";
    const bytes = if (details.total_bytes) |total|
        i18n.fmt(i18n.t().instances.transfer_of_fmt, .{ .received = received, .total = task_view.formatBytes(&total_buffer, total) catch "—" })
    else
        i18n.fmt(i18n.t().instances.transfer_fmt, .{ .received = received });
    const transfer_active = ui.task.phase == .working and (details.stage == .downloading or details.stage == .metadata);
    const speed = if (transfer_active)
        i18n.fmt(i18n.t().instances.speed_fmt, .{ .speed = task_view.formatSpeed(&speed_buffer, details.bytes_per_second, true) catch "—" })
    else
        null;

    {
        const summary = task_modal.beginSummary(@src(), .{
            .stage = fmt("{s} · {s}", .{ heading, taskStage(details.stage) }),
            .stage_color = if (failed) theme.colors.danger else if (ui.task.phase == .complete) theme.colors.accent else theme.colors.foreground,
            .stage_tag = "instance-task-status",
            .right_metric = right_metric,
            .right_metric_tag = "instance-task-progress",
            .progress = overall_pct,
            .progress_color = if (failed) theme.colors.danger else if (ui.task.phase == .canceled) theme.colors.muted else theme.colors.accent,
            .detail_left = bytes,
            .detail_left_tag = "instance-task-bytes",
            .detail_right = speed,
            .detail_right_tag = "instance-task-speed",
            .tag = "instance-task-summary",
        });
        defer summary.deinit();
        if (ui.task.failure) |err| if (err != error.Canceled) task_modal.summaryNote(@src(), "instance-task-failure", taskError(err), theme.colors.danger);
        if (ui.task_can_retry and components.button(@src(), i18n.t().instances.retry_save_config, .{ .tag = "instance-task-retry", .enabled = ui.pending == null })) ui.queue(.retry_publication, null);
        if (ui.task.durability_uncertain) task_modal.summaryNote(@src(), "instance-task-durability", durabilityMessage(ui.task.operation), theme.colors.warning);
        if (ui.task.recovery_directory) |path| task_modal.summaryNote(@src(), "instance-task-recovery", i18n.fmt(i18n.t().instances.recovery_dir_fmt, .{ .path = path }), theme.colors.muted);
    }

    const list = task_modal.beginFileList(@src(), "instance-task-files-panel", "instance-task-files");
    defer list.deinit();
    for (details.files[0..@min(details.file_count, details.files.len)], 0..) |*file, index| {
        const pct = task_view.fraction(file.received, file.total);
        const file_failed = if (file.failure) |err| err != error.Canceled else false;
        const file_status: []const u8 = if (file_failed)
            i18n.t().instances.status_failed
        else if (pct >= 1.0)
            i18n.t().instances.done
        else if (file.total != null)
            fmt("{d}%", .{@as(u32, @intFromFloat(@round(pct * 100.0)))})
        else if (file.received > 0)
            task_view.formatBytes(&received_buffer, file.received) catch ""
        else
            "";
        const file_sub: ?[]const u8 = if (file.failure) |err|
            (if (err != error.Canceled and (ui.task.failure == null or ui.task.failure.? != err)) taskError(err) else null)
        else
            null;
        task_modal.fileRow(@src(), .{
            .index = index,
            .name = task_view.basename(if (file.path().len > 0) file.path() else file.name()),
            .subtitle = file_sub,
            .status = file_status,
            .percent = pct,
            .color = if (file_failed) theme.colors.danger else theme.colors.accent,
            .row_tag = fmt("instance-task-file-{d}", .{index}),
            .name_tag = fmt("instance-task-file-name-{d}", .{index}),
            .progress_tag = fmt("instance-task-file-progress-{d}", .{index}),
            .progress_label = if (details.stage == .verifying) i18n.t().instances.file_verify_progress else i18n.t().instances.file_download_progress,
        });
    }
    if (details.file_count == 0) components.hint(@src(), i18n.t().instances.no_file_details);
    if (details.omitted_files > 0) components.hint(@src(), i18n.fmt(i18n.t().instances.omitted_files_fmt, .{ .count = details.omitted_files }));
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
    const dialog = components.modal(@src(), i18n.t().instances.unsaved_title, theme.style.dialogs.unsaved_height);
    defer dialog.deinit();
    {
        const actions = components.modalActions(@src(), 3);
        defer actions.deinit();
        const allowed = enabled and ui.pending == null and !ui.submitted;
        if (actions.action(@src(), 0, i18n.t().instances.save_and_continue, .{ .enabled = allowed })) ui.queue(.save_navigation, null);
        if (actions.action(@src(), 1, i18n.t().instances.discard_changes, .{ .enabled = allowed })) ui.queue(.discard_navigation, null);
        if (actions.action(@src(), 2, i18n.t().common.cancel, .{ .enabled = allowed })) ui.queue(.cancel_navigation, null);
    }
    const body = components.scrollBody(@src());
    defer body.deinit();
    const information = components.modalSection(@src(), .{ .min_height = 68, .gap_after = 0 });
    defer information.deinit();
    components.text(@src(), i18n.t().instances.unsaved_body, theme.colors.muted);
    if (ui.failure) |err| components.text(@src(), i18n.fmt(i18n.t().instances.save_incomplete_fmt, .{ .err = @errorName(err) }), theme.colors.accent);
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
