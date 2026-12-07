const std = @import("std");
const l = @import("../root.zig");
const c = @import("../common.zig");
const r = l.recipes;
const x = l.execution;
const a = std.testing.allocator;
const env: c.m.rules.Environment = .{ .os_name = "linux", .arch = "x86_64" };
fn base(id: []const u8) !c.m.Owned(c.m.version.Version) {
    const json = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"mainClass\":\"vanilla.Main\",\"libraries\":[],\"downloads\":{{\"client\":{{\"url\":\"https://piston-data.mojang.com/client.jar\"}}}}}}", .{id});
    defer a.free(json);
    return c.m.version.parseSlice(a, json);
}
const fabric_profile =
    \\{"id":"fabric-loader-0.16.0-1.20.1","inheritsFrom":"1.20.1","mainClass":"net.fabricmc.loader.impl.launch.knot.KnotClient","libraries":[{"name":"net.fabricmc:fabric-loader:0.16.0","url":"https://maven.fabricmc.net/"}],"arguments":{"game":["--fabric"]}}
;
fn catalog(kind: l.Kind, id: []const u8) !c.m.Owned(l.Catalog) {
    return l.parseCatalog(a, kind, id, switch (kind) {
        .fabric, .quilt => "[{\"loader\":{\"version\":\"0.16.0\",\"stable\":true}}]",
        .forge => "{\"1.7.10\":[\"1.7.10-10.13.4.1614-1.7.10\"],\"1.20.1\":[\"1.20.1-47.2.0\"]}",
        .neoforge => "{\"versions\":[\"20.2.3-beta\",\"21.0.1-beta\",\"20.4.1\"]}",
    });
}
test "catalog only official actual supported pairs and exact IDs" {
    var neo = try catalog(.neoforge, "1.20.2");
    defer neo.deinit();
    try std.testing.expectEqual(@as(usize, 1), neo.value.entries.len);
    try std.testing.expect(neo.value.find("21.0.1-beta") == null);
    try std.testing.expectError(error.UnsupportedLoaderVersion, neo.value.validate(.{ .kind = .neoforge, .base_id = "1.20.2", .loader_id = "20.4.1" }));
    var legacy = try catalog(.forge, "1.7.10");
    defer legacy.deinit();
    try std.testing.expectEqual(@as(usize, 1), legacy.value.entries.len);
    var unsupported = try catalog(.forge, "1.7.11");
    defer unsupported.deinit();
    try std.testing.expectEqual(@as(usize, 0), unsupported.value.entries.len);
    try std.testing.expectError(error.UnsafeVersionId, l.parseCatalog(a, .fabric, "../bad", "[]"));
}
test "Fabric and Quilt merge preserves vanilla and custom instance" {
    for ([_]l.Kind{ .fabric, .quilt }) |kind| {
        var cat = try catalog(kind, "1.20.1");
        defer cat.deinit();
        var vanilla = try base("1.20.1");
        defer vanilla.deinit();
        var recipe = try l.prepare(a, cat.value, .{ .kind = kind, .base_id = "1.20.1", .loader_id = "0.16.0" }, vanilla.value, .{ .source_url = cat.value.entries[0].url, .profile = fabric_profile }, .{ .instance_name = "My Custom Instance", .stage_root = "/tmp/synthetic stage", .environment = env });
        defer recipe.deinit();
        try std.testing.expectEqualStrings("My Custom Instance", recipe.value.version.id);
        try std.testing.expectEqualStrings("1.20.1", recipe.value.version.jar.?);
        try std.testing.expectEqual(@as(usize, 1), recipe.value.artifacts.len);
        try std.testing.expectEqual(@as(usize, 0), recipe.value.processors.len);
        try std.testing.expectEqualStrings("libraries/net/fabricmc/fabric-loader/0.16.0/fabric-loader-0.16.0.jar", recipe.value.artifacts[0].path);
    }
}
const old_profile =
    \\{"install":{"minecraft":"1.7.10","path":"net.minecraftforge:forge:1.7.10-10.13.4.1614-1.7.10","filePath":"forge-universal.jar"},"versionInfo":{"id":"1.7.10-Forge","inheritsFrom":"1.7.10","jar":"1.7.10","mainClass":"net.minecraft.launchwrapper.Launch","minecraftArguments":"--tweakClass cpw.mods.fml.common.launcher.FMLTweaker","libraries":[{"name":"net.minecraftforge:forge:1.7.10-10.13.4.1614-1.7.10","url":"https://maven.minecraftforge.net/"}]}}
;
test "actual old Forge inherited runtime-binpatch recipe extracts universal" {
    var cat = try catalog(.forge, "1.7.10");
    defer cat.deinit();
    var vanilla = try base("1.7.10");
    defer vanilla.deinit();
    var recipe = try l.prepare(a, cat.value, .{ .kind = .forge, .base_id = "1.7.10", .loader_id = cat.value.entries[0].id }, vanilla.value, .{ .source_url = cat.value.entries[0].url, .profile = old_profile, .installer_sha1 = r.digest("archive") }, .{ .instance_name = "Legacy", .stage_root = "/stage", .environment = env });
    defer recipe.deinit();
    try std.testing.expectEqualStrings("forge-universal.jar", recipe.value.artifacts[0].member.?);
    try std.testing.expect(recipe.value.artifacts[0].url == null);
    try std.testing.expectEqual(@as(usize, 0), recipe.value.processors.len);
    try std.testing.expectEqualStrings("1.7.10", recipe.value.version.jar.?);
}
const modern_profile =
    \\{"minecraft":"1.20.1","json":"/version.json","libraries":[{"name":"net.minecraftforge:installertools:1.0","downloads":{"artifact":{"path":"net/minecraftforge/installertools/1.0/installertools-1.0.jar","url":"https://maven.minecraftforge.net/net/minecraftforge/installertools/1.0/installertools-1.0.jar","sha1":"fb391320cf8346ac96b8bd3dce6d7d8eaccf87f2"}}}],"data":{"HASH":{"client":"'c00dbbc9dadfbe1e232e93a729dd4752fade0abf'","server":"'c00dbbc9dadfbe1e232e93a729dd4752fade0abf'"},"PATCH":{"client":"/data/client.lzma","server":"/data/server.lzma"}},"processors":[{"sides":["server"],"jar":"untrusted:never:1","classpath":[],"args":[]},{"sides":["client"],"jar":"net.minecraftforge:installertools:1.0","classpath":[],"args":["--input","{MINECRAFT_JAR}","literal with spaces;$(no shell)","{PATCH}"],"outputs":{"{ROOT}/libraries/generated.jar":"{HASH}"}}]}
;
const modern_version =
    \\{"id":"forge-modern","inheritsFrom":"1.20.1","mainClass":"cpw.mods.bootstraplauncher.BootstrapLauncher","libraries":[]}
;
fn modernRecipe() !c.m.Owned(r.Recipe) {
    var cat = try catalog(.forge, "1.20.1");
    defer cat.deinit();
    var vanilla = try base("1.20.1");
    defer vanilla.deinit();
    return l.prepare(a, cat.value, .{ .kind = .forge, .base_id = "1.20.1", .loader_id = cat.value.entries[0].id }, vanilla.value, .{ .source_url = cat.value.entries[0].url, .profile = modern_profile, .version_json = modern_version, .installer_sha1 = r.digest("archive") }, .{ .instance_name = "Modern", .stage_root = "/stage", .environment = env });
}
