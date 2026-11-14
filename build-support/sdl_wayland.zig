//! The pinned SDL build has no driver switches. Disable X11 in every linked
//! SDL instance (including DVUI's), without modifying dependency source caches.
const std = @import("std");

pub fn apply(b: *std.Build, root: *std.Build.Module) void {
    var pending: std.ArrayList(*std.Build.Module) = .empty;
    defer pending.deinit(b.allocator);
    var seen: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;
    defer seen.deinit(b.allocator);
    pending.append(b.allocator, root) catch @panic("OOM");
    var configured: usize = 0;
    while (pending.pop()) |module| {
        const entry = seen.getOrPut(b.allocator, module) catch @panic("OOM");
        if (entry.found_existing) continue;
        for (module.import_table.values()) |imported| pending.append(b.allocator, imported) catch @panic("OOM");
        for (module.include_dirs.items) |include| switch (include) {
            .config_header_step => |header| {
                if (!std.mem.eql(u8, header.include_path, "SDL_build_config.h")) continue;
                if (!header.values.contains("SDL_VIDEO_DRIVER_X11")) @panic("Pinned SDL X11 configuration was not found");
                for (header.values.keys(), header.values.values()) |key, *value| {
                    if (std.mem.startsWith(u8, key, "SDL_VIDEO_DRIVER_X11") or
                        std.mem.eql(u8, key, "SDL_VIDEO_OPENGL_GLX")) value.* = .undef;
                }
                configured += 1;
            },
            else => {},
        };
        for (module.link_objects.items) |object| switch (object) {
            .other_step => |compile| pending.append(b.allocator, compile.root_module) catch @panic("OOM"),
            .c_source_files => |group| {
                var files: std.ArrayList([]const u8) = .empty;
                for (group.files) |file| {
                    if (!std.mem.startsWith(u8, file, "video/x11/")) files.append(b.allocator, file) catch @panic("OOM");
                }
                group.files = files.toOwnedSlice(b.allocator) catch @panic("OOM");
            },
            else => {},
        };
    }
    if (configured == 0) @panic("Pinned SDL build configuration was not found");
}
