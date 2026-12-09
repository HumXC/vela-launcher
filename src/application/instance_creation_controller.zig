//! Prepared metadata, Java proof and publication ownership for ordinary instance creation.
//! App suppresses manual Java dispatch and generic publication while owned.
//! Services, Runner contexts and rule matcher context outlive cancel + JOIN.
const std = @import("std");
const builtin = @import("builtin");
const config = @import("../core/config.zig");
const paths_mod = @import("../core/instances.zig");
const CancelToken = std.atomic.Value(bool);
const metadata = @import("../core/minecraft/metadata/root.zig");
const vanilla = @import("../core/minecraft/metadata_loader.zig");
const preparation = @import("instance_preparation.zig");
const loader = @import("../core/loaders/install.zig");
const loaders = @import("../core/loaders/root.zig");
const http = @import("../core/http_transport.zig");
const tasks = @import("../core/tasks.zig");
const task_persistence = @import("../core/task_persistence.zig");
const java_manager = @import("java_manager.zig");
const downloads = @import("java_download_controller.zig");
const java_backend = @import("../core/java_download.zig");
const instances_manager = @import("instances_manager.zig");
const A = std.mem.Allocator;
const Io = std.Io;

pub const JavaPolicy = union(enum) {
    auto,
    download: u8,
    skip,
};
pub const Request = struct {
    /// Non-null only for staged extensions; context outlives cancellation + JOIN.
    precommit: ?loader.Precommit = null,
    preparation_generation: u64,
    instance: config.Instance,
    environment: metadata.rules.Environment,
    java_policy: JavaPolicy = .auto,
};
pub const Services = struct {
    store: *config.Store,
    java: *java_manager.Manager,
    java_download: *downloads.Controller,
    instances: *instances_manager.Manager,
};
pub const JavaRole = enum { runtime, installer };
pub const Phase = enum {
    idle,
    preparing,
    discovering_java,
    probing_java,
    downloading_java,
    creating,
    awaiting_publication,
    cleaning,
    complete,
    failed,
    canceled,
};
pub const Snapshot = struct {
    phase: Phase,
    failure: ?anyerror,
    preparation_generation: u64,
    serial: u64,
    role: ?JavaRole,
    runtime_major: ?u32,
    installer_major: ?u32,
    instance: ?config.Instance,
};
pub const Runner = struct {
    context: ?*anyopaque = null,
    // A fixture may return approved catalogue metadata without native HTTP.
    manifest: ?*const fn (?*anyopaque, A, Io, ?*const CancelToken) anyerror!metadata.Owned(metadata.manifest.Manifest) = null,
    fetcher: vanilla.Fetcher = .{},
    transport: ?loaders.Transport = null,
    probe: *const fn (?*anyopaque, A, Io, []const u8, ?*const CancelToken) anyerror!java_manager.Runtime = probeJava,
};
pub const Options = struct {
    task_registry: ?*tasks.Registry = null,
    task_store: ?*task_persistence.Store = null,
    runner: Runner = .{},
    http_options: http.Options = .{},
    /// One absolute budget for metadata preparation.
    metadata_timeout_ms: u64 = 300_000,
    java_vendor: java_backend.Vendor = .azul,
    fixture_spawn_failure: ?anyerror = null,
};

fn probeJava(_: ?*anyopaque, a: A, io: Io, path: []const u8, cancel: ?*const CancelToken) !java_manager.Runtime {
    return java_manager.probe(a, io, path, cancel);
}

const clone = @import("../core/pack_install.zig").clone;
fn textEqual(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn optionalEqual(a: ?[]const u8, b: ?[]const u8) bool {
    return if (a) |v| if (b) |w| textEqual(v, w) else false else b == null;
}
fn sameRow(a: config.Instance, b: config.Instance) bool {
    return textEqual(a.id, b.id) and textEqual(a.name, b.name) and textEqual(a.minecraft_version, b.minecraft_version) and
        a.loader == b.loader and optionalEqual(a.loader_version, b.loader_version) and optionalEqual(a.java_path, b.java_path) and
        a.min_memory_mb == b.min_memory_mb and a.max_memory_mb == b.max_memory_mb and a.debug_launch == b.debug_launch and a.disable_forge_early_window == b.disable_forge_early_window and
        (if (a.origin) |v| if (b.origin) |w| v.kind == w.kind and textEqual(v.project_id, w.project_id) and textEqual(v.version_id, w.version_id) else false else b.origin == null);
}
fn checkEnvironment(env: metadata.rules.Environment) !void {
    const actual = try preparation.environment();
    if (!textEqual(env.os_name, actual.os_name) or !textEqual(env.arch, actual.arch) or env.os_version.len != 0 or env.features.len != 0 or env.version_matcher != null) return error.PreparedMetadataMismatch;
}
fn matchingRow(store: *const config.Store, expected: config.Instance) !config.Instance {
    var found: ?config.Instance = null;
    for (store.snapshot().instances) |row| if (textEqual(row.id, expected.id)) {
        if (found != null or !sameRow(row, expected)) return error.InstanceConfigurationChanged;
        found = row;
    };
    return found orelse error.InstanceConfigurationChanged;
}
fn checkNew(store: *const config.Store, row: config.Instance) !void {
    for (store.snapshot().instances) |existing| {
        if (std.ascii.eqlIgnoreCase(existing.id, row.id)) return error.DuplicateId;
        if (std.ascii.eqlIgnoreCase(existing.name, row.name)) return error.DuplicateName;
    }
}
fn major(value: u64) !u32 {
    if (value == 0 or value > std.math.maxInt(u8)) return error.UnsupportedJavaMajor;
    return @intCast(value);
}
const Proof = union(enum) {
    vanilla: vanilla.PreparedVanilla,
    loader: loader.PreparedMetadata,
    fn deinit(self: *Proof) void {
        switch (self.*) {
            inline else => |*owner| owner.deinit(),
        }
    }
};
const Action = enum { prepare, probe_runtime, probe_installer };
const Job = struct {
    a: A,
    io: Io,
    arena: std.heap.ArenaAllocator,
    paths: paths_mod.Paths,
    request: Request,
    options: Options,
    task: ?*tasks.Task = null,
    task_id: ?u64 = null,
    instance_task_id: ?u64 = null,
    terminal_details: tasks.Details = .{},
    cancellation: CancelToken = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    action: Action = .prepare,
    failure: ?anyerror = null,
    proof: ?Proof = null,
    metadata_deadline_ms: ?u64 = null,
    runtime_major: ?u32 = null,
    installer_major: ?u32 = null,
    probe_path: []const u8 = "",
    probe_major: u32 = 0,
    runtime_path: ?[]const u8 = null,
    installer_path: ?[]const u8 = null,
    actual_row: ?config.Instance = null,

    fn create(a: A, io: Io, root: []const u8, request: Request, options: Options) !*Job {
        const self = try a.create(Job);
        errdefer a.destroy(self);
        var arena: std.heap.ArenaAllocator = .init(a);
        errdefer arena.deinit();
        var paths = try paths_mod.Paths.init(a, io, root);
        errdefer paths.deinit();
        const aa = arena.allocator();
        const owned = try clone(Request, aa, request);
        self.* = .{ .a = a, .io = io, .arena = arena, .paths = paths, .request = owned, .options = try clone(Options, aa, options) };
        return self;
    }
    fn destroy(self: *Job) void {
        std.debug.assert(self.thread == null and self.task == null);
        if (self.proof) |*proof| proof.deinit();
        self.paths.deinit();
        self.arena.deinit();
        self.a.destroy(self);
    }
    fn spawn(self: *Job, action: Action) !void {
        std.debug.assert(self.thread == null);
        if (self.options.fixture_spawn_failure) |err| return err;
        self.action = action;
        self.failure = null;
        self.done.store(false, .release);
        const thread = try std.Thread.spawn(.{}, work, .{self});
        self.thread = thread;
    }
    fn joinReady(self: *Job) bool {
        if (self.thread == null) return true;
        if (!self.done.load(.acquire)) return false;
        self.thread.?.join();
        self.thread = null;
        return true;
    }
    fn work(self: *Job) void {
        self.perform() catch |err| {
            self.failure = err;
        };
        self.done.store(true, .release);
    }
    fn perform(self: *Job) !void {
        try self.checkCanceled();
        switch (self.action) {
            .prepare => {
                self.task.?.report(.metadata, 0, null);
                self.metadata_deadline_ms = nowMs(&self.io) +| self.options.metadata_timeout_ms;
                try self.checkMetadata();
                var client: ?http.Client = null;
                defer if (client) |*owned| owned.deinit();
                if (self.options.runner.manifest == null or self.options.runner.fetcher.fetch == null) {
                    const created_client = try http.Client.init(self.a, self.io, self.options.http_options);
                    client = created_client;
                }
                var fetch_context: FetchContext = .{ .client = if (client) |*owned| owned else null, .job = self };
                var catalog = try fetchManifest(self.a, &fetch_context);
                defer catalog.deinit();
                const fetcher: vanilla.Fetcher = .{ .context = &fetch_context, .fetch = fetchVersion };
                const row = self.request.instance;
                const base: vanilla.FetchOptions = .{ .version_id = row.minecraft_version, .manifest = catalog.value, .cancel = &self.cancellation };
                if (row.loader == .vanilla) {
                    const prepared = vanilla.prepareVanilla(self.a, self.io, .{ .target = self.vanillaTarget(), .vanilla = base, .fetcher = fetcher }) catch |err| {
                        try self.checkMetadata();
                        return err;
                    };
                    self.proof = .{ .vanilla = prepared };
                    self.runtime_major = try major(self.proof.?.vanilla.runtime_major);
                } else {
                    const prepared = loader.prepareMetadata(self.a, self.io, .{ .root = self.paths.root, .worker_checks = true, .instance_id = row.id, .instance_name = row.name, .generation = self.request.preparation_generation, .selection = try self.selection(), .environment = self.request.environment, .vanilla = base, .fetcher = fetcher, .http_options = self.options.http_options, .transport = self.options.runner.transport }, self.control()) catch |err| {
                        try self.checkMetadata();
                        return err;
                    };
                    self.proof = .{ .loader = prepared };
                    self.runtime_major = try major(self.proof.?.loader.requirements.runtime_major);
                    if (self.proof.?.loader.requirements.installer_major != 0) self.installer_major = try major(self.proof.?.loader.requirements.installer_major);
                }
                try self.checkMetadata();
            },
            .probe_runtime, .probe_installer => {
                self.task.?.report(.scanning, 0, null);
                const runtime = try self.options.runner.probe(self.options.runner.context, self.a, self.io, self.probe_path, &self.cancellation);
                defer java_manager.freeRuntime(self.a, runtime);
                if (if (self.action == .probe_runtime) runtime.major < self.probe_major else runtime.major != self.probe_major) return error.JavaMajorMismatch;
                try runtime.architecture.requireHost();
                if (!textEqual(runtime.path, self.probe_path)) return error.JavaPathChanged;
                try self.checkCanceled();
            },
        }
    }
    fn checkCanceled(self: *const Job) !void {
        if (self.cancellation.load(.acquire) or (if (self.task) |task| task.canceled() else false)) return error.Canceled;
    }
    fn selection(self: *const Job) !loaders.Selection {
        const row = self.request.instance;
        return .{ .kind = switch (row.loader) {
            .fabric => .fabric,
            .forge => .forge,
            .neoforge => .neoforge,
            .quilt => .quilt,
            .vanilla => return error.InvalidLoader,
        }, .base_id = row.minecraft_version, .loader_id = row.loader_version orelse return error.InvalidLoaderVersion };
    }
    fn vanillaTarget(self: *const Job) vanilla.VanillaTarget {
        const row = self.request.instance;
        return .{ .root = self.paths.root, .instance_id = row.id, .instance_name = row.name, .version_id = row.minecraft_version, .generation = self.request.preparation_generation, .environment = self.request.environment };
    }
    fn validateProof(self: *const Job) !void {
        switch (self.proof orelse return error.MissingPreparedMetadata) {
            .vanilla => |*proof| try proof.validateBinding(self.a, self.io, self.vanillaTarget()),
            .loader => |*proof| {
                const row = self.request.instance;
                try proof.validateBinding(self.a, self.io, .{ .root = self.paths.root, .instance_id = row.id, .instance_name = row.name, .generation = self.request.preparation_generation, .selection = try self.selection(), .environment = self.request.environment });
            },
        }
    }
    fn checkMetadata(self: *Job) !void {
        try self.checkCanceled();
        try self.control().check();
    }
    fn control(self: *Job) loaders.Control {
        return .{ .cancel = &self.cancellation, .context = &self.io, .now_ms = nowMs, .deadline_ms = self.metadata_deadline_ms.? };
    }
};
fn nowMs(raw: ?*anyopaque) u64 {
    const io: *const Io = @ptrCast(@alignCast(raw.?));
    return @intCast(@max(0, @divFloor(Io.Clock.awake.now(io.*).nanoseconds, std.time.ns_per_ms)));
}
const FetchContext = struct {
    client: ?*http.Client,
    job: *Job,

    fn request(self: *FetchContext, url: []const u8, max_bytes: usize) !http.Request {
        try self.job.checkMetadata();
        const remaining = self.job.metadata_deadline_ms.? -| nowMs(&self.job.io);
        return .{
            .url = url,
            .cancel = &self.job.cancellation,
            .max_response_bytes = max_bytes,
            .require_public_address = true,
            .timeout_ms = @intCast(@max(1, @min(30_000, remaining))),
            .deadline_ns = @as(i96, self.job.metadata_deadline_ms.?) * std.time.ns_per_ms,
        };
    }
};
// HTTP.Client returns whole bodies; these details measure received bytes, never a rate.
const MetadataTransfer = struct {
    task: *tasks.Task,
    details: tasks.Details,
    index: usize,

    fn begin(job: *Job, url: []const u8, size: ?u64) MetadataTransfer {
        const task = job.task.?;
        var details = task.details();
        details.stage = .metadata;
        details.total = null; // The inherited metadata graph is not known yet.
        details.total_bytes = if (size) |known| details.received +| known else null;
        details.stop();
        const file = tasks.File.init(url, 0, size, 0, .downloading, null);
        const index = @min(details.file_count, details.files.len - 1);
        if (details.file_count < details.files.len) {
            details.addFile(file);
        } else {
            // Keep the current request visible, including its eventual failure.
            details.files[index] = file;
            details.omitted_files += 1;
        }
        task.reportDetails(details);
        return .{ .task = task, .details = details, .index = index };
    }

    fn received(self: *MetadataTransfer, bytes: usize) void {
        const file = &self.details.files[self.index];
        self.details.received +|= bytes;
        file.received = bytes;
        if (file.total == null) file.total = bytes;
        self.details.total_bytes = self.details.received - file.received +| file.total.?;
        file.state = .verifying;
        self.task.reportDetails(self.details);
    }

    fn finish(self: *MetadataTransfer, failure: ?anyerror) void {
        const file = &self.details.files[self.index];
        file.failure = failure;
        file.state = if (failure) |err| if (err == error.Canceled) .canceled else .failed else .complete;
        if (failure == null) self.details.completed += 1;
        self.task.reportDetails(self.details);
    }
};

fn fetchManifest(a: A, self: *FetchContext) anyerror!metadata.Owned(metadata.manifest.Manifest) {
    try self.job.checkMetadata();
    var transfer = MetadataTransfer.begin(self.job, metadata.version_manifest_url, null);
    return fetchManifestInner(a, self, &transfer) catch |err| {
        transfer.finish(err);
        return err;
    };
}

fn fetchManifestInner(a: A, self: *FetchContext, transfer: *MetadataTransfer) anyerror!metadata.Owned(metadata.manifest.Manifest) {
    var catalog = if (self.job.options.runner.manifest) |get| get(self.job.options.runner.context, a, self.job.io, &self.job.cancellation) catch |err| {
        try self.job.checkMetadata();
        return @as(anyerror!metadata.Owned(metadata.manifest.Manifest), err);
    } else catalog: {
        var response = self.client.?.execute(try self.request(metadata.version_manifest_url, 16 * 1024 * 1024)) catch |err| {
            try self.job.checkMetadata();
            return @as(anyerror!metadata.Owned(metadata.manifest.Manifest), err);
        };
        defer response.deinit();
        transfer.received(response.body.len);
        try self.job.checkMetadata();
        if (response.status != 200) return error.MetadataHttpFailure;
        break :catalog try metadata.manifest.parseSlice(a, response.body);
    };
    errdefer catalog.deinit();
    try self.job.checkMetadata();
    transfer.finish(null);
    return catalog;
}
fn fetchVersion(raw: ?*anyopaque, a: A, io: Io, request: vanilla.Request) anyerror![]u8 {
    const self: *FetchContext = @ptrCast(@alignCast(raw.?));
    try self.job.checkMetadata();
    var transfer = MetadataTransfer.begin(self.job, request.url, request.size);
    return fetchVersionInner(self, a, io, request, &transfer) catch |err| {
        transfer.finish(err);
        return err;
    };
}

fn fetchVersionInner(self: *FetchContext, a: A, io: Io, request: vanilla.Request, transfer: *MetadataTransfer) anyerror![]u8 {
    const bytes = if (self.job.options.runner.fetcher.fetch) |get| bytes: {
        const body = get(self.job.options.runner.fetcher.context, a, io, request) catch |err| {
            try self.job.checkMetadata();
            return @as(anyerror![]u8, err);
        };
        transfer.received(body.len);
        break :bytes body;
    } else bytes: {
        var response = self.client.?.execute(try self.request(request.url, request.max_bytes)) catch |err| {
            try self.job.checkMetadata();
            return @as(anyerror![]u8, err);
        };
        defer response.deinit();
        transfer.received(response.body.len);
        try self.job.checkMetadata();
        if (response.status != 200) return error.MetadataHttpFailure;
        break :bytes try a.dupe(u8, response.body);
    };
    errdefer a.free(bytes);
    try self.job.checkMetadata();
    // Classify the transfer here; the core loader independently verifies untrusted bytes.
    if (bytes.len > request.max_bytes) return error.MetadataTooLarge;
    if (request.size) |size| if (bytes.len != size) return error.SizeMismatch;
    if (request.sha1) |expected| {
        var digest: metadata.Sha1 = undefined;
        std.crypto.hash.Sha1.hash(bytes, &digest, .{});
        if (!std.mem.eql(u8, &digest, &expected)) {
            if (!builtin.is_test) std.log.scoped(.minecraft_metadata).warn("metadata SHA-1 mismatch: version={s} source={s} expected={s} actual={s} bytes={d}", .{
                request.id,
                transfer.details.files[transfer.index].path(),
                std.fmt.bytesToHex(expected, .lower),
                std.fmt.bytesToHex(digest, .lower),
                bytes.len,
            });
            return error.ChecksumMismatch;
        }
    }
    transfer.finish(null);
    return bytes;
}
const DownloadToken = struct { generation: u64, serial: u64, role: JavaRole, request: downloads.Request };
const Core = struct {
    a: A,
    io: Io,
    paths: paths_mod.Paths,
    java_file: []const u8,
    options_arena: std.heap.ArenaAllocator,
    options: Options,
    private_registry: tasks.Registry,
    job: ?*Job = null,
    services: ?Services = null,
    phase: Phase = .idle,
    failure: ?anyerror = null,
    serial: u64 = 0,
    last_generation: u64 = 0,
    role: ?JavaRole = null,
    discovery_owned: bool = false,
    discovered: bool = false,
    downloaded_runtime: bool = false,
    download_token: ?DownloadToken = null,
    instance_owned: bool = false,
    cancel_requested: bool = false,

    fn registry(self: *Core) *tasks.Registry {
        return self.options.task_registry orelse &self.private_registry;
    }
    fn finish(self: *Core, outcome: tasks.Outcome) void {
        if (self.job) |job| if (job.task) |task| {
            self.registry().finish(task, outcome);
            job.terminal_details = task.details();
            job.task = null;
        };
    }
    fn checkServices(self: *const Core, services: Services) !void {
        if (self.services) |bound| if (!std.meta.eql(bound, services)) return error.PrerequisiteServicesChanged;
        if (!textEqual(self.paths.root, services.store.root) or !textEqual(self.paths.root, services.instances.root) or
            !textEqual(self.paths.jdks, services.java_download.root) or
            !textEqual(self.java_file, services.java.file)) return error.ConfigurationStoreChanged;
    }
    fn checkBinding(self: *const Core, services: Services, require_row: bool) !void {
        try self.checkServices(services);
        const job = self.job orelse return error.NoInstanceCreation;
        try checkEnvironment(job.request.environment);
        if (require_row) _ = try matchingRow(services.store, job.actual_row orelse job.request.instance);
    }
    fn cancelOwned(self: *Core) void {
        self.cancel_requested = true;
        if (self.job) |job| job.cancellation.store(true, .release);
        const services = self.services orelse return;
        if (self.discovery_owned) services.java.cancelSearch();
        if (self.download_token != null) services.java_download.cancel();
        if (self.instance_owned) services.instances.cancel();
    }
    fn fail(self: *Core, err: anyerror) void {
        self.failure = if (err == error.Canceled) null else err;
        self.cancelOwned();
    }
    fn beginCleanup(self: *Core) void {
        const job = self.job orelse return;
        if (job.thread != null or self.discovery_owned or self.download_token != null or self.instance_owned) return;
        self.phase = .cleaning;
    }
    const JavaSelection = struct { path: []const u8, major: u32 };

    fn selected(self: *const Core, role: JavaRole) !?JavaSelection {
        const services = self.services.?;
        const job = self.job.?;
        const required = if (role == .runtime) job.runtime_major.? else job.installer_major.?;
        const row = job.request.instance;
        if (role == .runtime) if (row.java_path) |path| {
            if (services.java.isHidden(path)) return error.SelectedJavaUnavailable;
            for (services.java.entries()) |runtime| if (textEqual(runtime.path, path)) {
                if (runtime.major < required) return error.IncompatibleJava;
                try runtime.architecture.requireHost();
                return .{ .path = path, .major = runtime.major };
            };
            // A saved external path is an explicit binding even when unregistered.
            // The worker probes it before any install or publication.
            return .{ .path = path, .major = required };
        };
        const runtime = services.java.resolve(required) orelse return null;
        return .{ .path = runtime.path, .major = runtime.major };
    }
    fn exactSelection(self: *const Core, role: JavaRole, path: []const u8) !void {
        const runtime = (try self.selected(role)) orelse return error.JavaSelectionChanged;
        if (!textEqual(runtime.path, path)) return error.JavaSelectionChanged;
    }
    fn acquireJava(self: *Core, role: JavaRole) !void {
        const job = self.job.?;
        const services = self.services.?;
        if (services.java_download.isDeleting()) return error.JavaDownloadBusy;
        try self.checkBinding(services, false);
        try job.validateProof();
        self.role = role;
        if (role == .runtime) switch (job.request.java_policy) {
            .download => |target_major| if (!self.downloaded_runtime) {
                if (target_major < job.runtime_major.?) return error.IncompatibleJava;
                if (services.java_download.isBusy()) return error.JavaDownloadBusy;
                const request: downloads.Request = .{ .vendor = self.options.java_vendor, .major = target_major };
                try services.java_download.start(request);
                self.download_token = .{ .generation = job.request.preparation_generation, .serial = self.serial, .role = role, .request = request };
                self.phase = .downloading_java;
                return;
            },
            .auto, .skip => {},
        };
        if (try self.selected(role)) |runtime| {
            job.probe_path = try job.arena.allocator().dupe(u8, runtime.path);
            job.probe_major = runtime.major;
            try job.spawn(if (role == .runtime) .probe_runtime else .probe_installer);
            self.phase = .probing_java;
            return;
        }
        if (!self.discovered) {
            if (services.java.isSearching()) return error.JavaDiscoveryBusy;
            try services.java.search("");
            self.discovery_owned = true;
            self.phase = .discovering_java;
            return;
        }
        if (services.java_download.isBusy()) return error.JavaDownloadBusy;
        const required = if (role == .runtime) job.runtime_major.? else job.installer_major.?;
        const request: downloads.Request = .{ .vendor = self.options.java_vendor, .major = @intCast(required) };
        try services.java_download.start(request);
        // App exclusivity is required: snapshots alone cannot distinguish identical jobs.
        self.download_token = .{ .generation = job.request.preparation_generation, .serial = self.serial, .role = role, .request = request };
        self.phase = .downloading_java;
    }
    fn startCreate(self: *Core) !void {
        const services = self.services.?;
        const job = self.job.?;
        try self.checkBinding(services, false);
        try checkNew(services.store, job.request.instance);
        try job.validateProof();
        if (job.request.java_policy != .skip) try self.exactSelection(.runtime, job.runtime_path.?);
        if (job.installer_major != null) try self.exactSelection(.installer, job.installer_path.?);
        const row = job.request.instance;
        const proof = if (job.proof) |*owned| owned else return error.MissingPreparedMetadata;
        try services.instances.startCreation(.{
            .instance = row,
            .metadata = switch (proof.*) {
                .vanilla => |*owner| .{ .vanilla = .{ .owner = owner, .generation = job.request.preparation_generation } },
                .loader => |*owner| .{ .loader = .{ .owner = owner, .generation = job.request.preparation_generation } },
            },
            .installer_java = if (job.installer_path) |path| .{ .path = path } else .none,
            .precommit = job.request.precommit,
        });
        job.instance_task_id = services.instances.snapshot().task_id;
        self.instance_owned = true;
        self.phase = .creating;
    }
    fn captureCreated(self: *Core) !void {
        const job = self.job.?;
        const actual = self.services.?.instances.snapshot().instance orelse return error.MissingCreatedInstance;
        const expected = job.request.instance;
        if (!sameRow(actual, expected)) return error.InstanceConfigurationChanged;
        const owned_row = try clone(config.Instance, job.arena.allocator(), actual);
        job.actual_row = owned_row;
    }
};

pub const Controller = struct {
    core: *Core,
    pub fn init(a: A, io: Io, root: []const u8, options: Options) !Controller {
        const core = try a.create(Core);
        errdefer a.destroy(core);
        var paths = try paths_mod.Paths.init(a, io, root);
        errdefer paths.deinit();
        const java_file = try std.fs.path.join(a, &.{ paths.vela, "java.json" });
        errdefer a.free(java_file);
        var arena: std.heap.ArenaAllocator = .init(a);
        errdefer arena.deinit();
        const owned = try clone(Options, arena.allocator(), options);
        core.* = .{ .a = a, .io = io, .paths = paths, .java_file = java_file, .options_arena = arena, .options = owned, .private_registry = .init(a) };
        return .{ .core = core };
    }
    pub fn start(self: *Controller, request: Request, services: Services) !void {
        const core = self.core;
        if (core.instance_owned or core.discovery_owned or core.download_token != null) return error.Busy;
        if (core.job) |old| if (old.thread != null or old.task != null) return error.Busy;
        if (request.preparation_generation == 0 or request.preparation_generation <= core.last_generation) return error.StalePreparationGeneration;
        if (core.serial == std.math.maxInt(u64)) return error.IdExhausted;
        // No stale borrowed Store strings survive a successful request admission.
        try core.checkServices(services);
        if (services.instances.isBusy()) return error.InstanceWorkerBusy;
        if (services.java.isSearching()) return error.JavaDiscoveryBusy;
        if (services.java_download.isBusy()) return error.JavaDownloadBusy;
        const row = request.instance;
        if (row.origin != null and request.precommit == null) return error.InvalidOrdinaryCreation;
        try services.instances.checkCreationAdmission(row);
        if (!config.validId(row.id) or !config.validId(row.name)) return error.UnsafeInstance;
        if (row.id.len > 502) return error.InvalidInstallerKey;
        try metadata.version.validateId(row.minecraft_version);
        try checkEnvironment(request.environment);
        try checkNew(services.store, request.instance);
        const job = try Job.create(core.a, core.io, core.paths.root, request, core.options);
        job.instance_task_id = services.instances.snapshot().task_id;
        errdefer job.destroy();
        const task_title = try std.fmt.allocPrint(job.arena.allocator(), "创建实例 · {s}", .{row.name});
        const task = try core.registry().createPrimary(.game_install, task_title);
        const can_persist = request.precommit == null;
        core.registry().setCapabilities(task, .{ .pausable = can_persist, .cancelable = true, .persistent = can_persist });
        if (can_persist) {
            const owned_row = job.request.instance;
            core.registry().setPersistenceKey(task, owned_row.id) catch {};
            if (core.options.task_store) |store| {
                store.upsert(.{
                    .recipe_id = owned_row.id,
                    .title = task_title,
                    .instance = .{
                        .id = owned_row.id,
                        .name = owned_row.name,
                        .minecraft_version = owned_row.minecraft_version,
                        .loader = owned_row.loader,
                        .loader_version = owned_row.loader_version,
                        .java_path = owned_row.java_path,
                        .java_policy = switch (request.java_policy) {
                            .auto => .auto,
                            .download => .download,
                            .skip => .skip,
                        },
                        .java_download_major = switch (request.java_policy) {
                            .download => |dl_major| dl_major,
                            else => null,
                        },
                        .min_memory_mb = owned_row.min_memory_mb,
                        .max_memory_mb = owned_row.max_memory_mb,
                        .debug_launch = owned_row.debug_launch,
                        .disable_forge_early_window = owned_row.disable_forge_early_window,
                    },
                }) catch {};
            }
        }
        job.task = task;
        job.task_id = task.id;
        errdefer {
            core.registry().finish(task, .{ .failed = error.PreparationNotStarted });
            job.task = null;
        }
        try core.registry().start(task);
        try job.spawn(.prepare);
        if (core.job) |old| old.destroy();
        core.job = job;
        core.services = services;
        core.serial += 1;
        core.last_generation = request.preparation_generation;
        core.phase = .preparing;
        core.failure = null;
        core.cancel_requested = false;
        core.role = null;
        core.discovered = false;
        core.downloaded_runtime = false;
    }
    pub fn startExtended(self: *Controller, row: config.Instance, java_policy: JavaPolicy, precommit: loader.Precommit, services: Services) !void {
        if (self.core.last_generation == std.math.maxInt(u64)) return error.IdExhausted;
        try self.start(.{ .instance = row, .preparation_generation = self.core.last_generation + 1, .environment = try preparation.environment(), .precommit = precommit, .java_policy = java_policy }, services);
    }
    pub fn startOrdinary(self: *Controller, row: config.Instance, java_policy: JavaPolicy, services: Services) !void {
        if (self.core.last_generation == std.math.maxInt(u64)) return error.IdExhausted;
        try services.instances.checkCreationAdmission(row);
        try self.start(.{ .instance = row, .preparation_generation = self.core.last_generation + 1, .environment = try preparation.environment(), .java_policy = java_policy }, services);
    }
    pub fn presentsCreation(self: *const Controller, manager: *const instances_manager.Manager) bool {
        return if (self.core.job) |job| manager.snapshot().task_id == job.instance_task_id else false;
    }
    pub fn ownership(self: *const Controller) @import("creation_runtime.zig").Ownership {
        return .{
            .pinned = switch (self.core.phase) {
                .idle, .complete, .failed, .canceled => false,
                else => true,
            },
            .java_discovery = self.core.discovery_owned,
            .java_download = self.core.download_token != null,
            .instances_publication = self.core.instance_owned,
        };
    }
    pub fn cancel(self: *Controller, _: Services) void {
        self.core.cancelOwned();
    }
    pub fn snapshot(self: *const Controller) Snapshot {
        const core = self.core;
        const job = core.job;
        return .{ .phase = core.phase, .failure = core.failure, .preparation_generation = if (job) |j| j.request.preparation_generation else 0, .serial = core.serial, .role = core.role, .runtime_major = if (job) |j| if (j.thread == null) j.runtime_major else null else null, .installer_major = if (job) |j| if (j.thread == null) j.installer_major else null else null, .instance = if (job) |j| j.actual_row orelse j.request.instance else null };
    }
    /// One task identity spans metadata, discovery, JDK download and artifact install.
    /// Borrowed row strings are consumed only within the current UI frame.
    pub fn creationSnapshot(self: *const Controller) instances_manager.Snapshot {
        const core = self.core;
        const job = core.job orelse return .{ .phase = .idle, .operation = .none, .instance = null, .failure = null, .recovery_directory = null, .completed = 0, .total = 0 };
        var result: instances_manager.Snapshot = .{ .phase = switch (core.phase) {
            .idle => .idle,
            .complete => .complete,
            .failed => .failed,
            .canceled => .canceled,
            .awaiting_publication => .awaiting_publication,
            else => .working,
        }, .operation = .creating, .instance = job.actual_row orelse job.request.instance, .failure = core.failure, .recovery_directory = null, .completed = 0, .total = 0, .task_id = job.task_id, .details = if (job.task) |task| task.details() else job.terminal_details };
        if (core.instance_owned) {
            const installed = core.services.?.instances.snapshot();
            result.details = installed.details;
            result.recovery_directory = installed.recovery_directory;
            result.durability_uncertain = installed.durability_uncertain;
        }
        result.completed = @intCast(result.details.completed);
        result.total = @intCast(result.details.total orelse 0);
        return result;
    }
    /// Publish the owned child result or acknowledge its reconciled configuration.
    pub fn publishOrdinary(self: *Controller, services: Services, allow_mutations: bool) !void {
        if (!allow_mutations) return error.MutationsDisabled;
        const core = self.core;
        if (!core.instance_owned or core.phase != .awaiting_publication) return error.NoPendingPublication;
        try core.checkBinding(services, false);
        try core.captureCreated();
        services.instances.publish(services.store) catch |err| {
            core.failure = err;
            return err;
        };
        core.instance_owned = false;
        core.failure = null;
        core.job.?.task.?.reportDetails(services.instances.snapshot().details);
        core.phase = .cleaning;
    }
    /// The ordinary coordinator owns the first attempt. Extended creations have
    /// their own publisher, and shutdown retains committed results for recovery.
    pub fn tickOrdinary(self: *Controller, services: Services, allow_mutations: bool) void {
        self.tickWithMutations(services, allow_mutations);
        if (!allow_mutations or self.core.phase != .awaiting_publication or self.core.failure != null) return;
        self.publishOrdinary(services, true) catch |err| {
            self.core.failure = err;
        };
    }

    pub fn tick(self: *Controller, services: Services) void {
        self.tickWithMutations(services, true);
    }
    /// Even queued work cannot bypass the root shutdown mutation gate. JOIN and
    /// cancellation continue, but committed pending rows stay owned for teardown.
    pub fn tickWithMutations(self: *Controller, services: Services, allow_mutations: bool) void {
        const core = self.core;
        const job = core.job orelse return;
        if (core.phase == .complete or core.phase == .failed or core.phase == .canceled) return;
        core.checkServices(services) catch |err| {
            core.fail(err);
        };
        const bound = core.services.?;
        if (core.phase != .cleaning and !core.cancel_requested) core.checkBinding(bound, !core.instance_owned and job.actual_row != null) catch |err| {
            core.fail(err);
        };
        if (job.task) |task| if (task.canceled()) core.cancelOwned();
        if (!job.joinReady()) return;
        if (!allow_mutations and !core.cancel_requested) return;
        if (core.phase == .cleaning) {
            const succeeded = job.actual_row != null and !core.cancel_requested and core.failure == null;
            const target_id = (job.actual_row orelse job.request.instance).id;
            const task_ptr = job.task;
            if (succeeded) {
                if (task_ptr) |task| core.registry().setAction(task, .open_instance, target_id) catch {};
            }
            core.phase = if (succeeded) .complete else if (core.failure != null) .failed else .canceled;
            core.finish(if (succeeded) .succeeded else if (core.failure) |err| .{ .failed = err } else .canceled);
            const paused = if (task_ptr) |task| task.state == .paused else false;
            if (!paused) {
                if (core.options.task_store) |store| store.remove(target_id);
            }
            return;
        }
        if (core.discovery_owned) {
            bound.java.tick();
            if (bound.java.isSearching()) return;
            core.discovery_owned = false;
            core.discovered = true;
            if (bound.java.searchFailure()) |err| core.fail(err);
            if (!core.cancel_requested) {
                const results = bound.java.searchResults();
                if (results.len > 0) {
                    const paths = core.a.alloc([]const u8, results.len) catch |err| {
                        core.fail(err);
                        return;
                    };
                    defer core.a.free(paths);
                    for (results, paths) |runtime, *path| path.* = runtime.path;
                    bound.java.add(paths) catch |err| {
                        core.fail(err);
                    };
                }
                if (!core.cancel_requested) core.acquireJava(core.role.?) catch |err| {
                    core.fail(err);
                };
            }
        } else if (core.download_token) |token| {
            bound.java_download.tick(bound.java);
            const snap = bound.java_download.snapshot();
            if (downloadMatches(token, job.request.preparation_generation, core.serial, core.role, snap.request)) {
                job.task.?.reportDetails(snap.details);
            } else core.fail(error.JavaDownloadOwnershipLost);
            if (snap.phase == .running) return;
            core.download_token = null;
            if (!core.cancel_requested) {
                validateDownload(snap) catch |err| {
                    core.fail(err);
                };
                if (!core.cancel_requested and token.role == .runtime and job.request.java_policy == .download) {
                    core.downloaded_runtime = true;
                    if (snap.installed) |installed| {
                        job.request.instance.java_path = job.arena.allocator().dupe(u8, installed.java_path) catch |err| blk: {
                            core.fail(err);
                            break :blk null;
                        };
                    } else core.fail(error.JavaDownloadFailed);
                }
                if (!core.cancel_requested) core.acquireJava(token.role) catch |err| {
                    core.fail(err);
                };
            }
        } else if (core.instance_owned) {
            bound.instances.tick();
            const snap = bound.instances.snapshot();
            if (snap.phase == .working) {
                if (job.task) |task| task.reportDetails(snap.details);
                return;
            }
            if (snap.operation != .creating) {
                core.fail(error.InstancePublicationOwnershipLost);
                return;
            }
            // Retain the child snapshot before releasing ownership on failure or cleanup.
            job.task.?.reportDetails(snap.details);
            if (snap.phase == .awaiting_publication) {
                if (!allow_mutations) {
                    bound.instances.retainCreationForShutdown() catch |err| {
                        core.failure = err;
                        return;
                    };
                    core.instance_owned = false;
                    core.beginCleanup();
                    return;
                }
                if (core.phase == .awaiting_publication) return;
                core.phase = .awaiting_publication;
                core.captureCreated() catch |err| {
                    core.failure = err;
                    return;
                };
                // Only the owning ordinary or pack publisher may advance this result.
                return;
            } else {
                core.instance_owned = false;
                core.fail(snap.failure orelse error.InstanceCreationFailed);
            }
        }
        if (job.thread != null) return;
        if (core.cancel_requested) {
            core.beginCleanup();
            return;
        }
        core.checkBinding(bound, job.actual_row != null) catch |err| {
            core.fail(err);
            core.beginCleanup();
            return;
        };
        if (job.failure) |err| {
            core.fail(err);
            core.beginCleanup();
            return;
        }
        switch (core.phase) {
            .preparing => {
                if (job.request.java_policy == .skip) {
                    if (job.installer_major != null) core.acquireJava(.installer) catch |err| {
                        core.fail(err);
                    } else core.startCreate() catch |err| {
                        core.fail(err);
                    };
                } else core.acquireJava(.runtime) catch |err| {
                    core.fail(err);
                };
            },
            .probing_java => {
                core.exactSelection(core.role.?, job.probe_path) catch |err| {
                    core.fail(err);
                };
                if (!core.cancel_requested) {
                    if (core.role.? == .runtime) {
                        job.runtime_path = job.probe_path;
                        core.discovered = false;
                        if (job.installer_major != null) core.acquireJava(.installer) catch |err| {
                            core.fail(err);
                        } else core.startCreate() catch |err| {
                            core.fail(err);
                        };
                    } else {
                        job.installer_path = job.probe_path;
                        core.startCreate() catch |err| {
                            core.fail(err);
                        };
                    }
                }
            },
            else => {},
        }
        if (core.cancel_requested) core.beginCleanup();
    }
    /// App enters a no-dispatch shutdown boundary before this call. Shared
    /// managers retain committed pending rows/leases; their later deinit owns debt.
    pub fn deinit(self: *Controller, _: Services) void {
        const core = self.core;
        core.cancelOwned();
        if (core.services) |bound| {
            if (core.discovery_owned) bound.java.cancelAndJoin();
            if (core.download_token != null) bound.java_download.cancelAndJoin(bound.java);
            if (core.instance_owned) bound.instances.cancelAndJoin();
        }
        if (core.job) |job| {
            if (job.thread) |thread| {
                thread.join();
                job.thread = null;
            }
            core.finish(.canceled);
            job.destroy();
        }
        core.private_registry.deinit();
        core.options_arena.deinit();
        core.paths.deinit();
        core.a.free(core.java_file);
        core.a.destroy(core);
        self.* = undefined;
    }
};
fn downloadMatches(token: DownloadToken, generation: u64, serial: u64, role: ?JavaRole, request: ?downloads.Request) bool {
    return token.generation == generation and token.serial == serial and role == token.role and request != null and std.meta.eql(token.request, request.?);
}
fn validateDownload(snap: downloads.Snapshot) !void {
    if (snap.phase != .complete) return snap.failure orelse error.JavaDownloadFailed;
    if (snap.probe_failure) |err| return err;
    if (snap.registration_failure) |err| return err;
    if (!snap.registered or snap.installed == null) return error.JavaNotRegistered;
}

const Fixture = struct {
    const version_json = "{\"id\":\"base\",\"mainClass\":\"Main\",\"javaVersion\":{\"component\":\"jre-legacy\",\"majorVersion\":17},\"downloads\":{\"client\":{\"url\":\"https://piston-data.mojang.com/v1/objects/a9993e364706816aba3e25717850c26c9cd0d89d/client.jar\",\"sha1\":\"a9993e364706816aba3e25717850c26c9cd0d89d\",\"size\":3}}}";
    metadata_bytes: []const u8 = version_json,
    a: A,
    tmp: std.testing.TmpDir,
    root: [:0]const u8,
    paths: paths_mod.Paths,
    registry: tasks.Registry,
    store: config.Store,
    java: java_manager.Manager,
    instances: instances_manager.Manager,
    download: downloads.Controller,
    download_budget: @import("../core/downloader.zig").Budget,
    row: config.Instance = .{ .id = "game", .name = "Display Name", .minecraft_version = "base", .loader = .vanilla, .max_memory_mb = 2048 },
    leased: bool = false,
    metadata_count: usize = 0,
    probe_count: usize = 0,
    create_count: usize = 0,
    probe_major: u32 = 17,
    probe_architecture: @import("../core/java_runtime.zig").Architecture = @import("../core/java_runtime.zig").host(),

    fn init() !*Fixture {
        const a = std.testing.allocator;
        const io = std.testing.io;
        const self = try a.create(Fixture);
        errdefer a.destroy(self);
        self.* = .{ .a = a, .tmp = std.testing.tmpDir(.{}), .root = undefined, .paths = undefined, .registry = tasks.Registry.init(a), .store = undefined, .java = undefined, .instances = undefined, .download = undefined, .download_budget = try @import("../core/downloader.zig").Budget.init(io, 8) };
        errdefer self.download_budget.deinit();
        errdefer self.tmp.cleanup();
        errdefer self.registry.deinit();
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", a);
        errdefer a.free(self.root);
        self.paths = try paths_mod.Paths.init(a, io, self.root);
        errdefer self.paths.deinit();
        self.store = try config.Store.init(a, io, self.root);
        errdefer self.store.deinit();
        self.java = try java_manager.Manager.init(a, io, self.root);
        errdefer self.java.deinit();
        self.instances = try instances_manager.Manager.init(a, io, &self.paths, &self.registry, .{}, self.lease());
        errdefer self.instances.deinit();
        self.instances.installer = .{ .context = self, .run = install };
        // These composed fixtures never dispatch a Java download.
        self.download = .{ .allocator = a, .io = io, .root = self.paths.jdks, .service = undefined, .download_connections = 8, .registry = &self.registry, .own_registry = false, .fixture_transport = null, .fixture_extractor = null, .probe = .{} };
        return self;
    }
    fn deinit(self: *Fixture) void {
        self.instances.deinit();
        self.java.deinit();
        self.download_budget.deinit();
        self.store.deinit();
        self.registry.deinit();
        self.paths.deinit();
        self.a.free(self.root);
        self.tmp.cleanup();
        self.a.destroy(self);
    }
    fn services(self: *Fixture) Services {
        return .{ .store = &self.store, .java = &self.java, .java_download = &self.download, .instances = &self.instances };
    }
    fn request(self: *Fixture) !Request {
        return .{ .instance = self.row, .preparation_generation = 9, .environment = try preparation.environment() };
    }
    fn controller(self: *Fixture) !Controller {
        return Controller.init(self.a, std.testing.io, self.root, .{ .task_registry = &self.registry, .runner = .{ .context = self, .manifest = catalogue, .fetcher = .{ .context = self, .fetch = fetch }, .probe = probe } });
    }
    fn lease(self: *Fixture) @import("../core/content_install.zig").Lease {
        return .{ .context = self, .acquire = acquire, .recheck = recheck, .release = release };
    }
    fn acquire(raw: ?*anyopaque, _: []const u8) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw.?));
        if (self.leased) return error.FixtureLeaseBusy;
        self.leased = true;
    }
    fn recheck(raw: ?*anyopaque, _: []const u8) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw.?));
        if (!self.leased) return error.FixtureLeaseLost;
    }
    fn release(raw: ?*anyopaque, _: []const u8) void {
        const self: *Fixture = @ptrCast(@alignCast(raw.?));
        self.leased = false;
    }
    fn catalogue(raw: ?*anyopaque, a: A, _: Io, _: ?*const CancelToken) !metadata.Owned(metadata.manifest.Manifest) {
        const self: *Fixture = @ptrCast(@alignCast(raw.?));
        self.metadata_count += 1;
        var digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(self.metadata_bytes, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        const bytes = try std.fmt.allocPrint(a, "{{\"latest\":{{\"release\":\"base\",\"snapshot\":\"base\"}},\"versions\":[{{\"id\":\"base\",\"type\":\"release\",\"url\":\"https://piston-meta.mojang.com/v1/packages/fixture/base.json\",\"time\":\"2024-01-01T00:00:00Z\",\"releaseTime\":\"2024-01-01T00:00:00Z\",\"sha1\":\"{s}\"}}]}}", .{hex});
        defer a.free(bytes);
        return metadata.manifest.parseSlice(a, bytes);
    }
    fn fetch(raw: ?*anyopaque, a: A, _: Io, _: vanilla.Request) ![]u8 {
        const self: *Fixture = @ptrCast(@alignCast(raw.?));
        return a.dupe(u8, self.metadata_bytes);
    }
    fn probe(raw: ?*anyopaque, a: A, _: Io, path: []const u8, cancel: ?*const CancelToken) !java_manager.Runtime {
        if (cancel) |value| if (value.load(.acquire)) return error.Canceled;
        const self: *Fixture = @ptrCast(@alignCast(raw.?));
        self.probe_count += 1;
        const owned_path = try a.dupe(u8, path);
        errdefer a.free(owned_path);
        return .{ .path = owned_path, .major = self.probe_major, .architecture = self.probe_architecture, .vendor = try a.dupe(u8, "Fixture") };
    }
    fn install(raw: ?*anyopaque, a: A, io: Io, install_request: instances_manager.CreateRequest, control: instances_manager.Control) !instances_manager.Installed {
        const self: *Fixture = @ptrCast(@alignCast(raw.?));
        self.create_count += 1;
        const prepared = switch (install_request.metadata) {
            .vanilla => |value| value,
            else => return error.FixtureMissingVanillaProof,
        };
        try prepared.owner.validateBinding(a, io, try preparation.existingVanillaTarget(install_request.root, install_request.instance, prepared.generation));
        if (install_request.precommit) |hook| {
            try self.tmp.dir.createDirPath(io, ".minecraft/versions/pack-stage");
            const stage = try self.tmp.dir.realPathFileAlloc(io, ".minecraft/versions/pack-stage", a);
            defer a.free(stage);
            try hook.run(hook.context, a, io, stage, control.cancel);
            try self.tmp.dir.renamePreserve(".minecraft/versions/pack-stage", self.tmp.dir, ".minecraft/versions/Display Name", io);
        } else try self.tmp.dir.createDirPath(io, ".minecraft/versions/Display Name");
        try self.tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Display Name/committed.marker", .data = "committed" });
        try self.tmp.dir.createDirPath(io, ".vela/jdks");
        try self.tmp.dir.writeFile(io, .{ .sub_path = ".vela/jdks/retained.marker", .data = "retained" });
        return instances_manager.Installed.init(a, install_request.instance);
    }
    fn registerRuntime(self: *Fixture, major_number: u32) !void {
        const path = try std.fmt.allocPrint(self.a, "/fixture/java-{d}", .{major_number});
        defer self.a.free(path);
        try self.java.addDownloaded(.{ .path = path, .major = major_number, .architecture = @import("../core/java_runtime.zig").host(), .vendor = "Fixture" });
    }
    fn joinPrivate(controller_value: *Controller) void {
        if (controller_value.core.job) |job| if (job.thread) |thread| {
            thread.join();
            job.thread = null;
        };
    }
    fn joinInstance(self: *Fixture) void {
        if (self.instances.active) |job| if (job.future) |*future| future.await(std.testing.io);
    }
    fn advance(self: *Fixture, controller_value: *Controller) void {
        joinPrivate(controller_value);
        if (controller_value.ownership().instances_publication) self.joinInstance();
        controller_value.tick(self.services());
    }
    fn until(self: *Fixture, controller_value: *Controller, phase: Phase) !void {
        for (0..24) |_| {
            if (controller_value.snapshot().phase == phase) return;
            self.advance(controller_value);
            if (controller_value.snapshot().phase == .failed) {
                const failure = controller_value.snapshot().failure orelse error.FixtureUnexpectedFailure;
                std.debug.print("{s}\n", .{@errorName(failure)});
                return failure;
            }
        }
        return error.FixturePhaseNotReached;
    }
};
fn fixtureInitAllocation(a: A) !void {
    var value = try Controller.init(a, std.testing.io, "/fixture/root", .{});
    defer value.deinit(undefined);
}

// Replace only the test clock; filesystem and thread operations still use testing.io.
const MetadataBudgetFixture = struct {
    const child_json = "{\"id\":\"base\",\"inheritsFrom\":\"parent\"}";
    const parent_json = "{\"id\":\"parent\",\"mainClass\":\"Main\",\"javaVersion\":{\"component\":\"jre-legacy\",\"majorVersion\":17},\"downloads\":{\"client\":{\"url\":\"https://piston-data.mojang.com/v1/objects/a9993e364706816aba3e25717850c26c9cd0d89d/client.jar\",\"sha1\":\"a9993e364706816aba3e25717850c26c9cd0d89d\",\"size\":3}}}";
    var ms: u64 = 0;
    var fetch_count: usize = 0;
    var cancel_on_parent: bool = false;
    var cancel: ?*CancelToken = null;

    fn now(_: ?*anyopaque, _: Io.Clock) Io.Timestamp {
        return .{ .nanoseconds = @as(i96, ms) * std.time.ns_per_ms };
    }
    fn catalogue(raw: ?*anyopaque, a: A, _: Io, token: ?*const CancelToken) !metadata.Owned(metadata.manifest.Manifest) {
        const fixture: *Fixture = @ptrCast(@alignCast(raw.?));
        fixture.metadata_count += 1;
        ms += 100;
        cancel = @constCast(token.?);
        var child_digest: [20]u8 = undefined;
        var parent_digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(child_json, &child_digest, .{});
        std.crypto.hash.Sha1.hash(parent_json, &parent_digest, .{});
        const bytes = try std.fmt.allocPrint(a, "{{\"latest\":{{\"release\":\"base\",\"snapshot\":\"base\"}},\"versions\":[" ++
            "{{\"id\":\"base\",\"type\":\"release\",\"url\":\"https://piston-meta.mojang.com/v1/packages/fixture/base.json\",\"time\":\"2024-01-01T00:00:00Z\",\"releaseTime\":\"2024-01-01T00:00:00Z\",\"sha1\":\"{s}\"}}," ++
            "{{\"id\":\"parent\",\"type\":\"release\",\"url\":\"https://piston-meta.mojang.com/v1/packages/fixture/parent.json\",\"time\":\"2024-01-01T00:00:00Z\",\"releaseTime\":\"2024-01-01T00:00:00Z\",\"sha1\":\"{s}\"}}]}}", .{ std.fmt.bytesToHex(child_digest, .lower), std.fmt.bytesToHex(parent_digest, .lower) });
        defer a.free(bytes);
        return metadata.manifest.parseSlice(a, bytes);
    }
    fn fetch(_: ?*anyopaque, a: A, _: Io, request: vanilla.Request) ![]u8 {
        fetch_count += 1;
        ms += 100;
        const parent = textEqual(request.id, "parent");
        if (parent and cancel_on_parent) cancel.?.store(true, .release);
        return a.dupe(u8, if (parent) parent_json else child_json);
    }
    fn configure(value: *Controller, vtable: *Io.VTable, budget_ms: u64) void {
        ms = 0;
        fetch_count = 0;
        cancel_on_parent = false;
        cancel = null;
        vtable.* = std.testing.io.vtable.*;
        vtable.now = now;
        value.core.io = .{ .userdata = std.testing.io.userdata, .vtable = vtable };
        value.core.options.metadata_timeout_ms = budget_ms;
        value.core.options.runner.manifest = catalogue;
        value.core.options.runner.fetcher.fetch = fetch;
    }
};

test "metadata budget is shared across manifest and inherited versions" {
    {
        const fixture = try Fixture.init();
        defer fixture.deinit();
        var value = try fixture.controller();
        defer value.deinit(fixture.services());
        var vtable: Io.VTable = undefined;
        MetadataBudgetFixture.configure(&value, &vtable, 300);
        try value.startOrdinary(fixture.row, .auto, fixture.services());
        Fixture.joinPrivate(&value);
        const job = value.core.job.?;
        try std.testing.expectEqual(error.DeadlineExceeded, job.failure.?);
        try std.testing.expectEqual(@as(u64, 300), job.metadata_deadline_ms.?);
        try std.testing.expectEqual(@as(usize, 2), MetadataBudgetFixture.fetch_count);
        try std.testing.expect(job.proof == null and job.thread == null);
        for (0..8) |_| fixture.advance(&value);
        try std.testing.expectEqual(Phase.failed, value.snapshot().phase);
        try std.testing.expectEqual(error.DeadlineExceeded, value.snapshot().failure.?);
        const details = value.creationSnapshot().details;
        try std.testing.expectEqualStrings("parent.json", details.files[2].name());
        try std.testing.expectEqual(tasks.FileState.failed, details.files[2].state);
        try std.testing.expectEqual(error.DeadlineExceeded, details.files[2].failure.?);
        try std.testing.expectEqual(@as(u64, MetadataBudgetFixture.child_json.len + MetadataBudgetFixture.parent_json.len), details.received);
        try std.testing.expectEqual(@as(usize, 0), fixture.probe_count);
        try std.testing.expectEqual(@as(usize, 0), fixture.create_count);
        try std.testing.expectEqual(@as(usize, 0), fixture.store.snapshot().instances.len);
        try std.testing.expect(!fixture.registry.hasActive());
    }
}

test "metadata cancellation wins over an expired shared budget" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    var value = try fixture.controller();
    defer value.deinit(fixture.services());
    var vtable: Io.VTable = undefined;
    MetadataBudgetFixture.configure(&value, &vtable, 300);
    MetadataBudgetFixture.cancel_on_parent = true;
    try value.startOrdinary(fixture.row, .auto, fixture.services());
    Fixture.joinPrivate(&value);
    try std.testing.expectEqual(error.Canceled, value.core.job.?.failure.?);
    try std.testing.expectEqual(@as(usize, 2), MetadataBudgetFixture.fetch_count);
    const details = value.creationSnapshot().details;
    try std.testing.expectEqualStrings("parent.json", details.files[2].name());
    try std.testing.expectEqual(tasks.FileState.canceled, details.files[2].state);
    try std.testing.expectEqual(error.Canceled, details.files[2].failure.?);
    try std.testing.expectEqual(@as(u64, MetadataBudgetFixture.child_json.len + MetadataBudgetFixture.parent_json.len), details.received);
    for (0..8) |_| fixture.advance(&value);
    try std.testing.expectEqual(Phase.canceled, value.snapshot().phase);
    try std.testing.expectEqual(@as(usize, 0), fixture.probe_count);
    try std.testing.expectEqual(@as(usize, 0), fixture.create_count);
    try std.testing.expect(!fixture.registry.hasActive());
}

test "metadata HTTP uses remaining absolute budget and finished metadata does not limit Java" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.registerRuntime(17);
    var value = try fixture.controller();
    defer value.deinit(fixture.services());
    var vtable: Io.VTable = undefined;
    MetadataBudgetFixture.configure(&value, &vtable, 400);
    try value.startOrdinary(fixture.row, .auto, fixture.services());
    Fixture.joinPrivate(&value);
    const job = value.core.job.?;
    try std.testing.expect(job.failure == null and job.proof != null);
    var context: FetchContext = .{ .job = job, .client = null };
    const request = try context.request(metadata.version_manifest_url, 8 * 1024 * 1024);
    try std.testing.expectEqual(@as(u32, 100), request.timeout_ms);
    try std.testing.expectEqual(@as(i96, 400 * std.time.ns_per_ms), request.deadline_ns.?);
    MetadataBudgetFixture.ms = 400;
    try std.testing.expectError(error.DeadlineExceeded, context.request(metadata.version_manifest_url, 8 * 1024 * 1024));
    MetadataBudgetFixture.ms = 100_000;
    try fixture.until(&value, .awaiting_publication);
    try std.testing.expectEqual(@as(usize, 1), fixture.probe_count);
    try std.testing.expectEqual(@as(usize, 1), fixture.create_count);
    try value.publishOrdinary(fixture.services(), true);
    try fixture.until(&value, .complete);
}

test "ordinary creation prepares exact runtime without pack policy or content adoption" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.registerRuntime(21);
    try fixture.registerRuntime(17);
    var value = try fixture.controller();
    defer value.deinit(fixture.services());
    try value.startOrdinary(fixture.row, .auto, fixture.services());
    const task_id = value.creationSnapshot().task_id.?;
    try std.testing.expect(value.presentsCreation(&fixture.instances));
    try std.testing.expect(!value.ownership().instances_publication);
    try fixture.until(&value, .awaiting_publication);
    try std.testing.expectEqual(@as(usize, 0), fixture.store.snapshot().instances.len);
    try std.testing.expectEqual(@as(usize, 1), fixture.probe_count);
    try std.testing.expectEqual(task_id, value.creationSnapshot().task_id.?);
    try std.testing.expect(value.creationSnapshot().instance.?.java_path == null);
    try std.testing.expectError(error.MutationsDisabled, value.publishOrdinary(fixture.services(), false));
    const owners = value.ownership();
    try std.testing.expect(!owners.tickInstances(&fixture.instances, &fixture.store, true));
    value.tickOrdinary(fixture.services(), false);
    try std.testing.expectEqual(@as(usize, 0), fixture.store.snapshot().instances.len);
    value.tickOrdinary(fixture.services(), true);
    try std.testing.expect(!value.ownership().instances_publication);
    try fixture.until(&value, .complete);
    try std.testing.expectEqual(@as(usize, 1), fixture.create_count);
    try std.testing.expect(fixture.store.snapshot().instances[0].origin == null);
    try fixture.store.reconcile();
    try std.testing.expect(fixture.store.snapshot().instances[0].java_path == null);
    try std.testing.expect(!fixture.leased and !fixture.registry.hasActive());
}

test "ordinary Fabric and Quilt creation uses registered Java 21 without an installer download" {
    const ProfileFixture = struct {
        const base_json = "{\"id\":\"base\",\"mainClass\":\"Main\",\"javaVersion\":{\"component\":\"java-runtime-delta\",\"majorVersion\":21},\"downloads\":{\"client\":{\"url\":\"https://piston-data.mojang.com/v1/objects/a9993e364706816aba3e25717850c26c9cd0d89d/client.jar\",\"sha1\":\"a9993e364706816aba3e25717850c26c9cd0d89d\",\"size\":3}}}";
        const profile_json = "{\"id\":\"profile-loader\",\"inheritsFrom\":\"base\",\"mainClass\":\"loader.Main\",\"libraries\":[]}";
        fn get(_: ?*anyopaque, a: A, url: []const u8, _: usize, control: loaders.Control) !loaders.Response {
            try control.check();
            const content = if (std.mem.endsWith(u8, url, "/versions/loader/base"))
                "[{\"loader\":{\"version\":\"0.16.0\",\"stable\":true}}]"
            else if (std.mem.endsWith(u8, url, "/profile/json"))
                profile_json
            else
                return error.UnexpectedFixtureRequest;
            const bytes = try a.dupe(u8, content);
            errdefer a.free(bytes);
            return .{ .bytes = bytes, .final_url = try a.dupe(u8, url), .status = 200 };
        }
        fn install(raw: ?*anyopaque, a: A, io: Io, request: instances_manager.CreateRequest, control: instances_manager.Control) !instances_manager.Installed {
            try control.check();
            const fixture: *Fixture = @ptrCast(@alignCast(raw.?));
            const prepared = switch (request.metadata) {
                .loader => |value| value,
                else => return error.MissingPreparedMetadata,
            };
            const proof = prepared.owner;
            const kind: loaders.Kind = switch (request.instance.loader) {
                .fabric => .fabric,
                .quilt => .quilt,
                else => return error.InvalidLoader,
            };
            try proof.validateBinding(a, io, .{ .root = request.root, .instance_id = request.instance.id, .instance_name = request.instance.name, .generation = prepared.generation, .selection = .{ .kind = kind, .base_id = request.instance.minecraft_version, .loader_id = request.instance.loader_version.? }, .environment = try preparation.environment() });
            try std.testing.expectEqual(@as(u64, 21), proof.requirements.runtime_major);
            try std.testing.expectEqual(@as(u64, 0), proof.requirements.installer_major);
            try std.testing.expect(request.installer_java == null);
            try std.testing.expect(request.instance.java_path == null);
            fixture.create_count += 1;
            try fixture.tmp.dir.createDirPath(io, ".minecraft/versions/Display Name");
            try fixture.tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Display Name/committed.marker", .data = "committed" });
            return instances_manager.Installed.init(a, request.instance);
        }
    };
    for ([_]config.Loader{ .fabric, .quilt }) |kind| {
        const fixture = try Fixture.init();
        defer fixture.deinit();
        fixture.metadata_bytes = ProfileFixture.base_json;
        fixture.probe_major = 21;
        fixture.row.loader = kind;
        fixture.row.loader_version = "0.16.0";
        fixture.instances.installer.?.run = ProfileFixture.install;
        try fixture.registerRuntime(21);
        try std.testing.expect(fixture.java.resolve(8) == null);
        var value = try fixture.controller();
        defer value.deinit(fixture.services());
        value.core.options.runner.transport = .{ .get = ProfileFixture.get };
        try value.startOrdinary(fixture.row, .auto, fixture.services());
        Fixture.joinPrivate(&value);
        const job = value.core.job.?;
        try std.testing.expect(job.failure == null and job.proof != null);
        // Check before advancing: an erroneous installer requirement must fail before discovery.
        try std.testing.expectEqual(@as(?u32, 21), job.runtime_major);
        try std.testing.expect(job.installer_major == null);
        try fixture.until(&value, .awaiting_publication);
        try std.testing.expectEqual(@as(usize, 1), fixture.probe_count);
        try std.testing.expectEqual(@as(usize, 1), fixture.create_count);
        try std.testing.expect(fixture.download.active == null and value.core.download_token == null);
        try std.testing.expect(!value.core.discovered);
        try value.publishOrdinary(fixture.services(), true);
        try fixture.until(&value, .complete);
        try fixture.store.reconcile();
        try std.testing.expect(fixture.store.snapshot().instances[0].java_path == null);
        try std.testing.expect(!fixture.leased and !fixture.registry.hasActive());
    }
}

