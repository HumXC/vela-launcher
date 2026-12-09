const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = std.Io.Dir;

const max_fml_toml_bytes = 256 * 1024;

pub fn isLinuxWayland() bool {
    if (builtin.os.tag != .linux) return false;
    const raw = std.c.getenv("WAYLAND_DISPLAY") orelse return false;
    return std.mem.span(raw).len > 0;
}

pub fn shouldShowOption(loader: config.Loader) bool {
    return isLinuxWayland() and loader == .forge;
}

pub fn updateFmlTomlContent(allocator: Allocator, existing: ?[]const u8, disable_early_window: bool) ![]u8 {
    const desired = if (disable_early_window) "earlyWindowControl = false" else "earlyWindowControl = true";
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var found = false;
    if (existing) |content| {
        var it = std.mem.splitScalar(u8, content, '\n');
        var first = true;
        while (it.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            const trimmed = std.mem.trimStart(u8, line, " \t");
            if (isEarlyWindowControlKey(trimmed)) {
                if (!found) {
                    if (!first) try out.append(allocator, '\n');
                    try out.appendSlice(allocator, desired);
                    found = true;
                    first = false;
                }
                continue;
            }
            if (!first) try out.append(allocator, '\n');
            try out.appendSlice(allocator, line);
            first = false;
        }
        if (!found) {
            if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
                try out.append(allocator, '\n');
            }
            try out.appendSlice(allocator, desired);
            try out.append(allocator, '\n');
        } else if (out.items.len == 0 or out.items[out.items.len - 1] != '\n') {
            try out.append(allocator, '\n');
        }
    } else {
        try out.appendSlice(allocator, desired);
        try out.append(allocator, '\n');
    }

    return out.toOwnedSlice(allocator);
}

fn isEarlyWindowControlKey(trimmed: []const u8) bool {
    const key = "earlyWindowControl";
    if (!std.mem.startsWith(u8, trimmed, key)) return false;
    const rest = trimmed[key.len..];
    if (rest.len == 0) return false;
    return rest[0] == '=' or rest[0] == ' ' or rest[0] == '\t';
}

pub fn applyEarlyWindowControl(allocator: Allocator, io: Io, instance_dir: []const u8, disable_early_window: bool) !void {
    const fml_path = try std.fs.path.join(allocator, &.{ instance_dir, "config", "fml.toml" });
    defer allocator.free(fml_path);

    const existing: ?[]u8 = Dir.cwd().readFileAlloc(io, fml_path, allocator, .limited(max_fml_toml_bytes)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (existing) |buf| allocator.free(buf);

    const updated = try updateFmlTomlContent(allocator, existing, disable_early_window);
    defer allocator.free(updated);

    var atomic = try Dir.cwd().createFileAtomic(io, fml_path, .{ .make_path = true, .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, updated);
    try atomic.file.sync(io);
    try atomic.replace(io);
}

/// Syncs config/fml.toml only when running on Linux Wayland with a Forge instance
/// whose directory already exists on disk.
pub fn syncIfInstanceExists(allocator: Allocator, io: Io, instance_dir: []const u8, instance: config.Instance) void {
    if (!shouldShowOption(instance.loader)) return;
    var dir = Dir.cwd().openDir(io, instance_dir, .{}) catch return;
    dir.close(io);
    applyEarlyWindowControl(allocator, io, instance_dir, instance.disable_forge_early_window) catch |err| {
        std.log.warn("无法更新 Forge Wayland 配置 ({s}): {s}", .{ instance_dir, @errorName(err) });
    };
}

test "updateFmlTomlContent creates new config with earlyWindowControl" {
    const a = std.testing.allocator;
    const disabled = try updateFmlTomlContent(a, null, true);
    defer a.free(disabled);
    try std.testing.expectEqualStrings("earlyWindowControl = false\n", disabled);

    const enabled = try updateFmlTomlContent(a, null, false);
    defer a.free(enabled);
    try std.testing.expectEqualStrings("earlyWindowControl = true\n", enabled);
}

test "updateFmlTomlContent replaces existing key and preserves comments and other keys" {
    const a = std.testing.allocator;
    const input =
        \\# Forge config
        \\splashThread = true
        \\earlyWindowControl = true
        \\maxThreads = -1
        \\
    ;
    const updated = try updateFmlTomlContent(a, input, true);
    defer a.free(updated);
    const expected =
        \\# Forge config
        \\splashThread = true
        \\earlyWindowControl = false
        \\maxThreads = -1
        \\
    ;
    try std.testing.expectEqualStrings(expected, updated);
}

test "updateFmlTomlContent appends key when missing without trailing newline" {
    const a = std.testing.allocator;
    const updated = try updateFmlTomlContent(a, "maxThreads = -1", true);
    defer a.free(updated);
    try std.testing.expectEqualStrings("maxThreads = -1\nearlyWindowControl = false\n", updated);
}

test "applyEarlyWindowControl writes and updates fml.toml on disk" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir_path);

    try applyEarlyWindowControl(a, io, dir_path, true);
    const fml_path = try std.fs.path.join(a, &.{ dir_path, "config", "fml.toml" });
    defer a.free(fml_path);

    const first = try Dir.cwd().readFileAlloc(io, fml_path, a, .limited(max_fml_toml_bytes));
    defer a.free(first);
    try std.testing.expectEqualStrings("earlyWindowControl = false\n", first);

    try applyEarlyWindowControl(a, io, dir_path, false);
    const second = try Dir.cwd().readFileAlloc(io, fml_path, a, .limited(max_fml_toml_bytes));
    defer a.free(second);
    try std.testing.expectEqualStrings("earlyWindowControl = true\n", second);
}
