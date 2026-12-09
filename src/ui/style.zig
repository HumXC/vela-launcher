//! Shared Vela design tokens. Widgets own layout and behavior.
const std = @import("std");
const dvui = @import("dvui");
const appearance = @import("../core/appearance.zig");
const dynamic_palette = @import("dynamic_palette.zig");

pub const Palette = struct {
    background: dvui.Color,
    surface: dvui.Color,
    inset: dvui.Color,
    sidebar: dvui.Color,
    selected_surface: dvui.Color,
    pressed_surface: dvui.Color,
    outline: dvui.Color,
    control_outline: dvui.Color,
    foreground: dvui.Color,
    muted: dvui.Color,
    accent: dvui.Color,
    accent_border: dvui.Color,
    on_accent: dvui.Color,
    selected_text: dvui.Color,
    success: dvui.Color,
    danger: dvui.Color,
    warning: dvui.Color,
    transparent: dvui.Color,
    signal_inactive: dvui.Color,
    log_match: dvui.Color,
    log_fatal: dvui.Color,

    pub fn fromSettings(settings: appearance.Settings) Palette {
        const source = dynamic_palette.resolve(settings);
        var result: Palette = undefined;
        inline for (@typeInfo(Palette).@"struct".field_names) |name| {
            if (comptime std.mem.eql(u8, name, "transparent")) {
                @field(result, name) = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
            } else {
                @field(result, name) = rgb(@field(source, name));
            }
        }
        if (settings.color_source == .preset or settings.background_mode == .solid) {
            result.background = rgb(settings.background_color);
        }
        inline for (.{ "surface", "inset", "sidebar" }) |name| {
            @field(result, name) = materialColor(@field(result, name), settings.panel_opacity, .control);
        }
        result.selected_surface = materialColor(result.selected_surface, settings.panel_opacity, .selected);
        result.log_match = materialColor(result.log_match, settings.panel_opacity, .selected);
        result.pressed_surface = materialColor(result.pressed_surface, settings.panel_opacity, .panel);
        return result;
    }
};

pub fn rgb(value: u32) dvui.Color {
    return .{ .r = @truncate(value >> 16), .g = @truncate(value >> 8), .b = @truncate(value), .a = 255 };
}

/// Nested surfaces use less tint than the panel behind them. Foreground colors
/// stay opaque; selected and pressed fills add contrast without a solid patch.
pub const Material = enum { panel, control, selected };

pub fn materialColor(base: dvui.Color, percent: u8, material: Material) dvui.Color {
    const opacity = @as(f32, @floatFromInt(@min(percent, 100))) / 100;
    const control = opacity * (0.4 + 0.6 * opacity);
    const alpha = switch (material) {
        .panel => opacity,
        .selected => (control + opacity) / 2,
        .control => control,
    };
    var result = base;
    result.a = @intFromFloat(@round(@as(f32, @floatFromInt(base.a)) * alpha));
    return result;
}

test "panel opacity keeps foregrounds solid and nested surfaces light" {
    for (appearance.presets) |preset| {
        const full_opacity = Palette.fromSettings(.{ .preset = preset });
        for ([_]u8{ 10, 60, 80, 100 }) |percent| {
            const actual = Palette.fromSettings(.{ .preset = preset, .panel_opacity = percent });
            inline for (.{ "background", "foreground", "muted", "accent", "accent_border", "on_accent", "selected_text", "outline", "control_outline", "success", "danger", "warning" }) |name| {
                try std.testing.expectEqual(@field(full_opacity, name), @field(actual, name));
            }
            inline for (.{ "surface", "inset", "sidebar", "selected_surface", "pressed_surface", "log_match" }) |name| {
                const before = @field(full_opacity, name);
                const after = @field(actual, name);
                try std.testing.expectEqual(before.r, after.r);
                try std.testing.expectEqual(before.g, after.g);
                try std.testing.expectEqual(before.b, after.b);
                if (percent == 100) try std.testing.expectEqual(before, after);
            }
            if (percent < 100) {
                try std.testing.expect(actual.surface.a < actual.selected_surface.a);
                try std.testing.expect(actual.selected_surface.a < actual.pressed_surface.a);
                const panel = @as(f32, @floatFromInt(percent)) / 100;
                const nested = @as(f32, @floatFromInt(actual.surface.a)) / 255;
                try std.testing.expect(nested < panel);
            }
            try std.testing.expectEqual(actual.selected_surface.a, actual.log_match.a);
            try std.testing.expectEqual(@as(u8, 0), actual.transparent.a);
        }
    }
}

pub var colors: Palette = Palette.fromSettings(.{});

pub const typography = struct {
    pub const body: f32 = 16;
    pub const heading: f32 = 18;
    pub const title: f32 = 24;
    pub const caption: f32 = 14;
    pub const mono: f32 = 15;
    pub const avatar: f32 = 20;
    pub const code = title;
    pub const path = caption;
    pub const body_line_height: f32 = 1.5;
    pub const mono_line_height: f32 = 1.4;
};

/// Gaps are owned by the container, not added again by its final child.
pub const spacing = struct {
    pub const detail_gap: f32 = 4;
    pub const row_gap: f32 = 8;
    pub const card_gap: f32 = 16;
    pub const group_gap: f32 = 16;
    pub const page_title_gap: f32 = 24;
    pub const section_gap = group_gap;
    pub const section_label_gap = row_gap;
    pub const field_gap: f32 = 24;
    pub const field_label_gap = row_gap;
    pub const compact_field_gap = row_gap;
    pub const compact_label_gap = detail_gap;
    pub const action_gap = row_gap;
    pub const footer_gap = card_gap;
    pub const page_margin = group_gap;
    pub const panel_padding: f32 = 24;
    pub const panel_compact_padding: f32 = 16;
    pub const modal_padding: f32 = 24;
    pub const list_row_padding: f32 = 12;
    pub const tooltip_padding: f32 = 6;
    pub const page_padding = 2 * group_gap;
    pub const control_padding_x = card_gap;
    pub const control_padding_y = row_gap;
    pub const sidebar_padding = page_title_gap;
    pub const sidebar_header_gap = row_gap;
    pub const sidebar_action_gap = row_gap;
    pub const sidebar_separator_before = detail_gap;
    pub const sidebar_separator_after = row_gap;
    pub const sidebar_footer_gap = row_gap;
};

pub const dialogs = struct {
    pub const width: f32 = 620;
    pub const padding: f32 = 24;
    pub const title_height: f32 = 36;
    pub const title_gap: f32 = 20;
    pub const footer_gap: f32 = 24;
    pub const action_gap: f32 = 16;
    pub const action_width: f32 = 160;
    pub const three_action_width: f32 = 180;
    pub const task_action_width: f32 = 176;
    pub const account_height: f32 = 256;
    pub const microsoft_account_height: f32 = 424;
    pub const error_height: f32 = 48;
    pub const account_confirm_height: f32 = 248;
    pub const sign_out_height: f32 = 288;
    pub const device_code_height: f32 = 428;
    pub const device_wait_height: f32 = 476;
    pub const instance_delete_height: f32 = 380;
    pub const instance_delete_task_height: f32 = 248;
    pub const instance_delete_task_error_height: f32 = 320;
    pub const unsaved_height: f32 = 244;
    pub const task_height: f32 = 576;
    pub const task_failed_height: f32 = 528;
    pub const java_delete_height: f32 = 348;
    pub const server_delete_height: f32 = 224;
    pub const server_binding_height: f32 = 224;
    pub const world_copy_height: f32 = 604;
    pub const world_restore_height: f32 = 540;
    pub const world_folder_height: f32 = 536;
    pub const world_rename_height: f32 = 496;
    pub const world_delete_height: f32 = 496;
    pub const shutdown_height: f32 = 412;
};

pub const sizing = struct {
    pub const control_height: f32 = 48;
    pub const button_min_width: f32 = 144;
    pub const numeric_entry_width: f32 = 240;
    pub const footer_width: f32 = 144;
    pub const list_action_width: f32 = 120;
    pub const home_launch_width: f32 = 176;
    pub const icon_button: f32 = 48;
    pub const compact_icon_button: f32 = 32;
    pub const task_icon_button = compact_icon_button;
    pub const icon: f32 = 24;
    pub const sidebar_icon: f32 = 24;
    pub const compact_icon: f32 = 16;
    pub const control_border: f32 = 1;
    pub const selected_border: f32 = 1;
    pub const control_padding_x = spacing.control_padding_x;
    pub const control_padding_y = spacing.control_padding_y;
    pub const panel_padding = spacing.panel_padding;
    pub const panel_compact_padding = spacing.panel_compact_padding;
    pub const selection_diameter: f32 = 20;
    pub const selection_icon: f32 = 14;
    pub const selection_padding: f32 = 3;
    pub const selection_radius = selection_diameter / 2;
    pub const checkbox: f32 = 24;
    pub const switch_width: f32 = 44;
    pub const switch_height: f32 = 24;
    pub const switch_knob: f32 = 18;
    pub const switch_inset: f32 = 3;
    pub const loading_diameter: f32 = 20;
    pub const row_gap = spacing.row_gap;
    pub const card_gap = spacing.card_gap;
    pub const group_gap = spacing.group_gap;
    pub const sidebar_padding = spacing.sidebar_padding;
    pub const sidebar_header_gap = spacing.sidebar_header_gap;
    pub const sidebar_action_gap = spacing.sidebar_action_gap;
    pub const sidebar_separator_before = spacing.sidebar_separator_before;
    pub const sidebar_separator_after = spacing.sidebar_separator_after;
    pub const sidebar_footer_gap = spacing.sidebar_footer_gap;
};

pub const layout = struct {
    pub const sidebar_panel_width: f32 = 264;
    pub const sidebar_width = sidebar_panel_width + spacing.page_margin;
    pub const sidebar_min: f32 = 260;
    pub const sidebar_max: f32 = 500;
    pub const instance_sidebar_max: f32 = 400;
    pub const minimum_main: f32 = 280;
    pub const compact_height: f32 = 480;
    pub const compact_page_height: f32 = 540;
    pub const compact_page_width: f32 = 900;
    pub const resources_breakpoint: f32 = 700;
    pub const form_columns_breakpoint: f32 = 600;
    pub const memory_share: f32 = 0.6;
    pub const modal_width: f32 = 620;
    pub const compact_modal_padding: f32 = 12;
    pub const picker_columns: usize = 3;
    pub const picker_min_width: f32 = 320;
    pub const account_columns: usize = 2;
    pub const account_min_width: f32 = 360;
    pub const world_min_width: f32 = 380;
    pub const world_compact_width: f32 = 400;
    pub const world_compact_actions_width: f32 = 360;
    pub const recovery_compact_height: f32 = 96;
    pub const recovery_min_height: f32 = 160;
    pub const recovery_max_height: f32 = 240;
    pub const recovery_height_share: f32 = 0.35;
};

pub const cards = struct {
    pub const account_height: f32 = 96;
    pub const game_height: f32 = 80;
    pub const server_height: f32 = 96;
    pub const world_height: f32 = 128;
    pub const version_height: f32 = 64;
    pub const version_gap: f32 = 12;
    pub const version_padding_y: f32 = 12;
    pub const avatar: f32 = 48;
    pub const sidebar_account_height: f32 = 72;
    pub const sidebar_account_padding_x: f32 = 12;
    pub const sidebar_account_padding_y: f32 = 8;
    pub const sidebar_account_text_gap: f32 = 4;
    pub const sidebar_account_gap: f32 = 12;
    pub const sidebar_identity_gap: f32 = 24;
    pub const world_preview: f32 = 80;
    pub const management_height: f32 = 156;
    pub const management_content_height = management_height - 2 * spacing.panel_padding;
    pub const management_icon: f32 = 32;
    pub const management_icon_gap: f32 = 20;
    pub const disclosure_height: f32 = 36;
    pub const disclosure_top: f32 = 8;
    pub const disclosure_gap: f32 = 8;
    pub const picker_gap: f32 = 12;
};

pub const feedback = struct {
    pub const tooltip_delay_us: i32 = 600_000;
    pub const tooltip_gap: f32 = 8;
    pub const progress_height: f32 = 6;
    pub const compact_progress_height: f32 = 4;
    pub const log_row_height: f32 = 24;
};
