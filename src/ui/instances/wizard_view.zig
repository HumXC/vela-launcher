const std = @import("std");
const dvui = @import("dvui");
const config = @import("../../core/config.zig");
const theme = @import("../theme.zig");
const components = @import("../components.zig");
const i18n = @import("../i18n.zig");
const manager_module = @import("../../application/instances_manager.zig");
const library = @import("../../application/game_library.zig");
const java_module = @import("../../application/java_manager.zig");
const java_picker = @import("../java_creation_picker.zig");
const favorites_picker = @import("../favorites_install_picker.zig");
const options_sync_picker = @import("../game_options_sync_picker.zig");
const forge_wayland = @import("../../core/forge_wayland.zig");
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
const alertFormFailure = options_view.alertFormFailure;
const settingsGap = options_view.settingsGap;
const settingsLabelGap = options_view.settingsLabelGap;

const fmt = components.fmt;

fn searchMatches(value: []const u8, query: []const u8) bool {
    if (query.len > value.len) return false;
    for (0..value.len - query.len + 1) |start| if (std.ascii.eqlIgnoreCase(value[start .. start + query.len], query)) return true;
    return false;
}

fn wizardTab(src: std.builtin.SourceLocation, name: []const u8, tag: []const u8, selected: bool, enabled: bool, horizontal_padding: f32, gap: f32) bool {
    return components.tabButton(src, name, .{
        .id_extra = @as(usize, @truncate(std.hash.Wyhash.hash(0, tag))),
        .tag = tag,
        .selected = selected,
        .enabled = enabled,
        .height = metrics.control_height,
        .padding_x = horizontal_padding,
        .margin = .{ .w = gap, .h = if (dvui.windowRect().h < 480) theme.spacing.detail_gap else theme.spacing.row_gap },
    });
}

fn wizardSearch(src: std.builtin.SourceLocation, name: []const u8, tag: []const u8, buffer: []u8, enabled: bool) void {
    var input: dvui.TextEntryWidget = undefined;
    input.init(src, .{ .text = .{ .buffer = buffer } }, components.entryOptions(name, .{ .tag = tag, .standalone = true }).override(.{ .margin = .{ .h = if (dvui.windowRect().h < 480) theme.spacing.row_gap else theme.spacing.section_gap }, .tab_index = if (enabled) null else 0 }));
    if (enabled) input.processEvents();
    theme.drawEntry(&input, true);
    const placeholder = components.EntryPlaceholder.capture(&input, false);
    theme.deinitEntry(&input);
    placeholder.draw(src, name);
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
    components.buttonState(&control, enabled, true);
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
    dvui.labelNoFmt(@src(), i18n.t().instances.field_name_colon, .{}, .{ .tag = "instance-wizard-name-label", .font = theme.bodyFont(), .padding = R.all(0), .margin = .{ .h = settingsLabelGap() }, .background = false });
    var input: dvui.TextEntryWidget = undefined;
    input.init(@src(), .{ .text = .{ .buffer = &ui.draft.name } }, components.entryOptions(i18n.t().instances.field_name, .{ .tag = "instance-wizard-name" }).override(.{ .expand = .horizontal, .max_size_content = .width(0), .margin = R.all(0), .tab_index = if (enabled) null else 0 }));
    defer theme.deinitEntry(&input);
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
    theme.drawEntry(&input, true);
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
    components.buttonState(&control, enabled, !(primary and enabled));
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
    const previous_label = if (first) i18n.t().common.cancel else i18n.t().instances.wizard_prev;
    const button_width = theme.footerButtonWidth(footer.data().contentRect().w);
    if (wizardFooterButton(@src(), previous_label, if (first) "instance-wizard-cancel" else "instance-wizard-previous", !locked, false, button_width)) ui.queue(if (first) .close else .previous_step, null);
    const valid_name = valid: {
        validateName(doc, text(&ui.draft.name), null) catch break :valid false;
        break :valid true;
    };
    const valid_memory = wizardMemoryValid(&ui.draft, doc);
    const ready = !locked and ui.draft.base != null and (ui.draft.loader == .vanilla or ui.draft.loader_version != null) and (ui.wizard.step != .confirm or (valid_name and valid_memory));
    var confirm_label_buf: [64]u8 = undefined;
    const label = switch (ui.wizard.step) {
        .version => i18n.t().instances.wizard_next,
        .loader => if (ui.draft.loader == .vanilla) i18n.t().instances.wizard_use_vanilla else i18n.fmt(i18n.t().instances.wizard_use_loader_fmt, .{ .loader = loaderTitle(ui.draft.loader) }),
        .confirm => ui.wizard.java_choice.confirmButtonLabel(&confirm_label_buf),
    };
    const label_width = theme.bodyFont().textSize(label).w + 2 * (theme.sizing.control_padding_x + theme.sizing.control_border);
    const max_primary = @max(button_width, footer.data().contentRect().w - button_width - theme.spacing.group_gap);
    const primary_width = @min(max_primary, @max(button_width, label_width));
    if (wizardFooterButton(@src(), label, if (ui.wizard.step == .confirm) "instance-wizard-install" else "instance-wizard-next", ready, true, primary_width)) ui.queue(if (ui.wizard.step == .confirm) .submit else .next_step, null);
}

pub fn drawAcquisition(ui: *Ui, doc: *const config.Document, manager: *manager_module.Manager, catalogue: library.Snapshot, registered_java: []const java_module.Runtime, enabled: bool) void {
    if (ui.wizard.step == .confirm) ui.wizard.java_choice.sync(java_picker.previewMajor(ui.java_preview, ui.draft.base), registered_java);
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
            .version => i18n.t().instances.wizard_step_version,
            .loader => i18n.t().instances.wizard_step_loader,
            .confirm => i18n.t().instances.wizard_step_confirm,
        }, .{});
        title.deinit();
    }
    drawWizardFooter(ui, doc, footer_locked);
    if (!taskFailureOwned(ui) and ui.failure != null) {
        const validation = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .gravity_y = 1, .padding = R.all(0), .margin = R.all(0), .background = false });
        alertFormFailure(ui);
        validation.deinit();
    }
    switch (ui.wizard.step) {
        .version => {
            {
                const filters = dvui.flexbox(@src(), .{ .justify_content = .start }, .{ .tag = "instance-version-filters", .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = .{ .h = theme.spacing.detail_gap }, .background = false });
                defer filters.deinit();
                const compact = filters.data().contentRect().w < 360;
                const inst = i18n.t().instances;
                const short_labels = [_][]const u8{ inst.filter_release_short, inst.filter_snapshot_short, inst.filter_old_short };
                const full_labels = [_][]const u8{ inst.filter_release, inst.filter_snapshot, inst.filter_old };
                const filter_geometry = theme.filterGeometry(@max(0, filters.data().contentRect().w - metrics.loading_diameter), if (compact) &short_labels else &full_labels);
                inline for (.{ VersionFilter.release, VersionFilter.snapshot, VersionFilter.old }, .{ inst.filter_release, inst.filter_snapshot, inst.filter_old }, .{ inst.filter_release_short, inst.filter_snapshot_short, inst.filter_old_short }) |filter, label, short_label| {
                    if (wizardTab(@src(), if (compact) short_label else label, "instance-version-filter-" ++ @tagName(filter), ui.wizard.filter == filter, !locked, filter_geometry.padding_x, filter_geometry.gap)) ui.wizard.filter = filter;
                }
                wizardLoading(@src(), "instance-version-loading", i18n.t().instances.loading_versions, catalogue.phase == .loading);
            }
            wizardSearch(@src(), i18n.t().instances.search_versions, "instance-version-search", &ui.wizard.search, !locked);
            const scroll = components.scrollArea(@src(), .{ .horizontal = .none }, .{ .tag = "instance-wizard-version-list", .expand = .both, .background = false, .padding = R.all(0), .margin = R.all(0), .border = R.all(0) });
            defer scroll.deinit();
            if (catalogue.failure) |err| {
                components.text(@src(), i18n.fmt(i18n.t().instances.version_list_err_fmt, .{ .err = @errorName(err) }), theme.colors.muted);
                if (components.button(@src(), i18n.t().instances.retry, .{ .standalone = true, .enabled = !locked })) ui.catalogue_requested = true;
            }
            if (ui.wizard.filter == .old) for (catalogue.available) |version| {
                if (std.mem.startsWith(u8, version.kind, "old_") and !supportedMinecraft(version.id)) {
                    components.hint(@src(), i18n.t().instances.old_versions_hint);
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
            if (count == 0 and catalogue.phase != .loading) components.text(@src(), if (catalogue.available.len == 0) i18n.t().instances.no_versions_refresh else i18n.t().instances.no_matching_versions, theme.colors.muted);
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
                wizardLoading(@src(), "instance-loader-loading", i18n.t().instances.loading_loaders, matches and loaders.phase == .working);
            }
            wizardSearch(@src(), i18n.t().instances.search_loaders, "instance-loader-search", &ui.wizard.loader_search, !locked);
            const scroll = components.scrollArea(@src(), .{ .horizontal = .none }, .{ .tag = "instance-wizard-loader-list", .expand = .both, .background = false, .padding = R.all(0), .margin = R.all(0), .border = R.all(0) });
            defer scroll.deinit();
            if (matches) if (loaders.failure) |err| {
                if (err != error.NonPublicAddress) {
                    components.text(@src(), i18n.fmt(i18n.t().instances.loader_catalog_err_fmt, .{ .err = @errorName(err) }), theme.colors.muted);
                    if (components.button(@src(), i18n.t().instances.retry, .{ .standalone = true, .enabled = !locked })) {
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
            if (count == 0 and loaders.phase != .working) components.text(@src(), if (matches and loaders.entries.len != 0) i18n.t().instances.no_matching_versions else i18n.t().instances.no_loaders_vanilla_hint, theme.colors.muted);
        },
        .confirm => {
            const scroll = components.scrollArea(@src(), .{ .horizontal = .none }, .{ .tag = "instance-wizard-confirm-body", .expand = .both, .background = false, .padding = R.all(0), .margin = R.all(0), .border = R.all(0) });
            defer scroll.deinit();
            wizardName(ui, !locked);
            validateName(doc, text(&ui.draft.name), null) catch |err| components.text(@src(), switch (err) {
                error.DuplicateInstanceName => i18n.t().instances.err_duplicate_name,
                else => i18n.t().instances.err_invalid_name,
            }, theme.colors.danger);
            const summary_inset_y = if (dvui.windowRect().h < 480 or scroll.data().contentRect().w < 360) theme.spacing.panel_compact_padding else theme.spacing.panel_padding;
            {
                const summary = components.bentoPanel(@src(), .{
                    .tag = "instance-wizard-summary-card",
                    .padding = .{ .x = theme.spacing.panel_padding, .w = theme.spacing.panel_padding, .y = summary_inset_y, .h = summary_inset_y },
                    .margin = .{ .h = theme.spacing.group_gap },
                });
                defer summary.deinit();
                wizardSummary(@src(), "instance-wizard-summary-minecraft", fmt("Minecraft: {s}", .{ui.draft.base orelse ""}));
                wizardSummary(@src(), "instance-wizard-summary-loader", if (ui.draft.loader == .vanilla) i18n.t().instances.summary_loader_vanilla else i18n.fmt(i18n.t().instances.summary_loader_fmt, .{ .loader = loaderTitle(ui.draft.loader), .version = ui.draft.loader_version orelse "" }));
            }
            java_picker.draw(@src(), &ui.wizard.java_choice, ui.java_preview, ui.draft.base, registered_java, !locked, "instance-wizard");
            favorites_picker.draw(@src(), ui.allocator, &ui.wizard.favorites_choice, ui.favorites_store, ui.favorites_batch, ui.favorites_icons, ui.draft.base, ui.draft.loader, !locked, "instance-wizard");
            drawWizardSettings(ui, doc, !locked);
            options_sync_picker.draw(@src(), &ui.wizard.options_sync, doc, ui.game_presets, !locked, "instance-wizard");
        },
    }
}

fn wizardMemoryValid(draft: *const inst_state.Draft, doc: *const config.Document) bool {
    const min_memory = inst_state.parseMemory(text(&draft.min_memory)) catch return false;
    const max_memory = inst_state.parseMemory(text(&draft.memory)) catch return false;
    if (min_memory) |minimum| if (minimum > (max_memory orelse doc.settings.default_memory_mb)) return false;
    return true;
}

fn wizardSettingsCustomized(draft: *const inst_state.Draft) bool {
    return text(&draft.min_memory).len > 0 or
        text(&draft.memory).len > 0 or
        draft.debug_launch or
        (forge_wayland.shouldShowOption(draft.loader) and !draft.disable_forge_early_window);
}

fn wizardNumericEntry(src: std.builtin.SourceLocation, name: []const u8, tag: []const u8, buffer: []u8, enabled: bool) void {
    const label = dvui.textLayout(src, .{}, .{
        .tag = fmt("{s}-label", .{tag}),
        .role = .label,
        .tab_index = 0,
        .font = theme.bodyFont(),
        .expand = .horizontal,
        .max_size_content = .width(0),
        .background = false,
        .padding = R.all(0),
        .margin = .{ .h = settingsLabelGap() },
    });
    label.addText(name, .{});
    label.deinit();
    var input: dvui.TextEntryWidget = undefined;
    input.init(src, .{ .text = .{ .buffer = buffer } }, components.entryOptions(name, .{ .tag = tag, .gap_after = 0 }).override(.{
        .id_extra = 1,
        .tab_index = if (enabled) null else 0,
        .color_text = if (enabled) null else .{ .color = theme.colors.muted },
    }));
    defer theme.deinitEntry(&input);
    if (!enabled) if (input.data().accesskit_node()) |node| dvui.AccessKit.nodeSetDisabled(node);
    if (enabled) input.processEvents();
    if (enabled) input.filterIn("0123456789");
    theme.drawEntry(&input, false);
}

fn wizardToggleRow(src: std.builtin.SourceLocation, label_text: []const u8, tag: []const u8, value: *bool, enabled: bool) void {
    const row_height = @max(theme.sizing.switch_height, theme.bodyFont().lineHeight());
    var control: dvui.ButtonWidget = undefined;
    control.init(src, .{ .grayed = !enabled, .draw_focus = false }, .{
        .tag = tag,
        .label = .{ .text = label_text },
        .role = .ak_switch,
        .expand = .horizontal,
        .max_size_content = .width(0),
        .min_size_content = .{ .h = row_height },
        .padding = R.all(0),
        .border = R.all(0),
        .margin = R.all(0),
        .background = false,
        .tab_index = if (enabled) null else 0,
    });
    defer control.deinit();
    components.buttonState(&control, enabled, false);
    if (enabled and control.clicked()) value.* = !value.*;
    if (control.data().accesskit_node()) |node| dvui.AccessKit.nodeSetToggled(node, if (value.*) .ak_true else .ak_false);
    dvui.labelNoFmt(@src(), label_text, .{}, .{
        .tag = fmt("{s}-label", .{tag}),
        .font = theme.bodyFont(),
        .expand = .horizontal,
        .gravity_y = 0.5,
        .max_size_content = .width(0),
        .padding = R.all(0),
        .margin = .{ .w = theme.sizing.switch_width + theme.spacing.row_gap },
        .color_text = if (enabled) null else .{ .color = theme.colors.muted },
        .role = .none,
        .tab_index = 0,
    });
    const track = theme.surface.box(@src(), .{}, .{
        .tag = fmt("{s}-switch", .{tag}),
        .rect = .{ .x = @max(0, control.data().contentRect().w - theme.sizing.switch_width), .y = (row_height - theme.sizing.switch_height) / 2, .w = theme.sizing.switch_width, .h = theme.sizing.switch_height },
        .padding = R.all(0),
        .margin = R.all(0),
        .corners = .all(theme.sizing.switch_height / 2),
        .border = R.all(0),
        .background = true,
        .color_fill = .{ .color = if (value.*) theme.colors.accent else theme.colors.muted },
        .role = .none,
        .tab_index = 0,
    });
    const knob = theme.surface.box(@src(), .{}, .{
        .tag = fmt("{s}-knob", .{tag}),
        .rect = .{ .x = if (value.*) theme.sizing.switch_width - theme.sizing.switch_inset - theme.sizing.switch_knob else theme.sizing.switch_inset, .y = theme.sizing.switch_inset, .w = theme.sizing.switch_knob, .h = theme.sizing.switch_knob },
        .padding = R.all(0),
        .margin = R.all(0),
        .background = true,
        .border = R.all(0),
        .corners = .all(theme.sizing.switch_knob / 2),
        .color_fill = .{ .color = theme.colors.foreground },
        .role = .none,
        .tab_index = 0,
    });
    knob.deinit();
    track.deinit();
}

fn drawWizardSettings(ui: *Ui, doc: *const config.Document, enabled: bool) void {
    const title = if (wizardSettingsCustomized(&ui.draft)) i18n.t().instances.wizard_settings_customized else i18n.t().instances.wizard_settings;
    const panel = components.disclosurePanel(@src(), "instance-wizard-settings", title, &ui.wizard.settings_expanded, .{
        .tag = "instance-wizard-settings-panel",
        .margin = .{ .h = theme.spacing.group_gap },
    });
    defer panel.deinit();
    if (!ui.wizard.settings_expanded) return;

    const side_by_side = panel.data().contentRect().w >= 360;
    {
        const fields = dvui.box(@src(), .{ .dir = if (side_by_side) .horizontal else .vertical, .equal_space = side_by_side }, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = .{ .h = theme.spacing.row_gap },
            .background = false,
        });
        defer fields.deinit();
        {
            const field = dvui.box(@src(), .{}, .{
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = R.all(0),
                .margin = if (side_by_side) .{ .w = theme.spacing.field_gap / 2 } else .{ .h = theme.spacing.field_gap },
                .background = false,
            });
            defer field.deinit();
            wizardNumericEntry(@src(), i18n.t().instances.min_memory, "instance-wizard-min-memory", &ui.draft.min_memory, enabled);
        }
        {
            const field = dvui.box(@src(), .{}, .{
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = R.all(0),
                .margin = .{ .x = if (side_by_side) theme.spacing.field_gap / 2 else 0 },
                .background = false,
            });
            defer field.deinit();
            wizardNumericEntry(@src(), i18n.t().instances.max_memory, "instance-wizard-max-memory", &ui.draft.memory, enabled);
        }
    }
    if (!wizardMemoryValid(&ui.draft, doc)) {
        components.textBlock(@src(), i18n.t().instances.err_invalid_memory, .{
            .font = theme.captionFont(),
            .color_text = .{ .color = theme.colors.danger },
            .margin = .{ .h = theme.spacing.field_gap },
        });
    } else {
        components.textBlock(@src(), i18n.fmt(i18n.t().instances.default_memory_hint_fmt, .{ .mb = doc.settings.default_memory_mb }), .{
            .font = theme.captionFont(),
            .color_text = .{ .color = theme.colors.muted },
            .margin = .{ .h = theme.spacing.field_gap },
        });
    }

    wizardToggleRow(@src(), i18n.t().instances.debug_launch, "instance-wizard-debug", &ui.draft.debug_launch, enabled);

    if (forge_wayland.shouldShowOption(ui.draft.loader)) {
        _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.field_gap) });
        wizardToggleRow(@src(), i18n.t().instances.disable_forge_early_window, "instance-wizard-forge-wayland", &ui.draft.disable_forge_early_window, enabled);
        components.textBlock(@src(), i18n.t().instances.disable_forge_early_window_desc, .{
            .font = theme.captionFont(),
            .color_text = .{ .color = theme.colors.muted },
            .margin = .{ .y = theme.spacing.detail_gap },
        });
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
