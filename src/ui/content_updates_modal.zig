//! Modal dialog for batch checking and
//! transactionally upgrading installed mods, resource packs, and shaders.
const std = @import("std");
const dvui = @import("dvui");
const config = @import("../core/config.zig");
const local = @import("../core/local_content.zig");
const updater = @import("../application/content_updater.zig");
const mods_snapshot = @import("../application/mods_snapshot.zig");
const components = @import("components.zig");
const i18n = @import("i18n.zig");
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
        h.update(&.{ @backingInt(snap.kind), @backingInt(snap.phase) });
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
        .mod => i18n.t().updates.kind_mod,
        .resourcepack => i18n.t().updates.kind_resourcepack,
        .shader => i18n.t().updates.kind_shader,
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

    const modal_height: f32 = if (upgrading or checking) components.task_modal.compact_height else 560;
    const modal = components.modalWithClose(@src(), i18n.fmt(i18n.t().updates.modal_title_fmt, .{ .kind = kindTitle(kind) }), modal_height, &state.open);
    defer modal.deinit();

    if (upgrading) {
        {
            const footer = components.task_modal.beginFooter(@src(), 1);
            defer footer.deinit();
            if (footer.action(@src(), 0, i18n.t().updates.run_in_background, .{ .primary = true, .tag = "updates-background" })) {
                state.open = false;
            }
        }
        const msg = if (upgrade.current_item.len != 0)
            i18n.fmt(i18n.t().updates.updating_item_fmt, .{ .completed = upgrade.completed, .total = upgrade.total, .item = upgrade.current_item })
        else
            i18n.fmt(i18n.t().updates.updating_progress_fmt, .{ .completed = upgrade.completed, .total = upgrade.total });
        const pct: f32 = if (upgrade.total > 0)
            @as(f32, @floatFromInt(@min(upgrade.completed, upgrade.total))) / @as(f32, @floatFromInt(upgrade.total))
        else
            0.0;
        const summary = components.task_modal.beginSummary(@src(), .{
            .stage = msg,
            .right_metric = if (upgrade.total > 0) components.fmt("{d} / {d}", .{ upgrade.completed, upgrade.total }) else null,
            .progress = pct,
            .gap_after = 0,
        });
        defer summary.deinit();
        components.task_modal.summaryNote(@src(), null, i18n.t().updates.updating_bg_hint, theme.colors.muted);
        return;
    }

    if (checking) {
        {
            const footer = components.task_modal.beginFooter(@src(), 1);
            defer footer.deinit();
            if (footer.action(@src(), 0, i18n.t().common.close, .{ .tag = "updates-checking-close" })) {
                state.open = false;
            }
        }
        const msg = if (check.total > 0)
            i18n.fmt(i18n.t().updates.checking_progress_fmt, .{ .checked = check.checked, .total = check.total })
        else
            i18n.t().updates.preparing_check;
        const pct: f32 = if (check.total > 0)
            @as(f32, @floatFromInt(@min(check.checked, check.total))) / @as(f32, @floatFromInt(check.total))
        else
            0.0;
        const summary = components.task_modal.beginSummary(@src(), .{
            .stage = msg,
            .right_metric = if (check.total > 0) components.fmt("{d} / {d}", .{ check.checked, check.total }) else null,
            .progress = pct,
            .gap_after = 0,
        });
        defer summary.deinit();
        components.task_modal.summaryNote(@src(), null, i18n.t().updates.checking_hint, theme.colors.muted);
        return;
    }

    if (!check_matches or check.phase != .ready) {
        {
            const footer = components.modalActions(@src(), 2);
            defer footer.deinit();
            if (footer.action(@src(), 0, i18n.t().common.close, .{ .tag = "updates-idle-close" })) {
                state.open = false;
            }
            if (footer.action(@src(), 1, i18n.t().updates.start_check, .{ .primary = true, .enabled = allow_mutations and !snapshot.busy, .tag = "updates-start-check" })) {
                ctrl.startCheck(instance, kind, entries) catch |err| {
                    state.failure = err;
                };
            }
        }
        const info = components.modalSection(@src(), .{ .gap_after = 0 });
        defer info.deinit();
        components.hint(@src(), i18n.fmt(i18n.t().updates.idle_hint_fmt, .{ .instance = instance.name, .kind = kindTitle(kind) }));
        return;
    }

    const updatable = check.updatableCount();
    const pack_managed = check.packManagedCount();
    const up_to_date = check.upToDateCount();

    if (updatable == 0) {
        {
            const footer = components.modalActions(@src(), 2);
            defer footer.deinit();
            if (footer.action(@src(), 0, i18n.t().updates.recheck, .{ .enabled = allow_mutations and !snapshot.busy, .tag = "updates-recheck-empty" })) {
                state.clearSelection();
                ctrl.startCheck(instance, kind, entries) catch |err| {
                    state.failure = err;
                };
            }
            if (footer.action(@src(), 1, i18n.t().common.close, .{ .primary = true, .tag = "updates-empty-close" })) {
                state.open = false;
            }
        }
        const summary = if (check.total == 0)
            i18n.fmt(i18n.t().updates.empty_installed_fmt, .{ .kind = kindTitle(kind) })
        else if (up_to_date > 0)
            i18n.fmt(i18n.t().updates.all_up_to_date_fmt, .{ .total = check.total, .kind = kindTitle(kind) })
        else
            i18n.fmt(i18n.t().updates.no_updatable_fmt, .{ .total = check.total, .kind = kindTitle(kind) });
        const info = components.modalSection(@src(), .{ .gap_after = 0 });
        defer info.deinit();
        components.text(@src(), summary, theme.colors.foreground);
        if (pack_managed > 0) {
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.detail_gap) });
            components.hint(@src(), i18n.fmt(i18n.t().updates.pack_managed_hint_fmt, .{ .count = pack_managed }));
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
            i18n.fmt(i18n.t().updates.found_with_pack_fmt, .{ .updatable = updatable, .pack_managed = pack_managed })
        else
            i18n.fmt(i18n.t().updates.found_total_fmt, .{ .updatable = updatable, .total = check.total });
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
        if (compactAction(@src(), "updates-toggle-all", if (all_selected) i18n.t().updates.deselect_all else i18n.t().updates.select_all, allow_mutations)) {
            for (check.candidates) |c| {
                if (c.status == .update_available and c.latest_version != null) {
                    state.setSelected(c.local_path, !all_selected);
                }
            }
        }
        if (compactAction(@src(), "updates-recheck", i18n.t().updates.recheck, allow_mutations and !snapshot.busy)) {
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

        if (components.button(@src(), i18n.t().common.close, .{ .placement = .footer, .min_width = 112, .tag = "updates-close" })) {
            state.open = false;
        }
        const can_upgrade = allow_mutations and snapshot.can_mutate and !snapshot.recovery_required and selected_count > 0;
        const action_label = if (selected_count > 0)
            i18n.fmt(i18n.t().updates.update_selected_count_fmt, .{ .count = selected_count })
        else
            i18n.t().updates.update_selected;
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
        .color_border = .{ .color = dvui.Color.transparent },
    });
    defer card.deinit();

    if (interactive) card.processEvents();
    theme.surface.buttonFill(&card);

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
            i18n.fmt(i18n.t().updates.item_disabled_fmt, .{ .name = c.name })
        else if (c.identified_via_hash)
            i18n.fmt(i18n.t().updates.item_hash_matched_fmt, .{ .name = c.name })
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

        const current_ver = c.current_version orelse i18n.t().updates.current_version;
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

    theme.drawCardOutline(card.data(), selected or card.focused());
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
