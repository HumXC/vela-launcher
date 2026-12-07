//! Bounded install-receipt parsing and identity verification for instance transactions.
const std = @import("std");
const config = @import("config.zig");
const safe = @import("install/safe_fs.zig");
const metadata = @import("minecraft/metadata/version.zig");
const A = std.mem.Allocator;
const Dir = std.Io.Dir;
const Stat = std.Io.File.Stat;

fn sameInode(x: Stat, y: Stat) !void {
    if (x.inode != y.inode) return error.TreeChanged;
}

pub fn readMetadata(a: A, io: std.Io, dir: Dir, name: []const u8) ![]u8 {
    return readDocument(a, io, dir, name, metadata.max_document_bytes);
}
pub fn readDocument(a: A, io: std.Io, dir: Dir, name: []const u8, limit: usize) ![]u8 {
    const stat = try dir.statFile(io, name, .{ .follow_symlinks = false });
    if (stat.kind != .file) return error.UnsafeFileType;
    if (stat.nlink != 1) return error.HardLinkAlias;
    const file = try dir.openFile(io, name, .{ .follow_symlinks = false });
    defer file.close(io);
    const opened = try file.stat(io);
    try sameInode(stat, opened);
    if (opened.nlink != 1 or opened.size != stat.size) return error.TreeChanged;
    if (opened.size > limit) return error.MetadataTooLarge;
    const data = try a.alloc(u8, @intCast(opened.size));
    errdefer a.free(data);
    if (try file.readPositionalAll(io, data, 0) != data.len) return error.TreeChanged;
    var extra: [1]u8 = undefined;
    if (try file.readPositional(io, &.{&extra}, opened.size) != 0) return error.TreeChanged;
    const after = try file.stat(io);
    if (after.nlink != 1 or after.size != opened.size or after.mtime.nanoseconds != opened.mtime.nanoseconds or after.ctime.nanoseconds != opened.ctime.nanoseconds) return error.TreeChanged;
    try sameInode(after, try dir.statFile(io, name, .{ .follow_symlinks = false }));
    return data;
}

pub const ClientProof = struct { id: []const u8, sha1: ?[20]u8 = null, sha256: ?[32]u8 = null, size: ?u64 };
pub const Receipt = struct { name: []const u8, bytes: []const u8, vanilla: bool };
pub const Identity = struct {
    minecraft_version: []const u8,
    loader: config.Loader,
    loader_version: ?[]const u8,
    receipt: ?Receipt = null,
    ambiguous_flattened: bool = false,
    client: ?ClientProof = null,
};
pub const max_install_receipt_bytes = 8 * 1024 * 1024;
pub const receipt_limit = max_install_receipt_bytes;
const receipt_string_limit = 4096;
pub const ReceiptArtifact = struct { path: []const u8, sha256: []const u8, size: u64, expected_sha1: ?[]const u8 = null, producer: ?usize = null, installer_member: ?[]const u8 = null };
const ReceiptBounds = struct { artifact_bindings: ?[]const ReceiptArtifact = null };

// Bound structure before dynamic Value maps/arrays can amplify a small document.
fn receiptPreflight(a: A, bytes: []const u8) !void {
    if (bytes.len > receipt_limit) return error.MetadataTooLarge;
    var scanner = std.json.Scanner.initCompleteInput(a, bytes);
    defer scanner.deinit();
    var depth: usize = 0;
    var tokens: usize = 0;
    var root_key = true;
    var expect_bindings = false;
    var bindings = false;
    var binding_count: usize = 0;
    var binding_key = true;
    var binding_fields: u6 = 0;
    while (true) {
        const token = scanner.nextAllocMax(a, .alloc_if_needed, receipt_string_limit) catch |err| return switch (err) {
            error.OutOfMemory => err,
            error.ValueTooLong => error.ResourceLimit,
            else => error.InvalidInstallReceipt,
        };
        defer switch (token) {
            .allocated_string, .allocated_number => |text| a.free(text),
            else => {},
        };
        tokens += 1;
        if (tokens > 65536) return error.ResourceLimit;
        if (tokens == 1 and token != .object_begin) return error.InvalidInstallReceipt;
        if (bindings and depth == 2 and token != .object_begin and token != .array_end) return error.InvalidInstallReceipt;
        switch (token) {
            .object_begin, .array_begin => {
                if (expect_bindings) {
                    if (token != .array_begin) return error.InvalidInstallReceipt;
                    bindings = true;
                    expect_bindings = false;
                }
                if (bindings and depth >= 3) return error.InvalidInstallReceipt;
                depth += 1;
                if (depth > 8) return error.ResourceLimit;
                if (bindings and depth == 3) {
                    binding_count += 1;
                    if (binding_count > 4096) return error.ResourceLimit;
                    binding_key = true;
                    binding_fields = 0;
                }
            },
            .object_end, .array_end => {
                if (bindings and depth == 3 and binding_fields & 7 != 7) return error.InvalidInstallReceipt;
                if (depth == 0) return error.InvalidInstallReceipt;
                depth -= 1;
                if (depth == 1) {
                    root_key = true;
                    bindings = false;
                }
            },
            .string, .allocated_string => |text| {
                if (text.len > receipt_string_limit) return error.ResourceLimit;
                if (depth == 1) {
                    if (root_key) {
                        expect_bindings = std.mem.eql(u8, text, "artifact_bindings");
                        root_key = false;
                    } else {
                        if (expect_bindings) return error.InvalidInstallReceipt;
                        root_key = true;
                    }
                } else if (bindings and depth == 3) {
                    if (binding_key) {
                        const bit: u6 = if (std.mem.eql(u8, text, "path")) 1 else if (std.mem.eql(u8, text, "sha256")) 2 else if (std.mem.eql(u8, text, "size")) 4 else if (std.mem.eql(u8, text, "expected_sha1")) 8 else if (std.mem.eql(u8, text, "producer")) 16 else if (std.mem.eql(u8, text, "installer_member")) 32 else return error.InvalidInstallReceipt;
                        if (binding_fields & bit != 0) return error.InvalidInstallReceipt;
                        binding_fields |= bit;
                    }
                    binding_key = !binding_key;
                }
            },
            .end_of_document => break,
            else => {
                switch (token) {
                    .number, .allocated_number => |text| if (text.len > receipt_string_limit) return error.ResourceLimit,
                    else => {},
                }
                if (depth == 1) {
                    if (expect_bindings) return error.InvalidInstallReceipt;
                    root_key = true;
                } else if (bindings and depth == 3) binding_key = !binding_key;
            },
        }
    }
    var typed = std.json.parseFromSlice(ReceiptBounds, a, bytes, .{ .ignore_unknown_fields = true, .max_value_len = receipt_string_limit }) catch |err| return if (err == error.OutOfMemory) err else error.InvalidInstallReceipt;
    defer typed.deinit();
    var aliases = std.StringHashMap(void).init(a);
    defer {
        var keys = aliases.keyIterator();
        while (keys.next()) |key| a.free(key.*);
        aliases.deinit();
    }
    if (typed.value.artifact_bindings) |entries| for (entries) |entry| {
        if (!std.mem.startsWith(u8, entry.path, "libraries/") or !lowerHex(entry.sha256, 64)) return error.InvalidInstallReceipt;
        if (entry.expected_sha1) |sha1| if (!lowerHex(sha1, 40)) return error.InvalidInstallReceipt;
        // Installer profile parser caps the processor pipeline at 256 entries.
        if (entry.producer) |producer| if (producer >= 256) return error.InvalidInstallReceipt;
        if (entry.installer_member) |member| {
            var parts = std.mem.splitScalar(u8, member, '/');
            while (parts.next()) |part| safe.component(part) catch return error.InvalidInstallReceipt;
        }
        var components = std.mem.splitScalar(u8, entry.path, '/');
        while (components.next()) |part| safe.component(part) catch return error.InvalidInstallReceipt;
        const key = try std.ascii.allocLowerString(a, entry.path);
        errdefer a.free(key);
        const found = try aliases.getOrPut(key);
        if (found.found_existing) return error.DuplicateArtifactPath;
    };
}
pub fn parseReceipt(a: A, bytes: []const u8) !std.json.Parsed(std.json.Value) {
    try receiptPreflight(a, bytes);
    return std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always, .max_value_len = receipt_string_limit }) catch |err| return if (err == error.OutOfMemory) err else error.InvalidInstallReceipt;
}
/// Caller owns the returned parsed arena and must call deinit().
pub fn parseInstallReceipt(a: A, bytes: []const u8) !std.json.Parsed(std.json.Value) {
    return parseReceipt(a, bytes);
}
pub fn fieldText(object: std.json.ObjectMap, name: []const u8) ![]const u8 {
    const value = object.get(name) orelse return error.InvalidInstallReceipt;
    if (value != .string) return error.InvalidInstallReceipt;
    return value.string;
}
fn lowerHex(text: []const u8, length: usize) bool {
    if (text.len != length) return false;
    for (text) |c| if (!(c >= '0' and c <= '9') and !(c >= 'a' and c <= 'f')) return false;
    return true;
}
fn optionalReceipt(a: A, io: std.Io, dir: Dir, name: []const u8) !?[]const u8 {
    return readDocument(a, io, dir, name, receipt_limit) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}
pub fn receiptIdentity(a: A, io: std.Io, dir: Dir, instance: config.Instance, document: metadata.Version, document_bytes: []const u8) !?Identity {
    const vanilla = try optionalReceipt(a, io, dir, ".vela-instance.json");
    const modded = try optionalReceipt(a, io, dir, ".vela-loader.json");
    if (vanilla != null and modded != null) return error.InvalidInstallReceipt;
    const bytes = vanilla orelse modded orelse return null;
    var parsed = try parseReceipt(a, bytes);
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidInstallReceipt;
    const object = parsed.value.object;
    const schema = object.get("schema_version") orelse return error.InvalidInstallReceipt;
    if (schema != .integer or schema.integer != 1) return error.InvalidInstallReceipt;
    const id = try fieldText(object, "instance_id");
    const name = try fieldText(object, "instance_name");
    const base = try fieldText(object, "minecraft_version");
    const kind = std.meta.stringToEnum(config.Loader, try fieldText(object, "loader")) orelse return error.InvalidInstallReceipt;
    if (!config.validId(id) or !config.validId(name) or !config.validId(base)) return error.InvalidInstallReceipt;
    if (!std.mem.eql(u8, name, instance.name) or !std.mem.eql(u8, document.id, name) or document.jar != null or document.inherits_from != null) return error.InvalidInstallReceipt;
    const version = object.get("loader_version") orelse return error.InvalidInstallReceipt;
    const loader_version: ?[]const u8 = if (kind == .vanilla) blk: {
        if (version != .null or vanilla == null) return error.InvalidInstallReceipt;
        break :blk null;
    } else blk: {
        if (version != .string or !config.validId(version.string) or modded == null) return error.InvalidInstallReceipt;
        break :blk try a.dupe(u8, version.string);
    };
    const expected = try fieldText(object, "metadata_sha256");
    if (!lowerHex(expected, 64)) return error.InvalidInstallReceipt;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(document_bytes, &digest, .{});
    const actual = std.fmt.bytesToHex(&digest, .lower);
    if (!std.mem.eql(u8, expected, &actual)) return error.InstallReceiptMismatch;
    const client_hash = try fieldText(object, "client_sha256");
    if (!lowerHex(client_hash, 64)) return error.InvalidInstallReceipt;
    var client_sha256: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&client_sha256, client_hash);
    const client_size = object.get("client_size") orelse return error.InvalidInstallReceipt;
    if (client_size != .integer or client_size.integer < 0) return error.InvalidInstallReceipt;
    if (object.get("client_jar")) |client_jar| {
        if (client_jar != .string) return error.InvalidInstallReceipt;
        const expected_jar = try std.fmt.allocPrint(a, "{s}.jar", .{instance.name});
        defer a.free(expected_jar);
        if (!std.mem.eql(u8, client_jar.string, expected_jar)) return error.InvalidInstallReceipt;
    }
    if (modded != null) {
        if (!lowerHex(try fieldText(object, "source_sha1"), 40) or !lowerHex(try fieldText(object, "profile_sha1"), 40)) return error.InvalidInstallReceipt;
        const url = try fieldText(object, "source_url");
        if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://")) return error.InvalidInstallReceipt;
    }
    return .{ .minecraft_version = try a.dupe(u8, base), .loader = kind, .loader_version = loader_version, .receipt = .{ .name = if (vanilla != null) ".vela-instance.json" else ".vela-loader.json", .bytes = bytes, .vanilla = vanilla != null }, .client = .{ .id = try a.dupe(u8, name), .sha256 = client_sha256, .size = @intCast(client_size.integer) } };
}
