//! Asynchronous Minecraft official news & Java patch notes fetcher with bounded thumbnail cache.
const std = @import("std");
const dvui = @import("dvui");
const http = @import("../core/http_transport.zig");
const cache_client = @import("../core/http_cache_client.zig");
const atomic_store = @import("../core/atomic_store.zig");
const content_transport = @import("../core/content_transport.zig");
const webp_decoder = @import("../core/webp_decode.zig");
const home_tiles = @import("../core/home_tiles.zig");
const Allocator = std.mem.Allocator;

extern fn WebPGetInfo([*]const u8, usize, *c_int, *c_int) c_int;
extern fn stbi_info_from_memory([*]const u8, c_int, *c_int, *c_int, *c_int) c_int;

pub const official_news_url = "https://launchercontent.mojang.com/v2/news.json";
pub const java_patch_notes_url = "https://launchercontent.mojang.com/v2/javaPatchNotes.json";
const content_base_url = "https://launchercontent.mojang.com";
const patch_notes_fallback_url = "https://feedback.minecraft.net/hc/en-us/sections/360001186971-Release-Changelogs";

pub const thumb_w: usize = 160;
pub const thumb_h: usize = 90;
pub const Thumbnail = [thumb_w * thumb_h]dvui.Color.PMA;

pub const hero_w: usize = 640;
pub const hero_h: usize = 260;
pub const HeroImage = [hero_w * hero_h]dvui.Color.PMA;

const max_entries: usize = 24;
const max_feed_bytes: usize = 4 * 1024 * 1024;
const max_article_bytes: usize = 2 * 1024 * 1024;
const max_thumb_bytes: usize = 4 * 1024 * 1024;
const max_thumb_cache: usize = max_entries * 2;
const max_hero_cache: usize = 16;
const max_article_cache: usize = 16;
const max_concurrent_thumbs: usize = 2;
const refresh_interval_ns: i96 = 15 * 60 * std.time.ns_per_s;
const image_cache_subdir = "news-images-v1";
const max_disk_image_entries: usize = 128;
const max_disk_image_bytes: usize = 64 * 1024 * 1024;
const max_disk_image_scan: usize = 1024;
const disk_image_max_age_ns: i128 = 30 * 24 * std.time.ns_per_hour;

pub const Feed = enum(u8) {
    official_news = 0,
    java_patch_notes = 1,
    zh_minecraft_wiki = 2,

    pub fn url(self: Feed) []const u8 {
        return switch (self) {
            .official_news => official_news_url,
            .java_patch_notes, .zh_minecraft_wiki => java_patch_notes_url,
        };
    }

    pub fn isEnabled(self: Feed, channels: home_tiles.NewsChannels) bool {
        return switch (self) {
            .official_news => channels.official_news,
            .java_patch_notes => channels.java_patch_notes,
            .zh_minecraft_wiki => channels.zh_minecraft_wiki,
        };
    }

    pub fn firstEnabled(channels: home_tiles.NewsChannels) Feed {
        if (channels.official_news) return .official_news;
        if (channels.java_patch_notes) return .java_patch_notes;
        if (channels.zh_minecraft_wiki) return .zh_minecraft_wiki;
        return .official_news;
    }
};

pub const Phase = enum {
    idle,
    loading,
    ready,
    failed,
};

pub const Entry = struct {
    id: []const u8,
    title: []const u8,
    summary: []const u8,
    date: []const u8,
    category: []const u8,
    image_url: ?[]const u8 = null,
    link_url: ?[]const u8 = null,
    content_url: ?[]const u8 = null,
};

pub const BlockKind = enum {
    heading1,
    heading2,
    heading3,
    paragraph,
    bullet,
    quote,
    divider,
};

pub const Block = struct {
    kind: BlockKind,
    text: []const u8,
    indent: u8 = 0,
    link_url: ?[]const u8 = null,
};

pub const ArticleSnapshot = struct {
    phase: Phase = .idle,
    blocks: []const Block = &.{},
};

pub const FeedSnapshot = struct {
    phase: Phase = .idle,
    entries: []const Entry = &.{},
};

pub const CarouselEntry = struct {
    feed: Feed,
    entry: Entry,
    feed_index: usize,
};

fn hasCoverImage(entry: Entry) bool {
    const url = entry.image_url orelse return false;
    return url.len > 0;
}

fn isDuplicatedByZhWiki(patch_entry: Entry, candidates: []const CarouselEntry) bool {
    if (patch_entry.category.len == 0) return false;
    const prefix = "zh-wiki:";
    for (candidates) |cand| {
        if (cand.feed != .zh_minecraft_wiki) continue;
        if (!std.mem.startsWith(u8, cand.entry.id, prefix)) continue;
        if (std.mem.eql(u8, cand.entry.id[prefix.len..], patch_entry.category)) {
            return true;
        }
    }
    return false;
}

pub fn mergeFeedEntries(
    a: Allocator,
    snapshots: [3]FeedSnapshot,
    channels: home_tiles.NewsChannels,
    max_count: usize,
) ![]CarouselEntry {
    if (max_count == 0) return &.{};
    const feeds = [_]Feed{ .official_news, .java_patch_notes, .zh_minecraft_wiki };

    var list: std.ArrayList(CarouselEntry) = .empty;
    var has_any_cover = false;
    for (feeds) |feed| {
        if (!feed.isEnabled(channels)) continue;
        const entries = snapshots[@backingInt(feed)].entries;
        for (entries, 0..) |entry, idx| {
            if (hasCoverImage(entry)) has_any_cover = true;
            try list.append(a, .{
                .feed = feed,
                .entry = entry,
                .feed_index = idx,
            });
        }
    }
    if (list.items.len == 0) return &.{};

    // Prefer entries with cover art before deduplicating so a coverless wiki
    // entry never suppresses a patch-notes entry that has cover art.
    if (has_any_cover) {
        var write_idx: usize = 0;
        for (list.items) |item| {
            if (hasCoverImage(item.entry)) {
                list.items[write_idx] = item;
                write_idx += 1;
            }
        }
        list.shrinkRetainingCapacity(write_idx);
    }

    if (channels.zh_minecraft_wiki and channels.java_patch_notes) {
        var write_idx: usize = 0;
        for (list.items) |item| {
            if (item.feed == .java_patch_notes and isDuplicatedByZhWiki(item.entry, list.items)) {
                continue;
            }
            list.items[write_idx] = item;
            write_idx += 1;
        }
        list.shrinkRetainingCapacity(write_idx);
    }

    const SortCtx = struct {
        fn lessThan(_: @This(), lhs: CarouselEntry, rhs: CarouselEntry) bool {
            const lhs_dated = lhs.entry.date.len > 0;
            const rhs_dated = rhs.entry.date.len > 0;
            if (lhs_dated != rhs_dated) return lhs_dated;
            if (lhs_dated) {
                const ord = std.mem.order(u8, rhs.entry.date, lhs.entry.date);
                if (ord != .eq) return ord == .lt;
            }
            if (lhs.feed_index != rhs.feed_index) return lhs.feed_index < rhs.feed_index;
            return @backingInt(lhs.feed) < @backingInt(rhs.feed);
        }
    };
    std.mem.sort(CarouselEntry, list.items, SortCtx{}, SortCtx.lessThan);
    if (list.items.len > max_count) {
        list.shrinkRetainingCapacity(max_count);
    }
    return list.toOwnedSlice(a);
}

const FeedJob = struct {
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    feed: Feed,
    cache_root: ?[]const u8,
    cache_mode: cache_client.Mode,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    future: ?std.Io.Future(void) = null,
    entries: ?[]const Entry = null,

    fn create(io: std.Io, feed: Feed, cache_root: ?[]const u8, cache_mode: cache_client.Mode) !*FeedJob {
        const job = try std.heap.page_allocator.create(FeedJob);
        errdefer std.heap.page_allocator.destroy(job);
        job.* = .{
            .arena = .init(std.heap.page_allocator),
            .io = io,
            .feed = feed,
            .cache_root = null,
            .cache_mode = cache_mode,
        };
        errdefer job.arena.deinit();
        if (cache_root) |root| {
            job.cache_root = try job.arena.allocator().dupe(u8, root);
        }
        return job;
    }

    fn run(self: *FeedJob) void {
        defer self.done.store(true, .release);
        if (self.cancel.load(.acquire)) return;
        self.fetch() catch {};
    }

    fn fetch(self: *FeedJob) !void {
        const a = self.arena.allocator();
        const request: http.Request = .{
            .url = self.feed.url(),
            .max_response_bytes = max_feed_bytes,
            .timeout_ms = 12_000,
            .cancel = &self.cancel,
            .require_public_address = true,
            .headers = &.{.{ .name = "User-Agent", .value = content_transport.user_agent }},
        };
        var response = if (self.cache_root) |root| blk: {
            const client: cache_client.Client = .{
                .allocator = a,
                .io = self.io,
                .root = root,
                .backend = .{ .context = self, .execute = execute },
            };
            break :blk try client.execute(request, self.cache_mode, "public-news");
        } else try execute(self, request);
        defer response.deinit();
        if (response.status != 200 or self.cancel.load(.acquire)) return error.NewsUnavailable;
        const parsed = try parseFeed(a, self.feed, response.body);
        if (!self.cancel.load(.acquire)) {
            self.entries = parsed;
        }
    }

    fn execute(context: ?*anyopaque, request: http.Request) anyerror!http.Response {
        const self: *FeedJob = @ptrCast(@alignCast(context.?));
        var client = try http.Client.init(self.arena.allocator(), self.io, .{});
        defer client.deinit();
        return client.execute(request);
    }

    fn destroy(self: *FeedJob) void {
        self.arena.deinit();
        std.heap.page_allocator.destroy(self);
    }
};

fn imageCacheFilename(url: []const u8) [68]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(url, &digest, .{});
    return (std.fmt.bytesToHex(digest, .lower) ++ ".img").*;
}

fn isImageCacheName(name: []const u8) bool {
    if (name.len != 68 or !std.mem.endsWith(u8, name, ".img")) return false;
    for (name[0..64]) |c| {
        if (!(c >= '0' and c <= '9') and !(c >= 'a' and c <= 'f')) return false;
    }
    return true;
}

const DiskImageCandidate = struct {
    name: [68]u8,
    size: u64,
    modified: i128,

    fn lessThan(_: void, lhs: DiskImageCandidate, rhs: DiskImageCandidate) bool {
        if (lhs.modified == rhs.modified) return std.mem.lessThan(u8, &lhs.name, &rhs.name);
        return lhs.modified < rhs.modified;
    }
};

fn pruneDiskImageDir(a: Allocator, io: std.Io, dir: std.Io.Dir, protected: ?[]const u8, count_limit: usize, byte_limit: usize) !void {
    var candidates: std.ArrayList(DiskImageCandidate) = .empty;
    defer candidates.deinit(a);
    var total: u64 = 0;
    var scanned: usize = 0;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |item| {
        scanned += 1;
        if (scanned > max_disk_image_scan) break;
        if (!isImageCacheName(item.name)) continue;
        if (protected) |name| if (std.mem.eql(u8, name, item.name)) continue;
        const stat = dir.statFile(io, item.name, .{ .follow_symlinks = false }) catch continue;
        if (stat.kind != .file) continue;
        try candidates.append(a, .{
            .name = item.name[0..68].*,
            .size = stat.size,
            .modified = stat.mtime.nanoseconds,
        });
        total = std.math.add(u64, total, stat.size) catch break;
    }
    std.mem.sort(DiskImageCandidate, candidates.items, {}, DiskImageCandidate.lessThan);
    var count = candidates.items.len;
    for (candidates.items) |item| {
        if (count <= count_limit and total <= byte_limit) break;
        dir.deleteFile(io, &item.name) catch {};
        count -= 1;
        total -|= item.size;
    }
}

fn loadDiskImage(a: Allocator, io: std.Io, root: []const u8, url: []const u8) !?[]u8 {
    const base = std.Io.Dir.cwd().openDir(io, root, .{}) catch |err| switch (err) {
        error.Canceled => return err,
        else => return null,
    };
    defer base.close(io);
    const dir = base.openDir(io, image_cache_subdir, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => return err,
        else => return null,
    };
    defer dir.close(io);
    const name = imageCacheFilename(url);
    const file = dir.openFile(io, &name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => return err,
        else => return null,
    };
    defer file.close(io);
    const stat = file.stat(io) catch |err| switch (err) {
        error.Canceled => return err,
        else => return null,
    };
    if (stat.kind != .file or stat.size == 0 or stat.size > max_thumb_bytes) return null;
    const now_ns: i128 = std.Io.Clock.real.now(io).nanoseconds;
    if (now_ns > stat.mtime.nanoseconds and now_ns - stat.mtime.nanoseconds > disk_image_max_age_ns) {
        return null;
    }
    const buf = try a.alloc(u8, @intCast(stat.size));
    errdefer a.free(buf);
    const read_len = file.readPositionalAll(io, buf, 0) catch |err| switch (err) {
        error.Canceled => return err,
        else => {
            a.free(buf);
            return null;
        },
    };
    if (read_len != buf.len) {
        a.free(buf);
        return null;
    }
    return buf;
}

fn removeDiskImage(io: std.Io, root: []const u8, url: []const u8) void {
    const base = std.Io.Dir.cwd().openDir(io, root, .{}) catch return;
    defer base.close(io);
    const dir = base.openDir(io, image_cache_subdir, .{ .follow_symlinks = false }) catch return;
    defer dir.close(io);
    const name = imageCacheFilename(url);
    dir.deleteFile(io, &name) catch {};
}

fn saveDiskImage(a: Allocator, io: std.Io, root: []const u8, url: []const u8, bytes: []const u8) void {
    if (bytes.len == 0 or bytes.len > max_thumb_bytes or bytes.len > max_disk_image_bytes) return;
    const base = std.Io.Dir.cwd().createDirPathOpen(io, root, .{ .permissions = atomic_store.privatePermissions(true) }) catch return;
    defer base.close(io);
    base.createDir(io, image_cache_subdir, atomic_store.privatePermissions(true)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return,
    };
    const dir = base.openDir(io, image_cache_subdir, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer dir.close(io);
    const name = imageCacheFilename(url);
    pruneDiskImageDir(a, io, dir, &name, max_disk_image_entries - 1, max_disk_image_bytes - bytes.len) catch {};
    atomic_store.writeAtomic(io, dir, &name, bytes, .{ .mode = .replace, .private = true }) catch {};
}

const ThumbJob = struct {
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    url: []const u8,
    cache_root: ?[]const u8,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    future: ?std.Io.Future(void) = null,
    bitmap: ?Thumbnail = null,

    fn create(io: std.Io, url: []const u8, cache_root: ?[]const u8) !*ThumbJob {
        const job = try std.heap.page_allocator.create(ThumbJob);
        errdefer std.heap.page_allocator.destroy(job);
        job.* = .{
            .arena = .init(std.heap.page_allocator),
            .io = io,
            .url = undefined,
            .cache_root = null,
        };
        errdefer job.arena.deinit();
        const a = job.arena.allocator();
        job.url = try a.dupe(u8, url);
        if (cache_root) |root| job.cache_root = try a.dupe(u8, root);
        return job;
    }

    fn run(self: *ThumbJob) void {
        defer self.done.store(true, .release);
        if (self.cancel.load(.acquire)) return;
        self.fetch() catch {};
    }

    fn fetch(self: *ThumbJob) !void {
        const a = self.arena.allocator();
        if (self.cache_root) |root| {
            if (try loadDiskImage(a, self.io, root, self.url)) |cached| {
                if (self.cancel.load(.acquire)) return;
                if (decodeThumbnail(a, self.io, cached)) |bitmap| {
                    if (!self.cancel.load(.acquire)) self.bitmap = bitmap;
                    return;
                } else |_| {
                    removeDiskImage(self.io, root, self.url);
                }
            }
        }
        const request: http.Request = .{
            .url = self.url,
            .max_response_bytes = max_thumb_bytes,
            .timeout_ms = 10_000,
            .cancel = &self.cancel,
            .require_public_address = true,
            .headers = &.{.{ .name = "User-Agent", .value = content_transport.user_agent }},
        };
        var response = try execute(self, request);
        defer response.deinit();
        if (response.status != 200 or self.cancel.load(.acquire)) return error.ThumbUnavailable;
        const bitmap = try decodeThumbnail(a, self.io, response.body);
        if (!self.cancel.load(.acquire)) {
            if (self.cache_root) |root| saveDiskImage(a, self.io, root, self.url, response.body);
            self.bitmap = bitmap;
        }
    }

    fn execute(context: ?*anyopaque, request: http.Request) anyerror!http.Response {
        const self: *ThumbJob = @ptrCast(@alignCast(context.?));
        var client = try http.Client.init(self.arena.allocator(), self.io, .{});
        defer client.deinit();
        return client.executeBinary(request);
    }

    fn destroy(self: *ThumbJob) void {
        self.arena.deinit();
        std.heap.page_allocator.destroy(self);
    }
};

const ThumbEntry = struct {
    url: []const u8,
    bitmap: ?*Thumbnail = null,
    failed: bool = false,
    touched: u64 = 0,
};

const HeroJob = struct {
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    url: []const u8,
    cache_root: ?[]const u8,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    future: ?std.Io.Future(void) = null,
    bitmap: ?*HeroImage = null,

    fn create(io: std.Io, url: []const u8, cache_root: ?[]const u8) !*HeroJob {
        const job = try std.heap.page_allocator.create(HeroJob);
        errdefer std.heap.page_allocator.destroy(job);
        job.* = .{
            .arena = .init(std.heap.page_allocator),
            .io = io,
            .url = undefined,
            .cache_root = null,
        };
        errdefer job.arena.deinit();
        const a = job.arena.allocator();
        job.url = try a.dupe(u8, url);
        if (cache_root) |root| job.cache_root = try a.dupe(u8, root);
        return job;
    }

    fn run(self: *HeroJob) void {
        defer self.done.store(true, .release);
        if (self.cancel.load(.acquire)) return;
        self.fetch() catch {};
    }

    fn fetch(self: *HeroJob) !void {
        const a = self.arena.allocator();
        if (self.cache_root) |root| {
            if (try loadDiskImage(a, self.io, root, self.url)) |cached| {
                if (self.cancel.load(.acquire)) return;
                if (decodeScaledImage(hero_w, hero_h, a, self.io, cached)) |bitmap| {
                    if (!self.cancel.load(.acquire)) self.bitmap = bitmap;
                    return;
                } else |_| {
                    removeDiskImage(self.io, root, self.url);
                }
            }
        }
        const request: http.Request = .{
            .url = self.url,
            .max_response_bytes = max_thumb_bytes,
            .timeout_ms = 12_000,
            .cancel = &self.cancel,
            .require_public_address = true,
            .headers = &.{.{ .name = "User-Agent", .value = content_transport.user_agent }},
        };
        var response = try execute(self, request);
        defer response.deinit();
        if (response.status != 200 or self.cancel.load(.acquire)) return error.ThumbUnavailable;
        const bitmap = try decodeScaledImage(hero_w, hero_h, a, self.io, response.body);
        if (!self.cancel.load(.acquire)) {
            if (self.cache_root) |root| saveDiskImage(a, self.io, root, self.url, response.body);
            self.bitmap = bitmap;
        }
    }

    fn execute(context: ?*anyopaque, request: http.Request) anyerror!http.Response {
        const self: *HeroJob = @ptrCast(@alignCast(context.?));
        var client = try http.Client.init(self.arena.allocator(), self.io, .{});
        defer client.deinit();
        return client.executeBinary(request);
    }

    fn destroy(self: *HeroJob) void {
        self.arena.deinit();
        std.heap.page_allocator.destroy(self);
    }
};

const HeroEntry = struct {
    url: []const u8,
    bitmap: ?*HeroImage = null,
    failed: bool = false,
    touched: u64 = 0,
};

const ArticleJob = struct {
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    url: []const u8,
    cache_root: ?[]const u8,
    cache_mode: cache_client.Mode,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    future: ?std.Io.Future(void) = null,
    blocks: ?[]const Block = null,

    fn create(io: std.Io, url: []const u8, cache_root: ?[]const u8, cache_mode: cache_client.Mode) !*ArticleJob {
        const job = try std.heap.page_allocator.create(ArticleJob);
        errdefer std.heap.page_allocator.destroy(job);
        job.* = .{
            .arena = .init(std.heap.page_allocator),
            .io = io,
            .url = undefined,
            .cache_root = null,
            .cache_mode = cache_mode,
        };
        errdefer job.arena.deinit();
        const a = job.arena.allocator();
        job.url = try a.dupe(u8, url);
        if (cache_root) |root| job.cache_root = try a.dupe(u8, root);
        return job;
    }

    fn run(self: *ArticleJob) void {
        defer self.done.store(true, .release);
        if (self.cancel.load(.acquire)) return;
        self.fetch() catch {};
    }

    fn fetch(self: *ArticleJob) !void {
        const a = self.arena.allocator();
        const request: http.Request = .{
            .url = self.url,
            .max_response_bytes = max_article_bytes,
            .timeout_ms = 12_000,
            .cancel = &self.cancel,
            .require_public_address = true,
            .headers = &.{.{ .name = "User-Agent", .value = content_transport.user_agent }},
        };
        var response = if (self.cache_root) |root| blk: {
            const client: cache_client.Client = .{
                .allocator = a,
                .io = self.io,
                .root = root,
                .backend = .{ .context = self, .execute = execute },
            };
            break :blk try client.execute(request, self.cache_mode, "public-news-articles");
        } else try execute(self, request);
        defer response.deinit();
        if (response.status != 200 or self.cancel.load(.acquire)) return error.ArticleUnavailable;
        const parsed = try parseArticleJson(a, response.body);
        if (!self.cancel.load(.acquire)) self.blocks = parsed;
    }

    fn execute(context: ?*anyopaque, request: http.Request) anyerror!http.Response {
        const self: *ArticleJob = @ptrCast(@alignCast(context.?));
        var client = try http.Client.init(self.arena.allocator(), self.io, .{});
        defer client.deinit();
        return client.execute(request);
    }

    fn destroy(self: *ArticleJob) void {
        self.arena.deinit();
        std.heap.page_allocator.destroy(self);
    }
};

const ArticleEntry = struct {
    url: []const u8,
    arena: ?std.heap.ArenaAllocator = null,
    blocks: []const Block = &.{},
    failed: bool = false,
    touched: u64 = 0,
};

const FeedState = struct {
    phase: Phase = .idle,
    arena: ?std.heap.ArenaAllocator = null,
    entries: []const Entry = &.{},
    last_fetched_ns: i96 = 0,
    job: ?*FeedJob = null,

    fn deinit(self: *FeedState, io: std.Io) void {
        if (self.job) |job| {
            job.cancel.store(true, .release);
            if (job.future) |*f| f.cancel(io);
            job.destroy();
            self.job = null;
        }
        if (self.arena) |*arena| {
            arena.deinit();
            self.arena = null;
        }
        self.entries = &.{};
        self.phase = .idle;
    }
};

pub const Manager = struct {
    allocator: Allocator,
    io: std.Io,
    cache_root: ?[]u8 = null,
    feeds: [3]FeedState = .{ .{}, .{}, .{} },
    thumbs: std.ArrayList(ThumbEntry) = .empty,
    active_thumbs: [max_concurrent_thumbs]?*ThumbJob = @splat(null),
    heroes: std.ArrayList(HeroEntry) = .empty,
    active_hero: ?*HeroJob = null,
    articles: std.ArrayList(ArticleEntry) = .empty,
    active_article: ?*ArticleJob = null,
    clock: u64 = 0,

    pub fn init(a: Allocator, io: std.Io, cache_root: ?[]const u8) !Manager {
        return .{
            .allocator = a,
            .io = io,
            .cache_root = if (cache_root) |root| try a.dupe(u8, root) else null,
        };
    }

    pub fn deinit(self: *Manager) void {
        self.cancelAll();
        for (&self.feeds) |*f| f.deinit(self.io);
        for (&self.active_thumbs) |*slot| {
            if (slot.*) |job| {
                job.cancel.store(true, .release);
                if (job.future) |*fut| fut.cancel(self.io);
                job.destroy();
                slot.* = null;
            }
        }
        for (self.thumbs.items) |entry| self.freeThumb(entry);
        self.thumbs.deinit(self.allocator);
        if (self.active_hero) |job| {
            job.cancel.store(true, .release);
            if (job.future) |*fut| fut.cancel(self.io);
            job.destroy();
            self.active_hero = null;
        }
        for (self.heroes.items) |entry| self.freeHero(entry);
        self.heroes.deinit(self.allocator);
        if (self.active_article) |job| {
            job.cancel.store(true, .release);
            if (job.future) |*fut| fut.cancel(self.io);
            job.destroy();
            self.active_article = null;
        }
        for (self.articles.items) |*entry| self.freeArticle(entry);
        self.articles.deinit(self.allocator);
        if (self.cache_root) |root| self.allocator.free(root);
        self.* = undefined;
    }

    pub fn cancelAll(self: *Manager) void {
        for (&self.feeds) |*f| {
            if (f.job) |job| job.cancel.store(true, .release);
        }
        for (&self.active_thumbs) |*slot| {
            if (slot.*) |job| job.cancel.store(true, .release);
        }
        if (self.active_hero) |job| job.cancel.store(true, .release);
        if (self.active_article) |job| job.cancel.store(true, .release);
    }

    pub fn isBusy(self: *const Manager) bool {
        for (self.feeds) |f| {
            if (f.job != null) return true;
        }
        for (self.active_thumbs) |slot| {
            if (slot != null) return true;
        }
        if (self.active_hero != null) return true;
        if (self.active_article != null) return true;
        return false;
    }

    pub fn snapshot(self: *const Manager, feed: Feed) FeedSnapshot {
        const f = &self.feeds[@backingInt(feed)];
        return .{
            .phase = f.phase,
            .entries = f.entries,
        };
    }

    pub fn ensureLoaded(self: *Manager, feed: Feed) void {
        const f = &self.feeds[@backingInt(feed)];
        if (f.job != null) return;
        const now = std.Io.Clock.awake.now(self.io).nanoseconds;
        if (f.phase == .idle or (f.phase == .ready and now - f.last_fetched_ns >= refresh_interval_ns)) {
            self.startFeed(feed, .prefer_cache);
        }
    }

    pub fn refresh(self: *Manager, feed: Feed) void {
        const f = &self.feeds[@backingInt(feed)];
        if (f.job != null) return;
        self.startFeed(feed, .revalidate);
    }

    fn startFeed(self: *Manager, feed: Feed, mode: cache_client.Mode) void {
        const f = &self.feeds[@backingInt(feed)];
        const job = FeedJob.create(self.io, feed, self.cache_root, mode) catch {
            if (f.entries.len == 0) f.phase = .failed;
            return;
        };
        job.future = self.io.concurrent(FeedJob.run, .{job}) catch {
            job.destroy();
            if (f.entries.len == 0) f.phase = .failed;
            return;
        };
        f.job = job;
        if (f.entries.len == 0) f.phase = .loading;
    }

    /// Reaps completed background feed and thumbnail jobs. Returns true if any
    /// state changed or background work is still active.
    pub fn tick(self: *Manager) bool {
        var changed = false;
        const now = std.Io.Clock.awake.now(self.io).nanoseconds;

        for (&self.feeds) |*f| {
            const job = f.job orelse continue;
            if (!job.done.load(.acquire)) continue;
            if (job.future) |*fut| fut.await(self.io);
            f.job = null;
            changed = true;
            if (job.entries) |entries| {
                // Transfer the job's arena ownership to FeedState so all slices remain valid.
                if (f.arena) |*old| old.deinit();
                f.arena = job.arena;
                f.entries = entries;
                f.phase = .ready;
                f.last_fetched_ns = now;
                std.heap.page_allocator.destroy(job);
            } else {
                job.destroy();
                if (f.entries.len == 0) {
                    f.phase = .failed;
                } else {
                    f.phase = .ready;
                }
            }
        }

        for (&self.active_thumbs) |*slot| {
            const job = slot.* orelse continue;
            if (!job.done.load(.acquire)) continue;
            if (job.future) |*fut| fut.await(self.io);
            slot.* = null;
            changed = true;
            self.storeThumbResult(job.url, job.bitmap);
            job.destroy();
        }

        if (self.active_hero) |job| {
            if (job.done.load(.acquire)) {
                if (job.future) |*fut| fut.await(self.io);
                self.active_hero = null;
                changed = true;
                self.storeHeroResult(job.url, job.bitmap);
                job.destroy();
            }
        }

        if (self.active_article) |job| {
            if (job.done.load(.acquire)) {
                if (job.future) |*fut| fut.await(self.io);
                self.active_article = null;
                changed = true;
                self.storeArticleResult(job);
            }
        }

        return changed or self.isBusy();
    }

    pub fn thumbnail(self: *Manager, url: []const u8) ?*const Thumbnail {
        self.clock +%= 1;
        for (self.thumbs.items) |*entry| {
            if (std.mem.eql(u8, entry.url, url)) {
                entry.touched = self.clock;
                return entry.bitmap;
            }
        }
        // Check if already fetching.
        for (self.active_thumbs) |slot| {
            if (slot) |job| {
                if (std.mem.eql(u8, job.url, url)) return null;
            }
        }
        // Start a new thumbnail job if a slot is free.
        for (&self.active_thumbs) |*slot| {
            if (slot.* != null) continue;
            const job = ThumbJob.create(self.io, url, self.cache_root) catch return null;
            job.future = self.io.concurrent(ThumbJob.run, .{job}) catch {
                job.destroy();
                return null;
            };
            slot.* = job;
            return null;
        }
        return null;
    }

    fn storeThumbResult(self: *Manager, url: []const u8, maybe_bitmap: ?Thumbnail) void {
        self.clock +%= 1;
        for (self.thumbs.items) |*entry| {
            if (std.mem.eql(u8, entry.url, url)) {
                entry.touched = self.clock;
                if (maybe_bitmap) |bmp| {
                    if (entry.bitmap) |existing| {
                        existing.* = bmp;
                    } else if (self.allocator.create(Thumbnail)) |ptr| {
                        ptr.* = bmp;
                        entry.bitmap = ptr;
                    } else |_| {}
                    entry.failed = false;
                } else {
                    entry.failed = true;
                }
                return;
            }
        }
        if (self.thumbs.items.len >= max_thumb_cache) {
            var victim: usize = 0;
            for (self.thumbs.items, 0..) |entry, i| {
                if (entry.touched < self.thumbs.items[victim].touched) victim = i;
            }
            self.freeThumb(self.thumbs.swapRemove(victim));
        }
        const owned_url = self.allocator.dupe(u8, url) catch return;
        const bitmap_ptr: ?*Thumbnail = if (maybe_bitmap) |bmp| blk: {
            const ptr = self.allocator.create(Thumbnail) catch {
                self.allocator.free(owned_url);
                return;
            };
            ptr.* = bmp;
            break :blk ptr;
        } else null;
        self.thumbs.append(self.allocator, .{
            .url = owned_url,
            .bitmap = bitmap_ptr,
            .failed = bitmap_ptr == null,
            .touched = self.clock,
        }) catch {
            self.allocator.free(owned_url);
            if (bitmap_ptr) |ptr| self.allocator.destroy(ptr);
        };
    }

    fn freeThumb(self: *Manager, entry: ThumbEntry) void {
        self.allocator.free(entry.url);
        if (entry.bitmap) |bmp| self.allocator.destroy(bmp);
    }

    pub fn heroImage(self: *Manager, url: []const u8) ?*const HeroImage {
        self.clock +%= 1;
        for (self.heroes.items) |*entry| {
            if (std.mem.eql(u8, entry.url, url)) {
                entry.touched = self.clock;
                return entry.bitmap;
            }
        }
        if (self.active_hero) |job| {
            if (std.mem.eql(u8, job.url, url)) return null;
            job.cancel.store(true, .release);
            return null;
        }
        const job = HeroJob.create(self.io, url, self.cache_root) catch return null;
        job.future = self.io.concurrent(HeroJob.run, .{job}) catch {
            job.destroy();
            return null;
        };
        self.active_hero = job;
        return null;
    }

    fn storeHeroResult(self: *Manager, url: []const u8, maybe_bitmap: ?*HeroImage) void {
        self.clock +%= 1;
        for (self.heroes.items) |*entry| {
            if (std.mem.eql(u8, entry.url, url)) {
                entry.touched = self.clock;
                if (maybe_bitmap) |bmp| {
                    if (entry.bitmap) |existing| {
                        existing.* = bmp.*;
                    } else if (self.allocator.create(HeroImage)) |ptr| {
                        ptr.* = bmp.*;
                        entry.bitmap = ptr;
                    } else |_| {}
                    entry.failed = false;
                } else {
                    entry.failed = true;
                }
                return;
            }
        }
        if (self.heroes.items.len >= max_hero_cache) {
            var victim: usize = 0;
            for (self.heroes.items, 0..) |entry, i| {
                if (entry.touched < self.heroes.items[victim].touched) victim = i;
            }
            self.freeHero(self.heroes.swapRemove(victim));
        }
        const owned_url = self.allocator.dupe(u8, url) catch return;
        const bitmap_ptr: ?*HeroImage = if (maybe_bitmap) |bmp| blk: {
            const ptr = self.allocator.create(HeroImage) catch {
                self.allocator.free(owned_url);
                return;
            };
            ptr.* = bmp.*;
            break :blk ptr;
        } else null;
        self.heroes.append(self.allocator, .{
            .url = owned_url,
            .bitmap = bitmap_ptr,
            .failed = bitmap_ptr == null,
            .touched = self.clock,
        }) catch {
            self.allocator.free(owned_url);
            if (bitmap_ptr) |ptr| self.allocator.destroy(ptr);
        };
    }

    fn freeHero(self: *Manager, entry: HeroEntry) void {
        self.allocator.free(entry.url);
        if (entry.bitmap) |bmp| self.allocator.destroy(bmp);
    }

    pub fn article(self: *Manager, content_url: []const u8) ArticleSnapshot {
        self.clock +%= 1;
        for (self.articles.items) |*entry| {
            if (std.mem.eql(u8, entry.url, content_url)) {
                entry.touched = self.clock;
                return .{
                    .phase = if (entry.failed) .failed else .ready,
                    .blocks = entry.blocks,
                };
            }
        }
        if (self.active_article) |job| {
            if (std.mem.eql(u8, job.url, content_url)) return .{ .phase = .loading };
            job.cancel.store(true, .release);
            return .{ .phase = .loading };
        }
        self.startArticle(content_url, .prefer_cache);
        return .{ .phase = .loading };
    }

    pub fn retryArticle(self: *Manager, content_url: []const u8) void {
        for (self.articles.items, 0..) |*entry, i| {
            if (std.mem.eql(u8, entry.url, content_url)) {
                var removed = self.articles.swapRemove(i);
                self.freeArticle(&removed);
                break;
            }
        }
        if (self.active_article) |job| {
            if (std.mem.eql(u8, job.url, content_url)) return;
            job.cancel.store(true, .release);
            return;
        }
        self.startArticle(content_url, .revalidate);
    }

    fn startArticle(self: *Manager, content_url: []const u8, mode: cache_client.Mode) void {
        const job = ArticleJob.create(self.io, content_url, self.cache_root, mode) catch return;
        job.future = self.io.concurrent(ArticleJob.run, .{job}) catch {
            job.destroy();
            return;
        };
        self.active_article = job;
    }

    fn storeArticleResult(self: *Manager, job: *ArticleJob) void {
        if (job.cancel.load(.acquire)) {
            job.destroy();
            return;
        }
        self.clock +%= 1;
        const url = job.url;
        for (self.articles.items) |*entry| {
            if (std.mem.eql(u8, entry.url, url)) {
                entry.touched = self.clock;
                if (job.blocks) |blocks| {
                    if (entry.arena) |*old| old.deinit();
                    entry.arena = job.arena;
                    entry.blocks = blocks;
                    entry.failed = false;
                    std.heap.page_allocator.destroy(job);
                } else {
                    entry.failed = true;
                    job.destroy();
                }
                return;
            }
        }
        if (self.articles.items.len >= max_article_cache) {
            var victim: usize = 0;
            for (self.articles.items, 0..) |entry, i| {
                if (entry.touched < self.articles.items[victim].touched) victim = i;
            }
            var removed = self.articles.swapRemove(victim);
            self.freeArticle(&removed);
        }
        const owned_url = self.allocator.dupe(u8, url) catch {
            job.destroy();
            return;
        };
        if (job.blocks) |blocks| {
            self.articles.append(self.allocator, .{
                .url = owned_url,
                .arena = job.arena,
                .blocks = blocks,
                .failed = false,
                .touched = self.clock,
            }) catch {
                self.allocator.free(owned_url);
                job.destroy();
                return;
            };
            std.heap.page_allocator.destroy(job);
        } else {
            job.destroy();
            self.articles.append(self.allocator, .{
                .url = owned_url,
                .arena = null,
                .blocks = &.{},
                .failed = true,
                .touched = self.clock,
            }) catch {
                self.allocator.free(owned_url);
            };
        }
    }

    fn freeArticle(self: *Manager, entry: *ArticleEntry) void {
        self.allocator.free(entry.url);
        if (entry.arena) |*arena| arena.deinit();
    }
};

fn decodeThumbnail(a: Allocator, io: std.Io, bytes: []const u8) !Thumbnail {
    const ptr = try decodeScaledImage(thumb_w, thumb_h, a, io, bytes);
    return ptr.*;
}

fn decodeScaledImage(comptime dst_w: usize, comptime dst_h: usize, a: Allocator, io: std.Io, bytes: []const u8) !*[dst_w * dst_h]dvui.Color.PMA {
    if (bytes.len < 12 or bytes.len > max_thumb_bytes) return error.InvalidThumb;
    var width: c_int = 0;
    var height: c_int = 0;
    var channels: c_int = 0;
    const is_webp = std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP");
    if (is_webp) {
        if (WebPGetInfo(bytes.ptr, bytes.len, &width, &height) == 0) return error.InvalidThumb;
    } else if (stbi_info_from_memory(bytes.ptr, @intCast(bytes.len), &width, &height, &channels) == 0) {
        return error.InvalidThumb;
    }
    if (width <= 0 or height <= 0 or width > 4096 or height > 4096) return error.InvalidThumb;
    const w: usize = @intCast(width);
    const h: usize = @intCast(height);

    const result = try a.create([dst_w * dst_h]dvui.Color.PMA);
    result.* = @splat(.{ .r = 0, .g = 0, .b = 0, .a = 255 });
    if (is_webp) {
        const rgba = try a.alloc(u8, w * h * 4);
        defer a.free(rgba);
        webp_decoder.rgbaInto(io, bytes, rgba, @intCast(w * 4)) catch |err| return if (err == error.Canceled) err else error.InvalidThumb;
        for (result, 0..) |*px, idx| {
            const at = coverSampleIndex(dst_w, dst_h, idx, w, h) * 4;
            const alpha: u16 = rgba[at + 3];
            px.* = .{
                .r = @intCast((@as(u16, rgba[at]) * alpha + 127) / 255),
                .g = @intCast((@as(u16, rgba[at + 1]) * alpha + 127) / 255),
                .b = @intCast((@as(u16, rgba[at + 2]) * alpha + 127) / 255),
                .a = @intCast(alpha),
            };
        }
    } else {
        const image = try dvui.Color.PMAImage.fromImageFile("news-thumb", a, bytes);
        defer a.free(image.pma);
        for (result, 0..) |*px, idx| {
            px.* = image.pma[coverSampleIndex(dst_w, dst_h, idx, w, h)];
        }
    }
    return result;
}

/// Center-crop cover sampling into `dst_w x dst_h`.
fn coverSampleIndex(comptime dst_w: usize, comptime dst_h: usize, idx: usize, src_w: usize, src_h: usize) usize {
    const dx = idx % dst_w;
    const dy = idx / dst_w;
    if (src_w * dst_h >= src_h * dst_w) {
        const crop_w = @max(1, src_h * dst_w / dst_h);
        const offset_x = (src_w -| crop_w) / 2;
        const sx = @min(src_w - 1, offset_x + dx * crop_w / dst_w);
        const sy = @min(src_h - 1, dy * src_h / dst_h);
        return sy * src_w + sx;
    } else {
        const crop_h = @max(1, src_w * dst_h / dst_w);
        const offset_y = (src_h -| crop_h) / 2;
        const sx = @min(src_w - 1, dx * src_w / dst_w);
        const sy = @min(src_h - 1, offset_y + dy * crop_h / dst_h);
        return sy * src_w + sx;
    }
}

fn jsonString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .string => |s| if (s.len > 0) s else null,
        else => null,
    };
}

fn jsonNestedString(obj: std.json.ObjectMap, key: []const u8, subkey: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .object => |sub| jsonString(sub, subkey),
        else => null,
    };
}

fn buildContentUrl(a: Allocator, raw: ?[]const u8) !?[]const u8 {
    const path = raw orelse return null;
    if (std.mem.startsWith(u8, path, "https://")) return try a.dupe(u8, path);
    if (std.mem.startsWith(u8, path, "/")) return try std.fmt.allocPrint(a, "{s}{s}", .{ content_base_url, path });
    return null;
}

fn buildV2ContentPathUrl(a: Allocator, raw: ?[]const u8) !?[]const u8 {
    const path = raw orelse return null;
    if (std.mem.startsWith(u8, path, "https://")) return try a.dupe(u8, path);
    if (std.mem.startsWith(u8, path, "/")) return try std.fmt.allocPrint(a, "{s}{s}", .{ content_base_url, path });
    if (path.len > 0) return try std.fmt.allocPrint(a, "{s}/v2/{s}", .{ content_base_url, path });
    return null;
}

fn cleanWhitespace(a: Allocator, raw: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var prev_space = true;
    for (raw) |ch| {
        if (ch == '\r' or ch == '\n' or ch == '\t' or ch == ' ') {
            if (!prev_space) {
                try out.append(a, ' ');
                prev_space = true;
            }
        } else {
            try out.append(a, ch);
            prev_space = false;
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') {
        _ = out.pop();
    }
    return out.toOwnedSlice(a);
}

pub fn parseFeed(a: Allocator, feed: Feed, body: []const u8) ![]const Entry {
    var parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidNewsJson;
    const entries_val = parsed.value.object.get("entries") orelse return error.InvalidNewsJson;
    if (entries_val != .array) return error.InvalidNewsJson;

    var list: std.ArrayList(Entry) = .empty;
    for (entries_val.array.items) |item| {
        if (list.items.len >= max_entries) break;
        if (item != .object) continue;
        const obj = item.object;
        const title = jsonString(obj, "title") orelse continue;
        const id = jsonString(obj, "id") orelse title;
        const raw_date = jsonString(obj, "date") orelse "";
        const date_slice = if (raw_date.len >= 10) raw_date[0..10] else raw_date;

        switch (feed) {
            .official_news => {
                const raw_text = jsonString(obj, "text") orelse "";
                const category = jsonString(obj, "category") orelse "Minecraft";
                const raw_img = jsonNestedString(obj, "newsPageImage", "url") orelse jsonNestedString(obj, "playPageImage", "url");
                const raw_link = jsonString(obj, "readMoreLink");
                const link = if (raw_link) |l| if (std.mem.startsWith(u8, l, "https://")) try a.dupe(u8, l) else null else null;
                try list.append(a, .{
                    .id = try a.dupe(u8, id),
                    .title = try a.dupe(u8, title),
                    .summary = try cleanWhitespace(a, raw_text),
                    .date = try a.dupe(u8, date_slice),
                    .category = try a.dupe(u8, category),
                    .image_url = try buildContentUrl(a, raw_img),
                    .link_url = link,
                });
            },
            .java_patch_notes => {
                const raw_text = jsonString(obj, "shortText") orelse "";
                const version = jsonString(obj, "version") orelse "";
                const kind = jsonString(obj, "type") orelse "";
                const category = if (version.len > 0) version else if (kind.len > 0) kind else "Java";
                const raw_img = jsonNestedString(obj, "image", "url");
                const raw_content_path = jsonString(obj, "contentPath");
                try list.append(a, .{
                    .id = try a.dupe(u8, id),
                    .title = try a.dupe(u8, title),
                    .summary = try cleanWhitespace(a, raw_text),
                    .date = try a.dupe(u8, date_slice),
                    .category = try a.dupe(u8, category),
                    .image_url = try buildContentUrl(a, raw_img),
                    .link_url = try a.dupe(u8, patch_notes_fallback_url),
                    .content_url = try buildV2ContentPathUrl(a, raw_content_path),
                });
            },
            .zh_minecraft_wiki => {
                const version = jsonString(obj, "version") orelse continue;
                const raw_text = jsonString(obj, "shortText") orelse "";
                const kind = jsonString(obj, "type") orelse "";
                const category = if (std.mem.eql(u8, kind, "release"))
                    "正式版"
                else if (std.mem.eql(u8, kind, "snapshot"))
                    "快照 / 测试版"
                else if (kind.len > 0)
                    kind
                else
                    "Java";
                const raw_img = jsonNestedString(obj, "image", "url");
                const encoded_ver = try percentEncodeComponent(a, version);
                try list.append(a, .{
                    .id = try std.fmt.allocPrint(a, "zh-wiki:{s}", .{version}),
                    .title = try std.fmt.allocPrint(a, "Java版 {s}", .{version}),
                    .summary = try cleanWhitespace(a, raw_text),
                    .date = try a.dupe(u8, date_slice),
                    .category = try a.dupe(u8, category),
                    .image_url = try buildContentUrl(a, raw_img),
                    .link_url = try std.fmt.allocPrint(a, "https://zh.minecraft.wiki/w/Java%E7%89%88{s}", .{encoded_ver}),
                    .content_url = try std.fmt.allocPrint(a, "https://zh.minecraft.wiki/api.php?action=parse&page=Java%E7%89%88{s}&prop=text&disableeditsection=1&disabletoc=1&redirects=1&format=json", .{encoded_ver}),
                });
            },
        }
    }
    return list.toOwnedSlice(a);
}

fn percentEncodeComponent(a: Allocator, input: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const hex = "0123456789ABCDEF";
    for (input) |ch| {
        const unreserved = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '~';
        if (unreserved) {
            try out.append(a, ch);
        } else {
            try out.appendSlice(a, &.{ '%', hex[ch >> 4], hex[ch & 0x0f] });
        }
    }
    return out.toOwnedSlice(a);
}

pub fn parseArticleJson(a: Allocator, body: []const u8) ![]const Block {
    var parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidArticleJson;
    if (jsonString(parsed.value.object, "body")) |html| {
        return parseHtmlBlocks(a, html);
    }
    if (parsed.value.object.get("parse")) |parse_val| {
        if (parse_val == .object) {
            if (jsonNestedString(parse_val.object, "text", "*")) |html| {
                return parseHtmlBlocks(a, html);
            }
        }
    }
    return &.{};
}

pub fn parseHtmlBlocks(a: Allocator, html: []const u8) ![]const Block {
    var blocks: std.ArrayList(Block) = .empty;
    var buf: std.ArrayList(u8) = .empty;
    var cur_kind: BlockKind = .paragraph;
    var cur_indent: u8 = 0;
    var cur_link: ?[]const u8 = null;
    var ul_depth: u8 = 0;
    var in_blockquote = false;
    var skip_depth: usize = 0;
    var prev_space = true;

    const flush = struct {
        fn run(
            alloc: Allocator,
            out_blocks: *std.ArrayList(Block),
            text_buf: *std.ArrayList(u8),
            kind: BlockKind,
            indent: u8,
            link: *?[]const u8,
            space_flag: *bool,
        ) !void {
            while (text_buf.items.len > 0 and (text_buf.items[text_buf.items.len - 1] == ' ' or text_buf.items[text_buf.items.len - 1] == '\n')) {
                _ = text_buf.pop();
            }
            if (text_buf.items.len > 0) {
                try out_blocks.append(alloc, .{
                    .kind = kind,
                    .text = try alloc.dupe(u8, text_buf.items),
                    .indent = indent,
                    .link_url = link.*,
                });
            }
            text_buf.clearRetainingCapacity();
            link.* = null;
            space_flag.* = true;
        }
    }.run;

    var i: usize = 0;
    while (i < html.len) {
        if (html[i] == '<') {
            const close = std.mem.indexOfScalarPos(u8, html, i + 1, '>') orelse break;
            const raw_tag = std.mem.trim(u8, html[i + 1 .. close], " \t\r\n");
            i = close + 1;
            if (raw_tag.len == 0 or raw_tag[0] == '!') continue;

            const is_closing = raw_tag[0] == '/';
            const tag_body = if (is_closing) std.mem.trim(u8, raw_tag[1..], " \t\r\n") else raw_tag;
            var name_end: usize = 0;
            while (name_end < tag_body.len and tag_body[name_end] != ' ' and tag_body[name_end] != '\t' and tag_body[name_end] != '/' and tag_body[name_end] != '\r' and tag_body[name_end] != '\n') : (name_end += 1) {}
            const tag_name = tag_body[0..name_end];

            if (eqlTag(tag_name, "script") or eqlTag(tag_name, "style") or eqlTag(tag_name, "table") or eqlTag(tag_name, "sup") or eqlTag(tag_name, "figure") or eqlTag(tag_name, "iframe")) {
                const self_closing = raw_tag[raw_tag.len - 1] == '/';
                if (is_closing) {
                    if (skip_depth > 0) skip_depth -= 1;
                } else if (!self_closing) {
                    skip_depth += 1;
                }
                continue;
            }
            if (skip_depth > 0) continue;

            if (eqlTag(tag_name, "h1")) {
                try flush(a, &blocks, &buf, cur_kind, cur_indent, &cur_link, &prev_space);
                cur_kind = if (is_closing) (if (in_blockquote) .quote else .paragraph) else .heading1;
                cur_indent = 0;
            } else if (eqlTag(tag_name, "h2")) {
                try flush(a, &blocks, &buf, cur_kind, cur_indent, &cur_link, &prev_space);
                cur_kind = if (is_closing) (if (in_blockquote) .quote else .paragraph) else .heading2;
                cur_indent = 0;
            } else if (eqlTag(tag_name, "h3") or eqlTag(tag_name, "h4") or eqlTag(tag_name, "h5") or eqlTag(tag_name, "h6")) {
                try flush(a, &blocks, &buf, cur_kind, cur_indent, &cur_link, &prev_space);
                cur_kind = if (is_closing) (if (in_blockquote) .quote else .paragraph) else .heading3;
                cur_indent = 0;
            } else if (eqlTag(tag_name, "p")) {
                try flush(a, &blocks, &buf, cur_kind, cur_indent, &cur_link, &prev_space);
                cur_kind = if (in_blockquote) .quote else .paragraph;
                cur_indent = 0;
            } else if (eqlTag(tag_name, "ul") or eqlTag(tag_name, "ol")) {
                try flush(a, &blocks, &buf, cur_kind, cur_indent, &cur_link, &prev_space);
                if (is_closing) {
                    if (ul_depth > 0) ul_depth -= 1;
                    cur_kind = if (in_blockquote) .quote else .paragraph;
                    cur_indent = 0;
                } else {
                    ul_depth +|= 1;
                }
            } else if (eqlTag(tag_name, "li")) {
                try flush(a, &blocks, &buf, cur_kind, cur_indent, &cur_link, &prev_space);
                if (is_closing) {
                    cur_kind = if (in_blockquote) .quote else .paragraph;
                    cur_indent = 0;
                } else {
                    cur_kind = .bullet;
                    cur_indent = ul_depth -| 1;
                }
            } else if (eqlTag(tag_name, "blockquote")) {
                try flush(a, &blocks, &buf, cur_kind, cur_indent, &cur_link, &prev_space);
                in_blockquote = !is_closing;
                cur_kind = if (in_blockquote) .quote else .paragraph;
                cur_indent = 0;
            } else if (eqlTag(tag_name, "br")) {
                if (buf.items.len > 0 and buf.items[buf.items.len - 1] != '\n') {
                    try buf.append(a, '\n');
                    prev_space = true;
                }
            } else if (eqlTag(tag_name, "hr")) {
                try flush(a, &blocks, &buf, cur_kind, cur_indent, &cur_link, &prev_space);
                try blocks.append(a, .{ .kind = .divider, .text = "" });
                cur_kind = if (in_blockquote) .quote else .paragraph;
                cur_indent = 0;
            } else if (eqlTag(tag_name, "code")) {
                if (!is_closing) {
                    try buf.append(a, '`');
                    prev_space = true;
                } else if (buf.items.len > 0 and buf.items[buf.items.len - 1] != '`') {
                    if (buf.items[buf.items.len - 1] == ' ') _ = buf.pop();
                    try buf.append(a, '`');
                    prev_space = false;
                }
            } else if (eqlTag(tag_name, "a") and !is_closing) {
                if (cur_link == null) {
                    if (extractHref(tag_body[name_end..])) |href| {
                        if (std.mem.startsWith(u8, href, "https://")) {
                            cur_link = try a.dupe(u8, href);
                        }
                    }
                }
            }
            continue;
        }

        if (skip_depth > 0) {
            i += 1;
            continue;
        }

        if (html[i] == '&') {
            if (decodeHtmlEntity(html[i..])) |decoded| {
                try appendNormalizedText(a, &buf, &prev_space, decoded.slice());
                i += decoded.consumed;
                continue;
            }
        }

        const ch = html[i];
        i += 1;
        if (ch == '\r' or ch == '\n' or ch == '\t' or ch == ' ') {
            if (!prev_space) {
                try buf.append(a, ' ');
                prev_space = true;
            }
        } else {
            try buf.append(a, ch);
            prev_space = false;
        }
    }

    try flush(a, &blocks, &buf, cur_kind, cur_indent, &cur_link, &prev_space);
    return blocks.toOwnedSlice(a);
}

fn eqlTag(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn extractHref(attrs: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i + 5 < attrs.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(attrs[i .. i + 4], "href")) {
            var j = i + 4;
            while (j < attrs.len and (attrs[j] == ' ' or attrs[j] == '\t')) : (j += 1) {}
            if (j >= attrs.len or attrs[j] != '=') continue;
            j += 1;
            while (j < attrs.len and (attrs[j] == ' ' or attrs[j] == '\t')) : (j += 1) {}
            if (j >= attrs.len) return null;
            const quote = attrs[j];
            if (quote == '"' or quote == '\'') {
                const start = j + 1;
                const end = std.mem.indexOfScalarPos(u8, attrs, start, quote) orelse return null;
                return attrs[start..end];
            }
        }
    }
    return null;
}

const DecodedEntity = struct {
    buf: [4]u8 = @splat(0),
    len: usize = 0,
    consumed: usize = 0,

    fn slice(self: *const DecodedEntity) []const u8 {
        return self.buf[0..self.len];
    }
};

fn decodeHtmlEntity(s: []const u8) ?DecodedEntity {
    const semi = std.mem.indexOfScalar(u8, s[0..@min(s.len, 12)], ';') orelse return null;
    const name = s[1..semi];
    var out: DecodedEntity = .{ .consumed = semi + 1 };
    const mapped: ?[]const u8 = if (std.mem.eql(u8, name, "amp"))
        "&"
    else if (std.mem.eql(u8, name, "lt"))
        "<"
    else if (std.mem.eql(u8, name, "gt"))
        ">"
    else if (std.mem.eql(u8, name, "quot"))
        "\""
    else if (std.mem.eql(u8, name, "apos") or std.mem.eql(u8, name, "#39"))
        "'"
    else if (std.mem.eql(u8, name, "nbsp"))
        " "
    else if (std.mem.eql(u8, name, "ndash"))
        "\xe2\x80\x93"
    else if (std.mem.eql(u8, name, "mdash"))
        "\xe2\x80\x94"
    else if (std.mem.eql(u8, name, "hellip"))
        "\xe2\x80\xa6"
    else if (std.mem.eql(u8, name, "lsquo"))
        "\xe2\x80\x98"
    else if (std.mem.eql(u8, name, "rsquo"))
        "\xe2\x80\x99"
    else if (std.mem.eql(u8, name, "ldquo"))
        "\xe2\x80\x9c"
    else if (std.mem.eql(u8, name, "rdquo"))
        "\xe2\x80\x9d"
    else
        null;

    if (mapped) |m| {
        @memcpy(out.buf[0..m.len], m);
        out.len = m.len;
        return out;
    }
    if (name.len >= 2 and name[0] == '#') {
        const cp = if (name[1] == 'x' or name[1] == 'X')
            std.fmt.parseInt(u21, name[2..], 16) catch return null
        else
            std.fmt.parseInt(u21, name[1..], 10) catch return null;
        out.len = std.unicode.utf8Encode(cp, &out.buf) catch return null;
        return out;
    }
    return null;
}

fn appendNormalizedText(a: Allocator, buf: *std.ArrayList(u8), prev_space: *bool, text: []const u8) !void {
    for (text) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
            if (!prev_space.*) {
                try buf.append(a, ' ');
                prev_space.* = true;
            }
        } else {
            try buf.append(a, ch);
            prev_space.* = false;
        }
    }
}

test "parseFeed parses official v2 news and java patch notes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const news_json =
        \\{"version":1,"entries":[{"id":"n1","title":"Deep Freeze","category":"Minecraft: Java Edition","date":"2026-12-08","text":"Ice caves\r\nand blocks.","newsPageImage":{"url":"/v2/images/a.png"},"readMoreLink":"https://www.minecraft.net/article/test"}]}
    ;
    const news = try parseFeed(a, .official_news, news_json);
    try std.testing.expectEqual(@as(usize, 1), news.len);
    try std.testing.expectEqualStrings("Deep Freeze", news[0].title);
    try std.testing.expectEqualStrings("Ice caves and blocks.", news[0].summary);
    try std.testing.expectEqualStrings("2026-12-08", news[0].date);
    try std.testing.expectEqualStrings("https://launchercontent.mojang.com/v2/images/a.png", news[0].image_url.?);
    try std.testing.expectEqualStrings("https://www.minecraft.net/article/test", news[0].link_url.?);

    const patch_json =
        \\{"version":1,"entries":[{"id":"p1","title":"Minecraft 26.4.1 RC1","version":"26.4.1-rc-1","type":"snapshot","date":"2026-12-10T10:08:56.000Z","shortText":"Bug fixes.","contentPath":"javaPatchNotes/26-4-1-rc-1.json","image":{"url":"/v2/images/b.jpg"}}]}
    ;
    const patches = try parseFeed(a, .java_patch_notes, patch_json);
    try std.testing.expectEqual(@as(usize, 1), patches.len);
    try std.testing.expectEqualStrings("26.4.1-rc-1", patches[0].category);
    try std.testing.expectEqualStrings("2026-12-10", patches[0].date);
    try std.testing.expectEqualStrings("https://launchercontent.mojang.com/v2/images/b.jpg", patches[0].image_url.?);
    try std.testing.expectEqualStrings("https://launchercontent.mojang.com/v2/javaPatchNotes/26-4-1-rc-1.json", patches[0].content_url.?);
}

test "parseHtmlBlocks handles Mojang omitted closing tags, nested lists, code, links and entities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const html =
        \\<p>Hello &amp; welcome!<p>Happy mining!<h1>Changes</h1><ul><li>Top item<ul><li>Nested <code>foo</code> item</ul><li>See <a href="https://bugs.mojang.com/browse/MC-1">MC-1</a></ul><blockquote><p>Note text</blockquote>
    ;
    const blocks = try parseHtmlBlocks(a, html);
    try std.testing.expectEqual(@as(usize, 7), blocks.len);
    try std.testing.expectEqual(BlockKind.paragraph, blocks[0].kind);
    try std.testing.expectEqualStrings("Hello & welcome!", blocks[0].text);
    try std.testing.expectEqual(BlockKind.paragraph, blocks[1].kind);
    try std.testing.expectEqualStrings("Happy mining!", blocks[1].text);
    try std.testing.expectEqual(BlockKind.heading1, blocks[2].kind);
    try std.testing.expectEqualStrings("Changes", blocks[2].text);
    try std.testing.expectEqual(BlockKind.bullet, blocks[3].kind);
    try std.testing.expectEqual(@as(u8, 0), blocks[3].indent);
    try std.testing.expectEqualStrings("Top item", blocks[3].text);
    try std.testing.expectEqual(BlockKind.bullet, blocks[4].kind);
    try std.testing.expectEqual(@as(u8, 1), blocks[4].indent);
    try std.testing.expectEqualStrings("Nested `foo` item", blocks[4].text);
    try std.testing.expectEqual(BlockKind.bullet, blocks[5].kind);
    try std.testing.expectEqualStrings("https://bugs.mojang.com/browse/MC-1", blocks[5].link_url.?);
    try std.testing.expectEqual(BlockKind.quote, blocks[6].kind);
    try std.testing.expectEqualStrings("Note text", blocks[6].text);
}

test "parseFeed and parseArticleJson support zh.minecraft.wiki MediaWiki responses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const patch_json =
        \\{"version":1,"entries":[{"id":"p1","title":"Minecraft 26.4.1 RC1","version":"26.4.1-rc-1","type":"snapshot","date":"2026-12-10T10:08:56.000Z","shortText":"Bug fixes.","image":{"url":"/v2/images/b.jpg"}}]}
    ;
    const wiki_entries = try parseFeed(a, .zh_minecraft_wiki, patch_json);
    try std.testing.expectEqual(@as(usize, 1), wiki_entries.len);
    try std.testing.expectEqualStrings("Java版 26.4.1-rc-1", wiki_entries[0].title);
    try std.testing.expect(std.mem.indexOf(u8, wiki_entries[0].content_url.?, "zh.minecraft.wiki/api.php") != null);

    const wiki_article =
        \\{"parse":{"title":"Java版26.4.1-rc-1","text":{"*":"<style>.a{}</style><table><tr><td>Infobox</td></tr></table><p><b>26.4.1-rc-1</b>是首个候选版<sup class=\"reference\">[1]</sup>。</p><h2>更改</h2><ul><li>支持5GB世界</li></ul>"}}}
    ;
    const blocks = try parseArticleJson(a, wiki_article);
    try std.testing.expectEqual(@as(usize, 3), blocks.len);
    try std.testing.expectEqualStrings("26.4.1-rc-1是首个候选版。", blocks[0].text);
    try std.testing.expectEqual(BlockKind.heading2, blocks[1].kind);
    try std.testing.expectEqualStrings("更改", blocks[1].text);
    try std.testing.expectEqual(BlockKind.bullet, blocks[2].kind);
    try std.testing.expectEqualStrings("支持5GB世界", blocks[2].text);
}

test "mergeFeedEntries merges enabled channels by date descending and caps count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const official = [_]Entry{
        .{ .id = "o1", .title = "Official New", .summary = "", .date = "2026-12-10", .category = "News" },
        .{ .id = "o2", .title = "Official Old", .summary = "", .date = "2026-12-01", .category = "News" },
    };
    const patches = [_]Entry{
        .{ .id = "p1", .title = "Patch Mid", .summary = "", .date = "2026-12-08", .category = "Java" },
        .{ .id = "p2", .title = "Patch Newest", .summary = "", .date = "2026-12-11", .category = "Java" },
    };
    const wiki = [_]Entry{
        .{ .id = "w1", .title = "Wiki Ignored", .summary = "", .date = "2026-12-12", .category = "Wiki" },
    };
    const snaps: [3]FeedSnapshot = .{
        .{ .phase = .ready, .entries = &official },
        .{ .phase = .ready, .entries = &patches },
        .{ .phase = .ready, .entries = &wiki },
    };
    const merged = try mergeFeedEntries(a, snaps, .{
        .official_news = true,
        .java_patch_notes = true,
        .zh_minecraft_wiki = false,
    }, 3);
    try std.testing.expectEqual(@as(usize, 3), merged.len);
    try std.testing.expectEqual(Feed.java_patch_notes, merged[0].feed);
    try std.testing.expectEqualStrings("p2", merged[0].entry.id);
    try std.testing.expectEqual(Feed.official_news, merged[1].feed);
    try std.testing.expectEqualStrings("o1", merged[1].entry.id);
    try std.testing.expectEqual(Feed.java_patch_notes, merged[2].feed);
    try std.testing.expectEqualStrings("p1", merged[2].entry.id);
}

test "mergeFeedEntries deduplicates patch notes against zh_minecraft_wiki and prefers cover images" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const official = [_]Entry{
        .{ .id = "o1", .title = "No Cover", .summary = "", .date = "2026-12-12", .category = "News", .image_url = null },
        .{ .id = "o2", .title = "Has Cover", .summary = "", .date = "2026-12-09", .category = "News", .image_url = "https://example.com/o2.jpg" },
    };
    const patches = [_]Entry{
        .{ .id = "p-dup", .title = "Minecraft 1.21.5", .summary = "", .date = "2026-12-11", .category = "1.21.5", .image_url = "https://example.com/v1.jpg" },
        .{ .id = "p-unique", .title = "Minecraft 1.21.4", .summary = "", .date = "2026-12-08", .category = "1.21.4", .image_url = "https://example.com/v0.jpg" },
    };
    const wiki = [_]Entry{
        .{ .id = "zh-wiki:1.21.5", .title = "Java版 1.21.5", .summary = "", .date = "2026-12-11", .category = "正式版", .image_url = "https://example.com/v1.jpg" },
    };
    const snaps: [3]FeedSnapshot = .{
        .{ .phase = .ready, .entries = &official },
        .{ .phase = .ready, .entries = &patches },
        .{ .phase = .ready, .entries = &wiki },
    };
    const merged = try mergeFeedEntries(a, snaps, .{
        .official_news = true,
        .java_patch_notes = true,
        .zh_minecraft_wiki = true,
    }, 5);
    try std.testing.expectEqual(@as(usize, 3), merged.len);
    try std.testing.expectEqual(Feed.zh_minecraft_wiki, merged[0].feed);
    try std.testing.expectEqualStrings("zh-wiki:1.21.5", merged[0].entry.id);
    try std.testing.expectEqual(Feed.official_news, merged[1].feed);
    try std.testing.expectEqualStrings("o2", merged[1].entry.id);
    try std.testing.expectEqual(Feed.java_patch_notes, merged[2].feed);
    try std.testing.expectEqualStrings("p-unique", merged[2].entry.id);
}

test "mergeFeedEntries keeps dated items sorted before undated and preserves patch cover over coverless wiki" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const official = [_]Entry{
        .{ .id = "o-old", .title = "Old", .summary = "", .date = "2026-12-01", .category = "News", .image_url = "https://example.com/o1.jpg" },
        .{ .id = "o-new", .title = "New", .summary = "", .date = "2026-12-12", .category = "News", .image_url = "https://example.com/o2.jpg" },
    };
    const patches = [_]Entry{
        .{ .id = "p-cover", .title = "Minecraft 1.21.5", .summary = "", .date = "2026-12-10", .category = "1.21.5", .image_url = "https://example.com/p.jpg" },
    };
    const wiki = [_]Entry{
        .{ .id = "zh-wiki:1.21.5", .title = "Java版 1.21.5", .summary = "", .date = "", .category = "正式版", .image_url = null },
        .{ .id = "zh-wiki:undated", .title = "Undated With Cover", .summary = "", .date = "", .category = "正式版", .image_url = "https://example.com/w.jpg" },
    };
    const snaps: [3]FeedSnapshot = .{
        .{ .phase = .ready, .entries = &official },
        .{ .phase = .ready, .entries = &patches },
        .{ .phase = .ready, .entries = &wiki },
    };
    const merged = try mergeFeedEntries(a, snaps, .{
        .official_news = true,
        .java_patch_notes = true,
        .zh_minecraft_wiki = true,
    }, 5);
    try std.testing.expectEqual(@as(usize, 4), merged.len);
    try std.testing.expectEqualStrings("o-new", merged[0].entry.id);
    try std.testing.expectEqualStrings("p-cover", merged[1].entry.id);
    try std.testing.expectEqualStrings("o-old", merged[2].entry.id);
    try std.testing.expectEqualStrings("zh-wiki:undated", merged[3].entry.id);
}

test "disk image cache persists, reloads, removes, and prunes by count" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    const url1 = "https://example.com/news/cover-1.png";
    const url2 = "https://example.com/news/cover-2.png";
    const url3 = "https://example.com/news/cover-3.png";
    try std.testing.expect((try loadDiskImage(a, io, root, url1)) == null);

    saveDiskImage(a, io, root, url1, "fake-image-payload-1");
    const loaded = (try loadDiskImage(a, io, root, url1)).?;
    defer a.free(loaded);
    try std.testing.expectEqualStrings("fake-image-payload-1", loaded);

    saveDiskImage(a, io, root, url2, "fake-image-payload-2");
    saveDiskImage(a, io, root, url3, "fake-image-payload-3");

    const base = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer base.close(io);
    const cache_dir = try base.openDir(io, image_cache_subdir, .{ .iterate = true });
    defer cache_dir.close(io);
    const protected = imageCacheFilename(url3);
    try pruneDiskImageDir(a, io, cache_dir, &protected, 1, max_disk_image_bytes);

    var remaining: usize = 0;
    var it = cache_dir.iterate();
    while (try it.next(io)) |item| {
        if (isImageCacheName(item.name)) remaining += 1;
    }
    // 1 non-protected + 1 protected = 2 remaining.
    try std.testing.expectEqual(@as(usize, 2), remaining);

    removeDiskImage(io, root, url3);
    try std.testing.expect((try loadDiskImage(a, io, root, url3)) == null);
}
