const std = @import("std");
const accounts = @import("../application/accounts_manager.zig");
const config = @import("../core/config.zig");
const auth = @import("../core/auth.zig");
const credentials = @import("../core/credentials.zig");
const token_store = @import("../core/microsoft_token_store.zig");
const t = std.testing;
const a = t.allocator;
const io = t.io;

const device_json = "{\"device_code\":\"fixture-device-secret\",\"user_code\":\"FIXTURE-CODE\",\"verification_uri\":\"https://www.microsoft.com/link\",\"expires_in\":900,\"interval\":1}";
const oauth_json = "{\"access_token\":\"fixture-msa-secret\",\"refresh_token\":\"fixture-refresh-secret\",\"expires_in\":3600,\"token_type\":\"Bearer\"}";
const xbl_json = "{\"Token\":\"fixture-xbl-secret\",\"DisplayClaims\":{\"xui\":[{\"uhs\":\"123456789\"}]}}";
const xsts_json = "{\"Token\":\"fixture-xsts-secret\",\"DisplayClaims\":{\"xui\":[{\"uhs\":\"123456789\"}]}}";
const mc_json = "{\"access_token\":\"fixture-minecraft-secret\",\"expires_in\":3600}";
const entitlement_json = "{\"items\":[{\"name\":\"game_minecraft\"}]}";
const profile_json = "{\"id\":\"00112233445566778899aabbccddeeff\",\"name\":\"FixturePlayer\"}";
const saved_ref: credentials.Reference = @splat('a');
const orphan_ref: credentials.Reference = @splat('b');
const Step = struct { suffix: []const u8, body: []const u8, status: u16 = 200, method: auth.Method = .post };
const happy = [_]Step{
    .{ .suffix = "/devicecode", .body = device_json },
    .{ .suffix = "/token", .body = oauth_json },
    .{ .suffix = "/user/authenticate", .body = xbl_json },
    .{ .suffix = "/xsts/authorize", .body = xsts_json },
    .{ .suffix = "/login_with_xbox", .body = mc_json },
    .{ .suffix = "/entitlements/mcstore", .body = entitlement_json, .method = .get },
    .{ .suffix = "/minecraft/profile", .body = profile_json, .method = .get },
};

// All fixture state is inspected only after tick has joined its worker.
pub const Fake = struct {
    main_thread: std.Thread.Id = 0,
    called_on_main: std.atomic.Value(bool) = .init(false),
    entered: std.atomic.Value(bool) = .init(false),
    exited: std.atomic.Value(bool) = .init(false),
    saw_http_cancel: std.atomic.Value(bool) = .init(false),
    steps: []const Step = &happy,
    requests: usize = 0,
    block_http: bool = false,
    keyring_read_error: ?credentials.Error = null,
    expect_refresh_request: bool = false,
    cancel_on_put: bool = false,
    last_cancel: ?*const auth.CancelToken = null,
    secret: [256]u8 = @splat(0),
    secret_len: usize = 0,
    ref: credentials.Reference = saved_ref,
    puts: usize = 0,
    gets: usize = 0,
    deletes: usize = 0,
    last_deleted_ref: ?credentials.Reference = null,
    entropy_byte: u8 = 0xab,
    entropy_calls: usize = 0,
    fail_put_after_commit: bool = false,
    fail_delete: bool = false,
    fail_stage: bool = false,
    refs: [8]credentials.Reference = undefined,
    refs_len: usize = 0,
    stages: usize = 0,
    removes: usize = 0,
    reference_calls: usize = 0,
    stage_before_put: bool = true,

    fn from(ctx: *anyopaque) *Fake {
        return @ptrCast(@alignCast(ctx));
    }
    fn workerOnly(self: *Fake) void {
        if (std.Thread.getCurrentId() == self.main_thread) self.called_on_main.store(true, .release);
    }
    pub fn fixture(self: *Fake) accounts.Fixture {
        self.main_thread = std.Thread.getCurrentId();
        return .{
            .transport = .{ .ctx = self, .kind = .fixture, .supports_post = true, .request = request },
            .store = .{ .ctx = self, .vtable = &.{ .put = put, .get = get, .delete = delete } },
            .entropy = .{ .ctx = self, .fill = entropy },
            .journal = .{ .ctx = self, .stage = stage, .remove = remove, .references = references },
        };
    }
    pub fn expectSessionRefresh(self: *Fake) void {
        self.steps = happy[1..];
        self.requests = 0;
        self.expect_refresh_request = true;
    }
    fn tokens(self: *Fake, root: []const u8) token_store.Store {
        return .{ .allocator = a, .io = io, .root = root, .keys = self.fixture().store };
    }
    fn preload(self: *Fake, root: []const u8) !void {
        // Seed persisted state independently of the worker's operation counters and failure hooks.
        var seed: Fake = .{};
        try seed.tokens(root).put(&saved_ref, "fixture-refresh-secret", .{ .ctx = &seed, .run = stageSeed }, null);
        self.secret = seed.secret;
        self.secret_len = seed.secret_len;
        self.ref = seed.ref;
    }
    fn stageSeed(ctx: *anyopaque, ref: credentials.Reference) token_store.Error!void {
        stage(ctx, ref) catch return error.StorageFailure;
    }
    fn expectRefresh(self: *const Fake, root: []const u8, ref: []const u8, expected: []const u8) !void {
        var observer: Fake = .{ .ref = self.ref, .secret = self.secret, .secret_len = self.secret_len };
        var token = try observer.tokens(root).get(a, ref, null);
        defer token.deinit();
        try t.expectEqualStrings(expected, token.bytes);
    }
    fn request(ctx: *anyopaque, allocator: std.mem.Allocator, req: auth.Request) auth.TransportError!auth.Response {
        const self = from(ctx);
        self.workerOnly();
        self.last_cancel = req.cancel;
        self.entered.store(true, .release);
        defer self.exited.store(true, .release);
        if (self.block_http) {
            const end = clockMs() + 5_000;
            while (clockMs() < end) {
                if (req.cancel) |cancel| if (cancel.cancelled()) {
                    self.saw_http_cancel.store(true, .release);
                    return error.Cancelled;
                };
                io.sleep(.fromMilliseconds(1), .awake) catch return error.TransportFailure;
            }
            return error.Timeout;
        }
        const index = self.requests;
        self.requests += 1;
        if (index >= self.steps.len) return error.TransportFailure;
        const step = self.steps[index];
        if (!std.mem.endsWith(u8, req.url, step.suffix) or req.method != step.method or
            req.timeout_ms == 0 or req.deadline_ms == 0 or req.max_response_bytes != auth.max_response_bytes) return error.TransportFailure;
        if (self.expect_refresh_request and index == 0) {
            if (std.mem.indexOf(u8, req.body, "grant_type=refresh_token") == null or
                std.mem.indexOf(u8, req.body, "refresh_token=fixture-refresh-secret") == null) return error.TransportFailure;
        }
        return .{ .status = step.status, .body = try allocator.dupe(u8, step.body) };
    }
    fn entropy(ctx: *anyopaque, bytes: []u8) error{EntropyUnavailable}!void {
        const self = from(ctx);
        self.workerOnly();
        self.entropy_calls += 1;
        @memset(bytes, self.entropy_byte);
    }
    fn put(ctx: *anyopaque, reference: []const u8, secret: []const u8) credentials.Error!void {
        const self = from(ctx);
        self.workerOnly();
        self.puts += 1;
        if (!std.mem.eql(u8, reference, &saved_ref)) {
            var staged = false;
            for (self.refs[0..self.refs_len]) |ref| if (std.mem.eql(u8, reference, &ref)) {
                staged = true;
            };
            self.stage_before_put = self.stage_before_put and staged;
        }
        if (secret.len > self.secret.len) return error.TooLarge;
        @memcpy(&self.ref, reference);
        @memset(&self.secret, 0);
        @memcpy(self.secret[0..secret.len], secret);
        self.secret_len = secret.len;
        if (self.cancel_on_put) if (self.last_cancel) |token| @constCast(token).cancel();
        if (self.fail_put_after_commit) return error.StorageFailure;
    }
    fn get(ctx: *anyopaque, allocator: std.mem.Allocator, reference: []const u8) credentials.Error!credentials.Secret {
        const self = from(ctx);
        self.workerOnly();
        self.gets += 1;
        if (self.keyring_read_error) |err| return err;
        if (self.secret_len == 0 or !std.mem.eql(u8, reference, &self.ref)) return error.NotFound;
        return .{ .allocator = allocator, .bytes = try allocator.dupe(u8, self.secret[0..self.secret_len]) };
    }
    fn delete(ctx: *anyopaque, reference: []const u8) credentials.Error!void {
        const self = from(ctx);
        self.workerOnly();
        self.deletes += 1;
        self.last_deleted_ref = reference[0..32].*;
        if (self.fail_delete) return error.StorageFailure;
        if (self.secret_len == 0 or !std.mem.eql(u8, reference, &self.ref)) return error.NotFound;
        std.crypto.secureZero(u8, &self.secret);
        self.secret_len = 0;
    }
    fn stage(ctx: *anyopaque, reference: credentials.Reference) anyerror!void {
        const self = from(ctx);
        self.workerOnly();
        self.stages += 1;
        if (self.fail_stage) return error.FixtureStageFailure;
        for (self.refs[0..self.refs_len]) |ref| if (std.mem.eql(u8, &ref, &reference)) return;
        if (self.refs_len == self.refs.len) return error.FixtureJournalFull;
        self.refs[self.refs_len] = reference;
        self.refs_len += 1;
    }
    fn remove(ctx: *anyopaque, reference: credentials.Reference) anyerror!void {
        const self = from(ctx);
        self.workerOnly();
        self.removes += 1;
        for (self.refs[0..self.refs_len], 0..) |ref, i| if (std.mem.eql(u8, &ref, &reference)) {
            self.refs_len -= 1;
            self.refs[i] = self.refs[self.refs_len];
            return;
        };
    }
    fn references(ctx: *anyopaque) []const credentials.Reference {
        const self = from(ctx);
        self.workerOnly();
        self.reference_calls += 1;
        return self.refs[0..self.refs_len];
    }
};

fn clockMs() u64 {
    return @intCast(@max(0, @divFloor(std.Io.Clock.awake.now(io).nanoseconds, 1_000_000)));
}
fn rootPath(tmp: *t.TmpDir) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &buf);
    return a.dupe(u8, buf[0..len]);
}
fn configure(store: *config.Store) !void {
    var doc = store.snapshot().*;
    doc.settings.microsoft_client_id = "fixture-public-client";
    try store.update(doc);
}
fn savedAccount(store: *config.Store) !void {
    try store.update(.{ .settings = .{ .microsoft_client_id = "fixture-public-client" }, .accounts = &.{.{ .id = "saved-online", .name = "FixturePlayer", .uuid = "00112233445566778899aabbccddeeff", .kind = .microsoft, .credential_ref = &saved_ref }}, .selected_account = "saved-online" });
}
pub fn settle(manager: *accounts.Manager, store: *config.Store) !void {
    const end = clockMs() + 8_000;
    while (clockMs() < end) {
        manager.tick(store);
        const snap = manager.snapshot();
        if (!snap.busy and snap.phase != .device_pending and snap.phase != .slow_down and snap.phase != .starting) return;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.FixtureWaitTimedOut;
}
fn waitEntered(fake: *Fake) !void {
    const end = clockMs() + 2_000;
    while (!fake.entered.load(.acquire)) {
        if (clockMs() >= end) return error.FixtureWaitTimedOut;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
}
fn expectWorkerOnly(fake: *Fake) !void {
    try t.expect(!fake.called_on_main.load(.acquire));
}
fn expectNoPlaintext(tmp: *t.TmpDir) !void {
    const dir = try tmp.dir.openDir(io, ".vela", .{ .iterate = true });
    defer dir.close(io);
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const bytes = try dir.readFileAlloc(io, entry.name, a, .limited(1024 * 1024));
        defer a.free(bytes);
        for ([_][]const u8{ "fixture-minecraft-secret", "fixture-refresh-secret", "fixture-msa-secret", "fixture-device-secret", "fixture-xbl-secret", "fixture-xsts-secret", "access_token", "refresh_token", "vela:microsoft-refresh-key:" }) |secret|
            try t.expect(std.mem.indexOf(u8, bytes, secret) == null);
    }
}

test "accounts offline UUID matches Java and validates ASCII account names" {
    try t.expectEqualStrings("5627dd98e6be3c21b8a8e92344183641", &(try accounts.offlineUuid("Steve")));
    for ([_][]const u8{ "abc", "A_1", "abcdefghijklmnop" }) |name| _ = try accounts.offlineUuid(name);
    for ([_][]const u8{ "", "ab", "abcdefghijklmnopq", "bad name", "bad-name", "bad.name", "a/b", "a\x00b", "\xffab" }) |name|
        try t.expectError(error.InvalidAccountName, accounts.offlineUuid(name));
}

test "accounts initialization is inert and unconfigured online work makes no HTTP calls" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try rootPath(&tmp);
    defer a.free(root);
    var store = try config.Store.init(a, io, root);
    defer store.deinit();
    var fake: Fake = .{};
    var manager = try accounts.Manager.initWithOptions(a, io, .{ .root = root, .fixture = fake.fixture() });
    defer manager.deinit();
    try t.expectEqual(accounts.Phase.idle, manager.snapshot().phase);
    manager.tick(&store);
    try t.expectEqual(@as(usize, 0), fake.requests);
    try t.expectEqual(@as(usize, 0), fake.gets + fake.puts + fake.deletes + fake.stages + fake.removes);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, ".vela", .{}));
    try t.expectError(error.Unconfigured, manager.startDevice(&store));
    try t.expectEqual(@as(usize, 0), fake.requests);
    var inert = try accounts.Manager.init(a, io, root);
    defer inert.deinit();
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, ".vela", .{}));
}

test "accounts offline CRUD persists, owns launch selection, and rejects UUID collisions" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try rootPath(&tmp);
    defer a.free(root);
    var store = try config.Store.init(a, io, root);
    defer store.deinit();
    var manager = try accounts.Manager.init(a, io, root);
    defer manager.deinit();
    try t.expectError(error.NoAccountSelected, manager.launchIdentity(0));
    try manager.addOffline(&store, "Steve");
    const steve_id = try a.dupe(u8, store.snapshot().accounts[0].id);
    defer a.free(steve_id);
    try t.expect(store.snapshot().selected_account == null);
    try t.expectError(error.NoAccountSelected, manager.launchIdentity(0));
    try t.expect(!manager.canLaunch(0));
    try manager.select(&store, steve_id);
    try t.expect(manager.canLaunch(0));
    try t.expect(config.validId(steve_id));
    try t.expect(!std.mem.eql(u8, steve_id, "Steve"));
    try t.expectError(error.DuplicateUuid, manager.addOffline(&store, "Steve"));
    try manager.addOffline(&store, "Alex");
    try t.expectEqualStrings(steve_id, store.snapshot().selected_account.?);
    const alex_id = try a.dupe(u8, store.snapshot().accounts[1].id);
    defer a.free(alex_id);
    try t.expect(!std.mem.eql(u8, steve_id, alex_id));
    try t.expectError(error.DuplicateUuid, manager.editOffline(&store, alex_id, "Steve"));
    try manager.select(&store, alex_id);
    var owned = try manager.cloneLaunchSession(a, 0);
    defer owned.deinit();
    try manager.editOffline(&store, alex_id, "Alex_2");
    try t.expectEqualStrings("Alex", owned.username);
    try t.expect(owned.token == null);
    const identity = try manager.launchIdentity(std.math.maxInt(u64));
    try t.expectEqualStrings("Alex_2", identity.username);
    try t.expectEqualStrings(&(try accounts.offlineUuid("Alex_2")), identity.uuid);
    try t.expect(identity.access_token == null);
    try store.update(store.snapshot().*);
    try t.expectEqualStrings("Alex_2", (try manager.launchIdentity(0)).username);
    try store.reconcile();
    const reloaded = &store;
    try t.expectEqual(@as(usize, 2), reloaded.snapshot().accounts.len);
    try t.expectEqualStrings(alex_id, reloaded.snapshot().selected_account.?);
    try manager.removeOffline(&store, alex_id);
    try t.expect(store.snapshot().selected_account == null);
    try t.expectEqual(@as(usize, 1), store.snapshot().accounts.len);
    try t.expectError(error.NoAccountSelected, manager.launchIdentity(0));
    try manager.select(&store, steve_id);
    try t.expectEqualStrings("Steve", (try manager.launchIdentity(0)).username);
    try manager.removeOffline(&store, steve_id);
    try t.expect(store.snapshot().selected_account == null);
    try t.expectError(error.NoAccountSelected, manager.launchIdentity(0));
    try t.expectError(error.AccountNotFound, manager.select(&store, "missing"));
    try t.expectError(error.AccountNotFound, manager.removeOffline(&store, "missing"));
    try expectNoPlaintext(&tmp);
}

