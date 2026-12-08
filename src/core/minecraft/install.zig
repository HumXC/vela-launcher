//! Synchronous installation orchestration. Run outside the UI thread.
const std = @import("std");
const dl = @import("../downloader.zig");
const network_proxy = @import("../proxy_policy.zig");
const telemetry = @import("../install/download_details.zig");
const task_registry = @import("../tasks.zig");
const m = @import("metadata/root.zig");
const planner = @import("install_plan.zig");
const native = @import("native_extract.zig");
const loader = @import("metadata_loader.zig");
const installation = @import("../install/root.zig");
const instances = @import("../instances.zig");
const namespace = @import("../instance_namespace.zig");
const fs = @import("../install/safe_fs.zig");
const A = std.mem.Allocator;
pub const Progress = installation.Progress;
pub const Config = struct {
    version_id: []const u8,
    root: []const u8 = ".minecraft",
    target: @import("layout.zig").Target,
    game_directory: ?[]const u8 = null,
    /// Stage extracted natives separately while root retains shared artifacts.
    natives_directory: ?[]const u8 = null,
    /// False prepares artifacts/aliases only; caller owns descriptor publication.
    publish_metadata: bool = true,
    /// Protects namespace name/reference scans only; it does not exclude launch.
    /// Managed callers must independently hold the stable-ID instance lease.
    /// Borrowed reservations remain owned by the caller through all cleanup.
    namespace_token: ?namespace.Token = null,
    /// Worker admission may wait for the short namespace stamp gate.
    worker_checks: bool = false,
    metadata_path: ?[]const u8 = null,
    metadata_limits: m.version.inheritance.Limits = .{},
    manifest_url: []const u8 = m.version_manifest_url,
    /// Metadata cache directory, owned by the caller and not shared by active services.
    http_cache: ?[]const u8 = null,
    /// Launcher-owned shared file cache; standalone callers default beneath root.
    artifact_cache_root: ?[]const u8 = null,
    environment: m.rules.Environment,
    proxy: ?[]const u8 = null,
    proxy_policy: ?*const network_proxy.Policy = null,
    ca_bundle: ?[]const u8 = null,
    window: usize = 16,
    cancel: ?*const std.atomic.Value(bool) = null,
    progress: ?*const fn (Progress) void = null,
    /// Borrowed until synchronous installation and downloader drain complete.
    task: ?*task_registry.Task = null,
};
pub const Installed = struct {
    version: m.Owned(m.version.Version),
    plan: m.Owned(planner.Plan),
    downloaded: usize,
    reused: usize,
    pub fn deinit(self: *Installed) void {
        self.plan.deinit();
        self.version.deinit();
        self.* = undefined;
    }
};
/// Caller owns service/curl lifetime. Only one installer may mutate a given root.
/// Returned metadata and plan own their data independently of download handles.
pub fn run(a: A, io: std.Io, service: *dl.Service, options: Config) !Installed {
    try validateConfig(options);
    var policy = if (options.proxy_policy) |value| try value.clone(a) else try network_proxy.capture(a, io, options.proxy);
    defer policy.deinit();
    var config = options;
    config.proxy_policy = &policy;
    const token = try reserveNamespace(io, config.namespace_token, config.worker_checks);
    defer if (config.namespace_token == null) token.release();
    var reserved_config = config;
    reserved_config.namespace_token = token;
    const loaded = if (config.metadata_path) |path|
        try loader.loadInstalled(a, io, .{ .root = config.root, .version_id = config.version_id, .metadata_path = path, .cancel = config.cancel, .limits = config.metadata_limits })
    else sources: {
        const manifest_bytes = try fetch(a, io, service, config, config.manifest_url, null, null);
        defer a.free(manifest_bytes);
        var manifest = try m.manifest.parseSlice(a, manifest_bytes);
        defer manifest.deinit();
        var fetch_context: FetchContext = .{ .service = service, .config = config };
        break :sources try loader.fetchSources(a, io, .{ .version_id = config.version_id, .manifest = manifest.value, .cancel = config.cancel, .limits = config.metadata_limits }, .{ .context = &fetch_context, .fetch = fetchMetadata });
    };
    return runLoaded(a, io, service, reserved_config, loaded, null);
}

/// Replays a sealed vanilla base without manifest or version metadata refetch.
pub fn runVanillaPrepared(a: A, io: std.Io, service: *dl.Service, config: Config, prepared: *const loader.PreparedVanilla, target: loader.VanillaTarget) !Installed {
    try validateConfig(config);
    const token = try reserveNamespace(io, config.namespace_token, config.worker_checks);
    defer if (config.namespace_token == null) token.release();
    var reserved_config = config;
    reserved_config.namespace_token = token;
    if (!std.mem.eql(u8, config.version_id, target.version_id) or !std.mem.eql(u8, config.target.name, target.instance_name)) return error.PreparedMetadataMismatch;
    var expected_paths = try instances.Paths.init(a, io, target.root);
    defer expected_paths.deinit();
    var actual_paths = try instances.Paths.init(a, io, config.root);
    defer actual_paths.deinit();
    if (!std.mem.eql(u8, actual_paths.root, expected_paths.minecraft)) return error.PreparedMetadataMismatch;
    var bound_target = target;
    bound_target.environment = config.environment;
    const loaded = try prepared.replayBase(a, io, bound_target, config.cancel);
    return runLoaded(a, io, service, reserved_config, loaded, null);
}

const reserveNamespace = @import("../install/namespace.zig").reserve;

pub fn validateConfig(config: Config) !void {
    if (config.window == 0 or config.window > 128) return error.InvalidWindow;
    try m.version.validateId(config.version_id);
    try config.target.validate();
    try canceled(config.cancel);
}

/// Consumes both loaded owners on every path; version and plan move to the result.
/// The optional external control shares cancellation and deadline semantics with adapters.
pub fn runLoaded(a: A, io: std.Io, service: *dl.Service, options: Config, owned_loaded: loader.Loaded, external_control: ?installation.Control) !Installed {
    var config = options;
    validateConfig(config) catch |err| {
        var failed_loaded = owned_loaded;
        failed_loaded.deinit();
        return err;
    };
    const token = reserveNamespace(io, config.namespace_token, config.worker_checks) catch |err| {
        var failed_loaded = owned_loaded;
        failed_loaded.deinit();
        return err;
    };
    // Registered first so task drain, native cleanup and every close finish first.
    defer if (config.namespace_token == null) token.release();
    var loaded = owned_loaded;
    defer loaded.sources.deinit();
    var version = loaded.version;
    errdefer version.deinit();
    var policy = if (config.proxy_policy) |value| try value.clone(a) else try network_proxy.capture(a, io, config.proxy);
    defer policy.deinit();
    config.proxy_policy = &policy;
    const control: InstallControl = .{ .cancel = config.cancel, .external = external_control };
    try control.check();
    const index = version.value.asset_index orelse return error.MissingAssetIndex;
    try component(index.id);
    const assets_bytes = try fetchBoundedControlled(a, io, service, config, index.url, index.sha1, index.size, 64 * 1024 * 1024, control);
    defer a.free(assets_bytes);
    var assets = try m.asset_index.parseSlice(a, assets_bytes);
    defer assets.deinit();
    try control.check();
    const cpu_arch = config.environment.arch;
    const client_relative_path = try config.target.clientPath(a);
    defer a.free(client_relative_path);
    var plan = try planner.build(a, version.value, assets.value, config.environment, .{ .root = config.root, .client_relative_path = client_relative_path, .natives = config.natives_directory, .instance_name = config.target.directory_name, .game_directory = config.game_directory });
    errdefer plan.deinit();
    try control.check();
    var publication_config = config;
    publication_config.namespace_token = token;
    const descriptor: ?Publication = if (config.publish_metadata) try preparePublication(a, io, publication_config, version.value, control) else null;
    defer if (descriptor) |value| {
        a.free(value.bytes);
        a.free(value.path);
    };
    for (plan.value.files) |file| if (file.kind == .asset_index) {
        try control.check();
        try fs.writeAtomic(a, io, file.path, assets_bytes, config.cancel);
        try control.check();
    };
    const artifact_root = if (config.artifact_cache_root) |path| try a.dupe(u8, path) else try std.fs.path.join(a, &.{ std.fs.path.dirname(config.root) orelse config.root, ".vela", "cache" });
    defer a.free(artifact_root);
    var downloaded: usize = 0;
    var reused: usize = 0;
    var tasks: std.ArrayList(PendingDownload) = .empty;
    var received_done: u64 = 0;
    var total_bytes_done: ?u64 = 0;
    var recent: task_registry.Details = .{};
    var download_rate: DownloadRate = .{ .io = io, .last_time = std.Io.Clock.awake.now(io).nanoseconds };
    defer tasks.deinit(a);
    // Every task handle is terminal before release, including all failure paths.
    defer if (tasks.items.len != 0) {
        for (tasks.items) |pending| pending.task.cancel();
        for (tasks.items) |pending| pending.task.join();
        reportDownloads(config.task, tasks.items, reused + downloaded, plan.value.files.len, received_done, total_bytes_done, null, &recent);
        for (tasks.items) |pending| pending.task.release() catch unreachable;
    };
    try tasks.ensureTotalCapacity(a, config.window);
    var cursor: usize = 0;
    while (cursor < plan.value.files.len or tasks.items.len != 0) {
        const completion_revision = service.completionRevision();
        try control.check();
        while (cursor < plan.value.files.len and tasks.items.len < config.window) {
            const file = plan.value.files[cursor];
            try control.check();
            try ensureParents(io, file.path);
            try control.check();
            reportChecking(config.task, tasks.items, &recent, file, reused + downloaded, plan.value.files.len, received_done, total_bytes_done, &download_rate);
            if (file.kind == .asset_index or try verifiedControlled(io, file, control)) {
                reused += 1;
                rememberFile(&recent, task_registry.File.init(file.path, file.size orelse 0, file.size, 0, .complete, null));
                reportDownloads(config.task, tasks.items, reused + downloaded, plan.value.files.len, received_done, total_bytes_done, &download_rate, &recent);
                if (config.progress) |report| report(.{ .completed = reused + downloaded, .total = plan.value.files.len, .downloaded = downloaded, .reused = reused });
                try control.check();
                cursor += 1;
                continue;
            }
            try control.check();
            const task = service.submit(.{ .url = file.url, .output = .{ .file = file.path }, .expected_sha1 = file.sha1, .expected_size = file.size, .artifact_cache_root = if (file.kind == .client) artifact_root else null, .proxy = config.proxy, .proxy_policy = config.proxy_policy, .ca_bundle = config.ca_bundle }) catch |err| {
                try control.check();
                if (err == error.QueueFull and tasks.items.len != 0) break;
                return err;
            };
            tasks.appendAssumeCapacity(.{ .task = task, .path = file.path });
            try control.check();
            cursor += 1;
        }
        reportDownloads(config.task, tasks.items, reused + downloaded, plan.value.files.len, received_done, total_bytes_done, &download_rate, &recent);
        var i: usize = 0;
        while (i < tasks.items.len) {
            try control.check();
            const task = tasks.items[i].task;
            const snapshot = task.snapshot();
            if (!dl.terminal(snapshot.progress.phase)) {
                i += 1;
                continue;
            }
            // Publish this terminal sample while the label and handle are alive.
            reportDownloads(config.task, tasks.items, reused + downloaded, plan.value.files.len, received_done, total_bytes_done, &download_rate, &recent);
            // Keep failed handles in the cleanup batch so final cancellation samples
            // cannot replace the offending file. Preserve control-error precedence.
            if (snapshot.failure != null or snapshot.progress.phase != .complete) {
                try control.check();
                if (snapshot.failure) |err| return err;
                return error.DownloadFailed;
            }
            rememberFile(&recent, telemetry.file(tasks.items[i].path, snapshot));
            if (snapshot.source != .artifact) {
                received_done +|= snapshot.progress.received;
                total_bytes_done = if (total_bytes_done) |sum| if (snapshot.progress.total) |n| sum +| n else null else null;
            }
            _ = tasks.swapRemove(i);
            try task.release();
            try control.check();
            if (snapshot.source == .artifact) reused += 1 else downloaded += 1;
            reportDownloads(config.task, tasks.items, reused + downloaded, plan.value.files.len, received_done, total_bytes_done, &download_rate, &recent);
            if (config.progress) |report| report(.{ .completed = reused + downloaded, .total = plan.value.files.len, .downloaded = downloaded, .reused = reused });
            try control.check();
        }
        if (tasks.items.len != 0) {
            try control.check();
            try service.waitForCompletion(completion_revision);
            try control.check();
        }
    }
    if (config.task) |task_owner| task_owner.report(.verifying, reused + downloaded, plan.value.files.len);
    for (plan.value.native_checks) |check| {
        try control.check();
        try native.inspectWithFamily(a, io, check.archive_path, cpu_arch, config.cancel, check.classic_family);
        try control.check();
    }
    // Shared destinations must remain one native merge transaction.
    try control.check();
    if (config.task) |task_owner| task_owner.report(.extracting, reused + downloaded, plan.value.files.len);
    try native.extractChecked(a, io, plan.value.native_extractions, cpu_arch, config.cancel);
    try control.check();
    for (plan.value.asset_materializations) |alias| {
        try control.check();
        try materializeControlled(a, io, alias, control);
        try control.check();
    }
    if (descriptor) |value| try publishMetadata(a, io, publication_config, value, control) else try control.check();
    return .{ .version = version, .plan = plan, .downloaded = downloaded, .reused = reused };
}
const PendingDownload = struct { task: *dl.Task, path: []const u8 };

/// Measured aggregate throughput across the entire artifact-download stage.
const DownloadRate = struct {
    io: std.Io,
    last_time: i96,
    last_received: u64 = 0,
    last_change: i96 = 0,
    speed: f64 = 0,

    fn update(self: *DownloadRate, now: i96, received: u64) f64 {
        const elapsed = now - self.last_time;
        const delta = received -| self.last_received;
        if (delta > 0) self.last_change = now;
        if (elapsed > 0 and (elapsed >= 100 * std.time.ns_per_ms or (self.speed == 0 and delta > 0))) {
            const measured = @as(f64, @floatFromInt(delta)) * std.time.ns_per_s / @as(f64, @floatFromInt(elapsed));
            self.speed = if (self.speed == 0) measured else 0.3 * measured + 0.7 * self.speed;
            self.last_time = now;
            self.last_received = received;
        }
        if (now - self.last_change >= std.time.ns_per_s) self.speed = 0;
        return self.speed;
    }
};
/// Bounded newest-first history. Active transfers take precedence at publication.
fn rememberFile(recent: *task_registry.Details, value: task_registry.File) void {
    var index: usize = 0;
    while (index < recent.file_count and !std.mem.eql(u8, recent.files[index].path(), value.path())) index += 1;
    const is_new = index == recent.file_count;
    index = @min(index, recent.files.len - 1);
    while (index > 0) : (index -= 1) recent.files[index] = recent.files[index - 1];
    recent.files[0] = value;
    if (is_new) recent.file_count = @min(recent.file_count + 1, recent.files.len);
}

fn reportChecking(target: ?*task_registry.Task, pending: []const PendingDownload, recent: *task_registry.Details, file: planner.File, completed: usize, total: usize, received_done: u64, total_done: ?u64, rate: *DownloadRate) void {
    if (target == null) return;
    rememberFile(recent, task_registry.File.init(file.path, 0, file.size, 0, .verifying, null));
    reportDownloads(target, pending, completed, total, received_done, total_done, rate, recent);
}

fn reportDownloads(target: ?*task_registry.Task, pending: []const PendingDownload, completed: usize, total: usize, received_done: u64, total_done: ?u64, rate: ?*DownloadRate, recent: ?*const task_registry.Details) void {
    const task = target orelse return;
    var details: task_registry.Details = .{ .stage = if (pending.len == 0) .verifying else .downloading, .completed = completed, .total = total, .received = received_done, .total_bytes = total_done };
    for (pending) |item| {
        const snapshot = item.task.snapshot();
        const value = telemetry.file(item.path, snapshot);
        if (snapshot.source != .artifact) {
            details.received +|= value.received;
            details.total_bytes = if (details.total_bytes) |sum| if (value.total) |n| sum +| n else null else null;
            details.bytes_per_second += value.bytes_per_second;
        }
        details.addFile(value);
    }
    // Completed handles contribute to received_done, so the batch rate survives
    // short-file completion and replacement instead of summing only live handles.
    if (pending.len != 0) {
        if (rate) |sample| details.bytes_per_second = sample.update(std.Io.Clock.awake.now(sample.io).nanoseconds, details.received);
    }
    if (recent) |history| for (history.files[0..history.file_count]) |entry| {
        var active = false;
        for (pending) |item| if (std.mem.eql(u8, item.path, entry.path())) {
            active = true;
            break;
        };
        if (!active) details.addFile(entry);
    };
    task.reportDetails(details);
}

const InstallControl = struct {
    cancel: fs.Cancel = null,
    external: ?installation.Control = null,
    fn check(self: InstallControl) !void {
        try canceled(self.cancel);
        if (self.external) |control| try control.check();
    }
};
fn canceled(cancel: ?*const std.atomic.Value(bool)) !void {
    if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
}
const FetchContext = struct { service: *dl.Service, config: Config };
fn fetchMetadata(context: ?*anyopaque, a: A, io: std.Io, request: loader.Request) anyerror![]u8 {
    const state: *FetchContext = @ptrCast(@alignCast(context orelse return error.MissingVersionMetadata));
    return fetchBounded(a, io, state.service, state.config, request.url, request.sha1, request.size, request.max_bytes);
}
fn fetch(a: A, io: std.Io, service: *dl.Service, config: Config, url: []const u8, sha1: ?m.Sha1, size: ?u64) ![]u8 {
    return fetchBounded(a, io, service, config, url, sha1, size, 64 * 1024 * 1024);
}
fn fetchBounded(a: A, io: std.Io, service: *dl.Service, config: Config, url: []const u8, sha1: ?m.Sha1, size: ?u64, max_bytes: usize) ![]u8 {
    return fetchBoundedControlled(a, io, service, config, url, sha1, size, max_bytes, .{ .cancel = config.cancel });
}
fn fetchBoundedControlled(a: A, io: std.Io, service: *dl.Service, config: Config, url: []const u8, sha1: ?m.Sha1, size: ?u64, max_bytes: usize, control: InstallControl) ![]u8 {
    try control.check();
    const cache_path = if (config.http_cache) |directory| blk: {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(url, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        const filename = try std.fmt.allocPrint(a, "{s}.json", .{hex});
        defer a.free(filename);
        const path = try std.fs.path.join(a, &.{ directory, filename });
        errdefer a.free(path);
        try control.check();
        try ensureParents(io, path);
        try control.check();
        break :blk path;
    } else null;
    defer if (cache_path) |path| a.free(path);
    try control.check();
    const task = try service.submit(.{ .url = url, .output = .bytes, .expected_sha1 = sha1, .expected_size = size, .max_bytes = max_bytes, .proxy = config.proxy, .proxy_policy = config.proxy_policy, .ca_bundle = config.ca_bundle, .cache_path = cache_path });
    defer {
        task.cancel();
        task.join();
        telemetry.single(config.task, .metadata, url, task.snapshot());
        task.release() catch unreachable;
    }
    try control.check();
    while (true) {
        try control.check();
        const state = task.snapshot();
        telemetry.single(config.task, .metadata, url, state);
        if (dl.terminal(state.progress.phase)) {
            if (state.failure) |err| return err;
            if (state.progress.phase != .complete) return error.DownloadFailed;
            const bytes = try a.dupe(u8, state.result.?.bytes);
            errdefer a.free(bytes);
            try control.check();
            return bytes;
        }
        try control.check();
        try task.wait();
        try control.check();
    }
}
fn component(name: []const u8) !void {
    try fs.component(name);
}
/// Reject existing symlink parents, including inside the configured root.
/// Caller must exclude concurrent hostile filesystem mutations.
fn ensureParents(io: std.Io, path: []const u8) !void {
    var parent = try fs.openParent(io, path, true);
    parent.close(io);
}
fn verified(io: std.Io, file: planner.File, cancel: ?*const std.atomic.Value(bool)) !bool {
    return verifiedControlled(io, file, .{ .cancel = cancel });
}
fn verifiedControlled(io: std.Io, file: planner.File, control: InstallControl) !bool {
    try control.check();
    const expected = file.sha1 orelse return false;
    const f = fs.openFile(io, file.path) catch |err| {
        try control.check();
        switch (err) {
            error.FileNotFound => return false,
            else => return err,
        }
    };
    defer f.close(io);
    try control.check();
    const stat = try f.stat(io);
    try control.check();
    if (stat.kind != .file) return error.NotRegularFile;
    if (file.size) |size| if (stat.size != size) return false;
    var hash = std.crypto.hash.Sha1.init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        try control.check();
        const n = try f.readPositional(io, &.{&buffer}, offset);
        try control.check();
        if (n == 0) break;
        hash.update(buffer[0..n]);
        offset += n;
    }
    var digest: m.Sha1 = undefined;
    hash.final(&digest);
    return std.mem.eql(u8, &digest, &expected);
}
fn writeAtomic(a: A, io: std.Io, path: []const u8, data: []const u8) !void {
    try fs.writeAtomic(a, io, path, data, null);
}

const Publication = struct { path: []const u8, bytes: []const u8 };
fn existingMatches(a: A, io: std.Io, path: []const u8, bytes: []const u8, cancel: fs.Cancel) !bool {
    return existingMatchesControlled(a, io, path, bytes, .{ .cancel = cancel });
}
fn existingMatchesControlled(a: A, io: std.Io, path: []const u8, bytes: []const u8, control: InstallControl) !bool {
    try control.check();
    const existing = fs.read(a, io, path, m.version.max_document_bytes, control.cancel) catch |err| {
        try control.check();
        switch (err) {
            error.FileNotFound => return false,
            else => return err,
        }
    };
    defer a.free(existing);
    try control.check();
    if (!std.mem.eql(u8, bytes, existing)) return error.InstanceMetadataCollision;
    return true;
}
fn preparePublication(a: A, io: std.Io, config: Config, version: m.version.Version, control: InstallControl) !Publication {
    const token = try reserveNamespace(io, config.namespace_token, config.worker_checks);
    defer if (config.namespace_token == null) token.release();
    try control.check();
    try config.target.validate();
    const relative = try config.target.documentPath(a);
    defer a.free(relative);
    const path = try std.fs.path.join(a, &.{ config.root, relative });
    errdefer a.free(path);
    var owned = version;
    owned.id = config.target.name;
    owned.jar = null;
    owned.inherits_from = null;
    const bytes = try @import("version_serialize.zig").serialize(a, owned);
    errdefer a.free(bytes);
    _ = try existingMatchesControlled(a, io, path, bytes, control);
    try control.check();
    return .{ .path = path, .bytes = bytes };
}
fn publishMetadata(a: A, io: std.Io, config: Config, descriptor: Publication, control: InstallControl) !void {
    const token = try reserveNamespace(io, config.namespace_token, config.worker_checks);
    defer if (config.namespace_token == null) token.release();
    try control.check();
    _ = try existingMatchesControlled(a, io, descriptor.path, descriptor.bytes, control);
    try control.check();
    // Publish only this instance; source metadata never creates parent instances.
    try fs.writeAtomic(a, io, descriptor.path, descriptor.bytes, control.cancel);
}
fn materialize(a: A, io: std.Io, alias: planner.AssetMaterialization, cancel: fs.Cancel) !void {
    return materializeControlled(a, io, alias, .{ .cancel = cancel });
}
fn materializeControlled(a: A, io: std.Io, alias: planner.AssetMaterialization, control: InstallControl) !void {
    const file: planner.File = .{ .kind = .asset, .url = "unused", .path = alias.destination, .sha1 = alias.sha1, .size = alias.size };
    if (try verifiedControlled(io, file, control)) return;
    try control.check();
    const source = try fs.openFile(io, alias.source_path);
    defer source.close(io);
    try control.check();
    const stat = try source.stat(io);
    try control.check();
    if (stat.size != alias.size) return error.AssetSizeMismatch;
    var parent = try fs.openParent(io, alias.destination, true);
    defer parent.close(io);
    try control.check();
    const name = std.fs.path.basename(alias.destination);
    const old = parent.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    try control.check();
    if (old) |info| if (info.kind != .file) return error.UnsafeDestination;
    var random: [16]u8 = undefined;
    io.random(&random);
    const temp = try std.fmt.allocPrint(a, ".asset-{s}", .{std.fmt.bytesToHex(random, .lower)});
    defer a.free(temp);
    try control.check();
    const output = try parent.createFile(io, temp, .{ .exclusive = true });
    var closed = false;
    defer if (!closed) output.close(io);
    defer parent.deleteFile(io, temp) catch {};
    try control.check();
    var hash = std.crypto.hash.Sha1.init(.{});
    var buffer: [65536]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        try control.check();
        const n = try source.readPositional(io, &.{&buffer}, offset);
        try control.check();
        if (n == 0) break;
        offset = std.math.add(u64, offset, n) catch return error.AssetSizeMismatch;
        if (offset > alias.size) return error.AssetSizeMismatch;
        hash.update(buffer[0..n]);
        try control.check();
        try output.writeStreamingAll(io, buffer[0..n]);
        try control.check();
    }
    var digest: m.Sha1 = undefined;
    hash.final(&digest);
    if (offset != alias.size) return error.AssetSizeMismatch;
    if (!std.mem.eql(u8, &digest, &alias.sha1)) return error.AssetChecksumMismatch;
    try control.check();
    try output.sync(io);
    try control.check();
    output.close(io);
    closed = true;
    try control.check();
    try parent.rename(temp, parent, name, io);
    try control.check();
}

test "existing files require streamed checksum and size verification" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const path = try std.fmt.allocPrint(a, "{s}/nested/object", .{buf[0..n]});
    defer a.free(path);
    const body = "verified game bytes";
    try writeAtomic(a, io, path, body);
    var sha: m.Sha1 = undefined;
    std.crypto.hash.Sha1.hash(body, &sha, .{});
    var file: planner.File = .{ .kind = .asset, .path = path, .url = "unused", .size = body.len, .sha1 = sha };
    try std.testing.expect(try verified(io, file, null));
    file.size = body.len + 1;
    try std.testing.expect(!try verified(io, file, null));
    file.size = body.len;
    try writeAtomic(a, io, path, "corrupted game byte");
    try std.testing.expect(!try verified(io, file, null));
    file.sha1 = null;
    try std.testing.expect(!try verified(io, file, null));
    var cancel = std.atomic.Value(bool).init(true);
    file.sha1 = sha;
    file.size = null;
    try std.testing.expectError(error.Canceled, verified(io, file, &cancel));
}

test "installation metadata IDs cannot escape their directory" {
    for ([_][]const u8{ "../evil", "/abs", "a/b", "C:bad", "..", "" }) |id|
        try std.testing.expectError(error.UnsafePath, component(id));
    try std.testing.expectError(error.UnsafePath, component(&.{ 'a', 92, 'b' }));
    try component("1.21.1");
}

test {
    _ = native;
    _ = loader;
    _ = fs;
    // Loader preflight shares this executor and must honor the same source boundary.
    _ = @import("../loaders/install.zig");
}

test "executor invalid window fails before metadata IO" {
    var service: dl.Service = undefined;
    try std.testing.expectError(error.InvalidWindow, run(std.testing.allocator, std.testing.io, &service, .{ .target = .{ .directory_name = "Pack", .name = "Pack" }, .version_id = "fixture", .environment = .{ .os_name = "linux", .arch = "x86_64" }, .window = 0 }));
}

test "explicit metadata documents stay local without manifest transport or source fallback" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "provided.json" });
    defer a.free(path);
    var service: dl.Service = undefined;
    const config: Config = .{ .target = .{ .directory_name = "CLI Instance", .name = "CLI Instance" }, .version_id = "CLI Instance", .root = root, .metadata_path = path, .environment = .{ .os_name = "linux", .arch = "x86_64" } };
    try std.testing.expectError(error.MissingVersionMetadata, run(a, io, &service, config));
    try fs.writeAtomic(a, io, path, "{\"id\":\"custom\",\"inheritsFrom\":\"missing-parent\"}", null);
    try std.testing.expectError(error.MissingVersionMetadata, run(a, io, &service, config));
    try fs.writeAtomic(a, io, path, "{\"id\":\"custom\"}", null);
    try std.testing.expectError(error.MissingClientDownload, run(a, io, &service, config));
}

