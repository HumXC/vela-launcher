//! Modal windows, modal sections, footer action layouts, and alert popups.
const std = @import("std");
const dvui = @import("dvui");
const theme = @import("../theme.zig");
const i18n = @import("../i18n.zig");
const style = @import("../style.zig");
const controls = @import("controls.zig");
const R = dvui.Rect;

const ButtonOptions = controls.ButtonOptions;
const FormAction = controls.FormAction;
const FormOptions = controls.FormOptions;
const button = controls.button;
const bentoPanel = controls.bentoPanel;
const textBlock = controls.textBlock;
const scrollBody = controls.scrollBody;
const text = controls.text;

pub const ModalActions = struct {
    box: *dvui.BoxWidget,
    count: usize,

    pub fn width(self: ModalActions) f32 {
        const requested = if (self.count == 3) style.dialogs.three_action_width else if (self.count == 1) style.dialogs.task_action_width else style.dialogs.action_width;
        return @min(requested, @max(0, (self.box.data().contentRect().w - style.dialogs.action_gap * @as(f32, @floatFromInt(self.count - 1))) / @as(f32, @floatFromInt(self.count))));
    }

    pub fn action(self: ModalActions, src: std.builtin.SourceLocation, index: usize, name: []const u8, options: ButtonOptions) bool {
        const width_value = self.width();
        const available = self.box.data().contentRect().w;
        var value = options;
        value.placement = .footer;
        value.min_width = width_value;
        value.rect = .{ .x = if (index + 1 == self.count) @max(0, available - width_value) else @as(f32, @floatFromInt(index)) * (width_value + style.dialogs.action_gap), .y = 0, .w = width_value, .h = theme.sizing.control_height };
        return button(src, name, value);
    }

    pub fn deinit(self: ModalActions) void {
        self.box.deinit();
    }
};

pub fn modalActions(src: std.builtin.SourceLocation, count: usize) ModalActions {
    std.debug.assert(count >= 1 and count <= 3);
    return .{ .count = count, .box = dvui.box(src, .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 1, .min_size_content = .height(theme.sizing.control_height), .padding = R.all(0), .margin = .{ .y = style.dialogs.footer_gap }, .background = false }) };
}

pub fn modalFormActions(src: std.builtin.SourceLocation, options: FormOptions) FormAction {
    const actions = modalActions(src, 2);
    defer actions.deinit();
    const cancel = actions.action(@src(), 0, options.cancel_label orelse i18n.t().common.cancel, .{ .enabled = options.cancel_enabled });
    const save = actions.action(@src(), 1, options.save_label orelse i18n.t().common.save, .{ .enabled = options.save_enabled, .primary = true });
    return if (cancel) .cancel else if (save) .save else .none;
}

pub const ModalSectionOptions = struct {
    tag: ?[]const u8 = null,
    min_height: f32 = 0,
    gap_after: f32 = style.spacing.card_gap,
    expand: bool = false,
};

pub fn modalSection(src: std.builtin.SourceLocation, options: ModalSectionOptions) *dvui.BoxWidget {
    return bentoPanel(src, .{
        .tag = options.tag,
        .expand = if (options.expand) .both else .horizontal,
        .min_size_content = .height(@max(0, options.min_height - 2 * style.spacing.panel_compact_padding)),
        .padding = R.all(style.spacing.panel_compact_padding - style.sizing.control_border),
        .margin = .{ .h = options.gap_after },
        .corners = .all(theme.cardRadius()),
    });
}

/// Return `current` only on the first frame it appears; resets automatically when cleared.
pub fn shouldAlert(current: ?anyerror, last_alerted: *?anyerror) ?anyerror {
    if (current) |err| {
        if (last_alerted.* == null or last_alerted.*.? != err) {
            last_alerted.* = err;
            return err;
        }
        return null;
    }
    last_alerted.* = null;
    return null;
}

pub fn alert(src: std.builtin.SourceLocation, heading: []const u8, message: []const u8) void {
    dvui.dialog(src, .{}, .{ .title = heading, .message = message, .ok_label = i18n.t().common.confirm, .displayFn = alertDisplay });
}

fn alertDisplay(id: dvui.Id) !void {
    const heading = dvui.dataGetSlice(null, id, "_title", []u8) orelse {
        dvui.dialogRemove(id);
        return;
    };
    const message = dvui.dataGetSlice(null, id, "_message", []u8) orelse {
        dvui.dialogRemove(id);
        return;
    };
    var open = true;
    const window = fixedModalPanel(@src(), heading, 280, &open, id.asUsize());
    defer window.deinit();
    modalTitle(@src(), heading, null);
    if (!open) {
        dvui.dialogRemove(id);
        return;
    }
    {
        const footer = modalActions(@src(), 1);
        defer footer.deinit();
        if (footer.action(@src(), 0, i18n.t().common.confirm, .{ .tag = "alert-confirm", .primary = true })) {
            dvui.dialogRemove(id);
            return;
        }
        if (dvui.firstFrame(window.data().id)) {
            if (dvui.tagGet("alert-confirm")) |confirm| dvui.focusWidget(confirm.id, null, null);
        }
    }
    const scroll = scrollBody(@src());
    defer scroll.deinit();
    const information = modalSection(@src(), .{ .gap_after = 0 });
    defer information.deinit();
    text(@src(), message, theme.colors.foreground);
}

pub fn modal(src: std.builtin.SourceLocation, name: []const u8, requested_height: f32) *dvui.FloatingWindowWidget {
    return modalWithClose(src, name, requested_height, null);
}

pub fn modalWithClose(src: std.builtin.SourceLocation, name: []const u8, requested_height: f32, open_flag: ?*bool) *dvui.FloatingWindowWidget {
    const window = modalPanel(src, name, requested_height, open_flag);
    modalTitle(@src(), name, null);
    return window;
}

/// A left aligned 24 px title replaces the platform window header and separator.
pub fn modalTitle(src: std.builtin.SourceLocation, name: []const u8, tag: ?[]const u8) void {
    textBlock(src, name, .{
        .tag = tag,
        .label = .{ .text = name },
        .role = .label,
        .tab_index = 0,
        .font = theme.titleFont(),
        .color_text = .{ .color = theme.colors.foreground },
        .min_size_content = .height(style.dialogs.title_height),
        .margin = .{ .h = style.dialogs.title_gap },
    });
}

/// Shared panel geometry for dialogs with custom task or focus headers.
pub fn modalPanel(src: std.builtin.SourceLocation, name: []const u8, requested_height: f32, open_flag: ?*bool) *dvui.FloatingWindowWidget {
    return fixedModalPanel(src, name, requested_height, open_flag, 0);
}

const modal_backdrop_settle_ns: i128 = 120 * std.time.ns_per_ms;

const ModalBackdropState = struct {
    initialized: bool = false,
    generation: u32 = 1,
    last_region: dvui.Rect.Physical = .{},
    last_sig: u64 = 0,
    last_move_ns: i128 = 0,
    resize_dirty: bool = false,
};

fn drawModalPanelSurface(window: *dvui.FloatingWindowWidget) void {
    const first = dvui.firstFrame(window.data().id);
    if (window.init_options.modal and !first) {
        var col = window.options.color(.text).toColor();
        col.a = window.init_options.modal_alpha orelse (if (dvui.themeGet().dark) 60 else 80);
        dvui.windowRectPixels().fill(.{}, .{ .color = .{ .color = col } });
    }

    // FloatingWindowWidget.drawBackground() initializes the internal vertical
    // BoxWidget that owns modal padding and child stacking; mirror that setup
    // here while replacing BoxWidget.drawBackground() with Vela's AA surface.
    window.layout = @as(dvui.BoxWidget, undefined);
    window.layout.?.init(@src(), .{ .dir = .vertical }, window.options.override(.{ .expand = .both, .name = "Box" }));

    const region = window.layout.?.data().borderRectScale();
    const state = dvui.dataGetPtrDefault(null, window.data().id, "_vela_modal_bg_cache", ModalBackdropState, .{});
    // FloatingWindowWidget hides its first frame by setting rect w/h to 0.
    // Don't seed last_region with that 0x0 rect, or frame 2 (the first visible
    // frame) will misdetect a resize and flash the unblurred fallback for 120ms.
    if (first or region.r.empty()) {
        state.initialized = false;
        state.resize_dirty = false;
        return;
    }

    const sig = theme.backdropSignature();
    const now = dvui.frameTimeNS();
    const moved = @abs(state.last_region.x - region.r.x) > 0.5 or
        @abs(state.last_region.y - region.r.y) > 0.5 or
        @abs(state.last_region.w - region.r.w) > 0.5 or
        @abs(state.last_region.h - region.r.h) > 0.5;

    if (!state.initialized or state.last_sig != sig) {
        state.initialized = true;
        state.generation +%= 1;
        if (state.generation == 0) state.generation = 1;
        state.last_region = region.r;
        state.last_sig = sig;
        state.resize_dirty = false;
    } else if (moved) {
        // Defer expensive GPU->CPU backdrop readback while the window is
        // actively resizing; fall back to the fast GPU wallpaper/fill path
        // until geometry settles.
        state.last_region = region.r;
        state.last_move_ns = now;
        state.resize_dirty = true;
        dvui.timer(window.data().id.update("modal-bg-settle"), @intCast(@divTrunc(modal_backdrop_settle_ns, std.time.ns_per_us)));
    } else if (state.resize_dirty) {
        const elapsed = now - state.last_move_ns;
        if (elapsed >= modal_backdrop_settle_ns) {
            state.generation +%= 1;
            if (state.generation == 0) state.generation = 1;
            state.resize_dirty = false;
        } else {
            const remaining_us = std.math.clamp(@divTrunc(modal_backdrop_settle_ns - elapsed, std.time.ns_per_us), 1, std.math.maxInt(i32));
            dvui.timer(window.data().id.update("modal-bg-settle"), @intCast(remaining_us));
        }
    }

    if (state.resize_dirty) {
        theme.floatingPanelBackground(
            window.layout.?.data(),
            window.options.cornersGet(),
            theme.colors.control_outline,
            false,
        );
    } else {
        theme.floatingPanelBackgroundCached(
            window.layout.?.data(),
            window.options.cornersGet(),
            theme.colors.control_outline,
            .{
                .id = window.data().id,
                .generation = state.generation,
                .capture_region = region.r,
            },
        );
    }
}

fn fixedModalPanel(src: std.builtin.SourceLocation, name: []const u8, requested_height: f32, open_flag: ?*bool, id_extra: usize) *dvui.FloatingWindowWidget {
    const viewport = dvui.windowRect();
    const margin = style.spacing.page_margin;
    const width = @max(0, @min(style.layout.modal_width, viewport.w - 2 * margin));
    const height = @max(0, @min(requested_height, viewport.h - 2 * margin));
    const inset = if (viewport.h < style.layout.compact_height) style.layout.compact_modal_padding else style.spacing.modal_padding;
    // InitOptions.rect is read every frame; Options.rect is only read on open.
    // Allocate in the frame arena because deinit writes back to this pointer.
    const rect = dvui.currentWindow().arena().create(R) catch @panic("OOM");
    rect.* = .{ .x = viewport.x + (viewport.w - width) / 2, .y = viewport.y + (viewport.h - height) / 2, .w = width, .h = height };
    const window = dvui.widgetAlloc(dvui.FloatingWindowWidget);
    window.init(src, .{ .rect = rect, .modal = true, .modal_alpha = 120, .open_flag = open_flag, .resize = .none, .window_avoid = .none, .stay_above_parent_window = true }, .{
        .id_extra = id_extra,
        .min_size_content = .{ .w = @max(0, width - 2 * inset), .h = @max(0, height - 2 * inset) },
        .max_size_content = .{ .w = @max(0, width - 2 * inset), .h = @max(0, height - 2 * inset) },
        .padding = R.all(@max(0, inset - 1)),
        .margin = R.all(0),
        .border = R.all(1),
        .corners = .all(theme.modalRadius()),
        .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_text = .{ .color = dvui.Color.black },
        .color_border = .{ .color = theme.colors.control_outline },
        .label = .{ .text = name },
    });
    window.processEventsBefore();
    drawModalPanelSurface(window);
    // FloatingWindow defaults to dragging on all unused panel space.
    window.dragAreaSet(.{});
    if (open_flag) |flag| {
        for (dvui.events()) |*event| {
            if (!dvui.eventMatch(event, .{ .id = window.data().id, .focus_id = dvui.focusedWidgetIdInCurrentSubwindow(), .r = window.data().rectScale().r })) continue;
            if (event.evt == .key and event.evt.key.action == .down and event.evt.key.code == .escape) {
                event.handle(@src(), window.data());
                flag.* = false;
            }
        }
    }
    return window;
}

pub const FullscreenModalOptions = struct {
    id_extra: usize = 0,
    tag: ?[]const u8 = null,
    allow_dismiss: bool = true,
};

/// Large centered overlay modal with dimmed backdrop, title bar, close button,
/// Escape key dismiss, and click-outside dismiss.
pub fn fullscreenModal(
    src: std.builtin.SourceLocation,
    name: []const u8,
    open_flag: *bool,
    options: FullscreenModalOptions,
) *dvui.FloatingWindowWidget {
    const viewport = dvui.windowRect();
    const margin: f32 = if (viewport.w < 760 or viewport.h < 480) 16 else 28;
    const width = @max(0, @min(1040, viewport.w - 2 * margin));
    const height = @max(0, @min(740, viewport.h - 2 * margin));
    const inset = if (viewport.h < style.layout.compact_height) style.layout.compact_modal_padding else style.spacing.modal_padding;
    const rect = dvui.currentWindow().arena().create(R) catch @panic("OOM");
    rect.* = .{
        .x = viewport.x + (viewport.w - width) / 2,
        .y = viewport.y + (viewport.h - height) / 2,
        .w = width,
        .h = height,
    };
    const window = dvui.widgetAlloc(dvui.FloatingWindowWidget);
    window.init(src, .{
        .rect = rect,
        .modal = true,
        .modal_alpha = 140,
        .open_flag = open_flag,
        .resize = .none,
        .window_avoid = .none,
        .stay_above_parent_window = true,
    }, .{
        .id_extra = options.id_extra,
        .tag = options.tag,
        .min_size_content = .{ .w = @max(0, width - 2 * inset), .h = @max(0, height - 2 * inset) },
        .max_size_content = .{ .w = @max(0, width - 2 * inset), .h = @max(0, height - 2 * inset) },
        .padding = R.all(@max(0, inset - 1)),
        .margin = R.all(0),
        .border = R.all(1),
        .corners = .all(theme.modalRadius()),
        .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_text = .{ .color = dvui.Color.black },
        .color_border = .{ .color = theme.colors.control_outline },
        .label = .{ .text = name },
    });
    window.processEventsBefore();
    drawModalPanelSurface(window);
    window.dragAreaSet(.{});

    const first = dvui.firstFrame(window.data().id);
    if (options.allow_dismiss) {
        const panel_phys = window.data().borderRectScale().r;
        for (dvui.events()) |*event| {
            if (event.evt == .key and event.evt.key.action == .down and event.evt.key.code == .escape) {
                if (dvui.eventMatch(event, .{ .id = window.data().id, .focus_id = dvui.focusedWidgetIdInCurrentSubwindow(), .r = panel_phys })) {
                    event.handle(@src(), window.data());
                    open_flag.* = false;
                    break;
                }
            }
            if (!first and event.evt == .mouse and event.evt.mouse.action == .press) {
                if (!panel_phys.contains(event.evt.mouse.p)) {
                    event.handle(@src(), window.data());
                    open_flag.* = false;
                    break;
                }
            }
        }
    }

    {
        const header = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .min_size_content = .height(theme.sizing.control_height),
            .padding = R.all(0),
            .margin = .{ .h = style.spacing.card_gap },
            .background = false,
        });
        defer header.deinit();
        dvui.labelNoFmt(@src(), name, .{ .ellipsize = true, .align_y = 0.5 }, .{
            .font = theme.titleFont(),
            .color_text = .{ .color = theme.colors.foreground },
            .expand = .horizontal,
            .max_size_content = .width(0),
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        if (controls.iconButton(@src(), i18n.t().common.close, dvui.entypo.cross, .{
            .standalone = true,
            .tag = "fullscreen-modal-close",
        })) {
            open_flag.* = false;
        }
    }
    return window;
}
