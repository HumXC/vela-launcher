//! Batch update checking and transactional upgrades for installed mods,
//! resource packs, and shaders. Supports both managed content.json entries
//! (Modrinth & CurseForge) and unmanaged local files identified via Modrinth
//! SHA-1 hash lookup.
const std = @import("std");
const config = @import("../core/config.zig");
const instances = @import("../core/instances.zig");
const local = @import("../core/local_content.zig");
const mod_path = @import("../core/mod_path.zig");
const providers = @import("../core/content_providers.zig");
const manifest = @import("../core/content_manifest.zig");
const install = @import("../core/content_install.zig");
const fs = @import("../core/content_fs.zig");
const transport = @import("../core/content_transport.zig");
const credentials = @import("../core/credentials.zig");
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

pub const ScanInput = struct {
    path: []const u8,
    name: []const u8,
    version: ?[]const u8 = null,
    enabled: bool = true,
    kind: local.Kind = .mod,
};

pub const ItemStatus = enum {
    update_available,
    up_to_date,
    pack_managed,
    unmanaged,
    provider_disabled,
    failed,
};

pub const Candidate = struct {
    local_path: []const u8,
    logical_path: []const u8,
    name: []const u8,
    current_version: ?[]const u8 = null,
    enabled: bool = true,
    kind: local.Kind = .mod,
    managed: bool = false,
    standalone: bool = true,
    identified_via_hash: bool = false,
    provider: ?providers.Provider = null,
    project_id: ?[]const u8 = null,
    installed_version_id: ?[]const u8 = null,
    status: ItemStatus = .unmanaged,
    latest_version: ?providers.Version = null,
    failure: ?anyerror = null,
};

pub const CheckPhase = enum { idle, working, ready, canceled };

pub const CheckSnapshot = struct {
    phase: CheckPhase = .idle,
    instance_id: []const u8 = "",
    kind: local.Kind = .mod,
    checked: usize = 0,
    total: usize = 0,
    candidates: []const Candidate = &.{},

    pub fn matches(self: CheckSnapshot, instance_id: []const u8, kind: local.Kind) bool {
        return self.phase != .idle and self.kind == kind and std.mem.eql(u8, self.instance_id, instance_id);
    }

    pub fn updatableCount(self: CheckSnapshot) usize {
        var count: usize = 0;
        for (self.candidates) |item| if (item.status == .update_available) {
            count += 1;
        };
        return count;
    }

    pub fn packManagedCount(self: CheckSnapshot) usize {
        var count: usize = 0;
        for (self.candidates) |item| if (item.status == .pack_managed) {
            count += 1;
        };
        return count;
    }

    pub fn upToDateCount(self: CheckSnapshot) usize {
        var count: usize = 0;
        for (self.candidates) |item| if (item.status == .up_to_date) {
            count += 1;
        };
        return count;
    }
};

pub const UpgradeTarget = struct {
    name: []const u8,
    kind: local.Kind,
    local_path: []const u8,
    logical_path: []const u8,
    enabled: bool,
    managed: bool,
    standalone: bool,
    latest_version: providers.Version,
};

pub const UpgradePhase = enum { idle, working, complete, canceled };

pub const UpgradeSnapshot = struct {
    phase: UpgradePhase = .idle,
    instance_id: []const u8 = "",
    instance_name: []const u8 = "",
    kind: local.Kind = .mod,
    total: usize = 0,
    completed: usize = 0,
    succeeded: usize = 0,
    failed: usize = 0,
    current_item: []const u8 = "",
    dismissed: bool = false,
};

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

fn compatibleForKind(version: providers.Version, mc_version: []const u8, loader: config.Loader, kind: local.Kind) bool {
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

fn folderForKind(kind: local.Kind) []const u8 {
    return switch (kind) {
        .mod => "mods",
        .resourcepack => "resourcepacks",
        .shader => "shaderpacks",
    };
}

fn logicalPath(path: []const u8, kind: local.Kind) []const u8 {
    if (kind == .mod) return mod_path.logical(path);
    return if (std.mem.endsWith(u8, path, ".disabled")) path[0 .. path.len - ".disabled".len] else path;
}

fn isArchivePath(path: []const u8, kind: local.Kind) bool {
    const logical = logicalPath(path, kind);
    return if (kind == .mod) mod_path.isMod(path) else std.ascii.endsWithIgnoreCase(logical, ".zip");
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
        var transport_opts = options.transport_options;
        transport_opts.allow_curseforge = true;
        transport_opts.curseforge_download_key = self.secret.?.bytes;
        self.adapter = try transport.Adapter.init(std.heap.page_allocator, io, cancel, options.download_connections, transport_opts);
    }

    fn client(self: *CfSession) providers.CurseForgeClient {
        return .{
            .allocator = std.heap.page_allocator,
            .transport = self.adapter.?.providerTransport(),
            .user_agent = transport.user_agent,
            .options = .{ .enabled = true, .terms_approved = true, .api_key = self.secret.?.bytes },
        };
    }

    fn deinit(self: *CfSession) void {
        if (self.adapter) |*adapter| adapter.deinit();
        if (self.secret) |*secret| secret.deinit();
        if (self.native) |*native| native.deinit();
        self.* = .{};
    }
};

const CheckJob = struct {
    allocator: A,
    io: Io,
    arena: std.heap.ArenaAllocator,
    result_arena: std.heap.ArenaAllocator,
    paths: instances.Paths,
    options: Options,
    instance: config.Instance,
    kind: local.Kind,
    inputs: []const ScanInput,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    checked: std.atomic.Value(usize) = .init(0),
    candidates: []Candidate = &.{},
    future: ?Io.Future(void) = null,

    fn create(a: A, io: Io, paths: *const instances.Paths, options: Options, instance: config.Instance, kind: local.Kind, inputs: []const ScanInput) !*CheckJob {
        const self = try a.create(CheckJob);
        errdefer a.destroy(self);
        self.* = .{
            .allocator = a,
            .io = io,
            .arena = std.heap.ArenaAllocator.init(a),
            .result_arena = std.heap.ArenaAllocator.init(a),
            .paths = undefined,
            .options = options,
            .instance = undefined,
            .kind = kind,
            .inputs = undefined,
        };
        errdefer self.arena.deinit();
        errdefer self.result_arena.deinit();
        const aa = self.arena.allocator();
        self.paths = try instances.Paths.init(aa, io, paths.root);
        self.options.transport_options.approved_download_hosts = try clone([]const []const u8, aa, options.transport_options.approved_download_hosts);
        self.options.transport_options.http.proxy = try clone(?[]const u8, aa, options.transport_options.http.proxy);
        self.options.transport_options.http.ca_bundle = try clone(?[]const u8, aa, options.transport_options.http.ca_bundle);
        self.options.transport_options.cache_root = try clone(?[]const u8, aa, options.transport_options.cache_root);
        self.instance = try clone(config.Instance, aa, instance);
        const owned_inputs = try aa.alloc(ScanInput, inputs.len);
        for (inputs, owned_inputs) |input, *out| {
            out.* = .{
                .path = try aa.dupe(u8, input.path),
                .name = try aa.dupe(u8, input.name),
                .version = if (input.version) |v| try aa.dupe(u8, v) else null,
                .enabled = input.enabled,
                .kind = input.kind,
            };
        }
        self.inputs = owned_inputs;
        return self;
    }

    fn destroy(self: *CheckJob) void {
        self.result_arena.deinit();
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    fn run(self: *CheckJob) void {
        defer self.done.store(true, .release);
        const ra = self.result_arena.allocator();
        const candidates = ra.alloc(Candidate, self.inputs.len) catch return;
        self.candidates = candidates;

        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const sa = scratch.allocator();

        const current_manifest = readInstanceManifest(sa, self.io, &self.paths, self.instance) catch manifest.Manifest{
            .instance_id = self.instance.id,
            .pack_version = "local",
            .files = &.{},
        };
        var game_dir = openInstanceGameDir(self.io, &self.paths, self.instance) catch null;
        defer if (game_dir) |*dir| dir.close(self.io);

        var mr_adapter: ?transport.Adapter = null;
        defer if (mr_adapter) |*a| a.deinit();
        var cf_session: CfSession = .{};
        defer cf_session.deinit();
        var cf_attempted = false;
        var cf_error: ?anyerror = null;

        for (self.inputs, 0..) |input, i| {
            if (self.cancel.load(.acquire)) return;
            const logical = logicalPath(input.path, input.kind);
            candidates[i] = .{
                .local_path = input.path,
                .logical_path = logical,
                .name = input.name,
                .current_version = input.version,
                .enabled = input.enabled,
                .kind = input.kind,
                .status = .unmanaged,
            };
            defer self.checked.store(i + 1, .release);

            const matched_managed: ?manifest.ManagedFile = blk: {
                for (current_manifest.files) |file| {
                    if (manifest.pathsCollide(file.path, logical)) break :blk file;
                }
                break :blk null;
            };

            if (matched_managed) |managed| {
                candidates[i].managed = true;
                candidates[i].standalone = managed.standalone;
                candidates[i].provider = managed.provider;
                candidates[i].project_id = ra.dupe(u8, managed.project_id) catch null;
                candidates[i].installed_version_id = ra.dupe(u8, managed.version_id) catch null;

                if (!managed.standalone) {
                    candidates[i].status = .pack_managed;
                    continue;
                }
                if (managed.identity_provenance != .official_file) {
                    candidates[i].status = .unmanaged;
                    continue;
                }
                if (input.kind == .mod and self.instance.loader == .vanilla) {
                    candidates[i].status = .up_to_date;
                    continue;
                }

                switch (managed.provider) {
                    .modrinth => {
                        if (mr_adapter == null) {
                            mr_adapter = transport.Adapter.init(std.heap.page_allocator, self.io, &self.cancel, self.options.download_connections, self.options.transport_options) catch |err| {
                                candidates[i].status = .failed;
                                candidates[i].failure = err;
                                continue;
                            };
                        }
                        self.checkModrinthProject(ra, &mr_adapter.?, managed.project_id, managed.version_id, managed.hashes, input.kind, &candidates[i]);
                    },
                    .curseforge => {
                        if (!curseforgeAvailable(self.options)) {
                            candidates[i].status = .provider_disabled;
                            continue;
                        }
                        if (!cf_attempted) {
                            cf_attempted = true;
                            cf_session.open(self.io, &self.cancel, self.options) catch |err| {
                                cf_error = err;
                            };
                        }
                        if (cf_error) |err| {
                            candidates[i].status = if (err == error.ProviderDisabled) .provider_disabled else .failed;
                            candidates[i].failure = err;
                            continue;
                        }
                        self.checkCurseForgeProject(ra, &cf_session, managed.project_id, managed.version_id, managed.hashes, input.kind, &candidates[i]);
                    },
                }
            } else {
                // Unmanaged local file: attempt Modrinth SHA-1 identification for archive files.
                if (input.kind == .mod and self.instance.loader == .vanilla) continue;
                if (!isArchivePath(input.path, input.kind)) continue;
                const dir = game_dir orelse continue;
                const fp = (fs.fingerprint(dir, self.io, input.path, &self.cancel, null) catch |err| {
                    if (err == error.Canceled) return;
                    continue;
                }) orelse continue;

                if (mr_adapter == null) {
                    mr_adapter = transport.Adapter.init(std.heap.page_allocator, self.io, &self.cancel, self.options.download_connections, self.options.transport_options) catch |err| {
                        candidates[i].status = .failed;
                        candidates[i].failure = err;
                        continue;
                    };
                }
                const mr_client: providers.Client = .{
                    .allocator = std.heap.page_allocator,
                    .transport = mr_adapter.?.providerTransport(),
                    .user_agent = transport.user_agent,
                };
                var identified = (mr_client.versionBySha1(&fp.sha1) catch |err| {
                    if (err == error.Canceled) return;
                    candidates[i].status = .failed;
                    candidates[i].failure = err;
                    continue;
                }) orelse continue;
                defer identified.deinit();

                const current_ver = identified.value.versions[0];
                candidates[i].identified_via_hash = true;
                candidates[i].provider = .modrinth;
                candidates[i].project_id = ra.dupe(u8, current_ver.project_id) catch null;
                candidates[i].installed_version_id = ra.dupe(u8, current_ver.id) catch null;
                if (candidates[i].current_version == null) {
                    candidates[i].current_version = ra.dupe(u8, current_ver.name) catch null;
                }
                self.checkModrinthProject(ra, &mr_adapter.?, current_ver.project_id, current_ver.id, fp.hashes(), input.kind, &candidates[i]);
            }
        }
    }

    fn checkModrinthProject(
        self: *CheckJob,
        ra: A,
        adapter: *transport.Adapter,
        project_id: []const u8,
        installed_version_id: []const u8,
        installed_hashes: providers.Hashes,
        kind: local.Kind,
        out: *Candidate,
    ) void {
        if (!providers.validToken(project_id)) {
            out.status = .failed;
            out.failure = error.InvalidId;
            return;
        }
        const url = std.fmt.allocPrint(std.heap.page_allocator, "https://api.modrinth.com/v2/project/{s}/version", .{project_id}) catch |err| {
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
            out.status = .up_to_date;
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

        for (parsed.value.versions) |version| {
            if (!std.mem.eql(u8, version.project_id, project_id)) continue;
            if (!compatibleForKind(version, self.instance.minecraft_version, self.instance.loader, kind)) continue;
            const file = primaryFile(version) catch continue;
            if (file.download != .remote) continue;
            if (std.mem.eql(u8, version.id, installed_version_id) or providers.hashesMatch(file.hashes, installed_hashes)) {
                out.status = .up_to_date;
                return;
            }
            out.latest_version = clone(providers.Version, ra, version) catch |err| {
                out.status = .failed;
                out.failure = err;
                return;
            };
            out.status = .update_available;
            return;
        }
        out.status = .up_to_date;
    }

    fn checkCurseForgeProject(
        self: *CheckJob,
        ra: A,
        session: *CfSession,
        project_id: []const u8,
        installed_version_id: []const u8,
        installed_hashes: providers.Hashes,
        kind: local.Kind,
        out: *Candidate,
    ) void {
        const cf = session.client();
        const filter: providers.Compatibility = .{
            .minecraft_version = self.instance.minecraft_version,
            .loader = if (kind == .mod) self.instance.loader else .vanilla,
        };
        var parsed = cf.authorizedVersions(project_id, filter, remotePolicy(self.options)) catch |err| {
            out.status = if (err == error.ProviderDisabled) .provider_disabled else .failed;
            out.failure = err;
            return;
        };
        defer parsed.deinit();

        for (parsed.value.versions) |version| {
            if (!std.mem.eql(u8, version.project_id, project_id)) continue;
            const file = primaryFile(version) catch continue;
            if (file.download != .remote) continue;
            if (std.mem.eql(u8, version.id, installed_version_id) or providers.hashesMatch(file.hashes, installed_hashes)) {
                out.status = .up_to_date;
                return;
            }
            out.latest_version = clone(providers.Version, ra, version) catch |err| {
                out.status = .failed;
                out.failure = err;
                return;
            };
            out.status = .update_available;
            return;
        }
        out.status = .up_to_date;
    }
};

const UpgradeJob = struct {
    allocator: A,
    io: Io,
    arena: std.heap.ArenaAllocator,
    paths: instances.Paths,
    options: Options,
    instance: config.Instance,
    kind: local.Kind,
    targets: []const UpgradeTarget,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    completed: std.atomic.Value(usize) = .init(0),
    succeeded: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(usize) = .init(0),
    current_index: std.atomic.Value(usize) = .init(0),
    future: ?Io.Future(void) = null,

    fn create(a: A, io: Io, paths: *const instances.Paths, options: Options, instance: config.Instance, kind: local.Kind, targets: []const UpgradeTarget) !*UpgradeJob {
        const self = try a.create(UpgradeJob);
        errdefer a.destroy(self);
        self.* = .{
            .allocator = a,
            .io = io,
            .arena = std.heap.ArenaAllocator.init(a),
            .paths = undefined,
            .options = options,
            .instance = undefined,
            .kind = kind,
            .targets = undefined,
        };
        errdefer self.arena.deinit();
        const aa = self.arena.allocator();
        self.paths = try instances.Paths.init(aa, io, paths.root);
        self.options.transport_options.approved_download_hosts = try clone([]const []const u8, aa, options.transport_options.approved_download_hosts);
        self.options.transport_options.http.proxy = try clone(?[]const u8, aa, options.transport_options.http.proxy);
        self.options.transport_options.http.ca_bundle = try clone(?[]const u8, aa, options.transport_options.http.ca_bundle);
        self.options.transport_options.cache_root = try clone(?[]const u8, aa, options.transport_options.cache_root);
        self.instance = try clone(config.Instance, aa, instance);
        const owned = try aa.alloc(UpgradeTarget, targets.len);
        for (targets, owned) |target, *out| {
            out.* = .{
                .name = try aa.dupe(u8, target.name),
                .kind = target.kind,
                .local_path = try aa.dupe(u8, target.local_path),
                .logical_path = try aa.dupe(u8, target.logical_path),
                .enabled = target.enabled,
                .managed = target.managed,
                .standalone = target.standalone,
                .latest_version = try clone(providers.Version, aa, target.latest_version),
            };
        }
        self.targets = owned;
        return self;
    }

    fn destroy(self: *UpgradeJob) void {
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    fn run(self: *UpgradeJob) void {
        defer self.done.store(true, .release);
        var transport_opts = self.options.transport_options;
        var cf_native: ?credentials.Native = null;
        defer if (cf_native) |*n| n.deinit();
        var cf_secret: ?credentials.Secret = null;
        defer if (cf_secret) |*s| s.deinit();

        var needs_cf = false;
        for (self.targets) |target| if (target.latest_version.provider == .curseforge) {
            needs_cf = true;
            break;
        };
        if (needs_cf and curseforgeAvailable(self.options)) {
            if (self.options.curseforge.credential_ref) |ref| {
                const store = self.options.fixture_credential_store orelse blk: {
                    cf_native = credentials.Native.init() catch null;
                    break :blk if (cf_native) |*n| n.store() else null;
                };
                if (store) |s| {
                    cf_secret = s.get(std.heap.page_allocator, &ref) catch null;
                    if (cf_secret) |*sec| transport_opts.curseforge_download_key = sec.bytes;
                }
            }
        }

        var adapter = transport.Adapter.init(std.heap.page_allocator, self.io, &self.cancel, self.options.download_connections, transport_opts) catch {
            self.failed.store(self.targets.len, .release);
            self.completed.store(self.targets.len, .release);
            return;
        };
        defer adapter.deinit();

        for (self.targets, 0..) |target, i| {
            if (self.cancel.load(.acquire)) return;
            self.current_index.store(i, .release);
            switch (self.upgradeOne(&adapter, target)) {
                .succeeded => _ = self.succeeded.fetchAdd(1, .acq_rel),
                .failed => _ = self.failed.fetchAdd(1, .acq_rel),
                .canceled => return,
            }
            self.completed.store(i + 1, .release);
        }
    }

    const OneOutcome = enum { succeeded, failed, canceled };

    fn upgradeOne(self: *UpgradeJob, adapter: *transport.Adapter, target: UpgradeTarget) OneOutcome {
        var step_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer step_arena.deinit();
        const aa = step_arena.allocator();

        const file = primaryFile(target.latest_version) catch return .failed;
        if (file.download != .remote) return .failed;
        const folder = folderForKind(target.kind);
        const rel_path = std.fmt.allocPrint(aa, "{s}/{s}", .{ folder, file.filename }) catch return .failed;

        const previous = readInstanceManifest(aa, self.io, &self.paths, self.instance) catch return .failed;
        const preserved_enabled = if (target.kind == .mod) target.enabled else true;

        const record: manifest.ManagedFile = .{
            .path = rel_path,
            .provider = target.latest_version.provider,
            .project_id = target.latest_version.project_id,
            .version_id = target.latest_version.id,
            .hashes = file.hashes,
            .size = file.size,
            .enabled = preserved_enabled,
            .identity_provenance = .official_file,
            .standalone = target.standalone,
        };
        const install_file: manifest.InstallFile = .{
            .record = record,
            .download = file.download,
            .authorization = file.authorization,
        };

        var desired_files: std.ArrayList(manifest.ManagedFile) = .empty;
        for (previous.files) |existing| {
            const is_replaced = manifest.pathsCollide(existing.path, target.logical_path) or
                (existing.standalone and existing.provider == record.provider and std.mem.eql(u8, existing.project_id, record.project_id));
            if (is_replaced) continue;
            desired_files.append(aa, existing) catch return .failed;
        }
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

        // If an unmanaged file happens to share the exact same path as the new version,
        // allow replacing it explicitly since the user selected it for upgrade.
        var decisions: std.ArrayList(manifest.ConflictDecision) = .empty;
        if (!target.managed and manifest.pathsCollide(target.logical_path, rel_path)) {
            decisions.append(aa, .{ .path = rel_path, .choice = .replace }) catch return .failed;
        }

        var plan = manifest.buildUpdatePlan(aa, previous, desired, observed, decisions.items, .{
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
        if (!report.committed) return .failed;

        // If the upgraded item was previously unmanaged (identified via SHA-1) and
        // the new version uses a different filename, remove the superseded local file.
        if (!target.managed) {
            const new_physical = manifest.physicalPath(aa, record) catch return .succeeded;
            if (!std.ascii.eqlIgnoreCase(target.local_path, new_physical)) {
                removeRelativeFile(self.io, &self.paths, self.instance, target.local_path);
            }
        }
        return .succeeded;
    }
};

fn removeRelativeFile(io: Io, paths: *const instances.Paths, instance: config.Instance, rel_path: []const u8) void {
    var game = (openInstanceGameDir(io, paths, instance) catch return) orelse return;
    defer game.close(io);
    const leaf = fs.parent(game, io, rel_path, false) catch return;
    defer leaf.deinit(io);
    leaf.dir.deleteFile(io, leaf.name) catch return;
    fs.syncDir(leaf.dir, io) catch {};
}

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
    var result = try clone(manifest.Manifest, a, parsed.value);
    var game = try openInstanceGameDir(io, paths, instance);
    defer if (game) |*dir| dir.close(io);
    result.files = try @import("../core/content_state.zig").observe(a, io, game, result.files);
    return result;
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
    var game = (try openInstanceGameDir(io, paths, instance)) orelse return &.{};
    defer game.close(io);
    var seen: std.ArrayList(manifest.ManagedFile) = .empty;
    for ([_][]const manifest.ManagedFile{ previous.files, desired.files }) |slice| {
        for (slice) |file| {
            var duplicate = false;
            for (seen.items) |existing| {
                if (std.ascii.eqlIgnoreCase(existing.path, file.path)) {
                    duplicate = true;
                    break;
                }
            }
            if (!duplicate) try seen.append(a, file);
        }
    }
    var records: std.ArrayList(manifest.ObservedFile) = .empty;
    for (seen.items) |file| {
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
    return try records.toOwnedSlice(a);
}

pub const Controller = struct {
    allocator: A,
    io: Io,
    paths: *const instances.Paths,
    options: Options,

    check_job: ?*CheckJob = null,
    retired_checks: std.ArrayList(*CheckJob) = .empty,
    check_arena: ?std.heap.ArenaAllocator = null,
    check_snapshot: CheckSnapshot = .{},

    upgrade_job: ?*UpgradeJob = null,
    retired_upgrades: std.ArrayList(*UpgradeJob) = .empty,
    upgrade_arena: ?std.heap.ArenaAllocator = null,
    upgrade_snapshot: UpgradeSnapshot = .{},
    changed: bool = false,

    pub fn init(a: A, io: Io, paths: *const instances.Paths, options: Options) !Controller {
        return .{
            .allocator = a,
            .io = io,
            .paths = paths,
            .options = options,
        };
    }

    pub fn deinit(self: *Controller) void {
        self.cancelAll();
        if (self.check_job) |job| {
            if (job.future) |*f| f.cancel(self.io);
            job.destroy();
            self.check_job = null;
        }
        for (self.retired_checks.items) |job| {
            if (job.future) |*f| f.cancel(self.io);
            job.destroy();
        }
        self.retired_checks.deinit(self.allocator);
        if (self.check_arena) |*arena| arena.deinit();

        if (self.upgrade_job) |job| {
            if (job.future) |*f| f.cancel(self.io);
            job.destroy();
            self.upgrade_job = null;
        }
        for (self.retired_upgrades.items) |job| {
            if (job.future) |*f| f.cancel(self.io);
            job.destroy();
        }
        self.retired_upgrades.deinit(self.allocator);
        if (self.upgrade_arena) |*arena| arena.deinit();
        self.* = undefined;
    }

    pub fn configure(self: *Controller, cf: CurseForgePolicy, download_connections: u16) void {
        self.options.curseforge = cf;
        self.options.download_connections = download_connections;
    }

    pub fn isBusy(self: *const Controller) bool {
        return self.check_job != null or self.retired_checks.items.len != 0 or
            self.upgrade_job != null or self.retired_upgrades.items.len != 0;
    }

    pub fn checkSnapshot(self: *const Controller) CheckSnapshot {
        if (self.check_job) |job| {
            return .{
                .phase = .working,
                .instance_id = job.instance.id,
                .kind = job.kind,
                .checked = job.checked.load(.acquire),
                .total = job.inputs.len,
                .candidates = &.{},
            };
        }
        return self.check_snapshot;
    }

    pub fn upgradeSnapshot(self: *const Controller) UpgradeSnapshot {
        if (self.upgrade_job) |job| {
            const idx = job.current_index.load(.acquire);
            const current_name = if (idx < job.targets.len) job.targets[idx].name else "";
            return .{
                .phase = .working,
                .instance_id = job.instance.id,
                .instance_name = job.instance.name,
                .kind = job.kind,
                .total = job.targets.len,
                .completed = job.completed.load(.acquire),
                .succeeded = job.succeeded.load(.acquire),
                .failed = job.failed.load(.acquire),
                .current_item = current_name,
                .dismissed = false,
            };
        }
        return self.upgrade_snapshot;
    }

    pub fn takeChanged(self: *Controller) bool {
        const value = self.changed;
        self.changed = false;
        return value;
    }

    pub fn clearCheck(self: *Controller) void {
        self.retireCheck();
        if (self.check_arena) |*arena| {
            arena.deinit();
            self.check_arena = null;
        }
        self.check_snapshot = .{};
    }

    pub fn dismissUpgrade(self: *Controller) void {
        if (self.upgrade_job == null) self.upgrade_snapshot.dismissed = true;
    }

    pub fn startCheck(self: *Controller, instance: config.Instance, kind: local.Kind, entries: []const local.Entry) !void {
        self.retireCheck();
        var inputs: std.ArrayList(ScanInput) = .empty;
        defer inputs.deinit(self.allocator);
        for (entries) |entry| {
            if (entry.kind != kind) continue;
            try inputs.append(self.allocator, .{
                .path = entry.path,
                .name = entry.name,
                .version = entry.version,
                .enabled = entry.enabled,
                .kind = entry.kind,
            });
        }
        const job = try CheckJob.create(self.allocator, self.io, self.paths, self.options, instance, kind, inputs.items);
        errdefer job.destroy();
        job.future = try self.io.concurrent(CheckJob.run, .{job});
        self.check_job = job;
    }

    pub fn startUpgrade(self: *Controller, instance: config.Instance, kind: local.Kind, targets: []const UpgradeTarget) !void {
        if (targets.len == 0) return;
        if (self.upgrade_job != null) return error.Busy;
        const job = try UpgradeJob.create(self.allocator, self.io, self.paths, self.options, instance, kind, targets);
        errdefer job.destroy();
        job.future = try self.io.concurrent(UpgradeJob.run, .{job});
        self.upgrade_job = job;
    }

    pub fn cancelAll(self: *Controller) void {
        self.retireCheck();
        if (self.upgrade_job) |job| {
            job.cancel.store(true, .release);
            self.retired_upgrades.append(self.allocator, job) catch {
                if (job.future) |*f| f.cancel(self.io);
                job.destroy();
            };
            self.upgrade_job = null;
        }
        for (self.retired_checks.items) |job| job.cancel.store(true, .release);
        for (self.retired_upgrades.items) |job| job.cancel.store(true, .release);
    }

    fn retireCheck(self: *Controller) void {
        const job = self.check_job orelse return;
        job.cancel.store(true, .release);
        self.retired_checks.append(self.allocator, job) catch {
            if (job.future) |*f| f.cancel(self.io);
            job.destroy();
        };
        self.check_job = null;
    }

    pub fn tick(self: *Controller) void {
        var i: usize = 0;
        while (i < self.retired_checks.items.len) {
            const job = self.retired_checks.items[i];
            if (job.done.load(.acquire)) {
                if (job.future) |*f| f.await(self.io);
                job.destroy();
                _ = self.retired_checks.swapRemove(i);
            } else {
                i += 1;
            }
        }
        if (self.check_job) |job| {
            if (job.done.load(.acquire)) {
                if (job.future) |*f| f.await(self.io);
                const canceled = job.cancel.load(.acquire);
                if (self.check_arena) |*arena| arena.deinit();
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                const aa = arena.allocator();
                const inst_id = aa.dupe(u8, job.instance.id) catch "";
                const cloned_candidates = if (!canceled) cloneCandidates(aa, job.candidates) catch &.{} else &.{};
                self.check_arena = arena;
                self.check_snapshot = .{
                    .phase = if (canceled) .canceled else .ready,
                    .instance_id = inst_id,
                    .kind = job.kind,
                    .checked = job.checked.load(.acquire),
                    .total = job.inputs.len,
                    .candidates = cloned_candidates,
                };
                job.destroy();
                self.check_job = null;
            }
        }

        i = 0;
        while (i < self.retired_upgrades.items.len) {
            const job = self.retired_upgrades.items[i];
            if (job.done.load(.acquire)) {
                if (job.future) |*f| f.await(self.io);
                job.destroy();
                _ = self.retired_upgrades.swapRemove(i);
            } else {
                i += 1;
            }
        }
        if (self.upgrade_job) |job| {
            if (job.done.load(.acquire)) {
                if (job.future) |*f| f.await(self.io);
                const canceled = job.cancel.load(.acquire);
                const succeeded = job.succeeded.load(.acquire);
                if (succeeded > 0) self.changed = true;
                if (self.upgrade_arena) |*arena| arena.deinit();
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                const aa = arena.allocator();
                self.upgrade_snapshot = .{
                    .phase = if (canceled) .canceled else .complete,
                    .instance_id = aa.dupe(u8, job.instance.id) catch "",
                    .instance_name = aa.dupe(u8, job.instance.name) catch "",
                    .kind = job.kind,
                    .total = job.targets.len,
                    .completed = job.completed.load(.acquire),
                    .succeeded = succeeded,
                    .failed = job.failed.load(.acquire),
                    .current_item = "",
                    .dismissed = false,
                };
                self.upgrade_arena = arena;
                // Invalidate check results after any successful upgrade so stale versions aren't shown.
                if (succeeded > 0) {
                    if (self.check_arena) |*c_arena| {
                        c_arena.deinit();
                        self.check_arena = null;
                    }
                    self.check_snapshot = .{};
                }
                job.destroy();
                self.upgrade_job = null;
            }
        }
    }
};

fn cloneCandidates(a: A, items: []const Candidate) ![]const Candidate {
    const out = try a.alloc(Candidate, items.len);
    for (items, out) |item, *dst| {
        dst.* = .{
            .local_path = try a.dupe(u8, item.local_path),
            .logical_path = try a.dupe(u8, item.logical_path),
            .name = try a.dupe(u8, item.name),
            .current_version = if (item.current_version) |v| try a.dupe(u8, v) else null,
            .enabled = item.enabled,
            .kind = item.kind,
            .managed = item.managed,
            .standalone = item.standalone,
            .identified_via_hash = item.identified_via_hash,
            .provider = item.provider,
            .project_id = if (item.project_id) |p| try a.dupe(u8, p) else null,
            .installed_version_id = if (item.installed_version_id) |v| try a.dupe(u8, v) else null,
            .status = item.status,
            .latest_version = if (item.latest_version) |v| try clone(providers.Version, a, v) else null,
            .failure = item.failure,
        };
    }
    return out;
}

const testing = std.testing;

test "content updater detects and transactionally upgrades managed mod while preserving disabled state" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".minecraft/versions/TestInst/mods");
    try tmp.dir.createDirPath(io, ".vela/instances/inst-1");
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var paths = try instances.Paths.init(a, io, root);
    defer paths.deinit();

    const old_bytes = "old-sodium-jar-bytes";
    const new_bytes = "new-sodium-jar-bytes-v2";
    var old_sha1_bin: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(old_bytes, &old_sha1_bin, .{});
    const old_sha1 = std.fmt.bytesToHex(old_sha1_bin, .lower);
    var new_sha1_bin: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(new_bytes, &new_sha1_bin, .{});
    const new_sha1 = std.fmt.bytesToHex(new_sha1_bin, .lower);

    // Install old disabled mod on disk and record it in content.json.
    {
        const f = try tmp.dir.createFile(io, ".minecraft/versions/TestInst/mods/sodium-0.5.jar.disabled", .{});
        defer f.close(io);
        try f.writePositionalAll(io, old_bytes, 0);
    }
    const initial_manifest: manifest.Manifest = .{
        .instance_id = "inst-1",
        .pack_version = "local",
        .files = &.{.{
            .path = "mods/sodium-0.5.jar",
            .provider = .modrinth,
            .project_id = "AANobbMI",
            .version_id = "v05",
            .hashes = .{ .sha1 = &old_sha1 },
            .size = old_bytes.len,
            .enabled = false,
            .identity_provenance = .official_file,
            .standalone = true,
        }},
    };
    {
        const encoded = try manifest.serialize(a, initial_manifest);
        defer a.free(encoded);
        const mf = try tmp.dir.createFile(io, ".vela/instances/inst-1/content.json", .{});
        defer mf.close(io);
        try mf.writePositionalAll(io, encoded, 0);
    }

    const Fixture = struct {
        new_sha1_hex: [40]u8,
        fn leaseAcquire(_: ?*anyopaque, _: []const u8) anyerror!void {}
        fn leaseRecheck(_: ?*anyopaque, _: []const u8) anyerror!void {}
        fn leaseRelease(_: ?*anyopaque, _: []const u8) void {}

        fn httpExec(ctx: ?*anyopaque, alloc: A, _: Io, req: http_transport.Request) !http_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.indexOf(u8, req.url, "/v2/project/AANobbMI/version") != null) {
                const body = try std.fmt.allocPrint(alloc,
                    \\[{{"id":"v06","project_id":"AANobbMI","name":"Sodium 0.6.0","date_published":"2026-06-01T00:00:00Z","game_versions":["1.21.4"],"loaders":["fabric"],"dependencies":[],"files":[{{"filename":"sodium-0.6.jar","primary":true,"url":"https://cdn.modrinth.com/data/AANobbMI/v06/sodium-0.6.jar","hashes":{{"sha1":"{s}"}},"size":{d}}}]}}]
                , .{ self.new_sha1_hex, new_bytes.len });
                return .{ .allocator = alloc, .status = 200, .body = body, .allocation = body };
            }
            if (std.mem.eql(u8, req.url, "https://cdn.modrinth.com/data/AANobbMI/v06/sodium-0.6.jar")) {
                const body = try alloc.dupe(u8, new_bytes);
                return .{ .allocator = alloc, .status = 200, .body = body, .allocation = body };
            }
            return error.UnexpectedUrl;
        }
    };
    var fixture: Fixture = .{ .new_sha1_hex = new_sha1 };

    var controller = try Controller.init(a, io, &paths, .{
        .lease = .{ .context = null, .acquire = Fixture.leaseAcquire, .recheck = Fixture.leaseRecheck, .release = Fixture.leaseRelease },
        .transport_options = .{ .fixture_http = Fixture.httpExec, .fixture_context = &fixture },
    });
    defer controller.deinit();

    const instance: config.Instance = .{ .id = "inst-1", .name = "TestInst", .minecraft_version = "1.21.4", .loader = .fabric };
    const entries = [_]local.Entry{.{
        .path = "mods/sodium-0.5.jar.disabled",
        .physical_path = "mods/sodium-0.5.jar.disabled",
        .name = "Sodium",
        .version = "0.5.0",
        .enabled = false,
        .kind = .mod,
    }};
    try controller.startCheck(instance, .mod, &entries);
    for (0..5000) |_| {
        controller.tick();
        if (controller.checkSnapshot().phase == .ready) break;
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }

    const check = controller.checkSnapshot();
    try testing.expectEqual(CheckPhase.ready, check.phase);
    try testing.expectEqual(@as(usize, 1), check.updatableCount());
    const cand = check.candidates[0];
    try testing.expectEqual(ItemStatus.update_available, cand.status);
    try testing.expect(!cand.enabled);
    try testing.expectEqualStrings("v06", cand.latest_version.?.id);

    const targets = [_]UpgradeTarget{.{
        .name = cand.name,
        .kind = cand.kind,
        .local_path = cand.local_path,
        .logical_path = cand.logical_path,
        .enabled = cand.enabled,
        .managed = cand.managed,
        .standalone = cand.standalone,
        .latest_version = cand.latest_version.?,
    }};
    try controller.startUpgrade(instance, .mod, &targets);
    for (0..5000) |_| {
        controller.tick();
        if (controller.upgradeSnapshot().phase == .complete) break;
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }

    const up = controller.upgradeSnapshot();
    try testing.expectEqual(UpgradePhase.complete, up.phase);
    try testing.expectEqual(@as(usize, 1), up.succeeded);
    try testing.expectEqual(@as(usize, 0), up.failed);
    try testing.expect(controller.takeChanged());

    // Old disabled file removed; new disabled file installed with preserved disabled state.
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".minecraft/versions/TestInst/mods/sodium-0.5.jar.disabled", .{}));
    _ = try tmp.dir.statFile(io, ".minecraft/versions/TestInst/mods/sodium-0.6.jar.disabled", .{});
}

test "content updater identifies unmanaged local mod by sha1 hash and upgrades cleanly" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".minecraft/versions/ManualInst/mods");
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var paths = try instances.Paths.init(a, io, root);
    defer paths.deinit();

    const old_bytes = "manual-iris-1.7-jar";
    const new_bytes = "manual-iris-1.8-jar-updated";
    var old_sha1_bin: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(old_bytes, &old_sha1_bin, .{});
    const old_sha1 = std.fmt.bytesToHex(old_sha1_bin, .lower);
    var new_sha1_bin: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(new_bytes, &new_sha1_bin, .{});
    const new_sha1 = std.fmt.bytesToHex(new_sha1_bin, .lower);

    {
        const f = try tmp.dir.createFile(io, ".minecraft/versions/ManualInst/mods/iris-1.7.jar", .{});
        defer f.close(io);
        try f.writePositionalAll(io, old_bytes, 0);
    }

    const Fixture = struct {
        old_sha1_hex: [40]u8,
        new_sha1_hex: [40]u8,
        fn leaseAcquire(_: ?*anyopaque, _: []const u8) anyerror!void {}
        fn leaseRecheck(_: ?*anyopaque, _: []const u8) anyerror!void {}
        fn leaseRelease(_: ?*anyopaque, _: []const u8) void {}

        fn httpExec(ctx: ?*anyopaque, alloc: A, _: Io, req: http_transport.Request) !http_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.indexOf(u8, req.url, "/v2/version_file/") != null) {
                const body = try std.fmt.allocPrint(alloc,
                    \\{{"id":"v17","project_id":"YL57xq9U","name":"Iris 1.7.0","date_published":"2026-01-01T00:00:00Z","game_versions":["1.21.4"],"loaders":["fabric"],"dependencies":[],"files":[{{"filename":"iris-1.7.jar","primary":true,"url":"https://cdn.modrinth.com/data/YL57xq9U/v17/iris-1.7.jar","hashes":{{"sha1":"{s}"}},"size":{d}}}]}}
                , .{ self.old_sha1_hex, old_bytes.len });
                return .{ .allocator = alloc, .status = 200, .body = body, .allocation = body };
            }
            if (std.mem.indexOf(u8, req.url, "/v2/project/YL57xq9U/version") != null) {
                const body = try std.fmt.allocPrint(alloc,
                    \\[{{"id":"v18","project_id":"YL57xq9U","name":"Iris 1.8.0","date_published":"2026-06-01T00:00:00Z","game_versions":["1.21.4"],"loaders":["fabric"],"dependencies":[],"files":[{{"filename":"iris-1.8.jar","primary":true,"url":"https://cdn.modrinth.com/data/YL57xq9U/v18/iris-1.8.jar","hashes":{{"sha1":"{s}"}},"size":{d}}}]}}]
                , .{ self.new_sha1_hex, new_bytes.len });
                return .{ .allocator = alloc, .status = 200, .body = body, .allocation = body };
            }
            if (std.mem.eql(u8, req.url, "https://cdn.modrinth.com/data/YL57xq9U/v18/iris-1.8.jar")) {
                const body = try alloc.dupe(u8, new_bytes);
                return .{ .allocator = alloc, .status = 200, .body = body, .allocation = body };
            }
            return error.UnexpectedUrl;
        }
    };
    var fixture: Fixture = .{ .old_sha1_hex = old_sha1, .new_sha1_hex = new_sha1 };

    var controller = try Controller.init(a, io, &paths, .{
        .lease = .{ .context = null, .acquire = Fixture.leaseAcquire, .recheck = Fixture.leaseRecheck, .release = Fixture.leaseRelease },
        .transport_options = .{ .fixture_http = Fixture.httpExec, .fixture_context = &fixture },
    });
    defer controller.deinit();

    const instance: config.Instance = .{ .id = "inst-manual", .name = "ManualInst", .minecraft_version = "1.21.4", .loader = .fabric };
    const entries = [_]local.Entry{.{
        .path = "mods/iris-1.7.jar",
        .physical_path = "mods/iris-1.7.jar",
        .name = "Iris Shaders",
        .version = "1.7.0",
        .enabled = true,
        .kind = .mod,
    }};
    try controller.startCheck(instance, .mod, &entries);
    for (0..5000) |_| {
        controller.tick();
        if (controller.checkSnapshot().phase == .ready) break;
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }

    const check = controller.checkSnapshot();
    try testing.expectEqual(CheckPhase.ready, check.phase);
    try testing.expectEqual(@as(usize, 1), check.updatableCount());
    const cand = check.candidates[0];
    try testing.expect(cand.identified_via_hash);
    try testing.expect(!cand.managed);
    try testing.expectEqualStrings("v18", cand.latest_version.?.id);

    const targets = [_]UpgradeTarget{.{
        .name = cand.name,
        .kind = cand.kind,
        .local_path = cand.local_path,
        .logical_path = cand.logical_path,
        .enabled = cand.enabled,
        .managed = cand.managed,
        .standalone = cand.standalone,
        .latest_version = cand.latest_version.?,
    }};
    try controller.startUpgrade(instance, .mod, &targets);
    for (0..5000) |_| {
        controller.tick();
        if (controller.upgradeSnapshot().phase == .complete) break;
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }

    const up = controller.upgradeSnapshot();
    try testing.expectEqual(UpgradePhase.complete, up.phase);
    try testing.expectEqual(@as(usize, 1), up.succeeded);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".minecraft/versions/ManualInst/mods/iris-1.7.jar", .{}));
    _ = try tmp.dir.statFile(io, ".minecraft/versions/ManualInst/mods/iris-1.8.jar", .{});
}
