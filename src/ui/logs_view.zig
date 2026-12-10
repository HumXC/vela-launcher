const std = @import("std");
const dvui = @import("dvui");
const logs = @import("../core/logs.zig");
const game_launch = @import("../application/game_launch.zig");
const theme = @import("theme.zig");
const components = @import("components.zig");
const toast = @import("toast.zig");
const i18n = @import("i18n.zig");
const R = dvui.Rect;
const row_height = theme.style.feedback.log_row_height;
const clipboard_limit = 1024 * 1024;
const marker_limit = 128;

const FilterPreset = enum { all, warnings_and_errors, errors_only };

const Filters = struct {
    sources: [2]bool = .{ true, true },
    severities: [6]bool = .{ true, true, true, true, true, true },

    fn accepts(self: Filters, line: anytype) bool {
        return self.sources[@backingInt(line.source)] and self.severities[@backingInt(line.severity)];
    }

    fn applyPreset(self: *Filters, preset: FilterPreset) void {
        self.sources = .{ true, true };
        self.severities = switch (preset) {
            .all => .{ true, true, true, true, true, true },
            .warnings_and_errors => .{ false, false, false, true, true, true },
            .errors_only => .{ false, false, false, false, true, true },
        };
    }

    fn matchesPreset(self: Filters, preset: FilterPreset) bool {
        if (!self.sources[0] or !self.sources[1]) return false;
        const expected: [6]bool = switch (preset) {
            .all => .{ true, true, true, true, true, true },
            .warnings_and_errors => .{ false, false, false, true, true, true },
            .errors_only => .{ false, false, false, false, true, true },
        };
        return std.mem.eql(bool, &self.severities, &expected);
    }

    fn isFiltered(self: Filters) bool {
        return !self.matchesPreset(.all);
    }

    fn enableErrors(self: *Filters) void {
        self.sources = .{ true, true };
        self.severities[@backingInt(logs.Severity.@"error")] = true;
        self.severities[@backingInt(logs.Severity.fatal)] = true;
    }
};

/// Initialize with .{}. Drawing borrows only until each call returns; finish must
/// run after the application's outer Root closes, even when this view is hidden.
pub const View = struct {
    filters: Filters = .{},
    query: [256]u8 = @splat(0),
    cursor: ?logs.Cursor = null,
    selected: ?u64 = null,
    jump: ?u64 = null,
    anchor: ?u64 = null,
    anchor_fraction: f32 = 0,
    follow_tail: bool = true,
    scroll: dvui.ScrollInfo = .{ .vertical = .given, .horizontal = .given },
    attempt: ?u64 = null,
    pending_clear: bool = false,
    pending_stop: bool = false,
    pending_attempt: u64 = 0,
    search_status: enum { none, found, no_match, boundary } = .none,
    copy_status: enum { none, copied, limited } = .none,
    context_line: ?u64 = null,
    context_pos: dvui.Point.Natural = .{},
    context_menu_rect: ?dvui.Rect.Physical = null,

    pub fn finish(self: *View, controller: *game_launch.Controller) void {
        const same_attempt = self.pending_attempt == controller.snapshot().attempt_id;
        if (same_attempt and self.pending_stop) controller.stop();
        if (same_attempt and self.pending_clear) {
            controller.clearLogs();
            self.resetNavigation();
        }
        self.pending_clear = false;
        self.pending_stop = false;
    }

    fn resetNavigation(self: *View) void {
        self.cursor = null;
        self.selected = null;
        self.jump = null;
        self.anchor = null;
        self.anchor_fraction = 0;
        self.scroll.viewport.x = 0;
        self.scroll.viewport.y = 0;
        self.scroll.velocity = .{};
        self.search_status = .none;
        self.copy_status = .none;
        self.closeContextMenu();
    }

    fn closeContextMenu(self: *View) void {
        self.context_line = null;
        self.context_menu_rect = null;
    }

    // Both entry points synchronize before using selection or search state.
    fn synchronize(self: *View, controller: *game_launch.Controller) void {
        const snapshot = controller.snapshot();
        if (self.attempt == null or self.attempt.? != snapshot.attempt_id) {
            self.resetNavigation();
            self.follow_tail = true;
            self.attempt = snapshot.attempt_id;
        }
        const buffer = controller.logBuffer();
        if (self.selected) |id| if (buffer.get(id) == null) {
            self.selected = null;
        };
        if (self.context_line) |id| if (buffer.get(id) == null) {
            self.closeContextMenu();
        };
        if (self.cursor) |cursor| if (buffer.get(cursor.id) == null) {
            self.cursor = null;
            self.search_status = .none;
        };
    }

    /// Reserve navigation before the expanding sidebar.
    pub fn drawNavigationFooter(_: *View, _: *game_launch.Controller) bool {
        return components.sidebarFooter(@src(), i18n.t().nav.back_home, true);
    }

    /// Draw inside the parent's utility menu, before draw renders the viewport.
    pub fn drawSidebar(self: *View, controller: *game_launch.Controller) !void {
        self.synchronize(controller);
        const buffer = controller.logBuffer();
        // Keep controls reachable in short windows; the parent's footer stays outside.
        const area = components.scrollBody(@src());
        defer area.deinit();
        const controls = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .padding = R.all(0), .margin = R.all(0) });
        defer controls.deinit();

        const sessions = controller.sessionsList();
        if (sessions.len > 1) {
            components.section(@src(), i18n.t().logs.sessions_section);
            const current_attempt = controller.snapshot().attempt_id;
            var s_idx = sessions.len;
            while (s_idx > 0) {
                s_idx -= 1;
                const session = sessions[s_idx];
                const label = components.fmt("{s} · {s}", .{ session.instance_name, phaseLabel(session.phase) });
                if (components.sidebarItem(@src(), components.fmt("logs-session-{d}", .{session.attempt_id}), label, .{
                    .icon = dvui.entypo.list,
                    .selected = session.attempt_id == current_attempt,
                })) {
                    controller.selectSession(session.attempt_id);
                }
            }
        }

        components.section(@src(), i18n.t().logs.quick_filters);
        var changed = false;
        const total_count = buffer.lineCount();
        const error_count = buffer.severityCount(.@"error") + buffer.severityCount(.fatal);
        const warn_and_error_count = buffer.severityCount(.warn) + error_count;
        const tr = i18n.t().logs;
        const presets = .{
            .{ FilterPreset.all, "logs-preset-all", tr.preset_all, total_count, dvui.entypo.list },
            .{ FilterPreset.warnings_and_errors, "logs-preset-warn", tr.preset_warn_error, warn_and_error_count, dvui.entypo.info_with_circle },
            .{ FilterPreset.errors_only, "logs-preset-error", tr.preset_error_only, error_count, dvui.entypo.cross },
        };
        inline for (presets) |preset| {
            const label = if (preset[3] > 0) components.fmt("{s} ({d})", .{ preset[2], preset[3] }) else preset[2];
            if (components.sidebarItem(@src(), preset[1], label, .{
                .icon = preset[4],
                .selected = self.filters.matchesPreset(preset[0]),
            })) {
                self.filters.applyPreset(preset[0]);
                changed = true;
            }
        }

        if (self.filterBar(buffer)) changed = true;

        components.section(@src(), i18n.t().logs.display_section);
        _ = components.checkboxStyled(@src(), &self.follow_tail, i18n.t().logs.auto_follow, .{ .tag = "logs-filter-follow", .compact = true });

        if (changed) {
            self.anchor = null;
            self.cursor = null;
            self.search_status = .none;
            if (!self.follow_tail) self.scroll.viewport.y = 0;
        }
    }

    pub fn draw(self: *View, controller: *game_launch.Controller) !void {
        self.synchronize(controller);
        const buffer = controller.logBuffer();
        const arena = dvui.currentWindow().arena();
        const column = dvui.box(@src(), .{ .dir = .vertical }, .{ .tag = "logs-layout", .expand = .both, .padding = R.all(0), .margin = R.all(0) });
        defer column.deinit();
        const lines = buffer.lines();
        const storage = try arena.alloc(usize, lines.len);
        var count: usize = 0;
        var max_bytes: usize = 0;
        for (lines, 0..) |line, i| {
            if (!self.filters.accepts(line)) continue;
            storage[count] = i;
            count += 1;
            max_bytes = @max(max_bytes, line.text.len);
        }
        const indices = storage[0..count];
        // Dismiss an open context menu on outside click or Escape before drawing rows.
        if (self.context_line != null) {
            for (dvui.events()) |event| {
                if (event.evt == .key and event.evt.key.action == .down and event.evt.key.code == .escape) {
                    self.closeContextMenu();
                    break;
                }
                if (event.evt == .mouse and event.evt.mouse.action == .press) {
                    const inside = if (self.context_menu_rect) |rect| rect.contains(event.evt.mouse.p) else false;
                    if (!inside) {
                        self.closeContextMenu();
                        break;
                    }
                }
            }
        }
        // Reserve the footer before any header/search content can consume space.
        // Clipboard requests run after rows handle this frame's selection events.
        const copy = blk: {
            const footer = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .gravity_y = 1, .padding = R.all(0), .margin = .{ .y = theme.spacing.row_gap }, .background = false });
            defer footer.deinit();
            const actions = self.outputBar(controller, count);
            // Diagnostics can grow after exit or copy; keep their own bounded
            // scroll area so the output targets and log viewport stay reachable.
            const diagnostics_height = @min(theme.sizing.control_height, @max(2 * theme.spacing.panel_compact_padding, theme.monoFont().lineHeight() + theme.spacing.row_gap));
            const status_area = components.scrollArea(@src(), .{ .horizontal = .none, .vertical_bar = .auto }, .{ .tag = "logs-status", .expand = .horizontal, .min_size_content = .{ .h = diagnostics_height }, .max_size_content = .height(diagnostics_height), .padding = R.all(0), .margin = R.all(0), .background = false });
            {
                defer status_area.deinit();
                try self.status(controller, count);
            }
            break :blk actions;
        };
        self.header(controller, indices);
        self.searchBar(buffer);
        if (copy.latest) {
            // Footer input wins over navigation from edits in this frame.
            self.jump = null;
            self.follow_tail = true;
            self.scroll.velocity = .{};
        }
        self.scroll.virtual_size = .{
            .h = @as(f32, @floatFromInt(count)) * row_height,
            .w = @max(self.scroll.viewport.w, 122 + @as(f32, @floatFromInt(max_bytes)) * theme.monoFont().textSize("M").w),
        };
        if (!self.follow_tail) {
            if (self.anchor) |id| {
                if (rowForId(lines, indices, id)) |row| self.scroll.viewport.y = @as(f32, @floatFromInt(row)) * row_height + self.anchor_fraction;
            }
        }
        if (self.jump) |id| {
            if (rowForId(lines, indices, id)) |row| {
                self.scroll.viewport.y = @max(0, @as(f32, @floatFromInt(row)) * row_height - self.scroll.viewport.h * 0.35);
                self.scroll.viewport.x = 0;
                self.scroll.velocity = .{};
                self.follow_tail = false;
            }
            self.jump = null;
        }
        if (self.follow_tail) self.scroll.viewport.y = self.scroll.scrollMax(.vertical);
        self.scroll.viewport.y = std.math.clamp(self.scroll.viewport.y, 0, self.scroll.scrollMax(.vertical));
        const body = dvui.box(@src(), .{ .dir = .horizontal }, .{ .tag = "logs-body", .expand = .both, .padding = R.all(0), .margin = R.all(0) });
        {
            defer body.deinit();
            // A fixed-size rail bounds marker widgets even when every line is an error.
            const rail = dvui.box(@src(), .{}, .{ .expand = .vertical, .gravity_x = 1, .min_size_content = .{ .w = theme.spacing.list_row_padding }, .max_size_content = .width(theme.spacing.list_row_padding), .padding = R.all(0), .margin = R.all(0) });
            {
                defer rail.deinit();
                try self.errorRail(buffer, indices, rail.data().contentRect().h);
            }
            // Paint the material before ScrollArea initializes its scrollbars.
            const viewport = theme.panel(@src(), .{}, .{
                .tag = "logs-surface",
                .expand = .both,
                .background = true,
                .color_fill = .{ .color = theme.panelColor(theme.colors.background) },
                .border = R.all(1),
                .color_border = .{ .color = theme.colors.outline },
                .padding = R.all(0),
                .margin = R.all(0),
                .corners = .all(theme.cardRadius()),
            });
            defer viewport.deinit();
            const before = self.scroll.viewport.y;
            var user_scroll: dvui.Point = .{};
            const area = components.scrollAreaWithGutter(@src(), .{ .scroll_info = &self.scroll, .vertical_bar = .show, .horizontal_bar = .auto, .user_scroll = &user_scroll }, .{ .tag = "logs-viewport", .expand = .both, .background = false, .color_fill = .{ .color = theme.panelColor(theme.colors.background) }, .padding = R.all(0), .margin = R.all(0), .corners = .all(theme.cardRadius()) }, theme.spacing.list_row_padding);
            // Scrollbars process input during area initialization, before the
            // container starts tracking user_scroll. Capture that movement now;
            // deinit also clamps after viewport growth, which is not user input.
            const moved_up_by_input = self.scroll.viewport.y < before - 0.5;
            {
                defer {
                    area.deinit();
                    if (!copy.latest and (user_scroll.y < -0.1 or moved_up_by_input)) self.follow_tail = false;
                    if (self.follow_tail) self.scroll.viewport.y = self.scroll.scrollMax(.vertical);
                    const top = visibleRows(indices.len, self.scroll.viewport.y, 0).first;
                    if (top < indices.len) {
                        self.anchor = lines[indices[top]].id;
                        self.anchor_fraction = @max(0, self.scroll.viewport.y) - @as(f32, @floatFromInt(top)) * row_height;
                    } else self.anchor = null;
                }
                const visible = visibleRows(count, self.scroll.viewport.y, self.scroll.viewport.h);
                for (indices[visible.first..visible.end], visible.first..) |index, row| self.drawLine(lines[index], row);
                if (count == 0) dvui.labelNoFmt(@src(), if (lines.len == 0) i18n.t().logs.empty_no_output else i18n.t().logs.empty_filtered, .{}, .{ .padding = R.all(theme.spacing.panel_compact_padding), .color_text = .{ .color = theme.colors.muted } });
            }
        }
        if (copy.selected) self.copySelected(buffer);
        if (copy.visible) self.copyLines(buffer.lines(), self.filters.isFiltered());
        self.drawContextMenu(buffer, indices);
    }

    fn header(self: *View, controller: *game_launch.Controller, indices: []const usize) void {
        const buffer = controller.logBuffer();
        const snap = controller.snapshot();
        const error_count = buffer.errorIds().len;
        const column = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = .{ .h = theme.spacing.row_gap }, .background = false });
        defer column.deinit();

        {
            const title_row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = .{ .h = theme.spacing.detail_gap }, .background = false });
            defer title_row.deinit();

            if (error_count > 0) {
                const error_label = i18n.fmt(i18n.t().logs.locate_errors_fmt, .{ .count = error_count });
                const font = theme.captionFont();
                var jump_btn: dvui.ButtonWidget = undefined;
                jump_btn.init(@src(), .{ .draw_focus = true }, .{
                    .tag = "logs-jump-error",
                    .label = .{ .text = i18n.t().logs.jump_next_error_tip },
                    .font = font,
                    .gravity_x = 1,
                    .gravity_y = 0.5,
                    .padding = .{ .x = 10, .w = 10, .y = 4, .h = 4 },
                    .margin = .{ .x = theme.spacing.row_gap },
                    .border = R.all(1),
                    .corners = .all(theme.controlRadius()),
                    .background = true,
                    .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
                    .color_fill_hover = .{ .color = theme.colors.selected_surface },
                    .color_fill_press = .{ .color = theme.colors.pressed_surface },
                    .color_border = .{ .color = theme.colors.outline },
                });
                jump_btn.processEvents();
                theme.buttonBackground(&jump_btn, .{ .material = true });
                dvui.labelNoFmt(@src(), error_label, .{ .align_x = 0.5, .align_y = 0.5 }, .{
                    .font = font,
                    .color_text = .{ .color = theme.colors.danger },
                    .background = false,
                    .padding = R.all(0),
                    .margin = R.all(0),
                });
                const jump_id = jump_btn.data().id;
                const jump_rect = jump_btn.data().borderRectScale().r;
                const jump_clicked = jump_btn.clicked();
                jump_btn.deinit();
                components.tooltip(@src(), jump_id, jump_rect, i18n.t().logs.jump_next_error_tip);
                if (jump_clicked) {
                    self.jumpToNextError(buffer, indices);
                }
            }

            dvui.labelNoFmt(@src(), i18n.t().logs.title, .{ .ellipsize = true, .align_y = 0.5 }, .{
                .font = theme.titleFont(),
                .expand = .horizontal,
                .max_size_content = .width(0),
                .gravity_y = 0.5,
                .background = false,
                .padding = R.all(0),
                .margin = R.all(0),
            });
        }

        const phase_text = phaseLabel(snap.phase);
        const follow_text = if (self.follow_tail) i18n.t().logs.following else i18n.t().logs.scroll_paused;
        const subtitle = if (snap.exit_code) |code|
            if (snap.version_id) |ver|
                i18n.fmt(i18n.t().logs.subtitle_exit_ver_fmt, .{ .phase = phase_text, .code = code, .ver = ver, .follow = follow_text })
            else
                i18n.fmt(i18n.t().logs.subtitle_exit_fmt, .{ .phase = phase_text, .code = code, .follow = follow_text })
        else if (snap.version_id) |ver|
            components.fmt("{s} · {s} · {s}", .{ phase_text, ver, follow_text })
        else
            components.fmt("{s} · {s}", .{ phase_text, follow_text });

        const subtitle_color = if (snap.phase == .failed or (snap.exit_code != null and snap.exit_code.? != 0))
            theme.colors.danger
        else if (snap.phase == .preparing or snap.phase == .running)
            theme.colors.accent
        else
            theme.colors.muted;

        dvui.labelNoFmt(@src(), subtitle, .{ .ellipsize = true, .align_y = 0.5 }, .{
            .font = theme.captionFont(),
            .expand = .horizontal,
            .max_size_content = .width(0),
            .color_text = .{ .color = subtitle_color },
            .background = false,
            .padding = R.all(0),
            .margin = R.all(0),
        });
    }

    fn filterBar(self: *View, buffer: *const logs.Buffer) bool {
        var changed = false;
        const tr = i18n.t().logs;
        components.section(@src(), tr.severity_section);
        const severities = .{
            .{ tr.sev_trace, "logs-filter-trace", logs.Severity.trace },
            .{ tr.sev_debug, "logs-filter-debug", logs.Severity.debug },
            .{ tr.sev_info, "logs-filter-info", logs.Severity.info },
            .{ tr.sev_warn, "logs-filter-warning", logs.Severity.warn },
            .{ tr.sev_error, "logs-filter-error", logs.Severity.@"error" },
            .{ tr.sev_fatal, "logs-filter-fatal", logs.Severity.fatal },
        };
        inline for (severities, 0..) |item, i| {
            const sev_count = buffer.severityCount(item[2]);
            const label = if (sev_count > 0) components.fmt("{s} ({d})", .{ item[0], sev_count }) else item[0];
            changed = components.checkboxStyled(@src(), &self.filters.severities[i], label, .{
                .tag = item[1],
                .id_extra = i,
                .label_color = severityColor(item[2]),
                .compact = true,
            }) or changed;
        }
        components.section(@src(), tr.stream_section);
        inline for (.{ tr.stream_stdout, tr.stream_stderr }, .{ "logs-filter-stdout", "logs-filter-stderr" }, 0..) |name, tag, i| {
            changed = components.checkboxStyled(@src(), &self.filters.sources[i], name, .{ .tag = tag, .id_extra = i, .compact = true }) or changed;
        }
        return changed;
    }

    fn searchBar(self: *View, buffer: *const logs.Buffer) void {
        const has_query = std.mem.sliceTo(&self.query, 0).len != 0;
        {
            const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .tag = "logs-search-toolbar",
                .expand = .horizontal,
                .max_size_content = .width(0),
                .min_size_content = .{ .h = theme.sizing.control_height },
                .padding = R.all(0),
                .margin = .{ .h = if (has_query and self.search_status != .none) theme.spacing.detail_gap else theme.spacing.row_gap },
                .background = false,
            });
            defer row.deinit();
            // Pack navigation first at the right edge so the query keeps the rest
            // of the width even on the first DVUI layout frame.
            const button_count: f32 = if (has_query) 3 else 2;
            const navigation = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .gravity_x = 1,
                .gravity_y = 0,
                .min_size_content = .{ .w = button_count * (theme.sizing.icon_button + theme.sizing.sidebar_action_gap), .h = theme.sizing.icon_button },
                .padding = R.all(0),
                .margin = .{ .x = theme.sizing.sidebar_action_gap },
                .background = false,
            });
            const clear_clicked = if (has_query) components.iconButton(@src(), i18n.t().logs.clear_search, dvui.entypo.cross, .{ .standalone = true, .tag = "logs-search-clear", .enabled = true }) else false;
            const previous = components.iconButton(@src(), i18n.t().logs.prev_match, dvui.entypo.chevron_up, .{ .standalone = true, .tag = "logs-search-prev", .enabled = has_query });
            const next = components.iconButton(@src(), i18n.t().logs.next_match, dvui.entypo.chevron_down, .{ .standalone = true, .tag = "logs-search-next", .enabled = has_query });
            navigation.deinit();

            var input: dvui.TextEntryWidget = undefined;
            input.init(@src(), .{ .text = .{ .buffer = &self.query } }, components.entryOptions(i18n.t().logs.search_label, .{ .tag = "logs-search-entry", .gap_after = 0, .standalone = true }));
            input.processEvents();
            theme.drawEntry(&input, true);
            const placeholder = components.EntryPlaceholder.capture(&input, false);
            const changed = input.text_changed;
            const submitted = input.enter_pressed;
            theme.deinitEntry(&input);
            placeholder.draw(@src(), i18n.t().logs.search_placeholder);

            if (clear_clicked) {
                self.query = @splat(0);
                self.cursor = null;
                self.jump = null;
                self.search_status = .none;
                return;
            }
            const empty = std.mem.sliceTo(&self.query, 0).len == 0;
            if (changed) {
                self.cursor = null;
                self.jump = null;
                self.search_status = .none;
                if (!empty) self.search(buffer, .forward);
            } else if (!empty and submitted) {
                self.search(buffer, .forward);
            }
            if (!empty and previous) self.search(buffer, .backward);
            if (!empty and next) self.search(buffer, .forward);
        }
        if (std.mem.sliceTo(&self.query, 0).len != 0 and self.search_status != .none) {
            const message: []const u8 = switch (self.search_status) {
                .none => "",
                .found => i18n.t().logs.search_found,
                .no_match => i18n.t().logs.search_no_match,
                .boundary => i18n.t().logs.search_boundary,
            };
            const color = switch (self.search_status) {
                .found => theme.colors.accent,
                .no_match => theme.colors.warning,
                .none, .boundary => theme.colors.muted,
            };
            statusText(@src(), message, color, .{ .h = theme.spacing.row_gap }, 0);
        }
    }

    fn outputBar(self: *View, controller: *game_launch.Controller, visible_count: usize) struct { selected: bool, visible: bool, latest: bool } {
        const buffer = controller.logBuffer();
        const snap = controller.snapshot();
        const row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .tag = "logs-output-toolbar", .expand = .horizontal, .max_size_content = .width(0), .min_size_content = .{ .h = theme.sizing.icon_button }, .padding = R.all(0), .margin = R.all(0), .background = false });
        defer row.deinit();
        // Keep all five targets at the standard size; only gaps contract in a
        // narrow main panel. Explicit rects avoid a trailing margin clipping stop.
        const side = theme.sizing.icon_button;
        const gap = std.math.clamp((row.data().contentRect().w - 5 * side) / 4, 0, theme.spacing.row_gap);
        const step = side + gap;
        const latest = components.iconButton(@src(), if (self.follow_tail) i18n.t().logs.following_latest else i18n.t().logs.jump_latest, dvui.entypo.chevron_down, .{
            .standalone = true,
            .selected = self.follow_tail,
            .tag = "logs-jump-latest",
            .enabled = buffer.lineCount() != 0,
            .rect = .{ .x = 0, .y = 0, .w = side, .h = side },
        });
        if (latest) {
            self.jump = null;
            self.anchor = null;
            self.anchor_fraction = 0;
            self.follow_tail = true;
            self.scroll.velocity = .{};
        }
        const selected = components.iconButton(@src(), i18n.t().logs.copy_selected, dvui.entypo.copy, .{
            .standalone = true,
            .tag = "logs-copy-line",
            .enabled = self.selected != null,
            .rect = .{ .x = step, .y = 0, .w = side, .h = side },
        });
        const copy_all_label = if (self.filters.isFiltered()) i18n.t().logs.copy_filtered else i18n.t().logs.copy_all;
        const visible = components.iconButton(@src(), copy_all_label, dvui.entypo.documents, .{
            .standalone = true,
            .tag = "logs-copy-output",
            .enabled = visible_count != 0,
            .rect = .{ .x = 2 * step, .y = 0, .w = side, .h = side },
        });
        if (components.iconButton(@src(), i18n.t().logs.clear_logs, dvui.entypo.trash, .{
            .standalone = true,
            .tag = "logs-clear-output",
            .enabled = buffer.lineCount() != 0,
            .rect = .{ .x = 3 * step, .y = 0, .w = side, .h = side },
        })) {
            self.pending_clear = true;
            self.pending_attempt = snap.attempt_id;
        }
        const can_stop = snap.phase == .preparing or snap.phase == .running;
        if (components.iconButton(@src(), i18n.t().logs.stop_game, dvui.entypo.controller_stop, .{
            .standalone = true,
            .destructive = can_stop,
            .tag = "logs-stop-game",
            .enabled = can_stop,
            .rect = .{ .x = 4 * step, .y = 0, .w = side, .h = side },
        })) {
            self.pending_stop = true;
            self.pending_attempt = snap.attempt_id;
        }
        return .{ .selected = selected, .visible = visible, .latest = latest };
    }

    fn jumpToNextError(self: *View, buffer: *const logs.Buffer, indices: []const usize) void {
        const error_ids = buffer.errorIds();
        if (error_ids.len == 0) return;
        const lines = buffer.lines();
        if (nextVisibleErrorId(error_ids, self.selected, lines, indices)) |target| {
            self.selected = target;
            self.jump = target;
            self.follow_tail = false;
            return;
        }
        // Errors exist but are hidden by current filters; reveal them and jump.
        self.filters.enableErrors();
        if (nextErrorId(error_ids, self.selected)) |target| {
            self.selected = target;
            self.jump = target;
            self.follow_tail = false;
        }
    }

    fn search(self: *View, buffer: *const logs.Buffer, direction: logs.Direction) void {
        const query = std.mem.sliceTo(&self.query, 0);
        var start: ?logs.Cursor = null;
        if (self.cursor) |cursor| {
            start = nextCursor(cursor, direction == .forward);
            if (start == null) {
                self.search_status = .boundary;
                return;
            }
        }
        while (buffer.find(query, start, direction)) |hit| {
            const line = buffer.get(hit.id) orelse break;
            if (self.filters.accepts(line.*)) {
                self.cursor = hit;
                self.selected = hit.id;
                self.jump = hit.id;
                self.follow_tail = false;
                self.search_status = .found;
                return;
            }
            // Skip hidden lines as a whole, not one match at a time.
            start = if (direction == .forward)
                .{ .id = hit.id, .byte_offset = std.math.maxInt(usize) }
            else if (hit.id > 0) .{ .id = hit.id - 1, .byte_offset = std.math.maxInt(usize) } else null;
            if (start == null) break;
        }
        self.search_status = if (self.cursor == null) .no_match else .boundary;
    }

    fn drawLine(self: *View, line: logs.Line, row: usize) void {
        var button: dvui.ButtonWidget = undefined;
        const selected = self.selected != null and self.selected.? == line.id;
        const matched = self.cursor != null and self.cursor.?.id == line.id;
        button.init(@src(), .{ .draw_focus = false }, .{
            .id_extra = @intCast(line.id),
            .rect = .{ .x = 0, .y = @as(f32, @floatFromInt(row)) * row_height, .w = self.scroll.virtual_size.w, .h = row_height },
            .padding = R.all(0),
            .margin = R.all(0),
            .border = R.all(0),
            .corners = .all(0),
            .color_fill = .{ .color = if (selected) theme.style.colors.pressed_surface else if (matched) theme.style.colors.log_match else theme.style.colors.transparent },
            .color_fill_hover = .{ .color = if (selected) theme.style.colors.pressed_surface else if (matched) theme.style.colors.log_match else theme.colors.selected_surface },
            .color_fill_press = .{ .color = if (matched and !selected) theme.style.colors.log_match else theme.style.colors.pressed_surface },
            .label = .{ .text = i18n.t().logs.log_line_role },
        });
        defer button.deinit();
        button.processEvents();
        theme.surface.buttonBackground(&button);
        const opts: dvui.Options = .{ .font = theme.monoFont(), .background = false, .padding = R.all(0), .margin = R.all(0), .role = .none };
        dvui.labelNoFmt(@src(), if (line.source == .stdout) "OUT" else "ERR", .{ .align_y = 0.5 }, opts.override(.{ .rect = .{ .x = 10, .y = 0, .w = 34, .h = row_height }, .color_text = .{ .color = if (line.source == .stdout) theme.colors.muted else theme.colors.warning } }));
        dvui.labelNoFmt(@src(), severityShortTag(line.severity), .{ .align_y = 0.5 }, opts.override(.{ .rect = .{ .x = 48, .y = 0, .w = 34, .h = row_height }, .color_text = .{ .color = severityColor(line.severity) } }));
        const expanded = expandTabsForDisplay(dvui.currentWindow().arena(), line.text);
        const display_text = if (line.truncated)
            i18n.fmt(i18n.t().logs.truncated_fmt, .{ .text = expanded })
        else if (line.invalid_utf8)
            components.fmt("[UTF] {s}", .{expanded})
        else
            expanded;
        const text_font = if (hasNonAscii(display_text)) theme.fontSized(theme.typography.mono) else theme.monoFont();
        dvui.labelNoFmt(@src(), display_text, .{ .align_y = 0.5 }, opts.override(.{ .font = text_font, .rect = .{ .x = 90, .y = 0, .w = self.scroll.virtual_size.w - 90, .h = row_height }, .color_text = .{ .color = severityColor(line.severity) } }));
        if (button.clicked()) {
            self.selected = line.id;
            self.closeContextMenu();
        }
        const row_rect = button.data().borderRectScale().r;
        for (dvui.events()) |*event| {
            if (!event.handled and event.evt == .mouse and event.evt.mouse.action == .press and event.evt.mouse.button == .right and row_rect.contains(event.evt.mouse.p)) {
                event.handle(@src(), button.data());
                self.selected = line.id;
                self.context_line = line.id;
                self.context_pos = .cast(dvui.windowRectScale().pointFromPhysical(event.evt.mouse.p));
                self.context_menu_rect = null;
                break;
            }
        }
    }

    fn drawContextMenu(self: *View, buffer: *const logs.Buffer, indices: []const usize) void {
        const line_id = self.context_line orelse return;
        if (buffer.get(line_id) == null) {
            self.closeContextMenu();
            return;
        }
        const screen = dvui.windowRect();
        const margin: f32 = 8;
        const item_h: f32 = 36;
        const divider_h: f32 = 9;
        const pad: f32 = 6;
        const chrome_h: f32 = pad * 2 + 2;
        const menu_w: f32 = 184;
        const menu_h: f32 = item_h * 5 + divider_h + chrome_h;

        const x = std.math.clamp(self.context_pos.x, screen.x + margin, @max(screen.x + margin, screen.x + screen.w - margin - menu_w));
        const y = if (self.context_pos.y + menu_h <= screen.y + screen.h - margin)
            self.context_pos.y
        else if (self.context_pos.y - menu_h >= screen.y + margin)
            self.context_pos.y - menu_h
        else
            std.math.clamp(self.context_pos.y, screen.y + margin, @max(screen.y + margin, screen.y + screen.h - margin - menu_h));

        var floating: dvui.FloatingWidget = undefined;
        floating.init(@src(), .{}, .{
            .rect = .{ .x = x, .y = y, .w = menu_w, .h = menu_h },
            .tag = "logs-context-menu",
            .role = .menu,
            .label = .{ .text = i18n.t().logs.log_actions_role },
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
        self.context_menu_rect = floating.data().borderRectScale().r;

        const menu_col = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer menu_col.deinit();

        if (drawContextMenuItem(0, "logs-ctx-copy-line", i18n.t().logs.ctx_copy_line, dvui.entypo.copy, item_h, true)) {
            self.selected = line_id;
            self.copySelected(buffer);
            self.closeContextMenu();
            return;
        }
        if (drawContextMenuItem(1, "logs-ctx-copy-filtered", i18n.t().logs.copy_filtered, dvui.entypo.documents, item_h, indices.len > 0)) {
            self.copyLines(buffer.lines(), true);
            self.closeContextMenu();
            return;
        }
        if (drawContextMenuItem(2, "logs-ctx-copy-all", i18n.t().logs.copy_all, dvui.entypo.archive, item_h, buffer.lineCount() > 0)) {
            self.copyLines(buffer.lines(), false);
            self.closeContextMenu();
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

        if (drawContextMenuItem(3, "logs-ctx-next-error", i18n.t().logs.ctx_next_error, dvui.entypo.chevron_down, item_h, buffer.errorIds().len > 0)) {
            self.jumpToNextError(buffer, indices);
            self.closeContextMenu();
            return;
        }
        if (drawContextMenuItem(4, "logs-ctx-follow", i18n.t().logs.ctx_follow, dvui.entypo.cw, item_h, buffer.lineCount() > 0)) {
            self.jump = null;
            self.anchor = null;
            self.anchor_fraction = 0;
            self.follow_tail = true;
            self.scroll.velocity = .{};
            self.closeContextMenu();
            return;
        }
    }

    fn errorRail(self: *View, buffer: *const logs.Buffer, indices: []const usize, height: f32) !void {
        if (indices.len == 0 or height < 6) return;
        const bins: usize = @intFromFloat(@min(@as(f32, marker_limit), @floor(height / 6)));
        var ids: [marker_limit]?u64 = @splat(null);
        for (buffer.errorIds()) |id| {
            const position = buffer.position(id) orelse continue;
            const row = rankOf(indices, position) orelse continue;
            const bin = markerBin(row, indices.len, bins);
            if (ids[bin] == null) ids[bin] = id;
        }
        for (ids[0..bins], 0..) |maybe_id, bin| {
            const id = maybe_id orelse continue;
            const name = i18n.fmt(i18n.t().logs.error_marker_fmt, .{ .line = id });
            var marker: dvui.ButtonWidget = undefined;
            marker.init(@src(), .{ .draw_focus = false }, .{
                .id_extra = bin,
                .rect = .{ .x = 2, .y = @as(f32, @floatFromInt(bin)) * height / @as(f32, @floatFromInt(bins)), .w = 8, .h = 5 },
                .padding = R.all(0),
                .margin = R.all(0),
                .border = R.all(0),
                .corners = .all(2),
                .color_fill = .{ .color = severityColor(.@"error") },
                .color_fill_hover = .{ .color = severityColor(.@"error") },
                .color_fill_press = .{ .color = severityColor(.@"error") },
                .label = .{ .text = name },
            });
            marker.processEvents();
            theme.surface.buttonBackground(&marker);
            components.tooltip(@src(), marker.data().id, marker.data().borderRectScale().r, name);
            if (marker.clicked()) {
                self.selected = id;
                self.jump = id;
                self.follow_tail = false;
            }
            marker.deinit();
        }
    }

    fn copySelected(self: *View, buffer: *const logs.Buffer) void {
        const line = buffer.get(self.selected orelse return) orelse return;
        const text = utf8Prefix(line.text, clipboard_limit);
        dvui.clipboardTextSet(text);
        self.copy_status = if (text.len < line.text.len) .limited else .copied;
        if (text.len < line.text.len) toast.warning(i18n.t().logs.toast_line_truncated) else toast.success(i18n.t().logs.toast_line_copied);
    }

    fn copyLines(self: *View, lines: []const logs.Line, filtered: bool) void {
        const arena = dvui.currentWindow().arena();
        const memory = arena.alloc(u8, clipboard_limit) catch return;
        var used: usize = 0;
        var limited = false;
        for (lines) |line| {
            if (filtered and !self.filters.accepts(line)) continue;
            if (used == memory.len) {
                limited = true;
                break;
            }
            const text = utf8Prefix(line.text, memory.len - used - 1);
            @memcpy(memory[used..][0..text.len], text);
            used += text.len;
            memory[used] = '\n';
            used += 1;
            if (text.len != line.text.len) {
                limited = true;
                break;
            }
        }
        dvui.clipboardTextSet(memory[0..used]);
        self.copy_status = if (limited) .limited else .copied;
        if (limited) toast.warning(i18n.t().logs.toast_logs_truncated) else toast.success(i18n.t().logs.toast_logs_copied);
    }

    fn status(self: *View, controller: *game_launch.Controller, visible_count: usize) !void {
        const buffer = controller.logBuffer();
        const snap = controller.snapshot();
        const health = controller.logStatus();
        const arena = dvui.currentWindow().arena();
        const total = buffer.lineCount();
        const kib = buffer.byteCount() / 1024;
        const tr = i18n.t().logs;
        const base = if (visible_count != total)
            i18n.fmtAlloc(arena, tr.footer_filtered_fmt, .{ .visible = visible_count, .total = total, .kib = kib })
        else
            i18n.fmtAlloc(arena, tr.footer_total_fmt, .{ .total = total, .kib = kib });
        const with_dropped = if (health.dropped_packets > 0)
            i18n.fmtAlloc(arena, tr.footer_dropped_fmt, .{ .base = base, .dropped = health.dropped_packets })
        else
            base;
        const summary = switch (self.copy_status) {
            .none => with_dropped,
            .copied => i18n.fmtAlloc(arena, tr.footer_copied_fmt, .{ .base = with_dropped }),
            .limited => i18n.fmtAlloc(arena, tr.footer_limited_fmt, .{ .base = with_dropped }),
        };
        statusText(@src(), summary, if (self.copy_status != .none) theme.colors.accent else theme.colors.muted, .{ .y = 4 }, 0);
        const failures = .{ health.disk_failure, health.capture_failure, health.view_failure, snap.failure };
        inline for (.{ tr.err_disk_write, tr.err_capture, tr.err_view, tr.err_launch }, 0..) |name, i| {
            if (failures[i]) |failure| {
                const text = i18n.fmtAlloc(arena, tr.err_detail_fmt, .{ .name = name, .err = @errorName(failure) });
                statusText(@src(), text, severityColor(.@"error"), R.all(0), i + 1);
            }
        }
    }
};

fn drawContextMenuItem(id_extra: usize, tag: []const u8, label: []const u8, icon: []const u8, height: f32, enabled: bool) bool {
    var control: dvui.ButtonWidget = undefined;
    control.init(@src(), .{ .grayed = !enabled, .draw_focus = false }, .{
        .id_extra = id_extra,
        .tag = tag,
        .role = .menu_item,
        .label = .{ .text = label },
        .expand = .horizontal,
        .min_size_content = .{ .h = height },
        .max_size_content = .size(.{ .w = 0, .h = height }),
        .padding = .{ .x = 10, .w = 10, .y = 0, .h = 0 },
        .margin = R.all(0),
        .border = R.all(0),
        .corners = .all(theme.controlRadius() - 2),
        .background = true,
        .color_fill = .{ .color = theme.style.colors.transparent },
        .color_fill_hover = .{ .color = if (enabled) theme.colors.selected_surface else theme.style.colors.transparent },
        .color_fill_press = .{ .color = if (enabled) theme.colors.pressed_surface else theme.style.colors.transparent },
        .tab_index = if (enabled) null else 0,
    });
    defer control.deinit();
    components.buttonState(&control, enabled, false);
    const text_color = if (!enabled) theme.colors.muted else theme.colors.foreground;
    const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .both,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer row.deinit();
    components.fixedIcon(@src(), label, icon, 14, .{
        .color_text = .{ .color = text_color },
        .margin = .{ .w = 8 },
    });
    dvui.labelNoFmt(@src(), label, .{ .ellipsize = true, .align_y = 0.5 }, .{
        .font = theme.bodyFont(),
        .color_text = .{ .color = text_color },
        .expand = .horizontal,
        .max_size_content = .width(0),
        .gravity_y = 0.5,
        .background = false,
        .padding = R.all(0),
        .margin = R.all(0),
    });
    return enabled and control.clicked();
}

fn phaseLabel(phase: game_launch.Phase) []const u8 {
    const tr = i18n.t().logs;
    return switch (phase) {
        .idle => tr.phase_idle,
        .preparing => tr.phase_preparing,
        .running => tr.phase_running,
        .exited => tr.phase_exited,
        .failed => tr.phase_failed,
    };
}

fn severityShortTag(severity: logs.Severity) []const u8 {
    return switch (severity) {
        .trace => "TRC",
        .debug => "DBG",
        .info => "INF",
        .warn => "WRN",
        .@"error" => "ERR",
        .fatal => "FTL",
    };
}

fn statusText(src: std.builtin.SourceLocation, text: []const u8, color: dvui.Color, margin: R, id: usize) void {
    const layout = dvui.textLayout(src, .{}, .{ .id_extra = id, .expand = .horizontal, .max_size_content = .width(0), .font = theme.captionFont(), .color_text = .{ .color = color }, .background = false, .padding = R.all(0), .margin = margin });
    layout.addText(text, .{});
    layout.deinit();
}

fn severityColor(severity: logs.Severity) dvui.Color {
    return switch (severity) {
        .trace, .debug => theme.colors.muted,
        .info => theme.colors.foreground,
        .warn => theme.colors.warning,
        .@"error" => theme.colors.danger,
        .fatal => theme.style.colors.log_fatal,
    };
}

fn visibleRows(count: usize, offset: f32, height: f32) struct { first: usize, end: usize } {
    const first: usize = @intFromFloat(@min(@as(f32, @floatFromInt(count)), @floor(@max(0, offset) / row_height)));
    const end: usize = @intFromFloat(@min(@as(f32, @floatFromInt(count)), @ceil((@max(0, offset) + @max(0, height)) / row_height) + 1));
    return .{ .first = first, .end = @max(first, end) };
}

fn rankOf(indices: []const usize, position: usize) ?usize {
    var left: usize = 0;
    var right = indices.len;
    while (left < right) {
        const middle = left + (right - left) / 2;
        if (indices[middle] < position) left = middle + 1 else right = middle;
    }
    return if (left < indices.len and indices[left] == position) left else null;
}

fn rowForId(lines: anytype, indices: []const usize, id: u64) ?usize {
    var left: usize = 0;
    var right = indices.len;
    while (left < right) {
        const middle = left + (right - left) / 2;
        if (lines[indices[middle]].id < id) left = middle + 1 else right = middle;
    }
    return if (left < indices.len and lines[indices[left]].id == id) left else null;
}

fn nextErrorId(error_ids: []const u64, current: ?u64) ?u64 {
    if (error_ids.len == 0) return null;
    const anchor = current orelse return error_ids[0];
    for (error_ids) |id| {
        if (id > anchor) return id;
    }
    return error_ids[0];
}

fn nextVisibleErrorId(error_ids: []const u64, current: ?u64, lines: anytype, indices: []const usize) ?u64 {
    if (error_ids.len == 0 or indices.len == 0) return null;
    var first_visible: ?u64 = null;
    for (error_ids) |id| {
        if (rowForId(lines, indices, id) == null) continue;
        if (first_visible == null) first_visible = id;
        if (current == null or id > current.?) return id;
    }
    return first_visible;
}

fn markerBin(row: usize, count: usize, bins: usize) usize {
    if (count == 0 or bins == 0) return 0;
    return @min(bins - 1, row * bins / count);
}

fn nextCursor(cursor: anytype, forward: bool) ?@TypeOf(cursor) {
    if (forward) {
        if (cursor.byte_offset == std.math.maxInt(usize)) return null;
        return .{ .id = cursor.id, .byte_offset = cursor.byte_offset + 1 };
    }
    if (cursor.byte_offset > 0) return .{ .id = cursor.id, .byte_offset = cursor.byte_offset - 1 };
    if (cursor.id == 0) return null;
    return .{ .id = cursor.id - 1, .byte_offset = std.math.maxInt(usize) };
}

fn hasNonAscii(text: []const u8) bool {
    for (text) |byte| {
        if (byte >= 0x80) return true;
    }
    return false;
}

fn expandTabsForDisplay(arena: std.mem.Allocator, text: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, text, '\t') == null) return text;
    var tabs: usize = 0;
    for (text) |byte| {
        if (byte == '\t') tabs += 1;
    }
    const out = arena.alloc(u8, text.len + tabs * 3) catch return text;
    var pos: usize = 0;
    for (text) |byte| {
        if (byte == '\t') {
            @memcpy(out[pos..][0..4], "    ");
            pos += 4;
        } else {
            out[pos] = byte;
            pos += 1;
        }
    }
    return out;
}

fn utf8Prefix(text: []const u8, limit: usize) []const u8 {
    var end = @min(text.len, limit);
    while (end > 0 and end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

test "source and severity filters compose without excluding unknown info" {
    const Source = enum { stdout, stderr };
    const Severity = enum { trace, debug, info, warn, @"error", fatal };
    const Line = struct { source: Source, severity: Severity };
    var filter: Filters = .{};
    try std.testing.expect(filter.accepts(Line{ .source = .stdout, .severity = .info }));
    filter.sources[1] = false;
    try std.testing.expect(!filter.accepts(Line{ .source = .stderr, .severity = .fatal }));
    filter.severities[4] = false;
    try std.testing.expect(!filter.accepts(Line{ .source = .stdout, .severity = .@"error" }));
    try std.testing.expect(filter.accepts(Line{ .source = .stdout, .severity = .warn }));
}

test "filter presets toggle and match cleanly" {
    var filter: Filters = .{};
    try std.testing.expect(filter.matchesPreset(.all));
    try std.testing.expect(!filter.isFiltered());

    filter.applyPreset(.warnings_and_errors);
    try std.testing.expect(filter.matchesPreset(.warnings_and_errors));
    try std.testing.expect(filter.isFiltered());
    try std.testing.expect(!filter.severities[2]);
    try std.testing.expect(filter.severities[3]);
    try std.testing.expect(filter.severities[4]);

    filter.applyPreset(.errors_only);
    try std.testing.expect(filter.matchesPreset(.errors_only));
    try std.testing.expect(!filter.severities[3]);
    try std.testing.expect(filter.severities[4]);
    try std.testing.expect(filter.severities[5]);

    filter.applyPreset(.all);
    try std.testing.expect(filter.matchesPreset(.all));
}

test "next error navigation cycles through visible and all errors" {
    const Line = struct { id: u64 };
    const lines = [_]Line{ .{ .id = 10 }, .{ .id = 20 }, .{ .id = 30 }, .{ .id = 40 } };
    const indices = [_]usize{ 0, 2, 3 };
    const error_ids = [_]u64{ 20, 30, 40 };

    try std.testing.expectEqual(@as(?u64, 30), nextVisibleErrorId(&error_ids, null, &lines, &indices));
    try std.testing.expectEqual(@as(?u64, 40), nextVisibleErrorId(&error_ids, 30, &lines, &indices));
    try std.testing.expectEqual(@as(?u64, 30), nextVisibleErrorId(&error_ids, 40, &lines, &indices));
    try std.testing.expectEqual(@as(?u64, 20), nextErrorId(&error_ids, null));
    try std.testing.expectEqual(@as(?u64, 30), nextErrorId(&error_ids, 20));
    try std.testing.expectEqual(@as(?u64, 20), nextErrorId(&error_ids, 40));
}

test "virtual rows stay bounded and handle empty, overscroll and partial rows" {
    const empty = visibleRows(0, 0, 300);
    try std.testing.expectEqual(@as(usize, 0), empty.end);
    const rows = visibleRows(10_000, 2400, 480);
    try std.testing.expectEqual(@as(usize, 100), rows.first);
    try std.testing.expectEqual(@as(usize, 121), rows.end);
    const partial = visibleRows(10, -20, 25);
    try std.testing.expectEqual(@as(usize, 0), partial.first);
    try std.testing.expectEqual(@as(usize, 3), partial.end);
    const past = visibleRows(10, 10000, 480);
    try std.testing.expectEqual(@as(usize, 10), past.first);
    try std.testing.expectEqual(@as(usize, 10), past.end);
}

test "stable IDs and filtered positions do not alias evicted or hidden lines" {
    const Line = struct { id: u64 };
    const lines = [_]Line{ .{ .id = 41 }, .{ .id = 42 }, .{ .id = 43 }, .{ .id = 44 } };
    const indices = [_]usize{ 0, 2, 3 };
    try std.testing.expectEqual(@as(?usize, 1), rowForId(&lines, &indices, 43));
    try std.testing.expect(rowForId(&lines, &indices, 42) == null);
    try std.testing.expect(rowForId(&lines, &indices, 40) == null);
    try std.testing.expect(rowForId(&lines, &indices, 99) == null);
    try std.testing.expectEqual(@as(?usize, 2), rankOf(&indices, 3));
    try std.testing.expect(rankOf(&indices, 1) == null);
    try std.testing.expect(rankOf(&.{}, 0) == null);
}

test "error marker bins map first and last current positions" {
    try std.testing.expectEqual(@as(usize, 0), markerBin(0, 10_000, 128));
    try std.testing.expectEqual(@as(usize, 127), markerBin(9999, 10_000, 128));
    try std.testing.expectEqual(@as(usize, 64), markerBin(5000, 10_000, 128));
    try std.testing.expectEqual(@as(usize, 0), markerBin(0, 0, 0));
}

test "inclusive searches advance without repeating first-byte matches" {
    const Cursor = struct { id: u64, byte_offset: usize = 0 };
    try std.testing.expectEqual(Cursor{ .id = 8, .byte_offset = 4 }, nextCursor(Cursor{ .id = 8, .byte_offset = 3 }, true).?);
    try std.testing.expectEqual(Cursor{ .id = 7, .byte_offset = std.math.maxInt(usize) }, nextCursor(Cursor{ .id = 8 }, false).?);
    try std.testing.expect(nextCursor(Cursor{ .id = 0 }, false) == null);
}

test "tab expansion replaces tabs with four spaces without mutating plain lines" {
    const plain = "hello world";
    try std.testing.expectEqualStrings(plain, expandTabsForDisplay(std.testing.allocator, plain));
    const indented = expandTabsForDisplay(std.testing.allocator, "\tat com.example.Main(Main.java:1)");
    defer std.testing.allocator.free(indented);
    try std.testing.expectEqualStrings("    at com.example.Main(Main.java:1)", indented);
    try std.testing.expect(!hasNonAscii(plain));
    try std.testing.expect(hasNonAscii("中文日志"));
}

test "bounded clipboard prefixes never split UTF-8" {
    const text = "a\xc3\xa9z";
    try std.testing.expectEqualStrings("a", utf8Prefix(text, 2));
    try std.testing.expectEqualStrings("a\xc3\xa9", utf8Prefix(text, 3));
    try std.testing.expectEqualStrings(text, utf8Prefix(text, 100));
    try std.testing.expectEqualStrings("", utf8Prefix(text, 0));
}
