//! ============================================================================
//! bench_render_ab.zig — v77: GENERIC MOSAIC vs THE SYNTHESIZED RENDERER
//! ============================================================================
//!
//! THE A/B LEDGER (one run, best-of-N per arm, ns -> us printed):
//!   A1/A2  the full frame through each module: prepFrame + planFrameInto +
//!          bins fill + renderTilePackedVec over EVERY tile (the host frame
//!          contract, the oracle's own bench posture)
//!   B1/B2  the plan arm isolated: prepFrame + planFrameInto only — where S4
//!          lives (the generic tangent cone costs asin+atan2+tan per axis
//!          per prim per frame; the synthesized box bound costs 2 divisions)
//!   K1/K2  the kernel arm isolated: renderTilePackedVec over PREBUILT lists
//!          (same lists, same resident rows) — where S1/S2/S5 live (the
//!          k-collapse, the identity rotation, the single-arm switch)
//!
//! SCENE: the fixture manifest's plane (320 prims: 240 spheres + 80 glows,
//! the gate's dense generator, seeded) at 320x180 — demo/render_sphere.lila's
//! declared world. The two modules share the scene BYTES (the ABI-60 layout);
//! the oracle's sphere rows carry identity quats (the L4 normalization the
//! gate pins), the generated module's carry random rotations — its prep
//! ignores them anyway.
//!
//! Honest units: best-of-N on THIS sandbox; the RATIOS are the instrument
//! (the arms share scene, camera, lists and resident bytes), not the
//! absolute us.
//!
//! Build: zig build-exe src/bench_render_ab.zig -O ReleaseFast
//! Run:   ./bench_render_ab

const std = @import("std");
const oracle = @import("mosaic.zig");
const gen = @import("render_gen_fixture.zig"); // demo/render_sphere.lila (sphere+glow, style #toon)
const genp = @import("render_gen_plain_fixture.zig"); // the no-style twin (the apples-to-apples kernel)

const SPEC_STRIDE = 60;
const N_PRIMS = 320; // the manifest's plane
const NS_SPHERES = 240;
const W = 320;
const H = 180;
const UT = 0.62;
const VT = 0.35;

var prng: u32 = 0x12345678;
fn rnd() f32 {
    prng ^= prng << 13;
    prng ^= prng >> 17;
    prng ^= prng << 5;
    return @as(f32, @floatFromInt(prng & 0xFFFF)) / 65536.0;
}
fn rndSym() f32 {
    return rnd() * 2.0 - 1.0;
}

fn writeSpec(
    buf: *[SPEC_STRIDE]u8,
    kind: u8,
    cx: f32,
    cy: f32,
    cz: f32,
    quat: [4]f32,
    a: f32,
    b: f32,
    c: f32,
    rgba: u32,
) void {
    std.mem.writeInt(u32, buf[0..4], @bitCast(cx), .little);
    std.mem.writeInt(u32, buf[4..8], @bitCast(cy), .little);
    std.mem.writeInt(u32, buf[8..12], @bitCast(cz), .little);
    std.mem.writeInt(u32, buf[12..16], @bitCast(quat[0]), .little);
    std.mem.writeInt(u32, buf[16..20], @bitCast(quat[1]), .little);
    std.mem.writeInt(u32, buf[20..24], @bitCast(quat[2]), .little);
    std.mem.writeInt(u32, buf[24..28], @bitCast(quat[3]), .little);
    std.mem.writeInt(u32, buf[28..32], @bitCast(a), .little);
    std.mem.writeInt(u32, buf[32..36], @bitCast(b), .little);
    std.mem.writeInt(u32, buf[36..40], @bitCast(c), .little);
    std.mem.writeInt(u32, buf[40..44], 0, .little);
    std.mem.writeInt(u32, buf[44..48], @bitCast(@as(f32, -1.0)), .little);
    std.mem.writeInt(u32, buf[48..52], @bitCast(@as(f32, 1.0)), .little);
    buf[52] = kind;
    buf[53] = 0;
    std.mem.writeInt(u16, buf[54..56], 0, .little);
    std.mem.writeInt(u32, buf[56..60], rgba, .little);
}

var spec_bytes: [N_PRIMS * SPEC_STRIDE]u8 align(4) = undefined;

fn buildScene() void {
    var i: usize = 0;
    while (i < NS_SPHERES) : (i += 1) {
        const r = 0.3 + rnd() * 0.9;
        writeSpec(
            spec_bytes[i * SPEC_STRIDE ..][0..SPEC_STRIDE],
            0,
            rndSym() * 5.0,
            rndSym() * 3.0,
            3.0 + rnd() * 40.0,
            .{ rndSym(), rndSym(), rndSym(), 1.0 + rnd() }, // the L4 class: ignored by the generated prep
            r,
            r,
            r,
            0x80000000 | (prng & 0xFFFFFF) | 0x80,
        );
    }
    while (i < N_PRIMS) : (i += 1) {
        writeSpec(
            spec_bytes[i * SPEC_STRIDE ..][0..SPEC_STRIDE],
            7,
            rndSym() * 6.0,
            rndSym() * 3.5,
            3.0 + rnd() * 36.0,
            .{ 0, 0, 0, 1 },
            0.15 + rnd() * 0.5,
            1,
            0.6 + rnd() * 1.8,
            0x90000000 | (prng & 0xFFFFFF) | 0x80,
        );
    }
}

fn Bench(comptime M: type) type {
    return struct {
        hot: [N_PRIMS]M.HotRow = undefined,
        cold: [N_PRIMS]M.ColdRow = undefined,
        prep: [N_PRIMS]M.Prep = undefined,
        order: [N_PRIMS]u16 = undefined,
        ranges: [N_PRIMS]?M.TileRange = undefined,
        // the bins (the host's contract, stack-resident here)
        counts: [256]u16 = undefined,
        offsets: [257]u32 = undefined,
        flat: [65536]u16 = undefined,
        hits: [1024]M.Hit = undefined,
        // the oracle's specs are L4-NORMALIZED (identity quats on spheres);
        // the generated module's are the raw rotated rows
        specs: [N_PRIMS]M.PrimSpec = undefined,

        fn setup(self: *Bench(M), normalize: bool) !void {
            const bytes: []const u8 = if (normalize) blk: {
                // write identity quats into the sphere rows' byte copies
                var b: [N_PRIMS * SPEC_STRIDE]u8 align(4) = undefined;
                @memcpy(&b, &spec_bytes);
                var k: usize = 0;
                while (k < N_PRIMS) : (k += 1) {
                    if (b[k * SPEC_STRIDE + 52] == 0) {
                        const q0: u32 = 0;
                        const q3: u32 = @bitCast(@as(f32, 1.0));
                        std.mem.writeInt(u32, b[k * SPEC_STRIDE + 12 ..][0..4], q0, .little);
                        std.mem.writeInt(u32, b[k * SPEC_STRIDE + 16 ..][0..4], q0, .little);
                        std.mem.writeInt(u32, b[k * SPEC_STRIDE + 20 ..][0..4], q0, .little);
                        std.mem.writeInt(u32, b[k * SPEC_STRIDE + 24 ..][0..4], q3, .little);
                    }
                }
                const static = struct {
                    var buf: [N_PRIMS * SPEC_STRIDE]u8 align(4) = undefined;
                };
                @memcpy(&static.buf, &b);
                break :blk static.buf[0..];
            } else spec_bytes[0..];
            @memcpy(std.mem.sliceAsBytes(self.specs[0..]), bytes);
            try M.buildTable(self.specs[0..], self.hot[0..], self.cold[0..]);
        }

        fn table(self: *const Bench(M)) M.PrimTable {
            return .{ .hot = self.hot[0..], .cold = self.cold[0..] };
        }

        /// the full frame (A arm): prep + plan + bins + every tile
        fn frameFull(self: *Bench(M)) void {
            const cam = M.Camera{ .w = W, .h = H, .ut = UT, .vt = VT };
            const tab = self.table();
            M.prepFrame(&tab, .{ 0, 0, 0 }, self.prep[0..]);
            M.planFrameInto(&tab, self.prep[0..], &cam, .{ 0, 0, 0 }, self.order[0..], self.ranges[0..]);
            const ntx = M.tilesX(W);
            const nty = M.tilesY(H);
            var bins = M.Bins{
                .counts = self.counts[0 .. ntx * nty],
                .offsets = self.offsets[0 .. ntx * nty + 1],
                .flat = self.flat[0..],
            };
            var plan = M.DrawPlan{ .order = self.order[0..], .ranges = self.ranges[0..] };
            M.buildBinsPlanned(&plan, &cam, &bins) catch unreachable;
            var ty: u32 = 0;
            while (ty < nty) : (ty += 1) {
                var tx: u32 = 0;
                while (tx < ntx) : (tx += 1) {
                    const px0 = tx * M.MOSAIC_TILE;
                    const py0 = ty * M.MOSAIC_TILE;
                    const rows = @min(M.MOSAIC_TILE, W - px0) * @min(M.MOSAIC_TILE, H - py0);
                    M.renderTilePackedVec(&tab, self.prep[0..], &cam, tx, ty, bins.list(ty * ntx + tx), self.hits[0..rows], null);
                }
            }
        }

        /// the plan arm (B): prep + plan only (the binning bound's cost)
        fn framePlan(self: *Bench(M)) void {
            const cam = M.Camera{ .w = W, .h = H, .ut = UT, .vt = VT };
            const tab = self.table();
            M.prepFrame(&tab, .{ 0, 0, 0 }, self.prep[0..]);
            M.planFrameInto(&tab, self.prep[0..], &cam, .{ 0, 0, 0 }, self.order[0..], self.ranges[0..]);
        }

        /// the kernel arm (K): prebuilt bins, render every tile
        fn frameKernel(self: *Bench(M)) void {
            const cam = M.Camera{ .w = W, .h = H, .ut = UT, .vt = VT };
            const tab = self.table();
            const ntx = M.tilesX(W);
            const nty = M.tilesY(H);
            var bins = M.Bins{
                .counts = self.counts[0 .. ntx * nty],
                .offsets = self.offsets[0 .. ntx * nty + 1],
                .flat = self.flat[0..],
            };
            var ty: u32 = 0;
            while (ty < nty) : (ty += 1) {
                var tx: u32 = 0;
                while (tx < ntx) : (tx += 1) {
                    const px0 = tx * M.MOSAIC_TILE;
                    const py0 = ty * M.MOSAIC_TILE;
                    const rows = @min(M.MOSAIC_TILE, W - px0) * @min(M.MOSAIC_TILE, H - py0);
                    M.renderTilePackedVec(&tab, self.prep[0..], &cam, tx, ty, bins.list(ty * ntx + tx), self.hits[0..rows], null);
                }
            }
        }

        fn prepBins(self: *Bench(M)) void {
            const cam = M.Camera{ .w = W, .h = H, .ut = UT, .vt = VT };
            const tab = self.table();
            M.prepFrame(&tab, .{ 0, 0, 0 }, self.prep[0..]);
            M.planFrameInto(&tab, self.prep[0..], &cam, .{ 0, 0, 0 }, self.order[0..], self.ranges[0..]);
            const ntx = M.tilesX(W);
            const nty = M.tilesY(H);
            var bins = M.Bins{
                .counts = self.counts[0 .. ntx * nty],
                .offsets = self.offsets[0 .. ntx * nty + 1],
                .flat = self.flat[0..],
            };
            var plan = M.DrawPlan{ .order = self.order[0..], .ranges = self.ranges[0..] };
            M.buildBinsPlanned(&plan, &cam, &bins) catch unreachable;
        }
    };
}

var ob: Bench(oracle) = .{};
var gb: Bench(gen) = .{};
var pb: Bench(genp) = .{};

fn benchNs(comptime f: anytype, args: anytype, n: usize) u64 {
    // the analytic bench's convention: clock_gettime MONOTONIC, best of N
    var best: u64 = std.math.maxInt(u64);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        var ts0: std.os.linux.timespec = undefined;
        var ts1: std.os.linux.timespec = undefined;
        _ = std.os.linux.clock_gettime(.MONOTONIC, &ts0);
        @call(.auto, f, args);
        _ = std.os.linux.clock_gettime(.MONOTONIC, &ts1);
        const ns = @as(u64, @intCast(ts1.sec)) * 1_000_000_000 + @as(u64, @intCast(ts1.nsec)) -
            (@as(u64, @intCast(ts0.sec)) * 1_000_000_000 + @as(u64, @intCast(ts0.nsec)));
        if (ns < best) best = ns;
    }
    return best;
}

fn us(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1000.0;
}

var marks_o: usize = 0;
var marks_g: usize = 0;

pub fn main() !void {
    buildScene();
    try ob.setup(true); // the oracle: L4-normalized specs (identity quats)
    try gb.setup(false); // the generated (style variant): raw rotated specs
    try pb.setup(false); // the generated (plain variant): raw rotated specs

    const N = 40;
    std.debug.print(
        "bench_render_ab — generic mosaic.zig vs generated_renderer.zig (demo/render_sphere.lila's manifest)\n",
        .{});
    std.debug.print("scene: {d} prims ({d} spheres + {d} glows), {d}x{d}, best of {d}\n\n", .{ N_PRIMS, NS_SPHERES, N_PRIMS - NS_SPHERES, W, H, N });

    // oracle's mark count vs generated's (the exemption's price)
    {
        const cam = oracle.Camera{ .w = W, .h = H, .ut = UT, .vt = VT };
        const tab = ob.table();
        oracle.prepFrame(&tab, .{ 0, 0, 0 }, ob.prep[0..]);
        oracle.planFrameInto(&tab, ob.prep[0..], &cam, .{ 0, 0, 0 }, ob.order[0..], ob.ranges[0..]);
        var mo: usize = 0;
        for (ob.ranges) |r| {
            if (r) |rg| mo += (rg.tx1 - rg.tx0 + 1) * (rg.ty1 - rg.ty0 + 1);
        }
        marks_o = mo;
        const gtab = gb.table();
        gen.prepFrame(&gtab, .{ 0, 0, 0 }, gb.prep[0..]);
        const gcam = gen.Camera{ .w = W, .h = H, .ut = UT, .vt = VT };
        gen.planFrameInto(&gtab, gb.prep[0..], &gcam, .{ 0, 0, 0 }, gb.order[0..], gb.ranges[0..]);
        var mg: usize = 0;
        for (gb.ranges) |r| {
            if (r) |rg| mg += (rg.tx1 - rg.tx0 + 1) * (rg.ty1 - rg.ty0 + 1);
        }
        marks_g = mg;
        std.debug.print("bin marks: oracle {d}, generated {d} ({d:.3}x — the exact-conic bound vs the cone)\n\n", .{ mo, mg, @as(f64, @floatFromInt(mg)) / @as(f64, @floatFromInt(mo)) });
    }

    // A arm: the full frame (the plain variant is the apples-to-apples
    // geometry frame; the style variant carries the cel+ramp work)
    const a1 = benchNs(Bench(oracle).frameFull, .{&ob}, N);
    const a2 = benchNs(Bench(gen).frameFull, .{&gb}, N);
    const a3 = benchNs(Bench(genp).frameFull, .{&pb}, N);
    // B arm: the plan (binning) only
    const b1 = benchNs(Bench(oracle).framePlan, .{&ob}, N);
    const b2 = benchNs(Bench(gen).framePlan, .{&gb}, N);
    // K arm: the kernel over prebuilt bins — the plain variant is the
    // apples-to-apples geometry kernel; the style variant's number ALSO
    // carries the fused cel+ramp kernel (work the generic has no concept of)
    ob.prepBins();
    gb.prepBins();
    pb.prepBins();
    const k1 = benchNs(Bench(oracle).frameKernel, .{&ob}, N);
    const k2 = benchNs(Bench(gen).frameKernel, .{&gb}, N);
    const k3 = benchNs(Bench(genp).frameKernel, .{&pb}, N);

    std.debug.print("A. FULL FRAME (prep+plan+bins+every tile):\n", .{});
    std.debug.print("   generic            : {d:>10.1} us\n", .{us(a1)});
    std.debug.print("   generated (plain)  : {d:>10.1} us   ({d:.2}x — geometry only, RG4-identical outputs)\n", .{ us(a3), us(a1) / us(a3) });
    std.debug.print("   generated (style)  : {d:>10.1} us   ({d:.2}x — INCLUDES the fused cel+ramp kernel)\n", .{ us(a2), us(a1) / us(a2) });
    std.debug.print("B. PLAN ARM (prep+planFrameInto — S4: the exact conic vs the tangent cone):\n", .{});
    std.debug.print("   generic    : {d:>10.1} us\n", .{us(b1)});
    std.debug.print("   generated  : {d:>10.1} us   ({d:.2}x)\n", .{ us(b2), us(b1) / us(b2) });
    std.debug.print("K. KERNEL ARM (renderTilePackedVec, prebuilt lists — S1/S2/S5, geometry only):\n", .{});
    std.debug.print("   generic            : {d:>10.1} us\n", .{us(k1)});
    std.debug.print("   generated (plain)  : {d:>10.1} us   ({d:.2}x — the pure geometry kernel, RG4-identical outputs)\n", .{ us(k3), us(k1) / us(k3) });
    std.debug.print("   generated (style)  : {d:>10.1} us   ({d:.2}x — INCLUDES the fused cel+ramp kernel: work the generic has no concept of)\n", .{ us(k2), us(k1) / us(k2) });
    std.debug.print("\nper-mark kernel cost (the exemption's ledger): generic {d:.2} ns/mark vs\n generated {d:.2} ns/mark (S1/S2/S5's per-visit saving) — the totals differ\n by the {d:.3}x mark ratio, pinned conservative by RG2's ray-truth battery\n", .{ @as(f64, @floatFromInt(k1)) / @as(f64, @floatFromInt(marks_o)), @as(f64, @floatFromInt(k3)) / @as(f64, @floatFromInt(marks_g)), @as(f64, @floatFromInt(marks_g)) / @as(f64, @floatFromInt(marks_o)) });
}
