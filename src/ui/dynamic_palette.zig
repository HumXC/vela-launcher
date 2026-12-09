//! Material Color Utilities bridge: dynamic palette generation and background color extraction.
const std = @import("std");
const mcu = @import("mcu");
const appearance = @import("../core/appearance.zig");

pub const max_candidates: usize = 6;
const max_sample_side: usize = 128;

pub const CandidateColors = struct {
    items: [max_candidates]u32 = @splat(0),
    len: u8 = 0,

    pub fn slice(self: *const CandidateColors) []const u32 {
        return self.items[0..self.len];
    }

    pub fn contains(self: *const CandidateColors, color: u32) bool {
        for (self.slice()) |item| {
            if (item == color) return true;
        }
        return false;
    }
};

pub fn toMcuVariant(style: appearance.DynamicStyle) mcu.Variant {
    return switch (style) {
        .tonal_spot => .tonal_spot,
        .vibrant => .vibrant,
        .expressive => .expressive,
        .fidelity => .fidelity,
        .content => .content,
        .neutral => .neutral,
        .monochrome => .monochrome,
        .rainbow => .rainbow,
        .fruit_salad => .fruit_salad,
    };
}

fn argbFromRgb24(rgb24: u32) mcu.Argb {
    return 0xFF000000 | (rgb24 & 0x00FFFFFF);
}

fn rgb24FromArgb(argb: mcu.Argb) u32 {
    return argb & 0x00FFFFFF;
}

fn harmonize(base_rgb: u32, seed_argb: mcu.Argb) u32 {
    return rgb24FromArgb(mcu.blend.harmonize(argbFromRgb24(base_rgb), seed_argb));
}

const CacheKey = struct {
    seed_rgb: u32,
    style: appearance.DynamicStyle,
    dark: bool,
};

const CacheEntry = struct {
    valid: bool = false,
    key: CacheKey = .{ .seed_rgb = 0, .style = .tonal_spot, .dark = true },
    palette: appearance.Palette = .{},
};

// Sized above the 9 style variants + active theme so per-frame UI rendering hits cache with zero allocations.
var palette_cache: [16]CacheEntry = @splat(.{});
var palette_cache_next: usize = 0;

/// Resolves the active 20-token Vela palette for either preset or background-driven dynamic mode.
pub fn resolve(settings: appearance.Settings) appearance.Palette {
    return switch (settings.color_source) {
        .preset => appearance.palette(settings.preset),
        .background => generate(settings.effectiveSeedColor(), settings.dynamic_style, settings.dynamic_tone == .dark),
    };
}

/// Generates a 20-token Vela palette from a 24-bit RGB seed color using Material Color Utilities.
pub fn generate(seed_rgb: u32, style: appearance.DynamicStyle, dark: bool) appearance.Palette {
    const key: CacheKey = .{ .seed_rgb = seed_rgb & 0x00FFFFFF, .style = style, .dark = dark };
    for (palette_cache) |entry| {
        if (entry.valid and entry.key.seed_rgb == key.seed_rgb and entry.key.style == key.style and entry.key.dark == key.dark) {
            return entry.palette;
        }
    }

    const seed_argb = argbFromRgb24(key.seed_rgb);
    var scheme = mcu.DynamicScheme.init(seed_argb, toMcuVariant(style), dark, 0.0);
    defer scheme.deinit();
    const c = scheme.colors();

    const result: appearance.Palette = .{
        .background = rgb24FromArgb(if (dark) c.surface_dim else c.background),
        .surface = rgb24FromArgb(c.surface_container),
        .inset = rgb24FromArgb(c.surface_container_low),
        .sidebar = rgb24FromArgb(if (dark) c.surface_container_lowest else c.surface_container_low),
        .selected_surface = rgb24FromArgb(c.secondary_container),
        .pressed_surface = rgb24FromArgb(c.surface_container_highest),
        .outline = rgb24FromArgb(c.outline_variant),
        .control_outline = rgb24FromArgb(c.outline),
        .foreground = rgb24FromArgb(c.on_surface),
        .muted = rgb24FromArgb(c.on_surface_variant),
        .accent = rgb24FromArgb(c.primary),
        .accent_border = rgb24FromArgb(if (dark) c.primary_fixed_dim else c.primary),
        .on_accent = rgb24FromArgb(c.on_primary),
        .selected_text = rgb24FromArgb(c.on_secondary_container),
        .success = harmonize(if (dark) 0x7FD18E else 0x2E7D4F, seed_argb),
        .danger = rgb24FromArgb(c.error_color),
        .warning = harmonize(if (dark) 0xD9BD86 else 0x835800, seed_argb),
        .signal_inactive = rgb24FromArgb(c.outline),
        .log_match = rgb24FromArgb(c.primary_container),
        .log_fatal = harmonize(if (dark) 0xFF7E89 else 0x9B202D, seed_argb),
    };

    palette_cache[palette_cache_next] = .{ .valid = true, .key = key, .palette = result };
    palette_cache_next = (palette_cache_next + 1) % palette_cache.len;
    return result;
}

/// Downsamples premultiplied RGBA8888 pixel bytes to <= 128px longest side and extracts
/// ranked theme seed colors via MCU Celebi + Score. Safe to call on worker threads.
pub fn extractFromPmaBytes(allocator: std.mem.Allocator, pma_rgba: []const u8, width: u32, height: u32) CandidateColors {
    if (width == 0 or height == 0) return .{};
    const w: usize = width;
    const h: usize = height;
    if (pma_rgba.len < w * h * 4) return .{};

    const longest = @max(w, h);
    const out_w = @max(1, w * @min(longest, max_sample_side) / longest);
    const out_h = @max(1, h * @min(longest, max_sample_side) / longest);

    const samples = allocator.alloc(mcu.Argb, out_w * out_h) catch return .{};
    defer allocator.free(samples);

    var sample_count: usize = 0;
    for (0..out_h) |y| {
        const sy0 = y * h / out_h;
        const sy1 = @min(h, @max(sy0 + 1, (y + 1) * h / out_h));
        for (0..out_w) |x| {
            const sx0 = x * w / out_w;
            const sx1 = @min(w, @max(sx0 + 1, (x + 1) * w / out_w));
            var sum_r: u32 = 0;
            var sum_g: u32 = 0;
            var sum_b: u32 = 0;
            var sum_a: u32 = 0;
            var count: u32 = 0;
            for (sy0..sy1) |sy| {
                for (sx0..sx1) |sx| {
                    const at = (sy * w + sx) * 4;
                    sum_r += pma_rgba[at];
                    sum_g += pma_rgba[at + 1];
                    sum_b += pma_rgba[at + 2];
                    sum_a += pma_rgba[at + 3];
                    count += 1;
                }
            }
            if (count == 0) continue;
            const avg_a = sum_a / count;
            if (avg_a < 128 or sum_a == 0) continue;
            // Premultiplied channel sum divided by alpha sum recovers alpha-weighted straight RGB.
            const r: u8 = @intCast(@min(255, (sum_r * 255 + sum_a / 2) / sum_a));
            const g: u8 = @intCast(@min(255, (sum_g * 255 + sum_a / 2) / sum_a));
            const b: u8 = @intCast(@min(255, (sum_b * 255 + sum_a / 2) / sum_a));
            samples[sample_count] = mcu.utils.argbFromRgb(r, g, b);
            sample_count += 1;
        }
    }

    if (sample_count == 0) return .{};

    var ranked = mcu.extractSourceColors(samples[0..sample_count], 128, .{
        .desired = max_candidates,
        .fallback_color_argb = argbFromRgb24(appearance.default_seed_color),
        .filter = true,
    });
    defer ranked.deinit();

    var out: CandidateColors = .{};
    for (ranked.slice()) |argb| {
        const rgb = rgb24FromArgb(argb);
        if (out.contains(rgb)) continue;
        if (out.len >= max_candidates) break;
        out.items[out.len] = rgb;
        out.len += 1;
    }
    return out;
}

/// Returns a high-contrast foreground color (dark or light) suitable for icons/marks over `rgb24`.
pub fn contrastingOnColor(rgb24: u32) u32 {
    const lstar = mcu.utils.lstarFromArgb(argbFromRgb24(rgb24));
    return if (lstar >= 55.0) 0x16191D else 0xF5F7FA;
}

test "generate covers all 9 dynamic styles in both dark and light tones" {
    const seed: u32 = 0x3D7AF5;
    for (appearance.dynamic_styles) |style| {
        const dark = generate(seed, style, true);
        const light = generate(seed, style, false);
        try std.testing.expect(dark.background != light.background);
        try std.testing.expect(dark.surface != light.surface);
        try std.testing.expect(dark.foreground != light.foreground);
        try std.testing.expect(dark.accent != dark.on_accent);
        try std.testing.expect(light.accent != light.on_accent);
        // Repeated lookup hits cache and produces identical palette.
        try std.testing.expectEqual(dark, generate(seed, style, true));
        try std.testing.expectEqual(light, generate(seed, style, false));
    }
}

test "extractFromPmaBytes downsamples and extracts ranked seed colors" {
    const allocator = std.testing.allocator;
    const w: u32 = 160;
    const h: u32 = 160;
    const pixels = try allocator.alloc(u8, w * h * 4);
    defer allocator.free(pixels);

    for (0..h) |y| {
        for (0..w) |x| {
            const at = (y * w + x) * 4;
            if (x < w / 2) {
                // Vivid blue (opaque PMA)
                pixels[at] = 30;
                pixels[at + 1] = 120;
                pixels[at + 2] = 235;
                pixels[at + 3] = 255;
            } else if (y < h / 2) {
                // Warm orange
                pixels[at] = 235;
                pixels[at + 1] = 115;
                pixels[at + 2] = 40;
                pixels[at + 3] = 255;
            } else {
                // Forest green
                pixels[at] = 40;
                pixels[at + 1] = 180;
                pixels[at + 2] = 95;
                pixels[at + 3] = 255;
            }
        }
    }

    const candidates = extractFromPmaBytes(allocator, pixels, w, h);
    try std.testing.expect(candidates.len >= 2);
    for (candidates.slice()) |rgb| {
        try std.testing.expect(rgb <= 0xFFFFFF);
    }
}
