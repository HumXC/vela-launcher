const std = @import("std");
const builtin = @import("builtin");
const process = @import("../java_process.zig");
const common = @import("../common.zig");
const execute = @import("../execute.zig");
const a = std.testing.allocator;
const io = std.testing.io;

fn now(_: ?*anyopaque) u64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}
fn control(ms: u64) common.Control {
    return .{ .deadline_ms = now(null) + ms, .now_ms = now };
}
fn nativeOnly() !void {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
}
fn fixture() ![]const u8 {
    const path = std.c.getenv("VELA_JAVA_PROCESS_FIXTURE") orelse return error.MissingNativeProcessFixture;
    return std.mem.span(path);
}
fn rootPath(tmp: *std.testing.TmpDir) ![]u8 {
    var buffer: [4096]u8 = undefined;
    return a.dupe(u8, buffer[0..try tmp.dir.realPath(io, &buffer)]);
}
fn invocation(java: []const u8, root: []const u8, mode: []const u8, args: []const []const u8) execute.Invocation {
    return .{ .java = java, .main_class = mode, .classpath = &.{ "lib one.jar", "lib-two.jar" }, .args = args, .working_directory = root, .control = control(3000) };
}
fn pidAt(path: []const u8) !std.posix.pid_t {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(32));
    defer a.free(bytes);
    return std.fmt.parseInt(std.posix.pid_t, bytes, 10);
}
fn expectReaped(pid: std.posix.pid_t) !void {
    var status: c_int = undefined;
    const rc = std.c.waitpid(pid, &status, std.posix.W.NOHANG);
    try std.testing.expectEqual(std.posix.E.CHILD, std.posix.errno(rc));
}
fn script(dir: std.Io.Dir, name: []const u8, content: []const u8) !void {
    const file = try dir.createFile(io, name, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, content);
    try file.setPermissions(io, .fromMode(0o755));
}

test "bare Java command searches PATH for actual probe and run" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const env = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try rootPath(&tmp);
    defer a.free(root);
    try tmp.dir.symLink(io, try fixture(), "vela-path-java", .{});
    try tmp.dir.createDir(io, "work", .default_dir);
    const work = try std.fs.path.join(a, &.{ root, "work" });
    defer a.free(work);
    const pid_path = try std.fs.path.join(a, &.{ work, "path.pid" });
    defer a.free(pid_path);
    const old_path = if (std.c.getenv("PATH")) |path| try a.dupeSentinel(u8, std.mem.span(path), 0) else null;
    defer if (old_path) |path| a.free(path);
    const path = try a.dupeSentinel(u8, root, 0);
    defer a.free(path);
    try std.testing.expectEqual(@as(c_int, 0), env.setenv("PATH", path, 1));
    defer {
        const rc = if (old_path) |previous| env.setenv("PATH", previous, 1) else env.unsetenv("PATH");
        std.debug.assert(rc == 0);
    }
    try std.testing.expectEqual(@as(u64, 17), try process.probe(a, io, "vela-path-java", control(3000)));
    const result = try process.run(a, io, invocation("vela-path-java", work, "failedexit", &.{pid_path}));
    try std.testing.expectEqual(@as(u8, 17), result.exited);
    try expectReaped(try pidAt(pid_path));
}

test "direct argv classpath and cwd remain literal" {
    try nativeOnly();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try rootPath(&tmp);
    defer a.free(root);
    const pid_path = try std.fs.path.join(a, &.{ root, "literal.pid" });
    defer a.free(pid_path);
    const args = [_][]const u8{ pid_path, "", "has space", "$(touch forbidden);&|*?", "\"quoted\"", "-leading" };
    const result = try process.run(a, io, invocation(try fixture(), root, "argsliteral", &args));
    try std.testing.expectEqual(@as(u8, 0), result.exited);
    try expectReaped(try pidAt(pid_path));
}

test "concurrent stdout stderr flood is bounded and children reaped" {
    try nativeOnly();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try rootPath(&tmp);
    defer a.free(root);
    const pid_path = try std.fs.path.join(a, &.{ root, "flood.pid" });
    defer a.free(pid_path);
    var call = invocation(try fixture(), root, "floodboth", &.{pid_path});
    try std.testing.expectEqual(@as(u8, 0), (try process.run(a, io, call)).exited);
    try expectReaped(try pidAt(pid_path));
    call.max_output_bytes = 16384;
    try std.testing.expectEqual(execute.ProcessResult.output_limit, try process.run(a, io, call));
    try expectReaped(try pidAt(pid_path));
}

