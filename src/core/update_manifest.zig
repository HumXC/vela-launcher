//! Pure release index/changelog parsing, SemVer channel evaluation, and GitHub asset URL builders.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const home_tiles = @import("home_tiles.zig");
const Allocator = std.mem.Allocator;

pub const Channel = home_tiles.UpdateChannel;

pub const repo_slug = "HumXC/vela-launcher";
pub const index_url = "https://raw.githubusercontent.com/" ++ repo_slug ++ "/main/releases/index.json";
pub const notes_base_url = "https://raw.githubusercontent.com/" ++ repo_slug ++ "/main/releases/notes/";
pub const release_tag_base_url = "https://github.com/" ++ repo_slug ++ "/releases/tag/";
pub const release_download_base_url = "https://github.com/" ++ repo_slug ++ "/releases/download/";

pub const max_index_bytes: usize = 2 * 1024 * 1024;
pub const max_notes_bytes: usize = 512 * 1024;
pub const max_checksum_bytes: usize = 4096;

pub const BuildInfo = struct {
    version: []const u8,
    release_tag: []const u8,
    channel: Channel,
    disable_update_install_default: bool,
};

pub fn currentBuild() BuildInfo {
    const ver = build_options.version;
    const tag = build_options.release_tag;
    const is_dev = std.mem.indexOfScalar(u8, ver, '-') != null or std.mem.indexOfScalar(u8, tag, '-') != null;
    return .{
        .version = ver,
        .release_tag = tag,
        .channel = if (is_dev) .dev else .stable,
        .disable_update_install_default = build_options.disable_update_install_default,
    };
}

pub const Latest = struct {
    stable: ?[]const u8 = null,
    dev: ?[]const u8 = null,
};

pub const ReleaseEntry = struct {
    tag: []const u8,
    version: []const u8,
    channel: Channel,
    commit: []const u8 = "",
    published_at: []const u8 = "",
    summaries: std.json.ArrayHashMap([]const u8) = .{},
    notes_langs: []const []const u8 = &.{},

    pub fn summaryFor(self: ReleaseEntry, lang: []const u8) []const u8 {
        if (self.summaries.map.get(lang)) |s| {
            if (s.len > 0) return s;
        }
        if (self.summaries.map.get("en_us")) |s| {
            if (s.len > 0) return s;
        }
        if (self.summaries.map.get("zh_cn")) |s| {
            if (s.len > 0) return s;
        }
        for (self.summaries.map.values()) |s| {
            if (s.len > 0) return s;
        }
        return "";
    }
};

pub const Index = struct {
    schema_version: u32 = 1,
    latest: Latest = .{},
    releases: []const ReleaseEntry = &.{},
};

pub const ReleaseNotes = struct {
    schema_version: u32 = 1,
    tag: []const u8,
    version: []const u8 = "",
    channel: Channel = .stable,
    lang: []const u8 = "",
    published_at: []const u8 = "",
    summary: []const u8 = "",
    body: []const u8 = "",
};

pub const UpdateStatus = union(enum) {
    up_to_date,
    update_available: ReleaseEntry,
};

pub fn safeTag(tag: []const u8) bool {
    if (tag.len == 0 or tag.len > 128) return false;
    if (std.mem.indexOf(u8, tag, "..") != null) return false;
    for (tag) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '.' or c == '-' or c == '_';
        if (!ok) return false;
    }
    return true;
}

pub fn safeLang(lang: []const u8) bool {
    if (lang.len == 0 or lang.len > 32) return false;
    for (lang) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_' or c == '-';
        if (!ok) return false;
    }
    return true;
}

pub fn parseIndex(a: Allocator, bytes: []const u8) !std.json.Parsed(Index) {
    if (bytes.len > max_index_bytes) return error.IndexTooLarge;
    const parsed = try std.json.parseFromSlice(Index, a, bytes, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
        .max_value_len = max_index_bytes,
    });
    errdefer parsed.deinit();
    if (parsed.value.schema_version != 1) return error.UnsupportedSchemaVersion;
    for (parsed.value.releases) |entry| {
        if (!safeTag(entry.tag) or entry.version.len == 0 or entry.version.len > 128) return error.InvalidReleaseEntry;
        for (entry.notes_langs) |lang| {
            if (!safeLang(lang)) return error.InvalidReleaseEntry;
        }
        for (entry.summaries.map.keys()) |lang| {
            if (!safeLang(lang)) return error.InvalidReleaseEntry;
        }
    }
    return parsed;
}

pub fn parseNotes(a: Allocator, bytes: []const u8) !std.json.Parsed(ReleaseNotes) {
    if (bytes.len > max_notes_bytes) return error.NotesTooLarge;
    const parsed = try std.json.parseFromSlice(ReleaseNotes, a, bytes, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
        .max_value_len = max_notes_bytes,
    });
    errdefer parsed.deinit();
    if (parsed.value.schema_version != 1) return error.UnsupportedSchemaVersion;
    if (!safeTag(parsed.value.tag)) return error.InvalidReleaseNotes;
    return parsed;
}

fn stripV(raw: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, raw, "v")) raw[1..] else raw;
}

pub fn compareVersions(lhs_raw: []const u8, rhs_raw: []const u8) std.math.Order {
    const lhs = std.SemanticVersion.parse(stripV(lhs_raw)) catch null;
    const rhs = std.SemanticVersion.parse(stripV(rhs_raw)) catch null;
    if (lhs != null and rhs != null) {
        return lhs.?.order(rhs.?);
    }
    return std.mem.order(u8, stripV(lhs_raw), stripV(rhs_raw));
}

pub fn entryMatchesChannel(entry: ReleaseEntry, channel: Channel) bool {
    return switch (channel) {
        .stable => entry.channel == .stable,
        // Dev channel follows all channels (dev prereleases and newer stable releases).
        .dev => true,
    };
}

/// Evaluates whether a newer release exists for `channel` compared to `current`.
pub fn evaluate(entries: []const ReleaseEntry, current: BuildInfo, channel: Channel) UpdateStatus {
    var best: ?ReleaseEntry = null;
    for (entries) |entry| {
        if (!entryMatchesChannel(entry, channel)) continue;
        if (best) |existing| {
            const ord = compareVersions(entry.version, existing.version);
            if (ord == .gt or (ord == .eq and std.mem.order(u8, entry.published_at, existing.published_at) == .gt)) {
                best = entry;
            }
        } else {
            best = entry;
        }
    }
    const candidate = best orelse return .up_to_date;
    if (current.release_tag.len > 0 and std.mem.eql(u8, candidate.tag, current.release_tag)) {
        return .up_to_date;
    }
    if (compareVersions(candidate.version, current.version) == .gt) {
        return .{ .update_available = candidate };
    }
    return .up_to_date;
}

pub fn selectNotesLang(entry: ReleaseEntry, preferred_lang: []const u8) ?[]const u8 {
    for (entry.notes_langs) |lang| {
        if (std.mem.eql(u8, lang, preferred_lang)) return lang;
    }
    for (entry.notes_langs) |lang| {
        if (std.mem.eql(u8, lang, "zh_cn")) return lang;
    }
    for (entry.notes_langs) |lang| {
        if (std.mem.eql(u8, lang, "en_us")) return lang;
    }
    return if (entry.notes_langs.len > 0) entry.notes_langs[0] else null;
}

pub fn notesUrl(a: Allocator, tag: []const u8, lang: []const u8) ![]u8 {
    if (!safeTag(tag) or !safeLang(lang)) return error.InvalidReleaseEntry;
    return std.fmt.allocPrint(a, "{s}{s}_{s}.json", .{ notes_base_url, tag, lang });
}

pub fn releasePageUrl(a: Allocator, tag: []const u8) ![]u8 {
    if (!safeTag(tag)) return error.InvalidReleaseEntry;
    return std.fmt.allocPrint(a, "{s}{s}", .{ release_tag_base_url, tag });
}

pub fn currentPlatformName() ?[]const u8 {
    return switch (builtin.os.tag) {
        .linux => "linux",
        .windows => "windows",
        .macos => "macos",
        else => null,
    };
}

pub fn currentArchName() ?[]const u8 {
    return switch (builtin.cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        else => null,
    };
}

pub fn assetNameFor(a: Allocator, tag: []const u8, os_tag: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) ![]u8 {
    if (!safeTag(tag)) return error.InvalidReleaseEntry;
    const platform = switch (os_tag) {
        .linux => "linux",
        .windows => "windows",
        .macos => "macos",
        else => return error.UnsupportedPlatform,
    };
    const arch_name = switch (arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        else => return error.UnsupportedPlatform,
    };
    const ext = if (os_tag == .windows) "zip" else "tar.gz";
    return std.fmt.allocPrint(a, "vela-{s}-{s}-{s}.{s}", .{ tag, platform, arch_name, ext });
}

pub fn assetDownloadUrl(a: Allocator, tag: []const u8, asset_name: []const u8) ![]u8 {
    if (!safeTag(tag)) return error.InvalidReleaseEntry;
    return std.fmt.allocPrint(a, "{s}{s}/{s}", .{ release_download_base_url, tag, asset_name });
}

pub fn assetChecksumUrl(a: Allocator, tag: []const u8, asset_name: []const u8) ![]u8 {
    if (!safeTag(tag)) return error.InvalidReleaseEntry;
    return std.fmt.allocPrint(a, "{s}{s}/{s}.sha256", .{ release_download_base_url, tag, asset_name });
}

/// Parses a standard `<64-hex>  <filename>` sha256sum line and verifies the filename matches.
pub fn parseSha256File(bytes: []const u8, expected_filename: []const u8) ![64]u8 {
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len < 66) return error.InvalidChecksum;
    var hex: [64]u8 = undefined;
    for (trimmed[0..64], 0..) |c, i| {
        const lower = std.ascii.toLower(c);
        if (!((lower >= '0' and lower <= '9') or (lower >= 'a' and lower <= 'f'))) return error.InvalidChecksum;
        hex[i] = lower;
    }
    const rest = std.mem.trimStart(u8, trimmed[64..], " \t*");
    if (!std.mem.eql(u8, rest, expected_filename)) return error.ChecksumFilenameMismatch;
    return hex;
}

test "semver comparison and channel evaluation follow stable vs dev-all rules" {
    const a = std.testing.allocator;
    const raw =
        \\{
        \\  "schema_version": 1,
        \\  "latest": { "stable": "v0.2.0", "dev": "v0.3.0-dev.20261213.2" },
        \\  "releases": [
        \\    {
        \\      "tag": "v0.3.0-dev.20261213.2",
        \\      "version": "0.3.0-dev.20261213.2",
        \\      "channel": "dev",
        \\      "published_at": "2026-12-13T12:00:00Z",
        \\      "summaries": { "zh_cn": "开发版 2" },
        \\      "notes_langs": ["zh_cn"]
        \\    },
        \\    {
        \\      "tag": "v0.2.0",
        \\      "version": "0.2.0",
        \\      "channel": "stable",
        \\      "published_at": "2026-12-12T10:00:00Z",
        \\      "summaries": { "zh_cn": "稳定版 0.2.0", "en_us": "Stable 0.2.0", "ja_jp": "安定版 0.2.0" },
        \\      "notes_langs": ["zh_cn", "en_us", "ja_jp"]
        \\    }
        \\  ]
        \\}
    ;
    var parsed = try parseIndex(a, raw);
    defer parsed.deinit();

    const cur_010: BuildInfo = .{ .version = "0.1.0", .release_tag = "v0.1.0", .channel = .stable, .disable_update_install_default = false };
    const stable_res = evaluate(parsed.value.releases, cur_010, .stable);
    try std.testing.expectEqualStrings("v0.2.0", stable_res.update_available.tag);

    const dev_res = evaluate(parsed.value.releases, cur_010, .dev);
    try std.testing.expectEqualStrings("v0.3.0-dev.20261213.2", dev_res.update_available.tag);

    const cur_020: BuildInfo = .{ .version = "0.2.0", .release_tag = "v0.2.0", .channel = .stable, .disable_update_install_default = false };
    try std.testing.expect(evaluate(parsed.value.releases, cur_020, .stable) == .up_to_date);
    try std.testing.expectEqualStrings("v0.3.0-dev.20261213.2", evaluate(parsed.value.releases, cur_020, .dev).update_available.tag);

    // Dev channel also picks up a newer stable release when it supersedes an older dev build.
    const cur_dev_old: BuildInfo = .{ .version = "0.2.0-dev.20261211.1", .release_tag = "v0.2.0-dev.20261211.1", .channel = .dev, .disable_update_install_default = false };
    const stable_only = parsed.value.releases[1..];
    try std.testing.expectEqualStrings("v0.2.0", evaluate(stable_only, cur_dev_old, .dev).update_available.tag);

    // Language fallback avoids 404 when en_us is missing.
    try std.testing.expectEqualStrings("zh_cn", selectNotesLang(parsed.value.releases[0], "en_us").?);
    try std.testing.expectEqualStrings("en_us", selectNotesLang(parsed.value.releases[1], "en_us").?);
    try std.testing.expectEqualStrings("ja_jp", selectNotesLang(parsed.value.releases[1], "ja_jp").?);

    // Dynamic summaries map resolves preferred language and falls back cleanly.
    try std.testing.expectEqualStrings("开发版 2", parsed.value.releases[0].summaryFor("en_us"));
    try std.testing.expectEqualStrings("Stable 0.2.0", parsed.value.releases[1].summaryFor("en_us"));
    try std.testing.expectEqualStrings("安定版 0.2.0", parsed.value.releases[1].summaryFor("ja_jp"));
    try std.testing.expectEqualStrings("Stable 0.2.0", parsed.value.releases[1].summaryFor("fr_fr"));
}

test "sha256sum parser validates hex and asset name" {
    const line = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef  vela-v0.2.0-windows-x86_64.zip\n";
    const hex = try parseSha256File(line, "vela-v0.2.0-windows-x86_64.zip");
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", &hex);
    try std.testing.expectError(error.ChecksumFilenameMismatch, parseSha256File(line, "other.zip"));
}
