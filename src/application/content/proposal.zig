//! Content manifest reading, filesystem observation, proposal normalization, and local mutations.
const std = @import("std");
const providers = @import("../../core/content_providers.zig");
const manifest = @import("../../core/content_manifest.zig");
const install = @import("../../core/content_install.zig");
const fs = @import("../../core/content_fs.zig");
const transport = @import("../../core/content_transport.zig");
const clone = @import("../../core/pack_install.zig").clone;
const cm = @import("../content_manager.zig");
const game_ready = @import("game_ready.zig");
const remote = @import("remote.zig");
const A = std.mem.Allocator;

const Kind = cm.Kind;
const Job = cm.Job;
const ManualSourceStatus = cm.ManualSourceStatus;
const validateAbsolute = cm.validateAbsolute;

pub fn readManifest(job: *Job, a: A) !manifest.Manifest {
    const empty: manifest.Manifest = .{ .instance_id = job.instance.id, .pack_version = "local", .files = &.{} };
    const root = try fs.openAbsolute(job.io, job.paths.root);
    defer root.close(job.io);
    const vela = fs.child(root, job.io, ".vela", false, false) catch |err| switch (err) {
        error.FileNotFound => return try clone(manifest.Manifest, a, empty),
        else => return err,
    };
    defer vela.close(job.io);
    const entries = fs.child(vela, job.io, "instances", false, false) catch |err| switch (err) {
        error.FileNotFound => return try clone(manifest.Manifest, a, empty),
        else => return err,
    };
    defer entries.close(job.io);
    const metadata = fs.child(entries, job.io, job.instance.id, false, false) catch |err| switch (err) {
        error.FileNotFound => return try clone(manifest.Manifest, a, empty),
        else => return err,
    };
    defer metadata.close(job.io);
    const bytes = fs.read(a, metadata, job.io, "content.json", providers.max_json_bytes) catch |err| switch (err) {
        error.FileNotFound => return try clone(manifest.Manifest, a, empty),
        else => return err,
    };
    var parsed = try manifest.parse(a, bytes);
    defer parsed.deinit();
    if (!std.mem.eql(u8, parsed.value.instance_id, job.instance.id)) return error.InstanceMismatch;
    var observed = try clone(manifest.Manifest, a, parsed.value);
    const game = try job.gameDirectory();
    defer if (game) |dir| dir.close(job.io);
    observed.files = try @import("../../core/content_state.zig").observe(a, job.io, game, observed.files);
    return observed;
}
pub fn localSnapshot(job: *Job) !void {
    const a = job.result.arena.allocator();
    job.result.installed = try readManifest(job, a);
    job.result.transactions = &.{};
}
fn fingerprintRecord(a: A, value: fs.Fingerprint) !manifest.ObservedFile {
    return .{ .path = "", .hashes = .{ .sha1 = try a.dupe(u8, &value.sha1), .sha256 = try a.dupe(u8, &value.sha256), .sha512 = try a.dupe(u8, &value.sha512) }, .size = value.size };
}
pub fn observe(job: *Job, a: A, previous: manifest.Manifest, desired: manifest.Manifest) ![]const manifest.ObservedFile {
    const game = (try job.gameDirectory()) orelse return &.{};
    defer game.close(job.io);
    var records: std.ArrayList(manifest.ObservedFile) = .empty;
    for ([_][]const manifest.ManagedFile{ previous.files, desired.files }) |files| for (files) |file| {
        var seen = false;
        for (records.items) |record| if (std.ascii.eqlIgnoreCase(file.path, record.path)) {
            seen = true;
            break;
        };
        if (seen) continue;
        try job.check();
        if (manifest.toggleable(file)) {
            var counterpart = file;
            counterpart.enabled = !file.enabled;
            const reserved = try manifest.physicalPath(a, counterpart);
            const parent = fs.parent(game, job.io, reserved, false) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            if (parent) |entry| {
                defer entry.deinit(job.io);
                if (try fs.inspectEntry(entry.dir, job.io, entry.name) != null) return error.PathAlreadyExists;
            }
        }
        const physical = try manifest.physicalPath(a, file);
        const found = (try fs.fingerprint(game, job.io, physical, job.cancelToken(), null)) orelse continue;
        var record = try fingerprintRecord(a, found);
        record.path = try a.dupe(u8, file.path);
        try records.append(a, record);
    };
    return try records.toOwnedSlice(a);
}
test "existing instance proposals reject initial world sources before becoming ready" {
    const world: manifest.InstallFile = .{
        .record = .{ .path = "saves/World/level.dat", .provider = .modrinth, .project_id = "pack", .version_id = "v1", .hashes = .{ .sha1 = "a9993e364706816aba3e25717850c26c9cd0d89d" }, .size = 3, .identity_provenance = .pack_archive },
        .download = .{ .remote = "https://cdn.modrinth.com/world.dat" },
    };
    const pack: manifest.PackPlan = .{ .identity = .{ .provider = .modrinth, .project_id = "pack", .version_id = "v1" }, .name = "World Pack", .version = "v1", .minecraft_version = "1.21.1", .initial_world_files = &.{world} };
    try std.testing.expectError(error.ProtectedPath, desiredFor(std.testing.allocator, .{ .instance_id = "instance", .pack_version = "v0" }, &.{}, pack));
}

fn desiredFor(a: A, previous: manifest.Manifest, files: []const manifest.InstallFile, pack: ?manifest.PackPlan) !manifest.Manifest {
    if (pack) |value| if (value.initial_world_files.len != 0) return error.ProtectedPath;
    var records: std.ArrayList(manifest.ManagedFile) = .empty;
    var replacement: ?providers.Owned([]const []const u8) = null;
    defer if (replacement) |*owned| owned.deinit();
    if (pack) |value| replacement = try manifest.packReplacementPaths(a, previous, value.identity);
    for (previous.files) |old| {
        var replaced = false;
        if (replacement) |owned| for (owned.value) |path| {
            if (std.mem.eql(u8, path, old.path)) {
                replaced = true;
                break;
            }
        };
        if (pack == null) for (files) |new| {
            if (new.selected == false or (!new.required and new.selected == null)) continue;
            if (old.standalone and new.record.standalone and old.identity_provenance == .official_file and old.provider == new.record.provider and std.mem.eql(u8, old.project_id, new.record.project_id)) {
                replaced = true;
                break;
            }
        };
        if (!replaced) try records.append(a, old);
    }
    for (files) |file| if (file.selected != false) {
        if (!file.required and file.selected == null) continue;
        try records.append(a, file.record);
    };
    var membership = previous.pack_membership;
    if (pack) |value| {
        var owned = try manifest.membershipForPack(a, value);
        defer owned.deinit();
        membership = try clone(manifest.PackMembership, a, owned.value);
    } else if (membership) |value| {
        var paths: std.ArrayList([]const u8) = .empty;
        for (value.paths) |path| for (records.items) |file| {
            if (std.mem.eql(u8, path, file.path) and !file.standalone) {
                try paths.append(a, path);
                break;
            }
        };
        membership = .{ .identity = value.identity, .paths = try paths.toOwnedSlice(a) };
    }
    const desired: manifest.Manifest = .{ .schema_version = manifest.schema_version, .instance_id = previous.instance_id, .pack_version = if (pack) |value| value.identity.version_id else previous.pack_version, .files = try records.toOwnedSlice(a), .pack_membership = membership };
    try manifest.validate(desired);
    const bytes = try manifest.serialize(a, desired);
    defer a.free(bytes);
    var readback = try manifest.parse(a, bytes);
    defer readback.deinit();
    const replay = try manifest.serialize(a, readback.value);
    defer a.free(replay);
    if (!std.mem.eql(u8, replay, bytes)) return error.ReceiptReadbackMismatch;
    return desired;
}
fn verifyManual(job: *Job, file: manifest.InstallFile, mappings: []const install.ManualFile) !bool {
    for (mappings) |mapping| if (std.mem.eql(u8, mapping.path, file.record.path)) {
        try validateAbsolute(mapping.source_absolute_path);
        const dir = try fs.openAbsolute(job.io, std.fs.path.dirname(mapping.source_absolute_path) orelse return error.UnsafePath);
        defer dir.close(job.io);
        const source = try fs.openRegular(dir, job.io, std.fs.path.basename(mapping.source_absolute_path));
        defer source.close(job.io);
        const actual = try fs.stream(source, null, job.io, providers.max_file_bytes, job.cancelToken(), null);
        try actual.verify(file.record.hashes, file.record.size);
        return true;
    };
    return false;
}
fn included(file: manifest.InstallFile) bool {
    return file.selected != false and (file.required or file.selected == true);
}
fn memberPath(previous: manifest.Manifest, path: []const u8) bool {
    const membership = previous.pack_membership orelse return false;
    for (membership.paths) |owned| if (std.mem.eql(u8, owned, path)) return true;
    return false;
}
fn choiceScope(previous: manifest.Manifest, old: manifest.ManagedFile, new: manifest.ManagedFile, pack: ?manifest.PackPlan) bool {
    if (pack) |next| {
        if (new.standalone) return false;
        const prior = previous.pack_membership orelse return false;
        return !old.standalone and memberPath(previous, old.path) and prior.identity.provider == next.identity.provider and
            std.mem.eql(u8, prior.identity.project_id, next.identity.project_id);
    }
    return old.standalone and new.standalone;
}
fn officialProject(old: manifest.ManagedFile, new: manifest.ManagedFile) bool {
    return old.identity_provenance == .official_file and new.identity_provenance == .official_file and
        old.provider == new.provider and std.mem.eql(u8, old.project_id, new.project_id);
}
fn exactChoice(old: manifest.ManagedFile, new: manifest.ManagedFile) bool {
    if (!std.mem.eql(u8, old.path, new.path) or old.role != new.role) return false;
    if (old.provider != new.provider or old.identity_provenance != new.identity_provenance) return false;
    return if (old.identity_provenance == .official_file) officialProject(old, new) else true;
}
const NormalizedChoices = struct { files: []const manifest.InstallFile, pack: ?manifest.PackPlan, blocker: ?anyerror = null };
fn normalizeChoices(a: A, previous: manifest.Manifest, input: []const manifest.InstallFile, pack_input: ?manifest.PackPlan) !NormalizedChoices {
    const files = try a.dupe(manifest.InstallFile, input);
    const matched = try a.alloc(bool, previous.files.len);
    @memset(matched, false);
    var blocker: ?anyerror = null;
    for (files) |*file| {
        if (!manifest.toggleable(file.record)) continue;
        var exact: ?usize = null;
        var candidate: ?usize = null;
        var old_count: usize = 0;
        for (previous.files, 0..) |old, index| {
            if (!choiceScope(previous, old, file.record, pack_input)) continue;
            if (exactChoice(old, file.record)) exact = index;
            if (officialProject(old, file.record)) {
                candidate = index;
                old_count += 1;
            }
        }
        if (exact == null and candidate != null) {
            var new_count: usize = 0;
            for (files) |other| if (included(other) and officialProject(file.record, other.record)) {
                new_count += 1;
            };
            if (old_count == 1 and new_count == 1) exact = candidate else {
                for (previous.files) |old| if (!old.enabled and choiceScope(previous, old, file.record, pack_input) and officialProject(old, file.record)) {
                    blocker = error.DisabledIdentityUnresolved;
                };
            }
        }
        if (exact) |index| {
            matched[index] = true;
            if (!previous.files[index].enabled) file.record.enabled = false;
        }
    }
    if (pack_input) |pack| {
        const same_pack = if (previous.pack_membership) |prior| prior.identity.provider == pack.identity.provider and std.mem.eql(u8, prior.identity.project_id, pack.identity.project_id) else false;
        for (previous.files, 0..) |old, index| {
            if (old.enabled or !manifest.toggleable(old) or matched[index]) continue;
            if (same_pack and !old.standalone and memberPath(previous, old.path)) blocker = error.DisabledIdentityUnresolved;
        }
    }
    var normalized_pack = pack_input;
    if (normalized_pack) |*pack| {
        const pack_files = try a.dupe(manifest.InstallFile, pack.files);
        for (pack_files) |*file| for (files) |normalized| if (std.mem.eql(u8, file.record.path, normalized.record.path)) {
            file.record.enabled = normalized.record.enabled;
            break;
        };
        pack.files = pack_files;
    }
    return .{ .files = files, .pack = normalized_pack, .blocker = blocker };
}
/// Installed payload is not proof that a required mod is active.
fn disabledRequiredDependency(versions: []const providers.Version, desired: manifest.Manifest) bool {
    for (versions) |version| {
        var active = false;
        for (desired.files) |file| if (file.enabled and file.role == .content and file.provider == version.provider and std.mem.eql(u8, file.project_id, version.project_id) and std.mem.eql(u8, file.version_id, version.id)) {
            active = true;
            break;
        };
        if (!active) continue;
        for (version.dependencies) |dependency| {
            if (dependency.kind != .required) continue;
            var enabled = false;
            var disabled = false;
            for (desired.files) |file| {
                if (file.role != .content or file.provider != version.provider) continue;
                const matches = if (dependency.version_id) |id| std.mem.eql(u8, file.version_id, id) else if (dependency.project_id) |id| std.mem.eql(u8, file.project_id, id) else false;
                if (matches) {
                    if (file.enabled) enabled = true else disabled = true;
                }
            }
            if (disabled and !enabled) return true;
        }
    }
    return false;
}
pub fn makeProposal(job: *Job, input_files: []const manifest.InstallFile, input_pack: ?manifest.PackPlan, previous: manifest.Manifest, decisions: []const manifest.ConflictDecision, manual: []const install.ManualFile, dependencies_ready: bool, stage_path: ?[]const u8, kind: Kind, root: ?providers.VersionKey, choices: []const providers.DependencyChoice) !void {
    const a = job.result.arena.allocator();
    const normalized = try normalizeChoices(a, previous, input_files, input_pack);
    const files = normalized.files;
    const pack = normalized.pack;
    const desired = try desiredFor(a, previous, files, pack);
    const choice_blocker: ?anyerror = normalized.blocker orelse @as(?anyerror, if (disabledRequiredDependency(job.result.candidates, desired)) error.DisabledRequiredDependency else null);
    const active_dependencies_ready = dependencies_ready and choice_blocker == null;
    const observed = try observe(job, a, previous, desired);
    var plan = try manifest.buildUpdatePlan(a, previous, desired, observed, decisions, .{ .instance_id = job.instance.id, .instance_name = job.instance.name, .running = false });
    defer plan.deinit();
    if (choice_blocker != null) {
        plan.value.ready = false;
        plan.value.fully_applied = false;
    }
    var missing: usize = 0;
    var undecided: usize = 0;
    var manual_source_status: std.ArrayList(ManualSourceStatus) = .empty;
    for (files) |file| {
        if (file.selected == false) continue;
        if (!file.required and file.selected == null) {
            undecided += 1;
            continue;
        }
        if (file.download == .manual_required) {
            const verified = try verifyManual(job, file, manual);
            if (!verified) missing += 1;
            const source_path: ?[]const u8 = for (manual) |mapping| {
                if (std.mem.eql(u8, mapping.path, file.record.path)) break mapping.source_absolute_path;
            } else null;
            try manual_source_status.append(a, .{
                .path = try a.dupe(u8, file.record.path),
                .source_absolute_path = if (source_path) |path| try a.dupe(u8, path) else null,
                .verified = verified,
            });
        }
    }
    for (manual, 0..) |mapping, index| {
        var found = false;
        for (files) |file| if (std.mem.eql(u8, file.record.path, mapping.path) and file.download == .manual_required) {
            found = true;
            break;
        };
        if (!found) return error.UnknownManualFile;
        for (manual[0..index]) |other| if (std.mem.eql(u8, other.path, mapping.path)) return error.DuplicateManualFile;
    }
    var readiness_error: ?anyerror = null;
    const loader_ready = if (pack != null) game_ready.isReady(job) catch |err| blk: {
        if (err == error.OutOfMemory or err == error.Cancelled or err == error.Canceled) return err;
        readiness_error = err;
        break :blk false;
    } else true;
    const prerequisites: manifest.CompletionPrerequisites = .{ .overrides_processed = true, .dependencies_resolved = active_dependencies_ready, .loader_ready = loader_ready };
    const complete_pack = if (pack) |value| value.unresolved.len == 0 else true;
    job.result.proposal = .{
        .files = try clone([]const manifest.InstallFile, a, files),
        .manual_files = try clone([]const install.ManualFile, a, manual),
        .manual_source_status = try manual_source_status.toOwnedSlice(a),
        .pack = try clone(?manifest.PackPlan, a, pack),
        .plan = try clone(manifest.UpdatePlan, a, plan.value),
        .desired = try clone(manifest.Manifest, a, desired),
        .prerequisites = prerequisites,
        .stage_path = try clone(?[]const u8, a, stage_path),
        .ready = plan.value.ready and missing == 0 and undecided == 0 and active_dependencies_ready and complete_pack and loader_ready,
        .dependencies_ready = active_dependencies_ready,
        .missing_manual = missing,
        .blocker = choice_blocker orelse if (loader_ready) null else readiness_error orelse error.MissingGamePrerequisite,
        .root = try clone(?providers.VersionKey, a, root),
        .kind = kind,
        .choices = try clone([]const providers.DependencyChoice, a, choices),
    };
}
pub const LocalContentPath = struct { folder: []const u8, name: []const u8 };
pub fn splitLocalContentPath(path: []const u8) ?LocalContentPath {
    inline for (.{ "mods", "resourcepacks", "shaderpacks" }) |folder| {
        const prefix = folder ++ "/";
        if (std.mem.startsWith(u8, path, prefix)) {
            const name = path[prefix.len..];
            if (name.len > 0 and fs.safeComponent(name)) return .{ .folder = folder, .name = name };
            return null;
        }
    }
    return null;
}
fn logicalLocalPath(path: []const u8) []const u8 {
    if (std.mem.startsWith(u8, path, "mods/")) return @import("../../core/mod_path.zig").logical(path);
    return if (std.mem.endsWith(u8, path, ".disabled")) path[0 .. path.len - ".disabled".len] else path;
}
pub fn toggleLocal(job: *Job, paths: []const []const u8, enabled: bool) !void {
    const a = job.result.arena.allocator();
    var document = if (job.result.installed) |cached| cached else try readManifest(job, a);
    const records = try a.dupe(manifest.ManagedFile, document.files);
    const game = try job.gameDirectory() orelse return error.FileNotFound;
    defer game.close(job.io);
    const backup = try std.heap.page_allocator.dupe(u8, "");
    errdefer std.heap.page_allocator.free(backup);
    var applied: usize = 0;
    for (paths) |path| {
        try job.check();
        const renamed = try @import("../../core/mod_enabled.zig").setEnabled(a, job.io, game, path, enabled);
        applied += @intFromBool(renamed.changed);
        const logical = @import("../../core/mod_path.zig").logical(path);
        for (records) |*record| if (std.mem.eql(u8, record.path, logical)) {
            record.enabled = enabled;
        };
    }
    document.files = records;
    // The filename is authoritative. No ownership receipt changes during a toggle.
    // Publish a committed rename even if cancellation arrives after it.
    job.result.installed = document;
    if (job.result.transactions == null) job.result.transactions = &.{};
    job.result.report = .{ .allocator = std.heap.page_allocator, .backup_directory = backup, .transaction_id = "", .applied_files = applied, .fully_applied = true, .complete = true, .committed = true };
}
fn persistDeletedPathsFromManifest(
    job: *Job,
    a: A,
    game: std.Io.Dir,
    deleted_paths: []const []const u8,
) !manifest.Manifest {
    var document = try readManifest(job, a);
    var records: std.ArrayList(manifest.ManagedFile) = .empty;
    var manifest_changed = false;
    for (document.files) |file| {
        var removed = false;
        for (deleted_paths) |path| {
            if (std.mem.eql(u8, file.path, logicalLocalPath(path))) {
                removed = true;
                break;
            }
        }
        if (removed) {
            manifest_changed = true;
        } else {
            try records.append(a, file);
        }
    }
    if (manifest_changed) {
        var membership = document.pack_membership;
        if (membership) |prior| {
            var remaining: std.ArrayList([]const u8) = .empty;
            for (prior.paths) |member_path| {
                var removed = false;
                for (deleted_paths) |path| {
                    if (std.mem.eql(u8, member_path, logicalLocalPath(path))) {
                        removed = true;
                        break;
                    }
                }
                if (!removed) try remaining.append(a, member_path);
            }
            membership = if (remaining.items.len == 0) null else .{ .identity = prior.identity, .paths = try remaining.toOwnedSlice(a) };
        }
        document.files = try records.toOwnedSlice(a);
        document.pack_membership = membership;
        const next_bytes = try manifest.serialize(a, document);
        const root = try fs.openAbsolute(job.io, job.paths.root);
        defer root.close(job.io);
        const vela = try fs.child(root, job.io, ".vela", false, false);
        defer vela.close(job.io);
        const entries = try fs.child(vela, job.io, "instances", false, false);
        defer entries.close(job.io);
        const metadata = try fs.child(entries, job.io, job.instance.id, false, false);
        defer metadata.close(job.io);
        try @import("../../core/atomic_store.zig").writeAtomic(job.io, metadata, "content.json", next_bytes, .{ .mode = .replace, .private = true });
        document.files = try @import("../../core/content_state.zig").observe(a, job.io, game, document.files);
    }
    return document;
}

pub fn deleteLocal(job: *Job, paths: []const []const u8) !void {
    const a = job.result.arena.allocator();
    const game = try job.gameDirectory() orelse return error.FileNotFound;
    defer game.close(job.io);
    const backup = try std.heap.page_allocator.dupe(u8, "");
    errdefer std.heap.page_allocator.free(backup);
    var applied: usize = 0;
    var processed: std.ArrayList([]const u8) = .empty;
    var delete_err: ?anyerror = null;
    for (paths) |path| {
        job.check() catch |err| {
            delete_err = err;
            break;
        };
        const split = splitLocalContentPath(path) orelse {
            delete_err = error.UnsafePath;
            break;
        };
        const dir = fs.child(game, job.io, split.folder, false, false) catch |err| switch (err) {
            error.FileNotFound => {
                try processed.append(a, path);
                continue;
            },
            else => {
                delete_err = err;
                break;
            },
        };
        defer dir.close(job.io);
        const stat = fs.inspectEntry(dir, job.io, split.name) catch |err| {
            delete_err = err;
            break;
        } orelse {
            try processed.append(a, path);
            continue;
        };
        if (stat.kind == .file) {
            dir.deleteFile(job.io, split.name) catch |err| {
                delete_err = err;
                break;
            };
        } else if (stat.kind == .directory and !std.mem.eql(u8, split.folder, "mods")) {
            dir.deleteTree(job.io, split.name) catch |err| {
                delete_err = err;
                break;
            };
        } else {
            delete_err = error.UnsafeFileType;
            break;
        }
        fs.syncDir(dir, job.io) catch |err| {
            delete_err = err;
            break;
        };
        applied += 1;
        try processed.append(a, path);
    }
    if (delete_err) |err| {
        if (processed.items.len > 0) {
            // Keep content.json consistent with files already removed from disk before surfacing the error.
            if (persistDeletedPathsFromManifest(job, a, game, processed.items)) |doc| {
                job.result.installed = doc;
            } else |_| {}
        }
        return err;
    }
    const document = try persistDeletedPathsFromManifest(job, a, game, processed.items);
    job.result.installed = document;
    job.result.transactions = &.{};
    job.result.report = .{ .allocator = std.heap.page_allocator, .backup_directory = backup, .transaction_id = "", .applied_files = applied, .fully_applied = true, .complete = true, .committed = true };
}
fn removalManifest(a: A, previous: manifest.Manifest, removed_path: []const u8, records: []const manifest.ManagedFile) !manifest.Manifest {
    var membership = previous.pack_membership;
    if (membership) |prior| {
        var paths: std.ArrayList([]const u8) = .empty;
        for (prior.paths) |path| if (!std.mem.eql(u8, path, removed_path)) try paths.append(a, path);
        membership = if (paths.items.len == 0) null else .{ .identity = prior.identity, .paths = try paths.toOwnedSlice(a) };
    }
    return .{ .schema_version = previous.schema_version, .instance_id = previous.instance_id, .pack_version = previous.pack_version, .files = records, .pack_membership = membership };
}
pub fn prepareRemoval(job: *Job, adapter: *transport.Adapter, path: []const u8) !void {
    const a = job.result.arena.allocator();
    const previous = try readManifest(job, a);
    var removed: ?manifest.ManagedFile = null;
    var records: std.ArrayList(manifest.ManagedFile) = .empty;
    for (previous.files) |file| if (std.mem.eql(u8, file.path, path)) {
        removed = file;
    } else try records.append(a, file);
    const target = removed orelse return error.UnmanagedFile;
    if (target.role == .content and std.mem.startsWith(u8, target.path, "mods/")) {
        for (records.items) |file| {
            if (file.role != .content or !std.mem.startsWith(u8, file.path, "mods/")) continue;
            if (file.identity_provenance == .pack_archive or file.identity_provenance == .pack_override) return error.UnverifiedDependencies;
            const found = try remote.fetchProviderVersions(job, adapter, file.provider, file.project_id, file.version_id, .mod);
            if (found.len != 1) return error.UnverifiedDependencies;
            for (found[0].dependencies) |dep| if (dep.kind == .required and ((dep.project_id != null and std.mem.eql(u8, dep.project_id.?, target.project_id)) or (dep.version_id != null and std.mem.eql(u8, dep.version_id.?, target.version_id)))) return error.RequiredByInstalledContent;
        }
    }
    const desired = try removalManifest(a, previous, path, try records.toOwnedSlice(a));
    const observed = try observe(job, a, previous, desired);
    var plan = try manifest.buildUpdatePlan(a, previous, desired, observed, &.{}, .{ .instance_id = job.instance.id, .instance_name = job.instance.name, .running = false });
    defer plan.deinit();
    job.result.proposal = .{ .plan = try clone(manifest.UpdatePlan, a, plan.value), .desired = try clone(manifest.Manifest, a, desired), .ready = plan.value.ready, .dependencies_ready = true, .removal = true };
}
