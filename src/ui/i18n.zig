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

pub const Catalog = struct {
    common: Common,
    nav: Nav,
    home: Home,
    settings: Settings,
    tasks: Tasks,
    errors: Errors,
    app: App,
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
