//! Shared "同步设置" disclosure panel for ordinary instance creation and modpack installation.
const std = @import("std");
const dvui = @import("dvui");
const config = @import("../core/config.zig");
const game_presets = @import("../core/game_presets.zig");
const components = @import("components.zig");
const theme = @import("theme.zig");
const i18n = @import("i18n.zig");

const R = dvui.Rect;
const fmt = components.fmt;

pub const State = struct {
    expanded: bool = false,
    /// 0 = 不同步, 1 = 从其他实例同步, 2 = 使用预设
    mode: usize = 0,
    instance_index: usize = 0,
    preset_index: usize = 0,

    pub fn reset(self: *State) void {
        self.* = .{};
    }

    pub fn selectedSource(self: *const State, doc: *const config.Document, presets: ?*const game_presets.Store) ?game_presets.SyncSource {
        const preset_list = if (presets) |store| store.presets() else &.{};
        return switch (self.mode) {
            1 => if (doc.instances.len > 0)
                .{ .instance = doc.instances[@min(self.instance_index, doc.instances.len - 1)].id }
            else
                null,
            2 => if (preset_list.len > 0)
                .{ .preset = preset_list[@min(self.preset_index, preset_list.len - 1)].id }
            else
                null,
            else => null,
        };
    }
};

pub fn draw(
    src: std.builtin.SourceLocation,
    state: *State,
    doc: *const config.Document,
    presets: ?*const game_presets.Store,
    enabled: bool,
    tag_prefix: []const u8,
) void {
    const preset_list = if (presets) |store| store.presets() else &.{};
    const has_instances = doc.instances.len > 0;
    const has_presets = preset_list.len > 0;
    const active = state.selectedSource(doc, presets) != null;
    const title = if (active) i18n.t().game_options.sync_title_active else i18n.t().game_options.sync_title;

    const panel = components.disclosurePanel(src, fmt("{s}-options-sync", .{tag_prefix}), title, &state.expanded, .{
        .tag = fmt("{s}-options-sync-panel", .{tag_prefix}),
        .margin = .{ .h = theme.spacing.group_gap },
    });
    defer panel.deinit();
    if (!state.expanded) return;

    if (!has_instances and !has_presets) {
        components.textBlock(@src(), i18n.t().game_options.sync_empty_hint, .{
            .font = theme.captionFont(),
            .color_text = .{ .color = theme.colors.muted },
        });
        return;
    }

    const side_by_side = panel.data().contentRect().w >= 420;
    const row = dvui.box(@src(), .{ .dir = if (side_by_side) .horizontal else .vertical, .equal_space = side_by_side }, .{
        .expand = .horizontal,
        .max_size_content = .width(0),
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer row.deinit();

    // First dropdown: 不同步 / 从其他实例同步 / 使用预设
    {
        const col = dvui.box(@src(), .{}, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = if (side_by_side) .{ .w = theme.spacing.field_gap / 2 } else .{ .h = theme.spacing.field_gap },
            .background = false,
        });
        defer col.deinit();
        const g = i18n.t().game_options;
        components.fieldLabel(@src(), g.sync_mode);
        const mode_labels = [_][]const u8{ g.sync_mode_none, g.sync_mode_instance, g.sync_mode_preset };
        if (state.mode >= mode_labels.len) state.mode = 0;
        const opts: dvui.Options = .{
            .tag = fmt("{s}-options-sync-mode", .{tag_prefix}),
            .expand = .horizontal,
            .max_size_content = .width(0),
            .margin = R.all(0),
        };
        if (enabled) {
            _ = components.dropdown(@src(), g.sync_mode, &mode_labels, .{ .choice = &state.mode }, .{}, opts);
        } else {
            _ = components.disabledDropdown(@src(), mode_labels[state.mode], opts);
        }
    }

    // Second dropdown: instances or presets depending on mode
    {
        const col = dvui.box(@src(), .{}, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = .{ .x = if (side_by_side) theme.spacing.field_gap / 2 else 0 },
            .background = false,
        });
        defer col.deinit();
        components.fieldLabel(@src(), if (state.mode == 2) i18n.t().game_options.choose_preset else i18n.t().game_options.choose_instance);
        const opts: dvui.Options = .{
            .tag = fmt("{s}-options-sync-target", .{tag_prefix}),
            .expand = .horizontal,
            .max_size_content = .width(0),
            .margin = R.all(0),
        };
        const arena = dvui.currentWindow().arena();
        switch (state.mode) {
            0 => {
                _ = components.disabledDropdown(@src(), i18n.t().game_options.sync_mode_none, opts);
            },
            1 => {
                if (!has_instances) {
                    _ = components.disabledDropdown(@src(), i18n.t().common.unavailable, opts);
                } else {
                    if (state.instance_index >= doc.instances.len) state.instance_index = 0;
                    const labels = arena.alloc([]const u8, doc.instances.len) catch return;
                    for (doc.instances, 0..) |inst, i| labels[i] = inst.name;
                    if (enabled) {
                        _ = components.dropdown(@src(), i18n.t().game_options.choose_instance, labels, .{ .choice = &state.instance_index }, .{}, opts);
                    } else {
                        _ = components.disabledDropdown(@src(), labels[state.instance_index], opts);
                    }
                }
            },
            2 => {
                if (!has_presets) {
                    _ = components.disabledDropdown(@src(), i18n.t().common.unavailable, opts);
                } else {
                    if (state.preset_index >= preset_list.len) state.preset_index = 0;
                    const labels = arena.alloc([]const u8, preset_list.len) catch return;
                    for (preset_list, 0..) |preset, i| labels[i] = preset.name;
                    if (enabled) {
                        _ = components.dropdown(@src(), i18n.t().game_options.choose_preset, labels, .{ .choice = &state.preset_index }, .{}, opts);
                    } else {
                        _ = components.disabledDropdown(@src(), labels[state.preset_index], opts);
                    }
                }
            },
            else => {
                _ = components.disabledDropdown(@src(), i18n.t().game_options.sync_mode_none, opts);
            },
        }
    }
}
