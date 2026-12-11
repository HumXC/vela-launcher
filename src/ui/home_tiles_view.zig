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
const home_tiles = config.home_tiles;
const R = dvui.Rect;

const tiles_state = @import("home_tiles/state.zig");
const render = @import("home_tiles/render.zig");
const drag = @import("home_tiles/drag.zig");
const menus = @import("home_tiles/menus.zig");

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
const drawFeatureTile = render.drawFeatureTile;
const tileRectFor = drag.tileRectFor;
const drawGridGuides = drag.drawGridGuides;
const drawSnapPreview = drag.drawSnapPreview;
const drawResizeHandleGrip = drag.drawResizeHandleGrip;
const processTileDragInput = drag.processTileDragInput;
const drawTileContextMenu = menus.drawTileContextMenu;
const drawBlankAreaContextMenu = menus.drawBlankAreaContextMenu;
const drawPaginationBar = menus.drawPaginationBar;
const drawQuickLaunchEditorModal = menus.drawQuickLaunchEditorModal;
const drawOverlays = menus.drawOverlays;

pub fn draw(ui: *Ui, ctx: Context) void {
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

    processTileDragInput(ui, ctx, pages, grid_phys, cell_w, cell_h, gap, grid, layout_editable);

    const fresh_pages = home_tiles.resolve(ctx.store.snapshot().home_pages);
    if (ui.current_page >= fresh_pages.len) ui.current_page = fresh_pages.len - 1;

    const workspace_phys = root.data().borderRectScale().r;
    // Ctrl + wheel flips Home pages anywhere on the workspace (including over scrollable tiles
    // and regardless of plain wheel_paging), processed before tiles so scroll areas don't steal it.
    if (!ui.drag.isDragging() and ui.active_picker == .none and !ui.ql_editor.open and !components.isContextMenuOpen() and fresh_pages.len > 1) {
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

    if (ui.drag.isDragging()) {
        drawGridGuides(grid_phys, cell_w, cell_h, gap, grid);
        if (ui.drag.preview) |prev| drawSnapPreview(prev, grid_phys, cell_w, cell_h, gap);
    }

    const scale = dvui.windowRectScale();
    const grid_nat = scale.rectFromPhysical(grid_phys);
    const mouse_phys = dvui.currentWindow().mouse_pt;
    var wheel_over_container = false;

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
            else => {
                if (drawFeatureTile(tile, tile_rect) and allow_click) {
                    triggerFeatureNavigation(ctx.model, ctx.pending, tile.kind);
                }
            },
        }

        // Draw subtle bottom-right resize grip when hovered or resizing.
        if (layout_editable and ui.active_picker == .none and !ui.ql_editor.open) {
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
        if (layout_editable and !ui.drag.isDragging() and ui.active_picker == .none and !ui.ql_editor.open) {
            if (drawTileContextMenu(ui, ctx, fresh_pages, tile, tile_phys)) {
                dvui.refresh(null, @src(), null);
                break;
            }
        }
    }

    dvui.clipSet(prev_clip);
    grid_box.deinit();

    // Blank-area right-click menu ("Add Tile" + "New Page") works on grid blank cells and outer margins
    if (layout_editable and !ui.drag.isDragging() and ui.active_picker == .none and !ui.ql_editor.open) {
        drawBlankAreaContextMenu(ui, ctx, home_tiles.resolve(ctx.store.snapshot().home_pages), workspace_phys, grid_phys, cell_w, cell_h, gap);
    }

    const current_pages_len = home_tiles.resolve(ctx.store.snapshot().home_pages).len;
    if (ui.current_page >= current_pages_len) ui.current_page = current_pages_len - 1;

    // Wheel & keyboard page switching when no modal or context menu is open.
    if (!ui.drag.isDragging() and ui.active_picker == .none and !ui.ql_editor.open and !components.isContextMenuOpen() and current_pages_len > 1) {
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

    const show_pagination = switch (hs.pagination_visibility) {
        .always => true,
        .multi_page => current_pages_len > 1,
        .hidden => false,
    };
    if (show_pagination) drawPaginationBar(ui, current_pages_len, bar_rect, compact);
    drawQuickLaunchEditorModal(ui, ctx);
    drawOverlays(ui, ctx);
}
