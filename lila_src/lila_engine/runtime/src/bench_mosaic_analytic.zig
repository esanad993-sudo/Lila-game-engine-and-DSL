//! ============================================================================
//! bench_mosaic_analytic.zig — v72 MOSAIC measurement harness (the AWF bench slot).
//! ============================================================================
//!
//! WHAT IT MEASURES (one run, printed as a ledger):
//!   * frame render time  — planFrame + prepFrame + all tiles, median of N
//!                          runs, at 640x360 and 1920x1080, for the hero
//!                          scene (48 prims incl. capsules), the dense
//!                          scene (2048 = the 2K cap, uniform random, all
//!                          9 kinds) and the corridor scene (24 oblong
//!                          boxes — the hull-binning showcase)
//!   * ns/prim-pixel      — the honest unit: stats.visited / pixels / ns
//!   * reject + skip     — rejects and front-to-back skips / visited
//!   * A/B vs unbinned    — the same frame with every prim visited at every
//!                          pixel (the binning speedup, measured not claimed)
//!   * A/B id order       — the v71 fill order (pure id) vs the v72 planned
//!                          near-first draw order — the early-Z win
//!   * A/B sphere bound   — the v71 bounding-sphere bin vs the v72
//!                          per-kind bound (hull for boxes) on the corridor
//!   * the memory ledger  — table + prep + plan + bins bytes at both scales
//!   * PPM eyeball        — hero640.ppm (P6): lambert-shaded solids + the
//!                          additive glow, plus pixel probes pinned to the
//!                          scene construction
//!
//! FOR THE RECORD (what AWF measured on this class of machine, from the
//! retired docs): refine 4.0 ms + trace/walk ~2 ms per 1080p hero frame
//! (12-iteration bisection over the canonical field, 11.6 cyc/lane AVX2),
//! resident 80 KB + ~51 KB/worker frontier scratch. MOSAIC's targets: one
//! closed-form solve per (pixel, prim), no frontier, no arena.
//!
//! Build: zig build-exe src/bench_mosaic_analytic.zig -O ReleaseFast -lc
//! Run:   ./bench_mosaic_analytic            (writes hero640.ppm next to cwd)

const std = @import("std");
const q = @import("mosaic.zig");
const present = @import("present.zig");

var prng: u32 = 0x12345678;
fn rnd() f32 {
    prng ^= prng << 13;
    prng ^= prng >> 17;
    prng ^= prng << 5;
    return @as(f32, @floatFromInt(prng & 0xFFFF)) / 65536.0;
}

const Scene = struct {
    specs: [q.MOSAIC_MAX_PRIMS]q.PrimSpec = undefined,
    n: usize = 0,
    hot: [q.MOSAIC_MAX_PRIMS]q.HotRow = undefined,
    cold: [q.MOSAIC_MAX_PRIMS]q.ColdRow = undefined,
    prep: [q.MOSAIC_MAX_PRIMS]q.Prep = undefined,

    fn table(self: *Scene) q.PrimTable {
        return .{ .hot = self.hot[0..self.n], .cold = self.cold[0..self.n] };
    }

    fn build(self: *Scene) void {
        q.buildTable(self.specs[0..self.n], self.hot[0..self.n], self.cold[0..self.n]) catch @panic("bench scene: bad spec");
    }
};

fn heroScene() Scene {
    // 48 prims, mixed kinds, arranged as a readable "hero" corridor:
    // rows of columns (cylinders + v72 CAPSULES — pillars with rounded
    // caps), a dish (paraboloid), planets (ellipsoids), crates (boxes),
    // rings (cones), a hyperboloid pylon, flat signs (discs) and two
    // glows.
    var sc = Scene{};
    var i: usize = 0;
    // 12 pillars as two colonnades: even = cylinder, odd = capsule (the
    // limb primitive doubles as a rounded pillar — same visual role)
    var k: u32 = 0;
    while (k < 12) : (k += 1) {
        const side: f32 = if (k % 2 == 0) -1 else 1;
        const rad = 0.28;
        sc.specs[i] = if (k % 3 == 1) .{
            .cx = side * (2.0 + 0.35 * @as(f32, @floatFromInt(k / 2))),
            .cy = -1.2 + 0.35 * @as(f32, @floatFromInt(k % 3)),
            .cz = 4.0 + 1.6 * @as(f32, @floatFromInt(k)),
            .kind = .capsule,
            .a = rad,
            .b = rad,
            .z0 = -1.4,
            .z1 = 1.4,
            .token = 1,
            .rgba = 0x7FA8C8FF,
        } else .{
            .cx = side * (2.0 + 0.35 * @as(f32, @floatFromInt(k / 2))),
            .cy = -1.2 + 0.35 * @as(f32, @floatFromInt(k % 3)),
            .cz = 4.0 + 1.6 * @as(f32, @floatFromInt(k)),
            .kind = .cylinder,
            .a = rad,
            .b = rad,
            .z0 = -1.4,
            .z1 = 1.4,
            .token = 1,
            .rgba = 0x7FA8C8FF,
        };
        i += 1;
    }
    // 10 ellipsoids (planets) scattered deep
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
    // 8 cones (rings/beacons)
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
    // 6 boxes (crates)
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
    // 4 paraboloids (dishes) + 4 hyperboloids (pylons), rotated to face
    // the corridor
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
            .qw = 0, // mouth toward camera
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
            .qw = 0.7071, // sideways
            .token = 6,
            .rgba = 0xA8A8C8FF,
        };
        i += 1;
    }
    // 2 discs (signs) + 2 glows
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

/// v85 PRESENT's art-directed cart — the quality-proof scene the PPM
/// eyeball renders. A readable corridor: a ground disc that CATCHES the
/// penumbrae, vertical columns (the capsule/cylinder axis rotated 90
/// about X so local z runs along world y), floating orbs with drop
/// shadows, crates, one warm sun glow + one faint cool fill — every
/// element placed to exercise a presentation feature. All literals: the
/// scene is itself deterministic.
fn presentScene() Scene {
    var sc = Scene{};
    var i: usize = 0;
    // the ground: a 14-radius disc at y = -2.2 (local z -> world y via
    // the 90-degree X quarter-turn; the disc plane is double-sided in
    // the trace, so the side facing the camera shades)
    sc.specs[i] = .{ .cx = 0, .cy = -2.2, .cz = 14.0, .kind = .disc, .a = 14.0, .b = 14.0, .z0 = 0, .qx = 0.7071, .qy = 0, .qz = 0, .qw = 0.7071, .token = 9, .rgba = 0x2E2B26FF };
    i += 1;
    // the colonnade: 8 vertical pillars (left cylinders, right
    // capsules), floor to above center line
    var k: u32 = 0;
    while (k < 4) : (k += 1) {
        const z: f32 = 4.5 + 2.7 * @as(f32, @floatFromInt(k));
        sc.specs[i] = .{ .cx = -1.9, .cy = -0.7, .cz = z, .kind = .cylinder, .a = 0.30, .b = 0.30, .z0 = -1.5, .z1 = 1.5, .qx = 0.7071, .qy = 0, .qz = 0, .qw = 0.7071, .token = 1, .rgba = 0x8FA8BCFF };
        i += 1;
        sc.specs[i] = .{ .cx = 1.9, .cy = -0.7, .cz = z, .kind = .capsule, .a = 0.30, .b = 0.30, .z0 = -1.5, .z1 = 1.5, .qx = 0.7071, .qy = 0, .qz = 0, .qw = 0.7071, .token = 1, .rgba = 0x9FB4C8FF };
        i += 1;
    }
    // three floating orbs (hero pickups) — drop shadows on the floor;
    // the teal orb LIVES inside the cool glow, the gold inside the warm
    sc.specs[i] = .{ .cx = -1.70, .cy = 0.20, .cz = 7.8, .kind = .ellipsoid, .a = 0.55, .b = 0.55, .c = 0.55, .token = 2, .rgba = 0x64C8C8FF };
    i += 1;
    sc.specs[i] = .{ .cx = -1.05, .cy = 1.15, .cz = 11.0, .kind = .ellipsoid, .a = 0.80, .b = 0.80, .c = 0.80, .token = 2, .rgba = 0xE0B050FF };
    i += 1;
    sc.specs[i] = .{ .cx = 0.95, .cy = -0.35, .cz = 15.5, .kind = .ellipsoid, .a = 0.50, .b = 0.50, .c = 0.50, .token = 2, .rgba = 0xE07860FF };
    i += 1;
    // two crates, one rotated a third of a turn about Y
    sc.specs[i] = .{ .cx = -1.15, .cy = -1.60, .cz = 7.0, .kind = .box, .a = 0.70, .b = 0.70, .c = 0.70, .qx = 0, .qy = 0.28, .qz = 0, .qw = 0.96, .token = 4, .rgba = 0xB08A50FF };
    i += 1;
    sc.specs[i] = .{ .cx = 1.10, .cy = -1.70, .cz = 9.5, .kind = .box, .a = 0.50, .b = 0.50, .c = 0.50, .token = 4, .rgba = 0xC09A5AFF };
    i += 1;
    // one tall capsule beacon down-corridor (the vanishing marker)
    sc.specs[i] = .{ .cx = 0, .cy = -0.2, .cz = 24.0, .kind = .capsule, .a = 0.22, .b = 0.22, .z0 = -2.0, .z1 = 2.0, .qx = 0.7071, .qy = 0, .qz = 0, .qw = 0.7071, .token = 1, .rgba = 0xB8C8D8FF };
    i += 1;
    // the glows: co-located with their orbs (a halo EMANATES from its
    // source — the v85 "background lightbox" lesson); warm sun-kiss on
    // the gold orb, cool corridor-mouth glow housing the teal orb, and
    // a small coral pickup-glow on the pink orb
    sc.specs[i] = .{ .cx = -1.05, .cy = 1.15, .cz = 11.0, .kind = .glow, .a = 0.9, .c = 1.9, .rgba = 0xFFB06066 };
    i += 1;
    sc.specs[i] = .{ .cx = -1.70, .cy = 0.20, .cz = 7.8, .kind = .glow, .a = 1.1, .c = 2.3, .rgba = 0x4090D088 };
    i += 1;
    sc.specs[i] = .{ .cx = 0.95, .cy = -0.35, .cz = 15.5, .kind = .glow, .a = 0.8, .c = 1.8, .rgba = 0xE0786066 };
    i += 1;
    sc.n = i;
    sc.build();
    return sc;
}

fn denseScene() Scene {
    // the 2K cap, uniform random — the stress corner. v72: all NINE
    // kinds (the capsule forces its circular cross-section, a == b).
    var sc = Scene{};
    var i: usize = 0;
    while (i < q.MOSAIC_MAX_PRIMS) : (i += 1) {
        const kk: u8 = @intFromFloat(rnd() * 9.0);
        const kind: q.Kind = @enumFromInt(kk % 9);
        const a = 0.15 + rnd() * 0.7;
        sc.specs[i] = .{
            .cx = (rnd() - 0.5) * 12.0,
            .cy = (rnd() - 0.5) * 6.0,
            .cz = 2.0 + rnd() * 28.0,
            .kind = kind,
            .a = a,
            .b = if (kind == .capsule) a else 0.15 + rnd() * 0.7,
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
    sc.n = q.MOSAIC_MAX_PRIMS;
    sc.build();
    return sc;
}

/// v72: the corridor — 16 oblong boxes (walls/beams, the architectural
/// primitive the hull bound exists for) + 4 capsule pipes + 2 discs +
/// 2 glows. The bounding-sphere binning is ~1.7x too fat in angle on
/// every axis for these; the projected-corner hull hugs the slivers.
fn corridorScene() Scene {
    var sc = Scene{};
    var i: usize = 0;
    // 8 floor beams: long in z, thin in x/y (run AWAY from the camera —
    // the end-on case where the sphere cone is fattest vs the hull)
    var k: u32 = 0;
    while (k < 8) : (k += 1) {
        const side: f32 = if (k % 2 == 0) -1 else 1;
        sc.specs[i] = .{
            .cx = side * (0.7 + 0.55 * @as(f32, @floatFromInt(k / 2))),
            .cy = -1.7 + 0.05 * @as(f32, @floatFromInt(k)),
            .cz = 12.0 + 0.4 * @as(f32, @floatFromInt(k)),
            .kind = .box,
            .a = 0.18,
            .b = 0.14,
            .c = 8.0,
            .token = 4,
            .rgba = 0x8FC87FFF,
        };
        i += 1;
    }
    // 4 side walls: long in x, at the frame edges (the side-on case)
    k = 0;
    while (k < 4) : (k += 1) {
        const side: f32 = if (k % 2 == 0) -1 else 1;
        sc.specs[i] = .{
            .cx = side * 4.2,
            .cy = -0.5 + 0.9 * @as(f32, @floatFromInt(k / 2)),
            .cz = 7.0 + 3.0 * @as(f32, @floatFromInt(k)),
            .kind = .box,
            .a = 7.0,
            .b = 0.5,
            .c = 0.5,
            .qx = 0,
            .qy = 0,
            .qz = 0.1 * @as(f32, @floatFromInt(k)),
            .qw = 0.995,
            .token = 4,
            .rgba = 0x7FA8C8FF,
        };
        i += 1;
    }
    // 4 header beams: long in x, up high
    k = 0;
    while (k < 4) : (k += 1) {
        sc.specs[i] = .{
            .cx = (rnd() - 0.5) * 2.0,
            .cy = 1.9,
            .cz = 5.0 + 4.0 * @as(f32, @floatFromInt(k)),
            .kind = .box,
            .a = 5.0,
            .b = 0.16,
            .c = 0.2,
            .token = 4,
            .rgba = 0xC8A87FFF,
        };
        i += 1;
    }
    // 4 capsule pipes crossing overhead
    k = 0;
    while (k < 4) : (k += 1) {
        sc.specs[i] = .{
            .cx = 0,
            .cy = 1.45 - 0.1 * @as(f32, @floatFromInt(k)),
            .cz = 4.5 + 2.5 * @as(f32, @floatFromInt(k)),
            .kind = .capsule,
            .a = 0.14,
            .b = 0.14,
            .z0 = -4.5,
            .z1 = 4.5,
            .qx = 0,
            .qy = 0.7071,
            .qz = 0,
            .qw = 0.7071, // lying along world x
            .token = 1,
            .rgba = 0xA8A8C8FF,
        };
        i += 1;
    }
    // 2 discs + 2 glows
    sc.specs[i] = .{ .cx = 0, .cy = 0, .cz = 20.0, .kind = .disc, .a = 1.6, .b = 1.6, .z0 = 0, .token = 7, .rgba = 0xFFE08FFF };
    i += 1;
    sc.specs[i] = .{ .cx = -2.0, .cy = -1.0, .cz = 9.0, .kind = .disc, .a = 0.5, .b = 0.5, .z0 = 0, .qx = 0, .qy = 0.5, .qz = 0, .qw = 0.866, .token = 7, .rgba = 0x8FFFC8FF };
    i += 1;
    sc.specs[i] = .{ .cx = 0, .cy = 0, .cz = 8.0, .kind = .glow, .a = 1.2, .c = 2.4, .rgba = 0x5070E0B0 };
    i += 1;
    sc.specs[i] = .{ .cx = 1.5, .cy = 0.8, .cz = 14.0, .kind = .glow, .a = 0.9, .c = 1.8, .rgba = 0xE07050A0 };
    i += 1;
    sc.n = i;
    sc.build();
    return sc;
}

const Frame = struct {
    bins_counts: []u16,
    bins_offsets: []u32,
    bins_flat: []u16,
    out: []q.Hit,
};

fn allocFrame(alloc: std.mem.Allocator, cam: *const q.Camera, n_prims: usize) !Frame {
    const ntx = q.tilesX(cam.w);
    const nty = q.tilesY(cam.h);
    return .{
        .bins_counts = try alloc.alloc(u16, ntx * nty),
        .bins_offsets = try alloc.alloc(u32, ntx * nty + 1),
        .bins_flat = try alloc.alloc(u16, ntx * nty * @min(n_prims, q.MOSAIC_MAX_LIST)),
        .out = try alloc.alloc(q.Hit, cam.w * cam.h),
    };
}

fn renderFrame(
    alloc: std.mem.Allocator,
    sc: *Scene,
    cam: *const q.Camera,
    fr: *Frame,
    st: ?*q.Stats,
) void {
    renderFrameMode(alloc, sc, cam, fr, st, true);
}

fn renderFrameMode(
    alloc: std.mem.Allocator,
    sc: *Scene,
    cam: *const q.Camera,
    fr: *Frame,
    st: ?*q.Stats,
    vec: bool,
) void {
    const tab = sc.table();
    const ntx = q.tilesX(cam.w);
    const nty = q.tilesY(cam.h);
    q.prepFrame(&tab, .{ 0, 0, 0 }, sc.prep[0..sc.n]);
    var plan = q.planFrame(alloc, &tab, sc.prep[0..sc.n], cam, .{ 0, 0, 0 }) catch @panic("bench: planFrame oom");
    defer q.freePlan(alloc, &plan);
    var bins = q.Bins{ .counts = fr.bins_counts, .offsets = fr.bins_offsets, .flat = fr.bins_flat };
    q.buildBinsPlanned(&plan, cam, &bins) catch @panic("bench: OutOfMarks");
    @memset(fr.out, .{});
    var ty: u32 = 0;
    while (ty < nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < ntx) : (tx += 1) {
            const list = bins.list(ty * ntx + tx);
            if (vec) {
                q.renderTileVec(&tab, sc.prep[0..sc.n], cam, tx, ty, list, fr.out, st);
            } else {
                q.renderTile(&tab, sc.prep[0..sc.n], cam, tx, ty, list, fr.out, st);
            }
        }
    }
}

/// The A/B arm: the v71 ORDER (bins filled in pure ascending id) with the
/// v72 bounds — isolates the front-to-back draw-order win from the bound
/// win. Same render path, only the fill order differs.
fn renderFrameIdOrder(
    sc: *Scene,
    cam: *const q.Camera,
    fr: *Frame,
    st: ?*q.Stats,
) void {
    const tab = sc.table();
    const ntx = q.tilesX(cam.w);
    const nty = q.tilesY(cam.h);
    q.prepFrame(&tab, .{ 0, 0, 0 }, sc.prep[0..sc.n]);
    var bins = q.Bins{ .counts = fr.bins_counts, .offsets = fr.bins_offsets, .flat = fr.bins_flat };
    bins.beginFrame();
    var id: u32 = 0;
    while (id < sc.n) : (id += 1) {
        if (q.binPrim(&tab, id, cam, .{ 0, 0, 0 }, ntx, nty)) |r| bins.countMark(&r, ntx);
    }
    bins.build() catch @panic("bench: OutOfMarks");
    id = 0;
    while (id < sc.n) : (id += 1) {
        if (q.binPrim(&tab, id, cam, .{ 0, 0, 0 }, ntx, nty)) |r| bins.fillMark(@intCast(id), &r, ntx);
    }
    @memset(fr.out, .{});
    var ty: u32 = 0;
    while (ty < nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < ntx) : (tx += 1) {
            q.renderTileVec(&tab, sc.prep[0..sc.n], cam, tx, ty, bins.list(ty * ntx + tx), fr.out, st);
        }
    }
}

/// The A/B arm: the v71 BOUND (the bounding-sphere tangent cone for every
/// kind) with the v72 draw order — isolates the per-kind hull win on the
/// corridor scene.
fn renderFrameSphereBound(
    sc: *Scene,
    cam: *const q.Camera,
    fr: *Frame,
    st: ?*q.Stats,
) void {
    const tab = sc.table();
    const ntx = q.tilesX(cam.w);
    const nty = q.tilesY(cam.h);
    q.prepFrame(&tab, .{ 0, 0, 0 }, sc.prep[0..sc.n]);
    var bins = q.Bins{ .counts = fr.bins_counts, .offsets = fr.bins_offsets, .flat = fr.bins_flat };
    // v72 draw order, v71 bound: sort by bucket by hand (the plan's sort
    // without the module's per-kind binPrim)
    var order: [q.MOSAIC_MAX_PRIMS]u16 = undefined;
    var bcnt = std.mem.zeroes([256]u16);
    var id: u32 = 0;
    while (id < sc.n) : (id += 1) bcnt[q.tBucket(sc.prep[id].t_base)] += 1;
    var bstart = std.mem.zeroes([257]u16);
    var acc: u16 = 0;
    var b: u32 = 0;
    while (b < 256) : (b += 1) {
        bstart[b] = acc;
        acc += bcnt[b];
    }
    id = 0;
    while (id < sc.n) : (id += 1) {
        const bk = q.tBucket(sc.prep[id].t_base);
        order[bstart[bk]] = @intCast(id);
        bstart[bk] += 1;
    }
    bins.beginFrame();
    id = 0;
    while (id < sc.n) : (id += 1) {
        if (q.binPrimSphere(&tab, id, cam, .{ 0, 0, 0 }, ntx, nty)) |r| bins.countMark(&r, ntx);
    }
    bins.build() catch @panic("bench: OutOfMarks");
    for (order[0..sc.n]) |oid| {
        if (q.binPrimSphere(&tab, oid, cam, .{ 0, 0, 0 }, ntx, nty)) |r| bins.fillMark(oid, &r, ntx);
    }
    @memset(fr.out, .{});
    var ty: u32 = 0;
    while (ty < nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < ntx) : (tx += 1) {
            q.renderTileVec(&tab, sc.prep[0..sc.n], cam, tx, ty, bins.list(ty * ntx + tx), fr.out, st);
        }
    }
}

/// The A/B arm: NO binning — every prim visited at every pixel (the
/// "raw naive" floor, AWF's G1 comparator).
fn renderFrameUnbinned(
    sc: *Scene,
    cam: *const q.Camera,
    fr: *Frame,
    st: ?*q.Stats,
) void {
    const tab = sc.table();
    q.prepFrame(&tab, .{ 0, 0, 0 }, sc.prep[0..sc.n]);
    var all: [q.MOSAIC_MAX_PRIMS]u16 = undefined;
    var i: usize = 0;
    while (i < sc.n) : (i += 1) all[i] = @intCast(i);
    @memset(fr.out, .{});
    const ntx = q.tilesX(cam.w);
    const nty = q.tilesY(cam.h);
    var ty: u32 = 0;
    while (ty < nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < ntx) : (tx += 1) {
            q.renderTile(&tab, sc.prep[0..sc.n], cam, tx, ty, all[0..sc.n], fr.out, st);
        }
    }
}

fn nowNs() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn timeMedianNs(
    comptime f: anytype,
    args: anytype,
    runs: u32,
) u64 {
    var best: u64 = std.math.maxInt(u64);
    var r: u32 = 0;
    while (r < runs) : (r += 1) {
        const t0 = nowNs();
        @call(.auto, f, args);
        const el = nowNs() - t0;
        if (el < best) best = el;
    }
    return best;
}

fn fmtMs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    std.debug.print("== MOSAIC bench (closed-form analytic pass, v72) ==\n", .{});

    // ---- scenes + ledger ----
    var hero = heroScene();
    var dense = denseScene();
    var corridor = corridorScene();
    std.debug.print("\n[ledger]                hero(48)  corridor(24)  dense(2048)\n", .{});
    std.debug.print("  table  resident     {d:>8} B  {d:>10} B  {d:>8} B   (hot 16 + cold 48)/prim\n", .{ hero.n * @sizeOf(q.HotRow) + hero.n * @sizeOf(q.ColdRow), corridor.n * @sizeOf(q.HotRow) + corridor.n * @sizeOf(q.ColdRow), dense.n * @sizeOf(q.HotRow) + dense.n * @sizeOf(q.ColdRow) });
    std.debug.print("  prep   per-frame    {d:>8} B  {d:>10} B  {d:>8} B   76 B/prim, ONE buffer\n", .{ hero.n * @sizeOf(q.Prep), corridor.n * @sizeOf(q.Prep), dense.n * @sizeOf(q.Prep) });
    std.debug.print("  plan   per-frame    {d:>8} B  {d:>10} B  {d:>8} B   22 B/prim (order + ranges), freed after fill\n", .{ hero.n * (2 + 20), corridor.n * (2 + 20), dense.n * (2 + 20) });
    std.debug.print("  (no frontier, no chunk arena, no per-worker scratch)\n", .{});

    // ---- per-resolution perf ----
    const resos = [_][2]u32{ .{ 640, 360 }, .{ 1920, 1080 } };
    for (&resos, 0..) |res, ri| {
        const cam = q.Camera{ .w = res[0], .h = res[1], .ut = 1.0, .vt = @as(f32, @floatFromInt(res[1])) / @as(f32, @floatFromInt(res[0])) };
        for ([_][]const u8{ "hero48", "corridor24", "dense2048" }, 0..) |name, si| {
            const sc: *Scene = switch (si) {
                0 => &hero,
                1 => &corridor,
                else => &dense,
            };
            var fr = try allocFrame(alloc, &cam, sc.n);
            var st = q.Stats{};
            const ns = timeMedianNs(renderFrame, .{ alloc, sc, &cam, &fr, &st }, 7);
            const px: f64 = @floatFromInt(cam.w * cam.h);
            const npp = @as(f64, @floatFromInt(st.visited)) / px;
            const nspp = @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(@max(st.visited, 1)));
            std.debug.print("\n[{s} @{d}x{d}]  frame {d:.3} ms   visited/px {d:.1}   {d:.1} ns/prim-pixel   rejects {d:.0}%  skips {d:.0}%\n", .{
                name,      cam.w,            cam.h,
                fmtMs(ns), npp,              nspp,
                100.0 * @as(f64, @floatFromInt(st.rejected)) / @as(f64, @floatFromInt(@max(st.visited, 1))),
                100.0 * @as(f64, @floatFromInt(st.skipped)) / @as(f64, @floatFromInt(@max(st.visited, 1))),
            });
            std.debug.print("  hits/px {d:.2}  glow-adds/px {d:.2}  (binned; planning + binning included in frame time)\n", .{
                @as(f64, @floatFromInt(st.solid_hits)) / px,
                @as(f64, @floatFromInt(st.glow_adds)) / px,
            });
            if (ri == 1) {
                // A/B: the v71 id-order fill (same bounds) — the
                // front-to-back draw-order win, isolated
                var st1 = q.Stats{};
                const ns1 = timeMedianNs(renderFrameIdOrder, .{ sc, &cam, &fr, &st1 }, 5);
                std.debug.print("  A/B id-order fill (v71): {d:.3} ms -> draw-order speedup {d:.2}x (skips {d:.0}% -> {d:.0}%)\n", .{ fmtMs(ns1), @as(f64, @floatFromInt(ns1)) / @as(f64, @floatFromInt(@max(ns, 1))), 100.0 * @as(f64, @floatFromInt(st1.skipped)) / @as(f64, @floatFromInt(@max(st1.visited, 1))), 100.0 * @as(f64, @floatFromInt(st.skipped)) / @as(f64, @floatFromInt(@max(st.visited, 1))) });
                // A/B: the v71 sphere bound (same order) — the per-kind
                // hull win, isolated (the corridor is the showcase)
                var st2 = q.Stats{};
                const ns2 = timeMedianNs(renderFrameSphereBound, .{ sc, &cam, &fr, &st2 }, 5);
                std.debug.print("  A/B sphere-bound bins (v71): {d:.3} ms -> per-kind-bound speedup {d:.2}x (visited/px {d:.1} -> {d:.1})\n", .{ fmtMs(ns2), @as(f64, @floatFromInt(ns2)) / @as(f64, @floatFromInt(@max(ns, 1))), @as(f64, @floatFromInt(st2.visited)) / px, npp });
                // A/B: scalar (no SIMD)
                var st3 = q.Stats{};
                const ns3 = timeMedianNs(renderFrameMode, .{ alloc, sc, &cam, &fr, &st3, false }, 3);
                std.debug.print("  A/B scalar (no SIMD): {d:.3} ms -> vector speedup {d:.1}x\n", .{ fmtMs(ns3), @as(f64, @floatFromInt(ns3)) / @as(f64, @floatFromInt(@max(ns, 1))) });
                // A/B: unbinned
                var st4 = q.Stats{};
                const ns4 = timeMedianNs(renderFrameUnbinned, .{ sc, &cam, &fr, &st4 }, 3);
                std.debug.print("  A/B unbinned: {d:.3} ms -> binning speedup {d:.1}x\n", .{ fmtMs(ns4), @as(f64, @floatFromInt(ns4)) / @as(f64, @floatFromInt(@max(ns, 1))) });
            }
        }
    }

    // ---- PPM eyeball + probes (hero, 640x360) ----
    {
        const cam = q.Camera{ .w = 640, .h = 360, .ut = 1.0, .vt = 0.5625 };
        var fr = try allocFrame(alloc, &cam, hero.n);
        renderFrame(alloc, &hero, &cam, &fr, null);
        var hits: u32 = 0;
        for (fr.out) |h| {
            if (h.id != q.NO_HIT) hits += 1;
        }
        std.debug.print("\n[ppm] hero640: {d} hit pixels of {d} ({d:.1}%)\n", .{ hits, fr.out.len, 100.0 * @as(f64, @floatFromInt(hits)) / @as(f64, @floatFromInt(fr.out.len)) });
        const glow_px = fr.out[(360 / 2) * 640 + 320];
        std.debug.print("  center glow ga={d:.4} (expect > 0.5)\n", .{glow_px.ga});
        if (glow_px.ga < 0.5) return error.ProbeFailed;

        // v85: the PRESENT cart — the art-directed corridor through the
        // full presentation tail (AA + shadows + filmic + dither), plus
        // the diagnostic twins (shadows off) for the AA/shadow metrics
        var ps = presentScene();
        var pfr = try allocFrame(alloc, &cam, ps.n);
        renderFrame(alloc, &ps, &cam, &pfr, null);
        const fbuf = try alloc.alloc(u8, 640 * 360 * 4);
        defer alloc.free(fbuf);
        const fbuf_ns = try alloc.alloc(u8, 640 * 360 * 4);
        defer alloc.free(fbuf_ns);
        var st = present.defaults(); // the reference look: the style IS the source of truth
        present.frame(pfr.out, ps.cold[0..ps.n], ps.prep[0..ps.n], &cam, &st, fbuf);
        var st_ns = st;
        st_ns.shadows = false;
        present.frame(pfr.out, ps.cold[0..ps.n], ps.prep[0..ps.n], &cam, &st_ns, fbuf_ns);
        // the shadow footprint: pixels the penumbra law actually darkened
        var shadowed: u32 = 0;
        var shadow_delta: f64 = 0;
        for (fbuf, fbuf_ns, 0..) |a, b, i| {
            if (i % 4 == 3) continue;
            const d: i32 = @as(i32, a) - @as(i32, b);
            if (d != 0) {
                shadowed += 1;
                shadow_delta += @abs(@as(f64, @floatFromInt(d)));
            }
        }
        std.debug.print("  penumbra footprint: {d} pixels darkened, mean depth {d:.1}/255\n", .{ shadowed, if (shadowed > 0) shadow_delta / @as(f64, @floatFromInt(shadowed)) else 0 });
        if (shadowed < 1000) return error.ShadowProbeFailed; // the law must visibly fire
        const ppm = try std.fmt.allocPrint(alloc, "P6\n{d} {d}\n255\n", .{ 640, 360 });
        defer alloc.free(ppm);
        var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
        defer dir.close(io);
        var fbuf3 = try alloc.alloc(u8, 640 * 360 * 3);
        defer alloc.free(fbuf3);
        for (0..640 * 360) |i| {
            fbuf3[i * 3 + 0] = fbuf[i * 4 + 0];
            fbuf3[i * 3 + 1] = fbuf[i * 4 + 1];
            fbuf3[i * 3 + 2] = fbuf[i * 4 + 2];
        }
        const whole = try std.mem.concat(alloc, u8, &.{ ppm, fbuf3 });
        defer alloc.free(whole);
        try dir.writeFile(io, .{ .sub_path = "hero640.ppm", .data = whole });
        std.debug.print("  wrote hero640.ppm (P6, 640x360, the v85 present cart)\n", .{});
    }

    std.debug.print("\nMOSAIC bench done.\n", .{});
}
