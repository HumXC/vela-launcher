//! Persistent favorites and user-defined groups for online modpacks and resources.
const std = @import("std");
const config = @import("config.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

const favorites_rel_dir = ".vela";
const favorites_filename = "favorites.json";
const max_file_bytes = 2 * 1024 * 1024;
const max_group_name_bytes = 64;
const max_items = 2048;
const max_groups = 128;

pub const Provider = config.SourceKind;

pub const Kind = enum {
    modpack,
    mod,
    resourcepack,
    shader,

    pub fn label(self: Kind) []const u8 {
        return switch (self) {
            .modpack => "整合包",
            .mod => "模组",
            .resourcepack => "资源包",
            .shader => "光影",
        };
    }

    pub fn supportsGrouping(self: Kind) bool {
        return self != .modpack;
    }
};

pub const Group = struct {
    id: []const u8,
    name: []const u8,
};

pub const Item = struct {
    provider: Provider,
    kind: Kind,
    project_id: []const u8,
    name: []const u8,
    summary: []const u8 = "",
    official_page: []const u8 = "",
    icon_url: ?[]const u8 = null,
    group_id: ?[]const u8 = null,
    added_at_ms: i64 = 0,
};

pub const Document = struct {
    version: u32 = 1,
    groups: []const Group = &.{},
    items: []const Item = &.{},
};

pub const Error = error{
    EmptyGroupName,
    GroupNameTooLong,
    DuplicateGroupName,
    GroupNotFound,
    TooManyGroups,
    TooManyItems,
    GroupingNotSupported,
    ItemNotFound,
    InvalidProjectId,
};

pub const Store = struct {
    allocator: Allocator,
    io: Io,
    path: []u8,
    arena: std.heap.ArenaAllocator,
    doc: Document = .{},

    pub fn init(a: Allocator, io: Io, root: []const u8) !Store {
        const path = try std.fs.path.join(a, &.{ root, favorites_rel_dir, favorites_filename });
        errdefer a.free(path);
        var store: Store = .{
            .allocator = a,
            .io = io,
            .path = path,
            .arena = std.heap.ArenaAllocator.init(a),
            .doc = .{},
        };
        errdefer store.arena.deinit();
        store.loadFromDisk();
        return store;
    }

    pub fn deinit(self: *Store) void {
        self.arena.deinit();
        self.allocator.free(self.path);
        self.* = undefined;
    }

    pub fn snapshot(self: *const Store) *const Document {
        return &self.doc;
    }

    pub fn isFavorite(self: *const Store, provider: Provider, kind: Kind, project_id: []const u8) bool {
        return self.findItem(provider, kind, project_id) != null;
    }

    pub fn findItem(self: *const Store, provider: Provider, kind: Kind, project_id: []const u8) ?Item {
        for (self.doc.items) |item| {
            if (item.provider == provider and item.kind == kind and std.mem.eql(u8, item.project_id, project_id)) return item;
        }
        return null;
    }

    pub fn findGroup(self: *const Store, group_id: []const u8) ?Group {
        for (self.doc.groups) |group| {
            if (std.mem.eql(u8, group.id, group_id)) return group;
        }
        return null;
    }

    pub fn addOrUpdateItem(self: *Store, incoming: Item) !void {
        const project_id = std.mem.trim(u8, incoming.project_id, " \t\r\n");
        if (project_id.len == 0) return error.InvalidProjectId;

        var next_arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer next_arena.deinit();
        const aa = next_arena.allocator();

        const groups = try cloneGroups(aa, self.doc.groups);
        var items: std.ArrayList(Item) = .empty;

        var existing_index: ?usize = null;
        for (self.doc.items, 0..) |item, i| {
            if (item.provider == incoming.provider and item.kind == incoming.kind and std.mem.eql(u8, item.project_id, project_id)) {
                existing_index = i;
                break;
            }
        }
        if (existing_index == null and self.doc.items.len >= max_items) return error.TooManyItems;

        const effective_group: ?[]const u8 = if (incoming.kind.supportsGrouping()) blk: {
            const candidate = incoming.group_id orelse (if (existing_index) |idx| self.doc.items[idx].group_id else null);
            break :blk if (candidate) |gid| (if (hasGroup(groups, gid)) gid else null) else null;
        } else null;

        const effective_added = if (incoming.added_at_ms != 0)
            incoming.added_at_ms
        else if (existing_index) |idx|
            self.doc.items[idx].added_at_ms
        else
            0;

        const updated: Item = .{
            .provider = incoming.provider,
            .kind = incoming.kind,
            .project_id = project_id,
            .name = if (incoming.name.len > 0) incoming.name else project_id,
            .summary = incoming.summary,
            .official_page = incoming.official_page,
            .icon_url = incoming.icon_url,
            .group_id = effective_group,
            .added_at_ms = effective_added,
        };

        if (existing_index) |idx| {
            for (self.doc.items, 0..) |item, i| {
                try items.append(aa, try cloneItem(aa, if (i == idx) updated else item));
            }
        } else {
            try items.append(aa, try cloneItem(aa, updated));
            for (self.doc.items) |item| {
                try items.append(aa, try cloneItem(aa, item));
            }
        }

        const next_doc: Document = .{
            .version = 1,
            .groups = groups,
            .items = try items.toOwnedSlice(aa),
        };
        try self.commit(next_arena, next_doc);
    }

    pub fn toggleItem(self: *Store, incoming: Item) !bool {
        if (self.isFavorite(incoming.provider, incoming.kind, incoming.project_id)) {
            _ = try self.removeItem(incoming.provider, incoming.kind, incoming.project_id);
            return false;
        }
        try self.addOrUpdateItem(incoming);
        return true;
    }

    pub fn removeItem(self: *Store, provider: Provider, kind: Kind, project_id: []const u8) !bool {
        var found = false;
        for (self.doc.items) |item| {
            if (item.provider == provider and item.kind == kind and std.mem.eql(u8, item.project_id, project_id)) {
                found = true;
                break;
            }
        }
        if (!found) return false;

        var next_arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer next_arena.deinit();
        const aa = next_arena.allocator();

        const groups = try cloneGroups(aa, self.doc.groups);
        var items: std.ArrayList(Item) = .empty;
        for (self.doc.items) |item| {
            if (item.provider == provider and item.kind == kind and std.mem.eql(u8, item.project_id, project_id)) continue;
            try items.append(aa, try cloneItem(aa, item));
        }

        const next_doc: Document = .{
            .version = 1,
            .groups = groups,
            .items = try items.toOwnedSlice(aa),
        };
        try self.commit(next_arena, next_doc);
        return true;
    }

    pub fn setItemGroup(self: *Store, provider: Provider, kind: Kind, project_id: []const u8, group_id: ?[]const u8) !void {
        if (!kind.supportsGrouping()) return error.GroupingNotSupported;
        if (group_id) |gid| {
            if (self.findGroup(gid) == null) return error.GroupNotFound;
        }

        var found = false;
        for (self.doc.items) |item| {
            if (item.provider == provider and item.kind == kind and std.mem.eql(u8, item.project_id, project_id)) {
                found = true;
                break;
            }
        }
        if (!found) return error.ItemNotFound;

        var next_arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer next_arena.deinit();
        const aa = next_arena.allocator();

        const groups = try cloneGroups(aa, self.doc.groups);
        var items: std.ArrayList(Item) = .empty;
        for (self.doc.items) |item| {
            var copy = item;
            if (item.provider == provider and item.kind == kind and std.mem.eql(u8, item.project_id, project_id)) {
                copy.group_id = group_id;
            }
            try items.append(aa, try cloneItem(aa, copy));
        }

        const next_doc: Document = .{
            .version = 1,
            .groups = groups,
            .items = try items.toOwnedSlice(aa),
        };
        try self.commit(next_arena, next_doc);
    }

    pub fn createGroup(self: *Store, raw_name: []const u8) ![]const u8 {
        const name = try validateGroupName(raw_name, self.doc.groups, null);
        if (self.doc.groups.len >= max_groups) return error.TooManyGroups;

        var random: [8]u8 = undefined;
        try self.io.randomSecure(&random);

        var next_arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer next_arena.deinit();
        const aa = next_arena.allocator();

        const id = try std.fmt.allocPrint(aa, "grp-{s}", .{std.fmt.bytesToHex(random, .lower)});
        var groups: std.ArrayList(Group) = .empty;
        for (self.doc.groups) |group| {
            try groups.append(aa, .{
                .id = try aa.dupe(u8, group.id),
                .name = try aa.dupe(u8, group.name),
            });
        }
        try groups.append(aa, .{
            .id = id,
            .name = try aa.dupe(u8, name),
        });

        const items = try cloneItems(aa, self.doc.items);
        const next_doc: Document = .{
            .version = 1,
            .groups = try groups.toOwnedSlice(aa),
            .items = items,
        };
        try self.commit(next_arena, next_doc);
        return self.doc.groups[self.doc.groups.len - 1].id;
    }

    pub fn renameGroup(self: *Store, group_id: []const u8, raw_name: []const u8) !void {
        if (self.findGroup(group_id) == null) return error.GroupNotFound;
        const name = try validateGroupName(raw_name, self.doc.groups, group_id);

        var next_arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer next_arena.deinit();
        const aa = next_arena.allocator();

        var groups: std.ArrayList(Group) = .empty;
        for (self.doc.groups) |group| {
            try groups.append(aa, .{
                .id = try aa.dupe(u8, group.id),
                .name = try aa.dupe(u8, if (std.mem.eql(u8, group.id, group_id)) name else group.name),
            });
        }
        const items = try cloneItems(aa, self.doc.items);
        const next_doc: Document = .{
            .version = 1,
            .groups = try groups.toOwnedSlice(aa),
            .items = items,
        };
        try self.commit(next_arena, next_doc);
    }

    pub fn deleteGroup(self: *Store, group_id: []const u8) !bool {
        if (self.findGroup(group_id) == null) return false;

        var next_arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer next_arena.deinit();
        const aa = next_arena.allocator();

        var groups: std.ArrayList(Group) = .empty;
        for (self.doc.groups) |group| {
            if (std.mem.eql(u8, group.id, group_id)) continue;
            try groups.append(aa, .{
                .id = try aa.dupe(u8, group.id),
                .name = try aa.dupe(u8, group.name),
            });
        }
        var items: std.ArrayList(Item) = .empty;
        for (self.doc.items) |item| {
            var copy = item;
            if (copy.group_id) |gid| {
                if (std.mem.eql(u8, gid, group_id)) copy.group_id = null;
            }
            try items.append(aa, try cloneItem(aa, copy));
        }
        const next_doc: Document = .{
            .version = 1,
            .groups = try groups.toOwnedSlice(aa),
            .items = try items.toOwnedSlice(aa),
        };
        try self.commit(next_arena, next_doc);
        return true;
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
        if (parsed.version != 1) {
            next_arena.deinit();
            return;
        }

        // Sanitize loaded items: strip invalid/stale group references and grouping on modpacks.
        var valid_groups: std.ArrayList(Group) = .empty;
        for (parsed.groups) |group| {
            if (valid_groups.items.len >= max_groups) break;
            if (group.id.len == 0 or group.name.len == 0) continue;
            valid_groups.append(aa, group) catch {
                next_arena.deinit();
                return;
            };
        }
        var valid_items: std.ArrayList(Item) = .empty;
        for (parsed.items) |raw_item| {
            if (valid_items.items.len >= max_items) break;
            if (raw_item.project_id.len == 0) continue;
            var item = raw_item;
            if (!item.kind.supportsGrouping()) {
                item.group_id = null;
            } else if (item.group_id) |gid| {
                if (!hasGroup(valid_groups.items, gid)) item.group_id = null;
            }
            valid_items.append(aa, item) catch {
                next_arena.deinit();
                return;
            };
        }

        const groups_slice = valid_groups.toOwnedSlice(aa) catch {
            next_arena.deinit();
            return;
        };
        const items_slice = valid_items.toOwnedSlice(aa) catch {
            next_arena.deinit();
            return;
        };

        self.arena.deinit();
        self.arena = next_arena;
        self.doc = .{
            .version = 1,
            .groups = groups_slice,
            .items = items_slice,
        };
    }

    fn commit(self: *Store, next_arena: std.heap.ArenaAllocator, next_doc: Document) !void {
        const json = try std.json.Stringify.valueAlloc(self.allocator, next_doc, .{ .whitespace = .indent_2 });
        defer self.allocator.free(json);
        var atomic = try Dir.cwd().createFileAtomic(self.io, self.path, .{ .make_path = true, .replace = true });
        defer atomic.deinit(self.io);
        try atomic.file.writeStreamingAll(self.io, json);
        try atomic.file.sync(self.io);
        try atomic.replace(self.io);

        self.arena.deinit();
        self.arena = next_arena;
        self.doc = next_doc;
    }
};

fn validateGroupName(raw_name: []const u8, existing: []const Group, exclude_id: ?[]const u8) Error![]const u8 {
    const trimmed = std.mem.trim(u8, raw_name, " \t\r\n");
    if (trimmed.len == 0) return error.EmptyGroupName;
    if (trimmed.len > max_group_name_bytes) return error.GroupNameTooLong;
    for (existing) |group| {
        if (exclude_id) |eid| if (std.mem.eql(u8, group.id, eid)) continue;
        if (std.ascii.eqlIgnoreCase(group.name, trimmed)) return error.DuplicateGroupName;
    }
    return trimmed;
}

fn hasGroup(groups: []const Group, group_id: []const u8) bool {
    for (groups) |group| if (std.mem.eql(u8, group.id, group_id)) return true;
    return false;
}

fn cloneGroups(aa: Allocator, groups: []const Group) ![]const Group {
    const out = try aa.alloc(Group, groups.len);
    for (groups, out) |group, *dst| {
        dst.* = .{
            .id = try aa.dupe(u8, group.id),
            .name = try aa.dupe(u8, group.name),
        };
    }
    return out;
}

fn cloneItem(aa: Allocator, item: Item) !Item {
    return .{
        .provider = item.provider,
        .kind = item.kind,
        .project_id = try aa.dupe(u8, item.project_id),
        .name = try aa.dupe(u8, item.name),
        .summary = try aa.dupe(u8, item.summary),
        .official_page = try aa.dupe(u8, item.official_page),
        .icon_url = if (item.icon_url) |url| try aa.dupe(u8, url) else null,
        .group_id = if (item.group_id) |gid| try aa.dupe(u8, gid) else null,
        .added_at_ms = item.added_at_ms,
    };
}

fn cloneItems(aa: Allocator, items: []const Item) ![]const Item {
    const out = try aa.alloc(Item, items.len);
    for (items, out) |item, *dst| dst.* = try cloneItem(aa, item);
    return out;
}

test "favorites store persists items groups and ungroups on group deletion" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [4096]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];

    {
        var store = try Store.init(a, io, root);
        defer store.deinit();

        try std.testing.expectEqual(@as(usize, 0), store.snapshot().items.len);
        try std.testing.expectEqual(@as(usize, 0), store.snapshot().groups.len);

        try std.testing.expectError(error.EmptyGroupName, store.createGroup("   "));
        const gid_owned = try a.dupe(u8, try store.createGroup("性能优化"));
        defer a.free(gid_owned);
        try std.testing.expectError(error.DuplicateGroupName, store.createGroup("性能优化"));

        // Add mod and assign group
        try store.addOrUpdateItem(.{
            .provider = .modrinth,
            .kind = .mod,
            .project_id = "AANobbMI",
            .name = "Sodium",
            .summary = "Modern rendering engine",
            .official_page = "https://modrinth.com/mod/sodium",
            .group_id = gid_owned,
        });
        // Add modpack: group_id is stripped automatically
        try store.addOrUpdateItem(.{
            .provider = .modrinth,
            .kind = .modpack,
            .project_id = "1KVo5zza",
            .name = "Fabulously Optimized",
            .summary = "Performance modpack",
            .group_id = gid_owned,
        });

        try std.testing.expect(store.isFavorite(.modrinth, .mod, "AANobbMI"));
        try std.testing.expect(store.isFavorite(.modrinth, .modpack, "1KVo5zza"));
        try std.testing.expectEqualStrings(gid_owned, store.findItem(.modrinth, .mod, "AANobbMI").?.group_id.?);
        try std.testing.expect(store.findItem(.modrinth, .modpack, "1KVo5zza").?.group_id == null);
        try std.testing.expectError(error.GroupingNotSupported, store.setItemGroup(.modrinth, .modpack, "1KVo5zza", gid_owned));

        // Rename group
        try store.renameGroup(gid_owned, "核心优化");
        try std.testing.expectEqualStrings("核心优化", store.findGroup(gid_owned).?.name);
    }

    // Reload from disk and verify persistence + group deletion ungrouping
    {
        var reloaded = try Store.init(a, io, root);
        defer reloaded.deinit();

        try std.testing.expectEqual(@as(usize, 2), reloaded.snapshot().items.len);
        try std.testing.expectEqual(@as(usize, 1), reloaded.snapshot().groups.len);
        const gid = try a.dupe(u8, reloaded.snapshot().groups[0].id);
        defer a.free(gid);
        try std.testing.expectEqualStrings("核心优化", reloaded.snapshot().groups[0].name);
        try std.testing.expectEqualStrings(gid, reloaded.findItem(.modrinth, .mod, "AANobbMI").?.group_id.?);

        // Delete group -> item remains favorited but becomes ungrouped
        try std.testing.expect(try reloaded.deleteGroup(gid));
        try std.testing.expectEqual(@as(usize, 0), reloaded.snapshot().groups.len);
        try std.testing.expect(reloaded.isFavorite(.modrinth, .mod, "AANobbMI"));
        try std.testing.expect(reloaded.findItem(.modrinth, .mod, "AANobbMI").?.group_id == null);

        // Toggle removes existing item
        try std.testing.expect(!(try reloaded.toggleItem(.{
            .provider = .modrinth,
            .kind = .mod,
            .project_id = "AANobbMI",
            .name = "Sodium",
        })));
        try std.testing.expect(!reloaded.isFavorite(.modrinth, .mod, "AANobbMI"));
    }
}
