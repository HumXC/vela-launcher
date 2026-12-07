const std = @import("std");
const credentials = @import("credentials.zig");
const tokens = @import("microsoft_token_store.zig");
const Store = tokens.Store;
const envelope = @import("microsoft_token_envelope.zig");
const testing = std.testing;
const io = testing.io;
const a = testing.allocator;
const reference = "0123456789abcdef0123456789abcdef";
const filename = ".vela/microsoft-token-" ++ reference ++ ".enc";
const token = "synthetic-refresh-token-marker";

const Vault = struct {
    value: ?credentials.Secret = null,
    fail_put_after_commit: bool = false,
    fail_delete: bool = false,
    cancel_on_get: ?*std.atomic.Value(bool) = null,
    cancel_on_put: ?*std.atomic.Value(bool) = null,
    reads: usize = 0,

    fn store(self: *Vault) credentials.Store {
        return .{ .ctx = self, .vtable = &.{ .get = get, .put = put, .delete = delete } };
    }
    fn clear(self: *Vault) void {
        if (self.value) |*secret| secret.deinit();
        self.value = null;
    }
    fn get(ctx: *anyopaque, allocator: std.mem.Allocator, ref: []const u8) credentials.Error!credentials.Secret {
        const self: *Vault = @ptrCast(@alignCast(ctx));
        std.debug.assert(std.mem.eql(u8, ref, reference));
        self.reads += 1;
        if (self.cancel_on_get) |cancel| cancel.store(true, .release);
        const value = self.value orelse return error.NotFound;
        return .{ .allocator = allocator, .bytes = try allocator.dupe(u8, value.bytes) };
    }
    fn put(ctx: *anyopaque, ref: []const u8, bytes: []const u8) credentials.Error!void {
        const self: *Vault = @ptrCast(@alignCast(ctx));
        std.debug.assert(std.mem.eql(u8, ref, reference));
        self.clear();
        self.value = .{ .allocator = a, .bytes = try a.dupe(u8, bytes) };
        if (self.cancel_on_put) |cancel| cancel.store(true, .release);
        if (self.fail_put_after_commit) return error.StorageFailure;
    }
    fn delete(ctx: *anyopaque, ref: []const u8) credentials.Error!void {
        const self: *Vault = @ptrCast(@alignCast(ctx));
        std.debug.assert(std.mem.eql(u8, ref, reference));
        if (self.fail_delete) return error.Denied;
        if (self.value == null) return error.NotFound;
        self.clear();
    }
};

const Fixture = struct {
    tmp: testing.TmpDir,
    path: []u8,
    vault: Vault = .{},
    staged: usize = 0,
    stage_failure: bool = false,
    cancel_on_stage: ?*std.atomic.Value(bool) = null,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const n = try tmp.dir.realPath(io, &buffer);
        return .{ .tmp = tmp, .path = try a.dupe(u8, buffer[0..n]) };
    }
    fn deinit(self: *Fixture) void {
        self.vault.clear();
        a.free(self.path);
        self.tmp.cleanup();
    }
    fn store(self: *Fixture) Store {
        return .{ .allocator = a, .io = io, .root = self.path, .keys = self.vault.store() };
    }
    fn stage(self: *Fixture) tokens.Stage {
        return .{ .ctx = self, .run = record };
    }
    fn record(ctx: *anyopaque, ref: credentials.Reference) tokens.Error!void {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        std.debug.assert(std.mem.eql(u8, &ref, reference));
        self.staged += 1;
        if (self.stage_failure) return error.StorageFailure;
        if (self.cancel_on_stage) |cancel| cancel.store(true, .release);
    }
    fn disk(self: *Fixture) ![]u8 {
        return self.tmp.dir.readFileAlloc(io, filename, a, .limited(envelope.max_envelope_bytes));
    }
    fn expectToken(self: *Fixture, want: []const u8) !void {
        var result = try self.store().get(a, reference, null);
        defer result.deinit();
        try testing.expectEqualStrings(want, result.bytes);
    }
};

test "Microsoft store publishes ciphertext, authenticates rotation and removes both resources" {
    var f = try Fixture.init();
    defer f.deinit();
    const store = f.store();
    try store.put(reference, token, f.stage(), null);
    const before = try f.disk();
    defer a.free(before);
    try testing.expect(std.mem.indexOf(u8, before, token) == null);
    const key = try a.dupe(u8, f.vault.value.?.bytes);
    defer a.free(key);
    try testing.expect(std.mem.indexOf(u8, key, token) == null);
    try testing.expect(std.mem.indexOf(u8, before, key) == null);
    try f.expectToken(token);
    try testing.expectError(error.ReferenceInUse, store.put(reference, "collision", f.stage(), null));
    try testing.expectEqual(@as(usize, 1), f.staged);
    try f.expectToken(token);
    try store.rotate(reference, "replacement", null);
    const after = try f.disk();
    defer a.free(after);
    try testing.expect(!std.mem.eql(u8, before, after));
    try testing.expectEqualSlices(u8, key, f.vault.value.?.bytes);
    try f.expectToken("replacement");
    try store.delete(reference, null);
    try testing.expect(f.vault.value == null);
    try testing.expectError(error.FileNotFound, f.disk());
    try store.delete(reference, null);
}

test "Microsoft store rejects missing halves, raw vault tokens and unauthenticated disk bytes" {
    var f = try Fixture.init();
    defer f.deinit();
    const store = f.store();
    try f.vault.store().put(reference, token);
    try testing.expectError(error.NotFound, store.get(a, reference, null));
    try testing.expectEqual(@as(usize, 0), f.vault.reads);
    try testing.expectError(error.NotFound, store.rotate(reference, token, null));
    try testing.expectError(error.ReferenceInUse, store.put(reference, token, f.stage(), null));
    try store.delete(reference, null);
    try store.put(reference, token, f.stage(), null);
    f.vault.clear();
    try testing.expectError(error.NotFound, store.get(a, reference, null));
    try testing.expectError(error.NotFound, store.rotate(reference, token, null));
    try testing.expectError(error.ReferenceInUse, store.put(reference, token, f.stage(), null));
    try f.vault.store().put(reference, token);
    try testing.expectError(error.InvalidSecret, store.get(a, reference, null));
    try store.delete(reference, null);
    try store.put(reference, token, f.stage(), null);
    try f.tmp.dir.writeFile(io, .{ .sub_path = filename, .data = token });
    try testing.expectError(error.InvalidSecret, store.get(a, reference, null));
    try testing.expectError(error.InvalidSecret, store.rotate(reference, "overwrite", null));
    const unchanged = try f.disk();
    defer a.free(unchanged);
    try testing.expectEqualSlices(u8, token, unchanged);
    try store.delete(reference, null);
}

test "Microsoft store removes claimed ciphertext when staging fails or cancels" {
    var f = try Fixture.init();
    defer f.deinit();
    const store = f.store();
    f.stage_failure = true;
    try testing.expectError(error.StorageFailure, store.put(reference, token, f.stage(), null));
    try testing.expectError(error.FileNotFound, f.disk());
    try testing.expect(f.vault.value == null);
    f.stage_failure = false;
    var cancel = std.atomic.Value(bool).init(false);
    f.cancel_on_stage = &cancel;
    try testing.expectError(error.Cancelled, store.put(reference, token, f.stage(), &cancel));
    try testing.expectError(error.FileNotFound, f.disk());
    try testing.expect(f.vault.value == null);
}

test "Microsoft store cancellation respects the vault commit point" {
    var f = try Fixture.init();
    defer f.deinit();
    const store = f.store();
    var cancel = std.atomic.Value(bool).init(true);
    try testing.expectError(error.Cancelled, store.put(reference, token, f.stage(), &cancel));
    try testing.expectError(error.FileNotFound, f.disk());
    try testing.expect(f.vault.value == null);
    cancel.store(false, .release);
    f.vault.cancel_on_put = &cancel;
    try store.put(reference, token, f.stage(), &cancel);
    try testing.expect(cancel.load(.acquire));
    try f.expectToken(token);
    try testing.expectError(error.Cancelled, store.delete(reference, &cancel));
    cancel.store(false, .release);
    f.vault.cancel_on_get = &cancel;
    try testing.expectError(error.Cancelled, store.rotate(reference, "unpublished", &cancel));
    try f.expectToken(token);
    try store.delete(reference, null);
}

test "Microsoft store cleans ambiguous vault commits and one-sided entries on retry" {
    var f = try Fixture.init();
    defer f.deinit();
    const store = f.store();
    f.vault.fail_put_after_commit = true;
    try testing.expectError(error.StorageFailure, store.put(reference, token, f.stage(), null));
    try f.expectToken(token);
    f.vault.fail_delete = true;
    try testing.expectError(error.Denied, store.delete(reference, null));
    try f.expectToken(token);
    f.vault.fail_delete = false;
    f.vault.clear();
    try store.delete(reference, null);
    try testing.expectError(error.FileNotFound, f.disk());
    f.vault.fail_put_after_commit = false;
    try f.vault.store().put(reference, "dummy");
    try store.delete(reference, null);
    try testing.expect(f.vault.value == null);
}

test "Microsoft store rejects unsafe references and linked files before consuming vault bytes" {
    var f = try Fixture.init();
    defer f.deinit();
    const store = f.store();
    try testing.expectError(error.InvalidReference, store.get(a, "../invalid", null));
    try testing.expectError(error.InvalidReference, store.delete("../invalid", null));
    try testing.expectError(error.InvalidReference, store.put("../invalid", token, f.stage(), null));
    try testing.expectEqual(@as(usize, 0), f.vault.reads);
    if (@import("builtin").os.tag == .windows) return;
    try f.tmp.dir.createDir(io, ".vela", .fromMode(0o700));
    try f.tmp.dir.writeFile(io, .{ .sub_path = "outside", .data = "untouched" });
    try f.tmp.dir.symLink(io, "../outside", filename, .{});
    try testing.expectError(error.StorageFailure, store.get(a, reference, null));
    try testing.expectError(error.StorageFailure, store.put(reference, token, f.stage(), null));
    try testing.expectEqual(@as(usize, 0), f.vault.reads);
    try testing.expectEqual(@as(usize, 0), f.staged);
    const outside = try f.tmp.dir.readFileAlloc(io, "outside", a, .limited(32));
    defer a.free(outside);
    try testing.expectEqualStrings("untouched", outside);
}

test "Microsoft store failed rotation leaves authoritative ciphertext and key readable" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    const store = f.store();
    try store.put(reference, token, f.stage(), null);
    const pending = ".vela/.microsoft-token-" ++ reference ++ ".enc.pending";
    try f.tmp.dir.createDir(io, pending, .fromMode(0o700));
    try testing.expectError(error.StorageFailure, store.rotate(reference, "next", null));
    try f.expectToken(token);
    try f.tmp.dir.deleteDir(io, pending);
    try store.rotate(reference, "next", null);
    try f.expectToken("next");
}
