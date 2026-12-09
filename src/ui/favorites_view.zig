//! Favorites management view with type filtering, custom groups, and search.
const std = @import("std");
const dvui = @import("dvui");
const favorites = @import("../core/favorites.zig");
const components = @import("components.zig");
const theme = @import("theme.zig");
const resource_icons = @import("resource_icons.zig");
const transport = @import("../core/content_transport.zig");

const R = dvui.Rect;
const fmt = components.fmt;

pub const FilterMode = enum {
    all,
    kind,
    ungrouped,
    group,
};

pub const ModalMode = enum {
    none,
    create_group,
    rename_group,
    delete_group,
};

pub const Ui = struct {
    filter_mode: FilterMode = .all,
    filter_kind: favorites.Kind = .modpack,
    filter_group_id: [65]u8 = @splat(0),
    search: [257]u8 = @splat(0),
    scroll: dvui.ScrollInfo = .{},
    modal_mode: ModalMode = .none,
    modal_group_id: [65]u8 = @splat(0),
    modal_name: [129]u8 = @splat(0),
    failure: ?anyerror = null,
    alerted_failure: ?anyerror = null,
    icon_cache: ?resource_icons.Manager = null,
    active: bool = false,
    context_open: bool = false,
    context_pos: dvui.Point.Natural = .{},
    context_provider: favorites.Provider = .modrinth,
    context_kind: favorites.Kind = .mod,
    context_project_id: [129]u8 = @splat(0),
    context_menu_rect: dvui.Rect.Physical = .{},
    context_opened_frame: bool = false,
    context_scroll: dvui.ScrollInfo = .{},

    pub fn init(a: std.mem.Allocator, io: std.Io) Ui {
        return .{
            .icon_cache = resource_icons.Manager.init(a, io),
        };
    }

    pub fn deinit(self: *Ui) void {
        if (self.icon_cache) |*cache| cache.deinit();
        self.icon_cache = null;
    }

    pub fn presentationBusy(self: *const Ui) bool {
        return if (self.icon_cache) |*cache| cache.busy() else false;
    }

    pub fn cancelPresentation(self: *Ui) void {
        if (self.icon_cache) |*cache| cache.cancelAll();
    }

    pub fn syncActive(self: *Ui, active: bool) void {
        if (active and !self.active) {
            if (self.icon_cache) |*cache| cache.resetRequests();
        }
        if (!active) {
            self.cancelPresentation();
            self.closeContextMenu();
        }
        self.active = active;
    }

    pub fn openContextMenu(self: *Ui, item: favorites.Item, pos: dvui.Point.Natural) void {
        self.context_open = true;
        self.context_pos = pos;
        self.context_provider = item.provider;
        self.context_kind = item.kind;
        copyZ(&self.context_project_id, item.project_id);
        self.context_opened_frame = true;
        self.context_scroll.viewport.y = 0;
    }

    pub fn closeContextMenu(self: *Ui) void {
        self.context_open = false;
        self.context_opened_frame = false;
        self.context_menu_rect = .{};
    }

    pub fn tickPresentation(self: *Ui, options: transport.Adapter.Options, allowed: bool) void {
        if (!allowed) self.cancelPresentation();
        if (self.icon_cache) |*cache| cache.poll(options);
    }

    pub fn openCreateGroup(self: *Ui) void {
        self.closeContextMenu();
        self.modal_mode = .create_group;
        @memset(&self.modal_group_id, 0);
        @memset(&self.modal_name, 0);
        self.failure = null;
    }

    pub fn openRenameGroup(self: *Ui, group: favorites.Group) void {
        self.closeContextMenu();
        self.modal_mode = .rename_group;
        copyZ(&self.modal_group_id, group.id);
        copyZ(&self.modal_name, group.name);
        self.failure = null;
    }

    pub fn openDeleteGroup(self: *Ui, group: favorites.Group) void {
        self.closeContextMenu();
        self.modal_mode = .delete_group;
        copyZ(&self.modal_group_id, group.id);
        copyZ(&self.modal_name, group.name);
        self.failure = null;
    }

    pub fn closeModal(self: *Ui) void {
        self.modal_mode = .none;
        @memset(&self.modal_group_id, 0);
        @memset(&self.modal_name, 0);
    }

    fn selectedGroupId(self: *const Ui) []const u8 {
        return sliceZ(&self.filter_group_id);
    }
};

fn sliceZ(buf: []const u8) []const u8 {
    return buf[0 .. std.mem.indexOfScalar(u8, buf, 0) orelse buf.len];
}

fn copyZ(dst: []u8, value: []const u8) void {
    @memset(dst, 0);
    const n = @min(value.len, if (dst.len > 0) dst.len - 1 else 0);
    if (n > 0) @memcpy(dst[0..n], value[0..n]);
}

fn plain(src: std.builtin.SourceLocation, dir: @FieldType(dvui.BoxWidget.InitOptions, "dir"), options: dvui.Options) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = dir }, (dvui.Options{
        .expand = .horizontal,
        .max_size_content = .width(0),
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    }).override(options));
}

fn providerName(provider: favorites.Provider) []const u8 {
    return switch (provider) {
        .modrinth => "Modrinth",
        .curseforge => "CurseForge",
    };
}

fn failureMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.EmptyGroupName => "请输入分组名称。",
        error.GroupNameTooLong => "分组名称过长，请控制在 64 字节以内。",
        error.DuplicateGroupName => "已存在同名分组，请换一个名称。",
        error.GroupNotFound => "目标分组不存在或已被删除。",
        error.TooManyGroups => "分组数量已达上限。",
        error.TooManyItems => "收藏数量已达上限。",
        error.GroupingNotSupported => "整合包不支持加入资源分组。",
        else => fmt("操作失败：{s}", .{@errorName(err)}),
    };
}

fn countKind(doc: *const favorites.Document, kind: favorites.Kind) usize {
    var total: usize = 0;
    for (doc.items) |item| if (item.kind == kind) {
        total += 1;
    };
    return total;
}

fn countUngrouped(doc: *const favorites.Document) usize {
    var total: usize = 0;
    for (doc.items) |item| if (item.kind.supportsGrouping() and item.isUngrouped()) {
        total += 1;
    };
    return total;
}

fn countGroup(doc: *const favorites.Document, group_id: []const u8) usize {
    var total: usize = 0;
    for (doc.items) |item| {
        if (item.hasGroup(group_id)) {
            total += 1;
        }
    }
    return total;
}

fn matchesSearch(item: favorites.Item, query: []const u8) bool {
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed.len == 0) return true;
    return containsIgnoreCase(item.name, trimmed) or
        containsIgnoreCase(item.summary, trimmed) or
        containsIgnoreCase(item.project_id, trimmed);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn matchesFilter(ui: *const Ui, item: favorites.Item) bool {
    return switch (ui.filter_mode) {
        .all => true,
        .kind => item.kind == ui.filter_kind,
        .ungrouped => item.kind.supportsGrouping() and item.isUngrouped(),
        .group => item.hasGroup(ui.selectedGroupId()),
    };
}

pub fn drawSidebar(ui: *Ui, store: *const favorites.Store, enabled: bool) void {
    const doc = store.snapshot();
    const ungrouped_count = countUngrouped(doc);
    if (ui.filter_mode == .group and store.findGroup(ui.selectedGroupId()) == null) {
        ui.filter_mode = .all;
    }
    if (ui.filter_mode == .ungrouped and ungrouped_count == 0) {
        ui.filter_mode = .all;
    }

    const scroll = components.scrollBody(@src());
    defer scroll.deinit();

    if (components.sidebarItem(@src(), "fav-all", fmt("全部 ({d})", .{doc.items.len}), .{
        .icon = dvui.entypo.star,
        .selected = ui.filter_mode == .all,
        .enabled = enabled,
    })) {
        ui.filter_mode = .all;
        ui.scroll = .{};
    }

    const kind_entries = .{
        .{ favorites.Kind.modpack, "fav-modpack", dvui.entypo.archive },
        .{ favorites.Kind.mod, "fav-mod", dvui.entypo.box },
        .{ favorites.Kind.resourcepack, "fav-resourcepack", dvui.entypo.layers },
        .{ favorites.Kind.shader, "fav-shader", dvui.entypo.brush },
    };
    inline for (kind_entries) |entry| {
        const kind = entry[0];
        if (components.sidebarItem(@src(), entry[1], fmt("{s} ({d})", .{ kind.label(), countKind(doc, kind) }), .{
            .icon = entry[2],
            .selected = ui.filter_mode == .kind and ui.filter_kind == kind,
            .enabled = enabled,
        })) {
            ui.filter_mode = .kind;
            ui.filter_kind = kind;
            ui.scroll = .{};
        }
    }

    _ = dvui.separator(@src(), .{
        .expand = .horizontal,
        .margin = .{ .y = theme.spacing.card_gap, .h = theme.spacing.card_gap },
        .color_border = .{ .color = theme.colors.outline },
    });

    components.hint(@src(), "资源分组");
    _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.row_gap) });

    if (components.sidebarAction(@src(), "favorites-new-group", "新建分组", .{
        .icon = dvui.entypo.plus,
        .enabled = enabled,
    })) {
        ui.openCreateGroup();
    }

    if (ungrouped_count > 0) {
        if (components.sidebarItem(@src(), "fav-ungrouped", fmt("未分组 ({d})", .{ungrouped_count}), .{
            .icon = dvui.entypo.folder,
            .selected = ui.filter_mode == .ungrouped,
            .enabled = enabled,
        })) {
            ui.filter_mode = .ungrouped;
            ui.scroll = .{};
        }
    }

    for (doc.groups) |group| {
        const selected = ui.filter_mode == .group and std.mem.eql(u8, ui.selectedGroupId(), group.id);
        if (components.sidebarItem(@src(), group.id, fmt("{s} ({d})", .{ group.name, countGroup(doc, group.id) }), .{
            .icon = dvui.entypo.folder,
            .selected = selected,
            .enabled = enabled,
        })) {
            ui.filter_mode = .group;
            copyZ(&ui.filter_group_id, group.id);
            ui.scroll = .{};
        }
    }
}

pub fn drawPage(ui: *Ui, store: *favorites.Store, enabled: bool) void {
    const doc = store.snapshot();
    const ungrouped_count = countUngrouped(doc);
    if (ui.filter_mode == .group and store.findGroup(ui.selectedGroupId()) == null) {
        ui.filter_mode = .all;
    }
    if (ui.filter_mode == .ungrouped and ungrouped_count == 0) {
        ui.filter_mode = .all;
    }

    if (components.shouldAlert(ui.failure, &ui.alerted_failure)) |err| {
        components.alert(@src(), "收藏操作失败", failureMessage(err));
    }

    const active_group: ?favorites.Group = if (ui.filter_mode == .group) store.findGroup(ui.selectedGroupId()) else null;
    const heading_text = switch (ui.filter_mode) {
        .all => "全部收藏",
        .kind => ui.filter_kind.label(),
        .ungrouped => "未分组",
        .group => if (active_group) |g| g.name else "收藏",
    };

    const root = plain(@src(), .vertical, .{ .expand = .both, .tag = "favorites-page" });
    defer root.deinit();

    {
        const header = plain(@src(), .horizontal, .{ .margin = .{ .h = theme.spacing.row_gap } });
        defer header.deinit();
        if (active_group) |group| {
            const actions = plain(@src(), .horizontal, .{ .expand = .none, .gravity_x = 1, .gravity_y = 0.5 });
            defer actions.deinit();
            if (components.iconButton(@src(), "重命名分组", dvui.entypo.pencil, .{
                .enabled = enabled,
                .standalone = true,
                .tag = "favorites-rename-group",
            })) ui.openRenameGroup(group);
            if (components.iconButton(@src(), "删除分组", dvui.entypo.trash, .{
                .enabled = enabled,
                .destructive = true,
                .standalone = true,
                .tag = "favorites-delete-group",
            })) ui.openDeleteGroup(group);
        }
        const title_box = plain(@src(), .vertical, .{ .gravity_y = 0.5 });
        defer title_box.deinit();
        components.title(@src(), heading_text);
    }

    if (ui.filter_mode == .kind and ui.filter_kind == .modpack) {
        components.hint(@src(), "整合包不参与资源分组，后续安装新整合包时可直接选用。");
    } else if (active_group != null) {
        components.hint(@src(), "仅模组、资源包与光影支持归入自定义分组。");
    }

    {
        const search_row = plain(@src(), .vertical, .{ .margin = .{ .y = theme.spacing.card_gap, .h = theme.spacing.card_gap } });
        defer search_row.deinit();
        var input: dvui.TextEntryWidget = undefined;
        input.init(@src(), .{ .text = .{ .buffer = &ui.search } }, components.entryOptions("搜索收藏", .{
            .tag = "favorites-search",
            .standalone = true,
            .gap_after = 0,
        }));
        const was_empty = input.len == 0;
        if (was_empty) _ = input.textLayout.selectionGet(0);
        input.processEvents();
        if (was_empty and input.textLayout.sel_move == .mouse) input.textLayout.sel_move = .none;
        theme.drawEntry(&input, true);
        const placeholder = components.EntryPlaceholder.capture(&input, true);
        theme.deinitEntry(&input);
        placeholder.draw(@src(), "搜索已收藏的名称、简介或 ID");
    }

    const scroll = components.scrollArea(@src(), .{ .horizontal = .none, .scroll_info = &ui.scroll }, .{
        .expand = .both,
        .background = false,
        .padding = R.all(0),
        .margin = R.all(0),
        .border = R.all(0),
    });
    defer scroll.deinit();

    const query = sliceZ(&ui.search);
    const narrow = scroll.data().contentRect().w < 560;

    var shown: usize = 0;

    for (doc.items, 0..) |item, i| {
        if (!matchesFilter(ui, item) or !matchesSearch(item, query)) continue;
        shown += 1;

        const card = components.bentoPanel(@src(), .{
            .id_extra = i,
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(if (narrow) 14 else 16),
            .margin = .{ .h = 12 },
        });
        defer card.deinit();

        const icon_side: f32 = if (narrow) 48 else 56;
        const visible = !card.data().borderRectScale().r.intersect(dvui.clipGet()).empty();
        const bitmap: ?*const resource_icons.Bitmap = if (ui.icon_cache) |*cache| blk: {
            if (enabled and visible) {
                const bmp = cache.get(item.icon_url);
                if (cache.busy()) dvui.refresh(null, @src(), null);
                break :blk bmp;
            }
            const url = item.icon_url orelse break :blk null;
            for (cache.entries.items) |entry| if (std.mem.eql(u8, entry.url, url)) break :blk entry.bitmap;
            break :blk null;
        } else null;

        {
            const row = plain(@src(), .horizontal, .{});
            defer row.deinit();

            {
                const icon_box = dvui.box(@src(), .{}, .{
                    .min_size_content = dvui.Size.all(icon_side),
                    .max_size_content = .size(dvui.Size.all(icon_side)),
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
                defer icon_box.deinit();
                resource_icons.draw(@src(), bitmap, icon_side, null);
            }

            const info = plain(@src(), .vertical, .{ .gravity_y = 0.5, .margin = .{ .x = 16 } });
            defer info.deinit();
            const info_width = info.data().contentRect().w;
            const heading_font = theme.headingFont();
            const caption_font = theme.captionFont().withLineHeight(1.25);

            dvui.labelNoFmt(@src(), components.ellipsize(item.name, heading_font, info_width), .{}, .{
                .expand = .horizontal,
                .max_size_content = .width(0),
                .font = heading_font,
                .color_text = .{ .color = theme.colors.foreground },
                .background = false,
                .padding = R.all(0),
                .margin = .{ .h = 4 },
            });

            var meta_line = fmt("{s} · {s}", .{ item.kind.label(), providerName(item.provider) });
            if (item.group_ids.len > 0) {
                var group_names_joined: []const u8 = "";
                for (doc.groups) |group| {
                    if (!item.hasGroup(group.id)) continue;
                    group_names_joined = if (group_names_joined.len == 0)
                        group.name
                    else
                        fmt("{s}, {s}", .{ group_names_joined, group.name });
                }
                if (group_names_joined.len > 0) {
                    meta_line = fmt("{s} · {s}", .{ meta_line, group_names_joined });
                }
            }
            components.textBlock(@src(), meta_line, .{
                .font = caption_font,
                .color_text = .{ .color = theme.colors.accent },
                .margin = .{ .h = if (item.summary.len > 0) @as(f32, 4) else 0 },
            });

            if (item.summary.len > 0) {
                components.textBlock(@src(), components.clampLines(item.summary, caption_font, info_width, 2), .{
                    .font = caption_font,
                    .color_text = .{ .color = theme.colors.muted },
                });
            }
        }

        if (enabled) {
            const card_rect = card.data().borderRectScale().r;
            for (dvui.events()) |*event| {
                if (!event.handled and event.evt == .mouse and event.evt.mouse.action == .press and event.evt.mouse.button == .right and card_rect.contains(event.evt.mouse.p)) {
                    event.handle(@src(), card.data());
                    const window_scale = dvui.windowRectScale();
                    const pos: dvui.Point.Natural = .cast(window_scale.pointFromPhysical(event.evt.mouse.p));
                    ui.openContextMenu(item, pos);
                    break;
                }
            }
        }
    }

    if (shown == 0) {
        if (doc.items.len == 0) {
            components.emptyState(@src(), "暂无收藏内容，可在「获取整合包」或「下载资源」页面点击星标收藏。");
        } else {
            components.emptyState(@src(), "当前筛选条件下没有匹配的收藏内容。");
        }
    }

}

fn drawContextGroupItem(
    label: []const u8,
    id_extra: usize,
    selected: bool,
    item_h: f32,
) bool {
    var btn: dvui.ButtonWidget = undefined;
    btn.init(@src(), .{}, .{
        .id_extra = id_extra,
        .role = .menu_item,
        .label = .{ .text = label },
        .expand = .horizontal,
        .min_size_content = .{ .h = item_h },
        .max_size_content = .height(item_h),
        .padding = .{ .x = 12, .y = 0, .w = 12, .h = 0 },
        .margin = R.all(0),
        .border = R.all(0),
        .corners = .all(theme.controlRadius()),
        .color_fill = .{ .color = if (selected) theme.colors.selected_surface else theme.style.colors.transparent },
        .color_fill_hover = .{ .color = theme.style.colors.pressed_surface },
    });
    btn.processEvents();
    theme.surface.buttonBackground(&btn);
    dvui.labelNoFmt(@src(), label, .{ .ellipsize = true, .align_y = 0.5 }, .{
        .font = theme.bodyFont(),
        .color_text = .{ .color = if (selected) theme.colors.selected_text else theme.colors.foreground },
        .padding = R.all(0),
        .margin = .{ .w = if (selected) @as(f32, 22) else 0 },
        .gravity_y = 0.5,
        .expand = .horizontal,
        .max_size_content = .width(0),
        .background = false,
        .role = .none,
    });
    if (selected) {
        components.fixedIcon(@src(), "已选分组", dvui.entypo.check, 14, .{
            .color_text = .{ .color = theme.colors.accent },
            .gravity_x = 1,
            .gravity_y = 0.5,
            .margin = R.all(0),
        });
    }
    const clicked = btn.clicked();
    btn.deinit();
    return clicked;
}

fn drawContextMenu(ui: *Ui, store: *favorites.Store, enabled: bool) void {
    if (!ui.context_open) return;
    if (!enabled) {
        ui.closeContextMenu();
        return;
    }

    // Dismiss on Escape or any mouse press outside the menu (after the opening frame).
    if (!ui.context_opened_frame) {
        for (dvui.events()) |*event| {
            if (event.evt == .key and event.evt.key.action == .down and event.evt.key.code == .escape) {
                ui.closeContextMenu();
                return;
            }
            if (event.evt == .mouse and event.evt.mouse.action == .press and !ui.context_menu_rect.empty() and !ui.context_menu_rect.contains(event.evt.mouse.p)) {
                ui.closeContextMenu();
                return;
            }
        }
    }
    ui.context_opened_frame = false;

    const doc = store.snapshot();
    const project_id = sliceZ(&ui.context_project_id);
    const current_item: ?favorites.Item = blk: {
        for (doc.items) |item| {
            if (item.provider == ui.context_provider and item.kind == ui.context_kind and std.mem.eql(u8, item.project_id, project_id)) {
                break :blk item;
            }
        }
        break :blk null;
    };
    const is_ungrouped = if (current_item) |item| item.isUngrouped() else true;

    const supports_grouping = ui.context_kind.supportsGrouping();
    const screen = dvui.windowRect();
    const margin: f32 = 8;
    const item_h: f32 = 36;
    const header_h: f32 = 24;
    const divider_h: f32 = 9;
    const pad: f32 = 6;
    const chrome_h: f32 = pad * 2 + 2;
    const menu_w: f32 = if (supports_grouping) 208 else 156;

    const group_rows_h: f32 = if (supports_grouping) @as(f32, @floatFromInt(doc.groups.len + 1)) * item_h else 0;
    const max_groups_h: f32 = @max(item_h * 2, @min(@as(f32, 220), screen.h - margin * 2 - chrome_h - header_h - divider_h - item_h));
    const visible_groups_h: f32 = if (supports_grouping) @min(group_rows_h, max_groups_h) else 0;
    const groups_need_scroll = supports_grouping and group_rows_h > visible_groups_h + 0.5;
    const content_h: f32 = (if (supports_grouping) header_h + visible_groups_h + divider_h else 0) + item_h;
    const menu_h: f32 = content_h + chrome_h;

    const x = std.math.clamp(ui.context_pos.x, screen.x + margin, @max(screen.x + margin, screen.x + screen.w - margin - menu_w));
    const y = if (ui.context_pos.y + menu_h <= screen.y + screen.h - margin)
        ui.context_pos.y
    else if (ui.context_pos.y - menu_h >= screen.y + margin)
        ui.context_pos.y - menu_h
    else
        std.math.clamp(ui.context_pos.y, screen.y + margin, @max(screen.y + margin, screen.y + screen.h - margin - menu_h));
    const menu_rect: R = .{ .x = x, .y = y, .w = menu_w, .h = menu_h };

    var floating: dvui.FloatingWidget = undefined;
    floating.init(@src(), .{}, .{
        .rect = menu_rect,
        .tag = "favorites-context-menu",
        .role = .menu,
        .label = .{ .text = "收藏操作" },
        .border = R.all(1),
        .corners = .all(theme.controlRadius()),
        .padding = R.all(pad),
        .margin = R.all(0),
        .background = false,
        .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
        .color_border = .{ .color = theme.colors.control_outline },
    });
    defer floating.deinit();
    theme.popupBackground(floating.data());
    ui.context_menu_rect = floating.data().borderRectScale().r;

    const content_w = floating.data().contentRect().w;
    const menu_col = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .both,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer menu_col.deinit();

    if (supports_grouping) {
        const header_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .min_size_content = .{ .h = header_h },
            .max_size_content = .height(header_h),
            .padding = .{ .x = 12, .y = 0, .w = 12, .h = 0 },
            .margin = R.all(0),
            .background = false,
        });
        dvui.labelNoFmt(@src(), "分配到分组", .{ .align_y = 0.5 }, .{
            .font = theme.captionFont(),
            .color_text = .{ .color = theme.colors.muted },
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
            .role = .none,
        });
        header_box.deinit();

        var clear_groups = false;
        var toggle_group_id: ?[]const u8 = null;
        if (groups_need_scroll) {
            const scroll = components.scrollArea(@src(), .{ .horizontal = .none, .scroll_info = &ui.context_scroll }, .{
                .min_size_content = .{ .w = content_w, .h = visible_groups_h },
                .max_size_content = .size(.{ .w = content_w, .h = visible_groups_h }),
                .background = false,
                .padding = R.all(0),
                .margin = R.all(0),
                .border = R.all(0),
            });
            defer scroll.deinit();
            if (drawContextGroupItem("未分组", 1000, is_ungrouped, item_h)) {
                clear_groups = true;
            }
            for (doc.groups, 0..) |group, g_idx| {
                const is_sel = if (current_item) |item| item.hasGroup(group.id) else false;
                if (drawContextGroupItem(group.name, 1001 + g_idx, is_sel, item_h)) {
                    toggle_group_id = group.id;
                }
            }
        } else {
            if (drawContextGroupItem("未分组", 1000, is_ungrouped, item_h)) {
                clear_groups = true;
            }
            for (doc.groups, 0..) |group, g_idx| {
                const is_sel = if (current_item) |item| item.hasGroup(group.id) else false;
                if (drawContextGroupItem(group.name, 1001 + g_idx, is_sel, item_h)) {
                    toggle_group_id = group.id;
                }
            }
        }

        if (clear_groups) {
            ui.failure = null;
            store.clearItemGroups(ui.context_provider, ui.context_kind, project_id) catch |err| {
                ui.failure = err;
            };
            ui.closeContextMenu();
            return;
        }
        if (toggle_group_id) |target_gid| {
            ui.failure = null;
            _ = store.toggleItemGroup(ui.context_provider, ui.context_kind, project_id, target_gid) catch |err| {
                ui.failure = err;
            };
            ui.closeContextMenu();
            return;
        }

        const divider = dvui.box(@src(), .{}, .{
            .expand = .horizontal,
            .min_size_content = .{ .h = 1 },
            .max_size_content = .height(1),
            .padding = R.all(0),
            .margin = .{ .x = 8, .y = 4, .w = 8, .h = 4 },
            .background = true,
            .color_fill = .{ .color = theme.colors.outline },
            .role = .none,
        });
        divider.deinit();
    }

    // Remove favorite
    {
        var item_btn: dvui.ButtonWidget = undefined;
        item_btn.init(@src(), .{}, .{
            .id_extra = 0,
            .tag = "favorites-ctx-remove",
            .role = .menu_item,
            .label = .{ .text = "取消收藏" },
            .expand = .horizontal,
            .min_size_content = .{ .h = item_h },
            .max_size_content = .height(item_h),
            .padding = R.all(0),
            .margin = R.all(0),
            .border = R.all(0),
            .corners = .all(theme.controlRadius()),
            .color_fill = .{ .color = theme.style.colors.transparent },
            .color_fill_hover = .{ .color = theme.style.colors.pressed_surface },
        });
        item_btn.processEvents();
        theme.surface.buttonBackground(&item_btn);
        {
            const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .both,
                .padding = .{ .x = 12, .w = 12 },
                .margin = R.all(0),
                .background = false,
            });
            defer row.deinit();
            components.fixedIcon(@src(), "取消收藏", dvui.entypo.trash, 15, .{
                .color_text = .{ .color = theme.colors.danger },
                .margin = .{ .w = 10 },
            });
            dvui.labelNoFmt(@src(), "取消收藏", .{ .align_y = 0.5 }, .{
                .font = theme.bodyFont(),
                .color_text = .{ .color = theme.colors.danger },
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
        }
        const clicked = item_btn.clicked();
        item_btn.deinit();
        if (clicked) {
            ui.failure = null;
            _ = store.removeItem(ui.context_provider, ui.context_kind, project_id) catch |err| {
                ui.failure = err;
            };
            ui.closeContextMenu();
            return;
        }
    }
}

pub fn drawModal(ui: *Ui, store: *favorites.Store, enabled: bool) void {
    drawContextMenu(ui, store, enabled);
    if (ui.modal_mode == .none) return;
    var open = true;
    switch (ui.modal_mode) {
        .none => {},
        .create_group => {
            const win = components.modalWithClose(@src(), "新建分组", 280, &open);
            defer win.deinit();
            if (!open) {
                ui.closeModal();
                return;
            }
            const action = components.modalFormActions(@src(), .{
                .save_label = "创建",
                .save_enabled = enabled and std.mem.trim(u8, sliceZ(&ui.modal_name), " \t\r\n").len > 0,
            });
            const body = plain(@src(), .vertical, .{ .expand = .both });
            defer body.deinit();
            components.fieldLabel(@src(), "分组名称");
            {
                var input: dvui.TextEntryWidget = undefined;
                input.init(@src(), .{ .text = .{ .buffer = &ui.modal_name } }, components.entryOptions("分组名称", .{
                    .tag = "favorites-group-name",
                    .gap_after = 0,
                }));
                const was_empty = input.len == 0;
                if (was_empty) _ = input.textLayout.selectionGet(0);
                input.processEvents();
                if (was_empty and input.textLayout.sel_move == .mouse) input.textLayout.sel_move = .none;
                theme.drawEntry(&input, false);
                const placeholder = components.EntryPlaceholder.capture(&input, true);
                theme.deinitEntry(&input);
                placeholder.draw(@src(), "例如：性能优化、生电必备、画质光影");
            }
            switch (action) {
                .cancel => ui.closeModal(),
                .save => {
                    ui.failure = null;
                    if (store.createGroup(sliceZ(&ui.modal_name))) |new_id| {
                        ui.filter_mode = .group;
                        copyZ(&ui.filter_group_id, new_id);
                        ui.scroll = .{};
                        ui.closeModal();
                    } else |err| {
                        ui.failure = err;
                    }
                },
                .none => {},
            }
        },
        .rename_group => {
            const win = components.modalWithClose(@src(), "重命名分组", 280, &open);
            defer win.deinit();
            if (!open) {
                ui.closeModal();
                return;
            }
            const action = components.modalFormActions(@src(), .{
                .save_label = "保存",
                .save_enabled = enabled and std.mem.trim(u8, sliceZ(&ui.modal_name), " \t\r\n").len > 0,
            });
            const body = plain(@src(), .vertical, .{ .expand = .both });
            defer body.deinit();
            components.fieldLabel(@src(), "分组名称");
            _ = components.entry(@src(), "分组名称", &ui.modal_name, .{ .tag = "favorites-rename-input", .gap_after = 0 });
            switch (action) {
                .cancel => ui.closeModal(),
                .save => {
                    ui.failure = null;
                    if (store.renameGroup(sliceZ(&ui.modal_group_id), sliceZ(&ui.modal_name))) |_| {
                        ui.closeModal();
                    } else |err| {
                        ui.failure = err;
                    }
                },
                .none => {},
            }
        },
        .delete_group => {
            const win = components.modalWithClose(@src(), "删除分组", 220, &open);
            defer win.deinit();
            if (!open) {
                ui.closeModal();
                return;
            }
            const actions = components.modalActions(@src(), 2);
            const cancel = actions.action(@src(), 0, "取消", .{});
            const confirm = actions.action(@src(), 1, "删除", .{ .enabled = enabled, .destructive = true });
            actions.deinit();
            const body = plain(@src(), .vertical, .{ .expand = .both });
            defer body.deinit();
            components.text(@src(), fmt("确定要删除分组「{s}」吗？删除后不会取消收藏，分组内的资源会自动移入「未分组」。", .{sliceZ(&ui.modal_name)}), theme.colors.foreground);
            if (cancel) {
                ui.closeModal();
            } else if (confirm) {
                ui.failure = null;
                if (store.deleteGroup(sliceZ(&ui.modal_group_id))) |_| {
                    if (ui.filter_mode == .group and std.mem.eql(u8, ui.selectedGroupId(), sliceZ(&ui.modal_group_id))) {
                        ui.filter_mode = .all;
                    }
                    ui.closeModal();
                } else |err| {
                    ui.failure = err;
                }
            }
        },
    }
}
