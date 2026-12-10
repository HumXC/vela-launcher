const std = @import("std");
const dvui = @import("dvui");
const theme = @import("theme.zig");
const components = @import("components.zig");
const java_download = @import("../core/java_download.zig");
const java_download_controller = @import("../application/java_download_controller.zig");
const tasks = @import("../core/tasks.zig");
const task_view = @import("instance_task_view.zig");
const i18n = @import("i18n.zig");
const R = dvui.Rect;

const Command = union(enum) { start: java_download_controller.Request, cancel };

pub const Ui = struct {
    start_admitted: bool = false,
    vendor: java_download.Vendor = .azul,
    major: u8 = 21,
    failure: ?anyerror = null,
    pending: ?Command = null,
    cancel_requested: bool = false,

    pub fn init(a: std.mem.Allocator) Ui {
        _ = a;
        return .{};
    }

    pub fn deinit(self: *Ui) void {
        self.* = undefined;
    }

    fn queueStart(self: *Ui) void {
        if (self.pending != null) return;
        self.pending = .{ .start = .{ .vendor = self.vendor, .major = self.major } };
    }

    fn queueCancel(self: *Ui) void {
        self.pending = .cancel;
    }
};

/// Preserve the required game version when acquisition is opened from a chooser.
pub fn suggestMajor(ui: *Ui, required: u32) void {
    if (ui.pending != null or required > std.math.maxInt(u8)) return;
    const major: u8 = @intCast(required);
    if (!java_download.supported(.azul, major)) return;
    ui.major = major;
    if (!java_download.supported(ui.vendor, major)) ui.vendor = .azul;
}

const frameFmt = components.fmt;

fn gap(src: std.builtin.SourceLocation, height: f32) void {
    _ = dvui.spacer(src, .{ .min_size_content = .{ .h = height } });
}

fn text(src: std.builtin.SourceLocation, value: []const u8, muted: bool) void {
    const layout = dvui.textLayout(src, .{}, .{
        .expand = .horizontal,
        .max_size_content = .width(0),
        .padding = R.all(0),
        .margin = R.all(0),
        .font = if (muted) theme.captionFont() else theme.bodyFont(),
        .color_text = if (muted) .{ .color = theme.colors.muted } else null,
        .background = false,
    });
    defer layout.deinit();
    layout.addText(value, .{});
}

fn feedback(src: std.builtin.SourceLocation, value: []const u8, color: dvui.Color) void {
    const layout = dvui.textLayout(src, .{}, .{
        .expand = .horizontal,
        .max_size_content = .width(0),
        .padding = R.all(0),
        .margin = .{ .y = theme.style.spacing.row_gap },
        .font = theme.bodyFont(),
        .color_text = .{ .color = color },
        .background = false,
    });
    defer layout.deinit();
    layout.addText(value, .{});
}

fn vendorName(vendor: java_download.Vendor) []const u8 {
    return switch (vendor) {
        .azul => "Azul Zulu CA",
        .microsoft => "Microsoft OpenJDK",
    };
}

fn lockedValue(src: std.builtin.SourceLocation, name: []const u8, value: []const u8, tag: []const u8) void {
    var buffer: [64]u8 = @splat(0);
    const length = @min(value.len, buffer.len - 1);
    @memcpy(buffer[0..length], value[0..length]);
    _ = components.entry(src, name, &buffer, .{ .enabled = false, .kind = .full, .gap_after = 0, .tag = tag });
}

fn selectors(ui: *Ui, locked: bool) void {
    const panel = components.formPanel(@src(), .{ .tag = "java-download-selectors" });
    defer panel.deinit();
    const fields = components.formRow(@src());
    defer fields.deinit();
    {
        const vendor = fields.cell(@src(), 0);
        defer vendor.deinit();
        components.fieldLabel(@src(), i18n.t().java.vendor);
        if (locked) {
            lockedValue(@src(), i18n.t().java.vendor, vendorName(ui.vendor), "java-download-vendor");
        } else {
            var vendor_index: usize = if (ui.vendor == .azul) 0 else 1;
            if (components.dropdown(@src(), i18n.t().java.vendor, &.{ "Azul Zulu CA", "Microsoft OpenJDK" }, .{ .choice = &vendor_index }, .{}, .{ .tag = "java-download-vendor", .margin = R.all(0) })) {
                ui.vendor = if (vendor_index == 0) .azul else .microsoft;
                if (!java_download.supported(ui.vendor, ui.major)) ui.major = 21;
            }
        }
    }
    {
        const major = fields.cell(@src(), 1);
        defer major.deinit();
        components.fieldLabel(@src(), i18n.t().java.version);
        if (locked) {
            lockedValue(@src(), i18n.t().java.version, frameFmt("Java {d}", .{ui.major}), "java-download-major");
        } else {
            const major_values = java_download.vendorMajors(ui.vendor);
            var labels: [java_download.majors.len][]const u8 = undefined;
            for (major_values, 0..) |value, i| labels[i] = frameFmt("Java {d}", .{value});
            var major_index: usize = 0;
            for (major_values, 0..) |value, i| {
                if (value == ui.major) {
                    major_index = i;
                    break;
                }
            }
            if (components.dropdown(@src(), i18n.t().java.version, labels[0..major_values.len], .{ .choice = &major_index }, .{}, .{ .tag = "java-download-major", .margin = R.all(0) })) ui.major = major_values[major_index];
        }
    }
}

fn stageName(stage: tasks.Stage) []const u8 {
    const j = i18n.t().java;
    return switch (stage) {
        .queued => j.stage_queued,
        .metadata => j.stage_metadata,
        .downloading => j.stage_downloading,
        .verifying => j.stage_verifying,
        .extracting => j.stage_extracting,
        .installing => j.stage_installing,
        .scanning => j.stage_scanning,
        .finalizing => j.stage_finalizing,
        .backing_up => j.stage_backing_up,
        .restoring => j.stage_restoring,
        .copying => j.stage_copying,
        .launching => j.stage_launching,
        .playing => j.stage_playing,
    };
}

fn progressFraction(progress: tasks.Progress) f32 {
    const total = progress.total orelse return 0;
    if (total == 0) return 0;
    return @as(f32, @floatFromInt(@min(progress.completed, total))) / @as(f32, @floatFromInt(total));
}

fn progressText(buffer: []u8, progress: tasks.Progress) ![]const u8 {
    const byte_progress = progress.stage == .downloading or progress.stage == .verifying;
    if (byte_progress) {
        var received_buffer: [48]u8 = undefined;
        var total_buffer: [48]u8 = undefined;
        const received = try task_view.formatBytes(&received_buffer, progress.completed);
        if (progress.total) |total| {
            return i18n.fmtBuf(buffer, i18n.t().java.progress_received_of, .{ .received = received, .total = try task_view.formatBytes(&total_buffer, total) });
        }
        return i18n.fmtBuf(buffer, i18n.t().java.progress_received_unknown, .{ .received = received });
    }
    if (progress.total) |total| return i18n.fmtBuf(buffer, i18n.t().java.progress_count_of, .{ .completed = progress.completed, .total = total });
    return i18n.fmtBuf(buffer, i18n.t().java.progress_count_unknown, .{ .completed = progress.completed });
}

fn speedText(buffer: []u8, phase: java_download_controller.Phase, stage: tasks.Stage, speed: f64, cancel_requested: bool) !?[]const u8 {
    if (phase != .running or stage != .downloading or cancel_requested) return null;
    var speed_buffer: [48]u8 = undefined;
    return try i18n.fmtBuf(buffer, i18n.t().java.speed_fmt, .{ .speed = try task_view.formatSpeed(&speed_buffer, speed, true) });
}

fn status(snapshot: java_download_controller.Snapshot, cancel_requested: bool) void {
    if (snapshot.request) |request| {
        text(@src(), frameFmt("{s} · Java {d}", .{ vendorName(request.vendor), request.major }), true);
        gap(@src(), theme.spacing.row_gap);
    }
    switch (snapshot.phase) {
        .idle => {},
        .running => {
            text(@src(), if (cancel_requested) i18n.t().java.canceling else stageName(snapshot.progress.stage), false);
            gap(@src(), theme.spacing.row_gap);
            dvui.progress(@src(), .{ .percent = progressFraction(snapshot.progress) }, .{ .expand = .horizontal, .min_size_content = .{ .h = theme.style.feedback.progress_height }, .margin = R.all(0) });
            gap(@src(), theme.spacing.row_gap);
            var progress_buffer: [160]u8 = undefined;
            text(@src(), progressText(&progress_buffer, snapshot.progress) catch "—", true);
            var speed_buffer: [80]u8 = undefined;
            if (speedText(&speed_buffer, snapshot.phase, snapshot.progress.stage, snapshot.bytes_per_second, cancel_requested) catch null) |speed| {
                text(@src(), speed, true);
            }
        },
        .complete => {
            if (snapshot.installed == null) feedback(@src(), i18n.t().java.complete_no_runtime, theme.colors.warning);
        },
        .canceled => text(@src(), i18n.t().java.download_canceled, true),
        .failed => {
            if (snapshot.failure) |err| {
                feedback(@src(), failureMessage(err), theme.colors.danger);
            } else {
                feedback(@src(), i18n.t().java.download_failed_retry, theme.colors.danger);
            }
        },
    }
    if (snapshot.release) |release| {
        gap(@src(), theme.spacing.row_gap);
        text(@src(), i18n.fmt(i18n.t().java.runtime_version_fmt, .{ .version = release.version }), true);
    }
    if (snapshot.installed) |installed| {
        gap(@src(), theme.spacing.card_gap);
        if (snapshot.probe_failure != null or installed.status == .unusable) {
            feedback(@src(), i18n.t().java.installed_unusable, theme.colors.warning);
        } else if (installed.status == .installed_unverified) {
            feedback(@src(), i18n.t().java.installed_unverified, theme.colors.warning);
        } else if (snapshot.registered) {
            text(@src(), i18n.t().java.installed_registered, false);
        } else {
            feedback(@src(), i18n.t().java.installed_unregistered, theme.colors.warning);
        }
        gap(@src(), theme.spacing.row_gap);
        text(@src(), i18n.t().java.kept_directory, true);
        text(@src(), installed.directory, true);
        gap(@src(), theme.spacing.row_gap);
        text(@src(), i18n.t().java.java_path, true);
        text(@src(), installed.java_path, true);
    }
    if (snapshot.probe_failure) |err| feedback(@src(), i18n.fmt(i18n.t().java.probe_failed_fmt, .{ .err = failureMessage(err) }), theme.colors.danger);
    if (snapshot.registration_failure) |err| feedback(@src(), i18n.fmt(i18n.t().java.registration_failed_fmt, .{ .err = failureMessage(err) }), theme.colors.danger);
}

/// Reset presentation admission before drawing any page. Navigation does not cancel work.
pub fn beginFrame(ui: *Ui) void {
    ui.start_admitted = false;
}

/// The owning Java page supplies mutation gates; task lifetime is independent of visibility.
pub fn drawInline(ui: *Ui, controller: *java_download_controller.Controller, enabled: bool) void {
    ui.start_admitted = enabled;
    drawBody(ui, controller, enabled);
}

pub const Action = enum { none, start, cancel };

/// Reserve the fixed footer; capture form values after its input is processed.
pub fn drawActions(ui: *Ui, controller: *java_download_controller.Controller, enabled: bool) Action {
    const snapshot = controller.snapshot();
    const platform_hint = if (controller.hostPlatform()) |platform| i18n.fmt(i18n.t().java.download_for_platform, .{
        .os = switch (platform.os) {
            .linux => "Linux",
            .windows => "Windows",
            .macos => "macOS",
        },
        .arch = switch (platform.arch) {
            .x64 => "x64",
            .aarch64 => "ARM64",
        },
    }) else |_| i18n.t().java.platform_unsupported;
    const busy = snapshot.phase == .running or ui.pending != null;
    const supported = if (controller.hostPlatform()) |_| true else |_| false;
    if (snapshot.phase == .running) {
        if (components.button(@src(), i18n.t().java.cancel_download, .{ .standalone = true, .enabled = enabled and !ui.cancel_requested, .gravity_x = 1, .placement = .footer, .tag = "java-download-cancel" })) return .cancel;
    } else if (components.button(@src(), i18n.t().java.download_java, .{ .standalone = true, .enabled = enabled and !busy and supported, .primary = true, .gravity_x = 1, .placement = .footer, .tag = "java-download-start", .tooltip = platform_hint })) return .start;
    return .none;
}

pub fn applyAction(ui: *Ui, action: Action) void {
    switch (action) {
        .none => {},
        .start => ui.queueStart(),
        .cancel => ui.queueCancel(),
    }
}

fn drawBody(ui: *Ui, controller: *java_download_controller.Controller, enabled: bool) void {
    const snapshot = controller.snapshot();
    if (snapshot.phase != .running) ui.cancel_requested = false;
    const busy = snapshot.phase == .running or ui.pending != null;
    selectors(ui, !enabled or busy);
    if (controller.hostPlatform()) |_| {} else |err| {
        feedback(@src(), i18n.fmt(i18n.t().java.platform_unsupported_fmt, .{ .err = failureMessage(err) }), theme.colors.warning);
    }
    if (ui.failure) |err| feedback(@src(), failureMessage(err), theme.colors.danger);
    status(snapshot, ui.cancel_requested);
}

fn failureMessage(err: anyerror) []const u8 {
    const shared = @import("error_text.zig");
    return switch (err) {
        error.UnsupportedRelease, error.UnsupportedPlatform => i18n.t().java.err_unsupported_release,
        error.JavaHidden => i18n.t().java.err_hidden,
        error.TooManyRuntimes => i18n.t().java.err_too_many_registered,
        error.InvalidJavaRuntime, error.InvalidJavaExecutable, error.InvalidJavaVersion => i18n.t().java.err_invalid_runtime,
        error.JavaArchitectureMismatch => i18n.t().java.err_arch_mismatch,
        else => shared.common(err) orelse shared.formatFallback(dvui.currentWindow().arena(), err),
    };
}

fn validateRequest(request: java_download_controller.Request) !void {
    if (!java_download.supported(request.vendor, request.major)) return error.UnsupportedRelease;
}

fn finishQueued(ui: *Ui, controller: anytype) void {
    const command = ui.pending orelse return;
    const admitted = ui.start_admitted;
    ui.start_admitted = false;
    ui.pending = null;
    switch (command) {
        .start => |request| {
            if (!admitted) return;
            ui.failure = null;
            validateRequest(request) catch |err| {
                ui.failure = err;
                return;
            };
            controller.start(request) catch |err| {
                ui.failure = err;
                return;
            };
            ui.cancel_requested = false;
        },
        .cancel => {
            controller.cancel();
            ui.cancel_requested = true;
        },
    }
}

// Call after the complete frame draw: snapshot strings are borrowed only above.
pub fn finish(ui: *Ui, controller: *java_download_controller.Controller) void {
    finishQueued(ui, controller);
}

const TestController = struct {
    starts: usize = 0,
    cancels: usize = 0,
    request: ?java_download_controller.Request = null,
    failure: ?anyerror = null,

    fn start(self: *TestController, request: java_download_controller.Request) !void {
        self.starts += 1;
        if (self.failure) |err| return err;
        self.request = request;
    }

    fn cancel(self: *TestController) void {
        self.cancels += 1;
    }
};

test "download queue owns scalar selection and finishes only once" {
    var ui = Ui.init(std.testing.allocator);
    defer ui.deinit();
    var controller: TestController = .{};
    ui.start_admitted = true;
    ui.queueStart();
    ui.vendor = .microsoft;
    ui.major = 17;
    try std.testing.expectEqual(@as(usize, 0), controller.starts);
    finishQueued(&ui, &controller);
    try std.testing.expectEqual(java_download.Vendor.azul, controller.request.?.vendor);
    try std.testing.expectEqual(@as(u8, 21), controller.request.?.major);
    finishQueued(&ui, &controller);
    try std.testing.expectEqual(@as(usize, 1), controller.starts);
    try std.testing.expect(ui.pending == null);
}

test "finish rejects unsupported Microsoft Java 8 without starting" {
    var ui = Ui.init(std.testing.allocator);
    defer ui.deinit();
    var controller: TestController = .{};
    ui.start_admitted = true;
    ui.vendor = .microsoft;
    ui.major = 8;
    ui.queueStart();
    finishQueued(&ui, &controller);
    try std.testing.expectEqual(@as(?anyerror, error.UnsupportedRelease), ui.failure);
    try std.testing.expectEqual(@as(usize, 0), controller.starts);
    try std.testing.expect(ui.pending == null);
}

test "explicit cancellation overrides inline start and stays deferred" {
    var ui = Ui.init(std.testing.allocator);
    defer ui.deinit();
    var controller: TestController = .{};
    ui.start_admitted = true;
    ui.queueStart();
    ui.queueCancel();
    try std.testing.expectEqual(@as(usize, 0), controller.cancels);
    finishQueued(&ui, &controller);
    try std.testing.expectEqual(@as(usize, 0), controller.starts);
    try std.testing.expectEqual(@as(usize, 1), controller.cancels);
    try std.testing.expect(ui.cancel_requested);
}

test "navigation rejects an unseen start without cancelling ongoing work" {
    var ui = Ui.init(std.testing.allocator);
    defer ui.deinit();
    var controller: TestController = .{};
    ui.start_admitted = true;
    ui.queueStart();
    finishQueued(&ui, &controller);
    try std.testing.expectEqual(@as(usize, 1), controller.starts);
    // An unseen acquisition view cannot admit another queued start.
    ui.queueStart();
    beginFrame(&ui);
    finishQueued(&ui, &controller);
    try std.testing.expectEqual(@as(usize, 1), controller.starts);
    try std.testing.expectEqual(@as(usize, 0), controller.cancels);
    try std.testing.expect(ui.pending == null);
}

test "inline start failure remains visible and retry needs fresh admission" {
    var ui = Ui.init(std.testing.allocator);
    defer ui.deinit();
    var controller: TestController = .{ .failure = error.Busy };
    ui.queueStart();
    finishQueued(&ui, &controller);
    try std.testing.expectEqual(@as(usize, 0), controller.starts);
    ui.start_admitted = true;
    ui.queueStart();
    finishQueued(&ui, &controller);
    try std.testing.expectEqual(@as(?anyerror, error.Busy), ui.failure);
    try std.testing.expect(ui.pending == null);
    controller.failure = null;
    ui.start_admitted = true;
    ui.queueStart();
    finishQueued(&ui, &controller);
    try std.testing.expect(ui.failure == null);
}

test "progress handles unknown zero and oversized totals" {
    try std.testing.expectEqual(@as(f32, 0), progressFraction(.{ .stage = .downloading, .completed = 4, .total = null }));
    try std.testing.expectEqual(@as(f32, 0), progressFraction(.{ .stage = .downloading, .completed = 4, .total = 0 }));
    try std.testing.expectEqual(@as(f32, 0.5), progressFraction(.{ .stage = .downloading, .completed = 4, .total = 8 }));
    try std.testing.expectEqual(@as(f32, 1), progressFraction(.{ .stage = .downloading, .completed = 10, .total = 8 }));
}

test "Java transfer captions format bytes without converting item progress" {
    var buffer: [160]u8 = undefined;
    try std.testing.expectEqualStrings("已接收 512 B / 1.0 KB", try progressText(&buffer, .{ .stage = .downloading, .completed = 512, .total = 1024 }));
    try std.testing.expectEqualStrings("已接收 10.0 MB / 100.0 MB", try progressText(&buffer, .{ .stage = .downloading, .completed = 10 * 1024 * 1024, .total = 100 * 1024 * 1024 }));
    try std.testing.expectEqualStrings("已接收 1.5 KB，总量未知", try progressText(&buffer, .{ .stage = .downloading, .completed = 1536, .total = null }));
    try std.testing.expectEqualStrings("已接收 0 B / 0 B", try progressText(&buffer, .{ .stage = .verifying, .completed = 0, .total = 0 }));
    try std.testing.expectEqualStrings("进度 2 / 8", try progressText(&buffer, .{ .stage = .extracting, .completed = 2, .total = 8 }));
    _ = try progressText(&buffer, .{ .stage = .downloading, .completed = std.math.maxInt(u64), .total = std.math.maxInt(u64) });
}

test "Java live speed appears only during uncanceled active downloads" {
    var buffer: [80]u8 = undefined;
    try std.testing.expectEqualStrings("速度：1.5 MB/s", (try speedText(&buffer, .running, .downloading, 1.5 * 1024 * 1024, false)).?);
    try std.testing.expectEqualStrings("速度：0 B/s", (try speedText(&buffer, .running, .downloading, 0, false)).?);
    for ([_]f64{ -1, std.math.nan(f64), std.math.inf(f64) }) |speed| {
        try std.testing.expectEqualStrings("速度：—", (try speedText(&buffer, .running, .downloading, speed, false)).?);
    }
    try std.testing.expect(try speedText(&buffer, .running, .downloading, 1024, true) == null);
    for ([_]java_download_controller.Phase{ .idle, .complete, .failed, .canceled }) |phase| {
        try std.testing.expect(try speedText(&buffer, phase, .downloading, 1024, false) == null);
    }
    for ([_]tasks.Stage{ .metadata, .verifying, .extracting, .scanning }) |stage| {
        try std.testing.expect(try speedText(&buffer, .running, stage, 1024, false) == null);
    }
}
