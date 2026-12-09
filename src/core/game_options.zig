//! Lossless Minecraft `options.txt` parser, managed settings editor, and cross-version adapter.
const std = @import("std");

const Allocator = std.mem.Allocator;

pub const ManagedOptions = struct {
    // 语言与字体
    lang_buf: [32]u8 = initLangBuf("zh_cn"),
    lang_len: usize = "zh_cn".len,
    force_unicode_font: bool = false,

    // 操作与鼠标
    mouse_sensitivity: f32 = 0.5, // 0.0..1.0 -> 0%..200%
    raw_mouse_input: bool = true,
    invert_y_mouse: bool = false,
    auto_jump: bool = false,

    // 视角与画面
    fov: f32 = 0.0, // (deg - 70) / 40, -1.0..1.0 -> 30°..110°
    fullscreen: bool = false,
    gui_scale: u8 = 0, // 0 = auto, 1..4
    render_distance: u16 = 12, // 2..32
    max_fps: u16 = 120, // 10..260 (260 = unlimited)
    enable_vsync: bool = true,

    // 声音与体验
    master_volume: f32 = 1.0, // 0.0..1.0 -> 0%..100%
    skip_tutorial: bool = true, // tutorialStep:none

    // 无障碍辅助功能
    show_subtitles: bool = false,
    narrator: u8 = 0, // 0 off, 1 all, 2 chat, 3 system
    high_contrast: bool = false,
    monochrome_logo: bool = false, // darkMojangStudiosBackground
    toggle_crouch: bool = false,
    toggle_sprint: bool = false,
    fov_effect_scale: f32 = 1.0, // 0.0..1.0 -> 0%..100%
    screen_effect_scale: f32 = 1.0, // 0.0..1.0 -> 0%..100%

    pub fn lang(self: *const ManagedOptions) []const u8 {
        return self.lang_buf[0..self.lang_len];
    }

    pub fn setLang(self: *ManagedOptions, value: []const u8) void {
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        if (trimmed.len == 0 or trimmed.len > self.lang_buf.len) return;
        @memset(&self.lang_buf, 0);
        @memcpy(self.lang_buf[0..trimmed.len], trimmed);
        self.lang_len = trimmed.len;
    }

    pub fn fovDegrees(self: *const ManagedOptions) u16 {
        const raw = 70.0 + self.fov * 40.0;
        const clamped = std.math.clamp(raw, 30.0, 110.0);
        return @intFromFloat(@round(clamped));
    }

    pub fn setFovDegrees(self: *ManagedOptions, deg: u16) void {
        const clamped = std.math.clamp(deg, 30, 110);
        self.fov = (@as(f32, @floatFromInt(clamped)) - 70.0) / 40.0;
    }

    pub fn sensitivityPercent(self: *const ManagedOptions) u16 {
        const clamped = std.math.clamp(self.mouse_sensitivity, 0.0, 1.0);
        return @intFromFloat(@round(clamped * 200.0));
    }

    pub fn setSensitivityPercent(self: *ManagedOptions, pct: u16) void {
        const clamped = std.math.clamp(pct, 0, 200);
        self.mouse_sensitivity = @as(f32, @floatFromInt(clamped)) / 200.0;
    }
};

fn initLangBuf(comptime value: []const u8) [32]u8 {
    var buf: [32]u8 = @splat(0);
    @memcpy(buf[0..value.len], value);
    return buf;
}

pub const managed_keys = [_][]const u8{
    "lang",
    "forceUnicodeFont",
    "mouseSensitivity",
    "rawMouseInput",
    "invertYMouse",
    "autoJump",
    "fov",
    "fullscreen",
    "guiScale",
    "renderDistance",
    "maxFps",
    "enableVsync",
    "soundCategory_master",
    "tutorialStep",
    "showSubtitles",
    "narrator",
    "highContrast",
    "darkMojangStudiosBackground",
    "toggleCrouch",
    "toggleSprint",
    "fovEffectScale",
    "screenEffectScale",
};

pub fn isManagedKey(key: []const u8) bool {
    for (managed_keys) |managed| {
        if (std.mem.eql(u8, key, managed)) return true;
    }
    return false;
}

fn splitLine(raw_line: []const u8) ?struct { key: []const u8, value: []const u8 } {
    const line = std.mem.trimEnd(u8, raw_line, "\r");
    if (line.len == 0) return null;
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    const key = std.mem.trim(u8, line[0..colon], " \t");
    if (key.len == 0) return null;
    return .{ .key = key, .value = line[colon + 1 ..] };
}

fn parseBool(value: []const u8) ?bool {
    const trimmed = std.mem.trim(u8, value, " \t");
    if (std.ascii.eqlIgnoreCase(trimmed, "true")) return true;
    if (std.ascii.eqlIgnoreCase(trimmed, "false")) return false;
    return null;
}

fn parseFloat(value: []const u8) ?f32 {
    const trimmed = std.mem.trim(u8, value, " \t");
    const v = std.fmt.parseFloat(f32, trimmed) catch return null;
    if (!std.math.isFinite(v)) return null;
    return v;
}

fn parseInt(comptime T: type, value: []const u8) ?T {
    const trimmed = std.mem.trim(u8, value, " \t");
    return std.fmt.parseInt(T, trimmed, 10) catch null;
}

pub fn parse(content: []const u8) ManagedOptions {
    var opts: ManagedOptions = .{};
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        const kv = splitLine(raw) orelse continue;
        if (std.mem.eql(u8, kv.key, "lang")) {
            opts.setLang(kv.value);
        } else if (std.mem.eql(u8, kv.key, "forceUnicodeFont")) {
            if (parseBool(kv.value)) |v| opts.force_unicode_font = v;
        } else if (std.mem.eql(u8, kv.key, "mouseSensitivity")) {
            if (parseFloat(kv.value)) |v| opts.mouse_sensitivity = std.math.clamp(v, 0.0, 1.0);
        } else if (std.mem.eql(u8, kv.key, "rawMouseInput")) {
            if (parseBool(kv.value)) |v| opts.raw_mouse_input = v;
        } else if (std.mem.eql(u8, kv.key, "invertYMouse")) {
            if (parseBool(kv.value)) |v| opts.invert_y_mouse = v;
        } else if (std.mem.eql(u8, kv.key, "autoJump")) {
            if (parseBool(kv.value)) |v| opts.auto_jump = v;
        } else if (std.mem.eql(u8, kv.key, "fov")) {
            if (parseFloat(kv.value)) |v| opts.fov = std.math.clamp(v, -1.0, 1.0);
        } else if (std.mem.eql(u8, kv.key, "fullscreen")) {
            if (parseBool(kv.value)) |v| opts.fullscreen = v;
        } else if (std.mem.eql(u8, kv.key, "guiScale")) {
            if (parseInt(u8, kv.value)) |v| opts.gui_scale = @min(v, 4);
        } else if (std.mem.eql(u8, kv.key, "renderDistance")) {
            if (parseInt(u16, kv.value)) |v| opts.render_distance = std.math.clamp(v, 2, 32);
        } else if (std.mem.eql(u8, kv.key, "maxFps")) {
            if (parseInt(u16, kv.value)) |v| opts.max_fps = std.math.clamp(v, 10, 260);
        } else if (std.mem.eql(u8, kv.key, "enableVsync")) {
            if (parseBool(kv.value)) |v| opts.enable_vsync = v;
        } else if (std.mem.eql(u8, kv.key, "soundCategory_master")) {
            if (parseFloat(kv.value)) |v| opts.master_volume = std.math.clamp(v, 0.0, 1.0);
        } else if (std.mem.eql(u8, kv.key, "tutorialStep")) {
            opts.skip_tutorial = std.mem.eql(u8, std.mem.trim(u8, kv.value, " \t"), "none");
        } else if (std.mem.eql(u8, kv.key, "showSubtitles")) {
            if (parseBool(kv.value)) |v| opts.show_subtitles = v;
        } else if (std.mem.eql(u8, kv.key, "narrator")) {
            if (parseInt(u8, kv.value)) |v| opts.narrator = @min(v, 3);
        } else if (std.mem.eql(u8, kv.key, "highContrast")) {
            if (parseBool(kv.value)) |v| opts.high_contrast = v;
        } else if (std.mem.eql(u8, kv.key, "darkMojangStudiosBackground")) {
            if (parseBool(kv.value)) |v| opts.monochrome_logo = v;
        } else if (std.mem.eql(u8, kv.key, "toggleCrouch")) {
            if (parseBool(kv.value)) |v| opts.toggle_crouch = v;
        } else if (std.mem.eql(u8, kv.key, "toggleSprint")) {
            if (parseBool(kv.value)) |v| opts.toggle_sprint = v;
        } else if (std.mem.eql(u8, kv.key, "fovEffectScale")) {
            if (parseFloat(kv.value)) |v| opts.fov_effect_scale = std.math.clamp(v, 0.0, 1.0);
        } else if (std.mem.eql(u8, kv.key, "screenEffectScale")) {
            if (parseFloat(kv.value)) |v| opts.screen_effect_scale = std.math.clamp(v, 0.0, 1.0);
        }
    }
    return opts;
}

/// Counts valid `key:value` entries not in the launcher-managed key set.
pub fn countExtraEntries(content: []const u8) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        const kv = splitLine(raw) orelse continue;
        if (!isManagedKey(kv.key)) count += 1;
    }
    return count;
}

fn formatManagedValue(buf: []u8, key: []const u8, opts: ManagedOptions) []const u8 {
    if (std.mem.eql(u8, key, "lang")) return opts.lang();
    if (std.mem.eql(u8, key, "forceUnicodeFont")) return if (opts.force_unicode_font) "true" else "false";
    if (std.mem.eql(u8, key, "mouseSensitivity")) return std.fmt.bufPrint(buf, "{d:.4}", .{opts.mouse_sensitivity}) catch "0.5";
    if (std.mem.eql(u8, key, "rawMouseInput")) return if (opts.raw_mouse_input) "true" else "false";
    if (std.mem.eql(u8, key, "invertYMouse")) return if (opts.invert_y_mouse) "true" else "false";
    if (std.mem.eql(u8, key, "autoJump")) return if (opts.auto_jump) "true" else "false";
    if (std.mem.eql(u8, key, "fov")) return std.fmt.bufPrint(buf, "{d:.4}", .{opts.fov}) catch "0.0";
    if (std.mem.eql(u8, key, "fullscreen")) return if (opts.fullscreen) "true" else "false";
    if (std.mem.eql(u8, key, "guiScale")) return std.fmt.bufPrint(buf, "{d}", .{opts.gui_scale}) catch "0";
    if (std.mem.eql(u8, key, "renderDistance")) return std.fmt.bufPrint(buf, "{d}", .{opts.render_distance}) catch "12";
    if (std.mem.eql(u8, key, "maxFps")) return std.fmt.bufPrint(buf, "{d}", .{opts.max_fps}) catch "120";
    if (std.mem.eql(u8, key, "enableVsync")) return if (opts.enable_vsync) "true" else "false";
    if (std.mem.eql(u8, key, "soundCategory_master")) return std.fmt.bufPrint(buf, "{d:.4}", .{opts.master_volume}) catch "1.0";
    if (std.mem.eql(u8, key, "tutorialStep")) return if (opts.skip_tutorial) "none" else "movement";
    if (std.mem.eql(u8, key, "showSubtitles")) return if (opts.show_subtitles) "true" else "false";
    if (std.mem.eql(u8, key, "narrator")) return std.fmt.bufPrint(buf, "{d}", .{opts.narrator}) catch "0";
    if (std.mem.eql(u8, key, "highContrast")) return if (opts.high_contrast) "true" else "false";
    if (std.mem.eql(u8, key, "darkMojangStudiosBackground")) return if (opts.monochrome_logo) "true" else "false";
    if (std.mem.eql(u8, key, "toggleCrouch")) return if (opts.toggle_crouch) "true" else "false";
    if (std.mem.eql(u8, key, "toggleSprint")) return if (opts.toggle_sprint) "true" else "false";
    if (std.mem.eql(u8, key, "fovEffectScale")) return std.fmt.bufPrint(buf, "{d:.4}", .{opts.fov_effect_scale}) catch "1.0";
    if (std.mem.eql(u8, key, "screenEffectScale")) return std.fmt.bufPrint(buf, "{d:.4}", .{opts.screen_effect_scale}) catch "1.0";
    return "";
}

/// Renders ONLY the launcher-managed default keys (used when creating a new preset).
pub fn renderDefault(a: Allocator, opts: ManagedOptions) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var buf: [64]u8 = undefined;
    for (managed_keys) |key| {
        const val = formatManagedValue(&buf, key, opts);
        try out.appendSlice(a, key);
        try out.append(a, ':');
        try out.appendSlice(a, val);
        try out.append(a, '\n');
    }
    return out.toOwnedSlice(a);
}

/// Updates managed keys in place inside `existing_content`, appending any missing managed keys
/// while preserving all unmanaged lines and their original order.
pub fn applyManaged(a: Allocator, existing_content: []const u8, opts: ManagedOptions) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var written: [managed_keys.len]bool = @splat(false);
    var buf: [64]u8 = undefined;

    if (existing_content.len > 0) {
        var lines = std.mem.splitScalar(u8, existing_content, '\n');
        var first = true;
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0 and lines.peek() == null) break;
            if (!first) try out.append(a, '\n');
            first = false;
            if (splitLine(line)) |kv| {
                var matched_index: ?usize = null;
                for (managed_keys, 0..) |mk, i| {
                    if (std.mem.eql(u8, kv.key, mk)) {
                        matched_index = i;
                        break;
                    }
                }
                if (matched_index) |idx| {
                    written[idx] = true;
                    const val = formatManagedValue(&buf, managed_keys[idx], opts);
                    try out.appendSlice(a, managed_keys[idx]);
                    try out.append(a, ':');
                    try out.appendSlice(a, val);
                    continue;
                }
            }
            try out.appendSlice(a, line);
        }
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
            try out.append(a, '\n');
        }
    }

    for (managed_keys, 0..) |key, i| {
        if (written[i]) continue;
        const val = formatManagedValue(&buf, key, opts);
        try out.appendSlice(a, key);
        try out.append(a, ':');
        try out.appendSlice(a, val);
        try out.append(a, '\n');
    }
    return out.toOwnedSlice(a);
}

/// Returns the Minecraft minor version for `1.X[.Y]` releases, or a large sentinel (>= 100)
/// for 26.x+ year-based versions. Returns null if unparseable.
pub fn mcMinorVersion(mc_version: []const u8) ?u32 {
    const trimmed = std.mem.trim(u8, mc_version, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (std.mem.indexOfScalar(u8, trimmed, '.')) |first_dot| {
        const major = std.fmt.parseInt(u32, trimmed[0..first_dot], 10) catch return null;
        if (major >= 26) return 100 + major;
        if (major != 1) return null;
        const rest = trimmed[first_dot + 1 ..];
        var end: usize = 0;
        while (end < rest.len and std.ascii.isDigit(rest[end])) : (end += 1) {}
        if (end == 0) return null;
        return std.fmt.parseInt(u32, rest[0..end], 10) catch null;
    }
    // Snapshot format like "23w14a"
    if (trimmed.len >= 5 and std.ascii.isDigit(trimmed[0]) and std.ascii.isDigit(trimmed[1]) and (trimmed[2] == 'w' or trimmed[2] == 'W')) {
        const year = std.fmt.parseInt(u32, trimmed[0..2], 10) catch return null;
        if (year >= 18) return 13 + (year - 18);
        if (year >= 16) return 11;
        return 10;
    }
    return null;
}

fn adaptLangForVersion(buf: *[32]u8, raw: []const u8, target_mc_version: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0 or trimmed.len > buf.len) return trimmed;
    const pre_1_11 = if (mcMinorVersion(target_mc_version)) |minor| minor < 11 else false;
    var seen_underscore = false;
    for (trimmed, 0..) |ch, i| {
        if (ch == '_') {
            seen_underscore = true;
            buf[i] = '_';
        } else if (pre_1_11 and seen_underscore) {
            buf[i] = std.ascii.toUpper(ch);
        } else {
            buf[i] = std.ascii.toLower(ch);
        }
    }
    return buf[0..trimmed.len];
}

fn isNumericKeycode(value: []const u8) bool {
    const trimmed = std.mem.trim(u8, value, " \t");
    if (trimmed.len == 0) return false;
    var i: usize = 0;
    if (trimmed[0] == '-') {
        if (trimmed.len == 1) return false;
        i = 1;
    }
    while (i < trimmed.len) : (i += 1) {
        if (!std.ascii.isDigit(trimmed[i])) return false;
    }
    return true;
}

fn shouldSkipForTarget(key: []const u8, value: []const u8, target_mc_version: []const u8) bool {
    // Never overwrite or inject DataVersion across instances.
    if (std.mem.eql(u8, key, "version")) return true;
    if (std.mem.startsWith(u8, key, "key_")) {
        if (mcMinorVersion(target_mc_version)) |minor| {
            const trimmed = std.mem.trim(u8, value, " \t");
            if (minor < 13 and std.mem.startsWith(u8, trimmed, "key.")) return true;
            if (minor >= 13 and isNumericKeycode(trimmed)) return true;
        }
    }
    return false;
}

const KvEntry = struct {
    key: []const u8,
    value: []const u8,
};

/// Adapts `source_content` for `target_mc_version` and merges it into `existing_target_content`
/// (if present), updating matching keys in place and preserving untouched target keys (including `version`).
pub fn adaptAndMerge(
    a: Allocator,
    source_content: []const u8,
    existing_target_content: ?[]const u8,
    target_mc_version: []const u8,
) ![]u8 {
    var source_entries: std.ArrayList(KvEntry) = .empty;
    defer {
        for (source_entries.items) |entry| {
            a.free(entry.key);
            a.free(entry.value);
        }
        source_entries.deinit(a);
    }

    var src_lines = std.mem.splitScalar(u8, source_content, '\n');
    while (src_lines.next()) |raw| {
        const kv = splitLine(raw) orelse continue;
        if (shouldSkipForTarget(kv.key, kv.value, target_mc_version)) continue;
        var lang_buf: [32]u8 = undefined;
        const adapted_val = if (std.mem.eql(u8, kv.key, "lang"))
            adaptLangForVersion(&lang_buf, kv.value, target_mc_version)
        else
            kv.value;
        // Deduplicate: later entry wins if source repeats a key.
        var replaced = false;
        for (source_entries.items) |*existing| {
            if (std.mem.eql(u8, existing.key, kv.key)) {
                const next_val = try a.dupe(u8, adapted_val);
                a.free(existing.value);
                existing.value = next_val;
                replaced = true;
                break;
            }
        }
        if (!replaced) {
            const k = try a.dupe(u8, kv.key);
            errdefer a.free(k);
            const v = try a.dupe(u8, adapted_val);
            try source_entries.append(a, .{ .key = k, .value = v });
        }
    }

    var used = try a.alloc(bool, source_entries.items.len);
    defer a.free(used);
    @memset(used, false);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    if (existing_target_content) |target| {
        if (target.len > 0) {
            var tgt_lines = std.mem.splitScalar(u8, target, '\n');
            while (tgt_lines.next()) |raw| {
                const line = std.mem.trimEnd(u8, raw, "\r");
                if (line.len == 0 and tgt_lines.peek() == null) break;
                if (splitLine(line)) |kv| {
                    var found: ?usize = null;
                    for (source_entries.items, 0..) |entry, i| {
                        if (std.mem.eql(u8, kv.key, entry.key)) {
                            found = i;
                            break;
                        }
                    }
                    if (found) |idx| {
                        used[idx] = true;
                        try out.appendSlice(a, source_entries.items[idx].key);
                        try out.append(a, ':');
                        try out.appendSlice(a, source_entries.items[idx].value);
                        try out.append(a, '\n');
                        continue;
                    }
                }
                try out.appendSlice(a, line);
                try out.append(a, '\n');
            }
        }
    }

    for (source_entries.items, 0..) |entry, i| {
        if (used[i]) continue;
        try out.appendSlice(a, entry.key);
        try out.append(a, ':');
        try out.appendSlice(a, entry.value);
        try out.append(a, '\n');
    }

    return out.toOwnedSlice(a);
}

test "parse and applyManaged preserve unmanaged entries and count extras" {
    const a = std.testing.allocator;
    const sample =
        \\version:3953
        \\lang:en_us
        \\mouseSensitivity:0.75
        \\key_key.jump:key.keyboard.space
        \\custom_mod_option:hello
        \\showSubtitles:true
        \\
    ;
    try std.testing.expectEqual(@as(usize, 3), countExtraEntries(sample));
    var opts = parse(sample);
    try std.testing.expectEqualStrings("en_us", opts.lang());
    try std.testing.expectEqual(@as(u16, 150), opts.sensitivityPercent());
    try std.testing.expect(opts.show_subtitles);

    opts.setLang("zh_cn");
    opts.high_contrast = true;
    const updated = try applyManaged(a, sample, opts);
    defer a.free(updated);
    try std.testing.expect(std.mem.indexOf(u8, updated, "lang:zh_cn\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated, "highContrast:true\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated, "key_key.jump:key.keyboard.space\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, updated, "custom_mod_option:hello\n") != null);
    try std.testing.expectEqual(@as(usize, 3), countExtraEntries(updated));
}

test "adaptAndMerge adapts language casing, guards 1.13 keybinds, and preserves target version" {
    const a = std.testing.allocator;
    const source =
        \\version:3953
        \\lang:zh_cn
        \\mouseSensitivity:0.6000
        \\key_key.jump:key.keyboard.space
        \\key_key.old:57
        \\
    ;
    const target_1_8 =
        \\version:100
        \\lang:en_US
        \\renderDistance:8
        \\
    ;
    const merged_old = try adaptAndMerge(a, source, target_1_8, "1.8.9");
    defer a.free(merged_old);
    try std.testing.expect(std.mem.indexOf(u8, merged_old, "version:100\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, merged_old, "version:3953") == null);
    try std.testing.expect(std.mem.indexOf(u8, merged_old, "lang:zh_CN\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, merged_old, "renderDistance:8\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, merged_old, "key_key.jump:key.keyboard.space") == null);
    try std.testing.expect(std.mem.indexOf(u8, merged_old, "key_key.old:57\n") != null);

    const merged_new = try adaptAndMerge(a, source, null, "1.21.4");
    defer a.free(merged_new);
    try std.testing.expect(std.mem.indexOf(u8, merged_new, "lang:zh_cn\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, merged_new, "key_key.jump:key.keyboard.space\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, merged_new, "key_key.old:57") == null);
}
