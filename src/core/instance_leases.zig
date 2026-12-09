//! Heapless cross-feature leases. Keep Coordinator at its final address for the
//! lifetime of every controller/worker. Bind mutation contexts on the main thread
//! before publishing them; join a worker before reusing its mutation slot.
//! The gate protects reservation state only, never downloads, games or world APIs.
const std = @import("std");
const config = @import("config.zig");
const worlds = @import("worlds.zig");
const Atomic = std.atomic.Value;
const max_id_bytes = 200;
pub const mutation_slots = 6;
pub const launch_slots = 8;

const Reservation = struct {
    id: [max_id_bytes]u8 = undefined,
    len: usize = 0,
    generation: u64 = 0,
    epoch: Atomic(u64) = .init(0),
    pending_release: Atomic(u64) = .init(0),
    published_len: Atomic(usize) = .init(0),
    published_id: [max_id_bytes]Atomic(u8) = @splat(.init(0)),

    fn matches(self: *const Reservation, id: []const u8) bool {
        return self.len != 0 and std.mem.eql(u8, self.id[0..self.len], id);
    }
    fn reserve(self: *Reservation, id: []const u8) !void {
        if (self.generation == std.math.maxInt(u64)) return error.LeaseGenerationExhausted;
        self.generation += 1;
        @memcpy(self.id[0..id.len], id);
        self.len = id.len;
        for (id, 0..) |byte, index| self.published_id[index].store(byte, .release);
        self.published_len.store(id.len, .release);
        self.epoch.store(self.generation, .release);
    }
    fn release(self: *Reservation, id: ?[]const u8) void {
        const epoch = self.epoch.load(.acquire);
        if (epoch == 0) return;
        if (id) |value| {
            if (value.len != self.published_len.load(.acquire)) return;
            for (value, 0..) |byte, index| if (byte != self.published_id[index].load(.acquire)) return;
        }
        if (self.epoch.load(.acquire) != epoch) return;
        // A delayed old release must not overwrite a newer generation's request.
        _ = self.pending_release.fetchMax(epoch, .release);
    }
    fn applyRelease(self: *Reservation) void {
        const epoch = self.epoch.load(.acquire);
        if (epoch == 0 or self.pending_release.load(.acquire) != epoch) return;
        self.epoch.store(0, .release);
        self.len = 0;
    }
};

pub const Coordinator = struct {
    io: std.Io,
    launches: [launch_slots]Reservation = @splat(.{}),
    mutations: [mutation_slots]Mutation = @splat(.{}),
    contexts_bound: bool = false,

    pub fn init(io: std.Io) Coordinator {
        return .{ .io = io };
    }
    /// Call only after this Coordinator has its final address, before workers run.
    pub fn mutation(self: *Coordinator, slot: usize) *Mutation {
        std.debug.assert(slot < mutation_slots);
        if (!self.contexts_bound) {
            for (&self.mutations) |*item| item.owner = self;
            self.contexts_bound = true;
        }
        std.debug.assert(self.mutations[slot].owner == self);
        return &self.mutations[slot];
    }
    /// Mutation slot allowed while the target instance is running (e.g. resource packs,
    /// shaders, and mods), while still serializing against other mutations on the same ID.
    pub fn contentMutation(self: *Coordinator, slot: usize) *Mutation {
        const item = self.mutation(slot);
        item.allow_running = true;
        return item;
    }
    pub fn worldScope(self: *Coordinator, slot: usize) worlds.WorldScope {
        return self.mutation(slot).worldScope();
    }
    pub fn worldReadScope(self: *Coordinator, slot: usize) worlds.WorldScope {
        return self.mutation(slot).worldReadScope();
    }
    pub fn reserveLaunch(self: *Coordinator, id: []const u8) !void {
        if (!config.validId(id)) return error.InvalidInstanceId;
        if (!worlds.transaction_gate.tryLock()) return error.InstanceBusy;
        defer worlds.transaction_gate.unlock(self.io);
        self.drainReleasesLocked();
        if (self.hasLaunch(id)) return error.InstanceRunning;
        if (self.mutationsBusy(id, null, true)) return error.InstanceBusy;
        for (&self.launches) |*slot| {
            if (slot.len == 0) {
                try slot.reserve(id);
                return;
            }
        }
        return error.InstanceBusy;
    }
    /// Publish only after the launch worker/process has joined. Admission or tick clears it.
    pub fn releaseLaunchId(self: *Coordinator, id: []const u8) void {
        for (&self.launches) |*slot| slot.release(id);
    }
    pub fn releaseLaunch(self: *Coordinator) void {
        for (&self.launches) |*slot| slot.release(null);
    }
    pub fn tick(self: *Coordinator) void {
        if (!worlds.transaction_gate.tryLock()) return;
        defer worlds.transaction_gate.unlock(self.io);
        self.drainReleasesLocked();
    }
    /// Caller must hold worlds.transaction_gate; only matching release epochs clear.
    fn drainReleasesLocked(self: *Coordinator) void {
        for (&self.launches) |*slot| slot.applyRelease();
        for (&self.mutations) |*item| item.applyRelease();
    }
    fn hasLaunch(self: *const Coordinator, id: []const u8) bool {
        for (&self.launches) |*slot| if (slot.matches(id)) return true;
        return false;
    }
    /// Predicate requires the caller to already hold worlds.transaction_gate.
    pub fn guard(self: *Coordinator, excluding: ?*Mutation) worlds.Guard {
        if (excluding) |item| {
            std.debug.assert(item.owner == self);
            return .{ .context = item, .is_running = Mutation.guardCallback };
        }
        return .{ .context = self, .is_running = guardCallback };
    }
    fn busy(self: *Coordinator, id: []const u8, excluding: ?*Mutation) bool {
        return self.hasLaunch(id) or self.mutationsBusy(id, excluding, false);
    }
    fn mutationsBusy(self: *Coordinator, id: []const u8, excluding: ?*Mutation, allow_reads: bool) bool {
        for (&self.mutations) |*item| {
            if (item == excluding) continue;
            if (allow_reads and item.pair_active and item.pair_read_only) continue;
            if (item.reservation.matches(id) or item.secondary.matches(id)) return true;
        }
        return false;
    }
    fn guardCallback(context: ?*anyopaque, id: []const u8) bool {
        const self: *Coordinator = @ptrCast(@alignCast(context.?));
        return self.busy(id, null);
    }
};

pub const Mutation = struct {
    owner: ?*Coordinator = null,
    allow_running: bool = false,
    reservation: Reservation = .{},
    secondary: Reservation = .{},
    pair_active: bool = false,
    pair_read_only: bool = false,
    pair_release: Atomic(u64) = .init(0),

    pub fn acquire(self: *Mutation, id: []const u8) !void {
        if (!config.validId(id)) return error.InvalidInstanceId;
        const owner = self.owner.?;
        if (!worlds.transaction_gate.tryLock()) return error.InstanceBusy;
        defer worlds.transaction_gate.unlock(owner.io);
        owner.drainReleasesLocked();
        if (!self.allow_running and owner.hasLaunch(id)) return error.InstanceRunning;
        if (self.pair_active or self.reservation.len != 0 or self.secondary.len != 0 or owner.mutationsBusy(id, self, false)) return error.InstanceBusy;
        try self.reservation.reserve(id);
    }
    pub fn recheck(self: *Mutation, id: []const u8) !void {
        if (!config.validId(id)) return error.InvalidInstanceId;
        const owner = self.owner.?;
        if (!worlds.transaction_gate.tryLock()) return error.InstanceBusy;
        defer worlds.transaction_gate.unlock(owner.io);
        try self.recheckLocked(id);
    }
    /// Worker-only check. Mutex admission precedes bounded lease-state checks.
    /// The owner joins the worker before releasing or reusing this mutation slot.
    pub fn workerRecheck(self: *Mutation, id: []const u8) !void {
        if (!config.validId(id)) return error.InvalidInstanceId;
        const owner = self.owner.?;
        try worlds.transaction_gate.lock(owner.io);
        defer worlds.transaction_gate.unlock(owner.io);
        try self.recheckLocked(id);
    }
    fn recheckLocked(self: *Mutation, id: []const u8) !void {
        const owner = self.owner.?;
        if (self.pair_active or !self.reservation.matches(id) or self.reservation.pending_release.load(.acquire) == self.reservation.epoch.load(.acquire)) return error.LeaseNotHeld;
        if (!self.allow_running and owner.hasLaunch(id)) return error.InstanceRunning;
        if (owner.mutationsBusy(id, self, false)) return error.InstanceBusy;
    }
    pub fn release(self: *Mutation, id: []const u8) void {
        self.reservation.release(id);
    }
    pub fn acquireCallback(context: ?*anyopaque, id: []const u8) anyerror!void {
        const self: *Mutation = @ptrCast(@alignCast(context.?));
        return self.acquire(id);
    }
    pub fn recheckCallback(context: ?*anyopaque, id: []const u8) anyerror!void {
        const self: *Mutation = @ptrCast(@alignCast(context.?));
        return self.recheck(id);
    }
    /// Explicit worker counterpart; owner publication and recovery keep recheckCallback.
    pub fn workerRecheckCallback(context: ?*anyopaque, id: []const u8) anyerror!void {
        const self: *Mutation = @ptrCast(@alignCast(context.?));
        return self.workerRecheck(id);
    }
    pub fn releaseCallback(context: ?*anyopaque, id: []const u8) void {
        const self: *Mutation = @ptrCast(@alignCast(context.?));
        self.release(id);
    }
    fn applyRelease(self: *Mutation) void {
        if (self.pair_active) {
            const epoch = self.reservation.epoch.load(.acquire);
            if (epoch == 0 or self.pair_release.load(.acquire) != epoch) return;
            // One stamped atomic publication releases both IDs under the gate.
            self.reservation.epoch.store(0, .release);
            self.reservation.len = 0;
            self.secondary.epoch.store(0, .release);
            self.secondary.len = 0;
            self.pair_active = false;
            self.pair_read_only = false;
            return;
        }
        self.reservation.applyRelease();
        self.secondary.applyRelease();
    }
    fn validateWorldIds(requested: worlds.ScopeIds) !worlds.ScopeIds {
        const ids = requested.normalized();
        if (!config.validId(ids.source)) return error.InvalidInstanceId;
        if (ids.target) |target| if (!config.validId(target)) return error.InvalidInstanceId;
        return ids;
    }
    fn worldStateLocked(self: *Mutation, ids: worlds.ScopeIds, excluding: ?*Mutation, read_only: bool) worlds.ScopeState {
        const owner = self.owner.?;
        if (!read_only) {
            if (owner.hasLaunch(ids.source)) return .running;
            if (ids.target) |target| if (owner.hasLaunch(target)) return .running;
        }
        if (owner.mutationsBusy(ids.source, excluding, false)) return .busy;
        if (ids.target) |target| if (owner.mutationsBusy(target, excluding, false)) return .busy;
        return .available;
    }
    pub fn worldScope(self: *Mutation) worlds.WorldScope {
        std.debug.assert(self.owner != null);
        return .{ .context = self, .probe = worldProbe, .acquire = worldAcquire, .recheck = worldRecheck, .release = worldRelease };
    }
    pub fn worldReadScope(self: *Mutation) worlds.WorldScope {
        std.debug.assert(self.owner != null);
        return .{ .context = self, .read_only = true, .probe = worldReadProbe, .acquire = worldReadAcquire, .recheck = worldReadRecheck, .release = worldRelease };
    }
    fn worldProbe(context: ?*anyopaque, requested: worlds.ScopeIds) anyerror!worlds.ScopeState {
        const self: *Mutation = @ptrCast(@alignCast(context.?));
        return self.worldProbeMode(requested, false);
    }
    fn worldReadProbe(context: ?*anyopaque, requested: worlds.ScopeIds) anyerror!worlds.ScopeState {
        const self: *Mutation = @ptrCast(@alignCast(context.?));
        return self.worldProbeMode(requested, true);
    }
    fn worldProbeMode(self: *Mutation, requested: worlds.ScopeIds, read_only: bool) !worlds.ScopeState {
        const ids = try validateWorldIds(requested);
        const owner = self.owner.?;
        if (!worlds.transaction_gate.tryLock()) return .busy;
        defer worlds.transaction_gate.unlock(owner.io);
        owner.drainReleasesLocked();
        return self.worldStateLocked(ids, null, read_only);
    }
    fn worldAcquire(context: ?*anyopaque, requested: worlds.ScopeIds) anyerror!worlds.ScopeStamp {
        const self: *Mutation = @ptrCast(@alignCast(context.?));
        return self.worldAcquireMode(requested, false);
    }
    fn worldReadAcquire(context: ?*anyopaque, requested: worlds.ScopeIds) anyerror!worlds.ScopeStamp {
        const self: *Mutation = @ptrCast(@alignCast(context.?));
        return self.worldAcquireMode(requested, true);
    }
    fn worldAcquireMode(self: *Mutation, requested: worlds.ScopeIds, read_only: bool) !worlds.ScopeStamp {
        const ids = try validateWorldIds(requested);
        const owner = self.owner.?;
        if (!worlds.transaction_gate.tryLock()) return error.InstanceBusy;
        defer worlds.transaction_gate.unlock(owner.io);
        owner.drainReleasesLocked();
        switch (self.worldStateLocked(ids, null, read_only)) {
            .busy => return error.InstanceBusy,
            .running, .available => {},
        }
        if (self.pair_active or self.reservation.len != 0 or self.secondary.len != 0) return error.InstanceBusy;
        // Preflight every fallible condition before changing either reservation.
        if (self.reservation.generation == std.math.maxInt(u64)) return error.LeaseGenerationExhausted;
        if (ids.target != null and self.secondary.generation == std.math.maxInt(u64)) return error.LeaseGenerationExhausted;
        self.reservation.reserve(ids.source) catch unreachable;
        if (ids.target) |target| self.secondary.reserve(target) catch unreachable;
        self.pair_active = true;
        self.pair_read_only = read_only;
        return .{ .source_generation = self.reservation.generation, .target_generation = if (ids.target != null) self.secondary.generation else null };
    }
    fn worldRecheck(context: ?*anyopaque, requested: worlds.ScopeIds, stamp: worlds.ScopeStamp) anyerror!void {
        const self: *Mutation = @ptrCast(@alignCast(context.?));
        return self.worldRecheckMode(requested, stamp, false);
    }
    fn worldReadRecheck(context: ?*anyopaque, requested: worlds.ScopeIds, stamp: worlds.ScopeStamp) anyerror!void {
        const self: *Mutation = @ptrCast(@alignCast(context.?));
        return self.worldRecheckMode(requested, stamp, true);
    }
    fn worldRecheckMode(self: *Mutation, requested: worlds.ScopeIds, stamp: worlds.ScopeStamp, read_only: bool) !void {
        const ids = try validateWorldIds(requested);
        const owner = self.owner.?;
        // Workers may wait for a short state section; this gate never covers I/O.
        try worlds.transaction_gate.lock(owner.io);
        defer worlds.transaction_gate.unlock(owner.io);
        if (!self.pair_active or self.pair_read_only != read_only or !self.reservation.matches(ids.source) or self.reservation.epoch.load(.acquire) != stamp.source_generation or self.pair_release.load(.acquire) == stamp.source_generation) return error.LeaseNotHeld;
        if (ids.target) |target| {
            const generation = stamp.target_generation orelse return error.LeaseNotHeld;
            if (!self.secondary.matches(target) or self.secondary.epoch.load(.acquire) != generation) return error.LeaseNotHeld;
        } else if (stamp.target_generation != null or self.secondary.len != 0) return error.LeaseNotHeld;
        switch (self.worldStateLocked(ids, self, read_only)) {
            .busy => return error.InstanceBusy,
            .running, .available => {},
        }
    }
    fn worldRelease(context: ?*anyopaque, _: worlds.ScopeIds, stamp: worlds.ScopeStamp) void {
        const self: *Mutation = @ptrCast(@alignCast(context.?));
        // Never read mutable IDs or epochs here. Old releases cannot replace newer ones.
        _ = self.pair_release.fetchMax(stamp.source_generation, .release);
    }
    fn guardCallback(context: ?*anyopaque, id: []const u8) bool {
        const self: *Mutation = @ptrCast(@alignCast(context.?));
        return self.owner.?.busy(id, self);
    }
};

const test_io = std.testing.io;
fn guardBusy(guard: worlds.Guard, id: []const u8) bool {
    return guard.is_running.?(guard.context, id);
}

test "instance lease same-ID collisions and distinct IDs coexist" {
    var coordinator = Coordinator.init(test_io);
    const first = coordinator.mutation(0);
    const second = coordinator.mutation(1);
    for (&coordinator.mutations) |*item| try std.testing.expect(item.owner == &coordinator);
    try first.acquire("alpha");
    try std.testing.expectError(error.InstanceBusy, first.acquire("alpha"));
    try std.testing.expectError(error.InstanceBusy, second.acquire("alpha"));
    try std.testing.expectError(error.InstanceBusy, coordinator.reserveLaunch("alpha"));
    try coordinator.reserveLaunch("beta");
    try std.testing.expectError(error.InstanceRunning, second.acquire("beta"));
    try std.testing.expectError(error.InstanceRunning, coordinator.reserveLaunch("beta"));
    try coordinator.reserveLaunch("delta");
    coordinator.releaseLaunchId("delta");
    try second.acquire("gamma");
    try first.recheck("alpha");
    try second.recheck("gamma");
    coordinator.releaseLaunch();
    first.release("alpha");
    second.release("gamma");
    coordinator.tick();
    try coordinator.reserveLaunch("alpha");
    coordinator.releaseLaunch();
    coordinator.tick();
}

test "instance lease own world guard excludes only the owning mutation" {
    var coordinator = Coordinator.init(test_io);
    const first = coordinator.mutation(0);
    const second = coordinator.mutation(1);
    try first.acquire("alpha");
    try second.acquire("beta");
    try coordinator.reserveLaunch("gamma");
    try std.testing.expect(worlds.transaction_gate.tryLock());
    {
        defer worlds.transaction_gate.unlock(test_io);
        const complete = coordinator.guard(null);
        const own = coordinator.guard(first);
        try std.testing.expect(guardBusy(complete, "alpha"));
        try std.testing.expect(guardBusy(complete, "beta"));
        try std.testing.expect(guardBusy(complete, "gamma"));
        try std.testing.expect(!guardBusy(own, "alpha"));
        try std.testing.expect(guardBusy(own, "beta"));
        try std.testing.expect(guardBusy(own, "gamma"));
        try std.testing.expect(!guardBusy(own, "delta"));
    }
    first.release("alpha");
    second.release("beta");
    coordinator.releaseLaunch();
    coordinator.tick();
}

test "instance lease gate-busy paths never block and release is deferred" {
    var coordinator = Coordinator.init(test_io);
    const first = coordinator.mutation(0);
    const second = coordinator.mutation(1);
    try first.acquire("alpha");
    try coordinator.reserveLaunch("beta");
    try std.testing.expect(worlds.transaction_gate.tryLock());
    {
        defer worlds.transaction_gate.unlock(test_io);
        try std.testing.expectError(error.InstanceBusy, first.recheck("alpha"));
        try std.testing.expectError(error.InstanceBusy, second.acquire("gamma"));
        try std.testing.expectError(error.InstanceBusy, coordinator.reserveLaunch("delta"));
        first.release("alpha");
        coordinator.releaseLaunch();
        coordinator.tick();
        try std.testing.expect(guardBusy(coordinator.guard(null), "alpha"));
        try std.testing.expect(guardBusy(coordinator.guard(null), "beta"));
    }
    coordinator.tick();
    try std.testing.expectError(error.LeaseNotHeld, first.recheck("alpha"));
    try coordinator.reserveLaunch("beta");
    coordinator.releaseLaunch();
    coordinator.tick();
}

test "instance lease release admits another mutation on the same ID without a tick" {
    var coordinator = Coordinator.init(test_io);
    const first = coordinator.mutation(0);
    const second = coordinator.mutation(1);
    try first.acquire("alpha");
    const previous = first.reservation.epoch.load(.acquire);
    first.release("beta");
    try std.testing.expectError(error.InstanceBusy, second.acquire("alpha"));
    try first.recheck("alpha");
    first.release("alpha");
    try std.testing.expectError(error.LeaseNotHeld, first.recheck("alpha"));
    try second.acquire("alpha");
    try second.recheck("alpha");
    try first.acquire("beta");
    _ = first.reservation.pending_release.fetchMax(previous, .release);
    first.release("alpha");
    try first.recheck("beta");
    try std.testing.expectError(error.InstanceBusy, coordinator.reserveLaunch("beta"));
    try first.recheck("beta");
    first.release("beta");
    second.release("alpha");
    coordinator.tick();
}

test "content mutation succeeds while target instance is running and serializes with peers" {
    var coordinator = Coordinator.init(test_io);
    const content = coordinator.contentMutation(1);
    const updater = coordinator.contentMutation(5);
    const instance_edit = coordinator.mutation(2);
    try coordinator.reserveLaunch("alpha");
    try std.testing.expectError(error.InstanceRunning, instance_edit.acquire("alpha"));
    try content.acquire("alpha");
    try content.recheck("alpha");
    try std.testing.expectError(error.InstanceBusy, updater.acquire("alpha"));
    content.release("alpha");
    try updater.acquire("alpha");
    try updater.recheck("alpha");
    updater.release("alpha");
    coordinator.releaseLaunch();
    coordinator.tick();
}
