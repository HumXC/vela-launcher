//! Shared helpers for batch content resolution, update checking, and transactional installs.
const std = @import("std");
const config = @import("../../core/config.zig");
const curseforge_policy = @import("../../core/curseforge_policy.zig");
const credentials = @import("../../core/credentials.zig");
const content_state = @import("../../core/content_state.zig");
const fs = @import("../../core/content_fs.zig");
const instances = @import("../../core/instances.zig");
const manifest = @import("../../core/content_manifest.zig");
const providers = @import("../../core/content_providers.zig");
const transport = @import("../../core/content_transport.zig");
const clone = @import("../../core/pack_install.zig").clone;

const A = std.mem.Allocator;
const Io = std.Io;

pub const RemoteConfig = struct {
    curseforge: curseforge_policy.CurseForgePolicy = .{},
    allow_curseforge_remote: bool = false,
    download_connections: u16 = 8,
    transport_options: transport.Adapter.Options = .{},
    fixture_credential_store: ?credentials.Store = null,
};

pub fn remoteConfig(options: anytype) RemoteConfig {
    return .{
        .curseforge = options.curseforge,
        .allow_curseforge_remote = options.allow_curseforge_remote,
        .download_connections = options.download_connections,
        .transport_options = options.transport_options,
        .fixture_credential_store = options.fixture_credential_store,
    };
}

pub fn remotePolicy(cfg: RemoteConfig) providers.RemotePolicy {
    return .{
        .enabled = cfg.allow_curseforge_remote and cfg.curseforge.enabled and cfg.curseforge.terms_approved and cfg.transport_options.allow_curseforge,
        .approved_download_hosts = cfg.transport_options.approved_download_hosts,
    };
}

pub fn curseforgeAvailable(cfg: RemoteConfig) bool {
    const ref = cfg.curseforge.credential_ref orelse return false;
    return cfg.curseforge.enabled and cfg.curseforge.terms_approved and cfg.transport_options.allow_curseforge and credentials.validateReference(&ref);
}

pub fn compatibleForKind(version: providers.Version, mc_version: []const u8, loader: config.Loader, is_mod: bool) bool {
    if (is_mod) {
        if (loader == .vanilla) return false;
        return providers.compatible(version, .{ .minecraft_version = mc_version, .loader = loader });
    }
    for (version.minecraft_versions) |value| {
        if (std.mem.eql(u8, value, mc_version)) return true;
    }
    return false;
}

pub fn primaryFile(version: providers.Version) !providers.File {
    if (version.files.len == 0 or version.files.len > providers.max_items) return error.MissingFile;
    var chosen: ?providers.File = null;
    for (version.files) |file| {
        if (!config.validId(file.filename)) return error.UnsafePath;
        try providers.validateHashes(file.hashes);
        if (file.primary) {
            if (chosen != null) return error.MultiplePrimaryFiles;
            chosen = file;
        }
    }
    return chosen orelse version.files[0];
}

pub const CfSession = struct {
    vault: ?credentials.Vault = null,
    secret: ?credentials.Secret = null,
    adapter: ?transport.Adapter = null,

    pub fn open(self: *CfSession, io: Io, cancel: *const std.atomic.Value(bool), cfg: RemoteConfig) !void {
        errdefer self.deinit();
        const ref = cfg.curseforge.credential_ref orelse return error.ProviderDisabled;
        if (!curseforgeAvailable(cfg)) return error.ProviderDisabled;
        if (cancel.load(.acquire)) return error.Canceled;
        const store = cfg.fixture_credential_store orelse blk: {
            self.vault = try credentials.Vault.openDefault(io);
            break :blk self.vault.?.store();
        };
        if (cancel.load(.acquire)) return error.Canceled;
        self.secret = try store.get(std.heap.page_allocator, &ref);
        if (cancel.load(.acquire)) return error.Canceled;
        var transport_opts = cfg.transport_options;
        transport_opts.allow_curseforge = true;
        transport_opts.curseforge_download_key = self.secret.?.bytes;
        self.adapter = try transport.Adapter.init(std.heap.page_allocator, io, cancel, cfg.download_connections, transport_opts);
    }

    pub fn client(self: *CfSession) providers.CurseForgeClient {
        return .{
            .allocator = std.heap.page_allocator,
            .transport = self.adapter.?.providerTransport(),
            .user_agent = transport.user_agent,
            .options = .{ .enabled = true, .terms_approved = true, .api_key = self.secret.?.bytes },
        };
    }

    pub fn deinit(self: *CfSession) void {
        if (self.adapter) |*adapter| adapter.deinit();
        if (self.secret) |*secret| secret.deinit();
        if (self.vault) |*vault| vault.deinit();
        self.* = .{};
    }
};

pub const DownloadTransport = struct {
    vault: ?credentials.Vault = null,
    secret: ?credentials.Secret = null,
    adapter: ?transport.Adapter = null,

    pub fn open(self: *DownloadTransport, io: Io, cancel: *const std.atomic.Value(bool), cfg: RemoteConfig, needs_curseforge: bool) !*transport.Adapter {
        errdefer self.deinit();
        var transport_opts = cfg.transport_options;
        if (needs_curseforge and curseforgeAvailable(cfg)) {
            if (cfg.curseforge.credential_ref) |ref| {
                const store = cfg.fixture_credential_store orelse blk: {
                    self.vault = credentials.Vault.openDefault(io) catch null;
                    break :blk if (self.vault) |*v| v.store() else null;
                };
                if (store) |s| {
                    self.secret = s.get(std.heap.page_allocator, &ref) catch null;
                    if (self.secret) |*sec| transport_opts.curseforge_download_key = sec.bytes;
                }
            }
        }
        self.adapter = try transport.Adapter.init(std.heap.page_allocator, io, cancel, cfg.download_connections, transport_opts);
        return &self.adapter.?;
    }

    pub fn deinit(self: *DownloadTransport) void {
        if (self.adapter) |*adapter| adapter.deinit();
        if (self.secret) |*secret| secret.deinit();
        if (self.vault) |*vault| vault.deinit();
        self.* = .{};
    }
};

pub fn openInstanceGameDir(io: Io, paths: *const instances.Paths, instance: config.Instance) !?Io.Dir {
    const root = try fs.openAbsolute(io, paths.root);
    defer root.close(io);
    const minecraft = fs.child(root, io, ".minecraft", false, false) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer minecraft.close(io);
    const versions = fs.child(minecraft, io, "versions", false, false) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer versions.close(io);
    return fs.child(versions, io, instance.name, false, false) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

pub fn readInstanceManifest(a: A, io: Io, paths: *const instances.Paths, instance: config.Instance) !manifest.Manifest {
    const empty: manifest.Manifest = .{ .instance_id = instance.id, .pack_version = "local", .files = &.{} };
    const root = try fs.openAbsolute(io, paths.root);
    defer root.close(io);
    const vela = fs.child(root, io, ".vela", false, false) catch |err| switch (err) {
        error.FileNotFound => return try clone(manifest.Manifest, a, empty),
        else => return err,
    };
    defer vela.close(io);
    const entries = fs.child(vela, io, "instances", false, false) catch |err| switch (err) {
        error.FileNotFound => return try clone(manifest.Manifest, a, empty),
        else => return err,
    };
    defer entries.close(io);
    const metadata = fs.child(entries, io, instance.id, false, false) catch |err| switch (err) {
        error.FileNotFound => return try clone(manifest.Manifest, a, empty),
        else => return err,
    };
    defer metadata.close(io);
    const bytes = fs.read(a, metadata, io, "content.json", providers.max_json_bytes) catch |err| switch (err) {
        error.FileNotFound => return try clone(manifest.Manifest, a, empty),
        else => return err,
    };
    var parsed = try manifest.parse(a, bytes);
    defer parsed.deinit();
    if (!std.mem.eql(u8, parsed.value.instance_id, instance.id)) return error.InstanceMismatch;
    var result = try clone(manifest.Manifest, a, parsed.value);
    var game = try openInstanceGameDir(io, paths, instance);
    defer if (game) |*dir| dir.close(io);
    result.files = try content_state.observe(a, io, game, result.files);
    return result;
}

pub fn observeInstanceFiles(
    a: A,
    io: Io,
    paths: *const instances.Paths,
    instance: config.Instance,
    previous: manifest.Manifest,
    desired: manifest.Manifest,
    cancel: *const std.atomic.Value(bool),
) ![]const manifest.ObservedFile {
    var game = (try openInstanceGameDir(io, paths, instance)) orelse return &.{};
    defer game.close(io);
    var records: std.ArrayList(manifest.ObservedFile) = .empty;
    for ([_][]const manifest.ManagedFile{ previous.files, desired.files }) |files| {
        for (files) |file| {
            var seen = false;
            for (records.items) |record| {
                if (std.ascii.eqlIgnoreCase(file.path, record.path)) {
                    seen = true;
                    break;
                }
            }
            if (seen) continue;
            try fs.cancelled(io, cancel, null);
            const physical = try manifest.physicalPath(a, file);
            const found = (try fs.fingerprint(game, io, physical, cancel, null)) orelse continue;
            try records.append(a, .{
                .path = try a.dupe(u8, file.path),
                .regular = true,
                .size = found.size,
                .hashes = .{
                    .sha1 = try a.dupe(u8, &found.sha1),
                    .sha256 = try a.dupe(u8, &found.sha256),
                    .sha512 = try a.dupe(u8, &found.sha512),
                },
            });
        }
    }
    return try records.toOwnedSlice(a);
}
