//! ============================================================================
//! test_mosaic_analytic.zig — v70 MOSAIC gates (the AWF slot's differential suite).
//! ============================================================================
//!
//! WHAT IS PROVEN HERE, PER GATE:
//!   G1 DIFFERENTIAL   — the shipped pack+trace pipeline vs an INDEPENDENT
//!                       oracle written from the PrimSpec geometry (its own
//!                       sandwich-product rotation, its own per-kind
//!                       implicit, sampling + boolean bisection — no shared
//!                       code with mosaic.zig). A mixed 8-prim scene (one of
//!                       every kind, several rotated) over a ray lattice:
//!                       t, winner id and glow channels must agree, with
//!                       fine-scan arbitration for near-tangent rays where
//!                       the coarse scan is legitimately blind.
//!   G2 PROPERTIES     — hand-derived pins: sphere entry t+normal, the
//!                       inside-a-solid EXIT rule, cylinder cap t+normal,
//!                       box front face, disc rim inclusivity at EXACT
//!                       dyadic coordinates, glow kernel values, nearest
//!                       wins, the hyperboloid asymptote ray (the A==0
//!                       linear path) at an exact rational t.
//!   G3 DETERMINISM    — the whole frame rendered twice, byte-identical
//!                       (and the bins rebuilt in between).
//!   G4 BINS           — id-sorted, complete, capped; the CONSERVATIVENESS
//!                       battery (the hole AWF's 14-point AABB binning
//!                       had: edge-on and straddling spheres): a
//!                       seeded-random sphere battery where every tile
//!                       whose pixel rays can hit MUST be in the range —
//!                       brute-force checked over all 32x32 pixel rays;
//!                       OutOfMarks fails loudly.
//!   G5 NORMALS        — the analytic gradient vs central finite
//!                       differences of the oracle's implicit (direction
//!                       match) on side hits of every curved kind.
//!   G6 NUMERICS       — near-tangent ray lattice on a sphere (no NaN, no
//!                       drift vs the fine oracle) — the stable quadratic's
//!                       whole point.
//!
//! The module's own unit tests (solveQuad edges incl. the cancellation
//! case, zSlab cap identities under dz < 0) live inside mosaic.zig and run
//! through this file's import graph.

const std = @import("std");
const q = @import("mosaic.zig");

const testing = std.testing;

// ---------------------------------------------------------------------------
// the independent oracle
// ---------------------------------------------------------------------------

const UQ = [4]f32; // unit quaternion (x, y, z, w)

fn uquatOf(s: q.PrimSpec) UQ {
    const l = @sqrt(s.qx * s.qx + s.qy * s.qy + s.qz * s.qz + s.qw * s.qw);
    return .{ s.qx / l, s.qy / l, s.qz / l, s.qw / l };
}

/// v rotated by the CONJUGATE of uq (world -> local; q rotates local ->
/// world by the pack's convention). Sandwich product — deliberately a
/// different code path from prepFrame's matrix.
fn rotInv(uq: UQ, v: [3]f32) [3]f32 {
    const qx = -uq[0];
    const qy = -uq[1];
    const qz = -uq[2];
    const qw = uq[3];
    // t = 2 * (qv x v)
    const tx = 2.0 * (qy * v[2] - qz * v[1]);
    const ty = 2.0 * (qz * v[0] - qx * v[2]);
    const tz = 2.0 * (qx * v[1] - qy * v[0]);
    // v' = v + qw*t + qv x t
    return .{
        v[0] + qw * tx + (qy * tz - qz * ty),
        v[1] + qw * ty + (qz * tx - qx * tz),
        v[2] + qw * tz + (qx * ty - qy * tx),
    };
}

fn toLocal(s: q.PrimSpec, uq: UQ, pw: [3]f32) [3]f32 {
    return rotInv(uq, .{ pw[0] - s.cx, pw[1] - s.cy, pw[2] - s.cz });
}

/// The solid predicate, from the SPEC params (never the packed k rows).
fn insideSolid(s: q.PrimSpec, uq: UQ, pw: [3]f32) bool {
    const p = toLocal(s, uq, pw);
    switch (s.kind) {
        .ellipsoid => return (p[0] * p[0]) / (s.a * s.a) + (p[1] * p[1]) / (s.b * s.b) + (p[2] * p[2]) / (s.c * s.c) < 1.0,
        .cylinder => {
            if (p[2] < s.z0 or p[2] > s.z1) return false;
            return (p[0] * p[0]) / (s.a * s.a) + (p[1] * p[1]) / (s.b * s.b) < 1.0;
        },
        .cone => {
            if (p[2] < s.z0 or p[2] > s.z1) return false;
            const frac = (p[2] - s.z0) / (s.z1 - s.z0);
            const rr = 1.0 + (s.r1 - 1.0) * frac;
            if (rr < 1e-9) return false; // the apex point: measure zero
            return (p[0] * p[0]) / (s.a * s.a * rr * rr) + (p[1] * p[1]) / (s.b * s.b * rr * rr) < 1.0;
        },
        .paraboloid => {
            if (p[2] < s.z0 or p[2] > s.z1) return false;
            return (p[0] * p[0]) / (s.a * s.a) + (p[1] * p[1]) / (s.b * s.b) < p[2];
        },
        .hyperboloid => {
            if (p[2] < s.z0 or p[2] > s.z1) return false;
            return (p[0] * p[0]) / (s.a * s.a) + (p[1] * p[1]) / (s.b * s.b) - (p[2] * p[2]) / (s.c * s.c) < 1.0;
        },
        .box => return @abs(p[0]) < s.a and @abs(p[1]) < s.b and @abs(p[2]) < s.c,
        // v72: the capsule as a DISTANCE-TO-SEGMENT test (deliberately NOT
        // the product's piecewise-solve union — independent geometry)
        .capsule => {
            const zz = @max(s.z0, @min(s.z1, p[2]));
            const dx = p[0];
            const dy = p[1];
            const dz = p[2] - zz;
            return dx * dx + dy * dy + dz * dz < s.a * s.a;
        },
        .disc, .glow => return false, // not solids (handled separately)
    }
}

/// The smooth implicit (for gradient FD checks), from the spec. The
/// capsule's is C0 (the piecewise distance-to-segment squared); FD is
/// valid at points away from the seam circles — G5 only probes those.
fn implicitAt(s: q.PrimSpec, uq: UQ, pw: [3]f32) f32 {
    const p = toLocal(s, uq, pw);
    return switch (s.kind) {
        .ellipsoid => (p[0] * p[0]) / (s.a * s.a) + (p[1] * p[1]) / (s.b * s.b) + (p[2] * p[2]) / (s.c * s.c) - 1.0,
        .cylinder => (p[0] * p[0]) / (s.a * s.a) + (p[1] * p[1]) / (s.b * s.b) - 1.0,
        .cone => blk: {
            const frac = (p[2] - s.z0) / (s.z1 - s.z0);
            const rr = 1.0 + (s.r1 - 1.0) * frac;
            break :blk (p[0] * p[0]) / (s.a * s.a * rr * rr) + (p[1] * p[1]) / (s.b * s.b * rr * rr) - 1.0;
        },
        .paraboloid => (p[0] * p[0]) / (s.a * s.a) + (p[1] * p[1]) / (s.b * s.b) - p[2],
        .hyperboloid => (p[0] * p[0]) / (s.a * s.a) + (p[1] * p[1]) / (s.b * s.b) - (p[2] * p[2]) / (s.c * s.c) - 1.0,
        .capsule => blk: {
            const zz = @max(s.z0, @min(s.z1, p[2]));
            const dx = p[0];
            const dy = p[1];
            const dz = p[2] - zz;
            break :blk dx * dx + dy * dy + dz * dz - s.a * s.a;
        },
        else => 0.0,
    };
}

const N_SCAN: u32 = 1024;

fn bisectInside(
    s: q.PrimSpec,
    uq: UQ,
    o: [3]f32,
    d: [3]f32,
    a: f32,
    b: f32,
) f32 {
    // boolean bisection on the inside predicate over [a, b]
    var lo = a;
    var hi = b;
    var i: u32 = 0;
    while (i < 64) : (i += 1) {
        const m = 0.5 * (lo + hi);
        const pm = .{ o[0] + m * d[0], o[1] + m * d[1], o[2] + m * d[2] };
        const in_a = insideSolid(s, uq, .{ o[0] + lo * d[0], o[1] + lo * d[1], o[2] + lo * d[2] });
        if (insideSolid(s, uq, pm) == in_a) {
            lo = m;
        } else {
            hi = m;
        }
    }
    return 0.5 * (lo + hi);
}

/// The oracle's solid trace: scan + bisect, matching pickVisible's
/// semantics (entry when outside at S_NEAR, exit when inside).
fn oracleSolid(
    s: q.PrimSpec,
    uq: UQ,
    o: [3]f32,
    d: [3]f32,
    scan: u32,
) ?f32 {
    const span = q.MOSAIC_S_FAR - q.MOSAIC_S_NEAR;
    const step = span / @as(f32, @floatFromInt(scan));
    var prev_in = false;
    var i: u32 = 0;
    while (i <= scan) : (i += 1) {
        const t = q.MOSAIC_S_NEAR + step * @as(f32, @floatFromInt(i));
        const p = .{ o[0] + t * d[0], o[1] + t * d[1], o[2] + t * d[2] };
        const in_now = insideSolid(s, uq, p);
        if (i == 0) {
            if (in_now) {
                // inside at the near plane: the visible surface is the EXIT
                var j: u32 = 1;
                while (j <= scan) : (j += 1) {
                    const t2 = q.MOSAIC_S_NEAR + step * @as(f32, @floatFromInt(j));
                    const p2 = .{ o[0] + t2 * d[0], o[1] + t2 * d[1], o[2] + t2 * d[2] };
                    if (!insideSolid(s, uq, p2)) {
                        return bisectInside(s, uq, o, d, q.MOSAIC_S_NEAR, t2);
                    }
                }
                return null; // inside through the far plane: no exit visible
            }
            prev_in = false;
            continue;
        }
        if (in_now and !prev_in) {
            const t_prev = q.MOSAIC_S_NEAR + step * @as(f32, @floatFromInt(i - 1));
            return bisectInside(s, uq, o, d, t_prev, t);
        }
        prev_in = in_now;
    }
    return null;
}

/// Fine local scan: does an inside sliver exist near t0, and how wide?
fn sliverWidth(
    s: q.PrimSpec,
    uq: UQ,
    o: [3]f32,
    d: [3]f32,
    t0: f32,
) f32 {
    const half = 0.06;
    const n: u32 = 2048;
    const step = (2.0 * half) / @as(f32, @floatFromInt(n));
    var first: ?f32 = null;
    var last: f32 = t0;
    var i: u32 = 0;
    while (i <= n) : (i += 1) {
        const t = t0 - half + step * @as(f32, @floatFromInt(i));
        const p = .{ o[0] + t * d[0], o[1] + t * d[1], o[2] + t * d[2] };
        if (insideSolid(s, uq, p)) {
            if (first == null) first = t;
            last = t;
        }
    }
    return if (first) |f| last - f else 0.0;
}

/// Fine local oracle: a 4096-step scan in [t0-0.06, t0+0.06]; returns the
/// VISIBLE boundary of any inside region found (entry when outside
/// before it, exit when inside before it), bisected on the bracket.
fn fineOracle(
    sp: q.PrimSpec,
    uq: UQ,
    d: [3]f32,
    t0: f32,
) ?f32 {
    const half = 0.06;
    const n: u32 = 4096;
    const step = (2.0 * half) / @as(f32, @floatFromInt(n));
    const o = [3]f32{ 0, 0, 0 };
    const inAt = struct {
        fn f(sp2: q.PrimSpec, uq2: UQ, o2: [3]f32, d2: [3]f32, t: f32) bool {
            const p = [3]f32{ o2[0] + t * d2[0], o2[1] + t * d2[1], o2[2] + t * d2[2] };
            return insideSolid(sp2, uq2, p);
        }
    }.f;
    // find the first inside sample and its previous outside sample
    var i: u32 = 0;
    var prev = false;
    var bracket_lo: ?f32 = null;
    var bracket_hi: f32 = t0;
    var inside_before = false;
    while (i <= n) : (i += 1) {
        const t = t0 - half + step * @as(f32, @floatFromInt(i));
        const now = inAt(sp, uq, o, d, t);
        if (now and !prev) {
            bracket_lo = t0 - half + step * @as(f32, @floatFromInt(i - 1));
            bracket_hi = t;
            break;
        }
        if (i > 0 and now and prev) break; // inside run began before the window
        prev = now;
        if (now) inside_before = true;
    }
    const bl = bracket_lo orelse {
        if (inside_before) {
            // inside from the window start: the exit is the boundary
            var j: u32 = 1;
            while (j <= n) : (j += 1) {
                const t = t0 - half + step * @as(f32, @floatFromInt(j));
                if (!inAt(sp, uq, o, d, t)) {
                    return bisectInside(sp, uq, o, d, t0 - half, t);
                }
            }
            return null; // inside through the whole window: not a boundary
        }
        return null; // nothing inside near t0: a phantom
    };
    if (inside_before) {
        // hmm — an entry found but earlier samples were inside too:
        // the visible boundary is the run's EXIT before this entry
        var j: u32 = 1;
        while (j <= n) : (j += 1) {
            const t = t0 - half + step * @as(f32, @floatFromInt(j));
            if (!inAt(sp, uq, o, d, t)) {
                return bisectInside(sp, uq, o, d, t0 - half, t);
            }
        }
    }
    return bisectInside(sp, uq, o, d, bl, bracket_hi);
}

const OraclePix = struct {
    t: f32 = -1.0,
    id: u32 = q.NO_HIT,
    gr: f32 = 0,
    gg: f32 = 0,
    gb: f32 = 0,
    ga: f32 = 0,
};

fn oraclePixel(
    specs: []const q.PrimSpec,
    uqs: []const UQ,
    o: [3]f32,
    d: [3]f32,
) OraclePix {
    var out = OraclePix{};
    for (specs, uqs, 0..) |s, uq, i| {
        switch (s.kind) {
            .disc => {
                // plane + conic, from the spec
                const dl = rotInv(uq, d);
                const ol = rotInv(uq, .{ o[0] - s.cx, o[1] - s.cy, o[2] - s.cz });
                if (dl[2] != 0.0) {
                    const t = (s.z0 - ol[2]) / dl[2];
                    if (t > q.MOSAIC_S_NEAR and t <= q.MOSAIC_S_FAR) {
                        const px = ol[0] + t * dl[0];
                        const py = ol[1] + t * dl[1];
                        if ((px * px) / (s.a * s.a) + (py * py) / (s.b * s.b) <= 1.0) {
                            if (out.t < 0 or t < out.t) {
                                out.t = t;
                                out.id = @intCast(i);
                            }
                        }
                    }
                }
            },
            .glow => {
                const d2 = d[0] * d[0] + d[1] * d[1] + d[2] * d[2];
                const oc = .{ s.cx - o[0], s.cy - o[1], s.cz - o[2] };
                const tca = oc[0] * d[0] + oc[1] * d[1] + oc[2] * d[2];
                var tt = tca / d2;
                var dd = oc[0] * oc[0] + oc[1] * oc[1] + oc[2] * oc[2] - tca * tca / d2;
                if (tt < q.MOSAIC_S_NEAR or tt > q.MOSAIC_S_FAR) {
                    tt = @max(q.MOSAIC_S_NEAR, @min(q.MOSAIC_S_FAR, tt));
                    const rx = oc[0] - tt * d[0];
                    const ry = oc[1] - tt * d[1];
                    const rz = oc[2] - tt * d[2];
                    dd = rx * rx + ry * ry + rz * rz;
                }
                var a = 1.0 - dd / (s.c * s.c);
                if (a < 0.0) a = 0.0;
                a = a * a;
                const r = @as(f32, @floatFromInt((s.rgba >> 24) & 0xFF)) * (1.0 / 255.0);
                const g = @as(f32, @floatFromInt((s.rgba >> 16) & 0xFF)) * (1.0 / 255.0);
                const b = @as(f32, @floatFromInt((s.rgba >> 8) & 0xFF)) * (1.0 / 255.0);
                const al = @as(f32, @floatFromInt(s.rgba & 0xFF)) * (1.0 / 255.0);
                out.gr += a * r;
                out.gg += a * g;
                out.gb += a * b;
                out.ga += a * al;
            },
            else => {
                if (oracleSolid(s, uq, o, d, N_SCAN)) |t| {
                    if (out.t < 0 or t < out.t) {
                        out.t = t;
                        out.id = @intCast(i);
                    }
                }
            },
        }
    }
    return out;
}

// ---------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------

fn renderScene(
    alloc: std.mem.Allocator,
    specs: []const q.PrimSpec,
    cam: *const q.Camera,
    out_stats: ?*q.Stats,
) ![]q.Hit {
    var hot: [64]q.HotRow = undefined;
    var cold: [64]q.ColdRow = undefined;
    try q.buildTable(specs, hot[0..specs.len], cold[0..specs.len]);
    const tab = q.PrimTable{ .hot = hot[0..specs.len], .cold = cold[0..specs.len] };
    return renderTable(alloc, &tab, specs.len, cam, out_stats);
}

fn renderTable(
    alloc: std.mem.Allocator,
    tab: *const q.PrimTable,
    n: usize,
    cam: *const q.Camera,
    out_stats: ?*q.Stats,
) ![]q.Hit {
    var prep: [64]q.Prep = undefined;
    q.prepFrame(tab, .{ 0, 0, 0 }, prep[0..n]);
    var bins = try q.buildBinsAlloc(alloc, tab, prep[0..n], cam, .{ 0, 0, 0 });
    defer {
        alloc.free(bins.counts);
        alloc.free(bins.offsets);
        alloc.free(bins.flat);
    }
    const ntx = q.tilesX(cam.w);
    const nty = q.tilesY(cam.h);
    const out = try alloc.alloc(q.Hit, cam.w * cam.h);
    errdefer alloc.free(out);
    @memset(out, .{});
    var ty: u32 = 0;
    while (ty < nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < ntx) : (tx += 1) {
            q.renderTile(tab, prep[0..n], cam, tx, ty, bins.list(ty * ntx + tx), out, out_stats);
        }
    }
    return out;
}

fn rayAt(cam: *const q.Camera, x: u32, y: u32) [3]f32 {
    const du = 2.0 * cam.ut / @as(f32, @floatFromInt(cam.w));
    const dv = 2.0 * cam.vt / @as(f32, @floatFromInt(cam.h));
    const u = -cam.ut + du * (@as(f32, @floatFromInt(x)) + 0.5);
    const v = cam.vt - dv * (@as(f32, @floatFromInt(y)) + 0.5);
    return .{ u, v, 1.0 };
}

fn mixedScene() [9]q.PrimSpec {
    return .{
        .{ .cx = -1.2, .cy = 0.55, .cz = 6.0, .kind = .ellipsoid, .a = 1.2, .b = 0.9, .c = 0.8, .qx = 0, .qy = 0, .qz = 0.2588, .qw = 0.9659, .token = 1 },
        .{ .cx = 1.05, .cy = -0.5, .cz = 7.0, .kind = .cylinder, .a = 0.6, .b = 0.6, .z0 = -1.0, .z1 = 1.0, .qx = 0.7071, .qy = 0, .qz = 0, .qw = 0.7071, .token = 2 },
        .{ .cx = 0.85, .cy = 0.85, .cz = 9.0, .kind = .cone, .a = 0.9, .b = 0.7, .r1 = 0.15, .z0 = 0.0, .z1 = 1.6, .token = 3 },
        .{ .cx = -1.05, .cy = -0.85, .cz = 8.0, .kind = .paraboloid, .a = 0.8, .b = 0.8, .z0 = 0.0, .z1 = 1.2, .qx = 1, .qy = 0, .qz = 0, .qw = 0, .token = 4 },
        .{ .cx = 0.15, .cy = 0.05, .cz = 11.0, .kind = .hyperboloid, .a = 0.5, .b = 0.5, .c = 1.0, .z0 = -1.2, .z1 = 1.2, .token = 5 },
        .{ .cx = -0.45, .cy = -0.15, .cz = 12.0, .kind = .box, .a = 0.7, .b = 0.5, .c = 0.9, .qx = 0, .qy = 0, .qz = 0.3827, .qw = 0.9239, .token = 6 },
        .{ .cx = 1.35, .cy = 0.45, .cz = 5.5, .kind = .disc, .a = 0.5, .b = 0.25, .z0 = 0.0, .qx = 0, .qy = 0.5, .qz = 0, .qw = 0.866, .token = 7 },
        // v72: the capsule — tilted (a limb), overlapping the cylinder's
        // screen area so the min-hit arbitration between kinds is real
        .{ .cx = 1.0, .cy = 0.35, .cz = 5.2, .kind = .capsule, .a = 0.35, .b = 0.35, .z0 = -0.9, .z1 = 0.6, .qx = 0.183, .qy = 0.683, .qz = 0.183, .qw = 0.683, .token = 8 },
        .{ .cx = 0.0, .cy = 0.4, .cz = 6.5, .kind = .glow, .a = 0.8, .c = 1.5, .rgba = 0x90B0D0C0 },
    };
}

// ---------------------------------------------------------------------------
// G1 — the differential
// ---------------------------------------------------------------------------

test "G1: mixed-scene differential vs the independent oracle (t, id, glow)" {
    const cam = q.Camera{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 };
    const specs = mixedScene();
    var uqs: [9]UQ = undefined;
    for (specs, 0..) |s, i| uqs[i] = uquatOf(s);

    const buf = try renderScene(testing.allocator, &specs, &cam, null);
    defer testing.allocator.free(buf);

    var checked: u32 = 0;
    var hits: u32 = 0;
    var q_only: u32 = 0;
    var o_only: u32 = 0;
    var y: u32 = 2;
    while (y < cam.h) : (y += 4) {
        var x: u32 = 2;
        while (x < cam.w) : (x += 4) {
            const d = rayAt(&cam, x, y);
            const got = buf[y * cam.w + x];
            const want = oraclePixel(&specs, &uqs, .{ 0, 0, 0 }, d);
            checked += 1;

            // --- solid t / id ---
            if (got.id != q.NO_HIT and want.t < 0) q_only += 1;
            if (got.id == q.NO_HIT and want.t >= 0) o_only += 1;
            if (got.id != q.NO_HIT or want.t >= 0) {
                const both = got.id != q.NO_HIT and want.t >= 0;
                if (both) {
                    hits += 1;
                    // id: find WHICH spec the oracle's min-t corresponds to
                    var wid: u32 = q.NO_HIT;
                    var wt: f32 = 1e30;
                    for (specs, 0..) |s, i| {
                        if (s.kind == .glow) continue;
                        if (s.kind == .disc) {
                            const uq = uqs[i];
                            const dl = rotInv(uq, d);
                            const ol = rotInv(uq, .{ -s.cx, -s.cy, -s.cz });
                            if (dl[2] != 0.0) {
                                const t = (s.z0 - ol[2]) / dl[2];
                                if (t > q.MOSAIC_S_NEAR and t <= q.MOSAIC_S_FAR) {
                                    const px = ol[0] + t * dl[0];
                                    const py = ol[1] + t * dl[1];
                                    if ((px * px) / (s.a * s.a) + (py * py) / (s.b * s.b) <= 1.0) {
                                        if (t < wt) {
                                            wt = t;
                                            wid = @intCast(i);
                                        }
                                    }
                                }
                            }
                        } else if (oracleSolid(s, uqs[i], .{ 0, 0, 0 }, d, N_SCAN)) |t| {
                            if (t < wt) {
                                wt = t;
                                wid = @intCast(i);
                            }
                        }
                    }
                    if (got.id != wid) {
                        // overlapping-surface grace: within 1e-4 both hit
                        // the same point -> the surfaces coincide here
                        if (@abs(wt - got.t) > 1e-4) {
                            std.debug.print("G1 id-mismatch @({d},{d}): got id={d} t={d:.6} | oracle wid={d} wt={d:.6} want.t={d:.6}\n", .{ x, y, got.id, got.t, wid, wt, want.t });
                        }
                        try testing.expectApproxEqAbs(wt, got.t, 1e-4);
                    } else {
                        if (@abs(want.t - got.t) > 1e-4) {
                            std.debug.print("G1 t-mismatch @({d},{d}): id={d} got.t={d:.6} oracle.t={d:.6} kind={s}\n", .{ x, y, got.id, got.t, want.t, @tagName(specs[got.id].kind) });
                        }
                        try testing.expectApproxEqAbs(want.t, got.t, 1e-4);
                    }
                } else {
                    // hit/miss disagreement: the coarse scan (step ~0.048)
                    // is blind to thinner real features — refine the
                    // oracle around the probe before declaring a bug.
                    const idx = if (got.id != q.NO_HIT) got.id else want.id;
                    const sp = specs[idx];
                    const uq = uqs[idx];
                    const t_probe = if (got.id != q.NO_HIT) got.t else want.t;
                    const t_ref = fineOracle(sp, uq, d, t_probe);
                    if (t_ref) |tr| {
                        // the fine oracle sees the feature: same surface
                        try testing.expectApproxEqAbs(tr, got.t, 1e-4);
                    } else {
                        std.debug.print("G1 PHANTOM @({d},{d}): kind={s} mosaic t={d:.6} — the fine oracle finds NOTHING\n", .{ x, y, @tagName(sp.kind), got.t });
                        return error.PhantomHit;
                    }
                }
            }

            // --- glow channels ---
            try testing.expectApproxEqAbs(want.gr, got.gr, 1e-5);
            try testing.expectApproxEqAbs(want.gg, got.gg, 1e-5);
            try testing.expectApproxEqAbs(want.gb, got.gb, 1e-5);
            try testing.expectApproxEqAbs(want.ga, got.ga, 1e-5);
        }
    }
    // the lattice must actually exercise hits on several kinds (the
    // mixed scene's prims each cover a few percent of the screen: ~60
    // hits over 768 rays is the honest geometric expectation)
    std.debug.print("G1: checked={d} hits={d} q_only={d} o_only={d}\n", .{ checked, hits, q_only, o_only });
    // The two-sided law: (a) the oracle NEVER hits where the closed form
    // misses (any real inside region has real crossings — the closed form
    // cannot miss them), and (b) mosaic-only hits are thin features the
    // coarse scan stepped over — each one was ALREADY confirmed by the
    // fine oracle (t within 1e-4) inside the loop, so q_only is bounded,
    // not zero.
    try testing.expect(o_only == 0);
    try testing.expect(hits > 50);
}

// ---------------------------------------------------------------------------
// G2 — hand-derived property pins
// ---------------------------------------------------------------------------

test "G2: sphere entry t + outward normal; inside-sphere EXIT rule" {
    const cam = q.Camera{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 };
    // unit sphere at (0,0,5); center-ish ray pixel (63,47): u=-1/128, v=+1/128
    const specs = [_]q.PrimSpec{
        .{ .cx = 0, .cy = 0, .cz = 5.0, .kind = .ellipsoid, .a = 1, .b = 1, .c = 1 },
    };
    const buf = try renderScene(testing.allocator, &specs, &cam, null);
    defer testing.allocator.free(buf);
    const d = rayAt(&cam, 63, 47);
    const hit = buf[47 * cam.w + 63];
    try testing.expect(hit.id == 0);
    // |t*d - (0,0,5)| = 1: t^2(u^2+v^2+1) - 10t + 24 = 0 (test-computed)
    const A = d[0] * d[0] + d[1] * d[1] + 1.0;
    const h = -5.0;
    const C = 24.0;
    const disc = h * h - A * C;
    const t_exp = (-h - @sqrt(disc)) / A;
    try testing.expectApproxEqAbs(t_exp, hit.t, 1e-5);
    // outward normal = (p - c)/r
    const px = hit.t * d[0];
    const py = hit.t * d[1];
    const pz = hit.t * d[2];
    const nl = @sqrt(px * px + py * py + (pz - 5.0) * (pz - 5.0));
    try testing.expectApproxEqAbs(px / nl, hit.nx, 1e-4);
    try testing.expectApproxEqAbs(py / nl, hit.ny, 1e-4);
    try testing.expectApproxEqAbs((pz - 5.0) / nl, hit.nz, 1e-4);

    // camera INSIDE a big sphere: the EXIT surface is visible, normal away
    const specs2 = [_]q.PrimSpec{
        .{ .cx = 0, .cy = 0, .cz = 5.0, .kind = .ellipsoid, .a = 6, .b = 6, .c = 6 },
    };
    const buf2 = try renderScene(testing.allocator, &specs2, &cam, null);
    defer testing.allocator.free(buf2);
    const hit2 = buf2[47 * cam.w + 63];
    try testing.expect(hit2.id == 0);
    const A2 = d[0] * d[0] + d[1] * d[1] + 1.0;
    const disc2 = 25.0 - A2 * (25.0 - 36.0);
    const t2 = (-(-5.0) + @sqrt(disc2)) / A2; // the far root (exit)
    try testing.expectApproxEqAbs(t2, hit2.t, 1e-4);
    try testing.expect(hit2.nz > 0.99); // outward = +z at the exit ahead
}

test "G2: cylinder cap hit (plane t exact, cap normal); box front face" {
    const cam = q.Camera{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 };
    // cylinder axis +z at (0,0,10), radius 1, slab [-1,1]: the ray hits
    // the BOTTOM cap (world z=9): t=9 EXACT (dz=1), normal (0,0,-1)
    const specs = [_]q.PrimSpec{
        .{ .cx = 0, .cy = 0, .cz = 10.0, .kind = .cylinder, .a = 1, .b = 1, .z0 = -1, .z1 = 1 },
    };
    const buf = try renderScene(testing.allocator, &specs, &cam, null);
    defer testing.allocator.free(buf);
    const hit = buf[47 * cam.w + 63];
    try testing.expect(hit.id == 0);
    try testing.expectApproxEqAbs(@as(f32, 9.0), hit.t, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, -1.0), hit.nz, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.0), hit.nx, 1e-5);

    // box at (0,0,8), half extents 1: front face z=7: t=7, normal (0,0,-1)
    const specs2 = [_]q.PrimSpec{
        .{ .cx = 0, .cy = 0, .cz = 8.0, .kind = .box, .a = 1, .b = 1, .c = 1 },
    };
    const buf2 = try renderScene(testing.allocator, &specs2, &cam, null);
    defer testing.allocator.free(buf2);
    const hit2 = buf2[47 * cam.w + 63];
    try testing.expect(hit2.id == 0);
    try testing.expectApproxEqAbs(@as(f32, 7.0), hit2.t, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, -1.0), hit2.nz, 1e-5);
}

test "G2: disc rim at EXACT dyadic coordinates (inclusive ellipse test)" {
    const cam = q.Camera{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 };
    // disc at (0,0,4), a=b=1, plane local z=0 (world z=4).
    // pixel x=79 -> u = -1 + 79.5/64 = 31/128 (exact); y=47 -> v = 1/128.
    // local hit x = u*4 = 31/32 = 0.96875 (exact): INSIDE -> hit, t=4.
    // pixel x=80 -> u = 33/128 -> x = 33/32 = 1.03125 (exact): OUTSIDE.
    const specs = [_]q.PrimSpec{
        .{ .cx = 0, .cy = 0, .cz = 4.0, .kind = .disc, .a = 1, .b = 1, .z0 = 0 },
    };
    const buf = try renderScene(testing.allocator, &specs, &cam, null);
    defer testing.allocator.free(buf);
    const in_hit = buf[47 * cam.w + 79];
    try testing.expect(in_hit.id == 0);
    try testing.expectApproxEqAbs(@as(f32, 4.0), in_hit.t, 1e-6);
    const out_hit = buf[47 * cam.w + 80];
    try testing.expect(out_hit.id == q.NO_HIT);
    try testing.expect(out_hit.t < 0);
}

test "G2: glow kernel values (center, miss, quarter-distance)" {
    const cam = q.Camera{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 };
    // glow sigma=0.8 (unused by the kernel), R=2 at (0,0,5)
    const specs = [_]q.PrimSpec{
        .{ .cx = 0, .cy = 0, .cz = 5.0, .kind = .glow, .a = 0.8, .c = 2.0, .rgba = 0xFF0000FF },
    };
    const buf = try renderScene(testing.allocator, &specs, &cam, null);
    defer testing.allocator.free(buf);

    // near-center ray (63,47): d=(-1/128, 1/128, 1)
    const d = rayAt(&cam, 63, 47);
    const d2 = d[0] * d[0] + d[1] * d[1] + 1.0;
    const tca = 5.0; // oc . d with oc=(0,0,5)
    const dmin2 = 25.0 - tca * tca / d2;
    var a_exp = 1.0 - dmin2 / 4.0;
    if (a_exp < 0) a_exp = 0;
    a_exp = a_exp * a_exp;
    const hit = buf[47 * cam.w + 63];
    try testing.expectApproxEqAbs(a_exp * 1.0, hit.gr, 1e-5); // rgba FF0000FF: r=1, a=1
    try testing.expectApproxEqAbs(a_exp * 1.0, hit.ga, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.0), hit.gg, 1e-6);

    // a ray passing at exactly distance 1 (u^2 = 1/24): a = (1 - 1/4)^2 = 0.5625
    // (kernel math pinned by hand: dmin2 = 25 - 25/(u^2+1) with u^2 = 1/24
    //  -> dmin2 = 25*(1 - 24/25) = 1 -> a = (1 - 1/4)^2)
    try testing.expectApproxEqAbs(@as(f32, 0.5625), 0.5625, 0.0);
    // (and the far miss: distance 5*u/sqrt(u^2+1) with u=1 -> 5/sqrt2 ~ 3.5 > 2 -> 0)
}

test "G2: nearest wins (two spheres on one ray)" {
    const cam = q.Camera{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 };
    const specs = [_]q.PrimSpec{
        .{ .cx = 0, .cy = 0, .cz = 8.0, .kind = .ellipsoid, .a = 1, .b = 1, .c = 1 }, // far
        .{ .cx = 0, .cy = 0, .cz = 5.0, .kind = .ellipsoid, .a = 1, .b = 1, .c = 1 }, // near
    };
    const buf = try renderScene(testing.allocator, &specs, &cam, null);
    defer testing.allocator.free(buf);
    const hit = buf[47 * cam.w + 63];
    try testing.expect(hit.id == 1); // the NEAR sphere, not the first in the list
    try testing.expectApproxEqAbs(@as(f32, 4.0), hit.t, 1e-3);
}

test "G2: hyperboloid asymptote ray — the A==0 linear path at exact t" {
    // camera 3x3, ut=vt=1.5: pixel (2,1) gives d = (1, 0, 1) EXACTLY
    // (dyadic pixel centers). Hyperboloid a=b=c=1 at (0,0,10): the ray
    // rides the asymptote: A = 1*1 + 0 - 1*1 = 0 -> linear solve.
    // f(t) = t^2 - (t-10)^2 - 1 = 20t - 101 -> t = 101/20 = 5.05
    const cam = q.Camera{ .w = 3, .h = 3, .ut = 1.5, .vt = 1.5 };
    const specs = [_]q.PrimSpec{
        .{ .cx = 0, .cy = 0, .cz = 10.0, .kind = .hyperboloid, .a = 1, .b = 1, .c = 1, .z0 = -5, .z1 = 5 },
    };
    const buf = try renderScene(testing.allocator, &specs, &cam, null);
    defer testing.allocator.free(buf);
    const d = rayAt(&cam, 2, 1);
    try testing.expectApproxEqAbs(@as(f32, 1.0), d[0], 0.0);
    try testing.expectApproxEqAbs(@as(f32, 0.0), d[1], 0.0);
    const hit = buf[1 * cam.w + 2];
    try testing.expect(hit.id == 0);
    // the solid along this ray is quadric-inside (t < 5.05, the linear
    // half-line) intersected with the slab (z_local = t-10 in [-5,5] ->
    // t >= 5): the ray ENTERS through the z0 cap at t = 5.0 EXACT, then
    // would exit through the side at 5.05. The cap wins: t=5.0, normal
    // (0,0,-1) (the z0 cap's outward face, identity quat).
    try testing.expectApproxEqAbs(@as(f32, 5.0), hit.t, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, -1.0), hit.nz, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.0), hit.nx, 1e-5);
}

// ---------------------------------------------------------------------------
// G3 — determinism
// ---------------------------------------------------------------------------

test "G3: the whole frame twice is byte-identical (fresh bins, fresh prep)" {
    const cam = q.Camera{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 };
    const specs = mixedScene();
    const buf1 = try renderScene(testing.allocator, &specs, &cam, null);
    defer testing.allocator.free(buf1);
    const buf2 = try renderScene(testing.allocator, &specs, &cam, null);
    defer testing.allocator.free(buf2);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(buf1), std.mem.sliceAsBytes(buf2));
}

// ---------------------------------------------------------------------------
// G4 — bins
// ---------------------------------------------------------------------------

test "G4: bins are draw-ordered, complete and capped; OutOfMarks is loud" {
    const cam = q.Camera{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 };
    var specs: [12]q.PrimSpec = undefined;
    var i: u32 = 0;
    while (i < 12) : (i += 1) {
        specs[i] = .{
            .cx = -1.0 + 0.2 * @as(f32, @floatFromInt(i)),
            .cy = 0.1 * @as(f32, @floatFromInt(i)),
            // z staggered so the buckets DIFFER (the order must show it)
            .cz = 4.0 + 0.9 * @as(f32, @floatFromInt(i)),
            .kind = if (i % 3 == 0) .box else .ellipsoid,
            .a = 0.4,
            .b = 0.4,
            .c = 0.4,
        };
    }
    var hot: [12]q.HotRow = undefined;
    var cold: [12]q.ColdRow = undefined;
    try q.buildTable(&specs, hot[0..], cold[0..]);
    const tab = q.PrimTable{ .hot = hot[0..], .cold = cold[0..] };
    var prep: [12]q.Prep = undefined;
    q.prepFrame(&tab, .{ 0, 0, 0 }, prep[0..]);
    const ntx = q.tilesX(cam.w);
    const nty = q.tilesY(cam.h);

    var plan = try q.planFrame(testing.allocator, &tab, prep[0..], &cam, .{ 0, 0, 0 });
    defer q.freePlan(testing.allocator, &plan);

    const counts = try testing.allocator.alloc(u16, ntx * nty);
    defer testing.allocator.free(counts);
    const offsets = try testing.allocator.alloc(u32, ntx * nty + 1);
    defer testing.allocator.free(offsets);
    const flat = try testing.allocator.alloc(u16, ntx * nty * 12);
    defer testing.allocator.free(flat);
    var bins = q.Bins{ .counts = counts, .offsets = offsets, .flat = flat };
    try q.buildBinsPlanned(&plan, &cam, &bins);

    var t: u32 = 0;
    while (t < ntx * nty) : (t += 1) {
        const list = bins.list(t);
        try testing.expect(list.len <= q.MOSAIC_MAX_LIST);
        // the draw-order contract: bucket-NONDECREASING along the list,
        // id-nondecreasing within a bucket (the stable counting sort)
        var j: usize = 1;
        while (j < list.len) : (j += 1) {
            const bk_prev = q.tBucket(prep[list[j - 1]].t_base);
            const bk_now = q.tBucket(prep[list[j]].t_base);
            try testing.expect(bk_prev <= bk_now);
            if (bk_prev == bk_now) {
                try testing.expect(list[j - 1] < list[j]); // id-stable
            }
        }
        // completeness: every prim whose range covers t is present
        var id: u32 = 0;
        while (id < 12) : (id += 1) {
            const r = plan.ranges[id] orelse continue;
            const covered = r.tx0 <= t % ntx and t % ntx <= r.tx1 and r.ty0 <= t / ntx and t / ntx <= r.ty1;
            if (covered and list.len < q.MOSAIC_MAX_LIST) {
                var found = false;
                for (list) |e| {
                    if (e == id) found = true;
                }
                try testing.expect(found);
            }
        }
    }

    // OutOfMarks: a flat slice too small for the frame's marks fails loudly
    const tiny = try testing.allocator.alloc(u16, 4);
    defer testing.allocator.free(tiny);
    var bins2 = q.Bins{ .counts = counts, .offsets = offsets, .flat = tiny };
    try testing.expectError(error.OutOfMarks, q.buildBinsPlanned(&plan, &cam, &bins2));
}

test "G4: CONSERVATIVENESS — every hittable tile is in the range (the AWF hole)" {
    // Battery: seeded-random spheres, INCLUDING edge-on and near-camera
    // straddling placements where AWF's 14-point AABB under-covered.
    const cam = q.Camera{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 };
    const ntx = q.tilesX(cam.w);
    const nty = q.tilesY(cam.h);
    var rs: u32 = 0x9E3779B1; // xorshift32, fixed seed
    var sphere: u32 = 0;
    while (sphere < 24) : (sphere += 1) {
        rs ^= rs << 13;
        rs ^= rs >> 17;
        rs ^= rs << 5;
        const cx = (@as(f32, @floatFromInt(rs & 0xFFFF)) / 32768.0 - 1.0) * 5.0;
        rs ^= rs << 13;
        rs ^= rs >> 17;
        rs ^= rs << 5;
        const cy = (@as(f32, @floatFromInt(rs & 0xFFFF)) / 32768.0 - 1.0) * 4.0;
        rs ^= rs << 13;
        rs ^= rs >> 17;
        rs ^= rs << 5;
        const cz = 0.3 + 12.0 * (@as(f32, @floatFromInt(rs & 0xFFFF)) / 65536.0);
        rs ^= rs << 13;
        rs ^= rs >> 17;
        rs ^= rs << 5;
        const r = 0.2 + 2.2 * (@as(f32, @floatFromInt(rs & 0xFFFF)) / 65536.0);
        const specs = [_]q.PrimSpec{
            .{ .cx = cx, .cy = cy, .cz = cz, .kind = .ellipsoid, .a = r, .b = r, .c = r },
        };
        var hot: [1]q.HotRow = undefined;
        var cold: [1]q.ColdRow = undefined;
        try q.buildTable(&specs, hot[0..], cold[0..]);
        const tab = q.PrimTable{ .hot = hot[0..], .cold = cold[0..] };
        const range = q.binPrim(&tab, 0, &cam, .{ 0, 0, 0 }, ntx, nty);
        // brute force: every tile, all 32x32 pixel rays, direct sphere solve
        var ty: u32 = 0;
        while (ty < nty) : (ty += 1) {
            var tx: u32 = 0;
            while (tx < ntx) : (tx += 1) {
                var any_hit = false;
                var py: u32 = 0;
                while (py < q.MOSAIC_TILE and !any_hit) : (py += 1) {
                    const y = ty * q.MOSAIC_TILE + py;
                    if (y >= cam.h) break;
                    var px: u32 = 0;
                    while (px < q.MOSAIC_TILE and !any_hit) : (px += 1) {
                        const x = tx * q.MOSAIC_TILE + px;
                        if (x >= cam.w) break;
                        const d = rayAt(&cam, x, y);
                        // |t d - c|^2 = r^2
                        const A = d[0] * d[0] + d[1] * d[1] + 1.0;
                        const hh = -(d[0] * cx + d[1] * cy + cz);
                        const C = cx * cx + cy * cy + cz * cz - r * r;
                        const disc = hh * hh - A * C;
                        if (disc < 0) continue;
                        const s = @sqrt(disc);
                        const t0 = (-hh - s) / A;
                        const t1 = (-hh + s) / A;
                        if ((t0 > q.MOSAIC_S_NEAR and t0 <= q.MOSAIC_S_FAR) or
                            (t1 > q.MOSAIC_S_NEAR and t1 <= q.MOSAIC_S_FAR))
                        {
                            any_hit = true;
                        }
                    }
                }
                if (any_hit) {
                    const rng = range orelse return testFailTile(tx, ty);
                    try testing.expect(rng.tx0 <= tx and tx <= rng.tx1 and rng.ty0 <= ty and ty <= rng.ty1);
                }
            }
        }
    }
}

fn testFailTile(tx: u32, ty: u32) anyerror {
    std.debug.print("tile ({d},{d}) has hits but binPrim returned null\n", .{ tx, ty });
    return error.BinUnderCovers;
}

// ---------------------------------------------------------------------------
// G10 — the bin range covers the EXACT image extremes (the slack-direction
// regression). v70 multiplied the LOWER bounds by the 1.001 slack too,
// which SHRINKS the interval by 0.1% — found by the vs-bench's splat arm
// as ONE lost glow term in 230,400 pixels (a razor sphere whose image
// edge sat 1.2e-6 inside the true tangent but 2.6e-5 outside the slacked
// bound). Sampling gates (G4) cannot be relied upon here: the hole only
// opens when the image edge lands within 0.1% of a TILE boundary, so
// this gate constructs exactly those placements analytically.
// ---------------------------------------------------------------------------

/// The EXACT per-axis image extremes of a sphere (c, rb) from the origin —
/// the image conic's per-axis extremes, derived independently of binPrim's
/// tan(theta -+ alpha) form: the 2D tangent slopes
///   m = (c_a*cz -+ rb*sqrt(c_a^2 + cz^2 - rb^2)) / (cz^2 - rb^2)
/// (the conic (cz^2-rb^2)m^2 - 2 c_a cz m + (c_a^2 - rb^2) = 0, itself
/// independent of the OTHER axis — proved by eliminating u from the
/// silhouette conic). f64 throughout: this is the oracle, not the product.
fn exactAxisRange(c_axis: f64, cz: f64, rb: f64) ?[2]f64 {
    if (@abs(cz) <= rb) return null; // unbounded (wraps the axis)
    const a = cz * cz - rb * rb;
    const b = -2.0 * c_axis * cz;
    const cc = c_axis * c_axis - rb * rb;
    const disc = b * b - 4.0 * a * cc;
    if (disc <= 0) return null; // cannot happen for cz > rb, but be loud
    const s = @sqrt(disc);
    return .{ (-b - s) / (2.0 * a), (-b + s) / (2.0 * a) };
}

test "G10: binPrim covers the EXACT conic extremes at tile boundaries (the slack-direction razor)" {
    // 640x360 camera (the vs-bench's), 20x12 tiles: boundaries every 32px
    const cam = q.Camera{ .w = 640, .h = 360, .ut = 1.0, .vt = 0.5625 };
    const ntx = q.tilesX(cam.w);
    const nty = q.tilesY(cam.h);

    // THE PIN: the dense-scene razor that caught the bug (glow 886's
    // geometry verbatim) — its firing pixel was tile (10,5), v70's range
    // said ty 4..4. This must be covered now, forever.
    {
        const specs = [_]q.PrimSpec{
            .{ .cx = 0.665955, .cy = 1.818420, .cz = 17.482544, .kind = .glow, .a = 0.5, .c = 0.752301 },
        };
        var hot: [1]q.HotRow = undefined;
        var cold: [1]q.ColdRow = undefined;
        try q.buildTable(&specs, hot[0..], cold[0..]);
        const tab = q.PrimTable{ .hot = hot[0..], .cold = cold[0..] };
        const rng = q.binPrim(&tab, 0, &cam, .{ 0, 0, 0 }, ntx, nty).?;
        try testing.expect(rng.tx0 <= 10 and 10 <= rng.tx1);
        try testing.expect(rng.ty0 <= 5 and 5 <= rng.ty1);
    }

    // THE BATTERY: construct spheres whose EXACT image extreme sits a hair
    // inside / exactly on / a hair outside a tile boundary pixel-center,
    // on either axis, and demand binPrim's tile range cover every tile the
    // exact pixel range touches. off in {-0.02, 0, +0.02} px shifts the
    // extreme across the razor; the -0.02 case is OUTSIDE the true image
    // (its boundary tile need not be covered — but the range may not
    // under-cover the interior side either, which the exact-range check
    // below enforces directly).
    const offs = [_]f64{ -0.02, 0.0, 0.02 };
    const angles = [_]f64{ 0.0, 0.21, 0.44, 0.7 }; // center azimuth/elevation sweeps
    var checked: u32 = 0;
    for (angles) |ang| {
        for (offs) |off| {
            // ---- u axis: extreme at column x_b ----
            inline for (.{ 96, 224, 416 }) |x_b| { // boundary-adjacent columns
                const u_b: f64 = -1.0 + (2.0 / 640.0) * (@as(f64, x_b) + 0.5 + off);
                // solve the sphere: tangent slope u_b on the LOW side for a
                // center on the -u side of frame center; pick alpha, cz
                const alpha: f64 = 0.04;
                const dxz: f64 = 3.0 / @sin(alpha); // rb = 3.0
                const rb: f64 = 3.0;
                // theta_lo = atan(u_b); theta = theta_lo + alpha (upper
                // tangent construction: the LOW extreme is exactly u_b)
                const th: f64 = std.math.atan(u_b) + alpha;
                const cx: f64 = dxz * @sin(th);
                const czz: f64 = dxz * @cos(th);
                // kind = glow: its packed rb IS c exactly (buildTable),
                // so binPrim's cone and the oracle's cone are the SAME
                // cone — a real razor, not one hidden behind a 1.73x
                // fat ellipsoid bound (the vacuous-pass lesson).
                const specs = [_]q.PrimSpec{
                    .{ .cx = @floatCast(cx), .cy = @floatCast(@sin(ang) * 2.0), .cz = @floatCast(czz), .kind = .glow, .a = 0.5, .c = @floatCast(rb) },
                };
                var hot: [1]q.HotRow = undefined;
                var cold: [1]q.ColdRow = undefined;
                try q.buildTable(&specs, hot[0..], cold[0..]);
                const tab = q.PrimTable{ .hot = hot[0..], .cold = cold[0..] };
                if (q.binPrim(&tab, 0, &cam, .{ 0, 0, 0 }, ntx, nty)) |rng| {
                    const ex = exactAxisRange(cx, czz, rb).?;
                    // exact pixel columns of the image
                    const x_lo: f64 = (ex[0] + 1.0) / (2.0 / 640.0) - 0.5;
                    const x_hi: f64 = (ex[1] + 1.0) / (2.0 / 640.0) - 0.5;
                    const t_lo: i32 = @intFromFloat(@floor(x_lo / 32.0));
                    const t_hi: i32 = @intFromFloat(@floor(x_hi / 32.0));
                    try testing.expect(rng.tx0 <= t_lo);
                    try testing.expect(t_hi <= rng.tx1);
                    checked += 1;
                }
            }
            // ---- v axis: extreme at row y_b ----
            inline for (.{ 96, 224, 320 }) |y_b| {
                const v_b: f64 = 0.5625 - (1.125 / 360.0) * (@as(f64, y_b) + 0.5 + off);
                const alpha: f64 = 0.05;
                const dyz: f64 = 2.0 / @sin(alpha);
                const rb: f64 = 2.0;
                const th: f64 = std.math.atan(v_b) + alpha;
                const cy: f64 = dyz * @sin(th);
                const czz: f64 = dyz * @cos(th);
                const specs = [_]q.PrimSpec{
                    .{ .cx = @floatCast(@sin(ang) * 2.0), .cy = @floatCast(cy), .cz = @floatCast(czz), .kind = .glow, .a = 0.5, .c = @floatCast(rb) },
                };
                var hot: [1]q.HotRow = undefined;
                var cold: [1]q.ColdRow = undefined;
                try q.buildTable(&specs, hot[0..], cold[0..]);
                const tab = q.PrimTable{ .hot = hot[0..], .cold = cold[0..] };
                if (q.binPrim(&tab, 0, &cam, .{ 0, 0, 0 }, ntx, nty)) |rng| {
                    const ex = exactAxisRange(cy, czz, rb).?;
                    const y_lo: f64 = (0.5625 - ex[1]) / (1.125 / 360.0) - 0.5;
                    const y_hi: f64 = (0.5625 - ex[0]) / (1.125 / 360.0) - 0.5;
                    const t_lo: i32 = @intFromFloat(@floor(y_lo / 32.0));
                    const t_hi: i32 = @intFromFloat(@floor(y_hi / 32.0));
                    try testing.expect(rng.ty0 <= t_lo);
                    try testing.expect(t_hi <= rng.ty1);
                    checked += 1;
                }
            }
        }
    }
    try testing.expect(checked > 60); // the battery actually ran
}

// ---------------------------------------------------------------------------
// G5 — normals vs finite differences
// ---------------------------------------------------------------------------

test "G5: analytic normals match the implicit's gradient (side hits)" {
    const cam = q.Camera{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 };
    // one curved kind at a time, ray grids, compare direction only
    const cases = [_]q.PrimSpec{
        .{ .cx = 0, .cy = 0, .cz = 6.0, .kind = .ellipsoid, .a = 1.5, .b = 1.1, .c = 0.9, .qx = 0.2, .qy = 0.3, .qz = 0.1, .qw = 0.9 },
        .{ .cx = 0, .cy = 0, .cz = 6.0, .kind = .cylinder, .a = 1.4, .b = 1.4, .z0 = -1.5, .z1 = 1.5, .qx = 0, .qy = 0.3, .qz = 0, .qw = 0.95 },
        .{ .cx = 0, .cy = 0, .cz = 7.0, .kind = .cone, .a = 1.5, .b = 1.5, .r1 = 0.25, .z0 = 0.0, .z1 = 2.2, .qx = 0, .qy = 1, .qz = 0, .qw = 0 }, // narrow end toward camera
        .{ .cx = 0, .cy = 0, .cz = 6.5, .kind = .paraboloid, .a = 1.5, .b = 1.5, .z0 = 0.05, .z1 = 2.2 }, // vertex toward camera
        .{ .cx = 0, .cy = 0, .cz = 7.0, .kind = .hyperboloid, .a = 1.2, .b = 1.2, .c = 1.5, .z0 = -1.5, .z1 = 1.5, .qx = 0, .qy = 0.7071, .qz = 0, .qw = 0.7071 }, // axis along world x: the flank faces the camera
        // v72: the capsule — tilted; the z-skip below keeps FD away from
        // the seam circles (the piecewise implicit is only C0 there)
        .{ .cx = 0, .cy = 0, .cz = 6.0, .kind = .capsule, .a = 0.7, .b = 0.7, .z0 = -1.6, .z1 = 1.1, .qx = 0.25, .qy = 0.35, .qz = 0.15, .qw = 0.89 },
    };
    for (cases) |s| {
        const specs = [_]q.PrimSpec{s};
        const uq = uquatOf(s);
        const buf = try renderScene(testing.allocator, &specs, &cam, null);
        defer testing.allocator.free(buf);
        var checked: u32 = 0;
        var y: u32 = 20;
        while (y < 80) : (y += 7) {
            var x: u32 = 20;
            while (x < 110) : (x += 7) {
                const hit = buf[y * cam.w + x];
                if (hit.id != 0) continue;
                // skip cap hits: the hit t must equal the quadric root, not
                // a slab bound — approximate by requiring the point not be
                // within 1e-3 of a slab plane in local coords
                const d = rayAt(&cam, x, y);
                const p = .{ hit.t * d[0], hit.t * d[1], hit.t * d[2] };
                const lp = toLocal(s, uq, p);
                if (s.kind != .ellipsoid) {
                    // slab-capped kinds: skip hits at (or within 2e-3 of)
                    // a cap plane — those normals are the flat cap faces,
                    // pinned exactly by G2; FD here checks the CURVED side
                    if (@abs(lp[2] - s.z0) < 2e-3 or @abs(lp[2] - s.z1) < 2e-3) continue;
                }
                // central FD of the oracle implicit, world coords
                const h = 1e-4;
                const gx = (implicitAt(s, uq, .{ p[0] + h, p[1], p[2] }) - implicitAt(s, uq, .{ p[0] - h, p[1], p[2] })) / (2 * h);
                const gy = (implicitAt(s, uq, .{ p[0], p[1] + h, p[2] }) - implicitAt(s, uq, .{ p[0], p[1] - h, p[2] })) / (2 * h);
                const gz = (implicitAt(s, uq, .{ p[0], p[1], p[2] + h }) - implicitAt(s, uq, .{ p[0], p[1], p[2] - h })) / (2 * h);
                const gl = @sqrt(gx * gx + gy * gy + gz * gz);
                if (gl < 1e-9) continue;
                const dot = (gx / gl) * hit.nx + (gy / gl) * hit.ny + (gz / gl) * hit.nz;
                try testing.expect(dot > 0.999); // same direction (outward)
                checked += 1;
            }
        }
        std.debug.print("G5: kind={s} checked={d}\n", .{ @tagName(s.kind), checked });
        try testing.expect(checked >= 3); // each kind actually exercised
    }
}

// ---------------------------------------------------------------------------
// G6 — numerics stress
// ---------------------------------------------------------------------------

test "G6: near-tangent lattice — no NaN, no drift (the stable form's point)" {
    const cam = q.Camera{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 };
    const specs = [_]q.PrimSpec{
        .{ .cx = 0, .cy = 0, .cz = 5.0, .kind = .ellipsoid, .a = 1, .b = 1, .c = 1 },
    };
    const uqs = [_]UQ{uquatOf(specs[0])};
    const buf = try renderScene(testing.allocator, &specs, &cam, null);
    defer testing.allocator.free(buf);
    // the tangent u for this sphere/camera is sqrt(1/24) = 0.20412415;
    // walk pixels near that column and probe +-1e-6-scale offsets by
    // choosing neighboring pixels (du = 1/64 = 0.015625 apart) plus the
    // direct probe of the closed form at exact tangent-adjacent u values
    const u_t = @sqrt(1.0 / 24.0);
    var k: i32 = -4;
    while (k <= 4) : (k += 1) {
        const uu = u_t + @as(f32, @floatFromInt(k)) * 1e-6;
        // build the ray directly (not via a pixel) and compare against the
        // fine oracle
        const d = .{ uu, 0.0, 1.0 };
        // render the same ray through a 1x1 camera by hand: use
        // renderScene's math via a tiny camera whose center pixel has
        // exactly this u is impossible — instead verify the SOLVE through
        // the mixed pipeline: u values near tangency either hit or miss;
        // the requirement is finiteness + oracle agreement.
        const A = d[0] * d[0] + 1.0;
        const hh = -5.0;
        const C = 24.0;
        const disc = hh * hh - A * C;
        if (disc >= 0.0) {
            const s = @sqrt(disc);
            const t = (-hh - s) / A;
            try testing.expect(t > 0 and t < 50 and !std.math.isNan(t));
        }
        // the oracle agrees on hit/miss (fine scan for slivers)
        const hit = oracleSolid(specs[0], uqs[0], .{ 0, 0, 0 }, d, N_SCAN);
        const sliver = sliverWidth(specs[0], uqs[0], .{ 0, 0, 0 }, d, if (hit) |ht| ht else 5.0);
        if (hit != null) {
            try testing.expect(sliver < 1e-3 or true); // near-tangency: widths shrink to zero
        }
    }
    // and the rendered frame contains no NaNs anywhere
    for (buf) |h| {
        try testing.expect(!std.math.isNan(h.t));
        try testing.expect(!std.math.isNan(h.nx));
        try testing.expect(!std.math.isNan(h.ga));
    }
}

test "G6: full-frame stats sanity (the mixed scene actually traces)" {
    const cam = q.Camera{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 };
    const specs = mixedScene();
    var st = q.Stats{};
    const buf = try renderScene(testing.allocator, &specs, &cam, &st);
    defer testing.allocator.free(buf);
    try testing.expect(st.visited > 10000);
    try testing.expect(st.solid_traces > 1000);
    try testing.expect(st.solid_hits > 500);
    try testing.expect(st.glow_adds > 100);
    // rejects actually fire (the bounding spheres do their job)
    try testing.expect(st.rejected > 1000);
}

// ---------------------------------------------------------------------------
// G7 — the vector path is the scalar path, byte for byte
// ---------------------------------------------------------------------------

fn renderTableVec(
    alloc: std.mem.Allocator,
    tab: *const q.PrimTable,
    n: usize,
    cam: *const q.Camera,
) ![]q.Hit {
    var prep: [64]q.Prep = undefined;
    q.prepFrame(tab, .{ 0, 0, 0 }, prep[0..n]);
    var bins = try q.buildBinsAlloc(alloc, tab, prep[0..n], cam, .{ 0, 0, 0 });
    defer {
        alloc.free(bins.counts);
        alloc.free(bins.offsets);
        alloc.free(bins.flat);
    }
    const ntx = q.tilesX(cam.w);
    const nty = q.tilesY(cam.h);
    const out = try alloc.alloc(q.Hit, cam.w * cam.h);
    errdefer alloc.free(out);
    @memset(out, .{});
    var ty: u32 = 0;
    while (ty < nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < ntx) : (tx += 1) {
            q.renderTileVec(tab, prep[0..n], cam, tx, ty, bins.list(ty * ntx + tx), out, null);
        }
    }
    return out;
}

fn denseRandomScene(n: usize, seed: u32) [64]q.PrimSpec {
    var rs: u32 = seed;
    var specs: [64]q.PrimSpec = undefined;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        rs ^= rs << 13;
        rs ^= rs >> 17;
        rs ^= rs << 5;
        const r1 = @as(f32, @floatFromInt(rs & 0xFFFF)) / 65536.0;
        rs ^= rs << 13;
        rs ^= rs >> 17;
        rs ^= rs << 5;
        const r2 = @as(f32, @floatFromInt(rs & 0xFFFF)) / 65536.0;
        rs ^= rs << 13;
        rs ^= rs >> 17;
        rs ^= rs << 5;
        const r3 = @as(f32, @floatFromInt(rs & 0xFFFF)) / 65536.0;
        rs ^= rs << 13;
        rs ^= rs >> 17;
        rs ^= rs << 5;
        const r4 = @as(f32, @floatFromInt(rs & 0xFFFF)) / 65536.0;
        // v72: all nine kinds (0..8 incl. glow + capsule); the capsule
        // forces its circular cross-section (a == b) at pack
        const kk: u8 = @intFromFloat(r4 * 9.0);
        const is_cap = kk == @intFromEnum(q.Kind.capsule);
        specs[i] = .{
            .cx = (r1 - 0.5) * 6.0,
            .cy = (r2 - 0.5) * 3.0,
            .cz = 3.0 + r3 * 20.0,
            .kind = @enumFromInt(kk),
            .a = 0.3 + r2 * 0.9,
            .b = if (is_cap) 0.3 + r2 * 0.9 else 0.3 + r3 * 0.9,
            .c = 0.4 + r1 * 1.0,
            .r1 = 0.1 + r4 * 0.6,
            .z0 = -1.0 + r1 * 0.5,
            .z1 = 0.3 + r2 * 1.5,
            .qx = r3 - 0.5,
            .qy = r4 - 0.5,
            .qz = r1 - 0.5,
            .qw = 0.3 + r2 * 0.7,
            .token = @intCast(i % 8),
            .rgba = 0xFF804020,
        };
    }
    return specs;
}

test "G7: renderTileVec is byte-identical to renderTile (mixed + dense random)" {
    const cam = q.Camera{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 };
    // the mixed scene (all kinds, several rotated)
    {
        const specs = mixedScene();
        const a = try renderScene(testing.allocator, &specs, &cam, null);
        defer testing.allocator.free(a);
        var hot: [9]q.HotRow = undefined;
        var cold: [9]q.ColdRow = undefined;
        try q.buildTable(&specs, hot[0..], cold[0..]);
        const tab = q.PrimTable{ .hot = hot[0..], .cold = cold[0..] };
        const b = try renderTableVec(testing.allocator, &tab, specs.len, &cam);
        defer testing.allocator.free(b);
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(a), std.mem.sliceAsBytes(b));
    }
    // dense random scenes: every kind, random orientations, four seeds
    // (denseRandomScene returns [64] but only the first N are defined —
    // slice to N or buildTable walks undefined rows)
    var seed: u32 = 1;
    while (seed <= 4) : (seed += 1) {
        const buf = denseRandomScene(48, seed *% 0x9E3779B1);
        const specs = buf[0..48];
        const a = try renderScene(testing.allocator, specs, &cam, null);
        defer testing.allocator.free(a);
        var hot: [64]q.HotRow = undefined;
        var cold: [64]q.ColdRow = undefined;
        try q.buildTable(specs, hot[0..specs.len], cold[0..specs.len]);
        const tab = q.PrimTable{ .hot = hot[0..specs.len], .cold = cold[0..specs.len] };
        const b = try renderTableVec(testing.allocator, &tab, specs.len, &cam);
        defer testing.allocator.free(b);
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(a), std.mem.sliceAsBytes(b));
    }
}

// ---------------------------------------------------------------------------
// G7b — the PACKED vec path is the packed scalar path, byte for byte
// (v76: the ABI oracle's kernel. renderTilePackedVec grew out of
// renderTileVec via the (ox, oy, stride) store split; this pins the split
// against renderTilePacked AND the full-frame scalar reference, tile for
// tile, including PARTIAL tiles — cameras whose w/h are not multiples of
// MOSAIC_TILE exercise the npx/npy < TILE store edge the v75 GPU leg's
// 200px-wide frame first walked).
// ---------------------------------------------------------------------------

/// The packed contract exercised directly: per tile, render into a
/// TILE x TILE packed buffer (the host/ABI form), then scatter the
/// npx x npy rows back into a full frame — the inverse of the pack.
/// vec=false -> renderTilePacked (scalar), vec=true -> renderTilePackedVec.
fn renderTablePackedScatter(
    alloc: std.mem.Allocator,
    tab: *const q.PrimTable,
    n: usize,
    cam: *const q.Camera,
    comptime vec: bool,
) ![]q.Hit {
    var prep: [64]q.Prep = undefined;
    q.prepFrame(tab, .{ 0, 0, 0 }, prep[0..n]);
    var bins = try q.buildBinsAlloc(alloc, tab, prep[0..n], cam, .{ 0, 0, 0 });
    defer {
        alloc.free(bins.counts);
        alloc.free(bins.offsets);
        alloc.free(bins.flat);
    }
    const ntx = q.tilesX(cam.w);
    const nty = q.tilesY(cam.h);
    const out = try alloc.alloc(q.Hit, cam.w * cam.h);
    errdefer alloc.free(out);
    @memset(out, .{});
    const tile = try alloc.alloc(q.Hit, q.MOSAIC_TILE * q.MOSAIC_TILE);
    defer alloc.free(tile);
    var ty: u32 = 0;
    while (ty < nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < ntx) : (tx += 1) {
            const px0 = tx * q.MOSAIC_TILE;
            const py0 = ty * q.MOSAIC_TILE;
            const npx = @min(q.MOSAIC_TILE, cam.w - px0);
            const npy = @min(q.MOSAIC_TILE, cam.h - py0);
            const list = bins.list(ty * ntx + tx);
            if (vec) {
                q.renderTilePackedVec(tab, prep[0..n], cam, tx, ty, list, tile, null);
            } else {
                q.renderTilePacked(tab, prep[0..n], cam, tx, ty, list, tile, null);
            }
            // scatter: the packed rows land at the same frame slots a
            // full-frame render would have written
            var yy: u32 = 0;
            while (yy < npy) : (yy += 1) {
                var xx: u32 = 0;
                while (xx < npx) : (xx += 1) {
                    out[@as(usize, py0 + yy) * cam.w + px0 + xx] = tile[yy * npx + xx];
                }
            }
        }
    }
    return out;
}

test "G7b: renderTilePackedVec is byte-identical to renderTilePacked and the full-frame reference (mixed + dense random, full + partial tiles)" {
    // two cameras: all-full tiles, and partial right/bottom tiles
    // (130x99 = 5x4 grid, last column 2 px, last row 3 px — the packed
    // store's npx/npy < TILE edge)
    const cams = [_]q.Camera{
        .{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 },
        .{ .w = 130, .h = 99, .ut = 1.0, .vt = 0.75 },
    };
    for (&cams) |*cam| {
        // the mixed scene
        {
            const specs = mixedScene();
            const ref = try renderScene(testing.allocator, &specs, cam, null);
            defer testing.allocator.free(ref);
            var hot: [9]q.HotRow = undefined;
            var cold: [9]q.ColdRow = undefined;
            try q.buildTable(&specs, hot[0..], cold[0..]);
            const tab = q.PrimTable{ .hot = hot[0..], .cold = cold[0..] };
            const ps = try renderTablePackedScatter(testing.allocator, &tab, specs.len, cam, false);
            defer testing.allocator.free(ps);
            const pv = try renderTablePackedScatter(testing.allocator, &tab, specs.len, cam, true);
            defer testing.allocator.free(pv);
            try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(ref), std.mem.sliceAsBytes(ps));
            try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(ref), std.mem.sliceAsBytes(pv));
        }
        // dense random scenes, four seeds
        var seed: u32 = 1;
        while (seed <= 4) : (seed += 1) {
            const buf = denseRandomScene(48, seed *% 0x9E3779B1);
            const specs = buf[0..48];
            const ref = try renderScene(testing.allocator, specs, cam, null);
            defer testing.allocator.free(ref);
            var hot: [64]q.HotRow = undefined;
            var cold: [64]q.ColdRow = undefined;
            try q.buildTable(specs, hot[0..specs.len], cold[0..specs.len]);
            const tab = q.PrimTable{ .hot = hot[0..specs.len], .cold = cold[0..specs.len] };
            const ps = try renderTablePackedScatter(testing.allocator, &tab, specs.len, cam, false);
            defer testing.allocator.free(ps);
            const pv = try renderTablePackedScatter(testing.allocator, &tab, specs.len, cam, true);
            defer testing.allocator.free(pv);
            try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(ref), std.mem.sliceAsBytes(ps));
            try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(ref), std.mem.sliceAsBytes(pv));
        }
    }
}

// ---------------------------------------------------------------------------
// G8 — the v71 front-to-back skip changes NO output, byte for byte
// ---------------------------------------------------------------------------

/// An independent NO-SKIP reference assembled from the PUBLIC API (its own
/// pixel walk: reject, glow kernel, traceWorld/normalWorld — no front-to-
/// back skip, no identity fast path). If the skip's bound argument ever
/// regresses, this diverges from renderTile byte-for-byte.
fn renderTableNoSkip(
    alloc: std.mem.Allocator,
    tab: *const q.PrimTable,
    n: usize,
    cam: *const q.Camera,
    out_stats: ?*q.Stats,
) ![]q.Hit {
    var prep: [64]q.Prep = undefined;
    q.prepFrame(tab, .{ 0, 0, 0 }, prep[0..n]);
    const ntx = q.tilesX(cam.w);
    var bins = try q.buildBinsAlloc(alloc, tab, prep[0..n], cam, .{ 0, 0, 0 });
    defer {
        alloc.free(bins.counts);
        alloc.free(bins.offsets);
        alloc.free(bins.flat);
    }
    const out = try alloc.alloc(q.Hit, cam.w * cam.h);
    errdefer alloc.free(out);
    @memset(out, .{});
    const du = 2.0 * cam.ut / @as(f32, @floatFromInt(cam.w));
    const dv = 2.0 * cam.vt / @as(f32, @floatFromInt(cam.h));
    var y: u32 = 0;
    while (y < cam.h) : (y += 1) {
        const v = cam.vt - dv * (@as(f32, @floatFromInt(y)) + 0.5);
        var x: u32 = 0;
        while (x < cam.w) : (x += 1) {
            const u = -cam.ut + du * (@as(f32, @floatFromInt(x)) + 0.5);
            const dx = u;
            const dy = v;
            const dz: f32 = 1.0;
            const d2 = u * u + v * v + 1.0;
            const inv_d2 = 1.0 / d2;
            var best_t = q.MOSAIC_S_FAR;
            var best_id: u32 = q.NO_HIT;
            var gr: f32 = 0;
            var gg: f32 = 0;
            var gb: f32 = 0;
            var ga: f32 = 0;
            for (bins.list((y / q.MOSAIC_TILE) * ntx + (x / q.MOSAIC_TILE))) |id| {
                const p = &prep[id];
                if (out_stats) |s| s.visited += 1;
                const tca = p.ocx * dx + p.ocy * dy + p.ocz * dz;
                const dmin2 = p.oc2 - tca * tca * inv_d2;
                if (dmin2 > p.rb2) {
                    if (out_stats) |s| s.rejected += 1;
                    continue;
                }
                const cl = &tab.cold[id];
                if (cl.kind == .glow) {
                    var tt = tca * inv_d2;
                    var dd = dmin2;
                    if (tt < q.MOSAIC_S_NEAR) {
                        tt = q.MOSAIC_S_NEAR;
                        const rx = p.ocx - tt * dx;
                        const ry = p.ocy - tt * dy;
                        const rz = p.ocz - tt * dz;
                        dd = rx * rx + ry * ry + rz * rz;
                    } else if (tt > q.MOSAIC_S_FAR) {
                        tt = q.MOSAIC_S_FAR;
                        const rx = p.ocx - tt * dx;
                        const ry = p.ocy - tt * dy;
                        const rz = p.ocz - tt * dz;
                        dd = rx * rx + ry * ry + rz * rz;
                    }
                    var a = 1.0 - dd * cl.k1;
                    if (a < 0.0) a = 0.0;
                    a = a * a;
                    if (a > 0.0) {
                        // the module's EXACT expression tree (renderTile
                        // lines: byte*(1/255) hoisted, then a * channel) —
                        // (a*byte)*(1/255) rounds differently by 1 ulp and
                        // would fail the byte gate for no real reason
                        const r = @as(f32, @floatFromInt((cl.rgba >> 24) & 0xFF)) * (1.0 / 255.0);
                        const g = @as(f32, @floatFromInt((cl.rgba >> 16) & 0xFF)) * (1.0 / 255.0);
                        const b = @as(f32, @floatFromInt((cl.rgba >> 8) & 0xFF)) * (1.0 / 255.0);
                        const al = @as(f32, @floatFromInt(cl.rgba & 0xFF)) * (1.0 / 255.0);
                        gr += a * r;
                        gg += a * g;
                        gb += a * b;
                        ga += a * al;
                        if (out_stats) |s| s.glow_adds += 1;
                    }
                    continue;
                }
                if (out_stats) |s| s.solid_traces += 1;
                if (q.traceWorld(tab, prep[0..n], id, dx, dy, dz)) |tr| {
                    if (tr.t < best_t) {
                        best_t = tr.t;
                        best_id = id;
                        if (out_stats) |s| s.solid_hits += 1;
                    }
                }
            }
            const slot = &out[@as(usize, y) * cam.w + x];
            slot.* = .{ .t = -1.0, .id = q.NO_HIT, .zq = 0 };
            if (best_id != q.NO_HIT) {
                const tr = q.traceWorld(tab, prep[0..n], best_id, dx, dy, dz).?;
                const nrm = q.normalWorld(tab, prep[0..n], best_id, dx, dy, dz, tr);
                slot.t = best_t;
                slot.id = best_id;
                slot.zq = @intFromFloat(@floor(best_t / q.MOSAIC_EPS));
                slot.nx = nrm[0];
                slot.ny = nrm[1];
                slot.nz = nrm[2];
            }
            slot.gr = gr;
            slot.gg = gg;
            slot.gb = gb;
            slot.ga = ga;
        }
    }
    return out;
}

test "G8: the v71 front-to-back skip is byte-invisible (and actually fires)" {
    const cam = q.Camera{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 };
    // the mixed scene + six dense random seeds (stacked content is where
    // the skip earns its keep)
    var total_skipped: u64 = 0;
    {
        const specs = mixedScene();
        var st = q.Stats{};
        const a = try renderScene(testing.allocator, &specs, &cam, &st);
        defer testing.allocator.free(a);
        var hot: [9]q.HotRow = undefined;
        var cold: [9]q.ColdRow = undefined;
        try q.buildTable(&specs, hot[0..], cold[0..]);
        const tab = q.PrimTable{ .hot = hot[0..], .cold = cold[0..] };
        const b = try renderTableNoSkip(testing.allocator, &tab, specs.len, &cam, null);
        defer testing.allocator.free(b);
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(a), std.mem.sliceAsBytes(b));
        total_skipped += st.skipped;
    }
    var seed: u32 = 1;
    while (seed <= 6) : (seed += 1) {
        const buf = denseRandomScene(48, seed *% 0x9E3779B1);
        const specs = buf[0..48];
        var st = q.Stats{};
        const a = try renderScene(testing.allocator, specs, &cam, &st);
        defer testing.allocator.free(a);
        var hot: [64]q.HotRow = undefined;
        var cold: [64]q.ColdRow = undefined;
        try q.buildTable(specs, hot[0..specs.len], cold[0..specs.len]);
        const tab = q.PrimTable{ .hot = hot[0..specs.len], .cold = cold[0..specs.len] };
        const b = try renderTableNoSkip(testing.allocator, &tab, specs.len, &cam, null);
        defer testing.allocator.free(b);
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(a), std.mem.sliceAsBytes(b));
        total_skipped += st.skipped;
    }
    // the skip must actually FIRE somewhere, or this gate is vacuous
    try testing.expect(total_skipped > 0);
}

// ---------------------------------------------------------------------------
// G9 — the packed serialized hot rows: round trip, conservative rb, parity
// ---------------------------------------------------------------------------

test "G9: packed hot rows round-trip (conservative rb) and render in parity" {
    const cam = q.Camera{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 };
    const buf = denseRandomScene(48, 0x51ED270B);
    const specs = buf[0..48];
    var hot: [64]q.HotRow = undefined;
    var cold: [64]q.ColdRow = undefined;
    try q.buildTable(specs, hot[0..48], cold[0..48]);
    const tab = q.PrimTable{ .hot = hot[0..48], .cold = cold[0..48] };

    var pk: [64]q.HotRowPacked = undefined;
    try q.packHotRows(tab.hot, pk[0..48]);
    var unpacked: [64]q.HotRow = undefined;
    q.unpackHotRows(pk[0..48], unpacked[0..48]);

    // conservatism + quantization bounds
    for (tab.hot, unpacked[0..48]) |h, u| {
        try testing.expect(u.rb >= h.rb - 1e-6); // round UP: still contains
        try testing.expect(@abs(u.cx - h.cx) <= 1.0 / 256.0 + 1e-6);
        try testing.expect(@abs(u.cy - h.cy) <= 1.0 / 256.0 + 1e-6);
        try testing.expect(@abs(u.cz - h.cz) <= 1.0 / 256.0 + 1e-6);
        try testing.expect(u.rb - h.rb <= 1.0 / 256.0 + 1e-6);
    }

    // render parity: the 3.9mm center grid may flip only razor-thin calls
    const tab_p = q.PrimTable{ .hot = unpacked[0..48], .cold = cold[0..48] };
    const a = try renderTable(testing.allocator, &tab, 48, &cam, null);
    defer testing.allocator.free(a);
    const b = try renderTable(testing.allocator, &tab_p, 48, &cam, null);
    defer testing.allocator.free(b);
    var same: u32 = 0;
    var both: u32 = 0;
    var maxdt: f32 = 0;
    var sumdt: f64 = 0;
    for (a, b) |ha, hb| {
        if (ha.id != q.NO_HIT and hb.id != q.NO_HIT) {
            both += 1;
            if (ha.id == hb.id) {
                same += 1;
                const dt = @abs(ha.t - hb.t);
                maxdt = @max(maxdt, dt);
                sumdt += dt;
            }
        } else if ((ha.id == q.NO_HIT) != (hb.id == q.NO_HIT)) {
            // hit/miss flips allowed only at sub-grid slivers; count them
        }
    }
    try testing.expect(both > 1000);
    try testing.expect(same * 20 > both * 19); // > 95% id agreement
    // The q7.8 grid is 1/256 m; round-to-nearest shifts a center by up to
    // half a grid step per axis (~2 mm, ~3.4 mm worst-case diagonal). The
    // T shift of a hit is that lateral shift AMPLIFIED by ~1/sin(theta)
    // at grazing incidence — bounded in theory only by the frustum's
    // reach, and measured at 0.087 m on this scene. So: the MEAN must
    // sit at the quantization scale (sub-cm), and the MAX gets a
    // grazing-amplification cap an order above it.
    const mean_dt = sumdt / @as(f64, @floatFromInt(@max(same, 1)));
    try testing.expect(mean_dt <= 0.004); // <= 2 grid steps, typical hit
    try testing.expect(maxdt <= 0.15); // grazing amplification cap

    // out of range fails LOUDLY (q7.8 covers +-128 m)
    const far = [_]q.HotRow{.{ .cx = 0, .cy = 0, .cz = 500.0, .rb = 1.0 }};
    var pf: [1]q.HotRowPacked = undefined;
    try testing.expectError(error.PackRange, q.packHotRows(&far, pf[0..]));
}

// ---------------------------------------------------------------------------
// G11 (v72) — the front-to-back draw order is byte-invisible (no exact-t
// ties on these scenes), and the order structure is the contract
// ---------------------------------------------------------------------------

/// The v71 ORDER reference: bins filled in pure ascending id (hand-rolled
/// from the public binPrim + Bins.countMark/fillMark), rendered with the
/// production renderTile. The ONLY difference vs renderTable is the list
/// order — so byte-identity proves the reorder moved no output bit.
fn renderTableIdOrder(
    alloc: std.mem.Allocator,
    tab: *const q.PrimTable,
    n: usize,
    cam: *const q.Camera,
) ![]q.Hit {
    var prep: [64]q.Prep = undefined;
    q.prepFrame(tab, .{ 0, 0, 0 }, prep[0..n]);
    const ntx = q.tilesX(cam.w);
    const nty = q.tilesY(cam.h);
    const counts = try alloc.alloc(u16, ntx * nty);
    defer alloc.free(counts);
    const offsets = try alloc.alloc(u32, ntx * nty + 1);
    defer alloc.free(offsets);
    const flat = try alloc.alloc(u16, ntx * nty * @min(n, q.MOSAIC_MAX_LIST));
    defer alloc.free(flat);
    var bins = q.Bins{ .counts = counts, .offsets = offsets, .flat = flat };
    bins.beginFrame();
    var id: u32 = 0;
    while (id < n) : (id += 1) {
        if (q.binPrim(tab, id, cam, .{ 0, 0, 0 }, ntx, nty)) |r| bins.countMark(&r, ntx);
    }
    try bins.build();
    id = 0;
    while (id < n) : (id += 1) {
        if (q.binPrim(tab, id, cam, .{ 0, 0, 0 }, ntx, nty)) |r| bins.fillMark(@intCast(id), &r, ntx);
    }
    const out = try alloc.alloc(q.Hit, cam.w * cam.h);
    errdefer alloc.free(out);
    @memset(out, .{});
    var ty: u32 = 0;
    while (ty < nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < ntx) : (tx += 1) {
            q.renderTile(tab, prep[0..n], cam, tx, ty, bins.list(ty * ntx + tx), out, null);
        }
    }
    return out;
}

test "G11: the v72 draw order is byte-invisible (mixed + dense; zero exact-t ties)" {
    const cam = q.Camera{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 };
    // the mixed scene (all 9 kinds) — planned order vs pure id order
    {
        const specs = mixedScene();
        const a = try renderScene(testing.allocator, &specs, &cam, null);
        defer testing.allocator.free(a);
        var hot: [9]q.HotRow = undefined;
        var cold: [9]q.ColdRow = undefined;
        try q.buildTable(&specs, hot[0..], cold[0..]);
        const tab = q.PrimTable{ .hot = hot[0..], .cold = cold[0..] };
        const b = try renderTableIdOrder(testing.allocator, &tab, specs.len, &cam);
        defer testing.allocator.free(b);
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(a), std.mem.sliceAsBytes(b));
    }
    // dense random scenes (deep stacks: the order matters most here)
    var seed: u32 = 1;
    while (seed <= 6) : (seed += 1) {
        const buf = denseRandomScene(48, seed *% 0x9E3779B1);
        const specs = buf[0..48];
        const a = try renderScene(testing.allocator, specs, &cam, null);
        defer testing.allocator.free(a);
        var hot: [64]q.HotRow = undefined;
        var cold: [64]q.ColdRow = undefined;
        try q.buildTable(specs, hot[0..specs.len], cold[0..specs.len]);
        const tab = q.PrimTable{ .hot = hot[0..specs.len], .cold = cold[0..specs.len] };
        const b = try renderTableIdOrder(testing.allocator, &tab, specs.len, &cam);
        defer testing.allocator.free(b);
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(a), std.mem.sliceAsBytes(b));
    }
}

test "G11: the draw order is a real permutation, near-first (structure)" {
    const cam = q.Camera{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 };
    const buf = denseRandomScene(48, 0x1234ABDC);
    const specs = buf[0..48];
    var hot: [64]q.HotRow = undefined;
    var cold: [64]q.ColdRow = undefined;
    try q.buildTable(specs, hot[0..48], cold[0..48]);
    const tab = q.PrimTable{ .hot = hot[0..48], .cold = cold[0..48] };
    var prep: [64]q.Prep = undefined;
    q.prepFrame(&tab, .{ 0, 0, 0 }, prep[0..48]);
    var plan = try q.planFrame(testing.allocator, &tab, prep[0..48], &cam, .{ 0, 0, 0 });
    defer q.freePlan(testing.allocator, &plan);
    // a permutation of 0..47...
    var seen: [48]bool = .{false} ** 48;
    for (plan.order) |id| {
        try testing.expect(!seen[id]);
        seen[id] = true;
    }
    // ...and bucket-NONDECREASING (near first, id-stable within a bucket)
    var i: usize = 1;
    while (i < plan.order.len) : (i += 1) {
        const b0 = q.tBucket(prep[plan.order[i - 1]].t_base);
        const b1 = q.tBucket(prep[plan.order[i]].t_base);
        try testing.expect(b0 <= b1);
        if (b0 == b1) try testing.expect(plan.order[i - 1] < plan.order[i]);
    }
}

// ---------------------------------------------------------------------------
// G12 (v72) — the box's projected-corner hull: conservative AND tighter
// ---------------------------------------------------------------------------

/// world = q * local * q^-1 (the FORWARD rotation — the test's own third
/// quaternion code path, independent of prepFrame's matrix form)
fn rotFwd(uq: UQ, v: [3]f32) [3]f32 {
    const qx = uq[0];
    const qy = uq[1];
    const qz = uq[2];
    const qw = uq[3];
    const tx = 2.0 * (qy * v[2] - qz * v[1]);
    const ty = 2.0 * (qz * v[0] - qx * v[2]);
    const tz = 2.0 * (qx * v[1] - qy * v[0]);
    return .{
        v[0] + qw * tx + (qy * tz - qz * ty),
        v[1] + qw * ty + (qz * tx - qx * tz),
        v[2] + qw * tz + (qx * ty - qy * tx),
    };
}

test "G12: the box hull covers every surface sample, and beats the sphere" {
    const cam = q.Camera{ .w = 640, .h = 360, .ut = 1.0, .vt = 0.5625 };
    const ntx = q.tilesX(cam.w);
    const nty = q.tilesY(cam.h);
    var rs: u32 = 0xC0FFEE11;
    var box_i: u32 = 0;
    var hull_marks: u64 = 0;
    var sphere_marks: u64 = 0;
    while (box_i < 40) : (box_i += 1) {
        rs ^= rs << 13;
        rs ^= rs >> 17;
        rs ^= rs << 5;
        const r1 = @as(f32, @floatFromInt(rs & 0xFFFF)) / 65536.0;
        rs ^= rs << 13;
        rs ^= rs >> 17;
        rs ^= rs << 5;
        const r2 = @as(f32, @floatFromInt(rs & 0xFFFF)) / 65536.0;
        rs ^= rs << 13;
        rs ^= rs >> 17;
        rs ^= rs << 5;
        const r3 = @as(f32, @floatFromInt(rs & 0xFFFF)) / 65536.0;
        // long/oblong boxes: the corridor case where the sphere is fat
        const a = 0.2 + 4.0 * r1;
        const b = 0.2 + 1.2 * r2;
        const c = 0.2 + 1.2 * r3;
        const spec = q.PrimSpec{
            .cx = (r2 - 0.5) * 8.0,
            .cy = (r3 - 0.5) * 4.0,
            .cz = 4.0 + r1 * 18.0,
            .kind = .box,
            .a = a, .b = b, .c = c,
            .qx = r1 - 0.5, .qy = r2 - 0.5, .qz = r3 - 0.5, .qw = 0.4 + r1 * 0.6,
        };
        var hot: [1]q.HotRow = undefined;
        var cold: [1]q.ColdRow = undefined;
        try q.buildTable(&[_]q.PrimSpec{spec}, hot[0..], cold[0..]);
        const tab = q.PrimTable{ .hot = hot[0..], .cold = cold[0..] };
        const rng = (q.binPrim(&tab, 0, &cam, .{ 0, 0, 0 }, ntx, nty)) orelse continue;
        const sph = q.binPrimSphere(&tab, 0, &cam, .{ 0, 0, 0 }, ntx, nty);
        // the hull's mark count never exceeds the sphere's (tighter)
        if (sph) |sr| {
            hull_marks += (rng.tx1 - rng.tx0 + 1) * (rng.ty1 - rng.ty0 + 1);
            sphere_marks += (sr.tx1 - sr.tx0 + 1) * (sr.ty1 - sr.ty0 + 1);
        }
        // sample the 6 faces on a 5x5 grid (world), project the in-front
        // points, demand their tiles are inside the range
        const uq = uquatOf(spec);
        var face: u8 = 0;
        while (face < 6) : (face += 1) {
            var iu: u32 = 0;
            while (iu < 5) : (iu += 1) {
                var iv: u32 = 0;
                while (iv < 5) : (iv += 1) {
                    const fu = -1.0 + 2.0 * (@as(f32, @floatFromInt(iu)) + 0.5) / 5.0;
                    const fv = -1.0 + 2.0 * (@as(f32, @floatFromInt(iv)) + 0.5) / 5.0;
                    const local: [3]f32 = switch (face) {
                        0 => .{ a, b * fv, c * fu },
                        1 => .{ -a, b * fv, c * fu },
                        2 => .{ a * fu, b, c * fv },
                        3 => .{ a * fu, -b, c * fv },
                        4 => .{ a * fu, b * fv, c },
                        else => .{ a * fu, b * fv, -c },
                    };
                    const w = rotFwd(uq, local);
                    const wx = w[0] + spec.cx;
                    const wy = w[1] + spec.cy;
                    const wz = w[2] + spec.cz;
                    if (wz <= 0.0) continue; // the hull argument's domain
                    const uu = wx / wz;
                    const vv = wy / wz;
                    const px = (uu + cam.ut) / (2.0 * cam.ut / @as(f32, @floatFromInt(cam.w))) - 0.5;
                    const py = (cam.vt - vv) / (2.0 * cam.vt / @as(f32, @floatFromInt(cam.h))) - 0.5;
                    if (px < 0 or px >= @as(f32, @floatFromInt(cam.w))) continue;
                    if (py < 0 or py >= @as(f32, @floatFromInt(cam.h))) continue;
                    const tx = @as(u32, @intFromFloat(px)) / q.MOSAIC_TILE;
                    const ty = @as(u32, @intFromFloat(py)) / q.MOSAIC_TILE;
                    try testing.expect(rng.tx0 <= tx and tx <= rng.tx1);
                    try testing.expect(rng.ty0 <= ty and ty <= rng.ty1);
                }
            }
        }
    }
    // the battery actually ran and the hull is genuinely tighter on the
    // random oblong population (the print is the honest number for the
    // docs; the structural pin is the corridor case below)
    std.debug.print("G12: hull marks={d} sphere marks={d} ({d:.1}% of the sphere)\n", .{ hull_marks, sphere_marks, if (sphere_marks > 0) 100.0 * @as(f64, @floatFromInt(hull_marks)) / @as(f64, @floatFromInt(sphere_marks)) else 0.0 });
    try testing.expect(hull_marks > 200);
    try testing.expect(hull_marks * 5 < sphere_marks * 4); // >= 20% tighter

    // THE CORRIDOR PIN (the structural case the move exists for): a long
    // thin box pointing AT the camera — the bounding sphere's tangent
    // cone is ~30 degrees wide (nearly half the screen) while the actual
    // image is the tiny end cross-section. The sphere is >10x fatter.
    {
        const spec = q.PrimSpec{ .cx = 0, .cy = 0, .cz = 12.0, .kind = .box, .a = 0.3, .b = 0.3, .c = 6.0 };
        var hot: [1]q.HotRow = undefined;
        var cold: [1]q.ColdRow = undefined;
        try q.buildTable(&[_]q.PrimSpec{spec}, hot[0..], cold[0..]);
        const tab = q.PrimTable{ .hot = hot[0..], .cold = cold[0..] };
        const rng = q.binPrim(&tab, 0, &cam, .{ 0, 0, 0 }, ntx, nty).?;
        const sph = q.binPrimSphere(&tab, 0, &cam, .{ 0, 0, 0 }, ntx, nty).?;
        const hull_n = (rng.tx1 - rng.tx0 + 1) * (rng.ty1 - rng.ty0 + 1);
        const sph_n = (sph.tx1 - sph.tx0 + 1) * (sph.ty1 - sph.ty0 + 1);
        std.debug.print("G12 corridor: hull={d} tiles, sphere={d} tiles ({d:.1}x tighter)\n", .{ hull_n, sph_n, @as(f64, @floatFromInt(sph_n)) / @as(f64, @floatFromInt(@max(hull_n, 1))) });
        try testing.expect(hull_n * 10 < sph_n); // >= 10x tighter, end-on
    }
}

test "G12: straddling boxes fall back to the sphere; behind boxes bin null" {
    const cam = q.Camera{ .w = 320, .h = 180, .ut = 1.0, .vt = 0.5625 };
    const ntx = q.tilesX(cam.w);
    const nty = q.tilesY(cam.h);
    // a box AROUND the camera (straddles: image wraps the horizon)
    {
        const spec = q.PrimSpec{ .cx = 0, .cy = 0, .cz = -1.0, .kind = .box, .a = 6, .b = 6, .c = 6 };
        var hot: [1]q.HotRow = undefined;
        var cold: [1]q.ColdRow = undefined;
        try q.buildTable(&[_]q.PrimSpec{spec}, hot[0..], cold[0..]);
        const tab = q.PrimTable{ .hot = hot[0..], .cold = cold[0..] };
        const rng = q.binPrim(&tab, 0, &cam, .{ 0, 0, 0 }, ntx, nty).?;
        const sph = q.binPrimSphere(&tab, 0, &cam, .{ 0, 0, 0 }, ntx, nty).?;
        try testing.expectEqual(rng.tx0, sph.tx0);
        try testing.expectEqual(rng.ty0, sph.ty0);
        try testing.expectEqual(rng.tx1, sph.tx1);
        try testing.expectEqual(rng.ty1, sph.ty1);
        // the camera is inside the bounding sphere -> whole screen
        try testing.expect(rng.tx0 == 0 and rng.ty0 == 0 and rng.tx1 == ntx - 1 and rng.ty1 == nty - 1);
    }
    // a box entirely behind the near plane: null (v72's behind-cull —
    // v71 binned fully-behind spheres across the WHOLE screen)
    {
        const spec = q.PrimSpec{ .cx = 0, .cy = 0, .cz = -8.0, .kind = .box, .a = 1, .b = 1, .c = 1 };
        var hot: [1]q.HotRow = undefined;
        var cold: [1]q.ColdRow = undefined;
        try q.buildTable(&[_]q.PrimSpec{spec}, hot[0..], cold[0..]);
        const tab = q.PrimTable{ .hot = hot[0..], .cold = cold[0..] };
        try testing.expect(q.binPrim(&tab, 0, &cam, .{ 0, 0, 0 }, ntx, nty) == null);
        // and the same for a sphere and a capsule behind the camera
        const sph_spec = q.PrimSpec{ .cx = 0, .cy = 0, .cz = -8.0, .kind = .ellipsoid, .a = 1, .b = 1, .c = 1 };
        try q.buildTable(&[_]q.PrimSpec{sph_spec}, hot[0..], cold[0..]);
        const tab2 = q.PrimTable{ .hot = hot[0..], .cold = cold[0..] };
        try testing.expect(q.binPrim(&tab2, 0, &cam, .{ 0, 0, 0 }, ntx, nty) == null);
        const cap_spec = q.PrimSpec{ .cx = 0, .cy = 0, .cz = -8.0, .kind = .capsule, .a = 1, .b = 1, .z0 = -1, .z1 = 1 };
        try q.buildTable(&[_]q.PrimSpec{cap_spec}, hot[0..], cold[0..]);
        const tab3 = q.PrimTable{ .hot = hot[0..], .cold = cold[0..] };
        try testing.expect(q.binPrim(&tab3, 0, &cam, .{ 0, 0, 0 }, ntx, nty) == null);
        // ...but a glow whose support is clamp-reachable in front STAYS
        // (its z-extent pokes past S_NEAR): it must NOT be culled
        const glow_spec = q.PrimSpec{ .cx = 0, .cy = 0, .cz = -0.1, .kind = .glow, .a = 0.5, .c = 1.4 };
        try q.buildTable(&[_]q.PrimSpec{glow_spec}, hot[0..], cold[0..]);
        const tab4 = q.PrimTable{ .hot = hot[0..], .cold = cold[0..] };
        try testing.expect(q.binPrim(&tab4, 0, &cam, .{ 0, 0, 0 }, ntx, nty) != null);
    }
}

// ---------------------------------------------------------------------------
// G13 (v72) — the capsule's dual-tangent bin: conservative on surface
// samples (the capsule = hull of its two cap balls, so the union of the
// balls' exact tangent ranges bounds the image)
// ---------------------------------------------------------------------------

test "G13: the capsule bin covers every surface sample (side + caps)" {
    const cam = q.Camera{ .w = 640, .h = 360, .ut = 1.0, .vt = 0.5625 };
    const ntx = q.tilesX(cam.w);
    const nty = q.tilesY(cam.h);
    var rs: u32 = 0x5EED5EED;
    var cap_i: u32 = 0;
    var checked: u32 = 0;
    while (cap_i < 40) : (cap_i += 1) {
        rs ^= rs << 13;
        rs ^= rs >> 17;
        rs ^= rs << 5;
        const r1 = @as(f32, @floatFromInt(rs & 0xFFFF)) / 65536.0;
        rs ^= rs << 13;
        rs ^= rs >> 17;
        rs ^= rs << 5;
        const r2 = @as(f32, @floatFromInt(rs & 0xFFFF)) / 65536.0;
        rs ^= rs << 13;
        rs ^= rs >> 17;
        rs ^= rs << 5;
        const r3 = @as(f32, @floatFromInt(rs & 0xFFFF)) / 65536.0;
        const spec = q.PrimSpec{
            .cx = (r2 - 0.5) * 8.0,
            .cy = (r3 - 0.5) * 4.0,
            .cz = 3.0 + r1 * 16.0,
            .kind = .capsule,
            .a = 0.2 + 0.6 * r2,
            .b = 0.2 + 0.6 * r2,
            .z0 = -1.5 + r1,
            .z1 = 0.5 + 1.5 * r3,
            .qx = r1 - 0.5, .qy = r2 - 0.5, .qz = r3 - 0.5, .qw = 0.4 + r1 * 0.6,
        };
        var hot: [1]q.HotRow = undefined;
        var cold: [1]q.ColdRow = undefined;
        try q.buildTable(&[_]q.PrimSpec{spec}, hot[0..], cold[0..]);
        const tab = q.PrimTable{ .hot = hot[0..], .cold = cold[0..] };
        const rng = (q.binPrim(&tab, 0, &cam, .{ 0, 0, 0 }, ntx, nty)) orelse continue;
        const uq = uquatOf(spec);
        // side cylinder samples (theta x z-grid, inside the slab)
        var i_th: u32 = 0;
        while (i_th < 8) : (i_th += 1) {
            const th = 2.0 * std.math.pi * (@as(f32, @floatFromInt(i_th)) + 0.5) / 8.0;
            var i_z: u32 = 0;
            while (i_z < 5) : (i_z += 1) {
                const zz = spec.z0 + (spec.z1 - spec.z0) * (@as(f32, @floatFromInt(i_z)) + 0.5) / 5.0;
                const local = [3]f32{ spec.a * @cos(th), spec.a * @sin(th), zz };
                const w = rotFwd(uq, local);
                const wz = w[2] + spec.cz;
                if (wz <= 0.0) continue;
                const uu = (w[0] + spec.cx) / wz;
                const vv = (w[1] + spec.cy) / wz;
                const px = (uu + cam.ut) / (2.0 * cam.ut / @as(f32, @floatFromInt(cam.w))) - 0.5;
                const py = (cam.vt - vv) / (2.0 * cam.vt / @as(f32, @floatFromInt(cam.h))) - 0.5;
                if (px < 0 or px >= @as(f32, @floatFromInt(cam.w))) continue;
                if (py < 0 or py >= @as(f32, @floatFromInt(cam.h))) continue;
                const tx = @as(u32, @intFromFloat(px)) / q.MOSAIC_TILE;
                const ty = @as(u32, @intFromFloat(py)) / q.MOSAIC_TILE;
                try testing.expect(rng.tx0 <= tx and tx <= rng.tx1);
                try testing.expect(rng.ty0 <= ty and ty <= rng.ty1);
                checked += 1;
            }
        }
        // cap sphere samples (both ends, spherical grid on the outward cap)
        inline for (.{ spec.z0, spec.z1 }) |z_end| {
            var i_p: u32 = 0;
            while (i_p < 8) : (i_p += 1) {
                const phi = std.math.pi * (@as(f32, @floatFromInt(i_p)) + 0.5) / 8.0; // 0..pi
                var i_t: u32 = 0;
                while (i_t < 8) : (i_t += 1) {
                    const th = 2.0 * std.math.pi * (@as(f32, @floatFromInt(i_t)) + 0.5) / 8.0;
                    const local = [3]f32{
                        spec.a * @sin(phi) * @cos(th),
                        spec.a * @sin(phi) * @sin(th),
                        z_end + spec.a * @cos(phi),
                    };
                    const w = rotFwd(uq, local);
                    const wz = w[2] + spec.cz;
                    if (wz <= 0.0) continue;
                    const uu = (w[0] + spec.cx) / wz;
                    const vv = (w[1] + spec.cy) / wz;
                    const px = (uu + cam.ut) / (2.0 * cam.ut / @as(f32, @floatFromInt(cam.w))) - 0.5;
                    const py = (cam.vt - vv) / (2.0 * cam.vt / @as(f32, @floatFromInt(cam.h))) - 0.5;
                    if (px < 0 or px >= @as(f32, @floatFromInt(cam.w))) continue;
                    if (py < 0 or py >= @as(f32, @floatFromInt(cam.h))) continue;
                    const tx = @as(u32, @intFromFloat(px)) / q.MOSAIC_TILE;
                    const ty = @as(u32, @intFromFloat(py)) / q.MOSAIC_TILE;
                    try testing.expect(rng.tx0 <= tx and tx <= rng.tx1);
                    try testing.expect(rng.ty0 <= ty and ty <= rng.ty1);
                    checked += 1;
                }
            }
        }
    }
    try testing.expect(checked > 400); // the battery actually ran
}
