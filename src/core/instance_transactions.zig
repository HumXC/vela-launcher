//! Worker-only offline instance transactions. Caller owns the stable-ID lease through
//! config publication and confirms rename/delete before invocation. No config writes.
//! Rename journals recover against durable config; deletion permanently erases files.
const std = @import("std");
const builtin = @import("builtin");
const content_fs = @import("content_fs.zig");
pub const deletion = @import("instance_delete.zig");
const namespace = @import("instance_namespace.zig");
const config = @import("config.zig");
const instances = @import("instances.zig");
const tree = @import("worlds_tree.zig");
const worlds = @import("worlds.zig");
const safe = @import("install/safe_fs.zig");
const loader = @import("minecraft/metadata_loader.zig");
const metadata = @import("minecraft/metadata/version.zig");
const A = std.mem.Allocator;
const Dir = std.Io.Dir;
const Stat = std.Io.File.Stat;

fn windowsReadOnlyPermissions(before: std.Io.File.Permissions) std.Io.File.Permissions {
    // Zig 0.16 setReadOnly references a missing flat Windows constant.
    var attributes = before.toAttributes();
    attributes.READONLY = true;
    attributes.NORMAL = false;
    return @fromBackingInt(@intCast(@as(std.os.windows.DWORD, @bitCast(attributes))));
}

pub const Operation = enum { inspected, renamed, deleted };
/// Borrowed only while its owned, authenticated preparation remains alive.
/// This proof authenticates inspection; it does not authorize rewriting an instance.
pub const TrustedVanilla = struct {
    prepared: *const loader.PreparedVanilla,
    generation: u64,
    environment: @import("minecraft/metadata/root.zig").rules.Environment,
};
pub const Options = struct {
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Static running IDs add a veto; dynamic callbacks are unsupported.
    guard: worlds.Guard = .{},
    limits: tree.Limits = .{},
    trusted_vanilla: ?TrustedVanilla = null,
    lease: ?LeaseCheck = null,
    namespace_token: ?namespace.Token = null,
    worker_checks: bool = false,
};
/// Adapter for a caller-owned stable-ID mutation lease; never releases that lease.
/// Recheck runs outside the shared gate and may acquire it internally.
pub const LeaseCheck = struct {
    context: ?*anyopaque = null,
    recheck: *const fn (?*anyopaque, []const u8) anyerror!void,
};
pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    operation: Operation,
    instance: config.Instance,
    recovery_directory: ?[]const u8 = null,
    original_name: ?[]const u8 = null,
    durability_uncertain: bool = false,
    /// Official metadata pin and actual local client hash/size, not full readiness.
    local_client_verified: bool = false,
    publication_proof: ?PublicationProof = null,
    rename_proof: ?RenameProof = null,
    deletion_proof: ?DeletionProof = null,
    /// Direct inspection transfers ownership while its returned proof keeps files open.
    owned_ns: ?namespace.Token = null,

    /// Release held evidence after publication while preserving owned instance strings.
    pub fn releasePublicationProof(self: *Result) void {
        if (self.rename_proof) |proof| proof.close();
        self.rename_proof = null;
        if (self.publication_proof) |proof| proof.close();
        self.publication_proof = null;
        if (self.deletion_proof) |proof| proof.close();
        self.deletion_proof = null;
        if (self.owned_ns) |token| token.release();
        self.owned_ns = null;
    }

    /// Caller holds the stable-ID lease and namespace reservation. No content rehash.
    pub fn recheckPublication(self: *const Result, root: []const u8) !void {
        if (self.operation == .renamed) {
            const proof = self.rename_proof orelse return error.InvalidCompletedPublication;
            try proof.recheck(root);
            return;
        }
        if (self.operation == .deleted) {
            const proof = self.deletion_proof orelse return error.InvalidCompletedPublication;
            try proof.recheck(root, self.instance.name);
            // The config may forget the row only after the directory removal is durable.
            try tree.syncDir(proof.io, proof.root.versions);
            return;
        }
        if (!self.local_client_verified) return;
        const proof = self.publication_proof orelse return error.InvalidCompletedPublication;
        try proof.recheck(root, self.instance.name);
    }

    pub fn deinit(self: *Result) void {
        const token = self.owned_ns;
        self.owned_ns = null;
        self.releasePublicationProof();
        self.arena.deinit();
        if (token) |held| held.release();
        self.* = undefined;
    }
};

fn check(io: std.Io, instance: config.Instance, options: Options) !void {
    try io.checkCancel();
    try safe.canceled(options.cancel);
    {
        try worlds.transaction_gate.lock(io);
        defer worlds.transaction_gate.unlock(io);
        for (options.guard.running_ids) |id| if (std.mem.eql(u8, id, instance.id)) return error.InstanceRunning;
    }
    try safe.canceled(options.cancel);
}
fn requireScope(options: Options) !LeaseCheck {
    const lease = options.lease orelse return error.MissingStableScope;
    if (options.guard.is_running != null) return error.UnsupportedInstanceGuard;
    return lease;
}
fn recheckNamespace(token: namespace.Token, options: Options) !void {
    if (options.worker_checks) {
        try token.recheckWaiting();
    } else {
        try token.recheck();
    }
}
fn reserveNamespace(io: std.Io, options: Options) !namespace.Token {
    if (options.namespace_token) |token| {
        try recheckNamespace(token, options);
        return token;
    }
    return if (options.worker_checks) namespace.acquireWaiting(io) else namespace.acquire(io);
}
fn canceled(context: ?*anyopaque) bool {
    const flag: *const std.atomic.Value(bool) = @ptrCast(@alignCast(context.?));
    return flag.load(.acquire);
}
fn hooks(options: Options) tree.Hooks {
    return .{ .context = if (options.cancel) |flag| @constCast(flag) else null, .canceled = if (options.cancel != null) canceled else null };
}
fn validate(instance: config.Instance, options: Options) !void {
    if (!config.validId(instance.id) or !config.validId(instance.name)) return error.UnsafeInstance;
    try safe.component(instance.name);
    if (options.limits.max_files == 0 or options.limits.max_files > 100_000 or
        options.limits.max_bytes == 0 or options.limits.max_bytes > 32 * 1024 * 1024 * 1024 or
        options.limits.max_file_bytes == 0 or options.limits.max_file_bytes > 4 * 1024 * 1024 * 1024 or
        options.limits.max_depth == 0 or options.limits.max_depth > 32 or
        options.limits.max_manifest_bytes == 0 or options.limits.max_manifest_bytes > 32 * 1024 * 1024) return error.InvalidLimits;
}
fn owned(a: A, instance: config.Instance) !config.Instance {
    var result = instance;
    result.id = try a.dupe(u8, instance.id);
    result.name = try a.dupe(u8, instance.name);
    result.minecraft_version = try a.dupe(u8, instance.minecraft_version);
    if (instance.loader_version) |s| result.loader_version = try a.dupe(u8, s);
    if (instance.java_path) |s| result.java_path = try a.dupe(u8, s);
    if (instance.origin) |o| result.origin = .{ .kind = o.kind, .project_id = try a.dupe(u8, o.project_id), .version_id = try a.dupe(u8, o.version_id) };
    return result;
}
pub fn directoryStat(io: std.Io, dir: Dir) !Stat {
    const stat = try dir.statFile(io, ".", .{ .follow_symlinks = false });
    if (stat.kind != .directory) return error.UnsafeFileType;
    return stat;
}
fn sameInode(x: Stat, y: Stat) !void {
    if (x.kind != y.kind or x.inode != y.inode) return error.TreeChanged;
}
const Root = struct {
    root: Dir,
    minecraft: Dir,
    versions: Dir,
    fn open(io: std.Io, path: []const u8) !Root {
        const root = try tree.openAbsolute(io, path);
        errdefer root.close(io);
        const minecraft = try tree.child(io, root, ".minecraft", false);
        errdefer minecraft.close(io);
        const versions = try tree.child(io, minecraft, "versions", false);
        return .{ .root = root, .minecraft = minecraft, .versions = versions };
    }
    fn close(self: Root, io: std.Io) void {
        self.versions.close(io);
        self.minecraft.close(io);
        self.root.close(io);
    }
    fn verify(self: Root, io: std.Io, path: []const u8) !void {
        const current = try Root.open(io, path);
        defer current.close(io);
        try sameInode(try directoryStat(io, self.root), try directoryStat(io, current.root));
        try sameInode(try directoryStat(io, self.minecraft), try directoryStat(io, current.minecraft));
        try sameInode(try directoryStat(io, self.versions), try directoryStat(io, current.versions));
    }
};
const DeletionProof = struct {
    io: std.Io,
    root: Root,
    intent_inode: deletion.Inode,

    fn close(self: DeletionProof) void {
        self.root.close(self.io);
    }

    fn recheck(self: DeletionProof, root: []const u8, name: []const u8) !void {
        try self.root.verify(self.io, root);
        _ = self.root.versions.statFile(self.io, name, .{ .follow_symlinks = false }) catch |err| {
            if (err == error.FileNotFound) return;
            return err;
        };
        return error.TreeChanged;
    }
};
fn collision(io: std.Io, dir: Dir, name: []const u8) !void {
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |entry| {
        count += 1;
        if (count > 100_000) return error.ResourceLimit;
        if (std.ascii.eqlIgnoreCase(entry.name, name)) return error.NameCollision;
    }
}

// Snapshot hashing is reused, but every opened file additionally rejects hardlinks.
fn audit(io: std.Io, dir: Dir, depth: usize, count: *usize, bytes: *u64, options: Options, seal: bool) !void {
    if (depth > options.limits.max_depth) return error.ResourceLimit;
    const before = try directoryStat(io, dir);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        try hooks(options).check(io);
        try safe.component(entry.name);
        count.* += 1;
        if (count.* > options.limits.max_files) return error.ResourceLimit;
        const stat = try dir.statFile(io, entry.name, .{ .follow_symlinks = false });
        switch (stat.kind) {
            .directory => {
                const child = try tree.child(io, dir, entry.name, false);
                defer child.close(io);
                try sameInode(stat, try directoryStat(io, child));
                try audit(io, child, depth + 1, count, bytes, options, seal);
            },
            .file => {
                if (stat.nlink != 1) return error.HardLinkAlias;
                if (stat.size > options.limits.max_file_bytes or stat.size > options.limits.max_bytes -| bytes.*) return error.ResourceLimit;
                bytes.* += stat.size;
                const file = try dir.openFile(io, entry.name, .{
                    .follow_symlinks = false,
                    .mode = if (builtin.os.tag == .windows and seal) .read_write else .read_only,
                });
                defer file.close(io);
                const opened = try file.stat(io);
                try sameInode(stat, opened);
                if (opened.nlink != 1 or opened.size != stat.size) return error.TreeChanged;
                if (seal) {
                    try file.setPermissions(io, if (builtin.os.tag == .windows)
                        windowsReadOnlyPermissions(opened.permissions)
                    else
                        .fromMode(0o400));
                    try file.sync(io);
                }
                const after = try dir.statFile(io, entry.name, .{ .follow_symlinks = false });
                try sameInode(opened, after);
                if (after.nlink != 1) return error.HardLinkAlias;
            },
            else => return error.UnsafeFileType,
        }
    }
    const after = try directoryStat(io, dir);
    try sameInode(before, after);
    if (before.mtime.nanoseconds != after.mtime.nanoseconds) return error.TreeChanged;
    if (seal) {
        // Windows default directory attributes do not provide a POSIX access-mode seal.
        if (builtin.os.tag != .windows) try dir.setPermissions(io, .fromMode(0o500));
        try tree.syncDir(io, dir);
    }
}
fn auditTree(io: std.Io, dir: Dir, options: Options, seal: bool) !void {
    var count: usize = 0;
    var bytes: u64 = 0;
    try audit(io, dir, 0, &count, &bytes, options, seal);
}
fn verified(a: A, io: std.Io, dir: Dir, expected: tree.Snapshot, options: Options) !void {
    try auditTree(io, dir, options, false);
    var actual = try tree.snapshot(a, io, dir, null, options.limits, hooks(options));
    defer actual.deinit();
    if (!tree.equal(expected, actual)) return error.IntegrityMismatch;
}
const inst_receipt = @import("instance_receipt.zig");
const readMetadata = inst_receipt.readMetadata;
const readDocument = inst_receipt.readDocument;
const ClientProof = inst_receipt.ClientProof;
const Receipt = inst_receipt.Receipt;
const Identity = inst_receipt.Identity;
pub const max_install_receipt_bytes = inst_receipt.max_install_receipt_bytes;
const parseReceipt = inst_receipt.parseReceipt;
pub const parseInstallReceipt = inst_receipt.parseInstallReceipt;
const receiptIdentity = inst_receipt.receiptIdentity;

fn inspect(a: A, io: std.Io, root: []const u8, handles: Root, instance: config.Instance, options: Options) !Identity {
    const minecraft_path = try std.fs.path.join(a, &.{ root, ".minecraft" });
    const filename = try std.fmt.allocPrint(a, "{s}.json", .{instance.name});
    const metadata_path = try std.fs.path.join(a, &.{ minecraft_path, "versions", instance.name, filename });
    var loaded = try loader.loadInstalled(a, io, .{ .root = minecraft_path, .version_id = instance.name, .metadata_path = metadata_path, .cancel = options.cancel });
    defer loaded.deinit();
    var identity: Identity = .{ .minecraft_version = "", .loader = .vanilla, .loader_version = null };
    // Reopen every source through pinned rooted handles and compare the bytes used.
    for (loaded.sources.value, 0..) |source, index| {
        const folder = if (index == 0) instance.name else source.id;
        const dir = try tree.child(io, handles.versions, folder, false);
        defer dir.close(io);
        const name = try std.fmt.allocPrint(a, "{s}.json", .{folder});
        const bytes = try readMetadata(a, io, dir, name);
        if (!std.mem.eql(u8, bytes, source.bytes)) return error.TreeChanged;
        var parsed = try metadata.parseSlice(a, bytes);
        defer parsed.deinit();
        if (index == 0 and parsed.value.inherits_from == null) {
            if (try receiptIdentity(a, io, dir, instance, parsed.value, bytes)) |verified_identity| {
                identity = verified_identity;
            } else {
                identity.ambiguous_flattened = true;
            }
        }
    }
    if (identity.receipt == null) identity.minecraft_version = try inheritanceBase(a, loaded.sources.value);
    if (identity.minecraft_version.len == 0) return error.MissingBaseVersion;
    if (identity.receipt == null) for (loaded.version.value.downloads) |download| if (std.mem.eql(u8, download.name, "client")) {
        identity.client = .{ .id = try a.dupe(u8, loaded.version.value.jar orelse loaded.version.value.id), .sha1 = download.download.sha1, .size = download.download.size };
        break;
    };
    if (loaded.version.value.libraries) |libraries| for (libraries) |library| {
        var parts = std.mem.splitScalar(u8, library.name, ':');
        const group = parts.next() orelse continue;
        const artifact = parts.next() orelse continue;
        const version = parts.next() orelse continue;
        const kind: ?config.Loader = if (std.mem.eql(u8, group, "net.fabricmc") and std.mem.eql(u8, artifact, "fabric-loader")) .fabric else if (std.mem.eql(u8, group, "org.quiltmc") and std.mem.eql(u8, artifact, "quilt-loader")) .quilt else if (std.mem.eql(u8, group, "net.minecraftforge") and std.mem.eql(u8, artifact, "forge")) .forge else if (std.mem.eql(u8, group, "net.neoforged") and (std.mem.eql(u8, artifact, "neoforge") or std.mem.eql(u8, artifact, "forge"))) .neoforge else null;
        if (kind) |k| {
            if (identity.loader != .vanilla and identity.loader != k) return error.UnknownLoaderIdentity;
            identity.loader = k;
            if (identity.receipt == null) {
                identity.loader_version = try a.dupe(u8, version);
            } else if (!std.mem.eql(u8, version, identity.loader_version orelse return error.InstallReceiptMismatch)) {
                const prefixed = try std.fmt.allocPrint(a, "{s}-{s}", .{ identity.minecraft_version, identity.loader_version.? });
                if (!std.mem.eql(u8, artifact, "forge") or !std.mem.eql(u8, version, prefixed)) return error.InstallReceiptMismatch;
            }
        }
    };
    const main = loaded.version.value.main_class orelse return error.MissingMainClass;
    if (identity.loader == .vanilla and !std.mem.eql(u8, main, "net.minecraft.client.main.Main") and !std.mem.eql(u8, main, "net.minecraft.client.Minecraft") and !std.mem.eql(u8, main, "com.mojang.minecraft.MinecraftApplet")) return error.UnknownLoaderIdentity;
    if (identity.receipt) |receipt| if (receipt.vanilla and identity.loader != .vanilla) return error.InstallReceiptMismatch;
    try handles.verify(io, root);
    return identity;
}

/// Proves local base/loader identity and the resolved client JAR, not libraries/assets/Java.
pub fn inspectInstalled(a: A, io: std.Io, root: []const u8, instance: config.Instance, options: Options) !Result {
    return inspectExisting(a, io, root, instance, options);
}
/// Parent holds the stable-ID lease across this call and publication of its result.
/// Lease callbacks and all filesystem work run outside the gate.
pub fn inspectInstalledLeased(a: A, io: std.Io, root: []const u8, instance: config.Instance, options: Options, lease: LeaseCheck) !Result {
    var scoped = options;
    scoped.lease = lease;
    return inspectExisting(a, io, root, instance, scoped);
}
fn inspectExisting(a: A, io: std.Io, root: []const u8, instance: config.Instance, options: Options) !Result {
    const lease = try requireScope(options);
    try validate(instance, options);
    try lease.recheck(lease.context, instance.id);
    const token = try reserveNamespace(io, options);
    // Release last unless a returned live proof takes ownership of this token.
    var release_token = options.namespace_token == null;
    defer if (release_token) token.release();
    try recheckNamespace(token, options);
    try check(io, instance, options);
    var result = try inspectExistingBody(a, io, root, instance, options);
    errdefer result.deinit();
    try lease.recheck(lease.context, instance.id);
    try recheckNamespace(token, options);
    try check(io, instance, options);
    if (release_token and result.publication_proof != null) {
        result.owned_ns = token;
        release_token = false;
    }
    return result;
}
const HeldFile = struct {
    file: std.Io.File,
    stat: Stat,
    fn open(io: std.Io, dir: Dir, name: []const u8) !HeldFile {
        const named = try dir.statFile(io, name, .{ .follow_symlinks = false });
        if (named.kind != .file) return error.UnsafeFileType;
        if (named.nlink != 1) return error.HardLinkAlias;
        const file = try dir.openFile(io, name, .{ .follow_symlinks = false });
        errdefer file.close(io);
        const opened = try file.stat(io);
        try sameFile(named, opened);
        return .{ .file = file, .stat = opened };
    }
    fn recheck(self: HeldFile, io: std.Io, dir: Dir, name: []const u8) !void {
        try sameFile(self.stat, try self.file.stat(io));
        try sameFile(self.stat, try dir.statFile(io, name, .{ .follow_symlinks = false }));
    }
};
const HeldClient = struct {
    dir: Dir,
    file: HeldFile,
    fn close(self: HeldClient, io: std.Io) void {
        self.file.file.close(io);
        self.dir.close(io);
    }
};
const PublicationProof = struct {
    io: std.Io,
    root: Root,
    source: Dir,
    source_stat: Stat,
    metadata: HeldFile,
    client: HeldClient,
    fn close(self: PublicationProof) void {
        self.client.close(self.io);
        self.metadata.file.close(self.io);
        self.source.close(self.io);
        self.root.close(self.io);
    }
    fn recheck(self: PublicationProof, root: []const u8, name: []const u8) !void {
        try self.root.verify(self.io, root);
        const named_source = try self.root.versions.statFile(self.io, name, .{ .follow_symlinks = false });
        try sameDirectory(self.source_stat, named_source);
        try sameDirectory(self.source_stat, try directoryStat(self.io, self.source));
        try sameDirectory(self.source_stat, try directoryStat(self.io, self.client.dir));
        var buffer: [512]u8 = undefined;
        try self.metadata.recheck(self.io, self.source, try std.fmt.bufPrint(&buffer, "{s}.json", .{name}));
        try self.client.file.recheck(self.io, self.client.dir, try std.fmt.bufPrint(&buffer, "{s}.jar", .{name}));
    }
};
fn sameFile(before: Stat, after: Stat) !void {
    if (after.kind != .file) return error.UnsafeFileType;
    if (after.nlink != 1) return error.HardLinkAlias;
    try sameInode(before, after);
    if (before.size != after.size or before.mtime.nanoseconds != after.mtime.nanoseconds or before.ctime.nanoseconds != after.ctime.nanoseconds) return error.TreeChanged;
}
fn sameDirectory(before: Stat, after: Stat) !void {
    if (after.kind != .directory) return error.UnsafeFileType;
    try sameInode(before, after);
    if (before.mtime.nanoseconds != after.mtime.nanoseconds or before.ctime.nanoseconds != after.ctime.nanoseconds) return error.TreeChanged;
}
const CanonicalProof = struct { client: ClientProof, metadata: HeldFile };

fn canonicalVanilla(a: A, io: std.Io, root: []const u8, source: Dir, instance: config.Instance, identity: Identity, proof: TrustedVanilla) !CanonicalProof {
    const prepared = proof.prepared;
    try prepared.validateBinding(a, io, .{ .root = root, .instance_id = instance.id, .instance_name = instance.name, .version_id = identity.minecraft_version, .generation = proof.generation, .environment = proof.environment });
    if (identity.loader != .vanilla or identity.loader_version != null or
        !std.mem.eql(u8, identity.minecraft_version, instance.name) or prepared.sources.len != 1 or
        !std.mem.eql(u8, prepared.sources[0].id, instance.name)) return error.UntrustedCanonicalVanilla;
    const version = prepared.base.value;
    if (!std.mem.eql(u8, version.id, instance.name) or version.inherits_from != null or version.jar != null or
        !std.mem.eql(u8, version.main_class orelse return error.MissingMainClass, "net.minecraft.client.main.Main")) return error.UntrustedCanonicalVanilla;
    if (prepared.runtime_major != metadata.requiredJavaMajor(version)) return error.PreparedMetadataMismatch;
    const filename = try std.fmt.allocPrint(a, "{s}.json", .{instance.name});
    const held = try HeldFile.open(io, source, filename);
    errdefer held.file.close(io);
    if (held.stat.size != prepared.sources[0].bytes.len) return error.PreparedMetadataChanged;
    const bytes = try a.alloc(u8, @intCast(held.stat.size));
    if (try held.file.readPositionalAll(io, bytes, 0) != bytes.len) return error.TreeChanged;
    try held.recheck(io, source, filename);
    if (!std.mem.eql(u8, bytes, prepared.sources[0].bytes)) return error.PreparedMetadataChanged;
    for (version.downloads) |download| {
        if (!std.mem.eql(u8, download.name, "client")) continue;
        return .{ .client = .{ .id = instance.name, .sha1 = download.download.sha1 orelse return error.MissingClientHash, .size = download.download.size orelse return error.MissingClientSize }, .metadata = held };
    }
    return error.MissingClientDownload;
}

fn inspectExistingBody(a: A, io: std.Io, root: []const u8, instance: config.Instance, options: Options) !Result {
    var result: Result = .{ .arena = .init(a), .operation = .inspected, .instance = undefined };
    errdefer result.deinit();
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    const ar = scratch.allocator();
    const output = result.arena.allocator();
    result.instance = try owned(output, instance);
    const handles = try Root.open(io, root);
    var retained = false;
    defer if (!retained) handles.close(io);
    const source = try tree.child(io, handles.versions, instance.name, false);
    defer if (!retained) source.close(io);
    var held_metadata: ?HeldFile = null;
    defer if (held_metadata) |held| held.file.close(io);
    var held_client: ?HeldClient = null;
    defer if (held_client) |held| held.close(io);
    const before = try directoryStat(io, source);
    try auditTree(io, source, options, false);
    var snapshot = try tree.snapshot(ar, io, source, null, options.limits, hooks(options));
    defer snapshot.deinit();
    const identity = try inspect(ar, io, root, handles, instance, options);
    var client = identity.client;
    if (identity.ambiguous_flattened) {
        const proof = options.trusted_vanilla orelse return error.MissingInstallReceipt;
        const canonical = try canonicalVanilla(ar, io, root, source, instance, identity, proof);
        held_metadata = canonical.metadata;
        client = canonical.client;
    }
    result.instance.minecraft_version = try output.dupe(u8, identity.minecraft_version);
    result.instance.loader = identity.loader;
    result.instance.loader_version = if (identity.loader_version) |version| try output.dupe(u8, version) else null;
    held_client = try verifyClient(io, handles, client orelse return error.MissingClientDownload, options);
    try verified(ar, io, source, snapshot, options);
    try sameDirectory(before, try handles.versions.statFile(io, instance.name, .{ .follow_symlinks = false }));
    if (identity.ambiguous_flattened) {
        const publication: PublicationProof = .{ .io = io, .root = handles, .source = source, .source_stat = before, .metadata = held_metadata.?, .client = held_client.? };
        try publication.recheck(root, instance.name);
        result.publication_proof = publication;
        retained = true;
        held_metadata = null;
        held_client = null;
        result.local_client_verified = true;
    }
    return result;
}

fn requireUnreferencedInstance(a: A, io: std.Io, versions: Dir, instance: config.Instance, options: Options) !void {
    var it = versions.iterate();
    var count: usize = 0;
    var bytes_read: usize = 0;
    while (try it.next(io)) |entry| {
        try hooks(options).check(io);
        count += 1;
        if (count > 4096) return error.ResourceLimit;
        if (std.mem.eql(u8, entry.name, instance.name)) continue;
        // No following unknown entries just to inspect canonical dependencies.
        const stat = try versions.statFile(io, entry.name, .{ .follow_symlinks = false });
        if (stat.kind != .directory) return error.UnsafeFileType;
        try safe.component(entry.name);
        const dir = try tree.child(io, versions, entry.name, false);
        defer dir.close(io);
        const name = try std.fmt.allocPrint(a, "{s}.json", .{entry.name});
        const bytes = readMetadata(a, io, dir, name) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        bytes_read += bytes.len;
        if (bytes_read > 64 * 1024 * 1024) return error.ResourceLimit;
        var parsed = try metadata.parseSlice(a, bytes);
        defer parsed.deinit();
        if (parsed.value.inherits_from) |parent| if (std.ascii.eqlIgnoreCase(parent, instance.name)) return error.InstanceReferenced;
        if (parsed.value.jar) |jar| if (std.ascii.eqlIgnoreCase(jar, instance.name)) return error.InstanceReferenced;
    }
}
pub fn rename(a: A, io: std.Io, root: []const u8, instance: config.Instance, new_name: []const u8, options: Options) !Result {
    _ = try requireScope(options);
    if (!config.validId(new_name)) return error.UnsafeInstance;
    try safe.component(new_name);
    if (std.ascii.eqlIgnoreCase(instance.name, new_name)) return error.SameInstanceName;
    return renameInPlace(a, io, root, instance, new_name, options);
}
pub fn remove(a: A, io: std.Io, root: []const u8, instance: config.Instance, options: Options) !Result {
    return eraseInstance(a, io, root, instance, options, .fresh);
}

/// Every directory is pinned before erasure; paths used for unlink are single
/// validated components relative to those handles, never recursive string paths.
const ErasePlan = struct {
    const Directory = struct { handle: Dir, parent: ?usize, name: []const u8, stat: Stat };
    const File = struct { parent: usize, name: []const u8, stat: Stat, identity: bool };
    allocator: A,
    directories: std.ArrayList(Directory) = .empty,
    files: std.ArrayList(File) = .empty,
    entries: usize = 0,

    fn close(self: *ErasePlan, io: std.Io) void {
        // The root is borrowed from eraseInstance; descendant handles are owned.
        for (self.directories.items[1..]) |directory| directory.handle.close(io);
        self.directories.deinit(self.allocator);
        self.files.deinit(self.allocator);
    }

    fn collect(self: *ErasePlan, io: std.Io, parent: usize, depth: usize, json_name: []const u8, options: Options) anyerror!void {
        if (depth > options.limits.max_depth) return error.ResourceLimit;
        const dir = self.directories.items[parent].handle;
        var iterator = dir.iterate();
        while (try iterator.next(io)) |entry| {
            try hooks(options).check(io);
            try safe.component(entry.name);
            self.entries += 1;
            if (self.entries > options.limits.max_files) return error.ResourceLimit;
            const name = try self.allocator.dupe(u8, entry.name);
            const stat = try dir.statFile(io, name, .{ .follow_symlinks = false });
            switch (stat.kind) {
                .directory => {
                    const child = try tree.child(io, dir, name, false);
                    var retained = false;
                    defer if (!retained) child.close(io);
                    try sameInode(stat, try directoryStat(io, child));
                    const index = self.directories.items.len;
                    try self.directories.append(self.allocator, .{ .handle = child, .parent = parent, .name = name, .stat = stat });
                    retained = true;
                    try self.collect(io, index, depth + 1, json_name, options);
                },
                .file => {
                    if (stat.nlink != 1) return error.HardLinkAlias;
                    const identity = parent == 0 and (std.mem.eql(u8, name, json_name) or
                        std.mem.eql(u8, name, ".vela-instance.json") or std.mem.eql(u8, name, ".vela-loader.json"));
                    try self.files.append(self.allocator, .{ .parent = parent, .name = name, .stat = stat, .identity = identity });
                },
                else => return error.UnsafeFileType,
            }
        }
    }

    fn verifyDirectories(self: *const ErasePlan, io: std.Io, index: usize) !void {
        var current = index;
        while (self.directories.items[current].parent) |parent| {
            const directory = self.directories.items[current];
            try sameInode(directory.stat, try directoryStat(io, directory.handle));
            try sameInode(directory.stat, try self.directories.items[parent].handle.statFile(io, directory.name, .{ .follow_symlinks = false }));
            current = parent;
        }
        try sameInode(self.directories.items[0].stat, try directoryStat(io, self.directories.items[0].handle));
    }

    fn eraseFile(self: *const ErasePlan, io: std.Io, file: File) !void {
        try self.verifyDirectories(io, file.parent);
        const dir = self.directories.items[file.parent].handle;
        const current = try dir.statFile(io, file.name, .{ .follow_symlinks = false });
        try sameInode(file.stat, current);
        if (current.nlink != 1 or current.size != file.stat.size or current.mtime.nanoseconds != file.stat.mtime.nanoseconds) return error.TreeChanged;
        try dir.deleteFile(io, file.name);
    }
    fn authorization(self: *const ErasePlan) ![]const deletion.Key {
        const keys = try self.allocator.alloc(deletion.Key, self.entries);
        var i: usize = 0;
        for (self.directories.items[1..]) |dir| {
            keys[i] = deletion.key(self.directories.items[dir.parent.?].stat.inode, dir.name, dir.stat);
            i += 1;
        }
        for (self.files.items) |file| {
            keys[i] = deletion.key(self.directories.items[file.parent].stat.inode, file.name, file.stat);
            i += 1;
        }
        std.mem.sort(deletion.Key, keys, {}, deletion.less);
        return keys;
    }
};

const DeleteState = union(enum) {
    fresh,
    interrupted: deletion.Loaded,
    published: deletion.Loaded,
};

pub fn resumeDeletion(a: A, io: std.Io, root: []const u8, intent: deletion.Loaded, options: Options, configured: bool) !Result {
    const state: DeleteState = if (configured) .{ .interrupted = intent } else .{ .published = intent };
    return eraseInstance(a, io, root, intent.plan.value.instance, options, state);
}

pub fn finishDeletion(result: *const Result, root: []const u8) !void {
    const proof = result.deletion_proof orelse return error.InvalidCompletedPublication;
    try result.recheckPublication(root);
    try deletion.finish(proof.io, proof.root.root, proof.intent_inode);
}

fn eraseInstance(a: A, io: std.Io, root: []const u8, instance: config.Instance, options: Options, state: DeleteState) !Result {
    const lease = try requireScope(options);
    try validate(instance, options);
    try lease.recheck(lease.context, instance.id);
    const token = try reserveNamespace(io, options);
    defer if (options.namespace_token == null) token.release();
    try recheckNamespace(token, options);
    var result: Result = .{
        .arena = .init(a),
        .operation = .deleted,
        .instance = undefined,
        .durability_uncertain = !tree.directory_sync_supported,
    };
    errdefer result.deinit();
    result.instance = try owned(result.arena.allocator(), instance);
    result.original_name = try result.arena.allocator().dupe(u8, instance.name);
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    const ar = scratch.allocator();
    const handles = try Root.open(io, root);
    var release_handles = true;
    defer if (release_handles) handles.close(io);
    try check(io, instance, options);
    const pending_name = try rename_journal.name(ar, instance.id);
    const pending_parent: ?Dir = tree.child(io, handles.root, ".vela", false) catch |err| blk: {
        if (err == error.FileNotFound) break :blk null;
        return err;
    };
    if (pending_parent) |parent| {
        defer parent.close(io);
        if (try rename_journal.stat(io, parent, pending_name) != null) return error.RecoveryRequired;
    }
    const recovery: ?deletion.Loaded = switch (state) {
        .fresh => null,
        inline .interrupted, .published => |intent| intent,
    };
    if (recovery) |intent| {
        const plan = intent.plan.value;
        if ((try directoryStat(io, handles.root)).inode != plan.root or (try directoryStat(io, handles.minecraft)).inode != plan.minecraft or (try directoryStat(io, handles.versions)).inode != plan.versions) return error.RecoveryConflict;
        if (try rename_journal.stat(io, handles.versions, instance.name)) |named| {
            if (state == .published or named.kind != .directory or named.inode != plan.source) return error.RecoveryConflict;
        } else {
            result.deletion_proof = .{ .io = io, .root = handles, .intent_inode = intent.inode };
            release_handles = false;
            return result;
        }
    }
    const source = try tree.child(io, handles.versions, instance.name, false);
    defer source.close(io);
    const source_stat = try directoryStat(io, source);
    if (recovery) |intent| if (source_stat.inode != intent.plan.value.source) return error.RecoveryConflict;
    // Explicit deletion owns this named directory, even if installation metadata is
    // incomplete or invalid. Only actual incoming version references prevent erasure.
    try requireUnreferencedInstance(ar, io, handles.versions, instance, options);
    try auditTree(io, source, options, false);
    var snapshot = try tree.snapshot(ar, io, source, null, options.limits, hooks(options));
    defer snapshot.deinit();
    var plan: ErasePlan = .{ .allocator = ar };
    // Install the borrowed root before the cleanup scope uses directories[1..].
    try plan.directories.append(ar, .{ .handle = source, .parent = null, .name = instance.name, .stat = source_stat });
    defer plan.close(io);
    const json_name = try std.fmt.allocPrint(ar, "{s}.json", .{instance.name});
    try plan.collect(io, 0, 0, json_name, options);
    try lease.recheck(lease.context, instance.id);
    try recheckNamespace(token, options);
    try check(io, instance, options);
    try handles.verify(io, root);
    try sameInode(source_stat, try handles.versions.statFile(io, instance.name, .{ .follow_symlinks = false }));
    try verified(ar, io, source, snapshot, options);
    for (plan.directories.items, 0..) |_, index| try plan.verifyDirectories(io, index);
    try lease.recheck(lease.context, instance.id);
    try recheckNamespace(token, options);
    try check(io, instance, options);
    try requireUnreferencedInstance(ar, io, handles.versions, instance, options);

    const keys = try plan.authorization();
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    const inode = if (recovery) |intent| blk: {
        if (!deletion.covers(intent.plan.value.entries, keys)) return error.RecoveryConflict;
        break :blk intent.inode;
    } else try deletion.publish(ar, io, handles.root, .{
        .instance = instance,
        .root = (try directoryStat(io, handles.root)).inode,
        .minecraft = (try directoryStat(io, handles.minecraft)).inode,
        .versions = (try directoryStat(io, handles.versions)).inode,
        .source = source_stat.inode,
        .entries = std.mem.sliceAsBytes(keys),
    });
    result.deletion_proof = .{ .io = io, .root = handles, .intent_inode = inode };
    release_handles = false;
    for ([_]bool{ false, true }) |identity_files| {
        for (plan.files.items) |file| {
            if (file.identity != identity_files) continue;
            handles.verify(io, root) catch return error.PermanentDeletionIncomplete;
            sameInode(source_stat, handles.versions.statFile(io, instance.name, .{ .follow_symlinks = false }) catch return error.PermanentDeletionIncomplete) catch return error.PermanentDeletionIncomplete;
            plan.eraseFile(io, file) catch return error.PermanentDeletionIncomplete;
        }
        if (!identity_files) {
            var index = plan.directories.items.len;
            while (index > 1) {
                index -= 1;
                const directory = plan.directories.items[index];
                handles.verify(io, root) catch return error.PermanentDeletionIncomplete;
                sameInode(source_stat, handles.versions.statFile(io, instance.name, .{ .follow_symlinks = false }) catch return error.PermanentDeletionIncomplete) catch return error.PermanentDeletionIncomplete;
                plan.verifyDirectories(io, index) catch return error.PermanentDeletionIncomplete;
                plan.directories.items[directory.parent.?].handle.deleteDir(io, directory.name) catch return error.PermanentDeletionIncomplete;
            }
        }
    }
    handles.verify(io, root) catch return error.PermanentDeletionIncomplete;
    sameInode(source_stat, handles.versions.statFile(io, instance.name, .{ .follow_symlinks = false }) catch return error.PermanentDeletionIncomplete) catch return error.PermanentDeletionIncomplete;
    handles.versions.deleteDir(io, instance.name) catch return error.PermanentDeletionIncomplete;
    if (!namedAbsent(io, handles.versions, instance.name)) return error.PermanentDeletionIncomplete;
    tree.syncDir(io, handles.versions) catch {
        result.durability_uncertain = true;
    };
    return result;
}
const rename_journal = @import("instance_rename.zig");

const RenameProof = struct {
    io: std.Io,
    root: Root,
    plan: rename_journal.Plan,
    fn close(self: RenameProof) void {
        self.root.close(self.io);
    }
    fn recheck(self: RenameProof, root: []const u8) !void {
        try self.root.verify(self.io, root);
        try rename_journal.verifyCompleted(std.heap.page_allocator, self.io, self.root.versions, self.plan, true);
    }
};

fn renameInPlace(a: A, io: std.Io, root: []const u8, instance: config.Instance, new_name: []const u8, options: Options) !Result {
    const lease = try requireScope(options);
    try validate(instance, options);
    try lease.recheck(lease.context, instance.id);
    const token = try reserveNamespace(io, options);
    defer if (options.namespace_token == null) token.release();
    try recheckNamespace(token, options);
    try check(io, instance, options);
    var result: Result = .{ .arena = .init(a), .operation = .renamed, .instance = undefined, .durability_uncertain = !tree.directory_sync_supported };
    errdefer result.deinit();
    const ar = result.arena.allocator();
    result.instance = try owned(ar, instance);
    result.original_name = try ar.dupe(u8, instance.name);
    result.instance.name = try ar.dupe(u8, new_name);
    const handles = try Root.open(io, root);
    errdefer handles.close(io);
    try collision(io, handles.versions, new_name);
    const source = try tree.child(io, handles.versions, instance.name, false);
    defer source.close(io);
    const source_stat = try directoryStat(io, source);
    const identity = try inspect(ar, io, root, handles, instance, options);
    if (identity.ambiguous_flattened) return error.MissingInstallReceipt;
    try requireUnreferencedInstance(ar, io, handles.versions, instance, options);
    const old_json = try std.fmt.allocPrint(ar, "{s}.json", .{instance.name});
    const new_json = try std.fmt.allocPrint(ar, "{s}.json", .{new_name});
    const old_jar = try std.fmt.allocPrint(ar, "{s}.jar", .{instance.name});
    const new_jar = try std.fmt.allocPrint(ar, "{s}.jar", .{new_name});
    try collision(io, source, new_json);
    try collision(io, source, new_jar);
    const original = try readMetadata(ar, io, source, old_json);
    const jar_stat = try rename_journal.stat(io, source, old_jar);
    if (jar_stat) |s| {
        if (s.kind != .file) return error.UnsafeFileType;
        if (s.nlink != 1) return error.HardLinkAlias;
    } else if (identity.receipt != null) return error.MissingClientJar;
    // Only managed flattened descriptors change their embedded identity. Inherited
    // aliases preserve their canonical reference, just as the existing loader expects.
    var next_document: []const u8 = original;
    var next_receipt: ?[]const u8 = null;
    if (identity.receipt) |receipt| {
        var document = try std.json.parseFromSlice(std.json.Value, ar, original, .{ .allocate = .alloc_always });
        defer document.deinit();
        try document.value.object.put(document.arena.allocator(), "id", .{ .string = result.instance.name });
        next_document = try std.json.Stringify.valueAlloc(ar, document.value, .{});
        var parsed = try parseReceipt(ar, receipt.bytes);
        defer parsed.deinit();
        const pa = parsed.arena.allocator();
        try parsed.value.object.put(pa, "instance_name", .{ .string = result.instance.name });
        if (parsed.value.object.contains("client_jar")) try parsed.value.object.put(pa, "client_jar", .{ .string = new_jar });
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(next_document, &hash, .{});
        const hex = try ar.dupe(u8, &std.fmt.bytesToHex(&hash, .lower));
        try parsed.value.object.put(pa, "metadata_sha256", .{ .string = hex });
        next_receipt = try std.json.Stringify.valueAlloc(ar, parsed.value, .{});
    }
    const vela = try tree.child(io, handles.root, ".vela", true);
    defer vela.close(io);
    const journal_name = try rename_journal.name(ar, instance.id);
    if (try rename_journal.stat(io, vela, journal_name) != null) return error.RecoveryRequired;
    result.recovery_directory = try std.fs.path.join(ar, &.{ root, ".vela", journal_name });
    var plan: rename_journal.Plan = .{
        .id = result.instance.id,
        .old_name = result.original_name.?,
        .new_name = result.instance.name,
        .directory_inode = source_stat.inode,
        .jar_inode = if (jar_stat) |s| s.inode else null,
        .old_jar = old_jar,
        .new_jar = new_jar,
        .document = .{ .old_name = old_json, .new_name = new_json, .before = try rename_journal.identity(io, source, old_json, original), .after = undefined },
        .receipt = null,
    };
    if (identity.receipt) |receipt| {
        plan.receipt = .{ .old_name = receipt.name, .new_name = receipt.name, .before = try rename_journal.identity(io, source, receipt.name, receipt.bytes), .after = undefined };
    }
    var owner = try tree.StageOwner.create(io, vela, journal_name, content_fs.privatePermissions(true));
    defer owner.close(io);
    const checked = prepareRenameJournal(ar, io, root, handles, instance, options, token, &owner, &plan, next_document, next_receipt) catch |err| {
        owner.cleanup(io) catch return error.RecoveryRequired;
        return err;
    };
    defer checked.close(io);
    owner.armed = false;
    rename_journal.applyPrepared(io, handles.versions, owner.directory.?, checked, plan, true) catch return error.RecoveryRequired;
    result.rename_proof = .{ .io = io, .root = handles, .plan = plan };
    return result;
}

fn prepareRenameJournal(a: A, io: std.Io, root: []const u8, handles: Root, instance: config.Instance, options: Options, token: namespace.Token, owner: *tree.StageOwner, plan: *rename_journal.Plan, document: []const u8, receipt: ?[]const u8) !Dir {
    const journal = owner.directory.?;
    try rename_journal.write(io, journal, "new-document", document);
    plan.document.after = try rename_journal.identity(io, journal, "new-document", document);
    if (receipt) |bytes| {
        try rename_journal.write(io, journal, "new-receipt", bytes);
        plan.receipt.?.after = try rename_journal.identity(io, journal, "new-receipt", bytes);
    }
    try rename_journal.save(a, io, journal, plan.*);
    try tree.syncDir(io, owner.parent);
    try tree.syncDir(io, handles.root);
    const lease = try requireScope(options);
    try lease.recheck(lease.context, instance.id);
    try recheckNamespace(token, options);
    try check(io, instance, options);
    try handles.verify(io, root);
    try sameInode(try directoryStat(io, owner.parent), try handles.root.statFile(io, ".vela", .{ .follow_symlinks = false }));
    try owner.verify(io);
    try requireUnreferencedInstance(a, io, handles.versions, instance, options);
    try collision(io, handles.versions, plan.new_name);
    const source = try rename_journal.prepare(a, io, handles.versions, journal, plan.*);
    errdefer source.close(io);
    try lease.recheck(lease.context, instance.id);
    try recheckNamespace(token, options);
    try check(io, instance, options);
    return source;
}

/// Recover using the *durably loaded* configuration. Old name rolls back; new name
/// rolls forward. Caller holds the stable-ID lease through config publication.
/// Returns false when no journal exists. Conflicts retain evidence and block launch.
pub fn recoverRename(a: A, io: std.Io, root: []const u8, configured: config.Instance, options: Options) !bool {
    return reconcileRename(a, io, root, configured, options, false);
}
/// Call only after configuration publication is durable. Revalidates the completed
/// target before tombstoning and cleaning up the small metadata journal.
pub fn finishRename(a: A, io: std.Io, root: []const u8, configured: config.Instance, options: Options) !void {
    _ = try reconcileRename(a, io, root, configured, options, true);
}
fn reconcileRename(a: A, io: std.Io, root: []const u8, configured: config.Instance, options: Options, finish_only: bool) !bool {
    const lease = try requireScope(options);
    try validate(configured, options);
    try lease.recheck(lease.context, configured.id);
    const token = try reserveNamespace(io, options);
    defer if (options.namespace_token == null) token.release();
    try check(io, configured, options);
    const root_dir = tree.openAbsolute(io, root) catch |err| {
        if (err == error.FileNotFound) return false;
        return err;
    };
    defer root_dir.close(io);
    const vela = tree.child(io, root_dir, ".vela", false) catch |err| {
        if (err == error.FileNotFound) return false;
        return err;
    };
    defer vela.close(io);
    const journal_name = try rename_journal.name(a, configured.id);
    defer a.free(journal_name);
    const journal = tree.child(io, vela, journal_name, false) catch |err| {
        if (err == error.FileNotFound) return false;
        return err;
    };
    defer journal.close(io);
    // A pending journal with missing version roots is a conflict, not "no work".
    const handles = Root.open(io, root) catch return error.RecoveryConflict;
    defer handles.close(io);
    try sameInode(try directoryStat(io, root_dir), try directoryStat(io, handles.root));
    try lease.recheck(lease.context, configured.id);
    try recheckNamespace(token, options);
    try check(io, configured, options);
    try handles.verify(io, root);
    try sameInode(try directoryStat(io, vela), try handles.root.statFile(io, ".vela", .{ .follow_symlinks = false }));
    try sameInode(try directoryStat(io, journal), try vela.statFile(io, journal_name, .{ .follow_symlinks = false }));
    // Incomplete preparation has never touched instance data. Finished journals
    // have already committed to the durable config and can only be cleaned up.
    if (try rename_journal.stat(io, journal, "manifest.json") == null) {
        if ((try rename_journal.stat(io, journal, "old-document") != null or try rename_journal.stat(io, journal, "old-receipt") != null) and try rename_journal.stat(io, journal, "finished.json") == null) return error.RecoveryConflict;
        try rename_journal.finish(io, vela, journal, journal_name);
        return true;
    }
    var parsed = try rename_journal.load(a, io, journal, configured.id);
    defer parsed.deinit();
    const plan = parsed.value;
    const forward = std.mem.eql(u8, configured.name, plan.new_name);
    if (!forward and !std.mem.eql(u8, configured.name, plan.old_name)) return error.RecoveryConflict;
    if (finish_only and !forward) return error.RecoveryConflict;
    try lease.recheck(lease.context, configured.id);
    try recheckNamespace(token, options);
    try check(io, configured, options);
    try handles.verify(io, root);
    if (finish_only) {
        try rename_journal.verifyCompleted(a, io, handles.versions, plan, true);
        // Validate the retained originals too; never erase changed recovery evidence.
        try rename_journal.apply(a, io, handles.versions, journal, plan, true);
    } else {
        var previous = configured;
        previous.name = if (try rename_journal.stat(io, handles.versions, plan.old_name) != null) plan.old_name else plan.new_name;
        var scratch: std.heap.ArenaAllocator = .init(a);
        defer scratch.deinit();
        try requireUnreferencedInstance(scratch.allocator(), io, handles.versions, previous, options);
        try rename_journal.apply(a, io, handles.versions, journal, plan, forward);
    }
    try rename_journal.finish(io, vela, journal, journal_name);
    return true;
}
fn namedMatches(io: std.Io, dir: Dir, name: []const u8, expected: Stat) bool {
    const actual = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return false;
    sameInode(expected, actual) catch return false;
    return true;
}
fn namedAbsent(io: std.Io, dir: Dir, name: []const u8) bool {
    _ = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| return err == error.FileNotFound;
    return false;
}
fn namedDifferent(io: std.Io, dir: Dir, name: []const u8, expected: Stat) bool {
    const actual = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| return err == error.FileNotFound;
    sameInode(expected, actual) catch return true;
    return false;
}
fn inheritanceBase(a: A, sources: []const loader.Source) ![]const u8 {
    var id = sources[0].id;
    for (0..sources.len) |_| {
        const bytes = for (sources) |source| {
            if (std.mem.eql(u8, source.id, id)) break source.bytes;
        } else return error.MissingBaseVersion;
        var parsed = try metadata.parseSlice(a, bytes);
        defer parsed.deinit();
        if (parsed.value.inherits_from) |parent| {
            id = try a.dupe(u8, parent);
        } else return a.dupe(u8, parsed.value.id);
    }
    return error.MissingBaseVersion;
}
fn verifyClient(io: std.Io, handles: Root, client: ClientProof, options: Options) !HeldClient {
    if (client.sha256 == null and client.sha1 == null) return error.MissingClientHash;
    const expected_size = client.size orelse return error.MissingClientSize;
    if (expected_size > options.limits.max_file_bytes or expected_size > options.limits.max_bytes) return error.ResourceLimit;
    try safe.component(client.id);
    const dir = try tree.child(io, handles.versions, client.id, false);
    errdefer dir.close(io);
    var name_buffer: [512]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, "{s}.jar", .{client.id});
    const before = try dir.statFile(io, name, .{ .follow_symlinks = false });
    if (before.kind != .file) return error.UnsafeFileType;
    if (before.nlink != 1) return error.HardLinkAlias;
    if (before.size != expected_size) return error.ClientSizeMismatch;
    const file = try dir.openFile(io, name, .{ .follow_symlinks = false });
    errdefer file.close(io);
    const opened = try file.stat(io);
    try sameInode(before, opened);
    if (opened.nlink != 1 or opened.size != expected_size) return error.TreeChanged;
    var hash: std.crypto.hash.Sha1 = .init(.{});
    var strong_hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    var position: u64 = 0;
    while (true) {
        try hooks(options).check(io);
        const n = try file.readPositional(io, &.{&buffer}, position);
        if (n == 0) break;
        if (n > expected_size -| position) return error.ClientSizeMismatch;
        if (client.sha256 != null) strong_hash.update(buffer[0..n]) else hash.update(buffer[0..n]);
        position += n;
    }
    if (position != expected_size) return error.ClientSizeMismatch;
    if (client.sha256) |expected| {
        var actual: [32]u8 = undefined;
        strong_hash.final(&actual);
        if (!std.mem.eql(u8, &actual, &expected)) return error.ClientHashMismatch;
    } else {
        var actual: [20]u8 = undefined;
        hash.final(&actual);
        if (!std.mem.eql(u8, &actual, &client.sha1.?)) return error.ClientHashMismatch;
    }
    const after = try file.stat(io);
    if (after.nlink != 1 or after.size != opened.size or after.mtime.nanoseconds != opened.mtime.nanoseconds or after.ctime.nanoseconds != opened.ctime.nanoseconds) return error.TreeChanged;
    try sameInode(before, try dir.statFile(io, name, .{ .follow_symlinks = false }));
    try sameInode(try directoryStat(io, dir), try handles.versions.statFile(io, client.id, .{ .follow_symlinks = false }));
    const held: HeldFile = .{ .file = file, .stat = opened };
    try held.recheck(io, dir, name);
    return .{ .dir = dir, .file = held };
}


test {
    _ = @import("instance_transactions_test.zig");
}
