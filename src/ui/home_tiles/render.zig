//! Responsive tile renderers for all Home workspace tile kinds.
const std = @import("std");
const dvui = @import("dvui");
const config = @import("../../core/config.zig");
const home_tiles = config.home_tiles;
const instances = @import("../../core/instances.zig");
const task_registry = @import("../../core/tasks.zig");
const launch_core = @import("../../core/minecraft/launch.zig");
const launch = @import("../../application/game_launch.zig");
const server_manager = @import("../../application/server_manager.zig");
const avatar_manager = @import("../avatar_manager.zig");
const avatar_image = @import("../avatar_image.zig");
const news_manager = @import("../news_manager.zig");
const update_manifest = @import("../../core/update_manifest.zig");
const update_manager = @import("../../application/update_manager.zig");
const game_selection_view = @import("../game_selection_view.zig");
const tasks_view = @import("../tasks_view.zig");
const toast = @import("../toast.zig");
const components = @import("../components.zig");
const theme = @import("../theme.zig");
const i18n = @import("../i18n.zig");
const tiles_state = @import("state.zig");
const icons = @import("icons.zig");
const R = dvui.Rect;

const fmt = components.fmt;
const LaunchTarget = tiles_state.LaunchTarget;
const findAccount = tiles_state.findAccount;
const findServer = tiles_state.findServer;
const findInstance = tiles_state.findInstance;
const resolveQuickPlayInstance = tiles_state.resolveQuickPlayInstance;
const targetInstanceForSnapshot = tiles_state.targetInstanceForSnapshot;
const featureMeta = tiles_state.featureMeta;

const TileShape = enum {
    micro,
    strip,
    portrait_or_square,
    landscape,
};

fn classifyShape(tile: home_tiles.Tile, rect: R) TileShape {
    if ((tile.col_span == 1 and tile.row_span == 1) or (rect.w < 84 and rect.h < 84)) return .micro;
    if (tile.row_span == 1 or (rect.h < 92 and rect.w >= rect.h * 1.35)) return .strip;
    if (rect.w > rect.h * 1.25) return .landscape;
    return .portrait_or_square;
}

fn tilePadding(shape: TileShape, rect: R) f32 {
    return switch (shape) {
        .micro => @max(4.0, @min(8.0, @min(rect.w, rect.h) * 0.10)),
        .strip => @max(8.0, @min(14.0, rect.h * 0.16)),
        .portrait_or_square, .landscape => @max(10.0, @min(18.0, @min(rect.w, rect.h) * 0.12)),
    };
}

fn horizontalInset(shape: TileShape, rect: R) f32 {
    return switch (shape) {
        .strip => std.math.clamp(rect.w * 0.035, 4.0, 10.0),
        .landscape => std.math.clamp(rect.w * 0.055, 10.0, 22.0),
        .micro, .portrait_or_square => 0.0,
    };
}

fn drawAvatarSized(account: ?config.Account, avatars: ?*avatar_manager.Manager, size: f32) void {
    const av_box = dvui.box(@src(), .{}, .{
        .min_size_content = dvui.Size.all(size),
        .max_size_content = .size(dvui.Size.all(size)),
        .gravity_x = 0.5,
        .gravity_y = 0.5,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer av_box.deinit();
    if (account) |acc| {
        if (avatars) |mgr| {
            avatar_image.drawSized(@src(), mgr.face(acc), size);
            mgr.request(acc) catch {};
        } else {
            var fallback = avatar_image.defaultFace(dvui.currentWindow().arena(), acc.uuid) catch null;
            if (fallback) |*f| avatar_image.drawSized(@src(), f, size);
        }
    } else {
        components.fixedIcon(@src(), "account", dvui.entypo.user, size * 0.62, .{
            .gravity_x = 0.5,
            .gravity_y = 0.5,
            .color_text = .{ .color = theme.colors.muted },
            .background = false,
        });
    }
}

pub fn drawAccountTile(
    tile: home_tiles.Tile,
    rect: R,
    doc: *const config.Document,
    target: LaunchTarget,
    avatars: ?*avatar_manager.Manager,
    enabled: bool,
) bool {
    const account = findAccount(doc, target.account_id);
    const name = if (account) |a| a.name else i18n.t().home.choose_player;
    const sub: []const u8 = if (account) |a|
        (if (a.kind == .microsoft) "Microsoft" else i18n.t().home.offline_account)
    else
        i18n.t().home.tile_select_account;

    const shape = classifyShape(tile, rect);
    const pad = tilePadding(shape, rect);
    const cfg = tile.resolvedSelectAccount();

    var btn: dvui.ButtonWidget = undefined;
    btn.init(@src(), .{ .draw_focus = false, .grayed = !enabled }, .{
        .id_extra = tile.id,
        .tag = fmt("home-tile-{d}", .{tile.id}),
        .rect = rect,
        .padding = R.all(pad),
        .margin = R.all(0),
        .border = R.all(if (cfg.show_background) 1 else 0),
        .corners = .all(theme.cardRadius()),
        .background = cfg.show_background,
        .color_fill = .{ .color = if (cfg.show_background) theme.panelColor(theme.colors.surface) else dvui.Color.transparent },
        .color_border = .{ .color = if (cfg.show_background) theme.colors.control_outline else dvui.Color.transparent },
        .label = .{ .text = name },
    });
    defer btn.deinit();
    if (cfg.show_background) {
        components.buttonState(&btn, enabled, true);
    } else {
        components.buttonEvents(&btn, enabled);
    }
    const gx: f32 = switch (cfg.align_x) {
        .left => 0.0,
        .center => 0.5,
        .right => 1.0,
    };
    const inner = btn.data().contentRect();
    switch (shape) {
        .micro => {
            if (cfg.show_avatar) {
                const sz = std.math.clamp(@min(inner.w, inner.h) * 0.88, 24.0, 56.0);
                drawAvatarSized(account, avatars, sz);
            } else {
                dvui.labelNoFmt(@src(), name, .{ .ellipsize = true, .align_x = gx, .align_y = 0.5 }, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = theme.colors.foreground },
                    .expand = .both,
                    .max_size_content = .width(inner.w),
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
            }
        },
        .portrait_or_square => {
            const av_sz = std.math.clamp(@min(inner.w * 0.52, inner.h * 0.46), 36.0, 92.0);
            const stack = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer stack.deinit();
            if (cfg.show_avatar) {
                const av_wrap = dvui.box(@src(), .{}, .{
                    .gravity_x = gx,
                    .min_size_content = dvui.Size.all(av_sz),
                    .max_size_content = .size(dvui.Size.all(av_sz)),
                    .padding = R.all(0),
                    .margin = .{ .h = 8 },
                    .background = false,
                });
                defer av_wrap.deinit();
                drawAvatarSized(account, avatars, av_sz);
            }
            dvui.labelNoFmt(@src(), name, .{ .ellipsize = true, .align_x = gx }, .{
                .font = if (inner.w >= 170 and inner.h >= 160) theme.titleFont() else theme.headingFont(),
                .color_text = .{ .color = theme.colors.foreground },
                .gravity_x = gx,
                .max_size_content = .width(inner.w),
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            const min_sub_h: f32 = if (cfg.show_avatar) 108.0 else 40.0;
            if (cfg.show_account_type and inner.h >= min_sub_h) {
                dvui.labelNoFmt(@src(), sub, .{ .ellipsize = true, .align_x = gx }, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = theme.colors.muted },
                    .gravity_x = gx,
                    .max_size_content = .width(inner.w),
                    .padding = R.all(0),
                    .margin = .{ .y = 3 },
                    .background = false,
                });
            }
        },
        .strip, .landscape => {
            const av_sz: f32 = if (shape == .strip)
                std.math.clamp(@min(inner.h * 0.86, 40.0), 24.0, 40.0)
            else
                std.math.clamp(@min(inner.h * 0.72, inner.w * 0.34), 44.0, 88.0);
            const lead_x = horizontalInset(shape, rect);
            const gap_x: f32 = if (shape == .strip) 10 else 14;
            const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = if (cfg.align_x == .center and cfg.show_avatar) .none else .horizontal,
                .gravity_x = gx,
                .gravity_y = 0.5,
                .padding = if (cfg.align_x == .center)
                    .{ .x = lead_x * 0.5, .w = lead_x * 0.5, .y = 0, .h = 0 }
                else if (cfg.align_x == .right)
                    .{ .x = lead_x * 0.35, .w = lead_x, .y = 0, .h = 0 }
                else
                    .{ .x = lead_x, .w = lead_x * 0.35, .y = 0, .h = 0 },
                .margin = R.all(0),
                .background = false,
            });
            defer row.deinit();

            const avatar_on_right = cfg.show_avatar and cfg.align_x == .right;
            if (cfg.show_avatar and !avatar_on_right) {
                const av_wrap = dvui.box(@src(), .{}, .{
                    .min_size_content = dvui.Size.all(av_sz),
                    .max_size_content = .size(dvui.Size.all(av_sz)),
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = .{ .w = gap_x },
                    .background = false,
                });
                defer av_wrap.deinit();
                drawAvatarSized(account, avatars, av_sz);
            }

            const center_with_avatar = cfg.align_x == .center and cfg.show_avatar;
            const text_align_x: f32 = if (center_with_avatar) 0.0 else gx;
            const text_max_w: f32 = if (center_with_avatar)
                @max(40.0, inner.w - av_sz - gap_x - lead_x)
            else
                0.0;
            const text_col = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = if (center_with_avatar) .none else .horizontal,
                .max_size_content = .width(text_max_w),
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            {
                defer text_col.deinit();
                dvui.labelNoFmt(@src(), name, .{ .ellipsize = true, .align_x = text_align_x }, .{
                    .font = if (shape == .landscape and inner.h >= 92) theme.titleFont() else theme.headingFont(),
                    .color_text = .{ .color = theme.colors.foreground },
                    .expand = if (center_with_avatar) .none else .horizontal,
                    .gravity_x = text_align_x,
                    .max_size_content = .width(text_max_w),
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
                if (cfg.show_account_type and inner.h >= 40) {
                    dvui.labelNoFmt(@src(), sub, .{ .ellipsize = true, .align_x = text_align_x }, .{
                        .font = if (shape == .landscape and inner.h >= 116) theme.bodyFont() else theme.captionFont(),
                        .color_text = .{ .color = theme.colors.muted },
                        .expand = if (center_with_avatar) .none else .horizontal,
                        .gravity_x = text_align_x,
                        .max_size_content = .width(text_max_w),
                        .padding = R.all(0),
                        .margin = .{ .y = if (shape == .landscape) 4 else 2 },
                        .background = false,
                    });
                }
            }

            if (avatar_on_right) {
                const av_wrap = dvui.box(@src(), .{}, .{
                    .min_size_content = dvui.Size.all(av_sz),
                    .max_size_content = .size(dvui.Size.all(av_sz)),
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = .{ .x = gap_x },
                    .background = false,
                });
                defer av_wrap.deinit();
                drawAvatarSized(account, avatars, av_sz);
            }
        },
    }
    return enabled and btn.clicked();
}

pub const GameTileClick = enum { none, game, world };

pub fn drawGameTile(
    tile: home_tiles.Tile,
    rect: R,
    doc: *const config.Document,
    target: LaunchTarget,
    servers: *server_manager.Manager,
    enabled: bool,
) GameTileClick {
    const srv = findServer(doc, target.server_id);
    const inst = findInstance(doc, target.instance_id);
    const supports_world = resolveQuickPlayInstance(doc, target) != null;

    const title_text: []const u8 = if (srv) |s|
        s.name
    else if (inst) |i|
        i.name
    else
        i18n.t().home.choose_game;

    const subtitle_text: []const u8 = if (srv) |s| blk: {
        const snap = servers.pickerSnapshot(s.id);
        if (snap.status) |st| {
            if (st.players_online) |online| {
                if (st.players_max) |max_p| break :blk fmt("{s} · {d}/{d}", .{ s.address, online, max_p });
            }
        }
        break :blk s.address;
    } else if (inst) |i|
        game_selection_view.instanceDescription(&i)
    else
        i18n.t().home.tile_select_game;

    const icon_asset = if (srv != null) dvui.entypo.network else dvui.entypo.game_controller;

    const cfg = tile.resolvedSelectGame();
    const show_world_pill = supports_world and cfg.show_world_picker;
    const pill_gap: f32 = if (show_world_pill) (if (rect.h < 90) 4 else 6) else 0;
    const max_pill_h: f32 = @max(0.0, rect.h - pill_gap - 1.0);
    const pill_h: f32 = if (show_world_pill) @min(max_pill_h, std.math.clamp(@floor((rect.h - pill_gap) * 0.36), 22.0, 32.0)) else 0;
    const main_rect: R = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = @max(1.0, rect.h - pill_h - pill_gap) };
    const shape = classifyShape(tile, main_rect);
    const pad = tilePadding(shape, main_rect);

    var click: GameTileClick = .none;
    {
        var btn: dvui.ButtonWidget = undefined;
        btn.init(@src(), .{ .draw_focus = false, .grayed = !enabled }, .{
            .id_extra = tile.id * 4,
            .tag = fmt("home-tile-{d}", .{tile.id}),
            .rect = main_rect,
            .padding = R.all(pad),
            .margin = R.all(0),
            .border = R.all(1),
            .corners = .all(theme.cardRadius()),
            .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
            .color_border = .{ .color = theme.colors.control_outline },
            .label = .{ .text = title_text },
        });
        defer btn.deinit();
        components.buttonState(&btn, enabled, true);

        const inner = btn.data().contentRect();
        switch (shape) {
            .micro => {
                const icon_sz = std.math.clamp(@min(inner.w, inner.h) * 0.54, 18.0, 32.0);
                components.fixedIcon(@src(), "game-icon", icon_asset, icon_sz, .{
                    .gravity_x = 0.5,
                    .gravity_y = 0.5,
                    .color_text = .{ .color = theme.colors.accent },
                    .background = false,
                });
            },
            .portrait_or_square => {
                const icon_sz = std.math.clamp(@min(inner.w, inner.h) * 0.28, 22.0, 44.0);
                const stack = dvui.box(@src(), .{ .dir = .vertical }, .{
                    .gravity_x = 0.5,
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
                defer stack.deinit();
                components.fixedIcon(@src(), "game-icon", icon_asset, icon_sz, .{
                    .gravity_x = 0.5,
                    .gravity_y = 0.0,
                    .color_text = .{ .color = theme.colors.accent },
                    .margin = .{ .h = 8 },
                    .background = false,
                });
                dvui.labelNoFmt(@src(), title_text, .{ .ellipsize = true, .align_x = 0.5 }, .{
                    .font = if (inner.w >= 170 and inner.h >= 150) theme.titleFont() else theme.headingFont(),
                    .color_text = .{ .color = theme.colors.foreground },
                    .gravity_x = 0.5,
                    .max_size_content = .width(inner.w),
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
                if (inner.h >= 96) {
                    dvui.labelNoFmt(@src(), subtitle_text, .{ .ellipsize = true, .align_x = 0.5 }, .{
                        .font = theme.captionFont(),
                        .color_text = .{ .color = theme.colors.muted },
                        .gravity_x = 0.5,
                        .max_size_content = .width(inner.w),
                        .padding = R.all(0),
                        .margin = .{ .y = 4 },
                        .background = false,
                    });
                }
            },
            .strip, .landscape => {
                const icon_sz: f32 = if (shape == .strip)
                    std.math.clamp(inner.h * 0.52, 18.0, 26.0)
                else
                    std.math.clamp(@min(inner.h * 0.42, 38.0), 22.0, 38.0);
                const lead_x = horizontalInset(shape, main_rect);
                const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                    .expand = .horizontal,
                    .gravity_y = 0.5,
                    .padding = .{ .x = lead_x, .w = lead_x * 0.35, .y = 0, .h = 0 },
                    .margin = R.all(0),
                    .background = false,
                });
                defer row.deinit();
                const icon_gap: f32 = if (shape == .strip) 12 else 14 + @round(lead_x * 0.55);
                components.fixedIcon(@src(), "game-icon", icon_asset, icon_sz, .{
                    .gravity_y = 0.5,
                    .color_text = .{ .color = theme.colors.accent },
                    .margin = .{ .w = icon_gap },
                    .background = false,
                });
                const text_col = dvui.box(@src(), .{ .dir = .vertical }, .{
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
                defer text_col.deinit();
                dvui.labelNoFmt(@src(), title_text, .{ .ellipsize = true }, .{
                    .font = if (shape == .landscape and inner.h >= 88) theme.titleFont() else theme.headingFont(),
                    .color_text = .{ .color = theme.colors.foreground },
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
                if (inner.h >= 40) {
                    dvui.labelNoFmt(@src(), subtitle_text, .{ .ellipsize = true }, .{
                        .font = theme.captionFont(),
                        .color_text = .{ .color = theme.colors.muted },
                        .expand = .horizontal,
                        .max_size_content = .width(0),
                        .padding = R.all(0),
                        .margin = .{ .y = if (shape == .landscape) 4 else 2 },
                        .background = false,
                    });
                }
            },
        }
        if (enabled and btn.clicked()) click = .game;
    }

    if (show_world_pill) {
        const pill_rect: R = .{ .x = rect.x, .y = rect.y + main_rect.h + pill_gap, .w = rect.w, .h = pill_h };
        const world_label = target.world_folder orelse i18n.t().worlds.no_auto_join;
        const compact_pill = rect.w < 110;
        const icon_only_pill = rect.w < 64;
        var wbtn: dvui.ButtonWidget = undefined;
        wbtn.init(@src(), .{ .draw_focus = false, .grayed = !enabled }, .{
            .id_extra = tile.id * 4 + 1,
            .tag = fmt("home-tile-world-{d}", .{tile.id}),
            .rect = pill_rect,
            .padding = if (icon_only_pill)
                .{ .x = 4, .w = 4, .y = 2, .h = 2 }
            else if (compact_pill)
                .{ .x = 8, .w = 8, .y = 2, .h = 2 }
            else
                .{ .x = 16, .w = 12, .y = 4, .h = 4 },
            .margin = R.all(0),
            .border = R.all(1),
            .corners = .all(theme.controlRadius()),
            .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
            .color_border = .{ .color = theme.colors.control_outline },
            .label = .{ .text = world_label },
        });
        defer wbtn.deinit();
        components.buttonState(&wbtn, enabled, true);
        if (icon_only_pill) {
            components.fixedIcon(@src(), "world-icon", dvui.entypo.folder, if (pill_h < 26) 12 else 14, .{
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .color_text = .{ .color = if (target.world_folder != null) theme.colors.accent else theme.colors.muted },
                .background = false,
            });
            components.tooltip(@src(), wbtn.data().id, wbtn.data().borderRectScale().r, world_label);
        } else {
            const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .both,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer row.deinit();
            components.fixedIcon(@src(), "world-icon", dvui.entypo.folder, if (pill_h < 26) 12 else 14, .{
                .gravity_y = 0.5,
                .color_text = .{ .color = if (target.world_folder != null) theme.colors.accent else theme.colors.muted },
                .margin = .{ .w = if (compact_pill) 6 else 10 },
                .background = false,
            });
            dvui.labelNoFmt(@src(), world_label, .{ .ellipsize = true, .align_y = 0.5 }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.foreground },
                .expand = .horizontal,
                .max_size_content = .width(0),
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
        }
        if (enabled and wbtn.clicked()) click = .world;
    }

    return click;
}

pub fn drawLaunchTile(
    tile: home_tiles.Tile,
    rect: R,
    doc: *const config.Document,
    target: LaunchTarget,
    launcher: *const launch.Controller,
    disabled_global: bool,
) bool {
    const inst = targetInstanceForSnapshot(doc, target);
    const snap = if (inst) |i| launcher.snapshotForInstance(i.id, i.name) else launch.Snapshot{
        .phase = .idle,
        .failure = null,
        .exit_code = null,
        .version = null,
        .version_id = null,
        .debug = false,
        .attempt_id = 0,
    };
    const running = snap.phase == .preparing or snap.phase == .running;
    const disabled = disabled_global or running;
    const label = switch (snap.phase) {
        .preparing => i18n.t().home.launching,
        .running => i18n.t().home.running,
        else => i18n.t().home.start,
    };

    const shape = classifyShape(tile, rect);
    const pad = tilePadding(shape, rect);

    var btn: dvui.ButtonWidget = undefined;
    btn.init(@src(), .{ .draw_focus = false, .grayed = disabled }, .{
        .id_extra = tile.id,
        .tag = fmt("home-tile-{d}", .{tile.id}),
        .rect = rect,
        .padding = R.all(pad),
        .margin = R.all(0),
        .border = R.all(1),
        .corners = .all(theme.cardRadius()),
        .style = if (disabled) .control else .highlight,
        .color_fill = if (disabled) .{ .color = theme.panelColor(theme.colors.surface) } else null,
        .color_border = if (disabled) .{ .color = theme.colors.control_outline } else null,
        .label = .{ .text = label },
    });
    defer btn.deinit();
    components.buttonState(&btn, !disabled, disabled);

    const inner = btn.data().contentRect();
    switch (shape) {
        .micro => {
            const icon_sz = std.math.clamp(@min(inner.w, inner.h) * 0.56, 18.0, 32.0);
            components.fixedIcon(@src(), "launch-icon", dvui.entypo.controller_play, icon_sz, btn.style().override(.{
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .color_text = if (disabled) .{ .color = theme.colors.muted } else null,
                .background = false,
            }));
        },
        .portrait_or_square => {
            const icon_sz = std.math.clamp(@min(inner.w, inner.h) * 0.30, 24.0, 42.0);
            const stack = dvui.box(@src(), .{ .dir = .vertical }, .{
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer stack.deinit();
            components.fixedIcon(@src(), "launch-icon", dvui.entypo.controller_play, icon_sz, btn.style().override(.{
                .gravity_x = 0.5,
                .gravity_y = 0.0,
                .color_text = if (disabled) .{ .color = theme.colors.muted } else null,
                .margin = .{ .h = 6 },
                .background = false,
            }));
            dvui.labelNoFmt(@src(), label, .{ .ellipsize = true, .align_x = 0.5 }, btn.style().override(.{
                .font = if (inner.w >= 160 and inner.h >= 140) theme.titleFont() else theme.headingFont(),
                .color_text = if (disabled) .{ .color = theme.colors.muted } else null,
                .gravity_x = 0.5,
                .max_size_content = .width(inner.w),
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            }));
        },
        .strip, .landscape => {
            const icon_sz = std.math.clamp(inner.h * 0.36, 18.0, 28.0);
            const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer row.deinit();
            components.fixedIcon(@src(), "launch-icon", dvui.entypo.controller_play, icon_sz, btn.style().override(.{
                .gravity_y = 0.5,
                .color_text = if (disabled) .{ .color = theme.colors.muted } else null,
                .margin = .{ .w = 8 },
                .background = false,
            }));
            dvui.labelNoFmt(@src(), label, .{ .ellipsize = true, .align_y = 0.5 }, btn.style().override(.{
                .font = if (shape == .landscape and inner.h >= 84 and inner.w >= 180) theme.titleFont() else theme.headingFont(),
                .color_text = if (disabled) .{ .color = theme.colors.muted } else null,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            }));
        },
    }
    return !disabled and btn.clicked();
}

pub const ServerQuickInfo = struct {
    signal: components.Signal = .unknown,
    full_text: ?[]const u8 = null,
    short_text: ?[]const u8 = null,
    color: dvui.Color,
};

pub fn resolveServerQuickInfo(srv: config.Server, servers: *server_manager.Manager) ServerQuickInfo {
    const query = servers.pickerSnapshot(srv.id);
    if (query.server) |queried| {
        if (std.mem.eql(u8, queried.id, srv.id)) {
            switch (query.state) {
                .idle => {},
                .querying => return .{
                    .signal = .unknown,
                    .full_text = i18n.t().servers.status_querying,
                    .short_text = null,
                    .color = theme.colors.muted,
                },
                .canceled => return .{
                    .signal = .unknown,
                    .full_text = i18n.t().servers.status_canceled,
                    .short_text = null,
                    .color = theme.colors.muted,
                },
                .offline => return .{
                    .signal = .offline,
                    .full_text = i18n.t().servers.status_offline,
                    .short_text = i18n.t().servers.status_offline,
                    .color = theme.style.colors.danger,
                },
                .online => if (query.status) |value| {
                    const players: ?[]const u8 = if (value.players_online) |online|
                        if (value.players_max) |maximum|
                            fmt("{d}/{d}", .{ online, maximum })
                        else
                            fmt("{d}", .{online})
                    else
                        null;

                    if (value.latency_ms) |latency| {
                        const signal: components.Signal = if (latency <= 100) .good else if (latency <= 250) .fair else .poor;
                        const col = switch (signal) {
                            .good => theme.colors.accent,
                            .fair => theme.style.colors.warning,
                            .poor => theme.style.colors.danger,
                            else => theme.colors.muted,
                        };
                        const lat_text = fmt("{d} ms", .{latency});
                        const full_text = if (players) |pl| fmt("{s} · {s}", .{ pl, lat_text }) else lat_text;
                        return .{
                            .signal = signal,
                            .full_text = full_text,
                            .short_text = lat_text,
                            .color = col,
                        };
                    } else {
                        return .{
                            .signal = .unknown,
                            .full_text = players orelse i18n.t().servers.status_online_unknown_latency,
                            .short_text = players,
                            .color = theme.colors.muted,
                        };
                    }
                },
            }
        }
    }
    return .{ .color = theme.colors.muted };
}

fn drawCompactSignalBars(signal: components.Signal, enabled: bool) void {
    const lit: usize = switch (signal) {
        .good => 4,
        .fair => 3,
        .poor => 1,
        .unknown, .offline => 0,
    };
    const active = switch (signal) {
        .fair => theme.style.colors.warning,
        .poor => theme.style.colors.danger,
        else => theme.colors.accent,
    };
    const bars = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .gravity_y = 0.5,
        .min_size_content = .{ .w = 18, .h = 12 },
        .max_size_content = .{ .w = 18, .h = 12 },
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
        .role = .none,
    });
    defer bars.deinit();
    for (0..4) |index| {
        const height: f32 = @floatFromInt((index + 1) * 3);
        const bar = theme.surface.box(@src(), .{}, .{
            .id_extra = index,
            .min_size_content = .{ .w = 3, .h = height },
            .max_size_content = .{ .w = 3, .h = height },
            .gravity_y = 1,
            .padding = R.all(0),
            .margin = .{ .w = if (index < 3) 2 else 0 },
            .border = R.all(0),
            .corners = .all(1),
            .background = true,
            .color_fill = .{ .color = if (!enabled or signal == .offline or signal == .unknown) theme.style.colors.signal_inactive else if (index < lit) active else theme.style.colors.signal_inactive },
            .role = .none,
        });
        bar.deinit();
    }
}

pub fn drawServerStatusInline(info: ServerQuickInfo, max_w: f32, enabled: bool, align_x: f32) void {
    const signal_w: f32 = 18;
    if (max_w < signal_w) return;
    const text_gap: f32 = 6;
    const font = theme.captionFont();
    const chosen_text: ?[]const u8 = blk: {
        if (info.full_text) |ft| {
            if (font.textSize(ft).w + text_gap + signal_w <= max_w) break :blk ft;
        }
        if (info.short_text) |st| {
            if (font.textSize(st).w + text_gap + signal_w <= max_w) break :blk st;
        }
        break :blk null;
    };

    const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .gravity_x = align_x,
        .padding = R.all(0),
        .margin = .{ .y = 4 },
        .background = false,
        .role = .none,
    });
    defer row.deinit();

    if (chosen_text) |txt| {
        dvui.labelNoFmt(@src(), txt, .{ .ellipsize = true, .align_y = 0.5 }, .{
            .font = font,
            .color_text = .{ .color = info.color },
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = .{ .w = text_gap },
            .background = false,
        });
    }
    drawCompactSignalBars(info.signal, enabled);
}

fn drawServerStatusBadge(info: ServerQuickInfo, max_w: f32, enabled: bool, margin: R) void {
    const signal_w: f32 = 18;
    if (max_w < signal_w) return;
    const text_gap: f32 = 6;
    const font = theme.captionFont();
    const chosen_text: ?[]const u8 = blk: {
        if (info.full_text) |ft| {
            if (font.textSize(ft).w + text_gap + signal_w <= max_w) break :blk ft;
        }
        if (info.short_text) |st| {
            if (font.textSize(st).w + text_gap + signal_w <= max_w) break :blk st;
        }
        break :blk null;
    };

    const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .gravity_x = 1.0,
        .gravity_y = 1.0,
        .padding = R.all(0),
        .margin = margin,
        .background = false,
        .role = .none,
    });
    defer row.deinit();

    if (chosen_text) |txt| {
        dvui.labelNoFmt(@src(), txt, .{ .ellipsize = true, .align_y = 0.5 }, .{
            .font = font,
            .color_text = .{ .color = info.color },
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = .{ .w = text_gap },
            .background = false,
        });
    }
    drawCompactSignalBars(info.signal, enabled);
}

fn drawQuickLaunchTextColumn(
    primary_title: []const u8,
    subtitle: []const u8,
    subtitle_color: dvui.Color,
    shape: TileShape,
    main_h: f32,
    text_align_x: f32,
) void {
    const text_col = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .max_size_content = .width(0),
        .gravity_y = 0.5,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer text_col.deinit();
    dvui.labelNoFmt(@src(), primary_title, .{ .ellipsize = true, .align_x = text_align_x }, .{
        .font = if (shape == .landscape and main_h >= 84) theme.titleFont() else theme.headingFont(),
        .color_text = .{ .color = theme.colors.foreground },
        .expand = .horizontal,
        .max_size_content = .width(0),
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    if (main_h >= 40) {
        dvui.labelNoFmt(@src(), subtitle, .{ .ellipsize = true, .align_x = text_align_x }, .{
            .font = theme.captionFont(),
            .color_text = .{ .color = subtitle_color },
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = .{ .y = 3 },
            .background = false,
        });
    }
}

pub fn drawQuickLaunchTile(
    tile: home_tiles.Tile,
    rect: R,
    doc: *const config.Document,
    launcher: *const launch.Controller,
    servers: *server_manager.Manager,
    paths: ?*const instances.Paths,
    disabled_global: bool,
) bool {
    const ql = tile.quick_launch orelse home_tiles.QuickLaunch{};
    const target: LaunchTarget = .{
        .account_id = ql.account_id,
        .instance_id = ql.instance_id,
        .server_id = ql.server_id,
        .world_folder = ql.world_folder,
    };
    const inst = targetInstanceForSnapshot(doc, target);
    const srv = findServer(doc, ql.server_id);
    const acc = findAccount(doc, ql.account_id);
    const snap = if (inst) |i| launcher.snapshotForInstance(i.id, i.name) else launch.Snapshot{
        .phase = .idle,
        .failure = null,
        .exit_code = null,
        .version = null,
        .version_id = null,
        .debug = false,
        .attempt_id = 0,
    };
    const running = snap.phase == .preparing or snap.phase == .running;
    const disabled = disabled_global or running;

    const primary_title: []const u8 = if (ql.label) |lbl|
        lbl
    else if (srv) |s|
        s.name
    else if (inst) |i|
        i.name
    else
        i18n.t().home.tile_quick_launch;

    const server_info: ?ServerQuickInfo = if (srv) |s| resolveServerQuickInfo(s, servers) else null;

    const subtitle: []const u8 = if (running)
        (if (snap.phase == .preparing) i18n.t().home.launching else i18n.t().home.running)
    else if (srv) |s|
        (if (acc) |a| a.name else s.address)
    else if (acc != null and inst != null)
        fmt("{s} · {s}", .{ acc.?.name, inst.?.name })
    else if (acc) |a|
        a.name
    else
        i18n.t().home.ql_unconfigured;

    const subtitle_color: dvui.Color = if (running) theme.colors.accent else theme.colors.muted;

    const artwork = icons.resolveQuickLaunchArtwork(
        std.Io.Threaded.global_single_threaded.io(),
        paths,
        doc,
        servers,
        ql,
        dvui.themeGet().dark,
    );
    const use_backdrop = artwork != null and ql.icon_style.isBackdrop();
    const use_rounded = artwork != null and ql.icon_style == .rounded;
    const hide_icon = ql.icon_source == .none or use_backdrop;
    const fallback_icon = if (ql.icon_source == .server) dvui.entypo.network else dvui.entypo.flash;
    const align_right = ql.text_align == .right;
    const text_align_x: f32 = if (align_right) 1.0 else 0.0;

    const shape = classifyShape(tile, rect);
    const pad = tilePadding(shape, rect);

    const ql_border = if (running) theme.colors.accent else theme.colors.control_outline;
    var btn: dvui.ButtonWidget = undefined;
    btn.init(@src(), .{ .draw_focus = false, .grayed = disabled }, .{
        .id_extra = tile.id,
        .tag = fmt("home-tile-{d}", .{tile.id}),
        .rect = rect,
        .padding = R.all(pad),
        .margin = R.all(0),
        .border = R.all(1),
        .corners = .all(theme.cardRadius()),
        .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_border = .{ .color = if (use_backdrop) dvui.Color.transparent else ql_border },
        .label = .{ .text = primary_title },
    });
    defer btn.deinit();
    components.buttonState(&btn, !disabled, true);
    if (use_backdrop) {
        icons.drawBackdrop(btn.data(), artwork.?, ql.icon_style);
        btn.data().options.color_border = .{ .color = ql_border };
        theme.surface.buttonOutline(&btn);
    }

    const inner = btn.data().contentRect();
    const show_bottom_badge = server_info != null and !running and shape != .micro and
        inner.w >= 64 and
        (if (shape == .strip) inner.h >= 66 else inner.h >= 44);
    const show_inline_badge = server_info != null and !running and shape == .strip and
        !show_bottom_badge and inner.w >= 110 and inner.h >= 34;
    const main_h: f32 = if (show_bottom_badge) @max(24.0, inner.h - 22.0) else inner.h;

    if (show_bottom_badge) {
        const outer = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer outer.deinit();

        // Reserve bottom-right edge first so main tile content never overlaps server status.
        drawServerStatusBadge(server_info.?, inner.w, !disabled, .{ .y = 4 });

        const main_box = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer main_box.deinit();

        drawQuickLaunchMainContent(
            shape,
            rect,
            inner.w,
            main_h,
            primary_title,
            subtitle,
            subtitle_color,
            artwork,
            use_rounded,
            hide_icon,
            fallback_icon,
            align_right,
            text_align_x,
            null,
            !disabled,
        );
    } else {
        drawQuickLaunchMainContent(
            shape,
            rect,
            inner.w,
            main_h,
            primary_title,
            subtitle,
            subtitle_color,
            artwork,
            use_rounded,
            hide_icon,
            fallback_icon,
            align_right,
            text_align_x,
            if (show_inline_badge) server_info else null,
            !disabled,
        );
    }

    return !disabled and btn.clicked();
}

fn drawQuickLaunchMainContent(
    shape: TileShape,
    rect: R,
    inner_w: f32,
    main_h: f32,
    primary_title: []const u8,
    subtitle: []const u8,
    subtitle_color: dvui.Color,
    artwork: ?dvui.ImageSource,
    use_rounded: bool,
    hide_icon: bool,
    fallback_icon: []const u8,
    align_right: bool,
    text_align_x: f32,
    inline_badge: ?ServerQuickInfo,
    badge_enabled: bool,
) void {
    switch (shape) {
        .micro => {
            if (use_rounded) {
                const sz = std.math.clamp(@min(inner_w, main_h) * 0.86, 24.0, 56.0);
                icons.drawRoundedIcon(artwork.?, sz, R.all(0), 0.5, 0.5);
            } else if (hide_icon) {
                dvui.labelNoFmt(@src(), primary_title, .{ .ellipsize = true, .align_x = 0.5, .align_y = 0.5 }, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = theme.colors.foreground },
                    .gravity_x = 0.5,
                    .gravity_y = 0.5,
                    .max_size_content = .width(inner_w),
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
            } else {
                const icon_sz = std.math.clamp(@min(inner_w, main_h) * 0.54, 18.0, 32.0);
                components.fixedIcon(@src(), "ql-icon", fallback_icon, icon_sz, .{
                    .gravity_x = 0.5,
                    .gravity_y = 0.5,
                    .color_text = .{ .color = theme.colors.accent },
                    .background = false,
                });
            }
        },
        .portrait_or_square => {
            const sq_align: f32 = if (align_right) 1.0 else if (hide_icon) 0.0 else 0.5;
            const stack = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer stack.deinit();
            if (use_rounded) {
                const sz = std.math.clamp(@min(inner_w * 0.50, main_h * 0.44), 34.0, 84.0);
                icons.drawRoundedIcon(artwork.?, sz, .{ .h = 8 }, sq_align, 0.0);
            } else if (!hide_icon) {
                const icon_sz = std.math.clamp(@min(inner_w, main_h) * 0.28, 22.0, 38.0);
                components.fixedIcon(@src(), "ql-icon", fallback_icon, icon_sz, .{
                    .gravity_x = sq_align,
                    .gravity_y = 0.0,
                    .color_text = .{ .color = theme.colors.accent },
                    .margin = .{ .h = 6 },
                    .background = false,
                });
            }
            dvui.labelNoFmt(@src(), primary_title, .{ .ellipsize = true, .align_x = sq_align }, .{
                .font = if (inner_w >= 170 and main_h >= 130) theme.titleFont() else theme.headingFont(),
                .color_text = .{ .color = theme.colors.foreground },
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            if (main_h >= 78) {
                dvui.labelNoFmt(@src(), subtitle, .{ .ellipsize = true, .align_x = sq_align }, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = subtitle_color },
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .padding = R.all(0),
                    .margin = .{ .y = 3 },
                    .background = false,
                });
            }
        },
        .strip, .landscape => {
            const lead_x = horizontalInset(shape, rect);
            const row_pad: R = if (align_right)
                .{ .x = lead_x * 0.35, .w = lead_x, .y = 0, .h = 0 }
            else
                .{ .x = lead_x, .w = lead_x * 0.35, .y = 0, .h = 0 };
            const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .gravity_y = 0.5,
                .padding = row_pad,
                .margin = R.all(0),
                .background = false,
            });
            defer row.deinit();

            if (inline_badge) |si| {
                drawServerStatusBadge(si, inner_w * 0.44, badge_enabled, .{ .x = 8 });
            }

            if (align_right) {
                // Reserve trailing icon on the right before expanding right-aligned text.
                if (use_rounded) {
                    const sz: f32 = if (shape == .strip)
                        std.math.clamp(@min(main_h * 0.84, 40.0), 24.0, 40.0)
                    else
                        std.math.clamp(@min(main_h * 0.70, inner_w * 0.32), 42.0, 84.0);
                    icons.drawRoundedIcon(artwork.?, sz, .{ .x = if (shape == .strip) 10 else 14 }, 1.0, 0.5);
                } else if (!hide_icon) {
                    const icon_sz: f32 = if (shape == .strip) 18.0 else std.math.clamp(main_h * 0.36, 20.0, 32.0);
                    const icon_gap: f32 = if (shape == .strip) 12 else 16 + @round(lead_x * 0.6);
                    components.fixedIcon(@src(), "ql-icon", fallback_icon, icon_sz, .{
                        .gravity_x = 1.0,
                        .gravity_y = 0.5,
                        .color_text = .{ .color = theme.colors.accent },
                        .margin = .{ .x = icon_gap },
                        .background = false,
                    });
                }
                drawQuickLaunchTextColumn(primary_title, subtitle, subtitle_color, shape, main_h, text_align_x);
            } else {
                if (use_rounded) {
                    const sz: f32 = if (shape == .strip)
                        std.math.clamp(@min(main_h * 0.84, 40.0), 24.0, 40.0)
                    else
                        std.math.clamp(@min(main_h * 0.70, inner_w * 0.32), 42.0, 84.0);
                    icons.drawRoundedIcon(artwork.?, sz, .{ .w = if (shape == .strip) 10 else 14 }, 0.0, 0.5);
                } else if (!hide_icon) {
                    const icon_sz: f32 = if (shape == .strip) 18.0 else std.math.clamp(main_h * 0.36, 20.0, 32.0);
                    const icon_gap: f32 = if (shape == .strip) 12 else 16 + @round(lead_x * 0.6);
                    components.fixedIcon(@src(), "ql-icon", fallback_icon, icon_sz, .{
                        .gravity_y = 0.5,
                        .color_text = .{ .color = theme.colors.accent },
                        .margin = .{ .w = icon_gap },
                        .background = false,
                    });
                }
                drawQuickLaunchTextColumn(primary_title, subtitle, subtitle_color, shape, main_h, text_align_x);
            }
        },
    }
}

pub fn drawFeatureTile(tile: home_tiles.Tile, rect: R) bool {
    const meta = featureMeta(tile.kind);
    const shape = classifyShape(tile, rect);
    const pad = tilePadding(shape, rect);

    var btn: dvui.ButtonWidget = undefined;
    btn.init(@src(), .{ .draw_focus = false }, .{
        .id_extra = tile.id,
        .tag = fmt("home-tile-{d}", .{tile.id}),
        .rect = rect,
        .padding = R.all(pad),
        .margin = R.all(0),
        .border = R.all(1),
        .corners = .all(theme.cardRadius()),
        .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_border = .{ .color = theme.colors.control_outline },
        .label = .{ .text = meta.label },
    });
    defer btn.deinit();
    components.buttonState(&btn, true, true);

    const inner = btn.data().contentRect();
    switch (shape) {
        .micro => {
            const icon_sz = std.math.clamp(@min(inner.w, inner.h) * 0.54, 18.0, 32.0);
            components.fixedIcon(@src(), meta.label, meta.icon, icon_sz, .{
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .color_text = .{ .color = theme.colors.accent },
                .background = false,
            });
        },
        .portrait_or_square => {
            const icon_sz = std.math.clamp(@min(inner.w, inner.h) * 0.30, 22.0, 42.0);
            const stack = dvui.box(@src(), .{ .dir = .vertical }, .{
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer stack.deinit();
            components.fixedIcon(@src(), meta.label, meta.icon, icon_sz, .{
                .gravity_x = 0.5,
                .gravity_y = 0.0,
                .color_text = .{ .color = theme.colors.accent },
                .margin = .{ .h = 8 },
                .background = false,
            });
            dvui.labelNoFmt(@src(), meta.label, .{ .ellipsize = true, .align_x = 0.5 }, .{
                .font = if (inner.w >= 170 and inner.h >= 150) theme.titleFont() else theme.headingFont(),
                .color_text = .{ .color = theme.colors.foreground },
                .gravity_x = 0.5,
                .max_size_content = .width(inner.w),
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
        },
        .strip, .landscape => {
            const icon_sz: f32 = if (shape == .strip)
                std.math.clamp(inner.h * 0.46, 16.0, 24.0)
            else
                std.math.clamp(inner.h * 0.34, 22.0, 34.0);
            const lead_x = horizontalInset(shape, rect);
            const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .gravity_y = 0.5,
                .padding = .{ .x = lead_x, .w = lead_x * 0.35, .y = 0, .h = 0 },
                .margin = R.all(0),
                .background = false,
            });
            defer row.deinit();
            const icon_gap: f32 = if (shape == .strip) 12 else 14 + @round(lead_x * 0.55);
            components.fixedIcon(@src(), meta.label, meta.icon, icon_sz, .{
                .gravity_y = 0.5,
                .color_text = .{ .color = theme.colors.accent },
                .margin = .{ .w = icon_gap },
                .background = false,
            });
            dvui.labelNoFmt(@src(), meta.label, .{ .ellipsize = true, .align_y = 0.5 }, .{
                .font = if (shape == .landscape and inner.h >= 92) theme.titleFont() else theme.headingFont(),
                .color_text = .{ .color = theme.colors.foreground },
                .gravity_y = 0.5,
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
        },
    }
    return btn.clicked();
}

pub fn drawTasksTile(
    tile: home_tiles.Tile,
    rect: R,
    registry: ?*task_registry.Registry,
    interactive: bool,
) tasks_view.EmbeddedResult {
    const summary: tasks_view.Summary = if (registry) |reg| tasks_view.summarize(reg) else .{};
    const shape = classifyShape(tile, rect);
    const pad: f32 = switch (shape) {
        .micro => @max(4.0, @min(8.0, @min(rect.w, rect.h) * 0.10)),
        .strip => @max(8.0, @min(12.0, rect.h * 0.16)),
        .portrait_or_square, .landscape => @max(10.0, @min(14.0, @min(rect.w, rect.h) * 0.08)),
    };
    const border_color = if (summary.active_count > 0)
        theme.colors.accent
    else if (summary.failed_count > 0)
        theme.colors.danger
    else
        theme.colors.control_outline;

    const card = theme.panel(@src(), .{ .dir = .vertical }, .{
        .id_extra = tile.id,
        .tag = fmt("home-tile-{d}", .{tile.id}),
        .rect = rect,
        .padding = R.all(pad),
        .margin = R.all(0),
        .border = R.all(1),
        .corners = .all(theme.cardRadius()),
        .background = true,
        .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_border = .{ .color = border_color },
    });
    defer card.deinit();

    const inner = card.data().contentRect();
    var result: tasks_view.EmbeddedResult = .{};

    switch (shape) {
        .micro => {
            if (summary.active_count > 0) {
                dvui.labelNoFmt(@src(), fmt("{d}", .{summary.active_count}), .{ .align_x = 0.5, .align_y = 0.5 }, .{
                    .font = theme.titleFont(),
                    .color_text = .{ .color = theme.colors.accent },
                    .gravity_x = 0.5,
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
            } else if (summary.failed_count > 0) {
                dvui.labelNoFmt(@src(), fmt("{d}", .{summary.failed_count}), .{ .align_x = 0.5, .align_y = 0.5 }, .{
                    .font = theme.titleFont(),
                    .color_text = .{ .color = theme.colors.danger },
                    .gravity_x = 0.5,
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
            } else {
                const icon_sz = std.math.clamp(@min(inner.w, inner.h) * 0.50, 16.0, 28.0);
                components.fixedIcon(@src(), i18n.t().tasks.title, dvui.entypo.cycle, icon_sz, .{
                    .gravity_x = 0.5,
                    .gravity_y = 0.5,
                    .color_text = .{ .color = theme.colors.muted },
                    .background = false,
                });
            }
        },
        .strip => {
            const tr = i18n.t().tasks;
            const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .both,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer row.deinit();

            const icon_color = if (summary.active_count > 0)
                theme.colors.accent
            else if (summary.failed_count > 0)
                theme.colors.danger
            else
                theme.colors.muted;
            components.fixedIcon(@src(), tr.title, dvui.entypo.cycle, std.math.clamp(inner.h * 0.42, 15.0, 22.0), .{
                .gravity_y = 0.5,
                .margin = .{ .w = 10 },
                .color_text = .{ .color = icon_color },
                .background = false,
            });

            if (summary.active_count > 0) {
                dvui.labelNoFmt(@src(), fmt("{d}", .{summary.active_count}), .{ .align_y = 0.5 }, .{
                    .font = theme.captionFont(),
                    .gravity_x = 1,
                    .gravity_y = 0.5,
                    .color_text = .{ .color = theme.colors.accent },
                    .padding = R.all(0),
                    .margin = .{ .x = 8 },
                    .background = false,
                });
            }

            const text_col = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .max_size_content = .width(0),
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer text_col.deinit();

            dvui.labelNoFmt(@src(), summary.top_title orelse tr.title, .{ .ellipsize = true }, .{
                .font = theme.bodyFont(),
                .color_text = .{ .color = theme.colors.foreground },
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            if (inner.h >= 38) {
                const sub = if (summary.top_title != null) tasks_view.formatStripStatus(summary) else tr.idle;
                dvui.labelNoFmt(@src(), sub, .{ .ellipsize = true }, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = if (summary.active_count > 0) theme.colors.accent else if (summary.failed_count > 0) theme.colors.danger else theme.colors.muted },
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .padding = R.all(0),
                    .margin = .{ .y = 1 },
                    .background = false,
                });
            }
        },
        .portrait_or_square, .landscape => {
            if (registry) |reg| {
                result = tasks_view.drawEmbeddedContent(reg, tile.id, inner.w, inner.h, interactive);
            }
        },
    }

    return result;
}

pub fn drawNotificationsTile(
    tile: home_tiles.Tile,
    rect: R,
    interactive: bool,
) bool {
    const queue = toast.current();
    const items = queue.slice();
    const shape = classifyShape(tile, rect);
    const pad: f32 = switch (shape) {
        .micro => @max(4.0, @min(8.0, @min(rect.w, rect.h) * 0.10)),
        .strip => @max(8.0, @min(12.0, rect.h * 0.16)),
        .portrait_or_square, .landscape => @max(10.0, @min(14.0, @min(rect.w, rect.h) * 0.08)),
    };
    const border_color = if (items.len > 0)
        toast.kindBorder(items[0].kind)
    else
        theme.colors.control_outline;

    const card = theme.panel(@src(), .{ .dir = .vertical }, .{
        .id_extra = tile.id,
        .tag = fmt("home-tile-{d}", .{tile.id}),
        .rect = rect,
        .padding = R.all(pad),
        .margin = R.all(0),
        .border = R.all(1),
        .corners = .all(theme.cardRadius()),
        .background = true,
        .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_border = .{ .color = border_color },
    });
    defer card.deinit();

    const inner = card.data().contentRect();
    const home_t = i18n.t().home;

    switch (shape) {
        .micro => {
            if (items.len > 0) {
                dvui.labelNoFmt(@src(), fmt("{d}", .{items.len}), .{ .align_x = 0.5, .align_y = 0.5 }, .{
                    .font = theme.titleFont(),
                    .color_text = .{ .color = toast.kindAccent(items[0].kind) },
                    .gravity_x = 0.5,
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
            } else {
                const icon_sz = std.math.clamp(@min(inner.w, inner.h) * 0.50, 16.0, 28.0);
                components.fixedIcon(@src(), home_t.tile_notifications, dvui.entypo.bell, icon_sz, .{
                    .gravity_x = 0.5,
                    .gravity_y = 0.5,
                    .color_text = .{ .color = theme.colors.muted },
                    .background = false,
                });
            }
        },
        .strip => {
            const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .both,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer row.deinit();

            const icon = if (items.len > 0) toast.kindIcon(items[0].kind) else dvui.entypo.bell;
            const icon_color = if (items.len > 0) toast.kindAccent(items[0].kind) else theme.colors.muted;
            components.fixedIcon(@src(), home_t.tile_notifications, icon, std.math.clamp(inner.h * 0.42, 15.0, 22.0), .{
                .gravity_y = 0.5,
                .margin = .{ .w = 10 },
                .color_text = .{ .color = icon_color },
                .background = false,
            });

            if (items.len > 1) {
                dvui.labelNoFmt(@src(), fmt("{d}", .{items.len}), .{ .align_y = 0.5 }, .{
                    .font = theme.captionFont(),
                    .gravity_x = 1,
                    .gravity_y = 0.5,
                    .color_text = .{ .color = theme.colors.muted },
                    .padding = R.all(0),
                    .margin = .{ .x = 8 },
                    .background = false,
                });
            }

            dvui.labelNoFmt(@src(), if (items.len > 0) items[0].message() else home_t.notifications_empty, .{ .ellipsize = true, .align_y = 0.5 }, .{
                .font = theme.bodyFont(),
                .color_text = .{ .color = if (items.len > 0) theme.colors.foreground else theme.colors.muted },
                .expand = .horizontal,
                .max_size_content = .width(0),
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
        },
        .portrait_or_square, .landscape => {
            return toast.drawEmbeddedContent(tile.id, inner.w, inner.h, interactive);
        },
    }
    return false;
}

fn drawNewsIconButton(src: std.builtin.SourceLocation, id_extra: usize, tip: []const u8, tag: []const u8, icon: []const u8) bool {
    var btn: dvui.ButtonWidget = undefined;
    btn.init(src, .{ .draw_focus = false }, .{
        .id_extra = id_extra,
        .tag = tag,
        .label = .{ .text = tip },
        .gravity_x = 1,
        .gravity_y = 0.5,
        .min_size_content = dvui.Size.all(24),
        .max_size_content = .size(dvui.Size.all(24)),
        .padding = R.all(0),
        .margin = .{ .x = 4 },
        .border = R.all(0),
        .corners = .all(12),
        .background = true,
        .color_fill = .{ .color = theme.style.colors.transparent },
        .color_fill_hover = .{ .color = theme.colors.selected_surface },
        .color_fill_press = .{ .color = theme.colors.pressed_surface },
    });
    btn.processEvents();
    theme.surface.buttonBackground(&btn);
    components.fixedIcon(@src(), tip, icon, 13, .{
        .gravity_x = 0.5,
        .gravity_y = 0.5,
        .color_text = .{ .color = if (btn.hovered() or btn.pressed()) theme.colors.foreground else theme.colors.muted },
    });
    const clicked = btn.clicked();
    const id = btn.data().id;
    const rect = btn.data().borderRectScale().r;
    btn.deinit();
    components.tooltip(src, id, rect, tip);
    return clicked;
}

fn drawNewsFeedPill(src: std.builtin.SourceLocation, id_extra: usize, label: []const u8, active: bool) bool {
    var btn: dvui.ButtonWidget = undefined;
    btn.init(src, .{ .draw_focus = false }, .{
        .id_extra = id_extra,
        .label = .{ .text = label },
        .gravity_x = 1,
        .gravity_y = 0.5,
        .padding = .{ .x = 8, .w = 8, .y = 3, .h = 3 },
        .margin = .{ .x = 4 },
        .border = R.all(1),
        .corners = .all(theme.controlRadius()),
        .background = true,
        .color_fill = .{ .color = if (active) theme.colors.selected_surface else theme.style.colors.transparent },
        .color_fill_hover = .{ .color = theme.colors.selected_surface },
        .color_fill_press = .{ .color = theme.colors.pressed_surface },
        .color_border = .{ .color = if (active) theme.colors.accent else theme.colors.outline },
    });
    btn.processEvents();
    theme.surface.buttonBackground(&btn);
    dvui.labelNoFmt(@src(), label, .{ .align_x = 0.5, .align_y = 0.5 }, .{
        .font = theme.captionFont(),
        .color_text = .{ .color = if (active or btn.hovered()) theme.colors.foreground else theme.colors.muted },
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    const clicked = btn.clicked();
    btn.deinit();
    return clicked;
}

pub const NewsTileResult = struct {
    scrollable: bool = false,
    open_reader: bool = false,
    selected_feed: ?news_manager.Feed = null,
    selected_entry_id: ?[]const u8 = null,
};

pub fn drawNewsTile(
    tile: home_tiles.Tile,
    rect: R,
    manager: ?*news_manager.Manager,
    feed: *news_manager.Feed,
    channels: home_tiles.NewsChannels,
    interactive: bool,
) NewsTileResult {
    var result: NewsTileResult = .{};
    if (!feed.isEnabled(channels)) {
        feed.* = news_manager.Feed.firstEnabled(channels);
    }
    if (manager) |mgr| mgr.ensureLoaded(feed.*);
    const snap: news_manager.FeedSnapshot = if (manager) |mgr| mgr.snapshot(feed.*) else .{};
    const entries = snap.entries;
    const shape = classifyShape(tile, rect);
    const pad: f32 = switch (shape) {
        .micro => @max(4.0, @min(8.0, @min(rect.w, rect.h) * 0.10)),
        .strip => @max(8.0, @min(12.0, rect.h * 0.16)),
        .portrait_or_square, .landscape => @max(10.0, @min(14.0, @min(rect.w, rect.h) * 0.08)),
    };
    const news_icon = if (@hasDecl(dvui.entypo, "news")) dvui.entypo.news else dvui.entypo.text_document;

    const card = theme.panel(@src(), .{ .dir = .vertical }, .{
        .id_extra = tile.id,
        .tag = fmt("home-tile-{d}", .{tile.id}),
        .rect = rect,
        .padding = R.all(pad),
        .margin = R.all(0),
        .border = R.all(1),
        .corners = .all(theme.cardRadius()),
        .background = true,
        .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_border = .{ .color = theme.colors.control_outline },
    });
    defer card.deinit();

    theme.pushSuppressBackdrop();
    defer theme.popSuppressBackdrop();

    const inner = card.data().contentRect();
    const home_t = i18n.t().home;

    switch (shape) {
        .micro => {
            var btn: dvui.ButtonWidget = undefined;
            btn.init(@src(), .{ .draw_focus = false }, .{
                .id_extra = tile.id,
                .expand = .both,
                .padding = R.all(0),
                .margin = R.all(0),
                .border = R.all(0),
                .corners = .all(theme.controlRadius()),
                .background = false,
                .label = .{ .text = home_t.tile_news },
            });
            btn.processEvents();
            const icon_sz = std.math.clamp(@min(inner.w, inner.h) * 0.50, 16.0, 28.0);
            components.fixedIcon(@src(), home_t.tile_news, news_icon, icon_sz, .{
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .color_text = .{ .color = if (entries.len > 0) theme.colors.accent else theme.colors.muted },
                .background = false,
            });
            const clicked = interactive and btn.clicked();
            btn.deinit();
            if (clicked) {
                result.open_reader = true;
                if (entries.len > 0) result.selected_entry_id = entries[0].id;
            }
            return result;
        },
        .strip => {
            const headline = if (entries.len > 0)
                entries[0].title
            else if (snap.phase == .loading)
                home_t.news_loading
            else if (snap.phase == .failed)
                home_t.news_failed
            else
                home_t.news_empty;
            var btn: dvui.ButtonWidget = undefined;
            btn.init(@src(), .{ .draw_focus = false }, .{
                .id_extra = tile.id,
                .expand = .both,
                .padding = R.all(0),
                .margin = R.all(0),
                .border = R.all(0),
                .corners = .all(theme.controlRadius()),
                .background = false,
                .label = .{ .text = headline },
            });
            btn.processEvents();
            {
                const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                    .expand = .both,
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
                defer row.deinit();
                components.fixedIcon(@src(), home_t.tile_news, news_icon, std.math.clamp(inner.h * 0.42, 15.0, 22.0), .{
                    .gravity_y = 0.5,
                    .margin = .{ .w = 10 },
                    .color_text = .{ .color = theme.colors.accent },
                    .background = false,
                });
                if (entries.len > 0 and entries[0].date.len > 0 and inner.w >= 240) {
                    dvui.labelNoFmt(@src(), entries[0].date, .{ .align_y = 0.5 }, .{
                        .font = theme.captionFont(),
                        .gravity_x = 1,
                        .gravity_y = 0.5,
                        .color_text = .{ .color = theme.colors.muted },
                        .padding = R.all(0),
                        .margin = .{ .x = 8 },
                        .background = false,
                    });
                }
                dvui.labelNoFmt(@src(), headline, .{ .ellipsize = true, .align_y = 0.5 }, .{
                    .font = theme.bodyFont(),
                    .color_text = .{ .color = if (entries.len > 0) theme.colors.foreground else theme.colors.muted },
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
            }
            const clicked = interactive and btn.clicked();
            btn.deinit();
            if (clicked) {
                if (entries.len > 0) {
                    result.open_reader = true;
                    result.selected_entry_id = entries[0].id;
                } else if (snap.phase == .failed) {
                    if (manager) |mgr| mgr.refresh(feed.*);
                }
            }
            return result;
        },
        .portrait_or_square, .landscape => {},
    }

    // Header row: title + feed switcher + refresh button
    {
        const header_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = .{ .h = 6 },
            .background = false,
        });
        defer header_row.deinit();

        if (interactive) {
            const expand_icon = if (@hasDecl(dvui.entypo, "resize_full_screen")) dvui.entypo.resize_full_screen else dvui.entypo.popup;
            if (drawNewsIconButton(@src(), tile.id * 4 + 3, home_t.news_expand, fmt("news-tile-expand-{d}", .{tile.id}), expand_icon)) {
                result.open_reader = true;
                if (entries.len > 0) result.selected_entry_id = entries[0].id;
            }
            const refresh_icon = if (@hasDecl(dvui.entypo, "cw")) dvui.entypo.cw else dvui.entypo.cycle;
            if (drawNewsIconButton(@src(), tile.id, home_t.news_refresh, fmt("news-tile-refresh-{d}", .{tile.id}), refresh_icon)) {
                if (manager) |mgr| mgr.refresh(feed.*);
            }
            if (inner.w >= 210) {
                if (channels.zh_minecraft_wiki and drawNewsFeedPill(@src(), tile.id * 4 + 3, home_t.news_feed_zh_wiki, feed.* == .zh_minecraft_wiki)) {
                    feed.* = .zh_minecraft_wiki;
                    if (manager) |mgr| mgr.ensureLoaded(feed.*);
                }
                if (channels.java_patch_notes and drawNewsFeedPill(@src(), tile.id * 4 + 2, home_t.news_feed_patch_notes, feed.* == .java_patch_notes)) {
                    feed.* = .java_patch_notes;
                    if (manager) |mgr| mgr.ensureLoaded(feed.*);
                }
                if (channels.official_news and drawNewsFeedPill(@src(), tile.id * 4 + 1, home_t.news_feed_official, feed.* == .official_news)) {
                    feed.* = .official_news;
                    if (manager) |mgr| mgr.ensureLoaded(feed.*);
                }
            }
        }

        dvui.labelNoFmt(@src(), home_t.tile_news, .{ .ellipsize = true, .align_y = 0.5 }, .{
            .font = if (inner.w >= 180) theme.headingFont() else theme.bodyFont(),
            .expand = .horizontal,
            .max_size_content = .width(0),
            .gravity_y = 0.5,
            .background = false,
            .padding = R.all(0),
            .margin = R.all(0),
        });
    }

    const divider = dvui.box(@src(), .{}, .{
        .expand = .horizontal,
        .min_size_content = .{ .h = 1 },
        .max_size_content = .height(1),
        .padding = R.all(0),
        .margin = .{ .h = 6 },
        .background = true,
        .color_fill = .{ .color = theme.colors.outline },
        .role = .none,
    });
    divider.deinit();

    const has_entries = entries.len > 0;
    const scroll = components.scrollArea(@src(), .{
        .vertical = if (has_entries) .auto else .none,
        .horizontal = .none,
    }, .{
        .id_extra = tile.id,
        .expand = .both,
        .background = false,
        .padding = R.all(0),
        .margin = R.all(0),
        .border = R.all(0),
    });
    const si = scroll.si;
    {
        defer scroll.deinit();

        if (!has_entries) {
            if (snap.phase == .loading) {
                dvui.labelNoFmt(@src(), home_t.news_loading, .{ .align_x = 0.5 }, .{
                    .font = theme.captionFont(),
                    .expand = .horizontal,
                    .color_text = .{ .color = theme.colors.muted },
                    .padding = .{ .y = 16, .h = 8 },
                    .margin = R.all(0),
                    .background = false,
                });
            } else if (snap.phase == .failed) {
                var retry_btn: dvui.ButtonWidget = undefined;
                retry_btn.init(@src(), .{ .draw_focus = false }, .{
                    .id_extra = tile.id,
                    .expand = .horizontal,
                    .padding = .{ .x = 10, .w = 10, .y = 12, .h = 12 },
                    .margin = .{ .y = 8 },
                    .border = R.all(1),
                    .corners = .all(theme.controlRadius()),
                    .background = true,
                    .color_fill = .{ .color = theme.colors.sidebar },
                    .color_fill_hover = .{ .color = theme.colors.selected_surface },
                    .color_fill_press = .{ .color = theme.colors.pressed_surface },
                    .color_border = .{ .color = theme.colors.outline },
                    .label = .{ .text = home_t.news_failed },
                });
                retry_btn.processEvents();
                theme.surface.buttonBackground(&retry_btn);
                dvui.labelNoFmt(@src(), home_t.news_failed, .{ .align_x = 0.5 }, .{
                    .font = theme.captionFont(),
                    .expand = .horizontal,
                    .color_text = .{ .color = theme.colors.muted },
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
                const retry_clicked = interactive and retry_btn.clicked();
                retry_btn.deinit();
                if (retry_clicked) {
                    if (manager) |mgr| mgr.refresh(feed.*);
                }
            } else {
                dvui.labelNoFmt(@src(), home_t.news_empty, .{ .align_x = 0.5 }, .{
                    .font = theme.captionFont(),
                    .expand = .horizontal,
                    .color_text = .{ .color = theme.colors.muted },
                    .padding = .{ .y = 16, .h = 8 },
                    .margin = R.all(0),
                    .background = false,
                });
            }
        } else {
            const show_thumb = inner.w >= 260;
            const thumb_draw_w: f32 = if (inner.w >= 380) 96.0 else 76.0;
            const thumb_draw_h: f32 = @round(thumb_draw_w * 9.0 / 16.0);
            for (entries, 0..) |entry, idx| {
                var item_btn: dvui.ButtonWidget = undefined;
                item_btn.init(@src(), .{ .draw_focus = false }, .{
                    .id_extra = @as(usize, tile.id) * 64 + idx,
                    .tag = fmt("news-card-{d}-{d}", .{ tile.id, idx }),
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .padding = .{ .x = 10, .w = 10, .y = 8, .h = 8 },
                    .margin = .{ .h = 6 },
                    .border = R.all(1),
                    .corners = .all(theme.controlRadius()),
                    .background = true,
                    .color_fill = .{ .color = theme.colors.sidebar },
                    .color_fill_hover = .{ .color = theme.colors.selected_surface },
                    .color_fill_press = .{ .color = theme.colors.pressed_surface },
                    .color_border = .{ .color = theme.colors.outline },
                    .label = .{ .text = entry.title },
                });
                item_btn.processEvents();
                theme.surface.buttonBackground(&item_btn);
                {
                    const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                        .expand = .horizontal,
                        .max_size_content = .width(0),
                        .padding = R.all(0),
                        .margin = R.all(0),
                        .background = false,
                    });
                    defer row.deinit();

                    const has_thumb = show_thumb and entry.image_url != null;
                    if (has_thumb) {
                        const img_box = dvui.box(@src(), .{}, .{
                            .min_size_content = .{ .w = thumb_draw_w, .h = thumb_draw_h },
                            .max_size_content = .size(.{ .w = thumb_draw_w, .h = thumb_draw_h }),
                            .gravity_y = 0.5,
                            .padding = R.all(0),
                            .margin = .{ .w = 10 },
                            .background = false,
                            .role = .none,
                        });
                        const img_rs = img_box.data().contentRectScale();
                        img_box.deinit();
                        if (img_rs.r.w > 0 and img_rs.r.h > 0) {
                            const img_corners = dvui.CornerRect.all(@min(6.0, theme.controlRadius()));
                            const bmp = if (item_btn.data().visible())
                                if (manager) |mgr| mgr.thumbnail(entry.image_url.?) else null
                            else
                                null;
                            if (bmp) |pixels| {
                                theme.surface.renderImage(.{
                                    .pixelsPMA = .{
                                        .rgba = @constCast(pixels[0..]),
                                        .width = news_manager.thumb_w,
                                        .height = news_manager.thumb_h,
                                    },
                                }, img_rs, .{
                                    .corners = img_corners,
                                }) catch {};
                            } else {
                                theme.surface.fill(img_rs, img_corners, .{ .color = theme.colors.surface });
                            }
                        }
                    }

                    const text_col = dvui.box(@src(), .{ .dir = .vertical }, .{
                        .expand = .horizontal,
                        .max_size_content = .width(0),
                        .padding = R.all(0),
                        .margin = R.all(0),
                        .background = false,
                    });
                    defer text_col.deinit();

                    const text_w = @max(40.0, inner.w - 30.0 - (if (has_thumb) thumb_draw_w + 10.0 else 0.0));

                    // Meta line: category + date
                    {
                        const meta_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                            .expand = .horizontal,
                            .max_size_content = .width(0),
                            .padding = R.all(0),
                            .margin = .{ .h = 2 },
                            .background = false,
                        });
                        defer meta_row.deinit();

                        if (entry.date.len > 0) {
                            dvui.labelNoFmt(@src(), entry.date, .{ .align_y = 0.5 }, .{
                                .font = theme.captionFont(),
                                .gravity_x = 1,
                                .gravity_y = 0.5,
                                .color_text = .{ .color = theme.colors.muted },
                                .padding = R.all(0),
                                .margin = .{ .x = 6 },
                                .background = false,
                            });
                        }
                        dvui.labelNoFmt(@src(), entry.category, .{ .ellipsize = true, .align_y = 0.5 }, .{
                            .font = theme.captionFont(),
                            .expand = .horizontal,
                            .max_size_content = .width(0),
                            .gravity_y = 0.5,
                            .color_text = .{ .color = theme.colors.accent },
                            .padding = R.all(0),
                            .margin = R.all(0),
                            .background = false,
                        });
                    }

                    const title_clamped = components.clampLines(entry.title, theme.bodyFont(), text_w, 2);
                    dvui.labelNoFmt(@src(), title_clamped, .{}, .{
                        .font = theme.bodyFont(),
                        .expand = .horizontal,
                        .max_size_content = .width(0),
                        .color_text = .{ .color = theme.colors.foreground },
                        .padding = R.all(0),
                        .margin = R.all(0),
                        .background = false,
                    });

                    if (entry.summary.len > 0 and inner.h >= 150) {
                        const summary_clamped = components.clampLines(entry.summary, theme.captionFont(), text_w, 2);
                        dvui.labelNoFmt(@src(), summary_clamped, .{}, .{
                            .font = theme.captionFont(),
                            .expand = .horizontal,
                            .max_size_content = .width(0),
                            .color_text = .{ .color = theme.colors.muted },
                            .padding = R.all(0),
                            .margin = .{ .y = 2 },
                            .background = false,
                        });
                    }
                }
                const clicked = interactive and item_btn.clicked();
                const btn_id = item_btn.data().id;
                const btn_rect = item_btn.data().borderRectScale().r;
                item_btn.deinit();
                components.tooltip(@src(), btn_id, btn_rect, home_t.news_read_article);
                if (clicked) {
                    result.open_reader = true;
                    result.selected_entry_id = entry.id;
                }
            }
        }
    }

    result.scrollable = has_entries and si.virtual_size.h > si.viewport.h + 1.0;
    return result;
}

const carousel_transition_ns: i128 = 260 * std.time.ns_per_ms;
const carousel_progress_tick_us: i32 = 33_000;

fn coverUv(box_w: f32, box_h: f32, img_w: usize, img_h: usize) dvui.Rect {
    if (box_w <= 0 or box_h <= 0 or img_w == 0 or img_h == 0) {
        return .{ .x = 0.0, .y = 0.0, .w = 1.0, .h = 1.0 };
    }
    const box_aspect = box_w / box_h;
    const img_aspect = @as(f32, @floatFromInt(img_w)) / @as(f32, @floatFromInt(img_h));
    if (box_aspect > img_aspect) {
        const v_span = img_aspect / box_aspect;
        return .{ .x = 0.0, .y = (1.0 - v_span) * 0.5, .w = 1.0, .h = v_span };
    } else if (box_aspect < img_aspect) {
        const u_span = box_aspect / img_aspect;
        return .{ .x = (1.0 - u_span) * 0.5, .y = 0.0, .w = u_span, .h = 1.0 };
    }
    return .{ .x = 0.0, .y = 0.0, .w = 1.0, .h = 1.0 };
}

fn drawCarouselCover(
    manager: ?*news_manager.Manager,
    entry: news_manager.Entry,
    rs: dvui.RectScale,
    corners: dvui.CornerRect,
    alpha: u8,
) bool {
    if (alpha == 0 or rs.r.w <= 0 or rs.r.h <= 0) return false;
    const img_url = entry.image_url orelse return false;
    const mgr = manager orelse return false;
    const mod: dvui.Color = .{ .r = 255, .g = 255, .b = 255, .a = alpha };
    if (mgr.heroImage(img_url)) |hero_pixels| {
        const uv = coverUv(rs.r.w, rs.r.h, news_manager.hero_w, news_manager.hero_h);
        theme.surface.renderImage(.{
            .pixelsPMA = .{
                .rgba = @constCast(hero_pixels[0..]),
                .width = news_manager.hero_w,
                .height = news_manager.hero_h,
            },
        }, rs, .{ .uv = uv, .corners = corners, .colormod = mod }) catch {};
        return true;
    }
    if (mgr.thumbnail(img_url)) |thumb_pixels| {
        const uv = coverUv(rs.r.w, rs.r.h, news_manager.thumb_w, news_manager.thumb_h);
        theme.surface.renderImage(.{
            .pixelsPMA = .{
                .rgba = @constCast(thumb_pixels[0..]),
                .width = news_manager.thumb_w,
                .height = news_manager.thumb_h,
            },
        }, rs, .{ .uv = uv, .corners = corners, .colormod = mod }) catch {};
    }
    return false;
}

const carousel_scrim_steps: usize = 64;
const carousel_scrim_pixels: [carousel_scrim_steps]dvui.Color.PMA = blk: {
    @setEvalBranchQuota(4000);
    var buf: [carousel_scrim_steps]dvui.Color.PMA = undefined;
    for (0..carousel_scrim_steps) |i| {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(carousel_scrim_steps - 1));
        const eased = t * t * (3.0 - 2.0 * t);
        const alpha_f = eased * 212.0;
        const a: u8 = @intFromFloat(@round(alpha_f));
        const pm = alpha_f / 255.0;
        buf[i] = .{
            .r = @intFromFloat(@round(8.0 * pm)),
            .g = @intFromFloat(@round(10.0 * pm)),
            .b = @intFromFloat(@round(14.0 * pm)),
            .a = a,
        };
    }
    break :blk buf;
};

const carousel_top_scrim_pixels: [carousel_scrim_steps]dvui.Color.PMA = blk: {
    @setEvalBranchQuota(4000);
    var buf: [carousel_scrim_steps]dvui.Color.PMA = undefined;
    for (0..carousel_scrim_steps) |i| {
        const t = 1.0 - (@as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(carousel_scrim_steps - 1)));
        const eased = t * t * (3.0 - 2.0 * t);
        const alpha_f = eased * 120.0;
        const a: u8 = @intFromFloat(@round(alpha_f));
        const pm = alpha_f / 255.0;
        buf[i] = .{
            .r = @intFromFloat(@round(8.0 * pm)),
            .g = @intFromFloat(@round(10.0 * pm)),
            .b = @intFromFloat(@round(14.0 * pm)),
            .a = a,
        };
    }
    break :blk buf;
};

fn drawCarouselScrim(rs: dvui.RectScale, radius: f32) void {
    const top_h = @min(rs.r.h * 0.30, 56.0 * rs.s);
    const top_rs: dvui.RectScale = .{
        .r = .{
            .x = rs.r.x,
            .y = rs.r.y,
            .w = rs.r.w,
            .h = top_h,
        },
        .s = rs.s,
    };
    var top_corners = dvui.CornerRect.all(radius);
    top_corners.bl = .{};
    top_corners.br = .{};
    theme.surface.renderImage(.{
        .pixelsPMA = .{
            .rgba = @constCast(carousel_top_scrim_pixels[0..]),
            .width = 1,
            .height = carousel_scrim_steps,
        },
    }, top_rs, .{ .corners = top_corners }) catch {};

    const scrim_h = rs.r.h * 0.56;
    const scrim_rs: dvui.RectScale = .{
        .r = .{
            .x = rs.r.x,
            .y = rs.r.y + rs.r.h - scrim_h,
            .w = rs.r.w,
            .h = scrim_h,
        },
        .s = rs.s,
    };
    var corners = dvui.CornerRect.all(radius);
    corners.tl = .{};
    corners.tr = .{};
    theme.surface.renderImage(.{
        .pixelsPMA = .{
            .rgba = @constCast(carousel_scrim_pixels[0..]),
            .width = 1,
            .height = carousel_scrim_steps,
        },
    }, scrim_rs, .{ .corners = corners }) catch {};
}

fn translucentColor(c: dvui.Color, alpha: u8) dvui.Color {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = alpha };
}

fn drawCarouselOverlayIconButton(
    src: std.builtin.SourceLocation,
    id_extra: usize,
    rect: R,
    tip: []const u8,
    tag: []const u8,
    icon: []const u8,
    icon_sz: f32,
) bool {
    var btn: dvui.ButtonWidget = undefined;
    btn.init(src, .{ .draw_focus = false }, .{
        .id_extra = id_extra,
        .tag = tag,
        .rect = rect,
        .padding = R.all(0),
        .margin = R.all(0),
        .border = R.all(0),
        .corners = .all(rect.h * 0.5),
        .background = true,
        .color_fill = .{ .color = theme.style.colors.transparent },
        .color_fill_hover = .{ .color = translucentColor(theme.colors.selected_surface, 185) },
        .color_fill_press = .{ .color = translucentColor(theme.colors.pressed_surface, 220) },
        .label = .{ .text = tip },
    });
    btn.processEvents();
    theme.surface.buttonBackground(&btn);
    components.fixedIcon(src, tip, icon, icon_sz, .{
        .gravity_x = 0.5,
        .gravity_y = 0.5,
        .color_text = .{ .color = if (btn.hovered() or btn.pressed()) dvui.Color.white else .{ .r = 255, .g = 255, .b = 255, .a = 215 } },
        .background = false,
    });
    const clicked = btn.clicked();
    const btn_id = btn.data().id;
    const btn_rect = btn.data().borderRectScale().r;
    btn.deinit();
    components.tooltip(src, btn_id, btn_rect, tip);
    return clicked;
}

fn advanceCarousel(state: *tiles_state.CarouselTileState, target: usize, now_ns: i128) void {
    if (state.index == target) {
        state.last_advance_ns = now_ns;
        return;
    }
    state.prev_index = state.index;
    state.index = target;
    state.transition_start_ns = now_ns;
    state.last_advance_ns = now_ns;
    dvui.refresh(null, @src(), null);
}

pub fn drawNewsCarouselTile(
    tile: home_tiles.Tile,
    rect: R,
    manager: ?*news_manager.Manager,
    state: *tiles_state.CarouselTileState,
    channels: home_tiles.NewsChannels,
    max_slides: u8,
    interval_sec: u8,
    interactive: bool,
) NewsTileResult {
    var result: NewsTileResult = .{};
    const feeds = [_]news_manager.Feed{ .official_news, .java_patch_notes, .zh_minecraft_wiki };
    var snaps: [3]news_manager.FeedSnapshot = @splat(.{});
    var any_loading = false;
    var any_failed = false;
    for (feeds) |f| {
        if (!f.isEnabled(channels)) continue;
        if (manager) |mgr| {
            mgr.ensureLoaded(f);
            snaps[@backingInt(f)] = mgr.snapshot(f);
        }
        const phase = snaps[@backingInt(f)].phase;
        if (phase == .loading) any_loading = true;
        if (phase == .failed) any_failed = true;
    }

    const arena = dvui.currentWindow().arena();
    const slides = news_manager.mergeFeedEntries(arena, snaps, channels, max_slides) catch &.{};
    if (slides.len > 0) {
        if (state.index >= slides.len) state.index = 0;
        if (state.prev_index >= slides.len) state.prev_index = state.index;
    } else {
        state.index = 0;
        state.prev_index = 0;
    }

    const shape = classifyShape(tile, rect);
    const home_t = i18n.t().home;
    const carousel_icon = if (@hasDecl(dvui.entypo, "images")) dvui.entypo.images else if (@hasDecl(dvui.entypo, "image")) dvui.entypo.image else dvui.entypo.text_document;

    const pad: f32 = switch (shape) {
        .micro => @max(4.0, @min(8.0, @min(rect.w, rect.h) * 0.10)),
        .strip => @max(8.0, @min(12.0, rect.h * 0.16)),
        .portrait_or_square, .landscape => 0.0,
    };

    const card = theme.panel(@src(), .{ .dir = .vertical }, .{
        .id_extra = tile.id,
        .tag = fmt("home-tile-{d}", .{tile.id}),
        .rect = rect,
        .padding = R.all(pad),
        .margin = R.all(0),
        .border = R.all(1),
        .corners = .all(theme.cardRadius()),
        .background = true,
        .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_border = .{ .color = theme.colors.control_outline },
    });
    defer card.deinit();

    theme.pushSuppressBackdrop();
    defer theme.popSuppressBackdrop();

    const inner = card.data().contentRect();

    switch (shape) {
        .micro => {
            var btn: dvui.ButtonWidget = undefined;
            btn.init(@src(), .{ .draw_focus = false }, .{
                .id_extra = tile.id,
                .expand = .both,
                .padding = R.all(0),
                .margin = R.all(0),
                .border = R.all(0),
                .corners = .all(theme.controlRadius()),
                .background = false,
                .label = .{ .text = home_t.tile_news_carousel },
            });
            btn.processEvents();
            const icon_sz = std.math.clamp(@min(inner.w, inner.h) * 0.50, 16.0, 28.0);
            components.fixedIcon(@src(), home_t.tile_news_carousel, carousel_icon, icon_sz, .{
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .color_text = .{ .color = if (slides.len > 0) theme.colors.accent else theme.colors.muted },
                .background = false,
            });
            const clicked = interactive and btn.clicked();
            btn.deinit();
            if (clicked) {
                result.open_reader = true;
                if (slides.len > 0) {
                    result.selected_feed = slides[state.index].feed;
                    result.selected_entry_id = slides[state.index].entry.id;
                }
            }
            return result;
        },
        .strip => {
            const headline = if (slides.len > 0)
                slides[state.index].entry.title
            else if (any_loading)
                home_t.news_loading
            else if (any_failed)
                home_t.news_failed
            else
                home_t.news_empty;
            var btn: dvui.ButtonWidget = undefined;
            btn.init(@src(), .{ .draw_focus = false }, .{
                .id_extra = tile.id,
                .expand = .both,
                .padding = R.all(0),
                .margin = R.all(0),
                .border = R.all(0),
                .corners = .all(theme.controlRadius()),
                .background = false,
                .label = .{ .text = headline },
            });
            btn.processEvents();
            {
                const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                    .expand = .both,
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
                defer row.deinit();
                components.fixedIcon(@src(), home_t.tile_news_carousel, carousel_icon, std.math.clamp(inner.h * 0.42, 15.0, 22.0), .{
                    .gravity_y = 0.5,
                    .margin = .{ .w = 10 },
                    .color_text = .{ .color = theme.colors.accent },
                    .background = false,
                });
                dvui.labelNoFmt(@src(), headline, .{ .ellipsize = true, .align_y = 0.5 }, .{
                    .font = theme.bodyFont(),
                    .color_text = .{ .color = if (slides.len > 0) theme.colors.foreground else theme.colors.muted },
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
            }
            const clicked = interactive and btn.clicked();
            btn.deinit();
            if (clicked) {
                if (slides.len > 0) {
                    result.open_reader = true;
                    result.selected_feed = slides[state.index].feed;
                    result.selected_entry_id = slides[state.index].entry.id;
                } else if (any_failed) {
                    if (manager) |mgr| {
                        for (feeds) |f| {
                            if (f.isEnabled(channels)) mgr.refresh(f);
                        }
                    }
                }
            }
            return result;
        },
        .portrait_or_square, .landscape => {},
    }

    if (slides.len == 0) {
        const empty_box = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .padding = R.all(14),
            .margin = R.all(0),
            .background = false,
        });
        defer empty_box.deinit();
        if (any_loading) {
            dvui.labelNoFmt(@src(), home_t.news_loading, .{ .align_x = 0.5 }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.muted },
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
        } else if (any_failed) {
            var retry_btn: dvui.ButtonWidget = undefined;
            retry_btn.init(@src(), .{ .draw_focus = false }, .{
                .id_extra = tile.id,
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .padding = .{ .x = 12, .w = 12, .y = 8, .h = 8 },
                .margin = R.all(0),
                .border = R.all(1),
                .corners = .all(theme.controlRadius()),
                .background = true,
                .color_fill = .{ .color = theme.colors.sidebar },
                .color_fill_hover = .{ .color = theme.colors.selected_surface },
                .color_fill_press = .{ .color = theme.colors.pressed_surface },
                .color_border = .{ .color = theme.colors.outline },
                .label = .{ .text = home_t.news_failed },
            });
            retry_btn.processEvents();
            theme.surface.buttonBackground(&retry_btn);
            dvui.labelNoFmt(@src(), home_t.news_failed, .{ .align_x = 0.5 }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.muted },
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            const retry_clicked = interactive and retry_btn.clicked();
            retry_btn.deinit();
            if (retry_clicked) {
                if (manager) |mgr| {
                    for (feeds) |f| {
                        if (f.isEnabled(channels)) mgr.refresh(f);
                    }
                }
            }
        } else {
            dvui.labelNoFmt(@src(), home_t.news_empty, .{ .align_x = 0.5 }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.muted },
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
        }
        return result;
    }

    const now_ns = dvui.frameTimeNS();
    const bg_rs = theme.surface.innerFillRect(card.data().borderRectScale(), card.data().contentRectScale(), card.data().options.cornersGet(), card.data().options.borderGet());
    const mouse_phys = dvui.currentWindow().mouse_pt;
    const hovered = interactive and bg_rs.r.contains(mouse_phys);
    const interval_ns: i128 = @as(i128, interval_sec) * std.time.ns_per_s;
    const autoplay_active = interval_sec > 0 and slides.len > 1;

    if (state.last_advance_ns == 0) {
        state.last_advance_ns = now_ns;
    }
    if (state.last_frame_ns == 0) {
        state.last_frame_ns = now_ns;
    }
    const frame_dt = @max(now_ns - state.last_frame_ns, 0);
    state.last_frame_ns = now_ns;

    var auto_progress: f32 = 1.0;
    if (autoplay_active) {
        if (hovered or !interactive) {
            // Freeze elapsed progress while hovered or non-interactive.
            state.last_advance_ns = @min(now_ns, state.last_advance_ns + frame_dt);
            const elapsed = @max(now_ns - state.last_advance_ns, 0);
            auto_progress = std.math.clamp(@as(f32, @floatFromInt(elapsed)) / @as(f32, @floatFromInt(interval_ns)), 0.0, 1.0);
        } else {
            const elapsed = @max(now_ns - state.last_advance_ns, 0);
            if (elapsed >= interval_ns) {
                const next_idx = (state.index + 1) % slides.len;
                advanceCarousel(state, next_idx, now_ns);
                auto_progress = 0.0;
            } else {
                auto_progress = std.math.clamp(@as(f32, @floatFromInt(elapsed)) / @as(f32, @floatFromInt(interval_ns)), 0.0, 1.0);
                const remaining_ns = interval_ns - elapsed;
                const remaining_us: i32 = @intCast(@min(@max(@divTrunc(remaining_ns, std.time.ns_per_us), 16_000), carousel_progress_tick_us));
                dvui.timer(card.data().id.update("carousel-auto"), remaining_us);
            }
        }
    } else {
        state.last_advance_ns = now_ns;
    }

    var fade_t: f32 = 1.0;
    if (state.transition_start_ns > 0 and state.prev_index != state.index) {
        const dt = now_ns - state.transition_start_ns;
        if (dt < carousel_transition_ns) {
            const raw = @as(f32, @floatFromInt(@max(dt, 0))) / @as(f32, @floatFromInt(carousel_transition_ns));
            fade_t = raw * raw * (3.0 - 2.0 * raw);
            dvui.refresh(null, @src(), null);
        } else {
            state.transition_start_ns = 0;
            state.prev_index = state.index;
        }
    }

    const inner_radius = @max(0.0, theme.cardRadius() - 1.0);
    const cover_corners = dvui.CornerRect.all(inner_radius);
    const current = slides[state.index];

    if (fade_t < 1.0 and state.prev_index < slides.len) {
        _ = drawCarouselCover(manager, slides[state.prev_index].entry, bg_rs, cover_corners, 255);
    }
    const cur_alpha: u8 = @intFromFloat(@round(std.math.clamp(fade_t, 0.0, 1.0) * 255.0));
    const cur_hero_ready = drawCarouselCover(manager, current.entry, bg_rs, cover_corners, cur_alpha);

    // Prefetch next slide's hero cover once the current slide's hero is cached.
    if (cur_hero_ready and slides.len > 1) {
        if (manager) |mgr| {
            const next_slide = slides[(state.index + 1) % slides.len];
            if (next_slide.entry.image_url) |next_url| {
                _ = mgr.heroImage(next_url);
            }
        }
    }

    drawCarouselScrim(bg_rs, inner_radius);

    // Overlay controls are processed before the full-card click button so they claim clicks cleanly.
    var control_clicked = false;
    const show_dots = slides.len > 1 and inner.w >= 110;
    const dot_h: f32 = 6.0;
    const dot_active_w: f32 = 18.0;
    const dot_gap: f32 = 6.0;
    const dots_bottom_pad: f32 = 10.0;

    if (show_dots) {
        const total_dots_w = @as(f32, @floatFromInt(slides.len - 1)) * (dot_h + dot_gap) + dot_active_w;
        var dot_x = (inner.w - total_dots_w) * 0.5;
        const dot_y = @max(0.0, inner.h - dots_bottom_pad - dot_h);
        for (0..slides.len) |i| {
            const active = i == state.index;
            const w = if (active) dot_active_w else dot_h;
            const hit_pad: f32 = 4.0;
            var dot_btn: dvui.ButtonWidget = undefined;
            dot_btn.init(@src(), .{ .draw_focus = false }, .{
                .id_extra = @as(usize, tile.id) * 32 + i,
                .tag = fmt("news-carousel-dot-{d}-{d}", .{ tile.id, i }),
                .rect = .{
                    .x = dot_x - hit_pad * 0.5,
                    .y = @max(0.0, dot_y - hit_pad),
                    .w = w + hit_pad,
                    .h = dot_h + hit_pad * 2.0,
                },
                .padding = R.all(0),
                .margin = R.all(0),
                .border = R.all(0),
                .background = false,
                .label = .{ .text = slides[i].entry.title },
            });
            dot_btn.processEvents();
            const dot_rs_parent = dot_btn.data().contentRectScale();
            const pill_rs: dvui.RectScale = .{
                .r = .{
                    .x = dot_rs_parent.r.x + (hit_pad * 0.5) * dot_rs_parent.s,
                    .y = dot_rs_parent.r.y + hit_pad * dot_rs_parent.s,
                    .w = w * dot_rs_parent.s,
                    .h = dot_h * dot_rs_parent.s,
                },
                .s = dot_rs_parent.s,
            };
            if (active and autoplay_active) {
                theme.surface.fill(pill_rs, dvui.CornerRect.all(dot_h * 0.5), .{ .color = .{ .r = 255, .g = 255, .b = 255, .a = 95 } });
                const fill_w = @max(dot_h, w * auto_progress) * dot_rs_parent.s;
                const fill_rs: dvui.RectScale = .{
                    .r = .{
                        .x = pill_rs.r.x,
                        .y = pill_rs.r.y,
                        .w = @min(fill_w, pill_rs.r.w),
                        .h = pill_rs.r.h,
                    },
                    .s = pill_rs.s,
                };
                theme.surface.fill(fill_rs, dvui.CornerRect.all(dot_h * 0.5), .{ .color = dvui.Color.white });
            } else {
                const dot_color: dvui.Color = if (active)
                    dvui.Color.white
                else if (dot_btn.hovered())
                    .{ .r = 255, .g = 255, .b = 255, .a = 200 }
                else
                    .{ .r = 255, .g = 255, .b = 255, .a = 115 };
                theme.surface.fill(pill_rs, dvui.CornerRect.all(dot_h * 0.5), .{ .color = dot_color });
            }
            const clicked = interactive and dot_btn.clicked();
            dot_btn.deinit();
            if (clicked) {
                control_clicked = true;
                advanceCarousel(state, i, now_ns);
            }
            dot_x += w + dot_gap;
        }
    }

    if (hovered) {
        const top_btn_sz: f32 = 24.0;
        const top_margin: f32 = 10.0;
        if (inner.w >= 140) {
            const expand_icon = if (@hasDecl(dvui.entypo, "resize_full_screen")) dvui.entypo.resize_full_screen else dvui.entypo.popup;
            const expand_rect: R = .{
                .x = @max(0.0, inner.w - top_margin - top_btn_sz),
                .y = top_margin,
                .w = top_btn_sz,
                .h = top_btn_sz,
            };
            if (drawCarouselOverlayIconButton(@src(), @as(usize, tile.id) * 4 + 1, expand_rect, home_t.news_expand, fmt("news-carousel-expand-{d}", .{tile.id}), expand_icon, 13.0)) {
                control_clicked = true;
                result.open_reader = true;
                result.selected_feed = current.feed;
                result.selected_entry_id = current.entry.id;
            }
            const refresh_icon = if (@hasDecl(dvui.entypo, "cw")) dvui.entypo.cw else dvui.entypo.cycle;
            const refresh_rect: R = .{
                .x = @max(0.0, expand_rect.x - 6.0 - top_btn_sz),
                .y = top_margin,
                .w = top_btn_sz,
                .h = top_btn_sz,
            };
            if (drawCarouselOverlayIconButton(@src(), @as(usize, tile.id) * 4 + 2, refresh_rect, home_t.news_refresh, fmt("news-carousel-refresh-{d}", .{tile.id}), refresh_icon, 13.0)) {
                control_clicked = true;
                if (manager) |mgr| {
                    for (feeds) |f| {
                        if (f.isEnabled(channels)) mgr.refresh(f);
                    }
                }
            }
        }

        if (slides.len > 1 and inner.w >= 160 and inner.h >= 110) {
            const arrow_sz: f32 = 30.0;
            const arrow_y = (inner.h - arrow_sz) * 0.44;
            const left_rect: R = .{ .x = 10.0, .y = arrow_y, .w = arrow_sz, .h = arrow_sz };
            const right_rect: R = .{ .x = @max(0.0, inner.w - 10.0 - arrow_sz), .y = arrow_y, .w = arrow_sz, .h = arrow_sz };
            if (drawCarouselOverlayIconButton(@src(), @as(usize, tile.id) * 4 + 3, left_rect, home_t.news_carousel_prev, fmt("news-carousel-prev-{d}", .{tile.id}), dvui.entypo.chevron_left, 16.0)) {
                control_clicked = true;
                const prev_idx = (state.index + slides.len - 1) % slides.len;
                advanceCarousel(state, prev_idx, now_ns);
            }
            if (drawCarouselOverlayIconButton(@src(), @as(usize, tile.id) * 4 + 4, right_rect, home_t.news_carousel_next, fmt("news-carousel-next-{d}", .{tile.id}), dvui.entypo.chevron_right, 16.0)) {
                control_clicked = true;
                const next_idx = (state.index + 1) % slides.len;
                advanceCarousel(state, next_idx, now_ns);
            }
        }
    }

    // Minimal top-left channel badge.
    if (inner.w >= 140 and inner.h >= 100) {
        const badge_text = switch (current.feed) {
            .official_news => home_t.news_badge_official,
            .java_patch_notes => home_t.news_badge_patch_notes,
            .zh_minecraft_wiki => home_t.news_badge_zh_wiki,
        };
        const badge_font = theme.captionFont();
        const badge_sz = badge_font.textSize(badge_text);
        const badge_pad_x: f32 = 8.0;
        const badge_pad_y: f32 = 3.0;
        const badge_w = @min(badge_sz.w + badge_pad_x * 2.0, inner.w * 0.48);
        const badge_h = badge_sz.h + badge_pad_y * 2.0;
        const badge_box = dvui.box(@src(), .{}, .{
            .rect = .{ .x = 10.0, .y = 10.0, .w = badge_w, .h = badge_h },
            .padding = .{ .x = badge_pad_x, .w = badge_pad_x, .y = badge_pad_y, .h = badge_pad_y },
            .margin = R.all(0),
            .border = R.all(0),
            .corners = .all(badge_h * 0.5),
            .background = false,
            .role = .none,
        });
        const badge_rs = badge_box.data().borderRectScale();
        const badge_corners = dvui.CornerRect.all(badge_h * 0.5);
        theme.surface.fill(badge_rs, badge_corners, .{ .color = .{ .r = 14, .g = 16, .b = 20, .a = 105 } });
        dvui.labelNoFmt(@src(), badge_text, .{ .ellipsize = true, .align_y = 0.5 }, .{
            .font = badge_font,
            .color_text = .{ .color = .{ .r = 255, .g = 255, .b = 255, .a = 235 } },
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        badge_box.deinit();
    }

    // Title overlay at bottom-left above the pagination dots.
    const title_pad_x: f32 = 14.0;
    const title_bottom_reserve: f32 = if (show_dots) dots_bottom_pad + dot_h + 8.0 else 12.0;
    const title_w = @max(40.0, inner.w - title_pad_x * 2.0);
    const title_font = if (inner.w >= 260 and inner.h >= 150) theme.headingFont() else theme.bodyFont();
    const max_title_lines: usize = if (inner.h >= 140) 2 else 1;
    const clamped_title = components.clampLines(current.entry.title, title_font, title_w, max_title_lines);
    const title_size = title_font.textSize(clamped_title);
    const title_h = @min(title_size.h + 4.0, inner.h * 0.45);
    const title_y = @max(8.0, inner.h - title_bottom_reserve - title_h);
    dvui.labelNoFmt(@src(), clamped_title, .{}, .{
        .rect = .{ .x = title_pad_x, .y = title_y, .w = title_w, .h = title_h },
        .font = title_font,
        .color_text = .{ .color = dvui.Color.white },
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });

    // Full-card click target (runs after overlay controls so their clicks are already handled).
    var cover_btn: dvui.ButtonWidget = undefined;
    cover_btn.init(@src(), .{ .draw_focus = false }, .{
        .id_extra = tile.id,
        .tag = fmt("news-carousel-open-{d}", .{tile.id}),
        .rect = .{ .x = 0, .y = 0, .w = inner.w, .h = inner.h },
        .padding = R.all(0),
        .margin = R.all(0),
        .border = R.all(0),
        .background = false,
        .label = .{ .text = current.entry.title },
    });
    cover_btn.processEvents();
    const cover_clicked = interactive and !control_clicked and cover_btn.clicked();
    cover_btn.deinit();
    if (cover_clicked) {
        result.open_reader = true;
        result.selected_feed = current.feed;
        result.selected_entry_id = current.entry.id;
    }

    return result;
}

pub fn drawUpdateTile(
    tile: home_tiles.Tile,
    rect: R,
    manager: ?*update_manager.Manager,
    tile_channel: home_tiles.UpdateChannel,
    enabled: bool,
) bool {
    if (manager) |mgr| mgr.ensureIndex();

    const home_t = i18n.t().home;
    const ch: update_manifest.Channel = switch (tile_channel) {
        .stable => .stable,
        .dev => .dev,
    };
    const ch_label = switch (tile_channel) {
        .stable => home_t.update_channel_stable,
        .dev => home_t.update_channel_dev,
    };
    const current = update_manifest.currentBuild();
    const cur_ver = if (current.release_tag.len > 0) current.release_tag else fmt("v{s}", .{current.version});

    const StatusKind = enum { checking, failed, up_to_date, available };
    var status_kind: StatusKind = .up_to_date;
    var status_text: []const u8 = home_t.update_up_to_date;
    var featured_entry: ?update_manifest.ReleaseEntry = null;

    if (manager) |mgr| {
        const rels = mgr.releases();
        if (rels.len == 0) {
            switch (mgr.index_phase) {
                .loading => {
                    status_kind = .checking;
                    status_text = home_t.update_checking;
                },
                .failed => {
                    status_kind = .failed;
                    status_text = home_t.update_failed;
                },
                else => {},
            }
        } else {
            switch (mgr.evaluateChannel(ch)) {
                .update_available => |latest| {
                    status_kind = .available;
                    status_text = fmt("{s} {s}", .{ home_t.update_available, latest.tag });
                    featured_entry = latest;
                },
                .up_to_date => {
                    for (rels) |entry| {
                        if (!update_manifest.entryMatchesChannel(entry, ch)) continue;
                        if (featured_entry) |existing| {
                            if (update_manifest.compareVersions(entry.version, existing.version) == .gt) {
                                featured_entry = entry;
                            }
                        } else {
                            featured_entry = entry;
                        }
                    }
                },
            }
        }
    }

    const lang = @tagName(i18n.active());
    const summary_text: []const u8 = if (featured_entry) |entry| std.mem.trim(u8, entry.summaryFor(lang), " \t\r\n") else "";

    const accent_color: dvui.Color = switch (status_kind) {
        .available => theme.colors.accent,
        .failed => theme.colors.danger,
        .checking, .up_to_date => theme.colors.muted,
    };
    const icon = featureMeta(.update).icon;
    const shape = classifyShape(tile, rect);
    const pad = tilePadding(shape, rect);

    var btn: dvui.ButtonWidget = undefined;
    btn.init(@src(), .{ .draw_focus = false, .grayed = !enabled }, .{
        .id_extra = tile.id,
        .tag = fmt("home-tile-{d}", .{tile.id}),
        .rect = rect,
        .padding = R.all(pad),
        .margin = R.all(0),
        .border = R.all(1),
        .corners = .all(theme.cardRadius()),
        .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_border = .{ .color = if (status_kind == .available) theme.colors.accent else theme.colors.control_outline },
        .label = .{ .text = home_t.tile_update },
    });
    defer btn.deinit();
    components.buttonState(&btn, enabled, true);

    const inner = btn.data().contentRect();
    switch (shape) {
        .micro => {
            const icon_sz = std.math.clamp(@min(inner.w, inner.h) * 0.56, 18.0, 34.0);
            components.fixedIcon(@src(), "update", icon, icon_sz, .{
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .color_text = .{ .color = if (status_kind == .available) theme.colors.accent else theme.colors.foreground },
                .background = false,
            });
        },
        .strip => {
            const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .both,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer row.deinit();

            const icon_sz = std.math.clamp(inner.h * 0.45, 18.0, 26.0);
            components.fixedIcon(@src(), "update", icon, icon_sz, .{
                .gravity_y = 0.5,
                .margin = .{ .w = 10 },
                .color_text = .{ .color = if (status_kind == .available) theme.colors.accent else theme.colors.foreground },
                .background = false,
            });

            const col = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .max_size_content = .width(0),
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer col.deinit();

            dvui.labelNoFmt(@src(), fmt("{s} · {s}", .{ home_t.tile_update, ch_label }), .{ .ellipsize = true }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.muted },
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            dvui.labelNoFmt(@src(), status_text, .{ .ellipsize = true }, .{
                .font = theme.bodyFont(),
                .color_text = .{ .color = if (status_kind == .available) theme.colors.accent else if (status_kind == .failed) theme.colors.danger else theme.colors.foreground },
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            if (summary_text.len > 0 and inner.h >= 54) {
                dvui.labelNoFmt(@src(), summary_text, .{ .ellipsize = true }, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = theme.colors.muted },
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .padding = R.all(0),
                    .margin = .{ .y = 1 },
                    .background = false,
                });
            }
        },
        .portrait_or_square, .landscape => {
            const stack = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .both,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer stack.deinit();

            {
                const hdr = dvui.box(@src(), .{ .dir = .horizontal }, .{
                    .expand = .horizontal,
                    .padding = R.all(0),
                    .margin = .{ .h = 6 },
                    .background = false,
                });
                defer hdr.deinit();

                components.fixedIcon(@src(), "update", icon, 18.0, .{
                    .gravity_y = 0.5,
                    .margin = .{ .w = 6 },
                    .color_text = .{ .color = if (status_kind == .available) theme.colors.accent else theme.colors.foreground },
                    .background = false,
                });
                dvui.labelNoFmt(@src(), home_t.tile_update, .{ .ellipsize = true }, .{
                    .font = theme.bodyFont(),
                    .color_text = .{ .color = theme.colors.foreground },
                    .expand = .horizontal,
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
                dvui.labelNoFmt(@src(), ch_label, .{}, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = accent_color },
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
            }

            const status_font = if (inner.w >= 180) theme.headingFont() else theme.bodyFont();
            dvui.labelNoFmt(@src(), status_text, .{ .ellipsize = true }, .{
                .font = status_font,
                .color_text = .{ .color = if (status_kind == .available) theme.colors.accent else if (status_kind == .failed) theme.colors.danger else theme.colors.foreground },
                .max_size_content = .width(inner.w),
                .padding = R.all(0),
                .margin = .{ .h = 4 },
                .background = false,
            });

            dvui.labelNoFmt(@src(), cur_ver, .{ .ellipsize = true }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.muted },
                .max_size_content = .width(inner.w),
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });

            const header_used_h: f32 = 24.0 + status_font.textSize("Ag").h + 4.0 + theme.captionFont().textSize("Ag").h;
            var rem_h: f32 = inner.h - header_used_h;

            if (summary_text.len > 0 and rem_h >= 24.0) {
                const summary_font = theme.bodyFont();
                const summary_line_h = @max(16.0, summary_font.textSize("Ag").h + 2.0);
                const max_summary_lines: usize = if (rem_h >= summary_line_h * 2.0 + 12.0) 2 else 1;
                const clamped_summary = components.clampLines(summary_text, summary_font, inner.w, max_summary_lines);
                dvui.labelNoFmt(@src(), clamped_summary, .{}, .{
                    .font = summary_font,
                    .color_text = .{ .color = theme.colors.foreground },
                    .max_size_content = .width(inner.w),
                    .padding = R.all(0),
                    .margin = .{ .y = 6 },
                    .background = false,
                });
                rem_h -= summary_font.textSize(clamped_summary).h + 6.0;
            }

            if (featured_entry) |entry| {
                if (manager) |mgr| {
                    const notes_font = theme.captionFont();
                    const notes_line_h = @max(14.0, notes_font.textSize("Ag").h + 2.0);
                    if (inner.w >= 160.0 and rem_h >= notes_line_h * 2.0 + 6.0) {
                        mgr.ensureNotes(entry, lang);
                        const notes_snap = mgr.notesFor(entry, lang);
                        switch (notes_snap.phase) {
                            .ready => {
                                if (notes_snap.notes) |n| {
                                    const raw_body = std.mem.trim(u8, n.body, " \t\r\n");
                                    if (raw_body.len > 0 and !std.mem.eql(u8, raw_body, summary_text)) {
                                        const max_notes_lines: usize = @intFromFloat(@max(1.0, @floor((rem_h - 6.0) / notes_line_h)));
                                        const clamped_notes = components.clampLines(raw_body, notes_font, inner.w, max_notes_lines);
                                        dvui.labelNoFmt(@src(), clamped_notes, .{}, .{
                                            .font = notes_font,
                                            .color_text = .{ .color = theme.colors.muted },
                                            .max_size_content = .width(inner.w),
                                            .padding = R.all(0),
                                            .margin = .{ .y = 6 },
                                            .background = false,
                                        });
                                    }
                                }
                            },
                            .loading => {
                                dvui.labelNoFmt(@src(), home_t.update_loading_notes, .{ .ellipsize = true }, .{
                                    .font = notes_font,
                                    .color_text = .{ .color = theme.colors.muted },
                                    .max_size_content = .width(inner.w),
                                    .padding = R.all(0),
                                    .margin = .{ .y = 6 },
                                    .background = false,
                                });
                            },
                            else => {},
                        }
                    }
                }
            }
        },
    }

    return btn.clicked();
}
