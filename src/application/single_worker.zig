//! Reusable single-slot background worker for main-thread controllers.
//! Owns thread lifecycle, atomic cancellation, non-blocking poll/join, and safe teardown.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// `Job` must provide:
/// - `fn run(self: *Job, canceled: *const std.atomic.Value(bool)) void`
/// - `fn deinit(self: *Job, allocator: Allocator) void`
pub fn SingleWorker(comptime Job: type) type {
    return struct {
        const Self = @This();

        const Slot = struct {
            job: Job,
            thread: ?std.Thread = null,
            canceled: std.atomic.Value(bool) = .init(false),
            done: std.atomic.Value(bool) = .init(false),

            fn entry(self: *Slot) void {
                defer self.done.store(true, .release);
                self.job.run(&self.canceled);
            }

            fn destroy(self: *Slot, allocator: Allocator) void {
                if (self.thread) |thread| thread.join();
                self.job.deinit(allocator);
                allocator.destroy(self);
            }
        };

        allocator: Allocator,
        active: ?*Slot = null,

        pub fn init(allocator: Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn isBusy(self: *const Self) bool {
            return self.active != null;
        }

        pub fn isCanceled(self: *const Self) bool {
            return if (self.active) |slot| slot.canceled.load(.acquire) else false;
        }

        pub fn cancel(self: *Self) void {
            if (self.active) |slot| slot.canceled.store(true, .release);
        }

        /// Spawns a background thread owning `job`. On spawn failure `job` is NOT deinitialized
        /// by `start`; the caller retains ownership to clean up or retry.
        pub fn start(self: *Self, job: Job) !void {
            if (self.active != null) return error.Busy;
            const slot = try self.allocator.create(Slot);
            slot.* = .{ .job = job };
            errdefer self.allocator.destroy(slot);
            slot.thread = try std.Thread.spawn(.{}, Slot.entry, .{slot});
            self.active = slot;
        }

        /// Non-blocking main-thread poll. If the worker finished, joins its thread and
        /// returns ownership of the completed `Job` (caller must call `job.deinit(allocator)`).
        pub fn poll(self: *Self) ?Job {
            const slot = self.active orelse return null;
            if (!slot.done.load(.acquire)) return null;
            if (slot.thread) |thread| thread.join();
            slot.thread = null;
            self.active = null;
            const completed = slot.job;
            self.allocator.destroy(slot);
            return completed;
        }

        /// Cancels and joins any active worker before freeing its resources.
        pub fn deinit(self: *Self) void {
            if (self.active) |slot| {
                slot.canceled.store(true, .release);
                slot.destroy(self.allocator);
                self.active = null;
            }
        }
    };
}

test "SingleWorker completes work, rejects concurrent starts, and cleans up on cancel" {
    const Job = struct {
        value: u32 = 0,
        wait_cancel: bool = false,
        observed_cancel: bool = false,

        pub fn run(self: *@This(), canceled: *const std.atomic.Value(bool)) void {
            if (self.wait_cancel) {
                while (!canceled.load(.acquire)) {
                    std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch break;
                }
                self.observed_cancel = true;
            } else {
                self.value = 42;
            }
        }
        pub fn deinit(_: *@This(), _: Allocator) void {}
    };

    var worker = SingleWorker(Job).init(std.testing.allocator);
    defer worker.deinit();
    try std.testing.expect(!worker.isBusy());
    try worker.start(.{});
    while (worker.isBusy()) {
        if (worker.poll()) |completed| {
            var owned = completed;
            defer owned.deinit(std.testing.allocator);
            try std.testing.expectEqual(@as(u32, 42), owned.value);
            break;
        }
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    try std.testing.expect(!worker.isBusy());

    try worker.start(.{ .wait_cancel = true });
    try std.testing.expectError(error.Busy, worker.start(.{}));
    worker.cancel();
    try std.testing.expect(worker.isCanceled());
    while (worker.isBusy()) {
        if (worker.poll()) |completed| {
            var owned = completed;
            defer owned.deinit(std.testing.allocator);
            try std.testing.expect(owned.observed_cancel);
            break;
        }
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
}
