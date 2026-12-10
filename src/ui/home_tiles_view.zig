//! Full-home fixed 6x4 paged tile workspace, blank-area "Add Tile" context menu,
//! per-page launch combo bindings, and Quick Launch tile configuration modal.
const std = @import("std");
const dvui = @import("dvui");
const config = @import("../core/config.zig");
const home_tiles = config.home_tiles;
const instances = @import("../core/instances.zig");
const launch_core = @import("../core/minecraft/launch.zig");
const launch = @import("../application/game_launch.zig");
const accounts_manager = @import("../application/accounts_manager.zig");
const server_manager = @import("../application/server_manager.zig");
const worlds_manager = @import("../application/worlds_manager.zig");
const avatar_manager = @import("avatar_manager.zig");
const avatar_image = @import("avatar_image.zig");
const accounts_view = @import("accounts_view.zig");
const game_selection_view = @import("game_selection_view.zig");
const picker_overlays = @import("picker_overlays.zig");
const components = @import("components.zig");
const theme = @import("theme.zig");
const i18n = @import("i18n.zig");
const state = @import("model.zig");
const R = dvui.Rect;

const fmt = components.fmt;

pub const LaunchTarget = struct {
    account_id: ?[]const u8 = null,
    instance_id: ?[]const u8 = null,
    server_id: ?[]const u8 = null,
    world_folder: ?[]const u8 = null,
};

pub const OwnedLaunchTarget = struct {
    account_buf: [200]u8 = undefined,
    account_len: usize = 0,
    instance_buf: [200]u8 = undefined,
    instance_len: usize = 0,
    server_buf: [200]u8 = undefined,
    server_len: usize = 0,
    world_buf: [200]u8 = undefined,
    world_len: usize = 0,

    pub fn from(target: LaunchTarget) OwnedLaunchTarget {
        var out: OwnedLaunchTarget = .{};
        out.account_len = copyOpt(&out.account_buf, target.account_id);
        out.instance_len = copyOpt(&out.instance_buf, target.instance_id);
        out.server_len = copyOpt(&out.server_buf, target.server_id);
        out.world_len = copyOpt(&out.world_buf, target.world_folder);
        return out;
    }

    pub fn slice(self: *const OwnedLaunchTarget) LaunchTarget {
        return .{
            .account_id = if (self.account_len > 0) self.account_buf[0..self.account_len] else null,
            .instance_id = if (self.instance_len > 0) self.instance_buf[0..self.instance_len] else null,
            .server_id = if (self.server_len > 0) self.server_buf[0..self.server_len] else null,
            .world_folder = if (self.world_len > 0) self.world_buf[0..self.world_len] else null,
        };
    }
};

pub const ActivePicker = union(enum) {
    none,
    page_account: usize,
    page_game: usize,
    page_world: usize,
    ql_account,
    ql_game,
    ql_world,
};

pub const QuickLaunchEditor = struct {
    open: bool = false,
    editing_tile_id: ?u32 = null,
    target_page: usize = 0,
    target_col: ?u8 = null,
    target_row: ?u8 = null,
    label_buf: [128]u8 = @splat(0),
    label_len: usize = 0,
    account_buf: [200]u8 = undefined,
    account_len: usize = 0,
    instance_buf: [200]u8 = undefined,
    instance_len: usize = 0,
    server_buf: [200]u8 = undefined,
    server_len: usize = 0,
    world_buf: [200]u8 = undefined,
    world_len: usize = 0,

    pub fn openNew(self: *QuickLaunchEditor, page: usize, col: ?u8, row: ?u8, defaults: LaunchTarget) void {
        self.* = .{
            .open = true,
            .editing_tile_id = null,
            .target_page = page,
            .target_col = col,
            .target_row = row,
        };
        self.account_len = copyOpt(&self.account_buf, defaults.account_id);
        self.instance_len = copyOpt(&self.instance_buf, defaults.instance_id);
        self.server_len = copyOpt(&self.server_buf, defaults.server_id);
        self.world_len = copyOpt(&self.world_buf, defaults.world_folder);
    }

    pub fn openExisting(self: *QuickLaunchEditor, page: usize, tile: home_tiles.Tile) void {
        self.* = .{
            .open = true,
            .editing_tile_id = tile.id,
            .target_page = page,
            .target_col = tile.col,
            .target_row = tile.row,
        };
        if (tile.quick_launch) |ql| {
            self.label_len = copyOpt(&self.label_buf, ql.label);
            self.account_len = copyOpt(&self.account_buf, ql.account_id);
            self.instance_len = copyOpt(&self.instance_buf, ql.instance_id);
            self.server_len = copyOpt(&self.server_buf, ql.server_id);
            self.world_len = copyOpt(&self.world_buf, ql.world_folder);
        }
    }

    fn accountId(self: *const QuickLaunchEditor) ?[]const u8 {
        return if (self.account_len > 0) self.account_buf[0..self.account_len] else null;
    }

    fn instanceId(self: *const QuickLaunchEditor) ?[]const u8 {
        return if (self.instance_len > 0) self.instance_buf[0..self.instance_len] else null;
    }

    fn serverId(self: *const QuickLaunchEditor) ?[]const u8 {
        return if (self.server_len > 0) self.server_buf[0..self.server_len] else null;
    }

    fn worldFolder(self: *const QuickLaunchEditor) ?[]const u8 {
        return if (self.world_len > 0) self.world_buf[0..self.world_len] else null;
    }
};

pub const DragMode = enum { none, pending_move, moving, resizing };

pub const TileDrag = struct {
    mode: DragMode = .none,
    tile_id: u32 = 0,
    start_mouse_nat: dvui.Point = .{},
    current_mouse_nat: dvui.Point = .{},
    origin_col: u8 = 0,
    origin_row: u8 = 0,
    origin_w: u8 = 1,
    origin_h: u8 = 1,
    preview: ?home_tiles.PlacementPreview = null,
    suppress_click_tile_id: ?u32 = null,

    pub fn isDragging(self: *const TileDrag) bool {
        return self.mode == .moving or self.mode == .resizing;
    }

    pub fn reset(self: *TileDrag) void {
        self.mode = .none;
        self.tile_id = 0;
        self.preview = null;
    }
};

pub const Ui = struct {
    current_page: usize = 0,
    anim_offset: f32 = 0,
    active_picker: ActivePicker = .none,
    ql_editor: QuickLaunchEditor = .{},
    drag: TileDrag = .{},
    pending_launch: ?OwnedLaunchTarget = null,
    waiting_account_switch: bool = false,
    instances_expanded: bool = true,
    servers_expanded: bool = true,

    pub fn isAccountPickerOpen(self: *const Ui) bool {
        return self.active_picker == .page_account or self.active_picker == .ql_account;
    }

    pub fn isGamePickerOpen(self: *const Ui) bool {
        return self.active_picker == .page_game or self.active_picker == .ql_game;
    }

    pub fn isWorldPickerOpen(self: *const Ui) bool {
        return self.active_picker == .page_world or self.active_picker == .ql_world;
    }

    pub fn goToPage(self: *Ui, target: usize, page_count: usize) void {
        if (page_count == 0) return;
        const clamped = @min(target, page_count - 1);
        if (clamped == self.current_page) return;
        self.anim_offset = if (clamped > self.current_page) 1.0 else -1.0;
        self.current_page = clamped;
        dvui.refresh(null, @src(), null);
    }
};

pub const Context = struct {
    model: *state.Model,
    pending: *?state.Msg,
    store: *config.Store,
    launcher: *const launch.Controller,
    accounts: ?*accounts_manager.Manager,
    accounts_ui: ?*accounts_view.Ui,
    avatars: ?*avatar_manager.Manager,
    servers: *server_manager.Manager,
    worlds: *worlds_manager.Manager,
    allow_mutations: bool,
    launch_disabled: bool,
    selection_enabled: bool,
    launch_target_out: *?OwnedLaunchTarget,
};

fn copyOpt(dst: []u8, src: ?[]const u8) usize {
    const value = src orelse return 0;
    const n = @min(dst.len, value.len);
    @memcpy(dst[0..n], value[0..n]);
    return n;
}

fn findAccount(doc: *const config.Document, id: ?[]const u8) ?config.Account {
    const target = id orelse return null;
    for (doc.accounts) |acc| if (std.mem.eql(u8, acc.id, target)) return acc;
    return null;
}

fn findServer(doc: *const config.Document, id: ?[]const u8) ?config.Server {
    const target = id orelse return null;
    for (doc.servers) |srv| if (std.mem.eql(u8, srv.id, target)) return srv;
    return null;
}

fn findInstance(doc: *const config.Document, id: ?[]const u8) ?config.Instance {
    const target = id orelse return null;
    if (instances.findById(doc, target)) |inst| return inst.*;
    return null;
}

pub fn resolvePageTarget(doc: *const config.Document, page: home_tiles.Page, page_index: usize) LaunchTarget {
    const fallback_global = page_index == 0 and page.account_id == null and page.instance_id == null and page.server_id == null and page.world_folder == null;
    if (fallback_global) {
        return .{
            .account_id = doc.selected_account,
            .instance_id = doc.selected_instance,
            .server_id = doc.selected_server,
            .world_folder = doc.selected_world,
        };
    }
    return .{
        .account_id = page.account_id orelse if (page_index == 0) doc.selected_account else null,
        .instance_id = page.instance_id orelse if (page_index == 0 and page.server_id == null) doc.selected_instance else null,
        .server_id = page.server_id,
        .world_folder = page.world_folder,
    };
}

fn resolveQuickPlayInstance(doc: *const config.Document, target: LaunchTarget) ?config.Instance {
    if (target.server_id != null) return null;
    const inst = findInstance(doc, target.instance_id) orelse return null;
    if (!launch_core.supportsQuickPlaySingleplayer(inst.minecraft_version)) return null;
    return inst;
}

fn targetInstanceForSnapshot(doc: *const config.Document, target: LaunchTarget) ?config.Instance {
    if (findServer(doc, target.server_id)) |srv| {
        if (srv.instance_id) |inst_id| return findInstance(doc, inst_id);
    }
    return findInstance(doc, target.instance_id);
}

fn featureMeta(kind: home_tiles.Kind) struct { label: []const u8, icon: []const u8 } {
    const nav = i18n.t().nav;
    const home_t = i18n.t().home;
    return switch (kind) {
        .select_account => .{ .label = home_t.tile_select_account, .icon = dvui.entypo.user },
        .select_game => .{ .label = home_t.tile_select_game, .icon = dvui.entypo.game_controller },
        .launch_game => .{ .label = home_t.tile_launch_game, .icon = dvui.entypo.controller_play },
        .quick_launch => .{ .label = home_t.tile_quick_launch, .icon = dvui.entypo.flash },
        .instances => .{ .label = nav.instances, .icon = dvui.entypo.box },
        .mods => .{ .label = nav.resources, .icon = dvui.entypo.layers },
        .worlds => .{ .label = nav.worlds, .icon = dvui.entypo.folder },
        .java => .{ .label = nav.java, .icon = dvui.entypo.cog },
        .servers => .{ .label = nav.servers, .icon = dvui.entypo.network },
        .favorites => .{ .label = nav.favorites, .icon = dvui.entypo.star },
        .game_options => .{ .label = nav.game_options, .icon = if (@hasDecl(dvui.entypo, "sound_mix")) dvui.entypo.sound_mix else dvui.entypo.cog },
        .logs => .{ .label = nav.game_logs, .icon = dvui.entypo.text_document },
        .settings => .{ .label = nav.settings, .icon = dvui.entypo.cog },
        .appearance => .{ .label = nav.theme, .icon = dvui.entypo.brush },
        .more => .{ .label = nav.more, .icon = dvui.entypo.dots_three_horizontal },
    };
}

fn triggerFeatureNavigation(model: *state.Model, pending: *?state.Msg, kind: home_tiles.Kind) void {
    switch (kind) {
        .instances => pending.* = .open_instances,
        .mods => pending.* = .open_mods,
        .worlds => pending.* = .open_worlds,
        .java => pending.* = .open_java,
        .servers => pending.* = .open_servers,
        .favorites => pending.* = .open_favorites,
        .game_options => pending.* = .open_game_options,
        .logs => pending.* = .open_logs,
        .settings => {
            model.category = .settings;
            pending.* = .open_more;
        },
        .appearance => {
            model.category = .theme;
            pending.* = .open_more;
        },
        .more => {
            model.category = .game;
            pending.* = .open_more;
        },
        else => {},
    }
}

fn persistPages(store: *config.Store, pages: []const home_tiles.Page) void {
    var doc = store.snapshot().*;
    doc.home_pages = pages;
    store.update(doc) catch {};
}

fn updatePageBinding(
    store: *config.Store,
    page_index: usize,
    comptime field: enum { account, instance, server, world },
    value: ?[]const u8,
) void {
    const arena = dvui.currentWindow().arena();
    const doc = store.snapshot();
    const pages = home_tiles.resolve(doc.home_pages);
    if (page_index >= pages.len) return;
    const next_pages = arena.alloc(home_tiles.Page, pages.len) catch return;
    @memcpy(next_pages, pages);
    var next_doc = doc.*;

    switch (field) {
        .account => {
            next_pages[page_index].account_id = value;
            if (page_index == 0) next_doc.selected_account = value;
        },
        .instance => {
            const prev = next_pages[page_index].instance_id;
            const changed = if (prev == null or value == null) (prev == null) != (value == null) else !std.mem.eql(u8, prev.?, value.?);
            next_pages[page_index].instance_id = value;
            next_pages[page_index].server_id = null;
            if (changed) next_pages[page_index].world_folder = null;
            if (page_index == 0) {
                next_doc.selected_instance = value;
                next_doc.selected_server = null;
                if (changed) next_doc.selected_world = null;
            }
        },
        .server => {
            next_pages[page_index].server_id = value;
            next_pages[page_index].world_folder = null;
            if (findServer(doc, value)) |srv| {
                if (srv.instance_id) |inst_id| next_pages[page_index].instance_id = inst_id;
            }
            if (page_index == 0) {
                next_doc.selected_server = value;
                next_doc.selected_world = null;
                if (findServer(doc, value)) |srv| {
                    if (srv.instance_id) |inst_id| next_doc.selected_instance = inst_id;
                }
            }
        },
        .world => {
            next_pages[page_index].world_folder = value;
            if (page_index == 0) next_doc.selected_world = value;
        },
    }
    next_doc.home_pages = next_pages;
    store.update(next_doc) catch {};
}

fn saveQuickLaunchTile(store: *config.Store, editor: *const QuickLaunchEditor) void {
    const arena = dvui.currentWindow().arena();
    const doc = store.snapshot();
    const pages = home_tiles.resolve(doc.home_pages);
    const trimmed_label = std.mem.trim(u8, editor.label_buf[0..editor.label_len], " \t\r\n");
    const ql: home_tiles.QuickLaunch = .{
        .label = if (trimmed_label.len > 0) trimmed_label else null,
        .account_id = editor.accountId(),
        .instance_id = editor.instanceId(),
        .server_id = editor.serverId(),
        .world_folder = if (editor.serverId() == null) editor.worldFolder() else null,
    };

    if (editor.editing_tile_id) |tile_id| {
        const next_pages = arena.alloc(home_tiles.Page, pages.len) catch return;
        @memcpy(next_pages, pages);
        for (pages, 0..) |page, p| {
            for (page.tiles, 0..) |tile, i| {
                if (tile.id != tile_id) continue;
                const tiles = arena.alloc(home_tiles.Tile, page.tiles.len) catch return;
                @memcpy(tiles, page.tiles);
                tiles[i].quick_launch = ql;
                next_pages[p].tiles = tiles;
                persistPages(store, next_pages);
                return;
            }
        }
    } else {
        const next_pages = home_tiles.addTileAt(
            arena,
            pages,
            editor.target_page,
            .quick_launch,
            editor.target_col,
            editor.target_row,
            ql,
        ) catch return;
        persistPages(store, next_pages);
    }
}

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

fn drawAccountTile(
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
        .color_border = .{ .color = theme.colors.control_outline },
        .label = .{ .text = name },
    });
    defer btn.deinit();
    components.buttonState(&btn, enabled, true);

    const inner = btn.data().contentRect();
    switch (shape) {
        .micro => {
            const sz = std.math.clamp(@min(inner.w, inner.h) * 0.88, 24.0, 56.0);
            drawAvatarSized(account, avatars, sz);
        },
        .portrait_or_square => {
            const av_sz = std.math.clamp(@min(inner.w * 0.52, inner.h * 0.46), 36.0, 92.0);
            const stack = dvui.box(@src(), .{ .dir = .vertical }, .{
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer stack.deinit();
            {
                const av_wrap = dvui.box(@src(), .{}, .{
                    .gravity_x = 0.5,
                    .min_size_content = dvui.Size.all(av_sz),
                    .max_size_content = .size(dvui.Size.all(av_sz)),
                    .padding = R.all(0),
                    .margin = .{ .h = 8 },
                    .background = false,
                });
                defer av_wrap.deinit();
                drawAvatarSized(account, avatars, av_sz);
            }
            dvui.labelNoFmt(@src(), name, .{ .ellipsize = true, .align_x = 0.5 }, .{
                .font = if (inner.w >= 170 and inner.h >= 160) theme.titleFont() else theme.headingFont(),
                .color_text = .{ .color = theme.colors.foreground },
                .gravity_x = 0.5,
                .max_size_content = .width(inner.w),
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            if (inner.h >= 108) {
                dvui.labelNoFmt(@src(), sub, .{ .ellipsize = true, .align_x = 0.5 }, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = theme.colors.muted },
                    .gravity_x = 0.5,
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
            const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer row.deinit();
            {
                const av_wrap = dvui.box(@src(), .{}, .{
                    .min_size_content = dvui.Size.all(av_sz),
                    .max_size_content = .size(dvui.Size.all(av_sz)),
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = .{ .w = if (shape == .strip) 10 else 14 },
                    .background = false,
                });
                defer av_wrap.deinit();
                drawAvatarSized(account, avatars, av_sz);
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
            dvui.labelNoFmt(@src(), name, .{ .ellipsize = true }, .{
                .font = if (shape == .landscape and inner.h >= 92) theme.titleFont() else theme.headingFont(),
                .color_text = .{ .color = theme.colors.foreground },
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            if (inner.h >= 40) {
                dvui.labelNoFmt(@src(), sub, .{ .ellipsize = true }, .{
                    .font = if (shape == .landscape and inner.h >= 116) theme.bodyFont() else theme.captionFont(),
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
    theme.drawCardOutline(btn.data(), btn.focused());
    return enabled and btn.clicked();
}

const GameTileClick = enum { none, game, world };

fn drawGameTile(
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

    const show_world_pill = supports_world and rect.h >= 122 and rect.w >= 130;
    const pill_h: f32 = if (show_world_pill) 32 else 0;
    const pill_gap: f32 = if (show_world_pill) 6 else 0;
    const main_rect: R = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = @max(24, rect.h - pill_h - pill_gap) };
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
                const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                    .expand = .horizontal,
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
                defer row.deinit();
                components.fixedIcon(@src(), "game-icon", icon_asset, icon_sz, .{
                    .gravity_y = 0.5,
                    .color_text = .{ .color = theme.colors.accent },
                    .margin = .{ .w = if (shape == .strip) 10 else 14 },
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
        theme.drawCardOutline(btn.data(), btn.focused());
        if (enabled and btn.clicked()) click = .game;
    }

    if (show_world_pill) {
        const pill_rect: R = .{ .x = rect.x, .y = rect.y + main_rect.h + pill_gap, .w = rect.w, .h = pill_h };
        const world_label = target.world_folder orelse i18n.t().worlds.no_auto_join;
        var wbtn: dvui.ButtonWidget = undefined;
        wbtn.init(@src(), .{ .draw_focus = false, .grayed = !enabled }, .{
            .id_extra = tile.id * 4 + 1,
            .tag = fmt("home-tile-world-{d}", .{tile.id}),
            .rect = pill_rect,
            .padding = .{ .x = 10, .w = 10, .y = 4, .h = 4 },
            .margin = R.all(0),
            .border = R.all(1),
            .corners = .all(theme.controlRadius()),
            .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
            .color_border = .{ .color = theme.colors.control_outline },
            .label = .{ .text = world_label },
        });
        defer wbtn.deinit();
        components.buttonState(&wbtn, enabled, true);
        const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .both,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer row.deinit();
        components.fixedIcon(@src(), "world-icon", dvui.entypo.folder, 14, .{
            .gravity_y = 0.5,
            .color_text = .{ .color = if (target.world_folder != null) theme.colors.accent else theme.colors.muted },
            .margin = .{ .w = 6 },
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
        if (enabled and wbtn.clicked()) click = .world;
    }

    return click;
}

fn drawLaunchTile(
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

fn drawQuickLaunchTile(
    tile: home_tiles.Tile,
    rect: R,
    doc: *const config.Document,
    launcher: *const launch.Controller,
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

    const subtitle: []const u8 = if (running)
        (if (snap.phase == .preparing) i18n.t().home.launching else i18n.t().home.running)
    else if (acc != null and (srv != null or inst != null))
        fmt("{s} · {s}", .{ acc.?.name, if (srv) |s| s.name else inst.?.name })
    else if (acc) |a|
        a.name
    else
        i18n.t().home.ql_unconfigured;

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
        .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_border = .{ .color = if (running) theme.colors.accent else theme.colors.control_outline },
        .label = .{ .text = primary_title },
    });
    defer btn.deinit();
    components.buttonState(&btn, !disabled, true);

    const inner = btn.data().contentRect();
    switch (shape) {
        .micro => {
            const icon_sz = std.math.clamp(@min(inner.w, inner.h) * 0.54, 18.0, 32.0);
            components.fixedIcon(@src(), "ql-icon", dvui.entypo.flash, icon_sz, .{
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .color_text = .{ .color = theme.colors.accent },
                .background = false,
            });
        },
        .portrait_or_square => {
            const icon_sz = std.math.clamp(@min(inner.w, inner.h) * 0.28, 22.0, 38.0);
            const stack = dvui.box(@src(), .{ .dir = .vertical }, .{
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer stack.deinit();
            components.fixedIcon(@src(), "ql-icon", dvui.entypo.flash, icon_sz, .{
                .gravity_x = 0.5,
                .gravity_y = 0.0,
                .color_text = .{ .color = theme.colors.accent },
                .margin = .{ .h = 6 },
                .background = false,
            });
            dvui.labelNoFmt(@src(), primary_title, .{ .ellipsize = true, .align_x = 0.5 }, .{
                .font = theme.headingFont(),
                .color_text = .{ .color = theme.colors.foreground },
                .gravity_x = 0.5,
                .max_size_content = .width(inner.w),
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            if (inner.h >= 96) {
                dvui.labelNoFmt(@src(), subtitle, .{ .ellipsize = true, .align_x = 0.5 }, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = if (running) theme.colors.accent else theme.colors.muted },
                    .gravity_x = 0.5,
                    .max_size_content = .width(inner.w),
                    .padding = R.all(0),
                    .margin = .{ .y = 3 },
                    .background = false,
                });
            }
        },
        .strip, .landscape => {
            const icon_sz: f32 = if (shape == .strip) 18.0 else std.math.clamp(inner.h * 0.36, 20.0, 32.0);
            const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer row.deinit();
            components.fixedIcon(@src(), "ql-icon", dvui.entypo.flash, icon_sz, .{
                .gravity_y = 0.5,
                .color_text = .{ .color = theme.colors.accent },
                .margin = .{ .w = if (shape == .strip) 8 else 12 },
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
            dvui.labelNoFmt(@src(), primary_title, .{ .ellipsize = true }, .{
                .font = if (shape == .landscape and inner.h >= 92) theme.titleFont() else theme.headingFont(),
                .color_text = .{ .color = theme.colors.foreground },
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            if (inner.h >= 40) {
                dvui.labelNoFmt(@src(), subtitle, .{ .ellipsize = true }, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = if (running) theme.colors.accent else theme.colors.muted },
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .padding = R.all(0),
                    .margin = .{ .y = 3 },
                    .background = false,
                });
            }
        },
    }
    theme.drawCardOutline(btn.data(), btn.focused());
    return !disabled and btn.clicked();
}

fn drawFeatureTile(tile: home_tiles.Tile, rect: R) bool {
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
            const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer row.deinit();
            components.fixedIcon(@src(), meta.label, meta.icon, icon_sz, .{
                .gravity_y = 0.5,
                .color_text = .{ .color = theme.colors.accent },
                .margin = .{ .w = if (shape == .strip) 10 else 14 },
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
    theme.drawCardOutline(btn.data(), btn.focused());
    return btn.clicked();
}

const add_tile_kinds = [_]home_tiles.Kind{
    .select_account,
    .select_game,
    .launch_game,
    .quick_launch,
    .instances,
    .mods,
    .worlds,
    .java,
    .servers,
    .favorites,
    .game_options,
    .logs,
    .settings,
    .appearance,
    .more,
};

fn drawBlankAreaContextMenu(
    ui: *Ui,
    ctx: Context,
    pages: []const home_tiles.Page,
    target_phys: dvui.Rect.Physical,
    grid_phys: dvui.Rect.Physical,
    cell_w: f32,
    cell_h: f32,
    gap: f32,
) void {
    const page = pages[ui.current_page];
    const home_t = i18n.t().home;
    var items: [add_tile_kinds.len + 1]components.ContextMenuItem = undefined;
    for (add_tile_kinds, 0..) |kind, i| {
        const meta = featureMeta(kind);
        const blocked = home_tiles.isPageCombo(kind) and home_tiles.pageHasKind(page, kind);
        const label = if (blocked)
            fmt("{s}{s}", .{ meta.label, home_t.already_on_page })
        else
            meta.label;
        items[i] = .{
            .label = label,
            .icon = meta.icon,
            .enabled = ctx.allow_mutations and !blocked,
            .separator_before = (i == 3 or i == 4),
        };
    }
    items[add_tile_kinds.len] = .{
        .label = home_t.new_page,
        .icon = dvui.entypo.plus,
        .enabled = ctx.allow_mutations and pages.len < home_tiles.max_pages,
        .separator_before = true,
    };

    const res = components.contextMenuEx(@src(), 700, target_phys, &items);
    const picked = res.picked orelse return;
    if (!ctx.allow_mutations) return;

    var pref_col: ?u8 = null;
    var pref_row: ?u8 = null;
    if (res.anchor_phys) |anchor_phys| {
        const scale = dvui.windowRectScale();
        const anchor = scale.pointFromPhysical(anchor_phys);
        const grid_nat = scale.rectFromPhysical(grid_phys);
        const rel_x = anchor.x - grid_nat.x;
        const rel_y = anchor.y - grid_nat.y;
        const step_x = @max(1.0, cell_w + gap);
        const step_y = @max(1.0, cell_h + gap);
        const col_f = @floor(@max(0.0, rel_x) / step_x);
        const row_f = @floor(@max(0.0, rel_y) / step_y);
        pref_col = @intFromFloat(std.math.clamp(col_f, 0.0, @as(f32, @floatFromInt(home_tiles.grid_cols - 1))));
        pref_row = @intFromFloat(std.math.clamp(row_f, 0.0, @as(f32, @floatFromInt(home_tiles.grid_rows - 1))));
    }

    const arena = dvui.currentWindow().arena();
    if (picked == add_tile_kinds.len) {
        const next_pages = home_tiles.addEmptyPage(arena, pages) catch return;
        persistPages(ctx.store, next_pages);
        ui.goToPage(next_pages.len - 1, next_pages.len);
        return;
    }

    const kind = add_tile_kinds[picked];
    if (kind == .quick_launch) {
        const defaults = resolvePageTarget(ctx.store.snapshot(), page, ui.current_page);
        ui.ql_editor.openNew(ui.current_page, pref_col, pref_row, defaults);
        return;
    }

    const next_pages = home_tiles.addTileAt(arena, pages, ui.current_page, kind, pref_col, pref_row, null) catch return;
    persistPages(ctx.store, next_pages);
    if (next_pages.len > pages.len) {
        ui.goToPage(next_pages.len - 1, next_pages.len);
    }
}

fn drawPaginationBar(ui: *Ui, page_count: usize, rect: R, compact: bool) void {
    if (page_count == 0) return;
    const dot_h: f32 = if (compact) 5.0 else 6.0;
    const active_w: f32 = if (compact) 15.0 else 18.0;
    const bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .tag = "home-pagination-bar",
        .rect = rect,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer bar.deinit();

    const dots_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .gravity_x = 0.5,
        .gravity_y = 0.5,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer dots_row.deinit();

    for (0..page_count) |p| {
        const active = p == ui.current_page;
        const dot_w: f32 = if (active) active_w else dot_h;
        var dot: dvui.ButtonWidget = undefined;
        dot.init(@src(), .{ .draw_focus = false }, .{
            .id_extra = p,
            .tag = fmt("home-page-dot-{d}", .{p}),
            .min_size_content = .{ .w = dot_w, .h = dot_h },
            .max_size_content = .size(.{ .w = dot_w, .h = dot_h }),
            .padding = R.all(0),
            .margin = .{ .x = 4, .w = 4, .y = 0, .h = 0 },
            .gravity_y = 0.5,
            .corners = .all(dot_h / 2.0),
            .background = true,
            .color_fill = .{ .color = if (active) theme.colors.accent else theme.colors.control_outline },
            .label = .{ .text = fmt("{d}", .{p + 1}) },
        });
        dot.processEvents();
        dot.drawBackground();
        if (dot.clicked()) ui.goToPage(p, page_count);
        dot.deinit();
    }
}

fn drawQuickLaunchEditorModal(ui: *Ui, ctx: Context) void {
    if (!ui.ql_editor.open) return;
    const home_t = i18n.t().home;
    const doc = ctx.store.snapshot();
    var open = ui.ql_editor.open;
    const window = components.modalWithClose(@src(), home_t.ql_editor_title, 430, &open);
    defer window.deinit();

    const footer_action = components.modalFormActions(@src(), .{
        .save_enabled = ctx.allow_mutations and ui.ql_editor.accountId() != null and (ui.ql_editor.instanceId() != null or ui.ql_editor.serverId() != null),
    });

    const scroll = components.scrollBody(@src());
    defer scroll.deinit();

    components.fieldLabel(@src(), home_t.ql_label);
    var te = dvui.textEntry(@src(), .{
        .text = .{ .buffer = &ui.ql_editor.label_buf },
        .placeholder = home_t.ql_label_placeholder,
    }, components.entryOptions(home_t.ql_label, .{}));
    ui.ql_editor.label_len = te.getText().len;
    te.deinit();

    _ = dvui.spacer(@src(), .{ .min_size_content = .{ .h = theme.spacing.row_gap } });
    components.fieldLabel(@src(), home_t.ql_account);
    const acc_name = if (findAccount(doc, ui.ql_editor.accountId())) |a| a.name else home_t.choose_player;
    if (components.button(@src(), acc_name, .{
        .icon = dvui.entypo.user,
        .expand = true,
        .label_alignment = 0.0,
        .tag = "ql-pick-account",
    })) {
        ui.active_picker = .ql_account;
    }

    _ = dvui.spacer(@src(), .{ .min_size_content = .{ .h = theme.spacing.row_gap } });
    components.fieldLabel(@src(), home_t.ql_game);
    const game_name: []const u8 = if (findServer(doc, ui.ql_editor.serverId())) |s|
        s.name
    else if (findInstance(doc, ui.ql_editor.instanceId())) |i|
        i.name
    else
        home_t.choose_game;
    if (components.button(@src(), game_name, .{
        .icon = if (ui.ql_editor.serverId() != null) dvui.entypo.network else dvui.entypo.game_controller,
        .expand = true,
        .label_alignment = 0.0,
        .tag = "ql-pick-game",
    })) {
        ui.active_picker = .ql_game;
    }

    const ql_target: LaunchTarget = .{
        .account_id = ui.ql_editor.accountId(),
        .instance_id = ui.ql_editor.instanceId(),
        .server_id = ui.ql_editor.serverId(),
        .world_folder = ui.ql_editor.worldFolder(),
    };
    if (resolveQuickPlayInstance(doc, ql_target) != null) {
        _ = dvui.spacer(@src(), .{ .min_size_content = .{ .h = theme.spacing.row_gap } });
        components.fieldLabel(@src(), home_t.ql_world);
        const world_name = ui.ql_editor.worldFolder() orelse i18n.t().worlds.no_auto_join;
        if (components.button(@src(), world_name, .{
            .icon = dvui.entypo.folder,
            .expand = true,
            .label_alignment = 0.0,
            .tag = "ql-pick-world",
        })) {
            ui.active_picker = .ql_world;
        }
    }

    switch (footer_action) {
        .save => {
            saveQuickLaunchTile(ctx.store, &ui.ql_editor);
            ui.ql_editor.open = false;
        },
        .cancel => ui.ql_editor.open = false,
        .none => {
            if (!open and ui.active_picker == .none) ui.ql_editor.open = false;
        },
    }
}

fn drawOverlays(ui: *Ui, ctx: Context) void {
    const doc = ctx.store.snapshot();
    const pages = home_tiles.resolve(doc.home_pages);
    var open = true;
    switch (ui.active_picker) {
        .none => return,
        .page_account => |page_idx| {
            const p = @min(page_idx, pages.len - 1);
            const target = resolvePageTarget(doc, pages[p], p);
            if (picker_overlays.drawAccountPicker(
                &open,
                target.account_id,
                ctx.accounts_ui,
                ctx.store,
                ctx.accounts,
                ctx.avatars,
                ctx.selection_enabled,
                true,
            )) |picked_id| {
                if (p == 0) {
                    if (ctx.accounts_ui) |aui| aui.queueSelect(picked_id);
                }
                updatePageBinding(ctx.store, p, .account, picked_id);
                dvui.refresh(null, @src(), null);
            }
        },
        .page_game => |page_idx| {
            const p = @min(page_idx, pages.len - 1);
            const target = resolvePageTarget(doc, pages[p], p);
            switch (picker_overlays.drawGamePicker(
                &open,
                target.instance_id,
                target.server_id,
                &ui.instances_expanded,
                &ui.servers_expanded,
                doc,
                ctx.servers,
                ctx.selection_enabled,
                ctx.model.launch_error,
            )) {
                .instance => |id| if (ctx.selection_enabled) {
                    ctx.model.launch_error = null;
                    updatePageBinding(ctx.store, p, .instance, id);
                    ctx.servers.clear();
                    dvui.refresh(null, @src(), null);
                },
                .server => |id| if (ctx.selection_enabled) {
                    ctx.model.launch_error = null;
                    updatePageBinding(ctx.store, p, .server, id);
                    dvui.refresh(null, @src(), null);
                },
                .none => {},
            }
        },
        .page_world => |page_idx| {
            const p = @min(page_idx, pages.len - 1);
            const target = resolvePageTarget(doc, pages[p], p);
            const inst = resolveQuickPlayInstance(doc, target);
            if (inst) |i| {
                const snap = ctx.worlds.snapshot();
                const matched = if (snap.instance) |cur| std.mem.eql(u8, cur.id, i.id) and std.mem.eql(u8, cur.name, i.name) else false;
                if (!matched and !ctx.worlds.hasBackgroundWork()) ctx.worlds.select(i) catch {};
            }
            switch (picker_overlays.drawWorldPicker(
                &open,
                target.world_folder,
                inst,
                ctx.worlds,
                ctx.selection_enabled,
                ctx.model.launch_error,
            )) {
                .select => |folder| if (ctx.selection_enabled) {
                    ctx.model.launch_error = null;
                    updatePageBinding(ctx.store, p, .world, folder);
                    dvui.refresh(null, @src(), null);
                },
                .none => {},
            }
        },
        .ql_account => {
            if (picker_overlays.drawAccountPicker(
                &open,
                ui.ql_editor.accountId(),
                ctx.accounts_ui,
                ctx.store,
                ctx.accounts,
                ctx.avatars,
                ctx.selection_enabled,
                true,
            )) |picked_id| {
                ui.ql_editor.account_len = copyOpt(&ui.ql_editor.account_buf, picked_id);
                dvui.refresh(null, @src(), null);
            }
        },
        .ql_game => {
            switch (picker_overlays.drawGamePicker(
                &open,
                ui.ql_editor.instanceId(),
                ui.ql_editor.serverId(),
                &ui.instances_expanded,
                &ui.servers_expanded,
                doc,
                ctx.servers,
                ctx.selection_enabled,
                null,
            )) {
                .instance => |id| {
                    ui.ql_editor.instance_len = copyOpt(&ui.ql_editor.instance_buf, id);
                    ui.ql_editor.server_len = 0;
                    ui.ql_editor.world_len = 0;
                    dvui.refresh(null, @src(), null);
                },
                .server => |id| {
                    ui.ql_editor.server_len = copyOpt(&ui.ql_editor.server_buf, id);
                    ui.ql_editor.world_len = 0;
                    if (findServer(doc, id)) |srv| {
                        if (srv.instance_id) |inst_id| ui.ql_editor.instance_len = copyOpt(&ui.ql_editor.instance_buf, inst_id);
                    }
                    dvui.refresh(null, @src(), null);
                },
                .none => {},
            }
        },
        .ql_world => {
            const ql_target: LaunchTarget = .{
                .account_id = ui.ql_editor.accountId(),
                .instance_id = ui.ql_editor.instanceId(),
                .server_id = ui.ql_editor.serverId(),
                .world_folder = ui.ql_editor.worldFolder(),
            };
            const inst = resolveQuickPlayInstance(doc, ql_target);
            if (inst) |i| {
                const snap = ctx.worlds.snapshot();
                const matched = if (snap.instance) |cur| std.mem.eql(u8, cur.id, i.id) and std.mem.eql(u8, cur.name, i.name) else false;
                if (!matched and !ctx.worlds.hasBackgroundWork()) ctx.worlds.select(i) catch {};
            }
            switch (picker_overlays.drawWorldPicker(
                &open,
                ui.ql_editor.worldFolder(),
                inst,
                ctx.worlds,
                ctx.selection_enabled,
                null,
            )) {
                .select => |folder| {
                    ui.ql_editor.world_len = copyOpt(&ui.ql_editor.world_buf, folder);
                    dvui.refresh(null, @src(), null);
                },
                .none => {},
            }
        },
    }
    if (!open) {
        ui.active_picker = .none;
        dvui.refresh(null, @src(), null);
    }
}


fn tileRectFor(col: u8, row: u8, col_span: u8, row_span: u8, cell_w: f32, cell_h: f32, gap: f32, slide_px: f32) R {
    const col_f: f32 = @floatFromInt(col);
    const row_f: f32 = @floatFromInt(row);
    const cs_f: f32 = @floatFromInt(col_span);
    const rs_f: f32 = @floatFromInt(row_span);
    return .{
        .x = col_f * (cell_w + gap) + slide_px,
        .y = row_f * (cell_h + gap),
        .w = cs_f * cell_w + (cs_f - 1) * gap,
        .h = rs_f * cell_h + (rs_f - 1) * gap,
    };
}

fn findTileOnPage(page: home_tiles.Page, tile_id: u32) ?home_tiles.Tile {
    for (page.tiles) |t| if (t.id == tile_id) return t;
    return null;
}

fn drawGridGuides(grid_phys: dvui.Rect.Physical, cell_w: f32, cell_h: f32, gap: f32) void {
    const scale = dvui.windowRectScale();
    const grid_nat = scale.rectFromPhysical(grid_phys);
    var guide_col = theme.colors.control_outline;
    guide_col.a = 95;
    var row: u8 = 0;
    while (row < home_tiles.grid_rows) : (row += 1) {
        var col: u8 = 0;
        while (col < home_tiles.grid_cols) : (col += 1) {
            const r_local = tileRectFor(col, row, 1, 1, cell_w, cell_h, gap, 0);
            const r_nat: R = .{ .x = grid_nat.x + r_local.x, .y = grid_nat.y + r_local.y, .w = r_local.w, .h = r_local.h };
            const r_phys = scale.rectToPhysical(r_nat);
            r_phys.stroke(.all(theme.cardRadius() * scale.s), .{ .thickness = 1.0 * scale.s, .color = .{ .color = guide_col }, .closed = true });
        }
    }
}

fn drawSnapPreview(preview: home_tiles.PlacementPreview, grid_phys: dvui.Rect.Physical, cell_w: f32, cell_h: f32, gap: f32) void {
    const scale = dvui.windowRectScale();
    const grid_nat = scale.rectFromPhysical(grid_phys);
    const r_local = tileRectFor(preview.col, preview.row, preview.col_span, preview.row_span, cell_w, cell_h, gap, 0);
    const r_nat: R = .{ .x = grid_nat.x + r_local.x, .y = grid_nat.y + r_local.y, .w = r_local.w, .h = r_local.h };
    const r_phys = scale.rectToPhysical(r_nat);
    var fill_col = if (preview.valid) theme.colors.accent else theme.style.colors.danger;
    fill_col.a = 42;
    var stroke_col = if (preview.valid) theme.colors.accent else theme.style.colors.danger;
    stroke_col.a = 210;
    const rad = theme.cardRadius() * scale.s;
    r_phys.fill(.all(rad), .{ .color = .{ .color = fill_col } });
    r_phys.stroke(.all(rad), .{ .thickness = 2.0 * scale.s, .color = .{ .color = stroke_col }, .closed = true });
}

fn drawResizeHandleGrip(tile_phys: dvui.Rect.Physical, active: bool) void {
    const scale = dvui.windowRectScale();
    const s = scale.s;
    var col = if (active) theme.colors.accent else theme.colors.muted;
    col.a = if (active) 235 else 155;
    const inset: f32 = 6.0 * s;
    const bx = tile_phys.x + tile_phys.w - inset;
    const by = tile_phys.y + tile_phys.h - inset;
    const p1_a: dvui.Point.Physical = .{ .x = bx - 8.0 * s, .y = by };
    const p1_b: dvui.Point.Physical = .{ .x = bx, .y = by - 8.0 * s };
    const p2_a: dvui.Point.Physical = .{ .x = bx - 4.0 * s, .y = by };
    const p2_b: dvui.Point.Physical = .{ .x = bx, .y = by - 4.0 * s };
    dvui.Path.stroke(.{ .points = &.{ p1_a, p1_b } }, .{ .thickness = 1.5 * s, .color = .{ .color = col } });
    dvui.Path.stroke(.{ .points = &.{ p2_a, p2_b } }, .{ .thickness = 1.5 * s, .color = .{ .color = col } });
}

fn processTileDragInput(
    ui: *Ui,
    ctx: Context,
    pages: []const home_tiles.Page,
    grid_phys: dvui.Rect.Physical,
    cell_w: f32,
    cell_h: f32,
    gap: f32,
) void {
    ui.drag.suppress_click_tile_id = null;
    if (!ctx.allow_mutations or ui.active_picker != .none or ui.ql_editor.open) {
        ui.drag.reset();
        return;
    }

    const page = pages[ui.current_page];
    const scale = dvui.windowRectScale();
    const grid_nat = scale.rectFromPhysical(grid_phys);
    const step_x = @max(1.0, cell_w + gap);
    const step_y = @max(1.0, cell_h + gap);

    if (ui.drag.mode == .none) {
        for (dvui.events()) |*event| {
            if (event.handled) continue;
            if (event.evt == .mouse and event.evt.mouse.action == .press and event.evt.mouse.button == .left) {
                if (event.evt.mouse.floating_win != dvui.subwindowCurrentId()) continue;
                const p_phys = event.evt.mouse.p;
                if (!grid_phys.contains(p_phys)) continue;
                const p_nat = scale.pointFromPhysical(p_phys);

                // Check tiles from top-most to bottom-most
                var idx: usize = page.tiles.len;
                while (idx > 0) {
                    idx -= 1;
                    const tile = page.tiles[idx];
                    const r_local = tileRectFor(tile.col, tile.row, tile.col_span, tile.row_span, cell_w, cell_h, gap, 0);
                    const r_nat: R = .{ .x = grid_nat.x + r_local.x, .y = grid_nat.y + r_local.y, .w = r_local.w, .h = r_local.h };
                    const r_phys = scale.rectToPhysical(r_nat);
                    if (!r_phys.contains(p_phys)) continue;

                    const handle_sz: f32 = 20.0;
                    const handle_nat: R = .{
                        .x = r_nat.x + @max(0, r_nat.w - handle_sz),
                        .y = r_nat.y + @max(0, r_nat.h - handle_sz),
                        .w = @min(handle_sz, r_nat.w),
                        .h = @min(handle_sz, r_nat.h),
                    };
                    const handle_phys = scale.rectToPhysical(handle_nat);
                    if (handle_phys.contains(p_phys)) {
                        event.handle(@src(), dvui.parentGet().data());
                        ui.drag = .{
                            .mode = .resizing,
                            .tile_id = tile.id,
                            .start_mouse_nat = p_nat,
                            .current_mouse_nat = p_nat,
                            .origin_col = tile.col,
                            .origin_row = tile.row,
                            .origin_w = tile.col_span,
                            .origin_h = tile.row_span,
                            .preview = home_tiles.previewResize(page.tiles, tile, tile.col_span, tile.row_span),
                        };
                    } else {
                        // Do not consume press yet so normal clicks still fire cleanly.
                        ui.drag = .{
                            .mode = .pending_move,
                            .tile_id = tile.id,
                            .start_mouse_nat = p_nat,
                            .current_mouse_nat = p_nat,
                            .origin_col = tile.col,
                            .origin_row = tile.row,
                            .origin_w = tile.col_span,
                            .origin_h = tile.row_span,
                            .preview = null,
                        };
                    }
                    break;
                }
                break;
            }
        }
        return;
    }

    const active_tile = findTileOnPage(page, ui.drag.tile_id) orelse {
        ui.drag.reset();
        return;
    };

    for (dvui.events()) |*event| {
        if (event.evt == .key and event.evt.key.action == .down and event.evt.key.code == .escape) {
            event.handle(@src(), dvui.parentGet().data());
            ui.drag.reset();
            dvui.refresh(null, @src(), null);
            return;
        }
        if (event.evt == .mouse) {
            const m = event.evt.mouse;
            const p_nat = scale.pointFromPhysical(m.p);
            switch (m.action) {
                .motion => {
                    ui.drag.current_mouse_nat = p_nat;
                    const dx = p_nat.x - ui.drag.start_mouse_nat.x;
                    const dy = p_nat.y - ui.drag.start_mouse_nat.y;
                    if (ui.drag.mode == .pending_move) {
                        if (dx * dx + dy * dy >= 64.0) {
                            ui.drag.mode = .moving;
                        }
                    }
                    if (ui.drag.mode == .moving) {
                        event.handle(@src(), dvui.parentGet().data());
                        const dcol: i32 = @intFromFloat(@round(dx / step_x));
                        const drow: i32 = @intFromFloat(@round(dy / step_y));
                        ui.drag.preview = home_tiles.previewMove(page.tiles, active_tile, @as(i32, ui.drag.origin_col) + dcol, @as(i32, ui.drag.origin_row) + drow);
                        dvui.refresh(null, @src(), null);
                    } else if (ui.drag.mode == .resizing) {
                        event.handle(@src(), dvui.parentGet().data());
                        const dw: i32 = @intFromFloat(@round(dx / step_x));
                        const dh: i32 = @intFromFloat(@round(dy / step_y));
                        const desired_w: u8 = @intCast(std.math.clamp(@as(i32, ui.drag.origin_w) + dw, 1, @as(i32, home_tiles.grid_cols)));
                        const desired_h: u8 = @intCast(std.math.clamp(@as(i32, ui.drag.origin_h) + dh, 1, @as(i32, home_tiles.grid_rows)));
                        ui.drag.preview = home_tiles.previewResize(page.tiles, active_tile, desired_w, desired_h);
                        dvui.refresh(null, @src(), null);
                    }
                },
                .release => {
                    if (m.button == .left) {
                        if (ui.drag.mode == .moving or ui.drag.mode == .resizing) {
                            event.handle(@src(), dvui.parentGet().data());
                            ui.drag.suppress_click_tile_id = active_tile.id;
                            if (ui.drag.preview) |prev| {
                                if (prev.valid) {
                                    const arena = dvui.currentWindow().arena();
                                    if (ui.drag.mode == .moving and (prev.col != ui.drag.origin_col or prev.row != ui.drag.origin_row)) {
                                        if (home_tiles.moveTile(arena, pages, active_tile.id, prev.col, prev.row)) |next_pages| {
                                            persistPages(ctx.store, next_pages);
                                        } else |_| {}
                                    } else if (ui.drag.mode == .resizing and (prev.col_span != ui.drag.origin_w or prev.row_span != ui.drag.origin_h)) {
                                        if (home_tiles.resizeTile(arena, pages, active_tile.id, prev.col_span, prev.row_span)) |next_pages| {
                                            persistPages(ctx.store, next_pages);
                                        } else |_| {}
                                    }
                                }
                            }
                        }
                        ui.drag.reset();
                        dvui.refresh(null, @src(), null);
                        return;
                    }
                },
                else => {},
            }
        }
    }

    if (ui.drag.mode == .resizing) dvui.cursorSet(.arrow_nw_se);
    if (ui.drag.mode == .moving) dvui.cursorSet(.arrow_all);
}

fn drawTileContextMenu(
    ui: *Ui,
    ctx: Context,
    pages: []const home_tiles.Page,
    tile: home_tiles.Tile,
    tile_phys: dvui.Rect.Physical,
) bool {
    const home_t = i18n.t().home;
    const can_prev = ctx.allow_mutations and ui.current_page > 0 and !(home_tiles.isPageCombo(tile.kind) and home_tiles.pageHasKind(pages[ui.current_page - 1], tile.kind));
    const next_exists = ui.current_page + 1 < pages.len;
    const can_next = ctx.allow_mutations and (ui.current_page + 1 < home_tiles.max_pages) and !(next_exists and home_tiles.isPageCombo(tile.kind) and home_tiles.pageHasKind(pages[ui.current_page + 1], tile.kind));

    var items_buf: [4]components.ContextMenuItem = undefined;
    var count: usize = 0;
    const edit_idx: ?usize = if (tile.kind == .quick_launch) blk: {
        const idx = count;
        items_buf[count] = .{
            .label = home_t.edit_quick_launch,
            .icon = dvui.entypo.edit,
            .enabled = ctx.allow_mutations,
        };
        count += 1;
        break :blk idx;
    } else null;

    const prev_idx = count;
    items_buf[count] = .{
        .label = home_t.move_prev_page,
        .icon = dvui.entypo.chevron_small_left,
        .enabled = can_prev,
        .separator_before = edit_idx != null,
    };
    count += 1;

    const next_idx = count;
    items_buf[count] = .{
        .label = home_t.move_next_page,
        .icon = dvui.entypo.chevron_small_right,
        .enabled = can_next,
    };
    count += 1;

    const remove_idx = count;
    items_buf[count] = .{
        .label = home_t.remove_from_home,
        .icon = dvui.entypo.cross,
        .enabled = ctx.allow_mutations,
        .destructive = true,
        .separator_before = true,
    };
    count += 1;

    const picked = components.contextMenu(@src(), @as(usize, tile.id) + 1000, tile_phys, items_buf[0..count]) orelse return false;
    if (!ctx.allow_mutations) return false;
    const arena = dvui.currentWindow().arena();

    if (edit_idx != null and picked == edit_idx.?) {
        ui.ql_editor.openExisting(ui.current_page, tile);
    } else if (picked == prev_idx and can_prev) {
        if (home_tiles.moveTileToPage(arena, pages, tile.id, ui.current_page - 1)) |next_pages| {
            persistPages(ctx.store, next_pages);
            ui.goToPage(ui.current_page - 1, next_pages.len);
            return true;
        } else |_| {}
    } else if (picked == next_idx and can_next) {
        if (home_tiles.moveTileToPage(arena, pages, tile.id, ui.current_page + 1)) |next_pages| {
            persistPages(ctx.store, next_pages);
            ui.goToPage(ui.current_page + 1, next_pages.len);
            return true;
        } else |_| {}
    } else if (picked == remove_idx) {
        if (home_tiles.removeTileById(arena, pages, tile.id)) |next_pages| {
            persistPages(ctx.store, next_pages);
            if (ui.current_page >= next_pages.len) ui.current_page = next_pages.len - 1;
            return true;
        } else |_| {}
    }
    return false;
}

pub fn draw(ui: *Ui, ctx: Context) void {
    const doc = ctx.store.snapshot();
    const pages = home_tiles.resolve(doc.home_pages);
    if (ui.current_page >= pages.len) ui.current_page = pages.len - 1;

    // Decay page-flip slide animation smoothly.
    if (@abs(ui.anim_offset) > 0.005) {
        ui.anim_offset *= 0.72;
        if (@abs(ui.anim_offset) <= 0.005) ui.anim_offset = 0;
        dvui.refresh(null, @src(), null);
    }

    const viewport = dvui.windowRect();
    const compact = viewport.w < 720 or viewport.h < 480;
    const outer_pad: f32 = if (compact) 16 else 24;
    const root = dvui.box(@src(), .{}, .{
        .tag = "home-tiles-workspace",
        .expand = .both,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer root.deinit();

    const bounds = root.data().contentRect();
    const avail_w: f32 = @max(1.0, bounds.w - outer_pad * 2.0);
    const avail_h: f32 = @max(1.0, bounds.h - outer_pad * 2.0);
    const gap: f32 = @max(6.0, @min(10.0, @round(@min(avail_w, avail_h) * 0.014)));
    const cols_f: f32 = @floatFromInt(home_tiles.grid_cols);
    const rows_f: f32 = @floatFromInt(home_tiles.grid_rows);
    const max_cell_w: f32 = (avail_w - gap * (cols_f - 1.0)) / cols_f;
    const max_cell_h: f32 = (avail_h - gap * (rows_f - 1.0)) / rows_f;
    const cell_size: f32 = @max(1.0, @min(max_cell_w, max_cell_h));
    const cell_w: f32 = cell_size;
    const cell_h: f32 = cell_size;
    const total_grid_w: f32 = cols_f * cell_size + (cols_f - 1.0) * gap;
    const total_grid_h: f32 = rows_f * cell_size + (rows_f - 1.0) * gap;
    const grid_rect: R = .{
        .x = @round(outer_pad + @max(0.0, (avail_w - total_grid_w) / 2.0)),
        .y = @round(outer_pad + @max(0.0, (avail_h - total_grid_h) / 2.0)),
        .w = total_grid_w,
        .h = total_grid_h,
    };
    const bar_h: f32 = if (compact) 10.0 else 14.0;
    const grid_bottom = grid_rect.y + grid_rect.h;
    const bottom_space = @max(0.0, bounds.h - grid_bottom);
    const bar_rect: R = .{
        .x = 0,
        .y = @round(@min(bounds.h - bar_h - 2.0, grid_bottom + @max(2.0, (bottom_space - bar_h) / 2.0))),
        .w = @max(1.0, bounds.w),
        .h = bar_h,
    };

    const grid_box = dvui.box(@src(), .{}, .{
        .tag = "home-tile-grid",
        .rect = grid_rect,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    const grid_phys = grid_box.data().borderRectScale().r;
    const prev_clip = dvui.clip(grid_phys);
    const slide_px: f32 = ui.anim_offset * grid_rect.w * 0.18;

    processTileDragInput(ui, ctx, pages, grid_phys, cell_w, cell_h, gap);

    const fresh_pages = home_tiles.resolve(ctx.store.snapshot().home_pages);
    if (ui.current_page >= fresh_pages.len) ui.current_page = fresh_pages.len - 1;
    const page = fresh_pages[ui.current_page];
    const page_target = resolvePageTarget(ctx.store.snapshot(), page, ui.current_page);

    if (ui.drag.isDragging()) {
        drawGridGuides(grid_phys, cell_w, cell_h, gap);
        if (ui.drag.preview) |prev| drawSnapPreview(prev, grid_phys, cell_w, cell_h, gap);
    }

    const scale = dvui.windowRectScale();
    const grid_nat = scale.rectFromPhysical(grid_phys);
    const mouse_phys = dvui.currentWindow().mouse_pt;

    for (page.tiles) |tile| {
        const is_active_drag = ui.drag.isDragging() and ui.drag.tile_id == tile.id;
        var tile_rect = tileRectFor(tile.col, tile.row, tile.col_span, tile.row_span, cell_w, cell_h, gap, slide_px);
        if (is_active_drag) {
            const dx = ui.drag.current_mouse_nat.x - ui.drag.start_mouse_nat.x;
            const dy = ui.drag.current_mouse_nat.y - ui.drag.start_mouse_nat.y;
            if (ui.drag.mode == .moving) {
                tile_rect.x += dx;
                tile_rect.y += dy;
            } else if (ui.drag.mode == .resizing) {
                tile_rect.w = @max(cell_w * 0.6, tile_rect.w + dx);
                tile_rect.h = @max(cell_h * 0.6, tile_rect.h + dy);
            }
        }

        const tile_nat: R = .{ .x = grid_nat.x + tile_rect.x, .y = grid_nat.y + tile_rect.y, .w = tile_rect.w, .h = tile_rect.h };
        const tile_phys = scale.rectToPhysical(tile_nat);
        const allow_click = !ui.drag.isDragging() and (ui.drag.suppress_click_tile_id == null or ui.drag.suppress_click_tile_id.? != tile.id);

        switch (tile.kind) {
            .select_account => {
                if (drawAccountTile(tile, tile_rect, ctx.store.snapshot(), page_target, ctx.avatars, ctx.selection_enabled) and allow_click) {
                    ui.active_picker = .{ .page_account = ui.current_page };
                }
            },
            .select_game => {
                switch (drawGameTile(tile, tile_rect, ctx.store.snapshot(), page_target, ctx.servers, ctx.selection_enabled)) {
                    .game => if (allow_click) {
                        ui.active_picker = .{ .page_game = ui.current_page };
                    },
                    .world => if (allow_click) {
                        ui.active_picker = .{ .page_world = ui.current_page };
                    },
                    .none => {},
                }
            },
            .launch_game => {
                if (drawLaunchTile(tile, tile_rect, ctx.store.snapshot(), page_target, ctx.launcher, ctx.launch_disabled) and allow_click) {
                    ctx.launch_target_out.* = OwnedLaunchTarget.from(page_target);
                }
            },
            .quick_launch => {
                if (drawQuickLaunchTile(tile, tile_rect, ctx.store.snapshot(), ctx.launcher, ctx.launch_disabled) and allow_click) {
                    const ql = tile.quick_launch orelse home_tiles.QuickLaunch{};
                    if (ql.account_id != null and (ql.instance_id != null or ql.server_id != null)) {
                        ctx.launch_target_out.* = OwnedLaunchTarget.from(.{
                            .account_id = ql.account_id,
                            .instance_id = ql.instance_id,
                            .server_id = ql.server_id,
                            .world_folder = ql.world_folder,
                        });
                    } else if (ctx.allow_mutations) {
                        ui.ql_editor.openExisting(ui.current_page, tile);
                    }
                }
            },
            else => {
                if (drawFeatureTile(tile, tile_rect) and allow_click) {
                    triggerFeatureNavigation(ctx.model, ctx.pending, tile.kind);
                }
            },
        }

        // Draw subtle bottom-right resize grip when hovered or resizing.
        if (ctx.allow_mutations and ui.active_picker == .none and !ui.ql_editor.open) {
            const hovered = tile_phys.contains(mouse_phys);
            const handle_sz: f32 = 20.0;
            const handle_nat: R = .{
                .x = tile_nat.x + @max(0, tile_nat.w - handle_sz),
                .y = tile_nat.y + @max(0, tile_nat.h - handle_sz),
                .w = @min(handle_sz, tile_nat.w),
                .h = @min(handle_sz, tile_nat.h),
            };
            const handle_hovered = scale.rectToPhysical(handle_nat).contains(mouse_phys);
            if (handle_hovered and !ui.drag.isDragging()) dvui.cursorSet(.arrow_nw_se);
            if (hovered or (is_active_drag and ui.drag.mode == .resizing)) {
                drawResizeHandleGrip(tile_phys, handle_hovered or (is_active_drag and ui.drag.mode == .resizing));
            }
        }

        // Per-tile right-click menu (runs before blank-area menu so it claims right-clicks on tiles).
        if (!ui.drag.isDragging() and ui.active_picker == .none and !ui.ql_editor.open) {
            if (drawTileContextMenu(ui, ctx, fresh_pages, tile, tile_phys)) {
                dvui.refresh(null, @src(), null);
                break;
            }
        }
    }

    dvui.clipSet(prev_clip);
    grid_box.deinit();

    // Blank-area right-click menu ("Add Tile" + "New Page") works on grid blank cells and outer margins
    if (!ui.drag.isDragging() and ui.active_picker == .none and !ui.ql_editor.open) {
        drawBlankAreaContextMenu(ui, ctx, home_tiles.resolve(ctx.store.snapshot().home_pages), root.data().borderRectScale().r, grid_phys, cell_w, cell_h, gap);
    }

    const current_pages_len = home_tiles.resolve(ctx.store.snapshot().home_pages).len;
    if (ui.current_page >= current_pages_len) ui.current_page = current_pages_len - 1;

    // Wheel & keyboard page switching when no modal is open.
    if (ui.active_picker == .none and !ui.ql_editor.open and current_pages_len > 1) {
        for (dvui.events()) |*event| {
            if (event.handled) continue;
            if (event.evt == .key and event.evt.key.action == .down) {
                if (event.evt.key.code == .left and ui.current_page > 0) {
                    event.handle(@src(), root.data());
                    ui.goToPage(ui.current_page - 1, current_pages_len);
                    break;
                }
                if (event.evt.key.code == .right and ui.current_page + 1 < current_pages_len) {
                    event.handle(@src(), root.data());
                    ui.goToPage(ui.current_page + 1, current_pages_len);
                    break;
                }
            } else if (event.evt == .mouse and event.evt.mouse.action == .wheel_y) {
                if (grid_phys.contains(event.evt.mouse.p)) {
                    if (event.evt.mouse.action.wheel_y < 0 and ui.current_page + 1 < current_pages_len) {
                        event.handle(@src(), root.data());
                        ui.goToPage(ui.current_page + 1, current_pages_len);
                        break;
                    } else if (event.evt.mouse.action.wheel_y > 0 and ui.current_page > 0) {
                        event.handle(@src(), root.data());
                        ui.goToPage(ui.current_page - 1, current_pages_len);
                        break;
                    }
                }
            }
        }
    }

    drawPaginationBar(ui, current_pages_len, bar_rect, compact);
    drawQuickLaunchEditorModal(ui, ctx);
    drawOverlays(ui, ctx);
}
