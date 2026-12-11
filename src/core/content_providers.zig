const std = @import("std");
const config = @import("config.zig");

// Official schema provenance (no requests in tests):
// https://docs.modrinth.com/api/operations/searchprojects/
// https://docs.modrinth.com/api/operations/getprojectversions/
// https://docs.modrinth.com/api/operations/getversion/
// https://docs.curseforge.com/rest-api/ (File, HashAlgo, FileRelationType)
pub const Provider = config.SourceKind;
pub const max_json_bytes = 4 * 1024 * 1024;
pub const max_items = 4096;
pub const max_string_bytes = 4096;
pub const max_file_bytes: u64 = 16 * 1024 * 1024 * 1024;

pub fn Owned(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        value: T,
        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
            self.* = undefined;
        }
    };
}

pub const Compatibility = struct {
    minecraft_version: []const u8,
    loader: config.Loader,
};
pub const Hashes = struct { sha1: ?[]const u8 = null, sha256: ?[]const u8 = null, sha512: ?[]const u8 = null };
pub const ManualReason = enum { distribution_disabled, missing_url, unavailable, provider_disabled };
pub const ManualRequired = struct { official_page: []const u8, reason: ManualReason };
pub const Download = union(enum) { remote: []const u8, manual_required: ManualRequired };
pub const File = struct {
    filename: []const u8,
    hashes: Hashes,
    size: ?u64 = null,
    primary: bool = false,
    download: Download,
    /// In-memory proof from authorized official metadata, never a receipt permission.
    authorization: ?RemoteAuthorization = null,
};

pub const RemotePolicy = struct {
    enabled: bool = false,
    approved_download_hosts: []const []const u8 = &.{},
};
pub const RemoteAuthorization = struct {
    project_id: []const u8,
    file_id: []const u8,
    filename: []const u8,
    url: []const u8,
    sha1: []const u8,
    size: u64,
    official_page: []const u8,
    distribution_allowed: bool,
    available: bool,
    approved_download_hosts: []const []const u8,
};
pub fn approvedDownloadUrl(url: []const u8, hosts: []const []const u8) bool {
    if (!safeHttpsUrl(url)) return false;
    const uri = std.Uri.parse(url) catch return false;
    const host = (uri.host orelse return false).percent_encoded;
    for (hosts) |approved| if (std.ascii.eqlIgnoreCase(host, approved)) return true;
    return false;
}
fn sameHostSnapshot(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| if (!std.ascii.eqlIgnoreCase(left, right)) return false;
    return true;
}
pub fn validateRemoteAuthorization(provider: Provider, project_id: []const u8, file_id: []const u8, file: File, policy: RemotePolicy) !void {
    if (!policy.enabled) return error.ProviderDisabled;
    if (provider != .curseforge or file.download != .remote) return error.InvalidRemoteAuthorization;
    const proof = file.authorization orelse return error.MissingRemoteAuthorization;
    try curseForgeId(project_id);
    try curseForgeId(file_id);
    if (!proof.distribution_allowed or !proof.available or !officialCurseForgePage(proof.official_page)) return error.InvalidRemoteAuthorization;
    if (!std.mem.eql(u8, proof.project_id, project_id) or !std.mem.eql(u8, proof.file_id, file_id) or
        !std.mem.eql(u8, proof.filename, file.filename) or !std.mem.eql(u8, proof.url, file.download.remote) or
        file.size == null or proof.size != file.size.? or proof.size == 0 or proof.size > max_file_bytes or
        file.hashes.sha1 == null or !std.mem.eql(u8, proof.sha1, file.hashes.sha1.?) or file.hashes.sha256 != null or file.hashes.sha512 != null or
        !sameHostSnapshot(proof.approved_download_hosts, policy.approved_download_hosts)) return error.InvalidRemoteAuthorization;
    if (!config.validId(file.filename)) return error.UnsafeFilename;
    try validateHashes(file.hashes);
    if (!approvedDownloadUrl(proof.url, policy.approved_download_hosts)) return error.UnapprovedDownloadHost;
}
pub fn authorizeFiles(result: *Owned(VersionSet), project_value: Project, policy: RemotePolicy) !void {
    const a = result.arena.allocator();
    if (policy.approved_download_hosts.len == 0 or policy.approved_download_hosts.len > 64) return error.UnapprovedDownloadHost;
    const hosts = try a.alloc([]const u8, policy.approved_download_hosts.len);
    for (policy.approved_download_hosts, hosts) |host, *out| {
        if (host.len == 0 or host.len > 253) return error.UnapprovedDownloadHost;
        out.* = try a.dupe(u8, host);
    }
    for (@constCast(result.value.versions)) |*version_value| {
        for (@constCast(version_value.files)) |*file| {
            if (file.download != .remote) continue;
            const sha1 = file.hashes.sha1 orelse return error.MissingHash;
            const size = file.size orelse return error.MissingFileSize;
            if (size == 0 or size > max_file_bytes) return error.InvalidFileSize;
            const proof: RemoteAuthorization = .{
                .project_id = try a.dupe(u8, version_value.project_id),
                .file_id = try a.dupe(u8, version_value.id),
                .filename = try a.dupe(u8, file.filename),
                .url = try a.dupe(u8, file.download.remote),
                .sha1 = try a.dupe(u8, sha1),
                .size = size,
                .official_page = try a.dupe(u8, project_value.official_page),
                .distribution_allowed = project_value.distribution_allowed,
                .available = true, // Only available files acquire a remote tag in the parser.
                .approved_download_hosts = hosts,
            };
            var candidate = file.*;
            candidate.authorization = proof;
            try validateRemoteAuthorization(version_value.provider, version_value.project_id, version_value.id, candidate, policy);
            file.authorization = proof;
        }
    }
}

pub const DependencyKind = enum { required, optional, incompatible, embedded };
pub const Dependency = struct {
    kind: DependencyKind,
    project_id: ?[]const u8 = null,
    version_id: ?[]const u8 = null,
    file_name: ?[]const u8 = null,
};
pub const Project = struct {
    provider: Provider,
    id: []const u8,
    name: []const u8,
    summary: []const u8 = "",
    official_page: []const u8,
    distribution_allowed: bool = false,
    icon_url: ?[]const u8 = null,
};
pub const Catalog = struct { projects: []const Project, total: u64 };
pub const Version = struct {
    provider: Provider,
    project_id: []const u8,
    id: []const u8,
    name: []const u8,
    minecraft_versions: []const []const u8,
    loaders: []const []const u8,
    files: []const File,
    dependencies: []const Dependency,
};
pub const VersionSet = struct { versions: []const Version };

/// Shared bounded structured-JSON accessors. Missing/type-invalid fields fail closed.
pub const Json = struct {
    pub fn parse(a: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(std.json.Value) {
        if (bytes.len > max_json_bytes) return error.ResponseTooLarge;
        // Ignored provider fields (such as changelogs) can exceed the semantic
        // field limit. The complete response stays bounded; accessors below
        // retain strict limits for every field that enters our model.
        return std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always, .max_value_len = max_json_bytes });
    }
    pub fn field(v: std.json.Value, key: []const u8) !std.json.Value {
        if (v != .object) return error.InvalidResponse;
        return v.object.get(key) orelse error.MissingField;
    }
    pub fn optional(v: std.json.Value, key: []const u8) !?std.json.Value {
        if (v != .object) return error.InvalidResponse;
        const value = v.object.get(key) orelse return null;
        return if (value == .null) null else value;
    }
    pub fn string(v: std.json.Value) ![]const u8 {
        if (v != .string or v.string.len > max_string_bytes or !std.unicode.utf8ValidateSlice(v.string)) return error.InvalidString;
        return v.string;
    }
    pub fn text(v: std.json.Value, key: []const u8) ![]const u8 {
        return string(try field(v, key));
    }
    pub fn optText(v: std.json.Value, key: []const u8) !?[]const u8 {
        return if (try optional(v, key)) |item| try string(item) else null;
    }
    pub fn unsigned(v: std.json.Value) !u64 {
        if (v != .integer or v.integer < 0) return error.InvalidNumber;
        return @intCast(v.integer);
    }
    pub fn number(v: std.json.Value, key: []const u8) !u64 {
        return unsigned(try field(v, key));
    }
    pub fn boolean(v: std.json.Value) !bool {
        if (v != .bool) return error.InvalidResponse;
        return v.bool;
    }
    pub fn array(v: std.json.Value) ![]const std.json.Value {
        if (v != .array) return error.InvalidResponse;
        if (v.array.items.len > max_items) return error.TooManyItems;
        return v.array.items;
    }
    pub fn strings(a: std.mem.Allocator, v: std.json.Value) ![]const []const u8 {
        const items = try array(v);
        const result = try a.alloc([]const u8, items.len);
        for (items, result) |item, *out| out.* = try string(item);
        return result;
    }
};

pub fn validToken(s: []const u8) bool {
    if (s.len == 0 or s.len > 128) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return !std.mem.eql(u8, s, ".") and !std.mem.eql(u8, s, "..");
}
pub fn token(s: []const u8) ![]const u8 {
    if (!validToken(s)) return error.InvalidId;
    return s;
}
pub fn numericId(a: std.mem.Allocator, v: std.json.Value) ![]const u8 {
    const n = try Json.unsigned(v);
    if (n == 0 or n > std.math.maxInt(i32)) return error.InvalidId;
    return std.fmt.allocPrint(a, "{d}", .{n});
}
pub fn validHash(s: []const u8, len: usize) bool {
    if (s.len != len) return false;
    for (s) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}
pub fn validateHashes(h: Hashes) !void {
    if (h.sha1 == null and h.sha256 == null and h.sha512 == null) return error.MissingHash;
    if (h.sha256) |s| if (!validHash(s, 64)) return error.InvalidHash;
    if (h.sha1) |s| if (!validHash(s, 40)) return error.InvalidHash;
    if (h.sha512) |s| if (!validHash(s, 128)) return error.InvalidHash;
}
pub fn parseHashes(v: std.json.Value) !Hashes {
    const h: Hashes = .{ .sha1 = try Json.optText(v, "sha1"), .sha256 = try Json.optText(v, "sha256"), .sha512 = try Json.optText(v, "sha512") };
    try validateHashes(h);
    return h;
}
pub fn hashesMatch(expected: Hashes, actual: Hashes) bool {
    validateHashes(expected) catch return false;
    validateHashes(actual) catch return false;
    if (expected.sha256) |e| if (!std.ascii.eqlIgnoreCase(e, actual.sha256 orelse return false)) return false;
    if (expected.sha1) |e| if (!std.ascii.eqlIgnoreCase(e, actual.sha1 orelse return false)) return false;
    if (expected.sha512) |e| if (!std.ascii.eqlIgnoreCase(e, actual.sha512 orelse return false)) return false;
    return true;
}
pub fn verifyBytes(bytes: []const u8, hashes: Hashes, size: ?u64) !void {
    try validateHashes(hashes);
    if (size) |s| if (s != bytes.len) return error.SizeMismatch;
    if (hashes.sha1) |expected| {
        var digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(bytes, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        if (!std.ascii.eqlIgnoreCase(expected, &hex)) return error.HashMismatch;
    }
    if (hashes.sha256) |expected| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        if (!std.ascii.eqlIgnoreCase(expected, &hex)) return error.HashMismatch;
    }
    if (hashes.sha512) |expected| {
        var digest: [64]u8 = undefined;
        std.crypto.hash.sha2.Sha512.hash(bytes, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        if (!std.ascii.eqlIgnoreCase(expected, &hex)) return error.HashMismatch;
    }
}

/// Lexical check only. The future executor must also reject private resolved IPs,
/// symlink traversal and redirects; this module never opens a download URL.
pub fn safeHttpsUrl(url: []const u8) bool {
    if (url.len > max_string_bytes or !std.mem.startsWith(u8, url, "https://")) return false;
    for (url, 0..) |c, i| {
        if (c <= 32 or c >= 127 or std.mem.indexOfScalar(u8, "\\\"<>`{}|^[]", c) != null) return false;
        if (c == '%' and (i + 2 >= url.len or !std.ascii.isHex(url[i + 1]) or !std.ascii.isHex(url[i + 2]))) return false;
    }
    const uri = std.Uri.parse(url) catch return false;
    if (uri.user != null or uri.password != null or uri.port != null or uri.fragment != null) return false;
    const host = if (uri.host) |h| h.percent_encoded else return false;
    if (host.len == 0 or std.mem.indexOfScalar(u8, host, '.') == null or std.mem.endsWith(u8, host, ".local") or std.mem.endsWith(u8, host, ".localhost")) return false;
    var all_numeric = true;
    for (host) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.') return false;
        if (!std.ascii.isDigit(c) and c != '.') all_numeric = false;
    }
    return !all_numeric;
}
pub fn officialCurseForgePage(url: []const u8) bool {
    if (!safeHttpsUrl(url)) return false;
    if (!std.mem.startsWith(u8, url, "https://www.curseforge.com/minecraft/")) return false;
    if (std.mem.indexOfAny(u8, url, "?#%") != null or std.mem.endsWith(u8, url, "/")) return false;
    var parts = std.mem.splitScalar(u8, url["https://www.curseforge.com/minecraft/".len..], '/');
    const category = parts.next() orelse return false;
    if (!std.mem.eql(u8, category, "mc-mods") and !std.mem.eql(u8, category, "modpacks") and !std.mem.eql(u8, category, "texture-packs") and !std.mem.eql(u8, category, "shaders")) return false;
    if (!validToken(parts.next() orelse return false)) return false;
    return parts.next() == null;
}
pub fn compatible(v: Version, filter: Compatibility) bool {
    const loader = if (filter.loader == .vanilla) "minecraft" else @tagName(filter.loader);
    const loader_ok = contains(v.loaders, loader) or (filter.loader == .quilt and contains(v.loaders, "fabric"));
    return contains(v.minecraft_versions, filter.minecraft_version) and loader_ok;
}
pub fn contains(items: []const []const u8, text: []const u8) bool {
    for (items) |item| if (std.mem.eql(u8, item, text)) return true;
    return false;
}

fn modrinthProject(a: std.mem.Allocator, v: std.json.Value, search: bool) !Project {
    const id = try token(try Json.text(v, if (search) "project_id" else "id"));
    const kind = try token(try Json.text(v, "project_type"));
    if (!contains(&.{ "mod", "modpack", "resourcepack", "shader", "datapack", "plugin" }, kind)) return error.UnsupportedProjectType;
    return .{ .provider = .modrinth, .id = id, .name = try Json.text(v, "title"), .summary = try Json.text(v, "description"), .official_page = try std.fmt.allocPrint(a, "https://modrinth.com/{s}/{s}", .{ kind, id }), .distribution_allowed = true, .icon_url = if (try Json.optional(v, "icon_url")) |icon| if (icon == .string and safeHttpsUrl(icon.string)) icon.string else null else null };
}
pub fn parseModrinthCatalog(a: std.mem.Allocator, bytes: []const u8, search: bool) !Owned(Catalog) {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const aa = arena.allocator();
    const parsed = try Json.parse(aa, bytes);
    const items = if (search) try Json.array(try Json.field(parsed.value, "hits")) else &.{parsed.value};
    const projects = try aa.alloc(Project, items.len);
    for (items, projects) |v, *p| p.* = try modrinthProject(aa, v, search);
    try uniqueProjects(projects);
    const value: Catalog = .{ .projects = projects, .total = if (search) try Json.number(parsed.value, "total_hits") else 1 };
    return .{ .arena = arena, .value = value };
}
fn modrinthVersion(a: std.mem.Allocator, v: std.json.Value) !Version {
    const raw_files = try Json.array(try Json.field(v, "files"));
    if (raw_files.len == 0) return error.MissingFiles;
    const files = try a.alloc(File, raw_files.len);
    var primary_count: usize = 0;
    for (raw_files, files) |f, *out| {
        const filename = try Json.text(f, "filename");
        if (!config.validId(filename)) return error.UnsafeFilename;
        const url = try Json.text(f, "url");
        if (!safeHttpsUrl(url)) return error.UnsafeUrl;
        const size = if (try Json.optional(f, "size")) |s| try Json.unsigned(s) else null;
        if (size) |s| if (s > max_file_bytes) return error.FileTooLarge;
        const primary = try Json.boolean(try Json.field(f, "primary"));
        if (primary) primary_count += 1;
        out.* = .{ .filename = filename, .hashes = try parseHashes(try Json.field(f, "hashes")), .size = size, .primary = primary, .download = .{ .remote = url } };
    }
    if (primary_count > 1) return error.AmbiguousPrimaryFile;
    if (primary_count == 0) files[0].primary = true;
    try uniqueFiles(files);
    const raw_deps = try Json.array(try Json.field(v, "dependencies"));
    const deps = try a.alloc(Dependency, raw_deps.len);
    for (raw_deps, deps) |d, *out| {
        const kind = std.meta.stringToEnum(DependencyKind, try Json.text(d, "dependency_type")) orelse return error.UnsupportedDependency;
        const pid = try Json.optText(d, "project_id");
        const vid = try Json.optText(d, "version_id");
        const filename = try Json.optText(d, "file_name");
        if (pid) |s| _ = try token(s);
        if (vid) |s| _ = try token(s);
        if (filename) |s| if (!config.validId(s)) return error.UnsafeFilename;
        out.* = .{ .kind = kind, .project_id = pid, .version_id = vid, .file_name = filename };
    }
    return .{ .provider = .modrinth, .project_id = try token(try Json.text(v, "project_id")), .id = try token(try Json.text(v, "id")), .name = try Json.text(v, "name"), .minecraft_versions = try Json.strings(a, try Json.field(v, "game_versions")), .loaders = try Json.strings(a, try Json.field(v, "loaders")), .files = files, .dependencies = deps };
}
pub fn parseModrinthVersions(a: std.mem.Allocator, bytes: []const u8, single: bool, filter: ?Compatibility) !Owned(VersionSet) {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const aa = arena.allocator();
    const parsed = try Json.parse(aa, bytes);
    const items = try newestVersions(aa, if (single) &.{parsed.value} else try Json.array(parsed.value), "date_published");
    var versions: std.ArrayList(Version) = .empty;
    for (items) |v| {
        const version = try modrinthVersion(aa, v);
        if (filter) |f| if (!compatible(version, f)) continue;
        try versions.append(aa, version);
    }
    try uniqueVersions(versions.items);
    const value: VersionSet = .{ .versions = try versions.toOwnedSlice(aa) };
    return .{ .arena = arena, .value = value };
}
pub fn newestVersions(a: std.mem.Allocator, items: []const std.json.Value, date_key: []const u8) ![]const std.json.Value {
    const ordered = try a.dupe(std.json.Value, items);
    for (ordered) |value| _ = try Json.optText(value, date_key);
    std.mem.sort(std.json.Value, ordered, date_key, struct {
        fn date(value: std.json.Value, key: []const u8) []const u8 {
            const field = value.object.get(key) orelse return "";
            return if (field == .string) field.string else "";
        }
        fn less(key: []const u8, left: std.json.Value, right: std.json.Value) bool {
            return std.mem.order(u8, date(left, key), date(right, key)) == .gt;
        }
    }.less);
    return ordered;
}
pub fn uniqueProjects(projects: []const Project) !void {
    for (projects, 0..) |p, i| for (projects[0..i]) |other| if (std.mem.eql(u8, p.id, other.id)) return error.DuplicateId;
}
pub fn uniqueVersions(versions: []const Version) !void {
    for (versions, 0..) |v, i| for (versions[0..i]) |other| if (v.provider == other.provider and std.mem.eql(u8, v.id, other.id)) return error.DuplicateId;
}
pub fn uniqueFiles(files: []const File) !void {
    for (files, 0..) |f, i| for (files[0..i]) |other| if (std.ascii.eqlIgnoreCase(f.filename, other.filename)) return error.PathCollision;
}

pub const Request = struct {
    url: []const u8,
    user_agent: []const u8,
    max_body_bytes: usize = max_json_bytes,
    timeout_ms: u32 = 15000,
    follow_redirects: bool = false,
    /// Borrowed for this request only; adapters must not log, persist, or forward it.
    credential_header: ?CredentialHeader = null,
};
pub const Response = struct { status: u16, body: []u8 };
pub const RequestObserver = struct {
    context: ?*anyopaque,
    /// Called once immediately before each actual HTTP attempt; errors prevent transport.
    before_request: *const fn (?*anyopaque) anyerror!void,
};
pub const Transport = struct {
    context: ?*anyopaque,
    /// Return allocator-owned body; enforce bounds before buffering. No redirects.
    get: *const fn (?*anyopaque, std.mem.Allocator, Request) anyerror!Response,
};
pub const Client = struct {
    allocator: std.mem.Allocator,
    transport: Transport,
    user_agent: []const u8,
    timeout_ms: u32 = 15000,
    fn fetch(self: Client, path: []const u8) ![]u8 {
        if (self.user_agent.len == 0 or self.user_agent.len > 256 or self.timeout_ms == 0 or self.timeout_ms > 120000) return error.InvalidTransportOptions;
        for (self.user_agent) |c| if (c < 32 or c > 126) return error.InvalidTransportOptions;
        const url = try std.mem.concat(self.allocator, u8, &.{ "https://api.modrinth.com/v2", path });
        defer self.allocator.free(url);
        const response = try self.transport.get(self.transport.context, self.allocator, .{ .url = url, .user_agent = self.user_agent, .timeout_ms = self.timeout_ms });
        errdefer self.allocator.free(response.body);
        if (response.body.len > max_json_bytes) return error.ResponseTooLarge;
        if (response.status == 429) return error.RateLimited;
        if (response.status != 200) return error.HttpFailure;
        return response.body;
    }
    pub fn search(self: Client, query: []const u8, kind: []const u8, filter: Compatibility, offset: u32, limit: u16) !Owned(Catalog) {
        if (limit == 0 or limit > 100 or query.len > 512 or !std.unicode.utf8ValidateSlice(query) or !contains(&.{ "mod", "modpack", "resourcepack", "shader", "datapack", "plugin" }, kind)) return error.InvalidQuery;
        _ = try token(filter.minecraft_version);
        const loader = if (filter.loader == .vanilla) "minecraft" else @tagName(filter.loader);
        const type_facet = try std.fmt.allocPrint(self.allocator, "project_type:{s}", .{kind});
        defer self.allocator.free(type_facet);
        const game_facet = try std.fmt.allocPrint(self.allocator, "versions:{s}", .{filter.minecraft_version});
        defer self.allocator.free(game_facet);
        const loader_facet = try std.fmt.allocPrint(self.allocator, "categories:{s}", .{loader});
        defer self.allocator.free(loader_facet);
        const facets = try std.json.Stringify.valueAlloc(self.allocator, .{ .{type_facet}, .{game_facet}, .{loader_facet} }, .{});
        defer self.allocator.free(facets);
        const encoded = try encode(self.allocator, facets);
        defer self.allocator.free(encoded);
        const q = try encode(self.allocator, query);
        defer self.allocator.free(q);
        const path = try std.fmt.allocPrint(self.allocator, "/search?query={s}&facets={s}&offset={d}&limit={d}", .{ q, encoded, offset, limit });
        defer self.allocator.free(path);
        const bytes = try self.fetch(path);
        defer self.allocator.free(bytes);
        return parseModrinthCatalog(self.allocator, bytes, true);
    }
    pub fn project(self: Client, id: []const u8) !Owned(Catalog) {
        _ = try token(id);
        const path = try std.fmt.allocPrint(self.allocator, "/project/{s}", .{id});
        defer self.allocator.free(path);
        const bytes = try self.fetch(path);
        defer self.allocator.free(bytes);
        var result = try parseModrinthCatalog(self.allocator, bytes, false);
        errdefer result.deinit();
        if (result.value.projects.len != 1 or !std.mem.eql(u8, result.value.projects[0].id, id)) return error.ProjectMismatch;
        return result;
    }
    pub fn versions(self: Client, id: []const u8, filter: Compatibility) !Owned(VersionSet) {
        _ = try token(id);
        _ = try token(filter.minecraft_version);
        const loaders = try std.json.Stringify.valueAlloc(self.allocator, .{if (filter.loader == .vanilla) "minecraft" else @tagName(filter.loader)}, .{});
        defer self.allocator.free(loaders);
        const games = try std.json.Stringify.valueAlloc(self.allocator, .{filter.minecraft_version}, .{});
        defer self.allocator.free(games);
        const el = try encode(self.allocator, loaders);
        defer self.allocator.free(el);
        const eg = try encode(self.allocator, games);
        defer self.allocator.free(eg);
        const path = try std.fmt.allocPrint(self.allocator, "/project/{s}/version?loaders={s}&game_versions={s}&include_changelog=false", .{ id, el, eg });
        defer self.allocator.free(path);
        const bytes = try self.fetch(path);
        defer self.allocator.free(bytes);
        var result = try parseModrinthVersions(self.allocator, bytes, false, filter);
        errdefer result.deinit();
        for (result.value.versions) |v| if (!std.mem.eql(u8, v.project_id, id)) return error.ProjectMismatch;
        return result;
    }
    pub fn version(self: Client, id: []const u8, filter: Compatibility) !Owned(VersionSet) {
        _ = try token(id);
        const path = try std.fmt.allocPrint(self.allocator, "/version/{s}", .{id});
        defer self.allocator.free(path);
        const bytes = try self.fetch(path);
        defer self.allocator.free(bytes);
        var result = try parseModrinthVersions(self.allocator, bytes, true, filter);
        errdefer result.deinit();
        if (result.value.versions.len != 1 or !std.mem.eql(u8, result.value.versions[0].id, id)) return error.VersionMismatch;
        return result;
    }
    pub fn versionBySha1(self: Client, sha1: []const u8) !?Owned(VersionSet) {
        if (!validHash(sha1, 40)) return error.InvalidHash;
        if (self.user_agent.len == 0 or self.user_agent.len > 256 or self.timeout_ms == 0 or self.timeout_ms > 120000) return error.InvalidTransportOptions;
        for (self.user_agent) |c| if (c < 32 or c > 126) return error.InvalidTransportOptions;
        const url = try std.fmt.allocPrint(self.allocator, "https://api.modrinth.com/v2/version_file/{s}?algorithm=sha1", .{sha1});
        defer self.allocator.free(url);
        const response = try self.transport.get(self.transport.context, self.allocator, .{ .url = url, .user_agent = self.user_agent, .timeout_ms = self.timeout_ms });
        defer self.allocator.free(response.body);
        if (response.body.len > max_json_bytes) return error.ResponseTooLarge;
        if (response.status == 404) return null;
        if (response.status == 429) return error.RateLimited;
        if (response.status != 200) return error.HttpFailure;
        var result = try parseModrinthVersions(self.allocator, response.body, true, null);
        errdefer result.deinit();
        if (result.value.versions.len != 1) return error.VersionMismatch;
        return result;
    }
};
pub fn encode(a: std.mem.Allocator, s: []const u8) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(a);
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') try result.append(a, c) else {
            try result.appendSlice(a, &.{ '%', "0123456789ABCDEF"[c >> 4], "0123456789ABCDEF"[c & 15] });
        }
    }
    return result.toOwnedSlice(a);
}

const testing = std.testing;
const test_hash = "0000000000000000000000000000000000000000";
const test_filter: Compatibility = .{ .minecraft_version = "1.20.1", .loader = .fabric };
const mr_version_fixture =
    \\{"id":"V1","project_id":"P1","name":"v1","game_versions":["1.20.1"],"loaders":["fabric"],"dependencies":[{"dependency_type":"optional","project_id":"P2","version_id":null,"file_name":null}],"files":[{"filename":"mod.jar","primary":true,"url":"https://cdn.modrinth.com/data/P1/V1/mod.jar","hashes":{"sha1":"0000000000000000000000000000000000000000"},"size":3}]}
;
const cf_catalog_fixture =
    \\{"data":[{"id":12,"name":"Example","summary":"fixture","links":{"websiteUrl":"https://www.curseforge.com/minecraft/mc-mods/example"},"allowModDistribution":false}],"pagination":{"totalCount":1}}
;
const cf_version_fixture =
    \\{"data":[{"id":34,"modId":12,"displayName":"Example 1","fileName":"example.jar","isAvailable":true,"downloadUrl":null,"fileLength":3,"hashes":[{"algo":1,"value":"0000000000000000000000000000000000000000"},{"algo":2,"value":"md5-ignored"}],"gameVersions":["1.20.1","Fabric"],"dependencies":[{"modId":42,"relationType":3}]}]}
;
fn exerciseParsers(a: std.mem.Allocator) !void {
    var mr = try parseModrinthVersions(a, mr_version_fixture, true, test_filter);
    defer mr.deinit();
    var cf = try parseCurseForgeCatalog(a, cf_catalog_fixture, false);
    defer cf.deinit();
    var versions = try parseCurseForgeVersions(a, cf_version_fixture, false, cf.value.projects[0], test_filter);
    defer versions.deinit();
}
test "owned version strings compatibility hashes and CurseForge restriction" {
    const input = try testing.allocator.dupe(u8, mr_version_fixture);
    defer testing.allocator.free(input);
    var mr = try parseModrinthVersions(testing.allocator, input, true, test_filter);
    defer mr.deinit();
    @memset(input, 'x');
    try testing.expectEqualStrings("V1", mr.value.versions[0].id);
    try testing.expect(compatible(mr.value.versions[0], test_filter));
    try testing.expect(!compatible(mr.value.versions[0], .{ .minecraft_version = "1.20.1", .loader = .forge }));
    var cf = try parseCurseForgeCatalog(testing.allocator, cf_catalog_fixture, false);
    defer cf.deinit();
    var versions = try parseCurseForgeVersions(testing.allocator, cf_version_fixture, false, cf.value.projects[0], test_filter);
    defer versions.deinit();
    const file = versions.value.versions[0].files[0];
    try testing.expectEqual(ManualReason.distribution_disabled, file.download.manual_required.reason);
    try testing.expectEqualStrings("https://www.curseforge.com/minecraft/mc-mods/example/files/34", file.download.manual_required.official_page);
    try testing.expectEqualStrings(test_hash, file.hashes.sha1.?);
    try testing.expect(file.hashes.sha512 == null);
    try testing.expectEqual(DependencyKind.required, versions.value.versions[0].dependencies[0].kind);
}
test "provider parse OOM unwinds all ownership" {
    try @import("test_allocations").checkAllAllocationFailures(testing.allocator, exerciseParsers, .{});
}
test "hash algorithms verify correctly and URLs and malformed responses fail closed" {
    try verifyBytes("abc", .{ .sha1 = "a9993e364706816aba3e25717850c26c9cd0d89d", .sha512 = "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f" }, 3);
    try testing.expectError(error.HashMismatch, verifyBytes("abc", .{ .sha1 = test_hash }, null));
    try testing.expectError(error.SizeMismatch, verifyBytes("abc", .{ .sha1 = test_hash }, 4));
    for ([_][]const u8{ "http://cdn.modrinth.com/a", "https://localhost/a", "https://127.0.0.1/a", "https://a:b@cdn.modrinth.com/a", "https://cdn.modrinth.com:8443/a", "https://cdn.modrinth.com/a#fragment" }) |url| try testing.expect(!safeHttpsUrl(url));
    try testing.expectError(error.InvalidResponse, parseModrinthCatalog(testing.allocator, "[]", true));
    try testing.expectError(error.MissingHash, validateHashes(.{}));
    try testing.expectError(error.InvalidHash, validateHashes(.{ .sha512 = test_hash }));
    const too_large = try testing.allocator.alloc(u8, max_json_bytes + 1);
    defer testing.allocator.free(too_large);
    try testing.expectError(error.ResponseTooLarge, parseModrinthVersions(testing.allocator, too_large, false, null));
}
const FixtureTransport = struct {
    calls: usize = 0,
    mode: enum { search, project, versions, version, rate_limited, oversized } = .search,
    fn get(ctx: ?*anyopaque, a: std.mem.Allocator, req: Request) !Response {
        const self: *FixtureTransport = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        try testing.expect(std.mem.startsWith(u8, req.url, "https://api.modrinth.com/v2/"));
        try testing.expect(!req.follow_redirects and req.max_body_bytes == max_json_bytes and req.timeout_ms > 0);
        try testing.expect(req.credential_header == null);
        const body = switch (self.mode) {
            .search => blk: {
                try testing.expect(std.mem.indexOf(u8, req.url, "query=a%26b") != null);
                try testing.expect(std.mem.indexOf(u8, req.url, "facets=%5B") != null);
                break :blk try a.dupe(u8, "{\"hits\":[{\"project_id\":\"P1\",\"project_type\":\"mod\",\"title\":\"Example\",\"description\":\"fixture\"}],\"total_hits\":1}");
            },
            .project => try a.dupe(u8, "{\"id\":\"P1\",\"project_type\":\"mod\",\"title\":\"Example\",\"description\":\"fixture\"}"),
            .versions => try std.mem.concat(a, u8, &.{ "[", mr_version_fixture, "]" }),
            .version => try a.dupe(u8, mr_version_fixture),
            .rate_limited => try a.dupe(u8, "{}"),
            .oversized => try a.alloc(u8, max_json_bytes + 1),
        };
        return .{ .status = if (self.mode == .rate_limited) 429 else 200, .body = body };
    }
};
fn exerciseClient(a: std.mem.Allocator) !void {
    var fixture: FixtureTransport = .{};
    const client: Client = .{ .allocator = a, .transport = .{ .context = &fixture, .get = FixtureTransport.get }, .user_agent = "Vela/fixture (test.invalid)" };
    var search = try client.search("a&b", "mod", test_filter, 0, 10);
    defer search.deinit();
    fixture.mode = .project;
    var project = try client.project("P1");
    defer project.deinit();
    fixture.mode = .versions;
    var versions = try client.versions("P1", test_filter);
    defer versions.deinit();
    fixture.mode = .version;
    var version = try client.version("V1", test_filter);
    defer version.deinit();
}

const curseforge = @import("providers/curseforge.zig");
const dependencies = @import("providers/dependencies.zig");

pub const parseCurseForgeCatalog = curseforge.parseCurseForgeCatalog;
pub const parseCurseForgeVersions = curseforge.parseCurseForgeVersions;
pub const CredentialHeader = curseforge.CredentialHeader;
pub const CurseForgeOptions = curseforge.CurseForgeOptions;
pub const curseforge_api_origin = curseforge.curseforge_api_origin;
pub const curseforge_api_base = curseforge.curseforge_api_base;
pub const credentialScopeAllowed = curseforge.credentialScopeAllowed;
pub const CurseForgeClient = curseforge.CurseForgeClient;
const curseForgeId = curseforge.curseForgeId;

pub const VersionKey = dependencies.VersionKey;
pub const DependencyChoice = dependencies.DependencyChoice;
pub const IssueKind = dependencies.IssueKind;
pub const DependencyIssue = dependencies.DependencyIssue;
pub const DependencyPlan = dependencies.DependencyPlan;
pub const planDependencies = dependencies.planDependencies;

comptime {
    _ = curseforge;
    _ = dependencies;
}
