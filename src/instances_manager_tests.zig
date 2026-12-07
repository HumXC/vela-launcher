const std = @import("std");
const module = @import("application/instances_manager.zig");
test {
    _ = @import("application/metadata_http_cache.zig");
}
const config = @import("core/config.zig");
const instances = @import("core/instances.zig");
const tasks = @import("core/tasks.zig");
const loader_install = @import("core/loaders/install.zig");
const loaders = @import("core/loaders/root.zig");
const metadata = @import("core/minecraft/metadata/root.zig");
const metadata_loader = @import("core/minecraft/metadata_loader.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const Instance = config.Instance;
const example: Instance = .{ .id = "instance-owned", .name = "Owned", .minecraft_version = "1.20.1" };

const Environment = struct {
    tmp: std.testing.TmpDir,
    root: [:0]const u8,
    paths: instances.Paths,
    store: config.Store,
    store_open: bool = true,
    fn init() !Environment {
        return initWithStoreIo(io);
    }
    fn initWithStoreIo(store_io: std.Io) !Environment {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", a);
        errdefer a.free(root);
        var paths = try instances.Paths.init(a, io, root);
        errdefer paths.deinit();
        return .{ .tmp = tmp, .root = root, .paths = paths, .store = try config.Store.init(a, store_io, root) };
    }
    fn reloadStore(self: *Environment) !void {
        self.store.deinit();
        self.store_open = false;
        self.store = try config.Store.init(a, io, self.root);
        self.store_open = true;
    }
    fn deinit(self: *Environment) void {
        if (self.store_open) self.store.deinit();
        self.paths.deinit();
        a.free(self.root);
        self.tmp.cleanup();
    }
};
const Fixture = struct {
    held: std.atomic.Value(bool) = .init(false),
    entered: std.atomic.Value(bool) = .init(false),
    blocked: std.atomic.Value(bool) = .init(false),
    releases: usize = 0,
    failure: ?anyerror = null,
    telemetry: bool = false,
    recheck_failure: ?anyerror = null,
    rechecks: usize = 0,
    observed_java: [64]u8 = @splat(0),
    observed_prepared: ?*const loader_install.PreparedMetadata = null,
    observed_vanilla_prepared: ?*const metadata_loader.PreparedVanilla = null,
    observed_generation: u64 = 0,
    observed_precommit: ?loader_install.Precommit = null,
    fn acquire(raw: ?*anyopaque, _: []const u8) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw.?));
        if (self.held.swap(true, .acq_rel)) return error.InstanceBusy;
    }
    fn recheck(raw: ?*anyopaque, _: []const u8) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw.?));
        self.rechecks += 1;
        if (self.recheck_failure) |err| return err;
        if (!self.held.load(.acquire)) return error.LeaseLost;
    }
    fn release(raw: ?*anyopaque, _: []const u8) void {
        const self: *Fixture = @ptrCast(@alignCast(raw.?));
        std.debug.assert(self.held.swap(false, .acq_rel));
        self.releases += 1;
    }
    fn lease(self: *Fixture) @import("core/content_install.zig").Lease {
        return .{ .context = self, .acquire = acquire, .recheck = recheck, .release = release };
    }
    fn run(raw: ?*anyopaque, alloc: std.mem.Allocator, worker_io: std.Io, request: module.CreateRequest, control: module.Control) !module.Installed {
        const self: *Fixture = @ptrCast(@alignCast(raw.?));
        self.observed_precommit = request.precommit;
        switch (request.metadata) {
            .unprepared => {},
            .loader => |prepared| {
                self.observed_prepared = prepared.owner;
                self.observed_generation = prepared.generation;
            },
            .vanilla => |prepared| {
                self.observed_vanilla_prepared = prepared.owner;
                self.observed_generation = prepared.generation;
            },
        }
        if (self.telemetry) if (control.task) |task| {
            var details: tasks.Details = .{ .stage = .downloading, .completed = 0, .total = 2, .received = 64, .total_bytes = 128, .bytes_per_second = 512 };
            var path = [_]u8{ '/', 't', '/', 'l', 'i', 'b', '.', 'j', 'a', 'r' };
            details.addFile(tasks.File.init(&path, 64, 128, 512, .downloading, null));
            @memset(&path, 'z');
            task.reportDetails(details);
        };
        self.entered.store(true, .release);
        while (self.blocked.load(.acquire)) {
            try control.check();
            try worker_io.sleep(.fromMilliseconds(1), .awake);
        }
        try control.check();
        try request.lease.recheck(request.lease.context, request.instance.id);
        if (self.failure) |err| {
            if (self.telemetry) if (control.task) |task| {
                var details = task.details();
                details.files[0].state = .failed;
                details.files[0].failure = err;
                details.stop();
                task.reportDetails(details);
            };
            return err;
        }
        if (request.installer_java) |java| @memcpy(self.observed_java[0..@min(java.len, self.observed_java.len)], java[0..@min(java.len, self.observed_java.len)]);
        control.report(.verifying, 1, 1);
        return module.Installed.init(alloc, request.instance);
    }
    fn catalogue(_: ?*anyopaque, alloc: std.mem.Allocator, _: std.Io, base: []const u8, kind: config.Loader, control: module.Control) !module.LoaderCatalogue {
        try control.check();
        var arena: std.heap.ArenaAllocator = .init(alloc);
        errdefer arena.deinit();
        const g = arena.allocator();
        const entries = try g.alloc(module.LoaderEntry, 1);
        entries[0] = .{ .id = try g.dupe(u8, "0.15.11"), .stable = true };
        const owned_base = try g.dupe(u8, base);
        return .{ .arena = arena, .base = owned_base, .kind = kind, .entries = entries };
    }
    fn installer(self: *Fixture) module.Installer {
        return .{ .context = self, .run = run };
    }
};
fn waitEntered(fixture: *Fixture) !void {
    const start = std.Io.Clock.awake.now(io).nanoseconds;
    while (!fixture.entered.load(.acquire)) {
        if (std.Io.Clock.awake.now(io).nanoseconds - start > 3 * std.time.ns_per_s) return error.FixtureTimeout;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
}
fn settle(manager: *module.Manager) !void {
    const start = std.Io.Clock.awake.now(io).nanoseconds;
    while (manager.snapshot().phase == .working) {
        manager.tick();
        if (std.Io.Clock.awake.now(io).nanoseconds - start > 3 * std.time.ns_per_s) return error.FixtureTimeout;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
}

// Only Store uses this wrapper; workers keep the real test Io and userdata.
const PublicationFaultIo = struct {
    threadlocal var active: ?*PublicationFaultIo = null;
    real: std.Io = std.testing.io,
    vtable: std.Io.VTable = undefined,
    syncs: usize = 0,
    renames: usize = 0,
    writes: usize = 0,
    fail_sync: ?usize = null,
    gate_checks: usize = 0,
    gate_unavailable: usize = 0,
    require_namespace: bool = false,
    namespace_checks: usize = 0,
    namespace_unavailable: usize = 0,
    stats: usize = 0,
    opens: usize = 0,

    const Counts = struct { syncs: usize, renames: usize, writes: usize };

    fn start(self: *PublicationFaultIo) std.Io {
        std.debug.assert(active == null);
        active = self;
        self.vtable = self.real.vtable.*;
        self.vtable.fileSync = sync;
        self.vtable.dirRename = rename;
        self.vtable.operate = operate;
        self.vtable.fileStat = stat;
        self.vtable.dirOpenFile = open;
        return .{ .userdata = self.real.userdata, .vtable = &self.vtable };
    }
    fn stop(self: *PublicationFaultIo) void {
        std.debug.assert(active == self);
        active = null;
    }
    fn reset(self: *PublicationFaultIo) void {
        self.syncs = 0;
        self.renames = 0;
        self.writes = 0;
        self.fail_sync = null;
        self.gate_checks = 0;
        self.gate_unavailable = 0;
        self.namespace_checks = 0;
        self.namespace_unavailable = 0;
        self.stats = 0;
        self.opens = 0;
    }
    fn counts(self: *const PublicationFaultIo) Counts {
        return .{ .syncs = self.syncs, .renames = self.renames, .writes = self.writes };
    }
    fn probe(self: *PublicationFaultIo) void {
        const gate = &@import("core/worlds.zig").transaction_gate;
        self.gate_checks += 1;
        if (gate.tryLock()) gate.unlock(self.real) else self.gate_unavailable += 1;
        if (self.require_namespace) {
            self.namespace_checks += 1;
            if (@import("core/instance_namespace.zig").acquire(self.real)) |token| {
                token.release();
                self.namespace_unavailable += 1;
            } else |err| {
                if (err != error.InstanceNamespaceBusy) self.namespace_unavailable += 1;
            }
        }
    }
    fn stat(ctx: ?*anyopaque, file: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
        const self = active.?;
        self.probe();
        self.stats += 1;
        return self.real.vtable.fileStat(ctx, file);
    }
    fn open(ctx: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
        const self = active.?;
        self.probe();
        self.opens += 1;
        return self.real.vtable.dirOpenFile(ctx, dir, path, options);
    }
    fn expectPublicationProtected(self: *const PublicationFaultIo) !void {
        try std.testing.expect(self.gate_checks > 0 and self.namespace_checks > 0);
        try std.testing.expectEqual(@as(usize, 0), self.gate_unavailable);
        try std.testing.expectEqual(@as(usize, 0), self.namespace_unavailable);
    }
    fn sync(ctx: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
        const self = active.?;
        self.probe();
        self.syncs += 1;
        if (self.fail_sync == self.syncs) return error.InputOutput;
        return self.real.vtable.fileSync(ctx, file);
    }
    fn rename(ctx: ?*anyopaque, old_dir: std.Io.Dir, old_path: []const u8, new_dir: std.Io.Dir, new_path: []const u8) std.Io.Dir.RenameError!void {
        const self = active.?;
        self.probe();
        self.renames += 1;
        return self.real.vtable.dirRename(ctx, old_dir, old_path, new_dir, new_path);
    }
    fn operate(ctx: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        const self = active.?;
        switch (operation) {
            .file_write_streaming => {
                self.probe();
                self.writes += 1;
            },
            else => {},
        }
        return self.real.vtable.operate(ctx, operation);
    }
};

fn requireSyncFaults() !void {
    const os = @import("builtin").os.tag;
    if (os == .windows or os == .wasi) return error.SkipZigTest;
}

fn expectRetained(manager: *module.Manager, fixture: *Fixture, registry: *tasks.Registry) !void {
    const job = manager.pending orelse return error.ExpectedPendingPublication;
    try std.testing.expect(manager.active == null and job.future == null and job.done.load(.acquire));
    try std.testing.expect(job.leased and job.task != null and registry.hasActive());
    try std.testing.expect(fixture.held.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), fixture.releases);
    try std.testing.expectError(error.InstanceNamespaceBusy, @import("core/instance_namespace.zig").acquire(io));
}

test "instance manager owns queued strings and publishes only after completed join" {
    var env = try Environment.init();
    defer env.deinit();
    var registry = tasks.Registry.init(a);
    defer registry.deinit();
    var fixture: Fixture = .{};
    fixture.blocked.store(true, .release);
    var manager = try module.Manager.init(a, io, &env.paths, &registry, .{}, fixture.lease());
    defer manager.deinit();
    manager.setInstaller(fixture.installer());
    var name = "Owned".*;
    var java = "/owned/java".*;
    var project = "project".*;
    var instance = example;
    instance.name = &name;
    instance.java_path = &java;
    instance.origin = .{ .kind = .modrinth, .project_id = &project, .version_id = "release" };
    try manager.startCreate(instance);
    try waitEntered(&fixture);
    @memset(&name, 'x');
    @memset(&java, 'x');
    @memset(&project, 'x');
    try std.testing.expectError(error.Busy, manager.startCreate(example));
    manager.tick();
    try std.testing.expectEqual(module.Phase.working, manager.snapshot().phase);
    try std.testing.expectEqual(@as(usize, 0), env.store.snapshot().instances.len);
    fixture.blocked.store(false, .release);
    try settle(&manager);
    try std.testing.expectEqual(module.Phase.awaiting_publication, manager.snapshot().phase);
    try std.testing.expect(fixture.held.load(.acquire));
    try std.testing.expectEqual(tasks.Stage.finalizing, registry.tasks()[0].progress().stage);
    try manager.publish(&env.store);
    try std.testing.expect(!fixture.held.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), fixture.releases);
    try std.testing.expectEqual(tasks.State.succeeded, registry.tasks()[0].state);
    const saved = env.store.snapshot().instances[0];
    try std.testing.expectEqualStrings("Owned", saved.name);
    try std.testing.expectEqualStrings("/owned/java", saved.java_path.?);
    try std.testing.expectEqualStrings("project", saved.origin.?.project_id);
    try std.testing.expectEqualStrings(example.id, env.store.snapshot().selected_instance.?);
    try std.testing.expectEqualStrings("/owned/java", std.mem.sliceTo(&fixture.observed_java, 0));
    manager.setLoaderCatalogue(.{ .fetch = Fixture.catalogue });
    try manager.loadLoaders("1.20.1", .fabric);
    try settle(&manager);
    try std.testing.expectEqual(module.Operation.loading_loaders, manager.snapshot().operation);
    try std.testing.expect(manager.snapshot().instance == null);
    try std.testing.expectEqualStrings("0.15.11", manager.loaderSnapshot().entries[0].id);
}

test "instance manager cancel does not join worker and shutdown drains active task" {
    var env = try Environment.init();
    defer env.deinit();
    var registry = tasks.Registry.init(a);
    defer registry.deinit();
    var fixture: Fixture = .{};
    fixture.blocked.store(true, .release);
    var manager = try module.Manager.init(a, io, &env.paths, &registry, .{}, fixture.lease());
    manager.setInstaller(fixture.installer());
    try manager.startCreate(example);
    try waitEntered(&fixture);
    const active = manager.active;
    manager.cancel();
    try std.testing.expect(manager.active == active);
    try settle(&manager);
    try std.testing.expectEqual(module.Phase.canceled, manager.snapshot().phase);
    try std.testing.expectEqual(tasks.State.canceled, registry.tasks()[0].state);
    try std.testing.expect(!fixture.held.load(.acquire));
    manager.deinit();
    fixture.entered.store(false, .release);
    manager = try module.Manager.init(a, io, &env.paths, &registry, .{}, fixture.lease());
    manager.setInstaller(fixture.installer());
    try manager.startCreate(example);
    try waitEntered(&fixture);
    manager.deinit();
    try std.testing.expect(!registry.hasActive());
    try std.testing.expect(!fixture.held.load(.acquire));
}

test "instance manager pins recovery required and never publishes uncertain filesystem result" {
    var env = try Environment.init();
    defer env.deinit();
    var registry = tasks.Registry.init(a);
    defer registry.deinit();
    var fixture: Fixture = .{ .failure = error.RecoveryRequired };
    var manager = try module.Manager.init(a, io, &env.paths, &registry, .{}, fixture.lease());
    manager.setInstaller(fixture.installer());
    try manager.startCreate(example);
    try settle(&manager);
    try std.testing.expectEqual(module.Phase.failed, manager.snapshot().phase);
    try std.testing.expect(manager.isBusy());
    try std.testing.expect(fixture.held.load(.acquire));
    try std.testing.expectError(error.RecoveryRequired, manager.publish(&env.store));
    try std.testing.expectEqual(@as(usize, 0), env.store.snapshot().instances.len);
    manager.deinit();
    try std.testing.expectEqual(@as(usize, 1), fixture.releases);
}

fn editableFixture(dir: std.Io.Dir) !void {
    try dir.createDirPath(io, ".minecraft/versions/1.21");
    try dir.createDirPath(io, ".minecraft/versions/Play/saves/World");
    try dir.createDirPath(io, ".minecraft/versions/Play/config");
    try dir.writeFile(io, .{ .sub_path = ".minecraft/versions/1.21/1.21.json", .data = "{\"id\":\"1.21\",\"mainClass\":\"net.minecraft.client.main.Main\",\"downloads\":{\"client\":{\"url\":\"https://example.invalid/client\",\"size\":4}},\"arguments\":{\"game\":[],\"jvm\":[]}}" });
    try dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Play/Play.json", .data = "{\"id\":\"Play\",\"inheritsFrom\":\"1.21\"}" });
    try dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Play/saves/World/level.dat", .data = "world" });
    try dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Play/config/options.txt", .data = "options" });
}

// Transaction recovery is deliberately sealed; restore only test directories for cleanup.
fn writableFixture(dir: std.Io.Dir) void {
    dir.setPermissions(io, .fromMode(0o700)) catch return;
    var iterator = dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        if (stat.kind != .directory) continue;
        const child = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
        defer child.close(io);
        writableFixture(child);
    }
}

const editable: config.Instance = .{ .id = "stable-editable", .name = "Play", .minecraft_version = "1.21", .java_path = "/old/java", .max_memory_mb = 2048, .origin = .{ .kind = .modrinth, .project_id = "project", .version_id = "release" } };

test "shutdown publishes a joined rename and terminates failed publication without replay" {
    try requireSyncFaults();
    const cases = enum { success, failure_on_shutdown, failure_before_shutdown };
    for ([_]cases{ .success, .failure_on_shutdown, .failure_before_shutdown }) |scenario| {
        var env = try Environment.init();
        defer env.deinit();
        defer writableFixture(env.tmp.dir);
        try editableFixture(env.tmp.dir);
        try env.store.update(.{ .instances = &.{editable} });
        var registry = tasks.Registry.init(a);
        defer registry.deinit();
        var fixture: Fixture = .{};
        var manager = try module.Manager.init(a, io, &env.paths, &registry, .{}, fixture.lease());
        defer manager.deinit();
        var updated = editable;
        updated.name = "New Play";
        updated.max_memory_mb = 8192;
        try manager.startRenameWithOptions(editable, updated);
        try settle(&manager);
        try std.testing.expect(manager.isBusy());
        var fault: PublicationFaultIo = .{ .require_namespace = true };
        env.store.io = fault.start();
        defer fault.stop();
        if (scenario != .success) fault.fail_sync = 1;
        if (scenario == .failure_before_shutdown) {
            manager.publishIfReady(&env.store);
            try std.testing.expectEqual(error.InputOutput, manager.snapshot().failure.?);
            // Reconciliation would permit another write. Shutdown must retain the failure.
            try env.store.reconcile();
        }
        const before_shutdown = fault.counts();
        manager.finishShutdown(&env.store);
        try std.testing.expect(!manager.isBusy() and !registry.hasActive());
        const writes = fault.writes;
        manager.finishShutdown(&env.store);
        try std.testing.expectEqual(writes, fault.writes);
        if (scenario != .success) {
            if (scenario == .failure_before_shutdown) try std.testing.expectEqualDeep(before_shutdown, fault.counts());
            try std.testing.expect(manager.pending != null);
            try std.testing.expectEqual(error.InputOutput, manager.snapshot().failure.?);
            try std.testing.expect(fixture.held.load(.acquire));
            try std.testing.expect(module.sameInstance(editable, env.store.snapshot().instances[0]));
        } else {
            try std.testing.expect(manager.pending == null);
            try std.testing.expect(module.sameInstance(updated, env.store.snapshot().instances[0]));
            try std.testing.expectEqual(@as(usize, 1), fixture.releases);
        }
    }
}

test "headless instance ticks publish a joined rename once and wait for explicit retry after failure" {
    try requireSyncFaults();
    for ([_]bool{ false, true }) |fail_first| {
        var env = try Environment.init();
        defer env.deinit();
        defer writableFixture(env.tmp.dir);
        try editableFixture(env.tmp.dir);
        try env.store.update(.{ .instances = &.{editable}, .selected_instance = editable.id, .servers = &.{.{ .id = "bound", .name = "Bound server", .address = "localhost", .instance_id = editable.id }}, .selected_server = "bound" });
        var registry = tasks.Registry.init(std.testing.allocator);
        defer registry.deinit();
        var fixture: Fixture = .{};
        var manager = try module.Manager.init(a, io, &env.paths, &registry, .{}, fixture.lease());
        defer manager.deinit();
        var updated = editable;
        updated.name = "New Play";
        updated.java_path = "/new/java";
        updated.min_memory_mb = 2048;
        updated.max_memory_mb = 8192;
        updated.debug_launch = true;
        try manager.startRenameWithOptions(editable, updated);
        try settle(&manager);
        try std.testing.expectEqual(module.Phase.awaiting_publication, manager.snapshot().phase);
        const job = manager.pending orelse return error.ExpectedPendingPublication;
        try std.testing.expect(job.future == null and job.done.load(.acquire));
        try std.testing.expect(module.sameInstance(editable, job.request));
        try std.testing.expect(module.sameInstance(updated, job.result.?.instance));
        try std.testing.expect(module.sameInstance(editable, env.store.snapshot().instances[0]));
        try std.testing.expectError(error.FileNotFound, env.tmp.dir.access(io, ".minecraft/versions/Play", .{}));
        try env.tmp.dir.access(io, ".minecraft/versions/New Play/New Play.json", .{});
        const world = try env.tmp.dir.readFileAlloc(io, ".minecraft/versions/New Play/saves/World/level.dat", std.testing.allocator, .limited(1024));
        defer std.testing.allocator.free(world);
        try std.testing.expectEqualStrings("world", world);
        var fault: PublicationFaultIo = .{ .require_namespace = true };
        env.store.io = fault.start();
        defer fault.stop();
        const owners: @import("application/creation_runtime.zig").Ownership = .{};
        if (fail_first) fault.fail_sync = 1;
        try std.testing.expect(owners.tickInstances(&manager, &env.store, true));
        if (fail_first) {
            try std.testing.expectEqual(error.InputOutput, manager.snapshot().failure.?);
            try std.testing.expect(module.sameInstance(editable, env.store.snapshot().instances[0]));
            try expectRetained(&manager, &fixture, &registry);
            try fault.expectPublicationProtected();
            fault.reset();
            try env.store.reconcile();
            try std.testing.expect(module.sameInstance(editable, env.store.snapshot().instances[0]));
            fault.reset();
            for (0..4) |_| _ = owners.tickInstances(&manager, &env.store, true);
            try std.testing.expectEqual(@as(usize, 0), fault.writes);
            try std.testing.expect(manager.pending == job);
            try manager.publish(&env.store);
        }
        const finished = fault.counts();
        for (0..4) |_| _ = owners.tickInstances(&manager, &env.store, true);
        try std.testing.expectEqualDeep(finished, fault.counts());
        try std.testing.expectEqual(module.Phase.complete, manager.snapshot().phase);
        try std.testing.expect(manager.pending == null and !registry.hasActive());
        try std.testing.expect(module.sameInstance(updated, env.store.snapshot().instances[0]));
        try std.testing.expectEqualStrings(editable.id, env.store.snapshot().selected_instance.?);
        try std.testing.expectEqualStrings(editable.id, env.store.snapshot().servers[0].instance_id.?);
        try std.testing.expectEqualStrings("bound", env.store.snapshot().selected_server.?);
        try std.testing.expectEqualStrings("project", env.store.snapshot().instances[0].origin.?.project_id);
        try std.testing.expectEqual(@as(usize, 1), fault.renames);
        try std.testing.expectEqual(@as(usize, 1), fixture.releases);
        try fault.expectPublicationProtected();
    }
}

test "checked options save rejects stale launch fields before acquiring lease or publishing" {
    var env = try Environment.init();
    defer env.deinit();
    try env.store.update(.{ .instances = &.{editable} });
    var fixture: Fixture = .{};
    var registry = tasks.Registry.init(a);
    defer registry.deinit();
    var manager = try module.Manager.init(a, io, &env.paths, &registry, .{}, fixture.lease());
    defer manager.deinit();
    var stale = editable;
    stale.debug_launch = true;
    var updated = editable;
    updated.java_path = "/new/java";
    try std.testing.expectError(error.InstanceConfigurationChanged, manager.saveOptionsChecked(&env.store, stale, updated));
    try std.testing.expect(!fixture.held.load(.acquire) and fixture.releases == 0);
    try std.testing.expect(module.sameInstance(editable, env.store.snapshot().instances[0]));
    try manager.saveOptionsChecked(&env.store, editable, updated);
    try std.testing.expect(module.sameInstance(updated, env.store.snapshot().instances[0]));
    try std.testing.expectEqual(@as(usize, 1), fixture.releases);
}

test "rename publication rejects an external options edit against the original whole config fingerprint" {
    var env = try Environment.init();
    defer env.deinit();
    defer writableFixture(env.tmp.dir);
    try editableFixture(env.tmp.dir);
    try env.store.update(.{ .instances = &.{editable} });
    var fixture: Fixture = .{};
    var registry = tasks.Registry.init(a);
    defer registry.deinit();
    var manager = try module.Manager.init(a, io, &env.paths, &registry, .{}, fixture.lease());
    defer manager.deinit();
    var updated = editable;
    updated.name = "New Play";
    updated.max_memory_mb = 8192;
    try manager.startRenameWithOptions(editable, updated);
    try settle(&manager);
    @constCast(env.store.state.value.instances)[0].min_memory_mb = 512;
    try std.testing.expectError(error.InstanceConfigurationChanged, manager.publish(&env.store));
    try std.testing.expect(manager.pending != null and fixture.releases == 0);
    try std.testing.expectEqualStrings("Play", env.store.snapshot().instances[0].name);
    try std.testing.expectEqual(@as(?u32, 512), env.store.snapshot().instances[0].min_memory_mb);
    try std.testing.expectEqual(editable.max_memory_mb, env.store.snapshot().instances[0].max_memory_mb);
    try std.testing.expectEqual(editable.debug_launch, env.store.snapshot().instances[0].debug_launch);
    try std.testing.expectError(error.InstanceNamespaceBusy, @import("core/instance_namespace.zig").acquire(io));
}

test "minimum heap admission rejects invalid endpoints and reversed explicit pairs without work" {
    var env = try Environment.init();
    defer env.deinit();
    var registry = tasks.Registry.init(a);
    defer registry.deinit();
    var fixture: Fixture = .{};
    var manager = try module.Manager.init(a, io, &env.paths, &registry, .{}, fixture.lease());
    defer manager.deinit();
    manager.setInstaller(fixture.installer());
    var invalid = example;
    for ([_]u32{ 0, 255, 1024 * 1024 + 1 }) |minimum| {
        invalid.min_memory_mb = minimum;
        try std.testing.expectError(error.InvalidMemory, manager.startCreate(invalid));
    }
    invalid.min_memory_mb = 4096;
    invalid.max_memory_mb = 2048;
    try std.testing.expectError(error.InvalidMemory, manager.startCreate(invalid));
    try std.testing.expectEqual(module.Phase.idle, manager.snapshot().phase);
    try std.testing.expect(manager.pending == null);
    try std.testing.expect(!fixture.held.load(.acquire));
    try std.testing.expect(!fixture.entered.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), fixture.releases);
    try std.testing.expectEqual(@as(usize, 0), registry.tasks().len);
    try std.testing.expectEqual(@as(usize, 0), env.store.snapshot().instances.len);
    var valid = example;
    valid.min_memory_mb = 256;
    valid.max_memory_mb = 256;
    try manager.startCreate(valid);
    try settle(&manager);
    try manager.publish(&env.store);
    try std.testing.expectEqual(@as(?u32, 256), env.store.snapshot().instances[0].min_memory_mb);
    try std.testing.expectEqual(@as(?u32, 256), env.store.snapshot().instances[0].max_memory_mb);
}

test "checked options save rejects minimum-only stale baseline and can clear minimum" {
    var env = try Environment.init();
    defer env.deinit();
    try env.store.update(.{ .instances = &.{example}, .selected_instance = example.id });
    var registry = tasks.Registry.init(a);
    defer registry.deinit();
    var fixture: Fixture = .{};
    var manager = try module.Manager.init(a, io, &env.paths, &registry, .{}, fixture.lease());
    defer manager.deinit();
    var stale = example;
    stale.min_memory_mb = 512;
    var updated = example;
    updated.min_memory_mb = 1024;
    try std.testing.expectError(error.InstanceConfigurationChanged, manager.saveOptionsChecked(&env.store, stale, updated));
    try std.testing.expect(!fixture.held.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), fixture.releases);
    try std.testing.expectEqual(@as(?u32, null), env.store.snapshot().instances[0].min_memory_mb);
    try manager.saveOptionsChecked(&env.store, example, updated);
    try std.testing.expectEqual(@as(?u32, 1024), env.store.snapshot().instances[0].min_memory_mb);
    stale = updated;
    updated.min_memory_mb = null;
    try manager.saveOptionsChecked(&env.store, stale, updated);
    try std.testing.expectEqual(@as(?u32, null), env.store.snapshot().instances[0].min_memory_mb);
    try env.reloadStore();
    try std.testing.expectEqual(@as(?u32, null), env.store.snapshot().instances[0].min_memory_mb);
}

test "instance manager options preserve identity and default Java is cloned into worker" {
    var env = try Environment.init();
    defer env.deinit();
    var registry = tasks.Registry.init(a);
    defer registry.deinit();
    var fixture: Fixture = .{};
    var manager = try module.Manager.init(a, io, &env.paths, &registry, .{}, fixture.lease());
    defer manager.deinit();
    manager.setInstaller(fixture.installer());
    var java = "/default/java".*;
    try manager.setDefaultJava(&java);
    @memset(&java, 'x');
    try manager.startCreate(example);
    try settle(&manager);
    try manager.publish(&env.store);
    try std.testing.expectEqualStrings("/default/java", std.mem.sliceTo(&fixture.observed_java, 0));
    const original = env.store.snapshot().instances[0];
    var updated = original;
    updated.java_path = "/override/java";
    updated.min_memory_mb = 1024;
    updated.max_memory_mb = 4096;
    updated.debug_launch = true;
    try manager.saveOptionsChecked(&env.store, original, updated);
    try std.testing.expectEqual(@as(?u32, 1024), env.store.snapshot().instances[0].min_memory_mb);
    try std.testing.expectEqual(@as(?u32, 4096), env.store.snapshot().instances[0].max_memory_mb);
    // saveOptionsChecked replaces the snapshot arena; refresh borrowed identity strings.
    const refreshed = env.store.snapshot().instances[0];
    updated = refreshed;
    updated.name = "Different";
    try std.testing.expectError(error.OptionsCannotChangeIdentity, manager.saveOptionsChecked(&env.store, refreshed, updated));
    try manager.select(&env.store, example.id);
    try std.testing.expectError(error.InstanceNotFound, manager.select(&env.store, "absent"));
}

