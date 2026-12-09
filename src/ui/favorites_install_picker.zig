//! Reusable collapsible picker for installing favorited mods, resource packs,
//! and shaders alongside new instances or modpacks, plus a non-blocking
//! installation status banner.
const std = @import("std");
const dvui = @import("dvui");
const config = @import("../core/config.zig");
const favorites = @import("../core/favorites.zig");
const batch = @import("../application/favorites_batch_installer.zig");
const resource_icons = @import("resource_icons.zig");
const theme = @import("theme.zig");
const components = @import("components.zig");

const A = std.mem.Allocator;
const R = dvui.Rect;
const fmt = components.fmt;

pub const State = struct {
    expanded: bool = false,
    selected_keys: std.StringHashMapUnmanaged(void) = .{},
    collapsed_groups: std.StringHashMapUnmanaged(void) = .{},
    last_target_hash: u64 = 0,

    pub fn deinit(self: *State, a: A) void {
        self.clearSelections(a);
        self.selected_keys.deinit(a);
        self.clearCollapsed(a);
        self.collapsed_groups.deinit(a);
        self.* = .{};
    }

    pub fn reset(self: *State, a: A) void {
        self.clearSelections(a);
        self.clearCollapsed(a);
        self.expanded = false;
        self.last_target_hash = 0;
    }

    pub fn clearSelections(self: *State, a: A) void {
        var it = self.selected_keys.keyIterator();
        while (it.next()) |k| a.free(k.*);
        self.selected_keys.clearRetainingCapacity();
    }

    pub fn clearCollapsed(self: *State, a: A) void {
        var it = self.collapsed_groups.keyIterator();
        while (it.next()) |k| a.free(k.*);
        self.collapsed_groups.clearRetainingCapacity();
    }

    fn groupKey(group_id: ?[]const u8) []const u8 {
        return group_id orelse "__ungrouped__";
    }

    pub fn isGroupCollapsed(self: *const State, group_id: ?[]const u8) bool {
        return self.collapsed_groups.contains(groupKey(group_id));
    }

    pub fn toggleGroupCollapsed(self: *State, a: A, group_id: ?[]const u8) void {
        const k = groupKey(group_id);
        if (self.collapsed_groups.fetchRemove(k)) |kv| {
            a.free(kv.key);
        } else {
            const owned = a.dupe(u8, k) catch return;
            self.collapsed_groups.put(a, owned, {}) catch {
                a.free(owned);
            };
        }
    }

    fn keyBuf(buf: *[256]u8, provider: favorites.Provider, project_id: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, "{s}:{s}", .{ @tagName(provider), project_id }) catch project_id;
    }

    pub fn isSelected(self: *const State, provider: favorites.Provider, project_id: []const u8) bool {
        var buf: [256]u8 = undefined;
        return self.selected_keys.contains(keyBuf(&buf, provider, project_id));
    }

    pub fn setSelected(self: *State, a: A, provider: favorites.Provider, project_id: []const u8, on: bool) void {
        var buf: [256]u8 = undefined;
        const k = keyBuf(&buf, provider, project_id);
        if (on) {
            if (self.selected_keys.contains(k)) return;
            const owned = a.dupe(u8, k) catch return;
            self.selected_keys.put(a, owned, {}) catch {
                a.free(owned);
            };
        } else {
            if (self.selected_keys.fetchRemove(k)) |kv| {
                a.free(kv.key);
            }
        }
    }

    pub fn selectedCount(self: *const State, snap: batch.ResolveSnapshot) usize {
        if (snap.phase != .ready) return 0;
        var count: usize = 0;
        for (snap.entries) |entry| {
            if (entry.status == .compatible and entry.version != null and self.isSelected(entry.provider, entry.project_id)) {
                count += 1;
            }
        }
        return count;
    }

    pub fn collectSelected(self: *const State, a: A, snap: batch.ResolveSnapshot) ![]batch.InstallTarget {
        if (snap.phase != .ready) return &.{};
        var out: std.ArrayList(batch.InstallTarget) = .empty;
        errdefer out.deinit(a);
        for (snap.entries) |entry| {
            if (entry.status != .compatible) continue;
            const ver = entry.version orelse continue;
            if (!self.isSelected(entry.provider, entry.project_id)) continue;
            try out.append(a, .{
                .name = entry.name,
                .kind = entry.kind,
                .version = ver,
            });
        }
        return out.toOwnedSlice(a);
    }
};

fn targetHash(mc_version: []const u8, loader: config.Loader) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(mc_version);
    h.update(&.{ 0, @intFromEnum(loader) });
    return h.final();
}

fn findResolved(snap: batch.ResolveSnapshot, provider: favorites.Provider, project_id: []const u8) ?batch.ResolvedItem {
    for (snap.entries) |entry| {
        if (entry.provider == provider and std.mem.eql(u8, entry.project_id, project_id)) return entry;
    }
    return null;
}

pub fn draw(
    src: std.builtin.SourceLocation,
    a: A,
    state: *State,
    store: ?*favorites.Store,
    controller: ?*batch.Controller,
    icon_cache: ?*resource_icons.Manager,
    mc_version: ?[]const u8,
    loader: config.Loader,
    enabled: bool,
    tag_prefix: []const u8,
) void {
    const fav_store = store orelse return;
    const ctrl = controller orelse return;
    const mc = mc_version orelse return;
    if (mc.len == 0) return;

    const doc = fav_store.snapshot();
    var installable_count: usize = 0;
    for (doc.items) |item| {
        if (item.kind.supportsGrouping()) installable_count += 1;
    }
    if (installable_count == 0) return;

    const th = targetHash(mc, loader);
    if (state.last_target_hash != th) {
        state.clearSelections(a);
        state.last_target_hash = th;
    }

    const snap = ctrl.resolveSnapshot();
    const matches_target = std.mem.eql(u8, snap.minecraft_version, mc) and snap.loader == loader;
    const selected_count = if (matches_target) state.selectedCount(snap) else 0;
    const title = if (selected_count > 0)
        fmt("同时安装收藏内容（已选 {d} 项）", .{selected_count})
    else
        "同时安装收藏内容";

    const panel_key = fmt("{s}-favorites-picker", .{tag_prefix});
    const panel = components.disclosurePanel(src, panel_key, title, &state.expanded, .{
        .margin = .{ .h = theme.spacing.group_gap },
    });
    defer panel.deinit();

    if (!state.expanded) return;

    ctrl.ensureResolved(doc, mc, loader) catch {};
    const live_snap = ctrl.resolveSnapshot();
    const live_matches = std.mem.eql(u8, live_snap.minecraft_version, mc) and live_snap.loader == loader;
    const resolving = live_snap.phase == .working or !live_matches;

    // Summary + global select-all / clear / refresh bar
    {
        const bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = .{ .h = theme.spacing.row_gap },
            .background = false,
        });
        defer bar.deinit();

        if (resolving) {
            const label_text = if (live_matches and live_snap.total > 0)
                fmt("正在检测兼容性 ({d}/{d})…", .{ live_snap.checked, live_snap.total })
            else
                "正在检测兼容性…";
            dvui.labelNoFmt(@src(), label_text, .{ .align_y = 0.5 }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.muted },
                .gravity_y = 0.5,
                .expand = .horizontal,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
        } else {
            var compat_count: usize = 0;
            for (live_snap.entries) |entry| {
                if (entry.status == .compatible and entry.version != null) compat_count += 1;
            }
            const cur_sel = state.selectedCount(live_snap);
            dvui.labelNoFmt(@src(), fmt("兼容 {d} / {d} 项", .{ compat_count, live_snap.entries.len }), .{ .align_y = 0.5 }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.muted },
                .gravity_y = 0.5,
                .expand = .horizontal,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            if (compat_count > 0 and cur_sel < compat_count) {
                if (compactAction(@src(), fmt("{s}-fav-sel-all", .{tag_prefix}), "全选兼容", enabled)) {
                    for (live_snap.entries) |entry| {
                        if (entry.status == .compatible and entry.version != null) {
                            state.setSelected(a, entry.provider, entry.project_id, true);
                        }
                    }
                }
            }
            if (cur_sel > 0) {
                if (compactAction(@src(), fmt("{s}-fav-clear", .{tag_prefix}), "清空", enabled)) {
                    state.clearSelections(a);
                }
            }
            if (compactAction(@src(), fmt("{s}-fav-refresh", .{tag_prefix}), "重新检测", enabled)) {
                ctrl.refreshResolve(doc, mc, loader) catch {};
            }
        }
    }

    var row_id: usize = 1;
    // Named groups first
    for (doc.groups, 0..) |group, gi| {
        var group_items: usize = 0;
        for (doc.items) |item| {
            if (!item.kind.supportsGrouping()) continue;
            if (item.group_id) |gid| {
                if (std.mem.eql(u8, gid, group.id)) group_items += 1;
            }
        }
        if (group_items == 0) continue;
        drawGroupSection(a, state, doc, icon_cache, live_snap, live_matches, resolving, group.id, group.name, gi + 1, enabled, &row_id);
    }

    // Ungrouped items
    var ungrouped_items: usize = 0;
    for (doc.items) |item| {
        if (item.kind.supportsGrouping() and item.group_id == null) ungrouped_items += 1;
    }
    if (ungrouped_items > 0) {
        drawGroupSection(a, state, doc, icon_cache, live_snap, live_matches, resolving, null, "未分组", doc.groups.len + 1, enabled, &row_id);
    }
}

fn drawGroupSection(
    a: A,
    state: *State,
    doc: *const favorites.Document,
    icon_cache: ?*resource_icons.Manager,
    snap: batch.ResolveSnapshot,
    matches: bool,
    resolving: bool,
    group_id: ?[]const u8,
    group_name: []const u8,
    section_index: usize,
    enabled: bool,
    row_id: *usize,
) void {
    var total_in_group: usize = 0;
    var compat_in_group: usize = 0;
    var selected_in_group: usize = 0;
    for (doc.items) |item| {
        if (!item.kind.supportsGrouping()) continue;
        const in_group = if (group_id) |gid|
            (if (item.group_id) |ig| std.mem.eql(u8, ig, gid) else false)
        else
            item.group_id == null;
        if (!in_group) continue;
        total_in_group += 1;
        if (!resolving and matches) {
            if (findResolved(snap, item.provider, item.project_id)) |res| {
                if (res.status == .compatible and res.version != null) {
                    compat_in_group += 1;
                    if (state.isSelected(item.provider, item.project_id)) selected_in_group += 1;
                }
            }
        }
    }

    const collapsed = state.isGroupCollapsed(group_id);

    // Collapsible group header
    {
        const header = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = section_index,
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = .{ .y = 2, .h = 2 },
            .margin = .{ .y = if (section_index > 1) theme.spacing.row_gap else 0, .h = if (collapsed) 2 else 4 },
            .background = false,
        });
        defer header.deinit();

        {
            var toggle: dvui.ButtonWidget = undefined;
            const header_label = if (collapsed and selected_in_group > 0)
                fmt("{s} ({d}) · 已选 {d}", .{ group_name, total_in_group, selected_in_group })
            else
                fmt("{s} ({d})", .{ group_name, total_in_group });
            toggle.init(@src(), .{ .draw_focus = false }, .{
                .id_extra = section_index,
                .label = .{ .text = header_label },
                .expand = .horizontal,
                .max_size_content = .width(0),
                .gravity_y = 0.5,
                .padding = .{ .x = 4, .w = 6, .y = 4, .h = 4 },
                .margin = R.all(0),
                .border = R.all(0),
                .corners = .all(theme.controlRadius()),
                .background = false,
                .color_fill = .{ .color = dvui.Color.transparent },
                .color_fill_hover = .{ .color = theme.colors.selected_surface },
                .color_fill_press = .{ .color = theme.colors.pressed_surface },
            });
            defer toggle.deinit();
            toggle.processEvents();
            if (toggle.hovered() or toggle.pressed()) toggle.drawBackground();
            {
                const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                    .role = .none,
                });
                defer row.deinit();
                components.fixedIcon(@src(), header_label, if (collapsed) dvui.entypo.chevron_right else dvui.entypo.chevron_down, 14, .{
                    .color_text = .{ .color = theme.colors.muted },
                    .margin = .{ .w = 6 },
                });
                dvui.labelNoFmt(@src(), header_label, .{ .ellipsize = true, .align_y = 0.5 }, .{
                    .font = theme.bodyFont(),
                    .color_text = .{ .color = theme.colors.foreground },
                    .gravity_y = 0.5,
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
            }
            if (toggle.clicked()) state.toggleGroupCollapsed(a, group_id);
        }

        if (!resolving and compat_in_group > 0) {
            const all_selected = selected_in_group == compat_in_group;
            const btn_label = if (all_selected) "取消全选" else "全选分组";
            if (compactAction(@src(), fmt("fav-grp-toggle-{d}", .{section_index}), btn_label, enabled)) {
                for (doc.items) |item| {
                    if (!item.kind.supportsGrouping()) continue;
                    const in_group = if (group_id) |gid|
                        (if (item.group_id) |ig| std.mem.eql(u8, ig, gid) else false)
                    else
                        item.group_id == null;
                    if (!in_group) continue;
                    if (findResolved(snap, item.provider, item.project_id)) |res| {
                        if (res.status == .compatible and res.version != null) {
                            state.setSelected(a, item.provider, item.project_id, !all_selected);
                        }
                    }
                }
            }
        }
    }

    if (collapsed) return;

    // Group items as clickable selection cards (icon + name/version + kind pill + right checkmark)
    for (doc.items) |item| {
        if (!item.kind.supportsGrouping()) continue;
        const in_group = if (group_id) |gid|
            (if (item.group_id) |ig| std.mem.eql(u8, ig, gid) else false)
        else
            item.group_id == null;
        if (!in_group) continue;
        const id_extra = row_id.*;
        row_id.* += 1;

        const resolved: ?batch.ResolvedItem = if (!resolving and matches) findResolved(snap, item.provider, item.project_id) else null;
        const is_compat = if (resolved) |r| r.status == .compatible and r.version != null else false;
        const interactive = is_compat and enabled;
        const selected = is_compat and state.isSelected(item.provider, item.project_id);
        const status_text: []const u8 = if (resolving)
            "检测中…"
        else if (resolved) |r| switch (r.status) {
            .compatible => if (r.version) |v| v.name else "兼容",
            .vanilla_mod_unsupported => "原版不支持模组",
            .incompatible => "无兼容版本",
            .manual_only => "需手动下载",
            .provider_disabled => "未启用 CurseForge",
            .failed => "检测失败",
        } else "未检测";

        var card: dvui.ButtonWidget = undefined;
        card.init(@src(), .{ .draw_focus = false, .grayed = !interactive }, .{
            .id_extra = id_extra,
            .label = .{ .text = item.name },
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = .{ .x = 12, .w = 12, .y = 8, .h = 8 },
            .margin = .{ .h = 6 },
            .border = R.all(1),
            .corners = .all(theme.cardRadius()),
            .background = true,
            .color_fill = .{ .color = if (selected) theme.colors.selected_surface else theme.colors.sidebar },
            .color_fill_hover = .{ .color = if (interactive or selected) theme.colors.selected_surface else theme.colors.sidebar },
            .color_fill_press = .{ .color = if (interactive) theme.colors.pressed_surface else if (selected) theme.colors.selected_surface else theme.colors.sidebar },
            .color_border = .{ .color = if (selected) theme.colors.accent else theme.colors.outline },
            .tab_index = if (interactive) null else 0,
        });
        defer card.deinit();

        if (interactive) card.processEvents();
        theme.surface.buttonBackground(&card);

        const visible = !card.data().borderRectScale().r.intersect(dvui.clipGet()).empty();
        const bitmap: ?*const resource_icons.Bitmap = if (icon_cache) |cache| blk: {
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
            const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
                .role = .none,
            });
            defer row.deinit();

            const icon_side: f32 = 34;
            {
                const icon_box = dvui.box(@src(), .{}, .{
                    .min_size_content = dvui.Size.all(icon_side),
                    .max_size_content = .size(dvui.Size.all(icon_side)),
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = .{ .w = 12 },
                    .background = false,
                    .role = .none,
                });
                defer icon_box.deinit();
                resource_icons.draw(@src(), bitmap, icon_side, null);
            }

            {
                const info = dvui.box(@src(), .{}, .{
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .gravity_y = 0.5,
                    .padding = R.all(0),
                    .margin = .{ .w = 10 },
                    .background = false,
                    .role = .none,
                });
                defer info.deinit();

                dvui.labelNoFmt(@src(), item.name, .{ .ellipsize = true }, .{
                    .font = theme.bodyFont(),
                    .color_text = .{ .color = if (is_compat) theme.colors.foreground else theme.colors.muted },
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .padding = R.all(0),
                    .margin = .{ .h = 2 },
                    .background = false,
                });

                dvui.labelNoFmt(@src(), status_text, .{ .ellipsize = true }, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = if (is_compat or resolving) theme.colors.muted else theme.colors.danger },
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
            }

            dvui.labelNoFmt(@src(), item.kind.label(), .{ .align_y = 0.5 }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.muted },
                .gravity_y = 0.5,
                .padding = .{ .x = 6, .w = 6, .y = 1, .h = 1 },
                .margin = .{ .w = 4 },
                .border = R.all(1),
                .corners = .all(theme.controlRadius()),
                .background = false,
                .color_border = .{ .color = theme.colors.outline },
            });

            components.selectionCheck(@src(), .{
                .selected = selected,
                .enabled = interactive,
                .gravity_y = 0.5,
            });
        }

        theme.drawCardOutline(card.data(), card.focused());
        if (interactive and card.clicked()) {
            state.setSelected(a, item.provider, item.project_id, !selected);
        }
    }
}

fn compactAction(src: std.builtin.SourceLocation, key: []const u8, label: []const u8, enabled: bool) bool {
    const id_extra: usize = @truncate(std.hash.Wyhash.hash(0, key));
    var btn: dvui.ButtonWidget = undefined;
    const font = theme.captionFont();
    btn.init(src, .{ .draw_focus = false, .grayed = !enabled }, .{
        .id_extra = id_extra,
        .label = .{ .text = label },
        .font = font,
        .gravity_y = 0.5,
        .padding = .{ .x = 8, .w = 8, .y = 3, .h = 3 },
        .margin = .{ .x = 6 },
        .border = R.all(1),
        .corners = .all(theme.controlRadius()),
        .background = true,
        .color_fill = .{ .color = theme.colors.surface },
        .color_border = .{ .color = theme.colors.outline },
    });
    defer btn.deinit();
    if (enabled) btn.processEvents();
    theme.buttonBackground(&btn, .{ .material = !enabled });
    dvui.labelNoFmt(@src(), label, .{ .align_x = 0.5, .align_y = 0.5 }, .{
        .id_extra = id_extra,
        .font = font,
        .color_text = .{ .color = if (enabled) theme.colors.foreground else theme.colors.muted },
        .gravity_x = 0.5,
        .gravity_y = 0.5,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    return enabled and btn.clicked();
}

/// Non-blocking status banner shown while or after installing queued favorites.
pub fn drawInstallBanner(src: std.builtin.SourceLocation, controller: ?*batch.Controller, allow_mutations: bool) void {
    const ctrl = controller orelse return;
    const snap = ctrl.installSnapshot();
    if (snap.phase == .idle or snap.dismissed) return;

    const card = components.bentoPanel(src, .{
        .tag = "favorites-batch-install-banner",
        .padding = .{ .x = 14, .w = 14, .y = 10, .h = 10 },
        .margin = .{ .h = theme.spacing.row_gap },
    });
    defer card.deinit();

    const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .max_size_content = .width(0),
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer row.deinit();

    const message: []const u8 = switch (snap.phase) {
        .working => if (snap.current_item.len != 0)
            fmt("正在为「{s}」安装收藏内容 ({d}/{d})：{s}", .{ snap.instance_name, snap.completed, snap.total, snap.current_item })
        else
            fmt("正在为「{s}」安装收藏内容 ({d}/{d})…", .{ snap.instance_name, snap.completed, snap.total }),
        .complete => blk: {
            if (snap.failed > 0 and snap.skipped > 0) {
                break :blk fmt("「{s}」收藏安装完成：成功 {d} 项，跳过 {d} 项，失败 {d} 项", .{ snap.instance_name, snap.succeeded, snap.skipped, snap.failed });
            } else if (snap.failed > 0) {
                break :blk fmt("「{s}」收藏安装完成：成功 {d} 项，失败 {d} 项", .{ snap.instance_name, snap.succeeded, snap.failed });
            } else if (snap.skipped > 0) {
                break :blk fmt("「{s}」收藏安装完成：成功 {d} 项，跳过 {d} 项（已存在）", .{ snap.instance_name, snap.succeeded, snap.skipped });
            } else {
                break :blk fmt("已为「{s}」安装 {d} 项收藏内容", .{ snap.instance_name, snap.succeeded });
            }
        },
        .canceled => fmt("已取消为「{s}」安装收藏内容（已完成 {d}/{d}）", .{ snap.instance_name, snap.succeeded, snap.total }),
        .idle => "",
    };

    dvui.labelNoFmt(@src(), message, .{ .ellipsize = true, .align_y = 0.5 }, .{
        .font = theme.bodyFont(),
        .color_text = .{ .color = if (snap.phase == .complete and snap.failed > 0) theme.colors.danger else theme.colors.foreground },
        .gravity_y = 0.5,
        .expand = .horizontal,
        .max_size_content = .width(0),
        .padding = R.all(0),
        .margin = .{ .w = 8 },
        .background = false,
    });

    if (snap.phase == .working) {
        if (compactAction(@src(), "fav-banner-cancel", "取消", allow_mutations)) {
            ctrl.cancelInstall();
        }
    } else {
        if (compactAction(@src(), "fav-banner-dismiss", "关闭", true)) {
            ctrl.dismissInstallBanner();
        }
    }
}
