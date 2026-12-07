//! Serialized, worker-owned CurseForge reference transactions. No startup vault access.
//! Config helpers run ONLY on the GUI owner; worker methods never access config.Store.
const std = @import("std");
const credentials = @import("credentials.zig");
const config = @import("config.zig");
const Allocator = std.mem.Allocator;

pub const Reference = credentials.Reference;
pub const Policy = struct { enabled: bool, terms_approved: bool };

pub const Pending = struct {
    action: enum { set, remove },
    old_ref: ?Reference,
    new_ref: ?Reference,
};

pub const Cancellation = struct {
    flag: ?*const std.atomic.Value(bool) = null,

    fn check(self: Cancellation) !void {
        if (self.flag) |flag| if (flag.load(.acquire)) return error.Cancelled;
    }
};

/// Owned nonsecret value: safe to transfer after joining the preparing worker.
pub const Receipt = struct {
    owner: usize,
    sequence: u64,
    pending: Pending,
};

pub const DurableConfig = struct { active: ?Reference, root_id: [32]u8 };

fn rootId(root: []const u8) [32]u8 {
    var id: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(root, &id, .{});
    return id;
}

pub const Publication = struct { receipt: Receipt, confirmed: DurableConfig };

fn same(a: ?Reference, b: ?Reference) bool {
    if (a) |left| return if (b) |right| std.mem.eql(u8, &left, &right) else false;
    return b == null;
}

fn activeReference(settings: config.Settings) !?Reference {
    const bytes = settings.curseforge_credential_ref orelse return null;
    if (!credentials.validateReference(bytes)) return error.InvalidReference;
    return bytes[0..32].*;
}

/// GUI-only publication: merge current editable policy into the LATEST document.
pub fn publish(manager: *const Manager, store: *config.Store, receipt: Receipt, policy: Policy) !Publication {
    try manager.validateReceipt(receipt);
    if (!std.mem.eql(u8, manager.root, store.root)) return error.ForeignConfig;
    if (store.publicationUncertain()) return error.ConfigPublicationUncertain;
    if (!same(try activeReference(store.snapshot().settings), receipt.pending.old_ref)) return error.StaleReceipt;
    const next_ref: ?Reference = switch (receipt.pending.action) {
        .set => receipt.pending.new_ref orelse return error.InvalidReceipt,
        .remove => blk: {
            if (receipt.pending.old_ref == null or receipt.pending.new_ref != null) return error.InvalidReceipt;
            break :blk @as(?Reference, null);
        },
    };
    var next = store.snapshot().*;
    next.settings.curseforge_enabled = policy.enabled;
    next.settings.curseforge_terms_approved = policy.terms_approved;
    next.settings.curseforge_credential_ref = if (next_ref) |*ref| ref else null;
    try store.update(next);
    return .{ .receipt = receipt, .confirmed = .{ .active = next_ref, .root_id = rootId(store.root) } };
}

pub fn validatePublication(manager: *const Manager, store: *const config.Store, publication: Publication) !void {
    try manager.validateReceipt(publication.receipt);
    try manager.validateConfig(publication.confirmed);
    if (!std.mem.eql(u8, manager.root, store.root)) return error.ForeignConfig;
    if (store.publicationUncertain()) return error.ConfigPublicationUncertain;
    if (!same(try activeReference(store.snapshot().settings), publication.confirmed.active)) return error.StalePublication;
    const expected = if (publication.receipt.pending.action == .set) publication.receipt.pending.new_ref else null;
    if (!same(expected, publication.confirmed.active)) return error.InvalidReceipt;
}

pub fn reconcileConfig(store: *config.Store) !DurableConfig {
    try store.reconcile();
    return .{ .active = try activeReference(store.snapshot().settings), .root_id = rootId(store.root) };
}

pub fn prepareConfig(manager: *Manager, store: *config.Store) !DurableConfig {
    manager.prepared_config = null;
    try manager.ready();
    if (!std.mem.eql(u8, manager.root, store.root)) return error.ForeignConfig;
    if (store.publicationUncertain()) return error.ConfigPublicationUncertain;
    const active = try activeReference(store.snapshot().settings);
    try store.update(store.snapshot().*);
    const prior: DurableConfig = .{ .active = active, .root_id = rootId(store.root) };
    manager.prepared_config = prior;
    return prior;
}

pub const Manager = struct {
    allocator: Allocator,
    root: []u8,
    injected: ?credentials.Store,
    native: ?credentials.Native = null,
    address: ?usize = null,
    prepared_config: ?DurableConfig = null,
    phase: enum { ready, awaiting_publication, recovery } = .ready,
    pending_op: ?Pending = null,
    cleanup_ref: ?Reference = null,
    receipt: ?Receipt = null,
    sequence: u64 = 0,

    pub fn init(a: Allocator, io: std.Io, root: []const u8, injected: ?credentials.Store) !Manager {
        _ = io;
        const canonical = try std.fs.path.resolve(a, &.{root});
        return .{ .allocator = a, .root = canonical, .injected = injected };
    }

    pub fn deinit(self: *Manager) void {
        self.pin();
        if (self.native) |*native| native.deinit();
        self.allocator.free(self.root);
        self.* = undefined;
    }

    pub fn needsRecovery(self: *const Manager) bool {
        return self.phase == .recovery or self.cleanup_ref != null;
    }

    pub fn pending(self: *const Manager) ?Pending {
        return self.pending_op;
    }

    fn pin(self: *Manager) void {
        const address = @intFromPtr(self);
        if (self.address) |previous| {
            if (address != previous) @panic("credential manager moved after first use");
        } else self.address = address;
    }

    fn ready(self: *Manager) !void {
        self.pin();
        if (self.phase != .ready) return error.RecoveryRequired;
        if (self.sequence == std.math.maxInt(u64)) return error.ReceiptExhausted;
    }

    fn store(self: *Manager) !credentials.Store {
        if (self.injected) |injected| return injected;
        if (self.native == null) self.native = try credentials.Native.init();
        return self.native.?.store();
    }

    fn takePreparedConfig(self: *Manager, prior: DurableConfig) !?Reference {
        const expected = self.prepared_config orelse return error.MissingPreparedConfig;
        self.prepared_config = null;
        try self.validateConfig(prior);
        if (!same(expected.active, prior.active) or !std.mem.eql(u8, &expected.root_id, &prior.root_id)) return error.StalePreparedConfig;
        return prior.active;
    }

    fn validateConfig(self: *const Manager, confirmed: DurableConfig) !void {
        const expected = rootId(self.root);
        if (!std.mem.eql(u8, &expected, &confirmed.root_id)) return error.ForeignConfig;
        if (confirmed.active) |ref| if (!credentials.validateReference(&ref)) return error.InvalidReference;
    }

    fn validateReceipt(self: *const Manager, receipt: Receipt) !void {
        if (self.phase != .awaiting_publication) return error.InvalidReceipt;
        const expected = self.receipt orelse return error.InvalidReceipt;
        if (receipt.owner != @intFromPtr(self) or receipt.owner != expected.owner or receipt.sequence != expected.sequence) return error.InvalidReceipt;
        if (receipt.pending.action != expected.pending.action or !same(receipt.pending.old_ref, expected.pending.old_ref) or !same(receipt.pending.new_ref, expected.pending.new_ref)) return error.InvalidReceipt;
    }

    fn stage(self: *Manager, op: Pending) Receipt {
        self.pending_op = op;
        self.sequence += 1;
        const receipt: Receipt = .{
            .owner = @intFromPtr(self),
            .sequence = self.sequence,
            .pending = op,
        };
        self.receipt = receipt;
        self.phase = .recovery;
        return receipt;
    }

    /// Moves and empties *Secret immediately; always wipes owned bytes.
    pub fn prepareSet(self: *Manager, prior: DurableConfig, new: Reference, secret: *credentials.Secret, cancel: Cancellation) !Receipt {
        var owned = secret.*;
        secret.bytes = &.{};
        defer owned.deinit();
        try self.ready();
        const old = try self.takePreparedConfig(prior);
        try cancel.check();
        if (!credentials.validateReference(&new)) return error.InvalidReference;
        if (same(old, new)) return error.DuplicateReference;
        if (owned.bytes.len == 0 or owned.bytes.len > 512) return error.InvalidKey;
        for (owned.bytes) |byte| if (byte < 33 or byte > 126) return error.InvalidKey;
        const receipt = self.stage(.{ .action = .set, .old_ref = old, .new_ref = new });
        try cancel.check();
        const vault = try self.store();
        try cancel.check();
        try vault.put(&new, owned.bytes);
        try cancel.check();
        self.phase = .awaiting_publication;
        return receipt;
    }

    pub fn prepareRemove(self: *Manager, prior: DurableConfig, cancel: Cancellation) !Receipt {
        try self.ready();
        const old = (try self.takePreparedConfig(prior)) orelse return error.NoCredential;
        try cancel.check();
        const receipt = self.stage(.{ .action = .remove, .old_ref = old, .new_ref = null });
        try cancel.check();
        self.phase = .awaiting_publication;
        return receipt;
    }

    pub fn acknowledge(self: *Manager, publication: Publication, cancel: Cancellation) !void {
        self.pin();
        try self.validateReceipt(publication.receipt);
        const receipt = self.receipt.?;
        try self.validateConfig(publication.confirmed);
        const expected = if (receipt.pending.action == .set) receipt.pending.new_ref else null;
        if (!same(expected, publication.confirmed.active)) return error.InvalidReceipt;
        self.phase = .recovery;
        self.cleanup_ref = receipt.pending.old_ref;
        self.pending_op = null;
        self.receipt = null;
        try cancel.check();
        try self.deleteUnused(publication.confirmed.active, cancel);
        self.phase = .ready;
    }

    pub fn recover(self: *Manager, confirmed: DurableConfig, cancel: Cancellation) !void {
        self.pin();
        try self.validateConfig(confirmed);
        self.phase = .recovery;
        try cancel.check();
        self.prepared_config = null;
        if (self.pending_op) |op| {
            if (op.new_ref) |new_ref| {
                if (!same(confirmed.active, new_ref)) {
                    self.cleanup_ref = new_ref;
                } else if (op.old_ref) |old_ref| {
                    if (!same(confirmed.active, old_ref)) self.cleanup_ref = old_ref;
                }
            } else if (op.old_ref) |old_ref| {
                if (!same(confirmed.active, old_ref)) self.cleanup_ref = old_ref;
            }
            self.pending_op = null;
        }
        self.receipt = null;
        try self.deleteUnused(confirmed.active, cancel);
        self.phase = .ready;
    }

    fn deleteUnused(self: *Manager, active: ?Reference, cancel: Cancellation) !void {
        const target = self.cleanup_ref orelse return;
        if (same(active, target)) {
            self.cleanup_ref = null;
            return;
        }
        try cancel.check();
        const vault = try self.store();
        try cancel.check();
        vault.delete(&target) catch |err| switch (err) {
            error.NotFound => {},
            else => return err,
        };
        self.cleanup_ref = null;
    }
};

test "curseforge_credentials_manager set, publish, acknowledge, and remove lifecycle" {
    const MemoryVault = struct {
        a: Allocator,
        map: std.StringHashMapUnmanaged([]u8) = .empty,

        fn deinit(self: *@This()) void {
            var it = self.map.iterator();
            while (it.next()) |entry| {
                self.a.free(entry.key_ptr.*);
                self.a.free(entry.value_ptr.*);
            }
            self.map.deinit(self.a);
        }
        fn put(ctx: *anyopaque, ref: []const u8, secret: []const u8) credentials.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const val = self.a.dupe(u8, secret) catch return error.OutOfMemory;
            errdefer self.a.free(val);
            if (self.map.getPtr(ref)) |existing| {
                self.a.free(existing.*);
                existing.* = val;
                return;
            }
            const key = self.a.dupe(u8, ref) catch return error.OutOfMemory;
            errdefer self.a.free(key);
            self.map.put(self.a, key, val) catch return error.OutOfMemory;
        }
        fn get(ctx: *anyopaque, alloc: Allocator, ref: []const u8) credentials.Error!credentials.Secret {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const val = self.map.get(ref) orelse return error.NotFound;
            const copy = alloc.dupe(u8, val) catch return error.OutOfMemory;
            return .{ .allocator = alloc, .bytes = copy };
        }
        fn delete(ctx: *anyopaque, ref: []const u8) credentials.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.map.fetchRemove(ref)) |kv| {
                self.a.free(kv.key);
                self.a.free(kv.value);
                return;
            }
            return error.NotFound;
        }
        fn store(self: *@This()) credentials.Store {
            return .{ .ctx = self, .vtable = &.{ .put = put, .get = get, .delete = delete } };
        }
    };

    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    var cfg = try config.Store.init(a, io, root);
    defer cfg.deinit();
    var vault: MemoryVault = .{ .a = a };
    defer vault.deinit();

    var manager = try Manager.init(a, io, root, vault.store());
    defer manager.deinit();

    const ref1: Reference = "0123456789abcdef0123456789abcdef".*;
    var secret1: credentials.Secret = .{ .allocator = a, .bytes = try a.dupe(u8, "cf-api-key-1") };
    defer secret1.deinit();
    const prior1 = try prepareConfig(&manager, &cfg);
    const receipt1 = try manager.prepareSet(prior1, ref1, &secret1, .{});
    try std.testing.expectEqual(@as(usize, 0), secret1.bytes.len);
    const pub1 = try publish(&manager, &cfg, receipt1, .{ .enabled = true, .terms_approved = true });
    try manager.acknowledge(pub1, .{});
    try std.testing.expect(!manager.needsRecovery());
    try std.testing.expectEqualStrings(&ref1, cfg.snapshot().settings.curseforge_credential_ref.?);

    const prior2 = try prepareConfig(&manager, &cfg);
    const receipt2 = try manager.prepareRemove(prior2, .{});
    const pub2 = try publish(&manager, &cfg, receipt2, .{ .enabled = false, .terms_approved = true });
    try manager.acknowledge(pub2, .{});
    try std.testing.expect(cfg.snapshot().settings.curseforge_credential_ref == null);
    try std.testing.expectError(error.NotFound, vault.store().get(a, &ref1));
}
