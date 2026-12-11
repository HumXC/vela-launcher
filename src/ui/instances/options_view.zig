const std = @import("std");
const dvui = @import("dvui");
const theme = @import("../theme.zig");
const components = @import("../components.zig");
const i18n = @import("../i18n.zig");
const manager_module = @import("../../application/instances_manager.zig");
const java_module = @import("../../application/java_manager.zig");
const forge_wayland = @import("../../core/forge_wayland.zig");
const inst_state = @import("state.zig");
const wizard = @import("wizard_view.zig");
const R = dvui.Rect;
const metrics = inst_state.metrics;
const Ui = inst_state.Ui;
const Draft = inst_state.Draft;
const text = inst_state.text;
const setText = inst_state.setText;
const settingsMode = inst_state.settingsMode;
const loaderTitle = inst_state.loaderTitle;
const failureMessage = inst_state.failureMessage;
const taskFailureOwned = inst_state.taskFailureOwned;
const validText = inst_state.validText;
const wizardFooterButton = wizard.wizardFooterButton;

const fmt = components.fmt;

fn javaChoice(path: []const u8, registered_java: []const java_module.Runtime) ?usize {
    if (path.len == 0) return 0;
    for (registered_java, 0..) |runtime, index| if (std.mem.eql(u8, path, runtime.path)) return index + 1;
    return null;
}

fn chooseJava(draft: *Draft, registered_java: []const java_module.Runtime, choice: usize) !void {
    if (choice == 0) return setText(&draft.java_path, "");
    if (choice > registered_java.len) return error.JavaNotRegistered;
    const path = registered_java[choice - 1].path;
    if (!validText(path, false)) return error.InvalidJavaPath;
    // Registry commits replace its arena; only draft-owned bytes outlive this frame.
    try setText(&draft.java_path, path);
}

pub fn settingsGap() f32 {
    return if (dvui.windowRect().h < 480) theme.spacing.compact_field_gap else theme.spacing.field_gap;
}

pub fn settingsLabelGap() f32 {
    return if (dvui.windowRect().h < 480) theme.spacing.compact_label_gap else theme.spacing.field_label_gap;
}

fn settingsFieldLabel(src: std.builtin.SourceLocation, name: []const u8, tag: []const u8) void {
    const label = dvui.textLayout(src, .{}, .{ .tag = tag, .role = .label, .tab_index = 0, .font = theme.bodyFont(), .expand = .horizontal, .max_size_content = .width(0), .background = false, .padding = R.all(0), .margin = .{ .h = settingsLabelGap() } });
    label.addText(name, .{});
    label.deinit();
}

fn javaPicker(ui: *Ui, src: std.builtin.SourceLocation, registered_java: []const java_module.Runtime, enabled: bool) void {
    settingsFieldLabel(src, "Java", "instance-settings-java-label");
    const choice = javaChoice(text(&ui.draft.java_path), registered_java);
    var label_buf: [64]u8 = undefined;
    const label = if (choice) |index| if (index == 0) i18n.t().instances.auto_select else fmt("{s}", .{@import("../../core/java_runtime.zig").displayName(&label_buf, registered_java[index - 1].vendor, registered_java[index - 1].major)}) else i18n.t().instances.keep_existing_java;
    // A disabled picker keeps the dropdown line leading, not TextEntry glyph padding.
    const control_options = theme.controlOptions(@max(theme.bodyFont().lineHeight(), theme.bodyFont().textSize(label).h));
    if (enabled) {
        const arena = dvui.currentWindow().arena();
        var labels_slice: []const []const u8 = &.{};
        if (arena.alloc([]const u8, registered_java.len + 1)) |labels| {
            labels[0] = i18n.t().instances.auto_select;
            for (registered_java, 0..) |runtime, index| {
                var item_buf: [64]u8 = undefined;
                labels[index + 1] = fmt("{s}", .{@import("../../core/java_runtime.zig").displayName(&item_buf, runtime.vendor, runtime.major)});
            }
            labels_slice = labels;
        } else |_| {}
        var selected = choice;
        const res = components.dropdownEx(src, "Java", labels_slice, .{ .choice_nullable = &selected }, .{ .placeholder = i18n.t().instances.keep_existing_java }, control_options.override(.{ .tag = "instance-settings-java", .label = .{ .text = "Java" }, .expand = .horizontal, .max_size_content = .width(0), .id_extra = 1, .margin = R.all(0) }));
        dvui.tag("instance-settings-java-control", .{ .id = res.id, .rect = res.rect, .visible = res.visible });
        if (dvui.focusedWidgetId() == res.id) {
            ui.focus.widget = @backingInt(res.id);
            ui.focus.subwindow = @backingInt(dvui.focusedSubwindowId());
        }
        if (res.changed) {
            if (selected) |idx| {
                chooseJava(&ui.draft, registered_java, idx) catch |err| {
                    ui.failure = err;
                };
            }
        }
    } else {
        const res = components.disabledDropdown(src, label, control_options.override(.{ .tag = "instance-settings-java", .label = .{ .text = "Java" }, .expand = .horizontal, .max_size_content = .width(0), .id_extra = 1, .margin = R.all(0) }));
        dvui.tag("instance-settings-java-control", .{ .id = res.id, .rect = res.rect, .visible = res.visible });
    }
    if (choice == null) components.text(@src(), if (std.mem.eql(u8, text(&ui.draft.java_path), text(&ui.draft.original_java_path))) i18n.t().instances.java_saved_missing_hint else i18n.t().instances.java_selected_missing_hint, theme.colors.muted);
    if (registered_java.len == 0) components.text(@src(), i18n.t().instances.no_registered_java_hint, theme.colors.muted);
}

fn installedEntry(ui: *Ui, src: std.builtin.SourceLocation, name: []const u8, tag: []const u8, buffer: []u8, numeric: bool, enabled: bool) void {
    settingsFieldLabel(src, name, fmt("{s}-label", .{tag}));
    var input: dvui.TextEntryWidget = undefined;
    input.init(src, .{ .text = .{ .buffer = buffer } }, components.entryOptions(name, .{ .tag = tag, .gap_after = 0 }).override(.{ .id_extra = 1, .tab_index = if (enabled) null else 0, .color_text = if (enabled) null else .{ .color = theme.colors.muted } }));
    defer theme.deinitEntry(&input);
    if (!enabled) if (input.data().accesskit_node()) |node| dvui.AccessKit.nodeSetDisabled(node);
    if (enabled) input.processEvents();
    if (numeric and enabled) input.filterIn("0123456789");
    theme.drawEntry(&input, false);
    if (enabled and dvui.focusedWidgetId() == input.data().id) {
        ui.focus.widget = @backingInt(input.data().id);
        ui.focus.subwindow = @backingInt(dvui.focusedSubwindowId());
    }
}

fn installedForgeWayland(ui: *Ui, src: std.builtin.SourceLocation, enabled: bool) void {
    const row_height = @max(theme.sizing.switch_height, theme.bodyFont().lineHeight());
    var control: dvui.ButtonWidget = undefined;
    control.init(src, .{ .grayed = !enabled, .draw_focus = false }, .{ .tag = "instance-settings-forge-wayland", .label = .{ .text = i18n.t().instances.disable_forge_early_window }, .role = .ak_switch, .expand = .horizontal, .max_size_content = .width(0), .min_size_content = .{ .h = row_height }, .padding = R.all(0), .border = R.all(0), .margin = .{ .h = 4 }, .background = false, .tab_index = if (enabled) null else 0 });
    defer control.deinit();
    components.buttonState(&control, enabled, false);
    if (enabled and control.clicked()) ui.draft.disable_forge_early_window = !ui.draft.disable_forge_early_window;
    if (control.data().accesskit_node()) |node| dvui.AccessKit.nodeSetToggled(node, if (ui.draft.disable_forge_early_window) .ak_true else .ak_false);
    dvui.labelNoFmt(@src(), i18n.t().instances.disable_forge_early_window, .{}, .{ .tag = "instance-settings-forge-wayland-label", .font = theme.bodyFont(), .expand = .horizontal, .gravity_y = 0.5, .max_size_content = .width(0), .padding = R.all(0), .margin = .{ .w = theme.sizing.switch_width + theme.spacing.row_gap }, .color_text = if (enabled) null else .{ .color = theme.colors.muted }, .role = .none, .tab_index = 0 });
    const track = theme.surface.box(@src(), .{}, .{ .tag = "instance-settings-forge-wayland-switch", .rect = .{ .x = @max(0, control.data().contentRect().w - theme.sizing.switch_width), .y = (row_height - theme.sizing.switch_height) / 2, .w = theme.sizing.switch_width, .h = theme.sizing.switch_height }, .padding = R.all(0), .margin = R.all(0), .corners = .all(theme.sizing.switch_height / 2), .border = R.all(0), .background = true, .color_fill = .{ .color = if (ui.draft.disable_forge_early_window) theme.colors.accent else theme.colors.muted }, .role = .none, .tab_index = 0 });
    const knob = theme.surface.box(@src(), .{}, .{ .tag = "instance-settings-forge-wayland-knob", .rect = .{ .x = if (ui.draft.disable_forge_early_window) theme.sizing.switch_width - theme.sizing.switch_inset - theme.sizing.switch_knob else theme.sizing.switch_inset, .y = theme.sizing.switch_inset, .w = theme.sizing.switch_knob, .h = theme.sizing.switch_knob }, .padding = R.all(0), .margin = R.all(0), .background = true, .border = R.all(0), .corners = .all(theme.sizing.switch_knob / 2), .color_fill = .{ .color = theme.colors.foreground }, .role = .none, .tab_index = 0 });
    knob.deinit();
    track.deinit();
    if (enabled and dvui.focusedWidgetId() == control.data().id) {
        ui.focus.widget = @backingInt(control.data().id);
        ui.focus.subwindow = @backingInt(dvui.focusedSubwindowId());
    }
}

fn installedDebug(ui: *Ui, src: std.builtin.SourceLocation, enabled: bool) void {
    const row_height = theme.style.cards.disclosure_height;
    var control: dvui.ButtonWidget = undefined;
    control.init(src, .{ .grayed = !enabled, .draw_focus = false }, .{ .tag = "instance-settings-debug", .label = .{ .text = i18n.t().instances.debug_launch }, .role = .ak_switch, .expand = .horizontal, .gravity_y = 0.5, .max_size_content = .width(0), .min_size_content = .{ .h = row_height }, .padding = R.all(0), .border = R.all(0), .margin = R.all(0), .background = false, .tab_index = if (enabled) null else 0 });
    defer control.deinit();
    components.buttonState(&control, enabled, false);
    if (enabled and control.clicked()) ui.draft.debug_launch = !ui.draft.debug_launch;
    if (control.data().accesskit_node()) |node| dvui.AccessKit.nodeSetToggled(node, if (ui.draft.debug_launch) .ak_true else .ak_false);
    dvui.labelNoFmt(@src(), i18n.t().instances.debug_launch, .{}, .{ .tag = "instance-settings-debug-label", .font = theme.bodyFont(), .expand = .horizontal, .gravity_y = 0.5, .max_size_content = .width(0), .padding = R.all(0), .margin = .{ .w = theme.sizing.switch_width + theme.spacing.row_gap }, .color_text = if (enabled) null else .{ .color = theme.colors.muted }, .role = .none, .tab_index = 0 });
    const track = theme.surface.box(@src(), .{}, .{ .tag = "instance-settings-debug-switch", .rect = .{ .x = @max(0, control.data().contentRect().w - theme.sizing.switch_width), .y = (row_height - theme.sizing.switch_height) / 2, .w = theme.sizing.switch_width, .h = theme.sizing.switch_height }, .padding = R.all(0), .margin = R.all(0), .corners = .all(theme.sizing.switch_height / 2), .border = R.all(0), .background = true, .color_fill = .{ .color = if (ui.draft.debug_launch) theme.colors.accent else theme.colors.muted }, .role = .none, .tab_index = 0 });
    const knob = theme.surface.box(@src(), .{}, .{ .tag = "instance-settings-debug-knob", .rect = .{ .x = if (ui.draft.debug_launch) theme.sizing.switch_width - theme.sizing.switch_inset - theme.sizing.switch_knob else theme.sizing.switch_inset, .y = theme.sizing.switch_inset, .w = theme.sizing.switch_knob, .h = theme.sizing.switch_knob }, .padding = R.all(0), .margin = R.all(0), .background = true, .border = R.all(0), .corners = .all(theme.sizing.switch_knob / 2), .color_fill = .{ .color = theme.colors.foreground }, .role = .none, .tab_index = 0 });
    knob.deinit();
    track.deinit();
    if (enabled and dvui.focusedWidgetId() == control.data().id) {
        ui.focus.widget = @backingInt(control.data().id);
        ui.focus.subwindow = @backingInt(dvui.focusedSubwindowId());
    }
}

pub fn drawSettingsFooter(ui: *Ui, enabled: bool) void {
    const footer = dvui.box(@src(), .{ .dir = .horizontal }, .{ .tag = "instance-settings-footer", .expand = .horizontal, .max_size_content = .width(0), .gravity_y = 1, .min_size_content = .{ .h = metrics.control_height }, .padding = R.all(0), .margin = .{ .y = theme.spacing.footer_gap }, .background = false });
    defer footer.deinit();
    const width = theme.footerButtonWidth(footer.data().contentRect().w);
    if (wizardFooterButton(@src(), i18n.t().common.cancel, "instance-settings-cancel", enabled, false, width)) ui.queue(.close, null);
    const retry = ui.task.operation == .renaming and ui.task_can_retry;
    const save_label = if (retry) i18n.t().instances.retry_save else if (ui.submitted) i18n.t().instances.saving else i18n.t().common.save;
    if (wizardFooterButton(@src(), save_label, "instance-settings-save", if (retry) ui.pending == null else enabled, true, width)) ui.queue(if (retry) .retry_publication else .submit, null);
}

pub fn alertFormFailure(ui: *Ui) void {
    const active: ?anyerror = if (!taskFailureOwned(ui)) (if (ui.failure) |err| (if (err == error.Canceled) null else err) else null) else null;
    if (components.shouldAlert(active, &ui.alerted_failure)) |err| {
        components.alert(@src(), i18n.t().instances.op_failed_title, failureMessage(err));
    }
}

pub fn drawEditor(ui: *Ui, manager: *manager_module.Manager, registered_java: []const java_module.Runtime, enabled: bool) void {
    const locked = !enabled or ui.submitted or ui.navigation.isActive() or ui.pending != null or manager.isBusy() or manager.snapshot().phase == .awaiting_publication;
    if (settingsMode(ui.mode)) {
        const editable = !locked and ui.mode != .delete_confirm;
        {
            const panel = components.formPanel(@src(), .{ .tag = "instance-identity", .options = .{ .margin = R.all(0) } });
            defer panel.deinit();
            installedEntry(ui, @src(), i18n.t().instances.field_name, "instance-settings-name", &ui.draft.name, false, editable);
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.field_gap) });
            javaPicker(ui, @src(), registered_java, editable);
        }
        {
            const actions = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = .{ .y = theme.spacing.group_gap, .h = theme.spacing.group_gap }, .background = false });
            defer actions.deinit();
            if (ui.draft.id != null and components.button(@src(), i18n.t().instances.manage_resources, .{ .standalone = true, .tag = "instance-manage-mods", .enabled = editable, .expand = true, .placement = .footer })) ui.manage_requested = true;
        }
        {
            const available = dvui.parentGet().data().contentRect().w;
            const side_by_side = available >= theme.style.layout.resources_breakpoint;
            const memory_width = (available - theme.spacing.card_gap) * theme.style.layout.memory_share;
            const field_height = @max(theme.bodyFont().lineHeight(), theme.bodyFont().textSize(i18n.t().instances.min_memory).h) + settingsLabelGap() + metrics.control_height;
            const row = dvui.box(@src(), .{ .dir = if (side_by_side) .horizontal else .vertical }, .{ .tag = "instance-resources-row", .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = .{ .h = theme.spacing.group_gap }, .background = false });
            defer row.deinit();
            {
                const panel = components.bentoPanel(@src(), .{
                    .tag = "instance-resources",
                    .expand = if (side_by_side) .none else .horizontal,
                    .min_size_content = .{ .w = if (side_by_side) memory_width - 2 * theme.spacing.panel_padding else 0, .h = if (side_by_side) field_height else 0 },
                    .max_size_content = .width(if (side_by_side) memory_width - 2 * theme.spacing.panel_padding else 0),
                    .margin = if (side_by_side) .{ .w = theme.spacing.card_gap } else .{ .h = theme.spacing.group_gap },
                });
                defer panel.deinit();
                const fields = dvui.box(@src(), .{ .dir = if (side_by_side) .horizontal else .vertical, .equal_space = side_by_side }, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = R.all(0), .background = false });
                defer fields.deinit();
                {
                    const field = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = if (side_by_side) .{ .w = theme.spacing.field_gap / 2 } else .{ .h = theme.spacing.field_gap }, .background = false });
                    defer field.deinit();
                    installedEntry(ui, @src(), i18n.t().instances.min_memory, "instance-settings-min-memory", &ui.draft.min_memory, true, editable);
                }
                {
                    const field = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = .{ .x = if (side_by_side) theme.spacing.field_gap / 2 else 0 }, .background = false });
                    defer field.deinit();
                    installedEntry(ui, @src(), i18n.t().instances.max_memory, "instance-settings-max-memory", &ui.draft.memory, true, editable);
                }
            }
            {
                const debug_pad_x = theme.spacing.panel_padding - theme.sizing.control_border;
                const debug_pad_y = if (side_by_side) debug_pad_x else theme.style.cards.disclosure_top - theme.sizing.control_border;
                const panel = components.bentoPanel(@src(), .{
                    .tag = "instance-debug",
                    .padding = .{ .x = debug_pad_x, .w = debug_pad_x, .y = debug_pad_y, .h = debug_pad_y },
                    .min_size_content = .height(if (side_by_side) field_height else theme.style.cards.disclosure_height),
                    .margin = R.all(0),
                });
                defer panel.deinit();
                installedDebug(ui, @src(), editable);
            }
        }
        if (forge_wayland.shouldShowOption(ui.draft.loader)) {
            const pad = theme.spacing.panel_padding - theme.sizing.control_border;
            const panel = components.bentoPanel(@src(), .{
                .tag = "instance-forge-wayland",
                .padding = R.all(pad),
                .margin = .{ .h = theme.spacing.group_gap },
            });
            defer panel.deinit();
            installedForgeWayland(ui, @src(), editable);
            components.textBlock(@src(), i18n.t().instances.disable_forge_early_window_desc, .{ .font = theme.captionFont(), .color_text = .{ .color = theme.colors.muted } });
        }
        if (components.button(@src(), i18n.t().common.delete, .{ .standalone = true, .tag = "instance-settings-delete", .expand = true, .placement = .footer, .enabled = editable, .destructive = true })) {
            // Restore the actual trigger, rather than an older entry that would scroll into view.
            if (dvui.tagGet("instance-settings-delete")) |trigger| {
                ui.focus.widget = @backingInt(trigger.id);
                ui.focus.subwindow = @backingInt(dvui.subwindowCurrentId());
            }
            ui.queue(.ask_delete, ui.draft.id);
        }
        return;
    }
}

test "Java picker preserves legacy bindings and resolves registered choices by path" {
    const a = std.testing.allocator;
    var draft = try Draft.fromInstance(a, .{ .id = "stable", .name = "Play", .minecraft_version = "1.21", .java_path = "/legacy/java" });
    defer draft.deinit(a);
    var entries = [_]java_module.Runtime{
        .{ .path = "/registered/java-a", .major = 21, .architecture = @import("../../core/java_runtime.zig").host(), .vendor = "Vendor" },
        .{ .path = "/registered/java-b", .major = 21, .architecture = @import("../../core/java_runtime.zig").host(), .vendor = "Vendor" },
    };
    try std.testing.expect(javaChoice(text(&draft.java_path), &entries) == null);
    try std.testing.expect(!draft.dirty());
    try std.testing.expectEqualStrings("/legacy/java", (try draft.value(.options, &.{})).java_path.?);
    try chooseJava(&draft, &entries, 2);
    try std.testing.expect(draft.dirty());
    std.mem.swap(java_module.Runtime, &entries[0], &entries[1]);
    try std.testing.expectEqual(@as(?usize, 1), javaChoice(text(&draft.java_path), &entries));
    try std.testing.expect(javaChoice(text(&draft.java_path), &.{}) == null);
    try std.testing.expectEqualStrings("/registered/java-b", text(&draft.java_path));
    try std.testing.expectEqualStrings("/legacy/java", text(&draft.original_java_path));
    try chooseJava(&draft, &entries, 0);
    try std.testing.expectEqual(@as(?usize, 0), javaChoice(text(&draft.java_path), &entries));
    try std.testing.expect((try draft.value(.options, &.{})).java_path == null);
}

test "Java selection copies registry bytes and rejected choices preserve the draft" {
    var draft: Draft = .{};
    var path = "/registered/java".*;
    const entries = [_]java_module.Runtime{.{ .path = &path, .major = 21, .architecture = @import("../../core/java_runtime.zig").host(), .vendor = "Vendor" }};
    try chooseJava(&draft, &entries, 1);
    @memset(&path, 'x');
    try std.testing.expectEqualStrings("/registered/java", text(&draft.java_path));
    try std.testing.expectError(error.JavaNotRegistered, chooseJava(&draft, &entries, 2));
    const invalid = [_]java_module.Runtime{.{ .path = "bad\npath", .major = 21, .architecture = @import("../../core/java_runtime.zig").host(), .vendor = "Vendor" }};
    try std.testing.expectError(error.InvalidJavaPath, chooseJava(&draft, &invalid, 1));
    const oversized: [4097]u8 = @splat('x');
    const too_long = [_]java_module.Runtime{.{ .path = &oversized, .major = 21, .architecture = @import("../../core/java_runtime.zig").host(), .vendor = "Vendor" }};
    try std.testing.expectError(error.TextTooLong, chooseJava(&draft, &too_long, 1));
    try std.testing.expectEqualStrings("/registered/java", text(&draft.java_path));
}
