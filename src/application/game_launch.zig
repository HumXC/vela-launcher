//! Local-only launch supervision. Pipe workers are joined before releasing a job.
const std = @import("std");
const library = @import("game_library.zig");
const java = @import("java_manager.zig");
const planner = @import("../core/minecraft/install_plan.zig");
const launch = @import("../core/minecraft/launch.zig");
const metadata = @import("../core/minecraft/metadata/root.zig");
const loader = @import("../core/minecraft/metadata_loader.zig");
const logs = @import("../core/logs.zig");
const capture = @import("../core/game_log_capture.zig");
const GameGroup = if (@import("builtin").os.tag == .windows) @import("game_process_windows.zig") else @import("game_process_posix.zig");
const servers = @import("../core/servers.zig");
const config = @import("../core/config.zig");
const tasks = @import("../core/tasks.zig");
const content_fs = @import("../core/content_fs.zig");
const native_extract = @import("../core/minecraft/native_extract.zig");
pub const Phase = enum { idle, preparing, running, exited, failed };
pub const EndReason = union(enum) { exited: u8, stopped, failed: anyerror, terminated };
pub const EndEvent = struct { id: u64, attempt_id: u64, reason: EndReason };
pub const Snapshot = struct {
    phase: Phase,
    failure: ?anyerror,
    exit_code: ?u8,
    version: ?[]const u8,
    version_id: ?[]const u8,
    debug: bool,
    attempt_id: u64,
};
pub const Request = struct { version: []const u8, java_path: []const u8, java_major: u32, username: []const u8, min_memory_mb: ?u32 = null, max_memory_mb: u32 = 2048 };
pub const ServerEndpoint = struct { address: []const u8, port: u16 = 25565, name: ?[]const u8 = null };
pub const LaunchOptions = struct {
    /// Stable configuration ID and explicit launcher base opt into guarded recovery checks.
    instance_id: ?[]const u8 = null,
    launcher_root: ?[]const u8 = null,
    instance_directory: ?[]const u8 = null,
    metadata_path: ?[]const u8 = null,
    /// Resolve the required Java version in the worker from installed metadata.
    resolve_java_from_metadata: bool = false,
    java_candidates: []const java.Runtime = &.{},
    debug: bool = false,
    identity: ?launch.Identity = null,
    server: ?ServerEndpoint = null,
    world: ?[]const u8 = null,
    extra_jvm: []const []const u8 = &.{},
    extra_game: []const []const u8 = &.{},
    resolution_width: ?u32 = null,
    resolution_height: ?u32 = null,
    secrets: []const []const u8 = &.{},
};
pub const LaunchGuard = struct {
    context: ?*anyopaque = null,
    /// Nonblocking main-thread reservation. ID is borrowed for this call only.
    acquire: *const fn (?*anyopaque, []const u8) anyerror!void,
    /// Main-thread release after failure or all process/capture work has joined.
    release: *const fn (?*anyopaque) void,
    /// Optional per-instance release for concurrent multi-game launches.
    release_key: ?*const fn (?*anyopaque, []const u8) void = null,
};
pub const ControllerOptions = struct {
    /// Actual final directory, normally DataPaths.logs (launcher/.vela/logs).
    log_directory: ?[]const u8 = null,
    log_limits: logs.Limits = .{},
    capture_limits: capture.Limits = .{},
    launch_guard: ?LaunchGuard = null,
    task_registry: ?*tasks.Registry = null,
};
pub const LogStatus = struct {
    dropped_packets: u64 = 0,
    disk_failure: ?anyerror = null,
    capture_failure: ?anyerror = null,
    view_failure: ?anyerror = null,
};
const worker_allocator = std.heap.page_allocator;
const Job = struct {
    arena: std.heap.ArenaAllocator = .init(worker_allocator),
    io: std.Io,
    root: []const u8,
    log_directory: []const u8,
    request: Request,
    options: LaunchOptions,
    attempt_id: u64,
    log_nonce: [16]u8,
    capture: ?*capture.Capture = null,
    future: ?std.Io.Future(void) = null,
    canceled: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    running: std.atomic.Value(bool) = .init(false),
    reason: ?EndReason = null,

    fn destroy(self: *Job) void {
        if (self.capture) |collector| collector.deinit(self.io);
        for (self.options.secrets) |secret| std.crypto.secureZero(u8, @constCast(secret));
        for (self.options.extra_jvm) |arg| std.crypto.secureZero(u8, @constCast(arg));
        for (self.options.extra_game) |arg| std.crypto.secureZero(u8, @constCast(arg));
        if (self.options.identity) |identity| std.crypto.secureZero(u8, @constCast(identity.access_token));
        self.arena.deinit();
        worker_allocator.destroy(self);
    }
    fn checkCancel(self: *const Job) !void {
        if (self.canceled.load(.acquire)) return error.Canceled;
        try self.io.checkCancel();
    }
};
pub const Session = struct {
    attempt_id: u64,
    instance_id: ?[]u8 = null,
    instance_name: []u8,
    debug: bool = false,
    phase: Phase = .preparing,
    failure: ?anyerror = null,
    exit_code: ?u8 = null,
    job: ?*Job = null,
    capture_status: capture.Status = .{},
    buffer: logs.Buffer,
    view_failure: ?anyerror = null,
    guard_held: bool = false,
    guard_key: ?[]u8 = null,
    task: ?*tasks.Task = null,
    task_id: ?u64 = null,

    fn deinit(self: *Session, a: std.mem.Allocator, io: std.Io, launch_guard: ?LaunchGuard, task_registry: ?*tasks.Registry) void {
        if (self.job) |job| {
            job.canceled.store(true, .release);
            if (job.future) |*future| future.cancel(io);
            self.releaseGuard(launch_guard);
            job.destroy();
            self.job = null;
        } else {
            self.releaseGuard(launch_guard);
        }
        if (self.task) |task| {
            if (task_registry) |registry| registry.finish(task, .canceled);
            self.task = null;
        }
        self.buffer.deinit();
        if (self.instance_id) |id| a.free(id);
        a.free(self.instance_name);
        if (self.guard_key) |key| a.free(key);
        a.destroy(self);
    }

    fn releaseGuard(self: *Session, launch_guard: ?LaunchGuard) void {
        if (!self.guard_held) return;
        if (launch_guard) |guard| {
            if (guard.release_key) |rel| {
                if (self.guard_key) |key| rel(guard.context, key) else guard.release(guard.context);
            } else {
                guard.release(guard.context);
            }
        }
        self.guard_held = false;
    }

    pub fn isActive(self: *const Session) bool {
        return self.job != null and self.job.?.future != null;
    }

    pub fn matchesInstance(self: *const Session, instance_id: ?[]const u8, instance_name: []const u8) bool {
        if (instance_id) |id| {
            if (self.instance_id) |sid| return std.mem.eql(u8, sid, id);
        }
        return std.mem.eql(u8, self.instance_name, instance_name);
    }

    pub fn snapshot(self: *const Session) Snapshot {
        const id = if (self.job) |job| job.request.version else self.instance_name;
        return .{
            .phase = self.phase,
            .failure = self.failure,
            .exit_code = self.exit_code,
            .version = id,
            .version_id = id,
            .debug = self.debug,
            .attempt_id = self.attempt_id,
        };
    }
};

pub const Controller = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    log_directory: []const u8,
    log_nonce: [16]u8,
    log_limits: logs.Limits,
    capture_limits: capture.Limits,
    launch_guard: ?LaunchGuard,
    task_registry: ?*tasks.Registry = null,
    launch_allowed: bool = true,
    empty_buffer: logs.Buffer,
    sessions: std.ArrayList(*Session) = .empty,
    selected_attempt: u64 = 0,
    attempt_id: u64 = 0,
    end_events: std.ArrayList(EndEvent) = .empty,

    pub fn init(a: std.mem.Allocator, io: std.Io, root: []const u8) !Controller {
        return initWithOptions(a, io, root, .{});
    }
    pub fn initWithOptions(a: std.mem.Allocator, io: std.Io, root: []const u8, options: ControllerOptions) !Controller {
        try validPath(root);
        const cwd = try std.process.currentPathAlloc(io, a);
        defer a.free(cwd);
        const absolute_root = try std.fs.path.resolve(a, &.{ cwd, root });
        errdefer a.free(absolute_root);
        if (options.log_directory) |directory| try validPath(directory);
        const launcher_root = if (std.mem.eql(u8, std.fs.path.basename(absolute_root), ".minecraft")) std.fs.path.dirname(absolute_root).? else absolute_root;
        const log_directory = if (options.log_directory) |directory| try std.fs.path.resolve(a, &.{ cwd, directory }) else try std.fs.path.join(a, &.{ launcher_root, ".vela", "logs" });
        errdefer a.free(log_directory);
        var empty_buffer = try logs.Buffer.init(a, options.log_limits, &.{});
        errdefer empty_buffer.deinit();
        if (options.capture_limits.max_packets == 0 or options.capture_limits.max_packets > 4096) return error.InvalidCaptureLimits;
        var nonce: [16]u8 = undefined;
        io.random(&nonce);
        return .{
            .allocator = a,
            .io = io,
            .root = absolute_root,
            .log_directory = log_directory,
            .log_nonce = nonce,
            .log_limits = options.log_limits,
            .capture_limits = options.capture_limits,
            .launch_guard = options.launch_guard,
            .task_registry = options.task_registry,
            .empty_buffer = empty_buffer,
        };
    }
    /// Hiding a window must not call this. Explicit shutdown stops/reaps all children.
    pub fn deinit(self: *Controller) void {
        for (self.sessions.items) |session| session.deinit(self.allocator, self.io, self.launch_guard, self.task_registry);
        self.sessions.deinit(self.allocator);
        self.end_events.deinit(self.allocator);
        self.empty_buffer.deinit();
        self.allocator.free(self.log_directory);
        self.allocator.free(self.root);
        self.* = undefined;
    }
    pub fn setLaunchAllowed(self: *Controller, allowed: bool) void {
        self.launch_allowed = allowed;
    }
    pub fn selectedSession(self: *const Controller) ?*Session {
        if (self.selected_attempt != 0) {
            for (self.sessions.items) |session| {
                if (session.attempt_id == self.selected_attempt) return session;
            }
        }
        return if (self.sessions.items.len > 0) self.sessions.items[self.sessions.items.len - 1] else null;
    }
    pub fn selectSession(self: *Controller, attempt_id: u64) void {
        for (self.sessions.items) |session| {
            if (session.attempt_id == attempt_id) {
                self.selected_attempt = attempt_id;
                return;
            }
        }
    }
    pub fn sessionsList(self: *const Controller) []const *Session {
        return self.sessions.items;
    }
    pub fn activeCount(self: *const Controller) usize {
        var count: usize = 0;
        for (self.sessions.items) |session| {
            if (session.phase == .preparing or session.phase == .running) count += 1;
        }
        return count;
    }
    pub fn anyRunning(self: *const Controller) bool {
        for (self.sessions.items) |session| {
            if (session.phase == .running) return true;
        }
        return false;
    }
    pub fn isInstanceRunning(self: *const Controller, instance_id: ?[]const u8, instance_name: []const u8) bool {
        for (self.sessions.items) |session| {
            if (session.phase == .running and session.matchesInstance(instance_id, instance_name)) return true;
        }
        return false;
    }
    pub fn snapshotForInstance(self: *const Controller, instance_id: ?[]const u8, instance_name: []const u8) Snapshot {
        var i = self.sessions.items.len;
        while (i > 0) {
            i -= 1;
            const session = self.sessions.items[i];
            if (!session.matchesInstance(instance_id, instance_name)) continue;
            if (session.phase == .preparing or session.phase == .running) return session.snapshot();
        }
        return .{ .phase = .idle, .failure = null, .exit_code = null, .version = null, .version_id = null, .debug = false, .attempt_id = 0 };
    }
    pub fn stop(self: *Controller) void {
        if (self.selectedSession()) |session| {
            if (session.job) |job| {
                if (job.future != null and !job.done.load(.acquire)) job.canceled.store(true, .release);
            }
        }
    }
    pub fn stopSession(self: *Controller, attempt_id: u64) void {
        for (self.sessions.items) |session| {
            if (session.attempt_id != attempt_id) continue;
            if (session.job) |job| {
                if (job.future != null and !job.done.load(.acquire)) job.canceled.store(true, .release);
            }
            return;
        }
    }
    pub fn stopAll(self: *Controller) void {
        for (self.sessions.items) |session| {
            if (session.job) |job| {
                if (job.future != null and !job.done.load(.acquire)) job.canceled.store(true, .release);
            }
        }
    }
    pub fn tick(self: *Controller) void {
        var any_finished = false;
        for (self.sessions.items) |session| {
            const job = session.job orelse continue;
            if (session.view_failure == null) {
                if (job.capture) |collector| collector.drain(&session.buffer) catch |err| {
                    session.view_failure = err;
                };
            }
            if (session.task) |task| {
                if (task.canceled() and job.future != null and !job.done.load(.acquire)) {
                    job.canceled.store(true, .release);
                }
            }
            if (job.future == null) continue;
            if (!job.done.load(.acquire)) {
                if (job.running.load(.acquire) and session.phase != .running) {
                    session.phase = .running;
                    if (session.task) |task| task.report(.playing, 0, null);
                }
                continue;
            }
            job.future.?.await(self.io);
            job.future = null;
            session.releaseGuard(self.launch_guard);
            if (session.view_failure == null) {
                if (job.capture) |collector| collector.drain(&session.buffer) catch |err| {
                    session.view_failure = err;
                };
                session.buffer.finish(.stdout) catch |err| {
                    session.view_failure = err;
                };
                if (session.view_failure == null) session.buffer.finish(.stderr) catch |err| {
                    session.view_failure = err;
                };
            }
            if (job.capture) |collector| session.capture_status = collector.status();
            const reason: EndReason = job.reason orelse .{ .failed = error.MissingTerminalReason };
            job.destroy();
            session.job = null;
            self.publishSession(session, reason);
            any_finished = true;
        }
        if (any_finished) self.pruneFinishedSessions(null, null);
    }
    fn publishSession(self: *Controller, session: *Session, reason: EndReason) void {
        session.failure = switch (reason) {
            .failed => |err| err,
            .terminated => error.GameProcessTerminated,
            .exited => |code| if (code == 0) null else error.GameProcessFailed,
            .stopped => null,
        };
        session.exit_code = switch (reason) {
            .exited => |code| code,
            else => null,
        };
        session.phase = if (session.failure != null) .failed else .exited;
        if (session.task) |task| {
            if (self.task_registry) |registry| {
                if (session.failure) |err| {
                    registry.finish(task, .{ .failed = err });
                } else {
                    registry.finish(task, .succeeded);
                }
            }
            session.task = null;
        }
        self.end_events.append(self.allocator, .{ .id = session.attempt_id, .attempt_id = session.attempt_id, .reason = reason }) catch {};
    }
    pub fn takeEndEvent(self: *Controller) ?EndEvent {
        if (self.end_events.items.len == 0) return null;
        return self.end_events.orderedRemove(0);
    }
    pub fn snapshot(self: *const Controller) Snapshot {
        if (self.selectedSession()) |session| return session.snapshot();
        return .{ .phase = .idle, .failure = null, .exit_code = null, .version = null, .version_id = null, .debug = false, .attempt_id = self.attempt_id };
    }
    /// Immutable main-thread view; invalidated by tick/start/clearLogs/deinit.
    pub fn logBuffer(self: *const Controller) *const logs.Buffer {
        if (self.selectedSession()) |session| return &session.buffer;
        return &self.empty_buffer;
    }
    pub fn clearLogs(self: *Controller) void {
        if (self.selectedSession()) |session| session.buffer.clear();
    }
    pub fn logStatus(self: *const Controller) LogStatus {
        const session = self.selectedSession() orelse return .{};
        const status = if (session.job) |job| if (job.capture) |collector| collector.status() else session.capture_status else session.capture_status;
        return .{ .dropped_packets = status.dropped_packets, .disk_failure = status.disk_failure, .capture_failure = status.capture_failure, .view_failure = session.view_failure };
    }
    pub fn start(self: *Controller, request: Request) !void {
        return self.startWithOptions(request, .{});
    }
    const max_finished_unselected_sessions = 1;

    fn pruneFinishedSessions(self: *Controller, new_instance_id: ?[]const u8, new_instance_name: ?[]const u8) void {
        if (new_instance_name) |name| {
            var idx: usize = 0;
            while (idx < self.sessions.items.len) {
                const session = self.sessions.items[idx];
                if (!session.isActive() and session.attempt_id != self.selected_attempt and session.matchesInstance(new_instance_id, name)) {
                    _ = self.sessions.orderedRemove(idx);
                    session.deinit(self.allocator, self.io, self.launch_guard, self.task_registry);
                    continue;
                }
                idx += 1;
            }
        }
        var finished_unselected: usize = 0;
        for (self.sessions.items) |session| {
            if (!session.isActive() and session.attempt_id != self.selected_attempt) finished_unselected += 1;
        }
        while (finished_unselected > max_finished_unselected_sessions) {
            var removed = false;
            for (self.sessions.items, 0..) |session, idx| {
                if (session.isActive() or session.attempt_id == self.selected_attempt) continue;
                _ = self.sessions.orderedRemove(idx);
                session.deinit(self.allocator, self.io, self.launch_guard, self.task_registry);
                finished_unselected -= 1;
                removed = true;
                break;
            }
            if (!removed) break;
        }
    }
    fn createSession(self: *Controller, next_attempt: u64, request: Request, options: LaunchOptions, guard_held: bool) !*Session {
        const session = try self.allocator.create(Session);
        errdefer self.allocator.destroy(session);
        const owned_name = try self.allocator.dupe(u8, request.version);
        errdefer self.allocator.free(owned_name);
        const owned_id = if (options.instance_id) |id| try self.allocator.dupe(u8, id) else null;
        errdefer if (owned_id) |id| self.allocator.free(id);
        const owned_guard_key = if (guard_held) try self.allocator.dupe(u8, request.version) else null;
        errdefer if (owned_guard_key) |k| self.allocator.free(k);
        var buf = try logs.Buffer.init(self.allocator, self.log_limits, &.{});
        errdefer buf.deinit();
        session.* = .{
            .attempt_id = next_attempt,
            .instance_id = owned_id,
            .instance_name = owned_name,
            .debug = options.debug,
            .phase = .preparing,
            .buffer = buf,
            .guard_held = guard_held,
            .guard_key = owned_guard_key,
        };
        return session;
    }
    pub fn startWithOptions(self: *Controller, request: Request, options: LaunchOptions) !void {
        if (!self.launch_allowed) return error.LaunchBlocked;
        for (self.sessions.items) |existing| {
            if (existing.isActive() and existing.matchesInstance(options.instance_id, request.version)) return error.Busy;
        }
        var guard_held = false;
        if (self.launch_guard) |guard| {
            try guard.acquire(guard.context, request.version);
            guard_held = true;
        }
        errdefer if (guard_held) {
            if (self.launch_guard) |guard| {
                if (guard.release_key) |rel| rel(guard.context, request.version) else guard.release(guard.context);
            }
        };
        const next_attempt = std.math.add(u64, self.attempt_id, 1) catch return error.AttemptIdExhausted;
        const session = try self.createSession(next_attempt, request, options, guard_held);
        guard_held = false;
        self.sessions.append(self.allocator, session) catch |err| {
            session.deinit(self.allocator, self.io, self.launch_guard, self.task_registry);
            return err;
        };
        self.attempt_id = next_attempt;
        self.selected_attempt = next_attempt;
        self.pruneFinishedSessions(options.instance_id, request.version);
        self.startInner(session, request, options) catch |err| {
            session.releaseGuard(self.launch_guard);
            self.publishSession(session, .{ .failed = err });
            return err;
        };
    }
    fn startInner(self: *Controller, session: *Session, request: Request, options: LaunchOptions) !void {
        try metadata.version.validateId(request.version);
        if (!(options.resolve_java_from_metadata and request.java_path.len == 0) and
            (!std.fs.path.isAbsolute(request.java_path) or std.mem.indexOfScalar(u8, request.java_path, 0) != null)) return error.AbsoluteJavaPathRequired;
        if (request.java_major == 0 and !options.resolve_java_from_metadata) return error.InvalidJavaVersion;
        if (request.max_memory_mb == 0) return error.InvalidMemory;
        if (request.min_memory_mb) |minimum| {
            if (minimum == 0 or minimum > request.max_memory_mb) return error.InvalidMemory;
        }
        if (request.username.len == 0 or request.username.len > 16) return error.InvalidUsername;
        for (request.username) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidUsername;
        if ((options.instance_id == null) != (options.launcher_root == null)) return error.IncompleteInstanceContext;
        if (options.instance_id) |id| {
            if (!config.validId(id)) return error.UnsafeInstanceId;
            const root = options.launcher_root.?;
            if (root.len > 4096) return error.UnsafeDataRoot;
            try absolutePath(root);
            if (self.launch_guard == null or !session.guard_held) return error.MissingLaunchGuard;
        }
        if (options.instance_directory) |path| try absolutePath(path);
        if (options.metadata_path) |path| try absolutePath(path);
        if ((options.resolution_width == null) != (options.resolution_height == null)) return error.IncompleteResolution;
        if (options.resolution_width) |width| if (width == 0 or options.resolution_height.? == 0) return error.InvalidResolution;
        if (options.server) |server| _ = try serverHost(server);
        const job = try worker_allocator.create(Job);
        job.* = .{ .io = self.io, .root = undefined, .log_directory = undefined, .request = request, .options = .{}, .attempt_id = session.attempt_id, .log_nonce = self.log_nonce };
        errdefer job.destroy();
        const a = job.arena.allocator();
        job.root = try a.dupe(u8, self.root);
        job.log_directory = try a.dupe(u8, self.log_directory);
        job.request.version = try a.dupe(u8, request.version);
        job.request.java_path = if (request.java_path.len == 0) "" else try std.fs.path.resolve(a, &.{request.java_path});
        job.request.username = try a.dupe(u8, request.username);
        job.options = try cloneOptions(a, options);
        var secrets: std.ArrayList([]const u8) = .empty;
        try secrets.appendSlice(a, job.options.secrets);
        if (job.options.identity) |identity| {
            if (identity.access_token.len > 0 and !std.mem.eql(u8, identity.access_token, "0")) try secrets.append(a, identity.access_token);
        }
        job.capture = try capture.Capture.init(worker_allocator, self.capture_limits, secrets.items);
        if (self.task_registry) |registry| {
            const title = std.fmt.allocPrint(a, "运行游戏 · {s}", .{request.version}) catch "运行游戏";
            if (registry.createPrimary(.game_launch, title)) |task| {
                registry.setMode(task.id, .background);
                registry.setCapabilities(task, .{ .pausable = false, .cancelable = true, .persistent = false, .indeterminate = true });
                const target = std.fmt.allocPrint(a, "{d}", .{session.attempt_id}) catch null;
                registry.setAction(task, .open_logs, target) catch {};
                registry.start(task) catch {};
                task.report(.launching, 0, null);
                session.task = task;
                session.task_id = task.id;
            } else |_| {}
        }
        errdefer if (session.task) |task| {
            if (self.task_registry) |registry| registry.finish(task, .{ .failed = error.LaunchFailed });
            session.task = null;
        };
        job.future = try std.Io.concurrent(self.io, work, .{job});
        session.job = job;
        session.phase = .preparing;
        session.failure = null;
        session.exit_code = null;
    }
};

fn validPath(path: []const u8) !void {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.UnsafePath;
}
fn absolutePath(path: []const u8) !void {
    try validPath(path);
    if (!std.fs.path.isAbsolute(path)) return error.AbsolutePathRequired;
}
fn cloneStrings(a: std.mem.Allocator, strings: []const []const u8) ![]const []const u8 {
    const result = try a.alloc([]const u8, strings.len);
    for (strings, result) |source, *dest| dest.* = try a.dupe(u8, source);
    return result;
}
fn cloneOptions(a: std.mem.Allocator, options: LaunchOptions) !LaunchOptions {
    var result = options;
    result.secrets = try cloneStrings(a, options.secrets);
    result.extra_jvm = try cloneStrings(a, options.extra_jvm);
    result.extra_game = try cloneStrings(a, options.extra_game);
    const candidates = try a.alloc(java.Runtime, options.java_candidates.len);
    for (options.java_candidates, candidates) |source, *dest| dest.* = .{
        .path = try a.dupe(u8, source.path),
        .major = source.major,
        .architecture = source.architecture,
        .vendor = try a.dupe(u8, source.vendor),
    };
    result.java_candidates = candidates;
    if (options.instance_id) |id| result.instance_id = try a.dupe(u8, id);
    if (options.launcher_root) |root| result.launcher_root = try a.dupe(u8, root);
    if (options.instance_directory) |path| result.instance_directory = try a.dupe(u8, path);
    if (options.metadata_path) |path| result.metadata_path = try a.dupe(u8, path);
    if (options.server) |server| result.server = .{ .address = try a.dupe(u8, server.address), .port = server.port, .name = if (server.name) |name| try a.dupe(u8, name) else null };
    if (options.world) |folder| result.world = try a.dupe(u8, folder);
    if (options.identity) |identity| result.identity = .{
        .name = try a.dupe(u8, identity.name),
        .uuid = try a.dupe(u8, identity.uuid),
        .access_token = try a.dupe(u8, identity.access_token),
        .user_type = try a.dupe(u8, identity.user_type),
        .client_id = try a.dupe(u8, identity.client_id),
        .xuid = try a.dupe(u8, identity.xuid),
        .user_properties = try a.dupe(u8, identity.user_properties),
    };
    return result;
}
fn work(job: *Job) void {
    job.reason = perform(job) catch |err| if (job.canceled.load(.acquire) or err == error.Canceled) .stopped else .{ .failed = err };
    job.done.store(true, .release);
}
fn serverHost(server: ServerEndpoint) ![]const u8 {
    if (std.mem.indexOfScalar(u8, server.address, ':') != null and !std.mem.startsWith(u8, server.address, "[")) {
        if (server.port == 0) return error.InvalidPort;
        _ = std.Io.net.IpAddress.parseIp6(server.address, server.port) catch return error.InvalidAddress;
        return server.address;
    }
    return (try servers.validateAddress(server.address, server.port)).host;
}
fn hasQuickPlay(version: metadata.version.Version) bool {
    return hasQuickPlayPlaceholder(version, "$" ++ "{quickPlayMultiplayer}");
}
fn hasQuickPlaySingleplayer(version: metadata.version.Version) bool {
    return hasQuickPlayPlaceholder(version, "$" ++ "{quickPlaySingleplayer}");
}
fn hasQuickPlayPlaceholder(version: metadata.version.Version, placeholder: []const u8) bool {
    const arguments = version.arguments orelse return false;
    for (arguments.game orelse return false) |argument| switch (argument) {
        .literal => |text| if (std.mem.indexOf(u8, text, placeholder) != null) return true,
        .conditional => |conditional| for (conditional.values) |text| {
            if (std.mem.indexOf(u8, text, placeholder) != null) return true;
        },
    };
    return false;
}
fn probeRuntime(job: *Job, a: std.mem.Allocator, path: []const u8, required: u32) !java.Runtime {
    try job.checkCancel();
    if (!std.fs.path.isAbsolute(path)) return error.AbsoluteJavaPathRequired;
    const runtime = try java.probe(a, job.io, path, &job.canceled);
    errdefer java.freeRuntime(a, runtime);
    if (runtime.major != required) return error.JavaMajorMismatch;
    try runtime.architecture.requireHost();
    return runtime;
}

fn selectRuntime(job: *Job, a: std.mem.Allocator, required: u32) !java.Runtime {
    if (job.options.resolve_java_from_metadata) job.request.java_major = required;
    if (job.request.java_major != required) return error.JavaMajorMismatch;
    if (job.request.java_path.len != 0) return probeRuntime(job, a, job.request.java_path, required);
    var first_rejection: ?anyerror = null;
    for (job.options.java_candidates) |candidate| {
        if (!java.compatible(candidate.major, required) or candidate.architecture != @import("../core/java_runtime.zig").host()) continue;
        const runtime = probeRuntime(job, a, candidate.path, required) catch |err| switch (err) {
            error.FileNotFound,
            error.NotDir,
            error.AccessDenied,
            error.PermissionDenied,
            error.SymLinkLoop,
            error.InvalidExe,
            error.InvalidJavaExecutable,
            error.InvalidJavaVersion,
            error.InvalidJavaPath,
            error.JavaMajorMismatch,
            error.JavaArchitectureMismatch,
            error.UnsupportedJavaArchitecture,
            error.ConflictingJavaArchitecture,
            error.InvalidJavaDataModel,
            error.ConflictingJavaDataModel,
            error.MissingJavaArchitecture,
            error.JavaArchitectureDataModelMismatch,
            error.StreamTooLong,
            error.JavaProbeTimedOut,
            => {
                if (first_rejection == null) first_rejection = err;
                continue;
            },
            else => return err,
        };
        job.request.java_path = candidate.path;
        return runtime;
    }
    return first_rejection orelse error.NoCompatibleJava;
}

fn perform(job: *Job) !EndReason {
    var disk: [2]?std.Io.File = .{ null, null };
    defer for (disk) |file| if (file) |value| value.close(job.io);
    var group = try GameGroup.init();
    defer group.deinit();
    var child = blk: {
        // Release launch-preparation memory (version/asset JSON, plan, argv)
        // immediately after spawning the game instead of holding it for the session.
        var prep_arena = std.heap.ArenaAllocator.init(worker_allocator);
        defer prep_arena.deinit();
        const a = prep_arena.allocator();
        try job.checkCancel();
        // The caller already holds the instance reservation; this gate is read-only.
        var loaded = try loader.loadInstalled(a, job.io, .{ .root = job.root, .version_id = job.request.version, .metadata_path = job.options.metadata_path, .cancel = &job.canceled });
        defer loaded.deinit();
        const version = loaded.version.value;
        const required = std.math.cast(u32, metadata.version.requiredJavaMajor(version)) orelse return error.InvalidJavaVersion;
        const runtime = try selectRuntime(job, a, required);
        defer java.freeRuntime(a, runtime);
        var assets = try library.loadAssets(a, job.io, job.root, (version.asset_index orelse return error.MissingAssetIndex).id);
        defer assets.deinit();
        var env = try library.hostEnvironment();
        env.arch = runtime.architecture.cpuName();
        const cpu_arch = env.arch;
        const client_relative_path = try @import("../core/minecraft/layout.zig").installedClient(a, version);
        defer a.free(client_relative_path);
        var plan = try planner.buildInstalled(a, version, assets.value, env, .{ .root = job.root, .client_relative_path = client_relative_path, .instance_name = job.request.version, .game_directory = job.options.instance_directory });
        defer plan.deinit();
        try validateLocalPlan(job, a, plan.value);
        try prepareNatives(job, a, plan.value, cpu_arch);
        const uuid = offlineUuid(job.request.username);
        var game_args: std.ArrayList([]const u8) = .empty;
        try game_args.appendSlice(a, job.options.extra_game);
        var quick_play: ?[]const u8 = null;
        var quick_play_singleplayer: ?[]const u8 = null;
        var quick_path: ?[]const u8 = null;
        if (job.options.server) |server| {
            const host = try serverHost(server);
            const port = try std.fmt.allocPrint(a, "{d}", .{server.port});
            if (hasQuickPlay(version)) {
                quick_play = if (std.mem.indexOfScalar(u8, host, ':') != null) try std.fmt.allocPrint(a, "[{s}]:{s}", .{ host, port }) else try std.fmt.allocPrint(a, "{s}:{s}", .{ host, port });
                quick_path = try std.fs.path.join(a, &.{ job.options.instance_directory orelse job.root, "quick-play.json" });
                env.features = &.{ .{ .name = "is_quick_play_multiplayer", .enabled = true }, .{ .name = "has_quick_plays_support", .enabled = true } };
            } else try game_args.appendSlice(a, &.{ "--server", host, "--port", port });
        } else if (job.options.world) |world_folder| {
            if (world_folder.len != 0 and hasQuickPlaySingleplayer(version)) {
                quick_play_singleplayer = world_folder;
                quick_path = try std.fs.path.join(a, &.{ job.options.instance_directory orelse job.root, "quick-play.json" });
                env.features = &.{ .{ .name = "is_quick_play_singleplayer", .enabled = true }, .{ .name = "has_quick_plays_support", .enabled = true } };
            }
        }
        if (job.options.resolution_width != null) {
            const features = try a.alloc(metadata.rules.Feature, env.features.len + 1);
            @memcpy(features[0..env.features.len], env.features);
            features[env.features.len] = .{ .name = "has_custom_resolution", .enabled = true };
            env.features = features;
        }
        var command = try launch.build(a, version, plan.value, env, .{ .root = job.root, .java_executable = job.request.java_path, .identity = job.options.identity orelse .{ .name = job.request.username, .uuid = &uuid }, .game_directory = job.options.instance_directory, .min_memory_mb = job.request.min_memory_mb, .max_memory_mb = job.request.max_memory_mb, .extra_jvm = job.options.extra_jvm, .extra_game = game_args.items, .resolution_width = job.options.resolution_width, .resolution_height = job.options.resolution_height, .quick_play_path = quick_path, .quick_play_singleplayer = quick_play_singleplayer, .quick_play_multiplayer = quick_play });
        defer command.deinit();
        // Command arguments contain credentials; never send argv to diagnostics.
        defer for (command.value.argv) |arg| std.crypto.secureZero(u8, @constCast(arg));
        try job.checkCancel();
        if (job.options.server) |server| {
            @import("../core/server_list.zig").ensure(a, job.io, command.value.cwd, .{
                .name = server.name orelse server.address,
                .host = try serverHost(server),
                .port = server.port,
            }, &job.canceled) catch |err| {
                if (err == error.Canceled) return err;
                @import("../core/diagnostic_log.zig").write(.warn, .launch, "server_list_update_failed error={s} directory={s}", .{ @errorName(err), command.value.cwd });
            };
        }
        try job.checkCancel();
        openLogFiles(job, a, &disk) catch |err| job.capture.?.noteDiskFailure(err);
        const old_protection = job.io.swapCancelProtection(.blocked);
        const spawned = group.spawn(job.io, .{ .argv = command.value.argv, .cwd = .{ .path = command.value.cwd }, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe }) catch |err| {
            _ = job.io.swapCancelProtection(old_protection);
            return err;
        };
        _ = job.io.swapCancelProtection(old_protection);
        break :blk spawned;
    };
    defer job.capture.?.drainAndJoin(job.io);
    const term = supervise(job, group, &child, disk) catch |err| {
        try terminateGame(job.io, group, &child);
        return err;
    };
    return switch (term) {
        .exited => |code| .{ .exited = code },
        else => .terminated,
    };
}
fn openLogFiles(job: *Job, a: std.mem.Allocator, disk: *[2]?std.Io.File) !void {
    try std.Io.Dir.cwd().createDirPath(job.io, job.log_directory);
    const directory = try std.Io.Dir.cwd().openDir(job.io, job.log_directory, .{ .follow_symlinks = false });
    defer directory.close(job.io);
    for (disk, [_][]const u8{ "stdout", "stderr" }) |*file, source| {
        const name = try std.fmt.allocPrint(a, "{s}-{s}-{d}.{s}.log", .{ job.request.version, std.fmt.bytesToHex(&job.log_nonce, .lower), job.attempt_id, source });
        file.* = try directory.createFile(job.io, name, .{ .exclusive = true, .permissions = content_fs.privatePermissions(false) });
    }
}
fn openLocalFile(job: *Job, a: std.mem.Allocator, root: std.Io.Dir, path: []const u8) !std.Io.File {
    const prefix = std.mem.trimEnd(u8, job.root, "/\\");
    if (!std.fs.path.isAbsolute(path) or path.len <= prefix.len or
        !std.mem.startsWith(u8, path, prefix) or path[prefix.len] != std.fs.path.sep)
        return error.UnsafePath;
    const relative = path[prefix.len + 1 ..];
    const portable = if (@import("builtin").os.tag == .windows) blk: {
        const copy = try a.dupe(u8, relative);
        std.mem.replaceScalar(u8, copy, '\\', '/');
        break :blk copy;
    } else relative;
    const parent = try content_fs.parent(root, job.io, portable, false);
    defer parent.deinit(job.io);
    return content_fs.openRegular(parent.dir, job.io, parent.name);
}
fn validateOpenFile(job: *Job, file: std.Io.File, expected: planner.File) ![20]u8 {
    const stat = try file.stat(job.io);
    if (stat.kind != .file or stat.nlink != 1) return error.IncompleteInstall;
    if (expected.kind == .native and stat.size > (native_extract.Limits{}).max_archive_bytes)
        return error.NativeArchiveTooLarge;
    if (expected.size) |size| if (size != stat.size) return error.IncompleteInstall;
    var hash = std.crypto.hash.Sha1.init(.{});
    var bytes: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (offset < stat.size) {
        try job.checkCancel();
        const want: usize = @intCast(@min(bytes.len, stat.size - offset));
        const n = try file.readPositionalAll(job.io, bytes[0..want], offset);
        if (n != want) return error.IncompleteInstall;
        hash.update(bytes[0..n]);
        offset += n;
    }
    const after = try file.stat(job.io);
    if (!sameLocalFile(stat, after)) return error.IncompleteInstall;
    var actual: [20]u8 = undefined;
    hash.final(&actual);
    if (expected.sha1) |wanted| if (!std.mem.eql(u8, &actual, &wanted)) return error.IncompleteInstall;
    return actual;
}
fn sameLocalFile(before: std.Io.File.Stat, after: std.Io.File.Stat) bool {
    return after.kind == before.kind and after.inode == before.inode and
        after.size == before.size and after.nlink == before.nlink and
        after.mtime.nanoseconds == before.mtime.nanoseconds and
        after.ctime.nanoseconds == before.ctime.nanoseconds;
}
fn prepareNatives(job: *Job, a: std.mem.Allocator, plan: planner.Plan, cpu_arch: []const u8) !void {
    if (plan.native_checks.len == 0 and plan.native_extractions.len == 0) return;
    const root = try content_fs.openAbsolute(job.io, job.root);
    defer root.close(job.io);
    const files = try a.alloc(std.Io.File, plan.native_checks.len);
    const hashes = try a.alloc([20]u8, plan.native_checks.len);
    const stats = try a.alloc(std.Io.File.Stat, plan.native_checks.len);
    var opened: usize = 0;
    defer for (files[0..opened]) |file| file.close(job.io);
    for (plan.native_checks, 0..) |check, i| {
        try job.checkCancel();
        const expected = try nativePlanFile(plan, check.archive_path);
        files[i] = try openLocalFile(job, a, root, expected.path);
        opened += 1;
        stats[i] = try files[i].stat(job.io);
        if (stats[i].size > (native_extract.Limits{}).max_archive_bytes)
            return error.NativeArchiveTooLarge;
        hashes[i] = try validateOpenFile(job, files[i], expected);
        if (!sameLocalFile(stats[i], try files[i].stat(job.io))) return error.IncompleteInstall;
        try native_extract.inspectFileWithFamily(a, job.io, files[i], cpu_arch, &job.canceled, check.classic_family);
        const after = try validateOpenFile(job, files[i], expected);
        if (!std.mem.eql(u8, &hashes[i], &after) or
            !sameLocalFile(stats[i], try files[i].stat(job.io))) return error.IncompleteInstall;
    }
    if (plan.native_extractions.len != 0) {
        for (files, stats) |file, stat| {
            if (!sameLocalFile(stat, try file.stat(job.io))) return error.IncompleteInstall;
        }
        const sources = try a.alloc(std.Io.File, plan.native_extractions.len);
        const original_stats = try a.alloc(std.Io.File.Stat, plan.native_extractions.len);
        for (plan.native_extractions, 0..) |task, i| {
            sources[i] = blk: {
                for (plan.native_checks, 0..) |check, j| {
                    if (std.mem.eql(u8, task.archive_path, check.archive_path)) {
                        original_stats[i] = stats[j];
                        break :blk files[j];
                    }
                }
                return error.InvalidNativeSources;
            };
        }
        // Legacy outputs are always rebuilt together; modern classpath natives stay untouched.
        try native_extract.extractCheckedFilesWithStats(a, job.io, plan.native_extractions, sources, original_stats, cpu_arch, &job.canceled);
    }
    for (plan.native_checks, 0..) |check, i| {
        const expected = try nativePlanFile(plan, check.archive_path);
        const after = try validateOpenFile(job, files[i], expected);
        if (!std.mem.eql(u8, &hashes[i], &after) or
            !sameLocalFile(stats[i], try files[i].stat(job.io))) return error.IncompleteInstall;
    }
    try job.checkCancel();
}
test "launch file stability includes native phase timestamps" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "native-source", .{});
    defer file.close(io);
    const before = try file.stat(io);
    try std.testing.expect(sameLocalFile(before, before));
    var after = before;
    after.mtime.nanoseconds += 1;
    try std.testing.expect(!sameLocalFile(before, after));
    after = before;
    after.ctime.nanoseconds += 1;
    try std.testing.expect(!sameLocalFile(before, after));
}
fn nativePlanFile(plan: planner.Plan, path: []const u8) !planner.File {
    for (plan.files) |expected| if (std.mem.eql(u8, expected.path, path)) return expected;
    return error.InvalidNativeSources;
}
fn validateLocalPlan(job: *Job, a: std.mem.Allocator, plan: planner.Plan) !void {
    const root = try content_fs.openAbsolute(job.io, job.root);
    defer root.close(job.io);
    for (plan.files) |expected| {
        try job.checkCancel();
        const file = openLocalFile(job, a, root, expected.path) catch return error.IncompleteInstall;
        defer file.close(job.io);
        _ = try validateOpenFile(job, file, expected);
    }
}
fn supervise(job: *Job, group: GameGroup, child: *std.process.Child, disk: [2]?std.Io.File) !std.process.Child.Term {
    try job.capture.?.start(job.io, child, disk);
    job.running.store(true, .release);
    var root_term: ?std.process.Child.Term = null;
    while (true) {
        try job.checkCancel();
        if (root_term == null) root_term = try GameGroup.pollRoot(child, job.io);
        if (root_term) |term| if (!try group.active()) return term;
        try std.Io.sleep(job.io, .fromMilliseconds(100), .awake);
    }
}

fn terminateGame(io: std.Io, group: GameGroup, child: *std.process.Child) !void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    try group.terminate();
    if (child.id != null) _ = try child.wait(io);
    while (try group.active()) {
        try std.Io.sleep(io, .fromMilliseconds(20), .awake);
    }
}

fn offlineUuid(name: []const u8) [32]u8 {
    var hash = std.crypto.hash.Md5.init(.{});
    hash.update("OfflinePlayer:");
    hash.update(name);
    var bytes: [16]u8 = undefined;
    hash.final(&bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x30;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    return std.fmt.bytesToHex(bytes, .lower);
}

test "controller rejects unsafe launch input and joins missing installation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path);
    var controller = try Controller.init(std.testing.allocator, std.testing.io, path[0..len]);
    defer controller.deinit();
    const request: Request = .{ .version = "fixture", .java_path = "/not/a/real/java", .java_major = 8, .username = "Player" };
    var unsafe = request;
    unsafe.version = "../fixture";
    try std.testing.expectError(error.UnsafeVersionId, controller.start(unsafe));
    unsafe = request;
    unsafe.java_path = "java";
    try std.testing.expectError(error.AbsoluteJavaPathRequired, controller.start(unsafe));
    unsafe = request;
    unsafe.java_path = "";
    try std.testing.expectError(error.AbsoluteJavaPathRequired, controller.start(unsafe));
    unsafe = request;
    unsafe.java_major = 0;
    try std.testing.expectError(error.InvalidJavaVersion, controller.start(unsafe));
    unsafe.java_path = "java";
    try std.testing.expectError(error.AbsoluteJavaPathRequired, controller.startWithOptions(unsafe, .{ .resolve_java_from_metadata = true }));
    unsafe.java_path = "/java\x00hidden";
    try std.testing.expectError(error.AbsoluteJavaPathRequired, controller.startWithOptions(unsafe, .{ .resolve_java_from_metadata = true }));
    unsafe = request;
    unsafe.min_memory_mb = 0;
    try std.testing.expectError(error.InvalidMemory, controller.start(unsafe));
    unsafe.min_memory_mb = request.max_memory_mb + 1;
    try std.testing.expectError(error.InvalidMemory, controller.start(unsafe));
    try controller.start(request);
    try std.testing.expectError(error.Busy, controller.start(request));
    try waitForTest(&controller);
    try std.testing.expectEqual(Phase.failed, controller.snapshot().phase);
    try std.testing.expectEqual(error.MissingVersionMetadata, controller.snapshot().failure.?);
    try controller.start(request);
}

fn waitForTest(controller: *Controller) !void {
    for (0..1000) |_| {
        controller.tick();
        const p = controller.snapshot().phase;
        if (p == .exited or p == .failed) return;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
    }
    return error.TestTimeout;
}

test "fresh native preparation repairs missing and damaged legacy outputs before Java" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ true, false }) |missing| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeFixture(tmp.dir, 21);
        if (missing) try tmp.dir.deleteTree(io, "versions/fixture/natives") else try tmp.dir.writeFile(io, .{ .sub_path = "versions/fixture/natives/stale", .data = "stale" });
        try writeFakeJavaImpl(tmp.dir, 21, "test -f versions/fixture/natives/libfixture.so && test ! -e versions/fixture/natives/stale && test ! -e versions/fixture/natives/META-INF/fixture.txt || exit 89", true, @import("../core/java_runtime.zig").host());
        var path: [4096]u8 = undefined;
        const len = try tmp.dir.realPath(io, &path);
        const java_path = try std.fs.path.join(a, &.{ path[0..len], "fake-java" });
        defer a.free(java_path);
        var guard: TestGuard = .{};
        var controller = try Controller.initWithOptions(a, io, path[0..len], .{ .launch_guard = guard.callbacks() });
        defer controller.deinit();
        try controller.start(.{ .version = "fixture", .java_path = java_path, .java_major = 21, .username = "Player" });
        try waitForTest(&controller);
        try std.testing.expectEqual(Phase.exited, controller.snapshot().phase);
        try std.testing.expectEqual(@as(?u8, 0), controller.snapshot().exit_code);
        const output = try tmp.dir.readFileAlloc(io, "versions/fixture/natives/libfixture.so", a, .limited(128));
        defer a.free(output);
        const payload = nativePayload(try hostNativeMachine());
        try std.testing.expectEqualSlices(u8, &payload, output);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "versions/fixture/natives/META-INF/fixture.txt", .{}));
        try std.testing.expect(!guard.held and guard.released == 1);
        try expectNoNativeStages(tmp.dir);
    }
}
test "transient native archive mutation preserves old output and prevents game execution" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Hook = struct {
        var source: std.Io.File = undefined;
        var original: std.Io.File.Stat = undefined;
        var before: []const u8 = undefined;
        var replacement: []const u8 = undefined;
        var guard: *TestGuard = undefined;
        var mutations: usize = 0;
        var held_during_mutation: bool = false;
        var delegate: @TypeOf(io.vtable.dirRenamePreserve) = undefined;

        fn rename(userdata: ?*anyopaque, old_dir: std.Io.Dir, old_name: []const u8, new_dir: std.Io.Dir, new_name: []const u8) std.Io.Dir.RenamePreserveError!void {
            try delegate(userdata, old_dir, old_name, new_dir, new_name);
            if (mutations == 0 and std.mem.eql(u8, new_name, "old")) {
                // Restore approved bytes and mtime after backup; original ctime must still reject publication.
                tryChange() catch return error.Unexpected;
            }
        }
        fn tryChange() !void {
            try source.writePositionalAll(io, replacement, 0);
            try source.writePositionalAll(io, before, 0);
            try source.setTimestamps(io, .{ .modify_timestamp = .{ .new = original.mtime } });
            held_during_mutation = guard.held and guard.released == 0;
            mutations += 1;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFixture(tmp.dir, 21);
    try writeFakeJavaImpl(tmp.dir, 21, "exit 0", true, @import("../core/java_runtime.zig").host());
    const before = try tmp.dir.readFileAlloc(io, "libraries/fixture/native.jar", a, .limited(1024));
    defer a.free(before);
    const replacement = try nativeFixtureZip(a, .{ .payload_tag = 1 });
    defer a.free(replacement);
    try std.testing.expectEqual(before.len, replacement.len);
    try std.testing.expect(!std.mem.eql(u8, before, replacement));
    try tmp.dir.writeFile(io, .{ .sub_path = "replacement-native.jar", .data = replacement });
    const replacement_file = try tmp.dir.openFile(io, "replacement-native.jar", .{ .follow_symlinks = false });
    defer replacement_file.close(io);
    try native_extract.inspectFile(a, io, replacement_file, @tagName(@import("builtin").cpu.arch), null);
    const source = try tmp.dir.openFile(io, "libraries/fixture/native.jar", .{ .mode = .read_write, .follow_symlinks = false });
    defer source.close(io);
    var path: [4096]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path);
    const java_path = try std.fs.path.join(a, &.{ path[0..len], "fake-java" });
    defer a.free(java_path);
    var guard: TestGuard = .{};
    Hook.source = source;
    Hook.original = try source.stat(io);
    Hook.before = before;
    Hook.replacement = replacement;
    Hook.guard = &guard;
    Hook.mutations = 0;
    Hook.held_during_mutation = false;
    Hook.delegate = io.vtable.dirRenamePreserve;
    var vtable = io.vtable.*;
    vtable.dirRenamePreserve = Hook.rename;
    const hooked_io: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    var controller = try Controller.initWithOptions(a, hooked_io, path[0..len], .{ .launch_guard = guard.callbacks() });
    defer controller.deinit();
    try controller.start(.{ .version = "fixture", .java_path = java_path, .java_major = 21, .username = "Player" });
    try waitForTest(&controller);
    try std.testing.expectEqual(@as(usize, 1), Hook.mutations);
    try std.testing.expect(Hook.held_during_mutation);
    try std.testing.expectEqual(Phase.failed, controller.snapshot().phase);
    try std.testing.expectEqual(@as(anyerror, error.NativeSourceChanged), controller.snapshot().failure.?);
    try expectJavaProbeOnly(tmp.dir);
    const prior = try tmp.dir.readFileAlloc(io, "versions/fixture/natives/libfixture.so", a, .limited(128));
    defer a.free(prior);
    try std.testing.expectEqualStrings("damaged prior output", prior);
    const restored = try tmp.dir.readFileAlloc(io, "libraries/fixture/native.jar", a, .limited(1024));
    defer a.free(restored);
    try std.testing.expectEqualSlices(u8, before, restored);
    const after = try source.stat(io);
    try std.testing.expectEqual(Hook.original.mtime.nanoseconds, after.mtime.nanoseconds);
    try std.testing.expect(Hook.original.ctime.nanoseconds != after.ctime.nanoseconds);
    try std.testing.expect(!guard.held and guard.released == 1);
    try expectNoNativeStages(tmp.dir);
}
test "matching archive hashes do not authorize corrupt CRC or wrong CPU before game execution" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const wrong: u16 = if (try hostNativeMachine() == 62) 183 else 62;
    for ([_]NativeFixture{ .{ .bad_crc = true }, .{ .machine = wrong } }) |options| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeNativeFixture(tmp.dir, 21, options);
        try writeFakeJavaImpl(tmp.dir, 21, "exit 0", true, @import("../core/java_runtime.zig").host());
        var path: [4096]u8 = undefined;
        const len = try tmp.dir.realPath(io, &path);
        const java_path = try std.fs.path.join(a, &.{ path[0..len], "fake-java" });
        defer a.free(java_path);
        var guard: TestGuard = .{};
        var controller = try Controller.initWithOptions(a, io, path[0..len], .{ .launch_guard = guard.callbacks() });
        defer controller.deinit();
        try controller.start(.{ .version = "fixture", .java_path = java_path, .java_major = 21, .username = "Player" });
        try waitForTest(&controller);
        try std.testing.expectEqual(Phase.failed, controller.snapshot().phase);
        try std.testing.expect(controller.snapshot().failure != null);
        try expectJavaProbeOnly(tmp.dir);
        const prior = try tmp.dir.readFileAlloc(io, "versions/fixture/natives/libfixture.so", a, .limited(128));
        defer a.free(prior);
        try std.testing.expectEqualStrings("damaged prior output", prior);
        try std.testing.expect(!guard.held and guard.released == 1);
        try expectNoNativeStages(tmp.dir);
    }
}
test "native archive symlink ancestors fail closed before game execution" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFixture(tmp.dir, 21);
    try tmp.dir.rename("libraries/fixture", tmp.dir, "outside-library", io);
    try tmp.dir.symLink(io, "../outside-library", "libraries/fixture", .{ .is_directory = true });
    try writeFakeJavaImpl(tmp.dir, 21, "exit 0", true, @import("../core/java_runtime.zig").host());
    var path: [4096]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path);
    const java_path = try std.fs.path.join(a, &.{ path[0..len], "fake-java" });
    defer a.free(java_path);
    var guard: TestGuard = .{};
    var controller = try Controller.initWithOptions(a, io, path[0..len], .{ .launch_guard = guard.callbacks() });
    defer controller.deinit();
    try controller.start(.{ .version = "fixture", .java_path = java_path, .java_major = 21, .username = "Player" });
    try waitForTest(&controller);
    try std.testing.expectEqual(Phase.failed, controller.snapshot().phase);
    try expectJavaProbeOnly(tmp.dir);
    try std.testing.expect(!guard.held and guard.released == 1);
    try expectNoNativeStages(tmp.dir);
}
test "modern classpath native archives are inspected but never legacy extracted" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeNativeFixture(tmp.dir, 21, .{ .modern = true });
    try tmp.dir.deleteTree(io, "versions/fixture/natives");
    try writeFakeJavaImpl(tmp.dir, 21, "exit 0", true, @import("../core/java_runtime.zig").host());
    var path: [4096]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path);
    const java_path = try std.fs.path.join(a, &.{ path[0..len], "fake-java" });
    defer a.free(java_path);
    var guard: TestGuard = .{};
    var controller = try Controller.initWithOptions(a, io, path[0..len], .{ .launch_guard = guard.callbacks() });
    defer controller.deinit();
    try controller.start(.{ .version = "fixture", .java_path = java_path, .java_major = 21, .username = "Player" });
    try waitForTest(&controller);
    try std.testing.expectEqual(Phase.exited, controller.snapshot().phase);
    try std.testing.expectEqual(@as(?u8, 0), controller.snapshot().exit_code);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "versions/fixture/natives", .{}));
    try std.testing.expect(!guard.held and guard.released == 1);
    try expectNoNativeStages(tmp.dir);
}
test "canceled native preparation runs no Java and keeps reservation until worker join" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFixture(tmp.dir, 21);
    try writeFakeJavaImpl(tmp.dir, 21, "exit 0", true, @import("../core/java_runtime.zig").host());
    var path: [4096]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path);
    const java_path = try std.fs.path.join(a, &.{ path[0..len], "fake-java" });
    defer a.free(java_path);
    var gate: NativeWorkerGate = .{};
    native_worker_gate = &gate;
    defer native_worker_gate = null;
    var vtable = io.vtable.*;
    vtable.concurrent = NativeWorkerGate.concurrent;
    const controlled_io: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    var guard: TestGuard = .{};
    var controller = try Controller.initWithOptions(a, controlled_io, path[0..len], .{ .launch_guard = guard.callbacks() });
    defer controller.deinit();
    defer gate.release();
    try controller.start(.{ .version = "fixture", .java_path = java_path, .java_major = 21, .username = "Player" });
    gate.waitEntered();
    controller.stop();
    try std.testing.expect(guard.held and guard.released == 0);
    try std.testing.expect(!controller.selectedSession().?.job.?.done.load(.acquire));
    gate.release();
    try waitForTest(&controller);
    try std.testing.expect(controller.takeEndEvent().?.reason == .stopped);
    try std.testing.expect(!guard.held and guard.released == 1);
    try std.testing.expect(controller.selectedSession().?.job == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "java-invocations", .{}));
    try expectNoNativeStages(tmp.dir);
}
threadlocal var native_worker_gate: ?*NativeWorkerGate = null;
const NativeWorkerGate = struct {
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    entered: bool = false,
    released: bool = false,
    const Context = struct {
        gate: *NativeWorkerGate,
        start: *const fn (*const anyopaque, *anyopaque) void,
        original: [128]u8 align(64),
    };
    fn concurrent(userdata: ?*anyopaque, result_len: usize, result_alignment: std.mem.Alignment, context: []const u8, context_alignment: std.mem.Alignment, start: *const fn (*const anyopaque, *anyopaque) void) std.Io.ConcurrentError!*std.Io.AnyFuture {
        const io = std.testing.io;
        const gate = native_worker_gate orelse return io.vtable.concurrent(userdata, result_len, result_alignment, context, context_alignment, start);
        if (context.len > 128 or context_alignment.toByteUnits() > 64) return error.ConcurrencyUnavailable;
        var wrapped: Context = .{ .gate = gate, .start = start, .original = undefined };
        @memcpy(wrapped.original[0..context.len], context);
        return io.vtable.concurrent(userdata, result_len, result_alignment, std.mem.asBytes(&wrapped), .of(Context), run);
    }
    fn run(raw: *const anyopaque, result: *anyopaque) void {
        const context: *const Context = @ptrCast(@alignCast(raw));
        const self = context.gate;
        self.mutex.lockUncancelable(std.testing.io);
        self.entered = true;
        self.condition.broadcast(std.testing.io);
        while (!self.released) self.condition.waitUncancelable(std.testing.io, &self.mutex);
        self.mutex.unlock(std.testing.io);
        context.start(@ptrCast(&context.original), result);
    }
    fn waitEntered(self: *NativeWorkerGate) void {
        self.mutex.lockUncancelable(std.testing.io);
        defer self.mutex.unlock(std.testing.io);
        while (!self.entered) self.condition.waitUncancelable(std.testing.io, &self.mutex);
    }
    fn release(self: *NativeWorkerGate) void {
        self.mutex.lockUncancelable(std.testing.io);
        defer self.mutex.unlock(std.testing.io);
        self.released = true;
        self.condition.broadcast(std.testing.io);
    }
};
fn expectNoNativeStages(root: std.Io.Dir) !void {
    const dir = try root.openDir(std.testing.io, "versions/fixture", .{ .iterate = true });
    defer dir.close(std.testing.io);
    var iterator = dir.iterate();
    while (try iterator.next(std.testing.io)) |entry|
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, ".native-stage-"));
}
const NativeFixture = struct { machine: ?u16 = null, bad_crc: bool = false, modern: bool = false, payload_tag: u8 = 0 };
fn hostNativeMachine() !u16 {
    return switch (@import("builtin").cpu.arch) {
        .x86_64 => 62,
        .x86 => 3,
        .aarch64 => 183,
        .arm, .thumb => 40,
        else => error.SkipZigTest,
    };
}
fn nativePayload(machine: u16) [64]u8 {
    var bytes: [64]u8 = @splat(0);
    @memcpy(bytes[0..4], "\x7fELF");
    const wide = machine == 62 or machine == 183;
    bytes[4] = if (wide) 2 else 1;
    bytes[5] = 1;
    bytes[6] = 1;
    std.mem.writeInt(u16, bytes[16..18], 3, .little);
    std.mem.writeInt(u16, bytes[18..20], machine, .little);
    std.mem.writeInt(u32, bytes[20..24], 1, .little);
    std.mem.writeInt(u16, bytes[if (wide) 52 else 40..][0..2], if (wide) 64 else 52, .little);
    return bytes;
}
fn nativeFixtureZip(a: std.mem.Allocator, options: NativeFixture) ![]u8 {
    var data = nativePayload(options.machine orelse try hostNativeMachine());
    data[63] = options.payload_tag;
    const entries = [_]struct { name: []const u8, bytes: []const u8 }{
        .{ .name = "libfixture.so", .bytes = &data },
        .{ .name = "META-INF/fixture.txt", .bytes = "excluded" },
    };
    var storage: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&storage);
    var offsets: [entries.len]u32 = undefined;
    for (entries, 0..) |entry, i| {
        offsets[i] = @intCast(writer.end);
        var header = std.mem.zeroes(std.zip.LocalFileHeader);
        header.signature = std.zip.local_file_header_sig;
        header.version_needed_to_extract = 20;
        header.compression_method = .store;
        header.crc32 = std.hash.Crc32.hash(entry.bytes) ^ @as(u32, if (options.bad_crc and i == 0) 1 else 0);
        header.compressed_size = @intCast(entry.bytes.len);
        header.uncompressed_size = @intCast(entry.bytes.len);
        header.filename_len = @intCast(entry.name.len);
        try writer.writeStruct(header, .little);
        try writer.writeAll(entry.name);
        try writer.writeAll(entry.bytes);
    }
    const central_start = writer.end;
    for (entries, 0..) |entry, i| {
        var header = std.mem.zeroes(std.zip.CentralDirectoryFileHeader);
        header.signature = std.zip.central_file_header_sig;
        header.version_made_by = 0x0314;
        header.version_needed_to_extract = 20;
        header.compression_method = .store;
        header.crc32 = std.hash.Crc32.hash(entry.bytes) ^ @as(u32, if (options.bad_crc and i == 0) 1 else 0);
        header.compressed_size = @intCast(entry.bytes.len);
        header.uncompressed_size = @intCast(entry.bytes.len);
        header.filename_len = @intCast(entry.name.len);
        header.local_file_header_offset = offsets[i];
        try writer.writeStruct(header, .little);
        try writer.writeAll(entry.name);
    }
    var end = std.mem.zeroes(std.zip.EndRecord);
    end.signature = std.zip.end_record_sig;
    end.record_count_disk = entries.len;
    end.record_count_total = entries.len;
    end.central_directory_offset = @intCast(central_start);
    end.central_directory_size = @intCast(writer.end - central_start);
    try writer.writeStruct(end, .little);
    return a.dupe(u8, writer.buffered());
}
fn writeFixture(root: std.Io.Dir, major: ?u32) !void {
    return writeNativeFixture(root, major, .{});
}
fn writeNativeFixture(root: std.Io.Dir, major: ?u32, options: NativeFixture) !void {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const jar = "PK\x03\x04fixture";
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(jar, &digest, .{});
    const sha1 = std.fmt.bytesToHex(digest, .lower);
    const native_zip = try nativeFixtureZip(a, options);
    defer a.free(native_zip);
    std.crypto.hash.Sha1.hash(native_zip, &digest, .{});
    const native_sha1 = std.fmt.bytesToHex(digest, .lower);
    const Download = struct { url: []const u8, path: []const u8, size: usize, sha1: ?[]const u8 = null };
    const native: Download = .{ .url = "https://fixture.invalid/native", .path = "fixture/native.jar", .size = native_zip.len, .sha1 = &native_sha1 };
    const artifact: Download = if (options.modern) native else .{ .url = "https://fixture.invalid/library", .path = "fixture/base.jar", .size = 3 };
    const classifiers: ?struct { native: Download } = if (options.modern) null else .{ .native = native };
    const names: ?struct { linux: []const u8 } = if (options.modern) null else .{ .linux = "native" };
    const declared: ?struct { component: []const u8, majorVersion: u32 } = if (major) |value| .{ .component = "java-runtime", .majorVersion = value } else null;
    const bytes = try std.json.Stringify.valueAlloc(a, .{
        .id = "fixture",
        .mainClass = "net.minecraft.client.main.Main",
        .javaVersion = declared,
        .arguments = .{ .jvm = [_][]const u8{ "-Djava.library.path=${natives_directory}", "-cp", "${classpath}" }, .game = [_][]const u8{ "--username", "${auth_player_name}", "--uuid", "${auth_uuid}", "--gameDir", "${game_directory}", "--assetsDir", "${assets_root}", "--accessToken", "${auth_access_token}" } },
        .assetIndex = .{ .id = "fixture", .url = "https://fixture.invalid/assets" },
        .downloads = .{ .client = .{ .url = "https://fixture.invalid/client", .size = jar.len, .sha1 = &sha1 } },
        .libraries = .{.{ .name = if (options.modern) "fixture:client:1:natives-linux" else "fixture:client:1", .downloads = .{ .artifact = artifact, .classifiers = classifiers }, .natives = names, .extract = .{ .exclude = [_][]const u8{"META-INF/"} } }},
    }, .{ .emit_null_optional_fields = false });
    defer a.free(bytes);
    try root.createDirPath(io, "versions/fixture/natives");
    try root.createDirPath(io, "libraries/fixture");
    try root.createDirPath(io, "assets/indexes");
    try root.writeFile(io, .{ .sub_path = "versions/fixture/fixture.json", .data = bytes });
    try root.writeFile(io, .{ .sub_path = "versions/fixture/fixture.jar", .data = jar });
    try root.writeFile(io, .{ .sub_path = "libraries/fixture/base.jar", .data = "lib" });
    try root.writeFile(io, .{ .sub_path = "libraries/fixture/native.jar", .data = native_zip });
    try root.writeFile(io, .{ .sub_path = "versions/fixture/natives/libfixture.so", .data = "damaged prior output" });
    try root.writeFile(io, .{ .sub_path = "assets/indexes/fixture.json", .data = "{\"objects\":{}}" });
}

test "launch rejects a foreign JVM before native publication or game execution" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFixture(tmp.dir, 21);
    const architecture = @import("../core/java_runtime.zig");
    const foreign: architecture.Architecture = if (architecture.host() == .aarch64) .x86_64 else .aarch64;
    try writeFakeJavaImpl(tmp.dir, 21, "touch \"${0%/*}/game-started\"", true, foreign);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const java_path = try std.fs.path.join(a, &.{ root, "fake-java" });
    defer a.free(java_path);
    var controller = try Controller.init(a, io, root);
    defer controller.deinit();
    try controller.start(.{ .version = "fixture", .java_path = java_path, .java_major = 21, .username = "Player" });
    try waitForTest(&controller);
    try std.testing.expectEqual(Phase.failed, controller.snapshot().phase);
    try std.testing.expectEqual(error.JavaArchitectureMismatch, controller.snapshot().failure.?);
    const invocations = try tmp.dir.readFileAlloc(io, "java-invocations", a, .limited(1024));
    defer a.free(invocations);
    try std.testing.expectEqualStrings("called\n", invocations);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "game-started", .{}));
    try expectNoNativeStages(tmp.dir);
}

fn expectJavaProbeOnly(directory: std.Io.Dir) !void {
    const bytes = try directory.readFileAlloc(std.testing.io, "java-invocations", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("called\n", bytes);
}

fn writeFakeJava(root: std.Io.Dir, major: u32, body: []const u8) !void {
    return writeFakeJavaImpl(root, major, body, false, @import("../core/java_runtime.zig").host());
}
fn writeFakeJavaImpl(root: std.Io.Dir, major: u32, body: []const u8, record: bool, architecture: @import("../core/java_runtime.zig").Architecture) !void {
    const marker = if (record) "printf 'called\n' >> \"${0%/*}/java-invocations\"\n" else "";
    const data = try std.fmt.allocPrint(std.testing.allocator, "#!/bin/sh\n{s}case \"$1\" in -version|-XshowSettings:properties) printf 'java.version = {d}.0.1\\njava.vendor = Fixture\\nos.arch = {s}\\nopenjdk version \"{d}.0.1\"\\n' >&2; exit 0;; esac\n{s}\n", .{ marker, major, architecture.cpuName(), major, body });
    defer std.testing.allocator.free(data);
    try root.writeFile(std.testing.io, .{ .sub_path = "fake-java", .data = data });
    const file = try root.openFile(std.testing.io, "fake-java", .{});
    defer file.close(std.testing.io);
    try file.setPermissions(std.testing.io, .fromMode(0o755));
}

test "game group keeps the lease after its wrapper exits and stops remaining descendants" {
    if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |stop| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeFixture(tmp.dir, 21);
        // Close both inherited output streams: EOF must not count as game exit.
        try writeFakeJava(tmp.dir, 21,
            \\root=$$
            \\(while kill -0 "$root" 2>/dev/null; do sleep 0.01; done; touch wrapper-gone; while [ ! -f finish ]; do sleep 0.02; done; touch child-finished) >/dev/null 2>&1 &
            \\echo $! > child-pid
            \\exit 7
        );
        var path: [4096]u8 = undefined;
        const root = path[0..try tmp.dir.realPath(io, &path)];
        const executable = try std.fs.path.join(std.testing.allocator, &.{ root, "fake-java" });
        defer std.testing.allocator.free(executable);
        var guard: TestGuard = .{};
        var controller = try Controller.initWithOptions(std.testing.allocator, io, root, .{ .launch_guard = guard.callbacks() });
        defer controller.deinit();
        const request: Request = .{ .version = "fixture", .java_path = executable, .java_major = 21, .username = "Player" };
        try controller.start(request);
        for (0..1000) |_| {
            controller.tick();
            if (tmp.dir.statFile(io, "wrapper-gone", .{})) |_| break else |err| if (err != error.FileNotFound) return err;
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        } else return error.TestTimeout;
        controller.tick();
        try std.testing.expect(guard.held and controller.takeEndEvent() == null);
        try std.testing.expectError(error.Busy, controller.start(request));
        if (stop) controller.stop() else try tmp.dir.writeFile(io, .{ .sub_path = "finish", .data = "" });
        try waitForTest(&controller);
        try std.testing.expect(!guard.held and guard.released == 1);
        const reason = controller.takeEndEvent().?.reason;
        if (stop) {
            try std.testing.expect(reason == .stopped);
            const bytes = try tmp.dir.readFileAlloc(io, "child-pid", std.testing.allocator, .limited(32));
            defer std.testing.allocator.free(bytes);
            const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, bytes, " \n"), 10);
            try std.testing.expectEqual(std.posix.E.SRCH, std.posix.errno(std.c.kill(pid, @fromBackingInt(0))));
        } else {
            try std.testing.expectEqual(@as(u8, 7), reason.exited);
            _ = try tmp.dir.statFile(io, "child-finished", .{});
        }
    }
}

const TestGuard = struct {
    held: bool = false,
    reject: bool = false,
    acquired: usize = 0,
    released: usize = 0,
    fn acquire(context: ?*anyopaque, _: []const u8) !void {
        const self: *TestGuard = @ptrCast(@alignCast(context.?));
        if (self.reject or self.held) return error.InstanceBusy;
        self.held = true;
        self.acquired += 1;
    }
    fn release(context: ?*anyopaque) void {
        const self: *TestGuard = @ptrCast(@alignCast(context.?));
        std.debug.assert(self.held);
        self.held = false;
        self.released += 1;
    }
    fn callbacks(self: *TestGuard) LaunchGuard {
        return .{ .context = self, .acquire = acquire, .release = release };
    }
};
fn readTestLog(controller: *const Controller, source: []const u8) ![]u8 {
    const name = try std.fmt.allocPrint(std.testing.allocator, "{s}/fixture-{s}-{d}.{s}.log", .{ controller.log_directory, std.fmt.bytesToHex(&controller.log_nonce, .lower), controller.attempt_id, source });
    defer std.testing.allocator.free(name);
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, name, std.testing.allocator, .limited(512 * 1024));
}

