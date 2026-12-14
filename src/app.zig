const std = @import("std");
const dvui = @import("dvui");
const state = @import("ui/model.zig");
const view = @import("ui/view.zig");
const i18n = @import("ui/i18n.zig");
const theme = @import("ui/theme.zig");
const fonts = @import("ui/fonts.zig");
const game_library = @import("application/game_library.zig");
const java_manager = @import("application/java_manager.zig");
const java_view = @import("ui/java_view.zig");
const file_picker = @import("ui/file_picker.zig");
const file_picker_sdl = @import("ui/file_picker_sdl.zig");
const components = @import("ui/components.zig");
const game_launch = @import("application/game_launch.zig");
const config = @import("core/config.zig");
const instance_paths = @import("core/instances.zig");
const task_registry = @import("core/tasks.zig");
const task_persistence = @import("core/task_persistence.zig");
const window_control = @import("ui/window_control.zig");
const lifecycle = @import("core/lifecycle.zig");
const shutdown_view = @import("ui/shutdown_view.zig");
const settings_view = @import("ui/settings_view.zig");
const appearance_view = @import("ui/appearance_view.zig");
const java_download_controller = @import("application/java_download_controller.zig");
const java_download_view = @import("ui/java_download_view.zig");
const server_manager = @import("application/server_manager.zig");
const servers_view = @import("ui/servers_view.zig");
const logs_view = @import("ui/logs_view.zig");
const worlds = @import("core/worlds.zig");
const instance_leases = @import("core/instance_leases.zig");
const avatar_manager = @import("ui/avatar_manager.zig");
const news_manager = @import("ui/news_manager.zig");
const update_manifest = @import("core/update_manifest.zig");
const update_manager = @import("application/update_manager.zig");
const first_run_init = @import("application/first_run_init.zig");
const accounts_manager = @import("application/accounts_manager.zig");
const accounts_view = @import("ui/accounts_view.zig");
const instances_manager = @import("application/instances_manager.zig");
const instances_view = @import("ui/instances_view.zig");
const content_manager = @import("application/content_manager.zig");
const mods_controller = @import("application/mods_controller.zig");
const mods_view = @import("ui/mods_view.zig");
const instance_creation_controller = @import("application/instance_creation_controller.zig");
const credentials = @import("core/credentials.zig");
const cf_credentials_controller = @import("application/curseforge_credentials_controller.zig");
const worlds_manager = @import("application/worlds_manager.zig");
const worlds_view = @import("ui/worlds_view.zig");
const screenshots_manager = @import("application/screenshots_manager.zig");
const screenshots_view = @import("ui/screenshots_view.zig");
const screenshots_media = @import("ui/screenshots_media.zig");
const skin_media = @import("ui/skin_media.zig");
const favorites = @import("core/favorites.zig");
const favorites_view = @import("ui/favorites_view.zig");
const game_presets = @import("core/game_presets.zig");
const game_options_view = @import("ui/game_options_view.zig");
const favorites_batch_installer = @import("application/favorites_batch_installer.zig");
const content_updater = @import("application/content_updater.zig");
pub const dvui_app: dvui.App = .{
    .config = .{ .startFn = start },
    .initFn = init,
    .deinitFn = deinit,
    .frameFn = frame,
};
pub const main = dvui.App.main;
pub const panic = dvui.App.panic;
const diagnostic_log = @import("core/diagnostic_log.zig");
pub const std_options: std.Options = .{ .logFn = logFn, .log_level = .info };

fn logFn(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    diagnostic_log.write(level, scope, format, args);
    dvui.App.logFn(level, scope, format, args);
}

var native_backend_configuration_error: ?anyerror = null;

fn start() dvui.App.StartOptions {
    native_backend_configuration_error = null;
    window_control.configureNativeBackend() catch |err| {
        native_backend_configuration_error = err;
    };
    return .{
        .size = .{ .w = 1000, .h = 640 },
        .min_size = .{ .w = 640, .h = 400 },
        .title = "Vela Launcher",
        .window_init_options = .{ .keybinds_zoom = true },
    };
}

const AppState = struct {
    model: state.Model = .{},
    library: game_library.Controller = undefined,
    download_budget: @import("core/downloader.zig").Budget = undefined,
    java: java_manager.Manager = undefined,
    java_ui: java_view.Ui = undefined,
    picker: file_picker.Service = undefined,
    picker_quit_requested: bool = false,
    launcher: game_launch.Controller = undefined,
    paths: instance_paths.Paths = undefined,
    configuration: config.Store = undefined,
    settings_ui: settings_view.Ui = undefined,
    proxy_settings: @import("application/proxy_settings_controller.zig").Controller = undefined,
    appearance_ui: appearance_view.Ui = undefined,
    java_download: java_download_controller.Controller = undefined,
    java_download_ui: java_download_view.Ui = undefined,
    servers: server_manager.Manager = undefined,
    servers_ui: servers_view.Ui = undefined,
    logs_ui: logs_view.View = .{},
    world_manager: worlds_manager.Manager = undefined,
    worlds_ui: worlds_view.Ui = undefined,
    screenshots: screenshots_manager.Manager = undefined,
    screenshots_ui: screenshots_view.Ui = undefined,
    observed_attempt: u64 = 0,
    leases: instance_leases.Coordinator = undefined,
    avatars: avatar_manager.Manager = undefined,
    news: news_manager.Manager = undefined,
    update: update_manager.Manager = undefined,
    first_run: ?first_run_init.Controller = null,
    first_run_start_notified: bool = false,
    accounts: accounts_manager.Manager = undefined,
    accounts_ui: accounts_view.Ui = undefined,
    instance_manager: instances_manager.Manager = undefined,
    instances_ui: instances_view.Ui = undefined,
    content: content_manager.Manager = undefined,
    mods: mods_controller.Controller = undefined,
    mods_ui: mods_view.Ui = undefined,
    favorites_store: favorites.Store = undefined,
    favorites_ui: favorites_view.Ui = .{},
    game_presets: game_presets.Store = undefined,
    game_options_ui: game_options_view.Ui = undefined,
    favorites_batch: favorites_batch_installer.Controller = undefined,
    content_updater: content_updater.Controller = undefined,
    ordinary_creation: instance_creation_controller.Controller = undefined,
    packs: @import("ui/pack_page.zig").Page = undefined,
    fatal_frame_error: ?anyerror = null,
    cf_credentials: ?cf_credentials_controller.Controller = null,
    cf_credentials_failure: ?anyerror = null,
    tasks: task_registry.Registry = undefined,
    task_store: task_persistence.Store = undefined,
    window: window_control.Control = .{},
    policy: lifecycle.Policy = .{},
    shutdown_summary: @import("core/shutdown.zig").Summary = .{},
    shutdown_waiting_picker: bool = false,
    observed_instances: u64 = 0,

    fn creationServices(self: *AppState) instance_creation_controller.Services {
        return .{ .store = &self.configuration, .java = &self.java, .java_download = &self.java_download, .instances = &self.instance_manager };
    }

    fn runtime(self: *AppState) @import("application/runtime.zig").Runtime {
        return .{
            .store = &self.configuration,
            .tasks = &self.tasks,
            .library = &self.library,
            .java = &self.java,
            .java_download = &self.java_download,
            .launcher = &self.launcher,
            .leases = &self.leases,
            .servers = &self.servers,
            .worlds = &self.world_manager,
            .accounts = &self.accounts,
            .instances = &self.instance_manager,
            .content = &self.content,
            .mods = &self.mods,
            .credentials = if (self.cf_credentials) |*controller| controller else null,
            .proxy_settings = &self.proxy_settings,
            .ordinary_creation = &self.ordinary_creation,
            .pack_creation = &self.packs.installer,
            .pack_catalog = &self.packs.browser,
            .favorites_batch = &self.favorites_batch,
            .content_updater = &self.content_updater,
        };
    }

    fn viewServices(self: *AppState) view.Services {
        return .{
            .ordinary_creation = &self.ordinary_creation,
            .packs = &self.packs,
            .allow_mutations = self.policy.shutdown == .none,
            .configuration = &self.configuration,
            .tasks = &self.tasks,
            .task_store = &self.task_store,
            .settings = &self.settings_ui,
            .appearance = &self.appearance_ui,
            .cf_credentials = if (self.cf_credentials) |*controller| controller else null,
            .cf_credentials_failure = self.cf_credentials_failure,
            .java_download = &self.java_download,
            .java_download_ui = &self.java_download_ui,
            .servers = &self.servers,
            .servers_ui = &self.servers_ui,
            .logs = &self.logs_ui,
            .worlds = &self.world_manager,
            .worlds_ui = &self.worlds_ui,
            .screenshots = &self.screenshots,
            .screenshots_ui = &self.screenshots_ui,
            .avatars = &self.avatars,
            .news = &self.news,
            .update = &self.update,
            .accounts = &self.accounts,
            .accounts_ui = &self.accounts_ui,
            .instances = &self.instance_manager,
            .instances_ui = &self.instances_ui,
            .content = &self.content,
            .mods = &self.mods,
            .mods_ui = &self.mods_ui,
            .favorites = &self.favorites_store,
            .favorites_ui = &self.favorites_ui,
            .game_presets = &self.game_presets,
            .game_options_ui = &self.game_options_ui,
            .paths = &self.paths,
            .favorites_batch = &self.favorites_batch,
            .content_updater = &self.content_updater,
        };
    }

    fn cfCredentialsLease(self: *AppState) bool {
        return if (self.cf_credentials) |*controller| controller.lease() else true;
    }

    fn cfCredentialsBusy(self: *AppState) bool {
        return if (self.cf_credentials) |*controller| controller.isBusy() else false;
    }

    fn activeBackgroundCount(self: *AppState) usize {
        var count = self.runtime().activeCount();
        if (self.packs.presentationBusy()) count += 1;
        if (self.favorites_ui.presentationBusy()) count += 1;
        if (self.avatars.isBusy()) count += 1;
        if (self.news.isBusy()) count += 1;
        if (self.update.isBusy()) count += 1;
        if (self.picker.isBusy()) count += 1;
        return count;
    }

    fn activeRefreshCount(self: *AppState) usize {
        var count = self.runtime().activeRefreshCount();
        if (self.packs.presentationBusy()) count += 1;
        if (self.favorites_ui.presentationBusy()) count += 1;
        if (self.avatars.isBusy()) count += 1;
        if (self.news.isBusy()) count += 1;
        if (self.update.isBusy()) count += 1;
        if (self.picker.isBusy()) count += 1;
        return count;
    }

    fn finishSettingsForExit(self: *AppState) void {
        self.settings_ui.flush();
        if (self.cf_credentials) |*controller| {
            settings_view.finishWithCredentials(&self.settings_ui, &self.configuration, controller, self.content.isBusy());
        } else settings_view.finishUnavailable(&self.settings_ui, &self.configuration);
        self.settings_ui.clearSecrets();
    }

    fn applyWindowActions(self: *AppState, actions: lifecycle.Actions) !bool {
        if (actions.hide or actions.quit or actions.cancel_background) {
            self.finishSettingsForExit();
            // A flushed proxy edit may have started a worker after the close decision.
            if (actions.quit and self.activeBackgroundCount() != 0) return self.applyWindowActions(self.policy.closeRequested(self.activeBackgroundCount()));
        }
        if (actions.show_home) self.model.panel = .home;
        if (actions.show_logs) self.model.panel = .logs;
        if (actions.cancel_background) self.shutdown_waiting_picker = self.picker.isBusy();
        if (actions.hide and !self.shutdown_waiting_picker) self.window.hide() catch |err| {
            std.log.warn("Cannot hide launcher window: {s}", .{@errorName(err)});
        };
        if (actions.restore) {
            self.window.restoreAndFocus() catch |err| {
                std.log.warn("Cannot restore launcher window: {s}", .{@errorName(err)});
            };
            dvui.refresh(null, @src(), null);
        }
        if (actions.prompt_background) {
            self.window.showForPrompt() catch |err| {
                std.log.warn("Cannot show shutdown confirmation: {s}", .{@errorName(err)});
            };
            dvui.refresh(null, @src(), null);
        }
        if (actions.cancel_background) {
            if (actions.pause_background) self.tasks.pauseAllPausable();
            java_view.discardPicker(&self.java_ui);
            self.picker.beginShutdown();
            self.runtime().beginShutdown();
            self.packs.cancelPresentation();
            self.favorites_ui.cancelPresentation();
            self.avatars.cancel();
        }
        if (actions.quit) {
            self.picker_quit_requested = true;
            self.picker.beginShutdown();
            return self.picker.isDrained();
        }
        return false;
    }

    fn synchronizeGameLifecycle(self: *AppState) !bool {
        const snapshot = self.launcher.snapshot();
        const settings = self.configuration.snapshot().settings;
        if (snapshot.attempt_id != 0 and snapshot.attempt_id != self.observed_attempt) {
            self.observed_attempt = snapshot.attempt_id;
            const options: lifecycle.Options = .{
                .debug_launch = snapshot.debug,
                .on_launch = switch (settings.game_launch_behavior) {
                    .hide_launcher => .hide_launcher,
                    .keep_open => .keep_open,
                },
                .after_game = switch (settings.game_exit_behavior) {
                    .restore_launcher => .restore_launcher,
                    .exit_launcher => .exit_launcher,
                },
            };
            if (self.policy.game != .idle and snapshot.debug) {
                self.model.panel = .logs;
            } else if (try self.applyWindowActions(self.policy.launchStarted(options))) return true;
        }
        var any_game_ended = false;
        while (self.launcher.takeEndEvent()) |event| {
            any_game_ended = true;
            const reason: lifecycle.EndReason = switch (event.reason) {
                .exited => |code| .{ .exited = code },
                .stopped => .stopped,
                .failed => .failed,
                .terminated => .terminated,
            };
            if (reason.abnormal()) {
                self.launcher.selectSession(event.attempt_id);
                if (try self.applyWindowActions(self.policy.gameEnded(reason, self.activeBackgroundCount()))) return true;
            } else if (self.launcher.activeCount() == 0) {
                if (try self.applyWindowActions(self.policy.gameEnded(reason, self.activeBackgroundCount()))) return true;
            }
        }
        if (any_game_ended) {
            self.screenshots.refresh(self.configuration.snapshot());
        }
        if (self.launcher.activeCount() > 0 and self.policy.game == .idle) {
            self.policy.game = if (self.launcher.anyRunning()) .running else .preparing;
        }
        if (self.launcher.anyRunning()) return self.applyWindowActions(self.policy.gameRunning());
        return false;
    }

    fn restorePersistedTasks(self: *AppState) void {
        const snapshot = self.configuration.snapshot();
        var stale: std.ArrayList([]u8) = .empty;
        defer {
            for (stale.items) |key| self.task_store.allocator.free(key);
            stale.deinit(self.task_store.allocator);
        }
        for (self.task_store.entries()) |entry| {
            if (instance_paths.findById(snapshot, entry.instance.id) != null) {
                if (self.task_store.allocator.dupe(u8, entry.recipe_id)) |copy| {
                    stale.append(self.task_store.allocator, copy) catch self.task_store.allocator.free(copy);
                } else |_| {}
                continue;
            }
            _ = self.tasks.createPaused(.game_install, entry.title, entry.recipe_id, .{
                .pausable = true,
                .cancelable = true,
                .persistent = true,
            }) catch {};
        }
        for (stale.items) |recipe_id| self.task_store.remove(recipe_id);
    }

    fn fromContext(raw: ?*anyopaque) *AppState {
        return @ptrCast(@alignCast(raw.?));
    }

    fn checkJavaForCreation(raw: ?*anyopaque) !void {
        const self = fromContext(raw);
        if (self.java_download.isDeleting()) return error.JavaDeleteBusy;
    }

    fn checkOwnedJavaDeletion(raw: ?*anyopaque) !void {
        const self = fromContext(raw);
        if (self.launcher.activeCount() > 0 or self.instance_manager.isBusy() or self.ordinary_creation.ownership().pinned) return error.JavaInUse;
    }

    fn reserveLaunch(raw: ?*anyopaque, instance_name: []const u8) !void {
        const self = fromContext(raw);
        try checkJavaForCreation(raw);
        if (self.ordinary_creation.ownership().pinned) return error.InstanceBusy;
        self.leases.tick();
        const instance = instance_paths.findByName(self.configuration.snapshot(), instance_name) orelse return error.InstanceNotConfigured;
        try self.leases.reserveLaunch(instance.id);
    }

    fn releaseLaunch(raw: ?*anyopaque) void {
        fromContext(raw).leases.releaseLaunch();
    }

    fn releaseLaunchKey(raw: ?*anyopaque, instance_name: []const u8) void {
        const self = fromContext(raw);
        if (instance_paths.findByName(self.configuration.snapshot(), instance_name)) |instance| {
            self.leases.releaseLaunchId(instance.id);
        } else {
            self.leases.releaseLaunch();
        }
    }

    fn initInPlace(self: *AppState, win: *dvui.Window) !void {
        if (native_backend_configuration_error) |err| return err;
        win.backend.impl.log_events = false;
        self.* = .{};
        const main_init = dvui.App.main_init orelse return error.MissingAppInit;
        self.picker = file_picker.Service.init(main_init.gpa);
        errdefer self.picker.deinit();
        self.leases = instance_leases.Coordinator.init(main_init.io);
        _ = self.leases.mutation(0);
        const startup_args = try main_init.minimal.args.toSlice(main_init.arena.allocator());
        const base = if (try launcherDataRoot(startup_args, main_init.environ_map.get("VELA_DATA_DIR"))) |override|
            try main_init.gpa.dupe(u8, override)
        else
            try std.process.executableDirPathAlloc(main_init.io, main_init.gpa);
        defer main_init.gpa.free(base);
        self.paths = try instance_paths.Paths.init(main_init.gpa, main_init.io, base);
        errdefer self.paths.deinit();
        try credentials.setDefaultRoot(self.paths.root);
        errdefer credentials.clearDefaultRoot();
        self.configuration = prepareRootStore(main_init.gpa, main_init.io, self.paths.root) catch |err| {
            if (err == error.LauncherRootInUse) std.log.err("此启动器目录正被另一进程使用", .{});
            return err;
        };
        errdefer self.configuration.deinit();
        diagnostic_log.start(main_init.io, self.paths.root) catch |err| {
            std.log.warn("Cannot initialize launcher diagnostic log: {s}", .{@errorName(err)});
        };
        errdefer {
            diagnostic_log.write(.err, .launcher, "initialization failed", .{});
            diagnostic_log.stop();
        }
        diagnostic_log.write(.info, .launcher, "startup platform={s}/{s} mode={s}", .{ @tagName(@import("builtin").os.tag), @tagName(@import("builtin").cpu.arch), @tagName(@import("builtin").mode) });
        try @import("core/proxy_policy.zig").setDefault(main_init.io, self.configuration.snapshot().settings.proxy, main_init.environ_map);
        errdefer @import("core/proxy_policy.zig").clearDefault(main_init.io);
        @import("core/download_mirror.zig").setDefault(self.configuration.snapshot().settings.download_mirror);
        errdefer @import("core/download_mirror.zig").setDefault(.official);
        @import("core/download_mirror.zig").setDefaultContent(self.configuration.snapshot().settings.content_mirror);
        errdefer @import("core/download_mirror.zig").setDefaultContent(.official);
        self.download_budget = try @import("core/downloader.zig").Budget.init(main_init.io, self.configuration.snapshot().settings.download_connections);
        errdefer self.download_budget.deinit();
        if (@import("builtin").os.tag == .windows) try self.configuration.prepareStorage();
        self.observed_instances = instanceFingerprint(self.configuration.snapshot());
        self.settings_ui = try settings_view.Ui.init(main_init.gpa, self.configuration.snapshot().settings);
        errdefer self.settings_ui.deinit();
        self.proxy_settings = try @import("application/proxy_settings_controller.zig").Controller.init(main_init.gpa, main_init.io, .{ .environ = main_init.environ_map });
        errdefer self.proxy_settings.deinit();
        self.settings_ui.proxy_controller = &self.proxy_settings;
        self.appearance_ui = try appearance_view.Ui.init(main_init.gpa, main_init.io, self.configuration.snapshot().appearance);
        errdefer self.appearance_ui.deinit();
        self.appearance_ui.picker = &self.picker;
        self.tasks = task_registry.Registry.init(main_init.gpa);
        errdefer self.tasks.deinit();
        self.task_store = try task_persistence.Store.init(main_init.gpa, main_init.io, self.paths.root);
        errdefer self.task_store.deinit();
        self.restorePersistedTasks();
        if (cf_credentials_controller.Controller.init(main_init.gpa, main_init.io, self.paths.root, .{ .registry = &self.tasks })) |controller| {
            self.cf_credentials = controller;
        } else |err| {
            self.cf_credentials_failure = err;
        }
        errdefer if (self.cf_credentials) |*controller| controller.deinit();
        self.avatars = try avatar_manager.Manager.init(main_init.gpa, main_init.io, self.paths.cache, .{}, true);
        errdefer self.avatars.deinit();
        skin_media.setCacheRoot(self.paths.cache);
        self.news = try news_manager.Manager.init(main_init.gpa, main_init.io, self.paths.cache);
        errdefer self.news.deinit();
        self.update = try update_manager.Manager.init(main_init.gpa, main_init.io, self.paths.cache);
        errdefer self.update.deinit();
        self.update.setMirror(
            self.configuration.snapshot().settings.github_mirror,
            self.configuration.snapshot().settings.github_mirror_custom,
        );
        i18n.set(self.configuration.snapshot().settings.language);
        const should_first_run_zh = !@import("builtin").is_test and
            !self.configuration.existed_on_open and
            i18n.isSimplifiedChineseSystemLocale();
        if (should_first_run_zh) {
            self.first_run = first_run_init.Controller.init(main_init.gpa, main_init.io, main_init.environ_map);
            self.first_run.?.start();
        } else if (self.configuration.snapshot().settings.auto_check_update) {
            self.update.requestStartupCheck(switch (self.configuration.snapshot().settings.update_channel) {
                .stable => .stable,
                .dev => .dev,
            });
        }
        errdefer if (self.first_run) |*fr| {
            fr.deinit();
            self.first_run = null;
        };
        self.servers = server_manager.Manager.init(main_init.gpa, main_init.io);
        errdefer self.servers.deinit();
        try self.servers.setIconCacheRoot(self.paths.cache);
        self.servers_ui = servers_view.Ui.init(main_init.gpa);
        errdefer self.servers_ui.deinit();
        if (self.configuration.snapshot().selected_instance) |id| {
            if (instance_paths.findById(self.configuration.snapshot(), id)) |instance| {
                _ = self.model.active_game.set(instance.name);
            }
        }
        var library_options: game_library.Options = .{
            .download_budget = &self.download_budget,
            .root = self.paths.minecraft,
            .cache_root = self.paths.cache,
        };
        if (main_init.environ_map.get("VELA_MANIFEST_URL")) |url| library_options.manifest_url = url;
        self.library = try game_library.Controller.initWithOptions(main_init.gpa, main_init.io, library_options);
        errdefer self.library.deinit();
        self.java = try java_manager.Manager.init(main_init.gpa, main_init.io, self.paths.root);
        errdefer self.java.deinit();
        self.java_ui = java_view.Ui.init(main_init.gpa);
        self.java_ui.picker_service = &self.picker;
        errdefer self.java_ui.deinit();
        var java_options: java_download_controller.Options = .{ .root = self.paths.root, .task_registry = &self.tasks, .download_budget = &self.download_budget, .cache_root = self.paths.cache };
        java_options.owned_delete_admission = .{ .context = self, .check = checkOwnedJavaDeletion };
        self.java_download = try java_download_controller.Controller.initWithOptions(main_init.gpa, main_init.io, java_options);
        errdefer self.java_download.deinit();
        self.java_download_ui = java_download_view.Ui.init(main_init.gpa);
        errdefer self.java_download_ui.deinit();
        self.launcher = try game_launch.Controller.initWithOptions(main_init.gpa, main_init.io, self.library.root, .{
            .log_directory = self.paths.logs,
            .task_registry = &self.tasks,
            .launch_guard = .{ .context = self, .acquire = reserveLaunch, .release = releaseLaunch, .release_key = releaseLaunchKey },
        });
        errdefer self.launcher.deinit();
        self.world_manager = try worlds_manager.Manager.initOptions(main_init.gpa, main_init.io, &self.paths, &self.tasks, .{ .scope = self.leases.worldScope(3), .scan_scope = self.leases.worldReadScope(3) });
        errdefer self.world_manager.deinit();
        self.worlds_ui = try worlds_view.Ui.init(main_init.gpa);
        errdefer self.worlds_ui.deinit();
        self.screenshots = screenshots_manager.Manager.init(main_init.gpa, main_init.io, &self.paths);
        errdefer self.screenshots.deinit();
        self.screenshots_ui = screenshots_view.Ui.init(main_init.gpa);
        errdefer self.screenshots_ui.deinit();
        self.accounts = try accounts_manager.Manager.init(main_init.gpa, main_init.io, self.paths.root);
        errdefer self.accounts.deinit();
        self.accounts_ui = try accounts_view.Ui.init(main_init.gpa);
        errdefer self.accounts_ui.deinit();
        self.accounts.tick(&self.configuration);
        const instance_mutation = self.leases.mutation(2);
        self.instance_manager = try instances_manager.Manager.initWithOptions(main_init.gpa, main_init.io, &self.paths, &self.tasks, self.leases.guard(instance_mutation), .{ .context = instance_mutation, .acquire = instance_leases.Mutation.acquireCallback, .recheck = instance_leases.Mutation.recheckCallback, .release = instance_leases.Mutation.releaseCallback }, .{ .cache_root = self.paths.cache, .download_budget = &self.download_budget });
        errdefer self.instance_manager.deinit();
        self.instance_manager.setWorkerRecheck(instance_leases.Mutation.workerRecheckCallback);
        self.instance_manager.setCreationAdmission(.{ .context = self, .check = checkJavaForCreation });
        self.instance_manager.setInstaller(instances_manager.productionInstaller());
        self.instance_manager.setLoaderCatalogue(instances_manager.productionLoaderCatalogue());
        self.instances_ui = instances_view.Ui.init(main_init.gpa);
        errdefer self.instances_ui.deinit();
        const content_mutation = self.leases.contentMutation(1);
        const content_options: content_manager.Options = .{
            .lease = .{ .context = content_mutation, .acquire = instance_leases.Mutation.acquireCallback, .recheck = instance_leases.Mutation.recheckCallback, .release = instance_leases.Mutation.releaseCallback },
            .worker_recheck = instance_leases.Mutation.workerRecheckCallback,
            .transport_options = .{ .allow_curseforge = true, .download_budget = &self.download_budget, .cache_root = self.paths.cache },
            .allow_curseforge_remote = true,
        };
        self.content = try content_manager.Manager.initOptions(main_init.gpa, main_init.io, &self.paths, &self.tasks, content_options);
        errdefer self.content.deinit();
        self.mods = mods_controller.Controller.init(main_init.gpa, main_init.io, &self.paths);
        errdefer self.mods.deinit();
        self.mods_ui = try mods_view.Ui.init(main_init.gpa);
        errdefer self.mods_ui.deinit();
        self.mods_ui.acquisition.picker = &self.picker;
        self.favorites_store = try favorites.Store.init(main_init.gpa, main_init.io, self.paths.root);
        errdefer self.favorites_store.deinit();
        self.mods_ui.acquisition.favorites = &self.favorites_store;
        self.favorites_ui = favorites_view.Ui.init(main_init.gpa, main_init.io);
        errdefer self.favorites_ui.deinit();
        self.game_presets = try game_presets.Store.init(main_init.gpa, main_init.io, self.paths.root);
        errdefer self.game_presets.deinit();
        self.game_options_ui = game_options_view.Ui.init(main_init.gpa);
        errdefer self.game_options_ui.deinit();
        const favorites_mutation = self.leases.contentMutation(4);
        self.favorites_batch = try favorites_batch_installer.Controller.init(main_init.gpa, main_init.io, &self.paths, .{
            .lease = .{ .context = favorites_mutation, .acquire = instance_leases.Mutation.acquireCallback, .recheck = instance_leases.Mutation.recheckCallback, .release = instance_leases.Mutation.releaseCallback },
            .transport_options = .{ .allow_curseforge = true, .download_budget = &self.download_budget, .cache_root = self.paths.cache, .approved_download_hosts = &.{ "cdn.modrinth.com", "edge.forgecdn.net" } },
            .allow_curseforge_remote = true,
            .download_connections = self.configuration.snapshot().settings.download_connections,
        });
        errdefer self.favorites_batch.deinit();
        const updater_mutation = self.leases.contentMutation(5);
        self.content_updater = try content_updater.Controller.init(main_init.gpa, main_init.io, &self.paths, .{
            .lease = .{ .context = updater_mutation, .acquire = instance_leases.Mutation.acquireCallback, .recheck = instance_leases.Mutation.recheckCallback, .release = instance_leases.Mutation.releaseCallback },
            .transport_options = .{ .allow_curseforge = true, .download_budget = &self.download_budget, .cache_root = self.paths.cache, .approved_download_hosts = &.{ "cdn.modrinth.com", "edge.forgecdn.net" } },
            .allow_curseforge_remote = true,
            .download_connections = self.configuration.snapshot().settings.download_connections,
        });
        errdefer self.content_updater.deinit();
        self.ordinary_creation = try instance_creation_controller.Controller.init(main_init.gpa, main_init.io, self.paths.root, .{ .task_registry = &self.tasks, .task_store = &self.task_store });
        errdefer self.ordinary_creation.deinit(self.creationServices());
        self.packs = try @import("ui/pack_page.zig").Page.init(main_init.gpa, main_init.io, &self.paths, &self.ordinary_creation, &self.download_budget);
        errdefer self.packs.deinit(self.creationServices());
        self.packs.ui.picker_service = &self.picker;
        self.packs.favorites = &self.favorites_store;
        self.packs.favorites_batch = &self.favorites_batch;
        self.packs.game_presets = &self.game_presets;
        try self.window.init(win);
        errdefer self.window.deinit();
        try fonts.install(win);
        theme.install(win);
        // A start failure is retained in the controller snapshot for the game view.
        self.library.loadCatalogue() catch {};
    }

    fn deinitInPlace(self: *AppState) void {
        self.packs.deinit(self.creationServices());
        self.ordinary_creation.deinit(self.creationServices());
        self.window.deinit();
        self.launcher.deinit();
        self.mods.deinit();
        self.content_updater.deinit();
        self.favorites_batch.deinit();
        self.game_options_ui.deinit();
        self.game_presets.deinit();
        self.favorites_ui.deinit();
        self.favorites_store.deinit();
        self.mods_ui.deinit();
        self.content.deinit();
        self.instances_ui.deinit();
        self.instance_manager.deinit();
        self.world_manager.deinit();
        self.worlds_ui.deinit();
        screenshots_media.shutdown();
        skin_media.shutdown();
        self.screenshots_ui.deinit();
        self.screenshots.deinit();
        self.java_download.deinit();
        self.java_download_ui.deinit();
        self.avatars.deinit();
        if (self.first_run) |*fr| {
            fr.deinit();
            self.first_run = null;
        }
        self.news.deinit();
        self.update.deinit();
        self.servers.deinit();
        self.servers_ui.deinit();
        self.accounts_ui.deinit();
        self.accounts.deinit();
        if (self.cf_credentials) |*controller| controller.deinit();
        self.cf_credentials = null;
        self.appearance_ui.deinit();
        self.proxy_settings.deinit();
        self.settings_ui.deinit();
        self.java_ui.deinit();
        self.picker.deinit();
        self.java.deinit();
        self.library.deinit();
        self.download_budget.deinit();
        self.task_store.deinit();
        self.tasks.deinit();
        @import("core/download_mirror.zig").setDefault(.official);
        @import("core/download_mirror.zig").setDefaultContent(.official);
        @import("core/proxy_policy.zig").clearDefault((dvui.App.main_init orelse unreachable).io);
        diagnostic_log.write(.info, .launcher, "shutdown workers_joined=true", .{});
        diagnostic_log.stop();
        self.configuration.deinit();
        credentials.clearDefaultRoot();
        self.paths.deinit();
    }

    fn frameActive(self: *AppState) !dvui.App.Result {
        i18n.set(self.configuration.snapshot().settings.language);
        try self.window.checkNativeDisplay();
        dvui.currentWindow().backend.impl.log_events = false;
        file_picker_sdl.pump(&self.picker, dvui.currentWindow());
        if (self.picker_quit_requested) {
            if (self.picker.isDrained()) return .close;
            components.title(@src(), i18n.t().app.quitting_title);
            components.hint(@src(), i18n.t().app.quitting_picker_hint);
            dvui.timer(dvui.parentGet().data().id.update("file-picker-exit-poll"), 50_000);
            return .ok;
        }
        if (self.policy.shutdown == .none) self.packs.syncActive(self.model.panel == .instances and self.instances_ui.mode == .packs, self.creationServices());
        if (self.policy.shutdown == .none) {
            const fav_picker_open = self.model.panel == .instances and
                ((self.instances_ui.mode == .create and self.instances_ui.wizard.step == .confirm and self.instances_ui.wizard.favorites_choice.expanded) or
                    (self.instances_ui.mode == .packs and self.packs.ui.route == .confirm and self.packs.ui.favorites_choice.expanded));
            self.favorites_ui.syncActive(self.model.panel == .favorites or fav_picker_open);
        }
        const main_init = dvui.App.main_init orelse return error.MissingAppInit;
        self.runtime().tick(self.policy.shutdown != .canceling);
        try @import("core/proxy_policy.zig").setDefault(main_init.io, self.configuration.snapshot().settings.proxy, main_init.environ_map);
        self.avatars.tick();
        if (self.screenshots.tick(self.configuration.snapshot())) dvui.refresh(null, @src(), null);
        if (self.policy.shutdown == .canceling) {
            self.finishSettingsForExit();
            if (self.first_run) |*fr| fr.cancel();
            self.news.cancelAll();
            _ = self.news.tick();
            self.update.cancelAll();
            self.update.tick();
            self.runtime().finishShutdown();
            self.packs.tickPresentation(self.creationServices(), false);
            self.favorites_ui.tickPresentation(.{ .cache_root = self.paths.cache }, false);
            if (self.shutdown_waiting_picker) {
                if (self.picker.isDrained()) {
                    self.shutdown_waiting_picker = false;
                    try self.window.hide();
                } else {
                    try self.window.showForPrompt();
                    components.title(@src(), i18n.t().app.quitting_title);
                    components.hint(@src(), i18n.t().app.quitting_picker_hint);
                }
            }
            const remaining = self.activeBackgroundCount();
            if (remaining == 0 and try self.applyWindowActions(self.policy.backgroundJoined())) return .close;
            // Keep pumping completions while hidden, without rebuilding pages or dispatching intents.
            dvui.timer(dvui.parentGet().data().id.update("shutdown-drain"), 50_000);
            return .ok;
        }
        if (self.policy.shutdown == .none) {
            const preview_version: ?[]const u8 = if (self.model.panel == .instances and self.instances_ui.mode == .create and !self.instances_ui.submitted)
                self.instances_ui.draft.base
            else if (self.model.panel == .instances and self.instances_ui.mode == .packs and (self.packs.ui.route == .confirm or self.packs.ui.route == .local) and !self.packs.installer.isBusy())
                if (self.packs.installer.snapshot().pack_plan) |pack| pack.minecraft_version else null
            else
                null;
            if (preview_version) |base| {
                self.library.previewVersion(base) catch |err| {
                    if (self.instances_ui.mode == .create) self.instances_ui.failure = err else self.packs.ui.failure = err;
                };
            } else self.library.cancelPreview();
        }
        self.packs.tickPresentation(self.creationServices(), self.policy.shutdown == .none);
        self.favorites_ui.tickPresentation(.{ .cache_root = self.paths.cache }, self.policy.shutdown == .none);
        const fingerprint = instanceFingerprint(self.configuration.snapshot());
        const library_phase = self.library.snapshot().phase;
        if (self.policy.shutdown == .none and fingerprint != self.observed_instances and library_phase != .loading) {
            if (self.library.refreshInstalled()) |_| {
                self.observed_instances = fingerprint;
            } else |err| {
                self.model.library_error = err;
            }
        }
        self.model.active_game = .{};
        if (self.configuration.snapshot().selected_instance) |id| {
            if (instance_paths.findById(self.configuration.snapshot(), id)) |instance| _ = self.model.active_game.set(instance.name);
        }
        if (self.first_run) |*fr| {
            const toast = @import("ui/toast.zig");
            const app_t = i18n.t().app;
            if (!self.first_run_start_notified) {
                self.first_run_start_notified = true;
                toast.info(app_t.first_run_initializing);
            }
            switch (fr.poll()) {
                .running => {
                    dvui.timer(dvui.parentGet().data().id.update("first-run-init-poll"), 200_000);
                },
                .canceled => {
                    self.first_run = null;
                },
                .failed => {
                    toast.err(app_t.first_run_failed);
                    if (self.configuration.snapshot().settings.auto_check_update) {
                        self.update.requestStartupCheck(switch (self.configuration.snapshot().settings.update_channel) {
                            .stable => .stable,
                            .dev => .dev,
                        });
                    }
                    self.first_run = null;
                },
                .completed => |outcome| {
                    if (first_run_init.applyOutcome(&self.configuration, outcome)) |applied| {
                        if (applied.any()) {
                            const next_settings = self.configuration.snapshot().settings;
                            if (@import("core/proxy_policy.zig").setDefault(main_init.io, next_settings.proxy, main_init.environ_map)) |_| {
                                @import("core/download_mirror.zig").setDefault(next_settings.download_mirror);
                                @import("core/download_mirror.zig").setDefaultContent(next_settings.content_mirror);
                                self.update.setMirror(next_settings.github_mirror, next_settings.github_mirror_custom);
                                self.settings_ui.syncExternalNetworkDefaults(next_settings);
                                if (applied.proxy_switched) {
                                    toast.success(app_t.first_run_system_proxy);
                                } else if (applied.github_mirror) |gh_mode| {
                                    const mirror_name = first_run_init.mirrorDisplayName(gh_mode);
                                    if (mirror_name.len > 0) {
                                        toast.success(i18n.fmt(app_t.first_run_mirrors_with_github, .{ .mirror = mirror_name }));
                                    } else {
                                        toast.success(app_t.first_run_mirrors_only);
                                    }
                                } else if (applied.mirrors_switched) {
                                    toast.success(app_t.first_run_mirrors_only);
                                }
                                if (self.update.index_phase == .failed) {
                                    self.update.refreshIndex();
                                }
                            } else |err| {
                                std.log.warn("First-run network initialization failed to apply proxy policy: {s}", .{@errorName(err)});
                                toast.err(app_t.first_run_failed);
                            }
                        } else {
                            toast.success(app_t.first_run_completed);
                        }
                    } else |err| {
                        std.log.warn("First-run network initialization failed to save config: {s}", .{@errorName(err)});
                        toast.err(app_t.first_run_failed);
                    }
                    if (self.configuration.snapshot().settings.auto_check_update) {
                        self.update.requestStartupCheck(switch (self.configuration.snapshot().settings.update_channel) {
                            .stable => .stable,
                            .dev => .dev,
                        });
                    }
                    self.first_run = null;
                },
            }
        }
        @import("core/download_mirror.zig").setDefault(self.configuration.snapshot().settings.download_mirror);
        @import("core/download_mirror.zig").setDefaultContent(self.configuration.snapshot().settings.content_mirror);
        self.update.setMirror(
            self.configuration.snapshot().settings.github_mirror,
            self.configuration.snapshot().settings.github_mirror_custom,
        );
        try self.download_budget.setLimit(self.configuration.snapshot().settings.download_connections);
        try self.library.setDownloadConnections(self.configuration.snapshot().settings.download_connections);
        if (!self.ordinary_creation.ownership().pinned) {
            try self.java_download.setDownloadConnections(self.configuration.snapshot().settings.download_connections);
            self.instance_manager.setDownloadConnections(self.configuration.snapshot().settings.download_connections);
            try self.content.setDownloadConnections(self.configuration.snapshot().settings.download_connections);
        }
        if (!self.ordinary_creation.ownership().pinned and !self.content.isBusy() and !self.content.snapshot().recovery_required) {
            const settings = self.configuration.snapshot().settings;
            var cf_policy: content_manager.CurseForgePolicy = .{
                .enabled = settings.curseforge_enabled and self.cf_credentials != null and !self.cfCredentialsLease(),
                .terms_approved = settings.curseforge_terms_approved,
            };
            if (settings.curseforge_credential_ref) |reference| cf_policy.credential_ref = reference[0..32].*;
            try self.content.setCurseForgePolicy(cf_policy);
            try self.packs.configure(cf_policy, settings.download_connections);
            self.favorites_batch.configure(cf_policy, settings.download_connections);
            self.content_updater.configure(cf_policy, settings.download_connections);
        }
        if (self.policy.shutdown == .none and !self.ordinary_creation.ownership().pinned and !self.packs.installer.isBusy()) {
            const creation_pending = self.instance_manager.isBusy() or
                self.instance_manager.snapshot().phase == .awaiting_publication or
                self.packs.installer.snapshot().creation.phase == .awaiting_publication;
            if (self.favorites_batch.queuedInstanceId()) |queued_id| {
                if (instance_paths.findById(self.configuration.snapshot(), queued_id)) |created| {
                    self.favorites_batch.startQueued(created.*) catch {};
                } else if (!creation_pending) {
                    self.favorites_batch.clearQueued();
                }
            }
            if (self.game_presets.queuedSyncInstanceId()) |queued_id| {
                if (instance_paths.findById(self.configuration.snapshot(), queued_id)) |created| {
                    self.game_presets.applyQueuedSync(created.*, &self.paths, self.configuration.snapshot()) catch |err| {
                        std.log.warn("Failed to sync game options to {s}: {s}", .{ created.name, @errorName(err) });
                    };
                } else if (!creation_pending) {
                    self.game_presets.clearQueuedSync();
                }
            }
        }
        const closing_operations = self.runtime().shutdownSummary();
        self.policy.confirm_operations = closing_operations.any();
        if (self.policy.shutdown != .prompt) self.shutdown_summary = closing_operations;
        if (try self.synchronizeGameLifecycle()) {
            try self.window.checkNativeDisplay();
            return .close;
        }
        self.launcher.setLaunchAllowed(self.policy.shutdown == .none);
        self.avatars.sync(self.configuration.snapshot(), self.policy.shutdown == .none) catch {};
        try view.draw(&self.model, &self.library, &self.java, &self.java_ui, &self.launcher, self.viewServices());
        const launch_phase = self.launcher.snapshot().phase;
        if (try self.synchronizeGameLifecycle()) {
            try self.window.checkNativeDisplay();
            return .close;
        }
        const active = self.activeBackgroundCount();
        if (self.policy.shutdown == .none) {
            self.shutdown_summary = self.runtime().shutdownSummary();
            self.policy.confirm_operations = self.shutdown_summary.any();
        }
        var close_ready = appearance_view.takeClose(&self.appearance_ui);
        if (self.window.takeCloseRequested()) close_ready = appearance_view.guardClose(&self.appearance_ui);
        if (close_ready) {
            if (try self.applyWindowActions(self.policy.closeRequested(active))) {
                try self.window.checkNativeDisplay();
                return .close;
            }
        }
        if (self.policy.shutdown == .prompt) {
            if (shutdown_view.draw(self.shutdown_summary, self.tasks.hasPausableActive())) |choice| {
                if (try self.applyWindowActions(self.policy.chooseClose(choice, active))) {
                    try self.window.checkNativeDisplay();
                    return .close;
                }
            }
        }
        if (self.policy.shutdown == .canceling and active == 0) {
            if (try self.applyWindowActions(self.policy.backgroundJoined())) {
                try self.window.checkNativeDisplay();
                return .close;
            }
        }
        dvui.currentWindow().backend.impl.log_events = false;
        if (self.activeRefreshCount() != 0 or launch_phase == .preparing or self.policy.shutdown != .none) {
            dvui.refresh(null, @src(), null);
        } else if (self.launcher.activeCount() != 0 or launch_phase == .running) {
            dvui.timer(dvui.parentGet().data().id.update("game-running-poll"), 250_000);
        }
        try self.window.checkNativeDisplay();
        return .ok;
    }
};

var app: AppState = undefined;
var initialized: bool = false;

fn instanceFingerprint(document: *const config.Document) u64 {
    var hash = std.hash.Wyhash.init(0);
    for (document.instances) |instance| {
        hash.update(instance.id);
        hash.update(&[_]u8{0});
        hash.update(instance.name);
        hash.update(&[_]u8{0});
    }
    return hash.final();
}

fn launcherDataRoot(args: []const [:0]const u8, environment_root: ?[]const u8) !?[]const u8 {
    var explicit_root: ?[]const u8 = null;
    var default_root: ?[]const u8 = null;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--")) break;
        const destination: *?[]const u8 = if (std.mem.eql(u8, arg, "--data-dir"))
            &explicit_root
        else if (std.mem.eql(u8, arg, "--default-data-dir"))
            &default_root
        else
            continue;
        index += 1;
        if (index == args.len or args[index].len == 0) return error.MissingLauncherDataDirectory;
        destination.* = args[index];
    }
    return explicit_root orelse environment_root orelse default_root;
}

test "launcher data root follows current runtime environment" {
    const args = &.{ "vela", "--default-data-dir", "." };
    try std.testing.expectEqualStrings("environment-a", (try launcherDataRoot(args, "environment-a")).?);
    try std.testing.expectEqualStrings("environment-b", (try launcherDataRoot(args, "environment-b")).?);
    try std.testing.expectEqualStrings(".", (try launcherDataRoot(args, null)).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try launcherDataRoot(&.{"vela"}, null));
}

test "launcher data root explicit argument overrides environment and development default" {
    const args = &.{ "vela", "--default-data-dir", ".", "--data-dir", "实例 directory" };
    try std.testing.expectEqualStrings("实例 directory", (try launcherDataRoot(args, "environment-root")).?);
    try std.testing.expectEqualStrings("environment-root", (try launcherDataRoot(&.{ "vela", "--", "--data-dir", "ignored" }, "environment-root")).?);
}

test "launcher data root rejects missing and empty directory arguments" {
    try std.testing.expectError(error.MissingLauncherDataDirectory, launcherDataRoot(&.{ "vela", "--data-dir" }, null));
    try std.testing.expectError(error.MissingLauncherDataDirectory, launcherDataRoot(&.{ "vela", "--default-data-dir", "" }, null));
}

fn prepareRootStore(a: std.mem.Allocator, io: std.Io, root: []const u8) !config.Store {
    try std.Io.Dir.cwd().createDirPath(io, root);
    return config.Store.init(a, io, root);
}

test "fresh launcher root is created before acquiring its configuration writer" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(parent);
    const root = try std.fs.path.join(a, &.{ parent, "fresh-launcher-root" });
    defer a.free(root);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, root, .{}));
    var store = try prepareRootStore(a, io, root);
    defer store.deinit();
    try std.testing.expectEqual(@as(usize, 0), store.snapshot().instances.len);
    try std.testing.expectError(error.LauncherRootInUse, prepareRootStore(a, io, root));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "fresh-launcher-root/.vela/config.json", .{}));
}

pub fn init(win: *dvui.Window) !void {
    try app.initInPlace(win);
    initialized = true;
}

pub fn deinit(win: *dvui.Window) void {
    _ = win;
    if (initialized) {
        app.deinitInPlace();
        initialized = false;
    }
}

fn drainFrameFailure(service: *file_picker.Service, failure: *?anyerror, err: anyerror) !dvui.App.Result {
    if (failure.* == null) failure.* = err;
    service.beginShutdown();
    if (service.isDrained()) return failure.*.?;
    return .ok;
}

pub fn frame() !dvui.App.Result {
    if (app.fatal_frame_error) |err| {
        const result = try drainFrameFailure(&app.picker, &app.fatal_frame_error, err);
        file_picker_sdl.pump(&app.picker, dvui.currentWindow());
        return result;
    }
    return app.frameActive() catch |err| {
        diagnostic_log.write(.err, .launcher, "frame failed error={s}", .{@errorName(err)});
        _ = app.applyWindowActions(.{ .cancel_background = true }) catch {};
        const result = try drainFrameFailure(&app.picker, &app.fatal_frame_error, err);
        file_picker_sdl.pump(&app.picker, dvui.currentWindow());
        return result;
    };
}

test "fatal frame failure waits for native picker callback then returns original error" {
    const HeldDriver = struct {
        pending: ?*file_picker.Pending = null,
        fn start(context: ?*anyopaque, pending: *file_picker.Pending) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.pending = pending;
        }
    };
    var service = file_picker.Service.init(std.testing.allocator);
    defer service.deinit();
    var failure: ?anyerror = null;
    const ticket = try service.request(.{ .kind = .file });
    var driver: HeldDriver = .{};
    service.startPending(.{ .context = &driver, .start = HeldDriver.start });
    try std.testing.expectEqual(dvui.App.Result.ok, try drainFrameFailure(&service, &failure, error.NativeDisplayFailed));
    try std.testing.expectError(error.ShuttingDown, service.request(.{ .kind = .folder }));
    try std.testing.expectEqual(dvui.App.Result.ok, try drainFrameFailure(&service, &failure, error.LaterFailure));
    driver.pending.?.complete(.{ .path = "/late/result" });
    try std.testing.expectError(error.NativeDisplayFailed, drainFrameFailure(&service, &failure, error.LaterFailure));
    try std.testing.expect(service.isDrained() and service.take(ticket) == null);
}

test {
    _ = @import("core/root.zig");
    _ = state;
    _ = game_library;
    _ = @import("ui/tools_view.zig");
    _ = java_manager;
    _ = java_view;
    _ = game_launch;
    _ = config;
    _ = instance_paths;
    _ = task_registry;
    _ = window_control;
    _ = lifecycle;
    _ = shutdown_view;
    _ = @import("core/java_download.zig");
    _ = @import("core/java_download_tests.zig");
    _ = @import("core/java_download_service_tests.zig");
    _ = @import("ui/tasks_view.zig");
    _ = @import("ui/toast.zig");
    _ = @import("ui/settings_view.zig");
    _ = appearance_view;
    _ = @import("ui/background_image.zig");
    _ = @import("core/appearance.zig");
    _ = java_download_controller;
    _ = java_download_view;
    _ = server_manager;
    _ = servers_view;
    _ = logs_view;
    _ = instance_leases;
    _ = accounts_manager;
    _ = @import("ui/accounts_manager_test.zig");
    _ = @import("ui/error_text.zig");
    _ = i18n;
    _ = accounts_view;
    _ = instances_manager;
    _ = instances_view;
    _ = content_manager;
    _ = instance_creation_controller;
    _ = worlds;
    _ = worlds_manager;
    _ = worlds_view;
    _ = update_manifest;
    _ = update_manager;
    _ = first_run_init;
    _ = @import("ui/update_view.zig");
}
