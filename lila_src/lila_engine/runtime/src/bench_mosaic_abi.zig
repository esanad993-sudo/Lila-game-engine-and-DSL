//! ============================================================================
//! bench_mosaic_abi.zig — v76: the HOST-ABI BRIDGE bench (the oracle's cost).
//! ============================================================================
//!
//! WHAT IT MEASURES (one run, printed as a ledger):
//!   * the FULL bridge frame  — reset + build once, then the host's per-frame
//!     ABI sequence (frame + tiles + bins + render_tile over EVERY tile,
//!     each into a TILE x TILE packed Hit buffer — the host contract, never
//!     a whole-frame buffer), best of N
//!   * the kernel arms, isolated on the SAME resident plane (hot/cold/prep
//!     read back through the bridge pointers — A1-pinned identical to a
//!     direct module build) and the SAME walk lists (the bins the bridge
//!     just filled, read as the module's Bins view):
//!       K1  bridge render_tile loop   (list assembly + ABI checks + the
//!                                      oracle kernel the bridge ships)
//!       K2  module renderTilePacked   (the pure packed pixel work, scalar)
//!                                      -> K1 - K2 = the bridge overhead
//!                                         (assembly walk + validation)
//!       K3  module renderTileVec      (the 8-lane production loop, the
//!                                      full-frame store — what the ABI
//!                                      oracle COULD run if it had a packed
//!                                      store)
//!   * stats over the frame (visited/skipped/rejected per pixel) — summed
//!     per tile (the bridge RESETS out_stats per call; a host summing into
//!     one buffer gets the last tile only — the v75 lesson)
//!
//! WHY (v76): the v74 bridge shipped its oracle on the module's SCALAR
//! packed path — renderTileVec existed but only with a full-frame-stride
//! store the bridge cannot use (its ledger forbids a whole-frame Hit
//! buffer; the ABI promises row-major packed tile rows). Measured on this
//! sandbox, bench_mosaic_analytic's A/B arm puts the scalar path at
//! 1.3x-3.2x the vec cost — the ABI oracle was paying all of it, per
//! pixel, with the 76 B prep row streamed once per pixel instead of once
//! per 8 pixels. This bench is the before/after instrument for the fix.
//!
//! Build: zig build-exe src/bench_mosaic_abi.zig -O ReleaseFast -lc
//! Run:   ./bench_mosaic_abi
//!
//! Honest units: ms per frame is best-of-N on THIS sandbox (the analytic
//! bench's convention); the ratio arms share scene, camera, lists and
//! resident bytes, so their ratios are the instrument, not the absolute ms.

const std = @import("std");
const q = @import("mosaic.zig");
const mplane = @import("lila_mosaic.zig");

// ---------------- the scenes (bench_mosaic_analytic's generators, verbatim
// so the numbers are comparable across benches) ----------------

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

    fn build(self: *Scene) void {
        // through the BRIDGE — the plane the arms then read back (A1 pins
        // this identical to a direct module build, byte for byte)
        mplane.reset();
        const rc = mplane.build(&self.specs, @intCast(self.n));
        if (rc != mplane.ERR_OK) @panic("bench scene: bad spec");
    }
};

fn heroScene() Scene {
    var sc = Scene{};
    var i: usize = 0;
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
    sc.specs[i] = .{ .cx = -2.2, .cy = -1.4, .cz = 9.0, .kind = .disc, .a = 0.5, .b = 0.5, .z0 = 0, .qx = 0, .qy = 0.5, .qz = 0, .qw = 0.866, .token = 7, .rgba = 0x8FFFC8FF };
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

fn corridorScene() Scene {
    var sc = Scene{};
    var i: usize = 0;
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
            .qw = 0.7071,
            .token = 1,
            .rgba = 0xA8A8C8FF,
        };
        i += 1;
    }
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

// ---------------- timing (the analytic bench's convention: best of N) ----

fn nowNs() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn bestOfNs(comptime f: anytype, args: anytype, runs: u32) u64 {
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

// ---------------- the host-side frame state ----------------

const HostFrame = struct {
    counts: []u16,
    offsets: []u32,
    flat: []u16,
    tile_out: []q.Hit, // TILE x TILE packed rows — the host contract
    frame_out: []q.Hit, // full-frame (K3 arm only — a BENCH luxury)
    ntx: u32,
    nty: u32,
    marks: u32,
};

fn allocHost(alloc: std.mem.Allocator, w: u32, h: u32, marks: u32) !HostFrame {
    const ntx = q.tilesX(w);
    const nty = q.tilesY(h);
    return .{
        .counts = try alloc.alloc(u16, ntx * nty),
        .offsets = try alloc.alloc(u32, ntx * nty + 1),
        .flat = try alloc.alloc(u16, marks),
        .tile_out = try alloc.alloc(q.Hit, q.MOSAIC_TILE * q.MOSAIC_TILE),
        .frame_out = try alloc.alloc(q.Hit, @as(usize, w) * h),
        .ntx = ntx,
        .nty = nty,
        .marks = marks,
    };
}

/// The host's per-frame ABI sequence: frame + tiles + bins + every tile.
/// st_total receives the per-tile stats SUMMED BY THE HOST (the bridge
/// resets out_stats per call — the v75 lesson).
fn bridgeFrame(w: u32, h: u32, hf: *HostFrame, st_total: ?*q.Stats) void {
    const m = mplane.frame(w, h, 1.0, @as(f32, @floatFromInt(h)) / @as(f32, @floatFromInt(w)), 0, 0, 0);
    if (m < 0) @panic("bench: frame failed");
    hf.marks = @intCast(m);
    mplane.tiles(&hf.ntx, &hf.nty);
    if (mplane.bins(hf.counts.ptr, @intCast(hf.counts.len), hf.offsets.ptr, @intCast(hf.offsets.len), hf.flat.ptr, @intCast(hf.flat.len)) != mplane.ERR_OK)
        @panic("bench: bins failed");
    if (st_total) |tot| tot.* = .{};
    var ty: u32 = 0;
    while (ty < hf.nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < hf.ntx) : (tx += 1) {
            var st: q.Stats = .{};
            const rows = mplane.renderTile(tx, ty, hf.tile_out.ptr, @intCast(hf.tile_out.len), if (st_total != null) &st else null);
            if (rows < 0) @panic("bench: render_tile failed");
            if (st_total) |tot| {
                tot.visited += st.visited;
                tot.skipped += st.skipped;
                tot.rejected += st.rejected;
                tot.solid_traces += st.solid_traces;
                tot.solid_hits += st.solid_hits;
                tot.glow_adds += st.glow_adds;
            }
        }
    }
}

/// K1: ONLY the render_tile loop (frame/bins done once, untimed).
fn bridgeRenderLoop(hf: *HostFrame) void {
    var ty: u32 = 0;
    while (ty < hf.nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < hf.ntx) : (tx += 1) {
            const rows = mplane.renderTile(tx, ty, hf.tile_out.ptr, @intCast(hf.tile_out.len), null);
            if (rows < 0) @panic("bench: render_tile failed");
        }
    }
}

/// The module view over the SAME plane the bridge built (A1-pinned
/// identical) and the SAME lists the bridge's bins() filled (A3-pinned).
fn planeTable(n: usize) q.PrimTable {
    return .{
        .hot = mplane.hotPtr().?[0..n],
        .cold = mplane.coldPtr().?[0..n],
    };
}

/// K2: the pure packed pixel work, scalar — what the v74 bridge shipped.
fn modulePackedLoop(tab: *const q.PrimTable, prep: []const q.Prep, cam: *const q.Camera, hf: *HostFrame) void {
    var bins = q.Bins{ .counts = hf.counts, .offsets = hf.offsets, .flat = hf.flat };
    var ty: u32 = 0;
    while (ty < hf.nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < hf.ntx) : (tx += 1) {
            q.renderTilePacked(tab, prep, cam, tx, ty, bins.list(ty * hf.ntx + tx), hf.tile_out, null);
        }
    }
}

/// K3: the 8-lane production loop (full-frame store — the ABI oracle could
/// not use it before v76: no packed store).
fn moduleVecLoop(tab: *const q.PrimTable, prep: []const q.Prep, cam: *const q.Camera, hf: *HostFrame) void {
    var bins = q.Bins{ .counts = hf.counts, .offsets = hf.offsets, .flat = hf.flat };
    var ty: u32 = 0;
    while (ty < hf.nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < hf.ntx) : (tx += 1) {
            q.renderTileVec(tab, prep, cam, tx, ty, bins.list(ty * hf.ntx + tx), hf.frame_out, null);
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    std.debug.print("== MOSAIC ABI bridge bench (the host-ABI oracle's cost, v76) ==\n", .{});
    std.debug.print("    K1 = bridge render_tile loop (assembly + checks + the shipped kernel)\n", .{});
    std.debug.print("    K2 = module renderTilePacked loop (pure packed pixel work, scalar)\n", .{});
    std.debug.print("    K3 = module renderTileVec loop   (8-lane, full-frame store)\n", .{});

    var hero = heroScene();
    var dense = denseScene();
    var corridor = corridorScene();

    const resos = [_][2]u32{ .{ 640, 360 }, .{ 1920, 1080 } };
    for (&resos) |res| {
        const w = res[0];
        const h = res[1];
        const cam = q.Camera{ .w = w, .h = h, .ut = 1.0, .vt = @as(f32, @floatFromInt(h)) / @as(f32, @floatFromInt(w)) };
        for ([_][]const u8{ "hero48", "corridor24", "dense2048" }, 0..) |name, si| {
            const sc: *Scene = switch (si) {
                0 => &hero,
                1 => &corridor,
                else => &dense,
            };
            // the scene rebuilds the plane (reset + build — the scenes were
            // constructed at top, so each measurement runs on ITS scene)
            sc.build();

            // the host's frame state, sized after one frame pass (marks)
            var st_total = q.Stats{};
            {
                const m = mplane.frame(w, h, cam.ut, cam.vt, 0, 0, 0);
                if (m < 0) @panic("frame failed");
                var hf0 = try allocHost(alloc, w, h, @intCast(m));
                _ = &hf0;
            }
            var hf = try allocHost(alloc, w, h, mplane.markCount());
            if (mplane.markCount() == 0) {
                // empty scene edge: zero marks, bins still legal
                hf.flat = try alloc.alloc(u16, 1);
            }

            // full bridge frame, with stats (informational, best of 7)
            const ns_f = bestOfNs(bridgeFrame, .{ w, h, &hf, &st_total }, 7);
            const px: f64 = @floatFromInt(@as(usize, w) * h);
            const npp = @as(f64, @floatFromInt(st_total.visited)) / px;
            std.debug.print("\n[{s} @{d}x{d}]  full bridge frame {d:.3} ms   visited/px {d:.1}   skips {d:.0}%  rejects {d:.0}%  (marks {d})\n", .{
                name,               w,                  h,
                fmtMs(ns_f),        npp,
                100.0 * @as(f64, @floatFromInt(st_total.skipped)) / @as(f64, @floatFromInt(@max(st_total.visited, 1))),
                100.0 * @as(f64, @floatFromInt(st_total.rejected)) / @as(f64, @floatFromInt(@max(st_total.visited, 1))),
                hf.marks,
            });

            // the kernel arms on the same plane + lists (best of 5)
            const n: usize = @intCast(mplane.count());
            const tab = planeTable(n);
            const prep: []const q.Prep = mplane.prepPtr().?[0..n];
            const k1 = bestOfNs(bridgeRenderLoop, .{&hf}, 5);
            const k2 = bestOfNs(modulePackedLoop, .{ &tab, prep, &cam, &hf }, 5);
            const k3 = bestOfNs(moduleVecLoop, .{ &tab, prep, &cam, &hf }, 5);
            std.debug.print("    K1 bridge render loop  {d:.3} ms\n", .{fmtMs(k1)});
            if (k1 >= k2) {
                std.debug.print("    K2 packed scalar       {d:.3} ms   (bridge overhead K1-K2 = {d:.3} ms)\n", .{ fmtMs(k2), fmtMs(k1 - k2) });
            } else {
                std.debug.print("    K2 packed scalar       {d:.3} ms   (the bridge BEATS the scalar arm by {d:.3} ms — the packed tile store is cache-hot vs the full-frame scatter)\n", .{ fmtMs(k2), fmtMs(k2 - k1) });
            }
            std.debug.print("    K3 8-lane vec          {d:.3} ms   (vec/scalar {d:.2}x; K1 vs K3 = {d:.2}x)\n", .{
                fmtMs(k3),
                @as(f64, @floatFromInt(k2)) / @as(f64, @floatFromInt(@max(k3, 1))),
                @as(f64, @floatFromInt(k1)) / @as(f64, @floatFromInt(@max(k3, 1))),
            });
        }
    }
    // ---- PPM eyeball through the BRIDGE oracle (v76: the fixed path,
    // exercised end to end — build/frame/bins/render_tile, tile buffers
    // only, then the scatter a host compositor would do) ----
    {
        const w = 640;
        const h = 360;
        for ([_][]const u8{ "hero48", "corridor24" }, 0..) |name, si| {
            const sc: *Scene = if (si == 0) &hero else &corridor;
            sc.build();
            const cam = q.Camera{ .w = w, .h = h, .ut = 1.0, .vt = @as(f32, @floatFromInt(h)) / @as(f32, @floatFromInt(w)) };
            const marks: u32 = @intCast(mplane.frame(w, h, cam.ut, cam.vt, 0, 0, 0));
            var hf = try allocHost(alloc, w, h, marks);
            if (mplane.bins(hf.counts.ptr, @intCast(hf.counts.len), hf.offsets.ptr, @intCast(hf.offsets.len), hf.flat.ptr, @intCast(hf.flat.len)) != mplane.ERR_OK)
                @panic("ppm: bins failed");
            const n: usize = @intCast(mplane.count());
            const cold = mplane.coldPtr().?[0..n];
            var hits: u32 = 0;
            var glow_px = q.Hit{};
            var ty: u32 = 0;
            while (ty < hf.nty) : (ty += 1) {
                var tx: u32 = 0;
                while (tx < hf.ntx) : (tx += 1) {
                    const rows = mplane.renderTile(tx, ty, hf.tile_out.ptr, @intCast(hf.tile_out.len), null);
                    if (rows < 0) @panic("ppm: render_tile failed");
                    const px0 = tx * q.MOSAIC_TILE;
                    const py0 = ty * q.MOSAIC_TILE;
                    const npx = @min(q.MOSAIC_TILE, w - px0);
                    const npy = @min(q.MOSAIC_TILE, h - py0);
                    var yy: u32 = 0;
                    while (yy < npy) : (yy += 1) {
                        var xx: u32 = 0;
                        while (xx < npx) : (xx += 1) {
                            const hit = hf.tile_out[yy * npx + xx];
                            hf.frame_out[@as(usize, py0 + yy) * w + px0 + xx] = hit;
                            if (hit.id != q.NO_HIT) hits += 1;
                            if (py0 + yy == h / 2 and px0 + xx == w / 2) glow_px = hit;
                        }
                    }
                }
            }
            std.debug.print("\n[ppm] {s}640 through the BRIDGE oracle: {d} hit pixels of {d} ({d:.1}%), center ga={d:.4}\n", .{
                name, hits, hf.frame_out.len,
                100.0 * @as(f64, @floatFromInt(hits)) / @as(f64, @floatFromInt(hf.frame_out.len)),
                glow_px.ga,
            });
            if (name[0] == 'h' and glow_px.ga < 0.5) return error.ProbeFailed;
            var fbuf = try alloc.alloc(u8, w * h * 3);
            const light = [3]f32{ 0.42, 0.72, 0.55 };
            for (hf.frame_out, 0..) |hp, i| {
                var r: f32 = 0.04;
                var g: f32 = 0.05;
                var b: f32 = 0.08;
                if (hp.id != q.NO_HIT) {
                    const cl = &cold[hp.id];
                    const cr = @as(f32, @floatFromInt((cl.rgba >> 24) & 0xFF)) / 255.0;
                    const cg = @as(f32, @floatFromInt((cl.rgba >> 16) & 0xFF)) / 255.0;
                    const cb = @as(f32, @floatFromInt((cl.rgba >> 8) & 0xFF)) / 255.0;
                    const lam = 0.25 + 0.75 * @max(@as(f32, 0.0), hp.nx * light[0] + hp.ny * light[1] + hp.nz * light[2]);
                    r = cr * lam;
                    g = cg * lam;
                    b = cb * lam;
                }
                r += hp.gr;
                g += hp.gg;
                b += hp.gb;
                fbuf[i * 3 + 0] = @intFromFloat(@min(1.0, r) * 255.0);
                fbuf[i * 3 + 1] = @intFromFloat(@min(1.0, g) * 255.0);
                fbuf[i * 3 + 2] = @intFromFloat(@min(1.0, b) * 255.0);
            }
            const fname = if (si == 0) "mosaic_abi_hero640.ppm" else "mosaic_abi_corridor640.ppm";
            const ppm = try std.fmt.allocPrint(alloc, "P6\n{d} {d}\n255\n", .{ w, h });
            const whole = try std.mem.concat(alloc, u8, &.{ ppm, fbuf });
            var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
            defer dir.close(io);
            try dir.writeFile(io, .{ .sub_path = fname, .data = whole });
            std.debug.print("  wrote {s} (P6, {d}x{d}, lambert + additive glow)\n", .{ fname, w, h });
        }
    }
    mplane.reset();
    std.debug.print("\nMOSAIC ABI bridge bench done.\n", .{});
}
