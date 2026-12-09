const std = @import("std");

test {
    std.testing.refAllDecls(@import("config.zig"));
    std.testing.refAllDecls(@import("appearance.zig"));
    std.testing.refAllDecls(@import("instances.zig"));
    std.testing.refAllDecls(@import("tasks.zig"));
    std.testing.refAllDecls(@import("logs.zig"));
    std.testing.refAllDecls(@import("lifecycle.zig"));
    std.testing.refAllDecls(@import("favorites.zig"));
    std.testing.refAllDecls(@import("task_persistence.zig"));
    std.testing.refAllDecls(@import("forge_wayland.zig"));
    std.testing.refAllDecls(@import("game_options.zig"));
    std.testing.refAllDecls(@import("game_presets.zig"));
}
