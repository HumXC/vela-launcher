//! Core interactive controls, form primitives, typography, and tooltips.
const std = @import("std");
const dvui = @import("dvui");
const theme = @import("../theme.zig");
const style = @import("../style.zig");
const i18n = @import("../i18n.zig");
const R = dvui.Rect;

/// Format a transient string in the current DVUI frame arena.
pub fn fmt(comptime format: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(dvui.currentWindow().arena(), format, args) catch "";
}

pub fn controlText(src: std.builtin.SourceLocation, value: []const u8, options: dvui.Options) void {
    const layout = dvui.textLayout(src, .{
        .break_lines = true,
        .process_events_in_deinit = false,
        .focused = false,
        .show_touch_draggables = false,
    }, theme.foregroundOptions(options).override(.{
        .expand = .horizontal,
        .min_size_content = .{ .h = options.fontGet().textHeight() },
        .max_size_content = .width(0),
        .background = false,
        .padding = R.all(0),
        .margin = options.margin orelse R.all(0),
        .tab_index = 0,
        .role = .none,
    }));
    layout.addText(value, .{});
    layout.deinit();
}

pub const tooltip_hover_delay_us = style.feedback.tooltip_delay_us;
pub const tooltip_gap_px = style.feedback.tooltip_gap;

/// Pass the triggering widget id, not its changing label or loop position.
/// The hover rect stays exact; only placement includes the physical-pixel gap.
/// Call every frame the control exists, including while it is disabled.
pub fn tooltip(src: std.builtin.SourceLocation, control_id: dvui.Id, active_rect: dvui.Rect.Physical, value: []const u8) void {
    const text_value = std.mem.trim(u8, value, " \t\r\n");
    if (text_value.len == 0) return;

    const screen = dvui.windowRect();
    const screen_margin: f32 = 8;
    const pad_x: f32 = 10;
    const pad_y: f32 = theme.spacing.tooltip_padding;
    const content_width = @max(1, @min(@as(f32, 360), screen.w - 2 * (screen_margin + pad_x + theme.sizing.control_border)));
    const content_height = @max(1, screen.h - 2 * (screen_margin + pad_y + theme.sizing.control_border));
    var floating: dvui.FloatingTooltipWidget = undefined;
    floating.init(src, .{
        .active_rect = active_rect,
        .position = .absolute,
        .interactive = false,
        .scale = 1,
    }, .{
        .id_extra = @as(usize, @truncate(@backingInt(control_id))),
        .role = .tooltip,
        .label = .{ .text = text_value },
        .tab_index = 0,
        .padding = .{ .x = pad_x, .w = pad_x, .y = pad_y, .h = pad_y },
        .margin = R.all(0),
        .corners = .all(theme.controlRadius()),
        .color_border = .{ .color = theme.colors.control_outline },
        .max_size_content = .size(.{ .w = content_width, .h = content_height }),
    });
    var hovered = false;
    var mouse_pos: ?dvui.Point.Natural = null;
    const window_scale = dvui.windowRectScale();
    for (dvui.events()) |*event| {
        if (dvui.eventMatch(event, .{ .id = floating.data().id, .r = active_rect }) and
            event.evt == .mouse and event.evt.mouse.action == .position)
        {
            hovered = true;
            mouse_pos = .cast(window_scale.pointFromPhysical(event.evt.mouse.p));
        }
    }
    const started = dvui.dataGetPtrDefault(null, floating.data().id, "_vela_hover_started", ?i128, null);
    const saved_pos = dvui.dataGetPtrDefault(null, floating.data().id, "_vela_tip_pos", ?dvui.Point.Natural, null);
    const now = dvui.currentWindow().frame_time_ns;
    if (!hovered) {
        started.* = null;
        saved_pos.* = null;
    } else {
        if (mouse_pos) |pos| saved_pos.* = pos;
        if (started.* == null) {
            started.* = now;
            dvui.timer(floating.data().id, tooltip_hover_delay_us);
        }
    }
    const ready = if (started.*) |start| now - start >= @as(i128, tooltip_hover_delay_us) * std.time.ns_per_us else false;
    // DVUI keeps only timers accessed this frame in its idle wakeup schedule.
    if (hovered and !ready) _ = dvui.timerGet(floating.data().id);
    // Measure at zero opacity during the delay, then show immediately without a fade.
    const previous_alpha = dvui.alpha(if (ready) 1 else 0);
    defer dvui.alphaSet(previous_alpha);
    defer floating.deinit();

    const tip_size: dvui.Size.Natural = .cast(floating.data().rect.size());
    const anchor = saved_pos.* orelse active_rect.toNatural().bottomLeft();
    const cursor_offset_x: f32 = 12;
    const cursor_offset_y: f32 = 18;
    const flip_gap: f32 = 10;
    var x = anchor.x + cursor_offset_x;
    if (x + tip_size.w > screen.x + screen.w - screen_margin) x = anchor.x - tip_size.w - flip_gap;
    var y = anchor.y + cursor_offset_y;
    if (y + tip_size.h > screen.y + screen.h - screen_margin) y = anchor.y - tip_size.h - flip_gap;
    const max_x = @max(screen.x + screen_margin, screen.x + screen.w - screen_margin - tip_size.w);
    const max_y = @max(screen.y + screen_margin, screen.y + screen.h - screen_margin - tip_size.h);
    x = std.math.clamp(x, screen.x + screen_margin, max_x);
    y = std.math.clamp(y, screen.y + screen_margin, max_y);
    floating.data().rect = .cast(dvui.Rect.Natural{ .x = x, .y = y, .w = tip_size.w, .h = tip_size.h });

    if (floating.shown()) {
        const label = dvui.textLayout(@src(), .{ .break_lines = true, .process_events_in_deinit = false }, .{
            .font = theme.captionFont(),
            .max_size_content = .size(.{ .w = content_width, .h = content_height }),
            .background = false,
            .padding = R.all(0),
            .margin = R.all(0),
            .tab_index = 0,
        });
        label.addText(text_value, .{});
        label.deinit();
        if (floating.data().accesskit_node()) |node| dvui.AccessKit.nodeSetLabel(node, dvui.currentWindow().arena().dupeSentinel(u8, text_value, 0) catch "");
    }
}

pub fn section(src: std.builtin.SourceLocation, name: []const u8) void {
    dvui.labelNoFmt(src, name, .{}, .{
        .expand = .horizontal,
        .max_size_content = .width(0),
        .font = theme.headingFont(),
        .color_text = .{ .color = theme.colors.muted },
        .background = false,
        .padding = R.all(0),
        .margin = .{ .y = theme.spacing.section_gap, .h = theme.spacing.section_label_gap },
    });
}

/// Shared full-width transparent text layout used by body copy, titles, hints, and labels.
pub fn textBlock(src: std.builtin.SourceLocation, value: []const u8, options: dvui.Options) void {
    const layout = dvui.textLayout(src, .{}, (dvui.Options{
        .expand = .horizontal,
        .max_size_content = .width(0),
        .background = false,
        .padding = R.all(0),
        .margin = R.all(0),
    }).override(options));
    layout.addText(value, .{});
    layout.deinit();
}

/// Decorative fixed-size vector icon inheriting a parent control's foreground style.
pub fn fixedIcon(src: std.builtin.SourceLocation, name: []const u8, asset: []const u8, size: f32, options: dvui.Options) void {
    dvui.icon(src, name, asset, .{}, (dvui.Options{
        .min_size_content = dvui.Size.all(size),
        .max_size_content = .size(dvui.Size.all(size)),
        .gravity_y = 0.5,
        .padding = R.all(0),
        .margin = R.all(0),
        .role = .none,
    }).override(options));
}

/// Informational text never owns a panel fill; its containing control does.
pub fn text(src: std.builtin.SourceLocation, value: []const u8, color: dvui.Color) void {
    textBlock(src, value, .{ .color_text = .{ .color = color } });
}

pub fn emptyState(src: std.builtin.SourceLocation, value: []const u8) void {
    text(src, value, theme.colors.muted);
}

pub const FormAction = enum { none, save, cancel };
pub const FormOptions = struct {
    save_enabled: bool = true,
    cancel_enabled: bool = true,
    save_label: ?[]const u8 = null,
    cancel_label: ?[]const u8 = null,
};

pub fn formActions(src: std.builtin.SourceLocation, options: FormOptions) FormAction {
    const footer = dvui.box(src, .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .gravity_y = 1,
        .min_size_content = .{ .h = theme.sizing.control_height },
        .padding = R.all(0),
        .margin = .{ .y = theme.spacing.footer_gap },
        .background = false,
    });
    defer footer.deinit();
    const width = theme.footerButtonWidth(footer.data().contentRect().w);
    const cancel = formButton(@src(), options.cancel_label orelse i18n.t().common.cancel, options.cancel_enabled, false, false, width);
    const save = formButton(@src(), options.save_label orelse i18n.t().common.save, options.save_enabled, true, true, width);
    return if (cancel) .cancel else if (save) .save else .none;
}

pub fn formButton(src: std.builtin.SourceLocation, name: []const u8, enabled: bool, primary: bool, right: bool, width: f32) bool {
    return button(src, name, .{ .enabled = enabled, .primary = primary, .gravity_x = if (right) 1 else 0, .placement = .footer, .standalone = true, .min_width = width });
}

pub fn title(src: std.builtin.SourceLocation, name: []const u8) void {
    dvui.labelNoFmt(src, name, .{ .ellipsize = true }, .{
        .font = theme.titleFont(),
        .expand = .horizontal,
        .max_size_content = .width(0),
        .background = false,
        .padding = R.all(0),
        .margin = R.all(0),
    });
}

pub fn hint(src: std.builtin.SourceLocation, value: []const u8) void {
    textBlock(src, value, .{ .font = theme.captionFont(), .color_text = .{ .color = theme.colors.muted } });
}

pub fn fieldLabel(src: std.builtin.SourceLocation, name: []const u8) void {
    fieldLabelStyled(src, name, false);
}

fn fieldLabelStyled(src: std.builtin.SourceLocation, name: []const u8, prominent: bool) void {
    textBlock(src, name, .{ .font = if (prominent) theme.headingFont() else null, .margin = .{ .h = theme.spacing.field_label_gap } });
}

pub const ButtonOptions = struct {
    enabled: bool = true,
    primary: bool = false,
    destructive: bool = false,
    icon: ?[]const u8 = null,
    gravity_x: f32 = 0,
    tag: ?[]const u8 = null,
    placement: enum { inline_action, footer } = .inline_action,
    expand: bool = false,
    /// Use panel-strength fills when the control sits directly on the wallpaper.
    standalone: bool = false,
    rect_out: ?*?dvui.Rect.Physical = null,
    min_width: f32 = theme.sizing.button_min_width,
    tooltip: ?[]const u8 = null,
    rect: ?dvui.Rect = null,
    label_alignment: f32 = 0.5,
};

pub fn buttonState(control: *dvui.ButtonWidget, enabled: bool, material: bool) void {
    buttonEvents(control, enabled);
    theme.buttonBackground(control, .{ .material = material });
}

pub fn buttonEvents(control: *dvui.ButtonWidget, enabled: bool) void {
    if (control.data().accesskit_node()) |node| {
        if (!enabled) {
            dvui.AccessKit.nodeSetDisabled(node);
            dvui.AccessKit.nodeRemoveAction(node, .click);
            dvui.AccessKit.nodeRemoveAction(node, .focus);
        }
    }
    if (enabled) control.processEvents() else control.processHover();
}

fn buttonSurfaceFills(standalone: bool, enabled: bool) dvui.Options {
    if (standalone) return .{
        .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_fill_hover = .{ .color = theme.panelColor(if (enabled) theme.colors.selected_surface else theme.colors.surface) },
        .color_fill_press = .{ .color = theme.panelColor(if (enabled) theme.colors.pressed_surface else theme.colors.surface) },
    };
    if (!enabled) return .{
        .color_fill = .{ .color = theme.colors.surface },
        .color_fill_hover = .{ .color = theme.colors.surface },
        .color_fill_press = .{ .color = theme.colors.surface },
    };
    return .{};
}

pub fn button(src: std.builtin.SourceLocation, name: []const u8, options: ButtonOptions) bool {
    var control: dvui.ButtonWidget = undefined;
    const font = theme.bodyFont();
    const line_height = @max(font.lineHeight(), font.textSize(name).h);
    const geometry = theme.controlGeometry(line_height, theme.sizing.control_height, options.min_width, theme.sizing.control_padding_x, theme.sizing.control_border);
    const highlighted = options.primary and options.enabled;
    const material = options.standalone and !highlighted;
    control.init(src, .{ .grayed = !options.enabled, .draw_focus = options.enabled }, theme.controlOptions(line_height).override(buttonSurfaceFills(material, options.enabled)).override(.{
        .tag = options.tag,
        .rect = options.rect,
        .label = .{ .text = options.tooltip orelse name },
        .gravity_x = options.gravity_x,
        .expand = if (options.expand) .horizontal else .none,
        .min_size_content = geometry.content,
        .padding = geometry.padding,
        .margin = if (options.placement == .footer) R.all(0) else .{ .w = theme.spacing.action_gap, .h = theme.spacing.action_gap },
        .corners = .all(theme.controlRadius()),
        .style = if (highlighted) .highlight else .control,
        .color_border = if (options.destructive) .{ .color = style.colors.danger } else null,
        .tab_index = if (options.enabled) null else 0,
    }));
    defer control.deinit();
    buttonState(&control, options.enabled, material);
    {
        const row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_x = options.label_alignment, .gravity_y = 0.5, .padding = R.all(0), .margin = R.all(0), .background = false });
        defer row.deinit();
        if (options.icon) |asset| fixedIcon(@src(), name, asset, theme.sizing.icon, control.style().override(.{ .margin = .{ .w = theme.spacing.row_gap } }));
        dvui.labelNoFmt(@src(), name, .{ .align_y = 0.5 }, control.style().override(.{ .color_text = if (!options.enabled) .{ .color = theme.colors.muted } else null, .background = false, .padding = R.all(0), .margin = R.all(0), .gravity_y = 0.5 }));
    }
    if (options.rect_out) |out| out.* = control.data().borderRectScale().r;
    if (options.tooltip) |value| tooltip(src, control.data().id, control.data().borderRectScale().r, value);
    return options.enabled and control.clicked();
}

pub const TabOptions = struct {
    tag: ?[]const u8 = null,
    id_extra: usize = 0,
    selected: bool = false,
    enabled: bool = true,
    expand: bool = false,
    height: f32 = theme.sizing.control_height,
    min_width: f32 = 0,
    padding_x: f32 = theme.sizing.control_padding_x,
    margin: R = R.all(0),
    center_label: bool = false,
};

/// Selectable panel-surface tab/filter button shared across views and wizards.
pub fn tabButton(src: std.builtin.SourceLocation, name: []const u8, options: TabOptions) bool {
    var control: dvui.ButtonWidget = undefined;
    const font = theme.bodyFont();
    const line_height = @max(font.lineHeight(), font.textSize(name).h);
    const geometry = theme.controlGeometry(line_height, options.height, options.min_width, options.padding_x, theme.sizing.control_border);
    const highlighted = options.selected and options.enabled;
    control.init(src, .{ .grayed = !options.enabled, .draw_focus = options.enabled }, theme.panelButtonOptions(theme.controlOptions(line_height).override(.{
        .id_extra = options.id_extra,
        .tag = options.tag,
        .label = .{ .text = name },
        .expand = if (options.expand) .horizontal else .none,
        .min_size_content = geometry.content,
        .padding = geometry.padding,
        .margin = options.margin,
        .style = if (highlighted) .highlight else .control,
        .color_fill_hover = if (!options.enabled) .{ .color = theme.colors.surface } else null,
        .color_fill_press = if (!options.enabled) .{ .color = theme.colors.surface } else null,
        .tab_index = if (options.enabled) null else 0,
    }), highlighted));
    defer control.deinit();
    buttonState(&control, options.enabled, !highlighted);
    if (control.data().accesskit_node()) |node| dvui.AccessKit.nodeSetSelected(node, options.selected);
    dvui.labelNoFmt(@src(), name, .{ .align_y = 0.5 }, control.style().override(.{
        .id_extra = options.id_extra,
        .font = font,
        .gravity_x = if (options.center_label) 0.5 else 0,
        .gravity_y = 0.5,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    }));
    return options.enabled and control.clicked();
}

pub const IconVariant = enum { outlined, ghost };

pub const IconOptions = struct {
    variant: IconVariant = .outlined,
    enabled: bool = true,
    selected: bool = false,
    destructive: bool = false,
    standalone: bool = false,
    id_extra: usize = 0,
    tag: ?[]const u8 = null,
    /// Explicit outer size for compact actions; a supplied rect takes precedence.
    size: ?f32 = null,
    rect: ?dvui.Rect = null,
};

/// Optical horizontal nudge for asymmetric icons whose visual mass sits off-center.
fn iconOpticalShiftX(asset: []const u8, size: f32) f32 {
    const cw: []const u8 = dvui.entypo.cw;
    if (asset.ptr == cw.ptr and asset.len == cw.len) return size * 0.08;
    return 0;
}

pub fn iconButton(src: std.builtin.SourceLocation, name: []const u8, asset: []const u8, options: IconOptions) bool {
    var control: dvui.ButtonWidget = undefined;
    const default_side: f32 = if (options.variant == .ghost) 28 else theme.sizing.icon_button;
    const side = if (options.rect) |rect| @min(rect.w, rect.h) else (options.size orelse default_side);
    if (options.variant == .ghost) {
        const icon_size: f32 = @min(14.0, @max(10.0, side * 0.5));
        const shift_x = iconOpticalShiftX(asset, icon_size);
        control.init(src, .{ .grayed = !options.enabled, .draw_focus = options.enabled }, .{
            .id_extra = options.id_extra,
            .tag = options.tag,
            .label = .{ .text = name },
            .rect = options.rect,
            .gravity_y = if (options.rect != null) null else 0.5,
            .min_size_content = dvui.Size.all(side),
            .max_size_content = .size(dvui.Size.all(side)),
            .padding = if (shift_x > 0) .{ .x = shift_x } else if (shift_x < 0) .{ .w = -shift_x } else R.all(0),
            .margin = if (options.rect != null) R.all(0) else .{ .x = 2 },
            .border = R.all(0),
            .corners = .all(side / 2.0),
            .background = true,
            .color_fill = .{ .color = style.colors.transparent },
            .color_fill_hover = .{ .color = if (options.enabled) theme.colors.selected_surface else style.colors.transparent },
            .color_fill_press = .{ .color = if (options.enabled) theme.colors.pressed_surface else style.colors.transparent },
            .tab_index = if (options.enabled) null else 0,
        });
        buttonState(&control, options.enabled, false);
        const icon_color: dvui.Color = if (!options.enabled)
            theme.colors.muted
        else if (options.destructive)
            style.colors.danger
        else if (options.selected)
            theme.colors.accent
        else if (control.hovered() or control.pressed())
            theme.colors.foreground
        else
            theme.colors.muted;
        fixedIcon(@src(), name, asset, icon_size, .{
            .gravity_x = 0.5,
            .gravity_y = 0.5,
            .color_text = .{ .color = icon_color },
        });
        const clicked = options.enabled and control.clicked();
        const id = control.data().id;
        const rect = control.data().borderRectScale().r;
        control.deinit();
        tooltip(src, id, rect, name);
        return clicked;
    }
    const geometry = theme.controlGeometry(theme.sizing.icon, side, side, @max(0, (side - 2 * theme.sizing.control_border - theme.sizing.icon) / 2), theme.sizing.control_border);
    var padding = geometry.padding;
    const shift_x = iconOpticalShiftX(asset, theme.sizing.icon);
    if (shift_x > 0) {
        const delta = @min(padding.w, shift_x);
        padding.x += delta;
        padding.w -= delta;
    } else if (shift_x < 0) {
        const delta = @min(padding.x, -shift_x);
        padding.x -= delta;
        padding.w += delta;
    }
    control.init(src, .{ .grayed = !options.enabled, .draw_focus = options.enabled }, theme.controlOptions(theme.sizing.icon).override(buttonSurfaceFills(options.standalone, options.enabled)).override(.{
        .id_extra = options.id_extra,
        .tag = options.tag,
        .label = .{ .text = name },
        .rect = options.rect,
        .min_size_content = geometry.content,
        .padding = padding,
        .margin = if (options.rect != null) R.all(0) else .{ .w = theme.sizing.sidebar_action_gap },
        .corners = .all(theme.controlRadius()),
        .color_border = if (options.destructive) .{ .color = style.colors.danger } else null,
        .color_text = if (!options.enabled) .{ .color = theme.colors.muted } else if (options.destructive) .{ .color = style.colors.danger } else if (options.selected) .{ .color = theme.colors.accent } else null,
        .tab_index = if (options.enabled) null else 0,
    }));
    buttonState(&control, options.enabled, options.standalone);
    fixedIcon(@src(), name, asset, theme.sizing.icon, control.style().override(.{ .gravity_x = 0.5 }));
    const clicked = options.enabled and control.clicked();
    const id = control.data().id;
    const rect = control.data().borderRectScale().r;
    control.deinit();
    tooltip(src, id, rect, name);
    return clicked;
}

/// Captures an empty TextEntryWidget's inner rect so placeholder text can be
/// drawn with a transparent background (avoiding DVUI's double-composited fill).
pub const EntryPlaceholder = struct {
    id_extra: usize,
    rect: dvui.Rect,
    font: dvui.Font,
    show: bool,

    pub fn capture(input: *dvui.TextEntryWidget, hide_when_focused: bool) EntryPlaceholder {
        const data = input.data();
        const text_rect = data.parent.data().contentRectScale().rectFromPhysical(input.textLayout.data().contentRectScale().r);
        const focused = data.id == dvui.focusedWidgetId();
        return .{
            .id_extra = @as(usize, @truncate(@backingInt(data.id))),
            .rect = text_rect,
            .font = input.textLayout.data().options.fontGet(),
            .show = input.len == 0 and (!hide_when_focused or !focused),
        };
    }

    pub fn draw(self: EntryPlaceholder, src: std.builtin.SourceLocation, placeholder: []const u8) void {
        if (!self.show or placeholder.len == 0) return;
        dvui.labelNoFmt(src, placeholder, .{ .ellipsize = true, .align_x = 0, .align_y = 0.5 }, .{
            .id_extra = self.id_extra,
            .rect = self.rect,
            .font = self.font,
            .color_text = .{ .color = theme.colors.muted },
            .background = false,
            .padding = R.all(0),
            .margin = R.all(0),
            .role = .none,
            .tab_index = 0,
        });
    }
};

pub const EntryOptions = struct {
    kind: enum { full, number } = .full,
    tag: ?[]const u8 = null,
    prominent_label: bool = false,
    /// A form container owns the gap; its final field uses zero.
    gap_after: f32 = style.spacing.field_gap,
    enabled: bool = true,
    digits_only: bool = false,
    standalone: bool = false,
};

/// Custom editors (including credentials) share these options without exposing secrets.
pub fn entryOptions(name: []const u8, options: EntryOptions) dvui.Options {
    const font = theme.bodyFont();
    const text_height = @max(font.textHeight(), font.textSize(name).h);
    const geometry = theme.textEntryGeometry(text_height, @min(theme.sizing.numeric_entry_width, dvui.parentGet().data().contentRect().w));
    return theme.controlOptions(text_height).override(.{
        .tag = options.tag,
        .label = .{ .text = name },
        .expand = if (options.kind == .full) .horizontal else .none,
        .min_size_content = .{ .w = if (options.kind == .number) geometry.content.w else 0, .h = geometry.content.h },
        .max_size_content = .width(if (options.kind == .number) geometry.content.w else 0),
        .padding = geometry.padding,
        .margin = .{ .h = options.gap_after },
        .background = false,
        .color_fill = if (options.standalone) .{ .color = theme.panelColor(theme.colors.surface) } else null,
        .color_border = .{ .color = dvui.Color.transparent },
    });
}

pub fn entry(src: std.builtin.SourceLocation, name: []const u8, buffer: []u8, options: EntryOptions) bool {
    var control: dvui.TextEntryWidget = undefined;
    control.init(src, .{ .text = .{ .buffer = buffer } }, entryOptions(name, options).override(.{
        .tab_index = if (options.enabled) null else 0,
        .color_text = if (options.enabled) null else .{ .color = style.colors.muted },
    }));
    if (options.enabled) {
        control.processEvents();
        if (options.digits_only) control.filterIn("0123456789");
    } else if (control.data().accesskit_node()) |node| dvui.AccessKit.nodeSetDisabled(node);
    theme.drawEntry(&control, options.standalone);
    if (@import("builtin").is_test) {
        if (options.tag) |name_tag| {
            const arena = dvui.currentWindow().arena();
            const border_tag = std.fmt.allocPrint(arena, "{s}-border", .{name_tag}) catch name_tag;
            dvui.tag(border_tag, .{ .id = control.data().id, .rect = control.data().borderRectScale().r, .visible = control.data().visible() });
            const caret_tag = std.fmt.allocPrint(arena, "{s}-caret", .{name_tag}) catch name_tag;
            dvui.tag(caret_tag, .{ .id = control.textLayout.data().id, .rect = control.textLayout.screenRectScale(control.textLayout.cursor_rect).r, .visible = control.data().visible() });
        }
    }
    const changed = options.enabled and control.text_changed;
    theme.deinitEntry(&control);
    return changed;
}

pub fn field(src: std.builtin.SourceLocation, name: []const u8, buffer: []u8, options: EntryOptions) bool {
    const group = dvui.box(src, .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .background = false, .padding = R.all(0), .margin = R.all(0) });
    defer group.deinit();
    fieldLabelStyled(@src(), name, options.prominent_label);
    return entry(@src(), name, buffer, options);
}

fn dropdownOptions(name: []const u8, entries: []const []const u8) dvui.Options {
    const font = theme.bodyFont();
    var line_height = @max(font.lineHeight(), font.textSize(name).h);
    for (entries) |label| line_height = @max(line_height, font.textSize(label).h);
    // DVUI puts borders and padding on the inner menu item; the wrapper needs
    // the full outer minimum so expanding the item really allocates 48.
    return theme.controlOptions(line_height).override(.{
        .label = .{ .text = name },
        .expand = .horizontal,
        .max_size_content = .width(0),
        .margin = .{ .h = theme.spacing.field_gap },
    });
}

pub const DropdownResult = struct {
    changed: bool = false,
    id: dvui.Id,
    rect: dvui.Rect.Physical,
    visible: bool,
};

const DropdownPopupState = struct {
    open: bool = false,
    opened_frame: bool = false,
    popup_rect: dvui.Rect.Physical = .{},
    scroll: dvui.ScrollInfo = .{},
};

const DropdownPlacement = struct {
    rect: R,
    visible_items_h: f32,
    needs_scroll: bool,
};

pub const dropdown_menu_padding: f32 = 6;
pub const dropdown_item_height: f32 = 38;

fn computeDropdownPlacement(trigger_rect: R, screen: R, entry_count: usize, max_label_w: f32) DropdownPlacement {
    const margin: f32 = 8;
    const pad: f32 = dropdown_menu_padding;
    const border: f32 = 1;
    const item_h: f32 = dropdown_item_height;
    const max_popup_h: f32 = 320;
    const chrome_h: f32 = pad * 2 + border * 2;
    const raw_items_h: f32 = @as(f32, @floatFromInt(@max(@as(usize, 1), entry_count))) * item_h;
    const desired_h: f32 = @max(trigger_rect.h, @min(max_popup_h, raw_items_h) + chrome_h);

    const screen_top = screen.y + margin;
    const screen_bottom = @max(screen_top, screen.y + screen.h - margin);
    const trigger_top = trigger_rect.y;
    const trigger_bottom = trigger_rect.y + trigger_rect.h;
    const space_down: f32 = @max(0, screen_bottom - trigger_top);
    const space_up: f32 = @max(0, trigger_bottom - screen_top);

    var popup_h: f32 = desired_h;
    var y: f32 = trigger_top;
    if (space_down >= desired_h) {
        // Open downward covering the trigger button from its top edge.
        popup_h = desired_h;
        y = trigger_top;
    } else if (space_up >= desired_h) {
        // Open upward completely covering the trigger button from its bottom edge.
        popup_h = desired_h;
        y = trigger_bottom - popup_h;
    } else if (space_up > space_down) {
        popup_h = @min(desired_h, @max(item_h + chrome_h, space_up));
        y = @max(screen_top, trigger_bottom - popup_h);
    } else {
        popup_h = @min(desired_h, @max(item_h + chrome_h, space_down));
        y = std.math.clamp(trigger_top, screen_top, @max(screen_top, screen_bottom - popup_h));
    }

    const ideal_w: f32 = @max(trigger_rect.w, max_label_w + 40);
    const max_w: f32 = @max(120, screen.w - margin * 2);
    const popup_w: f32 = @min(ideal_w, max_w);
    const x: f32 = std.math.clamp(trigger_rect.x, screen.x + margin, @max(screen.x + margin, screen.x + screen.w - margin - popup_w));
    const visible_items_h = @max(item_h, popup_h - chrome_h);
    return .{
        .rect = .{ .x = x, .y = y, .w = popup_w, .h = popup_h },
        .visible_items_h = visible_items_h,
        .needs_scroll = raw_items_h > visible_items_h + 0.5,
    };
}

pub fn dropdownMenuItemOptions(entry_label: []const u8, index: usize, is_selected: bool) dvui.Options {
    return .{
        .id_extra = index,
        .role = .menu_item,
        .label = .{ .text = entry_label },
        .expand = .horizontal,
        .min_size_content = .{ .h = dropdown_item_height },
        .max_size_content = .height(dropdown_item_height),
        .padding = .{ .x = 12, .y = 0, .w = 12, .h = 0 },
        .margin = R.all(0),
        .border = R.all(0),
        .corners = .all(theme.controlRadius()),
        .color_fill = .{ .color = if (is_selected) theme.colors.selected_surface else theme.style.colors.transparent },
        .color_fill_hover = .{ .color = theme.style.colors.pressed_surface },
    };
}

pub fn drawDropdownMenuItemContent(entry_label: []const u8, is_selected: bool, show_check: bool) void {
    if (show_check and is_selected) {
        dvui.icon(@src(), i18n.t().common.current_type, dvui.entypo.check, .{}, .{
            .gravity_x = 1,
            .gravity_y = 0.5,
            .min_size_content = .{ .w = 16, .h = 16 },
            .color_text = .{ .color = theme.colors.accent },
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
            .role = .none,
        });
    }
    dvui.labelNoFmt(@src(), entry_label, .{ .ellipsize = true, .align_y = 0.5 }, .{
        .font = theme.bodyFont(),
        .color_text = .{ .color = if (is_selected) theme.colors.selected_text else theme.colors.foreground },
        .padding = R.all(0),
        .margin = if (show_check and is_selected) .{ .w = 24 } else R.all(0),
        .gravity_y = 0.5,
        .expand = .horizontal,
        .max_size_content = .width(0),
        .background = false,
        .role = .none,
    });
}

fn drawDropdownEntry(
    entry_label: []const u8,
    index: usize,
    is_selected: bool,
) bool {
    var item_btn: dvui.ButtonWidget = undefined;
    item_btn.init(@src(), .{}, dropdownMenuItemOptions(entry_label, index, is_selected));
    item_btn.processEvents();
    theme.surface.buttonBackground(&item_btn);
    drawDropdownMenuItemContent(entry_label, is_selected, false);
    const clicked = item_btn.clicked();
    item_btn.deinit();
    return clicked;
}

fn runDropdown(src: std.builtin.SourceLocation, entries: []const []const u8, choice: dvui.DropdownChoice(usize), init_opts: dvui.DropdownInitOptions, options: dvui.Options) DropdownResult {
    const selected_idx: ?usize = switch (choice) {
        .choice => |ptr| ptr.*,
        .choice_nullable => |ptr| ptr.*,
    };
    const label: ?[]const u8 = if (selected_idx) |idx| (if (idx < entries.len) entries[idx] else null) else null;

    var btn_opts = options.override(.{ .role = .combo_box });
    if (btn_opts.min_size_content) |msc| {
        const pad = btn_opts.paddingGet();
        const brd = btn_opts.borderGet();
        const extra_h = pad.y + pad.h + brd.y + brd.h;
        if (msc.h > extra_h) {
            btn_opts.min_size_content = .{ .w = msc.w, .h = @max(theme.bodyFont().lineHeight(), msc.h - extra_h) };
        }
    }
    var control: dvui.ButtonWidget = undefined;
    control.init(src, .{}, btn_opts);
    const trigger_id = control.data().id;
    const state = dvui.dataGetPtrDefault(null, trigger_id, "_vela_dd_state", DropdownPopupState, .{});
    const trigger_phys = control.data().borderRectScale().r;
    const trigger_visible = control.data().visible();

    // Dismiss an open popup on Escape or any mouse press outside the popup and trigger.
    if (state.open and !state.opened_frame) {
        for (dvui.events()) |*event| {
            if (event.evt == .key and event.evt.key.action == .down and event.evt.key.code == .escape) {
                event.handle(@src(), control.data());
                state.open = false;
                break;
            }
            if (event.evt == .mouse and event.evt.mouse.action == .press) {
                const in_popup = !state.popup_rect.empty() and state.popup_rect.contains(event.evt.mouse.p);
                const in_trigger = trigger_phys.contains(event.evt.mouse.p);
                if (!in_popup and !in_trigger) {
                    state.open = false;
                    break;
                }
            }
        }
    }

    buttonState(&control, true, btn_opts.color_fill != null);
    const display_text = label orelse init_opts.placeholder orelse "";
    const is_placeholder = label == null;
    dvui.labelNoFmt(@src(), display_text, .{ .ellipsize = true, .align_y = 0.5 }, control.style().override(.{
        .font = theme.bodyFont(),
        .color_text = if (is_placeholder) .{ .color = theme.colors.muted } else null,
        .padding = R.all(0),
        .margin = .{ .w = 20 },
        .gravity_y = 0.5,
        .expand = .horizontal,
        .max_size_content = .width(0),
        .background = false,
        .role = .none,
    }));
    dvui.icon(@src(), "dropdown_triangle", dvui.entypo.chevron_small_down, .{}, control.style().override(.{
        .gravity_x = 1,
        .gravity_y = 0.5,
        .padding = R.all(0),
        .margin = R.all(0),
        .role = .none,
        .background = false,
    }));
    if (control.data().accesskit_node()) |node| {
        dvui.AccessKit.nodeSetExpanded(node, state.open);
    }
    const clicked = control.clicked();
    control.deinit();

    if (clicked and entries.len > 0) {
        state.open = !state.open;
        if (state.open) {
            state.opened_frame = true;
            state.scroll.viewport.y = 0;
        }
    }
    if (!trigger_visible or entries.len == 0) {
        state.open = false;
    }

    var changed = false;
    if (state.open) {
        const window_scale = dvui.windowRectScale();
        const trigger_rect: R = window_scale.rectFromPhysical(trigger_phys);
        const screen: R = .cast(dvui.windowRect());
        var max_label_w: f32 = 0;
        const body_font = theme.bodyFont();
        for (entries) |entry_label| {
            max_label_w = @max(max_label_w, body_font.textSize(entry_label).w);
        }
        const placement = computeDropdownPlacement(trigger_rect, screen, entries.len, max_label_w);
        const pad: f32 = dropdown_menu_padding;

        var floating: dvui.FloatingWidget = undefined;
        floating.init(@src(), .{}, .{
            .id_extra = @backingInt(trigger_id),
            .rect = placement.rect,
            .role = .menu,
            .border = R.all(1),
            .corners = .all(theme.controlRadius()),
            .padding = R.all(pad),
            .margin = R.all(0),
            .background = false,
            .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
            .color_border = .{ .color = theme.colors.control_outline },
        });
        defer floating.deinit();
        theme.popupBackground(floating.data());
        state.popup_rect = floating.data().borderRectScale().r;
        const content_w = floating.data().contentRect().w;

        var picked: ?usize = null;
        if (placement.needs_scroll) {
            const scroll = scrollArea(@src(), .{ .horizontal = .none, .scroll_info = &state.scroll }, .{
                .min_size_content = .{ .w = content_w, .h = placement.visible_items_h },
                .max_size_content = .size(.{ .w = content_w, .h = placement.visible_items_h }),
                .background = false,
                .padding = R.all(0),
                .margin = R.all(0),
                .border = R.all(0),
            });
            defer scroll.deinit();
            for (entries, 0..) |entry_label, i| {
                const is_selected = if (selected_idx) |idx| idx == i else false;
                if (drawDropdownEntry(entry_label, i, is_selected)) picked = i;
            }
        } else {
            const list_box = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer list_box.deinit();
            for (entries, 0..) |entry_label, i| {
                const is_selected = if (selected_idx) |idx| idx == i else false;
                if (drawDropdownEntry(entry_label, i, is_selected)) picked = i;
            }
        }

        if (picked) |i| {
            switch (choice) {
                .choice => |ptr| {
                    if (ptr.* != i) changed = true;
                    ptr.* = i;
                },
                .choice_nullable => |ptr| {
                    if (ptr.* == null or ptr.*.? != i) changed = true;
                    ptr.* = i;
                },
            }
            state.open = false;
        }
        state.opened_frame = false;
    } else {
        state.popup_rect = .{};
        state.opened_frame = false;
    }

    return .{
        .changed = changed,
        .id = trigger_id,
        .rect = trigger_phys,
        .visible = trigger_visible,
    };
}

/// Disabled dropdown trigger matching the shared dropdown geometry without opening a popup.
pub fn disabledDropdown(src: std.builtin.SourceLocation, label: []const u8, options: dvui.Options) DropdownResult {
    var btn_opts = dropdownOptions(label, &.{label}).override(options).override(.{
        .role = .combo_box,
        .tab_index = 0,
    });
    if (btn_opts.min_size_content) |msc| {
        const pad = btn_opts.paddingGet();
        const brd = btn_opts.borderGet();
        const extra_h = pad.y + pad.h + brd.y + brd.h;
        if (msc.h > extra_h) {
            btn_opts.min_size_content = .{ .w = msc.w, .h = @max(theme.bodyFont().lineHeight(), msc.h - extra_h) };
        }
    }
    var control: dvui.ButtonWidget = undefined;
    control.init(src, .{ .grayed = true, .draw_focus = false }, btn_opts);
    defer control.deinit();
    buttonState(&control, false, false);
    dvui.labelNoFmt(@src(), label, .{ .ellipsize = true, .align_y = 0.5 }, control.style().override(.{
        .font = theme.bodyFont(),
        .color_text = .{ .color = theme.colors.muted },
        .padding = R.all(0),
        .margin = .{ .w = 20 },
        .gravity_y = 0.5,
        .expand = .horizontal,
        .max_size_content = .width(0),
        .background = false,
        .role = .none,
    }));
    dvui.icon(@src(), "dropdown_triangle", dvui.entypo.chevron_small_down, .{}, control.style().override(.{
        .gravity_x = 1,
        .gravity_y = 0.5,
        .padding = R.all(0),
        .margin = R.all(0),
        .role = .none,
        .background = false,
    }));
    return .{
        .changed = false,
        .id = control.data().id,
        .rect = control.data().borderRectScale().r,
        .visible = control.data().visible(),
    };
}

/// Shared control geometry with explicit per-form tags, layout overrides, and trigger metadata.
pub fn dropdownEx(src: std.builtin.SourceLocation, name: []const u8, entries: []const []const u8, choice: dvui.DropdownChoice(usize), init_opts: dvui.DropdownInitOptions, options: dvui.Options) DropdownResult {
    return runDropdown(src, entries, choice, init_opts, dropdownOptions(name, entries).override(options));
}

/// Shared control geometry with explicit per-form tags and layout overrides.
pub fn dropdown(src: std.builtin.SourceLocation, name: []const u8, entries: []const []const u8, choice: dvui.DropdownChoice(usize), init_opts: dvui.DropdownInitOptions, options: dvui.Options) bool {
    return runDropdown(src, entries, choice, init_opts, dropdownOptions(name, entries).override(options)).changed;
}

/// Standalone dropdown rendered directly over wallpaper with panel blur backdrop.
pub fn standaloneDropdown(src: std.builtin.SourceLocation, name: []const u8, entries: []const []const u8, choice: dvui.DropdownChoice(usize), init_opts: dvui.DropdownInitOptions, options: dvui.Options) bool {
    const resolved = dropdownOptions(name, entries).override(options);
    const wrapper = dvui.box(src, .{}, .{
        .expand = resolved.expand,
        .min_size_content = resolved.min_size_content,
        .max_size_content = resolved.max_size_content,
        .gravity_x = resolved.gravity_x,
        .gravity_y = resolved.gravity_y,
        .rect = resolved.rect,
        .margin = resolved.margin,
        .padding = R.all(0),
        .border = R.all(0),
        .corners = resolved.corners orelse .all(theme.controlRadius()),
        .background = false,
    });
    defer wrapper.deinit();
    theme.controlBackdrop(wrapper.data());
    return runDropdown(@src(), entries, choice, init_opts, resolved.override(.{
        .expand = .horizontal,
        .rect = null,
        .gravity_x = null,
        .gravity_y = null,
        .margin = R.all(0),
        .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_fill_hover = .{ .color = theme.panelColor(theme.colors.selected_surface) },
        .color_fill_press = .{ .color = theme.panelColor(theme.colors.pressed_surface) },
    })).changed;
}

pub const CheckboxOptions = struct {
    tag: ?[]const u8 = null,
    id_extra: usize = 0,
    label_color: ?dvui.Color = null,
    compact: bool = false,
};

/// Semantic options keep indicator geometry and colors independent of the label.
pub fn checkboxOptions(name: []const u8, options: CheckboxOptions) dvui.Options {
    return dvui.checkbox_defaults.override(.{ .tag = options.tag, .id_extra = options.id_extra, .label = .{ .text = name }, .font = theme.bodyFont(), .padding = R.all(0), .margin = .{ .h = if (options.compact) theme.spacing.compact_field_gap else theme.spacing.field_gap } });
}

fn drawCheckbox(src: std.builtin.SourceLocation, value: *bool, name: []const u8, enabled: bool, options: CheckboxOptions) bool {
    const opts = checkboxOptions(name, options);
    const row_opts = if (enabled) opts else opts.override(.{ .expand = .horizontal, .max_size_content = .width(0), .color_text = .{ .color = theme.colors.muted }, .tab_index = 0 });
    const row = dvui.box(src, .{ .dir = .horizontal }, row_opts);
    defer row.deinit();
    var hovered = false;
    var changed = false;
    if (enabled) {
        dvui.tabIndexSet(row.data().id, row.data().options.tab_index, row.data().rectScale().r);
        changed = dvui.clicked(row.data(), .{ .hovered = &hovered });
        if (changed) value.* = !value.*;
    }
    if (row.data().accesskit_node()) |node| {
        if (enabled) {
            dvui.AccessKit.nodeAddAction(node, dvui.AccessKit.Action.focus);
            dvui.AccessKit.nodeAddAction(node, dvui.AccessKit.Action.click);
        } else dvui.AccessKit.nodeSetDisabled(node);
        dvui.AccessKit.nodeSetToggled(node, if (value.*) .ak_true else .ak_false);
    }
    const mark = dvui.spacer(@src(), .{ .min_size_content = dvui.Size.all(opts.fontGet().textHeight()), .gravity_y = 0.5 });
    if (!enabled or row.data().visible()) {
        dvui.checkmark(
            value.*,
            enabled and row.data().id == dvui.focusedWidgetId(),
            mark.borderRectScale(),
            enabled and dvui.captured(row.data().id),
            if (enabled) dvui.hoverFade(row.data().id, hovered) else 0,
            opts,
        );
    }
    _ = dvui.spacer(@src(), .{ .min_size_content = .width(dvui.checkbox_defaults.paddingGet().w) });
    dvui.labelNoFmt(@src(), name, .{}, opts.strip().override(.{
        .gravity_y = 0.5,
        .color_text = if (!enabled) .{ .color = theme.colors.muted } else if (options.label_color) |color| .{ .color = color } else null,
    }));
    return changed;
}

/// Match DVUI checkbox interaction and indicator painting, with label-only color.
pub fn checkboxStyled(src: std.builtin.SourceLocation, value: *bool, name: []const u8, options: CheckboxOptions) bool {
    return drawCheckbox(src, value, name, true, options);
}

pub fn checkbox(src: std.builtin.SourceLocation, value: *bool, name: []const u8, enabled: bool) bool {
    if (enabled) return dvui.checkbox(src, value, name, checkboxOptions(name, .{}));
    return drawCheckbox(src, value, name, false, .{});
}

pub const ToggleOptions = struct {
    enabled: bool = true,
    gap_after: f32 = style.spacing.field_gap,
};

pub fn toggle(src: std.builtin.SourceLocation, value: *bool, name: []const u8, options: ToggleOptions) bool {
    const enabled = options.enabled;
    const row = dvui.box(src, .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = R.all(0), .margin = .{ .h = options.gap_after }, .background = false });
    defer row.deinit();
    dvui.labelNoFmt(@src(), name, .{}, .{ .gravity_y = 0.5, .padding = R.all(0), .margin = R.all(0), .color_text = if (enabled) null else .{ .color = theme.colors.muted } });
    var control: dvui.ButtonWidget = undefined;
    control.init(@src(), .{ .grayed = !enabled, .draw_focus = enabled }, .{ .label = .{ .text = name }, .role = .ak_switch, .gravity_x = 1, .min_size_content = .{ .w = style.sizing.switch_width, .h = style.sizing.switch_height }, .max_size_content = .{ .w = style.sizing.switch_width, .h = style.sizing.switch_height }, .padding = R.all(0), .corners = .all(style.sizing.switch_height / 2), .border = R.all(0), .color_fill = .{ .color = if (value.*) style.colors.accent else style.colors.muted }, .tab_index = if (enabled) null else 0 });
    defer control.deinit();
    buttonState(&control, enabled, false);
    const changed = enabled and control.clicked();
    if (changed) value.* = !value.*;
    if (control.data().accesskit_node()) |node| dvui.AccessKit.nodeSetToggled(node, if (value.*) .ak_true else .ak_false);
    const knob = theme.surface.box(@src(), .{}, .{ .rect = .{ .x = if (value.*) style.sizing.switch_width - style.sizing.switch_inset - style.sizing.switch_knob else style.sizing.switch_inset, .y = style.sizing.switch_inset, .w = style.sizing.switch_knob, .h = style.sizing.switch_knob }, .padding = R.all(0), .margin = R.all(0), .background = true, .border = R.all(0), .corners = .all(style.sizing.switch_knob / 2), .color_fill = .{ .color = style.colors.foreground } });
    knob.deinit();
    return changed;
}

const scrollbar_reveal_ns: i128 = 1_200 * std.time.ns_per_ms;
const scrollbar_edge_px: f32 = 24;
const scrollbar_gutter_gap: f32 = 6;

const ScrollBarReveal = struct {
    rect: dvui.Rect.Physical = .{},
    scale: f32 = 1,
    subwindow: ?dvui.Id = null,
    last_si_ptr: usize = 0,
    last_y: f32 = 0,
    last_x: f32 = 0,
    last_active_v_ns: i128 = 0,
    last_active_h_ns: i128 = 0,
    dragging_v: bool = false,
    drag_offset_y: f32 = 0,
    target_v: bool = false,
    fade_from: f32 = 0,
    fade_to: f32 = 0,
    target_hover: bool = false,
    hover_from: f32 = 0,
    hover_to: f32 = 0,
    own_si: dvui.ScrollInfo = .{},
};

fn animLerp(id: dvui.Id, name: []const u8, from: f32, to: f32) f32 {
    const progress = if (dvui.animationGet(id, name)) |a| a.value() else 1.0;
    return from + (to - from) * progress;
}

/// Scroll area with auto-hiding overlay scrollbars: hidden at rest, revealed
/// briefly after scrolling or while the pointer approaches the scroll edge.
/// The vertical bar is drawn in the right gutter outside content cards.
pub fn scrollArea(src: std.builtin.SourceLocation, init_opts: dvui.ScrollAreaWidget.InitOpts, opts: dvui.Options) *dvui.ScrollAreaWidget {
    return scrollAreaWithGutter(src, init_opts, opts, 0);
}

pub fn scrollAreaWithGutter(src: std.builtin.SourceLocation, init_opts: dvui.ScrollAreaWidget.InitOpts, opts: dvui.Options, gutter_offset: f32) *dvui.ScrollAreaWidget {
    const parent_id = dvui.parentGet().data().id;
    const line: u32 = src.line;
    const extra: usize = opts.id_extra orelse 0;
    const state_id = parent_id.update(src.file).update(src.fn_name).update(std.mem.asBytes(&line)).update(std.mem.asBytes(&extra));
    const state = dvui.dataGetPtrDefault(null, state_id, "_vela_sb", ScrollBarReveal, .{});

    var effective = init_opts;
    if (effective.scroll_info == null) {
        if (init_opts.vertical) |mode| state.own_si.vertical = mode;
        if (init_opts.horizontal) |mode| state.own_si.horizontal = mode;
        effective.scroll_info = &state.own_si;
    }
    const si = effective.scroll_info.?;
    const si_ptr = @intFromPtr(si);
    const now = dvui.frameTimeNS();

    if (state.last_si_ptr != si_ptr) {
        state.last_si_ptr = si_ptr;
        state.last_y = si.viewport.y;
        state.last_x = si.viewport.x;
        state.dragging_v = false;
    } else {
        if (@abs(si.viewport.y - state.last_y) > 0.5) {
            state.last_y = si.viewport.y;
            state.last_active_v_ns = now;
        }
        if (@abs(si.viewport.x - state.last_x) > 0.5) {
            state.last_x = si.viewport.x;
            state.last_active_h_ns = now;
        }
    }

    const max_v = si.scrollMax(.vertical);
    const max_h = si.scrollMax(.horizontal);
    const can_v = init_opts.vertical != .none and init_opts.vertical_bar != .hide and max_v > 0.5;
    const can_h = init_opts.horizontal != .none and init_opts.horizontal_bar != .hide and max_h > 0.5;
    if (!can_v) state.dragging_v = false;

    const win_r = dvui.windowRectScale().r;
    var near_v = false;
    var near_h = false;
    if ((can_v or can_h) and !state.rect.empty()) {
        if (state.subwindow) |subwin| {
            const edge = scrollbar_edge_px * state.scale;
            const gutter_right = @min(state.rect.x + state.rect.w + (scrollbar_gutter_gap + gutter_offset + 14) * state.scale, win_r.x + win_r.w);
            for (dvui.events()) |event| {
                if (event.evt == .mouse and event.evt.mouse.action == .position and event.evt.mouse.floating_win == subwin) {
                    const p = event.evt.mouse.p;
                    if (can_v and p.y >= state.rect.y and p.y <= state.rect.y + state.rect.h and p.x >= state.rect.x + state.rect.w - 10 * state.scale and p.x <= gutter_right) {
                        near_v = true;
                    }
                    if (can_h and p.x >= state.rect.x and p.x <= state.rect.x + state.rect.w and p.y >= state.rect.y + state.rect.h - edge and p.y <= state.rect.y + state.rect.h) {
                        near_h = true;
                    }
                }
            }
        }
    }
    if (near_v or state.dragging_v) state.last_active_v_ns = now;
    if (near_h) state.last_active_h_ns = now;

    var remaining_ns: i128 = 0;
    const show_v = if (!can_v) false else if (near_v or state.dragging_v) true else blk: {
        if (state.last_active_v_ns != 0) {
            const elapsed = now - state.last_active_v_ns;
            if (elapsed >= 0 and elapsed < scrollbar_reveal_ns) {
                remaining_ns = @max(remaining_ns, scrollbar_reveal_ns - elapsed);
                break :blk true;
            }
            state.last_active_v_ns = 0;
        }
        break :blk false;
    };
    const show_h = if (!can_h) false else if (near_h) true else blk: {
        if (state.last_active_h_ns != 0) {
            const elapsed = now - state.last_active_h_ns;
            if (elapsed >= 0 and elapsed < scrollbar_reveal_ns) {
                remaining_ns = @max(remaining_ns, scrollbar_reveal_ns - elapsed);
                break :blk true;
            }
            state.last_active_h_ns = 0;
        }
        break :blk false;
    };

    if (remaining_ns > 0) {
        const micros = std.math.clamp(@divTrunc(remaining_ns, std.time.ns_per_us), 1, std.math.maxInt(i32));
        dvui.timer(state_id.update("sb-hide"), @intCast(micros));
    }

    const current_fade = animLerp(state_id, "sb-fade", state.fade_from, state.fade_to);
    if (show_v != state.target_v) {
        state.target_v = show_v;
        state.fade_from = current_fade;
        state.fade_to = if (show_v) 1.0 else 0.0;
        if (show_v) {
            dvui.animation(state_id, "sb-fade", .{ .end_time = 140_000, .easing = dvui.easing.outCubic });
        } else {
            dvui.animation(state_id, "sb-fade", .{ .end_time = 260_000, .easing = dvui.easing.outCubic });
        }
    }
    const visibility = std.math.clamp(animLerp(state_id, "sb-fade", state.fade_from, state.fade_to), 0, 1);

    const emphasized = near_v or state.dragging_v;
    const current_hover = animLerp(state_id, "sb-hover", state.hover_from, state.hover_to);
    if (emphasized != state.target_hover) {
        state.target_hover = emphasized;
        state.hover_from = current_hover;
        state.hover_to = if (emphasized) 1.0 else 0.0;
        dvui.animation(state_id, "sb-hover", .{ .end_time = 120_000, .easing = dvui.easing.outCubic });
    }
    const hover_t = std.math.clamp(animLerp(state_id, "sb-hover", state.hover_from, state.hover_to), 0, 1);

    // Vertical scrollbar is rendered by us in the right gutter so it does not cover cards.
    effective.vertical_bar = .hide;
    effective.horizontal_bar = if (init_opts.horizontal_bar == .hide) .hide else if (show_h) .auto_overlay else .hide;

    const area = dvui.scrollArea(src, effective, opts);
    const rs = area.data().rectScale();
    const subwin = dvui.subwindowCurrentId();
    state.rect = rs.r;
    state.scale = rs.s;
    state.subwindow = subwin;

    if (can_v and visibility > 0.01 and !rs.r.empty()) {
        const bar_w = (5.0 + 2.0 * hover_t) * rs.s;
        const bar_x = @min(rs.r.x + rs.r.w + (scrollbar_gutter_gap + gutter_offset) * rs.s, win_r.x + win_r.w - bar_w - 4 * rs.s);
        const track_y = rs.r.y + 2 * rs.s;
        const track_h = @max(0, rs.r.h - 4 * rs.s);
        if (track_h > 0) {
            const total_h = si.viewport.h + max_v;
            const thumb_h = @min(track_h, @max(28 * rs.s, track_h * (si.viewport.h / @max(1, total_h))));
            const travel = @max(0, track_h - thumb_h);
            var fraction = if (max_v > 0) std.math.clamp(si.viewport.y / max_v, 0, 1) else 0;
            var thumb_y = track_y + travel * fraction;
            const hit_rect: dvui.Rect.Physical = .{ .x = bar_x - 4 * rs.s, .y = track_y, .w = bar_w + 8 * rs.s, .h = track_h };
            if (hit_rect.contains(dvui.currentWindow().mouse_pt)) {
                last_scrollbar_hit_rect = hit_rect;
                last_scrollbar_hit_subwin = subwin;
                last_scrollbar_hit_ns = now;
            }

            if (show_v or state.dragging_v) {
                for (dvui.events()) |*event| {
                    if (event.evt != .mouse) continue;
                    const mouse = event.evt.mouse;
                    if (state.dragging_v and mouse.action == .release and mouse.button == .left) {
                        state.dragging_v = false;
                        if (scrollbar_drag_id != null and scrollbar_drag_id.? == state_id) scrollbar_drag_id = null;
                        state.last_active_v_ns = now;
                        event.handle(@src(), area.data());
                        continue;
                    }
                    if (mouse.floating_win != subwin and !state.dragging_v) continue;
                    if (!event.handled and mouse.action == .press and mouse.button == .left and hit_rect.contains(mouse.p)) {
                        state.dragging_v = true;
                        scrollbar_drag_id = state_id;
                        if (mouse.p.y >= thumb_y and mouse.p.y <= thumb_y + thumb_h) {
                            state.drag_offset_y = mouse.p.y - thumb_y;
                        } else {
                            state.drag_offset_y = thumb_h / 2;
                            const jumped = std.math.clamp(mouse.p.y - state.drag_offset_y, track_y, track_y + travel);
                            si.viewport.y = if (travel > 0) ((jumped - track_y) / travel) * max_v else 0;
                            state.last_y = si.viewport.y;
                        }
                        state.last_active_v_ns = now;
                        event.handle(@src(), area.data());
                    } else if (state.dragging_v and mouse.action == .position) {
                        const next_y = std.math.clamp(mouse.p.y - state.drag_offset_y, track_y, track_y + travel);
                        si.viewport.y = if (travel > 0) ((next_y - track_y) / travel) * max_v else 0;
                        state.last_y = si.viewport.y;
                        state.last_active_v_ns = now;
                    }
                }
            }
            if (!state.dragging_v and scrollbar_drag_id != null and scrollbar_drag_id.? == state_id) {
                scrollbar_drag_id = null;
            }

            fraction = if (max_v > 0) std.math.clamp(si.viewport.y / max_v, 0, 1) else 0;
            thumb_y = track_y + travel * fraction;
            const prev_clip = dvui.clipGet();
            const clip_x = @min(prev_clip.x, bar_x - 1);
            const clip_r = @max(prev_clip.x + prev_clip.w, bar_x + bar_w + 1);
            const wide_clip = win_r.intersect(.{ .x = clip_x, .y = prev_clip.y, .w = clip_r - clip_x, .h = prev_clip.h });
            dvui.clipSet(wide_clip);
            defer dvui.clipSet(prev_clip);
            const base_alpha: f32 = if (state.dragging_v) 215.0 else (130.0 + 55.0 * hover_t);
            var thumb_color = theme.colors.muted;
            thumb_color.a = @intFromFloat(@round(base_alpha * visibility));
            theme.surface.fill(.{ .r = .{ .x = bar_x, .y = thumb_y, .w = bar_w, .h = thumb_h }, .s = rs.s }, .all(bar_w / 2), .{ .color = thumb_color });
        }
    }
    return area;
}

pub fn scrollBody(src: std.builtin.SourceLocation) *dvui.ScrollAreaWidget {
    return scrollArea(src, .{ .horizontal = .none }, .{ .expand = .both, .background = false, .padding = R.all(0), .margin = R.all(0), .border = R.all(0) });
}

var scrollbar_drag_id: ?dvui.Id = null;
var last_scrollbar_hit_rect: dvui.Rect.Physical = .{};
var last_scrollbar_hit_subwin: dvui.Id = .zero;
var last_scrollbar_hit_ns: i128 = 0;

pub fn isScrollbarDragging() bool {
    return scrollbar_drag_id != null;
}

pub fn isScrollbarHit(p: dvui.Point.Physical) bool {
    if (last_scrollbar_hit_rect.empty()) return false;
    if (last_scrollbar_hit_subwin != dvui.subwindowCurrentId()) return false;
    const now = dvui.frameTimeNS();
    if (now - last_scrollbar_hit_ns > 250 * std.time.ns_per_ms) return false;
    return last_scrollbar_hit_rect.contains(p);
}

/// Content-bearing Bento panels share one surface, inset, and spacing rhythm.
pub fn bentoPanel(src: std.builtin.SourceLocation, options: dvui.Options) *dvui.BoxWidget {
    return theme.panel(src, .{}, (dvui.Options{ .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(style.spacing.panel_padding - style.sizing.control_border), .margin = .{ .h = style.spacing.group_gap }, .border = R.all(style.sizing.control_border), .corners = .all(theme.panelRadius()), .background = true, .color_fill = .{ .color = theme.panelColor(style.colors.surface) }, .color_border = .{ .color = style.colors.outline } }).override(options));
}

/// Form panels own all four visible insets, including the final field's bottom.
pub const FormPanelOptions = struct {
    tag: ?[]const u8 = null,
    compact: bool = false,
    options: dvui.Options = .{},
};

pub fn formPanel(src: std.builtin.SourceLocation, options: FormPanelOptions) *dvui.BoxWidget {
    const inset = if (options.compact) style.spacing.panel_compact_padding else style.spacing.panel_padding;
    return bentoPanel(src, (dvui.Options{ .tag = options.tag, .padding = R.all(inset - style.sizing.control_border) }).override(options.options));
}

/// Two equal fields wrap as one column without changing their font or control size.
pub const FormRow = struct {
    box: *dvui.BoxWidget,
    wide: bool,
    cell_width: f32,

    pub fn cell(self: FormRow, src: std.builtin.SourceLocation, index: usize) *dvui.BoxWidget {
        return dvui.box(src, .{}, .{
            .id_extra = index,
            .expand = if (self.wide) .none else .horizontal,
            .min_size_content = .width(if (self.wide) self.cell_width else 0),
            .max_size_content = .width(if (self.wide) self.cell_width else 0),
            .padding = R.all(0),
            .margin = if (self.wide) .{ .w = if (index == 0) style.spacing.field_gap else 0 } else .{ .h = if (index == 0) style.spacing.field_gap else 0 },
            .background = false,
        });
    }

    pub fn deinit(self: FormRow) void {
        self.box.deinit();
    }
};

pub fn formRow(src: std.builtin.SourceLocation) FormRow {
    const width = dvui.parentGet().data().contentRect().w;
    const wide = width >= style.layout.form_columns_breakpoint;
    return .{
        .box = dvui.box(src, .{ .dir = if (wide) .horizontal else .vertical }, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = R.all(0), .background = false }),
        .wide = wide,
        .cell_width = @max(0, (width - style.spacing.field_gap) / 2),
    };
}

pub fn toolbar(src: std.builtin.SourceLocation) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = R.all(0), .margin = .{ .y = theme.spacing.row_gap, .h = theme.spacing.row_gap }, .background = false });
}

pub const ContextMenuItem = struct {
    label: []const u8 = "",
    icon: ?[]const u8 = null,
    enabled: bool = true,
    destructive: bool = false,
    separator_before: bool = false,
    children: ?[]const ContextMenuItem = null,
};

pub const ContextMenuResult = struct {
    picked: ?usize = null,
    picked_child: ?usize = null,
    anchor_phys: ?dvui.Point.Physical = null,
    open: bool = false,
};

const ContextMenuGlobal = struct {
    active_id: ?dvui.Id = null,
    anchor_phys: dvui.Point.Physical = .{},
    popup_rect: dvui.Rect.Physical = .{},
    sub_popup_rect: dvui.Rect.Physical = .{},
    open_submenu: ?usize = null,
    sub_anchor_y: f32 = 0,
    scroll: dvui.ScrollInfo = .{ .horizontal = .none },
    sub_scroll: dvui.ScrollInfo = .{ .horizontal = .none },
    opened_frame: bool = false,
};

const ContextMenuEntryResult = struct {
    clicked: bool = false,
    hovered: bool = false,
    rect_phys: dvui.Rect.Physical = .{},
};

fn drawContextMenuEntry(item: ContextMenuItem, index: usize, selected: bool) ContextMenuEntryResult {
    if (item.separator_before and index > 0) {
        const sep = dvui.box(@src(), .{}, .{
            .id_extra = index * 2 + 1,
            .expand = .horizontal,
            .min_size_content = .{ .h = 1 },
            .max_size_content = .height(1),
            .padding = R.all(0),
            .margin = .{ .x = 8, .w = 8, .y = 4, .h = 4 },
            .background = true,
            .color_fill = .{ .color = theme.colors.control_outline },
        });
        sep.deinit();
    }

    const has_children = item.children != null;
    var opts = dropdownMenuItemOptions(item.label, index * 2, selected);
    if (!item.enabled) {
        opts.color_fill_hover = .{ .color = theme.style.colors.transparent };
        opts.color_fill_press = .{ .color = theme.style.colors.transparent };
    }
    var item_btn: dvui.ButtonWidget = undefined;
    item_btn.init(@src(), .{ .grayed = !item.enabled, .draw_focus = item.enabled }, opts);
    buttonEvents(&item_btn, item.enabled);
    if (item.enabled) theme.surface.buttonBackground(&item_btn);
    {
        const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer row.deinit();
        const text_color = if (!item.enabled)
            theme.colors.muted
        else if (item.destructive)
            style.colors.danger
        else
            theme.colors.foreground;
        if (has_children) {
            fixedIcon(@src(), "submenu-chevron", dvui.entypo.chevron_right, 14, .{
                .gravity_x = 1.0,
                .gravity_y = 0.5,
                .color_text = .{ .color = if (item.enabled and (selected or item_btn.hover)) theme.colors.foreground else theme.colors.muted },
                .margin = .{ .x = 8 },
                .background = false,
                .role = .none,
            });
        }
        if (item.icon) |asset| {
            fixedIcon(@src(), item.label, asset, 14, .{
                .gravity_y = 0.5,
                .color_text = .{ .color = text_color },
                .margin = .{ .w = 8 },
                .background = false,
                .role = .none,
            });
        }
        dvui.labelNoFmt(@src(), item.label, .{ .ellipsize = true, .align_y = 0.5 }, .{
            .font = theme.bodyFont(),
            .color_text = .{ .color = text_color },
            .padding = R.all(0),
            .margin = R.all(0),
            .gravity_y = 0.5,
            .expand = .horizontal,
            .max_size_content = .width(0),
            .background = false,
            .role = .none,
        });
    }
    const res: ContextMenuEntryResult = .{
        .clicked = item.enabled and item_btn.clicked(),
        .hovered = item_btn.hover,
        .rect_phys = item_btn.data().borderRectScale().r,
    };
    item_btn.deinit();
    return res;
}

const MenuMetrics = struct {
    popup_w: f32,
    popup_h: f32,
    visible_items_h: f32,
    needs_scroll: bool,
};

fn measureContextMenu(items: []const ContextMenuItem, screen: R, pad: f32, margin: f32) MenuMetrics {
    const chrome: f32 = pad * 2 + 2;
    const body_font = theme.bodyFont();
    var max_label_w: f32 = 0;
    var has_icon = false;
    var has_submenu = false;
    var sep_count: usize = 0;
    for (items, 0..) |item, i| {
        max_label_w = @max(max_label_w, body_font.textSize(item.label).w);
        if (item.icon != null) has_icon = true;
        if (item.children != null) has_submenu = true;
        if (item.separator_before and i > 0) sep_count += 1;
    }

    const extra_w: f32 = (if (has_icon) @as(f32, 56) else 34) + (if (has_submenu) @as(f32, 22) else 0);
    const ideal_w: f32 = @max(168, max_label_w + extra_w);
    const max_w: f32 = @max(140, screen.w - margin * 2);
    const popup_w: f32 = @min(ideal_w, max_w);

    const raw_items_h: f32 = @as(f32, @floatFromInt(items.len)) * dropdown_item_height + @as(f32, @floatFromInt(sep_count)) * 9.0;
    const max_popup_h: f32 = @max(dropdown_item_height + chrome, screen.h - margin * 2);
    const desired_h: f32 = raw_items_h + chrome;
    const popup_h: f32 = @min(desired_h, max_popup_h);
    const visible_items_h: f32 = @max(dropdown_item_height, popup_h - chrome);
    const needs_scroll = raw_items_h > visible_items_h + 0.5;
    return .{
        .popup_w = popup_w,
        .popup_h = popup_h,
        .visible_items_h = visible_items_h,
        .needs_scroll = needs_scroll,
    };
}

/// Attaches a right-click context menu to `target_phys` and renders the floating popup when open.
/// Supports optional 2-level submenus via `ContextMenuItem.children`.
/// Only one context menu is active globally per window; right-clicking another target switches cleanly.
pub fn contextMenuEx(
    src: std.builtin.SourceLocation,
    id_extra: usize,
    target_phys: dvui.Rect.Physical,
    items: []const ContextMenuItem,
) ContextMenuResult {
    const parent = dvui.parentGet();
    const menu_id = parent.extendId(src, id_extra);
    const global = dvui.dataGetPtrDefault(null, dvui.Id.zero, "_vela_ctx_menu", ContextMenuGlobal, .{});

    if (items.len > 0 and !target_phys.empty()) {
        for (dvui.events()) |*event| {
            if (event.handled) continue;
            if (event.evt == .mouse and event.evt.mouse.action == .press and event.evt.mouse.button == .right) {
                if (event.evt.mouse.floating_win == dvui.subwindowCurrentId() and target_phys.contains(event.evt.mouse.p)) {
                    event.handle(src, parent.data());
                    global.active_id = menu_id;
                    global.anchor_phys = event.evt.mouse.p;
                    global.popup_rect = .{};
                    global.sub_popup_rect = .{};
                    global.open_submenu = null;
                    global.scroll.viewport.y = 0;
                    global.sub_scroll.viewport.y = 0;
                    global.opened_frame = true;
                    break;
                }
            }
        }
    }

    if (global.active_id != menu_id) return .{};
    if (items.len == 0) {
        global.active_id = null;
        global.open_submenu = null;
        global.sub_popup_rect = .{};
        return .{};
    }

    if (!global.opened_frame) {
        for (dvui.events()) |*event| {
            if (event.evt == .key and event.evt.key.action == .down and event.evt.key.code == .escape) {
                event.handle(src, parent.data());
                global.active_id = null;
                global.open_submenu = null;
                global.sub_popup_rect = .{};
                return .{};
            }
            if (event.evt == .mouse and event.evt.mouse.action == .press) {
                const in_main = !global.popup_rect.empty() and global.popup_rect.contains(event.evt.mouse.p);
                const in_sub = !global.sub_popup_rect.empty() and global.sub_popup_rect.contains(event.evt.mouse.p);
                if (!in_main and !in_sub) {
                    global.active_id = null;
                    global.open_submenu = null;
                    global.sub_popup_rect = .{};
                    return .{};
                }
            }
        }
    }

    const window_scale = dvui.windowRectScale();
    const anchor = window_scale.pointFromPhysical(global.anchor_phys);
    const screen: R = .cast(dvui.windowRect());
    const pad: f32 = dropdown_menu_padding;
    const margin: f32 = 8;

    const metrics = measureContextMenu(items, screen, pad, margin);
    var x = anchor.x;
    if (x + metrics.popup_w > screen.x + screen.w - margin) x = anchor.x - metrics.popup_w;
    x = std.math.clamp(x, screen.x + margin, @max(screen.x + margin, screen.x + screen.w - margin - metrics.popup_w));

    var y = anchor.y;
    if (y + metrics.popup_h > screen.y + screen.h - margin) y = anchor.y - metrics.popup_h;
    y = std.math.clamp(y, screen.y + margin, @max(screen.y + margin, screen.y + screen.h - margin - metrics.popup_h));

    var picked: ?usize = null;
    var picked_child: ?usize = null;

    {
        var floating: dvui.FloatingWidget = undefined;
        floating.init(@src(), .{}, .{
            .id_extra = @backingInt(menu_id),
            .rect = .{ .x = x, .y = y, .w = metrics.popup_w, .h = metrics.popup_h },
            .role = .menu,
            .border = R.all(1),
            .corners = .all(theme.controlRadius()),
            .padding = R.all(pad),
            .margin = R.all(0),
            .background = false,
            .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
            .color_border = .{ .color = theme.colors.control_outline },
        });
        defer floating.deinit();
        theme.popupBackground(floating.data());
        global.popup_rect = floating.data().borderRectScale().r;
        const content_w = floating.data().contentRect().w;

        if (metrics.needs_scroll) {
            const scroll = scrollArea(@src(), .{ .horizontal = .none, .scroll_info = &global.scroll }, .{
                .min_size_content = .{ .w = content_w, .h = metrics.visible_items_h },
                .max_size_content = .size(.{ .w = content_w, .h = metrics.visible_items_h }),
                .background = false,
                .padding = R.all(0),
                .margin = R.all(0),
                .border = R.all(0),
            });
            defer scroll.deinit();
            for (items, 0..) |item, i| {
                const row_res = drawContextMenuEntry(item, i, global.open_submenu == i);
                if (item.children != null) {
                    if (item.enabled and (row_res.hovered or row_res.clicked)) {
                        if (global.open_submenu != i) global.sub_scroll.viewport.y = 0;
                        global.open_submenu = i;
                        global.sub_anchor_y = window_scale.rectFromPhysical(row_res.rect_phys).y;
                    }
                } else {
                    if (row_res.hovered) global.open_submenu = null;
                    if (row_res.clicked) picked = i;
                }
            }
        } else {
            const list_box = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer list_box.deinit();
            for (items, 0..) |item, i| {
                const row_res = drawContextMenuEntry(item, i, global.open_submenu == i);
                if (item.children != null) {
                    if (item.enabled and (row_res.hovered or row_res.clicked)) {
                        if (global.open_submenu != i) global.sub_scroll.viewport.y = 0;
                        global.open_submenu = i;
                        global.sub_anchor_y = window_scale.rectFromPhysical(row_res.rect_phys).y;
                    }
                } else {
                    if (row_res.hovered) global.open_submenu = null;
                    if (row_res.clicked) picked = i;
                }
            }
        }

        // Consume any remaining scroll-wheel events over the open main menu.
        if (!global.popup_rect.empty()) {
            for (dvui.events()) |*event| {
                if (event.handled) continue;
                if (event.evt == .mouse and (event.evt.mouse.action == .wheel_y or event.evt.mouse.action == .wheel_x)) {
                    if (global.popup_rect.contains(event.evt.mouse.p)) {
                        event.handle(src, floating.data());
                    }
                }
            }
        }
    }

    global.sub_popup_rect = .{};
    if (picked == null) {
        if (global.open_submenu) |sub_idx| {
            if (sub_idx < items.len and items[sub_idx].enabled) {
                if (items[sub_idx].children) |children| {
                    if (children.len > 0) {
                        const sub_metrics = measureContextMenu(children, screen, pad, margin);
                        var sub_x = x + metrics.popup_w + 2;
                        if (sub_x + sub_metrics.popup_w > screen.x + screen.w - margin) {
                            sub_x = x - sub_metrics.popup_w - 2;
                        }
                        sub_x = std.math.clamp(sub_x, screen.x + margin, @max(screen.x + margin, screen.x + screen.w - margin - sub_metrics.popup_w));

                        const sub_y = std.math.clamp(
                            global.sub_anchor_y - pad,
                            screen.y + margin,
                            @max(screen.y + margin, screen.y + screen.h - margin - sub_metrics.popup_h),
                        );

                        var sub_floating: dvui.FloatingWidget = undefined;
                        sub_floating.init(@src(), .{}, .{
                            .id_extra = @backingInt(menu_id) ^ 0x51a7_0001 ^ sub_idx,
                            .rect = .{ .x = sub_x, .y = sub_y, .w = sub_metrics.popup_w, .h = sub_metrics.popup_h },
                            .role = .menu,
                            .border = R.all(1),
                            .corners = .all(theme.controlRadius()),
                            .padding = R.all(pad),
                            .margin = R.all(0),
                            .background = false,
                            .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
                            .color_border = .{ .color = theme.colors.control_outline },
                        });
                        defer sub_floating.deinit();
                        theme.popupBackground(sub_floating.data());
                        global.sub_popup_rect = sub_floating.data().borderRectScale().r;
                        const sub_content_w = sub_floating.data().contentRect().w;

                        if (sub_metrics.needs_scroll) {
                            const sub_scroll = scrollArea(@src(), .{ .horizontal = .none, .scroll_info = &global.sub_scroll }, .{
                                .min_size_content = .{ .w = sub_content_w, .h = sub_metrics.visible_items_h },
                                .max_size_content = .size(.{ .w = sub_content_w, .h = sub_metrics.visible_items_h }),
                                .background = false,
                                .padding = R.all(0),
                                .margin = R.all(0),
                                .border = R.all(0),
                            });
                            defer sub_scroll.deinit();
                            for (children, 0..) |child, j| {
                                if (drawContextMenuEntry(child, j, false).clicked) {
                                    picked = sub_idx;
                                    picked_child = j;
                                }
                            }
                        } else {
                            const sub_box = dvui.box(@src(), .{ .dir = .vertical }, .{
                                .expand = .horizontal,
                                .padding = R.all(0),
                                .margin = R.all(0),
                                .background = false,
                            });
                            defer sub_box.deinit();
                            for (children, 0..) |child, j| {
                                if (drawContextMenuEntry(child, j, false).clicked) {
                                    picked = sub_idx;
                                    picked_child = j;
                                }
                            }
                        }

                        if (!global.sub_popup_rect.empty()) {
                            for (dvui.events()) |*event| {
                                if (event.handled) continue;
                                if (event.evt == .mouse and (event.evt.mouse.action == .wheel_y or event.evt.mouse.action == .wheel_x)) {
                                    if (global.sub_popup_rect.contains(event.evt.mouse.p)) {
                                        event.handle(src, sub_floating.data());
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    const saved_anchor = global.anchor_phys;
    if (picked != null) {
        global.active_id = null;
        global.open_submenu = null;
        global.sub_popup_rect = .{};
    }
    global.opened_frame = false;
    return .{
        .picked = picked,
        .picked_child = picked_child,
        .anchor_phys = saved_anchor,
        .open = global.active_id == menu_id,
    };
}

pub fn isContextMenuOpen() bool {
    const global = dvui.dataGetPtrDefault(null, dvui.Id.zero, "_vela_ctx_menu", ContextMenuGlobal, .{});
    return global.active_id != null;
}

pub fn contextMenu(
    src: std.builtin.SourceLocation,
    id_extra: usize,
    target_phys: dvui.Rect.Physical,
    items: []const ContextMenuItem,
) ?usize {
    return contextMenuEx(src, id_extra, target_phys, items).picked;
}
