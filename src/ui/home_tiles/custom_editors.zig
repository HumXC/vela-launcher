//! Editor modals and native file-picker polling for Home custom & utility tiles:
//! Text, Image, Note, Recent Play, and Folder Shortcut.
const std = @import("std");
const dvui = @import("dvui");
const config = @import("../../core/config.zig");
const home_tiles = config.home_tiles;
const components = @import("../components.zig");
const theme = @import("../theme.zig");
const i18n = @import("../i18n.zig");
const tiles_state = @import("state.zig");
const media = @import("media.zig");
const R = dvui.Rect;

const fmt = components.fmt;
const Ui = tiles_state.Ui;
const Context = tiles_state.Context;
const copyOpt = tiles_state.copyOpt;

fn discardPicker(ui: *Ui, ctx: Context) void {
    if (ui.picker_ticket) |ticket| {
        if (ctx.picker) |p| p.discard(ticket);
        ui.picker_ticket = null;
        ui.picker_purpose = .none;
    }
}

pub fn pollFilePicker(ui: *Ui, ctx: Context) void {
    const ticket = ui.picker_ticket orelse return;
    const picker = ctx.picker orelse {
        ui.picker_ticket = null;
        ui.picker_purpose = .none;
        return;
    };
    var result = picker.take(ticket) orelse return;
    defer result.deinit();
    const purpose = ui.picker_purpose;
    ui.picker_ticket = null;
    ui.picker_purpose = .none;
    const selected = result.path orelse return;
    if (selected.len == 0) return;

    switch (purpose) {
        .image_file => {
            @memset(&ui.image_editor.path_buf, 0);
            ui.image_editor.path_len = copyOpt(&ui.image_editor.path_buf, selected);
        },
        .folder_path => {
            @memset(&ui.folder_editor.custom_path_buf, 0);
            ui.folder_editor.custom_path_len = copyOpt(&ui.folder_editor.custom_path_buf, selected);
        },
        .skin_3d_skin_file => {
            @memset(&ui.skin_3d_editor.custom_skin_buf, 0);
            ui.skin_3d_editor.custom_skin_len = copyOpt(&ui.skin_3d_editor.custom_skin_buf, selected);
        },
        .skin_3d_cape_file => {
            @memset(&ui.skin_3d_editor.custom_cape_buf, 0);
            ui.skin_3d_editor.custom_cape_len = copyOpt(&ui.skin_3d_editor.custom_cape_buf, selected);
        },
        .skin_3d_bg_image => {
            @memset(&ui.skin_3d_editor.bg_image_buf, 0);
            ui.skin_3d_editor.bg_image_len = copyOpt(&ui.skin_3d_editor.bg_image_buf, selected);
        },
        .none => {},
    }
    dvui.refresh(null, @src(), null);
}

fn drawMultilineField(src: std.builtin.SourceLocation, label: []const u8, buf: []u8, min_h: f32, tag: []const u8) usize {
    const group = dvui.box(src, .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .padding = R.all(0),
        .margin = .{ .h = theme.spacing.field_gap },
        .background = false,
    });
    defer group.deinit();

    components.fieldLabel(@src(), label);
    const body_font = theme.bodyFont();
    var opts = theme.controlOptions(body_font.lineHeight()).override(.{
        .tag = tag,
        .expand = .horizontal,
        .min_size_content = .{ .h = min_h },
        .margin = R.all(0),
        .padding = R.all(8),
    });
    opts.font = body_font;
    var entry: dvui.TextEntryWidget = undefined;
    entry.init(@src(), .{
        .text = .{ .buffer = buf },
        .multiline = true,
        .cache_layout = false,
        .tree_sitter = null,
    }, opts);
    entry.processEvents();
    theme.drawEntry(&entry, false);
    defer theme.deinitEntry(&entry);
    return std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
}

fn drawStepperRow(
    src: std.builtin.SourceLocation,
    label: []const u8,
    value: *u8,
    min_val: u8,
    max_val: u8,
    step: u8,
    unit: []const u8,
    enabled: bool,
    tag_prefix: []const u8,
) void {
    const row = dvui.box(src, .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .padding = R.all(0),
        .margin = .{ .h = theme.spacing.field_gap },
        .background = false,
    });
    defer row.deinit();

    const stepper = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .gravity_x = 1.0,
        .gravity_y = 0.5,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    {
        defer stepper.deinit();
        const minus_icon = if (@hasDecl(dvui.entypo, "minus")) dvui.entypo.minus else dvui.entypo.chevron_small_left;
        if (components.iconButton(@src(), "-", minus_icon, .{
            .enabled = enabled and value.* > min_val,
            .size = 28,
            .tag = fmt("{s}-dec", .{tag_prefix}),
        })) {
            value.* = @max(min_val, value.* -| step);
        }
        const val_text = fmt("{d}{s}", .{ value.*, unit });
        dvui.labelNoFmt(@src(), val_text, .{ .align_x = 0.5, .align_y = 0.5 }, .{
            .font = theme.bodyFont(),
            .min_size_content = .{ .w = 46 },
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = .{ .x = 6, .w = 6 },
            .background = false,
        });
        const plus_icon = if (@hasDecl(dvui.entypo, "plus")) dvui.entypo.plus else dvui.entypo.chevron_small_right;
        if (components.iconButton(@src(), "+", plus_icon, .{
            .enabled = enabled and value.* < max_val,
            .size = 28,
            .tag = fmt("{s}-inc", .{tag_prefix}),
        })) {
            value.* = @min(max_val, value.* +| step);
        }
    }

    dvui.labelNoFmt(@src(), label, .{ .align_y = 0.5 }, .{
        .font = theme.bodyFont(),
        .expand = .horizontal,
        .gravity_y = 0.5,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
}

pub fn drawTextTileEditorModal(ui: *Ui, ctx: Context) void {
    if (!ui.text_editor.open) return;
    const home_t = i18n.t().home;
    const prev_pages_len = home_tiles.resolve(ctx.store.snapshot().home_pages).len;
    var open = ui.text_editor.open;
    const window = components.modalWithClose(@src(), home_t.text_editor_title, 520, &open);
    defer window.deinit();

    const footer_action = components.modalFormActions(@src(), .{
        .save_enabled = ctx.allow_mutations,
    });

    const scroll = components.scrollBody(@src());
    defer scroll.deinit();

    ui.text_editor.text_len = drawMultilineField(@src(), home_t.text_content, &ui.text_editor.text_buf, 96, "text-tile-content");

    drawStepperRow(
        @src(),
        home_t.text_font_size,
        &ui.text_editor.font_size,
        home_tiles.min_text_font_size,
        home_tiles.max_text_font_size,
        2,
        "px",
        ctx.allow_mutations,
        "text-font-size",
    );

    const family_labels = [_][]const u8{
        home_t.text_font_body,
        home_t.text_font_heading,
        home_t.text_font_mono,
    };
    var family_idx: usize = @intFromEnum(ui.text_editor.font_family);
    components.fieldLabel(@src(), home_t.text_font_family);
    if (components.dropdown(@src(), home_t.text_font_family, &family_labels, .{ .choice = &family_idx }, .{}, .{
        .tag = "text-font-family",
        .margin = .{ .h = theme.spacing.field_gap },
    })) {
        ui.text_editor.font_family = @enumFromInt(family_idx);
    }

    const active_io: ?std.Io = if (dvui.App.main_init) |mi| mi.io else null;
    const sys_fonts = media.systemFonts(active_io);
    const arena = dvui.currentWindow().arena();
    const cur_family = ui.text_editor.customFontFamily();
    var custom_not_in_list = false;
    var selected_sys_idx: usize = 0;
    if (cur_family) |fam| {
        var found = false;
        for (sys_fonts, 0..) |sf, i| {
            if (std.ascii.eqlIgnoreCase(sf.family, fam)) {
                selected_sys_idx = i + 1;
                found = true;
                break;
            }
        }
        if (!found) {
            custom_not_in_list = true;
            selected_sys_idx = sys_fonts.len + 1;
        }
    }
    const extra_count: usize = 1 + sys_fonts.len + @as(usize, if (custom_not_in_list) 1 else 0);
    if (arena.alloc([]const u8, extra_count) catch null) |font_labels| {
        font_labels[0] = home_t.text_choose_font;
        for (sys_fonts, 0..) |sf, i| font_labels[i + 1] = sf.family;
        if (custom_not_in_list) font_labels[sys_fonts.len + 1] = cur_family.?;
        components.fieldLabel(@src(), home_t.text_custom_font);
        if (components.dropdown(@src(), home_t.text_custom_font, font_labels, .{ .choice = &selected_sys_idx }, .{}, .{
            .tag = "text-system-font-family",
            .margin = .{ .h = theme.spacing.field_gap },
        })) {
            if (selected_sys_idx == 0) {
                @memset(&ui.text_editor.custom_font_family_buf, 0);
                ui.text_editor.custom_font_family_len = 0;
            } else if (selected_sys_idx <= sys_fonts.len) {
                @memset(&ui.text_editor.custom_font_family_buf, 0);
                ui.text_editor.custom_font_family_len = copyOpt(&ui.text_editor.custom_font_family_buf, sys_fonts[selected_sys_idx - 1].family);
            }
        }
    }

    const align_h_labels = [_][]const u8{
        home_t.text_align_left,
        home_t.text_align_center,
        home_t.text_align_right,
    };
    var align_h_idx: usize = @intFromEnum(ui.text_editor.align_x);
    components.fieldLabel(@src(), home_t.text_align_h);
    if (components.dropdown(@src(), home_t.text_align_h, &align_h_labels, .{ .choice = &align_h_idx }, .{}, .{
        .tag = "text-align-h",
        .margin = .{ .h = theme.spacing.field_gap },
    })) {
        ui.text_editor.align_x = @enumFromInt(align_h_idx);
    }

    const align_v_labels = [_][]const u8{
        home_t.text_align_top,
        home_t.text_align_center,
        home_t.text_align_bottom,
    };
    var align_v_idx: usize = @intFromEnum(ui.text_editor.align_y);
    components.fieldLabel(@src(), home_t.text_align_v);
    if (components.dropdown(@src(), home_t.text_align_v, &align_v_labels, .{ .choice = &align_v_idx }, .{}, .{
        .tag = "text-align-v",
        .margin = .{ .h = theme.spacing.field_gap },
    })) {
        ui.text_editor.align_y = @enumFromInt(align_v_idx);
    }

    _ = components.toggle(@src(), &ui.text_editor.show_background, home_t.tile_show_background, .{
        .enabled = ctx.allow_mutations,
    });

    switch (footer_action) {
        .save => {
            discardPicker(ui, ctx);
            tiles_state.saveTextTile(ctx.store, &ui.text_editor);
            ui.text_editor.open = false;
            const next_pages_len = home_tiles.resolve(ctx.store.snapshot().home_pages).len;
            if (next_pages_len > prev_pages_len) ui.goToPage(next_pages_len - 1, next_pages_len);
        },
        .cancel => {
            discardPicker(ui, ctx);
            ui.text_editor.open = false;
        },
        .none => {
            if (!open) {
                discardPicker(ui, ctx);
                ui.text_editor.open = false;
            }
        },
    }
}

pub fn drawImageTileEditorModal(ui: *Ui, ctx: Context) void {
    if (!ui.image_editor.open) return;
    const home_t = i18n.t().home;
    const prev_pages_len = home_tiles.resolve(ctx.store.snapshot().home_pages).len;
    var open = ui.image_editor.open;
    const window = components.modalWithClose(@src(), home_t.image_editor_title, 480, &open);
    defer window.deinit();

    const footer_action = components.modalFormActions(@src(), .{
        .save_enabled = ctx.allow_mutations,
    });

    const scroll = components.scrollBody(@src());
    defer scroll.deinit();

    components.fieldLabel(@src(), home_t.image_file_label);
    const pick_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .padding = R.all(0),
        .margin = .{ .h = theme.spacing.field_gap },
        .background = false,
    });
    {
        defer pick_row.deinit();
        if (components.button(@src(), home_t.image_choose_file, .{
            .enabled = ctx.allow_mutations and ctx.picker != null and ui.picker_ticket == null,
            .placement = .footer,
            .tag = "image-tile-choose",
            .min_width = 0,
        })) {
            if (ctx.picker) |picker| {
                if (picker.request(.{
                    .kind = .file,
                    .title = home_t.image_choose_file,
                    .extensions = media.image_extensions,
                })) |ticket| {
                    ui.picker_ticket = ticket;
                    ui.picker_purpose = .image_file;
                } else |_| {}
            }
        }
        if (ui.image_editor.imagePath() != null) {
            _ = dvui.spacer(@src(), .{ .min_size_content = .width(8) });
            if (components.button(@src(), home_t.image_clear_file, .{
                .enabled = ctx.allow_mutations,
                .placement = .footer,
                .tag = "image-tile-clear",
                .min_width = 0,
            })) {
                @memset(&ui.image_editor.path_buf, 0);
                ui.image_editor.path_len = 0;
            }
        }
    }
    if (ui.image_editor.imagePath()) |img_path| {
        dvui.labelNoFmt(@src(), img_path, .{ .ellipsize = true }, .{
            .font = theme.captionFont(),
            .color_text = .{ .color = theme.colors.muted },
            .expand = .horizontal,
            .margin = .{ .h = theme.spacing.field_gap },
            .background = false,
        });
    }

    const fit_labels = [_][]const u8{
        home_t.image_fit_cover,
        home_t.image_fit_contain,
    };
    var fit_idx: usize = @intFromEnum(ui.image_editor.fit);
    components.fieldLabel(@src(), home_t.image_fit_label);
    if (components.dropdown(@src(), home_t.image_fit_label, &fit_labels, .{ .choice = &fit_idx }, .{}, .{
        .tag = "image-tile-fit",
        .margin = .{ .h = theme.spacing.field_gap },
    })) {
        ui.image_editor.fit = @enumFromInt(fit_idx);
    }

    switch (footer_action) {
        .save => {
            discardPicker(ui, ctx);
            tiles_state.saveImageTile(ctx.store, &ui.image_editor);
            ui.image_editor.open = false;
            const next_pages_len = home_tiles.resolve(ctx.store.snapshot().home_pages).len;
            if (next_pages_len > prev_pages_len) ui.goToPage(next_pages_len - 1, next_pages_len);
        },
        .cancel => {
            discardPicker(ui, ctx);
            ui.image_editor.open = false;
        },
        .none => {
            if (!open) {
                discardPicker(ui, ctx);
                ui.image_editor.open = false;
            }
        },
    }
}

pub fn drawNoteTileEditorModal(ui: *Ui, ctx: Context) void {
    if (!ui.note_editor.open) return;
    const home_t = i18n.t().home;
    const prev_pages_len = home_tiles.resolve(ctx.store.snapshot().home_pages).len;
    var open = ui.note_editor.open;
    const window = components.modalWithClose(@src(), home_t.note_editor_title, 520, &open);
    defer window.deinit();

    const footer_action = components.modalFormActions(@src(), .{
        .save_enabled = ctx.allow_mutations,
    });

    const scroll = components.scrollBody(@src());
    defer scroll.deinit();

    _ = components.field(@src(), home_t.note_title_label, &ui.note_editor.title_buf, .{
        .tag = "note-tile-title",
        .gap_after = theme.spacing.field_gap,
    });
    ui.note_editor.title_len = std.mem.indexOfScalar(u8, &ui.note_editor.title_buf, 0) orelse ui.note_editor.title_buf.len;

    ui.note_editor.body_len = drawMultilineField(@src(), home_t.note_body_label, &ui.note_editor.body_buf, 180, "note-tile-body");

    switch (footer_action) {
        .save => {
            tiles_state.saveNoteTile(ctx.store, &ui.note_editor);
            ui.note_editor.open = false;
            const next_pages_len = home_tiles.resolve(ctx.store.snapshot().home_pages).len;
            if (next_pages_len > prev_pages_len) ui.goToPage(next_pages_len - 1, next_pages_len);
        },
        .cancel => ui.note_editor.open = false,
        .none => {
            if (!open) ui.note_editor.open = false;
        },
    }
}

pub fn drawRecentPlayTileEditorModal(ui: *Ui, ctx: Context) void {
    if (!ui.recent_editor.open) return;
    const home_t = i18n.t().home;
    const prev_pages_len = home_tiles.resolve(ctx.store.snapshot().home_pages).len;
    var open = ui.recent_editor.open;
    const window = components.modalWithClose(@src(), home_t.recent_play_editor_title, 500, &open);
    defer window.deinit();

    const footer_action = components.modalFormActions(@src(), .{
        .save_enabled = ctx.allow_mutations,
    });

    const scroll = components.scrollBody(@src());
    defer scroll.deinit();

    drawStepperRow(
        @src(),
        home_t.recent_play_count,
        &ui.recent_editor.max_count,
        home_tiles.min_recent_play_count,
        home_tiles.max_recent_play_count,
        1,
        "",
        ctx.allow_mutations,
        "recent-play-count",
    );

    _ = components.toggle(@src(), &ui.recent_editor.autoplay, home_t.news_carousel_autoplay, .{
        .enabled = ctx.allow_mutations,
    });
    if (ui.recent_editor.autoplay) {
        drawStepperRow(
            @src(),
            home_t.news_carousel_interval,
            &ui.recent_editor.interval_s,
            home_tiles.min_recent_play_interval_s,
            home_tiles.max_recent_play_interval_s,
            1,
            "s",
            ctx.allow_mutations,
            "recent-play-interval",
        );
    }

    // Icon & background configuration matching Quick Launch
    const icon_sources = [_]home_tiles.QuickLaunchIcon{ .default, .world_or_server, .instance, .none };
    const icon_source_labels = [_][]const u8{
        home_t.ql_icon_default,
        home_t.ql_icon_world_or_server,
        home_t.ql_icon_instance,
        home_t.ql_icon_none,
    };
    var src_idx: usize = 0;
    for (icon_sources, 0..) |s, i| {
        if (s == ui.recent_editor.icon_source) {
            src_idx = i;
            break;
        }
    }
    components.fieldLabel(@src(), home_t.ql_icon_source);
    if (components.dropdown(@src(), home_t.ql_icon_source, &icon_source_labels, .{ .choice = &src_idx }, .{}, .{
        .tag = "recent-play-icon-source",
        .margin = .{ .h = theme.spacing.field_gap },
    })) {
        ui.recent_editor.icon_source = icon_sources[src_idx];
    }

    if (ui.recent_editor.icon_source != .none) {
        const style_labels = [_][]const u8{
            home_t.ql_style_rounded,
            home_t.ql_style_backdrop_left,
            home_t.ql_style_backdrop_right,
            home_t.ql_style_backdrop_fill,
        };
        var style_idx: usize = @intFromEnum(ui.recent_editor.icon_style);
        components.fieldLabel(@src(), home_t.ql_icon_style);
        if (components.dropdown(@src(), home_t.ql_icon_style, &style_labels, .{ .choice = &style_idx }, .{}, .{
            .tag = "recent-play-icon-style",
            .margin = .{ .h = theme.spacing.field_gap },
        })) {
            ui.recent_editor.icon_style = @enumFromInt(style_idx);
        }
    }

    const align_labels = [_][]const u8{
        home_t.ql_align_left,
        home_t.ql_align_right,
    };
    var align_idx: usize = @intFromEnum(ui.recent_editor.text_align);
    components.fieldLabel(@src(), home_t.ql_text_align);
    if (components.dropdown(@src(), home_t.ql_text_align, &align_labels, .{ .choice = &align_idx }, .{}, .{
        .tag = "recent-play-text-align",
        .margin = .{ .h = theme.spacing.field_gap },
    })) {
        ui.recent_editor.text_align = @enumFromInt(align_idx);
    }

    switch (footer_action) {
        .save => {
            tiles_state.saveRecentPlayTile(ctx.store, &ui.recent_editor);
            ui.recent_editor.open = false;
            const next_pages_len = home_tiles.resolve(ctx.store.snapshot().home_pages).len;
            if (next_pages_len > prev_pages_len) ui.goToPage(next_pages_len - 1, next_pages_len);
        },
        .cancel => ui.recent_editor.open = false,
        .none => {
            if (!open) ui.recent_editor.open = false;
        },
    }
}

pub fn drawFolderShortcutEditorModal(ui: *Ui, ctx: Context) void {
    if (!ui.folder_editor.open) return;
    const home_t = i18n.t().home;
    const doc = ctx.store.snapshot();
    const prev_pages_len = home_tiles.resolve(doc.home_pages).len;
    var open = ui.folder_editor.open;
    const window = components.modalWithClose(@src(), home_t.folder_editor_title, 500, &open);
    defer window.deinit();

    const can_save = ctx.allow_mutations and (ui.folder_editor.target != .custom or ui.folder_editor.customPath() != null);
    const footer_action = components.modalFormActions(@src(), .{
        .save_enabled = can_save,
    });

    const scroll = components.scrollBody(@src());
    defer scroll.deinit();

    _ = components.field(@src(), home_t.folder_label, &ui.folder_editor.label_buf, .{
        .tag = "folder-tile-label",
        .gap_after = theme.spacing.field_gap,
    });
    ui.folder_editor.label_len = std.mem.indexOfScalar(u8, &ui.folder_editor.label_buf, 0) orelse ui.folder_editor.label_buf.len;

    const target_labels = [_][]const u8{
        home_t.folder_target_launcher,
        home_t.folder_target_minecraft,
        home_t.folder_target_instance,
        home_t.folder_target_mods,
        home_t.folder_target_saves,
        home_t.folder_target_screenshots,
        home_t.folder_target_resourcepacks,
        home_t.folder_target_custom,
    };
    var target_idx: usize = @intFromEnum(ui.folder_editor.target);
    components.fieldLabel(@src(), home_t.folder_target);
    if (components.dropdown(@src(), home_t.folder_target, &target_labels, .{ .choice = &target_idx }, .{}, .{
        .tag = "folder-tile-target",
        .margin = .{ .h = theme.spacing.field_gap },
    })) {
        ui.folder_editor.target = @enumFromInt(target_idx);
    }

    const needs_instance = switch (ui.folder_editor.target) {
        .instance_dir, .instance_mods, .instance_saves, .instance_screenshots, .instance_resourcepacks => true,
        else => false,
    };
    if (needs_instance and doc.instances.len > 0) {
        const arena = dvui.currentWindow().arena();
        if (arena.alloc([]const u8, doc.instances.len + 1) catch null) |inst_labels| {
            inst_labels[0] = home_t.folder_instance_current;
            var inst_idx: usize = 0;
            for (doc.instances, 0..) |inst, i| {
                inst_labels[i + 1] = inst.name;
                if (ui.folder_editor.instanceId()) |cur_id| {
                    if (std.mem.eql(u8, cur_id, inst.id)) inst_idx = i + 1;
                }
            }
            components.fieldLabel(@src(), home_t.folder_instance_binding);
            if (components.dropdown(@src(), home_t.folder_instance_binding, inst_labels, .{ .choice = &inst_idx }, .{}, .{
                .tag = "folder-tile-instance",
                .margin = .{ .h = theme.spacing.field_gap },
            })) {
                @memset(&ui.folder_editor.instance_buf, 0);
                if (inst_idx == 0) {
                    ui.folder_editor.instance_len = 0;
                } else {
                    ui.folder_editor.instance_len = copyOpt(&ui.folder_editor.instance_buf, doc.instances[inst_idx - 1].id);
                }
            }
        }
    }

    if (ui.folder_editor.target == .custom) {
        _ = components.field(@src(), home_t.folder_custom_path, &ui.folder_editor.custom_path_buf, .{
            .tag = "folder-tile-custom-path",
            .gap_after = 8,
        });
        ui.folder_editor.custom_path_len = std.mem.indexOfScalar(u8, &ui.folder_editor.custom_path_buf, 0) orelse ui.folder_editor.custom_path_buf.len;

        if (components.button(@src(), home_t.folder_choose_dir, .{
            .enabled = ctx.allow_mutations and ctx.picker != null and ui.picker_ticket == null,
            .placement = .footer,
            .tag = "folder-tile-choose-dir",
            .min_width = 0,
        })) {
            if (ctx.picker) |picker| {
                if (picker.request(.{
                    .kind = .folder,
                    .title = home_t.folder_choose_dir,
                })) |ticket| {
                    ui.picker_ticket = ticket;
                    ui.picker_purpose = .folder_path;
                } else |_| {}
            }
        }
    }

    switch (footer_action) {
        .save => {
            discardPicker(ui, ctx);
            tiles_state.saveFolderShortcutTile(ctx.store, &ui.folder_editor);
            ui.folder_editor.open = false;
            const next_pages_len = home_tiles.resolve(ctx.store.snapshot().home_pages).len;
            if (next_pages_len > prev_pages_len) ui.goToPage(next_pages_len - 1, next_pages_len);
        },
        .cancel => {
            discardPicker(ui, ctx);
            ui.folder_editor.open = false;
        },
        .none => {
            if (!open) {
                discardPicker(ui, ctx);
                ui.folder_editor.open = false;
            }
        },
    }
}

pub fn drawScreenshotShowcaseEditorModal(ui: *Ui, ctx: Context) void {
    if (!ui.screenshot_editor.open) return;
    const home_t = i18n.t().home;
    const doc = ctx.store.snapshot();
    const prev_pages_len = home_tiles.resolve(doc.home_pages).len;
    var open = ui.screenshot_editor.open;
    const window = components.modalWithClose(@src(), home_t.screenshot_editor_title, 500, &open);
    defer window.deinit();

    // Auto-select first instance when switching to .instance if none chosen yet.
    if (ui.screenshot_editor.source == .instance and ui.screenshot_editor.instanceId() == null and doc.instances.len > 0) {
        ui.screenshot_editor.instance_len = copyOpt(&ui.screenshot_editor.instance_buf, doc.instances[0].id);
    }

    const can_save = ctx.allow_mutations and (ui.screenshot_editor.source == .recent or ui.screenshot_editor.instanceId() != null);
    const footer_action = components.modalFormActions(@src(), .{
        .save_enabled = can_save,
    });

    const scroll = components.scrollBody(@src());
    defer scroll.deinit();

    const source_labels = [_][]const u8{
        home_t.screenshot_source_recent,
        home_t.screenshot_source_instance,
    };
    var source_idx: usize = @intFromEnum(ui.screenshot_editor.source);
    components.fieldLabel(@src(), home_t.screenshot_source);
    if (components.dropdown(@src(), home_t.screenshot_source, &source_labels, .{ .choice = &source_idx }, .{}, .{
        .tag = "screenshot-tile-source",
        .margin = .{ .h = theme.spacing.field_gap },
    })) {
        ui.screenshot_editor.source = @enumFromInt(source_idx);
    }

    if (ui.screenshot_editor.source == .instance) {
        if (doc.instances.len > 0) {
            const arena = dvui.currentWindow().arena();
            if (arena.alloc([]const u8, doc.instances.len) catch null) |inst_labels| {
                var inst_idx: usize = 0;
                for (doc.instances, 0..) |inst, i| {
                    inst_labels[i] = inst.name;
                    if (ui.screenshot_editor.instanceId()) |cur_id| {
                        if (std.mem.eql(u8, cur_id, inst.id)) inst_idx = i;
                    }
                }
                components.fieldLabel(@src(), home_t.screenshot_instance);
                if (components.dropdown(@src(), home_t.screenshot_instance, inst_labels, .{ .choice = &inst_idx }, .{}, .{
                    .tag = "screenshot-tile-instance",
                    .margin = .{ .h = theme.spacing.field_gap },
                })) {
                    @memset(&ui.screenshot_editor.instance_buf, 0);
                    ui.screenshot_editor.instance_len = copyOpt(&ui.screenshot_editor.instance_buf, doc.instances[inst_idx].id);
                }
            }
        } else {
            dvui.labelNoFmt(@src(), i18n.t().screenshots.no_instances, .{}, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.muted },
                .margin = .{ .h = theme.spacing.field_gap },
                .background = false,
            });
        }
    }

    drawStepperRow(
        @src(),
        home_t.screenshot_count,
        &ui.screenshot_editor.max_count,
        home_tiles.min_screenshot_showcase_count,
        home_tiles.max_screenshot_showcase_count,
        1,
        "",
        ctx.allow_mutations,
        "screenshot-tile-count",
    );

    _ = components.toggle(@src(), &ui.screenshot_editor.autoplay, home_t.news_carousel_autoplay, .{
        .enabled = ctx.allow_mutations,
    });
    if (ui.screenshot_editor.autoplay) {
        drawStepperRow(
            @src(),
            home_t.news_carousel_interval,
            &ui.screenshot_editor.interval_s,
            home_tiles.min_screenshot_showcase_interval_s,
            home_tiles.max_screenshot_showcase_interval_s,
            1,
            "s",
            ctx.allow_mutations,
            "screenshot-tile-interval",
        );
    }

    const fit_labels = [_][]const u8{
        home_t.image_fit_cover,
        home_t.image_fit_contain,
    };
    var fit_idx: usize = @intFromEnum(ui.screenshot_editor.fit);
    components.fieldLabel(@src(), home_t.image_fit_label);
    if (components.dropdown(@src(), home_t.image_fit_label, &fit_labels, .{ .choice = &fit_idx }, .{}, .{
        .tag = "screenshot-tile-fit",
        .margin = .{ .h = theme.spacing.field_gap },
    })) {
        ui.screenshot_editor.fit = @enumFromInt(fit_idx);
    }

    _ = components.toggle(@src(), &ui.screenshot_editor.show_caption, home_t.screenshot_show_caption, .{
        .enabled = ctx.allow_mutations,
    });

    switch (footer_action) {
        .save => {
            tiles_state.saveScreenshotShowcaseTile(ctx.store, &ui.screenshot_editor);
            ui.screenshot_editor.open = false;
            const next_pages_len = home_tiles.resolve(ctx.store.snapshot().home_pages).len;
            if (next_pages_len > prev_pages_len) ui.goToPage(next_pages_len - 1, next_pages_len);
        },
        .cancel => ui.screenshot_editor.open = false,
        .none => {
            if (!open) ui.screenshot_editor.open = false;
        },
    }
}

const png_extensions: []const u8 = "png";

fn drawFilePickGroup(
    src: std.builtin.SourceLocation,
    ui: *Ui,
    ctx: Context,
    label: []const u8,
    choose_label: []const u8,
    clear_label: []const u8,
    current_path: ?[]const u8,
    purpose: tiles_state.PickerPurpose,
    extensions: []const u8,
    choose_tag: []const u8,
    clear_tag: []const u8,
    buf: []u8,
    len_ptr: *usize,
) void {
    const group = dvui.box(src, .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .padding = R.all(0),
        .margin = .{ .h = theme.spacing.field_gap },
        .background = false,
    });
    defer group.deinit();

    components.fieldLabel(@src(), label);
    const pick_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    {
        defer pick_row.deinit();
        if (components.button(@src(), choose_label, .{
            .enabled = ctx.allow_mutations and ctx.picker != null and ui.picker_ticket == null,
            .placement = .footer,
            .tag = choose_tag,
            .min_width = 0,
        })) {
            if (ctx.picker) |picker| {
                if (picker.request(.{
                    .kind = .file,
                    .title = choose_label,
                    .extensions = extensions,
                })) |ticket| {
                    ui.picker_ticket = ticket;
                    ui.picker_purpose = purpose;
                } else |_| {}
            }
        }
        if (current_path != null) {
            _ = dvui.spacer(@src(), .{ .min_size_content = .width(8) });
            if (components.button(@src(), clear_label, .{
                .enabled = ctx.allow_mutations,
                .placement = .footer,
                .tag = clear_tag,
                .min_width = 0,
            })) {
                @memset(buf, 0);
                len_ptr.* = 0;
            }
        }
    }
    if (current_path) |p| {
        dvui.labelNoFmt(@src(), p, .{ .ellipsize = true }, .{
            .font = theme.captionFont(),
            .color_text = .{ .color = theme.colors.muted },
            .expand = .horizontal,
            .margin = .{ .y = 4 },
            .background = false,
        });
    }
}

pub fn drawSkin3dTileEditorModal(ui: *Ui, ctx: Context) void {
    if (!ui.skin_3d_editor.open) return;
    const home_t = i18n.t().home;
    const doc = ctx.store.snapshot();
    const prev_pages_len = home_tiles.resolve(doc.home_pages).len;
    var open = ui.skin_3d_editor.open;
    const window = components.modalWithClose(@src(), home_t.skin_3d_editor_title, 520, &open);
    defer window.deinit();

    if (ui.skin_3d_editor.source == .account and ui.skin_3d_editor.accountId() == null and doc.accounts.len > 0) {
        ui.skin_3d_editor.account_len = copyOpt(&ui.skin_3d_editor.account_buf, doc.accounts[0].id);
    }

    const can_save = ctx.allow_mutations and switch (ui.skin_3d_editor.source) {
        .page_account => true,
        .account => ui.skin_3d_editor.accountId() != null,
        .custom_file => ui.skin_3d_editor.customSkinPath() != null,
    };
    const footer_action = components.modalFormActions(@src(), .{
        .save_enabled = can_save,
    });

    const scroll = components.scrollBody(@src());
    defer scroll.deinit();

    // 1. Skin source
    const source_labels = [_][]const u8{
        home_t.skin_3d_source_page_account,
        home_t.skin_3d_source_account,
        home_t.skin_3d_source_custom_file,
    };
    var source_idx: usize = @intFromEnum(ui.skin_3d_editor.source);
    components.fieldLabel(@src(), home_t.skin_3d_source);
    if (components.dropdown(@src(), home_t.skin_3d_source, &source_labels, .{ .choice = &source_idx }, .{}, .{
        .tag = "skin3d-tile-source",
        .margin = .{ .h = theme.spacing.field_gap },
    })) {
        ui.skin_3d_editor.source = @enumFromInt(source_idx);
    }

    switch (ui.skin_3d_editor.source) {
        .page_account => {},
        .account => {
            if (doc.accounts.len > 0) {
                const arena = dvui.currentWindow().arena();
                if (arena.alloc([]const u8, doc.accounts.len) catch null) |acc_labels| {
                    var acc_idx: usize = 0;
                    for (doc.accounts, 0..) |acc, i| {
                        acc_labels[i] = acc.name;
                        if (ui.skin_3d_editor.accountId()) |cur_id| {
                            if (std.mem.eql(u8, cur_id, acc.id)) acc_idx = i;
                        }
                    }
                    components.fieldLabel(@src(), home_t.skin_3d_account);
                    if (components.dropdown(@src(), home_t.skin_3d_account, acc_labels, .{ .choice = &acc_idx }, .{}, .{
                        .tag = "skin3d-tile-account",
                        .margin = .{ .h = theme.spacing.field_gap },
                    })) {
                        @memset(&ui.skin_3d_editor.account_buf, 0);
                        ui.skin_3d_editor.account_len = copyOpt(&ui.skin_3d_editor.account_buf, doc.accounts[acc_idx].id);
                    }
                }
            } else {
                dvui.labelNoFmt(@src(), home_t.skin_3d_no_accounts, .{}, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = theme.colors.muted },
                    .margin = .{ .h = theme.spacing.field_gap },
                    .background = false,
                });
            }
        },
        .custom_file => {
            drawFilePickGroup(
                @src(),
                ui,
                ctx,
                home_t.skin_3d_custom_skin_file,
                home_t.skin_3d_choose_skin_file,
                home_t.image_clear_file,
                ui.skin_3d_editor.customSkinPath(),
                .skin_3d_skin_file,
                png_extensions,
                "skin3d-choose-skin",
                "skin3d-clear-skin",
                &ui.skin_3d_editor.custom_skin_buf,
                &ui.skin_3d_editor.custom_skin_len,
            );
            const model_labels = [_][]const u8{
                home_t.skin_3d_model_classic,
                home_t.skin_3d_model_slim,
            };
            var model_idx: usize = @intFromEnum(ui.skin_3d_editor.custom_model);
            components.fieldLabel(@src(), home_t.skin_3d_model);
            if (components.dropdown(@src(), home_t.skin_3d_model, &model_labels, .{ .choice = &model_idx }, .{}, .{
                .tag = "skin3d-tile-model",
                .margin = .{ .h = theme.spacing.field_gap },
            })) {
                ui.skin_3d_editor.custom_model = @enumFromInt(model_idx);
            }
        },
    }

    // 2. Cape
    _ = components.toggle(@src(), &ui.skin_3d_editor.show_cape, home_t.skin_3d_show_cape, .{
        .enabled = ctx.allow_mutations,
    });
    if (ui.skin_3d_editor.show_cape) {
        drawFilePickGroup(
            @src(),
            ui,
            ctx,
            home_t.skin_3d_custom_cape_file,
            home_t.skin_3d_choose_cape_file,
            home_t.image_clear_file,
            ui.skin_3d_editor.customCapePath(),
            .skin_3d_cape_file,
            png_extensions,
            "skin3d-choose-cape",
            "skin3d-clear-cape",
            &ui.skin_3d_editor.custom_cape_buf,
            &ui.skin_3d_editor.custom_cape_len,
        );
    }

    // 3. Animation & Auto-reset
    const anim_labels = [_][]const u8{
        home_t.skin_3d_anim_none,
        home_t.skin_3d_anim_idle,
        home_t.skin_3d_anim_walk,
        home_t.skin_3d_anim_wave,
    };
    var anim_idx: usize = @intFromEnum(ui.skin_3d_editor.animation);
    components.fieldLabel(@src(), home_t.skin_3d_animation);
    if (components.dropdown(@src(), home_t.skin_3d_animation, &anim_labels, .{ .choice = &anim_idx }, .{}, .{
        .tag = "skin3d-tile-anim",
        .margin = .{ .h = theme.spacing.field_gap },
    })) {
        ui.skin_3d_editor.animation = @enumFromInt(anim_idx);
    }

    _ = components.toggle(@src(), &ui.skin_3d_editor.auto_reset, home_t.skin_3d_auto_reset, .{
        .enabled = ctx.allow_mutations,
    });
    _ = components.toggle(@src(), &ui.skin_3d_editor.follow_mouse, home_t.skin_3d_follow_mouse, .{
        .enabled = ctx.allow_mutations,
    });

    // 4. Background
    const bg_labels = [_][]const u8{
        home_t.skin_3d_bg_panel,
        home_t.skin_3d_bg_transparent,
        home_t.skin_3d_bg_solid,
        home_t.skin_3d_bg_image,
    };
    var bg_idx: usize = @intFromEnum(ui.skin_3d_editor.background);
    components.fieldLabel(@src(), home_t.skin_3d_background);
    if (components.dropdown(@src(), home_t.skin_3d_background, &bg_labels, .{ .choice = &bg_idx }, .{}, .{
        .tag = "skin3d-tile-bg",
        .margin = .{ .h = theme.spacing.field_gap },
    })) {
        ui.skin_3d_editor.background = @enumFromInt(bg_idx);
    }

    switch (ui.skin_3d_editor.background) {
        .panel, .transparent => {},
        .solid => {
            _ = components.field(@src(), home_t.skin_3d_bg_color, &ui.skin_3d_editor.bg_color_buf, .{
                .tag = "skin3d-bg-color",
                .gap_after = theme.spacing.field_gap,
            });
            ui.skin_3d_editor.bg_color_len = std.mem.indexOfScalar(u8, &ui.skin_3d_editor.bg_color_buf, 0) orelse ui.skin_3d_editor.bg_color_buf.len;
        },
        .image => {
            drawFilePickGroup(
                @src(),
                ui,
                ctx,
                home_t.skin_3d_bg_image_file,
                home_t.skin_3d_choose_bg_image,
                home_t.image_clear_file,
                ui.skin_3d_editor.bgImagePath(),
                .skin_3d_bg_image,
                media.image_extensions,
                "skin3d-choose-bg-img",
                "skin3d-clear-bg-img",
                &ui.skin_3d_editor.bg_image_buf,
                &ui.skin_3d_editor.bg_image_len,
            );
            const fit_labels = [_][]const u8{
                home_t.image_fit_cover,
                home_t.image_fit_contain,
            };
            var fit_idx: usize = @intFromEnum(ui.skin_3d_editor.bg_image_fit);
            components.fieldLabel(@src(), home_t.image_fit_label);
            if (components.dropdown(@src(), home_t.image_fit_label, &fit_labels, .{ .choice = &fit_idx }, .{}, .{
                .tag = "skin3d-bg-fit",
                .margin = .{ .h = theme.spacing.field_gap },
            })) {
                ui.skin_3d_editor.bg_image_fit = @enumFromInt(fit_idx);
            }
        },
    }

    switch (footer_action) {
        .save => {
            discardPicker(ui, ctx);
            tiles_state.saveSkin3dTile(ctx.store, &ui.skin_3d_editor);
            ui.skin_3d_editor.open = false;
            const next_pages_len = home_tiles.resolve(ctx.store.snapshot().home_pages).len;
            if (next_pages_len > prev_pages_len) ui.goToPage(next_pages_len - 1, next_pages_len);
        },
        .cancel => {
            discardPicker(ui, ctx);
            ui.skin_3d_editor.open = false;
        },
        .none => {
            if (!open) {
                discardPicker(ui, ctx);
                ui.skin_3d_editor.open = false;
            }
        },
    }
}

pub fn drawSelectAccountTileEditorModal(ui: *Ui, ctx: Context) void {
    if (!ui.account_tile_editor.open) return;
    const home_t = i18n.t().home;
    var open = ui.account_tile_editor.open;
    const window = components.modalWithClose(@src(), home_t.account_tile_editor_title, 440, &open);
    defer window.deinit();

    const footer_action = components.modalFormActions(@src(), .{
        .save_enabled = ctx.allow_mutations,
    });

    const scroll = components.scrollBody(@src());
    defer scroll.deinit();

    _ = components.toggle(@src(), &ui.account_tile_editor.show_avatar, home_t.account_tile_show_avatar, .{
        .enabled = ctx.allow_mutations,
    });
    _ = components.toggle(@src(), &ui.account_tile_editor.show_account_type, home_t.account_tile_show_type, .{
        .enabled = ctx.allow_mutations,
    });
    _ = components.toggle(@src(), &ui.account_tile_editor.show_background, home_t.tile_show_background, .{
        .enabled = ctx.allow_mutations,
    });

    const align_labels = [_][]const u8{
        home_t.text_align_left,
        home_t.text_align_center,
        home_t.text_align_right,
    };
    var align_idx: usize = @intFromEnum(ui.account_tile_editor.align_x);
    components.fieldLabel(@src(), home_t.account_tile_align);
    if (components.dropdown(@src(), home_t.account_tile_align, &align_labels, .{ .choice = &align_idx }, .{}, .{
        .tag = "account-tile-align",
        .margin = .{ .h = theme.spacing.field_gap },
    })) {
        ui.account_tile_editor.align_x = @enumFromInt(align_idx);
    }

    switch (footer_action) {
        .save => {
            tiles_state.saveSelectAccountTile(ctx.store, &ui.account_tile_editor);
            ui.account_tile_editor.open = false;
        },
        .cancel => ui.account_tile_editor.open = false,
        .none => {
            if (!open) ui.account_tile_editor.open = false;
        },
    }
}

pub fn drawSelectGameTileEditorModal(ui: *Ui, ctx: Context) void {
    if (!ui.game_tile_editor.open) return;
    const home_t = i18n.t().home;
    var open = ui.game_tile_editor.open;
    const window = components.modalWithClose(@src(), home_t.game_tile_editor_title, 440, &open);
    defer window.deinit();

    const footer_action = components.modalFormActions(@src(), .{
        .save_enabled = ctx.allow_mutations,
    });

    const scroll = components.scrollBody(@src());
    defer scroll.deinit();

    _ = components.toggle(@src(), &ui.game_tile_editor.show_world_picker, home_t.game_tile_show_world_picker, .{
        .enabled = ctx.allow_mutations,
    });

    switch (footer_action) {
        .save => {
            tiles_state.saveSelectGameTile(ctx.store, &ui.game_tile_editor);
            ui.game_tile_editor.open = false;
        },
        .cancel => ui.game_tile_editor.open = false,
        .none => {
            if (!open) ui.game_tile_editor.open = false;
        },
    }
}
