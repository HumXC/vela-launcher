const std = @import("std");
const dvui = @import("dvui");
const state = @import("model.zig");
const components = @import("components.zig");
const card_grid = @import("card_grid.zig");
const theme = @import("theme.zig");
const i18n = @import("i18n.zig");
const R = dvui.Rect;

pub const Command = union(enum) { load, cancel };

fn gap(src: std.builtin.SourceLocation, height: f32) void {
    _ = dvui.spacer(src, .{ .min_size_content = .{ .h = height } });
}

fn footer(model: *const state.Model, pending: *?state.Msg, with_back: bool) void {
    switch (components.navigationFooter(@src(), model.parentLabel(), with_back)) {
        .back => pending.* = model.parentMessage(),
        .home => pending.* = .back,
        .none => {},
    }
}

pub fn moreMenu(model: *const state.Model, pending: *?state.Msg) void {
    const nav = i18n.t().nav;
    const side = components.sidebarPanel(@src());
    defer side.deinit();
    footer(model, pending, false);
    components.title(@src(), nav.more);
    gap(@src(), theme.spacing.sidebar_header_gap);
    if (components.sidebarItem(@src(), "game", nav.game, .{ .icon = dvui.entypo.game_controller, .selected = model.category == .game })) pending.* = .{ .select_category = .game };
    if (components.sidebarItem(@src(), "settings", nav.settings, .{ .icon = dvui.entypo.cog, .selected = model.category == .settings })) pending.* = .{ .select_category = .settings };
    if (components.sidebarItem(@src(), "theme", nav.theme, .{ .icon = dvui.entypo.brush, .selected = model.category == .theme })) pending.* = .{ .select_category = .theme };
}

pub fn moreContent(model: *const state.Model, pending: *?state.Msg) void {
    const nav = i18n.t().nav;
    switch (model.category) {
        .game => {
            components.title(@src(), nav.game);
            gap(@src(), theme.spacing.page_title_gap);
            const scroll = components.scrollBody(@src());
            defer scroll.deinit();
            const entries = .{
                .{ nav.instances, dvui.entypo.box, state.Msg.open_instances },
                .{ nav.resources, dvui.entypo.layers, state.Msg.open_mods },
                .{ nav.worlds, dvui.entypo.folder, state.Msg.open_worlds },
                .{ nav.java, dvui.entypo.cog, state.Msg.open_java },
                .{ nav.servers, dvui.entypo.network, state.Msg.open_servers },
                .{ nav.favorites, dvui.entypo.star, state.Msg.open_favorites },
                .{ nav.game_options, if (@hasDecl(dvui.entypo, "sound_mix")) dvui.entypo.sound_mix else dvui.entypo.cog, state.Msg.open_game_options },
            };
            var cards = card_grid.init(@src(), entries.len, .{ .min_width = 240, .row_height = theme.style.cards.management_height, .tag = "game-tool-cards" });
            defer cards.deinit();
            inline for (entries, 0..) |entry, index| {
                const cell = cards.cell(@src(), index, entry[0]);
                defer cell.deinit();
                if (components.managementCard(@src(), entry[0], entry[1])) pending.* = entry[2];
            }
        },
        .theme => {},
        .settings => {
            components.title(@src(), nav.settings);
            gap(@src(), theme.spacing.page_title_gap);
            components.emptyState(@src(), i18n.t().common.empty_feature);
        },
    }
}

pub fn beginUtilityMenu(name: []const u8) *dvui.BoxWidget {
    const side = components.sidebarPanel(@src());
    components.title(@src(), name);
    gap(@src(), theme.spacing.sidebar_header_gap);
    return side;
}

pub fn utilityMenuFooter(model: *const state.Model, pending: *?state.Msg) void {
    footer(model, pending, true);
}
