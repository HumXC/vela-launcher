const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const config = @import("../core/config.zig");

pub const Language = config.Language;
pub const ResolvedLanguage = enum { zh_cn, en_us };

pub const Common = struct {
    cancel: []const u8,
    save: []const u8,
    confirm: []const u8,
    close: []const u8,
    back: []const u8,
    home: []const u8,
    more: []const u8,
    empty_feature: []const u8,
    restore: []const u8,
    loading: []const u8,
    unavailable: []const u8,
    delete: []const u8,
    copied: []const u8,
    dismiss_notice: []const u8,
    notice_status: []const u8,
    view_details: []const u8,
    favorite: []const u8,
    unfavorite: []const u8,
    selected: []const u8,
    vanilla: []const u8,
    running: []const u8,
    running_suffix: []const u8,
    signal_unknown: []const u8,
    signal_good: []const u8,
    signal_fair: []const u8,
    signal_poor: []const u8,
    offline: []const u8,
    player_avatar: []const u8,
    resize_sidebar: []const u8,
};

pub const Nav = struct {
    home: []const u8,
    more: []const u8,
    game: []const u8,
    settings: []const u8,
    theme: []const u8,
    instances: []const u8,
    resources: []const u8,
    worlds: []const u8,
    java: []const u8,
    servers: []const u8,
    favorites: []const u8,
    game_options: []const u8,
    game_logs: []const u8,
    worlds_short: []const u8,
    back_home: []const u8,
    back_more: []const u8,
    back_players: []const u8,
    back_versions: []const u8,
    back_world_picker: []const u8,
    back_instances: []const u8,
    back_java: []const u8,
    back_servers: []const u8,
    back_logs: []const u8,
    back_worlds: []const u8,
    back_mods: []const u8,
    back_favorites: []const u8,
    back_game_options: []const u8,
};

pub const Home = struct {
    choose_player: []const u8,
    choose_version: []const u8,
    game_version: []const u8,
    no_players: []const u8,
    start: []const u8,
    start_game: []const u8,
    player_list: []const u8,
    version_list: []const u8,
    current: []const u8,
    ready: []const u8,
    choose_game: []const u8,
    launching: []const u8,
    running: []const u8,
    offline_account: []const u8,
    resume_task_failed: []const u8,
    launch_failed_title: []const u8,
    launch_err_no_instance: []const u8,
    launch_err_no_account: []const u8,
    launch_err_login_required: []const u8,
    launch_err_java_delete_busy: []const u8,
    launch_err_install_in_progress: []const u8,
    launch_err_instance_running: []const u8,
    launch_err_busy: []const u8,
    launch_err_server_mismatch: []const u8,
    launch_err_fmt: []const u8,
    launch_err_fallback: []const u8,
    java_locked_hint: []const u8,
    servers_locked_hint: []const u8,
    world_autostart_unsupported: []const u8,
};

pub const Settings = struct {
    title: []const u8,
    language: []const u8,
    language_system: []const u8,
    language_zh_cn: []const u8,
    language_en_us: []const u8,
    default_memory: []const u8,
    download_connections: []const u8,
    after_launch: []const u8,
    hide_launcher: []const u8,
    keep_open: []const u8,
    after_exit: []const u8,
    restore_launcher: []const u8,
    exit_launcher: []const u8,
    microsoft_client_id: []const u8,
    curseforge_terms: []const u8,
    curseforge_api_key: []const u8,
    save_key: []const u8,
    configured: []const u8,
    remove_api_key: []const u8,
    recover_credentials: []const u8,
    key_invalid_chars: []const u8,
    key_too_long: []const u8,
    confirm_remove_key_prompt: []const u8,
    confirm_remove_key: []const u8,
    cancel_remove: []const u8,
    cleanup_pending: []const u8,
    recovery_required: []const u8,
    publication_pending: []const u8,
    credentials_busy: []const u8,
    credentials_failed_title: []const u8,
    curseforge_unavailable_title: []const u8,
    save_failed_title: []const u8,
    invalid_memory: []const u8,
    invalid_connections: []const u8,
    invalid_client_id: []const u8,
    save_failed: []const u8,
    err_invalid_key: []const u8,
    err_credentials_unavailable: []const u8,
    err_confirmation_required: []const u8,
    err_no_recovery_required: []const u8,
    err_recovery_required: []const u8,
    reset_field: []const u8,
};

pub const Tasks = struct {
    title: []const u8,
    idle: []const u8,
    active_count: []const u8,
    tab_active: []const u8,
    tab_failed: []const u8,
    collapse_drawer: []const u8,
    expand_drawer: []const u8,
    clear_finished: []const u8,
    empty: []const u8,
    section_active: []const u8,
    section_finished: []const u8,
    state_queued: []const u8,
    state_running: []const u8,
    state_paused: []const u8,
    state_canceling: []const u8,
    state_canceled: []const u8,
    state_succeeded: []const u8,
    state_failed: []const u8,
    stage_queued: []const u8,
    stage_metadata: []const u8,
    stage_downloading: []const u8,
    stage_verifying: []const u8,
    stage_extracting: []const u8,
    stage_installing: []const u8,
    stage_scanning: []const u8,
    stage_backing_up: []const u8,
    stage_restoring: []const u8,
    stage_copying: []const u8,
    stage_launching: []const u8,
    stage_playing: []const u8,
    stage_finalizing: []const u8,
    cancel_task: []const u8,
    abandon_task: []const u8,
    view_logs: []const u8,
    resume_task: []const u8,
    pause_task: []const u8,
    dismiss_record: []const u8,
    dismiss_notice: []const u8,
    open_instance: []const u8,
    stop_game: []const u8,
    paused_hint: []const u8,
    failed_reason: []const u8,
    unknown_error: []const u8,
    section_heading: []const u8,
    no_tasks: []const u8,
};

pub const Errors = struct {
    cancelled: []const u8,
    out_of_memory: []const u8,
    busy: []const u8,
    file_picker_unavailable: []const u8,
    provider_disabled: []const u8,
    timed_out: []const u8,
    network_interrupted: []const u8,
    name_resolution_failed: []const u8,
    http_status: []const u8,
    access_denied: []const u8,
    no_space_left: []const u8,
    size_mismatch: []const u8,
    hash_mismatch: []const u8,
    invalid_instance_name: []const u8,
    instance_already_exists: []const u8,
    recovery_required: []const u8,
    protected_path: []const u8,
    operation_failed: []const u8,
};

pub const App = struct {
    quitting_title: []const u8,
    quitting_picker_hint: []const u8,
};

pub const GameSelection = struct {
    title: []const u8,
    select_failed: []const u8,
    instances_section: []const u8,
    no_instances: []const u8,
    servers_section: []const u8,
    no_servers: []const u8,
    locked_hint: []const u8,
};

pub const Shutdown = struct {
    title: []const u8,
    keep_open: []const u8,
    pause_and_quit: []const u8,
    cancel_ops_and_quit: []const u8,
    cancel_install_and_quit: []const u8,
    single_prompt: []const u8,
    multi_prompt: []const u8,
    idle_prompt: []const u8,
    hint_can_pause: []const u8,
    hint_cannot_pause: []const u8,
    op_instance_install: []const u8,
    op_java_install: []const u8,
    op_pack_install: []const u8,
    op_pack_update: []const u8,
    op_mod_install: []const u8,
    op_resourcepack_install: []const u8,
    op_shader_install: []const u8,
    op_save_backup: []const u8,
    op_save_copy: []const u8,
    op_save_restore: []const u8,
};

pub const Proxy = struct {
    title: []const u8,
    mode_direct: []const u8,
    mode_system: []const u8,
    mode_manual: []const u8,
    protocol: []const u8,
    host: []const u8,
    port: []const u8,
    username: []const u8,
    password: []const u8,
    password_entry: []const u8,
    password_invalid: []const u8,
    bypass: []const u8,
    remove_password: []const u8,
    update_password: []const u8,
    retry_save: []const u8,
    test_connection: []const u8,
    redetect: []const u8,
    cancel_op: []const u8,
    recovery_hint: []const u8,
    recover_btn: []const u8,
    test_proxied: []const u8,
    test_direct: []const u8,
    draft_stale: []const u8,
    err_port: []const u8,
    err_address: []const u8,
    err_username: []const u8,
    err_auth_incomplete: []const u8,
    err_creds_need_update: []const u8,
    err_password: []const u8,
    err_busy: []const u8,
    err_recovery_required: []const u8,
    err_unavailable: []const u8,
    err_denied: []const u8,
    err_not_found: []const u8,
    err_generic: []const u8,
    phase_testing: []const u8,
    phase_detecting: []const u8,
    phase_cleaning: []const u8,
    phase_connected: []const u8,
    phase_detected: []const u8,
    phase_no_system_proxy: []const u8,
    phase_cancelled: []const u8,
    phase_recovery_committed: []const u8,
    phase_recovery_unconfirmed: []const u8,
    phase_failed_detection: []const u8,
    phase_failed_connection: []const u8,
    phase_failed_credentials: []const u8,
    phase_failed_settings: []const u8,
    source_none: []const u8,
    source_env: []const u8,
    source_windows: []const u8,
    source_macos: []const u8,
    source_gnome: []const u8,
    source_kde: []const u8,
    source_manual: []const u8,
    source_explicit: []const u8,
};

pub const Appearance = struct {
    title: []const u8,
    live_preview_hint: []const u8,
    failed_title: []const u8,
    restore_defaults: []const u8,
    save_theme: []const u8,
    color_scheme: []const u8,
    source_preset: []const u8,
    source_background: []const u8,
    extracted_seed: []const u8,
    seed_fallback: []const u8,
    extracting_seed: []const u8,
    choose_bg_first: []const u8,
    current_seed: []const u8,
    following_solid_bg: []const u8,
    tone: []const u8,
    tone_dark: []const u8,
    tone_light: []const u8,
    dynamic_style: []const u8,
    preset_moss: []const u8,
    preset_mist: []const u8,
    preset_graphite: []const u8,
    preset_sunset: []const u8,
    preset_violet: []const u8,
    preset_frost: []const u8,
    style_tonal_spot: []const u8,
    style_vibrant: []const u8,
    style_expressive: []const u8,
    style_fidelity: []const u8,
    style_content: []const u8,
    style_neutral: []const u8,
    style_monochrome: []const u8,
    style_rainbow: []const u8,
    style_fruit_salad: []const u8,
    background: []const u8,
    bg_solid: []const u8,
    bg_image: []const u8,
    bg_color_hex: []const u8,
    bg_color_invalid: []const u8,
    bg_image_label: []const u8,
    bg_image_thumb: []const u8,
    bg_image_error_title: []const u8,
    bg_image_processing: []const u8,
    choose_image: []const u8,
    replace_image: []const u8,
    remove_image: []const u8,
    retry_image: []const u8,
    bg_image_limits: []const u8,
    image_layout: []const u8,
    layout_fill: []const u8,
    layout_fit: []const u8,
    layout_stretch: []const u8,
    bg_blur: []const u8,
    blur_off: []const u8,
    blur_light: []const u8,
    blur_medium: []const u8,
    blur_strong: []const u8,
    bg_dimming: []const u8,
    ui_details: []const u8,
    corner_radius: []const u8,
    radius_square: []const u8,
    radius_small: []const u8,
    radius_default: []const u8,
    radius_large: []const u8,
    panel_opacity: []const u8,
    panel_blur: []const u8,
    panel_blur_hint: []const u8,
    err_too_large: []const u8,
    err_invalid_image: []const u8,
    err_not_found: []const u8,
    err_access_denied: []const u8,
    err_no_space: []const u8,
    err_shutdown: []const u8,
    err_generic: []const u8,
    picker_title: []const u8,
    unsaved_title: []const u8,
    unsaved_body: []const u8,
    save_and_leave: []const u8,
    discard_changes: []const u8,
};

pub const Accounts = struct {
    title: []const u8,
    edit_account: []const u8,
    add_account: []const u8,
    op_failed_title: []const u8,
    cancel_op: []const u8,
    empty: []const u8,
    kind_offline: []const u8,
    kind_microsoft: []const u8,
    cleanup_pending: []const u8,
    retry_cleanup: []const u8,
    save_incomplete: []const u8,
    retry_save: []const u8,
    modal_add: []const u8,
    modal_edit_ms: []const u8,
    modal_edit_offline: []const u8,
    sign_out: []const u8,
    offline_login: []const u8,
    microsoft_login: []const u8,
    username_or_email: []const u8,
    username: []const u8,
    refresh_login: []const u8,
    selection_changed_hint: []const u8,
    account_missing_hint: []const u8,
    confirm_sign_out_title: []const u8,
    confirm_delete_title: []const u8,
    confirm_sign_out_prompt: []const u8,
    confirm_delete_prompt: []const u8,
    confirm_sign_out_desc: []const u8,
    confirm_delete_desc: []const u8,
    account_missing: []const u8,
    device_wait_title: []const u8,
    device_code_title: []const u8,
    device_instructions: []const u8,
    device_countdown: []const u8,
    copy_code: []const u8,
    reopen_verification: []const u8,
    open_verification: []const u8,
    retry_save_account: []const u8,
    login_failed_title: []const u8,
    retry_login: []const u8,
    phase_idle: []const u8,
    phase_starting: []const u8,
    phase_device_pending: []const u8,
    phase_slow_down: []const u8,
    phase_refreshing: []const u8,
    phase_authenticated: []const u8,
    phase_signing_out: []const u8,
    phase_cleanup: []const u8,
    phase_cancelled: []const u8,
    phase_expired: []const u8,
    phase_failed: []const u8,
    err_selection_changed: []const u8,
    err_editor_required: []const u8,
    err_busy: []const u8,
    err_invalid_name: []const u8,
    err_duplicate_uuid: []const u8,
    err_not_found: []const u8,
    err_unconfigured: []const u8,
    err_open_verification: []const u8,
    err_relogin_required: []const u8,
    err_cred_store_unavailable: []const u8,
};

pub const Catalog = struct {
    common: Common,
    nav: Nav,
    home: Home,
    settings: Settings,
    tasks: Tasks,
    errors: Errors,
    app: App,
    game_selection: GameSelection,
    shutdown: Shutdown,
    proxy: Proxy,
    appearance: Appearance,
    accounts: Accounts,
};

const zh_cn_catalog = @import("i18n/zh_cn.zig").catalog;
const en_us_catalog = @import("i18n/en_us.zig").catalog;

var configured_language: Language = .system;
var resolved_language: ResolvedLanguage = .zh_cn;
var active_catalog: *const Catalog = &zh_cn_catalog;
var system_cached: ?ResolvedLanguage = null;

pub fn t() *const Catalog {
    return active_catalog;
}

pub fn active() ResolvedLanguage {
    return resolved_language;
}

pub fn configured() Language {
    return configured_language;
}

pub fn set(language: Language) void {
    configured_language = language;
    const next: ResolvedLanguage = switch (language) {
        .system => detectSystemLanguage(),
        .zh_cn => .zh_cn,
        .en_us => .en_us,
    };
    resolved_language = next;
    active_catalog = switch (next) {
        .zh_cn => &zh_cn_catalog,
        .en_us => &en_us_catalog,
    };
}

pub fn parseLocale(locale: []const u8) ResolvedLanguage {
    const trimmed = std.mem.trim(u8, locale, " \t\r\n");
    if (trimmed.len >= 2 and std.ascii.eqlIgnoreCase(trimmed[0..2], "zh")) return .zh_cn;
    return .en_us;
}

fn detectSystemLanguage() ResolvedLanguage {
    if (builtin.is_test) return .zh_cn;
    if (system_cached) |cached| return cached;
    const detected: ResolvedLanguage = switch (builtin.os.tag) {
        .windows => blk: {
            const kernel32 = struct {
                extern "kernel32" fn GetUserDefaultUILanguage() callconv(.winapi) u16;
            };
            const lang_id = kernel32.GetUserDefaultUILanguage();
            // Primary language ID 0x04 = LANG_CHINESE
            break :blk if ((lang_id & 0x03ff) == 0x04) .zh_cn else .en_us;
        },
        else => blk: {
            for ([_][:0]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" }) |name| {
                if (std.c.getenv(name)) |raw| {
                    const value = std.mem.span(raw);
                    if (value.len > 0) break :blk parseLocale(value);
                }
            }
            break :blk .en_us;
        },
    };
    system_cached = detected;
    return detected;
}

/// Formats a runtime translation template with named `{key}` placeholders using
/// the provided allocator. Supports arbitrary placeholder order across locales.
pub fn fmtAlloc(a: std.mem.Allocator, template: []const u8, args: anytype) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < template.len) {
        if (template[i] == '{') {
            if (i + 1 < template.len and template[i + 1] == '{') {
                out.append(a, '{') catch return template;
                i += 2;
                continue;
            }
            if (std.mem.indexOfScalarPos(u8, template, i + 1, '}')) |close| {
                const key = template[i + 1 .. close];
                if (appendArg(&out, a, key, args)) {
                    i = close + 1;
                    continue;
                }
            }
        } else if (template[i] == '}' and i + 1 < template.len and template[i + 1] == '}') {
            out.append(a, '}') catch return template;
            i += 2;
            continue;
        }
        out.append(a, template[i]) catch return template;
        i += 1;
    }
    return out.toOwnedSlice(a) catch template;
}

/// Formats a runtime translation template into the current DVUI frame arena.
pub fn fmt(template: []const u8, args: anytype) []const u8 {
    return fmtAlloc(dvui.currentWindow().arena(), template, args);
}

fn appendArg(out: *std.ArrayList(u8), a: std.mem.Allocator, key: []const u8, args: anytype) bool {
    const info = @typeInfo(@TypeOf(args));
    if (info != .@"struct") return false;
    inline for (info.@"struct".field_names) |field_name| {
        if (std.mem.eql(u8, key, field_name)) {
            const value = @field(args, field_name);
            const V = @TypeOf(value);
            switch (@typeInfo(V)) {
                .int, .comptime_int => {
                    var buf: [64]u8 = undefined;
                    const formatted = std.fmt.bufPrint(&buf, "{d}", .{value}) catch return false;
                    out.appendSlice(a, formatted) catch return false;
                    return true;
                },
                .float, .comptime_float => {
                    var buf: [64]u8 = undefined;
                    const formatted = std.fmt.bufPrint(&buf, "{d}", .{value}) catch return false;
                    out.appendSlice(a, formatted) catch return false;
                    return true;
                },
                .pointer => |ptr| {
                    if (ptr.size == .slice and ptr.child == u8) {
                        out.appendSlice(a, value) catch return false;
                        return true;
                    }
                    if (ptr.size == .one) {
                        switch (@typeInfo(ptr.child)) {
                            .array => |arr| if (arr.child == u8) {
                                out.appendSlice(a, value[0..]) catch return false;
                                return true;
                            },
                            else => {},
                        }
                    }
                    return false;
                },
                else => return false,
            }
        }
    }
    return false;
}

test "i18n switches catalogs and formats reordered named placeholders" {
    defer set(.zh_cn);

    set(.zh_cn);
    try std.testing.expectEqual(ResolvedLanguage.zh_cn, active());
    try std.testing.expectEqualStrings("设置", t().settings.title);

    const zh = fmtAlloc(std.testing.allocator, t().tasks.tab_active, .{ .count = @as(usize, 3) });
    defer std.testing.allocator.free(zh);
    try std.testing.expectEqualStrings("后台任务（3 项进行中）", zh);

    set(.en_us);
    try std.testing.expectEqual(ResolvedLanguage.en_us, active());
    try std.testing.expectEqualStrings("Settings", t().settings.title);

    const en = fmtAlloc(std.testing.allocator, t().tasks.tab_active, .{ .count = @as(usize, 3) });
    defer std.testing.allocator.free(en);
    try std.testing.expectEqualStrings("Background tasks (3 running)", en);

    const reordered = fmtAlloc(std.testing.allocator, "{b} -> {a}", .{ .a = "first", .b = @as(u32, 42) });
    defer std.testing.allocator.free(reordered);
    try std.testing.expectEqualStrings("42 -> first", reordered);
}

test "i18n parses POSIX locale strings" {
    try std.testing.expectEqual(ResolvedLanguage.zh_cn, parseLocale("zh_CN.UTF-8"));
    try std.testing.expectEqual(ResolvedLanguage.zh_cn, parseLocale("zh-Hans"));
    try std.testing.expectEqual(ResolvedLanguage.en_us, parseLocale("en_US.UTF-8"));
    try std.testing.expectEqual(ResolvedLanguage.en_us, parseLocale("C"));
}
