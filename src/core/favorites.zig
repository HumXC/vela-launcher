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
    group_ids: []const []const u8 = &.{},
    added_at_ms: i64 = 0,

    pub fn hasGroup(self: Item, group_id: []const u8) bool {
        for (self.group_ids) |gid| {
            if (std.mem.eql(u8, gid, group_id)) return true;
        }
        return false;
    }

    pub fn isUngrouped(self: Item) bool {
        return self.group_ids.len == 0;
    }
};

const DiskItem = struct {
    provider: Provider,
    kind: Kind,
    project_id: []const u8,
    name: []const u8,
    summary: []const u8 = "",
    official_page: []const u8 = "",
    icon_url: ?[]const u8 = null,
    group_id: ?[]const u8 = null,
    group_ids: []const []const u8 = &.{},
    added_at_ms: i64 = 0,
};

const DiskDocument = struct {
    version: u32 = 1,
    groups: []const Group = &.{},
    items: []const DiskItem = &.{},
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

        const candidate_groups: []const []const u8 = if (incoming.kind.supportsGrouping())
            (if (incoming.group_ids.len > 0) incoming.group_ids else if (existing_index) |idx| self.doc.items[idx].group_ids else &.{})
        else
            &.{};
        const effective_groups = try sanitizeGroupIds(aa, groups, candidate_groups, null);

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
            .group_ids = effective_groups,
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
        const single_slice: [1][]const u8 = if (group_id) |gid| .{gid} else .{""};
        for (self.doc.items) |item| {
            var copy = item;
            if (item.provider == provider and item.kind == kind and std.mem.eql(u8, item.project_id, project_id)) {
                copy.group_ids = if (group_id != null) &single_slice else &.{};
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

    pub fn clearItemGroups(self: *Store, provider: Provider, kind: Kind, project_id: []const u8) !void {
        return self.setItemGroup(provider, kind, project_id, null);
    }

    pub fn toggleItemGroup(self: *Store, provider: Provider, kind: Kind, project_id: []const u8, group_id: []const u8) !bool {
        if (!kind.supportsGrouping()) return error.GroupingNotSupported;
        if (self.findGroup(group_id) == null) return error.GroupNotFound;

        var found_item: ?Item = null;
        for (self.doc.items) |item| {
            if (item.provider == provider and item.kind == kind and std.mem.eql(u8, item.project_id, project_id)) {
                found_item = item;
                break;
            }
        }
        const target = found_item orelse return error.ItemNotFound;
        const adding = !target.hasGroup(group_id);

        var next_arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer next_arena.deinit();
        const aa = next_arena.allocator();

        const groups = try cloneGroups(aa, self.doc.groups);
        var items: std.ArrayList(Item) = .empty;
        for (self.doc.items) |item| {
            if (item.provider == provider and item.kind == kind and std.mem.eql(u8, item.project_id, project_id)) {
                var next_gids: std.ArrayList([]const u8) = .empty;
                for (item.group_ids) |gid| {
                    if (!adding and std.mem.eql(u8, gid, group_id)) continue;
                    try next_gids.append(aa, try aa.dupe(u8, gid));
                }
                if (adding) {
                    try next_gids.append(aa, try aa.dupe(u8, group_id));
                }
                var copy = item;
                copy.group_ids = try next_gids.toOwnedSlice(aa);
                try items.append(aa, try cloneItem(aa, copy));
            } else {
                try items.append(aa, try cloneItem(aa, item));
            }
        }

        const next_doc: Document = .{
            .version = 1,
            .groups = groups,
            .items = try items.toOwnedSlice(aa),
        };
        try self.commit(next_arena, next_doc);
        return adding;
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
            var next_gids: std.ArrayList([]const u8) = .empty;
            for (item.group_ids) |gid| {
                if (std.mem.eql(u8, gid, group_id)) continue;
                try next_gids.append(aa, gid);
            }
            var copy = item;
            copy.group_ids = try next_gids.toOwnedSlice(aa);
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
        const parsed = std.json.parseFromSliceLeaky(DiskDocument, aa, bytes, .{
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
            const gids: []const []const u8 = if (raw_item.kind.supportsGrouping())
                sanitizeGroupIds(aa, valid_groups.items, raw_item.group_ids, raw_item.group_id) catch {
                    next_arena.deinit();
                    return;
                }
            else
                &.{};
            valid_items.append(aa, .{
                .provider = raw_item.provider,
                .kind = raw_item.kind,
                .project_id = raw_item.project_id,
                .name = raw_item.name,
                .summary = raw_item.summary,
                .official_page = raw_item.official_page,
                .icon_url = raw_item.icon_url,
                .group_ids = gids,
                .added_at_ms = raw_item.added_at_ms,
            }) catch {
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

fn sanitizeGroupIds(aa: Allocator, valid_groups: []const Group, raw_ids: []const []const u8, legacy_id: ?[]const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (raw_ids) |gid| {
        if (!hasGroup(valid_groups, gid)) continue;
        var dup = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing, gid)) {
                dup = true;
                break;
            }
        }
        if (!dup) try out.append(aa, try aa.dupe(u8, gid));
    }
    if (legacy_id) |gid| {
        if (hasGroup(valid_groups, gid)) {
            var dup = false;
            for (out.items) |existing| {
                if (std.mem.eql(u8, existing, gid)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) try out.append(aa, try aa.dupe(u8, gid));
        }
    }
    return try out.toOwnedSlice(aa);
}

fn cloneItem(aa: Allocator, item: Item) !Item {
    const gids = try aa.alloc([]const u8, item.group_ids.len);
    for (item.group_ids, gids) |gid, *dst| dst.* = try aa.dupe(u8, gid);
    return .{
        .provider = item.provider,
        .kind = item.kind,
        .project_id = try aa.dupe(u8, item.project_id),
        .name = try aa.dupe(u8, item.name),
        .summary = try aa.dupe(u8, item.summary),
        .official_page = try aa.dupe(u8, item.official_page),
        .icon_url = if (item.icon_url) |url| try aa.dupe(u8, url) else null,
        .group_ids = gids,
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

        const gid2_owned = try a.dupe(u8, try store.createGroup("生存必装"));
        defer a.free(gid2_owned);

        // Add mod and assign multiple groups
        try store.addOrUpdateItem(.{
            .provider = .modrinth,
            .kind = .mod,
            .project_id = "AANobbMI",
            .name = "Sodium",
            .summary = "Modern rendering engine",
            .official_page = "https://modrinth.com/mod/sodium",
            .group_ids = &.{gid_owned},
        });
        try std.testing.expect(try store.toggleItemGroup(.modrinth, .mod, "AANobbMI", gid2_owned));
        // Add modpack: group_ids is stripped automatically
        try store.addOrUpdateItem(.{
            .provider = .modrinth,
            .kind = .modpack,
            .project_id = "1KVo5zza",
            .name = "Fabulously Optimized",
            .summary = "Performance modpack",
            .group_ids = &.{gid_owned},
        });

        try std.testing.expect(store.isFavorite(.modrinth, .mod, "AANobbMI"));
        try std.testing.expect(store.isFavorite(.modrinth, .modpack, "1KVo5zza"));
        const mod_item = store.findItem(.modrinth, .mod, "AANobbMI").?;
        try std.testing.expectEqual(@as(usize, 2), mod_item.group_ids.len);
        try std.testing.expect(mod_item.hasGroup(gid_owned));
        try std.testing.expect(mod_item.hasGroup(gid2_owned));
        try std.testing.expect(store.findItem(.modrinth, .modpack, "1KVo5zza").?.isUngrouped());
        try std.testing.expectError(error.GroupingNotSupported, store.setItemGroup(.modrinth, .modpack, "1KVo5zza", gid_owned));
        try std.testing.expectError(error.GroupingNotSupported, store.toggleItemGroup(.modrinth, .modpack, "1KVo5zza", gid_owned));

        // Rename group
        try store.renameGroup(gid_owned, "核心优化");
        try std.testing.expectEqualStrings("核心优化", store.findGroup(gid_owned).?.name);
    }

    // Reload from disk and verify multi-group persistence + group deletion keeps remaining groups
    {
        var reloaded = try Store.init(a, io, root);
        defer reloaded.deinit();

        try std.testing.expectEqual(@as(usize, 2), reloaded.snapshot().items.len);
        try std.testing.expectEqual(@as(usize, 2), reloaded.snapshot().groups.len);
        const gid1 = try a.dupe(u8, reloaded.snapshot().groups[0].id);
        defer a.free(gid1);
        const gid2 = try a.dupe(u8, reloaded.snapshot().groups[1].id);
        defer a.free(gid2);
        try std.testing.expectEqualStrings("核心优化", reloaded.snapshot().groups[0].name);
        try std.testing.expect(reloaded.findItem(.modrinth, .mod, "AANobbMI").?.hasGroup(gid1));
        try std.testing.expect(reloaded.findItem(.modrinth, .mod, "AANobbMI").?.hasGroup(gid2));

        // Delete first group -> item remains in second group
        try std.testing.expect(try reloaded.deleteGroup(gid1));
        try std.testing.expectEqual(@as(usize, 1), reloaded.snapshot().groups.len);
        try std.testing.expect(!reloaded.findItem(.modrinth, .mod, "AANobbMI").?.hasGroup(gid1));
        try std.testing.expect(reloaded.findItem(.modrinth, .mod, "AANobbMI").?.hasGroup(gid2));

        // Toggle off second group -> item becomes ungrouped
        try std.testing.expect(!(try reloaded.toggleItemGroup(.modrinth, .mod, "AANobbMI", gid2)));
        try std.testing.expect(reloaded.isFavorite(.modrinth, .mod, "AANobbMI"));
        try std.testing.expect(reloaded.findItem(.modrinth, .mod, "AANobbMI").?.isUngrouped());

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
