//! Worker-only bounded local pack inspection and preparation. Inspection only
//! owns private staging; preparation requires the caller's instance reservation.
//! Neither phase installs game files. Execute Prepared through content_install
//! and clean owned stages on the worker before releasing the reservation.
const std = @import("std");
const config = @import("config.zig");
const pack_loader_version = @import("pack_loader_version.zig");
const instances = @import("instances.zig");
const manifest = @import("content_manifest.zig");
const providers = @import("content_providers.zig");
const content_install = @import("content_install.zig");
const archive = @import("safe_archive.zig");
const fs = @import("content_fs.zig");
const diagnostic_log = @import("diagnostic_log.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
pub const CancelToken = std.atomic.Value(bool);
const stage_directory = "pack-imports";
/// Shared compressed archive cap for online downloads and local imports.
pub const archive_limit: u64 = 2 * 1024 * 1024 * 1024;

/// Bounded, caller-owned diagnostic; survives failed preparation arena cleanup.
pub const Diagnostics = struct {
    path: [1025]u8 = @splat(0),
    len: usize = 0,

    pub fn setPath(self: *Diagnostics, value: []const u8) void {
        self.len = @min(value.len, self.path.len - 1);
        @memcpy(self.path[0..self.len], value[0..self.len]);
        self.path[self.len] = 0;
    }
    pub fn pathSlice(self: *const Diagnostics) []const u8 {
        return self.path[0..self.len];
    }
};
const TargetPolicy = struct {
    initial_worlds: bool = false,
    diagnostics: ?*Diagnostics = null,
};
pub const InitialWorldFile = struct {
    path: []const u8,
    source_absolute_path: []const u8,
    fingerprint: fs.Fingerprint,
};

pub const Inspection = struct {
    arena: std.heap.ArenaAllocator,
    parsed: providers.Owned(manifest.PackPlan),
    pack: manifest.PackPlan,
    provider: providers.Provider,
    source_sha256: [64]u8,
    archive_absolute_path: []const u8,
    stage_absolute_path: []const u8,

    pub fn deinit(self: *Inspection) void {
        self.parsed.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn cleanup(self: *const Inspection, io: Io) !void {
        try cleanupStage(io, self.stage_absolute_path);
    }
};

pub const Prepared = struct {
    arena: std.heap.ArenaAllocator,
    parsed: ?providers.Owned(manifest.PackPlan) = null,
    pack: manifest.PackPlan,
    files: []const manifest.InstallFile,
    manual_files: []const content_install.ManualFile,
    initial_world_files: []const InitialWorldFile = &.{},
    stage_absolute_path: []const u8,
    owns_stage: bool = true,
    instance_id: []const u8,
    instance_name: []const u8,

    /// Memory only. Does not remove staging and may run after worker cleanup.
    pub fn deinit(self: *Prepared) void {
        if (self.parsed) |*owned| owned.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    /// Filesystem only, on the owning worker while its reservation is held.
    pub fn cleanup(self: *const Prepared, io: Io) !void {
        if (self.owns_stage) try cleanupStage(io, self.stage_absolute_path);
    }
};

/// Copy only into the caller-owned fresh game stage, before atomic publication.
/// Refuse even an empty existing saves root; failure removes only our new root.
pub fn copyInitialWorlds(prepared: *const Prepared, io: Io, stage: Io.Dir, cancel: ?*const CancelToken, diagnostics: ?*Diagnostics) !void {
    try fs.cancelled(io, cancel, null);
    if (prepared.initial_world_files.len == 0) return;
    if (diagnostics) |d| d.setPath("saves");
    if (try fs.inspectEntry(stage, io, "saves") != null) return error.PackGameCollision;
    try stage.createDir(io, "saves", fs.privatePermissions(true));
    errdefer stage.deleteTree(io, "saves") catch {};
    for (prepared.initial_world_files) |file| {
        if (diagnostics) |d| d.setPath(file.path);
        try fs.cancelled(io, cancel, null);
        try checkedOverride(file.path, null, true);
        if (!worldFilePath(file.path)) return error.ProtectedPath;
        const from = try fs.openAbsolute(io, std.fs.path.dirname(file.source_absolute_path) orelse return error.UnsafePath);
        defer from.close(io);
        const source = try fs.openRegular(from, io, std.fs.path.basename(file.source_absolute_path));
        defer source.close(io);
        const to = try fs.parent(stage, io, file.path, true);
        defer to.deinit(io);
        const actual = try fs.copy(source, to.dir, io, to.name, 1024 * 1024 * 1024, cancel, null);
        try actual.verify(.{ .sha256 = &file.fingerprint.sha256 }, file.fingerprint.size);
    }
    try fs.cancelled(io, cancel, null);
    try fs.syncDir(stage, io);
    if (diagnostics) |d| d.len = 0;
}

/// Can clean abandoned stages without retaining Prepared's arena. Only accepts
/// our private stage layout, never arbitrary supplied archive/game paths.
pub fn cleanup(io: Io, stage_absolute_path: []const u8) !void {
    try cleanupStage(io, stage_absolute_path);
}
fn cleanupStage(io: Io, path: []const u8) !void {
    if (!std.fs.path.isAbsolute(path)) return error.UnsafeStagePath;
    const name = std.fs.path.basename(path);
    if (name.len != 39 or !std.mem.startsWith(u8, name, "import-")) return error.UnsafeStagePath;
    for (name[7..]) |c| if (!std.ascii.isHex(c) or std.ascii.isUpper(c)) return error.UnsafeStagePath;
    const parent_path = std.fs.path.dirname(path) orelse return error.UnsafeStagePath;
    if (!std.mem.eql(u8, std.fs.path.basename(parent_path), stage_directory)) return error.UnsafeStagePath;
    const vela_path = std.fs.path.dirname(parent_path) orelse return error.UnsafeStagePath;
    if (!std.mem.eql(u8, std.fs.path.basename(vela_path), ".vela")) return error.UnsafeStagePath;
    const parent = fs.openAbsolute(io, parent_path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer parent.close(io);
    if (try fs.inspectEntry(parent, io, name) == null) return;
    const stage = try fs.child(parent, io, name, false, true);
    stage.close(io);
    try parent.deleteTree(io, name);
}

pub fn inspect(a: Allocator, io: Io, paths: *const instances.Paths, archive_absolute_path: []const u8, cancel: ?*const CancelToken, diagnostics: ?*Diagnostics) !Inspection {
    return inspectWithExpectation(a, io, paths, archive_absolute_path, null, cancel, diagnostics);
}

const ArchiveExpectation = struct { hashes: providers.Hashes, size: ?u64 };

/// Verify untrusted downloader output while copying it into private staging.
/// No archive bytes are extracted until all supplied hashes and size match.
/// The caller retains ownership of the source; it is never moved or modified.
pub fn inspectVerified(a: Allocator, io: Io, paths: *const instances.Paths, archive_absolute_path: []const u8, hashes: providers.Hashes, size: ?u64, cancel: ?*const CancelToken, diagnostics: ?*Diagnostics) !Inspection {
    try providers.validateHashes(hashes);
    return inspectWithExpectation(a, io, paths, archive_absolute_path, .{ .hashes = hashes, .size = size }, cancel, diagnostics);
}

fn inspectWithExpectation(a: Allocator, io: Io, paths: *const instances.Paths, archive_absolute_path: []const u8, expected: ?ArchiveExpectation, cancel: ?*const CancelToken, diagnostics: ?*Diagnostics) !Inspection {
    if (diagnostics) |d| d.len = 0;
    try fs.cancelled(io, cancel, null);
    if (!std.fs.path.isAbsolute(archive_absolute_path) or std.mem.indexOfScalar(u8, archive_absolute_path, 0) != null) return error.ArchivePathNotAbsolute;
    const ext = std.fs.path.extension(archive_absolute_path);
    const provider: providers.Provider = if (std.ascii.eqlIgnoreCase(ext, ".mrpack")) .modrinth else if (std.ascii.eqlIgnoreCase(ext, ".zip")) .curseforge else return error.UnsupportedPackArchive;
    return inspectArchive(a, io, paths, archive_absolute_path, provider, null, expected, cancel, diagnostics);
}

pub fn prepare(a: Allocator, io: Io, paths: *const instances.Paths, instance: config.Instance, archive_absolute_path: []const u8, cancel: ?*const CancelToken) !Prepared {
    try fs.cancelled(io, cancel, null);
    if (!fs.safeComponent(instance.id) or !fs.safeComponent(instance.name)) return error.UnsafeInstance;
    var inspection = try inspect(a, io, paths, archive_absolute_path, cancel, null);
    var owned = true;
    defer if (owned) inspection.deinit();
    errdefer if (owned) inspection.cleanup(io) catch {};
    const prepared = try finishPrepare(io, instance, &inspection, cancel, .{});
    owned = false;
    return prepared;
}

/// Reuses the inspected private copy, never the mutable original archive. The
/// caller retains the inspection and must clean it after the owning worker joins.
pub fn prepareInspected(a: Allocator, io: Io, paths: *const instances.Paths, instance: config.Instance, inspection: *const Inspection, cancel: ?*const CancelToken) !Prepared {
    return prepareInspectedImpl(a, io, paths, instance, inspection, cancel, .{});
}

/// Only for a new instance's private precommit stage. Initial worlds are never
/// included in the updatable content manifest or pack membership.
pub fn prepareNewInstance(a: Allocator, io: Io, _: *const instances.Paths, instance: config.Instance, inspection: *const Inspection, cancel: ?*const CancelToken, diagnostics: ?*Diagnostics) !Prepared {
    if (diagnostics) |d| d.len = 0;
    return prepareBorrowedStage(a, io, instance, inspection, cancel, .{ .initial_worlds = true, .diagnostics = diagnostics });
}

/// Reuse the already-extracted private inspection stage while `inspection` remains alive,
/// avoiding a second full archive copy and ZIP extraction during new-instance installation.
fn prepareBorrowedStage(a: Allocator, io: Io, instance: config.Instance, inspection: *const Inspection, cancel: ?*const CancelToken, policy: TargetPolicy) !Prepared {
    try fs.cancelled(io, cancel, null);
    if (!fs.safeComponent(instance.id) or !fs.safeComponent(instance.name)) return error.UnsafeInstance;
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    return finishPrepareInto(&arena, null, io, instance, inspection.pack, inspection.stage_absolute_path, false, cancel, policy);
}

fn prepareInspectedImpl(a: Allocator, io: Io, paths: *const instances.Paths, instance: config.Instance, inspection: *const Inspection, cancel: ?*const CancelToken, policy: TargetPolicy) !Prepared {
    try fs.cancelled(io, cancel, null);
    if (!fs.safeComponent(instance.id) or !fs.safeComponent(instance.name)) return error.UnsafeInstance;
    const extracted_path = try std.fs.path.join(a, &.{ inspection.stage_absolute_path, "extracted" });
    defer a.free(extracted_path);
    const extracted = try fs.openAbsolute(io, extracted_path);
    defer extracted.close(io);
    try validatePackTargets(a, io, extracted, inspection.pack, instance.name, cancel, policy);
    try compatible(a, instance, inspection.pack);
    var next = try inspectArchive(a, io, paths, inspection.archive_absolute_path, inspection.provider, inspection.source_sha256, null, cancel, policy.diagnostics);
    var owned = true;
    defer if (owned) next.deinit();
    errdefer if (owned) next.cleanup(io) catch {};
    const prepared = try finishPrepare(io, instance, &next, cancel, policy);
    owned = false;
    return prepared;
}

fn inspectArchive(a: Allocator, io: Io, paths: *const instances.Paths, archive_absolute_path: []const u8, provider: providers.Provider, expected_hash: ?[64]u8, expected: ?ArchiveExpectation, cancel: ?*const CancelToken, diagnostics: ?*Diagnostics) !Inspection {
    const inspection_started = Io.Clock.awake.now(io).nanoseconds;
    diagnostic_log.write(.info, .pack, "inspection_begin file={s}", .{archive_absolute_path});
    errdefer diagnostic_log.write(.err, .pack, "inspection_failed elapsed_ms={d} file={s}", .{ @divTrunc(Io.Clock.awake.now(io).nanoseconds - inspection_started, std.time.ns_per_ms), archive_absolute_path });
    try fs.cancelled(io, cancel, null);
    if (!std.fs.path.isAbsolute(archive_absolute_path) or std.mem.indexOfScalar(u8, archive_absolute_path, 0) != null) return error.ArchivePathNotAbsolute;
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const aa = arena.allocator();
    const root = try fs.openAbsolute(io, paths.root);
    defer root.close(io);
    const vela = try fs.child(root, io, ".vela", true, false);
    defer vela.close(io);
    const stages = try fs.child(vela, io, stage_directory, true, true);
    defer stages.close(io);
    var random: [16]u8 = undefined;
    try Io.randomSecure(io, &random);
    const stage_name = try std.fmt.allocPrint(aa, "import-{s}", .{std.fmt.bytesToHex(random, .lower)});
    const stage_path = try std.fs.path.join(aa, &.{ paths.vela, stage_directory, stage_name });
    try stages.createDir(io, stage_name, fs.privatePermissions(true));
    errdefer stages.deleteTree(io, stage_name) catch {};
    const stage = try fs.child(stages, io, stage_name, false, true);
    defer stage.close(io);
    const source_parent = try fs.openAbsolute(io, std.fs.path.dirname(archive_absolute_path) orelse return error.UnsafePath);
    defer source_parent.close(io);
    const source = try fs.openRegular(source_parent, io, std.fs.path.basename(archive_absolute_path));
    defer source.close(io);
    if ((try source.stat(io)).size > archive_limit) return error.ArchiveLimitExceeded;
    // Public inspection detects the provider from this owned copy on reinspection.
    const archive_name = if (provider == .modrinth) "archive.mrpack" else "archive.zip";
    const copy_started = Io.Clock.awake.now(io).nanoseconds;
    const source_hash = try fs.copy(source, stage, io, archive_name, archive_limit, cancel, null);
    if (expected) |value| try source_hash.verify(value.hashes, value.size);
    diagnostic_log.write(.info, .pack, "archive_copy_verified elapsed_ms={d} bytes={d} file={s}", .{ @divTrunc(Io.Clock.awake.now(io).nanoseconds - copy_started, std.time.ns_per_ms), source_hash.size, archive_absolute_path });
    if (expected_hash) |inspected_hash| {
        if (!std.mem.eql(u8, &source_hash.sha256, &inspected_hash)) return error.InspectedArchiveChanged;
    }
    const copied_path = try std.fs.path.join(aa, &.{ stage_path, archive_name });
    const extracted = try fs.child(stage, io, "extracted", true, true);
    defer extracted.close(io);
    const extract_started = Io.Clock.awake.now(io).nanoseconds;
    var result = try archive.extract(aa, io, copied_path, extracted, .zip, .{
        .max_archive_bytes = archive_limit,
        .max_file_bytes = 1024 * 1024 * 1024,
        .max_entries = 16_384,
        .max_paths = 32_768,
        .max_path_bytes = manifest.max_path_bytes,
        .max_path_depth = 18,
    }, cancel);
    diagnostic_log.write(.info, .pack, "archive_extracted elapsed_ms={d} file={s}", .{ @divTrunc(Io.Clock.awake.now(io).nanoseconds - extract_started, std.time.ns_per_ms), archive_absolute_path });
    defer result.deinit(aa);
    try fs.cancelled(io, cancel, null);
    const index_name = if (provider == .modrinth) "modrinth.index.json" else "manifest.json";
    const other_index = if (provider == .modrinth) "manifest.json" else "modrinth.index.json";
    if (try fs.inspectEntry(extracted, io, other_index) != null) {
        if (try fs.inspectEntry(extracted, io, index_name) != null) return error.AmbiguousPackFormat;
        return error.PackFormatMismatch;
    }
    const bytes = try fs.read(aa, extracted, io, index_name, providers.max_json_bytes);
    // Local archive identities are content-addressed provenance, not provider IDs
    // resolved through an API. In particular they do not claim a CF operation.
    const identity: manifest.PackIdentity = .{
        .provider = provider,
        .project_id = try std.fmt.allocPrint(aa, "local-{s}", .{source_hash.sha256}),
        .version_id = try aa.dupe(u8, &source_hash.sha256),
    };
    // The nested owner must not retain an allocator pointing at our movable arena.
    var parsed = if (provider == .modrinth) try manifest.parseMrpack(a, bytes, identity, .client) else try manifest.parseCurseForgePack(a, bytes, identity);
    errdefer parsed.deinit();
    try validatePackTargets(aa, io, extracted, parsed.value, null, cancel, .{ .initial_worlds = true, .diagnostics = diagnostics });
    diagnostic_log.write(.info, .pack, "inspection_complete elapsed_ms={d} file={s}", .{ @divTrunc(Io.Clock.awake.now(io).nanoseconds - inspection_started, std.time.ns_per_ms), archive_absolute_path });
    return .{
        .arena = arena,
        .parsed = parsed,
        .pack = parsed.value,
        .provider = provider,
        .source_sha256 = source_hash.sha256,
        .archive_absolute_path = copied_path,
        .stage_absolute_path = stage_path,
    };
}

fn finishPrepare(io: Io, instance: config.Instance, inspection: *Inspection, cancel: ?*const CancelToken, policy: TargetPolicy) !Prepared {
    return finishPrepareInto(&inspection.arena, inspection.parsed, io, instance, inspection.pack, inspection.stage_absolute_path, true, cancel, policy);
}

fn finishPrepareInto(arena: *std.heap.ArenaAllocator, parsed: ?providers.Owned(manifest.PackPlan), io: Io, instance: config.Instance, base_pack: manifest.PackPlan, stage_path: []const u8, owns_stage: bool, cancel: ?*const CancelToken, policy: TargetPolicy) !Prepared {
    try fs.cancelled(io, cancel, null);
    const aa = arena.allocator();
    const extracted_path = try std.fs.path.join(aa, &.{ stage_path, "extracted" });
    const extracted = try fs.openAbsolute(io, extracted_path);
    defer extracted.close(io);
    try validatePackTargets(aa, io, extracted, base_pack, instance.name, cancel, policy);
    try compatible(aa, instance, base_pack);
    const identity = base_pack.identity;
    var files: std.ArrayList(manifest.InstallFile) = .empty;
    try files.appendSlice(aa, base_pack.files);
    for (files.items, 0..) |file, i| {
        try safeTarget(file.record.path);
        for (files.items[0..i]) |other| if (targetCollision(file.record.path, other.record.path)) return error.PathCollision;
    }
    var manual: std.ArrayList(content_install.ManualFile) = .empty;
    var worlds: std.ArrayList(InitialWorldFile) = .empty;
    var context: Walk = .{ .a = aa, .io = io, .cancel = cancel, .identity = identity, .files = &files, .manual = &manual, .worlds = &worlds, .policy = policy };
    for (base_pack.override_layers) |layer| {
        try fs.cancelled(io, cancel, null);
        try safeLayer(layer);
        const dir = fs.descend(extracted, io, layer, false) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer dir.close(io);
        const absolute = try std.fs.path.join(aa, &.{ stage_path, "extracted", layer });
        context.allow_worlds = policy.initial_worlds;
        try context.walk(dir, absolute, "", 0);
    }
    for (base_pack.initial_world_files) |file| {
        for (worlds.items) |world| if (targetCollision(file.record.path, world.path)) return error.PathCollision;
    }
    const merged = try files.toOwnedSlice(aa);
    var pack = base_pack;
    pack.files = merged;
    const document: manifest.Manifest = .{ .instance_id = instance.id, .pack_version = pack.version, .files = try records(aa, merged) };
    try manifest.validatePathsForInstance(document, instance.name);
    try manifest.validate(document);
    return .{
        .arena = arena.*,
        .parsed = parsed,
        .pack = pack,
        .files = merged,
        .manual_files = try manual.toOwnedSlice(aa),
        .initial_world_files = try worlds.toOwnedSlice(aa),
        .stage_absolute_path = stage_path,
        .owns_stage = owns_stage,
        .instance_id = try aa.dupe(u8, instance.id),
        .instance_name = try aa.dupe(u8, instance.name),
    };
}

fn records(a: Allocator, files: []const manifest.InstallFile) ![]const manifest.ManagedFile {
    const result = try a.alloc(manifest.ManagedFile, files.len);
    for (files, result) |file, *record| record.* = file.record;
    return result;
}
fn compatible(a: Allocator, instance: config.Instance, pack: manifest.PackPlan) !void {
    if (!std.mem.eql(u8, instance.minecraft_version, pack.minecraft_version)) return error.MinecraftVersionMismatch;
    if (instance.loader != pack.loader) return error.LoaderMismatch;
    if (!try pack_loader_version.equivalent(a, instance.loader, instance.minecraft_version, instance.loader_version, pack.loader_version)) return error.LoaderVersionMismatch;
}
fn safeLayer(path: []const u8) !void {
    if (!manifest.safeRelativePath(path)) return error.UnsafeRelativePath;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (!fs.safeComponent(part)) return error.UnsafeRelativePath;
}
fn safeTarget(path: []const u8) !void {
    try manifest.checkedPathForInstance(path, null);
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (!fs.safeComponent(part)) return error.UnsafeRelativePath;
}
fn worldPath(path: []const u8) bool {
    return std.mem.eql(u8, path, "saves") or std.mem.startsWith(u8, path, "saves/");
}
fn checkedOverride(path: []const u8, instance_name: ?[]const u8, allow_worlds: bool) !void {
    if (allow_worlds and worldPath(path)) {
        if (!manifest.safeRelativePath(path)) return error.UnsafeRelativePath;
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| if (!fs.safeComponent(part)) return error.UnsafeRelativePath;
    } else {
        try manifest.checkedPathForInstance(path, instance_name);
        try safeTarget(path);
    }
}
fn worldFilePath(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "saves/") and std.mem.indexOfScalarPos(u8, path, 6, '/') != null;
}

/// Inspect every override path before merging, compatibility checks, or publication.
fn validateOverrideTargets(a: Allocator, io: Io, dir: Io.Dir, prefix: []const u8, instance_name: ?[]const u8, cancel: ?*const CancelToken, visited: *usize, policy: TargetPolicy) anyerror!void {
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        try fs.cancelled(io, cancel, null);
        visited.* += 1;
        if (visited.* > 32_768) return error.TooManyItems;
        const path = if (prefix.len == 0) try a.dupe(u8, entry.name) else try std.fmt.allocPrint(a, "{s}/{s}", .{ prefix, entry.name });
        defer a.free(path);
        errdefer if (policy.diagnostics) |d| {
            if (d.len == 0) d.setPath(path);
        };
        try checkedOverride(path, instance_name, policy.initial_worlds);
        const stat = (try fs.inspectEntry(dir, io, entry.name)) orelse return error.MissingOverride;
        switch (stat.kind) {
            .directory => {
                const child = try fs.child(dir, io, entry.name, false, false);
                defer child.close(io);
                try validateOverrideTargets(a, io, child, path, instance_name, cancel, visited, policy);
            },
            .file => {
                if (worldPath(path) and !worldFilePath(path)) return error.ProtectedPath;
            },
            else => return error.UnsafeFileType,
        }
    }
}
fn validatePackTargets(a: Allocator, io: Io, extracted: Io.Dir, pack: manifest.PackPlan, instance_name: ?[]const u8, cancel: ?*const CancelToken, policy: TargetPolicy) !void {
    if (pack.files.len > providers.max_items or pack.unresolved.len > providers.max_items) return error.TooManyItems;
    for (pack.files) |file| {
        errdefer if (policy.diagnostics) |d| {
            if (d.len == 0) d.setPath(file.record.path);
        };
        try manifest.checkedPathForInstance(file.record.path, instance_name);
        try safeTarget(file.record.path);
    }
    try manifest.validateInitialWorldFiles(pack.initial_world_files);
    for (pack.initial_world_files) |file| {
        if (policy.diagnostics) |d| d.setPath(file.record.path);
        if (!policy.initial_worlds) return error.ProtectedPath;
        try checkedOverride(file.record.path, instance_name, true);
    }
    if (policy.diagnostics) |d| d.len = 0;
    var visited: usize = 0;
    for (pack.override_layers) |layer| {
        try safeLayer(layer);
        const dir = fs.descend(extracted, io, layer, false) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer dir.close(io);
        try validateOverrideTargets(a, io, dir, "", instance_name, cancel, &visited, policy);
    }
}
const Walk = struct {
    a: Allocator,
    io: Io,
    cancel: ?*const CancelToken,
    identity: manifest.PackIdentity,
    files: *std.ArrayList(manifest.InstallFile),
    manual: *std.ArrayList(content_install.ManualFile),
    worlds: *std.ArrayList(InitialWorldFile),
    policy: TargetPolicy,
    allow_worlds: bool = false,
    visited: usize = 0,

    fn walk(self: *Walk, dir: Io.Dir, absolute: []const u8, prefix: []const u8, depth: usize) anyerror!void {
        if (depth > 16) return error.UnsafeRelativePath;
        var iterator = dir.iterate();
        while (try iterator.next(self.io)) |entry| {
            try fs.cancelled(self.io, self.cancel, null);
            self.visited += 1;
            if (self.visited > 32_768) return error.TooManyItems;
            const path = if (prefix.len == 0) try self.a.dupe(u8, entry.name) else try std.fmt.allocPrint(self.a, "{s}/{s}", .{ prefix, entry.name });
            errdefer if (self.policy.diagnostics) |d| {
                if (d.len == 0) d.setPath(path);
            };
            try checkedOverride(path, null, self.allow_worlds);
            const stat = (try fs.inspectEntry(dir, self.io, entry.name)) orelse return error.MissingOverride;
            const source_path = try std.fs.path.join(self.a, &.{ absolute, entry.name });
            switch (stat.kind) {
                .directory => {
                    const child = try fs.child(dir, self.io, entry.name, false, false);
                    defer child.close(self.io);
                    try self.walk(child, source_path, path, depth + 1);
                },
                .file => {
                    const file = try fs.openRegular(dir, self.io, entry.name);
                    defer file.close(self.io);
                    const hash = try fs.stream(file, null, self.io, 1024 * 1024 * 1024, self.cancel, null);
                    if (self.allow_worlds and worldPath(path)) {
                        if (!worldFilePath(path)) return error.ProtectedPath;
                        // Initial worlds cannot be overwritten by a later override layer.
                        for (self.worlds.items) |other| if (targetCollision(other.path, path)) return error.PathCollision;
                        if (self.worlds.items.len >= providers.max_items) return error.TooManyItems;
                        try self.worlds.append(self.a, .{ .path = path, .source_absolute_path = source_path, .fingerprint = hash });
                        continue;
                    }
                    const install: manifest.InstallFile = .{
                        .record = .{ .path = path, .provider = self.identity.provider, .project_id = self.identity.project_id, .version_id = self.identity.version_id, .hashes = .{ .sha256 = try self.a.dupe(u8, &hash.sha256) }, .size = hash.size, .role = .override, .identity_provenance = .pack_override, .standalone = false },
                        .download = .{ .manual_required = .{ .official_page = "", .reason = .missing_url } },
                        .required = true,
                        .selected = true,
                    };
                    try self.merge(install, source_path);
                },
                else => return error.UnsafeFileType,
            }
        }
    }
    fn merge(self: *Walk, file: manifest.InstallFile, source_path: []const u8) !void {
        var replacement: ?usize = null;
        for (self.files.items, 0..) |other, i| {
            if (std.mem.eql(u8, other.record.path, file.record.path)) replacement = i else if (targetCollision(other.record.path, file.record.path)) return error.PathCollision;
        }
        if (replacement) |index| self.files.items[index] = file else {
            if (self.files.items.len >= providers.max_items) return error.TooManyItems;
            try self.files.append(self.a, file);
        }
        for (self.manual.items) |*old| if (std.mem.eql(u8, old.path, file.record.path)) {
            old.source_absolute_path = source_path;
            return;
        };
        try self.manual.append(self.a, .{ .path = file.record.path, .source_absolute_path = source_path });
    }
};

fn targetCollision(a: []const u8, b: []const u8) bool {
    if (manifest.pathsCollide(a, b)) return true;
    var left = std.mem.splitScalar(u8, a, '/');
    var right = std.mem.splitScalar(u8, b, '/');
    while (left.next()) |part| {
        const other = right.next() orelse break;
        if (!std.ascii.eqlIgnoreCase(part, other)) break;
        if (!std.mem.eql(u8, part, other)) return true;
    }
    return false;
}

const TestEntry = struct { path: []const u8, bytes: []const u8 };
fn zipInt(comptime T: type, bytes: *std.ArrayList(u8), value: T) !void {
    var encoded: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &encoded, value, .little);
    try bytes.appendSlice(std.testing.allocator, &encoded);
}
/// Stored ZIP fixtures are built in memory and written only under tmpDir.
fn testZip(dir: Io.Dir, name: []const u8, entries: []const TestEntry) !void {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    const offsets = try a.alloc(u32, entries.len);
    defer a.free(offsets);
    for (entries, offsets) |entry, *offset| {
        offset.* = @intCast(bytes.items.len);
        try zipInt(u32, &bytes, 0x04034b50);
        for ([_]u16{ 20, 0, 0, 0, 0 }) |value| try zipInt(u16, &bytes, value);
        try zipInt(u32, &bytes, std.hash.Crc32.hash(entry.bytes));
        try zipInt(u32, &bytes, @intCast(entry.bytes.len));
        try zipInt(u32, &bytes, @intCast(entry.bytes.len));
        try zipInt(u16, &bytes, @intCast(entry.path.len));
        try zipInt(u16, &bytes, 0);
        try bytes.appendSlice(a, entry.path);
        try bytes.appendSlice(a, entry.bytes);
    }
    const central: u32 = @intCast(bytes.items.len);
    for (entries, offsets) |entry, offset| {
        try zipInt(u32, &bytes, 0x02014b50);
        for ([_]u16{ 20, 20, 0, 0, 0, 0 }) |value| try zipInt(u16, &bytes, value);
        try zipInt(u32, &bytes, std.hash.Crc32.hash(entry.bytes));
        try zipInt(u32, &bytes, @intCast(entry.bytes.len));
        try zipInt(u32, &bytes, @intCast(entry.bytes.len));
        try zipInt(u16, &bytes, @intCast(entry.path.len));
        for (0..4) |_| try zipInt(u16, &bytes, 0);
        try zipInt(u32, &bytes, 0);
        try zipInt(u32, &bytes, offset);
        try bytes.appendSlice(a, entry.path);
    }
    const central_size: u32 = @intCast(bytes.items.len - central);
    try zipInt(u32, &bytes, 0x06054b50);
    try zipInt(u16, &bytes, 0);
    try zipInt(u16, &bytes, 0);
    try zipInt(u16, &bytes, @intCast(entries.len));
    try zipInt(u16, &bytes, @intCast(entries.len));
    try zipInt(u32, &bytes, central_size);
    try zipInt(u32, &bytes, central);
    try zipInt(u16, &bytes, 0);
    try dir.writeFile(std.testing.io, .{ .sub_path = name, .data = bytes.items });
}
const TestFixture = struct {
    tmp: std.testing.TmpDir,
    paths: instances.Paths,
    fn init() !TestFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [4096]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        return .{ .tmp = tmp, .paths = try instances.Paths.init(std.testing.allocator, std.testing.io, buffer[0..len]) };
    }
    fn deinit(self: *TestFixture) void {
        self.paths.deinit();
        self.tmp.cleanup();
    }
    fn path(self: *const TestFixture, name: []const u8) ![]u8 {
        return std.fs.path.join(std.testing.allocator, &.{ self.paths.root, name });
    }
};
const test_instance: config.Instance = .{ .id = "target-id", .name = "Exact Name", .minecraft_version = "1.21.1", .loader = .fabric, .loader_version = "0.16.10" };
const test_mrpack =
    \\{"formatVersion":1,"game":"minecraft","versionId":"local-version","name":"Local Pack","dependencies":{"minecraft":"1.21.1","fabric-loader":"0.16.10"},"files":[]}
;
const test_cf =
    \\{"manifestVersion":1,"manifestType":"minecraftModpack","name":"CF Export","version":"v1","minecraft":{"version":"1.21.1","modLoaders":[{"id":"fabric-0.16.10","primary":true}]},"files":[{"projectID":123,"fileID":456,"required":true}],"overrides":"supplied"}
;

test "verified pack staging rejects provider mismatches before extraction and preserves source" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestFixture.init();
    defer fixture.deinit();
    // Deliberately not a ZIP: a hash failure must win over the extraction error.
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "download.mrpack", .data = "untrusted callback output" });
    const path = try fixture.path("download.mrpack");
    defer a.free(path);
    const original = (try fs.fingerprint(fixture.tmp.dir, io, "download.mrpack", null, null)).?;
    const wrong_sha1 = "0000000000000000000000000000000000000000";
    const wrong_sha256 = "0000000000000000000000000000000000000000000000000000000000000000";
    const wrong_sha512 = "00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000";
    for ([_]providers.Hashes{
        .{ .sha1 = wrong_sha1 },
        .{ .sha256 = wrong_sha256 },
        .{ .sha512 = wrong_sha512 },
        .{ .sha1 = &original.sha1, .sha256 = &original.sha256, .sha512 = wrong_sha512 },
    }) |hashes| {
        try std.testing.expectError(error.HashMismatch, inspectVerified(a, io, &fixture.paths, path, hashes, original.size, null, null));
    }
    try std.testing.expectError(error.SizeMismatch, inspectVerified(a, io, &fixture.paths, path, original.hashes(), original.size + 1, null, null));
    var cancel = CancelToken.init(true);
    try std.testing.expectError(error.Canceled, inspectVerified(a, io, &fixture.paths, path, original.hashes(), original.size, &cancel, null));
    const after = (try fs.fingerprint(fixture.tmp.dir, io, "download.mrpack", null, null)).?;
    try std.testing.expect(original.eql(after));
    const stages_path = try fixture.path(".vela/pack-imports");
    defer a.free(stages_path);
    const stages = try fs.openAbsolute(io, stages_path);
    defer stages.close(io);
    var iterator = stages.iterate();
    try std.testing.expect(try iterator.next(io) == null);
}

fn testVerifiedInspectionAllocationFailure(a: Allocator, paths: *const instances.Paths, path: []const u8, fingerprint: fs.Fingerprint) !void {
    var inspected = try inspectVerified(a, std.testing.io, paths, path, fingerprint.hashes(), fingerprint.size, null, null);
    defer inspected.deinit();
    try inspected.cleanup(std.testing.io);
}

test "verified pack staging owns a separate copy and cleans allocation failures" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestFixture.init();
    defer fixture.deinit();
    try testZip(fixture.tmp.dir, "download.mrpack", &.{.{ .path = "modrinth.index.json", .bytes = test_mrpack }});
    const path = try fixture.path("download.mrpack");
    defer a.free(path);
    const fingerprint = (try fs.fingerprint(fixture.tmp.dir, io, "download.mrpack", null, null)).?;
    var inspected = try inspectVerified(a, io, &fixture.paths, path, fingerprint.hashes(), fingerprint.size, null, null);
    defer inspected.deinit();
    try std.testing.expectEqualStrings(&fingerprint.sha256, &inspected.source_sha256);
    try std.testing.expect(!std.mem.eql(u8, path, inspected.archive_absolute_path));
    try inspected.cleanup(io);
    try @import("test_allocations").checkAllAllocationFailures(a, testVerifiedInspectionAllocationFailure, .{ &fixture.paths, path, fingerprint });
    const after = (try fs.fingerprint(fixture.tmp.dir, io, "download.mrpack", null, null)).?;
    try std.testing.expect(fingerprint.eql(after));
    const stages_path = try fixture.path(".vela/pack-imports");
    defer a.free(stages_path);
    const stages = try fs.openAbsolute(io, stages_path);
    defer stages.close(io);
    var iterator = stages.iterate();
    try std.testing.expect(try iterator.next(io) == null);
}

test "private pack archives preserve format through public reinspection and trusted preparation" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    inline for (.{
        .{ .name = "local.mrpack", .index = "modrinth.index.json", .bytes = test_mrpack, .provider = providers.Provider.modrinth, .suffix = ".mrpack" },
        .{ .name = "local.zip", .index = "manifest.json", .bytes = test_cf, .provider = providers.Provider.curseforge, .suffix = ".zip" },
    }) |sample| {
        var fixture = try TestFixture.init();
        defer fixture.deinit();
        try testZip(fixture.tmp.dir, sample.name, &.{.{ .path = sample.index, .bytes = sample.bytes }});
        const path = try fixture.path(sample.name);
        defer a.free(path);
        var preview = try inspect(a, io, &fixture.paths, path, null, null);
        defer preview.deinit();
        defer preview.cleanup(io) catch {};
        try std.testing.expectEqual(sample.provider, preview.provider);
        try std.testing.expect(std.mem.eql(u8, sample.suffix, std.fs.path.extension(preview.archive_absolute_path)));
        try std.testing.expect(!std.mem.eql(u8, path, preview.archive_absolute_path));
        try std.testing.expect(std.mem.eql(u8, preview.stage_absolute_path, std.fs.path.dirname(preview.archive_absolute_path).?));
        // The public handoff must use the owned bytes even after the original is gone.
        try fixture.tmp.dir.deleteFile(io, sample.name);
        var reinspected = try inspect(a, io, &fixture.paths, preview.archive_absolute_path, null, null);
        defer reinspected.deinit();
        defer reinspected.cleanup(io) catch {};
        try std.testing.expectEqual(sample.provider, reinspected.provider);
        try std.testing.expect(std.mem.eql(u8, &preview.source_sha256, &reinspected.source_sha256));
        try std.testing.expect(std.mem.eql(u8, preview.pack.identity.project_id, reinspected.pack.identity.project_id));
        try std.testing.expect(std.mem.eql(u8, preview.pack.identity.version_id, reinspected.pack.identity.version_id));
        try std.testing.expect(!std.mem.eql(u8, preview.stage_absolute_path, reinspected.stage_absolute_path));
        var prepared = try prepareInspected(a, io, &fixture.paths, test_instance, &reinspected, null);
        defer prepared.deinit();
        defer prepared.cleanup(io) catch {};
        try std.testing.expect(std.mem.eql(u8, reinspected.pack.identity.project_id, prepared.pack.identity.project_id));
        try std.testing.expect(std.mem.eql(u8, &preview.source_sha256, prepared.pack.identity.version_id));
        try std.testing.expect(!std.mem.eql(u8, reinspected.stage_absolute_path, prepared.stage_absolute_path));
        try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(io, ".minecraft", .{}));
        try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(io, ".vela/config.json", .{}));
    }
}

test "import mrpack owns merged overrides and staging remains after memory deinit" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try TestFixture.init();
    defer fixture.deinit();
    try testZip(fixture.tmp.dir, "local.mrpack", &.{
        .{ .path = "modrinth.index.json", .bytes = test_mrpack },
        .{ .path = "overrides/config/example.txt", .bytes = "common" },
        .{ .path = "client-overrides/config/example.txt", .bytes = "client" },
        .{ .path = "overrides/options.txt", .bytes = "options" },
        .{ .path = "server-overrides/server.properties", .bytes = "ignored" },
    });
    const path = try fixture.path("local.mrpack");
    defer a.free(path);
    var prepared = try prepare(a, io, &fixture.paths, test_instance, path, null);
    errdefer prepared.deinit();
    try std.testing.expectEqualStrings(test_instance.id, prepared.instance_id);
    try std.testing.expectEqualStrings(test_instance.name, prepared.instance_name);
    try std.testing.expectEqual(@as(usize, 2), prepared.files.len);
    try std.testing.expectEqual(prepared.files.len, prepared.pack.files.len);
    try std.testing.expectEqual(@as(usize, 2), prepared.manual_files.len);
    for (prepared.files) |file| {
        try std.testing.expectEqual(manifest.FileRole.override, file.record.role);
        try std.testing.expectEqualStrings("", file.download.manual_required.official_page);
        if (std.mem.eql(u8, file.record.path, "config/example.txt")) {
            var expected: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash("client", &expected, .{});
            try std.testing.expectEqualStrings(&std.fmt.bytesToHex(expected, .lower), file.record.hashes.sha256.?);
            try std.testing.expectEqual(@as(?u64, 6), file.record.size);
        }
    }
    const stage_path = try a.dupe(u8, prepared.stage_absolute_path);
    defer a.free(stage_path);
    const manual_source = try a.dupe(u8, prepared.manual_files[0].source_absolute_path);
    defer a.free(manual_source);
    prepared.deinit();
    const staged = try fs.openAbsolute(io, stage_path);
    staged.close(io);
    try std.testing.expect(std.mem.startsWith(u8, manual_source, stage_path));
    try std.testing.expectError(error.FileNotFound, fs.openAbsolute(io, fixture.paths.minecraft));
    try cleanup(io, stage_path);
    try cleanup(io, stage_path);
    try std.testing.expectError(error.FileNotFound, fs.openAbsolute(io, stage_path));
}

