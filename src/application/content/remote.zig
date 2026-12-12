//! Remote content provider search, version fetching, dependency resolution, and pack preparation.
const std = @import("std");
const config = @import("../../core/config.zig");
const providers = @import("../../core/content_providers.zig");
const credentials = @import("../../core/credentials.zig");
const manifest = @import("../../core/content_manifest.zig");
const install = @import("../../core/content_install.zig");
const fs = @import("../../core/content_fs.zig");
const transport = @import("../../core/content_transport.zig");
const packs = @import("../../core/pack_import.zig");
const clone = @import("../../core/pack_install.zig").clone;
const cm = @import("../content_manager.zig");
const proposal_mod = @import("proposal.zig");
const A = std.mem.Allocator;
const Io = std.Io;

const Kind = cm.Kind;
const Job = cm.Job;
const Request = cm.Request;
const ResolveRequest = cm.ResolveRequest;
const readManifest = proposal_mod.readManifest;
const makeProposal = proposal_mod.makeProposal;
const observe = proposal_mod.observe;

fn beforeMetadata(context: ?*anyopaque) anyerror!void {
    const job: *Job = @ptrCast(@alignCast(context.?));
    try job.check();
    if (job.metadata_requests >= 64) return error.DependencyLimit;
    job.metadata_requests += 1;
}
pub fn remotePolicy(job: *const Job) providers.RemotePolicy {
    return .{ .enabled = job.options.allow_curseforge_remote and job.options.curseforge.enabled and job.options.curseforge.terms_approved and job.options.transport_options.allow_curseforge, .approved_download_hosts = job.options.transport_options.approved_download_hosts };
}
// Construct at a stable address; keyed metadata never shares the CDN adapter.
const CfMetadata = struct {
    job: *Job = undefined,
    vault: ?credentials.Vault = null,
    secret: ?credentials.Secret = null,
    adapter: ?transport.Adapter = null,
    fn open(self: *CfMetadata, job: *Job) !void {
        self.job = job;
        errdefer self.deinit();
        const policy = job.options.curseforge;
        const reference = policy.credential_ref orelse return error.ProviderDisabled;
        if (!policy.enabled or !policy.terms_approved or !job.options.transport_options.allow_curseforge) return error.ProviderDisabled;
        if (!credentials.validateReference(&reference)) return error.InvalidReference;
        try job.check();
        const store = job.options.fixture_credential_store orelse blk: {
            self.vault = try credentials.Vault.openDefault(job.io);
            try job.check();
            break :blk self.vault.?.store();
        };
        try job.check();
        self.secret = try store.get(std.heap.page_allocator, &reference);
        try job.check();
        self.adapter = try transport.Adapter.init(std.heap.page_allocator, job.io, job.cancelToken(), job.connections, job.options.transport_options);
    }
    fn deinit(self: *CfMetadata) void {
        if (self.secret) |*secret| secret.deinit();
        self.secret = null;
        if (self.adapter) |*adapter| adapter.deinit();
        self.adapter = null;
        if (self.vault) |*vault| vault.deinit();
        self.vault = null;
    }
    fn client(self: *CfMetadata) providers.CurseForgeClient {
        return .{ .allocator = std.heap.page_allocator, .transport = self.adapter.?.providerTransport(), .user_agent = transport.user_agent, .options = .{ .enabled = true, .terms_approved = true, .api_key = self.secret.?.bytes }, .request_observer = .{ .context = self.job, .before_request = beforeMetadata } };
    }
};
pub fn fetchCfVersions(job: *Job, project_id: []const u8, file_id: ?[]const u8, kind: Kind) ![]const providers.Version {
    var scoped: CfMetadata = .{};
    try scoped.open(job);
    defer scoped.deinit();
    const client = scoped.client();
    const filter: providers.Compatibility = .{ .minecraft_version = job.instance.minecraft_version, .loader = if (kind == .mod or kind == .modpack) job.instance.loader else .vanilla };
    const policy = remotePolicy(job);
    const exact_filter: ?providers.Compatibility = if (kind == .modpack) null else filter;
    var result = if (policy.enabled) (if (file_id) |id| try client.authorizedVersion(project_id, id, exact_filter, policy) else if (kind == .modpack) try client.authorizedModpackCandidates(project_id, job.instance.minecraft_version, policy) else try client.authorizedVersions(project_id, filter, policy)) else manual: {
        var project = try client.project(project_id);
        defer project.deinit();
        break :manual if (file_id) |id| try client.manualVersion(project.value.projects[0], id, exact_filter) else if (kind == .modpack) try client.manualModpackCandidates(project.value.projects[0], job.instance.minecraft_version) else try client.manualVersions(project.value.projects[0], filter);
    };
    defer result.deinit();
    try job.check();
    var out: std.ArrayList(providers.Version) = .empty;
    const a = job.result.arena.allocator();
    for (result.value.versions) |version| {
        if (version.provider != .curseforge or !std.mem.eql(u8, version.project_id, project_id)) return error.ProjectMismatch;
        if (file_id) |id| if (!std.mem.eql(u8, version.id, id)) return error.VersionMismatch;
        if (compatibleKind(version, job.instance, kind)) {
            try out.append(a, try clone(providers.Version, a, version));
        }
        // Leave incompatible explicit file_id results empty so dependency probing can surface a missing/incompatible candidate instead of aborting.
    }
    return try out.toOwnedSlice(a);
}
pub fn fetchProviderVersions(job: *Job, adapter: *transport.Adapter, provider: providers.Provider, project_id: []const u8, file_id: ?[]const u8, kind: Kind) ![]const providers.Version {
    if (provider == .curseforge) return fetchCfVersions(job, project_id, file_id, kind);
    if (provider != .modrinth) return error.ProviderDisabled;
    const result = try fetchVersions(job, adapter, job.instance, file_id orelse project_id, file_id != null, kind);
    for (result) |version| if (!std.mem.eql(u8, version.project_id, project_id)) return error.ProjectMismatch;
    return result;
}
fn fetchJson(job: *Job, adapter: *transport.Adapter, path: []const u8) ![]u8 {
    const a = job.result.arena.allocator();
    try beforeMetadata(job);
    const url = try std.mem.concat(a, u8, &.{ "https://api.modrinth.com/v2", path });
    defer a.free(url);
    const callback = adapter.providerTransport();
    const response = try callback.get(callback.context, a, .{ .url = url, .user_agent = transport.user_agent });
    errdefer a.free(response.body);
    if (response.body.len > providers.max_json_bytes) return error.ResponseTooLarge;
    if (response.status == 429) return error.RateLimited;
    if (response.status != 200) return error.HttpFailure;
    return response.body;
}
fn confirmedCurseForgeModpack(version: providers.Version) bool {
    if (version.provider != .curseforge or version.files.len == 0) return false;
    for (version.files) |file| {
        const page = switch (file.download) {
            .remote => if (file.authorization) |authorization| authorization.official_page else return false,
            .manual_required => |manual| page: {
                const marker = std.mem.lastIndexOf(u8, manual.official_page, "/files/") orelse return false;
                if (!std.mem.eql(u8, manual.official_page[marker + "/files/".len ..], version.id)) return false;
                break :page manual.official_page[0..marker];
            },
        };
        if (!providers.officialCurseForgePage(page) or !std.mem.startsWith(u8, page, "https://www.curseforge.com/minecraft/modpacks/")) return false;
    }
    return true;
}
pub fn compatibleKind(version: providers.Version, instance: config.Instance, kind: Kind) bool {
    if (kind == .modpack and version.provider == .curseforge) {
        if (!confirmedCurseForgeModpack(version)) return false;
        if (version.loaders.len == 0) {
            for (version.minecraft_versions) |value| if (std.mem.eql(u8, value, instance.minecraft_version)) return true;
            return false;
        }
    }
    if (kind == .mod or kind == .modpack) return providers.compatible(version, .{ .minecraft_version = instance.minecraft_version, .loader = instance.loader });
    for (version.minecraft_versions) |value| if (std.mem.eql(u8, value, instance.minecraft_version)) return true;
    return false;
}
fn fetchVersions(job: *Job, adapter: *transport.Adapter, instance: config.Instance, id: []const u8, single: bool, kind: Kind) ![]const providers.Version {
    const a = job.result.arena.allocator();
    if (!providers.validToken(id)) return error.InvalidId;
    const path = if (single) try std.fmt.allocPrint(a, "/version/{s}", .{id}) else blk: {
        const games_json = try std.json.Stringify.valueAlloc(a, .{instance.minecraft_version}, .{});
        defer a.free(games_json);
        const encoded_games = try queryEncode(a, games_json);
        defer a.free(encoded_games);
        if (kind == .mod or kind == .modpack) {
            const loaders_json = if (instance.loader == .quilt)
                try std.json.Stringify.valueAlloc(a, .{ "quilt", "fabric" }, .{})
            else
                try std.json.Stringify.valueAlloc(a, .{if (instance.loader == .vanilla) "minecraft" else @tagName(instance.loader)}, .{});
            defer a.free(loaders_json);
            const encoded_loaders = try queryEncode(a, loaders_json);
            defer a.free(encoded_loaders);
            break :blk try std.fmt.allocPrint(a, "/project/{s}/version?loaders={s}&game_versions={s}&include_changelog=false", .{ id, encoded_loaders, encoded_games });
        }
        break :blk try std.fmt.allocPrint(a, "/project/{s}/version?game_versions={s}&include_changelog=false", .{ id, encoded_games });
    };
    defer a.free(path);
    const bytes = try fetchJson(job, adapter, path);
    defer a.free(bytes);
    var parsed = try providers.parseModrinthVersions(a, bytes, single, null);
    defer parsed.deinit();
    var versions: std.ArrayList(providers.Version) = .empty;
    for (parsed.value.versions) |version| {
        if ((single and !std.mem.eql(u8, version.id, id)) or (!single and !std.mem.eql(u8, version.project_id, id))) return error.ProjectMismatch;
        if (compatibleKind(version, instance, kind)) try versions.append(a, try clone(providers.Version, a, version));
    }
    return try versions.toOwnedSlice(a);
}
fn queryChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~';
}
fn queryEncode(a: A, text: []const u8) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    try std.Uri.Component.percentEncode(&output.writer, text, queryChar);
    return try a.dupe(u8, output.written());
}
pub fn searchContent(job: *Job, adapter: *transport.Adapter, query: []const u8, kind: Kind, offset: u32) !void {
    const a = job.result.arena.allocator();
    if (job.request.search.provider == .curseforge) {
        var scoped: CfMetadata = .{};
        try scoped.open(job);
        defer scoped.deinit();
        var parsed = try scoped.client().search(query, @tagName(kind), .{ .minecraft_version = job.instance.minecraft_version, .loader = if (kind == .mod or kind == .modpack) job.instance.loader else .vanilla }, offset, 40);
        defer parsed.deinit();
        try job.check();
        job.result.catalog = try clone(providers.Catalog, a, parsed.value);
        return;
    }
    const type_facet = try std.fmt.allocPrint(a, "project_type:{s}", .{@tagName(kind)});
    const game_facet = try std.fmt.allocPrint(a, "versions:{s}", .{job.instance.minecraft_version});
    const loader_facet = try std.fmt.allocPrint(a, "categories:{s}", .{if (job.instance.loader == .vanilla) "minecraft" else @tagName(job.instance.loader)});
    const facets: []const []const []const u8 = if (kind == .mod or kind == .modpack) &.{ &.{type_facet}, &.{game_facet}, &.{loader_facet} } else &.{ &.{type_facet}, &.{game_facet} };
    const json = try std.json.Stringify.valueAlloc(a, facets, .{});
    const path = try std.fmt.allocPrint(a, "/search?query={s}&facets={s}&offset={d}&limit=40", .{ try queryEncode(a, query), try queryEncode(a, json), offset });
    const bytes = try fetchJson(job, adapter, path);
    var parsed = try providers.parseModrinthCatalog(a, bytes, true);
    defer parsed.deinit();
    job.result.catalog = try clone(providers.Catalog, a, parsed.value);
}
const max_dep_candidates_per_query: usize = 20;
const max_total_dep_candidates: usize = 512;

fn appendCandidates(a: A, versions: *std.ArrayList(providers.Version), found: []const providers.Version) !void {
    var added: usize = 0;
    for (found) |candidate| {
        if (added >= max_dep_candidates_per_query) break;
        var duplicate = false;
        for (versions.items) |other| if (candidate.provider == other.provider and std.mem.eql(u8, candidate.id, other.id)) {
            duplicate = true;
            break;
        };
        if (duplicate) continue;
        if (versions.items.len >= max_total_dep_candidates) return error.DependencyLimit;
        try versions.append(a, candidate);
        added += 1;
    }
}

fn fetchDependencyCandidates(
    job: *Job,
    adapter: *transport.Adapter,
    provider: providers.Provider,
    project_id: ?[]const u8,
    version_id: ?[]const u8,
    optional: bool,
) ![]const providers.Version {
    const result = if (provider == .modrinth and project_id == null)
        fetchVersions(job, adapter, job.instance, version_id.?, true, .mod)
    else
        fetchProviderVersions(job, adapter, provider, project_id orelse return error.MissingDependencyProject, version_id, .mod);
    return result catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => if (optional) &.{} else return err,
    };
}

fn gatherDependencies(job: *Job, adapter: *transport.Adapter, root: providers.Version, choices: []const providers.DependencyChoice) ![]const providers.Version {
    const a = job.result.arena.allocator();
    var versions: std.ArrayList(providers.Version) = .empty;
    try versions.append(a, try clone(providers.Version, a, root));
    var work: std.ArrayList(providers.VersionKey) = .empty;
    try work.append(a, .{ .provider = root.provider, .id = root.id });
    var queried: std.StringHashMapUnmanaged(void) = .empty;
    var processed: std.StringHashMapUnmanaged(void) = .empty;
    var cursor: usize = 0;
    var requests: usize = 0;
    while (cursor < work.items.len) : (cursor += 1) {
        if (work.items.len > 256) return error.DependencyLimit;
        const key = work.items[cursor];
        const version = for (versions.items) |value| {
            if (value.provider == key.provider and std.mem.eql(u8, value.id, key.id)) break value;
        } else return error.MissingDependencyVersion;
        const active_key = try std.fmt.allocPrint(a, "{s}:{s}", .{ @tagName(key.provider), key.id });
        if (processed.contains(active_key)) continue;
        try processed.put(a, active_key, {});
        for (version.dependencies, 0..) |dep, index| {
            if (dep.kind != .required and dep.kind != .optional) continue;
            if (version.provider != .modrinth and version.provider != .curseforge) return error.ProviderDisabled;
            const optional = dep.kind == .optional;
            const query_key = if (dep.version_id) |vid|
                try std.fmt.allocPrint(a, "{s}:v:{s}", .{ @tagName(version.provider), vid })
            else if (dep.project_id) |pid|
                try std.fmt.allocPrint(a, "{s}:p:{s}", .{ @tagName(version.provider), pid })
            else
                continue;
            if (!queried.contains(query_key)) {
                if (requests >= 64) return error.DependencyLimit;
                try queried.put(a, query_key, {});
                try job.check();
                const found = try fetchDependencyCandidates(job, adapter, version.provider, dep.project_id, dep.version_id, optional);
                requests += 1;
                try appendCandidates(a, &versions, found);
            }

            var include = dep.kind == .required;
            var chosen: ?[]const u8 = dep.version_id;
            for (choices) |choice| if (choice.from.provider == version.provider and std.mem.eql(u8, choice.from.id, version.id) and choice.dependency_index == index) {
                include = choice.include;
                chosen = choice.version_id orelse dep.version_id;
            };
            if (!include) continue;
            var first_match: ?providers.VersionKey = null;
            for (versions.items) |candidate| {
                if (candidate.provider != version.provider) continue;
                if (dep.project_id) |id| if (!std.mem.eql(u8, candidate.project_id, id)) continue;
                if (chosen) |id| if (!std.mem.eql(u8, candidate.id, id)) continue;
                first_match = .{ .provider = candidate.provider, .id = candidate.id };
                break;
            }
            if (first_match) |match| try work.append(a, match);
        }
    }
    return try versions.toOwnedSlice(a);
}
fn dependencyFiles(job: *Job, versions: []const providers.Version, root: providers.VersionKey, kind: Kind, choices: []const providers.DependencyChoice) ![]const manifest.InstallFile {
    const a = job.result.arena.allocator();
    const planning_versions = try clone([]const providers.Version, a, versions);
    if (kind == .resourcepack or kind == .shader) {
        for (@constCast(planning_versions)) |*version| if (version.provider == root.provider and std.mem.eql(u8, version.id, root.id)) {
            // Asset pack applicability is Minecraft-only; loader requirements apply to mod dependencies.
            version.loaders = &.{if (job.instance.loader == .vanilla) "minecraft" else @tagName(job.instance.loader)};
        };
    }
    var plan = try providers.planDependencies(a, planning_versions, &.{root}, .{ .minecraft_version = job.instance.minecraft_version, .loader = job.instance.loader }, choices);
    defer plan.deinit();
    job.result.dependency_issues = try a.dupe(providers.DependencyIssue, plan.value.issues);
    job.result.candidates = try clone([]const providers.Version, a, versions);
    var files: std.ArrayList(manifest.InstallFile) = .empty;
    for (plan.value.indices) |index| {
        const version = versions[index];
        const file = try primaryFile(version);
        const root_version = version.provider == root.provider and std.mem.eql(u8, version.id, root.id);
        const folder: []const u8 = if (!root_version or kind == .mod) "mods" else switch (kind) {
            .resourcepack => "resourcepacks",
            .shader => "shaderpacks",
            .modpack => return error.ArchiveRequired,
            .mod => unreachable,
        };
        if (version.provider == .curseforge and file.download == .remote) try providers.validateRemoteAuthorization(version.provider, version.project_id, version.id, file, remotePolicy(job));
        try files.append(a, .{ .record = .{ .path = try std.fmt.allocPrint(a, "{s}/{s}", .{ folder, file.filename }), .provider = version.provider, .project_id = version.project_id, .version_id = version.id, .hashes = file.hashes, .size = file.size, .identity_provenance = .official_file }, .download = file.download, .authorization = file.authorization });
    }
    return try files.toOwnedSlice(a);
}
pub fn prepareSelected(job: *Job, adapter: *transport.Adapter, version: providers.Version, kind: Kind, choices: []const providers.DependencyChoice) !void {
    if (!compatibleKind(version, job.instance, kind)) return error.IncompatibleVersion;
    if (kind == .modpack) return try downloadArchive(job, adapter, version);
    const previous = try readManifest(job, job.result.arena.allocator());
    const candidates = try gatherDependencies(job, adapter, version, choices);
    const root: providers.VersionKey = .{ .provider = version.provider, .id = version.id };
    const files = try dependencyFiles(job, candidates, root, kind, choices);
    try makeProposal(job, files, null, previous, &.{}, &.{}, job.result.dependency_issues.len == 0, null, kind, root, choices);
}
fn primaryFile(version: providers.Version) !providers.File {
    if (version.files.len == 0 or version.files.len > providers.max_items) return error.MissingFile;
    var chosen: ?providers.File = null;
    for (version.files) |file| {
        if (!config.validId(file.filename)) return error.UnsafePath;
        try providers.validateHashes(file.hashes);
        if (file.primary) {
            if (chosen != null) return error.MultiplePrimaryFiles;
            chosen = file;
        }
    }
    return chosen orelse version.files[0];
}
fn publishPrepared(job: *Job, prepared: *const packs.Prepared, identity: manifest.PackIdentity) !void {
    const a = job.result.arena.allocator();
    if (prepared.pack.identity.provider != identity.provider) return error.ProviderMismatch;
    var pack = try clone(manifest.PackPlan, a, prepared.pack);
    pack.identity = try clone(manifest.PackIdentity, a, identity);
    const records = try clone([]const manifest.InstallFile, a, prepared.files);
    for (@constCast(records)) |*file| {
        file.record.standalone = false;
        // Archive overrides require a verified extracted source mapping.
        if (file.record.identity_provenance == .pack_override) {
            if (file.record.role != .override or file.download != .manual_required or file.record.hashes.sha256 == null or file.record.size == null) return error.UnverifiedPackMember;
            var extracted_override = false;
            for (prepared.manual_files) |mapping| if (std.mem.eql(u8, mapping.path, file.record.path)) {
                extracted_override = true;
                break;
            };
            if (!extracted_override) return error.UnverifiedPackMember;
        }
        if (file.record.identity_provenance == .pack_archive or file.record.identity_provenance == .pack_override) {
            file.record.provider = identity.provider;
            file.record.project_id = pack.identity.project_id;
            file.record.version_id = pack.identity.version_id;
        }
    }
    pack.files = records;
    const previous = try readManifest(job, a);
    try makeProposal(job, records, pack, previous, &.{}, prepared.manual_files, pack.unresolved.len == 0, prepared.stage_absolute_path, .modpack, null, &.{});
}
pub fn prepareArchive(job: *Job, archive_path: []const u8, identity: manifest.PackIdentity) !void {
    var prepared = try packs.prepare(std.heap.page_allocator, job.io, &job.paths, job.instance, archive_path, job.cancelToken());
    defer prepared.deinit();
    errdefer prepared.cleanup(job.io) catch {};
    try publishPrepared(job, &prepared, identity);
}
pub fn prepareInspection(job: *Job, identity: manifest.PackIdentity) !void {
    const inspection = if (job.inspection) |*owned| owned else return error.MissingInspection;
    if (inspection.provider != identity.provider) return error.ProviderMismatch;
    var prepared = try packs.prepareInspected(std.heap.page_allocator, job.io, &job.paths, job.instance, inspection, job.cancelToken());
    defer prepared.deinit();
    errdefer prepared.cleanup(job.io) catch {};
    try publishPrepared(job, &prepared, identity);
}
fn downloadArchive(job: *Job, adapter: *transport.Adapter, version: providers.Version) !void {
    if (version.provider != .modrinth and version.provider != .curseforge) return error.ProviderDisabled;
    const file = try primaryFile(version);
    if (file.download != .remote) return error.ManualArchiveRequired;
    if (version.provider == .curseforge) {
        try providers.validateRemoteAuthorization(version.provider, version.project_id, version.id, file, remotePolicy(job));
    }
    const root = try fs.openAbsolute(job.io, job.paths.root);
    defer root.close(job.io);
    const vela = try fs.child(root, job.io, ".vela", true, true);
    defer vela.close(job.io);
    const staging = try fs.child(vela, job.io, "content-archives", true, true);
    defer staging.close(job.io);
    var nonce: [16]u8 = undefined;
    try Io.randomSecure(job.io, &nonce);
    const a = job.result.arena.allocator();
    const extension: []const u8 = if (version.provider == .curseforge) ".zip" else ".mrpack";
    const name = try std.fmt.allocPrint(a, "download-{s}{s}", .{ std.fmt.bytesToHex(nonce, .lower), extension });
    const absolute = try std.fs.path.join(a, &.{ job.paths.vela, "content-archives", name });
    defer staging.deleteFile(job.io, name) catch {};
    const fetcher = adapter.fetcher();
    const limit: u64 = 256 * 1024 * 1024;
    if (file.size) |size| if (size > limit) return error.ArchiveTooLarge;
    const artifact_cache = @import("../../core/artifact_cache.zig");
    try fetcher.fetchToFile(fetcher.context, job.io, .{ .url = file.download.remote, .directory = staging, .name = name, .absolute_path = absolute, .max_bytes = limit, .expected_size = file.size, .expected_sha1 = try artifact_cache.parseHex(20, file.hashes.sha1), .expected_sha256 = try artifact_cache.parseHex(32, file.hashes.sha256), .expected_sha512 = try artifact_cache.parseHex(64, file.hashes.sha512), .deadline_ns = null, .cancel = job.cancelToken() });
    const actual = (try fs.fingerprint(staging, job.io, name, job.cancelToken(), null)) orelse return error.MissingArchive;
    try actual.verify(file.hashes, file.size);
    try prepareArchive(job, absolute, .{ .provider = version.provider, .project_id = version.project_id, .version_id = version.id });
}
pub fn resolveProposal(job: *Job, adapter: *transport.Adapter, request: @FieldType(Request, "resolve")) !void {
    const a = job.result.arena.allocator();
    const previous = try readManifest(job, a);
    if (request.proposal.root == null and request.proposal.pack == null and request.proposal.files.len == 0) {
        if (request.manual_files.len != 0 or request.choices.len != 0 or request.optional.len != 0) return error.InvalidChoice;
        const desired = request.proposal.desired orelse request.proposal.plan.next_manifest;
        const observed = try observe(job, a, previous, desired);
        var plan = try manifest.buildUpdatePlan(a, previous, desired, observed, request.decisions, .{ .instance_id = job.instance.id, .instance_name = job.instance.name, .running = false });
        defer plan.deinit();
        job.result.proposal = .{ .plan = try clone(manifest.UpdatePlan, a, plan.value), .desired = try clone(manifest.Manifest, a, desired), .ready = plan.value.ready, .dependencies_ready = true };
        return;
    }
    var proposal = request.proposal;
    var files = try clone([]const manifest.InstallFile, a, proposal.files);
    var deps_ready = proposal.dependencies_ready;
    if (proposal.root) |root| {
        const version = for (request.candidates) |candidate| {
            if (candidate.provider == root.provider and std.mem.eql(u8, candidate.id, root.id)) break candidate;
        } else return error.MissingRootVersion;
        const candidates = try gatherDependencies(job, adapter, version, request.choices);
        files = try dependencyFiles(job, candidates, root, proposal.kind, request.choices);
        deps_ready = job.result.dependency_issues.len == 0;
    } else {
        job.result.candidates = try clone([]const providers.Version, a, request.candidates);
        for (@constCast(files)) |*file| for (request.optional) |choice| if (std.mem.eql(u8, choice.path, file.record.path)) {
            if (file.required and !choice.include) return error.RequiredFile;
            file.selected = choice.include;
        };
        for (request.optional, 0..) |choice, index| {
            var found = false;
            for (files) |file| if (std.mem.eql(u8, choice.path, file.record.path)) {
                found = true;
                break;
            };
            if (!found) return error.UnknownOptionalFile;
            for (request.optional[0..index]) |other| if (std.mem.eql(u8, choice.path, other.path)) return error.DuplicateChoice;
        }
    }
    if (proposal.pack) |*pack| {
        pack.files = files;
        if (pack.identity.provider == .curseforge) deps_ready = try packDependencies(job, pack.*, request.choices);
    }
    var manual: std.ArrayList(install.ManualFile) = .empty;
    for (proposal.manual_files) |mapping| {
        var replaced = false;
        for (request.manual_files) |new| if (std.mem.eql(u8, mapping.path, new.path)) {
            replaced = true;
            break;
        };
        if (!replaced) try manual.append(a, mapping);
    }
    try manual.appendSlice(a, request.manual_files);
    try makeProposal(job, files, proposal.pack, previous, request.decisions, manual.items, deps_ready, proposal.stage_path, proposal.kind, proposal.root, request.choices);
    if (!deps_ready and proposal.pack != null and proposal.pack.?.identity.provider == .curseforge and job.result.proposal.?.blocker == null) job.result.proposal.?.blocker = error.MissingPackDependency;
}
fn packDependencies(job: *Job, pack: manifest.PackPlan, choices: []const providers.DependencyChoice) !bool {
    const a = job.result.arena.allocator();
    var roots: std.ArrayList(providers.VersionKey) = .empty;
    for (pack.files) |file| {
        if (file.record.role != .content or file.selected == false or (!file.required and file.selected != true)) continue;
        const key: providers.VersionKey = .{ .provider = file.record.provider, .id = file.record.version_id };
        var found = false;
        for (job.result.candidates) |version| if (version.provider == key.provider and std.mem.eql(u8, version.id, key.id) and std.mem.eql(u8, version.project_id, file.record.project_id)) {
            found = true;
            break;
        };
        if (!found) return false;
        try roots.append(a, key);
    }
    var plan = try providers.planDependencies(a, job.result.candidates, roots.items, .{ .minecraft_version = pack.minecraft_version, .loader = pack.loader }, choices);
    defer plan.deinit();
    job.result.dependency_issues = try clone([]const providers.DependencyIssue, a, plan.value.issues);
    var ready = plan.value.ready and pack.unresolved.len == 0;
    for (plan.value.indices) |index| {
        const version = job.result.candidates[index];
        var file_included = false;
        for (pack.files) |file| if (file.record.role == .content and file.selected != false and (file.required or file.selected == true) and file.record.provider == version.provider and std.mem.eql(u8, file.record.project_id, version.project_id) and std.mem.eql(u8, file.record.version_id, version.id)) {
            file_included = true;
            break;
        };
        if (!file_included) ready = false;
    }
    return ready;
}

pub fn resolvePackReferences(job: *Job, adapter: *transport.Adapter, request: ResolveRequest) !void {
    const a = job.result.arena.allocator();
    const pack = request.proposal.pack orelse return error.NoPack;
    if (pack.identity.provider != .curseforge) return error.ProviderMismatch;
    var references: std.ArrayList(manifest.PackReference) = .empty;
    try references.appendSlice(a, pack.unresolved);
    for (pack.files) |file| if (file.record.provider == .curseforge and file.record.identity_provenance == .official_file) {
        try references.append(a, .{ .project_id = file.record.project_id, .file_id = file.record.version_id, .required = file.required, .selected = file.selected });
    };
    var candidates: std.ArrayList(providers.Version) = .empty;
    try candidates.appendSlice(a, try clone([]const providers.Version, a, request.candidates));
    var queried = std.StringHashMapUnmanaged(void){};
    var metadata_error: ?anyerror = null;
    for (references.items) |ref| {
        const key = try std.fmt.allocPrint(a, "{s}:{s}", .{ ref.project_id, ref.file_id });
        if (queried.contains(key)) continue;
        try queried.put(a, key, {});
        const found = fetchCfVersions(job, ref.project_id, ref.file_id, .mod) catch |err| switch (err) {
            error.HttpFailure => {
                metadata_error = err;
                continue;
            },
            else => return err,
        };
        if (found.len != 1) return error.UnknownVersion;
        for (found[0].files) |file| if (file.size == null) return error.MissingSize;
        var replaced = false;
        for (candidates.items) |*version| if (version.provider == .curseforge and std.mem.eql(u8, version.project_id, ref.project_id) and std.mem.eql(u8, version.id, ref.file_id)) {
            version.* = found[0];
            replaced = true;
            break;
        };
        if (!replaced) {
            if (candidates.items.len >= 128) return error.DependencyLimit;
            try candidates.append(a, found[0]);
        }
    }
    const refreshed = try clone(manifest.PackPlan, a, pack);
    const refreshed_files = @constCast(refreshed.files);
    for (refreshed_files) |*file| {
        if (file.record.provider != .curseforge or file.record.identity_provenance != .official_file) continue;
        var metadata: ?providers.File = null;
        for (candidates.items) |version| if (version.provider == .curseforge and std.mem.eql(u8, version.project_id, file.record.project_id) and std.mem.eql(u8, version.id, file.record.version_id)) {
            if (version.files.len != 1) return error.AmbiguousFiles;
            metadata = version.files[0];
            break;
        };
        const fresh = metadata orelse return error.UnknownVersion;
        if (!std.mem.eql(u8, std.fs.path.basename(file.record.path), fresh.filename) or fresh.size == null) return error.VersionMismatch;
        if (fresh.download == .remote) try providers.validateRemoteAuthorization(.curseforge, file.record.project_id, file.record.version_id, fresh, remotePolicy(job));
        file.record.hashes = try clone(providers.Hashes, a, fresh.hashes);
        file.record.size = fresh.size;
        file.download = try clone(providers.Download, a, fresh.download);
        file.authorization = try clone(?providers.RemoteAuthorization, a, fresh.authorization);
    }
    var resolved = if (job.options.allow_curseforge_remote) try manifest.resolveCurseForgePackAuthorized(a, refreshed, candidates.items, remotePolicy(job)) else try manifest.resolveCurseForgePack(a, refreshed, candidates.items);
    defer resolved.deinit();
    var next = request;
    next.proposal.pack = resolved.value;
    next.proposal.files = resolved.value.files;
    next.candidates = candidates.items;
    try job.check();
    try resolveProposal(job, adapter, next);
    if (metadata_error) |err| {
        job.result.proposal.?.ready = false;
        job.result.proposal.?.dependencies_ready = false;
        if (job.result.proposal.?.blocker == null or job.result.proposal.?.blocker.? == error.MissingPackDependency) job.result.proposal.?.blocker = err;
    }
}

test "CF modpack candidate compatibility defers only tagless confirmed archives" {
    const instance: config.Instance = .{ .id = "stable", .name = "Instance", .minecraft_version = "1.20.1" };
    const file: providers.File = .{ .filename = "pack.zip", .hashes = .{}, .download = .{ .manual_required = .{ .official_page = "https://www.curseforge.com/minecraft/modpacks/example/files/34", .reason = .missing_url } } };
    var version: providers.Version = .{ .provider = .curseforge, .project_id = "12", .id = "34", .name = "Pack", .minecraft_versions = &.{"1.20.1"}, .loaders = &.{}, .files = &.{file}, .dependencies = &.{} };
    try std.testing.expect(compatibleKind(version, instance, .modpack));
    var forge = instance;
    forge.loader = .forge;
    forge.loader_version = "47.2.0";
    try std.testing.expect(compatibleKind(version, forge, .modpack));
    try std.testing.expect(!compatibleKind(version, instance, .mod));
    version.provider = .modrinth;
    try std.testing.expect(!compatibleKind(version, instance, .modpack));
    version.provider = .curseforge;
    version.loaders = &.{"forge"};
    try std.testing.expect(!compatibleKind(version, instance, .modpack));
    try std.testing.expect(compatibleKind(version, forge, .modpack));
    version.loaders = &.{};
    version.minecraft_versions = &.{"1.19.4"};
    try std.testing.expect(!compatibleKind(version, instance, .modpack));
    version.minecraft_versions = &.{"1.20.1"};
    var nonpack = file;
    nonpack.download.manual_required.official_page = "https://www.curseforge.com/minecraft/mc-mods/example/files/34";
    version.files = &.{nonpack};
    try std.testing.expect(!compatibleKind(version, instance, .modpack));
    version.files = &.{};
    try std.testing.expect(!compatibleKind(version, instance, .modpack));
}
