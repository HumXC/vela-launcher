const std = @import("std");
const config = @import("core/config.zig");
const instances = @import("core/instances.zig");
const tasks = @import("core/tasks.zig");
const install = @import("core/content_install.zig");
const providers = @import("core/content_providers.zig");
const manifest = @import("core/content_manifest.zig");
const http = @import("core/http_transport.zig");
const manager = @import("application/content_manager.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const selected: config.Instance = .{ .id = "stable-id", .name = "Display Name", .minecraft_version = "1.20.1" };
const LeaseState = struct {
    held: bool = false,
    held_id: ?[]const u8 = null,
    allow_other: bool = false,
    blocked: bool = false,
    acquired: usize = 0,
    released: usize = 0,
    rechecked: std.atomic.Value(usize) = .init(0),
    fn acquire(context: ?*anyopaque, id: []const u8) anyerror!void {
        const self: *LeaseState = @ptrCast(@alignCast(context.?));
        if (!std.mem.eql(u8, id, "stable-id") and !(self.allow_other and std.mem.eql(u8, id, "other-id"))) return error.WrongStableId;
        if (self.blocked) return error.InstanceRunning;
        if (self.held) return error.DoubleAcquire;
        self.held = true;
        self.held_id = id;
        self.acquired += 1;
    }
    fn recheck(context: ?*anyopaque, id: []const u8) anyerror!void {
        const self: *LeaseState = @ptrCast(@alignCast(context.?));
        if (!self.held or !std.mem.eql(u8, id, self.held_id orelse return error.LeaseNotHeld)) return error.LeaseNotHeld;
        _ = self.rechecked.fetchAdd(1, .monotonic);
    }
    fn release(context: ?*anyopaque, _: []const u8) void {
        const self: *LeaseState = @ptrCast(@alignCast(context.?));
        std.debug.assert(self.held);
        self.held = false;
        self.held_id = null;
        self.released += 1;
    }
    fn lease(self: *LeaseState) install.Lease {
        return .{ .context = self, .acquire = acquire, .recheck = recheck, .release = release };
    }
};
fn drain(service: *manager.Manager) !void {
    var remaining: usize = 10000;
    while (service.isBusy()) {
        service.tick();
        if (remaining == 0) return error.WorkerDidNotFinish;
        remaining -= 1;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
}
test "content manager requires stable real lease and retains owned selection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var paths = try instances.Paths.init(a, io, root);
    defer paths.deinit();
    var registry = tasks.Registry.init(a);
    defer registry.deinit();
    var leases: LeaseState = .{};
    var service = try manager.Manager.initOptions(a, io, &paths, &registry, .{ .lease = leases.lease() });
    defer service.deinit();
    try std.testing.expectError(error.InvalidConnections, service.setDownloadConnections(0));
    try service.setDownloadConnections(64);
    try std.testing.expectError(error.InvalidConnections, service.setDownloadConnections(65));
    var owned_name = try a.dupe(u8, selected.name);
    var instance = selected;
    instance.name = owned_name;
    try service.select(instance);
    owned_name[0] = 'X';
    a.free(owned_name);
    try std.testing.expect(leases.held);
    try std.testing.expect(registry.hasActive());
    try drain(&service);
    try std.testing.expectEqualStrings(selected.name, service.snapshot().instance.?.name);
    try std.testing.expect(service.snapshot().failure == null);
    try std.testing.expectEqual(@as(usize, 1), leases.acquired);
    try std.testing.expectEqual(leases.acquired, leases.released);
    try std.testing.expect(!registry.hasActive());
    leases.blocked = true;
    try std.testing.expectError(error.InstanceRunning, service.refresh());
    try std.testing.expect(!service.isBusy());
}

fn versionFixture(allocator: std.mem.Allocator, provider: config.SourceKind, project: []const u8, id: []const u8, filename: []const u8, bytes: []const u8) !providers.Owned(providers.Version) {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();
    const g = arena.allocator();
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hash = std.fmt.bytesToHex(digest, .lower);
    const files = try g.alloc(providers.File, 1);
    files[0] = .{ .filename = try g.dupe(u8, filename), .hashes = .{ .sha256 = try g.dupe(u8, &hash) }, .size = bytes.len, .primary = true, .download = .{ .manual_required = .{ .official_page = "https://www.curseforge.com/minecraft/mc-mods/example/files/2", .reason = .provider_disabled } } };
    const value: providers.Version = .{ .provider = provider, .project_id = try g.dupe(u8, project), .id = try g.dupe(u8, id), .name = "Fixture", .minecraft_versions = &.{"1.20.1"}, .loaders = &.{"minecraft"}, .files = files, .dependencies = &.{} };
    return .{ .arena = arena, .value = value };
}
test "content manager manual hash validation commit backups conflict keep and removal" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".minecraft/versions/Display Name");
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var paths = try instances.Paths.init(a, io, root);
    defer paths.deinit();
    var registry = tasks.Registry.init(a);
    defer registry.deinit();
    var leases: LeaseState = .{};
    var service = try manager.Manager.initOptions(a, io, &paths, &registry, .{ .lease = leases.lease() });
    defer service.deinit();
    try service.select(selected);
    try drain(&service);
    var version = try versionFixture(a, .modrinth, "1", "2", "sample.jar", "payload");
    defer version.deinit();
    try service.prepareVersion(version.value, .mod, &.{});
    try drain(&service);
    try std.testing.expect(service.snapshot().failure == null);
    const missing = service.snapshot().proposal.?;
    try std.testing.expectEqual(@as(usize, 1), missing.missing_manual);
    const missing_status = manualStatus(missing, "mods/sample.jar").?;
    try std.testing.expect(!missing_status.verified and missing_status.source_absolute_path == null);
    try std.testing.expect(!missing.ready);
    try std.testing.expectError(error.IncompleteContent, service.commit());
    try tmp.dir.writeFile(io, .{ .sub_path = "supplied.jar", .data = "wrong" });
    const supplied = try std.fs.path.join(a, &.{ root, "supplied.jar" });
    defer a.free(supplied);
    const mapping: install.ManualFile = .{ .path = "mods/sample.jar", .source_absolute_path = supplied };
    try service.resolve(&.{}, &.{}, &.{mapping}, &.{});
    try drain(&service);
    try std.testing.expectEqual(error.SizeMismatch, service.snapshot().failure.?);
    try std.testing.expect(service.snapshot().proposal.? == missing);
    try std.testing.expect(!manualStatus(service.snapshot().proposal.?, "mods/sample.jar").?.verified);
    try tmp.dir.writeFile(io, .{ .sub_path = "supplied.jar", .data = "payload" });
    try service.resolve(&.{}, &.{}, &.{mapping}, &.{});
    try drain(&service);
    try std.testing.expect(service.snapshot().proposal.?.ready);
    const checked_status = manualStatus(service.snapshot().proposal.?, "mods/sample.jar").?;
    try std.testing.expect(checked_status.verified);
    try std.testing.expectEqualStrings(supplied, checked_status.source_absolute_path.?);
    const acquired = leases.acquired;
    try service.commit();
    try std.testing.expect(leases.held and registry.hasActive());
    try drain(&service);
    try std.testing.expectEqual(@as(usize, acquired + 2), leases.acquired);
    try std.testing.expectEqual(leases.acquired, leases.released);
    try std.testing.expect(service.snapshot().failure == null);
    try std.testing.expect(service.snapshot().report.?.committed);
    try std.testing.expectEqual(@as(usize, 1), service.snapshot().installed.len);
    try std.testing.expect(!service.snapshot().recovery_required);
    const actual = try tmp.dir.readFileAlloc(io, ".minecraft/versions/Display Name/mods/sample.jar", a, .limited(1024));
    defer a.free(actual);
    try std.testing.expectEqualStrings("payload", actual);
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Display Name/mods/sample.jar", .data = "local edit" });
    try service.prepareRemove("mods/sample.jar");
    try drain(&service);
    try std.testing.expect(!service.snapshot().proposal.?.ready);
    try std.testing.expectEqual(@as(usize, 1), service.snapshot().proposal.?.plan.conflicts.len);
    try service.resolve(&.{}, &.{.{ .path = "mods/sample.jar", .choice = .keep_local }}, &.{}, &.{});
    try drain(&service);
    try std.testing.expect(service.snapshot().proposal.?.ready);
    try std.testing.expect(!service.snapshot().proposal.?.plan.fully_applied);
    try service.commit();
    try drain(&service);
    try std.testing.expect(!service.snapshot().report.?.fully_applied);
    try std.testing.expectEqual(@as(usize, 1), service.snapshot().installed.len);
    try service.prepareRemove("mods/sample.jar");
    try drain(&service);
    try service.resolve(&.{}, &.{.{ .path = "mods/sample.jar", .choice = .replace }}, &.{}, &.{});
    try drain(&service);
    try std.testing.expect(service.snapshot().proposal.?.ready);
    const review = service.snapshot().proposal.?;
    try std.testing.expectEqual(manifest.ActionKind.backup, review.plan.actions[0].kind);
    try std.testing.expectEqual(manifest.ActionKind.remove, review.plan.actions[1].kind);
    try service.commit();
    try drain(&service);
    try std.testing.expectEqual(@as(usize, 0), service.snapshot().installed.len);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".minecraft/versions/Display Name/mods/sample.jar", .{}));
}
const HttpFixture = struct {
    status: u16 = 200,
    body: []const u8,
    url_buffer: [8192]u8 = undefined,
    url_len: usize = 0,
    entered: std.atomic.Value(bool) = .init(false),
    wait_for_cancel: bool = false,
    fn execute(context: ?*anyopaque, allocator: std.mem.Allocator, worker_io: std.Io, request: http.Request) !http.Response {
        const self: *HttpFixture = @ptrCast(@alignCast(context.?));
        try std.testing.expect(request.require_public_address and !request.follow_redirects);
        if (request.url.len > self.url_buffer.len) return error.UrlTooLong;
        @memcpy(self.url_buffer[0..request.url.len], request.url);
        self.url_len = request.url.len;
        self.entered.store(true, .release);
        if (self.wait_for_cancel) {
            while (!request.cancel.?.load(.acquire)) try worker_io.sleep(.fromMilliseconds(1), .awake);
            return error.Canceled;
        }
        const body = try allocator.dupe(u8, self.body);
        return .{ .allocator = allocator, .status = self.status, .body = body, .allocation = body };
    }
};
const catalog_fixture =
    \\{"hits":[{"project_id":"project","project_type":"shader","title":"Shader","description":"Fixture"}],"total_hits":1}
;
test "content manager real Modrinth request retained failure and worker cancellation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var paths = try instances.Paths.init(a, io, root);
    defer paths.deinit();
    var registry = tasks.Registry.init(a);
    defer registry.deinit();
    var leases: LeaseState = .{};
    var fixture: HttpFixture = .{ .body = catalog_fixture };
    var service = try manager.Manager.initOptions(a, io, &paths, &registry, .{ .lease = leases.lease(), .transport_options = .{ .fixture_http = HttpFixture.execute, .fixture_context = &fixture } });
    defer service.deinit();
    try service.select(selected);
    try drain(&service);
    try service.search("a & b", .shader, 40);
    try drain(&service);
    try std.testing.expect(service.snapshot().failure == null);
    try std.testing.expectEqualStrings("Shader", service.snapshot().catalog[0].name);
    const catalog_ptr = service.snapshot().catalog.ptr;
    const url = fixture.url_buffer[0..fixture.url_len];
    try std.testing.expect(std.mem.indexOf(u8, url, "a%20%26%20b") != null);
    try std.testing.expect(std.mem.indexOf(u8, url, "project_type%3Ashader") != null);
    try std.testing.expect(std.mem.indexOf(u8, url, "categories%3A") == null);
    try std.testing.expect(std.mem.indexOf(u8, url, "offset=40") != null);
    fixture.status = 429;
    try service.search("retry", .shader, 0);
    try drain(&service);
    try std.testing.expectEqual(error.RateLimited, service.snapshot().failure.?);
    try std.testing.expect(service.snapshot().catalog.ptr == catalog_ptr);
    fixture.status = 200;
    fixture.wait_for_cancel = true;
    fixture.entered.store(false, .release);
    try service.search("cancel", .mod, 0);
    while (!fixture.entered.load(.acquire)) try io.sleep(.fromMilliseconds(1), .awake);
    service.cancel();
    try std.testing.expect(service.isBusy() and registry.hasActive());
    try drain(&service);
    try std.testing.expectEqual(error.Canceled, service.snapshot().failure.?);
    try std.testing.expect(service.snapshot().catalog.ptr == catalog_ptr);
    try std.testing.expect(!registry.hasActive());
}
fn manualStatus(proposal: *const manager.Proposal, path: []const u8) ?manager.ManualSourceStatus {
    for (proposal.manual_source_status) |status| if (std.mem.eql(u8, status.path, path)) return status;
    return null;
}

