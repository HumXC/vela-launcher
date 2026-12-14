//! Main-thread owner for asynchronous screenshot index scanning across configured instances,
//! plus file mutations (rename, delete, batch export) and OS file-manager reveal / clipboard actions.
const std = @import("std");
const builtin = @import("builtin");
const config = @import("../core/config.zig");
const instances = @import("../core/instances.zig");
const screenshots = @import("../core/screenshots.zig");
const worlds_manager = @import("worlds_manager.zig");

const A = std.mem.Allocator;
const Io = std.Io;

pub const Snapshot = struct {
    entries: []const screenshots.Entry = &.{},
    loaded: bool = false,
    scanning: bool = false,
    generation: u64 = 0,
};

const ScanJob = struct {
    allocator: A,
    io: Io,
    paths: *const instances.Paths,
    refs: []screenshots.InstanceRef,
    done: *std.atomic.Value(bool),
    result_slot: *?screenshots.List,

    fn deinitRefs(self: *ScanJob) void {
        for (self.refs) |r| {
            self.allocator.free(r.id);
            self.allocator.free(r.name);
        }
        self.allocator.free(self.refs);
    }

    fn run(self: *ScanJob) void {
        defer {
            self.deinitRefs();
            self.allocator.destroy(self);
        }
        const scanned = screenshots.scanInstances(self.allocator, self.io, self.paths, self.refs) catch null;
        self.result_slot.* = scanned;
        self.done.store(true, .release);
    }
};

pub const Manager = struct {
    allocator: A,
    io: Io,
    paths: *const instances.Paths,
    list: screenshots.List,
    loaded: bool = false,
    scanning: bool = false,
    pending_rescan: bool = false,
    observed_fingerprint: u64 = 0,
    generation: u64 = 0,
    scan_thread: ?std.Thread = null,
    scan_done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    scan_result: ?screenshots.List = null,

    pub fn init(allocator: A, io: Io, paths: *const instances.Paths) Manager {
        return .{
            .allocator = allocator,
            .io = io,
            .paths = paths,
            .list = .{ .allocator = allocator },
        };
    }

    pub fn deinit(self: *Manager) void {
        if (self.scan_thread) |t| {
            t.join();
            self.scan_thread = null;
        }
        if (self.scan_result) |*res| {
            res.deinit();
            self.scan_result = null;
        }
        self.list.deinit();
    }

    pub fn snapshot(self: *const Manager) Snapshot {
        return .{
            .entries = self.list.entries,
            .loaded = self.loaded,
            .scanning = self.scanning,
            .generation = self.generation,
        };
    }

    fn docFingerprint(doc: *const config.Document) u64 {
        var hash = std.hash.Wyhash.init(0);
        for (doc.instances) |inst| {
            hash.update(inst.id);
            hash.update(&[_]u8{0});
            hash.update(inst.name);
            hash.update(&[_]u8{0});
        }
        return hash.final();
    }

    pub fn ensureLoaded(self: *Manager, doc: *const config.Document) void {
        if (builtin.is_test) return;
        const fp = docFingerprint(doc);
        if (!self.loaded) {
            if (!self.scanning) {
                self.observed_fingerprint = fp;
                self.startScan(doc);
            }
            return;
        }
        if (fp != self.observed_fingerprint) {
            self.observed_fingerprint = fp;
            self.refresh(doc);
        }
    }

    pub fn refresh(self: *Manager, doc: *const config.Document) void {
        if (builtin.is_test) return;
        if (self.scanning) {
            self.pending_rescan = true;
            return;
        }
        self.startScan(doc);
    }

    /// Joins completed background scan and updates the published screenshot list.
    /// Returns true if the list changed.
    pub fn tick(self: *Manager, doc: *const config.Document) bool {
        if (!self.scanning) return false;
        if (!self.scan_done.load(.acquire)) return false;

        if (self.scan_thread) |t| {
            t.join();
            self.scan_thread = null;
        }
        self.scanning = false;
        self.scan_done.store(false, .monotonic);

        if (self.scan_result) |res| {
            self.list.deinit();
            self.list = res;
            self.scan_result = null;
            self.loaded = true;
            self.generation +%= 1;
        } else {
            self.loaded = true;
        }

        if (self.pending_rescan) {
            self.pending_rescan = false;
            self.startScan(doc);
        }
        return true;
    }

    fn startScan(self: *Manager, doc: *const config.Document) void {
        var refs = self.allocator.alloc(screenshots.InstanceRef, doc.instances.len) catch return;
        var built: usize = 0;
        errdefer {
            for (refs[0..built]) |r| {
                self.allocator.free(r.id);
                self.allocator.free(r.name);
            }
            self.allocator.free(refs);
        }
        for (doc.instances, 0..) |inst, i| {
            const id_copy = self.allocator.dupe(u8, inst.id) catch return;
            errdefer self.allocator.free(id_copy);
            const name_copy = self.allocator.dupe(u8, inst.name) catch return;
            refs[i] = .{ .id = id_copy, .name = name_copy };
            built = i + 1;
        }

        const job = self.allocator.create(ScanJob) catch return;
        job.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .paths = self.paths,
            .refs = refs,
            .done = &self.scan_done,
            .result_slot = &self.scan_result,
        };
        self.scan_done.store(false, .release);
        self.scan_thread = std.Thread.spawn(.{}, ScanJob.run, .{job}) catch {
            job.deinitRefs();
            self.allocator.destroy(job);
            return;
        };
        self.scanning = true;
    }

    fn renameEntryInPlace(self: *Manager, old_path: []const u8, new_path: []const u8) void {
        for (self.list.entries) |*entry| {
            if (!std.mem.eql(u8, entry.path, old_path)) continue;
            const path_copy = self.allocator.dupe(u8, new_path) catch return;
            const name_copy = self.allocator.dupe(u8, std.fs.path.basename(new_path)) catch {
                self.allocator.free(path_copy);
                return;
            };
            self.allocator.free(entry.path);
            self.allocator.free(entry.file_name);
            entry.path = path_copy;
            entry.file_name = name_copy;
            self.generation +%= 1;
            return;
        }
    }

    fn removeEntryInPlace(self: *Manager, path: []const u8) void {
        var found_idx: ?usize = null;
        for (self.list.entries, 0..) |entry, i| {
            if (std.mem.eql(u8, entry.path, path)) {
                found_idx = i;
                break;
            }
        }
        const idx = found_idx orelse return;
        const victim = self.list.entries[idx];
        self.allocator.free(victim.path);
        self.allocator.free(victim.file_name);
        self.allocator.free(victim.instance_id);
        self.allocator.free(victim.instance_name);
        self.allocator.free(victim.date_label);

        const new_len = self.list.entries.len - 1;
        if (new_len == 0) {
            self.allocator.free(self.list.entries);
            self.list.entries = &.{};
        } else {
            var i: usize = idx;
            while (i < new_len) : (i += 1) {
                self.list.entries[i] = self.list.entries[i + 1];
            }
            self.list.entries = self.allocator.realloc(self.list.entries, new_len) catch self.list.entries[0..new_len];
        }
        self.generation +%= 1;
    }

    pub fn renameFile(self: *Manager, doc: *const config.Document, old_path: []const u8, new_name: []const u8) ![]u8 {
        const new_path = try screenshots.renameScreenshot(self.allocator, self.io, old_path, new_name);
        self.renameEntryInPlace(old_path, new_path);
        self.refresh(doc);
        return new_path;
    }

    pub fn deleteFile(self: *Manager, doc: *const config.Document, path: []const u8) !void {
        try screenshots.deleteScreenshot(self.io, path);
        self.removeEntryInPlace(path);
        self.refresh(doc);
    }

    pub fn deleteFiles(self: *Manager, doc: *const config.Document, file_paths: []const []const u8) usize {
        var deleted: usize = 0;
        for (file_paths) |p| {
            if (screenshots.deleteScreenshot(self.io, p)) |_| {
                self.removeEntryInPlace(p);
                deleted += 1;
            } else |_| {}
        }
        if (deleted > 0) self.refresh(doc);
        return deleted;
    }

    pub fn exportFiles(self: *Manager, file_paths: []const []const u8, dest_dir: []const u8) usize {
        var copied: usize = 0;
        for (file_paths) |p| {
            if (screenshots.copyScreenshotToDir(self.allocator, self.io, p, dest_dir)) |out| {
                self.allocator.free(out);
                copied += 1;
            } else |_| {}
        }
        return copied;
    }

    const OsActionJob = struct {
        allocator: A,
        io: Io,
        path: []u8,
        kind: enum { reveal, copy_unix },

        fn run(self: *OsActionJob) void {
            defer {
                self.allocator.free(self.path);
                self.allocator.destroy(self);
            }
            switch (self.kind) {
                .reveal => runReveal(self.allocator, self.io, self.path),
                .copy_unix => runCopyUnix(self.allocator, self.io, self.path),
            }
        }

        fn spawnAndWait(io: Io, argv: []const []const u8) bool {
            var child = std.process.spawn(io, .{
                .argv = argv,
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .ignore,
            }) catch return false;
            const term = child.wait(io) catch return false;
            return switch (term) {
                .exited => |code| code == 0,
                else => false,
            };
        }

        fn runReveal(allocator: A, io: Io, file_path: []const u8) void {
            if (builtin.os.tag == .windows) {
                const arg = std.fmt.allocPrint(allocator, "/select,{s}", .{file_path}) catch return;
                defer allocator.free(arg);
                _ = spawnAndWait(io, &.{ "explorer.exe", arg });
            } else if (builtin.os.tag == .macos) {
                _ = spawnAndWait(io, &.{ "open", "-R", file_path });
            } else if (builtin.os.tag == .linux) {
                var gdbus_ok = false;
                if (worlds_manager.fileUri(allocator, file_path, .posix)) |uri| {
                    defer allocator.free(uri);
                    var arg_list: std.ArrayList(u8) = .empty;
                    defer arg_list.deinit(allocator);
                    if (arg_list.appendSlice(allocator, "['")) |_| {
                        var append_ok = true;
                        for (uri) |ch| {
                            if (ch == '\'' or ch == '\\') {
                                arg_list.append(allocator, '\\') catch {
                                    append_ok = false;
                                    break;
                                };
                            }
                            arg_list.append(allocator, ch) catch {
                                append_ok = false;
                                break;
                            };
                        }
                        if (append_ok) {
                            arg_list.appendSlice(allocator, "']") catch {
                                append_ok = false;
                            };
                        }
                        if (append_ok) {
                            if (std.process.run(allocator, io, .{
                                .argv = &.{
                                    "gdbus",
                                    "call",
                                    "--session",
                                    "--dest",
                                    "org.freedesktop.FileManager1",
                                    "--object-path",
                                    "/org/freedesktop/FileManager1",
                                    "--method",
                                    "org.freedesktop.FileManager1.ShowItems",
                                    arg_list.items,
                                    "",
                                },
                                .stdout_limit = .limited(4096),
                                .stderr_limit = .limited(4096),
                            })) |res| {
                                allocator.free(res.stdout);
                                allocator.free(res.stderr);
                                gdbus_ok = switch (res.term) {
                                    .exited => |code| code == 0,
                                    else => false,
                                };
                            } else |_| {}
                        }
                    } else |_| {}
                } else |_| {}
                if (!gdbus_ok) {
                    if (std.fs.path.dirname(file_path)) |parent| {
                        _ = spawnAndWait(io, &.{ "xdg-open", parent });
                    }
                }
            }
        }

        fn runCopyUnix(allocator: A, io: Io, file_path: []const u8) void {
            if (builtin.os.tag == .linux) {
                const bytes = Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(32 * 1024 * 1024)) catch return;
                defer allocator.free(bytes);
                if (bytes.len == 0) return;

                const ext = std.fs.path.extension(file_path);
                const mime: []const u8 = if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg"))
                    "image/jpeg"
                else if (std.ascii.eqlIgnoreCase(ext, ".webp"))
                    "image/webp"
                else
                    "image/png";

                var child = std.process.spawn(io, .{
                    .argv = &.{ "wl-copy", "--type", mime },
                    .stdin = .pipe,
                    .stdout = .ignore,
                    .stderr = .ignore,
                }) catch return;

                if (child.stdin) |stdin_file| {
                    var write_ok = true;
                    stdin_file.writeStreamingAll(io, bytes) catch {
                        write_ok = false;
                    };
                    stdin_file.close(io);
                    child.stdin = null;
                    if (!write_ok) {
                        _ = child.wait(io) catch {};
                        return;
                    }
                }
                _ = child.wait(io) catch {};
            } else if (builtin.os.tag == .macos) {
                const ext = std.fs.path.extension(file_path);
                const script: []const u8 = if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg"))
                    "on run argv\nset the clipboard to (read (POSIX file (item 1 of argv)) as JPEG picture)\nend run"
                else
                    "on run argv\nset the clipboard to (read (POSIX file (item 1 of argv)) as «class PNGf»)\nend run";
                if (std.process.run(allocator, io, .{
                    .argv = &.{ "osascript", "-e", script, "--", file_path },
                    .stdout_limit = .limited(4096),
                    .stderr_limit = .limited(4096),
                })) |res| {
                    allocator.free(res.stdout);
                    allocator.free(res.stderr);
                } else |_| {}
            }
        }
    };

    fn dispatchOsAction(self: *Manager, file_path: []const u8, kind: enum { reveal, copy_unix }) bool {
        const path_copy = self.allocator.dupe(u8, file_path) catch return false;
        const job = self.allocator.create(OsActionJob) catch {
            self.allocator.free(path_copy);
            return false;
        };
        job.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .path = path_copy,
            .kind = switch (kind) {
                .reveal => .reveal,
                .copy_unix => .copy_unix,
            },
        };
        const thread = std.Thread.spawn(.{}, OsActionJob.run, .{job}) catch {
            self.allocator.free(path_copy);
            self.allocator.destroy(job);
            return false;
        };
        thread.detach();
        return true;
    }

    /// Reveals and highlights `file_path` in the OS file manager on a detached worker thread.
    pub fn revealInFileManager(self: *Manager, file_path: []const u8) bool {
        if (file_path.len == 0 or builtin.is_test) return false;
        if (builtin.os.tag == .windows or builtin.os.tag == .macos or builtin.os.tag == .linux) {
            return self.dispatchOsAction(file_path, .reveal);
        }
        return false;
    }

    /// Copies a screenshot file to the system clipboard on Linux (Wayland `wl-copy`) or macOS (`osascript`).
    /// Windows uses native Win32 `CF_DIB` in `screenshots_media.zig` after decoding the image.
    pub fn copyFileToClipboardUnix(self: *Manager, file_path: []const u8) bool {
        if (file_path.len == 0 or builtin.is_test) return false;
        if (builtin.os.tag != .linux and builtin.os.tag != .macos) return false;
        const stat = Io.Dir.cwd().statFile(self.io, file_path, .{}) catch return false;
        if (stat.size == 0 or stat.size > 32 * 1024 * 1024) return false;
        return self.dispatchOsAction(file_path, .copy_unix);
    }
};
