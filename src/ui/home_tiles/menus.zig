//! Context menus, bottom pagination bar, Quick Launch editor modal, and fullscreen pickers.
const std = @import("std");
const dvui = @import("dvui");
const config = @import("../../core/config.zig");
const home_tiles = config.home_tiles;
const picker_overlays = @import("../picker_overlays.zig");
const accounts_view = @import("../accounts_view.zig");
const game_selection_view = @import("../game_selection_view.zig");
const worlds_view = @import("../worlds_view.zig");
const news_reader_view = @import("../news_reader_view.zig");
const news_manager = @import("../news_manager.zig");
const update_manifest = @import("../../core/update_manifest.zig");
const update_view = @import("../update_view.zig");
const components = @import("../components.zig");
const theme = @import("../theme.zig");
const toast = @import("../toast.zig");
const i18n = @import("../i18n.zig");
const screenshots_media = @import("../screenshots_media.zig");
const tiles_state = @import("state.zig");
const custom_render = @import("custom_render.zig");
const R = dvui.Rect;

const fmt = components.fmt;
const LaunchTarget = tiles_state.LaunchTarget;
const Ui = tiles_state.Ui;
const Context = tiles_state.Context;
const copyOpt = tiles_state.copyOpt;
const findAccount = tiles_state.findAccount;
const findServer = tiles_state.findServer;
const findInstance = tiles_state.findInstance;
const resolvePageTarget = tiles_state.resolvePageTarget;
const resolveQuickPlayInstance = tiles_state.resolveQuickPlayInstance;
const featureMeta = tiles_state.featureMeta;
const persistPages = tiles_state.persistPages;
const updatePageBinding = tiles_state.updatePageBinding;
const saveQuickLaunchTile = tiles_state.saveQuickLaunchTile;
const saveNewsTile = tiles_state.saveNewsTile;
const setUpdateTileChannel = tiles_state.setUpdateTileChannel;

const combo_tile_kinds = [_]home_tiles.Kind{
    .select_account,
    .select_game,
    .launch_game,
};

const game_group_tile_kinds = [_]home_tiles.Kind{
    .instances,
    .mods,
    .worlds,
    .screenshots,
    .java,
    .servers,
    .favorites,
    .game_options,
};

const other_feature_tile_kinds = [_]home_tiles.Kind{
    .tasks,
    .notifications,
    .news,
    .news_carousel,
    .update,
    .logs,
    .settings,
    .appearance,
    .more,
};

const custom_tile_kinds = [_]home_tiles.Kind{
    .text,
    .image,
    .note,
    .recent_play,
    .folder_shortcut,
    .screenshot_showcase,
    .skin_3d,
};

pub fn drawBlankAreaContextMenu(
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
    const nav_t = i18n.t().nav;

    var game_children: [game_group_tile_kinds.len]components.ContextMenuItem = undefined;
    for (game_group_tile_kinds, 0..) |kind, i| {
        const meta = featureMeta(kind);
        game_children[i] = .{
            .label = meta.label,
            .icon = meta.icon,
            .enabled = ctx.allow_mutations,
        };
    }

    var other_children: [other_feature_tile_kinds.len]components.ContextMenuItem = undefined;
    for (other_feature_tile_kinds, 0..) |kind, i| {
        const meta = featureMeta(kind);
        other_children[i] = .{
            .label = meta.label,
            .icon = meta.icon,
            .enabled = ctx.allow_mutations,
        };
    }

    var custom_children: [custom_tile_kinds.len]components.ContextMenuItem = undefined;
    for (custom_tile_kinds, 0..) |kind, i| {
        const meta = featureMeta(kind);
        custom_children[i] = .{
            .label = meta.label,
            .icon = meta.icon,
            .enabled = ctx.allow_mutations,
        };
    }

    const can_add_page = ctx.allow_mutations and pages.len < home_tiles.max_pages;
    const new_page_children = [_]components.ContextMenuItem{
        .{
            .label = home_t.new_page_left,
            .icon = dvui.entypo.chevron_left,
            .enabled = can_add_page,
        },
        .{
            .label = home_t.new_page_right,
            .icon = dvui.entypo.chevron_right,
            .enabled = can_add_page,
        },
    };

    const idx_quick_launch = combo_tile_kinds.len;
    const idx_game_group = idx_quick_launch + 1;
    const idx_custom_group = idx_game_group + 1;
    const idx_other_group = idx_custom_group + 1;
    const idx_set_home = idx_other_group + 1;
    const idx_new_page = idx_set_home + 1;
    const idx_remove_page = idx_new_page + 1;

    var items: [idx_remove_page + 1]components.ContextMenuItem = undefined;
    for (combo_tile_kinds, 0..) |kind, i| {
        const meta = featureMeta(kind);
        const blocked = home_tiles.pageHasKind(page, kind);
        items[i] = .{
            .label = meta.label,
            .icon = meta.icon,
            .enabled = ctx.allow_mutations and !blocked,
        };
    }

    const ql_meta = featureMeta(.quick_launch);
    items[idx_quick_launch] = .{
        .label = ql_meta.label,
        .icon = ql_meta.icon,
        .enabled = ctx.allow_mutations,
        .separator_before = true,
    };

    items[idx_game_group] = .{
        .label = nav_t.game,
        .icon = dvui.entypo.game_controller,
        .enabled = ctx.allow_mutations,
        .separator_before = true,
        .children = &game_children,
    };

    items[idx_custom_group] = .{
        .label = home_t.custom_group,
        .icon = dvui.entypo.brush,
        .enabled = ctx.allow_mutations,
        .children = &custom_children,
    };

    items[idx_other_group] = .{
        .label = home_t.other_group,
        .icon = dvui.entypo.dots_three_horizontal,
        .enabled = ctx.allow_mutations,
        .children = &other_children,
    };

    const is_home_page = ui.current_page == home_tiles.homePageIndex(pages);
    items[idx_set_home] = .{
        .label = home_t.set_as_home_page,
        .icon = dvui.entypo.home,
        .enabled = ctx.allow_mutations and !is_home_page,
        .separator_before = true,
    };

    items[idx_new_page] = .{
        .label = home_t.new_page,
        .icon = dvui.entypo.plus,
        .enabled = can_add_page,
        .children = &new_page_children,
    };

    items[idx_remove_page] = .{
        .label = home_t.remove_page,
        .icon = dvui.entypo.trash,
        .enabled = ctx.allow_mutations and pages.len > 1,
        .destructive = true,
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
        const grid = ctx.store.snapshot().settings.home.gridSize();
        pref_col = @intFromFloat(std.math.clamp(col_f, 0.0, @as(f32, @floatFromInt(grid.cols - 1))));
        pref_row = @intFromFloat(std.math.clamp(row_f, 0.0, @as(f32, @floatFromInt(grid.rows - 1))));
    }

    const arena = dvui.currentWindow().arena();
    if (picked == idx_set_home) {
        const next_pages = home_tiles.setHomePage(arena, pages, ui.current_page) catch return;
        persistPages(ctx.store, next_pages);
        dvui.refresh(null, @src(), null);
        return;
    }

    if (picked == idx_new_page) {
        const child_idx = res.picked_child orelse return;
        const cur = ui.current_page;
        if (child_idx == 0) {
            const next_pages = home_tiles.insertEmptyPage(arena, pages, cur) catch return;
            persistPages(ctx.store, next_pages);
            ui.current_page = cur;
            ui.anim_offset = -1.0;
            dvui.refresh(null, @src(), null);
        } else if (child_idx == 1) {
            const next_pages = home_tiles.insertEmptyPage(arena, pages, cur + 1) catch return;
            persistPages(ctx.store, next_pages);
            ui.goToPage(cur + 1, next_pages.len);
        }
        return;
    }

    if (picked == idx_remove_page) {
        if (pages.len > 1) {
            ui.confirm_remove_page = ui.current_page;
            dvui.refresh(null, @src(), null);
        }
        return;
    }

    if (picked == idx_quick_launch) {
        const defaults = resolvePageTarget(ctx.store.snapshot(), page, ui.current_page);
        ui.ql_editor.openNew(ui.current_page, pref_col, pref_row, defaults);
        return;
    }

    const kind: home_tiles.Kind = if (picked < combo_tile_kinds.len)
        combo_tile_kinds[picked]
    else if (picked == idx_game_group) blk: {
        const child_idx = res.picked_child orelse return;
        if (child_idx >= game_group_tile_kinds.len) return;
        break :blk game_group_tile_kinds[child_idx];
    } else if (picked == idx_custom_group) blk: {
        const child_idx = res.picked_child orelse return;
        if (child_idx >= custom_tile_kinds.len) return;
        break :blk custom_tile_kinds[child_idx];
    } else if (picked == idx_other_group) blk: {
        const child_idx = res.picked_child orelse return;
        if (child_idx >= other_feature_tile_kinds.len) return;
        break :blk other_feature_tile_kinds[child_idx];
    } else return;

    if (kind == .news or kind == .news_carousel) {
        ui.news_editor.openNew(kind, ui.current_page, pref_col, pref_row);
        return;
    }
    switch (kind) {
        .text => {
            ui.text_editor.openNew(ui.current_page, pref_col, pref_row);
            return;
        },
        .image => {
            ui.image_editor.openNew(ui.current_page, pref_col, pref_row);
            return;
        },
        .note => {
            ui.note_editor.openNew(ui.current_page, pref_col, pref_row);
            return;
        },
        .recent_play => {
            ui.recent_editor.openNew(ui.current_page, pref_col, pref_row);
            return;
        },
        .folder_shortcut => {
            ui.folder_editor.openNew(ui.current_page, pref_col, pref_row);
            return;
        },
        .screenshot_showcase => {
            ui.screenshot_editor.openNew(ui.current_page, pref_col, pref_row);
            return;
        },
        .skin_3d => {
            ui.skin_3d_editor.openNew(ui.current_page, pref_col, pref_row);
            return;
        },
        else => {},
    }

    const grid = ctx.store.snapshot().settings.home.gridSize();
    const next_pages = home_tiles.addTileAtGrid(arena, pages, ui.current_page, kind, pref_col, pref_row, null, grid) catch return;
    persistPages(ctx.store, next_pages);
    if (next_pages.len > pages.len) {
        ui.goToPage(next_pages.len - 1, next_pages.len);
    }
}

pub fn drawPaginationBar(ui: *Ui, page_count: usize, rect: R, compact: bool) void {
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
        theme.surface.buttonBackground(&dot);
        if (dot.clicked()) ui.goToPage(p, page_count);
        dot.deinit();
    }
}

pub fn drawQuickLaunchEditorModal(ui: *Ui, ctx: Context) void {
    if (!ui.ql_editor.open) return;
    const home_t = i18n.t().home;
    const doc = ctx.store.snapshot();
    var open = ui.ql_editor.open;
    const window = components.modalWithClose(@src(), home_t.ql_editor_title, 540, &open);
    defer window.deinit();

    const footer_action = components.modalFormActions(@src(), .{
        .save_enabled = ctx.allow_mutations and ui.ql_editor.accountId() != null and (ui.ql_editor.instanceId() != null or ui.ql_editor.serverId() != null),
    });

    const scroll = components.scrollBody(@src());
    defer scroll.deinit();

    _ = components.field(@src(), home_t.ql_label, &ui.ql_editor.label_buf, .{
        .tag = "ql-label-input",
        .gap_after = theme.spacing.field_gap,
    });
    ui.ql_editor.label_len = std.mem.indexOfScalar(u8, &ui.ql_editor.label_buf, 0) orelse ui.ql_editor.label_buf.len;

    components.fieldLabel(@src(), home_t.ql_account);
    const acc_name = if (findAccount(doc, ui.ql_editor.accountId())) |a| a.name else home_t.choose_player;
    if (components.button(@src(), acc_name, .{
        .icon = dvui.entypo.user,
        .expand = true,
        .placement = .footer,
        .label_alignment = 0.0,
        .tag = "ql-pick-account",
    })) {
        ui.active_picker = .ql_account;
    }

    _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.field_gap) });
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
        .placement = .footer,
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
    const has_server = ui.ql_editor.serverId() != null;
    const has_world = !has_server and ui.ql_editor.worldFolder() != null;
    if (resolveQuickPlayInstance(doc, ql_target) != null) {
        _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.field_gap) });
        components.fieldLabel(@src(), home_t.ql_world);
        const world_name = ui.ql_editor.worldFolder() orelse i18n.t().worlds.no_auto_join;
        if (components.button(@src(), world_name, .{
            .icon = dvui.entypo.folder,
            .expand = true,
            .placement = .footer,
            .label_alignment = 0.0,
            .tag = "ql-pick-world",
        })) {
            ui.active_picker = .ql_world;
        }
    }

    // Build context-aware icon source options for server vs instance targets.
    var icon_kinds_buf: [4]home_tiles.QuickLaunchIcon = undefined;
    var icon_labels_buf: [4][]const u8 = undefined;
    var icon_count: usize = 0;

    icon_kinds_buf[icon_count] = .default;
    icon_labels_buf[icon_count] = home_t.ql_icon_default;
    icon_count += 1;

    if (has_server) {
        icon_kinds_buf[icon_count] = .server;
        icon_labels_buf[icon_count] = home_t.ql_icon_server;
        icon_count += 1;
    } else if (ui.ql_editor.instanceId() != null) {
        icon_kinds_buf[icon_count] = .instance;
        icon_labels_buf[icon_count] = home_t.ql_icon_instance;
        icon_count += 1;
        if (has_world) {
            icon_kinds_buf[icon_count] = .world;
            icon_labels_buf[icon_count] = home_t.ql_icon_world;
            icon_count += 1;
        }
    }

    icon_kinds_buf[icon_count] = .none;
    icon_labels_buf[icon_count] = home_t.ql_icon_none;
    icon_count += 1;

    var icon_idx: usize = 0;
    var found_icon_kind = false;
    for (icon_kinds_buf[0..icon_count], 0..) |k, i| {
        if (k == ui.ql_editor.icon_source) {
            icon_idx = i;
            found_icon_kind = true;
            break;
        }
    }
    if (!found_icon_kind) {
        ui.ql_editor.icon_source = .default;
        icon_idx = 0;
    }

    const show_style = ui.ql_editor.icon_source == .server or ui.ql_editor.icon_source == .instance or ui.ql_editor.icon_source == .world;
    _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.field_gap) });
    components.fieldLabel(@src(), home_t.ql_icon_source);
    if (components.dropdown(
        @src(),
        home_t.ql_icon_source,
        icon_labels_buf[0..icon_count],
        .{ .choice = &icon_idx },
        .{},
        .{
            .tag = "ql-icon-source",
            .margin = .{ .h = theme.spacing.field_gap },
        },
    )) {
        ui.ql_editor.icon_source = icon_kinds_buf[icon_idx];
    }

    if (show_style) {
        var style_idx: usize = switch (ui.ql_editor.icon_style) {
            .rounded => 0,
            .backdrop => 1,
            .backdrop_right => 2,
            .backdrop_fill => 3,
        };
        components.fieldLabel(@src(), home_t.ql_icon_style);
        if (components.dropdown(
            @src(),
            home_t.ql_icon_style,
            &.{ home_t.ql_style_rounded, home_t.ql_style_backdrop_left, home_t.ql_style_backdrop_right, home_t.ql_style_backdrop_fill },
            .{ .choice = &style_idx },
            .{},
            .{
                .tag = "ql-icon-style",
                .margin = .{ .h = theme.spacing.field_gap },
            },
        )) {
            ui.ql_editor.icon_style = switch (style_idx) {
                1 => .backdrop,
                2 => .backdrop_right,
                3 => .backdrop_fill,
                else => .rounded,
            };
        }
    }

    var align_idx: usize = if (ui.ql_editor.text_align == .right) 1 else 0;
    components.fieldLabel(@src(), home_t.ql_text_align);
    if (components.dropdown(
        @src(),
        home_t.ql_text_align,
        &.{ home_t.ql_align_left, home_t.ql_align_right },
        .{ .choice = &align_idx },
        .{},
        .{
            .tag = "ql-text-align",
            .margin = R.all(0),
        },
    )) {
        ui.ql_editor.text_align = if (align_idx == 1) .right else .left;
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

pub fn drawNewsTileEditorModal(ui: *Ui, ctx: Context) void {
    if (!ui.news_editor.open) return;
    const home_t = i18n.t().home;
    const is_carousel = ui.news_editor.kind == .news_carousel;
    const prev_pages_len = home_tiles.resolve(ctx.store.snapshot().home_pages).len;
    var open = ui.news_editor.open;
    const window = components.modalWithClose(
        @src(),
        if (is_carousel) home_t.news_carousel_settings else home_t.news_channels_settings,
        440,
        &open,
    );
    defer window.deinit();

    const footer_action = components.modalFormActions(@src(), .{
        .save_enabled = ctx.allow_mutations and ui.news_editor.channels.anyEnabled(),
    });

    const scroll = components.scrollBody(@src());
    defer scroll.deinit();

    if (is_carousel) {
        const count_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .padding = R.all(0),
            .margin = .{ .h = theme.spacing.field_gap },
            .background = false,
        });
        defer count_row.deinit();

        const can_dec = ctx.allow_mutations and ui.news_editor.carousel_count > home_tiles.min_news_carousel_count;
        const can_inc = ctx.allow_mutations and ui.news_editor.carousel_count < home_tiles.max_news_carousel_count;

        const stepper = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .gravity_x = 1,
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        {
            defer stepper.deinit();
            const minus_icon = if (@hasDecl(dvui.entypo, "minus")) dvui.entypo.minus else dvui.entypo.chevron_small_left;
            if (components.iconButton(@src(), "-", minus_icon, .{
                .enabled = can_dec,
                .size = 28,
                .tag = "news-carousel-count-dec",
            })) {
                ui.news_editor.carousel_count -= 1;
            }
            const count_text = fmt("{d}", .{ui.news_editor.carousel_count});
            dvui.labelNoFmt(@src(), count_text, .{ .align_x = 0.5, .align_y = 0.5 }, .{
                .font = theme.bodyFont(),
                .min_size_content = .{ .w = 36 },
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = .{ .x = 6, .w = 6 },
                .background = false,
            });
            const plus_icon = if (@hasDecl(dvui.entypo, "plus")) dvui.entypo.plus else dvui.entypo.chevron_small_right;
            if (components.iconButton(@src(), "+", plus_icon, .{
                .enabled = can_inc,
                .size = 28,
                .tag = "news-carousel-count-inc",
            })) {
                ui.news_editor.carousel_count += 1;
            }
        }

        dvui.labelNoFmt(@src(), home_t.news_carousel_count, .{ .align_y = 0.5 }, .{
            .font = theme.bodyFont(),
            .expand = .horizontal,
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
    }

    if (is_carousel) {
        _ = components.toggle(@src(), &ui.news_editor.carousel_autoplay, home_t.news_carousel_autoplay, .{
            .enabled = ctx.allow_mutations,
        });

        if (ui.news_editor.carousel_autoplay) {
            const interval_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .padding = R.all(0),
                .margin = .{ .h = theme.spacing.field_gap },
                .background = false,
            });
            defer interval_row.deinit();

            const can_dec_i = ctx.allow_mutations and ui.news_editor.carousel_interval_s > home_tiles.min_news_carousel_interval_s;
            const can_inc_i = ctx.allow_mutations and ui.news_editor.carousel_interval_s < home_tiles.max_news_carousel_interval_s;

            const i_stepper = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .gravity_x = 1,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            {
                defer i_stepper.deinit();
                const minus_icon = if (@hasDecl(dvui.entypo, "minus")) dvui.entypo.minus else dvui.entypo.chevron_small_left;
                if (components.iconButton(@src(), "-", minus_icon, .{
                    .enabled = can_dec_i,
                    .size = 28,
                    .tag = "news-carousel-interval-dec",
                })) {
                    ui.news_editor.carousel_interval_s -= 1;
                }
                const interval_text = fmt("{d}s", .{ui.news_editor.carousel_interval_s});
                dvui.labelNoFmt(@src(), interval_text, .{ .align_x = 0.5, .align_y = 0.5 }, .{
                    .font = theme.bodyFont(),
                    .min_size_content = .{ .w = 36 },
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = .{ .x = 6, .w = 6 },
                    .background = false,
                });
                const plus_icon = if (@hasDecl(dvui.entypo, "plus")) dvui.entypo.plus else dvui.entypo.chevron_small_right;
                if (components.iconButton(@src(), "+", plus_icon, .{
                    .enabled = can_inc_i,
                    .size = 28,
                    .tag = "news-carousel-interval-inc",
                })) {
                    ui.news_editor.carousel_interval_s += 1;
                }
            }

            dvui.labelNoFmt(@src(), home_t.news_carousel_interval, .{ .align_y = 0.5 }, .{
                .font = theme.bodyFont(),
                .expand = .horizontal,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
        }
    }

    dvui.labelNoFmt(@src(), if (is_carousel) home_t.news_carousel_channels_hint else home_t.news_channels_hint, .{}, .{
        .font = theme.captionFont(),
        .color_text = .{ .color = theme.colors.muted },
        .expand = .horizontal,
        .padding = R.all(0),
        .margin = .{ .h = theme.spacing.field_gap },
        .background = false,
    });

    const count = ui.news_editor.channels.enabledCount();
    _ = components.toggle(@src(), &ui.news_editor.channels.official_news, home_t.news_feed_official, .{
        .enabled = ctx.allow_mutations and (!ui.news_editor.channels.official_news or count > 1),
    });
    _ = components.toggle(@src(), &ui.news_editor.channels.java_patch_notes, home_t.news_feed_patch_notes, .{
        .enabled = ctx.allow_mutations and (!ui.news_editor.channels.java_patch_notes or count > 1),
    });
    _ = components.toggle(@src(), &ui.news_editor.channels.zh_minecraft_wiki, home_t.news_feed_zh_wiki, .{
        .enabled = ctx.allow_mutations and (!ui.news_editor.channels.zh_minecraft_wiki or count > 1),
    });

    switch (footer_action) {
        .save => {
            saveNewsTile(ctx.store, &ui.news_editor);
            ui.news_editor.open = false;
            const next_pages_len = home_tiles.resolve(ctx.store.snapshot().home_pages).len;
            if (next_pages_len > prev_pages_len) {
                ui.goToPage(next_pages_len - 1, next_pages_len);
            }
        },
        .cancel => ui.news_editor.open = false,
        .none => {
            if (!open) ui.news_editor.open = false;
        },
    }
}

pub fn drawStandalonePagePicker(
    ui: *Ui,
    ctx: Context,
    root_data: *dvui.WidgetData,
    grid_rect: R,
    t: f32,
) void {
    const picker = ui.picker_transition.picker;
    if (picker == .none or t <= 0.001) return;

    const doc = ctx.store.snapshot();
    const pages = home_tiles.resolve(doc.home_pages);
    const target_rect: R = .{
        .x = @round(grid_rect.x),
        .y = @round(grid_rect.y),
        .w = @max(1.0, @round(grid_rect.w)),
        .h = @max(1.0, @round(grid_rect.h)),
    };

    const origin = ui.picker_transition.origin_rect;
    const cur_rect: R = if (t >= 0.999 or origin.w <= 0 or origin.h <= 0) target_rect else .{
        .x = origin.x + (target_rect.x - origin.x) * t,
        .y = origin.y + (target_rect.y - origin.y) * t,
        .w = @max(1.0, origin.w + (target_rect.w - origin.w) * t),
        .h = @max(1.0, origin.h + (target_rect.h - origin.h) * t),
    };

    const inset: f32 = if (target_rect.h < theme.style.layout.compact_height)
        theme.style.layout.compact_modal_padding
    else
        theme.spacing.modal_padding;
    const radius = theme.cardRadius();

    const title_text: []const u8 = switch (picker) {
        .page_account => i18n.t().accounts.title,
        .page_game => i18n.t().game_selection.title,
        .page_world => i18n.t().worlds.choose_world,
        .page_news => i18n.t().home.tile_news,
        .page_update => blk: {
            const current = update_manifest.currentBuild();
            const ver_label = if (current.release_tag.len > 0) current.release_tag else fmt("v{s}", .{current.version});
            break :blk fmt("{s} · {s}", .{ i18n.t().home.update_view_title, ver_label });
        },
        .page_screenshot => if (ui.screenshotOverlayPath()) |p| std.fs.path.basename(p) else i18n.t().screenshots.title,
        else => return,
    };
    const panel_tag: []const u8 = switch (picker) {
        .page_account => "account-picker-overlay",
        .page_game => "game-picker-overlay",
        .page_world => "world-picker-overlay",
        .page_news => "news-reader-overlay",
        .page_update => "update-view-overlay",
        .page_screenshot => "screenshot-view-overlay",
        else => return,
    };
    const id_extra: usize = switch (picker) {
        .page_account => 101,
        .page_game => 102,
        .page_world => 103,
        .page_news => 104,
        .page_update => 105,
        .page_screenshot => 106,
        else => return,
    };
    const allow_dismiss = switch (picker) {
        .page_account => if (ctx.accounts_ui) |u| !accounts_view.hasOpenDialog(u) else true,
        else => true,
    };

    const animating_panel = t < 0.999;
    if (animating_panel) theme.pushSuppressMaterial();
    defer if (animating_panel) theme.popSuppressMaterial();

    const panel_alpha = std.math.clamp(t * 4.0, 0.0, 1.0);
    const prev_panel_alpha = if (panel_alpha < 0.999) dvui.alpha(panel_alpha) else @as(?f32, null);
    defer if (prev_panel_alpha) |pa| dvui.alphaSet(pa);

    const panel = theme.panel(@src(), .{ .dir = .vertical }, .{
        .id_extra = id_extra,
        .tag = panel_tag,
        .rect = cur_rect,
        .padding = R.all(@max(0, inset - 1)),
        .margin = R.all(0),
        .border = R.all(1),
        .corners = .all(radius),
        .background = true,
        .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_border = .{ .color = theme.colors.control_outline },
    });
    defer panel.deinit();

    const panel_phys = panel.data().borderRectScale().r;
    const root_phys = root_data.borderRectScale().r;
    if (ui.picker_transition.opening and allow_dismiss) {
        for (dvui.events()) |*event| {
            if (event.handled) continue;
            if (event.evt == .key and event.evt.key.action == .down and event.evt.key.code == .escape) {
                if (dvui.eventMatch(event, .{ .id = root_data.id, .focus_id = dvui.focusedWidgetIdInCurrentSubwindow(), .r = root_phys })) {
                    event.handle(@src(), root_data);
                    ui.closePagePicker();
                    break;
                }
            } else if (t >= 0.95 and event.evt == .mouse and event.evt.mouse.action == .press) {
                if (!panel_phys.contains(event.evt.mouse.p) and dvui.eventMatch(event, .{ .id = root_data.id, .r = root_phys })) {
                    event.handle(@src(), root_data);
                    ui.closePagePicker();
                    break;
                }
            }
        }
    }

    const content_alpha = std.math.clamp((t - 0.25) / 0.65, 0.0, 1.0);
    if (content_alpha <= 0.01) return;

    // Inner panels/cards/buttons layer cleanly over the outer panel surface
    // instead of re-sampling the root wallpaper (matching fullscreenModal).
    theme.pushSuppressBackdrop();
    defer theme.popSuppressBackdrop();

    const prev_clip = dvui.clip(panel.data().contentRectScale().r);
    defer dvui.clipSet(prev_clip);
    const prev_content_alpha = if (content_alpha < 0.999) dvui.alpha(content_alpha) else @as(?f32, null);
    defer if (prev_content_alpha) |ca| dvui.alphaSet(ca);

    // Pin inner layout to an explicit settled rect so DVUI never clamps it to
    // cur_rect during zoom (preventing card_grid column reflow and text flicker).
    const target_content_w = @max(1.0, target_rect.w - 2.0 * inset);
    const target_content_h = @max(1.0, target_rect.h - 2.0 * inset);
    const content_box = dvui.box(@src(), .{ .dir = .vertical }, .{
        .rect = .{ .x = 0, .y = 0, .w = target_content_w, .h = target_content_h },
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer content_box.deinit();

    {
        const header = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .min_size_content = .height(28),
            .padding = R.all(0),
            .margin = .{ .h = theme.spacing.card_gap },
            .background = false,
        });
        defer header.deinit();

        {
            const right_actions = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .gravity_x = 1,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = .{ .x = 12 },
                .background = false,
            });
            defer right_actions.deinit();

            if (picker == .page_news and ui.picker_transition.opening) {
                const home_t = i18n.t().home;
                const channels = resolveNewsTileChannels(pages, ui.current_page, ui.picker_transition.origin_tile_id);
                if (!ui.news_feed.isEnabled(channels)) {
                    ui.news_feed = news_manager.Feed.firstEnabled(channels);
                    ui.selectNewsEntry(null);
                }
                if (channels.official_news and drawReaderFeedPill(@src(), 1, home_t.news_feed_official, ui.news_feed == .official_news)) {
                    ui.news_feed = .official_news;
                    ui.selectNewsEntry(null);
                    if (ctx.news) |mgr| mgr.ensureLoaded(ui.news_feed);
                }
                if (channels.java_patch_notes and drawReaderFeedPill(@src(), 2, home_t.news_feed_patch_notes, ui.news_feed == .java_patch_notes)) {
                    ui.news_feed = .java_patch_notes;
                    ui.selectNewsEntry(null);
                    if (ctx.news) |mgr| mgr.ensureLoaded(ui.news_feed);
                }
                if (channels.zh_minecraft_wiki and drawReaderFeedPill(@src(), 3, home_t.news_feed_zh_wiki, ui.news_feed == .zh_minecraft_wiki)) {
                    ui.news_feed = .zh_minecraft_wiki;
                    ui.selectNewsEntry(null);
                    if (ctx.news) |mgr| mgr.ensureLoaded(ui.news_feed);
                }
                const refresh_icon = if (@hasDecl(dvui.entypo, "cw")) dvui.entypo.cw else dvui.entypo.cycle;
                if (components.iconButton(@src(), home_t.news_refresh, refresh_icon, .{
                    .variant = .ghost,
                    .id_extra = 10,
                    .tag = "news-reader-refresh",
                })) {
                    if (ctx.news) |mgr| mgr.refresh(ui.news_feed);
                }
                const sep = dvui.box(@src(), .{}, .{
                    .min_size_content = .{ .w = 1, .h = 16 },
                    .max_size_content = .size(.{ .w = 1, .h = 16 }),
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = .{ .x = 6, .w = 6 },
                    .background = true,
                    .color_fill = .{ .color = theme.colors.outline },
                    .role = .none,
                });
                sep.deinit();
            } else if (picker == .page_update and ui.picker_transition.opening) {
                const home_t = i18n.t().home;
                if (drawReaderFeedPill(@src(), 21, home_t.update_channel_stable, ui.update_channel == .stable)) {
                    ui.update_channel = .stable;
                    ui.update_selected_tag_len = 0;
                }
                if (drawReaderFeedPill(@src(), 22, home_t.update_channel_dev, ui.update_channel == .dev)) {
                    ui.update_channel = .dev;
                    ui.update_selected_tag_len = 0;
                }
                const refresh_icon = if (@hasDecl(dvui.entypo, "cw")) dvui.entypo.cw else dvui.entypo.cycle;
                const loading = if (ctx.update) |mgr| mgr.index_phase == .loading else false;
                if (components.iconButton(@src(), home_t.update_refresh, refresh_icon, .{
                    .variant = .ghost,
                    .enabled = !loading,
                    .id_extra = 23,
                    .tag = "update-refresh",
                })) {
                    if (ctx.update) |mgr| mgr.refreshIndex();
                }
                const sep = dvui.box(@src(), .{}, .{
                    .min_size_content = .{ .w = 1, .h = 16 },
                    .max_size_content = .size(.{ .w = 1, .h = 16 }),
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = .{ .x = 6, .w = 6 },
                    .background = true,
                    .color_fill = .{ .color = theme.colors.outline },
                    .role = .none,
                });
                sep.deinit();
            } else if (picker == .page_screenshot and ui.picker_transition.opening) {
                const s_t = i18n.t().screenshots;
                const arena_h = dvui.currentWindow().arena();
                const active_io: ?std.Io = if (dvui.App.main_init) |mi| mi.io else null;
                const cur_path = ui.screenshotOverlayPath();
                const has_path = cur_path != null;

                const copy_icon = if (@hasDecl(dvui.entypo, "copy")) dvui.entypo.copy else dvui.entypo.clipboard;
                if (components.iconButton(@src(), s_t.action_copy, copy_icon, .{
                    .variant = .ghost,
                    .enabled = has_path and ctx.screenshots != null,
                    .size = 26,
                    .id_extra = 31,
                    .tag = "ss-overlay-copy",
                })) {
                    if (ctx.screenshots) |mgr| {
                        screenshots_media.copyWithToast(mgr, active_io, cur_path.?);
                    }
                }

                const open_icon = if (@hasDecl(dvui.entypo, "popup")) dvui.entypo.popup else dvui.entypo.export_icon;
                if (components.iconButton(@src(), s_t.action_open, open_icon, .{
                    .variant = .ghost,
                    .enabled = has_path,
                    .size = 26,
                    .id_extra = 32,
                    .tag = "ss-overlay-open",
                })) {
                    screenshots_media.openWithToast(arena_h, cur_path.?);
                }

                if (components.iconButton(@src(), s_t.action_reveal, dvui.entypo.folder, .{
                    .variant = .ghost,
                    .enabled = has_path and ctx.screenshots != null,
                    .size = 26,
                    .id_extra = 33,
                    .tag = "ss-overlay-reveal",
                })) {
                    if (ctx.screenshots) |mgr| {
                        screenshots_media.revealWithToast(mgr, arena_h, cur_path.?);
                    }
                }

                const manage_icon = if (@hasDecl(dvui.entypo, "grid")) dvui.entypo.grid else dvui.entypo.images;
                if (components.iconButton(@src(), s_t.action_manage, manage_icon, .{
                    .variant = .ghost,
                    .size = 26,
                    .id_extra = 34,
                    .tag = "ss-overlay-manage",
                })) {
                    if (ctx.screenshots_ui) |sui| {
                        sui.focusTarget(ui.screenshotOverlayInstance(), cur_path);
                    }
                    ui.closePagePicker();
                    ctx.pending.* = .open_screenshots;
                }

                const sep = dvui.box(@src(), .{}, .{
                    .min_size_content = .{ .w = 1, .h = 16 },
                    .max_size_content = .size(.{ .w = 1, .h = 16 }),
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = .{ .x = 6, .w = 6 },
                    .background = true,
                    .color_fill = .{ .color = theme.colors.outline },
                    .role = .none,
                });
                sep.deinit();
            }
            if (components.iconButton(@src(), i18n.t().common.close, dvui.entypo.cross, .{
                .variant = .ghost,
                .id_extra = 11,
                .tag = "fullscreen-modal-close",
            }) and ui.picker_transition.opening) {
                ui.closePagePicker();
            }
        }

        dvui.labelNoFmt(@src(), title_text, .{ .ellipsize = true, .align_y = 0.5 }, .{
            .font = theme.titleFont(),
            .color_text = .{ .color = theme.colors.foreground },
            .expand = .horizontal,
            .max_size_content = .width(0),
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
    }

    const interactive = ui.picker_transition.opening and t >= 0.70;
    switch (picker) {
        .page_account => |page_idx| {
            const p = @min(page_idx, pages.len - 1);
            const target = resolvePageTarget(doc, pages[p], p);
            if (ctx.accounts_ui) |u| {
                if (ctx.accounts) |mgr| {
                    if (accounts_view.drawPickerBody(u, ctx.store, mgr, ctx.avatars, target.account_id, ctx.selection_enabled and interactive, true)) |picked_id| {
                        if (p == home_tiles.homePageIndex(pages)) {
                            u.queueSelect(picked_id);
                        }
                        updatePageBinding(ctx.store, p, .account, picked_id);
                        ui.closePagePicker();
                    }
                    return;
                }
            }
            components.emptyState(@src(), i18n.t().home.no_players);
        },
        .page_game => |page_idx| {
            const p = @min(page_idx, pages.len - 1);
            const target = resolvePageTarget(doc, pages[p], p);
            switch (game_selection_view.drawPickerBody(
                target.instance_id,
                target.server_id,
                &ui.instances_expanded,
                &ui.servers_expanded,
                doc,
                ctx.servers,
                ctx.selection_enabled and interactive,
                ctx.model.launch_error,
            )) {
                .instance => |id| if (ctx.selection_enabled) {
                    ctx.model.launch_error = null;
                    updatePageBinding(ctx.store, p, .instance, id);
                    ctx.servers.clear();
                    ui.closePagePicker();
                },
                .server => |id| if (ctx.selection_enabled) {
                    ctx.model.launch_error = null;
                    updatePageBinding(ctx.store, p, .server, id);
                    ui.closePagePicker();
                },
                .none => {},
            }
        },
        .page_world => |page_idx| {
            const p = @min(page_idx, pages.len - 1);
            const target = resolvePageTarget(doc, pages[p], p);
            const inst = resolveQuickPlayInstance(doc, target);
            if (inst) |i| {
                if (ui.picker_transition.opening) syncWorldPicker(ctx.worlds, i);
                switch (worlds_view.drawPickerBody(
                    target.world_folder,
                    i,
                    ctx.worlds,
                    ctx.selection_enabled and interactive,
                    ctx.model.launch_error,
                )) {
                    .select => |folder| if (ctx.selection_enabled) {
                        ctx.model.launch_error = null;
                        updatePageBinding(ctx.store, p, .world, folder);
                        ui.closePagePicker();
                    },
                    .none => {},
                }
            } else {
                components.emptyState(@src(), i18n.t().home.world_autostart_unsupported);
            }
        },
        .page_news => {
            news_reader_view.drawBody(
                ctx.news,
                &ui.news_feed,
                &ui.news_selected_id,
                &ui.news_selected_id_len,
                &ui.news_scroll_to_selected,
                interactive,
            );
        },
        .page_update => {
            update_view.drawBody(
                ctx.update,
                &ui.update_channel,
                &ui.update_selected_tag,
                &ui.update_selected_tag_len,
                doc.settings.effectiveDisableUpdateInstall(),
                interactive,
            );
        },
        .page_screenshot => {
            const active_io: ?std.Io = if (dvui.App.main_init) |mi| mi.io else null;
            custom_render.drawScreenshotOverlayBody(ui, ctx.screenshots, active_io, interactive);
        },
        else => {},
    }
}

fn syncWorldPicker(worlds: anytype, inst: config.Instance) void {
    const snap = worlds.snapshot();
    const matched = if (snap.instance) |cur| std.mem.eql(u8, cur.id, inst.id) and std.mem.eql(u8, cur.name, inst.name) else false;
    if (!matched and !worlds.hasBackgroundWork()) {
        worlds.select(inst) catch {};
        dvui.refresh(null, @src(), null);
    } else if (matched and !worlds.hasBackgroundWork() and worlds.pollWatch()) {
        worlds.refreshSilent() catch {};
    } else if (worlds.hasBackgroundWork()) {
        dvui.refresh(null, @src(), null);
    }
}

fn resolveNewsTileChannels(pages: []const home_tiles.Page, page_idx: usize, tile_id: u32) home_tiles.NewsChannels {
    if (page_idx < pages.len) {
        for (pages[page_idx].tiles) |tile| {
            if (tile.id == tile_id) return tile.resolvedNewsChannels();
        }
    }
    for (pages) |page| {
        for (page.tiles) |tile| {
            if (tile.id == tile_id) return tile.resolvedNewsChannels();
        }
    }
    return .{};
}

fn drawReaderFeedPill(src: std.builtin.SourceLocation, id_extra: usize, label: []const u8, active: bool) bool {
    var btn: dvui.ButtonWidget = undefined;
    btn.init(src, .{ .draw_focus = false }, .{
        .id_extra = id_extra,
        .label = .{ .text = label },
        .gravity_y = 0.5,
        .padding = .{ .x = 10, .w = 10, .y = 5, .h = 5 },
        .margin = .{ .w = 6 },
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

pub fn drawOverlays(ui: *Ui, ctx: Context) void {
    const doc = ctx.store.snapshot();
    var open = true;
    switch (ui.active_picker) {
        .none, .page_account, .page_game, .page_world, .page_news, .page_update, .page_screenshot => return,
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
            if (inst) |i| syncWorldPicker(ctx.worlds, i);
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

pub fn drawTileContextMenu(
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

    var items_buf: [6]components.ContextMenuItem = undefined;
    var count: usize = 0;
    const is_editable_tile = switch (tile.kind) {
        .select_account, .select_game, .quick_launch, .news, .news_carousel, .text, .image, .note, .recent_play, .folder_shortcut, .screenshot_showcase, .skin_3d => true,
        else => false,
    };
    const edit_idx: ?usize = if (is_editable_tile) blk: {
        const idx = count;
        items_buf[count] = .{
            .label = switch (tile.kind) {
                .news => home_t.news_channels_settings,
                .news_carousel => home_t.news_carousel_settings,
                .quick_launch => home_t.edit_quick_launch,
                else => home_t.edit_tile,
            },
            .icon = dvui.entypo.edit,
            .enabled = ctx.allow_mutations,
        };
        count += 1;
        break :blk idx;
    } else null;

    const update_channel_idx: ?usize = if (tile.kind == .update) blk: {
        const idx = count;
        const next_label = if (tile.resolvedUpdateChannel() == .stable)
            home_t.update_channel_dev
        else
            home_t.update_channel_stable;
        items_buf[count] = .{
            .label = fmt("{s}: {s}", .{ home_t.update_switch_channel, next_label }),
            .icon = dvui.entypo.cog,
            .enabled = ctx.allow_mutations,
        };
        count += 1;
        break :blk idx;
    } else null;

    const update_refresh_idx: ?usize = if (tile.kind == .update) blk: {
        const idx = count;
        items_buf[count] = .{
            .label = home_t.update_refresh,
            .icon = dvui.entypo.cycle,
            .enabled = ctx.update != null,
        };
        count += 1;
        break :blk idx;
    } else null;

    const prev_idx = count;
    items_buf[count] = .{
        .label = home_t.move_prev_page,
        .icon = dvui.entypo.chevron_small_left,
        .enabled = can_prev,
        .separator_before = edit_idx != null or update_channel_idx != null,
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
        switch (tile.kind) {
            .select_account => ui.account_tile_editor.openExisting(ui.current_page, tile),
            .select_game => ui.game_tile_editor.openExisting(ui.current_page, tile),
            .news, .news_carousel => ui.news_editor.openExisting(ui.current_page, tile),
            .quick_launch => ui.ql_editor.openExisting(ui.current_page, tile),
            .text => ui.text_editor.openExisting(ui.current_page, tile),
            .image => ui.image_editor.openExisting(ui.current_page, tile),
            .note => ui.note_editor.openExisting(ui.current_page, tile),
            .recent_play => ui.recent_editor.openExisting(ui.current_page, tile),
            .folder_shortcut => ui.folder_editor.openExisting(ui.current_page, tile),
            .screenshot_showcase => ui.screenshot_editor.openExisting(ui.current_page, tile),
            .skin_3d => ui.skin_3d_editor.openExisting(ui.current_page, tile),
            else => {},
        }
    } else if (update_channel_idx != null and picked == update_channel_idx.?) {
        const next_ch: home_tiles.UpdateChannel = if (tile.resolvedUpdateChannel() == .stable) .dev else .stable;
        setUpdateTileChannel(ctx.store, tile.id, next_ch);
    } else if (update_refresh_idx != null and picked == update_refresh_idx.?) {
        if (ctx.update) |mgr| mgr.refreshIndex();
    } else if (picked == prev_idx and can_prev) {
        if (home_tiles.moveTileToPageGrid(arena, pages, tile.id, ui.current_page - 1, ctx.store.snapshot().settings.home.gridSize())) |next_pages| {
            persistPages(ctx.store, next_pages);
            ui.goToPage(ui.current_page - 1, next_pages.len);
            return true;
        } else |_| {}
    } else if (picked == next_idx and can_next) {
        if (home_tiles.moveTileToPageGrid(arena, pages, tile.id, ui.current_page + 1, ctx.store.snapshot().settings.home.gridSize())) |next_pages| {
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

pub fn drawRemovePageConfirmModal(ui: *Ui, ctx: Context) void {
    const page_idx = ui.confirm_remove_page orelse return;
    const home_t = i18n.t().home;
    const doc = ctx.store.snapshot();
    const pages = home_tiles.resolve(doc.home_pages);
    if (pages.len <= 1 or page_idx >= pages.len) {
        ui.confirm_remove_page = null;
        return;
    }

    var open = true;
    const window = components.modalWithClose(@src(), home_t.remove_page_title, 420, &open);
    defer window.deinit();

    const action = components.modalFormActions(@src(), .{
        .save_label = home_t.remove_page,
        .save_enabled = ctx.allow_mutations and pages.len > 1,
    });

    dvui.labelNoFmt(@src(), home_t.remove_page_confirm, .{}, .{
        .font = theme.bodyFont(),
        .color_text = .{ .color = theme.colors.foreground },
        .margin = .{ .h = theme.spacing.field_gap },
        .background = false,
    });

    switch (action) {
        .save => {
            const arena = dvui.currentWindow().arena();
            if (home_tiles.removePage(arena, pages, page_idx)) |next_pages| {
                persistPages(ctx.store, next_pages);
                if (ui.current_page >= next_pages.len) {
                    ui.current_page = next_pages.len - 1;
                }
            } else |_| {}
            ui.confirm_remove_page = null;
            dvui.refresh(null, @src(), null);
        },
        .cancel => ui.confirm_remove_page = null,
        .none => {
            if (!open) ui.confirm_remove_page = null;
        },
    }
}
