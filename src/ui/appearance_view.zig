//! Owned theme draft: live window appearance with explicit persistence.
const std = @import("std");
const dvui = @import("dvui");
const appearance = @import("../core/appearance.zig");
const config = @import("../core/config.zig");
const model = @import("model.zig");
const theme = @import("theme.zig");
const components = @import("components.zig");
const i18n = @import("i18n.zig");
const file_picker = @import("file_picker.zig");
const background = @import("background_image.zig");
const dynamic_palette = @import("dynamic_palette.zig");
const A = std.mem.Allocator;
const R = dvui.Rect;
const Command = enum { apply, cancel, defaults, choose_image, remove_image, reload, save_navigation, discard_navigation, cancel_navigation, retry_image };

pub const Ui = struct {
    a: A,
    io: std.Io,
    allow_mutations: bool = true,
    picker: ?*file_picker.Service = null,
    ticket: ?file_picker.Ticket = null,
    last_image_dir: ?[]u8 = null,
    draft: appearance.Settings,
    baseline: appearance.Settings,
    hex: [32]u8 = @splat(0),
    hex_valid: bool = true,
    preview_image: background.Cache,
    applied_image: background.Cache,
    pending_auto_seed: bool = false,
    frame_images: [2]?*background.Image = .{ null, null },
    pending: ?Command = null,
    failure: ?anyerror = null,
    alerted_failure: ?anyerror = null,
    alerted_preview_failure: ?anyerror = null,
    drawn: bool = false,
    active: bool = false,
    navigation: ?model.Msg = null,
    resume_navigation: ?model.Msg = null,
    close_requested: bool = false,
    resume_close: bool = false,

    pub fn init(a: A, io: std.Io, initial: appearance.Settings) !Ui {
        try appearance.validate(initial);
        const draft = try ownSettings(a, initial);
        errdefer freeSettings(a, draft);
        const baseline = try ownSettings(a, initial);
        var ui: Ui = .{ .a = a, .io = io, .draft = draft, .baseline = baseline, .preview_image = .init(io), .applied_image = .init(io) };
        ui.syncHex();
        return ui;
    }
    pub fn deinit(self: *Ui) void {
        self.releaseFrameImages();
        self.discardPicker();
        self.preview_image.deinit();
        self.applied_image.deinit();
        if (self.last_image_dir) |dir| self.a.free(dir);
        freeSettings(self.a, self.draft);
        freeSettings(self.a, self.baseline);
        self.* = undefined;
    }
    fn releaseFrameImages(self: *Ui) void {
        for (&self.frame_images) |*image| {
            if (image.*) |retained| retained.release();
            image.* = null;
        }
    }
    pub fn dirty(self: *const Ui) bool {
        return !self.hex_valid or !settingsEqual(self.draft, self.baseline);
    }
    fn syncHex(self: *Ui) void {
        @memset(&self.hex, 0);
        _ = std.fmt.bufPrint(&self.hex, "#{X:0>6}", .{self.draft.background_color}) catch unreachable;
        self.hex_valid = true;
    }
    fn edited(self: *Ui) void {
        self.failure = null;
        if (dvui.current_window != null) dvui.refresh(null, @src(), null);
    }
    fn discardPicker(self: *Ui) void {
        if (self.ticket) |ticket| if (self.picker) |picker| picker.discard(ticket);
        self.ticket = null;
    }
    fn replaceDraft(self: *Ui, settings: appearance.Settings) !void {
        const next = try ownSettings(self.a, settings);
        errdefer freeSettings(self.a, next);
        try self.preview_image.request(next.image_path);
        freeSettings(self.a, self.draft);
        self.draft = next;
        self.pending_auto_seed = false;
        self.syncHex();
        self.discardPicker();
        self.edited();
    }
    fn setPath(self: *Ui, path: ?[]const u8) !void {
        const next = if (path) |p| try self.a.dupe(u8, p) else null;
        errdefer if (next) |p| self.a.free(p);
        try self.preview_image.request(next);
        if (background.samePath(self.draft.image_path, path)) self.preview_image.retry();
        if (self.draft.image_path) |old| self.a.free(old);
        self.draft.image_path = next;
        self.pending_auto_seed = next != null;
        self.edited();
    }
    fn syncSeedFromPreview(self: *Ui, force: bool) void {
        if (self.draft.color_source != .background or self.draft.background_mode != .image) return;
        const image = self.preview_image.image orelse return;
        const candidates = image.extracted_colors.slice();
        if (candidates.len == 0) return;
        if (force or !image.extracted_colors.contains(self.draft.dynamic_seed_color)) {
            self.draft.dynamic_seed_color = candidates[0];
            self.edited();
        }
    }
    fn canApply(self: *const Ui, store: *config.Store) bool {
        _ = store;
        if (!self.allow_mutations or !self.hex_valid or self.ticket != null) return false;
        appearance.validate(self.draft) catch return false;
        return self.draft.background_mode != .image or self.preview_image.ready();
    }
};

fn ownSettings(a: A, settings: appearance.Settings) !appearance.Settings {
    var result = settings;
    if (settings.image_path) |path| result.image_path = try a.dupe(u8, path);
    return result;
}
fn freeSettings(a: A, settings: appearance.Settings) void {
    if (settings.image_path) |path| a.free(path);
}
fn settingsEqual(a: appearance.Settings, b: appearance.Settings) bool {
    return a.color_source == b.color_source and a.preset == b.preset and a.dynamic_style == b.dynamic_style and a.dynamic_tone == b.dynamic_tone and a.dynamic_seed_color == b.dynamic_seed_color and a.background_mode == b.background_mode and a.background_color == b.background_color and background.samePath(a.image_path, b.image_path) and a.image_layout == b.image_layout and a.image_blur == b.image_blur and a.image_dimming == b.image_dimming and a.corner_radius == b.corner_radius and a.panel_opacity == b.panel_opacity and a.panel_blur == b.panel_blur;
}

/// The draft affects the whole window while the editor is active, without publishing it.
pub fn visibleSettings(ui: *const Ui, store: *config.Store) appearance.Settings {
    return if (ui.active or ui.drawn) ui.draft else store.snapshot().appearance;
}

/// Call every frame, including while other pages are visible. No borrowed snapshot survives.
pub fn beginFrame(ui: *Ui, store: *config.Store) void {
    ui.releaseFrameImages();
    ui.active = ui.drawn;
    ui.drawn = false;
    if (ui.ticket) |ticket| if (ui.picker) |picker| if (picker.take(ticket)) |result_value| {
        var result = result_value;
        defer result.deinit();
        ui.ticket = null;
        if (result.failure) |err| {
            ui.failure = err;
        } else if (result.path) |path| {
            if (std.fs.path.dirname(path)) |dir| {
                if (ui.a.dupe(u8, dir)) |owned_dir| {
                    if (ui.last_image_dir) |old| ui.a.free(old);
                    ui.last_image_dir = owned_dir;
                } else |_| {}
            }
            ui.setPath(path) catch |err| {
                ui.failure = err;
            };
        }
    };
    const applied = store.snapshot().appearance;
    if (!settingsEqual(applied, ui.baseline)) {
        const was_dirty = ui.dirty();
        const next = ownSettings(ui.a, applied) catch |err| {
            ui.failure = err;
            return;
        };
        freeSettings(ui.a, ui.baseline);
        ui.baseline = next;
        if (!was_dirty) ui.replaceDraft(applied) catch |err| {
            ui.failure = err;
        };
    }
    const same_wallpaper = background.samePath(ui.draft.image_path, applied.image_path) and applied.image_path != null;
    ui.applied_image.request(applied.image_path) catch |err| {
        ui.failure = err;
    };
    ui.applied_image.poll();
    if (same_wallpaper) {
        if (ui.applied_image.image) |image| {
            if (ui.preview_image.image != image or !ui.preview_image.ready()) ui.preview_image.adopt(image, applied.image_path.?) catch {};
        } else if (ui.applied_image.failure) |err| {
            ui.preview_image.request(ui.draft.image_path) catch {};
            ui.preview_image.failure = err;
        }
    } else {
        ui.preview_image.request(ui.draft.image_path) catch |err| {
            ui.failure = err;
        };
        ui.preview_image.poll();
    }
    if (ui.pending_auto_seed and ui.preview_image.ready()) {
        ui.pending_auto_seed = false;
        ui.syncSeedFromPreview(true);
    }
    // DVUI queues image uploads until Window.end. Preserve every drawn pixel buffer
    // through that boundary, even when save/cancel replaces a cache after drawing.
    ui.frame_images = .{ if (ui.preview_image.image) |image| image.retain() else null, if (ui.applied_image.image) |image| image.retain() else null };
    // Worker completion has no SDL dependency; keep polling while work is outstanding.
    if (ui.preview_image.job != null or ui.applied_image.job != null or ui.ticket != null) dvui.refresh(null, @src(), null);
}

pub fn drawBackground(ui: *Ui, store: *config.Store, bounds: R) void {
    const settings = visibleSettings(ui, store);
    const image = if (settings.image_path == null) null else if (ui.active or ui.drawn) ui.preview_image.image orelse ui.applied_image.image else ui.applied_image.image;
    const screen = dvui.parentGet().screenRectScale(bounds);
    theme.setPanelBackdrop(image, settings, screen);
    screen.r.fill(.{}, .{ .color = .{ .color = theme.colors.background } });
    if (settings.background_mode == .image) if (image) |artwork| background.draw(artwork, settings, screen);
}

fn isManagedBackground(path: []const u8) bool {
    const directory = std.fs.path.dirname(path) orelse return false;
    const parent = std.fs.path.dirname(directory) orelse return false;
    return std.mem.eql(u8, std.fs.path.basename(directory), "backgrounds") and std.mem.eql(u8, std.fs.path.basename(parent), ".vela");
}

fn pickerDefaultDir(ui: *const Ui) []const u8 {
    if (ui.last_image_dir) |dir| return dir;
    if (ui.draft.image_path) |path| {
        if (!isManagedBackground(path)) return std.fs.path.dirname(path) orelse "";
    }
    return "";
}

pub fn draw(ui: *Ui, store: *config.Store) !void {
    ui.drawn = true;
    const page = dvui.box(@src(), .{}, .{ .expand = .both, .padding = .all(0), .margin = .all(0) });
    defer page.deinit();
    const ap = i18n.t().appearance;
    components.title(@src(), ap.title);
    components.hint(@src(), ap.live_preview_hint);
    if (components.shouldAlert(ui.failure, &ui.alerted_failure)) |err| components.alert(@src(), ap.failed_title, failureMessage(err));
    _ = dvui.spacer(@src(), .{ .min_size_content = .height(24) });
    drawFooter(ui, store);
    const scroll = components.scrollBody(@src());
    defer scroll.deinit();
    const width = dvui.parentGet().data().contentRect().w;
    const wide = width >= 840;
    const columns = dvui.box(@src(), .{ .dir = if (wide) .horizontal else .vertical }, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = .all(0), .margin = .all(0) });
    defer columns.deinit();
    {
        const left_width = @max(0, (width - 16) * 0.61832);
        const left = dvui.box(@src(), .{}, .{ .expand = if (wide) .none else .horizontal, .min_size_content = .width(if (wide) left_width else 0), .max_size_content = .width(if (wide) left_width else 0), .padding = .all(0), .margin = if (wide) .{ .w = 16 } else .all(0) });
        defer left.deinit();
        drawColorScheme(ui);
        drawBackgroundControls(ui);
    }
    {
        const right = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = .all(0), .margin = .all(0) });
        defer right.deinit();
        drawDetails(ui);
    }
}

fn drawFooter(ui: *Ui, store: *config.Store) void {
    const keyboard = dvui.tabIndexGroup(@src(), .{ .tab_index = 65000 });
    defer keyboard.deinit();
    const width = dvui.parentGet().data().contentRect().w;
    const compact = width < 440;
    const footer = dvui.box(@src(), .{ .dir = if (compact) .vertical else .horizontal }, .{ .expand = .horizontal, .gravity_y = 1, .min_size_content = .height(if (compact) 108 else 48), .padding = .all(0), .margin = .{ .y = 16 } });
    defer footer.deinit();
    if (components.button(@src(), i18n.t().appearance.restore_defaults, .{ .tag = "theme-defaults", .enabled = !settingsEqual(ui.draft, .{}), .placement = .footer, .standalone = true, .min_width = 0 })) ui.pending = .defaults;
    const actions = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_x = 1, .padding = .all(0), .margin = .{ .y = if (compact) 12 else 0 } });
    defer actions.deinit();
    _ = dvui.spacer(@src(), .{ .expand = .horizontal });
    const button_width = @max(0, @min(144, (actions.data().contentRect().w - 12) / 2));
    if (components.button(@src(), i18n.t().common.cancel, .{ .tag = "theme-cancel", .placement = .footer, .standalone = true, .min_width = button_width })) ui.pending = .cancel;
    _ = dvui.spacer(@src(), .{ .min_size_content = .width(12) });
    if (components.button(@src(), i18n.t().appearance.save_theme, .{ .tag = "theme-apply", .primary = true, .enabled = ui.dirty() and ui.canApply(store), .placement = .footer, .standalone = true, .min_width = button_width })) ui.pending = .apply;
}

fn drawColorScheme(ui: *Ui) void {
    const panel = components.formPanel(@src(), .{ .tag = "theme-presets" });
    defer panel.deinit();
    const ap = i18n.t().appearance;
    panelTitle(@src(), ap.color_scheme);
    const source_index: usize = if (ui.draft.color_source == .preset) 0 else 1;
    if (selectionRow(@src(), &.{ ap.source_preset, ap.source_background }, source_index)) |next| {
        ui.draft.color_source = if (next == 0) .preset else .background;
        if (ui.draft.color_source == .background) ui.syncSeedFromPreview(false);
        ui.edited();
    }
    const available = panel.data().contentRect().w;
    if (ui.draft.color_source == .preset) {
        drawPresetGrid(ui, available);
    } else {
        drawDynamicControls(ui, available);
    }
}

fn drawPaletteCard(
    src: std.builtin.SourceLocation,
    index: usize,
    cell_width: f32,
    has_next_in_row: bool,
    label: []const u8,
    palette: appearance.Palette,
    selected: bool,
) bool {
    var control: dvui.ButtonWidget = undefined;
    control.init(src, .{}, .{
        .id_extra = index,
        .label = .{ .text = label },
        .min_size_content = .{ .w = @max(0, cell_width - 26), .h = 24 },
        .max_size_content = .width(@max(0, cell_width - 26)),
        .padding = .{ .x = 12, .w = 12, .y = 11, .h = 11 },
        .margin = .{ .w = if (has_next_in_row) 12 else 0 },
        .border = .all(1),
        .corners = .all(theme.controlRadius()),
        .background = true,
        .color_fill = .{ .color = if (selected) theme.colors.selected_surface else theme.colors.surface },
        .color_border = .{ .color = if (selected) theme.colors.accent else theme.colors.outline },
    });
    defer control.deinit();
    if (control.data().accesskit_node()) |node| dvui.AccessKit.nodeSetSelected(node, selected);
    control.processEvents();
    theme.surface.buttonBackground(&control);
    {
        const content = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .min_size_content = .height(24), .padding = .all(0), .margin = .all(0) });
        defer content.deinit();
        for ([_]u32{ palette.background, palette.surface, palette.accent }, 0..) |color, color_index| {
            const swatch = theme.surface.box(@src(), .{}, .{ .id_extra = color_index, .min_size_content = .{ .w = 6, .h = 24 }, .padding = .all(0), .margin = .{ .w = if (color_index == 2) 10 else 0 }, .background = true, .color_fill = .{ .color = background.rgb(color) }, .corners = .all(3) });
            swatch.deinit();
        }
        dvui.labelNoFmt(@src(), label, .{}, .{ .font = theme.bodyFont(), .padding = .all(0), .margin = .all(0), .gravity_y = 0.5, .role = .none, .tab_index = 0 });
        if (selected) dvui.icon(@src(), i18n.t().common.selected, dvui.entypo.check, .{}, .{ .min_size_content = .{ .w = 18, .h = 18 }, .gravity_x = 1, .gravity_y = 0.5, .color_text = .{ .color = theme.colors.accent }, .padding = .all(0), .margin = .all(0), .role = .none });
    }
    return control.clicked();
}

fn drawPresetGrid(ui: *Ui, available: f32) void {
    const count: usize = if (available >= 440) 3 else if (available >= 260) 2 else 1;
    const cell_width = @max(0, (available - 12 * @as(f32, @floatFromInt(count - 1))) / @as(f32, @floatFromInt(count)));
    var row_index: usize = 0;
    while (row_index < appearance.presets.len) : (row_index += count) {
        const row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = row_index, .expand = .horizontal, .padding = .all(0), .margin = .{ .h = if (row_index + count < appearance.presets.len) 12 else 0 } });
        defer row.deinit();
        const row_end = @min(row_index + count, appearance.presets.len);
        for (row_index..row_end) |index| {
            const preset = appearance.presets[index];
            const palette = appearance.palette(preset);
            if (drawPaletteCard(@src(), index, cell_width, index + 1 < row_end, presetLabel(preset), palette, ui.draft.preset == preset)) {
                ui.draft.preset = preset;
                ui.draft.background_color = palette.background;
                ui.syncHex();
                ui.edited();
            }
        }
    }
}

fn drawDynamicControls(ui: *Ui, available: f32) void {
    if (ui.draft.background_mode == .image) {
        const ap = i18n.t().appearance;
        components.fieldLabel(@src(), ap.extracted_seed);
        const candidates = if (ui.preview_image.image) |image| image.extracted_colors.slice() else &.{};
        if (candidates.len > 0) {
            const per_row: usize = if (available >= 320) 6 else if (available >= 180) 3 else 2;
            var first: usize = 0;
            while (first < candidates.len) : (first += per_row) {
                const row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = first, .expand = .horizontal, .padding = .all(0), .margin = .{ .h = if (first + per_row < candidates.len) 8 else 16 } });
                defer row.deinit();
                for (first..@min(first + per_row, candidates.len)) |index| {
                    const color = candidates[index];
                    const selected = ui.draft.dynamic_seed_color == color;
                    var hex_buf: [7]u8 = undefined;
                    const label = std.fmt.bufPrint(&hex_buf, "#{X:0>6}", .{color}) catch ap.seed_fallback;
                    var control: dvui.ButtonWidget = undefined;
                    control.init(@src(), .{}, .{
                        .id_extra = index,
                        .label = .{ .text = label },
                        .min_size_content = .{ .w = 34, .h = 34 },
                        .padding = .all(3),
                        .margin = .{ .w = 8 },
                        .border = .all(if (selected) 2 else 1),
                        .corners = .all(@min(8, theme.controlRadius())),
                        .background = true,
                        .color_fill = .{ .color = background.rgb(color) },
                        .color_fill_hover = .{ .color = background.rgb(color) },
                        .color_fill_press = .{ .color = background.rgb(color) },
                        .color_border = .{ .color = if (selected) theme.colors.foreground else theme.colors.control_outline },
                    });
                    defer control.deinit();
                    if (control.data().accesskit_node()) |node| dvui.AccessKit.nodeSetSelected(node, selected);
                    control.processEvents();
                    theme.surface.buttonBackground(&control);
                    if (selected) {
                        dvui.icon(@src(), i18n.t().common.selected, dvui.entypo.check, .{}, .{
                            .min_size_content = .{ .w = 18, .h = 18 },
                            .gravity_x = 0.5,
                            .gravity_y = 0.5,
                            .color_text = .{ .color = background.rgb(dynamic_palette.contrastingOnColor(color)) },
                            .padding = .all(0),
                            .margin = .all(0),
                            .role = .none,
                        });
                    }
                    if (control.clicked()) {
                        ui.draft.dynamic_seed_color = color;
                        ui.edited();
                    }
                }
            }
        } else if (ui.preview_image.job != null) {
            components.hint(@src(), ap.extracting_seed);
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(12) });
        } else {
            components.hint(@src(), ap.choose_bg_first);
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(12) });
        }
    } else {
        components.fieldLabel(@src(), i18n.t().appearance.current_seed);
        const row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = .all(0), .margin = .{ .h = 16 } });
        defer row.deinit();
        const swatch = theme.surface.box(@src(), .{}, .{
            .min_size_content = .{ .w = 32, .h = 32 },
            .padding = .all(0),
            .margin = .{ .w = 10 },
            .border = .all(1),
            .corners = .all(@min(8, theme.controlRadius())),
            .background = true,
            .color_fill = .{ .color = background.rgb(ui.draft.background_color) },
            .color_border = .{ .color = theme.colors.control_outline },
        });
        swatch.deinit();
        dvui.labelNoFmt(@src(), i18n.t().appearance.following_solid_bg, .{}, .{ .font = theme.captionFont(), .color_text = .{ .color = theme.colors.muted }, .padding = .all(0), .margin = .all(0), .gravity_y = 0.5, .role = .none, .tab_index = 0 });
    }

    const ap_dyn = i18n.t().appearance;
    components.fieldLabel(@src(), ap_dyn.tone);
    const tone_index: usize = if (ui.draft.dynamic_tone == .dark) 0 else 1;
    if (selectionRow(@src(), &.{ ap_dyn.tone_dark, ap_dyn.tone_light }, tone_index)) |next| {
        ui.draft.dynamic_tone = if (next == 0) .dark else .light;
        ui.edited();
    }

    components.fieldLabel(@src(), ap_dyn.dynamic_style);
    const seed = ui.draft.effectiveSeedColor();
    const dark = ui.draft.dynamic_tone == .dark;
    const count: usize = if (available >= 440) 3 else if (available >= 260) 2 else 1;
    const cell_width = @max(0, (available - 12 * @as(f32, @floatFromInt(count - 1))) / @as(f32, @floatFromInt(count)));
    var row_index: usize = 0;
    while (row_index < appearance.dynamic_styles.len) : (row_index += count) {
        const row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = row_index, .expand = .horizontal, .padding = .all(0), .margin = .{ .h = if (row_index + count < appearance.dynamic_styles.len) 12 else 0 } });
        defer row.deinit();
        const row_end = @min(row_index + count, appearance.dynamic_styles.len);
        for (row_index..row_end) |index| {
            const style = appearance.dynamic_styles[index];
            const palette = dynamic_palette.generate(seed, style, dark);
            if (drawPaletteCard(@src(), index, cell_width, index + 1 < row_end, dynamicStyleLabel(style), palette, ui.draft.dynamic_style == style)) {
                ui.draft.dynamic_style = style;
                ui.edited();
            }
        }
    }
}

fn presetLabel(preset: appearance.Preset) []const u8 {
    const ap = i18n.t().appearance;
    return switch (preset) {
        .moss => ap.preset_moss,
        .mist => ap.preset_mist,
        .graphite => ap.preset_graphite,
        .sunset => ap.preset_sunset,
        .violet => ap.preset_violet,
        .frost => ap.preset_frost,
    };
}

fn dynamicStyleLabel(style: appearance.DynamicStyle) []const u8 {
    const ap = i18n.t().appearance;
    return switch (style) {
        .tonal_spot => ap.style_tonal_spot,
        .vibrant => ap.style_vibrant,
        .expressive => ap.style_expressive,
        .fidelity => ap.style_fidelity,
        .content => ap.style_content,
        .neutral => ap.style_neutral,
        .monochrome => ap.style_monochrome,
        .rainbow => ap.style_rainbow,
        .fruit_salad => ap.style_fruit_salad,
    };
}

fn panelTitle(src: std.builtin.SourceLocation, title: []const u8) void {
    dvui.labelNoFmt(src, title, .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .font = theme.headingFont(), .color_text = .{ .color = theme.colors.muted }, .background = false, .padding = .all(0), .margin = .{ .h = theme.spacing.section_label_gap } });
}

fn selectionRow(src: std.builtin.SourceLocation, labels: []const []const u8, selected: usize) ?usize {
    const row = dvui.box(src, .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = .all(0), .margin = .{ .h = 16 } });
    defer row.deinit();
    const cell_width = @max(0, (row.data().contentRect().w - 8 * @as(f32, @floatFromInt(labels.len - 1))) / @as(f32, @floatFromInt(labels.len)));
    var clicked: ?usize = null;
    for (labels, 0..) |label, index| {
        const chosen = selected == index;
        var control: dvui.ButtonWidget = undefined;
        control.init(src, .{}, .{ .id_extra = index, .label = .{ .text = label }, .min_size_content = .{ .w = @max(0, cell_width - 22), .h = 24 }, .max_size_content = .width(@max(0, cell_width - 22)), .padding = .{ .x = 10, .w = 10, .y = 11, .h = 11 }, .margin = .{ .w = if (index + 1 < labels.len) 8 else 0 }, .border = .all(1), .corners = .all(theme.controlRadius()), .background = true, .color_fill = .{ .color = if (chosen) theme.colors.selected_surface else theme.colors.surface }, .color_border = .{ .color = if (chosen) theme.colors.accent else theme.colors.outline } });
        defer control.deinit();
        if (control.data().accesskit_node()) |node| dvui.AccessKit.nodeSetSelected(node, chosen);
        control.processEvents();
        theme.surface.buttonBackground(&control);
        dvui.labelNoFmt(src, label, .{}, .{ .font = theme.bodyFont(), .padding = .all(0), .margin = .all(0), .gravity_x = 0.5, .gravity_y = 0.5, .role = .none, .tab_index = 0 });
        if (control.clicked()) clicked = index;
    }
    return clicked;
}

fn drawBackgroundControls(ui: *Ui) void {
    const panel = components.formPanel(@src(), .{ .tag = "theme-background" });
    defer panel.deinit();
    const ap = i18n.t().appearance;
    panelTitle(@src(), ap.background);
    const mode: usize = if (ui.draft.background_mode == .solid) 0 else 1;
    if (selectionRow(@src(), &.{ ap.bg_solid, ap.bg_image }, mode)) |next| {
        ui.draft.background_mode = if (next == 0) .solid else .image;
        if (ui.draft.background_mode == .image) ui.syncSeedFromPreview(false);
        ui.syncHex();
        ui.edited();
    }
    if (ui.draft.background_mode == .solid) {
        if (components.field(@src(), ap.bg_color_hex, &ui.hex, .{ .tag = "theme-background-hex" })) {
            if (appearance.parseHex(std.mem.sliceTo(&ui.hex, 0))) |color| {
                ui.draft.background_color = color;
                ui.hex_valid = true;
            } else |_| {
                ui.hex_valid = false;
            }
            ui.edited();
        }
        if (!ui.hex_valid) components.text(@src(), ap.bg_color_invalid, theme.colors.danger);
        const per_row: usize = if (panel.data().contentRect().w >= 300) 6 else if (panel.data().contentRect().w >= 150) 3 else if (panel.data().contentRect().w >= 100) 2 else 1;
        var first: usize = 0;
        while (first < appearance.presets.len) : (first += per_row) {
            const colors = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = first, .expand = .horizontal, .padding = .all(0), .margin = .{ .h = 6 } });
            defer colors.deinit();
            for (first..@min(first + per_row, appearance.presets.len)) |index| {
                const preset = appearance.presets[index];
                const color = appearance.palette(preset).background;
                var control: dvui.ButtonWidget = undefined;
                control.init(@src(), .{}, .{ .id_extra = index, .label = .{ .text = appearance.presetName(preset) }, .min_size_content = .{ .w = 34, .h = 34 }, .padding = .all(4), .margin = .{ .w = 6 }, .border = .all(1), .corners = .all(theme.controlRadius()), .background = true, .color_fill = .{ .color = background.rgb(color) }, .color_fill_hover = .{ .color = background.rgb(color) }, .color_fill_press = .{ .color = background.rgb(color) }, .color_border = .{ .color = if (ui.draft.background_color == color) theme.colors.accent else theme.colors.control_outline } });
                defer control.deinit();
                if (control.data().accesskit_node()) |node| dvui.AccessKit.nodeSetSelected(node, ui.draft.background_color == color);
                control.processEvents();
                theme.surface.buttonBackground(&control);
                if (control.clicked()) {
                    ui.draft.background_color = color;
                    ui.syncHex();
                    ui.edited();
                }
            }
        }
    } else {
        components.fieldLabel(@src(), ap.bg_image_label);
        const available = dvui.parentGet().data().contentRect().w;
        const thumbnail_width = @min(160, @max(96, available * 0.28));
        const image_area = theme.panel(@src(), .{ .dir = .horizontal }, .{ .tag = "theme-image-status", .expand = .horizontal, .max_size_content = .width(0), .padding = .all(12), .margin = .{ .h = 12 }, .background = true, .color_fill = .{ .color = theme.colors.inset }, .corners = .all(theme.cardRadius()) });
        {
            defer image_area.deinit();
            if (ui.preview_image.image) |image| {
                _ = @import("surface.zig").image(@src(), .{ .source = image.source(0) }, .{ .label = .{ .text = ap.bg_image_thumb }, .min_size_content = .{ .w = thumbnail_width, .h = thumbnail_width * 9 / 16 }, .max_size_content = .{ .w = thumbnail_width, .h = thumbnail_width * 9 / 16 }, .corners = .all(theme.controlRadius()), .padding = .all(0), .margin = .{ .w = 16 }, .gravity_y = 0.5 });
            } else {
                _ = dvui.spacer(@src(), .{ .min_size_content = .{ .w = thumbnail_width, .h = thumbnail_width * 9 / 16 }, .margin = .{ .w = 16 } });
            }
            const information = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = .all(0), .margin = .all(0), .gravity_y = 0.5, .background = false });
            defer information.deinit();
            if (components.shouldAlert(ui.preview_image.failure, &ui.alerted_preview_failure)) |err| components.alert(@src(), ap.bg_image_error_title, failureMessage(err));
            if (ui.preview_image.job != null) {
                components.text(@src(), ap.bg_image_processing, theme.colors.muted);
                _ = dvui.spacer(@src(), .{ .min_size_content = .height(8) });
            }
            const actions = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = .all(0), .margin = .all(0), .background = false });
            defer actions.deinit();
            _ = dvui.spacer(@src(), .{ .expand = .horizontal });
            if (components.button(@src(), if (ui.draft.image_path == null) ap.choose_image else ap.replace_image, .{ .enabled = ui.ticket == null and ui.picker != null, .tag = "theme-image-choose", .placement = .footer, .min_width = 0 })) ui.pending = .choose_image;
            _ = dvui.spacer(@src(), .{ .min_size_content = .width(12) });
            if (components.button(@src(), ap.remove_image, .{ .enabled = ui.draft.image_path != null, .tag = "theme-image-remove", .placement = .footer, .min_width = 0 })) ui.pending = .remove_image;
        }
        if (ui.preview_image.failure != null and components.button(@src(), ap.retry_image, .{ .min_width = 0 })) ui.pending = .retry_image;
        components.hint(@src(), ap.bg_image_limits);
        var layout: usize = switch (ui.draft.image_layout) {
            .fill => 0,
            .fit => 1,
            .stretch => 2,
        };
        components.fieldLabel(@src(), ap.image_layout);
        if (components.dropdown(@src(), ap.image_layout, &.{ ap.layout_fill, ap.layout_fit, ap.layout_stretch }, .{ .choice = &layout }, .{}, .{})) {
            ui.draft.image_layout = switch (layout) {
                1 => .fit,
                2 => .stretch,
                else => .fill,
            };
            ui.edited();
        }
        var blur: usize = switch (ui.draft.image_blur) {
            4 => 1,
            8 => 2,
            16 => 3,
            else => 0,
        };
        components.fieldLabel(@src(), ap.bg_blur);
        if (components.dropdown(@src(), ap.bg_blur, &.{ ap.blur_off, ap.blur_light, ap.blur_medium, ap.blur_strong }, .{ .choice = &blur }, .{}, .{})) {
            ui.draft.image_blur = ([_]u8{ 0, 4, 8, 16 })[blur];
            ui.edited();
        }
        percentage(@src(), ui, ap.bg_dimming, &ui.draft.image_dimming, 0);
    }
}

fn percentage(src: std.builtin.SourceLocation, ui: *Ui, name: []const u8, value: *u8, minimum: u8) void {
    const label = std.fmt.allocPrint(dvui.currentWindow().arena(), "{s} · {d}%", .{ name, value.* }) catch name;
    components.fieldLabel(src, label);
    var fraction = @as(f32, @floatFromInt(value.* - minimum)) / @as(f32, @floatFromInt(100 - minimum));
    if (dvui.slider(src, .{ .fraction = &fraction }, .{ .id_extra = 1, .label = .{ .text = name }, .expand = .horizontal, .min_size_content = .height(20), .padding = .{ .y = 12, .h = 12 }, .margin = .{ .h = 12 } })) {
        value.* = minimum + @as(u8, @intFromFloat(@round(fraction * @as(f32, @floatFromInt(100 - minimum)))));
        ui.edited();
    }
}

fn drawDetails(ui: *Ui) void {
    const panel = components.formPanel(@src(), .{ .tag = "theme-details" });
    defer panel.deinit();
    const ap = i18n.t().appearance;
    panelTitle(@src(), ap.ui_details);
    const radius: usize = switch (ui.draft.corner_radius) {
        0 => 0,
        8 => 1,
        20 => 3,
        else => 2,
    };
    components.fieldLabel(@src(), ap.corner_radius);
    if (selectionRow(@src(), &.{ ap.radius_square, ap.radius_small, ap.radius_default, ap.radius_large }, radius)) |next| {
        ui.draft.corner_radius = ([_]u8{ 0, 8, 12, 20 })[next];
        ui.edited();
    }
    percentage(@src(), ui, ap.panel_opacity, &ui.draft.panel_opacity, 10);
    components.fieldLabel(@src(), ap.panel_blur);
    const strength: usize = switch (ui.draft.panel_blur) {
        4 => 1,
        8 => 2,
        16 => 3,
        else => 0,
    };
    if (selectionRow(@src(), &.{ ap.blur_off, ap.blur_light, ap.blur_medium, ap.blur_strong }, strength)) |next| {
        ui.draft.panel_blur = ([_]u8{ 0, 4, 8, 16 })[next];
        ui.edited();
    }
    if (ui.draft.panel_blur > 0 and ui.draft.panel_opacity == 100) components.hint(@src(), ap.panel_blur_hint);
}

fn failureMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.BackgroundImageTooLarge, error.StreamTooLong => i18n.t().appearance.err_too_large,
        error.InvalidBackgroundImage, error.UnsupportedBackgroundFormat => i18n.t().appearance.err_invalid_image,
        error.FileNotFound => i18n.t().appearance.err_not_found,
        error.AccessDenied => i18n.t().appearance.err_access_denied,
        error.NoSpaceLeft, error.DiskQuota => i18n.t().appearance.err_no_space,
        error.ShutdownInProgress => i18n.t().appearance.err_shutdown,
        else => i18n.t().appearance.err_generic,
    };
}

/// Queue-only drawing is published here, after all snapshot borrowers finish.
pub fn finish(ui: *Ui, store: *config.Store) void {
    const command = ui.pending orelse return;
    ui.pending = null;
    if (dvui.current_window != null) dvui.refresh(null, @src(), null);
    execute(ui, store, command) catch |err| {
        std.log.warn("Theme action {s} failed: {s}", .{ @tagName(command), @errorName(err) });
        ui.failure = err;
    };
}
fn execute(ui: *Ui, store: *config.Store, command: Command) !void {
    if (!ui.allow_mutations) switch (command) {
        .apply, .save_navigation, .choose_image, .reload => return error.ShutdownInProgress,
        else => {},
    };
    switch (command) {
        .defaults => try ui.replaceDraft(.{}),
        .cancel => {
            try ui.replaceDraft(store.snapshot().appearance);
            ui.navigation = null;
            ui.close_requested = false;
            ui.resume_close = false;
        },
        .choose_image => {
            const picker = ui.picker orelse return error.FilePickerUnavailable;
            if (ui.ticket != null) return;
            ui.ticket = try picker.request(.{ .kind = .file, .title = i18n.t().appearance.picker_title, .default_path = pickerDefaultDir(ui), .extensions = background.extensions });
            ui.edited();
        },
        .remove_image => {
            ui.discardPicker();
            try ui.setPath(null);
            ui.draft.background_mode = .solid;
        },
        .retry_image => {
            ui.preview_image.retry();
            if (background.samePath(ui.draft.image_path, ui.baseline.image_path)) ui.applied_image.retry();
        },
        .reload => {
            try store.recover();
            ui.edited();
        },
        .cancel_navigation => {
            ui.navigation = null;
            ui.close_requested = false;
        },
        .discard_navigation => {
            try ui.replaceDraft(store.snapshot().appearance);
            resumeLeave(ui);
        },
        .apply, .save_navigation => {
            if (!ui.canApply(store)) return error.ThemeNotReady;
            var settings = ui.draft;
            if (settings.background_mode == .solid) settings.image_path = null;
            const image = if (settings.image_path != null) ui.preview_image.image else null;
            var managed_path: ?[]u8 = null;
            defer if (managed_path) |path| ui.a.free(path);
            if (settings.image_path != null) {
                if (!ui.preview_image.ready()) return error.ThemeNotReady;
                managed_path = try background.persist(image.?, ui.a, store.io, store.root);
                settings.image_path = managed_path;
            }
            // Allocate every owned copy before Store.update, so OOM cannot turn a
            // successful publication into a failed UI transition.
            const next_draft = try ownSettings(ui.a, settings);
            errdefer freeSettings(ui.a, next_draft);
            const next_baseline = try ownSettings(ui.a, settings);
            errdefer freeSettings(ui.a, next_baseline);
            var document = store.snapshot().*;
            document.appearance = settings;
            try store.update(document);
            freeSettings(ui.a, ui.draft);
            freeSettings(ui.a, ui.baseline);
            ui.draft = next_draft;
            ui.baseline = next_baseline;
            ui.syncHex();
            ui.failure = null;
            if (image) |processed| {
                // Applied cache transitions happen at the next frame boundary.
                // Never retire an image still referenced by queued draw commands.
                ui.preview_image.adopt(processed, settings.image_path.?) catch {};
            }
            if (command == .save_navigation) {
                resumeLeave(ui);
            }
        },
    }
}

fn resumeLeave(ui: *Ui) void {
    ui.resume_navigation = ui.navigation;
    ui.navigation = null;
    ui.resume_close = ui.close_requested;
    ui.close_requested = false;
}

/// Defers a window close until the user saves or discards the owned draft.
pub fn guardClose(ui: *Ui) bool {
    if (!ui.dirty()) return true;
    ui.navigation = null;
    ui.resume_navigation = null;
    ui.close_requested = true;
    if (dvui.current_window != null) dvui.refresh(null, @src(), null);
    return false;
}

pub fn takeClose(ui: *Ui) bool {
    const ready = ui.resume_close;
    ui.resume_close = false;
    return ready;
}

/// Call before model reduction every frame. Only actual route changes are retained;
/// string-bearing selection/start messages never become borrowed deferred payloads.
pub fn guardNavigation(ui: *Ui, pending: *?model.Msg, store: *config.Store) void {
    _ = store;
    if (ui.resume_navigation) |message| {
        pending.* = message;
        ui.resume_navigation = null;
        ui.active = false;
        return;
    }
    if (ui.navigation != null or ui.close_requested) {
        pending.* = null;
        return;
    }
    if (!ui.active and !ui.drawn) return;
    const message = pending.* orelse return;
    const leaving = switch (message) {
        .select_category => |category| category != .theme,
        .open_players, .open_versions, .open_world_picker, .open_java, .open_servers, .open_logs, .open_instances, .open_worlds, .open_screenshots, .open_mods, .open_favorites, .open_game_options, .back => true,
        else => false,
    };
    if (leaving) {
        if (ui.dirty()) {
            ui.navigation = message;
            pending.* = null;
        } else ui.discardPicker();
    }
}

pub fn dialogs(ui: *Ui, store: *config.Store) !void {
    if (ui.navigation == null and !ui.close_requested) return;
    const ap = i18n.t().appearance;
    const dialog = components.modal(@src(), ap.unsaved_title, 420);
    defer dialog.deinit();
    for (dvui.events()) |*event| {
        if (!dvui.eventMatch(event, .{ .id = dialog.data().id, .focus_id = dvui.focusedWidgetIdInCurrentSubwindow(), .r = dialog.data().rectScale().r })) continue;
        if (event.evt == .key and event.evt.key.action == .down and event.evt.key.code == .escape) {
            event.handle(@src(), dialog.data());
            ui.pending = .cancel_navigation;
        }
    }
    components.text(@src(), ap.unsaved_body, theme.colors.foreground);
    if (components.shouldAlert(ui.failure, &ui.alerted_failure)) |err| components.alert(@src(), ap.failed_title, failureMessage(err));
    const actions = dvui.box(@src(), .{}, .{ .expand = .horizontal, .gravity_y = 1, .padding = .all(0), .margin = .{ .y = 16 }, .background = false });
    defer actions.deinit();
    if (components.button(@src(), ap.save_and_leave, .{ .enabled = ui.canApply(store), .primary = true, .expand = true, .placement = .footer, .tag = "theme-navigation-save" })) ui.pending = .save_navigation;
    _ = dvui.spacer(@src(), .{ .min_size_content = .height(12) });
    if (components.button(@src(), ap.discard_changes, .{ .expand = true, .destructive = true, .placement = .footer, .tag = "theme-navigation-discard" })) ui.pending = .discard_navigation;
    _ = dvui.spacer(@src(), .{ .min_size_content = .height(12) });
    if (components.button(@src(), i18n.t().common.cancel, .{ .expand = true, .placement = .footer, .tag = "theme-navigation-cancel" })) ui.pending = .cancel_navigation;
}

test "dirty theme navigation preserves drafts and permits discard during shutdown" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var store = try config.Store.init(a, io, root);
    defer store.deinit();
    var ui = try Ui.init(a, io, store.snapshot().appearance);
    defer ui.deinit();
    ui.drawn = true;
    ui.draft.preset = .mist;
    ui.draft.background_color = appearance.palette(.mist).background;
    var pending: ?model.Msg = .{ .select_category = .settings };
    guardNavigation(&ui, &pending, &store);
    try std.testing.expect(pending == null and ui.navigation != null and ui.dirty());
    ui.pending = .cancel_navigation;
    finish(&ui, &store);
    try std.testing.expect(ui.navigation == null and ui.dirty());
    pending = .{ .select_category = .settings };
    guardNavigation(&ui, &pending, &store);
    ui.allow_mutations = false;
    ui.pending = .save_navigation;
    finish(&ui, &store);
    try std.testing.expectEqual(error.ShutdownInProgress, ui.failure.?);
    try std.testing.expectEqual(appearance.Preset.moss, store.snapshot().appearance.preset);
    try std.testing.expect(ui.dirty() and ui.navigation != null);
    ui.pending = .discard_navigation;
    finish(&ui, &store);
    try std.testing.expect(!ui.dirty() and ui.navigation == null);
    guardNavigation(&ui, &pending, &store);
    try std.testing.expectEqual(model.Category.settings, pending.?.select_category);
}

test "window close waits for theme save discard or cancellation" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var store = try config.Store.init(a, io, root);
    defer store.deinit();
    var ui = try Ui.init(a, io, store.snapshot().appearance);
    defer ui.deinit();
    ui.drawn = true;
    ui.draft.preset = .frost;
    try std.testing.expect(!guardClose(&ui) and ui.close_requested);
    ui.pending = .cancel_navigation;
    finish(&ui, &store);
    try std.testing.expect(ui.dirty() and !ui.close_requested and !takeClose(&ui));
    try std.testing.expect(!guardClose(&ui));
    ui.pending = .discard_navigation;
    finish(&ui, &store);
    try std.testing.expect(!ui.dirty() and takeClose(&ui) and !takeClose(&ui));
    ui.draft.preset = .mist;
    try std.testing.expect(!guardClose(&ui));
    ui.pending = .save_navigation;
    finish(&ui, &store);
    try std.testing.expect(!ui.dirty() and takeClose(&ui));
    try std.testing.expectEqual(appearance.Preset.mist, store.snapshot().appearance.preset);
}

test "live appearance draft never publishes until save and cancel restores the window" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var store = try config.Store.init(a, io, root);
    defer store.deinit();
    try store.update(.{});
    const before = try tmp.dir.readFileAlloc(io, ".vela/config.json", a, .limited(1024 * 1024));
    defer a.free(before);
    var ui = try Ui.init(a, io, store.snapshot().appearance);
    defer ui.deinit();
    ui.active = true;
    ui.draft.preset = .frost;
    ui.draft.panel_opacity = 75;
    ui.draft.panel_blur = 8;
    ui.edited();
    try std.testing.expectEqual(appearance.Preset.frost, visibleSettings(&ui, &store).preset);
    try std.testing.expectEqual(@as(u8, 8), visibleSettings(&ui, &store).panel_blur);
    try std.testing.expectEqual(appearance.Preset.moss, store.snapshot().appearance.preset);
    const after = try tmp.dir.readFileAlloc(io, ".vela/config.json", a, .limited(1024 * 1024));
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
    try execute(&ui, &store, .cancel);
    try std.testing.expect(!ui.dirty());
    try std.testing.expectEqual(appearance.Preset.moss, visibleSettings(&ui, &store).preset);
    try std.testing.expectEqual(@as(u8, 0), visibleSettings(&ui, &store).panel_blur);
    ui.draft.preset = .mist;
    ui.draft.panel_blur = 16;
    try execute(&ui, &store, .apply);
    try store.reconcile();
    try std.testing.expectEqual(appearance.Preset.mist, store.snapshot().appearance.preset);
    try std.testing.expectEqual(@as(u8, 16), store.snapshot().appearance.panel_blur);
}

test "wallpaper pixels survive palette saves and removals through deferred rendering" {
    const a = std.testing.allocator;
    const heap = std.heap.page_allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var store = try config.Store.init(a, io, root);
    defer store.deinit();
    const initial: appearance.Settings = .{ .background_mode = .image, .image_path = "retained-test.png" };
    try store.update(.{ .appearance = initial });
    const image = blk: {
        var pixels: [4][]dvui.Color.PMA = undefined;
        var allocated: usize = 0;
        errdefer for (pixels[0..allocated]) |slice| heap.free(slice);
        for (&pixels) |*slice| {
            slice.* = try heap.alloc(dvui.Color.PMA, 1);
            allocated += 1;
            slice.*[0] = .{ .r = 160, .g = 80, .b = 40, .a = 255 };
        }
        const bytes = try heap.dupe(u8, "retained image bytes");
        errdefer heap.free(bytes);
        const path = try heap.dupe(u8, initial.image_path.?);
        errdefer heap.free(path);
        const owned = try heap.create(background.Image);
        owned.* = .{ .bytes = bytes, .path = path, .width = 1, .height = 1, .pixels = pixels, .digest = @splat(0), .extension = "png" };
        break :blk owned;
    };
    defer image.release();
    var ui = try Ui.init(a, io, initial);
    defer ui.deinit();
    try ui.preview_image.adopt(image, initial.image_path.?);
    try ui.applied_image.adopt(image, initial.image_path.?);
    ui.drawn = true;
    beginFrame(&ui, &store);
    try std.testing.expectEqual(@as(usize, 5), image.refs);
    for (appearance.presets) |preset| {
        ui.draft.preset = preset;
        ui.draft.background_color = appearance.palette(preset).background;
        try std.testing.expectEqual(appearance.BackgroundMode.image, visibleSettings(&ui, &store).background_mode);
        try std.testing.expectEqualStrings(initial.image_path.?, visibleSettings(&ui, &store).image_path.?);
        try std.testing.expectEqual(@as(u8, 160), ui.frame_images[0].?.pixels[0][0].r);
    }
    try execute(&ui, &store, .apply);
    try std.testing.expectEqual(@as(usize, 5), image.refs);
    try execute(&ui, &store, .remove_image);
    try std.testing.expectEqual(@as(usize, 4), image.refs);
    try std.testing.expectEqual(@as(u8, 160), ui.frame_images[0].?.pixels[0][0].r);
    ui.releaseFrameImages();
    try std.testing.expectEqual(@as(usize, 2), image.refs);
}

test "dynamic background color source auto-seeds from image and persists" {
    const a = std.testing.allocator;
    const heap = std.heap.page_allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var store = try config.Store.init(a, io, root);
    defer store.deinit();
    var ui = try Ui.init(a, io, store.snapshot().appearance);
    defer ui.deinit();

    // Solid mode dynamic color uses background_color as seed.
    ui.active = true;
    ui.draft.color_source = .background;
    ui.draft.dynamic_style = .expressive;
    ui.draft.dynamic_tone = .light;
    ui.draft.background_color = 0x2A6DF4;
    try std.testing.expect(ui.dirty());
    try std.testing.expectEqual(@as(u32, 0x2A6DF4), visibleSettings(&ui, &store).effectiveSeedColor());
    try std.testing.expect(!visibleSettings(&ui, &store).isDark());

    // Image mode auto-seeds from extracted_colors when switching into image mode.
    const image = blk: {
        const p0 = try heap.alloc(dvui.Color.PMA, 1);
        errdefer heap.free(p0);
        p0[0] = .{ .r = 220, .g = 80, .b = 40, .a = 255 };
        const bytes = try heap.dupe(u8, "seed image bytes");
        errdefer heap.free(bytes);
        const path = try heap.dupe(u8, "seed-test.png");
        errdefer heap.free(path);
        const owned = try heap.create(background.Image);
        owned.* = .{
            .bytes = bytes,
            .path = path,
            .width = 1,
            .height = 1,
            .pixels = .{ p0, &.{}, &.{}, &.{} },
            .digest = @splat(0),
            .extension = "png",
            .extracted_colors = .{ .items = .{ 0xDC5028, 0x3388EE, 0, 0, 0, 0 }, .len = 2 },
        };
        break :blk owned;
    };
    defer image.release();
    try ui.preview_image.adopt(image, "seed-test.png");
    ui.draft.background_mode = .image;
    ui.draft.image_path = try a.dupe(u8, "seed-test.png");
    ui.syncSeedFromPreview(false);
    try std.testing.expectEqual(@as(u32, 0xDC5028), ui.draft.dynamic_seed_color);

    // Selecting the second extracted swatch persists cleanly.
    ui.draft.dynamic_seed_color = 0x3388EE;
    try execute(&ui, &store, .apply);
    try store.reconcile();
    const saved = store.snapshot().appearance;
    try std.testing.expectEqual(appearance.ColorSource.background, saved.color_source);
    try std.testing.expectEqual(appearance.DynamicStyle.expressive, saved.dynamic_style);
    try std.testing.expectEqual(appearance.DynamicTone.light, saved.dynamic_tone);
    try std.testing.expectEqual(@as(u32, 0x3388EE), saved.dynamic_seed_color);
}
