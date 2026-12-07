//! Worker-only offline instance transactions: inspect, rename, and remove.
//! Caller owns the stable-ID lease through config publication; no config writes here.
const std = @import("std");
const atomic_store = @import("atomic_store.zig");
const inst_receipt = @import("instance_receipt.zig");
const namespace = @import("instance_namespace.zig");
const config = @import("config.zig");
const tree = @import("worlds_tree.zig");
const worlds = @import("worlds.zig");
const safe = @import("install/safe_fs.zig");
const loader = @import("minecraft/metadata_loader.zig");
const metadata = @import("minecraft/metadata/version.zig");
const A = std.mem.Allocator;
const Dir = std.Io.Dir;
const Stat = std.Io.File.Stat;

const readMetadata = inst_receipt.readMetadata;
const ClientProof = inst_receipt.ClientProof;
const Identity = inst_receipt.Identity;
const parseReceipt = inst_receipt.parseReceipt;
const receiptIdentity = inst_receipt.receiptIdentity;

pub const max_install_receipt_bytes = inst_receipt.max_install_receipt_bytes;
pub const parseInstallReceipt = inst_receipt.parseInstallReceipt;

pub const Operation = enum { inspected, renamed, deleted };

/// Borrowed only while its owned, authenticated preparation remains alive.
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

    pub fn releasePublicationProof(self: *Result) void {
        _ = self;
    }

    pub fn recheckPublication(self: *const Result, root: []const u8) !void {
        _ = self;
        _ = root;
    }

    pub fn deinit(self: *Result) void {
        self.arena.deinit();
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

fn inspect(a: A, io: std.Io, root: []const u8, handles: Root, instance: config.Instance, options: Options) !Identity {
    const minecraft_path = try std.fs.path.join(a, &.{ root, ".minecraft" });
    const filename = try std.fmt.allocPrint(a, "{s}.json", .{instance.name});
    const metadata_path = try std.fs.path.join(a, &.{ minecraft_path, "versions", instance.name, filename });
    var loaded = try loader.loadInstalled(a, io, .{ .root = minecraft_path, .version_id = instance.name, .metadata_path = metadata_path, .cancel = options.cancel });
    defer loaded.deinit();
    var identity: Identity = .{ .minecraft_version = "", .loader = .vanilla, .loader_version = null };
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
    if (identity.receipt) |rec| if (rec.vanilla and identity.loader != .vanilla) return error.InstallReceiptMismatch;
    return identity;
}

fn canonicalVanilla(a: A, io: std.Io, root: []const u8, source: Dir, instance: config.Instance, identity: Identity, proof: TrustedVanilla) !ClientProof {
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
    const bytes = try readMetadata(a, io, source, filename);
    if (!std.mem.eql(u8, bytes, prepared.sources[0].bytes)) return error.PreparedMetadataChanged;
    for (version.downloads) |download| {
        if (!std.mem.eql(u8, download.name, "client")) continue;
        return .{ .id = instance.name, .sha1 = download.download.sha1 orelse return error.MissingClientHash, .size = download.download.size orelse return error.MissingClientSize };
    }
    return error.MissingClientDownload;
}

/// Proves local base/loader identity and the resolved client JAR.
pub fn inspectInstalled(a: A, io: std.Io, root: []const u8, instance: config.Instance, options: Options) !Result {
    return inspectExisting(a, io, root, instance, options);
}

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
    defer if (options.namespace_token == null) token.release();
    try recheckNamespace(token, options);
    try check(io, instance, options);

    var result: Result = .{ .arena = .init(a), .operation = .inspected, .instance = undefined };
    errdefer result.deinit();
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    const ar = scratch.allocator();
    const output = result.arena.allocator();
    result.instance = try owned(output, instance);

    const handles = try Root.open(io, root);
    defer handles.close(io);
    const source = try tree.child(io, handles.versions, instance.name, false);
    defer source.close(io);

    const identity = try inspect(ar, io, root, handles, instance, options);
    var client = identity.client;
    if (identity.ambiguous_flattened) {
        const proof = options.trusted_vanilla orelse return error.MissingInstallReceipt;
        client = try canonicalVanilla(ar, io, root, source, instance, identity, proof);
        result.local_client_verified = true;
    }
    result.instance.minecraft_version = try output.dupe(u8, identity.minecraft_version);
    result.instance.loader = identity.loader;
    result.instance.loader_version = if (identity.loader_version) |version| try output.dupe(u8, version) else null;
    try verifyClient(io, handles, client orelse return error.MissingClientDownload, options);

    try lease.recheck(lease.context, instance.id);
    try recheckNamespace(token, options);
    try check(io, instance, options);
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
        const stat = try versions.statFile(io, entry.name, .{ .follow_symlinks = false });
        if (stat.kind != .directory) continue;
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
    const lease = try requireScope(options);
    try validate(instance, options);
    if (!config.validId(new_name)) return error.UnsafeInstance;
    try safe.component(new_name);
    if (std.ascii.eqlIgnoreCase(instance.name, new_name)) return error.SameInstanceName;
    try lease.recheck(lease.context, instance.id);
    const token = try reserveNamespace(io, options);
    defer if (options.namespace_token == null) token.release();
    try recheckNamespace(token, options);
    try check(io, instance, options);

    var result: Result = .{ .arena = .init(a), .operation = .renamed, .instance = undefined };
    errdefer result.deinit();
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    const ar = scratch.allocator();
    const output = result.arena.allocator();
    result.instance = try owned(output, instance);
    result.original_name = result.instance.name;
    result.instance.name = try output.dupe(u8, new_name);

    const handles = try Root.open(io, root);
    defer handles.close(io);
    try collision(io, handles.versions, new_name);
    try requireUnreferencedInstance(ar, io, handles.versions, instance, options);

    {
        const source = try tree.child(io, handles.versions, instance.name, false);
        defer source.close(io);
        const identity = try inspect(ar, io, root, handles, instance, options);
        if (identity.ambiguous_flattened) return error.MissingInstallReceipt;

        const old_json = try std.fmt.allocPrint(ar, "{s}.json", .{instance.name});
        const new_json = try std.fmt.allocPrint(ar, "{s}.json", .{new_name});
        const old_jar = try std.fmt.allocPrint(ar, "{s}.jar", .{instance.name});
        const new_jar = try std.fmt.allocPrint(ar, "{s}.jar", .{new_name});
        try collision(io, source, new_json);
        try collision(io, source, new_jar);

        const original = try readMetadata(ar, io, source, old_json);
        const has_jar = blk: {
            const stat = source.statFile(io, old_jar, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => break :blk false,
                else => return err,
            };
            if (stat.kind != .file) return error.UnsafeFileType;
            break :blk true;
        };
        if (!has_jar and identity.receipt != null) return error.MissingClientJar;

        var next_document: []const u8 = original;
        var next_receipt: ?[]const u8 = null;
        if (identity.receipt) |rec| {
            var document = try std.json.parseFromSlice(std.json.Value, ar, original, .{ .allocate = .alloc_always });
            defer document.deinit();
            try document.value.object.put(document.arena.allocator(), "id", .{ .string = result.instance.name });
            next_document = try std.json.Stringify.valueAlloc(ar, document.value, .{});

            var parsed = try parseReceipt(ar, rec.bytes);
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

        try atomic_store.writeAtomic(io, source, new_json, next_document, .{ .mode = .replace, .private = false });
        try source.deleteFile(io, old_json);
        if (has_jar) try source.rename(old_jar, source, new_jar, io);
        if (next_receipt) |bytes| {
            try atomic_store.writeAtomic(io, source, identity.receipt.?.name, bytes, .{ .mode = .replace, .private = false });
        }
        try atomic_store.syncDir(io, source);
    }

    try handles.versions.rename(instance.name, handles.versions, new_name, io);
    try atomic_store.syncDir(io, handles.versions);
    try lease.recheck(lease.context, instance.id);
    try recheckNamespace(token, options);
    return result;
}

pub fn remove(a: A, io: std.Io, root: []const u8, instance: config.Instance, options: Options) !Result {
    const lease = try requireScope(options);
    try validate(instance, options);
    try lease.recheck(lease.context, instance.id);
    const token = try reserveNamespace(io, options);
    defer if (options.namespace_token == null) token.release();
    try recheckNamespace(token, options);
    try check(io, instance, options);

    var result: Result = .{ .arena = .init(a), .operation = .deleted, .instance = undefined };
    errdefer result.deinit();
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    const ar = scratch.allocator();
    result.instance = try owned(result.arena.allocator(), instance);

    const handles = Root.open(io, root) catch |err| switch (err) {
        error.FileNotFound => return result,
        else => return err,
    };
    defer handles.close(io);
    try requireUnreferencedInstance(ar, io, handles.versions, instance, options);

    try handles.versions.deleteTree(io, instance.name);
    try atomic_store.syncDir(io, handles.versions);
    try lease.recheck(lease.context, instance.id);
    try recheckNamespace(token, options);
    return result;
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

fn verifyClient(io: std.Io, handles: Root, client: ClientProof, options: Options) !void {
    if (client.sha256 == null and client.sha1 == null) return error.MissingClientHash;
    const expected_size = client.size orelse return error.MissingClientSize;
    if (expected_size > options.limits.max_file_bytes or expected_size > options.limits.max_bytes) return error.ResourceLimit;
    try safe.component(client.id);
    const dir = try tree.child(io, handles.versions, client.id, false);
    defer dir.close(io);
    var name_buffer: [512]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, "{s}.jar", .{client.id});
    const before = try dir.statFile(io, name, .{ .follow_symlinks = false });
    if (before.kind != .file) return error.UnsafeFileType;
    if (before.size != expected_size) return error.ClientSizeMismatch;
    const file = try dir.openFile(io, name, .{ .follow_symlinks = false });
    defer file.close(io);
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
}

test "instance_transactions remove deletes instance directory and blocks referenced parents" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    try tmp.dir.createDirPath(io, ".minecraft/versions/Base");
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Base/Base.json", .data = "{\"id\":\"Base\",\"mainClass\":\"net.minecraft.client.main.Main\"}" });
    try tmp.dir.createDirPath(io, ".minecraft/versions/Child");
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Child/Child.json", .data = "{\"id\":\"Child\",\"inheritsFrom\":\"Base\",\"mainClass\":\"net.minecraft.client.main.Main\"}" });

    const noop = struct {
        fn recheck(_: ?*anyopaque, _: []const u8) anyerror!void {}
    }.recheck;
    const opts: Options = .{ .lease = .{ .recheck = noop } };
    const base_inst: config.Instance = .{ .id = "base-id", .name = "Base", .minecraft_version = "1.21", .loader = .vanilla };
    const child_inst: config.Instance = .{ .id = "child-id", .name = "Child", .minecraft_version = "1.21", .loader = .vanilla };

    try std.testing.expectError(error.InstanceReferenced, remove(a, io, root, base_inst, opts));

    var removed_child = try remove(a, io, root, child_inst, opts);
    defer removed_child.deinit();
    try std.testing.expectEqual(Operation.deleted, removed_child.operation);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".minecraft/versions/Child", .{}));

    var removed_base = try remove(a, io, root, base_inst, opts);
    defer removed_base.deinit();
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".minecraft/versions/Base", .{}));
}
