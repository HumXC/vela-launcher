//! Shared local image decoding, Mitchell-Netravali downscaling, mipmap chain generation,
//! and cover/contain rendering helpers for Home tiles and Screenshots.
const std = @import("std");
const dvui = @import("dvui");
const webp_decoder = @import("../core/webp_decode.zig");
const theme = @import("theme.zig");

extern fn WebPGetInfo([*]const u8, usize, *c_int, *c_int) c_int;

pub const MipLevel = struct {
    pixels: []dvui.Color.PMA = &.{},
    width: u32 = 0,
    height: u32 = 0,

    pub fn source(self: MipLevel) dvui.ImageSource {
        return .{
            .pixelsPMA = .{
                .rgba = self.pixels,
                .width = self.width,
                .height = self.height,
                .interpolation = .linear,
            },
        };
    }
};

pub const DecodedImage = struct {
    pixels: []dvui.Color.PMA,
    w: u32,
    h: u32,
    orig_w: u32,
    orig_h: u32,
};

pub fn isWebp(bytes: []const u8) bool {
    return bytes.len >= 12 and
        std.mem.eql(u8, bytes[0..4], "RIFF") and
        std.mem.eql(u8, bytes[8..12], "WEBP");
}

/// Mitchell-Netravali (B=1/3, C=1/3) cubic kernel: crisp edges without ringing halos.
fn mitchellWeight(x_in: f32) f32 {
    const x = @abs(x_in);
    if (x < 1.0) {
        return ((7.0 * x * x * x) - (12.0 * x * x) + (16.0 / 3.0)) / 6.0;
    } else if (x < 2.0) {
        return ((-7.0 / 3.0) * x * x * x + 12.0 * x * x - 20.0 * x + (32.0 / 3.0)) / 6.0;
    }
    return 0.0;
}

/// Separable widened-support Mitchell-Netravali downscaler for premultiplied RGBA.
pub fn downscalePma(a: std.mem.Allocator, src: []const dvui.Color.PMA, sw: u32, sh: u32, max_side: u32) !DecodedImage {
    if (sw <= max_side and sh <= max_side) {
        const copy = try a.dupe(dvui.Color.PMA, src);
        return .{ .pixels = copy, .w = sw, .h = sh, .orig_w = sw, .orig_h = sh };
    }
    const longest: f64 = @floatFromInt(@max(sw, sh));
    const scale = @as(f64, @floatFromInt(max_side)) / longest;
    const dw: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(sw)) * scale))));
    const dh: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(sh)) * scale))));

    const sw_usize: usize = @intCast(sw);
    const sh_usize: usize = @intCast(sh);
    const dw_usize: usize = @intCast(dw);
    const dh_usize: usize = @intCast(dh);

    const tmp = try a.alloc([4]f32, dw_usize * sh_usize);
    defer a.free(tmp);

    // Horizontal pass: sw x sh -> dw x sh
    const ratio_x: f32 = @as(f32, @floatFromInt(sw)) / @as(f32, @floatFromInt(dw));
    const filter_x: f32 = @max(1.0, ratio_x);
    const radius_x: f32 = 2.0 * filter_x;
    const inv_filter_x: f32 = 1.0 / filter_x;

    for (0..dw_usize) |dx| {
        const center = (@as(f32, @floatFromInt(dx)) + 0.5) * ratio_x - 0.5;
        const left_i: isize = @max(0, @as(isize, @intFromFloat(@floor(center - radius_x))));
        const right_i: isize = @min(@as(isize, @intCast(sw - 1)), @as(isize, @intFromFloat(@ceil(center + radius_x))));
        const left: usize = @intCast(left_i);
        const right: usize = @intCast(right_i);

        var weight_sum: f32 = 0.0;
        var sx: usize = left;
        while (sx <= right) : (sx += 1) {
            weight_sum += mitchellWeight((@as(f32, @floatFromInt(sx)) - center) * inv_filter_x);
        }
        const inv_sum: f32 = if (@abs(weight_sum) > 1e-6) 1.0 / weight_sum else 1.0;

        for (0..sh_usize) |y| {
            const src_row = y * sw_usize;
            var r: f32 = 0;
            var g: f32 = 0;
            var b: f32 = 0;
            var al: f32 = 0;
            var kx: usize = left;
            while (kx <= right) : (kx += 1) {
                const w = mitchellWeight((@as(f32, @floatFromInt(kx)) - center) * inv_filter_x) * inv_sum;
                const p = src[src_row + kx];
                r += @as(f32, @floatFromInt(p.r)) * w;
                g += @as(f32, @floatFromInt(p.g)) * w;
                b += @as(f32, @floatFromInt(p.b)) * w;
                al += @as(f32, @floatFromInt(p.a)) * w;
            }
            tmp[y * dw_usize + dx] = .{ r, g, b, al };
        }
    }

    // Vertical pass: dw x sh -> dw x dh
    const dst = try a.alloc(dvui.Color.PMA, dw_usize * dh_usize);
    errdefer a.free(dst);

    const ratio_y: f32 = @as(f32, @floatFromInt(sh)) / @as(f32, @floatFromInt(dh));
    const filter_y: f32 = @max(1.0, ratio_y);
    const radius_y: f32 = 2.0 * filter_y;
    const inv_filter_y: f32 = 1.0 / filter_y;

    for (0..dh_usize) |dy| {
        const center = (@as(f32, @floatFromInt(dy)) + 0.5) * ratio_y - 0.5;
        const top_i: isize = @max(0, @as(isize, @intFromFloat(@floor(center - radius_y))));
        const bot_i: isize = @min(@as(isize, @intCast(sh - 1)), @as(isize, @intFromFloat(@ceil(center + radius_y))));
        const top: usize = @intCast(top_i);
        const bot: usize = @intCast(bot_i);

        var weight_sum: f32 = 0.0;
        var sy: usize = top;
        while (sy <= bot) : (sy += 1) {
            weight_sum += mitchellWeight((@as(f32, @floatFromInt(sy)) - center) * inv_filter_y);
        }
        const inv_sum: f32 = if (@abs(weight_sum) > 1e-6) 1.0 / weight_sum else 1.0;

        const dst_row = dy * dw_usize;
        for (0..dw_usize) |dx| {
            var r: f32 = 0;
            var g: f32 = 0;
            var b: f32 = 0;
            var al: f32 = 0;
            var ky: usize = top;
            while (ky <= bot) : (ky += 1) {
                const w = mitchellWeight((@as(f32, @floatFromInt(ky)) - center) * inv_filter_y) * inv_sum;
                const p = tmp[ky * dw_usize + dx];
                r += p[0] * w;
                g += p[1] * w;
                b += p[2] * w;
                al += p[3] * w;
            }
            const a_clamped = std.math.clamp(@round(al), 0.0, 255.0);
            dst[dst_row + dx] = .{
                .r = @intFromFloat(std.math.clamp(@round(r), 0.0, a_clamped)),
                .g = @intFromFloat(std.math.clamp(@round(g), 0.0, a_clamped)),
                .b = @intFromFloat(std.math.clamp(@round(b), 0.0, a_clamped)),
                .a = @intFromFloat(a_clamped),
            };
        }
    }
    return .{ .pixels = dst, .w = dw, .h = dh, .orig_w = sw, .orig_h = sh };
}

/// Generates a 2x box-averaged mip level from the previous level for alias-free minification.
pub fn buildHalfMip(a: std.mem.Allocator, prev: MipLevel) !MipLevel {
    const nw: u32 = @max(1, prev.width / 2);
    const nh: u32 = @max(1, prev.height / 2);
    const pw: usize = @intCast(prev.width);
    const ph: usize = @intCast(prev.height);
    const nw_u: usize = @intCast(nw);
    const nh_u: usize = @intCast(nh);
    const dst = try a.alloc(dvui.Color.PMA, nw_u * nh_u);

    for (0..nh_u) |y| {
        const sy0 = y * 2;
        const sy1 = @min(ph - 1, sy0 + 1);
        const row0 = sy0 * pw;
        const row1 = sy1 * pw;
        const dst_row = y * nw_u;
        for (0..nw_u) |x| {
            const sx0 = x * 2;
            const sx1 = @min(pw - 1, sx0 + 1);
            const p00 = prev.pixels[row0 + sx0];
            const p10 = prev.pixels[row0 + sx1];
            const p01 = prev.pixels[row1 + sx0];
            const p11 = prev.pixels[row1 + sx1];
            dst[dst_row + x] = .{
                .r = @intCast((@as(u32, p00.r) + p10.r + p01.r + p11.r + 2) / 4),
                .g = @intCast((@as(u32, p00.g) + p10.g + p01.g + p11.g + 2) / 4),
                .b = @intCast((@as(u32, p00.b) + p10.b + p01.b + p11.b + 2) / 4),
                .a = @intCast((@as(u32, p00.a) + p10.a + p01.a + p11.a + 2) / 4),
            };
        }
    }
    return .{ .pixels = dst, .width = nw, .height = nh };
}

pub fn decodeWebpToPma(a: std.mem.Allocator, io: std.Io, bytes: []const u8, max_pixels: u64) ?struct { pixels: []dvui.Color.PMA, w: u32, h: u32 } {
    var cw: c_int = 0;
    var ch: c_int = 0;
    if (WebPGetInfo(bytes.ptr, bytes.len, &cw, &ch) == 0 or cw <= 0 or ch <= 0) return null;
    const w: u32 = @intCast(cw);
    const h: u32 = @intCast(ch);
    if (@as(u64, w) * @as(u64, h) > max_pixels) return null;

    const rgba = a.alloc(u8, @as(usize, w) * @as(usize, h) * 4) catch return null;
    defer a.free(rgba);
    const stride: c_int = @intCast(w * 4);
    webp_decoder.rgbaInto(io, bytes, rgba, stride) catch return null;

    const pma = a.alloc(dvui.Color.PMA, @as(usize, w) * @as(usize, h)) catch return null;
    for (0..pma.len) |i| {
        const base = i * 4;
        const alpha: u16 = rgba[base + 3];
        pma[i] = .{
            .r = @intCast((@as(u16, rgba[base]) * alpha + 127) / 255),
            .g = @intCast((@as(u16, rgba[base + 1]) * alpha + 127) / 255),
            .b = @intCast((@as(u16, rgba[base + 2]) * alpha + 127) / 255),
            .a = rgba[base + 3],
        };
    }
    return .{ .pixels = pma, .w = w, .h = h };
}

pub fn decodeLocalImage(
    a: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    max_file_bytes: usize,
    max_pixels: u64,
    max_side: u32,
    label: []const u8,
) ?DecodedImage {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_file_bytes)) catch return null;
    defer a.free(bytes);
    if (bytes.len < 12) return null;

    if (isWebp(bytes)) {
        const pma = decodeWebpToPma(a, io, bytes, max_pixels) orelse return null;
        defer a.free(pma.pixels);
        return downscalePma(a, pma.pixels, pma.w, pma.h, max_side) catch null;
    }

    const img = dvui.Color.PMAImage.fromImageFile(label, a, bytes) catch return null;
    defer a.free(img.pma);
    if (img.width == 0 or img.height == 0) return null;
    return downscalePma(a, img.pma, img.width, img.height, max_side) catch null;
}

pub fn buildMipChain(a: std.mem.Allocator, base: MipLevel, comptime max_mips: usize, mips_out: *[max_mips]MipLevel) usize {
    mips_out[0] = base;
    var count: usize = 1;
    while (count < max_mips) {
        const prev = mips_out[count - 1];
        if (prev.width < 128 and prev.height < 128) break;
        const next_mip = buildHalfMip(a, prev) catch break;
        mips_out[count] = next_mip;
        count += 1;
    }
    return count;
}

/// Selects the sharpest mip level that stays within ~[1x, 2x] of the physical draw size.
pub fn sourceForSize(mips: []const MipLevel, draw_w: f32, draw_h: f32) dvui.ImageSource {
    var best: usize = 0;
    var i: usize = 1;
    while (i < mips.len) : (i += 1) {
        const mw: f32 = @floatFromInt(mips[i].width);
        const mh: f32 = @floatFromInt(mips[i].height);
        if (mw >= draw_w * 0.98 and mh >= draw_h * 0.98) {
            best = i;
        } else {
            break;
        }
    }
    return mips[best].source();
}

pub fn renderMipImage(mips: []const MipLevel, width: u32, height: u32, rs: dvui.RectScale, cover: bool, corner_r: f32) void {
    const draw_rs: dvui.RectScale = if (corner_r > 0) rs else .{ .r = theme.surface.snapPhysicalRect(rs.r), .s = rs.s };
    const phys = draw_rs.r;
    if (mips.len == 0 or phys.w < 2 or phys.h < 2 or width == 0 or height == 0) return;
    const prev_clip = dvui.clip(phys);
    defer dvui.clipSet(prev_clip);

    const iw: f32 = @floatFromInt(width);
    const ih: f32 = @floatFromInt(height);
    const scale_x = phys.w / iw;
    const scale_y = phys.h / ih;

    if (cover) {
        const factor = @max(scale_x, scale_y);
        const src = sourceForSize(mips, iw * factor, ih * factor);
        const box_aspect = phys.w / phys.h;
        const img_aspect = iw / ih;
        const uv: dvui.Rect = if (img_aspect > box_aspect) blk: {
            const u_span = box_aspect / img_aspect;
            break :blk .{ .x = (1.0 - u_span) * 0.5, .y = 0.0, .w = u_span, .h = 1.0 };
        } else if (box_aspect > img_aspect) blk: {
            const v_span = img_aspect / box_aspect;
            break :blk .{ .x = 0.0, .y = (1.0 - v_span) * 0.5, .w = 1.0, .h = v_span };
        } else .{ .x = 0.0, .y = 0.0, .w = 1.0, .h = 1.0 };
        theme.surface.renderImage(src, draw_rs, .{
            .uv = uv,
            .corners = .all(corner_r),
        }) catch {};
    } else {
        const factor = @min(scale_x, scale_y);
        const draw_w = iw * factor;
        const draw_h = ih * factor;
        const src = sourceForSize(mips, draw_w, draw_h);
        const dst: dvui.Rect.Physical = .{
            .x = phys.x + (phys.w - draw_w) * 0.5,
            .y = phys.y + (phys.h - draw_h) * 0.5,
            .w = draw_w,
            .h = draw_h,
        };
        theme.surface.renderImage(src, .{ .r = dst, .s = rs.s }, .{
            .corners = .all(corner_r),
        }) catch {};
    }
}
