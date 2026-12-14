//! Public Minecraft avatar resolution; no authentication or rendering dependencies.
//! Name lookup: https://minecraft.wiki/w/Mojang_API#Username_to_UUID
const std = @import("std");
const Allocator = std.mem.Allocator;
const Cancellation = std.atomic.Value(bool);

pub const Response = struct {
    status: u16,
    /// Owned by the allocator passed to Transport.get; resolver frees it.
    body: []u8,
};

pub const Transport = struct {
    ctx: *anyopaque,
    /// Must disable redirects, verify HTTPS certificates, and bound downloads.
    /// Metadata responses are limited to 64 KiB; skin responses to 128 KiB.
    /// Resolver rechecks lengths, but cannot limit allocation inside this callback.
    get: *const fn (*anyopaque, Allocator, []const u8, *const Cancellation) anyerror!Response,
};

pub const SkinModel = enum {
    classic,
    slim,
};

pub const Result = union(enum) {
    /// Complete PNG bytes, owned by the caller. Decode/crop in the UI layer.
    skin: []u8,
    /// Online identity when the official profile has no custom skin.
    default_uuid: [32]u8,
    /// Only an explicit missing NAME lookup; caller selects its offline UUID face.
    not_found,

    pub fn deinit(self: *Result, a: Allocator) void {
        switch (self.*) {
            .skin => |bytes| a.free(bytes),
            else => {},
        }
        self.* = .not_found;
    }
};

pub const FullResult = struct {
    skin: ?[]u8 = null,
    cape: ?[]u8 = null,
    model: SkinModel = .classic,
    default_uuid: ?[32]u8 = null,
    not_found: bool = false,

    pub fn deinit(self: *FullResult, a: Allocator) void {
        if (self.skin) |b| a.free(b);
        if (self.cape) |b| a.free(b);
        self.* = .{};
    }
};

const json_limit = 64 * 1024;
const skin_limit = 128 * 1024;
const name_endpoint = "https://api.minecraftservices.com/minecraft/profile/lookup/name/";
const session_endpoint = "https://sessionserver.mojang.com/session/minecraft/profile/";
const texture_endpoint = "https://textures.minecraft.net/texture/";

/// Canonical lowercase hex. Dashed input must use exactly the UUID 8-4-4-4-12 form.
pub fn canonicalUuid(input: []const u8) ![32]u8 {
    if (input.len != 32 and input.len != 36) return error.InvalidUuid;
    var result: [32]u8 = undefined;
    var index: usize = 0;
    for (input, 0..) |char, offset| {
        if (input.len == 36 and (offset == 8 or offset == 13 or offset == 18 or offset == 23)) {
            if (char != '-') return error.InvalidUuid;
            continue;
        }
        if (!std.ascii.isHex(char)) return error.InvalidUuid;
        result[index] = std.ascii.toLower(char);
        index += 1;
    }
    return result;
}

/// Stable nine-character selection using floorMod(java.util.UUID.hashCode(), 9).
/// Bad persisted configuration uses a stable FNV-1a fallback rather than trapping.
pub fn defaultIndex(uuid: []const u8) usize {
    const canonical = canonicalUuid(uuid) catch {
        var fallback: u32 = 2166136261;
        for (uuid) |byte| fallback = (fallback ^ byte) *% 16777619;
        return @intCast(fallback % 9);
    };
    var hash: u32 = 0;
    var word: u32 = 0;
    for (canonical, 0..) |char, index| {
        word = (word << 4) | hexNibble(char);
        if (index % 8 == 7) {
            hash ^= word;
            word = 0;
        }
    }
    const signed_hash: i32 = @bitCast(hash);
    return @intCast(@mod(signed_hash, 9));
}

/// Default arm model for bundled default skins.
/// All 9 bundled default skin PNGs (steve..efe) are classic 4px wide-arm textures.
pub fn defaultModel(uuid: []const u8) SkinModel {
    _ = uuid;
    return .classic;
}

pub fn resolve(
    a: Allocator,
    transport: Transport,
    name: []const u8,
    online_uuid: ?[]const u8,
    cancel: *const Cancellation,
) !Result {
    var full = try resolveFull(a, transport, name, online_uuid, false, cancel);
    errdefer full.deinit(a);
    if (full.not_found) return .not_found;
    if (full.skin) |skin_bytes| {
        full.skin = null;
        full.deinit(a);
        return .{ .skin = skin_bytes };
    }
    if (full.default_uuid) |u| {
        full.deinit(a);
        return .{ .default_uuid = u };
    }
    return .not_found;
}

pub fn resolveFull(
    a: Allocator,
    transport: Transport,
    name: []const u8,
    online_uuid: ?[]const u8,
    include_cape: bool,
    cancel: *const Cancellation,
) !FullResult {
    try checkpoint(cancel);
    var uuid: [32]u8 = undefined;
    if (online_uuid) |online| {
        uuid = try canonicalUuid(online);
    } else {
        try validateName(name);
        var url_buffer: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buffer, "{s}{s}", .{ name_endpoint, name });
        const response = try fetch(a, transport, url, json_limit, cancel);
        defer a.free(response.body);
        if (response.status == 204 or response.status == 404) return .{ .not_found = true };
        if (response.status != 200) return error.NameLookupUnavailable;
        const parsed = try parseJson(a, response.body);
        defer parsed.deinit();
        const id = try stringField(parsed.value, "id");
        if (id.len != 32) return error.InvalidProfile;
        uuid = canonicalUuid(id) catch return error.InvalidProfile;
        const returned_name = try stringField(parsed.value, "name");
        if (!std.ascii.eqlIgnoreCase(name, returned_name)) return error.ProfileMismatch;
    }

    try checkpoint(cancel);
    var session_url_buffer: [128]u8 = undefined;
    const session_url = try std.fmt.bufPrint(&session_url_buffer, "{s}{s}", .{ session_endpoint, uuid });
    const response = try fetch(a, transport, session_url, json_limit, cancel);
    defer a.free(response.body);
    // A missing session profile is a service failure, never evidence of a missing name.
    if (response.status != 200) return error.SessionUnavailable;
    const session = try parseJson(a, response.body);
    defer session.deinit();
    try matchUuid(try stringField(session.value, "id"), uuid);
    const properties = try field(session.value, "properties");
    if (properties != .array) return error.InvalidProfile;
    var encoded: ?[]const u8 = null;
    for (properties.array.items) |property| {
        const property_name = try stringField(property, "name");
        if (std.mem.eql(u8, property_name, "textures")) {
            if (encoded != null) return error.InvalidTextures;
            encoded = try stringField(property, "value");
        }
    }
    try checkpoint(cancel);
    const base64 = encoded orelse return .{ .default_uuid = uuid, .model = defaultModel(&uuid) };
    if (base64.len == 0 or base64.len > json_limit) return error.InvalidTextures;
    const decoder = std.base64.standard.Decoder;
    const decoded_len = decoder.calcSizeForSlice(base64) catch return error.InvalidTextures;
    if (decoded_len > json_limit) return error.ResponseTooLarge;
    const decoded = try a.alloc(u8, decoded_len);
    defer a.free(decoded);
    decoder.decode(decoded, base64) catch return error.InvalidTextures;
    try checkpoint(cancel);
    const textures_profile = try parseJson(a, decoded);
    defer textures_profile.deinit();
    if (textures_profile.value != .object) return error.InvalidProfile;
    if (textures_profile.value.object.get("profileId")) |profile_id| {
        if (profile_id != .string) return error.InvalidProfile;
        try matchUuid(profile_id.string, uuid);
    }
    const textures = try field(textures_profile.value, "textures");
    if (textures != .object) return error.InvalidTextures;

    var out: FullResult = .{ .default_uuid = uuid, .model = defaultModel(&uuid) };
    errdefer out.deinit(a);

    if (textures.object.get("SKIN")) |skin| {
        const raw_url = try stringField(skin, "url");
        const texture_hash = try validateTextureUrl(raw_url);
        if (skin == .object) {
            if (skin.object.get("metadata")) |meta| {
                if (meta == .object) {
                    if (meta.object.get("model")) |m| {
                        if (m == .string and std.ascii.eqlIgnoreCase(m.string, "slim")) {
                            out.model = .slim;
                        } else {
                            out.model = .classic;
                        }
                    } else {
                        out.model = .classic;
                    }
                }
            } else {
                out.model = .classic;
            }
        }
        var skin_url_buffer: [128]u8 = undefined;
        // Even the legacy official HTTP URL is fetched only using HTTPS.
        const skin_url = try std.fmt.bufPrint(&skin_url_buffer, "{s}{s}", .{ texture_endpoint, texture_hash });
        const skin_response = try fetch(a, transport, skin_url, skin_limit, cancel);
        errdefer a.free(skin_response.body);
        if (skin_response.status != 200) return error.SkinUnavailable;
        try validateSkin(skin_response.body);
        try checkpoint(cancel);
        out.skin = skin_response.body;
    }

    if (include_cape) {
        if (textures.object.get("CAPE")) |cape| {
            if (stringField(cape, "url")) |raw_cape_url| {
                if (validateTextureUrl(raw_cape_url)) |cape_hash| {
                    var cape_url_buffer: [128]u8 = undefined;
                    if (std.fmt.bufPrint(&cape_url_buffer, "{s}{s}", .{ texture_endpoint, cape_hash })) |cape_url| {
                        if (fetch(a, transport, cape_url, skin_limit, cancel)) |cape_res| {
                            if (cape_res.status == 200) {
                                if (validateSkin(cape_res.body)) |_| {
                                    out.cape = cape_res.body;
                                } else |_| a.free(cape_res.body);
                            } else {
                                a.free(cape_res.body);
                            }
                        } else |_| {}
                    } else |_| {}
                } else |_| {}
            } else |_| {}
        }
    }

    return out;
}

fn checkpoint(cancel: *const Cancellation) !void {
    if (cancel.load(.acquire)) return error.Cancelled;
}

fn fetch(a: Allocator, transport: Transport, url: []const u8, limit: usize, cancel: *const Cancellation) !Response {
    try checkpoint(cancel);
    const response = try transport.get(transport.ctx, a, url, cancel);
    errdefer a.free(response.body);
    try checkpoint(cancel);
    if (response.body.len > limit) return error.ResponseTooLarge;
    return response;
}

fn validateName(name: []const u8) !void {
    if (name.len == 0 or name.len > 16) return error.InvalidName;
    for (name) |char| {
        if (!(std.ascii.isAlphanumeric(char) or char == '_')) return error.InvalidName;
    }
}

fn parseJson(a: Allocator, bytes: []const u8) !std.json.Parsed(std.json.Value) {
    if (bytes.len > json_limit) return error.ResponseTooLarge;
    return std.json.parseFromSlice(std.json.Value, a, bytes, .{
        .allocate = .alloc_always,
        .max_value_len = json_limit,
    }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidProfile,
    };
}

fn field(value: std.json.Value, key: []const u8) !std.json.Value {
    if (value != .object) return error.InvalidProfile;
    return value.object.get(key) orelse error.InvalidProfile;
}

fn stringField(value: std.json.Value, key: []const u8) ![]const u8 {
    const result = try field(value, key);
    if (result != .string) return error.InvalidProfile;
    return result.string;
}

fn matchUuid(input: []const u8, expected: [32]u8) !void {
    const actual = canonicalUuid(input) catch return error.InvalidProfile;
    if (!std.mem.eql(u8, &actual, &expected)) return error.ProfileMismatch;
}

fn hexNibble(char: u8) u32 {
    return if (char <= '9') @as(u32, char - '0') else @as(u32, char - 'a' + 10);
}

fn validateTextureUrl(url: []const u8) ![]const u8 {
    const https = texture_endpoint;
    const http = "http://textures.minecraft.net/texture/";
    const hash = if (std.mem.startsWith(u8, url, https)) url[https.len..] else if (std.mem.startsWith(u8, url, http)) url[http.len..] else return error.InvalidTextureUrl;
    if (hash.len != 64) return error.InvalidTextureUrl;
    for (hash) |char| {
        if (!((char >= '0' and char <= '9') or (char >= 'a' and char <= 'f'))) return error.InvalidTextureUrl;
    }
    return hash;
}

/// Shared bounded PNG container guard for downloaded and persisted skins.
/// The image decoder must still validate compressed pixel data.
pub fn validateSkin(bytes: []const u8) !void {
    if (bytes.len > skin_limit) return error.ResponseTooLarge;
    const signature = "\x89PNG\r\n\x1a\n";
    if (bytes.len < 33 or !std.mem.eql(u8, bytes[0..8], signature)) return error.InvalidPng;
    if (std.mem.readInt(u32, bytes[8..12], .big) != 13 or !std.mem.eql(u8, bytes[12..16], "IHDR")) return error.InvalidPng;
    const width = std.mem.readInt(u32, bytes[16..20], .big);
    const height = std.mem.readInt(u32, bytes[20..24], .big);
    if (width != 64 or (height != 32 and height != 64)) return error.InvalidSkinDimensions;
    // Require valid IHDR fields before exposing any compressed pixels to a decoder.
    const depth = bytes[24];
    const valid_depth = switch (bytes[25]) {
        0 => depth == 1 or depth == 2 or depth == 4 or depth == 8 or depth == 16,
        2, 4, 6 => depth == 8 or depth == 16,
        3 => depth == 1 or depth == 2 or depth == 4 or depth == 8,
        else => false,
    };
    if (!valid_depth or bytes[26] != 0 or bytes[27] != 0 or bytes[28] > 1) return error.InvalidPng;
    var offset: usize = 8;
    var first = true;
    var palette = false;
    var pixels = false;
    var pixel_bytes: usize = 0;
    var after_pixels = false;
    while (offset <= bytes.len - 12) {
        const length: usize = std.mem.readInt(u32, bytes[offset..][0..4], .big);
        if (length > bytes.len - offset - 12) return error.InvalidPng;
        const kind = bytes[offset + 4 ..][0..4];
        for (kind) |char| if (!std.ascii.isAlphabetic(char)) return error.InvalidPng;
        if (std.ascii.isLower(kind[2])) return error.InvalidPng;
        const data = bytes[offset + 8 ..][0..length];
        const crc = std.mem.readInt(u32, bytes[offset + 8 + length ..][0..4], .big);
        if (std.hash.crc.@"CRC-32/ISO-HDLC".hash(bytes[offset + 4 ..][0 .. length + 4]) != crc) return error.InvalidPng;
        if (first) {
            if (!std.mem.eql(u8, kind, "IHDR") or length != 13) return error.InvalidPng;
            first = false;
        } else if (std.mem.eql(u8, kind, "IHDR")) {
            return error.InvalidPng;
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            if (palette or pixels or length == 0 or length > 768 or length % 3 != 0 or bytes[25] == 0 or bytes[25] == 4) return error.InvalidPng;
            if (bytes[25] == 3 and length / 3 > (@as(usize, 1) << @intCast(depth))) return error.InvalidPng;
            palette = true;
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            if (after_pixels or (bytes[25] == 3 and !palette)) return error.InvalidPng;
            pixels = true;
            pixel_bytes += data.len;
        } else if (std.mem.eql(u8, kind, "IEND")) {
            if (length != 0 or !pixels or pixel_bytes == 0 or offset + 12 != bytes.len) return error.InvalidPng;
            return;
        } else {
            if (!std.ascii.isLower(kind[0])) return error.InvalidPng;
            if (pixels) after_pixels = true;
        }
        offset += length + 12;
    }
    return error.InvalidPng;
}

const TestStep = struct {
    url: []const u8,
    status: u16 = 200,
    body: []const u8 = "",
    network_failure: bool = false,
    cancel_after: bool = false,
};

const TestTransport = struct {
    steps: []const TestStep,
    calls: usize = 0,
    cancel: ?*Cancellation = null,

    fn transport(self: *TestTransport) Transport {
        return .{ .ctx = self, .get = get };
    }

    fn get(ctx: *anyopaque, a: Allocator, url: []const u8, _: *const Cancellation) anyerror!Response {
        const self: *TestTransport = @ptrCast(@alignCast(ctx));
        if (self.calls >= self.steps.len) return error.UnexpectedRequest;
        const step = self.steps[self.calls];
        self.calls += 1;
        try std.testing.expectEqualStrings(step.url, url);
        if (step.network_failure) return error.NetworkFailure;
        const body = try a.dupe(u8, step.body);
        if (step.cancel_after) self.cancel.?.store(true, .release);
        return .{ .status = step.status, .body = body };
    }
};

const test_uuid = "069a79f444e94726a5befca90e38aaf5";
const test_other_uuid = "853c80ef3c3749fdaa49938b674adae6";
const test_hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const test_name_url = name_endpoint ++ "Notch";
const test_session_url = session_endpoint ++ test_uuid;
const test_skin_url = texture_endpoint ++ test_hash;
const test_name_profile = "{\"id\":\"" ++ test_uuid ++ "\",\"name\":\"nOtCh\"}";
const test_skin_payload = "{\"profileId\":\"" ++ test_uuid ++ "\",\"textures\":{\"SKIN\":{\"url\":\"http://textures.minecraft.net/texture/" ++ test_hash ++ "\"}}}";

fn testSession(a: Allocator, uuid: []const u8, payload: []const u8) ![]u8 {
    const encoder = std.base64.standard.Encoder;
    const encoded = try a.alloc(u8, encoder.calcSize(payload.len));
    defer a.free(encoded);
    _ = encoder.encode(encoded, payload);
    return std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"properties\":[{{\"name\":\"textures\",\"value\":\"{s}\"}}]}}", .{ uuid, encoded });
}

fn testPng(width: u32, height: u32) [108]u8 {
    // Complete PNGs with real zlib streams for transparent RGBA 64x64 and 64x32.
    const square = [_]u8{ 120, 156, 237, 193, 1, 13, 0, 0, 0, 194, 160, 247, 79, 109, 14, 55, 160, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 128, 119, 3, 64, 64, 0, 1 };
    const legacy = [_]u8{ 120, 156, 237, 193, 1, 13, 0, 0, 0, 194, 160, 247, 79, 109, 15, 7, 20, 0, 0, 0, 0, 0, 0, 0, 240, 110, 32, 32, 0, 1 };
    const compressed: []const u8 = if (height == 32) &legacy else &square;
    var bytes: [108]u8 = @splat(0);
    @memcpy(bytes[0..8], "\x89PNG\r\n\x1a\n");
    var header: [13]u8 = @splat(0);
    std.mem.writeInt(u32, header[0..4], width, .big);
    std.mem.writeInt(u32, header[4..8], height, .big);
    header[8] = 8;
    header[9] = 6;
    var offset = testChunk(&bytes, 8, "IHDR", &header);
    const padding: [9]u8 = @splat(0);
    // Private ancillary padding keeps both fixture variants the same array length.
    offset = testChunk(&bytes, offset, "npAd", padding[0 .. square.len - compressed.len]);
    offset = testChunk(&bytes, offset, "IDAT", compressed);
    _ = testChunk(&bytes, offset, "IEND", "");
    return bytes;
}

fn testChunk(bytes: []u8, offset: usize, kind: []const u8, data: []const u8) usize {
    std.mem.writeInt(u32, bytes[offset..][0..4], @intCast(data.len), .big);
    @memcpy(bytes[offset + 4 ..][0..4], kind);
    @memcpy(bytes[offset + 8 ..][0..data.len], data);
    const crc = std.hash.crc.@"CRC-32/ISO-HDLC".hash(bytes[offset + 4 ..][0 .. data.len + 4]);
    std.mem.writeInt(u32, bytes[offset + 8 + data.len ..][0..4], crc, .big);
    return offset + data.len + 12;
}

test "avatar: offline existing name resolves official skin and upgrades HTTP" {
    const a = std.testing.allocator;
    const session = try testSession(a, test_uuid, test_skin_payload);
    defer a.free(session);
    const png = testPng(64, 64);
    var mock: TestTransport = .{ .steps = &.{
        .{ .url = test_name_url, .body = test_name_profile },
        .{ .url = test_session_url, .body = session },
        .{ .url = test_skin_url, .body = &png },
    } };
    var cancel = Cancellation.init(false);
    var result = try resolve(a, mock.transport(), "Notch", null, &cancel);
    defer result.deinit(a);
    try std.testing.expect(result == .skin);
    try std.testing.expectEqualSlices(u8, &png, result.skin);
    try std.testing.expectEqual(@as(usize, 3), mock.calls);
}

test "avatar: only explicit missing name statuses yield not_found" {
    for ([_]u16{ 204, 404 }) |status| {
        var mock: TestTransport = .{ .steps = &.{.{ .url = test_name_url, .status = status }} };
        var cancel = Cancellation.init(false);
        var result = try resolve(std.testing.allocator, mock.transport(), "Notch", null, &cancel);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result == .not_found);
        try std.testing.expectEqual(@as(usize, 1), mock.calls);
    }
}

test "avatar: online UUID bypasses name and missing SKIN selects online default" {
    const a = std.testing.allocator;
    const session = try testSession(a, test_uuid, "{\"profileId\":\"" ++ test_uuid ++ "\",\"textures\":{}}");
    defer a.free(session);
    var mock: TestTransport = .{ .steps = &.{.{ .url = test_session_url, .body = session }} };
    var cancel = Cancellation.init(false);
    var result = try resolve(a, mock.transport(), "ignored invalid name!", "069A79F4-44E9-4726-A5BE-FCA90E38AAF5", &cancel);
    defer result.deinit(a);
    try std.testing.expect(result == .default_uuid);
    try std.testing.expectEqualStrings(test_uuid, &result.default_uuid);
    try std.testing.expectEqual(@as(usize, 1), mock.calls);
}

