const std = @import("std");
const dvui = @import("dvui");
const state = @import("model.zig");
const theme = @import("theme.zig");
const i18n = @import("i18n.zig");
const components = @import("components.zig");
const games = @import("../application/game_library.zig");
const game_selection_view = @import("game_selection_view.zig");
const picker_overlays = @import("picker_overlays.zig");
const home_tiles_view = @import("home_tiles_view.zig");
const tools = @import("tools_view.zig");
const java = @import("../application/java_manager.zig");
const java_view = @import("java_view.zig");
const launch = @import("../application/game_launch.zig");
const launch_core = @import("../core/minecraft/launch.zig");
const launch_instance = @import("../application/launch_instance.zig");
const config = @import("../core/config.zig");
const instances = @import("../core/instances.zig");
const task_registry = @import("../core/tasks.zig");
const task_persistence = @import("../core/task_persistence.zig");
const settings_view = @import("settings_view.zig");
const appearance_view = @import("appearance_view.zig");
const cf_credentials_controller = @import("../application/curseforge_credentials_controller.zig");
const java_download_controller = @import("../application/java_download_controller.zig");
const java_download_view = @import("java_download_view.zig");
const avatar_manager = @import("avatar_manager.zig");
const avatar_image = @import("avatar_image.zig");
const news_manager = @import("news_manager.zig");
const update_manager = @import("../application/update_manager.zig");
const server_manager = @import("../application/server_manager.zig");
const servers_view = @import("servers_view.zig");
const logs_view = @import("logs_view.zig");
const tasks_view = @import("tasks_view.zig");
const worlds_manager = @import("../application/worlds_manager.zig");
const worlds_view = @import("worlds_view.zig");
const screenshots_manager = @import("../application/screenshots_manager.zig");
const screenshots_view = @import("screenshots_view.zig");
const accounts_manager = @import("../application/accounts_manager.zig");
const accounts_view = @import("accounts_view.zig");
const instances_manager = @import("../application/instances_manager.zig");
const instances_view = @import("instances_view.zig");
const content_manager = @import("../application/content_manager.zig");
const instance_creation_controller = @import("../application/instance_creation_controller.zig");
const mods_controller = @import("../application/mods_controller.zig");
const mods_view = @import("mods_view.zig");
const mods_page = @import("mods_page.zig");
const favorites = @import("../core/favorites.zig");
const favorites_view = @import("favorites_view.zig");
const game_presets_mod = @import("../core/game_presets.zig");
const game_options_view = @import("game_options_view.zig");
const favorites_batch_installer = @import("../application/favorites_batch_installer.zig");
const favorites_install_picker = @import("favorites_install_picker.zig");
const content_updater = @import("../application/content_updater.zig");
const content_updates_modal = @import("content_updates_modal.zig");

pub fn boundedSidebarWidth(requested: f32, available: f32) f32 {
    const upper = @max(1, @min(500, available - 280));
    const lower = @min(260, upper);
    return std.math.clamp(if (std.math.isFinite(requested)) requested else 276, lower, upper);
}

/// Keep the five standard log actions inside the main pane's content padding.
pub fn boundedLogsSidebarWidth(requested: f32, available: f32) f32 {
    const minimum_main = 2 * theme.spacing.page_padding + 5 * theme.sizing.icon_button;
    const upper = @max(1, @min(500, available - minimum_main));
    const lower = @min(260, upper);
    return std.math.clamp(if (std.math.isFinite(requested)) requested else 276, lower, upper);
}

pub fn boundedInstanceSidebarWidth(requested: f32, available: f32) f32 {
    const upper = @max(1, @min(400, available - 280));
    const lower = @min(260, upper);
    return std.math.clamp(if (std.math.isFinite(requested)) requested else 280, lower, upper);
}

fn guardInstanceLeave(model: *state.Model, ui: *instances_view.Ui, pending: *?state.Msg) void {
    var consumed_leave = false;
    if (model.instance_leave) |destination| {
        if (ui.exit_requested) {
            ui.exit_requested = false;
            model.instance_leave = null;
            pending.* = destination;
            consumed_leave = true;
        } else if (!ui.navigation.isActive() and ui.pending == null and !ui.submitted) {
            model.instance_leave = null;
        }
    }
    if (pending.*) |destination| {
        const leaving = model.panel == .instances and switch (destination) {
            .back, .open_mods => true,
            else => false,
        };
        if (leaving and !consumed_leave) {
            if (model.instance_leave == null) {
                ui.queue(.leave, null);
                model.instance_leave = destination;
            }
            pending.* = null;
        }
    }
}

test "instance exits remain deferred during save and failed publication and consume only once" {
    var model: state.Model = .{};
    state.transition(&model, .open_instances);
    var ui = instances_view.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var pending: ?state.Msg = .back;
    guardInstanceLeave(&model, &ui, &pending);
    try std.testing.expect(pending == null);
    try std.testing.expectEqual(state.Msg.back, model.instance_leave.?);
    try std.testing.expectEqual(instances_view.Action.leave, ui.pending.?.action);

    // The instance finish seam moves the owned leave intent into its dirty prompt.
    ui.pending = null;
    ui.navigation = .{ .prompting = .{ .action = .leave, .text = null } };
    pending = .open_mods;
    guardInstanceLeave(&model, &ui, &pending);
    try std.testing.expect(pending == null and ui.pending == null);
    try std.testing.expectEqual(state.Msg.back, model.instance_leave.?);

    // Save-and-continue hides the prompt while the rename/JOIN/publication runs.
    ui.navigation.beginSaving();
    ui.submitted = true;
    pending = .open_mods;
    guardInstanceLeave(&model, &ui, &pending);
    try std.testing.expect(pending == null and ui.pending == null);
    try std.testing.expectEqual(state.Msg.back, model.instance_leave.?);
    ui.failure = error.PublicationUncertain;
    pending = .back;
    guardInstanceLeave(&model, &ui, &pending);
    try std.testing.expect(pending == null and ui.pending == null);
    try std.testing.expectEqual(state.Msg.back, model.instance_leave.?);

    // Only accepted navigation emits the original destination; it cannot requeue.
    ui.navigation = .none;
    ui.submitted = false;
    ui.exit_requested = true;
    guardInstanceLeave(&model, &ui, &pending);
    try std.testing.expectEqual(state.Msg.back, pending.?);
    try std.testing.expect(model.instance_leave == null and !ui.exit_requested and ui.pending == null);
    pending = null;
    guardInstanceLeave(&model, &ui, &pending);
    try std.testing.expect(pending == null);

    // Cancel clears the parent route; a subsequent exit starts a fresh intent.
    model.instance_leave = .back;
    guardInstanceLeave(&model, &ui, &pending);
    try std.testing.expect(model.instance_leave == null);
    pending = .back;
    guardInstanceLeave(&model, &ui, &pending);
    try std.testing.expect(pending == null);
    try std.testing.expectEqual(state.Msg.back, model.instance_leave.?);
    try std.testing.expectEqual(instances_view.Action.leave, ui.pending.?.action);
    ui.pending = null;
    ui.exit_requested = true;
    guardInstanceLeave(&model, &ui, &pending);
    state.transition(&model, pending.?);
    try std.testing.expectEqual(state.Panel.home, model.panel);
}

test "instances back defers dirty instance exit until navigation acknowledges the destination" {
    var model: state.Model = .{ .panel = .home };
    state.transition(&model, .open_instances);
    try std.testing.expectEqual(state.Panel.instances, model.panel);
    try std.testing.expectEqual(state.Panel.home, model.parentPanel());
    var ui = instances_view.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var pending: ?state.Msg = model.parentMessage();
    guardInstanceLeave(&model, &ui, &pending);
    try std.testing.expect(pending == null);
    try std.testing.expectEqual(state.Msg.back, model.instance_leave.?);
    try std.testing.expectEqual(instances_view.Action.leave, ui.pending.?.action);
    ui.pending = null;
    ui.navigation = .{ .prompting = .{ .action = .leave, .text = null } };
    guardInstanceLeave(&model, &ui, &pending);
    try std.testing.expectEqual(state.Panel.instances, model.panel);
    try std.testing.expect(model.instance_leave != null and pending == null);
    ui.navigation = .none;
    ui.exit_requested = true;
    guardInstanceLeave(&model, &ui, &pending);
    try std.testing.expectEqual(state.Msg.back, pending.?);
    try std.testing.expect(model.instance_leave == null and !ui.exit_requested);
    state.transition(&model, pending.?);
    try std.testing.expectEqual(state.Panel.home, model.panel);
}

pub const Services = struct {
    configuration: *config.Store,
    tasks: *task_registry.Registry,
    task_store: ?*task_persistence.Store = null,
    settings: *settings_view.Ui,
    appearance: *appearance_view.Ui,
    cf_credentials: ?*cf_credentials_controller.Controller = null,
    cf_credentials_failure: ?anyerror = null,
    java_download: *java_download_controller.Controller,
    java_download_ui: *java_download_view.Ui,
    servers: *server_manager.Manager,
    servers_ui: *servers_view.Ui,
    logs: *logs_view.View,
    worlds: *worlds_manager.Manager,
    worlds_ui: *worlds_view.Ui,
    screenshots: ?*screenshots_manager.Manager = null,
    screenshots_ui: ?*screenshots_view.Ui = null,
    avatars: ?*avatar_manager.Manager = null,
    news: ?*news_manager.Manager = null,
    update: ?*update_manager.Manager = null,
    accounts: ?*accounts_manager.Manager = null,
    accounts_ui: ?*accounts_view.Ui = null,
    task_viewport_height: ?f32 = null,
    instances: ?*instances_manager.Manager = null,
    instances_ui: ?*instances_view.Ui = null,
    packs: ?*@import("pack_page.zig").Page = null,
    content: ?*content_manager.Manager = null,
    mods: ?*mods_controller.Controller = null,
    mods_ui: ?*mods_view.Ui = null,
    favorites: ?*favorites.Store = null,
    favorites_ui: ?*favorites_view.Ui = null,
    game_presets: ?*game_presets_mod.Store = null,
    game_options_ui: ?*game_options_view.Ui = null,
    paths: ?*const instances.Paths = null,
    favorites_batch: ?*favorites_batch_installer.Controller = null,
    content_updater: ?*content_updater.Controller = null,
    ordinary_creation: ?*instance_creation_controller.Controller = null,
    allow_mutations: bool = true,
};
const R = dvui.Rect;

fn serviceGates(services: Services) @import("../application/creation_runtime.zig").Gates {
    const Ownership = @import("../application/creation_runtime.zig").Ownership;
    const owners: Ownership = if (services.ordinary_creation) |controller| controller.ownership() else if (services.packs) |page| page.installer.ownership() else .{};
    return owners.gates(services.allow_mutations);
}

fn gatedTaskActionAllowed(action: ?instances_view.Action, allow_mutations: bool) bool {
    if (!allow_mutations) return false;
    return switch (action orelse return false) {
        .cancel, .background_task, .close_task => true,
        else => false,
    };
}

fn launchPinsJava(phase: launch.Phase) bool {
    return phase == .preparing or phase == .running;
}

fn javaIntents(ui: *const java_view.Ui, download_ui: *const java_download_view.Ui) bool {
    return ui.commands.items.len != 0 or ui.search_queued or ui.delete_confirmation != null or ui.download_requested or
        download_ui.pending != null;
}

fn discardJavaIntents(ui: *java_view.Ui, download_ui: *java_download_view.Ui) void {
    java_view.discardPicker(ui);
    java_view.discardCommands(ui);
    ui.download_requested = false;
    download_ui.pending = null;
    download_ui.start_admitted = false;
    download_ui.cancel_requested = false;
}

fn creationServices(services: Services, manager: *java.Manager) ?instance_creation_controller.Services {
    return .{ .store = services.configuration, .java = manager, .java_download = services.java_download, .instances = services.instances orelse return null };
}

fn discardInactivePickers(model: *const state.Model, java_ui: *java_view.Ui, services: Services) void {
    if (model.panel != .java or !services.allow_mutations) java_view.discardPicker(java_ui);
}

pub fn draw(model: *state.Model, library: *games.Controller, manager: *java.Manager, java_ui: *java_view.Ui, launcher: *launch.Controller, services: Services) !void {
    services.appearance.allow_mutations = services.allow_mutations;
    appearance_view.beginFrame(services.appearance, services.configuration);
    theme.applyAppearance(appearance_view.visibleSettings(services.appearance, services.configuration));
    theme.applyTypography();
    const canvas_bounds = dvui.parentGet().data().contentRect();
    appearance_view.drawBackground(services.appearance, services.configuration, canvas_bounds);
    discardInactivePickers(model, java_ui, services);
    if (model.panel == .world_picker and quickPlayInstance(services.configuration.snapshot()) == null) model.panel = .home;
    if (model.active_picker == .world and quickPlayInstance(services.configuration.snapshot()) == null) model.active_picker = .none;
    if (services.allow_mutations) services.worlds_ui.setPageActive(model.panel == .worlds);
    const snapshot = library.snapshot();
    const java_preview = library.previewSnapshot();
    if (services.instances_ui) |ui| {
        ui.java_preview = java_preview;
        ui.favorites_store = services.favorites;
        ui.favorites_batch = services.favorites_batch;
        ui.favorites_icons = if (services.favorites_ui) |fui| if (fui.icon_cache) |*cache| cache else null else null;
        ui.game_presets = services.game_presets;
    }
    if (java_preview.phase == .loading) dvui.timer(dvui.parentGet().data().id.update("instance-java-preview-poll"), 100_000);
    const home_ui = dvui.dataGetPtrDefault(null, dvui.Id.zero, "_vela_home_tiles_ui", home_tiles_view.Ui, .{});
    if (services.avatars) |avatars| {
        avatars.beginPicker(model.panel == .players or model.active_picker == .account or home_ui.isAccountPickerOpen());
        const delay_ms = avatars.retryDelayMilliseconds();
        if (delay_ms != std.math.maxInt(u32)) dvui.timer(dvui.parentGet().data().id.update("player-avatar-poll"), @intCast(@min(@as(u64, delay_ms) * 1000, std.math.maxInt(i32))));
    }
    if (services.news) |news| {
        if (news.tick()) dvui.timer(dvui.parentGet().data().id.update("news-feed-poll"), 80_000);
    }
    if (services.update) |upd| {
        upd.tick();
        if (upd.isBusy()) dvui.timer(dvui.parentGet().data().id.update("update-check-poll"), 80_000);
        if (upd.takeStartupNotification()) |tag| {
            const msg = std.fmt.allocPrint(dvui.currentWindow().arena(), "{s} {s}", .{ i18n.t().home.update_notify_available, tag }) catch "";
            if (msg.len > 0) @import("toast.zig").info(msg);
        }
    }
    try services.servers.updateSelected(services.configuration.snapshot(), services.allow_mutations);
    const server_cards_open = model.panel == .versions or model.panel == .servers or model.active_picker == .game or home_ui.isGamePickerOpen() or (model.panel == .home and home_tiles_view.hasServerTiles(services.configuration.snapshot()));
    try services.servers.updatePicker(services.configuration.snapshot().servers, server_cards_open and services.allow_mutations);
    if (services.allow_mutations and services.configuration.snapshot().selected_server != null) {
        const delay_ms = services.servers.selectedRefreshDelay();
        dvui.timer(dvui.parentGet().data().id.update("selected-server-poll"), @intCast(@min(@as(u64, delay_ms) * 1000, std.math.maxInt(i32))));
    }
    if (server_cards_open and services.allow_mutations) {
        const delay_ms = services.servers.pickerRefreshDelay();
        dvui.timer(dvui.parentGet().data().id.update("server-picker-poll"), @intCast(@min(@as(u64, delay_ms) * 1000, std.math.maxInt(i32))));
    }
    var gates = serviceGates(services);
    gates.java = gates.java or launcher.activeCount() > 0 or if (services.instances) |instance_manager| instance_manager.isBusy() else false;
    java_view.setDownloadController(java_ui, services.java_download);
    java_download_view.beginFrame(services.java_download_ui);
    components.setRunningLauncher(launcher);
    defer components.setRunningLauncher(null);
    if (gates.java) discardJavaIntents(java_ui, services.java_download_ui);
    var pending: ?state.Msg = null;
    var command: ?tools.Command = null;
    var requested_launch: ?home_tiles_view.OwnedLaunchTarget = null;
    var task_action: ?tasks_view.DrawerAction = null;
    if (model.panel == .home) {
        const launch_disabled = gates.instances or gates.content or services.java_download.isDeleting();
        home_tiles_view.draw(home_ui, .{
            .model = model,
            .pending = &pending,
            .store = services.configuration,
            .launcher = launcher,
            .accounts = services.accounts,
            .accounts_ui = services.accounts_ui,
            .avatars = services.avatars,
            .servers = services.servers,
            .worlds = services.worlds,
            .screenshots = services.screenshots,
            .screenshots_ui = services.screenshots_ui,
            .paths = services.paths,
            .tasks = services.tasks,
            .task_action_out = &task_action,
            .news = services.news,
            .update = services.update,
            .picker = services.appearance.picker,
            .allow_mutations = services.allow_mutations,
            .launch_disabled = launch_disabled,
            .selection_enabled = !gates.instances,
            .launch_target_out = &requested_launch,
        });
    } else {
        const available = @max(1, dvui.windowRect().w - 8);
        const instance_panel = model.panel == .instances;
        const sidebar_width = if (instance_panel) &model.instance_sidebar_width else &model.sidebar_width;
        const initial_width = if (instance_panel) boundedInstanceSidebarWidth(sidebar_width.*, available) else if (model.panel == .logs) boundedLogsSidebarWidth(sidebar_width.*, available) else boundedSidebarWidth(sidebar_width.*, available);
        var split = initial_width / available;
        const root = dvui.paned(@src(), .{ .direction = .horizontal, .collapsed_size = 0, .split_ratio = &split, .handle_size = 8 }, .{ .expand = .both, .background = false, .margin = R.all(0), .padding = R.all(0), .label = .{ .text = i18n.t().common.resize_sidebar } });
        defer root.deinit();
        const resized_width = if (instance_panel) boundedInstanceSidebarWidth(split * available, available) else if (model.panel == .logs) boundedLogsSidebarWidth(split * available, available) else boundedSidebarWidth(split * available, available);
        split = resized_width / available;
        if (@abs(resized_width - initial_width) > 0.1) sidebar_width.* = resized_width;
        if (root.showFirst()) {
            switch (model.panel) {
                .more => tools.moreMenu(model, &pending),
                .java => {
                    const side = tools.beginUtilityMenu(i18n.t().nav.java);
                    defer side.deinit();
                    tools.utilityMenuFooter(model, &pending);
                    java_view.drawSidebar(java_ui, manager, !gates.java);
                },
                .servers => {
                    const side = tools.beginUtilityMenu(i18n.t().nav.servers);
                    defer side.deinit();
                    tools.utilityMenuFooter(model, &pending);
                    if (!gates.instances) servers_view.drawSidebar(services.servers_ui, services.configuration, services.servers);
                },
                .logs => {
                    const side = tools.beginUtilityMenu(i18n.t().nav.game_logs);
                    defer side.deinit();
                    if (services.logs.drawNavigationFooter(launcher)) pending = .back;
                    try services.logs.drawSidebar(launcher);
                },
                .instances => {
                    const side = instances_view.sidebarPanel(@src());
                    defer side.deinit();
                    instances_view.sidebarHeading(@src());
                    if (instances_view.sidebarFooter(@src(), model.parentLabel())) pending = model.parentMessage();
                    if (services.instances) |instance_manager| if (services.instances_ui) |ui| instances_view.drawSidebar(ui, services.configuration, instance_manager, !gates.instances);
                },
                .mods => if (services.mods) |controller| {
                    if (services.mods_ui) |ui| mods_page.sidebar(model, &pending, services.configuration.snapshot(), controller, ui, !gates.content);
                },
                .worlds => {
                    const side = tools.beginUtilityMenu(i18n.t().nav.worlds_short);
                    defer side.deinit();
                    tools.utilityMenuFooter(model, &pending);
                    worlds_view.drawSidebar(services.worlds_ui, services.configuration.snapshot(), services.worlds, !gates.worlds);
                },
                .screenshots => {
                    const side = tools.beginUtilityMenu(i18n.t().nav.screenshots);
                    defer side.deinit();
                    tools.utilityMenuFooter(model, &pending);
                    if (services.screenshots) |smgr| if (services.screenshots_ui) |sui| screenshots_view.drawSidebar(sui, services.configuration.snapshot(), smgr, services.allow_mutations);
                },
                .favorites => {
                    const side = tools.beginUtilityMenu(i18n.t().nav.favorites);
                    defer side.deinit();
                    tools.utilityMenuFooter(model, &pending);
                    if (services.favorites) |store| if (services.favorites_ui) |ui| favorites_view.drawSidebar(ui, store, services.allow_mutations);
                },
                .game_options => {
                    const side = tools.beginUtilityMenu(i18n.t().nav.game_options);
                    defer side.deinit();
                    tools.utilityMenuFooter(model, &pending);
                    if (services.game_presets) |store| if (services.game_options_ui) |ui| game_options_view.drawSidebar(ui, store, services.allow_mutations);
                },
                else => sidebar(model, &pending, services.configuration.snapshot(), services.servers, services.worlds, services.avatars),
            }
        }
        if (services.instances_ui) |ui| if (services.instances) |manager_| {
            ui.creation_presented = if (services.ordinary_creation) |controller| controller.presentsCreation(manager_) else false;
        };
        if (root.showSecond()) try content(model, snapshot, &pending, manager, java_ui, launcher, services);
    }
    if (task_action) |drawer_action| switch (drawer_action) {
        .open_instance => |instance_id| {
            if (services.instances_ui) |ui| ui.queue(.select, instance_id);
            model.panel = .instances;
        },
        .open_logs => |target| {
            if (target) |text| {
                if (std.fmt.parseInt(u64, text, 10)) |attempt_id| launcher.selectSession(attempt_id) else |_| {}
            }
            model.panel = .logs;
        },
        .abandon_task => |req| {
            if (req.persistence_key) |key| {
                if (services.task_store) |store| store.remove(key);
            }
            _ = services.tasks.removePaused(req.task_id);
        },
        .resume_task => |req| {
            if (services.allow_mutations) {
                if (services.task_store) |store| {
                    if (store.find(req.persistence_key)) |entry| {
                        if (services.ordinary_creation) |controller| {
                            if (creationServices(services, manager)) |bound| {
                                const row: config.Instance = .{
                                    .id = entry.instance.id,
                                    .name = entry.instance.name,
                                    .minecraft_version = entry.instance.minecraft_version,
                                    .loader = entry.instance.loader,
                                    .loader_version = entry.instance.loader_version,
                                    .java_path = entry.instance.java_path,
                                    .min_memory_mb = entry.instance.min_memory_mb,
                                    .max_memory_mb = entry.instance.max_memory_mb,
                                    .debug_launch = entry.instance.debug_launch,
                                    .disable_forge_early_window = entry.instance.disable_forge_early_window,
                                };
                                const java_policy: instance_creation_controller.JavaPolicy = switch (entry.instance.java_policy) {
                                    .auto => .auto,
                                    .download => .{ .download = entry.instance.java_download_major orelse 21 },
                                    .skip => .skip,
                                };
                                if (controller.startOrdinary(row, java_policy, bound)) |_| {
                                    if (controller.creationSnapshot().task_id) |new_task_id| {
                                        services.tasks.setMode(new_task_id, .background);
                                    }
                                    _ = services.tasks.removePaused(req.task_id);
                                    dvui.refresh(null, @src(), null);
                                } else |err| {
                                    components.alert(@src(), i18n.t().home.resume_task_failed, @errorName(err));
                                }
                            }
                        }
                    }
                }
            }
        },
    };
    if (services.packs) |packs| @import("pack_view.zig").dialogs(&packs.ui, try packs.presentation(dvui.currentWindow().arena()), services.allow_mutations);
    if (model.panel == .mods) if (services.mods) |controller| if (services.mods_ui) |ui| if (services.content) |backend| try mods_page.dialogsWithUpdater(model, services.configuration.snapshot(), controller, ui, backend, !gates.content, services.content_updater);
    if (services.instances_ui) |ui| if (ui.manage_requested) {
        ui.manage_requested = false;
        if (ui.draft.id) |id| {
            if (model.mods_instance.set(id)) pending = .open_mods;
        }
    };
    if (!gates.instances) servers_view.drawModal(services.servers_ui, services.configuration.snapshot());
    if (services.instances_ui) |ui| {
        if (services.instances) |manager_| {
            ui.creation_presented = if (services.ordinary_creation) |controller| controller.presentsCreation(manager_) else false;
            if (!(if (services.packs) |packs| packs.installer.presentsCreation(manager_) else false)) {
                const task_snap = if (ui.creation_presented) services.ordinary_creation.?.creationSnapshot() else manager_.snapshot();
                instances_view.syncTaskSnapshot(ui, task_snap);
                if (task_snap.task_id) |tid| {
                    if (services.tasks.isBackground(tid)) ui.task.visible = false;
                }
            }
        }
        instances_view.drawModal(ui, !gates.instances);
    }
    if (!gates.java) {
        java_view.drawModal(java_ui);
        if (java_ui.download_requested) {
            java_ui.download_requested = false;
            java_ui.acquisition_open = true;
            java_ui.acquisition_mode = .download;
            if (services.java_download.snapshot().phase != .running) java_download_view.suggestMajor(services.java_download_ui, java_ui.requested_major);
            pending = .open_java;
        }
    } else discardJavaIntents(java_ui, services.java_download_ui);
    if (!gates.worlds) try worlds_view.drawModal(services.worlds_ui, services.configuration.snapshot(), services.worlds);
    if (model.panel == .screenshots) if (services.screenshots) |smgr| if (services.screenshots_ui) |sui| screenshots_view.drawModals(sui, services.configuration.snapshot(), smgr, services.appearance.picker, services.allow_mutations);
    if (services.favorites) |store| if (services.favorites_ui) |ui| favorites_view.drawModal(ui, store, services.allow_mutations);
    if (services.game_presets) |store| if (services.game_options_ui) |ui| game_options_view.drawModal(ui, services.configuration.snapshot(), store);
    if (services.instances_ui) |ui| guardInstanceLeave(model, ui, &pending);
    appearance_view.guardNavigation(services.appearance, &pending, services.configuration);
    try appearance_view.dialogs(services.appearance, services.configuration);
    handleHomeLaunch(model, home_ui, requested_launch, manager, launcher, services, gates);
    drawActivePickerOverlay(model, services, gates);
    if (pending) |msg| {
        const selection_allowed = !gates.instances and model.panel == .versions;
        const transition_allowed = switch (msg) {
            .use_game, .select_instance, .select_server => selection_allowed,
            .select_world => !gates.instances,
            .start => !gates.instances and !gates.content and !services.java_download.isDeleting(),
            else => true,
        };
        if (transition_allowed) {
            state.transition(model, msg);
            dvui.refresh(null, @src(), null);
        }
        switch (msg) {
            .start => if (!gates.instances and !gates.content and !services.java_download.isDeleting()) {
                startGame(model, manager, launcher, services);
                if (model.launch_error) |err| components.alert(@src(), i18n.t().home.launch_failed_title, launchFailureMessage(err));
            },
            .select_instance => |id| if (selection_allowed) {
                model.launch_error = null;
                game_selection_view.selectInstance(services.configuration, services.servers, id) catch |err| {
                    model.launch_error = err;
                };
                syncSelectedGame(model, services.configuration.snapshot());
            },
            .select_server => |id| if (selection_allowed) {
                model.launch_error = null;
                game_selection_view.selectServer(services.configuration, services.servers, id) catch |err| {
                    model.launch_error = err;
                };
                syncSelectedGame(model, services.configuration.snapshot());
            },
            .select_world => |folder| if (!gates.instances) {
                model.launch_error = null;
                var document = services.configuration.snapshot().*;
                document.selected_world = folder;
                services.configuration.update(document) catch |err| {
                    model.launch_error = err;
                };
            },
            .use_game => |name| if (selection_allowed) {
                const current = services.configuration.snapshot();
                if (instances.findByName(current, name)) |instance| {
                    var document = current.*;
                    if (current.selected_instance == null or !std.mem.eql(u8, current.selected_instance.?, instance.id)) document.selected_world = null;
                    document.selected_instance = instance.id;
                    document.selected_server = null;
                    services.configuration.update(document) catch |err| {
                        model.launch_error = err;
                    };
                } else {
                    model.launch_error = error.InstanceNotConfigured;
                    model.panel = .instances;
                }
            },
            else => {},
        }
    }
    if (services.instances_ui) |ui| {
        if (ui.catalogue_requested and !gates.content and !gates.instances and snapshot.phase != .loading) {
            ui.catalogue_requested = false;
            command = .load;
        }
    }
    if (!gates.content) {
        if (command) |cmd| {
            model.library_error = null;
            switch (cmd) {
                .load => library.refreshCatalogue() catch |err| {
                    model.library_error = err;
                    if (services.instances_ui) |ui| ui.failure = err;
                },

                .cancel => library.cancel(),
            }
        }
    }
    // Navigation invalidates picker receipts before any consumer can apply them.
    discardInactivePickers(model, java_ui, services);
    if (model.panel == .java and !gates.java) java_view.syncPicker(java_ui);
    // A start intent above can acquire the launch lease in this same frame.
    const java_blocked = gates.java or launchPinsJava(launcher.snapshot().phase) or if (services.instances) |instance_manager| instance_manager.isBusy() else false;
    if (!java_blocked) java_view.finish(java_ui, manager) else discardJavaIntents(java_ui, services.java_download_ui);
    const leaving_settings = model.panel != .more or model.category != .settings;
    if (leaving_settings) services.settings.flush();
    if (services.allow_mutations) {
        if (services.cf_credentials) |controller| {
            settings_view.finishWithCredentials(services.settings, services.configuration, controller, gates.content or if (services.content) |content_service| content_service.isBusy() else false);
        } else if (services.cf_credentials_failure != null) {
            settings_view.finishUnavailable(services.settings, services.configuration);
        } else if (gates.content) {
            settings_view.finishUnavailable(services.settings, services.configuration);
        } else settings_view.finish(services.settings, services.configuration);
    }
    if (leaving_settings) services.settings.clearSecrets();
    if (!gates.content) {
        if (services.content) |content_service| {
            const credential_lease = if (services.cf_credentials) |controller| controller.lease() else services.cf_credentials_failure != null;
            if (credential_lease and !content_service.isBusy() and !content_service.snapshot().recovery_required) try content_service.setCurseForgePolicy(.{});
        }
    }
    if (!java_blocked) java_download_view.finish(services.java_download_ui, services.java_download);
    if (services.mods) |controller| if (services.mods_ui) |ui| if (services.content) |backend| mods_page.finish(model, services.configuration, controller, ui, backend, !gates.content);
    if (!gates.instances) {
        servers_view.finish(services.servers_ui, services.configuration, services.servers);
        if (services.servers_ui.binding_navigation_ready) {
            services.servers_ui.binding_navigation_ready = false;
            state.transition(model, .open_servers);
        }
    } else servers_view.discardPending(services.servers_ui);
    services.logs.finish(launcher);
    if (services.allow_mutations) services.worlds_ui.setPageActive(model.panel == .worlds);
    if (!gates.worlds) {
        worlds_view.finish(services.worlds_ui, services.configuration, services.worlds);
        if (services.game_presets) |store| if (services.game_options_ui) |ui| if (services.paths) |p| game_options_view.finish(ui, services.configuration.snapshot(), store, p);
        syncSidebarWorlds(model, services.configuration.snapshot(), services.worlds, home_ui);
    }
    if (services.accounts) |accounts| if (services.accounts_ui) |ui| accounts_view.finishWithAllowed(ui, services.configuration, accounts, !gates.instances);
    // Run packs.finish before instances_view so queued pack navigation settles in the same frame.
    if (services.packs) |packs| if (services.instances_ui) |ui| if (creationServices(services, manager)) |bound| {
        const pack_allowed = services.allow_mutations and (packs.installer.ownership().pinned or !(if (services.ordinary_creation) |controller| controller.ownership().pinned else false));
        packs.finish(model, ui, bound, pack_allowed);
    };
    const instances_gated = gates.instances or (if (services.packs) |packs| packs.installer.ownership().pinned else false);
    if (!instances_gated) {
        if (services.instances) |manager_| {
            if (services.instances_ui) |ui| {
                if (manager_.setDefaultJava(defaultInstallerJava(manager.entries()))) |_| {
                    const before_submitted = ui.submitted;
                    const before_mode = ui.mode;
                    if (services.ordinary_creation) |controller| {
                        if (creationServices(services, manager)) |bound| {
                            instances_view.finishWithPreflight(ui, services.configuration, manager_, controller, bound, services.allow_mutations);
                        } else instances_view.finish(ui, services.configuration, manager_);
                    } else instances_view.finish(ui, services.configuration, manager_);
                    if (ui.submitted != before_submitted or ui.mode != before_mode) dvui.refresh(null, @src(), null);
                } else |err| {
                    ui.failure = err;
                }
            }
        }
    } else if (services.instances) |manager_| {
        if (services.instances_ui) |ui| {
            if (ui.creation_active and services.ordinary_creation != null) {
                if (creationServices(services, manager)) |bound| instances_view.finishWithPreflight(ui, services.configuration, manager_, services.ordinary_creation.?, bound, services.allow_mutations);
            } else if (gatedTaskActionAllowed(if (ui.pending) |action| action.action else null, services.allow_mutations)) {
                instances_view.finish(ui, services.configuration, manager_);
            }
        }
    }
    appearance_view.finish(services.appearance, services.configuration);
}

fn defaultInstallerJava(runtimes: []const java.Runtime) ?[]const u8 {
    var best: ?java.Runtime = null;
    for (runtimes) |runtime| {
        if (runtime.major < 8) continue;
        if (best == null or runtime.major > best.?.major) best = runtime;
    }
    return if (best) |runtime| runtime.path else null;
}

fn launchFailureMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.InstanceNotSelected, error.InstanceNotConfigured => i18n.t().home.launch_err_no_instance,
        error.NoAccountSelected => i18n.t().home.launch_err_no_account,
        error.LoginRequired, error.AuthorizationExpired => i18n.t().home.launch_err_login_required,
        error.JavaDeleteBusy => i18n.t().home.launch_err_java_delete_busy,
        error.InstallInProgress => i18n.t().home.launch_err_install_in_progress,
        error.InstanceRunning => i18n.t().home.launch_err_instance_running,
        error.Busy => i18n.t().home.launch_err_busy,
        error.ServerInstanceMismatch => i18n.t().home.launch_err_server_mismatch,
        else => i18n.fmt(i18n.t().home.launch_err_fmt, .{ .err = @errorName(err) }),
    };
}

fn recordLaunchHistory(store: *config.Store, io: std.Io, launched_doc: *const config.Document) void {
    const arena = dvui.currentWindow().arena();
    const now_ms: i64 = @intCast(std.Io.Clock.real.now(io).toMilliseconds());
    const entry: config.RecentLaunch = .{
        .account_id = launched_doc.selected_account,
        .instance_id = launched_doc.selected_instance,
        .server_id = launched_doc.selected_server,
        .world_folder = launched_doc.selected_world,
        .launched_at_ms = now_ms,
    };
    const current_doc = store.snapshot();
    const updated = config.recordRecentLaunch(arena, current_doc.recent_launches, entry) catch return;
    var next_doc = current_doc.*;
    next_doc.recent_launches = updated;
    store.update(next_doc) catch {};
}

fn startGame(model: *state.Model, manager: *java.Manager, launcher: *launch.Controller, services: Services) void {
    const document = services.configuration.snapshot();
    model.launch_error = null;
    if (services.java_download.isDeleting()) {
        model.launch_error = error.JavaDeleteBusy;
        return;
    }
    if (servers_view.requestLaunchBinding(services.servers_ui, document) catch |err| {
        model.launch_error = err;
        return;
    }) {
        dvui.refresh(null, @src(), null);
        return;
    }
    const selection = launch_instance.prepare(document, manager, services.accounts) catch |err| {
        model.launch_error = err;
        return;
    };
    const main_init = dvui.App.main_init orelse return;
    selection.start(main_init.gpa, main_init.io, launcher) catch |err| {
        model.launch_error = err;
        return;
    };
    recordLaunchHistory(services.configuration, main_init.io, document);
}

fn startTarget(model: *state.Model, manager: *java.Manager, launcher: *launch.Controller, services: Services, target: home_tiles_view.LaunchTarget) void {
    var document = services.configuration.snapshot().*;
    if (target.account_id) |aid| document.selected_account = aid;
    if (target.server_id) |sid| {
        document.selected_server = sid;
        document.selected_world = null;
        for (document.servers) |srv| if (std.mem.eql(u8, srv.id, sid)) {
            if (srv.instance_id) |inst_id| document.selected_instance = inst_id;
            break;
        };
    } else {
        document.selected_server = null;
        if (target.instance_id) |iid| document.selected_instance = iid;
        document.selected_world = target.world_folder;
    }
    model.launch_error = null;
    if (services.java_download.isDeleting()) {
        model.launch_error = error.JavaDeleteBusy;
        return;
    }
    if (servers_view.requestLaunchBinding(services.servers_ui, &document) catch |err| {
        model.launch_error = err;
        return;
    }) {
        dvui.refresh(null, @src(), null);
        return;
    }
    const selection = launch_instance.prepare(&document, manager, services.accounts) catch |err| {
        model.launch_error = err;
        return;
    };
    const main_init = dvui.App.main_init orelse return;
    selection.start(main_init.gpa, main_init.io, launcher) catch |err| {
        model.launch_error = err;
        return;
    };
    recordLaunchHistory(services.configuration, main_init.io, &document);
}

fn handleHomeLaunch(
    model: *state.Model,
    home_ui: *home_tiles_view.Ui,
    requested: ?home_tiles_view.OwnedLaunchTarget,
    manager: *java.Manager,
    launcher: *launch.Controller,
    services: Services,
    gates: anytype,
) void {
    if (gates.instances or gates.content or services.java_download.isDeleting()) return;
    const doc = services.configuration.snapshot();

    if (requested) |req| {
        const target = req.slice();
        const needs_switch = if (target.account_id) |aid|
            (doc.selected_account == null or !std.mem.eql(u8, doc.selected_account.?, aid))
        else
            false;
        if (needs_switch) {
            if (services.accounts_ui) |aui| {
                home_ui.pending_launch = req;
                home_ui.waiting_account_switch = true;
                aui.queueSelect(target.account_id.?);
                dvui.refresh(null, @src(), null);
                return;
            }
        }
        startTarget(model, manager, launcher, services, target);
        if (model.launch_error) |err| components.alert(@src(), i18n.t().home.launch_failed_title, launchFailureMessage(err));
        return;
    }

    if (home_ui.pending_launch) |pending_req| {
        if (services.accounts) |acct_mgr| {
            const snap = acct_mgr.snapshot();
            if (snap.busy) return;
            if (snap.failure != null) {
                home_ui.pending_launch = null;
                home_ui.waiting_account_switch = false;
                return;
            }
        }
        const target = pending_req.slice();
        const matched = if (target.account_id) |aid|
            (doc.selected_account != null and std.mem.eql(u8, doc.selected_account.?, aid))
        else
            true;
        if (matched) {
            home_ui.pending_launch = null;
            home_ui.waiting_account_switch = false;
            startTarget(model, manager, launcher, services, target);
            if (model.launch_error) |err| components.alert(@src(), i18n.t().home.launch_failed_title, launchFailureMessage(err));
        }
    }
}

fn gap(src: std.builtin.SourceLocation, height: f32) void {
    _ = dvui.spacer(src, .{ .min_size_content = .{ .h = height } });
}

fn sidebar(model: *state.Model, pending: *?state.Msg, document: *const config.Document, manager: *server_manager.Manager, worlds: *worlds_manager.Manager, avatars: ?*avatar_manager.Manager) void {
    const account = selectedAccount(document);
    const name = if (account) |value| value.name else i18n.t().home.choose_player;
    const kind: ?[]const u8 = if (account) |value| (if (value.kind == .microsoft) "Microsoft" else i18n.t().home.offline_account) else null;
    const side = components.sidebarPanel(@src());
    defer side.deinit();
    if (model.panel == .players or model.panel == .versions or model.panel == .world_picker) {
        if (components.sidebarFooter(@src(), model.parentLabel(), true)) pending.* = model.parentMessage();
    } else {
        if (components.sidebarFooter(@src(), i18n.t().nav.more, true)) pending.* = .open_more;
    }
    const compact = side.data().contentRect().h < 440;
    const spacing: f32 = if (compact) theme.spacing.card_gap else 32;
    components.title(@src(), "Vela Launcher");
    gap(@src(), spacing);
    {
        const name_font = theme.headingFont();
        const kind_font = theme.captionFont();
        const text_height = name_font.textSize(name).h + if (kind) |label| theme.style.cards.sidebar_account_text_gap + kind_font.textSize(label).h else @as(f32, 0);
        const row_height = @max(theme.style.cards.sidebar_account_height - 2 * theme.style.cards.sidebar_account_padding_y, text_height);
        var player: dvui.ButtonWidget = undefined;
        player.init(@src(), .{ .draw_focus = false }, .{ .tag = "sidebar-player", .expand = .horizontal, .min_size_content = .{ .h = row_height }, .max_size_content = .width(0), .padding = .{ .x = theme.style.cards.sidebar_account_padding_x - 1, .w = theme.style.cards.sidebar_account_padding_x - 1, .y = theme.style.cards.sidebar_account_padding_y - 1, .h = theme.style.cards.sidebar_account_padding_y - 1 }, .margin = R.all(0), .border = R.all(1), .corners = .all(theme.cardRadius()), .color_fill = .{ .color = theme.colors.sidebar }, .color_border = .{ .color = dvui.Color.transparent }, .label = .{ .text = i18n.t().home.choose_player } });
        defer player.deinit();
        player.processEvents();
        theme.surface.buttonFill(&player);
        {
            const identity = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .min_size_content = .{ .h = row_height }, .padding = R.all(0), .margin = R.all(0) });
            defer identity.deinit();
            {
                const avatar = dvui.box(@src(), .{}, .{ .min_size_content = dvui.Size.all(theme.style.cards.avatar), .max_size_content = .size(dvui.Size.all(theme.style.cards.avatar)), .gravity_y = 0.5, .padding = R.all(0), .margin = R.all(0), .border = R.all(0), .background = false });
                defer avatar.deinit();
                drawAccountAvatar(account, avatars);
            }
            _ = dvui.spacer(@src(), .{ .min_size_content = .width(theme.style.cards.sidebar_account_gap) });
            const details = dvui.box(@src(), .{}, .{ .expand = .horizontal, .max_size_content = .width(0), .min_size_content = .{ .h = text_height }, .gravity_y = 0.5, .padding = R.all(0), .margin = R.all(0) });
            defer details.deinit();
            dvui.labelNoFmt(@src(), name, .{ .ellipsize = true, .align_y = 0.5 }, .{ .font = name_font, .expand = .horizontal, .max_size_content = .width(0), .padding = R.all(0), .margin = R.all(0) });
            if (kind) |label| {
                gap(@src(), theme.spacing.detail_gap);
                components.hint(@src(), label);
            }
        }
        theme.drawCardOutline(player.data(), player.focused());
        if (player.clicked()) model.active_picker = if (model.active_picker == .account) .none else .account;
    }
    gap(@src(), theme.style.cards.sidebar_identity_gap);
    const body = components.scrollBody(@src());
    defer body.deinit();
    const width = dvui.parentGet().data().contentRect().w;
    if (document.selected_server) |id| {
        for (document.servers) |server| {
            if (!std.mem.eql(u8, server.id, id)) continue;
            const query = manager.pickerSnapshot(id);
            if (game_selection_view.serverCard(@src(), server, document, query, false, true, width, "sidebar-game-target")) {
                model.active_picker = if (model.active_picker == .game) .none else .game;
            }
            return;
        }
    }
    if (document.selected_instance) |id| {
        if (instances.findById(document, id)) |instance| {
            if (components.sidebarInstanceItem(@src(), instance.*, .{ .tag = "sidebar-game-target", .gap_after = 0 })) {
                model.active_picker = if (model.active_picker == .game) .none else .game;
            }
            if (launch_core.supportsQuickPlaySingleplayer(instance.minecraft_version)) {
                gap(@src(), theme.spacing.row_gap);
                if (worlds_view.drawSidebarTarget(@src(), document, instance.*, worlds, width, model.active_picker == .world)) {
                    model.active_picker = if (model.active_picker == .world) .none else .world;
                }
            }
            return;
        }
    }
    if (components.selectionCard(@src(), "choose-game", configuredGameName(model, document), .{ .width = width, .tag = "sidebar-game-target", .nested = true })) {
        model.active_picker = if (model.active_picker == .game) .none else .game;
    }
}

fn quickPlayInstance(document: *const config.Document) ?config.Instance {
    if (document.selected_server != null) return null;
    const id = document.selected_instance orelse return null;
    const instance = instances.findById(document, id) orelse return null;
    if (!launch_core.supportsQuickPlaySingleplayer(instance.minecraft_version)) return null;
    return instance.*;
}

fn syncSidebarWorlds(model: *const state.Model, document: *const config.Document, worlds: *worlds_manager.Manager, home_tiles_ui: ?*const home_tiles_view.Ui) void {
    switch (model.panel) {
        .home, .players, .versions, .world_picker => {},
        else => return,
    }
    if (home_tiles_ui) |ui| if (ui.isWorldPickerVisible()) return;
    const instance = quickPlayInstance(document) orelse return;
    if (worlds.hasBackgroundWork()) return;
    const snap = worlds.snapshot();
    const matched = if (snap.instance) |current|
        std.mem.eql(u8, current.id, instance.id) and std.mem.eql(u8, current.name, instance.name)
    else
        false;
    if (!matched) {
        worlds.select(instance) catch {};
    } else if (worlds.pollWatch()) {
        worlds.refreshSilent() catch {};
    }
}

fn selectedAccount(document: *const config.Document) ?config.Account {
    const id = document.selected_account orelse return null;
    for (document.accounts) |account| if (std.mem.eql(u8, account.id, id)) return account;
    return null;
}

fn drawAccountAvatar(account: ?config.Account, avatars: ?*avatar_manager.Manager) void {
    if (account) |value| {
        if (avatars) |manager| {
            avatar_image.draw(@src(), manager.face(value));
            return;
        }
        if (avatar_image.defaultFace(dvui.currentWindow().arena(), value.uuid)) |default| {
            var face = default;
            avatar_image.draw(@src(), &face);
            return;
        } else |_| {}
        const badge = theme.surface.box(@src(), .{}, .{
            .expand = .both,
            .padding = R.all(0),
            .margin = R.all(0),
            .border = R.all(0),
            .corners = .all(theme.controlRadius()),
            .background = true,
            .color_fill = .{ .color = theme.colors.accent },
            .role = .none,
        });
        defer badge.deinit();
        dvui.labelNoFmt(@src(), accountInitial(account), .{ .align_x = 0.5, .align_y = 0.5 }, .{ .gravity_x = 0.5, .gravity_y = 0.5, .font = theme.fontSized(theme.typography.avatar), .color_text = .{ .color = theme.style.colors.on_accent }, .padding = R.all(0), .margin = R.all(0), .background = false });
        return;
    }
    const placeholder = theme.surface.box(@src(), .{}, .{
        .expand = .both,
        .padding = R.all(0),
        .margin = R.all(0),
        .border = R.all(1),
        .corners = .all(theme.controlRadius()),
        .background = true,
        .color_fill = .{ .color = theme.colors.selected_surface },
        .color_border = .{ .color = theme.colors.outline },
        .role = .none,
    });
    defer placeholder.deinit();
    components.fixedIcon(@src(), "no-account", dvui.entypo.plus, theme.sizing.sidebar_icon, .{
        .gravity_x = 0.5,
        .color_text = .{ .color = theme.colors.muted },
    });
}

fn accountInitial(account: ?config.Account) []const u8 {
    const name = if (account) |value| value.name else return "?";
    if (name.len == 0) return "?";
    const length = std.unicode.utf8ByteSequenceLength(name[0]) catch return "?";
    return name[0..@min(length, name.len)];
}

fn contentTransitionKey(model: *const state.Model, manager: *const java.Manager, java_ui: *const java_view.Ui, services: Services) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(&.{@backingInt(model.panel)});
    switch (model.panel) {
        .more => h.update(&.{@backingInt(model.category)}),
        .instances => if (services.instances_ui) |ui| {
            const mode = if (ui.mode == .delete_confirm) instances_view.Mode.options else ui.mode;
            h.update(&.{@backingInt(mode)});
            if (mode == .options) {
                if (ui.draft.id) |id| h.update(id);
            }
        },
        .java => {
            const acquiring = java_ui.acquisition_open or manager.entries().len == 0;
            h.update(&.{@intFromBool(acquiring)});
            if (acquiring) {
                h.update(&.{@backingInt(java_ui.acquisition_mode)});
            } else if (java_ui.selected_path) |path| {
                h.update(path);
            }
        },
        .servers => {
            h.update(&.{@intFromBool(services.servers_ui.editor_open)});
            if (services.servers_ui.editor_open) {
                h.update(&.{@intFromBool(services.servers_ui.adding)});
                if (services.servers_ui.draft.id) |id| h.update(id);
            } else if (services.configuration.snapshot().selected_server) |id| {
                h.update(id);
            }
        },
        .mods => if (services.mods_ui) |ui| {
            h.update(&.{ @backingInt(ui.acquisition.route), @backingInt(ui.kind) });
            if (model.mods_instance.len > 0) {
                h.update(model.mods_instance.get());
            } else if (services.configuration.snapshot().selected_instance) |id| {
                h.update(id);
            }
        },
        .favorites => if (services.favorites_ui) |ui| {
            h.update(&.{@backingInt(ui.filter_mode)});
            if (ui.filter_mode == .kind) h.update(&.{@backingInt(ui.filter_kind)});
            if (ui.filter_mode == .group) h.update(std.mem.sliceTo(&ui.filter_group_id, 0));
        },
        .worlds, .world_picker => {
            const doc = services.configuration.snapshot();
            const snap = services.worlds.snapshot();
            if (doc.selected_instance) |desired_id| {
                const ready = if (snap.instance) |src| std.mem.eql(u8, src.id, desired_id) else false;
                h.update(&.{@intFromBool(ready)});
                if (ready) h.update(desired_id);
            }
        },
        else => {},
    }
    return h.final();
}

fn content(model: *state.Model, snapshot: games.Snapshot, pending: *?state.Msg, manager: *java.Manager, java_ui: *java_view.Ui, launcher: *launch.Controller, services: Services) !void {
    var gates = serviceGates(services);
    gates.java = gates.java or launchPinsJava(launcher.snapshot().phase);
    const parent_id = dvui.parentGet().data().id;
    const key = contentTransitionKey(model, manager, java_ui, services);

    const previous = dvui.dataGet(null, parent_id, "content_panel", u64);
    if (previous == null or previous.? != key) {
        dvui.animation(parent_id, "content_enter", .{ .end_time = 160_000, .easing = dvui.easing.outCubic });
    }
    dvui.dataSet(null, parent_id, "content_panel", key);
    const progress = if (dvui.animationGet(parent_id, "content_enter")) |a| a.value() else 1;
    const offset = @round(12 * (1 - progress));
    const compact_home = model.panel == .home and (services.task_viewport_height orelse dvui.windowRect().h) < 520;
    const compact_instances = model.panel == .instances and (dvui.windowRect().w < theme.style.layout.compact_page_width or dvui.windowRect().h < theme.style.layout.compact_page_height);
    const padding: f32 = if (compact_home) theme.spacing.panel_compact_padding else if (compact_instances) theme.spacing.sidebar_padding else theme.spacing.page_padding;
    const pane = dvui.box(@src(), .{}, .{ .id_extra = @backingInt(model.panel), .expand = .both, .padding = .{ .x = padding, .w = padding, .y = padding + offset, .h = @max(0, padding - offset) } });
    defer pane.deinit();
    const previous_clip = dvui.clip(pane.data().contentRectScale().r);
    defer dvui.clipSet(previous_clip);
    const previous_alpha = dvui.alpha(progress);
    defer dvui.alphaSet(previous_alpha);
    switch (model.panel) {
        .home => try drawHome(selectedInstanceSnapshot(launcher, services.configuration.snapshot()), pending, services),
        .players => drawAccountSelection(model, selectedInstanceSnapshot(launcher, services.configuration.snapshot()), pending, services),
        .versions => drawGameSelection(model, selectedInstanceSnapshot(launcher, services.configuration.snapshot()), pending, services),
        .world_picker => drawWorldSelection(model, selectedInstanceSnapshot(launcher, services.configuration.snapshot()), pending, services),
        .more => switch (model.category) {
            .settings => if (services.cf_credentials) |controller|
                try settings_view.drawWithCredentials(services.settings, controller, services.configuration.snapshot().settings, gates.content or if (services.content) |content_service| content_service.isBusy() else false)
            else if (services.cf_credentials_failure) |failure|
                try settings_view.drawUnavailable(services.settings, services.configuration.snapshot().settings, failure)
            else
                try settings_view.draw(services.settings),
            .game => tools.moreContent(model, pending, services.configuration, services.allow_mutations),
            .theme => try appearance_view.draw(services.appearance, services.configuration),
        },

        .java => if (!gates.java) java_view.drawPage(java_ui, manager, services.java_download_ui, services.java_download) else components.hint(@src(), i18n.t().home.java_locked_hint),
        .servers => if (!gates.instances) servers_view.draw(services.servers_ui, services.configuration, services.servers) else components.hint(@src(), i18n.t().home.servers_locked_hint),
        .mods => if (services.mods) |controller| {
            if (services.mods_ui) |ui| if (services.content) |backend| try mods_page.drawWithServices(model, pending, services.configuration.snapshot(), controller, ui, backend, !gates.content, services.favorites, services.content_updater);
        },
        .favorites => if (services.favorites) |store| {
            if (services.favorites_ui) |ui| favorites_view.drawPage(ui, store, services.allow_mutations);
        },
        .game_options => if (services.game_presets) |store| {
            if (services.game_options_ui) |ui| game_options_view.drawPage(ui, services.configuration.snapshot(), store, services.allow_mutations);
        },
        .worlds => try worlds_view.drawWithEnabled(services.worlds_ui, services.configuration.snapshot(), services.worlds, !gates.worlds),
        .screenshots => if (services.screenshots) |smgr| if (services.screenshots_ui) |sui| screenshots_view.drawContent(sui, services.configuration.snapshot(), smgr, services.paths, services.appearance.picker, services.allow_mutations),
        .logs => try services.logs.draw(launcher),
        .instances => if (services.instances) |manager_| {
            if (services.instances_ui) |ui| {
                if (ui.mode == .packs and services.packs != null) {
                    const packs = services.packs.?;
                    var pack_presentation = try packs.presentation(dvui.currentWindow().arena());
                    pack_presentation.java_preview = ui.java_preview;
                    pack_presentation.registered_java = manager.entries();
                    pack_presentation.favorites = services.favorites;
                    pack_presentation.favorites_batch = services.favorites_batch;
                    pack_presentation.favorites_icons = if (services.favorites_ui) |fui| if (fui.icon_cache) |*cache| cache else null else null;
                    pack_presentation.document = services.configuration.snapshot();
                    pack_presentation.game_presets = services.game_presets;
                    @import("pack_view.zig").draw(&packs.ui, pack_presentation, services.allow_mutations and !(if (services.ordinary_creation) |controller| controller.ownership().pinned else false));
                } else instances_view.drawWithEnabled(ui, services.configuration, manager_, snapshot, manager.entries(), !gates.instances);
            }
        },
    }
}

fn selectedInstanceSnapshot(launcher: *const launch.Controller, doc: *const config.Document) launch.Snapshot {
    if (doc.selected_instance) |id| {
        if (instances.findById(doc, id)) |inst| return launcher.snapshotForInstance(inst.id, inst.name);
    }
    return .{ .phase = .idle, .failure = null, .exit_code = null, .version = null, .version_id = null, .debug = false, .attempt_id = 0 };
}

fn drawActivePickerOverlay(model: *state.Model, services: Services, gates: anytype) void {
    if (model.active_picker == .none) return;
    if (model.panel != .home) {
        model.active_picker = .none;
        return;
    }
    const doc = services.configuration.snapshot();
    const selection_enabled = !gates.instances;
    var open = true;
    switch (model.active_picker) {
        .none => return,
        .account => {
            if (picker_overlays.drawAccountPicker(
                &open,
                doc.selected_account,
                services.accounts_ui,
                services.configuration,
                services.accounts,
                services.avatars,
                selection_enabled,
                true,
            )) |picked_id| {
                if (services.accounts_ui) |ui| ui.queueSelect(picked_id);
                dvui.refresh(null, @src(), null);
            }
        },
        .game => {
            switch (picker_overlays.drawGamePicker(
                &open,
                doc.selected_instance,
                doc.selected_server,
                &model.game_instances_expanded,
                &model.game_servers_expanded,
                doc,
                services.servers,
                selection_enabled,
                model.launch_error,
            )) {
                .instance => |id| if (selection_enabled) {
                    model.launch_error = null;
                    game_selection_view.selectInstance(services.configuration, services.servers, id) catch |err| {
                        model.launch_error = err;
                    };
                    syncSelectedGame(model, services.configuration.snapshot());
                    dvui.refresh(null, @src(), null);
                },
                .server => |id| if (selection_enabled) {
                    model.launch_error = null;
                    game_selection_view.selectServer(services.configuration, services.servers, id) catch |err| {
                        model.launch_error = err;
                    };
                    syncSelectedGame(model, services.configuration.snapshot());
                    dvui.refresh(null, @src(), null);
                },
                .none => {},
            }
        },
        .world => {
            switch (picker_overlays.drawWorldPicker(
                &open,
                doc.selected_world,
                quickPlayInstance(doc),
                services.worlds,
                selection_enabled,
                model.launch_error,
            )) {
                .select => |folder| if (selection_enabled) {
                    model.launch_error = null;
                    var document = services.configuration.snapshot().*;
                    document.selected_world = folder;
                    services.configuration.update(document) catch |err| {
                        model.launch_error = err;
                    };
                    dvui.refresh(null, @src(), null);
                },
                .none => {},
            }
        },
    }
    if (!open) {
        model.active_picker = .none;
        dvui.refresh(null, @src(), null);
    }
}

pub fn drawHome(process: launch.Snapshot, pending: *?state.Msg, services: Services) !void {
    const frame = dvui.box(@src(), .{}, .{ .tag = "home-layout", .expand = .both, .padding = R.all(0), .margin = R.all(0) });
    defer frame.deinit();
    drawStartFooter(process, pending, services, frame.data().contentRect(), "home-footer", "home-start");
}

pub fn drawGameSelection(model: *state.Model, process: launch.Snapshot, pending: *?state.Msg, services: Services) void {
    drawLaunchSelection(model, process, pending, services, .game);
}

pub fn drawAccountSelection(model: *state.Model, process: launch.Snapshot, pending: *?state.Msg, services: Services) void {
    drawLaunchSelection(model, process, pending, services, .account);
}

pub fn drawWorldSelection(model: *state.Model, process: launch.Snapshot, pending: *?state.Msg, services: Services) void {
    drawLaunchSelection(model, process, pending, services, .world);
}

fn drawLaunchSelection(model: *state.Model, process: launch.Snapshot, pending: *?state.Msg, services: Services, page: enum { game, account, world }) void {
    const layout_tag: []const u8 = switch (page) {
        .game => "game-selection-layout",
        .account => "account-selection-layout",
        .world => "world-selection-layout",
    };
    const footer_tag: []const u8 = switch (page) {
        .game => "game-selection-footer",
        .account => "account-selection-footer",
        .world => "world-selection-footer",
    };
    const start_tag: []const u8 = switch (page) {
        .game => "game-selection-start",
        .account => "account-selection-start",
        .world => "world-selection-start",
    };
    const body_tag: []const u8 = switch (page) {
        .game => "game-selection-body",
        .account => "account-selection-body",
        .world => "world-selection-body",
    };
    const frame = dvui.box(@src(), .{}, .{ .tag = layout_tag, .id_extra = @backingInt(page), .expand = .both, .padding = R.all(0), .margin = R.all(0) });
    defer frame.deinit();
    const bounds = frame.data().contentRect();
    drawStartFooter(process, pending, services, bounds, footer_tag, start_tag);
    const body = dvui.box(@src(), .{}, .{ .tag = body_tag, .rect = .{ .x = 0, .y = 0, .w = bounds.w, .h = @max(0, bounds.h - theme.sizing.control_height - theme.spacing.footer_gap) }, .padding = R.all(0), .margin = R.all(0) });
    defer body.deinit();
    const selection_enabled = !serviceGates(services).instances;
    switch (page) {
        .game => game_selection_view.draw(model, pending, services.configuration.snapshot(), services.servers, selection_enabled, model.launch_error),
        .account => if (services.accounts) |accounts| {
            if (services.accounts_ui) |ui| accounts_view.drawWithEnabled(ui, services.configuration, accounts, services.avatars, selection_enabled);
        } else components.emptyState(@src(), i18n.t().home.no_players),
        .world => {
            const doc = services.configuration.snapshot();
            if (quickPlayInstance(doc)) |instance| {
                switch (worlds_view.drawPicker(doc, instance, services.worlds, selection_enabled, model.launch_error)) {
                    .none => {},
                    .select => |folder| pending.* = .{ .select_world = folder },
                }
            } else components.emptyState(@src(), i18n.t().home.world_autostart_unsupported);
        },
    }
}

fn drawStartFooter(process: launch.Snapshot, pending: *?state.Msg, services: Services, bounds: R, footer_tag: []const u8, start_tag: []const u8) void {
    const font = theme.bodyFont();
    const running = process.phase == .preparing or process.phase == .running;
    const start_label = switch (process.phase) {
        .preparing => i18n.t().home.launching,
        .running => i18n.t().home.running,
        else => i18n.t().home.start,
    };
    const gates = serviceGates(services);
    // Readiness is checked for the selected instance only after a launch intent.
    const disabled = gates.instances or gates.content or services.java_download.isDeleting() or running;
    const footer_height = theme.sizing.control_height;
    const footer = dvui.box(@src(), .{}, .{ .tag = footer_tag, .rect = .{ .x = 0, .y = @max(0, bounds.h - footer_height), .w = bounds.w, .h = footer_height }, .padding = R.all(0), .margin = R.all(0) });
    defer footer.deinit();
    var start: dvui.ButtonWidget = undefined;
    const launch_width = @min(theme.sizing.home_launch_width, bounds.w);
    const geometry = theme.controlGeometry(@max(font.lineHeight(), font.textSize(start_label).h), footer_height, launch_width, theme.sizing.control_padding_x, theme.sizing.control_border);
    start.init(@src(), .{ .grayed = disabled }, theme.controlOptions(@max(font.lineHeight(), font.textSize(start_label).h)).override(.{ .tag = start_tag, .label = .{ .text = start_label }, .font = font, .rect = .{ .x = @max(0, bounds.w - launch_width), .y = 0, .w = launch_width, .h = footer_height }, .style = .highlight, .color_fill = if (disabled) .{ .color = theme.panelColor(theme.colors.surface) } else null, .min_size_content = geometry.content, .padding = geometry.padding, .margin = R.all(0), .tab_index = if (disabled) 0 else null }));
    defer start.deinit();
    if (disabled) {
        if (start.data().accesskit_node()) |node| {
            dvui.AccessKit.nodeSetDisabled(node);
            dvui.AccessKit.nodeRemoveAction(node, .focus);
            dvui.AccessKit.nodeRemoveAction(node, .click);
        }
    }
    if (!disabled) start.processEvents();
    theme.buttonBackground(&start, .{ .material = disabled });
    // Keep the disabled label legible instead of using ButtonWidget's averaged text color.
    dvui.labelNoFmt(@src(), start_label, .{ .align_x = 0.5, .align_y = 0.5 }, start.style().override(.{ .color_text = if (disabled) .{ .color = theme.colors.muted } else null, .gravity_x = 0.5, .gravity_y = 0.5, .padding = R.all(0), .margin = R.all(0) }));
    if (!disabled and start.clicked()) pending.* = .start;
}

fn configuredGameName(model: *const state.Model, document: *const config.Document) []const u8 {
    if (document.selected_instance) |id| {
        if (instances.findById(document, id)) |instance| return instance.name;
    }
    return if (model.active_game.len != 0) model.active_game.get() else i18n.t().home.choose_game;
}

fn syncSelectedGame(model: *state.Model, document: *const config.Document) void {
    const id = document.selected_instance orelse return;
    const instance = instances.findById(document, id) orelse return;
    _ = model.active_game.set(instance.name);
}

test "foreground task cancellation and acknowledgement bypass only page gates" {
    inline for (@typeInfo(instances_view.Action).@"enum".field_values) |value| {
        const action: instances_view.Action = @fromBackingInt(@intCast(value));
        try std.testing.expectEqual(action == .cancel or action == .background_task or action == .close_task, gatedTaskActionAllowed(action, true));
        try std.testing.expect(!gatedTaskActionAllowed(action, false));
    }
    try std.testing.expect(!gatedTaskActionAllowed(null, true));
}

test "queued foreign Java commands and cancellation are discarded without replay" {
    const a = std.testing.allocator;
    var ui = java_view.Ui.init(a);
    defer ui.deinit();
    var download_ui = java_download_view.Ui.init(a);
    defer download_ui.deinit();
    try ui.commands.append(a, .{ .search = try a.dupe(u8, "/java/search") });
    try ui.commands.append(a, .{ .remove = try a.dupe(u8, "/java/remove") });
    const paths = try a.alloc([]const u8, 2);
    paths[0] = try a.dupe(u8, "/java/first");
    paths[1] = try a.dupe(u8, "/java/second");
    try ui.commands.append(a, .{ .add = paths });
    try ui.commands.append(a, .{ .choose = .{ .game = try a.dupe(u8, "1.21"), .path = try a.dupe(u8, "/java/choice"), .required = 21 } });
    try ui.commands.append(a, .cancel);
    ui.search_queued = true;
    ui.acquisition_open = true;
    ui.search_started = true;
    ui.download_requested = true;
    download_ui.pending = .cancel;
    download_ui.start_admitted = true;
    download_ui.cancel_requested = true;
    try std.testing.expect(javaIntents(&ui, &download_ui));
    discardJavaIntents(&ui, &download_ui);
    discardJavaIntents(&ui, &download_ui);
    try std.testing.expect(!javaIntents(&ui, &download_ui));
    try std.testing.expect(!download_ui.start_admitted);
    try std.testing.expect(ui.acquisition_open and ui.search_started);
    const released = (@import("../application/creation_runtime.zig").Ownership{}).gates(true);
    try std.testing.expect(!released.java and ui.commands.items.len == 0 and download_ui.pending == null);
}

test "Java mutation admission is pinned for preparation and the running process" {
    try std.testing.expect(launchPinsJava(.preparing));
    try std.testing.expect(launchPinsJava(.running));
    try std.testing.expect(!launchPinsJava(.idle));
    try std.testing.expect(!launchPinsJava(.exited));
    try std.testing.expect(!launchPinsJava(.failed));
}
