const std = @import("std");
const java = @import("java_download.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const linux_x64: java.Platform = .{ .os = .linux, .arch = .x64 };
const digest_hex = "0000000000000000000000000000000000000000000000000000000000000000";
const fixture_uuid = "6dc442a7-dd4c-11ea-a8fe-fa163ed8e833";

fn azulFixture(allocator: std.mem.Allocator, major: u8, p: java.Platform) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .package_uuid = fixture_uuid,
        .name = "fixture.tar.gz",
        .product = "zulu",
        .availability_type = "CA",
        .java_version = [_]u16{ major, 0, 1 },
        .download_url = "https://cdn.azul.com/zulu/bin/fixture.tar.gz",
        .java_package_type = "jdk",
        .javafx_bundled = false,
        .crac_supported = false,
        .release_status = "ga",
        .os = @tagName(p.os),
        .lib_c_type = "glibc",
        .arch = if (p.arch == .x64) "x86" else "arm",
        .hw_bitness = @as(u8, 64),
        .archive_type = if (p.os == .windows) "zip" else "tar.gz",
        .sha256_hash = digest_hex,
        .size = @as(u64, 3),
    }, .{});
}

const Fixture = struct {
    metadata: []const u8 = "[]",
    archive_body: []const u8 = "abc",
    catalogue_major: u8 = 21,
    calls: usize = 0,
    extracts: usize = 0,
    canceled: bool = false,
    fail_extract: bool = false,
    bad_path: bool = false,
    not_executable: bool = false,
    cancel_at: ?java.Phase = null,
    progress_seen: bool = false,
    fn transport(self: *Fixture) java.Transport {
        return .{ .context = self, .get = get, .download = download };
    }
    fn extractor(self: *Fixture) java.Extractor {
        return .{ .context = self, .extract = extract };
    }
    fn callbacks(self: *Fixture) java.Hooks {
        return .{ .context = self, .canceled = canceledFn, .progress = progressFn };
    }
    fn canceledFn(context: ?*anyopaque) bool {
        const self: *Fixture = @ptrCast(@alignCast(context.?));
        return self.canceled;
    }
    fn progressFn(context: ?*anyopaque, progress: java.Progress) void {
        const self: *Fixture = @ptrCast(@alignCast(context.?));
        self.progress_seen = true;
        if (self.cancel_at == progress.phase) self.canceled = true;
    }
    fn get(context: *anyopaque, allocator: std.mem.Allocator, url: []const u8, limit: usize, hooks: java.Hooks) ![]u8 {
        const self: *Fixture = @ptrCast(@alignCast(context));
        try hooks.check();
        self.calls += 1;
        if (std.mem.indexOf(u8, url, "?java_version=") != null) {
            try std.testing.expect(std.mem.indexOf(u8, url, "availability_types=CA") != null);
            try std.testing.expect(std.mem.indexOf(u8, url, "os=linux-glibc") != null);
            const expected_major = try std.fmt.allocPrint(allocator, "?java_version={d}&", .{self.catalogue_major});
            defer allocator.free(expected_major);
            try std.testing.expect(std.mem.startsWith(u8, url, "https://api.azul.com/metadata/v1/zulu/packages/"));
            try std.testing.expect(std.mem.indexOf(u8, url, expected_major) != null);
            const entry = .{
                .package_uuid = fixture_uuid,
                .product = "zulu",
                .availability_type = "CA",
                .java_version = [_]u16{ self.catalogue_major, 0, 1 },
                .download_url = "https://cdn.azul.com/zulu/bin/fixture.tar.gz",
            };
            return std.json.Stringify.valueAlloc(allocator, [_]@TypeOf(entry){entry}, .{});
        }
        if (self.metadata.len > limit) return error.MetadataTooLarge;
        return allocator.dupe(u8, self.metadata);
    }
    fn download(context: *anyopaque, use_io: std.Io, release: *const java.RuntimeRelease, path: []const u8, hooks: java.Hooks) !void {
        _ = release;
        const self: *Fixture = @ptrCast(@alignCast(context));
        self.calls += 1;
        try hooks.check();
        const file = try std.Io.Dir.cwd().createFile(use_io, path, .{ .exclusive = true });
        defer file.close(use_io);
        try file.writeStreamingAll(use_io, self.archive_body);
    }
    fn extract(context: *anyopaque, allocator: std.mem.Allocator, use_io: std.Io, archive: java.Archive, source: []const u8, dest: []const u8, hooks: java.Hooks) ![]u8 {
        _ = archive;
        _ = source;
        const self: *Fixture = @ptrCast(@alignCast(context));
        self.extracts += 1;
        try hooks.check();
        const dir = try std.Io.Dir.cwd().openDir(use_io, dest, .{});
        defer dir.close(use_io);
        try dir.createDir(use_io, "bin", .default_dir);
        const file = try dir.createFile(use_io, "bin/java", .{ .permissions = if (self.not_executable) .default_file else .executable_file });
        {
            defer file.close(use_io);
            try file.writeStreamingAll(use_io, "fixture java bytes, deliberately never executed");
        }
        if (self.fail_extract) return error.UnsafeArchive;
        return allocator.dupe(u8, if (self.bad_path) "../bin/java" else "bin/java");
    }
};

fn fixtureRelease() !java.RuntimeRelease {
    const checksum = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  microsoft-jdk-21.0.1-linux-x64.tar.gz\n";
    return java.parseMicrosoft(a, checksum, 21, linux_x64);
}
fn rootPath(tmp: *std.testing.TmpDir) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buffer);
    return a.dupe(u8, buffer[0..n]);
}
fn expectEmpty(tmp: *std.testing.TmpDir) !void {
    var iter = tmp.dir.iterate();
    try std.testing.expect((try iter.next(io)) == null);
}

test "Azul literal size precision is scoped and nearest kilobyte boundaries are strict" {
    const bytes = try azulFixture(a, 21, linux_x64);
    defer a.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    parsed.value.object.getPtr("size").?.* = .{ .integer = 213089000 };
    const rounded_bytes = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
    defer a.free(rounded_bytes);
    var release = try java.parseAzul(a, rounded_bytes, 21, linux_x64);
    defer release.deinit();
    try std.testing.expectEqual(@as(?u64, 213089000), release.size);
    try std.testing.expectEqual(.azul_rounded_kilobyte, release.size_precision);
    try std.testing.expect(release.acceptsSize(213089356));
    try std.testing.expect(release.acceptsSize(213088500));
    try std.testing.expect(release.acceptsSize(213089499));
    try std.testing.expect(!release.acceptsSize(213088499));
    try std.testing.expect(!release.acceptsSize(213089500));
    release.vendor = .microsoft;
    try std.testing.expect(!release.acceptsSize(213089356));
    release.vendor = .azul;
    release.size_precision = .exact;
    try std.testing.expect(!release.acceptsSize(213089356));
    try std.testing.expect(release.acceptsSize(213089000));
    var precise = try java.parseAzul(a, bytes, 21, linux_x64);
    defer precise.deinit();
    try std.testing.expectEqual(.exact, precise.size_precision);
    try std.testing.expect(!precise.acceptsSize(4));
}

test "rounded Azul archive still requires exact SHA256 and never publishes bad sizes" {
    const body: [501]u8 = @splat('x');
    for (0..4) |scenario| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try rootPath(&tmp);
        defer a.free(root);
        const metadata = try azulFixture(a, 21, linux_x64);
        defer a.free(metadata);
        var release = try java.parseAzul(a, metadata, 21, linux_x64);
        defer release.deinit();
        release.vendor = .azul;
        release.size = 1000;
        release.size_precision = .azul_rounded_kilobyte;
        std.crypto.hash.sha2.Sha256.hash(&body, &release.sha256, .{});
        var fixture: Fixture = .{ .archive_body = &body };
        switch (scenario) {
            1 => release.sha256 = @splat(0),
            2 => fixture.archive_body = body[0..499],
            3 => release.size_precision = .exact,
            else => {},
        }
        if (scenario == 0) {
            var installed = try java.install(a, io, fixture.transport(), &release, root, fixture.extractor(), fixture.callbacks());
            defer installed.deinit();
            try std.testing.expectEqual(@as(usize, 1), fixture.extracts);
        } else {
            try std.testing.expectError(if (scenario == 1) error.Sha256Mismatch else error.ArchiveSizeMismatch, java.install(a, io, fixture.transport(), &release, root, fixture.extractor(), fixture.callbacks()));
            try std.testing.expectEqual(@as(usize, 0), fixture.extracts);
            try expectEmpty(&tmp);
        }
    }
}

test "official providers cover supported majors and all six target platforms" {
    for ([_]java.Os{ .linux, .windows, .macos }) |os| {
        for ([_]java.Arch{ .x64, .aarch64 }) |arch| {
            const p: java.Platform = .{ .os = os, .arch = arch };
            for (java.majors) |major| {
                const json = try azulFixture(a, major, p);
                defer a.free(json);
                var azul = try java.parseAzul(a, json, major, p);
                defer azul.deinit();
                try std.testing.expectEqual(major, azul.major);
                try std.testing.expectEqual(p.archive(), azul.archive);
                if (!java.supported(.microsoft, major)) {
                    try std.testing.expectError(error.UnsupportedRelease, java.parseMicrosoft(a, "", major, p));
                    continue;
                }
                const checksum = try std.fmt.allocPrint(a, "{s}  microsoft-jdk-{d}.0.1-{s}-{s}.{s}\r\n", .{
                    digest_hex, major, @tagName(os), @tagName(arch), if (os == .windows) "zip" else "tar.gz",
                });
                defer a.free(checksum);
                var microsoft = try java.parseMicrosoft(a, checksum, major, p);
                defer microsoft.deinit();
                try std.testing.expectEqual(major, microsoft.major);
                try std.testing.expect(!std.mem.endsWith(u8, microsoft.url, ".sha256sum.txt"));
            }
        }
    }
}

