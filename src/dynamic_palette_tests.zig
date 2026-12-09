const std = @import("std");

test {
    std.testing.refAllDecls(@import("ui/dynamic_palette.zig"));
}
