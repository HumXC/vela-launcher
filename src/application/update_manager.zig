//! Asynchronous launcher update manager: shared release index/notes cache,
//! startup notification evaluation, and portable in-app download + self-replace.
const std = @import("std");
const builtin = @import("builtin");
const http = @import("../core/http_transport.zig");
const cache_client = @import("../core/http_cache_client.zig");
const download_mirror = @import("../core/download_mirror.zig");
const safe_archive = @import("../core/safe_archive.zig");
const content_transport = @import("../core/content_transport.zig");
const manifest = @import("../core/update_manifest.zig");
const diagnostic_log = @import("../core/diagnostic_log.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Phase = enum {
    idle,
    loading,
    ready,
    failed,
};

pub const InstallPhase = enum {
    idle,
    downloading,
    verifying,
    extracting,
    replacing,
    restart_required,
    failed,
};

pub const NotesSnapshot = struct {
    phase: Phase = .idle,
    notes: ?manifest.ReleaseNotes = null,
    failure: ?anyerror = null,
};

pub const InstallSnapshot = struct {
    phase: InstallPhase = .idle,
    tag: []const u8 = "",
    received: u64 = 0,
    total: ?u64 = null,
    failure: ?anyerror = null,
};

const MirrorConfig = struct {
    mode: download_mirror.GithubMode = .official,
    custom_buf: [512]u8 = @splat(0),
    custom_len: usize = 0,

    fn customSlice(self: *const MirrorConfig) []const u8 {
        return self.custom_buf[0..self.custom_len];
    }

    fn set(self: *MirrorConfig, mode: download_mirror.GithubMode, custom: []const u8) void {
        self.mode = mode;
        const n = @min(custom.len, self.custom_buf.len);
        @memcpy(self.custom_buf[0..n], custom[0..n]);
        self.custom_len = n;
    }
};

const FetchCtx = struct {
    allocator: Allocator,
    client: *const http.Client,
    mirror: MirrorConfig,
};

fn executeGithubNetwork(context: ?*anyopaque, request: http.Request) anyerror!http.Response {
    const ctx: *const FetchCtx = @ptrCast(@alignCast(context.?));
    if (request.method == .get and !request.sensitive) {
        if (try download_mirror.rewriteGithubSentinel(ctx.allocator, ctx.mirror.mode, ctx.mirror.customSlice(), request.url)) |mirror_url| {
            defer ctx.allocator.free(mirror_url);
            var mirror_req = request;
            mirror_req.url = mirror_url;
            mirror_req.follow_redirects = true;
            mirror_req.mirror = .official;
            mirror_req.content_mirror = .official;
            if (ctx.client.execute(mirror_req)) |resp| {
                if (resp.status == 200 or resp.status == 304) return resp;
                var discarded = resp;
                discarded.deinit();
                diagnostic_log.write(.warn, .download, "github_mirror_fallback status={d} url={s}", .{ resp.status, mirror_url });
            } else |err| {
                if (err == error.Canceled) return err;
                diagnostic_log.write(.warn, .download, "github_mirror_fallback error={s} url={s}", .{ @errorName(err), mirror_url });
            }
        }
    }
    var direct_req = request;
    direct_req.follow_redirects = true;
    direct_req.mirror = .official;
    direct_req.content_mirror = .official;
    return ctx.client.execute(direct_req);
}

fn fetchGithubText(
    a: Allocator,
    io: Io,
    cache_root: ?[]const u8,
    mirror: MirrorConfig,
    url: []const u8,
    max_bytes: usize,
    mode: cache_client.Mode,
    fallback_ttl_seconds: i64,
    cancel: *const std.atomic.Value(bool),
) ![]u8 {
    var client = try http.Client.init(a, io, .{});
    defer client.deinit();
    const ctx: FetchCtx = .{ .allocator = a, .client = &client, .mirror = mirror };
    const req: http.Request = .{
        .url = url,
        .max_response_bytes = max_bytes,
        .timeout_ms = 20_000,
        .cancel = cancel,
        .follow_redirects = true,
        .require_public_address = true,
        .headers = &.{.{ .name = "User-Agent", .value = content_transport.user_agent }},
    };
    var resp = if (cache_root) |root| blk: {
        const c_client: cache_client.Client = .{
            .allocator = a,
            .io = io,
            .root = root,
            .backend = .{ .context = @constCast(&ctx), .execute = executeGithubNetwork },
            .fallback_ttl_seconds = fallback_ttl_seconds,
        };
        break :blk try c_client.execute(req, mode, "public-updates");
    } else try executeGithubNetwork(@constCast(&ctx), req);
    defer resp.deinit();
    if (resp.status != 200) return error.UnexpectedHttpStatus;
    return a.dupe(u8, resp.body);
}

fn fetchGithubBinary(
    a: Allocator,
    client: *const http.Client,
    mirror: MirrorConfig,
    url: []const u8,
    max_bytes: usize,
    cancel: *const std.atomic.Value(bool),
    observer: ?http.Observer,
) ![]u8 {
    const req: http.Request = .{
        .url = url,
        .max_response_bytes = max_bytes,
        .timeout_ms = 120_000,
        .cancel = cancel,
        .observer = observer,
        .follow_redirects = true,
        .require_public_address = true,
        .mirror = .official,
        .content_mirror = .official,
        .headers = &.{.{ .name = "User-Agent", .value = content_transport.user_agent }},
    };
    if (try download_mirror.rewriteGithubSentinel(a, mirror.mode, mirror.customSlice(), url)) |mirror_url| {
        defer a.free(mirror_url);
        var mirror_req = req;
        mirror_req.url = mirror_url;
        if (client.executeBinary(mirror_req)) |resp| {
            var r = resp;
            defer r.deinit();
            if (r.status == 200) return r.takeBody(a);
            diagnostic_log.write(.warn, .download, "github_mirror_binary_fallback status={d} url={s}", .{ r.status, mirror_url });
        } else |err| {
            if (err == error.Canceled) return err;
            diagnostic_log.write(.warn, .download, "github_mirror_binary_fallback error={s} url={s}", .{ @errorName(err), mirror_url });
        }
    }
    var resp = try client.executeBinary(req);
    defer resp.deinit();
    if (resp.status != 200) return error.UnexpectedHttpStatus;
    return resp.takeBody(a);
}

const IndexJob = struct {
    allocator: Allocator,
    io: Io,
    cache_root: ?[]u8,
    mirror: MirrorConfig,
    mode: cache_client.Mode,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    future: ?Io.Future(void) = null,
    parsed: ?std.json.Parsed(manifest.Index) = null,
    failure: ?anyerror = null,

    fn run(self: *IndexJob) void {
        defer self.done.store(true, .release);
        const bytes = fetchGithubText(
            self.allocator,
            self.io,
            self.cache_root,
            self.mirror,
            manifest.index_url,
            manifest.max_index_bytes,
            self.mode,
            300, // 5 min fallback TTL
            &self.cancel,
        ) catch |err| {
            self.failure = err;
            return;
        };
        defer self.allocator.free(bytes);
        self.parsed = manifest.parseIndex(self.allocator, bytes) catch |err| {
            self.failure = err;
            return;
        };
    }

    fn destroy(self: *IndexJob) void {
        if (self.parsed) |*p| p.deinit();
        if (self.cache_root) |r| self.allocator.free(r);
        self.allocator.destroy(self);
    }
};

const NotesJob = struct {
    allocator: Allocator,
    io: Io,
    cache_root: ?[]u8,
    mirror: MirrorConfig,
    key: []u8,
    url: []u8,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    future: ?Io.Future(void) = null,
    parsed: ?std.json.Parsed(manifest.ReleaseNotes) = null,
    failure: ?anyerror = null,

    fn run(self: *NotesJob) void {
        defer self.done.store(true, .release);
        const bytes = fetchGithubText(
            self.allocator,
            self.io,
            self.cache_root,
            self.mirror,
            self.url,
            manifest.max_notes_bytes,
            .prefer_cache,
            24 * 60 * 60, // 24h fallback TTL for immutable release notes
            &self.cancel,
        ) catch |err| {
            self.failure = err;
            return;
        };
        defer self.allocator.free(bytes);
        self.parsed = manifest.parseNotes(self.allocator, bytes) catch |err| {
            self.failure = err;
            return;
        };
    }

    fn destroy(self: *NotesJob) void {
        if (self.parsed) |*p| p.deinit();
        if (self.cache_root) |r| self.allocator.free(r);
        self.allocator.free(self.key);
        self.allocator.free(self.url);
        self.allocator.destroy(self);
    }
};

const NotesCacheItem = struct {
    key: []u8,
    parsed: std.json.Parsed(manifest.ReleaseNotes),

    fn deinit(self: *NotesCacheItem, a: Allocator) void {
        a.free(self.key);
        self.parsed.deinit();
    }
};

const InstallJob = struct {
    allocator: Allocator,
    io: Io,
    stage_root: []u8,
    mirror: MirrorConfig,
    tag: []u8,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    phase: std.atomic.Value(u8) = .init(@intFromEnum(InstallPhase.downloading)),
    received: std.atomic.Value(u64) = .init(0),
    total: std.atomic.Value(u64) = .init(0),
    has_total: std.atomic.Value(bool) = .init(false),
    future: ?Io.Future(void) = null,
    failure: ?anyerror = null,

    fn reportProgress(ctx: ?*anyopaque, progress: http.Progress) void {
        const self: *InstallJob = @ptrCast(@alignCast(ctx.?));
        self.received.store(progress.received, .release);
        if (progress.total) |t| {
            self.total.store(t, .release);
            self.has_total.store(true, .release);
        }
    }

    fn run(self: *InstallJob) void {
        defer self.done.store(true, .release);
        self.execute() catch |err| {
            self.failure = err;
            self.phase.store(@intFromEnum(InstallPhase.failed), .release);
            return;
        };
        self.phase.store(@intFromEnum(InstallPhase.restart_required), .release);
    }

    fn execute(self: *InstallJob) !void {
        const a = self.allocator;
        const io = self.io;

        // Preflight: confirm the current executable directory is writable (portable install).
        const exe_path = try std.process.executablePathAlloc(io, a);
        defer a.free(exe_path);
        try verifyWritableExecutableDir(io, exe_path);

        const asset_name = try manifest.assetNameFor(a, self.tag, builtin.os.tag, builtin.cpu.arch);
        defer a.free(asset_name);
        const download_url = try manifest.assetDownloadUrl(a, self.tag, asset_name);
        defer a.free(download_url);
        const checksum_url = try manifest.assetChecksumUrl(a, self.tag, asset_name);
        defer a.free(checksum_url);

        var client = try http.Client.init(a, io, .{});
        defer client.deinit();

        // 1. Fetch official checksum file first (preferring official direct, mirror fallback).
        self.phase.store(@intFromEnum(InstallPhase.downloading), .release);
        const checksum_bytes = try fetchGithubBinary(a, &client, self.mirror, checksum_url, manifest.max_checksum_bytes, &self.cancel, null);
        defer a.free(checksum_bytes);
        const expected_hex = try manifest.parseSha256File(checksum_bytes, asset_name);

        // 2. Download release archive with live progress.
        const archive_bytes = try fetchGithubBinary(
            a,
            &client,
            self.mirror,
            download_url,
            256 * 1024 * 1024,
            &self.cancel,
            .{ .context = self, .report = reportProgress },
        );
        defer a.free(archive_bytes);

        // 3. Verify SHA-256 digest.
        self.phase.store(@intFromEnum(InstallPhase.verifying), .release);
        var digest: [32]u8 = undefined;
        Sha256.hash(archive_bytes, &digest, .{});
        const actual_hex = std.fmt.bytesToHex(digest, .lower);
        if (!std.mem.eql(u8, &actual_hex, &expected_hex)) return error.ChecksumMismatch;

        // 4. Write archive and extract into clean staging directory.
        self.phase.store(@intFromEnum(InstallPhase.extracting), .release);
        var nonce: [8]u8 = undefined;
        try Io.randomSecure(io, &nonce);
        const stage_name = try std.fmt.allocPrint(a, "upd-{s}", .{std.fmt.bytesToHex(nonce, .lower)});
        defer a.free(stage_name);

        var stage_base = try Dir.cwd().createDirPathOpen(io, self.stage_root, .{ .open_options = .{ .iterate = true } });
        defer stage_base.close(io);
        var stage_dir = try stage_base.createDirPathOpen(io, stage_name, .{ .open_options = .{ .iterate = true } });
        defer {
            stage_dir.close(io);
            stage_base.deleteTree(io, stage_name) catch {};
        }

        const archive_rel = try std.fmt.allocPrint(a, "{s}.pkg", .{stage_name});
        defer a.free(archive_rel);
        {
            const f = try stage_base.createFile(io, archive_rel, .{ .exclusive = true });
            defer f.close(io);
            try f.writeStreamingAll(io, archive_bytes);
        }
        defer stage_base.deleteFile(io, archive_rel) catch {};

        const archive_full = try std.fs.path.join(a, &.{ self.stage_root, archive_rel });
        defer a.free(archive_full);
        const format: safe_archive.Format = if (builtin.os.tag == .windows) .zip else .tar_gz;
        var extracted = try safe_archive.extract(a, io, archive_full, stage_dir, format, .{
            .max_archive_bytes = 256 * 1024 * 1024,
            .max_file_bytes = 256 * 1024 * 1024,
            .max_total_bytes = 512 * 1024 * 1024,
            .max_entries = 1024,
        }, &self.cancel);
        defer extracted.deinit(a);

        // Locate extracted executable inside the archive.
        const wanted_suffix = switch (builtin.os.tag) {
            .windows => "/vela.exe",
            .macos => "/Vela.app/Contents/MacOS/vela",
            else => "/vela",
        };
        var found_rel: ?[]const u8 = null;
        for (extracted.entries) |entry| {
            if (entry.kind != .file) continue;
            if (std.mem.endsWith(u8, entry.path, wanted_suffix) or std.mem.eql(u8, entry.path, wanted_suffix[1..])) {
                found_rel = entry.path;
                break;
            }
        }
        const rel_bin = found_rel orelse return error.MissingExecutableInArchive;

        // 5. Replace executable (or entire macOS .app bundle to preserve code signature).
        self.phase.store(@intFromEnum(InstallPhase.replacing), .release);
        if (comptime builtin.os.tag == .macos) {
            if (macosBundleRoot(exe_path)) |bundle_path| {
                const macos_suffix = "/Contents/MacOS/vela";
                if (!std.mem.endsWith(u8, rel_bin, macos_suffix)) return error.MissingExecutableInArchive;
                const src_bundle_rel = rel_bin[0 .. rel_bin.len - macos_suffix.len];
                try replaceMacosBundle(io, a, bundle_path, stage_dir, src_bundle_rel, extracted.entries);
                return;
            }
        }
        const new_bin_bytes = try stage_dir.readFileAlloc(io, rel_bin, a, .limited(256 * 1024 * 1024));
        defer a.free(new_bin_bytes);
        try replaceExecutable(io, a, exe_path, new_bin_bytes);
    }

    fn destroy(self: *InstallJob) void {
        self.allocator.free(self.stage_root);
        self.allocator.free(self.tag);
        self.allocator.destroy(self);
    }
};

fn macosBundleRoot(exe_path: []const u8) ?[]const u8 {
    if (builtin.os.tag != .macos) return null;
    const suffix = "/Contents/MacOS/vela";
    if (!std.mem.endsWith(u8, exe_path, suffix)) return null;
    const bundle = exe_path[0 .. exe_path.len - suffix.len];
    if (!std.mem.endsWith(u8, bundle, ".app")) return null;
    return bundle;
}

pub fn verifyWritableExecutableDir(io: Io, exe_path: []const u8) !void {
    if (std.mem.startsWith(u8, exe_path, "/nix/store/")) return error.ReadOnlyInstallation;
    const target_path = macosBundleRoot(exe_path) orelse exe_path;
    const parent = std.fs.path.dirname(target_path) orelse return error.ReadOnlyInstallation;
    var dir = Dir.cwd().openDir(io, parent, .{}) catch return error.ReadOnlyInstallation;
    defer dir.close(io);
    var nonce: [8]u8 = undefined;
    try Io.randomSecure(io, &nonce);
    var buf: [48]u8 = undefined;
    const probe = try std.fmt.bufPrint(&buf, ".vela-upd-probe-{s}", .{std.fmt.bytesToHex(nonce, .lower)});
    const file = dir.createFile(io, probe, .{ .exclusive = true }) catch return error.ReadOnlyInstallation;
    file.close(io);
    dir.deleteFile(io, probe) catch {};
}

fn replaceMacosBundle(
    io: Io,
    a: Allocator,
    bundle_path: []const u8,
    stage_dir: Dir,
    src_bundle_rel: []const u8,
    entries: []const safe_archive.Entry,
) !void {
    const parent = std.fs.path.dirname(bundle_path) orelse return error.ReadOnlyInstallation;
    const app_name = std.fs.path.basename(bundle_path);
    var dir = try Dir.cwd().openDir(io, parent, .{ .iterate = true });
    defer dir.close(io);

    var nonce: [8]u8 = undefined;
    try Io.randomSecure(io, &nonce);
    const hex = std.fmt.bytesToHex(nonce, .lower);
    const new_name = try std.fmt.allocPrint(a, ".vela-new-{s}.app", .{hex});
    defer a.free(new_name);
    const old_name = try std.fmt.allocPrint(a, ".vela-old-{s}.app", .{hex});
    defer a.free(old_name);

    {
        var new_bundle = try dir.createDirPathOpen(io, new_name, .{ .open_options = .{ .iterate = true } });
        errdefer dir.deleteTree(io, new_name) catch {};
        defer new_bundle.close(io);

        const prefix = try std.fmt.allocPrint(a, "{s}/", .{src_bundle_rel});
        defer a.free(prefix);

        for (entries) |entry| {
            if (!std.mem.startsWith(u8, entry.path, prefix)) continue;
            const sub = entry.path[prefix.len..];
            if (sub.len == 0) continue;
            if (entry.kind == .directory) {
                try new_bundle.createDirPath(io, sub);
            } else if (entry.kind == .file) {
                if (std.fs.path.dirname(sub)) |sub_parent| {
                    try new_bundle.createDirPath(io, sub_parent);
                }
                const bytes = try stage_dir.readFileAlloc(io, entry.path, a, .limited(256 * 1024 * 1024));
                defer a.free(bytes);
                const is_exec = std.mem.eql(u8, sub, "Contents/MacOS/vela");
                const perms: Io.File.Permissions = if (is_exec) .fromMode(0o755) else .fromMode(0o644);
                const f = try new_bundle.createFile(io, sub, .{ .exclusive = true, .permissions = perms });
                defer f.close(io);
                try f.writeStreamingAll(io, bytes);
                try f.sync(io);
            }
        }
    }
    errdefer dir.deleteTree(io, new_name) catch {};

    try dir.rename(app_name, dir, old_name, io);
    dir.rename(new_name, dir, app_name, io) catch |err| {
        dir.rename(old_name, dir, app_name, io) catch {};
        return err;
    };
    dir.deleteTree(io, old_name) catch {};
}

fn replaceExecutable(io: Io, a: Allocator, exe_path: []const u8, new_bytes: []const u8) !void {
    const parent = std.fs.path.dirname(exe_path) orelse return error.ReadOnlyInstallation;
    const base = std.fs.path.basename(exe_path);
    var dir = try Dir.cwd().openDir(io, parent, .{});
    defer dir.close(io);

    var nonce: [8]u8 = undefined;
    try Io.randomSecure(io, &nonce);
    const tmp_name = try std.fmt.allocPrint(a, ".vela-new-{s}.tmp", .{std.fmt.bytesToHex(nonce, .lower)});
    defer a.free(tmp_name);
    {
        const perms: Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o755);
        const f = try dir.createFile(io, tmp_name, .{ .exclusive = true, .permissions = perms });
        errdefer dir.deleteFile(io, tmp_name) catch {};
        defer f.close(io);
        try f.writeStreamingAll(io, new_bytes);
        try f.sync(io);
    }
    errdefer dir.deleteFile(io, tmp_name) catch {};

    if (builtin.os.tag == .windows) {
        const old_name = try std.fmt.allocPrint(a, "{s}.old", .{base});
        defer a.free(old_name);
        dir.deleteFile(io, old_name) catch {};
        try dir.rename(base, dir, old_name, io);
        dir.rename(tmp_name, dir, base, io) catch |err| {
            // Roll back original executable if moving the new binary fails.
            dir.rename(old_name, dir, base, io) catch {};
            return err;
        };
    } else {
        try dir.rename(tmp_name, dir, base, io);
    }
}

/// Best-effort startup cleanup for leftover `vela.exe.old` from a previous portable Windows update.
pub fn cleanupOldExecutable(io: Io, a: Allocator) void {
    if (builtin.os.tag != .windows) return;
    const exe_path = std.process.executablePathAlloc(io, a) catch return;
    defer a.free(exe_path);
    const parent = std.fs.path.dirname(exe_path) orelse return;
    const base = std.fs.path.basename(exe_path);
    const old_name = std.fmt.allocPrint(a, "{s}.old", .{base}) catch return;
    defer a.free(old_name);
    var dir = Dir.cwd().openDir(io, parent, .{}) catch return;
    defer dir.close(io);
    dir.deleteFile(io, old_name) catch {};
}

pub const Manager = struct {
    const max_notes_cache: usize = 16;

    allocator: Allocator,
    io: Io,
    cache_root: ?[]u8,
    stage_root: []u8,
    mirror: MirrorConfig = .{},

    index_phase: Phase = .idle,
    index_parsed: ?std.json.Parsed(manifest.Index) = null,
    index_failure: ?anyerror = null,
    index_job: ?*IndexJob = null,

    // Startup auto-check notification state (completely independent from update tiles).
    startup_notify_pending: bool = false,
    startup_notify_channel: manifest.Channel = .stable,
    notified_tag_buf: [128]u8 = @splat(0),
    notified_tag_len: usize = 0,
    ready_notification_pending: bool = false,

    // Localized release notes cache and single active notes fetch job.
    notes_cache: std.ArrayList(NotesCacheItem) = .empty,
    notes_job: ?*NotesJob = null,
    notes_failed_key: ?[]u8 = null,
    notes_failure: ?anyerror = null,

    // Active in-app portable update download/install job.
    install_job: ?*InstallJob = null,
    install_state: InstallSnapshot = .{},
    install_tag_buf: [128]u8 = @splat(0),
    install_tag_len: usize = 0,

    pub fn init(a: Allocator, io: Io, cache_root_in: []const u8) !Manager {
        const cache_root = try a.dupe(u8, cache_root_in);
        errdefer a.free(cache_root);
        const stage_root = try std.fs.path.join(a, &.{ cache_root, "update-stage" });
        errdefer a.free(stage_root);
        cleanupOldExecutable(io, a);
        return .{
            .allocator = a,
            .io = io,
            .cache_root = cache_root,
            .stage_root = stage_root,
        };
    }

    pub fn deinit(self: *Manager) void {
        if (self.index_job) |job| {
            job.cancel.store(true, .release);
            if (job.future) |*f| f.await(self.io);
            job.destroy();
            self.index_job = null;
        }
        if (self.notes_job) |job| {
            job.cancel.store(true, .release);
            if (job.future) |*f| f.await(self.io);
            job.destroy();
            self.notes_job = null;
        }
        if (self.install_job) |job| {
            job.cancel.store(true, .release);
            if (job.future) |*f| f.await(self.io);
            job.destroy();
            self.install_job = null;
        }
        if (self.index_parsed) |*p| p.deinit();
        for (self.notes_cache.items) |*item| item.deinit(self.allocator);
        self.notes_cache.deinit(self.allocator);
        if (self.notes_failed_key) |k| self.allocator.free(k);
        if (self.cache_root) |r| self.allocator.free(r);
        self.allocator.free(self.stage_root);
        self.* = undefined;
    }

    pub fn cancelAll(self: *Manager) void {
        if (self.index_job) |job| job.cancel.store(true, .release);
        if (self.notes_job) |job| job.cancel.store(true, .release);
        if (self.install_job) |job| job.cancel.store(true, .release);
    }

    pub fn setMirror(self: *Manager, mode: download_mirror.GithubMode, custom: []const u8) void {
        self.mirror.set(mode, custom);
    }

    /// Triggers the startup auto-check notification flow (only called when settings.auto_check_update is true).
    pub fn requestStartupCheck(self: *Manager, channel: manifest.Channel) void {
        self.startup_notify_channel = channel;
        self.startup_notify_pending = true;
        self.ensureIndex();
    }

    /// Returns a one-shot startup update notification tag if ready, clearing it immediately.
    pub fn takeStartupNotification(self: *Manager) ?[]const u8 {
        if (!self.ready_notification_pending or self.notified_tag_len == 0) return null;
        self.ready_notification_pending = false;
        return self.notified_tag_buf[0..self.notified_tag_len];
    }

    /// Ensures the shared release index has been fetched (never triggers startup notifications).
    pub fn ensureIndex(self: *Manager) void {
        if (self.index_job != null or self.index_phase == .ready) return;
        self.startIndexFetch(.prefer_cache);
    }

    /// Forces revalidation of the shared release index (never triggers startup notifications).
    pub fn refreshIndex(self: *Manager) void {
        if (self.index_job != null) return;
        self.startIndexFetch(.revalidate);
    }

    fn startIndexFetch(self: *Manager, mode: cache_client.Mode) void {
        const job = self.allocator.create(IndexJob) catch {
            self.index_phase = .failed;
            self.index_failure = error.OutOfMemory;
            return;
        };
        const root_copy = if (self.cache_root) |r| self.allocator.dupe(u8, r) catch {
            self.allocator.destroy(job);
            self.index_phase = .failed;
            self.index_failure = error.OutOfMemory;
            return;
        } else null;
        job.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .cache_root = root_copy,
            .mirror = self.mirror,
            .mode = mode,
        };
        job.future = self.io.concurrent(IndexJob.run, .{job}) catch |err| {
            job.destroy();
            self.index_phase = .failed;
            self.index_failure = err;
            return;
        };
        self.index_job = job;
        self.index_phase = .loading;
        self.index_failure = null;
    }

    pub fn releases(self: *const Manager) []const manifest.ReleaseEntry {
        return if (self.index_parsed) |p| p.value.releases else &.{};
    }

    pub fn evaluateChannel(self: *const Manager, channel: manifest.Channel) manifest.UpdateStatus {
        return manifest.evaluate(self.releases(), manifest.currentBuild(), channel);
    }

    pub fn ensureNotes(self: *Manager, entry: manifest.ReleaseEntry, preferred_lang: []const u8) void {
        const lang = manifest.selectNotesLang(entry, preferred_lang) orelse return;
        const key = std.fmt.allocPrint(self.allocator, "{s}_{s}", .{ entry.tag, lang }) catch return;
        defer self.allocator.free(key);

        for (self.notes_cache.items) |item| {
            if (std.mem.eql(u8, item.key, key)) return;
        }
        if (self.notes_job) |job| {
            if (std.mem.eql(u8, job.key, key)) return;
            return; // Wait for current notes job to finish before starting another.
        }
        if (self.notes_failed_key) |failed_key| {
            if (std.mem.eql(u8, failed_key, key)) return;
        }

        const url = manifest.notesUrl(self.allocator, entry.tag, lang) catch return;
        const key_owned = self.allocator.dupe(u8, key) catch {
            self.allocator.free(url);
            return;
        };
        const root_copy = if (self.cache_root) |r| self.allocator.dupe(u8, r) catch {
            self.allocator.free(url);
            self.allocator.free(key_owned);
            return;
        } else null;
        const job = self.allocator.create(NotesJob) catch {
            if (root_copy) |r| self.allocator.free(r);
            self.allocator.free(url);
            self.allocator.free(key_owned);
            return;
        };
        job.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .cache_root = root_copy,
            .mirror = self.mirror,
            .key = key_owned,
            .url = url,
        };
        job.future = self.io.concurrent(NotesJob.run, .{job}) catch {
            job.destroy();
            return;
        };
        self.notes_job = job;
    }

    pub fn retryNotes(self: *Manager, entry: manifest.ReleaseEntry, preferred_lang: []const u8) void {
        if (self.notes_failed_key) |k| {
            self.allocator.free(k);
            self.notes_failed_key = null;
            self.notes_failure = null;
        }
        self.ensureNotes(entry, preferred_lang);
    }

    pub fn notesFor(self: *const Manager, entry: manifest.ReleaseEntry, preferred_lang: []const u8) NotesSnapshot {
        const lang = manifest.selectNotesLang(entry, preferred_lang) orelse return .{ .phase = .ready, .notes = null };
        var key_buf: [192]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{s}_{s}", .{ entry.tag, lang }) catch return .{ .phase = .failed, .failure = error.InvalidReleaseEntry };
        for (self.notes_cache.items) |item| {
            if (std.mem.eql(u8, item.key, key)) {
                return .{ .phase = .ready, .notes = item.parsed.value };
            }
        }
        if (self.notes_job) |job| {
            if (std.mem.eql(u8, job.key, key)) return .{ .phase = .loading };
        }
        if (self.notes_failed_key) |failed_key| {
            if (std.mem.eql(u8, failed_key, key)) return .{ .phase = .failed, .failure = self.notes_failure };
        }
        return .{ .phase = .idle };
    }

    pub fn startInstall(self: *Manager, tag: []const u8) void {
        if (self.install_job != null or self.install_state.phase == .restart_required) return;
        if (!manifest.safeTag(tag)) {
            self.install_state = .{ .phase = .failed, .failure = error.InvalidReleaseEntry };
            return;
        }
        const tag_copy = self.allocator.dupe(u8, tag) catch {
            self.install_state = .{ .phase = .failed, .failure = error.OutOfMemory };
            return;
        };
        const stage_copy = self.allocator.dupe(u8, self.stage_root) catch {
            self.allocator.free(tag_copy);
            self.install_state = .{ .phase = .failed, .failure = error.OutOfMemory };
            return;
        };
        const job = self.allocator.create(InstallJob) catch {
            self.allocator.free(tag_copy);
            self.allocator.free(stage_copy);
            self.install_state = .{ .phase = .failed, .failure = error.OutOfMemory };
            return;
        };
        job.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .stage_root = stage_copy,
            .mirror = self.mirror,
            .tag = tag_copy,
        };
        job.future = self.io.concurrent(InstallJob.run, .{job}) catch |err| {
            job.destroy();
            self.install_state = .{ .phase = .failed, .failure = err };
            return;
        };
        const n = @min(tag.len, self.install_tag_buf.len);
        @memcpy(self.install_tag_buf[0..n], tag[0..n]);
        self.install_tag_len = n;
        self.install_job = job;
        self.install_state = .{
            .phase = .downloading,
            .tag = self.install_tag_buf[0..self.install_tag_len],
        };
    }

    pub fn cancelInstall(self: *Manager) void {
        if (self.install_job) |job| job.cancel.store(true, .release);
    }

    pub fn installSnapshot(self: *const Manager) InstallSnapshot {
        var snap = self.install_state;
        snap.tag = self.install_tag_buf[0..self.install_tag_len];
        if (self.install_job) |job| {
            snap.phase = @enumFromInt(job.phase.load(.acquire));
            snap.received = job.received.load(.acquire);
            snap.total = if (job.has_total.load(.acquire)) job.total.load(.acquire) else null;
        }
        return snap;
    }

    pub fn isBusy(self: *const Manager) bool {
        return self.index_job != null or self.notes_job != null or self.install_job != null;
    }

    pub fn tick(self: *Manager) void {
        if (self.index_job) |job| {
            if (job.done.load(.acquire)) {
                if (job.future) |*f| f.await(self.io);
                if (job.parsed) |parsed| {
                    if (self.index_parsed) |*old| old.deinit();
                    self.index_parsed = parsed;
                    job.parsed = null;
                    self.index_phase = .ready;
                    self.index_failure = null;
                } else {
                    self.index_phase = .failed;
                    self.index_failure = job.failure orelse error.UpdateCheckFailed;
                }
                job.destroy();
                self.index_job = null;
            }
        }

        if (self.startup_notify_pending and (self.index_phase == .ready or self.index_phase == .failed)) {
            self.startup_notify_pending = false;
            if (self.index_phase == .ready) {
                switch (self.evaluateChannel(self.startup_notify_channel)) {
                    .update_available => |entry| {
                        const already = self.notified_tag_len == entry.tag.len and
                            std.mem.eql(u8, self.notified_tag_buf[0..self.notified_tag_len], entry.tag);
                        if (!already) {
                            const n = @min(entry.tag.len, self.notified_tag_buf.len);
                            @memcpy(self.notified_tag_buf[0..n], entry.tag[0..n]);
                            self.notified_tag_len = n;
                            self.ready_notification_pending = true;
                        }
                    },
                    .up_to_date => {},
                }
            }
        }

        if (self.notes_job) |job| {
            if (job.done.load(.acquire)) {
                if (job.future) |*f| f.await(self.io);
                if (job.parsed) |parsed| {
                    if (self.notes_cache.items.len >= max_notes_cache) {
                        var oldest = self.notes_cache.orderedRemove(0);
                        oldest.deinit(self.allocator);
                    }
                    if (self.allocator.dupe(u8, job.key)) |key_copy| {
                        self.notes_cache.append(self.allocator, .{ .key = key_copy, .parsed = parsed }) catch {
                            self.allocator.free(key_copy);
                            var p = parsed;
                            p.deinit();
                        };
                        job.parsed = null;
                    } else |_| {
                        var p = parsed;
                        p.deinit();
                        job.parsed = null;
                    }
                } else {
                    if (self.notes_failed_key) |old| self.allocator.free(old);
                    self.notes_failed_key = self.allocator.dupe(u8, job.key) catch null;
                    self.notes_failure = job.failure orelse error.NotesLoadFailed;
                }
                job.destroy();
                self.notes_job = null;
            }
        }

        if (self.install_job) |job| {
            if (job.done.load(.acquire)) {
                if (job.future) |*f| f.await(self.io);
                if (job.failure) |err| {
                    self.install_state.phase = if (err == error.Canceled) .idle else .failed;
                    self.install_state.failure = if (err == error.Canceled) null else err;
                } else {
                    self.install_state.phase = .restart_required;
                    self.install_state.failure = null;
                }
                job.destroy();
                self.install_job = null;
            }
        }
    }
};
