//! Owns the pack page, independent discovery and transactional creation lifecycle.
const std = @import("std");
const dvui = @import("dvui");
const catalog = @import("../application/pack_catalog.zig");
const install = @import("../application/pack_install_controller.zig");
const view = @import("pack_view.zig");
const i18n = @import("i18n.zig");
const instances_ui = @import("instances_view.zig");
const config = @import("../core/config.zig");
const paths_mod = @import("../core/instances.zig");
const providers = @import("../core/content_providers.zig");
const pack_cache = @import("../core/pack_cache_index.zig");
const favorites_mod = @import("../core/favorites.zig");
const content = @import("../core/content_install.zig");
const manifest = @import("../core/content_manifest.zig");
const creation = @import("../application/instance_creation_controller.zig");
const model = @import("model.zig");
const A = std.mem.Allocator;
pub const Page = struct {
    allocator: A,
    io: std.Io,
    ui: view.Ui,
    browser: catalog.Controller,
    installer: install.Controller,
    lookup: enum { none, search, versions } = .none,
    opening: bool = false,
    policy: catalog.CurseForgePolicy = .{},
    inspection_policy: catalog.CurseForgePolicy = .{},
    inspected_archive: [32769]u8 = @splat(0),
    pending_query: [513]u8 = @splat(0),
    pending_minecraft: [65]u8 = @splat(0),
    pending_loader: usize = 0,
    pending_provider: usize = 0,
    pending_offset: u32 = 0,
    download_connections: u16 = 8,
    download_budget: *@import("../core/downloader.zig").Budget,
    favorites: ?*favorites_mod.Store = null,
    favorites_batch: ?*@import("../application/favorites_batch_installer.zig").Controller = null,
    game_presets: ?*@import("../core/game_presets.zig").Store = null,
    pub fn init(a: A, io: std.Io, paths: *const paths_mod.Paths, coordinator: *creation.Controller, download_budget: *@import("../core/downloader.zig").Budget) !Page {
        var browser = try catalog.Controller.init(a, io, .{ .transport_options = .{ .allow_curseforge = true, .download_budget = download_budget, .cache_root = paths.cache } });
        errdefer browser.deinit();
        const installer = try install.Controller.init(a, io, paths, coordinator, .{ .backend_options = .{ .transport_options = .{ .download_budget = download_budget, .cache_root = paths.cache } } });
        var ui = view.Ui.init(a);
        ui.icon_cache = @import("resource_icons.zig").Manager.init(a, io);
        return .{ .allocator = a, .io = io, .ui = ui, .browser = browser, .installer = installer, .download_budget = download_budget };
    }
    pub fn deinit(self: *Page, services: install.Services) void {
        self.ui.deinit();
        self.browser.deinit();
        self.installer.deinit(services);
    }
    pub fn pinned(self: *const Page) bool {
        return self.installer.ownership().pinned;
    }
    pub fn presentationBusy(self: *const Page) bool {
        return if (self.ui.icon_cache) |*icons| icons.busy() else false;
    }
    pub fn configure(self: *Page, policy: catalog.CurseForgePolicy, connections: u16) !void {
        self.download_connections = connections;
        if (std.meta.eql(self.policy, policy)) return;
        if (self.pinned()) return error.Busy;
        if (self.browser.current != null or self.browser.retired != null) {
            self.browser.cancel();
            self.lookup = .none;
            return; // Retry after tick retires canceled workers without blocking the UI.
        }
        var replacement = try catalog.Controller.init(self.allocator, self.io, .{ .transport_options = .{ .allow_curseforge = true, .download_budget = self.download_budget, .cache_root = self.browser.options.transport_options.cache_root }, .curseforge = policy });
        errdefer replacement.deinit();
        self.browser.deinit();
        self.browser = replacement;
        self.policy = policy;
        self.lookup = .none;
    }
    fn resetInstaller(self: *Page, services: install.Services) !void {
        if (self.installer.isBusy() or self.pinned()) return error.Busy;
        var options = self.installer.core.options;
        options.backend_options.download_connections = self.download_connections;
        options.backend_options.transport_options.allow_curseforge = true;
        // Official CDN documented at https://blog.curseforge.com/introducing-api-key-authentication-for-curseforge-file-downloads/
        options.backend_options.transport_options.approved_download_hosts = &.{ "cdn.modrinth.com", "edge.forgecdn.net" };
        options.backend_options.source_policy = self.policy;
        const next = try install.Controller.init(self.allocator, self.io, &self.installer.core.paths, self.installer.core.creation, options);
        self.installer.deinit(services);
        self.installer = next;
        self.inspection_policy = self.policy;
        self.opening = false;
        self.ui.task_visible = false;
    }
    fn readArchive(self: *Page, services: install.Services) !void {
        try self.resetInstaller(services);
        const path = view.text(&self.ui.archive);
        try self.installer.inspectLocal(path);
        self.ui.task_visible = true;
        self.ui.return_route = .local;
        try view.setText(&self.inspected_archive, path);
    }
    fn cancelIcons(self: *Page) void {
        if (self.ui.icon_cache) |*icons| icons.cancelAll();
    }
    pub fn cancelPresentation(self: *Page) void {
        self.cancelIcons();
        self.lookup = .none;
        self.opening = false;
        self.ui.discardPicker();
    }
    pub fn syncActive(self: *Page, active: bool, services: install.Services) void {
        if (active and !self.ui.active) {
            if (self.ui.icon_cache) |*icons| icons.resetRequests();
        }
        if (self.ui.active and !active) {
            self.browser.cancel();
            self.lookup = .none;
            self.ui.discardPicker();
            if (!self.pinned()) {
                // The confirmation draft owns its inspected plan until the user backs out.
                if (self.ui.route != .confirm) self.installer.cancel(services);
                self.opening = false;
            }
        }
        if (active and !self.ui.active and !self.ui.searched and self.lookup == .none and self.ui.route == .catalog) self.search(0, true) catch |err| {
            self.ui.failure = err;
        };
        if (!active) self.cancelIcons();
        self.ui.active = active;
    }
    /// Presentation work only; the application runtime advances catalog and installer.
    pub fn tickPresentation(self: *Page, services: install.Services, allowed: bool) void {
        if (!allowed) self.cancelIcons();
        if (self.ui.icon_cache) |*icons| icons.poll(self.browser.options.transport_options);
        if (allowed) self.tickResults(services) catch |err| {
            self.ui.failure = err;
        };
    }
    fn tickResults(self: *Page, services: install.Services) !void {
        const result = self.browser.snapshot();
        if (!result.busy and self.lookup != .none) {
            const kind = self.lookup;
            self.lookup = .none;
            if (self.ui.active) {
                if (result.failure) |err| {
                    // When viewing a downloaded pack offline, keep its locally loaded cached versions.
                    if (!(kind == .versions and self.ui.prefer_cached_version and self.ui.versions.len > 0)) {
                        self.ui.failure = err;
                    }
                } else {
                    switch (kind) {
                        .search => {
                            try self.ui.acceptCatalog(result.catalog, result.total);
                            if (self.ui.icon_cache) |*icons| icons.resetRequests();
                            self.ui.submitted_query = self.pending_query;
                            self.ui.submitted_minecraft = self.pending_minecraft;
                            self.ui.submitted_loader = self.pending_loader;
                            self.ui.submitted_provider = self.pending_provider;
                            self.ui.offset = self.pending_offset;
                            self.ui.catalog_scroll = .{};
                        },
                        .versions => {
                            const cached = try self.allocator.alloc(bool, result.versions.len);
                            defer self.allocator.free(cached);
                            const cache_root = self.browser.options.transport_options.cache_root;
                            for (result.versions, cached) |v, *slot| {
                                slot.* = if (cache_root) |root| pack_cache.isVersionCached(self.allocator, self.io, root, v) else false;
                            }
                            try self.ui.acceptVersions(result.versions, cached, self.ui.prefer_cached_version);
                        },
                        .none => unreachable,
                    }
                }
            }
        }
        const state = self.installer.snapshot();
        if (self.opening and !state.busy) {
            self.opening = false;
            if (self.ui.active and state.phase == .ready) {
                if (self.browser.options.transport_options.cache_root) |root| {
                    if (self.ui.project) |project| if (self.ui.version()) |version| {
                        pack_cache.record(self.allocator, self.io, root, project, version) catch {};
                    };
                }
                self.ui.return_route = .detail;
                self.ui.task_visible = false;
                try self.confirm(services);
            }
        }
        // Local inspection stays on the file page; failures remain in the task modal.
        if (self.ui.route == .local and state.phase == .ready) self.ui.task_visible = false;
        if (self.ui.picker_ticket) |ticket| if (self.ui.picker_service) |picker| if (picker.take(ticket)) |receipt| {
            var owned = receipt;
            defer owned.deinit();
            const manual = self.ui.picker_manual;
            self.ui.picker_ticket = null;
            self.ui.picker_manual = null;
            if (!self.ui.active) return;
            if (owned.failure) |err| return err;
            if (owned.path) |path| {
                if (manual) |index| try self.selectManual(index, path) else {
                    try view.setText(&self.ui.archive, path);
                    try self.readArchive(services);
                }
            }
        };
    }
    fn confirm(self: *Page, services: install.Services) !void {
        const state = self.installer.snapshot();
        const pack = state.pack_plan orelse return error.MissingInspection;
        var choices: std.ArrayList(install.OptionalChoice) = .empty;
        defer choices.deinit(self.allocator);
        for (0..pack.sourceFileCount()) |index| {
            const file = pack.sourceFile(index);
            if (!file.required) try choices.append(self.allocator, .{ .path = file.record.path, .include = file.selected orelse false });
        }
        try self.installer.setDecisions(state.manual_files, choices.items);
        try view.setText(&self.ui.name, i18n.t().pack.default_instance_name);
        if (pack.name.len < self.ui.name.len and config.validId(pack.name)) try view.setText(&self.ui.name, pack.name);
        var suffix: usize = 2;
        const base = try self.allocator.dupe(u8, view.text(&self.ui.name));
        defer self.allocator.free(base);
        while (true) : (suffix += 1) {
            instances_ui.validateName(services.store.snapshot(), view.text(&self.ui.name), null) catch |err| {
                if (err != error.DuplicateInstanceName) return err;
                const next = try std.fmt.allocPrint(self.allocator, "{s} {d}", .{ base, suffix });
                defer self.allocator.free(next);
                try view.setText(&self.ui.name, next);
                continue;
            };
            break;
        }
        self.ui.route = .confirm;
        self.ui.failure = null;
        self.ui.detail_scroll = .{};
        self.ui.java_choice = .{};
        self.ui.favorites_choice.reset(self.allocator);
        self.ui.options_sync.reset();
    }
    fn loader(choice: usize) ?@import("../core/config.zig").Loader {
        return switch (choice) {
            1 => .fabric,
            2 => .forge,
            3 => .neoforge,
            4 => .quilt,
            else => null,
        };
    }
    fn filter(self: *Page) catalog.Filter {
        const game = std.mem.trim(u8, view.text(&self.ui.submitted_minecraft), " ");
        return .{ .minecraft_version = if (game.len == 0) null else game, .loader = loader(self.ui.submitted_loader) };
    }
    fn loadCachedCatalog(self: *Page, query: [513]u8, minecraft: [65]u8, selected_loader: usize) !void {
        self.browser.cancel();
        self.lookup = .none;
        const game = std.mem.trim(u8, view.text(&minecraft), " ");
        const mc_opt: ?[]const u8 = if (game.len == 0) null else game;
        const loader_opt = loader(selected_loader);
        var projects: std.ArrayList(providers.Project) = .empty;
        defer projects.deinit(self.allocator);
        var loaded: ?pack_cache.Owned = if (self.browser.options.transport_options.cache_root) |root| try pack_cache.load(self.allocator, self.io, root) else null;
        defer if (loaded) |*owned| owned.deinit();
        if (loaded) |owned| {
            for (owned.entries) |entry| {
                if (!pack_cache.matchesFilter(entry, view.text(&query), mc_opt, loader_opt)) continue;
                var duplicate = false;
                for (projects.items) |existing| {
                    if (existing.provider == entry.provider and std.mem.eql(u8, existing.id, entry.project_id)) {
                        duplicate = true;
                        break;
                    }
                }
                if (!duplicate) try projects.append(self.allocator, pack_cache.toProject(entry));
            }
        }
        try self.ui.acceptCatalog(projects.items, projects.items.len);
        if (self.ui.icon_cache) |*icons| icons.resetRequests();
        self.ui.submitted_query = query;
        self.ui.submitted_minecraft = minecraft;
        self.ui.submitted_loader = selected_loader;
        self.ui.submitted_provider = 2;
        self.ui.offset = 0;
        self.ui.catalog_scroll = .{};
    }
    fn loadFavoritesCatalog(self: *Page, query: [513]u8, minecraft: [65]u8, selected_loader: usize) !void {
        self.browser.cancel();
        self.lookup = .none;
        const trimmed = std.mem.trim(u8, view.text(&query), " \t\r\n");
        var projects: std.ArrayList(providers.Project) = .empty;
        defer projects.deinit(self.allocator);
        if (self.favorites) |store| {
            for (store.snapshot().items) |item| {
                if (item.kind != .modpack) continue;
                if (trimmed.len > 0 and std.ascii.findIgnoreCase(item.name, trimmed) == null and std.ascii.findIgnoreCase(item.summary, trimmed) == null and std.ascii.findIgnoreCase(item.project_id, trimmed) == null) continue;
                try projects.append(self.allocator, .{
                    .provider = item.provider,
                    .id = item.project_id,
                    .name = item.name,
                    .summary = item.summary,
                    .official_page = item.official_page,
                    .distribution_allowed = true,
                    .icon_url = item.icon_url,
                });
            }
        }
        try self.ui.acceptCatalog(projects.items, projects.items.len);
        if (self.ui.icon_cache) |*icons| icons.resetRequests();
        self.ui.submitted_query = query;
        self.ui.submitted_minecraft = minecraft;
        self.ui.submitted_loader = selected_loader;
        self.ui.submitted_provider = 3;
        self.ui.offset = 0;
        self.ui.catalog_scroll = .{};
    }
    fn loadCachedVersions(self: *Page, project: providers.Project) !void {
        const root = self.browser.options.transport_options.cache_root orelse return;
        var loaded = try pack_cache.load(self.allocator, self.io, root);
        defer loaded.deinit();
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();
        var versions: std.ArrayList(providers.Version) = .empty;
        for (loaded.entries) |entry| {
            if (entry.provider != project.provider or !std.mem.eql(u8, entry.project_id, project.id)) continue;
            try versions.append(aa, try pack_cache.toVersion(aa, entry));
        }
        if (versions.items.len == 0) return;
        const flags = try aa.alloc(bool, versions.items.len);
        @memset(flags, true);
        try self.ui.acceptVersions(versions.items, flags, true);
    }
    fn search(self: *Page, offset: u32, fresh: bool) !void {
        const query = if (fresh) self.ui.query else self.ui.submitted_query;
        const minecraft = if (fresh) self.ui.minecraft else self.ui.submitted_minecraft;
        const selected_loader = if (fresh) self.ui.loader_choice else self.ui.submitted_loader;
        const provider = if (fresh) self.ui.provider_choice else self.ui.submitted_provider;
        if (provider == 2) {
            try self.loadCachedCatalog(query, minecraft, selected_loader);
            return;
        }
        if (provider == 3) {
            try self.loadFavoritesCatalog(query, minecraft, selected_loader);
            return;
        }
        const game = std.mem.trim(u8, view.text(&minecraft), " ");
        try self.browser.search(.{ .query = view.text(&query), .provider = if (provider == 0) .modrinth else .curseforge, .filter = .{ .minecraft_version = if (game.len == 0) null else game, .loader = loader(selected_loader) }, .offset = offset });
        self.pending_query = query;
        self.pending_minecraft = minecraft;
        self.pending_loader = selected_loader;
        self.pending_provider = provider;
        self.pending_offset = offset;
        self.lookup = .search;
    }
    fn selectManual(self: *Page, index: usize, absolute: []const u8) !void {
        const state = self.installer.snapshot();
        const pack = state.pack_plan orelse return error.MissingInspection;
        if (index >= pack.sourceFileCount() or pack.sourceFile(index).download != .manual_required) return error.UnknownPackFile;
        const path = pack.sourceFile(index).record.path;
        var mappings: std.ArrayList(content.ManualFile) = .empty;
        defer mappings.deinit(self.allocator);
        for (state.manual_files) |file| if (!std.mem.eql(u8, file.path, path)) try mappings.append(self.allocator, file);
        try mappings.append(self.allocator, .{ .path = path, .source_absolute_path = absolute });
        try self.installer.setDecisions(mappings.items, state.optional);
    }
    pub fn finish(self: *Page, state_model: *model.Model, navigation: *instances_ui.Ui, services: install.Services, allowed: bool) void {
        if (!allowed) {
            self.ui.pending = null;
            return;
        }
        const intent = self.ui.pending orelse return;
        self.ui.pending = null;
        self.ui.failure = null;
        self.apply(intent, state_model, navigation, services) catch |err| {
            self.ui.failure = err;
        };
    }
    fn apply(self: *Page, intent: view.Intent, state_model: *model.Model, navigation: *instances_ui.Ui, services: install.Services) !void {
        switch (intent) {
            .search => try self.search(0, true),
            .page => |offset| try self.search(offset, false),
            .refresh => {
                self.browser.options.transport_options.cache_mode = .revalidate;
                defer self.browser.options.transport_options.cache_mode = .prefer_cache;
                if (self.ui.route == .detail) {
                    try self.browser.loadVersions(self.ui.project orelse return error.NoProject, self.filter());
                    self.lookup = .versions;
                } else try self.search(self.ui.offset, false);
            },
            .project => |index| {
                try self.resetInstaller(services);
                try self.ui.openProject(index);
                self.ui.prefer_cached_version = self.ui.submitted_provider == 2;
                if (self.ui.prefer_cached_version) try self.loadCachedVersions(self.ui.project.?);
                try self.browser.loadVersions(self.ui.project.?, self.filter());
                self.lookup = .versions;
            },
            .back => {
                if (self.pinned()) return;
                self.browser.cancel();
                self.lookup = .none;
                self.opening = false;
                self.ui.discardPicker();
                self.installer.cancel(services);
                switch (self.ui.route) {
                    .catalog => {
                        navigation.queue(.close, null);
                        state_model.panel = .instances;
                    },
                    .detail, .local => self.ui.route = .catalog,
                    .confirm => self.ui.route = self.ui.return_route,
                }
            },
            .import_file => {
                try self.resetInstaller(services);
                self.ui.route = .local;
                self.ui.detail_scroll = .{};
            },
            .choose_archive, .manual => {
                const picker = self.ui.picker_service orelse return error.FilePickerUnavailable;
                self.ui.picker_ticket = try picker.request(.{ .kind = .file, .title = if (intent == .manual) i18n.t().pack.picker_manual_title else i18n.t().pack.picker_archive_title, .extensions = if (intent == .manual) null else "mrpack;zip" });
                self.ui.picker_manual = if (intent == .manual) intent.manual else null;
            },
            .inspect_archive => try self.readArchive(services),
            .prepare => {
                if (self.ui.route == .local) {
                    self.ui.return_route = .local;
                    try self.confirm(services);
                } else {
                    try self.resetInstaller(services);
                    try self.installer.inspectOnline(self.ui.version() orelse return error.NoVersion);
                    self.opening = true;
                    self.ui.return_route = .detail;
                    self.ui.task_visible = true;
                }
            },
            .optional => |decision| {
                const snapshot = self.installer.snapshot();
                const pack = snapshot.pack_plan orelse return error.MissingInspection;
                if (decision.index >= pack.sourceFileCount()) return error.UnknownPackFile;
                const path = pack.sourceFile(decision.index).record.path;
                var choices: std.ArrayList(install.OptionalChoice) = .empty;
                defer choices.deinit(self.allocator);
                for (snapshot.optional) |choice| if (!std.mem.eql(u8, choice.path, path)) try choices.append(self.allocator, choice);
                try choices.append(self.allocator, .{ .path = path, .include = decision.include });
                try self.installer.setDecisions(snapshot.manual_files, choices.items);
            },
            .install => {
                if (!std.meta.eql(self.inspection_policy, self.policy)) return error.SourcePolicyChanged;
                const name = view.text(&self.ui.name);
                try instances_ui.validateName(services.store.snapshot(), name, null);
                var random: [16]u8 = undefined;
                try self.io.randomSecure(&random);
                const id = try std.fmt.allocPrint(self.allocator, "instance-{s}", .{std.fmt.bytesToHex(random, .lower)});
                defer self.allocator.free(id);
                const java_resolution = self.ui.java_choice.resolution();
                try self.installer.start(.{ .id = id, .name = name, .minecraft_version = "", .java_path = java_resolution.java_path }, java_resolution.policy, services);
                if (self.favorites_batch) |batch_ctrl| {
                    if (self.installer.snapshot().pack_plan) |pack| {
                        const snap = batch_ctrl.resolveSnapshot();
                        if (std.mem.eql(u8, snap.minecraft_version, pack.minecraft_version) and snap.loader == pack.loader) {
                            if (self.ui.favorites_choice.collectSelected(self.allocator, snap)) |targets| {
                                defer self.allocator.free(targets);
                                if (targets.len != 0) batch_ctrl.queueForInstance(id, targets) catch {};
                            } else |_| {}
                        }
                    }
                }
                if (self.game_presets) |preset_store| {
                    if (self.ui.options_sync.selectedSource(services.store.snapshot(), preset_store)) |source| {
                        preset_store.queueSyncForInstance(id, source) catch {};
                    }
                }
                self.ui.task_visible = true;
            },
            .background => {
                self.ui.task_visible = false;
                self.ui.route = self.ui.return_route;
            },
            .cancel => self.installer.cancel(services),
            .dismiss => {
                self.ui.task_visible = false;
                self.ui.route = self.ui.return_route;
            },
            .retry_publication => try self.installer.retryPublication(services),
            .view_instance => {
                const row = self.installer.snapshot().creation.instance orelse return error.MissingCreatedInstance;
                navigation.queue(.select, row.id);
                state_model.panel = .instances;
                self.ui.task_visible = false;
            },
        }
    }
    pub fn presentation(self: *Page, a: A) !view.Presentation {
        const state = self.installer.snapshot();
        var pack = state.pack_plan;
        if (self.ui.route == .local and !std.mem.eql(u8, view.text(&self.ui.archive), view.text(&self.inspected_archive))) pack = null;
        var manual: std.ArrayList(view.Manual) = .empty;
        if (pack) |*p| {
            const files = try a.dupe(manifest.InstallFile, p.files);
            const worlds = try a.dupe(manifest.InstallFile, p.initial_world_files);
            p.files = files;
            p.initial_world_files = worlds;
            for (0..p.sourceFileCount()) |index| {
                const file = if (index < files.len) &files[index] else &worlds[index - files.len];
                for (state.optional) |choice| if (std.mem.eql(u8, choice.path, file.record.path)) {
                    file.selected = choice.include;
                };
                if (!file.required and file.selected == false) continue;
                if (file.download == .manual_required) {
                    var chosen = false;
                    for (state.manual_files) |mapping| if (std.mem.eql(u8, mapping.path, file.record.path)) {
                        chosen = true;
                    };
                    try manual.append(a, .{ .path = file.record.path, .url = file.download.manual_required.official_page, .verified = chosen, .index = index });
                }
            }
        }
        const phase = state.creation.phase;
        const details = self.installer.details();
        const stage: []const u8 = switch (state.phase) {
            .idle => i18n.t().pack.stage_idle,
            .inspecting => switch (details.stage) {
                .downloading => i18n.t().pack.stage_downloading_archive,
                .verifying => i18n.t().pack.stage_verifying_archive,
                .extracting => i18n.t().pack.stage_extracting_archive,
                else => i18n.t().pack.stage_preparing_source,
            },
            .ready => i18n.t().pack.stage_ready,
            .complete => i18n.t().pack.stage_complete,
            .failed => i18n.t().pack.stage_failed,
            .canceled => i18n.t().pack.stage_canceled,
            .creating => switch (phase) {
                .preparing => i18n.t().pack.stage_preparing_game,
                .discovering_java, .probing_java => i18n.t().pack.stage_discovering_java,
                .downloading_java => i18n.t().pack.stage_downloading_java,
                .awaiting_publication => i18n.t().pack.stage_saving_instance,
                .cleaning => i18n.t().pack.stage_cleaning,
                else => switch (details.stage) {
                    .downloading => i18n.t().pack.stage_downloading_files,
                    .verifying => i18n.t().pack.stage_verifying_files,
                    .extracting => i18n.t().pack.stage_extracting_files,
                    .finalizing => i18n.t().pack.stage_finalizing,
                    else => i18n.t().pack.stage_installing_files,
                },
            },
        };
        const total = if (details.stage == .downloading) details.total_bytes else details.total;
        const completed = if (details.stage == .downloading) details.received else details.completed;
        const fraction: ?f32 = if (total) |count| if (count > 0) @min(1, @as(f32, @floatFromInt(completed)) / @as(f32, @floatFromInt(count))) else null else null;
        return .{ .busy = state.busy or self.browser.snapshot().busy, .curseforge_available = self.browser.snapshot().curseforge_available, .pack = pack, .manual = manual.items, .ready = state.phase == .ready and state.blocker == null, .failure = state.failure, .stage = stage, .details = details, .fraction = fraction, .publication_pending = state.failure != null and phase == .awaiting_publication, .canceling = state.phase == .creating and phase == .cleaning, .task = if (!self.ui.task_visible) .none else switch (state.phase) {
            .complete => .complete,
            .failed => .failed,
            .canceled => .canceled,
            else => .working,
        } };
    }
};
