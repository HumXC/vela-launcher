//! Shared state, lookup helpers, and config.Store mutation helpers for the Home tiles workspace.
const std = @import("std");
const dvui = @import("dvui");
const config = @import("../../core/config.zig");
const home_tiles = config.home_tiles;
const instances = @import("../../core/instances.zig");
const task_registry = @import("../../core/tasks.zig");
const launch_core = @import("../../core/minecraft/launch.zig");
const launch = @import("../../application/game_launch.zig");
const accounts_manager = @import("../../application/accounts_manager.zig");
const server_manager = @import("../../application/server_manager.zig");
const worlds_manager = @import("../../application/worlds_manager.zig");
const avatar_manager = @import("../avatar_manager.zig");
const news_manager = @import("../news_manager.zig");
const update_manifest = @import("../../core/update_manifest.zig");
const update_manager = @import("../../application/update_manager.zig");
const screenshots_manager = @import("../../application/screenshots_manager.zig");
const screenshots_view = @import("../screenshots_view.zig");
const file_picker = @import("../file_picker.zig");
const accounts_view = @import("../accounts_view.zig");
const tasks_view = @import("../tasks_view.zig");
const i18n = @import("../i18n.zig");
const state = @import("../model.zig");
const media = @import("media.zig");
const skin_3d = @import("../skin_3d.zig");
const skin_media = @import("../skin_media.zig");

pub const LaunchTarget = struct {
    account_id: ?[]const u8 = null,
    instance_id: ?[]const u8 = null,
    server_id: ?[]const u8 = null,
    world_folder: ?[]const u8 = null,
};

pub const OwnedLaunchTarget = struct {
    account_buf: [200]u8 = undefined,
    account_len: usize = 0,
    instance_buf: [200]u8 = undefined,
    instance_len: usize = 0,
    server_buf: [200]u8 = undefined,
    server_len: usize = 0,
    world_buf: [200]u8 = undefined,
    world_len: usize = 0,

    pub fn from(target: LaunchTarget) OwnedLaunchTarget {
        var out: OwnedLaunchTarget = .{};
        out.account_len = copyOpt(&out.account_buf, target.account_id);
        out.instance_len = copyOpt(&out.instance_buf, target.instance_id);
        out.server_len = copyOpt(&out.server_buf, target.server_id);
        out.world_len = copyOpt(&out.world_buf, target.world_folder);
        return out;
    }

    pub fn slice(self: *const OwnedLaunchTarget) LaunchTarget {
        return .{
            .account_id = if (self.account_len > 0) self.account_buf[0..self.account_len] else null,
            .instance_id = if (self.instance_len > 0) self.instance_buf[0..self.instance_len] else null,
            .server_id = if (self.server_len > 0) self.server_buf[0..self.server_len] else null,
            .world_folder = if (self.world_len > 0) self.world_buf[0..self.world_len] else null,
        };
    }
};

pub const ActivePicker = union(enum) {
    none,
    page_account: usize,
    page_game: usize,
    page_world: usize,
    page_news,
    page_update,
    page_screenshot,
    ql_account,
    ql_game,
    ql_world,
};

pub const QuickLaunchEditor = struct {
    open: bool = false,
    editing_tile_id: ?u32 = null,
    target_page: usize = 0,
    target_col: ?u8 = null,
    target_row: ?u8 = null,
    label_buf: [128]u8 = @splat(0),
    label_len: usize = 0,
    account_buf: [200]u8 = undefined,
    account_len: usize = 0,
    instance_buf: [200]u8 = undefined,
    instance_len: usize = 0,
    server_buf: [200]u8 = undefined,
    server_len: usize = 0,
    world_buf: [200]u8 = undefined,
    world_len: usize = 0,
    icon_source: home_tiles.QuickLaunchIcon = .default,
    icon_style: home_tiles.QuickLaunchIconStyle = .rounded,
    text_align: home_tiles.QuickLaunchTextAlign = .left,

    pub fn openNew(self: *QuickLaunchEditor, page: usize, col: ?u8, row: ?u8, defaults: LaunchTarget) void {
        self.* = .{
            .open = true,
            .editing_tile_id = null,
            .target_page = page,
            .target_col = col,
            .target_row = row,
        };
        self.account_len = copyOpt(&self.account_buf, defaults.account_id);
        self.instance_len = copyOpt(&self.instance_buf, defaults.instance_id);
        self.server_len = copyOpt(&self.server_buf, defaults.server_id);
        self.world_len = copyOpt(&self.world_buf, defaults.world_folder);
    }

    pub fn openExisting(self: *QuickLaunchEditor, page: usize, tile: home_tiles.Tile) void {
        self.* = .{
            .open = true,
            .editing_tile_id = tile.id,
            .target_page = page,
            .target_col = tile.col,
            .target_row = tile.row,
        };
        if (tile.quick_launch) |ql| {
            self.label_len = copyOpt(&self.label_buf, ql.label);
            self.account_len = copyOpt(&self.account_buf, ql.account_id);
            self.instance_len = copyOpt(&self.instance_buf, ql.instance_id);
            self.server_len = copyOpt(&self.server_buf, ql.server_id);
            self.world_len = copyOpt(&self.world_buf, ql.world_folder);
            self.icon_source = ql.icon_source;
            self.icon_style = ql.icon_style;
            self.text_align = ql.text_align;
        }
    }

    pub fn accountId(self: *const QuickLaunchEditor) ?[]const u8 {
        return if (self.account_len > 0) self.account_buf[0..self.account_len] else null;
    }

    pub fn instanceId(self: *const QuickLaunchEditor) ?[]const u8 {
        return if (self.instance_len > 0) self.instance_buf[0..self.instance_len] else null;
    }

    pub fn serverId(self: *const QuickLaunchEditor) ?[]const u8 {
        return if (self.server_len > 0) self.server_buf[0..self.server_len] else null;
    }

    pub fn worldFolder(self: *const QuickLaunchEditor) ?[]const u8 {
        return if (self.world_len > 0) self.world_buf[0..self.world_len] else null;
    }
};

pub const NewsTileEditor = struct {
    open: bool = false,
    kind: home_tiles.Kind = .news,
    editing_tile_id: ?u32 = null,
    target_page: usize = 0,
    target_col: ?u8 = null,
    target_row: ?u8 = null,
    channels: home_tiles.NewsChannels = .{},
    carousel_count: u8 = home_tiles.default_news_carousel_count,
    carousel_autoplay: bool = true,
    carousel_interval_s: u8 = home_tiles.default_news_carousel_interval_s,

    pub fn openNew(self: *NewsTileEditor, kind: home_tiles.Kind, page: usize, col: ?u8, row: ?u8) void {
        self.* = .{
            .open = true,
            .kind = kind,
            .editing_tile_id = null,
            .target_page = page,
            .target_col = col,
            .target_row = row,
            .channels = .{},
            .carousel_count = home_tiles.default_news_carousel_count,
            .carousel_autoplay = true,
            .carousel_interval_s = home_tiles.default_news_carousel_interval_s,
        };
    }

    pub fn openExisting(self: *NewsTileEditor, page: usize, tile: home_tiles.Tile) void {
        const interval_s = tile.resolvedNewsCarouselIntervalSec();
        self.* = .{
            .open = true,
            .kind = tile.kind,
            .editing_tile_id = tile.id,
            .target_page = page,
            .target_col = tile.col,
            .target_row = tile.row,
            .channels = tile.resolvedNewsChannels(),
            .carousel_count = tile.resolvedNewsCarouselCount(),
            .carousel_autoplay = interval_s > 0,
            .carousel_interval_s = if (interval_s > 0) interval_s else home_tiles.default_news_carousel_interval_s,
        };
    }
};

pub const TextTileEditor = struct {
    open: bool = false,
    editing_tile_id: ?u32 = null,
    target_page: usize = 0,
    target_col: ?u8 = null,
    target_row: ?u8 = null,
    text_buf: [1024]u8 = @splat(0),
    text_len: usize = 0,
    font_size: u8 = home_tiles.default_text_font_size,
    font_family: home_tiles.TextFontFamily = .body,
    custom_font_family_buf: [128]u8 = @splat(0),
    custom_font_family_len: usize = 0,
    align_x: home_tiles.TextAlignX = .center,
    align_y: home_tiles.TextAlignY = .center,
    show_background: bool = true,

    pub fn openNew(self: *TextTileEditor, page: usize, col: ?u8, row: ?u8) void {
        self.* = .{
            .open = true,
            .editing_tile_id = null,
            .target_page = page,
            .target_col = col,
            .target_row = row,
        };
    }

    pub fn openExisting(self: *TextTileEditor, page: usize, tile: home_tiles.Tile) void {
        const cfg = tile.resolvedTextTile();
        self.* = .{
            .open = true,
            .editing_tile_id = tile.id,
            .target_page = page,
            .target_col = tile.col,
            .target_row = tile.row,
            .font_size = cfg.font_size,
            .font_family = cfg.font_family,
            .align_x = cfg.align_x,
            .align_y = cfg.align_y,
            .show_background = cfg.show_background,
        };
        self.text_len = copyOpt(&self.text_buf, cfg.text);
        self.custom_font_family_len = copyOpt(&self.custom_font_family_buf, cfg.custom_font_family);
    }

    pub fn customFontFamily(self: *const TextTileEditor) ?[]const u8 {
        const trimmed = std.mem.trim(u8, self.custom_font_family_buf[0..self.custom_font_family_len], " \t\r\n");
        return if (trimmed.len > 0) trimmed else null;
    }
};

pub const ImageTileEditor = struct {
    open: bool = false,
    editing_tile_id: ?u32 = null,
    target_page: usize = 0,
    target_col: ?u8 = null,
    target_row: ?u8 = null,
    path_buf: [512]u8 = @splat(0),
    path_len: usize = 0,
    fit: home_tiles.ImageFit = .cover,

    pub fn openNew(self: *ImageTileEditor, page: usize, col: ?u8, row: ?u8) void {
        self.* = .{
            .open = true,
            .editing_tile_id = null,
            .target_page = page,
            .target_col = col,
            .target_row = row,
        };
    }

    pub fn openExisting(self: *ImageTileEditor, page: usize, tile: home_tiles.Tile) void {
        const cfg = tile.resolvedImageTile();
        self.* = .{
            .open = true,
            .editing_tile_id = tile.id,
            .target_page = page,
            .target_col = tile.col,
            .target_row = tile.row,
            .fit = cfg.fit,
        };
        self.path_len = copyOpt(&self.path_buf, cfg.path);
    }

    pub fn imagePath(self: *const ImageTileEditor) ?[]const u8 {
        const trimmed = std.mem.trim(u8, self.path_buf[0..self.path_len], " \t\r\n");
        return if (trimmed.len > 0) trimmed else null;
    }
};

pub const NoteTileEditor = struct {
    open: bool = false,
    editing_tile_id: ?u32 = null,
    target_page: usize = 0,
    target_col: ?u8 = null,
    target_row: ?u8 = null,
    title_buf: [128]u8 = @splat(0),
    title_len: usize = 0,
    body_buf: [4096]u8 = @splat(0),
    body_len: usize = 0,

    pub fn openNew(self: *NoteTileEditor, page: usize, col: ?u8, row: ?u8) void {
        self.* = .{
            .open = true,
            .editing_tile_id = null,
            .target_page = page,
            .target_col = col,
            .target_row = row,
        };
    }

    pub fn openExisting(self: *NoteTileEditor, page: usize, tile: home_tiles.Tile) void {
        const cfg = tile.resolvedNoteTile();
        self.* = .{
            .open = true,
            .editing_tile_id = tile.id,
            .target_page = page,
            .target_col = tile.col,
            .target_row = tile.row,
        };
        self.title_len = copyOpt(&self.title_buf, cfg.title);
        self.body_len = copyOpt(&self.body_buf, cfg.body);
    }
};

pub const RecentPlayTileEditor = struct {
    open: bool = false,
    editing_tile_id: ?u32 = null,
    target_page: usize = 0,
    target_col: ?u8 = null,
    target_row: ?u8 = null,
    max_count: u8 = home_tiles.default_recent_play_count,
    autoplay: bool = true,
    interval_s: u8 = home_tiles.default_recent_play_interval_s,
    icon_source: home_tiles.QuickLaunchIcon = .default,
    icon_style: home_tiles.QuickLaunchIconStyle = .backdrop_fill,
    text_align: home_tiles.QuickLaunchTextAlign = .left,

    pub fn openNew(self: *RecentPlayTileEditor, page: usize, col: ?u8, row: ?u8) void {
        self.* = .{
            .open = true,
            .editing_tile_id = null,
            .target_page = page,
            .target_col = col,
            .target_row = row,
        };
    }

    pub fn openExisting(self: *RecentPlayTileEditor, page: usize, tile: home_tiles.Tile) void {
        const cfg = tile.resolvedRecentPlay();
        self.* = .{
            .open = true,
            .editing_tile_id = tile.id,
            .target_page = page,
            .target_col = tile.col,
            .target_row = tile.row,
            .max_count = cfg.max_count,
            .autoplay = cfg.interval_s > 0,
            .interval_s = if (cfg.interval_s > 0) cfg.interval_s else home_tiles.default_recent_play_interval_s,
            .icon_source = switch (cfg.icon_source) {
                .server, .world => .world_or_server,
                else => cfg.icon_source,
            },
            .icon_style = cfg.icon_style,
            .text_align = cfg.text_align,
        };
    }
};

pub const FolderShortcutEditor = struct {
    open: bool = false,
    editing_tile_id: ?u32 = null,
    target_page: usize = 0,
    target_col: ?u8 = null,
    target_row: ?u8 = null,
    label_buf: [128]u8 = @splat(0),
    label_len: usize = 0,
    target: home_tiles.FolderTarget = .launcher_root,
    instance_buf: [200]u8 = @splat(0),
    instance_len: usize = 0,
    custom_path_buf: [512]u8 = @splat(0),
    custom_path_len: usize = 0,

    pub fn openNew(self: *FolderShortcutEditor, page: usize, col: ?u8, row: ?u8) void {
        self.* = .{
            .open = true,
            .editing_tile_id = null,
            .target_page = page,
            .target_col = col,
            .target_row = row,
        };
    }

    pub fn openExisting(self: *FolderShortcutEditor, page: usize, tile: home_tiles.Tile) void {
        const cfg = tile.resolvedFolderShortcut();
        self.* = .{
            .open = true,
            .editing_tile_id = tile.id,
            .target_page = page,
            .target_col = tile.col,
            .target_row = tile.row,
            .target = cfg.target,
        };
        self.label_len = copyOpt(&self.label_buf, cfg.label);
        self.instance_len = copyOpt(&self.instance_buf, cfg.instance_id);
        self.custom_path_len = copyOpt(&self.custom_path_buf, cfg.custom_path);
    }

    pub fn instanceId(self: *const FolderShortcutEditor) ?[]const u8 {
        return if (self.instance_len > 0) self.instance_buf[0..self.instance_len] else null;
    }

    pub fn customPath(self: *const FolderShortcutEditor) ?[]const u8 {
        const trimmed = std.mem.trim(u8, self.custom_path_buf[0..self.custom_path_len], " \t\r\n");
        return if (trimmed.len > 0) trimmed else null;
    }
};

pub const ScreenshotShowcaseEditor = struct {
    open: bool = false,
    editing_tile_id: ?u32 = null,
    target_page: usize = 0,
    target_col: ?u8 = null,
    target_row: ?u8 = null,
    source: home_tiles.ScreenshotSource = .recent,
    instance_buf: [200]u8 = @splat(0),
    instance_len: usize = 0,
    max_count: u8 = home_tiles.default_screenshot_showcase_count,
    autoplay: bool = true,
    interval_s: u8 = home_tiles.default_screenshot_showcase_interval_s,
    fit: home_tiles.ImageFit = .cover,
    show_caption: bool = true,

    pub fn openNew(self: *ScreenshotShowcaseEditor, page: usize, col: ?u8, row: ?u8) void {
        self.* = .{
            .open = true,
            .editing_tile_id = null,
            .target_page = page,
            .target_col = col,
            .target_row = row,
        };
    }

    pub fn openExisting(self: *ScreenshotShowcaseEditor, page: usize, tile: home_tiles.Tile) void {
        const cfg = tile.resolvedScreenshotShowcase();
        self.* = .{
            .open = true,
            .editing_tile_id = tile.id,
            .target_page = page,
            .target_col = tile.col,
            .target_row = tile.row,
            .source = cfg.source,
            .max_count = cfg.max_count,
            .autoplay = cfg.interval_s > 0,
            .interval_s = if (cfg.interval_s > 0) cfg.interval_s else home_tiles.default_screenshot_showcase_interval_s,
            .fit = cfg.fit,
            .show_caption = cfg.show_caption,
        };
        self.instance_len = copyOpt(&self.instance_buf, cfg.instance_id);
    }

    pub fn instanceId(self: *const ScreenshotShowcaseEditor) ?[]const u8 {
        return if (self.instance_len > 0) self.instance_buf[0..self.instance_len] else null;
    }
};

pub const Skin3dTileEditor = struct {
    open: bool = false,
    editing_tile_id: ?u32 = null,
    target_page: usize = 0,
    target_col: ?u8 = null,
    target_row: ?u8 = null,
    source: home_tiles.SkinSource = .page_account,
    account_buf: [256]u8 = @splat(0),
    account_len: usize = 0,
    custom_skin_buf: [4096]u8 = @splat(0),
    custom_skin_len: usize = 0,
    custom_model: home_tiles.SkinModel = .classic,
    show_cape: bool = true,
    custom_cape_buf: [4096]u8 = @splat(0),
    custom_cape_len: usize = 0,
    animation: home_tiles.SkinAnimation = .idle,
    auto_reset: bool = true,
    follow_mouse: bool = true,
    background: home_tiles.SkinBackground = .panel,
    bg_color_buf: [32]u8 = @splat(0),
    bg_color_len: usize = 0,
    bg_image_buf: [4096]u8 = @splat(0),
    bg_image_len: usize = 0,
    bg_image_fit: home_tiles.ImageFit = .cover,

    pub fn openNew(self: *Skin3dTileEditor, page: usize, col: ?u8, row: ?u8) void {
        self.* = .{
            .open = true,
            .editing_tile_id = null,
            .target_page = page,
            .target_col = col,
            .target_row = row,
        };
        self.bg_color_len = copyOpt(&self.bg_color_buf, "#1E2430");
    }

    pub fn openExisting(self: *Skin3dTileEditor, page: usize, tile: home_tiles.Tile) void {
        const cfg = tile.resolvedSkin3d();
        self.* = .{
            .open = true,
            .editing_tile_id = tile.id,
            .target_page = page,
            .target_col = tile.col,
            .target_row = tile.row,
            .source = cfg.source,
            .custom_model = cfg.custom_model,
            .show_cape = cfg.show_cape,
            .animation = cfg.animation,
            .auto_reset = cfg.auto_reset,
            .follow_mouse = cfg.follow_mouse,
            .background = cfg.background,
            .bg_image_fit = cfg.background_image_fit,
        };
        self.account_len = copyOpt(&self.account_buf, cfg.account_id);
        self.custom_skin_len = copyOpt(&self.custom_skin_buf, cfg.custom_skin_path);
        self.custom_cape_len = copyOpt(&self.custom_cape_buf, cfg.custom_cape_path);
        self.bg_color_len = copyOpt(&self.bg_color_buf, cfg.background_color orelse "#1E2430");
        self.bg_image_len = copyOpt(&self.bg_image_buf, cfg.background_image_path);
    }

    pub fn accountId(self: *const Skin3dTileEditor) ?[]const u8 {
        return if (self.account_len > 0) self.account_buf[0..self.account_len] else null;
    }

    pub fn customSkinPath(self: *const Skin3dTileEditor) ?[]const u8 {
        const trimmed = std.mem.trim(u8, self.custom_skin_buf[0..self.custom_skin_len], " \t\r\n");
        return if (trimmed.len > 0) trimmed else null;
    }

    pub fn customCapePath(self: *const Skin3dTileEditor) ?[]const u8 {
        const trimmed = std.mem.trim(u8, self.custom_cape_buf[0..self.custom_cape_len], " \t\r\n");
        return if (trimmed.len > 0) trimmed else null;
    }

    pub fn bgColor(self: *const Skin3dTileEditor) ?[]const u8 {
        const trimmed = std.mem.trim(u8, self.bg_color_buf[0..self.bg_color_len], " \t\r\n");
        return if (trimmed.len > 0) trimmed else null;
    }

    pub fn bgImagePath(self: *const Skin3dTileEditor) ?[]const u8 {
        const trimmed = std.mem.trim(u8, self.bg_image_buf[0..self.bg_image_len], " \t\r\n");
        return if (trimmed.len > 0) trimmed else null;
    }
};

pub const SelectAccountTileEditor = struct {
    open: bool = false,
    editing_tile_id: ?u32 = null,
    target_page: usize = 0,
    show_avatar: bool = true,
    show_account_type: bool = true,
    align_x: home_tiles.TextAlignX = .left,
    show_background: bool = true,

    pub fn openExisting(self: *SelectAccountTileEditor, page: usize, tile: home_tiles.Tile) void {
        const cfg = tile.resolvedSelectAccount();
        self.* = .{
            .open = true,
            .editing_tile_id = tile.id,
            .target_page = page,
            .show_avatar = cfg.show_avatar,
            .show_account_type = cfg.show_account_type,
            .align_x = cfg.align_x,
            .show_background = cfg.show_background,
        };
    }
};

pub const SelectGameTileEditor = struct {
    open: bool = false,
    editing_tile_id: ?u32 = null,
    target_page: usize = 0,
    show_world_picker: bool = true,

    pub fn openExisting(self: *SelectGameTileEditor, page: usize, tile: home_tiles.Tile) void {
        const cfg = tile.resolvedSelectGame();
        self.* = .{
            .open = true,
            .editing_tile_id = tile.id,
            .target_page = page,
            .show_world_picker = cfg.show_world_picker,
        };
    }
};

pub const Skin3dTileSlot = struct {
    tile_id: u32 = 0,
    in_use: bool = false,
    last_used: u64 = 0,
    view: skin_3d.ViewState = .{},
};

pub const PickerPurpose = enum {
    none,
    image_file,
    folder_path,
    skin_3d_skin_file,
    skin_3d_cape_file,
    skin_3d_bg_image,
};

pub const CarouselTileState = struct {
    tile_id: u32 = 0,
    index: usize = 0,
    prev_index: usize = 0,
    last_advance_ns: i128 = 0,
    last_frame_ns: i128 = 0,
    transition_start_ns: i128 = 0,
    in_use: bool = false,
};

pub const DragMode = enum { none, pending_move, moving, resizing };

pub const TileDrag = struct {
    mode: DragMode = .none,
    tile_id: u32 = 0,
    start_mouse_nat: dvui.Point = .{},
    current_mouse_nat: dvui.Point = .{},
    origin_col: u8 = 0,
    origin_row: u8 = 0,
    origin_w: u8 = 1,
    origin_h: u8 = 1,
    preview: ?home_tiles.PlacementPreview = null,
    suppress_click_tile_id: ?u32 = null,

    pub fn isDragging(self: *const TileDrag) bool {
        return self.mode == .moving or self.mode == .resizing;
    }

    pub fn reset(self: *TileDrag) void {
        self.mode = .none;
        self.tile_id = 0;
        self.preview = null;
    }
};

pub const PickerTransition = struct {
    pub const open_duration_ns: i128 = 160 * std.time.ns_per_ms;
    pub const close_duration_ns: i128 = 130 * std.time.ns_per_ms;

    picker: ActivePicker = .none,
    origin_tile_id: u32 = 0,
    origin_rect: dvui.Rect = .{},
    opening: bool = false,
    start_ns: i128 = 0,
    start_progress: f32 = 0,
    progress: f32 = 0,

    pub fn isVisible(self: *const PickerTransition) bool {
        return self.picker != .none;
    }

    pub fn open(self: *PickerTransition, picker: ActivePicker, tile_id: u32, origin_rect: dvui.Rect) void {
        self.picker = picker;
        self.origin_tile_id = tile_id;
        self.origin_rect = origin_rect;
        self.opening = true;
        self.start_ns = dvui.frameTimeNS();
        self.start_progress = self.progress;
        dvui.refresh(null, @src(), null);
    }

    pub fn close(self: *PickerTransition) void {
        if (self.picker == .none or !self.opening) return;
        self.opening = false;
        self.start_ns = dvui.frameTimeNS();
        self.start_progress = self.progress;
        dvui.refresh(null, @src(), null);
    }

    pub fn step(self: *PickerTransition, now_ns: i128) f32 {
        if (self.picker == .none) {
            self.progress = 0;
            return 0;
        }
        const duration = if (self.opening) open_duration_ns else close_duration_ns;
        const elapsed = @max(@as(i128, 0), now_ns - self.start_ns);
        const raw = std.math.clamp(@as(f32, @floatFromInt(elapsed)) / @as(f32, @floatFromInt(duration)), 0.0, 1.0);
        const eased = dvui.easing.outCubic(raw);
        if (self.opening) {
            self.progress = self.start_progress + (1.0 - self.start_progress) * eased;
            if (raw >= 1.0 or self.progress >= 0.999) {
                self.progress = 1.0;
            } else {
                dvui.refresh(null, @src(), null);
            }
        } else {
            self.progress = self.start_progress * (1.0 - eased);
            if (raw >= 1.0 or self.progress <= 0.001) {
                self.progress = 0.0;
                self.picker = .none;
                self.origin_tile_id = 0;
            } else {
                dvui.refresh(null, @src(), null);
            }
        }
        return self.progress;
    }
};

pub const Ui = struct {
    current_page: usize = 0,
    page_initialized: bool = false,
    anim_offset: f32 = 0,
    active_picker: ActivePicker = .none,
    picker_transition: PickerTransition = .{},
    ql_editor: QuickLaunchEditor = .{},
    news_editor: NewsTileEditor = .{},
    text_editor: TextTileEditor = .{},
    image_editor: ImageTileEditor = .{},
    note_editor: NoteTileEditor = .{},
    recent_editor: RecentPlayTileEditor = .{},
    folder_editor: FolderShortcutEditor = .{},
    screenshot_editor: ScreenshotShowcaseEditor = .{},
    skin_3d_editor: Skin3dTileEditor = .{},
    account_tile_editor: SelectAccountTileEditor = .{},
    game_tile_editor: SelectGameTileEditor = .{},
    confirm_remove_page: ?usize = null,
    picker_ticket: ?file_picker.Ticket = null,
    picker_purpose: PickerPurpose = .none,
    drag: TileDrag = .{},
    pending_launch: ?OwnedLaunchTarget = null,
    waiting_account_switch: bool = false,
    instances_expanded: bool = true,
    servers_expanded: bool = true,
    news_feed: news_manager.Feed = .official_news,
    news_selected_id: [128]u8 = @splat(0),
    news_selected_id_len: usize = 0,
    news_scroll_to_selected: bool = false,
    news_carousels: [8]CarouselTileState = @splat(.{}),
    skin_3d_states: [8]Skin3dTileSlot = @splat(.{}),
    skin_3d_clock: u64 = 0,
    update_channel: update_manifest.Channel = .stable,
    update_selected_tag: [128]u8 = @splat(0),
    update_selected_tag_len: usize = 0,
    screenshot_overlay_path: [1024]u8 = @splat(0),
    screenshot_overlay_path_len: usize = 0,
    screenshot_overlay_instance: [200]u8 = @splat(0),
    screenshot_overlay_instance_len: usize = 0,

    pub fn setScreenshotOverlay(self: *Ui, instance_id: ?[]const u8, path: ?[]const u8) void {
        @memset(&self.screenshot_overlay_instance, 0);
        self.screenshot_overlay_instance_len = copyOpt(&self.screenshot_overlay_instance, instance_id);
        @memset(&self.screenshot_overlay_path, 0);
        self.screenshot_overlay_path_len = copyOpt(&self.screenshot_overlay_path, path);
    }

    pub fn screenshotOverlayPath(self: *const Ui) ?[]const u8 {
        return if (self.screenshot_overlay_path_len > 0) self.screenshot_overlay_path[0..self.screenshot_overlay_path_len] else null;
    }

    pub fn screenshotOverlayInstance(self: *const Ui) ?[]const u8 {
        return if (self.screenshot_overlay_instance_len > 0) self.screenshot_overlay_instance[0..self.screenshot_overlay_instance_len] else null;
    }

    pub fn anyEditorOpen(self: *const Ui) bool {
        return self.ql_editor.open or
            self.news_editor.open or
            self.text_editor.open or
            self.image_editor.open or
            self.note_editor.open or
            self.recent_editor.open or
            self.folder_editor.open or
            self.screenshot_editor.open or
            self.skin_3d_editor.open or
            self.account_tile_editor.open or
            self.game_tile_editor.open or
            self.confirm_remove_page != null;
    }

    pub fn skin3dState(self: *Ui, tile_id: u32) *skin_3d.ViewState {
        self.skin_3d_clock +%= 1;
        for (&self.skin_3d_states) |*slot| {
            if (slot.in_use and slot.tile_id == tile_id) {
                slot.last_used = self.skin_3d_clock;
                return &slot.view;
            }
        }
        var lru_idx: usize = 0;
        var lru_used: u64 = std.math.maxInt(u64);
        for (&self.skin_3d_states, 0..) |*slot, i| {
            if (!slot.in_use) {
                slot.* = .{ .tile_id = tile_id, .in_use = true, .last_used = self.skin_3d_clock };
                return &slot.view;
            }
            if (slot.last_used < lru_used) {
                lru_used = slot.last_used;
                lru_idx = i;
            }
        }
        self.skin_3d_states[lru_idx].view.releaseTargets();
        self.skin_3d_states[lru_idx] = .{ .tile_id = tile_id, .in_use = true, .last_used = self.skin_3d_clock };
        return &self.skin_3d_states[lru_idx].view;
    }

    pub fn selectNewsEntry(self: *Ui, id: ?[]const u8) void {
        self.news_selected_id_len = copyOpt(&self.news_selected_id, id);
    }

    pub fn carouselState(self: *Ui, tile_id: u32) *CarouselTileState {
        for (&self.news_carousels) |*slot| {
            if (slot.in_use and slot.tile_id == tile_id) return slot;
        }
        for (&self.news_carousels) |*slot| {
            if (!slot.in_use) {
                slot.* = .{ .tile_id = tile_id, .in_use = true };
                return slot;
            }
        }
        self.news_carousels[0] = .{ .tile_id = tile_id, .in_use = true };
        return &self.news_carousels[0];
    }

    pub fn openPagePicker(self: *Ui, picker: ActivePicker, tile_id: u32, origin_rect: dvui.Rect) void {
        self.active_picker = picker;
        self.picker_transition.open(picker, tile_id, origin_rect);
    }

    pub fn closePagePicker(self: *Ui) void {
        switch (self.active_picker) {
            .page_account, .page_game, .page_world, .page_news, .page_update, .page_screenshot => self.active_picker = .none,
            else => {},
        }
        self.picker_transition.close();
    }

    pub fn hasPagePickerVisible(self: *const Ui) bool {
        return self.picker_transition.isVisible();
    }

    pub fn isAccountPickerOpen(self: *const Ui) bool {
        return self.active_picker == .page_account or self.active_picker == .ql_account;
    }

    pub fn isGamePickerOpen(self: *const Ui) bool {
        return self.active_picker == .page_game or self.active_picker == .ql_game;
    }

    pub fn isWorldPickerOpen(self: *const Ui) bool {
        return self.active_picker == .page_world or self.active_picker == .ql_world;
    }

    pub fn isWorldPickerVisible(self: *const Ui) bool {
        return self.isWorldPickerOpen() or (self.picker_transition.isVisible() and self.picker_transition.picker == .page_world);
    }

    pub fn goToPage(self: *Ui, target: usize, page_count: usize) void {
        if (page_count == 0) return;
        const clamped = @min(target, page_count - 1);
        if (clamped == self.current_page) return;
        self.anim_offset = if (clamped > self.current_page) 1.0 else -1.0;
        self.current_page = clamped;
        dvui.refresh(null, @src(), null);
    }
};

pub const Context = struct {
    model: *state.Model,
    pending: *?state.Msg,
    store: *config.Store,
    launcher: *const launch.Controller,
    accounts: ?*accounts_manager.Manager,
    accounts_ui: ?*accounts_view.Ui,
    avatars: ?*avatar_manager.Manager,
    servers: *server_manager.Manager,
    worlds: *worlds_manager.Manager,
    paths: ?*const instances.Paths = null,
    tasks: ?*task_registry.Registry = null,
    task_action_out: ?*?tasks_view.DrawerAction = null,
    news: ?*news_manager.Manager = null,
    update: ?*update_manager.Manager = null,
    screenshots: ?*screenshots_manager.Manager = null,
    screenshots_ui: ?*screenshots_view.Ui = null,
    picker: ?*file_picker.Service = null,
    allow_mutations: bool,
    launch_disabled: bool,
    selection_enabled: bool,
    launch_target_out: *?OwnedLaunchTarget,
};

pub fn copyOpt(dst: []u8, src: ?[]const u8) usize {
    return screenshots_view.copySafeUtf8(dst, src);
}

pub fn findAccount(doc: *const config.Document, id: ?[]const u8) ?config.Account {
    const target = id orelse return null;
    for (doc.accounts) |acc| if (std.mem.eql(u8, acc.id, target)) return acc;
    return null;
}

pub fn findServer(doc: *const config.Document, id: ?[]const u8) ?config.Server {
    const target = id orelse return null;
    for (doc.servers) |srv| if (std.mem.eql(u8, srv.id, target)) return srv;
    return null;
}

pub fn findInstance(doc: *const config.Document, id: ?[]const u8) ?config.Instance {
    const target = id orelse return null;
    if (instances.findById(doc, target)) |inst| return inst.*;
    return null;
}

pub fn resolvePageTarget(doc: *const config.Document, page: home_tiles.Page, page_index: usize) LaunchTarget {
    const is_home = page_index == home_tiles.homePageIndex(home_tiles.resolve(doc.home_pages));
    const fallback_global = is_home and page.account_id == null and page.instance_id == null and page.server_id == null and page.world_folder == null;
    if (fallback_global) {
        return .{
            .account_id = doc.selected_account,
            .instance_id = doc.selected_instance,
            .server_id = doc.selected_server,
            .world_folder = doc.selected_world,
        };
    }
    return .{
        .account_id = page.account_id orelse if (is_home) doc.selected_account else null,
        .instance_id = page.instance_id orelse if (is_home and page.server_id == null) doc.selected_instance else null,
        .server_id = page.server_id,
        .world_folder = page.world_folder,
    };
}

pub fn resolveQuickPlayInstance(doc: *const config.Document, target: LaunchTarget) ?config.Instance {
    if (target.server_id != null) return null;
    const inst = findInstance(doc, target.instance_id) orelse return null;
    if (!launch_core.supportsQuickPlaySingleplayer(inst.minecraft_version)) return null;
    return inst;
}

pub fn targetInstanceForSnapshot(doc: *const config.Document, target: LaunchTarget) ?config.Instance {
    if (findServer(doc, target.server_id)) |srv| {
        if (srv.instance_id) |inst_id| return findInstance(doc, inst_id);
    }
    return findInstance(doc, target.instance_id);
}

pub fn featureMeta(kind: home_tiles.Kind) struct { label: []const u8, icon: []const u8 } {
    const nav = i18n.t().nav;
    const home_t = i18n.t().home;
    return switch (kind) {
        .select_account => .{ .label = home_t.tile_select_account, .icon = dvui.entypo.user },
        .select_game => .{ .label = home_t.tile_select_game, .icon = dvui.entypo.game_controller },
        .launch_game => .{ .label = home_t.tile_launch_game, .icon = dvui.entypo.controller_play },
        .quick_launch => .{ .label = home_t.tile_quick_launch, .icon = dvui.entypo.flash },
        .tasks => .{ .label = i18n.t().tasks.title, .icon = dvui.entypo.cycle },
        .notifications => .{ .label = home_t.tile_notifications, .icon = dvui.entypo.bell },
        .news => .{ .label = home_t.tile_news, .icon = if (@hasDecl(dvui.entypo, "news")) dvui.entypo.news else dvui.entypo.text_document },
        .news_carousel => .{ .label = home_t.tile_news_carousel, .icon = if (@hasDecl(dvui.entypo, "images")) dvui.entypo.images else if (@hasDecl(dvui.entypo, "image")) dvui.entypo.image else dvui.entypo.text_document },
        .update => .{ .label = home_t.tile_update, .icon = if (@hasDecl(dvui.entypo, "arrow_with_circle_down")) dvui.entypo.arrow_with_circle_down else dvui.entypo.download },
        .text => .{ .label = home_t.tile_text, .icon = if (@hasDecl(dvui.entypo, "text")) dvui.entypo.text else dvui.entypo.text_document },
        .image => .{ .label = home_t.tile_image, .icon = if (@hasDecl(dvui.entypo, "image")) dvui.entypo.image else dvui.entypo.images },
        .note => .{ .label = home_t.tile_note, .icon = if (@hasDecl(dvui.entypo, "new_message")) dvui.entypo.new_message else dvui.entypo.edit },
        .recent_play => .{ .label = home_t.tile_recent_play, .icon = if (@hasDecl(dvui.entypo, "back_in_time")) dvui.entypo.back_in_time else dvui.entypo.controller_play },
        .folder_shortcut => .{ .label = home_t.tile_folder_shortcut, .icon = dvui.entypo.folder },
        .screenshot_showcase => .{ .label = home_t.tile_screenshot_showcase, .icon = if (@hasDecl(dvui.entypo, "camera")) dvui.entypo.camera else dvui.entypo.images },
        .skin_3d => .{ .label = home_t.tile_skin_3d, .icon = if (@hasDecl(dvui.entypo, "man")) dvui.entypo.man else dvui.entypo.user },
        .instances => .{ .label = nav.instances, .icon = dvui.entypo.box },
        .mods => .{ .label = nav.resources, .icon = dvui.entypo.layers },
        .worlds => .{ .label = nav.worlds, .icon = dvui.entypo.folder },
        .screenshots => .{ .label = nav.screenshots, .icon = if (@hasDecl(dvui.entypo, "camera")) dvui.entypo.camera else dvui.entypo.image },
        .java => .{ .label = nav.java, .icon = dvui.entypo.cog },
        .servers => .{ .label = nav.servers, .icon = dvui.entypo.network },
        .favorites => .{ .label = nav.favorites, .icon = dvui.entypo.star },
        .game_options => .{ .label = nav.game_options, .icon = if (@hasDecl(dvui.entypo, "sound_mix")) dvui.entypo.sound_mix else dvui.entypo.cog },
        .logs => .{ .label = nav.game_logs, .icon = dvui.entypo.text_document },
        .settings => .{ .label = nav.settings, .icon = dvui.entypo.cog },
        .appearance => .{ .label = nav.theme, .icon = dvui.entypo.brush },
        .more => .{ .label = nav.more, .icon = dvui.entypo.dots_three_horizontal },
    };
}

pub fn triggerFeatureNavigation(model: *state.Model, pending: *?state.Msg, kind: home_tiles.Kind) void {
    switch (kind) {
        .instances => pending.* = .open_instances,
        .mods => pending.* = .open_mods,
        .worlds => pending.* = .open_worlds,
        .screenshots => pending.* = .open_screenshots,
        .java => pending.* = .open_java,
        .servers => pending.* = .open_servers,
        .favorites => pending.* = .open_favorites,
        .game_options => pending.* = .open_game_options,
        .logs => pending.* = .open_logs,
        .settings => {
            model.category = .settings;
            pending.* = .open_more;
        },
        .appearance => {
            model.category = .theme;
            pending.* = .open_more;
        },
        .more => {
            model.category = .game;
            pending.* = .open_more;
        },
        else => {},
    }
}

pub fn persistPages(store: *config.Store, pages: []const home_tiles.Page) void {
    var doc = store.snapshot().*;
    doc.home_pages = pages;
    store.update(doc) catch {};
}

pub fn updatePageBinding(
    store: *config.Store,
    page_index: usize,
    comptime field: enum { account, instance, server, world },
    value: ?[]const u8,
) void {
    const arena = dvui.currentWindow().arena();
    const doc = store.snapshot();
    const pages = home_tiles.resolve(doc.home_pages);
    if (page_index >= pages.len) return;
    const next_pages = arena.alloc(home_tiles.Page, pages.len) catch return;
    @memcpy(next_pages, pages);
    const is_home = page_index == home_tiles.homePageIndex(pages);
    var next_doc = doc.*;

    switch (field) {
        .account => {
            next_pages[page_index].account_id = value;
            if (is_home) next_doc.selected_account = value;
        },
        .instance => {
            const prev = next_pages[page_index].instance_id;
            const changed = if (prev == null or value == null) (prev == null) != (value == null) else !std.mem.eql(u8, prev.?, value.?);
            next_pages[page_index].instance_id = value;
            next_pages[page_index].server_id = null;
            if (changed) next_pages[page_index].world_folder = null;
            if (is_home) {
                next_doc.selected_instance = value;
                next_doc.selected_server = null;
                if (changed) next_doc.selected_world = null;
            }
        },
        .server => {
            next_pages[page_index].server_id = value;
            next_pages[page_index].world_folder = null;
            if (findServer(doc, value)) |srv| {
                if (srv.instance_id) |inst_id| next_pages[page_index].instance_id = inst_id;
            }
            if (is_home) {
                next_doc.selected_server = value;
                next_doc.selected_world = null;
                if (findServer(doc, value)) |srv| {
                    if (srv.instance_id) |inst_id| next_doc.selected_instance = inst_id;
                }
            }
        },
        .world => {
            next_pages[page_index].world_folder = value;
            if (is_home) next_doc.selected_world = value;
        },
    }
    next_doc.home_pages = next_pages;
    store.update(next_doc) catch {};
}

pub fn saveQuickLaunchTile(store: *config.Store, editor: *const QuickLaunchEditor) void {
    const arena = dvui.currentWindow().arena();
    const doc = store.snapshot();
    const pages = home_tiles.resolve(doc.home_pages);
    const trimmed_label = std.mem.trim(u8, editor.label_buf[0..editor.label_len], " \t\r\n");
    const ql: home_tiles.QuickLaunch = .{
        .label = if (trimmed_label.len > 0) trimmed_label else null,
        .account_id = editor.accountId(),
        .instance_id = editor.instanceId(),
        .server_id = editor.serverId(),
        .world_folder = if (editor.serverId() == null) editor.worldFolder() else null,
        .icon_source = editor.icon_source,
        .icon_style = editor.icon_style,
        .text_align = editor.text_align,
    };

    if (editor.editing_tile_id) |tile_id| {
        const next_pages = arena.alloc(home_tiles.Page, pages.len) catch return;
        @memcpy(next_pages, pages);
        for (pages, 0..) |page, p| {
            for (page.tiles, 0..) |tile, i| {
                if (tile.id != tile_id) continue;
                const tiles = arena.alloc(home_tiles.Tile, page.tiles.len) catch return;
                @memcpy(tiles, page.tiles);
                tiles[i].quick_launch = ql;
                next_pages[p].tiles = tiles;
                persistPages(store, next_pages);
                return;
            }
        }
    } else {
        const next_pages = home_tiles.addTileAtGrid(
            arena,
            pages,
            editor.target_page,
            .quick_launch,
            editor.target_col,
            editor.target_row,
            ql,
            doc.settings.home.gridSize(),
        ) catch return;
        persistPages(store, next_pages);
    }
}

pub fn saveNewsTile(store: *config.Store, editor: *const NewsTileEditor) void {
    const arena = dvui.currentWindow().arena();
    const doc = store.snapshot();
    const pages = home_tiles.resolve(doc.home_pages);
    const channels = if (editor.channels.anyEnabled()) editor.channels else home_tiles.NewsChannels{};
    const carousel_count = std.math.clamp(
        editor.carousel_count,
        home_tiles.min_news_carousel_count,
        home_tiles.max_news_carousel_count,
    );
    const carousel_interval_s: u8 = if (editor.carousel_autoplay)
        std.math.clamp(
            editor.carousel_interval_s,
            home_tiles.min_news_carousel_interval_s,
            home_tiles.max_news_carousel_interval_s,
        )
    else
        0;

    if (editor.editing_tile_id) |tile_id| {
        const next_pages = arena.alloc(home_tiles.Page, pages.len) catch return;
        @memcpy(next_pages, pages);
        for (pages, 0..) |page, p| {
            for (page.tiles, 0..) |tile, i| {
                if (tile.id != tile_id) continue;
                const tiles = arena.alloc(home_tiles.Tile, page.tiles.len) catch return;
                @memcpy(tiles, page.tiles);
                tiles[i].news_channels = channels;
                if (tiles[i].kind == .news_carousel) {
                    tiles[i].news_carousel_count = carousel_count;
                    tiles[i].news_carousel_interval_s = carousel_interval_s;
                }
                next_pages[p].tiles = tiles;
                persistPages(store, next_pages);
                return;
            }
        }
    } else {
        const new_id = home_tiles.nextTileId(pages);
        const next_pages = home_tiles.addTileAtGrid(
            arena,
            pages,
            editor.target_page,
            editor.kind,
            editor.target_col,
            editor.target_row,
            null,
            doc.settings.home.gridSize(),
        ) catch return;
        for (next_pages) |*page| {
            const mut_tiles: []home_tiles.Tile = @constCast(page.tiles);
            for (mut_tiles) |*tile| {
                if (tile.id == new_id) {
                    tile.news_channels = channels;
                    if (editor.kind == .news_carousel) {
                        tile.news_carousel_count = carousel_count;
                        tile.news_carousel_interval_s = carousel_interval_s;
                    }
                    break;
                }
            }
        }
        persistPages(store, next_pages);
    }
}

pub fn setUpdateTileChannel(store: *config.Store, tile_id: u32, channel: home_tiles.UpdateChannel) void {
    const arena = dvui.currentWindow().arena();
    const doc = store.snapshot();
    const pages = home_tiles.resolve(doc.home_pages);
    const next_pages = arena.alloc(home_tiles.Page, pages.len) catch return;
    @memcpy(next_pages, pages);
    for (pages, 0..) |page, p| {
        for (page.tiles, 0..) |tile, i| {
            if (tile.id != tile_id) continue;
            const tiles = arena.alloc(home_tiles.Tile, page.tiles.len) catch return;
            @memcpy(tiles, page.tiles);
            tiles[i].update_channel = channel;
            next_pages[p].tiles = tiles;
            persistPages(store, next_pages);
            return;
        }
    }
}

pub fn saveTextTile(store: *config.Store, editor: *const TextTileEditor) void {
    const arena = dvui.currentWindow().arena();
    const doc = store.snapshot();
    const pages = home_tiles.resolve(doc.home_pages);
    const cfg: home_tiles.TextTile = .{
        .text = editor.text_buf[0..editor.text_len],
        .font_size = std.math.clamp(editor.font_size, home_tiles.min_text_font_size, home_tiles.max_text_font_size),
        .font_family = editor.font_family,
        .custom_font_family = editor.customFontFamily(),
        .font_path = null,
        .align_x = editor.align_x,
        .align_y = editor.align_y,
        .show_background = editor.show_background,
    };
    if (editor.editing_tile_id) |tile_id| {
        const next_pages = arena.alloc(home_tiles.Page, pages.len) catch return;
        @memcpy(next_pages, pages);
        for (pages, 0..) |page, p| {
            for (page.tiles, 0..) |tile, i| {
                if (tile.id != tile_id) continue;
                const tiles = arena.alloc(home_tiles.Tile, page.tiles.len) catch return;
                @memcpy(tiles, page.tiles);
                tiles[i].text_tile = cfg;
                next_pages[p].tiles = tiles;
                persistPages(store, next_pages);
                return;
            }
        }
    } else {
        const new_id = home_tiles.nextTileId(pages);
        const next_pages = home_tiles.addTileAtGrid(arena, pages, editor.target_page, .text, editor.target_col, editor.target_row, null, doc.settings.home.gridSize()) catch return;
        for (next_pages) |*page| {
            const mut_tiles: []home_tiles.Tile = @constCast(page.tiles);
            for (mut_tiles) |*tile| {
                if (tile.id == new_id) {
                    tile.text_tile = cfg;
                    break;
                }
            }
        }
        persistPages(store, next_pages);
    }
}

pub fn saveImageTile(store: *config.Store, editor: *const ImageTileEditor) void {
    const arena = dvui.currentWindow().arena();
    const doc = store.snapshot();
    const pages = home_tiles.resolve(doc.home_pages);
    const cfg: home_tiles.ImageTile = .{
        .path = editor.imagePath(),
        .fit = editor.fit,
        .show_background = true,
    };
    if (cfg.path) |p| media.invalidateTileImage(p);
    if (editor.editing_tile_id) |tile_id| {
        const next_pages = arena.alloc(home_tiles.Page, pages.len) catch return;
        @memcpy(next_pages, pages);
        for (pages, 0..) |page, p| {
            for (page.tiles, 0..) |tile, i| {
                if (tile.id != tile_id) continue;
                if (tile.resolvedImageTile().path) |old_path| media.invalidateTileImage(old_path);
                const tiles = arena.alloc(home_tiles.Tile, page.tiles.len) catch return;
                @memcpy(tiles, page.tiles);
                tiles[i].image_tile = cfg;
                next_pages[p].tiles = tiles;
                persistPages(store, next_pages);
                return;
            }
        }
    } else {
        const new_id = home_tiles.nextTileId(pages);
        const next_pages = home_tiles.addTileAtGrid(arena, pages, editor.target_page, .image, editor.target_col, editor.target_row, null, doc.settings.home.gridSize()) catch return;
        for (next_pages) |*page| {
            const mut_tiles: []home_tiles.Tile = @constCast(page.tiles);
            for (mut_tiles) |*tile| {
                if (tile.id == new_id) {
                    tile.image_tile = cfg;
                    break;
                }
            }
        }
        persistPages(store, next_pages);
    }
}

pub fn saveNoteTile(store: *config.Store, editor: *const NoteTileEditor) void {
    const arena = dvui.currentWindow().arena();
    const doc = store.snapshot();
    const pages = home_tiles.resolve(doc.home_pages);
    const trimmed_title = std.mem.trim(u8, editor.title_buf[0..editor.title_len], " \t\r\n");
    const cfg: home_tiles.NoteTile = .{
        .title = if (trimmed_title.len > 0) trimmed_title else null,
        .body = editor.body_buf[0..editor.body_len],
    };
    if (editor.editing_tile_id) |tile_id| {
        const next_pages = arena.alloc(home_tiles.Page, pages.len) catch return;
        @memcpy(next_pages, pages);
        for (pages, 0..) |page, p| {
            for (page.tiles, 0..) |tile, i| {
                if (tile.id != tile_id) continue;
                const tiles = arena.alloc(home_tiles.Tile, page.tiles.len) catch return;
                @memcpy(tiles, page.tiles);
                tiles[i].note_tile = cfg;
                next_pages[p].tiles = tiles;
                persistPages(store, next_pages);
                return;
            }
        }
    } else {
        const new_id = home_tiles.nextTileId(pages);
        const next_pages = home_tiles.addTileAtGrid(arena, pages, editor.target_page, .note, editor.target_col, editor.target_row, null, doc.settings.home.gridSize()) catch return;
        for (next_pages) |*page| {
            const mut_tiles: []home_tiles.Tile = @constCast(page.tiles);
            for (mut_tiles) |*tile| {
                if (tile.id == new_id) {
                    tile.note_tile = cfg;
                    break;
                }
            }
        }
        persistPages(store, next_pages);
    }
}

pub fn saveRecentPlayTile(store: *config.Store, editor: *const RecentPlayTileEditor) void {
    const arena = dvui.currentWindow().arena();
    const doc = store.snapshot();
    const pages = home_tiles.resolve(doc.home_pages);
    const interval_s: u8 = if (editor.autoplay)
        std.math.clamp(editor.interval_s, home_tiles.min_recent_play_interval_s, home_tiles.max_recent_play_interval_s)
    else
        0;
    const cfg: home_tiles.RecentPlayTile = .{
        .max_count = std.math.clamp(editor.max_count, home_tiles.min_recent_play_count, home_tiles.max_recent_play_count),
        .interval_s = interval_s,
        .icon_source = editor.icon_source,
        .icon_style = editor.icon_style,
        .text_align = editor.text_align,
    };
    if (editor.editing_tile_id) |tile_id| {
        const next_pages = arena.alloc(home_tiles.Page, pages.len) catch return;
        @memcpy(next_pages, pages);
        for (pages, 0..) |page, p| {
            for (page.tiles, 0..) |tile, i| {
                if (tile.id != tile_id) continue;
                const tiles = arena.alloc(home_tiles.Tile, page.tiles.len) catch return;
                @memcpy(tiles, page.tiles);
                tiles[i].recent_play = cfg;
                next_pages[p].tiles = tiles;
                persistPages(store, next_pages);
                return;
            }
        }
    } else {
        const new_id = home_tiles.nextTileId(pages);
        const next_pages = home_tiles.addTileAtGrid(arena, pages, editor.target_page, .recent_play, editor.target_col, editor.target_row, null, doc.settings.home.gridSize()) catch return;
        for (next_pages) |*page| {
            const mut_tiles: []home_tiles.Tile = @constCast(page.tiles);
            for (mut_tiles) |*tile| {
                if (tile.id == new_id) {
                    tile.recent_play = cfg;
                    break;
                }
            }
        }
        persistPages(store, next_pages);
    }
}

pub fn saveFolderShortcutTile(store: *config.Store, editor: *const FolderShortcutEditor) void {
    const arena = dvui.currentWindow().arena();
    const doc = store.snapshot();
    const pages = home_tiles.resolve(doc.home_pages);
    const trimmed_label = std.mem.trim(u8, editor.label_buf[0..editor.label_len], " \t\r\n");
    const is_instance_target = switch (editor.target) {
        .instance_dir, .instance_mods, .instance_saves, .instance_screenshots, .instance_resourcepacks => true,
        else => false,
    };
    const cfg: home_tiles.FolderShortcutTile = .{
        .label = if (trimmed_label.len > 0) trimmed_label else null,
        .target = editor.target,
        .instance_id = if (is_instance_target) editor.instanceId() else null,
        .custom_path = if (editor.target == .custom) editor.customPath() else null,
    };
    if (editor.editing_tile_id) |tile_id| {
        const next_pages = arena.alloc(home_tiles.Page, pages.len) catch return;
        @memcpy(next_pages, pages);
        for (pages, 0..) |page, p| {
            for (page.tiles, 0..) |tile, i| {
                if (tile.id != tile_id) continue;
                const tiles = arena.alloc(home_tiles.Tile, page.tiles.len) catch return;
                @memcpy(tiles, page.tiles);
                tiles[i].folder_shortcut = cfg;
                next_pages[p].tiles = tiles;
                persistPages(store, next_pages);
                return;
            }
        }
    } else {
        const new_id = home_tiles.nextTileId(pages);
        const next_pages = home_tiles.addTileAtGrid(arena, pages, editor.target_page, .folder_shortcut, editor.target_col, editor.target_row, null, doc.settings.home.gridSize()) catch return;
        for (next_pages) |*page| {
            const mut_tiles: []home_tiles.Tile = @constCast(page.tiles);
            for (mut_tiles) |*tile| {
                if (tile.id == new_id) {
                    tile.folder_shortcut = cfg;
                    break;
                }
            }
        }
        persistPages(store, next_pages);
    }
}

pub fn saveScreenshotShowcaseTile(store: *config.Store, editor: *const ScreenshotShowcaseEditor) void {
    const arena = dvui.currentWindow().arena();
    const doc = store.snapshot();
    const pages = home_tiles.resolve(doc.home_pages);
    const interval_s: u8 = if (editor.autoplay)
        std.math.clamp(editor.interval_s, home_tiles.min_screenshot_showcase_interval_s, home_tiles.max_screenshot_showcase_interval_s)
    else
        0;
    const cfg: home_tiles.ScreenshotShowcaseTile = .{
        .source = editor.source,
        .instance_id = if (editor.source == .instance) editor.instanceId() else null,
        .max_count = std.math.clamp(editor.max_count, home_tiles.min_screenshot_showcase_count, home_tiles.max_screenshot_showcase_count),
        .interval_s = interval_s,
        .fit = editor.fit,
        .show_caption = editor.show_caption,
    };
    if (editor.editing_tile_id) |tile_id| {
        const next_pages = arena.alloc(home_tiles.Page, pages.len) catch return;
        @memcpy(next_pages, pages);
        for (pages, 0..) |page, p| {
            for (page.tiles, 0..) |tile, i| {
                if (tile.id != tile_id) continue;
                const tiles = arena.alloc(home_tiles.Tile, page.tiles.len) catch return;
                @memcpy(tiles, page.tiles);
                tiles[i].screenshot_showcase = cfg;
                next_pages[p].tiles = tiles;
                persistPages(store, next_pages);
                return;
            }
        }
    } else {
        const new_id = home_tiles.nextTileId(pages);
        const next_pages = home_tiles.addTileAtGrid(arena, pages, editor.target_page, .screenshot_showcase, editor.target_col, editor.target_row, null, doc.settings.home.gridSize()) catch return;
        for (next_pages) |*page| {
            const mut_tiles: []home_tiles.Tile = @constCast(page.tiles);
            for (mut_tiles) |*tile| {
                if (tile.id == new_id) {
                    tile.screenshot_showcase = cfg;
                    break;
                }
            }
        }
        persistPages(store, next_pages);
    }
}

pub fn saveSkin3dTile(store: *config.Store, editor: *const Skin3dTileEditor) void {
    const arena = dvui.currentWindow().arena();
    const doc = store.snapshot();
    const pages = home_tiles.resolve(doc.home_pages);
    const cfg: home_tiles.Skin3dTile = .{
        .source = editor.source,
        .account_id = if (editor.source == .account) editor.accountId() else null,
        .custom_skin_path = if (editor.source == .custom_file) editor.customSkinPath() else null,
        .custom_model = editor.custom_model,
        .show_cape = editor.show_cape,
        .custom_cape_path = if (editor.show_cape) editor.customCapePath() else null,
        .animation = editor.animation,
        .auto_reset = editor.auto_reset,
        .follow_mouse = editor.follow_mouse,
        .background = editor.background,
        .background_color = if (editor.background == .solid) editor.bgColor() else null,
        .background_image_path = if (editor.background == .image) editor.bgImagePath() else null,
        .background_image_fit = editor.bg_image_fit,
    };
    if (cfg.background_image_path) |p| media.invalidateTileImage(p);
    if (cfg.custom_skin_path) |p| skin_media.invalidateLocalFile(p, false);
    if (cfg.custom_cape_path) |p| skin_media.invalidateLocalFile(p, true);
    if (editor.editing_tile_id) |tile_id| {
        const next_pages = arena.alloc(home_tiles.Page, pages.len) catch return;
        @memcpy(next_pages, pages);
        for (pages, 0..) |page, p| {
            for (page.tiles, 0..) |tile, i| {
                if (tile.id != tile_id) continue;
                const old_cfg = tile.resolvedSkin3d();
                if (old_cfg.background_image_path) |old_path| media.invalidateTileImage(old_path);
                if (old_cfg.custom_skin_path) |old_path| skin_media.invalidateLocalFile(old_path, false);
                if (old_cfg.custom_cape_path) |old_path| skin_media.invalidateLocalFile(old_path, true);
                const tiles = arena.alloc(home_tiles.Tile, page.tiles.len) catch return;
                @memcpy(tiles, page.tiles);
                tiles[i].skin_3d = cfg;
                next_pages[p].tiles = tiles;
                persistPages(store, next_pages);
                return;
            }
        }
    } else {
        const new_id = home_tiles.nextTileId(pages);
        const next_pages = home_tiles.addTileAtGrid(arena, pages, editor.target_page, .skin_3d, editor.target_col, editor.target_row, null, doc.settings.home.gridSize()) catch return;
        for (next_pages) |*page| {
            const mut_tiles: []home_tiles.Tile = @constCast(page.tiles);
            for (mut_tiles) |*tile| {
                if (tile.id == new_id) {
                    tile.skin_3d = cfg;
                    break;
                }
            }
        }
        persistPages(store, next_pages);
    }
}

pub fn saveSelectAccountTile(store: *config.Store, editor: *const SelectAccountTileEditor) void {
    const tile_id = editor.editing_tile_id orelse return;
    const arena = dvui.currentWindow().arena();
    const doc = store.snapshot();
    const pages = home_tiles.resolve(doc.home_pages);
    const cfg: home_tiles.SelectAccountTile = .{
        .show_avatar = editor.show_avatar,
        .show_account_type = editor.show_account_type,
        .align_x = editor.align_x,
        .show_background = editor.show_background,
    };
    const next_pages = arena.alloc(home_tiles.Page, pages.len) catch return;
    @memcpy(next_pages, pages);
    for (pages, 0..) |page, p| {
        for (page.tiles, 0..) |tile, i| {
            if (tile.id != tile_id) continue;
            const tiles = arena.alloc(home_tiles.Tile, page.tiles.len) catch return;
            @memcpy(tiles, page.tiles);
            tiles[i].select_account = cfg;
            next_pages[p].tiles = tiles;
            persistPages(store, next_pages);
            return;
        }
    }
}

pub fn saveSelectGameTile(store: *config.Store, editor: *const SelectGameTileEditor) void {
    const tile_id = editor.editing_tile_id orelse return;
    const arena = dvui.currentWindow().arena();
    const doc = store.snapshot();
    const pages = home_tiles.resolve(doc.home_pages);
    const cfg: home_tiles.SelectGameTile = .{
        .show_world_picker = editor.show_world_picker,
    };
    const next_pages = arena.alloc(home_tiles.Page, pages.len) catch return;
    @memcpy(next_pages, pages);
    for (pages, 0..) |page, p| {
        for (page.tiles, 0..) |tile, i| {
            if (tile.id != tile_id) continue;
            const tiles = arena.alloc(home_tiles.Tile, page.tiles.len) catch return;
            @memcpy(tiles, page.tiles);
            tiles[i].select_game = cfg;
            next_pages[p].tiles = tiles;
            persistPages(store, next_pages);
            return;
        }
    }
}

pub fn resolveFolderShortcutPath(
    arena: std.mem.Allocator,
    doc: *const config.Document,
    paths: ?*const instances.Paths,
    page_target: LaunchTarget,
    cfg: home_tiles.FolderShortcutTile,
) ?[]const u8 {
    switch (cfg.target) {
        .launcher_root => return if (paths) |p| p.root else null,
        .minecraft_root => return if (paths) |p| p.minecraft else null,
        .custom => return cfg.custom_path,
        .instance_dir, .instance_mods, .instance_saves, .instance_screenshots, .instance_resourcepacks => {
            const p = paths orelse return null;
            const inst = findInstance(doc, cfg.instance_id) orelse
                targetInstanceForSnapshot(doc, page_target) orelse
                findInstance(doc, doc.selected_instance) orelse
                return null;
            const game_dir = p.instanceDirectory(inst.name) catch return null;
            defer p.allocator.free(game_dir);
            return switch (cfg.target) {
                .instance_dir => arena.dupe(u8, game_dir) catch null,
                .instance_mods => std.fs.path.join(arena, &.{ game_dir, "mods" }) catch null,
                .instance_saves => std.fs.path.join(arena, &.{ game_dir, "saves" }) catch null,
                .instance_screenshots => std.fs.path.join(arena, &.{ game_dir, "screenshots" }) catch null,
                .instance_resourcepacks => std.fs.path.join(arena, &.{ game_dir, "resourcepacks" }) catch null,
                else => null,
            };
        },
    }
}

pub fn hasServerTiles(doc: *const config.Document) bool {
    const pages = home_tiles.resolve(doc.home_pages);
    for (pages, 0..) |page, p| {
        const target = resolvePageTarget(doc, page, p);
        if (target.server_id != null) return true;
        for (page.tiles) |tile| {
            if (tile.kind == .quick_launch) {
                if (tile.quick_launch) |ql| {
                    if (ql.server_id != null) return true;
                }
            } else if (tile.kind == .recent_play) {
                for (doc.recent_launches) |rec| {
                    if (rec.server_id != null) return true;
                }
            }
        }
    }
    return false;
}
