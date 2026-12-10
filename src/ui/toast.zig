//! Global top-right floating toast notifications for lightweight, transient feedback.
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

    pub fn defaultDurationNs(self: Kind) i64 {
        return switch (self) {
            .info, .success => 3_500 * std.time.ns_per_ms,
            .warning => 5_000 * std.time.ns_per_ms,
            .danger => 6_000 * std.time.ns_per_ms,
        };
    }
};

pub const max_items: usize = 8;
pub const max_visible: usize = 3;
const max_message_bytes: usize = 256;
const enter_anim_us: i32 = 180_000;
const exit_anim_us: i32 = 160_000;
const max_dt_ns: i64 = 100 * std.time.ns_per_ms;

pub const Item = struct {
    id: u64 = 0,
    kind: Kind = .info,
    buf: [max_message_bytes]u8 = @splat(0),
    len: usize = 0,
    duration_ns: i64 = 0,
    remaining_ns: i64 = 0,
    entered: bool = false,
    closing: bool = false,
    hovered: bool = false,
    last_rect: dvui.Rect.Physical = .{},

    pub fn message(self: *const Item) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Queue = struct {
    items: [max_items]Item = @splat(.{}),
    len: usize = 0,
    next_id: u64 = 1,
    last_frame_ns: ?i128 = null,

    pub fn push(self: *Queue, kind: Kind, text: []const u8) void {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len == 0) return;
        const clamped = utf8Prefix(trimmed, max_message_bytes);
        const duration = kind.defaultDurationNs();

        // Deduplicate identical active toast by refreshing its countdown and moving it to the top.
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            const existing = &self.items[i];
            if (!existing.closing and existing.kind == kind and std.mem.eql(u8, existing.message(), clamped)) {
                existing.remaining_ns = duration;
                existing.duration_ns = duration;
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

        // Shift existing items down so newest toast stays at index 0.
        const keep = @min(self.len, max_items - 1);
        var j = keep;
        while (j > 0) : (j -= 1) {
            self.items[j] = self.items[j - 1];
        }
        self.len = keep + 1;

        var item: Item = .{
            .id = self.next_id,
            .kind = kind,
            .len = clamped.len,
            .duration_ns = duration,
            .remaining_ns = duration,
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
        for (self.items[0..self.len]) |*item| {
            if (item.id == id) {
                item.closing = true;
                return;
            }
        }
    }

    pub fn clear(self: *Queue) void {
        self.len = 0;
        self.last_frame_ns = null;
    }

    pub fn activeCount(self: *const Queue) usize {
        return self.len;
    }

    pub fn tick(self: *Queue, dt_ns: i64) void {
        const step = std.math.clamp(dt_ns, 0, max_dt_ns);
        const visible = @min(self.len, max_visible);
        for (self.items[0..visible]) |*item| {
            if (item.closing or item.hovered) continue;
            item.remaining_ns -= step;
            if (item.remaining_ns <= 0) {
                item.remaining_ns = 0;
                item.closing = true;
            }
        }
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

fn kindAccent(kind: Kind) dvui.Color {
    return switch (kind) {
        .info, .success => theme.colors.accent,
        .warning => theme.colors.warning,
        .danger => theme.colors.danger,
    };
}

fn kindBorder(kind: Kind) dvui.Color {
    return switch (kind) {
        .info, .success => theme.colors.outline,
        .warning => theme.colors.warning,
        .danger => theme.colors.danger,
    };
}

fn kindIcon(kind: Kind) []const u8 {
    return switch (kind) {
        .info => dvui.entypo.info_with_circle,
        .success => dvui.entypo.check,
        .warning => dvui.entypo.info_with_circle,
        .danger => dvui.entypo.cross,
    };
}

/// Renders the top-right floating toast stack, shifting left to avoid an open drawer.
pub fn draw(right_inset: f32) void {
    if (builtin.is_test) return;

    const queue = current();
    if (queue.len == 0) {
        queue.last_frame_ns = null;
        return;
    }

    const screen = dvui.windowRect();
    if (screen.w < 240 or screen.h < 200) return;

    const now = dvui.frameTimeNS();
    if (queue.last_frame_ns) |prev| {
        const delta = now - prev;
        if (delta > 0) queue.tick(@intCast(@min(delta, @as(i128, max_dt_ns))));
    }
    queue.last_frame_ns = now;

    const host_id = dvui.currentWindow().data().id.update("vela-toasts");
    const margin: f32 = theme.spacing.page_margin;
    const gap: f32 = theme.spacing.row_gap;
    const max_width: f32 = @min(@as(f32, 340), @max(@as(f32, 200), screen.w - right_inset - 2 * margin));
    const min_width: f32 = @min(@as(f32, 220), max_width);
    const pad_x: f32 = 12;
    const pad_y: f32 = 10;
    const icon_size: f32 = 14;
    const close_size: f32 = 20;
    const inner_gap: f32 = 8;
    const font = theme.bodyFont();
    const line_height = font.lineHeight();
    const radius = theme.controlRadius();

    // Update hover state from current frame pointer position events.
    var mouse_pos: ?dvui.Point.Physical = null;
    for (dvui.events()) |event| {
        if (event.evt == .mouse and event.evt.mouse.action == .position) {
            mouse_pos = event.evt.mouse.p;
        }
    }

    var cursor_y: f32 = screen.y + margin;
    var next_wake_us: ?i32 = null;
    var idx: usize = 0;
    var drawn: usize = 0;

    while (idx < queue.len and drawn < max_visible) {
        var item = &queue.items[idx];
        const anim_id = host_id.update(std.mem.asBytes(&item.id));

        if (!item.entered) {
            item.entered = true;
            dvui.animation(anim_id, "toast-enter", .{ .end_time = enter_anim_us, .easing = dvui.easing.outCubic });
        }
        const enter_t = if (dvui.animationGet(anim_id, "toast-enter")) |a| std.math.clamp(a.value(), 0, 1) else 1.0;

        var exit_t: f32 = 1.0;
        if (item.closing) {
            if (dvui.animationGet(anim_id, "toast-exit")) |a| {
                exit_t = 1.0 - std.math.clamp(a.value(), 0, 1);
            } else {
                dvui.animation(anim_id, "toast-exit", .{ .end_time = exit_anim_us, .easing = dvui.easing.outCubic });
                exit_t = 1.0;
            }
            if (exit_t <= 0.01) {
                queue.removeAt(idx);
                continue;
            }
        }

        if (mouse_pos) |p| {
            item.hovered = !item.last_rect.empty() and item.last_rect.contains(p);
        }

        const text_size = font.textSize(item.message());
        const chrome_w = pad_x * 2 + icon_size + close_size + inner_gap * 2;
        const width = std.math.clamp(text_size.w + chrome_w + 4, min_width, max_width);
        const text_avail = @max(@as(f32, 60), width - chrome_w);
        const lines: f32 = if (text_size.w > text_avail) 2 else 1;
        const height = @max(@as(f32, 38), pad_y * 2 + line_height * lines);
        const slide_x = @round(16 * (1 - enter_t));
        const x = @max(screen.x + margin, screen.x + screen.w - right_inset - margin - width) + slide_x;

        const prev_alpha = dvui.alpha(enter_t * exit_t);
        defer dvui.alphaSet(prev_alpha);

        var float: dvui.FloatingWidget = undefined;
        float.init(@src(), .{}, .{
            .id_extra = @as(usize, @truncate(item.id)),
            .tag = components.fmt("toast-{d}", .{item.id}),
            .rect = .{ .x = x, .y = cursor_y, .w = width, .h = height },
            .border = R.all(1),
            .corners = .all(radius),
            .padding = .{ .x = pad_x, .w = pad_x, .y = pad_y, .h = pad_y },
            .margin = R.all(0),
            .background = false,
            .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
            .color_border = .{ .color = kindBorder(item.kind) },
        });
        defer float.deinit();

        theme.floatingPanelBackground(float.data(), dvui.CornerRect.all(radius), kindBorder(item.kind), false);
        item.last_rect = float.data().borderRectScale().r;

        const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .both,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer row.deinit();

        // Close button packed on the right first so the message takes remaining width.
        var close_btn: dvui.ButtonWidget = undefined;
        close_btn.init(@src(), .{ .draw_focus = false }, .{
            .id_extra = @as(usize, @truncate(item.id)),
            .label = .{ .text = i18n.t().common.dismiss_notice },
            .gravity_x = 1,
            .gravity_y = 0.5,
            .min_size_content = .{ .w = close_size, .h = close_size },
            .max_size_content = .size(.{ .w = close_size, .h = close_size }),
            .padding = R.all(0),
            .margin = .{ .x = inner_gap },
            .border = R.all(0),
            .corners = .all(close_size / 2),
            .background = true,
            .color_fill = .{ .color = theme.style.colors.transparent },
            .color_fill_hover = .{ .color = theme.colors.selected_surface },
            .color_fill_press = .{ .color = theme.colors.pressed_surface },
        });
        close_btn.processEvents();
        theme.surface.buttonBackground(&close_btn);
        components.fixedIcon(@src(), i18n.t().common.dismiss_notice, dvui.entypo.cross, 11, .{
            .gravity_x = 0.5,
            .gravity_y = 0.5,
            .color_text = .{ .color = theme.colors.muted },
        });
        const dismissed = close_btn.clicked();
        close_btn.deinit();
        if (dismissed) item.closing = true;

        components.fixedIcon(@src(), i18n.t().common.notice_status, kindIcon(item.kind), icon_size, .{
            .gravity_y = 0.5,
            .margin = .{ .w = inner_gap },
            .color_text = .{ .color = kindAccent(item.kind) },
        });

        dvui.labelNoFmt(@src(), item.message(), .{ .ellipsize = true, .align_y = 0.5 }, .{
            .font = font,
            .color_text = .{ .color = theme.colors.foreground },
            .expand = .both,
            .max_size_content = .width(0),
            .gravity_y = 0.5,
            .background = false,
            .padding = R.all(0),
            .margin = R.all(0),
        });

        if (!item.closing and !item.hovered and item.remaining_ns > 0) {
            const rem_us: i32 = @intCast(@max(@as(i64, 16_000), @min(@divTrunc(item.remaining_ns, 1000), @as(i64, 50_000))));
            next_wake_us = if (next_wake_us) |cur| @min(cur, rem_us) else rem_us;
        }

        cursor_y += height + gap;
        drawn += 1;
        idx += 1;
    }

    if (next_wake_us) |us| {
        dvui.timer(host_id.update("toast-tick"), us);
    }
}

test "toast queue deduplicates, caps capacity, pauses on hover, and expires" {
    const testing = std.testing;
    var q: Queue = .{};
    q.info("已复制");
    try testing.expectEqual(@as(usize, 1), q.activeCount());
    const first_id = q.items[0].id;

    // Duplicate message refreshes timer without adding a second entry.
    q.tick(50 * std.time.ns_per_ms);
    q.info("已复制");
    try testing.expectEqual(@as(usize, 1), q.activeCount());
    try testing.expectEqual(first_id, q.items[0].id);
    try testing.expectEqual(Kind.info.defaultDurationNs(), q.items[0].remaining_ns);

    // Hovered item does not count down.
    q.items[0].hovered = true;
    q.tick(50 * std.time.ns_per_ms);
    try testing.expectEqual(Kind.info.defaultDurationNs(), q.items[0].remaining_ns);

    // Unhovered item expires cleanly into closing state.
    q.items[0].hovered = false;
    var step: usize = 0;
    while (step < 40) : (step += 1) q.tick(100 * std.time.ns_per_ms);
    try testing.expect(q.items[0].closing);

    // Pushing beyond max_items evicts oldest.
    q.clear();
    var i: usize = 0;
    while (i < max_items + 3) : (i += 1) {
        var buf: [16]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "msg-{d}", .{i}) catch unreachable;
        q.success(msg);
    }
    try testing.expectEqual(max_items, q.activeCount());
    try testing.expectEqualStrings("msg-10", q.items[0].message());
}
