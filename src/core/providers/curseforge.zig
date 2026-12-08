//! CurseForge catalog/version parsers and authenticated HTTP client.
const std = @import("std");
const config = @import("../config.zig");
const cp = @import("../content_providers.zig");

const Owned = cp.Owned;
const Project = cp.Project;
const Catalog = cp.Catalog;
const Version = cp.Version;
const VersionSet = cp.VersionSet;
const Compatibility = cp.Compatibility;
const Dependency = cp.Dependency;
const DependencyKind = cp.DependencyKind;
const File = cp.File;
const Download = cp.Download;
const Hashes = cp.Hashes;
const ManualReason = cp.ManualReason;
const RemotePolicy = cp.RemotePolicy;
const Json = cp.Json;
const Request = cp.Request;
const Response = cp.Response;
const RequestObserver = cp.RequestObserver;
const Transport = cp.Transport;
const max_json_bytes = cp.max_json_bytes;
const max_items = cp.max_items;
const max_file_bytes = cp.max_file_bytes;
const authorizeFiles = cp.authorizeFiles;
const token = cp.token;
const numericId = cp.numericId;
const validateHashes = cp.validateHashes;
const safeHttpsUrl = cp.safeHttpsUrl;
const officialCurseForgePage = cp.officialCurseForgePage;
const compatible = cp.compatible;
const contains = cp.contains;
const newestVersions = cp.newestVersions;
const uniqueProjects = cp.uniqueProjects;
const uniqueVersions = cp.uniqueVersions;
const uniqueFiles = cp.uniqueFiles;
const encode = cp.encode;

fn curseforgeProject(a: std.mem.Allocator, v: std.json.Value) !Project {
    const page = try Json.text(try Json.field(v, "links"), "websiteUrl");
    if (!officialCurseForgePage(page)) return error.UnsafeOfficialPage;
    const logo = try Json.optional(v, "logo");
    const icon = if (logo) |value| if (value == .object) try Json.optional(value, "thumbnailUrl") orelse try Json.optional(value, "url") else null else null;
    return .{ .provider = .curseforge, .id = try numericId(a, try Json.field(v, "id")), .name = try Json.text(v, "name"), .summary = try Json.text(v, "summary"), .official_page = page, .distribution_allowed = if (try Json.optional(v, "allowModDistribution")) |allowed| try Json.boolean(allowed) else false, .icon_url = if (icon) |value| if (value == .string and safeHttpsUrl(value.string)) value.string else null else null };
}
/// Bounded metadata parser; never performs transport or handles credentials.
pub fn parseCurseForgeCatalog(a: std.mem.Allocator, bytes: []const u8, single: bool) !Owned(Catalog) {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const aa = arena.allocator();
    const parsed = try Json.parse(aa, bytes);
    const data = try Json.field(parsed.value, "data");
    const items = if (single) &.{data} else try Json.array(data);
    const projects = try aa.alloc(Project, items.len);
    for (items, projects) |v, *p| p.* = try curseforgeProject(aa, v);
    try uniqueProjects(projects);
    const value: Catalog = .{ .projects = projects, .total = if (single) 1 else try Json.number(try Json.field(parsed.value, "pagination"), "totalCount") };
    return .{ .arena = arena, .value = value };
}
fn cfDependency(a: std.mem.Allocator, d: std.json.Value) !Dependency {
    const relation = try Json.number(d, "relationType");
    const kind: DependencyKind = switch (relation) {
        1 => .embedded,
        2 => .optional,
        3 => .required,
        5 => .incompatible,
        else => return error.UnsupportedDependency,
    };
    return .{ .kind = kind, .project_id = try numericId(a, try Json.field(d, "modId")) };
}
fn curseforgeVersion(a: std.mem.Allocator, v: std.json.Value, project: Project, allow_remote: bool) !Version {
    if (project.provider != .curseforge or !officialCurseForgePage(project.official_page)) return error.InvalidProject;
    const pid = try numericId(a, try Json.field(v, "modId"));
    if (!std.mem.eql(u8, pid, project.id)) return error.ProjectMismatch;
    const id = try numericId(a, try Json.field(v, "id"));
    const filename = try Json.text(v, "fileName");
    if (!config.validId(filename)) return error.UnsafeFilename;
    var hashes: Hashes = .{};
    for (try Json.array(try Json.field(v, "hashes"))) |h| {
        switch (try Json.number(h, "algo")) {
            1 => {
                if (hashes.sha1 != null) return error.DuplicateHash;
                hashes.sha1 = try Json.text(h, "value");
            },
            2 => {}, // Official HashAlgo 2 is MD5, NOT SHA512.
            else => return error.UnsupportedHash,
        }
    }
    try validateHashes(hashes);
    const size = if (try Json.optional(v, "fileLength")) |s| try Json.unsigned(s) else null;
    if (size) |s| if (s > max_file_bytes) return error.FileTooLarge;
    const available = try Json.boolean(try Json.field(v, "isAvailable"));
    const url = try Json.optText(v, "downloadUrl");
    const reason: ManualReason = if (!project.distribution_allowed) .distribution_disabled else if (!available) .unavailable else if (url == null or url.?.len == 0) .missing_url else .provider_disabled;
    const files = try a.alloc(File, 1);
    const download: Download = if (allow_remote and project.distribution_allowed and available and url != null and url.?.len != 0) remote: {
        if (!safeHttpsUrl(url.?)) return error.UnsafeDownloadUrl;
        break :remote .{ .remote = url.? };
    } else .{ .manual_required = .{ .official_page = try std.fmt.allocPrint(a, "{s}/files/{s}", .{ project.official_page, id }), .reason = reason } };
    files[0] = .{ .filename = filename, .hashes = hashes, .size = size, .primary = true, .download = download };
    const raw_deps = try Json.array(try Json.field(v, "dependencies"));
    const deps = try a.alloc(Dependency, raw_deps.len);
    for (raw_deps, deps) |d, *out| out.* = try cfDependency(a, d);
    const game_versions = try Json.strings(a, try Json.field(v, "gameVersions"));
    var loaders: std.ArrayList([]const u8) = .empty;
    for (game_versions) |s| {
        const loader: ?[]const u8 = if (std.mem.eql(u8, s, "Fabric")) "fabric" else if (std.mem.eql(u8, s, "Forge")) "forge" else if (std.mem.eql(u8, s, "NeoForge")) "neoforge" else if (std.mem.eql(u8, s, "Quilt")) "quilt" else null;
        if (loader) |l| if (!contains(loaders.items, l)) try loaders.append(a, l);
    }
    if (loaders.items.len == 0 and (std.mem.indexOf(u8, project.official_page, "/texture-packs/") != null or std.mem.indexOf(u8, project.official_page, "/shaders/") != null)) try loaders.append(a, "minecraft");
    return .{ .provider = .curseforge, .project_id = pid, .id = id, .name = try Json.text(v, "displayName"), .minecraft_versions = game_versions, .loaders = try loaders.toOwnedSlice(a), .files = files, .dependencies = deps };
}
pub fn parseCurseForgeVersions(a: std.mem.Allocator, bytes: []const u8, single: bool, project: Project, filter: ?Compatibility) !Owned(VersionSet) {
    return parseCurseForgeVersionsMode(a, bytes, single, project, filter, false);
}
pub fn parseCurseForgeVersionsMode(a: std.mem.Allocator, bytes: []const u8, single: bool, project: Project, filter: ?Compatibility, allow_remote: bool) !Owned(VersionSet) {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const aa = arena.allocator();
    const parsed = try Json.parse(aa, bytes);
    const data = try Json.field(parsed.value, "data");
    const items = try newestVersions(aa, if (single) &.{data} else try Json.array(data), "fileDate");
    var versions: std.ArrayList(Version) = .empty;
    for (items) |v| {
        const version = try curseforgeVersion(aa, v, project, allow_remote);
        if (filter) |f| if (!compatible(version, f)) continue;
        try versions.append(aa, version);
    }
    try uniqueVersions(versions.items);
    const value: VersionSet = .{ .versions = try versions.toOwnedSlice(aa) };
    return .{ .arena = arena, .value = value };
}


pub const CredentialHeader = struct { name: []const u8, value: []const u8 };
pub const CurseForgeOptions = struct {
    enabled: bool = false,
    api_key: ?[]const u8 = null,
    terms_approved: bool = false,
};
pub const curseforge_api_origin = "https://api.curseforge.com";
pub const curseforge_api_base = curseforge_api_origin ++ "/v1";

fn validCurseForgeKey(key: []const u8) bool {
    if (key.len == 0 or key.len > 512) return false;
    for (key) |c| if (c < 33 or c > 126) return false;
    return true;
}
/// Adapters must enforce this again before emitting any credential header.
pub fn credentialScopeAllowed(request: Request) bool {
    const header = request.credential_header orelse return true;
    return std.mem.eql(u8, header.name, "x-api-key") and validCurseForgeKey(header.value) and
        !request.follow_redirects and safeHttpsUrl(request.url) and
        std.mem.startsWith(u8, request.url, curseforge_api_base ++ "/");
}
pub fn curseForgeId(id: []const u8) !void {
    if (id.len == 0 or id.len > 10 or id[0] == '0') return error.InvalidId;
    for (id) |c| if (!std.ascii.isDigit(c)) return error.InvalidId;
    const value = std.fmt.parseInt(u32, id, 10) catch return error.InvalidId;
    if (value > std.math.maxInt(i32)) return error.InvalidId;
}
fn curseForgeClass(kind: []const u8) !u32 {
    if (std.mem.eql(u8, kind, "mod")) return 6;
    if (std.mem.eql(u8, kind, "modpack")) return 4471;
    if (std.mem.eql(u8, kind, "resourcepack")) return 12;
    if (std.mem.eql(u8, kind, "shader")) return 6552;
    return error.InvalidQuery;
}
fn curseForgeLoader(loader: config.Loader) u8 {
    return switch (loader) {
        .vanilla => 0,
        .forge => 1,
        .fabric => 4,
        .quilt => 5,
        .neoforge => 6,
    };
}
fn curseForgeProjectMetadata(v: std.json.Value, expected_class: ?u32) !void {
    if (try Json.number(v, "gameId") != 432) return error.GameMismatch;
    const class = try Json.number(v, "classId");
    if (expected_class) |expected| {
        if (class != expected) return error.ProjectTypeMismatch;
    } else if (class != 6 and class != 4471 and class != 12 and class != 6552) return error.UnsupportedProjectType;
}
fn curseForgePagination(v: std.json.Value, count: usize, index: u32, page_size: u16) !u64 {
    const pagination = try Json.field(v, "pagination");
    const total = try Json.number(pagination, "totalCount");
    if (try Json.number(pagination, "index") != index or try Json.number(pagination, "pageSize") != page_size or
        try Json.number(pagination, "resultCount") != count or count > page_size or
        (count != 0 and @as(u64, index) + count > total)) return error.InvalidPagination;
    return total;
}

/// No transport is authorized until all three independent opt-in gates pass.
/// Credentials and user-agent are borrowed for the lifetime of each synchronous request.
pub const CurseForgeClient = struct {
    allocator: std.mem.Allocator,
    transport: Transport,
    user_agent: []const u8,
    timeout_ms: u32 = 15000,
    options: CurseForgeOptions = .{},
    request_observer: ?RequestObserver = null,

    fn authorize(self: CurseForgeClient) ![]const u8 {
        if (!self.options.enabled or !self.options.terms_approved) return error.ProviderDisabled;
        const key = self.options.api_key orelse return error.ProviderDisabled;
        if (key.len == 0) return error.ProviderDisabled;
        if (!validCurseForgeKey(key)) return error.InvalidCredential;
        if (self.user_agent.len == 0 or self.user_agent.len > 256 or self.timeout_ms == 0 or self.timeout_ms > 120000) return error.InvalidTransportOptions;
        for (self.user_agent) |c| if (c < 32 or c > 126) return error.InvalidTransportOptions;
        return key;
    }
    fn fetch(self: CurseForgeClient, path: []const u8) ![]u8 {
        const key = try self.authorize();
        const url = try std.mem.concat(self.allocator, u8, &.{ curseforge_api_base, path });
        defer self.allocator.free(url);
        const request: Request = .{ .url = url, .user_agent = self.user_agent, .timeout_ms = self.timeout_ms, .credential_header = .{ .name = "x-api-key", .value = key } };
        if (!credentialScopeAllowed(request)) return error.InvalidCredentialScope;
        if (self.request_observer) |observer| try observer.before_request(observer.context);
        const response = try self.transport.get(self.transport.context, self.allocator, request);
        errdefer self.allocator.free(response.body);
        if (response.body.len > max_json_bytes) return error.ResponseTooLarge;
        if (response.status == 401 or response.status == 403) return error.InvalidApiKey;
        if (response.status == 429) return error.RateLimited;
        if (response.status >= 300 and response.status < 400) return error.RedirectRejected;
        if (response.status != 200) return error.HttpFailure;
        return response.body;
    }
    pub fn search(self: CurseForgeClient, query: []const u8, kind: []const u8, filter: Compatibility, offset: u32, limit: u16) !Owned(Catalog) {
        _ = try self.authorize();
        if (limit == 0 or limit > 50 or offset > 10000 - @as(u32, limit) or query.len > 512 or !std.unicode.utf8ValidateSlice(query)) return error.InvalidQuery;
        const class = try curseForgeClass(kind);
        _ = try token(filter.minecraft_version);
        const q = try encode(self.allocator, query);
        defer self.allocator.free(q);
        const path = try std.fmt.allocPrint(self.allocator, "/mods/search?gameId=432&classId={d}&gameVersion={s}&modLoaderType={d}&searchFilter={s}&index={d}&pageSize={d}", .{ class, filter.minecraft_version, curseForgeLoader(filter.loader), q, offset, limit });
        defer self.allocator.free(path);
        const bytes = try self.fetch(path);
        defer self.allocator.free(bytes);
        const parsed = try Json.parse(self.allocator, bytes);
        defer parsed.deinit();
        const items = try Json.array(try Json.field(parsed.value, "data"));
        _ = try curseForgePagination(parsed.value, items.len, offset, limit);
        for (items) |item| try curseForgeProjectMetadata(item, class);
        return parseCurseForgeCatalog(self.allocator, bytes, false);
    }
    pub fn project(self: CurseForgeClient, id: []const u8) !Owned(Catalog) {
        return self.projectMode(id, null);
    }
    fn projectMode(self: CurseForgeClient, id: []const u8, expected_class: ?u32) !Owned(Catalog) {
        _ = try self.authorize();
        try curseForgeId(id);
        const path = try std.fmt.allocPrint(self.allocator, "/mods/{s}", .{id});
        defer self.allocator.free(path);
        const bytes = try self.fetch(path);
        defer self.allocator.free(bytes);
        const parsed = try Json.parse(self.allocator, bytes);
        defer parsed.deinit();
        try curseForgeProjectMetadata(try Json.field(parsed.value, "data"), expected_class);
        var result = try parseCurseForgeCatalog(self.allocator, bytes, true);
        errdefer result.deinit();
        if (result.value.projects.len != 1 or !std.mem.eql(u8, result.value.projects[0].id, id)) return error.ProjectMismatch;
        return result;
    }
    fn validateProject(project_value: Project) !void {
        if (project_value.provider != .curseforge or !officialCurseForgePage(project_value.official_page)) return error.InvalidProject;
        try curseForgeId(project_value.id);
    }
    pub fn manualVersions(self: CurseForgeClient, project_value: Project, filter: Compatibility) !Owned(VersionSet) {
        return self.versionsMode(project_value, filter, false, false);
    }
    pub fn versions(self: CurseForgeClient, project_value: Project, filter: Compatibility) !Owned(VersionSet) {
        return self.versionsMode(project_value, filter, true, false);
    }
    pub fn manualModpackCandidates(self: CurseForgeClient, project_value: Project, minecraft_version: []const u8) !Owned(VersionSet) {
        try validateModpackProject(project_value);
        _ = try token(minecraft_version);
        var fresh = try self.projectMode(project_value.id, 4471);
        defer fresh.deinit();
        if (!std.mem.eql(u8, fresh.value.projects[0].official_page, project_value.official_page)) return error.ProjectMismatch;
        return self.versionsMode(fresh.value.projects[0], .{ .minecraft_version = minecraft_version, .loader = .vanilla }, false, true);
    }
    pub fn authorizedModpackCandidates(self: CurseForgeClient, project_id: []const u8, minecraft_version: []const u8, policy: RemotePolicy) !Owned(VersionSet) {
        if (!policy.enabled) return error.ProviderDisabled;
        _ = try token(minecraft_version);
        var fresh = try self.projectMode(project_id, 4471);
        defer fresh.deinit();
        var result = try self.versionsMode(fresh.value.projects[0], .{ .minecraft_version = minecraft_version, .loader = .vanilla }, true, true);
        errdefer result.deinit();
        try authorizeFiles(&result, fresh.value.projects[0], policy);
        return result;
    }
    fn validateModpackProject(project_value: Project) !void {
        try validateProject(project_value);
        const uri = try std.Uri.parse(project_value.official_page);
        if (!std.mem.startsWith(u8, uri.path.percent_encoded, "/minecraft/modpacks/")) return error.ProjectTypeMismatch;
    }
    fn versionsMode(self: CurseForgeClient, project_value: Project, filter: Compatibility, allow_remote: bool, modpack_candidates: bool) !Owned(VersionSet) {
        _ = try self.authorize();
        try validateProject(project_value);
        _ = try token(filter.minecraft_version);
        if (modpack_candidates) try validateModpackProject(project_value);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const aa = arena.allocator();
        var versions_list: std.ArrayList(Version) = .empty;
        var index: u32 = 0;
        var expected_total: ?u64 = null;
        var total_bytes: usize = 0;
        while (true) {
            const path = if (modpack_candidates)
                try std.fmt.allocPrint(self.allocator, "/mods/{s}/files?gameVersion={s}&index={d}&pageSize=50", .{ project_value.id, filter.minecraft_version, index })
            else
                try std.fmt.allocPrint(self.allocator, "/mods/{s}/files?gameVersion={s}&modLoaderType={d}&index={d}&pageSize=50", .{ project_value.id, filter.minecraft_version, curseForgeLoader(filter.loader), index });
            defer self.allocator.free(path);
            const bytes = try self.fetch(path);
            defer self.allocator.free(bytes);
            total_bytes += bytes.len;
            if (total_bytes > max_json_bytes) return error.ResponseTooLarge;
            const parsed = try Json.parse(aa, bytes);
            const items = try Json.array(try Json.field(parsed.value, "data"));
            const total = try curseForgePagination(parsed.value, items.len, index, 50);
            if (total > max_items) return error.TooManyItems;
            if (expected_total) |expected| if (total != expected) return error.InvalidPagination;
            expected_total = total;
            for (items) |item| {
                if (try Json.number(item, "gameId") != 432) return error.GameMismatch;
                const version_value = try curseforgeVersion(aa, item, project_value, allow_remote);
                const accepted = if (modpack_candidates) contains(version_value.minecraft_versions, filter.minecraft_version) else compatible(version_value, filter);
                if (accepted) try versions_list.append(aa, version_value);
            }
            index += @intCast(items.len);
            if (index >= total) break;
            if (items.len == 0) return error.InvalidPagination;
        }
        try uniqueVersions(versions_list.items);
        return .{ .arena = arena, .value = .{ .versions = try versions_list.toOwnedSlice(aa) } };
    }
    pub fn manualVersion(self: CurseForgeClient, project_value: Project, id: []const u8, filter: ?Compatibility) !Owned(VersionSet) {
        return self.versionMode(project_value, id, filter, false);
    }
    pub fn version(self: CurseForgeClient, project_value: Project, id: []const u8, filter: ?Compatibility) !Owned(VersionSet) {
        return self.versionMode(project_value, id, filter, true);
    }
    fn versionMode(self: CurseForgeClient, project_value: Project, id: []const u8, filter: ?Compatibility, allow_remote: bool) !Owned(VersionSet) {
        _ = try self.authorize();
        try validateProject(project_value);
        try curseForgeId(id);
        if (filter) |f| _ = try token(f.minecraft_version);
        const path = try std.fmt.allocPrint(self.allocator, "/mods/{s}/files/{s}", .{ project_value.id, id });
        defer self.allocator.free(path);
        const bytes = try self.fetch(path);
        defer self.allocator.free(bytes);
        const parsed = try Json.parse(self.allocator, bytes);
        defer parsed.deinit();
        if (try Json.number(try Json.field(parsed.value, "data"), "gameId") != 432) return error.GameMismatch;
        var result = try parseCurseForgeVersionsMode(self.allocator, bytes, true, project_value, null, allow_remote);
        errdefer result.deinit();
        if (result.value.versions.len != 1 or !std.mem.eql(u8, result.value.versions[0].id, id)) return error.VersionMismatch;
        if (filter) |f| if (!compatible(result.value.versions[0], f)) return error.IncompatibleVersion;
        return result;
    }
    pub fn authorizedVersions(self: CurseForgeClient, project_id: []const u8, filter: Compatibility, policy: RemotePolicy) !Owned(VersionSet) {
        if (!policy.enabled) return error.ProviderDisabled;
        var fresh = try self.project(project_id);
        defer fresh.deinit();
        var result = try self.versions(fresh.value.projects[0], filter);
        errdefer result.deinit();
        try authorizeFiles(&result, fresh.value.projects[0], policy);
        return result;
    }
    pub fn authorizedVersion(self: CurseForgeClient, project_id: []const u8, file_id: []const u8, filter: ?Compatibility, policy: RemotePolicy) !Owned(VersionSet) {
        if (!policy.enabled) return error.ProviderDisabled;
        try curseForgeId(file_id);
        var fresh = try self.project(project_id);
        defer fresh.deinit();
        var result = try self.version(fresh.value.projects[0], file_id, filter);
        errdefer result.deinit();
        try authorizeFiles(&result, fresh.value.projects[0], policy);
        return result;
    }
};
