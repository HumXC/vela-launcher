//! Cached icon & smoothstep gradient backdrop artwork for Home Quick Launch tiles.
//! Supports server favicons, world `icon.png`, instance/modpack `icon.png`/`pack.png`,
//! and a built-in pixel-art grass block fallback for vanilla/default instances.
const std = @import("std");
const dvui = @import("dvui");
const config = @import("../../core/config.zig");
const home_tiles = config.home_tiles;
const instances = @import("../../core/instances.zig");
const server_icon = @import("../../core/server_icon.zig");
const server_manager = @import("../../application/server_manager.zig");
const theme = @import("../theme.zig");
const tiles_state = @import("state.zig");
const R = dvui.Rect;

const side: usize = server_icon.side; // 64x64
const cache_cap: usize = 32;
const max_local_icon_bytes: usize = 2 * 1024 * 1024;

const CacheKey = struct {
    kind: enum(u8) { server, local_file, grass },
    hash: [32]u8,
    style: home_tiles.QuickLaunchIconStyle,
    peak_alpha: u8,
};

const CacheEntry = struct {
    used: bool = false,
    found: bool = false,
    key: CacheKey = .{
        .kind = .grass,
        .hash = @splat(0),
        .style = .rounded,
        .peak_alpha = 255,
    },
    pixels: [side * side]dvui.Color.PMA align(16) = undefined,
    last_use: u64 = 0,

    fn source(self: *CacheEntry, nearest: bool) dvui.ImageSource {
        return .{
            .pixelsPMA = .{
                .rgba = &self.pixels,
                .width = side,
                .height = side,
                .interpolation = if (nearest) .nearest else .linear,
            },
        };
    }
};

var icon_cache: [cache_cap]CacheEntry = @splat(.{});
var icon_clock: u64 = 0;

fn lookupOrAlloc(key: CacheKey) struct { entry: *CacheEntry, hit: bool } {
    icon_clock +%= 1;
    var target_idx: usize = 0;
    var oldest_use: u64 = std.math.maxInt(u64);
    for (&icon_cache, 0..) |*entry, i| {
        if (entry.used and std.meta.eql(entry.key, key)) {
            entry.last_use = icon_clock;
            return .{ .entry = entry, .hit = true };
        }
        if (!entry.used) {
            target_idx = i;
            break;
        }
        if (entry.last_use < oldest_use) {
            oldest_use = entry.last_use;
            target_idx = i;
        }
    }
    const slot = &icon_cache[target_idx];
    if (slot.used and slot.found) {
        dvui.textureInvalidateCache(slot.source(false).hash());
        dvui.textureInvalidateCache(slot.source(true).hash());
    }
    slot.used = true;
    slot.found = false;
    slot.key = key;
    slot.last_use = icon_clock;
    return .{ .entry = slot, .hit = false };
}

fn peakAlpha(style: home_tiles.QuickLaunchIconStyle, dark: bool) u8 {
    return switch (style) {
        .rounded => 255,
        .backdrop, .backdrop_right => if (dark) 120 else 96,
        .backdrop_fill => if (dark) 105 else 84,
    };
}

fn applyBlurAndAlpha(pixels: *[side * side]dvui.Color.PMA, peak_alpha: u8) void {
    const radius: isize = 2;
    const kernel_len: u32 = @intCast(radius * 2 + 1);
    var tmp: [side * side]dvui.Color.PMA = undefined;

    for (0..2) |_| {
        // Horizontal pass
        for (0..side) |y| {
            const row_off = y * side;
            for (0..side) |x| {
                var sr: u32 = 0;
                var sg: u32 = 0;
                var sb: u32 = 0;
                var sa: u32 = 0;
                var dx: isize = -radius;
                while (dx <= radius) : (dx += 1) {
                    const sx: usize = @intCast(std.math.clamp(@as(isize, @intCast(x)) + dx, 0, @as(isize, side - 1)));
                    const px = pixels[row_off + sx];
                    sr += px.r;
                    sg += px.g;
                    sb += px.b;
                    sa += px.a;
                }
                tmp[row_off + x] = .{
                    .r = @intCast((sr + kernel_len / 2) / kernel_len),
                    .g = @intCast((sg + kernel_len / 2) / kernel_len),
                    .b = @intCast((sb + kernel_len / 2) / kernel_len),
                    .a = @intCast((sa + kernel_len / 2) / kernel_len),
                };
            }
        }
        // Vertical pass
        for (0..side) |y| {
            for (0..side) |x| {
                var sr: u32 = 0;
                var sg: u32 = 0;
                var sb: u32 = 0;
                var sa: u32 = 0;
                var dy: isize = -radius;
                while (dy <= radius) : (dy += 1) {
                    const sy: usize = @intCast(std.math.clamp(@as(isize, @intCast(y)) + dy, 0, @as(isize, side - 1)));
                    const px = tmp[sy * side + x];
                    sr += px.r;
                    sg += px.g;
                    sb += px.b;
                    sa += px.a;
                }
                pixels[y * side + x] = .{
                    .r = @intCast((sr + kernel_len / 2) / kernel_len),
                    .g = @intCast((sg + kernel_len / 2) / kernel_len),
                    .b = @intCast((sb + kernel_len / 2) / kernel_len),
                    .a = @intCast((sa + kernel_len / 2) / kernel_len),
                };
            }
        }
    }

    const scale = @as(f32, @floatFromInt(peak_alpha)) / 255.0;
    for (pixels) |*px| {
        px.* = .{
            .r = @intFromFloat(@round(@as(f32, @floatFromInt(px.r)) * scale)),
            .g = @intFromFloat(@round(@as(f32, @floatFromInt(px.g)) * scale)),
            .b = @intFromFloat(@round(@as(f32, @floatFromInt(px.b)) * scale)),
            .a = @intFromFloat(@round(@as(f32, @floatFromInt(px.a)) * scale)),
        };
    }
}

fn applyBackdropStyle(pixels: *[side * side]dvui.Color.PMA, style: home_tiles.QuickLaunchIconStyle, peak_alpha: u8) void {
    switch (style) {
        .rounded => {},
        .backdrop => applyBackdropFade(pixels, peak_alpha, false),
        .backdrop_right => applyBackdropFade(pixels, peak_alpha, true),
        .backdrop_fill => applyBlurAndAlpha(pixels, peak_alpha),
    }
}

fn applyBackdropFade(pixels: *[side * side]dvui.Color.PMA, peak_alpha: u8, from_right: bool) void {
    const peak_f = @as(f32, @floatFromInt(peak_alpha)) / 255.0;
    const denom: f32 = @floatFromInt(side - 1);
    for (0..side) |x| {
        const dist = if (from_right) (side - 1 - x) else x;
        const fade: f32 = if (dist + 1 == side) 0.0 else blk: {
            const t = @as(f32, @floatFromInt(dist)) / denom;
            break :blk 1.0 - t * t * (3.0 - 2.0 * t);
        };
        const scale = peak_f * fade;
        for (0..side) |y| {
            const idx = y * side + x;
            const px = pixels[idx];
            pixels[idx] = .{
                .r = @intFromFloat(@round(@as(f32, @floatFromInt(px.r)) * scale)),
                .g = @intFromFloat(@round(@as(f32, @floatFromInt(px.g)) * scale)),
                .b = @intFromFloat(@round(@as(f32, @floatFromInt(px.b)) * scale)),
                .a = @intFromFloat(@round(@as(f32, @floatFromInt(px.a)) * scale)),
            };
        }
    }
}

pub fn serverIconSource(
    icon: *const server_icon.Icon,
    style: home_tiles.QuickLaunchIconStyle,
    dark: bool,
) dvui.ImageSource {
    const peak = peakAlpha(style, dark);
    const res = lookupOrAlloc(.{
        .kind = .server,
        .hash = icon.sha256,
        .style = style,
        .peak_alpha = peak,
    });
    if (res.hit) return res.entry.source(false);

    for (icon.pixels, 0..) |px, idx| {
        const a16: u16 = px.a;
        res.entry.pixels[idx] = .{
            .r = @intCast((@as(u16, px.r) * a16 + 127) / 255),
            .g = @intCast((@as(u16, px.g) * a16 + 127) / 255),
            .b = @intCast((@as(u16, px.b) * a16 + 127) / 255),
            .a = px.a,
        };
    }
    applyBackdropStyle(&res.entry.pixels, style, peak);
    res.entry.found = true;
    return res.entry.source(false);
}

fn sampleCover(src_w: usize, src_h: usize, dst_x: usize, dst_y: usize) usize {
    const min_side = @min(src_w, src_h);
    const off_x = (src_w - min_side) / 2;
    const off_y = (src_h - min_side) / 2;
    const sx = off_x + (dst_x * min_side) / side;
    const sy = off_y + (dst_y * min_side) / side;
    return sy * src_w + sx;
}

pub fn localFileIconSource(
    io: std.Io,
    path: []const u8,
    style: home_tiles.QuickLaunchIconStyle,
    dark: bool,
) ?dvui.ImageSource {
    var path_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(path, &path_hash, .{});
    const peak = peakAlpha(style, dark);
    const res = lookupOrAlloc(.{
        .kind = .local_file,
        .hash = path_hash,
        .style = style,
        .peak_alpha = peak,
    });
    if (res.hit) return if (res.entry.found) res.entry.source(false) else null;

    const a = std.heap.page_allocator;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_local_icon_bytes)) catch return null;
    defer a.free(bytes);
    if (bytes.len < 12) return null;

    const img = dvui.Color.PMAImage.fromImageFile("ql-tile-icon", a, bytes) catch return null;
    defer a.free(img.pma);
    if (img.width == 0 or img.height == 0) return null;

    const sw: usize = @intCast(img.width);
    const sh: usize = @intCast(img.height);
    for (0..side) |y| {
        for (0..side) |x| {
            res.entry.pixels[y * side + x] = img.pma[sampleCover(sw, sh, x, y)];
        }
    }
    applyBackdropStyle(&res.entry.pixels, style, peak);
    res.entry.found = true;
    return res.entry.source(false);
}

// 16x16 classic Minecraft grass block side texture palette & pixel grid.
const grass_palette = [_]dvui.Color.PMA{
    .{ .r = 0x5c, .g = 0xa8, .b = 0x3b, .a = 0xff }, // 0: bright grass
    .{ .r = 0x4b, .g = 0x91, .b = 0x2f, .a = 0xff }, // 1: mid grass
    .{ .r = 0x3d, .g = 0x7a, .b = 0x26, .a = 0xff }, // 2: deep grass
    .{ .r = 0x6f, .g = 0xba, .b = 0x49, .a = 0xff }, // 3: highlight grass
    .{ .r = 0x86, .g = 0x60, .b = 0x43, .a = 0xff }, // 4: mid dirt
    .{ .r = 0x73, .g = 0x50, .b = 0x36, .a = 0xff }, // 5: dark dirt
    .{ .r = 0x99, .g = 0x6f, .b = 0x4e, .a = 0xff }, // 6: light dirt
    .{ .r = 0x59, .g = 0x3d, .b = 0x29, .a = 0xff }, // 7: deep dirt
    .{ .r = 0x7d, .g = 0x7d, .b = 0x7d, .a = 0xff }, // 8: pebble speck
};

const grass_grid = [16][16]u8{
    .{ 0, 3, 1, 0, 2, 1, 3, 0, 1, 0, 2, 3, 0, 1, 0, 2 },
    .{ 1, 0, 2, 3, 0, 1, 0, 2, 3, 1, 0, 1, 2, 0, 3, 1 },
    .{ 2, 1, 0, 1, 2, 0, 1, 1, 0, 2, 1, 0, 1, 2, 1, 0 },
    .{ 1, 2, 1, 4, 1, 2, 0, 5, 1, 1, 2, 4, 2, 1, 0, 2 },
    .{ 2, 4, 2, 5, 4, 1, 2, 4, 5, 2, 4, 6, 4, 2, 1, 5 },
    .{ 5, 6, 4, 4, 7, 5, 4, 6, 4, 4, 5, 4, 7, 5, 4, 4 },
    .{ 4, 5, 4, 6, 4, 4, 5, 4, 7, 6, 4, 5, 4, 6, 5, 4 },
    .{ 6, 4, 7, 5, 4, 8, 4, 5, 4, 4, 6, 4, 5, 4, 4, 7 },
    .{ 4, 4, 5, 4, 6, 4, 5, 4, 4, 5, 4, 7, 6, 4, 5, 4 },
    .{ 5, 6, 4, 4, 5, 4, 7, 6, 5, 4, 4, 5, 4, 8, 4, 6 },
    .{ 4, 5, 4, 7, 4, 6, 4, 4, 4, 6, 5, 4, 5, 4, 6, 4 },
    .{ 7, 4, 6, 5, 4, 4, 5, 4, 7, 4, 4, 6, 4, 5, 4, 5 },
    .{ 4, 5, 4, 4, 8, 5, 4, 6, 4, 5, 6, 4, 7, 4, 5, 4 },
    .{ 5, 4, 5, 6, 4, 4, 5, 4, 5, 4, 4, 5, 4, 6, 4, 7 },
    .{ 4, 7, 4, 5, 4, 6, 4, 5, 4, 7, 5, 4, 6, 4, 5, 4 },
    .{ 5, 4, 6, 4, 5, 4, 7, 4, 6, 4, 4, 5, 4, 5, 7, 5 },
};

pub fn grassBlockSource(
    style: home_tiles.QuickLaunchIconStyle,
    dark: bool,
) dvui.ImageSource {
    const peak = peakAlpha(style, dark);
    const res = lookupOrAlloc(.{
        .kind = .grass,
        .hash = @splat(0x67),
        .style = style,
        .peak_alpha = peak,
    });
    if (res.hit) return res.entry.source(style == .rounded);

    for (0..side) |y| {
        const gy = y / 4;
        for (0..side) |x| {
            const gx = x / 4;
            res.entry.pixels[y * side + x] = grass_palette[grass_grid[gy][gx]];
        }
    }
    applyBackdropStyle(&res.entry.pixels, style, peak);
    res.entry.found = true;
    return res.entry.source(style == .rounded);
}

pub fn resolveQuickLaunchArtwork(
    io: std.Io,
    paths: ?*const instances.Paths,
    doc: *const config.Document,
    servers: *server_manager.Manager,
    ql: home_tiles.QuickLaunch,
    dark: bool,
) ?dvui.ImageSource {
    switch (ql.icon_source) {
        .default, .none => return null,
        .server => {
            const sid = ql.server_id orelse return null;
            const query = servers.pickerSnapshot(sid);
            var live_icon: ?*const server_icon.Icon = null;
            if (query.status) |st| {
                if (st.icon) |*ic| live_icon = ic;
            }
            const icon = live_icon orelse query.cached_icon orelse return null;
            return serverIconSource(icon, ql.icon_style, dark);
        },
        .world => {
            const p = paths orelse return null;
            const folder = ql.world_folder orelse return null;
            const inst = tiles_state.findInstance(doc, ql.instance_id) orelse return null;
            const arena = dvui.currentWindow().arena();
            const rel = std.fmt.allocPrint(arena, "saves/{s}/icon.png", .{folder}) catch return null;
            const full = p.instancePath(inst, rel) catch return null;
            defer p.allocator.free(full);
            return localFileIconSource(io, full, ql.icon_style, dark);
        },
        .world_or_server => {
            if (ql.server_id) |sid| {
                const query = servers.pickerSnapshot(sid);
                var live_icon: ?*const server_icon.Icon = null;
                if (query.status) |st| {
                    if (st.icon) |*ic| live_icon = ic;
                }
                if (live_icon orelse query.cached_icon) |icon| {
                    return serverIconSource(icon, ql.icon_style, dark);
                }
            }
            if (ql.world_folder) |folder| {
                const p = paths orelse return null;
                const inst = tiles_state.findInstance(doc, ql.instance_id) orelse return null;
                const arena = dvui.currentWindow().arena();
                const rel = std.fmt.allocPrint(arena, "saves/{s}/icon.png", .{folder}) catch return null;
                const full = p.instancePath(inst, rel) catch return null;
                defer p.allocator.free(full);
                return localFileIconSource(io, full, ql.icon_style, dark);
            }
            return null;
        },
        .instance => {
            if (paths) |p| {
                if (tiles_state.findInstance(doc, ql.instance_id)) |inst| {
                    for ([_][]const u8{ "icon.png", "pack.png" }) |rel| {
                        const full = p.instancePath(inst, rel) catch continue;
                        defer p.allocator.free(full);
                        if (localFileIconSource(io, full, ql.icon_style, dark)) |src| return src;
                    }
                }
            }
            return grassBlockSource(ql.icon_style, dark);
        },
    }
}

/// Renders a left/right gradient backdrop or blurred full-card cover backdrop clipped inside a tile card.
pub fn drawBackdrop(btn_data: *dvui.WidgetData, backdrop: dvui.ImageSource, style: home_tiles.QuickLaunchIconStyle) void {
    const bg = btn_data.backgroundRectScale();
    if (bg.r.w <= 0 or bg.r.h <= 0) return;
    const border = btn_data.options.borderGet();
    var corners = theme.surface.insetCorners(btn_data.options.cornersGet(), border.x, border.y).finalize(null);

    if (style == .backdrop_fill) {
        const uv: dvui.Rect = if (bg.r.w > bg.r.h) blk: {
            const v_span = bg.r.h / bg.r.w;
            break :blk .{ .x = 0.0, .y = (1.0 - v_span) * 0.5, .w = 1.0, .h = v_span };
        } else if (bg.r.h > bg.r.w) blk: {
            const u_span = bg.r.w / bg.r.h;
            break :blk .{ .x = (1.0 - u_span) * 0.5, .y = 0.0, .w = u_span, .h = 1.0 };
        } else .{ .x = 0.0, .y = 0.0, .w = 1.0, .h = 1.0 };
        theme.surface.renderImage(backdrop, bg, .{ .uv = uv, .corners = corners }) catch {};
        return;
    }

    const right_anchored = style == .backdrop_right;
    const backdrop_w = @min(bg.r.h, bg.r.w);
    if (backdrop_w + 0.5 < bg.r.w) {
        if (right_anchored) {
            corners.tl = .{};
            corners.bl = .{};
        } else {
            corners.tr = .{};
            corners.br = .{};
        }
    }
    const region: dvui.RectScale = .{
        .r = .{
            .x = if (right_anchored) bg.r.x + bg.r.w - backdrop_w else bg.r.x,
            .y = bg.r.y,
            .w = backdrop_w,
            .h = bg.r.h,
        },
        .s = bg.s,
    };
    theme.surface.renderImage(backdrop, region, .{ .corners = corners }) catch {};
}

/// Renders a rounded-corner square tile icon (like a player avatar with rounded corners).
pub fn drawRoundedIcon(src: dvui.ImageSource, size: f32, margin: R, gravity_x: f32, gravity_y: f32) void {
    const box = dvui.box(@src(), .{}, .{
        .min_size_content = dvui.Size.all(size),
        .max_size_content = .size(dvui.Size.all(size)),
        .gravity_x = gravity_x,
        .gravity_y = gravity_y,
        .padding = R.all(0),
        .margin = margin,
        .background = false,
    });
    defer box.deinit();
    const rs = box.data().contentRectScale();
    if (rs.r.w <= 0 or rs.r.h <= 0) return;
    const radius = std.math.clamp(size * 0.22, 5.0, 12.0);
    theme.surface.renderImage(src, rs, .{ .corners = .all(radius) }) catch {};
}
