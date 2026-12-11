//! Selection cards, check badges, disclosure panels, management cards, and signal indicators.
const std = @import("std");
const dvui = @import("dvui");
const theme = @import("../theme.zig");
const i18n = @import("../i18n.zig");
const style = @import("../style.zig");
const controls = @import("controls.zig");
const resource_icons = @import("../resource_icons.zig");
const R = dvui.Rect;

const buttonState = controls.buttonState;
const buttonEvents = controls.buttonEvents;
const controlText = controls.controlText;
const tooltip = controls.tooltip;
const bentoPanel = controls.bentoPanel;
const fixedIcon = controls.fixedIcon;
const button = controls.button;
const iconButton = controls.iconButton;
const textBlock = controls.textBlock;

pub const Signal = enum { unknown, good, fair, poor, offline };

pub const SelectionCardOptions = struct {
    /// Minimum outer height; taller fallback glyphs can still grow naturally.
    height: f32 = 0,
    selected: bool = false,
    enabled: bool = true,
    /// Requested outer width, including padding and border; clamps to the parent.
    width: f32 = 220,
    description: []const u8 = "",
    /// Optional decorative initial; the caller supplies the account card width.
    avatar_text: ?[]const u8 = null,
    avatar_source: ?dvui.ImageSource = null,
    avatar_size: f32 = 48,
    avatar_radius: f32 = 0,
    avatar_tag: ?[]const u8 = null,
    /// Optional square backdrop image anchored to the left edge and faded toward the right.
    backdrop_source: ?dvui.ImageSource = null,
    /// Reports clipping visibility so callers can defer offscreen work.
    visible: ?*bool = null,
    status: ?[]const u8 = null,
    status_color: ?dvui.Color = null,
    signal: ?Signal = null,
    /// Fill a grid cell, including its shared row height.
    stretch: bool = false,
    /// Keep each explicit text line within the card instead of growing from wrapping.
    bounded_text: bool = false,
    /// Allow callers to suppress automatic title tooltips in dense lists.
    auto_tooltip: bool = true,
    /// Optional full-width caption below the main card contents.
    footer_text: ?[]const u8 = null,
    tooltip: ?[]const u8 = null,
    tag: ?[]const u8 = null,
    /// True when placed inside a panel/sidebar/disclosure surface so it layers cleanly instead of repainting the root wallpaper.
    nested: bool = false,
    /// Show the trailing circular selection checkmark when selected.
    show_check: bool = true,
};

/// One selectable button with decorative children. Keep key stable across frames.
/// The caller owns selection and the grid's spacing; height grows with wrapped text.
pub fn selectionCard(src: std.builtin.SourceLocation, key: []const u8, name: []const u8, options: SelectionCardOptions) bool {
    const available = dvui.parentGet().data().contentRect().w;
    const padding = style.spacing.panel_compact_padding - style.sizing.control_border;
    const content_width = @max(0, @min(options.width, available) - 2 * (padding + theme.sizing.control_border));
    var control: dvui.ButtonWidget = undefined;
    control.init(src, .{ .draw_focus = false }, .{
        .id_extra = @as(usize, @truncate(std.hash.Wyhash.hash(0, key))),
        .tag = options.tag,
        .label = .{ .text = name },
        .expand = if (options.stretch) .both else .none,
        .min_size_content = .{ .w = content_width, .h = @max(0, options.height - 2 * (padding + theme.sizing.control_border)) },
        .max_size_content = .width(content_width),
        .padding = R.all(padding),
        .margin = R.all(0),
        .corners = .all(theme.cardRadius()),
        .border = R.all(theme.sizing.control_border),
        .color_border = .{ .color = dvui.Color.transparent },
        .color_fill = .{ .color = if (options.nested) (if (options.selected) theme.colors.selected_surface else theme.colors.sidebar) else theme.panelColor(if (options.selected) theme.colors.selected_surface else theme.colors.surface) },
        .color_fill_hover = .{ .color = if (options.nested) (if (options.enabled or options.selected) theme.colors.selected_surface else theme.colors.sidebar) else theme.panelColor(if (options.enabled) theme.colors.selected_surface else theme.colors.surface) },
        .color_fill_press = .{ .color = if (options.nested) (if (options.enabled) theme.colors.pressed_surface else if (options.selected) theme.colors.selected_surface else theme.colors.sidebar) else theme.panelColor(if (options.enabled) theme.colors.outline else theme.colors.surface) },
        .color_text = if (options.enabled) null else .{ .color = theme.colors.muted },
        .tab_index = if (options.enabled) null else 0,
    });
    defer control.deinit();
    buttonEvents(&control, options.enabled);
    if (options.nested) {
        theme.surface.buttonFill(&control);
    } else {
        theme.panelFill(control.data(), control.style());
    }
    if (options.backdrop_source) |backdrop| {
        const bg = control.data().backgroundRectScale();
        if (bg.r.w > 0 and bg.r.h > 0) {
            const backdrop_w = @min(bg.r.h, bg.r.w);
            const border = control.data().options.borderGet();
            var corners = theme.surface.insetCorners(control.data().options.cornersGet(), border.x, border.y).finalize(null);
            if (backdrop_w + 0.5 < bg.r.w) {
                corners.tr = .{};
                corners.br = .{};
            }
            const region: dvui.RectScale = .{
                .r = .{ .x = bg.r.x, .y = bg.r.y, .w = backdrop_w, .h = bg.r.h },
                .s = bg.s,
            };
            theme.surface.renderImage(backdrop, region, .{ .corners = corners }) catch {};
        }
    }
    if (options.visible) |visible| visible.* = control.data().visible();
    if (control.data().accesskit_node()) |node| {
        dvui.AccessKit.nodeSetSelected(node, options.selected);
        const arena = dvui.currentWindow().arena();
        const description = std.fmt.allocPrint(arena, "{s}\n{s}\n{s}", .{
            options.tooltip orelse options.description,
            options.status orelse "",
            if (options.signal) |signal| signalDescription(signal) else "",
        }) catch options.description;
        dvui.AccessKit.nodeSetDescription(node, arena.dupeSentinel(u8, description, 0) catch "");
    }
    {
        const body = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .min_size_content = .{ .h = @max(0, options.height - 2 * (padding + theme.sizing.control_border)) }, .padding = R.all(0), .margin = R.all(0), .background = false, .role = .none });
        defer body.deinit();
        {
            const contents = dvui.box(@src(), .{ .dir = if (options.avatar_text != null or options.avatar_source != null) .horizontal else .vertical }, .{
                .expand = if (options.stretch and options.signal != null or options.avatar_text != null or options.avatar_source != null) .both else .horizontal,
                .max_size_content = .width(0),
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
                .role = .none,
            });
            defer contents.deinit();
            if (options.avatar_text != null or options.avatar_source != null) {
                // Reserve both fixed edges before laying out the expanding text block.
                if (options.show_check) selectionCardCheck(options, true);
                {
                    const avatar = theme.surface.box(@src(), .{}, .{
                        .min_size_content = dvui.Size.all(options.avatar_size),
                        .max_size_content = .size(dvui.Size.all(options.avatar_size)),
                        .gravity_y = 0.5,
                        .padding = R.all(0),
                        .margin = .{ .w = theme.spacing.card_gap },
                        .border = R.all(0),
                        .corners = .all(options.avatar_radius),
                        .background = options.avatar_source == null,
                        .color_fill = .{ .color = theme.colors.accent },
                        .role = .none,
                    });
                    defer avatar.deinit();
                    if (options.avatar_source) |image| {
                        _ = @import("../surface.zig").image(@src(), .{ .source = image }, .{
                            .tag = options.avatar_tag,
                            .min_size_content = dvui.Size.all(options.avatar_size),
                            .max_size_content = .size(dvui.Size.all(options.avatar_size)),
                            .corners = .all(options.avatar_radius),
                            .padding = R.all(0),
                            .margin = R.all(0),
                            .tab_index = 0,
                            .role = .none,
                        });
                    } else {
                        dvui.labelNoFmt(@src(), options.avatar_text orelse "", .{ .align_x = 0.5, .align_y = 0.5 }, .{
                            .gravity_x = 0.5,
                            .gravity_y = 0.5,
                            .font = theme.fontSized(theme.typography.avatar),
                            .color_text = .{ .color = theme.colors.background },
                            .background = false,
                            .padding = R.all(0),
                            .margin = R.all(0),
                            .tab_index = 0,
                            .role = .none,
                        });
                    }
                }
                const details = dvui.box(@src(), .{}, .{
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                    .role = .none,
                });
                defer details.deinit();
                const font = theme.headingFont();
                const title_width = @max(0, content_width - options.avatar_size - (if (options.show_check) @as(f32, 40) else theme.spacing.card_gap));
                const title_text = if (options.bounded_text) ellipsize(name, font, title_width) else avatarCardTitle(name, font, title_width);
                controlText(@src(), title_text, control.style().override(.{ .font = font }));
                selectionCardDetails(&control, options);
            } else {
                {
                    const heading = dvui.box(@src(), .{ .dir = .horizontal }, .{
                        .expand = .horizontal,
                        .max_size_content = .width(0),
                        .padding = R.all(0),
                        .margin = R.all(0),
                        .background = false,
                        .role = .none,
                    });
                    defer heading.deinit();
                    // Reserve the right edge before laying out the expanding title.
                    if (options.show_check) selectionCardCheck(options, false);
                    const font = theme.headingFont();
                    const title_width = @max(0, heading.data().contentRect().w - (if (options.show_check) theme.sizing.selection_diameter + theme.sizing.row_gap else @as(f32, 0)));
                    const title_text = if (options.bounded_text) ellipsize(name, font, title_width) else cardTitle(name, font, title_width);
                    controlText(@src(), title_text, control.style().override(.{ .font = font }));
                }
                selectionCardDetails(&control, options);
            }
        }
        if (options.footer_text) |caption| controlText(@src(), caption, control.style().override(.{
            .font = theme.captionFont(),
            .margin = .{ .y = 2 },
            .color_text = .{ .color = theme.colors.muted },
        }));
    }
    theme.drawCardOutline(control.data(), options.selected or (options.enabled and control.focused()));
    if ((options.bounded_text and options.auto_tooltip) or options.tooltip != null) {
        const arena = dvui.currentWindow().arena();
        const detail = std.mem.trim(u8, options.tooltip orelse options.description, " \t\r\n");
        const status = if (options.status) |status_text| std.mem.trim(u8, status_text, " \t\r\n") else "";
        const full_text = if (detail.len != 0 and status.len != 0)
            std.fmt.allocPrint(arena, "{s}\n{s}\n{s}", .{ name, detail, status }) catch name
        else if (detail.len != 0)
            std.fmt.allocPrint(arena, "{s}\n{s}", .{ name, detail }) catch name
        else if (status.len != 0)
            std.fmt.allocPrint(arena, "{s}\n{s}", .{ name, status }) catch name
        else
            name;
        tooltip(src, control.data().id, control.data().borderRectScale().r, full_text);
    }
    return options.enabled and control.clicked();
}

pub const SelectionCheckOptions = struct {
    selected: bool = false,
    enabled: bool = true,
    diameter: f32 = theme.sizing.selection_diameter,
    icon_size: f32 = theme.sizing.selection_icon,
    gap: f32 = theme.sizing.row_gap,
    gravity_x: f32 = 1,
    gravity_y: ?f32 = null,
    slot_tag: ?[]const u8 = null,
    badge_tag: ?[]const u8 = null,
    icon_tag: ?[]const u8 = null,
};

/// Decorative selection slot; its circle and check never own input or focus.
pub fn selectionCheck(src: std.builtin.SourceLocation, options: SelectionCheckOptions) void {
    const slot = dvui.box(src, .{}, .{
        .tag = options.slot_tag,
        .gravity_x = options.gravity_x,
        .gravity_y = options.gravity_y,
        .min_size_content = .{ .w = options.diameter, .h = options.diameter },
        .max_size_content = .{ .w = options.diameter, .h = options.diameter },
        .padding = R.all(0),
        .margin = .{ .x = options.gap },
        .border = R.all(0),
        .background = false,
        .role = .none,
        .tab_index = 0,
    });
    defer slot.deinit();
    if (options.selected) {
        const indicator = theme.surface.box(@src(), .{}, .{
            .tag = options.badge_tag,
            .min_size_content = .{ .w = options.icon_size, .h = options.icon_size },
            .max_size_content = .{ .w = options.icon_size, .h = options.icon_size },
            .padding = R.all((options.diameter - options.icon_size) / 2),
            .margin = R.all(0),
            .border = R.all(0),
            .corners = .all(options.diameter / 2),
            .background = true,
            .color_fill = .{ .color = if (options.enabled) theme.colors.accent else theme.colors.muted },
            .role = .none,
            .tab_index = 0,
        });
        defer indicator.deinit();
        // Use a centered vector check without the asset's asymmetric bearings.
        const icon = dvui.box(@src(), .{}, .{
            .tag = options.icon_tag,
            .min_size_content = dvui.Size.all(options.icon_size),
            .max_size_content = .size(dvui.Size.all(options.icon_size)),
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
            .role = .none,
            .tab_index = 0,
        });
        defer icon.deinit();
        const rs = icon.data().contentRectScale();
        const points = [_]dvui.Point.Physical{
            .{ .x = rs.r.x + rs.r.w * 0.15, .y = rs.r.y + rs.r.h * 0.5 },
            .{ .x = rs.r.x + rs.r.w * 0.4, .y = rs.r.y + rs.r.h * 0.75 },
            .{ .x = rs.r.x + rs.r.w * 0.85, .y = rs.r.y + rs.r.h * 0.25 },
        };
        (dvui.Path{ .points = &points }).stroke(.{ .thickness = rs.s * 2, .color = .{ .color = theme.colors.background }, .endcap_style = .square });
    }
}

fn selectionCardCheck(options: SelectionCardOptions, centered: bool) void {
    const arena = dvui.currentWindow().arena();
    selectionCheck(@src(), .{
        .selected = options.selected,
        .enabled = options.enabled,
        .gravity_y = if (centered) 0.5 else null,
        .slot_tag = if (options.tag) |tag| std.fmt.allocPrint(arena, "{s}-check-slot", .{tag}) catch null else null,
        .badge_tag = if (options.tag) |tag| std.fmt.allocPrint(arena, "{s}-selected", .{tag}) catch null else null,
        .icon_tag = if (options.tag) |tag| std.fmt.allocPrint(arena, "{s}-check-icon", .{tag}) catch null else null,
    });
}

fn selectionCardDetails(control: *dvui.ButtonWidget, options: SelectionCardOptions) void {
    if (options.description.len > 0) {
        const font = theme.captionFont();
        const description = if (options.bounded_text) boundedLines(options.description, font, dvui.parentGet().data().contentRect().w) else options.description;
        controlText(@src(), description, control.style().override(.{
            .font = theme.captionFont(),
            .color_text = .{ .color = theme.colors.muted },
            .margin = .{ .y = style.spacing.detail_gap },
        }));
    }
    if (options.status != null or options.signal != null) {
        const status_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = .{ .y = style.spacing.detail_gap },
            .background = false,
            .role = .none,
        });
        defer status_row.deinit();
        if (options.signal) |signal| signalBars(@src(), signal, options.enabled);
        if (options.status) |status| {
            const font = theme.captionFont();
            const width = @max(0, status_row.data().contentRect().w - if (options.signal != null) @as(f32, 33) else 0);
            controlText(@src(), if (options.bounded_text) ellipsize(status, font, width) else status, control.style().override(.{
                .font = font,
                .color_text = .{ .color = options.status_color orelse theme.colors.muted },
            }));
        }
    }
}

/// Account titles wrap at words, but an unbroken name fits on one line.
fn avatarCardTitle(name: []const u8, font: dvui.Font, width: f32) []const u8 {
    if (std.mem.indexOfScalar(u8, name, ' ') != null) return cardTitle(name, font, width);
    return ellipsize(name, font, width);
}

/// One readable line; truncation uses font-measured UTF-8 character boundaries.
pub fn ellipsize(value: []const u8, font: dvui.Font, width: f32) []const u8 {
    const line = if (std.mem.indexOfScalar(u8, value, '\n')) |end| value[0..end] else value;
    if (line.len == value.len and font.textSize(line).w <= width) return line;
    const ellipsis = "…";
    const ellipsis_width = font.textSize(ellipsis).w;
    if (width < ellipsis_width) return "";
    var end: usize = 0;
    _ = font.textSizeEx(line, .{ .max_width = width - ellipsis_width, .end_idx = &end });
    return std.fmt.allocPrint(dvui.currentWindow().arena(), "{s}{s}", .{ line[0..end], ellipsis }) catch line[0..end];
}

fn boundedLines(value: []const u8, font: dvui.Font, width: f32) []const u8 {
    const arena = dvui.currentWindow().arena();
    var result: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, value, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) result.append(arena, '\n') catch return value;
        result.appendSlice(arena, ellipsize(line, font, width)) catch return value;
        first = false;
    }
    return result.items;
}

pub const DisclosurePanel = struct {
    panel: *dvui.BoxWidget,
    previous_clip: dvui.Rect.Physical,
    previous_alpha: f32,

    pub fn data(self: DisclosurePanel) *dvui.WidgetData {
        return self.panel.data();
    }

    pub fn deinit(self: DisclosurePanel) void {
        dvui.alphaSet(self.previous_alpha);
        dvui.clipSet(self.previous_clip);
        self.panel.deinit();
    }
};

/// The group surface owns both its heading and expanded content.
pub fn disclosurePanel(src: std.builtin.SourceLocation, key: []const u8, name: []const u8, expanded: *bool, options: dvui.Options) DisclosurePanel {
    const was_expanded = expanded.*;
    const pad_x = style.spacing.panel_compact_padding - style.sizing.control_border;
    const pad_top = style.cards.disclosure_top - style.sizing.control_border;
    const panel = bentoPanel(src, (dvui.Options{
        .padding = .{ .x = pad_x, .y = pad_top, .w = pad_x, .h = if (expanded.*) pad_x else pad_top },
        .margin = .{ .h = style.spacing.group_gap },
    }).override(options));
    disclosureHeader(src, key, name, expanded);
    panel.data().options.padding = .{ .x = pad_x, .y = pad_top, .w = pad_x, .h = if (expanded.*) pad_x else pad_top };
    if (expanded.*) _ = dvui.spacer(@src(), .{ .min_size_content = .{ .h = style.cards.disclosure_gap } });
    if (!was_expanded and expanded.*) {
        dvui.animation(panel.data().id, "disc_open", .{ .end_time = 120_000, .easing = dvui.easing.outCubic });
    }
    const previous_clip = dvui.clip(panel.data().contentRectScale().r);
    const body_alpha: f32 = if (!was_expanded and expanded.*) 0 else if (expanded.*) (if (dvui.animationGet(panel.data().id, "disc_open")) |a| a.value() else 1) else 1;
    const previous_alpha = dvui.alpha(body_alpha);
    return .{ .panel = panel, .previous_clip = previous_clip, .previous_alpha = previous_alpha };
}

fn disclosureHeader(src: std.builtin.SourceLocation, key: []const u8, name: []const u8, expanded: *bool) void {
    var control: dvui.ButtonWidget = undefined;
    const font = theme.headingFont();
    const height = style.cards.disclosure_height;
    const geometry = theme.controlGeometry(@max(height, @max(font.lineHeight(), font.textSize(name).h)), height, 0, 0, 0);
    control.init(src, .{ .draw_focus = false }, .{
        .id_extra = @as(usize, @truncate(std.hash.Wyhash.hash(0, key))),
        .tag = key,
        .label = .{ .text = name },
        .expand = .horizontal,
        .max_size_content = .width(0),
        .font = font,
        .min_size_content = geometry.content,
        .padding = geometry.padding,
        .margin = R.all(0),
        .corners = .all(theme.controlRadius()),
        .border = R.all(0),
        .background = false,
        .color_fill = .{ .color = style.colors.transparent },
        .color_fill_hover = .{ .color = style.colors.selected_surface },
        .color_fill_press = .{ .color = style.colors.pressed_surface },
    });
    defer control.deinit();
    buttonState(&control, true, false);
    if (control.clicked()) expanded.* = !expanded.*;
    if (control.data().accesskit_node()) |node| dvui.AccessKit.nodeSetExpanded(node, expanded.*);
    {
        const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .gravity_y = 0.5,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
            .role = .none,
        });
        defer row.deinit();
        {
            const glyph = dvui.box(@src(), .{}, .{
                .min_size_content = dvui.Size.all(style.sizing.icon),
                .max_size_content = .size(dvui.Size.all(style.sizing.icon)),
                .gravity_x = 1,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = .{ .x = style.spacing.row_gap },
                .border = R.all(0),
                .background = false,
                .role = .none,
            });
            defer glyph.deinit();
            fixedIcon(@src(), "disclosure-chevron", if (expanded.*) dvui.entypo.chevron_down else dvui.entypo.chevron_right, style.sizing.icon, control.style().override(.{
                .gravity_x = 0.5,
                .color_text = .{ .color = if (control.hover or control.focused()) style.colors.accent else style.colors.muted },
            }));
        }
        dvui.labelNoFmt(@src(), name, .{ .align_y = 0.5 }, control.style().override(.{ .tag = std.fmt.allocPrint(dvui.currentWindow().arena(), "{s}-label", .{key}) catch null, .expand = .horizontal, .gravity_y = 0.5, .max_size_content = .width(0), .padding = R.all(0), .margin = R.all(0), .background = false, .role = .none, .tab_index = 0 }));
    }
}

/// Keep word boundaries in narrow cards; DVUI only does this at wider measures.
fn cardTitle(name: []const u8, font: dvui.Font, width: f32) []const u8 {
    if (width <= 0 or font.textSize(name).w <= width or std.mem.indexOfScalar(u8, name, ' ') == null) return name;
    const arena = dvui.currentWindow().arena();
    var result: std.ArrayList(u8) = .empty;
    var words = std.mem.tokenizeScalar(u8, name, ' ');
    var line_start: usize = 0;
    while (words.next()) |word| {
        if (result.items.len > line_start) {
            const candidate = std.fmt.allocPrint(arena, "{s} {s}", .{ result.items[line_start..], word }) catch return name;
            if (font.textSize(candidate).w > width) {
                result.append(arena, '\n') catch return name;
                line_start = result.items.len;
            } else {
                result.append(arena, ' ') catch return name;
            }
        }
        result.appendSlice(arena, word) catch return name;
    }
    return result.items;
}

fn signalDescription(signal: Signal) []const u8 {
    return switch (signal) {
        .unknown => i18n.t().common.signal_unknown,
        .good => i18n.t().common.signal_good,
        .fair => i18n.t().common.signal_fair,
        .poor => i18n.t().common.signal_poor,
        .offline => i18n.t().common.offline,
    };
}

fn signalBars(src: std.builtin.SourceLocation, signal: Signal, enabled: bool) void {
    const lit: usize = switch (signal) {
        .good => 4,
        .fair => 3,
        .poor => 1,
        .unknown, .offline => 0,
    };
    const active = switch (signal) {
        .fair => style.colors.warning,
        .poor => style.colors.danger,
        else => theme.colors.accent,
    };
    const bars = dvui.box(src, .{ .dir = .horizontal }, .{
        .gravity_x = 1,
        .min_size_content = .{ .w = 25, .h = 16 },
        .max_size_content = .{ .w = 25, .h = 16 },
        .padding = R.all(0),
        .margin = .{ .x = theme.spacing.row_gap },
        .background = false,
        .role = .none,
    });
    defer bars.deinit();
    for (0..4) |index| {
        const height: f32 = @floatFromInt((index + 1) * 4);
        const bar = theme.surface.box(@src(), .{}, .{
            .id_extra = index,
            .min_size_content = .{ .w = 4, .h = height },
            .max_size_content = .{ .w = 4, .h = height },
            .gravity_y = 1,
            .padding = R.all(0),
            .margin = .{ .w = if (index < 3) 3 else 0 },
            .border = R.all(0),
            .corners = .all(1),
            .background = true,
            .color_fill = .{ .color = if (!enabled or signal == .offline or signal == .unknown) style.colors.signal_inactive else if (index < lit) active else style.colors.signal_inactive },
            .role = .none,
        });
        bar.deinit();
    }
}

pub fn managementCard(src: std.builtin.SourceLocation, name: []const u8, asset: []const u8) bool {
    var card: dvui.ButtonWidget = undefined;
    card.init(src, .{}, .{ .expand = .both, .min_size_content = .{ .h = style.cards.management_content_height }, .max_size_content = .width(0), .padding = R.all(style.spacing.panel_padding - style.sizing.control_border), .margin = R.all(0), .corners = .all(theme.panelRadius()), .border = R.all(style.sizing.control_border), .color_fill = .{ .color = theme.panelColor(style.colors.surface) }, .color_fill_hover = .{ .color = theme.panelColor(style.colors.selected_surface) }, .color_fill_press = .{ .color = theme.panelColor(style.colors.pressed_surface) }, .color_border = .{ .color = style.colors.outline }, .label = .{ .text = name } });
    defer card.deinit();
    buttonState(&card, true, true);
    {
        const contents = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .gravity_y = 0.5 });
        defer contents.deinit();
        fixedIcon(@src(), name, asset, style.cards.management_icon, card.style().override(.{ .gravity_y = 0, .color_text = .{ .color = style.colors.accent }, .margin = .{ .h = style.cards.management_icon_gap } }));
        controlText(@src(), name, card.style().override(.{ .font = theme.headingFont(), .padding = R.all(0), .margin = R.all(0) }));
    }
    return card.clicked();
}

/// Wrap text into at most `max_lines` lines for `width`, appending an ellipsis if truncated.
pub fn clampLines(value: []const u8, font: dvui.Font, width: f32, max_lines: usize) []const u8 {
    if (max_lines == 0 or value.len == 0) return "";
    if (width <= 0) return value;
    if (max_lines == 1) return ellipsize(value, font, width);
    const arena = dvui.currentWindow().arena();
    var out: std.ArrayList(u8) = .empty;
    var rest = std.mem.trim(u8, value, " \t\r\n");
    var line_idx: usize = 0;
    while (rest.len > 0 and line_idx < max_lines) : (line_idx += 1) {
        if (line_idx > 0) out.append(arena, '\n') catch return value;
        if (line_idx + 1 == max_lines) {
            out.appendSlice(arena, ellipsize(rest, font, width)) catch return value;
            break;
        }
        const newline = std.mem.indexOfScalar(u8, rest, '\n');
        const segment = std.mem.trimEnd(u8, if (newline) |nl| rest[0..nl] else rest, "\r");
        if (font.textSize(segment).w <= width) {
            out.appendSlice(arena, segment) catch return value;
            rest = if (newline) |nl| std.mem.trimStart(u8, rest[nl + 1 ..], " \t\r\n") else "";
            continue;
        }
        var end: usize = 0;
        _ = font.textSizeEx(segment, .{ .max_width = width, .end_idx = &end });
        if (end == 0) {
            out.appendSlice(arena, ellipsize(rest, font, width)) catch return value;
            break;
        }
        var split = end;
        if (end < segment.len) {
            if (std.mem.lastIndexOfScalar(u8, segment[0..end], ' ')) |space| {
                if (space > 0) split = space;
            }
        }
        out.appendSlice(arena, std.mem.trimEnd(u8, segment[0..split], " \t")) catch return value;
        rest = std.mem.trimStart(u8, rest[split..], " \t\r");
        if (rest.len > 0 and rest[0] == '\n') rest = std.mem.trimStart(u8, rest[1..], " \t\r\n");
    }
    return out.items;
}

pub const CatalogCardOptions = struct {
    id_extra: usize = 0,
    row_tag: ?[]const u8 = null,
    action_tag: ?[]const u8 = null,
    title: []const u8,
    summary: []const u8,
    badge: ?[]const u8 = null,
    action_label: ?[]const u8 = null,
    enabled: bool = true,
    narrow: bool = false,
    icon_cache: ?*resource_icons.Manager = null,
    icon_url: ?[]const u8 = null,
    fetch_icon: bool = true,
    icon_size: f32 = 56,
    max_summary_lines: usize = 2,
    favorite_button: bool = false,
    favorited: bool = false,
    favorite_tag: ?[]const u8 = null,
    favorite_toggled: ?*bool = null,
};

/// Unified list card for modpack and resource catalogs with clear hierarchy and 2-line summary clamping.
pub fn catalogCard(src: std.builtin.SourceLocation, options: CatalogCardOptions) bool {
    const card = bentoPanel(src, .{
        .id_extra = options.id_extra,
        .expand = .horizontal,
        .max_size_content = .width(0),
        .padding = R.all(if (options.narrow) 14 else 16),
        .margin = .{ .h = 12 },
    });
    defer card.deinit();

    var clicked = false;
    const icon_side = if (options.narrow) @min(options.icon_size, 48) else options.icon_size;
    const visible = !card.data().borderRectScale().r.intersect(dvui.clipGet()).empty();
    const bitmap: ?*const resource_icons.Bitmap = if (options.icon_cache) |cache| blk: {
        if (options.fetch_icon and visible) {
            const bmp = cache.get(options.icon_url);
            if (cache.busy()) dvui.refresh(null, @src(), null);
            break :blk bmp;
        }
        const url = options.icon_url orelse break :blk null;
        for (cache.entries.items) |entry| if (std.mem.eql(u8, entry.url, url)) break :blk entry.bitmap;
        break :blk null;
    } else null;

    {
        const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .tag = options.row_tag,
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer row.deinit();

        if (!options.narrow) {
            const action_width: f32 = if (options.favorite_button) 116 + theme.sizing.icon_button + theme.sizing.sidebar_action_gap else 116;
            const action_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .none,
                .gravity_x = 1,
                .gravity_y = 0.5,
                .min_size_content = .width(action_width),
                .max_size_content = .width(action_width),
                .padding = R.all(0),
                .margin = .{ .x = 16 },
                .background = false,
            });
            defer action_box.deinit();
            if (options.favorite_button) {
                if (iconButton(@src(), if (options.favorited) i18n.t().common.unfavorite else i18n.t().common.favorite, if (options.favorited) dvui.entypo.star else dvui.entypo.star_outlined, .{
                    .enabled = options.enabled,
                    .selected = options.favorited,
                    .tag = options.favorite_tag,
                })) {
                    if (options.favorite_toggled) |out| out.* = true;
                }
            }
            if (button(@src(), (options.action_label orelse i18n.t().common.view_details), .{
                .enabled = options.enabled,
                .min_width = 116,
                .placement = .footer,
                .tag = options.action_tag,
            })) clicked = true;
        }

        {
            const icon_box = dvui.box(@src(), .{}, .{
                .min_size_content = dvui.Size.all(icon_side),
                .max_size_content = .size(dvui.Size.all(icon_side)),
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer icon_box.deinit();
            resource_icons.draw(@src(), bitmap, icon_side, null);
        }

        const info = dvui.box(@src(), .{}, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = .{ .x = 16 },
            .background = false,
        });
        defer info.deinit();

        const info_width = info.data().contentRect().w;
        const heading_font = theme.headingFont();
        const summary_font = theme.captionFont().withLineHeight(1.25);
        dvui.labelNoFmt(@src(), ellipsize(options.title, heading_font, info_width), .{}, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .font = heading_font,
            .color_text = .{ .color = theme.colors.foreground },
            .background = false,
            .padding = R.all(0),
            .margin = .{ .h = 4 },
        });
        if (options.summary.len > 0) {
            textBlock(@src(), clampLines(options.summary, summary_font, info_width, options.max_summary_lines), .{
                .font = summary_font,
                .color_text = .{ .color = theme.colors.muted },
                .margin = .{ .h = if (options.badge != null) @as(f32, 4) else 0 },
            });
        }
        if (options.badge) |badge| {
            textBlock(@src(), badge, .{
                .font = summary_font,
                .color_text = .{ .color = theme.colors.accent },
            });
        }
    }

    if (options.narrow) {
        _ = dvui.spacer(@src(), .{ .min_size_content = .height(10) });
        const narrow_actions = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer narrow_actions.deinit();
        if (options.favorite_button) {
            if (iconButton(@src(), if (options.favorited) i18n.t().common.unfavorite else i18n.t().common.favorite, if (options.favorited) dvui.entypo.star else dvui.entypo.star_outlined, .{
                .enabled = options.enabled,
                .selected = options.favorited,
                .tag = options.favorite_tag,
            })) {
                if (options.favorite_toggled) |out| out.* = true;
            }
        }
        if (button(@src(), (options.action_label orelse i18n.t().common.view_details), .{
            .enabled = options.enabled,
            .expand = true,
            .placement = .footer,
            .tag = options.action_tag,
        })) clicked = true;
    }

    return clicked;
}
