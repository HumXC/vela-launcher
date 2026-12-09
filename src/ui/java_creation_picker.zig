//! Shared Java runtime selector for ordinary instance and modpack creation confirm steps.
const std = @import("std");
const dvui = @import("dvui");
const theme = @import("theme.zig");
const components = @import("components.zig");
const java_manager = @import("../application/java_manager.zig");
const java_runtime = @import("../core/java_runtime.zig");
const java_download = @import("../core/java_download.zig");
const creation = @import("../application/instance_creation_controller.zig");
const preview_types = @import("../application/version_preview_types.zig");
const R = dvui.Rect;
const fmt = components.fmt;

pub const Resolution = struct {
    java_path: ?[]const u8 = null,
    policy: creation.JavaPolicy = .auto,
};

pub fn previewMajor(preview: preview_types.Snapshot, minecraft_version: ?[]const u8) ?u32 {
    const target = minecraft_version orelse return null;
    const version = preview.version orelse return null;
    if (!std.mem.eql(u8, version, target)) return null;
    return preview.java_major;
}

pub fn recommendedMajor(required: u32) ?u8 {
    for (java_download.majors) |major| {
        if (major >= required) return major;
    }
    return null;
}

pub fn autoLocalRuntime(required: u32, registered: []const java_manager.Runtime) ?java_manager.Runtime {
    const host = java_runtime.host();
    for (registered) |runtime| {
        if (java_manager.compatible(runtime.major, required) and runtime.architecture == host) return runtime;
    }
    return null;
}

fn isCompatibleLocal(runtime: java_manager.Runtime, required: u32) bool {
    return runtime.architecture == java_runtime.host() and runtime.major >= required;
}

pub const State = struct {
    kind: Kind = .auto,
    local_path: [4096]u8 = @splat(0),
    local_len: usize = 0,
    download_major: u8 = 0,
    user_selected: bool = false,
    last_required_major: ?u32 = null,

    pub const Kind = enum { auto, local, download, skip };

    pub fn localPath(self: *const State) []const u8 {
        return self.local_path[0..self.local_len];
    }

    pub fn selectAuto(self: *State) void {
        self.kind = .auto;
        self.local_len = 0;
        self.download_major = 0;
        self.user_selected = true;
    }

    pub fn selectLocal(self: *State, path: []const u8) void {
        if (path.len > self.local_path.len) return;
        @memcpy(self.local_path[0..path.len], path);
        self.local_len = path.len;
        self.kind = .local;
        self.download_major = 0;
        self.user_selected = true;
    }

    pub fn selectDownload(self: *State, major: u8) void {
        self.kind = .download;
        self.local_len = 0;
        self.download_major = major;
        self.user_selected = true;
    }

    pub fn selectSkip(self: *State) void {
        self.kind = .skip;
        self.local_len = 0;
        self.download_major = 0;
        self.user_selected = true;
    }

    pub fn resolution(self: *const State) Resolution {
        return switch (self.kind) {
            .auto => .{ .java_path = null, .policy = .auto },
            .local => .{ .java_path = if (self.local_len > 0) self.localPath() else null, .policy = .auto },
            .download => if (self.download_major > 0)
                .{ .java_path = null, .policy = .{ .download = self.download_major } }
            else
                .{ .java_path = null, .policy = .auto },
            .skip => .{ .java_path = null, .policy = .skip },
        };
    }

    pub fn confirmButtonLabel(self: *const State, buf: []u8) []const u8 {
        if (self.kind == .download and self.download_major > 0) {
            return std.fmt.bufPrint(buf, "安装 Java {d} 并创建实例", .{self.download_major}) catch "创建实例";
        }
        return "创建实例";
    }

    pub fn sync(self: *State, required_major: ?u32, registered: []const java_manager.Runtime) void {
        const req = required_major orelse {
            if (!self.user_selected) {
                self.kind = .auto;
                self.local_len = 0;
                self.download_major = 0;
            }
            return;
        };
        if (self.last_required_major == null or self.last_required_major.? != req) {
            self.last_required_major = req;
            self.user_selected = false;
        }
        const auto_local = autoLocalRuntime(req, registered);
        const rec = recommendedMajor(req);
        if (self.user_selected) {
            const still_valid = switch (self.kind) {
                .auto => auto_local != null,
                .local => blk: {
                    if (self.local_len == 0) break :blk false;
                    const path = self.localPath();
                    for (registered) |runtime| {
                        if (isCompatibleLocal(runtime, req) and std.mem.eql(u8, runtime.path, path)) break :blk true;
                    }
                    break :blk false;
                },
                .download => self.download_major >= req and java_download.supported(.azul, self.download_major),
                .skip => auto_local == null,
            };
            if (!still_valid) self.user_selected = false;
        }
        if (!self.user_selected) {
            self.local_len = 0;
            if (auto_local != null) {
                self.kind = .auto;
                self.download_major = 0;
            } else if (rec) |major| {
                self.kind = .download;
                self.download_major = major;
            } else {
                self.kind = .skip;
                self.download_major = 0;
            }
        }
    }
};

fn downloadLabel(major: u8, recommended: ?u8) []const u8 {
    if (recommended != null and major == recommended.?) {
        return fmt("下载并安装 Java {d}（推荐）", .{major});
    }
    return fmt("下载并安装 Java {d}", .{major});
}

fn localLabel(runtime: java_manager.Runtime) []const u8 {
    var buf: [64]u8 = undefined;
    return fmt("{s}", .{java_runtime.displayName(&buf, runtime.vendor, runtime.major)});
}

fn computeSelection(state: *const State, req: u32, registered: []const java_manager.Runtime, auto_local: ?java_manager.Runtime, rec: ?u8) struct { index: ?usize, label: []const u8 } {
    var idx: usize = 0;
    if (auto_local) |local| {
        const auto_text = fmt("自动选择（Java {d} · 已安装）", .{local.major});
        if (state.kind == .auto) return .{ .index = idx, .label = auto_text };
        idx += 1;
        for (registered) |runtime| {
            if (!isCompatibleLocal(runtime, req)) continue;
            if (state.kind == .local and std.mem.eql(u8, runtime.path, state.localPath())) {
                return .{ .index = idx, .label = localLabel(runtime) };
            }
            idx += 1;
        }
        for (java_download.majors) |major| {
            if (major < req) continue;
            if (state.kind == .download and state.download_major == major) {
                return .{ .index = idx, .label = downloadLabel(major, rec) };
            }
            idx += 1;
        }
        return .{ .index = 0, .label = auto_text };
    }
    for (java_download.majors) |major| {
        if (major < req) continue;
        if (state.kind == .download and state.download_major == major) {
            return .{ .index = idx, .label = downloadLabel(major, rec) };
        }
        idx += 1;
    }
    for (registered) |runtime| {
        if (!isCompatibleLocal(runtime, req)) continue;
        if (state.kind == .local and std.mem.eql(u8, runtime.path, state.localPath())) {
            return .{ .index = idx, .label = localLabel(runtime) };
        }
        idx += 1;
    }
    if (state.kind == .skip) return .{ .index = idx, .label = "不安装" };
    return .{ .index = null, .label = "自动选择" };
}

pub fn draw(
    src: std.builtin.SourceLocation,
    state: *State,
    preview: preview_types.Snapshot,
    minecraft_version: ?[]const u8,
    registered: []const java_manager.Runtime,
    enabled: bool,
    tag_prefix: []const u8,
) void {
    const req_opt = previewMajor(preview, minecraft_version);
    state.sync(req_opt, registered);

    const card = components.bentoPanel(src, .{
        .tag = fmt("{s}-java-card", .{tag_prefix}),
        .expand = .horizontal,
        .padding = .{ .x = theme.spacing.panel_padding, .w = theme.spacing.panel_padding, .y = theme.spacing.panel_compact_padding, .h = theme.spacing.panel_compact_padding },
        .margin = .{ .h = theme.spacing.group_gap },
    });
    defer card.deinit();

    components.fieldLabel(@src(), "Java 运行时");
    const control_options = theme.controlOptions(theme.bodyFont().lineHeight());

    if (req_opt == null) {
        var control: dvui.ButtonWidget = undefined;
        control.init(@src(), .{ .grayed = true, .draw_focus = false }, control_options.override(.{
            .tag = fmt("{s}-java-picker", .{tag_prefix}),
            .label = .{ .text = "Java 运行时" },
            .expand = .horizontal,
            .max_size_content = .width(0),
            .role = .combo_box,
            .tab_index = 0,
            .margin = R.all(0),
        }));
        defer control.deinit();
        components.buttonState(&control, false, false);
        dvui.labelNoFmt(@src(), "自动选择", .{}, control.style().override(.{ .font = theme.bodyFont(), .color_text = .{ .color = theme.colors.muted }, .padding = R.all(0), .margin = .{ .w = theme.spacing.row_gap }, .gravity_y = 0.5, .expand = .horizontal, .background = false }));
        dvui.icon(@src(), "dropdown_triangle", dvui.entypo.chevron_small_down, .{}, control.style().override(.{ .gravity_x = 1, .gravity_y = 0.5, .padding = R.all(0), .margin = R.all(0), .role = .none, .background = false }));
        const preview_matches = if (preview.version) |v| minecraft_version != null and std.mem.eql(u8, v, minecraft_version.?) else false;
        components.hint(@src(), if (preview_matches and preview.phase == .failed) "目标 Java 版本暂时无法读取，将自动选择兼容版本。" else "正在读取目标 Java 版本…");
        return;
    }

    const req = req_opt.?;
    const auto_local = autoLocalRuntime(req, registered);
    const rec = recommendedMajor(req);
    const selection = computeSelection(state, req, registered, auto_local, rec);

    if (enabled) {
        const ChoiceAction = union(enum) {
            auto,
            local: []const u8,
            download: u8,
            skip,
        };
        const arena = dvui.currentWindow().arena();
        const max_entries = registered.len + java_download.majors.len + 2;
        var labels_slice: []const []const u8 = &.{};
        var actions_slice: []const ChoiceAction = &.{};
        if (arena.alloc([]const u8, max_entries)) |labels_buf| {
            if (arena.alloc(ChoiceAction, max_entries)) |actions_buf| {
                var count: usize = 0;
                if (auto_local) |local| {
                    labels_buf[count] = fmt("自动选择（Java {d} · 已安装）", .{local.major});
                    actions_buf[count] = .auto;
                    count += 1;
                    for (registered) |runtime| {
                        if (!isCompatibleLocal(runtime, req)) continue;
                        labels_buf[count] = localLabel(runtime);
                        actions_buf[count] = .{ .local = runtime.path };
                        count += 1;
                    }
                    for (java_download.majors) |major| {
                        if (major < req) continue;
                        labels_buf[count] = downloadLabel(major, rec);
                        actions_buf[count] = .{ .download = major };
                        count += 1;
                    }
                } else {
                    for (java_download.majors) |major| {
                        if (major < req) continue;
                        labels_buf[count] = downloadLabel(major, rec);
                        actions_buf[count] = .{ .download = major };
                        count += 1;
                    }
                    for (registered) |runtime| {
                        if (!isCompatibleLocal(runtime, req)) continue;
                        labels_buf[count] = localLabel(runtime);
                        actions_buf[count] = .{ .local = runtime.path };
                        count += 1;
                    }
                    labels_buf[count] = "不安装";
                    actions_buf[count] = .skip;
                    count += 1;
                }
                labels_slice = labels_buf[0..count];
                actions_slice = actions_buf[0..count];
            } else |_| {}
        } else |_| {}
        var selected: ?usize = selection.index;
        if (components.dropdown(@src(), "Java 运行时", labels_slice, .{ .choice_nullable = &selected }, .{ .placeholder = selection.label }, control_options.override(.{
            .tag = fmt("{s}-java-picker", .{tag_prefix}),
            .label = .{ .text = "Java 运行时" },
            .expand = .horizontal,
            .max_size_content = .width(0),
            .margin = R.all(0),
        }))) {
            if (selected) |idx| {
                if (idx < actions_slice.len) {
                    switch (actions_slice[idx]) {
                        .auto => state.selectAuto(),
                        .local => |path| state.selectLocal(path),
                        .download => |major| state.selectDownload(major),
                        .skip => state.selectSkip(),
                    }
                }
            }
        }
    } else {
        var control: dvui.ButtonWidget = undefined;
        control.init(@src(), .{ .grayed = true, .draw_focus = false }, control_options.override(.{
            .tag = fmt("{s}-java-picker", .{tag_prefix}),
            .label = .{ .text = "Java 运行时" },
            .expand = .horizontal,
            .max_size_content = .width(0),
            .role = .combo_box,
            .tab_index = 0,
            .margin = R.all(0),
        }));
        defer control.deinit();
        components.buttonState(&control, false, false);
        dvui.labelNoFmt(@src(), selection.label, .{}, control.style().override(.{ .font = theme.bodyFont(), .color_text = .{ .color = theme.colors.muted }, .padding = R.all(0), .margin = .{ .w = theme.spacing.row_gap }, .gravity_y = 0.5, .expand = .horizontal, .background = false }));
        dvui.icon(@src(), "dropdown_triangle", dvui.entypo.chevron_small_down, .{}, control.style().override(.{ .gravity_x = 1, .gravity_y = 0.5, .padding = R.all(0), .margin = R.all(0), .role = .none, .background = false }));
    }

}

test "java creation picker defaults to auto when compatible local runtime exists" {
    const host = java_runtime.host();
    const runtimes = [_]java_manager.Runtime{
        .{ .path = "/opt/jdk21/bin/java", .major = 21, .vendor = "Azul", .architecture = host },
    };
    var state: State = .{};
    state.sync(21, &runtimes);
    try std.testing.expectEqual(State.Kind.auto, state.kind);
    const res = state.resolution();
    try std.testing.expect(res.java_path == null);
    try std.testing.expectEqual(creation.JavaPolicy.auto, res.policy);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("创建实例", state.confirmButtonLabel(&buf));
}

test "java creation picker defaults to recommended download when no compatible local runtime exists" {
    const host = java_runtime.host();
    const runtimes = [_]java_manager.Runtime{
        .{ .path = "/opt/jdk17/bin/java", .major = 17, .vendor = "Azul", .architecture = host },
    };
    var state: State = .{};
    state.sync(21, &runtimes);
    try std.testing.expectEqual(State.Kind.download, state.kind);
    try std.testing.expectEqual(@as(u8, 21), state.download_major);
    const res = state.resolution();
    try std.testing.expect(res.java_path == null);
    try std.testing.expectEqual(creation.JavaPolicy{ .download = 21 }, res.policy);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("安装 Java 21 并创建实例", state.confirmButtonLabel(&buf));

    state.selectSkip();
    state.sync(21, &runtimes);
    try std.testing.expectEqual(State.Kind.skip, state.kind);
    try std.testing.expectEqual(creation.JavaPolicy.skip, state.resolution().policy);
    try std.testing.expectEqualStrings("创建实例", state.confirmButtonLabel(&buf));
}

test "java creation picker switches confirm label when user manually picks a download" {
    const host = java_runtime.host();
    const runtimes = [_]java_manager.Runtime{
        .{ .path = "/opt/jdk21/bin/java", .major = 21, .vendor = "Azul", .architecture = host },
    };
    var state: State = .{};
    state.sync(21, &runtimes);
    state.selectDownload(25);
    state.sync(21, &runtimes);
    try std.testing.expectEqual(State.Kind.download, state.kind);
    try std.testing.expectEqual(creation.JavaPolicy{ .download = 25 }, state.resolution().policy);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("安装 Java 25 并创建实例", state.confirmButtonLabel(&buf));

    // Changing required major resets default selection cleanly.
    state.sync(17, &runtimes);
    try std.testing.expectEqual(State.Kind.download, state.kind);
    try std.testing.expectEqual(@as(u8, 17), state.download_major);
}
