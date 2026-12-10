//! World operation modals (copy, rename, restore, delete).
const std = @import("std");
const dvui = @import("dvui");
const config = @import("../../core/config.zig");
const worlds_manager = @import("../../application/worlds_manager.zig");
const theme = @import("../theme.zig");
const components = @import("../components.zig");
const i18n = @import("../i18n.zig");
const state = @import("state.zig");

const Ui = state.Ui;
const Draft = state.Draft;
const findInstance = state.findInstance;
const selectedInstance = state.selectedInstance;
const sameInstance = state.sameInstance;
const sameId = state.sameId;
const fmt = state.fmt;
const title = state.title;
const failureText = state.failureText;

fn draftBlocked(draft: *const Draft, doc: *const config.Document, manager: *worlds_manager.Manager) ?anyerror {
    const snapshot = manager.snapshot();
    if (snapshot.worker_active) return error.Busy;
    const current = snapshot.instance orelse return error.SelectionChanged;
    const selected = selectedInstance(doc) orelse return error.SelectionChanged;
    if (!sameInstance(draft.source, current) or !sameInstance(draft.source, selected)) return error.SelectionChanged;
    const target_folder = if (draft.operation == .restore) std.mem.sliceTo(&draft.name, 0) else draft.folder;
    for (snapshot.worlds) |world| {
        if (std.mem.eql(u8, world.folder, target_folder) and world.access != .available) return error.WorldLocked;
    }
    if (draft.operation == .copy) {
        if (draft.target_id) |id| {
            _ = findInstance(doc, id) orelse return error.InstanceNotFound;
        } else return error.TargetRequired;
    }
    return null;
}

/// Call outside the page root. Only Ui-owned drafts are retained across frames.
pub fn drawModal(ui: *Ui, doc: *const config.Document, manager: *worlds_manager.Manager) !void {
    if (ui.draft == null) return;
    const draft = &ui.draft.?;
    const height: f32 = switch (draft.operation) {
        .copy => theme.style.dialogs.world_copy_height,
        .restore => theme.style.dialogs.world_restore_height,
        .rename_folder => theme.style.dialogs.world_folder_height,
        .rename_display => theme.style.dialogs.world_rename_height,
        .delete => theme.style.dialogs.world_delete_height,
    };
    {
        const modal = components.modalWithClose(@src(), title(draft.operation), height, &draft.open);
        defer modal.deinit();
        const action = components.modalFormActions(@src(), .{ .save_label = switch (draft.operation) {
            .copy => i18n.t().worlds.modal_copy_btn,
            .restore => i18n.t().common.restore,
            .delete => i18n.t().worlds.modal_delete_btn,
            .rename_display, .rename_folder => i18n.t().common.save,
        }, .save_enabled = draftBlocked(draft, doc, manager) == null and draft.confirmed and !ui.select_queued and ui.draft_action == .none });
        if (action == .cancel) draft.open = false;
        const scroll = components.scrollBody(@src());
        defer scroll.deinit();
        {
            const identity = components.modalSection(@src(), .{ .min_height = 128, .tag = "world-dialog-identity" });
            defer identity.deinit();
            components.text(@src(), i18n.fmt(i18n.t().worlds.modal_world_fmt, .{ .name = draft.display_name }), theme.colors.muted);
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.row_gap) });
            components.text(@src(), i18n.fmt(i18n.t().worlds.modal_source_fmt, .{ .name = draft.source.name }), theme.colors.muted);
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.row_gap) });
            if (draft.operation == .restore) {
                components.text(@src(), i18n.fmt(i18n.t().worlds.modal_restore_record_fmt, .{ .id = draft.backup_id, .part = if (draft.part == .original) i18n.t().worlds.part_original else i18n.t().worlds.part_overwritten }), theme.colors.muted);
            } else components.text(@src(), i18n.fmt(i18n.t().worlds.modal_folder_fmt, .{ .folder = draft.folder }), theme.colors.muted);
        }
        const confirmation = components.modalSection(@src(), .{ .min_height = switch (draft.operation) {
            .copy => 284,
            .restore => 220,
            .rename_folder => 216,
            .rename_display, .delete => 176,
        }, .gap_after = 0, .tag = "world-dialog-confirmation" });
        defer confirmation.deinit();
        if (draft.operation != .delete) {
            // The dialog confirmation section already owns the form inset.
            if (draft.operation == .copy) {
                const a = dvui.currentWindow().arena();
                const labels = try a.alloc([]const u8, doc.instances.len + 1);
                const ids = try a.alloc(?[]const u8, doc.instances.len + 1);
                labels[0] = i18n.t().worlds.choose_target_instance;
                ids[0] = null;
                var count: usize = 1;
                var selected: usize = 0;
                for (doc.instances) |instance| {
                    if (std.mem.eql(u8, instance.id, draft.source.id)) continue;
                    labels[count] = instance.name;
                    ids[count] = instance.id;
                    if (sameId(draft.target_id, instance.id)) selected = count;
                    count += 1;
                }
                components.fieldLabel(@src(), i18n.t().worlds.target_instance);
                var choice: ?usize = selected;
                if (components.dropdown(@src(), i18n.t().worlds.target_instance, labels[0..count], .{ .choice_nullable = &choice }, .{ .placeholder = i18n.t().worlds.choose_target_instance, .null_selectable = false }, .{})) {
                    const index = choice orelse 0;
                    if (ids[index]) |id| try draft.setTarget(id) else {
                        draft.target_id = null;
                        draft.confirmed = false;
                        draft.replace_backed_up = false;
                    }
                }
            }
            const label = if (draft.operation == .rename_display) i18n.t().worlds.new_display_name else if (draft.operation == .rename_folder) i18n.t().worlds.new_folder_name else i18n.t().worlds.target_folder_name;
            if (components.field(@src(), label, &draft.name, .{ .gap_after = 0 })) {
                draft.confirmed = false;
                draft.replace_backed_up = false;
                draft.name_too_long = false;
            }
        }
        if (draft.operation != .delete) _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.card_gap) });
        if (draft.name_too_long) components.text(@src(), i18n.t().worlds.name_too_long, theme.colors.danger);
        if (draft.operation == .copy or draft.operation == .restore) {
            _ = components.checkbox(@src(), &draft.replace_backed_up, i18n.t().worlds.replace_backup_checkbox, true);
        }
        if (draft.operation == .delete) {
            components.text(@src(), i18n.t().worlds.delete_warning, theme.colors.warning);
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.card_gap) });
        }
        _ = components.checkbox(@src(), &draft.confirmed, switch (draft.operation) {
            .delete => i18n.t().worlds.confirm_delete,
            .rename_display => i18n.t().worlds.confirm_rename_display,
            .rename_folder => i18n.t().worlds.confirm_rename_folder,
            .copy => i18n.t().worlds.confirm_copy,
            .restore => i18n.t().worlds.confirm_restore,
        }, true);
        const blocked = draftBlocked(draft, doc, manager);
        if (blocked) |err| components.text(@src(), failureText(err), theme.colors.warning);
        if (components.shouldAlert(ui.failure, &ui.alerted_failure)) |err| components.alert(@src(), i18n.t().worlds.op_failed_title, failureText(err));
        if (action == .save and draft.open and blocked == null and draft.confirmed and !ui.select_queued) {
            ui.queueDraft(doc) catch |err| {
                ui.failure = err;
                return;
            };
        }
    }
    if (!draft.open) ui.draft_action = .cancel;
}
