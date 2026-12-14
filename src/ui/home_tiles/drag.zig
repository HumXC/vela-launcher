//! Grid cell geometry, drag-to-move, drag-to-resize, and snap preview helpers.
const std = @import("std");
const dvui = @import("dvui");
const config = @import("../../core/config.zig");
const home_tiles = config.home_tiles;
const theme = @import("../theme.zig");
const components = @import("../components.zig");
const tiles_state = @import("state.zig");
const R = dvui.Rect;

const Ui = tiles_state.Ui;
const Context = tiles_state.Context;
const persistPages = tiles_state.persistPages;

pub fn tileRectFor(col: u8, row: u8, col_span: u8, row_span: u8, cell_w: f32, cell_h: f32, gap: f32, slide_px: f32) R {
    const col_f: f32 = @floatFromInt(col);
    const row_f: f32 = @floatFromInt(row);
    const cs_f: f32 = @floatFromInt(col_span);
    const rs_f: f32 = @floatFromInt(row_span);
    const x0 = @round(col_f * (cell_w + gap));
    const y0 = @round(row_f * (cell_h + gap));
    const x1 = @round((col_f + cs_f) * (cell_w + gap) - gap);
    const y1 = @round((row_f + rs_f) * (cell_h + gap) - gap);
    return .{
        .x = x0 + slide_px,
        .y = y0,
        .w = @max(0, x1 - x0),
        .h = @max(0, y1 - y0),
    };
}

pub fn findTileOnPage(page: home_tiles.Page, tile_id: u32) ?home_tiles.Tile {
    for (page.tiles) |t| if (t.id == tile_id) return t;
    return null;
}

pub fn drawGridGuides(grid_phys: dvui.Rect.Physical, cell_w: f32, cell_h: f32, gap: f32, grid: home_tiles.GridSize) void {
    const scale = dvui.windowRectScale();
    const grid_nat = scale.rectFromPhysical(grid_phys);
    var guide_col = theme.colors.control_outline;
    guide_col.a = 95;
    var row: u8 = 0;
    while (row < grid.rows) : (row += 1) {
        var col: u8 = 0;
        while (col < grid.cols) : (col += 1) {
            const r_local = tileRectFor(col, row, 1, 1, cell_w, cell_h, gap, 0);
            const r_nat: R = .{ .x = grid_nat.x + r_local.x, .y = grid_nat.y + r_local.y, .w = r_local.w, .h = r_local.h };
            const r_phys = scale.rectToPhysical(r_nat);
            theme.surface.outlineRect(.{ .r = r_phys, .s = scale.s }, .all(theme.cardRadius()), 1.0, .{ .color = guide_col });
        }
    }
}

pub fn drawSnapPreview(preview: home_tiles.PlacementPreview, grid_phys: dvui.Rect.Physical, cell_w: f32, cell_h: f32, gap: f32) void {
    const scale = dvui.windowRectScale();
    const grid_nat = scale.rectFromPhysical(grid_phys);
    const r_local = tileRectFor(preview.col, preview.row, preview.col_span, preview.row_span, cell_w, cell_h, gap, 0);
    const r_nat: R = .{ .x = grid_nat.x + r_local.x, .y = grid_nat.y + r_local.y, .w = r_local.w, .h = r_local.h };
    const r_phys = scale.rectToPhysical(r_nat);
    var fill_col = if (preview.valid) theme.colors.accent else theme.style.colors.danger;
    fill_col.a = 42;
    var stroke_col = if (preview.valid) theme.colors.accent else theme.style.colors.danger;
    stroke_col.a = 210;
    const rs: dvui.RectScale = .{ .r = r_phys, .s = scale.s };
    theme.surface.fill(rs, .all(theme.cardRadius()), .{ .color = fill_col });
    theme.surface.outlineRect(rs, .all(theme.cardRadius()), 2.0, .{ .color = stroke_col });
}

pub fn drawResizeHandleGrip(tile_phys: dvui.Rect.Physical, active: bool) void {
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

pub fn drawMoveHandleGrip(tile_phys: dvui.Rect.Physical, active: bool) void {
    const scale = dvui.windowRectScale();
    const s = scale.s;
    var col = if (active) theme.colors.accent else theme.colors.muted;
    col.a = if (active) 240 else 170;
    const x0 = tile_phys.x + 7.0 * s;
    const y0 = tile_phys.y + 7.0 * s;
    const line_w = 10.0 * s;
    for (0..3) |i| {
        const y = y0 + @as(f32, @floatFromInt(i)) * 3.5 * s;
        dvui.Path.stroke(
            .{ .points = &.{ .{ .x = x0, .y = y }, .{ .x = x0 + line_w, .y = y } } },
            .{ .thickness = 1.5 * s, .color = .{ .color = col } },
        );
    }
}

pub fn processTileDragInput(
    ui: *Ui,
    ctx: Context,
    pages: []const home_tiles.Page,
    grid_phys: dvui.Rect.Physical,
    cell_w: f32,
    cell_h: f32,
    gap: f32,
    grid: home_tiles.GridSize,
    editable: bool,
) void {
    ui.drag.suppress_click_tile_id = null;
    if (!editable or ui.active_picker != .none or ui.anyEditorOpen() or components.isScrollbarDragging()) {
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
                if (components.isScrollbarHit(p_phys)) continue;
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
                            .preview = home_tiles.previewResizeGrid(page.tiles, tile, tile.col_span, tile.row_span, grid),
                        };
                    } else {
                        // For 3D Skin tiles, normal left-drag rotates the character; move the tile via
                        // the top-left 24x24 move grip or Alt+drag.
                        if (tile.kind == .skin_3d) {
                            const grip_sz: f32 = 24.0;
                            const grip_nat: R = .{
                                .x = r_nat.x,
                                .y = r_nat.y,
                                .w = @min(grip_sz, r_nat.w),
                                .h = @min(grip_sz, r_nat.h),
                            };
                            const grip_phys = scale.rectToPhysical(grip_nat);
                            if (!grip_phys.contains(p_phys) and !event.evt.mouse.mod.alt()) {
                                break;
                            }
                            event.handle(@src(), dvui.parentGet().data());
                        }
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
                        ui.drag.preview = home_tiles.previewMoveGrid(page.tiles, active_tile, @as(i32, ui.drag.origin_col) + dcol, @as(i32, ui.drag.origin_row) + drow, grid);
                        dvui.refresh(null, @src(), null);
                    } else if (ui.drag.mode == .resizing) {
                        event.handle(@src(), dvui.parentGet().data());
                        const dw: i32 = @intFromFloat(@round(dx / step_x));
                        const dh: i32 = @intFromFloat(@round(dy / step_y));
                        const desired_w: u8 = @intCast(std.math.clamp(@as(i32, ui.drag.origin_w) + dw, 1, @as(i32, grid.cols)));
                        const desired_h: u8 = @intCast(std.math.clamp(@as(i32, ui.drag.origin_h) + dh, 1, @as(i32, grid.rows)));
                        ui.drag.preview = home_tiles.previewResizeGrid(page.tiles, active_tile, desired_w, desired_h, grid);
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
                                        if (home_tiles.moveTileGrid(arena, pages, active_tile.id, prev.col, prev.row, grid)) |next_pages| {
                                            persistPages(ctx.store, next_pages);
                                        } else |_| {}
                                    } else if (ui.drag.mode == .resizing and (prev.col_span != ui.drag.origin_w or prev.row_span != ui.drag.origin_h)) {
                                        if (home_tiles.resizeTileGrid(arena, pages, active_tile.id, prev.col_span, prev.row_span, grid)) |next_pages| {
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
