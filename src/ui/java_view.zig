const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const java = @import("../application/java_manager.zig");
const java_runtime = @import("../core/java_runtime.zig");
const download = @import("../application/java_download_controller.zig");
const worlds_manager = @import("../application/worlds_manager.zig");
const theme = @import("theme.zig");
const components = @import("components.zig");
const download_view = @import("java_download_view.zig");
const file_picker = @import("file_picker.zig");
const i18n = @import("i18n.zig");
const R = dvui.Rect;

const Command = union(enum) {
    search: []const u8,
    search_shallow: []const u8,
    browse_folder,
    open_folder: []const u8,
    cancel,
    cancel_search,
    remove: []const u8,
    forget: []const u8,
    hide: []const u8,
    unhide: []const u8,
    delete_files: []const u8,
    add: []const []const u8,

    fn deinit(self: Command, a: std.mem.Allocator) void {
        switch (self) {
            .search, .search_shallow, .open_folder, .remove, .forget, .hide, .unhide, .delete_files => |path| a.free(path),
            .cancel, .cancel_search, .browse_folder => {},
            .add => |paths| {
                for (paths) |path| a.free(path);
                a.free(paths);
            },
        }
    }
};

pub const Ui = struct {
    allocator: std.mem.Allocator,
    path_buffer: [4096]u8 = @splat(0),
    search_selection: []bool = &.{},
    selection_fingerprint: ?u64 = null,
    failure: ?anyerror = null,
    add_failure: ?anyerror = null,
    alerted_failure: ?anyerror = null,
    alerted_deletion_failure: ?anyerror = null,
    alerted_search_failure: ?anyerror = null,
    alerted_add_failure: ?anyerror = null,
    acquisition_open: bool = true,
    acquisition_mode: enum { download, local } = .download,
    search_started: bool = false,
    download_requested: bool = false,
    requested_major: u32 = 21,
    search_queued: bool = false,
    commands: std.ArrayList(Command) = .empty,
    selected_path: ?[]const u8 = null,
    selected_exists: ?bool = null,
    selected_exists_hash: u64 = 0,
    delete_confirmation: ?[]const u8 = null,
    show_hidden: bool = false,
    interactive: bool = true,
    download_controller: ?*download.Controller = null,
    picker_service: ?*file_picker.Service = null,
    picker_ticket: ?file_picker.Ticket = null,
    picker_path_snapshot: [4096]u8 = @splat(0),
    picker_path_changed: bool = false,

    pub fn init(a: std.mem.Allocator) Ui {
        return .{ .allocator = a };
    }

    pub fn deinit(self: *Ui) void {
        discardPicker(self);
        for (self.commands.items) |command| command.deinit(self.allocator);
        self.commands.deinit(self.allocator);
        self.allocator.free(self.search_selection);
        if (self.selected_path) |path| self.allocator.free(path);
        if (self.delete_confirmation) |path| self.allocator.free(path);
        self.* = undefined;
    }

    fn resetSearch(self: *Ui) void {
        self.clearSelection();
        self.add_failure = null;
    }

    fn enqueue(self: *Ui, command: Command) !void {
        errdefer command.deinit(self.allocator);
        try self.commands.append(self.allocator, command);
    }

    fn queuePath(self: *Ui, path: []const u8, searching: bool) !void {
        if (searching) discardPicker(self);
        const owned = try self.allocator.dupe(u8, path);
        try self.enqueue(if (searching) .{ .search = owned } else .{ .remove = owned });
    }

    fn queueShallowSearch(self: *Ui, path: []const u8) !void {
        const owned = try self.allocator.dupe(u8, path);
        try self.enqueue(.{ .search_shallow = owned });
    }

    fn queueOpenFolder(self: *Ui, path: []const u8) !void {
        const owned = try self.allocator.dupe(u8, path);
        try self.enqueue(.{ .open_folder = owned });
    }

    fn selectPath(self: *Ui, path: []const u8) !void {
        const owned = try self.allocator.dupe(u8, path);
        if (self.selected_path) |old| self.allocator.free(old);
        self.selected_path = owned;
        self.selected_exists = null;
        self.selected_exists_hash = 0;
    }
    fn queueManagement(self: *Ui, path: []const u8, kind: enum { hide, unhide, delete_files }) !void {
        const owned = try self.allocator.dupe(u8, path);
        try self.enqueue(switch (kind) {
            .hide => .{ .hide = owned },
            .unhide => .{ .unhide = owned },
            .delete_files => .{ .delete_files = owned },
        });
    }
    fn clearSelection(self: *Ui) void {
        self.allocator.free(self.search_selection);
        self.search_selection = &.{};
        self.selection_fingerprint = null;
    }

    fn syncSelection(self: *Ui, results: []const java.Runtime) !void {
        return self.syncSelectionWithDefault(results, false);
    }

    fn syncSelectionWithDefault(self: *Ui, results: []const java.Runtime, default_selected: bool) !void {
        var hash = std.hash.Wyhash.init(0);
        for (results) |runtime| {
            hash.update(std.mem.asBytes(&runtime.path.len));
            hash.update(runtime.path);
            hash.update(std.mem.asBytes(&runtime.major));
            hash.update(std.mem.asBytes(&runtime.vendor.len));
            hash.update(runtime.vendor);
        }
        const fingerprint = hash.final();
        if (self.selection_fingerprint == fingerprint and self.search_selection.len == results.len) return;
        const flags = try self.allocator.alloc(bool, results.len);
        @memset(flags, default_selected);
        self.clearSelection();
        self.search_selection = flags;
        self.selection_fingerprint = fingerprint;
    }

    fn queueSelected(self: *Ui, results: []const java.Runtime) !void {
        const count = self.selectedCount();
        if (count == 0 or results.len != self.search_selection.len) return;
        const paths = try self.allocator.alloc([]const u8, count);
        var copied: usize = 0;
        errdefer {
            for (paths[0..copied]) |path| self.allocator.free(path);
            self.allocator.free(paths);
        }
        for (results, self.search_selection) |runtime, selected| {
            if (!selected) continue;
            paths[copied] = try self.allocator.dupe(u8, runtime.path);
            copied += 1;
        }
        // Ownership transfers only after append succeeds.
        try self.commands.append(self.allocator, .{ .add = paths });
    }

    fn selectedCount(self: *const Ui) usize {
        var count: usize = 0;
        for (self.search_selection) |selected| count += @intFromBool(selected);
        return count;
    }
};

pub fn hasModal(ui: *const Ui) bool {
    return ui.delete_confirmation != null;
}

fn gap(src: std.builtin.SourceLocation, height: f32) void {
    _ = dvui.spacer(src, .{ .min_size_content = .{ .h = height } });
}

const frameFmt = components.fmt;

fn displayName(runtime: java.Runtime) []const u8 {
    var buf: [64]u8 = undefined;
    return frameFmt("{s}", .{java_runtime.displayName(&buf, runtime.vendor, runtime.major)});
}

fn failureMessage(err: anyerror) []const u8 {
    const shared = @import("error_text.zig");
    return switch (err) {
        error.PathEnvironmentMissing => i18n.t().java.err_path_missing,
        error.InvalidSearchPath, error.InvalidJavaSearchPath, error.InvalidJavaPath => i18n.t().java.err_invalid_search_path,
        error.JavaSearchPathTooLong => i18n.t().java.err_path_too_long,
        error.SearchLimitExceeded => i18n.t().java.err_search_limit,
        error.SearchTimedOut => i18n.t().java.err_search_timeout,
        error.FileNotFound => i18n.t().java.err_not_found,
        error.JavaNotRegistered => i18n.t().java.err_not_registered,
        error.JavaNotHidden => i18n.t().java.err_not_hidden,
        error.JavaHidden => i18n.t().java.err_hidden,
        error.JavaNotInSearchResults => i18n.t().java.err_not_in_results,
        error.TooManyRuntimes, error.TooManyHiddenRuntimes, error.TooManyJavaPaths => i18n.t().java.err_too_many,
        error.JavaDeleteUnavailable => i18n.t().java.err_delete_unavailable,
        error.UnsafePath => i18n.t().java.err_unsafe_path,
        else => shared.common(err) orelse shared.formatFallback(dvui.currentWindow().arena(), err),
    };
}

pub fn setDownloadController(ui: *Ui, controller: *download.Controller) void {
    ui.download_controller = controller;
}

/// Discard commands when a launch/pack operation acquired the Java use lease.
pub fn discardCommands(ui: *Ui) void {
    discardPicker(ui);
    for (ui.commands.items) |command| command.deinit(ui.allocator);
    ui.commands.clearRetainingCapacity();
    ui.search_queued = false;
}

fn discardPickerReceipt(ui: *Ui) void {
    if (ui.picker_ticket) |ticket| if (ui.picker_service) |service| service.discard(ticket);
    ui.picker_ticket = null;
    ui.picker_path_changed = false;
}

/// Call before syncing receipts when navigating away from the Java page.
pub fn discardPicker(ui: *Ui) void {
    discardPickerReceipt(ui);
    var index: usize = 0;
    while (index < ui.commands.items.len) {
        if (ui.commands.items[index] == .browse_folder) {
            _ = ui.commands.orderedRemove(index);
        } else index += 1;
    }
}

fn requestPicker(ui: *Ui) void {
    if (ui.picker_ticket != null or !ui.acquisition_open or ui.acquisition_mode != .local or !ui.interactive or hasModal(ui)) return;
    const service = ui.picker_service orelse return;
    ui.picker_path_snapshot = ui.path_buffer;
    const ticket = service.request(.{ .kind = .folder, .title = i18n.t().java.picker_title, .default_path = std.mem.sliceTo(&ui.path_buffer, 0) }) catch |err| {
        ui.failure = err;
        return;
    };
    ui.picker_ticket = ticket;
    ui.picker_path_changed = false;
    ui.failure = null;
}

fn applyPickerResult(ui: *Ui, result: *const file_picker.Result) void {
    if (ui.picker_path_changed or !std.mem.eql(u8, std.mem.sliceTo(&ui.path_buffer, 0), std.mem.sliceTo(&ui.picker_path_snapshot, 0))) return;
    if (result.failure) |err| {
        ui.failure = err;
        return;
    }
    const path = result.path orelse return;
    if (path.len >= ui.path_buffer.len) {
        ui.failure = error.JavaSearchPathTooLong;
        return;
    }
    @memset(&ui.path_buffer, 0);
    @memcpy(ui.path_buffer[0..path.len], path);
    ui.failure = null;
    ui.queueShallowSearch(path) catch |err| {
        ui.failure = err;
        return;
    };
    ui.search_queued = true;
    ui.resetSearch();
    ui.search_started = true;
}

/// App pumps the service and calls this after applying page navigation intents.
pub fn syncPicker(ui: *Ui) void {
    const ticket = ui.picker_ticket orelse return;
    const service = ui.picker_service orelse return;
    if (!ui.acquisition_open or ui.acquisition_mode != .local or !ui.interactive or hasModal(ui) or ui.search_queued) {
        discardPickerReceipt(ui);
        return;
    }
    var result = service.take(ticket) orelse return;
    defer result.deinit();
    ui.picker_ticket = null;
    applyPickerResult(ui, &result);
    ui.picker_path_changed = false;
}

fn registered(manager: *const java.Manager, path: []const u8) bool {
    for (manager.allEntries()) |runtime| if (std.mem.eql(u8, runtime.path, path)) return true;
    return false;
}

fn managementRuntime(ui: *const Ui, manager: *const java.Manager) ?java.Runtime {
    const path = ui.selected_path orelse return null;
    for (manager.allEntries()) |runtime| if (std.mem.eql(u8, runtime.path, path)) return runtime;
    for (manager.hiddenEntries()) |runtime| if (std.mem.eql(u8, runtime.path, path)) return runtime;
    return null;
}

fn sidebarRow(ui: *Ui, runtime: java.Runtime, interactive: bool, last: bool) void {
    const row = dvui.box(@src(), .{}, .{ .id_extra = @as(usize, @truncate(std.hash.Wyhash.hash(0, runtime.path))), .expand = .horizontal, .padding = R.all(0), .margin = R.all(0) });
    defer row.deinit();
    const selected = !ui.acquisition_open and if (ui.selected_path) |path| std.mem.eql(u8, path, runtime.path) else false;
    const enabled = interactive and !hasModal(ui);
    const border = if (selected) theme.style.sizing.selected_border else theme.style.sizing.control_border;
    const title = displayName(runtime);
    const subtitle = runtime.vendor;
    const body_font = theme.bodyFont();
    const caption_font = theme.captionFont();
    const title_height = @max(theme.typography.body * theme.typography.body_line_height, body_font.textHeight());
    const subtitle_height = @max(theme.typography.caption * theme.typography.body_line_height, caption_font.textHeight());
    const detail_gap = theme.style.spacing.detail_gap;
    const content_height = title_height + detail_gap + subtitle_height;
    var control: dvui.ButtonWidget = undefined;
    control.init(@src(), .{ .grayed = !enabled, .draw_focus = enabled }, .{
        .label = .{ .text = frameFmt("{s} · {s}", .{ title, subtitle }) },
        .expand = .horizontal,
        .max_size_content = .width(0),
        .min_size_content = .height(content_height),
        .padding = R.all(theme.style.spacing.list_row_padding - border),
        .border = R.all(border),
        .corners = .all(theme.cardRadius()),
        .margin = .{ .h = if (last) 0 else theme.spacing.card_gap },
        .background = true,
        .color_border = .{ .color = if (selected) theme.colors.accent else theme.colors.outline },
        .color_fill = .{ .color = if (selected) theme.colors.selected_surface else theme.colors.sidebar },
        .color_fill_hover = .{ .color = if (enabled or selected) theme.colors.selected_surface else theme.colors.sidebar },
        .color_fill_press = .{ .color = if (enabled) theme.colors.pressed_surface else if (selected) theme.colors.selected_surface else theme.colors.sidebar },
        .tab_index = if (enabled) null else 0,
    });
    defer control.deinit();
    if (control.data().accesskit_node()) |node| dvui.AccessKit.nodeSetSelected(node, selected);
    components.buttonState(&control, enabled, false);
    const width = control.data().contentRect().w;
    dvui.labelNoFmt(@src(), title, .{ .ellipsize = true, .align_y = 0.5 }, control.style().override(.{ .font = body_font, .rect = .{ .x = 0, .y = 0, .w = width, .h = title_height }, .padding = R.all(0), .margin = R.all(0), .background = false, .color_text = .{ .color = if (!enabled) theme.colors.muted else if (selected) theme.colors.selected_text else theme.colors.foreground }, .role = .none, .tab_index = 0 }));
    dvui.labelNoFmt(@src(), subtitle, .{ .ellipsize = true, .align_y = 0.5 }, control.style().override(.{ .font = caption_font, .rect = .{ .x = 0, .y = title_height + detail_gap, .w = width, .h = subtitle_height }, .padding = R.all(0), .margin = R.all(0), .background = false, .color_text = .{ .color = theme.colors.muted }, .role = .none, .tab_index = 0 }));
    components.tooltip(@src(), control.data().id, control.data().borderRectScale().r, frameFmt("{s}\n{s}\n{s}", .{ title, subtitle, runtime.path }));
    if (enabled and control.clicked()) {
        ui.selectPath(runtime.path) catch |err| {
            ui.failure = err;
            return;
        };
        discardPicker(ui);
        ui.acquisition_open = false;
    }
}

pub fn drawSidebar(ui: *Ui, manager: *java.Manager, interactive: bool) void {
    ui.interactive = interactive;
    if (components.sidebarAction(@src(), "acquire-java", i18n.t().java.acquire_java, .{ .icon = dvui.entypo.plus, .selected = ui.acquisition_open or managementRuntime(ui, manager) == null, .enabled = interactive and !hasModal(ui), .gap_after = 0 })) ui.acquisition_open = true;
    const list = components.scrollBody(@src());
    defer list.deinit();
    components.section(@src(), i18n.t().java.registered_section);
    if (manager.entries().len == 0) components.emptyState(@src(), i18n.t().java.empty);
    const entries = manager.entries();
    for (entries, 0..) |runtime, index| sidebarRow(ui, runtime, interactive, index + 1 == entries.len);
    const hidden = manager.hiddenEntries();
    if (hidden.len != 0) {
        gap(@src(), theme.spacing.section_gap);
        if (components.sidebarItem(@src(), "hidden-java", i18n.fmt(i18n.t().java.hidden_group, .{ .count = hidden.len }), .{ .icon = if (ui.show_hidden) dvui.entypo.chevron_down else dvui.entypo.chevron_right, .enabled = !hasModal(ui), .gap_after = if (ui.show_hidden) theme.spacing.section_label_gap else 0 })) ui.show_hidden = !ui.show_hidden;
        if (ui.show_hidden) for (hidden, 0..) |runtime, index| sidebarRow(ui, runtime, interactive, index + 1 == hidden.len);
    }
}

pub fn drawPage(ui: *Ui, manager: *java.Manager, download_ui: *download_view.Ui, controller: *download.Controller) void {
    const runtime = managementRuntime(ui, manager);
    if (runtime == null) ui.acquisition_open = true;
    const acquiring = ui.acquisition_open or runtime == null;
    const deletion = controller.ownedDeleteSnapshot();
    const enabled = ui.interactive and !hasModal(ui) and deletion.phase != .running;
    if (!acquiring) {
        components.title(@src(), displayName(runtime.?));
        gap(@src(), theme.spacing.row_gap);
    }
    var download_action: download_view.Action = .none;
    var search_action: SearchAction = .none;
    if (acquiring) {
        const methods = components.toolbar(@src());
        defer methods.deinit();
        if (components.button(@src(), i18n.t().java.tab_download, .{ .standalone = true, .primary = ui.acquisition_mode == .download, .enabled = ui.interactive and !hasModal(ui), .tag = "java-acquire-download" })) {
            discardPicker(ui);
            ui.acquisition_mode = .download;
        }
        if (components.button(@src(), i18n.t().java.tab_local, .{ .standalone = true, .primary = ui.acquisition_mode == .local, .enabled = ui.interactive and !hasModal(ui), .tag = "java-acquire-local" })) ui.acquisition_mode = .local;
    }
    if (acquiring) {
        const actions = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 1, .padding = R.all(0), .margin = .{ .y = theme.spacing.footer_gap }, .tag = "java-actions" });
        defer actions.deinit();
        switch (ui.acquisition_mode) {
            .download => download_action = download_view.drawActions(download_ui, controller, enabled),
            .local => search_action = drawSearchActions(ui, manager, enabled),
        }
    } else {
        const actions = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 1, .padding = R.all(0), .margin = .{ .y = theme.spacing.footer_gap }, .background = false, .tag = "java-actions" });
        defer actions.deinit();
        const selected = runtime.?;
        const hidden = manager.isHidden(selected.path);
        const is_registered = registered(manager, selected.path);
        if (components.button(@src(), i18n.t().java.open_folder, .{ .standalone = true, .enabled = enabled, .placement = .footer, .tag = "java-open-folder" })) ui.queueOpenFolder(selected.path) catch |err| {
            ui.failure = err;
        };
        const right = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .none, .gravity_x = 1, .padding = R.all(0), .margin = R.all(0), .background = false });
        defer right.deinit();
        if ((hidden or is_registered) and components.button(@src(), if (hidden) i18n.t().java.unhide else i18n.t().java.hide, .{ .standalone = true, .enabled = enabled, .placement = .footer })) ui.queueManagement(selected.path, if (hidden) .unhide else .hide) catch |err| {
            ui.failure = err;
        };
        if ((hidden or is_registered) and is_registered) _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
        if (is_registered and components.button(@src(), i18n.t().java.remove, .{ .standalone = true, .enabled = enabled, .destructive = true, .placement = .footer, .tag = "java-remove" })) ui.queuePath(selected.path, false) catch |err| {
            ui.failure = err;
        };
    }
    const body = dvui.box(@src(), .{}, .{ .id_extra = if (acquiring) @as(usize, @backingInt(ui.acquisition_mode)) + 1 else @as(usize, @truncate(std.hash.Wyhash.hash(3, runtime.?.path))), .expand = .both, .padding = R.all(0), .margin = R.all(0) });
    defer body.deinit();
    const page = components.scrollBody(@src());
    defer page.deinit();
    if (components.shouldAlert(ui.failure, &ui.alerted_failure)) |err| components.alert(@src(), i18n.t().java.op_failed_title, failureMessage(err));
    if (!ui.interactive) components.text(@src(), i18n.t().java.busy_hint, theme.colors.muted);
    if (deletion.phase == .running) {
        components.text(@src(), i18n.t().java.deleting_hint, theme.colors.muted);
        if (components.button(@src(), i18n.t().java.cancel_delete, .{ .standalone = true, .enabled = ui.interactive })) ui.enqueue(.cancel) catch |err| {
            ui.failure = err;
        };
    } else if (deletion.failure != null) {
        if (components.shouldAlert(deletion.failure, &ui.alerted_deletion_failure)) |err| components.alert(@src(), i18n.t().java.delete_incomplete_title, failureMessage(err));
        if (deletion.files_deleted) components.text(@src(), i18n.t().java.delete_files_gone_save_failed, theme.colors.warning);
    } else if (deletion.phase == .complete) {
        components.text(@src(), i18n.t().java.removed_hint, theme.colors.muted);
    } else if (deletion.phase == .canceled) {
        components.text(@src(), i18n.t().java.delete_canceled_hint, theme.colors.warning);
    }
    if (acquiring) {
        switch (ui.acquisition_mode) {
            .download => {
                download_view.drawInline(download_ui, controller, enabled);
                download_view.applyAction(download_ui, download_action);
            },
            .local => {
                drawSearch(ui, manager, enabled);
                applySearchAction(ui, manager, search_action);
            },
        }
        return;
    }
    const compact = dvui.windowRect().h < theme.style.layout.compact_height;
    const panel = components.formPanel(@src(), .{ .tag = "java-runtime-detail", .compact = compact });
    defer panel.deinit();
    const selected = runtime.?;
    const path_hash = std.hash.Wyhash.hash(0, selected.path);
    if (ui.selected_exists == null or ui.selected_exists_hash != path_hash) {
        ui.selected_exists = manager.runtimeExists(selected.path);
        ui.selected_exists_hash = path_hash;
    }
    components.fieldLabel(@src(), i18n.t().java.vendor);
    components.text(@src(), selected.vendor, theme.colors.foreground);
    gap(@src(), if (compact) theme.spacing.detail_gap else theme.spacing.row_gap);
    components.fieldLabel(@src(), i18n.t().java.path);
    components.hint(@src(), selected.path);
    if (ui.selected_exists == false) {
        gap(@src(), if (compact) theme.spacing.detail_gap else theme.spacing.row_gap);
        components.text(@src(), i18n.t().java.missing_path_warning, theme.colors.warning);
    }
    if (manager.isHidden(selected.path)) {
        gap(@src(), if (compact) theme.spacing.detail_gap else theme.spacing.row_gap);
        components.text(@src(), i18n.t().java.hidden_status, theme.colors.muted);
    }
}

const SearchAction = enum { none, search, cancel, add };

fn drawSearchActions(ui: *Ui, manager: *java.Manager, enabled: bool) SearchAction {
    const busy = ui.search_queued or manager.isSearching();
    if (!busy and ui.search_started) {
        ui.syncSelectionWithDefault(manager.searchResults(), true) catch |err| {
            ui.failure = err;
            return .none;
        };
        for (manager.searchResults(), 0..) |runtime, index| {
            if (registered(manager, runtime.path)) ui.search_selection[index] = false;
        }
    }
    const compact = dvui.parentGet().data().contentRect().w < 400;
    if (!busy and ui.search_started and manager.searchResults().len != 0) {
        if (components.button(@src(), if (compact) i18n.t().java.add_selected_compact else i18n.t().java.add_selected, .{ .standalone = true, .enabled = enabled and ui.selectedCount() != 0, .min_width = 0, .placement = .footer, .tag = "java-search-add", .tooltip = i18n.t().java.add_selected })) return .add;
    }
    if (components.button(@src(), if (busy) i18n.t().java.cancel_search else if (compact) i18n.t().java.search_compact else i18n.t().java.search_local, .{ .standalone = true, .enabled = enabled and (!busy or !ui.search_queued), .primary = !busy, .min_width = 0, .gravity_x = 1, .placement = .footer, .tag = "java-search-start", .tooltip = if (busy) i18n.t().java.cancel_search else i18n.t().java.search_local })) return if (busy) .cancel else .search;
    return .none;
}

// Footer buttons reserve space first; read drafts after their widgets process input.
fn applySearchAction(ui: *Ui, manager: *java.Manager, action: SearchAction) void {
    switch (action) {
        .none => {},
        .cancel => ui.enqueue(.cancel_search) catch |err| {
            ui.failure = err;
        },
        .search => {
            ui.queuePath(std.mem.sliceTo(&ui.path_buffer, 0), true) catch |err| {
                ui.failure = err;
                return;
            };
            ui.search_queued = true;
            ui.resetSearch();
            ui.search_started = true;
            ui.failure = null;
        },
        .add => ui.queueSelected(manager.searchResults()) catch |err| {
            ui.add_failure = err;
        },
    }
}

fn clearDeleteConfirmation(ui: *Ui) void {
    if (ui.delete_confirmation) |path| ui.allocator.free(path);
    ui.delete_confirmation = null;
}

fn drawDeleteConfirmation(ui: *Ui) void {
    const path = ui.delete_confirmation orelse return;
    var open = true;
    {
        const modal = components.modalWithClose(@src(), i18n.t().java.delete_modal_title, theme.style.dialogs.java_delete_height, &open);
        defer modal.deinit();
        // Reserve all actions before allowing the information to fill the remainder.
        {
            const actions = components.modalActions(@src(), 3);
            defer actions.deinit();
            if (actions.action(@src(), 0, i18n.t().java.remove_entry_only, .{ .enabled = ui.interactive })) {
                const owned = ui.allocator.dupe(u8, path) catch |err| {
                    ui.failure = err;
                    return;
                };
                ui.enqueue(.{ .forget = owned }) catch |err| {
                    ui.failure = err;
                    return;
                };
                open = false;
            }
            if (actions.action(@src(), 1, i18n.t().java.delete_files, .{ .enabled = ui.interactive, .primary = true, .destructive = true })) {
                ui.queueManagement(path, .delete_files) catch |err| {
                    ui.failure = err;
                    return;
                };
                open = false;
            }
            if (actions.action(@src(), 2, i18n.t().common.cancel, .{})) open = false;
        }
        const information = components.scrollBody(@src());
        defer information.deinit();
        const confirmation = components.modalSection(@src(), .{ .min_height = 172, .gap_after = 0, .tag = "java-delete-information" });
        defer confirmation.deinit();
        components.text(@src(), path, theme.colors.muted);
        gap(@src(), theme.spacing.card_gap);
        components.text(@src(), i18n.t().java.delete_modal_warning, theme.colors.muted);
    }
    if (!open) clearDeleteConfirmation(ui);
}

pub fn drawModal(ui: *Ui) void {
    drawDeleteConfirmation(ui);
}

fn drawSearch(ui: *Ui, manager: *java.Manager, enabled: bool) void {
    const busy = ui.search_queued or manager.isSearching();
    if (busy) discardPicker(ui);
    {
        const panel = components.formPanel(@src(), .{ .tag = "java-search-form" });
        defer panel.deinit();
        components.fieldLabel(@src(), i18n.t().java.search_path);
        const input_row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = R.all(0), .background = false });
        defer input_row.deinit();
        {
            var entry: dvui.TextEntryWidget = undefined;
            entry.init(@src(), .{ .text = .{ .buffer = &ui.path_buffer } }, components.entryOptions(i18n.t().java.search_path, .{ .tag = "java-search-path", .gap_after = 0 }).override(.{ .expand = .horizontal, .max_size_content = .width(0), .margin = R.all(0) }));
            entry.processEvents();
            theme.drawEntry(&entry, false);
            if (entry.text_changed and ui.picker_ticket != null) ui.picker_path_changed = true;
            const placeholder = components.EntryPlaceholder.capture(&entry, false);
            theme.deinitEntry(&entry);
            placeholder.draw(@src(), i18n.t().java.search_path_placeholder);
        }
        if (ui.picker_service) |service| {
            _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
            if (components.button(@src(), i18n.t().java.browse_folder, .{ .enabled = enabled and !busy and ui.picker_ticket == null and !service.isBusy(), .placement = .footer, .tag = "java-search-browse" })) ui.enqueue(.browse_folder) catch |err| {
                ui.failure = err;
            };
        }
    }
    if (!ui.search_started and !busy) return;
    if (busy or ui.search_queued) {
        components.text(@src(), i18n.t().java.searching, theme.colors.muted);
        return;
    }
    if (components.shouldAlert(manager.searchFailure(), &ui.alerted_search_failure)) |err| components.alert(@src(), i18n.t().java.search_failed_title, failureMessage(err));
    if (manager.searchFailure() != null) return;
    const results = manager.searchResults();
    ui.syncSelectionWithDefault(results, true) catch |err| {
        ui.failure = err;
        return;
    };
    if (results.len == 0) components.emptyState(@src(), i18n.t().java.no_results);
    if (results.len != 0) {
        const list = dvui.box(@src(), .{}, .{ .expand = .horizontal, .padding = R.all(0), .margin = .{ .y = theme.spacing.card_gap }, .background = false });
        defer list.deinit();
        for (results, 0..) |result, index| {
            const is_reg = registered(manager, result.path);
            if (is_reg) ui.search_selection[index] = false;
            const checked = !is_reg and ui.search_selection[index];
            const id_extra = @as(usize, @truncate(std.hash.Wyhash.hash(0, result.path)));
            const title = displayName(result);
            const meta = result.vendor;
            const border = if (checked) theme.style.sizing.selected_border else theme.style.sizing.control_border;
            const body_font = theme.bodyFont();
            const caption_font = theme.captionFont();
            const line1_h = @max(theme.typography.body * theme.typography.body_line_height, body_font.textHeight());
            const line2_h = @max(theme.typography.caption * theme.typography.body_line_height, caption_font.textHeight());
            const content_h = line1_h + theme.spacing.detail_gap + line2_h;
            var card: dvui.ButtonWidget = undefined;
            card.init(@src(), .{ .grayed = !enabled or is_reg, .draw_focus = enabled and !is_reg }, .{
                .id_extra = id_extra,
                .label = .{ .text = frameFmt("{s} · {s}", .{ title, result.path }) },
                .expand = .horizontal,
                .max_size_content = .width(0),
                .min_size_content = .height(content_h),
                .padding = .{ .x = theme.spacing.panel_compact_padding - border, .w = theme.spacing.panel_compact_padding - border, .y = theme.spacing.list_row_padding - border, .h = theme.spacing.list_row_padding - border },
                .border = R.all(border),
                .corners = .all(theme.cardRadius()),
                .margin = .{ .h = if (index + 1 == results.len) 0 else theme.spacing.card_gap },
                .background = true,
                .color_border = .{ .color = if (checked) theme.colors.accent else theme.colors.outline },
                .color_fill = .{ .color = theme.panelColor(if (checked) theme.colors.selected_surface else theme.colors.surface) },
                .color_fill_hover = .{ .color = theme.panelColor(if (enabled and !is_reg) theme.colors.selected_surface else theme.colors.surface) },
                .color_fill_press = .{ .color = theme.panelColor(if (enabled and !is_reg) theme.colors.pressed_surface else theme.colors.surface) },
                .tab_index = if (enabled and !is_reg) null else 0,
            });
            defer card.deinit();
            components.buttonState(&card, enabled and !is_reg, false);
            const row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = R.all(0), .background = false });
            {
                defer row.deinit();
                const info = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .gravity_y = 0.5, .padding = R.all(0), .margin = R.all(0), .background = false });
                {
                    defer info.deinit();
                    const top = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = .{ .h = theme.spacing.detail_gap }, .background = false });
                    {
                        defer top.deinit();
                        dvui.labelNoFmt(@src(), title, .{}, .{ .font = body_font, .color_text = .{ .color = if (is_reg) theme.colors.muted else theme.colors.foreground }, .padding = R.all(0), .margin = .{ .w = theme.spacing.row_gap }, .background = false, .role = .none, .tab_index = 0 });
                        dvui.labelNoFmt(@src(), meta, .{ .ellipsize = true, .align_y = 0.5 }, .{ .font = caption_font, .color_text = .{ .color = theme.colors.muted }, .expand = .horizontal, .max_size_content = .width(0), .gravity_y = 0.5, .padding = R.all(0), .margin = R.all(0), .background = false, .role = .none, .tab_index = 0 });
                    }
                    dvui.labelNoFmt(@src(), result.path, .{ .ellipsize = true }, .{ .font = caption_font, .color_text = .{ .color = theme.colors.muted }, .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = R.all(0), .background = false, .role = .none, .tab_index = 0 });
                }
                _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.card_gap) });
                if (is_reg) {
                    dvui.labelNoFmt(@src(), i18n.t().java.registered_badge, .{}, .{ .font = caption_font, .color_text = .{ .color = theme.colors.muted }, .gravity_y = 0.5, .padding = R.all(0), .margin = R.all(0), .background = false, .role = .none, .tab_index = 0 });
                } else {
                    components.selectionCheck(@src(), .{ .selected = checked, .enabled = enabled, .gap = 0, .gravity_y = 0.5 });
                }
            }
            components.tooltip(@src(), card.data().id, card.data().borderRectScale().r, frameFmt("{s} · {s}\n{s}", .{ title, meta, result.path }));
            if (enabled and !is_reg and card.clicked()) ui.search_selection[index] = !ui.search_selection[index];
        }
    }
    if (components.shouldAlert(ui.add_failure, &ui.alerted_add_failure)) |err| components.alert(@src(), i18n.t().java.add_failed_title, failureMessage(err));
}

// Call only after the parent's entire draw, including floating widgets, is closed.
pub fn finish(ui: *Ui, manager: *java.Manager) void {
    for (ui.commands.items) |command| {
        if (!ui.interactive and command != .cancel) continue;
        switch (command) {
            .browse_folder => if (!manager.isSearching() and !ui.search_queued) requestPicker(ui),
            .search => |path| {
                discardPickerReceipt(ui);
                ui.failure = null;
                manager.search(path) catch |err| {
                    ui.failure = err;
                };
                ui.search_queued = false;
            },
            .search_shallow => |path| {
                discardPickerReceipt(ui);
                ui.failure = null;
                manager.searchShallow(path) catch |err| {
                    ui.failure = err;
                };
                ui.search_queued = false;
            },
            .open_folder => |path| {
                ui.failure = null;
                const folder = java_runtime.runtimeFolderPath(path);
                const uri = worlds_manager.fileUri(ui.allocator, folder, if (builtin.os.tag == .windows) .windows else .posix) catch |err| {
                    ui.failure = err;
                    continue;
                };
                defer ui.allocator.free(uri);
                dvui.currentWindow().backend.openURL(uri, true) catch |err| {
                    ui.failure = err;
                };
            },
            .cancel_search => {
                manager.cancelSearch();
                ui.search_queued = false;
                ui.search_started = false;
                ui.clearSelection();
            },
            .cancel => {
                discardPickerReceipt(ui);
                manager.cancelSearch();
                if (ui.download_controller) |controller| controller.cancel();
            },
            .remove => |path| {
                ui.failure = null;
                var owned = false;
                if (ui.download_controller) |controller| {
                    if (controller.checkOwnedStorage(path)) |_| {
                        owned = true;
                    } else |_| {}
                }
                if (owned) {
                    const copy = ui.allocator.dupe(u8, path) catch |err| {
                        ui.failure = err;
                        continue;
                    };
                    clearDeleteConfirmation(ui);
                    ui.delete_confirmation = copy;
                } else manager.forget(path) catch |err| {
                    ui.failure = err;
                };
            },
            .forget => |path| {
                ui.failure = null;
                manager.forget(path) catch |err| {
                    ui.failure = err;
                };
            },
            .hide => |path| {
                ui.failure = null;
                manager.hide(path) catch |err| {
                    ui.failure = err;
                };
            },
            .unhide => |path| {
                ui.failure = null;
                manager.unhide(path) catch |err| {
                    ui.failure = err;
                };
            },
            .delete_files => |path| {
                ui.failure = null;
                const controller = ui.download_controller orelse {
                    ui.failure = error.JavaDeleteUnavailable;
                    continue;
                };
                controller.beginOwnedDelete(path) catch |err| {
                    ui.failure = err;
                };
            },
            .add => |paths| {
                ui.add_failure = null;
                manager.add(paths) catch |err| {
                    ui.add_failure = err;
                    if (!ui.acquisition_open) ui.failure = err;
                    continue;
                };
                ui.clearSelection();
            },
        }
    }
    for (ui.commands.items) |command| command.deinit(ui.allocator);
    ui.commands.clearRetainingCapacity();
}

test "deferred paths own their input bytes" {
    var ui = Ui.init(std.testing.allocator);
    defer ui.deinit();
    var path = [_]u8{ '/', 'j', 'd', 'k' };
    try ui.queuePath(&path, true);
    try ui.queuePath(&path, false);
    @memset(&path, 'x');
    try std.testing.expectEqualStrings("/jdk", ui.commands.items[0].search);
    try std.testing.expectEqualStrings("/jdk", ui.commands.items[1].remove);
}

test "search selection follows result identity and adds only checked owned paths" {
    var ui = Ui.init(std.testing.allocator);
    defer ui.deinit();
    var first_path = [_]u8{ '/', 'a' };
    const results = [_]java.Runtime{
        .{ .path = &first_path, .major = 21, .architecture = @import("../core/java_runtime.zig").host(), .vendor = "Vendor A" },
        .{ .path = "/b", .major = 17, .architecture = @import("../core/java_runtime.zig").host(), .vendor = "Vendor B" },
    };
    try ui.syncSelection(&results);
    ui.search_selection[0] = true;
    try ui.syncSelection(&results);
    try std.testing.expect(ui.search_selection[0]);
    try ui.queueSelected(&results);
    first_path[1] = 'z';
    try std.testing.expectEqual(@as(usize, 1), ui.commands.items[0].add.len);
    try std.testing.expectEqualStrings("/a", ui.commands.items[0].add[0]);
    try ui.syncSelection(&results);
    try std.testing.expectEqual(@as(usize, 0), ui.selectedCount());
    try ui.queueSelected(&results);
    try std.testing.expectEqual(@as(usize, 1), ui.commands.items.len);
}

fn exerciseQueueAllocations(a: std.mem.Allocator) !void {
    var ui = Ui.init(a);
    defer ui.deinit();
    try ui.queuePath("/search", true);
    try ui.queuePath("/remove", false);
    const results = [_]java.Runtime{
        .{ .path = "/a", .major = 21, .architecture = @import("../core/java_runtime.zig").host(), .vendor = "Vendor A" },
        .{ .path = "/b", .major = 21, .architecture = @import("../core/java_runtime.zig").host(), .vendor = "Vendor B" },
    };
    try ui.syncSelection(&results);
    @memset(ui.search_selection, true);
    try ui.queueSelected(&results);
}

test "deferred command ownership releases all partial allocations" {
    try @import("test_allocations").checkAllAllocationFailures(std.testing.allocator, exerciseQueueAllocations, .{});
}
