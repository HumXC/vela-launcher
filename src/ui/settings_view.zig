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
const R = dvui.Rect;

const Field = enum { memory, connections, client_id, game_exit, cf_enabled, cf_terms };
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
    game_exit_behavior: config.GameExitBehavior,
    curseforge_enabled: bool,
    curseforge_terms_approved: bool,
    edits: [6]EditState = @splat(.{}),
    last_focus: ?dvui.Id = null,
    retry_requested: bool = false,
    restore_field: ?Field = null,
    failure: ?anyerror = null,
    alerted_failure: ?anyerror = null,
    alerted_key_failure: ?anyerror = null,
    alerted_credential_failure: ?anyerror = null,
    saved: bool = false,
    key_editor: masked_key.Editor = .{},
    key_pending: ?KeyRequest = null,
    key_failure: ?anyerror = null,
    key_discard_queued: bool = false,
    confirm_remove: bool = false,
    proxy: proxy_ui.Draft,
    /// Optional external runtime binding; existing fixtures need not instantiate workers.
    proxy_controller: ?*proxy_controller.Controller = null,

    pub fn init(a: std.mem.Allocator, initial_settings: config.Settings) !Ui {
        var self: Ui = .{ .a = a, .game_exit_behavior = initial_settings.game_exit_behavior, .curseforge_enabled = initial_settings.curseforge_enabled, .curseforge_terms_approved = initial_settings.curseforge_terms_approved, .proxy = try proxy_ui.Draft.init(initial_settings.proxy) };
        errdefer self.client_id.deinit(a);
        try self.client_id.appendSlice(a, initial_settings.microsoft_client_id);
        _ = try std.fmt.bufPrint(&self.memory_buffer, "{d}", .{initial_settings.default_memory_mb});
        _ = try std.fmt.bufPrint(&self.connections_buffer, "{d}", .{initial_settings.download_connections});
        return self;
    }

    pub fn deinit(self: *Ui) void {
        self.clearKey();
        self.proxy.deinit();
        self.client_id.deinit(self.a);
        self.client_id = .empty;
        self.edits = @splat(.{});
        self.failure = null;
        self.saved = false;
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
        self.saved = false;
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
        self.proxy.flush();
    }

    pub fn dirty(self: *const Ui) bool {
        for (self.edits) |state| if (state.dirty) return true;
        return false;
    }

    fn retry(self: *Ui) void {
        self.failure = null;
        self.retry_requested = true;
        self.flush();
    }

    fn edited(self: *Ui, field: Field, delayed: bool) void {
        self.last_focus = if (dvui.current_window != null) dvui.focusedWidgetId() else null;
        self.edits[@backingInt(field)] = .{ .dirty = true, .due = now() + (if (delayed) @as(i128, 500 * std.time.ns_per_ms) else 0) };
        self.saved = false;
        self.failure = null;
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
        return .{ .default_memory_mb = memory, .download_connections = connections, .microsoft_client_id = client_id, .game_exit_behavior = self.game_exit_behavior, .curseforge_enabled = self.curseforge_enabled, .curseforge_terms_approved = self.curseforge_terms_approved };
    }
};

fn failureText(failure: anyerror) []const u8 {
    return switch (failure) {
        error.InvalidMemory => "内存必须为 256 至 1048576 MiB 的整数",
        error.InvalidDownloadConnections => "下载连接数必须为 1 至 64 的整数",
        error.InvalidClientId => "Microsoft 客户端 ID 含无效字符或超过 4096 字节",
        else => "保存失败",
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
    const configured = settings.curseforge_credential_ref != null;
    if (!configured) ui.confirm_remove = false;
    const editor = dvui.box(@src(), .{}, .{ .expand = .horizontal, .padding = R.all(0), .margin = R.all(0) });
    defer editor.deinit();
    components.fieldLabel(@src(), "CurseForge API 密钥");
    const action = components.formActions(@src(), .{ .save_label = "保存密钥", .save_enabled = ui.key_pending == null and keyAllowed(.save_key, snapshot, content_busy) and ui.key_editor.readyForSave() });
    if (action == .cancel) ui.key_discard_queued = true;
    components.text(@src(), if (configured) "已配置" else "未配置", theme.colors.muted);
    const result = result: {
        const row = fieldRow(@src());
        defer row.deinit();
        const drawn = ui.key_editor.draw(@src(), components.entryOptions("CurseForge API 密钥", .{ .gap_after = 0 }));
        if (drawn.edited) ui.key_failure = null;
        if (drawn.cancel) ui.key_discard_queued = true;
        if (!ui.key_discard_queued and (action == .save or drawn.submit)) ui.requestKey(.save_key, snapshot, content_busy) catch |err| {
            ui.key_failure = err;
        };
        _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.spacing.row_gap) });
        const remove_allowed = configured and ui.key_pending == null and keyAllowed(.remove_key, snapshot, content_busy);
        if (components.iconButton(@src(), "移除 API 密钥", dvui.entypo.trash, .{ .enabled = remove_allowed })) {
            ui.clearKey();
            ui.confirm_remove = true;
        }
        if (components.iconButton(@src(), "恢复凭据状态", dvui.entypo.cw, .{ .enabled = ui.key_pending == null and keyAllowed(.recover_key, snapshot, content_busy) })) ui.requestKey(.recover_key, snapshot, content_busy) catch |err| {
            ui.key_failure = err;
        };
        break :result drawn;
    };
    switch (result.status) {
        .invalid_input => components.text(@src(), "密钥含无效字符", theme.colors.danger),
        .too_long => components.text(@src(), "密钥超过 512 字节", theme.colors.danger),
        else => {},
    }
    if (ui.confirm_remove) {
        components.text(@src(), "确认移除 CurseForge API 密钥？", theme.colors.danger);
        switch (components.formActions(@src(), .{ .save_label = "确认移除 API 密钥", .cancel_label = "取消移除", .save_enabled = configured and ui.key_pending == null and keyAllowed(.remove_key, snapshot, content_busy) })) {
            .save => ui.requestKey(.remove_key, snapshot, content_busy) catch |err| {
                ui.key_failure = err;
            },
            .cancel => ui.clearKey(),
            .none => {},
        }
    }
    if (snapshot.cleanup_pending) {
        components.text(@src(), "凭据变更已保存，清理尚未完成", theme.colors.danger);
    } else if (snapshot.recovery_required) {
        components.text(@src(), "凭据状态需要恢复", theme.colors.danger);
    } else if (snapshot.publication_pending) {
        components.text(@src(), "正在保存凭据配置", theme.colors.muted);
    } else if (snapshot.busy) {
        components.text(@src(), "正在处理凭据", theme.colors.muted);
    } else if (snapshot.committed) {
        components.text(@src(), if (configured) "密钥配置已保存" else "密钥已移除", theme.colors.muted);
    }
    const failure: ?anyerror = if (ui.key_failure) |err| err else snapshot.failure;
    if (components.shouldAlert(failure, &ui.alerted_key_failure)) |err| {
        components.alert(@src(), "凭据操作失败", components.fmt("凭据操作失败（{s}）", .{@errorName(err)}));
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
    const page = dvui.box(@src(), .{}, .{ .expand = .both, .padding = R.all(0), .margin = R.all(0) });
    defer page.deinit();
    components.title(@src(), "设置");
    defer {
        if (ui.last_focus != dvui.focusedWidgetId()) for (&ui.edits) |*state| {
            state.due = 0;
        };
        if (ui.failure == null) for (ui.edits) |state| {
            if (state.dirty and state.failure == null and state.due > now()) dvui.timer(page.data().id.update("settings-autosave"), 50_000);
        };
    }
    {
        const scroll = components.scrollBody(@src());
        defer scroll.deinit();
        {
            const panel = components.formPanel(@src(), .{ .tag = "settings-resources" });
            defer panel.deinit();
            const fields = components.formRow(@src());
            defer fields.deinit();
            {
                const cell = fields.cell(@src(), 0);
                defer cell.deinit();
                components.fieldLabel(@src(), "默认游戏内存（MiB）");
                {
                    const row = fieldRow(@src());
                    defer row.deinit();
                    if (components.entry(@src(), "默认游戏内存（MiB）", &ui.memory_buffer, .{ .gap_after = 0, .digits_only = true, .tag = "默认游戏内存" })) ui.edited(.memory, true);
                    drawFieldReset(ui, .memory);
                }
                drawFieldStatus(ui, .memory);
            }
            {
                const cell = fields.cell(@src(), 1);
                defer cell.deinit();
                components.fieldLabel(@src(), "下载连接数");
                {
                    const row = fieldRow(@src());
                    defer row.deinit();
                    if (components.entry(@src(), "下载连接数", &ui.connections_buffer, .{ .gap_after = 0, .digits_only = true, .tag = "下载连接数" })) ui.edited(.connections, true);
                    drawFieldReset(ui, .connections);
                }
                drawFieldStatus(ui, .connections);
            }
        }
        {
            const panel = components.formPanel(@src(), .{ .tag = "settings-game-exit" });
            defer panel.deinit();
            components.fieldLabel(@src(), "游戏结束后");
            const modes = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .max_size_content = .width(360), .padding = R.all(0), .margin = R.all(0) });
            defer modes.deinit();
            if (components.button(@src(), "显示启动器", .{ .primary = ui.game_exit_behavior == .restore_launcher })) {
                ui.game_exit_behavior = .restore_launcher;
                ui.edited(.game_exit, false);
            }
            if (components.button(@src(), "退出启动器", .{ .primary = ui.game_exit_behavior == .exit_launcher })) {
                ui.game_exit_behavior = .exit_launcher;
                ui.edited(.game_exit, false);
            }
        }
        {
            const panel = components.formPanel(@src(), .{ .tag = "settings-microsoft" });
            defer panel.deinit();
            components.fieldLabel(@src(), "Microsoft 客户端 ID");
            {
                const row = fieldRow(@src());
                defer row.deinit();
                const entry = dvui.textEntry(@src(), .{ .text = .{ .array_list = .{ .backing = &ui.client_id, .allocator = ui.a, .limit = 4096 } } }, components.entryOptions("Microsoft 客户端 ID", .{ .gap_after = 0 }));
                if (entry.text_changed) ui.edited(.client_id, true);
                entry.deinit();
                drawFieldReset(ui, .client_id);
            }
            drawFieldStatus(ui, .client_id);
        }
        {
            const panel = components.formPanel(@src(), .{ .tag = "settings-curseforge" });
            defer panel.deinit();
            const policy_enabled = credential_failure == null and (if (controller) |active| !active.lease() and !content_busy else true);
            if (components.toggle(@src(), &ui.curseforge_enabled, "CurseForge", policy_enabled)) ui.edited(.cf_enabled, false);
            if (components.checkbox(@src(), &ui.curseforge_terms_approved, "已确认 CurseForge 接入条款", policy_enabled)) ui.edited(.cf_terms, false);
            if (controller) |active| drawCredentials(ui, active.snapshot(), settings, content_busy);
            if (components.shouldAlert(credential_failure, &ui.alerted_credential_failure)) |err| {
                components.alert(@src(), "CurseForge 密钥不可用", components.fmt("密钥不可用（{s}）", .{@errorName(err)}));
            }
        }
        proxy_ui.draw(&ui.proxy, ui.proxy_controller, settings);
        const status = dvui.box(@src(), .{}, .{ .expand = .horizontal, .min_size_content = .height(104), .max_size_content = .height(104) });
        defer status.deinit();
        if (components.shouldAlert(ui.failure, &ui.alerted_failure)) |err| {
            components.alert(@src(), "设置未保存", components.fmt("设置未保存（{s}），请重试", .{@errorName(err)}));
        }
        const message = if (ui.failure != null) "设置未保存，请重试" else if (ui.dirty()) "部分修改尚未保存，请检查输入或等待当前操作完成" else "有效修改将自动保存";
        components.text(@src(), message, theme.colors.muted);
        if (components.button(@src(), "重试保存", .{ .enabled = ui.failure != null })) ui.retry();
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
    if (components.iconButton(@src(), "恢复已保存值", dvui.entypo.cw, .{ .enabled = ui.edits[@backingInt(field)].dirty })) ui.restore_field = field;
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
        .game_exit => ui.game_exit_behavior = value.game_exit_behavior,
        .cf_enabled => ui.curseforge_enabled = value.curseforge_enabled,
        .cf_terms => ui.curseforge_terms_approved = value.curseforge_terms_approved,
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
            return;
        };
    }
    for (0..ui.edits.len) |i| if (!ui.edits[i].dirty) {
        restoreField(ui, @fromBackingInt(@intCast(i)), store.snapshot().settings) catch |err| {
            ui.failure = err;
            return;
        };
    };
    if (ui.failure != null) return;
    var accepted: [6]bool = @splat(false);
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
    ui.retry_requested = false;
    var document = store.snapshot().*;
    var changed = false;
    for (accepted, 0..) |accept, i| if (accept) {
        changed = (mergeField(ui, @fromBackingInt(@intCast(i)), &document.settings) catch unreachable) or changed;
    };
    if (changed) store.update(document) catch |err| {
        ui.failure = err;
        ui.saved = false;
        return;
    };
    for (accepted, 0..) |accept, i| if (accept) {
        ui.edits[i] = .{};
    };
    ui.saved = !ui.dirty();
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

