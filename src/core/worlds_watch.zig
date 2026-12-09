//! Non-blocking filesystem watcher for an instance's saves directory and world folders.
//! Uses Linux inotify when available; degrades cleanly to a no-op on other platforms.
const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");
const instances = @import("instances.zig");
const worlds = @import("worlds.zig");
const A = std.mem.Allocator;

pub const Watcher = struct {
    fd: i32 = -1,

    pub fn deinit(self: *Watcher) void {
        if (builtin.os.tag == .linux) {
            if (self.fd >= 0) {
                _ = std.os.linux.close(self.fd);
                self.fd = -1;
            }
        }
    }

    pub fn isActive(self: *const Watcher) bool {
        return builtin.os.tag == .linux and self.fd >= 0;
    }

    /// Rebuild watches for the selected instance's saves directory and known world folders.
    /// Call after a scan finishes so probe-induced close events are discarded with the old fd.
    pub fn sync(self: *Watcher, allocator: A, paths: *const instances.Paths, instance: config.Instance, world_list: []const worlds.World) void {
        self.deinit();
        if (builtin.os.tag != .linux) return;
        const linux = std.os.linux;
        const rc = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return;
        const fd: i32 = @intCast(rc);
        var watched: usize = 0;

        const saves_mask: u32 = linux.IN.CREATE | linux.IN.DELETE | linux.IN.MOVED_FROM | linux.IN.MOVED_TO | linux.IN.DELETE_SELF;
        const world_mask: u32 = linux.IN.CREATE | linux.IN.DELETE | linux.IN.MODIFY | linux.IN.CLOSE_WRITE | linux.IN.MOVED_FROM | linux.IN.MOVED_TO;

        if (addWatchPath(allocator, fd, &.{ paths.minecraft, "versions", instance.name, "saves" }, saves_mask)) {
            watched += 1;
            for (world_list) |world| {
                if (addWatchPath(allocator, fd, &.{ paths.minecraft, "versions", instance.name, "saves", world.folder }, world_mask)) {
                    watched += 1;
                }
            }
        } else if (addWatchPath(allocator, fd, &.{ paths.minecraft, "versions", instance.name }, linux.IN.CREATE | linux.IN.MOVED_TO)) {
            watched += 1;
        }

        if (watched == 0) {
            _ = linux.close(fd);
            return;
        }
        self.fd = fd;
    }

    /// Drain pending events without blocking. Returns true if at least one change was observed.
    pub fn poll(self: *Watcher) bool {
        if (builtin.os.tag != .linux or self.fd < 0) return false;
        const linux = std.os.linux;
        var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        var changed = false;
        while (true) {
            const rc = linux.read(self.fd, &buf, buf.len);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) break;
                    changed = true;
                },
                .AGAIN => break,
                .INTR => continue,
                else => break,
            }
        }
        return changed;
    }
};

fn addWatchPath(allocator: A, fd: i32, parts: []const []const u8, mask: u32) bool {
    if (builtin.os.tag != .linux) return false;
    const joined = std.fs.path.join(allocator, parts) catch return false;
    defer allocator.free(joined);
    const path_z = allocator.dupeSentinel(u8, joined, 0) catch return false;
    defer allocator.free(path_z);
    const rc = std.os.linux.inotify_add_watch(fd, path_z.ptr, mask);
    return std.os.linux.errno(rc) == .SUCCESS;
}

test "worlds watcher detects world folder file changes on linux" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    try tmp.dir.createDirPath(io, ".minecraft/versions/Owner/saves/world-a");
    var paths = try instances.Paths.init(a, io, root);
    defer paths.deinit();
    const instance: config.Instance = .{ .id = "owner", .name = "Owner", .minecraft_version = "1.21" };
    const world_items = [_]worlds.World{.{
        .folder = "world-a",
        .directory = "world-a",
        .metadata = .{},
        .metadata_status = .valid,
        .access = .available,
        .modified_ms = 0,
    }};

    var watcher: Watcher = .{};
    defer watcher.deinit();
    watcher.sync(a, &paths, instance, &world_items);
    try std.testing.expect(watcher.isActive());
    try std.testing.expect(!watcher.poll());

    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Owner/saves/world-a/session.lock", .data = "12345678" });
    try std.testing.expect(watcher.poll());
    try std.testing.expect(!watcher.poll());
}
