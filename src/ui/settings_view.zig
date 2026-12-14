const std = @import("std");
const dvui = @import("dvui");
const builtin = @import("builtin");
const config = @import("../core/config.zig");
const theme = @import("theme.zig");
const components = @import("components.zig");
const credentials = @import("../core/credentials.zig");
const credential_controller = @import("../application/curseforge_credentials_controller.zig");
const masked_key = @import("curseforge_key_editor.zig");
const proxy_ui = @import("proxy_settings.zig");
const proxy_controller = @import("../application/proxy_settings_controller.zig");
const error_text = @import("error_text.zig");
const i18n = @import("i18n.zig");
const R = dvui.Rect;

const max_auto_retries: u8 = 3;
const auto_retry_delay_ns: i128 = 1_500 * std.time.ns_per_ms;

const Field = enum { memory, connections, client_id, game_launch, game_exit, cf_enabled, cf_terms, language, download_mirror, content_mirror, github_mirror, github_mirror_custom, auto_check_update, update_channel, disable_update_install, home_grid_cols, home_grid_rows, home_cell_mode, home_tile_gap, home_outer_margin, home_lock_layout, home_wheel_paging, home_wheel_invert, home_pagination };
const field_count = @typeInfo(Field).@"enum".field_names.len;
const EditState = struct { dirty: bool = false, due: i128 = 0, failure: ?anyerror = null };
fn now() i128 {
    return if (dvui.current_window != null) dvui.currentWindow().frame_time_ns else 0;
}
pub const KeyCommand = enum { save_key, remove_key, recover_key };
const KeyRequest = struct {
    command: KeyCommand,
    policy: credential_controller.Policy,
    secret: ?credentials.Secret = null,

    fn deinit(self: *KeyRequest) void {
        if (self.secret) |*secret| secret.deinit();
        self.secret = null;
    }
};

/// Owns the editable draft, including all strings; no Store snapshot is retained.
pub const Ui = struct {
    a: std.mem.Allocator,
    memory_buffer: [24]u8 = @splat(0),
    connections_buffer: [24]u8 = @splat(0),
    client_id: std.ArrayList(u8) = .empty,
    game_launch_behavior: config.GameLaunchBehavior,
    game_exit_behavior: config.GameExitBehavior,
    curseforge_enabled: bool,
    curseforge_terms_approved: bool,
    language: config.Language,
    download_mirror: config.DownloadMirror,
    content_mirror: config.ContentMirror,
    github_mirror: config.GithubMirror,
    github_mirror_custom: std.ArrayList(u8) = .empty,
    auto_check_update: bool,
    update_channel: config.UpdateChannel,
    disable_update_install: bool,
    home_cols_buffer: [12]u8 = @splat(0),
    home_rows_buffer: [12]u8 = @splat(0),
    home_cell_mode: config.home_tiles.CellMode,
    home_tile_gap: config.home_tiles.SpacingPreset,
    home_outer_margin: config.home_tiles.SpacingPreset,
    home_lock_layout: bool,
    home_wheel_paging: bool,
    home_wheel_invert: bool,
    home_pagination: config.home_tiles.PaginationVisibility,
    edits: [field_count]EditState = @splat(.{}),
    last_focus: ?dvui.Id = null,
    restore_field: ?Field = null,
    failure: ?anyerror = null,
    auto_retry_count: u8 = 0,
    retry_due: i128 = 0,
    alerted_failure: ?anyerror = null,
    alerted_key_failure: ?anyerror = null,
    alerted_credential_failure: ?anyerror = null,
    key_editor: masked_key.Editor = .{},
    key_pending: ?KeyRequest = null,
    key_failure: ?anyerror = null,
    key_discard_queued: bool = false,
    confirm_remove: bool = false,
    proxy: proxy_ui.Draft,
    /// Optional external runtime binding; existing fixtures need not instantiate workers.
    proxy_controller: ?*proxy_controller.Controller = null,

    pub fn init(a: std.mem.Allocator, initial_settings: config.Settings) !Ui {
        var self: Ui = .{
            .a = a,
            .game_launch_behavior = initial_settings.game_launch_behavior,
            .game_exit_behavior = initial_settings.game_exit_behavior,
            .curseforge_enabled = initial_settings.curseforge_enabled,
            .curseforge_terms_approved = initial_settings.curseforge_terms_approved,
            .language = initial_settings.language,
            .download_mirror = initial_settings.download_mirror,
            .content_mirror = initial_settings.content_mirror,
            .github_mirror = initial_settings.github_mirror,
            .auto_check_update = initial_settings.auto_check_update,
            .update_channel = initial_settings.update_channel,
            .disable_update_install = initial_settings.effectiveDisableUpdateInstall(),
            .home_cell_mode = initial_settings.home.cell_mode,
            .home_tile_gap = initial_settings.home.tile_gap,
            .home_outer_margin = initial_settings.home.outer_margin,
            .home_lock_layout = initial_settings.home.lock_layout,
            .home_wheel_paging = initial_settings.home.wheel_paging,
            .home_wheel_invert = initial_settings.home.wheel_invert,
            .home_pagination = initial_settings.home.pagination_visibility,
            .proxy = try proxy_ui.Draft.init(initial_settings.proxy),
        };
        errdefer self.client_id.deinit(a);
        try self.client_id.appendSlice(a, initial_settings.microsoft_client_id);
        errdefer self.github_mirror_custom.deinit(a);
        try self.github_mirror_custom.appendSlice(a, initial_settings.github_mirror_custom);
        _ = try std.fmt.bufPrint(&self.memory_buffer, "{d}", .{initial_settings.default_memory_mb});
        _ = try std.fmt.bufPrint(&self.connections_buffer, "{d}", .{initial_settings.download_connections});
        _ = try std.fmt.bufPrint(&self.home_cols_buffer, "{d}", .{initial_settings.home.grid_cols});
        _ = try std.fmt.bufPrint(&self.home_rows_buffer, "{d}", .{initial_settings.home.grid_rows});
        return self;
    }

    pub fn deinit(self: *Ui) void {
        self.clearKey();
        self.proxy.deinit();
        self.client_id.deinit(self.a);
        self.client_id = .empty;
        self.github_mirror_custom.deinit(self.a);
        self.github_mirror_custom = .empty;
        self.edits = @splat(.{});
        self.failure = null;
        self.auto_retry_count = 0;
        self.retry_due = 0;
    }

    pub fn syncExternalNetworkDefaults(self: *Ui, next_settings: config.Settings) void {
        if (!self.edits[@intFromEnum(Field.download_mirror)].dirty) {
            self.download_mirror = next_settings.download_mirror;
        }
        if (!self.edits[@intFromEnum(Field.content_mirror)].dirty) {
            self.content_mirror = next_settings.content_mirror;
        }
        if (!self.edits[@intFromEnum(Field.github_mirror)].dirty) {
            self.github_mirror = next_settings.github_mirror;
        }
        if (!self.proxy.dirty) {
            self.proxy.mode = next_settings.proxy.mode;
        }
    }

    /// Navigation/lifecycle hook: clears both kinds of unsaved credential input.
    pub fn clearSecrets(self: *Ui) void {
        self.clearKey();
        self.proxy.clearSecret();
    }

    pub fn clearKey(self: *Ui) void {
        self.key_editor.reset();
        if (self.key_pending) |*request| request.deinit();
        self.key_pending = null;
        self.key_failure = null;
        self.confirm_remove = false;
        self.key_discard_queued = false;
    }

    fn finishKeyDiscard(self: *Ui) void {
        if (self.key_discard_queued) self.clearKey();
    }

    pub fn requestKey(self: *Ui, command: KeyCommand, snapshot: credential_controller.Snapshot, content_busy: bool) !void {
        errdefer self.clearKey();
        var owned: ?credentials.Secret = null;
        defer if (owned) |*secret| secret.deinit();
        if (command == .save_key) {
            const borrowed = try self.key_editor.borrowForSave();
            const bytes = try self.a.dupe(u8, borrowed);
            owned = .{ .allocator = self.a, .bytes = bytes };
        }
        self.key_editor.reset();
        if (self.key_pending != null) return error.Busy;
        try requireKeyCommand(command, snapshot, content_busy);
        if (command == .remove_key and !self.confirm_remove) return error.ConfirmationRequired;
        self.key_pending = .{ .command = command, .policy = .{ .enabled = command == .save_key and self.curseforge_enabled, .terms_approved = self.curseforge_terms_approved }, .secret = owned };
        owned = null;
        self.confirm_remove = false;
        self.key_failure = null;
    }

    pub fn flush(self: *Ui) void {
        for (&self.edits) |*state| state.due = 0;
        if (self.failure != null and self.dirty()) {
            self.failure = null;
            self.retry_due = 0;
        }
        self.proxy.flush();
    }

    pub fn dirty(self: *const Ui) bool {
        for (self.edits) |state| if (state.dirty) return true;
        return false;
    }

    fn edited(self: *Ui, field: Field, delayed: bool) void {
        self.last_focus = if (dvui.current_window != null) dvui.focusedWidgetId() else null;
        self.edits[@backingInt(field)] = .{ .dirty = true, .due = now() + (if (delayed) @as(i128, 500 * std.time.ns_per_ms) else 0) };
        self.failure = null;
        self.auto_retry_count = 0;
        self.retry_due = 0;
    }

    fn settings(self: *const Ui) !config.Settings {
        const memory_text = std.mem.trim(u8, std.mem.sliceTo(&self.memory_buffer, 0), " ");
        const connections_text = std.mem.trim(u8, std.mem.sliceTo(&self.connections_buffer, 0), " ");
        const memory = std.fmt.parseInt(u32, memory_text, 10) catch return error.InvalidMemory;
        if (memory < 256 or memory > 1024 * 1024) return error.InvalidMemory;
        const connections = std.fmt.parseInt(u16, connections_text, 10) catch return error.InvalidDownloadConnections;
        if (connections == 0 or connections > 64) return error.InvalidDownloadConnections;
        const client_id = self.client_id.items;
        if (client_id.len > 4096 or !std.unicode.utf8ValidateSlice(client_id)) return error.InvalidClientId;
        var it = std.unicode.Utf8View.initUnchecked(client_id).iterator();
        while (it.nextCodepoint()) |cp| if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return error.InvalidClientId;
        const home_cols_text = std.mem.trim(u8, std.mem.sliceTo(&self.home_cols_buffer, 0), " ");
        const home_rows_text = std.mem.trim(u8, std.mem.sliceTo(&self.home_rows_buffer, 0), " ");
        const home_cols = std.fmt.parseInt(u8, home_cols_text, 10) catch return error.InvalidHomeGridCols;
        if (home_cols < config.home_tiles.min_grid_cols or home_cols > config.home_tiles.max_grid_cols) return error.InvalidHomeGridCols;
        const home_rows = std.fmt.parseInt(u8, home_rows_text, 10) catch return error.InvalidHomeGridRows;
        if (home_rows < config.home_tiles.min_grid_rows or home_rows > config.home_tiles.max_grid_rows) return error.InvalidHomeGridRows;
        const github_custom_raw = std.mem.trim(u8, self.github_mirror_custom.items, " \t\r\n");
        const github_custom_valid = github_custom_raw.len == 0 or @import("../core/download_mirror.zig").validCustomGithubPrefix(github_custom_raw);
        if (self.github_mirror == .custom and !github_custom_valid) {
            return error.InvalidGithubMirrorCustom;
        }
        const github_custom = if (github_custom_valid) github_custom_raw else "";
        return .{
            .default_memory_mb = memory,
            .download_connections = connections,
            .download_mirror = self.download_mirror,
            .content_mirror = self.content_mirror,
            .github_mirror = self.github_mirror,
            .github_mirror_custom = github_custom,
            .auto_check_update = self.auto_check_update,
            .update_channel = self.update_channel,
            .disable_update_install = self.disable_update_install,
            .microsoft_client_id = client_id,
            .game_launch_behavior = self.game_launch_behavior,
            .game_exit_behavior = self.game_exit_behavior,
            .curseforge_enabled = self.curseforge_enabled,
            .curseforge_terms_approved = self.curseforge_terms_approved,
            .language = self.language,
            .home = .{
                .grid_cols = home_cols,
                .grid_rows = home_rows,
                .cell_mode = self.home_cell_mode,
                .tile_gap = self.home_tile_gap,
                .outer_margin = self.home_outer_margin,
                .lock_layout = self.home_lock_layout,
                .wheel_paging = self.home_wheel_paging,
                .wheel_invert = self.home_wheel_invert,
                .pagination_visibility = self.home_pagination,
            },
        };
    }
};

fn failureText(failure: anyerror) []const u8 {
    const s = i18n.t().settings;
    return switch (failure) {
        error.InvalidMemory => s.invalid_memory,
        error.InvalidDownloadConnections => s.invalid_connections,
        error.InvalidClientId => s.invalid_client_id,
        error.InvalidHomeGridCols => s.invalid_home_grid_cols,
        error.InvalidHomeGridRows => s.invalid_home_grid_rows,
        error.InvalidGithubMirrorCustom => s.github_mirror_hint,
        else => error_text.common(failure) orelse s.save_failed,
    };
}

fn alertErrorText(failure: anyerror) []const u8 {
    const s = i18n.t().settings;
    return switch (failure) {
        error.InvalidKey => s.err_invalid_key,
        error.CredentialsUnavailable => s.err_credentials_unavailable,
        error.ConfirmationRequired => s.err_confirmation_required,
        error.NoRecoveryRequired => s.err_no_recovery_required,
        error.RecoveryRequired => s.err_recovery_required,
        else => error_text.common(failure) orelse failureText(failure),
    };
}

fn requireKeyCommand(command: KeyCommand, snapshot: credential_controller.Snapshot, content_busy: bool) !void {
    if (content_busy or snapshot.worker_active) return error.Busy;
    // A joined recovery job may start while a retained publication freezes the lease.
    if (command == .recover_key) {
        if (!snapshot.recovery_required and !snapshot.cleanup_pending and !snapshot.publication_pending) return error.NoRecoveryRequired;
        return;
    }
    if (snapshot.publication_pending) return error.Busy;
    if (snapshot.recovery_required or snapshot.cleanup_pending) return error.RecoveryRequired;
    if (snapshot.busy) return error.Busy;
}

fn keyAllowed(command: KeyCommand, snapshot: credential_controller.Snapshot, content_busy: bool) bool {
    requireKeyCommand(command, snapshot, content_busy) catch return false;
    return true;
}

fn drawCredentials(ui: *Ui, snapshot: credential_controller.Snapshot, settings: config.Settings, content_busy: bool) void {
    const s = i18n.t().settings;
    const configured = settings.curseforge_credential_ref != null;
    if (!configured) ui.confirm_remove = false;
    const editor = dvui.box(@src(), .{}, .{ .expand = .horizontal, .padding = R.all(0), .margin = R.all(0) });
    defer editor.deinit();
    components.fieldLabel(@src(), s.curseforge_api_key);
    const action = components.formActions(@src(), .{ .save_label = s.save_key, .save_enabled = ui.key_pending == null and keyAllowed(.save_key, snapshot, content_busy) and ui.key_editor.readyForSave() });
    if (action == .cancel) ui.key_discard_queued = true;
    if (configured) components.text(@src(), s.configured, theme.colors.muted);
    const result = result: {
        const row = fieldRow(@src());
        defer row.deinit();
        const drawn = ui.key_editor.draw(@src(), components.entryOptions(s.curseforge_api_key, .{ .gap_after = 0 }));
        if (drawn.edited) ui.key_failure = null;
        if (drawn.cancel) ui.key_discard_queued = true;
        if (!ui.key_discard_queued and (action == .save or drawn.submit)) ui.requestKey(.save_key, snapshot, content_busy) catch |err| {
            ui.key_failure = err;
        };
        _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.row_gap) });
        const remove_allowed = configured and ui.key_pending == null and keyAllowed(.remove_key, snapshot, content_busy);
        if (components.iconButton(@src(), s.remove_api_key, dvui.entypo.trash, .{ .enabled = remove_allowed })) {
            ui.clearKey();
            ui.confirm_remove = true;
        }
        if (components.iconButton(@src(), s.recover_credentials, dvui.entypo.cw, .{ .enabled = ui.key_pending == null and keyAllowed(.recover_key, snapshot, content_busy) })) ui.requestKey(.recover_key, snapshot, content_busy) catch |err| {
            ui.key_failure = err;
        };
        break :result drawn;
    };
    switch (result.status) {
        .invalid_input => components.text(@src(), s.key_invalid_chars, theme.colors.danger),
        .too_long => components.text(@src(), s.key_too_long, theme.colors.danger),
        else => {},
    }
    if (ui.confirm_remove) {
        components.text(@src(), s.confirm_remove_key_prompt, theme.colors.danger);
        switch (components.formActions(@src(), .{ .save_label = s.confirm_remove_key, .cancel_label = s.cancel_remove, .save_enabled = configured and ui.key_pending == null and keyAllowed(.remove_key, snapshot, content_busy) })) {
            .save => ui.requestKey(.remove_key, snapshot, content_busy) catch |err| {
                ui.key_failure = err;
            },
            .cancel => ui.clearKey(),
            .none => {},
        }
    }
    if (snapshot.cleanup_pending) {
        components.text(@src(), s.cleanup_pending, theme.colors.danger);
    } else if (snapshot.recovery_required) {
        components.text(@src(), s.recovery_required, theme.colors.danger);
    } else if (snapshot.publication_pending) {
        components.text(@src(), s.publication_pending, theme.colors.muted);
    } else if (snapshot.busy) {
        components.text(@src(), s.credentials_busy, theme.colors.muted);
    }
    const failure: ?anyerror = if (ui.key_failure) |err| err else snapshot.failure;
    if (components.shouldAlert(failure, &ui.alerted_key_failure)) |err| {
        components.alert(@src(), s.credentials_failed_title, alertErrorText(err));
    }
}

/// Draw queues commands; call finish only after all parent/page widgets close.
pub fn draw(ui: *Ui) !void {
    try drawPage(ui, null, .{}, false, null);
}

pub fn drawWithCredentials(ui: *Ui, controller: *credential_controller.Controller, settings: config.Settings, content_busy: bool) !void {
    try drawPage(ui, controller, settings, content_busy, null);
}

pub fn drawUnavailable(ui: *Ui, settings: config.Settings, failure: anyerror) !void {
    ui.clearKey();
    ui.curseforge_enabled = settings.curseforge_enabled;
    ui.curseforge_terms_approved = settings.curseforge_terms_approved;
    try drawPage(ui, null, settings, false, failure);
}

fn drawPage(ui: *Ui, controller: ?*credential_controller.Controller, settings: config.Settings, content_busy: bool, credential_failure: ?anyerror) !void {
    const s = i18n.t().settings;
    const page = dvui.box(@src(), .{}, .{ .expand = .both, .padding = R.all(0), .margin = R.all(0) });
    defer page.deinit();
    components.title(@src(), s.title);
    defer {
        if (ui.last_focus != dvui.focusedWidgetId()) for (&ui.edits) |*state| {
            state.due = 0;
        };
        var need_timer = false;
        if (ui.failure == null) {
            for (ui.edits) |state| {
                if (state.dirty and state.failure == null and state.due > now()) {
                    need_timer = true;
                    break;
                }
            }
        } else if (ui.retry_due > now()) {
            need_timer = true;
        }
        if (need_timer) dvui.timer(page.data().id.update("settings-autosave"), 50_000);
    }
    {
        const scroll = components.scrollBody(@src());
        defer scroll.deinit();
        {
            const panel = components.formPanel(@src(), .{ .tag = "settings-language" });
            defer panel.deinit();
            components.fieldLabel(@src(), s.language);
            const modes = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(460), .padding = R.all(0), .margin = R.all(0) });
            defer modes.deinit();
            if (components.button(@src(), s.language_system, .{ .primary = ui.language == .system, .placement = .footer })) {
                ui.language = .system;
                ui.edited(.language, false);
            }
            _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
            if (components.button(@src(), s.language_zh_cn, .{ .primary = ui.language == .zh_cn, .placement = .footer })) {
                ui.language = .zh_cn;
                ui.edited(.language, false);
            }
            _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
            if (components.button(@src(), s.language_en_us, .{ .primary = ui.language == .en_us, .placement = .footer })) {
                ui.language = .en_us;
                ui.edited(.language, false);
            }
        }
        {
            const panel = components.formPanel(@src(), .{ .tag = "settings-home" });
            defer panel.deinit();
            components.section(@src(), s.home_title);
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.row_gap) });
            {
                const fields = components.formRow(@src());
                defer fields.deinit();
                {
                    const cell = fields.cell(@src(), 0);
                    defer cell.deinit();
                    components.fieldLabel(@src(), s.home_grid_cols);
                    {
                        const row = fieldRow(@src());
                        defer row.deinit();
                        if (components.entry(@src(), s.home_grid_cols, &ui.home_cols_buffer, .{ .gap_after = 0, .digits_only = true, .tag = "settings-home-cols" })) ui.edited(.home_grid_cols, true);
                        drawFieldReset(ui, .home_grid_cols);
                    }
                    drawFieldStatus(ui, .home_grid_cols);
                }
                {
                    const cell = fields.cell(@src(), 1);
                    defer cell.deinit();
                    components.fieldLabel(@src(), s.home_grid_rows);
                    {
                        const row = fieldRow(@src());
                        defer row.deinit();
                        if (components.entry(@src(), s.home_grid_rows, &ui.home_rows_buffer, .{ .gap_after = 0, .digits_only = true, .tag = "settings-home-rows" })) ui.edited(.home_grid_rows, true);
                        drawFieldReset(ui, .home_grid_rows);
                    }
                    drawFieldStatus(ui, .home_grid_rows);
                }
            }
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.field_gap) });
            components.fieldLabel(@src(), s.home_cell_mode);
            {
                const modes = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(360), .padding = R.all(0), .margin = R.all(0) });
                defer modes.deinit();
                if (components.button(@src(), s.home_cell_square, .{ .primary = ui.home_cell_mode == .square, .placement = .footer })) {
                    ui.home_cell_mode = .square;
                    ui.edited(.home_cell_mode, false);
                }
                _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
                if (components.button(@src(), s.home_cell_stretch, .{ .primary = ui.home_cell_mode == .stretch, .placement = .footer })) {
                    ui.home_cell_mode = .stretch;
                    ui.edited(.home_cell_mode, false);
                }
            }
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.field_gap) });
            components.fieldLabel(@src(), s.home_tile_gap);
            {
                const modes = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(420), .padding = R.all(0), .margin = R.all(0) });
                defer modes.deinit();
                if (components.button(@src(), s.home_spacing_compact, .{ .primary = ui.home_tile_gap == .compact, .placement = .footer })) {
                    ui.home_tile_gap = .compact;
                    ui.edited(.home_tile_gap, false);
                }
                _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
                if (components.button(@src(), s.home_spacing_normal, .{ .primary = ui.home_tile_gap == .normal, .placement = .footer })) {
                    ui.home_tile_gap = .normal;
                    ui.edited(.home_tile_gap, false);
                }
                _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
                if (components.button(@src(), s.home_spacing_relaxed, .{ .primary = ui.home_tile_gap == .relaxed, .placement = .footer })) {
                    ui.home_tile_gap = .relaxed;
                    ui.edited(.home_tile_gap, false);
                }
            }
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.field_gap) });
            components.fieldLabel(@src(), s.home_outer_margin);
            {
                const modes = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(420), .padding = R.all(0), .margin = R.all(0) });
                defer modes.deinit();
                if (components.button(@src(), s.home_spacing_compact, .{ .primary = ui.home_outer_margin == .compact, .placement = .footer })) {
                    ui.home_outer_margin = .compact;
                    ui.edited(.home_outer_margin, false);
                }
                _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
                if (components.button(@src(), s.home_spacing_normal, .{ .primary = ui.home_outer_margin == .normal, .placement = .footer })) {
                    ui.home_outer_margin = .normal;
                    ui.edited(.home_outer_margin, false);
                }
                _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
                if (components.button(@src(), s.home_spacing_relaxed, .{ .primary = ui.home_outer_margin == .relaxed, .placement = .footer })) {
                    ui.home_outer_margin = .relaxed;
                    ui.edited(.home_outer_margin, false);
                }
            }
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.field_gap) });
            components.fieldLabel(@src(), s.home_pagination);
            {
                const modes = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(460), .padding = R.all(0), .margin = R.all(0) });
                defer modes.deinit();
                if (components.button(@src(), s.home_pagination_always, .{ .primary = ui.home_pagination == .always, .placement = .footer })) {
                    ui.home_pagination = .always;
                    ui.edited(.home_pagination, false);
                }
                _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
                if (components.button(@src(), s.home_pagination_multi, .{ .primary = ui.home_pagination == .multi_page, .placement = .footer })) {
                    ui.home_pagination = .multi_page;
                    ui.edited(.home_pagination, false);
                }
                _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
                if (components.button(@src(), s.home_pagination_hidden, .{ .primary = ui.home_pagination == .hidden, .placement = .footer })) {
                    ui.home_pagination = .hidden;
                    ui.edited(.home_pagination, false);
                }
            }
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.field_gap) });
            if (components.toggle(@src(), &ui.home_lock_layout, s.home_lock_layout, .{})) ui.edited(.home_lock_layout, false);
            if (components.toggle(@src(), &ui.home_wheel_paging, s.home_wheel_paging, .{})) ui.edited(.home_wheel_paging, false);
            if (components.toggle(@src(), &ui.home_wheel_invert, s.home_wheel_invert, .{ .enabled = ui.home_wheel_paging })) ui.edited(.home_wheel_invert, false);
        }
        {
            const panel = components.formPanel(@src(), .{ .tag = "settings-resources" });
            defer panel.deinit();
            const fields = components.formRow(@src());
            defer fields.deinit();
            {
                const cell = fields.cell(@src(), 0);
                defer cell.deinit();
                components.fieldLabel(@src(), s.default_memory);
                {
                    const row = fieldRow(@src());
                    defer row.deinit();
                    if (components.entry(@src(), s.default_memory, &ui.memory_buffer, .{ .gap_after = 0, .digits_only = true, .tag = "默认游戏内存" })) ui.edited(.memory, true);
                    drawFieldReset(ui, .memory);
                }
                drawFieldStatus(ui, .memory);
            }
            {
                const cell = fields.cell(@src(), 1);
                defer cell.deinit();
                components.fieldLabel(@src(), s.download_connections);
                {
                    const row = fieldRow(@src());
                    defer row.deinit();
                    if (components.entry(@src(), s.download_connections, &ui.connections_buffer, .{ .gap_after = 0, .digits_only = true, .tag = "下载连接数" })) ui.edited(.connections, true);
                    drawFieldReset(ui, .connections);
                }
                drawFieldStatus(ui, .connections);
            }
        }
        {
            const panel = components.formPanel(@src(), .{ .tag = "settings-download-mirror" });
            defer panel.deinit();
            components.fieldLabel(@src(), s.download_mirror);
            {
                const modes = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(360), .padding = R.all(0), .margin = R.all(0) });
                defer modes.deinit();
                if (components.button(@src(), s.download_mirror_official, .{ .primary = ui.download_mirror == .official, .placement = .footer })) {
                    ui.download_mirror = .official;
                    ui.edited(.download_mirror, false);
                }
                _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
                if (components.button(@src(), s.download_mirror_bmclapi, .{ .primary = ui.download_mirror == .bmclapi, .placement = .footer })) {
                    ui.download_mirror = .bmclapi;
                    ui.edited(.download_mirror, false);
                }
            }
            if (ui.download_mirror == .bmclapi) {
                _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.row_gap) });
                components.text(@src(), s.download_mirror_bmclapi_hint, theme.colors.muted);
            }
        }
        {
            const panel = components.formPanel(@src(), .{ .tag = "settings-content-mirror" });
            defer panel.deinit();
            components.fieldLabel(@src(), s.content_mirror);
            {
                const modes = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(360), .padding = R.all(0), .margin = R.all(0) });
                defer modes.deinit();
                if (components.button(@src(), s.content_mirror_official, .{ .primary = ui.content_mirror == .official, .placement = .footer })) {
                    ui.content_mirror = .official;
                    ui.edited(.content_mirror, false);
                }
                _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
                if (components.button(@src(), s.content_mirror_mcim, .{ .primary = ui.content_mirror == .mcim, .placement = .footer })) {
                    ui.content_mirror = .mcim;
                    ui.edited(.content_mirror, false);
                }
            }
            if (ui.content_mirror == .mcim) {
                _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.row_gap) });
                components.text(@src(), s.content_mirror_mcim_hint, theme.colors.muted);
            }
        }
        {
            const panel = components.formPanel(@src(), .{ .tag = "settings-github-mirror" });
            defer panel.deinit();
            components.fieldLabel(@src(), s.github_mirror);
            {
                const row1 = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = R.all(0), .margin = R.all(0) });
                defer row1.deinit();
                if (components.button(@src(), s.github_mirror_official, .{ .primary = ui.github_mirror == .official, .placement = .footer })) {
                    ui.github_mirror = .official;
                    ui.edited(.github_mirror, false);
                }
                _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
                if (components.button(@src(), "ghfast.top", .{ .primary = ui.github_mirror == .ghfast, .placement = .footer })) {
                    ui.github_mirror = .ghfast;
                    ui.edited(.github_mirror, false);
                }
                _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
                if (components.button(@src(), "gh-proxy.com", .{ .primary = ui.github_mirror == .ghproxy, .placement = .footer })) {
                    ui.github_mirror = .ghproxy;
                    ui.edited(.github_mirror, false);
                }
            }
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.row_gap) });
            {
                const row2 = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = R.all(0), .margin = R.all(0) });
                defer row2.deinit();
                if (components.button(@src(), "gh.llkk.cc", .{ .primary = ui.github_mirror == .gh_llkk, .placement = .footer })) {
                    ui.github_mirror = .gh_llkk;
                    ui.edited(.github_mirror, false);
                }
                _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
                if (components.button(@src(), "hk.gh-proxy.org", .{ .primary = ui.github_mirror == .hk_ghproxy, .placement = .footer })) {
                    ui.github_mirror = .hk_ghproxy;
                    ui.edited(.github_mirror, false);
                }
                _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
                if (components.button(@src(), s.github_mirror_custom, .{ .primary = ui.github_mirror == .custom, .placement = .footer })) {
                    ui.github_mirror = .custom;
                    ui.edited(.github_mirror, false);
                }
            }
            if (ui.github_mirror == .custom) {
                _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.row_gap) });
                const row = fieldRow(@src());
                defer row.deinit();
                var entry: dvui.TextEntryWidget = undefined;
                entry.init(@src(), .{
                    .placeholder = s.github_mirror_custom_placeholder,
                    .text = .{ .array_list = .{ .backing = &ui.github_mirror_custom, .allocator = ui.a, .limit = 512 } },
                }, components.entryOptions(s.github_mirror_custom, .{ .gap_after = 0 }));
                entry.processEvents();
                entry.draw();
                if (entry.text_changed) ui.edited(.github_mirror_custom, true);
                entry.deinit();
                drawFieldReset(ui, .github_mirror_custom);
                drawFieldStatus(ui, .github_mirror_custom);
            }
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.row_gap) });
            components.text(@src(), s.github_mirror_hint, theme.colors.muted);
        }
        {
            const panel = components.formPanel(@src(), .{ .tag = "settings-updates" });
            defer panel.deinit();
            if (components.toggle(@src(), &ui.auto_check_update, s.auto_check_update, .{})) {
                ui.edited(.auto_check_update, false);
            }
            components.fieldLabel(@src(), s.update_channel);
            {
                const modes = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(360), .padding = R.all(0), .margin = R.all(0) });
                defer modes.deinit();
                if (components.button(@src(), s.update_channel_stable, .{ .primary = ui.update_channel == .stable, .placement = .footer })) {
                    ui.update_channel = .stable;
                    ui.edited(.update_channel, false);
                }
                _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
                if (components.button(@src(), s.update_channel_dev, .{ .primary = ui.update_channel == .dev, .placement = .footer })) {
                    ui.update_channel = .dev;
                    ui.edited(.update_channel, false);
                }
            }
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.field_gap) });
            if (components.toggle(@src(), &ui.disable_update_install, s.disable_update_install, .{ .gap_after = theme.spacing.row_gap })) {
                ui.edited(.disable_update_install, false);
            }
            components.text(@src(), s.disable_update_install_hint, theme.colors.muted);
        }
        {
            const panel = components.formPanel(@src(), .{ .tag = "settings-game-launch" });
            defer panel.deinit();
            components.fieldLabel(@src(), s.after_launch);
            const modes = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(360), .padding = R.all(0), .margin = R.all(0) });
            defer modes.deinit();
            if (components.button(@src(), s.hide_launcher, .{ .primary = ui.game_launch_behavior == .hide_launcher, .placement = .footer })) {
                ui.game_launch_behavior = .hide_launcher;
                ui.edited(.game_launch, false);
            }
            _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
            if (components.button(@src(), s.keep_open, .{ .primary = ui.game_launch_behavior == .keep_open, .placement = .footer })) {
                ui.game_launch_behavior = .keep_open;
                ui.edited(.game_launch, false);
            }
        }
        {
            const panel = components.formPanel(@src(), .{ .tag = "settings-game-exit" });
            defer panel.deinit();
            components.fieldLabel(@src(), s.after_exit);
            const modes = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(360), .padding = R.all(0), .margin = R.all(0) });
            defer modes.deinit();
            if (components.button(@src(), s.restore_launcher, .{ .primary = ui.game_exit_behavior == .restore_launcher, .placement = .footer })) {
                ui.game_exit_behavior = .restore_launcher;
                ui.edited(.game_exit, false);
            }
            _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.action_gap) });
            if (components.button(@src(), s.exit_launcher, .{ .primary = ui.game_exit_behavior == .exit_launcher, .placement = .footer })) {
                ui.game_exit_behavior = .exit_launcher;
                ui.edited(.game_exit, false);
            }
        }
        {
            const panel = components.formPanel(@src(), .{ .tag = "settings-microsoft" });
            defer panel.deinit();
            components.fieldLabel(@src(), s.microsoft_client_id);
            {
                const row = fieldRow(@src());
                defer row.deinit();
                var entry: dvui.TextEntryWidget = undefined;
                entry.init(@src(), .{ .text = .{ .array_list = .{ .backing = &ui.client_id, .allocator = ui.a, .limit = 4096 } } }, components.entryOptions(s.microsoft_client_id, .{ .gap_after = 0 }));
                entry.processEvents();
                theme.drawEntry(&entry, false);
                if (entry.text_changed) ui.edited(.client_id, true);
                theme.deinitEntry(&entry);
                drawFieldReset(ui, .client_id);
            }
            drawFieldStatus(ui, .client_id);
        }
        {
            const panel = components.formPanel(@src(), .{ .tag = "settings-curseforge" });
            defer panel.deinit();
            const policy_enabled = credential_failure == null and (if (controller) |active| !active.lease() and !content_busy else true);
            if (components.toggle(@src(), &ui.curseforge_enabled, "CurseForge", .{ .enabled = policy_enabled })) ui.edited(.cf_enabled, false);
            if (components.checkbox(@src(), &ui.curseforge_terms_approved, s.curseforge_terms, policy_enabled)) ui.edited(.cf_terms, false);
            if (controller) |active| drawCredentials(ui, active.snapshot(), settings, content_busy);
            if (components.shouldAlert(credential_failure, &ui.alerted_credential_failure)) |err| {
                components.alert(@src(), s.curseforge_unavailable_title, alertErrorText(err));
            }
        }
        proxy_ui.draw(&ui.proxy, ui.proxy_controller, settings);
        const terminal_failure: ?anyerror = if (ui.retry_due == 0) ui.failure else null;
        if (components.shouldAlert(terminal_failure, &ui.alerted_failure)) |err| {
            components.alert(@src(), s.save_failed_title, alertErrorText(err));
        }
    }
}

/// Publish after drawing, when no view still borrows Store snapshots.
pub fn finish(ui: *Ui, store: *config.Store) void {
    ui.finishKeyDiscard();
    const unavailable = ui.key_pending != null;
    if (unavailable) ui.clearKey();
    finishSettings(ui, store, false);
    if (unavailable) ui.key_failure = error.CredentialsUnavailable;
}

pub fn finishWithCredentials(ui: *Ui, store: *config.Store, controller: *credential_controller.Controller, content_busy: bool) void {
    ui.finishKeyDiscard();
    const policy_locked = controller.lease() or content_busy;
    finishSettings(ui, store, policy_locked);
    var request = ui.key_pending orelse return;
    ui.key_pending = null;
    ui.key_editor.reset();
    ui.confirm_remove = false;
    defer request.deinit();
    requireKeyCommand(request.command, controller.snapshot(), content_busy) catch |err| {
        ui.key_failure = err;
        return;
    };
    switch (request.command) {
        .save_key => if (request.secret) |*secret| {
            controller.startSet(store, secret, request.policy) catch |err| {
                ui.key_failure = err;
                return;
            };
        } else {
            ui.key_failure = error.InvalidKey;
            return;
        },
        .remove_key => controller.startRemove(store, request.policy) catch |err| {
            ui.key_failure = err;
            return;
        },
        .recover_key => controller.startRecovery(store) catch |err| {
            ui.key_failure = err;
            return;
        },
    }
    ui.key_failure = null;
}

pub fn finishUnavailable(ui: *Ui, store: *config.Store) void {
    ui.finishKeyDiscard();
    ui.clearKey();
    finishSettings(ui, store, true);
}

fn fieldRow(src: std.builtin.SourceLocation) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = R.all(0), .background = false });
}

fn drawFieldReset(ui: *Ui, comptime field: Field) void {
    _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.row_gap) });
    if (components.iconButton(@src(), i18n.t().settings.reset_field, dvui.entypo.cw, .{ .enabled = ui.edits[@backingInt(field)].dirty })) ui.restore_field = field;
}

fn drawFieldStatus(ui: *Ui, comptime field: Field) void {
    const state = ui.edits[@backingInt(field)];
    // Clean fields have no footer. The reset button already indicates an unsaved draft.
    if (state.failure) |err| components.text(@src(), failureText(err), theme.colors.danger);
}

fn mergeField(ui: *const Ui, field: Field, value: *config.Settings) !bool {
    switch (field) {
        .memory => {
            const parsed = std.fmt.parseInt(u32, std.mem.trim(u8, std.mem.sliceTo(&ui.memory_buffer, 0), " "), 10) catch return error.InvalidMemory;
            if (parsed < 256 or parsed > 1024 * 1024) return error.InvalidMemory;
            if (value.default_memory_mb == parsed) return false;
            value.default_memory_mb = parsed;
        },
        .connections => {
            const parsed = std.fmt.parseInt(u16, std.mem.trim(u8, std.mem.sliceTo(&ui.connections_buffer, 0), " "), 10) catch return error.InvalidDownloadConnections;
            if (parsed == 0 or parsed > 64) return error.InvalidDownloadConnections;
            if (value.download_connections == parsed) return false;
            value.download_connections = parsed;
        },
        .client_id => {
            const text = ui.client_id.items;
            if (text.len > 4096 or !std.unicode.utf8ValidateSlice(text)) return error.InvalidClientId;
            var it = std.unicode.Utf8View.initUnchecked(text).iterator();
            while (it.nextCodepoint()) |cp| if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return error.InvalidClientId;
            if (std.mem.eql(u8, value.microsoft_client_id, text)) return false;
            value.microsoft_client_id = text;
        },
        .game_launch => {
            if (value.game_launch_behavior == ui.game_launch_behavior) return false;
            value.game_launch_behavior = ui.game_launch_behavior;
        },
        .game_exit => {
            if (value.game_exit_behavior == ui.game_exit_behavior) return false;
            value.game_exit_behavior = ui.game_exit_behavior;
        },
        .cf_enabled => {
            if (value.curseforge_enabled == ui.curseforge_enabled) return false;
            value.curseforge_enabled = ui.curseforge_enabled;
        },
        .cf_terms => {
            if (value.curseforge_terms_approved == ui.curseforge_terms_approved) return false;
            value.curseforge_terms_approved = ui.curseforge_terms_approved;
        },
        .language => {
            if (value.language == ui.language) return false;
            value.language = ui.language;
        },
        .download_mirror => {
            if (value.download_mirror == ui.download_mirror) return false;
            value.download_mirror = ui.download_mirror;
        },
        .content_mirror => {
            if (value.content_mirror == ui.content_mirror) return false;
            value.content_mirror = ui.content_mirror;
        },
        .github_mirror => {
            if (value.github_mirror == ui.github_mirror) return false;
            value.github_mirror = ui.github_mirror;
        },
        .github_mirror_custom => {
            const trimmed = std.mem.trim(u8, ui.github_mirror_custom.items, " \t\r\n");
            const valid = trimmed.len == 0 or @import("../core/download_mirror.zig").validCustomGithubPrefix(trimmed);
            if (!valid) {
                if (ui.github_mirror == .custom) return error.InvalidGithubMirrorCustom;
                return false;
            }
            if (std.mem.eql(u8, value.github_mirror_custom, trimmed)) return false;
            value.github_mirror_custom = trimmed;
        },
        .auto_check_update => {
            if (value.auto_check_update == ui.auto_check_update) return false;
            value.auto_check_update = ui.auto_check_update;
        },
        .update_channel => {
            if (value.update_channel == ui.update_channel) return false;
            value.update_channel = ui.update_channel;
        },
        .disable_update_install => {
            if (value.effectiveDisableUpdateInstall() == ui.disable_update_install and value.disable_update_install != null) return false;
            value.disable_update_install = ui.disable_update_install;
        },
        .home_grid_cols => {
            const parsed = std.fmt.parseInt(u8, std.mem.trim(u8, std.mem.sliceTo(&ui.home_cols_buffer, 0), " "), 10) catch return error.InvalidHomeGridCols;
            if (parsed < config.home_tiles.min_grid_cols or parsed > config.home_tiles.max_grid_cols) return error.InvalidHomeGridCols;
            if (value.home.grid_cols == parsed) return false;
            value.home.grid_cols = parsed;
        },
        .home_grid_rows => {
            const parsed = std.fmt.parseInt(u8, std.mem.trim(u8, std.mem.sliceTo(&ui.home_rows_buffer, 0), " "), 10) catch return error.InvalidHomeGridRows;
            if (parsed < config.home_tiles.min_grid_rows or parsed > config.home_tiles.max_grid_rows) return error.InvalidHomeGridRows;
            if (value.home.grid_rows == parsed) return false;
            value.home.grid_rows = parsed;
        },
        .home_cell_mode => {
            if (value.home.cell_mode == ui.home_cell_mode) return false;
            value.home.cell_mode = ui.home_cell_mode;
        },
        .home_tile_gap => {
            if (value.home.tile_gap == ui.home_tile_gap) return false;
            value.home.tile_gap = ui.home_tile_gap;
        },
        .home_outer_margin => {
            if (value.home.outer_margin == ui.home_outer_margin) return false;
            value.home.outer_margin = ui.home_outer_margin;
        },
        .home_lock_layout => {
            if (value.home.lock_layout == ui.home_lock_layout) return false;
            value.home.lock_layout = ui.home_lock_layout;
        },
        .home_wheel_paging => {
            if (value.home.wheel_paging == ui.home_wheel_paging) return false;
            value.home.wheel_paging = ui.home_wheel_paging;
        },
        .home_wheel_invert => {
            if (value.home.wheel_invert == ui.home_wheel_invert) return false;
            value.home.wheel_invert = ui.home_wheel_invert;
        },
        .home_pagination => {
            if (value.home.pagination_visibility == ui.home_pagination) return false;
            value.home.pagination_visibility = ui.home_pagination;
        },
    }
    return true;
}

fn restoreField(ui: *Ui, field: Field, value: config.Settings) !void {
    switch (field) {
        .memory => {
            @memset(&ui.memory_buffer, 0);
            _ = try std.fmt.bufPrint(&ui.memory_buffer, "{d}", .{value.default_memory_mb});
        },
        .connections => {
            @memset(&ui.connections_buffer, 0);
            _ = try std.fmt.bufPrint(&ui.connections_buffer, "{d}", .{value.download_connections});
        },
        .client_id => if (!std.mem.eql(u8, ui.client_id.items, value.microsoft_client_id)) {
            var text: std.ArrayList(u8) = .empty;
            try text.appendSlice(ui.a, value.microsoft_client_id);
            ui.client_id.deinit(ui.a);
            ui.client_id = text;
        },
        .game_launch => ui.game_launch_behavior = value.game_launch_behavior,
        .game_exit => ui.game_exit_behavior = value.game_exit_behavior,
        .cf_enabled => ui.curseforge_enabled = value.curseforge_enabled,
        .cf_terms => ui.curseforge_terms_approved = value.curseforge_terms_approved,
        .language => ui.language = value.language,
        .download_mirror => ui.download_mirror = value.download_mirror,
        .content_mirror => ui.content_mirror = value.content_mirror,
        .github_mirror => ui.github_mirror = value.github_mirror,
        .github_mirror_custom => if (!std.mem.eql(u8, ui.github_mirror_custom.items, value.github_mirror_custom)) {
            var text: std.ArrayList(u8) = .empty;
            try text.appendSlice(ui.a, value.github_mirror_custom);
            ui.github_mirror_custom.deinit(ui.a);
            ui.github_mirror_custom = text;
        },
        .auto_check_update => ui.auto_check_update = value.auto_check_update,
        .update_channel => ui.update_channel = value.update_channel,
        .disable_update_install => ui.disable_update_install = value.effectiveDisableUpdateInstall(),
        .home_grid_cols => {
            @memset(&ui.home_cols_buffer, 0);
            _ = try std.fmt.bufPrint(&ui.home_cols_buffer, "{d}", .{value.home.grid_cols});
        },
        .home_grid_rows => {
            @memset(&ui.home_rows_buffer, 0);
            _ = try std.fmt.bufPrint(&ui.home_rows_buffer, "{d}", .{value.home.grid_rows});
        },
        .home_cell_mode => ui.home_cell_mode = value.home.cell_mode,
        .home_tile_gap => ui.home_tile_gap = value.home.tile_gap,
        .home_outer_margin => ui.home_outer_margin = value.home.outer_margin,
        .home_lock_layout => ui.home_lock_layout = value.home.lock_layout,
        .home_wheel_paging => ui.home_wheel_paging = value.home.wheel_paging,
        .home_wheel_invert => ui.home_wheel_invert = value.home.wheel_invert,
        .home_pagination => ui.home_pagination = value.home.pagination_visibility,
    }
    ui.edits[@backingInt(field)] = .{};
}

fn finishSettings(ui: *Ui, store: *config.Store, preserve_cf_policy: bool) void {
    // Proxy failures never block unrelated ordinary settings.
    ui.proxy.finish(ui.proxy_controller, store);
    if (ui.restore_field) |field| {
        ui.restore_field = null;
        restoreField(ui, field, store.snapshot().settings) catch |err| {
            ui.failure = err;
            ui.retry_due = 0;
            return;
        };
        ui.failure = null;
        ui.auto_retry_count = 0;
        ui.retry_due = 0;
    }
    for (0..ui.edits.len) |i| if (!ui.edits[i].dirty) {
        restoreField(ui, @fromBackingInt(@intCast(i)), store.snapshot().settings) catch |err| {
            ui.failure = err;
            ui.retry_due = 0;
            return;
        };
    };
    if (ui.failure != null) {
        if (ui.retry_due != 0 and now() >= ui.retry_due and ui.dirty()) {
            ui.failure = null;
            ui.retry_due = 0;
        } else return;
    }
    var accepted: [field_count]bool = @splat(false);
    var candidate = store.snapshot().settings;
    var any = false;
    for (&ui.edits, 0..) |*state, i| {
        if (!state.dirty or state.failure != null or state.due > now()) continue;
        const field: Field = @fromBackingInt(@intCast(i));
        if (preserve_cf_policy and (field == .cf_enabled or field == .cf_terms)) continue;
        const changed = mergeField(ui, field, &candidate) catch |err| {
            state.failure = err;
            continue;
        };
        if (!changed) {
            state.* = .{};
            continue;
        }
        accepted[i] = true;
        any = true;
    }
    if (!any) return;
    var document = store.snapshot().*;
    var changed = false;
    for (accepted, 0..) |accept, i| if (accept) {
        changed = (mergeField(ui, @fromBackingInt(@intCast(i)), &document.settings) catch unreachable) or changed;
    };
    var reflow_arena = std.heap.ArenaAllocator.init(ui.a);
    defer reflow_arena.deinit();
    if (changed) {
        const prev_grid = store.snapshot().settings.home.gridSize();
        const next_grid = document.settings.home.gridSize();
        if (prev_grid.cols != next_grid.cols or prev_grid.rows != next_grid.rows) {
            const current_pages = config.home_tiles.resolve(document.home_pages);
            if (!config.home_tiles.allFitGrid(current_pages, next_grid)) {
                document.home_pages = config.home_tiles.reflowForGrid(reflow_arena.allocator(), current_pages, next_grid) catch |err| {
                    ui.failure = err;
                    ui.retry_due = 0;
                    return;
                };
            }
        }
    }
    if (changed) store.update(document) catch |err| {
        ui.failure = err;
        if (ui.auto_retry_count < max_auto_retries) {
            ui.auto_retry_count += 1;
            ui.retry_due = now() + auto_retry_delay_ns;
        } else {
            ui.retry_due = 0;
        }
        return;
    };
    for (accepted, 0..) |accept, i| if (accept) {
        ui.edits[i] = .{};
    };
    ui.failure = null;
    ui.auto_retry_count = 0;
    ui.retry_due = 0;
}

fn setNumber(buffer: []u8, text: []const u8) void {
    @memset(buffer, 0);
    @memcpy(buffer[0..text.len], text);
}

fn testRoot(tmp: *std.testing.TmpDir) ![]u8 {
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path);
    return std.testing.allocator.dupe(u8, path[0..len]);
}

test "settings draft owns strings and validates numeric boundaries" {
    var source = [_]u8{ 'p', 'u', 'b', 'l', 'i', 'c' };
    var ui = try Ui.init(std.testing.allocator, .{ .microsoft_client_id = &source });
    defer ui.deinit();
    @memset(&source, 'x');
    try std.testing.expectEqualStrings("public", (try ui.settings()).microsoft_client_id);
    for ([_][]const u8{ "", "0", "255", "1048577", "-256", "4294967296", "abc", "1.5" }) |text| {
        setNumber(&ui.memory_buffer, text);
        try std.testing.expectError(error.InvalidMemory, ui.settings());
    }
    for ([_][]const u8{ "256", "1048576" }) |text| {
        setNumber(&ui.memory_buffer, text);
        _ = try ui.settings();
    }
    for ([_][]const u8{ "", "0", "65", "65536", "-1", "a" }) |text| {
        setNumber(&ui.connections_buffer, text);
        try std.testing.expectError(error.InvalidDownloadConnections, ui.settings());
    }
    for ([_][]const u8{ "1", "64" }) |text| {
        setNumber(&ui.connections_buffer, text);
        _ = try ui.settings();
    }
}

test "settings public identifier rejects controls and invalid UTF8 but permits an empty gate" {
    var ui = try Ui.init(std.testing.allocator, .{});
    defer ui.deinit();
    _ = try ui.settings();
    for ([_][]const u8{ "bad\n", "bad\x00", "\xff", "\xc2\x85" }) |text| {
        ui.client_id.clearRetainingCapacity();
        try ui.client_id.appendSlice(ui.a, text);
        try std.testing.expectError(error.InvalidClientId, ui.settings());
    }
    ui.client_id.clearRetainingCapacity();
    try ui.client_id.appendNTimes(ui.a, 'a', 4097);
    try std.testing.expectError(error.InvalidClientId, ui.settings());
    ui.client_id.items.len = 4096;
    _ = try ui.settings();
}

test "settings autosave independently validates fields and flushes delayed changes" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer a.free(root);
    var store = try config.Store.init(a, std.testing.io, root);
    defer store.deinit();
    var ui = try Ui.init(a, store.snapshot().settings);
    defer ui.deinit();
    setNumber(&ui.memory_buffer, "0");
    ui.edited(.memory, true);
    ui.game_exit_behavior = .exit_launcher;
    ui.edited(.game_exit, false);
    var latest = store.snapshot().*;
    latest.settings.download_connections = 12;
    try store.update(latest);
    finish(&ui, &store);
    try std.testing.expectEqual(config.GameExitBehavior.exit_launcher, store.snapshot().settings.game_exit_behavior);
    try std.testing.expect(ui.edits[0].failure == null);
    ui.flush();
    finish(&ui, &store);
    try std.testing.expectEqual(error.InvalidMemory, ui.edits[0].failure.?);
    try std.testing.expectEqual(@as(u32, 2048), store.snapshot().settings.default_memory_mb);
    try std.testing.expectEqual(@as(u16, 12), store.snapshot().settings.download_connections);
    setNumber(&ui.memory_buffer, "4096");
    ui.edited(.memory, true);
    finish(&ui, &store);
    try std.testing.expectEqual(@as(u32, 2048), store.snapshot().settings.default_memory_mb);
    ui.flush();
    finish(&ui, &store);
    try std.testing.expect(!ui.dirty());
    try store.reconcile();
    try std.testing.expectEqual(@as(u32, 4096), store.snapshot().settings.default_memory_mb);
}

test "settings autosave flush retries after a transient save failure" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer a.free(root);
    var store = try config.Store.init(a, std.testing.io, root);
    defer store.deinit();
    var ui = try Ui.init(a, store.snapshot().settings);
    defer ui.deinit();
    setNumber(&ui.memory_buffer, "3072");
    ui.edited(.memory, false);
    ui.failure = error.AccessDenied;
    ui.retry_due = auto_retry_delay_ns;
    finish(&ui, &store);
    try std.testing.expectEqual(@as(u32, 2048), store.snapshot().settings.default_memory_mb);
    ui.flush();
    finish(&ui, &store);
    try std.testing.expect(ui.failure == null);
    try std.testing.expect(!ui.dirty());
    try std.testing.expectEqual(@as(u32, 3072), store.snapshot().settings.default_memory_mb);
}

test "settings finishSettings persists cf_terms without out-of-bounds" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer std.testing.allocator.free(root);
    var store = try config.Store.init(std.testing.allocator, std.testing.io, root);
    defer store.deinit();
    var ui = try Ui.init(std.testing.allocator, store.snapshot().settings);
    defer ui.deinit();

    ui.curseforge_terms_approved = true;
    ui.edits[@backingInt(Field.cf_terms)] = .{ .dirty = true, .due = 0 };
    finishSettings(&ui, &store, false);

    try std.testing.expect(store.snapshot().settings.curseforge_terms_approved);
    try std.testing.expect(!ui.edits[@backingInt(Field.cf_terms)].dirty);
}
