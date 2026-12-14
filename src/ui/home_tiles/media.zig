//! Cached local image loader, custom font resolver, and OS folder opener for Home custom tiles.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const config = @import("../../core/config.zig");
const home_tiles = config.home_tiles;
const webp_decoder = @import("../../core/webp_decode.zig");
const worlds_manager = @import("../../application/worlds_manager.zig");
const theme = @import("../theme.zig");

extern fn WebPGetInfo([*]const u8, usize, *c_int, *c_int) c_int;

pub const image_extensions = "png;jpg;jpeg;webp";
const max_image_file_bytes: usize = 24 * 1024 * 1024;
const max_font_file_bytes: usize = 32 * 1024 * 1024;
const max_image_side: u32 = 1440;
const mip_level_count: usize = 4;
const image_cache_cap: usize = 16;
const font_cache_cap: usize = 16;

pub const MipLevel = struct {
    pixels: []dvui.Color.PMA = &.{},
    width: u32 = 0,
    height: u32 = 0,

    fn source(self: MipLevel) dvui.ImageSource {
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

pub const TileImage = struct {
    mips: [mip_level_count]MipLevel,
    mip_count: usize,
    width: u32,
    height: u32,

    /// Selects the sharpest mip level that stays within ~[1x, 2x] of the physical draw size,
    /// avoiding >2x GPU bilinear minification aliasing on small tiles.
    pub fn sourceForSize(self: TileImage, draw_w: f32, draw_h: f32) dvui.ImageSource {
        var best: usize = 0;
        var i: usize = 1;
        while (i < self.mip_count) : (i += 1) {
            const mw: f32 = @floatFromInt(self.mips[i].width);
            const mh: f32 = @floatFromInt(self.mips[i].height);
            if (mw >= draw_w * 0.98 and mh >= draw_h * 0.98) {
                best = i;
            } else {
                break;
            }
        }
        return self.mips[best].source();
    }
};

const ImageCacheEntry = struct {
    used: bool = false,
    found: bool = false,
    hash: [32]u8 = @splat(0),
    mips: [mip_level_count]MipLevel = @splat(.{}),
    mip_count: usize = 0,
    last_use: u64 = 0,

    fn toTileImage(self: *const ImageCacheEntry) TileImage {
        return .{
            .mips = self.mips,
            .mip_count = self.mip_count,
            .width = self.mips[0].width,
            .height = self.mips[0].height,
        };
    }

    fn release(self: *ImageCacheEntry) void {
        for (self.mips[0..self.mip_count]) |*mip| {
            if (self.found and mip.pixels.len > 0) {
                dvui.textureInvalidateCache(mip.source().hash());
            }
            if (mip.pixels.len > 0) {
                std.heap.page_allocator.free(mip.pixels);
                mip.pixels = &.{};
            }
            mip.width = 0;
            mip.height = 0;
        }
        self.found = false;
        self.mip_count = 0;
    }
};

var image_cache: [image_cache_cap]ImageCacheEntry = @splat(.{});
var image_clock: u64 = 0;

fn isWebp(bytes: []const u8) bool {
    return bytes.len >= 12 and
        std.mem.eql(u8, bytes[0..4], "RIFF") and
        std.mem.eql(u8, bytes[8..12], "WEBP");
}

const DecodedImage = struct {
    pixels: []dvui.Color.PMA,
    w: u32,
    h: u32,
};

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
fn downscalePma(a: std.mem.Allocator, src: []const dvui.Color.PMA, sw: u32, sh: u32) !DecodedImage {
    if (sw <= max_image_side and sh <= max_image_side) {
        const copy = try a.dupe(dvui.Color.PMA, src);
        return .{ .pixels = copy, .w = sw, .h = sh };
    }
    const longest: f64 = @floatFromInt(@max(sw, sh));
    const scale = @as(f64, @floatFromInt(max_image_side)) / longest;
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
    return .{ .pixels = dst, .w = dw, .h = dh };
}

/// Generates a 2x box-averaged mip level from the previous level for alias-free minification.
fn buildHalfMip(a: std.mem.Allocator, prev: MipLevel) !MipLevel {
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

fn decodeLocalImage(io: std.Io, path: []const u8) ?DecodedImage {
    const a = std.heap.page_allocator;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_image_file_bytes)) catch return null;
    defer a.free(bytes);
    if (bytes.len < 12) return null;

    if (isWebp(bytes)) {
        var cw: c_int = 0;
        var ch: c_int = 0;
        if (WebPGetInfo(bytes.ptr, bytes.len, &cw, &ch) == 0 or cw <= 0 or ch <= 0) return null;
        const w: u32 = @intCast(cw);
        const h: u32 = @intCast(ch);
        if (@as(u64, w) * @as(u64, h) > 24_000_000) return null;
        const rgba = a.alloc(u8, @as(usize, w) * @as(usize, h) * 4) catch return null;
        defer a.free(rgba);
        const stride: c_int = @intCast(w * 4);
        webp_decoder.rgbaInto(io, bytes, rgba, stride) catch return null;
        const pma = a.alloc(dvui.Color.PMA, @as(usize, w) * @as(usize, h)) catch return null;
        defer a.free(pma);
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
        return downscalePma(a, pma, w, h) catch null;
    }

    const img = dvui.Color.PMAImage.fromImageFile("home-tile-image", a, bytes) catch return null;
    defer a.free(img.pma);
    if (img.width == 0 or img.height == 0) return null;
    return downscalePma(a, img.pma, img.width, img.height) catch null;
}

pub fn invalidateTileImage(path: []const u8) void {
    if (path.len == 0) return;
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(path, &hash, .{});
    for (&image_cache) |*entry| {
        if (entry.used and std.mem.eql(u8, &entry.hash, &hash)) {
            entry.release();
            entry.used = false;
            return;
        }
    }
}

pub fn loadTileImage(io: std.Io, path: []const u8) ?TileImage {
    if (path.len == 0) return null;
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(path, &hash, .{});

    image_clock +%= 1;
    var free_idx: ?usize = null;
    var oldest_idx: usize = 0;
    var oldest_use: u64 = std.math.maxInt(u64);
    for (&image_cache, 0..) |*entry, i| {
        if (entry.used and std.mem.eql(u8, &entry.hash, &hash)) {
            entry.last_use = image_clock;
            return if (entry.found) entry.toTileImage() else null;
        }
        if (!entry.used) {
            if (free_idx == null) free_idx = i;
            continue;
        }
        if (entry.last_use < oldest_use) {
            oldest_use = entry.last_use;
            oldest_idx = i;
        }
    }

    const slot = &image_cache[free_idx orelse oldest_idx];
    slot.release();
    slot.used = true;
    slot.hash = hash;
    slot.last_use = image_clock;

    if (decodeLocalImage(io, path)) |decoded| {
        slot.mips[0] = .{
            .pixels = decoded.pixels,
            .width = decoded.w,
            .height = decoded.h,
        };
        slot.mip_count = 1;
        while (slot.mip_count < mip_level_count) {
            const prev = slot.mips[slot.mip_count - 1];
            if (prev.width < 128 and prev.height < 128) break;
            const next_mip = buildHalfMip(std.heap.page_allocator, prev) catch break;
            slot.mips[slot.mip_count] = next_mip;
            slot.mip_count += 1;
        }
        slot.found = true;
        return slot.toTileImage();
    }
    return null;
}

const FontCacheEntry = struct {
    used: bool = false,
    loaded: bool = false,
    hash: [32]u8 = @splat(0),
    id_buf: [40]u8 = @splat(0),
    id_len: usize = 0,
};

var font_cache: [font_cache_cap]FontCacheEntry = @splat(.{});

pub const SystemFont = struct {
    family: []const u8,
    path: []const u8,
};

const max_system_fonts: usize = 512;
var system_fonts_loaded: bool = false;
var system_fonts_list: []SystemFont = &.{};

fn hasFontExtension(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    return std.ascii.eqlIgnoreCase(ext, ".ttf") or
        std.ascii.eqlIgnoreCase(ext, ".otf") or
        std.ascii.eqlIgnoreCase(ext, ".ttc");
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn isPreferredRegularPath(path: []const u8) bool {
    const base = std.fs.path.basename(path);
    if (containsAsciiIgnoreCase(base, "regular")) return true;
    const is_styled = containsAsciiIgnoreCase(base, "bold") or
        containsAsciiIgnoreCase(base, "italic") or
        containsAsciiIgnoreCase(base, "oblique") or
        containsAsciiIgnoreCase(base, "light") or
        containsAsciiIgnoreCase(base, "thin");
    return !is_styled;
}

fn lessThanSystemFont(_: void, a: SystemFont, b: SystemFont) bool {
    return std.ascii.orderIgnoreCase(a.family, b.family) == .lt;
}

fn readBe16(data: []const u8, off: usize) ?u16 {
    if (off + 2 > data.len) return null;
    return (@as(u16, data[off]) << 8) | @as(u16, data[off + 1]);
}

fn readBe32(data: []const u8, off: usize) ?u32 {
    if (off + 4 > data.len) return null;
    return (@as(u32, data[off]) << 24) |
        (@as(u32, data[off + 1]) << 16) |
        (@as(u32, data[off + 2]) << 8) |
        @as(u32, data[off + 3]);
}

/// Reads the OpenType/TrueType `name` table Family Name (Name ID 1) from a font file.
/// Reads only the table directory and the `name` table slice so large CJK/TTC fonts
/// whose `name` table lies beyond 256 KB are still resolved accurately.
fn readOpenTypeFamilyName(a: std.mem.Allocator, io: std.Io, path: []const u8) ?[]u8 {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    const stat = file.stat(io) catch return null;
    if (stat.size < 16) return null;

    var head_buf: [16]u8 = undefined;
    const head_n = file.readPositionalAll(io, &head_buf, 0) catch return null;
    if (head_n < 16) return null;

    var sfnt_off: u64 = 0;
    if (std.mem.eql(u8, head_buf[0..4], "ttcf")) {
        sfnt_off = readBe32(&head_buf, 12) orelse return null;
    }
    if (sfnt_off + 12 > stat.size) return null;

    var sfnt_hdr: [12]u8 = undefined;
    const sfnt_n = file.readPositionalAll(io, &sfnt_hdr, sfnt_off) catch return null;
    if (sfnt_n < 12) return null;
    const num_tables: usize = @min(readBe16(&sfnt_hdr, 4) orelse return null, 256);
    if (num_tables == 0) return null;

    const dir_bytes_len = num_tables * 16;
    const dir_buf = a.alloc(u8, dir_bytes_len) catch return null;
    defer a.free(dir_buf);
    const dir_n = file.readPositionalAll(io, dir_buf, sfnt_off + 12) catch return null;
    const dir_data = dir_buf[0..dir_n];

    var name_off: ?u64 = null;
    var name_len: usize = 0;
    var t: usize = 0;
    while (t < num_tables) : (t += 1) {
        const rec = t * 16;
        if (rec + 16 > dir_data.len) break;
        if (std.mem.eql(u8, dir_data[rec .. rec + 4], "name")) {
            name_off = readBe32(dir_data, rec + 8) orelse return null;
            name_len = @intCast(readBe32(dir_data, rec + 12) orelse return null);
            break;
        }
    }
    const noff = name_off orelse return null;
    if (name_len < 6 or noff >= stat.size) return null;

    const read_name_len: usize = @intCast(@min(@as(u64, @min(name_len, 256 * 1024)), stat.size - noff));
    if (read_name_len < 6) return null;
    const name_buf = a.alloc(u8, read_name_len) catch return null;
    defer a.free(name_buf);
    const n = file.readPositionalAll(io, name_buf, noff) catch return null;
    const data = name_buf[0..n];
    if (data.len < 6) return null;

    const count = readBe16(data, 2) orelse return null;
    const str_storage: usize = readBe16(data, 4) orelse return null;

    var fallback_mac: ?[]const u8 = null;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const rec = 6 + i * 12;
        if (rec + 12 > data.len) break;
        const platform_id = readBe16(data, rec) orelse continue;
        const encoding_id = readBe16(data, rec + 2) orelse continue;
        const name_id = readBe16(data, rec + 6) orelse continue;
        if (name_id != 1) continue;
        const length: usize = readBe16(data, rec + 8) orelse continue;
        const offset: usize = readBe16(data, rec + 10) orelse continue;
        const s_start = str_storage + offset;
        if (s_start + length > data.len or length == 0) continue;
        const raw = data[s_start .. s_start + length];

        // Windows Unicode BMP (UTF-16BE)
        if (platform_id == 3 and (encoding_id == 1 or encoding_id == 10) and length % 2 == 0) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(a);
            var j: usize = 0;
            while (j + 1 < raw.len) : (j += 2) {
                const cp: u21 = (@as(u21, raw[j]) << 8) | @as(u21, raw[j + 1]);
                if (cp == 0) continue;
                var enc: [4]u8 = undefined;
                const elen = std.unicode.utf8Encode(cp, &enc) catch continue;
                out.appendSlice(a, enc[0..elen]) catch return null;
            }
            const trimmed = std.mem.trim(u8, out.items, " \t\r\n");
            if (trimmed.len > 0 and trimmed[0] != '.') return a.dupe(u8, trimmed) catch null;
        } else if (platform_id == 1 and encoding_id == 0 and fallback_mac == null) {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len > 0 and trimmed[0] != '.') fallback_mac = trimmed;
        }
    }
    if (fallback_mac) |mac_name| return a.dupe(u8, mac_name) catch null;
    return null;
}

fn appendOrReplaceFont(a: std.mem.Allocator, list: *std.ArrayList(SystemFont), family_raw: []const u8, path_raw: []const u8) void {
    const family = std.mem.trim(u8, family_raw, " \t\r\n");
    const path = std.mem.trim(u8, path_raw, " \t\r\n");
    if (family.len == 0 or family[0] == '.' or path.len == 0) return;
    if (!hasFontExtension(path)) return;

    for (list.items) |*existing| {
        if (std.ascii.eqlIgnoreCase(existing.family, family)) {
            if (!isPreferredRegularPath(existing.path) and isPreferredRegularPath(path)) {
                if (a.dupe(u8, path)) |new_path| {
                    a.free(existing.path);
                    existing.path = new_path;
                } else |_| {}
            }
            return;
        }
    }
    if (list.items.len >= max_system_fonts) return;
    const fam_copy = a.dupe(u8, family) catch return;
    const path_copy = a.dupe(u8, path) catch {
        a.free(fam_copy);
        return;
    };
    list.append(a, .{ .family = fam_copy, .path = path_copy }) catch {
        a.free(fam_copy);
        a.free(path_copy);
    };
}

fn scanFontDirectory(a: std.mem.Allocator, io: std.Io, dir_path: []const u8, list: *std.ArrayList(SystemFont)) void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!hasFontExtension(entry.name)) continue;
        const full = std.fs.path.join(a, &.{ dir_path, entry.name }) catch continue;
        defer a.free(full);
        if (readOpenTypeFamilyName(a, io, full)) |fam| {
            defer a.free(fam);
            appendOrReplaceFont(a, list, fam, full);
        } else {
            const stem = std.fs.path.stem(entry.name);
            appendOrReplaceFont(a, list, stem, full);
        }
    }
}

fn discoverSystemFonts(io: std.Io) []SystemFont {
    const a = std.heap.page_allocator;
    var list: std.ArrayList(SystemFont) = .empty;

    if (builtin.os.tag == .linux) {
        if (std.process.run(a, io, .{
            .argv = &.{ "fc-list", "--format=%{family}\t%{file}\n" },
            .stdout_limit = .limited(2 * 1024 * 1024),
            .stderr_limit = .limited(64 * 1024),
        })) |res| {
            defer a.free(res.stdout);
            defer a.free(res.stderr);
            var lines = std.mem.splitScalar(u8, res.stdout, '\n');
            while (lines.next()) |line| {
                const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
                const fam_field = line[0..tab];
                const file_field = line[tab + 1 ..];
                const primary_fam = if (std.mem.indexOfScalar(u8, fam_field, ',')) |comma|
                    fam_field[0..comma]
                else
                    fam_field;
                appendOrReplaceFont(a, &list, primary_fam, file_field);
            }
        } else |_| {}
    } else if (builtin.os.tag == .windows) {
        const win_dir = if (dvui.App.main_init) |mi|
            (mi.environ_map.get("WINDIR") orelse mi.environ_map.get("SystemRoot") orelse "C:\\Windows")
        else
            "C:\\Windows";
        if (std.fs.path.join(a, &.{ win_dir, "Fonts" })) |sys_fonts| {
            defer a.free(sys_fonts);
            scanFontDirectory(a, io, sys_fonts, &list);
        } else |_| {}
        if (dvui.App.main_init) |mi| {
            if (mi.environ_map.get("LOCALAPPDATA")) |local_app| {
                if (std.fs.path.join(a, &.{ local_app, "Microsoft", "Windows", "Fonts" })) |user_fonts| {
                    defer a.free(user_fonts);
                    scanFontDirectory(a, io, user_fonts, &list);
                } else |_| {}
            }
        }
    } else if (builtin.os.tag == .macos) {
        for ([_][]const u8{ "/System/Library/Fonts", "/System/Library/Fonts/Supplemental", "/Library/Fonts" }) |dir_path| {
            scanFontDirectory(a, io, dir_path, &list);
        }
        if (dvui.App.main_init) |mi| {
            if (mi.environ_map.get("HOME")) |home| {
                if (std.fs.path.join(a, &.{ home, "Library", "Fonts" })) |user_fonts| {
                    defer a.free(user_fonts);
                    scanFontDirectory(a, io, user_fonts, &list);
                } else |_| {}
            }
        }
    }

    std.mem.sort(SystemFont, list.items, {}, lessThanSystemFont);
    return list.toOwnedSlice(a) catch &.{};
}

pub fn systemFonts(io: ?std.Io) []const SystemFont {
    if (builtin.is_test) return &.{};
    if (!system_fonts_loaded) {
        if (io) |active_io| {
            system_fonts_loaded = true;
            system_fonts_list = discoverSystemFonts(active_io);
        }
    }
    return system_fonts_list;
}

pub fn resolveFontPathForFamily(io: ?std.Io, family_name: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, family_name, " \t\r\n");
    if (trimmed.len == 0) return null;
    for (systemFonts(io)) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.family, trimmed)) return entry.path;
    }
    return null;
}

fn loadCustomFontFamily(io: std.Io, path: []const u8) ?[]const u8 {
    if (path.len == 0 or builtin.is_test) return null;
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(path, &hash, .{});

    var free_idx: ?usize = null;
    for (&font_cache, 0..) |*entry, i| {
        if (entry.used and std.mem.eql(u8, &entry.hash, &hash)) {
            if (!entry.loaded) return null;
            return entry.id_buf[0..entry.id_len];
        }
        if (!entry.used and free_idx == null) free_idx = i;
    }
    const idx = free_idx orelse return null;
    const slot = &font_cache[idx];
    slot.used = true;
    slot.loaded = false;
    slot.hash = hash;

    const a = std.heap.page_allocator;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_font_file_bytes)) catch return null;
    if (bytes.len == 0) {
        a.free(bytes);
        return null;
    }
    const name = std.fmt.bufPrint(&slot.id_buf, "VelaTileFont-{x}", .{hash[0..8]}) catch {
        a.free(bytes);
        return null;
    };
    slot.id_len = name.len;
    dvui.currentWindow().addFont(name, bytes, a) catch {
        a.free(bytes);
        return null;
    };
    slot.loaded = true;
    return slot.id_buf[0..slot.id_len];
}

pub fn resolveTextFont(
    io: ?std.Io,
    family: home_tiles.TextFontFamily,
    custom_font_family: ?[]const u8,
    font_path: ?[]const u8,
    size_px: u8,
) dvui.Font {
    const clamped: f32 = @floatFromInt(std.math.clamp(size_px, home_tiles.min_text_font_size, home_tiles.max_text_font_size));
    if (io) |active_io| {
        const resolved_path: ?[]const u8 = if (custom_font_family) |fam|
            resolveFontPathForFamily(active_io, fam)
        else
            font_path;
        if (resolved_path) |path| {
            if (loadCustomFontFamily(active_io, path)) |font_family| {
                const custom = dvui.Font.find(.{
                    .family = font_family,
                    .size = clamped,
                    .line_height_factor = theme.typography.body_line_height,
                });
                return theme.fontFor(custom, clamped);
            }
        }
    }
    const base = switch (family) {
        .body => theme.bodyFont(),
        .heading => theme.headingFont(),
        .mono => theme.monoFont(),
    };
    return theme.fontFor(base, clamped);
}

pub fn openFolder(allocator: std.mem.Allocator, folder_path: []const u8) bool {
    if (folder_path.len == 0 or builtin.is_test) return false;
    const uri = worlds_manager.fileUri(allocator, folder_path, if (builtin.os.tag == .windows) .windows else .posix) catch return false;
    defer allocator.free(uri);
    dvui.currentWindow().backend.openURL(uri, true) catch return false;
    return true;
}
