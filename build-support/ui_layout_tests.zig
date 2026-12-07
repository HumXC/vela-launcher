const std = @import("std");
const dependencies = @import("dependencies.zig");

pub fn addTests(b: *std.Build, core: dependencies.Core, filter: ?[]const u8) *std.Build.Step.Run {
    const target = core.target;
    const optimize = core.optimize;
    const dvui = b.dependency("dvui", .{
        .target = target,
        .optimize = optimize,
        .backend = .testing,
        .libc = true,
        .freetype = false,
        .@"tiny-file-dialogs" = false,
        .@"stb-image" = true,
        .@"tree-sitter" = false,
        // Match the native icon renderer so tests can inspect real check meshes.
        .tvg = true,
    });
    const module = core.createModule(b.path("src/ui_layout_tests.zig"));
    module.addImport("dvui", dvui.module("dvui_testing"));
    @import("webp.zig").link(b, target, optimize, module);
    module.addImport("test_allocations", b.createModule(.{ .root_source_file = b.path("src/test_allocations.zig") }));
    const filters: []const []const u8 = if (filter) |value| &.{value} else &.{ "UI layout", "accounts_view_tests.", "instance_task_layout_tests.", "worlds_backup_view_tests." };
    const tests = b.addTest(.{ .root_module = module, .filters = filters });
    return b.addRunArtifact(tests);
}
