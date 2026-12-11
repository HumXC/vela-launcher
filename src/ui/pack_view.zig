//! Native pack discovery and installation presentation. Actions run after widgets close.
const std = @import("std");
const dvui = @import("dvui");
const components = @import("components.zig");
const i18n = @import("i18n.zig");
const theme = @import("theme.zig");
const config = @import("../core/config.zig");
const providers = @import("../core/content_providers.zig");
const manifest = @import("../core/content_manifest.zig");
const picker = @import("file_picker.zig");
const icons = @import("resource_icons.zig");
const java_manager = @import("../application/java_manager.zig");
const preview_types = @import("../application/version_preview_types.zig");
const java_picker = @import("java_creation_picker.zig");
const favorites = @import("../core/favorites.zig");
const favorites_batch_mod = @import("../application/favorites_batch_installer.zig");
const favorites_picker = @import("favorites_install_picker.zig");
const options_sync_picker = @import("game_options_sync_picker.zig");
const game_presets_mod = @import("../core/game_presets.zig");

pub const Route = enum { catalog, detail, local, confirm };
pub const Intent = union(enum) { search, refresh, page: u32, project: usize, back, import_file, choose_archive, inspect_archive, prepare, install, background, cancel, dismiss, retry_publication, view_instance, manual: usize, optional: struct { index: usize, include: bool } };
pub const Task = enum { none, working, complete, failed, canceled };
pub const Manual = struct { path: []const u8, url: []const u8, index: usize, verified: bool = false };
pub const Presentation = struct {
    busy: bool = false,
    curseforge_available: bool = false,
    pack: ?manifest.PackPlan = null,
    manual: []const Manual = &.{},
    ready: bool = false,
    task: Task = .none,
    stage: ?[]const u8 = null,
    fraction: ?f32 = null,
    details: @import("../core/tasks.zig").Details = .{},
    publication_pending: bool = false,
    canceling: bool = false,
    failure: ?anyerror = null,
    java_preview: preview_types.Snapshot = .{},
    registered_java: []const java_manager.Runtime = &.{},
    favorites: ?*favorites.Store = null,
    favorites_batch: ?*favorites_batch_mod.Controller = null,
    favorites_icons: ?*icons.Manager = null,
    document: ?*const config.Document = null,
    game_presets: ?*game_presets_mod.Store = null,
};
pub const Ui = struct {
    allocator: std.mem.Allocator,
    catalog_owner: std.heap.ArenaAllocator,
    detail_owner: std.heap.ArenaAllocator,
    catalog: []const providers.Project = &.{},
    project: ?providers.Project = null,
    versions: []const providers.Version = &.{},
    version_cached: []const bool = &.{},
    prefer_cached_version: bool = false,
    selected_version: usize = 0,
    route: Route = .catalog,
    return_route: Route = .detail,
    query: [513]u8 = @splat(0),
    submitted_query: [513]u8 = @splat(0),
    submitted_minecraft: [65]u8 = @splat(0),
    submitted_loader: usize = 0,
    submitted_provider: usize = 0,
    minecraft: [65]u8 = @splat(0),
    loader_choice: usize = 0,
    provider_choice: usize = 0,
    offset: u32 = 0,
    total: u64 = 0,
    searched: bool = false,
    name: [201]u8 = @splat(0),
    archive: [32769]u8 = @splat(0),
    catalog_scroll: dvui.ScrollInfo = .{},
    detail_scroll: dvui.ScrollInfo = .{},
    pending: ?Intent = null,
    failure: ?anyerror = null,
    alerted_failure: ?anyerror = null,
    picker_service: ?*picker.Service = null,
    picker_ticket: ?picker.Ticket = null,
    picker_manual: ?usize = null,
    active: bool = false,
    task_visible: bool = false,
    icon_cache: ?icons.Manager = null,
    java_choice: java_picker.State = .{},
    favorites_choice: favorites_picker.State = .{},
    options_sync: options_sync_picker.State = .{},

    pub fn init(a: std.mem.Allocator) Ui {
        return .{ .allocator = a, .catalog_owner = .init(a), .detail_owner = .init(a) };
    }
    pub fn deinit(self: *Ui) void {
        self.favorites_choice.deinit(self.allocator);
        self.discardPicker();
        if (self.icon_cache) |*cache| cache.deinit();
        self.detail_owner.deinit();
        self.catalog_owner.deinit();
    }
    pub fn discardPicker(self: *Ui) void {
        if (self.picker_ticket) |ticket| if (self.picker_service) |service| service.discard(ticket);
        self.picker_ticket = null;
        self.picker_manual = null;
    }
    pub fn queue(self: *Ui, intent: Intent) void {
        if (self.pending == null) self.pending = intent;
    }
    pub fn acceptCatalog(self: *Ui, projects: []const providers.Project, total: u64) !void {
        var next = std.heap.ArenaAllocator.init(self.allocator);
        errdefer next.deinit();
        const values = try copy([]const providers.Project, next.allocator(), projects);
        self.catalog_owner.deinit();
        self.catalog_owner = next;
        self.catalog = values;
        self.total = total;
        self.searched = true;
    }
    pub fn openProject(self: *Ui, index: usize) !void {
        if (index >= self.catalog.len) return error.NoProject;
        var next = std.heap.ArenaAllocator.init(self.allocator);
        errdefer next.deinit();
        const project = try copy(providers.Project, next.allocator(), self.catalog[index]);
        self.detail_owner.deinit();
        self.detail_owner = next;
        self.project = project;
        self.versions = &.{};
        self.version_cached = &.{};
        self.selected_version = 0;
        self.detail_scroll = .{};
        self.route = .detail;
    }
    pub fn acceptVersions(self: *Ui, versions: []const providers.Version, cached: []const bool, prefer_cached: bool) !void {
        var next = std.heap.ArenaAllocator.init(self.allocator);
        errdefer next.deinit();
        const project = try copy(?providers.Project, next.allocator(), self.project);
        const owned = try copy([]const providers.Version, next.allocator(), versions);
        const owned_cached = try next.allocator().alloc(bool, versions.len);
        for (owned_cached, 0..) |*slot, i| slot.* = i < cached.len and cached[i];
        self.detail_owner.deinit();
        self.detail_owner = next;
        self.project = project;
        self.versions = owned;
        self.version_cached = owned_cached;
        self.selected_version = 0;
        if (prefer_cached) {
            for (owned_cached, 0..) |is_cached, i| {
                if (is_cached) {
                    self.selected_version = i;
                    break;
                }
            }
        }
    }
    pub fn version(self: *const Ui) ?providers.Version {
        return if (self.selected_version < self.versions.len) self.versions[self.selected_version] else null;
    }
};
fn copy(comptime T: type, a: std.mem.Allocator, value: T) anyerror!T {
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            var result: T = undefined;
            inline for (info.field_names, info.field_types) |name, F| @field(result, name) = try copy(F, a, @field(value, name));
            return result;
        },
        .@"union" => |info| {
            inline for (info.field_names, info.field_types) |name, F| if (std.meta.activeTag(value) == @field(info.tag_type.?, name)) return @unionInit(T, name, try copy(F, a, @field(value, name)));
            unreachable;
        },
        .optional => |info| return if (value) |v| try copy(info.child, a, v) else null,
        .pointer => |info| {
            if (info.size != .slice) return value;
            const out = try a.alloc(info.child, value.len);
            for (value, out) |v, *p| p.* = try copy(info.child, a, v);
            return out;
        },
        else => return value,
    }
}
pub fn text(buffer: []const u8) []const u8 {
    return buffer[0 .. std.mem.indexOfScalar(u8, buffer, 0) orelse buffer.len];
}
pub fn setText(buffer: []u8, value: []const u8) !void {
    if (value.len >= buffer.len) return error.TextTooLong;
    @memset(buffer, 0);
    @memcpy(buffer[0..value.len], value);
}
const fmt = components.fmt;
fn plain(src: std.builtin.SourceLocation, dir: @FieldType(dvui.BoxWidget.InitOptions, "dir"), options: dvui.Options) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = dir }, (dvui.Options{ .expand = .horizontal, .max_size_content = .width(0), .padding = .all(0), .margin = .all(0), .background = false }).override(options));
}
fn entry(src: std.builtin.SourceLocation, label: []const u8, placeholder: []const u8, buffer: []u8, standalone: bool) void {
    var input: dvui.TextEntryWidget = undefined;
    const font = theme.bodyFont();
    const geometry = theme.textEntryGeometry(font.textHeight(), 0);
    input.init(src, .{ .text = .{ .buffer = buffer } }, theme.controlOptions(font.textHeight()).override(.{ .label = .{ .text = label }, .expand = .horizontal, .max_size_content = .width(0), .min_size_content = geometry.content, .padding = geometry.padding, .margin = .all(0), .background = false, .color_fill = if (standalone) .{ .color = theme.panelColor(theme.colors.surface) } else null, .color_border = .{ .color = dvui.Color.transparent } }));
    const empty = input.len == 0;
    if (empty) _ = input.textLayout.selectionGet(0);
    input.processEvents();
    if (empty and input.textLayout.sel_move == .mouse) input.textLayout.sel_move = .none;
    theme.drawEntry(&input, standalone);
    const hint = components.EntryPlaceholder.capture(&input, true);
    theme.deinitEntry(&input);
    hint.draw(src, placeholder);
}
pub fn failureMessage(err: anyerror) []const u8 {
    const shared = @import("error_text.zig");
    return switch (err) {
        error.UnsupportedPackArchive, error.PackFormatMismatch => i18n.t().pack.err_unsupported_archive,
        error.SourcePolicyChanged => i18n.t().pack.err_source_policy_changed,
        error.ManualArchiveRequired => i18n.t().pack.err_manual_archive_required,
        error.UnresolvedPackReferences => i18n.t().pack.err_unresolved_refs,
        error.ManualFileRequired => i18n.t().pack.err_manual_file_required,
        error.PackGameCollision => i18n.t().pack.err_game_collision,
        else => shared.common(err) orelse shared.formatFallback(dvui.currentWindow().arena(), err),
    };
}
pub fn draw(ui: *Ui, state: Presentation, allowed: bool) void {
    const root = plain(@src(), .vertical, .{ .expand = .both, .tag = "pack-page" });
    defer root.deinit();
    const ready = allowed and !state.busy and ui.picker_ticket == null;
    {
        const heading = plain(@src(), .horizontal, .{ .margin = .{ .h = 16 } });
        defer heading.deinit();
        components.title(@src(), switch (ui.route) {
            .catalog => i18n.t().pack.title_catalog,
            .detail => i18n.t().pack.title_detail,
            .local => i18n.t().pack.title_local,
            .confirm => i18n.t().pack.title_confirm,
        });
    }
    if (ui.route == .catalog) searchControls(ui, state, ready);
    {
        const footer = plain(@src(), .horizontal, .{ .gravity_y = 1, .min_size_content = .height(48), .max_size_content = .height(48), .margin = .{ .y = 16 } });
        defer footer.deinit();
        const w = footer.data().contentRect().w;
        const bw: f32 = if (w < 480) 64 else 96;
        if (components.button(@src(), i18n.t().common.back, .{ .standalone = true, .enabled = allowed and state.task != .working, .rect = .{ .w = bw, .h = 48 }, .placement = .footer, .min_width = bw, .tag = "pack-back" })) ui.queue(.back);
        if (ui.route == .catalog) {
            if (components.button(@src(), i18n.t().pack.prev_page, .{ .standalone = true, .enabled = ready and ui.offset >= 40, .rect = .{ .x = bw + 8, .w = bw, .h = 48 }, .placement = .footer, .min_width = bw, .tag = "pack-previous" })) ui.queue(.{ .page = ui.offset - 40 });
            if (components.button(@src(), i18n.t().pack.next_page, .{ .standalone = true, .enabled = ready and @as(u64, ui.offset) + ui.catalog.len < ui.total and ui.offset <= std.math.maxInt(u32) - 40, .rect = .{ .x = 2 * (bw + 8), .w = bw, .h = 48 }, .placement = .footer, .min_width = bw, .tag = "pack-next" })) ui.queue(.{ .page = ui.offset + 40 });
            const import_x = @max(3 * (bw + 8), w - bw - 152);
            if (components.button(@src(), i18n.t().pack.import_from_file, .{ .standalone = true, .enabled = ready, .rect = .{ .x = import_x, .w = 144, .h = 48 }, .placement = .footer, .min_width = 144, .tag = "pack-import" })) ui.queue(.import_file);
            if (components.button(@src(), i18n.t().pack.refresh, .{ .standalone = true, .enabled = ready, .rect = .{ .x = import_x + 152, .w = bw, .h = 48 }, .placement = .footer, .min_width = bw, .tag = "pack-refresh" })) ui.queue(.refresh);
        } else if (ui.route == .detail) {
            if (components.button(@src(), i18n.t().pack.install_new_instance, .{ .standalone = true, .enabled = ready and ui.version() != null, .primary = true, .gravity_x = 1, .placement = .footer, .tag = "pack-prepare" })) ui.queue(.prepare);
        } else if (ui.route == .local) {
            if (components.button(@src(), i18n.t().pack.next_step, .{ .standalone = true, .enabled = ready and state.pack != null, .primary = true, .gravity_x = 1, .placement = .footer, .tag = "pack-next-import" })) ui.queue(.prepare);
        } else {
            const pack_mc: ?[]const u8 = if (state.pack) |p| p.minecraft_version else null;
            ui.java_choice.sync(java_picker.previewMajor(state.java_preview, pack_mc), state.registered_java);
            var confirm_label_buf: [64]u8 = undefined;
            const confirm_label = ui.java_choice.confirmButtonLabel(&confirm_label_buf);
            if (components.button(@src(), confirm_label, .{ .standalone = true, .enabled = ready and state.ready and text(&ui.name).len != 0, .primary = true, .gravity_x = 1, .placement = .footer, .tag = "pack-install" })) ui.queue(.install);
        }
    }
    const scroll = components.scrollArea(@src(), .{ .horizontal = .none, .scroll_info = if (ui.route == .catalog) &ui.catalog_scroll else &ui.detail_scroll }, .{ .expand = .both, .background = false, .padding = .all(0), .margin = .all(0), .border = .all(0) });
    defer scroll.deinit();
    // Task failures belong to the task dialog, including after it is dismissed.
    const display_failure: ?anyerror = if (state.task == .none and ui.failure != state.failure) ui.failure else null;
    if (components.shouldAlert(display_failure, &ui.alerted_failure)) |err| components.alert(@src(), i18n.t().pack.op_failed_title, failureMessage(err));
    switch (ui.route) {
        .catalog => catalog(ui, state, ready),
        .detail => detail(ui, state, ready),
        .local => local(ui, state, ready),
        .confirm => confirmation(ui, state, ready),
    }
}
fn searchControls(ui: *Ui, state: Presentation, ready: bool) void {
    const narrow = dvui.parentGet().data().contentRect().w < 680;
    {
        const row = plain(@src(), if (narrow) .vertical else .horizontal, .{ .margin = .{ .h = 16 } });
        defer row.deinit();
        {
            const query = plain(@src(), .vertical, .{ .margin = .{ .w = if (narrow) 0 else 16 } });
            defer query.deinit();
            entry(@src(), i18n.t().pack.search_label, i18n.t().pack.search_placeholder, &ui.query, true);
        }
        const source = plain(@src(), .horizontal, .{ .expand = if (narrow) .horizontal else .none, .min_size_content = .width(if (narrow) 0 else 324), .max_size_content = .width(if (narrow) 0 else 324), .margin = .{ .y = if (narrow) 8 else 0 } });
        defer source.deinit();
        const source_items = [_][]const u8{ "Modrinth", if (state.curseforge_available) "CurseForge" else i18n.t().pack.curseforge_unconfigured, i18n.t().pack.source_downloaded, i18n.t().pack.source_favorites };
        if (components.standaloneDropdown(@src(), i18n.t().pack.source_label, &source_items, .{ .choice = &ui.provider_choice }, .{}, .{ .expand = .horizontal, .margin = .{ .w = 8 }, .tag = "pack-source" }) and ready and (ui.provider_choice == 2 or ui.provider_choice == 3)) ui.queue(.search);
        if (components.button(@src(), if (state.busy) i18n.t().pack.searching else i18n.t().pack.search, .{ .enabled = ready, .primary = true, .min_width = 96, .placement = .footer, .tag = "pack-search" })) ui.queue(.search);
    }
    const filters = plain(@src(), .horizontal, .{ .margin = .{ .h = 16 } });
    defer filters.deinit();
    {
        const game = plain(@src(), .vertical, .{ .margin = .{ .w = 16 } });
        defer game.deinit();
        entry(@src(), i18n.t().pack.mc_version_filter, i18n.t().pack.all_mc_versions, &ui.minecraft, true);
    }
    const loader_items = [_][]const u8{ i18n.t().pack.all_loaders, "Fabric", "Forge", "NeoForge", "Quilt" };
    _ = components.standaloneDropdown(@src(), i18n.t().pack.loader_filter, &loader_items, .{ .choice = &ui.loader_choice }, .{}, .{ .expand = .horizontal, .margin = .all(0), .tag = "pack-loader" });
}
fn catalog(ui: *Ui, state: Presentation, ready: bool) void {
    if (state.busy) {
        components.hint(@src(), i18n.t().pack.searching_packs);
        _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.row_gap) });
    }
    if (ui.catalog.len == 0 and !state.busy and ui.failure == null and state.failure == null) components.emptyState(@src(), if (ui.submitted_provider == 2) i18n.t().pack.empty_downloaded else if (ui.submitted_provider == 3) i18n.t().pack.empty_favorites else if (ui.searched) i18n.t().pack.empty_searched else i18n.t().pack.empty_initial);
    const narrow = dvui.parentGet().data().contentRect().w < 540;
    for (ui.catalog, 0..) |project, i| {
        var fav_toggled = false;
        const is_fav = if (state.favorites) |store| store.isFavorite(project.provider, .modpack, project.id) else false;
        if (components.catalogCard(@src(), .{
            .id_extra = i,
            .row_tag = fmt("pack-project-row-{d}", .{i}),
            .action_tag = fmt("pack-project-{d}", .{i}),
            .title = project.name,
            .summary = project.summary,
            .enabled = ready,
            .narrow = narrow,
            .icon_cache = if (ui.icon_cache) |*cache| cache else null,
            .icon_url = project.icon_url,
            .fetch_icon = ready,
            .icon_size = 56,
            .favorite_button = state.favorites != null,
            .favorited = is_fav,
            .favorite_tag = fmt("pack-fav-{d}", .{i}),
            .favorite_toggled = &fav_toggled,
        })) ui.queue(.{ .project = i });
        if (fav_toggled) if (state.favorites) |store| {
            _ = store.toggleItem(.{
                .provider = project.provider,
                .kind = .modpack,
                .project_id = project.id,
                .name = project.name,
                .summary = project.summary,
                .official_page = project.official_page,
                .icon_url = project.icon_url,
            }) catch |err| {
                ui.failure = err;
            };
            if (ui.submitted_provider == 3 and ready) ui.queue(.search);
        };
    }
}
fn projectBitmap(ui: *Ui, url: ?[]const u8, request: bool) ?*const icons.Bitmap {
    const cache = if (ui.icon_cache) |*value| value else return null;
    if (request) return cache.get(url);
    const value = url orelse return null;
    for (cache.entries.items) |cached| if (std.mem.eql(u8, cached.url, value)) return cached.bitmap;
    return null;
}
fn detail(ui: *Ui, state: Presentation, ready: bool) void {
    if (ui.project) |project| {
        {
            const card = components.bentoPanel(@src(), .{ .expand = .horizontal, .padding = .{ .x = 23, .w = 23, .y = 15, .h = 15 }, .margin = .{ .h = 16 } });
            defer card.deinit();
            const row = plain(@src(), .horizontal, .{});
            defer row.deinit();
            if (state.favorites) |store| {
                const fav_box = plain(@src(), .horizontal, .{ .expand = .none, .gravity_x = 1, .gravity_y = 0.5, .margin = .{ .x = 12 } });
                defer fav_box.deinit();
                const is_fav = store.isFavorite(project.provider, .modpack, project.id);
                if (components.iconButton(@src(), if (is_fav) i18n.t().common.unfavorite else i18n.t().common.favorite, if (is_fav) dvui.entypo.star else dvui.entypo.star_outlined, .{
                    .enabled = ready,
                    .selected = is_fav,
                    .tag = "pack-detail-fav",
                })) {
                    _ = store.toggleItem(.{
                        .provider = project.provider,
                        .kind = .modpack,
                        .project_id = project.id,
                        .name = project.name,
                        .summary = project.summary,
                        .official_page = project.official_page,
                        .icon_url = project.icon_url,
                    }) catch |err| {
                        ui.failure = err;
                    };
                }
            }
            {
                const image = plain(@src(), .vertical, .{ .expand = .none, .min_size_content = .width(80), .max_size_content = .width(80), .tag = "pack-detail-icon" });
                defer image.deinit();
                const visible = !card.data().borderRectScale().r.intersect(dvui.clipGet()).empty();
                icons.draw(@src(), projectBitmap(ui, project.icon_url, ready and visible), 80, null);
            }
            const info = plain(@src(), .vertical, .{ .margin = .{ .x = 16 } });
            defer info.deinit();
            if (dvui.labelClick(@src(), "{s}", .{project.name}, .{}, .{ .tag = "pack-project-link", .font = theme.fontSized(18).withUnderline(.{}), .color_text = .{ .color = theme.colors.accent }, .padding = .all(0), .margin = .all(0) }) and ready) openPage(ui, project.official_page);
            components.text(@src(), project.summary, theme.colors.foreground);
        }
        const card = components.bentoPanel(@src(), .{ .expand = .horizontal, .padding = .{ .x = 23, .w = 23, .y = 15, .h = 15 } });
        defer card.deinit();
        components.fieldLabel(@src(), i18n.t().pack.choose_version);
        if (state.busy and state.task == .none) {
            components.hint(@src(), i18n.t().pack.loading_versions);
            return;
        }
        if (ui.versions.len == 0) {
            components.emptyState(@src(), i18n.t().pack.no_matching_versions);
            if (components.button(@src(), i18n.t().pack.retry, .{ .enabled = ready })) ui.queue(.refresh);
            return;
        }
        const labels = dvui.currentWindow().arena().alloc([]const u8, ui.versions.len) catch return;
        for (ui.versions, labels, 0..) |version, *label, i| {
            const is_cached = i < ui.version_cached.len and ui.version_cached[i];
            label.* = if (is_cached) i18n.fmt(i18n.t().pack.version_downloaded_fmt, .{ .name = version.name }) else version.name;
        }
        _ = components.dropdown(@src(), i18n.t().pack.pack_version_label, labels, .{ .choice = &ui.selected_version }, .{}, .{ .expand = .horizontal, .tag = "pack-version" });
        if (ui.version()) |version| {
            components.hint(@src(), i18n.fmt(i18n.t().pack.mc_version_fmt, .{ .version = if (version.minecraft_versions.len > 0) version.minecraft_versions[0] else i18n.t().pack.manifest_defined }));
            components.hint(@src(), i18n.fmt(i18n.t().pack.loader_fmt, .{ .loader = if (version.loaders.len > 0) version.loaders[0] else i18n.t().pack.manifest_defined }));
        }
    }
}
fn local(ui: *Ui, state: Presentation, ready: bool) void {
    {
        const card = components.bentoPanel(@src(), .{ .expand = .horizontal, .padding = .{ .x = 23, .w = 23, .y = 15, .h = 15 }, .margin = .{ .h = 16 } });
        defer card.deinit();
        components.fieldLabel(@src(), i18n.t().pack.pack_file_label);
        entry(@src(), i18n.t().pack.pack_archive_label, i18n.t().pack.pack_archive_placeholder, &ui.archive, false);
        if (components.button(@src(), i18n.t().pack.choose_file, .{ .enabled = ready, .tag = "pack-choose-archive" })) ui.queue(.choose_archive);
        if (components.button(@src(), i18n.t().pack.read_file, .{ .enabled = ready and text(&ui.archive).len != 0 })) ui.queue(.inspect_archive);
        components.hint(@src(), i18n.t().pack.archive_hint);
    }
    if (state.busy) components.hint(@src(), i18n.t().pack.checking_archive);
    if (state.pack) |pack| packSummary(pack);
}
fn packSummary(pack: manifest.PackPlan) void {
    const card = components.bentoPanel(@src(), .{ .expand = .horizontal, .padding = .{ .x = 23, .w = 23, .y = 15, .h = 15 }, .margin = .{ .h = 16 } });
    defer card.deinit();
    components.fieldLabel(@src(), fmt("{s} · {s}", .{ pack.name, pack.version }));
    components.text(@src(), fmt("Minecraft {s} / {s} {s}", .{ pack.minecraft_version, @tagName(pack.loader), pack.loader_version orelse "" }), theme.colors.foreground);
}
fn confirmation(ui: *Ui, state: Presentation, ready: bool) void {
    {
        const card = components.bentoPanel(@src(), .{ .expand = .horizontal, .padding = .{ .x = 23, .w = 23, .y = 15, .h = 15 }, .margin = .{ .h = 16 }, .tag = "pack-name-card" });
        defer card.deinit();
        components.fieldLabel(@src(), i18n.t().pack.instance_name_label);
        entry(@src(), i18n.t().pack.instance_name_label, i18n.t().pack.instance_name_placeholder, &ui.name, false);
    }
    if (state.pack) |pack| {
        packSummary(pack);
        java_picker.draw(@src(), &ui.java_choice, state.java_preview, pack.minecraft_version, state.registered_java, ready, "pack-confirm");
        favorites_picker.draw(@src(), ui.allocator, &ui.favorites_choice, state.favorites, state.favorites_batch, state.favorites_icons, pack.minecraft_version, pack.loader, ready, "pack-confirm");
        if (state.document) |doc| options_sync_picker.draw(@src(), &ui.options_sync, doc, state.game_presets, ready, "pack-confirm");
        var has_optional = false;
        for (0..pack.sourceFileCount()) |i| {
            if (!pack.sourceFile(i).required) {
                has_optional = true;
                break;
            }
        }
        if (has_optional or state.manual.len != 0) {
            const card = components.bentoPanel(@src(), .{ .expand = .horizontal, .padding = .{ .x = 23, .w = 23, .y = 15, .h = 15 } });
            defer card.deinit();
            components.fieldLabel(@src(), if (state.manual.len != 0 and !has_optional) i18n.t().pack.manual_download_required else i18n.t().pack.install_contents);
            for (0..pack.sourceFileCount()) |i| {
                const file = pack.sourceFile(i);
                if (file.required) continue;
                var selected = file.selected orelse false;
                if (dvui.checkbox(@src(), &selected, file.record.path, .{ .id_extra = i })) if (ready) ui.queue(.{ .optional = .{ .index = i, .include = selected } });
            }
            for (state.manual, 0..) |file, i| {
                const row = plain(@src(), .vertical, .{ .id_extra = i, .margin = .{ .y = 16 } });
                defer row.deinit();
                components.text(@src(), file.path, theme.colors.foreground);
                components.hint(@src(), if (file.verified) i18n.t().pack.manual_selected_hint else i18n.t().pack.manual_needed_hint);
                if (components.button(@src(), i18n.t().pack.open_download_page, .{ .enabled = ready })) openPage(ui, file.url);
                if (components.button(@src(), i18n.t().pack.choose_file, .{ .enabled = ready })) ui.queue(.{ .manual = file.index });
            }
        }
    }
}
fn openPage(ui: *Ui, url: []const u8) void {
    if (!providers.safeHttpsUrl(url)) {
        ui.failure = error.InvalidDownloadUrl;
        return;
    }
    if (!dvui.openURL(.{ .url = url })) ui.failure = error.OpenUrlFailed;
}
pub fn failureStage(stage: @import("../core/tasks.zig").Stage) []const u8 {
    return switch (stage) {
        .metadata => i18n.t().pack.fail_metadata,
        .downloading => i18n.t().pack.fail_downloading,
        .verifying => i18n.t().pack.fail_verifying,
        .extracting => i18n.t().pack.fail_extracting,
        .finalizing => i18n.t().pack.fail_finalizing,
        else => i18n.t().pack.fail_generic,
    };
}
pub fn dialogs(ui: *Ui, state: Presentation, allowed: bool) void {
    if (!ui.task_visible or state.task == .none) return;
    const task_modal = components.task_modal;
    const metrics = @import("instance_task_view.zig");
    var esc_triggered = false;
    const can_esc_bg = state.task == .working and !state.publication_pending and !state.canceling and allowed;
    const can_esc_close = state.task != .working and allowed;
    const window = task_modal.open(@src(), i18n.t().pack.task_modal_title, task_modal.default_height, null, if (can_esc_bg or can_esc_close) &esc_triggered else null);
    defer window.deinit();
    if (esc_triggered) {
        if (state.task == .working) ui.queue(.background) else ui.queue(.dismiss);
    }

    if (state.task == .working) {
        if (state.publication_pending) {
            const footer = task_modal.beginFooter(@src(), 1);
            defer footer.deinit();
            if (footer.action(@src(), 0, i18n.t().pack.retry_save_config, .{ .enabled = allowed, .primary = true })) ui.queue(.retry_publication);
        } else if (state.canceling) {
            const footer = task_modal.beginFooter(@src(), 1);
            defer footer.deinit();
            _ = footer.action(@src(), 0, i18n.t().pack.canceling, .{ .enabled = false, .tag = "pack-task-cancel" });
        } else {
            const footer = task_modal.beginFooter(@src(), 2);
            defer footer.deinit();
            if (footer.action(@src(), 0, i18n.t().pack.cancel_task, .{ .enabled = allowed, .tag = "pack-task-cancel" })) ui.queue(.cancel);
            if (footer.action(@src(), 1, i18n.t().pack.run_in_background, .{ .enabled = allowed, .primary = true, .tag = "pack-task-background" })) ui.queue(.background);
        }
    } else if (state.task == .complete) {
        const footer = task_modal.beginFooter(@src(), 2);
        defer footer.deinit();
        if (footer.action(@src(), 0, i18n.t().common.close, .{ .enabled = allowed })) ui.queue(.dismiss);
        if (footer.action(@src(), 1, i18n.t().pack.view_instance, .{ .enabled = allowed, .primary = true })) ui.queue(.view_instance);
    } else {
        const footer = task_modal.beginFooter(@src(), 1);
        defer footer.deinit();
        if (footer.action(@src(), 0, i18n.t().common.close, .{ .enabled = allowed, .primary = true })) ui.queue(.dismiss);
    }

    const failure = if (ui.failure != null) ui.failure else state.failure;
    const failed = state.task == .failed;
    const summary_sub = if (state.pack) |pack| fmt("{s} · {s}", .{ pack.name, pack.version }) else if (ui.project) |project| project.name else i18n.t().pack.default_instance_name;
    task_modal.drawHeader(@src(), .{
        .title = i18n.t().pack.task_modal_title,
        .title_color = if (failed) theme.colors.danger else null,
        .subtitle = summary_sub,
    });

    var amount_buffer: [64]u8 = undefined;
    var total_buffer: [64]u8 = undefined;
    var speed_buffer: [64]u8 = undefined;
    const overall_pct: f32 = if (state.task == .complete)
        1.0
    else if (state.details.total_bytes) |total|
        metrics.fraction(state.details.received, total)
    else if (state.details.total) |total|
        metrics.fraction(state.details.completed, total)
    else
        0.0;
    const stage_text = if (failed) failureStage(state.details.stage) else (state.stage orelse i18n.t().pack.stage_preparing);
    const bytes_summary = fmt("{s} / {s}", .{
        metrics.formatBytes(&amount_buffer, state.details.received) catch "—",
        if (state.details.total_bytes) |total| metrics.formatBytes(&total_buffer, total) catch "—" else i18n.t().pack.size_unknown,
    });
    const speed_summary = if (state.task == .working)
        metrics.formatSpeed(&speed_buffer, state.details.bytes_per_second, true) catch null
    else
        null;
    {
        const summary = task_modal.beginSummary(@src(), .{
            .stage = stage_text,
            .stage_color = if (failed) theme.colors.danger else if (state.task == .complete) theme.colors.accent else theme.colors.foreground,
            .right_metric = fmt("{d}%", .{@as(u32, @intFromFloat(@round(std.math.clamp(overall_pct, 0.0, 1.0) * 100.0)))}),
            .progress = overall_pct,
            .progress_color = if (failed) theme.colors.danger else if (state.task == .canceled) theme.colors.muted else theme.colors.accent,
            .detail_left = bytes_summary,
            .detail_right = speed_summary,
        });
        defer summary.deinit();
        if (failure) |err| task_modal.summaryNote(@src(), null, failureMessage(err), theme.colors.danger);
    }

    const list = task_modal.beginFileList(@src(), null, null);
    defer list.deinit();
    for (state.details.files[0..@min(state.details.file_count, state.details.files.len)], 0..) |*file, index| {
        const percent = metrics.fraction(file.received, file.total);
        const status: []const u8 = switch (file.state) {
            .queued => i18n.t().pack.file_queued,
            .downloading => if (file.total != null) i18n.fmt(i18n.t().pack.file_downloading_pct_fmt, .{ .percent = @as(u32, @intFromFloat(@round(percent * 100))) }) else i18n.t().pack.file_downloading,
            .verifying => i18n.t().pack.file_verifying,
            .complete => i18n.t().pack.file_complete,
            .failed => failureStage(state.details.stage),
            .canceled => i18n.t().pack.file_canceled,
        };
        const color = if (file.state == .failed) theme.colors.danger else if (file.state == .canceled or file.state == .queued) theme.colors.muted else theme.colors.accent;
        const subtitle = if (file.failure) |err| failureMessage(err) else fmt("{s} / {s} · {s}", .{ metrics.formatBytes(&amount_buffer, file.received) catch "—", if (file.total) |total| metrics.formatBytes(&total_buffer, total) catch "—" else i18n.t().pack.size_unknown, metrics.formatSpeed(&speed_buffer, file.bytes_per_second, file.state == .downloading) catch "—" });
        task_modal.fileRow(@src(), .{
            .index = index,
            .name = if (file.failure != null) file.path() else file.name(),
            .subtitle = subtitle,
            .status = status,
            .percent = percent,
            .color = color,
            .progress_tag = fmt("pack-task-file-{d}", .{index}),
        });
    }
    if (state.details.file_count == 0 and state.task == .working) components.hint(@src(), i18n.t().pack.preparing_file_list);
    if (state.details.omitted_files > 0) components.hint(@src(), i18n.fmt(i18n.t().pack.omitted_files_fmt, .{ .count = state.details.omitted_files }));
}

test "pack disabled frames retain cached bitmap without queuing downloads" {
    const a = std.testing.allocator;
    var ui = Ui.init(a);
    defer ui.deinit();
    ui.icon_cache = icons.Manager.init(a, std.testing.io);
    const url = "https://cdn.modrinth.com/cached.png";
    const bitmap = try a.create(icons.Bitmap);
    bitmap.* = @splat(.{ .r = 0, .g = 0, .b = 0, .a = 255 });
    try ui.icon_cache.?.entries.append(a, .{ .url = try a.dupe(u8, url), .bitmap = bitmap, .touched = 0, .pending = false });
    try std.testing.expect(projectBitmap(&ui, url, false).? == bitmap);
    try std.testing.expect(projectBitmap(&ui, "https://cdn.modrinth.com/missing.png", false) == null);
    try std.testing.expect(!ui.icon_cache.?.busy());
    try std.testing.expectEqual(@as(usize, 1), ui.icon_cache.?.entries.items.len);
}
