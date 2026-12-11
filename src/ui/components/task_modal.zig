//! Unified foreground task modal layout shared across instance, resource, modpack, and update tasks.
const std = @import("std");
const dvui = @import("dvui");
const theme = @import("../theme.zig");
const style = @import("../style.zig");
const controls = @import("controls.zig");
const modals = @import("modals.zig");
const cards = @import("cards.zig");
const R = dvui.Rect;

pub const default_height: f32 = 560;
pub const compact_height: f32 = 340;

pub const Header = struct {
    title: []const u8,
    title_color: ?dvui.Color = null,
    title_tag: ?[]const u8 = null,
    subtitle: ?[]const u8 = null,
    subtitle_tag: ?[]const u8 = null,
};

pub const SummaryOptions = struct {
    stage: []const u8,
    stage_color: ?dvui.Color = null,
    stage_tag: ?[]const u8 = null,
    right_metric: ?[]const u8 = null,
    right_metric_tag: ?[]const u8 = null,
    progress: ?f32 = null,
    progress_color: ?dvui.Color = null,
    progress_tag: ?[]const u8 = null,
    detail_left: ?[]const u8 = null,
    detail_left_tag: ?[]const u8 = null,
    detail_right: ?[]const u8 = null,
    detail_right_tag: ?[]const u8 = null,
    gap_after: f32 = style.spacing.card_gap,
    tag: ?[]const u8 = null,
};

pub const FileRowOptions = struct {
    index: usize,
    name: []const u8,
    subtitle: ?[]const u8 = null,
    status: []const u8,
    percent: f32,
    color: dvui.Color,
    row_tag: ?[]const u8 = null,
    name_tag: ?[]const u8 = null,
    progress_tag: ?[]const u8 = null,
    progress_label: ?[]const u8 = null,
};

pub const FileList = struct {
    panel: *dvui.BoxWidget,
    scroll: *dvui.ScrollAreaWidget,

    pub fn deinit(self: FileList) void {
        self.scroll.deinit();
        self.panel.deinit();
    }
};

/// Open a centered foreground task modal. When `esc_triggered` is provided, pressing Escape sets it
/// to `true` (used to move running tasks to background or dismiss finished tasks); otherwise Escape
/// is absorbed so it does not leak to the underlying page.
pub fn open(
    src: std.builtin.SourceLocation,
    title: []const u8,
    height: f32,
    modal_tag: ?[]const u8,
    esc_triggered: ?*bool,
) *dvui.FloatingWindowWidget {
    const window = modals.modalPanel(src, title, height, null);
    if (modal_tag) |tag| {
        dvui.tag(tag, .{
            .id = window.data().id,
            .rect = window.data().borderRectScale().r,
            .visible = window.data().visible(),
        });
    }
    for (dvui.events()) |*event| {
        if (!dvui.eventMatch(event, .{
            .id = window.data().id,
            .focus_id = dvui.focusedWidgetIdInCurrentSubwindow(),
            .r = window.data().rectScale().r,
        })) continue;
        if (event.evt == .key and event.evt.key.action == .down and event.evt.key.code == .escape) {
            event.handle(@src(), window.data());
            if (esc_triggered) |flag| flag.* = true;
            break;
        }
    }
    return window;
}

pub fn drawHeader(src: std.builtin.SourceLocation, header: Header) void {
    const has_subtitle = if (header.subtitle) |sub| sub.len > 0 else false;
    controls.textBlock(src, header.title, .{
        .tag = header.title_tag,
        .label = .{ .text = header.title },
        .role = .label,
        .tab_index = 0,
        .font = theme.titleFont(),
        .color_text = .{ .color = header.title_color orelse theme.colors.foreground },
        .min_size_content = .height(style.dialogs.title_height),
        .margin = .{ .h = if (has_subtitle) 4 else style.dialogs.title_gap },
    });
    if (header.subtitle) |sub| {
        if (sub.len > 0) {
            dvui.labelNoFmt(@src(), sub, .{ .ellipsize = true }, .{
                .tag = header.subtitle_tag,
                .font = theme.bodyFont(),
                .color_text = .{ .color = theme.colors.muted },
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = R.all(0),
                .margin = .{ .h = style.dialogs.title_gap },
                .background = false,
                .tab_index = 0,
            });
        }
    }
}

pub fn beginSummary(src: std.builtin.SourceLocation, opts: SummaryOptions) *dvui.BoxWidget {
    const section = modals.modalSection(src, .{
        .gap_after = opts.gap_after,
        .tag = opts.tag,
    });
    {
        const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer row.deinit();
        if (opts.right_metric) |metric| {
            if (metric.len > 0) {
                dvui.labelNoFmt(@src(), metric, .{ .ellipsize = true, .align_y = 0.5 }, .{
                    .tag = opts.right_metric_tag,
                    .font = theme.captionFont(),
                    .color_text = .{ .color = theme.colors.muted },
                    .gravity_x = 1,
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = .{ .x = 10 },
                    .background = false,
                    .tab_index = 0,
                });
            }
        }
        dvui.labelNoFmt(@src(), opts.stage, .{ .ellipsize = true, .align_y = 0.5 }, .{
            .tag = opts.stage_tag,
            .font = theme.headingFont(),
            .color_text = .{ .color = opts.stage_color orelse theme.colors.foreground },
            .expand = .horizontal,
            .max_size_content = .width(0),
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
            .tab_index = 0,
        });
    }
    if (opts.progress) |raw| {
        const pct = std.math.clamp(raw, 0.0, 1.0);
        dvui.progress(@src(), .{
            .percent = pct,
            .color = opts.progress_color orelse theme.colors.accent,
        }, .{
            .tag = opts.progress_tag,
            .expand = .horizontal,
            .min_size_content = .height(6),
            .max_size_content = .{ .w = 0, .h = 6 },
            .padding = R.all(0),
            .margin = .{ .y = 8, .h = 2 },
            .border = R.all(0),
            .corners = .all(3),
            .color_fill = .{ .color = theme.colors.inset },
            .tab_index = 0,
        });
    }
    const has_left = if (opts.detail_left) |v| v.len > 0 else false;
    const has_right = if (opts.detail_right) |v| v.len > 0 else false;
    if (has_left or has_right) {
        const detail_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = .{ .y = 6 },
            .background = false,
        });
        defer detail_row.deinit();
        if (opts.detail_right) |right| {
            if (right.len > 0) {
                dvui.labelNoFmt(@src(), right, .{ .ellipsize = true }, .{
                    .tag = opts.detail_right_tag,
                    .font = theme.captionFont(),
                    .color_text = .{ .color = theme.colors.muted },
                    .gravity_x = 1,
                    .padding = R.all(0),
                    .margin = .{ .x = 10 },
                    .background = false,
                    .tab_index = 0,
                });
            }
        }
        if (opts.detail_left) |left| {
            if (left.len > 0) {
                dvui.labelNoFmt(@src(), left, .{ .ellipsize = true }, .{
                    .tag = opts.detail_left_tag,
                    .font = theme.captionFont(),
                    .color_text = .{ .color = theme.colors.muted },
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                    .tab_index = 0,
                });
            }
        }
    }
    return section;
}

pub fn summaryNote(src: std.builtin.SourceLocation, tag: ?[]const u8, value: []const u8, color: dvui.Color) void {
    controls.textBlock(src, value, .{
        .tag = tag,
        .font = theme.captionFont(),
        .color_text = .{ .color = color },
        .margin = .{ .y = 6 },
        .tab_index = 0,
    });
}

pub fn beginFileList(src: std.builtin.SourceLocation, panel_tag: ?[]const u8, scroll_tag: ?[]const u8) FileList {
    const panel = modals.modalSection(src, .{
        .expand = true,
        .gap_after = 0,
        .tag = panel_tag,
    });
    const scroll = controls.scrollArea(@src(), .{ .horizontal = .none }, .{
        .tag = scroll_tag,
        .expand = .both,
        .max_size_content = .{ .w = 0, .h = 0 },
        .padding = R.all(0),
        .margin = R.all(0),
        .border = R.all(0),
        .background = false,
    });
    return .{ .panel = panel, .scroll = scroll };
}

pub fn fileRow(src: std.builtin.SourceLocation, opts: FileRowOptions) void {
    const row = dvui.box(src, .{ .dir = .vertical }, .{
        .id_extra = opts.index,
        .tag = opts.row_tag,
        .expand = .horizontal,
        .max_size_content = .width(0),
        .padding = R.all(0),
        .margin = .{ .y = if (opts.index == 0) 0 else 10 },
        .background = false,
    });
    defer row.deinit();

    {
        const top = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer top.deinit();
        if (opts.status.len > 0) {
            dvui.labelNoFmt(@src(), opts.status, .{ .ellipsize = true, .align_y = 0.5 }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = opts.color },
                .gravity_x = 1,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = .{ .x = 8 },
                .background = false,
                .tab_index = 0,
            });
        }
        const max_name_w = @max(0, top.data().contentRect().w - 84);
        const display_name = if (max_name_w > 0) cards.ellipsize(opts.name, theme.bodyFont(), max_name_w) else opts.name;
        dvui.labelNoFmt(@src(), display_name, .{ .ellipsize = true, .align_y = 0.5 }, .{
            .tag = opts.name_tag,
            .font = theme.bodyFont(),
            .color_text = .{ .color = theme.colors.foreground },
            .expand = .horizontal,
            .max_size_content = .width(0),
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
            .tab_index = 0,
        });
    }
    if (opts.subtitle) |sub| {
        if (sub.len > 0) {
            dvui.labelNoFmt(@src(), sub, .{ .ellipsize = true }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.muted },
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = R.all(0),
                .margin = .{ .y = 2 },
                .background = false,
                .tab_index = 0,
            });
        }
    }
    dvui.progress(@src(), .{
        .percent = std.math.clamp(opts.percent, 0.0, 1.0),
        .color = opts.color,
    }, .{
        .tag = opts.progress_tag,
        .label = if (opts.progress_label) |lbl| .{ .text = lbl } else null,
        .expand = .horizontal,
        .min_size_content = .height(style.feedback.progress_height),
        .max_size_content = .{ .w = 0, .h = style.feedback.progress_height },
        .padding = R.all(0),
        .margin = .{ .y = 5 },
        .border = R.all(0),
        .corners = .all(style.feedback.progress_height / 2.0),
        .color_fill = .{ .color = theme.colors.inset },
        .tab_index = 0,
    });
}

pub fn beginFooter(src: std.builtin.SourceLocation, count: usize) modals.ModalActions {
    return modals.modalActions(src, count);
}
