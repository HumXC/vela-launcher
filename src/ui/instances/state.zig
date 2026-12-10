const std = @import("std");
const config = @import("../../core/config.zig");
const theme = @import("../theme.zig");
const manager_module = @import("../../application/instances_manager.zig");
const task_view = @import("../instance_task_view.zig");
const i18n = @import("../i18n.zig");
const Allocator = std.mem.Allocator;

pub const metrics = struct {
    pub const control_font = theme.typography.body;
    pub const title_font = theme.typography.title;
    pub const sidebar_title_font = theme.typography.title;
    pub const version_font = theme.typography.heading;
    pub const date_font = theme.typography.caption;
    pub const group_gap = theme.spacing.group_gap;
    pub const row_gap = theme.spacing.row_gap;
    pub const card_gap = theme.style.cards.version_gap;
    pub const sidebar_padding = theme.spacing.sidebar_padding;
    pub const loading_diameter = theme.sizing.loading_diameter;
    pub const control_height = theme.sizing.control_height;
    pub const primary_height = theme.sizing.control_height;
    pub const card_height = theme.style.cards.version_height;
    pub const card_padding_x = theme.spacing.panel_compact_padding - theme.sizing.control_border;
    pub const card_padding_y = theme.style.cards.version_padding_y - theme.sizing.control_border;
    pub const check_diameter = theme.sizing.selection_diameter;
    pub const check_icon = theme.sizing.selection_icon;
};

pub const Mode = enum { none, create, packs, options, delete_confirm };
pub const CreateStep = enum { version, loader, confirm };
pub const VersionFilter = enum { release, snapshot, old };
pub const Action = enum { create, packs, edit, ask_delete, select, submit, confirm, close, cancel, background_task, close_task, retry_publication, choose_base, choose_loader_kind, choose_loader, load_loaders, next_step, previous_step, save_navigation, discard_navigation, cancel_navigation, leave };
pub const Pending = struct { action: Action, text: ?[]u8 = null, kind: config.Loader = .vanilla, force_refresh: bool = false };

/// Mutually exclusive dirty-navigation state; makes prompt-without-target impossible.
pub const NavigationState = union(enum) {
    none,
    prompting: Pending,
    saving: Pending,

    pub fn deinit(self: *NavigationState, a: Allocator) void {
        switch (self.*) {
            .none => {},
            .prompting, .saving => |p| if (p.text) |s| a.free(s),
        }
        self.* = .none;
    }
    pub fn isActive(self: NavigationState) bool {
        return self != .none;
    }
    pub fn isPrompting(self: NavigationState) bool {
        return self == .prompting;
    }
    pub fn isSaving(self: NavigationState) bool {
        return self == .saving;
    }
    pub fn target(self: NavigationState) ?Pending {
        return switch (self) {
            .none => null,
            .prompting, .saving => |p| p,
        };
    }
    pub fn take(self: *NavigationState) ?Pending {
        const result = self.target();
        self.* = .none;
        return result;
    }
    pub fn beginSaving(self: *NavigationState) void {
        switch (self.*) {
            .prompting => |p| self.* = .{ .saving = p },
            else => {},
        }
    }
    pub fn reopenPrompt(self: *NavigationState) void {
        switch (self.*) {
            .saving => |p| self.* = .{ .prompting = p },
            else => {},
        }
    }
};

pub const FocusRestore = struct {
    widget: ?u64 = null,
    subwindow: ?u64 = null,
    pending: bool = false,
};

pub const NameFocus = enum { idle, pending, layout_seen, done };

pub const WizardState = struct {
    step: CreateStep = .version,
    filter: VersionFilter = .release,
    search: [64]u8 = @splat(0),
    loader_search: [64]u8 = @splat(0),
    browse_loader: config.Loader = .fabric,
    generated_name: [201]u8 = @splat(0),
    name_custom: bool = false,
    name_focus: NameFocus = .idle,
    java_choice: @import("../java_creation_picker.zig").State = .{},
    favorites_choice: @import("../favorites_install_picker.zig").State = .{},
    options_sync: @import("../game_options_sync_picker.zig").State = .{},
    settings_expanded: bool = false,
};
pub const Draft = struct {
    id: ?[]u8 = null,
    name: [201]u8 = @splat(0),
    original_name: [201]u8 = @splat(0),
    original_java_path: [4097]u8 = @splat(0),
    original_min_memory: ?u32 = null,
    original_memory: ?u32 = null,
    original_debug: bool = false,
    original_disable_forge_early_window: bool = true,
    installed: bool = false,
    /// Launch-options persistence; the editor chooses a registered runtime.
    java_path: [4097]u8 = @splat(0),
    min_memory: [11]u8 = @splat(0),
    memory: [11]u8 = @splat(0),
    debug_launch: bool = false,
    disable_forge_early_window: bool = true,
    base: ?[]u8 = null,
    loader: config.Loader = .vanilla,
    loader_version: ?[]u8 = null,
    origin: ?config.Origin = null,

    pub fn deinit(self: *Draft, a: Allocator) void {
        if (self.id) |s| a.free(s);
        if (self.base) |s| a.free(s);
        if (self.loader_version) |s| a.free(s);
        if (self.origin) |o| {
            a.free(o.project_id);
            a.free(o.version_id);
        }
        self.* = .{};
    }

    pub fn fromInstance(a: Allocator, instance: config.Instance) !Draft {
        var draft: Draft = .{};
        errdefer draft.deinit(a);
        draft.id = try a.dupe(u8, instance.id);
        try setText(&draft.name, instance.name);
        try setText(&draft.original_name, instance.name);
        draft.base = try a.dupe(u8, instance.minecraft_version);
        draft.loader = instance.loader;
        if (instance.loader_version) |s| draft.loader_version = try a.dupe(u8, s);
        if (instance.java_path) |s| try setText(&draft.java_path, s);
        if (instance.min_memory_mb) |m| _ = try std.fmt.bufPrint(draft.min_memory[0 .. draft.min_memory.len - 1], "{d}", .{m});
        if (instance.max_memory_mb) |m| _ = try std.fmt.bufPrint(draft.memory[0 .. draft.memory.len - 1], "{d}", .{m});
        draft.debug_launch = instance.debug_launch;
        draft.disable_forge_early_window = instance.disable_forge_early_window;
        draft.installed = true;
        if (instance.java_path) |s| try setText(&draft.original_java_path, s);
        draft.original_min_memory = instance.min_memory_mb;
        draft.original_memory = instance.max_memory_mb;
        draft.original_debug = instance.debug_launch;
        draft.original_disable_forge_early_window = instance.disable_forge_early_window;
        if (instance.origin) |o| {
            const project = try a.dupe(u8, o.project_id);
            errdefer a.free(project);
            const version = try a.dupe(u8, o.version_id);
            draft.origin = .{ .kind = o.kind, .project_id = project, .version_id = version };
        }
        return draft;
    }

    pub fn ensureId(self: *Draft, a: Allocator, io: std.Io) !void {
        if (self.id != null) return;
        var random: [16]u8 = undefined;
        try io.randomSecure(&random);
        const id = try std.fmt.allocPrint(a, "instance-{s}", .{std.fmt.bytesToHex(random, .lower)});
        self.id = id;
    }

    pub fn value(self: *const Draft, mode: Mode, doc: *const config.Document) !config.Instance {
        const name = text(&self.name);
        try validateName(doc, name, if (mode == .options) self.id else null);
        const java = text(&self.java_path);
        if (!validText(java, true)) return error.InvalidJavaPath;
        const min_memory = try parseMemory(text(&self.min_memory));
        const memory = try parseMemory(text(&self.memory));
        if (min_memory) |minimum| if (minimum > (memory orelse doc.settings.default_memory_mb)) return error.InvalidMemory;
        const base = self.base orelse return error.MinecraftVersionRequired;
        if (!validText(base, false)) return error.InvalidMinecraftVersion;
        if (self.loader != .vanilla and self.loader_version == null) return error.LoaderVersionRequired;
        if (self.loader_version) |version| if (!validText(version, false)) return error.InvalidLoaderVersion;
        return .{ .id = self.id orelse return error.InvalidId, .name = name, .minecraft_version = base, .loader = self.loader, .loader_version = self.loader_version, .java_path = if (java.len == 0) null else java, .min_memory_mb = min_memory, .max_memory_mb = memory, .debug_launch = self.debug_launch, .disable_forge_early_window = self.disable_forge_early_window, .origin = self.origin };
    }
    pub fn original(self: *const Draft) !config.Instance {
        if (!self.installed) return error.InvalidAction;
        const java = text(&self.original_java_path);
        return .{ .id = self.id orelse return error.InvalidId, .name = text(&self.original_name), .minecraft_version = self.base orelse return error.MinecraftVersionRequired, .loader = self.loader, .loader_version = self.loader_version, .java_path = if (java.len == 0) null else java, .min_memory_mb = self.original_min_memory, .max_memory_mb = self.original_memory, .debug_launch = self.original_debug, .disable_forge_early_window = self.original_disable_forge_early_window, .origin = self.origin };
    }

    pub fn dirty(self: *const Draft) bool {
        if (!self.installed) return false;
        const min_memory = parseMemory(text(&self.min_memory)) catch return true;
        const memory = parseMemory(text(&self.memory)) catch return true;
        return !std.mem.eql(u8, text(&self.name), text(&self.original_name)) or
            !std.mem.eql(u8, text(&self.java_path), text(&self.original_java_path)) or
            min_memory != self.original_min_memory or memory != self.original_memory or self.debug_launch != self.original_debug or self.disable_forge_early_window != self.original_disable_forge_early_window;
    }
};

pub const Ui = struct {
    allocator: Allocator,
    draft: Draft = .{},
    mode: Mode = .none,
    pending: ?Pending = null,
    pending_deferred: bool = false,
    navigation: NavigationState = .none,
    focus: FocusRestore = .{},
    /// Recomputed by the page renderer; drawModal has no manager dependency.
    delete_confirmation_locked: bool = false,
    /// Incremented only after an admitted navigation executes; modal clicks do not count.
    navigation_serial: u64 = 0,
    exit_requested: bool = false,
    manage_requested: bool = false,
    failure: ?anyerror = null,
    alerted_failure: ?anyerror = null,
    task: task_view.State = .{},
    task_backgrounded: bool = false,
    task_can_cancel: bool = false,
    task_can_retry: bool = false,
    settings_failure_scroll_pending: bool = false,
    submitted: bool = false,
    /// The shared prerequisite owner supplies the popup until all stages JOIN.
    creation_active: bool = false,
    /// Recomputed per frame; avoid observing the underlying artifact task twice.
    creation_presented: bool = false,
    catalogue_requested: bool = false,
    wizard: WizardState = .{},
    /// Reassigned by page integration before drawing; never dereference between frames.
    java_preview: @import("../../application/version_preview_types.zig").Snapshot = .{},
    favorites_store: ?*@import("../../core/favorites.zig").Store = null,
    favorites_batch: ?*@import("../../application/favorites_batch_installer.zig").Controller = null,
    favorites_icons: ?*@import("../resource_icons.zig").Manager = null,
    game_presets: ?*@import("../../core/game_presets.zig").Store = null,

    pub fn init(a: Allocator) Ui {
        return .{ .allocator = a };
    }
    pub fn deinit(self: *Ui) void {
        self.wizard.favorites_choice.deinit(self.allocator);
        self.draft.deinit(self.allocator);
        self.task.deinit(self.allocator);
        if (self.pending) |p| if (p.text) |s| self.allocator.free(s);
        self.pending = null;
        self.pending_deferred = false;
        self.clearNavigation();
    }
    pub fn queue(self: *Ui, action: Action, borrowed: ?[]const u8) void {
        if (self.pending_deferred) return;
        if (action == .confirm and (self.submitted or self.pending != null or (self.mode == .delete_confirm and self.delete_confirmation_locked))) return;
        const owned = if (borrowed) |s| self.allocator.dupe(u8, s) catch |err| {
            self.failure = err;
            return;
        } else null;
        if (self.pending) |p| if (p.text) |s| self.allocator.free(s);
        self.pending = .{ .action = action, .text = owned };
    }
    pub fn blocksPackWorkflow(self: *const Ui) bool {
        return (self.mode != .none and self.mode != .options) or self.pending != null or
            self.navigation.isActive() or self.submitted;
    }
    fn clearNavigation(self: *Ui) void {
        self.navigation.deinit(self.allocator);
    }
    fn reset(self: *Ui) void {
        self.draft.deinit(self.allocator);
        self.mode = .none;
        self.submitted = false;
        self.settings_failure_scroll_pending = false;
        self.catalogue_requested = false;
        self.wizard.favorites_choice.deinit(self.allocator);
        self.wizard = .{};
    }
};

pub fn text(buffer: []const u8) []const u8 {
    return buffer[0 .. std.mem.indexOfScalar(u8, buffer, 0) orelse buffer.len];
}
pub fn setText(buffer: []u8, s: []const u8) !void {
    if (s.len >= buffer.len) return error.TextTooLong;
    @memset(buffer, 0);
    @memcpy(buffer[0..s.len], s);
}
pub fn validText(s: []const u8, allow_empty: bool) bool {
    if ((!allow_empty and s.len == 0) or !std.unicode.utf8ValidateSlice(s)) return false;
    var it = std.unicode.Utf8View.initUnchecked(s).iterator();
    while (it.nextCodepoint()) |cp| if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return false;
    return true;
}
pub fn parseMemory(s: []const u8) !?u32 {
    if (s.len == 0) return null;
    for (s) |ch| if (ch < '0' or ch > '9') return error.InvalidMemory;
    const memory = std.fmt.parseInt(u32, s, 10) catch return error.InvalidMemory;
    if (memory < 256 or memory > 1024 * 1024) return error.InvalidMemory;
    return memory;
}
pub fn validateName(doc: *const config.Document, name: []const u8, excluding: ?[]const u8) !void {
    if (!config.validId(name)) return error.InvalidInstanceName;
    for (doc.instances) |instance| {
        if (excluding) |id| if (std.mem.eql(u8, id, instance.id)) continue;
        if (std.ascii.eqlIgnoreCase(instance.name, name)) return error.DuplicateInstanceName;
    }
}
pub fn find(doc: *const config.Document, id: []const u8) !config.Instance {
    for (doc.instances) |instance| if (std.mem.eql(u8, instance.id, id)) return instance;
    return error.InstanceNotFound;
}
fn replaceOwned(a: Allocator, target: *?[]u8, borrowed: []const u8) !void {
    const owned = try a.dupe(u8, borrowed);
    if (target.*) |old| a.free(old);
    target.* = owned;
}

fn isNavigation(action: Action) bool {
    return switch (action) {
        .select, .create, .packs, .edit, .leave => true,
        else => false,
    };
}

pub fn syncSelected(ui: *Ui, store: *config.Store) !void {
    if (ui.submitted or ui.navigation.isActive() or ui.exit_requested) return;
    const instance = selectedInstance(store.snapshot()) orelse return;
    if (ui.mode == .options) {
        if (ui.draft.dirty()) return;
        if (ui.draft.id) |id| if (std.mem.eql(u8, id, instance.id)) return;
    } else if (ui.mode != .none) return;
    const draft = try Draft.fromInstance(ui.allocator, instance);
    ui.reset();
    ui.draft = draft;
    ui.mode = .options;
}

fn saveInstalled(ui: *Ui, store: *config.Store, manager: anytype) !void {
    if (manager.isBusy() or manager.snapshot().phase == .awaiting_publication) return error.Busy;
    const original = try ui.draft.original();
    if (!manager_module.sameInstance(original, try find(store.snapshot(), original.id))) return error.InstanceChanged;
    const updated = try ui.draft.value(.options, store.snapshot());
    if (!std.mem.eql(u8, original.name, updated.name)) {
        if (std.ascii.eqlIgnoreCase(original.name, updated.name)) return error.SameInstanceName;
        try manager.startRenameWithOptions(original, updated);
        ui.submitted = true;
        return;
    }
    var refreshed = try Draft.fromInstance(ui.allocator, updated);
    errdefer refreshed.deinit(ui.allocator);
    try manager.saveOptionsChecked(store, original, updated);
    ui.reset();
    ui.draft = refreshed;
    ui.mode = .options;
}

fn resumeNavigation(ui: *Ui, store: *config.Store, manager: anytype) anyerror!void {
    const destination = ui.navigation.target() orelse return;
    // A completed save or explicit discard authorizes this destination only.
    try performDirect(ui, store, manager, destination);
    ui.navigation_serial +%= 1;
    ui.clearNavigation();
}

fn perform(ui: *Ui, store: *config.Store, manager: anytype, p: Pending) !void {
    if (isNavigation(p.action)) {
        if (ui.mode == .delete_confirm) return error.Busy;
        if (manager.isBusy() or manager.snapshot().phase == .awaiting_publication) return error.Busy;
        if (ui.navigation.isActive()) return error.NavigationPending;
        const same_row = (p.action == .select or p.action == .edit) and ui.mode == .options and
            if (p.text) |id| if (ui.draft.id) |current| std.mem.eql(u8, id, current) else false else false;
        if (same_row) {
            ui.navigation_serial +%= 1;
            return;
        }
        if (ui.draft.installed and ui.draft.dirty()) {
            const owned = if (p.text) |s| try ui.allocator.dupe(u8, s) else null;
            ui.navigation = .{ .prompting = .{ .action = p.action, .text = owned, .kind = p.kind } };
            return;
        }
    }
    try performDirect(ui, store, manager, p);
    if (isNavigation(p.action)) ui.navigation_serial +%= 1;
}

fn performDirect(ui: *Ui, store: *config.Store, manager: anytype, p: Pending) !void {
    const doc = store.snapshot();
    switch (p.action) {
        .packs => {
            if (manager.isBusy() or manager.snapshot().phase == .awaiting_publication) return error.Busy;
            ui.reset();
            ui.mode = .packs;
        },
        .create => {
            if (manager.isBusy() or manager.snapshot().phase == .awaiting_publication) return error.Busy;
            var draft: Draft = .{};
            errdefer draft.deinit(ui.allocator);
            try draft.ensureId(ui.allocator, store.io);
            ui.reset();
            ui.draft = draft;
            ui.mode = .create;
            ui.catalogue_requested = true;
        },
        .edit, .ask_delete => {
            if (manager.isBusy() or manager.snapshot().phase == .awaiting_publication) return error.Busy;
            if (p.action == .ask_delete and (ui.submitted or ui.navigation.isActive())) return error.Busy;
            if (p.action == .ask_delete and ui.mode == .options) {
                if (ui.draft.id) |id| if (std.mem.eql(u8, id, p.text orelse return error.InvalidId)) {
                    ui.mode = .delete_confirm;
                    return;
                };
            }
            const draft = try Draft.fromInstance(ui.allocator, try find(doc, p.text orelse return error.InvalidId));
            ui.reset();
            ui.draft = draft;
            ui.mode = if (p.action == .edit) .options else .delete_confirm;
        },
        .select => {
            if (manager.isBusy() or manager.snapshot().phase == .awaiting_publication) return error.Busy;
            var draft = try Draft.fromInstance(ui.allocator, try find(doc, p.text orelse return error.InvalidId));
            errdefer draft.deinit(ui.allocator);
            try manager.select(store, draft.id.?);
            ui.reset();
            ui.draft = draft;
            ui.mode = .options;
        },
        .save_navigation => {
            if (!ui.navigation.isActive()) return error.NoPendingNavigation;
            try saveInstalled(ui, store, manager);
            if (ui.submitted) {
                ui.navigation.beginSaving();
            } else try resumeNavigation(ui, store, manager);
        },
        .discard_navigation => {
            if (!ui.navigation.isActive()) return error.NoPendingNavigation;
            if (manager.isBusy() or manager.snapshot().phase == .awaiting_publication) return error.Busy;
            try resumeNavigation(ui, store, manager);
        },
        .cancel_navigation => {
            ui.clearNavigation();
            ui.focus.pending = true;
        },
        .leave => {
            ui.reset();
            ui.exit_requested = true;
        },
        .close => {
            if (manager.isBusy() or manager.snapshot().phase == .awaiting_publication) return error.Busy;
            if (ui.mode == .delete_confirm) {
                closeDeleteConfirmation(ui);
            } else ui.reset();
        },
        .background_task => {
            if (ui.task.phase == .working) {
                ui.task.visible = false;
                ui.task_backgrounded = true;
                if (ui.mode == .create) ui.reset() else ui.submitted = false;
            }
        },
        .close_task => {
            if (ui.task.phase != .working and ui.task.phase != .awaiting_publication) ui.task.visible = false;
        },
        .cancel => {
            const current = manager.snapshot();
            // A worker can finish between the click and this deferred action.
            if (current.phase != .working) return;
            if (ui.task.task_id == null or ui.task.task_id != current.task_id) return;
            manager.cancel();
            ui.task.visible = false;
        },
        .retry_publication => {
            const current = manager.snapshot();
            if (current.phase != .awaiting_publication or current.failure == null) return error.NoPendingPublication;
            if (ui.task.task_id == null or ui.task.task_id != current.task_id) return error.NoPendingPublication;
            try manager.publish(store);
        },
        .next_step => {
            if (manager.isBusy() or manager.snapshot().phase == .awaiting_publication) return error.Busy;
            const before = ui.wizard.step;
            try advanceCreateStep(ui);
            if (before == .version) {
                try manager.loadLoaders(ui.draft.base.?, ui.wizard.browse_loader);
            } else try refreshGeneratedName(ui, doc);
        },
        .previous_step => {
            if (manager.isBusy() or manager.snapshot().phase == .awaiting_publication) return error.Busy;
            if (ui.mode != .create) return error.InvalidAction;
            try previousCreateStep(ui);
        },
        .choose_base => {
            try chooseBase(ui, doc, p.text orelse return error.MinecraftVersionRequired);
        },
        .choose_loader_kind => {
            if (ui.mode != .create or ui.wizard.step != .loader) return error.InvalidAction;
            if (p.kind == .vanilla) {
                if (manager.isBusy() or manager.snapshot().phase == .awaiting_publication) return error.Busy;
                clearLoader(ui);
                try refreshGeneratedName(ui, doc);
            } else {
                ui.wizard.browse_loader = p.kind;
                ui.wizard.loader_search = @splat(0);
                clearLoader(ui);
                try refreshGeneratedName(ui, doc);
                try manager.loadLoaders(ui.draft.base orelse return error.MinecraftVersionRequired, ui.wizard.browse_loader);
            }
        },
        .choose_loader => {
            try chooseLoader(ui, doc, p.kind, p.text orelse return error.LoaderVersionRequired);
        },
        .load_loaders => {
            const base = ui.draft.base orelse return error.MinecraftVersionRequired;
            if (p.force_refresh) try manager.refreshLoaders(base, ui.wizard.browse_loader) else try manager.loadLoaders(base, ui.wizard.browse_loader);
        },
        .submit => {
            if (manager.isBusy() or manager.snapshot().phase == .awaiting_publication) return error.Busy;
            if (ui.mode == .create and ui.wizard.step != .confirm) return error.WizardStepRequired;
            if (ui.mode != .create and ui.mode != .options) return error.InvalidAction;
            try ui.draft.ensureId(ui.allocator, store.io);
            const instance = try ui.draft.value(ui.mode, doc);
            switch (ui.mode) {
                .create => {
                    manager.setDownloadConnections(doc.settings.download_connections);
                    manager.startCreate(instance) catch |err| {
                        ui.task.failAdmission(ui.allocator, .creating, instance.name, err);
                        return err;
                    };
                },
                .options => {
                    try saveInstalled(ui, store, manager);
                    return;
                },
                else => return error.InvalidAction,
            }
            ui.submitted = true;
        },
        .confirm => {
            if (ui.submitted or manager.isBusy() or manager.snapshot().phase == .awaiting_publication) return error.Busy;
            const original = try find(doc, ui.draft.id orelse return error.InvalidId);
            if (!manager_module.sameInstance(original, try ui.draft.original())) return error.InstanceChanged;
            switch (ui.mode) {
                .delete_confirm => {
                    manager.startDelete(original) catch |err| {
                        ui.task.failAdmission(ui.allocator, .deleting, original.name, err);
                        return err;
                    };
                    // Accepted deletion leaves confirmation; submitted keeps the draft inert.
                    ui.mode = .options;
                },
                else => return error.InvalidAction,
            }
            ui.submitted = true;
        },
    }
}

/// Generic seam for state-only fixture tests; no widget construction is needed.
pub fn finishWithManager(ui: *Ui, store: *config.Store, manager: anytype) void {
    if (ui.pending) |p| {
        // Keep the user intent until tick has joined the canceled catalogue worker.
        const can_skip_catalogue = ui.mode == .create and ui.wizard.step == .loader and (p.action == .next_step or p.action == .previous_step or (p.action == .choose_loader_kind and p.kind == .vanilla));
        if (can_skip_catalogue and manager.isBusy()) {
            const state = manager.snapshot();
            if (state.operation == .loading_loaders) {
                ui.pending_deferred = true;
                manager.cancel();
                return;
            }
        }
        ui.pending_deferred = false;
        ui.pending = null;
        defer if (p.text) |s| ui.allocator.free(s);
        perform(ui, store, manager, p) catch |err| {
            ui.failure = err;
            if (p.action == .submit and ui.mode == .options) ui.settings_failure_scroll_pending = true;
            if (ui.navigation.isActive() and !ui.submitted) ui.navigation.reopenPrompt();
            return;
        };
        if (p.action == .close_task or p.action == .cancel or p.action == .background_task) return;
        ui.failure = null;
    }
    const snapshot = manager.snapshot();
    if (ui.submitted and (snapshot.phase == .failed or snapshot.phase == .canceled)) {
        ui.submitted = false;
        ui.failure = snapshot.failure;
        ui.navigation.reopenPrompt();
    }
    if (snapshot.phase == .awaiting_publication) {
        if (snapshot.failure) |err| ui.failure = err;
    } else if (ui.submitted and snapshot.phase == .complete) {
        ui.failure = null;
        ui.reset();
        if (ui.navigation.isActive()) resumeNavigation(ui, store, manager) catch |err| {
            ui.failure = err;
            ui.navigation.reopenPrompt();
            return;
        };
    }
    syncSelected(ui, store) catch |err| {
        ui.failure = err;
    };
}
pub fn finish(ui: *Ui, store: *config.Store, manager: *manager_module.Manager) void {
    finishWithManager(ui, store, manager);
}

/// Ordinary acquisition has the same foreground popup as the artifact worker.
/// Call only after root/floating widgets close; pack publication never enters here.
pub fn finishWithPreflight(ui: *Ui, store: *config.Store, manager: anytype, controller: anytype, services: anytype, allow_mutations: bool) void {
    if (!allow_mutations) {
        if (ui.pending) |pending| if (pending.text) |owned| ui.allocator.free(owned);
        ui.pending = null;
        ui.pending_deferred = false;
        return;
    }
    if (!ui.creation_active) {
        if (ui.pending) |pending| {
            if (pending.action == .submit and ui.mode == .create) {
                ui.pending = null;
                defer if (pending.text) |owned| ui.allocator.free(owned);
                startPreflight(ui, store, manager, controller, services) catch |err| {
                    ui.failure = err;
                    return;
                };
            } else {
                finishWithManager(ui, store, manager);
                return;
            }
        } else {
            finishWithManager(ui, store, manager);
            return;
        }
    }
    const snapshot = controller.creationSnapshot();
    const current = ui.task.task_id != null and ui.task.task_id == snapshot.task_id;
    syncTaskSnapshot(ui, snapshot);
    if (ui.pending) |pending| {
        ui.pending = null;
        defer if (pending.text) |owned| ui.allocator.free(owned);
        switch (pending.action) {
            .cancel => if (current and snapshot.phase == .working) {
                controller.cancel(services);
                ui.task.visible = false;
                return;
            },
            .background_task => if (snapshot.phase == .working) {
                ui.task.visible = false;
                ui.task_backgrounded = true;
                if (ui.mode == .create) ui.reset() else ui.submitted = false;
                return;
            },
            .leave => if (ui.task_backgrounded) {
                ui.exit_requested = true;
                return;
            },
            .close_task => if (snapshot.phase == .complete or snapshot.phase == .failed or snapshot.phase == .canceled) {
                ui.task.visible = false;
            },
            .retry_publication => {
                if (!current or snapshot.phase != .awaiting_publication or snapshot.failure == null) {
                    ui.failure = error.NoPendingPublication;
                    return;
                }
                controller.publishOrdinary(services, allow_mutations) catch |err| {
                    ui.failure = err;
                    return;
                };
                ui.failure = null;
                return;
            },
            else => {},
        }
    }
    if (snapshot.phase == .awaiting_publication) ui.failure = snapshot.failure;
    if (snapshot.phase == .complete) {
        ui.creation_active = false;
        if (ui.task_backgrounded) {
            ui.task_backgrounded = false;
            ui.submitted = false;
        } else {
            ui.reset();
        }
    } else if (snapshot.phase == .failed or snapshot.phase == .canceled) {
        ui.creation_active = false;
        ui.task_backgrounded = false;
        ui.submitted = false;
        ui.failure = snapshot.failure;
    }
}

fn startPreflight(ui: *Ui, store: *config.Store, manager: anytype, controller: anytype, services: anytype) !void {
    if (ui.submitted or manager.isBusy() or manager.snapshot().phase == .awaiting_publication) return error.Busy;
    if (ui.wizard.step != .confirm) return error.WizardStepRequired;
    try ui.draft.ensureId(ui.allocator, store.io);
    var instance = try ui.draft.value(.create, store.snapshot());
    const java_resolution = ui.wizard.java_choice.resolution();
    instance.java_path = java_resolution.java_path;
    manager.setDownloadConnections(store.snapshot().settings.download_connections);
    controller.startOrdinary(instance, java_resolution.policy, services) catch |err| {
        ui.task.failAdmission(ui.allocator, .creating, text(&ui.draft.name), err);
        return err;
    };
    if (ui.favorites_batch) |batch_ctrl| {
        const snap = batch_ctrl.resolveSnapshot();
        if (std.mem.eql(u8, snap.minecraft_version, instance.minecraft_version) and snap.loader == instance.loader) {
            if (ui.wizard.favorites_choice.collectSelected(ui.allocator, snap)) |targets| {
                defer ui.allocator.free(targets);
                if (targets.len != 0) batch_ctrl.queueForInstance(instance.id, targets) catch {};
            } else |_| {}
        }
    }
    if (ui.game_presets) |preset_store| {
        if (ui.wizard.options_sync.selectedSource(store.snapshot(), preset_store)) |source| {
            preset_store.queueSyncForInstance(instance.id, source) catch {};
        }
    }
    ui.submitted = true;
    ui.creation_active = true;
    ui.task_backgrounded = false;
    ui.failure = null;
}

pub fn advanceCreateStep(ui: *Ui) !void {
    if (ui.mode != .create) return error.InvalidAction;
    const base = ui.draft.base orelse return error.MinecraftVersionRequired;
    if (!validText(base, false) or !supportedMinecraft(base)) return error.InvalidMinecraftVersion;
    switch (ui.wizard.step) {
        .version => ui.wizard.step = .loader,
        .loader => {
            if (ui.draft.loader != .vanilla and ui.draft.loader_version == null) return error.LoaderVersionRequired;
            ui.wizard.step = .confirm;
            if (ui.wizard.name_focus == .idle and !ui.wizard.name_custom) {
                ui.wizard.name_focus = .pending;
            }
        },
        .confirm => return error.InvalidAction,
    }
}

pub fn previousCreateStep(ui: *Ui) !void {
    if (ui.mode != .create) return error.InvalidAction;
    ui.wizard.step = switch (ui.wizard.step) {
        .version => return error.InvalidAction,
        .loader => .version,
        .confirm => .loader,
    };
    if (ui.wizard.name_focus == .pending or ui.wizard.name_focus == .layout_seen) ui.wizard.name_focus = .idle;
}

pub fn loaderTitle(kind: config.Loader) []const u8 {
    return switch (kind) {
        .vanilla => i18n.t().instances.no_mod_loader,
        .fabric => "Fabric",
        .forge => "Forge",
        .neoforge => "NeoForge",
        .quilt => "Quilt",
    };
}

/// Generates a free default only; callers must never apply it to custom input.
pub fn defaultName(buffer: []u8, doc: *const config.Document, base: []const u8, kind: config.Loader) ![]const u8 {
    var suffix: usize = 1;
    while (true) : (suffix += 1) {
        const loader = if (kind == .vanilla) "" else loaderTitle(kind);
        const candidate = if (suffix == 1)
            try std.fmt.bufPrint(buffer, "{s}{s}{s}", .{ base, if (kind == .vanilla) "" else "-", loader })
        else
            try std.fmt.bufPrint(buffer, "{s}{s}{s}-{d}", .{ base, if (kind == .vanilla) "" else "-", loader, suffix });
        validateName(doc, candidate, null) catch |err| switch (err) {
            error.DuplicateInstanceName => continue,
            else => return err,
        };
        return candidate;
    }
}

pub fn observeNameEdit(ui: *Ui) void {
    if (!std.mem.eql(u8, text(&ui.draft.name), text(&ui.wizard.generated_name))) {
        ui.wizard.name_custom = true;
        if (ui.wizard.name_focus != .done) ui.wizard.name_focus = .idle;
    }
}

pub fn refreshGeneratedName(ui: *Ui, doc: *const config.Document) !void {
    observeNameEdit(ui);
    if (ui.wizard.name_custom) return;
    var buffer: [200]u8 = undefined;
    const generated = try defaultName(&buffer, doc, ui.draft.base orelse return error.MinecraftVersionRequired, ui.draft.loader);
    try setText(&ui.draft.name, generated);
    try setText(&ui.wizard.generated_name, generated);
}

fn clearLoader(ui: *Ui) void {
    if (ui.draft.loader_version) |old| ui.allocator.free(old);
    ui.draft.loader_version = null;
    ui.draft.loader = .vanilla;
}

pub fn chooseBase(ui: *Ui, doc: *const config.Document, base: []const u8) !void {
    if (ui.mode != .create or ui.wizard.step != .version) return error.InvalidAction;
    if (!supportedMinecraft(base)) return error.InvalidMinecraftVersion;
    if (ui.draft.base) |current| if (std.mem.eql(u8, current, base)) return;
    try replaceOwned(ui.allocator, &ui.draft.base, base);
    clearLoader(ui);
    try refreshGeneratedName(ui, doc);
}

pub fn chooseLoader(ui: *Ui, doc: *const config.Document, kind: config.Loader, version: []const u8) !void {
    if (ui.mode != .create or ui.wizard.step != .loader) return error.InvalidAction;
    if (kind == .vanilla or kind != ui.wizard.browse_loader or !validText(version, false)) return error.InvalidLoaderVersion;
    const selected = ui.draft.loader == kind and if (ui.draft.loader_version) |current| std.mem.eql(u8, current, version) else false;
    if (selected) {
        clearLoader(ui);
    } else {
        try replaceOwned(ui.allocator, &ui.draft.loader_version, version);
        ui.draft.loader = kind;
    }
    try refreshGeneratedName(ui, doc);
}

pub fn supportedMinecraft(id: []const u8) bool {
    if (std.mem.startsWith(u8, id, "1.")) {
        var parts = std.mem.splitScalar(u8, id[2..], '.');
        const minor_text = parts.next() orelse return false;
        const minor = std.fmt.parseInt(u32, minor_text[0 .. std.mem.indexOfScalar(u8, minor_text, '-') orelse minor_text.len], 10) catch return false;
        if (minor != 7) return minor > 7;
        const patch_text = parts.next() orelse return false;
        const patch = std.fmt.parseInt(u32, patch_text[0 .. std.mem.indexOfScalar(u8, patch_text, '-') orelse patch_text.len], 10) catch return false;
        return patch >= 10;
    }
    // Weekly snapshots from the 1.8 era onward; older alpha/beta IDs never match.
    if (id.len >= 6 and id[2] == 'w') {
        const year = std.fmt.parseInt(u32, id[0..2], 10) catch return false;
        const week = std.fmt.parseInt(u32, id[3..5], 10) catch return false;
        return year > 14 or (year == 14 and week >= 26);
    }
    const end = std.mem.indexOfScalar(u8, id, '.') orelse return false;
    const major = std.fmt.parseInt(u32, id[0..end], 10) catch return false;
    return major >= 2;
}

pub fn settingsMode(mode: Mode) bool {
    return mode == .options or mode == .delete_confirm;
}

pub fn closeDeleteConfirmation(ui: *Ui) void {
    ui.mode = .options;
    ui.focus.pending = true;
}

pub fn catalogueMatches(kind: []const u8, filter: VersionFilter) bool {
    return std.mem.eql(u8, kind, if (filter == .snapshot) "snapshot" else "release");
}

pub fn syncTaskSnapshot(ui: *Ui, snapshot: manager_module.Snapshot) void {
    ui.task.observe(ui.allocator, snapshot) catch |err| {
        ui.failure = err;
    };
    const current = ui.task.task_id != null and ui.task.task_id == snapshot.task_id;
    ui.task_can_cancel = current and snapshot.phase == .working;
    ui.task_can_retry = current and snapshot.phase == .awaiting_publication and snapshot.failure != null;
    // Renaming stays in its form; task identity still guards publication retries.
    if (ui.task.operation == .renaming) ui.task.visible = false;
}

pub fn taskFailureOwned(ui: *const Ui) bool {
    return ui.task.operation != .renaming and ui.failure != null and ui.task.available() and ui.failure == ui.task.failure;
}

pub fn selectedInstance(doc: *const config.Document) ?config.Instance {
    return find(doc, doc.selected_instance orelse return null) catch null;
}

pub fn failureMessage(err: anyerror) []const u8 {
    const shared = @import("../error_text.zig");
    return switch (err) {
        error.TlsCertificateInvalid => i18n.t().instances.err_tls_cert,
        error.TransferFailed, error.TransportFailed => i18n.t().instances.err_transfer,
        error.TlsFailure => i18n.t().instances.err_tls,
        error.InvalidMemory => i18n.t().instances.err_invalid_memory,
        error.InstanceNameUnchanged => i18n.t().instances.err_name_unchanged,
        error.InstanceReferenced => i18n.t().instances.err_referenced,
        error.MissingInstallReceipt => i18n.t().instances.err_missing_receipt,
        error.InvalidInstallReceipt, error.InstallReceiptMismatch => i18n.t().instances.err_invalid_receipt,
        error.FileBusy => i18n.t().instances.err_file_busy,
        error.InstanceRunning => i18n.t().instances.err_instance_running,
        error.PermanentDeletionIncomplete => i18n.t().instances.err_deletion_incomplete,
        error.UnsupportedDirectoryLink => i18n.t().instances.err_unsupported_link,
        error.JavaAmbiguous => i18n.t().instances.err_java_ambiguous,
        else => shared.common(err) orelse @errorName(err),
    };
}

test "installation failure messages name the known cause without unrelated troubleshooting" {
    for ([_]anyerror{ error.NetworkConnectionFailed, error.ConnectionFailed, error.NameResolutionFailed, error.TimedOut, error.TlsCertificateInvalid, error.TransferFailed, error.HttpStatus }) |err| {
        const message = failureMessage(err);
        try std.testing.expect(!std.mem.eql(u8, message, @errorName(err)));
        try std.testing.expect(std.mem.indexOf(u8, message, "磁盘") == null);
        try std.testing.expect(std.mem.indexOf(u8, message, "权限") == null);
    }
    for ([_]anyerror{ error.NoSpaceLeft, error.DiskQuota, error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem }) |err| {
        const message = failureMessage(err);
        try std.testing.expect(!std.mem.eql(u8, message, @errorName(err)));
        try std.testing.expect(std.mem.indexOf(u8, message, "网络") == null);
    }
}

test "instance reference protection explains the actual blocker" {
    const message = failureMessage(error.InstanceReferenced);
    try std.testing.expect(std.mem.indexOf(u8, message, "继承或引用") != null);
    try std.testing.expect(std.mem.indexOf(u8, message, "网络") == null);
    try std.testing.expect(!std.mem.eql(u8, message, @errorName(error.InstanceReferenced)));
    try std.testing.expect(!std.mem.eql(u8, failureMessage(error.MissingInstallReceipt), @errorName(error.MissingInstallReceipt)));
}

test "draft ID allocation failure remains empty and safely retries without replacing an existing ID" {
    const a = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var draft: Draft = .{};
    defer draft.deinit(a);
    try std.testing.expectError(error.OutOfMemory, draft.ensureId(failing.allocator(), std.testing.io));
    try std.testing.expect(draft.id == null);
    draft.deinit(failing.allocator());
    try std.testing.expect(draft.id == null);
    try draft.ensureId(a, std.testing.io);
    const generated_id = draft.id.?;
    try std.testing.expect(std.mem.startsWith(u8, generated_id, "instance-"));
    try std.testing.expectEqual(@as(usize, 41), generated_id.len);
    try draft.ensureId(failing.allocator(), std.testing.io);
    try std.testing.expect(draft.id.?.ptr == generated_id.ptr);
    try std.testing.expectEqualStrings(generated_id, draft.id.?);

    var existing: Draft = .{ .id = try a.dupe(u8, "pending-valid-id") };
    defer existing.deinit(a);
    const existing_id = existing.id.?;
    try existing.ensureId(failing.allocator(), std.testing.io);
    try std.testing.expect(existing.id.?.ptr == existing_id.ptr);
    try std.testing.expectEqualStrings("pending-valid-id", existing.id.?);
}
