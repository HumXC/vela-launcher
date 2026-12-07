//! Microsoft refresh tokens, owned by the worker holding the launcher-root writer.
//! Claim a fresh ciphertext name before journaling. A vault write/delete error
//! can arrive after commit, so the journal owns recovery until config acknowledges it.
const std = @import("std");
const builtin = @import("builtin");
const credentials = @import("credentials.zig");
const envelope = @import("microsoft_token_envelope.zig");
const paths = @import("microsoft_token_path.zig");
const journal = @import("auth_cleanup.zig");
const fs = @import("content_fs.zig");
const windows = @import("windows_durable_fs.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Cancel = ?*const std.atomic.Value(bool);
pub const Error = credentials.Error || error{ Cancelled, ReferenceInUse };
pub const Stage = struct {
    ctx: *anyopaque,
    run: *const fn (*anyopaque, credentials.Reference) Error!void,

    fn beforeVaultWrite(self: Stage, reference: credentials.Reference, io: Io, cancel: Cancel) Error!void {
        try checkpoint(io, cancel);
        try self.run(self.ctx, reference);
        try checkpoint(io, cancel);
    }
};
const Directory = if (builtin.os.tag == .windows) WindowsDirectory else PosixDirectory;

pub const Store = struct {
    allocator: Allocator,
    io: Io,
    root: []const u8,
    keys: credentials.Store,

    /// Check both namespaces before staging: a collision never grants cleanup ownership.
    fn ensureUnused(self: Store, reference: []const u8, cancel: Cancel) Error!void {
        const name = try paths.filename(reference);
        try checkpoint(self.io, cancel);
        var dir = Directory.init(self, false) catch |err| return fileError(err);
        defer dir.deinit();
        var expected: Expected = .{ .name = &name, .cancel = cancel, .io = self.io };
        expected.check(&dir, self.allocator) catch |err| return fileError(err);
        var existing = self.keys.get(self.allocator, reference) catch |err| switch (err) {
            error.NotFound => return checkpoint(self.io, cancel),
            else => return err,
        };
        existing.deinit();
        return error.ReferenceInUse;
    }

    pub fn put(self: Store, reference: []const u8, token: []const u8, stage: Stage, cancel: Cancel) Error!void {
        try self.ensureUnused(reference, cancel);
        const name = try paths.filename(reference);
        var key: envelope.EncodedKey = undefined;
        defer std.crypto.secureZero(u8, &key);
        try envelope.generateKey(self.io, &key);
        const ciphertext = try envelope.seal(self.allocator, self.io, reference, &key, token);
        defer self.allocator.free(ciphertext);
        try checkpoint(self.io, cancel);
        var dir = Directory.init(self, true) catch |err| return fileError(err);
        defer dir.deinit();
        var expected: Expected = .{ .name = &name, .io = self.io, .cancel = cancel };
        dir.publish(self.allocator, &expected, ciphertext) catch |err| return fileError(err);
        // Stage only after claiming this file. A pre-existing reference must never
        // enter the cleanup journal. Until the key write, this file is disposable.
        stage.beforeVaultWrite(reference[0..32].*, self.io, cancel) catch |err| {
            dir.remove(&name) catch |cleanup_err| return fileError(cleanup_err);
            return err;
        };
        // An ambiguous vault error leaves both sides journaled. A successful reply
        // commits the pair even if cancellation arrived during the native call.
        try self.keys.put(reference, &key);
    }

    pub fn get(self: Store, a: Allocator, reference: []const u8, cancel: Cancel) Error!credentials.Secret {
        const name = try paths.filename(reference);
        try checkpoint(self.io, cancel);
        var dir = Directory.init(self, false) catch |err| return fileError(err);
        defer dir.deinit();
        var disk = (dir.load(self.allocator, &name) catch |err| return fileError(err)) orelse return error.NotFound;
        defer disk.deinit();
        try checkpoint(self.io, cancel);
        var key = try self.keys.get(self.allocator, reference);
        defer key.deinit();
        try checkpoint(self.io, cancel);
        return envelope.open(a, reference, key.bytes, disk.bytes);
    }

    /// Authenticate the old pair and keep its key. A failed precommit check leaves
    /// the old token readable. Once renamed, the whole new envelope is visible.
    pub fn rotate(self: Store, reference: []const u8, token: []const u8, cancel: Cancel) Error!void {
        const name = try paths.filename(reference);
        try checkpoint(self.io, cancel);
        var dir = Directory.init(self, false) catch |err| return fileError(err);
        defer dir.deinit();
        var disk = (dir.load(self.allocator, &name) catch |err| return fileError(err)) orelse return error.NotFound;
        defer disk.deinit();
        try checkpoint(self.io, cancel);
        var key = try self.keys.get(self.allocator, reference);
        defer key.deinit();
        var old_token = try envelope.open(self.allocator, reference, key.bytes, disk.bytes);
        old_token.deinit();
        try checkpoint(self.io, cancel);
        const ciphertext = try envelope.seal(self.allocator, self.io, reference, key.bytes, token);
        defer self.allocator.free(ciphertext);
        var expected: Expected = .{ .name = &name, .previous = disk.bytes, .io = self.io, .cancel = cancel };
        dir.publish(self.allocator, &expected, ciphertext) catch |err| return fileError(err);
    }

    /// An idempotent retry must visit both resources even when either is missing.
    /// After revoking the key, finish file cleanup despite a late UI cancellation.
    pub fn delete(self: Store, reference: []const u8, cancel: Cancel) Error!void {
        const name = try paths.filename(reference);
        try checkpoint(self.io, cancel);
        var dir = Directory.init(self, false) catch |err| return fileError(err);
        defer dir.deinit();
        try checkpoint(self.io, cancel);
        self.keys.delete(reference) catch |err| if (err != error.NotFound) return err;
        dir.remove(&name) catch |err| return fileError(err);
    }
};

fn checkpoint(io: Io, cancel: Cancel) error{Cancelled}!void {
    if (cancel) |value| if (value.load(.acquire)) return error.Cancelled;
    io.checkCancel() catch return error.Cancelled;
}

fn fileError(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Cancelled, error.Canceled => error.Cancelled,
        error.FileTooLarge, error.StreamTooLong => error.TooLarge,
        error.ReferenceInUse, error.TargetAlreadyExists => error.ReferenceInUse,
        else => error.StorageFailure,
    };
}

const Expected = struct {
    name: []const u8,
    previous: ?[]const u8 = null,
    io: Io,
    cancel: Cancel,

    fn check(self: Expected, dir: *Directory, a: Allocator) !void {
        try checkpoint(self.io, self.cancel);
        var current = try dir.load(a, self.name);
        defer if (current) |*ciphertext| ciphertext.deinit();
        if (self.previous) |previous| {
            if (current == null or !std.mem.eql(u8, previous, current.?.bytes)) return error.StorageFailure;
        } else if (current != null) return error.ReferenceInUse;
        try checkpoint(self.io, self.cancel);
    }
};

const WindowsDirectory = struct {
    root: windows.Root,

    fn init(store: Store, _: bool) !WindowsDirectory {
        return .{ .root = try windows.openRoot(store.allocator, store.io, store.root, .private_journal) };
    }
    fn deinit(self: *WindowsDirectory) void {
        windows.deinit(&self.root);
    }
    fn load(self: *WindowsDirectory, a: Allocator, name: []const u8) !?windows.OwnedBytes {
        return windows.load(&self.root, a, name, envelope.max_envelope_bytes);
    }
    fn publish(self: *WindowsDirectory, _: Allocator, expected: *Expected, bytes: []const u8) !void {
        const check: windows.PrecommitCheck = .{ .context = expected, .run = checkBeforeMove };
        if (expected.previous == null) return windows.publishNew(&self.root, expected.name, bytes, check);
        try windows.publish(&self.root, expected.name, bytes, check);
    }
    fn checkBeforeMove(ctx: ?*anyopaque, root: *windows.Root) anyerror!void {
        const expected: *Expected = @ptrCast(@alignCast(ctx.?));
        const self: *WindowsDirectory = @fieldParentPtr("root", root);
        try expected.check(self, root.allocator);
    }
    fn remove(self: *WindowsDirectory, name: []const u8) !void {
        try windows.removeCiphertext(&self.root, name);
    }
};

const PosixDirectory = struct {
    dir: ?Io.Dir,
    io: Io,

    fn init(store: Store, create: bool) !PosixDirectory {
        return .{ .dir = try journal.openStorageDir(store.io, store.root, create), .io = store.io };
    }
    fn deinit(self: *PosixDirectory) void {
        if (self.dir) |dir| dir.close(self.io);
    }
    fn load(self: *PosixDirectory, a: Allocator, name: []const u8) !?windows.OwnedBytes {
        const dir = self.dir orelse return null;
        const file = fs.openRegular(dir, self.io, name) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer file.close(self.io);
        const stat = try file.stat(self.io);
        if (stat.permissions.toMode() & 0o7777 != 0o600) return error.InsecureCiphertext;
        if (stat.size > envelope.max_envelope_bytes) return error.FileTooLarge;
        const buffer = try a.alloc(u8, @as(usize, @intCast(stat.size)) + 1);
        errdefer a.free(buffer);
        const n = try file.readPositionalAll(self.io, buffer, 0);
        if (n != stat.size) return error.StorageFailure;
        return .{ .bytes = buffer[0..n], .allocation = buffer, .allocator = a };
    }
    fn publish(self: *PosixDirectory, a: Allocator, expected: *Expected, bytes: []const u8) !void {
        const dir = self.dir orelse return error.StorageFailure;
        try expected.check(self, a);
        var buf: [100]u8 = undefined;
        const temporary = try std.fmt.bufPrint(&buf, ".{s}.pending", .{expected.name});
        // With one root writer, a previous crash can only leave an unpublished
        // envelope here. Keep this name derivable from the journal reference.
        try self.unlinkRegular(temporary);
        const file = try dir.createFile(self.io, temporary, .{ .exclusive = true, .permissions = .fromMode(0o600) });
        self.stageFile(file, bytes) catch |err| {
            try self.unlinkRegular(temporary);
            return err;
        };
        self.commit(a, expected, temporary) catch |err| {
            try self.unlinkRegular(temporary);
            return err;
        };
        try fs.syncDir(dir, self.io);
    }
    fn stageFile(self: *PosixDirectory, file: Io.File, bytes: []const u8) !void {
        defer file.close(self.io);
        try file.setPermissions(self.io, .fromMode(0o600));
        try file.writeStreamingAll(self.io, bytes);
        try file.sync(self.io);
    }
    fn commit(self: *PosixDirectory, a: Allocator, expected: *Expected, temporary: []const u8) !void {
        try expected.check(self, a);
        const dir = self.dir.?;
        if (expected.previous == null) {
            dir.renamePreserve(temporary, dir, expected.name, self.io) catch |err| return if (err == error.PathAlreadyExists) error.ReferenceInUse else err;
        } else try dir.rename(temporary, dir, expected.name, self.io);
    }
    fn unlinkRegular(self: *PosixDirectory, name: []const u8) !void {
        const dir = self.dir orelse return;
        const file = fs.openRegular(dir, self.io, name) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        file.close(self.io);
        try dir.deleteFile(self.io, name);
    }
    fn remove(self: *PosixDirectory, name: []const u8) !void {
        const dir = self.dir orelse return;
        var buf: [100]u8 = undefined;
        try self.unlinkRegular(try std.fmt.bufPrint(&buf, ".{s}.pending", .{name}));
        try self.unlinkRegular(name);
        try fs.syncDir(dir, self.io);
    }
};

test {
    _ = @import("microsoft_token_store_test.zig");
}
