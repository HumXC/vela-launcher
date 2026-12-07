const std = @import("std");
const config = @import("config.zig");
const providers = @import("content_providers.zig");
const J = providers.Json;
const Owned = providers.Owned;

pub const schema_version: u32 = 3;
pub const max_path_bytes = 1024;
pub const Side = enum { client, server };
pub const FileRole = enum { content, configuration, override };
pub const IdentityProvenance = enum { official_file, pack_archive, pack_override };
pub const PackMembership = struct { identity: PackIdentity, paths: []const []const u8 };
pub const ManagedFile = struct {
    path: []const u8,
    provider: providers.Provider,
    project_id: []const u8,
    version_id: []const u8,
    /// Expected distributor hashes and size, not observations of local bytes.
    hashes: providers.Hashes,
    size: ?u64 = null,
    role: FileRole = .content,
    /// Runtime observation or desired operation state; never stored in content.json.
    enabled: bool = true,
    /// pack_archive IDs name the archive, not a fabricated official child identity.
    identity_provenance: IdentityProvenance,
    standalone: bool = true,
};
pub const Manifest = struct {
    schema_version: u32 = 3,
    instance_id: []const u8,
    pack_version: []const u8,
    files: []const ManagedFile = &.{},
    pack_membership: ?PackMembership = null,
};

/// Lexical path validation only. The executor must use a guarded instance root,
/// reject symlinks in every ancestor and recheck hashes under its instance lease.
pub fn safeRelativePath(path: []const u8) bool {
    if (path.len == 0 or path.len > max_path_bytes or std.mem.indexOfScalar(u8, path, '\\') != null) return false;
    var segments = std.mem.splitScalar(u8, path, '/');
    var depth: usize = 0;
    while (segments.next()) |segment| {
        if (!config.validId(segment)) return false;
        depth += 1;
        if (depth > 16) return false;
    }
    return true;
}
pub fn protectedPath(path: []const u8) bool {
    const end = std.mem.indexOfScalar(u8, path, '/') orelse path.len;
    for ([_][]const u8{ "saves", "world", "world_nether", "world_the_end", ".vela", ".minecraft", "assets", "libraries", "versions", ".vela-content", ".vela-instance.json", ".vela-loader.json" }) |name| if (std.ascii.eqlIgnoreCase(path[0..end], name)) return true;
    return false;
}
/// Launcher receipts and the exact target metadata/JAR reserve their descendants too.
pub fn protectedPathForInstance(path: []const u8, instance_name: []const u8) bool {
    if (protectedPath(path)) return true;
    const end = std.mem.indexOfScalar(u8, path, '/') orelse path.len;
    const root = path[0..end];
    if (root.len <= instance_name.len or !std.ascii.eqlIgnoreCase(root[0..instance_name.len], instance_name)) return false;
    const suffix = root[instance_name.len..];
    return std.ascii.eqlIgnoreCase(suffix, ".json") or std.ascii.eqlIgnoreCase(suffix, ".jar");
}
pub fn checkedPathForInstance(path: []const u8, instance_name: ?[]const u8) !void {
    if (path.len == 0 or path.len > max_path_bytes) return error.UnsafeRelativePath;
    if (if (instance_name) |name| protectedPathForInstance(path, name) else protectedPath(path)) return error.ProtectedPath;
    if (!safeRelativePath(path)) return error.UnsafeRelativePath;
}
fn checkedPath(path: []const u8) !void {
    try checkedPathForInstance(path, null);
}
fn validateManifestBounds(document: Manifest) !void {
    if (document.files.len > providers.max_items) return error.TooManyItems;
    if (document.pack_membership) |membership| {
        if (membership.paths.len > providers.max_items) return error.TooManyItems;
    }
}
/// Run after structural bounds and before conflict, hash, or mutable-state checks.
pub fn validatePathsForInstance(document: Manifest, instance_name: ?[]const u8) !void {
    try validateManifestBounds(document);
    for (document.files) |file| try checkedPathForInstance(file.path, instance_name);
    if (document.pack_membership) |membership| {
        for (membership.paths) |path| try checkedPathForInstance(path, instance_name);
    }
}
/// Paths must share one exact spelling for every common directory, even when
/// their leaves differ. File/directory prefixes and case-folded leaves collide too.
pub fn pathsCollide(a: []const u8, b: []const u8) bool {
    var left = std.mem.splitScalar(u8, a, '/');
    var right = std.mem.splitScalar(u8, b, '/');
    while (true) {
        const first = left.next() orelse return true;
        const second = right.next() orelse return true;
        if (!std.ascii.eqlIgnoreCase(first, second)) return false;
        if (!std.mem.eql(u8, first, second)) return true;
    }
}
fn requireConsistentSpelling(path: []const u8, other: []const u8) !void {
    if (std.mem.eql(u8, path, other) or !pathsCollide(path, other)) return;
    if (std.ascii.eqlIgnoreCase(path, other)) return error.PathCaseChanged;
    return error.PathCollision;
}
// Receipts retain ownership, provenance and expected integrity. Physical state
// is observed from the instance directory when a receipt is used.
const StoredFile = struct {
    path: []const u8,
    provider: providers.Provider,
    project_id: []const u8,
    version_id: []const u8,
    hashes: providers.Hashes,
    size: ?u64 = null,
    role: FileRole = .content,
    identity_provenance: IdentityProvenance,
    standalone: bool = true,
};
const StoredManifest = struct {
    schema_version: u32,
    instance_id: []const u8,
    pack_version: []const u8,
    files: []const StoredFile = &.{},
    pack_membership: ?PackMembership = null,
};
fn storedFile(file: ManagedFile) StoredFile {
    var result: StoredFile = undefined;
    inline for (@typeInfo(StoredFile).@"struct".field_names) |field_name| @field(result, field_name) = @field(file, field_name);
    return result;
}
fn runtimeFile(file: StoredFile) ManagedFile {
    var result: ManagedFile = undefined;
    inline for (@typeInfo(StoredFile).@"struct".field_names) |field_name| @field(result, field_name) = @field(file, field_name);
    result.enabled = true;
    return result;
}
fn validText(text: []const u8) bool {
    return text.len != 0 and text.len <= 256 and std.unicode.utf8ValidateSlice(text) and std.mem.indexOfScalar(u8, text, 0) == null;
}
/// Logical ownership stays at the JAR name; both physical spellings are reserved.
pub fn toggleable(file: ManagedFile) bool {
    return (file.role == .content or file.role == .override) and
        std.mem.startsWith(u8, file.path, "mods/") and @import("mod_path.zig").isMod(file.path) and !@import("mod_path.zig").isDisabled(file.path) and
        file.path.len <= max_path_bytes - ".disabled".len;
}
pub fn physicalPath(a: std.mem.Allocator, file: ManagedFile) ![]u8 {
    try checkedPath(file.path);
    if (file.enabled) return a.dupe(u8, file.path);
    if (!toggleable(file)) return error.UnsupportedEnabledState;
    return std.fmt.allocPrint(a, "{s}.disabled", .{file.path});
}
fn validateFile(file: ManagedFile) !void {
    try checkedPath(file.path);
    if (!providers.validToken(file.project_id) or !providers.validToken(file.version_id)) return error.InvalidContentId;
    try providers.validateHashes(file.hashes);
    if (file.size) |s| if (s > providers.max_file_bytes) return error.FileTooLarge;
    if (!file.enabled and !toggleable(file)) return error.UnsupportedEnabledState;
}
pub fn validate(document: Manifest) !void {
    try validatePathsForInstance(document, null);
    if (document.schema_version != schema_version) return error.UnsupportedSchema;
    if (!config.validId(document.instance_id)) return error.InvalidInstanceId;
    if (!validText(document.pack_version)) return error.InvalidPackVersion;
    if (document.files.len > providers.max_items) return error.TooManyItems;
    for (document.files, 0..) |file, i| {
        try validateFile(file);
        for (document.files[0..i]) |other| if (pathsCollide(file.path, other.path)) return error.PathCollision;
    }
    for (document.files) |file| if (toggleable(file)) {
        var buffer: [max_path_bytes]u8 = undefined;
        const reserved = try std.fmt.bufPrint(&buffer, "{s}.disabled", .{file.path});
        for (document.files) |other| if (pathsCollide(reserved, other.path)) return error.PathCollision;
    };
    if (document.pack_membership) |membership| {
        try validateIdentity(membership.identity);
        if (membership.paths.len > providers.max_items) return error.TooManyItems;
        for (membership.paths, 0..) |path, i| {
            try checkedPath(path);
            for (membership.paths[0..i]) |other| if (pathsCollide(path, other)) return error.PathCollision;
            const record = findManaged(document.files, path) orelse return error.MissingPackMember;
            if (!std.mem.eql(u8, record.path, path) or record.provider != membership.identity.provider) return error.UnverifiedPackMember;
            if (record.identity_provenance == .pack_archive or record.identity_provenance == .pack_override) {
                if (!std.mem.eql(u8, record.project_id, membership.identity.project_id) or
                    !std.mem.eql(u8, record.version_id, membership.identity.version_id)) return error.PackIdentityMismatch;
            }
        }
    }
}
pub fn parse(a: std.mem.Allocator, bytes: []const u8) !Owned(Manifest) {
    return parseForInstance(a, bytes, null);
}
pub fn parseForInstance(a: std.mem.Allocator, bytes: []const u8, instance_name: ?[]const u8) !Owned(Manifest) {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const aa = arena.allocator();
    const raw = try J.parse(aa, bytes);
    const version = try J.number(raw.value, "schema_version");
    if (version != schema_version) return error.UnsupportedSchema;
    const parsed = try std.json.parseFromSlice(StoredManifest, aa, bytes, .{ .allocate = .alloc_always, .max_value_len = providers.max_string_bytes });
    const files = try aa.alloc(ManagedFile, parsed.value.files.len);
    for (parsed.value.files, files) |file, *out| out.* = runtimeFile(file);
    const document: Manifest = .{ .schema_version = schema_version, .instance_id = parsed.value.instance_id, .pack_version = parsed.value.pack_version, .files = files, .pack_membership = parsed.value.pack_membership };
    try validatePathsForInstance(document, instance_name);
    try validate(document);
    return .{ .arena = arena, .value = document };
}
pub fn serialize(a: std.mem.Allocator, document: Manifest) ![]u8 {
    try validate(document);
    const files = try a.alloc(StoredFile, document.files.len);
    defer a.free(files);
    for (document.files, files) |file, *out| out.* = storedFile(file);
    const bytes = try std.json.Stringify.valueAlloc(a, StoredManifest{ .schema_version = schema_version, .instance_id = document.instance_id, .pack_version = document.pack_version, .files = files, .pack_membership = document.pack_membership }, .{ .emit_null_optional_fields = false });
    errdefer a.free(bytes);
    if (bytes.len > providers.max_json_bytes) return error.ResponseTooLarge;
    return bytes;
}
fn cloneInto(comptime T: type, a: std.mem.Allocator, value: T) !T {
    const bytes = try std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
    const parsed = try std.json.parseFromSlice(T, a, bytes, .{ .allocate = .alloc_always });
    return parsed.value;
}

pub const PackIdentity = struct { provider: providers.Provider, project_id: []const u8, version_id: []const u8 };

pub fn membershipForPack(a: std.mem.Allocator, pack: PackPlan) !Owned(PackMembership) {
    try validateIdentity(pack.identity);
    try validateInstallFiles(pack.files);
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const aa = arena.allocator();
    var paths: std.ArrayList([]const u8) = .empty;
    var records: std.ArrayList(ManagedFile) = .empty;
    for (pack.files) |file| {
        if (!file.required and file.selected != true) continue;
        try paths.append(aa, file.record.path);
        try records.append(aa, file.record);
    }
    const membership: PackMembership = .{ .identity = pack.identity, .paths = paths.items };
    try validate(.{ .instance_id = "proof", .pack_version = pack.version, .files = records.items, .pack_membership = membership });
    const value = try cloneInto(PackMembership, aa, membership);
    return .{ .arena = arena, .value = value };
}

/// Membership proves pack ownership independently of official child-ID provenance.
pub fn packReplacementPaths(a: std.mem.Allocator, previous: Manifest, identity: PackIdentity) !Owned([]const []const u8) {
    try validate(previous);
    try validateIdentity(identity);
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const aa = arena.allocator();
    var paths: std.ArrayList([]const u8) = .empty;
    if (previous.pack_membership) |membership| {
        if (membership.identity.provider != identity.provider or !std.mem.eql(u8, membership.identity.project_id, identity.project_id)) return error.PackIdentityMismatch;
        for (membership.paths) |path| {
            const record = findManaged(previous.files, path).?;
            if (record.standalone) continue;
            try paths.append(aa, try aa.dupe(u8, path));
        }
    }
    return .{ .arena = arena, .value = try paths.toOwnedSlice(aa) };
}

pub const InstallFile = struct {
    record: ManagedFile,
    download: providers.Download,
    authorization: ?providers.RemoteAuthorization = null,
    /// Original approved alternatives, never synthesized mirrors or CDN paths.
    alternatives: []const []const u8 = &.{},
    required: bool = true,
    selected: ?bool = null,
};
pub const PackReference = struct { project_id: []const u8, file_id: []const u8, required: bool, selected: ?bool = null };
pub const PackPlan = struct {
    identity: PackIdentity,
    name: []const u8,
    version: []const u8,
    minecraft_version: []const u8,
    loader: config.Loader = .vanilla,
    loader_version: ?[]const u8 = null,
    files: []const InstallFile = &.{},
    /// New-instance seeds only; never receipt records or managed membership.
    initial_world_files: []const InstallFile = &.{},
    unresolved: []const PackReference = &.{},
    /// Layers apply in this order. Archive extraction is not implemented here.
    override_layers: []const []const u8 = &.{},

    pub fn sourceFileCount(self: PackPlan) usize {
        return self.files.len + self.initial_world_files.len;
    }
    pub fn sourceFile(self: PackPlan, index: usize) InstallFile {
        return if (index < self.files.len) self.files[index] else self.initial_world_files[index - self.files.len];
    }
};
fn validateIdentity(identity: PackIdentity) !void {
    if (!providers.validToken(identity.project_id) or !providers.validToken(identity.version_id)) return error.InvalidContentId;
}
fn validateInstallFiles(files: []const InstallFile) !void {
    if (files.len > providers.max_items) return error.TooManyItems;
    for (files) |file| try checkedPath(file.record.path);
    for (files, 0..) |file, i| {
        try validateFile(file.record);
        if (file.required and file.selected == false) return error.RequiredFileExcluded;
        for (files[0..i]) |other| if (pathsCollide(file.record.path, other.record.path)) return error.PathCollision;
    }
}
pub fn initialWorldPath(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "saves/");
}
pub fn checkedInitialWorldPath(path: []const u8) !void {
    if (!safeRelativePath(path)) return error.UnsafeRelativePath;
    if (!initialWorldPath(path) or std.mem.indexOfScalarPos(u8, path, 6, '/') == null) return error.ProtectedPath;
}
pub fn validateInitialWorldFiles(files: []const InstallFile) !void {
    if (files.len > providers.max_items) return error.TooManyItems;
    for (files, 0..) |file, i| {
        try checkedInitialWorldPath(file.record.path);
        try providers.validateHashes(file.record.hashes);
        if (file.record.size == null) return error.MissingFileSize;
        if (file.record.size.? > providers.max_file_bytes) return error.FileTooLarge;
        if (file.record.provider != .modrinth or file.record.identity_provenance != .pack_archive) return error.ProviderMismatch;
        if (file.required and file.selected == false) return error.RequiredFileExcluded;
        for (files[0..i]) |other| if (pathsCollide(file.record.path, other.record.path)) return error.PathCollision;
    }
}
/// Explicit mrpack host whitelist per the official format. Future download
/// adapters must validate every redirect and resolved address before connecting.
pub fn approvedPackUrl(url: []const u8) bool {
    if (!providers.safeHttpsUrl(url)) return false;
    const uri = std.Uri.parse(url) catch return false;
    const host = uri.host.?.percent_encoded;
    for ([_][]const u8{ "cdn.modrinth.com", "github.com", "raw.githubusercontent.com", "gitlab.com" }) |allowed| if (std.ascii.eqlIgnoreCase(host, allowed)) return true;
    return false;
}
fn roleFor(path: []const u8) FileRole {
    return if (std.mem.startsWith(u8, path, "config/")) .configuration else .content;
}

// https://support.modrinth.com/en/articles/8802351-modrinth-modpack-format-mrpack
pub fn parseMrpack(a: std.mem.Allocator, bytes: []const u8, identity: PackIdentity, side: Side) !Owned(PackPlan) {
    try validateIdentity(identity);
    if (identity.provider != .modrinth) return error.ProviderMismatch;
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const aa = arena.allocator();
    const parsed = try J.parse(aa, bytes);
    const root = parsed.value;
    if (try J.number(root, "formatVersion") != 1) return error.UnsupportedSchema;
    if (!std.mem.eql(u8, try J.text(root, "game"), "minecraft")) return error.UnsupportedGame;
    const version = try J.text(root, "versionId");
    const name = try J.text(root, "name");
    if (!validText(version) or !validText(name)) return error.InvalidPackVersion;
    const deps = try J.field(root, "dependencies");
    if (deps != .object) return error.InvalidResponse;
    const minecraft = try J.text(deps, "minecraft");
    if (!providers.validToken(minecraft)) return error.InvalidMinecraftVersion;
    var loader: config.Loader = .vanilla;
    var loader_version: ?[]const u8 = null;
    var it = deps.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "minecraft")) continue;
        const candidate: config.Loader = if (std.mem.eql(u8, key, "fabric-loader")) .fabric else if (std.mem.eql(u8, key, "quilt-loader")) .quilt else if (std.mem.eql(u8, key, "forge")) .forge else if (std.mem.eql(u8, key, "neoforge")) .neoforge else return error.UnknownRequiredDependency;
        if (loader != .vanilla) return error.AmbiguousLoader;
        loader = candidate;
        loader_version = try J.string(entry.value_ptr.*);
        if (!providers.validToken(loader_version.?)) return error.InvalidLoaderVersion;
    }
    const raw_files = try J.array(try J.field(root, "files"));
    var files: std.ArrayList(InstallFile) = .empty;
    var worlds: std.ArrayList(InstallFile) = .empty;
    for (raw_files) |f| {
        const path = try J.text(f, "path");
        if (initialWorldPath(path)) try checkedInitialWorldPath(path) else try checkedPath(path);
        var required = true;
        var unsupported = false;
        if (try J.optional(f, "env")) |env| {
            // Both sides must be valid even if only one side is being installed.
            for ([_][]const u8{ "client", "server" }) |key| {
                const value = try J.text(env, key);
                if (!std.mem.eql(u8, value, "required") and !std.mem.eql(u8, value, "optional") and !std.mem.eql(u8, value, "unsupported")) return error.InvalidEnvironment;
            }
            const value = try J.text(env, @tagName(side));
            required = std.mem.eql(u8, value, "required");
            unsupported = std.mem.eql(u8, value, "unsupported");
        }
        const hashes = try providers.parseHashes(try J.field(f, "hashes"));
        if (hashes.sha1 == null or hashes.sha512 == null) return error.MissingHash;
        const size = try J.number(f, "fileSize");
        if (size > providers.max_file_bytes) return error.FileTooLarge;
        const urls = try J.strings(aa, try J.field(f, "downloads"));
        if (urls.len == 0 or urls.len > 16) return error.MissingDownload;
        for (urls) |url| if (!approvedPackUrl(url)) return error.UnapprovedDownloadHost;
        if (unsupported) continue;
        const target = if (initialWorldPath(path)) &worlds else &files;
        try target.append(aa, .{ .record = .{ .path = path, .provider = .modrinth, .project_id = try aa.dupe(u8, identity.project_id), .version_id = try aa.dupe(u8, identity.version_id), .hashes = hashes, .size = size, .role = roleFor(path), .identity_provenance = .pack_archive, .standalone = false }, .download = .{ .remote = urls[0] }, .alternatives = urls, .required = required });
    }
    const result_files = try files.toOwnedSlice(aa);
    try validateInstallFiles(result_files);
    const layers = try aa.alloc([]const u8, 2);
    layers[0] = "overrides";
    layers[1] = if (side == .client) "client-overrides" else "server-overrides";
    const result_worlds = try worlds.toOwnedSlice(aa);
    try validateInitialWorldFiles(result_worlds);
    const value: PackPlan = .{ .identity = try cloneInto(PackIdentity, aa, identity), .name = name, .version = version, .minecraft_version = minecraft, .loader = loader, .loader_version = loader_version, .files = result_files, .initial_world_files = result_worlds, .override_layers = layers };
    return .{ .arena = arena, .value = value };
}

/// Standard exported CurseForge manifest JSON only. Files are unresolved IDs;
/// this never invents filenames, hashes, official slugs or download URLs.
pub fn parseCurseForgePack(a: std.mem.Allocator, bytes: []const u8, identity: PackIdentity) !Owned(PackPlan) {
    try validateIdentity(identity);
    if (identity.provider != .curseforge) return error.ProviderMismatch;
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const aa = arena.allocator();
    const parsed = try J.parse(aa, bytes);
    const root = parsed.value;
    if (try J.number(root, "manifestVersion") != 1) return error.UnsupportedSchema;
    if (!std.mem.eql(u8, try J.text(root, "manifestType"), "minecraftModpack")) return error.UnsupportedGame;
    const name = try J.text(root, "name");
    const version = try J.text(root, "version");
    if (!validText(name) or !validText(version)) return error.InvalidPackVersion;
    const minecraft = try J.field(root, "minecraft");
    const game = try J.text(minecraft, "version");
    if (!providers.validToken(game)) return error.InvalidMinecraftVersion;
    const raw_loaders = try J.array(try J.field(minecraft, "modLoaders"));
    if (raw_loaders.len > 1) return error.AmbiguousLoader;
    var loader: config.Loader = .vanilla;
    var loader_version: ?[]const u8 = null;
    if (raw_loaders.len == 1) {
        const id = try J.text(raw_loaders[0], "id");
        _ = try J.boolean(try J.field(raw_loaders[0], "primary"));
        inline for (.{ .{ "forge-", config.Loader.forge }, .{ "neoforge-", config.Loader.neoforge }, .{ "fabric-", config.Loader.fabric }, .{ "quilt-", config.Loader.quilt } }) |entry| {
            if (std.mem.startsWith(u8, id, entry[0])) {
                loader = entry[1];
                loader_version = id[entry[0].len..];
            }
        }
        if (loader == .vanilla) return error.UnknownRequiredDependency;
        if (!providers.validToken(loader_version.?)) return error.InvalidLoaderVersion;
    }
    const raw_files = try J.array(try J.field(root, "files"));
    const refs = try aa.alloc(PackReference, raw_files.len);
    for (raw_files, refs, 0..) |f, *out, i| {
        const project = try J.number(f, "projectID");
        const file = try J.number(f, "fileID");
        if (project == 0 or file == 0 or project > std.math.maxInt(i32) or file > std.math.maxInt(i32)) return error.InvalidContentId;
        out.* = .{ .project_id = try std.fmt.allocPrint(aa, "{d}", .{project}), .file_id = try std.fmt.allocPrint(aa, "{d}", .{file}), .required = try J.boolean(try J.field(f, "required")) };
        for (refs[0..i]) |other| if (std.mem.eql(u8, other.project_id, out.project_id)) return error.DuplicateContent;
    }
    const overrides = try J.text(root, "overrides");
    if (!safeRelativePath(overrides)) return error.UnsafeRelativePath;
    const layers = try aa.alloc([]const u8, 1);
    layers[0] = overrides;
    const value: PackPlan = .{ .identity = try cloneInto(PackIdentity, aa, identity), .name = name, .version = version, .minecraft_version = game, .loader = loader, .loader_version = loader_version, .unresolved = refs, .override_layers = layers };
    return .{ .arena = arena, .value = value };
}

/// Attach supplied fixture metadata. Caller owns source plans/versions; output
/// owns every string. Unknown required IDs remain unresolved, not successful.
pub fn resolveCurseForgePack(a: std.mem.Allocator, pack: PackPlan, versions: []const providers.Version) !Owned(PackPlan) {
    return resolveCurseForgePackMode(a, pack, versions, null);
}
pub fn resolveCurseForgePackAuthorized(a: std.mem.Allocator, pack: PackPlan, versions: []const providers.Version, policy: providers.RemotePolicy) !Owned(PackPlan) {
    if (!policy.enabled) return error.ProviderDisabled;
    return resolveCurseForgePackMode(a, pack, versions, policy);
}
fn resolveCurseForgePackMode(a: std.mem.Allocator, pack: PackPlan, versions: []const providers.Version, policy: ?providers.RemotePolicy) !Owned(PackPlan) {
    if (pack.identity.provider != .curseforge) return error.ProviderMismatch;
    try validateIdentity(pack.identity);
    try validateInstallFiles(pack.files);
    if (versions.len > providers.max_items or pack.unresolved.len > providers.max_items) return error.TooManyItems;
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const aa = arena.allocator();
    var result = try cloneInto(PackPlan, aa, pack);
    var files: std.ArrayList(InstallFile) = .empty;
    var unresolved: std.ArrayList(PackReference) = .empty;
    try files.appendSlice(aa, result.files);
    for (result.unresolved) |ref| {
        var found: ?providers.Version = null;
        for (versions) |v| if (v.provider == .curseforge and std.mem.eql(u8, v.project_id, ref.project_id) and std.mem.eql(u8, v.id, ref.file_id)) {
            if (found != null) return error.AmbiguousVersion;
            found = v;
        };
        if (found) |v| {
            if (!providers.compatible(v, .{ .minecraft_version = result.minecraft_version, .loader = result.loader })) return error.IncompatibleVersion;
            if (v.files.len != 1) return error.AmbiguousFiles;
            const f = v.files[0];
            if (!config.validId(f.filename)) return error.UnsafeFilename;
            const base_page = if (f.download == .remote) remote: {
                try providers.validateRemoteAuthorization(v.provider, v.project_id, v.id, f, policy orelse return error.ProviderDisabled);
                break :remote f.authorization.?.official_page;
            } else manual: {
                const page = f.download.manual_required.official_page;
                const marker = std.mem.lastIndexOf(u8, page, "/files/") orelse return error.UnsafeOfficialPage;
                if (!providers.officialCurseForgePage(page[0..marker]) or !std.mem.eql(u8, page[marker + "/files/".len ..], v.id)) return error.UnsafeOfficialPage;
                break :manual page[0..marker];
            };
            const directory = if (std.mem.startsWith(u8, base_page, "https://www.curseforge.com/minecraft/mc-mods/")) "mods" else if (std.mem.startsWith(u8, base_page, "https://www.curseforge.com/minecraft/texture-packs/")) "resourcepacks" else return error.UnsupportedProjectType;
            const record: ManagedFile = .{ .path = try std.fmt.allocPrint(aa, "{s}/{s}", .{ directory, f.filename }), .provider = .curseforge, .project_id = ref.project_id, .version_id = ref.file_id, .hashes = f.hashes, .size = f.size, .identity_provenance = .official_file, .standalone = false };
            const install: InstallFile = .{ .record = record, .download = f.download, .authorization = f.authorization, .required = ref.required, .selected = ref.selected };
            try files.append(aa, try cloneInto(InstallFile, aa, install));
        } else try unresolved.append(aa, ref);
    }
    result.files = try files.toOwnedSlice(aa);
    result.unresolved = try unresolved.toOwnedSlice(aa);
    try validateInstallFiles(result.files);
    return .{ .arena = arena, .value = result };
}

pub const LocalFile = struct { hashes: providers.Hashes, size: u64, regular: bool = true };
pub const Probe = struct {
    context: ?*anyopaque,
    /// Return actual hashes of the selected/staged local file, not its filename.
    inspect: *const fn (?*anyopaque, []const u8) anyerror!?LocalFile,
};
pub const CompletionPrerequisites = struct {
    overrides_processed: bool = false,
    dependencies_resolved: bool = false,
    loader_ready: bool = false,
};
pub const Completeness = struct {
    complete: bool,
    verified_files: usize,
    missing_required: usize,
    missing_manual: usize,
    hash_mismatches: usize,
    undecided_optional: usize,
    unresolved_references: usize,
};
pub fn checkCompleteness(pack: PackPlan, probe: Probe, prerequisites: CompletionPrerequisites) !Completeness {
    if (pack.initial_world_files.len != 0) return error.ProtectedPath;
    try validateInstallFiles(pack.files);
    if (pack.unresolved.len > providers.max_items) return error.TooManyItems;
    var result: Completeness = .{ .complete = false, .verified_files = 0, .missing_required = 0, .missing_manual = 0, .hash_mismatches = 0, .undecided_optional = 0, .unresolved_references = 0 };
    for (pack.unresolved) |ref| {
        if (!ref.required and ref.selected == false) continue;
        result.unresolved_references += 1;
        if (!ref.required and ref.selected == null) result.undecided_optional += 1;
    }
    for (pack.files) |file| {
        if (!file.required) {
            if (file.selected == null) {
                result.undecided_optional += 1;
                continue;
            }
            if (!file.selected.?) continue;
        }
        if (try probe.inspect(probe.context, file.record.path)) |actual| {
            if (!actual.regular or !providers.hashesMatch(file.record.hashes, actual.hashes) or (file.record.size != null and file.record.size.? != actual.size)) result.hash_mismatches += 1 else result.verified_files += 1;
        } else {
            result.missing_required += 1;
            if (file.download == .manual_required) result.missing_manual += 1;
        }
    }
    result.complete = prerequisites.overrides_processed and prerequisites.dependencies_resolved and prerequisites.loader_ready and result.missing_required == 0 and result.hash_mismatches == 0 and result.undecided_optional == 0 and result.unresolved_references == 0;
    return result;
}

pub const InstanceGuard = struct { instance_id: []const u8, running: bool, instance_name: ?[]const u8 = null };
pub const ObservedFile = struct { path: []const u8, hashes: ?providers.Hashes, size: u64, regular: bool = true };
pub const ConflictReason = enum { modified_managed, unmanaged, unknown_hash };
pub const ConflictChoice = enum { keep_local, replace };
pub const ConflictDecision = struct { path: []const u8, choice: ConflictChoice };
pub const Conflict = struct { path: []const u8, reason: ConflictReason, choice: ?ConflictChoice = null };
pub const ActionKind = enum { backup, install, remove };
pub const Action = struct {
    kind: ActionKind,
    path: []const u8,
    /// Recheck the exact observed value before executing, not just the old manifest.
    expected_before: ?providers.Hashes = null,
    expected_size: ?u64 = null,
    desired: ?ManagedFile = null,
    /// Exact ownership and observed state, rechecked by the executor.
    previous: ?ManagedFile = null,
};
pub const UpdatePlan = struct {
    actions: []const Action,
    conflicts: []const Conflict,
    next_manifest: Manifest,
    ready: bool,
    /// False for keep_local overrides. Ready means decisions made, not installed.
    fully_applied: bool,
};

/// Pure transaction plan: no filesystem reads, downloads or writes. Each backup
/// must durably finish before its install/remove; manifest publication is last.
/// Executor must stage+verify all downloads, hold the instance guard, recheck
/// observations, reject symlinks, and rollback on failure/cancel. Never use this
/// plan's ready bit as an installation-complete signal.
pub fn buildUpdatePlan(a: std.mem.Allocator, previous: Manifest, desired: Manifest, observed: []const ObservedFile, decisions: []const ConflictDecision, instance_guard: InstanceGuard) !Owned(UpdatePlan) {
    try validateManifestBounds(previous);
    try validateManifestBounds(desired);
    if (observed.len > providers.max_items or decisions.len > providers.max_items) return error.TooManyItems;
    try validatePathsForInstance(previous, instance_guard.instance_name);
    try validatePathsForInstance(desired, instance_guard.instance_name);
    for (decisions) |decision| try checkedPathForInstance(decision.path, instance_guard.instance_name);
    try validate(previous);
    try validate(desired);
    if (instance_guard.running) return error.InstanceRunning;
    if (!std.mem.eql(u8, instance_guard.instance_id, previous.instance_id) or !std.mem.eql(u8, instance_guard.instance_id, desired.instance_id)) return error.InstanceMismatch;
    // Old removals and new installs still operate in the same directory tree.
    for (previous.files) |old| for (desired.files) |new| {
        try requireConsistentSpelling(old.path, new.path);
    };
    for (observed, 0..) |file, i| {
        if (!safeRelativePath(file.path)) return error.UnsafeRelativePath;
        if (file.hashes) |h| try providers.validateHashes(h);
        for (observed[0..i]) |other| if (pathsCollide(file.path, other.path)) return error.PathCollision;
        for (previous.files) |other| try requireConsistentSpelling(file.path, other.path);
        for (desired.files) |other| try requireConsistentSpelling(file.path, other.path);
    }
    for (decisions, 0..) |decision, i| {
        try checkedPath(decision.path);
        for (previous.files) |file| try requireConsistentSpelling(decision.path, file.path);
        for (desired.files) |file| try requireConsistentSpelling(decision.path, file.path);
        for (observed) |file| try requireConsistentSpelling(decision.path, file.path);
        if (findManaged(previous.files, decision.path) == null and findManaged(desired.files, decision.path) == null) return error.InvalidDecision;
        for (decisions[0..i]) |other| if (std.ascii.eqlIgnoreCase(decision.path, other.path)) return error.DuplicateDecision;
    }
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const aa = arena.allocator();
    var builder: UpdateBuilder = .{ .a = aa, .observed = observed, .decisions = decisions };
    for (desired.files) |new| {
        const old = findManaged(previous.files, new.path);
        if (old) |f| if (!std.mem.eql(u8, f.path, new.path)) return error.PathCaseChanged;
        try builder.change(old, new);
    }
    for (previous.files) |old| if (findManaged(desired.files, old.path) == null) try builder.change(old, null);
    const next_files = try builder.files.toOwnedSlice(aa);
    const membership = try survivingMembership(aa, previous, desired, next_files, builder.ready and builder.fully_applied);
    const next: Manifest = .{ .instance_id = desired.instance_id, .pack_version = desired.pack_version, .files = next_files, .pack_membership = membership };
    try validate(next);
    const plan: UpdatePlan = .{ .actions = try builder.actions.toOwnedSlice(aa), .conflicts = try builder.conflicts.toOwnedSlice(aa), .next_manifest = next, .ready = builder.ready, .fully_applied = builder.ready and builder.fully_applied };
    const value = try cloneInto(UpdatePlan, aa, plan);
    return .{ .arena = arena, .value = value };
}
fn survivingMembership(a: std.mem.Allocator, previous: Manifest, desired: Manifest, files: []const ManagedFile, complete: bool) !?PackMembership {
    const source = if (complete) desired else previous;
    const membership = source.pack_membership orelse return null;
    var paths: std.ArrayList([]const u8) = .empty;
    for (membership.paths) |path| {
        const old = findManaged(source.files, path).?;
        const current = findManaged(files, path) orelse continue;
        if (current.provider != old.provider or current.identity_provenance != old.identity_provenance or
            !std.mem.eql(u8, current.project_id, old.project_id) or !std.mem.eql(u8, current.version_id, old.version_id) or
            !providers.hashesMatch(old.hashes, current.hashes) or !providers.hashesMatch(current.hashes, old.hashes) or
            current.size != old.size or current.role != old.role or current.enabled != old.enabled or current.standalone != old.standalone) continue;
        try paths.append(a, path);
    }
    if (paths.items.len == 0) return null;
    return .{ .identity = membership.identity, .paths = try paths.toOwnedSlice(a) };
}
fn findManaged(files: []const ManagedFile, path: []const u8) ?ManagedFile {
    for (files) |file| if (std.ascii.eqlIgnoreCase(file.path, path)) return file;
    return null;
}
const UpdateBuilder = struct {
    a: std.mem.Allocator,
    observed: []const ObservedFile,
    decisions: []const ConflictDecision,
    files: std.ArrayList(ManagedFile) = .empty,
    actions: std.ArrayList(Action) = .empty,
    conflicts: std.ArrayList(Conflict) = .empty,
    ready: bool = true,
    fully_applied: bool = true,
    fn change(self: *UpdateBuilder, old: ?ManagedFile, new: ?ManagedFile) !void {
        const path = if (new) |f| f.path else old.?.path;
        if (old) |prior| if (new) |current| {
            if (prior.enabled != current.enabled) return error.InvalidEnabledTransition;
        };
        var actual: ?ObservedFile = null;
        for (self.observed) |file| {
            if (std.ascii.eqlIgnoreCase(file.path, path)) {
                if (!std.mem.eql(u8, file.path, path)) return error.PathCaseChanged;
                if (!file.regular) return error.UnsafeObservedFile;
                actual = file;
            } else if (pathsCollide(file.path, path)) return error.PathCollision;
        }
        if (actual) |local| {
            if (old != null) if (new) |f| if (observedMatches(f, local)) {
                try self.files.append(self.a, f);
                return;
            };
            const clean = if (old) |f| observedMatches(f, local) else false;
            if (!clean) {
                var decision: ?ConflictChoice = null;
                for (self.decisions) |d| if (std.ascii.eqlIgnoreCase(d.path, path)) {
                    decision = d.choice;
                    break;
                };
                const reason: ConflictReason = if (old == null) .unmanaged else if (local.hashes == null) .unknown_hash else .modified_managed;
                try self.conflicts.append(self.a, .{ .path = path, .reason = reason, .choice = decision });
                if (decision == null) {
                    self.ready = false;
                    if (old) |f| try self.files.append(self.a, f);
                    return;
                }
                if (decision.? == .keep_local) {
                    self.fully_applied = false;
                    if (old) |f| try self.files.append(self.a, f);
                    return;
                }
                if (old == null) return error.UnmanagedReplacement;
                if (local.hashes == null) return error.UnknownLocalHash;
            }
            const before: Action = .{ .kind = .backup, .path = path, .expected_before = local.hashes, .expected_size = local.size };
            try self.actions.append(self.a, before);
            try self.actions.append(self.a, .{ .kind = if (new != null) .install else .remove, .path = path, .expected_before = local.hashes, .expected_size = local.size, .desired = new, .previous = old });
        } else if (new) |f| try self.actions.append(self.a, .{ .kind = .install, .path = path, .desired = f });
        if (new) |f| try self.files.append(self.a, f);
    }
};
fn observedMatches(file: ManagedFile, observed: ObservedFile) bool {
    return observed.regular and providers.hashesMatch(file.hashes, observed.hashes orelse return false) and (file.size == null or file.size.? == observed.size);
}

const testing = std.testing;
const sha1_a = "0000000000000000000000000000000000000000";
const sha1_b = "1111111111111111111111111111111111111111";
const sha512_a = "00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000";
const mrpack_fixture =
    \\{"formatVersion":1,"game":"minecraft","versionId":"release-1","name":"Fixture Pack","dependencies":{"minecraft":"1.20.1","fabric-loader":"0.15.0"},"files":[{"path":"mods/a.jar","hashes":{"sha1":"0000000000000000000000000000000000000000","sha512":"00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"},"downloads":["https://cdn.modrinth.com/a.jar"],"fileSize":3},{"path":"mods/optional.jar","hashes":{"sha1":"0000000000000000000000000000000000000000","sha512":"00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"},"env":{"client":"optional","server":"unsupported"},"downloads":["https://github.com/project/file.jar"],"fileSize":3}]}
;
const cfpack_fixture =
    \\{"manifestVersion":1,"manifestType":"minecraftModpack","name":"Fixture Pack","version":"1.0","minecraft":{"version":"1.20.1","modLoaders":[{"id":"fabric-0.15.0","primary":true}]},"files":[{"projectID":12,"fileID":34,"required":true}],"overrides":"overrides"}
;
const mr_identity: PackIdentity = .{ .provider = .modrinth, .project_id = "pack", .version_id = "version1" };
const cf_identity: PackIdentity = .{ .provider = .curseforge, .project_id = "1", .version_id = "2" };
fn managed(path: []const u8, hash: []const u8, version: []const u8) ManagedFile {
    return .{ .path = path, .provider = .modrinth, .project_id = "P1", .version_id = version, .hashes = .{ .sha1 = hash }, .size = 3, .role = roleFor(path), .identity_provenance = .official_file };
}
fn manifest(files: []const ManagedFile, version: []const u8) Manifest {
    return .{ .instance_id = "instance", .pack_version = version, .files = files };
}
fn observedFile(path: []const u8, hash: []const u8) ObservedFile {
    return .{ .path = path, .hashes = .{ .sha1 = hash }, .size = 3 };
}
const guard: InstanceGuard = .{ .instance_id = "instance", .running = false };

test "portable paths reject traversal devices collisions protected saves and schema" {
    for ([_][]const u8{ "../mods/a.jar", "/mods/a.jar", "C:/mods/a.jar", "mods\\a.jar", "mods//a.jar", "mods/CON.jar", "mods/a./b", "mods/a /b", "mods/./a.jar" }) |path| try testing.expect(!safeRelativePath(path));
    try testing.expect(safeRelativePath("mods/Unicode.jar"));
    try testing.expect(pathsCollide("Mods/A.jar", "mods/a.jar"));
    try testing.expect(pathsCollide("config/folder", "CONFIG/folder/file"));
    try testing.expect(!pathsCollide("mods/a", "mods/abc"));
    try testing.expectError(error.ProtectedPath, validate(manifest(&.{managed("SAVES/world/level.dat", sha1_a, "v1")}, "v1")));
    try testing.expectError(error.PathCollision, validate(manifest(&.{ managed("mods/A.jar", sha1_a, "v1"), managed("mods/a.jar", sha1_a, "v1") }, "v1")));
    try testing.expectError(error.UnsupportedSchema, parse(testing.allocator, "{\"schema_version\":4,\"future_key\":true}"));
    try testing.expectError(error.MissingField, parse(testing.allocator, "{}"));
}
test "shared directory spelling is consistent across manifests plans and observations" {
    for ([_][2][]const u8{
        .{ "config/Foo/a.cfg", "config/foo/b.cfg" },
        .{ "config/Foo/deep/a.cfg", "config/foo/other/b.cfg" },
        .{ "Config/a.cfg", "config/b.cfg" },
    }) |paths| {
        try testing.expect(pathsCollide(paths[0], paths[1]));
        try testing.expect(pathsCollide(paths[1], paths[0]));
        const first = managed(paths[0], sha1_a, "v1");
        const second = managed(paths[1], sha1_a, "v2");
        try testing.expectError(error.PathCollision, validate(manifest(&.{ first, second }, "v2")));
        try testing.expectError(error.PathCollision, buildUpdatePlan(testing.allocator, manifest(&.{first}, "v1"), manifest(&.{second}, "v2"), &.{observedFile(first.path, sha1_a)}, &.{}, guard));
        try testing.expectError(error.PathCollision, buildUpdatePlan(testing.allocator, manifest(&.{}, "v1"), manifest(&.{}, "v2"), &.{ observedFile(first.path, sha1_a), observedFile(second.path, sha1_a) }, &.{}, guard));
        try testing.expectError(error.PathCollision, buildUpdatePlan(testing.allocator, manifest(&.{}, "v1"), manifest(&.{first}, "v2"), &.{observedFile(second.path, sha1_a)}, &.{}, guard));
        try testing.expectError(error.PathCollision, buildUpdatePlan(testing.allocator, manifest(&.{first}, "v1"), manifest(&.{first}, "v2"), &.{observedFile(first.path, sha1_a)}, &.{.{ .path = second.path, .choice = .keep_local }}, guard));
    }
    try testing.expect(!pathsCollide("config/Foo/a.cfg", "config/Foo/b.cfg"));
    try testing.expect(!pathsCollide("config/one/Foo/a.cfg", "config/two/foo/b.cfg"));
    try validate(manifest(&.{ managed("config/Foo/a.cfg", sha1_a, "v1"), managed("config/Foo/b.cfg", sha1_a, "v1") }, "v1"));
    const valid = try serialize(testing.allocator, manifest(&.{ managed("config/Foo/a.cfg", sha1_a, "v1"), managed("config/Foo/b.cfg", sha1_a, "v1") }, "v1"));
    defer testing.allocator.free(valid);
    const aliased = try std.mem.replaceOwned(u8, testing.allocator, valid, "config/Foo/b.cfg", "config/foo/b.cfg");
    defer testing.allocator.free(aliased);
    try testing.expectError(error.PathCollision, parse(testing.allocator, aliased));
}
fn exerciseManifest(a: std.mem.Allocator) !void {
    const original = manifest(&.{managed("mods/a.jar", sha1_a, "v1")}, "v1");
    const bytes = try serialize(a, original);
    defer a.free(bytes);
    var result = try parse(a, bytes);
    defer result.deinit();
    try testing.expectEqualStrings("mods/a.jar", result.value.files[0].path);
}
test "manifest roundtrip owns strings omits null fields rejects unknown fields and OOM" {
    const bytes = try serialize(testing.allocator, manifest(&.{managed("mods/a.jar", sha1_a, "v1")}, "v1"));
    defer testing.allocator.free(bytes);
    var result = try parse(testing.allocator, bytes);
    defer result.deinit();
    @memset(bytes, 'x');
    try testing.expectEqualStrings("instance", result.value.instance_id);
    const encoded = try serialize(testing.allocator, result.value);
    defer testing.allocator.free(encoded);
    try testing.expect(std.mem.indexOf(u8, encoded, "null") == null);
    try testing.expectError(error.UnknownField, parse(testing.allocator, "{\"schema_version\":3,\"instance_id\":\"instance\",\"pack_version\":\"v1\",\"secret\":\"not-allowed\"}"));
    try @import("test_allocations").checkAllAllocationFailures(testing.allocator, exerciseManifest, .{});
}
fn exercisePacks(a: std.mem.Allocator) !void {
    var mr = try parseMrpack(a, mrpack_fixture, mr_identity, .client);
    defer mr.deinit();
    var cf = try parseCurseForgePack(a, cfpack_fixture, cf_identity);
    defer cf.deinit();
    var resolved = try resolveCurseForgePack(a, cf.value, &.{});
    defer resolved.deinit();
}
