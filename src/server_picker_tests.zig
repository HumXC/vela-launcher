//! Deterministic picker regressions: injected workers only, no network access.
const std = @import("std");
const config = @import("core/config.zig");
const servers = @import("core/servers.zig");
const server_manager = @import("application/server_manager.zig");
const testing = std.testing;
const Manager = server_manager.Manager;
const AtomicCount = std.atomic.Value(u32);
const AtomicFlag = std.atomic.Value(bool);

// Each test joins its manager before resetting this fixture. Per-ID counters
// avoid assumptions about the order in which concurrent workers start.
const Fixture = struct {
    const ids = [_][]const u8{ "alpha", "beta", "offline", "hidden", "selected" };
    var calls: [ids.len]AtomicCount = @splat(.init(0));
    var canceled: [ids.len]AtomicCount = @splat(.init(0));
    var blocked: [ids.len]AtomicFlag = @splat(.init(false));

    fn index(id: []const u8) !usize {
        for (ids, 0..) |candidate, i| {
            if (std.mem.eql(u8, candidate, id)) return i;
        }
        return error.UnexpectedFixtureServer;
    }

    fn reset() void {
        for (&calls, &canceled, &blocked) |*call_count, *cancel_count, *gate| {
            call_count.store(0, .release);
            cancel_count.store(0, .release);
            gate.store(false, .release);
        }
    }

    fn count(id: []const u8) u32 {
        return calls[index(id) catch unreachable].load(.acquire);
    }

    fn block(id: []const u8, value: bool) void {
        blocked[index(id) catch unreachable].store(value, .release);
    }

    fn query(a: std.mem.Allocator, io: std.Io, server: config.Server, options: servers.Options) anyerror!servers.OwnedStatus {
        const i = try index(server.id);
        _ = calls[i].fetchAdd(1, .acq_rel);
        const cancellation = options.cancellation orelse return error.MissingCancellationToken;
        while (blocked[i].load(.acquire)) {
            if (cancellation.load(.acquire)) {
                _ = canceled[i].fetchAdd(1, .acq_rel);
                return error.Canceled;
            }
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        if (cancellation.load(.acquire)) {
            _ = canceled[i].fetchAdd(1, .acq_rel);
            return error.Canceled;
        }
        // Re-read the ID after the gate too: mutable source storage must never
        // change the job's target while its worker is in flight.
        if (!std.mem.eql(u8, server.id, ids[i])) return error.BorrowedConfig;
        if (std.mem.eql(u8, server.id, "offline")) return error.ConnectionRefused;
        const json = if (std.mem.eql(u8, server.id, "beta"))
            "{\"version\":{\"name\":\"fixture\",\"protocol\":1},\"players\":{\"online\":0,\"max\":12},\"description\":\"fixture\"}"
        else
            "{\"version\":{\"name\":\"fixture\",\"protocol\":1},\"players\":{\"online\":7,\"max\":40},\"description\":\"fixture\"}";
        var status = try servers.parseStatus(a, json);
        errdefer status.deinit();
        const owned = status.arena.allocator();
        // Echo every borrowed input into owned status after the gate, so the
        // ownership test checks worker inputs as well as snapshot metadata.
        status.motd = try owned.dupe(u8, server.name);
        status.version = try owned.dupe(u8, server.address);
        status.description = .{ .string = try owned.dupe(u8, server.instance_id orelse "unbound") };
        status.latency_ms = server.port;
        return status;
    }
};

fn fixtureServer(id: []const u8) config.Server {
    return .{ .id = id, .name = "Original", .address = "127.0.0.1", .instance_id = "instance" };
}

fn expired(start: std.Io.Timestamp) bool {
    return start.durationTo(std.Io.Clock.now(.awake, testing.io)).toMilliseconds() > 2000;
}

fn awaitCalls(manager: *Manager, id: []const u8, expected: u32) !void {
    const start = std.Io.Clock.now(.awake, testing.io);
    while (Fixture.count(id) < expected) {
        manager.tick();
        if (expired(start)) return error.FixtureTimeout;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(expected, Fixture.count(id));
}

fn awaitCardState(manager: *Manager, id: []const u8, state: servers.State) !void {
    const start = std.Io.Clock.now(.awake, testing.io);
    while (manager.pickerSnapshot(id).state != state) {
        manager.tick();
        if (expired(start)) return error.FixtureTimeout;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
}

fn awaitSettled(manager: *Manager) !void {
    const start = std.Io.Clock.now(.awake, testing.io);
    while (manager.isBusy()) {
        manager.tick();
        if (expired(start)) return error.FixtureTimeout;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
}

fn expectMainIdle(manager: *const Manager) !void {
    const snapshot = manager.snapshot();
    try testing.expectEqual(servers.State.idle, snapshot.state);
    try testing.expect(snapshot.server == null);
    try testing.expect(snapshot.status == null);
    try testing.expect(snapshot.failure == null);
}

fn expectTarget(snapshot: server_manager.Snapshot, id: []const u8, name: []const u8, address: []const u8, port: u16, instance: []const u8) !void {
    try testing.expectEqual(servers.State.online, snapshot.state);
    const server = snapshot.server orelse return error.MissingFixtureServer;
    const status = snapshot.status orelse return error.MissingFixtureStatus;
    try testing.expectEqualStrings(id, server.id);
    try testing.expectEqualStrings(name, server.name);
    try testing.expectEqualStrings(address, server.address);
    try testing.expectEqual(port, server.port);
    try testing.expectEqualStrings(instance, server.instance_id.?);
    try testing.expectEqualStrings(name, status.motd);
    try testing.expectEqualStrings(address, status.version);
    try testing.expectEqual(@as(u64, port), status.latency_ms);
    try testing.expectEqualStrings(instance, status.description.string);
}

test "picker entry immediately queries every configured card without a main selection" {
    Fixture.reset();
    Fixture.block("alpha", true);
    Fixture.block("beta", true);
    Fixture.block("offline", true);
    Fixture.block("hidden", true);
    var manager = Manager.initWithQuery(testing.allocator, testing.io, Fixture.query);
    defer manager.deinit();
    const configured = [_]config.Server{
        fixtureServer("alpha"),
        fixtureServer("hidden"),
        fixtureServer("offline"),
        fixtureServer("beta"),
    };
    try manager.updatePicker(&configured, true);
    try awaitCalls(&manager, "alpha", 1);
    try awaitCalls(&manager, "beta", 1);
    try awaitCalls(&manager, "offline", 1);
    try awaitCalls(&manager, "hidden", 1);
    try testing.expect(manager.isBusy());
    try expectMainIdle(&manager);
    for ([_][]const u8{ "alpha", "beta", "offline", "hidden" }) |id| {
        try testing.expectEqual(servers.State.querying, manager.pickerSnapshot(id).state);
    }
    Fixture.block("alpha", false);
    Fixture.block("beta", false);
    Fixture.block("offline", false);
    Fixture.block("hidden", false);
    try awaitSettled(&manager);
    try expectMainIdle(&manager);
    try expectTarget(manager.pickerSnapshot("alpha"), "alpha", "Original", "127.0.0.1", 25565, "instance");
    const alpha = manager.pickerSnapshot("alpha").status.?;
    const beta = manager.pickerSnapshot("beta").status.?;
    try testing.expectEqual(servers.State.online, manager.pickerSnapshot("beta").state);
    try testing.expectEqual(@as(?u32, 7), alpha.players_online);
    try testing.expectEqual(@as(?u32, 40), alpha.players_max);
    try testing.expectEqual(@as(?u32, 0), beta.players_online);
    try testing.expectEqual(@as(?u32, 12), beta.players_max);
    const offline = manager.pickerSnapshot("offline");
    try testing.expectEqual(servers.State.offline, offline.state);
    try testing.expectEqual(error.ConnectionRefused, offline.failure.?);
    try testing.expect(offline.status == null);
    try testing.expectEqual(@as(u32, 1), Fixture.count("hidden"));
    try expectTarget(manager.pickerSnapshot("hidden"), "hidden", "Original", "127.0.0.1", 25565, "instance");
}

test "picker statuses and main refresh and clear remain independent" {
    Fixture.reset();
    var manager = Manager.initWithQuery(testing.allocator, testing.io, Fixture.query);
    defer manager.deinit();
    try manager.refreshConfigured(fixtureServer("selected"));
    try awaitSettled(&manager);
    const configured = [_]config.Server{ fixtureServer("alpha"), fixtureServer("offline") };
    try manager.updatePicker(&configured, true);
    try awaitSettled(&manager);
    try expectTarget(manager.snapshot(), "selected", "Original", "127.0.0.1", 25565, "instance");
    try testing.expectEqual(@as(u32, 1), Fixture.count("selected"));
    var selected = fixtureServer("selected");
    selected.name = "Selected again";
    selected.address = "127.0.0.2";
    selected.port = 25570;
    try manager.refreshConfigured(selected);
    try awaitSettled(&manager);
    try expectTarget(manager.snapshot(), "selected", "Selected again", "127.0.0.2", 25570, "instance");
    manager.clear();
    try expectMainIdle(&manager);
    try expectTarget(manager.pickerSnapshot("alpha"), "alpha", "Original", "127.0.0.1", 25565, "instance");
    try testing.expectEqual(servers.State.offline, manager.pickerSnapshot("offline").state);
    try testing.expectEqual(@as(u32, 1), Fixture.count("alpha"));
    try testing.expectEqual(@as(u32, 1), Fixture.count("offline"));
}

test "picker unchanged page polls again only when due after the previous round settles" {
    Fixture.reset();
    var manager = Manager.initWithQuery(testing.allocator, testing.io, Fixture.query);
    defer manager.deinit();
    manager.picker_poll_interval_ms = std.math.maxInt(u32);
    const configured = [_]config.Server{ fixtureServer("alpha"), fixtureServer("beta") };
    try manager.updatePicker(&configured, true);
    try awaitSettled(&manager);
    for (0..3) |_| {
        try manager.updatePicker(&configured, true);
        manager.tick();
    }
    try testing.expectEqual(@as(u32, 1), Fixture.count("alpha"));
    try testing.expectEqual(@as(u32, 1), Fixture.count("beta"));
    manager.picker_poll_interval_ms = 0;
    // Changing the interval does not rewrite the already scheduled deadline.
    try manager.updatePicker(&configured, false);
    try manager.updatePicker(&configured, true);
    for ([_]u32{ 2, 3 }) |round| {
        try manager.updatePicker(&configured, true);
        try awaitSettled(&manager);
        try testing.expectEqual(round, Fixture.count("alpha"));
        try testing.expectEqual(round, Fixture.count("beta"));
    }
    try expectMainIdle(&manager);
}

test "picker busy card is not superseded and leaving cancels before fresh reentry" {
    Fixture.reset();
    Fixture.block("alpha", true);
    var manager = Manager.initWithQuery(testing.allocator, testing.io, Fixture.query);
    defer manager.deinit();
    manager.picker_poll_interval_ms = 0;
    const configured = [_]config.Server{ fixtureServer("alpha"), fixtureServer("beta") };
    try manager.updatePicker(&configured, true);
    try awaitCalls(&manager, "alpha", 1);
    // A slow card must not prevent a different card from completing.
    try awaitCardState(&manager, "beta", .online);
    for (0..10) |_| {
        try manager.updatePicker(&configured, true);
        manager.tick();
    }
    try testing.expect(manager.isBusy());
    try testing.expectEqual(@as(u32, 1), Fixture.count("alpha"));
    try testing.expectEqual(@as(u32, 0), Fixture.canceled[try Fixture.index("alpha")].load(.acquire));
    try manager.updatePicker(&configured, false);
    try awaitSettled(&manager);
    try testing.expectEqual(@as(u32, 1), Fixture.canceled[try Fixture.index("alpha")].load(.acquire));
    try testing.expectEqual(@as(u32, 1), Fixture.count("alpha"));
    const beta_rounds = Fixture.count("beta");
    try manager.updatePicker(&configured, false);
    manager.tick();
    try testing.expect(!manager.isBusy());
    try testing.expectEqual(beta_rounds, Fixture.count("beta"));
    Fixture.block("alpha", false);
    try manager.updatePicker(&configured, true);
    try awaitSettled(&manager);
    try testing.expectEqual(@as(u32, 2), Fixture.count("alpha"));
    try testing.expectEqual(beta_rounds + 1, Fixture.count("beta"));
    try testing.expectEqual(servers.State.online, manager.pickerSnapshot("alpha").state);
    try expectMainIdle(&manager);
}

