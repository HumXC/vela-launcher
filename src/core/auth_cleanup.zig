//! Worker-only, single-owner journal of NONSECRET opaque credential references.
//! Never pass tokens to this module. Call stage successfully before Store.put.
const std = @import("std");
const builtin = @import("builtin");
const atomic_store = @import("atomic_store.zig");
const credentials = @import("credentials.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

pub const max_bytes = 64 * 1024;
pub const max_references = 256;
const filename = "auth-cleanup.json";

pub const Error = error{
    OutOfMemory,
    InvalidRoot,
    InvalidJournal,
    UnsupportedSchemaVersion,
    TooManyReferences,
    InvalidReference,
    DuplicateReference,
    JournalTooLarge,
    InsecureJournal,
    PersistenceFailure,
    CommitUncertain,
    JournalUncertain,
    JournalChanged,
    UnsupportedDurability,
};

pub const Backend = struct {
    ctx: *anyopaque,
    save: *const fn (*anyopaque, []const u8) Error!void,
};

pub const Journal = struct {
    a: Allocator,
    io: Io,
    root: []const u8,
    refs: std.ArrayList(credentials.Reference) = .empty,
    backend: ?Backend = null,
    exists: bool = false,
    uncertain: bool = false,

    pub fn init(a: Allocator, io: Io, root: []const u8) Error!Journal {
        if (builtin.os.tag == .wasi) return error.UnsupportedDurability;
        try validateRoot(root);
        var result: Journal = .{ .a = a, .io = io, .root = try a.dupe(u8, root) };
        errdefer result.deinit();
        const dir = (openStorageDir(io, root, false) catch |err| switch (err) {
            error.InvalidRoot => return error.InvalidRoot,
            else => return error.InsecureJournal,
        }) orelse return result;
        defer dir.close(io);
        if (try load(a, io, dir)) |refs| {
            result.refs = refs;
            result.exists = true;
        }
        return result;
    }

    pub fn initFixture(a: Allocator, bytes: ?[]const u8, backend: Backend) Error!Journal {
        var result: Journal = .{ .a = a, .io = undefined, .root = try a.dupe(u8, ""), .backend = backend, .exists = bytes != null };
        errdefer result.deinit();
        if (bytes) |text| result.refs = try parse(a, text);
        return result;
    }

    pub fn deinit(self: *Journal) void {
        self.refs.deinit(self.a);
        self.a.free(self.root);
        self.* = undefined;
    }

    pub fn references(self: *const Journal) []const credentials.Reference {
        return self.refs.items;
    }

    pub fn stage(self: *Journal, ref: credentials.Reference) Error!void {
        if (self.uncertain) return error.JournalUncertain;
        if (!credentials.validateReference(&ref)) return error.InvalidReference;
        var found = false;
        for (self.refs.items) |old| {
            if (std.mem.eql(u8, &old, &ref)) {
                found = true;
                break;
            }
        }
        if (found and self.backend != null) return;
        if (!found and self.refs.items.len == max_references) return error.TooManyReferences;
        var next: std.ArrayList(credentials.Reference) = .empty;
        defer next.deinit(self.a);
        try next.appendSlice(self.a, self.refs.items);
        if (!found) try next.append(self.a, ref);
        try self.commit(&next);
    }

    pub fn remove(self: *Journal, ref: credentials.Reference) Error!void {
        if (self.uncertain) return error.JournalUncertain;
        if (!credentials.validateReference(&ref)) return error.InvalidReference;
        var found = false;
        var next: std.ArrayList(credentials.Reference) = .empty;
        defer next.deinit(self.a);
        for (self.refs.items) |old| {
            if (std.mem.eql(u8, &old, &ref)) found = true else try next.append(self.a, old);
        }
        if (found) try self.commit(&next);
    }

    fn commit(self: *Journal, next: *std.ArrayList(credentials.Reference)) Error!void {
        var strings: [max_references][]const u8 = undefined;
        for (next.items, 0..) |*ref, i| strings[i] = ref;
        const bytes = try std.json.Stringify.valueAlloc(self.a, .{
            .schemaVersion = @as(u32, 1),
            .references = strings[0..next.items.len],
        }, .{});
        defer self.a.free(bytes);
        if (self.backend) |backend| {
            backend.save(backend.ctx, bytes) catch |err| {
                self.uncertain = true;
                return err;
            };
        } else self.save(bytes) catch |err| {
            self.uncertain = true;
            return err;
        };
        self.refs.deinit(self.a);
        self.refs = next.*;
        next.* = .empty;
        self.exists = true;
    }

    fn save(self: *Journal, bytes: []const u8) Error!void {
        if (builtin.os.tag == .wasi) return error.UnsupportedDurability;
        const dir = (openStorageDir(self.io, self.root, true) catch |err| switch (err) {
            error.InvalidRoot => return error.InvalidRoot,
            else => return error.PersistenceFailure,
        }) orelse return error.PersistenceFailure;
        defer dir.close(self.io);
        try self.checkCurrent(dir);
        atomic_store.writeAtomic(self.io, dir, filename, bytes, .{ .mode = .replace, .private = true }) catch return error.CommitUncertain;
    }

    fn checkCurrent(self: *Journal, dir: Dir) Error!void {
        var current = try load(self.a, self.io, dir);
        defer if (current) |*refs| refs.deinit(self.a);
        if ((current != null) != self.exists) return error.JournalChanged;
        if (current) |refs| {
            if (refs.items.len != self.refs.items.len) return error.JournalChanged;
            for (refs.items, self.refs.items) |left, right| {
                if (!std.mem.eql(u8, &left, &right)) return error.JournalChanged;
            }
        }
    }
};

fn parse(a: Allocator, bytes: []const u8) Error!std.ArrayList(credentials.Reference) {
    if (bytes.len > max_bytes) return error.JournalTooLarge;
    const parsed = std.json.parseFromSlice(std.json.Value, a, bytes, .{
        .allocate = .alloc_always,
        .max_value_len = max_bytes,
        .duplicate_field_behavior = .@"error",
        .ignore_unknown_fields = false,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidJournal;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidJournal;
    const object = parsed.value.object;
    if (object.count() != 2) return error.InvalidJournal;
    const version = object.get("schemaVersion") orelse return error.InvalidJournal;
    if (version != .integer) return error.InvalidJournal;
    if (version.integer != 1) return error.UnsupportedSchemaVersion;
    const references = object.get("references") orelse return error.InvalidJournal;
    if (references != .array) return error.InvalidJournal;
    if (references.array.items.len > max_references) return error.TooManyReferences;
    var refs: std.ArrayList(credentials.Reference) = .empty;
    errdefer refs.deinit(a);
    try refs.ensureTotalCapacity(a, references.array.items.len);
    for (references.array.items) |value| {
        if (value != .string or !credentials.validateReference(value.string)) return error.InvalidReference;
        for (refs.items) |old| if (std.mem.eql(u8, &old, value.string)) return error.DuplicateReference;
        refs.appendAssumeCapacity(value.string[0..32].*);
    }
    return refs;
}

/// Open the shared `.vela` auth directory. Missing storage returns null unless `create` is true.
pub fn openStorageDir(io: Io, root: []const u8, create: bool) !?Dir {
    try validateRoot(root);
    const base = Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return error.InvalidRoot;
    defer base.close(io);
    if (openJournalDir(base, io)) |dir| return dir else |err| switch (err) {
        error.FileNotFound => if (!create) return null,
        else => return err,
    }
    try base.createDir(io, ".vela", atomic_store.privatePermissions(true));
    try atomic_store.syncDir(io, base);
    return try openJournalDir(base, io);
}

fn validateRoot(root: []const u8) Error!void {
    if (root.len == 0 or root.len > 4096 or !std.fs.path.isAbsolute(root) or std.mem.indexOfScalar(u8, root, 0) != null) return error.InvalidRoot;
}

fn openJournalDir(base: Dir, io: Io) !Dir {
    const stat = try base.statFile(io, ".vela", .{ .follow_symlinks = false });
    if (stat.kind != .directory) return error.InsecureJournal;
    if (builtin.os.tag != .windows) { if (stat.permissions.toMode() & 0o022 != 0) return error.InsecureJournal; }
    const dir = try base.openDir(io, ".vela", .{ .iterate = true, .follow_symlinks = false });
    errdefer dir.close(io);
    const opened = try dir.stat(io);
    if (opened.kind != .directory) return error.InsecureJournal;
    if (builtin.os.tag != .windows) { if (opened.permissions.toMode() & 0o022 != 0) return error.InsecureJournal; }
    return dir;
}

fn load(a: Allocator, io: Io, dir: Dir) Error!?std.ArrayList(credentials.Reference) {
    const stat = dir.statFile(io, filename, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return error.InsecureJournal,
    };
    try checkStat(stat);
    const file = dir.openFile(io, filename, .{ .follow_symlinks = false, .allow_directory = false }) catch return error.InsecureJournal;
    defer file.close(io);
    const opened = file.stat(io) catch return error.InsecureJournal;
    try checkStat(opened);
    if (stat.inode != opened.inode) return error.JournalChanged;
    const bytes = try a.alloc(u8, max_bytes + 1);
    defer a.free(bytes);
    const n = file.readPositionalAll(io, bytes, 0) catch return error.PersistenceFailure;
    if (n > max_bytes) return error.JournalTooLarge;
    return try parse(a, bytes[0..n]);
}

fn checkStat(stat: Io.File.Stat) Error!void {
    if (stat.kind != .file or stat.nlink != 1) return error.InsecureJournal;
    if (builtin.os.tag != .windows) { if (stat.permissions.toMode() & 0o7777 != 0o600) return error.InsecureJournal; }
    if (stat.size > max_bytes) return error.JournalTooLarge;
}
