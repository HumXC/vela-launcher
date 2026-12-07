const std = @import("std");
const w = @import("worlds.zig");
const instances = @import("instances.zig");
const instance_leases = @import("instance_leases.zig");
const config = @import("config.zig");
const compression = @import("nbt_compression");
const a = std.testing.allocator;
const io = std.testing.io;
const one: config.Instance = .{ .id = "one", .name = "One", .minecraft_version = "1.21" };
const two: config.Instance = .{ .id = "two", .name = "Two", .minecraft_version = "1.21" };
const plain = "\x0a\x00\x00\x0a\x00\x04Data\x08\x00\x09LevelName\x00\x05Hello\x04\x00\x0aLastPlayed\x00\x00\x00\x00\x00\x00\x03\xe8\x03\x00\x08GameType\x00\x00\x00\x01\x00\x00";
fn write(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
    const f = try dir.createFile(io, path, .{});
    defer f.close(io);
    try f.writePositionalAll(io, data, 0);
}
fn fixturePaths(tmp: std.testing.TmpDir) !instances.Paths {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &buf);
    return instances.Paths.init(a, io, buf[0..len]);
}
test "world metadata Java gzip CRC and malformed documents" {
    const gzip = try compression.compress(a, plain, .gzip, 1024 * 1024);
    defer a.free(gzip);
    var m = try w.parseLevelDat(a, gzip);
    defer m.deinit(a);
    try std.testing.expectEqualStrings("Hello", m.level_name.?);
    try std.testing.expectEqual(@as(i64, 1000), m.last_played_ms.?);
    try std.testing.expectEqual(@as(i32, 1), m.game_type.?);
    gzip[gzip.len - 8] ^= 1;
    try std.testing.expectError(error.InvalidGzipChecksum, w.parseLevelDat(a, gzip));
    try std.testing.expectError(error.InvalidLevelDat, w.parseLevelDat(a, "corrupt"));
}
test "world listing normal missing corrupt and portable names" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths = try fixturePaths(tmp);
    defer paths.deinit();
    var coordinator = instance_leases.Coordinator.init(io);
    const gzip = try compression.compress(a, plain, .gzip, 1024 * 1024);
    defer a.free(gzip);
    try write(tmp.dir, ".minecraft/versions/One/saves/Normal/level.dat", gzip);
    try write(tmp.dir, ".minecraft/versions/One/saves/Corrupt/level.dat", "invalid");
    try write(tmp.dir, ".minecraft/versions/One/saves/Missing/region/data", "world");
    var result = try w.list(a, io, &paths, one, null, .{ .scope = coordinator.worldScope(3) });
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 3), result.items.len);
    var valid: usize = 0;
    var corrupt: usize = 0;
    var missing: usize = 0;
    for (result.items) |world| switch (world.metadata_status) {
        .valid => valid += 1,
        .corrupt => corrupt += 1,
        .missing => missing += 1,
        else => return error.UnexpectedStatus,
    };
    try std.testing.expectEqual(@as(usize, 1), valid);
    try std.testing.expectEqual(@as(usize, 1), corrupt);
    try std.testing.expectEqual(@as(usize, 1), missing);
    for ([_][]const u8{ "../escape", "CON", "x/y", "x\\y", ".vela-worlds", "" }) |bad| try std.testing.expect(!w.validFolder(bad));
}
test "world backup restore copy rename delete recovery and guards" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths = try fixturePaths(tmp);
    defer paths.deinit();
    var coordinator = instance_leases.Coordinator.init(io);
    try write(tmp.dir, ".minecraft/versions/One/saves/World/region/data", "world payload");
    try tmp.dir.createDirPath(io, ".minecraft/versions/Two");
    const ref: w.WorldRef = .{ .instance = one, .folder = "World" };
    const target: w.WorldRef = .{ .instance = two, .folder = "Copied" };
    try std.testing.expectError(error.InstanceRunning, w.copy(a, io, &paths, ref, target, .{ .scope = coordinator.worldScope(3), .guard = .{ .running_ids = &.{"one"} } }));
    try std.testing.expectError(error.InstanceRunning, w.copy(a, io, &paths, ref, target, .{ .scope = coordinator.worldScope(3), .guard = .{ .running_ids = &.{"two"} } }));
    var backup = try w.backup(a, io, &paths, ref, .{ .scope = coordinator.worldScope(3) });
    defer backup.deinit();
    try std.testing.expectEqual(.committed, backup.state);
    var copied = try w.copy(a, io, &paths, ref, target, .{ .scope = coordinator.worldScope(3) });
    defer copied.deinit();
    try std.testing.expectEqual(.committed, copied.state);
    try std.testing.expectError(error.ConfirmationRequired, w.copy(a, io, &paths, ref, target, .{ .scope = coordinator.worldScope(3) }));
    var renamed = try w.rename(a, io, &paths, target, "Renamed", .{ .scope = coordinator.worldScope(3) });
    defer renamed.deinit();
    try std.testing.expectEqual(.committed, renamed.state);
    try std.testing.expectError(error.ConfirmationRequired, w.delete(a, io, &paths, ref, .{ .scope = coordinator.worldScope(3) }));
    var deleted = try w.delete(a, io, &paths, ref, .{ .scope = coordinator.worldScope(3), .confirmed_destructive = true });
    defer deleted.deinit();
    try std.testing.expectEqual(.committed, deleted.state);
    var restored = try w.restore(a, io, &paths, .{ .instance = one, .id = deleted.recovery_id }, ref, .{ .scope = coordinator.worldScope(3) });
    defer restored.deinit();
    try std.testing.expectEqual(.committed, restored.state);
}

test "display rename preserves full document and UTF-8 plus recovery" {
    const nbt = @import("nbt");
    const gzip = try compression.compress(a, plain, .gzip, 1024 * 1024);
    defer a.free(gzip);
    const changed = try @import("worlds_metadata.zig").rewrite(a, gzip, "M\xc3\xbcnchen");
    defer a.free(changed);
    var opts: nbt.Options = .java;
    opts.compression = .gzip;
    opts.reject_trailing_bytes = true;
    var doc = try nbt.parse(a, changed, opts);
    defer doc.deinit(a);
    const data = doc.root.compound.get("Data").?.compound;
    try std.testing.expectEqualStrings("M\xc3\xbcnchen", data.get("LevelName").?.string);
    try std.testing.expectEqual(@as(i32, 1), data.get("GameType").?.int);
    try std.testing.expectEqual(@as(i64, 1000), data.get("LastPlayed").?.long);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths = try fixturePaths(tmp);
    defer paths.deinit();
    var coordinator = instance_leases.Coordinator.init(io);
    try write(tmp.dir, ".minecraft/versions/One/saves/World/level.dat", gzip);
    const ref: w.WorldRef = .{ .instance = one, .folder = "World" };
    var outcome = try w.renameDisplayName(a, io, &paths, ref, "M\xc3\xbcnchen", .{ .scope = coordinator.worldScope(3), .confirmed_destructive = true });
    defer outcome.deinit();
    try std.testing.expectEqual(.committed, outcome.state);
    var listing = try w.list(a, io, &paths, one, null, .{ .scope = coordinator.worldScope(3) });
    defer listing.deinit();
    try std.testing.expectEqualStrings("M\xc3\xbcnchen", listing.items[0].metadata.level_name.?);
    var restored = try w.restore(a, io, &paths, .{ .instance = one, .id = outcome.recovery_id }, .{ .instance = one, .folder = "Original" }, .{ .scope = coordinator.worldScope(3) });
    defer restored.deinit();
    try std.testing.expectEqual(.committed, restored.state);
}
const Cancel = struct {
    value: bool = false,
    fn canceled(p: ?*anyopaque) bool {
        return (@as(*Cancel, @ptrCast(@alignCast(p.?)))).value;
    }
    fn progress(p: ?*anyopaque, _: usize, _: u64) void {
        (@as(*Cancel, @ptrCast(@alignCast(p.?)))).value = true;
    }
    fn committed(p: ?*anyopaque) void {
        (@as(*Cancel, @ptrCast(@alignCast(p.?)))).value = true;
    }
};
test "cancel bounds unsafe links and integrity failure leave worlds untouched" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths = try fixturePaths(tmp);
    defer paths.deinit();
    var coordinator = instance_leases.Coordinator.init(io);
    try write(tmp.dir, ".minecraft/versions/One/saves/World/region/data", "world payload");
    try tmp.dir.createDirPath(io, ".minecraft/versions/Two");
    const ref: w.WorldRef = .{ .instance = one, .folder = "World" };
    const target: w.WorldRef = .{ .instance = two, .folder = "Target" };
    var cancel: Cancel = .{};
    try std.testing.expectError(error.Canceled, w.copy(a, io, &paths, ref, target, .{ .scope = coordinator.worldScope(3), .hooks = .{ .context = &cancel, .canceled = Cancel.canceled, .progress = Cancel.progress } }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".minecraft/versions/Two/saves/Target", .{}));
    try std.testing.expectError(error.ResourceLimit, w.backup(a, io, &paths, ref, .{ .scope = coordinator.worldScope(3), .limits = .{ .max_bytes = 1 } }));
    try std.testing.expectError(error.ResourceLimit, w.backup(a, io, &paths, ref, .{ .scope = coordinator.worldScope(3), .limits = .{ .max_files = 1 } }));
    try std.testing.expectError(error.ResourceLimit, w.backup(a, io, &paths, ref, .{ .scope = coordinator.worldScope(3), .limits = .{ .max_depth = 0 } }));
    var backed = try w.backup(a, io, &paths, ref, .{ .scope = coordinator.worldScope(3) });
    defer backed.deinit();
    const corrupt_path = try std.fmt.allocPrint(a, ".minecraft/versions/One/saves/.vela-worlds/{s}/payload/region/data", .{backed.recovery_id});
    defer a.free(corrupt_path);
    try write(tmp.dir, corrupt_path, "tampered");
    try std.testing.expectError(error.IntegrityMismatch, w.restore(a, io, &paths, .{ .instance = one, .id = backed.recovery_id }, target, .{ .scope = coordinator.worldScope(3) }));
    try tmp.dir.symLink(io, "region/data", ".minecraft/versions/One/saves/World/link", .{});
    try std.testing.expectError(error.UnsafeFileType, w.backup(a, io, &paths, ref, .{ .scope = coordinator.worldScope(3) }));
}
