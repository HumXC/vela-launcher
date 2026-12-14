//! Asynchronous full-resolution Minecraft skin (64x64 / 64x32 / HD) and cape (64x32 / HD)
//! loader and GPU texture cache for 3D Skin Showcase Home tiles.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const config = @import("../core/config.zig");
const avatar = @import("../core/avatar.zig");
const http = @import("../core/http_transport.zig");

const Io = std.Io;

const max_local_file_bytes: usize = 4 * 1024 * 1024;
const account_cache_cap: usize = 16;
const file_cache_cap: usize = 16;
const max_queue_items: usize = 16;
const disk_cache_ttl_ns: i128 = 6 * 3600 * std.time.ns_per_s;

var cache_root_buf: [512]u8 = @splat(0);
var cache_root_len: usize = 0;

pub fn setCacheRoot(root: []const u8) void {
    const n = @min(root.len, cache_root_buf.len);
    @memcpy(cache_root_buf[0..n], root[0..n]);
    cache_root_len = n;
}

fn cacheRootSlice() ?[]const u8 {
    return if (cache_root_len > 0) cache_root_buf[0..cache_root_len] else null;
}

fn formatHashHex(hash: [32]u8, out: *[32]u8) []const u8 {
    const digits = "0123456789abcdef";
    for (hash[0..16], 0..) |b, i| {
        out[i * 2] = digits[b >> 4];
        out[i * 2 + 1] = digits[b & 0x0f];
    }
    return out[0..32];
}

const DiskLoaded = struct {
    skin: SkinTexture,
    cape: ?SkinTexture = null,
    model: avatar.SkinModel = .classic,
    stale: bool = false,
};

fn tryLoadDiskCache(io: Io, hash: [32]u8) ?DiskLoaded {
    const root = cacheRootSlice() orelse return null;
    var hex_buf: [32]u8 = undefined;
    const hex = formatHashHex(hash, &hex_buf);

    var path_buf: [640]u8 = undefined;
    const skin_path = std.fmt.bufPrint(&path_buf, "{s}/skins_3d/{s}.skin.png", .{ root, hex }) catch return null;
    const a = std.heap.page_allocator;
    const skin_bytes = Io.Dir.cwd().readFileAlloc(io, skin_path, a, .limited(max_local_file_bytes)) catch return null;
    defer a.free(skin_bytes);
    const skin_tex = decodePngToTexture(skin_bytes, true) orelse return null;

    var stale = false;
    if (Io.Dir.cwd().statFile(io, skin_path, .{})) |st| {
        const now_ns = Io.Clock.real.now(io).nanoseconds;
        if (now_ns > st.mtime.nanoseconds and (now_ns - st.mtime.nanoseconds) > disk_cache_ttl_ns) {
            stale = true;
        }
    } else |_| {}

    var cape_tex: ?SkinTexture = null;
    if (std.fmt.bufPrint(&path_buf, "{s}/skins_3d/{s}.cape.png", .{ root, hex }) catch null) |cape_path| {
        if (Io.Dir.cwd().readFileAlloc(io, cape_path, a, .limited(max_local_file_bytes)) catch null) |cape_bytes| {
            defer a.free(cape_bytes);
            cape_tex = decodePngToTexture(cape_bytes, false);
        }
    }

    var model: avatar.SkinModel = .classic;
    if (std.fmt.bufPrint(&path_buf, "{s}/skins_3d/{s}.meta", .{ root, hex }) catch null) |meta_path| {
        if (Io.Dir.cwd().readFileAlloc(io, meta_path, a, .limited(64)) catch null) |meta_bytes| {
            defer a.free(meta_bytes);
            if (meta_bytes.len > 0 and meta_bytes[0] == 's') model = .slim;
        }
    }

    return .{
        .skin = skin_tex,
        .cape = cape_tex,
        .model = model,
        .stale = stale,
    };
}

fn saveDiskCache(io: Io, hash: [32]u8, skin_png: []const u8, cape_png: ?[]const u8, model: avatar.SkinModel) void {
    const root = cacheRootSlice() orelse return;
    var dir_buf: [600]u8 = undefined;
    const dir_path = std.fmt.bufPrint(&dir_buf, "{s}/skins_3d", .{root}) catch return;
    Io.Dir.cwd().createDirPath(io, dir_path) catch return;

    var hex_buf: [32]u8 = undefined;
    const hex = formatHashHex(hash, &hex_buf);
    var path_buf: [640]u8 = undefined;

    if (std.fmt.bufPrint(&path_buf, "{s}/{s}.skin.png", .{ dir_path, hex }) catch null) |skin_path| {
        Io.Dir.cwd().writeFile(io, .{ .sub_path = skin_path, .data = skin_png }) catch {};
    }
    if (std.fmt.bufPrint(&path_buf, "{s}/{s}.meta", .{ dir_path, hex }) catch null) |meta_path| {
        const meta_data: []const u8 = if (model == .slim) "s" else "c";
        Io.Dir.cwd().writeFile(io, .{ .sub_path = meta_path, .data = meta_data }) catch {};
    }
    if (std.fmt.bufPrint(&path_buf, "{s}/{s}.cape.png", .{ dir_path, hex }) catch null) |cape_path| {
        if (cape_png) |cp| {
            Io.Dir.cwd().writeFile(io, .{ .sub_path = cape_path, .data = cp }) catch {};
        } else {
            Io.Dir.cwd().deleteFile(io, cape_path) catch {};
        }
    }
}

const default_skin_pngs = [_][]const u8{
    @embedFile("../assets/default_skins/steve.png"),
    @embedFile("../assets/default_skins/alex.png"),
    @embedFile("../assets/default_skins/noor.png"),
    @embedFile("../assets/default_skins/sunny.png"),
    @embedFile("../assets/default_skins/ari.png"),
    @embedFile("../assets/default_skins/zuri.png"),
    @embedFile("../assets/default_skins/makena.png"),
    @embedFile("../assets/default_skins/kai.png"),
    @embedFile("../assets/default_skins/efe.png"),
};

pub const SkinTexture = struct {
    pixels: []dvui.Color.PMA = &.{},
    width: u32 = 0,
    height: u32 = 0,
    legacy_64x32: bool = false,
    legacy_opaque_hat: bool = false,
    cache_key: u64 = 0,

    pub fn valid(self: SkinTexture) bool {
        return self.pixels.len > 0 and self.width > 0 and self.height > 0;
    }

    pub fn release(self: *SkinTexture, invalidate_gpu: bool) void {
        if (invalidate_gpu and self.cache_key != 0) {
            dvui.textureInvalidateCache(self.cache_key);
        }
        if (self.pixels.len > 0) {
            std.heap.page_allocator.free(self.pixels);
            self.pixels = &.{};
        }
        self.width = 0;
        self.height = 0;
        self.legacy_64x32 = false;
        self.legacy_opaque_hat = false;
        self.cache_key = 0;
    }

    pub fn gpuTexture(self: SkinTexture) ?dvui.Texture {
        if (!self.valid() or self.cache_key == 0) return null;
        if (dvui.textureGetCached(self.cache_key)) |tex| return tex;
        const tex = dvui.textureCreate(self.pixels, .{
            .width = self.width,
            .height = self.height,
            .interpolation = .nearest,
        }) catch return null;
        dvui.textureAddToCache(self.cache_key, tex);
        return tex;
    }
};

pub const SkinBundle = struct {
    skin: SkinTexture,
    cape: ?SkinTexture = null,
    model: avatar.SkinModel = .classic,
};

var next_key_seq: std.atomic.Value(u64) = std.atomic.Value(u64).init(0x534B_494E_0000_0001);
fn allocCacheKey() u64 {
    while (true) {
        const key = next_key_seq.fetchAdd(1, .monotonic);
        if (key != 0) return key;
    }
}

var default_skins_loaded: [default_skin_pngs.len]bool = @splat(false);
var default_skins_cache: [default_skin_pngs.len]SkinTexture = @splat(.{});

fn decodePngToTexture(png: []const u8, check_skin_hat: bool) ?SkinTexture {
    if (png.len < 8) return null;
    var w_c: c_int = 0;
    var h_c: c_int = 0;
    var ch_c: c_int = 0;
    const raw = dvui.c.stbi_load_from_memory(png.ptr, @intCast(png.len), &w_c, &h_c, &ch_c, 4) orelse return null;
    defer dvui.c.stbi_image_free(raw);
    if (w_c <= 0 or h_c <= 0 or w_c > 1024 or h_c > 1024) return null;

    const w: u32 = @intCast(w_c);
    const h: u32 = @intCast(h_c);
    const count: usize = @as(usize, w) * @as(usize, h);
    const rgba = raw[0 .. count * 4];

    var legacy_opaque_hat = false;
    const legacy_64x32 = (w == h * 2);
    if (check_skin_hat and legacy_64x32 and w >= 64 and h >= 32) {
        legacy_opaque_hat = true;
        const scale = w / 64;
        outer: for (0..16 * scale) |y| {
            for (32 * scale..64 * scale) |x| {
                if (rgba[(y * w + x) * 4 + 3] != 255) {
                    legacy_opaque_hat = false;
                    break :outer;
                }
            }
        }
    }

    const pma = std.heap.page_allocator.alloc(dvui.Color.PMA, count) catch return null;
    for (0..count) |i| {
        const b = i * 4;
        const alpha: u16 = rgba[b + 3];
        pma[i] = .{
            .r = @intCast((@as(u16, rgba[b]) * alpha + 127) / 255),
            .g = @intCast((@as(u16, rgba[b + 1]) * alpha + 127) / 255),
            .b = @intCast((@as(u16, rgba[b + 2]) * alpha + 127) / 255),
            .a = rgba[b + 3],
        };
    }
    return .{
        .pixels = pma,
        .width = w,
        .height = h,
        .legacy_64x32 = legacy_64x32,
        .legacy_opaque_hat = legacy_opaque_hat,
        .cache_key = allocCacheKey(),
    };
}

pub fn defaultSkin(uuid: []const u8) SkinTexture {
    const idx = avatar.defaultIndex(uuid);
    if (!default_skins_loaded[idx]) {
        default_skins_loaded[idx] = true;
        if (decodePngToTexture(default_skin_pngs[idx], true)) |tex| {
            default_skins_cache[idx] = tex;
        }
    }
    return default_skins_cache[idx];
}

const EntryState = enum { empty, pending, ready, failed };

const AccountEntry = struct {
    state: EntryState = .empty,
    hash: [32]u8 = @splat(0),
    skin: SkinTexture = .{},
    cape: ?SkinTexture = null,
    model: avatar.SkinModel = .classic,
    last_use: u64 = 0,

    fn release(self: *AccountEntry, invalidate_gpu: bool) void {
        self.skin.release(invalidate_gpu);
        if (self.cape) |*c| c.release(invalidate_gpu);
        self.cape = null;
        self.state = .empty;
    }
};

const FileEntry = struct {
    state: EntryState = .empty,
    hash: [32]u8 = @splat(0),
    tex: SkinTexture = .{},
    last_use: u64 = 0,

    fn release(self: *FileEntry, invalidate_gpu: bool) void {
        self.tex.release(invalidate_gpu);
        self.state = .empty;
    }
};

const JobKind = enum { account, local_skin, local_cape };

const DecodeRequest = struct {
    kind: JobKind,
    hash: [32]u8,
    name: []u8 = &.{},
    uuid: []u8 = &.{},
    is_microsoft: bool = false,
    path: []u8 = &.{},

    fn deinit(self: DecodeRequest) void {
        const a = std.heap.page_allocator;
        if (self.name.len > 0) a.free(self.name);
        if (self.uuid.len > 0) a.free(self.uuid);
        if (self.path.len > 0) a.free(self.path);
    }
};

const DecodeResult = struct {
    kind: JobKind,
    hash: [32]u8,
    ok: bool = false,
    skin: SkinTexture = .{},
    cape: ?SkinTexture = null,
    model: avatar.SkinModel = .classic,

    fn release(self: *DecodeResult) void {
        self.skin.release(false);
        if (self.cape) |*c| c.release(false);
        self.cape = null;
    }
};

var account_cache: [account_cache_cap]AccountEntry = @splat(.{});
var file_cache: [file_cache_cap]FileEntry = @splat(.{});
var cache_clock: u64 = 0;

var queue_lock: std.atomic.Mutex = .unlocked;
var req_queue: [max_queue_items]?DecodeRequest = @splat(null);
var req_count: usize = 0;
var res_queue: [max_queue_items]?DecodeResult = @splat(null);
var res_count: usize = 0;
var worker_running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var worker_stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var worker_in_flight: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var worker_thread: ?std.Thread = null;
var worker_io: ?Io = null;

fn lockQueue() void {
    while (!queue_lock.tryLock()) std.atomic.spinLoopHint();
}

fn unlockQueue() void {
    queue_lock.unlock();
}

const HttpAdapter = struct {
    client: *http.Client,
    deadline: i96,

    fn get(context: *anyopaque, a: std.mem.Allocator, url: []const u8, cancellation: *const std.atomic.Value(bool)) !avatar.Response {
        const self: *HttpAdapter = @ptrCast(@alignCast(context));
        var response = try self.client.execute(.{
            .url = url,
            .max_response_bytes = if (std.mem.startsWith(u8, url, "https://textures.minecraft.net/texture/")) 128 * 1024 else 64 * 1024,
            .timeout_ms = 8000,
            .deadline_ns = self.deadline,
            .cancel = cancellation,
            .follow_redirects = false,
            .require_public_address = true,
        });
        defer response.deinit();
        const body = try a.dupe(u8, response.body);
        return .{ .status = response.status, .body = body };
    }
};

fn processRequest(io: Io, req: DecodeRequest) DecodeResult {
    var out: DecodeResult = .{ .kind = req.kind, .hash = req.hash };
    const a = std.heap.page_allocator;
    switch (req.kind) {
        .local_skin, .local_cape => {
            const bytes = Io.Dir.cwd().readFileAlloc(io, req.path, a, .limited(max_local_file_bytes)) catch return out;
            defer a.free(bytes);
            if (decodePngToTexture(bytes, req.kind == .local_skin)) |tex| {
                out.skin = tex;
                out.ok = true;
            }
            return out;
        },
        .account => {
            const deadline = Io.Clock.awake.now(io).nanoseconds + 12 * std.time.ns_per_s;
            var client = http.Client.init(a, io, .{}) catch return out;
            defer client.deinit();
            var adapter: HttpAdapter = .{ .client = &client, .deadline = deadline };
            var full = avatar.resolveFull(
                a,
                .{ .ctx = &adapter, .get = HttpAdapter.get },
                req.name,
                if (req.is_microsoft) req.uuid else null,
                true,
                &worker_stop,
            ) catch return out;
            defer full.deinit(a);

            out.model = full.model;
            if (full.skin) |skin_png| {
                saveDiskCache(io, req.hash, skin_png, full.cape, full.model);
                if (decodePngToTexture(skin_png, true)) |tex| {
                    out.skin = tex;
                    out.ok = true;
                }
            } else if (full.default_uuid) |du| {
                const default_png = default_skin_pngs[avatar.defaultIndex(&du)];
                saveDiskCache(io, req.hash, default_png, full.cape, full.model);
                if (decodePngToTexture(default_png, true)) |tex| {
                    out.skin = tex;
                    out.ok = true;
                }
            }
            if (full.cape) |cape_png| {
                out.cape = decodePngToTexture(cape_png, false);
            }
            return out;
        },
    }
}

fn workerLoop() void {
    const io = worker_io orelse return;
    while (!worker_stop.load(.acquire)) {
        var job: ?DecodeRequest = null;
        lockQueue();
        if (req_count > 0) {
            job = req_queue[0];
            var i: usize = 0;
            while (i + 1 < req_count) : (i += 1) req_queue[i] = req_queue[i + 1];
            req_queue[req_count - 1] = null;
            req_count -= 1;
            worker_in_flight.store(true, .release);
        }
        unlockQueue();

        if (job) |req| {
            defer req.deinit();
            var result = processRequest(io, req);
            var pushed = false;
            lockQueue();
            if (res_count < max_queue_items) {
                res_queue[res_count] = result;
                res_count += 1;
                pushed = true;
            }
            worker_in_flight.store(false, .release);
            unlockQueue();
            if (!pushed) result.release();
        } else {
            io.sleep(Io.Duration.fromMilliseconds(25), .awake) catch {};
        }
    }
    worker_running.store(false, .release);
}

fn ensureWorker(io: Io) void {
    if (builtin.is_test) return;
    if (worker_running.load(.acquire)) return;
    worker_io = io;
    worker_stop.store(false, .release);
    worker_running.store(true, .release);
    worker_thread = std.Thread.spawn(.{}, workerLoop, .{}) catch {
        worker_running.store(false, .release);
        return;
    };
}

pub fn shutdown() void {
    worker_stop.store(true, .release);
    if (worker_thread) |t| {
        t.join();
        worker_thread = null;
    }
    worker_in_flight.store(false, .release);
    lockQueue();
    for (0..req_count) |i| {
        if (req_queue[i]) |r| r.deinit();
        req_queue[i] = null;
    }
    req_count = 0;
    for (0..res_count) |i| {
        if (res_queue[i]) |*r| r.release();
        res_queue[i] = null;
    }
    res_count = 0;
    unlockQueue();
    for (&account_cache) |*e| e.release(false);
    for (&file_cache) |*e| e.release(false);
    for (&default_skins_cache, 0..) |*e, i| {
        e.release(false);
        default_skins_loaded[i] = false;
    }
    cache_root_len = 0;
}

pub fn poll() bool {
    var local_buf: [max_queue_items]DecodeResult = undefined;
    var local_count: usize = 0;
    var still_busy = false;

    lockQueue();
    for (0..res_count) |i| {
        if (res_queue[i]) |r| {
            local_buf[local_count] = r;
            local_count += 1;
        }
        res_queue[i] = null;
    }
    res_count = 0;
    still_busy = req_count > 0 or worker_in_flight.load(.acquire);
    unlockQueue();

    for (local_buf[0..local_count]) |*res| {
        var matched = false;
        switch (res.kind) {
            .account => {
                for (&account_cache) |*entry| {
                    if (entry.state != .empty and std.mem.eql(u8, &entry.hash, &res.hash)) {
                        if (res.ok) {
                            entry.release(true);
                            entry.hash = res.hash;
                            entry.last_use = cache_clock;
                            entry.skin = res.skin;
                            entry.cape = res.cape;
                            entry.model = res.model;
                            entry.state = .ready;
                        } else {
                            if (entry.state != .ready) {
                                entry.release(true);
                                entry.hash = res.hash;
                                entry.last_use = cache_clock;
                                entry.state = .failed;
                            }
                            res.release();
                        }
                        matched = true;
                        break;
                    }
                }
            },
            .local_skin, .local_cape => {
                for (&file_cache) |*entry| {
                    if (entry.state != .empty and std.mem.eql(u8, &entry.hash, &res.hash)) {
                        entry.release(true);
                        entry.hash = res.hash;
                        entry.last_use = cache_clock;
                        if (res.ok) {
                            entry.tex = res.skin;
                            entry.state = .ready;
                        } else {
                            entry.state = .failed;
                            res.release();
                        }
                        matched = true;
                        break;
                    }
                }
            },
        }
        if (!matched) res.release();
    }

    if (local_count > 0) {
        dvui.refresh(null, @src(), null);
        return true;
    }
    if (still_busy) {
        dvui.timer(dvui.Id.extendId(null, @src(), 0), 80_000);
        return true;
    }
    for (&account_cache) |e| {
        if (e.state == .pending) {
            dvui.timer(dvui.Id.extendId(null, @src(), 1), 100_000);
            return true;
        }
    }
    for (&file_cache) |e| {
        if (e.state == .pending) {
            dvui.timer(dvui.Id.extendId(null, @src(), 2), 60_000);
            return true;
        }
    }
    return false;
}

pub fn requestAccount(io: ?Io, account: config.Account) SkinBundle {
    const fallback: SkinBundle = .{
        .skin = defaultSkin(account.uuid),
        .cape = null,
        .model = avatar.defaultModel(account.uuid),
    };
    if (builtin.is_test) return fallback;

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(@tagName(account.kind));
    hasher.update(":");
    hasher.update(account.uuid);
    hasher.update(":");
    hasher.update(account.name);
    var hash: [32]u8 = undefined;
    hasher.final(&hash);

    cache_clock +%= 1;
    var free_idx: ?usize = null;
    var oldest_idx: usize = 0;
    var oldest_use: u64 = std.math.maxInt(u64);
    for (&account_cache, 0..) |*entry, i| {
        if (entry.state != .empty and std.mem.eql(u8, &entry.hash, &hash)) {
            entry.last_use = cache_clock;
            if (entry.state == .ready and entry.skin.valid()) {
                return .{ .skin = entry.skin, .cape = entry.cape, .model = entry.model };
            }
            return fallback;
        }
        if (entry.state == .empty) {
            if (free_idx == null) free_idx = i;
            continue;
        }
        if (entry.state != .pending and entry.last_use < oldest_use) {
            oldest_use = entry.last_use;
            oldest_idx = i;
        }
    }

    if (free_idx == null and oldest_use == std.math.maxInt(u64)) return fallback;
    const active_io = io orelse return fallback;

    // Fast synchronous disk-cache hit so cached skins appear on frame 1 without flashing default skin.
    if (tryLoadDiskCache(active_io, hash)) |disk| {
        const slot = &account_cache[free_idx orelse oldest_idx];
        slot.release(true);
        slot.hash = hash;
        slot.skin = disk.skin;
        slot.cape = disk.cape;
        slot.model = disk.model;
        slot.state = .ready;
        slot.last_use = cache_clock;
        if (disk.stale) {
            ensureWorker(active_io);
            const a = std.heap.page_allocator;
            if (a.dupe(u8, account.name) catch null) |name_copy| {
                if (a.dupe(u8, account.uuid) catch null) |uuid_copy| {
                    lockQueue();
                    if (req_count < max_queue_items) {
                        req_queue[req_count] = .{
                            .kind = .account,
                            .hash = hash,
                            .name = name_copy,
                            .uuid = uuid_copy,
                            .is_microsoft = account.kind == .microsoft,
                        };
                        req_count += 1;
                        unlockQueue();
                        dvui.timer(dvui.Id.extendId(null, @src(), 1), 80_000);
                    } else {
                        unlockQueue();
                        a.free(name_copy);
                        a.free(uuid_copy);
                    }
                } else {
                    a.free(name_copy);
                }
            }
        }
        return .{ .skin = slot.skin, .cape = slot.cape, .model = slot.model };
    }

    ensureWorker(active_io);

    const a = std.heap.page_allocator;
    const name_copy = a.dupe(u8, account.name) catch return fallback;
    const uuid_copy = a.dupe(u8, account.uuid) catch {
        a.free(name_copy);
        return fallback;
    };

    lockQueue();
    if (req_count >= max_queue_items) {
        unlockQueue();
        a.free(name_copy);
        a.free(uuid_copy);
        return fallback;
    }
    req_queue[req_count] = .{
        .kind = .account,
        .hash = hash,
        .name = name_copy,
        .uuid = uuid_copy,
        .is_microsoft = account.kind == .microsoft,
    };
    req_count += 1;
    unlockQueue();

    const slot = &account_cache[free_idx orelse oldest_idx];
    slot.release(true);
    slot.hash = hash;
    slot.state = .pending;
    slot.last_use = cache_clock;
    dvui.timer(dvui.Id.extendId(null, @src(), 0), 80_000);
    return fallback;
}

pub fn requestLocalFile(io: ?Io, path: []const u8, is_cape: bool) ?SkinTexture {
    if (path.len == 0 or builtin.is_test) return null;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(if (is_cape) "cape:" else "skin:");
    hasher.update(path);
    var hash: [32]u8 = undefined;
    hasher.final(&hash);

    cache_clock +%= 1;
    var free_idx: ?usize = null;
    var oldest_idx: usize = 0;
    var oldest_use: u64 = std.math.maxInt(u64);
    for (&file_cache, 0..) |*entry, i| {
        if (entry.state != .empty and std.mem.eql(u8, &entry.hash, &hash)) {
            entry.last_use = cache_clock;
            return if (entry.state == .ready and entry.tex.valid()) entry.tex else null;
        }
        if (entry.state == .empty) {
            if (free_idx == null) free_idx = i;
            continue;
        }
        if (entry.state != .pending and entry.last_use < oldest_use) {
            oldest_use = entry.last_use;
            oldest_idx = i;
        }
    }

    if (free_idx == null and oldest_use == std.math.maxInt(u64)) return null;
    const active_io = io orelse return null;
    ensureWorker(active_io);

    const a = std.heap.page_allocator;
    const path_copy = a.dupe(u8, path) catch return null;
    lockQueue();
    if (req_count >= max_queue_items) {
        unlockQueue();
        a.free(path_copy);
        return null;
    }
    req_queue[req_count] = .{
        .kind = if (is_cape) .local_cape else .local_skin,
        .hash = hash,
        .path = path_copy,
    };
    req_count += 1;
    unlockQueue();

    const slot = &file_cache[free_idx orelse oldest_idx];
    slot.release(true);
    slot.hash = hash;
    slot.state = .pending;
    slot.last_use = cache_clock;
    dvui.timer(dvui.Id.extendId(null, @src(), 0), 60_000);
    return null;
}

pub fn invalidateLocalFile(path: []const u8, is_cape: bool) void {
    if (path.len == 0) return;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(if (is_cape) "cape:" else "skin:");
    hasher.update(path);
    var hash: [32]u8 = undefined;
    hasher.final(&hash);

    for (&file_cache) |*entry| {
        if (entry.state != .empty and std.mem.eql(u8, &entry.hash, &hash)) {
            entry.release(true);
            break;
        }
    }
}
