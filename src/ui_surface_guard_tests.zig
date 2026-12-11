//! Static guardrails ensuring UI surfaces route rounded fills and borders
//! through `src/ui/surface.zig` / `src/ui/theme.zig` instead of DVUI's native
//! non-anti-aliased primitives or double-drawn outlines.
const std = @import("std");

const Violation = struct {
    path: []const u8,
    line: usize,
    rule: []const u8,
    detail: []const u8,
};

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn lineNumberAt(src: []const u8, offset: usize) usize {
    var line: usize = 1;
    for (src[0..offset]) |c| {
        if (c == '\n') line += 1;
    }
    return line;
}

/// Returns a copy of `src` with comments and string literals blanked to spaces
/// (preserving newlines so byte offsets and line numbers stay identical).
fn stripCommentsAndStrings(alloc: std.mem.Allocator, src: []const u8) ![]u8 {
    var out = try alloc.dupe(u8, src);
    var i: usize = 0;
    while (i < out.len) {
        if (out[i] == '/' and i + 1 < out.len and out[i + 1] == '/') {
            while (i < out.len and out[i] != '\n') : (i += 1) out[i] = ' ';
            continue;
        }
        if (out[i] == '"') {
            out[i] = ' ';
            i += 1;
            while (i < out.len) : (i += 1) {
                const c = out[i];
                if (c != '\n') out[i] = ' ';
                if (c == '\\' and i + 1 < out.len) {
                    i += 1;
                    if (out[i] != '\n') out[i] = ' ';
                    continue;
                }
                if (c == '"') {
                    i += 1;
                    break;
                }
            }
            continue;
        }
        if (out[i] == '\'' and i + 2 < out.len) {
            out[i] = ' ';
            i += 1;
            if (out[i] == '\\' and i + 1 < out.len) {
                if (out[i] != '\n') out[i] = ' ';
                i += 1;
            }
            while (i < out.len) : (i += 1) {
                const c = out[i];
                if (c != '\n') out[i] = ' ';
                if (c == '\'') {
                    i += 1;
                    break;
                }
            }
            continue;
        }
        i += 1;
    }
    return out;
}

/// Given `open_paren` pointing at '(', returns the index of its matching ')'.
fn findMatchingParen(code: []const u8, open_paren: usize) ?usize {
    var depth: usize = 0;
    var i = open_paren;
    while (i < code.len) : (i += 1) {
        if (code[i] == '(') {
            depth += 1;
        } else if (code[i] == ')') {
            if (depth == 0) return null;
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

/// Checks whether a `.border = ...` assignment inside `args` sets a non-zero border.
fn hasNonZeroBorder(args: []const u8) bool {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, args, pos, ".border")) |idx| {
        pos = idx + ".border".len;
        if (idx > 0 and isIdentChar(args[idx - 1])) continue;
        var j = pos;
        while (j < args.len and std.ascii.isWhitespace(args[j])) : (j += 1) {}
        if (j >= args.len or args[j] != '=') continue;
        j += 1;
        while (j < args.len and std.ascii.isWhitespace(args[j])) : (j += 1) {}
        const tail = args[j..];
        if (std.mem.startsWith(u8, tail, ".all(0)") or
            std.mem.startsWith(u8, tail, "R.all(0)") or
            std.mem.startsWith(u8, tail, "dvui.Rect.all(0)") or
            std.mem.startsWith(u8, tail, ".{}"))
        {
            continue;
        }
        return true;
    }
    return false;
}

/// Checks whether `args` enables `.background = true` alongside a non-zero `.corners = ...`.
fn hasRoundedBackground(args: []const u8) bool {
    var has_bg_true = false;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, args, pos, ".background")) |idx| {
        pos = idx + ".background".len;
        if (idx > 0 and isIdentChar(args[idx - 1])) continue;
        var j = pos;
        while (j < args.len and std.ascii.isWhitespace(args[j])) : (j += 1) {}
        if (j >= args.len or args[j] != '=') continue;
        j += 1;
        while (j < args.len and std.ascii.isWhitespace(args[j])) : (j += 1) {}
        if (std.mem.startsWith(u8, args[j..], "true")) {
            has_bg_true = true;
            break;
        }
    }
    if (!has_bg_true) return false;

    pos = 0;
    while (std.mem.indexOfPos(u8, args, pos, ".corners")) |idx| {
        pos = idx + ".corners".len;
        if (idx > 0 and isIdentChar(args[idx - 1])) continue;
        var j = pos;
        while (j < args.len and std.ascii.isWhitespace(args[j])) : (j += 1) {}
        if (j >= args.len or args[j] != '=') continue;
        j += 1;
        while (j < args.len and std.ascii.isWhitespace(args[j])) : (j += 1) {}
        const tail = args[j..];
        if (std.mem.startsWith(u8, tail, ".all(0)") or
            std.mem.startsWith(u8, tail, "dvui.CornerRect.all(0)") or
            std.mem.startsWith(u8, tail, ".{}"))
        {
            continue;
        }
        return true;
    }
    return false;
}

fn checkFile(alloc: std.mem.Allocator, rel_path: []const u8, raw: []const u8, violations: *std.ArrayList(Violation)) !void {
    const code = try stripCommentsAndStrings(alloc, raw);
    defer alloc.free(code);

    const is_surface = std.mem.endsWith(u8, rel_path, "surface.zig");

    // Rule 1: No raw widget `.drawBackground(` outside `surface.zig`
    // (excluding `appearance_view.drawBackground(` which renders the root wallpaper).
    if (!is_surface) {
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, code, pos, ".drawBackground(")) |idx| {
            pos = idx + ".drawBackground(".len;
            const prefix = code[0..idx];
            if (std.mem.endsWith(u8, prefix, "appearance_view")) continue;
            try violations.append(alloc, .{
                .path = try alloc.dupe(u8, rel_path),
                .line = lineNumberAt(code, idx),
                .rule = "no-raw-drawBackground",
                .detail = "Use theme.surface.buttonBackground / buttonFill or theme.floatingPanelBackgroundCached instead of widget.drawBackground()",
            });
        }
    }

    // Rule 2: No `dvui.box(` with a non-zero border or rounded background.
    {
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, code, pos, "dvui.box(")) |idx| {
            const open = idx + "dvui.box".len;
            pos = open + 1;
            const close = findMatchingParen(code, open) orelse continue;
            const args = code[open + 1 .. close];
            if (hasNonZeroBorder(args)) {
                try violations.append(alloc, .{
                    .path = try alloc.dupe(u8, rel_path),
                    .line = lineNumberAt(code, idx),
                    .rule = "no-bordered-dvui-box",
                    .detail = "Use theme.surface.box (solid) or theme.panel (blurred) instead of dvui.box with a border",
                });
            } else if (hasRoundedBackground(args)) {
                try violations.append(alloc, .{
                    .path = try alloc.dupe(u8, rel_path),
                    .line = lineNumberAt(code, idx),
                    .rule = "no-rounded-dvui-box",
                    .detail = "Use theme.surface.box (solid) or theme.panel (blurred) instead of dvui.box with background=true and corners",
                });
            }
        }
    }

    // Rule 3: No `dvui.labelNoFmt(` or `scrollArea(` with a non-zero border.
    for ([_][]const u8{ "dvui.labelNoFmt(", "dvui.scrollArea(", "components.scrollArea(" }) |needle| {
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, code, pos, needle)) |idx| {
            const open = idx + needle.len - 1;
            pos = open + 1;
            const close = findMatchingParen(code, open) orelse continue;
            const args = code[open + 1 .. close];
            if (hasNonZeroBorder(args)) {
                try violations.append(alloc, .{
                    .path = try alloc.dupe(u8, rel_path),
                    .line = lineNumberAt(code, idx),
                    .rule = "no-native-widget-border",
                    .detail = "Wrap bordered labels/scrollAreas in theme.surface.box or theme.panel instead of setting .border directly",
                });
            }
        }
    }

    // Rule 4: Do not pair `buttonBackground(&x)` with `drawCardOutline(x.data(), ...)` (double outline).
    {
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, code, pos, "drawCardOutline(")) |idx| {
            const open = idx + "drawCardOutline".len;
            pos = open + 1;
            const close = findMatchingParen(code, open) orelse continue;
            const args = std.mem.trim(u8, code[open + 1 .. close], " \t\r\n");
            const dot_data = std.mem.indexOf(u8, args, ".data()") orelse continue;
            const widget_var = std.mem.trim(u8, args[0..dot_data], " \t\r\n");
            if (widget_var.len == 0) continue;

            const needle = try std.fmt.allocPrint(alloc, "buttonBackground(&{s}", .{widget_var});
            defer alloc.free(needle);
            // Scan backwards within the current file up to 3000 bytes before drawCardOutline.
            const window_start = if (idx > 3000) idx - 3000 else 0;
            if (std.mem.indexOf(u8, code[window_start..idx], needle) != null) {
                try violations.append(alloc, .{
                    .path = try alloc.dupe(u8, rel_path),
                    .line = lineNumberAt(code, idx),
                    .rule = "no-double-card-outline",
                    .detail = "Use theme.surface.buttonFill(&btn) instead of buttonBackground(&btn) when followed by theme.drawCardOutline",
                });
            }
        }
    }
}

fn scanDir(
    io: std.Io,
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    prefix: []const u8,
    scanned_files: *usize,
    violations: *std.ArrayList(Violation),
) !void {
    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        const rel_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ prefix, entry.name });
        defer alloc.free(rel_path);
        switch (entry.kind) {
            .directory => {
                const child = try dir.openDir(io, entry.name, .{ .iterate = true });
                defer child.close(io);
                try scanDir(io, alloc, child, rel_path, scanned_files, violations);
            },
            .file => {
                if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
                scanned_files.* += 1;
                const content = try dir.readFileAlloc(io, entry.name, alloc, .limited(4 * 1024 * 1024));
                defer alloc.free(content);
                try checkFile(alloc, rel_path, content, violations);
            },
            else => {},
        }
    }
}

test "ui files route rounded fills and borders through custom AA surface pipeline" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const ui_dir = try std.Io.Dir.cwd().openDir(io, "src/ui", .{ .iterate = true });
    defer ui_dir.close(io);

    var violations: std.ArrayList(Violation) = .empty;
    defer {
        for (violations.items) |v| alloc.free(v.path);
        violations.deinit(alloc);
    }

    var scanned_files: usize = 0;
    try scanDir(io, alloc, ui_dir, "src/ui", &scanned_files, &violations);

    try std.testing.expect(scanned_files > 10);

    if (violations.items.len > 0) {
        for (violations.items) |v| {
            std.debug.print("[{s}] {s}:{d}: {s}\n", .{ v.rule, v.path, v.line, v.detail });
        }
        return error.SurfaceGuardViolations;
    }
}
