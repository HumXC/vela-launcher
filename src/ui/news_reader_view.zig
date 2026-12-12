//! In-app Minecraft news and Java patch notes reader view.
const std = @import("std");
const dvui = @import("dvui");
const theme = @import("theme.zig");
const i18n = @import("i18n.zig");
const components = @import("components.zig");
const news_manager = @import("news_manager.zig");

const R = dvui.Rect;

fn fmt(comptime format: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(dvui.currentWindow().arena(), format, args) catch "";
}

pub fn drawBody(
    manager: ?*news_manager.Manager,
    feed: *news_manager.Feed,
    selected_id_buf: *[128]u8,
    selected_id_len: *usize,
    scroll_to_selected: *bool,
    interactive: bool,
) void {
    if (manager) |mgr| mgr.ensureLoaded(feed.*);
    const snap: news_manager.FeedSnapshot = if (manager) |mgr| mgr.snapshot(feed.*) else .{};
    const entries = snap.entries;
    const home_t = i18n.t().home;

    const container = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .tag = "news-reader-body",
        .expand = .both,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer container.deinit();

    if (entries.len == 0) {
        if (snap.phase == .loading) {
            components.emptyState(@src(), home_t.news_loading);
        } else if (snap.phase == .failed) {
            const center = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .both,
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            defer center.deinit();
            var retry_btn: dvui.ButtonWidget = undefined;
            retry_btn.init(@src(), .{ .draw_focus = false }, .{
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .padding = .{ .x = 16, .w = 16, .y = 10, .h = 10 },
                .margin = R.all(0),
                .border = R.all(1),
                .corners = .all(theme.controlRadius()),
                .background = true,
                .color_fill = .{ .color = theme.colors.sidebar },
                .color_fill_hover = .{ .color = theme.colors.selected_surface },
                .color_fill_press = .{ .color = theme.colors.pressed_surface },
                .color_border = .{ .color = theme.colors.outline },
                .label = .{ .text = home_t.news_failed },
            });
            retry_btn.processEvents();
            theme.surface.buttonBackground(&retry_btn);
            dvui.labelNoFmt(@src(), home_t.news_failed, .{}, .{
                .font = theme.bodyFont(),
                .color_text = .{ .color = theme.colors.muted },
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            const clicked = interactive and retry_btn.clicked();
            retry_btn.deinit();
            if (clicked) {
                if (manager) |mgr| mgr.refresh(feed.*);
            }
        } else {
            components.emptyState(@src(), home_t.news_empty);
        }
        return;
    }

    // Resolve selected entry (default to newest entry if not found in current feed).
    var selected_idx: usize = 0;
    const cur_sel = selected_id_buf[0..selected_id_len.*];
    if (cur_sel.len > 0) {
        for (entries, 0..) |entry, idx| {
            if (std.mem.eql(u8, entry.id, cur_sel)) {
                selected_idx = idx;
                break;
            }
        }
    }
    const active = entries[selected_idx];

    const total_w = container.data().contentRect().w;
    const show_sidebar = total_w >= 620.0;
    const sidebar_w: f32 = std.math.clamp(total_w * 0.32, 230.0, 290.0);

    if (show_sidebar) {
        const list_col = dvui.box(@src(), .{ .dir = .vertical }, .{
            .tag = "news-reader-list",
            .expand = .vertical,
            .min_size_content = .{ .w = sidebar_w },
            .max_size_content = .width(sidebar_w),
            .padding = R.all(0),
            .margin = .{ .w = 14 },
            .background = false,
        });
        defer list_col.deinit();

        const list_scroll = components.scrollArea(@src(), .{ .horizontal = .none }, .{
            .tag = "news-reader-list-scroll",
            .expand = .both,
            .background = false,
            .padding = R.all(0),
            .margin = R.all(0),
            .border = R.all(0),
        });
        defer list_scroll.deinit();

        const thumb_w: f32 = 64.0;
        const thumb_h: f32 = 36.0;
        const text_w = @max(40.0, sidebar_w - 28.0 - thumb_w - 8.0);

        for (entries, 0..) |entry, idx| {
            const is_sel = idx == selected_idx;
            var item_btn: dvui.ButtonWidget = undefined;
            item_btn.init(@src(), .{ .draw_focus = false }, .{
                .id_extra = @as(usize, @backingInt(feed.*)) * 128 + idx,
                .tag = fmt("news-reader-item-{d}", .{idx}),
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = .{ .x = 8, .w = 8, .y = 7, .h = 7 },
                .margin = .{ .h = 6 },
                .border = R.all(1),
                .corners = .all(theme.controlRadius()),
                .background = true,
                .color_fill = .{ .color = if (is_sel) theme.colors.selected_surface else theme.colors.sidebar },
                .color_fill_hover = .{ .color = theme.colors.selected_surface },
                .color_fill_press = .{ .color = theme.colors.pressed_surface },
                .color_border = .{ .color = if (is_sel) theme.colors.accent else theme.colors.outline },
                .label = .{ .text = entry.title },
            });
            item_btn.processEvents();
            theme.surface.buttonBackground(&item_btn);
            {
                const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
                defer row.deinit();

                if (entry.image_url) |img_url| {
                    const img_box = dvui.box(@src(), .{}, .{
                        .min_size_content = .{ .w = thumb_w, .h = thumb_h },
                        .max_size_content = .size(.{ .w = thumb_w, .h = thumb_h }),
                        .gravity_y = 0.5,
                        .padding = R.all(0),
                        .margin = .{ .w = 8 },
                        .background = false,
                        .role = .none,
                    });
                    const img_rs = img_box.data().contentRectScale();
                    img_box.deinit();
                    if (img_rs.r.w > 0 and img_rs.r.h > 0) {
                        const corners = dvui.CornerRect.all(@min(5.0, theme.controlRadius()));
                        const bmp = if (item_btn.data().visible())
                            if (manager) |mgr| mgr.thumbnail(img_url) else null
                        else
                            null;
                        if (bmp) |pixels| {
                            theme.surface.renderImage(.{
                                .pixelsPMA = .{
                                    .rgba = @constCast(pixels[0..]),
                                    .width = news_manager.thumb_w,
                                    .height = news_manager.thumb_h,
                                },
                            }, img_rs, .{ .corners = corners }) catch {};
                        } else {
                            theme.surface.fill(img_rs, corners, .{ .color = theme.colors.surface });
                        }
                    }
                }

                const col = dvui.box(@src(), .{ .dir = .vertical }, .{
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
                defer col.deinit();

                if (entry.date.len > 0) {
                    dvui.labelNoFmt(@src(), entry.date, .{ .ellipsize = true }, .{
                        .font = theme.captionFont(),
                        .color_text = .{ .color = theme.colors.muted },
                        .expand = .horizontal,
                        .max_size_content = .width(0),
                        .padding = R.all(0),
                        .margin = .{ .h = 1 },
                        .background = false,
                    });
                }

                const clamped = components.clampLines(entry.title, theme.captionFont(), text_w, 2);
                dvui.labelNoFmt(@src(), clamped, .{}, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = theme.colors.foreground },
                    .expand = .horizontal,
                    .max_size_content = .width(0),
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
            }
            const clicked = interactive and item_btn.clicked();
            if (is_sel and scroll_to_selected.* and interactive) {
                dvui.scrollTo(.{ .screen_rect = item_btn.data().borderRectScale().r, .over_scroll = true });
                scroll_to_selected.* = false;
            }
            item_btn.deinit();
            if (clicked) {
                const n = @min(selected_id_buf.len, entry.id.len);
                @memcpy(selected_id_buf[0..n], entry.id[0..n]);
                selected_id_len.* = n;
            }
        }
        if (interactive and entries.len > 0) {
            scroll_to_selected.* = false;
        }
    }

    // Right reading pane
    const article_pane = dvui.box(@src(), .{ .dir = .vertical }, .{
        .tag = "news-reader-article",
        .expand = .both,
        .padding = R.all(0),
        .margin = R.all(0),
        .background = false,
    });
    defer article_pane.deinit();

    const article_scroll = components.scrollArea(@src(), .{ .horizontal = .none }, .{
        .id_extra = std.hash.Wyhash.hash(0, active.id),
        .tag = "news-reader-article-scroll",
        .expand = .both,
        .background = false,
        .padding = .{ .x = 4, .w = 8, .y = 0, .h = 12 },
        .margin = R.all(0),
        .border = R.all(0),
    });
    defer article_scroll.deinit();

    // Hero cover image (full reading-pane width, instant thumbnail preview -> crisp hero image)
    if (active.image_url) |img_url| {
        const pane_w = @max(120.0, article_pane.data().contentRect().w - 16.0);
        const hero_ratio: f32 = @as(f32, @floatFromInt(news_manager.hero_h)) / @as(f32, @floatFromInt(news_manager.hero_w));
        const hero_draw_h = std.math.clamp(@round(pane_w * hero_ratio), 160.0, 270.0);
        const img_box = dvui.box(@src(), .{}, .{
            .expand = .horizontal,
            .min_size_content = .{ .h = hero_draw_h },
            .max_size_content = .height(hero_draw_h),
            .padding = R.all(0),
            .margin = .{ .h = 14 },
            .background = false,
            .role = .none,
        });
        const img_rs = img_box.data().contentRectScale();
        img_box.deinit();
        if (img_rs.r.w > 0 and img_rs.r.h > 0) {
            const corners = dvui.CornerRect.all(theme.cardRadius());
            const hero_bmp = if (manager) |mgr| mgr.heroImage(img_url) else null;
            if (hero_bmp) |pixels| {
                theme.surface.renderImage(.{
                    .pixelsPMA = .{
                        .rgba = @constCast(pixels[0..]),
                        .width = news_manager.hero_w,
                        .height = news_manager.hero_h,
                    },
                }, img_rs, .{ .corners = corners }) catch {};
            } else if (if (manager) |mgr| mgr.thumbnail(img_url) else null) |thumb_pixels| {
                theme.surface.renderImage(.{
                    .pixelsPMA = .{
                        .rgba = @constCast(thumb_pixels[0..]),
                        .width = news_manager.thumb_w,
                        .height = news_manager.thumb_h,
                    },
                }, img_rs, .{ .corners = corners }) catch {};
            } else {
                theme.surface.fill(img_rs, corners, .{ .color = theme.colors.sidebar });
            }
        }
    }

    // Meta row: category + date + Open in browser button
    {
        const meta = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .max_size_content = .width(0),
            .padding = R.all(0),
            .margin = .{ .h = 8 },
            .background = false,
        });
        defer meta.deinit();

        if (active.link_url) |url| {
            var open_btn: dvui.ButtonWidget = undefined;
            open_btn.init(@src(), .{ .draw_focus = false }, .{
                .tag = "news-reader-open-browser",
                .gravity_x = 1,
                .gravity_y = 0.5,
                .padding = .{ .x = 10, .w = 10, .y = 4, .h = 4 },
                .margin = .{ .x = 8 },
                .border = R.all(1),
                .corners = .all(theme.controlRadius()),
                .background = true,
                .color_fill = .{ .color = theme.colors.sidebar },
                .color_fill_hover = .{ .color = theme.colors.selected_surface },
                .color_fill_press = .{ .color = theme.colors.pressed_surface },
                .color_border = .{ .color = theme.colors.outline },
                .label = .{ .text = home_t.news_open_article },
            });
            open_btn.processEvents();
            theme.surface.buttonBackground(&open_btn);
            dvui.labelNoFmt(@src(), home_t.news_open_article, .{ .align_y = 0.5 }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.foreground },
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            const clicked = interactive and open_btn.clicked();
            open_btn.deinit();
            if (clicked) _ = dvui.openURL(.{ .url = url });
        }

        const meta_text = if (active.date.len > 0)
            fmt("{s}  ·  {s}", .{ active.category, active.date })
        else
            active.category;
        dvui.labelNoFmt(@src(), meta_text, .{ .ellipsize = true, .align_y = 0.5 }, .{
            .font = theme.captionFont(),
            .color_text = .{ .color = theme.colors.accent },
            .expand = .horizontal,
            .max_size_content = .width(0),
            .gravity_y = 0.5,
            .padding = R.all(0),
            .margin = R.all(0),
            .background = false,
        });
    }

    // Article title
    {
        const title_tl = dvui.textLayout(@src(), .{ .break_lines = true, .process_events_in_deinit = false }, .{
            .tag = "news-reader-title",
            .expand = .horizontal,
            .max_size_content = .width(0),
            .font = theme.titleFont(),
            .color_text = .{ .color = theme.colors.foreground },
            .padding = R.all(0),
            .margin = .{ .h = 10 },
            .background = false,
        });
        title_tl.addText(active.title, .{});
        title_tl.deinit();
    }

    // Divider
    {
        const div = dvui.box(@src(), .{}, .{
            .expand = .horizontal,
            .min_size_content = .{ .h = 1 },
            .max_size_content = .height(1),
            .padding = R.all(0),
            .margin = .{ .h = 12 },
            .background = true,
            .color_fill = .{ .color = theme.colors.outline },
            .role = .none,
        });
        div.deinit();
    }

    // Article body
    if (active.content_url) |content_url| {
        const art: news_manager.ArticleSnapshot = if (manager) |mgr| mgr.article(content_url) else .{};
        switch (art.phase) {
            .idle, .loading => {
                if (active.summary.len > 0) {
                    drawParagraph(@src(), 0, active.summary, theme.colors.muted);
                }
                dvui.labelNoFmt(@src(), home_t.news_loading_article, .{}, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = theme.colors.muted },
                    .padding = .{ .y = 8 },
                    .margin = R.all(0),
                    .background = false,
                });
            },
            .failed => {
                if (active.summary.len > 0) {
                    drawParagraph(@src(), 0, active.summary, theme.colors.foreground);
                }
                var retry_btn: dvui.ButtonWidget = undefined;
                retry_btn.init(@src(), .{ .draw_focus = false }, .{
                    .padding = .{ .x = 12, .w = 12, .y = 6, .h = 6 },
                    .margin = .{ .y = 8 },
                    .border = R.all(1),
                    .corners = .all(theme.controlRadius()),
                    .background = true,
                    .color_fill = .{ .color = theme.colors.sidebar },
                    .color_fill_hover = .{ .color = theme.colors.selected_surface },
                    .color_fill_press = .{ .color = theme.colors.pressed_surface },
                    .color_border = .{ .color = theme.colors.outline },
                    .label = .{ .text = home_t.news_failed },
                });
                retry_btn.processEvents();
                theme.surface.buttonBackground(&retry_btn);
                dvui.labelNoFmt(@src(), home_t.news_failed, .{}, .{
                    .font = theme.captionFont(),
                    .color_text = .{ .color = theme.colors.muted },
                    .padding = R.all(0),
                    .margin = R.all(0),
                    .background = false,
                });
                const clicked = interactive and retry_btn.clicked();
                retry_btn.deinit();
                if (clicked) {
                    if (manager) |mgr| mgr.retryArticle(content_url);
                }
            },
            .ready => {
                if (art.blocks.len == 0 and active.summary.len > 0) {
                    drawParagraph(@src(), 0, active.summary, theme.colors.foreground);
                } else {
                    for (art.blocks, 0..) |block, idx| {
                        drawBlock(block, idx, interactive);
                    }
                }
            },
        }
    } else if (active.summary.len > 0) {
        drawParagraph(@src(), 0, active.summary, theme.colors.foreground);
    }
}

fn drawParagraph(src: std.builtin.SourceLocation, id_extra: usize, text: []const u8, color: dvui.Color) void {
    const tl = dvui.textLayout(src, .{ .break_lines = true, .process_events_in_deinit = false }, .{
        .id_extra = id_extra,
        .expand = .horizontal,
        .max_size_content = .width(0),
        .font = theme.bodyFont(),
        .color_text = .{ .color = color },
        .padding = R.all(0),
        .margin = .{ .h = 8 },
        .background = false,
    });
    tl.addText(text, .{});
    tl.deinit();
}

fn drawBlock(block: news_manager.Block, idx: usize, interactive: bool) void {
    switch (block.kind) {
        .heading1 => {
            const tl = dvui.textLayout(@src(), .{ .break_lines = true, .process_events_in_deinit = false }, .{
                .id_extra = idx,
                .expand = .horizontal,
                .max_size_content = .width(0),
                .font = theme.headingFont(),
                .color_text = .{ .color = theme.colors.foreground },
                .padding = R.all(0),
                .margin = .{ .y = if (idx == 0) 0 else 12, .h = 6 },
                .background = false,
            });
            tl.addText(block.text, .{});
            tl.deinit();
        },
        .heading2 => {
            const tl = dvui.textLayout(@src(), .{ .break_lines = true, .process_events_in_deinit = false }, .{
                .id_extra = idx,
                .expand = .horizontal,
                .max_size_content = .width(0),
                .font = theme.headingFont(),
                .color_text = .{ .color = theme.colors.accent },
                .padding = R.all(0),
                .margin = .{ .y = if (idx == 0) 0 else 10, .h = 5 },
                .background = false,
            });
            tl.addText(block.text, .{});
            tl.deinit();
        },
        .heading3 => {
            const tl = dvui.textLayout(@src(), .{ .break_lines = true, .process_events_in_deinit = false }, .{
                .id_extra = idx,
                .expand = .horizontal,
                .max_size_content = .width(0),
                .font = theme.bodyFont(),
                .color_text = .{ .color = theme.colors.accent },
                .padding = R.all(0),
                .margin = .{ .y = if (idx == 0) 0 else 8, .h = 4 },
                .background = false,
            });
            tl.addText(block.text, .{});
            tl.deinit();
        },
        .paragraph => {
            drawParagraph(@src(), idx, block.text, theme.colors.foreground);
        },
        .bullet => {
            const indent_px: f32 = @as(f32, @floatFromInt(@min(block.indent, 4))) * 16.0;
            const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .id_extra = idx,
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = R.all(0),
                .margin = .{ .x = indent_px, .h = 5 },
                .background = false,
            });
            defer row.deinit();

            dvui.labelNoFmt(@src(), "•", .{}, .{
                .font = theme.bodyFont(),
                .color_text = .{ .color = theme.colors.accent },
                .padding = R.all(0),
                .margin = .{ .w = 8 },
                .background = false,
            });

            const tl = dvui.textLayout(@src(), .{ .break_lines = true, .process_events_in_deinit = false }, .{
                .id_extra = idx,
                .expand = .horizontal,
                .max_size_content = .width(0),
                .font = theme.bodyFont(),
                .color_text = .{ .color = theme.colors.foreground },
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            tl.addText(block.text, .{});
            tl.deinit();
        },
        .quote => {
            const qbox = theme.surface.box(@src(), .{ .dir = .horizontal }, .{
                .id_extra = idx,
                .expand = .horizontal,
                .max_size_content = .width(0),
                .padding = .{ .x = 10, .w = 10, .y = 8, .h = 8 },
                .margin = .{ .y = 4, .h = 8 },
                .corners = .all(theme.controlRadius()),
                .background = true,
                .color_fill = .{ .color = theme.colors.sidebar },
            });
            defer qbox.deinit();

            const bar = theme.surface.box(@src(), .{}, .{
                .expand = .vertical,
                .min_size_content = .{ .w = 3 },
                .max_size_content = .width(3),
                .padding = R.all(0),
                .margin = .{ .w = 10 },
                .corners = .all(2),
                .background = true,
                .color_fill = .{ .color = theme.colors.accent },
                .role = .none,
            });
            bar.deinit();

            const tl = dvui.textLayout(@src(), .{ .break_lines = true, .process_events_in_deinit = false }, .{
                .id_extra = idx,
                .expand = .horizontal,
                .max_size_content = .width(0),
                .font = theme.bodyFont(),
                .color_text = .{ .color = theme.colors.muted },
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            tl.addText(block.text, .{});
            tl.deinit();
        },
        .divider => {
            const div = dvui.box(@src(), .{}, .{
                .id_extra = idx,
                .expand = .horizontal,
                .min_size_content = .{ .h = 1 },
                .max_size_content = .height(1),
                .padding = R.all(0),
                .margin = .{ .y = 6, .h = 10 },
                .background = true,
                .color_fill = .{ .color = theme.colors.outline },
                .role = .none,
            });
            div.deinit();
        },
    }

    if (block.link_url) |url| {
        if (block.kind == .paragraph or block.kind == .bullet) {
            const link_indent: f32 = if (block.kind == .bullet)
                16.0 + @as(f32, @floatFromInt(@min(block.indent, 4))) * 16.0
            else
                0.0;
            var link_btn: dvui.ButtonWidget = undefined;
            link_btn.init(@src(), .{ .draw_focus = false }, .{
                .id_extra = idx,
                .padding = .{ .x = 6, .w = 6, .y = 2, .h = 2 },
                .margin = .{ .x = link_indent, .h = 6 },
                .border = R.all(0),
                .corners = .all(theme.controlRadius()),
                .background = false,
                .color_fill_hover = .{ .color = theme.colors.selected_surface },
                .color_fill_press = .{ .color = theme.colors.pressed_surface },
                .label = .{ .text = url },
            });
            link_btn.processEvents();
            dvui.labelNoFmt(@src(), url, .{ .ellipsize = true }, .{
                .font = theme.captionFont(),
                .color_text = .{ .color = theme.colors.accent },
                .max_size_content = .width(420),
                .padding = R.all(0),
                .margin = R.all(0),
                .background = false,
            });
            const clicked = interactive and link_btn.clicked();
            link_btn.deinit();
            if (clicked) _ = dvui.openURL(.{ .url = url });
        }
    }
}
