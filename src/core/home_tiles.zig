//! Full-home fixed-grid paged tile workspace model and pure layout helpers.
//!
//! Each page is a fixed `grid_cols x grid_rows` (12x7) grid with its own bound
//! launch context `(account_id, instance_id / server_id, world_folder)` and up to
//! one page-scoped launch combo (`select_account`, `select_game`, `launch_game`),
//! plus any number of independent `quick_launch` tiles and feature shortcut tiles.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const grid_cols: u8 = 12;
pub const grid_rows: u8 = 7;
pub const min_grid_cols: u8 = 6;
pub const max_grid_cols: u8 = 20;
pub const min_grid_rows: u8 = 4;
pub const max_grid_rows: u8 = 12;
pub const max_pages: u8 = 16;

pub const GridSize = struct {
    cols: u8 = grid_cols,
    rows: u8 = grid_rows,
};

pub const CellMode = enum { square, stretch };
pub const SpacingPreset = enum { compact, normal, relaxed };
pub const PaginationVisibility = enum { always, multi_page, hidden };
pub const UpdateChannel = enum { stable, dev };

pub const min_news_carousel_count: u8 = 1;
pub const max_news_carousel_count: u8 = 12;
pub const default_news_carousel_count: u8 = 5;
pub const min_news_carousel_interval_s: u8 = 3;
pub const max_news_carousel_interval_s: u8 = 15;
pub const default_news_carousel_interval_s: u8 = 6;

pub const NewsChannels = struct {
    official_news: bool = true,
    java_patch_notes: bool = true,
    zh_minecraft_wiki: bool = true,

    pub fn anyEnabled(self: NewsChannels) bool {
        return self.official_news or self.java_patch_notes or self.zh_minecraft_wiki;
    }

    pub fn enabledCount(self: NewsChannels) usize {
        var n: usize = 0;
        if (self.official_news) n += 1;
        if (self.java_patch_notes) n += 1;
        if (self.zh_minecraft_wiki) n += 1;
        return n;
    }
};

pub const Settings = struct {
    grid_cols: u8 = grid_cols,
    grid_rows: u8 = grid_rows,
    cell_mode: CellMode = .square,
    tile_gap: SpacingPreset = .normal,
    outer_margin: SpacingPreset = .normal,
    lock_layout: bool = false,
    wheel_paging: bool = true,
    wheel_invert: bool = false,
    pagination_visibility: PaginationVisibility = .multi_page,

    pub fn gridSize(self: Settings) GridSize {
        return .{
            .cols = std.math.clamp(self.grid_cols, min_grid_cols, max_grid_cols),
            .rows = std.math.clamp(self.grid_rows, min_grid_rows, max_grid_rows),
        };
    }

    pub fn valid(self: Settings) bool {
        return self.grid_cols >= min_grid_cols and self.grid_cols <= max_grid_cols and
            self.grid_rows >= min_grid_rows and self.grid_rows <= max_grid_rows;
    }
};

pub const Kind = enum {
    // Page-scoped launch combo (at most 1 of each per page)
    select_account,
    select_game,
    launch_game,
    // Independent one-click launch tile (unlimited)
    quick_launch,
    // Live content-container tiles
    tasks,
    notifications,
    news,
    news_carousel,
    update,
    // Custom & utility tiles (unlimited)
    text,
    image,
    note,
    recent_play,
    folder_shortcut,
    screenshot_showcase,
    skin_3d,
    // Feature entry tiles
    instances,
    mods,
    worlds,
    screenshots,
    java,
    servers,
    favorites,
    game_options,
    logs,
    settings,
    appearance,
    more,
};

pub fn isPageCombo(kind: Kind) bool {
    return switch (kind) {
        .select_account, .select_game, .launch_game => true,
        else => false,
    };
}

pub fn isContentContainer(kind: Kind) bool {
    return kind == .tasks or kind == .notifications or kind == .news or kind == .news_carousel or kind == .update;
}

pub fn isCustomTile(kind: Kind) bool {
    return switch (kind) {
        .text, .image, .note, .recent_play, .folder_shortcut, .screenshot_showcase, .skin_3d => true,
        else => false,
    };
}

pub fn isFeature(kind: Kind) bool {
    return !isPageCombo(kind) and kind != .quick_launch and !isContentContainer(kind) and !isCustomTile(kind);
}

pub const QuickLaunchIcon = enum {
    default,
    server,
    instance,
    world,
    world_or_server,
    none,
};

pub const QuickLaunchIconStyle = enum {
    rounded,
    backdrop,
    backdrop_right,
    backdrop_fill,

    pub fn isBackdrop(self: QuickLaunchIconStyle) bool {
        return self == .backdrop or self == .backdrop_right or self == .backdrop_fill;
    }
};

pub const QuickLaunchTextAlign = enum {
    left,
    right,
};

pub const QuickLaunch = struct {
    label: ?[]const u8 = null,
    account_id: ?[]const u8 = null,
    instance_id: ?[]const u8 = null,
    server_id: ?[]const u8 = null,
    world_folder: ?[]const u8 = null,
    icon_source: QuickLaunchIcon = .default,
    icon_style: QuickLaunchIconStyle = .rounded,
    text_align: QuickLaunchTextAlign = .left,
};

pub const min_text_font_size: u8 = 10;
pub const max_text_font_size: u8 = 72;
pub const default_text_font_size: u8 = 20;

pub const TextFontFamily = enum {
    body,
    heading,
    mono,
};

pub const TextAlignX = enum {
    left,
    center,
    right,
};

pub const TextAlignY = enum {
    top,
    center,
    bottom,
};

pub const TextTile = struct {
    text: []const u8 = "",
    font_size: u8 = default_text_font_size,
    font_family: TextFontFamily = .body,
    custom_font_family: ?[]const u8 = null,
    font_path: ?[]const u8 = null,
    align_x: TextAlignX = .center,
    align_y: TextAlignY = .center,
    /// Whether to render the card background and border.
    show_background: bool = true,
};

pub const ImageFit = enum {
    cover,
    contain,
};

pub const ImageTile = struct {
    path: ?[]const u8 = null,
    fit: ImageFit = .cover,
    /// Kept for backward-compatible config deserialization; cards always render with border.
    show_background: bool = true,
};

pub const NoteTile = struct {
    title: ?[]const u8 = null,
    body: []const u8 = "",
};

pub const min_recent_play_count: u8 = 1;
pub const max_recent_play_count: u8 = 10;
pub const default_recent_play_count: u8 = 5;
pub const min_recent_play_interval_s: u8 = 3;
pub const max_recent_play_interval_s: u8 = 15;
pub const default_recent_play_interval_s: u8 = 6;

pub const RecentPlayTile = struct {
    max_count: u8 = default_recent_play_count,
    /// 0 disables automatic rotation; otherwise seconds in [3, 15].
    interval_s: u8 = default_recent_play_interval_s,
    icon_source: QuickLaunchIcon = .default,
    icon_style: QuickLaunchIconStyle = .backdrop_fill,
    text_align: QuickLaunchTextAlign = .left,
};

pub const FolderTarget = enum {
    launcher_root,
    minecraft_root,
    instance_dir,
    instance_mods,
    instance_saves,
    instance_screenshots,
    instance_resourcepacks,
    custom,
};

pub const FolderShortcutTile = struct {
    label: ?[]const u8 = null,
    target: FolderTarget = .launcher_root,
    instance_id: ?[]const u8 = null,
    custom_path: ?[]const u8 = null,
};

pub const min_screenshot_showcase_count: u8 = 1;
pub const max_screenshot_showcase_count: u8 = 20;
pub const default_screenshot_showcase_count: u8 = 5;
pub const min_screenshot_showcase_interval_s: u8 = 3;
pub const max_screenshot_showcase_interval_s: u8 = 30;
pub const default_screenshot_showcase_interval_s: u8 = 8;

pub const ScreenshotSource = enum {
    recent,
    instance,
};

pub const ScreenshotShowcaseTile = struct {
    source: ScreenshotSource = .recent,
    instance_id: ?[]const u8 = null,
    max_count: u8 = default_screenshot_showcase_count,
    /// 0 disables automatic rotation; otherwise seconds in [3, 30].
    interval_s: u8 = default_screenshot_showcase_interval_s,
    fit: ImageFit = .cover,
    show_caption: bool = true,
};

pub const SkinSource = enum {
    page_account,
    account,
    custom_file,
};

pub const SkinModel = enum {
    classic,
    slim,
};

pub const SkinAnimation = enum {
    none,
    idle,
    walk,
    wave,
};

pub const SkinBackground = enum {
    panel,
    transparent,
    solid,
    image,
};

pub const Skin3dTile = struct {
    source: SkinSource = .page_account,
    account_id: ?[]const u8 = null,
    custom_skin_path: ?[]const u8 = null,
    custom_model: SkinModel = .classic,
    show_cape: bool = true,
    custom_cape_path: ?[]const u8 = null,
    animation: SkinAnimation = .idle,
    auto_reset: bool = true,
    follow_mouse: bool = true,
    background: SkinBackground = .panel,
    background_color: ?[]const u8 = null,
    background_image_path: ?[]const u8 = null,
    background_image_fit: ImageFit = .cover,
};

pub const SelectAccountTile = struct {
    show_avatar: bool = true,
    show_account_type: bool = true,
    align_x: TextAlignX = .left,
    show_background: bool = true,
};

pub const SelectGameTile = struct {
    show_world_picker: bool = true,
};

pub const Tile = struct {
    id: u32,
    kind: Kind,
    col: u8 = 0,
    row: u8 = 0,
    col_span: u8 = 2,
    row_span: u8 = 1,
    quick_launch: ?QuickLaunch = null,
    news_channels: ?NewsChannels = null,
    news_carousel_count: ?u8 = null,
    news_carousel_interval_s: ?u8 = null,
    update_channel: ?UpdateChannel = null,
    text_tile: ?TextTile = null,
    image_tile: ?ImageTile = null,
    note_tile: ?NoteTile = null,
    recent_play: ?RecentPlayTile = null,
    folder_shortcut: ?FolderShortcutTile = null,
    screenshot_showcase: ?ScreenshotShowcaseTile = null,
    skin_3d: ?Skin3dTile = null,
    select_account: ?SelectAccountTile = null,
    select_game: ?SelectGameTile = null,

    pub fn resolvedTextTile(self: Tile) TextTile {
        var cfg = self.text_tile orelse TextTile{};
        cfg.font_size = std.math.clamp(cfg.font_size, min_text_font_size, max_text_font_size);
        return cfg;
    }

    pub fn resolvedImageTile(self: Tile) ImageTile {
        return self.image_tile orelse ImageTile{};
    }

    pub fn resolvedNoteTile(self: Tile) NoteTile {
        return self.note_tile orelse NoteTile{};
    }

    pub fn resolvedRecentPlay(self: Tile) RecentPlayTile {
        var cfg = self.recent_play orelse RecentPlayTile{};
        cfg.max_count = std.math.clamp(cfg.max_count, min_recent_play_count, max_recent_play_count);
        if (cfg.interval_s > 0) {
            cfg.interval_s = std.math.clamp(cfg.interval_s, min_recent_play_interval_s, max_recent_play_interval_s);
        }
        return cfg;
    }

    pub fn resolvedFolderShortcut(self: Tile) FolderShortcutTile {
        return self.folder_shortcut orelse FolderShortcutTile{};
    }

    pub fn resolvedScreenshotShowcase(self: Tile) ScreenshotShowcaseTile {
        var cfg = self.screenshot_showcase orelse ScreenshotShowcaseTile{};
        cfg.max_count = std.math.clamp(cfg.max_count, min_screenshot_showcase_count, max_screenshot_showcase_count);
        if (cfg.interval_s > 0) {
            cfg.interval_s = std.math.clamp(cfg.interval_s, min_screenshot_showcase_interval_s, max_screenshot_showcase_interval_s);
        }
        return cfg;
    }

    pub fn resolvedSkin3d(self: Tile) Skin3dTile {
        return self.skin_3d orelse Skin3dTile{};
    }

    pub fn resolvedSelectAccount(self: Tile) SelectAccountTile {
        return self.select_account orelse SelectAccountTile{};
    }

    pub fn resolvedSelectGame(self: Tile) SelectGameTile {
        return self.select_game orelse SelectGameTile{};
    }

    pub fn resolvedUpdateChannel(self: Tile) UpdateChannel {
        return self.update_channel orelse .stable;
    }

    pub fn resolvedNewsChannels(self: Tile) NewsChannels {
        const ch = self.news_channels orelse NewsChannels{};
        return if (ch.anyEnabled()) ch else NewsChannels{};
    }

    pub fn resolvedNewsCarouselCount(self: Tile) u8 {
        const raw = self.news_carousel_count orelse default_news_carousel_count;
        return std.math.clamp(raw, min_news_carousel_count, max_news_carousel_count);
    }

    /// Returns 0 when auto-advance is disabled, otherwise seconds clamped to [3, 15].
    pub fn resolvedNewsCarouselIntervalSec(self: Tile) u8 {
        const raw = self.news_carousel_interval_s orelse default_news_carousel_interval_s;
        if (raw == 0) return 0;
        return std.math.clamp(raw, min_news_carousel_interval_s, max_news_carousel_interval_s);
    }
};

pub const Page = struct {
    is_home: bool = false,
    account_id: ?[]const u8 = null,
    instance_id: ?[]const u8 = null,
    server_id: ?[]const u8 = null,
    world_folder: ?[]const u8 = null,
    tiles: []const Tile = &.{},
};

pub const default_page0_tiles = [_]Tile{
    .{ .id = 1, .kind = .tasks, .col = 0, .row = 0, .col_span = 4, .row_span = 7 },
    .{ .id = 2, .kind = .notifications, .col = 4, .row = 0, .col_span = 4, .row_span = 7 },
};

pub const default_page1_tiles = [_]Tile{
    .{ .id = 3, .kind = .select_account, .col = 8, .row = 2, .col_span = 4, .row_span = 2 },
    .{ .id = 4, .kind = .select_game, .col = 8, .row = 4, .col_span = 4, .row_span = 2 },
    .{ .id = 5, .kind = .launch_game, .col = 8, .row = 6, .col_span = 4, .row_span = 1 },
    .{ .id = 6, .kind = .instances, .col = 0, .row = 0, .col_span = 3, .row_span = 3 },
    .{ .id = 7, .kind = .mods, .col = 3, .row = 1, .col_span = 3, .row_span = 2 },
    .{ .id = 8, .kind = .worlds, .col = 2, .row = 3, .col_span = 2, .row_span = 2 },
    .{ .id = 9, .kind = .game_options, .col = 0, .row = 3, .col_span = 2, .row_span = 2 },
    .{ .id = 10, .kind = .settings, .col = 3, .row = 0, .col_span = 3, .row_span = 1 },
    .{ .id = 11, .kind = .java, .col = 0, .row = 5, .col_span = 2, .row_span = 2 },
    .{ .id = 12, .kind = .servers, .col = 4, .row = 3, .col_span = 2, .row_span = 2 },
    .{ .id = 13, .kind = .favorites, .col = 2, .row = 5, .col_span = 4, .row_span = 2 },
};

pub const default_pages = [_]Page{
    .{ .tiles = &default_page0_tiles },
    .{ .is_home = true, .tiles = &default_page1_tiles },
};

pub fn resolve(configured: ?[]const Page) []const Page {
    if (configured) |pages| {
        if (pages.len > 0) return pages;
    }
    return &default_pages;
}

/// Returns the index of the page marked as the Home page (falling back to 0).
pub fn homePageIndex(pages: []const Page) usize {
    for (pages, 0..) |page, i| {
        if (page.is_home) return i;
    }
    return 0;
}

/// Marks `page_index` as the Home page and clears `is_home` on all other pages.
pub fn setHomePage(a: Allocator, current: []const Page, page_index: usize) ![]Page {
    const base_pages = if (current.len == 0) &default_pages else current;
    if (page_index >= base_pages.len) return error.InvalidHomeTile;
    const out = try a.alloc(Page, base_pages.len);
    for (base_pages, 0..) |page, i| {
        var next = page;
        next.is_home = (i == page_index);
        next.tiles = try a.dupe(Tile, page.tiles);
        out[i] = next;
    }
    return out;
}

pub fn defaultSpan(kind: Kind) struct { col_span: u8, row_span: u8 } {
    return switch (kind) {
        .news_carousel => .{ .col_span = 6, .row_span = 3 },
        .select_game, .tasks, .notifications, .news => .{ .col_span = 4, .row_span = 4 },
        .image, .note, .screenshot_showcase => .{ .col_span = 4, .row_span = 3 },
        .skin_3d => .{ .col_span = 2, .row_span = 3 },
        .select_account, .launch_game, .text, .recent_play => .{ .col_span = 4, .row_span = 2 },
        .quick_launch => .{ .col_span = 3, .row_span = 2 },
        else => .{ .col_span = 2, .row_span = 2 },
    };
}

pub fn inBoundsGrid(tile: Tile, grid: GridSize) bool {
    if (tile.id == 0) return false;
    if (tile.col_span == 0 or tile.row_span == 0) return false;
    if (@as(u16, tile.col) + tile.col_span > grid.cols) return false;
    if (@as(u16, tile.row) + tile.row_span > grid.rows) return false;
    return true;
}

pub fn inBounds(tile: Tile) bool {
    return inBoundsGrid(tile, .{});
}

pub fn rectsOverlap(a: Tile, b: Tile) bool {
    const a_right = @as(u16, a.col) + a.col_span;
    const b_right = @as(u16, b.col) + b.col_span;
    const a_bottom = @as(u16, a.row) + a.row_span;
    const b_bottom = @as(u16, b.row) + b.row_span;
    return a.col < b_right and b.col < a_right and a.row < b_bottom and b.row < a_bottom;
}

pub fn canPlaceGrid(tiles: []const Tile, candidate: Tile, ignore_id: ?u32, grid: GridSize) bool {
    if (!inBoundsGrid(candidate, grid)) return false;
    for (tiles) |existing| {
        if (ignore_id) |ignored| if (existing.id == ignored) continue;
        if (rectsOverlap(candidate, existing)) return false;
    }
    return true;
}

pub fn canPlace(tiles: []const Tile, candidate: Tile, ignore_id: ?u32) bool {
    return canPlaceGrid(tiles, candidate, ignore_id, .{});
}

pub fn pageHasKind(page: Page, kind: Kind) bool {
    for (page.tiles) |tile| if (tile.kind == kind) return true;
    return false;
}

pub fn anyPageHasKind(pages: []const Page, kind: Kind) bool {
    for (pages) |page| if (pageHasKind(page, kind)) return true;
    return false;
}

pub fn nextTileId(pages: []const Page) u32 {
    var max_id: u32 = 0;
    for (pages) |page| {
        for (page.tiles) |tile| {
            if (tile.id > max_id) max_id = tile.id;
        }
    }
    return max_id +| 1;
}

pub fn validate(pages: []const Page) !void {
    return validateWithGrid(pages, .{});
}

pub fn validateWithGrid(pages: []const Page, grid: GridSize) !void {
    if (pages.len > max_pages) return error.TooManyHomePages;
    const max_tiles_per_page: usize = @as(usize, grid.cols) * grid.rows;
    var seen_ids: [@as(usize, max_pages) * max_grid_cols * max_grid_rows]u32 = undefined;
    var seen_count: usize = 0;
    for (pages) |page| {
        if (page.tiles.len > max_tiles_per_page) return error.TooManyHomeTiles;
        var has_account = false;
        var has_game = false;
        var has_launch = false;
        for (page.tiles, 0..) |tile, i| {
            if (!inBoundsGrid(tile, grid)) return error.InvalidHomeTile;
            if (tile.kind != .quick_launch and tile.quick_launch != null) return error.InvalidHomeTile;
            if (tile.kind != .text and tile.text_tile != null) return error.InvalidHomeTile;
            if (tile.kind != .image and tile.image_tile != null) return error.InvalidHomeTile;
            if (tile.kind != .note and tile.note_tile != null) return error.InvalidHomeTile;
            if (tile.kind != .recent_play and tile.recent_play != null) return error.InvalidHomeTile;
            if (tile.kind != .folder_shortcut and tile.folder_shortcut != null) return error.InvalidHomeTile;
            if (tile.kind != .screenshot_showcase and tile.screenshot_showcase != null) return error.InvalidHomeTile;
            if (tile.kind != .skin_3d and tile.skin_3d != null) return error.InvalidHomeTile;
            if (tile.kind != .select_account and tile.select_account != null) return error.InvalidHomeTile;
            if (tile.kind != .select_game and tile.select_game != null) return error.InvalidHomeTile;
            if (tile.text_tile) |t| {
                if (t.text.len > 2048 or !std.unicode.utf8ValidateSlice(t.text)) return error.InvalidHomeTile;
                if (t.custom_font_family) |cf| if (cf.len > 256 or !std.unicode.utf8ValidateSlice(cf)) return error.InvalidHomeTile;
                if (t.font_path) |fp| if (fp.len > 4096 or !std.unicode.utf8ValidateSlice(fp)) return error.InvalidHomeTile;
            }
            if (tile.image_tile) |img| {
                if (img.path) |p| if (p.len > 4096 or !std.unicode.utf8ValidateSlice(p)) return error.InvalidHomeTile;
            }
            if (tile.note_tile) |n| {
                if (n.title) |t| if (t.len > 256 or !std.unicode.utf8ValidateSlice(t)) return error.InvalidHomeTile;
                if (n.body.len > 8192 or !std.unicode.utf8ValidateSlice(n.body)) return error.InvalidHomeTile;
            }
            if (tile.folder_shortcut) |fs| {
                if (fs.label) |l| if (l.len > 256 or !std.unicode.utf8ValidateSlice(l)) return error.InvalidHomeTile;
                if (fs.instance_id) |id| if (id.len > 256 or !std.unicode.utf8ValidateSlice(id)) return error.InvalidHomeTile;
                if (fs.custom_path) |p| if (p.len > 4096 or !std.unicode.utf8ValidateSlice(p)) return error.InvalidHomeTile;
            }
            if (tile.screenshot_showcase) |ss| {
                if (ss.instance_id) |id| if (id.len > 256 or !std.unicode.utf8ValidateSlice(id)) return error.InvalidHomeTile;
            }
            if (tile.skin_3d) |s3d| {
                if (s3d.account_id) |id| if (id.len > 256 or !std.unicode.utf8ValidateSlice(id)) return error.InvalidHomeTile;
                if (s3d.custom_skin_path) |p| if (p.len > 4096 or !std.unicode.utf8ValidateSlice(p)) return error.InvalidHomeTile;
                if (s3d.custom_cape_path) |p| if (p.len > 4096 or !std.unicode.utf8ValidateSlice(p)) return error.InvalidHomeTile;
                if (s3d.background_color) |c| if (c.len > 32 or !std.unicode.utf8ValidateSlice(c)) return error.InvalidHomeTile;
                if (s3d.background_image_path) |p| if (p.len > 4096 or !std.unicode.utf8ValidateSlice(p)) return error.InvalidHomeTile;
            }
            switch (tile.kind) {
                .select_account => {
                    if (has_account) return error.DuplicatePageComboTile;
                    has_account = true;
                },
                .select_game => {
                    if (has_game) return error.DuplicatePageComboTile;
                    has_game = true;
                },
                .launch_game => {
                    if (has_launch) return error.DuplicatePageComboTile;
                    has_launch = true;
                },
                else => {},
            }
            for (seen_ids[0..seen_count]) |prev_id| {
                if (prev_id == tile.id) return error.DuplicateHomeTileId;
            }
            seen_ids[seen_count] = tile.id;
            seen_count += 1;
            for (page.tiles[0..i]) |previous| {
                if (rectsOverlap(previous, tile)) return error.OverlappingHomeTiles;
            }
        }
    }
}

pub const Slot = struct { col: u8, row: u8, col_span: u8, row_span: u8 };

pub fn findSlot(tiles: []const Tile, preferred_w: u8, preferred_h: u8, ignore_id: ?u32) ?Slot {
    return findSlotGrid(tiles, preferred_w, preferred_h, ignore_id, .{});
}

pub fn findSlotGrid(tiles: []const Tile, preferred_w: u8, preferred_h: u8, ignore_id: ?u32, grid: GridSize) ?Slot {
    const cw = @min(preferred_w, grid.cols);
    const ch = @min(preferred_h, grid.rows);
    if (findExactSlotGrid(tiles, cw, ch, ignore_id, grid)) |slot| return slot;
    if (cw != 1 or ch != 1) {
        if (findExactSlotGrid(tiles, 1, 1, ignore_id, grid)) |slot| return slot;
    }
    return null;
}

fn findExactSlotGrid(tiles: []const Tile, w: u8, h: u8, ignore_id: ?u32, grid: GridSize) ?Slot {
    if (w == 0 or h == 0 or w > grid.cols or h > grid.rows) return null;
    var row: u8 = 0;
    while (row + h <= grid.rows) : (row += 1) {
        var col: u8 = 0;
        while (col + w <= grid.cols) : (col += 1) {
            const candidate: Tile = .{ .id = 1, .kind = .instances, .col = col, .row = row, .col_span = w, .row_span = h };
            if (canPlaceGrid(tiles, candidate, ignore_id, grid)) return .{ .col = col, .row = row, .col_span = w, .row_span = h };
        }
    }
    return null;
}

/// Allocates a deep-shallow copy of `pages` (borrowing string slices from `pages`)
/// with a new tile placed on `page_index` (or a newly appended page if full).
/// Caller is expected to pass an arena allocator (or free returned page & tile slices).
pub fn addTileAt(
    a: Allocator,
    current: []const Page,
    page_index: usize,
    kind: Kind,
    preferred_col: ?u8,
    preferred_row: ?u8,
    quick_launch: ?QuickLaunch,
) ![]Page {
    return addTileAtGrid(a, current, page_index, kind, preferred_col, preferred_row, quick_launch, .{});
}

pub fn addTileAtGrid(
    a: Allocator,
    current: []const Page,
    page_index: usize,
    kind: Kind,
    preferred_col: ?u8,
    preferred_row: ?u8,
    quick_launch: ?QuickLaunch,
    grid: GridSize,
) ![]Page {
    const base_pages = if (current.len == 0) &default_pages else current;
    const start_page = @min(page_index, base_pages.len - 1);
    const id = nextTileId(base_pages);
    if (id == 0) return error.HomeTilesFull;
    const raw_span = defaultSpan(kind);
    const span = .{
        .col_span = @min(raw_span.col_span, grid.cols),
        .row_span = @min(raw_span.row_span, grid.rows),
    };
    const ql = if (kind == .quick_launch) (quick_launch orelse QuickLaunch{}) else null;

    if (isPageCombo(kind) and pageHasKind(base_pages[start_page], kind)) {
        return error.DuplicatePageComboTile;
    }

    // Try preferred position on start_page first, then any slot on start_page.
    var target_page: ?usize = null;
    var chosen_slot: ?Slot = null;
    if (preferred_col != null and preferred_row != null) {
        const col = @min(preferred_col.?, grid.cols - 1);
        const row = @min(preferred_row.?, grid.rows - 1);
        // Prefer full default span covering (col, row), trying the exact anchor first and then
        // shifting left/up near grid edges or neighbors before degrading to 1x1.
        const max_c: u8 = grid.cols - span.col_span;
        const max_r: u8 = grid.rows - span.row_span;
        const min_c: u8 = col -| (span.col_span - 1);
        const min_r: u8 = row -| (span.row_span - 1);
        const start_c: u8 = @min(col, max_c);
        const start_r: u8 = @min(row, max_r);

        var best_slot: ?Slot = null;
        var best_dist: u16 = std.math.maxInt(u16);
        var r_try: u8 = min_r;
        while (r_try <= start_r) : (r_try += 1) {
            var c_try: u8 = min_c;
            while (c_try <= start_c) : (c_try += 1) {
                const candidate: Tile = .{ .id = id, .kind = kind, .col = c_try, .row = r_try, .col_span = span.col_span, .row_span = span.row_span, .quick_launch = ql };
                if (canPlaceGrid(base_pages[start_page].tiles, candidate, null, grid)) {
                    const dc: u16 = @as(u16, col - c_try);
                    const dr: u16 = @as(u16, row - r_try);
                    const dist = dc + dr;
                    if (dist < best_dist) {
                        best_dist = dist;
                        best_slot = .{ .col = c_try, .row = r_try, .col_span = span.col_span, .row_span = span.row_span };
                    }
                }
            }
        }
        if (best_slot) |slot| {
            target_page = start_page;
            chosen_slot = slot;
        } else {
            const single: Tile = .{ .id = id, .kind = kind, .col = col, .row = row, .col_span = 1, .row_span = 1, .quick_launch = ql };
            if (canPlaceGrid(base_pages[start_page].tiles, single, null, grid)) {
                target_page = start_page;
                chosen_slot = .{ .col = col, .row = row, .col_span = 1, .row_span = 1 };
            }
        }
    }
    if (chosen_slot == null) {
        if (findSlotGrid(base_pages[start_page].tiles, span.col_span, span.row_span, null, grid)) |slot| {
            target_page = start_page;
            chosen_slot = slot;
        }
    }
    if (chosen_slot == null and !isPageCombo(kind)) {
        for (base_pages, 0..) |page, p| {
            if (p == start_page) continue;
            if (findSlotGrid(page.tiles, span.col_span, span.row_span, null, grid)) |slot| {
                target_page = p;
                chosen_slot = slot;
                break;
            }
        }
    }

    var new_pages: []Page = undefined;
    if (target_page) |p| {
        new_pages = try a.alloc(Page, base_pages.len);
        @memcpy(new_pages, base_pages);
        const old_tiles = base_pages[p].tiles;
        const tiles = try a.alloc(Tile, old_tiles.len + 1);
        @memcpy(tiles[0..old_tiles.len], old_tiles);
        const slot = chosen_slot.?;
        tiles[old_tiles.len] = .{
            .id = id,
            .kind = kind,
            .col = slot.col,
            .row = slot.row,
            .col_span = slot.col_span,
            .row_span = slot.row_span,
            .quick_launch = ql,
        };
        new_pages[p].tiles = tiles;
    } else {
        if (base_pages.len >= max_pages) return error.HomeTilesFull;
        new_pages = try a.alloc(Page, base_pages.len + 1);
        @memcpy(new_pages[0..base_pages.len], base_pages);
        const tiles = try a.alloc(Tile, 1);
        tiles[0] = .{
            .id = id,
            .kind = kind,
            .col = 0,
            .row = 0,
            .col_span = span.col_span,
            .row_span = span.row_span,
            .quick_launch = ql,
        };
        new_pages[base_pages.len] = .{ .tiles = tiles };
    }
    return new_pages;
}

pub fn removeTileById(a: Allocator, current: []const Page, tile_id: u32) ![]Page {
    for (current, 0..) |page, p| {
        for (page.tiles, 0..) |tile, idx| {
            if (tile.id != tile_id) continue;
            const new_pages = try a.alloc(Page, current.len);
            @memcpy(new_pages, current);
            const tiles = try a.alloc(Tile, page.tiles.len - 1);
            @memcpy(tiles[0..idx], page.tiles[0..idx]);
            @memcpy(tiles[idx..], page.tiles[idx + 1 ..]);
            new_pages[p].tiles = tiles;
            return trimTrailingEmptyPages(a, new_pages);
        }
    }
    return error.HomeTileNotFound;
}

pub fn removeFeatureKind(a: Allocator, current: []const Page, kind: Kind) ![]Page {
    var removed = false;
    const new_pages = try a.alloc(Page, current.len);
    @memcpy(new_pages, current);
    for (current, 0..) |page, p| {
        var count: usize = 0;
        for (page.tiles) |tile| if (tile.kind != kind) {
            count += 1;
        } else {
            removed = true;
        };
        if (count == page.tiles.len) continue;
        const tiles = try a.alloc(Tile, count);
        var out: usize = 0;
        for (page.tiles) |tile| if (tile.kind != kind) {
            tiles[out] = tile;
            out += 1;
        };
        new_pages[p].tiles = tiles;
    }
    if (!removed) return error.HomeTileNotFound;
    return trimTrailingEmptyPages(a, new_pages);
}

fn trimTrailingEmptyPages(a: Allocator, pages: []Page) ![]Page {
    var len = pages.len;
    while (len > 1 and pages[len - 1].tiles.len == 0) : (len -= 1) {}
    if (len == pages.len) return pages;
    const trimmed = try a.alloc(Page, len);
    @memcpy(trimmed, pages[0..len]);
    return trimmed;
}

pub fn addEmptyPage(a: Allocator, current: []const Page) ![]Page {
    return insertEmptyPage(a, current, current.len);
}

pub fn insertEmptyPage(a: Allocator, current: []const Page, index: usize) ![]Page {
    if (current.len >= max_pages) return error.TooManyHomePages;
    const pos = @min(index, current.len);
    const new_pages = try a.alloc(Page, current.len + 1);
    @memcpy(new_pages[0..pos], current[0..pos]);
    new_pages[pos] = .{};
    @memcpy(new_pages[pos + 1 ..], current[pos..]);
    return new_pages;
}

pub fn removePage(a: Allocator, current: []const Page, page_index: usize) ![]Page {
    if (current.len <= 1 or page_index >= current.len) return error.InvalidHomePage;
    const removed_was_home = current[page_index].is_home;
    const new_pages = try a.alloc(Page, current.len - 1);
    @memcpy(new_pages[0..page_index], current[0..page_index]);
    @memcpy(new_pages[page_index..], current[page_index + 1 ..]);
    if (removed_was_home) {
        new_pages[0].is_home = true;
    }
    return new_pages;
}

pub const PlacementPreview = struct {
    col: u8,
    row: u8,
    col_span: u8,
    row_span: u8,
    valid: bool,
};

pub fn previewResize(tiles: []const Tile, tile: Tile, desired_w: u8, desired_h: u8) PlacementPreview {
    return previewResizeGrid(tiles, tile, desired_w, desired_h, .{});
}

pub fn previewResizeGrid(tiles: []const Tile, tile: Tile, desired_w: u8, desired_h: u8, grid: GridSize) PlacementPreview {
    const max_w: u8 = @max(1, grid.cols -| tile.col);
    const max_h: u8 = @max(1, grid.rows -| tile.row);
    const w = std.math.clamp(desired_w, 1, max_w);
    const h = std.math.clamp(desired_h, 1, max_h);
    const candidate: Tile = .{ .id = tile.id, .kind = tile.kind, .col = tile.col, .row = tile.row, .col_span = w, .row_span = h };
    return .{ .col = tile.col, .row = tile.row, .col_span = w, .row_span = h, .valid = canPlaceGrid(tiles, candidate, tile.id, grid) };
}

pub fn previewMove(tiles: []const Tile, tile: Tile, desired_col: i32, desired_row: i32) PlacementPreview {
    return previewMoveGrid(tiles, tile, desired_col, desired_row, .{});
}

pub fn previewMoveGrid(tiles: []const Tile, tile: Tile, desired_col: i32, desired_row: i32, grid: GridSize) PlacementPreview {
    const max_col: i32 = @max(0, @as(i32, grid.cols) - tile.col_span);
    const max_row: i32 = @max(0, @as(i32, grid.rows) - tile.row_span);
    const col: u8 = @intCast(std.math.clamp(desired_col, 0, max_col));
    const row: u8 = @intCast(std.math.clamp(desired_row, 0, max_row));
    const candidate: Tile = .{ .id = tile.id, .kind = tile.kind, .col = col, .row = row, .col_span = tile.col_span, .row_span = tile.row_span };
    return .{ .col = col, .row = row, .col_span = tile.col_span, .row_span = tile.row_span, .valid = canPlaceGrid(tiles, candidate, tile.id, grid) };
}

pub fn resizeTile(a: Allocator, current: []const Page, tile_id: u32, new_col_span: u8, new_row_span: u8) ![]Page {
    return resizeTileGrid(a, current, tile_id, new_col_span, new_row_span, .{});
}

pub fn resizeTileGrid(a: Allocator, current: []const Page, tile_id: u32, new_col_span: u8, new_row_span: u8, grid: GridSize) ![]Page {
    for (current, 0..) |page, p| {
        for (page.tiles, 0..) |tile, idx| {
            if (tile.id != tile_id) continue;
            var updated = tile;
            updated.col_span = new_col_span;
            updated.row_span = new_row_span;
            if (!canPlaceGrid(page.tiles, updated, tile.id, grid)) return error.InvalidHomeTile;
            const new_pages = try a.alloc(Page, current.len);
            @memcpy(new_pages, current);
            const tiles = try a.dupe(Tile, page.tiles);
            tiles[idx] = updated;
            new_pages[p].tiles = tiles;
            return new_pages;
        }
    }
    return error.HomeTileNotFound;
}

pub fn moveTile(a: Allocator, current: []const Page, tile_id: u32, new_col: u8, new_row: u8) ![]Page {
    return moveTileGrid(a, current, tile_id, new_col, new_row, .{});
}

pub fn moveTileGrid(a: Allocator, current: []const Page, tile_id: u32, new_col: u8, new_row: u8, grid: GridSize) ![]Page {
    for (current, 0..) |page, p| {
        for (page.tiles, 0..) |tile, idx| {
            if (tile.id != tile_id) continue;
            var updated = tile;
            updated.col = new_col;
            updated.row = new_row;
            if (!canPlaceGrid(page.tiles, updated, tile.id, grid)) return error.InvalidHomeTile;
            const new_pages = try a.alloc(Page, current.len);
            @memcpy(new_pages, current);
            const tiles = try a.dupe(Tile, page.tiles);
            tiles[idx] = updated;
            new_pages[p].tiles = tiles;
            return new_pages;
        }
    }
    return error.HomeTileNotFound;
}

pub fn moveTileToPage(a: Allocator, current: []const Page, tile_id: u32, target_page: usize) ![]Page {
    return moveTileToPageGrid(a, current, tile_id, target_page, .{});
}

pub fn moveTileToPageGrid(a: Allocator, current: []const Page, tile_id: u32, target_page: usize, grid: GridSize) ![]Page {
    if (target_page >= max_pages) return error.TooManyHomePages;
    var source_page: ?usize = null;
    var source_idx: ?usize = null;
    for (current, 0..) |page, p| {
        for (page.tiles, 0..) |tile, idx| {
            if (tile.id == tile_id) {
                source_page = p;
                source_idx = idx;
                break;
            }
        }
        if (source_page != null) break;
    }
    const sp = source_page orelse return error.HomeTileNotFound;
    const si = source_idx.?;
    if (sp == target_page) return try a.dupe(Page, current);
    const tile = current[sp].tiles[si];
    const dest_len = @max(current.len, target_page + 1);
    const dest_tiles: []const Tile = if (target_page < current.len) current[target_page].tiles else &.{};
    if (isPageCombo(tile.kind) and target_page < current.len and pageHasKind(current[target_page], tile.kind)) {
        return error.DuplicatePageComboTile;
    }
    const slot = findSlotGrid(dest_tiles, tile.col_span, tile.row_span, null, grid) orelse return error.PageFull;

    const new_pages = try a.alloc(Page, dest_len);
    for (new_pages, 0..) |*page, p| {
        page.* = if (p < current.len) current[p] else .{};
    }
    const reduced = try a.alloc(Tile, current[sp].tiles.len - 1);
    @memcpy(reduced[0..si], current[sp].tiles[0..si]);
    @memcpy(reduced[si..], current[sp].tiles[si + 1 ..]);
    new_pages[sp].tiles = reduced;

    const expanded = try a.alloc(Tile, dest_tiles.len + 1);
    @memcpy(expanded[0..dest_tiles.len], dest_tiles);
    var moved = tile;
    moved.col = slot.col;
    moved.row = slot.row;
    moved.col_span = slot.col_span;
    moved.row_span = slot.row_span;
    expanded[dest_tiles.len] = moved;
    new_pages[target_page].tiles = expanded;
    return trimTrailingEmptyPages(a, new_pages);
}

pub fn allFitGrid(pages: []const Page, grid: GridSize) bool {
    for (pages) |page| {
        for (page.tiles) |tile| {
            if (!inBoundsGrid(tile, grid)) return false;
        }
    }
    return true;
}

/// Reflows tiles that overflow `grid` so all pages remain valid after shrinking rows or columns.
pub fn reflowForGrid(a: Allocator, current: []const Page, grid: GridSize) ![]Page {
    const base_pages = if (current.len == 0) &default_pages else current;
    var page_lists: std.ArrayList(std.ArrayList(Tile)) = .empty;
    var page_meta: std.ArrayList(Page) = .empty;
    for (base_pages) |page| {
        try page_lists.append(a, .empty);
        try page_meta.append(a, page);
    }

    var overflow: std.ArrayList(struct { orig_page: usize, tile: Tile }) = .empty;
    for (base_pages, 0..) |page, p| {
        for (page.tiles) |tile| {
            if (inBoundsGrid(tile, grid) and canPlaceGrid(page_lists.items[p].items, tile, null, grid)) {
                try page_lists.items[p].append(a, tile);
            } else {
                try overflow.append(a, .{ .orig_page = p, .tile = tile });
            }
        }
    }

    for (overflow.items) |entry| {
        var t = entry.tile;
        t.col_span = @min(t.col_span, grid.cols);
        t.row_span = @min(t.row_span, grid.rows);
        const clamped_col = @min(t.col, grid.cols - t.col_span);
        const clamped_row = @min(t.row, grid.rows - t.row_span);

        var placed = false;
        // 1. Try clamped position on original page.
        var cand = t;
        cand.col = clamped_col;
        cand.row = clamped_row;
        if (canPlaceGrid(page_lists.items[entry.orig_page].items, cand, null, grid)) {
            try page_lists.items[entry.orig_page].append(a, cand);
            placed = true;
        }
        // 2. Try any free slot on original page.
        if (!placed) {
            if (findSlotGrid(page_lists.items[entry.orig_page].items, t.col_span, t.row_span, null, grid)) |slot| {
                cand = t;
                cand.col = slot.col;
                cand.row = slot.row;
                cand.col_span = slot.col_span;
                cand.row_span = slot.row_span;
                try page_lists.items[entry.orig_page].append(a, cand);
                placed = true;
            }
        }
        // 3. Try subsequent existing pages (respecting page-combo uniqueness).
        if (!placed) {
            for (page_lists.items, 0..) |*list, p| {
                if (p == entry.orig_page) continue;
                if (isPageCombo(t.kind)) {
                    var has_same = false;
                    for (list.items) |ex| if (ex.kind == t.kind) {
                        has_same = true;
                        break;
                    };
                    if (has_same) continue;
                }
                if (findSlotGrid(list.items, t.col_span, t.row_span, null, grid)) |slot| {
                    cand = t;
                    cand.col = slot.col;
                    cand.row = slot.row;
                    cand.col_span = slot.col_span;
                    cand.row_span = slot.row_span;
                    try list.append(a, cand);
                    placed = true;
                    break;
                }
            }
        }
        // 4. Append a new page if room permits.
        if (!placed and page_lists.items.len < max_pages) {
            var new_list: std.ArrayList(Tile) = .empty;
            cand = t;
            cand.col = 0;
            cand.row = 0;
            try new_list.append(a, cand);
            try page_lists.append(a, new_list);
            try page_meta.append(a, .{});
            placed = true;
        }
        if (!placed) return error.HomeTilesFull;
    }

    const out = try a.alloc(Page, page_lists.items.len);
    for (page_lists.items, 0..) |list, p| {
        var meta = page_meta.items[p];
        meta.tiles = try a.dupe(Tile, list.items);
        out[p] = meta;
    }
    return trimTrailingEmptyPages(a, out);
}

test "reflowForGrid preserves all tiles cleanly when shrinking 12x7 to 8x6" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const small: GridSize = .{ .cols = 8, .rows = 6 };
    try std.testing.expect(!allFitGrid(&default_pages, small));
    const reflowed = try reflowForGrid(a, &default_pages, small);
    try validateWithGrid(reflowed, small);
    var total: usize = 0;
    for (reflowed) |page| total += page.tiles.len;
    try std.testing.expectEqual(default_page0_tiles.len + default_page1_tiles.len, total);
}

test "default home page layout is valid and includes combo, default features, and containers" {
    try validate(&default_pages);
    try std.testing.expectEqual(@as(usize, 2), default_pages.len);
    try std.testing.expectEqual(@as(usize, 1), homePageIndex(&default_pages));
    try std.testing.expect(pageHasKind(default_pages[0], .tasks));
    try std.testing.expect(pageHasKind(default_pages[0], .notifications));
    try std.testing.expect(pageHasKind(default_pages[1], .select_account));
    try std.testing.expect(pageHasKind(default_pages[1], .select_game));
    try std.testing.expect(pageHasKind(default_pages[1], .launch_game));
    try std.testing.expect(pageHasKind(default_pages[1], .instances));
    try std.testing.expect(pageHasKind(default_pages[1], .mods));
    try std.testing.expect(pageHasKind(default_pages[1], .worlds));
    try std.testing.expect(pageHasKind(default_pages[1], .game_options));
    try std.testing.expect(pageHasKind(default_pages[1], .settings));
    try std.testing.expect(pageHasKind(default_pages[1], .java));
    try std.testing.expect(pageHasKind(default_pages[1], .servers));
    try std.testing.expect(pageHasKind(default_pages[1], .favorites));
}

test "setHomePage switches home flag and survives left page insertion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const p0_home = try setHomePage(a, &default_pages, 0);
    try std.testing.expectEqual(@as(usize, 0), homePageIndex(p0_home));
    try std.testing.expect(p0_home[0].is_home);
    try std.testing.expect(!p0_home[1].is_home);

    const shifted = try insertEmptyPage(a, p0_home, 0);
    try std.testing.expectEqual(@as(usize, 1), homePageIndex(shifted));
}

test "page combo tiles enforce one per page while quick_launch allows multiples" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Second launch_game on page 1 is rejected.
    try std.testing.expectError(error.DuplicatePageComboTile, addTileAt(a, &default_pages, 1, .launch_game, 6, 0, null));

    // Adding a new page allows its own independent launch combo.
    const three_pages = try addEmptyPage(a, &default_pages);
    const with_p3_account = try addTileAt(a, three_pages, 2, .select_account, 0, 0, null);
    const with_p3_launch = try addTileAt(a, with_p3_account, 2, .launch_game, 0, 2, null);
    try validate(with_p3_launch);
    try std.testing.expect(pageHasKind(with_p3_launch[2], .select_account));
    try std.testing.expect(pageHasKind(with_p3_launch[2], .launch_game));

    // Multiple quick_launch tiles on the same page are allowed (placed on page 2 which has open slots).
    const ql1 = try addTileAt(a, with_p3_launch, 2, .quick_launch, 4, 0, .{ .label = "Survival", .instance_id = "inst-1" });
    const ql2 = try addTileAt(a, ql1, 2, .quick_launch, 8, 0, .{ .label = "SMP", .server_id = "srv-1" });
    try validate(ql2);
    try std.testing.expectEqual(@as(usize, 4), ql2[2].tiles.len);
}

test "drag move resize and cross-page move enforce bounds and collision checks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const base_tiles = [_]Tile{
        .{ .id = 5, .kind = .mods, .col = 8, .row = 0, .col_span = 4, .row_span = 2 },
        .{ .id = 6, .kind = .worlds, .col = 4, .row = 2, .col_span = 4, .row_span = 2 },
        .{ .id = 7, .kind = .game_options, .col = 8, .row = 2, .col_span = 4, .row_span = 2 },
    };
    const base_pages = [_]Page{.{ .tiles = &base_tiles }};

    // Move game_options (id=7, col=8, row=2, 4x2) to (0, 5).
    const moved = try moveTile(a, &base_pages, 7, 0, 5);
    try validate(moved);
    try std.testing.expectEqual(@as(u8, 5), moved[0].tiles[2].row);

    // Moving game_options onto mods (8, 0) must fail.
    try std.testing.expectError(error.InvalidHomeTile, moveTile(a, moved, 7, 8, 0));
    try std.testing.expect(!previewMove(moved[0].tiles, moved[0].tiles[2], 8, 0).valid);

    // Expanding worlds (id=6, col=4, row=2, 4x2) into (8x4) succeeds since (8,2) is now free.
    const resized = try resizeTile(a, moved, 6, 8, 4);
    try validate(resized);
    try std.testing.expectEqual(@as(u8, 8), resized[0].tiles[1].col_span);
    try std.testing.expectEqual(@as(u8, 4), resized[0].tiles[1].row_span);

    // Cross-page move creates page 1, and removing it trims empty trailing page.
    const on_page1 = try moveTileToPage(a, resized, 7, 1);
    try validate(on_page1);
    try std.testing.expectEqual(@as(usize, 2), on_page1.len);
    const trimmed = try removeTileById(a, on_page1, 7);
    try validate(trimmed);
    try std.testing.expectEqual(@as(usize, 1), trimmed.len);
}

test "addTileAt clamps near grid edges to preserve default span before degrading to 1x1" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const open_pages = [_]Page{.{ .tiles = &default_page0_tiles }};

    // Right-clicking bottom-right corner (11, 6) for a 2x2 feature tile shifts to (10, 5) with full 2x2 span.
    const added = try addTileAt(a, &open_pages, 0, .java, 11, 6, null);
    try validate(added);
    const tile = added[0].tiles[added[0].tiles.len - 1];
    try std.testing.expectEqual(@as(u8, 10), tile.col);
    try std.testing.expectEqual(@as(u8, 5), tile.row);
    try std.testing.expectEqual(@as(u8, 2), tile.col_span);
    try std.testing.expectEqual(@as(u8, 2), tile.row_span);
}

test "news_carousel tile metadata and count resolution" {
    try std.testing.expect(isContentContainer(.news_carousel));
    try std.testing.expect(!isFeature(.news_carousel));
    const span = defaultSpan(.news_carousel);
    try std.testing.expectEqual(@as(u8, 6), span.col_span);
    try std.testing.expectEqual(@as(u8, 3), span.row_span);

    const default_tile: Tile = .{ .id = 1, .kind = .news_carousel };
    try std.testing.expectEqual(default_news_carousel_count, default_tile.resolvedNewsCarouselCount());

    const low_tile: Tile = .{ .id = 2, .kind = .news_carousel, .news_carousel_count = 0 };
    try std.testing.expectEqual(min_news_carousel_count, low_tile.resolvedNewsCarouselCount());

    const high_tile: Tile = .{ .id = 3, .kind = .news_carousel, .news_carousel_count = 99 };
    try std.testing.expectEqual(max_news_carousel_count, high_tile.resolvedNewsCarouselCount());

    try std.testing.expectEqual(default_news_carousel_interval_s, default_tile.resolvedNewsCarouselIntervalSec());
    const manual_tile: Tile = .{ .id = 4, .kind = .news_carousel, .news_carousel_interval_s = 0 };
    try std.testing.expectEqual(@as(u8, 0), manual_tile.resolvedNewsCarouselIntervalSec());
    const fast_tile: Tile = .{ .id = 5, .kind = .news_carousel, .news_carousel_interval_s = 1 };
    try std.testing.expectEqual(min_news_carousel_interval_s, fast_tile.resolvedNewsCarouselIntervalSec());
    const slow_tile: Tile = .{ .id = 6, .kind = .news_carousel, .news_carousel_interval_s = 60 };
    try std.testing.expectEqual(max_news_carousel_interval_s, slow_tile.resolvedNewsCarouselIntervalSec());
}

test "custom tiles metadata, clamping, and validation" {
    for ([_]Kind{ .text, .image, .note, .recent_play, .folder_shortcut }) |k| {
        try std.testing.expect(isCustomTile(k));
        try std.testing.expect(!isFeature(k));
        const span = defaultSpan(k);
        try std.testing.expect(span.col_span >= 1 and span.row_span >= 1);
    }

    const text_tile: Tile = .{ .id = 1, .kind = .text, .text_tile = .{ .text = "Hello", .font_size = 2 } };
    try std.testing.expectEqual(min_text_font_size, text_tile.resolvedTextTile().font_size);

    const recent_tile: Tile = .{ .id = 2, .kind = .recent_play, .recent_play = .{ .max_count = 99, .interval_s = 1 } };
    try std.testing.expectEqual(max_recent_play_count, recent_tile.resolvedRecentPlay().max_count);
    try std.testing.expectEqual(min_recent_play_interval_s, recent_tile.resolvedRecentPlay().interval_s);

    const manual_recent: Tile = .{ .id = 3, .kind = .recent_play, .recent_play = .{ .max_count = 0, .interval_s = 0 } };
    try std.testing.expectEqual(min_recent_play_count, manual_recent.resolvedRecentPlay().max_count);
    try std.testing.expectEqual(@as(u8, 0), manual_recent.resolvedRecentPlay().interval_s);

    const valid_tiles = [_]Tile{
        .{ .id = 10, .kind = .text, .col = 0, .row = 0, .col_span = 4, .row_span = 2, .text_tile = .{ .text = "Hi", .font_size = 24 } },
        .{ .id = 11, .kind = .image, .col = 4, .row = 0, .col_span = 4, .row_span = 2, .image_tile = .{ .path = "/tmp/a.png", .fit = .contain } },
        .{ .id = 12, .kind = .note, .col = 8, .row = 0, .col_span = 4, .row_span = 2, .note_tile = .{ .title = "Todo", .body = "Check mods" } },
        .{ .id = 13, .kind = .recent_play, .col = 0, .row = 2, .col_span = 6, .row_span = 2, .recent_play = .{ .max_count = 5, .interval_s = 6, .icon_style = .backdrop_fill } },
        .{ .id = 14, .kind = .folder_shortcut, .col = 6, .row = 2, .col_span = 2, .row_span = 2, .folder_shortcut = .{ .target = .instance_mods } },
    };
    const pages = [_]Page{.{ .tiles = &valid_tiles }};
    try validate(&pages);
}

test "select_game tile defaults show_world_picker to true and rejects mismatched kinds" {
    const game_tile: Tile = .{ .id = 1, .kind = .select_game };
    try std.testing.expect(game_tile.resolvedSelectGame().show_world_picker);

    const hidden_tile: Tile = .{ .id = 2, .kind = .select_game, .select_game = .{ .show_world_picker = false } };
    try std.testing.expect(!hidden_tile.resolvedSelectGame().show_world_picker);

    const invalid_pages = [_]Page{.{
        .tiles = &.{.{ .id = 1, .kind = .select_account, .select_game = .{ .show_world_picker = false } }},
    }};
    try std.testing.expectError(error.InvalidHomeTile, validate(&invalid_pages));
}
