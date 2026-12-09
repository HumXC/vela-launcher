//! Persistent multi-preset Minecraft game options store and post-install sync queue.
const std = @import("std");
const config = @import("config.zig");
const instances = @import("instances.zig");
const game_options = @import("game_options.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

const presets_rel_dir = ".vela/game_presets";
const index_filename = "presets.json";
const max_index_bytes = 512 * 1024;
const max_options_bytes = 1024 * 1024;
const max_preset_name_bytes = 64;
const max_presets = 128;

pub const Preset = struct {
    id: []const u8,
    name: []const u8,
};

pub const Document = struct {
    version: u32 = 1,
    presets: []const Preset = &.{},
};

pub const SyncSource = union(enum) {
    instance: []const u8, // instance id
    preset: []const u8, // preset id
};

pub const Error = error{
    EmptyPresetName,
    PresetNameTooLong,
    DuplicatePresetName,
    PresetNotFound,
    TooManyPresets,
    SourceOptionsNotFound,
};

const QueuedSync = struct {
    target_instance_id: []u8,
    is_preset: bool,
    source_id: []u8,

    fn deinit(self: *QueuedSync, a: Allocator) void {
        a.free(self.target_instance_id);
        a.free(self.source_id);
    }
};

pub const Store = struct {
    allocator: Allocator,
    io: Io,
    dir_path: []u8,
    index_path: []u8,
    arena: std.heap.ArenaAllocator,
    doc: Document = .{},
    queued_sync: ?QueuedSync = null,

    pub fn init(a: Allocator, io: Io, root: []const u8) !Store {
        const dir_path = try std.fs.path.join(a, &.{ root, presets_rel_dir });
        errdefer a.free(dir_path);
        const index_path = try std.fs.path.join(a, &.{ dir_path, index_filename });
        errdefer a.free(index_path);
        var store: Store = .{
            .allocator = a,
            .io = io,
            .dir_path = dir_path,
            .index_path = index_path,
            .arena = std.heap.ArenaAllocator.init(a),
            .doc = .{},
        };
        errdefer store.arena.deinit();
        store.loadFromDisk();
        return store;
    }

    pub fn deinit(self: *Store) void {
        if (self.queued_sync) |*queued| queued.deinit(self.allocator);
        self.arena.deinit();
        self.allocator.free(self.index_path);
        self.allocator.free(self.dir_path);
        self.* = undefined;
    }

    pub fn presets(self: *const Store) []const Preset {
        return self.doc.presets;
    }

    pub fn find(self: *const Store, id: []const u8) ?Preset {
        for (self.doc.presets) |preset| {
            if (std.mem.eql(u8, preset.id, id)) return preset;
        }
        return null;
    }

    pub fn filePath(self: *const Store, a: Allocator, id: []const u8) ![]u8 {
        if (!validPresetId(id)) return error.PresetNotFound;
        const filename = try std.fmt.allocPrint(a, "{s}.txt", .{id});
        defer a.free(filename);
        return std.fs.path.join(a, &.{ self.dir_path, filename });
    }

    pub fn create(self: *Store, raw_name: []const u8) !Preset {
        const name = try validateName(raw_name, self.doc.presets, null);
        if (self.doc.presets.len >= max_presets) return error.TooManyPresets;

        var random: [12]u8 = undefined;
        try self.io.randomSecure(&random);
        const id_buf = try std.fmt.allocPrint(self.allocator, "preset-{s}", .{std.fmt.bytesToHex(random, .lower)});
        defer self.allocator.free(id_buf);

        const default_bytes = try game_options.renderDefault(self.allocator, .{});
        defer self.allocator.free(default_bytes);
        const content_path = try self.filePath(self.allocator, id_buf);
        defer self.allocator.free(content_path);
        try writeFileAtomic(self.io, content_path, default_bytes);

        var next_arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer next_arena.deinit();
        const aa = next_arena.allocator();

        var list: std.ArrayList(Preset) = .empty;
        for (self.doc.presets) |existing| {
            try list.append(aa, .{
                .id = try aa.dupe(u8, existing.id),
                .name = try aa.dupe(u8, existing.name),
            });
        }
        const created: Preset = .{
            .id = try aa.dupe(u8, id_buf),
            .name = try aa.dupe(u8, name),
        };
        try list.append(aa, created);
        try self.commitIndex(next_arena, .{ .version = 1, .presets = try list.toOwnedSlice(aa) });
        return created;
    }

    pub fn rename(self: *Store, id: []const u8, raw_name: []const u8) !void {
        if (self.find(id) == null) return error.PresetNotFound;
        const name = try validateName(raw_name, self.doc.presets, id);

        var next_arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer next_arena.deinit();
        const aa = next_arena.allocator();

        var list: std.ArrayList(Preset) = .empty;
        for (self.doc.presets) |existing| {
            try list.append(aa, .{
                .id = try aa.dupe(u8, existing.id),
                .name = try aa.dupe(u8, if (std.mem.eql(u8, existing.id, id)) name else existing.name),
            });
        }
        try self.commitIndex(next_arena, .{ .version = 1, .presets = try list.toOwnedSlice(aa) });
    }

    pub fn delete(self: *Store, id: []const u8) !bool {
        if (self.find(id) == null) return false;

        var next_arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer next_arena.deinit();
        const aa = next_arena.allocator();

        var list: std.ArrayList(Preset) = .empty;
        for (self.doc.presets) |existing| {
            if (std.mem.eql(u8, existing.id, id)) continue;
            try list.append(aa, .{
                .id = try aa.dupe(u8, existing.id),
                .name = try aa.dupe(u8, existing.name),
            });
        }
        const content_path = self.filePath(self.allocator, id) catch null;
        defer if (content_path) |path| self.allocator.free(path);

        try self.commitIndex(next_arena, .{ .version = 1, .presets = try list.toOwnedSlice(aa) });

        if (content_path) |path| {
            Dir.cwd().deleteFile(self.io, path) catch {};
        }
        return true;
    }

    pub fn readContent(self: *const Store, a: Allocator, id: []const u8) ![]u8 {
        if (self.find(id) == null) return error.PresetNotFound;
        const path = try self.filePath(a, id);
        defer a.free(path);
        return Dir.cwd().readFileAlloc(self.io, path, a, .limited(max_options_bytes)) catch |err| switch (err) {
            error.FileNotFound => game_options.renderDefault(a, .{}),
            else => err,
        };
    }

    pub fn writeContent(self: *const Store, id: []const u8, bytes: []const u8) !void {
        if (self.find(id) == null) return error.PresetNotFound;
        const path = try self.filePath(self.allocator, id);
        defer self.allocator.free(path);
        try writeFileAtomic(self.io, path, bytes);
    }

    pub fn importFromInstance(self: *const Store, preset_id: []const u8, paths: *const instances.Paths, instance_name: []const u8) !void {
        if (self.find(preset_id) == null) return error.PresetNotFound;
        const src_path = try instanceOptionsPath(self.allocator, paths, instance_name);
        defer self.allocator.free(src_path);
        const bytes = Dir.cwd().readFileAlloc(self.io, src_path, self.allocator, .limited(max_options_bytes)) catch |err| switch (err) {
            error.FileNotFound => return error.SourceOptionsNotFound,
            else => return err,
        };
        defer self.allocator.free(bytes);
        try self.writeContent(preset_id, bytes);
    }

    pub fn applyToInstance(self: *const Store, preset_id: []const u8, paths: *const instances.Paths, target: config.Instance) !void {
        const source_bytes = try self.readContent(self.allocator, preset_id);
        defer self.allocator.free(source_bytes);
        try writeAdaptedOptions(self.allocator, self.io, source_bytes, paths, target);
    }

    pub fn syncInstanceToInstance(self: *const Store, paths: *const instances.Paths, source_instance_name: []const u8, target: config.Instance) !void {
        const src_path = try instanceOptionsPath(self.allocator, paths, source_instance_name);
        defer self.allocator.free(src_path);
        const source_bytes = Dir.cwd().readFileAlloc(self.io, src_path, self.allocator, .limited(max_options_bytes)) catch |err| switch (err) {
            error.FileNotFound => return error.SourceOptionsNotFound,
            else => return err,
        };
        defer self.allocator.free(source_bytes);
        try writeAdaptedOptions(self.allocator, self.io, source_bytes, paths, target);
    }

    pub fn queueSyncForInstance(self: *Store, target_instance_id: []const u8, source: SyncSource) !void {
        self.clearQueuedSync();
        const tid = try self.allocator.dupe(u8, target_instance_id);
        errdefer self.allocator.free(tid);
        const sid = switch (source) {
            .instance => |id| try self.allocator.dupe(u8, id),
            .preset => |id| try self.allocator.dupe(u8, id),
        };
        self.queued_sync = .{
            .target_instance_id = tid,
            .is_preset = source == .preset,
            .source_id = sid,
        };
    }

    pub fn queuedSyncInstanceId(self: *const Store) ?[]const u8 {
        return if (self.queued_sync) |q| q.target_instance_id else null;
    }

    pub fn clearQueuedSync(self: *Store) void {
        if (self.queued_sync) |*queued| {
            queued.deinit(self.allocator);
            self.queued_sync = null;
        }
    }

    pub fn applyQueuedSync(self: *Store, target: config.Instance, paths: *const instances.Paths, doc: *const config.Document) !void {
        const queued = self.queued_sync orelse return;
        defer self.clearQueuedSync();
        if (queued.is_preset) {
            try self.applyToInstance(queued.source_id, paths, target);
        } else {
            const src_instance = instances.findById(doc, queued.source_id) orelse return error.SourceOptionsNotFound;
            try self.syncInstanceToInstance(paths, src_instance.name, target);
        }
    }

    fn loadFromDisk(self: *Store) void {
        var next_arena = std.heap.ArenaAllocator.init(self.allocator);
        const aa = next_arena.allocator();
        const bytes = Dir.cwd().readFileAlloc(self.io, self.index_path, aa, .limited(max_index_bytes)) catch {
            next_arena.deinit();
            return;
        };
        const parsed = std.json.parseFromSliceLeaky(Document, aa, bytes, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
            .max_value_len = max_index_bytes,
        }) catch {
            next_arena.deinit();
            return;
        };
        if (parsed.version != 1) {
            next_arena.deinit();
            return;
        }
        var valid: std.ArrayList(Preset) = .empty;
        for (parsed.presets) |preset| {
            if (valid.items.len >= max_presets) break;
            if (!validPresetId(preset.id) or preset.name.len == 0) continue;
            valid.append(aa, preset) catch {
                next_arena.deinit();
                return;
            };
        }
        const slice = valid.toOwnedSlice(aa) catch {
            next_arena.deinit();
            return;
        };
        self.arena.deinit();
        self.arena = next_arena;
        self.doc = .{ .version = 1, .presets = slice };
    }

    fn commitIndex(self: *Store, next_arena: std.heap.ArenaAllocator, next_doc: Document) !void {
        const json = try std.json.Stringify.valueAlloc(self.allocator, next_doc, .{ .whitespace = .indent_2 });
        defer self.allocator.free(json);
        try writeFileAtomic(self.io, self.index_path, json);
        self.arena.deinit();
        self.arena = next_arena;
        self.doc = next_doc;
    }
};

fn instanceOptionsPath(a: Allocator, paths: *const instances.Paths, instance_name: []const u8) ![]u8 {
    const dir = try paths.instanceDirectory(instance_name);
    defer paths.allocator.free(dir);
    return std.fs.path.join(a, &.{ dir, "options.txt" });
}

fn writeAdaptedOptions(a: Allocator, io: Io, source_bytes: []const u8, paths: *const instances.Paths, target: config.Instance) !void {
    const target_path = try instanceOptionsPath(a, paths, target.name);
    defer a.free(target_path);
    const existing = Dir.cwd().readFileAlloc(io, target_path, a, .limited(max_options_bytes)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (existing) |bytes| a.free(bytes);
    const merged = try game_options.adaptAndMerge(a, source_bytes, existing, target.minecraft_version);
    defer a.free(merged);
    try writeFileAtomic(io, target_path, merged);
}

fn writeFileAtomic(io: Io, path: []const u8, bytes: []const u8) !void {
    var atomic = try Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.file.sync(io);
    try atomic.replace(io);
}

fn validPresetId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_')) return false;
    }
    return true;
}

fn validateName(raw_name: []const u8, existing: []const Preset, exclude_id: ?[]const u8) Error![]const u8 {
    const trimmed = std.mem.trim(u8, raw_name, " \t\r\n");
    if (trimmed.len == 0) return error.EmptyPresetName;
    if (trimmed.len > max_preset_name_bytes) return error.PresetNameTooLong;
    for (existing) |preset| {
        if (exclude_id) |eid| if (std.mem.eql(u8, preset.id, eid)) continue;
        if (std.ascii.eqlIgnoreCase(preset.name, trimmed)) return error.DuplicatePresetName;
    }
    return trimmed;
}

test "game presets store starts empty, creates default managed options, imports and applies across versions" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    var store = try Store.init(a, io, root);
    defer store.deinit();
    try std.testing.expectEqual(@as(usize, 0), store.presets().len);

    const created = try store.create("PVP 手感");
    const created_id = try a.dupe(u8, created.id);
    defer a.free(created_id);
    try std.testing.expectEqual(@as(usize, 1), store.presets().len);
    const default_content = try store.readContent(a, created_id);
    defer a.free(default_content);
    try std.testing.expectEqual(@as(usize, 0), game_options.countExtraEntries(default_content));
    try std.testing.expect(std.mem.indexOf(u8, default_content, "highContrast:false\n") != null);

    var paths = try instances.Paths.init(a, io, root);
    defer paths.deinit();
    try tmp.dir.createDirPath(io, ".minecraft/versions/SourceInst");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".minecraft/versions/SourceInst/options.txt",
        .data = "version:3953\nlang:zh_cn\nmouseSensitivity:0.7000\nkey_key.jump:key.keyboard.space\nmod_custom:1\n",
    });
    try store.importFromInstance(created_id, &paths, "SourceInst");
    const imported = try store.readContent(a, created_id);
    defer a.free(imported);
    try std.testing.expectEqual(@as(usize, 3), game_options.countExtraEntries(imported));

    try tmp.dir.createDirPath(io, ".minecraft/versions/OldInst");
    const old_inst: config.Instance = .{ .id = "old", .name = "OldInst", .minecraft_version = "1.8.9" };
    try store.applyToInstance(created_id, &paths, old_inst);
    const applied = try tmp.dir.readFileAlloc(io, ".minecraft/versions/OldInst/options.txt", a, .limited(4096));
    defer a.free(applied);
    try std.testing.expect(std.mem.indexOf(u8, applied, "lang:zh_CN\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, applied, "key_key.jump:key.keyboard.space") == null);
    try std.testing.expect(std.mem.indexOf(u8, applied, "mod_custom:1\n") != null);

    try store.rename(created_id, "通用配置");
    try std.testing.expectEqualStrings("通用配置", store.find(created_id).?.name);
    try std.testing.expect(try store.delete(created_id));
    try std.testing.expectEqual(@as(usize, 0), store.presets().len);
}
