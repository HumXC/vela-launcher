const std = @import("std");
const dvui = @import("dvui");
const config = @import("../core/config.zig");
const instances = @import("../core/instances.zig");
const server_icon = @import("../core/server_icon.zig");
const components = @import("components.zig");
const server_manager = @import("../application/server_manager.zig");
const style = @import("style.zig");
const i18n = @import("i18n.zig");

pub const Options = struct {
    selected: bool = false,
    enabled: bool = true,
    width: f32,
    tag: []const u8,
    in_grid: bool = false,
};

const fmt = components.fmt;

const backdrop_cache_cap: usize = 32;
const backdrop_side: usize = server_icon.side;

const BackdropKey = struct {
    sha256: [32]u8,
    peak_alpha: u8,
};

const BackdropEntry = struct {
    used: bool = false,
    key: BackdropKey = .{ .sha256 = @splat(0), .peak_alpha = 0 },
    pixels: [backdrop_side * backdrop_side]dvui.Color.PMA align(16) = undefined,
    last_use: u64 = 0,

    fn source(self: *BackdropEntry) dvui.ImageSource {
        return .{
            .pixelsPMA = .{
                .rgba = &self.pixels,
                .width = backdrop_side,
                .height = backdrop_side,
                .interpolation = .linear,
            },
        };
    }
};

var backdrop_cache: [backdrop_cache_cap]BackdropEntry = @splat(.{});
var backdrop_clock: u64 = 0;

fn backdropSource(icon: *const server_icon.Icon, dark: bool) dvui.ImageSource {
    const peak_alpha: u8 = if (dark) 115 else 92; // ~0.45 in dark mode, ~0.36 in light mode
    const key: BackdropKey = .{ .sha256 = icon.sha256, .peak_alpha = peak_alpha };

    backdrop_clock +%= 1;
    var target_idx: usize = 0;
    var oldest_use: u64 = std.math.maxInt(u64);
    for (&backdrop_cache, 0..) |*entry, i| {
        if (entry.used and std.meta.eql(entry.key, key)) {
            entry.last_use = backdrop_clock;
            return entry.source();
        }
        if (!entry.used) {
            target_idx = i;
            break;
        }
        if (entry.last_use < oldest_use) {
            oldest_use = entry.last_use;
            target_idx = i;
        }
    }

    const slot = &backdrop_cache[target_idx];
    if (slot.used) {
        dvui.textureInvalidateCache(slot.source().hash());
    }
    slot.used = true;
    slot.key = key;
    slot.last_use = backdrop_clock;

    const peak_f = @as(f32, @floatFromInt(peak_alpha)) / 255.0;
    const denom: f32 = @floatFromInt(backdrop_side - 1);
    for (0..backdrop_side) |x| {
        const fade: f32 = if (x + 1 == backdrop_side) 0.0 else blk: {
            const t = @as(f32, @floatFromInt(x)) / denom;
            break :blk 1.0 - t * t * (3.0 - 2.0 * t);
        };
        const scale = peak_f * fade;
        for (0..backdrop_side) |y| {
            const idx = y * backdrop_side + x;
            const px = icon.pixels[idx];
            const alpha: u8 = @intFromFloat(@round(@as(f32, @floatFromInt(px.a)) * scale));
            const a16: u16 = alpha;
            slot.pixels[idx] = .{
                .r = @intCast((@as(u16, px.r) * a16 + 127) / 255),
                .g = @intCast((@as(u16, px.g) * a16 + 127) / 255),
                .b = @intCast((@as(u16, px.b) * a16 + 127) / 255),
                .a = alpha,
            };
        }
    }

    return slot.source();
}

/// Shared server target presentation for Home, Choose Game and management.
pub fn draw(src: std.builtin.SourceLocation, server: config.Server, document: *const config.Document, query: server_manager.Snapshot, options: Options) bool {
    const instance = if (server.instance_id) |id| instances.findById(document, id) else null;
    var signal: components.Signal = .unknown;
    var status: []const u8 = i18n.t().servers.status_not_queried;
    var live_icon: ?*const server_icon.Icon = null;
    if (query.server) |queried| {
        if (std.mem.eql(u8, queried.id, server.id)) switch (query.state) {
            .idle => {},
            .querying => status = i18n.t().servers.status_querying,
            .canceled => status = i18n.t().servers.status_canceled,
            .offline => {
                status = i18n.t().servers.status_offline;
                signal = .offline;
            },
            .online => if (query.status) |value| {
                if (value.icon) |*icon| live_icon = icon;
                if (value.latency_ms) |latency| {
                    signal = if (latency <= 100) .good else if (latency <= 250) .fair else .poor;
                    status = if (value.players_online) |online| if (value.players_max) |maximum| fmt("{d}/{d} · {d} ms", .{ online, maximum, latency }) else fmt("{d} · {d} ms", .{ online, latency }) else i18n.fmt(i18n.t().servers.status_online_latency, .{ .latency = latency });
                } else {
                    status = if (value.players_online) |online| if (value.players_max) |maximum| i18n.fmt(i18n.t().servers.status_players_unknown_latency, .{ .online = online, .max = maximum }) else i18n.fmt(i18n.t().servers.status_online_count_unknown_latency, .{ .online = online }) else i18n.t().servers.status_online_unknown_latency;
                }
            },
        };
    }
    const backdrop: ?dvui.ImageSource = if (server.show_icon) blk: {
        const icon = live_icon orelse query.cached_icon orelse break :blk null;
        break :blk backdropSource(icon, dvui.themeGet().dark);
    } else null;
    return components.selectionCard(src, server.id, server.name, .{
        .selected = options.selected,
        .enabled = options.enabled,
        .width = options.width,
        .height = if (options.in_grid) style.cards.server_height else 0,
        .bounded_text = true,
        .auto_tooltip = false,
        .stretch = options.in_grid,
        .description = if (instance) |value| value.name else i18n.t().servers.unbound_instance,
        .backdrop_source = backdrop,
        .status = status,
        .signal = signal,
        .tag = options.tag,
        .nested = true,
    });
}
