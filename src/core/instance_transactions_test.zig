const std = @import("std");
const builtin = @import("builtin");
const tx = @import("instance_transactions.zig");
const inst_receipt = @import("instance_receipt.zig");
const content_fs = @import("content_fs.zig");
const deletion = @import("instance_delete.zig");
const namespace = @import("instance_namespace.zig");
const config = @import("config.zig");
const instances = @import("instances.zig");
const tree = @import("worlds_tree.zig");
const worlds = @import("worlds.zig");
const safe = @import("install/safe_fs.zig");
const loader = @import("minecraft/metadata_loader.zig");
const metadata = @import("minecraft/metadata/version.zig");
const rename_journal = @import("instance_rename.zig");
const A = std.mem.Allocator;
const Dir = std.Io.Dir;
const Stat = std.Io.File.Stat;
const Operation = tx.Operation;
const TrustedVanilla = tx.TrustedVanilla;
const Options = tx.Options;
const LeaseCheck = tx.LeaseCheck;
const Result = tx.Result;
const inspectInstalled = tx.inspectInstalled;
const inspectInstalledLeased = tx.inspectInstalledLeased;
const rename = tx.rename;
const remove = tx.remove;
const resumeDeletion = tx.resumeDeletion;
const finishDeletion = tx.finishDeletion;
const recoverRename = tx.recoverRename;
const finishRename = tx.finishRename;
const max_install_receipt_bytes = tx.max_install_receipt_bytes;
const parseInstallReceipt = tx.parseInstallReceipt;
const parseReceipt = inst_receipt.parseReceipt;
const receipt_limit = inst_receipt.receipt_limit;
const directoryStat = tx.directoryStat;
const fieldText = inst_receipt.fieldText;
const ReceiptArtifact = inst_receipt.ReceiptArtifact;

const TestCall = enum { inspect_installed, rename_instance, remove_instance };
const TestCheckChain = struct {
    mutation: *@import("instance_leases.zig").Mutation,
    injected: ?LeaseCheck,
    fn recheck(context: ?*anyopaque, id: []const u8) anyerror!void {
        const self: *TestCheckChain = @ptrCast(@alignCast(context.?));
        try self.mutation.recheck(id);
        if (self.injected) |injected| try injected.recheck(injected.context, id);
    }
};
fn testScopedCall(a: A, io: std.Io, root: []const u8, instance: config.Instance, new_name: ?[]const u8, options: Options, call: TestCall) !Result {
    const leases = @import("instance_leases.zig");
    var coordinator = leases.Coordinator.init(io);
    const mutation = coordinator.mutation(0);
    try mutation.acquire(instance.id);
    defer {
        mutation.release(instance.id);
        coordinator.tick();
    }
    var scoped = options;
    var chain: TestCheckChain = .{ .mutation = mutation, .injected = options.lease };
    scoped.lease = .{ .context = &chain, .recheck = TestCheckChain.recheck };
    return switch (call) {
        .inspect_installed => inspectInstalled(a, io, root, instance, scoped),
        .rename_instance => rename(a, io, root, instance, new_name.?, scoped),
        .remove_instance => remove(a, io, root, instance, scoped),
    };
}
fn testInspectInstalled(a: A, io: std.Io, root: []const u8, instance: config.Instance, options: Options) !Result {
    return testScopedCall(a, io, root, instance, null, options, .inspect_installed);
}
fn testRename(a: A, io: std.Io, root: []const u8, instance: config.Instance, new_name: []const u8, options: Options) !Result {
    return testScopedCall(a, io, root, instance, new_name, options, .rename_instance);
}
fn testRemove(a: A, io: std.Io, root: []const u8, instance: config.Instance, options: Options) !Result {
    return testScopedCall(a, io, root, instance, null, options, .remove_instance);
}

const fixture_instance: config.Instance = .{ .id = "stable-id", .name = "Play", .minecraft_version = "placeholder", .java_path = "/fixture/java", .origin = .{ .kind = .modrinth, .project_id = "project", .version_id = "release" } };
const fixture_base = "{\"id\":\"1.21\",\"mainClass\":\"net.minecraft.client.main.Main\",\"downloads\":{\"client\":{\"url\":\"https://example.invalid/client\",\"size\":4,\"sha1\":\"1405df66cbe219b0bf6355bc3d60361a8376b6b4\"}},\"arguments\":{\"game\":[],\"jvm\":[]}}";
const fixture_alias = "{\"id\":\"Play\",\"inheritsFrom\":\"1.21\"}";
fn fixture(io: std.Io, dir: Dir) !void {
    try dir.createDirPath(io, ".minecraft/versions/1.21");
    try dir.createDirPath(io, ".minecraft/versions/Play/saves/World");
    try dir.createDirPath(io, ".minecraft/versions/Play/config");
    try dir.createDirPath(io, ".minecraft/versions/Play/extraMods");
    try dir.createDirPath(io, ".minecraft/assets");
    try dir.createDirPath(io, ".minecraft/libraries");
    try dir.writeFile(io, .{ .sub_path = ".minecraft/versions/1.21/1.21.json", .data = fixture_base });
    try dir.writeFile(io, .{ .sub_path = ".minecraft/versions/1.21/1.21.jar", .data = "base" });
    try dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Play/Play.json", .data = fixture_alias });
    try dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Play/saves/World/level.dat", .data = "world" });
    try dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Play/config/options.txt", .data = "config" });
    try dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Play/extraMods/mod.jar", .data = "mod" });
    try dir.writeFile(io, .{ .sub_path = ".minecraft/assets/shared", .data = "asset" });
    try dir.writeFile(io, .{ .sub_path = ".minecraft/libraries/shared", .data = "library" });
}
fn expectBytes(io: std.Io, dir: Dir, path: []const u8, expected: []const u8) !void {
    const data = try dir.readFileAlloc(io, path, std.testing.allocator, .limited(1024 * 1024));
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualStrings(expected, data);
}
// Fixtures undo read-only permissions solely so tmpDir.cleanup can remove them.
fn fixtureWritable(io: std.Io, dir: Dir) void {
    dir.setPermissions(io, .fromMode(0o700)) catch return;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        if (stat.kind == .directory) {
            const child = tree.child(io, dir, entry.name, false) catch continue;
            fixtureWritable(io, child);
            child.close(io);
        }
    }
}

test "instance deletion preserves committed success when final directory sync fails" {
    if (!tree.directory_sync_supported) return error.SkipZigTest;
    const SyncFailure = struct {
        root: Dir,
        failures: usize = 0,
        var active: ?*@This() = null;

        fn sync(context: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
            const self = active.?;
            const real_io = std.testing.io;
            const removed = if (self.root.statFile(real_io, ".minecraft/versions/Play", .{ .follow_symlinks = false })) |_| false else |err| err == error.FileNotFound;
            if (removed) {
                self.failures += 1;
                return error.Unexpected;
            }
            return std.testing.io.vtable.fileSync(context, file);
        }
    };
    const a = std.testing.allocator;
    const real_io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    defer fixtureWritable(real_io, tmp.dir);
    try fixture(real_io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(real_io, ".", a);
    defer a.free(root);
    var probe: SyncFailure = .{ .root = tmp.dir };
    SyncFailure.active = &probe;
    defer SyncFailure.active = null;
    var vtable = real_io.vtable.*;
    vtable.fileSync = SyncFailure.sync;
    const io: std.Io = .{ .userdata = real_io.userdata, .vtable = &vtable };
    var result = try testRemove(a, io, root, fixture_instance, .{});
    defer result.deinit();
    try std.testing.expect(probe.failures > 0);
    try std.testing.expect(result.durability_uncertain);
    try std.testing.expectEqual(Operation.deleted, result.operation);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(real_io, ".minecraft/versions/Play", .{}));
    try expectBytes(real_io, tmp.dir, ".minecraft/assets/shared", "asset");
    try std.testing.expectError(error.Unexpected, result.recheckPublication(root));
}

test "instance transaction rename preserves metadata payload shared data and recovery" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    defer fixtureWritable(io, tmp.dir);
    try fixture(io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var result = try testRename(a, io, root, fixture_instance, "New Play", .{});
    defer result.deinit();
    try std.testing.expectEqual(.renamed, result.operation);
    try std.testing.expectEqual(!tree.directory_sync_supported, result.durability_uncertain);
    try std.testing.expectEqualStrings("New Play", result.instance.name);
    try std.testing.expectEqualStrings("stable-id", result.instance.id);
    try std.testing.expectEqualStrings("Play", result.original_name.?);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".minecraft/versions/Play", .{}));
    try expectBytes(io, tmp.dir, ".minecraft/versions/New Play/New Play.json", fixture_alias);
    try expectBytes(io, tmp.dir, ".minecraft/versions/New Play/saves/World/level.dat", "world");
    try expectBytes(io, tmp.dir, ".minecraft/versions/New Play/config/options.txt", "config");
    try expectBytes(io, tmp.dir, ".minecraft/versions/New Play/extraMods/mod.jar", "mod");
    try expectBytes(io, tmp.dir, ".minecraft/versions/1.21/1.21.json", fixture_base);
    try expectBytes(io, tmp.dir, ".minecraft/assets/shared", "asset");
    try expectBytes(io, tmp.dir, ".minecraft/libraries/shared", "library");
    const recovery = try tree.openAbsolute(io, result.recovery_directory.?);
    defer recovery.close(io);
    try expectBytes(io, recovery, "old-document", fixture_alias);
    try std.testing.expectError(error.FileNotFound, recovery.access(io, "backup", .{}));
    var manifest = try rename_journal.load(a, io, recovery, fixture_instance.id);
    defer manifest.deinit();
    try std.testing.expectEqualStrings("stable-id", manifest.value.id);
    try std.testing.expectEqualStrings("Play", manifest.value.old_name);
    try std.testing.expectEqualStrings("New Play", manifest.value.new_name);
    var renamed_inspection = try testInspectInstalled(a, io, root, result.instance, .{});
    defer renamed_inspection.deinit();
    try std.testing.expectEqualStrings("1.21", renamed_inspection.instance.minecraft_version);
}

test "instance transaction permanently deletes only the owned instance tree" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    defer fixtureWritable(io, tmp.dir);
    try fixture(io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var result = try testRemove(a, io, root, fixture_instance, .{});
    defer result.deinit();
    try std.testing.expectEqual(.deleted, result.operation);
    try std.testing.expectEqual(!tree.directory_sync_supported, result.durability_uncertain);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".minecraft/versions/Play", .{}));
    try std.testing.expect(result.recovery_directory == null);
    try tmp.dir.access(io, ".vela/" ++ deletion.filename, .{});
    try expectBytes(io, tmp.dir, ".minecraft/assets/shared", "asset");
    try expectBytes(io, tmp.dir, ".minecraft/libraries/shared", "library");
    try expectBytes(io, tmp.dir, ".minecraft/versions/1.21/1.21.json", fixture_base);
}

test "instance deletion removes a version named vanilla instance without an install receipt" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try canonicalFixture(io, tmp.dir);
    try tmp.dir.createDirPath(io, ".minecraft/assets");
    try tmp.dir.createDirPath(io, ".minecraft/libraries");
    try tmp.dir.createDirPath(io, ".minecraft/versions/Other");
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/assets/shared", .data = "asset" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/libraries/shared", .data = "library" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Other/Other.json", .data = "{\"id\":\"Other\"}" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Other/Other.jar", .data = "other-client" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var result = try testRemove(a, io, root, canonical_instance, .{});
    defer result.deinit();
    try std.testing.expectEqual(.deleted, result.operation);
    try result.recheckPublication(root);
    try std.testing.expect(result.recovery_directory == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".minecraft/versions/26.3", .{}));
    try tmp.dir.access(io, ".vela/" ++ deletion.filename, .{});
    try expectBytes(io, tmp.dir, ".minecraft/assets/shared", "asset");
    try expectBytes(io, tmp.dir, ".minecraft/libraries/shared", "library");
    try expectBytes(io, tmp.dir, ".minecraft/versions/Other/Other.json", "{\"id\":\"Other\"}");
    try expectBytes(io, tmp.dir, ".minecraft/versions/Other/Other.jar", "other-client");
}

test "instance deletion allows incomplete metadata and missing or corrupt receipts" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Case = enum { missing_metadata, invalid_metadata, mismatched_metadata, missing_receipt, invalid_receipt };
    for (std.enums.values(Case)) |case| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try flattenedFixture(io, tmp.dir, .vanilla);
        switch (case) {
            .missing_metadata => try tmp.dir.deleteFile(io, ".minecraft/versions/Play/Play.json"),
            .invalid_metadata => try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Play/Play.json", .data = "{broken" }),
            .mismatched_metadata => try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Play/Play.json", .data = "{\"id\":\"Elsewhere\"}" }),
            .missing_receipt => try tmp.dir.deleteFile(io, ".minecraft/versions/Play/.vela-instance.json"),
            .invalid_receipt => try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Play/.vela-instance.json", .data = "{broken" }),
        }
        const root = try tmp.dir.realPathFileAlloc(io, ".", a);
        defer a.free(root);
        var result = try testRemove(a, io, root, fixture_instance, .{});
        defer result.deinit();
        try result.recheckPublication(root);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".minecraft/versions/Play", .{}));
        try tmp.dir.access(io, ".vela/" ++ deletion.filename, .{});
        try expectBytes(io, tmp.dir, ".minecraft/versions/1.21/1.21.json", fixture_base);
        try expectBytes(io, tmp.dir, ".minecraft/assets/shared", "asset");
        try expectBytes(io, tmp.dir, ".minecraft/libraries/shared", "library");
    }
}

test "instance deletion rechecks newly introduced incoming references before erasure" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixture(io, tmp.dir);
    try tmp.dir.createDirPath(io, ".minecraft/versions/Sibling");
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const Reference = struct {
        dir: Dir,
        calls: usize = 0,
        fn recheck(context: ?*anyopaque, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            if (self.calls == 3) try self.dir.writeFile(std.testing.io, .{
                .sub_path = ".minecraft/versions/Sibling/Sibling.json",
                .data = "{\"id\":\"Sibling\",\"inheritsFrom\":\"Play\"}",
            });
        }
    };
    var reference: Reference = .{ .dir = tmp.dir };
    try std.testing.expectError(error.InstanceReferenced, testRemove(a, io, root, fixture_instance, .{
        .lease = .{ .context = &reference, .recheck = Reference.recheck },
    }));
    try std.testing.expectEqual(@as(usize, 3), reference.calls);
    try expectBytes(io, tmp.dir, ".minecraft/versions/Play/Play.json", fixture_alias);
    try expectBytes(io, tmp.dir, ".minecraft/versions/Play/saves/World/level.dat", "world");
    try expectBytes(io, tmp.dir, ".minecraft/versions/Play/config/options.txt", "config");
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".vela", .{}));
}

test "deleted result publication rejects recreated directory file and symlink without erasing them" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Kind = enum { directory, file, symlink };
    for ([_]Kind{ .directory, .file, .symlink }) |kind| {
        if (kind == .symlink and builtin.os.tag == .windows) continue;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try fixture(io, tmp.dir);
        const root = try tmp.dir.realPathFileAlloc(io, ".", a);
        defer a.free(root);
        var result = try testRemove(a, io, root, fixture_instance, .{});
        defer result.deinit();
        try std.testing.expect(!result.local_client_verified and result.deletion_proof != null);
        try result.recheckPublication(root);
        const path = ".minecraft/versions/Play";
        switch (kind) {
            .directory => {
                try tmp.dir.createDirPath(io, path);
                try tmp.dir.writeFile(io, .{ .sub_path = path ++ "/retained", .data = "replacement" });
            },
            .file => try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "replacement" }),
            .symlink => try tmp.dir.symLink(io, "../assets/shared", path, .{}),
        }
        try std.testing.expectError(error.TreeChanged, result.recheckPublication(root));
        try std.testing.expectError(error.TreeChanged, result.recheckPublication(root));
        switch (kind) {
            .directory => try expectBytes(io, tmp.dir, path ++ "/retained", "replacement"),
            .file => try expectBytes(io, tmp.dir, path, "replacement"),
            .symlink => {
                const stat = try tmp.dir.statFile(io, path, .{ .follow_symlinks = false });
                try std.testing.expectEqual(.sym_link, stat.kind);
            },
        }
        try expectBytes(io, tmp.dir, ".minecraft/assets/shared", "asset");
        try expectBytes(io, tmp.dir, ".minecraft/libraries/shared", "library");
    }
}

test "deleted result publication rejects replacement root minecraft and versions" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_][]const u8{ "launcher", "launcher/.minecraft", "launcher/.minecraft/versions" }) |path| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        {
            const launcher = try tree.child(io, tmp.dir, "launcher", true);
            defer launcher.close(io);
            try fixture(io, launcher);
        }
        const root = try tmp.dir.realPathFileAlloc(io, "launcher", a);
        defer a.free(root);
        var result = try testRemove(a, io, root, fixture_instance, .{});
        defer result.deinit();
        try result.recheckPublication(root);
        try tmp.dir.renamePreserve(path, tmp.dir, "previous", io);
        try tmp.dir.createDirPath(io, "launcher/.minecraft/versions");
        try tmp.dir.writeFile(io, .{ .sub_path = "launcher/.minecraft/versions/retained", .data = "replacement" });
        try std.testing.expectError(error.TreeChanged, result.recheckPublication(root));
        try expectBytes(io, tmp.dir, "launcher/.minecraft/versions/retained", "replacement");
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "launcher/.minecraft/versions/Play", .{}));
    }
}

const DeletionCloseIo = struct {
    var closes: usize = 0;

    fn close(context: ?*anyopaque, dirs: []const Dir) void {
        closes += dirs.len;
        std.testing.io.vtable.dirClose(context, dirs);
    }
};

test "deleted result requires publication proof and closes retained roots exactly once" {
    const a = std.testing.allocator;
    const real_io = std.testing.io;
    var missing: Result = .{ .arena = .init(a), .operation = .deleted, .instance = fixture_instance };
    defer missing.deinit();
    try std.testing.expectError(error.InvalidCompletedPublication, missing.recheckPublication("/missing-proof"));
    for ([_]bool{ false, true }) |full_cleanup| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try fixture(real_io, tmp.dir);
        const root = try tmp.dir.realPathFileAlloc(real_io, ".", a);
        defer a.free(root);
        var vtable = real_io.vtable.*;
        vtable.dirClose = DeletionCloseIo.close;
        const io: std.Io = .{ .userdata = real_io.userdata, .vtable = &vtable };
        DeletionCloseIo.closes = 0;
        var result = try testRemove(a, io, root, fixture_instance, .{});
        var result_live = true;
        defer if (result_live) result.deinit();
        try result.recheckPublication(root);
        const before = DeletionCloseIo.closes;
        if (full_cleanup) {
            result.deinit();
            result_live = false;
        } else {
            result.releasePublicationProof();
            try std.testing.expect(result.deletion_proof == null);
            try std.testing.expectError(error.InvalidCompletedPublication, result.recheckPublication(root));
            result.releasePublicationProof();
            result.deinit();
            result_live = false;
        }
        try std.testing.expectEqual(before + 3, DeletionCloseIo.closes);
    }
}

const EraseFaultIo = struct {
    var files: usize = 0;
    var fail_file: ?usize = null;
    var fail_root: bool = false;
    var late_cancel: ?*std.atomic.Value(bool) = null;

    fn deleteFile(context: ?*anyopaque, dir: Dir, path: []const u8) Dir.DeleteFileError!void {
        files += 1;
        if (fail_file == files) return error.FileSystem;
        try std.testing.io.vtable.dirDeleteFile(context, dir, path);
        if (late_cancel) |flag| flag.store(true, .release);
    }

    fn deleteDir(context: ?*anyopaque, dir: Dir, path: []const u8) Dir.DeleteDirError!void {
        if (fail_root and std.mem.eql(u8, path, "Play")) return error.FileSystem;
        return std.testing.io.vtable.dirDeleteDir(context, dir, path);
    }

    fn wrap(vtable: *std.Io.VTable) std.Io {
        vtable.* = std.testing.io.vtable.*;
        vtable.dirDeleteFile = deleteFile;
        vtable.dirDeleteDir = deleteDir;
        return .{ .userdata = std.testing.io.userdata, .vtable = vtable };
    }

    fn reset() void {
        files = 0;
        fail_file = null;
        fail_root = false;
        late_cancel = null;
    }
};

test "permanent instance deletion stops before unlink if the source changes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixture(io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var mutation: CommitFixture = .{ .dir = tmp.dir, .at = 2, .action = .change_source };
    try std.testing.expectError(error.IntegrityMismatch, testRemove(a, io, root, fixture_instance, .{ .lease = .{ .context = &mutation, .recheck = CommitFixture.recheck } }));
    try expectBytes(io, tmp.dir, ".minecraft/versions/Play/Play.json", fixture_alias);
    try expectBytes(io, tmp.dir, ".minecraft/versions/Play/saves/World/level.dat", "world");
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".vela", .{}));
}

test "permanent instance deletion reports partial IO failure without removing identity or shared files" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixture(io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    EraseFaultIo.reset();
    defer EraseFaultIo.reset();
    EraseFaultIo.fail_file = 2;
    var vtable: std.Io.VTable = undefined;
    try std.testing.expectError(error.PermanentDeletionIncomplete, testRemove(a, EraseFaultIo.wrap(&vtable), root, fixture_instance, .{}));
    try std.testing.expectEqual(@as(usize, 2), EraseFaultIo.files);
    try expectBytes(io, tmp.dir, ".minecraft/versions/Play/Play.json", fixture_alias);
    try expectBytes(io, tmp.dir, ".minecraft/assets/shared", "asset");
    try expectBytes(io, tmp.dir, ".minecraft/libraries/shared", "library");
    try tmp.dir.access(io, ".vela/" ++ deletion.filename, .{});
}

test "permanent instance deletion never calls an empty residual root a completed deletion" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixture(io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    EraseFaultIo.reset();
    defer EraseFaultIo.reset();
    EraseFaultIo.fail_root = true;
    var vtable: std.Io.VTable = undefined;
    try std.testing.expectError(error.PermanentDeletionIncomplete, testRemove(a, EraseFaultIo.wrap(&vtable), root, fixture_instance, .{}));
    const remaining = try tree.child(io, tmp.dir, ".minecraft", false);
    defer remaining.close(io);
    try tmp.dir.access(io, ".minecraft/versions/Play", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".minecraft/versions/Play/Play.json", .{}));
    try expectBytes(io, tmp.dir, ".minecraft/versions/1.21/1.21.json", fixture_base);
}

test "permanent instance deletion reports completed erasure after late cancellation" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixture(io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var flag = std.atomic.Value(bool).init(false);
    EraseFaultIo.reset();
    defer EraseFaultIo.reset();
    EraseFaultIo.late_cancel = &flag;
    var vtable: std.Io.VTable = undefined;
    var result = try testRemove(a, EraseFaultIo.wrap(&vtable), root, fixture_instance, .{ .cancel = &flag });
    defer result.deinit();
    try std.testing.expect(flag.load(.acquire));
    try std.testing.expectEqual(Operation.deleted, result.operation);
    try std.testing.expect(result.recovery_directory == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".minecraft/versions/Play", .{}));
}

test "permanent instance deletion can unlink readonly payload without changing unrelated data" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    defer fixtureWritable(io, tmp.dir);
    try fixture(io, tmp.dir);
    const payload = try tmp.dir.openFile(io, ".minecraft/versions/Play/extraMods/mod.jar", .{ .mode = .read_write });
    try payload.setPermissions(io, .fromMode(0o400));
    payload.close(io);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var result = try testRemove(a, io, root, fixture_instance, .{});
    defer result.deinit();
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".minecraft/versions/Play", .{}));
    try expectBytes(io, tmp.dir, ".minecraft/versions/1.21/1.21.json", fixture_base);
    try expectBytes(io, tmp.dir, ".minecraft/assets/shared", "asset");
}

test "instance transaction preflight rejects collision cancellation running guard and names" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixture(io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    try tmp.dir.createDirPath(io, ".minecraft/versions/TAKEN");
    try std.testing.expectError(error.NameCollision, testRename(a, io, root, fixture_instance, "taken", .{}));
    try std.testing.expectError(error.SameInstanceName, testRename(a, io, root, fixture_instance, "PLAY", .{}));
    try std.testing.expectError(error.UnsafeInstance, testRename(a, io, root, fixture_instance, "../outside", .{}));
    var cancel = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Canceled, testRemove(a, io, root, fixture_instance, .{ .cancel = &cancel }));
    try std.testing.expectError(error.Canceled, testInspectInstalled(a, io, root, fixture_instance, .{ .cancel = &cancel }));
    try std.testing.expectError(error.InstanceRunning, testRemove(a, io, root, fixture_instance, .{ .guard = .{ .running_ids = &.{"stable-id"} } }));
    try std.testing.expectError(error.ResourceLimit, testInspectInstalled(a, io, root, fixture_instance, .{ .limits = .{ .max_files = 1 } }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".vela", .{}));
    try expectBytes(io, tmp.dir, ".minecraft/versions/Play/Play.json", fixture_alias);
}

test "instance transaction rejects symlinks hardlinks and linked root components" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixture(io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    try tmp.dir.symLink(io, "../1.21/1.21.json", ".minecraft/versions/Play/link", .{});
    try std.testing.expectError(error.UnsafeFileType, testInspectInstalled(a, io, root, fixture_instance, .{}));
    try std.testing.expectError(error.UnsafeFileType, testRemove(a, io, root, fixture_instance, .{}));
    try tmp.dir.deleteFile(io, ".minecraft/versions/Play/link");
    try tmp.dir.hardLink(".minecraft/assets/shared", tmp.dir, ".minecraft/versions/Play/alias", io, .{});
    try std.testing.expectError(error.HardLinkAlias, testInspectInstalled(a, io, root, fixture_instance, .{}));
    try std.testing.expectError(error.HardLinkAlias, testRemove(a, io, root, fixture_instance, .{}));
    try tmp.dir.symLink(io, ".minecraft", "linked", .{ .is_directory = true });
    const linked = try std.fs.path.join(a, &.{ root, "linked" });
    defer a.free(linked);
    if (tree.openAbsolute(io, linked)) |dir| {
        dir.close(io);
        return error.TestUnexpectedResult;
    } else |_| {}
    try expectBytes(io, tmp.dir, ".minecraft/assets/shared", "asset");
}

test "instance transaction protects actual inherited and client jar dependencies" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixture(io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var canonical = fixture_instance;
    canonical.name = "1.21";
    try std.testing.expectError(error.InstanceReferenced, testRemove(a, io, root, canonical, .{}));
    try tmp.dir.createDirPath(io, ".minecraft/versions/Sibling");
    for ([_][]const u8{ "{\"id\":\"Sibling\",\"inheritsFrom\":\"pLaY\"}", "{\"id\":\"Sibling\",\"jar\":\"pLaY\"}" }) |document| {
        try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Sibling/Sibling.json", .data = document });
        try std.testing.expectError(error.InstanceReferenced, testRename(a, io, root, fixture_instance, "New", .{}));
        try std.testing.expectError(error.InstanceReferenced, testRemove(a, io, root, fixture_instance, .{}));
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".vela", .{}));
}

test "instance transaction inspection detects Fabric and rejects unknown loader" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixture(io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Play/Play.json", .data = "{\"id\":\"Play\",\"inheritsFrom\":\"1.21\",\"mainClass\":\"net.fabricmc.loader.impl.launch.knot.KnotClient\",\"libraries\":[{\"name\":\"net.fabricmc:fabric-loader:0.16.10\"}]}" });
    var result = try testInspectInstalled(a, io, root, fixture_instance, .{});
    defer result.deinit();
    try std.testing.expectEqual(.fabric, result.instance.loader);
    try std.testing.expectEqualStrings("0.16.10", result.instance.loader_version.?);
    try std.testing.expectEqualStrings("1.21", result.instance.minecraft_version);
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Play/Play.json", .data = "{\"id\":\"Play\",\"inheritsFrom\":\"1.21\",\"mainClass\":\"unknown.CustomLoader\"}" });
    try std.testing.expectError(error.UnknownLoaderIdentity, testInspectInstalled(a, io, root, fixture_instance, .{}));
}

const CommitFixture = struct {
    dir: Dir,
    calls: usize = 0,
    at: usize,
    action: enum { change_source, collide, cancel },
    cancel: ?*std.atomic.Value(bool) = null,
    failure: ?anyerror = null,
    fn recheck(context: ?*anyopaque, _: []const u8) anyerror!void {
        const self: *CommitFixture = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        if (self.calls != self.at) return;
        switch (self.action) {
            .change_source => self.dir.writeFile(std.testing.io, .{ .sub_path = ".minecraft/versions/Play/config/options.txt", .data = "changed" }) catch |err| {
                self.failure = err;
            },
            .collide => self.dir.createDirPath(std.testing.io, ".minecraft/versions/New") catch |err| {
                self.failure = err;
            },
            .cancel => self.cancel.?.store(true, .release),
        }
    }
};
test "instance rename does not traverse or hash changed payload" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixture(io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var mutation: CommitFixture = .{ .dir = tmp.dir, .at = 2, .action = .change_source };
    var renamed = try testRename(a, io, root, fixture_instance, "New", .{ .lease = .{ .context = &mutation, .recheck = CommitFixture.recheck } });
    defer renamed.deinit();
    try std.testing.expect(mutation.failure == null);
    try expectBytes(io, tmp.dir, ".minecraft/versions/New/config/options.txt", "changed");
}
test "instance transaction exclusive publish rolls original back on late collision" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    defer fixtureWritable(io, tmp.dir);
    try fixture(io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var mutation: CommitFixture = .{ .dir = tmp.dir, .at = 2, .action = .collide };
    try std.testing.expectError(error.NameCollision, testRename(a, io, root, fixture_instance, "New", .{ .lease = .{ .context = &mutation, .recheck = CommitFixture.recheck } }));
    try std.testing.expect(mutation.failure == null);
    try expectBytes(io, tmp.dir, ".minecraft/versions/Play/Play.json", fixture_alias);
    try tmp.dir.access(io, ".minecraft/versions/New", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".minecraft/versions/New/New.json", .{}));
}
test "instance transaction final cancellation preserves original tree" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    defer fixtureWritable(io, tmp.dir);
    try fixture(io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var cancel = std.atomic.Value(bool).init(false);
    var mutation: CommitFixture = .{ .dir = tmp.dir, .at = 3, .action = .cancel, .cancel = &cancel };
    try std.testing.expectError(error.Canceled, testRemove(a, io, root, fixture_instance, .{ .cancel = &cancel, .lease = .{ .context = &mutation, .recheck = CommitFixture.recheck } }));
    try expectBytes(io, tmp.dir, ".minecraft/versions/Play/saves/World/level.dat", "world");
}

test "rename cancelled after writing manifest releases the journal for immediate retry" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixture(io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const RejectPrepared = struct {
        fn recheck(context: ?*anyopaque, _: []const u8) !void {
            const dir: *Dir = @ptrCast(@alignCast(context.?));
            dir.access(std.testing.io, ".vela/rename-stable-id/manifest.json", .{}) catch |err| {
                if (err == error.FileNotFound) return;
                return err;
            };
            return error.Canceled;
        }
    };
    try std.testing.expectError(error.Canceled, testRename(a, io, root, fixture_instance, "New", .{ .lease = .{ .context = &tmp.dir, .recheck = RejectPrepared.recheck } }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".vela/rename-stable-id", .{}));
    try expectBytes(io, tmp.dir, ".minecraft/versions/Play/Play.json", fixture_alias);
    var retried = try testRename(a, io, root, fixture_instance, "New", .{});
    defer retried.deinit();
    try retried.recheckPublication(root);
}
fn allocationFixture(a: A, operation: Operation) !void {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    defer fixtureWritable(io, tmp.dir);
    try fixture(io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var result = (switch (operation) {
        .inspected => testInspectInstalled(a, io, root, fixture_instance, .{}),
        .renamed => testRename(a, io, root, fixture_instance, "New", .{}),
        .deleted => testRemove(a, io, root, fixture_instance, .{}),
    }) catch |err| {
        try expectBytes(io, tmp.dir, ".minecraft/versions/Play/Play.json", fixture_alias);
        return err;
    };
    defer result.deinit();
}
test "instance transaction allocation failures leave source and release owned memory" {
    try @import("test_allocations").checkAllAllocationFailures(std.testing.allocator, allocationFixture, .{Operation.inspected});
    try @import("test_allocations").checkAllAllocationFailures(std.testing.allocator, allocationFixture, .{Operation.renamed});
    try @import("test_allocations").checkAllAllocationFailures(std.testing.allocator, allocationFixture, .{Operation.deleted});
}
var rename_fault_step: usize = 0;
var rename_fault_seen: usize = 0;
fn faultRename(userdata: ?*anyopaque, old_dir: Dir, old_name: []const u8, new_dir: Dir, new_name: []const u8) Dir.RenamePreserveError!void {
    try std.testing.io.vtable.dirRenamePreserve(userdata, old_dir, old_name, new_dir, new_name);
    if (std.mem.eql(u8, old_name, "prepared.json")) return;
    rename_fault_seen += 1;
    if (rename_fault_seen == rename_fault_step) return error.Unexpected;
}
fn testRecovery(a: A, io: std.Io, root: []const u8, instance: config.Instance, finish_only: bool) !bool {
    const leases = @import("instance_leases.zig");
    var coordinator = leases.Coordinator.init(io);
    const mutation = coordinator.mutation(0);
    try mutation.acquire(instance.id);
    defer {
        mutation.release(instance.id);
        coordinator.tick();
    }
    var chain: TestCheckChain = .{ .mutation = mutation, .injected = null };
    const options: Options = .{ .lease = .{ .context = &chain, .recheck = TestCheckChain.recheck } };
    if (finish_only) {
        try finishRename(a, io, root, instance, options);
        return true;
    }
    return recoverRename(a, io, root, instance, options);
}
test "instance rename restarts after every successful syscall with an uncertain outcome" {
    const a = std.testing.allocator;
    const real_io = std.testing.io;
    for ([_]bool{ false, true }) |forward| for (1..7) |step| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try flattenedFixture(real_io, tmp.dir, .forge);
        const root = try tmp.dir.realPathFileAlloc(real_io, ".", a);
        defer a.free(root);
        const inode = (try tmp.dir.statFile(real_io, ".minecraft/versions/Play/Play.jar", .{})).inode;
        var vtable = real_io.vtable.*;
        vtable.dirRenamePreserve = faultRename;
        const io: std.Io = .{ .userdata = real_io.userdata, .vtable = &vtable };
        rename_fault_step = step;
        rename_fault_seen = 0;
        try std.testing.expectError(error.RecoveryRequired, testRename(a, io, root, fixture_instance, "New", .{}));
        var configured = fixture_instance;
        if (forward) configured.name = "New";
        try std.testing.expect(try testRecovery(a, real_io, root, configured, false));
        try std.testing.expect(!try testRecovery(a, real_io, root, configured, false));
        const jar = if (forward) ".minecraft/versions/New/New.jar" else ".minecraft/versions/Play/Play.jar";
        try std.testing.expectEqual(inode, (try tmp.dir.statFile(real_io, jar, .{})).inode);
        var checked = try testInspectInstalled(a, real_io, root, configured, .{});
        checked.deinit();
    };
}
test "instance rename retains payload inodes and confirms durable publication" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try flattenedFixture(io, tmp.dir, .forge);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const paths = [_][]const u8{ "Play.jar", "saves/World/level.dat", "extraMods/mod.jar", "config/options.txt" };
    var inodes: [4]u64 = undefined;
    for (paths, 0..) |path, index| {
        const full = try std.fmt.allocPrint(a, ".minecraft/versions/Play/{s}", .{path});
        defer a.free(full);
        inodes[index] = (try tmp.dir.statFile(io, full, .{})).inode;
    }
    const dir_inode = (try tmp.dir.statFile(io, ".minecraft/versions/Play", .{})).inode;
    var renamed = try testRename(a, io, root, fixture_instance, "New", .{});
    defer renamed.deinit();
    try renamed.recheckPublication(root);
    try std.testing.expectEqual(dir_inode, (try tmp.dir.statFile(io, ".minecraft/versions/New", .{})).inode);
    for (paths, 0..) |path, index| {
        const full = try std.fmt.allocPrint(a, ".minecraft/versions/New/{s}", .{if (index == 0) "New.jar" else path});
        defer a.free(full);
        try std.testing.expectEqual(inodes[index], (try tmp.dir.statFile(io, full, .{})).inode);
    }
    _ = try testRecovery(a, io, root, renamed.instance, true);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".vela/rename-stable-id", .{}));
    try renamed.recheckPublication(root);
}
test "instance rename recovery refuses collisions and modified metadata without overwriting" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |metadata_conflict| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try fixture(io, tmp.dir);
        const root = try tmp.dir.realPathFileAlloc(io, ".", a);
        defer a.free(root);
        var renamed = try testRename(a, io, root, fixture_instance, "New", .{});
        defer renamed.deinit();
        if (metadata_conflict) {
            try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/New/New.json", .data = "external edit" });
        } else {
            try tmp.dir.createDir(io, ".minecraft/versions/Play", .default_dir);
        }
        try std.testing.expectError(error.RecoveryConflict, testRecovery(a, io, root, fixture_instance, false));
        try tmp.dir.access(io, ".vela/rename-stable-id/manifest.json", .{});
        try expectBytes(io, tmp.dir, ".minecraft/versions/New/New.json", if (metadata_conflict) "external edit" else fixture_alias);
    }
}
const fixture_private_jar = "processed-client";
fn flattenedFixture(io: std.Io, dir: Dir, kind: config.Loader) !void {
    const a = std.testing.allocator;
    try fixture(io, dir);
    const coordinate: []const u8 = switch (kind) {
        .vanilla => "",
        .fabric => "net.fabricmc:fabric-loader:0.16.9",
        .quilt => "org.quiltmc:quilt-loader:0.27.1",
        .forge => "net.minecraftforge:forge:1.21-47.3.0",
        .neoforge => "net.neoforged:neoforge:21.1.1",
    };
    const version: ?[]const u8 = switch (kind) {
        .vanilla => null,
        .fabric => "0.16.9",
        .quilt => "0.27.1",
        .forge => "47.3.0",
        .neoforge => "21.1.1",
    };
    const libraries = [_]struct { name: []const u8 }{.{ .name = coordinate }};
    const document = try std.json.Stringify.valueAlloc(a, .{
        .id = "Play",
        .mainClass = if (kind == .vanilla) "net.minecraft.client.main.Main" else "cpw.mods.bootstraplauncher.BootstrapLauncher",
        .downloads = .{ .client = .{ .url = "https://example.invalid/base-client", .sha1 = "0000000000000000000000000000000000000000", .size = 4 } },
        .libraries = libraries[0..@as(usize, if (kind == .vanilla) 0 else 1)],
        .arguments = .{ .game = [_][]const u8{}, .jvm = [_][]const u8{} },
        .custom_data = .{ .keep = true, .number = 7 },
    }, .{});
    defer a.free(document);
    var metadata_hash: [32]u8 = undefined;
    var client_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(document, &metadata_hash, .{});
    std.crypto.hash.sha2.Sha256.hash(fixture_private_jar, &client_hash, .{});
    const receipt = try std.json.Stringify.valueAlloc(a, .{
        .schema_version = 1,
        .instance_id = "previous-id",
        .instance_name = "Play",
        .minecraft_version = "1.21",
        .loader = @tagName(kind),
        .loader_version = version,
        .metadata_sha256 = &std.fmt.bytesToHex(&metadata_hash, .lower),
        .client_sha256 = &std.fmt.bytesToHex(&client_hash, .lower),
        .client_size = fixture_private_jar.len,
        .source_url = "https://example.invalid/loader",
        .source_sha1 = "1111111111111111111111111111111111111111",
        .profile_sha1 = "2222222222222222222222222222222222222222",
        .audit_extra = "preserve-me",
    }, .{});
    defer a.free(receipt);
    try dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Play/Play.json", .data = document });
    try dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Play/Play.jar", .data = fixture_private_jar });
    try dir.writeFile(io, .{ .sub_path = if (kind == .vanilla) ".minecraft/versions/Play/.vela-instance.json" else ".minecraft/versions/Play/.vela-loader.json", .data = receipt });
}
fn expectFlattenedRename(kind: config.Loader) !void {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    defer fixtureWritable(io, tmp.dir);
    try flattenedFixture(io, tmp.dir, kind);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const original = try tmp.dir.readFileAlloc(io, ".minecraft/versions/Play/Play.json", a, .limited(1024 * 1024));
    defer a.free(original);
    var inspected = try testInspectInstalled(a, io, root, fixture_instance, .{});
    defer inspected.deinit();
    try std.testing.expectEqualStrings("1.21", inspected.instance.minecraft_version);
    try std.testing.expectEqualStrings("stable-id", inspected.instance.id);
    try std.testing.expectEqual(kind, inspected.instance.loader);
    var installed = try testInspectInstalled(a, io, root, fixture_instance, .{});
    defer installed.deinit();
    try std.testing.expectEqualStrings("1.21", installed.instance.minecraft_version);
    var renamed = try testRename(a, io, root, inspected.instance, "New", .{});
    defer renamed.deinit();
    try std.testing.expectEqualStrings("New", renamed.instance.name);
    try std.testing.expectEqualStrings("1.21", renamed.instance.minecraft_version);
    const recovery = try tree.openAbsolute(io, renamed.recovery_directory.?);
    defer recovery.close(io);
    try expectBytes(io, recovery, "old-document", original);
    try std.testing.expectError(error.FileNotFound, recovery.access(io, "backup", .{}));
    try expectBytes(io, tmp.dir, ".minecraft/versions/New/New.jar", fixture_private_jar);
    try expectBytes(io, tmp.dir, ".minecraft/versions/New/saves/World/level.dat", "world");
    try expectBytes(io, tmp.dir, ".minecraft/versions/New/config/options.txt", "config");
    try expectBytes(io, tmp.dir, ".minecraft/versions/New/extraMods/mod.jar", "mod");
    try expectBytes(io, tmp.dir, ".minecraft/versions/1.21/1.21.json", fixture_base);
    try expectBytes(io, tmp.dir, ".minecraft/assets/shared", "asset");
    try expectBytes(io, tmp.dir, ".minecraft/libraries/shared", "library");
    const next = try tmp.dir.readFileAlloc(io, ".minecraft/versions/New/New.json", a, .limited(1024 * 1024));
    defer a.free(next);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, next, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("New", parsed.value.object.get("id").?.string);
    try std.testing.expect(!parsed.value.object.contains("jar"));
    try std.testing.expect(!parsed.value.object.contains("inheritsFrom"));
    try std.testing.expect(parsed.value.object.get("custom_data").?.object.get("keep").?.bool);
    const receipt_path = if (kind == .vanilla) ".minecraft/versions/New/.vela-instance.json" else ".minecraft/versions/New/.vela-loader.json";
    const receipt_bytes = try tmp.dir.readFileAlloc(io, receipt_path, a, .limited(receipt_limit));
    defer a.free(receipt_bytes);
    var receipt = try std.json.parseFromSlice(std.json.Value, a, receipt_bytes, .{});
    defer receipt.deinit();
    try std.testing.expectEqualStrings("New", receipt.value.object.get("instance_name").?.string);
    try std.testing.expectEqualStrings("previous-id", receipt.value.object.get("instance_id").?.string);
    try std.testing.expectEqualStrings("preserve-me", receipt.value.object.get("audit_extra").?.string);
    var reinspected = try testInspectInstalled(a, io, root, renamed.instance, .{});
    defer reinspected.deinit();
    try std.testing.expectEqualStrings("1.21", reinspected.instance.minecraft_version);
    try std.testing.expectEqual(kind, reinspected.instance.loader);
    if (kind == .forge) try std.testing.expectEqualStrings("47.3.0", reinspected.instance.loader_version.?);
    var ready = try testInspectInstalled(a, io, root, renamed.instance, .{});
    defer ready.deinit();
    const minecraft = try std.fs.path.join(a, &.{ root, ".minecraft" });
    defer a.free(minecraft);
    var loaded = try loader.loadInstalled(a, io, .{ .root = minecraft, .version_id = "New" });
    defer loaded.deinit();
    try std.testing.expectEqualStrings("New", loaded.version.value.jar orelse loaded.version.value.id);
    _ = try testRecovery(a, io, root, renamed.instance, true);
    var deleted = try testRemove(a, io, root, renamed.instance, .{});
    defer deleted.deinit();
    try std.testing.expect(deleted.recovery_directory == null);
    // Renaming retains its original recovery copy; deleting creates no new one.
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".minecraft/versions/New/New.jar", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".minecraft/versions/New", .{}));
    try expectBytes(io, tmp.dir, ".minecraft/versions/1.21/1.21.json", fixture_base);
}
test "instance transaction flattened vanilla receipts prove identity rename and permanent delete" {
    try expectFlattenedRename(.vanilla);
}
test "instance transaction flattened loader receipts preserve actual base and processor client bindings" {
    for ([_]config.Loader{ .fabric, .quilt, .forge, .neoforge }) |kind| try expectFlattenedRename(kind);
}
test "instance transaction rejects missing malformed mismatched and unbound managed receipts" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Case = enum { missing, schema, name, id, base, kind, loader_version, metadata_hash, client_hash, client_size, no_metadata_hash, no_client_hash, no_client_size, duplicate, too_large, linked, hardlinked };
    inline for (std.meta.tags(Case)) |case| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try flattenedFixture(io, tmp.dir, .vanilla);
        const root = try tmp.dir.realPathFileAlloc(io, ".", a);
        defer a.free(root);
        const path = ".minecraft/versions/Play/.vela-instance.json";
        const bytes = try tmp.dir.readFileAlloc(io, path, a, .limited(receipt_limit));
        defer a.free(bytes);
        var receipt = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
        defer receipt.deinit();
        const ra = receipt.arena.allocator();
        switch (case) {
            .schema => try receipt.value.object.put(ra, "schema_version", .{ .integer = 2 }),
            .name => try receipt.value.object.put(ra, "instance_name", .{ .string = "Other" }),
            .id => try receipt.value.object.put(ra, "instance_id", .{ .string = "../bad" }),
            .base => try receipt.value.object.put(ra, "minecraft_version", .{ .string = "../bad" }),
            .kind => try receipt.value.object.put(ra, "loader", .{ .string = "fabric" }),
            .loader_version => try receipt.value.object.put(ra, "loader_version", .{ .string = "wrong" }),
            .metadata_hash => try receipt.value.object.put(ra, "metadata_sha256", .{ .string = "0000000000000000000000000000000000000000000000000000000000000000" }),
            .client_hash => try receipt.value.object.put(ra, "client_sha256", .{ .string = "not-a-hash" }),
            .client_size => try receipt.value.object.put(ra, "client_size", .{ .integer = -1 }),
            .no_metadata_hash => _ = receipt.value.object.swapRemove("metadata_sha256"),
            .no_client_hash => _ = receipt.value.object.swapRemove("client_sha256"),
            .no_client_size => _ = receipt.value.object.swapRemove("client_size"),
            else => {},
        }
        const changed = try std.json.Stringify.valueAlloc(a, receipt.value, .{});
        defer a.free(changed);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = changed });
        switch (case) {
            .missing => try tmp.dir.deleteFile(io, path),
            .duplicate => try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Play/.vela-loader.json", .data = bytes }),
            .too_large => {
                const oversized = try a.alloc(u8, receipt_limit + 1);
                defer a.free(oversized);
                @memset(oversized, ' ');
                try tmp.dir.writeFile(io, .{ .sub_path = path, .data = oversized });
            },
            .linked => {
                try tmp.dir.deleteFile(io, path);
                try tmp.dir.symLink(io, "../1.21/1.21.json", path, .{});
            },
            .hardlinked => try tmp.dir.hardLink(path, tmp.dir, "receipt-alias", io, .{}),
            else => {},
        }
        const expected = switch (case) {
            .missing => error.MissingInstallReceipt,
            .metadata_hash => error.InstallReceiptMismatch,
            .too_large => error.MetadataTooLarge,
            .linked => error.UnsafeFileType,
            .hardlinked => error.HardLinkAlias,
            else => error.InvalidInstallReceipt,
        };
        try std.testing.expectError(expected, testInspectInstalled(a, io, root, fixture_instance, .{}));
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".vela", .{}));
    }
}
test "instance transaction installed managed client validation rejects corrupt absent linked and aliased jars" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Case = enum { hash, size, missing, linked, hardlinked };
    inline for (std.meta.tags(Case)) |case| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try flattenedFixture(io, tmp.dir, .forge);
        const root = try tmp.dir.realPathFileAlloc(io, ".", a);
        defer a.free(root);
        const path = ".minecraft/versions/Play/Play.jar";
        switch (case) {
            .hash => try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "corrupted-client" }),
            .size => try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "short" }),
            .missing => try tmp.dir.deleteFile(io, path),
            .linked => {
                try tmp.dir.deleteFile(io, path);
                try tmp.dir.symLink(io, "../../assets/shared", path, .{});
            },
            .hardlinked => try tmp.dir.hardLink(path, tmp.dir, "jar-alias", io, .{}),
        }
        const expected = switch (case) {
            .hash => error.ClientHashMismatch,
            .size => error.ClientSizeMismatch,
            .missing => error.FileNotFound,
            .linked => error.UnsafeFileType,
            .hardlinked => error.HardLinkAlias,
        };
        try std.testing.expectError(expected, testInspectInstalled(a, io, root, fixture_instance, .{}));
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".vela", .{}));
    }
}
test "instance transaction installed inherited client validation uses resolved canonical jar and SHA1" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixture(io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const missing_hash = try std.json.Stringify.valueAlloc(a, .{ .id = "1.21", .mainClass = "net.minecraft.client.main.Main", .downloads = .{ .client = .{ .url = "https://example.invalid/base", .size = 4 } } }, .{});
    defer a.free(missing_hash);
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/1.21/1.21.json", .data = missing_hash });
    try std.testing.expectError(error.MissingClientHash, testInspectInstalled(a, io, root, fixture_instance, .{}));
    var hash: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash("base", &hash, .{});
    const doc = try std.json.Stringify.valueAlloc(a, .{ .id = "1.21", .mainClass = "net.minecraft.client.main.Main", .downloads = .{ .client = .{ .url = "https://example.invalid/base", .sha1 = &std.fmt.bytesToHex(&hash, .lower), .size = 4 } } }, .{});
    defer a.free(doc);
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/1.21/1.21.json", .data = doc });
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/1.21/1.21.jar", .data = "base" });
    var proof = try testInspectInstalled(a, io, root, fixture_instance, .{});
    defer proof.deinit();
    try std.testing.expectEqualStrings("1.21", proof.instance.minecraft_version);
    try std.testing.expectEqual(config.Loader.vanilla, proof.instance.loader);
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/1.21/1.21.jar", .data = "evil" });
    try std.testing.expectError(error.ClientHashMismatch, testInspectInstalled(a, io, root, fixture_instance, .{}));
    try tmp.dir.deleteFile(io, ".minecraft/versions/1.21/1.21.jar");
    try tmp.dir.symLink(io, "../../assets/shared", ".minecraft/versions/1.21/1.21.jar", .{});
    try std.testing.expectError(error.UnsafeFileType, testInspectInstalled(a, io, root, fixture_instance, .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".vela", .{}));
}
fn managedAllocationFixture(a: A, rename_it: bool) !void {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    defer fixtureWritable(io, tmp.dir);
    try flattenedFixture(io, tmp.dir, .vanilla);
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const original = try tmp.dir.readFileAlloc(io, ".minecraft/versions/Play/Play.json", std.testing.allocator, .limited(1024 * 1024));
    defer std.testing.allocator.free(original);
    var result = (if (rename_it) testRename(a, io, root, fixture_instance, "New", .{}) else testInspectInstalled(a, io, root, fixture_instance, .{})) catch |err| {
        try expectBytes(io, tmp.dir, ".minecraft/versions/Play/Play.json", original);
        try expectBytes(io, tmp.dir, ".minecraft/versions/Play/Play.jar", fixture_private_jar);
        return err;
    };
    defer result.deinit();
}
test "instance transaction inherited base identity is independent of explicit canonical client source" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixture(io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    try tmp.dir.createDirPath(io, ".minecraft/versions/JarSource");
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Play/Play.json", .data = "{\"id\":\"Play\",\"inheritsFrom\":\"1.21\",\"jar\":\"JarSource\"}" });
    var hash: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash("real", &hash, .{});
    const document = try std.json.Stringify.valueAlloc(a, .{ .id = "JarSource", .downloads = .{ .client = .{ .url = "https://example.invalid/real-client", .sha1 = &std.fmt.bytesToHex(&hash, .lower), .size = 4 } } }, .{});
    defer a.free(document);
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/JarSource/JarSource.json", .data = document });
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/JarSource/JarSource.jar", .data = "real" });
    var proof = try testInspectInstalled(a, io, root, fixture_instance, .{});
    defer proof.deinit();
    try std.testing.expectEqualStrings("1.21", proof.instance.minecraft_version);
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/JarSource/JarSource.jar", .data = "evil" });
    try std.testing.expectError(error.ClientHashMismatch, testInspectInstalled(a, io, root, fixture_instance, .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".vela", .{}));
}
test "instance transaction managed loader receipt cannot contradict descriptor version or metadata binding" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |change_hash| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try flattenedFixture(io, tmp.dir, .forge);
        const root = try tmp.dir.realPathFileAlloc(io, ".", a);
        defer a.free(root);
        const path = ".minecraft/versions/Play/.vela-loader.json";
        const bytes = try tmp.dir.readFileAlloc(io, path, a, .limited(receipt_limit));
        defer a.free(bytes);
        var receipt = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
        defer receipt.deinit();
        try receipt.value.object.put(receipt.arena.allocator(), if (change_hash) "metadata_sha256" else "loader_version", .{ .string = if (change_hash) "0000000000000000000000000000000000000000000000000000000000000000" else "47.9.0" });
        const changed = try std.json.Stringify.valueAlloc(a, receipt.value, .{});
        defer a.free(changed);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = changed });
        try std.testing.expectError(error.InstallReceiptMismatch, testInspectInstalled(a, io, root, fixture_instance, .{}));
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".vela", .{}));
    }
}
test "instance transaction managed receipt parser inspection and rewrite allocation failures preserve source" {
    try @import("test_allocations").checkAllAllocationFailures(std.testing.allocator, managedAllocationFixture, .{false});
    try @import("test_allocations").checkAllAllocationFailures(std.testing.allocator, managedAllocationFixture, .{true});
}

const LeaseProbe = struct {
    checks: usize = 0,
    reads: usize = 0,
    fail_at: usize = 0,
    read_gate_mismatch: bool = false,
    recheck_gate_mismatch: bool = false,
    wrong_id: bool = false,

    fn recheck(context: ?*anyopaque, id: []const u8) anyerror!void {
        const self: *LeaseProbe = @ptrCast(@alignCast(context.?));
        self.checks += 1;
        self.wrong_id = self.wrong_id or !std.mem.eql(u8, id, fixture_instance.id);
        if (worlds.transaction_gate.tryLock()) {
            worlds.transaction_gate.unlock(std.testing.io);
        } else self.recheck_gate_mismatch = true;
        if (self.checks == self.fail_at) return error.LeaseUnavailable;
    }
};
var lease_read_probe: ?*LeaseProbe = null;
fn probeLeaseRead(userdata: ?*anyopaque, file: std.Io.File, data: []const []u8, offset: u64) std.Io.File.ReadPositionalError!usize {
    const probe = lease_read_probe.?;
    probe.reads += 1;
    const available = worlds.transaction_gate.tryLock();
    if (available) worlds.transaction_gate.unlock(std.testing.io);
    if (!available) probe.read_gate_mismatch = true;
    return std.testing.io.vtable.fileReadPositional(userdata, file, data, offset);
}

test "instance transaction leased installed inspection reads outside gate and rechecks held lease" {
    const a = std.testing.allocator;
    const real_io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try flattenedFixture(real_io, tmp.dir, .vanilla);
    const root = try tmp.dir.realPathFileAlloc(real_io, ".", a);
    defer a.free(root);
    const bytes: [3 * 64 * 1024]u8 = @splat(0x5a);
    try tmp.dir.writeFile(real_io, .{ .sub_path = ".minecraft/versions/Play/Play.jar", .data = &bytes });
    var client_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&bytes, &client_hash, .{});
    const hash_text = std.fmt.bytesToHex(&client_hash, .lower);
    const path = ".minecraft/versions/Play/.vela-instance.json";
    const receipt_bytes = try tmp.dir.readFileAlloc(real_io, path, a, .limited(receipt_limit));
    defer a.free(receipt_bytes);
    var receipt = try std.json.parseFromSlice(std.json.Value, a, receipt_bytes, .{});
    defer receipt.deinit();
    try receipt.value.object.put(receipt.arena.allocator(), "client_sha256", .{ .string = &hash_text });
    try receipt.value.object.put(receipt.arena.allocator(), "client_size", .{ .integer = bytes.len });
    const updated = try std.json.Stringify.valueAlloc(a, receipt.value, .{});
    defer a.free(updated);
    try tmp.dir.writeFile(real_io, .{ .sub_path = path, .data = updated });
    var probe: LeaseProbe = .{};
    lease_read_probe = &probe;
    defer lease_read_probe = null;
    var vtable = real_io.vtable.*;
    vtable.fileReadPositional = probeLeaseRead;
    const io: std.Io = .{ .userdata = real_io.userdata, .vtable = &vtable };
    var result = try inspectInstalledLeased(a, io, root, fixture_instance, .{}, .{ .context = &probe, .recheck = LeaseProbe.recheck });
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 2), probe.checks);
    try std.testing.expect(probe.reads > 3);
    try std.testing.expect(!probe.read_gate_mismatch and !probe.recheck_gate_mismatch and !probe.wrong_id);
    try std.testing.expectEqualStrings("1.21", result.instance.minecraft_version);
    probe = .{};
    try std.testing.expectError(error.MissingStableScope, inspectInstalled(a, io, root, fixture_instance, .{}));
    try std.testing.expectEqual(@as(usize, 0), probe.reads);
    try std.testing.expectEqual(@as(usize, 0), probe.checks);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(real_io, ".vela", .{}));
}

test "instance transaction leased installed inspection rejects blocked and lost lease without writes" {
    const a = std.testing.allocator;
    const real_io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try flattenedFixture(real_io, tmp.dir, .fabric);
    const root = try tmp.dir.realPathFileAlloc(real_io, ".", a);
    defer a.free(root);
    var probe: LeaseProbe = .{};
    lease_read_probe = &probe;
    defer lease_read_probe = null;
    var vtable = real_io.vtable.*;
    vtable.fileReadPositional = probeLeaseRead;
    const io: std.Io = .{ .userdata = real_io.userdata, .vtable = &vtable };
    for ([_]usize{ 1, 2 }) |fail_at| {
        probe = .{ .fail_at = fail_at };
        try std.testing.expectError(error.LeaseUnavailable, inspectInstalledLeased(a, io, root, fixture_instance, .{}, .{ .context = &probe, .recheck = LeaseProbe.recheck }));
        try std.testing.expectEqual(fail_at, probe.checks);
        try std.testing.expect(if (fail_at == 1) probe.reads == 0 else probe.reads > 0);
        try std.testing.expect(!probe.read_gate_mismatch and !probe.recheck_gate_mismatch and !probe.wrong_id);
        try std.testing.expect(worlds.transaction_gate.tryLock());
        worlds.transaction_gate.unlock(real_io);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(real_io, ".vela", .{}));
    }
    probe = .{};
    try std.testing.expectError(error.InstanceRunning, inspectInstalledLeased(a, io, root, fixture_instance, .{ .guard = .{ .running_ids = &.{fixture_instance.id} } }, .{ .context = &probe, .recheck = LeaseProbe.recheck }));
    try std.testing.expectEqual(@as(usize, 1), probe.checks);
    try std.testing.expectEqual(@as(usize, 0), probe.reads);
    probe = .{};
    var cancel: std.atomic.Value(bool) = .init(true);
    try std.testing.expectError(error.Canceled, inspectInstalledLeased(a, io, root, fixture_instance, .{ .cancel = &cancel }, .{ .context = &probe, .recheck = LeaseProbe.recheck }));
    try std.testing.expectEqual(@as(usize, 1), probe.checks);
    try std.testing.expectEqual(@as(usize, 0), probe.reads);
}

test "instance transaction leased installed inspection interoperates with real Coordinator Mutation" {
    const leases = @import("instance_leases.zig");
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try flattenedFixture(io, tmp.dir, .fabric);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var coordinator = leases.Coordinator.init(io);
    const mutation = coordinator.mutation(0);
    const competing = coordinator.mutation(1);
    try mutation.acquire(fixture_instance.id);
    defer {
        mutation.release(fixture_instance.id);
        coordinator.tick();
    }
    const callback: LeaseCheck = .{ .context = mutation, .recheck = leases.Mutation.recheckCallback };
    var result = try inspectInstalledLeased(a, io, root, fixture_instance, .{}, callback);
    defer result.deinit();
    try std.testing.expectEqualStrings("1.21", result.instance.minecraft_version);
    try std.testing.expectEqual(config.Loader.fabric, result.instance.loader);
    try mutation.recheck(fixture_instance.id);
    try std.testing.expectError(error.InstanceBusy, competing.acquire(fixture_instance.id));
    try std.testing.expectError(error.InstanceBusy, coordinator.reserveLaunch(fixture_instance.id));
    mutation.release(fixture_instance.id);
    coordinator.tick();
    try std.testing.expectError(error.LeaseNotHeld, inspectInstalledLeased(a, io, root, fixture_instance, .{}, callback));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".vela", .{}));
}

fn artifactReceiptFixture(a: A, io: std.Io, dir: Dir, count: usize) !void {
    try flattenedFixture(io, dir, .forge);
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const path = ".minecraft/versions/Play/.vela-loader.json";
    const source = try dir.readFileAlloc(io, path, ar, .limited(receipt_limit));
    var receipt = try std.json.parseFromSlice(std.json.Value, ar, source, .{});
    defer receipt.deinit();
    const entries = try ar.alloc(ReceiptArtifact, count);
    for (entries, 0..) |*entry, index| entry.* = .{
        .path = try std.fmt.allocPrint(ar, "libraries/org/example/item-{d}/item-{d}.jar", .{ index, index }),
        .sha256 = "0000000000000000000000000000000000000000000000000000000000000000",
        .size = index,
        .expected_sha1 = "0123456789012345678901234567890123456789",
        .producer = index % 128,
        .installer_member = "maven/org/example/runtime.jar",
    };
    const bindings = try std.json.Stringify.valueAlloc(ar, entries, .{});
    var parsed_bindings = try std.json.parseFromSlice(std.json.Value, ar, bindings, .{});
    defer parsed_bindings.deinit();
    try receipt.value.object.put(receipt.arena.allocator(), "artifact_bindings", parsed_bindings.value);
    try receipt.value.object.put(receipt.arena.allocator(), "client_jar", .{ .string = "Play.jar" });
    try receipt.value.object.put(receipt.arena.allocator(), "future", .{ .string = "artifact_bindings" });
    const bytes = try std.json.Stringify.valueAlloc(ar, receipt.value, .{});
    try dir.writeFile(io, .{ .sub_path = path, .data = bytes });
}

test "instance transaction accepts producer 4096 artifact receipt and preserves bindings on rename" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    defer fixtureWritable(io, tmp.dir);
    try artifactReceiptFixture(a, io, tmp.dir, 4096);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const old_path = ".minecraft/versions/Play/.vela-loader.json";
    const old_bytes = try tmp.dir.readFileAlloc(io, old_path, a, .limited(receipt_limit));
    defer a.free(old_bytes);
    try std.testing.expect(old_bytes.len > 64 * 1024 and old_bytes.len < receipt_limit);
    var inspected = try testInspectInstalled(a, io, root, fixture_instance, .{});
    defer inspected.deinit();
    var moved = try testRename(a, io, root, inspected.instance, "New", .{});
    defer moved.deinit();
    var proof = try testInspectInstalled(a, io, root, moved.instance, .{});
    defer proof.deinit();
    const changed = try tmp.dir.readFileAlloc(io, ".minecraft/versions/New/.vela-loader.json", a, .limited(receipt_limit));
    defer a.free(changed);
    var parsed = try parseReceipt(a, changed);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("New.jar", try fieldText(parsed.value.object, "client_jar"));
    try std.testing.expectEqualStrings("artifact_bindings", try fieldText(parsed.value.object, "future"));
    const artifacts = parsed.value.object.get("artifact_bindings").?.array.items;
    try std.testing.expectEqual(@as(usize, 4096), artifacts.len);
    try std.testing.expectEqualStrings("libraries/org/example/item-4095/item-4095.jar", try fieldText(artifacts[4095].object, "path"));
    try std.testing.expectEqualStrings("0123456789012345678901234567890123456789", try fieldText(artifacts[0].object, "expected_sha1"));
    try std.testing.expectEqual(@as(i64, 127), artifacts[4095].object.get("producer").?.integer);
    try std.testing.expectEqualStrings("maven/org/example/runtime.jar", try fieldText(artifacts[0].object, "installer_member"));
    const original_path = try std.fmt.allocPrint(a, "{s}/old-receipt", .{moved.recovery_directory.?});
    defer a.free(original_path);
    const recovered = try Dir.cwd().readFileAlloc(io, original_path, a, .limited(receipt_limit));
    defer a.free(recovered);
    try std.testing.expectEqualStrings(old_bytes, recovered);
}

test "instance transaction receipt preflight bounds bytes depth tokens strings and binding count" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const path = ".minecraft/versions/Play/.vela-loader.json";
    try artifactReceiptFixture(a, io, tmp.dir, 4097);
    try std.testing.expectError(error.ResourceLimit, testInspectInstalled(a, io, root, fixture_instance, .{}));
    const too_deep = "{\"unknown\":[[[[[[[[0]]]]]]]]}";
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = too_deep });
    try std.testing.expectError(error.ResourceLimit, testInspectInstalled(a, io, root, fixture_instance, .{}));
    const many = try a.alloc(u8, 2 * 65536 + 10);
    defer a.free(many);
    @memcpy(many[0..6], "{\"x\":[");
    for (0..65536) |index| @memcpy(many[6 + index * 2 ..][0..2], "0,");
    @memcpy(many[6 + 2 * 65536 ..], "0]} ");
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = many });
    try std.testing.expectError(error.ResourceLimit, testInspectInstalled(a, io, root, fixture_instance, .{}));
    try artifactReceiptFixture(a, io, tmp.dir, 0);
    const original = try tmp.dir.readFileAlloc(io, path, a, .limited(receipt_limit));
    defer a.free(original);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, original, .{});
    defer parsed.deinit();
    const long_string: [4097]u8 = @splat('a');
    for ([_]usize{ 4096, 4097 }) |length| {
        try parsed.value.object.put(parsed.arena.allocator(), "unknown", .{ .string = long_string[0..length] });
        const changed = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
        defer a.free(changed);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = changed });
        if (length == 4096) {
            var result = try testInspectInstalled(a, io, root, fixture_instance, .{});
            result.deinit();
        } else try std.testing.expectError(error.ResourceLimit, testInspectInstalled(a, io, root, fixture_instance, .{}));
    }
    const padded = try a.alloc(u8, receipt_limit + 1);
    defer a.free(padded);
    @memset(padded, ' ');
    @memcpy(padded[0..original.len], original);
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = padded[0..receipt_limit] });
    var accepted = try testInspectInstalled(a, io, root, fixture_instance, .{});
    accepted.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = padded });
    try std.testing.expectError(error.MetadataTooLarge, testInspectInstalled(a, io, root, fixture_instance, .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".vela", .{}));
}

test "instance transaction receipt artifacts reject aliases nonflat shapes unsafe paths and hashes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const path = ".minecraft/versions/Play/.vela-loader.json";
    for (0..12) |mode| {
        try artifactReceiptFixture(a, io, tmp.dir, 2);
        const bytes = try tmp.dir.readFileAlloc(io, path, a, .limited(receipt_limit));
        defer a.free(bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
        defer parsed.deinit();
        const ar = parsed.arena.allocator();
        const entries = parsed.value.object.getPtr("artifact_bindings").?.array.items;
        switch (mode) {
            0 => try entries[1].object.put(ar, "path", .{ .string = "libraries/org/example/item-0/item-0.jar" }),
            1 => try entries[1].object.put(ar, "path", .{ .string = "libraries/org/example/ITEM-0/ITEM-0.jar" }),
            2 => try entries[0].object.put(ar, "path", .{ .string = "libraries/../outside.jar" }),
            3 => try entries[0].object.put(ar, "sha256", .{ .string = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" }),
            4 => try entries[0].object.put(ar, "size", .{ .integer = -1 }),
            5 => try entries[0].object.put(ar, "extra", .null),
            6 => try entries[0].object.put(ar, "path", .{ .array = std.json.Array.init(ar) }),
            7 => try parsed.value.object.put(ar, "client_jar", .{ .string = "Other.jar" }),
            8 => try entries[0].object.put(ar, "expected_sha1", .{ .string = "invalid" }),
            9 => try entries[0].object.put(ar, "producer", .{ .integer = -1 }),
            10 => try entries[0].object.put(ar, "producer", .{ .integer = 256 }),
            11 => try entries[0].object.put(ar, "installer_member", .{ .string = "../outside.jar" }),
            else => unreachable,
        }
        const changed = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
        defer a.free(changed);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = changed });
        if (mode < 2) try std.testing.expectError(error.DuplicateArtifactPath, testInspectInstalled(a, io, root, fixture_instance, .{})) else try std.testing.expectError(error.InvalidInstallReceipt, testInspectInstalled(a, io, root, fixture_instance, .{}));
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".vela", .{}));
    }
}

fn artifactAllocationFixture(a: A) !void {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try artifactReceiptFixture(std.testing.allocator, io, tmp.dir, 2);
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var result = try testInspectInstalled(a, io, root, fixture_instance, .{});
    defer result.deinit();
}

fn canonicalFixtureBytes(a: A) ![]u8 {
    var client_hash: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash("base", &client_hash, .{});
    return std.json.Stringify.valueAlloc(a, .{ .id = "26.3", .mainClass = "net.minecraft.client.main.Main", .javaVersion = .{ .component = "java-runtime-delta", .majorVersion = 25 }, .downloads = .{ .client = .{ .url = "https://piston-data.mojang.com/v1/objects/fixture/client.jar", .sha1 = &std.fmt.bytesToHex(&client_hash, .lower), .size = 4 } } }, .{});
}
fn canonicalFixture(io: std.Io, dir: Dir) !void {
    const a = std.testing.allocator;
    const bytes = try canonicalFixtureBytes(a);
    defer a.free(bytes);
    try dir.createDirPath(io, ".minecraft/versions/26.3/mods");
    try dir.createDirPath(io, ".minecraft/versions/26.3/saves/world");
    try dir.writeFile(io, .{ .sub_path = ".minecraft/versions/26.3/26.3.json", .data = bytes });
    try dir.writeFile(io, .{ .sub_path = ".minecraft/versions/26.3/26.3.jar", .data = "base" });
    try dir.writeFile(io, .{ .sub_path = ".minecraft/versions/26.3/mods/keep.jar", .data = "mod" });
    try dir.writeFile(io, .{ .sub_path = ".minecraft/versions/26.3/saves/world/level.dat", .data = "world" });
}
fn canonicalPreparation(a: A, io: std.Io, root: []const u8, cancel: ?*const std.atomic.Value(bool)) !loader.PreparedVanilla {
    const bytes = try canonicalFixtureBytes(a);
    defer a.free(bytes);
    var metadata_hash: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(bytes, &metadata_hash, .{});
    const entries = [_]@import("minecraft/metadata/root.zig").manifest.Entry{.{ .id = "26.3", .kind = "release", .url = "https://piston-meta.mojang.com/v1/packages/fixture/26.3.json", .time = "", .release_time = "", .sha1 = metadata_hash, .compliance_level = null }};
    const Source = struct {
        fn fetch(_: ?*anyopaque, allocator: A, _: std.Io, _: loader.Request) ![]u8 {
            return canonicalFixtureBytes(allocator);
        }
    };
    return loader.prepareVanilla(a, io, .{ .target = .{ .root = root, .instance_id = "canonical-local", .instance_name = "26.3", .version_id = "26.3", .generation = 17, .environment = .{ .os_name = "linux", .arch = "x86_64" } }, .vanilla = .{ .version_id = "26.3", .manifest = .{ .latest = .{ .release = "26.3", .snapshot = "26.3" }, .versions = &entries }, .cancel = cancel }, .fetcher = .{ .fetch = Source.fetch } });
}
const canonical_instance: config.Instance = .{ .id = "canonical-local", .name = "26.3", .minecraft_version = "26.3" };

test "canonical registered-instance inspection requires independent official metadata pin and actual client proof without modifying local files" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try canonicalFixture(io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    try std.testing.expectError(error.MissingInstallReceipt, testInspectInstalled(a, io, root, canonical_instance, .{}));
    var prepared = try canonicalPreparation(a, io, root, null);
    defer prepared.deinit();
    try std.testing.expectEqual(@as(u64, 25), prepared.runtime_major);
    const options: Options = .{ .trusted_vanilla = .{ .prepared = &prepared, .generation = 17, .environment = prepared.target.environment } };
    var inspected = try testInspectInstalled(a, io, root, canonical_instance, options);
    defer inspected.deinit();
    try std.testing.expect(inspected.local_client_verified);
    try inspected.recheckPublication(root);
    try std.testing.expect(inspected.instance.origin == null);
    try std.testing.expectEqualStrings("26.3", inspected.instance.minecraft_version);
    inspected.releasePublicationProof();
    var installed = try testInspectInstalled(a, io, root, inspected.instance, options);
    defer installed.deinit();
    try std.testing.expect(installed.local_client_verified);
    try expectBytes(io, tmp.dir, ".minecraft/versions/26.3/mods/keep.jar", "mod");
    try expectBytes(io, tmp.dir, ".minecraft/versions/26.3/saves/world/level.dat", "world");
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".minecraft/versions/26.3/.vela-instance.json", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".vela", .{}));
    installed.releasePublicationProof();
    try std.testing.expectError(error.MissingInstallReceipt, testRename(a, io, root, inspected.instance, "New", options));
    var wrong = options;
    wrong.trusted_vanilla.?.generation += 1;
    try std.testing.expectError(error.PreparedMetadataGenerationMismatch, testInspectInstalled(a, io, root, canonical_instance, wrong));
    wrong = options;
    wrong.trusted_vanilla.?.environment.os_version = "changed";
    try std.testing.expectError(error.PreparedMetadataMismatch, testInspectInstalled(a, io, root, canonical_instance, wrong));
    var changed_id = canonical_instance;
    changed_id.id = "other-id";
    try std.testing.expectError(error.PreparedMetadataMismatch, testInspectInstalled(a, io, root, changed_id, options));
    var other = std.testing.tmpDir(.{ .iterate = true });
    defer other.cleanup();
    try canonicalFixture(io, other.dir);
    const other_root = try other.dir.realPathFileAlloc(io, ".", a);
    defer a.free(other_root);
    try std.testing.expectError(error.PreparedMetadataMismatch, testInspectInstalled(a, io, other_root, canonical_instance, options));
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/26.3/26.3.jar", .data = "evil" });
    try std.testing.expectError(error.ClientHashMismatch, testInspectInstalled(a, io, root, canonical_instance, options));
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/26.3/26.3.jar", .data = "large" });
    try std.testing.expectError(error.ClientSizeMismatch, testInspectInstalled(a, io, root, canonical_instance, options));
    try tmp.dir.deleteFile(io, ".minecraft/versions/26.3/26.3.jar");
    try tmp.dir.symLink(io, "mods/keep.jar", ".minecraft/versions/26.3/26.3.jar", .{});
    try std.testing.expectError(error.UnsafeFileType, testInspectInstalled(a, io, root, canonical_instance, options));
    try tmp.dir.deleteFile(io, ".minecraft/versions/26.3/26.3.jar");
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/26.3/26.3.jar", .data = "base" });
    const bytes = try canonicalFixtureBytes(a);
    defer a.free(bytes);
    const altered = try a.dupe(u8, bytes);
    defer a.free(altered);
    const major = std.mem.indexOf(u8, altered, "25") orelse return error.InvalidFixture;
    altered[major + 1] = '4';
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/26.3/26.3.json", .data = altered });
    {
        var independent_source = try canonicalPreparation(a, io, root, null);
        defer independent_source.deinit();
        var fresh_source_options = options;
        fresh_source_options.trusted_vanilla.?.prepared = &independent_source;
        try std.testing.expectError(error.PreparedMetadataChanged, testInspectInstalled(a, io, root, canonical_instance, fresh_source_options));
    }
    try std.testing.expectError(error.PreparedMetadataChanged, testInspectInstalled(a, io, root, canonical_instance, options));
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/26.3/26.3.json", .data = bytes });
    @constCast(prepared.sources)[0].bytes = altered;
    try std.testing.expectError(error.PreparedMetadataChanged, testInspectInstalled(a, io, root, canonical_instance, options));
}
fn canonicalAllocationFixture(a: A) !void {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try canonicalFixture(io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var prepared = try canonicalPreparation(a, io, root, null);
    defer prepared.deinit();
    var result = try testInspectInstalled(a, io, root, canonical_instance, .{ .trusted_vanilla = .{ .prepared = &prepared, .generation = 17, .environment = prepared.target.environment } });
    defer result.deinit();
    try std.testing.expect(result.local_client_verified);
    try expectBytes(io, tmp.dir, ".minecraft/versions/26.3/26.3.jar", "base");
}
test "canonical proof allocation failures and cancellation release ownership without writing receipts" {
    try @import("test_allocations").checkAllAllocationFailures(std.testing.allocator, canonicalAllocationFixture, .{});
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try canonicalFixture(io, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var cancel: std.atomic.Value(bool) = .init(true);
    try std.testing.expectError(error.Canceled, canonicalPreparation(a, io, root, &cancel));
    cancel.store(false, .release);
    var prepared = try canonicalPreparation(a, io, root, &cancel);
    defer prepared.deinit();
    cancel.store(true, .release);
    try std.testing.expectError(error.Canceled, testInspectInstalled(a, io, root, canonical_instance, .{ .cancel = &cancel, .trusted_vanilla = .{ .prepared = &prepared, .generation = 17, .environment = prepared.target.environment } }));
    try expectBytes(io, tmp.dir, ".minecraft/versions/26.3/26.3.jar", "base");
}

test "instance transaction artifact receipt allocation failures release typed and alias scratch" {
    try @import("test_allocations").checkAllAllocationFailures(std.testing.allocator, artifactAllocationFixture, .{});
}

const ScopeIoKind = enum { directory_open, directory_stat, file_open, file_stat, read, iterate, create, write, close, rename, delete_file, delete_dir, sync };
const ScopeIoProbe = struct {
    const Leases = @import("instance_leases.zig");
    counts: [@typeInfo(ScopeIoKind).@"enum".field_names.len]usize = @splat(0),
    coordinator: ?*Leases.Coordinator = null,
    mutation: ?*Leases.Mutation = null,
    competing: ?*Leases.Mutation = null,
    id: []const u8 = fixture_instance.id,
    io: ?std.Io = null,
    guard_dir: ?Dir = null,
    checks: usize = 0,
    hook_calls: usize = 0,
    unrelated_launches: usize = 0,
    namespace_blocks: [3]usize = @splat(0),
    gate_unavailable: bool = false,
    admission_failed: bool = false,
    hook_failed: bool = false,

    fn count(self: *const ScopeIoProbe, kind: ScopeIoKind) usize {
        return self.counts[@backingInt(kind)];
    }
    fn total(self: *const ScopeIoProbe) usize {
        var n: usize = 0;
        for (self.counts) |value| n += value;
        return n;
    }
    fn observe(self: *ScopeIoProbe, kind: ScopeIoKind) void {
        self.counts[@backingInt(kind)] += 1;
        if (!worlds.transaction_gate.tryLock()) {
            self.gate_unavailable = true;
            return;
        }
        worlds.transaction_gate.unlock(std.testing.io);
        const coordinator = self.coordinator orelse return;
        self.mutation.?.recheck(self.id) catch {
            self.admission_failed = true;
        };
        if (self.competing.?.acquire(self.id)) |_| {
            self.admission_failed = true;
            self.competing.?.release(self.id);
            coordinator.tick();
        } else |err| {
            if (err != error.InstanceBusy) self.admission_failed = true;
        }
        if (coordinator.reserveLaunch(self.id)) |_| {
            self.admission_failed = true;
            coordinator.releaseLaunch();
            coordinator.tick();
        } else |err| {
            if (err != error.InstanceBusy) self.admission_failed = true;
        }
        if (coordinator.reserveLaunch("unrelated-launch")) |_| {
            self.unrelated_launches += 1;
            coordinator.releaseLaunch();
            coordinator.tick();
        } else |_| {
            self.admission_failed = true;
        }
        // All three publisher classes use the real process-wide admission API.
        for (0..self.namespace_blocks.len) |publisher| {
            if (namespace.acquire(std.testing.io)) |token| {
                self.admission_failed = true;
                token.release();
            } else |err| {
                if (err == error.InstanceNamespaceBusy) self.namespace_blocks[publisher] += 1 else self.admission_failed = true;
            }
        }
    }
    fn recheck(context: ?*anyopaque, id: []const u8) anyerror!void {
        const self: *ScopeIoProbe = @ptrCast(@alignCast(context.?));
        self.checks += 1;
        if (!worlds.transaction_gate.tryLock()) return error.CallbackUnderGate;
        worlds.transaction_gate.unlock(std.testing.io);
        try self.mutation.?.recheck(id);
        // The initial lease check precedes namespace admission.
        if (self.checks > 1 and self.guard_dir != null) {
            self.hook_calls += 1;
            _ = directoryStat(self.io.?, self.guard_dir.?) catch {
                self.hook_failed = true;
                return;
            };
        }
    }
};
var scope_io_probe: ?*ScopeIoProbe = null;
fn scopeOpenDir(context: ?*anyopaque, dir: Dir, path: []const u8, options: Dir.OpenOptions) Dir.OpenError!Dir {
    scope_io_probe.?.observe(.directory_open);
    return std.testing.io.vtable.dirOpenDir(context, dir, path, options);
}
fn scopeStatFile(context: ?*anyopaque, dir: Dir, path: []const u8, options: Dir.StatFileOptions) Dir.StatFileError!Stat {
    scope_io_probe.?.observe(.directory_stat);
    return std.testing.io.vtable.dirStatFile(context, dir, path, options);
}
fn scopeOpenFile(context: ?*anyopaque, dir: Dir, path: []const u8, options: Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
    scope_io_probe.?.observe(.file_open);
    return std.testing.io.vtable.dirOpenFile(context, dir, path, options);
}
fn scopeFileStat(context: ?*anyopaque, file: std.Io.File) std.Io.File.StatError!Stat {
    scope_io_probe.?.observe(.file_stat);
    return std.testing.io.vtable.fileStat(context, file);
}
fn scopeRead(context: ?*anyopaque, file: std.Io.File, data: []const []u8, offset: u64) std.Io.File.ReadPositionalError!usize {
    scope_io_probe.?.observe(.read);
    return std.testing.io.vtable.fileReadPositional(context, file, data, offset);
}
fn scopeIterate(context: ?*anyopaque, reader: *Dir.Reader, entries: []Dir.Entry) Dir.Reader.Error!usize {
    scope_io_probe.?.observe(.iterate);
    return std.testing.io.vtable.dirRead(context, reader, entries);
}
fn scopeCreateDir(context: ?*anyopaque, dir: Dir, path: []const u8, permissions: Dir.Permissions) Dir.CreateDirError!void {
    scope_io_probe.?.observe(.create);
    return std.testing.io.vtable.dirCreateDir(context, dir, path, permissions);
}
fn scopeCreateFile(context: ?*anyopaque, dir: Dir, path: []const u8, options: Dir.CreateFileOptions) std.Io.File.OpenError!std.Io.File {
    scope_io_probe.?.observe(.create);
    return std.testing.io.vtable.dirCreateFile(context, dir, path, options);
}
fn scopeWrite(context: ?*anyopaque, file: std.Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
    scope_io_probe.?.observe(.write);
    return std.testing.io.vtable.fileWritePositional(context, file, header, data, splat, offset);
}
fn scopeCloseDirs(context: ?*anyopaque, dirs: []const Dir) void {
    scope_io_probe.?.observe(.close);
    std.testing.io.vtable.dirClose(context, dirs);
}
fn scopeCloseFiles(context: ?*anyopaque, files: []const std.Io.File) void {
    scope_io_probe.?.observe(.close);
    std.testing.io.vtable.fileClose(context, files);
}
fn scopeRename(context: ?*anyopaque, old_dir: Dir, old_path: []const u8, new_dir: Dir, new_path: []const u8) Dir.RenamePreserveError!void {
    scope_io_probe.?.observe(.rename);
    return std.testing.io.vtable.dirRenamePreserve(context, old_dir, old_path, new_dir, new_path);
}
fn scopeDeleteFile(context: ?*anyopaque, dir: Dir, path: []const u8) Dir.DeleteFileError!void {
    scope_io_probe.?.observe(.delete_file);
    return std.testing.io.vtable.dirDeleteFile(context, dir, path);
}
fn scopeDeleteDir(context: ?*anyopaque, dir: Dir, path: []const u8) Dir.DeleteDirError!void {
    scope_io_probe.?.observe(.delete_dir);
    return std.testing.io.vtable.dirDeleteDir(context, dir, path);
}
fn scopeSync(context: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
    scope_io_probe.?.observe(.sync);
    return std.testing.io.vtable.fileSync(context, file);
}
fn scopeIoVtable() std.Io.VTable {
    var vtable = std.testing.io.vtable.*;
    vtable.dirOpenDir = scopeOpenDir;
    vtable.dirStatFile = scopeStatFile;
    vtable.dirOpenFile = scopeOpenFile;
    vtable.fileStat = scopeFileStat;
    vtable.fileReadPositional = scopeRead;
    vtable.dirRead = scopeIterate;
    vtable.dirCreateDir = scopeCreateDir;
    vtable.dirCreateFile = scopeCreateFile;
    vtable.fileWritePositional = scopeWrite;
    vtable.dirClose = scopeCloseDirs;
    vtable.fileClose = scopeCloseFiles;
    vtable.dirRenamePreserve = scopeRename;
    vtable.dirDeleteFile = scopeDeleteFile;
    vtable.dirDeleteDir = scopeDeleteDir;
    vtable.fileSync = scopeSync;
    return vtable;
}

test "cold instance transaction APIs require stable scope before any filesystem or namespace admission" {
    const a = std.testing.allocator;
    var probe: ScopeIoProbe = .{};
    scope_io_probe = &probe;
    defer scope_io_probe = null;
    const vtable = scopeIoVtable();
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    const token = try namespace.acquire(io);
    defer token.release();
    // Missing scope takes precedence even with a held namespace and unavailable gate.
    try std.testing.expect(worlds.transaction_gate.tryLock());
    defer worlds.transaction_gate.unlock(io);
    for ([_]Options{ .{}, .{ .namespace_token = token } }) |options| {
        try std.testing.expectError(error.MissingStableScope, inspectInstalled(a, io, "/no-scope-io", fixture_instance, options));
        try std.testing.expectError(error.MissingStableScope, rename(a, io, "/no-scope-io", fixture_instance, "New", options));
        try std.testing.expectError(error.MissingStableScope, remove(a, io, "/no-scope-io", fixture_instance, options));
    }
    try std.testing.expectEqual(@as(usize, 0), probe.total());
}

test "cold instance transaction APIs reject dynamic guards before lease namespace and filesystem work" {
    const leases = @import("instance_leases.zig");
    const GuardCounter = struct {
        fn called(context: ?*anyopaque, _: []const u8) bool {
            const calls: *usize = @ptrCast(@alignCast(context.?));
            calls.* += 1;
            return false;
        }
    };
    const NamespaceState = enum { free, busy, lost };
    const a = std.testing.allocator;
    const real_io = std.testing.io;
    for ([_]bool{ false, true }) |gate_busy| {
        for ([_]NamespaceState{ .free, .busy, .lost }) |state| {
            var coordinator = leases.Coordinator.init(real_io);
            const mutation = coordinator.mutation(0);
            try mutation.acquire(fixture_instance.id);
            defer {
                mutation.release(fixture_instance.id);
                coordinator.tick();
            }
            var held: ?namespace.Token = null;
            var borrowed: ?namespace.Token = null;
            switch (state) {
                .free => {},
                .busy => held = try namespace.acquire(real_io),
                .lost => {
                    const stale = try namespace.acquire(real_io);
                    stale.release();
                    try std.testing.expectError(error.InstanceNamespaceLeaseLost, stale.recheck());
                    borrowed = stale;
                },
            }
            defer if (held) |token| token.release();
            var probe: ScopeIoProbe = .{ .mutation = mutation };
            scope_io_probe = &probe;
            defer scope_io_probe = null;
            const vtable = scopeIoVtable();
            const io: std.Io = .{ .userdata = real_io.userdata, .vtable = &vtable };
            var guard_calls: usize = 0;
            const lease: LeaseCheck = .{ .context = &probe, .recheck = ScopeIoProbe.recheck };
            const options: Options = .{
                .lease = lease,
                .namespace_token = borrowed,
                .guard = .{ .context = &guard_calls, .is_running = GuardCounter.called },
            };
            if (gate_busy) try std.testing.expect(worlds.transaction_gate.tryLock());
            defer if (gate_busy) worlds.transaction_gate.unlock(real_io);
            try std.testing.expectError(error.UnsupportedInstanceGuard, inspectInstalled(a, io, "/no-guard-io", fixture_instance, options));
            try std.testing.expectError(error.UnsupportedInstanceGuard, rename(a, io, "/no-guard-io", fixture_instance, "New", options));
            try std.testing.expectError(error.UnsupportedInstanceGuard, remove(a, io, "/no-guard-io", fixture_instance, options));
            try std.testing.expectError(error.UnsupportedInstanceGuard, inspectInstalledLeased(a, io, "/no-guard-io", fixture_instance, options, lease));
            var unscoped = options;
            unscoped.lease = null;
            try std.testing.expectError(error.MissingStableScope, inspectInstalled(a, io, "/no-guard-io", fixture_instance, unscoped));
            try std.testing.expectEqual(@as(usize, 0), guard_calls);
            try std.testing.expectEqual(@as(usize, 0), probe.checks);
            try std.testing.expectEqual(@as(usize, 0), probe.total());
        }
    }
}

test "instance transaction actual filesystem and hook IO retain Coordinator lease and namespace outside gate" {
    const leases = @import("instance_leases.zig");
    const a = std.testing.allocator;
    const real_io = std.testing.io;
    for ([_]TestCall{ .inspect_installed, .rename_instance, .remove_instance }) |call| {
        for ([_]bool{ false, true }) |borrowed| {
            var tmp = std.testing.tmpDir(.{ .iterate = true });
            defer tmp.cleanup();
            defer fixtureWritable(real_io, tmp.dir);
            try flattenedFixture(real_io, tmp.dir, .fabric);
            const root = try tmp.dir.realPathFileAlloc(real_io, ".", a);
            defer a.free(root);
            var coordinator = leases.Coordinator.init(real_io);
            const mutation = coordinator.mutation(0);
            const competing = coordinator.mutation(1);
            try mutation.acquire(fixture_instance.id);
            defer {
                mutation.release(fixture_instance.id);
                coordinator.tick();
            }
            const token: ?namespace.Token = if (borrowed) try namespace.acquire(real_io) else null;
            defer if (token) |held| held.release();
            var probe: ScopeIoProbe = .{ .coordinator = &coordinator, .mutation = mutation, .competing = competing, .guard_dir = tmp.dir };
            scope_io_probe = &probe;
            defer scope_io_probe = null;
            const vtable = scopeIoVtable();
            const io: std.Io = .{ .userdata = real_io.userdata, .vtable = &vtable };
            probe.io = io;
            const options: Options = .{
                .lease = .{ .context = &probe, .recheck = ScopeIoProbe.recheck },
                .namespace_token = token,
            };
            var result = try switch (call) {
                .inspect_installed => inspectInstalledLeased(a, io, root, fixture_instance, options, options.lease.?),
                .rename_instance => rename(a, io, root, fixture_instance, "New", options),
                .remove_instance => remove(a, io, root, fixture_instance, options),
            };
            defer result.deinit();
            try std.testing.expectEqual(@as(usize, if (call == .inspect_installed) 2 else 3), probe.checks);
            try std.testing.expectEqual(probe.checks - 1, probe.hook_calls);
            try std.testing.expect(!probe.gate_unavailable and !probe.admission_failed and !probe.hook_failed);
            for ([_]ScopeIoKind{ .directory_open, .directory_stat, .file_open, .file_stat, .read, .iterate, .close }) |kind| {
                try std.testing.expect(probe.count(kind) > 0);
            }
            if (call == .rename_instance) {
                for ([_]ScopeIoKind{ .create, .write, .rename, .sync }) |kind| try std.testing.expect(probe.count(kind) > 0);
            } else if (call == .remove_instance) {
                for ([_]ScopeIoKind{ .create, .write, .delete_file, .delete_dir, .sync }) |kind| try std.testing.expect(probe.count(kind) > 0);
                try tmp.dir.access(real_io, ".vela/" ++ deletion.filename, .{});
            }
            try std.testing.expect(probe.unrelated_launches > 0);
            for (probe.namespace_blocks) |count| try std.testing.expect(count > 0);
            try mutation.recheck(fixture_instance.id);
            if (token) |held| {
                try held.recheck();
                try std.testing.expectError(error.InstanceNamespaceBusy, namespace.acquire(real_io));
            } else {
                const available = try namespace.acquire(real_io);
                available.release();
            }
        }
    }
}

test "cold instance transaction APIs reject busy namespace and lost borrowed stamps before actual IO" {
    const leases = @import("instance_leases.zig");
    const a = std.testing.allocator;
    var coordinator = leases.Coordinator.init(std.testing.io);
    const mutation = coordinator.mutation(0);
    try mutation.acquire(fixture_instance.id);
    defer {
        mutation.release(fixture_instance.id);
        coordinator.tick();
    }
    const held = try namespace.acquire(std.testing.io);
    defer held.release();
    var probe: ScopeIoProbe = .{ .mutation = mutation };
    scope_io_probe = &probe;
    defer scope_io_probe = null;
    const vtable = scopeIoVtable();
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    const lease: LeaseCheck = .{ .context = &probe, .recheck = ScopeIoProbe.recheck };
    const lost: namespace.Token = .{ .io = io, .generation = 0 };
    for ([_]Options{ .{ .lease = lease }, .{ .lease = lease, .namespace_token = lost } }, 0..) |options, index| {
        const expected = if (index == 0) error.InstanceNamespaceBusy else error.InstanceNamespaceLeaseLost;
        try std.testing.expectError(expected, inspectInstalled(a, io, "/no-namespace-io", fixture_instance, options));
        try std.testing.expectError(expected, rename(a, io, "/no-namespace-io", fixture_instance, "New", options));
        try std.testing.expectError(expected, remove(a, io, "/no-namespace-io", fixture_instance, options));
        try std.testing.expectEqual(@as(usize, 0), probe.total());
        try held.recheck();
    }
    try std.testing.expectEqual(@as(usize, 6), probe.checks);
}

test "canonical inspection retains owning namespace through publication recheck and all returned proof closes" {
    const leases = @import("instance_leases.zig");
    const a = std.testing.allocator;
    const real_io = std.testing.io;
    for ([_]bool{ false, true }) |installed| {
        for ([_]bool{ false, true }) |borrowed| {
            for ([_]bool{ false, true }) |full_cleanup| {
                var tmp = std.testing.tmpDir(.{ .iterate = true });
                defer tmp.cleanup();
                try canonicalFixture(real_io, tmp.dir);
                const root = try tmp.dir.realPathFileAlloc(real_io, ".", a);
                defer a.free(root);
                var prepared = try canonicalPreparation(a, real_io, root, null);
                defer prepared.deinit();
                var coordinator = leases.Coordinator.init(real_io);
                const mutation = coordinator.mutation(0);
                const competing = coordinator.mutation(1);
                try mutation.acquire(canonical_instance.id);
                defer {
                    mutation.release(canonical_instance.id);
                    coordinator.tick();
                }
                const token: ?namespace.Token = if (borrowed) try namespace.acquire(real_io) else null;
                defer if (token) |held| held.release();
                var probe: ScopeIoProbe = .{
                    .coordinator = &coordinator,
                    .mutation = mutation,
                    .competing = competing,
                    .id = canonical_instance.id,
                    .guard_dir = tmp.dir,
                };
                scope_io_probe = &probe;
                defer scope_io_probe = null;
                const vtable = scopeIoVtable();
                const io: std.Io = .{ .userdata = real_io.userdata, .vtable = &vtable };
                probe.io = io;
                const options: Options = .{
                    .lease = .{ .context = &probe, .recheck = ScopeIoProbe.recheck },
                    .namespace_token = token,
                    // The existing cleanup variants exercise both namespace modes.
                    .worker_checks = full_cleanup,
                    .trusted_vanilla = .{ .prepared = &prepared, .generation = 17, .environment = prepared.target.environment },
                };
                var result = try if (installed)
                    inspectInstalledLeased(a, io, root, canonical_instance, options, options.lease.?)
                else
                    inspectInstalled(a, io, root, canonical_instance, options);
                var result_live = true;
                defer if (result_live) result.deinit();
                try std.testing.expect(result.publication_proof != null);
                try std.testing.expectEqual(!borrowed, result.owned_ns != null);
                try std.testing.expectEqual(@as(usize, 2), probe.checks);
                try std.testing.expectEqual(probe.checks - 1, probe.hook_calls);
                try std.testing.expectError(error.InstanceNamespaceBusy, namespace.acquire(real_io));
                const stats_before = probe.count(.file_stat) + probe.count(.directory_stat);
                try result.recheckPublication(root);
                try std.testing.expect(probe.count(.file_stat) + probe.count(.directory_stat) > stats_before);
                const closes_before = probe.count(.close);
                if (full_cleanup) {
                    result.deinit();
                    result_live = false;
                } else {
                    result.releasePublicationProof();
                    try std.testing.expect(result.publication_proof == null and result.owned_ns == null);
                }
                try std.testing.expect(probe.count(.close) > closes_before);
                try std.testing.expect(!probe.gate_unavailable and !probe.admission_failed and !probe.hook_failed);
                try std.testing.expect(probe.unrelated_launches > 0);
                for (probe.namespace_blocks) |count| try std.testing.expect(count > 0);
                try std.testing.expectEqual(@as(usize, 2), probe.checks);
                try mutation.recheck(canonical_instance.id);
                if (token) |held| {
                    try held.recheck();
                    try std.testing.expectError(error.InstanceNamespaceBusy, namespace.acquire(real_io));
                } else {
                    const available = try namespace.acquire(real_io);
                    available.release();
                }
            }
        }
    }
}
