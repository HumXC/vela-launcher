const std = @import("std");
const config = @import("core/config.zig");
const servers = @import("core/servers.zig");
const server_manager = @import("application/server_manager.zig");
const game_selection_view = @import("ui/game_selection_view.zig");

const testing = std.testing;

// Both instances use the same Minecraft version. Names, stable IDs, and server
// order intentionally differ so a version/name/index based selection fails.
const fixture_instances: []const config.Instance = &.{
    .{ .id = "instance-alpha", .name = "Alpha Home", .minecraft_version = "1.21" },
    .{ .id = "instance-beta", .name = "Beta Home", .minecraft_version = "1.21" },
};
const fixture_servers: []const config.Server = &.{
    .{ .id = "server-alpha", .name = "Alpha Server", .address = "127.0.0.1", .port = 25566, .instance_id = "instance-beta" },
    .{ .id = "server-beta", .name = "Beta Server", .address = "127.0.0.1", .instance_id = "instance-alpha" },
};

fn offlineQuery(_: std.mem.Allocator, _: std.Io, _: config.Server, _: servers.Options) anyerror!servers.OwnedStatus {
    return error.ConnectionRefused;
}

fn fixtureStore(tmp: *testing.TmpDir) !config.Store {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &buffer);
    var store = try config.Store.init(testing.allocator, testing.io, buffer[0..length]);
    errdefer store.deinit();
    try store.update(.{
        .instances = fixture_instances,
        .servers = fixture_servers,
        .selected_instance = "instance-alpha",
        .selected_server = "server-beta",
    });
    return store;
}

fn expectSelection(document: *const config.Document, instance_id: []const u8, server_id: ?[]const u8) !void {
    try testing.expectEqualStrings(instance_id, document.selected_instance orelse return error.MissingSelectedInstance);
    if (server_id) |id| {
        try testing.expectEqualStrings(id, document.selected_server orelse return error.MissingSelectedServer);
    } else {
        try testing.expect(document.selected_server == null);
    }
}

fn expectReload(store: *const config.Store, instance_id: []const u8, server_id: ?[]const u8) !void {
    try testing.expectError(error.LauncherRootInUse, config.Store.init(testing.allocator, testing.io, store.root));
    // Read the persisted document while the sole writer remains owned.
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, store.file, testing.allocator, .limited(16 * 1024 * 1024));
    defer testing.allocator.free(bytes);
    const reloaded = try std.json.parseFromSlice(config.Document, testing.allocator, bytes, .{});
    defer reloaded.deinit();
    try expectSelection(&reloaded.value, instance_id, server_id);
    try testing.expectEqual(@as(usize, 2), reloaded.value.instances.len);
    try testing.expectEqual(@as(usize, 2), reloaded.value.servers.len);
}

fn awaitSettled(manager: *server_manager.Manager) !void {
    const start = std.Io.Clock.now(.awake, testing.io);
    while (manager.isBusy()) {
        manager.tick();
        if (start.durationTo(std.Io.Clock.now(.awake, testing.io)).toMilliseconds() > 2000) return error.FixtureTimeout;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
}

fn expectOfflineTarget(manager: *const server_manager.Manager, server_id: []const u8, instance_id: []const u8) !void {
    const snapshot = manager.snapshot();
    try testing.expectEqual(servers.State.offline, snapshot.state);
    try testing.expectEqual(error.ConnectionRefused, snapshot.failure.?);
    try testing.expectEqualStrings(server_id, snapshot.server.?.id);
    try testing.expectEqualStrings(instance_id, snapshot.server.?.instance_id.?);
}

test "game selector persists exact instance IDs with shared Minecraft versions and clears server selection" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try fixtureStore(&tmp);
    defer store.deinit();
    var manager = server_manager.Manager.initWithQuery(testing.allocator, testing.io, offlineQuery);
    defer manager.deinit();

    try testing.expectEqualStrings(store.snapshot().instances[0].minecraft_version, store.snapshot().instances[1].minecraft_version);
    try game_selection_view.selectServer(&store, &manager, "server-beta");
    try awaitSettled(&manager);
    try expectOfflineTarget(&manager, "server-beta", "instance-alpha");

    for ([_][]const u8{ "instance-beta", "instance-alpha", "instance-beta" }) |id| {
        try game_selection_view.selectInstance(&store, &manager, id);
        try expectSelection(store.snapshot(), id, null);
        try expectReload(&store, id, null);
        const query = manager.snapshot();
        try testing.expectEqual(servers.State.idle, query.state);
        try testing.expect(query.server == null and query.status == null and query.failure == null);
    }
}

test "game selector commits each server exact bound instance rather than matching version or list order" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try fixtureStore(&tmp);
    defer store.deinit();
    var manager = server_manager.Manager.initWithQuery(testing.allocator, testing.io, offlineQuery);
    defer manager.deinit();

    for (fixture_servers) |server| {
        try game_selection_view.selectServer(&store, &manager, server.id);
        try expectSelection(store.snapshot(), server.instance_id.?, server.id);
        try expectReload(&store, server.instance_id.?, server.id);
        try awaitSettled(&manager);
        try expectOfflineTarget(&manager, server.id, server.instance_id.?);
    }
}

test "game selector unknown IDs preserve configured selection and existing server query" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try fixtureStore(&tmp);
    defer store.deinit();
    var manager = server_manager.Manager.initWithQuery(testing.allocator, testing.io, offlineQuery);
    defer manager.deinit();

    try game_selection_view.selectServer(&store, &manager, "server-alpha");
    try awaitSettled(&manager);
    try testing.expectError(error.InstanceNotConfigured, game_selection_view.selectInstance(&store, &manager, "missing-instance"));
    try expectSelection(store.snapshot(), "instance-beta", "server-alpha");
    try expectReload(&store, "instance-beta", "server-alpha");
    try expectOfflineTarget(&manager, "server-alpha", "instance-beta");

    try testing.expectError(error.ServerNotFound, game_selection_view.selectServer(&store, &manager, "missing-server"));
    try expectSelection(store.snapshot(), "instance-beta", "server-alpha");
    try expectReload(&store, "instance-beta", "server-alpha");
    try expectOfflineTarget(&manager, "server-alpha", "instance-beta");

    // Missing targets must also preserve ordinary instance-only launch mode.
    try game_selection_view.selectInstance(&store, &manager, "instance-alpha");
    try testing.expectError(error.InstanceNotConfigured, game_selection_view.selectInstance(&store, &manager, "missing-instance"));
    try testing.expectError(error.ServerNotFound, game_selection_view.selectServer(&store, &manager, "missing-server"));
    try expectSelection(store.snapshot(), "instance-alpha", null);
    try expectReload(&store, "instance-alpha", null);
    try testing.expectEqual(servers.State.idle, manager.snapshot().state);
}

