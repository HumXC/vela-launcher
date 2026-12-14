//! Pure-core Minecraft screenshot scanning and file operations.
//! Strictly scans configured instances' `versions/<name>/screenshots` directories
//! (never `.minecraft/screenshots`).
const std = @import("std");
const instances = @import("instances.zig");

const A = std.mem.Allocator;
const Io = std.Io;

pub const Entry = struct {
    path: []const u8,
    file_name: []const u8,
    instance_id: []const u8,
    instance_name: []const u8,
    size_bytes: u64,
    mtime_ns: i128,
    date_label: []const u8,
};

pub const List = struct {
    allocator: A,
    entries: []Entry = &.{},

    pub fn deinit(self: *List) void {
        for (self.entries) |e| {
            self.allocator.free(e.path);
            self.allocator.free(e.file_name);
            self.allocator.free(e.instance_id);
            self.allocator.free(e.instance_name);
            self.allocator.free(e.date_label);
        }
        if (self.entries.len > 0) self.allocator.free(self.entries);
        self.entries = &.{};
    }
};

pub fn isImageFile(name: []const u8) bool {
    const ext = std.fs.path.extension(name);
    return std.ascii.eqlIgnoreCase(ext, ".png") or
        std.ascii.eqlIgnoreCase(ext, ".jpg") or
        std.ascii.eqlIgnoreCase(ext, ".jpeg") or
        std.ascii.eqlIgnoreCase(ext, ".webp");
}

/// Parses Minecraft's default screenshot filename `YYYY-MM-DD_HH.MM.SS...` into `YYYY-MM-DD HH:MM:SS`.
pub fn parseFilenameTimestamp(name: []const u8, buf: *[19]u8) ?[]const u8 {
    if (name.len < 19) return null;
    if (name[4] != '-' or name[7] != '-' or name[10] != '_' or name[13] != '.' or name[16] != '.') return null;
    const digit_indices = [_]usize{ 0, 1, 2, 3, 5, 6, 8, 9, 11, 12, 14, 15, 17, 18 };
    for (digit_indices) |idx| {
        if (!std.ascii.isDigit(name[idx])) return null;
    }
    @memcpy(buf[0..19], name[0..19]);
    buf[10] = ' ';
    buf[13] = ':';
    buf[16] = ':';
    return buf[0..19];
}

/// Formats Unix epoch nanoseconds (UTC) as `YYYY-MM-DD HH:MM` using Howard Hinnant's civil-from-days algorithm.
pub fn formatEpochMinutes(mtime_ns: i128, buf: *[16]u8) []const u8 {
    const secs_i: i64 = @intCast(std.math.clamp(@divFloor(mtime_ns, std.time.ns_per_s), 0, 253_402_300_799));
    const days: i64 = @divFloor(secs_i, 86400);
    const rem: u64 = @intCast(@mod(secs_i, 86400));
    const hour: u64 = rem / 3600;
    const minute: u64 = (rem % 3600) / 60;

    const z = days + 719468;
    const era = @divFloor(if (z >= 0) z else z - 146096, 146097);
    const doe: u64 = @intCast(z - era * 146097);
    const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const y_raw: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const d: u64 = doy - (153 * mp + 2) / 5 + 1;
    const m: u64 = if (mp < 10) mp + 3 else mp - 9;
    const y: u64 = @intCast(y_raw + @as(i64, if (m <= 2) 1 else 0));

    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ y, m, d, hour, minute }) catch "1970-01-01 00:00";
}

fn formatDateLabel(allocator: A, file_name: []const u8, mtime_ns: i128) ![]u8 {
    var fn_buf: [19]u8 = undefined;
    if (parseFilenameTimestamp(file_name, &fn_buf)) |parsed| {
        return allocator.dupe(u8, parsed);
    }
    var ep_buf: [16]u8 = undefined;
    return allocator.dupe(u8, formatEpochMinutes(mtime_ns, &ep_buf));
}

fn entryNewerFirst(_: void, a: Entry, b: Entry) bool {
    if (a.mtime_ns != b.mtime_ns) return a.mtime_ns > b.mtime_ns;
    return std.mem.order(u8, a.file_name, b.file_name) == .gt;
}

pub const InstanceRef = struct {
    id: []const u8,
    name: []const u8,
};

pub fn scanInstances(allocator: A, io: Io, paths: *const instances.Paths, insts: []const InstanceRef) !List {
    var list: std.ArrayList(Entry) = .empty;
    errdefer {
        for (list.items) |e| {
            allocator.free(e.path);
            allocator.free(e.file_name);
            allocator.free(e.instance_id);
            allocator.free(e.instance_name);
            allocator.free(e.date_label);
        }
        list.deinit(allocator);
    }

    for (insts) |inst| {
        const game_dir = paths.instanceDirectory(inst.name) catch continue;
        defer paths.allocator.free(game_dir);
        const dir_path = std.fs.path.join(allocator, &.{ game_dir, "screenshots" }) catch continue;
        defer allocator.free(dir_path);

        var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);

        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            if (!isImageFile(entry.name)) continue;

            const stat = dir.statFile(io, entry.name, .{}) catch continue;
            const mtime_ns: i128 = stat.mtime.nanoseconds;

            const full_path = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
            errdefer allocator.free(full_path);
            const file_name = try allocator.dupe(u8, entry.name);
            errdefer allocator.free(file_name);
            const inst_id = try allocator.dupe(u8, inst.id);
            errdefer allocator.free(inst_id);
            const inst_name = try allocator.dupe(u8, inst.name);
            errdefer allocator.free(inst_name);
            const date_label = try formatDateLabel(allocator, entry.name, mtime_ns);
            errdefer allocator.free(date_label);

            try list.append(allocator, .{
                .path = full_path,
                .file_name = file_name,
                .instance_id = inst_id,
                .instance_name = inst_name,
                .size_bytes = stat.size,
                .mtime_ns = mtime_ns,
                .date_label = date_label,
            });
        }
    }

    std.mem.sort(Entry, list.items, {}, entryNewerFirst);
    return .{
        .allocator = allocator,
        .entries = try list.toOwnedSlice(allocator),
    };
}

pub fn validateNewFileName(name: []const u8) bool {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > 200) return false;
    if (!std.unicode.utf8ValidateSlice(trimmed)) return false;
    if (std.mem.eql(u8, trimmed, ".") or std.mem.eql(u8, trimmed, "..")) return false;
    if (std.mem.indexOfAny(u8, trimmed, "/\\:*?\"<>|\x00") != null) return false;
    return true;
}

/// Renames a screenshot file in-place. Preserves the original extension if the caller omitted one.
/// Returns the newly allocated absolute path.
pub fn renameScreenshot(allocator: A, io: Io, old_path: []const u8, new_name_raw: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, new_name_raw, " \t\r\n");
    if (!validateNewFileName(trimmed)) return error.InvalidScreenshotName;

    const dir_name = std.fs.path.dirname(old_path) orelse return error.InvalidPath;
    const old_ext = std.fs.path.extension(old_path);
    const final_name = if (std.fs.path.extension(trimmed).len == 0 and old_ext.len > 0)
        try std.fmt.allocPrint(allocator, "{s}{s}", .{ trimmed, old_ext })
    else
        try allocator.dupe(u8, trimmed);
    defer allocator.free(final_name);

    const new_path = try std.fs.path.join(allocator, &.{ dir_name, final_name });
    errdefer allocator.free(new_path);

    if (std.mem.eql(u8, old_path, new_path)) return new_path;

    // Refuse overwriting an existing file.
    if (Io.Dir.cwd().statFile(io, new_path, .{})) |_| {
        return error.PathAlreadyExists;
    } else |_| {}

    try Io.Dir.cwd().rename(old_path, Io.Dir.cwd(), new_path, io);
    return new_path;
}

pub fn deleteScreenshot(io: Io, path: []const u8) !void {
    try Io.Dir.cwd().deleteFile(io, path);
}

pub fn copyScreenshotToDir(allocator: A, io: Io, src_path: []const u8, dest_dir: []const u8) ![]u8 {
    const base = std.fs.path.basename(src_path);
    const stem = std.fs.path.stem(base);
    const ext = std.fs.path.extension(base);

    var dest_path = try std.fs.path.join(allocator, &.{ dest_dir, base });
    var found_free = false;
    var suffix: usize = 1;
    while (suffix < 1000) : (suffix += 1) {
        if (Io.Dir.cwd().statFile(io, dest_path, .{})) |_| {
            allocator.free(dest_path);
            const alt_name = try std.fmt.allocPrint(allocator, "{s} ({d}){s}", .{ stem, suffix, ext });
            defer allocator.free(alt_name);
            dest_path = try std.fs.path.join(allocator, &.{ dest_dir, alt_name });
        } else |_| {
            found_free = true;
            break;
        }
    }
    if (!found_free) {
        if (Io.Dir.cwd().statFile(io, dest_path, .{})) |_| {
            allocator.free(dest_path);
            return error.TooManyCopies;
        } else |_| {}
    }
    errdefer allocator.free(dest_path);

    try Io.Dir.cwd().copyFile(src_path, Io.Dir.cwd(), dest_path, io, .{});
    return dest_path;
}

test "parseFilenameTimestamp handles Minecraft default naming" {
    var buf: [19]u8 = undefined;
    const parsed = parseFilenameTimestamp("2026-12-14_04.18.28.png", &buf);
    try std.testing.expect(parsed != null);
    try std.testing.expectEqualStrings("2026-12-14 04:18:28", parsed.?);
    try std.testing.expect(parseFilenameTimestamp("custom_shot.png", &buf) == null);
}

test "formatEpochMinutes formats UTC date cleanly" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("1970-01-01 00:00", formatEpochMinutes(0, &buf));
    // 2026-12-14 00:00:00 UTC = 1797206400 seconds
    const ts: i128 = @as(i128, 1797206400) * std.time.ns_per_s;
    try std.testing.expectEqualStrings("2026-12-14 00:00", formatEpochMinutes(ts, &buf));
}

test "validateNewFileName rejects unsafe names" {
    try std.testing.expect(validateNewFileName("castle_view.png"));
    try std.testing.expect(validateNewFileName("我的基地"));
    try std.testing.expect(!validateNewFileName(""));
    try std.testing.expect(!validateNewFileName(".."));
    try std.testing.expect(!validateNewFileName("a/b.png"));
    try std.testing.expect(!validateNewFileName("a\\b.png"));
}
