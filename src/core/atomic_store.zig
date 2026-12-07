//! Shared durable file and directory synchronization primitives for `src/core/`.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Dir = Io.Dir;

/// Windows has no portable directory barrier; callers must account for reduced durability.
pub const directory_sync_supported = builtin.os.tag != .windows;

pub fn privatePermissions(directory: bool) Io.File.Permissions {
    if (builtin.os.tag == .windows) return .default_file;
    return .fromMode(if (directory) 0o700 else 0o600);
}

pub fn syncDir(io: Io, dir: Dir) !void {
    if (!directory_sync_supported) return;
    const file: Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    try file.sync(io);
}

pub const WriteMode = enum { replace, preserve };

pub const WriteOptions = struct {
    mode: WriteMode = .replace,
    private: bool = true,
};

/// Atomically writes `bytes` to `dir/name` using a sibling temporary file, fsync,
/// rename (or preserve-rename), and directory fsync on POSIX.
pub fn writeAtomic(io: Io, dir: Dir, name: []const u8, bytes: []const u8, options: WriteOptions) !void {
    var nonce: [12]u8 = undefined;
    try Io.randomSecure(io, &nonce);
    var temp_buf: [64]u8 = undefined;
    const temp_name = try std.fmt.bufPrint(&temp_buf, ".atomic-{s}.tmp", .{std.fmt.bytesToHex(nonce, .lower)});
    const perms: Io.File.Permissions = if (options.private) privatePermissions(false) else .default_file;
    const file = try dir.createFile(io, temp_name, .{ .exclusive = true, .permissions = perms });
    errdefer dir.deleteFile(io, temp_name) catch {};
    {
        defer file.close(io);
        if (options.private and builtin.os.tag != .windows) try file.setPermissions(io, perms);
        try file.writeStreamingAll(io, bytes);
        try file.sync(io);
    }
    switch (options.mode) {
        .replace => try dir.rename(temp_name, dir, name, io),
        .preserve => try dir.renamePreserve(temp_name, dir, name, io),
    }
    try syncDir(io, dir);
}

test "atomic_store writeAtomic replaces and preserves target files" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try writeAtomic(io, tmp.dir, "state.json", "first", .{ .mode = .preserve });
    try std.testing.expectError(error.PathAlreadyExists, writeAtomic(io, tmp.dir, "state.json", "collision", .{ .mode = .preserve }));
    const kept = try tmp.dir.readFileAlloc(io, "state.json", a, .limited(64));
    defer a.free(kept);
    try std.testing.expectEqualStrings("first", kept);

    try writeAtomic(io, tmp.dir, "state.json", "second", .{ .mode = .replace });
    const updated = try tmp.dir.readFileAlloc(io, "state.json", a, .limited(64));
    defer a.free(updated);
    try std.testing.expectEqualStrings("second", updated);
}
