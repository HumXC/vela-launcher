//! Thin facade for the instances management UI; implementation lives under `src/ui/instances/`.
const dvui = @import("dvui");
const config = @import("../core/config.zig");
const theme = @import("theme.zig");
const components = @import("components.zig");
const i18n = @import("i18n.zig");
const manager_module = @import("../application/instances_manager.zig");
const library = @import("../application/game_library.zig");
const java_module = @import("../application/java_manager.zig");
pub const state = @import("instances/state.zig");
pub const wizard_view = @import("instances/wizard_view.zig");
pub const options_view = @import("instances/options_view.zig");
pub const task_popup = @import("instances/task_popup.zig");
pub const sidebar = @import("instances/sidebar.zig");
const R = dvui.Rect;

pub const metrics = state.metrics;
pub const Mode = state.Mode;
pub const CreateStep = state.CreateStep;
pub const VersionFilter = state.VersionFilter;
pub const Action = state.Action;
pub const Draft = state.Draft;
pub const NavigationState = state.NavigationState;
pub const FocusRestore = state.FocusRestore;
pub const NameFocus = state.NameFocus;
pub const WizardState = state.WizardState;
pub const Ui = state.Ui;
pub const parseMemory = state.parseMemory;
pub const validateName = state.validateName;
pub const finishWithManager = state.finishWithManager;
pub const finish = state.finish;
pub const finishWithPreflight = state.finishWithPreflight;
pub const advanceCreateStep = state.advanceCreateStep;
pub const previousCreateStep = state.previousCreateStep;
pub const loaderTitle = state.loaderTitle;
pub const defaultName = state.defaultName;
pub const refreshGeneratedName = state.refreshGeneratedName;
pub const chooseBase = state.chooseBase;
pub const chooseLoader = state.chooseLoader;
pub const supportedMinecraft = state.supportedMinecraft;
pub const syncTaskSnapshot = state.syncTaskSnapshot;
pub const drawModal = task_popup.drawModal;
pub const sidebarPanel = sidebar.sidebarPanel;
pub const sidebarHeading = sidebar.sidebarHeading;
pub const sidebarFooter = sidebar.sidebarFooter;
pub const drawSidebar = sidebar.drawSidebar;

pub fn draw(ui: *Ui, store: *config.Store, manager: *manager_module.Manager, catalogue: library.Snapshot, registered_java: []const java_module.Runtime) void {
    drawWithEnabled(ui, store, manager, catalogue, registered_java, true);
}

pub fn drawWithEnabled(ui: *Ui, store: *config.Store, manager: *manager_module.Manager, catalogue: library.Snapshot, registered_java: []const java_module.Runtime, enabled: bool) void {
    if (!ui.creation_presented) syncTaskSnapshot(ui, manager.snapshot());
    state.syncSelected(ui, store) catch |err| {
        ui.failure = err;
    };
    const doc = store.snapshot();
    const snapshot = manager.snapshot();
    const busy = !enabled or manager.isBusy() or snapshot.phase == .awaiting_publication;
    ui.delete_confirmation_locked = manager.isBusy() or snapshot.phase == .awaiting_publication;
    const selected = state.selectedInstance(doc);
    if (selected == null and ui.mode == .none and doc.instances.len == 0) {
        const container = dvui.box(@src(), .{}, .{
            .expand = .both,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer container.deinit();
        const card = components.bentoPanel(@src(), .{
            .tag = "instances-empty-card",
            .expand = .none,
            .gravity_x = 0.5,
            .gravity_y = 0.5,
            .min_size_content = .{ .w = 320 },
            .max_size_content = .width(420),
            .margin = R.all(0),
        });
        defer card.deinit();
        components.title(@src(), i18n.t().instances.empty_title);
        _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.row_gap) });
        components.text(@src(), i18n.t().instances.empty_desc, theme.colors.muted);
        _ = dvui.spacer(@src(), .{ .min_size_content = .height(theme.spacing.section_gap) });
        const actions = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .none,
            .gravity_x = 1,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
        defer actions.deinit();
        if (components.button(@src(), i18n.t().instances.get_modpacks, .{ .enabled = !busy, .tag = "instances-empty-packs" })) ui.queue(.packs, null);
        if (components.button(@src(), i18n.t().instances.new_instance, .{ .primary = true, .enabled = !busy, .placement = .footer, .tag = "instances-empty-create" })) ui.queue(.create, null);
        return;
    }
    if (ui.mode != .create) {
        const header = dvui.box(@src(), .{}, .{ .expand = .horizontal, .padding = R.all(0), .margin = .{ .h = theme.spacing.page_title_gap }, .background = false });
        defer header.deinit();
        components.textBlock(@src(), if (ui.draft.installed) state.text(&ui.draft.original_name) else if (selected) |instance| instance.name else i18n.t().instances.default_title, .{ .tag = "instance-settings-title", .role = .label, .tab_index = 0, .font = theme.titleFont() });
    }
    // Reserve the fixed footer before the settings body consumes the remaining height.
    if (state.settingsMode(ui.mode)) {
        options_view.drawSettingsFooter(ui, ui.mode != .delete_confirm and !busy and !ui.submitted and !ui.navigation.isActive() and ui.pending == null);
        if (ui.mode == .options) options_view.alertFormFailure(ui);
    }
    // This scroll area stays within the right pane.
    const reveal_settings_failure = ui.mode == .options and ui.settings_failure_scroll_pending and ui.failure != null;
    const scroll = if (ui.mode != .create) components.scrollArea(@src(), .{ .horizontal = .none, .frame_viewport = if (reveal_settings_failure) dvui.Point{} else null }, .{ .tag = "instance-settings-body", .expand = .both, .background = false, .padding = R.all(0), .margin = R.all(0), .border = R.all(0) }) else null;
    defer if (scroll) |area| area.deinit();
    if (reveal_settings_failure) if (scroll) |area| {
        area.si.scrollToOffset(.vertical, 0);
        area.si.velocity.y = 0;
    };
    if (ui.mode == .options) ui.settings_failure_scroll_pending = false;
    // The wizard consumes its allocated page width; child content stays constrained to it.
    const column = dvui.box(@src(), .{}, .{
        .tag = if (ui.mode == .create) "instance-wizard-column" else null,
        .expand = if (ui.mode == .create) .both else .horizontal,
        .max_size_content = .width(0),
        .gravity_x = 0,
        .padding = R.all(0),
    });
    defer column.deinit();
    if (ui.mode == .create) {
        wizard_view.drawAcquisition(ui, doc, manager, catalogue, registered_java, enabled);
    } else if (ui.mode != .none) options_view.drawEditor(ui, manager, registered_java, enabled);
    if (selected == null and ui.mode == .none) {
        components.emptyState(@src(), i18n.t().instances.select_from_left);
    }
}

test {
    _ = state;
    _ = wizard_view;
    _ = options_view;
    _ = task_popup;
    _ = sidebar;
}
