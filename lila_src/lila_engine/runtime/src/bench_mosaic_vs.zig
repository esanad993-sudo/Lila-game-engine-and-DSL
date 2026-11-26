//! ============================================================================
//! bench_mosaic_vs.zig — v71.1: MOSAIC vs THE FIELD, measured (not claimed).
//! ============================================================================
//!
//! THE QUESTION (verbatim brief): how does the closed-form layer compare to
//! the other graphics method families, COMPUTE AND MEMORY WISE? This bench
//! answers it the only way this project accepts: every family is
//! IMPLEMENTED HERE, on the SAME scenes, in the SAME sandbox, writing the
//! SAME q.Hit output contract, and timed with the same best-of-N harness.
//!
//! v71.1 VALIDITY FIXES (three measurement bugs that made the first run
//! misreport the FAMILIES, plus two ENGINE bugs the fixed bench then
//! caught — the discipline working as designed):
//!   - MESH depth is now HARMONIC (z = area2 / sum w_i/z_i), not screen-
//!     linear: linear z is wrong by meters on depth-spanning tris, which
//!     corrupted the min-t pick (back faces won; the mean normal error
//!     read 27.7 deg) and the |dt| column alike.
//!   - MESH caps now use DEDICATED crease rim verts (flat +-z normals) —
//!     the duplication every real pipeline does (+1248 verts on hero,
//!     honestly counted in the memory line). Sharing side-rim verts
//!     under-represented the family (cap pixels shaded toward the radial
//!     normal). Mean normal error after both fixes: 0.93 deg (hero).
//!   - SPLAT footprints now use the EXACT tangent-cone pixel bound (the
//!     same math as q.binPrim) instead of a 1.25x-margin heuristic bbox
//!     that missed rim pixels — the old "kernel-order maxdiff 1.48" was
//!     a COVERAGE artifact (whole kernel values), not rounding.
//!   - ENGINE BUG #1 (v70): binPrim's 0.1% slack multiplied the LOWER
//!     bounds by 1.001 too — shrinking the interval instead of growing
//!     it. One firing pixel in 230,400 lost a 9.7e-7 glow term (a razor
//!     sphere whose image edge sat 1.2e-6 inside the true tangent).
//!   - ENGINE BUG #2 (v71 first repair): dividing the lower bounds by
//!     1.001 is only outward for POSITIVE bounds — one firing pixel in
//!     2.07 M (dense@1080p) lost a 9.5e-7 term on the NEGATIVE side.
//!     The shipped form is sign-independent: lo - |lo|*eps - abs,
//!     hi + |hi|*eps + abs. Both razors are pinned forever by test G10,
//!     which constructs tile-boundary image edges analytically (f64
//!     conic-extreme oracle) on BOTH signs.
//! After the fixes, every arm's glow channels are byte-identical to
//! MOSAIC's, and the SPLAT arm (splat-major, id-order adds) is byte-
//! identical to the ray-major walk — additive emission needs no sort.
//!
//! THE ARMS:
//!   MOSAIC     the shipped module: closed-form quadric solves, tile-binned,
//!             8-lane SIMD. The reference (its t is exact — G1-pinned).
//!   SDF-N     sphere tracing over the WHOLE scene field per step (the
//!             Shadertoy way). Content caveat, honestly: the march family
//!             needs an authored SDF per shape; standard forms exist for
//!             ellipsoid/cylinder/cone/box (iq's, conservative where
//!             approximate) — paraboloid/hyperboloid/disc have no cheap
//!             conservative SDF, so those prims DROP OUT of its scene.
//!             That is the family's real constraint, not a strawman.
//!   SDF-B     sphere tracing over MOSAIC's own tile bins (the optimized
//!             march: per step only the tile's list is evaluated).
//!   DDA-64/128 occupancy/indicator FIELD: the solids voxelized into a
//!             u16-prim-id grid (nearest-center rule, sphere-conservative
//!             marking), Amanatides-Woo ray walk, exact closed-form refine
//!             of the stored prim per occupied voxel. The field family's
//!             memory bill is the story (512 KB / 4 MB vs 128 KB) — and
//!             its id-accuracy under overlap is (one id per voxel: 35% of
//!             dense hit pixels refine the WRONG prim).
//!   MESH      the same scene tessellated (ellipsoid 24x12 lat-long,
//!             cylinders/cones 24-seg, quadrics 8-ring, boxes 12 tris,
//!             analytic vertex normals, crease-duplicated cap rims),
//!             tile-binned, 8-lane edge-function rasterizer, backface-
//!             culled via winding normalization, HARMONIC depth,
//!             perspective-correct normals, min-t z-buffer.
//!   SPLAT     the glow half alone: splat-major footprint accumulation
//!             (same kernel, same values, exact-cone footprints) vs
//!             MOSAIC's ray-major walk, plus the radix-sort tax the
//!             sorted-splat pipeline pays per frame.
//!
//! QUALITY: every arm fills the same q.Hit buffer; a comparator scores it
//! against MOSAIC's exact outputs (dt mean/max where ids agree, id/miss
//! mismatch counts, normal angle error, per-kind breakdown for MESH). A
//! method that is fast and wrong shows up here. Any glow-channel diff
//! prints a pixel-level autopsy (the bins-vs-all-walk missing-term hunt
//! that caught both engine razors).
//!
//! MEMORY: each arm reports an exact byte ledger (static + per-frame
//! transient), computed from the real structure sizes and the measured
//! content (bins marks, set voxels, verts/tris).
//!
//! Build: zig build-exe src/bench_mosaic_vs.zig -O ReleaseFast -lc
//! Run:   ./bench_mosaic_vs        (~4-6 minutes; the naive march is slow —
//!                                that is the finding, not a bug)
//! (v70.1a: arm fixes — normalized march steps, subset id remap, per-lane
//!  raster merges, double-sided winding normalization)

const std = @import("std");
const q = @import("mosaic.zig");

// ---------------------------------------------------------------------------
// rng — identical to bench_mosaic_analytic (same seeds => same scenes, byte-identical
// content across arms)
// ---------------------------------------------------------------------------

var prng: u32 = 0x12345678;
fn rnd() f32 {
    prng ^= prng << 13;
    prng ^= prng >> 17;
    prng ^= prng << 5;
    return @as(f32, @floatFromInt(prng & 0xFFFF)) / 65536.0;
}
fn resetRng(seed: u32) void {
    prng = seed;
}

// ---------------------------------------------------------------------------
// the scenes — VERBATIM from bench_mosaic_analytic.zig (same construction, same
// order, same seeds): every arm renders literally the same world.
// ---------------------------------------------------------------------------

const MAXP = q.MOSAIC_MAX_PRIMS;

const Scene = struct {
    specs: [MAXP]q.PrimSpec = undefined,
    n: usize = 0,
    hot: [MAXP]q.HotRow = undefined,
    cold: [MAXP]q.ColdRow = undefined,
    prep: [MAXP]q.Prep = undefined,

    fn table(self: *Scene) q.PrimTable {
        return .{ .hot = self.hot[0..self.n], .cold = self.cold[0..self.n] };
    }
    fn build(self: *Scene) void {
        q.buildTable(self.specs[0..self.n], self.hot[0..self.n], self.cold[0..self.n]) catch @panic("vs: bad spec");
        q.prepFrame(&self.table(), .{ 0, 0, 0 }, self.prep[0..self.n]);
    }
};

fn heroScene() Scene {
    var sc = Scene{};
    var i: usize = 0;
    var k: u32 = 0;
    while (k < 12) : (k += 1) {
        const side: f32 = if (k % 2 == 0) -1 else 1;
        sc.specs[i] = .{
            .cx = side * (2.0 + 0.35 * @as(f32, @floatFromInt(k / 2))),
            .cy = -1.2 + 0.35 * @as(f32, @floatFromInt(k % 3)),
            .cz = 4.0 + 1.6 * @as(f32, @floatFromInt(k)),
            .kind = .cylinder,
            .a = 0.28,
            .b = 0.28,
            .z0 = -1.4,
            .z1 = 1.4,
            .token = 1,
            .rgba = 0x7FA8C8FF,
        };
        i += 1;
    }
    k = 0;
    while (k < 10) : (k += 1) {
        sc.specs[i] = .{
            .cx = (rnd() - 0.5) * 6.0,
            .cy = (rnd() - 0.5) * 3.0,
            .cz = 10.0 + rnd() * 25.0,
            .kind = .ellipsoid,
            .a = 0.4 + rnd() * 0.8,
            .b = 0.4 + rnd() * 0.8,
            .c = 0.4 + rnd() * 0.8,
            .token = 2,
            .rgba = 0xC8A87FFF,
        };
        i += 1;
    }
    k = 0;
    while (k < 8) : (k += 1) {
        sc.specs[i] = .{
            .cx = (rnd() - 0.5) * 5.0,
            .cy = (rnd() - 0.5) * 2.5,
            .cz = 6.0 + rnd() * 20.0,
            .kind = .cone,
            .a = 0.5 + rnd() * 0.4,
            .b = 0.5 + rnd() * 0.4,
            .r1 = 0.1,
            .z0 = 0,
            .z1 = 1.0 + rnd(),
            .token = 3,
            .rgba = 0xC87F7FFF,
        };
        i += 1;
    }
    k = 0;
    while (k < 6) : (k += 1) {
        sc.specs[i] = .{
            .cx = (rnd() - 0.5) * 5.0,
            .cy = (rnd() - 0.5) * 2.5,
            .cz = 5.0 + rnd() * 18.0,
            .kind = .box,
            .a = 0.3 + rnd() * 0.4,
            .b = 0.3 + rnd() * 0.4,
            .c = 0.3 + rnd() * 0.4,
            .qx = 0,
            .qy = 0,
            .qz = rnd() * 0.7,
            .qw = 0.7,
            .token = 4,
            .rgba = 0x8FC87FFF,
        };
        i += 1;
    }
    k = 0;
    while (k < 4) : (k += 1) {
        sc.specs[i] = .{
            .cx = (rnd() - 0.5) * 4.0,
            .cy = (rnd() - 0.5) * 2.0,
            .cz = 8.0 + rnd() * 15.0,
            .kind = .paraboloid,
            .a = 0.6 + rnd() * 0.5,
            .b = 0.6 + rnd() * 0.5,
            .z0 = 0,
            .z1 = 0.8 + rnd() * 0.6,
            .qx = 1,
            .qy = 0,
            .qz = 0,
            .qw = 0,
            .token = 5,
            .rgba = 0x7FC8C8FF,
        };
        i += 1;
        sc.specs[i] = .{
            .cx = (rnd() - 0.5) * 4.0,
            .cy = (rnd() - 0.5) * 2.0,
            .cz = 8.0 + rnd() * 15.0,
            .kind = .hyperboloid,
            .a = 0.35,
            .b = 0.35,
            .c = 0.9,
            .z0 = -1.2,
            .z1 = 1.2,
            .qx = 0,
            .qy = 0.7071,
            .qz = 0,
            .qw = 0.7071,
            .token = 6,
            .rgba = 0xA8A8C8FF,
        };
        i += 1;
    }
    sc.specs[i] = .{ .cx = 0, .cy = 1.6, .cz = 6.0, .kind = .disc, .a = 0.8, .b = 0.5, .z0 = 0, .token = 7, .rgba = 0xFFE08FFF };
    i += 1;
    sc.specs[i] = .{ .cx = -2.2, .cy = -1.4, .cz = 9.0, .kind = .disc, .a = 0.5, .b = 0.5, .z0 = 0, .qx = 0, .qy = 0.5, .qz = 0, .qw = 0.866, .token = 7, .rgba = 0x8FFFcaff };
    i += 1;
    sc.specs[i] = .{ .cx = 0, .cy = 0, .cz = 7.0, .kind = .glow, .a = 1.2, .c = 2.4, .rgba = 0x5070E0B0 };
    i += 1;
    sc.specs[i] = .{ .cx = 1.8, .cy = 1.0, .cz = 12.0, .kind = .glow, .a = 0.9, .c = 1.8, .rgba = 0xE07050A0 };
    i += 1;
    sc.n = i;
    sc.build();
    return sc;
}

fn denseScene() Scene {
    var sc = Scene{};
    var i: usize = 0;
    while (i < MAXP) : (i += 1) {
        const kk: u8 = @intFromFloat(rnd() * 8.0);
        const kind: q.Kind = @enumFromInt(kk % 8);
        sc.specs[i] = .{
            .cx = (rnd() - 0.5) * 12.0,
            .cy = (rnd() - 0.5) * 6.0,
            .cz = 2.0 + rnd() * 28.0,
            .kind = kind,
            .a = 0.15 + rnd() * 0.7,
            .b = 0.15 + rnd() * 0.7,
            .c = if (kind == .glow) 0.5 + rnd() * 1.2 else 0.3 + rnd() * 1.0,
            .r1 = 0.1 + rnd() * 0.5,
            .z0 = -1.0,
            .z1 = 0.2 + rnd() * 1.6,
            .qx = rnd() - 0.5,
            .qy = rnd() - 0.5,
            .qz = rnd() - 0.5,
            .qw = 0.3 + rnd() * 0.7,
            .token = @intCast(i % 8),
            .rgba = 0xFFFFFFFF,
        };
    }
    sc.n = MAXP;
    sc.build();
    return sc;
}

// ---------------------------------------------------------------------------
// small math
// ---------------------------------------------------------------------------

const V3 = [3]f32;
fn vadd(a: V3, b: V3) V3 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}
fn vsub(a: V3, b: V3) V3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}
fn vmul(a: V3, s: f32) V3 {
    return .{ a[0] * s, a[1] * s, a[2] * s };
}
fn vdot(a: V3, b: V3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
fn vlen(a: V3) f32 {
    return @sqrt(vdot(a, a));
}
fn vnorm(a: V3) V3 {
    const l = vlen(a);
    if (l == 0) return .{ 0, 0, 0 };
    return vmul(a, 1.0 / l);
}

/// quaternion -> rotation matrix (local -> world), same normalization as
/// buildTable (divide by length).
const Mat3 = [9]f32; // row-major
fn quatMat(s: q.PrimSpec) Mat3 {
    const l = @sqrt(s.qx * s.qx + s.qy * s.qy + s.qz * s.qz + s.qw * s.qw);
    const x = s.qx / l;
    const y = s.qy / l;
    const z = s.qz / l;
    const w = s.qw / l;
    return .{
        1 - 2 * (y * y + z * z), 2 * (x * y - w * z),     2 * (x * z + w * y),
        2 * (x * y + w * z),     1 - 2 * (x * x + z * z), 2 * (y * z - w * x),
        2 * (x * z - w * y),     2 * (y * z + w * x),     1 - 2 * (x * x + y * y),
    };
}
/// m * v
fn mvec(m: Mat3, v: V3) V3 {
    return .{
        m[0] * v[0] + m[1] * v[1] + m[2] * v[2],
        m[3] * v[0] + m[4] * v[1] + m[5] * v[2],
        m[6] * v[0] + m[7] * v[1] + m[8] * v[2],
    };
}
/// m^T * v (world -> local)
fn mtvec(m: Mat3, v: V3) V3 {
    return .{
        m[0] * v[0] + m[3] * v[1] + m[6] * v[2],
        m[1] * v[0] + m[4] * v[1] + m[7] * v[2],
        m[2] * v[0] + m[5] * v[1] + m[8] * v[2],
    };
}

// ---------------------------------------------------------------------------
// timing (best of N, same as bench_mosaic_analytic)
// ---------------------------------------------------------------------------

fn nowNs() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn timeBestNs(comptime f: anytype, args: anytype, runs: u32) u64 {
    var best: u64 = std.math.maxInt(u64);
    var r: u32 = 0;
    while (r < runs) : (r += 1) {
        const t0 = nowNs();
        const RT = @typeInfo(@TypeOf(f)).@"fn".return_type.?;
        if (@typeInfo(RT) == .error_union) {
            _ = @call(.auto, f, args) catch {};
        } else {
            _ = @call(.auto, f, args);
        }
        const el = nowNs() - t0;
        if (el < best) best = el;
    }
    return best;
}

fn msf(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

// ---------------------------------------------------------------------------
// ray generation — EXACTLY renderTile's formula (pixel centers)
// ---------------------------------------------------------------------------

const RayGen = struct {
    cam: *const q.Camera,
    du: f32,
    dv: f32,

    fn init(cam: *const q.Camera) RayGen {
        return .{
            .cam = cam,
            .du = 2.0 * cam.ut / @as(f32, @floatFromInt(cam.w)),
            .dv = 2.0 * cam.vt / @as(f32, @floatFromInt(cam.h)),
        };
    }
    fn dirAt(self: *const RayGen, x: u32, y: u32) V3 {
        const u = -self.cam.ut + self.du * (@as(f32, @floatFromInt(x)) + 0.5);
        const v = self.cam.vt - self.dv * (@as(f32, @floatFromInt(y)) + 0.5);
        return .{ u, v, 1.0 };
    }
};

// ---------------------------------------------------------------------------
// the shared glow kernel — the SCALAR tree from renderTile, verbatim, so
// every arm's glow channels are byte-identical to MOSAIC's by construction
// (id order, same ops). Used by SDF/DDA/MESH arms (their scenes keep the
// same prim ids); MOSAIC accumulates in its own loop.
// ---------------------------------------------------------------------------

fn glowKernelAt(
    sc: *const Scene,
    id: u32,
    d: V3,
    inv_d2: f32,
    acc: *[4]f32,
) void {
    const p = &sc.prep[id];
    const cl = &sc.cold[id];
    const tca = p.ocx * d[0] + p.ocy * d[1] + p.ocz * d[2];
    const dmin2 = p.oc2 - tca * tca * inv_d2;
    var tt = tca * inv_d2;
    var dd = dmin2;
    if (tt < q.MOSAIC_S_NEAR) {
        tt = q.MOSAIC_S_NEAR;
        const rx = p.ocx - tt * d[0];
        const ry = p.ocy - tt * d[1];
        const rz = p.ocz - tt * d[2];
        dd = rx * rx + ry * ry + rz * rz;
    } else if (tt > q.MOSAIC_S_FAR) {
        tt = q.MOSAIC_S_FAR;
        const rx = p.ocx - tt * d[0];
        const ry = p.ocy - tt * d[1];
        const rz = p.ocz - tt * d[2];
        dd = rx * rx + ry * ry + rz * rz;
    }
    var a = 1.0 - dd * cl.k1;
    if (a < 0.0) a = 0.0;
    a = a * a;
    if (a > 0.0) {
        const r = @as(f32, @floatFromInt((cl.rgba >> 24) & 0xFF)) * (1.0 / 255.0);
        const g = @as(f32, @floatFromInt((cl.rgba >> 16) & 0xFF)) * (1.0 / 255.0);
        const b = @as(f32, @floatFromInt((cl.rgba >> 8) & 0xFF)) * (1.0 / 255.0);
        const al = @as(f32, @floatFromInt(cl.rgba & 0xFF)) * (1.0 / 255.0);
        acc[0] += a * r;
        acc[1] += a * g;
        acc[2] += a * b;
        acc[3] += a * al;
    }
}

/// glow for one pixel over ALL glow prims in id order (unbinned). For any
/// glow whose kernel covers this pixel, its bounding sphere cone covers the
/// pixel's tile (binning is conservative), so the binned MOSAIC sum and this
/// sum see the same contributors in the same order — byte-identical.
fn glowAllAt(sc: *const Scene, d: V3, inv_d2: f32, acc: *[4]f32) void {
    var id: u32 = 0;
    while (id < sc.n) : (id += 1) {
        if (sc.cold[id].kind != .glow) continue;
        glowKernelAt(sc, id, d, inv_d2, acc);
    }
}

// ---------------------------------------------------------------------------
// ARM: MOSAIC (the shipped module — the reference)
// ---------------------------------------------------------------------------

const MosaicFrame = struct {
    counts: []u16,
    offsets: []u32,
    flat: []u16,
};

fn mosaicAllocFrame(alloc: std.mem.Allocator, cam: *const q.Camera, n: usize) !MosaicFrame {
    const ntx = q.tilesX(cam.w);
    const nty = q.tilesY(cam.h);
    return .{
        .counts = try alloc.alloc(u16, ntx * nty),
        .offsets = try alloc.alloc(u32, ntx * nty + 1),
        .flat = try alloc.alloc(u16, ntx * nty * @min(n, q.MOSAIC_MAX_LIST)),
    };
}

fn mosaicRender(alloc: std.mem.Allocator, sc: *Scene, cam: *const q.Camera, fr: *MosaicFrame, out: []q.Hit, st: ?*q.Stats) void {
    const tab = sc.table();
    const ntx = q.tilesX(cam.w);
    const nty = q.tilesY(cam.h);
    q.prepFrame(&tab, .{ 0, 0, 0 }, sc.prep[0..sc.n]);
    var plan = q.planFrame(alloc, &tab, sc.prep[0..sc.n], cam, .{ 0, 0, 0 }) catch @panic("vs: mosaic planFrame oom");
    defer q.freePlan(alloc, &plan);
    var bins = q.Bins{ .counts = fr.counts, .offsets = fr.offsets, .flat = fr.flat };
    q.buildBinsPlanned(&plan, cam, &bins) catch @panic("vs: mosaic OutOfMarks");
    @memset(out, .{});
    var ty: u32 = 0;
    while (ty < nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < ntx) : (tx += 1) {
            q.renderTileVec(&tab, sc.prep[0..sc.n], cam, tx, ty, bins.list(ty * ntx + tx), out, st);
        }
    }
}

// ---------------------------------------------------------------------------
// ARM: SDF sphere tracing (naive whole-field + binned)
// ---------------------------------------------------------------------------

/// Conservative per-kind SDFs (iq forms; anisotropic kinds scaled by
/// min(a,b)/a — distances shrink, the zero set is the true surface).
/// Returns a LOWER BOUND of the true distance (sphere-trace safe).
fn sdfPrim(s: *const q.PrimSpec, m: Mat3, p: V3) f32 {
    const pl = mtvec(m, vsub(p, .{ s.cx, s.cy, s.cz }));
    switch (s.kind) {
        .ellipsoid => {
            // iq: k0=|p/e|, k1=|p/(e*e)|, d = k0(k0-1)/k1  (under-estimate)
            const r = V3{ @abs(pl[0]) / s.a, @abs(pl[1]) / s.b, @abs(pl[2]) / s.c };
            const k0 = vlen(r);
            const q1 = V3{ @abs(pl[0]) / (s.a * s.a), @abs(pl[1]) / (s.b * s.b), @abs(pl[2]) / (s.c * s.c) };
            const k1 = vlen(q1);
            if (k1 == 0) return 0.0;
            return k0 * (k0 - 1.0) / k1;
        },
        .cylinder => {
            // circular capped cylinder on anisotropically scaled coords
            const rr = @min(s.a, s.b);
            const px = pl[0] * (rr / s.a);
            const py = pl[1] * (rr / s.b);
            const h = 0.5 * (s.z1 - s.z0);
            const cz = 0.5 * (s.z0 + s.z1);
            const zx = pl[2] - cz;
            const dx = @sqrt(px * px + py * py) - rr;
            const dy = @abs(zx) - h;
            const ox = @max(dx, 0.0);
            const oy = @max(dy, 0.0);
            return @min(@max(dx, dy), 0.0) + @sqrt(ox * ox + oy * oy);
        },
        .cone => {
            // iq capped cone (r1 at z0, r1*r1 at z1) on scaled coords
            const rr = @min(s.a, s.b);
            const px = pl[0] * (rr / s.a);
            const py = pl[1] * (rr / s.b);
            const h = 0.5 * (s.z1 - s.z0);
            const cz = 0.5 * (s.z0 + s.z1);
            const r0 = rr;
            const r1 = rr * s.r1;
            const qx = @sqrt(px * px + py * py);
            const qy = pl[2] - cz;
            const k1x = r1;
            const k1y = h;
            const k2x = r1 - r0;
            const k2y = 2.0 * h;
            const cax = qx - @min(qx, if (qy < 0.0) r0 else r1);
            const cay = @abs(qy) - h;
            const d2 = k2x * k2x + k2y * k2y;
            const clampv = @min(@max(((k1x - qx) * k2x + (k1y - qy) * k2y) / d2, 0.0), 1.0);
            const cbx = qx - k1x + k2x * clampv;
            const cby = qy - k1y + k2y * clampv;
            const sgn: f32 = if (cbx < 0.0 and cay < 0.0) -1.0 else 1.0;
            const ca2 = cax * cax + cay * cay;
            const cb2 = cbx * cbx + cby * cby;
            return sgn * @sqrt(@min(ca2, cb2));
        },
        .box => {
            const bx = @abs(pl[0]) - s.a;
            const by = @abs(pl[1]) - s.b;
            const bz = @abs(pl[2]) - s.c;
            const ox = @max(bx, 0.0);
            const oy = @max(by, 0.0);
            const oz = @max(bz, 0.0);
            return @min(@max(bx, @max(by, bz)), 0.0) + @sqrt(ox * ox + oy * oy + oz * oz);
        },
        else => return 1e30, // not in the march scene (filtered out)
    }
}

const SdfScene = struct {
    /// the subset (ellipsoid/cylinder/cone/box), original ids preserved
    ids: [MAXP]u32 = undefined,
    mats: [MAXP]Mat3 = undefined,
    n: usize = 0,
    /// prim id -> subset slot (0xFFFF = not a march kind)
    slot_of: [MAXP]u16 = undefined,

    fn from(sc: *const Scene) SdfScene {
        var out = SdfScene{};
        @memset(&out.slot_of, 0xFFFF);
        var i: usize = 0;
        while (i < sc.n) : (i += 1) {
            switch (sc.specs[i].kind) {
                .ellipsoid, .cylinder, .cone, .box => {
                    out.ids[out.n] = @intCast(i);
                    out.mats[out.n] = quatMat(sc.specs[i]);
                    out.slot_of[i] = @intCast(out.n);
                    out.n += 1;
                },
                else => {},
            }
        }
        return out;
    }
};

const SdfStats = struct {
    steps: u64 = 0,
    evals: u64 = 0,
    hits: u64 = 0,
    unconverged: u64 = 0,
};

const SDF_EPS: f32 = q.MOSAIC_EPS; // 0.25 mm — parity with the z quantum
const SDF_MAX_STEPS: u32 = 256;

fn sdfRenderNaive(sc: *Scene, ss: *const SdfScene, cam: *const q.Camera, out: []q.Hit, st: ?*SdfStats) void {
    const rg = RayGen.init(cam);
    @memset(out, .{});
    var y: u32 = 0;
    while (y < cam.h) : (y += 1) {
        var x: u32 = 0;
        while (x < cam.w) : (x += 1) {
            const d = rg.dirAt(x, y);
            const d2 = vdot(d, d);
            const inv_d2 = 1.0 / d2;
            const inv_dlen = @sqrt(inv_d2); // 1/|d|: t-steps are world steps / |d|
            var t = q.MOSAIC_S_NEAR;
            var hit_t: f32 = -1.0;
            var hit_id: u32 = q.NO_HIT;
            var step: u32 = 0;
            while (step < SDF_MAX_STEPS) : (step += 1) {
                const p = vmul(d, t);
                var mind: f32 = 1e30;
                var mini: usize = 0;
                var k: usize = 0;
                while (k < ss.n) : (k += 1) {
                    const id = ss.ids[k];
                    const di = sdfPrim(&sc.specs[id], ss.mats[k], p);
                    if (di < mind) {
                        mind = di;
                        mini = k;
                    }
                }
                if (st) |s| s.evals += ss.n;
                if (mind < SDF_EPS) {
                    hit_t = t;
                    hit_id = ss.ids[mini];
                    break;
                }
                t += mind * inv_dlen;
                if (t > q.MOSAIC_S_FAR) break;
            }
            if (st) |s| {
                s.steps += step;
                if (step >= SDF_MAX_STEPS) s.unconverged += 1;
                if (hit_id != q.NO_HIT) s.hits += 1;
            }
            const slot = &out[@as(usize, y) * cam.w + x];
            slot.* = .{ .t = -1.0, .id = q.NO_HIT, .zq = 0 };
            if (hit_id != q.NO_HIT) {
                // exact refine for t/normal: the march found WHO; the
                // closed form says WHERE (the march's t carries eps error;
                // refine makes the quality column measure the MARCH's own
                // error, we refine only for reporting parity: no — the
                // honest arm reports the MARCH's t. Keep t as marched.)
                slot.t = hit_t;
                slot.id = hit_id;
                slot.zq = @intFromFloat(@floor(hit_t / q.MOSAIC_EPS));
                const tr = q.traceWorld(&sc.table(), sc.prep[0..sc.n], hit_id, d[0], d[1], d[2]);
                if (tr) |trv| {
                    const nrm = q.normalWorld(&sc.table(), sc.prep[0..sc.n], hit_id, d[0], d[1], d[2], trv);
                    slot.nx = nrm[0];
                    slot.ny = nrm[1];
                    slot.nz = nrm[2];
                }
            }
            var acc = [4]f32{ 0, 0, 0, 0 };
            glowAllAt(sc, d, inv_d2, &acc);
            slot.gr = acc[0];
            slot.gg = acc[1];
            slot.gb = acc[2];
            slot.ga = acc[3];
        }
    }
}

fn sdfRenderBinned(sc: *Scene, ss: *const SdfScene, cam: *const q.Camera, out: []q.Hit, st: ?*SdfStats, bins: *q.Bins, ntx: u32, nty: u32) void {
    const rg = RayGen.init(cam);
    @memset(out, .{});
    var ty: u32 = 0;
    while (ty < nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < ntx) : (tx += 1) {
            const list = bins.list(ty * ntx + tx);
            var py: u32 = 0;
            const py0 = ty * q.MOSAIC_TILE;
            const px0 = tx * q.MOSAIC_TILE;
            const npy = @min(q.MOSAIC_TILE, cam.h - py0);
            const npx = @min(q.MOSAIC_TILE, cam.w - px0);
            while (py < npy) : (py += 1) {
                var px: u32 = 0;
                while (px < npx) : (px += 1) {
                    const d = rg.dirAt(px0 + px, py0 + py);
                    const d2 = vdot(d, d);
                    const inv_d2 = 1.0 / d2;
                    const inv_dlen = @sqrt(inv_d2);
                    var t = q.MOSAIC_S_NEAR;
                    var hit_t: f32 = -1.0;
                    var hit_id: u32 = q.NO_HIT;
                    var step: u32 = 0;
                    while (step < SDF_MAX_STEPS) : (step += 1) {
                        const p = vmul(d, t);
                        var mind: f32 = 1e30;
                        var mini: u32 = 0;
                        var n_eval: u64 = 0;
                        for (list) |sub_id| {
                            // the subset table RENUMBERS prims 0..sn-1;
                            // map back to the full-scene id
                            const orig = ss.ids[sub_id];
                            n_eval += 1;
                            const di = sdfPrim(&sc.specs[orig], ss.mats[sub_id], p);
                            if (di < mind) {
                                mind = di;
                                mini = orig;
                            }
                        }
                        if (st) |s| s.evals += n_eval;
                        if (n_eval == 0) break; // empty list for this tile
                        if (mind < SDF_EPS) {
                            hit_t = t;
                            hit_id = mini;
                            break;
                        }
                        t += mind * inv_dlen; // t-step = world step / |d|
                        if (t > q.MOSAIC_S_FAR) break;
                    }
                    if (st) |s| {
                    s.steps += step;
                    if (step >= SDF_MAX_STEPS) s.unconverged += 1;
                    if (hit_id != q.NO_HIT) s.hits += 1;
                }
                    const slot = &out[@as(usize, (py0 + py)) * cam.w + (px0 + px)];
                    slot.* = .{ .t = -1.0, .id = q.NO_HIT, .zq = 0 };
                    if (hit_id != q.NO_HIT) {
                        slot.t = hit_t;
                        slot.id = hit_id;
                        slot.zq = @intFromFloat(@floor(hit_t / q.MOSAIC_EPS));
                        const tr = q.traceWorld(&sc.table(), sc.prep[0..sc.n], hit_id, d[0], d[1], d[2]);
                        if (tr) |trv| {
                            const nrm = q.normalWorld(&sc.table(), sc.prep[0..sc.n], hit_id, d[0], d[1], d[2], trv);
                            slot.nx = nrm[0];
                            slot.ny = nrm[1];
                            slot.nz = nrm[2];
                        }
                    }
                    var acc = [4]f32{ 0, 0, 0, 0 };
                    glowAllAt(sc, d, inv_d2, &acc);
                    slot.gr = acc[0];
                    slot.gg = acc[1];
                    slot.gb = acc[2];
                    slot.ga = acc[3];
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// ARM: occupancy/indicator FIELD — voxel grid + DDA walk + exact refine
// ---------------------------------------------------------------------------

const DdaGrid = struct {
    res: u32,
    lo: V3,
    vox: V3, // per-axis voxel size
    ids: []u16, // res^3, 0xFFFF empty (static)
    dist: []f32, // res^3 build scratch (nearest-center rule)
    n_set: u64 = 0,

    fn create(alloc: std.mem.Allocator, res: u32) !DdaGrid {
        const n = res * res * res;
        return .{
            .res = res,
            .lo = .{ 0, 0, 0 },
            .vox = .{ 1, 1, 1 },
            .ids = try alloc.alloc(u16, n),
            .dist = try alloc.alloc(f32, n),
        };
    }

    /// Voxelize the solids (glow is emission, not occupancy). Conservative:
    /// a voxel is a candidate when the prim's bounding SPHERE reaches the
    /// voxel cube; among candidates the NEAREST-CENTER prim wins (ties:
    /// lower id — deterministic).
    fn build(self: *DdaGrid, sc: *const Scene) void {
        const R = self.res;
        @memset(self.ids, 0xFFFF);
        @memset(self.dist, std.math.inf(f32));
        self.n_set = 0;
        // world box over solid bounding spheres
        var lo = V3{ 1e30, 1e30, 1e30 };
        var hi = V3{ -1e30, -1e30, -1e30 };
        var i: usize = 0;
        while (i < sc.n) : (i += 1) {
            if (sc.specs[i].kind == .glow) continue;
            const h = &sc.hot[i];
            lo[0] = @min(lo[0], h.cx - h.rb);
            hi[0] = @max(hi[0], h.cx + h.rb);
            lo[1] = @min(lo[1], h.cy - h.rb);
            hi[1] = @max(hi[1], h.cy + h.rb);
            lo[2] = @min(lo[2], h.cz - h.rb);
            hi[2] = @max(hi[2], h.cz + h.rb);
        }
        // pad 1% so boundary spheres are not cut
        const pad: V3 = .{ 0.01 * (hi[0] - lo[0]) + 1e-3, 0.01 * (hi[1] - lo[1]) + 1e-3, 0.01 * (hi[2] - lo[2]) + 1e-3 };
        lo = vsub(lo, pad);
        hi = vadd(hi, pad);
        self.lo = lo;
        self.vox = .{ (hi[0] - lo[0]) / @as(f32, @floatFromInt(R)), (hi[1] - lo[1]) / @as(f32, @floatFromInt(R)), (hi[2] - lo[2]) / @as(f32, @floatFromInt(R)) };
        const half_diag = 0.5 * @sqrt(self.vox[0] * self.vox[0] + self.vox[1] * self.vox[1] + self.vox[2] * self.vox[2]);
        i = 0;
        while (i < sc.n) : (i += 1) {
            if (sc.specs[i].kind == .glow) continue;
            const h = &sc.hot[i];
            const xx0 = clampI((h.cx - h.rb - half_diag - lo[0]) / self.vox[0], R);
            const xx1 = clampI((h.cx + h.rb + half_diag - lo[0]) / self.vox[0], R);
            const yy0 = clampI((h.cy - h.rb - half_diag - lo[1]) / self.vox[1], R);
            const yy1 = clampI((h.cy + h.rb + half_diag - lo[1]) / self.vox[1], R);
            const zz0 = clampI((h.cz - h.rb - half_diag - lo[2]) / self.vox[2], R);
            const zz1 = clampI((h.cz + h.rb + half_diag - lo[2]) / self.vox[2], R);
            var zz = zz0;
            while (zz <= zz1) : (zz += 1) {
                var yy = yy0;
                while (yy <= yy1) : (yy += 1) {
                    var xx = xx0;
                    while (xx <= xx1) : (xx += 1) {
                        const vc = V3{
                            lo[0] + (@as(f32, @floatFromInt(xx)) + 0.5) * self.vox[0],
                            lo[1] + (@as(f32, @floatFromInt(yy)) + 0.5) * self.vox[1],
                            lo[2] + (@as(f32, @floatFromInt(zz)) + 0.5) * self.vox[2],
                        };
                        const dvec = vsub(.{ h.cx, h.cy, h.cz }, vc);
                        const dd = vlen(dvec);
                        if (dd > h.rb + half_diag) continue; // sphere misses the cube
                        const idx = (@as(u32, @intCast(zz)) * R + @as(u32, @intCast(yy))) * R + @as(u32, @intCast(xx));
                        if (dd < self.dist[idx]) {
                            if (self.ids[idx] == 0xFFFF) self.n_set += 1;
                            self.dist[idx] = dd;
                            self.ids[idx] = @intCast(i);
                        }
                    }
                }
            }
        }
    }
};

fn clampI(v: f32, r: u32) i32 {
    const vi: i32 = @intFromFloat(@floor(v));
    return @min(@max(vi, 0), @as(i32, @intCast(r)) - 1);
}

const DdaStats = struct {
    steps: u64 = 0, // voxel crossings
    refines: u64 = 0,
    hits: u64 = 0,
};

fn ddaRender(sc: *Scene, grid: *DdaGrid, cam: *const q.Camera, out: []q.Hit, st: ?*DdaStats) void {
    const tab = sc.table();
    const rg = RayGen.init(cam);
    @memset(out, .{});
    const R = grid.res;
    var y: u32 = 0;
    while (y < cam.h) : (y += 1) {
        var x: u32 = 0;
        while (x < cam.w) : (x += 1) {
            const d = rg.dirAt(x, y);
            const inv_d2 = 1.0 / vdot(d, d);
            const slot = &out[@as(usize, y) * cam.w + x];
            slot.* = .{ .t = -1.0, .id = q.NO_HIT, .zq = 0 };
            // ---- slab entry into the grid box (ray origin = 0) ----
            var t_enter: f32 = -1e30;
            var t_exit: f32 = 1e30;
            {
                var a: usize = 0;
                while (a < 3) : (a += 1) {
                    if (d[a] == 0.0) {
                        if (0.0 < grid.lo[a] or 0.0 > grid.lo[a] + grid.vox[a] * @as(f32, @floatFromInt(R))) {
                            t_enter = 1e30; // parallel and outside
                            break;
                        }
                        continue;
                    }
                    var ta = grid.lo[a] / d[a];
                    var tb = (grid.lo[a] + grid.vox[a] * @as(f32, @floatFromInt(R))) / d[a];
                    if (ta > tb) {
                        const tmp = ta;
                        ta = tb;
                        tb = tmp;
                    }
                    t_enter = @max(t_enter, ta);
                    t_exit = @min(t_exit, tb);
                }
            }
            if (t_enter < t_exit and t_exit > q.MOSAIC_S_NEAR and t_enter < q.MOSAIC_S_FAR) {
                var t = @max(t_enter, q.MOSAIC_S_NEAR);
                const t_end = @min(t_exit, q.MOSAIC_S_FAR);
                // current voxel
                var ix = clampI((t * d[0] - grid.lo[0]) / grid.vox[0], R);
                var iy = clampI((t * d[1] - grid.lo[1]) / grid.vox[1], R);
                var iz = clampI((t * d[2] - grid.lo[2]) / grid.vox[2], R);
                var tmax: V3 = .{ 1e30, 1e30, 1e30 };
                var tdel: V3 = .{ 1e30, 1e30, 1e30 };
                var stepv: V3 = .{ 0, 0, 0 };
                {
                    var a: usize = 0;
                    while (a < 3) : (a += 1) {
                        if (d[a] == 0.0) continue;
                        const cur: f32 = @floatFromInt(switch (a) {
                            0 => ix,
                            1 => iy,
                            else => iz,
                        });
                        const next_b = if (d[a] > 0.0)
                            grid.lo[a] + (cur + 1.0) * grid.vox[a]
                        else
                            grid.lo[a] + cur * grid.vox[a];
                        tmax[a] = next_b / d[a];
                        tdel[a] = grid.vox[a] / @abs(d[a]);
                        stepv[a] = if (d[a] > 0.0) 1.0 else -1.0;
                    }
                }
                while (t < t_end) {
                    const idx = (@as(u32, @intCast(iz)) * R + @as(u32, @intCast(iy))) * R + @as(u32, @intCast(ix));
                    const id = grid.ids[idx];
                    // voxel exit
                    var t_out = @min(tmax[0], @min(tmax[1], tmax[2]));
                    t_out = @min(t_out, t_end);
                    if (id != 0xFFFF) {
                        if (st) |s| s.refines += 1;
                        if (q.traceWorld(&tab, sc.prep[0..sc.n], id, d[0], d[1], d[2])) |tr| {
                            if (tr.t <= t_out + 1e-4) {
                                // visible: nothing earlier on this walk hit
                                slot.t = tr.t;
                                slot.id = id;
                                slot.zq = @intFromFloat(@floor(tr.t / q.MOSAIC_EPS));
                                const nrm = q.normalWorld(&tab, sc.prep[0..sc.n], id, d[0], d[1], d[2], tr);
                                slot.nx = nrm[0];
                                slot.ny = nrm[1];
                                slot.nz = nrm[2];
                                if (st) |s| s.hits += 1;
                                break;
                            }
                        }
                    }
                    // advance to the next voxel
                    if (st) |s| s.steps += 1;
                    if (tmax[0] <= tmax[1] and tmax[0] <= tmax[2]) {
                        t = tmax[0];
                        tmax[0] += tdel[0];
                        ix += @intFromFloat(stepv[0]);
                        if (ix < 0 or ix >= @as(i32, @intCast(R))) break;
                    } else if (tmax[1] <= tmax[2]) {
                        t = tmax[1];
                        tmax[1] += tdel[1];
                        iy += @intFromFloat(stepv[1]);
                        if (iy < 0 or iy >= @as(i32, @intCast(R))) break;
                    } else {
                        t = tmax[2];
                        tmax[2] += tdel[2];
                        iz += @intFromFloat(stepv[2]);
                        if (iz < 0 or iz >= @as(i32, @intCast(R))) break;
                    }
                }
            }
            var acc = [4]f32{ 0, 0, 0, 0 };
            glowAllAt(sc, d, inv_d2, &acc);
            slot.gr = acc[0];
            slot.gg = acc[1];
            slot.gb = acc[2];
            slot.ga = acc[3];
        }
    }
}

// ---------------------------------------------------------------------------
// ARM: MESH — tessellate + tile-binned 8-lane edge-function rasterizer
// ---------------------------------------------------------------------------

const S_SEG: u32 = 24; // segments around
const E_RINGS: u32 = 12; // ellipsoid lat rings
const Q_RINGS: u32 = 8; // paraboloid/hyperboloid rings

const Mesh = struct {
    alloc: std.mem.Allocator,
    pos: std.ArrayList(V3) = .empty,
    nrm: std.ArrayList(V3) = .empty,
    tri: std.ArrayList([4]u32) = .empty, // v0, v1, v2, prim id
    n_nearclipped: u64 = 0,

    fn init(alloc: std.mem.Allocator) Mesh {
        return .{ .alloc = alloc };
    }

    fn vert(self: *Mesh, p: V3, n: V3) !u32 {
        try self.pos.append(self.alloc, p);
        try self.nrm.append(self.alloc, n);
        return @intCast(self.pos.items.len - 1);
    }
    fn emitTri(self: *Mesh, a: u32, b: u32, c: u32, prim: u32) !void {
        try self.tri.append(self.alloc, .{ a, b, c, prim });
    }

    fn buildFrom(self: *Mesh, sc: *const Scene) !void {
        var i: usize = 0;
        while (i < sc.n) : (i += 1) {
            const s = &sc.specs[i];
            const m = quatMat(s.*);
            const pid: u32 = @intCast(i);
            switch (s.kind) {
                .glow => {}, // analytic pass, not meshed
                .ellipsoid => {
                    // lat-long: poles + R rings; analytic gradient normals.
                    // (scratch lists live on the arena — no defers, no frees)
                    const np = try self.vert(vadd(mvec(m, .{ 0, 0, s.c }), .{ s.cx, s.cy, s.cz }), mvec(m, .{ 0, 0, 1 }));
                    var prev: ?std.ArrayList(u32) = null;
                    var r: u32 = 1;
                    while (r < E_RINGS) : (r += 1) {
                        const th = std.math.pi * @as(f32, @floatFromInt(r)) / @as(f32, @floatFromInt(E_RINGS));
                        const ct = @cos(th);
                        const st = @sin(th);
                        var cur = std.ArrayList(u32).empty;
                        var j: u32 = 0;
                        while (j < S_SEG) : (j += 1) {
                            const ph = 2.0 * std.math.pi * @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(S_SEG));
                            const lp = V3{ s.a * st * @cos(ph), s.b * st * @sin(ph), s.c * ct };
                            const ln = vnorm(.{ lp[0] / (s.a * s.a), lp[1] / (s.b * s.b), lp[2] / (s.c * s.c) });
                            try cur.append(self.alloc, try self.vert(vadd(mvec(m, lp), .{ s.cx, s.cy, s.cz }), mvec(m, ln)));
                        }
                        if (prev) |*pp| {
                            for (pp.items, 0..) |pv, jj| {
                                const cn = cur.items[jj];
                                const cn1 = cur.items[(jj + 1) % cur.items.len];
                                try self.emitTri(pv, cn, cn1, pid);
                                try self.emitTri(pv, cn1, pp.items[(jj + 1) % pp.items.len], pid);
                            }
                        } else {
                            // north pole fan
                            for (cur.items, 0..) |cv, jj| {
                                try self.emitTri(np, cv, cur.items[(jj + 1) % cur.items.len], pid);
                            }
                        }
                        prev = cur;
                    }
                    const sp = try self.vert(vadd(mvec(m, .{ 0, 0, -s.c }), .{ s.cx, s.cy, s.cz }), mvec(m, .{ 0, 0, -1 }));
                    if (prev) |*pp| {
                        for (pp.items, 0..) |pv, jj| {
                            try self.emitTri(pv, sp, pp.items[(jj + 1) % pp.items.len], pid);
                        }
                    }
                },
                .cylinder => {
                    // side rims (radial normals) + DEDICATED cap rims
                    // (flat +-z normals — the crease duplication every real
                    // pipeline does; sharing side rims at caps shades cap
                    // pixels toward the radial normal, up to 90 deg off)
                    var bot = std.ArrayList(u32).empty;
                    var top = std.ArrayList(u32).empty;
                    var cbot = std.ArrayList(u32).empty;
                    var ctop = std.ArrayList(u32).empty;
                    var j: u32 = 0;
                    while (j < S_SEG) : (j += 1) {
                        const ph = 2.0 * std.math.pi * @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(S_SEG));
                        const lp = V3{ s.a * @cos(ph), s.b * @sin(ph), s.z0 };
                        const ln = vnorm(.{ lp[0] / (s.a * s.a), lp[1] / (s.b * s.b), 0 });
                        try bot.append(self.alloc, try self.vert(vadd(mvec(m, lp), .{ s.cx, s.cy, s.cz }), mvec(m, ln)));
                        try cbot.append(self.alloc, try self.vert(vadd(mvec(m, lp), .{ s.cx, s.cy, s.cz }), mvec(m, .{ 0, 0, -1 })));
                        const lp2 = V3{ s.a * @cos(ph), s.b * @sin(ph), s.z1 };
                        try top.append(self.alloc, try self.vert(vadd(mvec(m, lp2), .{ s.cx, s.cy, s.cz }), mvec(m, ln)));
                        try ctop.append(self.alloc, try self.vert(vadd(mvec(m, lp2), .{ s.cx, s.cy, s.cz }), mvec(m, .{ 0, 0, 1 })));
                    }
                    const zc0 = try self.vert(vadd(mvec(m, .{ 0, 0, s.z0 }), .{ s.cx, s.cy, s.cz }), mvec(m, .{ 0, 0, -1 }));
                    const zc1 = try self.vert(vadd(mvec(m, .{ 0, 0, s.z1 }), .{ s.cx, s.cy, s.cz }), mvec(m, .{ 0, 0, 1 }));
                    for (bot.items, 0..) |bv, jj| {
                        const bn1 = bot.items[(jj + 1) % bot.items.len];
                        const tv = top.items[jj];
                        const tn1 = top.items[(jj + 1) % top.items.len];
                        try self.emitTri(bv, bn1, tv, pid);
                        try self.emitTri(bn1, tn1, tv, pid);
                        try self.emitTri(zc0, cbot.items[(jj + 1) % cbot.items.len], cbot.items[jj], pid); // bottom cap (flat -z)
                        try self.emitTri(zc1, ctop.items[jj], ctop.items[(jj + 1) % ctop.items.len], pid); // top cap (flat +z)
                    }
                },
                .cone => {
                    // r(z) = 1 + (r1-1)*(z-z0)/(z1-z0); local radius = a*r(z)
                    const m_slope = (s.r1 - 1.0) / (s.z1 - s.z0);
                    const b0 = 1.0 - m_slope * s.z0;
                    var bot = std.ArrayList(u32).empty;
                    var top = std.ArrayList(u32).empty;
                    var cbot = std.ArrayList(u32).empty;
                    var ctop = std.ArrayList(u32).empty;
                    var j: u32 = 0;
                    while (j < S_SEG) : (j += 1) {
                        const ph = 2.0 * std.math.pi * @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(S_SEG));
                        const cp = @cos(ph);
                        const sp = @sin(ph);
                        const f0 = b0 + m_slope * s.z0;
                        const f1 = b0 + m_slope * s.z1;
                        const l0 = V3{ s.a * f0 * cp, s.b * f0 * sp, s.z0 };
                        const l1 = V3{ s.a * f1 * cp, s.b * f1 * sp, s.z1 };
                        // side normal: gradient of k0 x^2 + k1 y^2 - (mz+b0)^2
                        const rz1 = m_slope * l1[2] + b0;
                        const n1 = vnorm(.{ l1[0] / (s.a * s.a), l1[1] / (s.b * s.b), -rz1 * m_slope });
                        try bot.append(self.alloc, try self.vert(vadd(mvec(m, l0), .{ s.cx, s.cy, s.cz }), mvec(m, vnorm(.{ l0[0] / (s.a * s.a), l0[1] / (s.b * s.b), -(b0 + m_slope * s.z0) * m_slope }))));
                        try top.append(self.alloc, try self.vert(vadd(mvec(m, l1), .{ s.cx, s.cy, s.cz }), mvec(m, n1)));
                        // dedicated flat-normal cap rims (crease verts)
                        try cbot.append(self.alloc, try self.vert(vadd(mvec(m, l0), .{ s.cx, s.cy, s.cz }), mvec(m, .{ 0, 0, -1 })));
                        try ctop.append(self.alloc, try self.vert(vadd(mvec(m, l1), .{ s.cx, s.cy, s.cz }), mvec(m, .{ 0, 0, 1 })));
                    }
                    const zc0 = try self.vert(vadd(mvec(m, .{ 0, 0, s.z0 }), .{ s.cx, s.cy, s.cz }), mvec(m, .{ 0, 0, -1 }));
                    const zc1 = try self.vert(vadd(mvec(m, .{ 0, 0, s.z1 }), .{ s.cx, s.cy, s.cz }), mvec(m, .{ 0, 0, 1 }));
                    for (bot.items, 0..) |bv, jj| {
                        const bn1 = bot.items[(jj + 1) % bot.items.len];
                        const tv = top.items[jj];
                        const tn1 = top.items[(jj + 1) % top.items.len];
                        try self.emitTri(bv, bn1, tv, pid);
                        try self.emitTri(bn1, tn1, tv, pid);
                        try self.emitTri(zc0, cbot.items[(jj + 1) % cbot.items.len], cbot.items[jj], pid);
                        try self.emitTri(zc1, ctop.items[jj], ctop.items[(jj + 1) % ctop.items.len], pid);
                    }
                },
                .paraboloid => {
                    // param rho: (a rho cos, b rho sin, rho^2), rho in [sqrt(z0), sqrt(z1)]
                    const r0 = @sqrt(@max(s.z0, 0.0));
                    const r1 = @sqrt(@max(s.z1, 0.0));
                    var rings = std.ArrayList(std.ArrayList(u32)).empty;
                    var ri: u32 = 0;
                    while (ri <= Q_RINGS) : (ri += 1) {
                        const rho = r0 + (r1 - r0) * @as(f32, @floatFromInt(ri)) / @as(f32, @floatFromInt(Q_RINGS));
                        var cur = std.ArrayList(u32).empty;
                        var j: u32 = 0;
                        while (j < S_SEG) : (j += 1) {
                            const ph = 2.0 * std.math.pi * @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(S_SEG));
                            const lp = V3{ s.a * rho * @cos(ph), s.b * rho * @sin(ph), rho * rho };
                            const ln = vnorm(.{ 2 * lp[0] / (s.a * s.a), 2 * lp[1] / (s.b * s.b), -1.0 });
                            try cur.append(self.alloc, try self.vert(vadd(mvec(m, lp), .{ s.cx, s.cy, s.cz }), mvec(m, ln)));
                        }
                        try rings.append(self.alloc, cur);
                    }
                    for (rings.items, 0..) |*rlist, rix| {
                        if (rix + 1 >= rings.items.len) break;
                        const nxt = &rings.items[rix + 1];
                        for (rlist.items, 0..) |cv, j| {
                            const cn = nxt.items[j];
                            const cn1 = nxt.items[(j + 1) % nxt.items.len];
                            try self.emitTri(cv, cn, cn1, pid);
                            try self.emitTri(cv, cn1, rlist.items[(j + 1) % rlist.items.len], pid);
                        }
                    }
                    // top cap at z1 (outward +z) — dedicated flat rim
                    const zc = try self.vert(vadd(mvec(m, .{ 0, 0, s.z1 }), .{ s.cx, s.cy, s.cz }), mvec(m, .{ 0, 0, 1 }));
                    var ctop = std.ArrayList(u32).empty;
                    {
                        var jj: u32 = 0;
                        while (jj < S_SEG) : (jj += 1) {
                            const ph = 2.0 * std.math.pi * @as(f32, @floatFromInt(jj)) / @as(f32, @floatFromInt(S_SEG));
                            const lp = V3{ s.a * r1 * @cos(ph), s.b * r1 * @sin(ph), s.z1 };
                            try ctop.append(self.alloc, try self.vert(vadd(mvec(m, lp), .{ s.cx, s.cy, s.cz }), mvec(m, .{ 0, 0, 1 })));
                        }
                    }
                    for (ctop.items, 0..) |tv, j| {
                        try self.emitTri(zc, tv, ctop.items[(j + 1) % ctop.items.len], pid);
                    }
                },
                .hyperboloid => {
                    // rings z in [z0,z1], radius factor sqrt(1+(z/c)^2)
                    var rings = std.ArrayList(std.ArrayList(u32)).empty;
                    var ri: u32 = 0;
                    while (ri <= Q_RINGS) : (ri += 1) {
                        const zz = s.z0 + (s.z1 - s.z0) * @as(f32, @floatFromInt(ri)) / @as(f32, @floatFromInt(Q_RINGS));
                        const f = @sqrt(1.0 + (zz / s.c) * (zz / s.c));
                        var cur = std.ArrayList(u32).empty;
                        var j: u32 = 0;
                        while (j < S_SEG) : (j += 1) {
                            const ph = 2.0 * std.math.pi * @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(S_SEG));
                            const lp = V3{ s.a * f * @cos(ph), s.b * f * @sin(ph), zz };
                            const ln = vnorm(.{ 2 * lp[0] / (s.a * s.a), 2 * lp[1] / (s.b * s.b), -2 * zz / (s.c * s.c) });
                            try cur.append(self.alloc, try self.vert(vadd(mvec(m, lp), .{ s.cx, s.cy, s.cz }), mvec(m, ln)));
                        }
                        try rings.append(self.alloc, cur);
                    }
                    for (rings.items, 0..) |*rlist, rix| {
                        if (rix + 1 >= rings.items.len) break;
                        const nxt = &rings.items[rix + 1];
                        for (rlist.items, 0..) |cv, j| {
                            const cn = nxt.items[j];
                            const cn1 = nxt.items[(j + 1) % nxt.items.len];
                            try self.emitTri(cv, cn, cn1, pid);
                            try self.emitTri(cv, cn1, rlist.items[(j + 1) % rlist.items.len], pid);
                        }
                    }
                    const zc0 = try self.vert(vadd(mvec(m, .{ 0, 0, s.z0 }), .{ s.cx, s.cy, s.cz }), mvec(m, .{ 0, 0, -1 }));
                    const zc1 = try self.vert(vadd(mvec(m, .{ 0, 0, s.z1 }), .{ s.cx, s.cy, s.cz }), mvec(m, .{ 0, 0, 1 }));
                    // dedicated flat-normal cap rims (crease verts)
                    var cbot = std.ArrayList(u32).empty;
                    var ctop2 = std.ArrayList(u32).empty;
                    {
                        var jj: u32 = 0;
                        while (jj < S_SEG) : (jj += 1) {
                            const ph = 2.0 * std.math.pi * @as(f32, @floatFromInt(jj)) / @as(f32, @floatFromInt(S_SEG));
                            const fb = @sqrt(1.0 + (s.z0 / s.c) * (s.z0 / s.c));
                            const ft = @sqrt(1.0 + (s.z1 / s.c) * (s.z1 / s.c));
                            try cbot.append(self.alloc, try self.vert(vadd(mvec(m, .{ s.a * fb * @cos(ph), s.b * fb * @sin(ph), s.z0 }), .{ s.cx, s.cy, s.cz }), mvec(m, .{ 0, 0, -1 })));
                            try ctop2.append(self.alloc, try self.vert(vadd(mvec(m, .{ s.a * ft * @cos(ph), s.b * ft * @sin(ph), s.z1 }), .{ s.cx, s.cy, s.cz }), mvec(m, .{ 0, 0, 1 })));
                        }
                    }
                    for (cbot.items, 0..) |bv, j| {
                        try self.emitTri(zc0, cbot.items[(j + 1) % cbot.items.len], bv, pid);
                    }
                    for (ctop2.items, 0..) |tv, j| {
                        try self.emitTri(zc1, tv, ctop2.items[(j + 1) % ctop2.items.len], pid);
                    }
                },
                .box => {
                    // 24 verts (hard edges), 12 tris
                    const hx = s.a;
                    const hy = s.b;
                    const hz = s.c;
                    const faces = [6][6]f32{
                        .{ -1, 0, 0, -hx, 0, 0 }, .{ 1, 0, 0, hx, 0, 0 },
                        .{ 0, -1, 0, 0, -hy, 0 },  .{ 0, 1, 0, 0, hy, 0 },
                        .{ 0, 0, -1, 0, 0, -hz },  .{ 0, 0, 1, 0, 0, hz },
                    };
                    for (&faces) |*f| {
                        const n = V3{ f[0], f[1], f[2] };
                        const off = V3{ f[3], f[4], f[5] };
                        // build the face's 2 tangent axes
                        const t0: V3 = if (n[0] != 0) .{ 0, hy, 0 } else if (n[1] != 0) .{ 0, 0, hz } else .{ hx, 0, 0 };
                        const t1: V3 = if (n[0] != 0) .{ 0, 0, hz } else if (n[1] != 0) .{ hx, 0, 0 } else .{ 0, hy, 0 };
                        const c = vadd(mvec(m, off), .{ s.cx, s.cy, s.cz });
                        const wn = mvec(m, n);
                        const a = try self.vert(vadd(c, vadd(vmul(t0, -1), vmul(t1, -1))), wn);
                        const b = try self.vert(vadd(c, vadd(t0, vmul(t1, -1))), wn);
                        const cc = try self.vert(vadd(c, vadd(t0, t1)), wn);
                        const dd = try self.vert(vadd(c, vadd(vmul(t0, -1), t1)), wn);
                        try self.emitTri(a, b, cc, pid);
                        try self.emitTri(a, cc, dd, pid);
                    }
                },
                .disc => {
                    const zc = try self.vert(vadd(mvec(m, .{ 0, 0, s.z0 }), .{ s.cx, s.cy, s.cz }), mvec(m, .{ 0, 0, 1 }));
                    var ring = std.ArrayList(u32).empty;
                    var j: u32 = 0;
                    while (j < S_SEG) : (j += 1) {
                        const ph = 2.0 * std.math.pi * @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(S_SEG));
                        try ring.append(self.alloc, try self.vert(vadd(mvec(m, .{ s.a * @cos(ph), s.b * @sin(ph), s.z0 }), .{ s.cx, s.cy, s.cz }), mvec(m, .{ 0, 0, 1 })));
                    }
                    for (ring.items, 0..) |rv, jj| {
                        try self.emitTri(zc, rv, ring.items[(jj + 1) % ring.items.len], pid);
                    }
                },
                // v72: the capsule — profile rings over [z0 - r, z1 + r]
                // (hemisphere where outside the slab, straight cylinder
                // inside), smooth normals matching the analytic seam.
                .capsule => {
                    const rr = s.a; // circular (a == b, enforced at pack)
                    var prev: ?std.ArrayList(u32) = null;
                    var ri: u32 = 0;
                    while (ri <= Q_RINGS) : (ri += 1) {
                        // the profile: hemisphere bottom (t 0..1/3),
                        // straight side (1/3..2/3), hemisphere top
                        const t = @as(f32, @floatFromInt(ri)) / @as(f32, @floatFromInt(Q_RINGS));
                        var z: f32 = undefined;
                        var rad: f32 = undefined;
                        var nz: f32 = undefined;
                        if (t < 1.0 / 3.0) {
                            const u = t * 3.0; // 0..1 up the bottom hemisphere
                            const cz = s.z0 - rr * @cos(u * (std.math.pi / 2.0));
                            z = cz;
                            rad = rr * @sin(u * (std.math.pi / 2.0));
                            nz = -@cos(u * (std.math.pi / 2.0));
                        } else if (t > 2.0 / 3.0) {
                            const u = (t - 2.0 / 3.0) * 3.0;
                            z = s.z1 + rr * @sin(u * (std.math.pi / 2.0));
                            rad = rr * @cos(u * (std.math.pi / 2.0));
                            nz = @sin(u * (std.math.pi / 2.0));
                        } else {
                            z = s.z0 + (s.z1 - s.z0) * (t - 1.0 / 3.0) * 3.0;
                            rad = rr;
                            nz = 0.0;
                        }
                        var cur = std.ArrayList(u32).empty;
                        var j: u32 = 0;
                        while (j < S_SEG) : (j += 1) {
                            const ph = 2.0 * std.math.pi * @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(S_SEG));
                            const cp = @cos(ph);
                            const sp = @sin(ph);
                            const lp = V3{ rad * cp, rad * sp, z };
                            // normal: (cp, sp, nz) normalized — the sphere
                            // gradient on the caps, radial on the side
                            const ln = vnorm(.{ cp, sp, nz });
                            try cur.append(self.alloc, try self.vert(vadd(mvec(m, lp), .{ s.cx, s.cy, s.cz }), mvec(m, ln)));
                        }
                        if (prev) |*pp| {
                            for (pp.items, 0..) |pv, jj| {
                                const cn = cur.items[jj];
                                const cn1 = cur.items[(jj + 1) % cur.items.len];
                                try self.emitTri(pv, cn, cn1, pid);
                                try self.emitTri(pv, cn1, pp.items[(jj + 1) % pp.items.len], pid);
                            }
                        }
                        prev = cur;
                    }
                },
            }
        }
    }
};

const RastVL = 8;
const RVF = @Vector(RastVL, f32);
const RVB = @Vector(RastVL, bool);

const RasterStats = struct {
    tri_visits: u64 = 0, // (tri, 8px-block) pairs walked
    frag_tests: u64 = 0, // lane tests
    frags: u64 = 0, // covered lanes that shaded
    nearclipped: u64 = 0,
};

fn meshRender(
    alloc: std.mem.Allocator,
    sc: *Scene,
    mesh: *const Mesh,
    cam: *const q.Camera,
    out: []q.Hit,
    st: ?*RasterStats,
) !void {
    const ntx = q.tilesX(cam.w);
    const nty = q.tilesY(cam.h);
    // ---- per-frame vertex transform: screen xy + view depth ----
    const sxy = try alloc.alloc([3]f32, mesh.pos.items.len); // sx, sy, t
    defer alloc.free(sxy);
    const du = 2.0 * cam.ut / @as(f32, @floatFromInt(cam.w));
    const dv = 2.0 * cam.vt / @as(f32, @floatFromInt(cam.h));
    for (mesh.pos.items, 0..) |p, i| {
        const z = @max(p[2], 0.05);
        sxy[i] = .{
            ((p[0] / z + cam.ut) / du) - 0.5,
            ((cam.vt - p[1] / z) / dv) - 0.5,
            p[2],
        };
    }
    // ---- tri binning (CSR over tiles) ----
    const ntri = mesh.tri.items.len;
    const counts = try alloc.alloc(u32, ntx * nty);
    defer alloc.free(counts);
    const offsets = try alloc.alloc(u32, ntx * nty + 1);
    defer alloc.free(offsets);
    @memset(counts, 0);
    const tlo = try alloc.alloc([4]i32, ntri); // tx0,ty0,tx1,ty1
    defer alloc.free(tlo);
    for (mesh.tri.items, 0..) |t, ti| {
        const a = sxy[t[0]];
        const b = sxy[t[1]];
        const c = sxy[t[2]];
        if (a[2] < 0.1 or b[2] < 0.1 or c[2] < 0.1) {
            if (st) |s| s.nearclipped += 1;
            tlo[ti] = .{ 1, 1, 0, 0 }; // empty
            continue;
        }
        const x0 = @min(a[0], @min(b[0], c[0])) - 1.0;
        const x1 = @max(a[0], @max(b[0], c[0])) + 1.0;
        const y0 = @min(a[1], @min(b[1], c[1])) - 1.0;
        const y1 = @max(a[1], @max(b[1], c[1])) + 1.0;
        var tx0: i32 = @intFromFloat(@floor(x0 / 32.0));
        var tx1: i32 = @intFromFloat(@floor(x1 / 32.0));
        var ty0: i32 = @intFromFloat(@floor(y0 / 32.0));
        var ty1: i32 = @intFromFloat(@floor(y1 / 32.0));
        tx0 = @max(tx0, 0);
        ty0 = @max(ty0, 0);
        tx1 = @min(tx1, @as(i32, @intCast(ntx)) - 1);
        ty1 = @min(ty1, @as(i32, @intCast(nty)) - 1);
        tlo[ti] = .{ tx0, ty0, tx1, ty1 };
        var yy = ty0;
        while (yy <= ty1) : (yy += 1) {
            var xx = tx0;
            while (xx <= tx1) : (xx += 1) counts[@intCast(yy * @as(i32, @intCast(ntx)) + xx)] += 1;
        }
    }
    offsets[0] = 0;
    for (counts, 0..) |cnt, t| offsets[t + 1] = offsets[t] + cnt;
    const flat = try alloc.alloc(u32, offsets[ntx * nty]);
    defer alloc.free(flat);
    @memset(counts, 0);
    for (mesh.tri.items, 0..) |_, ti| {
        const r = tlo[ti];
        if (r[2] < r[0]) continue;
        var yy = r[1];
        while (yy <= r[3]) : (yy += 1) {
            var xx = r[0];
            while (xx <= r[2]) : (xx += 1) {
                const tt: u32 = @intCast(yy * @as(i32, @intCast(ntx)) + xx);
                flat[offsets[tt] + counts[tt]] = @intCast(ti);
                counts[tt] += 1;
            }
        }
    }
    // ---- raster ----
    @memset(out, .{});
    const rg = RayGen.init(cam);
    var ty: u32 = 0;
    while (ty < nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < ntx) : (tx += 1) {
            const tt = ty * ntx + tx;
            const px0 = tx * q.MOSAIC_TILE;
            const py0 = ty * q.MOSAIC_TILE;
            const npx = @min(q.MOSAIC_TILE, cam.w -| px0);
            const npy = @min(q.MOSAIC_TILE, cam.h -| py0);
            if (npx == 0 or npy == 0) continue;
            const list = flat[offsets[tt]..offsets[tt] + counts[tt]];
            var py: u32 = 0;
            while (py < npy) : (py += 1) {
                const y = py0 + py;
                var gx: u32 = 0;
                while (gx * RastVL < npx) : (gx += 1) {
                    const xb = gx * RastVL;
                    // per-lane best (like renderTileVec): @select merges
                    var best_t: RVF = @splat(std.math.inf(f32));
                    var best_id: @Vector(RastVL, u32) = @splat(q.NO_HIT);
                    var best_nx: RVF = @splat(0.0);
                    var best_ny: RVF = @splat(0.0);
                    var best_nz: RVF = @splat(0.0);
                    for (list) |ti| {
                        if (st) |s| s.tri_visits += 1;
                        const t = mesh.tri.items[ti];
                        // The tessellation winds inconsistently across
                        // kinds, so this is DOUBLE-SIDED: normalize the
                        // winding by swapping the B/C vertex INDICES when
                        // the signed area is negative (coords AND normals
                        // follow the indices), cull only degenerates. The
                        // min-t depth test resolves front vs back — the
                        // image is the same, the cost is honest.
                        const ia = t[0];
                        var ib = t[1];
                        var ic = t[2];
                        var area2 = (sxy[ib][0] - sxy[ia][0]) * (sxy[ic][1] - sxy[ia][1]) - (sxy[ib][1] - sxy[ia][1]) * (sxy[ic][0] - sxy[ia][0]);
                        if (area2 == 0.0) continue;
                        if (area2 < 0.0) {
                            const tmp = ib;
                            ib = ic;
                            ic = tmp;
                            area2 = -area2;
                        }
                        const A = sxy[ia];
                        const B = sxy[ib];
                        const C = sxy[ic];
                        // edge functions at the block origin — pixel
                        // centers sit at INTEGER s (the projection maps
                        // pixel x's center to s = x exactly)
                        const px = @as(f32, @floatFromInt(px0 + xb));
                        const pyy = @as(f32, @floatFromInt(y));
                        const w0_0 = (C[0] - B[0]) * (pyy - B[1]) - (C[1] - B[1]) * (px - B[0]);
                        const w1_0 = (A[0] - C[0]) * (pyy - C[1]) - (A[1] - C[1]) * (px - C[0]);
                        const w2_0 = (B[0] - A[0]) * (pyy - A[1]) - (B[1] - A[1]) * (px - A[0]);
                        const dw0 = -(C[1] - B[1]);
                        const dw1 = -(A[1] - C[1]);
                        const dw2 = -(B[1] - A[1]);
                        var ks: [RastVL]f32 = undefined;
                        for (&ks, 0..) |*kk, ki| kk.* = @floatFromInt(ki);
                        const kv: RVF = ks;
                        const w0v = @as(RVF, @splat(w0_0)) + @as(RVF, @splat(dw0)) * kv;
                        const w1v = @as(RVF, @splat(w1_0)) + @as(RVF, @splat(dw1)) * kv;
                        const w2v = @as(RVF, @splat(w2_0)) + @as(RVF, @splat(dw2)) * kv;
                        const zero: RVF = @splat(0.0);
                        const inside = (w0v >= zero) & (w1v >= zero) & (w2v >= zero);
                        if (st) |s| s.frag_tests += RastVL;
                        if (!@reduce(.Or, inside)) continue;
                        const area2v: RVF = @splat(area2);
                        // HARMONIC depth — the v70.1b validity fix. View z
                        // at a pixel is 1/(sum lambda_i/z_i) with the
                        // perspective-correct barycentrics, NOT screen-
                        // linear z: on a tri spanning 5..25 m the linear
                        // form is off by meters, which corrupted the min-t
                        // pick (back faces winning, normals up to 180 deg
                        // off) and the quality report alike. With
                        // UNNORMALIZED edge weights (sum = area2):
                        //   z = area2 / (w0/z0 + w1/z1 + w2/z2)
                        const iwA: f32 = 1.0 / A[2];
                        const iwB: f32 = 1.0 / B[2];
                        const iwC: f32 = 1.0 / C[2];
                        const iwv = w0v * @as(RVF, @splat(iwA)) + w1v * @as(RVF, @splat(iwB)) + w2v * @as(RVF, @splat(iwC));
                        const tv = area2v / iwv;
                        const better = inside & (tv < best_t);
                        if (!@reduce(.Or, better)) continue;
                        if (st) |s| s.frags += @reduce(.Add, @select(u32, better, @as(@Vector(RastVL, u32), @splat(1)), @as(@Vector(RastVL, u32), @splat(0))));
                        // perspective-correct interpolated normal (iwv is
                        // the shared denominator)
                        const nA = mesh.nrm.items[ia];
                        const nB = mesh.nrm.items[ib];
                        const nC = mesh.nrm.items[ic];
                        var nxv = (w0v * @as(RVF, @splat(iwA * nA[0])) + w1v * @as(RVF, @splat(iwB * nB[0])) + w2v * @as(RVF, @splat(iwC * nC[0]))) / iwv;
                        var nyv = (w0v * @as(RVF, @splat(iwA * nA[1])) + w1v * @as(RVF, @splat(iwB * nB[1])) + w2v * @as(RVF, @splat(iwC * nC[1]))) / iwv;
                        var nzv = (w0v * @as(RVF, @splat(iwA * nA[2])) + w1v * @as(RVF, @splat(iwB * nB[2])) + w2v * @as(RVF, @splat(iwC * nC[2]))) / iwv;
                        const ln = @sqrt(nxv * nxv + nyv * nyv + nzv * nzv);
                        nxv /= ln;
                        nyv /= ln;
                        nzv /= ln;
                        // per-lane min-hit merge (renderTileVec's contract)
                        best_t = @select(f32, better, tv, best_t);
                        best_id = @select(u32, better, @as(@Vector(RastVL, u32), @splat(t[3])), best_id);
                        best_nx = @select(f32, better, nxv, best_nx);
                        best_ny = @select(f32, better, nyv, best_ny);
                        best_nz = @select(f32, better, nzv, best_nz);
                    }
                    // store lanes
                    const bt_arr: [RastVL]f32 = best_t;
                    const bid_arr: [RastVL]u32 = best_id;
                    var bnx_arr: [RastVL]f32 = best_nx;
                    var bny_arr: [RastVL]f32 = best_ny;
                    var bnz_arr: [RastVL]f32 = best_nz;
                    var li: u32 = 0;
                    while (li < RastVL and xb + li < npx) : (li += 1) {
                        const x = px0 + xb + li;
                        const slot = &out[@as(usize, y) * cam.w + x];
                        slot.* = .{ .t = -1.0, .id = q.NO_HIT, .zq = 0 };
                        const bt = bt_arr[li];
                        if (bid_arr[li] != q.NO_HIT) {
                            // two-sided shading: flip the normal toward the
                            // viewer (flat prims like the disc are hit from
                            // either side; MOSAIC's disc normal faces the ray)
                            const rd = rg.dirAt(x, y);
                            if (bnx_arr[li] * rd[0] + bny_arr[li] * rd[1] + bnz_arr[li] * rd[2] > 0.0) {
                                bnx_arr[li] = -bnx_arr[li];
                                bny_arr[li] = -bny_arr[li];
                                bnz_arr[li] = -bnz_arr[li];
                            }
                            slot.t = bt;
                            slot.id = bid_arr[li];
                            slot.zq = @intFromFloat(@floor(bt / q.MOSAIC_EPS));
                            slot.nx = bnx_arr[li];
                            slot.ny = bny_arr[li];
                            slot.nz = bnz_arr[li];
                        }
                    }
                }
            }
        }
    }
    // ---- the shared additive glow pass (id order, same kernel) ----
    var y: u32 = 0;
    while (y < cam.h) : (y += 1) {
        var x: u32 = 0;
        while (x < cam.w) : (x += 1) {
            const d = rg.dirAt(x, y);
            const inv_d2 = 1.0 / vdot(d, d);
            var acc = [4]f32{ 0, 0, 0, 0 };
            glowAllAt(sc, d, inv_d2, &acc);
            const slot = &out[@as(usize, y) * cam.w + x];
            slot.gr = acc[0];
            slot.gg = acc[1];
            slot.gb = acc[2];
            slot.ga = acc[3];
        }
    }
}

// === PART C CONTINUES BELOW (SPLAT / comparator / main) ===
// ---------------------------------------------------------------------------
// ARM: SPLAT — the glow half alone (splat-major vs ray-major + the sort tax)
// ---------------------------------------------------------------------------

const SplatStats = struct {
    visits: u64 = 0, // footprint pixels walked
    splats: u64 = 0,
};

/// MOSAIC's ray-major glow walk, isolated: a glow-only table through the
/// production renderTileVec (binned).
fn glowOnlyRenderMosaic(sc: *Scene, cam: *const q.Camera, fr: *MosaicFrame, out: []q.Hit, st: ?*q.Stats) void {
    var gspecs: [MAXP]q.PrimSpec = undefined;
    var ghot: [MAXP]q.HotRow = undefined;
    var gcold: [MAXP]q.ColdRow = undefined;
    var gprep: [MAXP]q.Prep = undefined;
    var gn: usize = 0;
    var i: usize = 0;
    while (i < sc.n) : (i += 1) {
        if (sc.specs[i].kind != .glow) continue;
        gspecs[gn] = sc.specs[i];
        gn += 1;
    }
    q.buildTable(gspecs[0..gn], ghot[0..gn], gcold[0..gn]) catch @panic("vs: glow table");
    const gtab = q.PrimTable{ .hot = ghot[0..gn], .cold = gcold[0..gn] };
    q.prepFrame(&gtab, .{ 0, 0, 0 }, gprep[0..gn]);
    const ntx = q.tilesX(cam.w);
    const nty = q.tilesY(cam.h);
    var bins = q.Bins{ .counts = fr.counts, .offsets = fr.offsets, .flat = fr.flat };
    // glow-only bins, id-order fill (the product's glow order: all glows
    // are bucket 0, id-stable — same visit order, same sums)
    bins.beginFrame();
    var gid0: u32 = 0;
    while (gid0 < gn) : (gid0 += 1) {
        if (q.binPrim(&gtab, gid0, cam, ntx, nty)) |r| bins.countMark(&r, ntx);
    }
    bins.build() catch @panic("vs: glow bins");
    gid0 = 0;
    while (gid0 < gn) : (gid0 += 1) {
        if (q.binPrim(&gtab, gid0, cam, ntx, nty)) |r| bins.fillMark(@intCast(gid0), &r, ntx);
    }
    @memset(out, .{});
    var ty: u32 = 0;
    while (ty < nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < ntx) : (tx += 1) {
            q.renderTileVec(&gtab, gprep[0..gn], cam, tx, ty, bins.list(ty * ntx + tx), out, st);
        }
    }
}

/// SPLAT-MAJOR accumulation: per splat, project and walk the footprint
/// pixels with the EXACT tangent-cone bound (same math as q.binPrim, at
/// pixel granularity). Same kernel, same values, same per-pixel add order
/// (both loops are id-ascending) — so after the coverage fix the glow
/// channels are BYTE-IDENTICAL to the ray-major walk, which is itself the
/// point: additive emission does not need the sort the blended-splat
/// pipeline pays for.
fn glowOnlyRenderSplat(sc: *Scene, cam: *const q.Camera, out: []q.Hit, st: ?*SplatStats) void {
    const rg = RayGen.init(cam);
    @memset(out, .{});
    var id: u32 = 0;
    while (id < sc.n) : (id += 1) {
        if (sc.cold[id].kind != .glow) continue;
        if (st) |s| s.splats += 1;
        const p = &sc.prep[id];
        const cl = &sc.cold[id];
        const R: f32 = 1.0 / @sqrt(cl.k1); // support radius
        // EXACT tangent-cone footprint (the v70.1b validity fix): the old
        // zc-projection heuristic bbox (center at ocz-R, radius 1.25x+2px)
        // MISSED rim pixels on grazing splats — the reported "kernel-order"
        // diff was actually a coverage artifact (a full kernel value, O(1),
        // not a rounding ulp). This is q.binPrim's math at PIXEL
        // granularity: every direction whose [S_NEAR, S_FAR] segment meets
        // the support sphere lies in the tangent cone (the clamped kernel
        // point is on the ray, and closest-approach <= any ray point), so
        // the cone is a provable superset of the firing set — visiting a
        // cone pixel that does not fire costs one eval, missing a firing
        // pixel is impossible.
        var x0: i32 = 0;
        var x1: i32 = @as(i32, @intCast(cam.w)) - 1;
        var y0: i32 = 0;
        var y1: i32 = @as(i32, @intCast(cam.h)) - 1;
        if (p.oc2 > R * R) { // camera outside the support sphere
            const du = 2.0 * cam.ut / @as(f32, @floatFromInt(cam.w));
            const dv = 2.0 * cam.vt / @as(f32, @floatFromInt(cam.h));
            var u_lo: f32 = -1e30;
            var u_hi: f32 = 1e30;
            var v_lo: f32 = -1e30;
            var v_hi: f32 = 1e30;
            {
                const dxz = @sqrt(p.ocx * p.ocx + p.ocz * p.ocz);
                if (dxz > R) {
                    const th = std.math.atan2(p.ocx, p.ocz);
                    const al = std.math.asin(R / dxz);
                    if (th - al > -1.5704) u_lo = @tan(th - al) * q.MOSAIC_BIN_SLACK - 1e-6;
                    if (th + al < 1.5704) u_hi = @tan(th + al) * q.MOSAIC_BIN_SLACK + 1e-6;
                }
            }
            {
                const dyz = @sqrt(p.ocy * p.ocy + p.ocz * p.ocz);
                if (dyz > R) {
                    const th = std.math.atan2(p.ocy, p.ocz);
                    const al = std.math.asin(R / dyz);
                    if (th - al > -1.5704) v_lo = @tan(th - al) * q.MOSAIC_BIN_SLACK - 1e-6;
                    if (th + al < 1.5704) v_hi = @tan(th + al) * q.MOSAIC_BIN_SLACK + 1e-6;
                }
            }
            // (u, v) box -> pixel box (renderTile's inverse)
            const inv_du = 1.0 / du;
            const inv_dv = 1.0 / dv;
            const xa = ((u_lo + cam.ut) * inv_du - 0.5);
            const xb = ((u_hi + cam.ut) * inv_du - 0.5);
            const ya = ((cam.vt - v_hi) * inv_dv - 0.5);
            const yb = ((cam.vt - v_lo) * inv_dv - 0.5);
            x0 = @max(0, @as(i32, @intFromFloat(@floor(@max(@min(xa, 1e8), -1e8)))));
            x1 = @min(x1, @as(i32, @intFromFloat(@ceil(@max(@min(xb, 1e8), -1e8)))));
            y0 = @max(0, @as(i32, @intFromFloat(@floor(@max(@min(ya, 1e8), -1e8)))));
            y1 = @min(y1, @as(i32, @intFromFloat(@ceil(@max(@min(yb, 1e8), -1e8)))));
            if (x1 < x0 or y1 < y0) continue;
        }
        var yy = y0;
        while (yy <= y1) : (yy += 1) {
            var xx = x0;
            while (xx <= x1) : (xx += 1) {
                const x: u32 = @intCast(xx);
                const y: u32 = @intCast(yy);
                const d = rg.dirAt(x, y);
                const inv_d2 = 1.0 / vdot(d, d);
                if (st) |s| s.visits += 1;
                var acc = [4]f32{ 0, 0, 0, 0 };
                glowKernelAt(sc, id, d, inv_d2, &acc);
                const slot = &out[@as(usize, y) * cam.w + x];
                slot.gr += acc[0];
                slot.gg += acc[1];
                slot.gb += acc[2];
                slot.ga += acc[3];
            }
        }
    }
}

/// LSD radix sort, u32 keys + u32 payloads, 4x8-bit passes. The per-frame
/// sort tax every back-to-front splat pipeline pays.
fn radixSortU32(keys: []u32, vals: []u32, ktmp: []u32, vtmp: []u32) void {
    var shift: u5 = 0;
    var from_keys = keys;
    var from_vals = vals;
    var to_keys = ktmp;
    var to_vals = vtmp;
    var pass: u32 = 0;
    while (pass < 4) : (pass += 1) {
        var count = [_]u32{0} ** 256;
        for (from_keys) |k| count[@intCast((k >> shift) & 0xFF)] += 1;
        var offset: u32 = 0;
        var bucket: u32 = 0;
        while (bucket < 256) : (bucket += 1) {
            const c = count[bucket];
            count[bucket] = offset;
            offset += c;
        }
        for (from_keys, from_vals) |k, v| {
            const b: usize = @intCast((k >> shift) & 0xFF);
            to_keys[count[b]] = k;
            to_vals[count[b]] = v;
            count[b] += 1;
        }
        const tk = from_keys;
        from_keys = to_keys;
        to_keys = tk;
        const tv = from_vals;
        from_vals = to_vals;
        to_vals = tv;
        if (pass < 3) shift += 8;
    }
    // after 4 swaps the sorted data is back in `keys`/`vals`
}

// ---------------------------------------------------------------------------
// quality comparator — every arm vs MOSAIC's exact outputs
// ---------------------------------------------------------------------------

var first_glow_diff_idx: ?usize = null;

const Cmp = struct {
    px: u64 = 0,
    both_same: u64 = 0,
    both_diff: u64 = 0,
    ref_only: u64 = 0,
    got_only: u64 = 0,
    dt_sum: f64 = 0,
    dt_max: f64 = 0,
    ang_sum: f64 = 0,
    ang_max: f64 = 0,
    glow_maxdiff: f64 = 0,
};

fn compareHits(ref: []const q.Hit, got: []const q.Hit) Cmp {
    var c = Cmp{ .px = ref.len };
    var glow_diff_seen = false;
    for (ref, got, 0..) |a, b, i| {
        const a_hit = a.id != q.NO_HIT;
        const b_hit = b.id != q.NO_HIT;
        if (a_hit and b_hit) {
            if (a.id == b.id) {
                c.both_same += 1;
                const dt = @abs(@as(f64, a.t) - @as(f64, b.t));
                c.dt_sum += dt;
                if (dt > c.dt_max) c.dt_max = dt;
                const dot = @min(1.0, @max(-1.0, @as(f64, a.nx) * b.nx + @as(f64, a.ny) * b.ny + @as(f64, a.nz) * b.nz));
                const ang = std.math.acos(dot) * 180.0 / std.math.pi;
                c.ang_sum += ang;
                if (ang > c.ang_max) c.ang_max = ang;
            } else {
                c.both_diff += 1;
            }
        } else if (a_hit) {
            c.ref_only += 1;
        } else if (b_hit) {
            c.got_only += 1;
        }
        const gd = @max(@max(@abs(@as(f64, a.gr) - @as(f64, b.gr)), @abs(@as(f64, a.gg) - @as(f64, b.gg))), @max(@abs(@as(f64, a.gb) - @as(f64, b.gb)), @abs(@as(f64, a.ga) - @as(f64, b.ga))));
        if (gd > c.glow_maxdiff) c.glow_maxdiff = gd;
        if (gd != 0 and !glow_diff_seen) {
            glow_diff_seen = true;
            if (first_glow_diff_idx == null) first_glow_diff_idx = i;
            std.debug.print("  [glow-diff] first at idx {d}: ref gr={x:0>8} got gr={x:0>8} (gd {e})\n", .{ i, @as(u32, @bitCast(a.gr)), @as(u32, @bitCast(b.gr)), gd });
        }
    }
    return c;
}

fn printCmp(name: []const u8, c: *const Cmp) void {
    const same = @as(f64, @floatFromInt(c.both_same));
    std.debug.print("  quality[{s}]: same-id {d:.1}%  id-mismatch {d}  ref-only {d}  got-only {d}  |dt| mean {e} max {e}  ang mean {d:.2} max {d:.2} deg  glow-maxdiff {e}\n", .{
        name,
        100.0 * same / @as(f64, @floatFromInt(@max(c.px, 1))),
        c.both_diff,
        c.ref_only,
        c.got_only,
        if (c.both_same > 0) c.dt_sum / same else 0,
        c.dt_max,
        if (c.both_same > 0) c.ang_sum / same else 0,
        c.ang_max,
        c.glow_maxdiff,
    });
}

// ---------------------------------------------------------------------------
// main — the run matrix
// ---------------------------------------------------------------------------

pub fn main(init: std.process.Init) !void {
    _ = init;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    std.debug.print("== MOSAIC vs THE FIELD (same scenes, same sandbox, best-of-N) ==\n", .{});

    // identical construction order to bench_mosaic_analytic: hero first, then dense
    // (the prng state carries over — same content, byte for byte)
    var hero = heroScene();
    var dense = denseScene();

    try runScene(alloc, "hero48", &hero);
    try runScene(alloc, "dense2048", &dense);
    try splatArm(alloc, &hero, &dense);

    std.debug.print("\nvs-bench done.\n", .{});
}

fn runScene(alloc: std.mem.Allocator, name: []const u8, sc: *Scene) !void {
    std.debug.print("\n================ scene {s} ({d} prims) ================\n", .{ name, sc.n });

    const resos = [_][2]u32{ .{ 640, 360 }, .{ 1920, 1080 } };
    for (&resos) |res| {
        const cam = q.Camera{ .w = res[0], .h = res[1], .ut = 1.0, .vt = @as(f32, @floatFromInt(res[1])) / @as(f32, @floatFromInt(res[0])) };
        const px: f64 = @floatFromInt(cam.w * cam.h);
        const ntx = q.tilesX(cam.w);
        const nty = q.tilesY(cam.h);
        std.debug.print("\n--- {s} @ {d}x{d} ---\n", .{ name, cam.w, cam.h });

        const out_q = try alloc.alloc(q.Hit, cam.w * cam.h);
        var fr = try mosaicAllocFrame(alloc, &cam, sc.n);

        // ---- MOSAIC (reference) ----
        {
            var st = q.Stats{};
            mosaicRender(alloc, sc, &cam, &fr, out_q, &st); // ONE untimed run: stats + quality reference
            const ns = timeBestNs(mosaicRender, .{ alloc, sc, &cam, &fr, out_q, null }, if (res[1] > 720) 3 else 5);
            const bins_bytes = (fr.offsets[ntx * nty] * 2) + (ntx * nty * 2) + ((ntx * nty + 1) * 4);
            std.debug.print("MOSAIC        {d:>9.3} ms   visited/px {d:.1}  rejects {d:.0}%  hits/px {d:.2}  glow-adds/px {d:.2}\n", .{
                msf(ns),
                @as(f64, @floatFromInt(st.visited)) / px,
                100.0 * @as(f64, @floatFromInt(st.rejected)) / @as(f64, @floatFromInt(@max(st.visited, 1))),
                @as(f64, @floatFromInt(st.solid_hits)) / px,
                @as(f64, @floatFromInt(st.glow_adds)) / px,
            });
            std.debug.print("  memory: table {d} B + prep/frame {d} B + bins(content) {d} B + out {d} B\n", .{
                sc.n * (16 + 48),
                sc.n * @sizeOf(q.Prep),
                bins_bytes,
                cam.w * cam.h * @sizeOf(q.Hit),
            });
        }

        // ---- SDF naive (whole field per step) ----
        {
            const ss = SdfScene.from(sc);
            if (sc.n <= 64) {
                var st = SdfStats{};
                const cmp_buf = try alloc.alloc(q.Hit, cam.w * cam.h);
                sdfRenderNaive(sc, &ss, &cam, cmp_buf, &st); // stats + quality
                const ns = timeBestNs(sdfRenderNaive, .{ sc, &ss, &cam, cmp_buf, null }, 3);
                const c = compareHits(out_q, cmp_buf);
                std.debug.print("SDF-N        {d:>9.3} ms   steps/px {d:.1}  evals/px {d:.0}  ({d} of {d} prims marchable; paraboloid/hyperboloid/disc dropped)\n", .{
                    msf(ns),
                    @as(f64, @floatFromInt(st.steps)) / px,
                    @as(f64, @floatFromInt(st.evals)) / px,
                    ss.n,
                    sc.n,
                });
                printCmp("SDF-N", &c);
            } else {
                const cam2 = q.Camera{ .w = 320, .h = 180, .ut = 1.0, .vt = 0.5625 };
                const px2: f64 = @floatFromInt(cam2.w * cam2.h);
                var st = SdfStats{};
                const buf2 = try alloc.alloc(q.Hit, cam2.w * cam2.h);
                const ref2 = try alloc.alloc(q.Hit, cam2.w * cam2.h);
                var fr2 = try mosaicAllocFrame(alloc, &cam2, sc.n);
                mosaicRender(alloc, sc, &cam2, &fr2, ref2, null);
                sdfRenderNaive(sc, &ss, &cam2, buf2, &st); // stats + quality
                const ns = timeBestNs(sdfRenderNaive, .{ sc, &ss, &cam2, buf2, null }, 1);
                const c = compareHits(ref2, buf2);
                std.debug.print("SDF-N        {d:>9.3} ms   @(320x180, single run)  steps/px {d:.1}  evals/px {d:.0}  ({d}/{d} marchable)\n", .{
                    msf(ns),
                    @as(f64, @floatFromInt(st.steps)) / px2,
                    @as(f64, @floatFromInt(st.evals)) / px2,
                    ss.n,
                    sc.n,
                });
                printCmp("SDF-N", &c);
            }
        }

        // ---- SDF binned (the optimized march) ----
        {
            const ss = SdfScene.from(sc);
            var sspecs: [MAXP]q.PrimSpec = undefined;
            var shot: [MAXP]q.HotRow = undefined;
            var scold: [MAXP]q.ColdRow = undefined;
            var sn: usize = 0;
            var i: usize = 0;
            while (i < sc.n) : (i += 1) {
                switch (sc.specs[i].kind) {
                    .ellipsoid, .cylinder, .cone, .box => {
                        sspecs[sn] = sc.specs[i];
                        sn += 1;
                    },
                    else => {},
                }
            }
            if (sn > 0) {
                try q.buildTable(sspecs[0..sn], shot[0..sn], scold[0..sn]);
                const stab = q.PrimTable{ .hot = shot[0..sn], .cold = scold[0..sn] };
                const counts = try alloc.alloc(u16, ntx * nty);
                const offsets = try alloc.alloc(u32, ntx * nty + 1);
                const flat = try alloc.alloc(u16, ntx * nty * @min(sn, q.MOSAIC_MAX_LIST));
                var bins = q.Bins{ .counts = counts, .offsets = offsets, .flat = flat };
                // list-restriction bins for the march: order is
                // irrelevant to the SDF arm (it walks candidates)
                bins.beginFrame();
                var sid: u32 = 0;
                while (sid < sn) : (sid += 1) {
                    if (q.binPrim(&stab, sid, &cam, ntx, nty)) |r| bins.countMark(&r, ntx);
                }
                try bins.build();
                sid = 0;
                while (sid < sn) : (sid += 1) {
                    if (q.binPrim(&stab, sid, &cam, ntx, nty)) |r| bins.fillMark(@intCast(sid), &r, ntx);
                }
                var st = SdfStats{};
                const buf = try alloc.alloc(q.Hit, cam.w * cam.h);
                sdfRenderBinned(sc, &ss, &cam, buf, &st, &bins, ntx, nty); // stats + quality
                const ns = timeBestNs(sdfRenderBinned, .{ sc, &ss, &cam, buf, null, &bins, ntx, nty }, if (sc.n <= 64) 3 else 2);
                const c = compareHits(out_q, buf);
                std.debug.print("SDF-B        {d:>9.3} ms   steps/px {d:.1}  evals/px {d:.0}  (list-restricted march)\n", .{
                    msf(ns),
                    @as(f64, @floatFromInt(st.steps)) / px,
                    @as(f64, @floatFromInt(st.evals)) / px,
                });
                printCmp("SDF-B", &c);
            }
        }

        // ---- DDA 64 / 128 ----
        {
            var grid = try DdaGrid.create(alloc, 64);
            const t0 = nowNs();
            grid.build(sc);
            const build_ns = nowNs() - t0;
            var st = DdaStats{};
            const buf = try alloc.alloc(q.Hit, cam.w * cam.h);
            ddaRender(sc, &grid, &cam, buf, &st); // stats + quality
            const ns = timeBestNs(ddaRender, .{ sc, &grid, &cam, buf, null }, if (sc.n <= 64) 3 else 2);
            const c = compareHits(out_q, buf);
            std.debug.print("DDA-64       {d:>9.3} ms   (field build {d:.3} ms/frame)  steps/px {d:.1}  refines/px {d:.2}\n", .{
                msf(ns),
                msf(build_ns),
                @as(f64, @floatFromInt(st.steps)) / px,
                @as(f64, @floatFromInt(st.refines)) / px,
            });
            std.debug.print("  memory: grid {d} B ({d} voxels set of {d}) + build scratch {d} B + table {d} B\n", .{
                64 * 64 * 64 * 2,
                grid.n_set,
                64 * 64 * 64,
                64 * 64 * 64 * 4,
                sc.n * (16 + 48),
            });
            printCmp("DDA-64", &c);
        }
        {
            var grid = try DdaGrid.create(alloc, 128);
            const t0 = nowNs();
            grid.build(sc);
            const build_ns = nowNs() - t0;
            var st = DdaStats{};
            const buf = try alloc.alloc(q.Hit, cam.w * cam.h);
            ddaRender(sc, &grid, &cam, buf, &st); // stats + quality
            const ns = timeBestNs(ddaRender, .{ sc, &grid, &cam, buf, null }, if (sc.n <= 64) 3 else 2);
            const c = compareHits(out_q, buf);
            std.debug.print("DDA-128      {d:>9.3} ms   (field build {d:.3} ms/frame)  steps/px {d:.1}  refines/px {d:.2}\n", .{
                msf(ns),
                msf(build_ns),
                @as(f64, @floatFromInt(st.steps)) / px,
                @as(f64, @floatFromInt(st.refines)) / px,
            });
            std.debug.print("  memory: grid {d} B ({d} voxels set of {d}) + build scratch {d} B + table {d} B\n", .{
                128 * 128 * 128 * 2,
                grid.n_set,
                128 * 128 * 128,
                128 * 128 * 128 * 4,
                sc.n * (16 + 48),
            });
            printCmp("DDA-128", &c);
        }

        // ---- MESH raster ----
        {
            var mesh = Mesh.init(alloc);
            try mesh.buildFrom(sc);
            var st = RasterStats{};
            const buf = try alloc.alloc(q.Hit, cam.w * cam.h);
            try meshRender(alloc, sc, &mesh, &cam, buf, &st); // stats + quality
            const ns = timeBestNs(meshRender, .{ alloc, sc, &mesh, &cam, buf, null }, if (sc.n <= 64) 3 else 2);
            const c = compareHits(out_q, buf);
            std.debug.print("MESH         {d:>9.3} ms   tris/px {d:.1}  frags/px {d:.2}  ({d} verts, {d} tris, near-clipped {d})\n", .{
                msf(ns),
                @as(f64, @floatFromInt(st.tri_visits)) / px,
                @as(f64, @floatFromInt(st.frags)) / px,
                mesh.pos.items.len,
                mesh.tri.items.len,
                st.nearclipped,
            });
            std.debug.print("  memory: static {d} B (verts 24B x {d} + tris 16B x {d}) + frame 24B/vert {d} B\n", .{
                mesh.pos.items.len * 24 + mesh.tri.items.len * 16,
                mesh.pos.items.len,
                mesh.tri.items.len,
                mesh.pos.items.len * 24,
            });
            printCmp("MESH", &c);
            // per-kind normal-error breakdown (the ang-mean autopsy)
            {
                var ang_sum_k: [8]f64 = .{0} ** 8;
                var ang_n_k: [8]u64 = .{0} ** 8;
                var ang_max_k: [8]f64 = .{0} ** 8;
                for (out_q, buf) |a, b| {
                    if (a.id != q.NO_HIT and b.id != q.NO_HIT and a.id == b.id) {
                        const dot = @min(1.0, @max(-1.0, @as(f64, a.nx) * b.nx + @as(f64, a.ny) * b.ny + @as(f64, a.nz) * b.nz));
                        const ang = std.math.acos(dot) * 180.0 / std.math.pi;
                        const k: usize = @intFromEnum(sc.specs[a.id].kind);
                        ang_sum_k[k] += ang;
                        ang_n_k[k] += 1;
                        if (ang > ang_max_k[k]) ang_max_k[k] = ang;
                    }
                }
                const kn = [_][]const u8{ "ellipsoid", "cylinder", "cone", "parabol", "hyperbl", "box", "disc", "glow" };
                var k: usize = 0;
                while (k < 8) : (k += 1) {
                    if (ang_n_k[k] > 0) std.debug.print("    ang[{s}] n={d} mean={d:.2} max={d:.2}\n", .{ kn[k], ang_n_k[k], ang_sum_k[k] / @as(f64, @floatFromInt(ang_n_k[k])), ang_max_k[k] });
                }
            }
        }

        // glow autopsy: if any arm reported a glow diff, find the missing
        // contributor at the recorded pixel (bins walk vs all-glows walk)
        if (first_glow_diff_idx) |gi| {
            const gx: u32 = @intCast(gi % cam.w);
            const gy: u32 = @intCast(gi / cam.w);
            const tile = (gy / q.MOSAIC_TILE) * ntx + (gx / q.MOSAIC_TILE);
            const rg = RayGen.init(&cam);
            const d = rg.dirAt(gx, gy);
            const inv_d2 = 1.0 / vdot(d, d);
            const fr2 = try mosaicAllocFrame(alloc, &cam, sc.n);
            var bins_a = q.Bins{ .counts = fr2.counts, .offsets = fr2.offsets, .flat = fr2.flat };
            var plan_a = try q.planFrame(alloc, &sc.table(), sc.prep[0..sc.n], &cam, .{ 0, 0, 0 });
            defer q.freePlan(alloc, &plan_a);
            try q.buildBinsPlanned(&plan_a, &cam, &bins_a);
            const list = bins_a.list(tile);
            std.debug.print("  [autopsy] px ({d},{d}) tile {d} list len {d}\n", .{ gx, gy, tile, list.len });
            var gid: u32 = 0;
            while (gid < sc.n) : (gid += 1) {
                if (sc.cold[gid].kind != .glow) continue;
                var acc = [4]f32{ 0, 0, 0, 0 };
                glowKernelAt(sc, gid, d, inv_d2, &acc);
                if (acc[0] > 0) {
                    var in_list = false;
                    for (list) |e| {
                        if (e == gid) in_list = true;
                    }
                    if (!in_list) {
                        const one_hot = [_]q.HotRow{sc.hot[gid]};
                        const one_cold = [_]q.ColdRow{sc.cold[gid]};
                        const one_tab = q.PrimTable{ .hot = one_hot[0..], .cold = one_cold[0..] };
                        const rng = q.binPrim(&one_tab, 0, &cam, ntx, nty);
                        std.debug.print("    MISSING glow {d}: term {e:.9}  c=({d:.6},{d:.6},{d:.6}) rb={d:.6}", .{ gid, acc[0], sc.hot[gid].cx, sc.hot[gid].cy, sc.hot[gid].cz, sc.hot[gid].rb });
                        if (rng) |r| {
                            std.debug.print("  range tx {d}..{d} ty {d}..{d} (px tile {d},{d})\n", .{ r.tx0, r.tx1, r.ty0, r.ty1, gx / q.MOSAIC_TILE, gy / q.MOSAIC_TILE });
                        } else {
                            std.debug.print("  range NULL\n", .{});
                        }
                    }
                }
            }
            first_glow_diff_idx = null;
        }
    }
}

fn splatArm(alloc: std.mem.Allocator, hero: *Scene, dense: *Scene) !void {
    std.debug.print("\n================ SPLAT arm (glow half; ray-major vs splat-major + sort tax) ================\n", .{});
    {
        try splatOne(alloc, "hero48", hero);
        try splatOne(alloc, "dense2048", dense);
    }

    std.debug.print("\n--- radix sort tax (u32 key + u32 payload, 4x8-bit LSD) ---\n", .{});
    const sizes = [_]usize{ 256, 4096, 65536 };
    for (sizes) |N| {
        const keys = try alloc.alloc(u32, N);
        const vals = try alloc.alloc(u32, N);
        const kt = try alloc.alloc(u32, N);
        const vt = try alloc.alloc(u32, N);
        var rs: u32 = 0xABCD1234;
        var i: usize = 0;
        while (i < N) : (i += 1) {
            rs ^= rs << 13;
            rs ^= rs >> 17;
            rs ^= rs << 5;
            var f: f32 = @as(f32, @floatFromInt(rs & 0xFFFF)) / 65536.0 * 50.0;
            if (f == 0.0) f = 0.5;
            const bits: u32 = @bitCast(f);
            keys[i] = bits ^ (if (bits >> 31 != 0) @as(u32, 0xFFFFFFFF) else @as(u32, 0x80000000));
            vals[i] = @intCast(i);
        }
        const ns = timeBestNs(radixSortU32, .{ keys, vals, kt, vt }, 7);
        std.debug.print("  N = {d:>6}: {d:>9.1} us/frame  ({d:.1} ns/splat)\n", .{ N, @as(f64, @floatFromInt(ns)) / 1e3, @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(N)) });
    }
}

fn splatOne(alloc: std.mem.Allocator, sname: []const u8, sc: *Scene) !void {
    const cam = q.Camera{ .w = 640, .h = 360, .ut = 1.0, .vt = 0.5625 };
    var n_glow: usize = 0;
    var id: usize = 0;
    while (id < sc.n) : (id += 1) {
        if (sc.cold[id].kind == .glow) n_glow += 1;
    }
    std.debug.print("\n--- {s}: {d} glows @ 640x360 ---\n", .{ sname, n_glow });

    const out_a = try alloc.alloc(q.Hit, cam.w * cam.h);
    const out_b = try alloc.alloc(q.Hit, cam.w * cam.h);
    var fr = try mosaicAllocFrame(alloc, &cam, sc.n);

    var stq = q.Stats{};
    glowOnlyRenderMosaic(sc, &cam, &fr, out_a, &stq); // stats + compare data
    const ns_q = timeBestNs(glowOnlyRenderMosaic, .{ sc, &cam, &fr, out_a, null }, 5);
    var sts = SplatStats{};
    glowOnlyRenderSplat(sc, &cam, out_b, &sts); // stats + compare data
    const ns_s = timeBestNs(glowOnlyRenderSplat, .{ sc, &cam, out_b, null }, 5);
    var maxd: f64 = 0;
    var diff_px: usize = 0;
    var diff_cnt: u32 = 0;
    for (out_a, out_b, 0..) |a, b, i| {
        const gd = @max(@max(@abs(@as(f64, a.gr) - @as(f64, b.gr)), @abs(@as(f64, a.gg) - @as(f64, b.gg))), @max(@abs(@as(f64, a.gb) - @as(f64, b.gb)), @abs(@as(f64, a.ga) - @as(f64, b.ga))));
        if (gd > maxd) maxd = gd;
        if (gd != 0) {
            diff_cnt += 1;
            if (diff_cnt == 1) {
                diff_px = i;
                const x: u32 = @intCast(i % cam.w);
                const y: u32 = @intCast(i / cam.w);
                std.debug.print("  [first diff] px ({d},{d})  gr a={x:0>8} b={x:0>8}  gg a={x:0>8} b={x:0>8}  gb a={x:0>8} b={x:0>8}  ga a={x:0>8} b={x:0>8}\n", .{
                    x, y,
                    @as(u32, @bitCast(a.gr)), @as(u32, @bitCast(b.gr)),
                    @as(u32, @bitCast(a.gg)), @as(u32, @bitCast(b.gg)),
                    @as(u32, @bitCast(a.gb)), @as(u32, @bitCast(b.gb)),
                    @as(u32, @bitCast(a.ga)), @as(u32, @bitCast(b.ga)),
                });
                // which glows fire here (id order) — the add sequence
                const rg = RayGen.init(&cam);
                const d = rg.dirAt(x, y);
                const inv_d2 = 1.0 / vdot(d, d);
                var gid: u32 = 0;
                while (gid < sc.n) : (gid += 1) {
                    if (sc.cold[gid].kind != .glow) continue;
                    var acc = [4]f32{ 0, 0, 0, 0 };
                    glowKernelAt(sc, gid, d, inv_d2, &acc);
                    if (acc[0] > 0) std.debug.print("    glow {d}: a*r={d:.9} (rgba {x:0>8})\n", .{ gid, acc[0], sc.cold[gid].rgba });
                }
                // the autopsy for the missing-term glow: binPrim's range
                {
                    const ntx640 = q.tilesX(640);
                    const nty640 = q.tilesY(360);
                    const one_hot = [_]q.HotRow{sc.hot[886]};
                    const one_cold = [_]q.ColdRow{sc.cold[886]};
                    const one_tab = q.PrimTable{ .hot = one_hot[0..], .cold = one_cold[0..] };
                    const rng = q.binPrim(&one_tab, 0, &cam, ntx640, nty640);
                    std.debug.print("    glow 886 hot c=({d:.6},{d:.6},{d:.6}) rb={d:.6}  px tile=({d},{d})  binPrim range: ", .{
                        sc.hot[886].cx, sc.hot[886].cy, sc.hot[886].cz, sc.hot[886].rb,
                        x / q.MOSAIC_TILE, y / q.MOSAIC_TILE,
                    });
                    if (rng) |r| {
                        std.debug.print("tx {d}..{d} ty {d}..{d}\n", .{ r.tx0, r.tx1, r.ty0, r.ty1 });
                    } else {
                        std.debug.print("NULL (rejected!)\n", .{});
                    }
                }
            }
        }
    }
    if (diff_cnt > 0) std.debug.print("  [diff census] {d} pixels differ of {d}\n", .{ diff_cnt, out_a.len });
    std.debug.print("MOSAIC glow (ray-major, binned): {d:.3} ms   glow-adds/px {d:.2}\n", .{
        msf(ns_q),
        @as(f64, @floatFromInt(stq.glow_adds)) / (640.0 * 360.0),
    });
    std.debug.print("SPLAT (splat-major, footprints): {d:.3} ms   footprint visits/px {d:.1}  kernel-order maxdiff {e}\n", .{
        msf(ns_s),
        @as(f64, @floatFromInt(sts.visits)) / (640.0 * 360.0),
        maxd,
    });
    std.debug.print("  memory: MOSAIC glow rides the shared prim row (hot 16B + cold 48B); dedicated splat = pos3+sigma+R+rgba = 24 B/splat ({d} B here) + sort scratch 8 B/splat\n", .{n_glow * 24});
}
