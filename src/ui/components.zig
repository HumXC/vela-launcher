//! Shared DVUI UI components facade, split by responsibility under `src/ui/components/`.
pub const controls = @import("components/controls.zig");
pub const modals = @import("components/modals.zig");
pub const sidebar = @import("components/sidebar.zig");
pub const cards = @import("components/cards.zig");

// Core controls, forms, typography, and tooltips
pub const fmt = controls.fmt;
pub const tooltip_hover_delay_us = controls.tooltip_hover_delay_us;
pub const tooltip_gap_px = controls.tooltip_gap_px;
pub const tooltip = controls.tooltip;
pub const section = controls.section;
pub const text = controls.text;
pub const emptyState = controls.emptyState;
pub const FormAction = controls.FormAction;
pub const FormOptions = controls.FormOptions;
pub const formActions = controls.formActions;
pub const title = controls.title;
pub const hint = controls.hint;
pub const fieldLabel = controls.fieldLabel;
pub const ButtonOptions = controls.ButtonOptions;
pub const button = controls.button;
pub const buttonState = controls.buttonState;
pub const buttonEvents = controls.buttonEvents;
pub const textBlock = controls.textBlock;
pub const fixedIcon = controls.fixedIcon;
pub const TabOptions = controls.TabOptions;
pub const tabButton = controls.tabButton;
pub const IconOptions = controls.IconOptions;
pub const iconButton = controls.iconButton;
pub const EntryPlaceholder = controls.EntryPlaceholder;
pub const EntryOptions = controls.EntryOptions;
pub const entryOptions = controls.entryOptions;
pub const entry = controls.entry;
pub const field = controls.field;
pub const DropdownResult = controls.DropdownResult;
pub const disabledDropdown = controls.disabledDropdown;
pub const dropdownEx = controls.dropdownEx;
pub const dropdown = controls.dropdown;
pub const standaloneDropdown = controls.standaloneDropdown;
pub const CheckboxOptions = controls.CheckboxOptions;
pub const checkboxOptions = controls.checkboxOptions;
pub const checkboxStyled = controls.checkboxStyled;
pub const checkbox = controls.checkbox;
pub const ToggleOptions = controls.ToggleOptions;
pub const toggle = controls.toggle;
pub const scrollArea = controls.scrollArea;
pub const scrollAreaWithGutter = controls.scrollAreaWithGutter;
pub const scrollBody = controls.scrollBody;
pub const bentoPanel = controls.bentoPanel;
pub const FormPanelOptions = controls.FormPanelOptions;
pub const formPanel = controls.formPanel;
pub const FormRow = controls.FormRow;
pub const formRow = controls.formRow;
pub const toolbar = controls.toolbar;

// Modals and alerts
pub const ModalActions = modals.ModalActions;
pub const modalActions = modals.modalActions;
pub const modalFormActions = modals.modalFormActions;
pub const ModalSectionOptions = modals.ModalSectionOptions;
pub const modalSection = modals.modalSection;
pub const shouldAlert = modals.shouldAlert;
pub const alert = modals.alert;
pub const modal = modals.modal;
pub const modalWithClose = modals.modalWithClose;
pub const modalTitle = modals.modalTitle;
pub const modalPanel = modals.modalPanel;

// Sidebar and navigation
pub const ItemOptions = sidebar.ItemOptions;
pub const InstanceItemOptions = sidebar.InstanceItemOptions;
pub const loaderDisplayName = sidebar.loaderDisplayName;
pub const sidebarItem = sidebar.sidebarItem;
pub const setRunningLauncher = sidebar.setRunningLauncher;
pub const sidebarInstanceItem = sidebar.sidebarInstanceItem;
pub const sidebarAction = sidebar.sidebarAction;
pub const sidebarPanel = sidebar.sidebarPanel;
pub const sidebarNavigationButton = sidebar.sidebarNavigationButton;
pub const sidebarFooter = sidebar.sidebarFooter;
pub const NavigationAction = sidebar.NavigationAction;
pub const navigationFooter = sidebar.navigationFooter;

// Selection cards, disclosure panels, and management cards
pub const Signal = cards.Signal;
pub const SelectionCardOptions = cards.SelectionCardOptions;
pub const selectionCard = cards.selectionCard;
pub const SelectionCheckOptions = cards.SelectionCheckOptions;
pub const selectionCheck = cards.selectionCheck;
pub const ellipsize = cards.ellipsize;
pub const clampLines = cards.clampLines;
pub const CatalogCardOptions = cards.CatalogCardOptions;
pub const catalogCard = cards.catalogCard;
pub const disclosurePanel = cards.disclosurePanel;
pub const managementCard = cards.managementCard;
