//! Disk paths for public metadata fetched by independently owned downloader services.
const std = @import("std");
const Io = std.Io;

pub const Namespace = enum {
    loader_catalog,
    version_preview,
    java_metadata,

    fn directory(self: Namespace) []const u8 {
        return switch (self) {
            .loader_catalog => "loader-catalog",
            .version_preview => "version-preview",
            .java_metadata => "java-metadata",
        };
    }
};

/// Returns an owned path, or null to fetch uncached when the directory is unavailable.
pub fn resolve(a: std.mem.Allocator, io: Io, cache_root: ?[]const u8, namespace: Namespace, url: []const u8) (std.mem.Allocator.Error || Io.Cancelable)!?[]u8 {
    const root = cache_root orelse return null;
    const directory = try std.fs.path.join(a, &.{ root, "http", namespace.directory() });
    defer a.free(directory);
    Io.Dir.cwd().createDirPath(io, directory) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(url, &digest, .{});
    const filename = (std.fmt.bytesToHex(digest, .lower) ++ ".json").*;
    return try std.fs.path.join(a, &.{ directory, &filename });
}

test "metadata cache paths preserve namespaces and hash the full URL" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const url = "https://example.invalid/metadata?channel=release";
    const filename = "5f91c43db2926b4dc408fa4e18fc96073391d8e0483a5b5832477e137ab6139b.json";
    for ([_]Namespace{ .loader_catalog, .version_preview, .java_metadata }, [_][]const u8{ "loader-catalog", "version-preview", "java-metadata" }) |namespace, name| {
        const path = (try resolve(a, io, root, namespace, url)).?;
        defer a.free(path);
        const expected = try std.fs.path.join(a, &.{ root, "http", name, filename });
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, path);
        const directory = try Io.Dir.cwd().openDir(io, std.fs.path.dirname(path).?, .{});
        directory.close(io);
    }
}

test "metadata cache skips disabled or unusable directories and propagates allocation failure" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "http", .data = "blocked" });
    try std.testing.expectEqual(@as(?[]u8, null), try resolve(a, io, root, .java_metadata, "url"));
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectEqual(@as(?[]u8, null), try resolve(failing.allocator(), io, null, .java_metadata, "url"));
    try std.testing.expectError(error.OutOfMemory, resolve(failing.allocator(), io, root, .java_metadata, "url"));
}

test "metadata cache propagates cancellation during directory creation" {
    var vtable = std.testing.io.vtable.*;
    vtable.dirCreateDirPath = struct {
        fn cancel(_: ?*anyopaque, _: Io.Dir, _: []const u8, _: Io.Dir.Permissions) Io.Dir.CreateDirPathError!Io.Dir.CreatePathStatus {
            return error.Canceled;
        }
    }.cancel;
    const io: Io = .{ .userdata = null, .vtable = &vtable };
    try std.testing.expectError(error.Canceled, resolve(std.testing.allocator, io, "root", .loader_catalog, "url"));
}
