//! Unified encrypted secret storage at <launcher root>/.vela/secrets/<ref>.enc.
//! A single device-bound master key lives in the OS keyring; every secret file is
//! encrypted with XChaCha20-Poly1305 using an HKDF-SHA256 subkey bound to its
//! reference. Moving .vela to another machine makes all ciphertexts undecryptable.
const std = @import("std");
const builtin = @import("builtin");
const credentials = @import("credentials.zig");
const atomic_store = @import("atomic_store.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;

/// Single fixed 32-hex reference stored in the OS device keyring ("velamasterkeyv10").
pub const master_key_reference: credentials.Reference = "76656c616d61737465726b6579763130".*;

const Key = [Aead.key_length]u8;
const key_prefix = "vela:master-key:v1:";
const EncodedKey = [key_prefix.len + 2 * Aead.key_length]u8;
const header = "VSEC\x01";
const kdf_salt = "VelaLauncher/secret-vault/v1";
const aad_prefix = "VelaLauncher/secret-vault/v1\x00" ++ header;
const tag_offset = header.len + Aead.nonce_length;
const ciphertext_offset = tag_offset + Aead.tag_length;
const max_envelope_bytes = ciphertext_offset + credentials.max_secret_bytes;

var master_key_mutex: Io.Mutex = .init;

pub const Vault = struct {
    io: Io,
    root: []const u8,
    native: ?credentials.Native = null,
    injected_keys: ?credentials.Store = null,

    pub fn init(io: Io, root: []const u8) credentials.Error!Vault {
        if (root.len == 0) return error.Unavailable;
        return .{ .io = io, .root = root, .native = try credentials.Native.init() };
    }

    pub fn initWithKeyStore(io: Io, root: []const u8, keys: credentials.Store) Vault {
        return .{ .io = io, .root = root, .injected_keys = keys };
    }

    pub fn openDefault(io: Io) credentials.Error!Vault {
        const root = credentials.defaultRoot() orelse return error.Unavailable;
        return init(io, root);
    }

    pub fn deinit(self: *Vault) void {
        if (self.native) |*native| native.deinit();
        self.* = undefined;
    }

    /// Keep this Vault at a stable address while the returned Store is in use.
    pub fn store(self: *Vault) credentials.Store {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// Verifies that the OS keyring is reachable/unlocked without creating a key.
    pub fn checkKeyring(self: *Vault) credentials.Error!void {
        var existing = self.keyStore().get(std.heap.page_allocator, &master_key_reference) catch |err| switch (err) {
            error.NotFound => return,
            else => return err,
        };
        existing.deinit();
    }

    fn keyStore(self: *Vault) credentials.Store {
        if (self.injected_keys) |injected| return injected;
        return self.native.?.store();
    }

    const vtable: credentials.Store.VTable = .{
        .put = putVtable,
        .get = getVtable,
        .delete = deleteVtable,
    };

    fn putVtable(ctx: *anyopaque, reference: []const u8, secret: []const u8) credentials.Error!void {
        const self: *Vault = @ptrCast(@alignCast(ctx));
        return self.put(reference, secret);
    }

    fn getVtable(ctx: *anyopaque, allocator: Allocator, reference: []const u8) credentials.Error!credentials.Secret {
        const self: *Vault = @ptrCast(@alignCast(ctx));
        return self.get(allocator, reference);
    }

    fn deleteVtable(ctx: *anyopaque, reference: []const u8) credentials.Error!void {
        const self: *Vault = @ptrCast(@alignCast(ctx));
        return self.delete(reference);
    }

    pub fn put(self: *Vault, reference: []const u8, secret: []const u8) credentials.Error!void {
        if (!credentials.validateReference(reference)) return error.InvalidReference;
        if (secret.len > credentials.max_secret_bytes) return error.TooLarge;
        if (secret.len == 0 or std.mem.indexOfScalar(u8, secret, 0) != null or !std.unicode.utf8ValidateSlice(secret)) return error.InvalidSecret;

        var master_key: Key = undefined;
        defer std.crypto.secureZero(u8, &master_key);
        try self.loadOrCreateMasterKey(&master_key);

        const allocator = std.heap.page_allocator;
        const envelope = try seal(allocator, self.io, reference, &master_key, secret);
        defer allocator.free(envelope);

        var dir = (openSecretsDir(self.io, self.root, true) catch |err| return mapFileError(err)) orelse return error.StorageFailure;
        defer dir.close(self.io);

        const name = filename(reference);
        atomic_store.writeAtomic(self.io, dir, &name, envelope, .{ .mode = .replace, .private = true }) catch |err| return mapFileError(err);
    }

    pub fn get(self: *Vault, allocator: Allocator, reference: []const u8) credentials.Error!credentials.Secret {
        if (!credentials.validateReference(reference)) return error.InvalidReference;

        var dir = (openSecretsDir(self.io, self.root, false) catch |err| return mapFileError(err)) orelse return error.NotFound;
        defer dir.close(self.io);

        const name = filename(reference);
        const file = dir.openFile(self.io, &name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return error.NotFound,
            else => return mapFileError(err),
        };
        defer file.close(self.io);

        const stat = file.stat(self.io) catch |err| return mapFileError(err);
        if (stat.kind != .file) return error.StorageFailure;
        if (builtin.os.tag != .windows) {
            if (stat.permissions.toMode() & 0o7777 != 0o600) return error.StorageFailure;
        }
        if (stat.size > max_envelope_bytes) return error.TooLarge;
        if (stat.size <= ciphertext_offset) return error.InvalidSecret;

        const disk_alloc = std.heap.page_allocator;
        const envelope = disk_alloc.alloc(u8, @intCast(stat.size)) catch return error.OutOfMemory;
        defer {
            std.crypto.secureZero(u8, envelope);
            disk_alloc.free(envelope);
        }
        const read_len = file.readPositionalAll(self.io, envelope, 0) catch |err| return mapFileError(err);
        if (read_len != envelope.len) return error.StorageFailure;

        var master_key: Key = undefined;
        defer std.crypto.secureZero(u8, &master_key);
        try self.loadMasterKey(&master_key);

        return open(allocator, reference, &master_key, envelope);
    }

    pub fn delete(self: *Vault, reference: []const u8) credentials.Error!void {
        if (!credentials.validateReference(reference)) return error.InvalidReference;
        var dir = (openSecretsDir(self.io, self.root, false) catch |err| return mapFileError(err)) orelse return error.NotFound;
        defer dir.close(self.io);
        const name = filename(reference);
        dir.deleteFile(self.io, &name) catch |err| switch (err) {
            error.FileNotFound => return error.NotFound,
            else => return mapFileError(err),
        };
        atomic_store.syncDir(self.io, dir) catch {};
    }

    fn loadMasterKey(self: *Vault, out: *Key) credentials.Error!void {
        var encoded = try self.keyStore().get(std.heap.page_allocator, &master_key_reference);
        defer encoded.deinit();
        try decodeMasterKey(encoded.bytes, out);
    }

    fn loadOrCreateMasterKey(self: *Vault, out: *Key) credentials.Error!void {
        master_key_mutex.lockUncancelable(self.io);
        defer master_key_mutex.unlock(self.io);

        if (self.loadMasterKey(out)) |_| {
            return;
        } else |err| switch (err) {
            error.NotFound => {},
            else => return err,
        }

        self.io.randomSecure(out) catch return error.StorageFailure;
        var encoded: EncodedKey = undefined;
        defer std.crypto.secureZero(u8, &encoded);
        encodeMasterKey(out, &encoded);
        try self.keyStore().put(&master_key_reference, &encoded);
    }
};

fn encodeMasterKey(key: *const Key, out: *EncodedKey) void {
    @memcpy(out[0..key_prefix.len], key_prefix);
    var writer = Io.Writer.fixed(out[key_prefix.len..]);
    writer.printHex(key, .lower) catch unreachable;
}

fn decodeMasterKey(encoded: []const u8, out: *Key) credentials.Error!void {
    if (encoded.len != @sizeOf(EncodedKey) or !std.mem.startsWith(u8, encoded, key_prefix)) return error.InvalidSecret;
    _ = std.fmt.hexToBytes(out, encoded[key_prefix.len..]) catch return error.InvalidSecret;
}

fn deriveSubkey(master_key: *const Key, reference: []const u8, out: *Key) void {
    var prk = Hkdf.extract(kdf_salt, master_key);
    defer std.crypto.secureZero(u8, &prk);
    Hkdf.expand(out, reference, prk);
}

fn associatedData(reference: []const u8) [aad_prefix.len + @sizeOf(credentials.Reference)]u8 {
    return aad_prefix.* ++ reference[0..@sizeOf(credentials.Reference)].*;
}

fn seal(allocator: Allocator, io: Io, reference: []const u8, master_key: *const Key, plaintext: []const u8) credentials.Error![]u8 {
    var subkey: Key = undefined;
    defer std.crypto.secureZero(u8, &subkey);
    deriveSubkey(master_key, reference, &subkey);

    const ad = associatedData(reference);
    const envelope = allocator.alloc(u8, ciphertext_offset + plaintext.len) catch return error.OutOfMemory;
    errdefer allocator.free(envelope);
    @memcpy(envelope[0..header.len], header);
    const nonce = envelope[header.len..tag_offset];
    io.randomSecure(nonce) catch return error.StorageFailure;
    Aead.encrypt(envelope[ciphertext_offset..], envelope[tag_offset..ciphertext_offset], plaintext, &ad, nonce.*, subkey);
    return envelope;
}

fn open(allocator: Allocator, reference: []const u8, master_key: *const Key, envelope: []const u8) credentials.Error!credentials.Secret {
    if (envelope.len > max_envelope_bytes) return error.TooLarge;
    if (envelope.len <= ciphertext_offset or !std.mem.eql(u8, envelope[0..header.len], header)) return error.InvalidSecret;

    var subkey: Key = undefined;
    defer std.crypto.secureZero(u8, &subkey);
    deriveSubkey(master_key, reference, &subkey);

    const ad = associatedData(reference);
    const nonce = envelope[header.len..tag_offset].*;
    const tag = envelope[tag_offset..ciphertext_offset].*;
    const ciphertext = envelope[ciphertext_offset..];

    var secret: credentials.Secret = .{
        .allocator = allocator,
        .bytes = allocator.alloc(u8, ciphertext.len) catch return error.OutOfMemory,
    };
    errdefer secret.deinit();
    Aead.decrypt(secret.bytes, ciphertext, tag, &ad, nonce, subkey) catch return error.InvalidSecret;
    return secret;
}

fn filename(reference: []const u8) [32 + 4]u8 {
    return reference[0..32].* ++ ".enc".*;
}

fn openSecretsDir(io: Io, root: []const u8, create: bool) !?Dir {
    var base = Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => if (!create) return null else return err,
        else => return err,
    };
    defer base.close(io);

    var vela = base.openDir(io, ".vela", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => blk: {
            if (!create) return null;
            base.createDir(io, ".vela", atomic_store.privatePermissions(true)) catch |mkdir_err| switch (mkdir_err) {
                error.PathAlreadyExists => {},
                else => return mkdir_err,
            };
            break :blk try base.openDir(io, ".vela", .{ .follow_symlinks = false });
        },
        else => return err,
    };
    defer vela.close(io);

    const secrets = vela.openDir(io, "secrets", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => blk: {
            if (!create) return null;
            vela.createDir(io, "secrets", atomic_store.privatePermissions(true)) catch |mkdir_err| switch (mkdir_err) {
                error.PathAlreadyExists => {},
                else => return mkdir_err,
            };
            break :blk try vela.openDir(io, "secrets", .{ .iterate = true, .follow_symlinks = false });
        },
        else => return err,
    };
    return secrets;
}

fn mapFileError(err: anyerror) credentials.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.AccessDenied => error.Denied,
        else => error.StorageFailure,
    };
}

const TestKeyring = struct {
    allocator: Allocator,
    key_bytes: ?[]u8 = null,
    put_count: usize = 0,
    last_ref: ?credentials.Reference = null,
    read_error: ?credentials.Error = null,

    fn deinit(self: *TestKeyring) void {
        if (self.key_bytes) |bytes| self.allocator.free(bytes);
        self.* = undefined;
    }

    fn store(self: *TestKeyring) credentials.Store {
        return .{ .ctx = self, .vtable = &vt };
    }

    const vt: credentials.Store.VTable = .{ .put = put, .get = get, .delete = delete };

    fn put(ctx: *anyopaque, ref: []const u8, secret: []const u8) credentials.Error!void {
        const self: *TestKeyring = @ptrCast(@alignCast(ctx));
        self.put_count += 1;
        self.last_ref = ref[0..32].*;
        if (self.key_bytes) |old| self.allocator.free(old);
        self.key_bytes = self.allocator.dupe(u8, secret) catch return error.OutOfMemory;
    }

    fn get(ctx: *anyopaque, allocator: Allocator, ref: []const u8) credentials.Error!credentials.Secret {
        const self: *TestKeyring = @ptrCast(@alignCast(ctx));
        if (self.read_error) |err| return err;
        const last = self.last_ref orelse return error.NotFound;
        if (!std.mem.eql(u8, &last, ref)) return error.NotFound;
        const bytes = self.key_bytes orelse return error.NotFound;
        return .{ .allocator = allocator, .bytes = allocator.dupe(u8, bytes) catch return error.OutOfMemory };
    }

    fn delete(ctx: *anyopaque, _: []const u8) credentials.Error!void {
        const self: *TestKeyring = @ptrCast(@alignCast(ctx));
        if (self.key_bytes) |old| self.allocator.free(old);
        self.key_bytes = null;
        self.last_ref = null;
    }
};

test "unified vault stores all secrets in .vela/secrets under a single OS master key" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..root_len];

    var keyring: TestKeyring = .{ .allocator = a };
    defer keyring.deinit();

    var vault = Vault.initWithKeyStore(io, root, keyring.store());
    defer vault.deinit();
    const s = vault.store();

    const ref_ms: credentials.Reference = @splat('a');
    const ref_cf: credentials.Reference = @splat('b');
    const ref_proxy: credentials.Reference = @splat('c');

    try vault.checkKeyring();
    try s.put(&ref_ms, "ms-refresh-token-value");
    try s.put(&ref_cf, "cf-api-key-value");
    try s.put(&ref_proxy, "proxy-password-value");

    // Only a single master key entry is ever written to the OS keyring.
    try std.testing.expectEqual(@as(usize, 1), keyring.put_count);
    try std.testing.expectEqualSlices(u8, &master_key_reference, &keyring.last_ref.?);

    var ms = try s.get(a, &ref_ms);
    defer ms.deinit();
    try std.testing.expectEqualStrings("ms-refresh-token-value", ms.bytes);

    var cf = try s.get(a, &ref_cf);
    defer cf.deinit();
    try std.testing.expectEqualStrings("cf-api-key-value", cf.bytes);

    var proxy = try s.get(a, &ref_proxy);
    defer proxy.deinit();
    try std.testing.expectEqualStrings("proxy-password-value", proxy.bytes);

    // Overwriting and deleting secrets never deletes the OS master key.
    try s.put(&ref_cf, "cf-api-key-rotated");
    var cf2 = try s.get(a, &ref_cf);
    defer cf2.deinit();
    try std.testing.expectEqualStrings("cf-api-key-rotated", cf2.bytes);

    try s.delete(&ref_proxy);
    try std.testing.expectError(error.NotFound, s.get(a, &ref_proxy));
    try std.testing.expectError(error.NotFound, s.delete(&ref_proxy));
    try std.testing.expect(keyring.key_bytes != null);
}

test "moving .vela to another machine invalidates all encrypted secrets" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..root_len];

    const ref: credentials.Reference = @splat('d');
    var machine_a: TestKeyring = .{ .allocator = a };
    defer machine_a.deinit();
    var vault_a = Vault.initWithKeyStore(io, root, machine_a.store());
    defer vault_a.deinit();
    try vault_a.store().put(&ref, "top-secret-token");

    // Machine B with an empty keyring cannot decrypt.
    var machine_b: TestKeyring = .{ .allocator = a };
    defer machine_b.deinit();
    var vault_b = Vault.initWithKeyStore(io, root, machine_b.store());
    defer vault_b.deinit();
    try std.testing.expectError(error.NotFound, vault_b.store().get(a, &ref));

    // Machine B with its own different master key fails authentication.
    const other_ref: credentials.Reference = @splat('e');
    try vault_b.store().put(&other_ref, "machine-b-secret");
    try std.testing.expectError(error.InvalidSecret, vault_b.store().get(a, &ref));
}
