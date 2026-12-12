//! Owned asynchronous content workflows. The supplied lease is mandatory and
//! reserves the selected stable instance ID before any filesystem worker starts.
const std = @import("std");
const config = @import("../core/config.zig");
const instances = @import("../core/instances.zig");
const instance_preparation = @import("instance_preparation.zig");
const tasks = @import("../core/tasks.zig");
const providers = @import("../core/content_providers.zig");
const credentials = @import("../core/credentials.zig");
const manifest = @import("../core/content_manifest.zig");
const install = @import("../core/content_install.zig");
const fs = @import("../core/content_fs.zig");
const transport = @import("../core/content_transport.zig");
const packs = @import("../core/pack_import.zig");
const game_ready = @import("content/game_ready.zig");
const remote = @import("content/remote.zig");
const proposal_mod = @import("content/proposal.zig");
const A = std.mem.Allocator;
const Io = std.Io;
pub const Kind = enum { mod, resourcepack, shader, modpack };
pub const OptionalChoice = struct { path: []const u8, include: bool };
/// Verification of a supplied source at proposal construction time, not a live filesystem claim.
pub const ManualSourceStatus = struct {
    path: []const u8,
    source_absolute_path: ?[]const u8 = null,
    verified: bool = false,
};
pub const Proposal = struct {
    files: []const manifest.InstallFile = &.{},
    manual_files: []const install.ManualFile = &.{},
    manual_source_status: []const ManualSourceStatus = &.{},
    pack: ?manifest.PackPlan = null,
    plan: manifest.UpdatePlan,
    desired: ?manifest.Manifest = null,
    prerequisites: manifest.CompletionPrerequisites = .{},
    stage_path: ?[]const u8 = null,
    ready: bool = false,
    dependencies_ready: bool = false,
    missing_manual: usize = 0,
    blocker: ?anyerror = null,
    root: ?providers.VersionKey = null,
    kind: Kind = .mod,
    removal: bool = false,
    choices: []const providers.DependencyChoice = &.{},
};
pub const Snapshot = struct {
    instance: ?config.Instance = null,
    provider: providers.Provider = .modrinth,
    policy_generation: u64 = 0,
    curseforge_available: bool = false,
    pack_membership: ?manifest.PackMembership = null,
    catalog: []const providers.Project = &.{},
    versions: []const providers.Version = &.{},
    candidates: []const providers.Version = &.{},
    dependency_issues: []const providers.DependencyIssue = &.{},
    proposal: ?*const Proposal = null,
    installed: []const manifest.ManagedFile = &.{},
    installed_revision: u64 = 0,
    transactions: []const []const u8 = &.{},
    report: ?*const install.Report = null,
    busy: bool = false,
    recovery_required: bool = false,
    failure: ?anyerror = null,
    progress: ?tasks.Progress = null,
};
pub const CurseForgePolicy = @import("../core/curseforge_policy.zig").CurseForgePolicy;
pub const Options = struct {
    lease: install.Lease,
    /// Optional waiting worker checker uses the same lease context, frozen per job.
    worker_recheck: ?*const fn (?*anyopaque, []const u8) anyerror!void = null,
    transport_options: transport.Adapter.Options = .{},
    curseforge: CurseForgePolicy = .{},
    fixture_credential_store: ?credentials.Store = null,
    allow_curseforge_remote: bool = false,
    /// Keep the adapter context frozen until the worker has canceled and joined.
    vanilla_preparation: instance_preparation.VanillaPreparationAdapter = .{},
    fixture_spawn_failure: ?anyerror = null,
};
pub const ResolveRequest = struct {
    proposal: Proposal,
    candidates: []const providers.Version,
    choices: []const providers.DependencyChoice,
    decisions: []const manifest.ConflictDecision,
    manual_files: []const install.ManualFile,
    optional: []const OptionalChoice,
};
pub const Request = union(enum) {
    refresh,
    search: struct { query: []const u8, kind: Kind, offset: u32, provider: providers.Provider, revalidate: bool = false },
    versions: struct { project: providers.Project, kind: Kind },
    prepare: struct { version: providers.Version, kind: Kind, choices: []const providers.DependencyChoice },
    import_pack: struct { absolute_path: []const u8, identity: manifest.PackIdentity },
    inspected_pack: manifest.PackIdentity,
    update: struct { provider: providers.Provider, project_id: []const u8, version_id: []const u8, kind: Kind },
    resolve: ResolveRequest,
    resolve_pack_references: ResolveRequest,
    commit: Proposal,
    remove: []const u8,
    enabled_toggle: struct { paths: []const []const u8, enabled: bool },
    delete_local: []const []const u8,
    recover: []const u8,
};

const clone = @import("../core/pack_install.zig").clone;
const Selection = struct {
    arena: std.heap.ArenaAllocator,
    instance: config.Instance,
    fn create(a: A, instance: config.Instance) !*Selection {
        const self = try a.create(Selection);
        errdefer a.destroy(self);
        self.* = .{ .arena = .init(a), .instance = undefined };
        errdefer self.arena.deinit();
        self.instance = try clone(config.Instance, self.arena.allocator(), instance);
        return self;
    }
    fn destroy(self: *Selection, a: A) void {
        self.arena.deinit();
        a.destroy(self);
    }
};
const Result = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    catalog: ?providers.Catalog = null,
    versions: ?providers.VersionSet = null,
    candidates: []const providers.Version = &.{},
    dependency_issues: []const providers.DependencyIssue = &.{},
    proposal: ?Proposal = null,
    installed: ?manifest.Manifest = null,
    transactions: ?[]const []const u8 = null,
    report: ?install.Report = null,
    fn deinit(self: *Result) void {
        if (self.report) |*report| report.deinit();
        self.arena.deinit();
    }
};
pub const Job = struct {
    allocator: A,
    arena: std.heap.ArenaAllocator,
    io: Io,
    paths: instances.Paths,
    instance: config.Instance,
    request: Request,
    options: Options,
    connections: u16,
    task: ?*tasks.Task = null,
    held: bool = false,
    borrowed_hold: bool = false,
    recovery_verified: bool = false,
    current: bool = true,
    done: std.atomic.Value(bool) = .init(false),
    future: ?Io.Future(void) = null,
    failure: ?anyerror = null,
    result: Result = .{},
    next_retired: ?*Job = null,
    cleanup_retired: ?*Job = null,
    cleanup_preview: ?*Job = null,
    stage_discarded: bool = false,
    inspection: ?packs.Inspection = null,
    metadata_requests: usize = 0,
    fn create(a: A, io: Io, paths: *const instances.Paths, instance: config.Instance, request: Request, options: Options, connections: u16) !*Job {
        const self = try a.create(Job);
        errdefer a.destroy(self);
        self.* = .{ .allocator = a, .arena = .init(a), .io = io, .paths = paths.*, .instance = undefined, .request = undefined, .options = options, .connections = connections };
        errdefer self.arena.deinit();
        const owned = self.arena.allocator();
        self.paths.root = try owned.dupe(u8, paths.root);
        self.paths.minecraft = try owned.dupe(u8, paths.minecraft);
        self.paths.vela = try owned.dupe(u8, paths.vela);
        self.options.transport_options.approved_download_hosts = try clone([]const []const u8, owned, options.transport_options.approved_download_hosts);
        self.options.transport_options.http.proxy = try clone(?[]const u8, owned, options.transport_options.http.proxy);
        self.options.transport_options.http.ca_bundle = try clone(?[]const u8, owned, options.transport_options.http.ca_bundle);
        self.options.transport_options.cache_root = try clone(?[]const u8, owned, options.transport_options.cache_root);
        self.instance = try clone(config.Instance, owned, instance);
        self.request = try clone(Request, owned, request);
        // Paths methods allocate on the owning worker, never the UI allocator.
        self.paths.allocator = std.heap.page_allocator;
        return self;
    }
    fn destroy(self: *Job) void {
        if (self.inspection) |*inspection| inspection.deinit();
        self.result.deinit();
        self.arena.deinit();
        self.allocator.destroy(self);
    }
    fn stage(self: *const Job) ?[]const u8 {
        return if (self.result.proposal) |proposal| proposal.stage_path else null;
    }
    fn discardStage(self: *Job) void {
        const path = self.stage() orelse {
            self.stage_discarded = true;
            return;
        };
        if (self.stage_discarded) return;
        packs.cleanup(self.io, path) catch |err| {
            if (err != error.FileNotFound) return;
        };
        self.stage_discarded = true;
    }
    fn discardReserved(self: *Job, old: *Job) void {
        if (!std.mem.eql(u8, self.instance.id, old.instance.id)) return;
        nestedAcquire(self, self.instance.id) catch return;
        old.discardStage();
    }
    fn cleanupWork(self: *Job) void {
        var retired = self.cleanup_retired;
        while (retired) |old| : (retired = old.next_retired) self.discardReserved(old);
        if (self.cleanup_preview) |old| {
            if (self.failure == null and !optionalEqual(self.stage(), old.stage())) self.discardReserved(old);
        }
        if (self.failure != null and self.stage() != null) {
            const retained = if (self.cleanup_preview) |old| old.stage() else null;
            if (!optionalEqual(self.stage(), retained)) self.discardReserved(self);
        }
        if (self.inspection) |*inspection| {
            if (self.held) {
                nestedAcquire(self, self.instance.id) catch return;
                inspection.cleanup(self.io) catch {};
            }
        }
    }
    pub fn gameDirectory(self: *Job) !?Io.Dir {
        return openGameDirectory(self);
    }
    pub fn nestedAcquire(context: ?*anyopaque, id: []const u8) anyerror!void {
        const self: *Job = @ptrCast(@alignCast(context.?));
        if (!self.held or !std.mem.eql(u8, id, self.instance.id)) return error.LeaseNotHeld;
        const recheck = self.options.worker_recheck orelse self.options.lease.recheck;
        try recheck(self.options.lease.context, id);
    }
    fn nestedRelease(_: ?*anyopaque, _: []const u8) void {}
    fn nestedLease(self: *Job) install.Lease {
        return .{ .context = self, .acquire = nestedAcquire, .recheck = nestedAcquire, .release = nestedRelease };
    }
    pub fn cancelToken(self: *Job) *const std.atomic.Value(bool) {
        return &self.task.?.cancellation;
    }
    pub fn check(self: *Job) !void {
        try fs.cancelled(self.io, self.cancelToken(), null);
        if (self.held) try nestedAcquire(self, self.instance.id);
    }
    fn run(self: *Job) void {
        defer self.done.store(true, .release);
        defer self.cleanupWork();
        runBackend(self) catch |err| {
            self.failure = err;
        };
    }
};

pub const Manager = struct {
    const max_detached_searches = 4;
    allocator: A,
    io: Io,
    paths: *const instances.Paths,
    registry: *tasks.Registry,
    options: Options,
    provider: providers.Provider = .modrinth,
    policy_generation: u64 = 0,
    connections: u16 = 8,
    selected: ?*Selection = null,
    active: ?*Job = null,
    detached_searches: [max_detached_searches]?*Job = @splat(null),
    pinned: ?*Job = null,
    recovery_attempt: ?*Job = null,
    catalog_job: ?*Job = null,
    versions_job: ?*Job = null,
    proposal_job: ?*Job = null,
    local_job: ?*Job = null,
    installed_revision: u64 = 0,
    report_job: ?*Job = null,
    retired_stages: ?*Job = null,
    pending_refresh: bool = false,
    joining: bool = false,
    shutting_down: bool = false,
    failure: ?anyerror = null,
    pub fn init(a: A, io: Io, paths: *const instances.Paths, registry: *tasks.Registry, lease: install.Lease) !Manager {
        return initOptions(a, io, paths, registry, .{ .lease = lease });
    }
    pub fn initOptions(a: A, io: Io, paths: *const instances.Paths, registry: *tasks.Registry, options: Options) !Manager {
        return .{ .allocator = a, .io = io, .paths = paths, .registry = registry, .options = options };
    }
    pub fn deinit(self: *Manager) void {
        self.cancel();
        if (self.active) |job| {
            if (job.future) |*future| future.await(self.io);
            self.finishTask(job);
            self.release(job);
            self.retireOwned(job, null);
            self.active = null;
        }
        self.cancelAndJoinDetachedSearches();
        if (self.recovery_attempt) |job| job.destroy();
        if (self.pinned) |job| {
            self.release(job);
            job.destroy();
        }
        self.pinned = null;
        self.recovery_attempt = null;
        self.clearPublished();
        self.cleanupRetiredShutdown();
        while (self.retired_stages) |old| {
            self.retired_stages = old.next_retired;
            old.destroy();
        }
        if (self.selected) |selection| selection.destroy(self.allocator);
        self.selected = null;
    }
    fn retireOwned(self: *Manager, job: *Job, next_stage: ?[]const u8) void {
        if (!job.stage_discarded and job.stage() != null and !optionalEqual(job.stage(), next_stage)) {
            job.next_retired = self.retired_stages;
            self.retired_stages = job;
        } else job.destroy();
    }
    fn retirePreview(self: *Manager, next_stage: ?[]const u8) void {
        if (self.proposal_job) |old| self.retireOwned(old, next_stage);
        self.proposal_job = null;
    }
    fn collectRetired(self: *Manager) void {
        var cursor = &self.retired_stages;
        while (cursor.*) |old| {
            if (old.stage_discarded) {
                cursor.* = old.next_retired;
                old.destroy();
            } else cursor = &old.next_retired;
        }
    }
    fn cleanupRetiredShutdown(self: *Manager) void {
        if (self.retired_stages == null) return;
        const task = self.registry.create(.modpack_install, "Discard staged packs") catch return;
        self.registry.start(task) catch |err| {
            self.registry.finish(task, .{ .failed = err });
            return;
        };
        var cleanup_error: ?anyerror = null;
        var node = self.retired_stages;
        while (node) |old| : (node = old.next_retired) {
            if (old.stage_discarded) continue;
            self.options.lease.acquire(self.options.lease.context, old.instance.id) catch |err| {
                if (cleanup_error == null) cleanup_error = err;
                continue;
            };
            var future = self.io.concurrent(Job.discardStage, .{old}) catch |err| {
                self.options.lease.release(self.options.lease.context, old.instance.id);
                if (cleanup_error == null) cleanup_error = err;
                continue;
            };
            future.await(self.io);
            self.options.lease.release(self.options.lease.context, old.instance.id);
            if (!old.stage_discarded and cleanup_error == null) cleanup_error = error.StageCleanupFailed;
        }
        self.registry.finish(task, if (cleanup_error) |err| .{ .failed = err } else .succeeded);
        self.collectRetired();
    }
    fn clearPublished(self: *Manager) void {
        self.retirePreview(null);
        self.installed_revision +%= 1;
        inline for (.{ "catalog_job", "versions_job", "local_job", "report_job" }) |field| {
            if (@field(self, field)) |job| job.destroy();
            @field(self, field) = null;
        }
    }
    pub fn select(self: *Manager, instance: ?config.Instance) !void {
        if (self.pinned != null) return error.RecoveryRequired;
        if (self.active) |job| if (job.held) return error.ContentWorkerBusy;
        if (instance) |value| {
            if (!config.validId(value.id) or !config.validId(value.name)) return error.UnsafeInstance;
            if (self.selected) |selected| if (sameInstance(selected.instance, value)) return;
        } else if (self.selected == null) return;
        const next = if (instance) |value| try Selection.create(self.allocator, value) else null;
        self.cancel();
        if (self.active) |job| job.current = false;
        self.clearPublished();
        if (self.selected) |old| old.destroy(self.allocator);
        self.selected = next;
        self.policy_generation +%= 1;
        self.failure = null;
        self.pending_refresh = next != null;
        if (self.active == null and self.pending_refresh) {
            self.pending_refresh = false;
            self.refresh() catch |err| {
                self.failure = err;
            };
        }
    }
    pub fn snapshot(self: *const Manager) Snapshot {
        var snap: Snapshot = .{ .instance = if (self.pinned) |job| job.instance else if (self.selected) |selected| selected.instance else null, .provider = self.provider, .policy_generation = self.policy_generation, .curseforge_available = self.canResolvePackReferences(), .busy = self.isBusy(), .failure = self.failure };
        snap.installed_revision = self.installed_revision;
        if (self.catalog_job) |job| if (job.result.catalog) |catalog| {
            snap.catalog = catalog.projects;
        };
        if (self.versions_job) |job| if (job.result.versions) |versions| {
            snap.versions = versions.versions;
        };
        if (self.proposal_job) |job| {
            snap.candidates = job.result.candidates;
            snap.dependency_issues = job.result.dependency_issues;
            if (job.result.proposal) |*proposal| snap.proposal = proposal;
        }
        if (self.local_job) |job| {
            if (job.result.installed) |installed| {
                snap.installed = installed.files;
                snap.pack_membership = installed.pack_membership;
            }
            snap.transactions = job.result.transactions orelse &.{};
        }
        if (self.report_job) |job| if (job.result.report) |*report| {
            snap.report = report;
        };
        if (self.pinned) |job| {
            snap.transactions = if (self.recovery_attempt) |attempt| attempt.result.transactions orelse job.result.transactions orelse &.{} else job.result.transactions orelse &.{};
            snap.recovery_required = true;
        }
        if (self.active) |job| if (job.task) |task| {
            snap.progress = task.progress();
        };
        return snap;
    }
    pub fn isBusy(self: *const Manager) bool {
        return self.active != null or self.pending_refresh;
    }
    pub fn shutdownOperation(self: *const Manager) ?@import("../core/shutdown.zig").Operation {
        const job = self.active orelse return null;
        return switch (job.request) {
            .commit => |proposal| if (proposal.removal) null else switch (proposal.kind) {
                .mod => .mod_install,
                .resourcepack => .resourcepack_install,
                .shader => .shader_install,
                .modpack => if (self.snapshot().pack_membership != null) .pack_update else .pack_install,
            },
            else => null,
        };
    }

    pub fn beginShutdown(self: *Manager) void {
        self.shutting_down = true;
        self.pending_refresh = false;
        const job = self.active orelse return;
        switch (job.request) {
            // Already submitted local edits and recovery finish their transaction.
            .enabled_toggle, .delete_local, .recover => {},
            .commit => |proposal| if (!proposal.removal) self.cancel(),
            else => self.cancel(),
        }
    }

    pub fn setDownloadConnections(self: *Manager, connections: u16) !void {
        if (connections == 0 or connections > 64) return error.InvalidConnections;
        self.connections = connections;
    }
    pub fn cancel(self: *Manager) void {
        self.pending_refresh = false;
        if (self.active) |job| if (job.task) |task| {
            _ = self.registry.cancel(task.id);
        };
    }
    /// Stop page-owned discovery without waiting on network I/O. tick retains
    /// worker ownership and recovery checks, but never publishes abandoned data.
    pub fn cancelMetadata(self: *Manager) void {
        const job = self.active orelse return;
        switch (job.request) {
            .search, .versions, .prepare, .resolve => {},
            else => return,
        }
        job.current = false;
        const refresh_pending = self.pending_refresh;
        self.cancel();
        self.pending_refresh = refresh_pending;
    }
    /// Detach an in-flight catalog search so it finishes populating the HTTP
    /// disk cache in the background without blocking channel switches or
    /// publishing stale UI data.
    pub fn detachSearch(self: *Manager) void {
        self.reapDetachedSearches();
        const job = self.active orelse return;
        if (job.request != .search) return;
        for (&self.detached_searches) |*slot| {
            if (slot.* == null) {
                job.current = false;
                self.active = null;
                slot.* = job;
                return;
            }
        }
        // Pool full: signal cancel asynchronously without blocking the UI thread;
        // tick() reaps both the oldest detached search and the active search.
        if (self.detached_searches[0]) |oldest| {
            if (oldest.task) |task| _ = self.registry.cancel(task.id);
        }
        self.cancelMetadata();
    }
    pub fn hasDetachedSearches(self: *const Manager) bool {
        for (self.detached_searches) |slot| if (slot != null) return true;
        return false;
    }
    fn reapDetachedSearches(self: *Manager) void {
        for (&self.detached_searches) |*slot| {
            const job = slot.* orelse continue;
            if (!job.done.load(.acquire)) continue;
            if (job.future) |*future| future.await(self.io);
            self.finishTask(job);
            job.destroy();
            slot.* = null;
        }
    }
    fn cancelAndJoinDetachedSearches(self: *Manager) void {
        for (&self.detached_searches) |*slot| {
            const job = slot.* orelse continue;
            if (job.task) |task| _ = self.registry.cancel(task.id);
        }
        for (&self.detached_searches) |*slot| {
            const job = slot.* orelse continue;
            if (job.future) |*future| future.await(self.io);
            self.finishTask(job);
            job.destroy();
            slot.* = null;
        }
    }
    /// Shutdown only: join the owned worker and publish its outcome through tick.
    pub fn cancelAndJoin(self: *Manager) void {
        self.cancel();
        self.joining = true;
        defer {
            self.joining = false;
            self.pending_refresh = false;
        }
        if (self.active) |job| {
            if (job.future) |*future| future.await(self.io);
            self.tick();
        }
        self.cancelAndJoinDetachedSearches();
    }
    pub fn refresh(self: *Manager) !void {
        try self.start(.refresh);
    }
    pub fn search(self: *Manager, query: []const u8, kind: Kind, offset: u32) !void {
        try self.searchWithMode(query, kind, offset, false);
    }
    pub fn searchRevalidate(self: *Manager, query: []const u8, kind: Kind, offset: u32) !void {
        try self.searchWithMode(query, kind, offset, true);
    }
    fn searchWithMode(self: *Manager, query: []const u8, kind: Kind, offset: u32, revalidate: bool) !void {
        if (query.len > 512 or !std.unicode.utf8ValidateSlice(query)) return error.InvalidQuery;
        if (self.provider == .curseforge and !self.canResolvePackReferences()) return error.ProviderDisabled;
        try self.start(.{ .search = .{ .query = query, .kind = kind, .offset = offset, .provider = self.provider, .revalidate = revalidate } });
    }
    pub fn loadVersions(self: *Manager, project: providers.Project, kind: Kind) !void {
        if (project.provider != self.provider) return error.ProviderMismatch;
        if (project.provider == .curseforge and !self.canResolvePackReferences()) return error.ProviderDisabled;
        if (!providers.validToken(project.id)) return error.InvalidId;
        try self.start(.{ .versions = .{ .project = project, .kind = kind } });
    }
    pub fn prepareVersion(self: *Manager, version: providers.Version, kind: Kind, choices: []const providers.DependencyChoice) !void {
        if (!providers.validToken(version.id) or !providers.validToken(version.project_id)) return error.InvalidId;
        if (version.provider == .curseforge and !self.canResolvePackReferences()) return error.ProviderDisabled;
        try self.start(.{ .prepare = .{ .version = version, .kind = kind, .choices = choices } });
    }
    pub fn prepareUpdate(self: *Manager, provider: providers.Provider, project_id: []const u8, version_id: []const u8, kind: Kind) !void {
        if (!providers.validToken(project_id) or !providers.validToken(version_id)) return error.InvalidId;
        if (provider == .curseforge and !self.canResolvePackReferences()) return error.ProviderDisabled;
        try self.start(.{ .update = .{ .provider = provider, .project_id = project_id, .version_id = version_id, .kind = kind } });
    }
    pub fn selectProvider(self: *Manager, provider: providers.Provider) !void {
        if (self.provider == provider) return;
        if (self.isBusy()) return error.ContentWorkerBusy;
        if (self.pinned != null) return error.RecoveryRequired;
        if (provider == .curseforge and !self.canResolvePackReferences()) return error.ProviderDisabled;
        if (provider != .modrinth and provider != .curseforge) return error.ProviderDisabled;
        self.clearPublished();
        self.provider = provider;
        self.policy_generation +%= 1;
        self.pending_refresh = self.selected != null;
    }
    pub fn importInspectedFor(self: *Manager, inspection: *packs.Inspection, identity: manifest.PackIdentity) !void {
        if (!providers.validToken(identity.project_id) or !providers.validToken(identity.version_id)) return error.InvalidId;
        if (inspection.provider != identity.provider or inspection.pack.identity.provider != inspection.provider) return error.ProviderMismatch;
        try validateAbsolute(inspection.archive_absolute_path);
        for (inspection.source_sha256) |byte| if (!std.ascii.isHex(byte) or std.ascii.isUpper(byte)) return error.ArchiveIdentityMismatch;
        try validateAbsolute(inspection.stage_absolute_path);
        try self.startOwned(.{ .inspected_pack = identity }, inspection);
    }
    pub fn importPackFor(self: *Manager, absolute_path: []const u8, identity: manifest.PackIdentity) !void {
        try validateAbsolute(absolute_path);
        if (!providers.validToken(identity.project_id) or !providers.validToken(identity.version_id)) return error.InvalidId;
        try self.start(.{ .import_pack = .{ .absolute_path = absolute_path, .identity = identity } });
    }
    pub fn setCurseForgePolicy(self: *Manager, policy: CurseForgePolicy) !void {
        if (self.isBusy()) return error.ContentWorkerBusy;
        if (self.pinned != null) return error.RecoveryRequired;
        if (policy.credential_ref) |reference| if (!credentials.validateReference(&reference)) return error.InvalidReference;
        if (std.meta.eql(self.options.curseforge, policy)) return;
        self.options.curseforge = policy;
        self.policy_generation +%= 1;
        self.clearPublished();
        if (self.provider == .curseforge and !self.canResolvePackReferences()) self.provider = .modrinth;
        self.pending_refresh = self.selected != null;
    }
    pub fn canResolvePackReferences(self: *const Manager) bool {
        const policy = self.options.curseforge;
        const reference = policy.credential_ref orelse return false;
        return policy.enabled and policy.terms_approved and credentials.validateReference(&reference) and self.options.transport_options.allow_curseforge;
    }
    pub fn resolvePackReferences(self: *Manager, choices: []const providers.DependencyChoice, decisions: []const manifest.ConflictDecision, manual_files: []const install.ManualFile, optional: []const OptionalChoice) !void {
        if (self.isBusy()) return error.ContentWorkerBusy;
        if (!self.canResolvePackReferences()) return error.ProviderDisabled;
        const snap = self.snapshot();
        const proposal = snap.proposal orelse return error.NoProposal;
        const pack = proposal.pack orelse return error.NoPack;
        if (pack.identity.provider != .curseforge) return error.ProviderMismatch;
        for (manual_files) |file| {
            if (!manifest.safeRelativePath(file.path)) return error.UnsafePath;
            try validateAbsolute(file.source_absolute_path);
        }
        try self.start(.{ .resolve_pack_references = .{ .proposal = proposal.*, .candidates = snap.candidates, .choices = choices, .decisions = decisions, .manual_files = manual_files, .optional = optional } });
    }
    pub fn resolve(self: *Manager, choices: []const providers.DependencyChoice, decisions: []const manifest.ConflictDecision, manual_files: []const install.ManualFile, optional: []const OptionalChoice) !void {
        const snap = self.snapshot();
        const proposal = snap.proposal orelse return error.NoProposal;
        for (manual_files) |file| {
            if (!manifest.safeRelativePath(file.path)) return error.UnsafePath;
            try validateAbsolute(file.source_absolute_path);
        }
        try self.start(.{ .resolve = .{ .proposal = proposal.*, .candidates = snap.candidates, .choices = choices, .decisions = decisions, .manual_files = manual_files, .optional = optional } });
    }
    pub fn commit(self: *Manager) !void {
        const proposal = self.snapshot().proposal orelse return error.NoProposal;
        if (!proposal.ready) return error.IncompleteContent;
        try self.start(.{ .commit = proposal.* });
    }
    pub fn toggleEnabled(self: *Manager, paths: []const []const u8, enabled: bool) !void {
        if (paths.len == 0 or self.snapshot().recovery_required) return error.ContentControlsLocked;
        for (paths) |path| {
            if (!manifest.safeRelativePath(path) or !std.mem.startsWith(u8, path, "mods/")) return error.ContentControlsLocked;
        }
        try self.start(.{ .enabled_toggle = .{ .paths = paths, .enabled = enabled } });
    }
    pub fn deleteLocal(self: *Manager, paths: []const []const u8) !void {
        if (paths.len == 0 or self.snapshot().recovery_required) return error.ContentControlsLocked;
        for (paths) |path| {
            if (!manifest.safeRelativePath(path) or manifest.protectedPath(path)) return error.UnsafePath;
            const split = proposal_mod.splitLocalContentPath(path) orelse return error.UnsafePath;
            if (!fs.safeComponent(split.name)) return error.UnsafePath;
        }
        try self.start(.{ .delete_local = paths });
    }
    pub fn prepareRemove(self: *Manager, path: []const u8) !void {
        if (!manifest.safeRelativePath(path) or manifest.protectedPath(path)) return error.UnsafePath;
        try self.start(.{ .remove = path });
    }
    pub fn recover(self: *Manager, transaction_id: []const u8) !void {
        if (!config.validId(transaction_id) or !std.mem.startsWith(u8, transaction_id, "txn-")) return error.UnsafeTransaction;
        try self.start(.{ .recover = transaction_id });
    }
    fn start(self: *Manager, request: Request) !void {
        try self.startOwned(request, null);
    }
    fn startOwned(self: *Manager, request: Request, inspection: ?*packs.Inspection) !void {
        if (self.isBusy()) return error.ContentWorkerBusy;
        if (self.pinned != null and request != .recover) return error.RecoveryRequired;
        const instance = if (self.pinned) |pinned| pinned.instance else if (self.selected) |selected| selected.instance else return error.NoSelectedInstance;
        const job = try Job.create(self.allocator, self.io, self.paths, instance, request, self.options, self.connections);
        errdefer job.destroy();
        if (request == .enabled_toggle) if (self.local_job) |published| {
            if (published.result.installed) |installed| job.result.installed = try clone(manifest.Manifest, job.result.arena.allocator(), installed);
            job.result.transactions = try clone([]const []const u8, job.result.arena.allocator(), published.result.transactions orelse &.{});
        };
        const needs_lease = request != .search and request != .versions;
        if (self.pinned != null) {
            try self.options.lease.recheck(self.options.lease.context, instance.id);
            job.held = true;
            job.borrowed_hold = true;
        } else if (needs_lease) {
            try self.options.lease.acquire(self.options.lease.context, instance.id);
            job.held = true;
        }
        errdefer self.release(job);
        if (job.held) {
            job.cleanup_retired = self.retired_stages;
            if (request == .prepare or request == .update or request == .import_pack or request == .inspected_pack or request == .remove or request == .commit or request == .recover) job.cleanup_preview = self.proposal_job;
        }
        const kind: tasks.Kind = if (request == .import_pack or request == .inspected_pack or request == .resolve_pack_references or (request == .prepare and request.prepare.kind == .modpack) or (request == .update and request.update.kind == .modpack)) .modpack_install else .mod_install;
        const is_primary = request == .commit or request == .import_pack or request == .inspected_pack or request == .recover;
        const task_title = switch (request) {
            .commit => try std.fmt.allocPrint(job.arena.allocator(), "安装资源 · {s}", .{instance.name}),
            .import_pack, .inspected_pack => "导入整合包",
            .recover => try std.fmt.allocPrint(job.arena.allocator(), "恢复资源安装 · {s}", .{instance.name}),
            else => title(request),
        };
        const task = if (is_primary) try self.registry.createPrimary(kind, task_title) else try self.registry.create(kind, task_title);
        job.task = task;
        self.registry.start(task) catch |err| {
            self.registry.finish(task, .{ .failed = err });
            return err;
        };
        task.report(if (request == .commit) .installing else if (request == .import_pack) .extracting else .metadata, 0, null);
        if (inspection) |owned| job.inspection = owned.*;
        if (self.options.fixture_spawn_failure) |err| {
            job.inspection = null;
            self.registry.finish(task, .{ .failed = err });
            return err;
        }
        job.future = self.io.concurrent(Job.run, .{job}) catch |err| {
            // A rejected spawn has not adopted the caller's inspection.
            job.inspection = null;
            self.registry.finish(task, .{ .failed = err });
            return err;
        };
        if (inspection) |owned| owned.* = undefined;
        self.active = job;
        self.failure = null;
    }
    fn release(self: *Manager, job: *Job) void {
        if (job.held and !job.borrowed_hold) {
            self.options.lease.release(self.options.lease.context, job.instance.id);
            job.held = false;
        }
    }
    fn finishTask(self: *Manager, job: *Job) void {
        const committed = if (job.request == .recover) job.recovery_verified else if (job.result.report) |report| report.committed else false;
        const outcome: tasks.Outcome = if (committed) .succeeded else if (job.failure) |err| if (err == error.Canceled) .canceled else .{ .failed = err } else .succeeded;
        if (job.task) |task| self.registry.finish(task, outcome);
    }
    pub fn tick(self: *Manager) void {
        self.reapDetachedSearches();
        if (self.active) |job| {
            if (!job.done.load(.acquire)) return;
            if (job.future) |*future| future.await(self.io);
            self.active = null;
            self.collectRetired();
            self.finishTask(job);
            if (job.failure != null and job.failure.? == error.RecoveryRequired) {
                self.pending_refresh = false;
                self.failure = error.RecoveryRequired;
                if (self.pinned == null) {
                    self.pinned = job;
                } else {
                    if (self.recovery_attempt) |old| old.destroy();
                    self.recovery_attempt = job;
                }
                return;
            }
            if (self.pinned) |pinned| {
                if (!job.recovery_verified) {
                    self.failure = job.failure orelse error.RecoveryRequired;
                    if (self.recovery_attempt) |old| old.destroy();
                    self.recovery_attempt = job;
                    return;
                }
                if (self.recovery_attempt) |old| old.destroy();
                self.recovery_attempt = null;
                self.release(pinned);
                pinned.destroy();
                self.pinned = null;
                job.held = false;
                job.borrowed_hold = false;
            }
            self.release(job);
            if (!job.current) self.retireOwned(job, if (self.proposal_job) |old| old.stage() else null) else {
                const committed = if (job.result.report) |report| report.committed or report.recovered else false;
                if (job.failure != null and !committed) {
                    self.failure = job.failure;
                    self.retireOwned(job, if (self.proposal_job) |old| old.stage() else null);
                } else {
                    self.failure = if (committed) null else job.failure;
                    const field: []const u8 = switch (job.request) {
                        .search => "catalog_job",
                        .versions => "versions_job",
                        .prepare, .update, .import_pack, .inspected_pack, .resolve, .resolve_pack_references, .remove => "proposal_job",
                        .commit, .recover => "report_job",
                        .refresh, .enabled_toggle, .delete_local => "local_job",
                    };
                    inline for (.{ "catalog_job", "versions_job", "proposal_job", "local_job", "report_job" }) |name| if (std.mem.eql(u8, field, name)) {
                        if (comptime std.mem.eql(u8, name, "proposal_job")) self.retirePreview(job.stage()) else if (@field(self, name)) |old| old.destroy();
                        @field(self, name) = job;
                        if (comptime std.mem.eql(u8, name, "local_job")) self.installed_revision +%= 1;
                    };
                    if (committed) {
                        self.retirePreview(null);
                        self.pending_refresh = !self.shutting_down and self.selected != null and job.request != .enabled_toggle and job.request != .delete_local;
                    }
                }
            }
            // Coordinator publishes releases until the next app tick. Do not
            // reacquire this mutation for a refresh in the same completion poll.
            return;
        }
        if (self.active == null and self.pending_refresh and !self.joining) {
            self.pending_refresh = false;
            self.refresh() catch |err| {
                if (err == error.InstanceBusy) {
                    self.pending_refresh = true;
                    return;
                }
                self.failure = err;
            };
        }
    }
};

fn sameInstance(a: config.Instance, b: config.Instance) bool {
    return std.mem.eql(u8, a.id, b.id) and std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, a.minecraft_version, b.minecraft_version) and a.loader == b.loader and optionalEqual(a.loader_version, b.loader_version);
}
fn optionalEqual(a: ?[]const u8, b: ?[]const u8) bool {
    return if (a) |left| if (b) |right| std.mem.eql(u8, left, right) else false else b == null;
}
pub fn validateAbsolute(path: []const u8) !void {
    if (path.len == 0 or path.len > 4096 or !std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return error.AbsolutePathRequired;
}
fn title(request: Request) []const u8 {
    return switch (request) {
        .search => "Content search",
        .versions => "Content versions",
        .prepare, .update, .resolve, .resolve_pack_references => "Review content",
        .import_pack, .inspected_pack => "Import modpack",
        .commit => "Install content",
        .remove => "Review removal",
        .enabled_toggle => |request_state| if (request_state.enabled) "Enable mod" else "Disable mod",
        .delete_local => "Delete content",
        .recover => "Recover content",
        .refresh => "Installed content",
    };
}

fn openGameDirectory(job: *Job) !?Io.Dir {
    const root = try fs.openAbsolute(job.io, job.paths.root);
    defer root.close(job.io);
    const minecraft = fs.child(root, job.io, ".minecraft", false, false) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer minecraft.close(job.io);
    const versions = fs.child(minecraft, job.io, "versions", false, false) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer versions.close(job.io);
    return fs.child(versions, job.io, job.instance.name, false, false) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
}
fn runBackend(job: *Job) !void {
    try job.check();
    var adapter = try transport.Adapter.init(std.heap.page_allocator, job.io, job.cancelToken(), job.connections, job.options.transport_options);
    defer adapter.deinit();
    adapter.telemetry = job.task;
    switch (job.request) {
        .refresh => try proposal_mod.localSnapshot(job),
        .enabled_toggle => |value| try proposal_mod.toggleLocal(job, value.paths, value.enabled),
        .delete_local => |paths| try proposal_mod.deleteLocal(job, paths),
        .search => |request| {
            if (request.revalidate) adapter.cache_mode = .revalidate;
            try remote.searchContent(job, &adapter, request.query, request.kind, request.offset);
        },
        .versions => |request| job.result.versions = .{ .versions = try remote.fetchProviderVersions(job, &adapter, request.project.provider, request.project.id, null, request.kind) },
        .prepare => |request| {
            const version = if (request.version.provider == .curseforge) blk: {
                const found = try remote.fetchCfVersions(job, request.version.project_id, request.version.id, request.kind);
                if (found.len != 1) return error.UnknownVersion;
                break :blk found[0];
            } else request.version;
            try remote.prepareSelected(job, &adapter, version, request.kind, request.choices);
        },
        .update => |request| {
            const found = try remote.fetchProviderVersions(job, &adapter, request.provider, request.project_id, request.version_id, request.kind);
            if (found.len != 1) return error.UnknownVersion;
            try remote.prepareSelected(job, &adapter, found[0], request.kind, &.{});
        },
        .import_pack => |request| try remote.prepareArchive(job, request.absolute_path, request.identity),
        .inspected_pack => |identity| try remote.prepareInspection(job, identity),
        .resolve => |request| try remote.resolveProposal(job, &adapter, request),
        .resolve_pack_references => |request| try remote.resolvePackReferences(job, &adapter, request),
        .remove => |path| try proposal_mod.prepareRemoval(job, &adapter, path),
        .commit => |proposal| {
            if (!proposal.ready or !proposal.dependencies_ready) return error.IncompleteContent;
            try Job.nestedAcquire(job, job.instance.id);
            if (proposal.pack != null and !(try game_ready.isReady(job))) return error.MissingGamePrerequisite;
            for (proposal.files) |file| if (file.record.provider == .curseforge and file.download == .remote and file.selected != false) {
                try providers.validateRemoteAuthorization(file.record.provider, file.record.project_id, file.record.version_id, .{ .filename = std.fs.path.basename(file.record.path), .hashes = file.record.hashes, .size = file.record.size, .download = file.download, .authorization = file.authorization }, remote.remotePolicy(job));
            };
            job.result.report = try install.execute(std.heap.page_allocator, job.io, .{ .paths = &job.paths, .instance_id = job.instance.id, .instance_name = job.instance.name, .plan = proposal.plan, .files = proposal.files, .lease = job.nestedLease(), .pack = proposal.pack, .prerequisites = proposal.prerequisites, .manual_files = proposal.manual_files, .allow_partial = !proposal.plan.fully_applied, .cancel = job.cancelToken(), .fetcher = adapter.fetcher(), .allow_curseforge_remote = job.options.allow_curseforge_remote, .approved_download_hosts = job.options.transport_options.approved_download_hosts });
            // After the durable commit, a late cancellation cannot revoke success.
            if (job.result.report.?.committed) {
                if (proposal.stage_path) |path| packs.cleanup(job.io, path) catch {};
            }
        },
        .recover => {
            job.recovery_verified = true;
        },
    }
}

comptime {
    _ = game_ready;
    _ = remote;
    _ = proposal_mod;
}
