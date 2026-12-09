//! Modal dialog and non-blocking progress banner for batch checking and
//! transactionally upgrading installed mods, resource packs, and shaders.
const std = @import("std");
const dvui = @import("dvui");
const config = @import("../core/config.zig");
const local = @import("../core/local_content.zig");
const updater = @import("../application/content_updater.zig");
const mods_snapshot = @import("../application/mods_snapshot.zig");
const components = @import("components.zig");
const theme = @import("theme.zig");
const resource_icons = @import("resource_icons.zig");

const A = std.mem.Allocator;
const R = dvui.Rect;
const fmt = components.fmt;

pub const State = struct {
    allocator: A,
    open: bool = false,
    selected: std.ArrayList([]u8) = .empty,
    seeded_hash: u64 = 0,
    failure: ?anyerror = null,

    pub fn init(a: A) State {
        return .{ .allocator = a };
    }

    pub fn deinit(self: *State) void {
        self.clearSelection();
        self.selected.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn clearSelection(self: *State) void {
        for (self.selected.items) |path| self.allocator.free(path);
        self.selected.clearRetainingCapacity();
        self.seeded_hash = 0;
    }

    pub fn isSelected(self: *const State, local_path: []const u8) bool {
        for (self.selected.items) |item| {
            if (std.mem.eql(u8, item, local_path)) return true;
        }
        return false;
    }

    pub fn setSelected(self: *State, local_path: []const u8, value: bool) void {
        for (self.selected.items, 0..) |item, i| {
            if (std.mem.eql(u8, item, local_path)) {
                if (!value) {
                    self.allocator.free(item);
                    _ = self.selected.swapRemove(i);
                }
                return;
            }
        }
        if (value) {
            const copy = self.allocator.dupe(u8, local_path) catch return;
            self.selected.append(self.allocator, copy) catch {
                self.allocator.free(copy);
            };
        }
    }

    fn seedFromSnapshot(self: *State, snap: updater.CheckSnapshot) void {
        var h = std.hash.Wyhash.init(0);
        h.update(snap.instance_id);
        h.update(&.{ @intFromEnum(snap.kind), @intFromEnum(snap.phase) });
        for (snap.candidates) |c| {
            if (c.status != .update_available) continue;
            h.update(c.local_path);
            h.update(&.{0});
            if (c.latest_version) |v| h.update(v.id);
            h.update(&.{0});
        }
        const sig = h.final();
        if (sig == self.seeded_hash) return;
        self.clearSelection();
        self.seeded_hash = sig;
        for (snap.candidates) |c| {
            if (c.status == .update_available and c.latest_version != null) {
                self.setSelected(c.local_path, true);
            }
        }
    }
};

fn kindTitle(kind: local.Kind) []const u8 {
    return switch (kind) {
        .mod => "模组",
        .resourcepack => "资源包",
        .shader => "光影",
    };
}

fn findLocalIcon(rows: []const mods_snapshot.Row, local_path: []const u8) ?[]const u8 {
    for (rows) |row| {
        if (std.ascii.eqlIgnoreCase(row.entry.path, local_path)) return row.entry.icon_png;
    }
    return null;
}

pub fn drawModal(
    state: *State,
    ctrl: *updater.Controller,
    instance: config.Instance,
    kind: local.Kind,
    snapshot: mods_snapshot.Snapshot,
    entries: []const local.Entry,
    icon_cache: ?*resource_icons.Manager,
    allow_mutations: bool,
) void {
    if (!state.open) return;

    const check = ctrl.checkSnapshot();
    const upgrade = ctrl.upgradeSnapshot();
    const check_matches = check.matches(instance.id, kind);
    const checking = check.phase == .working and check_matches;
    const upgrading = upgrade.phase == .working;

    if (checking or upgrading) {
        dvui.timer(dvui.parentGet().data().id.update("content-updates-poll"), 50_000);
    }

    if (check_matches and check.phase == .ready) {
        state.seedFromSnapshot(check);
    }

    const modal = components.modalWithClose(@src(), fmt("检查{s}更新", .{kindTitle(kind)}), 560, &state.open);
    defer modal.deinit();

    if (upgrading) {
        const msg = if (upgrade.current_item.len != 0)
            fmt("正在更新 ({d}/{d})：{s}", .{ upgrade.completed, upgrade.total, upgrade.current_item })
        else
            fmt("正在更新 ({d}/{d})…", .{ upgrade.completed, upgrade.total });
        components.text(@src(), msg, theme.colors.foreground);
        _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.detail_gap) });
        components.hint(@src(), "更新在后台安全执行，您可以点击「后台运行」继续使用其他页面。");
        _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.section_gap) });
        const footer = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = R.all(0), .margin = R.all(0), .background = false });
        defer footer.deinit();
        if (components.button(@src(), "后台运行", .{ .primary = true, .placement = .footer, .gravity_x = 1, .min_width = 124, .tag = "updates-background" })) {
            state.open = false;
        }
        return;
    }

    if (checking) {
        const msg = if (check.total > 0)
            fmt("正在检测更新 ({d}/{d})…", .{ check.checked, check.total })
        else
            "正在准备检测更新…";
        components.text(@src(), msg, theme.colors.foreground);
        _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.detail_gap) });
        components.hint(@src(), "正在对比已安装资源与 Modrinth / CurseForge 最新兼容版本。");
        _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.section_gap) });
        const footer = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = R.all(0), .margin = R.all(0), .background = false });
        defer footer.deinit();
        if (components.button(@src(), "关闭", .{ .placement = .footer, .gravity_x = 1, .min_width = 112, .tag = "updates-checking-close" })) {
            state.open = false;
        }
        return;
    }

    if (!check_matches or check.phase != .ready) {
        components.hint(@src(), fmt("点击下方按钮检测「{s}」中已安装的{s}更新。", .{ instance.name, kindTitle(kind) }));
        _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.section_gap) });
        const footer = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = R.all(0), .margin = R.all(0), .background = false });
        defer footer.deinit();
        if (components.button(@src(), "关闭", .{ .placement = .footer, .min_width = 112, .tag = "updates-idle-close" })) {
            state.open = false;
        }
        if (components.button(@src(), "开始检测", .{ .primary = true, .enabled = allow_mutations and !snapshot.busy, .placement = .footer, .gravity_x = 1, .min_width = 124, .tag = "updates-start-check" })) {
            ctrl.startCheck(instance, kind, entries) catch |err| {
                state.failure = err;
            };
        }
        return;
    }

    const updatable = check.updatableCount();
    const pack_managed = check.packManagedCount();
    const up_to_date = check.upToDateCount();

    if (updatable == 0) {
        const summary = if (check.total == 0)
            fmt("当前实例尚无已安装的{s}。", .{kindTitle(kind)})
        else if (up_to_date > 0)
            fmt("已检测 {d} 项，全部受管及可识别{s}均为最新版本。", .{ check.total, kindTitle(kind) })
        else
            fmt("已检测 {d} 项，未发现可更新的受管或 Modrinth {s}。", .{ check.total, kindTitle(kind) });
        components.text(@src(), summary, theme.colors.foreground);
        if (pack_managed > 0) {
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.detail_gap) });
            components.hint(@src(), fmt("另有 {d} 项由整合包统一管理，暂不单独升级。", .{pack_managed}));
        }
        _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.section_gap) });
        const footer = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = R.all(0), .margin = R.all(0), .background = false });
        defer footer.deinit();
        if (components.button(@src(), "重新检测", .{ .enabled = allow_mutations and !snapshot.busy, .placement = .footer, .min_width = 112, .tag = "updates-recheck-empty" })) {
            state.clearSelection();
            ctrl.startCheck(instance, kind, entries) catch |err| {
                state.failure = err;
            };
        }
        if (components.button(@src(), "关闭", .{ .primary = true, .placement = .footer, .gravity_x = 1, .min_width = 112, .tag = "updates-empty-close" })) {
            state.open = false;
        }
        return;
    }

    var selected_count: usize = 0;
    for (check.candidates) |c| {
        if (c.status == .update_available and c.latest_version != null and state.isSelected(c.local_path)) {
            selected_count += 1;
        }
    }

    // Header summary + bulk selection actions
    {
        const bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = .{ .h = theme.spacing.row_gap },
            .background = false,
        });
        defer bar.deinit();

        const summary = if (pack_managed > 0)
            fmt("发现 {d} 项可更新 · {d} 项由整合包管理", .{ updatable, pack_managed })
        else
            fmt("发现 {d} 项可更新（共检测 {d} 项）", .{ updatable, check.total });
        dvui.labelNoFmt(@src(), summary, .{ .ellipsize = true, .align_y = 0.5 }, .{
            .font = theme.captionFont(),
            .color_text = .{ .color = theme.colors.muted },
            .gravity_y = 0.5,
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = .{ .w = 8 },
            .background = false,
        });

        const all_selected = selected_count == updatable;
        if (compactAction(@src(), "updates-toggle-all", if (all_selected) "取消全选" else "全选", allow_mutations)) {
            for (check.candidates) |c| {
                if (c.status == .update_available and c.latest_version != null) {
                    state.setSelected(c.local_path, !all_selected);
                }
            }
        }
        if (compactAction(@src(), "updates-recheck", "重新检测", allow_mutations and !snapshot.busy)) {
            state.clearSelection();
            ctrl.startCheck(instance, kind, entries) catch |err| {
                state.failure = err;
            };
        }
    }

    // Scrollable list of updatable selection cards
    {
        const max_list_h: f32 = @min(340, @max(140, dvui.windowRect().h * 0.45));
        const list = components.scrollArea(@src(), .{ .horizontal = .none }, .{
            .expand = .horizontal,
            .max_size_content = .{ .w = 0, .h = max_list_h },
            .min_size_content = .{ .h = @min(max_list_h, @as(f32, @floatFromInt(updatable)) * 64) },
            .padding = .{ .w = 4 },
            .margin = .{ .h = theme.spacing.section_gap },
            .background = false,
            .tag = "updates-candidate-list",
        });
        defer list.deinit();

        var card_idx: usize = 0;
        for (check.candidates) |c| {
            if (c.status != .update_available) continue;
            const latest = c.latest_version orelse continue;
            card_idx += 1;
            const selected = state.isSelected(c.local_path);
            const icon_png = findLocalIcon(snapshot.rows, c.local_path);
            drawCandidateCard(state, c, latest, icon_png, icon_cache, selected, allow_mutations, card_idx);
        }
    }

    // Footer buttons
    {
        const footer = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer footer.deinit();

        if (components.button(@src(), "关闭", .{ .placement = .footer, .min_width = 112, .tag = "updates-close" })) {
            state.open = false;
        }
        const can_upgrade = allow_mutations and snapshot.can_mutate and !snapshot.recovery_required and selected_count > 0;
        const action_label = if (selected_count > 0)
            fmt("更新所选 ({d})", .{selected_count})
        else
            "更新所选";
        if (components.button(@src(), action_label, .{
            .primary = true,
            .enabled = can_upgrade,
            .placement = .footer,
            .gravity_x = 1,
            .min_width = 140,
            .tag = "updates-apply",
        })) {
            var targets: std.ArrayList(updater.UpgradeTarget) = .empty;
            defer targets.deinit(state.allocator);
            for (check.candidates) |c| {
                if (c.status != .update_available) continue;
                const latest = c.latest_version orelse continue;
                if (!state.isSelected(c.local_path)) continue;
                targets.append(state.allocator, .{
                    .name = c.name,
                    .kind = c.kind,
                    .local_path = c.local_path,
                    .logical_path = c.logical_path,
                    .enabled = c.enabled,
                    .managed = c.managed,
                    .standalone = c.standalone,
                    .latest_version = latest,
                }) catch break;
            }
            if (targets.items.len > 0) {
                ctrl.startUpgrade(instance, kind, targets.items) catch |err| {
                    state.failure = err;
                };
            }
        }
    }
}

fn drawCandidateCard(
    state: *State,
    c: updater.Candidate,
    latest: @import("../core/content_providers.zig").Version,
    icon_png: ?[]const u8,
    icon_cache: ?*resource_icons.Manager,
    selected: bool,
    interactive: bool,
    id_extra: usize,
) void {
    var card: dvui.ButtonWidget = undefined;
    card.init(@src(), .{ .draw_focus = false, .grayed = !interactive }, .{
        .id_extra = id_extra,
        .tag = fmt("update-item-{d}", .{id_extra}),
        .label = .{ .text = c.name },
        .expand = .horizontal,
        .max_size_content = .width(0),
        .padding = .{ .x = 12, .w = 12, .y = 9, .h = 9 },
        .margin = .{ .h = 6 },
        .border = R.all(1),
        .corners = .all(theme.controlRadius()),
        .background = true,
        .color_fill = .{ .color = if (selected) theme.colors.selected_surface else theme.colors.sidebar },
        .color_fill_hover = .{ .color = theme.colors.selected_surface },
        .color_fill_press = .{ .color = theme.colors.pressed_surface },
        .color_border = .{ .color = if (selected) theme.colors.accent else theme.colors.outline },
    });
    defer card.deinit();

    if (interactive) card.processEvents();
    theme.surface.buttonBackground(&card);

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
        const bitmap = if (icon_cache) |cache| if (icon_png) |png| (if (c.enabled) cache.local(png) else cache.localDisabled(png)) else null else null;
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

        const title_text = if (!c.enabled)
            fmt("{s} · 已禁用", .{c.name})
        else if (c.identified_via_hash)
            fmt("{s} · 哈希识别", .{c.name})
        else
            c.name;

        dvui.labelNoFmt(@src(), title_text, .{ .ellipsize = true }, .{
            .font = theme.bodyFont(),
            .color_text = .{ .color = theme.colors.foreground },
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = .{ .h = 2 },
            .background = false,
        });

        const current_ver = c.current_version orelse "当前版本";
        dvui.labelNoFmt(@src(), fmt("{s}  →  {s}", .{ current_ver, latest.name }), .{ .ellipsize = true }, .{
            .font = theme.captionFont(),
            .color_text = .{ .color = theme.colors.accent },
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
    }

    components.selectionCheck(@src(), .{
        .selected = selected,
        .enabled = interactive,
        .gravity_y = 0.5,
    });

    theme.drawCardOutline(card.data(), card.focused());
    if (interactive and card.clicked()) {
        state.setSelected(c.local_path, !selected);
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

/// Non-blocking status banner shown while or after upgrading resources.
pub fn drawUpgradeBanner(src: std.builtin.SourceLocation, controller: ?*updater.Controller, allow_mutations: bool) void {
    const ctrl = controller orelse return;
    const snap = ctrl.upgradeSnapshot();
    if (snap.phase == .idle or snap.dismissed) return;

    const card = components.bentoPanel(src, .{
        .tag = "content-batch-upgrade-banner",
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
            fmt("正在更新「{s}」的{s} ({d}/{d})：{s}", .{ snap.instance_name, kindTitle(snap.kind), snap.completed, snap.total, snap.current_item })
        else
            fmt("正在更新「{s}」的{s} ({d}/{d})…", .{ snap.instance_name, kindTitle(snap.kind), snap.completed, snap.total }),
        .complete => if (snap.failed > 0)
            fmt("「{s}」{s}更新完成：成功 {d} 项，失败 {d} 项", .{ snap.instance_name, kindTitle(snap.kind), snap.succeeded, snap.failed })
        else
            fmt("已成功更新「{s}」的 {d} 项{s}", .{ snap.instance_name, snap.succeeded, kindTitle(snap.kind) }),
        .canceled => fmt("已取消「{s}」的{s}更新（已完成 {d}/{d}）", .{ snap.instance_name, kindTitle(snap.kind), snap.succeeded, snap.total }),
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
        if (compactAction(@src(), "upgrade-banner-cancel", "取消", allow_mutations)) {
            ctrl.cancelAll();
        }
    } else {
        if (compactAction(@src(), "upgrade-banner-dismiss", "关闭", true)) {
            ctrl.dismissUpgrade();
        }
    }
}
