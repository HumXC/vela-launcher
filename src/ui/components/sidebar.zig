//! Sidebar navigation items, panels, headers, and footers.
const std = @import("std");
const dvui = @import("dvui");
const config = @import("../../core/config.zig");
const launch = @import("../../application/game_launch.zig");
const theme = @import("../theme.zig");
const i18n = @import("../i18n.zig");
const style = @import("../style.zig");
const controls = @import("controls.zig");
const R = dvui.Rect;

const buttonState = controls.buttonState;
const fixedIcon = controls.fixedIcon;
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
    const outer_height = if (options.subtitle != null)
        @max(theme.sizing.control_height, height + 2 * (theme.sizing.control_padding_y + theme.sizing.control_border))
    else
        @max(theme.sizing.control_height, height + 2 * theme.sizing.control_border);
    const geometry = theme.controlGeometry(height, outer_height, 0, row_style.padding_x, theme.sizing.control_border);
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
        .color_fill_press = .{ .color = if (options.enabled) (row_style.press_fill orelse theme.panelColor(theme.colors.outline)) else if (options.selected) theme.colors.selected_surface else theme.colors.sidebar },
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
            dvui.labelNoFmt(@src(), name, .{ .ellipsize = true, .align_x = 0, .align_y = 0.5 }, control.style().override(.{
                .font = font,
                .expand = .horizontal,
                .min_size_content = .{ .h = name_height },
                .max_size_content = .width(0),
                .background = false,
                .padding = R.all(0),
                .margin = R.all(0),
                .role = .none,
                .tab_index = 0,
            }));
            _ = dvui.spacer(@src(), .{ .min_size_content = .{ .h = theme.spacing.detail_gap } });
            dvui.labelNoFmt(@src(), subtitle, .{ .ellipsize = true, .align_x = 0, .align_y = 0.5 }, control.style().override(.{
                .font = subtitle_font,
                .color_text = .{ .color = theme.colors.muted },
                .expand = .horizontal,
                .min_size_content = .{ .h = subtitle_height },
                .max_size_content = .width(0),
                .background = false,
                .padding = R.all(0),
                .margin = R.all(0),
                .role = .none,
                .tab_index = 0,
            }));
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

var active_launcher: ?*const launch.Controller = null;

pub fn setRunningLauncher(launcher: ?*const launch.Controller) void {
    active_launcher = launcher;
}

pub const InstanceItemOptions = struct {
    selected: bool = false,
    enabled: bool = true,
    running: ?bool = null,
    tag: ?[]const u8 = null,
    gap_after: f32 = theme.spacing.sidebar_action_gap,
};

pub fn loaderDisplayName(loader: config.Loader) []const u8 {
    return switch (loader) {
        .vanilla => i18n.t().common.vanilla,
        .fabric => "Fabric",
        .forge => "Forge",
        .neoforge => "NeoForge",
        .quilt => "Quilt",
    };
}

fn loaderBadge(loader: config.Loader) ?[]const u8 {
    return if (loader == .vanilla) null else loaderDisplayName(loader);
}

/// Shared two-line instance card for sidebars: title on top, version left + loader badge right.
pub fn sidebarInstanceItem(src: std.builtin.SourceLocation, instance: config.Instance, options: InstanceItemOptions) bool {
    const title_font = theme.headingFont();
    const version_font = theme.captionFont();
    const badge_font = theme.fontSized(12);
    const title_height = title_font.textHeight();
    const badge_height = @max(@as(f32, 20), badge_font.textHeight() + 4);
    const detail_height = @max(version_font.textHeight(), badge_height);
    const row_gap = theme.spacing.detail_gap;
    const content_height = title_height + row_gap + detail_height;
    const border = theme.sizing.control_border;
    const pad_y = theme.spacing.list_row_padding - border;
    const pad_x = theme.sizing.control_padding_x;

    var control: dvui.ButtonWidget = undefined;
    control.init(src, .{ .grayed = !options.enabled, .draw_focus = options.enabled }, .{
        .id_extra = @as(usize, @truncate(std.hash.Wyhash.hash(0, instance.id))),
        .tag = options.tag,
        .label = .{ .text = instance.name },
        .font = title_font,
        .expand = .horizontal,
        .max_size_content = .width(0),
        .min_size_content = .{ .h = content_height },
        .padding = .{ .x = pad_x, .w = pad_x, .y = pad_y, .h = pad_y },
        .margin = .{ .h = options.gap_after },
        .corners = .all(theme.cardRadius()),
        .border = R.all(border),
        .background = true,
        .color_border = .{ .color = if (options.selected) theme.colors.accent else theme.colors.outline },
        .color_fill = .{ .color = if (options.selected) theme.colors.selected_surface else theme.colors.sidebar },
        .color_fill_hover = .{ .color = if (options.enabled or options.selected) theme.colors.selected_surface else theme.colors.sidebar },
        .color_fill_press = .{ .color = if (options.enabled) style.colors.pressed_surface else if (options.selected) theme.colors.selected_surface else theme.colors.sidebar },
        .color_text = if (!options.enabled) .{ .color = theme.colors.muted } else if (options.selected) .{ .color = theme.colors.selected_text } else null,
        .tab_index = if (options.enabled) null else 0,
    });
    defer control.deinit();
    if (control.data().accesskit_node()) |node| dvui.AccessKit.nodeSetSelected(node, options.selected);
    buttonState(&control, options.enabled, false);

    const content_width = control.data().contentRect().w;
    const running = options.running orelse if (active_launcher) |launcher| launcher.isInstanceRunning(instance.id, instance.name) else false;
    var title_width = content_width;
    if (running) {
        const status_text = i18n.t().common.running;
        const status_color = if (!options.enabled) theme.colors.muted else theme.colors.success;
        const dot_size: f32 = 6;
        const dot_gap: f32 = 4;
        const status_w = @min(content_width * 0.48, dot_size + dot_gap + badge_font.textSize(status_text).w);
        const status_x = @max(0, content_width - status_w);
        const dot = theme.surface.box(@src(), .{}, .{
            .rect = .{ .x = status_x, .y = (title_height - dot_size) / 2, .w = dot_size, .h = dot_size },
            .padding = R.all(0),
            .margin = R.all(0),
            .border = R.all(0),
            .corners = .all(dot_size / 2),
            .background = true,
            .color_fill = .{ .color = status_color },
            .role = .none,
        });
        dot.deinit();
        dvui.labelNoFmt(@src(), status_text, .{ .ellipsize = true, .align_x = 0, .align_y = 0.5 }, .{
            .font = badge_font,
            .rect = .{ .x = status_x + dot_size + dot_gap, .y = 0, .w = @max(0, status_w - dot_size - dot_gap), .h = title_height },
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
            .color_text = .{ .color = status_color },
            .role = .none,
            .tab_index = 0,
        });
        title_width = @max(0, status_x - theme.spacing.row_gap);
    }
    const title_color = if (!options.enabled) theme.colors.muted else if (options.selected) theme.colors.selected_text else theme.colors.foreground;
    dvui.labelNoFmt(@src(), instance.name, .{ .ellipsize = true, .align_x = 0, .align_y = 0.5 }, control.style().override(.{
        .font = title_font,
        .rect = .{ .x = 0, .y = 0, .w = title_width, .h = title_height },
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
        .color_text = .{ .color = title_color },
        .role = .none,
        .tab_index = 0,
    }));

    const detail_y = title_height + row_gap;
    var version_width = content_width;
    if (loaderBadge(instance.loader)) |badge_label| {
        const badge_pad_x: f32 = 7;
        const badge_w = @min(content_width * 0.48, badge_font.textSize(badge_label).w + 2 * badge_pad_x + 2);
        const badge_x = @max(0, content_width - badge_w);
        const badge_y = detail_y + (detail_height - badge_height) / 2;
        const pill = theme.surface.box(@src(), .{}, .{
            .rect = .{ .x = badge_x, .y = badge_y, .w = badge_w, .h = badge_height },
            .padding = R.all(0),
            .margin = R.all(0),
            .border = R.all(1),
            .corners = .all(@min(badge_height / 2, theme.controlRadius())),
            .background = true,
            .color_fill = .{ .color = theme.colors.inset },
            .color_border = .{ .color = theme.colors.outline },
            .role = .none,
        });
        dvui.labelNoFmt(@src(), badge_label, .{ .ellipsize = true, .align_x = 0.5, .align_y = 0.5 }, .{
            .font = badge_font,
            .expand = .both,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
            .color_text = .{ .color = theme.colors.muted },
            .role = .none,
            .tab_index = 0,
        });
        pill.deinit();
        version_width = @max(0, badge_x - theme.spacing.row_gap);
    }

    dvui.labelNoFmt(@src(), instance.minecraft_version, .{ .ellipsize = true, .align_x = 0, .align_y = 0.5 }, control.style().override(.{
        .font = version_font,
        .rect = .{ .x = 0, .y = detail_y, .w = version_width, .h = detail_height },
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
        .color_text = .{ .color = theme.colors.muted },
        .role = .none,
        .tab_index = 0,
    }));

    const arena = dvui.currentWindow().arena();
    const running_suffix = if (running) i18n.t().common.running_suffix else "";
    const tooltip_text = if (loaderBadge(instance.loader)) |badge_label|
        std.fmt.allocPrint(arena, "{s}\nMinecraft {s} · {s}{s}", .{ instance.name, instance.minecraft_version, badge_label, running_suffix }) catch instance.name
    else
        std.fmt.allocPrint(arena, "{s}\nMinecraft {s}{s}", .{ instance.name, instance.minecraft_version, running_suffix }) catch instance.name;
    tooltip(src, control.data().id, control.data().borderRectScale().r, tooltip_text);
    return options.enabled and control.clicked();
}
