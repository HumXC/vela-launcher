//! Compile-only reachability for the installation APIs; never link or execute these exports.
const std = @import("std");
const content = @import("core/content_install.zig");
const transactions = @import("core/instance_transactions.zig");
const config = @import("core/config.zig");
const token_store = @import("core/microsoft_token_store.zig");
const credentials = @import("core/credentials.zig");
const java = @import("application/java_manager.zig");
const GameGroup = if (@import("builtin").os.tag == .windows) @import("application/game_process_windows.zig") else @import("application/game_process_posix.zig");
const files = @import("core/loaders/files.zig");
const planner = @import("core/minecraft/install_plan.zig");
const metadata = @import("core/minecraft/metadata/root.zig");

export fn force_content_install(a: *const std.mem.Allocator, io: *const std.Io, options: *const content.Options) void {
    var report = content.execute(a.*, io.*, options.*) catch return;
    defer report.deinit();
}
export fn force_content_recovery(a: *const std.mem.Allocator, io: *const std.Io, options: *const content.RecoverOptions) void {
    var report = content.recover(a.*, io.*, options.*) catch return;
    defer report.deinit();
}
export fn force_instance_mutation(a: *const std.mem.Allocator, io: *const std.Io, path: [*]const u8, len: usize, instance: *const config.Instance, options: *const transactions.Options, rename: bool) void {
    var report = if (rename) transactions.rename(a.*, io.*, path[0..len], instance.*, "compile-only", options.*) catch return else transactions.remove(a.*, io.*, path[0..len], instance.*, options.*) catch return;
    defer report.deinit();
}
export fn force_java_registry(a: *const std.mem.Allocator, io: *const std.Io, path: [*]const u8, len: usize) void {
    const runtime = java.probe(a.*, io.*, path[0..len], null) catch return;
    defer a.free(runtime.path);
    defer a.free(runtime.vendor);
    var manager = java.Manager.init(a.*, io.*, path[0..len]) catch return;
    defer manager.deinit();
    manager.addDownloaded(runtime) catch {};
    _ = manager.resolve(runtime.major);
}
export fn force_token_storage(a: *const std.mem.Allocator, io: *const std.Io, root: [*]const u8, len: usize, ref: *const credentials.Reference, token: [*]const u8, token_len: usize, stage: *const token_store.Stage) void {
    var native = credentials.Native.initDeviceKeys() catch return;
    defer native.deinit();
    const store: token_store.Store = .{ .allocator = a.*, .io = io.*, .root = root[0..len], .keys = native.store() };
    store.put(ref, token[0..token_len], stage.*, null) catch return;
    store.rotate(ref, token[0..token_len], null) catch return;
    var secret = store.get(a.*, ref, null) catch return;
    defer secret.deinit();
    store.delete(ref, null) catch return;
}

export fn force_game_supervision(io: *const std.Io, options: *const std.process.SpawnOptions) void {
    const group = GameGroup.init() catch return;
    defer group.deinit();
    var child = group.spawn(io.*, options.*) catch return;
    _ = GameGroup.pollRoot(&child, io.*) catch return;
    _ = group.active() catch return;
    group.terminate() catch return;
}
export fn force_loader_directory(io: *const std.Io, path: [*]const u8, len: usize) void {
    const dir = files.directory(io.*, path[0..len], true) catch return;
    defer dir.close(io.*);
}
export fn force_native_plan(a: *const std.mem.Allocator, version: *const metadata.version.Version, assets: *const metadata.asset_index.AssetIndex, environment: *const metadata.rules.Environment, directories: *const planner.Directories) void {
    var plan = planner.buildInstalled(a.*, version.*, assets.*, environment.*, directories.*) catch return;
    defer plan.deinit();
}
