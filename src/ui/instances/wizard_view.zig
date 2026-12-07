const std = @import("std");
const dvui = @import("dvui");
const config = @import("../../core/config.zig");
const theme = @import("../theme.zig");
const components = @import("../components.zig");
const manager_module = @import("../../application/instances_manager.zig");
const library = @import("../../application/game_library.zig");
const inst_state = @import("state.zig");
const R = dvui.Rect;
const metrics = inst_state.metrics;
const Ui = inst_state.Ui;
const VersionFilter = inst_state.VersionFilter;
const text = inst_state.text;
const loaderTitle = inst_state.loaderTitle;
const observeNameEdit = inst_state.observeNameEdit;
const supportedMinecraft = inst_state.supportedMinecraft;
const options_view = @import("options_view.zig");
const failureMessage = inst_state.failureMessage;
const catalogueMatches = inst_state.catalogueMatches;
const validateName = inst_state.validateName;
const taskFailureOwned = inst_state.taskFailureOwned;
const drawFormFailure = options_view.drawFormFailure;
const settingsGap = options_view.settingsGap;
const settingsLabelGap = options_view.settingsLabelGap;

fn fmt(comptime format: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(dvui.currentWindow().arena(), format, args) catch "";
}

fn searchMatches(value: []const u8, query: []const u8) bool {
    if (query.len > value.len) return false;
    for (0..value.len - query.len + 1) |start| if (std.ascii.eqlIgnoreCase(value[start .. start + query.len], query)) return true;
    return false;
}

pub fn wizardButtonEvents(control: *dvui.ButtonWidget, enabled: bool) void {
    if (control.data().accesskit_node()) |node| if (!enabled) {
        dvui.AccessKit.nodeSetDisabled(node);
        dvui.AccessKit.nodeRemoveAction(node, .click);
        dvui.AccessKit.nodeRemoveAction(node, .focus);
    };
    if (enabled) control.processEvents() else control.processHover();
}

pub fn wizardButtonState(control: *dvui.ButtonWidget, enabled: bool, material: bool) void {
    wizardButtonEvents(control, enabled);
    theme.buttonBackground(control, .{ .material = material });
}

fn wizardTab(src: std.builtin.SourceLocation, name: []const u8, tag: []const u8, selected: bool, enabled: bool, horizontal_padding: f32, gap: f32) bool {
    var control: dvui.ButtonWidget = undefined;
    const font = theme.bodyFont();
    const geometry = theme.controlGeometry(@max(font.lineHeight(), font.textSize(name).h), metrics.control_height, 0, horizontal_padding, theme.sizing.control_border);
    control.init(src, .{ .grayed = !enabled, .draw_focus = enabled }, theme.panelButtonOptions(theme.controlOptions(@max(font.lineHeight(), font.textSize(name).h)).override(.{
        .id_extra = @as(usize, @truncate(std.hash.Wyhash.hash(0, tag))),
        .tag = tag,
        .label = .{ .text = name },
        .min_size_content = geometry.content,
        .padding = geometry.padding,
        .margin = .{ .w = gap, .h = if (dvui.windowRect().h < 480) theme.spacing.detail_gap else theme.spacing.row_gap },
        .style = if (selected and enabled) .highlight else .control,
        .color_fill_hover = if (!enabled) .{ .color = theme.colors.surface } else null,
        .color_fill_press = if (!enabled) .{ .color = theme.colors.surface } else null,
        .tab_index = if (enabled) null else 0,
    }), selected and enabled));
    defer control.deinit();
    wizardButtonState(&control, enabled, !(selected and enabled));
    if (control.data().accesskit_node()) |node| dvui.AccessKit.nodeSetSelected(node, selected);
    dvui.labelNoFmt(@src(), name, .{}, control.style().override(.{ .id_extra = @as(usize, @truncate(std.hash.Wyhash.hash(0, tag))), .font = theme.fontSized(metrics.control_font), .gravity_y = 0.5, .padding = R.all(0), .margin = R.all(0), .background = false }));
    return enabled and control.clicked();
}

fn wizardSearch(src: std.builtin.SourceLocation, name: []const u8, tag: []const u8, buffer: []u8, enabled: bool) void {
    var input: dvui.TextEntryWidget = undefined;
    input.init(src, .{ .text = .{ .buffer = buffer }, .placeholder = name }, components.entryOptions(name, .{ .tag = tag }).override(.{ .margin = .{ .h = if (dvui.windowRect().h < 480) theme.spacing.row_gap else theme.spacing.section_gap }, .tab_index = if (enabled) null else 0 }));
    defer input.deinit();
    if (enabled) input.processEvents();
    input.draw();
}

fn wizardLoading(src: std.builtin.SourceLocation, tag: []const u8, name: []const u8, loading: bool) void {
    const slot_size: dvui.Size = .{ .w = metrics.loading_diameter, .h = metrics.control_height };
    const slot = dvui.box(src, .{}, .{
        .id_extra = @as(usize, @truncate(std.hash.Wyhash.hash(0, tag))),
        .tag = fmt("{s}-slot", .{tag}),
        .min_size_content = slot_size,
        .max_size_content = .size(slot_size),
        .padding = R.all(0),
        .margin = .{ .h = if (dvui.windowRect().h < 480) theme.spacing.detail_gap else theme.spacing.row_gap },
        .border = R.all(0),
        .background = false,
        .role = .none,
        .tab_index = 0,
    });
    defer slot.deinit();
    if (loading) dvui.spinner(@src(), .{
        .tag = tag,
        .label = .{ .text = name },
        .role = .progress_indicator,
        .tab_index = 0,
        .min_size_content = dvui.Size.all(metrics.loading_diameter),
        .max_size_content = .size(dvui.Size.all(metrics.loading_diameter)),
        .gravity_y = 0.5,
        .padding = R.all(0),
        .margin = R.all(0),
        .border = R.all(0),
        .background = false,
        .color_text = .{ .color = theme.colors.muted },
    });
}

fn releaseDate(release_time: []const u8) []const u8 {
    if (release_time.len < 10 or release_time[4] != '-' or release_time[7] != '-') return release_time;
    return fmt("{s}/{s}/{s}", .{ release_time[0..4], release_time[5..7], release_time[8..10] });
}

fn wizardVersionRow(src: std.builtin.SourceLocation, key: []const u8, name: []const u8, release_time: []const u8, selected: bool, enabled: bool) bool {
    var control: dvui.ButtonWidget = undefined;
    control.init(src, .{ .grayed = !enabled, .draw_focus = enabled }, theme.panelButtonOptions(.{
        .id_extra = @as(usize, @truncate(std.hash.Wyhash.hash(0, key))),
        .tag = key,
        .label = .{ .text = name },
        .expand = .horizontal,
        .max_size_content = .width(0),
        .font = theme.fontSized(metrics.version_font),
        .min_size_content = .{ .h = metrics.card_height - 2 * metrics.card_padding_y - 2 },
        .padding = .{ .x = metrics.card_padding_x, .w = metrics.card_padding_x, .y = metrics.card_padding_y, .h = metrics.card_padding_y },
        .margin = R.all(0),
        .border = R.all(1),
        .corners = .all(theme.panelRadius()),
        .color_border = if (selected) .{ .color = theme.colors.accent } else null,
        .color_fill = .{ .color = theme.colors.surface },
        .color_fill_hover = .{ .color = if (enabled) theme.colors.selected_surface else theme.colors.surface },
        .color_fill_press = .{ .color = if (enabled) theme.style.colors.pressed_surface else theme.colors.surface },
        .tab_index = if (enabled) null else 0,
    }, false));
    defer control.deinit();
    wizardButtonState(&control, enabled, true);
    if (control.data().accesskit_node()) |node| dvui.AccessKit.nodeSetSelected(node, selected);
    {
        const row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(0), .min_size_content = .{ .h = metrics.card_height - 2 * metrics.card_padding_y - 2 }, .padding = R.all(0), .margin = R.all(0), .background = false });
        defer row.deinit();
        {
            // Reserve the upper-right slot before measuring the expanding title.
            components.selectionCheck(@src(), .{
                .selected = selected,
                .enabled = enabled,
                .diameter = metrics.check_diameter,
                .icon_size = metrics.check_icon,
                .gap = metrics.card_gap,
                .gravity_y = 0.5,
                .slot_tag = fmt("{s}-check-slot", .{key}),
                .badge_tag = fmt("{s}-selected", .{key}),
                .icon_tag = fmt("{s}-check-icon", .{key}),
            });
        }
        const date = releaseDate(release_time);
        if (date.len > 0) dvui.labelNoFmt(@src(), date, .{}, .{ .tag = fmt("{s}-date", .{key}), .font = theme.captionFont(), .gravity_x = 1, .gravity_y = 0.5, .padding = R.all(0), .margin = .{ .w = theme.spacing.card_gap }, .color_text = .{ .color = theme.colors.muted }, .background = false });
        const details = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .gravity_y = 0.5, .padding = R.all(0), .margin = R.all(0), .background = false });
        defer details.deinit();
        const title = dvui.textLayout(@src(), .{ .break_lines = false }, theme.foregroundOptions(control.style()).override(.{ .tag = fmt("{s}-name", .{key}), .font = theme.headingFont(), .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = R.all(0), .background = false }));
        title.addText(components.ellipsize(name, theme.headingFont(), details.data().contentRect().w), .{});
        title.deinit();
    }
    return enabled and control.clicked();
}

fn wizardName(ui: *Ui, enabled: bool) void {
    const row = dvui.box(@src(), .{}, .{ .tag = "instance-wizard-name-row", .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = .{ .h = settingsGap() }, .background = false });
    defer row.deinit();
    dvui.labelNoFmt(@src(), "名称:", .{}, .{ .tag = "instance-wizard-name-label", .font = theme.bodyFont(), .padding = R.all(0), .margin = .{ .h = settingsLabelGap() }, .background = false });
    var input: dvui.TextEntryWidget = undefined;
    input.init(@src(), .{ .text = .{ .buffer = &ui.draft.name } }, components.entryOptions("名称", .{ .tag = "instance-wizard-name" }).override(.{ .expand = .horizontal, .max_size_content = .width(0), .margin = R.all(0), .tab_index = if (enabled) null else 0 }));
    defer input.deinit();
    if (enabled) input.processEvents();
    observeNameEdit(ui);
    if ((ui.wizard.name_focus == .pending or ui.wizard.name_focus == .layout_seen) and enabled) {
        if (ui.wizard.name_focus == .layout_seen and dvui.minSizeGet(input.data().id) != null and input.data().rect.w > 0 and input.data().rect.h > 0) {
            dvui.focusWidget(input.data().id, null, null);
            input.textLayout.selection.selectAll();
            ui.wizard.name_focus = .done;
        } else {
            ui.wizard.name_focus = .layout_seen;
            dvui.refresh(null, @src(), input.data().id);
        }
    }
    input.draw();
}

pub fn wizardFooterButton(src: std.builtin.SourceLocation, name: []const u8, tag: []const u8, enabled: bool, primary: bool, width_limit: f32) bool {
    const font = theme.bodyFont();
    const available = dvui.parentGet().data().contentRect().w;
    var control: dvui.ButtonWidget = undefined;
    control.init(src, .{ .grayed = !enabled, .draw_focus = enabled }, theme.footerButtonOptions(name, width_limit).override(.{
        .tag = tag,
        .label = .{ .text = name },
        .rect = .{ .x = if (primary) @max(0, available - width_limit) else 0, .y = 0, .w = width_limit, .h = metrics.control_height },
        .style = if (primary and enabled) .highlight else .control,
        .color_fill = if (primary and enabled) null else .{ .color = theme.panelColor(theme.colors.surface) },
        .color_fill_hover = if (primary and enabled) null else .{ .color = theme.panelColor(if (enabled) theme.colors.selected_surface else theme.colors.surface) },
        .color_fill_press = if (primary and enabled) null else .{ .color = theme.panelColor(if (enabled) theme.colors.pressed_surface else theme.colors.surface) },
        .tab_index = if (enabled) null else 0,
    }));
    defer control.deinit();
    wizardButtonState(&control, enabled, !(primary and enabled));
    var label_style = theme.foregroundOptions(control.style());
    // Keep disabled labels readable after ButtonWidget averages grayed colors.
    if (!enabled) label_style.color_text = .{ .color = theme.colors.muted };
    const bounds = control.data().contentRect();
    const text_size = font.textSize(name);
    const label = dvui.textLayout(@src(), .{ .break_lines = false }, label_style.override(.{ .tag = fmt("{s}-label", .{tag}), .font = font, .rect = .{ .x = @max(0, (bounds.w - text_size.w) / 2), .y = @max(0, (bounds.h - text_size.h) / 2), .w = @min(bounds.w, text_size.w), .h = text_size.h }, .padding = R.all(0), .margin = R.all(0), .background = false }));
    label.addText(name, .{});
    label.deinit();
    return enabled and control.clicked();
}

fn drawWizardFooter(ui: *Ui, doc: *const config.Document, locked: bool) void {
    const footer = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .tag = "instance-wizard-footer",
        .expand = .horizontal,
        .max_size_content = .width(0),
        .gravity_y = 1,
        .min_size_content = .{ .h = metrics.control_height },
        .padding = R.all(0),
        .margin = .{ .y = theme.spacing.footer_gap },
        .background = false,
    });
    defer footer.deinit();
    const first = ui.wizard.step == .version;
    const previous_label = if (first) "取消" else "上一步";
    const button_width = theme.footerButtonWidth(footer.data().contentRect().w);
    if (wizardFooterButton(@src(), previous_label, if (first) "instance-wizard-cancel" else "instance-wizard-previous", !locked, false, button_width)) ui.queue(if (first) .close else .previous_step, null);
    const valid_name = valid: {
        validateName(doc, text(&ui.draft.name), null) catch break :valid false;
        break :valid true;
    };
    const ready = !locked and ui.draft.base != null and (ui.draft.loader == .vanilla or ui.draft.loader_version != null) and (ui.wizard.step != .confirm or valid_name);
    const label = switch (ui.wizard.step) {
        .version => "下一步",
        .loader => if (ui.draft.loader == .vanilla) "使用原版" else fmt("使用 {s}", .{loaderTitle(ui.draft.loader)}),
        .confirm => "安装",
    };
    if (wizardFooterButton(@src(), label, if (ui.wizard.step == .confirm) "instance-wizard-install" else "instance-wizard-next", ready, true, button_width)) ui.queue(if (ui.wizard.step == .confirm) .submit else .next_step, null);
}

pub fn drawAcquisition(ui: *Ui, doc: *const config.Document, manager: *manager_module.Manager, catalogue: library.Snapshot, enabled: bool) void {
    const state = manager.snapshot();
    const catalogue_busy = ui.wizard.step == .loader and manager.isBusy() and state.operation == .loading_loaders;
    const footer_locked = !enabled or ui.submitted or ui.navigation.isActive() or (manager.isBusy() and !catalogue_busy) or state.phase == .awaiting_publication or ui.pending != null;
    const locked = footer_locked or catalogue_busy;
    {
        const header = dvui.box(@src(), .{ .dir = .horizontal }, .{ .tag = "instance-wizard-header", .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = .{ .h = theme.spacing.page_title_gap }, .background = false });
        defer header.deinit();
        dvui.labelNoFmt(@src(), switch (ui.wizard.step) {
            .version => "1/3",
            .loader => "2/3",
            .confirm => "3/3",
        }, .{}, .{ .tag = "instance-wizard-prefix", .role = .label, .tab_index = 0, .font = theme.titleFont(), .color_text = .{ .color = theme.colors.muted }, .gravity_y = 0.5, .padding = R.all(0), .margin = .{ .w = theme.spacing.row_gap }, .background = false });
        const title = dvui.textLayout(@src(), .{ .break_lines = true, .process_events_in_deinit = false }, .{ .tag = "instance-wizard-title", .role = .label, .tab_index = 0, .font = theme.titleFont(), .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = R.all(0), .background = false });
        title.addText(switch (ui.wizard.step) {
            .version => "选择 Minecraft 版本",
            .loader => "选择 Mod 加载器",
            .confirm => "创建实例",
        }, .{});
        title.deinit();
    }
    drawWizardFooter(ui, doc, footer_locked);
    if (!taskFailureOwned(ui) and ui.failure != null) {
        const validation = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .gravity_y = 1, .padding = R.all(0), .margin = R.all(0), .background = false });
        drawFormFailure(ui, "instance-wizard-validation");
        validation.deinit();
    }
    switch (ui.wizard.step) {
        .version => {
            {
                const filters = dvui.flexbox(@src(), .{ .justify_content = .start }, .{ .tag = "instance-version-filters", .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = .{ .h = theme.spacing.detail_gap }, .background = false });
                defer filters.deinit();
                const compact = filters.data().contentRect().w < 360;
                const filter_geometry = theme.filterGeometry(@max(0, filters.data().contentRect().w - metrics.loading_diameter), if (compact) &.{ "正式", "快照", "远古" } else &.{ "正式版", "快照版", "远古版" });
                inline for (.{ VersionFilter.release, VersionFilter.snapshot, VersionFilter.old }, .{ "正式版", "快照版", "远古版" }, .{ "正式", "快照", "远古" }) |filter, label, short_label| {
                    if (wizardTab(@src(), if (compact) short_label else label, "instance-version-filter-" ++ @tagName(filter), ui.wizard.filter == filter, !locked, filter_geometry.padding_x, filter_geometry.gap)) ui.wizard.filter = filter;
                }
                wizardLoading(@src(), "instance-version-loading", "正在获取官方版本列表", catalogue.phase == .loading);
            }
            wizardSearch(@src(), "搜索版本", "instance-version-search", &ui.wizard.search, !locked);
            const scroll = dvui.scrollArea(@src(), .{ .horizontal = .none }, .{ .tag = "instance-wizard-version-list", .expand = .both, .background = false, .padding = R.all(0), .margin = R.all(0), .border = R.all(0) });
            defer scroll.deinit();
            if (catalogue.failure) |err| {
                components.text(@src(), fmt("版本列表：{s}", .{@errorName(err)}), theme.colors.muted);
                if (components.button(@src(), "重试", .{ .standalone = true, .enabled = !locked })) ui.catalogue_requested = true;
            }
            if (ui.wizard.filter == .old) for (catalogue.available) |version| {
                if (std.mem.startsWith(u8, version.kind, "old_") and !supportedMinecraft(version.id)) {
                    components.hint(@src(), "远古版列出受支持的历史正式版；支持 Minecraft 1.7.10 及以上，早期 Alpha / Beta 版本暂不支持。");
                    break;
                }
            };
            var latest: ?[]const u8 = null;
            for (catalogue.available) |version| if (std.mem.eql(u8, version.kind, "release") and supportedMinecraft(version.id)) {
                latest = version.id;
                break;
            };
            var count: usize = 0;
            for (catalogue.available) |version| {
                if (!catalogueMatches(version.kind, ui.wizard.filter) or !supportedMinecraft(version.id) or !searchMatches(version.id, text(&ui.wizard.search))) continue;
                if (ui.wizard.filter == .old) if (latest) |id| if (std.mem.eql(u8, id, version.id)) continue;
                count += 1;
                const selected = if (ui.draft.base) |base| std.mem.eql(u8, base, version.id) else false;
                const key = fmt("instance-version-{s}", .{version.id});
                if (wizardVersionRow(@src(), key, version.id, version.release_time, selected, !locked)) ui.queue(.choose_base, version.id);
                _ = dvui.spacer(@src(), .{ .id_extra = @as(usize, @truncate(std.hash.Wyhash.hash(0, key))), .min_size_content = .{ .h = metrics.card_gap } });
            }
            if (count == 0 and catalogue.phase != .loading) components.text(@src(), if (catalogue.available.len == 0) "暂无版本，请刷新列表" else "没有匹配的版本", theme.colors.muted);
        },
        .loader => {
            const loaders = manager.loaderSnapshot();
            const matches = if (loaders.base) |base| ui.draft.base != null and std.mem.eql(u8, base, ui.draft.base.?) and loaders.kind == ui.wizard.browse_loader else false;
            {
                const kinds = dvui.flexbox(@src(), .{ .justify_content = .start }, .{ .tag = "instance-loader-kinds", .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = .{ .h = theme.spacing.detail_gap }, .background = false });
                defer kinds.deinit();
                const filter_geometry = theme.filterGeometry(@max(0, kinds.data().contentRect().w - metrics.loading_diameter), &.{ "Fabric", "Forge", "NeoForge", "Quilt" });
                inline for (.{ config.Loader.fabric, config.Loader.forge, config.Loader.neoforge, config.Loader.quilt }) |kind| {
                    if (wizardTab(@src(), loaderTitle(kind), "instance-loader-kind-" ++ @tagName(kind), ui.wizard.browse_loader == kind, !locked, filter_geometry.padding_x, filter_geometry.gap)) {
                        ui.queue(.choose_loader_kind, null);
                        if (ui.pending) |*p| p.kind = kind;
                    }
                }
                wizardLoading(@src(), "instance-loader-loading", "正在读取加载器版本", matches and loaders.phase == .working);
            }
            wizardSearch(@src(), "搜索加载器版本", "instance-loader-search", &ui.wizard.loader_search, !locked);
            const scroll = dvui.scrollArea(@src(), .{ .horizontal = .none }, .{ .tag = "instance-wizard-loader-list", .expand = .both, .background = false, .padding = R.all(0), .margin = R.all(0), .border = R.all(0) });
            defer scroll.deinit();
            if (matches) if (loaders.failure) |err| {
                if (err != error.NonPublicAddress) {
                    components.text(@src(), fmt("加载器目录：{s}", .{@errorName(err)}), theme.colors.muted);
                    if (components.button(@src(), "重试", .{ .standalone = true, .enabled = !locked })) {
                        ui.queue(.load_loaders, null);
                        if (ui.pending) |*p| p.force_refresh = true;
                    }
                }
            };
            var count: usize = 0;
            if (matches) for (loaders.entries) |loader| {
                if (!searchMatches(loader.id, text(&ui.wizard.loader_search))) continue;
                count += 1;
                const selected = ui.draft.loader == ui.wizard.browse_loader and if (ui.draft.loader_version) |version| std.mem.eql(u8, version, loader.id) else false;
                const key = fmt("instance-loader-{s}-{s}", .{ @tagName(ui.wizard.browse_loader), loader.id });
                if (wizardVersionRow(@src(), key, loader.id, loader.release_time, selected, !locked)) {
                    ui.queue(.choose_loader, loader.id);
                    if (ui.pending) |*p| p.kind = ui.wizard.browse_loader;
                }
                _ = dvui.spacer(@src(), .{ .id_extra = @as(usize, @truncate(std.hash.Wyhash.hash(0, key))), .min_size_content = .{ .h = metrics.card_gap } });
            };
            if (count == 0 and loaders.phase != .working) components.text(@src(), if (matches and loaders.entries.len != 0) "没有匹配的版本" else "此 Minecraft 版本暂无可用加载器版本，可继续使用原版。", theme.colors.muted);
        },
        .confirm => {
            const scroll = dvui.scrollArea(@src(), .{ .horizontal = .none }, .{ .tag = "instance-wizard-confirm-body", .expand = .both, .background = false, .padding = R.all(0), .margin = R.all(0), .border = R.all(0) });
            defer scroll.deinit();
            wizardName(ui, !locked);
            validateName(doc, text(&ui.draft.name), null) catch |err| components.text(@src(), switch (err) {
                error.DuplicateInstanceName => "同名实例已存在，请选择其他名称。",
                else => "请输入有效的实例名称，不能包含路径分隔符或保留名称。",
            }, theme.colors.danger);
            const summary_inset_y = if (dvui.windowRect().h < 480 or scroll.data().contentRect().w < 360) theme.spacing.panel_compact_padding else theme.spacing.panel_padding;
            const summary = theme.panel(@src(), .{}, .{
                .tag = "instance-wizard-summary-card",
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = .{ .x = theme.spacing.panel_padding, .w = theme.spacing.panel_padding, .y = summary_inset_y, .h = summary_inset_y },
                .margin = R.all(0),
                .border = R.all(1),
                .corners = .all(theme.panelRadius()),
                .background = true,
                .color_fill = .{ .color = theme.panelColor(theme.colors.surface) },
            });
            defer summary.deinit();
            wizardSummary(@src(), "instance-wizard-summary-minecraft", fmt("Minecraft: {s}", .{ui.draft.base orelse ""}));
            wizardSummary(@src(), "instance-wizard-summary-loader", if (ui.draft.loader == .vanilla) "Mod Loader: 不使用 Mod 加载器" else fmt("Mod Loader: {s} {s}", .{ loaderTitle(ui.draft.loader), ui.draft.loader_version orelse "" }));
            _ = dvui.spacer(@src(), .{ .min_size_content = .{ .h = theme.spacing.row_gap } });
            const preview_matches = if (ui.java_preview.version) |version| ui.draft.base != null and std.mem.eql(u8, version, ui.draft.base.?) else false;
            if (preview_matches and ui.java_preview.java_major != null) {
                wizardSummary(@src(), "instance-wizard-summary-java", fmt("目标 Java 版本: {d}", .{ui.java_preview.java_major.?}));
            } else {
                wizardSummary(@src(), "instance-wizard-summary-java", if (preview_matches and ui.java_preview.phase == .failed) "目标 Java 版本: 暂时无法读取" else "目标 Java 版本: 正在读取…");
            }
        },
    }
}

fn wizardSummary(src: std.builtin.SourceLocation, tag: []const u8, value: []const u8) void {
    const line = dvui.textLayout(src, .{ .break_lines = true, .process_events_in_deinit = false }, .{
        .tag = tag,
        .label = .{ .text = value },
        .role = .label,
        .tab_index = 0,
        .font = theme.fontSized(metrics.control_font),
        .expand = .horizontal,
        .max_size_content = .width(0),
        .color_text = .{ .color = theme.colors.muted },
        .padding = R.all(0),
        .margin = .{ .h = theme.spacing.row_gap },
        .background = false,
    });
    defer line.deinit();
    line.addText(value, .{});
}
