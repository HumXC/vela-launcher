//! Atomic pack installation and UI ownership regression suite.
test {
    _ = @import("application/pack_install_controller.zig");
    _ = @import("core/pack_install.zig");
    _ = @import("pack_source_integration_tests.zig");
    _ = @import("pack_page_tests.zig");
    _ = @import("pack_live_tests.zig");
}
const std = @import("std");
const backend = @import("core/pack_install.zig");
const packs = @import("core/pack_import.zig");
const fs = @import("core/content_fs.zig");
const config = @import("core/config.zig");
const fixtures = @import("pack_install_fixture.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const row: config.Instance = .{ .id = "pack", .name = "Pack", .minecraft_version = "1.21.1" };

test "atomic pack precommit assembles overrides privately and receipt publication is idempotent" {
    var fixture = try fixtures.Fixture.init();
    defer fixture.deinit();
    try fixtures.zip(fixture.tmp.dir, "pack.mrpack", &.{
        .{ .path = "modrinth.index.json", .bytes = fixtures.index },
        .{ .path = "overrides/config/options.txt", .bytes = "verified" },
        .{ .path = "overrides/saves/枪战地图/level.dat", .bytes = "initial map" },
    });
    const archive = try fixture.path("pack.mrpack");
    defer a.free(archive);
    var cancel: backend.CancelToken = .init(false);
    var inspection = try packs.inspect(a, io, &fixture.paths, archive, &cancel, null);
    defer inspection.deinit();
    defer inspection.cleanup(io) catch {};
    const stage = try fs.descend(fixture.tmp.dir, io, ".minecraft/versions/private-stage", true);
    defer stage.close(io);
    const stage_path = try fixture.path(".minecraft/versions/private-stage");
    defer a.free(stage_path);
    var request: backend.Request = .{ .paths = &fixture.paths, .inspection = &inspection, .instance = row };
    try backend.precommit(&request, a, io, stage_path, &cancel);
    const bytes = try stage.readFileAlloc(io, "config/options.txt", a, .limited(100));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("verified", bytes);
    const world = try stage.readFileAlloc(io, "saves/枪战地图/level.dat", a, .limited(100));
    defer a.free(world);
    try std.testing.expectEqualStrings("initial map", world);
    const receipt = try stage.readFileAlloc(io, ".vela/pack-content.json", a, .limited(65536));
    defer a.free(receipt);
    var managed = try @import("core/content_manifest.zig").parse(a, receipt);
    defer managed.deinit();
    try std.testing.expectEqual(@as(usize, 1), managed.value.files.len);
    try std.testing.expectEqualStrings("config/options.txt", managed.value.files[0].path);
    for (managed.value.pack_membership.?.paths) |path| try std.testing.expect(!std.mem.startsWith(u8, path, "saves/"));
    try std.testing.expect(try fs.inspectEntry(stage, io, ".vela-pack-work") == null);
    const versions = try fs.descend(fixture.tmp.dir, io, ".minecraft/versions", false);
    defer versions.close(io);
    try std.testing.expect(try fs.inspectEntry(versions, io, "Pack") == null);
    const manifest_path = try fixture.paths.instanceManifest(row.id);
    defer a.free(manifest_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, manifest_path, .{}));
    try versions.renamePreserve("private-stage", versions, "Pack", io);
    var actual = row;
    actual.origin = .{ .kind = inspection.pack.identity.provider, .project_id = inspection.pack.identity.project_id, .version_id = inspection.pack.identity.version_id };
    try backend.publishManifest(a, io, &fixture.paths, actual);
    try backend.publishManifest(a, io, &fixture.paths, actual);
    try std.Io.Dir.cwd().access(io, manifest_path, .{});
}

test "atomic pack cancellation and game collision never publish final instance" {
    var fixture = try fixtures.Fixture.init();
    defer fixture.deinit();
    try fixtures.zip(fixture.tmp.dir, "pack.mrpack", &.{ .{ .path = "modrinth.index.json", .bytes = fixtures.index }, .{ .path = "overrides/config/options.txt", .bytes = "pack" } });
    const archive = try fixture.path("pack.mrpack");
    defer a.free(archive);
    var cancel: backend.CancelToken = .init(false);
    var inspection = try packs.inspect(a, io, &fixture.paths, archive, &cancel, null);
    defer inspection.deinit();
    defer inspection.cleanup(io) catch {};
    const stage = try fs.descend(fixture.tmp.dir, io, ".minecraft/versions/private-stage", true);
    defer stage.close(io);
    const stage_path = try fixture.path(".minecraft/versions/private-stage");
    defer a.free(stage_path);
    var request: backend.Request = .{ .paths = &fixture.paths, .inspection = &inspection, .instance = row };
    cancel.store(true, .release);
    try std.testing.expectError(error.Canceled, backend.precommit(&request, a, io, stage_path, &cancel));
    cancel.store(false, .release);
    const directory = try fs.child(stage, io, "config", true, false);
    defer directory.close(io);
    try fs.write(directory, io, "options.txt", "game-owned");
    try std.testing.expectError(error.PackGameCollision, backend.precommit(&request, a, io, stage_path, &cancel));
    try std.testing.expect(try fs.inspectEntry(stage, io, ".vela") == null);
    const bytes = try fs.read(a, directory, io, "options.txt", 100);
    defer a.free(bytes);
    try std.testing.expectEqualStrings("game-owned", bytes);
    const final = try fixture.paths.instanceDirectory("Pack");
    defer a.free(final);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, final, .{}));
}

test "atomic pack controller declaration surface" {
    std.testing.refAllDecls(@import("application/pack_install_controller.zig").Controller);
}

