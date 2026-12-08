//! Installed game prerequisite, asset index, and native artifact readiness checks.
const std = @import("std");
const builtin = @import("builtin");
const instance_preparation = @import("../instance_preparation.zig");
const providers = @import("../../core/content_providers.zig");
const manifest = @import("../../core/content_manifest.zig");
const fs = @import("../../core/content_fs.zig");
const instance_tx = @import("../../core/instance_transactions.zig");
const game_metadata = @import("../../core/minecraft/metadata/root.zig");
const metadata_loader = @import("../../core/minecraft/metadata_loader.zig");
const game_plan = @import("../../core/minecraft/install_plan.zig");
const native_verify = @import("../../core/minecraft/native_extract.zig");
const A = std.mem.Allocator;
const Io = std.Io;

fn optionalEqual(a: ?[]const u8, b: ?[]const u8) bool {
    return if (a) |av| (if (b) |bv| std.mem.eql(u8, av, bv) else false) else b == null;
}

test "content manager verifies exact index snapshot after a path replacement" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const original = try std.json.Stringify.valueAlloc(a, .{ .objects = std.json.Value{ .object = .empty } }, .{});
    defer a.free(original);
    var expected: game_metadata.Sha1 = undefined;
    std.crypto.hash.Sha1.hash(original, &expected, .{});
    const expected_hex = std.fmt.bytesToHex(&expected, .lower);
    try tmp.dir.writeFile(io, .{ .sub_path = "index.json", .data = original });
    const verified = (try fs.fingerprint(tmp.dir, io, "index.json", null, null)).?;
    try verified.verify(.{ .sha1 = &expected_hex }, original.len);
    const replacement = try a.dupe(u8, original);
    defer a.free(replacement);
    replacement[0] = '[';
    try tmp.dir.writeFile(io, .{ .sub_path = "index.json", .data = replacement });
    const parsed_snapshot = try fs.read(a, tmp.dir, io, "index.json", 1024);
    defer a.free(parsed_snapshot);
    try std.testing.expectError(error.HashMismatch, verifyIndexSnapshot(parsed_snapshot, expected, original.len));
    try verifyIndexSnapshot(original, expected, original.len);
    try std.testing.expectError(error.SizeMismatch, verifyIndexSnapshot(original, expected, original.len + 1));
    try std.testing.expectError(error.UnverifiableGamePrerequisite, verifyIndexSnapshot(original, expected, null));
}

fn verifyIndexSnapshot(bytes: []const u8, expected: game_metadata.Sha1, size: ?u64) !void {
    if (size == null) return error.UnverifiableGamePrerequisite;
    if (bytes.len != size.?) return error.SizeMismatch;
    var actual: game_metadata.Sha1 = undefined;
    std.crypto.hash.Sha1.hash(bytes, &actual, .{});
    if (!std.mem.eql(u8, &actual, &expected)) return error.HashMismatch;
}
pub fn isReady(job: anytype) !bool {
    const a = job.result.arena.allocator();
    const canonical_vanilla = job.instance.loader == .vanilla and job.instance.loader_version == null and
        std.mem.eql(u8, job.instance.name, job.instance.minecraft_version);
    var prepared: ?metadata_loader.PreparedVanilla = null;
    defer if (prepared) |*owned| owned.deinit();
    var proof = instance_tx.inspectInstalledLeased(a, job.io, job.paths.root, job.instance, .{ .cancel = job.cancelToken(), .worker_checks = true }, .{ .context = job, .recheck = @TypeOf(job.*).nestedAcquire }) catch |err| retry: {
        if (err != error.MissingInstallReceipt or !canonical_vanilla) return err;
        try job.check();
        const task = job.task orelse return error.InvalidPreparationGeneration;
        const target = try instance_preparation.existingVanillaTarget(job.paths.root, job.instance, task.id);
        const adapter = job.options.vanilla_preparation;
        prepared = try adapter.prepare(adapter.context, a, job.io, target, .{ .cancel = job.cancelToken(), .task = task });
        try job.check();
        break :retry try instance_tx.inspectInstalledLeased(a, job.io, job.paths.root, job.instance, .{
            .cancel = job.cancelToken(),
            .worker_checks = true,
            .trusted_vanilla = .{ .prepared = &prepared.?, .generation = task.id, .environment = target.environment },
        }, .{ .context = job, .recheck = @TypeOf(job.*).nestedAcquire });
    };
    defer proof.deinit();
    if (!std.mem.eql(u8, proof.instance.id, job.instance.id) or !std.mem.eql(u8, proof.instance.name, job.instance.name) or
        !std.mem.eql(u8, proof.instance.minecraft_version, job.instance.minecraft_version) or proof.instance.loader != job.instance.loader or
        !optionalEqual(proof.instance.loader_version, job.instance.loader_version)) return error.InstalledGameIdentityMismatch;
    const game = (try job.gameDirectory()) orelse return false;
    defer game.close(job.io);
    const descriptor_name = try std.fmt.allocPrint(a, "{s}.json", .{job.instance.name});
    const bytes = try fs.read(a, game, job.io, descriptor_name, providers.max_json_bytes);
    const bindings: []const ArtifactBinding = if (canonical_vanilla and proof.local_client_verified) &.{} else try gameReceiptBindings(job, game, bytes);
    var version = try game_metadata.version.parseSlice(a, bytes);
    defer version.deinit();
    const index = version.value.asset_index orelse return error.MissingAssetIndex;
    const index_hash = index.sha1 orelse return error.UnverifiableGamePrerequisite;
    const minecraft = try fs.openAbsolute(job.io, job.paths.minecraft);
    defer minecraft.close(job.io);
    const index_path = try std.fmt.allocPrint(a, "assets/indexes/{s}.json", .{index.id});
    const index_parent = try fs.parent(minecraft, job.io, index_path, false);
    defer index_parent.deinit(job.io);
    const index_bytes = fs.read(a, index_parent.dir, job.io, index_parent.name, 16 * 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    try verifyIndexSnapshot(index_bytes, index_hash, index.size);
    var assets = try game_metadata.asset_index.parseSlice(a, index_bytes);
    defer assets.deinit();
    const os_name = switch (builtin.os.tag) {
        .linux => "linux",
        .windows => "windows",
        .macos => "osx",
        else => return error.UnsupportedGamePlatform,
    };
    const game_path = try job.paths.instanceDirectory(job.instance.name);
    const client_relative_path = try @import("../../core/minecraft/layout.zig").installedClient(a, version.value);
    defer a.free(client_relative_path);
    var plan = try game_plan.buildInstalled(a, version.value, assets.value, .{ .os_name = os_name, .arch = @tagName(builtin.cpu.arch) }, .{
        .root = job.paths.minecraft,
        .client_relative_path = client_relative_path,
        .instance_name = job.instance.name,
        .game_directory = game_path,
    });
    defer plan.deinit();
    for (plan.value.files) |file| {
        const expected = try gameFileExpected(job, file, bindings);
        const relative = try gameRelative(job, file.path);
        const actual = (try fs.fingerprint(minecraft, job.io, relative, job.cancelToken(), null)) orelse return false;
        try actual.verify(expected.hashes, expected.size);
    }
    for (plan.value.native_checks) |check| {
        if (check.suitability == .incompatible) return error.NativePrerequisiteUnsupported;
        try verifyNativeArchive(job, minecraft, check.archive_path, plan.value.files, bindings, check.classic_family);
    }
    // Launch extracts legacy natives; content readiness only verifies each source.
    for (plan.value.native_extractions) |extraction| {
        var checked = false;
        for (plan.value.native_checks) |check| if (std.mem.eql(u8, check.archive_path, extraction.archive_path)) {
            checked = true;
            break;
        };
        if (!checked) try verifyNativeArchive(job, minecraft, extraction.archive_path, plan.value.files, bindings, extraction.classic_family);
    }
    for (plan.value.asset_materializations) |file| if (!try plannedFileReady(job, minecraft, file.destination, file.sha1, file.size)) return false;
    try @TypeOf(job.*).nestedAcquire(job, job.instance.id);
    return true;
}
const ArtifactBinding = struct { path: []const u8, sha256: []const u8, size: u64 };
const GameFileExpected = struct { hashes: providers.Hashes, size: u64 };
test "content manager native baseline rejects every source identity field" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "source", .data = "source" });
    const source = try fs.openRegular(tmp.dir, io, "source");
    defer source.close(io);
    const baseline = try source.stat(io);
    try checkNativeSourceStat(baseline, baseline);
    inline for (.{ "inode", "size", "nlink", "kind", "mtime", "ctime" }) |field| {
        var changed = baseline;
        if (comptime std.mem.eql(u8, field, "kind")) {
            changed.kind = .directory;
        } else if (comptime std.mem.eql(u8, field, "mtime") or std.mem.eql(u8, field, "ctime")) {
            @field(changed, field).nanoseconds += 1;
        } else {
            @field(changed, field) += 1;
        }
        try std.testing.expectError(error.NativeSourceChanged, checkNativeSourceStat(baseline, changed));
    }
    var unsafe = baseline;
    unsafe.nlink = 2;
    try std.testing.expectError(error.NativeSourceChanged, checkNativeSourceStat(unsafe, unsafe));
    unsafe = baseline;
    unsafe.kind = .directory;
    try std.testing.expectError(error.NativeSourceChanged, checkNativeSourceStat(unsafe, unsafe));
}

test "content manager native baseline rejects wrong CPU ABA with identical trusted hashes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Hook = struct {
        var source: std.Io.File = undefined;
        var baseline: std.Io.File.Stat = undefined;
        var original: []const u8 = undefined;
        var replacement: []const u8 = undefined;
        var stats: usize = 0;
        var mutations: usize = 0;
        var delegate: @TypeOf(io.vtable.fileStat) = undefined;
        fn change(bytes: []const u8) !void {
            try source.writePositionalAll(io, bytes, 0);
            try source.setTimestamps(io, .{ .modify_timestamp = .{ .new = baseline.mtime } });
            mutations += 1;
        }
        fn stat(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
            if (file.handle != source.handle) return delegate(userdata, file);
            stats += 1;
            if (stats == 4) change(original) catch return error.Unexpected;
            var result = try delegate(userdata, file);
            // Keep the modeled mutation observable independently of filesystem clock resolution.
            if (mutations != 0) result.ctime.nanoseconds = baseline.ctime.nanoseconds + 1;
            // Return the pre-inspection baseline, then inspect actual good B.
            if (stats == 2) change(replacement) catch return error.Unexpected;
            return result;
        }
        fn archive(machine: u16) [188]u8 {
            var bytes: [188]u8 = @splat(0);
            var elf: [64]u8 = @splat(0);
            @memcpy(elf[0..4], "\x7fELF");
            elf[4] = 2;
            elf[5] = 1;
            elf[6] = 1;
            elf[16] = 3;
            std.mem.writeInt(u16, elf[18..20], machine, .little);
            elf[20] = 1;
            elf[52] = 64;
            const crc = std.hash.Crc32.hash(&elf);
            std.mem.writeInt(u32, bytes[0..4], 0x04034b50, .little);
            std.mem.writeInt(u16, bytes[4..6], 20, .little);
            std.mem.writeInt(u32, bytes[14..18], crc, .little);
            std.mem.writeInt(u32, bytes[18..22], 64, .little);
            std.mem.writeInt(u32, bytes[22..26], 64, .little);
            std.mem.writeInt(u16, bytes[26..28], 13, .little);
            @memcpy(bytes[30..43], "libfixture.so");
            @memcpy(bytes[43..107], &elf);
            std.mem.writeInt(u32, bytes[107..111], 0x02014b50, .little);
            std.mem.writeInt(u16, bytes[111..113], 20, .little);
            std.mem.writeInt(u16, bytes[113..115], 20, .little);
            std.mem.writeInt(u32, bytes[123..127], crc, .little);
            std.mem.writeInt(u32, bytes[127..131], 64, .little);
            std.mem.writeInt(u32, bytes[131..135], 64, .little);
            std.mem.writeInt(u16, bytes[135..137], 13, .little);
            @memcpy(bytes[153..166], "libfixture.so");
            std.mem.writeInt(u32, bytes[166..170], 0x06054b50, .little);
            std.mem.writeInt(u16, bytes[174..176], 1, .little);
            std.mem.writeInt(u16, bytes[176..178], 1, .little);
            std.mem.writeInt(u32, bytes[178..182], 59, .little);
            std.mem.writeInt(u32, bytes[182..186], 107, .little);
            return bytes;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const wrong = Hook.archive(183);
    const good = Hook.archive(62);
    const source = try tmp.dir.createFile(io, "native.jar", .{ .read = true });
    defer source.close(io);
    try source.writePositionalAll(io, &wrong, 0);
    Hook.source = source;
    Hook.original = &wrong;
    Hook.replacement = &good;
    Hook.baseline = try source.stat(io);
    Hook.delegate = io.vtable.fileStat;
    Hook.stats = 0;
    Hook.mutations = 0;
    var table = io.vtable.*;
    table.fileStat = Hook.stat;
    const injected: std.Io = .{ .userdata = io.userdata, .vtable = &table };
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(&wrong, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const expected: GameFileExpected = .{ .hashes = .{ .sha1 = &hex }, .size = wrong.len };
    try std.testing.expectError(error.NativeArchitectureMismatch, native_verify.inspectFile(a, io, source, "x86_64", null));
    // The old hash/inspect/hash sequence accepts A, inspecting only good B.
    _ = try source.stat(injected);
    const first = try fs.stream(source, null, injected, providers.max_file_bytes, null, null);
    try first.verify(expected.hashes, expected.size);
    _ = try source.stat(injected);
    try native_verify.inspectFile(a, injected, source, "x86_64", null);
    const restored = try source.stat(injected);
    const last = try fs.stream(source, null, injected, providers.max_file_bytes, null, null);
    try last.verify(expected.hashes, expected.size);
    try std.testing.expectEqual(Hook.baseline.mtime.nanoseconds, restored.mtime.nanoseconds);
    try std.testing.expect(restored.ctime.nanoseconds != Hook.baseline.ctime.nanoseconds);
    try std.testing.expectEqual(@as(usize, 2), Hook.mutations);
    Hook.baseline = try source.stat(io);
    Hook.stats = 0;
    Hook.mutations = 0;
    var cursor = source.readerStreaming(io, &.{});
    var prefix: [4]u8 = undefined;
    try cursor.interface.readSliceAll(&prefix);
    try std.testing.expectError(error.NativeSourceChanged, verifyNativeSource(a, injected, source, expected, "x86_64", null));
    try std.testing.expectEqual(@as(usize, 2), Hook.mutations);
    try cursor.interface.readSliceAll(&prefix);
    try std.testing.expectEqualSlices(u8, wrong[4..8], &prefix);
    const final = try fs.stream(source, null, io, providers.max_file_bytes, null, null);
    try final.verify(expected.hashes, expected.size);
}

fn verifyNativeArchive(job: anytype, minecraft: std.Io.Dir, path: []const u8, files: []const game_plan.File, bindings: []const ArtifactBinding, family: ?native_verify.ClassicFamily) !void {
    var expected: ?GameFileExpected = null;
    for (files) |file| if (std.mem.eql(u8, file.path, path)) {
        expected = try gameFileExpected(job, file, bindings);
        break;
    };
    const verified = expected orelse return error.UnverifiableGamePrerequisite;
    const relative = try gameRelative(job, path);
    const leaf = try fs.parent(minecraft, job.io, relative, false);
    defer leaf.deinit(job.io);
    const source = try fs.openRegular(leaf.dir, job.io, leaf.name);
    defer source.close(job.io);
    try verifyNativeSourceWithFamily(job.result.arena.allocator(), job.io, source, verified, @tagName(builtin.cpu.arch), job.cancelToken(), family);
}
fn verifyNativeSource(a: A, io: std.Io, source: std.Io.File, expected: GameFileExpected, cpu: []const u8, cancel: ?*const std.atomic.Value(bool)) !void {
    return verifyNativeSourceWithFamily(a, io, source, expected, cpu, cancel, null);
}
fn verifyNativeSourceWithFamily(a: A, io: std.Io, source: std.Io.File, expected: GameFileExpected, cpu: []const u8, cancel: ?*const std.atomic.Value(bool), family: ?native_verify.ClassicFamily) !void {
    const baseline = try source.stat(io);
    try checkNativeSourceStat(baseline, baseline);
    const before = try fs.stream(source, null, io, providers.max_file_bytes, cancel, null);
    try before.verify(expected.hashes, expected.size);
    try checkNativeSourceStat(baseline, try source.stat(io));
    try native_verify.inspectFileWithFamily(a, io, source, cpu, cancel, family);
    try checkNativeSourceStat(baseline, try source.stat(io));
    const after = try fs.stream(source, null, io, providers.max_file_bytes, cancel, null);
    try after.verify(expected.hashes, expected.size);
    try checkNativeSourceStat(baseline, try source.stat(io));
}
fn checkNativeSourceStat(before: std.Io.File.Stat, after: std.Io.File.Stat) !void {
    if (before.kind != .file or before.nlink != 1 or
        after.kind != before.kind or after.nlink != before.nlink or
        after.inode != before.inode or after.size != before.size or
        after.mtime.nanoseconds != before.mtime.nanoseconds or
        after.ctime.nanoseconds != before.ctime.nanoseconds) return error.NativeSourceChanged;
}
fn gameRelative(job: anytype, absolute_path: []const u8) ![]const u8 {
    const relative = try std.fs.path.relative(job.result.arena.allocator(), job.paths.minecraft, null, job.paths.minecraft, absolute_path);
    if (builtin.os.tag == .windows) for (relative) |*byte| {
        if (byte.* == 92) byte.* = '/';
    };
    if (!manifest.safeRelativePath(relative)) return error.UnsafeGamePrerequisite;
    return relative;
}
fn gameFileExpected(job: anytype, file: game_plan.File, bindings: []const ArtifactBinding) !GameFileExpected {
    if (file.sha1) |hash| {
        const hex = std.fmt.bytesToHex(&hash, .lower);
        return .{ .hashes = .{ .sha1 = try job.result.arena.allocator().dupe(u8, &hex) }, .size = file.size orelse return error.UnverifiableGamePrerequisite };
    }
    const relative = try gameRelative(job, file.path);
    if (!std.mem.startsWith(u8, relative, "libraries/")) return error.UnverifiableGamePrerequisite;
    for (bindings) |binding| if (std.mem.eql(u8, relative, binding.path)) {
        if (file.size) |size| if (size != binding.size) return error.ArtifactBindingSizeMismatch;
        return .{ .hashes = .{ .sha256 = binding.sha256 }, .size = binding.size };
    };
    return error.UnverifiableGamePrerequisite;
}
fn lowerSha256(value: []const u8) bool {
    if (value.len != 64) return false;
    for (value) |byte| if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return false;
    return true;
}
fn bindingAncestor(parent: []const u8, child: []const u8) bool {
    return parent.len < child.len and child[parent.len] == '/' and std.ascii.eqlIgnoreCase(parent, child[0..parent.len]);
}
fn gameReceiptBindings(job: anytype, game: Io.Dir, metadata_bytes: []const u8) ![]const ArtifactBinding {
    const a = job.result.arena.allocator();
    const name = if (job.instance.loader == .vanilla) ".vela-instance.json" else ".vela-loader.json";
    const bytes = try fs.read(a, game, job.io, name, instance_tx.max_install_receipt_bytes);
    var parsed = try instance_tx.parseInstallReceipt(a, bytes);
    defer parsed.deinit();
    const value = parsed.value;
    if (value != .object or try providers.Json.number(value, "schema_version") != 1 or
        !std.mem.eql(u8, try providers.Json.text(value, "instance_id"), job.instance.id) or
        !std.mem.eql(u8, try providers.Json.text(value, "instance_name"), job.instance.name) or
        !std.mem.eql(u8, try providers.Json.text(value, "minecraft_version"), job.instance.minecraft_version) or
        !std.mem.eql(u8, try providers.Json.text(value, "loader"), @tagName(job.instance.loader))) return error.InstalledGameIdentityMismatch;
    const version = try providers.Json.field(value, "loader_version");
    if (job.instance.loader == .vanilla) {
        if (version != .null or job.instance.loader_version != null) return error.InstalledGameIdentityMismatch;
    } else {
        if (version != .string or !std.mem.eql(u8, version.string, job.instance.loader_version orelse return error.InstalledGameIdentityMismatch)) return error.InstalledGameIdentityMismatch;
    }
    var metadata_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(metadata_bytes, &metadata_hash, .{});
    const metadata_hex = std.fmt.bytesToHex(&metadata_hash, .lower);
    if (!std.mem.eql(u8, try providers.Json.text(value, "metadata_sha256"), &metadata_hex)) return error.MetadataReceiptMismatch;
    const client_hash = try providers.Json.text(value, "client_sha256");
    if (!lowerSha256(client_hash)) return error.InvalidLoaderArtifactBindings;
    const jar = try std.fmt.allocPrint(a, "{s}.jar", .{job.instance.name});
    const client = (try fs.fingerprint(game, job.io, jar, job.cancelToken(), null)) orelse return error.MissingGamePrerequisite;
    try client.verify(.{ .sha256 = client_hash }, try providers.Json.number(value, "client_size"));
    if (job.instance.loader == .vanilla) return &.{};
    const raw = value.object.get("artifact_bindings") orelse return &.{};
    const items = try providers.Json.array(raw);
    if (items.len > 4096) return error.InvalidLoaderArtifactBindings;
    const result = try a.alloc(ArtifactBinding, items.len);
    for (items, 0..) |item, index| {
        const path = try providers.Json.text(item, "path");
        const hash = try providers.Json.text(item, "sha256");
        if (path.len > 4096 or !manifest.safeRelativePath(path) or !std.mem.startsWith(u8, path, "libraries/") or !lowerSha256(hash)) return error.InvalidLoaderArtifactBindings;
        for (result[0..index]) |previous| if (std.ascii.eqlIgnoreCase(path, previous.path) or bindingAncestor(path, previous.path) or bindingAncestor(previous.path, path)) return error.InvalidLoaderArtifactBindings;
        result[index] = .{ .path = try a.dupe(u8, path), .sha256 = try a.dupe(u8, hash), .size = try providers.Json.number(item, "size") };
    }
    return result;
}
fn plannedFileReady(job: anytype, minecraft: Io.Dir, absolute_path: []const u8, hash: game_metadata.Sha1, size: ?u64) !bool {
    const relative = try std.fs.path.relative(job.result.arena.allocator(), job.paths.minecraft, null, job.paths.minecraft, absolute_path);
    if (builtin.os.tag == .windows) for (relative) |*byte| {
        if (byte.* == '\\') byte.* = '/';
    };
    if (!manifest.safeRelativePath(relative)) return error.UnsafeGamePrerequisite;
    const actual = (try fs.fingerprint(minecraft, job.io, relative, job.cancelToken(), null)) orelse return false;
    const hex = std.fmt.bytesToHex(&hash, .lower);
    try actual.verify(.{ .sha1 = &hex }, size);
    return true;
}
