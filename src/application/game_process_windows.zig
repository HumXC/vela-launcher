//! The root starts suspended, so every descendant inherits the job from birth.
const std = @import("std");
const w = std.os.windows;
const Child = std.process.Child;
const Self = @This();
handle: w.HANDLE,

const JobInfo = enum(c_int) { basic_accounting = 1, extended_limits = 9 };
const Accounting = extern struct {
    time: [4]i64,
    page_faults: u32,
    total: u32,
    active_processes: u32,
    terminated: u32,
};
const BasicLimits = extern struct {
    process_time: i64,
    job_time: i64,
    flags: u32,
    min_working_set: usize,
    max_working_set: usize,
    active_process_limit: u32,
    affinity: usize,
    priority: u32,
    scheduling_class: u32,
};
const ExtendedLimits = extern struct { basic: BasicLimits, io_counters: [6]u64, memory: [4]usize };
const kill_on_job_close = 0x2000;
extern "kernel32" fn CreateJobObjectW(?*const w.SECURITY_ATTRIBUTES, ?[*:0]const u16) callconv(.winapi) ?w.HANDLE;
extern "kernel32" fn SetInformationJobObject(w.HANDLE, JobInfo, *const anyopaque, u32) callconv(.winapi) i32;
extern "kernel32" fn AssignProcessToJobObject(w.HANDLE, w.HANDLE) callconv(.winapi) i32;
extern "kernel32" fn QueryInformationJobObject(w.HANDLE, JobInfo, *anyopaque, u32, ?*u32) callconv(.winapi) i32;
extern "kernel32" fn TerminateJobObject(w.HANDLE, u32) callconv(.winapi) i32;

pub fn init() !Self {
    const handle = CreateJobObjectW(null, null) orelse return error.GameJobCreationFailed;
    errdefer w.CloseHandle(handle);
    var limits = std.mem.zeroes(ExtendedLimits);
    limits.basic.flags = kill_on_job_close;
    if (SetInformationJobObject(handle, .extended_limits, &limits, @sizeOf(ExtendedLimits)) == 0) return error.GameJobSetupFailed;
    return .{ .handle = handle };
}

pub fn spawn(self: *Self, io: std.Io, options: std.process.SpawnOptions) !Child {
    var suspended = options;
    suspended.start_suspended = true;
    var child = try std.process.spawn(io, suspended);
    errdefer child.kill(io);
    if (AssignProcessToJobObject(self.handle, child.id.?) == 0) return error.GameJobAssignmentFailed;
    if (w.ntdll.NtResumeThread(child.thread_handle, null) != .SUCCESS) return error.GameJobResumeFailed;
    return child;
}

pub fn active(self: Self) !bool {
    var accounting: Accounting = undefined;
    if (QueryInformationJobObject(self.handle, .basic_accounting, &accounting, @sizeOf(Accounting), null) == 0) return error.GameJobStatusFailed;
    return accounting.active_processes != 0;
}

pub fn terminate(self: Self) !void {
    if (TerminateJobObject(self.handle, 1) == 0) return error.GameJobTerminationFailed;
}

pub fn pollRoot(child: *Child, io: std.Io) !?Child.Term {
    const timeout: w.LARGE_INTEGER = 0;
    return switch (w.ntdll.NtWaitForSingleObject(child.id.?, .FALSE, &timeout)) {
        .SUCCESS => try child.wait(io),
        .TIMEOUT => null,
        else => error.GameRootWaitFailed,
    };
}

pub fn deinit(self: Self) void {
    w.CloseHandle(self.handle);
}
