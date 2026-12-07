const std = @import("std");
const dvui = @import("dvui");
const config = @import("../../core/config.zig");
const theme = @import("../theme.zig");
const components = @import("../components.zig");
const manager_module = @import("../../application/instances_manager.zig");
const inst_state = @import("state.zig");
const R = dvui.Rect;
const metrics = inst_state.metrics;
const Ui = inst_state.Ui;
const wizard = @import("wizard_view.zig");
const Action = inst_state.Action;
const selectedInstance = inst_state.selectedInstance;
const wizardButtonEvents = wizard.wizardButtonEvents;

fn sidebarEnabled(ui: *const Ui, busy: bool, enabled: bool) bool {
    return enabled and !busy and ui.mode != .delete_confirm and !ui.submitted and ui.pending == null and !ui.navigation.isActive();
}

fn queueSidebarAction(ui: *Ui, action: Action, id: ?[]const u8, busy: bool, enabled: bool) void {
    if (sidebarEnabled(ui, busy, enabled)) ui.queue(action, id);
}

fn instanceSidebarRow(src: std.builtin.SourceLocation, key: []const u8, name: []const u8, options: components.ItemOptions, bottom_gap: f32, hide_idle_border: bool) bool {
    _ = hide_idle_border;
    const font = theme.bodyFont();
    const geometry = theme.controlGeometry(@max(font.lineHeight(), font.textSize(name).h), metrics.control_height, 0, theme.spacing.control_padding_x, theme.sizing.control_border);
    const content_height = geometry.content.h;
    var control: dvui.ButtonWidget = undefined;
    control.init(src, .{ .grayed = !options.enabled, .draw_focus = options.enabled }, .{
        .id_extra = @as(usize, @truncate(std.hash.Wyhash.hash(0, key))),
        .tag = key,
        .label = .{ .text = name },
        .font = font,
        .expand = .horizontal,
        .max_size_content = .width(0),
        .min_size_content = .{ .h = content_height },
        .padding = geometry.padding,
        .margin = .{ .h = bottom_gap },
        .border = R.all(theme.sizing.control_border),
        .corners = .all(theme.controlRadius()),
        .color_border = .{ .color = if (options.selected) theme.colors.accent else theme.colors.outline },
        .color_fill = .{ .color = if (options.selected) theme.colors.selected_surface else theme.colors.sidebar },
        .color_fill_hover = .{ .color = if (options.enabled or options.selected) theme.colors.selected_surface else theme.colors.sidebar },
        .color_fill_press = .{ .color = if (options.enabled) theme.colors.pressed_surface else if (options.selected) theme.colors.selected_surface else theme.colors.sidebar },
        .color_text = if (options.selected) .{ .color = theme.colors.selected_text } else null,
        .tab_index = if (options.enabled) null else 0,
    });
    defer control.deinit();
    wizardButtonEvents(&control, options.enabled);
    theme.surface.buttonBackground(&control);
    if (control.data().accesskit_node()) |node| dvui.AccessKit.nodeSetSelected(node, options.selected);
    {
        const row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(0), .min_size_content = .{ .h = content_height }, .padding = R.all(0), .margin = R.all(0), .background = false });
        defer row.deinit();
        if (options.icon) |asset| dvui.icon(@src(), name, asset, .{}, control.style().override(.{ .min_size_content = dvui.Size.all(theme.sizing.sidebar_icon), .max_size_content = .size(dvui.Size.all(theme.sizing.sidebar_icon)), .gravity_y = 0.5, .padding = R.all(0), .margin = .{ .w = theme.spacing.control_padding_x }, .role = .none }));
        const title = dvui.textLayout(@src(), .{ .break_lines = false }, theme.foregroundOptions(control.style()).override(.{ .font = font, .expand = .horizontal, .max_size_content = .width(0), .gravity_y = 0.5, .padding = R.all(0), .margin = R.all(0), .background = false }));
        title.addText(name, .{});
        title.deinit();
    }
    components.tooltip(src, control.data().id, control.data().borderRectScale().r, name);
    return options.enabled and control.clicked();
}

pub fn sidebarPanel(src: std.builtin.SourceLocation) *dvui.BoxWidget {
    return theme.panel(src, .{}, .{ .tag = "instance-sidebar", .expand = .both, .padding = R.all(metrics.sidebar_padding), .margin = .{ .x = theme.spacing.page_margin, .y = theme.spacing.page_margin, .h = theme.spacing.page_margin }, .corners = .all(theme.sidebarRadius()), .background = true, .color_fill = .{ .color = theme.panelColor(theme.colors.sidebar) } });
}

pub fn sidebarHeading(src: std.builtin.SourceLocation) void {
    dvui.labelNoFmt(src, "实例管理", .{}, .{ .tag = "instance-sidebar-title", .font = theme.titleFont(), .padding = R.all(0), .margin = .{ .h = theme.spacing.sidebar_header_gap } });
}

/// Reserve the parent-page return before the expanding instance list.
pub fn sidebarFooter(src: std.builtin.SourceLocation, parent_label: []const u8) bool {
    const row = dvui.box(src, .{ .dir = .horizontal }, .{ .tag = "instance-sidebar-footer", .expand = .horizontal, .gravity_y = 1, .min_size_content = .{ .h = metrics.control_height }, .padding = R.all(0), .margin = .{ .y = theme.spacing.sidebar_footer_gap }, .background = false });
    defer row.deinit();
    return components.sidebarNavigationButton(@src(), "back", parent_label, true);
}

pub fn drawSidebar(ui: *Ui, store: *config.Store, manager: *manager_module.Manager, enabled: bool) void {
    const doc = store.snapshot();
    const busy = manager.isBusy() or manager.snapshot().phase == .awaiting_publication;
    const allowed = sidebarEnabled(ui, busy, enabled);
    if (components.sidebarAction(@src(), "new-instance", "新建实例", .{ .icon = dvui.entypo.plus, .selected = ui.mode == .create, .enabled = allowed })) queueSidebarAction(ui, .create, null, busy, enabled);
    if (components.sidebarAction(@src(), "get-modpacks", "获取整合包", .{ .selected = ui.mode == .packs, .enabled = allowed })) queueSidebarAction(ui, .packs, null, busy, enabled);
    _ = dvui.separator(@src(), .{ .tag = "instance-sidebar-separator", .expand = .horizontal, .margin = .{ .y = theme.spacing.sidebar_separator_before, .h = theme.spacing.sidebar_separator_after } });
    const scroll = dvui.scrollArea(@src(), .{ .horizontal = .none }, .{ .tag = "instance-sidebar-list", .expand = .both, .background = false, .padding = R.all(0), .margin = R.all(0), .border = R.all(0) });
    defer scroll.deinit();
    if (doc.instances.len == 0) components.text(@src(), "暂无实例", theme.colors.muted);
    for (doc.instances) |instance| {
        const selected = if (doc.selected_instance) |id| std.mem.eql(u8, id, instance.id) else false;
        if (instanceSidebarRow(@src(), instance.id, instance.name, .{ .selected = selected and ui.mode != .create and ui.mode != .packs, .enabled = allowed }, theme.spacing.sidebar_action_gap, true)) queueSidebarAction(ui, .select, instance.id, busy, enabled);
    }
}

test "instance sidebar owns queued stable selection and right detail follows ID after reorder" {
    const a = std.testing.allocator;
    var ui = Ui.init(a);
    defer ui.deinit();
    var id = "stable-b".*;
    queueSidebarAction(&ui, .select, &id, false, true);
    @memset(&id, 'x');
    try std.testing.expectEqual(Action.select, ui.pending.?.action);
    try std.testing.expectEqualStrings("stable-b", ui.pending.?.text.?);
    var rows = [_]config.Instance{
        .{ .id = "stable-a", .name = "First", .minecraft_version = "1.20" },
        .{ .id = "stable-b", .name = "Second", .minecraft_version = "1.21", .loader = .fabric, .loader_version = "0.16" },
    };
    var doc: config.Document = .{ .instances = &rows, .selected_instance = ui.pending.?.text.? };
    try std.testing.expectEqualStrings("Second", selectedInstance(&doc).?.name);
    std.mem.swap(config.Instance, &rows[0], &rows[1]);
    try std.testing.expectEqualStrings("stable-b", selectedInstance(&doc).?.id);
    try std.testing.expectEqualStrings("1.21", selectedInstance(&doc).?.minecraft_version);
    try std.testing.expectEqual(config.Loader.fabric, selectedInstance(&doc).?.loader);
    doc.selected_instance = "missing";
    try std.testing.expect(selectedInstance(&doc) == null);
    doc.selected_instance = null;
    try std.testing.expect(selectedInstance(&doc) == null);
}
