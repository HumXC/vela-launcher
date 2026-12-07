const std = @import("std");
const archive = @import("safe_archive.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const eq = std.testing.expectEqual;

fn fixture(name: []const u8) ![]u8 {
    const root = try std.testing.environ.getAlloc(a, "SAFE_ARCHIVE_FIXTURES");
    defer a.free(root);
    return std.fs.path.join(a, &.{ root, name });
}
fn format(name: []const u8) archive.Format {
    return if (std.mem.endsWith(u8, name, ".zip")) .zip else .tar_gz;
}
fn failure(name: []const u8, wanted: ?anyerror, limits: archive.Limits) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try fixture(name);
    defer a.free(path);
    if (archive.extract(a, io, path, tmp.dir, format(name), limits, null)) |result| {
        var owned = result;
        owned.deinit(a);
        return error.ExpectedExtractionFailure;
    } else |err| {
        if (wanted) |expected| try eq(expected, err);
    }
}

test "ZIP store/deflate and tar.gz extract regular Java files and executable permissions" {
    for ([_][]const u8{ "good.zip", "stored.zip", "good.tgz" }) |name| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try fixture(name);
        defer a.free(path);
        var result = try archive.extract(a, io, path, tmp.dir, format(name), .{}, null);
        defer result.deinit(a);
        try eq(@as(u64, 30), result.total_bytes);
        try eq(@as(usize, 4), result.entries.len);
        var buffer: [64]u8 = undefined;
        try std.testing.expectEqualStrings("java executable", try tmp.dir.readFile(io, "jdk/bin/java", &buffer));
        const file = try tmp.dir.openFile(io, "jdk/bin/java", .{});
        defer file.close(io);
        const stat = try file.stat(io);
        try eq(std.Io.File.Kind.file, stat.kind);
        if (comptime std.Io.File.Permissions.has_executable_bit) try eq(@as(std.posix.mode_t, 0o755), stat.permissions.toMode() & 0o7777);
    }
}

test "archive paths reject traversal absolute drives separators aliases and collisions" {
    for ([_][]const u8{ "traversal.zip", "absolute.zip", "drive.zip", "mixed.zip", "reserved.zip", "trailing.zip", "empty-component.zip", "ads.zip", "traversal.tgz", "absolute.tgz" }) |name| try failure(name, error.UnsafeArchivePath, .{});
    try failure("reservedspace.zip", error.UnsafeArchivePath, .{});
    try failure("collision.zip", error.ArchiveCaseCollision, .{});
    try failure("collision.tgz", error.ArchiveCaseCollision, .{});
    try failure("duplicate.zip", error.DuplicateArchivePath, .{});
    try failure("conflict.zip", error.ArchivePathConflict, .{});
}

test "links special files and privilege bits are rejected" {
    for ([_][]const u8{ "symlink.zip", "symlink.tgz", "hardlink.tgz" }) |name| try failure(name, error.UnsafeArchiveLinkTarget, .{});
    for ([_][]const u8{ "device.zip", "device.tgz", "fifo.tgz" }) |name| try failure(name, error.UnsupportedArchiveSpecialFile, .{});
    try failure("setuid.zip", error.UnsafeArchivePermissions, .{});
}

