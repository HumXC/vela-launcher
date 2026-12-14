const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const config = @import("../core/config.zig");

pub const Language = config.Language;
pub const ResolvedLanguage = enum { zh_cn, en_us };

pub const Common = struct {
    cancel: []const u8,
    save: []const u8,
    confirm: []const u8,
    close: []const u8,
    back: []const u8,
    home: []const u8,
    more: []const u8,
    empty_feature: []const u8,
    restore: []const u8,
    loading: []const u8,
    unavailable: []const u8,
    delete: []const u8,
    copied: []const u8,
    dismiss_notice: []const u8,
    notice_status: []const u8,
    view_details: []const u8,
    favorite: []const u8,
    unfavorite: []const u8,
    selected: []const u8,
    vanilla: []const u8,
    running: []const u8,
    running_suffix: []const u8,
    signal_unknown: []const u8,
    signal_good: []const u8,
    signal_fair: []const u8,
    signal_poor: []const u8,
    offline: []const u8,
    player_avatar: []const u8,
    resize_sidebar: []const u8,
    current_type: []const u8,
};

pub const Nav = struct {
    home: []const u8,
    more: []const u8,
    game: []const u8,
    settings: []const u8,
    theme: []const u8,
    instances: []const u8,
    resources: []const u8,
    worlds: []const u8,
    java: []const u8,
    servers: []const u8,
    favorites: []const u8,
    game_options: []const u8,
    game_logs: []const u8,
    worlds_short: []const u8,
    back_home: []const u8,
    back_more: []const u8,
    back_players: []const u8,
    back_versions: []const u8,
    back_world_picker: []const u8,
    back_instances: []const u8,
    back_java: []const u8,
    back_servers: []const u8,
    back_logs: []const u8,
    back_worlds: []const u8,
    back_mods: []const u8,
    back_favorites: []const u8,
    back_game_options: []const u8,
};

pub const Home = struct {
    choose_player: []const u8,
    choose_version: []const u8,
    game_version: []const u8,
    no_players: []const u8,
    start: []const u8,
    start_game: []const u8,
    player_list: []const u8,
    version_list: []const u8,
    current: []const u8,
    ready: []const u8,
    choose_game: []const u8,
    launching: []const u8,
    running: []const u8,
    offline_account: []const u8,
    resume_task_failed: []const u8,
    launch_failed_title: []const u8,
    launch_err_no_instance: []const u8,
    launch_err_no_account: []const u8,
    launch_err_login_required: []const u8,
    launch_err_java_delete_busy: []const u8,
    launch_err_install_in_progress: []const u8,
    launch_err_instance_running: []const u8,
    launch_err_busy: []const u8,
    launch_err_server_mismatch: []const u8,
    launch_err_fmt: []const u8,
    launch_err_fallback: []const u8,
    java_locked_hint: []const u8,
    servers_locked_hint: []const u8,
    world_autostart_unsupported: []const u8,
    pin_to_home: []const u8,
    remove_from_home: []const u8,
    add_tile: []const u8,
    tile_select_account: []const u8,
    tile_select_game: []const u8,
    tile_launch_game: []const u8,
    tile_quick_launch: []const u8,
    tile_notifications: []const u8,
    notifications_empty: []const u8,
    notifications_count: []const u8,
    notifications_clear_all: []const u8,
    tile_news: []const u8,
    tile_news_carousel: []const u8,
    tile_update: []const u8,
    update_checking: []const u8,
    update_up_to_date: []const u8,
    update_available: []const u8,
    update_failed: []const u8,
    update_channel_stable: []const u8,
    update_channel_dev: []const u8,
    update_switch_channel: []const u8,
    update_refresh: []const u8,
    update_open_list: []const u8,
    update_notify_available: []const u8,
    update_view_title: []const u8,
    update_current_version: []const u8,
    update_empty: []const u8,
    update_install: []const u8,
    update_cancel_install: []const u8,
    update_downloading: []const u8,
    update_verifying: []const u8,
    update_extracting: []const u8,
    update_replacing: []const u8,
    update_restart_required: []const u8,
    update_read_only_hint: []const u8,
    update_install_failed: []const u8,
    update_loading_notes: []const u8,
    update_notes_empty: []const u8,
    update_notes_failed: []const u8,
    update_latest_badge: []const u8,
    update_current_badge: []const u8,
    news_feed_official: []const u8,
    news_feed_patch_notes: []const u8,
    news_feed_zh_wiki: []const u8,
    news_channels_settings: []const u8,
    news_channels_hint: []const u8,
    news_carousel_settings: []const u8,
    news_carousel_channels_hint: []const u8,
    news_carousel_count: []const u8,
    news_carousel_autoplay: []const u8,
    news_carousel_interval: []const u8,
    news_carousel_prev: []const u8,
    news_carousel_next: []const u8,
    news_badge_official: []const u8,
    news_badge_patch_notes: []const u8,
    news_badge_zh_wiki: []const u8,
    news_refresh: []const u8,
    news_loading: []const u8,
    news_empty: []const u8,
    news_failed: []const u8,
    news_open_article: []const u8,
    news_read_article: []const u8,
    news_expand: []const u8,
    news_loading_article: []const u8,
    other_group: []const u8,
    set_as_home_page: []const u8,
    new_page: []const u8,
    new_page_left: []const u8,
    new_page_right: []const u8,
    move_prev_page: []const u8,
    move_next_page: []const u8,
    edit_quick_launch: []const u8,
    ql_editor_title: []const u8,
    ql_label: []const u8,
    ql_label_placeholder: []const u8,
    ql_account: []const u8,
    ql_game: []const u8,
    ql_world: []const u8,
    ql_icon_source: []const u8,
    ql_icon_default: []const u8,
    ql_icon_server: []const u8,
    ql_icon_instance: []const u8,
    ql_icon_world: []const u8,
    ql_icon_none: []const u8,
    ql_icon_style: []const u8,
    ql_style_rounded: []const u8,
    ql_style_backdrop_left: []const u8,
    ql_style_backdrop_right: []const u8,
    ql_style_backdrop_fill: []const u8,
    ql_text_align: []const u8,
    ql_align_left: []const u8,
    ql_align_right: []const u8,
    ql_unconfigured: []const u8,
    prev_page: []const u8,
    next_page: []const u8,
};

pub const Settings = struct {
    title: []const u8,
    language: []const u8,
    language_system: []const u8,
    language_zh_cn: []const u8,
    language_en_us: []const u8,
    default_memory: []const u8,
    download_connections: []const u8,
    download_mirror: []const u8,
    download_mirror_official: []const u8,
    download_mirror_bmclapi: []const u8,
    download_mirror_bmclapi_hint: []const u8,
    content_mirror: []const u8,
    content_mirror_official: []const u8,
    content_mirror_mcim: []const u8,
    content_mirror_mcim_hint: []const u8,
    github_mirror: []const u8,
    github_mirror_official: []const u8,
    github_mirror_custom: []const u8,
    github_mirror_custom_placeholder: []const u8,
    github_mirror_hint: []const u8,
    auto_check_update: []const u8,
    update_channel: []const u8,
    update_channel_stable: []const u8,
    update_channel_dev: []const u8,
    disable_update_install: []const u8,
    disable_update_install_hint: []const u8,
    after_launch: []const u8,
    hide_launcher: []const u8,
    keep_open: []const u8,
    after_exit: []const u8,
    restore_launcher: []const u8,
    exit_launcher: []const u8,
    microsoft_client_id: []const u8,
    curseforge_terms: []const u8,
    curseforge_api_key: []const u8,
    save_key: []const u8,
    configured: []const u8,
    remove_api_key: []const u8,
    recover_credentials: []const u8,
    key_invalid_chars: []const u8,
    key_too_long: []const u8,
    confirm_remove_key_prompt: []const u8,
    confirm_remove_key: []const u8,
    cancel_remove: []const u8,
    cleanup_pending: []const u8,
    recovery_required: []const u8,
    publication_pending: []const u8,
    credentials_busy: []const u8,
    credentials_failed_title: []const u8,
    curseforge_unavailable_title: []const u8,
    save_failed_title: []const u8,
    invalid_memory: []const u8,
    invalid_connections: []const u8,
    invalid_client_id: []const u8,
    home_title: []const u8,
    home_grid_cols: []const u8,
    home_grid_rows: []const u8,
    invalid_home_grid_cols: []const u8,
    invalid_home_grid_rows: []const u8,
    home_cell_mode: []const u8,
    home_cell_square: []const u8,
    home_cell_stretch: []const u8,
    home_tile_gap: []const u8,
    home_outer_margin: []const u8,
    home_spacing_compact: []const u8,
    home_spacing_normal: []const u8,
    home_spacing_relaxed: []const u8,
    home_pagination: []const u8,
    home_pagination_always: []const u8,
    home_pagination_multi: []const u8,
    home_pagination_hidden: []const u8,
    home_lock_layout: []const u8,
    home_wheel_paging: []const u8,
    home_wheel_invert: []const u8,
    save_failed: []const u8,
    err_invalid_key: []const u8,
    err_credentials_unavailable: []const u8,
    err_confirmation_required: []const u8,
    err_no_recovery_required: []const u8,
    err_recovery_required: []const u8,
    reset_field: []const u8,
};

pub const Tasks = struct {
    title: []const u8,
    idle: []const u8,
    active_count: []const u8,
    tab_active: []const u8,
    tab_failed: []const u8,
    collapse_drawer: []const u8,
    expand_drawer: []const u8,
    clear_finished: []const u8,
    empty: []const u8,
    section_active: []const u8,
    section_finished: []const u8,
    state_queued: []const u8,
    state_running: []const u8,
    state_paused: []const u8,
    state_canceling: []const u8,
    state_canceled: []const u8,
    state_succeeded: []const u8,
    state_failed: []const u8,
    stage_queued: []const u8,
    stage_metadata: []const u8,
    stage_downloading: []const u8,
    stage_verifying: []const u8,
    stage_extracting: []const u8,
    stage_installing: []const u8,
    stage_scanning: []const u8,
    stage_backing_up: []const u8,
    stage_restoring: []const u8,
    stage_copying: []const u8,
    stage_launching: []const u8,
    stage_playing: []const u8,
    stage_finalizing: []const u8,
    cancel_task: []const u8,
    abandon_task: []const u8,
    view_logs: []const u8,
    resume_task: []const u8,
    pause_task: []const u8,
    dismiss_record: []const u8,
    dismiss_notice: []const u8,
    open_instance: []const u8,
    stop_game: []const u8,
    paused_hint: []const u8,
    failed_reason: []const u8,
    unknown_error: []const u8,
    section_heading: []const u8,
    no_tasks: []const u8,
    title_install_content_fmt: []const u8,
    title_import_pack: []const u8,
    title_recover_content_fmt: []const u8,
    title_launch_game_fmt: []const u8,
    title_launch_game: []const u8,
    title_create_instance_fmt: []const u8,
    title_delete_instance_fmt: []const u8,
    title_download_java_fmt: []const u8,
    title_backup_world: []const u8,
    title_copy_world: []const u8,
    title_rename_world_display: []const u8,
    title_rename_world_folder: []const u8,
    title_restore_world: []const u8,
    title_delete_world: []const u8,
};

pub const Errors = struct {
    cancelled: []const u8,
    out_of_memory: []const u8,
    busy: []const u8,
    file_picker_unavailable: []const u8,
    provider_disabled: []const u8,
    timed_out: []const u8,
    network_interrupted: []const u8,
    name_resolution_failed: []const u8,
    http_status: []const u8,
    access_denied: []const u8,
    no_space_left: []const u8,
    size_mismatch: []const u8,
    hash_mismatch: []const u8,
    invalid_instance_name: []const u8,
    instance_already_exists: []const u8,
    recovery_required: []const u8,
    protected_path: []const u8,
    operation_failed: []const u8,
};

pub const App = struct {
    quitting_title: []const u8,
    quitting_picker_hint: []const u8,
    first_run_initializing: []const u8,
    first_run_system_proxy: []const u8,
    first_run_mirrors_with_github: []const u8,
    first_run_mirrors_only: []const u8,
    first_run_completed: []const u8,
    first_run_failed: []const u8,
};

pub const GameSelection = struct {
    title: []const u8,
    select_failed: []const u8,
    instances_section: []const u8,
    no_instances: []const u8,
    servers_section: []const u8,
    no_servers: []const u8,
    locked_hint: []const u8,
};

pub const Shutdown = struct {
    title: []const u8,
    keep_open: []const u8,
    pause_and_quit: []const u8,
    cancel_ops_and_quit: []const u8,
    cancel_install_and_quit: []const u8,
    single_prompt: []const u8,
    multi_prompt: []const u8,
    idle_prompt: []const u8,
    hint_can_pause: []const u8,
    hint_cannot_pause: []const u8,
    op_instance_install: []const u8,
    op_java_install: []const u8,
    op_pack_install: []const u8,
    op_pack_update: []const u8,
    op_mod_install: []const u8,
    op_resourcepack_install: []const u8,
    op_shader_install: []const u8,
    op_save_backup: []const u8,
    op_save_copy: []const u8,
    op_save_restore: []const u8,
};

pub const Proxy = struct {
    title: []const u8,
    mode_direct: []const u8,
    mode_system: []const u8,
    mode_manual: []const u8,
    protocol: []const u8,
    host: []const u8,
    port: []const u8,
    username: []const u8,
    password: []const u8,
    password_entry: []const u8,
    password_invalid: []const u8,
    bypass: []const u8,
    remove_password: []const u8,
    update_password: []const u8,
    retry_save: []const u8,
    test_connection: []const u8,
    redetect: []const u8,
    cancel_op: []const u8,
    recovery_hint: []const u8,
    recover_btn: []const u8,
    test_proxied: []const u8,
    test_direct: []const u8,
    draft_stale: []const u8,
    err_port: []const u8,
    err_address: []const u8,
    err_username: []const u8,
    err_auth_incomplete: []const u8,
    err_creds_need_update: []const u8,
    err_password: []const u8,
    err_busy: []const u8,
    err_recovery_required: []const u8,
    err_unavailable: []const u8,
    err_denied: []const u8,
    err_not_found: []const u8,
    err_generic: []const u8,
    phase_testing: []const u8,
    phase_detecting: []const u8,
    phase_cleaning: []const u8,
    phase_connected: []const u8,
    phase_detected: []const u8,
    phase_no_system_proxy: []const u8,
    phase_cancelled: []const u8,
    phase_recovery_committed: []const u8,
    phase_recovery_unconfirmed: []const u8,
    phase_failed_detection: []const u8,
    phase_failed_connection: []const u8,
    phase_failed_credentials: []const u8,
    phase_failed_settings: []const u8,
    source_none: []const u8,
    source_env: []const u8,
    source_windows: []const u8,
    source_macos: []const u8,
    source_gnome: []const u8,
    source_kde: []const u8,
    source_manual: []const u8,
    source_explicit: []const u8,
};

pub const Appearance = struct {
    title: []const u8,
    live_preview_hint: []const u8,
    failed_title: []const u8,
    restore_defaults: []const u8,
    save_theme: []const u8,
    color_scheme: []const u8,
    source_preset: []const u8,
    source_background: []const u8,
    extracted_seed: []const u8,
    seed_fallback: []const u8,
    extracting_seed: []const u8,
    choose_bg_first: []const u8,
    current_seed: []const u8,
    following_solid_bg: []const u8,
    tone: []const u8,
    tone_dark: []const u8,
    tone_light: []const u8,
    dynamic_style: []const u8,
    preset_moss: []const u8,
    preset_mist: []const u8,
    preset_graphite: []const u8,
    preset_sunset: []const u8,
    preset_violet: []const u8,
    preset_frost: []const u8,
    style_tonal_spot: []const u8,
    style_vibrant: []const u8,
    style_expressive: []const u8,
    style_fidelity: []const u8,
    style_content: []const u8,
    style_neutral: []const u8,
    style_monochrome: []const u8,
    style_rainbow: []const u8,
    style_fruit_salad: []const u8,
    background: []const u8,
    bg_solid: []const u8,
    bg_image: []const u8,
    bg_color_hex: []const u8,
    bg_color_invalid: []const u8,
    bg_image_label: []const u8,
    bg_image_thumb: []const u8,
    bg_image_error_title: []const u8,
    bg_image_processing: []const u8,
    choose_image: []const u8,
    replace_image: []const u8,
    remove_image: []const u8,
    retry_image: []const u8,
    bg_image_limits: []const u8,
    image_layout: []const u8,
    layout_fill: []const u8,
    layout_fit: []const u8,
    layout_stretch: []const u8,
    bg_blur: []const u8,
    blur_off: []const u8,
    blur_light: []const u8,
    blur_medium: []const u8,
    blur_strong: []const u8,
    bg_dimming: []const u8,
    ui_details: []const u8,
    corner_radius: []const u8,
    radius_square: []const u8,
    radius_small: []const u8,
    radius_default: []const u8,
    radius_large: []const u8,
    panel_opacity: []const u8,
    panel_blur: []const u8,
    panel_blur_hint: []const u8,
    err_too_large: []const u8,
    err_invalid_image: []const u8,
    err_not_found: []const u8,
    err_access_denied: []const u8,
    err_no_space: []const u8,
    err_shutdown: []const u8,
    err_generic: []const u8,
    picker_title: []const u8,
    unsaved_title: []const u8,
    unsaved_body: []const u8,
    save_and_leave: []const u8,
    discard_changes: []const u8,
};

pub const Accounts = struct {
    title: []const u8,
    edit_account: []const u8,
    add_account: []const u8,
    op_failed_title: []const u8,
    cancel_op: []const u8,
    empty: []const u8,
    kind_offline: []const u8,
    kind_microsoft: []const u8,
    cleanup_pending: []const u8,
    retry_cleanup: []const u8,
    save_incomplete: []const u8,
    retry_save: []const u8,
    modal_add: []const u8,
    modal_edit_ms: []const u8,
    modal_edit_offline: []const u8,
    sign_out: []const u8,
    offline_login: []const u8,
    microsoft_login: []const u8,
    username_or_email: []const u8,
    username: []const u8,
    refresh_login: []const u8,
    selection_changed_hint: []const u8,
    account_missing_hint: []const u8,
    confirm_sign_out_title: []const u8,
    confirm_delete_title: []const u8,
    confirm_sign_out_prompt: []const u8,
    confirm_delete_prompt: []const u8,
    confirm_sign_out_desc: []const u8,
    confirm_delete_desc: []const u8,
    account_missing: []const u8,
    device_wait_title: []const u8,
    device_code_title: []const u8,
    device_instructions: []const u8,
    device_countdown: []const u8,
    copy_code: []const u8,
    reopen_verification: []const u8,
    open_verification: []const u8,
    retry_save_account: []const u8,
    login_failed_title: []const u8,
    retry_login: []const u8,
    phase_idle: []const u8,
    phase_starting: []const u8,
    phase_device_pending: []const u8,
    phase_slow_down: []const u8,
    phase_refreshing: []const u8,
    phase_authenticated: []const u8,
    phase_signing_out: []const u8,
    phase_cleanup: []const u8,
    phase_cancelled: []const u8,
    phase_expired: []const u8,
    phase_failed: []const u8,
    err_selection_changed: []const u8,
    err_editor_required: []const u8,
    err_busy: []const u8,
    err_invalid_name: []const u8,
    err_duplicate_uuid: []const u8,
    err_not_found: []const u8,
    err_unconfigured: []const u8,
    err_open_verification: []const u8,
    err_relogin_required: []const u8,
    err_cred_store_unavailable: []const u8,
};

pub const Java = struct {
    acquire_java: []const u8,
    registered_section: []const u8,
    empty: []const u8,
    hidden_group: []const u8,
    tab_download: []const u8,
    tab_local: []const u8,
    open_folder: []const u8,
    unhide: []const u8,
    hide: []const u8,
    remove: []const u8,
    op_failed_title: []const u8,
    busy_hint: []const u8,
    deleting_hint: []const u8,
    cancel_delete: []const u8,
    delete_incomplete_title: []const u8,
    delete_files_gone_save_failed: []const u8,
    removed_hint: []const u8,
    delete_canceled_hint: []const u8,
    vendor: []const u8,
    version: []const u8,
    path: []const u8,
    missing_path_warning: []const u8,
    hidden_status: []const u8,
    add_selected_compact: []const u8,
    add_selected: []const u8,
    cancel_search: []const u8,
    search_compact: []const u8,
    search_local: []const u8,
    delete_modal_title: []const u8,
    remove_entry_only: []const u8,
    delete_files: []const u8,
    delete_modal_warning: []const u8,
    search_path: []const u8,
    search_path_placeholder: []const u8,
    browse_folder: []const u8,
    searching: []const u8,
    search_failed_title: []const u8,
    no_results: []const u8,
    registered_badge: []const u8,
    add_failed_title: []const u8,
    picker_title: []const u8,
    stage_queued: []const u8,
    stage_metadata: []const u8,
    stage_downloading: []const u8,
    stage_verifying: []const u8,
    stage_extracting: []const u8,
    stage_installing: []const u8,
    stage_scanning: []const u8,
    stage_finalizing: []const u8,
    stage_backing_up: []const u8,
    stage_restoring: []const u8,
    stage_copying: []const u8,
    stage_launching: []const u8,
    stage_playing: []const u8,
    progress_received_of: []const u8,
    progress_received_unknown: []const u8,
    progress_count_of: []const u8,
    progress_count_unknown: []const u8,
    speed_fmt: []const u8,
    canceling: []const u8,
    complete_no_runtime: []const u8,
    download_canceled: []const u8,
    download_failed_retry: []const u8,
    runtime_version_fmt: []const u8,
    installed_unusable: []const u8,
    installed_unverified: []const u8,
    installed_registered: []const u8,
    installed_unregistered: []const u8,
    kept_directory: []const u8,
    java_path: []const u8,
    probe_failed_fmt: []const u8,
    registration_failed_fmt: []const u8,
    download_for_platform: []const u8,
    platform_unsupported: []const u8,
    platform_unsupported_fmt: []const u8,
    cancel_download: []const u8,
    download_java: []const u8,
    create_instance: []const u8,
    install_and_create: []const u8,
    download_install_recommended: []const u8,
    download_install: []const u8,
    auto_select_installed: []const u8,
    do_not_install: []const u8,
    auto_select: []const u8,
    runtime_label: []const u8,
    preview_failed_hint: []const u8,
    preview_loading_hint: []const u8,
    err_path_missing: []const u8,
    err_invalid_search_path: []const u8,
    err_path_too_long: []const u8,
    err_search_limit: []const u8,
    err_search_timeout: []const u8,
    err_not_found: []const u8,
    err_not_registered: []const u8,
    err_not_hidden: []const u8,
    err_hidden: []const u8,
    err_not_in_results: []const u8,
    err_too_many: []const u8,
    err_too_many_registered: []const u8,
    err_delete_unavailable: []const u8,
    err_unsafe_path: []const u8,
    err_unsupported_release: []const u8,
    err_invalid_runtime: []const u8,
    err_arch_mismatch: []const u8,
};

pub const Servers = struct {
    instance_only: []const u8,
    launch_target: []const u8,
    current_unavailable: []const u8,
    unbound_instance: []const u8,
    add_server: []const u8,
    edit_server: []const u8,
    done: []const u8,
    cancel_query: []const u8,
    refresh_status: []const u8,
    op_failed_title: []const u8,
    retry_save: []const u8,
    field_name: []const u8,
    field_address: []const u8,
    field_port: []const u8,
    field_bound_instance: []const u8,
    show_icon: []const u8,
    empty_sidebar: []const u8,
    empty_title: []const u8,
    empty_desc: []const u8,
    select_from_left: []const u8,
    unbound_modal_title: []const u8,
    go_to_edit: []const u8,
    unbound_modal_body: []const u8,
    cannot_open_editor: []const u8,
    delete_modal_title: []const u8,
    confirm_delete: []const u8,
    delete_prompt_fmt: []const u8,
    status_not_queried: []const u8,
    status_querying: []const u8,
    status_canceled: []const u8,
    status_offline: []const u8,
    status_online_latency: []const u8,
    status_players_unknown_latency: []const u8,
    status_online_count_unknown_latency: []const u8,
    status_online_unknown_latency: []const u8,
    err_invalid_name: []const u8,
    err_invalid_port: []const u8,
    err_invalid_address: []const u8,
    err_not_found: []const u8,
    err_instance_not_found: []const u8,
};

pub const Logs = struct {
    title: []const u8,
    sessions_section: []const u8,
    quick_filters: []const u8,
    preset_all: []const u8,
    preset_warn_error: []const u8,
    preset_error_only: []const u8,
    display_section: []const u8,
    auto_follow: []const u8,
    empty_no_output: []const u8,
    empty_filtered: []const u8,
    locate_errors_fmt: []const u8,
    jump_next_error_tip: []const u8,
    following: []const u8,
    scroll_paused: []const u8,
    subtitle_exit_ver_fmt: []const u8,
    subtitle_exit_fmt: []const u8,
    severity_section: []const u8,
    sev_trace: []const u8,
    sev_debug: []const u8,
    sev_info: []const u8,
    sev_warn: []const u8,
    sev_error: []const u8,
    sev_fatal: []const u8,
    stream_section: []const u8,
    stream_stdout: []const u8,
    stream_stderr: []const u8,
    clear_search: []const u8,
    prev_match: []const u8,
    next_match: []const u8,
    search_label: []const u8,
    search_placeholder: []const u8,
    search_found: []const u8,
    search_no_match: []const u8,
    search_boundary: []const u8,
    following_latest: []const u8,
    jump_latest: []const u8,
    copy_selected: []const u8,
    copy_filtered: []const u8,
    copy_all: []const u8,
    clear_logs: []const u8,
    stop_game: []const u8,
    log_line_role: []const u8,
    truncated_fmt: []const u8,
    log_actions_role: []const u8,
    ctx_copy_line: []const u8,
    ctx_next_error: []const u8,
    ctx_follow: []const u8,
    error_marker_fmt: []const u8,
    toast_line_truncated: []const u8,
    toast_line_copied: []const u8,
    toast_logs_truncated: []const u8,
    toast_logs_copied: []const u8,
    footer_filtered_fmt: []const u8,
    footer_total_fmt: []const u8,
    footer_dropped_fmt: []const u8,
    footer_copied_fmt: []const u8,
    footer_limited_fmt: []const u8,
    err_disk_write: []const u8,
    err_capture: []const u8,
    err_view: []const u8,
    err_launch: []const u8,
    err_detail_fmt: []const u8,
    phase_idle: []const u8,
    phase_preparing: []const u8,
    phase_running: []const u8,
    phase_exited: []const u8,
    phase_failed: []const u8,
};

pub const Instances = struct {
    sidebar_title: []const u8,
    new_instance: []const u8,
    get_modpacks: []const u8,
    empty_sidebar: []const u8,
    empty_title: []const u8,
    empty_desc: []const u8,
    default_title: []const u8,
    select_from_left: []const u8,
    auto_select: []const u8,
    keep_existing_java: []const u8,
    java_saved_missing_hint: []const u8,
    java_selected_missing_hint: []const u8,
    no_registered_java_hint: []const u8,
    disable_forge_early_window: []const u8,
    disable_forge_early_window_desc: []const u8,
    debug_launch: []const u8,
    retry_save: []const u8,
    saving: []const u8,
    op_failed_title: []const u8,
    field_name: []const u8,
    field_name_colon: []const u8,
    manage_resources: []const u8,
    min_memory: []const u8,
    max_memory: []const u8,
    no_mod_loader: []const u8,
    wizard_prev: []const u8,
    wizard_next: []const u8,
    wizard_use_vanilla: []const u8,
    wizard_use_loader_fmt: []const u8,
    wizard_step_version: []const u8,
    wizard_step_loader: []const u8,
    wizard_step_confirm: []const u8,
    filter_release: []const u8,
    filter_snapshot: []const u8,
    filter_old: []const u8,
    filter_release_short: []const u8,
    filter_snapshot_short: []const u8,
    filter_old_short: []const u8,
    loading_versions: []const u8,
    search_versions: []const u8,
    version_list_err_fmt: []const u8,
    retry: []const u8,
    old_versions_hint: []const u8,
    no_versions_refresh: []const u8,
    no_matching_versions: []const u8,
    loading_loaders: []const u8,
    search_loaders: []const u8,
    loader_catalog_err_fmt: []const u8,
    no_loaders_vanilla_hint: []const u8,
    err_duplicate_name: []const u8,
    err_invalid_name: []const u8,
    summary_loader_vanilla: []const u8,
    summary_loader_fmt: []const u8,
    wizard_settings_customized: []const u8,
    wizard_settings: []const u8,
    default_memory_hint_fmt: []const u8,
    durability_deleting: []const u8,
    durability_renaming: []const u8,
    durability_other: []const u8,
    delete_modal_title: []const u8,
    cancel_delete: []const u8,
    confirm_permanent_delete: []const u8,
    delete_warning_fmt: []const u8,
    delete_servers_note: []const u8,
    delete_failed_title: []const u8,
    op_creating: []const u8,
    op_renaming: []const u8,
    op_deleting: []const u8,
    op_other: []const u8,
    status_idle: []const u8,
    status_deleting: []const u8,
    status_working: []const u8,
    status_delete_save_failed: []const u8,
    status_delete_awaiting_save: []const u8,
    status_op_save_failed: []const u8,
    status_op_awaiting_save: []const u8,
    status_admission_failed: []const u8,
    status_failed: []const u8,
    status_canceled: []const u8,
    status_created: []const u8,
    status_renamed: []const u8,
    status_deleted_uncertain: []const u8,
    status_deleted: []const u8,
    status_completed: []const u8,
    stage_queued: []const u8,
    stage_metadata: []const u8,
    stage_downloading: []const u8,
    stage_verifying: []const u8,
    stage_extracting: []const u8,
    stage_installing: []const u8,
    stage_scanning: []const u8,
    stage_backing_up: []const u8,
    stage_restoring: []const u8,
    stage_copying: []const u8,
    stage_finalizing: []const u8,
    stage_launching: []const u8,
    stage_playing: []const u8,
    task_not_completed: []const u8,
    task_error_fmt: []const u8,
    task_modal_title: []const u8,
    run_in_background: []const u8,
    done: []const u8,
    unknown_instance: []const u8,
    retry_save_config: []const u8,
    recovery_dir_fmt: []const u8,
    overall_progress_fmt: []const u8,
    overall_progress_unknown_fmt: []const u8,
    transfer_of_fmt: []const u8,
    transfer_fmt: []const u8,
    speed_fmt: []const u8,
    file_verify_progress: []const u8,
    file_download_progress: []const u8,
    no_file_details: []const u8,
    omitted_files_fmt: []const u8,
    unsaved_title: []const u8,
    save_and_continue: []const u8,
    discard_changes: []const u8,
    unsaved_body: []const u8,
    save_incomplete_fmt: []const u8,
    err_tls_cert: []const u8,
    err_transfer: []const u8,
    err_tls: []const u8,
    err_invalid_memory: []const u8,
    err_name_unchanged: []const u8,
    err_referenced: []const u8,
    err_missing_receipt: []const u8,
    err_invalid_receipt: []const u8,
    err_file_busy: []const u8,
    err_instance_running: []const u8,
    err_deletion_incomplete: []const u8,
    err_unsupported_link: []const u8,
    err_java_ambiguous: []const u8,
};

pub const GameOptions = struct {
    title: []const u8,
    create_preset: []const u8,
    empty_sidebar: []const u8,
    op_failed_title: []const u8,
    empty_body: []const u8,
    import_from_instance: []const u8,
    apply_to_instance: []const u8,
    no_instances_hint: []const u8,
    no_instances_hint_period: []const u8,
    rename: []const u8,
    section_language: []const u8,
    language_code: []const u8,
    force_unicode: []const u8,
    section_controls: []const u8,
    mouse_sensitivity: []const u8,
    raw_mouse_input: []const u8,
    invert_y: []const u8,
    auto_jump: []const u8,
    section_video: []const u8,
    fov: []const u8,
    render_distance: []const u8,
    chunks_fmt: []const u8,
    max_fps: []const u8,
    fps_unlimited: []const u8,
    gui_scale: []const u8,
    gui_scale_auto: []const u8,
    fullscreen: []const u8,
    vsync: []const u8,
    section_audio: []const u8,
    master_volume: []const u8,
    skip_tutorial: []const u8,
    section_accessibility: []const u8,
    show_subtitles: []const u8,
    narrator: []const u8,
    narrator_off: []const u8,
    narrator_all: []const u8,
    narrator_chat: []const u8,
    narrator_system: []const u8,
    high_contrast: []const u8,
    monochrome_logo: []const u8,
    toggle_crouch: []const u8,
    toggle_sprint: []const u8,
    fov_effects: []const u8,
    distortion_effects: []const u8,
    open_in_editor: []const u8,
    reload: []const u8,
    section_other: []const u8,
    extra_count_fmt: []const u8,
    modal_create_title: []const u8,
    modal_rename_title: []const u8,
    modal_delete_title: []const u8,
    modal_import_title: []const u8,
    modal_apply_title: []const u8,
    action_create: []const u8,
    action_import: []const u8,
    action_apply: []const u8,
    preset_name: []const u8,
    delete_confirm_fmt: []const u8,
    source_instance: []const u8,
    target_instance: []const u8,
    choose_instance: []const u8,
    choose_preset: []const u8,
    import_hint: []const u8,
    apply_hint: []const u8,
    toast_imported: []const u8,
    toast_applied: []const u8,
    sync_title_active: []const u8,
    sync_title: []const u8,
    sync_empty_hint: []const u8,
    sync_mode: []const u8,
    sync_mode_none: []const u8,
    sync_mode_instance: []const u8,
    sync_mode_preset: []const u8,
    err_empty_name: []const u8,
    err_name_too_long: []const u8,
    err_duplicate_name: []const u8,
    err_not_found: []const u8,
    err_too_many: []const u8,
    err_source_not_found: []const u8,
};

pub const Worlds = struct {
    title: []const u8,
    no_instances: []const u8,
    subtitle_fmt: []const u8,
    loading_worlds: []const u8,
    processing_worlds: []const u8,
    cancel_task: []const u8,
    mode_hardcore: []const u8,
    mode_survival: []const u8,
    mode_creative: []const u8,
    mode_adventure: []const u8,
    mode_spectator: []const u8,
    mode_unknown: []const u8,
    status_playing: []const u8,
    status_lock_unavailable: []const u8,
    status_unreadable: []const u8,
    actions_role: []const u8,
    action_backup: []const u8,
    action_copy: []const u8,
    action_rename: []const u8,
    action_rename_folder: []const u8,
    action_open_dir: []const u8,
    op_failed_title: []const u8,
    load_failed_title: []const u8,
    select_instance_hint: []const u8,
    switching_instance: []const u8,
    empty_worlds: []const u8,
    backups_title_fmt: []const u8,
    deleted_backups_title_fmt: []const u8,
    backup_record_fmt: []const u8,
    part_overwritten_compact: []const u8,
    part_overwritten: []const u8,
    part_original: []const u8,
    source_instance_fmt: []const u8,
    backup_unrestorable: []const u8,
    last_played_sample: []const u8,
    unknown: []const u8,
    card_desc_compact_fmt: []const u8,
    card_desc_fmt: []const u8,
    avatar_letter: []const u8,
    choose_world: []const u8,
    no_worlds: []const u8,
    no_auto_join: []const u8,
    auto_join_desc: []const u8,
    picker_hint_fmt: []const u8,
    select_failed_fmt: []const u8,
    stay_main_menu_desc: []const u8,
    load_failed_fmt: []const u8,
    picker_locked_hint: []const u8,
    modal_copy_btn: []const u8,
    modal_delete_btn: []const u8,
    modal_world_fmt: []const u8,
    modal_source_fmt: []const u8,
    modal_restore_record_fmt: []const u8,
    modal_folder_fmt: []const u8,
    choose_target_instance: []const u8,
    target_instance: []const u8,
    new_display_name: []const u8,
    new_folder_name: []const u8,
    target_folder_name: []const u8,
    name_too_long: []const u8,
    replace_backup_checkbox: []const u8,
    delete_warning: []const u8,
    confirm_delete: []const u8,
    confirm_rename_display: []const u8,
    confirm_rename_folder: []const u8,
    confirm_copy: []const u8,
    confirm_restore: []const u8,
    op_copy_title: []const u8,
    op_rename_display_title: []const u8,
    op_rename_folder_title: []const u8,
    op_restore_title: []const u8,
    op_delete_title: []const u8,
    backup_op_backup: []const u8,
    backup_op_restore: []const u8,
    backup_op_copy: []const u8,
    backup_op_rename: []const u8,
    backup_op_rename_display: []const u8,
    backup_op_delete: []const u8,
    backup_op_unknown: []const u8,
    err_locked: []const u8,
    err_lock_unsupported: []const u8,
    err_lock_changed: []const u8,
    err_instance_running: []const u8,
    err_busy: []const u8,
    err_selection_changed: []const u8,
    err_instance_not_found: []const u8,
    err_target_required: []const u8,
    err_generic_fmt: []const u8,
};

pub const Favorites = struct {
    picker_title_selected_fmt: []const u8,
    picker_title: []const u8,
    checking_compat_progress_fmt: []const u8,
    checking_compat: []const u8,
    compat_count_fmt: []const u8,
    select_all_compat: []const u8,
    clear: []const u8,
    recheck: []const u8,
    ungrouped: []const u8,
    group_selected_fmt: []const u8,
    deselect_all: []const u8,
    select_group: []const u8,
    status_checking: []const u8,
    status_compatible: []const u8,
    status_vanilla_unsupported: []const u8,
    status_incompatible: []const u8,
    status_manual_only: []const u8,
    status_cf_disabled: []const u8,
    status_failed: []const u8,
    status_unchecked: []const u8,
    all_count_fmt: []const u8,
    groups_section: []const u8,
    new_group: []const u8,
    ungrouped_count_fmt: []const u8,
    op_failed_title: []const u8,
    all_favorites: []const u8,
    default_title: []const u8,
    rename_group: []const u8,
    delete_group: []const u8,
    modpacks_no_group_hint: []const u8,
    groupable_kinds_hint: []const u8,
    search_label: []const u8,
    search_placeholder: []const u8,
    empty_all: []const u8,
    empty_filtered: []const u8,
    selected_group_icon: []const u8,
    actions_role: []const u8,
    assign_group: []const u8,
    unfavorite: []const u8,
    create_btn: []const u8,
    group_name_label: []const u8,
    group_name_placeholder: []const u8,
    delete_group_confirm_fmt: []const u8,
    err_empty_name: []const u8,
    err_name_too_long: []const u8,
    err_duplicate_name: []const u8,
    err_group_not_found: []const u8,
    err_too_many_groups: []const u8,
    err_too_many_items: []const u8,
    err_grouping_unsupported: []const u8,
    err_generic_fmt: []const u8,
    kind_modpack: []const u8,
    kind_mod: []const u8,
    kind_resourcepack: []const u8,
    kind_shader: []const u8,
};

pub const Updates = struct {
    kind_mod: []const u8,
    kind_resourcepack: []const u8,
    kind_shader: []const u8,
    modal_title_fmt: []const u8,
    updating_item_fmt: []const u8,
    updating_progress_fmt: []const u8,
    updating_bg_hint: []const u8,
    run_in_background: []const u8,
    checking_progress_fmt: []const u8,
    preparing_check: []const u8,
    checking_hint: []const u8,
    idle_hint_fmt: []const u8,
    start_check: []const u8,
    empty_installed_fmt: []const u8,
    all_up_to_date_fmt: []const u8,
    no_updatable_fmt: []const u8,
    pack_managed_hint_fmt: []const u8,
    recheck: []const u8,
    found_with_pack_fmt: []const u8,
    found_total_fmt: []const u8,
    deselect_all: []const u8,
    select_all: []const u8,
    update_selected_count_fmt: []const u8,
    update_selected: []const u8,
    item_disabled_fmt: []const u8,
    item_hash_matched_fmt: []const u8,
    current_version: []const u8,
};

pub const Mods = struct {
    title: []const u8,
    no_instances: []const u8,
    no_instances_title: []const u8,
    no_instances_hint: []const u8,
    go_instances: []const u8,
    kind_mod: []const u8,
    kind_resourcepack: []const u8,
    kind_shader: []const u8,
    err_controls_locked: []const u8,
    err_intent_pending: []const u8,
    err_homepage_open_failed: []const u8,
    err_no_selected_instance: []const u8,
    load_failed_title: []const u8,
    op_failed_title: []const u8,
    recovery_required_warn: []const u8,
    truncated_warn: []const u8,
    empty_local: []const u8,
    empty_filtered: []const u8,
    search_label: []const u8,
    search_placeholder: []const u8,
    filter_all: []const u8,
    filter_enabled: []const u8,
    filter_disabled: []const u8,
    sort_label: []const u8,
    sort_name_asc: []const u8,
    sort_name_desc: []const u8,
    sort_mtime_newest: []const u8,
    sort_mtime_oldest: []const u8,
    view_grid: []const u8,
    view_list: []const u8,
    action_disable: []const u8,
    action_enable: []const u8,
    action_count_fmt: []const u8,
    delete_modal_title: []const u8,
    delete_confirm_single_fmt: []const u8,
    delete_confirm_multi_fmt: []const u8,
    hint_select_first: []const u8,
    hint_mod_only: []const u8,
    hint_recovery_required: []const u8,
    hint_cannot_mutate: []const u8,
    refresh: []const u8,
    checking_updates: []const u8,
    updates_available_fmt: []const u8,
    check_updates: []const u8,
    get_mod: []const u8,
    get_resourcepack: []const u8,
    get_shader: []const u8,
    unknown: []const u8,
    version_unknown: []const u8,
    metadata_parse_failed_suffix: []const u8,
    disabled_badge: []const u8,
    view_info: []const u8,
    mod_icon: []const u8,
    info_title_fmt: []const u8,
    dependencies_heading: []const u8,
    deps_unreadable: []const u8,
    deps_none: []const u8,
    any_version: []const u8,
    locate_prefix: []const u8,
    optional_suffix: []const u8,
    locate_mod: []const u8,
    requires_fmt: []const u8,
};

pub const Pack = struct {
    default_instance_name: []const u8,
    picker_manual_title: []const u8,
    picker_archive_title: []const u8,
    stage_preparing: []const u8,
    stage_idle: []const u8,
    stage_downloading_archive: []const u8,
    stage_verifying_archive: []const u8,
    stage_extracting_archive: []const u8,
    stage_preparing_source: []const u8,
    stage_ready: []const u8,
    stage_complete: []const u8,
    stage_failed: []const u8,
    stage_canceled: []const u8,
    stage_preparing_game: []const u8,
    stage_discovering_java: []const u8,
    stage_downloading_java: []const u8,
    stage_saving_instance: []const u8,
    stage_cleaning: []const u8,
    stage_downloading_files: []const u8,
    stage_verifying_files: []const u8,
    stage_extracting_files: []const u8,
    stage_finalizing: []const u8,
    stage_installing_files: []const u8,
    err_unsupported_archive: []const u8,
    err_source_policy_changed: []const u8,
    err_manual_archive_required: []const u8,
    err_unresolved_refs: []const u8,
    err_manual_file_required: []const u8,
    err_game_collision: []const u8,
    title_catalog: []const u8,
    title_detail: []const u8,
    title_local: []const u8,
    title_confirm: []const u8,
    prev_page: []const u8,
    next_page: []const u8,
    import_from_file: []const u8,
    refresh: []const u8,
    install_new_instance: []const u8,
    next_step: []const u8,
    op_failed_title: []const u8,
    search_label: []const u8,
    search_placeholder: []const u8,
    source_label: []const u8,
    curseforge_unconfigured: []const u8,
    source_downloaded: []const u8,
    source_favorites: []const u8,
    searching: []const u8,
    search: []const u8,
    mc_version_filter: []const u8,
    all_mc_versions: []const u8,
    loader_filter: []const u8,
    all_loaders: []const u8,
    searching_packs: []const u8,
    empty_downloaded: []const u8,
    empty_favorites: []const u8,
    empty_searched: []const u8,
    empty_initial: []const u8,
    choose_version: []const u8,
    loading_versions: []const u8,
    no_matching_versions: []const u8,
    retry: []const u8,
    version_downloaded_fmt: []const u8,
    pack_version_label: []const u8,
    mc_version_fmt: []const u8,
    loader_fmt: []const u8,
    manifest_defined: []const u8,
    pack_file_label: []const u8,
    pack_archive_label: []const u8,
    pack_archive_placeholder: []const u8,
    choose_file: []const u8,
    read_file: []const u8,
    archive_hint: []const u8,
    checking_archive: []const u8,
    instance_name_label: []const u8,
    instance_name_placeholder: []const u8,
    manual_download_required: []const u8,
    install_contents: []const u8,
    manual_selected_hint: []const u8,
    manual_needed_hint: []const u8,
    open_download_page: []const u8,
    fail_metadata: []const u8,
    fail_downloading: []const u8,
    fail_verifying: []const u8,
    fail_extracting: []const u8,
    fail_finalizing: []const u8,
    fail_generic: []const u8,
    task_modal_title: []const u8,
    file_queued: []const u8,
    file_downloading_pct_fmt: []const u8,
    file_downloading: []const u8,
    file_verifying: []const u8,
    file_complete: []const u8,
    file_canceled: []const u8,
    size_unknown: []const u8,
    preparing_file_list: []const u8,
    omitted_files_fmt: []const u8,
    received_summary_fmt: []const u8,
    retry_save_config: []const u8,
    run_in_background: []const u8,
    canceling: []const u8,
    cancel_task: []const u8,
    view_instance: []const u8,
};

pub const Resources = struct {
    kind_mod: []const u8,
    kind_resourcepack: []const u8,
    kind_shader: []const u8,
    type_label: []const u8,
    expand_type: []const u8,
    picker_manual_title: []const u8,
    icon_alt: []const u8,
    link_homepage: []const u8,
    link_mcmod: []const u8,
    err_disabled_required_dep: []const u8,
    err_receipt_upgrade_required: []const u8,
    err_busy: []const u8,
    err_no_version: []const u8,
    err_dep_limit: []const u8,
    err_dep_conflict: []const u8,
    err_dep_cycle: []const u8,
    err_dep_incompatible: []const u8,
    op_failed_title: []const u8,
    installed_label: []const u8,
    disabled_suffix: []const u8,
    download_title_fmt: []const u8,
    detail_title_fmt: []const u8,
    search_label: []const u8,
    search_placeholder: []const u8,
    source_label: []const u8,
    curseforge_unconfigured: []const u8,
    source_downloaded: []const u8,
    source_favorites: []const u8,
    searching: []const u8,
    search: []const u8,
    refresh: []const u8,
    empty_downloaded_fmt: []const u8,
    empty_favorites_fmt: []const u8,
    empty_searched: []const u8,
    empty_initial: []const u8,
    current_instance_fmt: []const u8,
    compat_supported: []const u8,
    compat_unknown: []const u8,
    install_or_update: []const u8,
    install: []const u8,
    retry: []const u8,
    checking: []const u8,
    choose_version: []const u8,
    compat_conditions: []const u8,
    loading_versions: []const u8,
    load_versions_failed: []const u8,
    no_compatible_versions: []const u8,
    version_downloaded_fmt: []const u8,
    install_version_label: []const u8,
    dependencies_heading: []const u8,
    deps_by_version: []const u8,
    deps_none: []const u8,
    version_unknown: []const u8,
    dep_name_failed: []const u8,
    dep_loading: []const u8,
    dep_unknown: []const u8,
    include_label: []const u8,
    dep_required: []const u8,
    dep_optional: []const u8,
    dep_incompatible: []const u8,
    dep_embedded: []const u8,
    dep_missing_auto: []const u8,
    dep_not_included: []const u8,
    dep_version_label: []const u8,
    dep_no_compat_version: []const u8,
    dep_ambiguous: []const u8,
    dep_conflict_installed: []const u8,
    dep_embedded_external: []const u8,
    dep_load_failed: []const u8,
    view_dep_detail: []const u8,
    prev_page: []const u8,
    next_page: []const u8,
    confirm_modal_title: []const u8,
    confirm_install: []const u8,
    choose_file: []const u8,
    proposal_expired: []const u8,
    install_to_fmt: []const u8,
    deps_not_ready_hint: []const u8,
    install_contents_section: []const u8,
    status_same_enabled: []const u8,
    status_same_disabled: []const u8,
    status_will_update: []const u8,
    status_auto_dep: []const u8,
    status_will_install: []const u8,
    manual_matched: []const u8,
    manual_mismatch: []const u8,
    manual_needed: []const u8,
    manual_download_btn: []const u8,
    rechoose_file: []const u8,
    conflict_fmt: []const u8,
    keep_local: []const u8,
    backup_and_replace: []const u8,
    no_proposal_hint: []const u8,
    task_modal_title: []const u8,
    current_instance_fallback: []const u8,
    file_installed: []const u8,
    file_failed: []const u8,
    file_downloaded: []const u8,
    file_canceled: []const u8,
    file_not_applied: []const u8,
    file_downloading_pct_fmt: []const u8,
    file_downloading: []const u8,
    file_queued: []const u8,
    primary_resource: []const u8,
    dep_resource: []const u8,
    stage_applying: []const u8,
    stage_verifying: []const u8,
    stage_downloading: []const u8,
    stage_preparing: []const u8,
    stage_succeeded: []const u8,
    stage_failed_recovery: []const u8,
    stage_failed: []const u8,
    stage_canceled: []const u8,
    hint_succeeded: []const u8,
    hint_canceled: []const u8,
    hint_default: []const u8,
    run_in_background: []const u8,
    cancel_task: []const u8,
    recover_state: []const u8,
    view_local: []const u8,
};

pub const Catalog = struct {
    common: Common,
    nav: Nav,
    home: Home,
    settings: Settings,
    tasks: Tasks,
    errors: Errors,
    app: App,
    game_selection: GameSelection,
    shutdown: Shutdown,
    proxy: Proxy,
    appearance: Appearance,
    accounts: Accounts,
    java: Java,
    servers: Servers,
    logs: Logs,
    instances: Instances,
    game_options: GameOptions,
    worlds: Worlds,
    favorites: Favorites,
    updates: Updates,
    mods: Mods,
    pack: Pack,
    resources: Resources,
};

const zh_cn_catalog = @import("i18n/zh_cn.zig").catalog;
const en_us_catalog = @import("i18n/en_us.zig").catalog;

var configured_language: Language = .system;
var resolved_language: ResolvedLanguage = .zh_cn;
var active_catalog: *const Catalog = &zh_cn_catalog;
var system_cached: ?ResolvedLanguage = null;

pub fn t() *const Catalog {
    return active_catalog;
}

pub fn active() ResolvedLanguage {
    return resolved_language;
}

pub fn configured() Language {
    return configured_language;
}

pub fn set(language: Language) void {
    configured_language = language;
    const next: ResolvedLanguage = switch (language) {
        .system => detectSystemLanguage(),
        .zh_cn => .zh_cn,
        .en_us => .en_us,
    };
    resolved_language = next;
    active_catalog = switch (next) {
        .zh_cn => &zh_cn_catalog,
        .en_us => &en_us_catalog,
    };
}

pub fn parseLocale(locale: []const u8) ResolvedLanguage {
    const trimmed = std.mem.trim(u8, locale, " \t\r\n");
    if (trimmed.len >= 2 and std.ascii.eqlIgnoreCase(trimmed[0..2], "zh")) return .zh_cn;
    return .en_us;
}

/// Returns true only for Simplified Chinese locales (zh_CN, zh-Hans, zh_SG, or bare zh),
/// excluding Traditional Chinese locales such as zh_TW, zh_HK, zh_MO, and zh-Hant.
pub fn isSimplifiedChineseLocale(locale: []const u8) bool {
    const trimmed = std.mem.trim(u8, locale, " \t\r\n");
    const base_end = std.mem.indexOfAny(u8, trimmed, ".@") orelse trimmed.len;
    const base = trimmed[0..base_end];
    if (base.len < 2 or !std.ascii.eqlIgnoreCase(base[0..2], "zh")) return false;
    if (base.len == 2) return true;
    if (base[2] != '_' and base[2] != '-') return false;
    const rest = base[3..];
    var it = std.mem.tokenizeAny(u8, rest, "_-");
    while (it.next()) |subtag| {
        if (std.ascii.eqlIgnoreCase(subtag, "cn") or
            std.ascii.eqlIgnoreCase(subtag, "sg") or
            std.ascii.eqlIgnoreCase(subtag, "hans"))
        {
            return true;
        }
        if (std.ascii.eqlIgnoreCase(subtag, "tw") or
            std.ascii.eqlIgnoreCase(subtag, "hk") or
            std.ascii.eqlIgnoreCase(subtag, "mo") or
            std.ascii.eqlIgnoreCase(subtag, "hant"))
        {
            return false;
        }
    }
    return false;
}

pub fn isSimplifiedChineseSystemLocale() bool {
    if (builtin.is_test) return false;
    return switch (builtin.os.tag) {
        .windows => blk: {
            const kernel32 = struct {
                extern "kernel32" fn GetUserDefaultUILanguage() callconv(.winapi) u16;
            };
            const lang_id = kernel32.GetUserDefaultUILanguage();
            // 0x0804 = zh-CN, 0x1004 = zh-SG (excludes 0x0404 zh-TW, 0x0C04 zh-HK, 0x1404 zh-MO)
            break :blk lang_id == 0x0804 or lang_id == 0x1004;
        },
        else => blk: {
            for ([_][:0]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" }) |name| {
                if (std.c.getenv(name)) |raw| {
                    const value = std.mem.span(raw);
                    if (value.len > 0) break :blk isSimplifiedChineseLocale(value);
                }
            }
            break :blk false;
        },
    };
}

test "isSimplifiedChineseLocale distinguishes simplified from traditional locales" {
    try std.testing.expect(isSimplifiedChineseLocale("zh_CN.UTF-8"));
    try std.testing.expect(isSimplifiedChineseLocale("zh-Hans-CN"));
    try std.testing.expect(isSimplifiedChineseLocale("zh_SG"));
    try std.testing.expect(isSimplifiedChineseLocale("zh"));
    try std.testing.expect(!isSimplifiedChineseLocale("zh_TW.UTF-8"));
    try std.testing.expect(!isSimplifiedChineseLocale("zh-Hant-HK"));
    try std.testing.expect(!isSimplifiedChineseLocale("zh_HK"));
    try std.testing.expect(!isSimplifiedChineseLocale("en_US.UTF-8"));
}

fn detectSystemLanguage() ResolvedLanguage {
    if (builtin.is_test) return .zh_cn;
    if (system_cached) |cached| return cached;
    const detected: ResolvedLanguage = switch (builtin.os.tag) {
        .windows => blk: {
            const kernel32 = struct {
                extern "kernel32" fn GetUserDefaultUILanguage() callconv(.winapi) u16;
            };
            const lang_id = kernel32.GetUserDefaultUILanguage();
            // Primary language ID 0x04 = LANG_CHINESE
            break :blk if ((lang_id & 0x03ff) == 0x04) .zh_cn else .en_us;
        },
        else => blk: {
            for ([_][:0]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" }) |name| {
                if (std.c.getenv(name)) |raw| {
                    const value = std.mem.span(raw);
                    if (value.len > 0) break :blk parseLocale(value);
                }
            }
            break :blk .en_us;
        },
    };
    system_cached = detected;
    return detected;
}

/// Formats a runtime translation template with named `{key}` placeholders using
/// the provided allocator. Supports arbitrary placeholder order across locales.
pub fn fmtAlloc(a: std.mem.Allocator, template: []const u8, args: anytype) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < template.len) {
        if (template[i] == '{') {
            if (i + 1 < template.len and template[i + 1] == '{') {
                out.append(a, '{') catch return template;
                i += 2;
                continue;
            }
            if (std.mem.indexOfScalarPos(u8, template, i + 1, '}')) |close| {
                const key = template[i + 1 .. close];
                if (appendArg(&out, a, key, args)) {
                    i = close + 1;
                    continue;
                }
            }
        } else if (template[i] == '}' and i + 1 < template.len and template[i + 1] == '}') {
            out.append(a, '}') catch return template;
            i += 2;
            continue;
        }
        out.append(a, template[i]) catch return template;
        i += 1;
    }
    return out.toOwnedSlice(a) catch template;
}

/// Formats a runtime translation template with named `{key}` placeholders into
/// a caller-provided buffer without heap allocation.
pub fn fmtBuf(buf: []u8, template: []const u8, args: anytype) error{NoSpaceLeft}![]const u8 {
    var pos: usize = 0;
    var i: usize = 0;
    while (i < template.len) {
        if (template[i] == '{') {
            if (i + 1 < template.len and template[i + 1] == '{') {
                try writeSliceBuf(buf, &pos, "{");
                i += 2;
                continue;
            }
            if (std.mem.indexOfScalarPos(u8, template, i + 1, '}')) |close| {
                const key = template[i + 1 .. close];
                if (try appendArgBuf(buf, &pos, key, args)) {
                    i = close + 1;
                    continue;
                }
            }
        } else if (template[i] == '}' and i + 1 < template.len and template[i + 1] == '}') {
            try writeSliceBuf(buf, &pos, "}");
            i += 2;
            continue;
        }
        try writeSliceBuf(buf, &pos, template[i .. i + 1]);
        i += 1;
    }
    return buf[0..pos];
}

fn writeSliceBuf(buf: []u8, pos: *usize, slice: []const u8) error{NoSpaceLeft}!void {
    if (pos.* + slice.len > buf.len) return error.NoSpaceLeft;
    @memcpy(buf[pos.*..][0..slice.len], slice);
    pos.* += slice.len;
}

fn appendArgBuf(buf: []u8, pos: *usize, key: []const u8, args: anytype) error{NoSpaceLeft}!bool {
    const info = @typeInfo(@TypeOf(args));
    if (info != .@"struct") return false;
    inline for (info.@"struct".field_names) |field_name| {
        if (std.mem.eql(u8, key, field_name)) {
            const value = @field(args, field_name);
            const V = @TypeOf(value);
            switch (@typeInfo(V)) {
                .int, .comptime_int, .float, .comptime_float => {
                    var num_buf: [64]u8 = undefined;
                    const formatted = std.fmt.bufPrint(&num_buf, "{d}", .{value}) catch return error.NoSpaceLeft;
                    try writeSliceBuf(buf, pos, formatted);
                    return true;
                },
                .pointer => |ptr| {
                    if (ptr.size == .slice and ptr.child == u8) {
                        try writeSliceBuf(buf, pos, value);
                        return true;
                    }
                    if (ptr.size == .one) {
                        switch (@typeInfo(ptr.child)) {
                            .array => |arr| if (arr.child == u8) {
                                try writeSliceBuf(buf, pos, value[0..]);
                                return true;
                            },
                            else => {},
                        }
                    }
                    return false;
                },
                else => return false,
            }
        }
    }
    return false;
}

/// Formats a runtime translation template into the current DVUI frame arena.
pub fn fmt(template: []const u8, args: anytype) []const u8 {
    return fmtAlloc(dvui.currentWindow().arena(), template, args);
}

fn appendArg(out: *std.ArrayList(u8), a: std.mem.Allocator, key: []const u8, args: anytype) bool {
    const info = @typeInfo(@TypeOf(args));
    if (info != .@"struct") return false;
    inline for (info.@"struct".field_names) |field_name| {
        if (std.mem.eql(u8, key, field_name)) {
            const value = @field(args, field_name);
            const V = @TypeOf(value);
            switch (@typeInfo(V)) {
                .int, .comptime_int => {
                    var buf: [64]u8 = undefined;
                    const formatted = std.fmt.bufPrint(&buf, "{d}", .{value}) catch return false;
                    out.appendSlice(a, formatted) catch return false;
                    return true;
                },
                .float, .comptime_float => {
                    var buf: [64]u8 = undefined;
                    const formatted = std.fmt.bufPrint(&buf, "{d}", .{value}) catch return false;
                    out.appendSlice(a, formatted) catch return false;
                    return true;
                },
                .pointer => |ptr| {
                    if (ptr.size == .slice and ptr.child == u8) {
                        out.appendSlice(a, value) catch return false;
                        return true;
                    }
                    if (ptr.size == .one) {
                        switch (@typeInfo(ptr.child)) {
                            .array => |arr| if (arr.child == u8) {
                                out.appendSlice(a, value[0..]) catch return false;
                                return true;
                            },
                            else => {},
                        }
                    }
                    return false;
                },
                else => return false,
            }
        }
    }
    return false;
}

test "i18n switches catalogs and formats reordered named placeholders" {
    defer set(.zh_cn);

    set(.zh_cn);
    try std.testing.expectEqual(ResolvedLanguage.zh_cn, active());
    try std.testing.expectEqualStrings("设置", t().settings.title);

    const zh = fmtAlloc(std.testing.allocator, t().tasks.tab_active, .{ .count = @as(usize, 3) });
    defer std.testing.allocator.free(zh);
    try std.testing.expectEqualStrings("后台任务（3 项进行中）", zh);

    set(.en_us);
    try std.testing.expectEqual(ResolvedLanguage.en_us, active());
    try std.testing.expectEqualStrings("Settings", t().settings.title);

    const en = fmtAlloc(std.testing.allocator, t().tasks.tab_active, .{ .count = @as(usize, 3) });
    defer std.testing.allocator.free(en);
    try std.testing.expectEqualStrings("Background tasks (3 running)", en);

    const reordered = fmtAlloc(std.testing.allocator, "{b} -> {a}", .{ .a = "first", .b = @as(u32, 42) });
    defer std.testing.allocator.free(reordered);
    try std.testing.expectEqualStrings("42 -> first", reordered);
}

test "i18n parses POSIX locale strings" {
    try std.testing.expectEqual(ResolvedLanguage.zh_cn, parseLocale("zh_CN.UTF-8"));
    try std.testing.expectEqual(ResolvedLanguage.zh_cn, parseLocale("zh-Hans"));
    try std.testing.expectEqual(ResolvedLanguage.en_us, parseLocale("en_US.UTF-8"));
    try std.testing.expectEqual(ResolvedLanguage.en_us, parseLocale("C"));
}

test "i18n fmtBuf formats into stack buffer and reports NoSpaceLeft" {
    var buf: [64]u8 = undefined;
    const out = try fmtBuf(&buf, "Install Java {major} & create", .{ .major = @as(u8, 21) });
    try std.testing.expectEqualStrings("Install Java 21 & create", out);

    var tiny: [4]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, fmtBuf(&tiny, "hello {x}", .{ .x = "world" }));
}
