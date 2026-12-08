//! Application service for pack inspection/decisions and shared creation.
//! tick owns creation workers; runtime scheduling honors ownership() until joined.
//! Services and fixture contexts outlive deinit, which cancels and joins workers.
const std = @import("std");
const config = @import("../core/config.zig");
const paths_mod = @import("../core/instances.zig");
const packs = @import("../core/pack_import.zig");
const backend = @import("../core/pack_install.zig");
const manifest = @import("../core/content_manifest.zig");
const content = @import("../core/content_install.zig");
const providers = @import("../core/content_providers.zig");
const creation = @import("instance_creation_controller.zig");
const instances = @import("instances_manager.zig");
const SingleWorker = @import("single_worker.zig").SingleWorker;
const tasks = @import("../core/tasks.zig");
const A = std.mem.Allocator;
const Io = std.Io;
const pack_loader_version = @import("../core/pack_loader_version.zig");

pub const Services = creation.Services;
pub const Source = backend.Source;
pub const OptionalChoice = backend.OptionalChoice;
pub const Options = struct {
    backend_options: backend.Options = .{},
};
pub const Phase = enum { idle, inspecting, ready, creating, complete, failed, canceled };
pub const Snapshot = struct {
    phase: Phase,
    busy: bool,
    failure: ?anyerror,
    pack_plan: ?manifest.PackPlan,
    manual_files: []const content.ManualFile,
    optional: []const OptionalChoice,
    creation: creation.Snapshot,
    blocker: ?anyerror,
};

const InspectionJob = struct {
    a: A,
    io: Io,
    arena: std.heap.ArenaAllocator,
    paths: *const paths_mod.Paths,
    source: Source,
    options: backend.Options,
    inspection: ?packs.Inspection = null,
    failure: ?anyerror = null,

    pub fn run(self: *InspectionJob, canceled: *const std.atomic.Value(bool)) void {
        self.inspection = backend.inspect(self.a, self.io, self.paths, self.source, self.options, canceled) catch |err| blk: {
            self.failure = err;
            break :blk null;
        };
        if (canceled.load(.acquire)) self.failure = error.Canceled;
    }

    pub fn deinit(self: *InspectionJob, _: A) void {
        if (self.inspection) |*inspection| {
            inspection.cleanup(self.io) catch {};
            inspection.deinit();
        }
        self.arena.deinit();
    }
};

const Core = struct {
    a: A,
    io: Io,
    paths: paths_mod.Paths,
    options_arena: std.heap.ArenaAllocator,
    options: Options,
    choices_arena: std.heap.ArenaAllocator,
    creation: *creation.Controller,
    // Core is heap-stable and is destroyed only after both workers join.
    telemetry: tasks.Task = .{ .id = 0, .title = "Pack files", .kind = .modpack_install },
    worker: SingleWorker(InspectionJob),
    inspection: ?packs.Inspection = null,
    request: ?backend.Request = null,
    manual: []const content.ManualFile = &.{},
    optional: []const OptionalChoice = &.{},
    phase: Phase = .idle,
    failure: ?anyerror = null,
    started: bool = false,

    fn clearInspection(self: *Core) void {
        if (self.inspection) |*inspection| {
            inspection.cleanup(self.io) catch {};
            inspection.deinit();
            self.inspection = null;
        }
    }
};

pub const Controller = struct {
    core: *Core,

    pub fn init(a: A, io: Io, paths: *const paths_mod.Paths, coordinator: *creation.Controller, options: Options) !Controller {
        const core = try a.create(Core);
        errdefer a.destroy(core);
        var owned_paths = try paths_mod.Paths.init(a, io, paths.root);
        errdefer owned_paths.deinit();
        var arena: std.heap.ArenaAllocator = .init(a);
        errdefer arena.deinit();
        const owned_options = try backend.clone(Options, arena.allocator(), options);
        core.* = .{
            .a = a,
            .io = io,
            .paths = owned_paths,
            .options_arena = arena,
            .options = owned_options,
            .choices_arena = .init(a),
            .creation = coordinator,
            .worker = SingleWorker(InspectionJob).init(a),
        };
        return .{ .core = core };
    }

    pub fn isCreating(self: *const Controller) bool {
        return self.core.started and self.core.phase == .creating;
    }

    pub fn isBusy(self: *const Controller) bool {
        const core = self.core;
        return core.phase == .inspecting or core.phase == .creating or core.worker.isBusy();
    }

    pub fn inspect(self: *Controller, source: Source) !void {
        const core = self.core;
        if (self.isBusy() or core.creation.ownership().instances_publication) return error.Busy;
        var arena: std.heap.ArenaAllocator = .init(core.a);
        errdefer arena.deinit();
        const owned_source = try backend.clone(Source, arena.allocator(), source);
        core.clearInspection();
        core.request = null;
        core.started = false;
        core.phase = .idle;
        core.telemetry.reportDetails(.{});
        var options = core.options.backend_options;
        options.telemetry = &core.telemetry;
        try core.worker.start(.{
            .a = core.a,
            .io = core.io,
            .arena = arena,
            .paths = &core.paths,
            .source = owned_source,
            .options = options,
        });
        _ = core.choices_arena.reset(.free_all);
        core.manual = &.{};
        core.optional = &.{};
        core.phase = .inspecting;
        core.failure = null;
    }

    pub fn inspectLocal(self: *Controller, absolute_path: []const u8) !void {
        try self.inspect(.{ .local = absolute_path });
    }

    pub fn inspectOnline(self: *Controller, version: providers.Version) !void {
        try self.inspect(.{ .online = version });
    }

    pub fn setDecisions(self: *Controller, manual: []const content.ManualFile, optional: []const OptionalChoice) !void {
        const core = self.core;
        if (self.isBusy() or core.creation.ownership().instances_publication) return error.Busy;
        const inspection = core.inspection orelse return error.MissingInspection;
        const pack = inspection.pack;
        for (optional, 0..) |choice, i| {
            for (optional[0..i]) |other| if (std.mem.eql(u8, choice.path, other.path)) return error.DuplicateDecision;
            var found = false;
            for (0..pack.sourceFileCount()) |index| {
                const file = pack.sourceFile(index);
                if (std.mem.eql(u8, choice.path, file.record.path)) {
                    if (file.required and !choice.include) return error.RequiredFileExcluded;
                    found = true;
                }
            }
            if (!found) return error.UnknownPackFile;
        }
        for (manual, 0..) |mapping, i| {
            if (!std.fs.path.isAbsolute(mapping.source_absolute_path)) return error.ManualPathNotAbsolute;
            for (manual[0..i]) |other| if (std.mem.eql(u8, mapping.path, other.path)) return error.DuplicateManualFile;
            var found = false;
            for (0..pack.sourceFileCount()) |index| {
                if (std.mem.eql(u8, mapping.path, pack.sourceFile(index).record.path)) found = true;
            }
            if (!found) return error.UnknownPackFile;
        }
        var next: std.heap.ArenaAllocator = .init(core.a);
        errdefer next.deinit();
        const owned_manual = try backend.clone([]const content.ManualFile, next.allocator(), manual);
        const owned_optional = try backend.clone([]const OptionalChoice, next.allocator(), optional);
        core.choices_arena.deinit();
        core.choices_arena = next;
        core.manual = owned_manual;
        core.optional = owned_optional;
        core.started = false;
        core.request = null;
        core.phase = .ready;
        core.failure = null;
    }

    fn blocker(self: *const Controller) ?anyerror {
        const core = self.core;
        const inspection = core.inspection orelse return error.MissingInspection;
        if (inspection.pack.unresolved.len != 0) return error.UnresolvedPackReferences;
        for (0..inspection.pack.sourceFileCount()) |index| {
            const file = inspection.pack.sourceFile(index);
            var selected = file.selected;
            for (core.optional) |choice| if (std.mem.eql(u8, choice.path, file.record.path)) {
                selected = choice.include;
            };
            if (!file.required and selected == null) return error.OptionalDecisionRequired;
            if (!file.required and selected == false) continue;
            if (file.download == .manual_required) {
                var found = false;
                for (core.manual) |mapping| if (std.mem.eql(u8, mapping.path, file.record.path)) {
                    found = true;
                };
                if (!found) return error.ManualFileRequired;
            }
        }
        return null;
    }

    /// Identity/loader/version/origin come exclusively from the inspected pack.
    /// The caller supplies new stable ID/name and runtime settings only.
    pub fn start(self: *Controller, instance: config.Instance, java_policy: creation.JavaPolicy, services: Services) !void {
        const core = self.core;
        if (self.isBusy()) return error.Busy;
        if (self.blocker()) |err| return err;
        const inspection = &core.inspection.?;
        var row = instance;
        row.minecraft_version = inspection.pack.minecraft_version;
        row.loader = inspection.pack.loader;
        const loader_version = try pack_loader_version.normalize(core.a, inspection.pack.loader, inspection.pack.minecraft_version, inspection.pack.loader_version);
        defer if (loader_version) |version| core.a.free(version);
        row.loader_version = loader_version;
        row.origin = .{ .kind = inspection.pack.identity.provider, .project_id = inspection.pack.identity.project_id, .version_id = inspection.pack.identity.version_id };
        const owned = try instances.cloneInstance(core.choices_arena.allocator(), row);
        core.request = .{ .paths = &core.paths, .inspection = inspection, .instance = owned, .manual_files = core.manual, .optional = core.optional, .options = core.options.backend_options };
        core.telemetry.reportDetails(.{});
        core.request.?.options.telemetry = &core.telemetry;
        try core.creation.startExtended(owned, java_policy, .{ .context = &core.request.?, .run = backend.precommit }, services);
        core.started = true;
        core.phase = .creating;
        core.failure = null;
    }

    pub fn tick(self: *Controller, services: Services) void {
        self.tickWithMutations(services, true);
    }

    pub fn tickWithMutations(self: *Controller, services: Services, allow_mutations: bool) void {
        const core = self.core;
        if (core.phase == .inspecting) {
            const was_canceled = core.worker.isCanceled();
            if (core.worker.poll()) |completed_job| {
                var completed = completed_job;
                defer completed.deinit(core.a);
                if (was_canceled) completed.failure = error.Canceled;
                core.failure = completed.failure;
                if (completed.failure) |err| {
                    core.phase = if (err == error.Canceled) .canceled else .failed;
                } else {
                    core.inspection = completed.inspection;
                    completed.inspection = null;
                    core.phase = .ready;
                }
            }
        }
        if (core.started) {
            core.creation.tickOrdinary(services, allow_mutations);
            const state = core.creation.snapshot();
            core.phase = switch (state.phase) {
                .complete => .complete,
                .failed => .failed,
                .canceled => .canceled,
                else => .creating,
            };
            if (state.failure) |err| core.failure = err;
            if (core.phase == .complete or core.phase == .failed or core.phase == .canceled) {
                core.clearInspection();
                core.request = null;
            }
        }
    }

    pub fn retryPublication(self: *Controller, services: Services) !void {
        const core = self.core;
        const state = core.creation.snapshot();
        if (!core.started or core.failure == null or state.phase != .awaiting_publication) return error.NoPendingPublication;
        core.creation.publishOrdinary(services, true) catch |err| {
            core.failure = err;
            return err;
        };
        core.failure = null;
    }

    pub fn cancel(self: *Controller, services: Services) void {
        self.core.worker.cancel();
        if (self.core.started) {
            self.core.creation.cancel(services);
        } else if (self.core.phase == .ready) {
            self.core.clearInspection();
            self.core.request = null;
            self.core.phase = .canceled;
        }
    }

    pub fn snapshot(self: *const Controller) Snapshot {
        const core = self.core;
        return .{
            .phase = core.phase,
            .busy = self.isBusy(),
            .failure = core.failure,
            .pack_plan = if (core.inspection) |inspection| inspection.pack else null,
            .manual_files = core.manual,
            .optional = core.optional,
            .creation = core.creation.snapshot(),
            .blocker = if (core.phase == .ready) self.blocker() else null,
        };
    }

    pub fn creationSnapshot(self: *const Controller) instances.Snapshot {
        return self.core.creation.creationSnapshot();
    }

    /// Inspection details survive job destruction; creation uses ordinary Java/game
    /// details until the pack precommit hook starts reporting its own stages.
    pub fn details(self: *const Controller) tasks.Details {
        const core = self.core;
        const pack = core.telemetry.details();
        if (!core.started) return pack;
        const phase = core.creation.snapshot().phase;
        if (pack.stage == .queued or core.phase == .complete or phase == .awaiting_publication)
            return core.creation.creationSnapshot().details;
        return pack;
    }

    pub fn ownership(self: *const Controller) @import("creation_runtime.zig").Ownership {
        var result = self.core.creation.ownership();
        result.pinned = self.core.phase == .creating or result.instances_publication or result.java_discovery or result.java_download;
        return result;
    }

    pub fn presentsCreation(self: *const Controller, manager: *const instances.Manager) bool {
        return self.core.started and self.core.creation.presentsCreation(manager);
    }

    pub fn deinit(self: *Controller, services: Services) void {
        const core = self.core;
        if (core.started) core.creation.cancel(services);
        core.worker.deinit();
        core.clearInspection();
        core.choices_arena.deinit();
        core.options_arena.deinit();
        core.paths.deinit();
        core.a.destroy(core);
        self.* = undefined;
    }
};
