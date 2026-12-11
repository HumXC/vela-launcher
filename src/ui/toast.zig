//! In-memory notification feed rendered inside Home workspace notification tiles.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const theme = @import("theme.zig");
const components = @import("components.zig");
const i18n = @import("i18n.zig");

const R = dvui.Rect;

pub const Kind = enum {
    info,
    success,
    warning,
    danger,
};

pub const max_items: usize = 32;
const max_message_bytes: usize = 256;

pub const Item = struct {
    id: u64 = 0,
    kind: Kind = .info,
    buf: [max_message_bytes]u8 = @splat(0),
    len: usize = 0,
    repeat_count: u32 = 1,

    pub fn message(self: *const Item) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Queue = struct {
    items: [max_items]Item = @splat(.{}),
    len: usize = 0,
    next_id: u64 = 1,

    pub fn push(self: *Queue, kind: Kind, text: []const u8) void {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len == 0) return;
        const clamped = utf8Prefix(trimmed, max_message_bytes);

        // Deduplicate identical notifications by bumping repeat count and moving to top.
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            const existing = &self.items[i];
            if (existing.kind == kind and std.mem.eql(u8, existing.message(), clamped)) {
                existing.repeat_count +|= 1;
                if (i > 0) {
                    const copy = existing.*;
                    var j = i;
                    while (j > 0) : (j -= 1) {
                        self.items[j] = self.items[j - 1];
                    }
                    self.items[0] = copy;
                }
                return;
            }
        }

        // Shift existing items down so newest notification stays at index 0.
        const keep: usize = @min(self.len, max_items - 1);
        var j = keep;
        while (j > 0) : (j -= 1) {
            self.items[j] = self.items[j - 1];
        }
        self.len = keep + 1;

        var item: Item = .{
            .id = self.next_id,
            .kind = kind,
            .len = clamped.len,
            .repeat_count = 1,
        };
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;
        @memcpy(item.buf[0..clamped.len], clamped);
        self.items[0] = item;
    }

    pub fn info(self: *Queue, text: []const u8) void {
        self.push(.info, text);
    }

    pub fn success(self: *Queue, text: []const u8) void {
        self.push(.success, text);
    }

    pub fn warning(self: *Queue, text: []const u8) void {
        self.push(.warning, text);
    }

    pub fn err(self: *Queue, text: []const u8) void {
        self.push(.danger, text);
    }

    pub fn dismiss(self: *Queue, id: u64) void {
        for (self.items[0..self.len], 0..) |item, idx| {
            if (item.id == id) {
                self.removeAt(idx);
                return;
            }
        }
    }

    pub fn clear(self: *Queue) void {
        self.len = 0;
    }

    pub fn slice(self: *const Queue) []const Item {
        return self.items[0..self.len];
    }

    pub fn activeCount(self: *const Queue) usize {
        return self.len;
    }

    fn removeAt(self: *Queue, index: usize) void {
        if (index >= self.len) return;
        var i = index;
        while (i + 1 < self.len) : (i += 1) {
            self.items[i] = self.items[i + 1];
        }
        self.len -= 1;
    }
};

fn utf8Prefix(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    var end = limit;
    while (end > 0 and (text[end] & 0b1100_0000) == 0b1000_0000) : (end -= 1) {}
    return text[0..end];
}

pub fn current() *Queue {
    const id = dvui.currentWindow().data().id.update("vela-toasts");
    return dvui.dataGetPtrDefault(null, id, "_vela_toasts", Queue, .{});
}

pub fn show(kind: Kind, text: []const u8) void {
    if (builtin.is_test) return;
    current().push(kind, text);
    dvui.refresh(null, @src(), null);
}

pub fn info(text: []const u8) void {
    show(.info, text);
}

pub fn success(text: []const u8) void {
    show(.success, text);
}

pub fn warning(text: []const u8) void {
    show(.warning, text);
}

pub fn err(text: []const u8) void {
    show(.danger, text);
}

pub fn kindAccent(kind: Kind) dvui.Color {
    return switch (kind) {
        .info, .success => theme.colors.accent,
        .warning => theme.colors.warning,
        .danger => theme.colors.danger,
    };
}

pub fn kindBorder(kind: Kind) dvui.Color {
    return switch (kind) {
        .info, .success => theme.colors.outline,
        .warning => theme.colors.warning,
        .danger => theme.colors.danger,
    };
}

pub fn kindIcon(kind: Kind) []const u8 {
    return switch (kind) {
        .info => dvui.entypo.info_with_circle,
        .success => dvui.entypo.check,
        .warning => dvui.entypo.info_with_circle,
        .danger => dvui.entypo.cross,
    };
}

fn drawIconButton(src: std.builtin.SourceLocation, id_extra: usize, tip: []const u8, tag: []const u8, icon: []const u8, side: f32, icon_size: f32) bool {
    var btn: dvui.ButtonWidget = undefined;
    btn.init(src, .{ .draw_focus = false }, .{
        .id_extra = id_extra,
        .tag = tag,
        .label = .{ .text = tip },
        .gravity_x = 1,
        .gravity_y = 0.5,
        .min_size_content = dvui.Size.all(side),
        .max_size_content = .size(dvui.Size.all(side)),
        .padding = R.all(0),
        .margin = .{ .x = 4 },
        .border = R.all(0),
        .corners = .all(side / 2),
        .background = true,
        .color_fill = .{ .color = theme.style.colors.transparent },
        .color_fill_hover = .{ .color = theme.colors.selected_surface },
        .color_fill_press = .{ .color = theme.colors.pressed_surface },
    });
    btn.processEvents();
    theme.surface.buttonBackground(&btn);
    components.fixedIcon(@src(), tip, icon, icon_size, .{
        .gravity_x = 0.5,
        .gravity_y = 0.5,
        .color_text = .{ .color = if (btn.hovered() or btn.pressed()) theme.colors.foreground else theme.colors.muted },
    });
    const clicked = btn.clicked();
    const id = btn.data().id;
    const rect = btn.data().borderRectScale().r;
    btn.deinit();
    components.tooltip(src, id, rect, tip);
    return clicked;
}

/// Renders the embedded notification feed inside a Home workspace tile.
/// Returns true when the list has vertically scrollable overflow.
pub fn drawEmbeddedContent(tile_id: u32, inner_w: f32, inner_h: f32, interactive: bool) bool {
    const queue = current();
    const items = queue.slice();
    const home_t = i18n.t().home;
    const common_t = i18n.t().common;

    var clear_all = false;
    var dismiss_id: ?u64 = null;

    // Header row
    {
        const header_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = .{ .h = 6 },
            .background = false,
        });
        defer header_row.deinit();

        if (items.len > 0 and interactive) {
            if (drawIconButton(@src(), tile_id, home_t.notifications_clear_all, components.fmt("notif-tile-clear-{d}", .{tile_id}), dvui.entypo.trash, 24, 13)) {
                clear_all = true;
            }
        }

        const title_col = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer title_col.deinit();

        dvui.labelNoFmt(@src(), home_t.tile_notifications, .{ .ellipsize = true }, .{
            .font = if (inner_w >= 180) theme.headingFont() else theme.bodyFont(),
            .expand = .horizontal,
            .max_size_content = .width(0),
            .background = false,
            .padding = R.all(0),
            .margin = R.all(0),
        });
        if (inner_h >= 120) {
            const sub = if (items.len > 0)
                i18n.fmt(home_t.notifications_count, .{ .count = items.len })
            else
                home_t.notifications_empty;
            const sub_col = if (items.len > 0) kindAccent(items[0].kind) else theme.colors.muted;
            dvui.labelNoFmt(@src(), sub, .{ .ellipsize = true }, .{
                .font = theme.captionFont(),
                .expand = .horizontal,
                .max_size_content = .width(0),
                .color_text = .{ .color = sub_col },
                .background = false,
                .padding = R.all(0),
                .margin = .{ .y = 1 },
            });
        }
    }

    const divider = dvui.box(@src(), .{}, .{
        .expand = .horizontal,
        .min_size_content = .{ .h = 1 },
        .max_size_content = .height(1),
        .padding = R.all(0),
        .margin = .{ .h = 6 },
        .background = true,
        .color_fill = .{ .color = theme.colors.outline },
        .role = .none,
    });
    divider.deinit();

    const has_items = items.len > 0;
    const scrollable = blk: {
        const scroll = components.scrollArea(@src(), .{
            .vertical = if (has_items) .auto else .none,
            .horizontal = .none,
        }, .{
            .id_extra = tile_id,
            .expand = .both,
            .background = false,
            .padding = R.all(0),
            .margin = R.all(0),
            .border = R.all(0),
        });
        const si = scroll.si;
        {
            defer scroll.deinit();

            if (!has_items) {
                dvui.labelNoFmt(@src(), home_t.notifications_empty, .{ .align_x = 0.5 }, .{
                    .font = theme.captionFont(),
                    .expand = .horizontal,
                    .color_text = .{ .color = theme.colors.muted },
                    .padding = .{ .y = 16, .h = 8 },
                    .margin = R.all(0),
                    .background = false,
                });
            } else {
                for (items) |item| {
                    const card = theme.panel(@src(), .{ .dir = .horizontal }, .{
                        .id_extra = @truncate(item.id),
                        .tag = components.fmt("notif-card-{d}", .{item.id}),
                        .expand = .horizontal,
                        .max_size_content = .width(0),
                        .padding = .{ .x = 10, .w = 8, .y = 8, .h = 8 },
                        .margin = .{ .h = 6 },
                        .border = R.all(1),
                        .corners = .all(theme.controlRadius()),
                        .background = true,
                        .color_fill = .{ .color = theme.colors.surface },
                        .color_border = .{ .color = kindBorder(item.kind) },
                    });
                    defer card.deinit();

                    if (interactive) {
                        if (drawIconButton(@src(), @truncate(item.id), common_t.dismiss_notice, components.fmt("notif-dismiss-{d}", .{item.id}), dvui.entypo.cross, 20, 11)) {
                            dismiss_id = item.id;
                        }
                    }

                    if (item.repeat_count > 1) {
                        dvui.labelNoFmt(@src(), components.fmt("×{d}", .{item.repeat_count}), .{ .align_y = 0.5 }, .{
                            .font = theme.captionFont(),
                            .gravity_x = 1,
                            .gravity_y = 0.5,
                            .color_text = .{ .color = theme.colors.muted },
                            .background = false,
                            .padding = R.all(0),
                            .margin = .{ .x = 4 },
                        });
                    }

                    components.fixedIcon(@src(), common_t.notice_status, kindIcon(item.kind), 13, .{
                        .gravity_y = 0.5,
                        .margin = .{ .w = 8 },
                        .color_text = .{ .color = kindAccent(item.kind) },
                    });

                    dvui.labelNoFmt(@src(), item.message(), .{ .ellipsize = true, .align_y = 0.5 }, .{
                        .font = theme.bodyFont(),
                        .color_text = .{ .color = theme.colors.foreground },
                        .expand = .horizontal,
                        .max_size_content = .width(0),
                        .gravity_y = 0.5,
                        .background = false,
                        .padding = R.all(0),
                        .margin = R.all(0),
                    });
                }
            }
        }
        break :blk has_items and si.scrollMax(.vertical) > 0.5;
    };

    if (clear_all) {
        queue.clear();
    } else if (dismiss_id) |id| {
        queue.dismiss(id);
    }
    return scrollable;
}

test "toast queue deduplicates, caps capacity, dismisses, and clears" {
    const testing = std.testing;
    var q: Queue = .{};
    q.info("已复制");
    try testing.expectEqual(@as(usize, 1), q.activeCount());
    const first_id = q.items[0].id;
    try testing.expectEqual(@as(u32, 1), q.items[0].repeat_count);

    // Duplicate message bumps repeat_count and moves to top without adding a second entry.
    q.warning("警告");
    q.info("已复制");
    try testing.expectEqual(@as(usize, 2), q.activeCount());
    try testing.expectEqual(first_id, q.items[0].id);
    try testing.expectEqual(@as(u32, 2), q.items[0].repeat_count);

    // Dismissing removes immediately.
    q.dismiss(first_id);
    try testing.expectEqual(@as(usize, 1), q.activeCount());
    try testing.expectEqualStrings("警告", q.items[0].message());

    // Pushing beyond max_items evicts oldest.
    q.clear();
    var i: usize = 0;
    while (i < max_items + 3) : (i += 1) {
        var buf: [16]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "msg-{d}", .{i}) catch unreachable;
        q.success(msg);
    }
    try testing.expectEqual(max_items, q.activeCount());
    try testing.expectEqualStrings("msg-34", q.items[0].message());
}
