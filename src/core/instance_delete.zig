//! The single outstanding deletion intent is published before the first unlink and
//! survives until the configuration update and version-directory removal are durable.
const std = @import("std");
const config = @import("config.zig");
const fs = @import("content_fs.zig");
const tree = @import("worlds_tree.zig");
const Io = std.Io;
const A = std.mem.Allocator;
pub const filename = "instance-delete.json";
pub const Inode = @FieldType(Io.File.Stat, "inode");
const max_bytes = 8 * 1024 * 1024;
pub const Key = [64]u8;
pub const Plan = struct {
    schema: u32 = 1,
    instance: config.Instance,
    root: Inode,
    minecraft: Inode,
    versions: Inode,
    source: Inode,
    /// Sorted hexadecimal digests of the authorized directory entries.
    entries: []const u8,
};

pub fn key(parent: Inode, name: []const u8, stat: Io.File.Stat) Key {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(std.mem.asBytes(&parent));
    hash.update(std.mem.asBytes(&stat.inode));
    if (stat.kind == .file) {
        hash.update("F");
        hash.update(std.mem.asBytes(&stat.size));
        const modified: i128 = stat.mtime.nanoseconds;
        const changed: i128 = stat.ctime.nanoseconds;
        hash.update(std.mem.asBytes(&modified));
        hash.update(std.mem.asBytes(&changed));
    } else hash.update("D");
    hash.update(name);
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

pub fn less(_: void, left: Key, right: Key) bool {
    return std.mem.lessThan(u8, &left, &right);
}

/// Removed entries can be absent after interruption. A new or changed entry
/// requires explicit intervention, even inside the original directory inode.
pub fn covers(authorized: []const u8, current: []const Key) bool {
    var offset: usize = 0;
    for (current) |entry| {
        while (offset < authorized.len and std.mem.lessThan(u8, authorized[offset..][0..64], &entry)) offset += 64;
        if (offset == authorized.len or !std.mem.eql(u8, authorized[offset..][0..64], &entry)) return false;
        offset += 64;
    }
    return true;
}

pub fn publish(a: A, io: Io, root: Io.Dir, plan: Plan) !Inode {
    const bytes = try std.json.Stringify.valueAlloc(a, plan, .{});
    defer a.free(bytes);
    if (bytes.len > max_bytes) return error.ResourceLimit;
    const vela = try tree.child(io, root, ".vela", true);
    defer vela.close(io);
    var file = try vela.createFileAtomic(io, filename, .{ .permissions = fs.privatePermissions(false) });
    defer file.deinit(io);
    try file.file.writePositionalAll(io, bytes, 0);
    try file.file.sync(io);
    const inode = (try file.file.stat(io)).inode;
    file.link(io) catch |err| {
        if (err == error.PathAlreadyExists) return error.RecoveryRequired;
        const named = fs.inspectEntry(vela, io, filename) catch return error.RecoveryRequired;
        if (named != null) return error.RecoveryRequired;
        return err;
    };
    tree.syncDir(io, vela) catch return error.RecoveryRequired;
    return inode;
}

pub const Loaded = struct {
    plan: std.json.Parsed(Plan),
    inode: Inode,
    pub fn deinit(self: Loaded) void {
        self.plan.deinit();
    }
};

pub fn load(a: A, io: Io, root_path: []const u8) !?Loaded {
    const root = try tree.openAbsolute(io, root_path);
    defer root.close(io);
    const vela = tree.child(io, root, ".vela", false) catch |err| return if (err == error.FileNotFound) null else err;
    defer vela.close(io);
    const file = fs.openRegular(vela, io, filename) catch |err| return if (err == error.FileNotFound) null else err;
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.size > max_bytes) return error.RecoveryConflict;
    const bytes = try a.alloc(u8, @intCast(stat.size));
    defer a.free(bytes);
    if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.RecoveryConflict;
    const after = try file.stat(io);
    if (after.nlink != 1 or after.size != stat.size or after.ctime.nanoseconds != stat.ctime.nanoseconds) return error.RecoveryConflict;
    const parsed = try std.json.parseFromSlice(Plan, a, bytes, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    const plan = parsed.value;
    if (plan.schema != 1 or plan.entries.len % 64 != 0 or plan.entries.len / 64 > 100_000) return error.RecoveryConflict;
    if (!config.validId(plan.instance.id) or !config.validId(plan.instance.name)) return error.RecoveryConflict;
    return .{ .plan = parsed, .inode = stat.inode };
}

pub fn finish(io: Io, root: Io.Dir, expected: Inode) !void {
    const vela = try tree.child(io, root, ".vela", false);
    defer vela.close(io);
    if (try fs.inspectEntry(vela, io, filename)) |file| {
        if (file.kind != .file or file.nlink != 1 or file.inode != expected) return error.RecoveryConflict;
        try vela.deleteFile(io, filename);
    }
    try tree.syncDir(io, vela);
}
