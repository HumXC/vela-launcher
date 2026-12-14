//! Cached local image loader, custom font resolver, and OS folder opener for Home custom tiles.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const config = @import("../../core/config.zig");
const home_tiles = config.home_tiles;
const image_resample = @import("../image_resample.zig");
const worlds_manager = @import("../../application/worlds_manager.zig");
const theme = @import("../theme.zig");

pub const image_extensions = "png;jpg;jpeg;webp";
const max_image_file_bytes: usize = 24 * 1024 * 1024;
const max_font_file_bytes: usize = 32 * 1024 * 1024;
const max_image_side: u32 = 1440;
const mip_level_count: usize = 4;
const image_cache_cap: usize = 16;
const font_cache_cap: usize = 16;

pub const MipLevel = image_resample.MipLevel;

pub const TileImage = struct {
    mips: [mip_level_count]MipLevel,
    mip_count: usize,
    width: u32,
    height: u32,

    /// Selects the sharpest mip level that stays within ~[1x, 2x] of the physical draw size,
    /// avoiding >2x GPU bilinear minification aliasing on small tiles.
    pub fn sourceForSize(self: TileImage, draw_w: f32, draw_h: f32) dvui.ImageSource {
        return image_resample.sourceForSize(self.mips[0..self.mip_count], draw_w, draw_h);
    }

    pub fn render(self: TileImage, rs: dvui.RectScale, cover: bool, corner_r: f32) void {
        image_resample.renderMipImage(self.mips[0..self.mip_count], self.width, self.height, rs, cover, corner_r);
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

    if (image_resample.decodeLocalImage(std.heap.page_allocator, io, path, max_image_file_bytes, 24_000_000, max_image_side, "home-tile-image")) |decoded| {
        slot.mip_count = image_resample.buildMipChain(
            std.heap.page_allocator,
            .{ .pixels = decoded.pixels, .width = decoded.w, .height = decoded.h },
            mip_level_count,
            &slot.mips,
        );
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
