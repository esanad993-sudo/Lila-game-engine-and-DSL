//! ============================================================================
//! test_render_gen.zig — v77: THE OPT_RENDER GATE (docs/OPT_RENDER.md §10)
//! ============================================================================
//!
//! THE DIFFERENTIAL THAT MUST PASS BEFORE A GENERATED RENDERER SHIPS.
//! The generic module (mosaic.zig) is the ORACLE; the synthesized module
//! (render_gen_fixture.zig, the style variant of demo/render_sphere.lila,
//! and render_gen_plain_fixture.zig, its no-style twin) is the defendant.
//! scripts/render_gate.sh regenerates the fixtures from the demo carts and
//! runs this file — the gate never tests a stale artifact.
//!
//! THE GATES:
//!   RG1  geometry byte-identity — randomized + adversarial scenes through
//!        oracle (specs normalized per L4: sphere quats replaced by identity)
//!        and the generated module (the RAW rotated specs — the L4 proof):
//!        hot rows, prep rows, draw order, traceWorld/normalWorld probes and
//!        FULL FRAMES (t, id, zq, nx, ny, nz) byte-for-byte, both variants.
//!   RG2  bins conservativeness — every oracle range is CONTAINED in the
//!        generated range (the binning exemption: the S4 box bound may only
//!        be larger); over-inclusion measured and printed, never byte-pinned.
//!   RG3  style tolerance — the fused style output vs an INDEPENDENT f64
//!        reference (direct nl >= tau, exact piecewise-linear curve eval):
//!        max LUT error pinned, band-edge disagreements counted (zero
//!        allowed outside the 2^-12 tau-window).
//!   RG4  no-style fallback — the plain variant's gr..ga are byte-identical
//!        to the oracle's glow accumulation (RG1's full-frame pass; named
//!        because it is the ABI note's contract).
//!   RG5  contract loudness — foreign kind bytes, a != b != c sphere rows,
//!        zero quats, kind 99: the named BadSpecs, never wrong pixels.
//!   RG6  layout cross-pins — every emitted row's @sizeOf equals
//!        mosaic.zig's; the plane constants match the manifest.
//!   RG7  determinism — same inputs, same bytes, twice.
//!
//! The scenes are seeded deterministically (xorshift): the gate is
//! reproducible everywhere, byte-for-byte.

const std = @import("std");
const testing = std.testing;

const oracle = @import("mosaic.zig");
const gen = @import("render_gen_fixture.zig"); // demo/render_sphere.lila (style #toon)
const genp = @import("render_gen_plain_fixture.zig"); // the no-style twin
const genw = @import("render_gen_prims_fixture.zig"); // v78 wave 2: sphere+capsule+box+glow
const genw3 = @import("render_gen_w3_fixture.zig"); // v79 wave 3: multi-band cel + fog + quantize

// v80 OPT_RENDER §13 — the Table-Driven Synthesis: the spec gates ride the
// render gate. gen_gates.zig is AUTO-GENERATED from spec/render_spec.toml
// (compiler/build.rs): SPEC-1 wire bytes vs the handwritten mosaic.Kind,
// SPEC-2 vocabulary round-trips, SPEC-3 the 24 B drawq row ABI, SPEC-4 the
// plane decodes every spec kind, SPEC-5 the Rust<->Zig SPEC_HASH pin,
// SPEC-6 the style-node/opcode routing tables. The unnamed test block
// registers the imported file's tests (the std pattern).
// v82: gen_host_abi.zig rides the same train — the [[host_intrinsic]]
// registry, the 184 comptime export-signature pins (SPEC-9) and the
// lila.h / LilaBridge.cs mirror gates (SPEC-10/11/12).
test {
    _ = @import("gen_gates.zig");
    _ = @import("gen_host_abi.zig");
}

// ---------------------------------------------------------------------------
// the scene machinery (byte-level spec construction — doubles as the ABI-60
// layout pin: if the offsets drift, everything below fails loudly)
// ---------------------------------------------------------------------------

const SPEC_STRIDE = 60;
const MAX_PRIMS = 256; // the gate's scene cap (<= the manifest plane 320)

var prng: u32 = 0x9E3779B9;
fn rnd() f32 {
    prng ^= prng << 13;
    prng ^= prng >> 17;
    prng ^= prng << 5;
    return @as(f32, @floatFromInt(prng & 0xFFFF)) / 65536.0;
}
fn rndSym() f32 {
    return rnd() * 2.0 - 1.0;
}
fn rndQuat() [4]f32 {
    // an arbitrary NON-UNIT quaternion (buildTable normalizes; the gate
    // wants the wild cases)
    return .{ rndSym() * 2.0 + 0.1, rndSym() * 2.0, rndSym() * 2.0, rndSym() * 0.5 + 1.5 };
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
    z0: f32,
    z1: f32,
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
    std.mem.writeInt(u32, buf[40..44], 0, .little); // r1 (cone only)
    std.mem.writeInt(u32, buf[44..48], @bitCast(z0), .little);
    std.mem.writeInt(u32, buf[48..52], @bitCast(z1), .little);
    buf[52] = kind;
    buf[53] = 0;
    std.mem.writeInt(u16, buf[54..56], 0, .little);
    std.mem.writeInt(u32, buf[56..60], rgba, .little);
}

/// One scene: the RAW specs (fed to the generated modules verbatim) and the
/// L4-NORMALIZED specs (sphere quats replaced by identity — what the oracle
/// is pinned on). Glow rows carry the same quat in both (their prep math is
/// verbatim generic).
const Scene = struct {
    raw: [MAX_PRIMS * SPEC_STRIDE]u8 align(4) = undefined,
    nrm: [MAX_PRIMS * SPEC_STRIDE]u8 align(4) = undefined,
    n: usize = 0,

    fn push(
        self: *Scene,
        kind: u8, // 0 = sphere (ellipsoid archetype), 7 = glow
        cx: f32,
        cy: f32,
        cz: f32,
        quat: [4]f32,
        a: f32,
        b: f32,
        c: f32,
        z0: f32,
        z1: f32,
        rgba: u32,
    ) void {
        const i = self.n;
        writeSpec(self.raw[i * SPEC_STRIDE ..][0..SPEC_STRIDE], kind, cx, cy, cz, quat, a, b, c, z0, z1, rgba);
        const nquat: [4]f32 = if (kind == 0) .{ 0, 0, 0, 1 } else quat;
        writeSpec(self.nrm[i * SPEC_STRIDE ..][0..SPEC_STRIDE], kind, cx, cy, cz, nquat, a, b, c, z0, z1, rgba);
        self.n += 1;
    }

    fn nrmSpecs(self: *const Scene) []const oracle.PrimSpec {
        return std.mem.bytesAsSlice(oracle.PrimSpec, self.nrm[0 .. self.n * SPEC_STRIDE]);
    }
    fn genSpecs(self: *const Scene, comptime M: type) []const M.PrimSpec {
        return std.mem.bytesAsSlice(M.PrimSpec, self.raw[0 .. self.n * SPEC_STRIDE]);
    }
};

// ---------------------------------------------------------------------------
// the scenes (deterministic; the adversarial classes of OPT_RENDER.md §10)
// ---------------------------------------------------------------------------

fn heroScene() Scene {
    // 10 spheres (varied depth/radius, RANDOM rotations — the L4 proof) +
    // 6 glows
    var s = Scene{};
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        const r = 0.3 + rnd() * 0.8;
        s.push(0, rndSym() * 3.0, rndSym() * 1.5, 4.0 + 2.4 * @as(f32, @floatFromInt(i)) + rnd(), rndQuat(), r, r, r, -1, 1, 0xC8A87FFF);
    }
    i = 0;
    while (i < 6) : (i += 1) {
        s.push(7, rndSym() * 4.0, rndSym() * 2.0, 6.0 + 3.5 * @as(f32, @floatFromInt(i)), rndQuat(), 0.2 + rnd() * 0.4, 1, 0.6 + rnd() * 1.6, -1, 1, 0x7FC8FFFF);
    }
    return s;
}

fn tangentScene() Scene {
    // spheres placed so screen rays are NEAR-TANGENT (the Kahan pairing's
    // catastrophic-cancellation case) + one dead-center sphere
    var s = Scene{};
    const zs = [_]f32{ 5, 8, 12, 20, 33 };
    for (zs, 0..) |z, i| {
        const r = 0.5 + 0.3 * @as(f32, @floatFromInt(i % 3));
        s.push(0, r * 0.98, 0, z, rndQuat(), r, r, r, -1, 1, 0xAAAAAAAA);
        s.push(0, -r * 1.02, 0.2, z + 0.5, rndQuat(), r, r, r, -1, 1, 0x99BBDDFF);
    }
    s.push(0, 0, 0, 9, .{ 0.1, 0.2, 0.3, 0.9 }, 1.0, 1.0, 1.0, -1, 1, 0xFFFFFFFF);
    return s;
}

fn insideScene() Scene {
    // the camera INSIDE a big sphere (the exit-surface law) + glows around
    var s = Scene{};
    s.push(0, 0.5, -0.3, 6.0, .{ 0, 0, 0, 1 }, 8.0, 8.0, 8.0, -1, 1, 0x88FFAAFF);
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        s.push(7, rndSym() * 2.0, rndSym() * 2.0, 3.0 + @as(f32, @floatFromInt(i)) * 2.0, rndQuat(), 0.3, 1, 1.2, -1, 1, 0xFFAA66FF);
    }
    return s;
}

fn clipsScene() Scene {
    // near/far clip straddles + fully-behind (the behind-cull law)
    var s = Scene{};
    s.push(0, 0, 0, 0.4, rndQuat(), 1.0, 1.0, 1.0, -1, 1, 0x111111FF); // straddles S_NEAR
    s.push(0, 1.5, 0, 49.5, rndQuat(), 2.0, 2.0, 2.0, -1, 1, 0x222222FF); // straddles S_FAR
    s.push(0, -2.0, 0.5, -10.0, rndQuat(), 3.0, 3.0, 3.0, -1, 1, 0x333333FF); // fully behind
    s.push(0, 0, 2.0, -0.4, rndQuat(), 1.5, 1.5, 1.5, -1, 1, 0x444444FF); // wraps the camera plane
    s.push(7, 3.0, -1.0, -5.0, rndQuat(), 0.5, 1, 2.5, -1, 1, 0x55AAFFFF); // behind glow
    s.push(0, 0.2, -0.1, 3.0, rndQuat(), 0.4, 0.4, 0.4, -1, 1, 0x6688CCFF);
    return s;
}

fn tieScene() Scene {
    // exact-t tie pairs (the strict-< first-listed law)
    var s = Scene{};
    const zs = [_]f32{ 6, 10, 18 };
    for (zs) |z| {
        s.push(0, -0.5, 0, z, rndQuat(), 0.8, 0.8, 0.8, -1, 1, 0xAAAAAAFF);
        s.push(0, 0.5, 0, z, rndQuat(), 0.8, 0.8, 0.8, -1, 1, 0xBBBBBBFF);
        s.push(0, 0, 0.5, z, rndQuat(), 0.8, 0.8, 0.8, -1, 1, 0xCCCCCCFF);
    }
    return s;
}

fn denseScene() Scene {
    // 160 mixed rows, random rotations, overlapping — RG2's load
    var s = Scene{};
    var i: usize = 0;
    while (i < 120) : (i += 1) {
        const r = 0.25 + rnd() * 1.1;
        s.push(0, rndSym() * 5.0, rndSym() * 3.0, 2.0 + rnd() * 45.0, rndQuat(), r, r, r, -1, 1, 0x80000000 | (prng & 0xFFFFFF) | 0x80);
    }
    i = 0;
    while (i < 40) : (i += 1) {
        s.push(7, rndSym() * 6.0, rndSym() * 3.5, 3.0 + rnd() * 40.0, rndQuat(), 0.15 + rnd() * 0.5, 1, 0.5 + rnd() * 2.0, -1, 1, 0x90000000 | (prng & 0xFFFFFF) | 0x80);
    }
    return s;
}

fn rotationScene() Scene {
    // WILD quats at scale — the L4 proof's hammer
    var s = Scene{};
    var i: usize = 0;
    while (i < 64) : (i += 1) {
        const r = 0.4 + rnd() * 0.9;
        s.push(0, rndSym() * 4.0, rndSym() * 2.5, 3.0 + rnd() * 30.0, rndQuat(), r, r, r, -1, 1, 0xDDDDDDFF);
    }
    return s;
}

const SceneCase = struct {
    name: []const u8,
    scene: Scene,
};

fn allScenes(buf: []SceneCase) []SceneCase {
    buf[0] = .{ .name = "hero", .scene = heroScene() };
    buf[1] = .{ .name = "tangent", .scene = tangentScene() };
    buf[2] = .{ .name = "inside", .scene = insideScene() };
    buf[3] = .{ .name = "clips", .scene = clipsScene() };
    buf[4] = .{ .name = "tie", .scene = tieScene() };
    buf[5] = .{ .name = "dense", .scene = denseScene() };
    buf[6] = .{ .name = "rotations", .scene = rotationScene() };
    return buf[0..7];
}

const CamT = struct { w: u32, h: u32, ut: f32, vt: f32 };
const CAMS = [3]CamT{
    .{ .w = 320, .h = 180, .ut = 0.62, .vt = 0.35 },
    .{ .w = 320, .h = 180, .ut = 1.2, .vt = 0.8 },
    .{ .w = 96, .h = 64, .ut = 0.5, .vt = 0.34 },
};
const CAM_POS = [3][3]f32{
    .{ 0, 0, 0 },
    .{ 0.3, -0.2, 0 },
    .{ -1.0, 0.5, 0.5 },
};

// ---------------------------------------------------------------------------
// the per-module frame machinery (the bridge's assembly, mirrored)
// ---------------------------------------------------------------------------

fn Module(comptime M: type) type {
    return struct {
        hot: [MAX_PRIMS]M.HotRow = undefined,
        cold: [MAX_PRIMS]M.ColdRow = undefined,
        prep: [MAX_PRIMS]M.Prep = undefined,
        order: [MAX_PRIMS]u16 = undefined,
        ranges: [MAX_PRIMS]?M.TileRange = undefined,
        list: [MAX_PRIMS]u16 = undefined,
        hits: [1024]M.Hit = undefined, // one tile max (32*32)
        n: usize = 0,

        fn cam(c: CamT) M.Camera {
            return .{ .w = c.w, .h = c.h, .ut = c.ut, .vt = c.vt };
        }
        fn build(self: *Module(M), specs: []const M.PrimSpec) !void {
            self.n = specs.len;
            try M.buildTable(specs, self.hot[0..specs.len], self.cold[0..specs.len]);
        }
        fn table(self: *const Module(M)) M.PrimTable {
            return .{ .hot = self.hot[0..self.n], .cold = self.cold[0..self.n] };
        }
        fn frame(self: *Module(M), c: CamT, cam_pos: [3]f32) void {
            const mc = cam(c);
            const tab = self.table();
            M.prepFrame(&tab, cam_pos, self.prep[0..self.n]);
            M.planFrameInto(&tab, self.prep[0..self.n], &mc, cam_pos, self.order[0..self.n], self.ranges[0..self.n]);
        }
        fn tileList(self: *Module(M), tx: u32, ty: u32) []const u16 {
            // the bridge's assembly: plan order, admission by cached range
            var k: usize = 0;
            for (self.order[0..self.n]) |id| {
                const r = self.ranges[id] orelse continue;
                if (tx >= r.tx0 and tx <= r.tx1 and ty >= r.ty0 and ty <= r.ty1) {
                    self.list[k] = id;
                    k += 1;
                }
            }
            return self.list[0..k];
        }
        fn tileRows(c: CamT, tx: u32, ty: u32) usize {
            const px0 = tx * M.MOSAIC_TILE;
            const py0 = ty * M.MOSAIC_TILE;
            const tile: u32 = M.MOSAIC_TILE;
            const aw: u32 = if (c.w - px0 < tile) c.w - px0 else tile;
            const ah: u32 = if (c.h - py0 < tile) c.h - py0 else tile;
            return @as(usize, aw) * @as(usize, ah);
        }
        fn renderTile(self: *Module(M), c: CamT, tx: u32, ty: u32, st: ?*M.Stats) void {
            const mc = cam(c);
            const tab = self.table();
            const rows = tileRows(c, tx, ty);
            M.renderTilePackedVec(&tab, self.prep[0..self.n], &mc, tx, ty, self.tileList(tx, ty), self.hits[0..rows], st);
        }
        fn hitsRows(self: *Module(M), rows: usize) []M.Hit {
            return self.hits[0..rows];
        }
    };
}

const Oracle = Module(oracle);
const Gen = Module(gen);
const GenP = Module(genp);
const GenW3 = Module(genw3);

var ctx: struct {
    o: Oracle = .{},
    g: Gen = .{},
    p: GenP = .{},
    w: GenW3 = .{},
} = .{};

fn buildAll(sc: *const Scene) !void {
    try ctx.o.build(sc.nrmSpecs()); // the oracle on L4-NORMALIZED specs
    try ctx.g.build(sc.genSpecs(gen)); // the generated on RAW specs
    try ctx.p.build(sc.genSpecs(genp));
    try ctx.w.build(sc.genSpecs(genw3)); // v79 wave 3: the style-node module (same kinds)
}

fn expectBytesEqual(a: []const u8, b: []const u8, what: []const u8) !void {
    if (!std.mem.eql(u8, a, b)) {
        var i: usize = 0;
        while (i < a.len and i < b.len) : (i += 1) {
            if (a[i] != b[i]) break;
        }
        std.debug.print("GATE FAIL: {s} differs at byte {}/{}\n", .{ what, i, a.len });
        return error.TestFailed;
    }
}

// ---------------------------------------------------------------------------
// RG1 + RG4: geometry byte-identity + the no-style glow channels
// ---------------------------------------------------------------------------

test "RG1: geometry byte-identity (tables, prep, order, probes, full frames) + RG4" {
    var cases: [7]SceneCase = undefined;
    const scenes = allScenes(&cases);
    var probe_dirs: [24][3]f32 = undefined;
    {
        const fixed = [_][3]f32{ .{ 0, 0, 1 }, .{ 1, 0, 0 }, .{ 0, -1, 0 }, .{ 0.001, -0.002, 1 }, .{ -3, 2, 1 }, .{ 0, 0, 0 } };
        for (fixed, 0..) |d, i| probe_dirs[i] = d;
        var i: usize = fixed.len;
        while (i < probe_dirs.len) : (i += 1) probe_dirs[i] = .{ rndSym() * 2, rndSym() * 2, rndSym() * 0.5 + 1.0 };
    }

    for (scenes) |*sc| {
        try buildAll(&sc.scene);

        // --- hot rows: ALL bytes (center + the computed bound) ---
        try expectBytesEqual(std.mem.sliceAsBytes(ctx.o.hot[0..sc.scene.n]), std.mem.sliceAsBytes(ctx.g.hot[0..sc.scene.n]), "hot rows");

        // --- cold rows: every field EXCEPT the quat (L4 keeps the author's
        //     orientation in storage; the solve ignores it — proven by the
        //     prep + frame passes below) ---
        {
            var i: usize = 0;
            while (i < sc.scene.n) : (i += 1) {
                const oc = &ctx.o.cold[i];
                const gc = &ctx.g.cold[i];
                try testing.expectEqual(oc.k0, gc.k0);
                try testing.expectEqual(oc.k1, gc.k1);
                try testing.expectEqual(oc.k2, gc.k2);
                try testing.expectEqual(oc.k3, gc.k3);
                try testing.expectEqual(oc.z0, gc.z0);
                try testing.expectEqual(oc.z1, gc.z1);
                try testing.expectEqual(@intFromEnum(oc.kind), @intFromEnum(gc.kind));
                try testing.expectEqual(oc.flags, gc.flags);
                try testing.expectEqual(oc.token, gc.token);
                try testing.expectEqual(oc.rgba, gc.rgba);
                // S1: a sphere's three k coefficients are ONE value's bits
                if (@intFromEnum(gc.kind) == 0) {
                    try testing.expectEqual(gc.k0, gc.k1);
                    try testing.expectEqual(gc.k1, gc.k2);
                }
            }
        }

        for (CAMS, CAM_POS) |c, cam_pos| {
            ctx.o.frame(c, cam_pos);
            ctx.g.frame(c, cam_pos);
            ctx.p.frame(c, cam_pos);

            // v78: the binning is CAMERA-RELATIVE in BOTH modules (the
            // §11 finding #2 fix), so the frame differential runs on ALL
            // cameras — the old origin-only restriction is gone.

            // --- prep rows: ALL bytes (the L4 proof — gen's RAW rotated
            //     specs produce the identity-normalized prep) ---
            try expectBytesEqual(std.mem.sliceAsBytes(ctx.o.prep[0..sc.scene.n]), std.mem.sliceAsBytes(ctx.g.prep[0..sc.scene.n]), "prep rows");

            // --- the draw order must be IDENTICAL (the tie law) ---
            {
                var i: usize = 0;
                while (i < sc.scene.n) : (i += 1) {
                    if (ctx.o.order[i] != ctx.g.order[i]) {
                        std.debug.print("GATE FAIL: draw order differs at {d} ({d} vs {d})\n", .{ i, ctx.o.order[i], ctx.g.order[i] });
                        return error.TestFailed;
                    }
                }
            }

            // --- world-frame probes: traceWorld / normalWorld ---
            {
                var id: usize = 0;
                while (id < sc.scene.n) : (id += 1) {
                    if (@intFromEnum(ctx.o.cold[id].kind) == 7) continue; // glow: no surface
                    for (probe_dirs) |d| {
                        const to = oracle.traceWorld(&ctx.o.table(), ctx.o.prep[0..sc.scene.n], @intCast(id), d[0], d[1], d[2]);
                        const tg = gen.traceWorld(&ctx.g.table(), ctx.g.prep[0..sc.scene.n], @intCast(id), d[0], d[1], d[2]);
                        if (to == null and tg == null) continue;
                        if (to == null or tg == null) {
                            std.debug.print("GATE FAIL: traceWorld hit/miss mismatch scene={s} id={d} dir={any}\n", .{ sc.name, id, d });
                            return error.TestFailed;
                        }
                        try testing.expectEqual(to.?.t, tg.?.t);
                        try testing.expectEqual(@intFromEnum(to.?.detail), @intFromEnum(tg.?.detail));
                        const no = oracle.normalWorld(&ctx.o.table(), ctx.o.prep[0..sc.scene.n], @intCast(id), d[0], d[1], d[2], to.?);
                        const ng = gen.normalWorld(&ctx.g.table(), ctx.g.prep[0..sc.scene.n], @intCast(id), d[0], d[1], d[2], tg.?);
                        try testing.expectEqual(no[0], ng[0]);
                        try testing.expectEqual(no[1], ng[1]);
                        try testing.expectEqual(no[2], ng[2]);
                    }
                }
            }

            // --- full frames: every tile, byte-for-byte (ALL cameras —
            // the binning contract, camera-relative since v78) ---
            {
                const ntx = oracle.tilesX(c.w);
                const nty = oracle.tilesY(c.h);
            var ty: u32 = 0;
            while (ty < nty) : (ty += 1) {
                var tx: u32 = 0;
                while (tx < ntx) : (tx += 1) {
                    const rows = Oracle.tileRows(c, tx, ty);
                    ctx.o.renderTile(c, tx, ty, null);
                    ctx.g.renderTile(c, tx, ty, null);
                    ctx.p.renderTile(c, tx, ty, null);
                    // PLAIN variant: the WHOLE 40-byte row (geometry + the
                    // legacy glow channels) — RG4
                    {
                        const ob = std.mem.sliceAsBytes(ctx.o.hitsRows(rows));
                        const gb = std.mem.sliceAsBytes(ctx.p.hitsRows(rows));
                        if (!std.mem.eql(u8, ob[0 .. rows * 40], gb[0 .. rows * 40])) {
                            var rr: usize = 0;
                            while (rr < rows) : (rr += 1) {
                                const oh = ctx.o.hitsRows(rows)[rr];
                                const gh = ctx.p.hitsRows(rows)[rr];
                                if (std.mem.eql(u8, std.mem.asBytes(&oh), std.mem.asBytes(&gh))) continue;
                                std.debug.print("GATE FAIL: scene={s} cam=({d},{d},{d},{d}) tile=({d},{d}) row={d}\n  oracle: t={d} id={d} zq={d} n=({d},{d},{d}) g=({d},{d},{d},{d})\n  gen   : t={d} id={d} zq={d} n=({d},{d},{d}) g=({d},{d},{d},{d})\n  list_o={any}\n  list_p={any}\n", .{
                                    sc.name,               c.w, c.h, c.ut, c.vt, tx, ty, rr,
                                    oh.t,                  oh.id, oh.zq, oh.nx, oh.ny, oh.nz, oh.gr, oh.gg, oh.gb, oh.ga,
                                    gh.t,                  gh.id, gh.zq, gh.nx, gh.ny, gh.nz, gh.gr, gh.gg, gh.gb, gh.ga,
                                    ctx.o.tileList(tx, ty), ctx.p.tileList(tx, ty),
                                });
                                return error.TestFailed;
                            }
                        }
                    }
                    // STYLE variant: geometry fields only (t,id,zq,nx,ny,nz —
                    // the first 24 bytes; gr..ga are the style plane, RG3)
                    {
                        var r: usize = 0;
                        while (r < rows) : (r += 1) {
                            const oh = std.mem.asBytes(&ctx.o.hitsRows(rows)[r]);
                            const gh = std.mem.asBytes(&ctx.g.hitsRows(rows)[r]);
                            try expectBytesEqual(oh[0..24], gh[0..24], "style-variant geometry fields");
                        }
                    }
                }
            }
            } // full frames, all cameras
        }
    }
    std.debug.print("RG1: geometry byte-identity PASS (7 scenes x 3 cameras incl. OFF-ORIGIN: tables, prep, order, probes, FULL FRAMES)\n", .{});
    std.debug.print("RG4: no-style gr..ga byte-identical to the oracle's glow accumulation (full-frame pass above)\n", .{});
}

// ---------------------------------------------------------------------------
// RG2: bins conservativeness — the BRUTE-FORCE RAY TRUTH BATTERY (v78).
// For sampled pixel rays an INDEPENDENT solver decides the truth, and
// every true hit's tile MUST contain the prim in BOTH modules' cached
// ranges. Solids: the oracle's own single-ray closed form (traceWorld —
// the pinned-correct near/far pick). Glows: the support ball's LINE-graze
// test (distance from center to the ray LINE <= R — no tangent math, the
// very set every slope bound must contain), skipping the rows the
// module's lawful behind-cull excludes. This is the battery class that
// caught the v77 draft bounds and the §11 finding #2 oracle bug; v78
// replaces containment-vs-oracle with it because both bounds are now
// camera-relative near-exact — the TRUTH is the pin, not the other bound.
// ---------------------------------------------------------------------------

fn rangeCovers(comptime M: type, r: ?M.TileRange, tx: u32, ty: u32) bool {
    const rg = r orelse return false;
    return rg.tx0 <= tx and tx <= rg.tx1 and rg.ty0 <= ty and ty <= rg.ty1;
}

test "RG2: bounds cover the brute-force ray truth (solids + glow balls, all cameras)" {
    var cases: [7]SceneCase = undefined;
    const scenes = allScenes(&cases);
    var total_o: usize = 0;
    var total_g: usize = 0;
    var truth_solids: usize = 0;
    var truth_glow: usize = 0;
    for (scenes) |*sc| {
        try buildAll(&sc.scene);
        for (CAMS, CAM_POS) |c, cam_pos| {
            ctx.o.frame(c, cam_pos);
            ctx.g.frame(c, cam_pos);
            // the mark ledger (informational — the exemption's price)
            var i: usize = 0;
            while (i < sc.scene.n) : (i += 1) {
                if (ctx.o.ranges[i]) |r| total_o += @as(usize, r.tx1 - r.tx0 + 1) * (r.ty1 - r.ty0 + 1);
                if (ctx.g.ranges[i]) |r| total_g += @as(usize, r.tx1 - r.tx0 + 1) * (r.ty1 - r.ty0 + 1);
            }
            // the battery: full pixel sweep on the small camera, every 4th
            // pixel on the big ones (cost law)
            const stride: u32 = if (c.w <= 128) 1 else 4;
            const du = 2.0 * c.ut / @as(f32, @floatFromInt(c.w));
            const dv = 2.0 * c.vt / @as(f32, @floatFromInt(c.h));
            var py: u32 = 0;
            while (py < c.h) : (py += stride) {
                var px: u32 = 0;
                while (px < c.w) : (px += stride) {
                    // the AWF pixel ray (the pixel loop's own expressions)
                    const u = -c.ut + du * (@as(f32, @floatFromInt(px)) + 0.5);
                    const v = c.vt - dv * (@as(f32, @floatFromInt(py)) + 0.5);
                    const tx = px / oracle.MOSAIC_TILE;
                    const ty = py / oracle.MOSAIC_TILE;
                    const d2 = u * u + v * v + 1.0;
                    var id: usize = 0;
                    while (id < sc.scene.n) : (id += 1) {
                        const h = &ctx.o.table().hot[id];
                        if (@intFromEnum(ctx.o.cold[id].kind) == 7) {
                            // GLOW: line-graze truth for the support ball,
                            // minus the rows the behind-cull lawfully drops
                            const ox = h.cx - cam_pos[0];
                            const oy = h.cy - cam_pos[1];
                            const oz = h.cz - cam_pos[2];
                            const R = h.rb;
                            if (oz + R < oracle.MOSAIC_S_NEAR) continue;
                            const oc2 = ox * ox + oy * oy + oz * oz;
                            if (oc2 <= R * R) continue; // camera inside: whole-screen rows, vacuous
                            const tca = ox * u + oy * v + oz * 1.0;
                            const dmin2 = oc2 - tca * tca / d2;
                            if (dmin2 > R * R) continue; // the line misses the ball
                            truth_glow += 1;
                            if (!rangeCovers(oracle, ctx.o.ranges[id], tx, ty)) {
                                std.debug.print("GATE FAIL: glow row {d} line-grazes at px ({d},{d}) but the ORACLE range misses the tile ({s}, cam off-origin={any})\n", .{ id, px, py, sc.name, cam_pos });
                                return error.TestFailed;
                            }
                            if (!rangeCovers(gen, ctx.g.ranges[id], tx, ty)) {
                                std.debug.print("GATE FAIL: glow row {d} line-grazes at px ({d},{d}) but the GENERATED range misses the tile ({s}, cam off-origin={any})\n", .{ id, px, py, sc.name, cam_pos });
                                return error.TestFailed;
                            }
                            continue;
                        }
                        // SOLID: the oracle's own closed-form visible-surface
                        // solver decides (independent of any binning bound)
                        const to = oracle.traceWorld(&ctx.o.table(), ctx.o.prep[0..sc.scene.n], @intCast(id), u, v, 1.0);
                        if (to == null) continue;
                        truth_solids += 1;
                        if (!rangeCovers(oracle, ctx.o.ranges[id], tx, ty)) {
                            std.debug.print("GATE FAIL: solid row {d} traceWorld-hit at px ({d},{d}) but the ORACLE range misses the tile ({s})\n", .{ id, px, py, sc.name });
                            return error.TestFailed;
                        }
                        if (!rangeCovers(gen, ctx.g.ranges[id], tx, ty)) {
                            std.debug.print("GATE FAIL: solid row {d} traceWorld-hit at px ({d},{d}) but the GENERATED range misses the tile ({s}) — under-covering is CORRUPTION\n", .{ id, px, py, sc.name });
                            return error.TestFailed;
                        }
                    }
                }
            }
        }
    }
    const ratio = @as(f64, @floatFromInt(total_g)) / @as(f64, @floatFromInt(total_o));
    std.debug.print("RG2: ray-truth battery PASS ({d} solid truths + {d} glow truths, all cameras; marks oracle {d}, generated {d}, ratio {d:.3}x)\n", .{ truth_solids, truth_glow, total_o, total_g, ratio });
}

// ---------------------------------------------------------------------------
// RG3: style tolerance vs an INDEPENDENT f64 reference
// ---------------------------------------------------------------------------

// the fixture's declaration, restated HERE (independence: nothing is read
// from the emitted module — the gate and the emitter are two implementations
// of docs/OPT_RENDER.md section 3)
const REF_TAU: f64 = 0.3515625; // `cel 0.35` parsed as Q24.8 -> 90/256
const REF_SUN: [3]f64 = blk: {
    const x: f64 = 1.0;
    const y: f64 = 2.0;
    const z: f64 = 1.0;
    const l = @sqrt(x * x + y * y + z * z);
    break :blk .{ x / l, y / l, z / l };
};
const REF_STOPS: [3]struct { x: f64, c: [3]f64 } = .{
    .{ .x = 0.0, .c = .{ 0x60, 0x60, 0x60 } },
    .{ .x = 0.55, .c = .{ 0xB0, 0xB0, 0xD0 } },
    .{ .x = 1.0, .c = .{ 0xFF, 0xFF, 0xFF } },
};
fn refRamp(x: f64, ch: usize) f64 {
    if (x <= REF_STOPS[0].x) return REF_STOPS[0].c[ch] / 255.0;
    if (x >= REF_STOPS[REF_STOPS.len - 1].x) return REF_STOPS[REF_STOPS.len - 1].c[ch] / 255.0;
    var seg: usize = 0;
    while (seg + 2 < REF_STOPS.len and x > REF_STOPS[seg + 1].x) seg += 1;
    const a = REF_STOPS[seg];
    const b = REF_STOPS[seg + 1];
    const t = (x - a.x) / (b.x - a.x);
    return (a.c[ch] + t * (b.c[ch] - a.c[ch])) / 255.0;
}

test "RG3: the fused style kernel vs the independent f64 reference" {
    var cases: [7]SceneCase = undefined;
    const scenes = allScenes(&cases);
    const LSB: f64 = 1.0 / 255.0;
    const TOL: f64 = LSB + 3.0e-6; // 1 LSB (vertex rounding + the kink lerp) + f32 lerp slack
    const BAND: f64 = 1.0 / 4096.0; // the 2^-12 tau-window
    var max_err: f64 = 0;
    var band_edge_events: usize = 0;
    var band_edge_disagreements: usize = 0;
    var outside_disagreements: usize = 0;
    var checked: usize = 0;

    for (scenes) |*sc| {
        try buildAll(&sc.scene);
        for (CAMS, CAM_POS) |c, cam_pos| {
            ctx.o.frame(c, cam_pos);
            ctx.g.frame(c, cam_pos);
            ctx.p.frame(c, cam_pos);
            // v78: ALL cameras (the binning is camera-relative in both
            // modules — the §11 finding #2 fix)
            const ntx = oracle.tilesX(c.w);
            const nty = oracle.tilesY(c.h);
            var ty: u32 = 0;
            while (ty < nty) : (ty += 1) {
                var tx: u32 = 0;
                while (tx < ntx) : (tx += 1) {
                    const rows = Oracle.tileRows(c, tx, ty);
                    ctx.g.renderTile(c, tx, ty, null);
                    ctx.p.renderTile(c, tx, ty, null);
                    var r: usize = 0;
                    while (r < rows) : (r += 1) {
                        const gh = ctx.g.hitsRows(rows)[r];
                        const ph = ctx.p.hitsRows(rows)[r];
                        if (gh.id == gen.NO_HIT) continue;
                        checked += 1;
                        const rgba = ctx.g.cold[gh.id].rgba;
                        const pr: f64 = @as(f64, @floatFromInt((rgba >> 24) & 0xFF)) / 255.0;
                        const pg: f64 = @as(f64, @floatFromInt((rgba >> 16) & 0xFF)) / 255.0;
                        const pb: f64 = @as(f64, @floatFromInt((rgba >> 8) & 0xFF)) / 255.0;
                        const pa: f64 = @as(f64, @floatFromInt(rgba & 0xFF)) / 255.0;
                        // the reference: direct nl >= tau in f64 (NOT squared)
                        const nl64 = @as(f64, gh.nx) * REF_SUN[0] + @as(f64, gh.ny) * REF_SUN[1] + @as(f64, gh.nz) * REF_SUN[2];
                        const lit_ref = nl64 >= REF_TAU;
                        // the module's squared pick (its own f32 math)
                        const nl32 = gh.nx * gen.SUN_X + gh.ny * gen.SUN_Y + gh.nz * gen.SUN_Z;
                        const lit_mod = (nl32 > 0.0) and (nl32 * nl32 >= gen.TAU_SQ);
                        // band-edge accounting (the squared-vs-direct law)
                        if (lit_ref != lit_mod) {
                            if (@abs(nl64 - REF_TAU) <= BAND) {
                                band_edge_disagreements += 1;
                            } else {
                                outside_disagreements += 1;
                            }
                        }
                        if (@abs(nl64 - REF_TAU) <= BAND) band_edge_events += 1;
                        // the color: ramp(lum) * prim + the plain variant's
                        // glow (RG4-pinned byte-identical — the reference
                        // glow term)
                        const lum: f64 = if (lit_ref) nl64 else 0.0;
                        const want_r = refRamp(lum, 0) * pr + ph.gr;
                        const want_g = refRamp(lum, 1) * pg + ph.gg;
                        const want_b = refRamp(lum, 2) * pb + ph.gb;
                        const want_a = pa + ph.ga;
                        const chan_err = [_]f64{ @abs(@as(f64, gh.gr) - want_r), @abs(@as(f64, gh.gg) - want_g), @abs(@as(f64, gh.gb) - want_b) };
                        for (chan_err) |e| {
                            if (e > max_err) max_err = e;
                            if (e > TOL) {
                                std.debug.print("GATE FAIL: channel error {d} > {d} (scene {s}, lum {d:.6})\n", .{ e, TOL, sc.name, lum });
                                return error.TestFailed;
                            }
                        }
                        const err_a = @abs(@as(f64, gh.ga) - want_a);
                        if (err_a > 1.0e-5) {
                            std.debug.print("GATE FAIL: alpha error {d} (scene {s})\n", .{ err_a, sc.name });
                            return error.TestFailed;
                        }
                    }
                }
            }
        }
    }
    std.debug.print("RG3: style tolerance PASS ({d} winner pixels; max channel error {d:.6} vs 1 LSB {d:.6}; band-edge pixels {d}, disagreements inside the 2^-12 window {d}, OUTSIDE {d})\n", .{ checked, max_err, LSB, band_edge_events, band_edge_disagreements, outside_disagreements });
    try testing.expect(outside_disagreements == 0); // the load-bearing pin
}

// ---------------------------------------------------------------------------
// RG3w3: the WAVE-3 STYLE NODES vs the independent f64 reference
// (multi-band cel + fog + quantize — demo/render_sphere_w3.lila's #w3)
// ---------------------------------------------------------------------------

// the w3 fixture's declaration, restated HERE (independence — the same
// doctrine as REF_TAU: nothing is read from the emitted module)
const W3_T: [3]f64 = .{ 0.30078125, 0.62109375, 0.8515625 }; // cel 0.30 0.62 0.85 (Q24.8)
const W3_FOG_R: f64 = 128.0 / 255.0;
const W3_FOG_G: f64 = 144.0 / 255.0;
const W3_FOG_B: f64 = 168.0 / 255.0;
const W3_FOG_START: f64 = 4.0;
const W3_FOG_END: f64 = 16.0;
const W3_QUANT_SCALE: f64 = 23.0; // quantize: 24 levels

/// the reference band law (DIRECT comparisons in f64 — the module's
/// squared f32 chain is the defendant): 0 below t0; t_k in band k; nl in
/// the top band.
fn refLumW3(nl: f64) f64 {
    if (nl <= 0.0) return 0.0;
    if (nl >= W3_T[2]) return nl;
    if (nl >= W3_T[1]) return W3_T[1];
    if (nl >= W3_T[0]) return W3_T[0];
    return 0.0;
}

/// the BAND INDEX (0 = shadow, 1..N-1 = mid bands, N = the top band) — the
/// band-edge accounting compares INDICES, never float equality (the top
/// band's continuous nl differs f32-vs-f64 everywhere; the LAW is the pick)
fn refBandW3(nl: f64) usize {
    if (nl <= 0.0) return 0;
    if (nl >= W3_T[2]) return 3;
    if (nl >= W3_T[1]) return 2;
    if (nl >= W3_T[0]) return 1;
    return 0;
}

test "RG3w3: multi-band cel + fog + quantize vs the independent f64 reference" {
    var cases: [7]SceneCase = undefined;
    const scenes = allScenes(&cases);
    const LSB: f64 = 1.0 / 255.0;
    const TOL: f64 = LSB + 3.0e-6;
    const BAND: f64 = 1.0 / 4096.0; // the 2^-12 band-edge window
    // the quantize boundary window: the pre-quantize color's slack (TOL)
    // can cross a round(k + 0/5) boundary of c*23 — inside the window the
    // reference accepts either rounding; OUTSIDE it the picks must agree
    const QWIN: f64 = W3_QUANT_SCALE * TOL + 1.0e-6;
    var max_err: f64 = 0;
    var band_edge_events: usize = 0;
    var band_edge_disagreements: usize = 0;
    var outside_disagreements: usize = 0;
    var q_boundary_events: usize = 0;
    var checked: usize = 0;
    var glow_checked: usize = 0;

    for (scenes) |*sc| {
        try buildAll(&sc.scene);
        for (CAMS, CAM_POS) |c, cam_pos| {
            ctx.o.frame(c, cam_pos);
            ctx.w.frame(c, cam_pos);
            ctx.p.frame(c, cam_pos);
            const ntx = oracle.tilesX(c.w);
            const nty = oracle.tilesY(c.h);
            var ty: u32 = 0;
            while (ty < nty) : (ty += 1) {
                var tx: u32 = 0;
                while (tx < ntx) : (tx += 1) {
                    const rows = Oracle.tileRows(c, tx, ty);
                    ctx.o.renderTile(c, tx, ty, null);
                    ctx.w.renderTile(c, tx, ty, null);
                    ctx.p.renderTile(c, tx, ty, null);
                    var r: usize = 0;
                    while (r < rows) : (r += 1) {
                        const wh = ctx.w.hitsRows(rows)[r];
                        const ph = ctx.p.hitsRows(rows)[r];
                        // the geometry plane is UNTOUCHED by the style nodes
                        // (RG1's law extended: the first 24 B of every Hit —
                        // t/id/zq/nx/ny/nz — byte-identical to the oracle)
                        const oh = ctx.o.hitsRows(rows)[r];
                        try testing.expectEqual(oh.t, wh.t);
                        try testing.expectEqual(oh.id, wh.id);
                        try testing.expectEqual(oh.zq, wh.zq);
                        try testing.expectEqual(oh.nx, wh.nx);
                        try testing.expectEqual(oh.ny, wh.ny);
                        try testing.expectEqual(oh.nz, wh.nz);

                        if (wh.id == genw3.NO_HIT) {
                            // the no-winner emission branch: the glow leg
                            // (byte-identical to the plain module's, RG4's
                            // law) QUANTIZED but never fogged. The only slack
                            // is the f32-vs-f64 round decision — a boundary
                            // window around each k + 0/5 point (the glow is
                            // byte-identical, so the window is ulp-scale)
                            if (ph.gr != 0.0 or ph.gg != 0.0 or ph.gb != 0.0) glow_checked += 1;
                            const chan = [3]f64{ wh.gr, wh.gg, wh.gb };
                            const glow_ref = [3]f64{ ph.gr, ph.gg, ph.gb };
                            for (0..3) |ch| {
                                const g23 = @as(f64, glow_ref[ch]) * W3_QUANT_SCALE;
                                const near_boundary = @abs(g23 - @floor(g23) - 0.5) <= 1.0e-4;
                                const q_ref = @round(g23) / W3_QUANT_SCALE;
                                const e = @abs(chan[ch] - q_ref);
                                if (!near_boundary and e > 1.0e-6) {
                                    std.debug.print("GATE FAIL(w3): glow-branch quantize channel {d} error {d} (scene {s})\n", .{ ch, e, sc.name });
                                    return error.TestFailed;
                                }
                            }
                            // the glow alpha rides unquantized
                            try testing.expectApproxEqAbs(@as(f64, ph.ga), @as(f64, wh.ga), 1e-6);
                            continue;
                        }
                        checked += 1;
                        const rgba = ctx.w.cold[wh.id].rgba;
                        const pr: f64 = @as(f64, @floatFromInt((rgba >> 24) & 0xFF)) / 255.0;
                        const pg: f64 = @as(f64, @floatFromInt((rgba >> 16) & 0xFF)) / 255.0;
                        const pb: f64 = @as(f64, @floatFromInt((rgba >> 8) & 0xFF)) / 255.0;
                        const pa: f64 = @as(f64, @floatFromInt(rgba & 0xFF)) / 255.0;

                        // the reference lum: the DIRECT band law in f64 (the
                        // module's squared f32 chain is the defendant). The
                        // COLOR reference below feeds the module's OWN pick
                        // (recomputed here from the same f32 chain) — the
                        // BAND LAW is pinned separately by the accounting
                        const nl64 = @as(f64, wh.nx) * REF_SUN[0] + @as(f64, wh.ny) * REF_SUN[1] + @as(f64, wh.nz) * REF_SUN[2];
                        const lum_ref = refLumW3(nl64);
                        // the module's own squared pick (its f32 chain — the
                        // kernel's emitted math, mirrored exactly)
                        const nl32 = wh.nx * genw3.SUN_X + wh.ny * genw3.SUN_Y + wh.nz * genw3.SUN_Z;
                        const lum_mod: f64 = blk: {
                            if (nl32 <= 0.0) break :blk 0.0;
                            if (nl32 * nl32 >= genw3.CEL_TSQ[genw3.CEL_N - 1]) break :blk @as(f64, nl32);
                            var pick: f32 = 0.0;
                            var k: usize = genw3.CEL_N - 1;
                            while (k > 0) : (k -= 1) {
                                if (pick == 0.0 and nl32 * nl32 >= genw3.CEL_TSQ[k - 1]) pick = genw3.CEL_T[k - 1];
                            }
                            break :blk @as(f64, pick);
                        };
                        // band-edge accounting: a band-index disagreement
                        // near ANY edge (2^-12) is the squared-vs-direct
                        // rounding; OUTSIDE is a real failure
                        if (refBandW3(nl64) != refBandW3(lum_mod)) {
                            var near_edge = false;
                            for (W3_T) |t| {
                                if (@abs(nl64 - t) <= BAND) near_edge = true;
                            }
                            if (near_edge) band_edge_disagreements += 1 else outside_disagreements += 1;
                        }
                        for (W3_T) |t| {
                            if (@abs(nl64 - t) <= BAND) band_edge_events += 1;
                        }

                        // the per-channel reference, stage by stage (the
                        // emitted kernel's exact order), fed the module's OWN
                        // band pick (the band law is pinned above by the
                        // accounting; this pins the PIPELINE math):
                        //   style:  ramp(lum) * prim
                        //   glow:   + the plain twin's glow (the RG4-pinned term)
                        //   fog:    blend toward the fog color by the WINNER's t
                        //   quant:  round(c * 23) / 23 (alpha never)
                        const glow = [3]f64{ ph.gr, ph.gg, ph.gb };
                        const prim = [3]f64{ pr, pg, pb };
                        const fog_rgb = [3]f64{ W3_FOG_R, W3_FOG_G, W3_FOG_B };
                        const fog_f = @max(@min((@as(f64, wh.t) - W3_FOG_START) / (W3_FOG_END - W3_FOG_START), 1.0), 0.0);
                        const pre_q: [3]f64 = blk: {
                            var w: [3]f64 = undefined;
                            for (0..3) |ch| {
                                const style_c = refRamp(lum_mod, ch) * prim[ch] + glow[ch];
                                w[ch] = style_c + (fog_rgb[ch] - style_c) * fog_f;
                            }
                            break :blk w;
                        };
                        const want: [3]f64 = blk: {
                            var w: [3]f64 = undefined;
                            for (0..3) |ch| {
                                w[ch] = @round(pre_q[ch] * W3_QUANT_SCALE) / W3_QUANT_SCALE;
                            }
                            break :blk w;
                        };
                        const got = [3]f64{ wh.gr, wh.gg, wh.gb };
                        for (0..3) |ch| {
                            // the quantize boundary: the module's f32 slack
                            // (<= TOL from the style/fog stages) can flip a
                            // rounding decision — but ONLY where the PRE-
                            // QUANTIZE color sits within the window of a
                            // k + 0/5 rounding point (the check is on pre_q,
                            // NEVER on the post-quantize value, which is
                            // integral by construction)
                            const frac = @abs(pre_q[ch] * W3_QUANT_SCALE - @floor(pre_q[ch] * W3_QUANT_SCALE) - 0.5);
                            const boundary = frac <= QWIN;
                            const e = @abs(got[ch] - want[ch]);
                            if (boundary) {
                                q_boundary_events += 1;
                                if (e > 1.0 / W3_QUANT_SCALE + TOL) {
                                    std.debug.print("GATE FAIL(w3): channel {d} error {d} at a quantize boundary (scene {s})\n", .{ ch, e, sc.name });
                                    return error.TestFailed;
                                }
                            } else {
                                if (e > max_err) max_err = e;
                                if (e > TOL) {
                                    std.debug.print("GATE FAIL(w3): channel {d} error {d} > {d} (scene {s}, lum {d:.6})\n", .{ ch, e, TOL, sc.name, lum_ref });
                                    return error.TestFailed;
                                }
                            }
                        }
                        // the alpha: prim_a + glow_a, unquantized (coverage)
                        const want_a = pa + @as(f64, ph.ga);
                        const err_a = @abs(@as(f64, wh.ga) - want_a);
                        if (err_a > 1.0e-5) {
                            std.debug.print("GATE FAIL(w3): alpha error {d} (scene {s})\n", .{ err_a, sc.name });
                            return error.TestFailed;
                        }
                    }
                }
            }
        }
    }
    std.debug.print("RG3w3: wave-3 style tolerance PASS ({d} winner pixels + {d} pure-glow; max channel error {d:.6} vs 1 LSB {d:.6}; cel band-edge pixels {d}, disagreements inside the 2^-12 window {d}, OUTSIDE {d}; quantize boundary pixels {d})\n", .{ checked, glow_checked, max_err, LSB, band_edge_events, band_edge_disagreements, outside_disagreements, q_boundary_events });
    try testing.expect(outside_disagreements == 0); // the load-bearing pin
    try testing.expect(q_boundary_events > 0); // the boundary doctrine is exercised
}

// ---------------------------------------------------------------------------
// RG5: contract loudness (the manifest IS the contract)
// ---------------------------------------------------------------------------

test "RG5: foreign kinds, squashed spheres, zero quats, kind 99 — named BadSpecs" {
    var buf: [4 * SPEC_STRIDE]u8 align(4) = undefined;
    writeSpec(buf[0..SPEC_STRIDE], 1, 0, 0, 10, .{ 0, 0, 0, 1 }, 0.5, 0.5, 0.5, -1, 1, 0xFFFFFFFF); // cylinder: foreign to the manifest
    writeSpec(buf[SPEC_STRIDE..][0..SPEC_STRIDE], 0, 0, 0, 10, .{ 0, 0, 0, 1 }, 0.5, 0.7, 0.9, -1, 1, 0xFFFFFFFF); // squashed sphere
    writeSpec(buf[2 * SPEC_STRIDE..][0..SPEC_STRIDE], 0, 0, 0, 10, .{ 0, 0, 0, 0 }, 1, 1, 1, -1, 1, 0xFFFFFFFF); // zero quat
    writeSpec(buf[3 * SPEC_STRIDE..][0..SPEC_STRIDE], 99, 0, 0, 10, .{ 0, 0, 0, 1 }, 1, 1, 1, -1, 1, 0xFFFFFFFF); // kind 99 (the v75 trap)

    const names = [_][]const u8{ "cylinder(kind 1)", "squashed sphere", "zero quat", "kind 99" };
    var k: usize = 0;
    while (k < 4) : (k += 1) {
        // runtime index slices degrade alignment to 1; the offsets are
        // 60*k (divisible by 4), so the alignCast is exact
        const one: []align(4) const u8 = @alignCast(buf[k * SPEC_STRIDE ..][0..SPEC_STRIDE]);
        const g_specs = std.mem.bytesAsSlice(gen.PrimSpec, one);
        var h: [1]gen.HotRow = undefined;
        var c: [1]gen.ColdRow = undefined;
        const got = if (gen.buildTable(g_specs, h[0..], c[0..])) false else |e| e == error.BadSpec;
        if (!got) {
            std.debug.print("GATE FAIL: {s} was not a BadSpec in the generated module\n", .{names[k]});
            return error.TestFailed;
        }
    }
    // the oracle's side: cylinder and the squashed ellipsoid ARE legal
    // generic rows (the classes are the manifest's, not the module's). The
    // kind-99 byte is unsafe to switch on at module level (the v75 lesson)
    // — the BRIDGE reads the raw byte first; pinned in test_mosaic_abi.
    {
        const one = buf[0..SPEC_STRIDE];
        const o_specs = std.mem.bytesAsSlice(oracle.PrimSpec, one);
        var h: [1]oracle.HotRow = undefined;
        var c: [1]oracle.ColdRow = undefined;
        try oracle.buildTable(o_specs, h[0..], c[0..]); // must ACCEPT
    }
    {
        const one = buf[SPEC_STRIDE..][0..SPEC_STRIDE];
        const o_specs = std.mem.bytesAsSlice(oracle.PrimSpec, one);
        var h: [1]oracle.HotRow = undefined;
        var c: [1]oracle.ColdRow = undefined;
        try oracle.buildTable(o_specs, h[0..], c[0..]); // must ACCEPT
    }
    {
        const one = buf[2 * SPEC_STRIDE..][0..SPEC_STRIDE];
        const o_specs = std.mem.bytesAsSlice(oracle.PrimSpec, one);
        var h: [1]oracle.HotRow = undefined;
        var c: [1]oracle.ColdRow = undefined;
        try testing.expectError(error.BadSpec, oracle.buildTable(o_specs, h[0..], c[0..]));
    }
    std.debug.print("RG5: contract loudness PASS (foreign kinds + squashed sphere + zero quat -> BadSpec; never wrong pixels)\n", .{});
}

// ---------------------------------------------------------------------------
// RG6: layout cross-pins
// ---------------------------------------------------------------------------

test "RG6: every emitted row's size equals mosaic.zig's; the plane matches the manifest" {
    try testing.expectEqual(@sizeOf(oracle.HotRow), @sizeOf(gen.HotRow));
    try testing.expectEqual(@sizeOf(oracle.ColdRow), @sizeOf(gen.ColdRow));
    try testing.expectEqual(@sizeOf(oracle.PrimSpec), @sizeOf(gen.PrimSpec));
    try testing.expectEqual(@sizeOf(oracle.Prep), @sizeOf(gen.Prep));
    try testing.expectEqual(@sizeOf(oracle.Hit), @sizeOf(gen.Hit));
    try testing.expectEqual(@sizeOf(oracle.Stats), @sizeOf(gen.Stats));
    try testing.expectEqual(@sizeOf(oracle.Hit), @sizeOf(genp.Hit));
    // the ABI pins (identical in both variants)
    try testing.expectEqual(oracle.MOSAIC_TILE, gen.MOSAIC_TILE);
    try testing.expectEqual(oracle.MOSAIC_TILE, genp.MOSAIC_TILE);
    try testing.expectEqual(oracle.MOSAIC_S_NEAR, gen.MOSAIC_S_NEAR);
    try testing.expectEqual(oracle.MOSAIC_S_FAR, gen.MOSAIC_S_FAR);
    try testing.expectEqual(oracle.NO_HIT, gen.NO_HIT);
    // the manifest's declared plane (demo/render_sphere.lila: max_prims 320)
    try testing.expectEqual(@as(u32, 320), gen.MOSAIC_MAX_PRIMS);
    try testing.expectEqual(@as(u32, 320), genp.MOSAIC_MAX_PRIMS);
    try testing.expectEqual(gen.MOSAIC_MAX_PRIMS, gen.MOSAIC_MAX_LIST);
    // the style constants the RG3 reference restates (cross-pinned: if the
    // emitter's baking drifts, RG3's independent numbers stop matching)
    try testing.expectApproxEqAbs(@as(f32, 0.3515625), gen.TAU, 0.0);
    try testing.expectApproxEqAbs(@as(f32, @floatCast(REF_SUN[0])), gen.SUN_X, 1e-7);
    try testing.expectApproxEqAbs(@as(f32, @floatCast(REF_SUN[1])), gen.SUN_Y, 1e-7);
    try testing.expectApproxEqAbs(@as(f32, @floatCast(REF_SUN[2])), gen.SUN_Z, 1e-7);
    // v79 wave 3: the w3 fixture's consts (RG3w3's cross-pins — the multi-
    // band thresholds, the fog blend, the quantize grid)
    try testing.expectEqual(@as(usize, 3), genw3.CEL_N);
    try testing.expectApproxEqAbs(@as(f32, 0.30078125), genw3.CEL_T[0], 0.0);
    try testing.expectApproxEqAbs(@as(f32, 0.62109375), genw3.CEL_T[1], 0.0);
    try testing.expectApproxEqAbs(@as(f32, 0.8515625), genw3.CEL_T[2], 0.0);
    try testing.expectApproxEqAbs(genw3.CEL_T[0] * genw3.CEL_T[0], genw3.CEL_TSQ[0], 0.0);
    try testing.expectApproxEqAbs(genw3.CEL_T[1] * genw3.CEL_T[1], genw3.CEL_TSQ[1], 0.0);
    try testing.expectApproxEqAbs(genw3.CEL_T[2] * genw3.CEL_T[2], genw3.CEL_TSQ[2], 0.0);
    try testing.expectApproxEqAbs(@as(f32, @floatCast(W3_FOG_R)), genw3.FOG_R, 1e-7);
    try testing.expectApproxEqAbs(@as(f32, @floatCast(W3_FOG_G)), genw3.FOG_G, 1e-7);
    try testing.expectApproxEqAbs(@as(f32, @floatCast(W3_FOG_B)), genw3.FOG_B, 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 4.0), genw3.FOG_START, 0.0);
    try testing.expectApproxEqAbs(@as(f32, 16.0), genw3.FOG_END, 0.0);
    try testing.expectApproxEqAbs(@as(f32, @floatCast(1.0 / (W3_FOG_END - W3_FOG_START))), genw3.FOG_INV, 1e-7);
    try testing.expectEqual(@as(u32, 24), genw3.QUANT_LEVELS);
    try testing.expectApproxEqAbs(@as(f32, 23.0), genw3.QUANT_SCALE, 0.0);
    std.debug.print("RG6: layout cross-pins PASS (spec 60 / hot 16 / cold 48 / prep 76 / hit 40 / stats 48; plane 320)\n", .{});
}


// ---------------------------------------------------------------------------
// v78 WAVE 2: the capsule + box differential (RG1/RG2 over the game-geometry
// vocabulary). The oracle runs the GENERIC arms (buildTable's capsule/box +
// tracePrim's convex-union / 3-slab + the dual-tangent / hull binning);
// the generated module runs the wave-2 synthesis. Sphere rows still carry
// the L4 normalization (identity quats); capsule/box rows keep their RAW
// rotations in BOTH modules (the orientation is load-bearing — the gen's
// prep/trace rotation math is the generic verbatim).
// ---------------------------------------------------------------------------

fn capsuleScene() Scene {
    // horizontal/vertical/rotated segments, a degenerate z0==z1 (a sphere
    // in capsule clothing), tangent-grazers, behind-camera
    var s = Scene{};
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        const r = 0.25 + rnd() * 0.5;
        const z0v = -1.5 + rnd() * 3.0;
        const z1v = z0v + 0.5 + rnd() * 4.0;
        s.push(8, rndSym() * 3.0, rndSym() * 1.5, 4.0 + rnd() * 20.0, rndQuat(), r, r, 1, z0v, z1v, 0xAABBCCFF);
    }
    // degenerate: z0 == z1 (the law says legal — a sphere)
    s.push(8, 0.5, 0.2, 8.0, .{ 0.2, 0.3, 0.4, 0.9 }, 0.6, 0.6, 1, 1.0, 1.0, 0xDEADBEEF);
    // long capsule crossing the near plane
    s.push(8, 0.0, 0.0, 2.5, .{ 0, 0, 0.7071067811865476, 0.7071067811865476 }, 0.4, 0.4, 1, -6.0, 6.0, 0x11223344);
    return s;
}

fn boxScene() Scene {
    // axis-aligned + rotated + huge + sliver + camera-plane straddler
    var s = Scene{};
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        s.push(5, rndSym() * 3.0, rndSym() * 2.0, 4.0 + rnd() * 20.0, rndQuat(), 0.2 + rnd() * 0.8, 0.2 + rnd() * 0.8, 0.2 + rnd() * 0.8, -1, 1, 0x998877FF);
    }
    // a wall slab (thin box, big face)
    s.push(5, 0.0, -0.5, 9.0, .{ 0.1, 0.2, 0.3, 0.95 }, 4.0, 0.05, 3.0, -1, 1, 0x55667788);
    // rotated 45-deg box near the camera
    s.push(5, 0.3, 0.0, 3.5, .{ 0, 0, 0.7071067811865476, 0.7071067811865476 }, 0.6, 0.6, 0.6, -1, 1, 0x12121234);
    // straddler (center just behind the camera plane)
    s.push(5, 0.0, 0.0, 0.3, rndQuat(), 1.0, 1.0, 1.0, -1, 1, 0x333333FF);
    return s;
}

fn mixedScene() Scene {
    // all four kinds interleaved — the visit-order + glow-sums proof
    var s = Scene{};
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        const r = 0.3 + rnd() * 0.6;
        s.push(0, rndSym() * 3.0, rndSym() * 2.0, 5.0 + rnd() * 16.0, rndQuat(), r, r, r, -1, 1, 0xAA0000FF);
        s.push(8, rndSym() * 3.0, rndSym() * 2.0, 5.0 + rnd() * 16.0, rndQuat(), r, r, 1, -1.0 + rnd(), 1.0 + rnd(), 0x00AA00FF);
        s.push(5, rndSym() * 3.0, rndSym() * 2.0, 5.0 + rnd() * 16.0, rndQuat(), r, r, r, -1, 1, 0x0000AAFF);
        s.push(7, rndSym() * 3.0, rndSym() * 2.0, 5.0 + rnd() * 16.0, rndQuat(), 0.2 + rnd() * 0.4, 1, 0.6 + rnd() * 1.2, -1, 1, 0x00AAAAFF);
    }
    return s;
}

test "RG1-wave2: capsule/box/mixed geometry byte-identity + RG2 coverage" {
    const W2Type = struct {
        hot: [MAX_PRIMS]genw.HotRow = undefined,
        cold: [MAX_PRIMS]genw.ColdRow = undefined,
        prep: [MAX_PRIMS]genw.Prep = undefined,
        order: [MAX_PRIMS]u16 = undefined,
        ranges: [MAX_PRIMS]?genw.TileRange = undefined,
        hits: [1024]genw.Hit = undefined,
        scratch: [MAX_PRIMS]u16 = undefined,
        n: usize = 0,

        fn build(self: *@This(), specs: []const genw.PrimSpec) !void {
            self.n = specs.len;
            try genw.buildTable(specs, self.hot[0..specs.len], self.cold[0..specs.len]);
        }
        fn frame(self: *@This(), c: CamT, cam_pos: [3]f32) void {
            const mc = genw.Camera{ .w = c.w, .h = c.h, .ut = c.ut, .vt = c.vt };
            const tab = genw.PrimTable{ .hot = self.hot[0..self.n], .cold = self.cold[0..self.n] };
            genw.prepFrame(&tab, cam_pos, self.prep[0..self.n]);
            genw.planFrameInto(&tab, self.prep[0..self.n], &mc, cam_pos, self.order[0..self.n], self.ranges[0..self.n]);
        }
        fn tileList(self: *@This(), tx: u32, ty: u32) []const u16 {
            if (tx == 4 and ty == 0) {
                std.debug.print("tileList(4,0) n={d}: ranges=", .{self.n});
                for (self.ranges[0..self.n], 0..) |r, i| {
                    if (r) |rg| std.debug.print("[{d}:{d},{d}:{d}]", .{ rg.tx0, rg.tx1, rg.ty0, rg.ty1 }) else std.debug.print("null", .{});
                    _ = i;
                }
                std.debug.print("\n", .{});
            }
            var k: usize = 0;
            for (self.order[0..self.n]) |id| {
                const r = self.ranges[id] orelse continue;
                if (tx >= r.tx0 and tx <= r.tx1 and ty >= r.ty0 and ty <= r.ty1) {
                    self.scratch[k] = id;
                    k += 1;
                }
            }
            return self.scratch[0..k];
        }
        fn renderTile(self: *@This(), c: CamT, tx: u32, ty: u32) void {
            const mc = genw.Camera{ .w = c.w, .h = c.h, .ut = c.ut, .vt = c.vt };
            const tab = genw.PrimTable{ .hot = self.hot[0..self.n], .cold = self.cold[0..self.n] };
            std.debug.print("renderTile A tx={d} ty={d} tile={d}\n", .{ tx, ty, genw.MOSAIC_TILE });
            std.debug.print("renderTile B\n", .{});
            const px0 = tx * genw.MOSAIC_TILE;
            const py0 = ty * genw.MOSAIC_TILE;
            std.debug.print("renderTile C w={d} h={d} px0={d} py0={d} tx={d} ty={d}\n", .{ c.w, c.h, px0, py0, tx, ty });
            const rows_w: i64 = @min(@as(i64, genw.MOSAIC_TILE), @as(i64, c.w) - @as(i64, px0));
            const rows_h: i64 = @min(@as(i64, genw.MOSAIC_TILE), @as(i64, c.h) - @as(i64, py0));
            const rows_us: usize = @intCast(rows_w * rows_h);
            const rows = rows_us;
            std.debug.print("renderTile D rows={d}\n", .{rows});
            const lst = self.tileList(tx, ty);
            std.debug.print("renderTile E list.len={d}\n", .{lst.len});
            genw.renderTilePackedVec(&tab, self.prep[0..self.n], &mc, tx, ty, lst, self.hits[0..rows], null);
            std.debug.print("renderTile F done\n", .{});
        }
    };
    var W2: W2Type = .{};

    const w2_scenes = [_]SceneCase{
        .{ .name = "capsules", .scene = capsuleScene() },
        .{ .name = "boxes", .scene = boxScene() },
        .{ .name = "mixed4", .scene = mixedScene() },
    };

    for (&w2_scenes) |*sc| {
        std.debug.print("=== scene {s} ===\n", .{sc.name});
        const specs = sc.scene.genSpecs(genw);
        try W2.build(specs);
        try ctx.o.build(sc.scene.nrmSpecs());
        ctx.o.frame(CAMS[0], CAM_POS[0]);

        // hot rows: ALL bytes (center + the computed bound)
        try expectBytesEqual(
            std.mem.sliceAsBytes(ctx.o.hot[0..sc.scene.n]),
            std.mem.sliceAsBytes(W2.hot[0..sc.scene.n]),
            "wave2 hot rows",
        );
        // cold rows: every field EXCEPT the quat (the L4 note applies to
        // spheres only; capsule/box quats are compared via the prep bytes)
        {
            var i: usize = 0;
            while (i < sc.scene.n) : (i += 1) {
                const oc = &ctx.o.cold[i];
                const gc = &W2.cold[i];
                try testing.expectEqual(oc.k0, gc.k0);
                try testing.expectEqual(oc.k1, gc.k1);
                try testing.expectEqual(oc.k2, gc.k2);
                try testing.expectEqual(oc.k3, gc.k3);
                try testing.expectEqual(oc.z0, gc.z0);
                try testing.expectEqual(oc.z1, gc.z1);
                try testing.expectEqual(@intFromEnum(oc.kind), @intFromEnum(gc.kind));
                try testing.expectEqual(oc.rgba, gc.rgba);
            }
        }

        for (CAMS, CAM_POS) |c, cam_pos| {
            ctx.o.frame(c, cam_pos);
            W2.frame(c, cam_pos);
            // prep: ALL bytes (the rotation rows for capsule/box are the
            // generic verbatim — byte-identity here IS the proof)
            try expectBytesEqual(
                std.mem.sliceAsBytes(ctx.o.prep[0..sc.scene.n]),
                std.mem.sliceAsBytes(W2.prep[0..sc.scene.n]),
                "wave2 prep rows",
            );
            // draw order
            var i: usize = 0;
            while (i < sc.scene.n) : (i += 1) {
                if (ctx.o.order[i] != W2.order[i]) {
                    std.debug.print("GATE FAIL: wave2 draw order differs at {d} ({d} vs {d})\n", .{ i, ctx.o.order[i], W2.order[i] });
                    return error.TestFailed;
                }
            }
            // full frames: every tile, byte-for-byte (ALL cameras)
            const ntx = oracle.tilesX(c.w);
            const nty = oracle.tilesY(c.h);
            var ty: u32 = 0;
            while (ty < nty) : (ty += 1) {
                var tx: u32 = 0;
                while (tx < ntx) : (tx += 1) {
                    const px0 = tx * oracle.MOSAIC_TILE;
                    const py0 = ty * oracle.MOSAIC_TILE;
                    if (px0 >= c.w or py0 >= c.h) continue;
                    const rows = Oracle.tileRows(c, tx, ty);
                    ctx.o.renderTile(c, tx, ty, null);
                    W2.renderTile(c, tx, ty);
                    const ob = std.mem.sliceAsBytes(ctx.o.hitsRows(rows));
                    const gb = std.mem.sliceAsBytes(W2.hits[0..rows]);
                    if (!std.mem.eql(u8, ob[0 .. rows * 40], gb[0 .. rows * 40])) {
                        var rr: usize = 0;
                        while (rr < rows) : (rr += 1) {
                            const oh = ctx.o.hitsRows(rows)[rr];
                            const gh = W2.hits[rr];
                            if (std.mem.eql(u8, std.mem.asBytes(&oh), std.mem.asBytes(&gh))) continue;
                            std.debug.print("GATE FAIL: wave2 scene={s} tile=({d},{d}) row={d}\n  oracle: t={d} id={d} n=({d},{d},{d})\n  gen   : t={d} id={d} n=({d},{d},{d})\n", .{
                                sc.name, tx, ty, rr,
                                oh.t, oh.id, oh.nx, oh.ny, oh.nz,
                                gh.t, gh.id, gh.nx, gh.ny, gh.nz,
                            });
                            return error.TestFailed;
                        }
                    }
                }
            }
            // RG2 for the wave-2 kinds: the truth battery over the sampled
            // pixel rays (traceWorld truth — the generic closed forms)
            const stride: u32 = if (c.w <= 128) 2 else 6;
            const du = 2.0 * c.ut / @as(f32, @floatFromInt(c.w));
            const dv = 2.0 * c.vt / @as(f32, @floatFromInt(c.h));
            var py: u32 = 0;
            while (py < c.h) : (py += stride) {
                var px: u32 = 0;
                while (px < c.w) : (px += stride) {
                    const u = -c.ut + du * (@as(f32, @floatFromInt(px)) + 0.5);
                    const v = c.vt - dv * (@as(f32, @floatFromInt(py)) + 0.5);
                    var id: usize = 0;
                    while (id < sc.scene.n) : (id += 1) {
                        const kind = @intFromEnum(ctx.o.cold[id].kind);
                        if (kind == 7) continue; // glow: the wave-1 battery's law
                        const to = oracle.traceWorld(&ctx.o.table(), ctx.o.prep[0..sc.scene.n], @intCast(id), u, v, 1.0);
                        if (to == null) continue;
                        const tx = px / oracle.MOSAIC_TILE;
                        const ty2 = py / oracle.MOSAIC_TILE;
                        if (!rangeCovers(oracle, ctx.o.ranges[id], tx, ty2)) {
                            std.debug.print("GATE FAIL(w2): oracle range misses a true hit (scene={s} row={d} kind={d})\n", .{ sc.name, id, kind });
                            return error.TestFailed;
                        }
                        const rg = W2.ranges[id];
                        const rg_ok = if (rg) |r| r.tx0 <= tx and tx <= r.tx1 and r.ty0 <= ty2 and ty2 <= r.ty1 else false;
                        if (!rg_ok) {
                            std.debug.print("GATE FAIL(w2): generated range misses a true hit (scene={s} row={d} kind={d}) — under-covering is CORRUPTION\n", .{ sc.name, id, kind });
                            return error.TestFailed;
                        }
                    }
                }
            }
        }
    }
    std.debug.print("RG1-wave2: capsule/box/mixed byte-identity PASS (3 scenes x 3 cameras incl. OFF-ORIGIN: hot/cold/prep/order/FULL FRAMES) + RG2 coverage\n", .{});
}

// RG5-wave2: the loud contracts of the wave-2 vocabulary. THE DIVERGENCE
// BY DESIGN: an ELLIPSOID row (a != b != c) is a legal GENERIC kind (the
// oracle accepts it), but under the manifest's SPHERE archetype it is a
// named BadSpec (a == b == c; the manifest IS the contract). The capsule's
// own a != b law is the ORACLE's too (an elliptical capsule is a quartic
// stadium, no closed form — BOTH modules reject it: the wave-2 arm mirrors
// generic validation exactly, no extra strictness, no silent acceptance).
test "RG5-wave2: sphere archetype a != b != c -> BadSpec (oracle accepts); capsule a != b -> BadSpec in BOTH" {
    var buf: [SPEC_STRIDE]u8 align(4) = undefined;
    // (1) the archetype divergence: kind 0 (ellipsoid), a != b != c
    writeSpec(buf[0..SPEC_STRIDE], 0, 0, 0, 10, .{ 0, 0, 0, 1 }, 0.5, 0.7, 1, -1, 1, 0xFFFFFFFF);
    const g_specs = std.mem.bytesAsSlice(genw.PrimSpec, buf[0..SPEC_STRIDE]);
    var h: [1]genw.HotRow = undefined;
    var cld: [1]genw.ColdRow = undefined;
    const got = if (genw.buildTable(g_specs, h[0..], cld[0..])) false else |e| e == error.BadSpec;
    if (!got) {
        std.debug.print("GATE FAIL: the a != b != c row was not a BadSpec under the sphere archetype\n", .{});
        return error.TestFailed;
    }
    const o_specs = std.mem.bytesAsSlice(oracle.PrimSpec, buf[0..SPEC_STRIDE]);
    var oh: [1]oracle.HotRow = undefined;
    var oc: [1]oracle.ColdRow = undefined;
    try oracle.buildTable(o_specs, oh[0..], oc[0..]); // must ACCEPT (the generic ellipsoid)
    // (2) the shared law: capsule a != b -> BadSpec in BOTH modules
    writeSpec(buf[0..SPEC_STRIDE], 8, 0, 0, 10, .{ 0, 0, 0, 1 }, 0.5, 0.7, 1, -1, 1, 0xFFFFFFFF); // a != b
    const g_caps = std.mem.bytesAsSlice(genw.PrimSpec, buf[0..SPEC_STRIDE]);
    const got_g = if (genw.buildTable(g_caps, h[0..], cld[0..])) false else |e| e == error.BadSpec;
    if (!got_g) {
        std.debug.print("GATE FAIL: the elliptical capsule was not a BadSpec in the generated module\n", .{});
        return error.TestFailed;
    }
    const o_caps = std.mem.bytesAsSlice(oracle.PrimSpec, buf[0..SPEC_STRIDE]);
    const got_o = if (oracle.buildTable(o_caps, oh[0..], oc[0..])) false else |e| e == error.BadSpec;
    if (!got_o) {
        std.debug.print("GATE FAIL: the oracle ACCEPTED an elliptical capsule (the quartic stadium has no closed form — the generic rejects it loudly)\n", .{});
        return error.TestFailed;
    }
    std.debug.print("RG5-wave2: sphere archetype a != b != c -> BadSpec (oracle accepts the generic row); capsule a != b -> BadSpec in BOTH PASS\n", .{});
}

// RG7-wave2: determinism on the mixed module
test "RG7-wave2: same inputs -> same bytes, run twice (wave-2 module)" {
    const specs = mixedScene().genSpecs(genw);
    const W2T = struct {
        hot: [MAX_PRIMS]genw.HotRow = undefined,
        cold: [MAX_PRIMS]genw.ColdRow = undefined,
        prep: [MAX_PRIMS]genw.Prep = undefined,
        order: [MAX_PRIMS]u16 = undefined,
        ranges: [MAX_PRIMS]?genw.TileRange = undefined,
        hits: [1024]genw.Hit = undefined,
        scratch: [MAX_PRIMS]u16 = undefined,
        n: usize = 0,

        fn build(self: *@This(), sp: []const genw.PrimSpec) !void {
            self.n = sp.len;
            try genw.buildTable(sp, self.hot[0..sp.len], self.cold[0..sp.len]);
        }
        fn frame(self: *@This(), c: CamT, cam_pos: [3]f32) void {
            const mc = genw.Camera{ .w = c.w, .h = c.h, .ut = c.ut, .vt = c.vt };
            const tab = genw.PrimTable{ .hot = self.hot[0..self.n], .cold = self.cold[0..self.n] };
            genw.prepFrame(&tab, cam_pos, self.prep[0..self.n]);
            genw.planFrameInto(&tab, self.prep[0..self.n], &mc, cam_pos, self.order[0..self.n], self.ranges[0..self.n]);
        }
        fn renderTile(self: *@This(), c: CamT, tx: u32, ty: u32) void {
            const mc = genw.Camera{ .w = c.w, .h = c.h, .ut = c.ut, .vt = c.vt };
            const tab = genw.PrimTable{ .hot = self.hot[0..self.n], .cold = self.cold[0..self.n] };
            const px0 = tx * genw.MOSAIC_TILE;
            const py0 = ty * genw.MOSAIC_TILE;
            const rows_w: i64 = @min(@as(i64, genw.MOSAIC_TILE), @as(i64, c.w) - @as(i64, px0));
            const rows_h: i64 = @min(@as(i64, genw.MOSAIC_TILE), @as(i64, c.h) - @as(i64, py0));
            const rows_us: usize = @intCast(rows_w * rows_h);
            const rows = rows_us;
            var k: usize = 0;
            for (self.order[0..self.n]) |id| {
                const r = self.ranges[id] orelse continue;
                if (tx >= r.tx0 and tx <= r.tx1 and ty >= r.ty0 and ty <= r.ty1) {
                    self.scratch[k] = id;
                    k += 1;
                }
            }
            genw.renderTilePackedVec(&tab, self.prep[0..self.n], &mc, tx, ty, self.scratch[0..k], self.hits[0..rows], null);
        }
    };
    var W2: W2T = .{};

    try W2.build(specs);
    const c = CAMS[0];
    W2.frame(c, .{ 0, 0, 0 });
    var ty: u32 = 0;
    const nty = genw.tilesY(c.h);
    while (ty < nty) : (ty += 1) {
        var tx: u32 = 0;
        const ntx = genw.tilesX(c.w);
        while (tx < ntx) : (tx += 1) {
            const rows_w: i64 = @min(@as(i64, genw.MOSAIC_TILE), @as(i64, c.w) - @as(i64, tx) * genw.MOSAIC_TILE);
            const rows_h: i64 = @min(@as(i64, genw.MOSAIC_TILE), @as(i64, c.h) - @as(i64, ty) * genw.MOSAIC_TILE);
            const rows: usize = @intCast(rows_w * rows_h);
            W2.renderTile(c, tx, ty);
            var copy: [1024]genw.Hit = undefined;
            @memcpy(copy[0..rows], W2.hits[0..rows]);
            W2.renderTile(c, tx, ty);
            try expectBytesEqual(
                std.mem.sliceAsBytes(copy[0..rows])[0 .. rows * 40],
                std.mem.sliceAsBytes(W2.hits[0..rows])[0 .. rows * 40],
                "wave2 determinism re-render",
            );
        }
    }
    std.debug.print("RG7-wave2: determinism PASS\n", .{});
}


// ---------------------------------------------------------------------------

test "RG7: same inputs -> same bytes, run twice" {
    var cases: [7]SceneCase = undefined;
    const scenes = allScenes(&cases);
    const c = CAMS[0];
    for (scenes) |*sc| {
        try buildAll(&sc.scene);
        ctx.g.frame(c, .{ 0, 0, 0 });
        const ntx = gen.tilesX(c.w);
        const nty = gen.tilesY(c.h);
        var ty: u32 = 0;
        while (ty < nty) : (ty += 1) {
            var tx: u32 = 0;
            while (tx < ntx) : (tx += 1) {
                const rows = Gen.tileRows(c, tx, ty);
                ctx.g.renderTile(c, tx, ty, null);
                var copy: [1024]gen.Hit = undefined;
                @memcpy(copy[0..rows], ctx.g.hitsRows(rows));
                ctx.g.renderTile(c, tx, ty, null);
                try expectBytesEqual(
                    std.mem.sliceAsBytes(copy[0..rows])[0 .. rows * 40],
                    std.mem.sliceAsBytes(ctx.g.hitsRows(rows))[0 .. rows * 40],
                    "determinism re-render",
                );
            }
        }
    }
    std.debug.print("RG7: determinism PASS (re-rendered tiles byte-identical)\n", .{});
}
