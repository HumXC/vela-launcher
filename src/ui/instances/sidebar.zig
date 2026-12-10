const std = @import("std");
const dvui = @import("dvui");
const config = @import("../../core/config.zig");
const theme = @import("../theme.zig");
const components = @import("../components.zig");
const i18n = @import("../i18n.zig");
const manager_module = @import("../../application/instances_manager.zig");
const inst_state = @import("state.zig");
const R = dvui.Rect;
const metrics = inst_state.metrics;
const Ui = inst_state.Ui;
const Action = inst_state.Action;
const selectedInstance = inst_state.selectedInstance;

fn sidebarEnabled(ui: *const Ui, busy: bool, enabled: bool) bool {
    return enabled and !busy and ui.mode != .delete_confirm and !ui.submitted and ui.pending == null and !ui.navigation.isActive();
}

fn queueSidebarAction(ui: *Ui, action: Action, id: ?[]const u8, busy: bool, enabled: bool) void {
    if (sidebarEnabled(ui, busy, enabled)) ui.queue(action, id);
}

pub fn sidebarPanel(src: std.builtin.SourceLocation) *dvui.BoxWidget {
    return theme.panel(src, .{}, .{ .tag = "instance-sidebar", .expand = .both, .padding = R.all(metrics.sidebar_padding), .margin = .{ .x = theme.spacing.page_margin, .y = theme.spacing.page_margin, .h = theme.spacing.page_margin }, .corners = .all(theme.sidebarRadius()), .background = true, .color_fill = .{ .color = theme.panelColor(theme.colors.surface) }, .border = R.all(1), .color_border = .{ .color = theme.colors.outline } });
}

pub fn sidebarHeading(src: std.builtin.SourceLocation) void {
    dvui.labelNoFmt(src, i18n.t().instances.sidebar_title, .{}, .{ .tag = "instance-sidebar-title", .font = theme.titleFont(), .padding = R.all(0), .margin = .{ .h = theme.spacing.sidebar_header_gap } });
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
    if (components.sidebarAction(@src(), "new-instance", i18n.t().instances.new_instance, .{ .icon = dvui.entypo.plus, .selected = ui.mode == .create, .enabled = allowed })) queueSidebarAction(ui, .create, null, busy, enabled);
    if (components.sidebarAction(@src(), "get-modpacks", i18n.t().instances.get_modpacks, .{ .selected = ui.mode == .packs, .enabled = allowed })) queueSidebarAction(ui, .packs, null, busy, enabled);
    _ = dvui.separator(@src(), .{ .tag = "instance-sidebar-separator", .expand = .horizontal, .margin = .{ .y = theme.spacing.sidebar_separator_before, .h = theme.spacing.sidebar_separator_after } });
    const scroll = components.scrollArea(@src(), .{ .horizontal = .none }, .{ .tag = "instance-sidebar-list", .expand = .both, .background = false, .padding = R.all(0), .margin = R.all(0), .border = R.all(0) });
    defer scroll.deinit();
    if (doc.instances.len == 0) components.text(@src(), i18n.t().instances.empty_sidebar, theme.colors.muted);
    for (doc.instances) |instance| {
        const selected = if (doc.selected_instance) |id| std.mem.eql(u8, id, instance.id) else false;
        if (components.sidebarInstanceItem(@src(), instance, .{ .selected = selected and ui.mode != .create and ui.mode != .packs, .enabled = allowed, .tag = instance.id })) queueSidebarAction(ui, .select, instance.id, busy, enabled);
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
