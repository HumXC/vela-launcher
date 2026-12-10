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
const task_style = @import("download_task_style.zig");
const text = task_style.text;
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
    task_style.fileCard(index, name, fmt("{s} · {s}", .{ if (version) |value| value.name else std.fs.path.basename(path), if (primary) i18n.t().resources.primary_resource else i18n.t().resources.dep_resource }), status, percent, color, fmt("resource-task-file-{d}", .{index}));
}
pub fn draw(ui: *state.Ui, snapshot: content.Snapshot, allowed: bool, comptime failureText: anytype) void {
    const modal = components.modalPanel(@src(), i18n.t().resources.task_modal_title, task_style.modal_height, null);
    defer modal.deinit();
    const layout = task_style.Layout.current();
    const width = layout.width;
    const footer_y = layout.footer_y;
    const compact = layout.compact;
    const body_y = layout.body_y;
    const hint_y = layout.hint_y;
    const failed = ui.task_state == .failed;
    const status_color = if (failed) theme.colors.danger else if (ui.task_state == .succeeded) theme.colors.accent else theme.colors.muted;
    text(@src(), i18n.t().resources.task_modal_title, theme.fontSized(24), .{ .w = width, .h = 36 }, if (failed) theme.colors.danger else theme.colors.foreground);
    var summary: []const u8 = if (ui.instance) |instance| instance.name else i18n.t().resources.current_instance_fallback;
    if (ui.frame()) |detail| if (detail.version()) |version| {
        summary = fmt("{s} · {s}", .{ summary, version.name });
    };
    text(@src(), summary, theme.bodyFont(), .{ .y = if (compact) 44 else 52, .w = width, .h = 24 }, theme.colors.muted);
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
    text(@src(), message, theme.bodyFont(), .{ .y = if (compact) 76 else 88, .w = width, .h = 24 }, status_color);
    _ = dvui.separator(@src(), .{ .rect = .{ .y = if (compact) 108 else 128, .w = width, .h = 1 }, .padding = .all(0), .margin = .all(0), .color_border = .{ .color = theme.colors.outline } });
    {
        const scroll = components.scrollArea(@src(), .{ .horizontal = .none }, .{ .rect = .{ .y = body_y, .w = width, .h = @max(0, hint_y - body_y - 16) }, .padding = .all(0), .margin = .all(0), .background = false });
        defer scroll.deinit();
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
    if (!compact) text(@src(), if (ui.failure) |err| failureText(err) else switch (ui.task_state) {
        .succeeded => i18n.t().resources.hint_succeeded,
        .canceled => i18n.t().resources.hint_canceled,
        else => i18n.t().resources.hint_default,
    }, theme.bodyFont(), .{ .y = hint_y, .w = width, .h = 48 }, if (failed) theme.colors.danger else theme.colors.muted);
    {
        const actions = dvui.box(@src(), .{ .dir = .horizontal }, .{ .rect = .{ .y = footer_y, .w = width, .h = 48 }, .padding = .all(0), .margin = .all(0), .background = false });
        defer actions.deinit();
        const ready = allowed and !snapshot.busy;
        if (ui.task_state == .running) {
            if (components.button(@src(), i18n.t().resources.run_in_background, .{ .enabled = allowed, .min_width = 144, .placement = .footer, .tag = "resource-task-background" })) ui.queue(.background);
            if (components.button(@src(), i18n.t().resources.cancel_task, .{ .enabled = allowed, .gravity_x = 1, .min_width = 144, .placement = .footer, .tag = "resource-task-cancel" })) ui.queue(.cancel);
        } else if (snapshot.recovery_required) {
            if (snapshot.transactions.len > 0 and components.button(@src(), i18n.t().resources.recover_state, .{ .enabled = ready, .primary = true, .gravity_x = 1, .min_width = 144, .placement = .footer, .tag = "resource-task-recover" })) ui.queue(.{ .recover = snapshot.transactions[0] });
        } else {
            if (ui.task_state == .succeeded) {
                if (components.button(@src(), i18n.t().resources.view_local, .{ .enabled = ready, .primary = true, .min_width = 144, .placement = .footer, .tag = "resource-task-local" })) ui.queue(.view_local);
            } else if (components.button(@src(), i18n.t().resources.retry, .{ .enabled = ready, .primary = true, .min_width = 144, .placement = .footer, .tag = "resource-task-retry" })) ui.queue(.retry);
            if (components.button(@src(), i18n.t().common.close, .{ .enabled = ready, .gravity_x = 1, .min_width = 144, .placement = .footer, .tag = "resource-task-close" })) ui.queue(.dismiss);
        }
    }
}
