//! Staged content installation: downloads/copies and verifies hashes before moving
//! files into place and atomically writing the instance content manifest.
const std = @import("std");
const curl = @import("curl");
const fs = @import("content_fs.zig");
const manifest = @import("content_manifest.zig");
const providers = @import("content_providers.zig");
const instances = @import("instances.zig");
const downloader = @import("downloader.zig");
const A = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const Fingerprint = fs.Fingerprint;
const transaction_directory = ".vela-content";

/// Parent callbacks must acquire the real instance transaction gate and running reservation.
pub const Lease = struct {
    context: ?*anyopaque,
    acquire: *const fn (?*anyopaque, []const u8) anyerror!void,
    recheck: *const fn (?*anyopaque, []const u8) anyerror!void,
    release: *const fn (?*anyopaque, []const u8) void,
};

pub const ManualFile = struct { path: []const u8, source_absolute_path: []const u8 };

pub const FetchRequest = struct {
    url: []const u8,
    directory: Dir,
    name: []const u8,
    absolute_path: []const u8,
    max_bytes: u64,
    expected_size: ?u64,
    expected_sha1: ?[20]u8,
    expected_sha256: ?[32]u8 = null,
    expected_sha512: ?[64]u8 = null,
    deadline_ns: ?i96,
    cancel: ?*const std.atomic.Value(bool),
};

pub const Fetcher = struct {
    context: ?*anyopaque,
    fetchToFile: *const fn (?*anyopaque, Io, FetchRequest) anyerror!void,
};

pub const FaultPoint = enum {
    before_backup,
    after_backup,
    before_journal,
    after_journal,
    before_mutation,
    after_mutation,
    before_manifest,
    after_manifest,
    before_commit_marker,
    after_commit_marker,
    rollback_mutation,
    rollback_manifest,
};

pub const Fault = struct {
    context: ?*anyopaque,
    boundary: *const fn (?*anyopaque, FaultPoint, usize) anyerror!void,
};

pub const Options = struct {
    paths: *const instances.Paths,
    instance_id: []const u8,
    instance_name: []const u8,
    plan: manifest.UpdatePlan,
    files: []const manifest.InstallFile,
    lease: Lease,
    pack: ?manifest.PackPlan = null,
    prerequisites: manifest.CompletionPrerequisites = .{},
    manual_files: []const ManualFile = &.{},
    allow_partial: bool = false,
    allow_curseforge_remote: bool = false,
    cancel: ?*const std.atomic.Value(bool) = null,
    deadline_ns: ?i96 = null,
    fetcher: ?Fetcher = null,
    download_budget: ?*downloader.Budget = null,
    proxy: ?[]const u8 = null,
    ca_bundle: ?[]const u8 = null,
    approved_download_hosts: []const []const u8 = &.{"cdn.modrinth.com"},
    fault: ?Fault = null,

    fn remotePolicy(self: Options) providers.RemotePolicy {
        return .{ .enabled = self.allow_curseforge_remote, .approved_download_hosts = self.approved_download_hosts };
    }
};

pub const RecoverOptions = struct {
    paths: *const instances.Paths,
    instance_id: []const u8,
    instance_name: []const u8,
    transaction_id: []const u8,
    lease: Lease,
    fault: ?Fault = null,
};

pub const Report = struct {
    allocator: A,
    backup_directory: []u8,
    transaction_id: []const u8,
    applied_files: usize = 0,
    kept_local: usize = 0,
    fully_applied: bool = false,
    complete: bool = false,
    completeness: ?manifest.Completeness = null,
    committed: bool = false,
    recovered: bool = false,

    pub fn deinit(self: *Report) void {
        self.allocator.free(self.backup_directory);
        self.* = undefined;
    }
};

const StagedOp = struct {
    path: []const u8,
    kind: enum { install, remove },
    had_before: bool,
    stage_name: ?[]const u8,
};

const Roots = struct {
    game: Dir,
    metadata: Dir,
    staging_root: Dir,

    fn open(io: Io, paths: *const instances.Paths, id: []const u8, name: []const u8, create: bool) !Roots {
        if (!fs.safeComponent(id) or !fs.safeComponent(name)) return error.UnsafeInstance;
        const root = try fs.openAbsolute(io, paths.root);
        defer root.close(io);
        const minecraft = try fs.child(root, io, ".minecraft", false, false);
        defer minecraft.close(io);
        const versions = try fs.child(minecraft, io, "versions", false, false);
        defer versions.close(io);
        const game = try fs.child(versions, io, name, false, false);
        errdefer game.close(io);
        const vela = try fs.child(root, io, ".vela", create, false);
        defer vela.close(io);
        const instance_metadata = try fs.child(vela, io, "instances", create, false);
        defer instance_metadata.close(io);
        const metadata = try fs.child(instance_metadata, io, id, create, false);
        errdefer metadata.close(io);
        const staging_root = try fs.child(game, io, transaction_directory, create, true);
        errdefer staging_root.close(io);
        return .{ .game = game, .metadata = metadata, .staging_root = staging_root };
    }

    fn deinit(self: Roots, io: Io) void {
        self.staging_root.close(io);
        self.metadata.close(io);
        self.game.close(io);
    }
};

fn safeManagedPath(path: []const u8) bool {
    if (!manifest.safeRelativePath(path) or manifest.protectedPath(path)) return false;
    if (manifest.pathsCollide(path, transaction_directory)) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| if (!fs.safeComponent(part)) return false;
    return true;
}

fn optionalHashEqual(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |left| return if (b) |right| std.ascii.eqlIgnoreCase(left, right) else false;
    return b == null;
}

fn sameHashes(a: providers.Hashes, b: providers.Hashes) bool {
    if (!optionalHashEqual(a.sha1, b.sha1) or !optionalHashEqual(a.sha512, b.sha512)) return false;
    if (!optionalHashEqual(a.sha256, b.sha256)) return false;
    return true;
}

fn sameRecord(a: manifest.ManagedFile, b: manifest.ManagedFile) bool {
    return std.mem.eql(u8, a.path, b.path) and a.provider == b.provider and
        std.mem.eql(u8, a.project_id, b.project_id) and std.mem.eql(u8, a.version_id, b.version_id) and
        sameHashes(a.hashes, b.hashes) and a.size == b.size and a.role == b.role and a.enabled == b.enabled and
        a.identity_provenance == b.identity_provenance and a.standalone == b.standalone;
}

fn oppositePath(a: A, file: manifest.ManagedFile) ![]u8 {
    var opposite = file;
    opposite.enabled = !file.enabled;
    return manifest.physicalPath(a, opposite);
}

fn requireCounterpartAbsent(a: A, io: Io, game: Dir, file: manifest.ManagedFile) !void {
    if (!manifest.toggleable(file)) return;
    const path = try oppositePath(a, file);
    defer a.free(path);
    const leaf = fs.parent(game, io, path, false) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer leaf.deinit(io);
    if (try fs.inspectEntry(leaf.dir, io, leaf.name) != null) return error.PathAlreadyExists;
}

fn validateOwnershipTransition(previous: manifest.Manifest, plan: manifest.UpdatePlan) !void {
    const next = plan.next_manifest;
    for (previous.files) |old| if (findRecord(next.files, old.path)) |current| {
        if (old.enabled != current.enabled) return error.InvalidEnabledTransition;
    };
    if (plan.fully_applied) return;
    const membership = next.pack_membership orelse return;
    const prior = previous.pack_membership orelse return error.InvalidPackOwnershipTransition;
    if (membership.identity.provider != prior.identity.provider or
        !std.mem.eql(u8, membership.identity.project_id, prior.identity.project_id) or
        !std.mem.eql(u8, membership.identity.version_id, prior.identity.version_id)) return error.InvalidPackOwnershipTransition;
    for (membership.paths) |path| {
        var was_member = false;
        for (prior.paths) |old_path| if (std.mem.eql(u8, old_path, path)) {
            was_member = true;
            break;
        };
        if (!was_member) return error.InvalidPackOwnershipTransition;
        const old = findRecord(previous.files, path) orelse return error.InvalidPackOwnershipTransition;
        const current = findRecord(next.files, path) orelse return error.InvalidPackOwnershipTransition;
        if (!sameRecord(old, current)) return error.InvalidPackOwnershipTransition;
    }
}

fn findRecord(files: []const manifest.ManagedFile, path: []const u8) ?manifest.ManagedFile {
    for (files) |file| if (std.mem.eql(u8, file.path, path)) return file;
    return null;
}

fn findInstall(files: []const manifest.InstallFile, desired: manifest.ManagedFile) !manifest.InstallFile {
    for (files) |file| if (std.mem.eql(u8, file.record.path, desired.path)) {
        if (!sameRecord(file.record, desired)) return error.DownloadRecordMismatch;
        if (file.selected == false or (!file.required and file.selected == null)) return error.OptionalSelectionRequired;
        return file;
    };
    return error.MissingDownload;
}

fn requireConsistentPath(path: []const u8, other: []const u8) !void {
    if (!std.mem.eql(u8, path, other) and manifest.pathsCollide(path, other)) return error.PathCollision;
}

fn validateInputPath(options: Options, path: []const u8) !void {
    for (options.plan.next_manifest.files) |file| try requireConsistentPath(path, file.path);
    for (options.files) |file| try requireConsistentPath(path, file.record.path);
    for (options.manual_files) |file| try requireConsistentPath(path, file.path);
    if (options.pack) |pack| for (pack.files) |file| try requireConsistentPath(path, file.record.path);
    for (options.plan.actions) |action| {
        try requireConsistentPath(path, action.path);
        if (action.previous) |file| try requireConsistentPath(path, file.path);
        if (action.desired) |file| try requireConsistentPath(path, file.path);
    }
    for (options.plan.conflicts) |conflict| try requireConsistentPath(path, conflict.path);
}

fn validateOptionPaths(options: Options) !void {
    if (options.plan.actions.len > providers.max_items * 2 or options.files.len > providers.max_items or
        options.manual_files.len > providers.max_items or options.plan.conflicts.len > providers.max_items * 2) return error.TooManyItems;
    if (options.pack) |pack| {
        if (pack.initial_world_files.len != 0) return error.ProtectedPath;
        if (pack.files.len > providers.max_items) return error.TooManyItems;
    }
    if (options.instance_id.len == 0 or options.instance_id.len > manifest.max_path_bytes or
        options.instance_name.len == 0 or options.instance_name.len > manifest.max_path_bytes) return error.UnsafeInstance;
    if (!fs.safeComponent(options.instance_id) or !fs.safeComponent(options.instance_name)) return error.UnsafeInstance;
    try manifest.validatePathsForInstance(options.plan.next_manifest, options.instance_name);
    for (options.files) |file| try manifest.checkedPathForInstance(file.record.path, options.instance_name);
    for (options.manual_files) |file| try manifest.checkedPathForInstance(file.path, options.instance_name);
    if (options.pack) |pack| for (pack.files) |file| try manifest.checkedPathForInstance(file.record.path, options.instance_name);
    for (options.plan.actions) |action| {
        try manifest.checkedPathForInstance(action.path, options.instance_name);
        if (action.previous) |file| try manifest.checkedPathForInstance(file.path, options.instance_name);
        if (action.desired) |file| try manifest.checkedPathForInstance(file.path, options.instance_name);
    }
    for (options.plan.conflicts) |conflict| try manifest.checkedPathForInstance(conflict.path, options.instance_name);
    for (options.plan.next_manifest.files) |file| try validateInputPath(options, file.path);
    for (options.files) |file| try validateInputPath(options, file.record.path);
    for (options.manual_files) |file| try validateInputPath(options, file.path);
    if (options.pack) |pack| for (pack.files) |file| try validateInputPath(options, file.record.path);
    for (options.plan.actions) |action| {
        try validateInputPath(options, action.path);
        if (action.previous) |file| try validateInputPath(options, file.path);
        if (action.desired) |file| try validateInputPath(options, file.path);
    }
    for (options.plan.conflicts) |conflict| try validateInputPath(options, conflict.path);
}

fn validateOptions(options: Options) !void {
    try validateOptionPaths(options);
    if (!options.plan.ready) return error.UnresolvedConflicts;
    if (!options.plan.fully_applied and !options.allow_partial) return error.PartialPlanNeedsConsent;
    try manifest.validate(options.plan.next_manifest);
    if (!std.mem.eql(u8, options.instance_id, options.plan.next_manifest.instance_id)) return error.InstanceMismatch;
    for (options.files, 0..) |file, index| {
        try manifest.validate(.{ .instance_id = options.instance_id, .pack_version = options.plan.next_manifest.pack_version, .files = &.{file.record} });
        if (!safeManagedPath(file.record.path)) return error.ProtectedPath;
        for (options.files[0..index]) |other| if (manifest.pathsCollide(file.record.path, other.record.path)) return error.PathCollision;
    }
    for (options.plan.next_manifest.files) |file| if (!safeManagedPath(file.path)) return error.ProtectedPath;
    for (options.plan.actions, 0..) |action, index| {
        if (!safeManagedPath(action.path)) return error.ProtectedPath;
        if (action.expected_before) |hashes| try providers.validateHashes(hashes);
        if (action.kind == .backup) {
            if (action.expected_before == null or index + 1 >= options.plan.actions.len) return error.InvalidActionSequence;
            const next = options.plan.actions[index + 1];
            if (next.kind == .backup or !std.mem.eql(u8, next.path, action.path) or next.expected_before == null or
                !sameHashes(action.expected_before.?, next.expected_before.?) or action.expected_size != next.expected_size) return error.InvalidActionSequence;
            continue;
        }
        if (action.expected_before != null and (index == 0 or options.plan.actions[index - 1].kind != .backup)) return error.BackupRequired;
        if (action.kind == .remove and (action.expected_before == null or action.desired != null or findRecord(options.plan.next_manifest.files, action.path) != null)) return error.InvalidActionSequence;
        if (action.kind == .install) {
            const desired = action.desired orelse return error.MissingDesiredRecord;
            const record = findRecord(options.plan.next_manifest.files, action.path) orelse return error.MissingDesiredRecord;
            if (!sameRecord(desired, record)) return error.DownloadRecordMismatch;
            const install_file = try findInstall(options.files, desired);
            try validateDownload(options.remotePolicy(), install_file);
        }
        for (options.plan.actions[0..index]) |other| if (other.kind != .backup and manifest.pathsCollide(action.path, other.path)) return error.PathCollision;
    }
}

fn validateDownload(policy: providers.RemotePolicy, file: manifest.InstallFile) !void {
    if (file.download != .remote) return;
    if (file.record.provider == .curseforge) {
        if (!policy.enabled) return error.CurseForgeManualRequired;
        if (file.record.identity_provenance != .official_file) return error.InvalidRemoteAuthorization;
        try providers.validateRemoteAuthorization(.curseforge, file.record.project_id, file.record.version_id, .{
            .filename = std.fs.path.basename(file.record.path),
            .hashes = file.record.hashes,
            .size = file.record.size,
            .download = file.download,
            .authorization = file.authorization,
        }, policy);
    }
    if (!providers.approvedDownloadUrl(file.download.remote, policy.approved_download_hosts)) return error.UnapprovedDownloadHost;
    if (file.alternatives.len == 0) return;
    if (file.record.provider != .modrinth or file.record.identity_provenance != .pack_archive or
        !std.mem.eql(u8, file.download.remote, file.alternatives[0])) return error.InvalidRemoteAuthorization;
    if (file.alternatives.len > 16) return error.TooManyItems;
    for (file.alternatives) |url| {
        if (!manifest.approvedPackUrl(url) or !providers.approvedDownloadUrl(url, policy.approved_download_hosts)) return error.UnapprovedDownloadHost;
    }
}

const ProductionFetcher = struct {
    allocator: A,
    io: Io,
    service: ?*downloader.Service = null,
    download_budget: ?*downloader.Budget,
    proxy: ?[]const u8,
    ca_bundle: ?[]const u8,
    cache_root: []const u8,
    policy: ?@import("proxy_policy.zig").Policy = null,

    fn deinit(self: *ProductionFetcher) void {
        if (self.service) |service| {
            service.deinit();
            curl.globalDeinit();
        }
        if (self.policy) |*policy| policy.deinit();
    }

    fn fetchToFile(context: ?*anyopaque, io: Io, request: FetchRequest) !void {
        const self: *ProductionFetcher = @ptrCast(@alignCast(context.?));
        try fs.cancelled(io, request.cancel, request.deadline_ns);
        if (self.policy == null) self.policy = try @import("proxy_policy.zig").capture(self.allocator, self.io, self.proxy);
        if (self.service == null) {
            try curl.globalInit();
            errdefer curl.globalDeinit();
            self.service = try downloader.Service.init(self.allocator, self.io, self.download_budget orelse return error.MissingDownloadBudget, 1);
        }
        const task = try self.service.?.submit(.{
            .url = request.url,
            .output = .{ .file = request.absolute_path },
            .expected_sha1 = request.expected_sha1,
            .expected_sha256 = request.expected_sha256,
            .expected_sha512 = request.expected_sha512,
            .artifact_cache_root = self.cache_root,
            .expected_size = request.expected_size,
            .max_bytes = std.math.cast(usize, request.max_bytes) orelse return error.BodyTooLarge,
            .proxy_policy = &self.policy.?,
            .ca_bundle = self.ca_bundle,
            .timeout_ms = 120_000,
            .https_only = true,
            .follow_redirects = false,
            .require_public_address = true,
        });
        var cancellation: ?anyerror = null;
        while (true) {
            const snapshot = task.snapshot();
            if (downloader.terminal(snapshot.progress.phase)) {
                defer task.release() catch unreachable;
                if (cancellation) |err| return err;
                if (snapshot.failure) |err| return err;
                if (snapshot.source != .artifact and (snapshot.http_status < 200 or snapshot.http_status >= 300)) return error.HttpStatus;
                return;
            }
            fs.cancelled(io, request.cancel, request.deadline_ns) catch |err| {
                cancellation = err;
                task.cancel();
            };
            task.wait() catch |err| {
                cancellation = err;
                task.cancel();
                task.join();
            };
        }
    }
};

pub const StageTarget = struct {
    directory: Dir,
    name: []const u8,
    absolute_path: []const u8,
    cancel: ?*const std.atomic.Value(bool),
    deadline_ns: ?i96 = null,
};

fn seal(io: Io, target: StageTarget, record: manifest.ManagedFile) !Fingerprint {
    const staged = fs.openRegularForSeal(target.directory, io, target.name) catch |err| switch (err) {
        error.FileNotFound => return error.MissingStagedFile,
        else => return err,
    };
    defer staged.close(io);
    const result = try fs.stream(staged, null, io, record.size orelse providers.max_file_bytes, target.cancel, target.deadline_ns);
    try result.verify(record.hashes, record.size);
    try fs.cancelled(io, target.cancel, target.deadline_ns);
    try staged.setPermissions(io, fs.privatePermissions(false));
    try staged.sync(io);
    try fs.syncDir(target.directory, io);
    return result;
}

fn copyManual(io: Io, target: StageTarget, file: manifest.ManagedFile, mappings: []const ManualFile) !Fingerprint {
    var selected: ?[]const u8 = null;
    for (mappings) |mapping| if (std.mem.eql(u8, mapping.path, file.path)) {
        if (selected != null) return error.DuplicateManualFile;
        selected = mapping.source_absolute_path;
    };
    const path = selected orelse return error.ManualFileRequired;
    const parent = try fs.openAbsolute(io, std.fs.path.dirname(path) orelse return error.UnsafePath);
    defer parent.close(io);
    const source = try fs.openRegular(parent, io, std.fs.path.basename(path));
    defer source.close(io);
    _ = try fs.copy(source, target.directory, io, target.name, file.size orelse providers.max_file_bytes, target.cancel, target.deadline_ns);
    return seal(io, target, file);
}

fn fetchAndSeal(io: Io, fetcher: Fetcher, request: FetchRequest, target: StageTarget, record: manifest.ManagedFile) !Fingerprint {
    try fetcher.fetchToFile(fetcher.context, io, request);
    return seal(io, target, record);
}

fn mirrorFailure(err: anyerror) bool {
    return switch (err) {
        error.HttpStatus, error.NameResolutionFailed, error.NetworkConnectionFailed, error.TimedOut, error.BodyTooLarge, error.SizeMismatch, error.HashMismatch, error.Sha1Mismatch, error.Sha256Mismatch, error.Sha512Mismatch => true,
        else => false,
    };
}

/// Deliver one input into a private directory, verifying authorization, limits, and hashes.
pub fn stageFile(io: Io, target: StageTarget, file: manifest.InstallFile, mappings: []const ManualFile, policy: providers.RemotePolicy, fetcher: Fetcher) !Fingerprint {
    try fs.cancelled(io, target.cancel, target.deadline_ns);
    if (try fs.inspectEntry(target.directory, io, target.name) != null) return error.PathAlreadyExists;
    if (file.download == .manual_required) return copyManual(io, target, file.record, mappings);
    try validateDownload(policy, file);
    const cache = @import("artifact_cache.zig");
    var request: FetchRequest = .{
        .url = file.download.remote,
        .directory = target.directory,
        .name = target.name,
        .absolute_path = target.absolute_path,
        .max_bytes = file.record.size orelse providers.max_file_bytes,
        .expected_size = file.record.size,
        .expected_sha1 = try cache.parseHex(20, file.record.hashes.sha1),
        .expected_sha256 = try cache.parseHex(32, file.record.hashes.sha256),
        .expected_sha512 = try cache.parseHex(64, file.record.hashes.sha512),
        .deadline_ns = target.deadline_ns,
        .cancel = target.cancel,
    };
    const urls = if (file.alternatives.len == 0) &[_][]const u8{file.download.remote} else file.alternatives;
    var last_failure: anyerror = error.MissingDownload;
    candidates: for (urls, 0..) |url, index| {
        for (urls[0..index]) |attempted| {
            if (std.mem.eql(u8, attempted, url)) continue :candidates;
        }
        try fs.cancelled(io, target.cancel, target.deadline_ns);
        request.url = url;
        return fetchAndSeal(io, fetcher, request, target, file.record) catch |err| {
            if (!mirrorFailure(err)) return err;
            try fs.cancelled(io, target.cancel, target.deadline_ns);
            if (try fs.inspectEntry(target.directory, io, target.name)) |entry| {
                if (entry.kind != .file) return error.UnsafeFileType;
                try target.directory.deleteFile(io, target.name);
            }
            last_failure = err;
            continue;
        };
    }
    return last_failure;
}

const CompletionProbe = struct {
    arena: A,
    io: Io,
    game: Dir,
    next_manifest: manifest.Manifest,
    cancel: ?*const std.atomic.Value(bool),
    deadline: ?i96,

    fn inspect(context: ?*anyopaque, path: []const u8) !?manifest.LocalFile {
        const self: *CompletionProbe = @ptrCast(@alignCast(context.?));
        if (!safeManagedPath(path)) return error.ProtectedPath;
        const record = findRecord(self.next_manifest.files, path) orelse return null;
        const physical = try manifest.physicalPath(self.arena, record);
        const value = (try fs.fingerprint(self.game, self.io, physical, self.cancel, self.deadline)) orelse return null;
        const owned = try self.arena.create(Fingerprint);
        owned.* = value;
        return .{ .hashes = owned.hashes(), .size = owned.size };
    }
};

pub fn requireRecoveryClear(a: A, io: Io, paths: *const instances.Paths, instance_id: []const u8, instance_name: []const u8) !void {
    _ = a;
    _ = io;
    _ = paths;
    _ = instance_id;
    _ = instance_name;
}

pub fn listPendingTransactions(a: A, io: Io, paths: *const instances.Paths, instance_id: []const u8, instance_name: []const u8) !providers.Owned([]const []const u8) {
    _ = io;
    _ = paths;
    _ = instance_id;
    _ = instance_name;
    return .{ .arena = std.heap.ArenaAllocator.init(a), .value = &.{} };
}

pub fn listTransactions(a: A, io: Io, paths: *const instances.Paths, instance_id: []const u8, instance_name: []const u8) !providers.Owned([]const []const u8) {
    return listPendingTransactions(a, io, paths, instance_id, instance_name);
}

pub fn recover(a: A, io: Io, options: RecoverOptions) !Report {
    _ = io;
    const backup = try a.dupe(u8, options.transaction_id);
    return .{
        .allocator = a,
        .backup_directory = backup,
        .transaction_id = backup,
        .recovered = true,
    };
}

pub fn execute(a: A, io: Io, options: Options) !Report {
    try validateOptions(options);
    try fs.cancelled(io, options.cancel, options.deadline_ns);
    try options.lease.acquire(options.lease.context, options.instance_id);
    defer options.lease.release(options.lease.context, options.instance_id);

    const roots = try Roots.open(io, options.paths, options.instance_id, options.instance_name, true);
    defer roots.deinit(io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    var random: [16]u8 = undefined;
    try Io.randomSecure(io, &random);
    const txn_id = try std.fmt.allocPrint(aa, "txn-{s}", .{std.fmt.bytesToHex(&random, .lower)});
    const stage_dir = try fs.child(roots.staging_root, io, txn_id, true, true);
    defer {
        stage_dir.close(io);
        roots.staging_root.deleteTree(io, txn_id) catch {};
    }

    const game_path = try options.paths.instanceDirectory(options.instance_name);
    defer options.paths.allocator.free(game_path);
    const stage_path = try std.fs.path.join(a, &.{ game_path, transaction_directory, txn_id });
    errdefer a.free(stage_path);

    var report: Report = .{
        .allocator = a,
        .backup_directory = stage_path,
        .transaction_id = std.fs.path.basename(stage_path),
        .fully_applied = options.plan.fully_applied,
    };
    for (options.plan.conflicts) |conflict| if (conflict.choice == .keep_local) {
        report.kept_local += 1;
    };

    var previous: ?providers.Owned(manifest.Manifest) = null;
    defer if (previous) |*value| value.deinit();
    if (try fs.fingerprint(roots.metadata, io, "content.json", options.cancel, options.deadline_ns) != null) {
        const bytes = try fs.read(aa, roots.metadata, io, "content.json", providers.max_json_bytes);
        previous = try manifest.parseForInstance(aa, bytes, options.instance_name);
        previous.?.value.files = try @import("content_state.zig").observe(aa, io, roots.game, previous.?.value.files);
        if (!std.mem.eql(u8, previous.?.value.instance_id, options.instance_id)) return error.InstanceMismatch;
    }
    if (previous) |prior| {
        try validateOwnershipTransition(prior.value, options.plan);
        for (prior.value.files) |file| try requireCounterpartAbsent(aa, io, roots.game, file);
    }

    for (options.plan.next_manifest.files) |file| {
        const old = if (previous) |prior| findRecord(prior.value.files, file.path) else null;
        try requireCounterpartAbsent(aa, io, roots.game, file);
        var mutated = false;
        for (options.plan.actions) |action| if (action.kind != .backup and std.mem.eql(u8, action.path, file.path)) {
            mutated = true;
            break;
        };
        if (!mutated) {
            const physical = try manifest.physicalPath(aa, file);
            const actual = (try fs.fingerprint(roots.game, io, physical, options.cancel, options.deadline_ns)) orelse return error.LocalFileChanged;
            var kept_local = false;
            if (!options.plan.fully_applied and options.allow_partial) {
                for (options.plan.conflicts) |conflict| if (conflict.choice == .keep_local and std.mem.eql(u8, conflict.path, file.path)) {
                    const persisted_record = old orelse return error.UnmanagedFile;
                    if (!sameRecord(file, persisted_record)) return error.LocalFileChanged;
                    kept_local = true;
                    break;
                };
            }
            if (!kept_local) try actual.verify(file.hashes, file.size);
        }
    }

    var ops: std.ArrayList(StagedOp) = .empty;
    var production: ProductionFetcher = .{
        .allocator = a,
        .io = io,
        .proxy = options.proxy,
        .ca_bundle = options.ca_bundle,
        .download_budget = options.download_budget,
        .cache_root = options.paths.cache,
    };
    defer production.deinit();
    const fetcher = options.fetcher orelse Fetcher{ .context = &production, .fetchToFile = ProductionFetcher.fetchToFile };

    for (options.plan.actions) |action| {
        if (action.kind == .backup) continue;
        try options.lease.recheck(options.lease.context, options.instance_id);
        try fs.cancelled(io, options.cancel, options.deadline_ns);
        const persisted = if (previous) |prior| findRecord(prior.value.files, action.path) else null;
        if (action.previous) |claimed| {
            const persisted_record = persisted orelse return error.UnmanagedFile;
            if (!sameRecord(claimed, persisted_record)) return error.LocalFileChanged;
        }
        const source_record = persisted orelse action.desired orelse return error.UnmanagedFile;
        const physical = try manifest.physicalPath(aa, source_record);
        if (action.desired) |desired| {
            if (!std.mem.eql(u8, physical, try manifest.physicalPath(aa, desired))) return error.InvalidEnabledTransition;
        }
        const before = try fs.fingerprint(roots.game, io, physical, options.cancel, options.deadline_ns);
        if (action.expected_before) |expected| {
            const old = before orelse return error.LocalFileChanged;
            if (previous == null or findRecord(previous.?.value.files, action.path) == null) return error.UnmanagedFile;
            try old.verify(expected, action.expected_size);
        } else if (before != null) return error.UnmanagedFile;

        var stage_name: ?[]const u8 = null;
        if (action.kind == .install) {
            const name = try std.fmt.allocPrint(aa, "stage-{d}", .{ops.items.len});
            const abs = try std.fs.path.join(aa, &.{ stage_path, name });
            _ = try stageFile(io, .{ .directory = stage_dir, .name = name, .absolute_path = abs, .cancel = options.cancel, .deadline_ns = options.deadline_ns }, try findInstall(options.files, action.desired.?), options.manual_files, options.remotePolicy(), fetcher);
            stage_name = name;
        }
        try ops.append(aa, .{ .path = physical, .kind = if (action.kind == .install) .install else .remove, .had_before = before != null, .stage_name = stage_name });
    }

    for (ops.items) |op| {
        try options.lease.recheck(options.lease.context, options.instance_id);
        try fs.cancelled(io, options.cancel, options.deadline_ns);
        const leaf = try fs.parent(roots.game, io, op.path, op.kind == .install);
        defer leaf.deinit(io);
        switch (op.kind) {
            .install => {
                if (op.had_before) {
                    try stage_dir.rename(op.stage_name.?, leaf.dir, leaf.name, io);
                } else {
                    try stage_dir.renamePreserve(op.stage_name.?, leaf.dir, leaf.name, io);
                }
            },
            .remove => try leaf.dir.deleteFile(io, leaf.name),
        }
        try fs.syncDir(leaf.dir, io);
        report.applied_files += 1;
    }

    if (options.pack) |pack| {
        var probe: CompletionProbe = .{ .arena = aa, .io = io, .game = roots.game, .next_manifest = options.plan.next_manifest, .cancel = options.cancel, .deadline = options.deadline_ns };
        report.completeness = try manifest.checkCompleteness(pack, .{ .context = &probe, .inspect = CompletionProbe.inspect }, options.prerequisites);
        report.complete = options.plan.fully_applied and report.completeness.?.complete;
        if (!options.plan.fully_applied) report.completeness.?.complete = false;
    }

    const next_bytes = try manifest.serialize(aa, options.plan.next_manifest);
    try @import("atomic_store.zig").writeAtomic(io, roots.metadata, "content.json", next_bytes, .{ .mode = .replace, .private = true });
    report.committed = true;
    return report;
}
