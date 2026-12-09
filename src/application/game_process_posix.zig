//! Each launched game owns its own POSIX process group (pgid = child PID),
//! avoiding a forked anchor process while preserving isolated group tracking
//! and group-wide termination for single or multiple concurrent games.
const std = @import("std");
const Child = std.process.Child;
const pid_t = std.posix.pid_t;
const Self = @This();

pgid: ?pid_t = null,

pub fn init() !Self {
    return .{};
}

pub fn spawn(self: *Self, io: std.Io, options: std.process.SpawnOptions) !Child {
    var grouped = options;
    // pgid = 0 places the child into a new process group whose PGID equals its PID.
    grouped.pgid = 0;
    const child = try std.process.spawn(io, grouped);
    self.pgid = child.id.?;
    return child;
}

pub fn active(self: Self) !bool {
    const pgid = self.pgid orelse return false;
    while (true) switch (std.posix.errno(std.c.kill(-pgid, @fromBackingInt(0)))) {
        .SUCCESS, .PERM => return true,
        .SRCH => return false,
        .INTR => continue,
        else => return error.GameGroupStatusFailed,
    };
}

pub fn terminate(self: Self) !void {
    const pgid = self.pgid orelse return;
    while (true) switch (std.posix.errno(std.c.kill(-pgid, .KILL))) {
        .SUCCESS, .SRCH => return,
        .INTR => continue,
        else => return error.GameGroupTerminationFailed,
    };
}

pub fn pollRoot(child: *Child, _: std.Io) !?Child.Term {
    var status: c_int = undefined;
    while (true) {
        const result = std.c.waitpid(child.id.?, &status, std.posix.W.NOHANG);
        switch (std.posix.errno(result)) {
            .SUCCESS => {
                if (result == 0) return null;
                child.id = null;
                return std.Io.Threaded.statusToTerm(@bitCast(status));
            },
            .INTR => continue,
            .CHILD => {
                child.id = null;
                return error.GameRootWaitOwnershipLost;
            },
            else => return error.GameRootWaitFailed,
        }
    }
}

pub fn deinit(self: Self) void {
    _ = self;
}
