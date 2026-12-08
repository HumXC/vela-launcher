//! Local index of cached modpack archives backed by artifact_cache.
const std = @import("std");
const providers = @import("content_providers.zig");
const artifact_cache = @import("artifact_cache.zig");
const config = @import("config.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

const index_filename = "downloaded-packs.json";
const max_index_bytes = 2 * 1024 * 1024;
const max_entries = 256;

pub const Entry = struct {
    provider: providers.Provider,
    project_id: []const u8,
    project_name: []const u8,
    project_summary: []const u8 = "",
    project_official_page: []const u8 = "",
    project_icon_url: ?[]const u8 = null,
    version_id: []const u8,
    version_name: []const u8,
    minecraft_versions: []const []const u8 = &.{},
    loaders: []const []const u8 = &.{},
    archive_path: []const u8,
    file_name: []const u8 = "",
    file_url: ?[]const u8 = null,
    file_size: ?u64 = null,
    sha1: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
    sha512: ?[]const u8 = null,
};

const Document = struct {
    version: u32 = 1,
    entries: []const Entry = &.{},
};

pub const Owned = struct {
    arena: std.heap.ArenaAllocator,
    entries: []const Entry,

    pub fn deinit(self: *Owned) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn primaryFile(version: providers.Version) ?providers.File {
    if (version.files.len == 0) return null;
    for (version.files) |file| if (file.primary) return file;
    return version.files[0];
}

pub fn versionCachePath(a: Allocator, cache_root: []const u8, version: providers.Version) !?[]u8 {
    const file = primaryFile(version) orelse return null;
    const hashes: artifact_cache.Hashes = .{
        .sha1 = artifact_cache.parseHex(20, file.hashes.sha1) catch null,
        .sha256 = artifact_cache.parseHex(32, file.hashes.sha256) catch null,
        .sha512 = artifact_cache.parseHex(64, file.hashes.sha512) catch null,
    };
    return hashes.path(a, cache_root);
}

fn fileExists(io: Io, path: []const u8) bool {
    const stat = Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}

pub fn isVersionCached(a: Allocator, io: Io, cache_root: []const u8, version: providers.Version) bool {
    const path = (versionCachePath(a, cache_root, version) catch return false) orelse return false;
    defer a.free(path);
    return fileExists(io, path);
}

fn indexPath(a: Allocator, cache_root: []const u8) ![]u8 {
    return std.fs.path.join(a, &.{ cache_root, index_filename });
}

fn loadRaw(a: Allocator, io: Io, cache_root: []const u8, filter_missing: bool) !Owned {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const aa = arena.allocator();
    const path = try indexPath(aa, cache_root);
    const bytes = Dir.cwd().readFileAlloc(io, path, aa, .limited(max_index_bytes)) catch |err| switch (err) {
        error.FileNotFound => return .{ .arena = arena, .entries = &.{} },
        else => return .{ .arena = arena, .entries = &.{} },
    };
    const parsed = std.json.parseFromSliceLeaky(Document, aa, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
        .max_value_len = max_index_bytes,
    }) catch return .{ .arena = arena, .entries = &.{} };
    if (parsed.version != 1) return .{ .arena = arena, .entries = &.{} };
    if (!filter_missing) return .{ .arena = arena, .entries = parsed.entries };
    var live: std.ArrayList(Entry) = .empty;
    for (parsed.entries) |entry| {
        if (entry.archive_path.len == 0 or !fileExists(io, entry.archive_path)) continue;
        try live.append(aa, entry);
    }
    return .{ .arena = arena, .entries = try live.toOwnedSlice(aa) };
}

pub fn load(a: Allocator, io: Io, cache_root: []const u8) !Owned {
    return loadRaw(a, io, cache_root, true);
}

pub fn record(a: Allocator, io: Io, cache_root: []const u8, project: providers.Project, version: providers.Version) !void {
    const file = primaryFile(version) orelse return;
    const archive_path = (try versionCachePath(a, cache_root, version)) orelse return;
    defer a.free(archive_path);
    if (!fileExists(io, archive_path)) return;

    var existing = try loadRaw(a, io, cache_root, true);
    defer existing.deinit();

    var list: std.ArrayList(Entry) = .empty;
    defer list.deinit(a);

    const new_entry: Entry = .{
        .provider = version.provider,
        .project_id = version.project_id,
        .project_name = project.name,
        .project_summary = project.summary,
        .project_official_page = project.official_page,
        .project_icon_url = project.icon_url,
        .version_id = version.id,
        .version_name = version.name,
        .minecraft_versions = version.minecraft_versions,
        .loaders = version.loaders,
        .archive_path = archive_path,
        .file_name = file.filename,
        .file_url = switch (file.download) {
            .remote => |url| url,
            .manual_required => null,
        },
        .file_size = file.size,
        .sha1 = file.hashes.sha1,
        .sha256 = file.hashes.sha256,
        .sha512 = file.hashes.sha512,
    };
    try list.append(a, new_entry);

    for (existing.entries) |entry| {
        if (list.items.len >= max_entries) break;
        if (entry.provider == new_entry.provider and
            std.mem.eql(u8, entry.project_id, new_entry.project_id) and
            std.mem.eql(u8, entry.version_id, new_entry.version_id)) continue;
        try list.append(a, entry);
    }

    const json = try std.json.Stringify.valueAlloc(a, Document{ .version = 1, .entries = list.items }, .{ .whitespace = .indent_2 });
    defer a.free(json);
    const path = try indexPath(a, cache_root);
    defer a.free(path);
    var atomic = try Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, json);
    try atomic.file.sync(io);
    try atomic.replace(io);
}

pub fn toProject(entry: Entry) providers.Project {
    return .{
        .provider = entry.provider,
        .id = entry.project_id,
        .name = entry.project_name,
        .summary = entry.project_summary,
        .official_page = entry.project_official_page,
        .distribution_allowed = true,
        .icon_url = entry.project_icon_url,
    };
}

pub fn toVersion(a: Allocator, entry: Entry) !providers.Version {
    const files = try a.alloc(providers.File, 1);
    files[0] = .{
        .filename = entry.file_name,
        .hashes = .{ .sha1 = entry.sha1, .sha256 = entry.sha256, .sha512 = entry.sha512 },
        .size = entry.file_size,
        .primary = true,
        .download = if (entry.file_url) |url| .{ .remote = url } else .{ .manual_required = .{ .official_page = entry.project_official_page, .reason = .missing_url } },
    };
    return .{
        .provider = entry.provider,
        .project_id = entry.project_id,
        .id = entry.version_id,
        .name = entry.version_name,
        .minecraft_versions = entry.minecraft_versions,
        .loaders = entry.loaders,
        .files = files,
        .dependencies = &.{},
    };
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    for (0..haystack.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

pub fn matchesFilter(entry: Entry, query: []const u8, minecraft_version: ?[]const u8, loader: ?config.Loader) bool {
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed.len > 0 and !containsIgnoreCase(entry.project_name, trimmed) and !containsIgnoreCase(entry.project_summary, trimmed)) return false;
    if (minecraft_version) |mc| {
        if (entry.minecraft_versions.len > 0) {
            var found = false;
            for (entry.minecraft_versions) |v| if (std.mem.eql(u8, v, mc)) {
                found = true;
                break;
            };
            if (!found) return false;
        }
    }
    if (loader) |l| {
        const tag = @tagName(l);
        if (entry.loaders.len > 0) {
            var found = false;
            for (entry.loaders) |item| if (std.ascii.eqlIgnoreCase(item, tag)) {
                found = true;
                break;
            };
            if (!found) return false;
        }
    }
    return true;
}

test "pack cache index records loads filters and detects cached versions" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [4096]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];

    const sha256_hex = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const file_rel = "artifacts/sha256/" ++ sha256_hex;
    try tmp.dir.createDirPath(io, "artifacts/sha256");
    try tmp.dir.writeFile(io, .{ .sub_path = file_rel, .data = "fake-pack" });

    const project: providers.Project = .{
        .provider = .modrinth,
        .id = "fo",
        .name = "Fabulously Optimized",
        .summary = "Performance pack",
        .official_page = "https://modrinth.com/modpack/fabulously-optimized",
    };
    const files = [_]providers.File{.{
        .filename = "fo.mrpack",
        .hashes = .{ .sha256 = sha256_hex },
        .size = 9,
        .primary = true,
        .download = .{ .remote = "https://cdn.modrinth.com/fo.mrpack" },
    }};
    const version: providers.Version = .{
        .provider = .modrinth,
        .project_id = "fo",
        .id = "v1",
        .name = "6.0.0",
        .minecraft_versions = &.{"1.21"},
        .loaders = &.{"fabric"},
        .files = &files,
        .dependencies = &.{},
    };

    try std.testing.expect(isVersionCached(a, io, root, version));
    try record(a, io, root, project, version);

    var loaded = try load(a, io, root);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 1), loaded.entries.len);
    try std.testing.expectEqualStrings("Fabulously Optimized", loaded.entries[0].project_name);
    try std.testing.expect(matchesFilter(loaded.entries[0], "fabulous", "1.21", .fabric));
    try std.testing.expect(!matchesFilter(loaded.entries[0], "fabulous", "1.20", .fabric));
    try std.testing.expect(!matchesFilter(loaded.entries[0], "fabulous", "1.21", .forge));
}
