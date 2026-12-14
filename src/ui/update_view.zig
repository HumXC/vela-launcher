//! In-app launcher release list, localized changelog viewer, and portable updater view.
const std = @import("std");
const dvui = @import("dvui");
const theme = @import("theme.zig");
const i18n = @import("i18n.zig");
const components = @import("components.zig");
const manifest = @import("../core/update_manifest.zig");
const update_manager = @import("../application/update_manager.zig");

const R = dvui.Rect;

fn fmt(comptime format: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(dvui.currentWindow().arena(), format, args) catch "";
}

fn activeLangCode() []const u8 {
    return @tagName(i18n.active());
}

pub fn drawBody(
    manager: ?*update_manager.Manager,
    channel: *manifest.Channel,
    selected_tag_buf: *[128]u8,
    selected_tag_len: *usize,
    disable_update_install: bool,
    interactive: bool,
) void {
    if (manager) |mgr| mgr.ensureIndex();
    const home_t = i18n.t().home;
    const current = manifest.currentBuild();

    const root = dvui.box(@src(), .{ .dir = .vertical }, .{
        .tag = "update-view-body",
        .expand = .both,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer root.deinit();

    // Install progress / result banner when active.
    if (manager) |mgr| {
        const snap = mgr.installSnapshot();
        if (snap.phase != .idle) {
            drawInstallBanner(mgr, snap, interactive);
        }
    }

    const mgr = manager orelse {
        components.emptyState(@src(), home_t.update_empty);
        return;
    };

    const all_releases = mgr.releases();
    if (all_releases.len == 0) {
        switch (mgr.index_phase) {
            .loading => components.emptyState(@src(), home_t.update_checking),
            .failed => components.emptyState(@src(), home_t.update_failed),
            else => components.emptyState(@src(), home_t.update_empty),
        }
        return;
    }

    // Filter releases for the active channel and resolve selection.
    var first_match: ?manifest.ReleaseEntry = null;
    var selected_entry: ?manifest.ReleaseEntry = null;
    const cur_sel = selected_tag_buf[0..selected_tag_len.*];
    var match_count: usize = 0;
    for (all_releases) |entry| {
        if (!manifest.entryMatchesChannel(entry, channel.*)) continue;
        match_count += 1;
        if (first_match == null) first_match = entry;
        if (cur_sel.len > 0 and std.mem.eql(u8, entry.tag, cur_sel)) {
            selected_entry = entry;
        }
    }
    if (match_count == 0) {
        components.emptyState(@src(), home_t.update_empty);
        return;
    }
    const active_entry = selected_entry orelse first_match.?;
    if (selected_entry == null) {
        const n = @min(active_entry.tag.len, selected_tag_buf.len);
        @memcpy(selected_tag_buf[0..n], active_entry.tag[0..n]);
        selected_tag_len.* = n;
    }

    var latest_entry: ?manifest.ReleaseEntry = null;
    for (all_releases) |entry| {
        if (!manifest.entryMatchesChannel(entry, channel.*)) continue;
        if (latest_entry) |existing| {
            const ord = manifest.compareVersions(entry.version, existing.version);
            if (ord == .gt or (ord == .eq and std.mem.order(u8, entry.published_at, existing.published_at) == .gt)) {
                latest_entry = entry;
            }
        } else {
            latest_entry = entry;
        }
    }
    const latest_tag: ?[]const u8 = if (latest_entry) |e| e.tag else null;
    const current_is_outdated = if (latest_entry) |le|
        manifest.compareVersions(le.version, current.version) == .gt
    else
        false;

    const split = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .both,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer split.deinit();

    // Left list of releases.
    {
        const list_scroll = dvui.scrollArea(@src(), .{}, .{
            .expand = .vertical,
            .min_size_content = .{ .w = 240, .h = 0 },
            .max_size_content = .{ .w = 280, .h = 10000 },
            .padding = .{ .x = 0, .w = 10, .y = 0, .h = 0 },
            .margin = R.all(0),
            .background = false,
        });
        defer list_scroll.deinit();

        const lang = activeLangCode();
        var row_idx: usize = 0;
        var found_current = false;
        for (all_releases) |entry| {
            if (!manifest.entryMatchesChannel(entry, channel.*)) continue;
            defer row_idx += 1;
            const is_selected = std.mem.eql(u8, entry.tag, active_entry.tag);
            const is_latest = if (latest_tag) |lt| std.mem.eql(u8, lt, entry.tag) else false;
            const is_current = (current.release_tag.len > 0 and std.mem.eql(u8, entry.tag, current.release_tag)) or
                manifest.compareVersions(entry.version, current.version) == .eq;
            if (is_current) found_current = true;

            var btn: dvui.ButtonWidget = undefined;
            btn.init(@src(), .{ .draw_focus = false }, .{
                .id_extra = row_idx,
                .expand = .horizontal,
                .padding = .{ .x = 10, .w = 10, .y = 8, .h = 8 },
                .margin = .{ .x = 0, .w = 0, .y = 0, .h = 6 },
                .border = R.all(1),
                .corners = .all(theme.controlRadius()),
                .background = true,
                .color_fill = .{ .color = if (is_selected) theme.colors.selected_surface else theme.colors.sidebar },
                .color_fill_hover = .{ .color = theme.colors.selected_surface },
                .color_fill_press = .{ .color = theme.colors.pressed_surface },
                .color_border = .{ .color = if (is_selected) theme.colors.accent else theme.colors.outline },
                .label = .{ .text = entry.tag },
            });
            btn.processEvents();
            theme.surface.buttonBackground(&btn);

            const col = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            {
                const top_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                    .expand = .horizontal,
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
                dvui.labelNoFmt(@src(), entry.tag, .{ .ellipsize = true }, .{
                    .font = theme.bodyFont().withWeight(.bold),
                    .color_text = .{ .color = theme.colors.foreground },
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
                if (is_current and is_latest) {
                    dvui.labelNoFmt(@src(), fmt(" · {s}|{s}", .{ home_t.update_current_badge, home_t.update_latest_badge }), .{}, .{
                        .font = theme.captionFont(),
                        .color_text = .{ .color = theme.colors.accent },
                        .gravity_y = 0.5,
                        .padding = R.all(0),
                        .margin = R.all(0),
                        .background = false,
                    });
                } else if (is_latest) {
                    dvui.labelNoFmt(@src(), fmt(" · {s}", .{home_t.update_latest_badge}), .{}, .{
                        .font = theme.captionFont(),
                        .color_text = .{ .color = theme.colors.accent },
                        .gravity_y = 0.5,
                        .padding = R.all(0),
                        .margin = R.all(0),
                        .background = false,
                    });
                } else if (is_current) {
                    dvui.labelNoFmt(@src(), fmt(" · {s}", .{home_t.update_current_badge}), .{}, .{
                        .font = theme.captionFont(),
                        .color_text = .{ .color = if (current_is_outdated) theme.colors.warning else theme.colors.muted },
                        .gravity_y = 0.5,
                        .padding = R.all(0),
                        .margin = R.all(0),
                        .background = false,
                    });
                }
                top_row.deinit();

                const date_str = if (entry.published_at.len >= 10) entry.published_at[0..10] else entry.published_at;
                const ch_label = if (entry.channel == .stable) home_t.update_channel_stable else home_t.update_channel_dev;
                dvui.labelNoFmt(@src(), fmt("{s} · {s}", .{ ch_label, date_str }), .{}, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = theme.colors.muted },
                    .padding = .{ .x = 0, .w = 0, .y = 2, .h = 0 },
                    .margin = R.all(0),
                    .background = false,
                });

                const summary = entry.summaryFor(lang);
                if (summary.len > 0) {
                    dvui.labelNoFmt(@src(), summary, .{}, .{
                        .font = theme.captionFont(),
                        .color_text = .{ .color = theme.colors.foreground },
                        .padding = .{ .x = 0, .w = 0, .y = 2, .h = 0 },
                        .margin = R.all(0),
                        .background = false,
                    });
                }
            }
            col.deinit();

            const clicked = interactive and btn.clicked();
            btn.deinit();
            if (clicked) {
                const n = @min(entry.tag.len, selected_tag_buf.len);
                @memcpy(selected_tag_buf[0..n], entry.tag[0..n]);
                selected_tag_len.* = n;
            }
        }

        if (!found_current) {
            const cur_tag = if (current.release_tag.len > 0) current.release_tag else fmt("v{s}", .{current.version});
            const cur_card = theme.surface.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .padding = .{ .x = 10, .w = 10, .y = 8, .h = 8 },
                .margin = .{ .x = 0, .w = 0, .y = 0, .h = 6 },
                .border = R.all(1),
                .corners = .all(theme.controlRadius()),
                .background = true,
                .color_fill = .{ .color = theme.colors.sidebar },
                .color_border = .{ .color = theme.colors.outline },
            });
            defer cur_card.deinit();

            const top_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            dvui.labelNoFmt(@src(), cur_tag, .{ .ellipsize = true }, .{
                .font = theme.bodyFont().withWeight(.bold),
                .color_text = .{ .color = theme.colors.foreground },
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            dvui.labelNoFmt(@src(), fmt(" · {s}", .{home_t.update_current_badge}), .{}, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = if (current_is_outdated) theme.colors.warning else theme.colors.muted },
                .gravity_y = 0.5,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            top_row.deinit();

            const cur_ch_label = if (current.channel == .stable) home_t.update_channel_stable else home_t.update_channel_dev;
            dvui.labelNoFmt(@src(), cur_ch_label, .{}, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.muted },
                .padding = .{ .x = 0, .w = 0, .y = 2, .h = 0 },
                .margin = R.all(0),
                .background = false,
            });
        }
    }

    // Right detail pane: clickable release title link, optional Update button, and changelog body.
    {
        const detail = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .padding = .{ .x = 12, .w = 0, .y = 0, .h = 0 },
            .margin = R.all(0),
            .background = false,
        });
        defer detail.deinit();

        // Release title link + optional "更新" button.
        {
            const hdr = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .padding = .{ .x = 0, .w = 0, .y = 0, .h = 8 },
                .margin = R.all(0),
                .background = false,
            });
            defer hdr.deinit();

            const title_col = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            if (dvui.labelClick(@src(), "{s}", .{active_entry.tag}, .{}, .{
                .tag = "update-title-link",
                .font = theme.titleFont().withUnderline(.{}),
                .color_text = .{ .color = theme.colors.accent },
                .padding = R.all(0),
                .margin = R.all(0),
            }) and interactive) {
                if (manifest.releasePageUrl(dvui.currentWindow().arena(), active_entry.tag)) |url| {
                    _ = dvui.openURL(.{ .url = url });
                } else |_| {}
            }
            const ch_label = if (active_entry.channel == .stable) home_t.update_channel_stable else home_t.update_channel_dev;
            const date_str = if (active_entry.published_at.len >= 10) active_entry.published_at[0..10] else active_entry.published_at;
            const short_sha = if (active_entry.commit.len >= 7) active_entry.commit[0..7] else active_entry.commit;
            const meta_line = if (short_sha.len > 0)
                fmt("{s} · {s} · {s}", .{ ch_label, date_str, short_sha })
            else
                fmt("{s} · {s}", .{ ch_label, date_str });
            dvui.labelNoFmt(@src(), meta_line, .{}, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.muted },
                .padding = .{ .x = 0, .w = 0, .y = 2, .h = 0 },
                .margin = R.all(0),
                .background = false,
            });
            title_col.deinit();

            // "更新" button: only shown for releases strictly newer than the current build
            // (and hidden when disable_update_install is enabled, e.g. NixOS).
            const active_is_current = (current.release_tag.len > 0 and std.mem.eql(u8, active_entry.tag, current.release_tag)) or
                manifest.compareVersions(active_entry.version, current.version) == .eq;
            const active_is_newer = !active_is_current and manifest.compareVersions(active_entry.version, current.version) == .gt;
            if (!disable_update_install and active_is_newer) {
                const install_snap = mgr.installSnapshot();
                const installing = mgr.install_job != null;
                if (components.button(@src(), home_t.update_install, .{
                    .primary = true,
                    .enabled = interactive and !installing and install_snap.phase != .restart_required,
                    .placement = .footer,
                    .tag = "update-install-btn",
                })) {
                    mgr.startInstall(active_entry.tag);
                }
            }
        }

        // Changelog body (fetched on demand from releases/notes/<tag>_<lang>.json).
        const lang = activeLangCode();
        mgr.ensureNotes(active_entry, lang);
        const notes_snap = mgr.notesFor(active_entry, lang);

        const body_scroll = dvui.scrollArea(@src(), .{}, .{
            .expand = .both,
            .padding = .{ .x = 0, .w = 4, .y = 4, .h = 4 },
            .margin = R.all(0),
            .background = false,
        });
        defer body_scroll.deinit();

        switch (notes_snap.phase) {
            .idle, .loading => components.emptyState(@src(), home_t.update_loading_notes),
            .failed => {
                if (components.button(@src(), home_t.update_notes_failed, .{
                    .enabled = interactive,
                    .placement = .footer,
                    .tag = "update-retry-notes",
                })) {
                    mgr.retryNotes(active_entry, lang);
                }
            },
            .ready => {
                const body_text = if (notes_snap.notes) |n|
                    (if (n.body.len > 0) n.body else n.summary)
                else
                    active_entry.summaryFor(lang);
                if (body_text.len == 0) {
                    components.emptyState(@src(), home_t.update_notes_empty);
                } else {
                    var tl = dvui.textLayout(@src(), .{}, .{
                        .expand = .horizontal,
                        .padding = R.all(0),
                        .margin = R.all(0),
                        .background = false,
                    });
                    tl.addText(body_text, .{
                        .font = theme.bodyFont(),
                        .color_text = .{ .color = theme.colors.foreground },
                    });
                    tl.deinit();
                }
            },
        }
    }
}

fn drawInstallBanner(mgr: *update_manager.Manager, snap: update_manager.InstallSnapshot, interactive: bool) void {
    const home_t = i18n.t().home;
    const banner = theme.surface.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .padding = .{ .x = 12, .w = 12, .y = 8, .h = 8 },
        .margin = .{ .x = 0, .w = 0, .y = 0, .h = 10 },
        .border = R.all(1),
        .corners = .all(theme.controlRadius()),
        .background = true,
        .color_fill = .{ .color = theme.colors.sidebar },
        .color_border = .{ .color = if (snap.phase == .failed) theme.colors.danger else theme.colors.accent },
    });
    defer banner.deinit();

    const text = switch (snap.phase) {
        .idle => "",
        .downloading => if (snap.total) |total|
            fmt("{s} ({d:.1} / {d:.1} MiB)", .{
                home_t.update_downloading,
                @as(f64, @floatFromInt(snap.received)) / (1024.0 * 1024.0),
                @as(f64, @floatFromInt(total)) / (1024.0 * 1024.0),
            })
        else
            fmt("{s} ({d:.1} MiB)", .{
                home_t.update_downloading,
                @as(f64, @floatFromInt(snap.received)) / (1024.0 * 1024.0),
            }),
        .verifying => home_t.update_verifying,
        .extracting => home_t.update_extracting,
        .replacing => home_t.update_replacing,
        .restart_required => home_t.update_restart_required,
        .failed => if (snap.failure) |err|
            (if (err == error.ReadOnlyInstallation)
                home_t.update_read_only_hint
            else
                fmt("{s}: {s}", .{ home_t.update_install_failed, @errorName(err) }))
        else
            home_t.update_install_failed,
    };

    dvui.labelNoFmt(@src(), text, .{}, .{
        .font = theme.bodyFont(),
        .color_text = .{ .color = if (snap.phase == .failed) theme.colors.danger else theme.colors.foreground },
        .expand = .horizontal,
        .gravity_y = 0.5,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });

    if (mgr.install_job != null) {
        if (components.button(@src(), home_t.update_cancel_install, .{
            .enabled = interactive,
            .placement = .footer,
            .tag = "update-cancel-install",
        })) {
            mgr.cancelInstall();
        }
    }
}
