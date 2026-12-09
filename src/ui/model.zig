const std = @import("std");

pub const Panel = enum { home, players, versions, world_picker, more, java, servers, logs, instances, worlds, mods, favorites, game_options };
pub const Category = enum { game, settings, theme };

pub const GameName = struct {
    bytes: [256]u8 = undefined,
    len: usize = 0,

    pub fn get(self: *const GameName) []const u8 {
        return self.bytes[0..self.len];
    }
    pub fn set(self: *GameName, name: []const u8) bool {
        if (name.len == 0 or name.len > self.bytes.len or std.mem.indexOfAny(u8, name, "/\\") != null or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
        @memcpy(self.bytes[0..name.len], name);
        self.len = name.len;
        return true;
    }
};

pub const Msg = union(enum) {
    open_players,
    open_versions,
    open_world_picker,
    open_more,
    open_java,
    open_servers,
    open_logs,
    open_instances,
    open_worlds,
    open_mods,
    open_favorites,
    open_game_options,
    select_category: Category,
    use_game: []const u8,
    select_instance: []const u8,
    select_server: []const u8,
    select_world: ?[]const u8,
    back,
    start,
};

pub const Model = struct {
    labels: @import("labels.zig").Labels = .{},
    panel: Panel = .home,
    history: [8]Panel = @splat(.home),
    history_len: usize = 0,
    sidebar_width: f32 = @import("style.zig").layout.sidebar_width,
    instance_sidebar_width: f32 = @import("style.zig").layout.sidebar_width,
    instance_leave: ?Msg = null,
    category: Category = .game,
    game_instances_expanded: bool = true,
    game_servers_expanded: bool = true,
    mods_instance: GameName = .{},
    active_game: GameName = .{},
    library_error: ?anyerror = null,
    launch_error: ?anyerror = null,

    pub fn push(model: *Model, next: Panel) void {
        if (model.panel == next) return;
        switch (next) {
            .home, .players, .versions, .world_picker, .more => {
                model.history_len = 0;
                model.panel = next;
            },
            else => {
                if (model.history_len < model.history.len) {
                    model.history[model.history_len] = model.panel;
                    model.history_len += 1;
                } else {
                    std.mem.copyForwards(Panel, model.history[0 .. model.history.len - 1], model.history[1..]);
                    model.history[model.history.len - 1] = model.panel;
                }
                model.panel = next;
            },
        }
    }

    pub fn pop(model: *Model) void {
        if (model.history_len > 0) {
            model.history_len -= 1;
            model.panel = model.history[model.history_len];
        } else {
            model.panel = .home;
        }
    }

    pub fn parentPanel(model: *const Model) Panel {
        return if (model.history_len > 0) model.history[model.history_len - 1] else .home;
    }

    pub fn parentLabel(model: *const Model) []const u8 {
        return switch (model.parentPanel()) {
            .home => model.labels.home,
            .more => "返回更多",
            .players => "返回选择玩家",
            .versions => "返回选择游戏",
            .world_picker => "返回选择存档",
            .instances => "返回实例管理",
            .java => "返回 Java 管理",
            .servers => "返回服务器",
            .logs => "返回游戏日志",
            .worlds => "返回存档",
            .mods => "返回资源管理",
            .favorites => "返回收藏",
            .game_options => "返回游戏设置",
        };
    }

    pub fn parentMessage(_: *const Model) Msg {
        return .back;
    }

    pub fn isHome(model: *const Model) bool {
        return model.panel == .home;
    }
    pub fn isPlayers(model: *const Model) bool {
        return model.panel == .players;
    }
    pub fn isVersions(model: *const Model) bool {
        return model.panel == .versions;
    }
    pub fn isWorldPicker(model: *const Model) bool {
        return model.panel == .world_picker;
    }
    pub fn isMore(model: *const Model) bool {
        return model.panel == .more;
    }
};

/// Pure UI navigation transitions; no I/O.
pub fn transition(model: *Model, msg: Msg) void {
    switch (msg) {
        .open_players => model.push(.players),
        .open_versions => model.push(.versions),
        .open_world_picker => model.push(.world_picker),
        .open_more => model.push(.more),
        .open_instances => model.push(.instances),
        .open_java => model.push(.java),
        .open_servers => model.push(.servers),
        .open_mods => model.push(.mods),
        .open_worlds => model.push(.worlds),
        .open_logs => model.push(.logs),
        .open_favorites => model.push(.favorites),
        .open_game_options => model.push(.game_options),
        .select_category => |category| {
            if (model.panel == .more) model.category = category;
        },
        .use_game => |name| {
            if (model.panel == .versions and model.active_game.set(name)) {
                model.push(.home);
            }
        },
        .back => model.pop(),
        .select_instance, .select_server, .select_world, .start => {},
    }
}

test "top-level panels return to home and subpages pop through the navigation stack" {
    var model: Model = .{};
    transition(&model, .open_players);
    try std.testing.expect(model.isPlayers());
    transition(&model, .open_versions);
    try std.testing.expect(model.isVersions());
    transition(&model, .open_world_picker);
    try std.testing.expect(model.isWorldPicker());
    transition(&model, .back);
    try std.testing.expect(model.isHome());

    transition(&model, .open_more);
    transition(&model, .open_instances);
    try std.testing.expectEqual(Panel.instances, model.panel);
    try std.testing.expectEqual(Panel.more, model.parentPanel());
    transition(&model, .open_mods);
    try std.testing.expectEqual(Panel.mods, model.panel);
    try std.testing.expectEqual(Panel.instances, model.parentPanel());
    transition(&model, .back);
    try std.testing.expectEqual(Panel.instances, model.panel);
    transition(&model, .back);
    try std.testing.expectEqual(Panel.more, model.panel);
    transition(&model, .back);
    try std.testing.expect(model.isHome());
}

test "repeated opens of the same panel do not duplicate stack entries" {
    var model: Model = .{};
    transition(&model, .open_more);
    transition(&model, .open_instances);
    transition(&model, .open_instances);
    try std.testing.expectEqual(@as(usize, 1), model.history_len);
    transition(&model, .back);
    try std.testing.expectEqual(Panel.more, model.panel);
}

test "game name owns validated path component" {
    var value: GameName = .{};
    var name = "1.21".*;
    try std.testing.expect(value.set(&name));
    name[0] = '9';
    try std.testing.expectEqualStrings("1.21", value.get());
    try std.testing.expect(!value.set("../escape"));
    try std.testing.expectEqualStrings("1.21", value.get());
}

test "use_game only updates active_game from the versions panel" {
    var model: Model = .{};
    transition(&model, .open_versions);
    transition(&model, .{ .use_game = "1.21.1" });
    try std.testing.expect(model.isHome());
    try std.testing.expectEqualStrings("1.21.1", model.active_game.get());
    transition(&model, .open_more);
    transition(&model, .{ .use_game = "wrong panel" });
    try std.testing.expectEqualStrings("1.21.1", model.active_game.get());
}
