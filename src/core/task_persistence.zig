//! Atomic JSON persistence for resumable background tasks across restarts.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const config = @import("config.zig");

const max_file_bytes: usize = 512 * 1024;
const current_version: u32 = 1;

pub const JavaPolicyKind = enum { auto, download, skip };

pub const InstanceRecipe = struct {
    id: []const u8,
    name: []const u8,
    minecraft_version: []const u8,
    loader: config.Loader = .vanilla,
    loader_version: ?[]const u8 = null,
    java_path: ?[]const u8 = null,
    java_policy: JavaPolicyKind = .auto,
    java_download_major: ?u8 = null,
    min_memory_mb: ?u32 = null,
    max_memory_mb: ?u32 = null,
    debug_launch: bool = false,
    disable_forge_early_window: bool = true,
};

pub const Entry = struct {
    recipe_id: []const u8,
    title: []const u8,
    instance: InstanceRecipe,
};

const Document = struct {
    version: u32 = current_version,
    entries: []const Entry = &.{},
};

fn cloneEntry(a: Allocator, entry: Entry) !Entry {
    return .{
        .recipe_id = try a.dupe(u8, entry.recipe_id),
        .title = try a.dupe(u8, entry.title),
        .instance = .{
            .id = try a.dupe(u8, entry.instance.id),
            .name = try a.dupe(u8, entry.instance.name),
            .minecraft_version = try a.dupe(u8, entry.instance.minecraft_version),
            .loader = entry.instance.loader,
            .loader_version = if (entry.instance.loader_version) |v| try a.dupe(u8, v) else null,
            .java_path = if (entry.instance.java_path) |v| try a.dupe(u8, v) else null,
            .java_policy = entry.instance.java_policy,
            .java_download_major = entry.instance.java_download_major,
            .min_memory_mb = entry.instance.min_memory_mb,
            .max_memory_mb = entry.instance.max_memory_mb,
            .debug_launch = entry.instance.debug_launch,
            .disable_forge_early_window = entry.instance.disable_forge_early_window,
        },
    };
}

pub const Store = struct {
    allocator: Allocator,
    io: Io,
    path: []u8,
    arena: std.heap.ArenaAllocator,
    doc: Document = .{},

    pub fn init(allocator: Allocator, io: Io, root: []const u8) !Store {
        const path = try std.fs.path.join(allocator, &.{ root, "pending_tasks.json" });
        errdefer allocator.free(path);
        var store: Store = .{
            .allocator = allocator,
            .io = io,
            .path = path,
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
        store.loadFromDisk();
        return store;
    }

    pub fn deinit(self: *Store) void {
        self.arena.deinit();
        self.allocator.free(self.path);
        self.* = undefined;
    }

    pub fn entries(self: *const Store) []const Entry {
        return self.doc.entries;
    }

    pub fn find(self: *const Store, recipe_id: []const u8) ?*const Entry {
        for (self.doc.entries) |*entry| {
            if (std.mem.eql(u8, entry.recipe_id, recipe_id)) return entry;
        }
        return null;
    }

    pub fn upsert(self: *Store, entry: Entry) !void {
        var next_arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer next_arena.deinit();
        const aa = next_arena.allocator();

        var list: std.ArrayList(Entry) = .empty;
        var replaced = false;
        for (self.doc.entries) |existing| {
            if (std.mem.eql(u8, existing.recipe_id, entry.recipe_id)) {
                try list.append(aa, try cloneEntry(aa, entry));
                replaced = true;
            } else {
                try list.append(aa, try cloneEntry(aa, existing));
            }
        }
        if (!replaced) try list.append(aa, try cloneEntry(aa, entry));

        const next_doc: Document = .{
            .version = current_version,
            .entries = try list.toOwnedSlice(aa),
        };
        try self.commit(next_arena, next_doc);
    }

    pub fn remove(self: *Store, recipe_id: []const u8) void {
        if (self.find(recipe_id) == null) return;
        var next_arena = std.heap.ArenaAllocator.init(self.allocator);
        const aa = next_arena.allocator();

        var list: std.ArrayList(Entry) = .empty;
        for (self.doc.entries) |existing| {
            if (std.mem.eql(u8, existing.recipe_id, recipe_id)) continue;
            list.append(aa, cloneEntry(aa, existing) catch {
                next_arena.deinit();
                return;
            }) catch {
                next_arena.deinit();
                return;
            };
        }
        const next_entries = list.toOwnedSlice(aa) catch {
            next_arena.deinit();
            return;
        };
        const next_doc: Document = .{
            .version = current_version,
            .entries = next_entries,
        };
        self.commit(next_arena, next_doc) catch {
            next_arena.deinit();
        };
    }

    fn loadFromDisk(self: *Store) void {
        var next_arena = std.heap.ArenaAllocator.init(self.allocator);
        const aa = next_arena.allocator();
        const bytes = Dir.cwd().readFileAlloc(self.io, self.path, aa, .limited(max_file_bytes)) catch {
            next_arena.deinit();
            return;
        };
        const parsed = std.json.parseFromSliceLeaky(Document, aa, bytes, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
            .max_value_len = max_file_bytes,
        }) catch {
            next_arena.deinit();
            return;
        };
        if (parsed.version != current_version) {
            next_arena.deinit();
            return;
        }
        self.arena.deinit();
        self.arena = next_arena;
        self.doc = parsed;
    }

    fn commit(self: *Store, next_arena: std.heap.ArenaAllocator, next_doc: Document) !void {
        if (next_doc.entries.len == 0) {
            Dir.cwd().deleteFile(self.io, self.path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        } else {
            const json = try std.json.Stringify.valueAlloc(self.allocator, next_doc, .{ .whitespace = .indent_2 });
            defer self.allocator.free(json);
            var atomic = try Dir.cwd().createFileAtomic(self.io, self.path, .{ .make_path = true, .replace = true });
            defer atomic.deinit(self.io);
            try atomic.file.writeStreamingAll(self.io, json);
            try atomic.file.sync(self.io);
            try atomic.replace(self.io);
        }
        self.arena.deinit();
        self.arena = next_arena;
        self.doc = next_doc;
    }
};

test "task persistence round-trips instance creation recipes and cleans file when empty" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    {
        var store = try Store.init(a, io, root);
        defer store.deinit();
        try std.testing.expectEqual(@as(usize, 0), store.entries().len);
        try store.upsert(.{
            .recipe_id = "instance-abc",
            .title = "创建实例 · 测试服",
            .instance = .{
                .id = "instance-abc",
                .name = "测试服",
                .minecraft_version = "1.21.4",
                .loader = .fabric,
                .loader_version = "0.16.10",
                .java_policy = .download,
                .java_download_major = 21,
            },
        });
        try std.testing.expectEqual(@as(usize, 1), store.entries().len);
    }

    {
        var reloaded = try Store.init(a, io, root);
        defer reloaded.deinit();
        try std.testing.expectEqual(@as(usize, 1), reloaded.entries().len);
        const found = reloaded.find("instance-abc") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("测试服", found.instance.name);
        try std.testing.expectEqual(config.Loader.fabric, found.instance.loader);
        try std.testing.expectEqual(@as(?u8, 21), found.instance.java_download_major);
        reloaded.remove("instance-abc");
        try std.testing.expectEqual(@as(usize, 0), reloaded.entries().len);
    }
}
