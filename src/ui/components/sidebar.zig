//! Sidebar navigation items, panels, headers, and footers.
const std = @import("std");
const dvui = @import("dvui");
const theme = @import("../theme.zig");
const style = @import("../style.zig");
const controls = @import("controls.zig");
const R = dvui.Rect;

const buttonState = controls.buttonState;
const fixedIcon = controls.fixedIcon;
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

const SidebarRowStyle = struct {
    tag_key: bool = false,
    hash_id: bool = true,
    padding_x: f32 = theme.sizing.control_padding_x,
    icon_gap: f32 = theme.spacing.row_gap,
    idle_border: ?dvui.Color = null,
    press_fill: ?dvui.Color = null,
    ellipsize: bool = false,
    show_tooltip: bool = true,
};

fn sidebarRow(src: std.builtin.SourceLocation, key: []const u8, name: []const u8, options: ItemOptions, row_style: SidebarRowStyle) bool {
    const font = theme.bodyFont();
    const name_height = @max(font.lineHeight(), font.textSize(name).h);
    const subtitle_font = theme.captionFont();
    const subtitle_height = if (options.subtitle) |subtitle| @max(subtitle_font.lineHeight(), subtitle_font.textSize(subtitle).h) else 0;
    const height = name_height + if (options.subtitle != null) subtitle_height + theme.spacing.detail_gap else @as(f32, 0);
    const geometry = theme.controlGeometry(height, @max(theme.sizing.control_height, height + 2 * theme.sizing.control_border), 0, row_style.padding_x, theme.sizing.control_border);
    var control: dvui.ButtonWidget = undefined;
    control.init(src, .{ .grayed = !options.enabled, .draw_focus = options.enabled }, .{
        .id_extra = if (row_style.hash_id) @as(usize, @truncate(std.hash.Wyhash.hash(0, key))) else 0,
        .tag = if (row_style.tag_key) key else null,
        .label = .{ .text = name },
        .font = font,
        .expand = .horizontal,
        .max_size_content = .width(0),
        .min_size_content = geometry.content,
        .padding = geometry.padding,
        .margin = .{ .x = options.indent, .h = options.gap_after },
        .corners = .all(theme.controlRadius()),
        .border = R.all(theme.sizing.control_border),
        .background = true,
        .color_border = .{ .color = if (options.selected) theme.colors.accent else (row_style.idle_border orelse theme.colors.outline) },
        .color_fill = .{ .color = if (options.selected) theme.colors.selected_surface else theme.colors.sidebar },
        .color_fill_hover = .{ .color = if (options.enabled or options.selected) theme.colors.selected_surface else theme.colors.sidebar },
        .color_fill_press = .{ .color = if (options.enabled) (row_style.press_fill orelse theme.panelColor(theme.colors.outline)) else theme.colors.sidebar },
        .color_text = if (!options.enabled) .{ .color = theme.colors.muted } else if (options.selected) .{ .color = theme.colors.selected_text } else null,
        .tab_index = if (options.enabled) null else 0,
    });
    defer control.deinit();
    if (control.data().accesskit_node()) |node| dvui.AccessKit.nodeSetSelected(node, options.selected);
    buttonState(&control, options.enabled, false);
    {
        const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .min_size_content = .{ .h = geometry.content.h },
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer row.deinit();
        if (options.icon) |asset| fixedIcon(@src(), name, asset, theme.sizing.sidebar_icon, control.style().override(.{ .margin = .{ .w = row_style.icon_gap } }));
        if (options.subtitle) |subtitle| {
            const lines = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .gravity_y = 0.5, .padding = R.all(0), .margin = R.all(0), .background = false });
            defer lines.deinit();
            dvui.labelNoFmt(@src(), name, .{}, control.style().override(.{ .expand = .horizontal, .max_size_content = .width(0), .background = false, .padding = R.all(0), .margin = R.all(0), .role = .none, .tab_index = 0 }));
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
        } else {
            dvui.labelNoFmt(@src(), name, .{ .ellipsize = row_style.ellipsize, .align_y = 0.5 }, control.style().override(.{
                .font = font,
                .expand = .horizontal,
                .max_size_content = .width(0),
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
                .role = .none,
                .tab_index = 0,
            }));
        }
    }
    if (row_style.show_tooltip) {
        const tooltip_text = if (options.subtitle) |subtitle| std.fmt.allocPrint(dvui.currentWindow().arena(), "{s}\n{s}", .{ name, subtitle }) catch name else name;
        tooltip(src, control.data().id, control.data().borderRectScale().r, tooltip_text);
    }
    return options.enabled and control.clicked();
}

/// Bordered sidebar rows keep navigation distinct from the surrounding shell.
pub fn sidebarItem(src: std.builtin.SourceLocation, key: []const u8, name: []const u8, options: ItemOptions) bool {
    return sidebarRow(src, key, name, options, .{});
}

/// A single-line sidebar action with the same geometry on every management page.
pub fn sidebarAction(src: std.builtin.SourceLocation, key: []const u8, name: []const u8, options: ItemOptions) bool {
    return sidebarRow(src, key, name, options, .{
        .tag_key = true,
        .padding_x = theme.spacing.control_padding_x,
        .icon_gap = theme.spacing.control_padding_x,
        .idle_border = theme.colors.control_outline,
    });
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
    return sidebarRow(src, key, name, .{ .enabled = enabled, .gap_after = 0 }, .{
        .tag_key = true,
        .hash_id = false,
        .press_fill = style.colors.pressed_surface,
        .ellipsize = true,
        .show_tooltip = false,
    });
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
