//! Dedicated "游戏设置" page for managing multiple Minecraft options.txt presets.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const config = @import("../core/config.zig");
const instances = @import("../core/instances.zig");
const game_options = @import("../core/game_options.zig");
const game_presets = @import("../core/game_presets.zig");
const worlds_manager = @import("../application/worlds_manager.zig");
const components = @import("components.zig");
const theme = @import("theme.zig");
const toast = @import("toast.zig");
const i18n = @import("i18n.zig");

const Allocator = std.mem.Allocator;
const R = dvui.Rect;
const fmt = components.fmt;

pub const ModalKind = enum {
    none,
    create,
    rename,
    delete,
    import_instance,
    apply_instance,
};

const PendingAction = union(enum) {
    create,
    rename,
    delete,
    import_instance: usize,
    apply_instance: usize,
    open_editor,
    reload,
};

pub const Ui = struct {
    allocator: Allocator,
    selected_id: ?[]u8 = null,
    loaded_id: ?[]u8 = null,
    raw_content: ?[]u8 = null,
    managed: game_options.ManagedOptions = .{},
    lang_buf: [32]u8 = @splat(0),
    extra_count: usize = 0,
    dirty_save: bool = false,
    return_refresh_after_ns: ?i128 = null,
    modal: ModalKind = .none,
    modal_open: bool = true,
    name_buf: [96]u8 = @splat(0),
    instance_choice: usize = 0,
    pending_action: ?PendingAction = null,
    failure: ?anyerror = null,
    alerted_failure: ?anyerror = null,

    pub fn init(a: Allocator) Ui {
        return .{ .allocator = a };
    }

    pub fn deinit(self: *Ui) void {
        if (self.selected_id) |id| self.allocator.free(id);
        if (self.loaded_id) |id| self.allocator.free(id);
        if (self.raw_content) |bytes| self.allocator.free(bytes);
        self.* = undefined;
    }

    fn selectPreset(self: *Ui, id: ?[]const u8) void {
        if (self.selected_id) |old| self.allocator.free(old);
        self.selected_id = if (id) |val| self.allocator.dupe(u8, val) catch null else null;
        self.invalidateLoaded();
    }

    fn invalidateLoaded(self: *Ui) void {
        if (self.loaded_id) |old| self.allocator.free(old);
        self.loaded_id = null;
        if (self.raw_content) |old| self.allocator.free(old);
        self.raw_content = null;
        self.dirty_save = false;
    }

    fn ensureLoaded(self: *Ui, store: *const game_presets.Store) void {
        const id = self.selected_id orelse return;
        if (store.find(id) == null) {
            self.selectPreset(null);
            return;
        }
        if (self.loaded_id) |loaded| {
            if (std.mem.eql(u8, loaded, id) and self.raw_content != null) return;
        }
        const bytes = store.readContent(self.allocator, id) catch |err| {
            self.failure = err;
            return;
        };
        if (self.raw_content) |old| self.allocator.free(old);
        self.raw_content = bytes;
        if (self.loaded_id) |old| self.allocator.free(old);
        self.loaded_id = self.allocator.dupe(u8, id) catch null;
        self.managed = game_options.parse(bytes);
        copyZ(&self.lang_buf, self.managed.lang());
        self.extra_count = game_options.countExtraEntries(bytes);
        self.dirty_save = false;
    }

    fn openModal(self: *Ui, kind: ModalKind, initial_name: []const u8) void {
        self.modal = kind;
        self.modal_open = true;
        self.failure = null;
        copyZ(&self.name_buf, initial_name);
        self.instance_choice = 0;
    }

    fn closeModal(self: *Ui) void {
        self.modal = .none;
        self.modal_open = false;
    }
};

fn copyZ(dst: []u8, value: []const u8) void {
    @memset(dst, 0);
    const n = @min(value.len, if (dst.len > 0) dst.len - 1 else 0);
    if (n > 0) @memcpy(dst[0..n], value[0..n]);
}

fn failureText(err: anyerror) []const u8 {
    return switch (err) {
        error.EmptyPresetName => i18n.t().game_options.err_empty_name,
        error.PresetNameTooLong => i18n.t().game_options.err_name_too_long,
        error.DuplicatePresetName => i18n.t().game_options.err_duplicate_name,
        error.PresetNotFound => i18n.t().game_options.err_not_found,
        error.TooManyPresets => i18n.t().game_options.err_too_many,
        error.SourceOptionsNotFound => i18n.t().game_options.err_source_not_found,
        else => @errorName(err),
    };
}

fn panelTitle(src: std.builtin.SourceLocation, title: []const u8) void {
    dvui.labelNoFmt(src, title, .{}, .{
        .expand = .horizontal,
        .max_size_content = .width(0),
        .font = theme.headingFont(),
        .color_text = .{ .color = theme.colors.muted },
        .background = false,
        .padding = R.all(0),
        .margin = .{ .h = theme.spacing.card_gap },
    });
}

fn drawToggleRow(src: std.builtin.SourceLocation, value: *bool, name: []const u8, enabled: bool, is_last: bool) bool {
    const row = dvui.box(src, .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .padding = R.all(0),
        .margin = .{ .h = if (is_last) 0 else theme.spacing.card_gap },
        .background = false,
    });
    defer row.deinit();
    dvui.labelNoFmt(@src(), name, .{}, .{
        .gravity_y = 0.5,
        .padding = R.all(0),
        .margin = R.all(0),
        .color_text = if (enabled) null else .{ .color = theme.colors.muted },
    });
    var control: dvui.ButtonWidget = undefined;
    control.init(@src(), .{ .grayed = !enabled, .draw_focus = enabled }, .{
        .label = .{ .text = name },
        .role = .ak_switch,
        .gravity_x = 1,
        .min_size_content = .{ .w = theme.sizing.switch_width, .h = theme.sizing.switch_height },
        .max_size_content = .{ .w = theme.sizing.switch_width, .h = theme.sizing.switch_height },
        .padding = R.all(0),
        .corners = .all(theme.sizing.switch_height / 2),
        .border = R.all(0),
        .color_fill = .{ .color = if (value.*) theme.colors.accent else theme.colors.muted },
        .tab_index = if (enabled) null else 0,
    });
    defer control.deinit();
    components.buttonState(&control, enabled, false);
    const changed = enabled and control.clicked();
    if (changed) value.* = !value.*;
    if (control.data().accesskit_node()) |node| dvui.AccessKit.nodeSetToggled(node, if (value.*) .ak_true else .ak_false);
    const knob = theme.surface.box(@src(), .{}, .{
        .rect = .{
            .x = if (value.*) theme.sizing.switch_width - theme.sizing.switch_inset - theme.sizing.switch_knob else theme.sizing.switch_inset,
            .y = theme.sizing.switch_inset,
            .w = theme.sizing.switch_knob,
            .h = theme.sizing.switch_knob,
        },
        .padding = R.all(0),
        .margin = R.all(0),
        .background = true,
        .border = R.all(0),
        .corners = .all(theme.sizing.switch_knob / 2),
        .color_fill = .{ .color = theme.colors.foreground },
    });
    knob.deinit();
    return changed;
}

pub fn drawSidebar(ui: *Ui, store: *game_presets.Store, enabled: bool) void {
    const presets = store.presets();
    if (ui.selected_id) |id| {
        if (store.find(id) == null) ui.selectPreset(if (presets.len > 0) presets[0].id else null);
    } else if (presets.len > 0) {
        ui.selectPreset(presets[0].id);
    }

    if (components.sidebarAction(@src(), "game-options-create", i18n.t().game_options.create_preset, .{
        .icon = dvui.entypo.plus,
        .enabled = enabled,
    })) {
        ui.openModal(.create, "");
    }

    const scroll = components.scrollBody(@src());
    defer scroll.deinit();
    if (presets.len == 0) {
        components.emptyState(@src(), i18n.t().game_options.empty_sidebar);
        return;
    }
    for (presets) |preset| {
        const selected = if (ui.selected_id) |id| std.mem.eql(u8, id, preset.id) else false;
        if (components.sidebarItem(@src(), preset.id, preset.name, .{
            .selected = selected,
            .enabled = enabled,
        }) and !selected) {
            ui.selectPreset(preset.id);
        }
    }
}

pub fn drawPage(ui: *Ui, doc: *const config.Document, store: *game_presets.Store, enabled: bool) void {
    if (ui.return_refresh_after_ns) |after_ns| {
        if (dvui.frameTimeNS() >= after_ns and ui.modal == .none) {
            for (dvui.events()) |event| {
                if (event.evt == .mouse and (event.evt.mouse.action == .press or event.evt.mouse.action == .focus)) {
                    ui.return_refresh_after_ns = null;
                    ui.pending_action = .reload;
                    break;
                }
            }
        }
    }

    ui.ensureLoaded(store);

    const root = dvui.box(@src(), .{}, .{ .tag = "game-options-page", .expand = .both, .padding = R.all(0), .margin = R.all(0), .background = false });
    defer root.deinit();

    if (components.shouldAlert(ui.failure, &ui.alerted_failure)) |err| components.alert(@src(), i18n.t().game_options.op_failed_title, failureText(err));

    const selected = if (ui.selected_id) |id| store.find(id) else null;
    const preset = selected orelse {
        components.title(@src(), i18n.t().game_options.title);
        _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.page_title_gap) });
        components.emptyState(@src(), i18n.t().game_options.empty_body);
        return;
    };

    const bounds = root.data().contentRect();
    const footer_height = theme.sizing.control_height;
    const body_height = @max(0, bounds.h - footer_height - theme.spacing.footer_gap);

    // Pinned bottom action bar: 从实例导入 / 应用到实例
    {
        const footer = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .tag = "game-options-footer",
            .rect = .{ .x = 0, .y = @max(0, bounds.h - footer_height), .w = bounds.w, .h = footer_height },
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer footer.deinit();
        const has_instances = doc.instances.len > 0;
        if (components.button(@src(), i18n.t().game_options.import_from_instance, .{
            .enabled = enabled and has_instances,
            .placement = .footer,
            .standalone = true,
            .tag = "game-options-import",
        })) {
            ui.openModal(.import_instance, "");
        }
        _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
        if (components.button(@src(), i18n.t().game_options.apply_to_instance, .{
            .enabled = enabled and has_instances,
            .primary = true,
            .placement = .footer,
            .standalone = true,
            .tag = "game-options-apply",
        })) {
            ui.openModal(.apply_instance, "");
        }
        if (!has_instances) {
            _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.card_gap) });
            const hint_box = dvui.box(@src(), .{}, .{ .gravity_y = 0.5, .padding = R.all(0), .margin = R.all(0), .background = false });
            defer hint_box.deinit();
            components.hint(@src(), i18n.t().game_options.no_instances_hint);
        }
    }

    // Main content above footer
    const body = dvui.box(@src(), .{}, .{
        .rect = .{ .x = 0, .y = 0, .w = bounds.w, .h = body_height },
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer body.deinit();

    // Header: preset title + rename + delete
    {
        const header = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .min_size_content = .{ .h = theme.sizing.control_height },
            .padding = R.all(0),
            .margin = .{ .h = theme.spacing.page_title_gap },
            .background = false,
        });
        defer header.deinit();
        {
            const title_box = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .background = false });
            defer title_box.deinit();
            components.title(@src(), preset.name);
        }
        if (components.button(@src(), i18n.t().game_options.rename, .{ .enabled = enabled, .placement = .footer, .standalone = true, .tag = "game-options-rename" })) {
            ui.openModal(.rename, preset.name);
        }
        _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
        if (components.button(@src(), i18n.t().common.delete, .{ .enabled = enabled, .destructive = true, .placement = .footer, .standalone = true, .tag = "game-options-delete" })) {
            ui.openModal(.delete, preset.name);
        }
    }

    const scroll = components.scrollBody(@src());
    defer scroll.deinit();

    // 1. 语言与字体
    {
        const panel = components.formPanel(@src(), .{ .tag = "game-options-lang" });
        defer panel.deinit();
        panelTitle(@src(), i18n.t().game_options.section_language);
        components.fieldLabel(@src(), i18n.t().game_options.language_code);
        if (components.entry(@src(), i18n.t().game_options.language_code, &ui.lang_buf, .{
            .enabled = enabled,
            .gap_after = theme.spacing.card_gap,
            .tag = "game-options-lang-code",
        })) {
            const code = std.mem.trim(u8, std.mem.sliceTo(&ui.lang_buf, 0), " \t\r\n");
            if (code.len > 0) {
                ui.managed.setLang(code);
                ui.dirty_save = true;
            }
        }
        if (drawToggleRow(@src(), &ui.managed.force_unicode_font, i18n.t().game_options.force_unicode, enabled, true)) ui.dirty_save = true;
    }

    // 2. 操作与鼠标
    {
        const panel = components.formPanel(@src(), .{ .tag = "game-options-controls" });
        defer panel.deinit();
        panelTitle(@src(), i18n.t().game_options.section_controls);
        var sens_pct = ui.managed.sensitivityPercent();
        if (drawIntSlider(@src(), i18n.t().game_options.mouse_sensitivity, fmt("{d}%", .{sens_pct}), &sens_pct, 0, 200, enabled)) {
            ui.managed.setSensitivityPercent(sens_pct);
            ui.dirty_save = true;
        }
        if (drawToggleRow(@src(), &ui.managed.raw_mouse_input, i18n.t().game_options.raw_mouse_input, enabled, false)) ui.dirty_save = true;
        if (drawToggleRow(@src(), &ui.managed.invert_y_mouse, i18n.t().game_options.invert_y, enabled, false)) ui.dirty_save = true;
        if (drawToggleRow(@src(), &ui.managed.auto_jump, i18n.t().game_options.auto_jump, enabled, true)) ui.dirty_save = true;
    }

    // 3. 视角与画面
    {
        const panel = components.formPanel(@src(), .{ .tag = "game-options-video" });
        defer panel.deinit();
        panelTitle(@src(), i18n.t().game_options.section_video);
        var fov_deg = ui.managed.fovDegrees();
        if (drawIntSlider(@src(), i18n.t().game_options.fov, fmt("{d}°", .{fov_deg}), &fov_deg, 30, 110, enabled)) {
            ui.managed.setFovDegrees(fov_deg);
            ui.dirty_save = true;
        }
        if (drawIntSlider(@src(), i18n.t().game_options.render_distance, i18n.fmt(i18n.t().game_options.chunks_fmt, .{ .count = ui.managed.render_distance }), &ui.managed.render_distance, 2, 32, enabled)) {
            ui.dirty_save = true;
        }
        const fps_text = if (ui.managed.max_fps >= 260) i18n.t().game_options.fps_unlimited else fmt("{d} FPS", .{ui.managed.max_fps});
        if (drawIntSlider(@src(), i18n.t().game_options.max_fps, fps_text, &ui.managed.max_fps, 10, 260, enabled)) {
            ui.dirty_save = true;
        }
        const gui_scale_labels = [_][]const u8{ i18n.t().game_options.gui_scale_auto, "1", "2", "3", "4" };
        components.fieldLabel(@src(), i18n.t().game_options.gui_scale);
        var gui_choice: usize = @min(ui.managed.gui_scale, gui_scale_labels.len - 1);
        const gui_before = gui_choice;
        if (enabled) {
            if (components.dropdown(@src(), i18n.t().game_options.gui_scale, &gui_scale_labels, .{ .choice = &gui_choice }, .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .margin = .{ .h = theme.spacing.card_gap } }) and gui_choice != gui_before) {
                ui.managed.gui_scale = @intCast(gui_choice);
                ui.dirty_save = true;
            }
        } else {
            _ = components.disabledDropdown(@src(), gui_scale_labels[gui_choice], .{ .expand = .horizontal, .max_size_content = .width(0), .margin = .{ .h = theme.spacing.card_gap } });
        }
        if (drawToggleRow(@src(), &ui.managed.fullscreen, i18n.t().game_options.fullscreen, enabled, false)) ui.dirty_save = true;
        if (drawToggleRow(@src(), &ui.managed.enable_vsync, i18n.t().game_options.vsync, enabled, true)) ui.dirty_save = true;
    }

    // 4. 声音与体验
    {
        const panel = components.formPanel(@src(), .{ .tag = "game-options-audio" });
        defer panel.deinit();
        panelTitle(@src(), i18n.t().game_options.section_audio);
        if (drawPercentSlider(@src(), i18n.t().game_options.master_volume, &ui.managed.master_volume, enabled)) ui.dirty_save = true;
        if (drawToggleRow(@src(), &ui.managed.skip_tutorial, i18n.t().game_options.skip_tutorial, enabled, true)) ui.dirty_save = true;
    }

    // 5. 无障碍辅助功能
    {
        const panel = components.formPanel(@src(), .{ .tag = "game-options-accessibility" });
        defer panel.deinit();
        panelTitle(@src(), i18n.t().game_options.section_accessibility);
        if (drawToggleRow(@src(), &ui.managed.show_subtitles, i18n.t().game_options.show_subtitles, enabled, false)) ui.dirty_save = true;
        const g_nar = i18n.t().game_options;
        const narrator_labels = [_][]const u8{ g_nar.narrator_off, g_nar.narrator_all, g_nar.narrator_chat, g_nar.narrator_system };
        components.fieldLabel(@src(), g_nar.narrator);
        var nar_choice: usize = @min(ui.managed.narrator, narrator_labels.len - 1);
        const nar_before = nar_choice;
        if (enabled) {
            if (components.dropdown(@src(), g_nar.narrator, &narrator_labels, .{ .choice = &nar_choice }, .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .margin = .{ .h = theme.spacing.card_gap } }) and nar_choice != nar_before) {
                ui.managed.narrator = @intCast(nar_choice);
                ui.dirty_save = true;
            }
        } else {
            _ = components.disabledDropdown(@src(), narrator_labels[nar_choice], .{ .expand = .horizontal, .max_size_content = .width(0), .margin = .{ .h = theme.spacing.card_gap } });
        }
        if (drawToggleRow(@src(), &ui.managed.high_contrast, i18n.t().game_options.high_contrast, enabled, false)) ui.dirty_save = true;
        if (drawToggleRow(@src(), &ui.managed.monochrome_logo, i18n.t().game_options.monochrome_logo, enabled, false)) ui.dirty_save = true;
        if (drawToggleRow(@src(), &ui.managed.toggle_crouch, i18n.t().game_options.toggle_crouch, enabled, false)) ui.dirty_save = true;
        if (drawToggleRow(@src(), &ui.managed.toggle_sprint, i18n.t().game_options.toggle_sprint, enabled, false)) ui.dirty_save = true;
        if (drawPercentSlider(@src(), i18n.t().game_options.fov_effects, &ui.managed.fov_effect_scale, enabled)) ui.dirty_save = true;
        if (drawPercentSliderLast(@src(), i18n.t().game_options.distortion_effects, &ui.managed.screen_effect_scale, enabled)) ui.dirty_save = true;
    }

    // 6. 其他配置 & 在编辑器中打开
    {
        const panel = components.formPanel(@src(), .{ .tag = "game-options-extra", .options = .{ .margin = R.all(0) } });
        defer panel.deinit();
        const inline_actions = panel.data().contentRect().w >= 480;
        if (inline_actions) {
            const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer row.deinit();
            {
                const actions = dvui.box(@src(), .{ .dir = .horizontal }, .{
                    .gravity_x = 1,
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = .{ .x = theme.spacing.card_gap },
                    .background = false,
                });
                defer actions.deinit();
                if (components.button(@src(), i18n.t().game_options.open_in_editor, .{ .enabled = enabled, .placement = .footer, .tag = "game-options-open-editor" })) {
                    ui.pending_action = .open_editor;
                }
                _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
                if (components.button(@src(), i18n.t().game_options.reload, .{ .enabled = enabled, .placement = .footer, .tag = "game-options-reload" })) {
                    ui.pending_action = .reload;
                }
            }
            {
                const info = dvui.box(@src(), .{}, .{
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
                defer info.deinit();
                dvui.labelNoFmt(@src(), i18n.t().game_options.section_other, .{}, .{
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .font = theme.headingFont(),
                    .color_text = .{ .color = theme.colors.muted },
                    .background = false,
                    .padding = R.all(0),
                    .margin = .{ .h = theme.spacing.row_gap },
                });
                components.text(@src(), i18n.fmt(i18n.t().game_options.extra_count_fmt, .{ .count = ui.extra_count }), theme.colors.muted);
            }
        } else {
            panelTitle(@src(), i18n.t().game_options.section_other);
            components.text(@src(), i18n.fmt(i18n.t().game_options.extra_count_fmt, .{ .count = ui.extra_count }), theme.colors.muted);
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.card_gap) });
            const actions = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = R.all(0), .margin = R.all(0), .background = false });
            defer actions.deinit();
            _ = dvui.spacer(@src(), .{ .expand = .horizontal });
            if (components.button(@src(), i18n.t().game_options.open_in_editor, .{ .enabled = enabled, .placement = .footer, .tag = "game-options-open-editor" })) {
                ui.pending_action = .open_editor;
            }
            _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
            if (components.button(@src(), i18n.t().game_options.reload, .{ .enabled = enabled, .placement = .footer, .tag = "game-options-reload" })) {
                ui.pending_action = .reload;
            }
        }
    }
}

fn drawIntSlider(src: std.builtin.SourceLocation, name: []const u8, display: []const u8, value: *u16, min: u16, max: u16, enabled: bool) bool {
    components.fieldLabel(src, fmt("{s} · {s}", .{ name, display }));
    const clamped = std.math.clamp(value.*, min, max);
    var fraction: f32 = @as(f32, @floatFromInt(clamped - min)) / @as(f32, @floatFromInt(max - min));
    if (enabled and dvui.slider(src, .{ .fraction = &fraction }, .{
        .id_extra = 1,
        .label = .{ .text = name },
        .expand = .horizontal,
        .min_size_content = .height(16),
        .padding = .{ .y = 2, .h = 2 },
        .margin = .{ .h = theme.spacing.card_gap },
    })) {
        const next = min + @as(u16, @intFromFloat(@round(fraction * @as(f32, @floatFromInt(max - min)))));
        if (next != value.*) {
            value.* = next;
            return true;
        }
    } else if (!enabled) {
        _ = dvui.spacer(src, .{ .min_size_content = .height(theme.spacing.card_gap) });
    }
    return false;
}

fn drawPercentSlider(src: std.builtin.SourceLocation, name: []const u8, value: *f32, enabled: bool) bool {
    return drawPercentSliderWithMargin(src, name, value, enabled, theme.spacing.card_gap);
}

fn drawPercentSliderLast(src: std.builtin.SourceLocation, name: []const u8, value: *f32, enabled: bool) bool {
    return drawPercentSliderWithMargin(src, name, value, enabled, 0);
}

fn drawPercentSliderWithMargin(src: std.builtin.SourceLocation, name: []const u8, value: *f32, enabled: bool, bottom_margin: f32) bool {
    const pct: u16 = @intFromFloat(@round(std.math.clamp(value.*, 0.0, 1.0) * 100.0));
    components.fieldLabel(src, fmt("{s} · {d}%", .{ name, pct }));
    var fraction = std.math.clamp(value.*, 0.0, 1.0);
    if (enabled and dvui.slider(src, .{ .fraction = &fraction }, .{
        .id_extra = 1,
        .label = .{ .text = name },
        .expand = .horizontal,
        .min_size_content = .height(16),
        .padding = .{ .y = 2, .h = 2 },
        .margin = .{ .h = bottom_margin },
    })) {
        const snapped = @round(fraction * 100.0) / 100.0;
        if (@abs(snapped - value.*) > 0.001) {
            value.* = snapped;
            return true;
        }
    } else if (!enabled and bottom_margin > 0) {
        _ = dvui.spacer(src, .{ .min_size_content = .height(bottom_margin) });
    }
    return false;
}

pub fn drawModal(ui: *Ui, doc: *const config.Document, store: *const game_presets.Store) void {
    if (ui.modal == .none) return;
    const modal_title: []const u8 = switch (ui.modal) {
        .none => return,
        .create => i18n.t().game_options.modal_create_title,
        .rename => i18n.t().game_options.modal_rename_title,
        .delete => i18n.t().game_options.modal_delete_title,
        .import_instance => i18n.t().game_options.modal_import_title,
        .apply_instance => i18n.t().game_options.modal_apply_title,
    };
    const save_label: []const u8 = switch (ui.modal) {
        .none => return,
        .create => i18n.t().game_options.action_create,
        .rename => i18n.t().common.save,
        .delete => i18n.t().common.delete,
        .import_instance => i18n.t().game_options.action_import,
        .apply_instance => i18n.t().game_options.action_apply,
    };
    const height: f32 = switch (ui.modal) {
        .create, .rename => 260,
        .delete => 220,
        .import_instance, .apply_instance => 280,
        .none => 260,
    };
    const name_trimmed = std.mem.trim(u8, std.mem.sliceTo(&ui.name_buf, 0), " \t\r\n");
    const save_enabled = switch (ui.modal) {
        .create, .rename => name_trimmed.len > 0,
        .delete => ui.selected_id != null,
        .import_instance, .apply_instance => ui.selected_id != null and doc.instances.len > 0,
        .none => false,
    };

    const win = components.modalWithClose(@src(), modal_title, height, &ui.modal_open);
    defer win.deinit();
    if (!ui.modal_open) {
        ui.closeModal();
        return;
    }

    var save_clicked = false;
    var cancel_clicked = false;
    if (ui.modal == .delete) {
        const actions = components.modalActions(@src(), 2);
        cancel_clicked = actions.action(@src(), 0, i18n.t().common.cancel, .{});
        save_clicked = actions.action(@src(), 1, save_label, .{ .enabled = save_enabled, .destructive = true });
        actions.deinit();
    } else {
        const action = components.modalFormActions(@src(), .{ .save_label = save_label, .save_enabled = save_enabled });
        cancel_clicked = action == .cancel;
        save_clicked = action == .save;
    }

    const body = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .both,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer body.deinit();

    switch (ui.modal) {
        .create, .rename => {
            components.fieldLabel(@src(), i18n.t().game_options.preset_name);
            _ = components.entry(@src(), i18n.t().game_options.preset_name, &ui.name_buf, .{
                .tag = "game-options-preset-name",
                .gap_after = 0,
            });
        },
        .delete => {
            const preset_name = if (ui.selected_id) |id| if (store.find(id)) |p| p.name else "" else "";
            components.text(@src(), i18n.fmt(i18n.t().game_options.delete_confirm_fmt, .{ .name = preset_name }), theme.colors.foreground);
        },
        .import_instance, .apply_instance => {
            if (doc.instances.len == 0) {
                components.hint(@src(), i18n.t().game_options.no_instances_hint_period);
            } else {
                const arena = dvui.currentWindow().arena();
                if (ui.instance_choice >= doc.instances.len) ui.instance_choice = 0;
                const labels = arena.alloc([]const u8, doc.instances.len) catch return;
                for (doc.instances, 0..) |inst, i| labels[i] = inst.name;
                components.fieldLabel(@src(), if (ui.modal == .import_instance) i18n.t().game_options.source_instance else i18n.t().game_options.target_instance);
                _ = components.standaloneDropdown(@src(), i18n.t().game_options.choose_instance, labels, .{ .choice = &ui.instance_choice }, .{}, .{
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .margin = .{ .h = theme.spacing.row_gap },
                });
                if (ui.modal == .import_instance) {
                    components.hint(@src(), i18n.t().game_options.import_hint);
                } else {
                    components.hint(@src(), i18n.t().game_options.apply_hint);
                }
            }
        },
        .none => {},
    }

    if (cancel_clicked) {
        ui.closeModal();
    } else if (save_clicked and save_enabled) {
        ui.pending_action = switch (ui.modal) {
            .create => .create,
            .rename => .rename,
            .delete => .delete,
            .import_instance => .{ .import_instance = ui.instance_choice },
            .apply_instance => .{ .apply_instance = ui.instance_choice },
            .none => null,
        };
        ui.closeModal();
    }
}

pub fn finish(ui: *Ui, doc: *const config.Document, store: *game_presets.Store, paths: *const instances.Paths) void {
    if (ui.dirty_save) {
        ui.dirty_save = false;
        if (ui.selected_id) |id| {
            const existing = ui.raw_content orelse "";
            const updated = game_options.applyManaged(ui.allocator, existing, ui.managed) catch |err| {
                ui.failure = err;
                return;
            };
            store.writeContent(id, updated) catch |err| {
                ui.allocator.free(updated);
                ui.failure = err;
                return;
            };
            if (ui.raw_content) |old| ui.allocator.free(old);
            ui.raw_content = updated;
            ui.extra_count = game_options.countExtraEntries(updated);
            ui.failure = null;
        }
    }

    const action = ui.pending_action orelse return;
    ui.pending_action = null;
    switch (action) {
        .create => {
            const name = std.mem.sliceTo(&ui.name_buf, 0);
            const created = store.create(name) catch |err| {
                ui.failure = err;
                return;
            };
            ui.selectPreset(created.id);
            ui.failure = null;
        },
        .rename => {
            const id = ui.selected_id orelse return;
            const name = std.mem.sliceTo(&ui.name_buf, 0);
            store.rename(id, name) catch |err| {
                ui.failure = err;
                return;
            };
            ui.failure = null;
        },
        .delete => {
            const id = ui.selected_id orelse return;
            _ = store.delete(id) catch |err| {
                ui.failure = err;
                return;
            };
            const remaining = store.presets();
            ui.selectPreset(if (remaining.len > 0) remaining[0].id else null);
            ui.failure = null;
        },
        .import_instance => |idx| {
            const id = ui.selected_id orelse return;
            if (idx >= doc.instances.len) return;
            const src_inst = doc.instances[idx];
            store.importFromInstance(id, paths, src_inst.name) catch |err| {
                ui.failure = err;
                return;
            };
            ui.invalidateLoaded();
            ui.failure = null;
            toast.show(.success, i18n.t().game_options.toast_imported);
        },
        .apply_instance => |idx| {
            const id = ui.selected_id orelse return;
            if (idx >= doc.instances.len) return;
            const target = doc.instances[idx];
            store.applyToInstance(id, paths, target) catch |err| {
                ui.failure = err;
                return;
            };
            ui.failure = null;
            toast.show(.success, i18n.t().game_options.toast_applied);
        },
        .open_editor => {
            const id = ui.selected_id orelse return;
            const path = store.filePath(ui.allocator, id) catch |err| {
                ui.failure = err;
                return;
            };
            defer ui.allocator.free(path);
            const uri = worlds_manager.fileUri(ui.allocator, path, if (builtin.os.tag == .windows) .windows else .posix) catch |err| {
                ui.failure = err;
                return;
            };
            defer ui.allocator.free(uri);
            dvui.currentWindow().backend.openURL(uri, true) catch |err| {
                ui.failure = err;
                return;
            };
            ui.return_refresh_after_ns = dvui.frameTimeNS() + std.time.ns_per_s;
            ui.failure = null;
        },
        .reload => {
            ui.invalidateLoaded();
            ui.failure = null;
        },
    }
}
