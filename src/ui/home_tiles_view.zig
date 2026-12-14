//! Full-home fixed-grid paged tile workspace (public facade).
//!
//! Submodules under `src/ui/home_tiles/`:
//! - `state.zig`:  workspace types, target resolution, and Store mutations
//! - `render.zig`: responsive tile renderers across all tile kinds
//! - `drag.zig`:   grid geometry, drag-to-move, drag-to-resize, and snap previews
//! - `menus.zig`:  context menus, pagination bar, Quick Launch editor, and picker overlays
const dvui = @import("dvui");
const config = @import("../core/config.zig");
const components = @import("components.zig");
const theme = @import("theme.zig");
const home_tiles = config.home_tiles;
const R = dvui.Rect;

const tiles_state = @import("home_tiles/state.zig");
const render = @import("home_tiles/render.zig");
const custom_render = @import("home_tiles/custom_render.zig");
const custom_editors = @import("home_tiles/custom_editors.zig");
const media = @import("home_tiles/media.zig");
const drag = @import("home_tiles/drag.zig");
const menus = @import("home_tiles/menus.zig");
const toast = @import("toast.zig");
const i18n = @import("i18n.zig");

pub const LaunchTarget = tiles_state.LaunchTarget;
pub const OwnedLaunchTarget = tiles_state.OwnedLaunchTarget;
pub const ActivePicker = tiles_state.ActivePicker;
pub const QuickLaunchEditor = tiles_state.QuickLaunchEditor;
pub const DragMode = tiles_state.DragMode;
pub const TileDrag = tiles_state.TileDrag;
pub const Ui = tiles_state.Ui;
pub const Context = tiles_state.Context;
pub const resolvePageTarget = tiles_state.resolvePageTarget;
pub const hasServerTiles = tiles_state.hasServerTiles;

const triggerFeatureNavigation = tiles_state.triggerFeatureNavigation;
const drawAccountTile = render.drawAccountTile;
const drawGameTile = render.drawGameTile;
const drawLaunchTile = render.drawLaunchTile;
const drawQuickLaunchTile = render.drawQuickLaunchTile;
const drawTasksTile = render.drawTasksTile;
const drawNotificationsTile = render.drawNotificationsTile;
const drawNewsTile = render.drawNewsTile;
const drawNewsCarouselTile = render.drawNewsCarouselTile;
const drawUpdateTile = render.drawUpdateTile;
const drawFeatureTile = render.drawFeatureTile;
const tileRectFor = drag.tileRectFor;
const drawGridGuides = drag.drawGridGuides;
const drawSnapPreview = drag.drawSnapPreview;
const drawResizeHandleGrip = drag.drawResizeHandleGrip;
const drawMoveHandleGrip = drag.drawMoveHandleGrip;
const processTileDragInput = drag.processTileDragInput;
const drawTileContextMenu = menus.drawTileContextMenu;
const drawBlankAreaContextMenu = menus.drawBlankAreaContextMenu;
const drawPaginationBar = menus.drawPaginationBar;
const drawQuickLaunchEditorModal = menus.drawQuickLaunchEditorModal;
const drawNewsTileEditorModal = menus.drawNewsTileEditorModal;
const drawStandalonePagePicker = menus.drawStandalonePagePicker;
const drawOverlays = menus.drawOverlays;

pub fn draw(ui: *Ui, ctx: Context) void {
    custom_editors.pollFilePicker(ui, ctx);
    const doc = ctx.store.snapshot();
    const pages = home_tiles.resolve(doc.home_pages);
    if (!ui.page_initialized) {
        ui.current_page = home_tiles.homePageIndex(pages);
        ui.page_initialized = true;
    }
    if (ui.current_page >= pages.len) ui.current_page = pages.len - 1;

    // Decay page-flip slide animation smoothly.
    if (@abs(ui.anim_offset) > 0.005) {
        ui.anim_offset *= 0.72;
        if (@abs(ui.anim_offset) <= 0.005) ui.anim_offset = 0;
        dvui.refresh(null, @src(), null);
    }

    const picker_t = ui.picker_transition.step(dvui.frameTimeNS());
    const page_picker_visible = ui.hasPagePickerVisible();
    const grid_alpha: f32 = if (page_picker_visible) @import("std").math.clamp(1.0 - picker_t * 2.2, 0.0, 1.0) else 1.0;
    const grid_interactive = !page_picker_visible and ui.active_picker == .none and !ui.anyEditorOpen();

    const hs = doc.settings.home;
    const grid = hs.gridSize();
    const layout_editable = ctx.allow_mutations and !hs.lock_layout;

    const viewport = dvui.windowRect();
    const compact = viewport.w < 720 or viewport.h < 480;
    const outer_pad: f32 = switch (hs.outer_margin) {
        .compact => if (compact) 10.0 else 14.0,
        .normal => if (compact) 16.0 else 24.0,
        .relaxed => if (compact) 22.0 else 36.0,
    };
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
    const min_avail = @min(avail_w, avail_h);
    const gap: f32 = switch (hs.tile_gap) {
        .compact => @max(4.0, @min(6.0, @round(min_avail * 0.008))),
        .normal => @max(6.0, @min(10.0, @round(min_avail * 0.014))),
        .relaxed => @max(10.0, @min(16.0, @round(min_avail * 0.022))),
    };
    const cols_f: f32 = @floatFromInt(grid.cols);
    const rows_f: f32 = @floatFromInt(grid.rows);
    const max_cell_w: f32 = (avail_w - gap * (cols_f - 1.0)) / cols_f;
    const max_cell_h: f32 = (avail_h - gap * (rows_f - 1.0)) / rows_f;
    const cell_w: f32 = switch (hs.cell_mode) {
        .square => @max(1.0, @min(max_cell_w, max_cell_h)),
        .stretch => @max(1.0, max_cell_w),
    };
    const cell_h: f32 = switch (hs.cell_mode) {
        .square => @max(1.0, @min(max_cell_w, max_cell_h)),
        .stretch => @max(1.0, max_cell_h),
    };
    const total_grid_w: f32 = cols_f * cell_w + (cols_f - 1.0) * gap;
    const total_grid_h: f32 = rows_f * cell_h + (rows_f - 1.0) * gap;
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

    const workspace_phys = root.data().borderRectScale().r;
    const fresh_pages = if (grid_interactive) blk: {
        const grid_box_probe = dvui.box(@src(), .{}, .{
            .rect = grid_rect,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        const grid_phys_probe = grid_box_probe.data().borderRectScale().r;
        grid_box_probe.deinit();
        processTileDragInput(ui, ctx, pages, grid_phys_probe, cell_w, cell_h, gap, grid, layout_editable);
        break :blk home_tiles.resolve(ctx.store.snapshot().home_pages);
    } else pages;
    if (ui.current_page >= fresh_pages.len) ui.current_page = fresh_pages.len - 1;

    // Ctrl + wheel flips Home pages anywhere on the workspace (including over scrollable tiles
    // and regardless of plain wheel_paging), processed before tiles so scroll areas don't steal it.
    if (grid_interactive and !ui.drag.isDragging() and !components.isContextMenuOpen() and fresh_pages.len > 1) {
        for (dvui.events()) |*event| {
            if (event.handled) continue;
            if (event.evt == .mouse and event.evt.mouse.action == .wheel_y and event.evt.mouse.mod.control()) {
                if (dvui.eventMatch(event, .{ .id = root.data().id, .r = workspace_phys })) {
                    const dy = if (hs.wheel_invert) -event.evt.mouse.action.wheel_y else event.evt.mouse.action.wheel_y;
                    event.handle(@src(), root.data());
                    if (dy < 0 and ui.current_page + 1 < fresh_pages.len) {
                        ui.goToPage(ui.current_page + 1, fresh_pages.len);
                    } else if (dy > 0 and ui.current_page > 0) {
                        ui.goToPage(ui.current_page - 1, fresh_pages.len);
                    }
                    break;
                }
            }
        }
    }

    const page = fresh_pages[ui.current_page];
    const page_target = resolvePageTarget(ctx.store.snapshot(), page, ui.current_page);
    const slide_px: f32 = ui.anim_offset * grid_rect.w * 0.18;

    // Keep the closing target rect synchronized with the originating tile even after window resizes.
    if (page_picker_visible and ui.picker_transition.origin_tile_id != 0) {
        for (page.tiles) |tile| {
            if (tile.id == ui.picker_transition.origin_tile_id) {
                const tr = tileRectFor(tile.col, tile.row, tile.col_span, tile.row_span, cell_w, cell_h, gap, 0);
                ui.picker_transition.origin_rect = .{
                    .x = grid_rect.x + tr.x,
                    .y = grid_rect.y + tr.y,
                    .w = tr.w,
                    .h = tr.h,
                };
                break;
            }
        }
    }

    var wheel_over_container = false;
    var grid_phys: dvui.Rect.Physical = .{};
    if (grid_alpha > 0.001) {
        const animating_grid = grid_alpha < 0.999;
        if (animating_grid) theme.pushSuppressMaterial();
        defer if (animating_grid) theme.popSuppressMaterial();
        const prev_grid_alpha = if (animating_grid) dvui.alpha(grid_alpha) else @as(?f32, null);
        defer if (prev_grid_alpha) |ga| dvui.alphaSet(ga);

        const grid_box = dvui.box(@src(), .{}, .{
            .tag = "home-tile-grid",
            .rect = grid_rect,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        grid_phys = grid_box.data().borderRectScale().r;
        const prev_clip = dvui.clip(grid_phys);

        if (grid_interactive and ui.drag.isDragging()) {
            drawGridGuides(grid_phys, cell_w, cell_h, gap, grid);
            if (ui.drag.preview) |prev| drawSnapPreview(prev, grid_phys, cell_w, cell_h, gap);
        }

        const scale = dvui.windowRectScale();
        const grid_nat = scale.rectFromPhysical(grid_phys);
        const mouse_phys = dvui.currentWindow().mouse_pt;

        for (page.tiles) |tile| {
            const is_active_drag = grid_interactive and ui.drag.isDragging() and ui.drag.tile_id == tile.id;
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
            const tile_in_root: R = .{ .x = grid_rect.x + tile_rect.x, .y = grid_rect.y + tile_rect.y, .w = tile_rect.w, .h = tile_rect.h };
            const tile_phys = scale.rectToPhysical(tile_nat);
            const allow_click = grid_interactive and !ui.drag.isDragging() and (ui.drag.suppress_click_tile_id == null or ui.drag.suppress_click_tile_id.? != tile.id);

            switch (tile.kind) {
                .select_account => {
                    if (drawAccountTile(tile, tile_rect, ctx.store.snapshot(), page_target, ctx.avatars, ctx.selection_enabled) and allow_click) {
                        ui.openPagePicker(.{ .page_account = ui.current_page }, tile.id, tile_in_root);
                    }
                },
                .select_game => {
                    switch (drawGameTile(tile, tile_rect, ctx.store.snapshot(), page_target, ctx.servers, ctx.selection_enabled)) {
                        .game => if (allow_click) {
                            ui.openPagePicker(.{ .page_game = ui.current_page }, tile.id, tile_in_root);
                        },
                        .world => if (allow_click) {
                            ui.openPagePicker(.{ .page_world = ui.current_page }, tile.id, tile_in_root);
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
                    if (drawQuickLaunchTile(tile, tile_rect, ctx.store.snapshot(), ctx.launcher, ctx.servers, ctx.paths, ctx.launch_disabled) and allow_click) {
                        const ql = tile.quick_launch orelse home_tiles.QuickLaunch{};
                        if (ql.account_id != null and (ql.instance_id != null or ql.server_id != null)) {
                            ctx.launch_target_out.* = OwnedLaunchTarget.from(.{
                                .account_id = ql.account_id,
                                .instance_id = ql.instance_id,
                                .server_id = ql.server_id,
                                .world_folder = ql.world_folder,
                            });
                        } else if (layout_editable) {
                            ui.ql_editor.openExisting(ui.current_page, tile);
                        }
                    }
                },
                .tasks => {
                    const res = drawTasksTile(tile, tile_rect, ctx.tasks, allow_click);
                    if (res.scrollable and tile_phys.contains(mouse_phys)) wheel_over_container = true;
                    if (res.action) |act| {
                        if (ctx.task_action_out) |out| out.* = act;
                    }
                },
                .notifications => {
                    if (drawNotificationsTile(tile, tile_rect, allow_click) and tile_phys.contains(mouse_phys)) {
                        wheel_over_container = true;
                    }
                },
                .news => {
                    const res = drawNewsTile(tile, tile_rect, ctx.news, &ui.news_feed, tile.resolvedNewsChannels(), allow_click);
                    if (res.scrollable and tile_phys.contains(mouse_phys)) {
                        wheel_over_container = true;
                    }
                    if (res.open_reader and allow_click) {
                        ui.selectNewsEntry(res.selected_entry_id);
                        ui.news_scroll_to_selected = res.selected_entry_id != null;
                        ui.openPagePicker(.page_news, tile.id, tile_in_root);
                    }
                },
                .news_carousel => {
                    const res = drawNewsCarouselTile(
                        tile,
                        tile_rect,
                        ctx.news,
                        ui.carouselState(tile.id),
                        tile.resolvedNewsChannels(),
                        tile.resolvedNewsCarouselCount(),
                        tile.resolvedNewsCarouselIntervalSec(),
                        allow_click,
                    );
                    if (res.open_reader and allow_click) {
                        if (res.selected_feed) |feed| ui.news_feed = feed;
                        ui.selectNewsEntry(res.selected_entry_id);
                        ui.news_scroll_to_selected = res.selected_entry_id != null;
                        ui.openPagePicker(.page_news, tile.id, tile_in_root);
                    }
                },
                .update => {
                    const tile_ch = tile.resolvedUpdateChannel();
                    if (drawUpdateTile(tile, tile_rect, ctx.update, tile_ch, allow_click) and allow_click) {
                        ui.update_channel = switch (tile_ch) {
                            .stable => .stable,
                            .dev => .dev,
                        };
                        ui.update_selected_tag_len = 0;
                        ui.openPagePicker(.page_update, tile.id, tile_in_root);
                    }
                },
                .text => {
                    const active_io = if (dvui.App.main_init) |mi| mi.io else null;
                    if (custom_render.drawTextTile(tile, tile_rect, active_io, allow_click) and allow_click and layout_editable) {
                        ui.text_editor.openExisting(ui.current_page, tile);
                    }
                },
                .image => {
                    const active_io = if (dvui.App.main_init) |mi| mi.io else null;
                    if (custom_render.drawImageTile(tile, tile_rect, active_io, allow_click) and allow_click and layout_editable) {
                        ui.image_editor.openExisting(ui.current_page, tile);
                    }
                },
                .note => {
                    const res = custom_render.drawNoteTile(tile, tile_rect, allow_click);
                    if (res.scrollable and tile_phys.contains(mouse_phys)) wheel_over_container = true;
                    if (res.edit_requested and allow_click and layout_editable) {
                        ui.note_editor.openExisting(ui.current_page, tile);
                    }
                },
                .recent_play => {
                    if (custom_render.drawRecentPlayTile(
                        tile,
                        tile_rect,
                        ctx.store.snapshot(),
                        ctx.launcher,
                        ctx.servers,
                        ctx.paths,
                        ui.carouselState(tile.id),
                        allow_click,
                        ctx.launch_disabled,
                    )) |target| {
                        ctx.launch_target_out.* = OwnedLaunchTarget.from(target);
                    }
                },
                .folder_shortcut => {
                    if (custom_render.drawFolderShortcutTile(tile, tile_rect, ctx.store.snapshot(), ctx.paths, page_target) and allow_click) {
                        const arena = dvui.currentWindow().arena();
                        const cfg = tile.resolvedFolderShortcut();
                        if (tiles_state.resolveFolderShortcutPath(arena, ctx.store.snapshot(), ctx.paths, page_target, cfg)) |folder_path| {
                            if (!media.openFolder(arena, folder_path)) {
                                toast.warning(i18n.t().home.folder_open_failed);
                            }
                        } else if (layout_editable) {
                            ui.folder_editor.openExisting(ui.current_page, tile);
                        } else {
                            toast.warning(i18n.t().home.folder_open_failed);
                        }
                    }
                },
                .screenshot_showcase => {
                    const active_io = if (dvui.App.main_init) |mi| mi.io else null;
                    switch (custom_render.drawScreenshotShowcaseTile(
                        tile,
                        tile_rect,
                        ctx.store.snapshot(),
                        ctx.screenshots,
                        ui.carouselState(tile.id),
                        active_io,
                        allow_click,
                    )) {
                        .none => {},
                        .open_overlay => |info| {
                            ui.setScreenshotOverlay(info.instance_id, info.path);
                            ui.openPagePicker(.page_screenshot, tile.id, tile_in_root);
                        },
                        .open_manager_empty => {
                            const cfg = tile.resolvedScreenshotShowcase();
                            if (ctx.screenshots_ui) |sui| {
                                sui.focusTarget(if (cfg.source == .instance) cfg.instance_id else null, null);
                            }
                            ctx.pending.* = .open_screenshots;
                        },
                    }
                },
                .skin_3d => {
                    const active_io = if (dvui.App.main_init) |mi| mi.io else null;
                    custom_render.drawSkin3dTile(
                        tile,
                        tile_rect,
                        ctx.store.snapshot(),
                        page_target,
                        ui.skin3dState(tile.id),
                        active_io,
                        grid_interactive and !ui.drag.isDragging(),
                    );
                },
                else => {
                    if (drawFeatureTile(tile, tile_rect) and allow_click) {
                        triggerFeatureNavigation(ctx.model, ctx.pending, tile.kind);
                    }
                },
            }

            // Draw subtle bottom-right resize grip when hovered or resizing.
            if (layout_editable and grid_interactive) {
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
                if (tile.kind == .skin_3d) {
                    const grip_sz: f32 = 24.0;
                    const grip_nat: R = .{
                        .x = tile_nat.x,
                        .y = tile_nat.y,
                        .w = @min(grip_sz, tile_nat.w),
                        .h = @min(grip_sz, tile_nat.h),
                    };
                    const grip_hovered = scale.rectToPhysical(grip_nat).contains(mouse_phys);
                    if (grip_hovered and !ui.drag.isDragging()) dvui.cursorSet(.arrow_all);
                    if (hovered or (is_active_drag and ui.drag.mode == .moving)) {
                        drawMoveHandleGrip(tile_phys, grip_hovered or (is_active_drag and ui.drag.mode == .moving));
                    }
                }
            }

            // Per-tile right-click menu (runs before blank-area menu so it claims right-clicks on tiles).
            if (layout_editable and grid_interactive and !ui.drag.isDragging()) {
                if (drawTileContextMenu(ui, ctx, fresh_pages, tile, tile_phys)) {
                    dvui.refresh(null, @src(), null);
                    break;
                }
            }
        }

        dvui.clipSet(prev_clip);
        grid_box.deinit();

        const current_pages_len_bar = home_tiles.resolve(ctx.store.snapshot().home_pages).len;
        const show_pagination = switch (hs.pagination_visibility) {
            .always => true,
            .multi_page => current_pages_len_bar > 1,
            .hidden => false,
        };
        if (show_pagination) drawPaginationBar(ui, current_pages_len_bar, bar_rect, compact);
    }

    // Blank-area right-click menu ("Add Tile" + "New Page") works on grid blank cells and outer margins
    if (layout_editable and grid_interactive and !ui.drag.isDragging()) {
        drawBlankAreaContextMenu(ui, ctx, home_tiles.resolve(ctx.store.snapshot().home_pages), workspace_phys, grid_phys, cell_w, cell_h, gap);
    }

    const current_pages_len = home_tiles.resolve(ctx.store.snapshot().home_pages).len;
    if (ui.current_page >= current_pages_len) ui.current_page = current_pages_len - 1;

    // Wheel & keyboard page switching when no modal or context menu is open.
    if (grid_interactive and !ui.drag.isDragging() and !components.isContextMenuOpen() and current_pages_len > 1) {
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
            } else if (hs.wheel_paging and !wheel_over_container and event.evt == .mouse and event.evt.mouse.action == .wheel_y) {
                if (dvui.eventMatch(event, .{ .id = root.data().id, .r = workspace_phys })) {
                    const dy = if (hs.wheel_invert) -event.evt.mouse.action.wheel_y else event.evt.mouse.action.wheel_y;
                    if (dy < 0 and ui.current_page + 1 < current_pages_len) {
                        event.handle(@src(), root.data());
                        ui.goToPage(ui.current_page + 1, current_pages_len);
                        break;
                    } else if (dy > 0 and ui.current_page > 0) {
                        event.handle(@src(), root.data());
                        ui.goToPage(ui.current_page - 1, current_pages_len);
                        break;
                    }
                }
            }
        }
    }

    if (ui.hasPagePickerVisible()) {
        drawStandalonePagePicker(ui, ctx, root.data(), grid_rect, ui.picker_transition.progress);
    }

    drawQuickLaunchEditorModal(ui, ctx);
    drawNewsTileEditorModal(ui, ctx);
    custom_editors.drawTextTileEditorModal(ui, ctx);
    custom_editors.drawImageTileEditorModal(ui, ctx);
    custom_editors.drawNoteTileEditorModal(ui, ctx);
    custom_editors.drawRecentPlayTileEditorModal(ui, ctx);
    custom_editors.drawFolderShortcutEditorModal(ui, ctx);
    custom_editors.drawScreenshotShowcaseEditorModal(ui, ctx);
    custom_editors.drawSkin3dTileEditorModal(ui, ctx);
    custom_editors.drawSelectAccountTileEditorModal(ui, ctx);
    custom_editors.drawSelectGameTileEditorModal(ui, ctx);
    menus.drawRemovePageConfirmModal(ui, ctx);
    drawOverlays(ui, ctx);
}
