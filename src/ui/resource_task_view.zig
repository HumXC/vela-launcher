//! Path-bound acquisition task presentation; the controller owns all transactions.
const std = @import("std");
const dvui = @import("dvui");
const content = @import("../application/content_manager.zig");
const state = @import("resource_download_state.zig");
const providers = @import("../core/content_providers.zig");
const tasks = @import("../core/tasks.zig");
const progress_view = @import("instance_task_view.zig");
const components = @import("components.zig");
const i18n = @import("i18n.zig");
const theme = @import("theme.zig");
const fmt = components.fmt;
const task_modal = components.task_modal;
fn fileProgress(ui: *state.Ui, path: []const u8) ?*const tasks.File {
    if (ui.task_details) |*details| for (details.files[0..@min(details.file_count, details.files.len)]) |*file| {
        if (std.mem.eql(u8, file.name(), std.fs.path.basename(path))) return file;
    };
    return null;
}
fn fileVersion(ui: *state.Ui, record: anytype) ?providers.Version {
    const detail = ui.frame() orelse return null;
    for ([_][]const providers.Version{ detail.versions, detail.candidates }) |versions| for (versions) |version| {
        if (version.provider == record.provider and std.mem.eql(u8, version.project_id, record.project_id) and std.mem.eql(u8, version.id, record.version_id)) return version;
    };
    return null;
}
fn item(ui: *state.Ui, path: []const u8, version: ?providers.Version, primary: bool, index: usize) void {
    const progress = fileProgress(ui, path);
    var name = std.fs.path.basename(path);
    if (version) |value| {
        name = value.name;
        if (ui.frame()) |detail| if (value.provider == detail.project.provider and std.mem.eql(u8, value.project_id, detail.project.id)) {
            name = detail.project.name;
        };
        for (ui.catalog) |project| if (project.provider == value.provider and std.mem.eql(u8, project.id, value.project_id)) {
            name = project.name;
            break;
        };
    }
    const failed = if (progress) |file| if (file.failure) |err| err != error.Canceled else false else false;
    const percent: f32 = if (ui.task_state == .succeeded) 1 else if (progress) |file| progress_view.fraction(file.received, file.total) else 0;
    const complete = percent >= 1;
    const status = if (ui.task_state == .succeeded) i18n.t().resources.file_installed else if (failed) i18n.t().resources.file_failed else if (complete) i18n.t().resources.file_downloaded else if (ui.task_state == .canceled) i18n.t().resources.file_canceled else if (ui.task_state == .failed) i18n.t().resources.file_not_applied else if (progress != null) (if (progress.?.total != null) i18n.fmt(i18n.t().resources.file_downloading_pct_fmt, .{ .percent = @as(u32, @intFromFloat(@round(percent * 100))) }) else i18n.t().resources.file_downloading) else i18n.t().resources.file_queued;
    const color = if (failed) theme.colors.danger else if (!complete and (ui.task_state == .failed or ui.task_state == .canceled)) theme.colors.muted else theme.colors.accent;
    task_modal.fileRow(@src(), .{
        .index = index,
        .name = name,
        .subtitle = fmt("{s} · {s}", .{ if (version) |value| value.name else std.fs.path.basename(path), if (primary) i18n.t().resources.primary_resource else i18n.t().resources.dep_resource }),
        .status = status,
        .percent = percent,
        .color = color,
        .progress_tag = fmt("resource-task-file-{d}", .{index}),
    });
}
pub fn draw(ui: *state.Ui, snapshot: content.Snapshot, allowed: bool, comptime failureText: anytype) void {
    const ready = allowed and !snapshot.busy;
    var esc_triggered = false;
    const allow_esc = (ui.task_state == .running and allowed) or (ui.task_state != .running and !snapshot.recovery_required and ready);
    const modal = task_modal.open(@src(), i18n.t().resources.task_modal_title, task_modal.default_height, null, if (allow_esc) &esc_triggered else null);
    defer modal.deinit();
    if (esc_triggered) {
        if (ui.task_state == .running) ui.queue(.background) else ui.queue(.dismiss);
    }

    // Reserve footer first so the scrollable file list expands into the remaining height.
    if (ui.task_state == .running) {
        const footer = task_modal.beginFooter(@src(), 2);
        defer footer.deinit();
        if (footer.action(@src(), 0, i18n.t().resources.cancel_task, .{ .enabled = allowed, .tag = "resource-task-cancel" })) ui.queue(.cancel);
        if (footer.action(@src(), 1, i18n.t().resources.run_in_background, .{ .enabled = allowed, .primary = true, .tag = "resource-task-background" })) ui.queue(.background);
    } else if (snapshot.recovery_required) {
        const footer = task_modal.beginFooter(@src(), 1);
        defer footer.deinit();
        if (snapshot.transactions.len > 0 and footer.action(@src(), 0, i18n.t().resources.recover_state, .{ .enabled = ready, .primary = true, .tag = "resource-task-recover" })) ui.queue(.{ .recover = snapshot.transactions[0] });
    } else {
        const footer = task_modal.beginFooter(@src(), 2);
        defer footer.deinit();
        if (footer.action(@src(), 0, i18n.t().common.close, .{ .enabled = ready, .tag = "resource-task-close" })) ui.queue(.dismiss);
        if (ui.task_state == .succeeded) {
            if (footer.action(@src(), 1, i18n.t().resources.view_local, .{ .enabled = ready, .primary = true, .tag = "resource-task-local" })) ui.queue(.view_local);
        } else if (footer.action(@src(), 1, i18n.t().resources.retry, .{ .enabled = ready, .primary = true, .tag = "resource-task-retry" })) ui.queue(.retry);
    }

    const failed = ui.task_state == .failed;
    const status_color = if (failed) theme.colors.danger else if (ui.task_state == .succeeded) theme.colors.accent else theme.colors.foreground;
    var summary_sub: []const u8 = if (ui.instance) |instance| instance.name else i18n.t().resources.current_instance_fallback;
    if (ui.frame()) |detail| if (detail.version()) |version| {
        summary_sub = fmt("{s} · {s}", .{ summary_sub, version.name });
    };
    task_modal.drawHeader(@src(), .{
        .title = i18n.t().resources.task_modal_title,
        .title_color = if (failed) theme.colors.danger else null,
        .subtitle = summary_sub,
    });

    const message = switch (ui.task_state) {
        .running => if (snapshot.progress) |progress| switch (progress.stage) {
            .installing, .finalizing => i18n.t().resources.stage_applying,
            .verifying => i18n.t().resources.stage_verifying,
            else => i18n.t().resources.stage_downloading,
        } else i18n.t().resources.stage_preparing,
        .succeeded => i18n.t().resources.stage_succeeded,
        .failed => if (snapshot.recovery_required) i18n.t().resources.stage_failed_recovery else i18n.t().resources.stage_failed,
        .canceled => i18n.t().resources.stage_canceled,
        .none => "",
    };

    var overall_pct: f32 = if (ui.task_state == .succeeded) 1.0 else 0.0;
    var detail_left: ?[]const u8 = null;
    var detail_right: ?[]const u8 = null;
    var received_buf: [64]u8 = undefined;
    var total_buf: [64]u8 = undefined;
    var speed_buf: [64]u8 = undefined;
    if (ui.task_details) |*details| {
        if (ui.task_state != .succeeded) {
            if (details.total_bytes) |total| {
                overall_pct = progress_view.fraction(details.received, total);
            } else if (details.total) |total| {
                overall_pct = progress_view.fraction(details.completed, total);
            }
        }
        const rec = progress_view.formatBytes(&received_buf, details.received) catch "—";
        detail_left = if (details.total_bytes) |total|
            fmt("{s} / {s}", .{ rec, progress_view.formatBytes(&total_buf, total) catch "—" })
        else if (details.received > 0)
            rec
        else
            null;
        if (ui.task_state == .running and details.bytes_per_second > 0) {
            detail_right = progress_view.formatSpeed(&speed_buf, details.bytes_per_second, true) catch null;
        }
    } else if (ui.task_state != .succeeded) {
        if (snapshot.progress) |p| {
            if (p.total) |total| overall_pct = progress_view.fraction(p.completed, total);
        }
    }
    const right_metric = fmt("{d}%", .{@as(u32, @intFromFloat(@round(std.math.clamp(overall_pct, 0.0, 1.0) * 100.0)))});

    {
        const summary = task_modal.beginSummary(@src(), .{
            .stage = message,
            .stage_color = status_color,
            .right_metric = right_metric,
            .progress = overall_pct,
            .progress_color = if (failed) theme.colors.danger else if (ui.task_state == .canceled) theme.colors.muted else theme.colors.accent,
            .detail_left = detail_left,
            .detail_right = detail_right,
        });
        defer summary.deinit();
        const note = if (ui.failure) |err| failureText(err) else switch (ui.task_state) {
            .succeeded => i18n.t().resources.hint_succeeded,
            .canceled => i18n.t().resources.hint_canceled,
            else => i18n.t().resources.hint_default,
        };
        task_modal.summaryNote(@src(), null, note, if (failed) theme.colors.danger else theme.colors.muted);
    }

    const list = task_modal.beginFileList(@src(), null, null);
    defer list.deinit();
    if (snapshot.proposal) |proposal| {
        var visible_index: usize = 0;
        for ([_]bool{ true, false }) |root_group| for (proposal.files) |file| {
            if (file.selected == false) continue;
            const primary = if (ui.frame()) |detail| file.record.provider == detail.project.provider and std.mem.eql(u8, file.record.project_id, detail.project.id) else false;
            if (primary != root_group) continue;
            item(ui, file.record.path, fileVersion(ui, file.record), primary, visible_index);
            visible_index += 1;
        };
    } else if (ui.task_details) |*details| for (details.files[0..@min(details.file_count, details.files.len)], 0..) |*file, i| item(ui, file.name(), null, i == 0, i);
}
