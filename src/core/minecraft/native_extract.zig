//! Native ZIP extraction. Transactions are per destination, not per batch.
//! Callers must serialize installs to a destination and own its parent directory.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Task = @import("install_plan.zig").NativeExtraction;
const architecture = @import("native_arch.zig");
pub const ClassicFamily = architecture.ClassicFamily;

/// All entries, including exclusions, consume the byte/member budgets.
/// Extraction shares aggregate budgets across archives at one destination.
/// max_members also bounds canonical/implicit paths in each collision map.
pub const Limits = struct {
    max_archive_bytes: u64 = 256 * 1024 * 1024,
    max_uncompressed_bytes: u64 = 512 * 1024 * 1024,
    max_member_bytes: u64 = 128 * 1024 * 1024,
    max_members: usize = 16384,
    max_path_bytes: usize = 8 * 1024 * 1024,
};

/// Inspect all members without writing files, including modern classpath natives.
pub fn inspect(a: Allocator, io: Io, archive_path: []const u8, cpu_arch: []const u8, cancel: ?*const std.atomic.Value(bool)) !void {
    try inspectWithLimits(a, io, archive_path, cpu_arch, cancel, .{});
}

pub fn inspectWithLimits(a: Allocator, io: Io, archive_path: []const u8, cpu_arch: []const u8, cancel: ?*const std.atomic.Value(bool), limits: Limits) !void {
    try inspectFamilyWithLimits(a, io, archive_path, cpu_arch, cancel, null, limits);
}

pub fn inspectWithFamily(a: Allocator, io: Io, archive_path: []const u8, cpu_arch: []const u8, cancel: ?*const std.atomic.Value(bool), family: ?ClassicFamily) !void {
    try inspectFamilyWithLimits(a, io, archive_path, cpu_arch, cancel, family, .{});
}

fn inspectFamilyWithLimits(a: Allocator, io: Io, archive_path: []const u8, cpu_arch: []const u8, cancel: ?*const std.atomic.Value(bool), family: ?ClassicFamily, limits: Limits) !void {
    var budget: Budget = .{};
    var paths: Paths = .{ .a = a, .limits = limits };
    defer paths.deinit();
    try scanArchive(a, io, null, .{ .archive_path = archive_path, .destination = "", .exclude = &.{}, .classic_family = family }, cpu_arch, cancel, limits, &budget, &paths);
}

/// Borrowed regular file, read positionally from zero; never closed or reopened.
/// The caller retains containment, source stability, and hash verification duties.
pub fn inspectFile(a: Allocator, io: Io, file: Io.File, cpu_arch: []const u8, cancel: ?*const std.atomic.Value(bool)) !void {
    try inspectFileWithFamily(a, io, file, cpu_arch, cancel, null);
}

pub fn inspectFileWithFamily(a: Allocator, io: Io, file: Io.File, cpu_arch: []const u8, cancel: ?*const std.atomic.Value(bool), family: ?ClassicFamily) !void {
    var budget: Budget = .{};
    var paths: Paths = .{ .a = a };
    defer paths.deinit();
    try scanFile(a, io, file, null, .{ .archive_path = "", .destination = "", .exclude = &.{}, .classic_family = family }, cpu_arch, cancel, .{}, &budget, &paths);
}

/// Extract with actual payload CPU checks in the same transaction.
pub fn extractChecked(a: Allocator, io: Io, tasks: []const Task, cpu_arch: []const u8, cancel: ?*const std.atomic.Value(bool)) !void {
    try extractImpl(a, io, tasks, null, null, cpu_arch, cancel);
}

/// sources[i] is the verified archive for tasks[i], held open by the caller.
/// Files are borrowed and read positionally from zero, never closed or reopened.
pub fn extractCheckedFiles(a: Allocator, io: Io, tasks: []const Task, sources: []const Io.File, cpu_arch: []const u8, cancel: ?*const std.atomic.Value(bool)) !void {
    if (sources.len != tasks.len) return error.InvalidNativeSources;
    try extractImpl(a, io, tasks, sources, null, cpu_arch, cancel);
}

/// original_stats[i] must precede the caller's hash and inspection of sources[i].
/// Validate unchanged borrowed sources until publication commits, retaining the
/// previous output for rollback. This is not a source-hash or path-binding proof.
pub fn extractCheckedFilesWithStats(a: Allocator, io: Io, tasks: []const Task, sources: []const Io.File, original_stats: []const Io.File.Stat, cpu_arch: []const u8, cancel: ?*const std.atomic.Value(bool)) !void {
    if (sources.len != tasks.len or original_stats.len != tasks.len) return error.InvalidNativeSources;
    try extractImpl(a, io, tasks, sources, original_stats, cpu_arch, cancel);
}

/// Merge archives sharing a destination into a fresh tree, then publish it.
/// Existing directories are backed up until publication succeeds. A crash during
/// replacement may leave the destination absent and a .native-stage-* backup;
/// it never exposes a partially extracted destination. A failed rollback retains
/// that backup for recovery. No shell or external archive program is used.
pub fn extract(a: Allocator, io: Io, tasks: []const Task, cancel: ?*const std.atomic.Value(bool)) !void {
    try extractImpl(a, io, tasks, null, null, null, cancel);
}

fn extractImpl(a: Allocator, io: Io, tasks: []const Task, sources: ?[]const Io.File, original_stats: ?[]const Io.File.Stat, cpu_arch: ?[]const u8, cancel: ?*const std.atomic.Value(bool)) !void {
    try checkSources(io, sources, original_stats, cancel);
    for (tasks, 0..) |task, i| {
        try checkCancel(cancel);
        var seen = false;
        for (tasks[0..i]) |prior| {
            if (std.mem.eql(u8, prior.destination, task.destination)) {
                seen = true;
                break;
            }
        }
        if (!seen) try extractDestination(a, io, tasks, sources, original_stats, task.destination, cpu_arch, cancel);
    }
}

fn checkSources(io: Io, sources: ?[]const Io.File, original_stats: ?[]const Io.File.Stat, cancel: ?*const std.atomic.Value(bool)) !void {
    const originals = original_stats orelse return;
    const files = sources.?;
    try checkCancel(cancel);
    for (files, originals) |file, before| {
        try checkCancel(cancel);
        const after = try file.stat(io);
        if (before.kind != .file or before.nlink != 1 or
            after.kind != before.kind or after.nlink != before.nlink or
            after.inode != before.inode or after.size != before.size or
            after.mtime.nanoseconds != before.mtime.nanoseconds or
            after.ctime.nanoseconds != before.ctime.nanoseconds) return error.NativeSourceChanged;
    }
    try checkCancel(cancel);
}

fn rollbackPublication(io: Io, parent: Io.Dir, stage: Io.Dir, base: []const u8, had_previous: bool, published: bool, retain_backup: *bool) !void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    if (published) parent.renamePreserve(base, stage, "new", io) catch {
        retain_backup.* = true;
        return error.NativeRollbackFailed;
    };
    if (had_previous) stage.renamePreserve("old", parent, base, io) catch {
        retain_backup.* = true;
        return error.NativeRollbackFailed;
    };
}

fn checkCancel(cancel: ?*const std.atomic.Value(bool)) !void {
    if (cancel) |flag| if (flag.load(.acquire)) return error.Canceled;
}

// Let the host path parser own drive/UNC roots; descend using no-follow handles.
fn openParent(io: Io, path: []const u8) !Io.Dir {
    var parts = std.fs.path.componentIterator(path);
    var dir = if (parts.root()) |root|
        try @import("../worlds_tree.zig").openAbsolute(io, root)
    else
        try Io.Dir.cwd().openDir(io, ".", .{ .follow_symlinks = false });
    errdefer dir.close(io);
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part.name, ".")) continue;
        try safeName(part.name);
        dir.createDir(io, part.name, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const next = try dir.openDir(io, part.name, .{ .follow_symlinks = false });
        dir.close(io);
        dir = next;
    }
    return dir;
}

fn extractDestination(a: Allocator, io: Io, tasks: []const Task, sources: ?[]const Io.File, original_stats: ?[]const Io.File.Stat, destination: []const u8, cpu_arch: ?[]const u8, cancel: ?*const std.atomic.Value(bool)) !void {
    if (destination.len == 0 or std.fs.path.isSep(destination[destination.len - 1])) return error.UnsafePath;
    const base = std.fs.path.basename(destination);
    try safeName(base);
    var parent = try openParent(io, std.fs.path.dirname(destination) orelse ".");
    defer parent.close(io);
    // Refuse symlinks and non-directories instead of replacing unrelated files.
    const old_stat = parent.statFile(io, base, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (old_stat) |s| if (s.kind != .directory) return error.UnsafeDestination;
    var random: [16]u8 = undefined;
    io.random(&random);
    const stage_name = try std.fmt.allocPrint(a, ".native-stage-{x}", .{random});
    defer a.free(stage_name);
    try parent.createDir(io, stage_name, .default_dir);
    var retain_backup = false;
    defer if (!retain_backup) parent.deleteTree(io, stage_name) catch {};
    var stage = try parent.openDir(io, stage_name, .{ .follow_symlinks = false });
    defer stage.close(io);
    try stage.createDir(io, "new", .default_dir);
    {
        var output = try stage.openDir(io, "new", .{});
        defer output.close(io);
        var paths: Paths = .{ .a = a };
        defer paths.deinit();
        var budget: Budget = .{};
        for (tasks, 0..) |task, i| if (std.mem.eql(u8, task.destination, destination)) {
            if (sources) |files| {
                try scanFile(a, io, files[i], output, task, cpu_arch, cancel, .{}, &budget, &paths);
            } else {
                try scanArchive(a, io, output, task, cpu_arch, cancel, .{}, &budget, &paths);
            }
        };
    }
    try checkCancel(cancel);
    try checkSources(io, sources, original_stats, cancel);
    if (old_stat != null) try parent.renamePreserve(base, stage, "old", io);
    checkCancel(cancel) catch |err| {
        try rollbackPublication(io, parent, stage, base, old_stat != null, false, &retain_backup);
        return err;
    };
    checkSources(io, sources, original_stats, cancel) catch |err| {
        try rollbackPublication(io, parent, stage, base, old_stat != null, false, &retain_backup);
        return err;
    };
    stage.renamePreserve("new", parent, base, io) catch |err| {
        try rollbackPublication(io, parent, stage, base, old_stat != null, false, &retain_backup);
        return err;
    };
    checkSources(io, sources, original_stats, cancel) catch |err| {
        try rollbackPublication(io, parent, stage, base, old_stat != null, true, &retain_backup);
        return err;
    };
}

fn safeName(name: []const u8) !void {
    if (!std.unicode.utf8ValidateSlice(name) or name.len == 0 or name[0] == '/' or std.mem.indexOfAny(u8, name, "\\:\x00") != null) return error.UnsafePath;
    const trimmed = if (name[name.len - 1] == '/') name[0 .. name.len - 1] else name;
    var parts = std.mem.splitScalar(u8, trimmed, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.UnsafePath;
        if (part[part.len - 1] == '.' or part[part.len - 1] == ' ') return error.UnsafePath;
        var codepoints = std.unicode.Utf8View.initUnchecked(part).iterator();
        while (codepoints.nextCodepoint()) |cp| {
            if (cp < 32 or (cp >= 127 and cp <= 159)) return error.UnsafePath;
            if (cp < 128 and std.mem.indexOfScalar(u8, "<>\"|?*", @intCast(cp)) != null) return error.UnsafePath;
        }
        const stem = std.mem.trimEnd(u8, part[0 .. std.mem.indexOfScalar(u8, part, '.') orelse part.len], " ");
        for ([_][]const u8{ "con", "prn", "aux", "nul", "clock$", "conin$", "conout$" }) |reserved| if (std.ascii.eqlIgnoreCase(stem, reserved)) return error.UnsafePath;
        if (stem.len >= 4 and (std.ascii.eqlIgnoreCase(stem[0..3], "com") or std.ascii.eqlIgnoreCase(stem[0..3], "lpt"))) {
            if (stem.len == 4 and stem[3] >= '1' and stem[3] <= '9') return error.UnsafePath;
            if (stem.len == 5 and stem[3] == 0xc2 and (stem[4] == 0xb9 or stem[4] == 0xb2 or stem[4] == 0xb3)) return error.UnsafePath;
        }
    }
}

const Budget = struct { bytes: u64 = 0, members: usize = 0 };
const Paths = struct {
    const Kind = enum { file, implicit_dir, explicit_dir };
    a: Allocator,
    map: std.StringHashMapUnmanaged(Kind) = .empty,
    limits: Limits = .{},
    bytes: usize = 0,

    fn deinit(self: *Paths) void {
        var it = self.map.keyIterator();
        while (it.next()) |key| self.a.free(key.*);
        self.map.deinit(self.a);
    }

    fn add(self: *Paths, name: []const u8, merge_dirs: bool) !void {
        const directory = name[name.len - 1] == '/';
        const path = if (directory) name[0 .. name.len - 1] else name;
        const key = try self.a.dupe(u8, path);
        defer self.a.free(key);
        for (key) |*c| c.* = std.ascii.toLower(c.*);
        for (key, 0..) |c, i| {
            if (c != '/' and i != key.len - 1) continue;
            const prefix = if (c == '/') key[0..i] else key;
            const final = c != '/';
            const kind: Kind = if (!final) .implicit_dir else if (directory) .explicit_dir else .file;
            if (self.map.getPtr(prefix)) |existing| {
                if (existing.* == .file or (final and kind == .file) or (final and existing.* == .explicit_dir and !merge_dirs)) return error.PathAlreadyExists;
                if (final) existing.* = .explicit_dir;
            } else {
                if (self.map.count() >= self.limits.max_members or prefix.len > self.limits.max_path_bytes -| self.bytes) return error.NativeArchiveLimitExceeded;
                const owned = try self.a.dupe(u8, prefix);
                errdefer self.a.free(owned);
                try self.map.put(self.a, owned, kind);
                self.bytes += prefix.len;
            }
        }
    }
};

// Reject link-carrying Unix extensions rather than trusting only mode bits.
fn checkExtra(extra: []const u8) !void {
    var pos: usize = 0;
    while (pos < extra.len) {
        if (extra.len - pos < 4) return error.ZipBadExtraFieldSize;
        const id = std.mem.readInt(u16, extra[pos..][0..2], .little);
        const size = std.mem.readInt(u16, extra[pos + 2 ..][0..2], .little);
        pos += 4;
        if (size > extra.len - pos) return error.ZipBadExtraFieldSize;
        if (id == 0x000d or id == 0x756e) return error.UnsafeArchiveEntry;
        pos += size;
    }
}

fn readChecked(reader: *Io.Reader, data: []u8, cancel: ?*const std.atomic.Value(bool)) !void {
    var offset: usize = 0;
    while (offset < data.len) {
        try checkCancel(cancel);
        const end = @min(data.len, offset + 8192);
        try reader.readSliceAll(data[offset..end]);
        offset = end;
    }
    try checkCancel(cancel);
}

fn scanArchive(a: Allocator, io: Io, output: ?Io.Dir, task: Task, cpu_arch: ?[]const u8, cancel: ?*const std.atomic.Value(bool), limits: Limits, budget: *Budget, output_paths: *Paths) !void {
    try checkCancel(cancel);
    const file = try Io.Dir.cwd().openFile(io, task.archive_path, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io);
    try scanFile(a, io, file, output, task, cpu_arch, cancel, limits, budget, output_paths);
}

fn scanFile(a: Allocator, io: Io, file: Io.File, output: ?Io.Dir, task: Task, cpu_arch: ?[]const u8, cancel: ?*const std.atomic.Value(bool), limits: Limits, budget: *Budget, output_paths: *Paths) !void {
    try checkCancel(cancel);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.UnsafeArchive;
    if (stat.size > limits.max_archive_bytes) return error.NativeArchiveLimitExceeded;
    var buffer: [8192]u8 = undefined;
    var reader = file.reader(io, &buffer);
    reader.mode = .positional_simple;
    reader.size = stat.size;
    var iterator = try std.zip.Iterator.init(&reader);
    if (iterator.cd_record_count > limits.max_members) return error.NativeArchiveLimitExceeded;
    if (iterator.cd_zip_offset > stat.size or iterator.cd_size > stat.size - iterator.cd_zip_offset) return error.ZipSizeMismatch;
    var names: [std.fs.max_path_bytes]u8 = undefined;
    var local_names: [std.fs.max_path_bytes]u8 = undefined;
    var extra: [std.math.maxInt(u16)]u8 = undefined;
    var archive_paths: Paths = .{ .a = a, .limits = limits };
    defer archive_paths.deinit();
    const Span = struct { start: u64, end: u64 };
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(a);
    var classic: ?architecture.ClassicInventory = if (task.classic_family) |family| .{ .family = family } else null;
    while (true) {
        try checkCancel(cancel);
        if (iterator.cd_record_offset > iterator.cd_size or (iterator.cd_record_index < iterator.cd_record_count and iterator.cd_size - iterator.cd_record_offset < @sizeOf(std.zip.CentralDirectoryFileHeader))) return error.ZipSizeMismatch;
        const entry = try iterator.next() orelse break;
        if (budget.members >= limits.max_members or entry.uncompressed_size > limits.max_member_bytes or entry.compressed_size > limits.max_member_bytes or entry.uncompressed_size > std.math.maxInt(usize) or entry.compressed_size > std.math.maxInt(usize) or entry.uncompressed_size > limits.max_uncompressed_bytes -| budget.bytes) return error.NativeArchiveLimitExceeded;
        budget.members += 1;
        budget.bytes += entry.uncompressed_size;
        if (entry.filename_len > names.len) return error.UnsafePath;
        try reader.seekTo(entry.header_zip_offset);
        const header = try reader.interface.takeStruct(std.zip.CentralDirectoryFileHeader, .little);
        const name = names[0..entry.filename_len];
        try readChecked(&reader.interface, name, cancel);
        try safeName(name);
        try archive_paths.add(name, false);
        try readChecked(&reader.interface, extra[0..header.extra_len], cancel);
        try checkExtra(extra[0..header.extra_len]);
        const directory = name[name.len - 1] == '/';
        const kind = (header.external_file_attributes >> 16) & 0xf000;
        if (kind != 0 and kind != 0x8000 and kind != 0x4000) return error.UnsafeArchiveEntry;
        if ((kind != 0 and (kind == 0x4000) != directory) or (header.external_file_attributes & 0x10 != 0 and !directory)) return error.UnsafeArchiveEntry;
        if (header.external_file_attributes & 0x408 != 0) return error.UnsafeArchiveEntry;
        if (entry.flags.encrypted) return error.UnsafeArchiveEntry;
        if (entry.compression_method != .store and entry.compression_method != .deflate) return error.UnsupportedCompressionMethod;
        if (entry.compression_method == .store and entry.compressed_size != entry.uncompressed_size) return error.ZipSizeMismatch;
        if (directory and entry.uncompressed_size != 0) return error.ZipBadDirectorySize;

        if (entry.file_offset > iterator.cd_zip_offset or iterator.cd_zip_offset - entry.file_offset < @sizeOf(std.zip.LocalFileHeader)) return error.ZipSizeMismatch;
        try reader.seekTo(entry.file_offset);
        const local = try reader.interface.takeStruct(std.zip.LocalFileHeader, .little);
        if (!std.mem.eql(u8, &local.signature, &std.zip.local_file_header_sig) or local.filename_len != name.len or local.compression_method != entry.compression_method or @as(u16, @bitCast(local.flags)) != @as(u16, @bitCast(entry.flags)) or local.version_needed_to_extract != entry.version_needed_to_extract) return error.ZipHeaderMismatch;
        if (local.crc32 != 0 and local.crc32 != entry.crc32) return error.ZipHeaderMismatch;
        if (local.compressed_size != 0 and local.compressed_size != 0xffffffff and local.compressed_size != entry.compressed_size) return error.ZipSizeMismatch;
        if (local.uncompressed_size != 0 and local.uncompressed_size != 0xffffffff and local.uncompressed_size != entry.uncompressed_size) return error.ZipSizeMismatch;
        try readChecked(&reader.interface, local_names[0..local.filename_len], cancel);
        if (!std.mem.eql(u8, name, local_names[0..local.filename_len])) return error.ZipHeaderMismatch;
        try readChecked(&reader.interface, extra[0..local.extra_len], cancel);
        try checkExtra(extra[0..local.extra_len]);
        try checkLocalSizes(local, entry, extra[0..local.extra_len]);
        const data_offset = entry.file_offset + @sizeOf(std.zip.LocalFileHeader) + local.filename_len + local.extra_len;
        if (data_offset > stat.size or entry.compressed_size > stat.size - data_offset or data_offset + entry.compressed_size > iterator.cd_zip_offset) return error.ZipSizeMismatch;
        try spans.append(a, .{ .start = entry.file_offset, .end = data_offset + entry.compressed_size });
        const compressed = try a.alloc(u8, @intCast(entry.compressed_size));
        defer a.free(compressed);
        try readChecked(&reader.interface, compressed, cancel);
        const payload = try a.alloc(u8, @intCast(entry.uncompressed_size));
        defer a.free(payload);
        if (entry.compression_method == .store) {
            var source: Io.Reader = .fixed(compressed);
            try readChecked(&source, payload, cancel);
        } else {
            var source: Io.Reader = .fixed(compressed);
            var window: [std.compress.flate.max_window_len]u8 = undefined;
            var decompressor: std.compress.flate.Decompress = .init(&source, .raw, &window);
            try readChecked(&decompressor.reader, payload, cancel);
            var overflow: [1]u8 = undefined;
            if (try decompressor.reader.readSliceShort(&overflow) != 0) return error.ZipSizeMismatch;
            if (source.seek != compressed.len) return error.ZipSizeMismatch;
        }
        try checkCancel(cancel);
        var crc = std.hash.Crc32.init();
        var crc_offset: usize = 0;
        while (crc_offset < payload.len) {
            try checkCancel(cancel);
            const end = @min(payload.len, crc_offset + 8192);
            crc.update(payload[crc_offset..end]);
            crc_offset = end;
        }
        if (crc.final() != entry.crc32) return error.ZipCrcMismatch;
        var compatible = true;
        if (!directory) if (cpu_arch) |arch| {
            if (classic) |*inventory| {
                compatible = try inventory.validateMember(payload, name, arch, cancel);
            } else {
                try architecture.validateChecked(payload, name, arch, cancel);
            }
        };
        var excluded = false;
        for (task.exclude) |prefix| if (std.mem.startsWith(u8, name, prefix)) {
            excluded = true;
            break;
        };
        if (excluded or !compatible) continue;
        try output_paths.add(name, true);
        if (output) |dest| {
            if (directory) {
                try dest.createDirPath(io, name[0 .. name.len - 1]);
            } else {
                if (std.fs.path.dirname(name)) |parent| try dest.createDirPath(io, parent);
                const out = try dest.createFile(io, name, .{ .exclusive = true });
                defer out.close(io);
                var out_buffer: [8192]u8 = undefined;
                var writer = out.writer(io, &out_buffer);
                var offset: usize = 0;
                while (offset < payload.len) {
                    try checkCancel(cancel);
                    const end = @min(payload.len, offset + 8192);
                    try writer.interface.writeAll(payload[offset..end]);
                    offset = end;
                }
                try writer.end();
            }
        }
        try checkCancel(cancel);
    }
    try checkCancel(cancel);
    std.mem.sort(Span, spans.items, {}, struct {
        fn lessThan(_: void, lhs: Span, rhs: Span) bool {
            return lhs.start < rhs.start;
        }
    }.lessThan);
    for (spans.items, 0..) |span, i| {
        try checkCancel(cancel);
        if (i > 0 and span.start < spans.items[i - 1].end) return error.ZipSizeMismatch;
    }
    if (cpu_arch) |arch| if (classic) |inventory| try inventory.complete(arch);
}

fn checkLocalSizes(local: std.zip.LocalFileHeader, entry: std.zip.Iterator.Entry, extra: []const u8) !void {
    var uncompressed: u64 = local.uncompressed_size;
    var compressed: u64 = local.compressed_size;
    var pos: usize = 0;
    while (pos < extra.len) {
        const id = std.mem.readInt(u16, extra[pos..][0..2], .little);
        const size = std.mem.readInt(u16, extra[pos + 2 ..][0..2], .little);
        pos += 4;
        if (id == 1) {
            var data = extra[pos .. pos + size];
            if (uncompressed == 0xffffffff) {
                if (data.len < 8) return error.ZipSizeMismatch;
                uncompressed = std.mem.readInt(u64, data[0..8], .little);
                data = data[8..];
            }
            if (compressed == 0xffffffff) {
                if (data.len < 8) return error.ZipSizeMismatch;
                compressed = std.mem.readInt(u64, data[0..8], .little);
            }
        }
        pos += size;
    }
    const descriptor = @as(u16, @bitCast(local.flags)) & 8 != 0;
    if ((!descriptor or uncompressed != 0) and uncompressed != entry.uncompressed_size) return error.ZipSizeMismatch;
    if ((!descriptor or compressed != 0) and compressed != entry.compressed_size) return error.ZipSizeMismatch;
    if (!descriptor and local.crc32 != entry.crc32) return error.ZipHeaderMismatch;
}

test "reject unsafe archive names" {
    for ([_][]const u8{ "", "/native.so", "../x", "a/../b", "a\\b", "C:x", "a//b", "a/./b", "nul.dll", "a. ", "x\x00y" }) |name| try std.testing.expectError(error.UnsafePath, safeName(name));
    try safeName("linux/x64/native.so");
    try safeName("META-INF/");
    try safeName("中文目录/库.so");
    for ([_][]const u8{ "a\x1fb", "a\x7fb", "a\xc2\x80b", "a\xc2\x9fb", "\xff", "COM¹", "LPT².dll", "CON .json", "clock$.json", "CONIN$", "CONOUT$" }) |name| try std.testing.expectError(error.UnsafePath, safeName(name));
}

const Fixture = struct {
    name: []const u8,
    data: []const u8 = "native",
    attributes: u32 = 0x81a40000,
    deflate: bool = false,
    bad_crc: bool = false,
    extra: []const u8 = &.{},
    declared_size: ?u32 = null,
};

// Small entirely in-process ZIP writer. Deflate uses a final uncompressed block.
fn fixtureZip(a: Allocator, entries: []const Fixture) ![]u8 {
    var storage: [16384]u8 = undefined;
    var w: Io.Writer = .fixed(&storage);
    var offsets: [32]u32 = undefined;
    for (entries, 0..) |entry, i| {
        offsets[i] = @intCast(w.end);
        var h = std.mem.zeroes(std.zip.LocalFileHeader);
        h.signature = std.zip.local_file_header_sig;
        h.version_needed_to_extract = 20;
        h.compression_method = if (entry.deflate) .deflate else .store;
        h.crc32 = std.hash.Crc32.hash(entry.data) ^ @as(u32, if (entry.bad_crc) 1 else 0);
        h.uncompressed_size = entry.declared_size orelse @intCast(entry.data.len);
        h.compressed_size = @as(u32, @intCast(entry.data.len)) + @as(u32, if (entry.deflate) 5 else 0);
        h.extra_len = @intCast(entry.extra.len);
        h.filename_len = @intCast(entry.name.len);
        try w.writeStruct(h, .little);
        try w.writeAll(entry.name);
        try w.writeAll(entry.extra);
        if (entry.deflate) {
            try w.writeByte(1);
            try w.writeInt(u16, @intCast(entry.data.len), .little);
            try w.writeInt(u16, ~@as(u16, @intCast(entry.data.len)), .little);
        }
        try w.writeAll(entry.data);
    }
    const cd_offset = w.end;
    for (entries, 0..) |entry, i| {
        var h = std.mem.zeroes(std.zip.CentralDirectoryFileHeader);
        h.signature = std.zip.central_file_header_sig;
        h.version_made_by = 0x0314;
        h.version_needed_to_extract = 20;
        h.compression_method = if (entry.deflate) .deflate else .store;
        h.crc32 = std.hash.Crc32.hash(entry.data) ^ @as(u32, if (entry.bad_crc) 1 else 0);
        h.uncompressed_size = entry.declared_size orelse @intCast(entry.data.len);
        h.compressed_size = @as(u32, @intCast(entry.data.len)) + @as(u32, if (entry.deflate) 5 else 0);
        h.extra_len = @intCast(entry.extra.len);
        h.filename_len = @intCast(entry.name.len);
        h.external_file_attributes = entry.attributes;
        h.local_file_header_offset = offsets[i];
        try w.writeStruct(h, .little);
        try w.writeAll(entry.name);
        try w.writeAll(entry.extra);
    }
    var end = std.mem.zeroes(std.zip.EndRecord);
    end.signature = std.zip.end_record_sig;
    end.record_count_disk = @intCast(entries.len);
    end.record_count_total = @intCast(entries.len);
    end.central_directory_offset = @intCast(cd_offset);
    end.central_directory_size = @intCast(w.end - cd_offset);
    try w.writeStruct(end, .little);
    return a.dupe(u8, w.buffered());
}

fn expectFile(dir: Io.Dir, path: []const u8, expected: []const u8) !void {
    const f = try dir.openFile(std.testing.io, path, .{});
    defer f.close(std.testing.io);
    var buf: [128]u8 = undefined;
    var r = f.reader(std.testing.io, &.{});
    const n = try r.interface.readSliceShort(&buf);
    try std.testing.expectEqualStrings(expected, buf[0..n]);
}

test "merge stored and deflated archives, exclude prefixes, replace old destination" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const archive1 = try std.fs.path.join(a, &.{ root, "one.zip" });
    defer a.free(archive1);
    const archive2 = try std.fs.path.join(a, &.{ root, "two.zip" });
    defer a.free(archive2);
    const destination = try std.fs.path.join(a, &.{ root, "nested", "natives" });
    defer a.free(destination);
    const zip1 = try fixtureZip(a, &.{ .{ .name = "lib/a.so" }, .{ .name = "META-INF/", .data = "", .attributes = 0x41ed0010 }, .{ .name = "META-INF/signature" } });
    defer a.free(zip1);
    const zip2 = try fixtureZip(a, &.{.{ .name = "lib/b.so", .data = "deflated", .deflate = true }});
    defer a.free(zip2);
    try tmp.dir.writeFile(io, .{ .sub_path = "one.zip", .data = zip1 });
    try tmp.dir.writeFile(io, .{ .sub_path = "two.zip", .data = zip2 });
    try tmp.dir.createDirPath(io, "nested/natives");
    try tmp.dir.writeFile(io, .{ .sub_path = "nested/natives/stale", .data = "old" });
    const tasks = [_]Task{
        .{ .archive_path = archive1, .destination = destination, .exclude = &.{"META-INF/"} },
        .{ .archive_path = archive2, .destination = destination, .exclude = &.{} },
    };
    try extract(a, io, &tasks, null);
    try expectFile(tmp.dir, "nested/natives/lib/a.so", "native");
    try expectFile(tmp.dir, "nested/natives/lib/b.so", "deflated");
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "nested/natives/stale", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "nested/natives/META-INF", .{}));
    // A second install exercises replacement, not just publication to an empty path.
    try extract(a, io, &tasks, null);
}

test "unsafe members, symlink and corrupt CRC preserve previous installation" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const archive = try std.fs.path.join(a, &.{ root, "bad.zip" });
    defer a.free(archive);
    const destination = try std.fs.path.join(a, &.{ root, "natives" });
    defer a.free(destination);
    try tmp.dir.createDir(io, "natives", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "natives/old", .data = "keep" });
    const task: Task = .{ .archive_path = archive, .destination = destination, .exclude = &.{} };
    const cases = [_]struct { entry: Fixture, err: anyerror }{
        .{ .entry = .{ .name = "../escape" }, .err = error.UnsafePath },
        .{ .entry = .{ .name = "/absolute" }, .err = error.UnsafePath },
        .{ .entry = .{ .name = "x\\y" }, .err = error.UnsafePath },
        .{ .entry = .{ .name = "C:drive" }, .err = error.UnsafePath },
        .{ .entry = .{ .name = "link", .attributes = 0xa1ff0000 }, .err = error.UnsafeArchiveEntry },
        .{ .entry = .{ .name = "fifo", .attributes = 0x11a40000 }, .err = error.UnsafeArchiveEntry },
        .{ .entry = .{ .name = "bad.so", .bad_crc = true }, .err = error.ZipCrcMismatch },
    };
    for (cases) |case| {
        const zip = try fixtureZip(a, &.{ .{ .name = "partial.so" }, case.entry });
        defer a.free(zip);
        try tmp.dir.writeFile(io, .{ .sub_path = "bad.zip", .data = zip });
        try std.testing.expectError(case.err, extract(a, io, &.{task}, null));
        try expectFile(tmp.dir, "natives/old", "keep");
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "natives/partial.so", .{}));
    }
    var cancel: std.atomic.Value(bool) = .init(true);
    try std.testing.expectError(error.Canceled, extract(a, io, &.{task}, &cancel));
    try expectFile(tmp.dir, "natives/old", "keep");
}

test "failed new install leaves no published tree and duplicate files fail closed" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const archive = try std.fs.path.join(a, &.{ root, "bad.zip" });
    defer a.free(archive);
    const destination = try std.fs.path.join(a, &.{ root, "natives" });
    defer a.free(destination);
    const task: Task = .{ .archive_path = archive, .destination = destination, .exclude = &.{} };
    const duplicate = try fixtureZip(a, &.{ .{ .name = "same.so" }, .{ .name = "same.so" } });
    defer a.free(duplicate);
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.zip", .data = duplicate });
    try std.testing.expectError(error.PathAlreadyExists, extract(a, io, &.{task}, null));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "natives", .{}));
    // Truncating the end record must fail without publishing a directory.
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.zip", .data = duplicate[0 .. duplicate.len - 10] });
    if (extract(a, io, &.{task}, null)) |_| return error.ExpectedZipFailure else |_| {}
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "natives", .{}));
    var it = tmp.dir.iterate();
    while (try it.next(io)) |entry| try std.testing.expect(!std.mem.startsWith(u8, entry.name, ".native-stage-"));
}

test "destination and ancestor symlinks cannot redirect extraction" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const archive = try std.fs.path.join(a, &.{ root, "good.zip" });
    defer a.free(archive);
    const zip = try fixtureZip(a, &.{.{ .name = "native.so" }});
    defer a.free(zip);
    try tmp.dir.writeFile(io, .{ .sub_path = "good.zip", .data = zip });
    try tmp.dir.createDir(io, "outside", .default_dir);
    try tmp.dir.symLink(io, "outside", "link", .{ .is_directory = true });
    for ([_][]const u8{ "link", "link/natives" }) |relative| {
        const destination = try std.fs.path.join(a, &.{ root, relative });
        defer a.free(destination);
        if (extract(a, io, &.{.{ .archive_path = archive, .destination = destination, .exclude = &.{} }}, null)) |_| return error.ExpectedSymlinkFailure else |_| {}
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "outside/native.so", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "outside/natives", .{}));
}

fn elfFixture(machine: u16) [64]u8 {
    var data: [64]u8 = @splat(0);
    @memcpy(data[0..4], "\x7fELF");
    data[4] = 2;
    data[5] = 1;
    data[6] = 1;
    std.mem.writeInt(u16, data[16..18], 3, .little);
    std.mem.writeInt(u16, data[18..20], machine, .little);
    std.mem.writeInt(u32, data[20..24], 1, .little);
    std.mem.writeInt(u16, data[52..54], 64, .little);
    return data;
}

fn peFixture(machine: u16) [200]u8 {
    var data: [200]u8 = @splat(0);
    @memcpy(data[0..2], "MZ");
    std.mem.writeInt(u32, data[60..64], 64, .little);
    @memcpy(data[64..68], "PE\x00\x00");
    std.mem.writeInt(u16, data[68..70], machine, .little);
    std.mem.writeInt(u16, data[84..86], 112, .little);
    std.mem.writeInt(u16, data[88..90], 0x20b, .little);
    return data;
}

fn machFixture(machine: u32, endian: std.builtin.Endian) [32]u8 {
    var data: [32]u8 = @splat(0);
    std.mem.writeInt(u32, data[0..4], 0xfeedfacf, endian);
    std.mem.writeInt(u32, data[4..8], machine, endian);
    std.mem.writeInt(u32, data[12..16], 6, endian);
    return data;
}

fn fatFixture(wide: bool, endian: std.builtin.Endian) [136]u8 {
    var data: [136]u8 = @splat(0);
    std.mem.writeInt(u32, data[0..4], if (wide) 0xcafebabf else 0xcafebabe, endian);
    std.mem.writeInt(u32, data[4..8], 2, endian);
    const record: usize = if (wide) 32 else 20;
    for ([_]u32{ 0x01000007, 0x0100000c }, 0..) |machine, i| {
        const p = 8 + i * record;
        const off = 72 + i * 32;
        std.mem.writeInt(u32, data[p..][0..4], machine, endian);
        if (wide) {
            std.mem.writeInt(u64, data[p + 8 ..][0..8], off, endian);
            std.mem.writeInt(u64, data[p + 16 ..][0..8], 32, endian);
        } else {
            std.mem.writeInt(u32, data[p + 8 ..][0..4], @intCast(off), endian);
            std.mem.writeInt(u32, data[p + 12 ..][0..4], 32, endian);
        }
        @memcpy(data[off..][0..32], &machFixture(machine, endian));
    }
    return data;
}

