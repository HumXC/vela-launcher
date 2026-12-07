const std = @import("std");
const servers = @import("servers.zig");
const config = @import("config.zig");
const a = std.testing.allocator;
const io = std.testing.io;
const valid_json = "{\"version\":{\"name\":\"1.21\",\"protocol\":767},\"players\":{\"online\":3,\"max\":20},\"description\":{\"text\":\"Hello \\u4e16\\u754c\",\"extra\":[{\"text\":\"!\"}]}}";
const endpoint: servers.Endpoint = .{ .host = "virtual.example", .port = 25565 };

fn varInt(w: *std.Io.Writer, v: u32) !void {
    var value = v;
    while (true) {
        const byte: u8 = @intCast(value & 127);
        value >>= 7;
        try w.writeByte(byte | (if (value == 0) @as(u8, 0) else 128));
        if (value == 0) return;
    }
}
fn fixtureBytes(json: []const u8, buffer: []u8) ![]const u8 {
    var body: [servers.max_json_bytes + 6]u8 = undefined;
    var b = std.Io.Writer.fixed(&body);
    try b.writeByte(0);
    try varInt(&b, @intCast(json.len));
    try b.writeAll(json);
    var w = std.Io.Writer.fixed(buffer);
    try varInt(&w, @intCast(b.end));
    try w.writeAll(b.buffered());
    try w.writeAll(&.{ 9, 1, 0, 0, 0, 0, 0, 0, 0, 0 });
    return w.buffered();
}
const Fixture = struct {
    input: []const u8,
    offset: usize = 0,
    output: [512]u8 = undefined,
    output_len: usize = 0,
    reads: usize = 0,
    cancel_at: ?usize = null,
    timeout_at: ?usize = null,
    failure: ?anyerror = null,
    fn adapter(self: *Fixture) servers.Stream {
        return .{ .context = self, .read = read, .write = write, .checkpoint = check, .now_ms = now };
    }
    fn read(ctx: *anyopaque, bytes: []u8) anyerror!usize {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        if (self.failure) |failure| return failure;
        self.reads += 1;
        const n = @min(@min(bytes.len, self.input.len - self.offset), 3);
        @memcpy(bytes[0..n], self.input[self.offset..][0..n]);
        self.offset += n;
        return n;
    }
    fn write(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        @memcpy(self.output[self.output_len..][0..bytes.len], bytes);
        self.output_len += bytes.len;
    }
    fn check(ctx: *anyopaque) anyerror!void {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        if (self.cancel_at) |n| if (self.reads >= n) return error.Canceled;
        if (self.timeout_at) |n| if (self.reads >= n) return error.Timeout;
    }
    fn now(_: *anyopaque) i64 {
        return 0;
    }
};

test "addresses are explicit and separate from port" {
    for ([_][]const u8{ "example.org", "localhost", "mc-1.example.org.", "127.0.0.1", "[::1]", "[2001:db8::1]" }) |host| {
        _ = try servers.validateAddress(host, 25565);
    }
    try std.testing.expectEqualStrings("::1", (try servers.validateAddress("[::1]", 123)).host);
    for ([_][]const u8{ "", "http://host", "host:25565", "::1", "[::1]:25565", "[nope]", "host/path", "host name", "bad\nname", "-host", "host-", "999.1.1.1", "127.1", "01.2.3.4", "host..name", "[fe80::1%bad]" }) |host| {
        try std.testing.expectError(error.InvalidAddress, servers.validateAddress(host, 25565));
    }
    try std.testing.expectError(error.InvalidPort, servers.validateAddress("host", 0));
}

test "server launch selects exact bound instance without modifying selection" {
    const instances = [_]config.Instance{
        .{ .id = "one", .name = "One", .minecraft_version = "1.21" },
        .{ .id = "two", .name = "Two", .minecraft_version = "1.20" },
    };
    const records = [_]config.Server{.{ .id = "s", .name = "S", .address = "[::1]", .port = 1234, .instance_id = "two" }};
    const doc: config.Document = .{ .instances = &instances, .servers = &records, .selected_instance = "one", .selected_server = "s" };
    const launch = (try servers.selectedLaunch(doc)).?;
    try std.testing.expect(launch.instance == &instances[1]);
    try std.testing.expectEqualStrings("::1", launch.address);
    try std.testing.expectEqual(@as(u16, 1234), launch.port);
    try std.testing.expectEqualStrings("one", doc.selected_instance.?);
    var record = records[0];
    record.instance_id = "Two";
    try std.testing.expectError(error.UnboundInstance, servers.selectLaunch(record, &instances));
    try std.testing.expectEqual(@as(?servers.LaunchDescriptor, null), try servers.selectedLaunch(.{}));
    try std.testing.expectError(error.UnknownServer, servers.selectedLaunch(.{ .selected_server = "missing" }));
}

test "status JSON owns UTF8 text structured MOTD and counts" {
    var status = try servers.parseStatus(a, valid_json);
    defer status.deinit();
    try std.testing.expectEqualStrings("Hello \xe4\xb8\x96\xe7\x95\x8c!", status.motd);
    try std.testing.expectEqualStrings("1.21", status.version);
    try std.testing.expectEqual(@as(i32, 767), status.protocol);
    try std.testing.expectEqual(@as(?u32, 3), status.players_online);
    try std.testing.expectEqual(@as(?u32, 20), status.players_max);
    try std.testing.expect(status.description == .object);
    const original = try a.dupe(u8, valid_json);
    var owned = try servers.parseStatus(a, original);
    defer owned.deinit();
    @memset(original, 0);
    a.free(original);
    try std.testing.expectEqualStrings("1.21", owned.version);
    var minimal = try servers.parseStatus(a, "{\"version\":{\"name\":\"x\",\"protocol\":-1}}");
    defer minimal.deinit();
    try std.testing.expectEqual(@as(?u32, null), minimal.players_online);
    try std.testing.expectEqualStrings("", minimal.motd);
}

