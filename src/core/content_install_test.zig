const std = @import("std");
const install = @import("content_install.zig");
const fs = @import("content_fs.zig");
const manifest = @import("content_manifest.zig");
const providers = @import("content_providers.zig");
const instances = @import("instances.zig");
const a = std.testing.allocator;
const io = std.testing.io;

fn fingerprint(bytes: []const u8) fs.Fingerprint {
    var sha1: [20]u8 = undefined;
    var sha256: [32]u8 = undefined;
    var sha512: [64]u8 = undefined;
    std.crypto.hash.Sha1.hash(bytes, &sha1, .{});
    std.crypto.hash.sha2.Sha256.hash(bytes, &sha256, .{});
    std.crypto.hash.sha2.Sha512.hash(bytes, &sha512, .{});
    return .{
        .size = bytes.len,
        .sha1 = std.fmt.bytesToHex(sha1, .lower),
        .sha256 = std.fmt.bytesToHex(sha256, .lower),
        .sha512 = std.fmt.bytesToHex(sha512, .lower),
    };
}

fn record(hash: *const fs.Fingerprint, path: []const u8, version: []const u8) manifest.ManagedFile {
    return .{
        .path = path,
        .provider = .modrinth,
        .project_id = "project",
        .version_id = version,
        .hashes = hash.hashes(),
        .size = hash.size,
        .identity_provenance = .official_file,
    };
}

const Guard = struct {
    held: bool = false,
    running: bool = false,
    acquired: usize = 0,
    released: usize = 0,

    fn acquire(context: ?*anyopaque, _: []const u8) !void {
        const self: *Guard = @ptrCast(@alignCast(context.?));
        if (self.running) return error.InstanceRunning;
        if (self.held) return error.InstanceBusy;
        self.held = true;
        self.acquired += 1;
    }

    fn recheck(context: ?*anyopaque, _: []const u8) !void {
        const self: *Guard = @ptrCast(@alignCast(context.?));
        if (!self.held) return error.LeaseNotHeld;
        if (self.running) return error.InstanceRunning;
    }

    fn release(context: ?*anyopaque, _: []const u8) void {
        const self: *Guard = @ptrCast(@alignCast(context.?));
        self.held = false;
        self.released += 1;
    }

    fn lease(self: *Guard) install.Lease {
        return .{ .context = self, .acquire = acquire, .recheck = recheck, .release = release };
    }
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    paths: instances.Paths,
    guard: Guard = .{},
    old_hash: fs.Fingerprint = undefined,
    new_hash: fs.Fingerprint = undefined,
    old_records: [2]manifest.ManagedFile = undefined,
    new_records: [2]manifest.ManagedFile = undefined,
    original_manifest: ?[]u8 = null,
    fetches: usize = 0,
    fetch_body: []const u8 = "new",
    cancel: std.atomic.Value(bool) = .init(false),

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(io, &buffer);
        return .{ .tmp = tmp, .paths = try instances.Paths.init(a, io, buffer[0..len]) };
    }

    fn seed(self: *Fixture) !void {
        self.old_hash = fingerprint("old");
        self.new_hash = fingerprint("new");
        self.old_records = .{ record(&self.old_hash, "mods/replace.jar", "old"), record(&self.old_hash, "mods/remove.jar", "old") };
        self.new_records = .{ record(&self.new_hash, "mods/replace.jar", "new"), record(&self.new_hash, "mods/new.jar", "new") };
        try self.tmp.dir.createDirPath(io, ".minecraft/versions/Test/mods");
        try self.tmp.dir.createDirPath(io, ".vela/instances/instance");
        try self.write(".minecraft/versions/Test/mods/replace.jar", "old");
        try self.write(".minecraft/versions/Test/mods/remove.jar", "old");
        self.original_manifest = try manifest.serialize(a, self.oldManifest());
        try self.write(".vela/instances/instance/content.json", self.original_manifest.?);
    }

    fn deinit(self: *Fixture) void {
        if (self.original_manifest) |bytes| a.free(bytes);
        self.paths.deinit();
        self.tmp.cleanup();
    }

    fn write(self: *Fixture, path: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = path, .data = data });
    }

    fn read(self: *Fixture, path: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(io, path, a, .limited(8 * 1024 * 1024));
    }

    fn oldManifest(self: *Fixture) manifest.Manifest {
        return .{ .instance_id = "instance", .pack_version = "old", .files = &self.old_records };
    }

    fn desired(self: *Fixture) manifest.Manifest {
        return .{ .instance_id = "instance", .pack_version = "new", .files = &self.new_records };
    }

    fn plan(self: *Fixture) !providers.Owned(manifest.UpdatePlan) {
        const observed = [_]manifest.ObservedFile{
            .{ .path = "mods/replace.jar", .hashes = self.old_hash.hashes(), .size = self.old_hash.size },
            .{ .path = "mods/remove.jar", .hashes = self.old_hash.hashes(), .size = self.old_hash.size },
        };
        return manifest.buildUpdatePlan(a, self.oldManifest(), self.desired(), &observed, &.{}, .{ .instance_id = "instance", .running = false });
    }

    fn files(self: *Fixture) [2]manifest.InstallFile {
        return .{
            .{ .record = self.new_records[0], .download = .{ .remote = "https://cdn.modrinth.com/replace" } },
            .{ .record = self.new_records[1], .download = .{ .remote = "https://cdn.modrinth.com/new" } },
        };
    }

    fn fetch(context: ?*anyopaque, actual_io: std.Io, request: install.FetchRequest) !void {
        const self: *Fixture = @ptrCast(@alignCast(context.?));
        try std.testing.expect(self.guard.held);
        self.fetches += 1;
        try fs.cancelled(actual_io, request.cancel, request.deadline_ns);
        try fs.write(request.directory, actual_io, request.name, self.fetch_body);
    }

    fn options(self: *Fixture, plan_value: manifest.UpdatePlan, files_value: []const manifest.InstallFile) install.Options {
        return .{
            .paths = &self.paths,
            .instance_id = "instance",
            .instance_name = "Test",
            .plan = plan_value,
            .files = files_value,
            .lease = self.guard.lease(),
            .cancel = &self.cancel,
            .fetcher = .{ .context = self, .fetchToFile = fetch },
        };
    }

    fn assertBefore(self: *Fixture) !void {
        for ([_][]const u8{ "mods/replace.jar", "mods/remove.jar" }) |path| {
            const full = try std.fmt.allocPrint(a, ".minecraft/versions/Test/{s}", .{path});
            defer a.free(full);
            const bytes = try self.read(full);
            defer a.free(bytes);
            try std.testing.expectEqualStrings("old", bytes);
        }
        try std.testing.expectError(error.FileNotFound, self.tmp.dir.statFile(io, ".minecraft/versions/Test/mods/new.jar", .{}));
        const bytes = try self.read(".vela/instances/instance/content.json");
        defer a.free(bytes);
        try std.testing.expectEqualStrings(self.original_manifest.?, bytes);
        try std.testing.expect(!self.guard.held);
        try std.testing.expectEqual(self.guard.acquired, self.guard.released);
    }
};

test "staged content install replaces, adds, removes files and publishes manifest" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.seed();
    var plan_owned = try fixture.plan();
    defer plan_owned.deinit();
    const files_list = fixture.files();
    var report = try install.execute(a, io, fixture.options(plan_owned.value, &files_list));
    defer report.deinit();

    try std.testing.expect(report.committed);
    try std.testing.expectEqual(@as(usize, 3), report.applied_files);
    try std.testing.expectEqual(@as(usize, 2), fixture.fetches);
    try std.testing.expect(!fixture.guard.held);

    const replaced = try fixture.read(".minecraft/versions/Test/mods/replace.jar");
    defer a.free(replaced);
    try std.testing.expectEqualStrings("new", replaced);
    const added = try fixture.read(".minecraft/versions/Test/mods/new.jar");
    defer a.free(added);
    try std.testing.expectEqualStrings("new", added);
    try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(io, ".minecraft/versions/Test/mods/remove.jar", .{}));

    const manifest_bytes = try fixture.read(".vela/instances/instance/content.json");
    defer a.free(manifest_bytes);
    var parsed = try manifest.parse(a, manifest_bytes);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("new", parsed.value.pack_version);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.files.len);
}

test "running lease, hash mismatch, and unapproved host reject without mutating files" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.seed();
    var plan_owned = try fixture.plan();
    defer plan_owned.deinit();
    var files_list = fixture.files();

    fixture.guard.running = true;
    try std.testing.expectError(error.InstanceRunning, install.execute(a, io, fixture.options(plan_owned.value, &files_list)));
    try fixture.assertBefore();
    fixture.guard.running = false;

    fixture.fetch_body = "corrupted";
    try std.testing.expectError(error.BodyTooLarge, install.execute(a, io, fixture.options(plan_owned.value, &files_list)));
    try fixture.assertBefore();
    fixture.fetch_body = "new";

    files_list[0].download = .{ .remote = "https://evil.example/replace.jar" };
    try std.testing.expectError(error.UnapprovedDownloadHost, install.execute(a, io, fixture.options(plan_owned.value, &files_list)));
    try fixture.assertBefore();
}

test "manual CurseForge file install verifies hashes and writes target" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(io, ".minecraft/versions/Test/mods");
    try fixture.tmp.dir.createDirPath(io, ".vela/instances/instance");
    try fixture.write("manual.jar", "cf-bytes");
    const manual_path = try std.fs.path.join(a, &.{ fixture.paths.root, "manual.jar" });
    defer a.free(manual_path);

    const hash = fingerprint("cf-bytes");
    var rec = record(&hash, "mods/cf.jar", "1");
    rec.provider = .curseforge;
    const files_list = [_]manifest.InstallFile{.{ .record = rec, .download = .{ .manual_required = .{ .official_page = "https://www.curseforge.com/minecraft/mc-mods/example", .reason = .distribution_disabled } } }};
    var plan_owned = try manifest.buildUpdatePlan(a, .{ .instance_id = "instance", .pack_version = "manual", .files = &.{} }, .{ .instance_id = "instance", .pack_version = "manual", .files = &.{rec} }, &.{}, &.{}, .{ .instance_id = "instance", .running = false });
    defer plan_owned.deinit();

    var opts = fixture.options(plan_owned.value, &files_list);
    opts.manual_files = &.{.{ .path = "mods/cf.jar", .source_absolute_path = manual_path }};
    var report = try install.execute(a, io, opts);
    defer report.deinit();

    try std.testing.expect(report.committed);
    const installed = try fixture.read(".minecraft/versions/Test/mods/cf.jar");
    defer a.free(installed);
    try std.testing.expectEqualStrings("cf-bytes", installed);
}
