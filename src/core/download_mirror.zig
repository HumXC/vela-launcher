//! Download mirror policy and URL rewriting for Minecraft, mod loaders, and content platforms.
//!
//! Callers always validate, persist, and key caches by canonical official URLs.
//! Transports rewrite only the wire URL when a mirror is enabled and fall back
//! to the canonical official URL on transport, HTTP, redirect, or integrity errors.
//! Authentication, Xbox/Minecraft services, textures, and credential headers
//! are never sent to third-party mirrors.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Mode = enum {
    official,
    bmclapi,
};

pub const ContentMode = enum {
    official,
    mcim,
};

pub const GithubMode = enum {
    official,
    ghfast,
    ghproxy,
    gh_llkk,
    hk_ghproxy,
    custom,
};

pub const bmclapi_origin = "https://bmclapi2.bangbang93.com";
pub const mcim_origin = "https://mod.mcimirror.top";
pub const ghfast_prefix = "https://ghfast.top/";
pub const ghproxy_prefix = "https://gh-proxy.com/";
pub const gh_llkk_prefix = "https://gh.llkk.cc/";
pub const hk_ghproxy_prefix = "https://hk.gh-proxy.com/";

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

const mcim_rules = [_]Rule{
    // Modrinth API & CDN
    .{ .from = "https://api.modrinth.com/", .to = mcim_origin ++ "/modrinth/" },
    .{ .from = "https://cdn.modrinth.com/", .to = mcim_origin ++ "/" },
    // CurseForge API & CDN
    .{ .from = "https://api.curseforge.com/", .to = mcim_origin ++ "/curseforge/" },
    .{ .from = "https://edge.forgecdn.net/", .to = mcim_origin ++ "/" },
    .{ .from = "https://mediafilez.forgecdn.net/", .to = mcim_origin ++ "/" },
};

var default_mode: std.atomic.Value(u8) = .init(@intFromEnum(Mode.official));
var default_content_mode: std.atomic.Value(u8) = .init(@intFromEnum(ContentMode.official));

pub fn setDefault(mode: Mode) void {
    default_mode.store(@intFromEnum(mode), .release);
}

pub fn getDefault() Mode {
    return @enumFromInt(default_mode.load(.acquire));
}

pub fn resolveMode(override: ?Mode) Mode {
    return override orelse getDefault();
}

pub fn setDefaultContent(mode: ContentMode) void {
    default_content_mode.store(@intFromEnum(mode), .release);
}

pub fn getDefaultContent() ContentMode {
    return @enumFromInt(default_content_mode.load(.acquire));
}

pub fn resolveContentMode(override: ?ContentMode) ContentMode {
    return override orelse getDefaultContent();
}

fn applyRules(a: Allocator, rules: []const Rule, url: []const u8) Allocator.Error!?[:0]u8 {
    for (rules) |rule| {
        if (!std.mem.startsWith(u8, url, rule.from)) continue;
        const suffix = url[rule.from.len..];
        if (suffix.len == 0) return null;
        for (suffix) |byte| {
            if (byte < 32 or byte == 127 or byte == '\\') return null;
        }
        return try std.fmt.allocPrintSentinel(a, "{s}{s}", .{ rule.to, suffix }, 0);
    }
    return null;
}

/// Returns a null-terminated mirrored URL when `mode` has a mapping for `url`,
/// or `null` when the request should go directly to the canonical URL.
pub fn rewriteSentinel(a: Allocator, mode: Mode, url: []const u8) Allocator.Error!?[:0]u8 {
    return switch (mode) {
        .official => null,
        .bmclapi => applyRules(a, &bmclapi_rules, url),
    };
}

/// Returns a null-terminated mirrored URL for Modrinth/CurseForge when `mode` is enabled,
/// or `null` when the request should go directly to the canonical URL.
/// Callers must strip credential headers (such as x-api-key) before sending to mirrors.
pub fn rewriteContentSentinel(a: Allocator, mode: ContentMode, url: []const u8) Allocator.Error!?[:0]u8 {
    return switch (mode) {
        .official => null,
        .mcim => applyRules(a, &mcim_rules, url),
    };
}

pub fn validCustomGithubPrefix(raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return true;
    if (trimmed.len > 512) return false;
    if (!std.mem.startsWith(u8, trimmed, "https://")) return false;
    const host_and_path = trimmed["https://".len..];
    if (host_and_path.len == 0 or host_and_path[0] == '/') return false;
    for (trimmed) |byte| {
        if (byte <= 32 or byte == 127 or byte == '\\' or byte == '?' or byte == '#') return false;
    }
    return true;
}

pub fn githubMirrorPrefix(mode: GithubMode, custom_prefix: []const u8) ?[]const u8 {
    return switch (mode) {
        .official => null,
        .ghfast => ghfast_prefix,
        .ghproxy => ghproxy_prefix,
        .gh_llkk => gh_llkk_prefix,
        .hk_ghproxy => hk_ghproxy_prefix,
        .custom => blk: {
            const trimmed = std.mem.trim(u8, custom_prefix, " \t\r\n");
            if (trimmed.len == 0 or !validCustomGithubPrefix(trimmed)) break :blk null;
            break :blk trimmed;
        },
    };
}

/// Rewrites public GitHub (`github.com` / `raw.githubusercontent.com`) URLs through
/// the configured mirror prefix, or returns `null` when direct access should be used.
pub fn rewriteGithubSentinel(a: Allocator, mode: GithubMode, custom_prefix: []const u8, url: []const u8) Allocator.Error!?[:0]u8 {
    const prefix = githubMirrorPrefix(mode, custom_prefix) orelse return null;
    if (!std.mem.startsWith(u8, url, "https://github.com/") and
        !std.mem.startsWith(u8, url, "https://raw.githubusercontent.com/")) return null;
    for (url) |byte| {
        if (byte < 32 or byte == 127 or byte == '\\') return null;
    }
    const need_slash = prefix[prefix.len - 1] != '/';
    return if (need_slash)
        try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ prefix, url }, 0)
    else
        try std.fmt.allocPrintSentinel(a, "{s}{s}", .{ prefix, url }, 0);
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

test "mcim rewrites modrinth and curseforge api and cdn urls" {
    const a = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{
            .input = "https://api.modrinth.com/v2/search?query=sodium",
            .expected = "https://mod.mcimirror.top/modrinth/v2/search?query=sodium",
        },
        .{
            .input = "https://cdn.modrinth.com/data/AANobbMI/versions/1/sodium.jar",
            .expected = "https://mod.mcimirror.top/data/AANobbMI/versions/1/sodium.jar",
        },
        .{
            .input = "https://api.curseforge.com/v1/mods/394468/files",
            .expected = "https://mod.mcimirror.top/curseforge/v1/mods/394468/files",
        },
        .{
            .input = "https://edge.forgecdn.net/files/1234/56/Example%20Mod.jar",
            .expected = "https://mod.mcimirror.top/files/1234/56/Example%20Mod.jar",
        },
        .{
            .input = "https://mediafilez.forgecdn.net/files/1234/56/Example%20Mod.jar",
            .expected = "https://mod.mcimirror.top/files/1234/56/Example%20Mod.jar",
        },
    };
    for (cases) |case| {
        const rewritten = (try rewriteContentSentinel(a, .mcim, case.input)) orelse return error.ExpectedRewrite;
        defer a.free(rewritten);
        try std.testing.expectEqualStrings(case.expected, rewritten);
        try std.testing.expectEqual(@as(?[:0]u8, null), try rewriteContentSentinel(a, .official, case.input));
    }
}

test "mcim never rewrites auth mojang loader or malformed urls" {
    const a = std.testing.allocator;
    const untouched = [_][]const u8{
        "https://login.microsoftonline.com/consumers/oauth2/v2.0/token",
        "https://piston-meta.mojang.com/mc/game/version_manifest_v2.json",
        "https://libraries.minecraft.net/com/mojang/brigadier/1.0/brigadier-1.0.jar",
        "https://meta.fabricmc.net/v2/versions/loader/1.21.1",
        "https://mod.mcimirror.top/modrinth/v2/search",
        "http://api.modrinth.com/v2/search",
        "https://api.modrinth.com/",
        "https://cdn.modrinth.com/bad\\path",
    };
    for (untouched) |url| {
        try std.testing.expectEqual(@as(?[:0]u8, null), try rewriteContentSentinel(a, .mcim, url));
    }
}

test "default mode updates atomically and respects explicit override" {
    const previous = getDefault();
    const previous_content = getDefaultContent();
    defer setDefault(previous);
    defer setDefaultContent(previous_content);
    setDefault(.official);
    try std.testing.expectEqual(Mode.official, getDefault());
    try std.testing.expectEqual(Mode.bmclapi, resolveMode(.bmclapi));
    setDefault(.bmclapi);
    try std.testing.expectEqual(Mode.bmclapi, getDefault());
    try std.testing.expectEqual(Mode.official, resolveMode(.official));
    setDefaultContent(.official);
    try std.testing.expectEqual(ContentMode.official, getDefaultContent());
    try std.testing.expectEqual(ContentMode.mcim, resolveContentMode(.mcim));
    setDefaultContent(.mcim);
    try std.testing.expectEqual(ContentMode.mcim, getDefaultContent());
    try std.testing.expectEqual(ContentMode.official, resolveContentMode(.official));
}

test "github mirror rewrites github and raw hosts and skips non-github urls" {
    const a = std.testing.allocator;
    const raw_url = "https://raw.githubusercontent.com/HumXC/vela-launcher/main/releases/index.json";
    const rel_url = "https://github.com/HumXC/vela-launcher/releases/download/v0.2.0/vela-v0.2.0-linux-x86_64.tar.gz";

    const rw1 = (try rewriteGithubSentinel(a, .ghfast, "", raw_url)) orelse return error.ExpectedRewrite;
    defer a.free(rw1);
    try std.testing.expectEqualStrings("https://ghfast.top/" ++ raw_url, rw1);

    const rw2 = (try rewriteGithubSentinel(a, .custom, "https://mirror.example.com", rel_url)) orelse return error.ExpectedRewrite;
    defer a.free(rw2);
    try std.testing.expectEqualStrings("https://mirror.example.com/" ++ rel_url, rw2);

    try std.testing.expectEqual(@as(?[:0]u8, null), try rewriteGithubSentinel(a, .official, "", raw_url));
    try std.testing.expectEqual(@as(?[:0]u8, null), try rewriteGithubSentinel(a, .ghfast, "", "https://example.com/foo"));
    try std.testing.expect(validCustomGithubPrefix("https://mirror.example.com/"));
    try std.testing.expect(!validCustomGithubPrefix("http://insecure.example.com/"));
}
