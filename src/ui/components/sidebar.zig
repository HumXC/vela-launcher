//! Sidebar navigation items, panels, headers, and footers.
const std = @import("std");
const dvui = @import("dvui");
const theme = @import("../theme.zig");
const style = @import("../style.zig");
const controls = @import("controls.zig");
const R = dvui.Rect;

const buttonState = controls.buttonState;
const title = controls.title;
const tooltip = controls.tooltip;

pub const ItemOptions = struct {
    icon: ?[]const u8 = null,
    selected: bool = false,
    enabled: bool = true,
    indent: f32 = 0,
    subtitle: ?[]const u8 = null,
    gap_after: f32 = theme.spacing.sidebar_action_gap,
};

/// Bordered sidebar rows keep navigation distinct from the surrounding shell.
pub fn sidebarItem(src: std.builtin.SourceLocation, key: []const u8, name: []const u8, options: ItemOptions) bool {
    const font = theme.bodyFont();
    const name_height = @max(font.lineHeight(), font.textSize(name).h);
    const subtitle_font = theme.captionFont();
    const subtitle_height = if (options.subtitle) |subtitle| @max(subtitle_font.lineHeight(), subtitle_font.textSize(subtitle).h) else 0;
    const height = name_height + if (options.subtitle != null) subtitle_height + theme.spacing.detail_gap else @as(f32, 0);
    const geometry = theme.controlGeometry(height, @max(theme.sizing.control_height, height + 2 * theme.sizing.control_border), 0, theme.sizing.control_padding_x, theme.sizing.control_border);
    var control: dvui.ButtonWidget = undefined;
    control.init(src, .{ .draw_focus = options.enabled }, .{
        .id_extra = @as(usize, @truncate(std.hash.Wyhash.hash(0, key))),
        .label = .{ .text = name },
        .expand = .horizontal,
        .max_size_content = .width(0),
        .font = font,
        .min_size_content = geometry.content,
        .padding = geometry.padding,
        .margin = .{ .x = options.indent, .h = options.gap_after },
        .corners = .all(theme.controlRadius()),
        .border = R.all(theme.sizing.control_border),
        .color_border = .{ .color = if (options.selected) theme.colors.accent else theme.colors.outline },
        .color_fill = .{ .color = if (options.selected) theme.colors.selected_surface else theme.colors.sidebar },
        .color_fill_hover = .{ .color = theme.colors.selected_surface },
        .color_fill_press = .{ .color = theme.panelColor(theme.colors.outline) },
        .color_text = if (!options.enabled) .{ .color = theme.colors.muted } else if (options.selected) .{ .color = theme.colors.selected_text } else null,
        .tab_index = if (options.enabled) null else 0,
    });
    defer control.deinit();
    buttonState(&control, options.enabled, false);
    const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .min_size_content = .{ .h = geometry.content.h },
        .gravity_y = 0.5,
        .padding = R.all(0),
        .margin = R.all(0),
    });
    {
        defer row.deinit();
        if (options.icon) |asset| dvui.icon(@src(), name, asset, .{}, control.style().override(.{
            .min_size_content = dvui.Size.all(theme.sizing.sidebar_icon),
            .max_size_content = .size(dvui.Size.all(theme.sizing.sidebar_icon)),
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = .{ .w = theme.spacing.row_gap },
            .role = .none,
        }));
        const lines = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .gravity_y = 0.5, .padding = R.all(0), .margin = R.all(0) });
        defer lines.deinit();
        dvui.labelNoFmt(@src(), name, .{}, control.style().override(.{
            .expand = .horizontal,
            .gravity_y = if (options.subtitle == null) 0.5 else 0,
            .max_size_content = .width(0),
            .background = false,
            .padding = R.all(0),
            .margin = R.all(0),
            .role = .none,
            .tab_index = 0,
        }));
        if (options.subtitle) |subtitle| {
            _ = dvui.spacer(@src(), .{ .min_size_content = .{ .h = theme.spacing.detail_gap } });
            const detail = dvui.textLayout(@src(), .{ .break_lines = false }, theme.foregroundOptions(control.style()).override(.{
                .expand = .horizontal,
                .min_size_content = .{ .h = subtitle_height },
                .max_size_content = .width(0),
                .font = subtitle_font,
                .color_text = .{ .color = theme.colors.muted },
                .background = false,
                .padding = R.all(0),
                .margin = R.all(0),
            }));
            detail.addText(subtitle, .{});
            detail.deinit();
        }
    }
    const tooltip_text = if (options.subtitle) |subtitle| std.fmt.allocPrint(dvui.currentWindow().arena(), "{s}\n{s}", .{ name, subtitle }) catch name else name;
    tooltip(src, control.data().id, control.data().borderRectScale().r, tooltip_text);
    return options.enabled and control.clicked();
}

/// A single-line sidebar action with the same geometry on every management page.
pub fn sidebarAction(src: std.builtin.SourceLocation, key: []const u8, name: []const u8, options: ItemOptions) bool {
    const font = theme.bodyFont();
    const geometry = theme.controlGeometry(@max(font.lineHeight(), font.textSize(name).h), theme.sizing.control_height, 0, theme.spacing.control_padding_x, theme.sizing.control_border);
    var control: dvui.ButtonWidget = undefined;
    control.init(src, .{ .grayed = !options.enabled, .draw_focus = options.enabled }, .{
        .id_extra = @as(usize, @truncate(std.hash.Wyhash.hash(0, key))),
        .tag = key,
        .label = .{ .text = name },
        .font = font,
        .expand = .horizontal,
        .max_size_content = .width(0),
        .min_size_content = .{ .h = geometry.content.h },
        .padding = geometry.padding,
        .margin = .{ .h = options.gap_after },
        .border = R.all(theme.sizing.control_border),
        .corners = .all(theme.controlRadius()),
        .color_border = .{ .color = if (options.selected) theme.colors.accent else theme.colors.control_outline },
        .color_fill = .{ .color = if (options.selected) theme.colors.selected_surface else theme.colors.sidebar },
        .color_fill_hover = .{ .color = if (options.enabled) theme.colors.selected_surface else theme.colors.sidebar },
        .color_fill_press = .{ .color = if (options.enabled) theme.panelColor(theme.colors.outline) else theme.colors.sidebar },
        .color_text = if (options.selected) .{ .color = theme.colors.selected_text } else null,
        .tab_index = if (options.enabled) null else 0,
    });
    defer control.deinit();
    if (control.data().accesskit_node()) |node| {
        dvui.AccessKit.nodeSetSelected(node, options.selected);
        if (!options.enabled) {
            dvui.AccessKit.nodeSetDisabled(node);
            dvui.AccessKit.nodeRemoveAction(node, .click);
            dvui.AccessKit.nodeRemoveAction(node, .focus);
        }
    }
    if (options.enabled) control.processEvents() else control.processHover();
    theme.surface.buttonBackground(&control);
    {
        const row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(0), .min_size_content = .{ .h = geometry.content.h }, .padding = R.all(0), .margin = R.all(0), .background = false });
        defer row.deinit();
        if (options.icon) |asset| dvui.icon(@src(), name, asset, .{}, control.style().override(.{ .min_size_content = dvui.Size.all(theme.sizing.sidebar_icon), .max_size_content = .size(dvui.Size.all(theme.sizing.sidebar_icon)), .gravity_y = 0.5, .padding = R.all(0), .margin = .{ .w = theme.spacing.control_padding_x }, .role = .none }));
        dvui.labelNoFmt(@src(), name, .{}, control.style().override(.{ .font = font, .expand = .horizontal, .max_size_content = .width(0), .gravity_y = 0.5, .padding = R.all(0), .margin = R.all(0), .background = false, .role = .none, .tab_index = 0 }));
    }
    tooltip(src, control.data().id, control.data().borderRectScale().r, name);
    return options.enabled and control.clicked();
}


pub fn sidebarTitle(src: std.builtin.SourceLocation, name: []const u8, compact: bool) void {
    _ = compact;
    title(src, name);
}

pub fn sidebarPanel(src: std.builtin.SourceLocation) *dvui.BoxWidget {
    return theme.panel(src, .{}, .{ .expand = .both, .padding = R.all(theme.spacing.sidebar_padding), .margin = .{ .x = theme.spacing.page_margin, .y = theme.spacing.page_margin, .h = theme.spacing.page_margin }, .corners = .all(theme.sidebarRadius()), .background = true, .color_fill = .{ .color = theme.panelColor(theme.colors.surface) }, .border = R.all(1), .color_border = .{ .color = theme.colors.outline } });
}

/// Reserve the navigation footer before the expanding sidebar list.
pub fn sidebarNavigationButton(src: std.builtin.SourceLocation, key: []const u8, name: []const u8, enabled: bool) bool {
    const font = theme.fontSized(theme.typography.body);
    const geometry = theme.controlGeometry(@max(font.lineHeight(), font.textSize(name).h), theme.sizing.control_height, 0, theme.sizing.control_padding_x, theme.sizing.control_border);
    const transparent = theme.style.colors.transparent;
    var control: dvui.ButtonWidget = undefined;
    control.init(src, .{ .grayed = !enabled, .draw_focus = enabled }, .{
        .tag = key,
        .label = .{ .text = name },
        .font = font,
        .expand = .horizontal,
        .max_size_content = .width(0),
        .min_size_content = geometry.content,
        .padding = geometry.padding,
        .margin = R.all(0),
        .border = R.all(theme.sizing.control_border),
        .corners = .all(theme.controlRadius()),
        .background = true,
        .color_border = .{ .color = theme.colors.outline },
        .color_fill = .{ .color = theme.colors.sidebar },
        .color_fill_hover = .{ .color = theme.colors.selected_surface },
        .color_fill_press = .{ .color = style.colors.pressed_surface },
        .tab_index = if (enabled) null else 0,
    });
    defer control.deinit();
    buttonState(&control, enabled, false);
    dvui.labelNoFmt(@src(), name, .{ .ellipsize = true, .align_y = 0.5 }, control.style().override(.{ .font = font, .expand = .horizontal, .max_size_content = .width(0), .gravity_y = 0.5, .padding = R.all(0), .margin = R.all(0), .background = false, .color_fill = .{ .color = transparent }, .color_text = if (!enabled) .{ .color = theme.colors.muted } else null }));
    return enabled and control.clicked();
}

pub fn sidebarFooter(src: std.builtin.SourceLocation, name: []const u8, enabled: bool) bool {
    const row = dvui.box(src, .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 1, .min_size_content = .{ .h = theme.sizing.control_height }, .padding = R.all(0), .margin = .{ .y = theme.spacing.sidebar_footer_gap }, .background = false });
    defer row.deinit();
    return sidebarNavigationButton(@src(), "home", name, enabled);
}


pub const NavigationAction = enum { none, back, home };

/// Reserve the shared parent-page return before the expanding sidebar list.
pub fn navigationFooter(src: std.builtin.SourceLocation, parent_label: []const u8, with_back: bool) NavigationAction {
    const clicked = sidebarFooter(src, parent_label, true);
    return if (clicked) (if (with_back) .back else .home) else .none;
}
