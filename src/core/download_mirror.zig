//! Download mirror policy and URL rewriting for Minecraft and mod loaders.
//!
//! Callers always validate, persist, and key caches by canonical official URLs.
//! Transports rewrite only the wire URL when a mirror is enabled and fall back
//! to the canonical official URL on transport, HTTP, redirect, or integrity errors.
//! Authentication, Xbox/Minecraft services, textures, and credentialed requests
//! are never rewritten.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Mode = enum {
    official,
    bmclapi,
};

pub const bmclapi_origin = "https://bmclapi2.bangbang93.com";

const Rule = struct {
    from: []const u8,
    to: []const u8,
};

const bmclapi_rules = [_]Rule{
    // Mojang metadata & game binaries
    .{ .from = "https://piston-meta.mojang.com/", .to = bmclapi_origin ++ "/" },
    .{ .from = "https://piston-data.mojang.com/", .to = bmclapi_origin ++ "/" },
    .{ .from = "https://launchermeta.mojang.com/", .to = bmclapi_origin ++ "/" },
    .{ .from = "https://launcher.mojang.com/", .to = bmclapi_origin ++ "/" },
    // Minecraft assets & libraries
    .{ .from = "https://resources.download.minecraft.net/", .to = bmclapi_origin ++ "/assets/" },
    .{ .from = "https://libraries.minecraft.net/", .to = bmclapi_origin ++ "/maven/" },
    // Fabric
    .{ .from = "https://meta.fabricmc.net/", .to = bmclapi_origin ++ "/fabric-meta/" },
    .{ .from = "https://maven.fabricmc.net/", .to = bmclapi_origin ++ "/maven/" },
    // Quilt
    .{ .from = "https://meta.quiltmc.org/", .to = bmclapi_origin ++ "/quilt-meta/" },
    .{ .from = "https://maven.quiltmc.org/repository/release/", .to = bmclapi_origin ++ "/maven/" },
    // Forge & NeoForge Maven artifacts (version index JSON schemas differ on BMCLAPI, so keep those official)
    .{ .from = "https://files.minecraftforge.net/maven/", .to = bmclapi_origin ++ "/maven/" },
    .{ .from = "https://maven.minecraftforge.net/", .to = bmclapi_origin ++ "/maven/" },
    .{ .from = "https://maven.neoforged.net/releases/", .to = bmclapi_origin ++ "/maven/" },
};

var default_mode: std.atomic.Value(u8) = .init(@intFromEnum(Mode.official));

pub fn setDefault(mode: Mode) void {
    default_mode.store(@intFromEnum(mode), .release);
}

pub fn getDefault() Mode {
    return @enumFromInt(default_mode.load(.acquire));
}

pub fn resolveMode(override: ?Mode) Mode {
    return override orelse getDefault();
}

/// Returns a null-terminated mirrored URL when `mode` has a mapping for `url`,
/// or `null` when the request should go directly to the canonical URL.
pub fn rewriteSentinel(a: Allocator, mode: Mode, url: []const u8) Allocator.Error!?[:0]u8 {
    switch (mode) {
        .official => return null,
        .bmclapi => {
            for (bmclapi_rules) |rule| {
                if (!std.mem.startsWith(u8, url, rule.from)) continue;
                const suffix = url[rule.from.len..];
                if (suffix.len == 0) return null;
                for (suffix) |byte| {
                    if (byte < 32 or byte == 127 or byte == '\\') return null;
                }
                return try std.fmt.allocPrintSentinel(a, "{s}{s}", .{ rule.to, suffix }, 0);
            }
            return null;
        },
    }
}

test "bmclapi rewrites official minecraft and loader urls" {
    const a = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{
            .input = "https://piston-meta.mojang.com/mc/game/version_manifest_v2.json",
            .expected = "https://bmclapi2.bangbang93.com/mc/game/version_manifest_v2.json",
        },
        .{
            .input = "https://piston-data.mojang.com/v1/objects/abc/client.jar",
            .expected = "https://bmclapi2.bangbang93.com/v1/objects/abc/client.jar",
        },
        .{
            .input = "https://launchermeta.mojang.com/v1/packages/abc/1.20.json",
            .expected = "https://bmclapi2.bangbang93.com/v1/packages/abc/1.20.json",
        },
        .{
            .input = "https://launcher.mojang.com/v1/objects/abc/client.jar",
            .expected = "https://bmclapi2.bangbang93.com/v1/objects/abc/client.jar",
        },
        .{
            .input = "https://resources.download.minecraft.net/ab/abcdef0123",
            .expected = "https://bmclapi2.bangbang93.com/assets/ab/abcdef0123",
        },
        .{
            .input = "https://libraries.minecraft.net/com/mojang/brigadier/1.0/brigadier-1.0.jar",
            .expected = "https://bmclapi2.bangbang93.com/maven/com/mojang/brigadier/1.0/brigadier-1.0.jar",
        },
        .{
            .input = "https://meta.fabricmc.net/v2/versions/loader/1.21.1",
            .expected = "https://bmclapi2.bangbang93.com/fabric-meta/v2/versions/loader/1.21.1",
        },
        .{
            .input = "https://maven.fabricmc.net/net/fabricmc/fabric-loader/0.16.0/fabric-loader-0.16.0.jar",
            .expected = "https://bmclapi2.bangbang93.com/maven/net/fabricmc/fabric-loader/0.16.0/fabric-loader-0.16.0.jar",
        },
        .{
            .input = "https://meta.quiltmc.org/v3/versions/loader/1.20.1",
            .expected = "https://bmclapi2.bangbang93.com/quilt-meta/v3/versions/loader/1.20.1",
        },
        .{
            .input = "https://maven.quiltmc.org/repository/release/org/quiltmc/quilt-loader/0.26.0/quilt-loader-0.26.0.jar",
            .expected = "https://bmclapi2.bangbang93.com/maven/org/quiltmc/quilt-loader/0.26.0/quilt-loader-0.26.0.jar",
        },
        .{
            .input = "https://maven.minecraftforge.net/net/minecraftforge/forge/1.20.1-47.2.0/forge-1.20.1-47.2.0-installer.jar",
            .expected = "https://bmclapi2.bangbang93.com/maven/net/minecraftforge/forge/1.20.1-47.2.0/forge-1.20.1-47.2.0-installer.jar",
        },
        .{
            .input = "https://files.minecraftforge.net/maven/net/minecraftforge/forge/1.12.2-14.23.5.2860/forge-1.12.2-14.23.5.2860.jar",
            .expected = "https://bmclapi2.bangbang93.com/maven/net/minecraftforge/forge/1.12.2-14.23.5.2860/forge-1.12.2-14.23.5.2860.jar",
        },
        .{
            .input = "https://maven.neoforged.net/releases/net/neoforged/neoforge/21.1.1/neoforge-21.1.1-installer.jar",
            .expected = "https://bmclapi2.bangbang93.com/maven/net/neoforged/neoforge/21.1.1/neoforge-21.1.1-installer.jar",
        },
    };
    for (cases) |case| {
        const rewritten = (try rewriteSentinel(a, .bmclapi, case.input)) orelse return error.ExpectedRewrite;
        defer a.free(rewritten);
        try std.testing.expectEqualStrings(case.expected, rewritten);
        try std.testing.expectEqual(@as(?[:0]u8, null), try rewriteSentinel(a, .official, case.input));
    }
}

test "bmclapi never rewrites auth textures mods or incompatible index urls" {
    const a = std.testing.allocator;
    const untouched = [_][]const u8{
        "https://login.microsoftonline.com/consumers/oauth2/v2.0/token",
        "https://user.auth.xboxlive.com/user/authenticate",
        "https://xsts.auth.xboxlive.com/xsts/authorize",
        "https://api.minecraftservices.com/authentication/login_with_xbox",
        "https://sessionserver.mojang.com/session/minecraft/profile/abc",
        "https://textures.minecraft.net/texture/abc",
        "https://api.modrinth.com/v2/search",
        "https://cdn.modrinth.com/data/abc/versions/1/mod.jar",
        "https://api.curseforge.com/v1/mods/123",
        "https://edge.forgecdn.net/files/1234/56/mod.jar",
        "https://files.minecraftforge.net/net/minecraftforge/forge/maven-metadata.json",
        "https://maven.neoforged.net/api/maven/versions/releases/net/neoforged/neoforge",
        "http://piston-meta.mojang.com/mc/game/version_manifest_v2.json",
        "https://piston-meta.mojang.com/",
        "https://piston-meta.mojang.com/bad\\path",
    };
    for (untouched) |url| {
        try std.testing.expectEqual(@as(?[:0]u8, null), try rewriteSentinel(a, .bmclapi, url));
    }
}

test "default mode updates atomically and respects explicit override" {
    const previous = getDefault();
    defer setDefault(previous);
    setDefault(.official);
    try std.testing.expectEqual(Mode.official, getDefault());
    try std.testing.expectEqual(Mode.bmclapi, resolveMode(.bmclapi));
    setDefault(.bmclapi);
    try std.testing.expectEqual(Mode.bmclapi, getDefault());
    try std.testing.expectEqual(Mode.official, resolveMode(.official));
}
