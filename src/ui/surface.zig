//! The only low-level entry point for UI surfaces. Widget options may contain
//! theme-relative corners; drawing always resolves them and applies a physical-pixel fringe.
const std = @import("std");
const dvui = @import("dvui");

pub const edge_fade: f32 = 1;

/// Composite material layers without edge masks, then apply coverage exactly once.
/// Text and child widgets are drawn after finish, at the original framebuffer scale.
pub const Material = struct {
    picture: dvui.Picture,
    region: dvui.RectScale,
    corners: dvui.CornerRect,
    previous_clip: dvui.Rect.Physical,
    previous_alpha: f32,

    pub fn start(region: dvui.RectScale, corners: dvui.CornerRect) ?Material {
        const picture = dvui.Picture.start(region.r.outsetAll(edge_fade)) orelse return null;
        const previous_alpha = dvui.alpha(1);
        dvui.alphaSet(1);
        const previous_clip = dvui.clip(picture.r);
        return .{ .picture = picture, .region = region, .corners = corners.finalize(null), .previous_clip = previous_clip, .previous_alpha = previous_alpha };
    }

    pub fn bounds(self: *const Material) dvui.RectScale {
        return .{ .r = self.picture.r, .s = self.region.s };
    }

    pub fn finish(self: *Material) void {
        self.picture.stop();
        dvui.clipSet(self.previous_clip);
        dvui.alphaSet(self.previous_alpha);
        const texture = dvui.textureFromTarget(self.picture.texture) catch {
            self.picture.texture.destroyLater();
            return;
        };
        dvui.textureDestroyLater(texture);
        // Texture snapping must not move the final mask relative to its fill/outline.
        const previous_snap = dvui.snapToPixelsSet(false);
        defer _ = dvui.snapToPixelsSet(previous_snap);
        dvui.renderTexture(texture, self.region, .{ .corners = self.corners, .fade = fringe(self.corners), .uv_rect = self.region.r }) catch {};
    }
};

fn fringe(corners: dvui.CornerRect) f32 {
    return if (corners.tl.radius() > 0 or corners.tr.radius() > 0 or corners.bl.radius() > 0 or corners.br.radius() > 0) edge_fade else 0;
}

pub fn snapPhysicalRect(r: dvui.Rect.Physical) dvui.Rect.Physical {
    const rx = @round(r.x);
    const ry = @round(r.y);
    const rx2 = @round(r.x + r.w);
    const ry2 = @round(r.y + r.h);
    return .{
        .x = rx,
        .y = ry,
        .w = @max(0, rx2 - rx),
        .h = @max(0, ry2 - ry),
    };
}

fn snapSharpStrokeWidth(width_phys: f32) f32 {
    if (width_phys <= 0) return 0;
    return @max(1.0, @round(width_phys));
}

/// Aligns an inner fill/material rect to the exact integer pixel interior of a
/// sharp-cornered (`fringe == 0`) outline so translucent fills, blurred backdrops,
/// and full-bleed tile images meet the border without sub-pixel side seams.
pub fn innerFillRect(outer_rs: dvui.RectScale, inner_rs: dvui.RectScale, corners: dvui.CornerRect, border: dvui.Rect) dvui.RectScale {
    const resolved = corners.finalize(null);
    if (fringe(resolved) > 0) return inner_rs;
    const snapped = snapPhysicalRect(outer_rs.r);
    const tx = snapSharpStrokeWidth(border.x * outer_rs.s);
    const ty = snapSharpStrokeWidth(border.y * outer_rs.s);
    const tw = snapSharpStrokeWidth(border.w * outer_rs.s);
    const th = snapSharpStrokeWidth(border.h * outer_rs.s);
    return .{
        .r = .{
            .x = snapped.x + tx,
            .y = snapped.y + ty,
            .w = @max(0, snapped.w - tx - tw),
            .h = @max(0, snapped.h - ty - th),
        },
        .s = inner_rs.s,
    };
}

pub fn insetCorners(corners_in: dvui.CornerRect, dx: f32, dy: f32) dvui.CornerRect {
    var corners = corners_in.finalize(null);
    inline for (.{ "tl", "tr", "br", "bl" }) |field| {
        const corner = &@field(corners, field);
        if (corner.rx > 0) corner.rx = @max(0, corner.rx - dx);
        if (corner.y > 0) corner.y = @max(0, corner.y - dy);
    }
    return corners;
}

pub fn fill(region: dvui.RectScale, corners: dvui.CornerRect, color: dvui.ColorOrGradient) void {
    const resolved = corners.finalize(null);
    const fade = fringe(resolved);
    const previous_snap = dvui.snapToPixels();
    defer _ = dvui.snapToPixelsSet(previous_snap);
    _ = dvui.snapToPixelsSet(false);
    const rect = if (fade > 0) region.r else snapPhysicalRect(region.r);
    rect.fill(resolved.scale(region.s, dvui.CornerRect.Physical), .{ .color = color.scale(region.s), .fade = fade });
}

pub fn renderImage(source: dvui.ImageSource, region: dvui.RectScale, options: dvui.RenderTextureOptions) !void {
    var resolved = options;
    resolved.corners = options.corners.finalize(null);
    resolved.fade = fringe(resolved.corners);
    const previous_snap = dvui.snapToPixels();
    defer _ = dvui.snapToPixelsSet(previous_snap);
    _ = dvui.snapToPixelsSet(false);
    const draw_region: dvui.RectScale = if (resolved.fade > 0) region else .{ .r = snapPhysicalRect(region.r), .s = region.s };
    try dvui.renderImage(source, draw_region, resolved);
}

const max_ring_half: usize = 48;
const ring_cache_cap: usize = 16;

const RingKey = struct {
    radius_x4: u16,
    width_x4: u16,
    color: u32,
};

const RingEntry = struct {
    used: bool = false,
    key: RingKey = .{ .radius_x4 = 0, .width_x4 = 0, .color = 0 },
    side: u32 = 0,
    pixels: [(max_ring_half * 2 + 1) * (max_ring_half * 2 + 1)]dvui.Color.PMA align(16) = undefined,
    last_use: u64 = 0,

    fn source(self: *RingEntry) dvui.ImageSource {
        const len = @as(usize, self.side) * @as(usize, self.side);
        return .{ .pixelsPMA = .{ .rgba = self.pixels[0..len], .width = self.side, .height = self.side, .interpolation = .nearest } };
    }
};

var ring_cache: [ring_cache_cap]RingEntry = @splat(.{});
var ring_clock: u64 = 0;

fn ringImageSource(radius_phys: f32, width_phys: f32, color: dvui.Color) ?struct { source: dvui.ImageSource, half: u32, side: u32 } {
    const s_float = @ceil(@max(radius_phys, width_phys));
    if (s_float < 1) return null;
    const half: u32 = @intFromFloat(s_float + 1);
    if (half > max_ring_half) return null;
    const side: u32 = half * 2 + 1;
    const r_q: u16 = @intFromFloat(@min(@as(f32, 65535), @round(radius_phys * 4)));
    const w_q: u16 = @intFromFloat(@min(@as(f32, 65535), @round(width_phys * 4)));
    const c_u32: u32 = (@as(u32, color.r) << 24) | (@as(u32, color.g) << 16) | (@as(u32, color.b) << 8) | @as(u32, color.a);
    const key: RingKey = .{ .radius_x4 = r_q, .width_x4 = w_q, .color = c_u32 };

    ring_clock +%= 1;
    var oldest_idx: usize = 0;
    var oldest_use: u64 = std.math.maxInt(u64);
    for (&ring_cache, 0..) |*entry, i| {
        if (entry.used and std.meta.eql(entry.key, key)) {
            entry.last_use = ring_clock;
            return .{ .source = entry.source(), .half = half, .side = entry.side };
        }
        if (!entry.used) {
            oldest_idx = i;
            break;
        }
        if (entry.last_use < oldest_use) {
            oldest_use = entry.last_use;
            oldest_idx = i;
        }
    }

    const slot = &ring_cache[oldest_idx];
    if (slot.used) {
        dvui.textureInvalidateCache(slot.source().hash());
    }

    slot.used = true;
    slot.key = key;
    slot.side = side;
    slot.last_use = ring_clock;

    const r_outer = radius_phys;
    const r_inner = @max(0.0, radius_phys - width_phys);
    const base_alpha = @as(f32, @floatFromInt(color.a)) / 255.0;
    var iy: u32 = 0;
    while (iy < side) : (iy += 1) {
        const ly: f32 = @as(f32, @floatFromInt(if (iy <= half) iy else side - 1 - iy)) + 0.5;
        const dy = @max(0.0, r_outer - ly);
        var ix: u32 = 0;
        while (ix < side) : (ix += 1) {
            const lx: f32 = @as(f32, @floatFromInt(if (ix <= half) ix else side - 1 - ix)) + 0.5;
            const dx = @max(0.0, r_outer - lx);
            const dist = @sqrt(dx * dx + dy * dy);
            const cov_out = std.math.clamp(r_outer - dist + 0.5, 0.0, 1.0);
            const cov_in = std.math.clamp(dist - r_inner + 0.5, 0.0, 1.0);
            const cov = std.math.clamp(cov_out + cov_in - 1.0, 0.0, 1.0);
            const alpha: u8 = @intFromFloat(@round(cov * base_alpha * 255.0));
            const a16: u16 = alpha;
            slot.pixels[@as(usize, iy) * @as(usize, side) + @as(usize, ix)] = .{
                .r = @intCast((@as(u16, color.r) * a16 + 127) / 255),
                .g = @intCast((@as(u16, color.g) * a16 + 127) / 255),
                .b = @intCast((@as(u16, color.b) * a16 + 127) / 255),
                .a = alpha,
            };
        }
    }

    return .{ .source = slot.source(), .half = half, .side = side };
}

fn drawUniformOutlineAA(r: dvui.Rect.Physical, radius_phys: f32, width_phys: f32, color: dvui.Color) bool {
    if (color.a == 0) return true;
    const rx = @round(r.x);
    const ry = @round(r.y);
    const rx2 = @round(r.x + r.w);
    const ry2 = @round(r.y + r.h);
    const rw = rx2 - rx;
    const rh = ry2 - ry;
    if (rw <= 0 or rh <= 0) return true;

    const clamped_r = @min(@min(radius_phys, rw / 2), rh / 2);
    if (clamped_r <= 0.5) {
        const edge = dvui.ColorOrGradient{ .color = color };
        const t = @min(snapSharpStrokeWidth(width_phys), @min(rw, rh) / 2);
        if (t <= 0) return true;
        const previous_snap = dvui.snapToPixelsSet(false);
        defer _ = dvui.snapToPixelsSet(previous_snap);
        (dvui.Rect.Physical{ .x = rx, .y = ry, .w = rw, .h = t }).fill(.{}, .{ .color = edge });
        (dvui.Rect.Physical{ .x = rx, .y = ry2 - t, .w = rw, .h = t }).fill(.{}, .{ .color = edge });
        if (rh > 2 * t) {
            (dvui.Rect.Physical{ .x = rx, .y = ry + t, .w = t, .h = rh - 2 * t }).fill(.{}, .{ .color = edge });
            (dvui.Rect.Physical{ .x = rx2 - t, .y = ry + t, .w = t, .h = rh - 2 * t }).fill(.{}, .{ .color = edge });
        }
        return true;
    }
    const ring = ringImageSource(clamped_r, width_phys, color) orelse return false;
    const half_f: f32 = @floatFromInt(ring.half);
    const side_f: f32 = @floatFromInt(ring.side);
    const corner_f = @min(half_f - 1.0, @floor(@min(rw, rh) / 2.0));
    if (corner_f < 1.0) return false;

    const scale: f32 = 1;
    const cu = corner_f / side_f;
    const mid = (half_f + 0.5) / side_f;
    dvui.renderImage(ring.source, .{ .r = .{ .x = rx, .y = ry, .w = corner_f, .h = corner_f }, .s = scale }, .{ .uv = .{ .x = 0, .y = 0, .w = cu, .h = cu } }) catch return false;
    dvui.renderImage(ring.source, .{ .r = .{ .x = rx2 - corner_f, .y = ry, .w = corner_f, .h = corner_f }, .s = scale }, .{ .uv = .{ .x = 1 - cu, .y = 0, .w = cu, .h = cu } }) catch return false;
    dvui.renderImage(ring.source, .{ .r = .{ .x = rx, .y = ry2 - corner_f, .w = corner_f, .h = corner_f }, .s = scale }, .{ .uv = .{ .x = 0, .y = 1 - cu, .w = cu, .h = cu } }) catch return false;
    dvui.renderImage(ring.source, .{ .r = .{ .x = rx2 - corner_f, .y = ry2 - corner_f, .w = corner_f, .h = corner_f }, .s = scale }, .{ .uv = .{ .x = 1 - cu, .y = 1 - cu, .w = cu, .h = cu } }) catch return false;

    if (rw > 2 * corner_f) {
        const edge_w = rw - 2 * corner_f;
        dvui.renderImage(ring.source, .{ .r = .{ .x = rx + corner_f, .y = ry, .w = edge_w, .h = corner_f }, .s = scale }, .{ .uv = .{ .x = mid, .y = 0, .w = 0, .h = cu } }) catch return false;
        dvui.renderImage(ring.source, .{ .r = .{ .x = rx + corner_f, .y = ry2 - corner_f, .w = edge_w, .h = corner_f }, .s = scale }, .{ .uv = .{ .x = mid, .y = 1 - cu, .w = 0, .h = cu } }) catch return false;
    }
    if (rh > 2 * corner_f) {
        const edge_h = rh - 2 * corner_f;
        dvui.renderImage(ring.source, .{ .r = .{ .x = rx, .y = ry + corner_f, .w = corner_f, .h = edge_h }, .s = scale }, .{ .uv = .{ .x = 0, .y = mid, .w = cu, .h = 0 } }) catch return false;
        dvui.renderImage(ring.source, .{ .r = .{ .x = rx2 - corner_f, .y = ry + corner_f, .w = corner_f, .h = edge_h }, .s = scale }, .{ .uv = .{ .x = 1 - cu, .y = mid, .w = cu, .h = 0 } }) catch return false;
    }
    return true;
}

pub fn outlineRect(rs: dvui.RectScale, corners_in: dvui.CornerRect, width: f32, color: dvui.ColorOrGradient) void {
    if (width <= 0) return;
    const resolved = corners_in.finalize(null);
    const previous_snap = dvui.snapToPixels();
    defer _ = dvui.snapToPixelsSet(previous_snap);
    if (fringe(resolved) > 0) _ = dvui.snapToPixelsSet(false);
    const tl = resolved.tl.radius();
    if (tl == resolved.tr.radius() and tl == resolved.br.radius() and tl == resolved.bl.radius()) {
        if (drawUniformOutlineAA(rs.r, tl * rs.s, width * rs.s, color.toColor())) return;
    }
    const corners = insetCorners(resolved, width / 2, width / 2);
    rs.r.insetAll(width * rs.s / 2).stroke(corners.scale(rs.s, dvui.CornerRect.Physical), .{ .thickness = width * rs.s, .color = color.scale(rs.s), .after = true });
}

/// A stroke shares the fill's outer contour at every width, including keyboard focus.
pub fn outline(data: *dvui.WidgetData, width: f32, color: dvui.ColorOrGradient) void {
    if (!data.visible() or width <= 0) return;
    outlineRect(data.borderRectScale(), data.options.cornersGet(), width, color);
}

/// Lightweight anti-aliased rounded container (AA fill + uniform SDF outline)
/// without triggering wallpaper backdrop blur. Prefer this over `dvui.box` for
/// solid/inset badges, switches, swatches, avatars, and inner cards.
pub fn box(src: std.builtin.SourceLocation, init_options: dvui.BoxWidget.InitOptions, options: dvui.Options) *dvui.BoxWidget {
    const widget = dvui.widgetAlloc(dvui.BoxWidget);
    widget.init(src, init_options, options);
    boxBackground(widget.data());
    return widget;
}

/// Paints a uniform-border box using Vela's AA fill and SDF outline without backdrop blur.
pub fn boxBackground(data: *dvui.WidgetData) void {
    if (!data.visible()) return;
    const border = data.options.borderGet();
    if (!(border.x == border.y and border.x == border.w and border.x == border.h)) {
        data.borderAndBackground(.{});
        return;
    }
    const border_width = border.x;
    const outer_rs = data.borderRectScale();
    const outer_corners = data.options.cornersGet();
    const fill_color = data.options.color(.fill);
    const border_color = data.options.color(.border);
    const has_bg = data.options.background orelse false;
    if (has_bg and fill_color.toColor().a > 0) {
        const inner_rs = innerFillRect(outer_rs, data.backgroundRectScale(), outer_corners, border);
        if (border_width > 0 and fill_color.toColor().a == 255) {
            fill(outer_rs, outer_corners, border_color);
            fill(inner_rs, insetCorners(outer_corners, border.x, border.y), fill_color);
            return;
        }
        fill(inner_rs, insetCorners(outer_corners, border.x, border.y), fill_color);
    }
    if (border_width > 0) outline(data, border_width, border_color);
}

/// Paints only the anti-aliased button fill (preserving native shadow/ninepatch)
/// without drawing a border or focus outline. Pair with `buttonOutline` or
/// `theme.drawCardOutline` when child content or backdrops must render under the border.
pub fn buttonFill(button: *dvui.ButtonWidget) void {
    const data = button.data();
    const border = data.options.borderGet();
    const original_border = data.options.color_border;
    data.options.color_border = .{ .color = dvui.Color.transparent };
    data.borderAndBackground(.{ .fill_color = .{ .color = dvui.Color.transparent } });
    data.options.color_border = original_border;
    if (data.options.backgroundGet()) {
        const fill_color = button.style().color_fill orelse data.options.color(.fill);
        if (fill_color.toColor().a > 0) {
            const outer_corners = data.options.cornersGet();
            const inner_rs = innerFillRect(data.borderRectScale(), data.backgroundRectScale(), outer_corners, border);
            fill(inner_rs, insetCorners(outer_corners, border.x, border.y), fill_color);
        }
    }
}

/// Keep native shadow, state fill and ninepatch handling, replacing only the contour.
/// This includes keyboard focus; callers must not add a second ButtonWidget.drawFocus
/// or a second theme.drawCardOutline (use buttonFill for deferred outlines).
/// Non-uniform borders retain native painting and focus behavior.
pub fn buttonBackground(button: *dvui.ButtonWidget) void {
    const data = button.data();
    const border = data.options.borderGet();
    if (!(border.x == border.y and border.x == border.w and border.x == border.h)) {
        button.drawBackground();
        if (!button.init_options.grayed) button.drawFocus();
        return;
    }
    buttonFill(button);
    buttonOutline(button);
}

pub fn buttonOutline(button: *dvui.ButtonWidget) void {
    const data = button.data();
    const focused = button.init_options.draw_focus and !button.init_options.grayed and button.focused();
    const border_w = data.options.borderGet().x;
    outline(data, if (focused) @max(border_w, 1) else border_w, if (focused) .{ .color = data.options.themeGet().focus } else data.options.color(.border));
}

/// Paints an anti-aliased TextEntryWidget fill (when not already painted by a
/// backdrop) and draws its text/caret. Pair with textEntryDeinit() so the SDF
/// outline paints after TextEntryWidget's inner scroll clip is popped.
pub fn textEntryDraw(entry: *dvui.TextEntryWidget, paint_fill: bool) void {
    const data = entry.data();
    const border = data.options.borderGet();
    if (paint_fill and data.visible()) {
        const fill_color = data.options.color(.fill);
        if (fill_color.toColor().a > 0) {
            const outer_corners = data.options.cornersGet();
            const inner_rs = innerFillRect(data.borderRectScale(), data.backgroundRectScale(), outer_corners, border);
            fill(inner_rs, insetCorners(outer_corners, border.x, border.y), fill_color);
        }
    }
    // Suppress spurious scroll-to-cursor from empty IME TEXT_EDITING events
    // (e.g. SDL3/Wayland re-emitting an empty edit when scrolling moves the
    // focused text input rect) so outer scroll containers do not bounce back.
    if (!entry.text_changed) {
        entry.textLayout.scroll_to_cursor_next_frame = false;
    }
    var win_theme = dvui.themeGet();
    const prev_focus = win_theme.focus;
    win_theme.focus = dvui.Color.transparent;
    dvui.currentWindow().themeSet(win_theme);
    entry.draw();
    win_theme.focus = prev_focus;
    dvui.currentWindow().themeSet(win_theme);

    if (data.id == dvui.focusedWidgetId() and data.visible()) {
        const caret_rs = entry.textLayout.screenRectScale(entry.textLayout.cursor_rect);
        if (caret_rs.r.h > 0) {
            const caret: dvui.Rect.Physical = .{
                .x = @round(caret_rs.r.x),
                .y = @round(caret_rs.r.y),
                .w = @max(caret_rs.r.w, @max(1.0, @round(1.5 * caret_rs.s))),
                .h = @round(caret_rs.r.h),
            };
            caret.fill(.{}, .{ .color = .{ .color = prev_focus } });
        }
    }
}

/// Tears down a TextEntryWidget while suppressing DVUI's native 2px outset
/// focusBorder() in deinit(), then paints our uniform 1px SDF outline strictly
/// inside the widget bounds under the restored outer clip.
pub fn textEntryDeinit(entry: *dvui.TextEntryWidget) void {
    const data = entry.data();
    const rs = data.borderRectScale();
    const corners = data.options.cornersGet();
    const border_w = data.options.borderGet().x;
    const focused = data.id == dvui.focusedWidgetId();
    var win_theme = dvui.themeGet();
    const prev_focus = win_theme.focus;
    const outline_color = if (focused) prev_focus else win_theme.border;
    const outline_w = if (focused) @max(border_w, 1) else border_w;

    win_theme.focus = dvui.Color.transparent;
    dvui.currentWindow().themeSet(win_theme);
    entry.deinit();
    win_theme.focus = prev_focus;
    dvui.currentWindow().themeSet(win_theme);

    if (outline_w > 0 and !dvui.clipGet().intersect(rs.r).empty()) {
        outlineRect(rs, corners, outline_w, .{ .color = outline_color });
    }
}

/// Native image layout/semantics with the same rounded mask policy as panel textures.
pub fn image(src: std.builtin.SourceLocation, init_options: dvui.ImageInitOptions, options: dvui.Options) dvui.WidgetData {
    const size = options.min_size_content orelse (dvui.imageSize(init_options.source) catch dvui.Size{ .w = 10, .h = 10 });
    var data = dvui.WidgetData.init(src, .{}, (dvui.Options{ .name = "image", .role = .image }).override(options).override(.{ .min_size_content = size }));
    data.register();
    const content = data.contentRect();
    const minimum = data.options.min_size_contentGet();
    const too_big = minimum.w > content.w or minimum.h > content.h;
    const expand = if (too_big) init_options.shrink orelse data.options.expandGet() else data.options.expandGet();
    const gravity = data.options.gravityGet();
    var rect = dvui.placeIn(content, minimum, expand, gravity);
    if (too_big and expand != .ratio) {
        if (minimum.w > content.w and !expand.isHorizontal()) {
            rect.w = minimum.w;
            rect.x -= gravity.x * (minimum.w - content.w);
        }
        if (minimum.h > content.h and !expand.isVertical()) {
            rect.h = minimum.h;
            rect.y -= gravity.y * (minimum.h - content.h);
        }
    }
    data.rect = rect.outset(data.options.paddingGet()).outset(data.options.borderGet()).outset(data.options.marginGet());
    const rotation = data.options.rotationGet();
    if (rotation == 0) data.borderAndBackground(.{});
    renderImage(init_options.source, data.contentRectScale(), .{ .corners = data.options.cornersGet(), .uv = init_options.uv, .rotation = rotation, .background_color = if (rotation != 0 and data.options.backgroundGet()) data.options.color(.fill).toColor() else null }) catch |err| dvui.logError(@src(), err, "Could not render surface image", .{});
    data.minSizeSetAndRefresh();
    data.minSizeReportToParent();
    return data;
}
