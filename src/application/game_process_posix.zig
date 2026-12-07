//! The anchor lends its PID to the game group, then waits outside that group.
//! Its parent retains exclusive wait ownership until all group members exit.
const std = @import("std");
const Child = std.process.Child;
const pid_t = std.posix.pid_t;
const Self = @This();

anchor: pid_t,
lifetime: std.posix.fd_t,

extern "c" fn setpgid(pid: pid_t, pgid: pid_t) c_int;
extern "c" fn getpgrp() pid_t;

pub fn init() !Self {
    const limit = try std.posix.getrlimit(.NOFILE);
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer _ = std.c.close(pipe[0]);
    const pid = std.c.fork();
    if (pid < 0) {
        _ = std.c.close(pipe[1]);
        return error.GameAnchorForkFailed;
    }
    if (pid == 0) anchorMain(pipe[0], limit.cur);
    const self: Self = .{ .anchor = pid, .lifetime = pipe[1] };
    errdefer self.deinit();
    if (setpgid(pid, pid) != 0) return error.GameGroupCreationFailed;
    return self;
}

// After fork in a multithreaded launcher the child uses only raw syscalls and
// async-signal-safe libc operations. It must not retain locks, sockets or pipes.
fn anchorMain(fd: c_int, limit: u64) noreturn {
    if (fd != 0 and std.c.dup2(fd, 0) < 0) std.c._exit(1);
    const closed = @import("builtin").os.tag == .linux and std.os.linux.close_range(1, std.math.maxInt(i32), .{ .UNSHARE = false, .CLOEXEC = false }) == 0;
    if (!closed) {
        var other: c_int = 1;
        while (other < @min(limit, std.math.maxInt(c_int))) : (other += 1) _ = std.c.close(other);
    }
    var byte: [1]u8 = undefined;
    while (true) {
        const result = std.c.read(0, &byte, 1);
        if (result == 0 or (result < 0 and std.posix.errno(result) != .INTR)) break;
    }
    // Also covers launcher termination while the wrapper or its JVM is alive.
    _ = std.c.kill(-std.c.getpid(), .KILL);
    std.c._exit(0);
}

pub fn spawn(self: Self, io: std.Io, options: std.process.SpawnOptions) !Child {
    var grouped = options;
    grouped.pgid = self.anchor;
    var child = try std.process.spawn(io, grouped);
    if (setpgid(self.anchor, getpgrp()) != 0) {
        self.terminate() catch |err| std.log.err("game group startup cleanup: {t}", .{err});
        child.kill(io);
        return error.GameAnchorDetachFailed;
    }
    return child;
}

pub fn active(self: Self) !bool {
    while (true) switch (std.posix.errno(std.c.kill(-self.anchor, @fromBackingInt(0)))) {
        .SUCCESS, .PERM => return true,
        .SRCH => return false,
        .INTR => continue,
        else => return error.GameGroupStatusFailed,
    };
}

pub fn terminate(self: Self) !void {
    while (true) switch (std.posix.errno(std.c.kill(-self.anchor, .KILL))) {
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
    _ = std.c.close(self.lifetime);
    var status: c_int = undefined;
    while (true) switch (std.posix.errno(std.c.waitpid(self.anchor, &status, 0))) {
        .SUCCESS => return,
        .INTR => continue,
        else => |err| {
            std.log.err("game anchor wait failed: {t}", .{err});
            return;
        },
    };
}
