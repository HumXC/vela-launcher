const std = @import("std");
test {
    _ = @import("downloader_artifact_tests.zig");
    _ = @import("downloader_retry_tests.zig");
}
const curl = @import("curl");
const dl = @import("downloader.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const eq = std.testing.expectEqual;
fn baseUrl() ![]u8 {
    return std.testing.environ.getAlloc(a, "DOWNLOADER_TEST_URL") catch return error.SkipZigTest;
}
fn url(base: []const u8, path: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}{s}", .{ base, path });
}
fn wait(t: *dl.Task) !dl.Snapshot {
    const start = std.Io.Clock.awake.now(io).nanoseconds;
    while (true) {
        const state = t.snapshot();
        if (dl.terminal(state.progress.phase)) return state;
        if (std.Io.Clock.awake.now(io).nanoseconds - start > 10_000_000_000) return error.TestTimeout;
        try t.wait();
    }
}
fn success(t: *dl.Task) !dl.Snapshot {
    const state = try wait(t);
    if (state.failure) |err| {
        std.debug.print("download failed: {s}, HTTP {d}\n", .{ @errorName(err), state.http_status });
        return err;
    }
    try eq(dl.Phase.complete, state.progress.phase);
    try expect(state.result != null);
    return state;
}

test "credential scope rejection never dispatches to local fixture or follows its redirect" {
    const base = try baseUrl();
    defer a.free(base);
    try curl.globalInit();
    defer curl.globalDeinit();
    var budget = try dl.Budget.init(io, 1);
    defer budget.deinit();
    const service = try dl.Service.init(a, io, &budget, 1);
    defer service.deinit();
    const blocked_url = try url(base, "/credential-must-not-dispatch");
    defer a.free(blocked_url);
    const redirect_url = try url(base, "/redirect");
    defer a.free(redirect_url);
    for ([_][]const u8{ blocked_url, redirect_url }) |target| {
        try std.testing.expectError(error.InvalidCredentialScope, service.submit(.{
            .url = target,
            .curseforge_download_key = "fixture-only-key",
            .https_only = true,
            .follow_redirects = false,
            .require_public_address = true,
        }));
    }
    const stats_url = try url(base, "/stats");
    defer a.free(stats_url);
    const stats = try service.submit(.{ .url = stats_url, .output = .json });
    defer stats.release() catch unreachable;
    const counts = (try success(stats)).result.?.json.object;
    try expect(counts.get("/credential-must-not-dispatch") == null);
}

test "HTTPS-only requests never dispatch plaintext HTTP" {
    const base = try baseUrl();
    defer a.free(base);
    try curl.globalInit();
    defer curl.globalDeinit();
    var budget = try dl.Budget.init(io, 2);
    defer budget.deinit();
    const service = try dl.Service.init(a, io, &budget, 2);
    defer service.deinit();
    const blocked_url = try url(base, "/https-only-must-not-reach-server");
    defer a.free(blocked_url);
    const blocked = try service.submit(.{ .url = blocked_url, .https_only = true, .timeout_ms = 1000 });
    defer blocked.release() catch unreachable;
    const result = try wait(blocked);
    try eq(dl.Phase.failed, result.progress.phase);
    try eq(error.TransferFailed, result.failure.?);
    try eq(@as(u16, 0), result.http_status);
    try expect(result.result == null);
    const stats_url = try url(base, "/stats");
    defer a.free(stats_url);
    const stats = try service.submit(.{ .url = stats_url, .output = .json });
    defer stats.release() catch unreachable;
    const counts = (try success(stats)).result.?.json.object;
    try expect(counts.get("/https-only-must-not-reach-server") == null);
}
fn put(path: []const u8, data: []const u8) !void {
    const f = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer f.close(io);
    try f.writeStreamingAll(io, data);
}
fn pathIn(tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    var buf: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    return std.fmt.allocPrint(a, "{s}/{s}", .{ buf[0..n], name });
}
test "service lifecycle and shutdown rejects submissions" {
    try curl.globalInit();
    defer curl.globalDeinit();
    var budget = try dl.Budget.init(io, 2);
    defer budget.deinit();
    const s = try dl.Service.init(a, io, &budget, 2);
    defer s.deinit();
    const t = try s.submit(.{ .url = "http://127.0.0.1:1/", .timeout_ms = 100 });
    t.cancel();
    s.shutdown();
    try eq(dl.Phase.canceled, (try wait(t)).progress.phase);
    try std.testing.expectError(error.Shutdown, s.submit(.{ .url = "http://127.0.0.1:1/" }));
}
test "streamed file SHA1, mismatch preserves destination, redirect body ignored" {
    const base = try baseUrl();
    defer a.free(base);
    try curl.globalInit();
    defer curl.globalDeinit();
    var budget = try dl.Budget.init(io, 3);
    defer budget.deinit();
    const s = try dl.Service.init(a, io, &budget, 3);
    defer s.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try pathIn(&tmp, "artifact.jar");
    defer a.free(path);
    const u = try url(base, "/bytes");
    defer a.free(u);
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash("hello minecraft\n", &digest, .{});
    const t = try s.submit(.{ .url = u, .output = .{ .file = path }, .expected_sha1 = digest, .expected_size = 16 });
    _ = try success(t);
    const body = try tmp.dir.readFileAlloc(io, "artifact.jar", a, .limited(100));
    defer a.free(body);
    try std.testing.expectEqualStrings("hello minecraft\n", body);
    try t.release();
    const bad = try s.submit(.{ .url = u, .output = .{ .file = path }, .expected_sha1 = @splat(0) });
    try eq(error.Sha1Mismatch, (try wait(bad)).failure.?);
    const preserved = try tmp.dir.readFileAlloc(io, "artifact.jar", a, .limited(100));
    defer a.free(preserved);
    try std.testing.expectEqualStrings(body, preserved);
    const redirect = try url(base, "/redirect");
    defer a.free(redirect);
    const r = try s.submit(.{ .url = redirect, .output = .{ .file = path }, .expected_sha1 = digest });
    _ = try success(r);
    const blocked = try s.submit(.{ .url = redirect, .output = .{ .file = path }, .expected_sha1 = digest, .follow_redirects = false });
    const blocked_result = try wait(blocked);
    try eq(@as(u16, 302), blocked_result.http_status);
    try eq(error.HttpStatus, blocked_result.failure.?);
    const after_blocked = try tmp.dir.readFileAlloc(io, "artifact.jar", a, .limited(100));
    defer a.free(after_blocked);
    try std.testing.expectEqualStrings(body, after_blocked);
}

