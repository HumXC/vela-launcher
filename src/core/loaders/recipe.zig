//! Validated recipe dispatch and arena ownership for all loader providers.
const std = @import("std");
const c = @import("common.zig");
const l = @import("types.zig");
const r = @import("recipe_types.zig");
const m = c.m;
const j = c.j;

pub const Artifact = r.Artifact;
pub const Member = r.Member;
pub const Bundle = r.Bundle;
pub const Options = r.Options;
pub const Recipe = r.Recipe;
pub const JavaRequirements = r.JavaRequirements;
pub const javaRequirements = r.javaRequirements;
pub const digest = r.digest;
pub const mergeArtifact = r.mergeArtifact;

pub fn prepare(a: std.mem.Allocator, catalog: l.Catalog, selection: l.Selection, base: m.version.Version, bundle: Bundle, options: Options) !m.Owned(Recipe) {
    const entry = try catalog.validate(selection);
    if (selection.side != options.side) return error.SideMismatch;
    if (!std.mem.eql(u8, base.id, selection.base_id) or base.inherits_from != null) return error.UnresolvedVanillaBase;
    try m.version.validateId(options.instance_name);
    try c.stageRoot(options.stage_root);
    try c.trusted(bundle.source_url);
    if (!std.mem.eql(u8, entry.url, bundle.source_url)) return error.ProfileProvenanceMismatch;
    if (bundle.profile.len > 8 * 1024 * 1024) return error.MetadataTooLarge;
    const ar = try c.arena(a);
    errdefer {
        ar.deinit();
        a.destroy(ar);
    }
    const g = ar.allocator();
    const parsed = try std.json.parseFromSlice(std.json.Value, g, bundle.profile, .{ .allocate = .alloc_always, .parse_numbers = false });
    const raw = parsed.value;
    const prepared = switch (selection.kind) {
        .fabric => try @import("../fabric/recipe.zig").build(g, base, raw, bundle, options),
        .quilt => try @import("../quilt/recipe.zig").build(g, base, raw, bundle, options),
        .forge => try @import("../forge/recipe.zig").build(g, base, raw, bundle, options),
        .neoforge => try @import("../neoforge/recipe.zig").build(g, base, raw, bundle, options),
    };
    const game_java = m.version.requiredJavaMajor(prepared.version);
    const install_java = prepared.installer_java_major;
    const value: Recipe = .{
        .selection = .{ .kind = selection.kind, .base_id = try g.dupe(u8, selection.base_id), .loader_id = try g.dupe(u8, selection.loader_id), .side = selection.side },
        .instance_name = try g.dupe(u8, options.instance_name),
        .stage_root = try g.dupe(u8, options.stage_root),
        .version = prepared.version,
        .source_url = try g.dupe(u8, bundle.source_url),
        .source_sha1 = digest(bundle.profile),
        .installer_sha1 = bundle.installer_sha1,
        .artifacts = prepared.artifacts,
        .members = prepared.members,
        .processors = prepared.processors,
        .game_java_major = game_java,
        .installer_java_major = install_java,
    };
    return .{ .arena = ar, .backing = a, .value = value };
}

fn javaFixtureBase(a: std.mem.Allocator, id: []const u8, major: u64) !m.Owned(m.version.Version) {
    const bytes = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"mainClass\":\"vanilla.Main\",\"libraries\":[],\"javaVersion\":{{\"component\":\"fixture\",\"majorVersion\":{d}}},\"downloads\":{{\"client\":{{\"url\":\"https://piston-data.mojang.com/client.jar\"}}}}}}", .{ id, major });
    defer a.free(bytes);
    return m.version.parseSlice(a, bytes);
}
test "Java requirements preserve runtime and Forge floors while profile loaders need no installer JVM" {
    const a = std.testing.allocator;
    const child = "{\"id\":\"fixture-loader\",\"inheritsFrom\":\"1.20.1\",\"mainClass\":\"loader.Main\",\"libraries\":[]}";
    const modern = "{\"minecraft\":\"1.20.1\",\"json\":\"/version.json\",\"libraries\":[],\"data\":{},\"processors\":[]}";
    for ([_]u64{ 8, 17, 21 }) |major| {
        var base = try javaFixtureBase(a, "1.20.1", major);
        defer base.deinit();
        for ([_]l.Kind{ .fabric, .quilt, .forge, .neoforge }) |kind| {
            const catalogue_bytes = switch (kind) {
                .fabric, .quilt => "[{\"loader\":{\"version\":\"0.16.0\",\"stable\":true}}]",
                .forge => "{\"1.20.1\":[\"1.20.1-47.2.0\"]}",
                .neoforge => "{\"versions\":[\"1.20.1-47.2.0\"]}",
            };
            var catalogue = try @import("root.zig").parseCatalog(a, kind, "1.20.1", catalogue_bytes);
            defer catalogue.deinit();
            const entry = catalogue.value.entries[0];
            const modern_loader = kind == .forge or kind == .neoforge;
            var recipe = try prepare(a, catalogue.value, .{ .kind = kind, .base_id = "1.20.1", .loader_id = entry.id }, base.value, .{
                .source_url = entry.url,
                .profile = if (modern_loader) modern else child,
                .version_json = if (modern_loader) child else null,
                .installer_sha1 = if (modern_loader) digest("fixture installer") else null,
            }, .{ .instance_name = "JavaFloors", .stage_root = "/fixture-stage", .environment = .{ .os_name = "linux", .arch = "x86_64" } });
            defer recipe.deinit();
            const requirements = javaRequirements(recipe.value);
            try std.testing.expectEqual(major, requirements.runtime_major);
            try std.testing.expectEqual(if (modern_loader) @max(@as(u64, 8), major) else @as(u64, 0), requirements.installer_major);
            if (!modern_loader) try std.testing.expectEqual(@as(usize, 0), recipe.value.processors.len);
        }
    }
}
test "legacy inherited runtime binpatch remains supported and installer transforms fail with exact errors" {
    const a = std.testing.allocator;
    const legacy_version = "{\"id\":\"legacy-fixture\",\"inheritsFrom\":\"1.7.10\",\"jar\":\"1.7.10\",\"mainClass\":\"net.minecraft.launchwrapper.Launch\",\"libraries\":[{\"name\":\"net.minecraftforge:forge:1.7.10-10.13.4.1614-1.7.10\",\"url\":\"https://maven.minecraftforge.net/\"}]}";
    const install = "\"install\":{\"minecraft\":\"1.7.10\",\"path\":\"net.minecraftforge:forge:1.7.10-10.13.4.1614-1.7.10\",\"filePath\":\"forge-universal.jar\"}";
    const profile = try std.fmt.allocPrint(a, "{{{s},\"versionInfo\":{s}}}", .{ install, legacy_version });
    defer a.free(profile);
    var base = try javaFixtureBase(a, "1.7.10", 17);
    defer base.deinit();
    var catalogue = try @import("root.zig").parseCatalog(a, .forge, "1.7.10", "{\"1.7.10\":[\"1.7.10-10.13.4.1614-1.7.10\"]}");
    defer catalogue.deinit();
    const selection: l.Selection = .{ .kind = .forge, .base_id = "1.7.10", .loader_id = catalogue.value.entries[0].id };
    var bundle: Bundle = .{ .source_url = catalogue.value.entries[0].url, .profile = profile, .installer_sha1 = digest("fixture installer") };
    const options: Options = .{ .instance_name = "LegacyFloors", .stage_root = "/fixture-stage", .environment = .{ .os_name = "linux", .arch = "x86_64" } };
    var recipe = try prepare(a, catalogue.value, selection, base.value, bundle, options);
    defer recipe.deinit();
    try std.testing.expectEqual(@as(u64, 17), javaRequirements(recipe.value).runtime_major);
    try std.testing.expectEqual(@as(u64, 8), javaRequirements(recipe.value).installer_major);
    try std.testing.expectEqualStrings("forge-universal.jar", recipe.value.artifacts[0].member.?);
    const transformed = try std.fmt.allocPrint(a, "{{{s},\"transforms\":[{{}}],\"versionInfo\":{s}}}", .{ install, legacy_version });
    defer a.free(transformed);
    bundle.profile = transformed;
    try std.testing.expectError(error.LegacyForgeTransformsRequired, prepare(a, catalogue.value, selection, base.value, bundle, options));
    const copied = try std.fmt.allocPrint(a, "{{{s},\"versionInfo\":{{\"id\":\"legacy-copy\",\"mainClass\":\"loader.Main\",\"libraries\":[]}}}}", .{install});
    defer a.free(copied);
    bundle.profile = copied;
    try std.testing.expectError(error.MissingUniversalLibrary, prepare(a, catalogue.value, selection, base.value, bundle, options));
}

// Small public metadata excerpts from the authenticated 14.23.5.2859 installer.
const embedded_fixture_coordinate = "net.minecraftforge:forge:1.12.2-14.23.5.2859";
const embedded_fixture_path = "net/minecraftforge/forge/1.12.2-14.23.5.2859/forge-1.12.2-14.23.5.2859.jar";
const embedded_fixture_proof = ",\"sha1\":\"bfc07a510e23e5181b6a32fdcea9c9d9a1445a46\",\"size\":4466108";
const embedded_fixture_library = "{\"name\":\"net.minecraftforge:forge:1.12.2-14.23.5.2859\",\"downloads\":{\"artifact\":{\"path\":\"net/minecraftforge/forge/1.12.2-14.23.5.2859/forge-1.12.2-14.23.5.2859.jar\",\"url\":\"\",\"sha1\":\"bfc07a510e23e5181b6a32fdcea9c9d9a1445a46\",\"size\":4466108}}}";

fn embeddedFixtureLibrary(a: std.mem.Allocator, path: []const u8, proof: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{{\"name\":\"{s}\",\"downloads\":{{\"artifact\":{{\"path\":\"{s}\",\"url\":\"\"{s}}}}}}}", .{ embedded_fixture_coordinate, path, proof });
}

fn embeddedFixturePrepare(a: std.mem.Allocator, root_path: ?[]const u8, version_library: []const u8, root_library: []const u8) !m.Owned(Recipe) {
    const path_field = if (root_path) |path| try std.fmt.allocPrint(a, "\"path\":\"{s}\",", .{path}) else "";
    defer if (root_path != null) a.free(path_field);
    return embeddedFixturePrepareFields(a, path_field, version_library, root_library);
}

fn embeddedFixturePrepareFields(a: std.mem.Allocator, path_field: []const u8, version_library: []const u8, root_library: []const u8) !m.Owned(Recipe) {
    var base = try javaFixtureBase(a, "1.12.2", 8);
    defer base.deinit();
    var catalog = try @import("root.zig").parseCatalog(a, .forge, "1.12.2", "{\"1.12.2\":[\"1.12.2-14.23.5.2859\"]}");
    defer catalog.deinit();
    const profile = try std.fmt.allocPrint(a, "{{\"spec\":0,\"minecraft\":\"1.12.2\",\"json\":\"/version.json\",{s}\"libraries\":[{s}],\"data\":{{}},\"processors\":[]}}", .{ path_field, root_library });
    defer a.free(profile);
    const version = try std.fmt.allocPrint(a, "{{\"id\":\"1.12.2-forge-14.23.5.2859\",\"inheritsFrom\":\"1.12.2\",\"mainClass\":\"net.minecraft.launchwrapper.Launch\",\"libraries\":[{s}]}}", .{version_library});
    defer a.free(version);
    return prepare(a, catalog.value, .{ .kind = .forge, .base_id = "1.12.2", .loader_id = catalog.value.entries[0].id }, base.value, .{
        .source_url = catalog.value.entries[0].url,
        .profile = profile,
        .version_json = version,
        .installer_sha1 = digest("fixture installer"),
    }, .{ .instance_name = "EmbeddedForge", .stage_root = "/fixture-stage", .environment = .{ .os_name = "linux", .arch = "x86_64" } });
}

fn embeddedFixtureAllocationCheck(a: std.mem.Allocator) !void {
    // prepare owns all fields after the catalog, JSON and base are released.
    var recipe = try embeddedFixturePrepare(a, embedded_fixture_coordinate, embedded_fixture_library, embedded_fixture_library);
    defer recipe.deinit();
    try std.testing.expectEqual(@as(usize, 1), recipe.value.artifacts.len);
    const artifact = recipe.value.artifacts[0];
    try std.testing.expectEqualStrings(embedded_fixture_coordinate, artifact.coordinate);
    try std.testing.expectEqualStrings("libraries/" ++ embedded_fixture_path, artifact.path);
    try std.testing.expectEqualStrings("maven/" ++ embedded_fixture_path, artifact.member.?);
    try std.testing.expectEqualStrings("", artifact.url.?);
    try std.testing.expectEqual(@as(u64, 4466108), artifact.size.?);
    try std.testing.expectEqual(try c.sha1("bfc07a510e23e5181b6a32fdcea9c9d9a1445a46"), artifact.sha1.?);
    try std.testing.expectEqual(@as(usize, 0), recipe.value.processors.len);
}

test "authentic 1.12.2 embedded Maven metadata is owned after both library declarations merge" {
    try embeddedFixtureAllocationCheck(std.testing.allocator);
    for ([_]bool{ false, true }) |root_only| {
        var recipe = try embeddedFixturePrepare(std.testing.allocator, embedded_fixture_coordinate, if (root_only) "" else embedded_fixture_library, if (root_only) embedded_fixture_library else "");
        defer recipe.deinit();
        try std.testing.expectEqualStrings("maven/" ++ embedded_fixture_path, recipe.value.artifacts[0].member.?);
    }
}

