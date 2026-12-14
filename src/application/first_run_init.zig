//! First-run network initialization for Simplified Chinese environments.
//!
//! When the launcher starts for the first time (no `.vela/config.json` yet) in a
//! Simplified Chinese locale, this controller runs a non-blocking background probe:
//!   1. Detect whether a system proxy is configured and actually reachable.
//!      If reachable, switch launcher proxy mode to `.system`.
//!   2. Otherwise leave proxy settings untouched, switch Minecraft/loader downloads
//!      to BMCLAPI and Modrinth/CurseForge content to MCIMirror, and probe each
//!      preset GitHub mirror to select the first reachable one for launcher updates.
const std = @import("std");
const config = @import("../core/config.zig");
const download_mirror = @import("../core/download_mirror.zig");
const http = @import("../core/http_transport.zig");
const manifest = @import("../core/update_manifest.zig");
const proxy_policy = @import("../core/proxy_policy.zig");

const Allocator = std.mem.Allocator;

pub const preset_github_mirrors = [_]download_mirror.GithubMode{
    .ghfast,
    .ghproxy,
    .gh_llkk,
    .hk_ghproxy,
};

pub const Outcome = union(enum) {
    use_system_proxy,
    use_mirrors: download_mirror.GithubMode,
};

pub fn mirrorDisplayName(mode: download_mirror.GithubMode) []const u8 {
    return switch (mode) {
        .ghfast => "ghfast.top",
        .ghproxy => "gh-proxy.com",
        .gh_llkk => "gh.llkk.cc",
        .hk_ghproxy => "hk.gh-proxy.com",
        .official, .custom => "",
    };
}

pub const ProbeHooks = struct {
    ctx: ?*anyopaque = null,
    testSystemProxy: *const fn (ctx: ?*anyopaque) bool,
    testGithubMirror: *const fn (ctx: ?*anyopaque, mode: download_mirror.GithubMode) bool,
};

pub fn decideOutcome(hooks: ProbeHooks, cancelled: *const std.atomic.Value(bool)) ?Outcome {
    if (cancelled.load(.acquire)) return null;
    if (hooks.testSystemProxy(hooks.ctx)) {
        if (cancelled.load(.acquire)) return null;
        return .use_system_proxy;
    }
    for (preset_github_mirrors) |mode| {
        if (cancelled.load(.acquire)) return null;
        if (hooks.testGithubMirror(hooks.ctx, mode)) {
            if (cancelled.load(.acquire)) return null;
            return .{ .use_mirrors = mode };
        }
    }
    if (cancelled.load(.acquire)) return null;
    return .{ .use_mirrors = .official };
}

pub const ApplyResult = struct {
    proxy_switched: bool = false,
    mirrors_switched: bool = false,
    github_mirror: ?download_mirror.GithubMode = null,

    pub fn any(self: ApplyResult) bool {
        return self.proxy_switched or self.mirrors_switched or self.github_mirror != null;
    }
};

/// Persists the chosen first-run defaults without clobbering any setting the user
/// already modified while the background probe was in flight.
pub fn applyOutcome(store: *config.Store, outcome: Outcome) !ApplyResult {
    var doc = store.snapshot().*;
    var result: ApplyResult = .{};
    switch (outcome) {
        .use_system_proxy => {
            if (doc.settings.proxy.mode == .direct) {
                doc.settings.proxy.mode = .system;
                result.proxy_switched = true;
            }
        },
        .use_mirrors => |gh_mode| {
            if (doc.settings.download_mirror == .official) {
                doc.settings.download_mirror = .bmclapi;
                result.mirrors_switched = true;
            }
            if (doc.settings.content_mirror == .official) {
                doc.settings.content_mirror = .mcim;
                result.mirrors_switched = true;
            }
            if (gh_mode != .official and doc.settings.github_mirror == .official) {
                doc.settings.github_mirror = gh_mode;
                result.github_mirror = gh_mode;
            }
        },
    }
    if (!result.any()) return result;
    try store.update(doc);
    return result;
}

pub const Controller = struct {
    allocator: Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    cancelled: std.atomic.Value(bool) = .init(false),
    probe_cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    outcome: ?Outcome = null,
    started: bool = false,
    consumed: bool = false,

    pub fn init(a: Allocator, io: std.Io, environ: *const std.process.Environ.Map) Controller {
        return .{
            .allocator = a,
            .io = io,
            .environ = environ,
        };
    }

    pub fn start(self: *Controller) void {
        if (self.started) return;
        self.started = true;
        self.cancelled.store(false, .release);
        self.probe_cancel.store(false, .release);
        self.done.store(false, .release);
        self.thread = std.Thread.spawn(.{}, workerMain, .{self}) catch {
            self.done.store(true, .release);
            return;
        };
    }

    pub fn cancel(self: *Controller) void {
        self.cancelled.store(true, .release);
        self.probe_cancel.store(true, .release);
    }

    pub const PollResult = union(enum) {
        running,
        completed: Outcome,
        canceled,
        failed,
    };

    pub fn poll(self: *Controller) PollResult {
        if (self.consumed) return .failed;
        if (self.thread) |thread| {
            if (!self.done.load(.acquire)) return .running;
            thread.join();
            self.thread = null;
        } else if (!self.started) {
            return .failed;
        }
        self.consumed = true;
        if (self.cancelled.load(.acquire)) return .canceled;
        if (self.outcome) |outcome| return .{ .completed = outcome };
        return .failed;
    }

    pub fn deinit(self: *Controller) void {
        self.cancel();
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
    }

    fn workerMain(self: *Controller) void {
        defer self.done.store(true, .release);
        if (self.cancelled.load(.acquire)) return;
        if (probeSystemProxy(self)) {
            if (!self.cancelled.load(.acquire)) self.outcome = .use_system_proxy;
            return;
        }
        if (self.cancelled.load(.acquire)) return;
        const chosen = self.probeGithubMirrorsConcurrent();
        if (!self.cancelled.load(.acquire)) {
            self.outcome = .{ .use_mirrors = chosen };
        }
    }

    /// Probes all preset GitHub mirrors concurrently and cancels remaining probes
    /// as soon as the fastest reachable mirror returns a valid release index.
    fn probeGithubMirrorsConcurrent(self: *Controller) download_mirror.GithubMode {
        const MirrorProbeTask = struct {
            controller: *Controller,
            index: i32,
            mode: download_mirror.GithubMode,
            winner: *std.atomic.Value(i32),

            fn run(task: *@This()) void {
                if (task.controller.probe_cancel.load(.acquire)) return;
                if (probeGithubMirror(task.controller, task.mode)) {
                    if (task.winner.cmpxchgStrong(-1, task.index, .acq_rel, .acquire) == null) {
                        task.controller.probe_cancel.store(true, .release);
                    }
                }
            }
        };

        var winner: std.atomic.Value(i32) = .init(-1);
        var tasks: [preset_github_mirrors.len]MirrorProbeTask = undefined;
        var threads: [preset_github_mirrors.len]?std.Thread = @splat(null);
        for (preset_github_mirrors, 0..) |mode, i| {
            tasks[i] = .{
                .controller = self,
                .index = @intCast(i),
                .mode = mode,
                .winner = &winner,
            };
            threads[i] = std.Thread.spawn(.{}, MirrorProbeTask.run, .{&tasks[i]}) catch null;
        }
        for (threads) |maybe_thread| {
            if (maybe_thread) |t| t.join();
        }
        const idx = winner.load(.acquire);
        if (idx >= 0 and idx < preset_github_mirrors.len) {
            return preset_github_mirrors[@intCast(idx)];
        }
        return .official;
    }

    fn probeSystemProxy(ctx: ?*anyopaque) bool {
        const self: *Controller = @ptrCast(@alignCast(ctx.?));
        var policy = proxy_policy.Policy.init(self.allocator, self.io, .{ .mode = .system }, self.environ, null) catch return false;
        defer policy.deinit();
        var route = policy.resolve(self.io, manifest.index_url) catch return false;
        defer route.deinit();
        if (route.proxy.len == 0) return false;

        var client = http.Client.init(self.allocator, self.io, .{ .proxy_policy = &policy }) catch return false;
        defer client.deinit();
        var response = client.execute(.{
            .url = manifest.index_url,
            .max_response_bytes = manifest.max_index_bytes,
            .timeout_ms = 8_000,
            .cancel = &self.cancelled,
        }) catch return false;
        defer response.deinit();
        if (response.status < 200 or response.status >= 300) return false;
        var parsed = manifest.parseIndex(self.allocator, response.body) catch return false;
        parsed.deinit();
        return true;
    }

    fn probeGithubMirror(ctx: ?*anyopaque, mode: download_mirror.GithubMode) bool {
        const self: *Controller = @ptrCast(@alignCast(ctx.?));
        const rewritten = (download_mirror.rewriteGithubSentinel(self.allocator, mode, "", manifest.index_url) catch return false) orelse return false;
        defer self.allocator.free(rewritten);

        var direct_policy = proxy_policy.Policy.init(self.allocator, self.io, .{ .mode = .direct }, self.environ, null) catch return false;
        defer direct_policy.deinit();
        var client = http.Client.init(self.allocator, self.io, .{ .proxy_policy = &direct_policy }) catch return false;
        defer client.deinit();
        var response = client.execute(.{
            .url = rewritten,
            .max_response_bytes = manifest.max_index_bytes,
            .timeout_ms = 6_000,
            .cancel = &self.probe_cancel,
        }) catch return false;
        defer response.deinit();
        if (response.status < 200 or response.status >= 300) return false;
        var parsed = manifest.parseIndex(self.allocator, response.body) catch return false;
        parsed.deinit();
        return true;
    }
};

test "first-run init prefers reachable system proxy and leaves mirrors official" {
    const Fake = struct {
        fn sysOk(_: ?*anyopaque) bool {
            return true;
        }
        fn ghFail(_: ?*anyopaque, _: download_mirror.GithubMode) bool {
            return false;
        }
    };
    var cancelled: std.atomic.Value(bool) = .init(false);
    const out = decideOutcome(.{ .testSystemProxy = Fake.sysOk, .testGithubMirror = Fake.ghFail }, &cancelled).?;
    try std.testing.expect(out == .use_system_proxy);
}

test "first-run init probes github mirrors in order when system proxy is unavailable" {
    const Fake = struct {
        fn sysFail(_: ?*anyopaque) bool {
            return false;
        }
        fn ghSecondOnly(_: ?*anyopaque, mode: download_mirror.GithubMode) bool {
            return mode == .ghproxy;
        }
        fn ghNone(_: ?*anyopaque, _: download_mirror.GithubMode) bool {
            return false;
        }
    };
    var cancelled: std.atomic.Value(bool) = .init(false);
    const out1 = decideOutcome(.{ .testSystemProxy = Fake.sysFail, .testGithubMirror = Fake.ghSecondOnly }, &cancelled).?;
    try std.testing.expectEqual(download_mirror.GithubMode.ghproxy, out1.use_mirrors);

    const out2 = decideOutcome(.{ .testSystemProxy = Fake.sysFail, .testGithubMirror = Fake.ghNone }, &cancelled).?;
    try std.testing.expectEqual(download_mirror.GithubMode.official, out2.use_mirrors);
}

test "applyOutcome persists defaults without overwriting user edits" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    var store = try config.Store.init(a, io, root);
    defer store.deinit();
    try std.testing.expect(!store.existed_on_open);

    const res1 = try applyOutcome(&store, .{ .use_mirrors = .gh_llkk });
    try std.testing.expect(res1.mirrors_switched);
    try std.testing.expectEqual(@as(?download_mirror.GithubMode, .gh_llkk), res1.github_mirror);
    try std.testing.expectEqual(config.DownloadMirror.bmclapi, store.snapshot().settings.download_mirror);
    try std.testing.expectEqual(config.ContentMirror.mcim, store.snapshot().settings.content_mirror);
    try std.testing.expectEqual(config.GithubMirror.gh_llkk, store.snapshot().settings.github_mirror);
    try std.testing.expectEqual(config.proxy_config.Mode.direct, store.snapshot().settings.proxy.mode);

    // Re-applying mirrors again is a no-op once already set.
    const res2 = try applyOutcome(&store, .{ .use_mirrors = .ghfast });
    try std.testing.expect(!res2.any());
    try std.testing.expectEqual(config.GithubMirror.gh_llkk, store.snapshot().settings.github_mirror);
}

test "controller poll distinguishes canceled and failed states" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();

    // Unstarted controller reports .failed.
    var unstarted = Controller.init(a, io, &env);
    defer unstarted.deinit();
    try std.testing.expectEqual(Controller.PollResult.failed, unstarted.poll());

    // Canceled controller reports .canceled rather than .failed.
    var canceled = Controller.init(a, io, &env);
    defer canceled.deinit();
    canceled.started = true;
    canceled.done.store(true, .release);
    canceled.cancel();
    try std.testing.expectEqual(Controller.PollResult.canceled, canceled.poll());
}
