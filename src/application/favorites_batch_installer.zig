//! Batch compatibility resolution and post-creation installation for favorited
//! mods, resource packs, and shaders.
const std = @import("std");
const config = @import("../core/config.zig");
const favorites = @import("../core/favorites.zig");
const instances = @import("../core/instances.zig");
const providers = @import("../core/content_providers.zig");
const manifest = @import("../core/content_manifest.zig");
const install = @import("../core/content_install.zig");
const fs = @import("../core/content_fs.zig");
const transport = @import("../core/content_transport.zig");
const credentials = @import("../core/credentials.zig");
const downloader = @import("../core/downloader.zig");
const http_transport = @import("../core/http_transport.zig");
const clone = @import("../core/pack_install.zig").clone;

const A = std.mem.Allocator;
const Io = std.Io;

pub const CurseForgePolicy = @import("../core/curseforge_policy.zig").CurseForgePolicy;

pub const Options = struct {
    lease: install.Lease,
    transport_options: transport.Adapter.Options = .{},
    curseforge: CurseForgePolicy = .{},
    fixture_credential_store: ?credentials.Store = null,
    allow_curseforge_remote: bool = false,
    download_connections: u16 = 8,
};

pub const ResolveStatus = enum {
    compatible,
    vanilla_mod_unsupported,
    incompatible,
    manual_only,
    provider_disabled,
    failed,
};

pub const ResolvedItem = struct {
    provider: favorites.Provider,
    kind: favorites.Kind,
    project_id: []const u8,
    name: []const u8,
    group_id: ?[]const u8 = null,
    status: ResolveStatus = .incompatible,
    version: ?providers.Version = null,
    failure: ?anyerror = null,
};

pub const ResolvePhase = enum { idle, working, ready, canceled };

pub const ResolveSnapshot = struct {
    phase: ResolvePhase = .idle,
    minecraft_version: []const u8 = "",
    loader: config.Loader = .vanilla,
    entries: []const ResolvedItem = &.{},
    checked: usize = 0,
    total: usize = 0,
};

pub const InstallTarget = struct {
    name: []const u8,
    kind: favorites.Kind,
    version: providers.Version,
};

pub const InstallPhase = enum { idle, working, complete, canceled };

pub const InstallSnapshot = struct {
    phase: InstallPhase = .idle,
    instance_name: []const u8 = "",
    total: usize = 0,
    completed: usize = 0,
    succeeded: usize = 0,
    skipped: usize = 0,
    failed: usize = 0,
    current_item: []const u8 = "",
    dismissed: bool = false,
};

pub fn computeSignature(doc: *const favorites.Document, mc_version: []const u8, loader: config.Loader) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(mc_version);
    h.update(&.{ 0, @intFromEnum(loader) });
    for (doc.items) |item| {
        if (!item.kind.supportsGrouping()) continue;
        h.update(&.{ @intFromEnum(item.provider), @intFromEnum(item.kind) });
        h.update(item.project_id);
        h.update(&.{0});
        h.update(item.name);
        h.update(&.{0});
        if (item.group_id) |gid| h.update(gid);
        h.update(&.{0});
    }
    return h.final();
}

fn remotePolicy(options: Options) providers.RemotePolicy {
    return .{
        .enabled = options.allow_curseforge_remote and options.curseforge.enabled and options.curseforge.terms_approved and options.transport_options.allow_curseforge,
        .approved_download_hosts = options.transport_options.approved_download_hosts,
    };
}

fn curseforgeAvailable(options: Options) bool {
    const ref = options.curseforge.credential_ref orelse return false;
    return options.curseforge.enabled and options.curseforge.terms_approved and options.transport_options.allow_curseforge and credentials.validateReference(&ref);
}

fn compatibleForKind(version: providers.Version, mc_version: []const u8, loader: config.Loader, kind: favorites.Kind) bool {
    if (kind == .mod) {
        if (loader == .vanilla) return false;
        return providers.compatible(version, .{ .minecraft_version = mc_version, .loader = loader });
    }
    for (version.minecraft_versions) |value| {
        if (std.mem.eql(u8, value, mc_version)) return true;
    }
    return false;
}

fn primaryFile(version: providers.Version) !providers.File {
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

fn folderForKind(kind: favorites.Kind) ![]const u8 {
    return switch (kind) {
        .mod => "mods",
        .resourcepack => "resourcepacks",
        .shader => "shaderpacks",
        .modpack => error.UnsupportedKind,
    };
}

const CfSession = struct {
    native: ?credentials.Native = null,
    secret: ?credentials.Secret = null,
    adapter: ?transport.Adapter = null,

    fn open(self: *CfSession, io: Io, cancel: *const std.atomic.Value(bool), options: Options) !void {
        errdefer self.deinit();
        const ref = options.curseforge.credential_ref orelse return error.ProviderDisabled;
        if (!curseforgeAvailable(options)) return error.ProviderDisabled;
        if (cancel.load(.acquire)) return error.Canceled;
        const store = options.fixture_credential_store orelse blk: {
            self.native = try credentials.Native.init();
            break :blk self.native.?.store();
        };
        if (cancel.load(.acquire)) return error.Canceled;
        self.secret = try store.get(std.heap.page_allocator, &ref);
        if (cancel.load(.acquire)) return error.Canceled;
        self.adapter = try transport.Adapter.init(std.heap.page_allocator, io, cancel, options.download_connections, options.transport_options);
    }

    fn deinit(self: *CfSession) void {
        if (self.secret) |*s| s.deinit();
        self.secret = null;
        if (self.adapter) |*a| a.deinit();
        self.adapter = null;
        if (self.native) |*n| n.deinit();
        self.native = null;
    }

    fn client(self: *CfSession) providers.CurseForgeClient {
        return .{
            .allocator = std.heap.page_allocator,
            .transport = self.adapter.?.providerTransport(),
            .user_agent = transport.user_agent,
            .options = .{ .enabled = true, .terms_approved = true, .api_key = self.secret.?.bytes },
        };
    }
};

const ResolveJob = struct {
    allocator: A,
    io: Io,
    arena: std.heap.ArenaAllocator,
    result_arena: std.heap.ArenaAllocator,
    options: Options,
    signature: u64,
    mc_version: []const u8,
    loader: config.Loader,
    items: []const favorites.Item,
    entries: []ResolvedItem = &.{},
    checked: std.atomic.Value(usize) = .init(0),
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    future: ?Io.Future(void) = null,
    next: ?*ResolveJob = null,

    fn create(a: A, io: Io, options: Options, signature: u64, mc_version: []const u8, loader: config.Loader, items: []const favorites.Item) !*ResolveJob {
        const self = try a.create(ResolveJob);
        errdefer a.destroy(self);
        self.* = .{
            .allocator = a,
            .io = io,
            .arena = .init(a),
            .result_arena = .init(std.heap.page_allocator),
            .options = options,
            .signature = signature,
            .mc_version = undefined,
            .loader = loader,
            .items = undefined,
        };
        errdefer self.arena.deinit();
        errdefer self.result_arena.deinit();
        const aa = self.arena.allocator();
        self.options.transport_options.approved_download_hosts = try clone([]const []const u8, aa, options.transport_options.approved_download_hosts);
        self.options.transport_options.http.proxy = try clone(?[]const u8, aa, options.transport_options.http.proxy);
        self.options.transport_options.http.ca_bundle = try clone(?[]const u8, aa, options.transport_options.http.ca_bundle);
        self.options.transport_options.cache_root = try clone(?[]const u8, aa, options.transport_options.cache_root);
        self.mc_version = try aa.dupe(u8, mc_version);
        var filtered: std.ArrayList(favorites.Item) = .empty;
        for (items) |item| {
            if (!item.kind.supportsGrouping()) continue;
            try filtered.append(aa, try clone(favorites.Item, aa, item));
        }
        self.items = try filtered.toOwnedSlice(aa);
        return self;
    }

    fn destroy(self: *ResolveJob) void {
        self.result_arena.deinit();
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    fn run(self: *ResolveJob) void {
        defer self.done.store(true, .release);
        const ra = self.result_arena.allocator();
        const entries = ra.alloc(ResolvedItem, self.items.len) catch return;
        self.entries = entries;

        var mr_adapter: ?transport.Adapter = null;
        defer if (mr_adapter) |*a| a.deinit();
        var cf_session: CfSession = .{};
        defer cf_session.deinit();
        var cf_attempted = false;
        var cf_error: ?anyerror = null;

        for (self.items, 0..) |item, i| {
            if (self.cancel.load(.acquire)) return;
            entries[i] = .{
                .provider = item.provider,
                .kind = item.kind,
                .project_id = item.project_id,
                .name = item.name,
                .group_id = item.group_id,
                .status = .incompatible,
            };
            defer self.checked.store(i + 1, .release);

            if (item.kind == .mod and self.loader == .vanilla) {
                entries[i].status = .vanilla_mod_unsupported;
                continue;
            }

            switch (item.provider) {
                .modrinth => {
                    if (mr_adapter == null) {
                        mr_adapter = transport.Adapter.init(std.heap.page_allocator, self.io, &self.cancel, self.options.download_connections, self.options.transport_options) catch |err| {
                            entries[i].status = .failed;
                            entries[i].failure = err;
                            continue;
                        };
                    }
                    self.resolveModrinth(ra, &mr_adapter.?, item, &entries[i]);
                },
                .curseforge => {
                    if (!curseforgeAvailable(self.options)) {
                        entries[i].status = .provider_disabled;
                        continue;
                    }
                    if (!cf_attempted) {
                        cf_attempted = true;
                        cf_session.open(self.io, &self.cancel, self.options) catch |err| {
                            cf_error = err;
                        };
                    }
                    if (cf_error) |err| {
                        entries[i].status = if (err == error.ProviderDisabled) .provider_disabled else .failed;
                        entries[i].failure = err;
                        continue;
                    }
                    self.resolveCurseForge(ra, &cf_session, item, &entries[i]);
                },
            }
        }
    }

    fn resolveModrinth(self: *ResolveJob, ra: A, adapter: *transport.Adapter, item: favorites.Item, out: *ResolvedItem) void {
        if (!providers.validToken(item.project_id)) {
            out.status = .failed;
            out.failure = error.InvalidId;
            return;
        }
        const url = std.fmt.allocPrint(std.heap.page_allocator, "https://api.modrinth.com/v2/project/{s}/version", .{item.project_id}) catch |err| {
            out.status = .failed;
            out.failure = err;
            return;
        };
        defer std.heap.page_allocator.free(url);
        const cb = adapter.providerTransport();
        const response = cb.get(cb.context, std.heap.page_allocator, .{ .url = url, .user_agent = transport.user_agent }) catch |err| {
            out.status = .failed;
            out.failure = err;
            return;
        };
        defer std.heap.page_allocator.free(response.body);
        if (response.status == 404) {
            out.status = .incompatible;
            return;
        }
        if (response.status != 200) {
            out.status = .failed;
            out.failure = if (response.status == 429) error.RateLimited else error.HttpFailure;
            return;
        }
        var parsed = providers.parseModrinthVersions(std.heap.page_allocator, response.body, false, null) catch |err| {
            out.status = .failed;
            out.failure = err;
            return;
        };
        defer parsed.deinit();

        var saw_manual = false;
        for (parsed.value.versions) |version| {
            if (!std.mem.eql(u8, version.project_id, item.project_id)) continue;
            if (!compatibleForKind(version, self.mc_version, self.loader, item.kind)) continue;
            const file = primaryFile(version) catch continue;
            if (file.download == .remote) {
                out.version = clone(providers.Version, ra, version) catch |err| {
                    out.status = .failed;
                    out.failure = err;
                    return;
                };
                out.status = .compatible;
                return;
            }
            saw_manual = true;
        }
        out.status = if (saw_manual) .manual_only else .incompatible;
    }

    fn resolveCurseForge(self: *ResolveJob, ra: A, session: *CfSession, item: favorites.Item, out: *ResolvedItem) void {
        const client = session.client();
        const filter: providers.Compatibility = .{
            .minecraft_version = self.mc_version,
            .loader = if (item.kind == .mod) self.loader else .vanilla,
        };
        const policy = remotePolicy(self.options);
        if (!policy.enabled) {
            out.status = .manual_only;
            return;
        }
        var parsed = client.authorizedVersions(item.project_id, filter, policy) catch |err| {
            out.status = .failed;
            out.failure = err;
            return;
        };
        defer parsed.deinit();

        var saw_manual = false;
        for (parsed.value.versions) |version| {
            if (version.provider != .curseforge or !std.mem.eql(u8, version.project_id, item.project_id)) continue;
            if (!compatibleForKind(version, self.mc_version, self.loader, item.kind)) continue;
            const file = primaryFile(version) catch continue;
            if (file.download == .remote) {
                out.version = clone(providers.Version, ra, version) catch |err| {
                    out.status = .failed;
                    out.failure = err;
                    return;
                };
                out.status = .compatible;
                return;
            }
            saw_manual = true;
        }
        out.status = if (saw_manual) .manual_only else .incompatible;
    }
};

const InstallJob = struct {
    allocator: A,
    io: Io,
    arena: std.heap.ArenaAllocator,
    paths: instances.Paths,
    instance: config.Instance,
    options: Options,
    targets: []const InstallTarget,
    completed: std.atomic.Value(usize) = .init(0),
    succeeded: std.atomic.Value(usize) = .init(0),
    skipped: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(usize) = .init(0),
    current_index: std.atomic.Value(usize) = .init(0),
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    future: ?Io.Future(void) = null,
    next: ?*InstallJob = null,

    fn create(a: A, io: Io, paths: *const instances.Paths, instance: config.Instance, options: Options, targets: []const InstallTarget) !*InstallJob {
        const self = try a.create(InstallJob);
        errdefer a.destroy(self);
        self.* = .{
            .allocator = a,
            .io = io,
            .arena = .init(a),
            .paths = paths.*,
            .instance = undefined,
            .options = options,
            .targets = undefined,
        };
        errdefer self.arena.deinit();
        const aa = self.arena.allocator();
        self.paths = try instances.Paths.init(aa, io, paths.root);
        self.paths.allocator = std.heap.page_allocator;
        self.instance = try clone(config.Instance, aa, instance);
        self.options.transport_options.approved_download_hosts = try clone([]const []const u8, aa, options.transport_options.approved_download_hosts);
        self.options.transport_options.http.proxy = try clone(?[]const u8, aa, options.transport_options.http.proxy);
        self.options.transport_options.http.ca_bundle = try clone(?[]const u8, aa, options.transport_options.http.ca_bundle);
        self.options.transport_options.cache_root = try clone(?[]const u8, aa, options.transport_options.cache_root);
        self.targets = try clone([]const InstallTarget, aa, targets);
        return self;
    }

    fn destroy(self: *InstallJob) void {
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    fn run(self: *InstallJob) void {
        defer self.done.store(true, .release);

        var adapter = transport.Adapter.init(std.heap.page_allocator, self.io, &self.cancel, self.options.download_connections, self.options.transport_options) catch {
            self.failed.store(self.targets.len, .release);
            self.completed.store(self.targets.len, .release);
            return;
        };
        defer adapter.deinit();

        for (self.targets, 0..) |target, i| {
            if (self.cancel.load(.acquire)) return;
            self.current_index.store(i, .release);
            const outcome = self.installOne(&adapter, target);
            switch (outcome) {
                .succeeded => _ = self.succeeded.fetchAdd(1, .acq_rel),
                .skipped => _ = self.skipped.fetchAdd(1, .acq_rel),
                .failed => _ = self.failed.fetchAdd(1, .acq_rel),
                .canceled => return,
            }
            self.completed.store(i + 1, .release);
        }
    }

    const OneOutcome = enum { succeeded, skipped, failed, canceled };

    fn installOne(self: *InstallJob, adapter: *transport.Adapter, target: InstallTarget) OneOutcome {
        var step_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer step_arena.deinit();
        const aa = step_arena.allocator();

        const file = primaryFile(target.version) catch return .failed;
        if (file.download != .remote) return .failed;
        const folder = folderForKind(target.kind) catch return .failed;
        const rel_path = std.fmt.allocPrint(aa, "{s}/{s}", .{ folder, file.filename }) catch return .failed;

        const previous = readInstanceManifest(aa, self.io, &self.paths, self.instance) catch return .failed;
        for (previous.files) |existing| {
            if ((existing.provider == target.version.provider and std.mem.eql(u8, existing.project_id, target.version.project_id)) or
                manifest.pathsCollide(existing.path, rel_path))
            {
                return .skipped;
            }
        }

        const record: manifest.ManagedFile = .{
            .path = rel_path,
            .provider = target.version.provider,
            .project_id = target.version.project_id,
            .version_id = target.version.id,
            .hashes = file.hashes,
            .size = file.size,
            .identity_provenance = .official_file,
            .standalone = true,
        };
        const install_file: manifest.InstallFile = .{
            .record = record,
            .download = file.download,
            .authorization = file.authorization,
        };

        var desired_files: std.ArrayList(manifest.ManagedFile) = .empty;
        desired_files.appendSlice(aa, previous.files) catch return .failed;
        desired_files.append(aa, record) catch return .failed;

        const desired: manifest.Manifest = .{
            .schema_version = manifest.schema_version,
            .instance_id = previous.instance_id,
            .pack_version = previous.pack_version,
            .files = desired_files.toOwnedSlice(aa) catch return .failed,
            .pack_membership = previous.pack_membership,
        };
        manifest.validate(desired) catch return .failed;

        const observed = observeInstanceFiles(aa, self.io, &self.paths, self.instance, previous, desired, &self.cancel) catch |err| {
            return if (err == error.Canceled or err == error.Cancelled) .canceled else .failed;
        };

        var plan = manifest.buildUpdatePlan(aa, previous, desired, observed, &.{}, .{
            .instance_id = self.instance.id,
            .instance_name = self.instance.name,
            .running = false,
        }) catch return .failed;
        defer plan.deinit();

        if (!plan.value.ready) return .failed;

        var report = install.execute(std.heap.page_allocator, self.io, .{
            .paths = &self.paths,
            .instance_id = self.instance.id,
            .instance_name = self.instance.name,
            .plan = plan.value,
            .files = &.{install_file},
            .lease = self.options.lease,
            .cancel = &self.cancel,
            .fetcher = adapter.fetcher(),
            .allow_curseforge_remote = self.options.allow_curseforge_remote,
            .approved_download_hosts = self.options.transport_options.approved_download_hosts,
        }) catch |err| {
            return if (err == error.Canceled or err == error.Cancelled) .canceled else .failed;
        };
        defer report.deinit();
        return if (report.committed) .succeeded else .failed;
    }
};

fn readInstanceManifest(a: A, io: Io, paths: *const instances.Paths, instance: config.Instance) !manifest.Manifest {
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
    return try clone(manifest.Manifest, a, parsed.value);
}

fn openInstanceGameDir(io: Io, paths: *const instances.Paths, instance: config.Instance) !?Io.Dir {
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

fn observeInstanceFiles(
    a: A,
    io: Io,
    paths: *const instances.Paths,
    instance: config.Instance,
    previous: manifest.Manifest,
    desired: manifest.Manifest,
    cancel: *const std.atomic.Value(bool),
) ![]const manifest.ObservedFile {
    const game = (try openInstanceGameDir(io, paths, instance)) orelse return &.{};
    defer game.close(io);
    var records: std.ArrayList(manifest.ObservedFile) = .empty;
    for ([_][]const manifest.ManagedFile{ previous.files, desired.files }) |files| for (files) |file| {
        var seen = false;
        for (records.items) |record| if (std.ascii.eqlIgnoreCase(file.path, record.path)) {
            seen = true;
            break;
        };
        if (seen) continue;
        try fs.cancelled(io, cancel, null);
        const physical = try manifest.physicalPath(a, file);
        const found = (try fs.fingerprint(game, io, physical, cancel, null)) orelse continue;
        try records.append(a, .{
            .path = try a.dupe(u8, file.path),
            .hashes = .{
                .sha1 = try a.dupe(u8, &found.sha1),
                .sha256 = try a.dupe(u8, &found.sha256),
                .sha512 = try a.dupe(u8, &found.sha512),
            },
            .size = found.size,
        });
    };
    return try records.toOwnedSlice(a);
}

const QueuedInstall = struct {
    arena: std.heap.ArenaAllocator,
    instance_id: []const u8,
    targets: []const InstallTarget,

    fn create(a: A, instance_id: []const u8, targets: []const InstallTarget) !*QueuedInstall {
        const self = try a.create(QueuedInstall);
        errdefer a.destroy(self);
        self.* = .{ .arena = .init(a), .instance_id = undefined, .targets = undefined };
        errdefer self.arena.deinit();
        const aa = self.arena.allocator();
        self.instance_id = try aa.dupe(u8, instance_id);
        self.targets = try clone([]const InstallTarget, aa, targets);
        return self;
    }

    fn destroy(self: *QueuedInstall, a: A) void {
        self.arena.deinit();
        a.destroy(self);
    }
};

pub const Controller = struct {
    allocator: A,
    io: Io,
    arena: std.heap.ArenaAllocator,
    paths: instances.Paths,
    options: Options,
    owned_connections: ?*http_transport.ConnectionPool = null,

    resolve_current: ?*ResolveJob = null,
    resolve_retired: ?*ResolveJob = null,
    resolve_result: ?*ResolveJob = null,

    queued: ?*QueuedInstall = null,

    install_current: ?*InstallJob = null,
    install_retired: ?*InstallJob = null,
    install_last_phase: InstallPhase = .idle,
    install_last_name: []u8 = &.{},
    install_last_total: usize = 0,
    install_last_succeeded: usize = 0,
    install_last_skipped: usize = 0,
    install_last_failed: usize = 0,
    install_dismissed: bool = false,

    pub fn init(a: A, io: Io, paths: *const instances.Paths, options: Options) !Controller {
        var arena: std.heap.ArenaAllocator = .init(a);
        errdefer arena.deinit();
        const aa = arena.allocator();
        const owned_paths = try instances.Paths.init(aa, io, paths.root);
        var owned_options = options;
        owned_options.transport_options.approved_download_hosts = try clone([]const []const u8, aa, options.transport_options.approved_download_hosts);
        owned_options.transport_options.http.proxy = try clone(?[]const u8, aa, options.transport_options.http.proxy);
        owned_options.transport_options.http.ca_bundle = try clone(?[]const u8, aa, options.transport_options.http.ca_bundle);
        owned_options.transport_options.cache_root = try clone(?[]const u8, aa, options.transport_options.cache_root);
        const pool = if (owned_options.transport_options.http.connections == null) try http_transport.ConnectionPool.create(a) else null;
        if (pool) |value| owned_options.transport_options.http.connections = value;
        return .{
            .allocator = a,
            .io = io,
            .arena = arena,
            .paths = owned_paths,
            .options = owned_options,
            .owned_connections = pool,
        };
    }

    pub fn deinit(self: *Controller) void {
        self.cancelAll();
        while (self.resolve_retired) |job| {
            self.resolve_retired = job.next;
            if (job.future) |*f| f.cancel(self.io);
            job.destroy();
        }
        if (self.resolve_result) |job| job.destroy();
        while (self.install_retired) |job| {
            self.install_retired = job.next;
            if (job.future) |*f| f.cancel(self.io);
            job.destroy();
        }
        if (self.queued) |q| q.destroy(self.allocator);
        if (self.install_last_name.len != 0) self.allocator.free(self.install_last_name);
        if (self.owned_connections) |pool| pool.destroy(self.allocator);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn configure(self: *Controller, policy: CurseForgePolicy, connections: u16) void {
        self.options.curseforge = policy;
        self.options.download_connections = @max(@as(u16, 1), @min(connections, 64));
    }

    pub fn isBusy(self: *const Controller) bool {
        return self.resolve_current != null or self.resolve_retired != null or
            self.install_current != null or self.install_retired != null;
    }

    pub fn isInstalling(self: *const Controller) bool {
        return self.install_current != null;
    }

    pub fn cancelResolve(self: *Controller) void {
        if (self.resolve_current) |job| {
            job.cancel.store(true, .release);
            job.next = self.resolve_retired;
            self.resolve_retired = job;
            self.resolve_current = null;
        }
    }

    pub fn cancelInstall(self: *Controller) void {
        if (self.install_current) |job| {
            job.cancel.store(true, .release);
            self.recordTerminalInstall(.canceled, job);
            job.next = self.install_retired;
            self.install_retired = job;
            self.install_current = null;
        }
    }

    pub fn cancelAll(self: *Controller) void {
        self.cancelResolve();
        self.cancelInstall();
        self.clearQueued();
    }

    pub fn ensureResolved(self: *Controller, doc: *const favorites.Document, mc_version: []const u8, loader: config.Loader) !void {
        if (mc_version.len == 0) return;
        const sig = computeSignature(doc, mc_version, loader);
        if (self.resolve_current) |job| {
            if (job.signature == sig) return;
        }
        if (self.resolve_result) |job| {
            if (job.signature == sig and self.resolve_current == null) return;
        }
        try self.startResolve(doc, sig, mc_version, loader);
    }

    pub fn refreshResolve(self: *Controller, doc: *const favorites.Document, mc_version: []const u8, loader: config.Loader) !void {
        if (mc_version.len == 0) return;
        const sig = computeSignature(doc, mc_version, loader);
        try self.startResolve(doc, sig, mc_version, loader);
    }

    fn startResolve(self: *Controller, doc: *const favorites.Document, sig: u64, mc_version: []const u8, loader: config.Loader) !void {
        const job = try ResolveJob.create(self.allocator, self.io, self.options, sig, mc_version, loader, doc.items);
        errdefer job.destroy();
        job.future = try self.io.concurrent(ResolveJob.run, .{job});
        self.cancelResolve();
        self.resolve_current = job;
    }

    pub fn resolveSnapshot(self: *const Controller) ResolveSnapshot {
        if (self.resolve_current) |job| {
            return .{
                .phase = .working,
                .minecraft_version = job.mc_version,
                .loader = job.loader,
                .checked = job.checked.load(.acquire),
                .total = job.items.len,
            };
        }
        if (self.resolve_result) |job| {
            return .{
                .phase = .ready,
                .minecraft_version = job.mc_version,
                .loader = job.loader,
                .entries = job.entries,
                .checked = job.items.len,
                .total = job.items.len,
            };
        }
        return .{};
    }

    pub fn queueForInstance(self: *Controller, instance_id: []const u8, targets: []const InstallTarget) !void {
        self.clearQueued();
        if (targets.len == 0) return;
        self.queued = try QueuedInstall.create(self.allocator, instance_id, targets);
    }

    pub fn queuedInstanceId(self: *const Controller) ?[]const u8 {
        return if (self.queued) |q| q.instance_id else null;
    }

    pub fn clearQueued(self: *Controller) void {
        if (self.queued) |q| q.destroy(self.allocator);
        self.queued = null;
    }

    pub fn startQueued(self: *Controller, instance: config.Instance) !void {
        const q = self.queued orelse return;
        if (!std.mem.eql(u8, q.instance_id, instance.id)) return;
        const targets = q.targets;
        try self.startInstall(instance, targets);
        self.clearQueued();
    }

    pub fn startInstall(self: *Controller, instance: config.Instance, targets: []const InstallTarget) !void {
        if (targets.len == 0) return;
        if (self.install_current != null) return error.Busy;
        const job = try InstallJob.create(self.allocator, self.io, &self.paths, instance, self.options, targets);
        errdefer job.destroy();
        job.future = try self.io.concurrent(InstallJob.run, .{job});
        self.install_current = job;
        self.install_dismissed = false;
        self.install_last_phase = .working;
    }

    pub fn dismissInstallBanner(self: *Controller) void {
        self.install_dismissed = true;
    }

    pub fn installSnapshot(self: *const Controller) InstallSnapshot {
        if (self.install_current) |job| {
            const idx = job.current_index.load(.acquire);
            const cur_name = if (idx < job.targets.len) job.targets[idx].name else "";
            return .{
                .phase = .working,
                .instance_name = job.instance.name,
                .total = job.targets.len,
                .completed = job.completed.load(.acquire),
                .succeeded = job.succeeded.load(.acquire),
                .skipped = job.skipped.load(.acquire),
                .failed = job.failed.load(.acquire),
                .current_item = cur_name,
                .dismissed = false,
            };
        }
        return .{
            .phase = self.install_last_phase,
            .instance_name = self.install_last_name,
            .total = self.install_last_total,
            .completed = self.install_last_total,
            .succeeded = self.install_last_succeeded,
            .skipped = self.install_last_skipped,
            .failed = self.install_last_failed,
            .dismissed = self.install_dismissed,
        };
    }

    fn recordTerminalInstall(self: *Controller, phase: InstallPhase, job: *const InstallJob) void {
        if (self.install_last_name.len != 0) self.allocator.free(self.install_last_name);
        self.install_last_name = self.allocator.dupe(u8, job.instance.name) catch &.{};
        self.install_last_phase = phase;
        self.install_last_total = job.targets.len;
        self.install_last_succeeded = job.succeeded.load(.acquire);
        self.install_last_skipped = job.skipped.load(.acquire);
        self.install_last_failed = job.failed.load(.acquire);
        self.install_dismissed = false;
    }

    pub fn tick(self: *Controller) void {
        var rlink = &self.resolve_retired;
        while (rlink.*) |job| {
            if (!job.done.load(.acquire)) {
                rlink = &job.next;
                continue;
            }
            if (job.future) |*f| f.await(self.io);
            rlink.* = job.next;
            job.destroy();
        }
        if (self.resolve_current) |job| {
            if (job.done.load(.acquire)) {
                if (job.future) |*f| f.await(self.io);
                self.resolve_current = null;
                if (job.cancel.load(.acquire)) {
                    job.destroy();
                } else {
                    if (self.resolve_result) |old| old.destroy();
                    self.resolve_result = job;
                }
            }
        }

        var ilink = &self.install_retired;
        while (ilink.*) |job| {
            if (!job.done.load(.acquire)) {
                ilink = &job.next;
                continue;
            }
            if (job.future) |*f| f.await(self.io);
            ilink.* = job.next;
            job.destroy();
        }
        if (self.install_current) |job| {
            if (job.done.load(.acquire)) {
                if (job.future) |*f| f.await(self.io);
                self.install_current = null;
                const phase: InstallPhase = if (job.cancel.load(.acquire)) .canceled else .complete;
                self.recordTerminalInstall(phase, job);
                job.destroy();
            }
        }
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

const TestLease = struct {
    fn acquire(_: ?*anyopaque, _: []const u8) anyerror!void {}
    fn recheck(_: ?*anyopaque, _: []const u8) anyerror!void {}
    fn release(_: ?*anyopaque, _: []const u8) void {}
    fn lease() install.Lease {
        return .{ .context = null, .acquire = acquire, .recheck = recheck, .release = release };
    }
};

const TestFixtureHttp = struct {
    const mod_bytes = "mod-payload-bytes";
    const rp_bytes = "pack-payload-bytes";

    fn respond(a: A, status: u16, payload: []const u8) !http_transport.Response {
        const body = try a.dupe(u8, payload);
        return .{ .allocator = a, .status = status, .body = body, .allocation = body };
    }

    fn execute(_: ?*anyopaque, a: A, _: Io, req: http_transport.Request) anyerror!http_transport.Response {
        if (std.mem.endsWith(u8, req.url, "/project/mod-sodium/version")) {
            return respond(a, 200,
                \\[{"id":"v-sod-1","project_id":"mod-sodium","name":"0.6.0-fabric","game_versions":["1.21.1"],"loaders":["fabric"],"dependencies":[],"files":[{"filename":"sodium.jar","primary":true,"url":"https://cdn.modrinth.com/data/mod-sodium/v-sod-1/sodium.jar","hashes":{"sha1":"1e82458472af8657d93bc4d8fd037ac1ecfc5118"},"size":17}]}]
            );
        }
        if (std.mem.endsWith(u8, req.url, "/project/rp-faithful/version")) {
            return respond(a, 200,
                \\[{"id":"v-rp-1","project_id":"rp-faithful","name":"Faithful 1.21.1","game_versions":["1.21.1"],"loaders":["minecraft"],"dependencies":[],"files":[{"filename":"faithful.zip","primary":true,"url":"https://cdn.modrinth.com/data/rp-faithful/v-rp-1/faithful.zip","hashes":{"sha1":"bd5e2acb1f5854861309fa03a800c164fb3a395b"},"size":18}]}]
            );
        }
        if (std.mem.endsWith(u8, req.url, "/sodium.jar")) {
            return respond(a, 200, mod_bytes);
        }
        if (std.mem.endsWith(u8, req.url, "/faithful.zip")) {
            return respond(a, 200, rp_bytes);
        }
        return respond(a, 404, "{}");
    }
};

fn waitUntilIdle(ctrl: *Controller) void {
    var spins: usize = 0;
    while (ctrl.isBusy() and spins < 10_000) : (spins += 1) {
        ctrl.tick();
        std.Io.sleep(ctrl.io, .fromMilliseconds(1), .awake) catch {};
    }
    ctrl.tick();
}

test "favorites batch resolver handles vanilla vs fabric and installs selected items into instance" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [4096]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];

    try tmp.dir.createDirPath(io, ".minecraft/versions/MyFabric");
    var paths = try instances.Paths.init(a, io, root);
    defer paths.deinit();

    var ctrl = try Controller.init(a, io, &paths, .{
        .lease = TestLease.lease(),
        .transport_options = .{ .fixture_http = TestFixtureHttp.execute },
    });
    defer ctrl.deinit();

    const doc: favorites.Document = .{
        .items = &.{
            .{ .provider = .modrinth, .kind = .mod, .project_id = "mod-sodium", .name = "Sodium" },
            .{ .provider = .modrinth, .kind = .resourcepack, .project_id = "rp-faithful", .name = "Faithful" },
            .{ .provider = .modrinth, .kind = .modpack, .project_id = "pack-ignored", .name = "Ignored Pack" },
        },
    };

    // 1. Vanilla: mod is marked unsupported without network error, resourcepack is compatible.
    try ctrl.ensureResolved(&doc, "1.21.1", .vanilla);
    waitUntilIdle(&ctrl);
    const vanilla_snap = ctrl.resolveSnapshot();
    try testing.expectEqual(ResolvePhase.ready, vanilla_snap.phase);
    try testing.expectEqual(@as(usize, 2), vanilla_snap.entries.len);
    try testing.expectEqual(ResolveStatus.vanilla_mod_unsupported, vanilla_snap.entries[0].status);
    try testing.expectEqual(ResolveStatus.compatible, vanilla_snap.entries[1].status);

    // 2. Fabric: both mod and resourcepack are compatible.
    try ctrl.ensureResolved(&doc, "1.21.1", .fabric);
    waitUntilIdle(&ctrl);
    const fabric_snap = ctrl.resolveSnapshot();
    try testing.expectEqual(ResolvePhase.ready, fabric_snap.phase);
    try testing.expectEqual(ResolveStatus.compatible, fabric_snap.entries[0].status);
    try testing.expectEqual(ResolveStatus.compatible, fabric_snap.entries[1].status);

    // 3. Queue and install both into the instance, then verify files + skip on repeat.
    const targets = [_]InstallTarget{
        .{ .name = "Sodium", .kind = .mod, .version = fabric_snap.entries[0].version.? },
        .{ .name = "Faithful", .kind = .resourcepack, .version = fabric_snap.entries[1].version.? },
    };
    const inst: config.Instance = .{
        .id = "instance-test-01",
        .name = "MyFabric",
        .minecraft_version = "1.21.1",
        .loader = .fabric,
        .loader_version = "0.16.0",
    };
    try ctrl.queueForInstance(inst.id, &targets);
    try testing.expectEqualStrings(inst.id, ctrl.queuedInstanceId().?);
    try ctrl.startQueued(inst);
    try testing.expect(ctrl.queuedInstanceId() == null);
    waitUntilIdle(&ctrl);

    const install_snap = ctrl.installSnapshot();
    try testing.expectEqual(InstallPhase.complete, install_snap.phase);
    try testing.expectEqual(@as(usize, 2), install_snap.succeeded);
    try testing.expectEqual(@as(usize, 0), install_snap.failed);
    try testing.expectEqual(@as(usize, 0), install_snap.skipped);

    // Verify files exist on disk.
    const mod_file = try tmp.dir.openFile(io, ".minecraft/versions/MyFabric/mods/sodium.jar", .{});
    mod_file.close(io);
    const rp_file = try tmp.dir.openFile(io, ".minecraft/versions/MyFabric/resourcepacks/faithful.zip", .{});
    rp_file.close(io);

    // Re-running skips already-installed projects cleanly.
    try ctrl.startInstall(inst, &targets);
    waitUntilIdle(&ctrl);
    const repeat_snap = ctrl.installSnapshot();
    try testing.expectEqual(@as(usize, 0), repeat_snap.succeeded);
    try testing.expectEqual(@as(usize, 2), repeat_snap.skipped);
    try testing.expectEqual(@as(usize, 0), repeat_snap.failed);
}
