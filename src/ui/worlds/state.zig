//! World management UI state, drafts, deferred intents, and post-frame lifecycle.
const std = @import("std");
const dvui = @import("dvui");
const config = @import("../../core/config.zig");
const worlds = @import("../../core/worlds.zig");
const worlds_manager = @import("../../application/worlds_manager.zig");
const local_time = @import("../local_time.zig");
const components = @import("../components.zig");
const i18n = @import("../i18n.zig");
const A = std.mem.Allocator;
const Part = @FieldType(worlds.BackupRef, "part");

pub const Operation = enum { copy, rename_display, rename_folder, restore, delete };

pub const OwnedDirectoryOpen = struct {
    arena: std.heap.ArenaAllocator,
    source: config.Instance,
    folder: []const u8,

    fn init(a: A, source: config.Instance, folder: []const u8) !OwnedDirectoryOpen {
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const owned = arena.allocator();
        const owned_source = try cloneInstance(owned, source);
        const owned_folder = try owned.dupe(u8, folder);
        return .{ .arena = arena, .source = owned_source, .folder = owned_folder };
    }

    fn deinit(self: *OwnedDirectoryOpen) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

fn cloneInstance(a: A, value: config.Instance) !config.Instance {
    var result = value;
    result.id = try a.dupe(u8, value.id);
    result.name = try a.dupe(u8, value.name);
    result.minecraft_version = try a.dupe(u8, value.minecraft_version);
    if (value.loader_version) |v| result.loader_version = try a.dupe(u8, v);
    if (value.java_path) |v| result.java_path = try a.dupe(u8, v);
    if (value.origin) |v| result.origin = .{ .kind = v.kind, .project_id = try a.dupe(u8, v.project_id), .version_id = try a.dupe(u8, v.version_id) };
    return result;
}

pub const OwnedRequest = struct {
    arena: std.heap.ArenaAllocator,
    source: config.Instance,
    value: worlds_manager.Request,

    fn init(a: A, source: config.Instance, request: worlds_manager.Request) !OwnedRequest {
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const owned = arena.allocator();
        const value: worlds_manager.Request = switch (request) {
            .backup => |v| .{ .backup = try owned.dupe(u8, v) },
            .copy => |v| .{ .copy = .{ .folder = try owned.dupe(u8, v.folder), .target = try cloneInstance(owned, v.target), .target_folder = try owned.dupe(u8, v.target_folder), .confirmed = v.confirmed } },
            .rename_display => |v| .{ .rename_display = .{ .folder = try owned.dupe(u8, v.folder), .name = try owned.dupe(u8, v.name), .confirmed = v.confirmed } },
            .rename_folder => |v| .{ .rename_folder = .{ .folder = try owned.dupe(u8, v.folder), .name = try owned.dupe(u8, v.name), .confirmed = v.confirmed } },
            .restore => |v| .{ .restore = .{ .backup_id = try owned.dupe(u8, v.backup_id), .part = v.part, .target_folder = try owned.dupe(u8, v.target_folder), .confirmed = v.confirmed } },
            .delete => |v| .{ .delete = .{ .folder = try owned.dupe(u8, v.folder), .confirmed = v.confirmed } },
        };
        const owned_source = try cloneInstance(owned, source);
        return .{ .arena = arena, .source = owned_source, .value = value };
    }

    fn deinit(self: *OwnedRequest) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const Draft = struct {
    arena: std.heap.ArenaAllocator,
    operation: Operation,
    source: config.Instance,
    folder: []const u8,
    display_name: []const u8,
    backup_id: []const u8 = "",
    part: Part = .original,
    target_id: ?[]const u8 = null,
    name: [1025]u8 = @splat(0),
    name_too_long: bool = false,
    confirmed: bool = false,
    replace_backed_up: bool = false,
    open: bool = true,

    pub fn init(a: A, operation: Operation, source: config.Instance, folder: []const u8, display_name: []const u8, initial_name: []const u8) !Draft {
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const owned = arena.allocator();
        const owned_source = try cloneInstance(owned, source);
        const owned_folder = try owned.dupe(u8, folder);
        const owned_name = try owned.dupe(u8, display_name);
        var result: Draft = .{ .arena = arena, .operation = operation, .source = owned_source, .folder = owned_folder, .display_name = owned_name };
        result.name_too_long = initial_name.len >= result.name.len;
        if (!result.name_too_long) @memcpy(result.name[0..initial_name.len], initial_name);
        return result;
    }

    pub fn deinit(self: *Draft) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn setTarget(self: *Draft, id: []const u8) !void {
        const owned = self.arena.allocator();
        const next = try owned.dupe(u8, id);
        if (self.target_id) |old| owned.free(old);
        self.target_id = next;
        self.confirmed = false;
        self.replace_backed_up = false;
    }

    pub fn request(self: *const Draft, doc: *const config.Document) !worlds_manager.Request {
        if (!self.confirmed) return error.ConfirmationRequired;
        const source = findInstance(doc, self.source.id) orelse return error.InstanceNotFound;
        if (!sameInstance(source, self.source)) return error.SelectionChanged;
        const name = std.mem.sliceTo(&self.name, 0);
        if (self.name_too_long) return error.NameTooLong;
        if (self.operation != .delete and (name.len == 0 or !std.unicode.utf8ValidateSlice(name))) return error.InvalidWorldName;
        if (self.operation != .rename_display and self.operation != .delete and !worlds.validFolder(name)) return error.UnsafeWorldName;
        return switch (self.operation) {
            .copy => blk: {
                const target = findInstance(doc, self.target_id orelse return error.TargetRequired) orelse return error.InstanceNotFound;
                if (std.mem.eql(u8, target.id, source.id)) return error.SameInstance;
                break :blk .{ .copy = .{ .folder = self.folder, .target = target, .target_folder = name, .confirmed = self.replace_backed_up } };
            },
            .rename_display => .{ .rename_display = .{ .folder = self.folder, .name = name, .confirmed = true } },
            .rename_folder => .{ .rename_folder = .{ .folder = self.folder, .name = name } },
            .restore => .{ .restore = .{ .backup_id = self.backup_id, .part = self.part, .target_folder = name, .confirmed = self.replace_backed_up } },
            .delete => .{ .delete = .{ .folder = self.folder, .confirmed = true } },
        };
    }
};

pub const Ui = struct {
    allocator: A,
    failure: ?anyerror = null,
    alerted_failure: ?anyerror = null,
    alerted_snapshot_failure: ?anyerror = null,
    draft: ?Draft = null,
    selected_world: ?[]u8 = null,
    backups_expanded: bool = false,
    context_open: bool = false,
    context_pos: dvui.Point.Natural = .{},
    context_folder: ?[]u8 = null,
    context_menu_rect: dvui.Rect.Physical = .{},
    context_opened_frame: bool = false,
    pending_select: ?[]u8 = null,
    select_queued: bool = false,
    refresh_queued: bool = false,
    cancel_queued: bool = false,
    draft_action: components.FormAction = .none,
    requests: std.ArrayList(OwnedRequest) = .empty,
    synced_id: ?[]u8 = null,
    synced_name: ?[]u8 = null,
    sync_initialized: bool = false,
    page_active: bool = false,
    entry_refresh_pending: bool = false,
    was_running: bool = false,
    return_refresh_after_ns: ?i128 = null,
    watch_refresh_after_ns: ?i128 = null,
    directory_open: ?OwnedDirectoryOpen = null,

    pub fn init(a: A) !Ui {
        return .{ .allocator = a };
    }

    /// Record the visible route every frame, even when service dispatch is gated.
    pub fn setPageActive(self: *Ui, active: bool) void {
        if (active and !self.page_active) self.entry_refresh_pending = true;
        if (!active) {
            self.entry_refresh_pending = false;
            self.return_refresh_after_ns = null;
            self.watch_refresh_after_ns = null;
            self.closeContextMenu();
        }
        self.page_active = active;
    }

    pub fn deinit(self: *Ui) void {
        self.closeDraft();
        self.releaseDirectoryOpen();
        if (self.selected_world) |v| self.allocator.free(v);
        if (self.context_folder) |v| self.allocator.free(v);
        if (self.pending_select) |v| self.allocator.free(v);
        if (self.synced_id) |v| self.allocator.free(v);
        if (self.synced_name) |v| self.allocator.free(v);
        self.releaseRequests();
        self.requests.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn releaseDirectoryOpen(self: *Ui) void {
        if (self.directory_open) |*intent| intent.deinit();
        self.directory_open = null;
    }

    pub fn queueDirectoryOpen(self: *Ui, source: config.Instance, folder: []const u8) !void {
        const next = try OwnedDirectoryOpen.init(self.allocator, source, folder);
        self.releaseDirectoryOpen();
        self.directory_open = next;
    }

    pub fn closeDraft(self: *Ui) void {
        if (self.draft) |*draft| draft.deinit();
        self.draft = null;
    }

    pub fn releaseRequests(self: *Ui) void {
        for (self.requests.items) |*request| request.deinit();
        self.requests.clearRetainingCapacity();
    }

    pub fn queueSelect(self: *Ui, id: ?[]const u8) !void {
        const next = if (id) |v| try self.allocator.dupe(u8, v) else null;
        if (self.pending_select) |old| self.allocator.free(old);
        self.pending_select = next;
        self.select_queued = true;
    }

    pub fn queueRequest(self: *Ui, source: config.Instance, value: worlds_manager.Request) !void {
        var owned = try OwnedRequest.init(self.allocator, source, value);
        errdefer owned.deinit();
        try self.requests.append(self.allocator, owned);
    }

    pub fn queueDraft(self: *Ui, doc: *const config.Document) !void {
        const draft = &(self.draft orelse return error.NoDraft);
        const request = try draft.request(doc);
        try self.queueRequest(draft.source, request);
        self.draft_action = .save;
    }

    pub fn finishDraft(self: *Ui, action: components.FormAction, accepted: bool) void {
        if (action == .cancel or (action == .save and accepted)) {
            self.closeDraft();
            self.failure = null;
        }
    }

    pub fn selectWorld(self: *Ui, folder: []const u8) !void {
        if (sameId(self.selected_world, folder)) return;
        const next = try self.allocator.dupe(u8, folder);
        if (self.selected_world) |old| self.allocator.free(old);
        self.selected_world = next;
    }

    pub fn openContextMenu(self: *Ui, folder: []const u8, pos: dvui.Point.Natural) !void {
        const next = try self.allocator.dupe(u8, folder);
        if (self.context_folder) |old| self.allocator.free(old);
        self.context_folder = next;
        self.context_pos = pos;
        self.context_open = true;
        self.context_opened_frame = true;
    }

    pub fn closeContextMenu(self: *Ui) void {
        self.context_open = false;
        self.context_opened_frame = false;
        self.context_menu_rect = .{};
    }

    pub fn openWorld(self: *Ui, operation: Operation, source: config.Instance, world: worlds.World) !void {
        const next = try Draft.init(self.allocator, operation, source, world.folder, world.displayName(), if (operation == .rename_display) world.displayName() else world.folder);
        self.closeDraft();
        self.draft = next;
        self.failure = null;
    }

    pub fn openBackup(self: *Ui, source: config.Instance, backup: worlds.Backup) !void {
        if (!backupRestorable(backup)) return error.InvalidManifest;
        const folder = backup.source_folder.?;
        var next = try Draft.init(self.allocator, .restore, source, "", folder, folder);
        errdefer next.deinit();
        next.backup_id = try next.arena.allocator().dupe(u8, backup.id);
        next.part = backup.part;
        self.closeDraft();
        self.draft = next;
        self.failure = null;
    }
};

pub fn backupRestorable(backup: worlds.Backup) bool {
    return backup.manifest_error == null and worlds.validRecoveryId(backup.id) and
        config.validId(backup.source_instance orelse return false) and
        worlds.validFolder(backup.source_folder orelse return false);
}

pub fn findInstance(doc: *const config.Document, id: []const u8) ?config.Instance {
    for (doc.instances) |instance| if (std.mem.eql(u8, id, instance.id)) return instance;
    return null;
}
pub fn selectedInstance(doc: *const config.Document) ?config.Instance {
    return findInstance(doc, doc.selected_instance orelse return null);
}
pub fn sameInstance(a: config.Instance, b: config.Instance) bool {
    return std.mem.eql(u8, a.id, b.id) and std.mem.eql(u8, a.name, b.name);
}
pub fn sameId(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |v| return if (b) |w| std.mem.eql(u8, v, w) else false;
    return b == null;
}
pub const fmt = components.fmt;

pub fn failureText(err: anyerror) []const u8 {
    return switch (err) {
        error.WorldLocked => i18n.t().worlds.err_locked,
        error.WorldLockUnsupported => i18n.t().worlds.err_lock_unsupported,
        error.WorldLockChanged => i18n.t().worlds.err_lock_changed,
        error.InstanceRunning => i18n.t().worlds.err_instance_running,
        error.InstanceBusy, error.Busy => i18n.t().worlds.err_busy,
        error.SelectionChanged => i18n.t().worlds.err_selection_changed,
        error.InstanceNotFound => i18n.t().worlds.err_instance_not_found,
        error.TargetRequired => i18n.t().worlds.err_target_required,
        else => @import("../error_text.zig").common(err) orelse i18n.fmt(i18n.t().worlds.err_generic_fmt, .{ .err = @errorName(err) }),
    };
}

pub fn operationText(operation: ?worlds.Operation) []const u8 {
    return if (operation) |value| switch (value) {
        .backup => i18n.t().worlds.backup_op_backup,
        .restore => i18n.t().worlds.backup_op_restore,
        .copy => i18n.t().worlds.backup_op_copy,
        .rename => i18n.t().worlds.backup_op_rename,
        .rename_display_name => i18n.t().worlds.backup_op_rename_display,
        .delete => i18n.t().worlds.backup_op_delete,
    } else i18n.t().worlds.backup_op_unknown;
}
pub fn timestamp(ms: i64) []const u8 {
    const buffer = dvui.currentWindow().arena().alloc(u8, 16) catch return i18n.t().worlds.unknown;
    return local_time.format(buffer, ms) orelse i18n.t().worlds.unknown;
}
pub fn title(operation: Operation) []const u8 {
    return switch (operation) {
        .copy => i18n.t().worlds.op_copy_title,
        .rename_display => i18n.t().worlds.op_rename_display_title,
        .rename_folder => i18n.t().worlds.op_rename_folder_title,
        .restore => i18n.t().worlds.op_restore_title,
        .delete => i18n.t().worlds.op_delete_title,
    };
}

const SelectionSync = enum { unchanged, scanned, deferred };

fn mutationPending(manager: *const worlds_manager.Manager) bool {
    if (manager.active) |job| if (job.request != null) return true;
    if (manager.pending) |job| if (job.request != null) return true;
    return false;
}

fn syncSelection(ui: *Ui, store: *config.Store, manager: *worlds_manager.Manager) !SelectionSync {
    const desired = selectedInstance(store.snapshot());
    const id: ?[]const u8 = if (desired) |v| v.id else null;
    const name: ?[]const u8 = if (desired) |v| v.name else null;
    const snapshot = manager.snapshot();
    const matches = if (desired) |v| if (snapshot.instance) |current| sameInstance(v, current) else false else snapshot.instance == null;
    if (matches and ui.sync_initialized and sameId(ui.synced_id, id) and sameId(ui.synced_name, name)) return .unchanged;
    // select() cancels active jobs; wait until a mutation has published its result.
    if (!matches and mutationPending(manager)) return .deferred;
    const next_id = if (id) |v| try ui.allocator.dupe(u8, v) else null;
    errdefer if (next_id) |v| ui.allocator.free(v);
    const next_name = if (name) |v| try ui.allocator.dupe(u8, v) else null;
    errdefer if (next_name) |v| ui.allocator.free(v);
    const changed = ui.sync_initialized or !matches;
    if (!matches) try manager.select(desired);
    if (ui.synced_id) |old| ui.allocator.free(old);
    if (ui.synced_name) |old| ui.allocator.free(old);
    ui.synced_id = next_id;
    ui.synced_name = next_name;
    ui.sync_initialized = true;
    if (changed) {
        if (ui.selected_world) |old| ui.allocator.free(old);
        ui.selected_world = null;
        ui.backups_expanded = false;
        ui.closeContextMenu();
        ui.closeDraft();
    }
    return if (!matches and desired != null) .scanned else .unchanged;
}
fn applyRequest(owned: *const OwnedRequest, store: *config.Store, manager: *worlds_manager.Manager) !void {
    const selected = selectedInstance(store.snapshot()) orelse return error.SelectionChanged;
    const snapshot = manager.snapshot();
    const current = snapshot.instance orelse return error.SelectionChanged;
    if (!sameInstance(owned.source, selected) or !sameInstance(owned.source, current)) return error.SelectionChanged;
    if (owned.value == .copy) {
        const target = findInstance(store.snapshot(), owned.value.copy.target.id) orelse return error.InstanceNotFound;
        if (!sameInstance(target, owned.value.copy.target)) return error.SelectionChanged;
    }
    try manager.perform(owned.value);
}

/// Call only AFTER ALL root widgets and floating windows have been closed.
/// Every queued request is released even when Store/Manager rejects it; never auto-retry.
pub fn finish(ui: *Ui, store: *config.Store, manager: *worlds_manager.Manager) void {
    if (!ui.page_active) return;
    defer ui.releaseRequests();
    const draft_action = ui.draft_action;
    ui.draft_action = .none;
    if (draft_action == .cancel) {
        ui.releaseRequests();
        ui.finishDraft(draft_action, false);
    }
    defer ui.releaseDirectoryOpen();
    const refresh = ui.refresh_queued;
    ui.refresh_queued = false;
    if (ui.cancel_queued) {
        ui.cancel_queued = false;
        manager.cancel();
    }
    if (ui.select_queued) {
        ui.select_queued = false;
        defer {
            if (ui.pending_select) |id| ui.allocator.free(id);
            ui.pending_select = null;
        }
        var document = store.snapshot().*;
        if (ui.pending_select) |id| {
            const instance = findInstance(&document, id) orelse {
                ui.failure = error.InstanceNotFound;
                return;
            };
            if (!sameId(document.selected_instance, instance.id)) document.selected_world = null;
            document.selected_instance = instance.id;
        } else {
            document.selected_instance = null;
            document.selected_world = null;
        }
        store.update(document) catch |err| {
            ui.failure = err;
            return;
        };
    }
    const sync = syncSelection(ui, store, manager) catch |err| {
        ui.failure = err;
        ui.entry_refresh_pending = false;
        return;
    };
    if (sync == .deferred) return;
    const selected_inst = selectedInstance(store.snapshot());
    const has_selected_instance = selected_inst != null;
    const running_now = if (selected_inst) |inst| manager.isRunning(inst.id) else false;
    if (ui.was_running and !running_now) ui.entry_refresh_pending = true;
    ui.was_running = running_now;
    // A matching pending/active read already fulfills this entry. Never replace
    // it on another render or reentry; mutations keep the entry pending instead.
    if (ui.entry_refresh_pending and !mutationPending(manager)) {
        ui.entry_refresh_pending = false;
        if (has_selected_instance and sync != .scanned and !manager.snapshot().loading) {
            manager.refresh() catch |err| {
                ui.failure = err;
            };
        }
    }
    if (refresh and has_selected_instance and sync != .scanned and !manager.snapshot().worker_active) {
        manager.refresh() catch |err| {
            ui.failure = err;
        };
    }
    if (has_selected_instance and sync != .scanned and !mutationPending(manager) and ui.draft == null and !ui.context_open) {
        const now = dvui.frameTimeNS();
        if (manager.pollWatch()) {
            ui.watch_refresh_after_ns = now + 250 * std.time.ns_per_ms;
        } else if (!manager.isWatchActive() and running_now and ui.watch_refresh_after_ns == null) {
            ui.watch_refresh_after_ns = now + 2 * std.time.ns_per_s;
        }
        if (ui.watch_refresh_after_ns) |after_ns| {
            if (now >= after_ns) {
                ui.watch_refresh_after_ns = null;
                manager.refreshSilent() catch {};
            } else if (manager.isWatchActive()) {
                dvui.refresh(null, @src(), null);
            }
        }
        if (manager.hasBackgroundWork()) dvui.refresh(null, @src(), null);
    }
    for (ui.requests.items) |*request| {
        applyRequest(request, store, manager) catch |err| {
            ui.failure = err;
            continue;
        };
        ui.finishDraft(draft_action, true);
        ui.failure = null;
    }
    if (ui.directory_open) |*intent| {
        const selected = selectedInstance(store.snapshot()) orelse {
            ui.failure = error.SelectionChanged;
            return;
        };
        if (!sameInstance(intent.source, selected)) {
            ui.failure = error.SelectionChanged;
            return;
        }
        const uri = manager.worldDirectoryUri(intent.source, intent.folder) catch |err| {
            ui.failure = err;
            return;
        };
        defer manager.allocator.free(uri);
        // dvui.openURL only allows HTTP(S); the SDL backend supports file URIs.
        dvui.currentWindow().backend.openURL(uri, true) catch |err| {
            ui.failure = err;
            return;
        };
        ui.return_refresh_after_ns = dvui.frameTimeNS() + std.time.ns_per_s;
        ui.failure = null;
    }
}
