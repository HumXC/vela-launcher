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
    search: struct { query: []const u8, kind: Kind, offset: u32, provider: providers.Provider },
    versions: struct { project: providers.Project, kind: Kind },
    prepare: struct { version: providers.Version, kind: Kind, choices: []const providers.DependencyChoice },
    import_pack: struct { absolute_path: []const u8, identity: manifest.PackIdentity },
    inspected_pack: manifest.PackIdentity,
    update: struct { provider: providers.Provider, project_id: []const u8, version_id: []const u8, kind: Kind },
    resolve: ResolveRequest,
    resolve_pack_references: ResolveRequest,
    commit: Proposal,
    remove: []const u8,
    enabled_toggle: struct { path: []const u8, enabled: bool },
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
            .enabled_toggle, .recover => {},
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
    }
    pub fn refresh(self: *Manager) !void {
        try self.start(.refresh);
    }
    pub fn search(self: *Manager, query: []const u8, kind: Kind, offset: u32) !void {
        if (query.len > 512 or !std.unicode.utf8ValidateSlice(query)) return error.InvalidQuery;
        if (self.provider == .curseforge and !self.canResolvePackReferences()) return error.ProviderDisabled;
        try self.start(.{ .search = .{ .query = query, .kind = kind, .offset = offset, .provider = self.provider } });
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
    pub fn toggleEnabled(self: *Manager, path: []const u8, enabled: bool) !void {
        if (!manifest.safeRelativePath(path) or !std.mem.startsWith(u8, path, "mods/") or self.snapshot().recovery_required) return error.ContentControlsLocked;
        try self.start(.{ .enabled_toggle = .{ .path = path, .enabled = enabled } });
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
        const task = try self.registry.create(kind, title(request));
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
                        .refresh, .enabled_toggle => "local_job",
                    };
                    inline for (.{ "catalog_job", "versions_job", "proposal_job", "local_job", "report_job" }) |name| if (std.mem.eql(u8, field, name)) {
                        if (comptime std.mem.eql(u8, name, "proposal_job")) self.retirePreview(job.stage()) else if (@field(self, name)) |old| old.destroy();
                        @field(self, name) = job;
                        if (comptime std.mem.eql(u8, name, "local_job")) self.installed_revision +%= 1;
                    };
                    if (committed) {
                        self.retirePreview(null);
                        self.pending_refresh = !self.shutting_down and self.selected != null and job.request != .enabled_toggle;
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
fn validateAbsolute(path: []const u8) !void {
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
pub fn readManifest(job: *Job, a: A) !manifest.Manifest {
    const empty: manifest.Manifest = .{ .instance_id = job.instance.id, .pack_version = "local", .files = &.{} };
    const root = try fs.openAbsolute(job.io, job.paths.root);
    defer root.close(job.io);
    const vela = fs.child(root, job.io, ".vela", false, false) catch |err| switch (err) {
        error.FileNotFound => return try clone(manifest.Manifest, a, empty),
        else => return err,
    };
    defer vela.close(job.io);
    const entries = fs.child(vela, job.io, "instances", false, false) catch |err| switch (err) {
        error.FileNotFound => return try clone(manifest.Manifest, a, empty),
        else => return err,
    };
    defer entries.close(job.io);
    const metadata = fs.child(entries, job.io, job.instance.id, false, false) catch |err| switch (err) {
        error.FileNotFound => return try clone(manifest.Manifest, a, empty),
        else => return err,
    };
    defer metadata.close(job.io);
    const bytes = fs.read(a, metadata, job.io, "content.json", providers.max_json_bytes) catch |err| switch (err) {
        error.FileNotFound => return try clone(manifest.Manifest, a, empty),
        else => return err,
    };
    var parsed = try manifest.parse(a, bytes);
    defer parsed.deinit();
    if (!std.mem.eql(u8, parsed.value.instance_id, job.instance.id)) return error.InstanceMismatch;
    var observed = try clone(manifest.Manifest, a, parsed.value);
    const game = try openGameDirectory(job);
    defer if (game) |dir| dir.close(job.io);
    observed.files = try @import("../core/content_state.zig").observe(a, job.io, game, observed.files);
    return observed;
}
fn localSnapshot(job: *Job) !void {
    const a = job.result.arena.allocator();
    job.result.installed = try readManifest(job, a);
    job.result.transactions = &.{};
}
fn fingerprintRecord(a: A, value: fs.Fingerprint) !manifest.ObservedFile {
    return .{ .path = "", .hashes = .{ .sha1 = try a.dupe(u8, &value.sha1), .sha256 = try a.dupe(u8, &value.sha256), .sha512 = try a.dupe(u8, &value.sha512) }, .size = value.size };
}
pub fn observe(job: *Job, a: A, previous: manifest.Manifest, desired: manifest.Manifest) ![]const manifest.ObservedFile {
    const game = (try openGameDirectory(job)) orelse return &.{};
    defer game.close(job.io);
    var records: std.ArrayList(manifest.ObservedFile) = .empty;
    for ([_][]const manifest.ManagedFile{ previous.files, desired.files }) |files| for (files) |file| {
        var seen = false;
        for (records.items) |record| if (std.ascii.eqlIgnoreCase(file.path, record.path)) {
            seen = true;
            break;
        };
        if (seen) continue;
        try job.check();
        if (manifest.toggleable(file)) {
            var counterpart = file;
            counterpart.enabled = !file.enabled;
            const reserved = try manifest.physicalPath(a, counterpart);
            const parent = fs.parent(game, job.io, reserved, false) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            if (parent) |entry| {
                defer entry.deinit(job.io);
                if (try fs.inspectEntry(entry.dir, job.io, entry.name) != null) return error.PathAlreadyExists;
            }
        }
        const physical = try manifest.physicalPath(a, file);
        const found = (try fs.fingerprint(game, job.io, physical, job.cancelToken(), null)) orelse continue;
        var record = try fingerprintRecord(a, found);
        record.path = try a.dupe(u8, file.path);
        try records.append(a, record);
    };
    return try records.toOwnedSlice(a);
}
test "existing instance proposals reject initial world sources before becoming ready" {
    const world: manifest.InstallFile = .{
        .record = .{ .path = "saves/World/level.dat", .provider = .modrinth, .project_id = "pack", .version_id = "v1", .hashes = .{ .sha1 = "a9993e364706816aba3e25717850c26c9cd0d89d" }, .size = 3, .identity_provenance = .pack_archive },
        .download = .{ .remote = "https://cdn.modrinth.com/world.dat" },
    };
    const pack: manifest.PackPlan = .{ .identity = .{ .provider = .modrinth, .project_id = "pack", .version_id = "v1" }, .name = "World Pack", .version = "v1", .minecraft_version = "1.21.1", .initial_world_files = &.{world} };
    try std.testing.expectError(error.ProtectedPath, desiredFor(std.testing.allocator, .{ .instance_id = "instance", .pack_version = "v0" }, &.{}, pack));
}

fn desiredFor(a: A, previous: manifest.Manifest, files: []const manifest.InstallFile, pack: ?manifest.PackPlan) !manifest.Manifest {
    if (pack) |value| if (value.initial_world_files.len != 0) return error.ProtectedPath;
    var records: std.ArrayList(manifest.ManagedFile) = .empty;
    var replacement: ?providers.Owned([]const []const u8) = null;
    defer if (replacement) |*owned| owned.deinit();
    if (pack) |value| replacement = try manifest.packReplacementPaths(a, previous, value.identity);
    for (previous.files) |old| {
        var replaced = false;
        if (replacement) |owned| for (owned.value) |path| {
            if (std.mem.eql(u8, path, old.path)) {
                replaced = true;
                break;
            }
        };
        if (pack == null) for (files) |new| {
            if (new.selected == false or (!new.required and new.selected == null)) continue;
            if (old.standalone and new.record.standalone and old.identity_provenance == .official_file and old.provider == new.record.provider and std.mem.eql(u8, old.project_id, new.record.project_id)) {
                replaced = true;
                break;
            }
        };
        if (!replaced) try records.append(a, old);
    }
    for (files) |file| if (file.selected != false) {
        if (!file.required and file.selected == null) continue;
        try records.append(a, file.record);
    };
    var membership = previous.pack_membership;
    if (pack) |value| {
        var owned = try manifest.membershipForPack(a, value);
        defer owned.deinit();
        membership = try clone(manifest.PackMembership, a, owned.value);
    } else if (membership) |value| {
        var paths: std.ArrayList([]const u8) = .empty;
        for (value.paths) |path| for (records.items) |file| {
            if (std.mem.eql(u8, path, file.path) and !file.standalone) {
                try paths.append(a, path);
                break;
            }
        };
        membership = .{ .identity = value.identity, .paths = try paths.toOwnedSlice(a) };
    }
    const desired: manifest.Manifest = .{ .schema_version = manifest.schema_version, .instance_id = previous.instance_id, .pack_version = if (pack) |value| value.identity.version_id else previous.pack_version, .files = try records.toOwnedSlice(a), .pack_membership = membership };
    try manifest.validate(desired);
    const bytes = try manifest.serialize(a, desired);
    defer a.free(bytes);
    var readback = try manifest.parse(a, bytes);
    defer readback.deinit();
    const replay = try manifest.serialize(a, readback.value);
    defer a.free(replay);
    if (!std.mem.eql(u8, replay, bytes)) return error.ReceiptReadbackMismatch;
    return desired;
}
fn verifyManual(job: *Job, file: manifest.InstallFile, mappings: []const install.ManualFile) !bool {
    for (mappings) |mapping| if (std.mem.eql(u8, mapping.path, file.record.path)) {
        try validateAbsolute(mapping.source_absolute_path);
        const dir = try fs.openAbsolute(job.io, std.fs.path.dirname(mapping.source_absolute_path) orelse return error.UnsafePath);
        defer dir.close(job.io);
        const source = try fs.openRegular(dir, job.io, std.fs.path.basename(mapping.source_absolute_path));
        defer source.close(job.io);
        const actual = try fs.stream(source, null, job.io, providers.max_file_bytes, job.cancelToken(), null);
        try actual.verify(file.record.hashes, file.record.size);
        return true;
    };
    return false;
}
fn included(file: manifest.InstallFile) bool {
    return file.selected != false and (file.required or file.selected == true);
}
fn memberPath(previous: manifest.Manifest, path: []const u8) bool {
    const membership = previous.pack_membership orelse return false;
    for (membership.paths) |owned| if (std.mem.eql(u8, owned, path)) return true;
    return false;
}
fn choiceScope(previous: manifest.Manifest, old: manifest.ManagedFile, new: manifest.ManagedFile, pack: ?manifest.PackPlan) bool {
    if (pack) |next| {
        if (new.standalone) return false;
        const prior = previous.pack_membership orelse return false;
        return !old.standalone and memberPath(previous, old.path) and prior.identity.provider == next.identity.provider and
            std.mem.eql(u8, prior.identity.project_id, next.identity.project_id);
    }
    return old.standalone and new.standalone;
}
fn officialProject(old: manifest.ManagedFile, new: manifest.ManagedFile) bool {
    return old.identity_provenance == .official_file and new.identity_provenance == .official_file and
        old.provider == new.provider and std.mem.eql(u8, old.project_id, new.project_id);
}
fn exactChoice(old: manifest.ManagedFile, new: manifest.ManagedFile) bool {
    if (!std.mem.eql(u8, old.path, new.path) or old.role != new.role) return false;
    if (old.provider != new.provider or old.identity_provenance != new.identity_provenance) return false;
    return if (old.identity_provenance == .official_file) officialProject(old, new) else true;
}
const NormalizedChoices = struct { files: []const manifest.InstallFile, pack: ?manifest.PackPlan, blocker: ?anyerror = null };
fn normalizeChoices(a: A, previous: manifest.Manifest, input: []const manifest.InstallFile, pack_input: ?manifest.PackPlan) !NormalizedChoices {
    const files = try a.dupe(manifest.InstallFile, input);
    const matched = try a.alloc(bool, previous.files.len);
    @memset(matched, false);
    var blocker: ?anyerror = null;
    for (files) |*file| {
        if (!manifest.toggleable(file.record)) continue;
        var exact: ?usize = null;
        var candidate: ?usize = null;
        var old_count: usize = 0;
        for (previous.files, 0..) |old, index| {
            if (!choiceScope(previous, old, file.record, pack_input)) continue;
            if (exactChoice(old, file.record)) exact = index;
            if (officialProject(old, file.record)) {
                candidate = index;
                old_count += 1;
            }
        }
        if (exact == null and candidate != null) {
            var new_count: usize = 0;
            for (files) |other| if (included(other) and officialProject(file.record, other.record)) {
                new_count += 1;
            };
            if (old_count == 1 and new_count == 1) exact = candidate else {
                for (previous.files) |old| if (!old.enabled and choiceScope(previous, old, file.record, pack_input) and officialProject(old, file.record)) {
                    blocker = error.DisabledIdentityUnresolved;
                };
            }
        }
        if (exact) |index| {
            matched[index] = true;
            if (!previous.files[index].enabled) file.record.enabled = false;
        }
    }
    if (pack_input) |pack| {
        const same_pack = if (previous.pack_membership) |prior| prior.identity.provider == pack.identity.provider and std.mem.eql(u8, prior.identity.project_id, pack.identity.project_id) else false;
        for (previous.files, 0..) |old, index| {
            if (old.enabled or !manifest.toggleable(old) or matched[index]) continue;
            if (same_pack and !old.standalone and memberPath(previous, old.path)) blocker = error.DisabledIdentityUnresolved;
        }
    }
    var normalized_pack = pack_input;
    if (normalized_pack) |*pack| {
        const pack_files = try a.dupe(manifest.InstallFile, pack.files);
        for (pack_files) |*file| for (files) |normalized| if (std.mem.eql(u8, file.record.path, normalized.record.path)) {
            file.record.enabled = normalized.record.enabled;
            break;
        };
        pack.files = pack_files;
    }
    return .{ .files = files, .pack = normalized_pack, .blocker = blocker };
}
/// Installed payload is not proof that a required mod is active.
fn disabledRequiredDependency(versions: []const providers.Version, desired: manifest.Manifest) bool {
    for (versions) |version| {
        var active = false;
        for (desired.files) |file| if (file.enabled and file.role == .content and file.provider == version.provider and std.mem.eql(u8, file.project_id, version.project_id) and std.mem.eql(u8, file.version_id, version.id)) {
            active = true;
            break;
        };
        if (!active) continue;
        for (version.dependencies) |dependency| {
            if (dependency.kind != .required) continue;
            var enabled = false;
            var disabled = false;
            for (desired.files) |file| {
                if (file.role != .content or file.provider != version.provider) continue;
                const matches = if (dependency.version_id) |id| std.mem.eql(u8, file.version_id, id) else if (dependency.project_id) |id| std.mem.eql(u8, file.project_id, id) else false;
                if (matches) {
                    if (file.enabled) enabled = true else disabled = true;
                }
            }
            if (disabled and !enabled) return true;
        }
    }
    return false;
}
pub fn makeProposal(job: *Job, input_files: []const manifest.InstallFile, input_pack: ?manifest.PackPlan, previous: manifest.Manifest, decisions: []const manifest.ConflictDecision, manual: []const install.ManualFile, dependencies_ready: bool, stage_path: ?[]const u8, kind: Kind, root: ?providers.VersionKey, choices: []const providers.DependencyChoice) !void {
    const a = job.result.arena.allocator();
    const normalized = try normalizeChoices(a, previous, input_files, input_pack);
    const files = normalized.files;
    const pack = normalized.pack;
    const desired = try desiredFor(a, previous, files, pack);
    const choice_blocker: ?anyerror = normalized.blocker orelse @as(?anyerror, if (disabledRequiredDependency(job.result.candidates, desired)) error.DisabledRequiredDependency else null);
    const active_dependencies_ready = dependencies_ready and choice_blocker == null;
    const observed = try observe(job, a, previous, desired);
    var plan = try manifest.buildUpdatePlan(a, previous, desired, observed, decisions, .{ .instance_id = job.instance.id, .instance_name = job.instance.name, .running = false });
    defer plan.deinit();
    if (choice_blocker != null) {
        plan.value.ready = false;
        plan.value.fully_applied = false;
    }
    var missing: usize = 0;
    var undecided: usize = 0;
    var manual_source_status: std.ArrayList(ManualSourceStatus) = .empty;
    for (files) |file| {
        if (file.selected == false) continue;
        if (!file.required and file.selected == null) {
            undecided += 1;
            continue;
        }
        if (file.download == .manual_required) {
            const verified = try verifyManual(job, file, manual);
            if (!verified) missing += 1;
            const source_path: ?[]const u8 = for (manual) |mapping| {
                if (std.mem.eql(u8, mapping.path, file.record.path)) break mapping.source_absolute_path;
            } else null;
            try manual_source_status.append(a, .{
                .path = try a.dupe(u8, file.record.path),
                .source_absolute_path = if (source_path) |path| try a.dupe(u8, path) else null,
                .verified = verified,
            });
        }
    }
    for (manual, 0..) |mapping, index| {
        var found = false;
        for (files) |file| if (std.mem.eql(u8, file.record.path, mapping.path) and file.download == .manual_required) {
            found = true;
            break;
        };
        if (!found) return error.UnknownManualFile;
        for (manual[0..index]) |other| if (std.mem.eql(u8, other.path, mapping.path)) return error.DuplicateManualFile;
    }
    var readiness_error: ?anyerror = null;
    const loader_ready = if (pack != null) game_ready.isReady(job) catch |err| blk: {
        if (err == error.OutOfMemory or err == error.Cancelled or err == error.Canceled) return err;
        readiness_error = err;
        break :blk false;
    } else true;
    const prerequisites: manifest.CompletionPrerequisites = .{ .overrides_processed = true, .dependencies_resolved = active_dependencies_ready, .loader_ready = loader_ready };
    const complete_pack = if (pack) |value| value.unresolved.len == 0 else true;
    job.result.proposal = .{
        .files = try clone([]const manifest.InstallFile, a, files),
        .manual_files = try clone([]const install.ManualFile, a, manual),
        .manual_source_status = try manual_source_status.toOwnedSlice(a),
        .pack = try clone(?manifest.PackPlan, a, pack),
        .plan = try clone(manifest.UpdatePlan, a, plan.value),
        .desired = try clone(manifest.Manifest, a, desired),
        .prerequisites = prerequisites,
        .stage_path = try clone(?[]const u8, a, stage_path),
        .ready = plan.value.ready and missing == 0 and undecided == 0 and active_dependencies_ready and complete_pack and loader_ready,
        .dependencies_ready = active_dependencies_ready,
        .missing_manual = missing,
        .blocker = choice_blocker orelse if (loader_ready) null else readiness_error orelse error.MissingGamePrerequisite,
        .root = try clone(?providers.VersionKey, a, root),
        .kind = kind,
        .choices = try clone([]const providers.DependencyChoice, a, choices),
    };
}
fn toggleLocal(job: *Job, path: []const u8, enabled: bool) !void {
    const a = job.result.arena.allocator();
    var document = if (job.result.installed) |cached| cached else try readManifest(job, a);
    const records = try a.dupe(manifest.ManagedFile, document.files);
    const logical = @import("../core/mod_path.zig").logical(path);
    for (records) |*record| if (std.mem.eql(u8, record.path, logical)) {
        record.enabled = enabled;
    };
    document.files = records;
    const game = try openGameDirectory(job) orelse return error.FileNotFound;
    defer game.close(job.io);
    const backup = try std.heap.page_allocator.dupe(u8, "");
    errdefer std.heap.page_allocator.free(backup);
    try job.check();
    const renamed = try @import("../core/mod_enabled.zig").setEnabled(a, job.io, game, path, enabled);
    // The filename is authoritative. No ownership receipt changes during a toggle.
    // Publish a committed rename even if cancellation arrives after it.
    job.result.installed = document;
    if (job.result.transactions == null) job.result.transactions = &.{};
    job.result.report = .{ .allocator = std.heap.page_allocator, .backup_directory = backup, .transaction_id = "", .applied_files = @intFromBool(renamed.changed), .fully_applied = true, .complete = true, .committed = true };
}
fn removalManifest(a: A, previous: manifest.Manifest, removed_path: []const u8, records: []const manifest.ManagedFile) !manifest.Manifest {
    var membership = previous.pack_membership;
    if (membership) |prior| {
        var paths: std.ArrayList([]const u8) = .empty;
        for (prior.paths) |path| if (!std.mem.eql(u8, path, removed_path)) try paths.append(a, path);
        membership = if (paths.items.len == 0) null else .{ .identity = prior.identity, .paths = try paths.toOwnedSlice(a) };
    }
    return .{ .schema_version = previous.schema_version, .instance_id = previous.instance_id, .pack_version = previous.pack_version, .files = records, .pack_membership = membership };
}
fn prepareRemoval(job: *Job, adapter: *transport.Adapter, path: []const u8) !void {
    const a = job.result.arena.allocator();
    const previous = try readManifest(job, a);
    var removed: ?manifest.ManagedFile = null;
    var records: std.ArrayList(manifest.ManagedFile) = .empty;
    for (previous.files) |file| if (std.mem.eql(u8, file.path, path)) {
        removed = file;
    } else try records.append(a, file);
    const target = removed orelse return error.UnmanagedFile;
    if (target.role == .content and std.mem.startsWith(u8, target.path, "mods/")) {
        for (records.items) |file| {
            if (file.role != .content or !std.mem.startsWith(u8, file.path, "mods/")) continue;
            if (file.identity_provenance == .pack_archive or file.identity_provenance == .pack_override) return error.UnverifiedDependencies;
            const found = try remote.fetchProviderVersions(job, adapter, file.provider, file.project_id, file.version_id, .mod);
            if (found.len != 1) return error.UnverifiedDependencies;
            for (found[0].dependencies) |dep| if (dep.kind == .required and ((dep.project_id != null and std.mem.eql(u8, dep.project_id.?, target.project_id)) or (dep.version_id != null and std.mem.eql(u8, dep.version_id.?, target.version_id)))) return error.RequiredByInstalledContent;
        }
    }
    const desired = try removalManifest(a, previous, path, try records.toOwnedSlice(a));
    const observed = try observe(job, a, previous, desired);
    var plan = try manifest.buildUpdatePlan(a, previous, desired, observed, &.{}, .{ .instance_id = job.instance.id, .instance_name = job.instance.name, .running = false });
    defer plan.deinit();
    job.result.proposal = .{ .plan = try clone(manifest.UpdatePlan, a, plan.value), .desired = try clone(manifest.Manifest, a, desired), .ready = plan.value.ready, .dependencies_ready = true, .removal = true };
}
fn runBackend(job: *Job) !void {
    try job.check();
    var adapter = try transport.Adapter.init(std.heap.page_allocator, job.io, job.cancelToken(), job.connections, job.options.transport_options);
    defer adapter.deinit();
    adapter.telemetry = job.task;
    switch (job.request) {
        .refresh => try localSnapshot(job),
        .enabled_toggle => |value| try toggleLocal(job, value.path, value.enabled),
        .search => |request| try remote.searchContent(job, &adapter, request.query, request.kind, request.offset),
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
        .remove => |path| try prepareRemoval(job, &adapter, path),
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
}
