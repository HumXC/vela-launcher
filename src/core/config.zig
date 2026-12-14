//! Owned launcher configuration at <launcher root>/.vela/config.json.
//! This module stores credential references only, never credentials.
const std = @import("std");
const builtin = @import("builtin");
const credentials = @import("credentials.zig");
pub const appearance = @import("appearance.zig");
pub const proxy_config = @import("proxy_config.zig");
pub const home_tiles = @import("home_tiles.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const max_json = 4 * 1024 * 1024;
const max_entries = 4096;
const min_memory_mb = 256;
const max_memory_mb = 1024 * 1024;

pub const Language = enum { system, zh_cn, en_us };
pub const DownloadMirror = @import("download_mirror.zig").Mode;
pub const ContentMirror = @import("download_mirror.zig").ContentMode;
pub const GithubMirror = @import("download_mirror.zig").GithubMode;
pub const UpdateChannel = home_tiles.UpdateChannel;
pub const GameLaunchBehavior = enum { hide_launcher, keep_open };
pub const GameExitBehavior = enum { restore_launcher, exit_launcher };
pub const Loader = enum { vanilla, fabric, forge, neoforge, quilt };
pub const SourceKind = enum { modrinth, curseforge };
pub const Origin = struct {
    kind: SourceKind,
    project_id: []const u8,
    version_id: []const u8,
};
pub const Instance = struct {
    id: []const u8,
    name: []const u8,
    minecraft_version: []const u8,
    loader: Loader = .vanilla,
    loader_version: ?[]const u8 = null,
    java_path: ?[]const u8 = null,
    min_memory_mb: ?u32 = null,
    max_memory_mb: ?u32 = null,
    debug_launch: bool = false,
    disable_forge_early_window: bool = true,
    origin: ?Origin = null,
};
pub const Server = struct {
    id: []const u8,
    name: []const u8,
    address: []const u8,
    port: u16 = 25565,
    instance_id: ?[]const u8 = null,
    show_icon: bool = true,
};
pub const AccountKind = enum { offline, microsoft };
pub const Account = struct {
    id: []const u8,
    name: []const u8,
    uuid: []const u8,
    kind: AccountKind = .offline,
    credential_ref: ?[]const u8 = null,
};
pub const Settings = struct {
    language: Language = .system,
    proxy: proxy_config.Settings = .{},
    proxy_pending_credential_ref: ?[]const u8 = null,
    game_launch_behavior: GameLaunchBehavior = .hide_launcher,
    game_exit_behavior: GameExitBehavior = .restore_launcher,
    default_memory_mb: u32 = 2048,
    download_connections: u16 = 8,
    download_mirror: DownloadMirror = .official,
    content_mirror: ContentMirror = .official,
    github_mirror: GithubMirror = .official,
    github_mirror_custom: []const u8 = "",
    auto_check_update: bool = true,
    update_channel: UpdateChannel = .stable,
    disable_update_install: ?bool = null,
    microsoft_client_id: []const u8 = "",
    curseforge_enabled: bool = false,
    curseforge_credential_ref: ?[]const u8 = null,
    curseforge_terms_approved: bool = false,
    resource_list_view: bool = false,
    home: home_tiles.Settings = .{},

    pub fn effectiveDisableUpdateInstall(self: Settings) bool {
        return self.disable_update_install orelse @import("build_options").disable_update_install_default;
    }
};
pub const max_recent_launches = 16;
pub const RecentLaunch = struct {
    account_id: ?[]const u8 = null,
    instance_id: ?[]const u8 = null,
    server_id: ?[]const u8 = null,
    world_folder: ?[]const u8 = null,
    launched_at_ms: i64 = 0,
};

pub const Document = struct {
    schema_version: u32 = 1,
    settings: Settings = .{},
    appearance: appearance.Settings = .{},
    instances: []const Instance = &.{},
    servers: []const Server = &.{},
    accounts: []const Account = &.{},
    selected_instance: ?[]const u8 = null,
    selected_account: ?[]const u8 = null,
    selected_server: ?[]const u8 = null,
    selected_world: ?[]const u8 = null,
    home_pages: ?[]const home_tiles.Page = null,
    recent_launches: []const RecentLaunch = &.{},
};

fn optStrEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

/// Prepends `entry` to the recent launch history, deduplicating by target
/// `(instance_id, server_id, world_folder)` and capping length at `max_recent_launches`.
pub fn recordRecentLaunch(a: Allocator, current: []const RecentLaunch, entry: RecentLaunch) ![]RecentLaunch {
    var list: std.ArrayList(RecentLaunch) = .empty;
    errdefer list.deinit(a);
    try list.append(a, entry);
    for (current) |item| {
        if (list.items.len >= max_recent_launches) break;
        const same_target = optStrEql(item.instance_id, entry.instance_id) and
            optStrEql(item.server_id, entry.server_id) and
            optStrEql(item.world_folder, entry.world_folder);
        if (same_target) continue;
        try list.append(a, item);
    }
    return list.toOwnedSlice(a);
}

/// A portable directory component, with a 200-byte UTF-8 limit.
/// ASCII case folding is used separately for uniqueness, not Unicode folding.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 200 or !std.unicode.utf8ValidateSlice(id)) return false;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    if (id[id.len - 1] == '.' or id[id.len - 1] == ' ') return false;
    var it = std.unicode.Utf8View.initUnchecked(id).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return false;
        if (cp < 128 and std.mem.indexOfScalar(u8, "<>:\"/\\|?*", @intCast(cp)) != null) return false;
    }
    // Device names remain reserved before an extension and with stem spaces.
    const end = std.mem.indexOfScalar(u8, id, '.') orelse id.len;
    const stem = std.mem.trimEnd(u8, id[0..end], " ");
    for ([_][]const u8{ "CON", "PRN", "AUX", "NUL", "CLOCK$", "CONIN$", "CONOUT$" }) |name| {
        if (std.ascii.eqlIgnoreCase(stem, name)) return false;
    }
    if (stem.len >= 4 and (std.ascii.eqlIgnoreCase(stem[0..3], "COM") or std.ascii.eqlIgnoreCase(stem[0..3], "LPT"))) {
        if (stem.len == 4 and stem[3] >= '1' and stem[3] <= '9') return false;
        // Windows also reserves the superscript digits 1, 2, and 3.
        if (stem.len == 5 and stem[3] == 0xc2 and (stem[4] == 0xb9 or stem[4] == 0xb2 or stem[4] == 0xb3)) return false;
    }
    return true;
}

fn validText(text: []const u8, limit: usize, allow_empty: bool) bool {
    if ((!allow_empty and text.len == 0) or text.len > limit or !std.unicode.utf8ValidateSlice(text)) return false;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepoint()) |cp| if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return false;
    return true;
}

fn validMemory(memory: u32) bool {
    return memory >= min_memory_mb and memory <= max_memory_mb;
}

fn checkIds(comptime T: type, items: []const T) !void {
    if (items.len > max_entries) return error.TooManyEntries;
    for (items, 0..) |item, i| {
        if (!validId(item.id)) return error.InvalidId;
        for (items[0..i]) |previous| {
            if (std.ascii.eqlIgnoreCase(previous.id, item.id)) return error.DuplicateId;
        }
    }
}

fn containsId(comptime T: type, items: []const T, id: []const u8) bool {
    // References use exact spelling; case folding only prevents collisions.
    for (items) |item| if (std.mem.eql(u8, item.id, id)) return true;
    return false;
}

fn validate(doc: Document) !void {
    if (doc.schema_version != 1) return error.UnsupportedSchemaVersion;
    try appearance.validate(doc.appearance);
    try proxy_config.validate(doc.settings.proxy);
    if (doc.settings.proxy_pending_credential_ref) |reference| if (!credentials.validateReference(reference)) return error.InvalidProxyCredential;
    if (!validMemory(doc.settings.default_memory_mb)) return error.InvalidMemory;
    if (doc.settings.download_connections == 0 or doc.settings.download_connections > 64) return error.InvalidDownloadConnections;
    if (!validText(doc.settings.microsoft_client_id, 4096, true)) return error.InvalidClientId;
    if (!validText(doc.settings.github_mirror_custom, 512, true) or !@import("download_mirror.zig").validCustomGithubPrefix(doc.settings.github_mirror_custom)) return error.InvalidGithubMirror;
    if (doc.settings.curseforge_credential_ref) |ref| {
        if (!credentials.validateReference(ref)) return error.InvalidCredentialRef;
    }
    try checkIds(Instance, doc.instances);
    try checkIds(Server, doc.servers);
    try checkIds(Account, doc.accounts);
    for (doc.instances, 0..) |instance, i| {
        if (!validId(instance.name)) return error.InvalidInstanceName;
        for (doc.instances[0..i]) |previous| {
            if (std.ascii.eqlIgnoreCase(previous.name, instance.name)) return error.DuplicateInstanceName;
        }
        if (!validText(instance.minecraft_version, 200, false)) return error.InvalidMinecraftVersion;
        if (instance.loader_version) |version| {
            if (!validText(version, 200, false)) return error.InvalidLoaderVersion;
        } else if (instance.loader != .vanilla) return error.InvalidLoaderVersion;
        if (instance.java_path) |path| if (!validText(path, 4096, false)) return error.InvalidJavaPath;
        if (instance.min_memory_mb) |memory| if (!validMemory(memory)) return error.InvalidMemory;
        if (instance.max_memory_mb) |memory| if (!validMemory(memory)) return error.InvalidMemory;
        if (instance.min_memory_mb) |minimum| {
            if (minimum > (instance.max_memory_mb orelse doc.settings.default_memory_mb)) return error.InvalidMemory;
        }
        if (instance.origin) |origin| {
            if (!validText(origin.project_id, 4096, false) or !validText(origin.version_id, 4096, false)) return error.InvalidOrigin;
        }
    }
    for (doc.servers) |server| {
        if (!validText(server.name, 200, false)) return error.InvalidServerName;
        if (!validText(server.address, 4096, false) or std.mem.indexOfAny(u8, server.address, " /\\") != null) return error.InvalidServerAddress;
        if (server.port == 0) return error.InvalidServerPort;
        if (server.instance_id) |id| if (!containsId(Instance, doc.instances, id)) return error.DanglingServerInstance;
    }
    for (doc.accounts) |account| {
        if (!validText(account.name, 200, false)) return error.InvalidAccountName;
        if (!validText(account.uuid, 200, false)) return error.InvalidAccountUuid;
        if (account.credential_ref) |ref| if (!validText(ref, 4096, false)) return error.InvalidCredentialRef;
    }
    if (doc.selected_instance) |id| if (!containsId(Instance, doc.instances, id)) return error.InvalidSelectedInstance;
    if (doc.selected_server) |id| if (!containsId(Server, doc.servers, id)) return error.InvalidSelectedServer;
    if (doc.selected_account) |id| if (!containsId(Account, doc.accounts, id)) return error.InvalidSelectedAccount;
    if (doc.selected_world) |folder| {
        if (!validText(folder, 200, false) or std.mem.indexOfAny(u8, folder, "/\\") != null or std.mem.eql(u8, folder, ".") or std.mem.eql(u8, folder, "..")) return error.InvalidSelectedWorld;
    }
    if (!doc.settings.home.valid()) return error.InvalidHomeGrid;
    if (doc.home_pages) |pages| try home_tiles.validateWithGrid(pages, doc.settings.home.gridSize());
    if (doc.recent_launches.len > max_recent_launches) return error.TooManyEntries;
    for (doc.recent_launches) |entry| {
        if (entry.account_id) |v| if (!validText(v, 200, false)) return error.InvalidId;
        if (entry.instance_id) |v| if (!validText(v, 200, false)) return error.InvalidId;
        if (entry.server_id) |v| if (!validText(v, 200, false)) return error.InvalidId;
        if (entry.world_folder) |v| if (!validText(v, 200, false)) return error.InvalidSelectedWorld;
    }
}

fn serialize(a: Allocator, doc: Document) ![]u8 {
    const bytes = try std.json.Stringify.valueAlloc(a, doc, .{
        .whitespace = .indent_2,
        .emit_null_optional_fields = false,
    });
    errdefer a.free(bytes);
    if (bytes.len > max_json) return error.ConfigTooLarge;
    return bytes;
}

fn parse(a: Allocator, bytes: []const u8) !std.json.Parsed(Document) {
    // Check the version before decoding newer fields or enum values.
    const header = try std.json.parseFromSlice(struct { schema_version: u32 }, a, bytes, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
    defer header.deinit();
    if (header.value.schema_version != 1) return error.UnsupportedSchemaVersion;
    const parsed = try std.json.parseFromSlice(Document, a, bytes, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
        .max_value_len = max_json,
    });
    errdefer parsed.deinit();
    try validate(parsed.value);
    return parsed;
}

fn initDefaults(a: Allocator) !std.json.Parsed(Document) {
    const arena = try a.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(a);
    return .{ .arena = arena, .value = .{} };
}

// Keep the lock inode forever; unlinking it would split cooperating writers.
// flock is attached to this open description on POSIX and released on crash/close.
const RootWriter = struct {
    directory: Dir,
    file: std.Io.File,
    const leaf = ".vela-writer.lock";

    fn acquire(io: std.Io, path: []const u8) !RootWriter {
        const directory = try Dir.cwd().openDir(io, path, .{});
        errdefer directory.close(io);
        const file = directory.openFile(io, leaf, .{ .mode = .read_write, .follow_symlinks = false, .allow_directory = false }) catch |err| blk: {
            if (err != error.FileNotFound) return err;
            break :blk directory.createFile(io, leaf, .{ .read = true, .exclusive = true }) catch |create_err| {
                if (create_err != error.PathAlreadyExists) return create_err;
                break :blk try directory.openFile(io, leaf, .{ .mode = .read_write, .follow_symlinks = false, .allow_directory = false });
            };
        };
        errdefer file.close(io);
        if ((try file.stat(io)).kind != .file) return error.InvalidRootWriterLock;
        if (!try file.tryLock(io, .exclusive)) return error.LauncherRootInUse;
        const writer: RootWriter = .{ .directory = directory, .file = file };
        try writer.recheckLock(io);
        return writer;
    }

    fn recheckLock(self: RootWriter, io: std.Io) !void {
        const named = try self.directory.statFile(io, leaf, .{ .follow_symlinks = false });
        if (named.kind != .file or named.inode != (try self.file.stat(io)).inode) return error.RootWriterLockChanged;
    }

    fn recheck(self: RootWriter, io: std.Io, root: []const u8) !void {
        try self.recheckLock(io);
        const named = try Dir.cwd().statFile(io, root, .{ .follow_symlinks = false });
        if (named.kind != .directory or named.inode != (try self.directory.stat(io)).inode) return error.LauncherRootChanged;
    }

    fn close(self: RootWriter, io: std.Io) void {
        self.file.close(io);
        self.directory.close(io);
    }
};

/// Single-owner root writer. Calls must be serialized by the caller.
/// The lifetime lock also protects reference publication through vault cleanup.
pub const Store = struct {
    a: Allocator,
    io: std.Io,
    root: []const u8,
    file: []const u8,
    state: std.json.Parsed(Document),
    writer: ?RootWriter = null,
    existed_on_open: bool = true,

    /// Owns the canonical launcher root, all parsed data, and its exclusive writer.
    /// Creates/opens only the persistent root lock; never creates or rewrites config.
    /// A competing Store fails with LauncherRootInUse before reading any references.
    /// Only a missing config gives defaults; all other load errors propagate.
    pub fn init(a: Allocator, io: std.Io, root: []const u8) !Store {
        if (!validText(root, 4096, false)) return error.InvalidRoot;
        const writer = try RootWriter.acquire(io, root);
        errdefer writer.close(io);
        var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const root_len = try writer.directory.realPath(io, &root_buffer);
        const owned_root = try a.dupe(u8, root_buffer[0..root_len]);
        errdefer a.free(owned_root);
        const file = try std.fs.path.join(a, &.{ owned_root, ".vela", "config.json" });
        errdefer a.free(file);
        const stat = Dir.cwd().statFile(io, file, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                return .{ .a = a, .io = io, .root = owned_root, .file = file, .state = try initDefaults(a), .writer = writer, .existed_on_open = false };
            },
            else => return err,
        };
        if (stat.kind != .file) return error.InvalidConfigFile;
        if (stat.size > max_json) return error.ConfigTooLarge;
        const bytes = try Dir.cwd().readFileAlloc(io, file, a, .limited(max_json));
        defer a.free(bytes);
        return .{ .a = a, .io = io, .root = owned_root, .file = file, .state = try parse(a, bytes), .writer = writer };
    }

    /// Separate from read-only init. App calls this before any worker or consumer.
    pub fn prepareStorage(self: *Store) !void {
        try self.recheckWriter();
    }

    pub fn deinit(self: *Store) void {
        self.state.deinit();
        if (self.writer) |writer| writer.close(self.io);
        self.a.free(self.file);
        self.a.free(self.root);
        self.* = undefined;
    }

    /// Borrowed snapshot, valid until a successful update, reconcile, or deinit.
    /// While publication is uncertain this may differ from the disk document.
    pub fn snapshot(self: *const Store) *const Document {
        return &self.state.value;
    }

    /// Clones before writing; errors leave the in-memory snapshot untouched.
    pub fn update(self: *Store, document: Document) !void {
        try validate(document);
        const bytes = try serialize(self.a, document);
        defer self.a.free(bytes);
        const next = try parse(self.a, bytes);
        errdefer next.deinit();
        try self.save(bytes);
        self.state.deinit();
        self.state = next;
    }

    /// Reloads the existing valid disk document into memory.
    pub fn reconcile(self: *Store) !void {
        try self.recheckWriter();
        const stat = try Dir.cwd().statFile(self.io, self.file, .{});
        if (stat.kind != .file) return error.InvalidConfigFile;
        if (stat.size > max_json) return error.ConfigTooLarge;
        const bytes = try Dir.cwd().readFileAlloc(self.io, self.file, self.a, .limited(max_json));
        defer self.a.free(bytes);
        const next = try parse(self.a, bytes);
        errdefer next.deinit();
        self.state.deinit();
        self.state = next;
    }

    pub fn recover(self: *Store) !void {
        try self.recheckWriter();
        if (Dir.cwd().statFile(self.io, self.file, .{})) |_| {
            return self.reconcile();
        } else |err| if (err != error.FileNotFound) return err;
        const bytes = try serialize(self.a, self.state.value);
        defer self.a.free(bytes);
        try self.save(bytes);
    }

    fn recheckWriter(self: *Store) !void {
        if (self.writer) |writer| try writer.recheck(self.io, self.root);
    }

    fn save(self: *Store, bytes: []const u8) !void {
        try self.recheckWriter();
        const base = try Dir.cwd().createDirPathOpen(self.io, self.root, .{ .open_options = .{ .iterate = true } });
        defer base.close(self.io);
        const dir = try base.createDirPathOpen(self.io, ".vela", .{ .open_options = .{ .iterate = true } });
        defer dir.close(self.io);
        var atomic = try dir.createFileAtomic(self.io, "config.json", .{ .replace = true });
        defer atomic.deinit(self.io);
        try atomic.file.writeStreamingAll(self.io, bytes);
        try atomic.file.sync(self.io);
        try syncDir(base, self.io);
        try atomic.replace(self.io);
        try syncDir(dir, self.io);
    }
};

fn syncDir(dir: Dir, io: std.Io) !void {
    try @import("atomic_store.zig").syncDir(io, dir);
}

fn testRoot(tmp: *std.testing.TmpDir) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    return std.testing.allocator.dupe(u8, buffer[0..len]);
}

const sample: Document = .{
    .settings = .{ .game_exit_behavior = .exit_launcher, .curseforge_enabled = true, .microsoft_client_id = "client-id" },
    .instances = &.{.{
        .id = "game",
        .name = "My World",
        .minecraft_version = "1.21.5",
        .loader = .fabric,
        .loader_version = "0.16.10",
        .java_path = "/java/bin/java",
        .min_memory_mb = 1024,
        .max_memory_mb = 4096,
        .debug_launch = true,
        .origin = .{ .kind = .modrinth, .project_id = "project", .version_id = "release" },
    }},
    .servers = &.{.{ .id = "game", .name = "Friends", .address = "localhost", .instance_id = "game" }},
    .accounts = &.{.{ .id = "game", .name = "Player", .uuid = "uuid", .kind = .microsoft, .credential_ref = "vault:player" }},
    .selected_instance = "game",
    .selected_server = "game",
    .selected_account = "game",
};

test "portable IDs permit Unicode and reject unsafe directory components" {
    for ([_][]const u8{ "world", "My World", "\xe4\xb8\x96\xe7\x95\x8c", "com0", "lpt10", "console", "ok.name" }) |id| try std.testing.expect(validId(id));
    for ([_][]const u8{ "", ".", "..", "a/b", "a\\b", "a:b", "a*", "a?", "a|", "a<", "a>", "a\"", "name.", "name ", "a\x00b", "a\x1fb", "a\x7fb", "a\xc2\x85b", "\xff", "CON", "nul.txt", "PrN", "AUX", "COM1", "lPt9.txt", "CON .txt", "COM\xc2\xb9", "LPT\xc2\xb2.txt", "CONIN$", "CLOCK$" }) |id| try std.testing.expect(!validId(id));
    try std.testing.expect(validId(&(@as([200]u8, @splat('a')))));
    try std.testing.expect(!validId(&(@as([201]u8, @splat('a')))));
}

test "fresh defaults do not create files and root is owned" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer a.free(root);
    var store = try Store.init(a, io, root);
    defer store.deinit();
    @memset(root, 'x');
    try std.testing.expectEqual(@as(u32, 1), store.snapshot().schema_version);
    try std.testing.expectEqual(@as(u32, 2048), store.snapshot().settings.default_memory_mb);
    try std.testing.expectEqual(@as(u16, 8), store.snapshot().settings.download_connections);
    try std.testing.expectEqual(GameExitBehavior.restore_launcher, store.snapshot().settings.game_exit_behavior);
    try std.testing.expectEqual(@as(usize, 0), store.snapshot().instances.len);
    try std.testing.expectEqual(@as(usize, 0), store.snapshot().servers.len);
    try std.testing.expectEqual(@as(usize, 0), store.snapshot().accounts.len);
    try std.testing.expect(store.snapshot().selected_instance == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".vela/config.json", .{}));
    try store.update(.{});
    _ = try tmp.dir.statFile(io, ".vela/config.json", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".minecraft", .{}));
}

test "save reload and snapshot alias updates own every string and collection" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer a.free(root);
    var store = try Store.init(a, io, root);
    defer store.deinit();
    const bytes = try serialize(a, sample);
    const input = try parse(a, bytes);
    a.free(bytes);
    try store.update(input.value);
    input.deinit();
    try std.testing.expectEqualStrings("My World", store.snapshot().instances[0].name);
    try std.testing.expectEqualStrings("project", store.snapshot().instances[0].origin.?.project_id);
    try std.testing.expectEqualStrings("release", store.snapshot().instances[0].origin.?.version_id);
    try std.testing.expectEqualStrings("/java/bin/java", store.snapshot().instances[0].java_path.?);
    try std.testing.expectEqualStrings("vault:player", store.snapshot().accounts[0].credential_ref.?);
    try store.update(store.snapshot().*);
    try store.reconcile();
    const reloaded = &store;
    const expected = try serialize(a, sample);
    defer a.free(expected);
    const actual = try serialize(a, reloaded.snapshot().*);
    defer a.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
    const saved = try tmp.dir.readFileAlloc(io, ".vela/config.json", a, .limited(max_json));
    defer a.free(saved);
    try std.testing.expectEqualStrings(expected, saved);
}

test "recordRecentLaunch deduplicates targets, keeps newest first, and caps length" {
    const a = std.testing.allocator;
    var history: []RecentLaunch = try recordRecentLaunch(a, &.{}, .{
        .account_id = "acc-1",
        .instance_id = "inst-a",
        .launched_at_ms = 100,
    });
    defer a.free(history);
    try std.testing.expectEqual(@as(usize, 1), history.len);
    try std.testing.expectEqualStrings("inst-a", history[0].instance_id.?);

    const next = try recordRecentLaunch(a, history, .{
        .account_id = "acc-1",
        .instance_id = "inst-b",
        .server_id = "srv-1",
        .launched_at_ms = 200,
    });
    a.free(history);
    history = next;
    try std.testing.expectEqual(@as(usize, 2), history.len);
    try std.testing.expectEqualStrings("inst-b", history[0].instance_id.?);
    try std.testing.expectEqualStrings("inst-a", history[1].instance_id.?);

    // Re-launching inst-a moves it to front without duplicating.
    const dedup = try recordRecentLaunch(a, history, .{
        .account_id = "acc-2",
        .instance_id = "inst-a",
        .launched_at_ms = 300,
    });
    a.free(history);
    history = dedup;
    try std.testing.expectEqual(@as(usize, 2), history.len);
    try std.testing.expectEqualStrings("inst-a", history[0].instance_id.?);
    try std.testing.expectEqualStrings("acc-2", history[0].account_id.?);
    try std.testing.expectEqual(@as(i64, 300), history[0].launched_at_ms);

    // Pushing beyond max_recent_launches trims oldest entries.
    var ids: [max_recent_launches + 4][12]u8 = undefined;
    for (0..max_recent_launches + 4) |i| {
        const id = std.fmt.bufPrint(&ids[i], "inst-{d}", .{i}) catch unreachable;
        const pushed = try recordRecentLaunch(a, history, .{
            .instance_id = id,
            .launched_at_ms = @intCast(400 + i),
        });
        a.free(history);
        history = pushed;
    }
    try std.testing.expectEqual(max_recent_launches, history.len);
    try std.testing.expectEqualStrings("inst-19", history[0].instance_id.?);
}

test {
    _ = home_tiles;
}
