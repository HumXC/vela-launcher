//! Renderers for custom & utility Home tiles:
//! Text, Image, Note, Recent Play (rotating carousel with bottom-right Launch button),
//! and Folder Shortcut.
const std = @import("std");
const dvui = @import("dvui");
const config = @import("../../core/config.zig");
const home_tiles = config.home_tiles;
const instances = @import("../../core/instances.zig");
const launch = @import("../../application/game_launch.zig");
const server_manager = @import("../../application/server_manager.zig");
const screenshots_core = @import("../../core/screenshots.zig");
const screenshots_manager = @import("../../application/screenshots_manager.zig");
const screenshots_media = @import("../screenshots_media.zig");
const skin_media = @import("../skin_media.zig");
const skin_3d = @import("../skin_3d.zig");
const components = @import("../components.zig");
const toast = @import("../toast.zig");
const theme = @import("../theme.zig");
const i18n = @import("../i18n.zig");
const tiles_state = @import("state.zig");
const tiles_render = @import("render.zig");
const icons = @import("icons.zig");
const media = @import("media.zig");
const R = dvui.Rect;

const fmt = components.fmt;
const LaunchTarget = tiles_state.LaunchTarget;
const CarouselTileState = tiles_state.CarouselTileState;
const findAccount = tiles_state.findAccount;
const findServer = tiles_state.findServer;
const findInstance = tiles_state.findInstance;
const targetInstanceForSnapshot = tiles_state.targetInstanceForSnapshot;

fn defaultFolderLabel(target: home_tiles.FolderTarget) []const u8 {
    const h = i18n.t().home;
    return switch (target) {
        .launcher_root => h.folder_target_launcher,
        .minecraft_root => h.folder_target_minecraft,
        .instance_dir => h.folder_target_instance,
        .instance_mods => h.folder_target_mods,
        .instance_saves => h.folder_target_saves,
        .instance_screenshots => h.folder_target_screenshots,
        .instance_resourcepacks => h.folder_target_resourcepacks,
        .custom => h.folder_target_custom,
    };
}

/// Renders a Text tile with configurable font size, font style / custom font file,
/// alignment, and optional card background. Returns true if clicked while empty.
pub fn drawTextTile(tile: home_tiles.Tile, rect: R, io: ?std.Io, allow_click: bool) bool {
    const cfg = tile.resolvedTextTile();
    const home_t = i18n.t().home;
    const is_empty = std.mem.trim(u8, cfg.text, " \t\r\n").len == 0;
    const pad: f32 = if (rect.w < 100 or rect.h < 64) 6.0 else 12.0;

    const card = if (cfg.show_background)
        theme.panel(@src(), .{ .dir = .vertical }, .{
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
        })
    else
        dvui.box(@src(), .{ .dir = .vertical }, .{
            .id_extra = tile.id,
            .tag = fmt("home-tile-{d}", .{tile.id}),
            .rect = rect,
            .padding = R.all(pad),
            .margin = R.all(0),
            .border = R.all(0),
            .background = false,
        });
    defer card.deinit();

    const inner = card.data().contentRect();
    const align_x: f32 = switch (cfg.align_x) {
        .left => 0.0,
        .center => 0.5,
        .right => 1.0,
    };
    const align_y: f32 = switch (cfg.align_y) {
        .top => 0.0,
        .center => 0.5,
        .bottom => 1.0,
    };

    const clip_prev = dvui.clip(card.data().contentRectScale().r);
    defer dvui.clipSet(clip_prev);

    if (is_empty) {
        var btn: dvui.ButtonWidget = undefined;
        btn.init(@src(), .{ .draw_focus = false }, .{
            .id_extra = tile.id,
            .expand = .both,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
            .label = .{ .text = home_t.text_placeholder },
        });
        btn.processEvents();
        dvui.labelNoFmt(@src(), home_t.text_placeholder, .{ .align_x = 0.5, .align_y = 0.5 }, .{
            .font = theme.captionFont(),
            .color_text = .{ .color = theme.colors.muted },
            .expand = .both,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        const clicked = allow_click and btn.clicked();
        btn.deinit();
        return clicked;
    }

    const font = media.resolveTextFont(io, cfg.font_family, cfg.custom_font_family, cfg.font_path, cfg.font_size);
    const stack = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .gravity_y = align_y,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer stack.deinit();

    var lines = std.mem.splitScalar(u8, cfg.text, '\n');
    var line_idx: usize = 0;
    while (lines.next()) |line| : (line_idx += 1) {
        const display_line = if (line.len > 0) line else " ";
        dvui.labelNoFmt(@src(), display_line, .{ .align_x = align_x }, .{
            .id_extra = line_idx,
            .font = font,
            .color_text = .{ .color = theme.colors.foreground },
            .expand = .horizontal,
            .max_size_content = .width(inner.w),
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
    }
    return false;
}

/// Renders an Image tile displaying a local PNG/JPG/WebP image with Cover or Contain fit.
/// Returns true if clicked while no image is configured.
pub fn drawImageTile(tile: home_tiles.Tile, rect: R, io: ?std.Io, allow_click: bool) bool {
    const cfg = tile.resolvedImageTile();
    const home_t = i18n.t().home;

    const card = theme.surface.box(@src(), .{ .dir = .vertical }, .{
        .id_extra = tile.id,
        .tag = fmt("home-tile-{d}", .{tile.id}),
        .rect = rect,
        .padding = R.all(0),
        .margin = R.all(0),
        .border = R.all(1),
        .corners = .all(theme.cardRadius()),
        .background = true,
        .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_border = .{ .color = theme.colors.control_outline },
    });
    defer card.deinit();

    const loaded: ?media.TileImage = if (io) |active_io|
        if (cfg.path) |p| media.loadTileImage(active_io, p) else null
    else
        null;

    if (loaded) |img| {
        const img_rs = theme.surface.innerFillRect(card.data().borderRectScale(), card.data().contentRectScale(), card.data().options.cornersGet(), card.data().options.borderGet());
        img.render(img_rs, cfg.fit == .cover, @max(0.0, theme.cardRadius() - 1.0));
        return false;
    }

    var btn: dvui.ButtonWidget = undefined;
    btn.init(@src(), .{ .draw_focus = false }, .{
        .id_extra = tile.id,
        .expand = .both,
        .padding = R.all(10),
        .margin = R.all(0),
        .background = false,
        .label = .{ .text = home_t.image_empty_hint },
    });
    btn.processEvents();
    const stack = dvui.box(@src(), .{ .dir = .vertical }, .{
        .gravity_x = 0.5,
        .gravity_y = 0.5,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    const icon_glyph = if (@hasDecl(dvui.entypo, "image")) dvui.entypo.image else dvui.entypo.images;
    components.fixedIcon(@src(), home_t.tile_image, icon_glyph, 24.0, .{
        .gravity_x = 0.5,
        .gravity_y = 0.0,
        .color_text = .{ .color = theme.colors.muted },
        .margin = .{ .h = 6 },
        .background = false,
    });
    if (rect.w >= 110 and rect.h >= 72) {
        dvui.labelNoFmt(@src(), home_t.image_empty_hint, .{ .align_x = 0.5, .ellipsize = true }, .{
            .font = theme.captionFont(),
            .color_text = .{ .color = theme.colors.muted },
            .gravity_x = 0.5,
            .max_size_content = .width(@max(40.0, rect.w - 20.0)),
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
    }
    stack.deinit();
    const clicked = allow_click and btn.clicked();
    btn.deinit();
    return clicked;
}

pub const NoteTileResult = struct {
    edit_requested: bool = false,
    scrollable: bool = false,
};

/// Renders a sticky Note tile with title header, edit button, and scrollable body text.
pub fn drawNoteTile(tile: home_tiles.Tile, rect: R, allow_click: bool) NoteTileResult {
    const cfg = tile.resolvedNoteTile();
    const home_t = i18n.t().home;
    const title_text = cfg.title orelse home_t.tile_note;
    const is_micro = rect.w < 110 or rect.h < 84;
    const pad: f32 = if (is_micro) 8.0 else 12.0;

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

    var result: NoteTileResult = .{};
    if (is_micro) {
        var btn: dvui.ButtonWidget = undefined;
        btn.init(@src(), .{ .draw_focus = false }, .{
            .id_extra = tile.id,
            .expand = .both,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
            .label = .{ .text = title_text },
        });
        btn.processEvents();
        const icon_glyph = if (@hasDecl(dvui.entypo, "new_message")) dvui.entypo.new_message else dvui.entypo.edit;
        components.fixedIcon(@src(), title_text, icon_glyph, 22.0, .{
            .gravity_x = 0.5,
            .gravity_y = 0.5,
            .color_text = .{ .color = theme.colors.accent },
            .background = false,
        });
        result.edit_requested = allow_click and btn.clicked();
        btn.deinit();
        return result;
    }

    // Header row: icon + title + edit button
    const header = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .padding = R.all(0),
        .margin = .{ .h = 8 },
        .background = false,
    });
    {
        defer header.deinit();
        const icon_glyph = if (@hasDecl(dvui.entypo, "new_message")) dvui.entypo.new_message else dvui.entypo.edit;
        components.fixedIcon(@src(), title_text, icon_glyph, 15.0, .{
            .gravity_y = 0.5,
            .margin = .{ .w = 6 },
            .color_text = .{ .color = theme.colors.accent },
            .background = false,
        });
        dvui.labelNoFmt(@src(), title_text, .{ .ellipsize = true, .align_y = 0.5 }, .{
            .font = theme.headingFont(),
            .color_text = .{ .color = theme.colors.foreground },
            .expand = .horizontal,
            .gravity_y = 0.5,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = .{ .w = 6 },
            .background = false,
        });
        if (components.iconButton(@src(), home_t.edit_tile, dvui.entypo.edit, .{
            .variant = .ghost,
            .enabled = allow_click,
            .size = 24,
            .tag = fmt("note-edit-{d}", .{tile.id}),
        })) {
            result.edit_requested = true;
        }
    }

    const trimmed_body = std.mem.trim(u8, cfg.body, " \t\r\n");
    if (trimmed_body.len == 0) {
        var empty_btn: dvui.ButtonWidget = undefined;
        empty_btn.init(@src(), .{ .draw_focus = false }, .{
            .id_extra = tile.id,
            .expand = .both,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
            .label = .{ .text = home_t.note_empty_hint },
        });
        empty_btn.processEvents();
        dvui.labelNoFmt(@src(), home_t.note_empty_hint, .{ .align_x = 0.0, .align_y = 0.0 }, .{
            .font = theme.captionFont(),
            .color_text = .{ .color = theme.colors.muted },
            .expand = .both,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        if (allow_click and empty_btn.clicked()) result.edit_requested = true;
        empty_btn.deinit();
        return result;
    }

    result.scrollable = true;
    var scroll = dvui.scrollArea(@src(), .{ .horizontal = .none }, .{
        .id_extra = tile.id,
        .expand = .both,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer scroll.deinit();

    var tl = dvui.textLayout(@src(), .{}, .{
        .expand = .horizontal,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    tl.addText(cfg.body, .{
        .font = theme.bodyFont(),
        .color_text = .{ .color = theme.colors.foreground },
    });
    tl.deinit();

    return result;
}

/// Renders a rotating Recent Play tile with configurable max count, auto-rotation interval,
/// identical background/icon styling to Quick Launch, and a bottom-right Launch button.
pub fn drawRecentPlayTile(
    tile: home_tiles.Tile,
    rect: R,
    doc: *const config.Document,
    launcher: *const launch.Controller,
    servers: *server_manager.Manager,
    paths: ?*const instances.Paths,
    carousel: *CarouselTileState,
    allow_click: bool,
    launch_disabled: bool,
) ?LaunchTarget {
    const cfg = tile.resolvedRecentPlay();
    const home_t = i18n.t().home;

    // Collect valid recent entries whose instance/server still exists in config.
    var entries_buf: [home_tiles.max_recent_play_count]config.RecentLaunch = undefined;
    var entry_count: usize = 0;
    for (doc.recent_launches) |rec| {
        if (entry_count >= cfg.max_count) break;
        const has_valid_server = rec.server_id != null and findServer(doc, rec.server_id) != null;
        const has_valid_inst = rec.instance_id != null and findInstance(doc, rec.instance_id) != null;
        if (!has_valid_server and !has_valid_inst) continue;
        entries_buf[entry_count] = rec;
        entry_count += 1;
    }
    const entries = entries_buf[0..entry_count];

    if (entries.len > 0) {
        if (carousel.index >= entries.len) carousel.index = 0;
    } else {
        carousel.index = 0;
    }

    const now_ns = dvui.frameTimeNS();
    if (carousel.last_advance_ns == 0) carousel.last_advance_ns = now_ns;

    const is_micro = rect.w < 110 or rect.h < 76;
    const pad: f32 = if (is_micro) 8.0 else 12.0;

    if (entries.len == 0) {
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

        const stack = dvui.box(@src(), .{ .dir = .vertical }, .{
            .gravity_x = 0.5,
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer stack.deinit();
        const icon_glyph = if (@hasDecl(dvui.entypo, "back_in_time")) dvui.entypo.back_in_time else dvui.entypo.controller_play;
        components.fixedIcon(@src(), home_t.tile_recent_play, icon_glyph, 22.0, .{
            .gravity_x = 0.5,
            .gravity_y = 0.0,
            .color_text = .{ .color = theme.colors.muted },
            .margin = .{ .h = 6 },
            .background = false,
        });
        if (!is_micro) {
            dvui.labelNoFmt(@src(), home_t.recent_play_empty, .{ .align_x = 0.5, .ellipsize = true }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.muted },
                .gravity_x = 0.5,
                .max_size_content = .width(@max(40.0, rect.w - pad * 2.0)),
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
        }
        return null;
    }

    const active = entries[carousel.index];
    const resolved_account_id: ?[]const u8 = if (findAccount(doc, active.account_id) != null)
        active.account_id
    else if (findAccount(doc, doc.selected_account) != null)
        doc.selected_account
    else
        null;
    const target: LaunchTarget = .{
        .account_id = resolved_account_id,
        .instance_id = active.instance_id,
        .server_id = active.server_id,
        .world_folder = active.world_folder,
    };
    const inst = targetInstanceForSnapshot(doc, target);
    const srv = findServer(doc, target.server_id);
    const acc = findAccount(doc, target.account_id);
    const launch_snap = if (inst) |i| launcher.snapshotForInstance(i.id, i.name) else launch.Snapshot{
        .phase = .idle,
        .failure = null,
        .exit_code = null,
        .version = null,
        .version_id = null,
        .debug = false,
        .attempt_id = 0,
    };
    const launching = launch_snap.phase == .preparing;
    const running = launch_snap.phase == .running or (if (inst) |i| launcher.isInstanceRunning(i.id, i.name) else false);
    const busy = launching or running;
    const can_launch = !launch_disabled and !busy and acc != null and (srv != null or inst != null);
    const launch_label = if (launching) home_t.launching else if (running) home_t.running else home_t.recent_play_launch;

    // Resolve artwork with identical configuration to Quick Launch!
    const effective_icon_source: home_tiles.QuickLaunchIcon = switch (cfg.icon_source) {
        .server, .world => .world_or_server,
        else => cfg.icon_source,
    };
    const ql_compat: home_tiles.QuickLaunch = .{
        .account_id = target.account_id,
        .instance_id = target.instance_id,
        .server_id = target.server_id,
        .world_folder = target.world_folder,
        .icon_source = effective_icon_source,
        .icon_style = cfg.icon_style,
        .text_align = cfg.text_align,
    };
    const artwork = if (dvui.App.main_init) |mi|
        icons.resolveQuickLaunchArtwork(mi.io, paths, doc, servers, ql_compat, dvui.themeGet().dark)
    else
        null;
    const use_backdrop = artwork != null and cfg.icon_style.isBackdrop();
    const use_rounded = artwork != null and cfg.icon_style == .rounded;
    const hide_icon = cfg.icon_source == .none;
    const align_right = cfg.text_align == .right;
    const text_align_x: f32 = if (align_right) 1.0 else 0.0;
    const fallback_icon = if (srv != null) dvui.entypo.network else dvui.entypo.game_controller;

    const primary_title: []const u8 = if (srv) |s| s.name else if (inst) |i| i.name else home_t.tile_recent_play;
    const subtitle: []const u8 = if (launching)
        home_t.launching
    else if (running)
        home_t.running
    else if (active.world_folder) |w|
        if (acc) |a| fmt("{s} · {s}", .{ a.name, w }) else w
    else if (inst) |i|
        if (acc) |a| fmt("{s} · {s}", .{ a.name, i.minecraft_version }) else i.minecraft_version
    else if (acc) |a|
        a.name
    else
        home_t.ready;
    const subtitle_color = if (busy) theme.colors.accent else theme.colors.muted;
    const border_color = if (busy) theme.colors.accent else theme.colors.control_outline;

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
        .color_border = .{ .color = if (use_backdrop) dvui.Color.transparent else border_color },
    });
    defer card.deinit();

    if (use_backdrop) {
        icons.drawBackdrop(card.data(), artwork.?, cfg.icon_style);
        theme.surface.outline(card.data(), 1.0, .{ .color = border_color });
    }

    // Pause auto-rotation while hovered so user can comfortably click Launch or switch items.
    const hovered = card.data().borderRectScale().r.contains(dvui.currentWindow().mouse_pt);
    if (entries.len > 1 and cfg.interval_s > 0) {
        if (hovered) {
            carousel.last_advance_ns = now_ns;
        } else {
            const interval_ns: i128 = @as(i128, cfg.interval_s) * std.time.ns_per_s;
            if (now_ns - carousel.last_advance_ns >= interval_ns) {
                carousel.prev_index = carousel.index;
                carousel.index = (carousel.index + 1) % entries.len;
                carousel.last_advance_ns = now_ns;
                dvui.refresh(null, @src(), null);
            } else {
                const remain_us: i32 = @intCast(@max(@as(i128, 100_000), @divTrunc(interval_ns - (now_ns - carousel.last_advance_ns), std.time.ns_per_us)));
                dvui.timer(card.data().id.update("recent-play-auto"), @min(remain_us, 1_000_000));
            }
        }
    }

    const inner = card.data().contentRect();
    var launch_clicked = false;

    // Reserve bottom bar (rotation controls on bottom-left + Launch button on bottom-right).
    const bottom_bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .gravity_y = 1.0,
        .padding = R.all(0),
        .margin = .{ .y = 6 },
        .background = false,
    });
    {
        defer bottom_bar.deinit();

        // Bottom-right Launch button (packed with gravity_x = 1.0 first so it owns right side).
        const show_launch_text = inner.w >= 150;
        const launch_pad: R = if (show_launch_text) .{ .x = 12, .w = 12, .y = 5, .h = 5 } else .{ .x = 8, .w = 8, .y = 5, .h = 5 };
        const launch_fg = if (can_launch) theme.colors.on_accent else theme.colors.muted;
        var launch_btn: dvui.ButtonWidget = undefined;
        launch_btn.init(@src(), .{ .draw_focus = false, .grayed = !can_launch }, .{
            .id_extra = tile.id,
            .tag = fmt("recent-play-launch-{d}", .{tile.id}),
            .gravity_x = 1.0,
            .gravity_y = 0.5,
            .padding = launch_pad,
            .margin = R.all(0),
            .border = R.all(if (can_launch) 0 else 1),
            .corners = .all(theme.controlRadius()),
            .style = if (can_launch) .highlight else .control,
            .color_fill = if (can_launch) .{ .color = theme.colors.accent } else .{ .color = theme.colors.surface },
            .color_fill_hover = if (can_launch) .{ .color = theme.colors.accent.opacity(0.9) } else .{ .color = theme.colors.surface },
            .color_fill_press = if (can_launch) .{ .color = theme.colors.accent.opacity(0.8) } else .{ .color = theme.colors.surface },
            .color_border = .{ .color = if (can_launch) dvui.Color.transparent else theme.colors.control_outline },
            .label = .{ .text = launch_label },
        });
        components.buttonState(&launch_btn, can_launch, false);
        const btn_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        components.fixedIcon(@src(), launch_label, dvui.entypo.controller_play, 13.0, .{
            .gravity_y = 0.5,
            .margin = .{ .w = if (show_launch_text) 5 else 0 },
            .color_text = .{ .color = launch_fg },
            .background = false,
        });
        if (show_launch_text) {
            dvui.labelNoFmt(@src(), launch_label, .{ .align_y = 0.5 }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = launch_fg },
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
        }
        btn_row.deinit();
        if (allow_click and can_launch and launch_btn.clicked()) {
            launch_clicked = true;
        }
        launch_btn.deinit();

        // Bottom-left rotation controls (prev / dots / next) when > 1 recent item.
        if (entries.len > 1) {
            const nav_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .gravity_x = 0.0,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = .{ .w = 8 },
                .background = false,
            });
            defer nav_row.deinit();

            if (components.iconButton(@src(), "prev", dvui.entypo.chevron_small_left, .{
                .variant = .ghost,
                .enabled = allow_click,
                .size = 24,
                .tag = fmt("recent-play-prev-{d}", .{tile.id}),
            })) {
                carousel.index = if (carousel.index == 0) entries.len - 1 else carousel.index - 1;
                carousel.last_advance_ns = now_ns;
                dvui.refresh(null, @src(), null);
            }

            if (inner.w >= 175) {
                const counter = fmt("{d}/{d}", .{ carousel.index + 1, entries.len });
                dvui.labelNoFmt(@src(), counter, .{ .align_x = 0.5, .align_y = 0.5 }, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = theme.colors.muted },
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = .{ .x = 4, .w = 4 },
                    .background = false,
                });
            }

            if (components.iconButton(@src(), "next", dvui.entypo.chevron_small_right, .{
                .variant = .ghost,
                .enabled = allow_click,
                .size = 24,
                .tag = fmt("recent-play-next-{d}", .{tile.id}),
            })) {
                carousel.index = (carousel.index + 1) % entries.len;
                carousel.last_advance_ns = now_ns;
                dvui.refresh(null, @src(), null);
            }
        }
    }

    // Main content area above the bottom bar
    const main_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .both,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer main_row.deinit();

    const icon_sz: f32 = std.math.clamp(@min(inner.w * 0.24, @max(24.0, inner.h - 46.0) * 0.72), 24.0, 56.0);
    if (align_right) {
        if (use_rounded) {
            icons.drawRoundedIcon(artwork.?, icon_sz, .{ .x = 10 }, 1.0, 0.5);
        } else if (!hide_icon and !use_backdrop) {
            components.fixedIcon(@src(), "rp-icon", fallback_icon, @min(icon_sz * 0.65, 28.0), .{
                .gravity_x = 1.0,
                .gravity_y = 0.5,
                .color_text = .{ .color = theme.colors.accent },
                .margin = .{ .x = 10 },
                .background = false,
            });
        }
    } else {
        if (use_rounded) {
            icons.drawRoundedIcon(artwork.?, icon_sz, .{ .w = 10 }, 0.0, 0.5);
        } else if (!hide_icon and !use_backdrop) {
            components.fixedIcon(@src(), "rp-icon", fallback_icon, @min(icon_sz * 0.65, 28.0), .{
                .gravity_y = 0.5,
                .color_text = .{ .color = theme.colors.accent },
                .margin = .{ .w = 10 },
                .background = false,
            });
        }
    }

    const text_col = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .gravity_y = 0.5,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer text_col.deinit();

    dvui.labelNoFmt(@src(), primary_title, .{ .ellipsize = true, .align_x = text_align_x }, .{
        .font = if (inner.w >= 210 and inner.h >= 120) theme.titleFont() else theme.headingFont(),
        .color_text = .{ .color = theme.colors.foreground },
        .expand = .horizontal,
        .max_size_content = .width(0),
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    if (inner.h >= 72) {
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
    if (srv) |s| {
        if (inner.h >= 88) {
            const server_info = tiles_render.resolveServerQuickInfo(s, servers);
            const icon_reserve: f32 = if (use_rounded or (!hide_icon and !use_backdrop)) icon_sz + 14.0 else 0.0;
            tiles_render.drawServerStatusInline(server_info, @max(24.0, inner.w - icon_reserve), !running, text_align_x);
        }
    }

    return if (launch_clicked) target else null;
}

/// Renders a Folder Shortcut tile. Returns true when clicked.
pub fn drawFolderShortcutTile(
    tile: home_tiles.Tile,
    rect: R,
    doc: *const config.Document,
    paths: ?*const instances.Paths,
    page_target: LaunchTarget,
) bool {
    const cfg = tile.resolvedFolderShortcut();
    const label = cfg.label orelse defaultFolderLabel(cfg.target);
    const is_micro = rect.w < 96 or rect.h < 68;
    const is_landscape = rect.w > rect.h * 1.35;
    const pad: f32 = if (is_micro) 8.0 else 12.0;

    const arena = dvui.currentWindow().arena();
    const resolved_path = tiles_state.resolveFolderShortcutPath(arena, doc, paths, page_target, cfg);
    const subtitle: ?[]const u8 = if (resolved_path) |p|
        std.fs.path.basename(p)
    else
        null;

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
        .label = .{ .text = label },
    });
    defer btn.deinit();
    components.buttonState(&btn, true, true);

    const inner = btn.data().contentRect();
    if (is_micro) {
        const icon_sz = std.math.clamp(@min(inner.w, inner.h) * 0.52, 18.0, 30.0);
        components.fixedIcon(@src(), label, dvui.entypo.folder, icon_sz, .{
            .gravity_x = 0.5,
            .gravity_y = 0.5,
            .color_text = .{ .color = theme.colors.accent },
            .background = false,
        });
    } else if (is_landscape) {
        const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .gravity_y = 0.5,
            .padding = .{ .x = 6, .w = 4 },
            .margin = R.all(0),
            .background = false,
        });
        defer row.deinit();
        const icon_sz = std.math.clamp(inner.h * 0.40, 18.0, 30.0);
        components.fixedIcon(@src(), label, dvui.entypo.folder, icon_sz, .{
            .gravity_y = 0.5,
            .color_text = .{ .color = theme.colors.accent },
            .margin = .{ .w = 12 },
            .background = false,
        });
        const col = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .horizontal,
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer col.deinit();
        dvui.labelNoFmt(@src(), label, .{ .ellipsize = true, .align_y = 0.5 }, .{
            .font = theme.headingFont(),
            .color_text = .{ .color = theme.colors.foreground },
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        if (subtitle) |sub| if (inner.h >= 56 and sub.len > 0) {
            dvui.labelNoFmt(@src(), sub, .{ .ellipsize = true }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.muted },
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = R.all(0),
                .margin = .{ .y = 2 },
                .background = false,
            });
        };
    } else {
        const stack = dvui.box(@src(), .{ .dir = .vertical }, .{
            .gravity_x = 0.5,
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer stack.deinit();
        const icon_sz = std.math.clamp(@min(inner.w, inner.h) * 0.30, 22.0, 38.0);
        components.fixedIcon(@src(), label, dvui.entypo.folder, icon_sz, .{
            .gravity_x = 0.5,
            .gravity_y = 0.0,
            .color_text = .{ .color = theme.colors.accent },
            .margin = .{ .h = 8 },
            .background = false,
        });
        dvui.labelNoFmt(@src(), label, .{ .ellipsize = true, .align_x = 0.5 }, .{
            .font = theme.headingFont(),
            .color_text = .{ .color = theme.colors.foreground },
            .gravity_x = 0.5,
            .max_size_content = .width(inner.w),
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        if (subtitle) |sub| if (inner.h >= 96 and sub.len > 0) {
            dvui.labelNoFmt(@src(), sub, .{ .ellipsize = true, .align_x = 0.5 }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.muted },
                .gravity_x = 0.5,
                .max_size_content = .width(inner.w),
                .padding = R.all(0),
                .margin = .{ .y = 3 },
                .background = false,
            });
        };
    }

    return btn.clicked();
}

pub const ScreenshotTileClick = union(enum) {
    none,
    open_overlay: struct {
        instance_id: ?[]const u8,
        path: []const u8,
    },
    open_manager_empty,
};

pub fn collectShowcaseEntries(
    buf: *[home_tiles.max_screenshot_showcase_count]screenshots_core.Entry,
    entries: []const screenshots_core.Entry,
    cfg: home_tiles.ScreenshotShowcaseTile,
) []const screenshots_core.Entry {
    var count: usize = 0;
    for (entries) |e| {
        if (count >= cfg.max_count) break;
        if (cfg.source == .instance) {
            const want = cfg.instance_id orelse break;
            if (!std.mem.eql(u8, e.instance_id, want)) continue;
        }
        buf[count] = e;
        count += 1;
    }
    return buf[0..count];
}

/// Renders a Screenshot Showcase tile displaying recent screenshots (all instances or a specific instance).
/// Uses a blurred panel card with crisp mipmapped rendering; clicking expands into the big-screen tile.
pub fn drawScreenshotShowcaseTile(
    tile: home_tiles.Tile,
    rect: R,
    doc: *const config.Document,
    mgr: ?*screenshots_manager.Manager,
    carousel: *CarouselTileState,
    io: ?std.Io,
    allow_click: bool,
) ScreenshotTileClick {
    const cfg = tile.resolvedScreenshotShowcase();
    const home_t = i18n.t().home;

    if (mgr) |m| m.ensureLoaded(doc);
    _ = screenshots_media.poll();

    var entries_buf: [home_tiles.max_screenshot_showcase_count]screenshots_core.Entry = undefined;
    const all_entries = if (mgr) |m| m.snapshot().entries else &.{};
    const entries = collectShowcaseEntries(&entries_buf, all_entries, cfg);

    if (entries.len > 0) {
        if (carousel.index >= entries.len) carousel.index = 0;
    } else {
        carousel.index = 0;
    }

    const now_ns = dvui.frameTimeNS();
    if (carousel.last_advance_ns == 0) carousel.last_advance_ns = now_ns;

    const card = theme.panel(@src(), .{ .dir = .vertical }, .{
        .id_extra = tile.id,
        .tag = fmt("home-tile-{d}", .{tile.id}),
        .rect = rect,
        .padding = R.all(0),
        .margin = R.all(0),
        .border = R.all(1),
        .corners = .all(theme.cardRadius()),
        .background = true,
        .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_border = .{ .color = theme.colors.control_outline },
    });
    defer card.deinit();

    if (entries.len == 0) {
        var btn: dvui.ButtonWidget = undefined;
        btn.init(@src(), .{ .draw_focus = false }, .{
            .id_extra = tile.id,
            .expand = .both,
            .padding = R.all(10),
            .margin = R.all(0),
            .background = false,
            .label = .{ .text = home_t.screenshot_empty },
        });
        btn.processEvents();
        const stack = dvui.box(@src(), .{ .dir = .vertical }, .{
            .gravity_x = 0.5,
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        const icon_glyph = if (@hasDecl(dvui.entypo, "camera")) dvui.entypo.camera else dvui.entypo.images;
        components.fixedIcon(@src(), home_t.tile_screenshot_showcase, icon_glyph, 24.0, .{
            .gravity_x = 0.5,
            .gravity_y = 0.0,
            .color_text = .{ .color = theme.colors.muted },
            .margin = .{ .h = 6 },
            .background = false,
        });
        if (rect.w >= 110 and rect.h >= 72) {
            dvui.labelNoFmt(@src(), home_t.screenshot_empty, .{ .align_x = 0.5, .ellipsize = true }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.muted },
                .gravity_x = 0.5,
                .max_size_content = .width(@max(40.0, rect.w - 20.0)),
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
        }
        stack.deinit();
        const clicked = allow_click and btn.clicked();
        btn.deinit();
        return if (clicked) .open_manager_empty else .none;
    }

    const active = entries[carousel.index];
    const rs = theme.surface.innerFillRect(card.data().borderRectScale(), card.data().contentRectScale(), card.data().options.cornersGet(), card.data().options.borderGet());
    const corner_r = @max(0.0, theme.cardRadius() - 1.0);
    const use_preview_tier = rs.r.w > 460 or rs.r.h > 460;
    const loaded = if (use_preview_tier)
        screenshots_media.requestImage(io, active.path, .preview) orelse screenshots_media.requestImage(io, active.path, .thumb)
    else
        screenshots_media.requestImage(io, active.path, .thumb);

    if (loaded) |img| {
        screenshots_media.renderImage(img, rs, cfg.fit == .cover, corner_r);
    } else {
        const icon_glyph = if (@hasDecl(dvui.entypo, "camera")) dvui.entypo.camera else dvui.entypo.images;
        components.fixedIcon(@src(), active.file_name, icon_glyph, 24.0, .{
            .gravity_x = 0.5,
            .gravity_y = 0.5,
            .color_text = .{ .color = theme.colors.muted },
            .background = false,
        });
    }

    // Hover pause + auto-rotation
    const hovered = card.data().borderRectScale().r.contains(dvui.currentWindow().mouse_pt);
    if (entries.len > 1 and cfg.interval_s > 0) {
        if (hovered) {
            carousel.last_advance_ns = now_ns;
        } else {
            const interval_ns: i128 = @as(i128, cfg.interval_s) * std.time.ns_per_s;
            if (now_ns - carousel.last_advance_ns >= interval_ns) {
                carousel.index = (carousel.index + 1) % entries.len;
                carousel.last_advance_ns = now_ns;
                dvui.refresh(null, @src(), null);
            } else {
                const remain_us: i32 = @intCast(@max(@as(i128, 100_000), @divTrunc(interval_ns - (now_ns - carousel.last_advance_ns), std.time.ns_per_us)));
                dvui.timer(card.data().id.update("screenshot-showcase-auto"), @min(remain_us, 1_000_000));
            }
        }
    }

    var nav_consumed = false;

    // Top-right quick actions (Copy, Open, Reveal) — shown only while hovered
    if (hovered and rect.w >= 110 and rect.h >= 72) {
        const s_t = i18n.t().screenshots;
        const arena = dvui.currentWindow().arena();
        const top_bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .gravity_y = 0.0,
            .min_size_content = .{ .h = 26 },
            .padding = .{ .x = 8, .w = 8, .y = 6, .h = 6 },
            .margin = R.all(0),
            .background = false,
        });
        defer top_bar.deinit();

        const actions_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .gravity_x = 1.0,
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer actions_box.deinit();

        const copy_icon = if (@hasDecl(dvui.entypo, "copy")) dvui.entypo.copy else dvui.entypo.clipboard;
        if (components.iconButton(@src(), s_t.action_copy, copy_icon, .{
            .variant = .ghost,
            .enabled = allow_click and mgr != null,
            .size = 24,
            .tag = fmt("ss-tile-copy-{d}", .{tile.id}),
        })) {
            nav_consumed = true;
            if (mgr) |m| {
                screenshots_media.copyWithToast(m, io, active.path);
            }
        }

        _ = dvui.spacer(@src(), .{ .min_size_content = .width(4) });
        const open_icon = if (@hasDecl(dvui.entypo, "popup")) dvui.entypo.popup else dvui.entypo.export_icon;
        if (components.iconButton(@src(), s_t.action_open, open_icon, .{
            .variant = .ghost,
            .enabled = allow_click,
            .size = 24,
            .tag = fmt("ss-tile-open-{d}", .{tile.id}),
        })) {
            nav_consumed = true;
            screenshots_media.openWithToast(arena, active.path);
        }

        _ = dvui.spacer(@src(), .{ .min_size_content = .width(4) });
        if (components.iconButton(@src(), s_t.action_reveal, dvui.entypo.folder, .{
            .variant = .ghost,
            .enabled = allow_click and mgr != null,
            .size = 24,
            .tag = fmt("ss-tile-reveal-{d}", .{tile.id}),
        })) {
            nav_consumed = true;
            if (mgr) |m| {
                screenshots_media.revealWithToast(m, arena, active.path);
            }
        }
    }

    // Bottom overlay bar (caption + prev/next) — shown only while hovered, aligned 24px height
    if (hovered and ((cfg.show_caption and rect.h >= 84) or (entries.len > 1 and rect.w >= 110))) {
        const bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .gravity_y = 1.0,
            .min_size_content = .{ .h = 24 },
            .padding = .{ .x = 8, .w = 8, .y = 6, .h = 6 },
            .margin = R.all(0),
            .background = false,
        });
        defer bar.deinit();

        if (entries.len > 1) {
            const nav_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .gravity_x = 1.0,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer nav_box.deinit();

            if (components.iconButton(@src(), "prev", dvui.entypo.chevron_small_left, .{
                .variant = .ghost,
                .enabled = allow_click,
                .size = 24,
                .tag = fmt("ss-prev-{d}", .{tile.id}),
            })) {
                carousel.index = if (carousel.index == 0) entries.len - 1 else carousel.index - 1;
                carousel.last_advance_ns = now_ns;
                nav_consumed = true;
                dvui.refresh(null, @src(), null);
            }
            if (rect.w >= 165) {
                dvui.labelNoFmt(@src(), fmt("{d}/{d}", .{ carousel.index + 1, entries.len }), .{ .align_x = 0.5, .align_y = 0.5 }, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = theme.colors.muted },
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = .{ .x = 4, .w = 4 },
                    .background = false,
                });
            }
            if (components.iconButton(@src(), "next", dvui.entypo.chevron_small_right, .{
                .variant = .ghost,
                .enabled = allow_click,
                .size = 24,
                .tag = fmt("ss-next-{d}", .{tile.id}),
            })) {
                carousel.index = (carousel.index + 1) % entries.len;
                carousel.last_advance_ns = now_ns;
                nav_consumed = true;
                dvui.refresh(null, @src(), null);
            }
        }

        if (cfg.show_caption and rect.h >= 84) {
            const cap = if (cfg.source == .recent)
                fmt("{s} · {s}", .{ active.instance_name, active.date_label })
            else
                active.date_label;
            dvui.labelNoFmt(@src(), cap, .{ .ellipsize = true, .align_y = 0.5 }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.foreground },
                .gravity_x = 0.0,
                .gravity_y = 0.5,
                .max_size_content = .width(@max(40.0, rect.w - 130.0)),
                .padding = R.all(0),
                .margin = .{ .w = 6 },
                .background = false,
            });
        }
    }

    // Full-tile click surface (buttons in top_bar/bar above already consume their own clicks)
    var click_btn: dvui.ButtonWidget = undefined;
    click_btn.init(@src(), .{ .draw_focus = false }, .{
        .id_extra = tile.id,
        .rect = .{ .x = 0, .y = 0, .w = rect.w, .h = rect.h },
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
        .label = .{ .text = active.file_name },
    });
    click_btn.processEvents();
    const clicked = allow_click and !nav_consumed and click_btn.clicked();
    click_btn.deinit();

    if (clicked) {
        return .{ .open_overlay = .{
            .instance_id = if (cfg.source == .instance) cfg.instance_id else null,
            .path = active.path,
        } };
    }
    return .none;
}

/// Renders the body of the expanded big-screen Screenshot tile (`ActivePicker.page_screenshot`).
pub fn drawScreenshotOverlayBody(
    ui: *tiles_state.Ui,
    mgr: ?*screenshots_manager.Manager,
    io: ?std.Io,
    interactive: bool,
) void {
    _ = screenshots_media.poll();
    const cur_path = ui.screenshotOverlayPath() orelse {
        components.emptyState(@src(), i18n.t().home.screenshot_empty);
        return;
    };
    const inst_filter = ui.screenshotOverlayInstance();
    const all_entries = if (mgr) |m| m.snapshot().entries else &.{};
    const arena = dvui.currentWindow().arena();

    var filtered: std.ArrayList(screenshots_core.Entry) = .empty;
    var cur_idx: usize = 0;
    var found = false;
    for (all_entries) |e| {
        if (inst_filter) |want| {
            if (!std.mem.eql(u8, e.instance_id, want)) continue;
        }
        if (std.mem.eql(u8, e.path, cur_path)) {
            cur_idx = filtered.items.len;
            found = true;
        }
        filtered.append(arena, e) catch break;
    }

    const active_entry: ?screenshots_core.Entry = if (found and cur_idx < filtered.items.len) filtered.items[cur_idx] else null;

    // Bottom info & prev/next bar
    if (active_entry != null or filtered.items.len > 1) {
        const footer = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .gravity_y = 1.0,
            .padding = R.all(0),
            .margin = .{ .y = 8 },
            .background = false,
        });
        defer footer.deinit();

        if (filtered.items.len > 1) {
            const nav = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .gravity_x = 1.0,
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer nav.deinit();
            if (components.iconButton(@src(), "prev", dvui.entypo.chevron_small_left, .{
                .variant = .ghost,
                .enabled = interactive,
                .size = 28,
                .tag = "ss-overlay-prev",
            })) {
                const prev_i = if (cur_idx == 0) filtered.items.len - 1 else cur_idx - 1;
                ui.setScreenshotOverlay(inst_filter, filtered.items[prev_i].path);
            }
            dvui.labelNoFmt(@src(), fmt("{d} / {d}", .{ cur_idx + 1, filtered.items.len }), .{ .align_y = 0.5 }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.muted },
                .gravity_y = 0.5,
                .margin = .{ .x = 6, .w = 6 },
                .background = false,
            });
            if (components.iconButton(@src(), "next", dvui.entypo.chevron_small_right, .{
                .variant = .ghost,
                .enabled = interactive,
                .size = 28,
                .tag = "ss-overlay-next",
            })) {
                const next_i = (cur_idx + 1) % filtered.items.len;
                ui.setScreenshotOverlay(inst_filter, filtered.items[next_i].path);
            }
        }

        if (active_entry) |e| {
            const meta = fmt("{s} · {s}", .{ e.instance_name, e.date_label });
            dvui.labelNoFmt(@src(), meta, .{ .ellipsize = true, .align_y = 0.5 }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.muted },
                .expand = .horizontal,
                .gravity_y = 0.5,
                .max_size_content = .width(0),
                .background = false,
            });
        }
    }

    // Large crisp preview surface
    const canvas = theme.surface.box(@src(), .{}, .{
        .expand = .both,
        .padding = R.all(4),
        .margin = R.all(0),
        .border = R.all(1),
        .corners = .all(theme.controlRadius()),
        .background = true,
        .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_border = .{ .color = theme.colors.control_outline },
    });
    defer canvas.deinit();

    if (screenshots_media.handleFlipEvents(
        canvas.data(),
        interactive,
        interactive,
        cur_idx,
        filtered.items.len,
    )) |next_idx| {
        ui.setScreenshotOverlay(inst_filter, filtered.items[next_idx].path);
        dvui.refresh(null, @src(), null);
    }

    const rs = canvas.data().contentRectScale();
    if (screenshots_media.requestImage(io, cur_path, .preview)) |img| {
        screenshots_media.renderImage(img, rs, false, @max(0.0, theme.controlRadius() - 2.0));
    } else if (screenshots_media.requestImage(io, cur_path, .thumb)) |thumb| {
        screenshots_media.renderImage(thumb, rs, false, @max(0.0, theme.controlRadius() - 2.0));
    } else {
        dvui.labelNoFmt(@src(), i18n.t().common.loading, .{ .align_x = 0.5, .align_y = 0.5 }, .{
            .font = theme.captionFont(),
            .color_text = .{ .color = theme.colors.muted },
            .expand = .both,
            .background = false,
        });
    }
}

fn parseHexColor(raw: ?[]const u8) dvui.Color {
    const fallback = theme.panelColor(theme.colors.surface);
    const s = std.mem.trim(u8, raw orelse return fallback, " \t\r\n");
    const hex = if (std.mem.startsWith(u8, s, "#")) s[1..] else s;
    if (hex.len == 6) {
        const r = std.fmt.parseInt(u8, hex[0..2], 16) catch return fallback;
        const g = std.fmt.parseInt(u8, hex[2..4], 16) catch return fallback;
        const b = std.fmt.parseInt(u8, hex[4..6], 16) catch return fallback;
        return .{ .r = r, .g = g, .b = b, .a = 255 };
    }
    if (hex.len == 8) {
        const r = std.fmt.parseInt(u8, hex[0..2], 16) catch return fallback;
        const g = std.fmt.parseInt(u8, hex[2..4], 16) catch return fallback;
        const b = std.fmt.parseInt(u8, hex[4..6], 16) catch return fallback;
        const a = std.fmt.parseInt(u8, hex[6..8], 16) catch return fallback;
        return .{ .r = r, .g = g, .b = b, .a = a };
    }
    return fallback;
}

/// Renders an interactive 3D Minecraft skin + cape showcase Home tile.
pub fn drawSkin3dTile(
    tile: home_tiles.Tile,
    rect: R,
    doc: *const config.Document,
    page_target: LaunchTarget,
    view_state: *skin_3d.ViewState,
    io: ?std.Io,
    allow_drag: bool,
) void {
    _ = skin_media.poll();
    const cfg = tile.resolvedSkin3d();

    var skin_tex: skin_media.SkinTexture = skin_media.defaultSkin("default");
    var cape_tex: ?skin_media.SkinTexture = null;
    var model: home_tiles.SkinModel = .classic;

    switch (cfg.source) {
        .page_account => {
            const acc = findAccount(doc, page_target.account_id) orelse findAccount(doc, doc.selected_account);
            if (acc) |a| {
                const bundle = skin_media.requestAccount(io, a);
                skin_tex = bundle.skin;
                cape_tex = bundle.cape;
                model = switch (bundle.model) {
                    .classic => .classic,
                    .slim => .slim,
                };
            }
        },
        .account => {
            if (findAccount(doc, cfg.account_id)) |a| {
                const bundle = skin_media.requestAccount(io, a);
                skin_tex = bundle.skin;
                cape_tex = bundle.cape;
                model = switch (bundle.model) {
                    .classic => .classic,
                    .slim => .slim,
                };
            }
        },
        .custom_file => {
            model = cfg.custom_model;
            if (cfg.custom_skin_path) |p| {
                if (skin_media.requestLocalFile(io, p, false)) |local_skin| {
                    skin_tex = local_skin;
                }
            }
        },
    }

    if (cfg.show_cape) {
        if (cfg.custom_cape_path) |cp| {
            if (skin_media.requestLocalFile(io, cp, true)) |local_cape| {
                cape_tex = local_cape;
            }
        }
    } else {
        cape_tex = null;
    }

    const render_params: skin_3d.RenderParams = .{
        .skin = skin_tex,
        .cape = cape_tex,
        .model = switch (model) {
            .classic => .classic,
            .slim => .slim,
        },
        .animation = cfg.animation,
        .auto_reset = cfg.auto_reset,
        .follow_mouse = cfg.follow_mouse,
        .allow_drag = allow_drag,
    };

    switch (cfg.background) {
        .panel => {
            const card = theme.panel(@src(), .{}, .{
                .id_extra = tile.id,
                .tag = fmt("home-tile-{d}", .{tile.id}),
                .rect = rect,
                .padding = R.all(4),
                .margin = R.all(0),
                .border = R.all(1),
                .corners = .all(theme.cardRadius()),
                .background = true,
                .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
                .color_border = .{ .color = theme.colors.control_outline },
            });
            defer card.deinit();
            skin_3d.draw(card.data(), card.data().contentRectScale(), view_state, render_params);
        },
        .transparent => {
            const card = dvui.box(@src(), .{}, .{
                .id_extra = tile.id,
                .tag = fmt("home-tile-{d}", .{tile.id}),
                .rect = rect,
                .padding = R.all(4),
                .margin = R.all(0),
                .background = false,
            });
            defer card.deinit();
            skin_3d.draw(card.data(), card.data().contentRectScale(), view_state, render_params);
        },
        .solid => {
            const bg_col = parseHexColor(cfg.background_color);
            const card = theme.surface.box(@src(), .{}, .{
                .id_extra = tile.id,
                .tag = fmt("home-tile-{d}", .{tile.id}),
                .rect = rect,
                .padding = R.all(4),
                .margin = R.all(0),
                .border = R.all(1),
                .corners = .all(theme.cardRadius()),
                .background = true,
                .color_fill = .{ .color = bg_col },
                .color_border = .{ .color = theme.colors.control_outline },
            });
            defer card.deinit();
            skin_3d.draw(card.data(), card.data().contentRectScale(), view_state, render_params);
        },
        .image => {
            const card = theme.panel(@src(), .{}, .{
                .id_extra = tile.id,
                .tag = fmt("home-tile-{d}", .{tile.id}),
                .rect = rect,
                .padding = R.all(0),
                .margin = R.all(0),
                .border = R.all(1),
                .corners = .all(theme.cardRadius()),
                .background = true,
                .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
                .color_border = .{ .color = theme.colors.control_outline },
            });
            defer card.deinit();
            const content_rs = theme.surface.innerFillRect(card.data().borderRectScale(), card.data().contentRectScale(), card.data().options.cornersGet(), card.data().options.borderGet());
            if (io) |active_io| {
                if (cfg.background_image_path) |p| {
                    if (media.loadTileImage(active_io, p)) |img| {
                        img.render(content_rs, cfg.background_image_fit == .cover, @max(0.0, theme.cardRadius() - 1.0));
                    }
                }
            }
            skin_3d.draw(card.data(), content_rs, view_state, render_params);
        },
    }
}
