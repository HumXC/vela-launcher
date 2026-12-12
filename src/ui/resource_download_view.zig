//! Resource discovery, detail, confirmation and blocking installation dialogs.
const std = @import("std");
const dvui = @import("dvui");
const state = @import("resource_download_state.zig");
const local = @import("../core/local_content.zig");
const content = @import("../application/content_manager.zig");
const providers = @import("../core/content_providers.zig");
const manifest = @import("../core/content_manifest.zig");
const favorites = @import("../core/favorites.zig");
const components = @import("components.zig");
const i18n = @import("i18n.zig");
const theme = @import("theme.zig");
const footer_button_width: f32 = 96;
const footer_button_step = footer_button_width + theme.spacing.action_gap;

const fmt = components.fmt;
pub fn kindName(ui: *const state.Ui) []const u8 {
    return switch (ui.kind) {
        .mod => i18n.t().resources.kind_mod,
        .resourcepack => i18n.t().resources.kind_resourcepack,
        .shader => i18n.t().resources.kind_shader,
    };
}
fn plain(src: std.builtin.SourceLocation, dir: @FieldType(dvui.BoxWidget.InitOptions, "dir"), options: dvui.Options) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = dir }, (dvui.Options{ .expand = .horizontal, .max_size_content = .width(0), .padding = .all(0), .margin = .all(0), .background = false }).override(options));
}
fn rememberedScroll(src: std.builtin.SourceLocation, info: *dvui.ScrollInfo) *dvui.ScrollAreaWidget {
    return components.scrollArea(src, .{ .horizontal = .none, .scroll_info = info }, .{ .expand = .both, .background = false, .padding = .all(0), .margin = .all(0), .border = .all(0) });
}
fn failureMessage(err: anyerror) []const u8 {
    const shared = @import("error_text.zig");
    return switch (err) {
        error.DisabledRequiredDependency => i18n.t().resources.err_disabled_required_dep,
        error.ReceiptUpgradeRequired => i18n.t().resources.err_receipt_upgrade_required,
        error.ContentControlsLocked, error.InstanceBusy, error.ContentWorkerBusy => i18n.t().resources.err_busy,
        error.NoVersion, error.MissingDependencyVersion => i18n.t().resources.err_no_version,
        error.DependencyLimit => i18n.t().resources.err_dep_limit,
        error.ProjectVersionConflict => i18n.t().resources.err_dep_conflict,
        error.DependencyCycle => i18n.t().resources.err_dep_cycle,
        error.IncompatibleVersion => i18n.t().resources.err_dep_incompatible,
        else => shared.common(err) orelse shared.formatFallback(dvui.currentWindow().arena(), err),
    };
}
fn errorHint(ui: *state.Ui) void {
    if (components.shouldAlert(ui.failure, &ui.alerted_failure)) |err| components.alert(@src(), i18n.t().resources.op_failed_title, failureMessage(err));
}
fn enabled(ui: *const state.Ui, snapshot: content.Snapshot, allowed: bool) bool {
    return allowed and ui.job == .idle and !snapshot.busy and !snapshot.recovery_required and ui.pending == null;
}
fn footer() *dvui.BoxWidget {
    const panel = plain(@src(), .vertical, .{ .gravity_y = 1, .padding = .{ .y = 16 } });
    return panel;
}
fn installedBadge(snapshot: content.Snapshot, entries: []const local.Entry, provider: providers.Provider, project: []const u8) ?[]const u8 {
    const file = state.installed(snapshot, provider, project) orelse return null;
    const version = state.installedVersion(snapshot, file, entries);
    return fmt("{s}{s}{s}", .{ i18n.t().resources.installed_label, if (version) |name| fmt(" {s}", .{name}) else "", if (file.enabled) "" else i18n.t().resources.disabled_suffix });
}
fn installedLabel(snapshot: content.Snapshot, entries: []const local.Entry, provider: providers.Provider, project: []const u8) void {
    if (installedBadge(snapshot, entries, provider, project)) |badge| components.text(@src(), badge, theme.colors.accent);
}
fn favoriteKind(kind: local.Kind) favorites.Kind {
    return switch (kind) {
        .mod => .mod,
        .resourcepack => .resourcepack,
        .shader => .shader,
    };
}
fn favoriteItemFromProject(kind: local.Kind, project: providers.Project) favorites.Item {
    return .{
        .provider = project.provider,
        .kind = favoriteKind(kind),
        .project_id = project.id,
        .name = project.name,
        .summary = project.summary,
        .official_page = project.official_page,
        .icon_url = project.icon_url,
    };
}
pub fn draw(ui: *state.Ui, snapshot: content.Snapshot, allowed: bool, entries: []const local.Entry) void {
    drawWithFavorites(ui, snapshot, allowed, entries, null);
}
pub fn drawWithFavorites(ui: *state.Ui, snapshot: content.Snapshot, allowed: bool, entries: []const local.Entry, favs: ?*favorites.Store) void {
    const root = plain(@src(), .vertical, .{ .expand = .both, .tag = "resource-download-page" });
    defer root.deinit();
    const ready = enabled(ui, snapshot, allowed);
    {
        const heading = plain(@src(), .horizontal, .{ .margin = .{ .h = 8 } });
        defer heading.deinit();
        const title = plain(@src(), .vertical, .{ .gravity_y = 0.5 });
        defer title.deinit();
        components.title(@src(), if (ui.route == .catalog) i18n.fmt(i18n.t().resources.download_title_fmt, .{ .kind = kindName(ui) }) else i18n.fmt(i18n.t().resources.detail_title_fmt, .{ .kind = kindName(ui) }));
    }
    if (ui.instance) |instance| components.hint(@src(), fmt("{s} · Minecraft {s} · {s}", .{ instance.name, instance.minecraft_version, @tagName(instance.loader) }));
    if (ui.route != .catalog) _ = dvui.spacer(@src(), .{ .min_size_content = .height(2 * theme.spacing.card_gap) });
    if (ui.route == .catalog) drawCatalog(ui, snapshot, allowed, ready, entries, favs) else drawDetail(ui, snapshot, ready, entries, favs);
}
fn drawCatalog(ui: *state.Ui, snapshot: content.Snapshot, allowed: bool, ready: bool, entries: []const local.Entry, favs: ?*favorites.Store) void {
    const narrow = dvui.parentGet().data().contentRect().w < 680;
    {
        const controls = plain(@src(), if (narrow) .vertical else .horizontal, .{ .margin = .{ .y = 16, .h = 16 } });
        defer controls.deinit();
        {
            const search = plain(@src(), .vertical, .{ .margin = .{ .w = if (narrow) 0 else 16 } });
            defer search.deinit();
            var input: dvui.TextEntryWidget = undefined;
            const font = theme.bodyFont();
            const geometry = theme.textEntryGeometry(font.textHeight(), 0);
            input.init(@src(), .{ .text = .{ .buffer = &ui.query } }, theme.controlOptions(font.textHeight()).override(.{ .tag = "resource-query", .label = .{ .text = i18n.t().resources.search_label }, .expand = .horizontal, .max_size_content = .width(0), .min_size_content = geometry.content, .padding = geometry.padding, .margin = .all(0), .background = false, .color_fill = .{ .color = theme.panelColor(theme.colors.surface) }, .color_border = .{ .color = dvui.Color.transparent } }));
            const was_empty = input.len == 0;
            if (was_empty) _ = input.textLayout.selectionGet(0);
            input.processEvents();
            if (was_empty and input.textLayout.sel_move == .mouse) input.textLayout.sel_move = .none;
            theme.drawEntry(&input, true);
            const placeholder = components.EntryPlaceholder.capture(&input, true);
            theme.deinitEntry(&input);
            placeholder.draw(@src(), i18n.t().resources.search_placeholder);
        }
        {
            const source = plain(@src(), .vertical, .{ .expand = if (narrow) .horizontal else .none, .min_size_content = .width(if (narrow) 0 else 324), .max_size_content = .width(if (narrow) 0 else 324) });
            defer source.deinit();
            const source_row = plain(@src(), .horizontal, .{});
            defer source_row.deinit();
            var choice: usize = switch (ui.source) {
                .modrinth => 0,
                .curseforge => 1,
                .downloaded => 2,
                .favorites => 3,
            };
            const previous = choice;
            const provider_items = [_][]const u8{ "Modrinth", if (snapshot.curseforge_available) "CurseForge" else i18n.t().resources.curseforge_unconfigured, i18n.t().resources.source_downloaded, i18n.t().resources.source_favorites };
            const can_switch_source = allowed and !ui.locked() and !snapshot.recovery_required;
            const searching = ui.job == .search or ui.followup == .search;
            _ = components.standaloneDropdown(@src(), i18n.t().resources.source_label, &provider_items, .{ .choice = &choice }, .{}, .{ .tag = "resource-provider", .expand = .horizontal, .min_size_content = .height(theme.sizing.control_height), .margin = .{ .w = theme.spacing.action_gap } });
            if (components.button(@src(), if (searching) i18n.t().resources.searching else i18n.t().resources.search, .{ .standalone = true, .enabled = ready, .primary = true, .placement = .footer, .min_width = 96, .tag = "resource-search" })) ui.queue(.search);
            if (choice != previous and can_switch_source) {
                if (choice == 1 and !snapshot.curseforge_available) ui.failure = error.ProviderDisabled else ui.queue(.{ .source = switch (choice) {
                    0 => .modrinth,
                    1 => .curseforge,
                    2 => .downloaded,
                    else => .favorites,
                } });
            }
        }
    }
    {
        const area = footer();
        defer area.deinit();
        const actions = plain(@src(), .horizontal, .{ .min_size_content = .height(theme.sizing.control_height), .max_size_content = .height(theme.sizing.control_height), .margin = .{ .h = theme.spacing.action_gap } });
        defer actions.deinit();
        const previous_clip = dvui.clip(actions.data().contentRectScale().r);
        defer dvui.clipSet(previous_clip);
        backButtonAt(ui, .{ .w = footer_button_width, .h = theme.sizing.control_height });
        pagination(ui, ready);
        const refresh_x = @max(3 * footer_button_step, actions.data().contentRect().w - footer_button_width);
        if (components.button(@src(), i18n.t().resources.refresh, .{ .standalone = true, .enabled = ready, .placement = .footer, .rect = .{ .x = refresh_x, .w = footer_button_width, .h = theme.sizing.control_height }, .min_width = footer_button_width, .tag = "resource-refresh" })) ui.queue(.refresh);
    }
    const scroll = rememberedScroll(@src(), &ui.catalog_scroll);
    defer scroll.deinit();
    errorHint(ui);
    if (ui.catalog.len == 0 and ui.job == .idle and ui.followup != .search and ui.failure == null) components.emptyState(@src(), switch (ui.source) {
        .downloaded => i18n.fmt(i18n.t().resources.empty_downloaded_fmt, .{ .kind = kindName(ui) }),
        .favorites => i18n.fmt(i18n.t().resources.empty_favorites_fmt, .{ .kind = kindName(ui) }),
        .modrinth, .curseforge => if (ui.searched) i18n.t().resources.empty_searched else i18n.t().resources.empty_initial,
    });
    const fav_kind = favoriteKind(ui.kind);
    for (ui.catalog, 0..) |project, i| {
        var fav_toggled = false;
        const is_fav = if (favs) |store| store.isFavorite(project.provider, fav_kind, project.id) else false;
        if (components.catalogCard(@src(), .{
            .id_extra = i,
            .action_tag = fmt("resource-project-{s}", .{project.id}),
            .title = project.name,
            .summary = project.summary,
            .badge = installedBadge(snapshot, entries, project.provider, project.id),
            .enabled = ready,
            .narrow = narrow,
            .icon_cache = if (ui.icons) |*cache| cache else null,
            .icon_url = project.icon_url,
            .fetch_icon = true,
            .icon_size = 56,
            .favorite_button = favs != null,
            .favorited = is_fav,
            .favorite_tag = fmt("resource-fav-{s}", .{project.id}),
            .favorite_toggled = &fav_toggled,
        })) ui.queue(.{ .project = project });
        if (fav_toggled) if (favs) |store| {
            _ = store.toggleItem(favoriteItemFromProject(ui.kind, project)) catch |err| {
                ui.failure = err;
            };
            if (ui.source == .favorites and ready) ui.queue(.search);
        };
    }
}
fn fixedText(src: std.builtin.SourceLocation, value: []const u8, font: dvui.Font, rect: dvui.Rect, color: dvui.Color) void {
    dvui.labelNoFmt(src, components.ellipsize(value, font, @max(0, rect.w)), .{}, .{ .rect = rect, .font = font, .padding = .all(0), .margin = .all(0), .background = false, .color_text = .{ .color = color } });
}
fn loaderTitle(loader: anytype) []const u8 {
    return switch (loader) {
        .fabric => "Fabric Loader",
        .forge => "Forge",
        .neoforge => "NeoForge",
        .quilt => "Quilt Loader",
        else => i18n.t().common.vanilla,
    };
}
fn platformRow(src: std.builtin.SourceLocation, name: []const u8, version: []const u8, compatible: bool) void {
    dependencySeparator(src, 0);
    const row = plain(src, .vertical, .{ .id_extra = 1, .expand = .horizontal, .min_size_content = .height(64) });
    defer row.deinit();
    const width = row.data().contentRect().w;
    const left = @min(260, width * 0.48);
    fixedText(@src(), name, theme.headingFont(), .{ .w = left, .h = 28 }, theme.colors.foreground);
    fixedText(@src(), i18n.fmt(i18n.t().resources.current_instance_fmt, .{ .version = version }), theme.fontSized(14), .{ .y = 28, .w = left, .h = 24 }, theme.colors.muted);
    fixedText(@src(), if (compatible) i18n.t().resources.compat_supported else i18n.t().resources.compat_unknown, theme.fontSized(14), .{ .x = left + 24, .y = 28, .w = @max(0, width - left - 24), .h = 24 }, if (compatible) theme.colors.accent else theme.colors.muted);
}
fn drawDetail(ui: *state.Ui, snapshot: content.Snapshot, ready: bool, entries: []const local.Entry, favs: ?*favorites.Store) void {
    const detail = ui.frame() orelse return;
    {
        const area = footer();
        defer area.deinit();
        const compact = dvui.parentGet().data().contentRect().w < 560;
        if (compact) resourceLinks(ui, detail.project);
        const actions = plain(@src(), .horizontal, .{});
        defer actions.deinit();
        backButton(ui);
        if (!compact) resourceLinks(ui, detail.project);
        const installed_status = state.installedStatus(snapshot, entries, detail.project.provider, detail.project.id, detail.project.name, detail.versions);
        const label = if (installed_status != null) i18n.t().resources.install_or_update else i18n.t().resources.install;
        if (ui.failure != null and components.button(@src(), i18n.t().resources.retry, .{ .standalone = true, .enabled = ready, .tag = "resource-detail-retry" })) ui.queue(.retry);
        if (components.button(@src(), if (ui.job == .prepare) i18n.t().resources.checking else label, .{ .standalone = true, .enabled = ready and detail.version() != null and ui.currentProposal(snapshot), .primary = true, .placement = .footer, .gravity_x = 1, .min_width = 144, .tag = "resource-install" })) ui.queue(.confirm);
    }
    const scroll = rememberedScroll(@src(), &detail.scroll);
    defer scroll.deinit();
    const panel = components.bentoPanel(@src(), .{ .expand = .horizontal, .min_size_content = .height(@max(0, scroll.data().contentRect().h - 56)), .max_size_content = .width(0), .padding = .all(23), .margin = .all(0), .corners = .all(theme.panelRadius()) });
    defer panel.deinit();
    {
        const heading = plain(@src(), .vertical, .{ .expand = .horizontal, .min_size_content = .height(64), .max_size_content = .height(64), .margin = .{ .h = 32 } });
        defer heading.deinit();
        const width = heading.data().contentRect().w;
        const bitmap = if (ui.icons) |*cache| cache.get(detail.project.icon_url) else null;
        @import("resource_icons.zig").draw(@src(), bitmap, 64, .{ .w = 64, .h = 64 });
        if (ui.icons) |*cache| if (cache.busy()) dvui.refresh(null, @src(), null);
        const installed_status = state.installedStatus(snapshot, entries, detail.project.provider, detail.project.id, detail.project.name, detail.versions);
        const fav_reserve: f32 = if (favs != null) theme.sizing.icon_button + 12 else 0;
        const badge_reserve: f32 = if (installed_status != null and width > 620) 256 else 0;
        fixedText(@src(), detail.project.name, theme.fontSized(24), .{ .x = 88, .w = @max(0, width - 88 - fav_reserve - badge_reserve), .h = 36 }, theme.colors.foreground);
        fixedText(@src(), detail.project.summary, theme.bodyFont(), .{ .x = 88, .y = 40, .w = @max(0, width - 88 - fav_reserve), .h = 24 }, theme.colors.muted);
        if (installed_status) |status| {
            const text = fmt("{s}{s}{s}", .{ i18n.t().resources.installed_label, if (status.version) |name| fmt(" {s}", .{name}) else "", if (status.enabled) "" else i18n.t().resources.disabled_suffix });
            if (width > 620) fixedText(@src(), text, theme.fontSized(14), .{ .x = width - fav_reserve - 240, .w = 240, .h = 24 }, if (status.enabled) theme.colors.accent else theme.colors.warning);
        }
        if (favs) |store| {
            const is_fav = store.isFavorite(detail.project.provider, favoriteKind(ui.kind), detail.project.id);
            if (components.iconButton(@src(), if (is_fav) i18n.t().common.unfavorite else i18n.t().common.favorite, if (is_fav) dvui.entypo.star else dvui.entypo.star_outlined, .{
                .enabled = ready,
                .selected = is_fav,
                .tag = "resource-detail-fav",
                .rect = .{ .x = @max(0, width - theme.sizing.icon_button), .y = 0, .w = theme.sizing.icon_button, .h = theme.sizing.icon_button },
            })) {
                _ = store.toggleItem(favoriteItemFromProject(ui.kind, detail.project)) catch |err| {
                    ui.failure = err;
                };
            }
        }
    }
    {
        const line = plain(@src(), .horizontal, .{ .min_size_content = .height(24), .margin = .{ .h = 4 } });
        defer line.deinit();
        dvui.labelNoFmt(@src(), i18n.t().resources.choose_version, .{}, .{ .font = theme.fontSized(14), .min_size_content = .{ .w = 176, .h = 24 }, .padding = .all(0), .margin = .{ .w = 40 }, .color_text = .{ .color = theme.colors.foreground } });
        if (line.data().contentRect().w > 620) if (ui.instance) |instance| {
            dvui.labelNoFmt(@src(), i18n.t().resources.compat_conditions, .{}, .{ .font = theme.fontSized(14), .padding = .all(0), .margin = .{ .w = 16 }, .color_text = .{ .color = theme.colors.foreground } });
            dvui.labelNoFmt(@src(), fmt("Minecraft {s} · {s}", .{ instance.minecraft_version, loaderTitle(instance.loader) }), .{}, .{ .font = theme.fontSized(14), .padding = .all(0), .margin = .all(0), .color_text = .{ .color = theme.colors.muted } });
        };
    }
    if (detail.versions.len == 0) {
        const version_slot = plain(@src(), .horizontal, .{ .expand = .horizontal, .min_size_content = .height(theme.sizing.control_height), .max_size_content = .height(theme.sizing.control_height) });
        defer version_slot.deinit();
        pendingVersion(@src(), version_slot.data().contentRect().w, if (ui.job != .idle) i18n.t().resources.loading_versions else if (ui.failure != null) i18n.t().resources.load_versions_failed else i18n.t().resources.no_compatible_versions);
        return;
    }
    const names = dvui.currentWindow().arena().alloc([]const u8, detail.versions.len) catch {
        ui.failure = error.OutOfMemory;
        return;
    };
    for (detail.versions, names, 0..) |version, *name, idx| {
        const is_cached = idx < detail.version_cached.len and detail.version_cached[idx];
        name.* = if (is_cached) i18n.fmt(i18n.t().resources.version_downloaded_fmt, .{ .name = version.name }) else version.name;
    }
    var choice = detail.selected;
    _ = components.dropdown(@src(), i18n.t().resources.install_version_label, names, .{ .choice = &choice }, .{}, .{ .tag = "resource-version", .expand = .horizontal, .max_size_content = .width(0), .margin = .all(0) });
    if (choice != detail.selected and ready) ui.queue(.{ .version = choice });
    _ = dvui.separator(@src(), .{ .expand = .horizontal, .margin = .{ .y = 24, .h = 23 }, .color_border = .{ .color = theme.colors.outline } });
    {
        const header = plain(@src(), .horizontal, .{ .min_size_content = .height(32), .margin = .{ .h = 24 } });
        defer header.deinit();
        dvui.labelNoFmt(@src(), i18n.t().resources.dependencies_heading, .{}, .{ .font = theme.headingFont(), .padding = .all(0), .margin = .{ .w = 64 }, .color_text = .{ .color = theme.colors.foreground } });
        dvui.labelNoFmt(@src(), if (ui.failure) |err| failureMessage(err) else i18n.t().resources.deps_by_version, .{}, .{ .font = theme.fontSized(14), .gravity_y = 0.5, .padding = .all(0), .margin = .all(0), .color_text = .{ .color = if (ui.failure != null) theme.colors.danger else theme.colors.muted } });
    }
    const version = detail.version().?;
    if (version.dependencies.len == 0) components.hint(@src(), i18n.t().resources.deps_none);
    for (version.dependencies, 0..) |dep, i| {
        if (i > 0) dependencySeparator(@src(), i);
        drawDependency(ui, snapshot, detail, version, dep, i, ready, entries);
    }
    if (ui.instance) |instance| {
        var game_supported = false;
        for (version.minecraft_versions) |game| if (std.mem.eql(u8, game, instance.minecraft_version)) {
            game_supported = true;
            break;
        };
        const loader_supported = providers.compatible(version, .{ .minecraft_version = instance.minecraft_version, .loader = instance.loader });
        platformRow(@src(), "Minecraft", instance.minecraft_version, game_supported);
        if (instance.loader != .vanilla) platformRow(@src(), loaderTitle(instance.loader), instance.loader_version orelse i18n.t().resources.version_unknown, loader_supported);
    }
}
fn pendingVersion(src: std.builtin.SourceLocation, width: f32, message: []const u8) void {
    const placeholder = theme.panel(src, .{ .dir = .horizontal }, .{ .expand = .none, .rect = .{ .w = width, .h = theme.sizing.control_height }, .padding = .{ .x = 12, .w = 12 }, .margin = .all(0), .border = .all(theme.sizing.control_border), .corners = .all(theme.controlRadius()), .background = true, .color_fill = .{ .color = theme.colors.surface }, .color_border = .{ .color = theme.colors.outline } });
    defer placeholder.deinit();
    dvui.labelNoFmt(@src(), message, .{}, .{ .font = theme.bodyFont(), .gravity_y = 0.5, .padding = .all(0), .margin = .all(0), .color_text = .{ .color = theme.colors.muted } });
}
fn dependencySeparator(src: std.builtin.SourceLocation, index: usize) void {
    _ = dvui.separator(src, .{ .id_extra = index, .expand = .horizontal, .margin = .{ .y = theme.spacing.action_gap, .h = theme.spacing.action_gap }, .color_border = .{ .color = theme.colors.outline } });
}
fn dependencyDisplayName(ui: *const state.Ui, dep: providers.Dependency, versions: []const providers.Version, provider: providers.Provider) []const u8 {
    const project_id: ?[]const u8 = if (versions.len > 0) versions[0].project_id else dep.project_id;
    if (project_id) |id| for (ui.catalog) |project| {
        if (project.provider == provider and std.mem.eql(u8, project.id, id)) return project.name;
    };
    if (versions.len > 0) return state.dependencyName(versions[0]);
    if (dep.file_name) |name| return name;
    if (ui.failure != null) return i18n.t().resources.dep_name_failed;
    return if (ui.job != .idle or !ui.proposal_current) i18n.t().resources.dep_loading else i18n.t().resources.dep_unknown;
}
fn dependencyInclude(src: std.builtin.SourceLocation, value: *bool, ready: bool, index: usize) bool {
    const slot = theme.panel(src, .{ .dir = .horizontal }, .{ .expand = .none, .rect = .{ .w = 104, .h = theme.sizing.control_height }, .padding = .all(0), .margin = .all(0), .border = .all(theme.sizing.control_border), .corners = .all(theme.controlRadius()), .background = true, .color_fill = .{ .color = theme.colors.surface }, .color_border = .{ .color = if (value.*) theme.colors.accent else theme.colors.control_outline } });
    defer slot.deinit();
    const opts = components.checkboxOptions(i18n.t().resources.include_label, .{ .tag = fmt("resource-dep-include-{d}", .{index}) }).override(.{ .expand = .none, .rect = .{ .w = 102, .h = 46 }, .min_size_content = .height(0), .max_size_content = .width(102), .margin = .all(0), .padding = .{ .x = 11, .w = 11 }, .border = .all(0), .corners = .all(4), .background = false });
    const checkbox_src = @src();
    if (ready) return dvui.checkbox(checkbox_src, value, i18n.t().resources.include_label, opts);
    const row = dvui.box(checkbox_src, .{ .dir = .horizontal }, opts.override(.{ .tab_index = 0, .color_text = .{ .color = theme.colors.muted } }));
    defer row.deinit();
    // Keep only the current focus target registered while its metadata refreshes.
    if (dvui.focusedWidgetId() == row.data().id) dvui.tabIndexSet(row.data().id, 1, row.data().rectScale().r);
    if (row.data().accesskit_node()) |node| {
        dvui.AccessKit.nodeSetDisabled(node);
        dvui.AccessKit.nodeSetToggled(node, if (value.*) .ak_true else .ak_false);
    }
    const mark = dvui.spacer(@src(), .{ .min_size_content = dvui.Size.all(opts.fontGet().textHeight()), .gravity_y = 0.5 });
    if (row.data().visible()) dvui.checkmark(value.*, false, mark.borderRectScale(), false, 0, opts);
    _ = dvui.spacer(@src(), .{ .min_size_content = .width(dvui.checkbox_defaults.paddingGet().w) });
    dvui.labelNoFmt(@src(), i18n.t().resources.include_label, .{}, opts.strip().override(.{ .gravity_y = 0.5, .color_text = .{ .color = theme.colors.muted } }));
    return false;
}
fn drawDependency(ui: *state.Ui, snapshot: content.Snapshot, detail: *state.Detail, root: providers.Version, dep: providers.Dependency, index: usize, ready: bool, entries: []const local.Entry) void {
    const values = dvui.currentWindow().arena().alloc(providers.Version, detail.candidates.len) catch {
        ui.failure = error.OutOfMemory;
        return;
    };
    var count: usize = 0;
    for (detail.candidates) |candidate| if (state.matchesDependency(candidate, root, dep)) {
        values[count] = candidate;
        count += 1;
    };
    const versions = values[0..count];
    const choice = detail.choice(index);
    const selected_id = if (choice) |value| value.version_id else null;
    const issue_kind: ?providers.IssueKind = for (detail.issues) |issue| {
        if (issue.dependency_index != index or issue.from_index >= detail.candidates.len) continue;
        const from = detail.candidates[issue.from_index];
        if (from.provider == root.provider and std.mem.eql(u8, from.id, root.id)) break issue.kind;
    } else null;
    const row_width = dvui.parentGet().data().contentRect().w;
    const optional = dep.kind == .optional;
    const narrow = row_width < 680;
    const can_choose = versions.len > 0 or dep.kind == .required or optional;
    const group_width = if (can_choose) @min(row_width, @as(f32, if (optional) 410 else 294)) else 0;
    const stack_include = optional and group_width < 410;
    const controls_height: f32 = if (!can_choose) 0 else if (stack_include) 108 else 48;
    const row_height = if (narrow) 64 + controls_height else 64;
    const row = plain(@src(), .vertical, .{ .id_extra = index, .min_size_content = .height(row_height), .max_size_content = .{ .w = 0, .h = row_height } });
    defer row.deinit();
    {
        const description = plain(@src(), .vertical, .{ .expand = .none, .rect = .{ .w = if (narrow or !can_choose) row_width else @max(0, row_width - group_width - 16), .h = 64 } });
        defer description.deinit();
        const width = description.data().contentRect().w;
        const left = @min(260, width * 0.48);
        const name = dependencyDisplayName(ui, dep, versions, root.provider);
        const dep_project_id: ?[]const u8 = if (versions.len > 0) versions[0].project_id else dep.project_id;
        const installed_status = state.installedStatus(snapshot, entries, root.provider, dep_project_id, if (versions.len > 0 or dep.project_id != null) name else null, versions);
        fixedText(@src(), name, theme.headingFont(), .{ .w = width, .h = 28 }, theme.colors.foreground);
        fixedText(@src(), switch (dep.kind) {
            .required => i18n.t().resources.dep_required,
            .optional => i18n.t().resources.dep_optional,
            .incompatible => i18n.t().resources.dep_incompatible,
            .embedded => i18n.t().resources.dep_embedded,
        }, theme.fontSized(14), .{ .y = 28, .w = left, .h = 24 }, theme.colors.muted);
        const status_rect: dvui.Rect = .{ .x = left + 16, .y = 28, .w = @max(0, width - left - 16), .h = 24 };
        if (dep.kind == .incompatible) {
            if (issue_kind == .incompatible or installed_status != null) {
                fixedText(@src(), i18n.t().resources.dep_conflict_installed, theme.fontSized(14), status_rect, theme.colors.danger);
            }
        } else if (dep.kind == .embedded) {
            if (issue_kind == .embedded_external) {
                fixedText(@src(), i18n.t().resources.dep_embedded_external, theme.fontSized(14), status_rect, theme.colors.warning);
            }
        } else if (issue_kind == .ambiguous_version) {
            fixedText(@src(), i18n.t().resources.dep_ambiguous, theme.fontSized(14), status_rect, theme.colors.warning);
        } else if (installed_status) |status| {
            const label = fmt("{s}{s}{s}", .{ i18n.t().resources.installed_label, if (status.version) |value| fmt(" {s}", .{value}) else "", if (status.enabled) "" else i18n.t().resources.disabled_suffix });
            fixedText(@src(), label, theme.fontSized(14), status_rect, if (status.enabled) theme.colors.accent else theme.colors.warning);
        } else if (versions.len > 0) {
            const label = if (dep.kind == .required or (if (choice) |value| value.include else false)) i18n.t().resources.dep_missing_auto else i18n.t().resources.dep_not_included;
            fixedText(@src(), label, theme.fontSized(14), status_rect, theme.colors.accent);
        }
    }
    if (!can_choose) return;
    const controls = plain(@src(), .vertical, .{ .expand = .none, .rect = .{ .x = row_width - group_width, .y = if (narrow) 64 else 8, .w = group_width, .h = controls_height } });
    defer controls.deinit();
    if (optional) {
        var include = if (choice) |value| value.include else false;
        if (dependencyInclude(@src(), &include, ready, index)) ui.queue(.{ .choice = .{ .dependency_index = index, .version_id = selected_id, .include = include } });
    }
    const control_width = @min(@as(f32, 294), group_width);
    const version_controls = plain(@src(), .horizontal, .{ .expand = .none, .rect = .{ .x = group_width - control_width, .y = if (stack_include) 60 else 0, .w = control_width, .h = 48 } });
    defer version_controls.deinit();
    if (versions.len > 0) {
        const names = dvui.currentWindow().arena().alloc([]const u8, versions.len) catch {
            ui.failure = error.OutOfMemory;
            return;
        };
        var selected: usize = 0;
        for (versions, 0..) |version, i| {
            names[i] = version.name;
            if (selected_id) |id| if (std.mem.eql(u8, id, version.id)) {
                selected = i;
            };
        }
        const previous = selected;
        _ = components.dropdown(@src(), i18n.t().resources.dep_version_label, names, .{ .choice = &selected }, .{}, .{ .tag = fmt("resource-dep-version-{d}", .{index}), .expand = .none, .max_size_content = .width(@max(0, control_width - 56)), .rect = .{ .w = @max(0, control_width - 56), .h = 48 }, .margin = .all(0) });
        if (previous != selected and ready) ui.queue(.{ .choice = .{ .dependency_index = index, .version_id = versions[selected].id, .include = if (dep.kind == .required) true else if (choice) |value| value.include else false } });
    } else {
        const loading = ui.failure == null and (ui.job != .idle or !ui.proposal_current);
        const placeholder = if (loading) i18n.t().resources.loading_versions else if (ui.failure != null) i18n.t().resources.dep_load_failed else i18n.t().resources.dep_no_compat_version;
        pendingVersion(@src(), @max(0, control_width - 56), placeholder);
    }
    if (components.iconButton(@src(), i18n.t().resources.view_dep_detail, dvui.entypo.chevron_small_right, .{ .enabled = ready and versions.len > 0, .selected = true, .rect = .{ .x = control_width - 48, .w = 48, .h = 48 }, .tag = fmt("resource-dep-detail-{d}", .{index}) })) ui.queue(.{ .dependency = index });
}
fn openPage(ui: *state.Ui, url: []const u8) void {
    if (!providers.safeHttpsUrl(url)) {
        ui.failure = error.InvalidOfficialPage;
        return;
    }
    if (!dvui.openURL(.{ .url = url })) ui.failure = error.HomepageOpenFailed;
}
fn resourceLinks(ui: *state.Ui, project: providers.Project) void {
    if (!@import("resource_links.zig").draw(project.name, project.official_page, project.provider, "resource")) ui.failure = error.HomepageOpenFailed;
}
fn projectIcon(ui: *state.Ui, project: providers.Project, size: f32) void {
    const bitmap = if (ui.icons) |*cache| cache.get(project.icon_url) else null;
    @import("resource_icons.zig").draw(@src(), bitmap, size, null);
    if (ui.icons) |*cache| if (cache.busy()) dvui.refresh(null, @src(), null);
}
fn backButton(ui: *state.Ui) void {
    backButtonAt(ui, null);
}
fn backButtonAt(ui: *state.Ui, rect: ?dvui.Rect) void {
    if (components.button(@src(), i18n.t().common.back, .{ .standalone = true, .enabled = !ui.confirm_open and ui.task_state == .none and ui.job != .install and ui.job != .recover, .min_width = footer_button_width, .placement = if (rect != null) .footer else .inline_action, .rect = rect, .tag = "resource-download-back" })) ui.queue(.back);
}
fn pagination(ui: *state.Ui, ready: bool) void {
    const paginated = ui.source == .modrinth or ui.source == .curseforge;
    if (components.button(@src(), i18n.t().resources.prev_page, .{ .standalone = true, .enabled = ready and paginated and ui.offset >= 40, .min_width = footer_button_width, .placement = .footer, .rect = .{ .x = footer_button_step, .w = footer_button_width, .h = theme.sizing.control_height }, .tag = "resource-previous" })) ui.queue(.{ .page = ui.offset - 40 });
    if (components.button(@src(), i18n.t().resources.next_page, .{ .standalone = true, .enabled = ready and paginated and ui.catalog.len == 40 and ui.offset < std.math.maxInt(u32) - 40, .min_width = footer_button_width, .placement = .footer, .rect = .{ .x = 2 * footer_button_step, .w = footer_button_width, .h = theme.sizing.control_height }, .tag = "resource-next" })) ui.queue(.{ .page = ui.offset + 40 });
}
fn proposalBelongs(ui: *state.Ui, proposal: *const content.Proposal) bool {
    return ui.currentProposal(.{ .proposal = proposal });
}
pub fn drawDialogs(ui: *state.Ui, snapshot: content.Snapshot, allowed: bool) void {
    if (ui.task_state != .none and !ui.task_backgrounded) {
        drawTask(ui, snapshot, allowed);
        return;
    }
    if (!ui.confirm_open) return;
    const modal = components.modal(@src(), i18n.t().resources.confirm_modal_title, 600);
    defer modal.deinit();
    const proposal = snapshot.proposal;
    const ready = enabled(ui, snapshot, allowed) and ui.picker_ticket == null;
    {
        const area = footer();
        defer area.deinit();
        const actions = plain(@src(), .horizontal, .{});
        defer actions.deinit();
        if (components.button(@src(), i18n.t().common.cancel, .{ .enabled = ready, .tag = "resource-confirm-cancel" })) ui.queue(.dismiss);
        const valid = if (proposal) |value| proposalBelongs(ui, value) else false;
        const can_commit = valid and proposal.?.ready;
        if (can_commit) {
            if (components.button(@src(), i18n.t().resources.confirm_install, .{ .enabled = ready, .primary = true, .gravity_x = 1, .min_width = 144, .tag = "resource-confirm-install" })) ui.queue(.commit);
        } else {
            const path = if (proposal) |value| firstManual(value) else null;
            if (components.button(@src(), if (path != null) i18n.t().resources.choose_file else i18n.t().resources.confirm_install, .{ .enabled = ready and path != null, .primary = path != null, .gravity_x = 1, .min_width = 144, .tag = "resource-confirm-files" })) ui.queue(.{ .choose_manual = path.? });
        }
    }
    const scroll = components.scrollBody(@src());
    defer scroll.deinit();
    errorHint(ui);
    if (proposal) |value| {
        if (!proposalBelongs(ui, value)) {
            components.hint(@src(), i18n.t().resources.proposal_expired);
            return;
        }
        if (ui.frame()) |detail| {
            components.section(@src(), detail.project.name);
            if (detail.version()) |version| components.hint(@src(), version.name);
        }
        if (ui.instance) |instance| components.hint(@src(), i18n.fmt(i18n.t().resources.install_to_fmt, .{ .instance = instance.name }));
        if (value.blocker) |err| components.text(@src(), failureMessage(err), theme.colors.warning);
        if (!value.dependencies_ready) components.hint(@src(), i18n.t().resources.deps_not_ready_hint);
        components.section(@src(), i18n.t().resources.install_contents_section);
        for (value.files, 0..) |file, i| {
            if (file.selected == false) continue;
            const row = components.bentoPanel(@src(), .{ .id_extra = i, .expand = .horizontal, .max_size_content = .width(0), .padding = .all(15), .margin = .{ .h = 8 } });
            defer row.deinit();
            components.text(@src(), std.fs.path.basename(file.record.path), theme.colors.foreground);
            const previous = state.installed(snapshot, file.record.provider, file.record.project_id);
            components.hint(@src(), if (previous) |old| if (std.mem.eql(u8, old.version_id, file.record.version_id)) (if (old.enabled) i18n.t().resources.status_same_enabled else i18n.t().resources.status_same_disabled) else i18n.t().resources.status_will_update else if (value.root != null and !std.mem.eql(u8, value.root.?.id, file.record.version_id)) i18n.t().resources.status_auto_dep else i18n.t().resources.status_will_install);
            if (file.download == .manual_required) {
                const status = for (value.manual_source_status) |mapping| {
                    if (std.mem.eql(u8, mapping.path, file.record.path)) break mapping;
                } else null;
                if (status) |mapping| {
                    if (mapping.verified) components.text(@src(), i18n.t().resources.manual_matched, theme.colors.accent) else if (mapping.source_absolute_path != null) components.text(@src(), i18n.t().resources.manual_mismatch, theme.colors.danger) else components.hint(@src(), i18n.t().resources.manual_needed);
                }
                const actions = plain(@src(), .horizontal, .{});
                defer actions.deinit();
                if (components.button(@src(), i18n.t().resources.manual_download_btn, .{ .enabled = ready, .tag = fmt("resource-manual-web-{d}", .{i}) })) openPage(ui, file.download.manual_required.official_page);
                if (components.button(@src(), if (status != null and status.?.source_absolute_path != null) i18n.t().resources.rechoose_file else i18n.t().resources.choose_file, .{ .enabled = ready, .gravity_x = 1, .tag = fmt("resource-manual-file-{d}", .{i}) })) ui.queue(.{ .choose_manual = file.record.path });
            }
        }
        for (value.plan.conflicts, 0..) |conflict, i| {
            const row = plain(@src(), .vertical, .{ .id_extra = i, .margin = .{ .h = 8 } });
            defer row.deinit();
            components.text(@src(), i18n.fmt(i18n.t().resources.conflict_fmt, .{ .path = conflict.path }), theme.colors.warning);
            const actions = plain(@src(), .horizontal, .{});
            defer actions.deinit();
            if (components.button(@src(), i18n.t().resources.keep_local, .{ .enabled = ready, .tag = fmt("resource-keep-{d}", .{i}) })) ui.queue(.{ .conflict = .{ .path = conflict.path, .choice = .keep_local } });
            if (components.button(@src(), i18n.t().resources.backup_and_replace, .{ .enabled = ready, .tag = fmt("resource-replace-{d}", .{i}) })) ui.queue(.{ .conflict = .{ .path = conflict.path, .choice = .replace } });
        }
    } else components.hint(@src(), i18n.t().resources.no_proposal_hint);
}
fn firstManual(proposal: *const content.Proposal) ?[]const u8 {
    for (proposal.files) |file| {
        if (file.download != .manual_required or file.selected == false) continue;
        const verified = for (proposal.manual_source_status) |status| {
            if (std.mem.eql(u8, status.path, file.record.path)) break status.verified;
        } else false;
        if (!verified) return file.record.path;
    }
    return null;
}
fn drawTask(ui: *state.Ui, snapshot: content.Snapshot, allowed: bool) void {
    @import("resource_task_view.zig").draw(ui, snapshot, allowed, failureMessage);
}
