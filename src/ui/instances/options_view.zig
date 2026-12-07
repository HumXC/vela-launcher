const std = @import("std");
const dvui = @import("dvui");
const config = @import("../../core/config.zig");
const theme = @import("../theme.zig");
const components = @import("../components.zig");
const manager_module = @import("../../application/instances_manager.zig");
const java_module = @import("../../application/java_manager.zig");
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
const wizardButtonState = wizard.wizardButtonState;

fn fmt(comptime format: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(dvui.currentWindow().arena(), format, args) catch "";
}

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
    const label = if (choice) |index| if (index == 0) "自动选择" else fmt("Java {d} · {s}", .{ registered_java[index - 1].major, registered_java[index - 1].vendor }) else "保留现有 Java 绑定";
    // A disabled picker keeps the dropdown line leading, not TextEntry glyph padding.
    const control_options = theme.controlOptions(@max(theme.bodyFont().lineHeight(), theme.bodyFont().textSize(label).h));
    if (enabled) {
        var picker: dvui.DropdownWidget = undefined;
        picker.init(src, .{ .selected_index = choice, .label = if (choice != null) label else null, .placeholder = "保留现有 Java 绑定" }, control_options.override(.{ .tag = "instance-settings-java", .label = .{ .text = "Java" }, .expand = .horizontal, .min_size_content = .{ .h = theme.sizing.control_height }, .max_size_content = .width(0), .id_extra = 1, .margin = R.all(0) }));
        defer picker.deinit();
        dvui.tag("instance-settings-java-control", .{ .id = picker.menuItem.data().id, .rect = picker.menuItem.data().borderRectScale().r, .visible = picker.menuItem.data().visible() });
        if (dvui.focusedWidgetId() == picker.menuItem.data().id) {
            ui.focus.widget = @backingInt(picker.menuItem.data().id);
            ui.focus.subwindow = @backingInt(dvui.focusedSubwindowId());
        }
        if (picker.dropped()) {
            if (picker.addChoiceLabel("自动选择")) chooseJava(&ui.draft, registered_java, 0) catch |err| {
                ui.failure = err;
            };
            for (registered_java, 0..) |runtime, index| {
                if (picker.addChoiceLabel(fmt("Java {d} · {s}", .{ runtime.major, runtime.vendor }))) chooseJava(&ui.draft, registered_java, index + 1) catch |err| {
                    ui.failure = err;
                };
            }
        }
    } else {
        // DropdownWidget.init processes events itself; a disabled control must not call it.
        var control: dvui.ButtonWidget = undefined;
        control.init(src, .{ .grayed = true, .draw_focus = false }, control_options.override(.{ .tag = "instance-settings-java", .label = .{ .text = "Java" }, .expand = .horizontal, .max_size_content = .width(0), .id_extra = 1, .role = .combo_box, .tab_index = 0, .margin = R.all(0) }));
        dvui.tag("instance-settings-java-control", .{ .id = control.data().id, .rect = control.data().borderRectScale().r, .visible = control.data().visible() });
        defer control.deinit();
        wizardButtonState(&control, false, false);
        dvui.labelNoFmt(@src(), label, .{}, control.style().override(.{ .font = theme.bodyFont(), .color_text = .{ .color = theme.colors.muted }, .padding = R.all(0), .margin = .{ .w = theme.spacing.row_gap }, .gravity_y = 0.5, .expand = .horizontal, .background = false }));
        dvui.icon(@src(), "dropdown_triangle", dvui.entypo.chevron_small_down, .{}, control.style().override(.{ .gravity_x = 1, .gravity_y = 0.5, .padding = R.all(0), .margin = R.all(0), .role = .none, .background = false }));
    }
    if (choice == null) components.text(@src(), if (std.mem.eql(u8, text(&ui.draft.java_path), text(&ui.draft.original_java_path))) "已保存的 Java 不在已登记列表中（可能已隐藏或移除）。保留现有绑定，或选择已登记的运行时。" else "所选 Java 已不在已登记列表中（可能已隐藏或移除）。保留当前选择，或重新选择运行时。", theme.colors.muted);
    if (registered_java.len == 0) components.text(@src(), "暂无已登记的 Java，请先在 Java 管理中添加。", theme.colors.muted);
}

fn installedEntry(ui: *Ui, src: std.builtin.SourceLocation, name: []const u8, tag: []const u8, buffer: []u8, numeric: bool, enabled: bool) void {
    settingsFieldLabel(src, name, fmt("{s}-label", .{tag}));
    var input: dvui.TextEntryWidget = undefined;
    input.init(src, .{ .text = .{ .buffer = buffer } }, components.entryOptions(name, .{ .tag = tag, .gap_after = 0 }).override(.{ .id_extra = 1, .tab_index = if (enabled) null else 0, .color_text = if (enabled) null else .{ .color = theme.colors.muted } }));
    defer input.deinit();
    if (!enabled) if (input.data().accesskit_node()) |node| dvui.AccessKit.nodeSetDisabled(node);
    if (enabled) input.processEvents();
    if (numeric and enabled) input.filterIn("0123456789");
    input.draw();
    if (enabled and dvui.focusedWidgetId() == input.data().id) {
        ui.focus.widget = @backingInt(input.data().id);
        ui.focus.subwindow = @backingInt(dvui.focusedSubwindowId());
    }
}

fn installedDebug(ui: *Ui, src: std.builtin.SourceLocation, enabled: bool) void {
    var control: dvui.ButtonWidget = undefined;
    control.init(src, .{ .grayed = !enabled, .draw_focus = enabled }, .{ .tag = "instance-settings-debug", .label = .{ .text = "调试启动" }, .role = .ak_switch, .expand = .horizontal, .gravity_y = 0.5, .max_size_content = .width(0), .min_size_content = .{ .h = metrics.control_height }, .padding = R.all(0), .border = R.all(0), .margin = R.all(0), .background = false, .tab_index = if (enabled) null else 0 });
    defer control.deinit();
    wizardButtonState(&control, enabled, false);
    if (enabled and control.clicked()) ui.draft.debug_launch = !ui.draft.debug_launch;
    if (control.data().accesskit_node()) |node| dvui.AccessKit.nodeSetToggled(node, if (ui.draft.debug_launch) .ak_true else .ak_false);
    dvui.labelNoFmt(@src(), "调试启动", .{}, .{ .tag = "instance-settings-debug-label", .font = theme.bodyFont(), .expand = .horizontal, .gravity_y = 0.5, .max_size_content = .width(0), .padding = R.all(0), .margin = .{ .w = theme.sizing.switch_width + theme.spacing.row_gap }, .color_text = if (enabled) null else .{ .color = theme.colors.muted }, .role = .none, .tab_index = 0 });
    const track = dvui.box(@src(), .{}, .{ .tag = "instance-settings-debug-switch", .rect = .{ .x = @max(0, control.data().contentRect().w - theme.sizing.switch_width), .y = (metrics.control_height - theme.sizing.switch_height) / 2, .w = theme.sizing.switch_width, .h = theme.sizing.switch_height }, .padding = R.all(0), .margin = R.all(0), .corners = .all(theme.sizing.switch_height / 2), .border = R.all(0), .background = true, .color_fill = .{ .color = if (ui.draft.debug_launch) theme.colors.accent else theme.colors.muted }, .role = .none, .tab_index = 0 });
    const knob = dvui.box(@src(), .{}, .{ .tag = "instance-settings-debug-knob", .rect = .{ .x = if (ui.draft.debug_launch) theme.sizing.switch_width - theme.sizing.switch_inset - theme.sizing.switch_knob else theme.sizing.switch_inset, .y = theme.sizing.switch_inset, .w = theme.sizing.switch_knob, .h = theme.sizing.switch_knob }, .padding = R.all(0), .margin = R.all(0), .background = true, .border = R.all(0), .corners = .all(theme.sizing.switch_knob / 2), .color_fill = .{ .color = theme.colors.foreground }, .role = .none, .tab_index = 0 });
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
    const labels: components.FormOptions = .{};
    const width = theme.footerButtonWidth(footer.data().contentRect().w);
    if (wizardFooterButton(@src(), labels.cancel_label, "instance-settings-cancel", enabled, false, width)) ui.queue(.close, null);
    const retry = ui.task.operation == .renaming and ui.task_can_retry;
    const save_label = if (retry) "重试保存" else if (ui.submitted) "正在保存" else labels.save_label;
    if (wizardFooterButton(@src(), save_label, "instance-settings-save", if (retry) ui.pending == null else enabled, true, width)) ui.queue(if (retry) .retry_publication else .submit, null);
}

pub fn drawFormFailure(ui: *const Ui, tag: []const u8) void {
    if (taskFailureOwned(ui)) return;
    const err = ui.failure orelse return;
    if (err == error.Canceled) return;
    const layout = dvui.textLayout(@src(), .{}, .{ .tag = tag, .role = .label, .tab_index = 0, .font = theme.bodyFont(), .expand = .horizontal, .max_size_content = .width(0), .color_text = .{ .color = theme.colors.danger }, .padding = R.all(0), .margin = .{ .h = theme.spacing.detail_gap }, .background = false });
    layout.addText(failureMessage(err), .{});
    layout.deinit();
}

pub fn drawEditor(ui: *Ui, doc: *const config.Document, manager: *manager_module.Manager, registered_java: []const java_module.Runtime, enabled: bool) void {
    _ = doc;
    const locked = !enabled or ui.submitted or ui.navigation.isActive() or ui.pending != null or manager.isBusy() or manager.snapshot().phase == .awaiting_publication;
    if (settingsMode(ui.mode)) {
        const editable = !locked and ui.mode != .delete_confirm;
        {
            const panel = components.formPanel(@src(), .{ .tag = "instance-identity", .options = .{ .margin = R.all(0) } });
            defer panel.deinit();
            installedEntry(ui, @src(), "名称", "instance-settings-name", &ui.draft.name, false, editable);
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.field_gap) });
            javaPicker(ui, @src(), registered_java, editable);
        }
        {
            const actions = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = .{ .y = theme.spacing.group_gap, .h = theme.spacing.group_gap }, .background = false });
            defer actions.deinit();
            if (ui.draft.id != null and components.button(@src(), "资源管理", .{ .standalone = true, .tag = "instance-manage-mods", .enabled = editable, .expand = true, .placement = .footer })) ui.manage_requested = true;
        }
        {
            const available = dvui.parentGet().data().contentRect().w;
            const side_by_side = available >= theme.style.layout.resources_breakpoint;
            const memory_width = (available - theme.spacing.card_gap) * theme.style.layout.memory_share;
            const field_height = @max(theme.bodyFont().lineHeight(), theme.bodyFont().textSize("最小内存（MiB）").h) + settingsLabelGap() + metrics.control_height;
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
                    installedEntry(ui, @src(), "最小内存（MiB）", "instance-settings-min-memory", &ui.draft.min_memory, true, editable);
                }
                {
                    const field = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = .{ .x = if (side_by_side) theme.spacing.field_gap / 2 else 0 }, .background = false });
                    defer field.deinit();
                    installedEntry(ui, @src(), "最大内存（MiB）", "instance-settings-max-memory", &ui.draft.memory, true, editable);
                }
            }
            {
                const panel = components.bentoPanel(@src(), .{ .tag = "instance-debug", .min_size_content = .height(if (side_by_side) field_height else metrics.control_height), .margin = R.all(0) });
                defer panel.deinit();
                installedDebug(ui, @src(), editable);
            }
        }
        if (components.button(@src(), "删除", .{ .standalone = true, .tag = "instance-settings-delete", .expand = true, .placement = .footer, .enabled = editable, .destructive = true })) {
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
