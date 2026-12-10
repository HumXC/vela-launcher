const std = @import("std");
const dvui = @import("dvui");
const lifecycle = @import("../core/lifecycle.zig");
const shutdown = @import("../core/shutdown.zig");
const theme = @import("theme.zig");
const components = @import("components.zig");
const i18n = @import("i18n.zig");
const R = dvui.Rect;

fn operationLabel(op: shutdown.Operation) []const u8 {
    const s = i18n.t().shutdown;
    return switch (op) {
        .instance_install => s.op_instance_install,
        .java_install => s.op_java_install,
        .pack_install => s.op_pack_install,
        .pack_update => s.op_pack_update,
        .mod_install => s.op_mod_install,
        .resourcepack_install => s.op_resourcepack_install,
        .shader_install => s.op_shader_install,
        .save_backup => s.op_save_backup,
        .save_copy => s.op_save_copy,
        .save_restore => s.op_save_restore,
    };
}

fn cancelButtonLabel(summary: shutdown.Summary) []const u8 {
    const s = i18n.t().shutdown;
    if (summary.count() == 1) {
        inline for (@typeInfo(shutdown.Operation).@"enum".field_names) |field| {
            const op: shutdown.Operation = @field(shutdown.Operation, field);
            if (summary.contains(op)) {
                return switch (op) {
                    .save_backup, .save_copy, .save_restore, .pack_update => s.cancel_ops_and_quit,
                    else => s.cancel_install_and_quit,
                };
            }
        }
    }
    return if (summary.contains(.save_backup) or summary.contains(.save_copy) or summary.contains(.save_restore) or summary.contains(.pack_update))
        s.cancel_ops_and_quit
    else
        s.cancel_install_and_quit;
}

/// Call only while Policy.shutdown == .prompt; the caller applies the choice.
pub fn draw(summary: shutdown.Summary, can_pause: bool) ?lifecycle.CloseChoice {
    var open = true;
    var choice: ?lifecycle.CloseChoice = null;
    {
        const dialog_height = if (can_pause) theme.style.dialogs.shutdown_height + 52 else theme.style.dialogs.shutdown_height;
        const s = i18n.t().shutdown;
        const modal = components.modalWithClose(@src(), s.title, dialog_height, &open);
        defer modal.deinit();
        const previous_clip = dvui.clip(modal.data().rectScale().r);
        defer dvui.clipSet(previous_clip);
        // Reserve the entire footer before the text takes the remaining space.
        {
            const actions = dvui.box(@src(), .{}, .{
                .tag = "shutdown-actions",
                .expand = .horizontal,
                .gravity_y = 1,
                .padding = R.all(0),
                .margin = .{ .y = theme.style.dialogs.footer_gap },
                .background = false,
            });
            defer actions.deinit();
            if (components.button(@src(), s.keep_open, .{ .tag = "shutdown-keep-open", .expand = true, .primary = true, .placement = .footer })) choice = .keep_open;
            if (dvui.firstFrame(modal.data().id)) {
                if (dvui.tagGet("shutdown-keep-open")) |button| dvui.focusWidget(button.id, null, null);
            }
            if (can_pause) {
                _ = dvui.spacer(@src(), .{ .min_size_content = .height(12) });
                if (components.button(@src(), s.pause_and_quit, .{ .tag = "shutdown-pause-and-quit", .expand = true, .placement = .footer })) choice = .pause_and_quit;
            }
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(12) });
            if (components.button(@src(), cancelButtonLabel(summary), .{ .tag = "shutdown-cancel-and-quit", .expand = true, .destructive = true, .placement = .footer })) choice = .cancel_and_quit;
        }
        {
            const content = components.scrollArea(@src(), .{ .horizontal = .none }, .{
                .tag = "shutdown-information",
                .expand = .both,
                .padding = R.all(0),
                .margin = R.all(0),
                .border = R.all(0),
                .background = false,
            });
            defer content.deinit();
            const information = components.modalSection(@src(), .{ .min_height = 0, .gap_after = 0, .tag = "shutdown-information-panel" });
            defer information.deinit();
            {
                const question = dvui.textLayout(@src(), .{}, .{
                    .font = theme.headingFont(),
                    .expand = .horizontal,
                    .padding = R.all(0),
                    .margin = .{ .y = 8, .h = 8 },
                    .background = false,
                });
                defer question.deinit();
                if (summary.count() == 1) {
                    inline for (@typeInfo(shutdown.Operation).@"enum".field_names) |field| {
                        const operation: shutdown.Operation = @field(shutdown.Operation, field);
                        if (summary.contains(operation)) question.addText(i18n.fmt(s.single_prompt, .{ .op = operationLabel(operation) }), .{});
                    }
                } else {
                    question.addText(if (summary.any()) s.multi_prompt else s.idle_prompt, .{});
                }
            }
            {
                const status = dvui.textLayout(@src(), .{}, .{
                    .expand = .horizontal,
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .color_text = .{ .color = theme.colors.muted },
                    .background = false,
                });
                defer status.deinit();
                if (summary.count() > 1) {
                    inline for (@typeInfo(shutdown.Operation).@"enum".field_names) |field| {
                        const operation: shutdown.Operation = @field(shutdown.Operation, field);
                        if (summary.contains(operation)) {
                            status.addText(operationLabel(operation), .{});
                            status.addText("\n", .{});
                        }
                    }
                }
                status.addText(
                    if (can_pause) s.hint_can_pause else s.hint_cannot_pause,
                    .{ .color_text = .{ .color = theme.colors.muted } },
                );
            }
        }
        for (dvui.events()) |*event| {
            if (!dvui.eventMatch(event, .{
                .id = modal.data().id,
                .focus_id = dvui.focusedWidgetIdInCurrentSubwindow(),
                .r = modal.data().rectScale().r,
            })) continue;
            if (event.evt == .key and event.evt.key.action == .down and event.evt.key.code == .escape) {
                event.handle(@src(), modal.data());
                open = false;
            }
        }
    }
    return if (!open) .keep_open else choice;
}

test {
    std.testing.refAllDecls(@This());
}
