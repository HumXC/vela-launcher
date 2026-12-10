//! Borrow snapshots only while drawing; apply intents after every root/modal is closed.
const std = @import("std");
const A = std.mem.Allocator;
const config = @import("../core/config.zig");
const worlds = @import("../core/worlds.zig");
const worlds_manager = @import("../application/worlds_manager.zig");

const state = @import("worlds/state.zig");
const list = @import("worlds/list.zig");
const modals = @import("worlds/modals.zig");

pub const Ui = state.Ui;
pub const drawSidebar = list.drawSidebar;
pub const drawWithEnabled = list.drawWithEnabled;
pub const drawSidebarTarget = list.drawSidebarTarget;
pub const drawPicker = list.drawPicker;
pub const drawPickerBody = list.drawPickerBody;
pub const PickerAction = list.PickerAction;
pub const drawModal = modals.drawModal;
pub const finish = state.finish;

const Draft = state.Draft;
const findInstance = state.findInstance;
const selectedInstance = state.selectedInstance;
const sameInstance = state.sameInstance;
const pngDimensions = list.pngDimensions;
const queueSidebarSelect = list.queueSidebarSelect;

comptime {
    _ = state;
    _ = list;
    _ = modals;
}

test "world backup view real deleted and folder-renamed records restore to safe targets" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".minecraft/versions/Owner/saves/old-folder/region");
    try tmp.dir.writeFile(io, .{ .sub_path = ".minecraft/versions/Owner/saves/old-folder/region/data", .data = "recovery payload" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var paths = try @import("../core/instances.zig").Paths.init(a, io, root);
    defer paths.deinit();
    var registry = @import("../core/tasks.zig").Registry.init(a);
    defer registry.deinit();
    var coordinator = @import("../core/instance_leases.zig").Coordinator.init(io);
    var manager = try worlds_manager.Manager.initOptions(a, io, &paths, &registry, .{ .scope = coordinator.worldScope(3) });
    defer manager.deinit();
    const source: config.Instance = .{ .id = "owner", .name = "Owner", .minecraft_version = "1.21" };
    const doc: config.Document = .{ .instances = &.{source}, .selected_instance = source.id };
    try manager.select(source);
    try settleLifecycle(&manager);
    try std.testing.expect(manager.snapshot().failure == null);
    try manager.perform(.{ .delete = .{ .folder = "old-folder", .confirmed = true } });
    try settleLifecycle(&manager);
    try std.testing.expect(manager.snapshot().failure == null);
    try std.testing.expect(manager.snapshot().outcome.?.state == .committed);
    try std.testing.expectEqual(@as(usize, 0), manager.snapshot().worlds.len);
    try std.testing.expectEqual(@as(usize, 1), manager.snapshot().backups.len);
    var ui = try Ui.init(a);
    defer ui.deinit();
    try ui.openBackup(source, manager.snapshot().backups[0]);
    try std.testing.expect(ui.selected_world == null);
    try std.testing.expectError(error.ConfirmationRequired, ui.queueDraft(&doc));
    ui.draft.?.confirmed = true;
    try ui.queueDraft(&doc);
    try std.testing.expect(!ui.requests.items[0].value.restore.confirmed);
    try coordinator.reserveLaunch(source.id);
    try manager.perform(ui.requests.items[0].value);
    ui.releaseRequests();
    ui.closeDraft();
    try settleLifecycle(&manager);
    coordinator.releaseLaunch();
    try std.testing.expect(manager.snapshot().failure == null and manager.snapshot().outcome.?.state == .committed);
    const restored = try tmp.dir.readFileAlloc(io, ".minecraft/versions/Owner/saves/old-folder/region/data", a, .limited(64));
    defer a.free(restored);
    try std.testing.expectEqualStrings("recovery payload", restored);
    try manager.perform(.{ .rename_folder = .{ .folder = "old-folder", .name = "renamed-folder" } });
    try settleLifecycle(&manager);
    try std.testing.expect(manager.snapshot().failure == null and manager.snapshot().outcome.?.state == .committed);
    try std.testing.expectEqual(@as(usize, 1), manager.snapshot().worlds.len);
    try std.testing.expectEqualStrings("renamed-folder", manager.snapshot().worlds[0].folder);
    try ui.selectWorld("renamed-folder");
    // Both the delete record and folder-rename record retain the old source folder.
    for (manager.snapshot().backups) |backup| {
        if (backup.operation != .rename) continue;
        try ui.openBackup(source, backup);
        break;
    }
    try std.testing.expect(ui.draft != null);
    try std.testing.expectEqualStrings("old-folder", std.mem.sliceTo(&ui.draft.?.name, 0));
    @memset(&ui.draft.?.name, 0);
    @memcpy(ui.draft.?.name[0.."recovered-folder".len], "recovered-folder");
    ui.draft.?.confirmed = true;
    try ui.queueDraft(&doc);
    try manager.perform(ui.requests.items[0].value);
    ui.releaseRequests();
    ui.closeDraft();
    try settleLifecycle(&manager);
    try std.testing.expect(manager.snapshot().failure == null and manager.snapshot().outcome.?.state == .committed);
    const recovered = try tmp.dir.readFileAlloc(io, ".minecraft/versions/Owner/saves/recovered-folder/region/data", a, .limited(64));
    defer a.free(recovered);
    try std.testing.expectEqualStrings("recovery payload", recovered);
    try tmp.dir.access(io, ".minecraft/versions/Owner/saves/renamed-folder/region/data", .{});
}

test "world backup view missing source permits safe target and preserves consent and part" {
    const a = std.testing.allocator;
    const source: config.Instance = .{ .id = "owner", .name = "Owner", .minecraft_version = "1.21" };
    const doc: config.Document = .{ .instances = &.{source}, .selected_instance = source.id };
    var ui = try Ui.init(a);
    defer ui.deinit();
    const backup: worlds.Backup = .{ .id = "0123456789abcdef0123456789abcdef", .part = .overwritten, .directory = "/unused", .source_instance = source.id, .source_folder = "old-folder", .created_ms = 0 };
    try ui.openBackup(source, backup);
    try std.testing.expect(ui.selected_world == null);
    try std.testing.expectEqualStrings("old-folder", std.mem.sliceTo(&ui.draft.?.name, 0));
    try std.testing.expectError(error.ConfirmationRequired, ui.queueDraft(&doc));
    const draft = &ui.draft.?;
    @memset(&draft.name, 0);
    @memcpy(draft.name[0.."restored-folder".len], "restored-folder");
    draft.confirmed = true;
    try ui.queueDraft(&doc);
    const restore = ui.requests.items[0].value.restore;
    try std.testing.expectEqualStrings("restored-folder", restore.target_folder);
    try std.testing.expect(restore.part == .overwritten and !restore.confirmed);
    ui.releaseRequests();
    @memset(&draft.name, 0);
    @memcpy(draft.name[0..3], "../");
    try std.testing.expectError(error.UnsafeWorldName, ui.queueDraft(&doc));
    try std.testing.expect(ui.requests.items.len == 0);
}

test "world backup view rejects malformed and unsafe records before opening draft" {
    var ui = try Ui.init(std.testing.allocator);
    defer ui.deinit();
    const source: config.Instance = .{ .id = "owner", .name = "Owner", .minecraft_version = "1.21" };
    var backup: worlds.Backup = .{ .id = "0123456789abcdef0123456789abcdef", .part = .original, .directory = "/unused", .created_ms = 0, .manifest_error = error.InvalidManifest };
    try std.testing.expectError(error.InvalidManifest, ui.openBackup(source, backup));
    backup.manifest_error = null;
    try std.testing.expectError(error.InvalidManifest, ui.openBackup(source, backup));
    backup.source_instance = source.id;
    backup.source_folder = "../unsafe";
    try std.testing.expectError(error.InvalidManifest, ui.openBackup(source, backup));
    backup.source_folder = "old-folder";
    backup.id = "../unsafe";
    try std.testing.expectError(error.InvalidManifest, ui.openBackup(source, backup));
    try std.testing.expect(ui.draft == null and ui.requests.items.len == 0);
}

test "world view owns deferred selection and request strings" {
    const a = std.testing.allocator;
    var ui = try Ui.init(a);
    defer ui.deinit();
    var id = [_]u8{ 'i', 'd' };
    try ui.queueSelect(&id);
    id[0] = 'x';
    try std.testing.expectEqualStrings("id", ui.pending_select.?);
    try std.testing.expect(ui.select_queued);
    var folder = [_]u8{ 'm', 'a', 'p' };
    const source: config.Instance = .{ .id = "exact-id", .name = "different-folder", .minecraft_version = "1.21" };
    try ui.queueRequest(source, .{ .backup = &folder });
    folder[0] = 'x';
    try std.testing.expectEqualStrings("map", ui.requests.items[0].value.backup);
    try std.testing.expectEqualStrings("exact-id", ui.requests.items[0].source.id);
    try std.testing.expectEqualStrings("different-folder", ui.requests.items[0].source.name);
    ui.releaseRequests();
    try std.testing.expectEqual(@as(usize, 0), ui.requests.items.len);
}

test "world form submission retains rejected draft and cancel only discards draft" {
    const a = std.testing.allocator;
    const source: config.Instance = .{ .id = "source", .name = "source-folder", .minecraft_version = "1.21" };
    const doc: config.Document = .{ .instances = &.{source}, .selected_instance = source.id };
    var ui = try Ui.init(a);
    defer ui.deinit();
    ui.draft = try Draft.init(a, .rename_display, source, "world", "Old", "New");
    try std.testing.expectError(error.ConfirmationRequired, ui.queueDraft(&doc));
    try std.testing.expect(ui.draft != null and ui.requests.items.len == 0);
    ui.draft.?.confirmed = true;
    try ui.queueDraft(&doc);
    try std.testing.expect(ui.draft != null and ui.draft_action == .save);
    try std.testing.expectEqualStrings("New", ui.requests.items[0].value.rename_display.name);
    ui.failure = error.PublicationUncertain;
    ui.finishDraft(.save, false);
    try std.testing.expect(ui.draft != null);
    try std.testing.expectEqual(@as(?anyerror, error.PublicationUncertain), ui.failure);
    ui.releaseRequests();
    try ui.queueDraft(&doc);
    ui.finishDraft(.save, true);
    try std.testing.expect(ui.draft == null and ui.failure == null);
    ui.releaseRequests();
    ui.draft = try Draft.init(a, .rename_display, source, "world", "Old", "Discard");
    ui.draft_action = .cancel;
    try std.testing.expect(ui.draft != null);
    ui.finishDraft(.cancel, false);
    try std.testing.expect(ui.draft == null and ui.requests.items.len == 0 and !ui.cancel_queued);
}

test "modal consent never implies collision replacement" {
    const a = std.testing.allocator;
    const source: config.Instance = .{ .id = "source", .name = "source-folder", .minecraft_version = "1.21" };
    const target: config.Instance = .{ .id = "target", .name = "target-folder", .minecraft_version = "1.21" };
    const doc: config.Document = .{ .instances = &.{ source, target }, .selected_instance = source.id };
    var draft = try Draft.init(a, .copy, source, "world", "显示名称", "world-copy");
    defer draft.deinit();
    try draft.setTarget(target.id);
    try std.testing.expectError(error.ConfirmationRequired, draft.request(&doc));
    draft.confirmed = true;
    try std.testing.expect(!(try draft.request(&doc)).copy.confirmed);
    draft.replace_backed_up = true;
    try std.testing.expect((try draft.request(&doc)).copy.confirmed);
    try draft.setTarget(target.id);
    try std.testing.expect(!draft.confirmed and !draft.replace_backed_up);
    var rename = try Draft.init(a, .rename_folder, source, "world", "世界", "renamed");
    defer rename.deinit();
    rename.confirmed = true;
    try std.testing.expect(!(try rename.request(&doc)).rename_folder.confirmed);
    rename.replace_backed_up = true;
    try std.testing.expect(!(try rename.request(&doc)).rename_folder.confirmed);
}

test "delete requires explicit modal consent and restore preserves payload part" {
    const a = std.testing.allocator;
    const source: config.Instance = .{ .id = "exact", .name = "folder", .minecraft_version = "1.21" };
    const doc: config.Document = .{ .instances = &.{source}, .selected_instance = source.id };
    var draft = try Draft.init(a, .delete, source, "world", "世界", "");
    defer draft.deinit();
    try std.testing.expectError(error.ConfirmationRequired, draft.request(&doc));
    draft.confirmed = true;
    try std.testing.expect((try draft.request(&doc)).delete.confirmed);
    var restore = try Draft.init(a, .restore, source, "", "world", "world");
    defer restore.deinit();
    restore.part = .overwritten;
    restore.backup_id = "recovery";
    restore.confirmed = true;
    const request = try restore.request(&doc);
    try std.testing.expect(request.restore.part == .overwritten);
    try std.testing.expect(!request.restore.confirmed);
}

test "preview rejects malformed bytes before decoder allocation" {
    try std.testing.expectError(error.InvalidPreview, pngDimensions("not an image"));
    var png: [45]u8 = @splat(0);
    @memcpy(png[0..8], "\x89PNG\r\n\x1a\n");
    std.mem.writeInt(u32, png[8..12], 13, .big);
    @memcpy(png[12..16], "IHDR");
    std.mem.writeInt(u32, png[16..20], 4097, .big);
    std.mem.writeInt(u32, png[20..24], 1, .big);
    std.mem.writeInt(u32, png[29..33], std.hash.Crc32.hash(png[12..29]), .big);
    try std.testing.expectError(error.PreviewTooLarge, pngDimensions(&png));
    std.mem.writeInt(u32, png[16..20], 4096, .big);
    std.mem.writeInt(u32, png[20..24], 4096, .big);
    std.mem.writeInt(u32, png[29..33], std.hash.Crc32.hash(png[12..29]), .big);
    try std.testing.expectError(error.PreviewTooLarge, pngDimensions(&png));
}

test "world directory intents own source and folder until finish" {
    var ui = try Ui.init(std.testing.allocator);
    defer ui.deinit();
    var id = "instance-id".*;
    var name = "instance-folder".*;
    var folder = "World".*;
    try ui.queueDirectoryOpen(.{ .id = &id, .name = &name, .minecraft_version = "1.21" }, &folder);
    @memset(&id, 'x');
    @memset(&name, 'x');
    @memset(&folder, 'x');
    try std.testing.expectEqualStrings("instance-id", ui.directory_open.?.source.id);
    try std.testing.expectEqualStrings("instance-folder", ui.directory_open.?.source.name);
    try std.testing.expectEqualStrings("World", ui.directory_open.?.folder);
    try ui.queueDirectoryOpen(.{ .id = "next", .name = "Next", .minecraft_version = "1.21" }, "Other");
    try std.testing.expectEqualStrings("Other", ui.directory_open.?.folder);
    ui.releaseDirectoryOpen();
    try std.testing.expect(ui.directory_open == null);
    try ui.queueDirectoryOpen(.{ .id = "pending", .name = "Pending", .minecraft_version = "1.21" }, "Pending world");
}

test "world directory intent allocation failures retain previous intent and release arenas" {
    const Fixture = struct {
        fn run(a: A) !void {
            var ui = try Ui.init(a);
            defer ui.deinit();
            const source: config.Instance = .{ .id = "instance", .name = "Instance", .minecraft_version = "1.21" };
            try ui.queueDirectoryOpen(source, "World");
            ui.queueDirectoryOpen(source, "Replacement") catch |err| {
                try std.testing.expectEqualStrings("World", ui.directory_open.?.folder);
                return err;
            };
            try std.testing.expectEqualStrings("Replacement", ui.directory_open.?.folder);
        }
    };
    try @import("test_allocations").checkAllAllocationFailures(std.testing.allocator, Fixture.run, .{});
}

test "world sidebar owns stable queued ID and selected right model rejects stale snapshot" {
    const a = std.testing.allocator;
    var ui = try Ui.init(a);
    defer ui.deinit();
    var id = "stable-b".*;
    try queueSidebarSelect(&ui, &id, .{}, true);
    @memset(&id, 'x');
    try std.testing.expect(ui.select_queued);
    try std.testing.expectEqualStrings("stable-b", ui.pending_select.?);
    var rows = [_]config.Instance{
        .{ .id = "stable-a", .name = "First", .minecraft_version = "1.20" },
        .{ .id = "stable-b", .name = "Second", .minecraft_version = "1.21" },
    };
    var doc: config.Document = .{ .instances = &rows, .selected_instance = "stable-a" };
    const previous = selectedInstance(&doc).?;
    std.mem.swap(config.Instance, &rows[0], &rows[1]);
    doc.selected_instance = findInstance(&doc, ui.pending_select.?).?.id;
    const desired = selectedInstance(&doc).?;
    try std.testing.expectEqualStrings("Second", desired.name);
    try std.testing.expect(!sameInstance(previous, desired));
    try std.testing.expect(sameInstance(rows[0], desired));
    rows[0].name = "Renamed";
    try std.testing.expect(!sameInstance(desired, selectedInstance(&doc).?));
    doc.selected_instance = "missing";
    try std.testing.expect(selectedInstance(&doc) == null);
}

test "world sidebar respects disabled draft worker and queued intent gates" {
    const a = std.testing.allocator;
    var ui = try Ui.init(a);
    defer ui.deinit();
    const source: config.Instance = .{ .id = "source", .name = "Source", .minecraft_version = "1.21" };
    try ui.selectWorld("Preserved world");
    try queueSidebarSelect(&ui, "other", .{}, false);
    try queueSidebarSelect(&ui, "other", .{ .worker_active = true }, true);
    try std.testing.expect(!ui.select_queued and ui.pending_select == null);
    ui.draft = try Draft.init(a, .delete, source, "world", "World", "");
    try queueSidebarSelect(&ui, "other", .{}, true);
    try std.testing.expect(!ui.select_queued and ui.draft != null);
    ui.closeDraft();
    ui.refresh_queued = true;
    try queueSidebarSelect(&ui, "other", .{}, true);
    ui.refresh_queued = false;
    ui.cancel_queued = true;
    try queueSidebarSelect(&ui, "other", .{}, true);
    ui.cancel_queued = false;
    try ui.queueDirectoryOpen(source, "world");
    try queueSidebarSelect(&ui, "other", .{}, true);
    try std.testing.expect(!ui.select_queued and ui.directory_open != null);
    ui.releaseDirectoryOpen();
    try ui.queueRequest(source, .{ .backup = "world" });
    try queueSidebarSelect(&ui, "other", .{}, true);
    try std.testing.expect(!ui.select_queued and ui.requests.items.len == 1);
    ui.releaseRequests();
    try queueSidebarSelect(&ui, "first", .{}, true);
    try queueSidebarSelect(&ui, "second", .{}, true);
    try std.testing.expectEqualStrings("first", ui.pending_select.?);
    try std.testing.expectEqualStrings("Preserved world", ui.selected_world.?);
}


fn settleLifecycle(manager: *worlds_manager.Manager) !void {
    for (0..5000) |_| {
        manager.tick();
        if (!manager.snapshot().worker_active) return;
        try manager.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.TestWorkerTimedOut;
}
