//! Main-thread task registry; services own and join their std.Io.Future workers.
//! Only report(), reportDetails(), progress(), details(), and canceled() may be called from workers.
//! Call finish() only after joining every worker that references the task, and
//! deinit() only after all workers have joined. Terminal tasks may be pruned.
const std = @import("std");
const Allocator = std.mem.Allocator;
const diagnostic_log = @import("diagnostic_log.zig");

pub const Kind = enum {
    game_install,
    game_launch,
    java_download,
    mod_install,
    modpack_install,
    modpack_update,
    java_scan,
    save_backup,
    save_restore,
    save_copy,
    credential_update,
};

pub const State = enum { queued, running, paused, canceling, canceled, succeeded, failed };
pub const Mode = enum { foreground, background };
pub const ActionKind = enum { none, open_instance, open_logs };
pub const Capabilities = struct {
    pausable: bool = false,
    cancelable: bool = true,
    persistent: bool = false,
    indeterminate: bool = false,
};
pub const Stage = enum {
    queued,
    metadata,
    downloading,
    verifying,
    extracting,
    installing,
    scanning,
    backing_up,
    restoring,
    copying,
    launching,
    playing,
    finalizing,
};
pub const Outcome = union(enum) { succeeded, canceled, failed: anyerror };
pub const Progress = struct { stage: Stage, completed: u64, total: ?u64 };
pub const FileState = enum { queued, downloading, verifying, complete, failed, canceled };
pub const File = struct {
    name_bytes: [160]u8 = @splat(0),
    name_len: usize = 0,
    path_bytes: [512]u8 = @splat(0),
    path_len: usize = 0,
    received: u64 = 0,
    total: ?u64 = null,
    bytes_per_second: f64 = 0,
    state: FileState = .queued,
    failure: ?anyerror = null,

    pub fn init(path_value: []const u8, received: u64, total: ?u64, speed: f64, state: FileState, failure: ?anyerror) File {
        var result: File = .{ .received = received, .total = total, .bytes_per_second = validSpeed(speed), .state = state, .failure = failure };
        // URLs are labels too: avoid retaining query credentials in diagnostic text.
        const is_url = std.ascii.startsWithIgnoreCase(path_value, "https://") or std.ascii.startsWithIgnoreCase(path_value, "http://");
        const label = if (is_url) path_value[0 .. std.mem.indexOfAny(u8, path_value, "?#") orelse path_value.len] else path_value;
        result.path_len = copyText(&result.path_bytes, label);
        result.name_len = if (is_url) copyUrlName(&result.name_bytes, label) else copyText(&result.name_bytes, std.fs.path.basename(label));
        if (state == .complete or state == .failed or state == .canceled) result.bytes_per_second = 0;
        return result;
    }
    pub fn name(self: *const File) []const u8 {
        return self.name_bytes[0..self.name_len];
    }
    pub fn path(self: *const File) []const u8 {
        return self.path_bytes[0..self.path_len];
    }
};

/// Decode only the final URL path segment, never the request URL or local paths.
fn copyUrlName(destination: *[160]u8, label: []const u8) usize {
    const uri = std.Uri.parse(label) catch return copyText(destination, "下载文件");
    const path = uri.path.percent_encoded;
    const start = if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| slash + 1 else 0;
    const component: std.Uri.Component = .{ .percent_encoded = path[start..] };
    // Keep enough lookahead to truncate a decoded UTF-8 codepoint safely. A fixed
    // writer retains its prefix on overflow, so even very long URLs stay bounded.
    var buffer: [164]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    component.formatRaw(&writer) catch {};
    const decoded = writer.buffered();
    var end = @min(destination.len, decoded.len);
    if (end < decoded.len) {
        while (end > 0 and decoded[end] & 0xc0 == 0x80) end -= 1;
    }
    return copyText(destination, decoded[0..end]);
}

fn validSpeed(speed: f64) f64 {
    return if (std.math.isFinite(speed) and speed > 0) speed else 0;
}
fn copyText(destination: []u8, source: []const u8) usize {
    var n = @min(destination.len, source.len);
    // Never split a UTF-8 codepoint. Invalid input is rendered as bounded ASCII.
    const valid_utf8 = std.unicode.utf8ValidateSlice(source);
    if (valid_utf8) {
        while (n > 0 and !std.unicode.utf8ValidateSlice(source[0..n])) n -= 1;
    }
    for (source[0..n], destination[0..n]) |byte, *out| out.* = if (byte < 32 or byte == 127 or (!valid_utf8 and byte >= 128)) '?' else byte;
    return n;
}

/// Owns every displayed byte. Transfer totals describe the current transfer batch.
pub const Details = struct {
    stage: Stage = .queued,
    completed: u64 = 0,
    total: ?u64 = null,
    received: u64 = 0,
    total_bytes: ?u64 = null,
    bytes_per_second: f64 = 0,
    file_count: usize = 0,
    omitted_files: usize = 0,
    files: [8]File = @splat(.{}),

    pub fn addFile(self: *Details, file: File) void {
        if (self.file_count < self.files.len) {
            self.files[self.file_count] = file;
            self.file_count += 1;
        } else {
            self.omitted_files += 1;
            // Cleanup cancellation must not hide an earlier genuine failure.
            if (file.failure) |failure| {
                const retained = self.files[self.files.len - 1].failure;
                const retained_failure = if (retained) |previous| previous != error.Canceled else false;
                if (failure != error.Canceled or !retained_failure)
                    self.files[self.files.len - 1] = file;
            }
        }
    }
    pub fn stop(self: *Details) void {
        self.bytes_per_second = 0;
        for (self.files[0..self.file_count]) |*file| file.bytes_per_second = 0;
    }
};

pub const Task = struct {
    // Main-thread fields. The registry owns title; callers must not mutate it.
    id: u64,
    title: []const u8,
    kind: Kind,
    primary: bool = false,
    mode: Mode = .foreground,
    capabilities: Capabilities = .{},
    action_kind: ActionKind = .none,
    action_target: ?[]u8 = null,
    persistence_key: ?[]u8 = null,
    state: State = .queued,
    failure: ?anyerror = null,
    cancellation: std.atomic.Value(bool) = .init(false),
    pause_requested: std.atomic.Value(bool) = .init(false),

    progress_lock: std.atomic.Mutex = .unlocked,
    reported: Details = .{},

    pub fn canceled(self: *const Task) bool {
        return self.cancellation.load(.acquire);
    }

    /// Allocation-free, coherent publication. Known totals clamp UI overflow.
    pub fn report(self: *Task, stage: Stage, completed: u64, total: ?u64) void {
        self.lockProgress();
        defer self.progress_lock.unlock();
        const continuing_transfer = self.reported.stage == stage and (stage == .downloading or stage == .metadata);
        self.reported.stage = stage;
        self.reported.completed = if (total) |limit| @min(completed, limit) else completed;
        self.reported.total = total;
        if (!continuing_transfer) self.reported.stop();
    }

    pub fn progress(self: *Task) Progress {
        self.lockProgress();
        defer self.progress_lock.unlock();
        return .{ .stage = self.reported.stage, .completed = self.reported.completed, .total = self.reported.total };
    }

    pub fn reportDetails(self: *Task, value: Details) void {
        self.lockProgress();
        defer self.progress_lock.unlock();
        self.reported = value;
        self.reported.file_count = @min(value.file_count, value.files.len);
        self.reported.bytes_per_second = validSpeed(value.bytes_per_second);
        for (self.reported.files[0..self.reported.file_count]) |*file| {
            file.name_len = @min(file.name_len, file.name_bytes.len);
            file.path_len = @min(file.path_len, file.path_bytes.len);
            file.bytes_per_second = switch (file.state) {
                .complete, .failed, .canceled => 0,
                else => validSpeed(file.bytes_per_second),
            };
        }
        if (value.total) |total| self.reported.completed = @min(value.completed, total);
    }

    pub fn details(self: *Task) Details {
        self.lockProgress();
        defer self.progress_lock.unlock();
        return self.reported;
    }

    fn lockProgress(self: *Task) void {
        // The lock protects only a fixed-size copy, never I/O or allocation.
        while (!self.progress_lock.tryLock()) std.atomic.spinLoopHint();
    }
};

pub const Registry = struct {
    allocator: Allocator,
    entries: std.ArrayList(*Task) = .empty,
    next_id: u64 = 1, // Zero marks exhaustion, so IDs never wrap or get reused.

    pub fn init(allocator: Allocator) Registry {
        return .{ .allocator = allocator };
    }

    /// All service workers must have joined before destroying the registry.
    pub fn deinit(self: *Registry) void {
        for (self.entries.items) |task| self.destroy(task);
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    /// Copies title. Entry pointers survive growth until terminal dismissal/prune or deinit.
    pub fn create(self: *Registry, kind: Kind, title: []const u8) !*Task {
        if (self.next_id == 0) return error.IdExhausted;
        const task = try self.allocator.create(Task);
        errdefer self.allocator.destroy(task);
        const owned_title = try self.allocator.dupe(u8, title);
        errdefer self.allocator.free(owned_title);
        task.* = .{ .id = self.next_id, .title = owned_title, .kind = kind };
        try self.entries.append(self.allocator, task);
        self.next_id = if (self.next_id == std.math.maxInt(u64)) 0 else self.next_id + 1;
        diagnostic_log.write(.info, .task, "created id={d} kind={s} title={s}", .{ task.id, @tagName(task.kind), task.title });
        return task;
    }

    /// Creates a user-facing primary task shown in the global background task drawer.
    pub fn createPrimary(self: *Registry, kind: Kind, title: []const u8) !*Task {
        const task = try self.create(kind, title);
        task.primary = true;
        return task;
    }

    pub fn setMode(self: *Registry, id: u64, mode: Mode) void {
        for (self.entries.items) |task| {
            if (task.id == id) {
                task.mode = mode;
                return;
            }
        }
    }

    pub fn isBackground(self: *const Registry, id: u64) bool {
        for (self.entries.items) |task| {
            if (task.id == id) return task.mode == .background;
        }
        return false;
    }

    pub fn hasPausableActive(self: *const Registry) bool {
        for (self.entries.items) |task| {
            if (task.capabilities.pausable and (task.state == .queued or task.state == .running)) return true;
        }
        return false;
    }

    pub fn pauseAllPausable(self: *Registry) void {
        for (self.entries.items) |task| {
            if (task.capabilities.pausable and (task.state == .queued or task.state == .running)) {
                _ = self.pause(task.id);
            }
        }
    }

    pub fn setCapabilities(self: *Registry, task: *Task, capabilities: Capabilities) void {
        if (!self.contains(task)) return;
        task.capabilities = capabilities;
    }

    pub fn setAction(self: *Registry, task: *Task, kind: ActionKind, target: ?[]const u8) !void {
        if (!self.contains(task)) return error.UnknownTask;
        const owned = if (target) |value| try self.allocator.dupe(u8, value) else null;
        if (task.action_target) |previous| self.allocator.free(previous);
        task.action_kind = kind;
        task.action_target = owned;
    }

    pub fn setPersistenceKey(self: *Registry, task: *Task, key: ?[]const u8) !void {
        if (!self.contains(task)) return error.UnknownTask;
        const owned = if (key) |value| try self.allocator.dupe(u8, value) else null;
        if (task.persistence_key) |previous| self.allocator.free(previous);
        task.persistence_key = owned;
    }

    pub fn createPaused(self: *Registry, kind: Kind, title: []const u8, persistence_key: []const u8, capabilities: Capabilities) !*Task {
        const task = try self.createPrimary(kind, title);
        task.state = .paused;
        task.mode = .background;
        task.capabilities = capabilities;
        try self.setPersistenceKey(task, persistence_key);
        return task;
    }

    /// Requests a resumable pause on a running/queued pausable task.
    pub fn pause(self: *Registry, id: u64) bool {
        for (self.entries.items) |task| {
            if (task.id != id) continue;
            if (!task.capabilities.pausable) return false;
            switch (task.state) {
                .queued => {
                    task.state = .paused;
                    return true;
                },
                .running => {
                    task.pause_requested.store(true, .release);
                    task.state = .canceling;
                    _ = task.cancellation.swap(true, .release);
                    diagnostic_log.write(.info, .task, "pause_requested id={d} kind={s}", .{ task.id, @tagName(task.kind) });
                    return true;
                },
                else => return false,
            }
        }
        return false;
    }

    pub fn removePaused(self: *Registry, id: u64) bool {
        for (self.entries.items, 0..) |task, index| {
            if (task.id != id) continue;
            if (task.state != .paused) return false;
            _ = self.entries.orderedRemove(index);
            self.destroy(task);
            return true;
        }
        return false;
    }

    pub fn start(self: *Registry, task: *Task) !void {
        if (!self.contains(task)) return error.UnknownTask;
        if (task.state != .queued) return error.InvalidState;
        task.state = .running;
        diagnostic_log.write(.info, .task, "started id={d} kind={s}", .{ task.id, @tagName(task.kind) });
    }

    /// True for an active matching task, including an existing cancel request.
    /// Queued tasks have no workers; running tasks need finish(.canceled) to ack.
    pub fn cancel(self: *Registry, id: u64) bool {
        for (self.entries.items) |task| {
            if (task.id != id) continue;
            switch (task.state) {
                .queued, .paused => task.state = .canceled,
                .running => task.state = .canceling,
                .canceling => {},
                .canceled, .succeeded, .failed => return false,
            }
            if (!task.cancellation.swap(true, .release)) diagnostic_log.write(.info, .task, "cancel_requested id={d} kind={s}", .{ task.id, @tagName(task.kind) });
            return true;
        }
        return false;
    }

    /// Call only after joining all task workers. Explicit outcome wins over a
    /// late cancel token. Queued setup failures are allowed; terminal is final.
    pub fn finish(self: *Registry, task: *Task, outcome: Outcome) void {
        std.debug.assert(self.contains(task));
        if (terminal(task.state)) return;
        const was_paused = task.pause_requested.swap(false, .acquire);
        switch (outcome) {
            .succeeded => task.state = .succeeded,
            .canceled => {
                if (was_paused) {
                    task.state = .paused;
                    task.cancellation.store(false, .release);
                } else {
                    task.state = .canceled;
                }
            },
            .failed => |failure| {
                task.state = .failed;
                task.failure = failure;
            },
        }
        task.lockProgress();
        task.reported.stop();
        for (task.reported.files[0..task.reported.file_count]) |*file| {
            switch (file.state) {
                .queued, .downloading, .verifying => file.state = if (task.state == .succeeded) .complete else .canceled,
                .complete, .failed, .canceled => {},
            }
        }
        task.progress_lock.unlock();
        if (task.failure) |failure| {
            diagnostic_log.write(.err, .task, "finished id={d} kind={s} state={s} stage={s} error={s}", .{ task.id, @tagName(task.kind), @tagName(task.state), @tagName(task.reported.stage), @errorName(failure) });
            for (task.reported.files[0..task.reported.file_count]) |file| {
                if (file.failure) |reason| if (reason != error.Canceled) {
                    diagnostic_log.write(.err, .task, "failed_file task={d} error={s} file={s}", .{ task.id, @errorName(reason), file.path() });
                };
            }
        } else {
            diagnostic_log.write(.info, .task, "finished id={d} kind={s} state={s} stage={s}", .{ task.id, @tagName(task.kind), @tagName(task.state), @tagName(task.reported.stage) });
        }
    }

    /// Borrowed list slice, invalidated by create/dismiss/prune/deinit. Surviving
    /// task pointers remain stable. Access this slice only on the main thread.
    pub fn tasks(self: *const Registry) []const *Task {
        return self.entries.items;
    }

    pub fn hasActive(self: *const Registry) bool {
        for (self.entries.items) |task| {
            if (!terminal(task.state) and task.state != .paused) return true;
        }
        return false;
    }

    /// Dismiss one terminal notification after UI borrows end. Like pruneFinished,
    /// this requires finish's worker-join contract; active entries are never freed.
    /// Returns false for an active task or an unknown ID, preserving survivor order.
    pub fn dismiss(self: *Registry, id: u64) bool {
        for (self.entries.items, 0..) |task, index| {
            if (task.id != id) continue;
            if (!terminal(task.state)) return false;
            _ = self.entries.orderedRemove(index);
            self.destroy(task);
            return true;
        }
        return false;
    }

    /// Keep the newest `keep` terminal entries in creation order, preserving
    /// every active entry and survivor order. finish's join contract is required.
    pub fn pruneFinished(self: *Registry, keep: usize) void {
        var finished: usize = 0;
        for (self.entries.items) |task| {
            if (terminal(task.state)) finished += 1;
        }
        var remaining = finished -| keep;
        var write_index: usize = 0;
        for (self.entries.items) |task| {
            if (remaining > 0 and terminal(task.state)) {
                self.destroy(task);
                remaining -= 1;
            } else {
                self.entries.items[write_index] = task;
                write_index += 1;
            }
        }
        self.entries.items.len = write_index;
    }

    fn contains(self: *const Registry, task: *const Task) bool {
        for (self.entries.items) |entry| {
            if (entry == task) return true;
        }
        return false;
    }

    fn destroy(self: *Registry, task: *Task) void {
        if (task.persistence_key) |key| self.allocator.free(key);
        if (task.action_target) |target| self.allocator.free(target);
        self.allocator.free(task.title);
        self.allocator.destroy(task);
    }
};

fn terminal(state: State) bool {
    return switch (state) {
        .queued, .running, .paused, .canceling => false,
        .canceled, .succeeded, .failed => true,
    };
}

test "queued lifecycle, cancellation, and invalid starts" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    try std.testing.expect(!registry.hasActive());
    try std.testing.expect(!registry.cancel(999));
    const task = try registry.create(.game_install, "Install game");
    try std.testing.expectEqual(State.queued, task.state);
    try std.testing.expectEqual(@as(?anyerror, null), task.failure);
    try std.testing.expect(!task.canceled());
    try std.testing.expect(!task.cancellation.load(.acquire));
    try std.testing.expect(registry.hasActive());
    try std.testing.expect(registry.cancel(task.id));
    try std.testing.expectEqual(State.canceled, task.state);
    try std.testing.expect(task.canceled());
    try std.testing.expect(!registry.cancel(task.id));
    try std.testing.expectError(error.InvalidState, registry.start(task));
    registry.finish(task, .succeeded);
    try std.testing.expectEqual(State.canceled, task.state);
    try std.testing.expect(!registry.hasActive());
}

test "running outcomes and cancellation acknowledgement" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    const outcomes = [_]Outcome{ .succeeded, .canceled, .{ .failed = error.TestFailure } };
    const states = [_]State{ .succeeded, .canceled, .failed };
    for ([_]bool{ false, true }) |request_cancel| {
        for (outcomes, states) |outcome, expected| {
            const task = try registry.create(.java_download, "Download Java");
            try registry.start(task);
            try std.testing.expectEqual(State.running, task.state);
            try std.testing.expectError(error.InvalidState, registry.start(task));
            if (request_cancel) {
                try std.testing.expect(registry.cancel(task.id));
                try std.testing.expect(registry.cancel(task.id));
                try std.testing.expect(task.canceled());
                try std.testing.expectEqual(State.canceling, task.state);
                try std.testing.expect(registry.hasActive());
                try std.testing.expectError(error.InvalidState, registry.start(task));
            }
            registry.finish(task, outcome);
            try std.testing.expectEqual(expected, task.state);
            try std.testing.expectEqual(request_cancel, task.canceled());
            try std.testing.expectEqual(
                @as(?anyerror, if (expected == .failed) error.TestFailure else null),
                task.failure,
            );
            try std.testing.expect(!registry.cancel(task.id));
            try std.testing.expectError(error.InvalidState, registry.start(task));
            registry.finish(task, .{ .failed = error.OtherFailure });
            try std.testing.expectEqual(expected, task.state);
            try std.testing.expectEqual(
                @as(?anyerror, if (expected == .failed) error.TestFailure else null),
                task.failure,
            );
            try std.testing.expect(!registry.hasActive());
        }
    }
}

test "queued setup outcome and foreign task start" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    var other = Registry.init(std.testing.allocator);
    defer other.deinit();
    const foreign = try other.create(.mod_install, "Other");
    try std.testing.expectError(error.UnknownTask, registry.start(foreign));
    for ([_]Outcome{ .succeeded, .canceled, .{ .failed = error.SetupFailed } }) |outcome| {
        const task = try registry.create(.modpack_install, "Setup");
        registry.finish(task, outcome);
        try std.testing.expect(terminal(task.state));
    }
    try std.testing.expect(!registry.hasActive());
}

