//! Pure-Zig 3D Minecraft player & cape renderer using DVUI's native `renderTriangles`.
//! Supports Classic (4px) & Slim (3px) models, 64x64 + legacy 64x32 + HD skins,
//! 64x32 + HD capes, outer overlay layers, animations, and interactive drag-to-rotate.
const std = @import("std");
const dvui = @import("dvui");
const home_tiles = @import("../core/home_tiles.zig");
const avatar = @import("../core/avatar.zig");
const skin_media = @import("skin_media.zig");

pub const default_yaw: f32 = -0.38; // ~-22 deg, natural 3/4 front view
pub const default_pitch: f32 = 0.12; // ~+7 deg slight look-down

const RenderCacheKey = struct {
    skin_key: u64 = 0,
    cape_key: u64 = 0,
    model: avatar.SkinModel = .classic,
    animation: home_tiles.SkinAnimation = .none,
    legacy_64x32: bool = false,
    legacy_opaque_hat: bool = false,
    yaw_bits: u32 = 0,
    pitch_bits: u32 = 0,
    head_yaw_bits: u32 = 0,
    head_pitch_bits: u32 = 0,
    anim_time_bits: u32 = 0,
    rt_w: u32 = 0,
    rt_h: u32 = 0,
    two_stage: bool = false,

    fn eql(a: RenderCacheKey, b: RenderCacheKey) bool {
        return std.meta.eql(a, b);
    }
};

pub const ViewState = struct {
    yaw: f32 = default_yaw,
    pitch: f32 = default_pitch,
    head_yaw: f32 = 0.0,
    head_pitch: f32 = 0.0,
    dragging: bool = false,
    last_mouse: dvui.Point.Physical = .{},
    last_click_ns: i128 = 0,
    last_frame_ns: i128 = 0,
    anim_time: f32 = 0.0,
    rt_main: ?dvui.TextureTarget = null,
    rt_mid: ?dvui.TextureTarget = null,
    cache_valid: bool = false,
    last_cache_key: RenderCacheKey = .{},

    /// Defer destruction of cached offscreen targets to the end of the current frame.
    /// Must only be called between `Window.begin` and `Window.end`.
    pub fn releaseTargets(self: *ViewState) void {
        if (self.rt_main) |t| t.destroyLater();
        if (self.rt_mid) |t| t.destroyLater();
        self.rt_main = null;
        self.rt_mid = null;
        self.cache_valid = false;
    }
};

pub const RenderParams = struct {
    skin: skin_media.SkinTexture,
    cape: ?skin_media.SkinTexture = null,
    model: avatar.SkinModel = .classic,
    animation: home_tiles.SkinAnimation = .idle,
    auto_reset: bool = true,
    follow_mouse: bool = true,
    allow_drag: bool = true,
};

const Vec3 = struct {
    x: f32,
    y: f32,
    z: f32,

    fn add(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z };
    }
    fn sub(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z };
    }
    fn cross(a: Vec3, b: Vec3) Vec3 {
        return .{
            .x = a.y * b.z - a.z * b.y,
            .y = a.z * b.x - a.x * b.z,
            .z = a.x * b.y - a.y * b.x,
        };
    }
    fn dot(a: Vec3, b: Vec3) f32 {
        return a.x * b.x + a.y * b.y + a.z * b.z;
    }
    fn normalize(v: Vec3) Vec3 {
        const len = @sqrt(v.x * v.x + v.y * v.y + v.z * v.z);
        if (len < 1e-6) return .{ .x = 0, .y = 0, .z = 1 };
        return .{ .x = v.x / len, .y = v.y / len, .z = v.z / len };
    }
    fn rotX(v: Vec3, angle: f32) Vec3 {
        if (angle == 0) return v;
        const c = @cos(angle);
        const s = @sin(angle);
        return .{ .x = v.x, .y = v.y * c - v.z * s, .z = v.y * s + v.z * c };
    }
    fn rotY(v: Vec3, angle: f32) Vec3 {
        if (angle == 0) return v;
        const c = @cos(angle);
        const s = @sin(angle);
        return .{ .x = v.x * c + v.z * s, .y = v.y, .z = -v.x * s + v.z * c };
    }
    fn rotZ(v: Vec3, angle: f32) Vec3 {
        if (angle == 0) return v;
        const c = @cos(angle);
        const s = @sin(angle);
        return .{ .x = v.x * c - v.y * s, .y = v.x * s + v.y * c, .z = v.z };
    }
};

const TexKind = enum { skin, cape };

const ProjectedQuad = struct {
    pts: [4]dvui.Point.Physical,
    uvs: [4]@Vector(2, f32),
    shade: u8,
    depth: f32,
    tex: TexKind,
};

const PartXform = struct {
    pivot: Vec3,
    rot_x: f32 = 0,
    rot_y: f32 = 0,
    rot_z: f32 = 0,
    offset_y: f32 = 0,
};

const BoxSpec = struct {
    /// Local box min/max relative to `xform.pivot`.
    min: Vec3,
    max: Vec3,
    /// Texture coordinates in logical 64x64 (skin) or 64x32 (cape) pixels.
    u: f32,
    v: f32,
    tw: f32,
    th: f32,
    td: f32,
    tex_w: f32,
    tex_h: f32,
    tex: TexKind,
    mirror_x: bool = false,
    swap_front_back: bool = false,
    double_sided: bool = false,
    depth_bias: f32 = 0.0,
    xform: PartXform,
};

const QuadCollector = struct {
    quads: [128]ProjectedQuad = undefined,
    count: usize = 0,
    yaw: f32,
    pitch: f32,
    cx: f32,
    cy: f32,
    scale: f32,
    cam_dist: f32,

    fn transformPoint(self: *const QuadCollector, local: Vec3, xform: PartXform) Vec3 {
        var p = local;
        p = p.rotZ(xform.rot_z);
        p = p.rotX(xform.rot_x);
        p = p.rotY(xform.rot_y);
        p = p.add(xform.pivot);
        p.y += xform.offset_y;
        // Global camera orientation
        p = p.rotY(self.yaw);
        p = p.rotX(self.pitch);
        return p;
    }

    fn project(self: *const QuadCollector, p: Vec3) dvui.Point.Physical {
        const dz = @max(6.0, self.cam_dist - p.z);
        const persp = self.cam_dist / dz;
        return .{
            .x = self.cx + p.x * self.scale * persp,
            .y = self.cy - p.y * self.scale * persp,
        };
    }

    fn pushFace(
        self: *QuadCollector,
        v0: Vec3,
        v1: Vec3,
        v2: Vec3,
        v3: Vec3,
        u_left: f32,
        v_top: f32,
        u_right: f32,
        v_bot: f32,
        tex_w: f32,
        tex_h: f32,
        tex: TexKind,
        double_sided: bool,
        depth_bias: f32,
    ) void {
        if (self.count >= self.quads.len) return;

        const e1 = v1.sub(v0);
        const e2 = v2.sub(v0);
        const normal = e2.cross(e1).normalize();
        const center = Vec3{
            .x = (v0.x + v1.x + v2.x + v3.x) * 0.25,
            .y = (v0.y + v1.y + v2.y + v3.y) * 0.25,
            .z = (v0.z + v1.z + v2.z + v3.z) * 0.25,
        };
        // View vector from surface toward camera at (0, 0, cam_dist)
        const view = (Vec3{ .x = 0, .y = 0, .z = self.cam_dist }).sub(center);
        const facing = normal.dot(view);
        if (!double_sided and facing <= 0.0) return;

        // Soft studio lighting: ambient 0.68 + directional 0.32
        const light_dir = (Vec3{ .x = 0.28, .y = 0.55, .z = 0.78 }).normalize();
        const ndl = @abs(normal.dot(light_dir));
        const lum = std.math.clamp(0.68 + 0.32 * ndl, 0.55, 1.0);
        const shade: u8 = @intFromFloat(@round(lum * 255.0));

        // Tiny UV inset prevents bleeding from adjacent Minecraft skin atlas regions.
        const eps_u: f32 = 0.02 / tex_w;
        const eps_v: f32 = 0.02 / tex_h;
        const lu0 = if (u_left <= u_right) u_left / tex_w + eps_u else u_left / tex_w - eps_u;
        const lu1 = if (u_left <= u_right) u_right / tex_w - eps_u else u_right / tex_w + eps_u;
        const lv0 = if (v_top <= v_bot) v_top / tex_h + eps_v else v_top / tex_h - eps_v;
        const lv1 = if (v_top <= v_bot) v_bot / tex_h - eps_v else v_bot / tex_h + eps_v;

        self.quads[self.count] = .{
            .pts = .{
                self.project(v0),
                self.project(v1),
                self.project(v2),
                self.project(v3),
            },
            .uvs = .{
                .{ lu0, lv0 },
                .{ lu1, lv0 },
                .{ lu1, lv1 },
                .{ lu0, lv1 },
            },
            .shade = shade,
            .depth = center.z + depth_bias,
            .tex = tex,
        };
        self.count += 1;
    }

    fn addBox(self: *QuadCollector, spec: BoxSpec) void {
        const x0 = spec.min.x;
        const y0 = spec.min.y;
        const z0 = spec.min.z;
        const x1 = spec.max.x;
        const y1 = spec.max.y;
        const z1 = spec.max.z;

        // 8 corners transformed into camera space
        const c000 = self.transformPoint(.{ .x = x0, .y = y0, .z = z0 }, spec.xform);
        const c100 = self.transformPoint(.{ .x = x1, .y = y0, .z = z0 }, spec.xform);
        const c010 = self.transformPoint(.{ .x = x0, .y = y1, .z = z0 }, spec.xform);
        const c110 = self.transformPoint(.{ .x = x1, .y = y1, .z = z0 }, spec.xform);
        const c001 = self.transformPoint(.{ .x = x0, .y = y0, .z = z1 }, spec.xform);
        const c101 = self.transformPoint(.{ .x = x1, .y = y0, .z = z1 }, spec.xform);
        const c011 = self.transformPoint(.{ .x = x0, .y = y1, .z = z1 }, spec.xform);
        const c111 = self.transformPoint(.{ .x = x1, .y = y1, .z = z1 }, spec.xform);

        const u = spec.u;
        const v = spec.v;
        const tw = spec.tw;
        const th = spec.th;
        const td = spec.td;

        const front_u0 = if (spec.swap_front_back) u + td + tw + td else u + td;
        const back_u0 = if (spec.swap_front_back) u + td else u + td + tw + td;

        // All 6 faces are wound (TL, TR, BR, BL) when viewed from outside so `e2.cross(e1)`
        // in `pushFace` yields the outward normal while UVs run left-to-right, top-to-bottom.

        if (!spec.mirror_x) {
            // Front (+Z)
            self.pushFace(c011, c111, c101, c001, front_u0, v + td, front_u0 + tw, v + td + th, spec.tex_w, spec.tex_h, spec.tex, spec.double_sided, spec.depth_bias);
            // Back (-Z)
            self.pushFace(c110, c010, c000, c100, back_u0, v + td, back_u0 + tw, v + td + th, spec.tex_w, spec.tex_h, spec.tex, spec.double_sided, spec.depth_bias);
            // Right (-X)
            self.pushFace(c010, c011, c001, c000, u, v + td, u + td, v + td + th, spec.tex_w, spec.tex_h, spec.tex, spec.double_sided, spec.depth_bias);
            // Left (+X)
            self.pushFace(c111, c110, c100, c101, u + td + tw, v + td, u + td + tw + td, v + td + th, spec.tex_w, spec.tex_h, spec.tex, spec.double_sided, spec.depth_bias);
            // Top (+Y)
            self.pushFace(c010, c110, c111, c011, u + td, v, u + td + tw, v + td, spec.tex_w, spec.tex_h, spec.tex, spec.double_sided, spec.depth_bias);
            // Bottom (-Y)
            self.pushFace(c001, c101, c100, c000, u + td + tw, v + td, u + td + tw + tw, v, spec.tex_w, spec.tex_h, spec.tex, spec.double_sided, spec.depth_bias);
        } else {
            // Mirrored horizontally for legacy 64x32 left arm / left leg
            self.pushFace(c011, c111, c101, c001, front_u0 + tw, v + td, front_u0, v + td + th, spec.tex_w, spec.tex_h, spec.tex, spec.double_sided, spec.depth_bias);
            self.pushFace(c110, c010, c000, c100, back_u0 + tw, v + td, back_u0, v + td + th, spec.tex_w, spec.tex_h, spec.tex, spec.double_sided, spec.depth_bias);
            self.pushFace(c010, c011, c001, c000, u + td + tw + td, v + td, u + td + tw, v + td + th, spec.tex_w, spec.tex_h, spec.tex, spec.double_sided, spec.depth_bias);
            self.pushFace(c111, c110, c100, c101, u + td, v + td, u, v + td + th, spec.tex_w, spec.tex_h, spec.tex, spec.double_sided, spec.depth_bias);
            self.pushFace(c010, c110, c111, c011, u + td + tw, v, u + td, v + td, spec.tex_w, spec.tex_h, spec.tex, spec.double_sided, spec.depth_bias);
            self.pushFace(c001, c101, c100, c000, u + td + tw + tw, v + td, u + td + tw, v, spec.tex_w, spec.tex_h, spec.tex, spec.double_sided, spec.depth_bias);
        }
    }
};

fn quadBackToFront(_: void, a: ProjectedQuad, b: ProjectedQuad) bool {
    return a.depth < b.depth;
}

fn wrapAngle(a: f32) f32 {
    const two_pi = 2.0 * std.math.pi;
    var r = @mod(a + std.math.pi, two_pi);
    if (r < 0) r += two_pi;
    return r - std.math.pi;
}

fn stepInteraction(
    wd: *const dvui.WidgetData,
    rect: dvui.Rect.Physical,
    state: *ViewState,
    params: RenderParams,
    now_ns: i128,
) bool {
    var needs_refresh = false;
    const dt: f32 = if (state.last_frame_ns > 0 and now_ns > state.last_frame_ns)
        @min(0.05, @as(f32, @floatFromInt(now_ns - state.last_frame_ns)) / @as(f32, @floatFromInt(std.time.ns_per_s)))
    else
        0.016;
    state.last_frame_ns = now_ns;

    if (params.allow_drag) {
        for (dvui.events()) |*event| {
            if (event.handled) continue;
            if (event.evt != .mouse) continue;
            const me = event.evt.mouse;
            switch (me.action) {
                .press => {
                    if (me.button == .left and rect.contains(me.p) and me.floating_win == dvui.subwindowCurrentId()) {
                        if (state.last_click_ns > 0 and now_ns - state.last_click_ns < 350 * std.time.ns_per_ms) {
                            // Double-click resets view immediately
                            state.yaw = default_yaw;
                            state.pitch = default_pitch;
                            state.last_click_ns = 0;
                            needs_refresh = true;
                        } else {
                            state.last_click_ns = now_ns;
                        }
                        state.dragging = true;
                        state.last_mouse = me.p;
                        event.handle(@src(), wd);
                    }
                },
                .motion => {
                    if (state.dragging) {
                        const dx = me.p.x - state.last_mouse.x;
                        const dy = me.p.y - state.last_mouse.y;
                        state.last_mouse = me.p;
                        state.yaw = wrapAngle(state.yaw + dx * 0.012);
                        state.pitch = std.math.clamp(state.pitch + dy * 0.009, -0.85, 0.85);
                        needs_refresh = true;
                    }
                },
                .release => {
                    if (me.button == .left and state.dragging) {
                        state.dragging = false;
                        needs_refresh = true;
                    }
                },
                else => {},
            }
        }
        if (state.dragging) {
            dvui.cursorSet(.hand);
        }
    } else {
        state.dragging = false;
    }

    // Smooth auto-reset when not dragging
    if (!state.dragging and params.auto_reset) {
        const dyaw = wrapAngle(default_yaw - state.yaw);
        const dpitch = default_pitch - state.pitch;
        if (@abs(dyaw) > 0.004 or @abs(dpitch) > 0.004) {
            const alpha = 1.0 - @exp(-7.0 * dt);
            state.yaw = wrapAngle(state.yaw + dyaw * alpha);
            state.pitch += dpitch * alpha;
            needs_refresh = true;
        } else {
            state.yaw = default_yaw;
            state.pitch = default_pitch;
        }
    }

    if (params.animation != .none) {
        state.anim_time += dt;
        needs_refresh = true;
    }

    // Smooth head-follow-cursor tracking
    var target_head_yaw: f32 = 0.0;
    var target_head_pitch: f32 = 0.0;
    if (params.follow_mouse and !state.dragging) {
        const win = dvui.currentWindow();
        const mouse = win.mouse_pt;
        const win_rect = win.rect_pixels;
        if (win_rect.contains(mouse)) {
            const head_cx = rect.x + rect.w * 0.5;
            const head_cy = rect.y + rect.h * 0.28;
            const dist = @max(140.0, @max(rect.w, rect.h) * 0.95);
            const cam_yaw = std.math.atan2(mouse.x - head_cx, dist);
            const cam_pitch = std.math.atan2(mouse.y - head_cy, dist);

            // Fade tracking smoothly to 0 when the character is rotated facing away
            const abs_body_yaw = @abs(wrapAngle(state.yaw));
            const front_weight = std.math.clamp((1.65 - abs_body_yaw) / 0.55, 0.0, 1.0);
            const rel_yaw = wrapAngle(cam_yaw - state.yaw);
            target_head_yaw = std.math.clamp(rel_yaw, -0.72, 0.72) * front_weight;
            target_head_pitch = std.math.clamp(cam_pitch - state.pitch * 0.45, -0.46, 0.46) * front_weight;
        }
    }
    const dhy = target_head_yaw - state.head_yaw;
    const dhp = target_head_pitch - state.head_pitch;
    if (@abs(dhy) > 0.003 or @abs(dhp) > 0.003) {
        const h_alpha = 1.0 - @exp(-13.0 * dt);
        state.head_yaw += dhy * h_alpha;
        state.head_pitch += dhp * h_alpha;
        needs_refresh = true;
    } else {
        state.head_yaw = target_head_yaw;
        state.head_pitch = target_head_pitch;
    }

    if (needs_refresh) {
        dvui.timer(wd.id.update("skin-3d-tick"), 16_000);
    }
    return needs_refresh;
}

fn submitQuads(arena: std.mem.Allocator, quads: []const ProjectedQuad, skin_gpu: dvui.Texture, cape_gpu: ?dvui.Texture) void {
    var start: usize = 0;
    while (start < quads.len) {
        const run_tex = quads[start].tex;
        var end = start + 1;
        while (end < quads.len and quads[end].tex == run_tex) : (end += 1) {}

        const tex_opt: ?dvui.Texture = switch (run_tex) {
            .skin => skin_gpu,
            .cape => cape_gpu,
        };
        if (tex_opt) |tex| {
            const qcount = end - start;
            var builder = dvui.Triangles.Builder.init(arena, qcount * 4, qcount * 6) catch return;
            for (quads[start..end], 0..) |q, qi| {
                const base: dvui.Vertex.Index = @intCast(qi * 4);
                const c: dvui.Color.PMA = .{ .r = q.shade, .g = q.shade, .b = q.shade, .a = 255 };
                for (0..4) |k| {
                    builder.appendVertex(.{ .pos = q.pts[k], .col = c, .uv = q.uvs[k] });
                }
                // CCW winding in Y-down screen coordinates: (0, 3, 2) and (0, 2, 1)
                builder.appendTriangles(&.{ base, base + 3, base + 2, base, base + 2, base + 1 });
            }
            dvui.renderTriangles(builder.build(), tex) catch {};
        }
        start = end;
    }
}

pub fn draw(wd: *const dvui.WidgetData, rs: dvui.RectScale, state: *ViewState, params: RenderParams) void {
    const phys = rs.r;
    if (phys.w < 16 or phys.h < 16) return;

    const now_ns = dvui.frameTimeNS();
    _ = stepInteraction(wd, phys, state, params, now_ns);

    const skin_gpu = params.skin.gpuTexture() orelse return;
    const cape_gpu: ?dvui.Texture = if (params.cape) |c| c.gpuTexture() else null;

    // Supersampled offscreen rendering (4x -> 2x -> 1x = 16x SSAA, capped at 2048px)
    // eliminates both polygon silhouette aliasing and tilted pixel-art texel shimmer while
    // keeping skin texel interiors crisp (.nearest). Targets are reused across frames and
    // only recreated when dimensions change.
    const raw_w = @ceil(phys.w * 4.0);
    const raw_h = @ceil(phys.h * 4.0);
    const clamp_ratio: f32 = if (@max(raw_w, raw_h) > 2048.0) 2048.0 / @max(raw_w, raw_h) else 1.0;
    const rt_w_raw: u32 = @max(64, @as(u32, @intFromFloat(@round(raw_w * clamp_ratio))));
    const rt_h_raw: u32 = @max(64, @as(u32, @intFromFloat(@round(raw_h * clamp_ratio))));
    // Align to multiples of 4 so 4x -> 2x -> 1x bilinear taps land on exact 2x2 texel centers.
    const rt_w: u32 = @min(2048, ((rt_w_raw + 3) / 4) * 4);
    const rt_h: u32 = @min(2048, ((rt_h_raw + 3) / 4) * 4);
    const two_stage = @as(f32, @floatFromInt(rt_w)) >= phys.w * 2.5 and @as(f32, @floatFromInt(rt_h)) >= phys.h * 2.5 and rt_w >= 64 and rt_h >= 64;

    if (state.rt_main) |t| {
        if (t.width != rt_w or t.height != rt_h) {
            t.destroyLater();
            state.rt_main = null;
            state.cache_valid = false;
        }
    }
    if (state.rt_main == null) {
        state.rt_main = dvui.Texture.Target.create(.{
            .width = rt_w,
            .height = rt_h,
            .interpolation = .linear,
        }) catch null;
        state.cache_valid = false;
    }

    if (two_stage and state.rt_main != null) {
        const mid_w = @max(32, rt_w / 2);
        const mid_h = @max(32, rt_h / 2);
        if (state.rt_mid) |t| {
            if (t.width != mid_w or t.height != mid_h) {
                t.destroyLater();
                state.rt_mid = null;
                state.cache_valid = false;
            }
        }
        if (state.rt_mid == null) {
            state.rt_mid = dvui.Texture.Target.create(.{
                .width = mid_w,
                .height = mid_h,
                .interpolation = .linear,
            }) catch null;
            state.cache_valid = false;
        }
    } else if (state.rt_mid) |t| {
        t.destroyLater();
        state.rt_mid = null;
        state.cache_valid = false;
    }

    const use_mid = two_stage and state.rt_mid != null;
    const cache_key: RenderCacheKey = .{
        .skin_key = params.skin.cache_key,
        .cape_key = if (params.cape) |c| c.cache_key else 0,
        .model = params.model,
        .animation = params.animation,
        .legacy_64x32 = params.skin.legacy_64x32,
        .legacy_opaque_hat = params.skin.legacy_opaque_hat,
        .yaw_bits = @bitCast(state.yaw),
        .pitch_bits = @bitCast(state.pitch),
        .head_yaw_bits = @bitCast(state.head_yaw),
        .head_pitch_bits = @bitCast(state.head_pitch),
        .anim_time_bits = @bitCast(state.anim_time),
        .rt_w = rt_w,
        .rt_h = rt_h,
        .two_stage = use_mid,
    };

    // Static-frame fast path: reuse the previously rendered offscreen target verbatim.
    if (state.rt_main) |main_target| {
        if (state.cache_valid and state.last_cache_key.eql(cache_key)) {
            const cached_target = if (use_mid) state.rt_mid.? else main_target;
            if (dvui.Texture.fromTargetTemp(cached_target)) |final_tex| {
                const blit_clip = dvui.clip(phys);
                defer dvui.clipSet(blit_clip);
                dvui.renderTexture(final_tex, .{ .r = phys }, .{}) catch {};
                return;
            } else |_| {
                state.cache_valid = false;
            }
        }
    }

    const offscreen_target = state.rt_main;
    const draw_w: f32 = if (offscreen_target != null) @floatFromInt(rt_w) else phys.w;
    const draw_h: f32 = if (offscreen_target != null) @floatFromInt(rt_h) else phys.h;
    const draw_ox: f32 = if (offscreen_target != null) 0.0 else phys.x;
    const draw_oy: f32 = if (offscreen_target != null) 0.0 else phys.y;

    // Fit 34px-tall player comfortably inside the tile with ~10% breathing margin
    const fit_scale = @min(draw_w / 24.0, draw_h / 36.5);
    var col: QuadCollector = .{
        .yaw = state.yaw,
        .pitch = state.pitch,
        .cx = draw_ox + draw_w * 0.5,
        .cy = draw_oy + draw_h * 0.52,
        .scale = fit_scale,
        .cam_dist = 92.0,
    };

    const t = state.anim_time;
    var bob_y: f32 = 0.0;
    var head_yaw: f32 = 0.0;
    var head_pitch: f32 = 0.0;
    var r_arm_x: f32 = 0.0;
    var r_arm_z: f32 = 0.0;
    var l_arm_x: f32 = 0.0;
    var l_arm_z: f32 = 0.0;
    var r_leg_x: f32 = 0.0;
    var l_leg_x: f32 = 0.0;
    var cape_x: f32 = -0.14;

    switch (params.animation) {
        .none => {},
        .idle => {
            bob_y = @sin(t * 2.0) * 0.25;
            r_arm_z = -0.05 - @sin(t * 1.8) * 0.04;
            l_arm_z = 0.05 + @sin(t * 1.8) * 0.04;
            r_arm_x = @sin(t * 1.4) * 0.05;
            l_arm_x = -@sin(t * 1.4) * 0.05;
            head_yaw = @sin(t * 0.9) * 0.12;
            cape_x = -0.14 - @sin(t * 2.0) * 0.04;
        },
        .walk => {
            const swing = @sin(t * 4.8);
            bob_y = @abs(@cos(t * 4.8)) * 0.55;
            r_arm_x = swing * 0.65;
            l_arm_x = -swing * 0.65;
            r_leg_x = -swing * 0.65;
            l_leg_x = swing * 0.65;
            r_arm_z = -0.04;
            l_arm_z = 0.04;
            cape_x = -0.34 - @abs(swing) * 0.18;
        },
        .wave => {
            bob_y = @sin(t * 2.2) * 0.2;
            head_yaw = 0.14 + @sin(t * 2.0) * 0.06;
            head_pitch = -0.05;
            // Raise right arm (viewer's left) and wave side-to-side
            r_arm_x = 0.15;
            r_arm_z = -2.65 + @sin(t * 7.5) * 0.28;
            l_arm_z = 0.06 + @sin(t * 2.0) * 0.03;
            cape_x = -0.15 - @sin(t * 2.2) * 0.04;
        },
    }

    const skin_h: f32 = if (params.skin.legacy_64x32) 32.0 else 64.0;
    const arm_w: f32 = if (params.model == .slim) 3.0 else 4.0;
    const arm_half: f32 = arm_w * 0.5;
    const r_arm_cx: f32 = -(4.0 + arm_half);
    const l_arm_cx: f32 = 4.0 + arm_half;

    const head_total_yaw = if (params.follow_mouse)
        std.math.clamp(state.head_yaw + head_yaw * 0.25, -0.82, 0.82)
    else
        head_yaw;
    const head_total_pitch = if (params.follow_mouse)
        std.math.clamp(state.head_pitch + head_pitch, -0.52, 0.52)
    else
        head_pitch;

    const head_xf: PartXform = .{ .pivot = .{ .x = 0, .y = 8, .z = 0 }, .rot_x = head_total_pitch, .rot_y = head_total_yaw, .offset_y = bob_y };
    const body_xf: PartXform = .{ .pivot = .{ .x = 0, .y = 2, .z = 0 }, .offset_y = bob_y };
    const r_arm_xf: PartXform = .{ .pivot = .{ .x = r_arm_cx, .y = 6, .z = 0 }, .rot_x = r_arm_x, .rot_z = r_arm_z, .offset_y = bob_y };
    const l_arm_xf: PartXform = .{ .pivot = .{ .x = l_arm_cx, .y = 6, .z = 0 }, .rot_x = l_arm_x, .rot_z = l_arm_z, .offset_y = bob_y };
    const r_leg_xf: PartXform = .{ .pivot = .{ .x = -2, .y = -4, .z = 0 }, .rot_x = r_leg_x, .offset_y = bob_y };
    const l_leg_xf: PartXform = .{ .pivot = .{ .x = 2, .y = -4, .z = 0 }, .rot_x = l_leg_x, .offset_y = bob_y };

    // Base 6 body parts
    col.addBox(.{ .min = .{ .x = -4, .y = 0, .z = -4 }, .max = .{ .x = 4, .y = 8, .z = 4 }, .u = 0, .v = 0, .tw = 8, .th = 8, .td = 8, .tex_w = 64, .tex_h = skin_h, .tex = .skin, .xform = head_xf });
    col.addBox(.{ .min = .{ .x = -4, .y = -6, .z = -2 }, .max = .{ .x = 4, .y = 6, .z = 2 }, .u = 16, .v = 16, .tw = 8, .th = 12, .td = 4, .tex_w = 64, .tex_h = skin_h, .tex = .skin, .xform = body_xf });
    col.addBox(.{ .min = .{ .x = -arm_half, .y = -10, .z = -2 }, .max = .{ .x = arm_half, .y = 2, .z = 2 }, .u = 40, .v = 16, .tw = arm_w, .th = 12, .td = 4, .tex_w = 64, .tex_h = skin_h, .tex = .skin, .xform = r_arm_xf });
    col.addBox(.{ .min = .{ .x = -2, .y = -12, .z = -2 }, .max = .{ .x = 2, .y = 0, .z = 2 }, .u = 0, .v = 16, .tw = 4, .th = 12, .td = 4, .tex_w = 64, .tex_h = skin_h, .tex = .skin, .xform = r_leg_xf });

    if (params.skin.legacy_64x32) {
        col.addBox(.{ .min = .{ .x = -arm_half, .y = -10, .z = -2 }, .max = .{ .x = arm_half, .y = 2, .z = 2 }, .u = 40, .v = 16, .tw = arm_w, .th = 12, .td = 4, .tex_w = 64, .tex_h = skin_h, .tex = .skin, .mirror_x = true, .xform = l_arm_xf });
        col.addBox(.{ .min = .{ .x = -2, .y = -12, .z = -2 }, .max = .{ .x = 2, .y = 0, .z = 2 }, .u = 0, .v = 16, .tw = 4, .th = 12, .td = 4, .tex_w = 64, .tex_h = skin_h, .tex = .skin, .mirror_x = true, .xform = l_leg_xf });
    } else {
        col.addBox(.{ .min = .{ .x = -arm_half, .y = -10, .z = -2 }, .max = .{ .x = arm_half, .y = 2, .z = 2 }, .u = 32, .v = 48, .tw = arm_w, .th = 12, .td = 4, .tex_w = 64, .tex_h = skin_h, .tex = .skin, .xform = l_arm_xf });
        col.addBox(.{ .min = .{ .x = -2, .y = -12, .z = -2 }, .max = .{ .x = 2, .y = 0, .z = 2 }, .u = 16, .v = 48, .tw = 4, .th = 12, .td = 4, .tex_w = 64, .tex_h = skin_h, .tex = .skin, .xform = l_leg_xf });
    }

    // Outer overlay layers (with slight inflation + depth_bias to prevent sorting artifacts)
    if (!params.skin.legacy_opaque_hat) {
        const hp: f32 = 0.5;
        col.addBox(.{ .min = .{ .x = -4 - hp, .y = -hp, .z = -4 - hp }, .max = .{ .x = 4 + hp, .y = 8 + hp, .z = 4 + hp }, .u = 32, .v = 0, .tw = 8, .th = 8, .td = 8, .tex_w = 64, .tex_h = skin_h, .tex = .skin, .depth_bias = 0.25, .xform = head_xf });
    }
    if (!params.skin.legacy_64x32) {
        const op: f32 = 0.25;
        col.addBox(.{ .min = .{ .x = -4 - op, .y = -6 - op, .z = -2 - op }, .max = .{ .x = 4 + op, .y = 6 + op, .z = 2 + op }, .u = 16, .v = 32, .tw = 8, .th = 12, .td = 4, .tex_w = 64, .tex_h = skin_h, .tex = .skin, .depth_bias = 0.2, .xform = body_xf });
        col.addBox(.{ .min = .{ .x = -arm_half - op, .y = -10 - op, .z = -2 - op }, .max = .{ .x = arm_half + op, .y = 2 + op, .z = 2 + op }, .u = 40, .v = 32, .tw = arm_w, .th = 12, .td = 4, .tex_w = 64, .tex_h = skin_h, .tex = .skin, .depth_bias = 0.2, .xform = r_arm_xf });
        col.addBox(.{ .min = .{ .x = -arm_half - op, .y = -10 - op, .z = -2 - op }, .max = .{ .x = arm_half + op, .y = 2 + op, .z = 2 + op }, .u = 48, .v = 48, .tw = arm_w, .th = 12, .td = 4, .tex_w = 64, .tex_h = skin_h, .tex = .skin, .depth_bias = 0.2, .xform = l_arm_xf });
        col.addBox(.{ .min = .{ .x = -2 - op, .y = -12 - op, .z = -2 - op }, .max = .{ .x = 2 + op, .y = op, .z = 2 + op }, .u = 0, .v = 32, .tw = 4, .th = 12, .td = 4, .tex_w = 64, .tex_h = skin_h, .tex = .skin, .depth_bias = 0.2, .xform = r_leg_xf });
        col.addBox(.{ .min = .{ .x = -2 - op, .y = -12 - op, .z = -2 - op }, .max = .{ .x = 2 + op, .y = op, .z = 2 + op }, .u = 0, .v = 48, .tw = 4, .th = 12, .td = 4, .tex_w = 64, .tex_h = skin_h, .tex = .skin, .depth_bias = 0.2, .xform = l_leg_xf });
    }

    // Optional Cape (10x16x1 hung from upper back)
    if (cape_gpu != null) {
        const cape_xf: PartXform = .{ .pivot = .{ .x = 0, .y = 8, .z = -2.2 }, .rot_x = cape_x, .offset_y = bob_y };
        col.addBox(.{
            .min = .{ .x = -5, .y = -16, .z = -1 },
            .max = .{ .x = 5, .y = 0, .z = 0 },
            .u = 0,
            .v = 0,
            .tw = 10,
            .th = 16,
            .td = 1,
            .tex_w = 64,
            .tex_h = 32,
            .tex = .cape,
            .swap_front_back = true,
            .xform = cape_xf,
        });
    }

    if (col.count == 0) return;
    const quads = col.quads[0..col.count];
    std.mem.sort(ProjectedQuad, quads, {}, quadBackToFront);

    const arena = dvui.currentWindow().arena();
    if (offscreen_target) |main_target| {
        const prev_rendering = dvui.renderingSet(true);
        main_target.clear();
        const prev_target = dvui.renderTarget(.{ .texture = main_target, .offset = .{} });
        const prev_clip = dvui.clipGet();
        dvui.clipSet(.{ .w = @floatFromInt(rt_w), .h = @floatFromInt(rt_h) });

        submitQuads(arena, quads, skin_gpu, cape_gpu);

        var display_target = main_target;
        var used_mid = false;
        // Optional intermediate 2x downsample pass for 4x->2x->1x (16x SSAA)
        if (use_mid) {
            if (state.rt_mid) |mid_target| {
                if (dvui.Texture.fromTargetTemp(main_target)) |main_tex| {
                    mid_target.clear();
                    _ = dvui.renderTarget(.{ .texture = mid_target, .offset = .{} });
                    dvui.clipSet(.{ .w = @floatFromInt(mid_target.width), .h = @floatFromInt(mid_target.height) });
                    dvui.renderTexture(main_tex, .{ .r = .{
                        .w = @floatFromInt(mid_target.width),
                        .h = @floatFromInt(mid_target.height),
                    } }, .{}) catch {};
                    display_target = mid_target;
                    used_mid = true;
                } else |_| {}
            }
        }

        dvui.clipSet(prev_clip);
        _ = dvui.renderTarget(prev_target);
        _ = dvui.renderingSet(prev_rendering);

        if (dvui.Texture.fromTargetTemp(display_target)) |final_tex| {
            var stored_key = cache_key;
            stored_key.two_stage = used_mid;
            state.cache_valid = true;
            state.last_cache_key = stored_key;
            const blit_clip = dvui.clip(phys);
            defer dvui.clipSet(blit_clip);
            dvui.renderTexture(final_tex, .{ .r = phys }, .{}) catch {};
        } else |_| {
            state.cache_valid = false;
        }
        return;
    }

    const prev_clip = dvui.clip(phys);
    defer dvui.clipSet(prev_clip);
    submitQuads(arena, quads, skin_gpu, cape_gpu);
}
