//! Full-screen modal overlay pickers for selecting accounts, games/servers, and worlds.
//! Shared between Home page-scoped launch tiles, Quick Launch tile editors, and sidebar shortcuts.
const std = @import("std");
const dvui = @import("dvui");
const config = @import("../core/config.zig");
const accounts_manager = @import("../application/accounts_manager.zig");
const avatar_manager = @import("avatar_manager.zig");
const server_manager = @import("../application/server_manager.zig");
const worlds_manager = @import("../application/worlds_manager.zig");
const accounts_view = @import("accounts_view.zig");
const game_selection_view = @import("game_selection_view.zig");
const worlds_view = @import("worlds_view.zig");
const components = @import("components.zig");
const i18n = @import("i18n.zig");

pub const GamePick = game_selection_view.Pick;
pub const WorldPick = worlds_view.PickerAction;

pub fn drawAccountPicker(
    open: *bool,
    selected_account_id: ?[]const u8,
    ui: ?*accounts_view.Ui,
    store: *config.Store,
    manager: ?*accounts_manager.Manager,
    avatars: ?*avatar_manager.Manager,
    enabled: bool,
    allow_manage: bool,
) ?[]const u8 {
    if (!open.*) return null;
    const allow_dismiss = if (ui) |u| !accounts_view.hasOpenDialog(u) else true;
    const modal = components.fullscreenModal(@src(), i18n.t().accounts.title, open, .{
        .id_extra = 101,
        .tag = "account-picker-overlay",
        .allow_dismiss = allow_dismiss,
    });
    defer modal.deinit();

    if (ui) |u| {
        if (manager) |mgr| {
            if (accounts_view.drawPickerBody(u, store, mgr, avatars, selected_account_id, enabled, allow_manage)) |picked_id| {
                open.* = false;
                return picked_id;
            }
            return null;
        }
    }
    components.emptyState(@src(), i18n.t().home.no_players);
    return null;
}

pub fn drawGamePicker(
    open: *bool,
    selected_instance_id: ?[]const u8,
    selected_server_id: ?[]const u8,
    instances_expanded: *bool,
    servers_expanded: *bool,
    document: *const config.Document,
    manager: *server_manager.Manager,
    enabled: bool,
    failure: ?anyerror,
) GamePick {
    if (!open.*) return .none;
    const modal = components.fullscreenModal(@src(), i18n.t().game_selection.title, open, .{
        .id_extra = 102,
        .tag = "game-picker-overlay",
    });
    defer modal.deinit();

    const pick = game_selection_view.drawPickerBody(
        selected_instance_id,
        selected_server_id,
        instances_expanded,
        servers_expanded,
        document,
        manager,
        enabled,
        failure,
    );
    if (pick != .none) open.* = false;
    return pick;
}

pub fn drawWorldPicker(
    open: *bool,
    selected_world: ?[]const u8,
    instance: ?config.Instance,
    manager: *worlds_manager.Manager,
    enabled: bool,
    failure: ?anyerror,
) WorldPick {
    if (!open.*) return .none;
    const modal = components.fullscreenModal(@src(), i18n.t().worlds.choose_world, open, .{
        .id_extra = 103,
        .tag = "world-picker-overlay",
    });
    defer modal.deinit();

    if (instance) |inst| {
        const pick = worlds_view.drawPickerBody(selected_world, inst, manager, enabled, failure);
        if (pick != .none) open.* = false;
        return pick;
    }
    components.emptyState(@src(), i18n.t().home.world_autostart_unsupported);
    return .none;
}
