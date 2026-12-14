//! Asynchronous background thumbnail & high-res preview decoder/cache for Screenshots,
//! plus cross-platform Copy-to-Clipboard (Wayland `wl-copy`, Windows Win32 `CF_DIB`, macOS `osascript`),
//! Open-in-Default-App, and Reveal-in-File-Manager helpers.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const image_resample = @import("image_resample.zig");
const toast = @import("toast.zig");
const i18n = @import("i18n.zig");
const webp_decoder = @import("../core/webp_decode.zig");
const worlds_manager = @import("../application/worlds_manager.zig");
const screenshots_manager = @import("../application/screenshots_manager.zig");

extern fn WebPGetInfo([*]const u8, usize, *c_int, *c_int) c_int;

const max_file_bytes: usize = 32 * 1024 * 1024;
const thumb_max_side: u32 = 440;
const preview_max_side: u32 = 1920;
const mip_level_count: usize = 4;
const thumb_cache_cap: usize = 96;
const preview_cache_cap: usize = 6;
const max_queue_items: usize = 24;

pub const Tier = enum {
    thumb,
    preview,
};

pub const MipLevel = image_resample.MipLevel;

pub const Image = struct {
    mips: [mip_level_count]MipLevel,
    mip_count: usize,
    width: u32,
    height: u32,
    orig_width: u32,
    orig_height: u32,

    pub fn sourceForSize(self: Image, draw_w: f32, draw_h: f32) dvui.ImageSource {
        return image_resample.sourceForSize(self.mips[0..self.mip_count], draw_w, draw_h);
    }
};

pub fn renderImage(img: Image, rs: dvui.RectScale, cover: bool, corner_r: f32) void {
    image_resample.renderMipImage(img.mips[0..img.mip_count], img.width, img.height, rs, cover, corner_r);
}

const CacheState = enum {
    empty,
    pending,
    ready,
    failed,
};

const CacheEntry = struct {
    state: CacheState = .empty,
    hash: [32]u8 = @splat(0),
    mips: [mip_level_count]MipLevel = @splat(.{}),
    mip_count: usize = 0,
    orig_width: u32 = 0,
    orig_height: u32 = 0,
    last_use: u64 = 0,

    fn toImage(self: *const CacheEntry) Image {
        return .{
            .mips = self.mips,
            .mip_count = self.mip_count,
            .width = self.mips[0].width,
            .height = self.mips[0].height,
            .orig_width = self.orig_width,
            .orig_height = self.orig_height,
        };
    }

    fn release(self: *CacheEntry, invalidate_gpu: bool) void {
        for (self.mips[0..self.mip_count]) |*mip| {
            if (invalidate_gpu and self.state == .ready and mip.pixels.len > 0) {
                dvui.textureInvalidateCache(mip.source().hash());
            }
            if (mip.pixels.len > 0) {
                std.heap.page_allocator.free(mip.pixels);
                mip.pixels = &.{};
            }
            mip.width = 0;
            mip.height = 0;
        }
        self.mip_count = 0;
        self.orig_width = 0;
        self.orig_height = 0;
        self.state = .empty;
    }
};

const DecodeRequest = struct {
    hash: [32]u8,
    tier: Tier,
    path: []u8,
};

const DecodeResult = struct {
    hash: [32]u8,
    tier: Tier,
    ok: bool,
    mips: [mip_level_count]MipLevel = @splat(.{}),
    mip_count: usize = 0,
    orig_width: u32 = 0,
    orig_height: u32 = 0,
};

var thumb_cache: [thumb_cache_cap]CacheEntry = @splat(.{});
var preview_cache: [preview_cache_cap]CacheEntry = @splat(.{});
var cache_clock: u64 = 0;

var queue_lock: std.atomic.Mutex = .unlocked;
var req_queue: [max_queue_items]?DecodeRequest = @splat(null);
var req_count: usize = 0;
var res_queue: [max_queue_items]?DecodeResult = @splat(null);
var res_count: usize = 0;
var worker_running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var worker_stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var worker_thread: ?std.Thread = null;
var worker_io: ?std.Io = null;

fn lockQueue() void {
    while (!queue_lock.tryLock()) {
        std.atomic.spinLoopHint();
    }
}

fn unlockQueue() void {
    queue_lock.unlock();
}

fn decodeToResult(io: std.Io, req: DecodeRequest) DecodeResult {
    const a = std.heap.page_allocator;
    var out: DecodeResult = .{ .hash = req.hash, .tier = req.tier, .ok = false };
    const max_side: u32 = if (req.tier == .thumb) thumb_max_side else preview_max_side;
    const target_mips: usize = if (req.tier == .thumb) 2 else mip_level_count;

    const decoded = image_resample.decodeLocalImage(
        a,
        io,
        req.path,
        max_file_bytes,
        36_000_000,
        max_side,
        "screenshot",
    ) orelse return out;

    out.orig_width = decoded.orig_w;
    out.orig_height = decoded.orig_h;
    out.mip_count = switch (target_mips) {
        2 => image_resample.buildMipChain(a, .{ .pixels = decoded.pixels, .width = decoded.w, .height = decoded.h }, 2, out.mips[0..2]),
        else => image_resample.buildMipChain(a, .{ .pixels = decoded.pixels, .width = decoded.w, .height = decoded.h }, mip_level_count, &out.mips),
    };
    out.ok = true;
    return out;
}

fn workerLoop() void {
    const io = worker_io orelse return;
    while (!worker_stop.load(.acquire)) {
        var job: ?DecodeRequest = null;
        lockQueue();
        if (req_count > 0) {
            // Prioritize preview requests over thumbnails for snappy lightbox display.
            var pick: usize = 0;
            for (0..req_count) |i| {
                if (req_queue[i]) |r| {
                    if (r.tier == .preview) {
                        pick = i;
                        break;
                    }
                }
            }
            job = req_queue[pick];
            var i: usize = pick;
            while (i + 1 < req_count) : (i += 1) {
                req_queue[i] = req_queue[i + 1];
            }
            req_queue[req_count - 1] = null;
            req_count -= 1;
        }
        unlockQueue();

        if (job) |req| {
            defer std.heap.page_allocator.free(req.path);
            const result = decodeToResult(io, req);

            var pushed = false;
            lockQueue();
            if (res_count < max_queue_items) {
                res_queue[res_count] = result;
                res_count += 1;
                pushed = true;
            }
            unlockQueue();
            if (!pushed) {
                for (result.mips[0..result.mip_count]) |mip| {
                    if (mip.pixels.len > 0) std.heap.page_allocator.free(mip.pixels);
                }
            }
        } else {
            io.sleep(std.Io.Duration.fromMilliseconds(20), .awake) catch {};
        }
    }
    worker_running.store(false, .release);
}

fn ensureWorker(io: std.Io) void {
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
    lockQueue();
    for (0..req_count) |i| {
        if (req_queue[i]) |r| std.heap.page_allocator.free(r.path);
        req_queue[i] = null;
    }
    req_count = 0;
    for (0..res_count) |i| {
        if (res_queue[i]) |r| {
            for (r.mips[0..r.mip_count]) |mip| {
                if (mip.pixels.len > 0) std.heap.page_allocator.free(mip.pixels);
            }
        }
        res_queue[i] = null;
    }
    res_count = 0;
    unlockQueue();
    for (&thumb_cache) |*entry| entry.release(false);
    for (&preview_cache) |*entry| entry.release(false);
}

fn cacheSlice(tier: Tier) []CacheEntry {
    return switch (tier) {
        .thumb => &thumb_cache,
        .preview => &preview_cache,
    };
}

/// Drains finished background decodes into the main-thread LRU caches.
/// Returns true if any new image became ready or if jobs are still in flight.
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
    still_busy = req_count > 0;
    unlockQueue();

    for (local_buf[0..local_count]) |res| {
        const cache = cacheSlice(res.tier);
        var matched = false;
        for (cache) |*entry| {
            if (entry.state != .empty and std.mem.eql(u8, &entry.hash, &res.hash)) {
                entry.release(true);
                entry.hash = res.hash;
                entry.last_use = cache_clock;
                if (res.ok) {
                    entry.mips = res.mips;
                    entry.mip_count = res.mip_count;
                    entry.orig_width = res.orig_width;
                    entry.orig_height = res.orig_height;
                    entry.state = .ready;
                } else {
                    entry.state = .failed;
                }
                matched = true;
                break;
            }
        }
        if (!matched) {
            for (res.mips[0..res.mip_count]) |mip| {
                if (mip.pixels.len > 0) std.heap.page_allocator.free(mip.pixels);
            }
        }
    }

    if (local_count > 0) {
        dvui.refresh(null, @src(), null);
        return true;
    }
    if (still_busy) {
        dvui.timer(dvui.Id.extendId(null, @src(), 0), 40_000);
        return true;
    }
    // Also check if any slot is still in .pending (currently being decoded by worker).
    for (&thumb_cache) |e| {
        if (e.state == .pending) {
            dvui.timer(dvui.Id.extendId(null, @src(), 1), 50_000);
            return true;
        }
    }
    for (&preview_cache) |e| {
        if (e.state == .pending) {
            dvui.timer(dvui.Id.extendId(null, @src(), 2), 40_000);
            return true;
        }
    }
    return false;
}

pub fn requestImage(io: ?std.Io, path: []const u8, tier: Tier) ?Image {
    if (path.len == 0 or builtin.is_test) return null;
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(path, &hash, .{});

    cache_clock +%= 1;
    const cache = cacheSlice(tier);
    var free_idx: ?usize = null;
    var oldest_idx: usize = 0;
    var oldest_use: u64 = std.math.maxInt(u64);

    for (cache, 0..) |*entry, i| {
        if (entry.state != .empty and std.mem.eql(u8, &entry.hash, &hash)) {
            entry.last_use = cache_clock;
            return if (entry.state == .ready) entry.toImage() else null;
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

    // Avoid evicting an active .pending slot if all cache slots are in flight.
    if (free_idx == null and oldest_use == std.math.maxInt(u64)) return null;

    const active_io = io orelse return null;
    ensureWorker(active_io);

    // Enqueue decode job if queue has room.
    lockQueue();
    if (req_count >= max_queue_items) {
        unlockQueue();
        return null;
    }
    const path_copy = std.heap.page_allocator.dupe(u8, path) catch {
        unlockQueue();
        return null;
    };
    req_queue[req_count] = .{ .hash = hash, .tier = tier, .path = path_copy };
    req_count += 1;
    unlockQueue();

    const slot = &cache[free_idx orelse oldest_idx];
    slot.release(true);
    slot.hash = hash;
    slot.state = .pending;
    slot.last_use = cache_clock;
    // Ensure DVUI wakes up to poll the worker even if poll() already ran earlier this frame.
    dvui.timer(dvui.Id.extendId(null, @src(), 0), 40_000);
    return null;
}

pub fn invalidatePath(path: []const u8) void {
    if (path.len == 0) return;
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(path, &hash, .{});
    for (&thumb_cache) |*entry| {
        if (entry.state != .empty and std.mem.eql(u8, &entry.hash, &hash)) {
            entry.release(true);
            break;
        }
    }
    for (&preview_cache) |*entry| {
        if (entry.state != .empty and std.mem.eql(u8, &entry.hash, &hash)) {
            entry.release(true);
            break;
        }
    }
}

pub fn openScreenshot(allocator: std.mem.Allocator, file_path: []const u8) bool {
    if (file_path.len == 0 or builtin.is_test) return false;
    const uri = worlds_manager.fileUri(allocator, file_path, if (builtin.os.tag == .windows) .windows else .posix) catch return false;
    defer allocator.free(uri);
    dvui.currentWindow().backend.openURL(uri, true) catch return false;
    return true;
}

pub fn revealScreenshot(mgr: *screenshots_manager.Manager, allocator: std.mem.Allocator, file_path: []const u8) bool {
    if (file_path.len == 0 or builtin.is_test) return false;
    if (mgr.revealInFileManager(file_path)) return true;
    const parent = std.fs.path.dirname(file_path) orelse return false;
    const uri = worlds_manager.fileUri(allocator, parent, if (builtin.os.tag == .windows) .windows else .posix) catch return false;
    defer allocator.free(uri);
    dvui.currentWindow().backend.openURL(uri, true) catch return false;
    return true;
}

pub fn copyWithToast(mgr: *screenshots_manager.Manager, io: ?std.Io, file_path: []const u8) void {
    const s_t = i18n.t().screenshots;
    if (copyImageToClipboard(mgr, io, file_path)) {
        toast.success(s_t.copied_ok);
    } else {
        toast.warning(s_t.copy_failed);
    }
}

pub fn openWithToast(allocator: std.mem.Allocator, file_path: []const u8) void {
    if (!openScreenshot(allocator, file_path)) {
        toast.warning(i18n.t().screenshots.open_failed);
    }
}

pub fn revealWithToast(mgr: *screenshots_manager.Manager, allocator: std.mem.Allocator, file_path: []const u8) void {
    if (!revealScreenshot(mgr, allocator, file_path)) {
        toast.warning(i18n.t().screenshots.reveal_failed);
    }
}

/// Handles mouse wheel over `wd` and Left/Right arrow keys for paging through screenshots.
/// Returns the next index when flipped, or null otherwise.
pub fn handleFlipEvents(
    wd: *const dvui.WidgetData,
    allow_wheel: bool,
    allow_keys: bool,
    cur_idx: usize,
    count: usize,
) ?usize {
    if (count <= 1) return null;
    const rect = wd.borderRectScale().r;
    for (dvui.events()) |*event| {
        if (event.handled) continue;
        if (allow_wheel and event.evt == .mouse and event.evt.mouse.action == .wheel_y) {
            if (dvui.eventMatch(event, .{ .id = wd.id, .r = rect })) {
                const dy = event.evt.mouse.action.wheel_y;
                event.handle(@src(), wd);
                if (dy < 0) return (cur_idx + 1) % count;
                if (dy > 0) return if (cur_idx == 0) count - 1 else cur_idx - 1;
            }
        } else if (allow_keys and event.evt == .key) {
            const ke = event.evt.key;
            if (ke.action == .down or ke.action == .repeat) {
                if (ke.code == .left) {
                    event.handle(@src(), wd);
                    return if (cur_idx == 0) count - 1 else cur_idx - 1;
                } else if (ke.code == .right) {
                    event.handle(@src(), wd);
                    return (cur_idx + 1) % count;
                }
            }
        }
    }
    return null;
}

// Windows native CF_DIB clipboard writer (zero external processes, supports PNG/JPG/WebP).
const win32 = if (builtin.os.tag == .windows) struct {
    const BOOL = c_int;
    const UINT = c_uint;
    const HWND = ?*anyopaque;
    const HGLOBAL = ?*anyopaque;
    const GMEM_MOVEABLE: UINT = 0x0002;
    const CF_DIB: UINT = 8;

    extern "user32" fn OpenClipboard(hWndNewOwner: HWND) callconv(.winapi) BOOL;
    extern "user32" fn EmptyClipboard() callconv(.winapi) BOOL;
    extern "user32" fn SetClipboardData(uFormat: UINT, hMem: HGLOBAL) callconv(.winapi) HGLOBAL;
    extern "user32" fn CloseClipboard() callconv(.winapi) BOOL;
    extern "kernel32" fn GlobalAlloc(uFlags: UINT, dwBytes: usize) callconv(.winapi) HGLOBAL;
    extern "kernel32" fn GlobalLock(hMem: HGLOBAL) callconv(.winapi) ?[*]u8;
    extern "kernel32" fn GlobalUnlock(hMem: HGLOBAL) callconv(.winapi) BOOL;
    extern "kernel32" fn GlobalFree(hMem: HGLOBAL) callconv(.winapi) HGLOBAL;

    fn copyRgbaAsDib(rgba: []const u8, width: u32, height: u32) bool {
        const w: usize = @intCast(width);
        const h: usize = @intCast(height);
        const pixel_bytes = w * h * 4;
        const header_size: usize = 40;
        const total_size = header_size + pixel_bytes;

        const hmem = GlobalAlloc(GMEM_MOVEABLE, total_size) orelse return false;
        const ptr = GlobalLock(hmem) orelse {
            _ = GlobalFree(hmem);
            return false;
        };

        var hdr: [40]u8 = @splat(0);
        std.mem.writeInt(u32, hdr[0..4], 40, .little); // biSize
        std.mem.writeInt(i32, hdr[4..8], @intCast(width), .little); // biWidth
        std.mem.writeInt(i32, hdr[8..12], @intCast(height), .little); // biHeight (positive = bottom-up)
        std.mem.writeInt(u16, hdr[12..14], 1, .little); // biPlanes
        std.mem.writeInt(u16, hdr[14..16], 32, .little); // biBitCount
        std.mem.writeInt(u32, hdr[16..20], 0, .little); // biCompression = BI_RGB
        std.mem.writeInt(u32, hdr[20..24], @intCast(pixel_bytes), .little); // biSizeImage
        @memcpy(ptr[0..40], &hdr);

        const dst_pixels = ptr[40..total_size];
        for (0..h) |y| {
            const src_row = (h - 1 - y) * w * 4;
            const dst_row = y * w * 4;
            for (0..w) |x| {
                const s = src_row + x * 4;
                const d = dst_row + x * 4;
                dst_pixels[d + 0] = rgba[s + 2]; // B
                dst_pixels[d + 1] = rgba[s + 1]; // G
                dst_pixels[d + 2] = rgba[s + 0]; // R
                dst_pixels[d + 3] = rgba[s + 3]; // A
            }
        }
        _ = GlobalUnlock(hmem);

        if (OpenClipboard(null) == 0) {
            _ = GlobalFree(hmem);
            return false;
        }
        defer _ = CloseClipboard();
        _ = EmptyClipboard();
        if (SetClipboardData(CF_DIB, hmem) == null) {
            _ = GlobalFree(hmem);
            return false;
        }
        return true;
    }
} else struct {};

pub fn copyImageToClipboard(mgr: *screenshots_manager.Manager, io: ?std.Io, file_path: []const u8) bool {
    if (file_path.len == 0 or builtin.is_test) return false;
    if (builtin.os.tag == .windows) {
        const active_io = io orelse return false;
        const a = std.heap.page_allocator;
        const bytes = std.Io.Dir.cwd().readFileAlloc(active_io, file_path, a, .limited(max_file_bytes)) catch return false;
        defer a.free(bytes);
        if (bytes.len < 12) return false;

        if (image_resample.isWebp(bytes)) {
            var cw: c_int = 0;
            var ch: c_int = 0;
            if (WebPGetInfo(bytes.ptr, bytes.len, &cw, &ch) == 0 or cw <= 0 or ch <= 0) return false;
            const w: u32 = @intCast(cw);
            const h: u32 = @intCast(ch);
            if (@as(u64, w) * @as(u64, h) > 36_000_000) return false;
            const rgba = a.alloc(u8, @as(usize, w) * @as(usize, h) * 4) catch return false;
            defer a.free(rgba);
            webp_decoder.rgbaInto(active_io, bytes, rgba, @intCast(w * 4)) catch return false;
            return win32.copyRgbaAsDib(rgba, w, h);
        } else {
            const img = dvui.Color.PMAImage.fromImageFile("clip-img", a, bytes) catch return false;
            defer a.free(img.pma);
            if (img.width == 0 or img.height == 0) return false;
            const rgba = a.alloc(u8, img.pma.len * 4) catch return false;
            defer a.free(rgba);
            for (img.pma, 0..) |p, i| {
                const base = i * 4;
                if (p.a == 0) {
                    rgba[base + 0] = 0;
                    rgba[base + 1] = 0;
                    rgba[base + 2] = 0;
                    rgba[base + 3] = 0;
                } else if (p.a == 255) {
                    rgba[base + 0] = p.r;
                    rgba[base + 1] = p.g;
                    rgba[base + 2] = p.b;
                    rgba[base + 3] = 255;
                } else {
                    const a_u: u32 = p.a;
                    rgba[base + 0] = @intCast(@min(255, (@as(u32, p.r) * 255 + a_u / 2) / a_u));
                    rgba[base + 1] = @intCast(@min(255, (@as(u32, p.g) * 255 + a_u / 2) / a_u));
                    rgba[base + 2] = @intCast(@min(255, (@as(u32, p.b) * 255 + a_u / 2) / a_u));
                    rgba[base + 3] = p.a;
                }
            }
            return win32.copyRgbaAsDib(rgba, img.width, img.height);
        }
    }
    return mgr.copyFileToClipboardUnix(file_path);
}
