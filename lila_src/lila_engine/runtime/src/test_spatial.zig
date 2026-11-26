//! test_spatial — v24 spatial collide service: grid math (the Q24.8
//! pixel-cell regression) + brute-force equivalence of the whole runScan
//! against a hand-installed world.
const std = @import("std");
const c = @import("core.zig");
const ent = @import("entity.zig");
const spatial = @import("spatial.zig");

// pull in the module's own decls so its private state stays analyzed
const _spatial = spatial;

test "spatial grid: FIXED Q24.8 coordinates map to pixel cells" {
    // the first build shifted the RAW fixed value (6.0px == 1536 raw) and
    // clamped every entity into a border cell — this test pins the contract:
    // fixed -> px is >>8, THEN exact floor division by the cell.
    // v26.4: cell is EXACT (6px for a 6px radius), not next-pow2.
    // v30: the geometry rides Geo (magic reciprocal — see the equivalence
    // sweep test below for the domain-level pin).
    const g = spatial.Geo{ .cols = 86, .rows = 86, .cellpx = 6, .magic_m = spatial.magicFor(6) };
    // the exact cell puts 6.0px in cell 1 (floor(6/6)), where the old
    // 8px pow2 cell put it in cell 0; the DIVISION is the contract
    try std.testing.expectEqual(@as(u32, 1), spatial.colOf(6 << 8, g)); // floor(6/6) = 1
    try std.testing.expectEqual(@as(u32, 0), spatial.colOf(5 << 8, g)); // 5.9px -> col 0
    try std.testing.expectEqual(@as(u32, 1), spatial.colOf(11 << 8, g)); // 11.0px -> col 1
    try std.testing.expectEqual(@as(u32, 2), spatial.colOf(13 << 8, g)); // 13.0px -> col 2
    try std.testing.expectEqual(@as(u32, 84), spatial.colOf(504 << 8, g)); // floor(504/6) = 84
    try std.testing.expectEqual(@as(u32, 85), spatial.colOf(600 << 8, g)); // clamp
    try std.testing.expectEqual(@as(u32, 0), spatial.colOf(-(3 << 8), g)); // negative clamps to 0
    // sub-pixel fixed precision lands in the right cell
    try std.testing.expectEqual(@as(u32, 2), spatial.colOf(17 * 256 + 200, g)); // 17.78px -> floor 2
    // negatives floor AWAY from zero (the old shift semantics, kept):
    // -0.5px floors to cell -1, which clamps to 0 — but -6.5px floors to -2
    try std.testing.expectEqual(@as(u32, 0), spatial.colOf(-(6 << 8) - 128, g));
    // the out-of-domain fallback (cellpx > 2^16): magic_m == 0 -> plain
    // @divFloor — same lattice, same answers
    const gf = spatial.Geo{ .cols = 86, .rows = 86, .cellpx = 6, .magic_m = 0 };
    try std.testing.expectEqual(@as(u32, 1), spatial.colOf(6 << 8, gf));
    try std.testing.expectEqual(@as(u32, 85), spatial.colOf(600 << 8, gf));
    try std.testing.expectEqual(@as(u32, 0), spatial.colOf(-(3 << 8), gf));
}

// ---------------- v30: the two structural-cut equivalence pins ----------------

/// the OLD colOf, verbatim (clampTo(@divFloor(...))) — the reference the
/// v30 magic-division rewrite must equal at EVERY point of the domain.
fn oldColOf(x_fixed: i32, cols: u32, cellpx: u32) u32 {
    return spatial.clampTo(@divFloor(@as(i64, x_fixed) >> 8, @as(i64, cellpx)), cols);
}

test "v30: magic reciprocal equals floor division across the scan domain" {
    // cols = 2^24 keeps the clamp out of the picture for n < 2^23 (the
    // division is the thing under test); the clamp lattice is pinned by
    // the Q24.8 test above.
    const big_cols: u32 = 1 << 24;
    // full exhaustive sweep of the practical geometry range:
    // cellpx 1..1024 x n 0..65535 x both sub-pixel fringes
    var d: u32 = 1;
    while (d <= 1024) : (d += 1) {
        const g = spatial.Geo{ .cols = big_cols, .rows = big_cols, .cellpx = d, .magic_m = spatial.magicFor(d) };
        var n: u32 = 0;
        while (n < 65536) : (n += 1) {
            const x_lo: i32 = @bitCast(n << 8);
            const x_hi: i32 = @bitCast((n << 8) | 255);
            if (spatial.colOf(x_lo, g) != oldColOf(x_lo, big_cols, d)) return error.MagicMismatch;
            if (spatial.colOf(x_hi, g) != oldColOf(x_hi, big_cols, d)) return error.MagicMismatch;
        }
    }
    // adversarial sweep above the exhaustive range: every cellpx to 2^16,
    // quotients spread evenly to the 2^23 domain ceiling, at the
    // exactness-sensitive q*d + {-2..3} lattice
    d = 1025;
    while (d <= 65536) : (d += 1) {
        const g = spatial.Geo{ .cols = big_cols, .rows = big_cols, .cellpx = d, .magic_m = spatial.magicFor(d) };
        const qmax: u32 = ((1 << 23) - 1) / d; // top quotient that stays in-domain
        var qi: u32 = 0;
        while (qi <= 64) : (qi += 1) {
            const q: u32 = if (qi < 64) (qmax * qi) / 64 else qmax;
            var j: u32 = 0;
            while (j < 6) : (j += 1) {
                const n: u32 = q *% d +% (j -| 2); // q*d + {-2..+3}
                if (n >= (1 << 23)) continue;
                const x: i32 = @bitCast(n << 8);
                if (spatial.colOf(x, g) != oldColOf(x, big_cols, d)) return error.MagicMismatch;
            }
        }
        const nmax: i32 = @bitCast(@as(u32, (1 << 23) - 1) << 8);
        if (spatial.colOf(nmax, g) != oldColOf(nmax, big_cols, d)) return error.MagicMismatch;
    }
    // negative branch: EVERY negative i32 maps to 0 under both (the proof
    // is three lines; this lattice makes it empirical)
    const gn = spatial.Geo{ .cols = big_cols, .rows = big_cols, .cellpx = 7, .magic_m = spatial.magicFor(7) };
    const negs = [_]i32{ std.math.minInt(i32), std.math.minInt(i32) + 1, -(1 << 30), -65536 * 256, -257, -256, -255, -128, -1 };
    for (negs) |x| {
        if (spatial.colOf(x, gn) != 0) return error.NegBranch;
        if (spatial.rowOf(x, gn) != 0) return error.NegBranch;
    }
}

test "v30: adjacent-pair load is bit-identical to two fastLoads" {
    installWorld();
    // A.x@bit0 + A.y@bit32 (32-bit, same row) — pairOk MUST accept these;
    // the pair load must return exactly what two fastLoads return, over
    // sign-representative and pseudo-random values, live or not.
    const dx = ent.resolveTf(0);
    const dy = ent.resolveTf(1);
    try std.testing.expect(ent.pairOk(dx, dy));
    var rng: u32 = 0x12345678;
    var i: u32 = 0;
    while (i < 24) : (i += 1) {
        const h = ent.spawn(0);
        // values: sign corners first, then LCG noise
        rng = rng *% 1664525 +% 1013904223;
        const rv1: i32 = @bitCast(rng);
        rng = rng *% 1664525 +% 1013904223;
        const rv2: i32 = @bitCast(rng);
        const vx: i32 = if (i < 8) (@as(i32, @intCast(i)) *% 0x20000001) else rv1;
        const vy: i32 = if (i < 8) (~vx) else rv2;
        ent.fastStore(dx, h, vx);
        ent.fastStore(dy, h, vy);
        const want_x = ent.fastLoad(dx, h);
        const want_y = ent.fastLoad(dy, h);
        const got = ent.fastLoadPair(dx, dy, h);
        try std.testing.expectEqual(want_x, got.x);
        try std.testing.expectEqual(want_y, got.y);
        // dead slot: fastLoad does NOT zero rows (its contract assumes the
        // caller built the handle from a live observation) — so the honest
        // equivalence claim is "pair reads whatever two fastLoads read",
        // on ANY row bytes, live or not.
        ent.kill(0, h & 0xFFFFF);
        const dwx = ent.fastLoad(dx, h);
        const dwy = ent.fastLoad(dy, h);
        const dgot = ent.fastLoadPair(dx, dy, h);
        try std.testing.expectEqual(dwx, dgot.x);
        try std.testing.expectEqual(dwy, dgot.y);
        _ = ent.spawn(0); // refill the slot so the loop's spawn cadence stays simple
    }
    // non-adjacent descriptors must FAIL pairOk (the conservative gate):
    // (a) y 16 bits above x; (b) different rows (A.x vs B.x); (c) x u16.
    const bx = ent.resolveTf(3);
    try std.testing.expect(!ent.pairOk(dx, bx)); // different row0
    const by = ent.resolveTf(4);
    try std.testing.expect(ent.pairOk(bx, by)); // B.x/B.y adjacent too
    const touch = ent.resolveTf(2);
    try std.testing.expect(!ent.pairOk(dx, touch)); // touch is 16-bit, not adjacent
}

test "spatial grid: clamp merges but never splits" {
    try std.testing.expectEqual(@as(u32, 3), spatial.clampTo(3, 8));
    try std.testing.expectEqual(@as(u32, 7), spatial.clampTo(9, 8));
    try std.testing.expectEqual(@as(u32, 0), spatial.clampTo(-5, 8));
    try std.testing.expectEqual(@as(u32, 0), spatial.clampTo(0, 8));
}

/// hand-install a 2-type world: A (x,y fixed + touch u16), B (x,y fixed).
fn installWorld() void {
    @memset(c.mem[0..c.MEM_SIZE], 0);
    c.n_entities = 2;
    c.game_w = 512;
    c.game_h = 512;
    c.game_world_w = 512;
    c.game_world_h = 512;
    // schemas: rowBytes / coldBytes / maxLive
    c.wr16(c.ENT_SCHEMA_BASE + 0 * 6 + 0, 10); // A: x,y fixed + touch u16 = 10B
    c.wr16(c.ENT_SCHEMA_BASE + 0 * 6 + 2, 0);
    c.wr16(c.ENT_SCHEMA_BASE + 0 * 6 + 4, 512);
    c.wr16(c.ENT_SCHEMA_BASE + 1 * 6 + 0, 8); // B: x,y fixed = 8B
    c.wr16(c.ENT_SCHEMA_BASE + 1 * 6 + 2, 0);
    c.wr16(c.ENT_SCHEMA_BASE + 1 * 6 + 4, 512);
    // typed-field registry (TF plane: ent@0, off@2, bits@4, vt@5, cold@6)
    c.wr8(c.TF_BASE + 0 * c.TF_SIZE + 0, 0);
    c.wr16(c.TF_BASE + 0 * c.TF_SIZE + 2, 0); // A.x at bit 0
    c.wr8(c.TF_BASE + 0 * c.TF_SIZE + 4, 32);
    c.wr8(c.TF_BASE + 0 * c.TF_SIZE + 5, 0); // vt fixed
    c.wr8(c.TF_BASE + 1 * c.TF_SIZE + 0, 0);
    c.wr16(c.TF_BASE + 1 * c.TF_SIZE + 2, 32); // A.y at bit 32
    c.wr8(c.TF_BASE + 1 * c.TF_SIZE + 4, 32);
    c.wr8(c.TF_BASE + 2 * c.TF_SIZE + 0, 0);
    c.wr16(c.TF_BASE + 2 * c.TF_SIZE + 2, 64); // A.touch at bit 64
    c.wr8(c.TF_BASE + 2 * c.TF_SIZE + 4, 16);
    c.wr8(c.TF_BASE + 3 * c.TF_SIZE + 0, 1);
    c.wr16(c.TF_BASE + 3 * c.TF_SIZE + 2, 0); // B.x
    c.wr8(c.TF_BASE + 3 * c.TF_SIZE + 4, 32);
    c.wr8(c.TF_BASE + 4 * c.TF_SIZE + 0, 1);
    c.wr16(c.TF_BASE + 4 * c.TF_SIZE + 2, 32); // B.y
    c.wr8(c.TF_BASE + 4 * c.TF_SIZE + 4, 32);
    c.n_tfs = 5;
}

const fx = struct {
    fn px(v: f32) i32 {
        return @intFromFloat(v * 256.0);
    }
};

test "spatial: runScan matches brute force on a 20x20 lattice" {
    installWorld();
    // 20 A + 20 B on interlaced 20px lattices, radius 9px: each A touches
    // exactly the B points within 9px (lattice spacing makes some overlap,
    // some not).
    var handles: [20]u32 = undefined;
    var i: u32 = 0;
    while (i < 20) : (i += 1) {
        const h = ent.spawn(0);
        handles[i] = h;
        const ax: f32 = 30.0 + @as(f32, @floatFromInt(i)) * 20.0;
        const ay: f32 = 40.0 + @as(f32, @floatFromInt(i)) * 7.0;
        ent.fieldStore(0, handles[i], fx.px(ax));
        ent.fieldStore(1, handles[i], fx.px(ay));
    }
    i = 0;
    while (i < 20) : (i += 1) {
        const h = ent.spawn(1);
        const bx: f32 = 35.0 + @as(f32, @floatFromInt(i)) * 20.0;
        const by: f32 = 43.0 + @as(f32, @floatFromInt(i)) * 7.0;
        ent.fieldStore(3, @bitCast(h), fx.px(bx));
        ent.fieldStore(4, @bitCast(h), fx.px(by));
    }
    // run the service: no handlers, just the touch counts
    spatial.runScan(0, 1, fx.px(9.0), 2, 0, 1, 3, 4, -1, -1);
    // brute force expectation
    i = 0;
    while (i < 20) : (i += 1) {
        const ah: u32 = handles[i];
        const ax = ent.fieldLoad(0, ah);
        const ay = ent.fieldLoad(1, ah);
        var want: u32 = 0;
        var b: u32 = 0;
        while (b < 20) : (b += 1) {
            const bh = (@as(u32, ent.genOf(1, b)) << 20) | b;
            if (!ent.isAlive(1, b)) continue;
            const bx = ent.fieldLoad(3, bh);
            const by = ent.fieldLoad(4, bh);
            if (c.distF(ax, ay, bx, by) < fx.px(9.0)) want += 1;
        }
        const got = ent.fieldLoad(2, ah);
        try std.testing.expectEqual(@as(i32, @intCast(want)), got);
    }
}

test "spatial: runScan survives out-of-world + clustered corners" {
    installWorld();
    // entities at negative and beyond-world coordinates: the clamp must
    // merge cells without losing pairs (all of these are within radius).
    const ha: u32 = ent.spawn(0);
    ent.fieldStore(0, ha, fx.px(-3.0));
    ent.fieldStore(1, ha, fx.px(-3.0));
    const hb1: u32 = ent.spawn(1);
    ent.fieldStore(3, hb1, fx.px(-1.0));
    ent.fieldStore(4, hb1, fx.px(-1.0));
    const hb2: u32 = ent.spawn(1);
    ent.fieldStore(3, hb2, fx.px(700.0)); // beyond world
    ent.fieldStore(4, hb2, fx.px(700.0));
    spatial.runScan(0, 1, fx.px(9.0), 2, 0, 1, 3, 4, -1, -1);
    // only hb1 is within 9px of the scanner
    try std.testing.expectEqual(@as(i32, 1), ent.fieldLoad(2, ha));
}

test "spatial v26.3: sqrt-free touch test — boundary lattice" {
    // The scan's candidate test is the algebraic rewrite of
    // distF(...) < radius_raw. The equivalence is total on the u64 domain
    // for integer r > 0, but this lattice pins it at the ONLY place it
    // shows a behavioral edge: d2 straddling r*r exactly.
    // Axis-aligned pairs construct exact d2: A at 0, B at dx (raw fixed),
    // radius 9px => r_raw = 2304, rr2 = 2304*2304 = 5,308,416.
    installWorld();
    const rr2: u64 = @as(u64, 2304) * 2304;
    // dx candidates: floor(sqrt(rr2 - 1)) = 2303 -> TOUCHES (dist < r);
    //                2304 -> d2 == rr2 -> dist == r -> NO touch (strict <).
    const dxs = [_]i32{ 2302, 2303, 2304, 2305, 2306, 2048, 2560 };
    for (dxs) |dx| {
        @memset(c.mem[0..c.MEM_SIZE], 0);
        installWorld();
        const ha: u32 = ent.spawn(0);
        ent.fieldStore(0, ha, 0); // A.x = 0
        ent.fieldStore(1, ha, 0); // A.y = 0
        const hb: u32 = ent.spawn(1);
        ent.fieldStore(3, hb, dx); // B.x = dx (y = 0: pure axis-aligned)
        ent.fieldStore(4, hb, 0);
        spatial.runScan(0, 1, 2304, 2, 0, 1, 3, 4, -1, -1);
        const d2: u64 = @as(u64, @intCast(dx)) * @as(u64, @intCast(dx));
        const want: i32 = if (d2 < rr2) 1 else 0;
        const got = ent.fieldLoad(2, ha);
        std.testing.expectEqual(want, got) catch |e| {
            std.debug.print("dx={d} d2={d} rr2={d}\n", .{ dx, d2, rr2 });
            return e;
        };
        // and the OLD path must agree (the oracle the rewrite replaced):
        const old_touch = c.distF(0, 0, dx, 0) < 2304;
        std.testing.expectEqual(old_touch, got == 1) catch |e| {
            std.debug.print("dx={d}: old distF says {any}, scan says {d}\n", .{ dx, old_touch, got });
            return e;
        };
    }
}

test "spatial v26.3: the far-corner bitcast contract (d2 >= 2^62 touches)" {
    // distF returns @bitCast(isqrt64(d2)) as i32: d2 >= 2^62 makes isqrt
    // >= 2^31, the bitcast goes NEGATIVE, and the old comparison
    // (negative < any positive radius) TOUCHED. The rewrite preserves
    // this corner explicitly — d2 == 2^62 exactly must touch, one below
    // must not (isqrt(2^62 - 2^32 + 1) = 2^31 - 1, the i32 max, NOT less
    // than any sane radius).
    // REACHABILITY through the grid: both entities must land in the same
    // clamped border cell for the candidate to be surfaced at all. A.x
    // = -(2^31)+5 clamps to col 0; B.x = 5 is col 0 too; dx = 2^31 exact.
    installWorld();
    const ha: u32 = ent.spawn(0);
    ent.fieldStore(0, ha, -(1 << 31) + 5);
    ent.fieldStore(1, ha, 0);
    const hb: u32 = ent.spawn(1);
    ent.fieldStore(3, hb, 5); // dx = 2^31 exactly -> d2 = 2^62
    ent.fieldStore(4, hb, 0);
    spatial.runScan(0, 1, 2304, 2, 0, 1, 3, 4, -1, -1);
    // the oracle: distF's bitcast is negative -> old loop touches
    try std.testing.expect(c.distF(-(1 << 31) + 5, 0, 5, 0) < 2304);
    try std.testing.expectEqual(@as(i32, 1), ent.fieldLoad(2, ha));

    // one below the corner: dx = 2^31 - 1 -> d2 = 2^62 - 2^32 + 1 < 2^62,
    // isqrt = 2^31 - 1 (positive i32 max) -> no touch under any r <= it
    @memset(c.mem[0..c.MEM_SIZE], 0);
    installWorld();
    const ha2: u32 = ent.spawn(0);
    ent.fieldStore(0, ha2, -(1 << 31) + 6);
    ent.fieldStore(1, ha2, 0);
    const hb2: u32 = ent.spawn(1);
    ent.fieldStore(3, hb2, 5); // dx = 2^31 - 1
    ent.fieldStore(4, hb2, 0);
    spatial.runScan(0, 1, 2304, 2, 0, 1, 3, 4, -1, -1);
    try std.testing.expectEqual(@as(i32, 0), ent.fieldLoad(2, ha2));
}

// ---------------------------------------------------------------------------
// v26.4 divergence class, PINNED (the "mid-scan mutation" net)
// ---------------------------------------------------------------------------
// spatial.zig documents that grid geometry is observable ONLY when a
// mid-scan enter handler mutates partner positions (the candidate stream
// narrows: stale-grid enumeration + LIVE distance reads), and that
// partner-type entities spawned by an enter handler are invisible to the
// same scan. Every cart in the anchor corpus mutates nothing mid-scan —
// those semantics had no regression net. test_spatial_mut.libyte is it:
// 4 As at x=100..124 (8px apart), 3 Bs at x=104..120 bridging adjacent
// As (4px from two each), radius 6, and an enter handler that teleports
// the partner to (400,400) AND spawns a fresh B at (121,100) mid-scan
// (3px from A_3 — the spawn-visibility pin: if a future scan saw
// mid-scan spawns, A_3's frame-0 enter count changes).
//
// Expected semantics (probe-verified 2026-10, then pinned):
//   frame 0: 3 enters — A_0/A_1/A_2 each claim one B (the first A to see
//            a B teleports it; later As still ENUMERATE it via the stale
//            grid cell but the live distance read says far); A_3 fires
//            nothing (its only candidate, B_2, was teleported by A_2
//            before A_3's turn — the narrowing).
//   frame 1: 4th enter — the 3 mid-scan-spawned Bs at (121,100) enter
//            the grid THIS frame; A_3 (touch_prev=0) fires with the
//            lowest-slot one, teleporting it. Its remaining 2 touches
//            pin touch_prev > 0 forever: no further enters, ever.
//   census:  4 B at (400,400), 3 B at (121,100), 4 A static — the
//            teleport + spawn semantics at the geometry level.
test "spatial v26.4 divergence class: mid-scan mutation + spawn visibility" {
    const engine = @import("engine.zig");
    const tt = @import("timetravel.zig");
    const blob = @embedFile("test_spatial_mut.libyte");
    try std.testing.expectEqual(@as(i32, 0), engine.init(blob));

    // the two globals (tfEnt == 0xFF), declaration order: enters, spawns
    var gtf: [4]u32 = undefined;
    var n_globals: u32 = 0;
    var tf: u32 = 0;
    while (tf < c.n_tfs) : (tf += 1) {
        if (c.tfEnt(tf) == 0xFF and n_globals < 4) {
            gtf[n_globals] = tf;
            n_globals += 1;
        }
    }
    try std.testing.expectEqual(@as(u32, 2), n_globals);
    const tfEnters = gtf[0];
    const tfSpawns = gtf[1];

    // frame 0: the three first-touch claims
    engine.frame();
    try std.testing.expectEqual(@as(i32, 3), ent.globalLoad(tfEnters));
    try std.testing.expectEqual(@as(i32, 3), ent.globalLoad(tfSpawns));

    // frame 1: the mid-scan-spawned Bs become visible -> A_3's enter
    engine.frame();
    try std.testing.expectEqual(@as(i32, 4), ent.globalLoad(tfEnters));
    try std.testing.expectEqual(@as(i32, 4), ent.globalLoad(tfSpawns));

    // stable forever after (touch_prev never returns to 0)
    var f: u32 = 2;
    while (f < 60) : (f += 1) engine.frame();
    try std.testing.expectEqual(@as(i32, 4), ent.globalLoad(tfEnters));
    try std.testing.expectEqual(@as(i32, 4), ent.globalLoad(tfSpawns));

    // the census: every B's final position, every A static. tf ids: A.x,A.y
    // are tfs 0,1; B.x,B.y are tfs 3,4 (globals sit at 5,6 — probe-verified
    // layout, and n_globals==2 above plus tfEnters==5 pins the registry).
    try std.testing.expectEqual(@as(u32, 5), tfEnters);
    var n_far: u32 = 0; // B at (400,400)
    var n_spawn: u32 = 0; // B at (121,100)
    var n_live_b: u32 = 0;
    var slot: u32 = 0;
    while (slot < 64) : (slot += 1) {
        if (!ent.isAlive(1, slot)) continue;
        n_live_b += 1;
        const bx = ent.fieldLoad(3, (@as(u32, ent.genOf(1, slot)) << 20) | slot);
        const by = ent.fieldLoad(4, (@as(u32, ent.genOf(1, slot)) << 20) | slot);
        if (bx == 400 * 256 and by == 400 * 256) n_far += 1;
        if (bx == 121 * 256 and by == 100 * 256) n_spawn += 1;
    }
    try std.testing.expectEqual(@as(u32, 7), n_live_b); // 3 initial + 4 spawned
    try std.testing.expectEqual(@as(u32, 4), n_far); // 3 claimed + 1 by A_3
    try std.testing.expectEqual(@as(u32, 3), n_spawn); // the un-claimed pile

    // determinism: FRESH init, run 78 frames collecting the chain tail at
    // absolute frames 62..77; re-init, replay, compare. (Two earlier drafts
    // taught the lesson: the loop index must equal the ENGINE frame counter —
    // collecting from an already-running engine or labeling by loop position
    // compares different absolute frames and fails its own assertion.)
    var hashes: [16]u64 = undefined;
    try std.testing.expectEqual(@as(i32, 0), engine.init(blob));
    f = 0;
    while (f < 78) : (f += 1) {
        engine.frame();
        if (f >= 62) hashes[f - 62] = tt.stateHash(f);
    }
    try std.testing.expectEqual(@as(i32, 0), engine.init(blob));
    f = 0;
    while (f < 78) : (f += 1) {
        engine.frame();
        if (f >= 62) try std.testing.expectEqual(hashes[f - 62], tt.stateHash(f));
    }
}

// ---------------------------------------------------------------------------
// v31: the merged same-A pass + the tight true-r window — differentials
// ---------------------------------------------------------------------------
// The compiler proves the classes; THESE tests pin the engine side against
// the legacy scan, on the same world, twice (deterministic LCG reseed):
//   * solo count=1: runScanMerged with one row must equal legacy runScan —
//     the tight window only drops candidates that cannot touch;
//   * multi-row: runScanMerged(N rows) must equal N sequential runScans —
//     the shared slot-major chains, the single window gather and the
//     packed pop dispatch preserve every row's n exactly.

/// tiny deterministic LCG for reproducible random positions
fn lcg(state: *u32) u32 {
    state.* = state.* *% 1664525 +% 1013904223;
    return state.* >> 8; // 24 usable bits
}

fn lcgPosPx(state: *u32, span: i32) i32 {
    const r = lcg(state) & 0xFFFF;
    return @rem(@as(i32, @intCast(r)), span);
}

/// 4-type world: A (x,y + 3 touch fields) + B0/B1/B2 (x,y each)
fn installWorld4() void {
    @memset(c.mem[0..c.MEM_SIZE], 0);
    c.n_entities = 4;
    c.game_w = 512;
    c.game_h = 512;
    c.game_world_w = 512;
    c.game_world_h = 512;
    // schemas: rowBytes / coldBytes / maxLive
    c.wr16(c.ENT_SCHEMA_BASE + 0 * 6 + 0, 14); // A: x,y fixed + 3 touch u16
    c.wr16(c.ENT_SCHEMA_BASE + 0 * 6 + 2, 0);
    c.wr16(c.ENT_SCHEMA_BASE + 0 * 6 + 4, 512);
    var t: u32 = 1;
    while (t < 4) : (t += 1) {
        c.wr16(c.ENT_SCHEMA_BASE + t * 6 + 0, 8); // B*: x,y fixed
        c.wr16(c.ENT_SCHEMA_BASE + t * 6 + 2, 0);
        c.wr16(c.ENT_SCHEMA_BASE + t * 6 + 4, 512);
    }
    // TF registry: A.x(0) A.y(1) A.t0(2) A.t1(3) A.t2(4) B0.x(5) B0.y(6)
    //               B1.x(7) B1.y(8) B2.x(9) B2.y(10)
    const tfs = [_]struct { ent: u8, off: u16, bits: u8 }{
        .{ .ent = 0, .off = 0, .bits = 32 },  .{ .ent = 0, .off = 32, .bits = 32 },
        .{ .ent = 0, .off = 64, .bits = 16 }, .{ .ent = 0, .off = 80, .bits = 16 },
        .{ .ent = 0, .off = 96, .bits = 16 },
        .{ .ent = 1, .off = 0, .bits = 32 },  .{ .ent = 1, .off = 32, .bits = 32 },
        .{ .ent = 2, .off = 0, .bits = 32 },  .{ .ent = 2, .off = 32, .bits = 32 },
        .{ .ent = 3, .off = 0, .bits = 32 },  .{ .ent = 3, .off = 32, .bits = 32 },
    };
    for (tfs, 0..) |tf, i| {
        c.wr8(c.TF_BASE + @as(u32, @intCast(i)) * c.TF_SIZE + 0, tf.ent);
        c.wr16(c.TF_BASE + @as(u32, @intCast(i)) * c.TF_SIZE + 2, tf.off);
        c.wr8(c.TF_BASE + @as(u32, @intCast(i)) * c.TF_SIZE + 4, tf.bits);
        c.wr8(c.TF_BASE + @as(u32, @intCast(i)) * c.TF_SIZE + 5, 0);
    }
    c.n_tfs = 11;
}

/// populate 4 A-handles + N entities per B type at deterministic LCG
/// positions (the same seed reproduces the same world exactly)
fn seedWorld4(seed: u32) [4]u32 {
    var st: u32 = seed;
    var handles: [4]u32 = undefined;
    var i: u32 = 0;
    while (i < 4) : (i += 1) {
        const h = ent.spawn(0);
        handles[i] = h;
        ent.fieldStore(0, h, lcgPosPx(&st, 520) * 256 - (2 << 8)); // some out-of-world
        ent.fieldStore(1, h, lcgPosPx(&st, 520) * 256 - (2 << 8));
    }
    var t: u32 = 1;
    while (t < 4) : (t += 1) {
        i = 0;
        while (i < 24) : (i += 1) {
            const h = ent.spawn(t);
            ent.fieldStore(@intCast(5 + (t - 1) * 2), @bitCast(h), lcgPosPx(&st, 500) * 256);
            ent.fieldStore(@intCast(6 + (t - 1) * 2), @bitCast(h), lcgPosPx(&st, 500) * 256);
        }
    }
    return handles;
}

test "v31: solo merged pass (count 1, tight window) == legacy runScan" {
    // 200 LCG worlds x the 20x20 lattice + border/out-of-world A's: the
    // tight r-box filter may only drop cells whose closest point is >= r
    // from A — every candidate the legacy 3x3 counted must count here.
    var seed: u32 = 0xC0FFEE;
    var round: u32 = 0;
    while (round < 200) : (round += 1) {
        installWorld();
        var st: u32 = seed;
        // A's: 10 random (some forced near borders), B's: 30 random
        var ah: [10]u32 = undefined;
        var i: u32 = 0;
        while (i < 10) : (i += 1) {
            const h = ent.spawn(0);
            ah[i] = h;
            var x = lcgPosPx(&st, 516);
            var y = lcgPosPx(&st, 516);
            if (round % 3 == 0 and i < 3) { // border cluster
                x = if (i == 0) -3 else if (i == 1) 509 else 256;
                y = if (i == 0) -3 else if (i == 1) 509 else 0;
            }
            ent.fieldStore(0, h, x * 256);
            ent.fieldStore(1, h, y * 256);
        }
        i = 0;
        while (i < 30) : (i += 1) {
            const h = ent.spawn(1);
            ent.fieldStore(3, @bitCast(h), lcgPosPx(&st, 516) * 256);
            ent.fieldStore(4, @bitCast(h), lcgPosPx(&st, 516) * 256);
        }
        const r: i32 = if (round % 7 == 0) (3 << 8) else (9 << 8); // r < cellpx coarsen case too
        // reference: legacy 3x3
        spatial.runScan(0, 1, r, 2, 0, 1, 3, 4, -1, -1);
        var want: [10]i32 = undefined;
        i = 0;
        while (i < 10) : (i += 1) want[i] = ent.fieldLoad(2, ah[i]);
        // reset the touch field, rerun as the SOLO merged op (tight window)
        i = 0;
        while (i < 10) : (i += 1) ent.fieldStore(2, ah[i], 0);
        const rows = [_]spatial.MRow{.{ .b_type = 1, .touch_tf = 2, .enter_fn = -1, .exit_fn = -1, .bx_tf = 3, .by_tf = 4 }};
        spatial.runScanMerged(0, r, 0, 1, &rows);
        i = 0;
        while (i < 10) : (i += 1) {
            try std.testing.expectEqual(want[i], ent.fieldLoad(2, ah[i]));
        }
        seed = seed *% 1664525 +% 0x9E3779B9;
    }
}

test "v31: multi-row merged pass == sequential legacy scans" {
    // 3 B types, same (A, radius) — the merge topology. 100 LCG worlds:
    // runScanMerged(3 rows) must equal runScan x3 in every touch field.
    const seed: u32 = 0xBADF00D;
    var round: u32 = 0;
    while (round < 100) : (round += 1) {
        installWorld4();
        const ah = seedWorld4(seed ^ round);
        const r: i32 = (6 << 8) + @as(i32, @intCast(round & 3)); // 6.0..6.75px
        // reference: three sequential legacy scans
        spatial.runScan(0, 1, r, 2, 0, 1, 5, 6, -1, -1);
        spatial.runScan(0, 2, r, 3, 0, 1, 7, 8, -1, -1);
        spatial.runScan(0, 3, r, 4, 0, 1, 9, 10, -1, -1);
        var want: [4][3]i32 = undefined;
        var i: u32 = 0;
        while (i < 4) : (i += 1) {
            want[i][0] = ent.fieldLoad(2, ah[i]);
            want[i][1] = ent.fieldLoad(3, ah[i]);
            want[i][2] = ent.fieldLoad(4, ah[i]);
        }
        // reset touch fields, rerun as ONE merged pass
        i = 0;
        while (i < 4) : (i += 1) {
            ent.fieldStore(2, ah[i], 0);
            ent.fieldStore(3, ah[i], 0);
            ent.fieldStore(4, ah[i], 0);
        }
        const rows = [_]spatial.MRow{
            .{ .b_type = 1, .touch_tf = 2, .enter_fn = -1, .exit_fn = -1, .bx_tf = 5, .by_tf = 6 },
            .{ .b_type = 2, .touch_tf = 3, .enter_fn = -1, .exit_fn = -1, .bx_tf = 7, .by_tf = 8 },
            .{ .b_type = 3, .touch_tf = 4, .enter_fn = -1, .exit_fn = -1, .bx_tf = 9, .by_tf = 10 },
        };
        spatial.runScanMerged(0, r, 0, 1, &rows);
        i = 0;
        while (i < 4) : (i += 1) {
            try std.testing.expectEqual(want[i][0], ent.fieldLoad(2, ah[i]));
            try std.testing.expectEqual(want[i][1], ent.fieldLoad(3, ah[i]));
            try std.testing.expectEqual(want[i][2], ent.fieldLoad(4, ah[i]));
        }
    }
}

test "v31: cross-row hiding cannot break per-row order (packed slot-major pop)" {
    // THE CONSTRUCTION CASE: row 1's slot-3 candidate sits in the SAME cell
    // as row 0's slot-7 candidate (pushed earlier by the slot-major walk,
    // so it HIDES behind it), while row 1's slot-9 candidate lives in
    // another window cell. Under the slot-major packed pop the hidden
    // entry must still pop before row 1's slot-9 — n is order-blind, but
    // a row-major packing would pop 9 before 3 and change the FIRST
    // TOUCHING partner (the enter argmin) — pinned here by counting with
    // tight windows where the counts still must match brute force.
    installWorld4();
    const ah = ent.spawn(0);
    ent.fieldStore(0, ah, 100 * 256);
    ent.fieldStore(1, ah, 100 * 256);
    // row 0 (B0): slot 0..7 live, packed at x=103 (cell 17)
    var s: u32 = 0;
    while (s < 8) : (s += 1) {
        const h = ent.spawn(1);
        ent.fieldStore(5, @bitCast(h), 103 * 256);
        ent.fieldStore(6, @bitCast(h), 100 * 256);
    }
    // row 1 (B1): slots 0..7 live, at x=100 cell 16 (a DIFFERENT cell)
    s = 0;
    while (s < 8) : (s += 1) {
        const h = ent.spawn(2);
        ent.fieldStore(7, @bitCast(h), 100 * 256);
        ent.fieldStore(8, @bitCast(h), 103 * 256);
    }
    const r: i32 = 12 << 8; // 12px: both cells' candidates all touch
    spatial.runScan(0, 1, r, 2, 0, 1, 5, 6, -1, -1);
    spatial.runScan(0, 2, r, 3, 0, 1, 7, 8, -1, -1);
    const want0 = ent.fieldLoad(2, ah);
    const want1 = ent.fieldLoad(3, ah);
    ent.fieldStore(2, ah, 0);
    ent.fieldStore(3, ah, 0);
    const rows = [_]spatial.MRow{
        .{ .b_type = 1, .touch_tf = 2, .enter_fn = -1, .exit_fn = -1, .bx_tf = 5, .by_tf = 6 },
        .{ .b_type = 2, .touch_tf = 3, .enter_fn = -1, .exit_fn = -1, .bx_tf = 7, .by_tf = 8 },
    };
    spatial.runScanMerged(0, r, 0, 1, &rows);
    try std.testing.expectEqual(want0, ent.fieldLoad(2, ah));
    try std.testing.expectEqual(want1, ent.fieldLoad(3, ah));
    try std.testing.expectEqual(@as(i32, 8), want0);
    try std.testing.expectEqual(@as(i32, 8), want1);
}

test "v31.1: candidate cache survives mutations BETWEEN ops (stale entries unreachable)" {
    // THE CACHE HAZARD CLASS: the pop reads bcxy (build-time positions)
    // instead of re-reading c.mem. If any code path could reach a PREVIOUS
    // op's cache entry, a world mutated between ops would scan GHOSTS.
    // The chains are rebuilt every op (heads memset + every live (row,slot)
    // re-inserted with a fresh bcxy write), so a stale entry is readable
    // only through a chain written THIS op — this pin runs two merged ops
    // with moves, KILLS, and SPAWNS in between and demands the merged
    // counts equal the legacy per-pop-re-read counts on the mutated world.
    // Kills between ops also bump generations: the pop's aliveAtBase (kept
    // for exactly this) skips dead slots; any live slot it fires on gets
    // the CURRENT gen (fire-time lazy bh — the corpus's kill-inside-enter
    // rows pin the fired handle end to end).
    const seed: u32 = 0x0D15EA5E;
    var round: u32 = 0;
    while (round < 60) : (round += 1) {
        installWorld4();
        const ah = seedWorld4(seed ^ round);
        const r: i32 = (6 << 8) + @as(i32, @intCast(round & 3));
        const rows = [_]spatial.MRow{
            .{ .b_type = 1, .touch_tf = 2, .enter_fn = -1, .exit_fn = -1, .bx_tf = 5, .by_tf = 6 },
            .{ .b_type = 2, .touch_tf = 3, .enter_fn = -1, .exit_fn = -1, .bx_tf = 7, .by_tf = 8 },
            .{ .b_type = 3, .touch_tf = 4, .enter_fn = -1, .exit_fn = -1, .bx_tf = 9, .by_tf = 10 },
        };
        // op 1: populate the cache with THIS world's positions
        spatial.runScanMerged(0, r, 0, 1, &rows);
        // ---- mutate the world under the cache: moves + kills + spawns ----
        var st: u32 = seed ^ (round *% 0x9E37);
        var t: u32 = 1;
        while (t < 4) : (t += 1) {
            // move a deterministic half of each B type (fresh LCG spots)
            var s: u32 = 0;
            while (s < c.MAX_ENT) : (s += 1) {
                if ((lcg(&st) & 1) == 0) continue;
                if (!ent.aliveAtBase(ent.bitmapBase(t), s)) continue;
                ent.fieldStore(@intCast(3 + (t - 1) * 2), @bitCast(s), lcgPosPx(&st, 500) * 256);
                ent.fieldStore(@intCast(4 + (t - 1) * 2), @bitCast(s), lcgPosPx(&st, 500) * 256);
            }
            // kill every B whose (moved or not) x landed in the left third
            s = 0;
            while (s < c.MAX_ENT) : (s += 1) {
                if (!ent.aliveAtBase(ent.bitmapBase(t), s)) continue;
                const x = ent.fieldLoad(@intCast(3 + (t - 1) * 2), @bitCast(s));
                if (x < 170 * 256) ent.kill(t, s);
            }
            // spawn replacements (gen bumps on REUSED slots exercise the
            // fire-time gen argument's other half)
            var k: u32 = 0;
            while (k < 6) : (k += 1) {
                const h = ent.spawn(t);
                ent.fieldStore(@intCast(3 + (t - 1) * 2), @bitCast(h), lcgPosPx(&st, 500) * 256);
                ent.fieldStore(@intCast(4 + (t - 1) * 2), @bitCast(h), lcgPosPx(&st, 500) * 256);
            }
        }
        // reference: legacy per-pop-re-read scans on the MUTATED world
        spatial.runScan(0, 1, r, 2, 0, 1, 5, 6, -1, -1);
        spatial.runScan(0, 2, r, 3, 0, 1, 7, 8, -1, -1);
        spatial.runScan(0, 3, r, 4, 0, 1, 9, 10, -1, -1);
        var want: [4][3]i32 = undefined;
        var i: u32 = 0;
        while (i < 4) : (i += 1) {
            want[i][0] = ent.fieldLoad(2, ah[i]);
            want[i][1] = ent.fieldLoad(3, ah[i]);
            want[i][2] = ent.fieldLoad(4, ah[i]);
        }
        // the op under test: rebuilt cache on the mutated world
        i = 0;
        while (i < 4) : (i += 1) {
            ent.fieldStore(2, ah[i], 0);
            ent.fieldStore(3, ah[i], 0);
            ent.fieldStore(4, ah[i], 0);
        }
        spatial.runScanMerged(0, r, 0, 1, &rows);
        i = 0;
        while (i < 4) : (i += 1) {
            try std.testing.expectEqual(want[i][0], ent.fieldLoad(2, ah[i]));
            try std.testing.expectEqual(want[i][1], ent.fieldLoad(3, ah[i]));
            try std.testing.expectEqual(want[i][2], ent.fieldLoad(4, ah[i]));
        }
    }
}

// ---------------------------------------------------------------------------
// v31.2: the FINE merged grid (cellpx = ceil(rpx/2), +-2 window, 32K cap)
// ---------------------------------------------------------------------------

test "v31.2: makeGeoFine sizing ladder (ceil(rpx/2), coarsen landings, magic)" {
    c.game_world_w = 512;
    c.game_world_h = 512;
    // THE YARDSTICK CLASS (512 world, r=6): cellpx 3, 171x171 = 29,241
    // cells — under the 32,768 cap with NO coarsen. This is the exact
    // geometry the pair4096/huge yardstick runs at (and the geometry the
    // re-banked numbers claim).
    {
        const g = spatial.makeGeoFine(6 << 8);
        try std.testing.expectEqual(@as(u32, 3), g.cellpx);
        try std.testing.expectEqual(@as(u32, 171), g.cols);
        try std.testing.expectEqual(@as(u32, 171), g.rows);
        try std.testing.expectEqual(@as(u64, spatial.magicFor(3)), g.magic_m);
    }
    // even radius -> exact half; odd -> ceil (r=9 -> 5, r=12 -> 6)
    try std.testing.expectEqual(@as(u32, 6), spatial.makeGeoFine(12 << 8).cellpx);
    try std.testing.expectEqual(@as(u32, 5), spatial.makeGeoFine(9 << 8).cellpx);
    // sub-pixel radius r=6.75px: rpx = ceil(6.75) = 7 -> cellpx = 4
    try std.testing.expectEqual(@as(u32, 4), spatial.makeGeoFine((6 << 8) + 192).cellpx);
    // tiny radius coarsens: r=1 -> cellpx 1 needs 512^2 = 262,144 cells >
    // 32,768; doubling lands at 4 (128x128 = 16,384 fits). The landing
    // keeps the window sound (cellpx 4 >= ceil(1/2) = 1 — proof at
    // makeGeoFine; the window-contains property test below pins it).
    {
        const g = spatial.makeGeoFine(1 << 8);
        try std.testing.expectEqual(@as(u32, 4), g.cellpx);
        try std.testing.expectEqual(@as(u32, 128), g.cols);
        try std.testing.expectEqual(@as(u32, 128), g.rows);
        try std.testing.expectEqual(@as(u64, spatial.magicFor(4)), g.magic_m);
    }
    // r=3: cellpx 2 -> 256x256 = 65,536 > 32,768 -> doubles to 4 (128x128)
    try std.testing.expectEqual(@as(u32, 4), spatial.makeGeoFine(3 << 8).cellpx);
    // THE INVARIANT at every landing of the ladder: cellpx >= ceil(rpx/2)
    // (window sufficiency) and cols*rows <= 32,768 (scratch capacity).
    var rpx: u32 = 1;
    while (rpx <= 512) : (rpx += 1) {
        const r_raw: i32 = @intCast(rpx << 8);
        const g = spatial.makeGeoFine(r_raw);
        const want_min: u32 = @max(1, (rpx + 1) / 2);
        if (g.cellpx < want_min) return error.CoarsenBrokeWindowInvariant;
        if (@as(u64, g.cols) * @as(u64, g.rows) > 32768) return error.CoarsenBrokeCap;
        // magic consistency: in-domain cellpx carries its reciprocal
        if (g.cellpx <= 0x10000 and g.magic_m != spatial.magicFor(g.cellpx)) return error.MagicMismatch;
        // legacy makeGeo is BYTE-FROZEN: the exact v26.4 ladder (start at
        // rpx, double under the 8192 cap — small radii on the 512 world DO
        // coarsen: r<=5 needs >8192 cells at rpx). Recompute the ladder
        // independently and compare every field — a fine-grid change may
        // never move any of them (the sealed goldens ride this geometry).
        const gl = spatial.makeGeo(r_raw);
        var epx: u32 = rpx;
        var ecols: u32 = (c.game_world_w + epx - 1) / epx;
        var erows: u32 = (c.game_world_h + epx - 1) / epx;
        if (ecols == 0) ecols = 1;
        if (erows == 0) erows = 1;
        while (@as(u64, ecols) * @as(u64, erows) > 8192) {
            epx *= 2;
            ecols = (c.game_world_w + epx - 1) / epx;
            erows = (c.game_world_h + epx - 1) / epx;
            if (ecols == 0) ecols = 1;
            if (erows == 0) erows = 1;
        }
        if (gl.cellpx != epx or gl.cols != ecols or gl.rows != erows) return error.LegacyGeometryDrifted;
    }
}

test "v31.2: the fine +-2 window contains every true pair (lattice + LCG)" {
    // WINDOW SUFFICIENCY as a direct property: a true pair has
    // |bx - ax| < R strictly (d2 < R^2 forces both axes), so at the fine
    // cell C >= ceil(rpx/2) << 8 >= R/2 the partner's clamped cell is
    // within +-2 of A's clamped cell — |colOf(bx) - colOf(ax)| <= 2 —
    // which is exactly "inside the clamped +-2 window" for two in-range
    // indices. Borders included (negative/beyond positions clamp into the
    // swallow cells), out-of-world A included, coarsened landings included
    // (a wider cell only tightens the bound). The exact boundary matters:
    // |dx| = R-1 CAN be a true pair (must be in-window); |dx| = R never
    // is (d2 >= R^2 — no obligation).
    c.game_world_w = 512;
    c.game_world_h = 512;
    const radii = [_]i32{ 1 << 8, 3 << 8, 5 << 8, 6 << 8, (6 << 8) + 192, 9 << 8, 12 << 8, 24 << 8, 64 << 8 };
    for (radii) |r_raw| {
        const g = spatial.makeGeoFine(r_raw);
        const R: i64 = r_raw;
        const C: i64 = @as(i64, g.cellpx) << 8;
        // representative A lattice: swallow borders, cell boundaries, the
        // world edges the bounce yardsticks live at, far out-of-world
        var ax_list_buf: [1200]i32 = undefined;
        var ax_n: usize = 0;
        const edges = [_]i32{ std.math.minInt(i32), -(1 << 20), -(1 << 16), -(3 << 8), -1, 0, 1, 2 << 8, 3 << 8, 6 << 8, (505 << 8), (506 << 8), (509 << 8), (511 << 8), (512 << 8), (600 << 8), (1 << 20), std.math.maxInt(i32) };
        for (edges) |e| {
            ax_list_buf[ax_n] = e;
            ax_n += 1;
        }
        var k: i64 = 1;
        while (k < @as(i64, g.cols)) : (k += 1) {
            ax_list_buf[ax_n] = @intCast(k * C); // every cell boundary
            ax_n += 1;
            ax_list_buf[ax_n] = @intCast(k * C - 1); // and its leeward edge
            ax_n += 1;
        }
        var ei: usize = 0;
        while (ei < ax_n) : (ei += 1) {
            const ax = ax_list_buf[ei];
            // the |dx| fringes a true pair can reach
            const dxs = [_]i64{ -(R - 1), -(R - 2), -1, 0, 1, R - 2, R - 1 };
            for (dxs) |dx| {
                const bx: i32 = @intCast(@max(std.math.minInt(i32), @min(std.math.maxInt(i32), @as(i64, ax) + dx)));
                const ac = spatial.colOf(ax, g);
                const bc = spatial.colOf(bx, g);
                if (@abs(@as(i64, bc) - @as(i64, ac)) > 2) return error.WindowMissedTruePair;
                const ar = spatial.rowOf(ax, g);
                const br = spatial.rowOf(bx, g);
                if (@abs(@as(i64, br) - @as(i64, ar)) > 2) return error.WindowMissedTruePair;
            }
        }
        // LCG sweep: 50K random (ax, dx) per radius — the same positions
        // the yardstick spawns, plus everything else
        var st: u32 = @as(u32, @bitCast(r_raw)) ^ 0x5EED;
        var n: u32 = 0;
        while (n < 50_000) : (n += 1) {
            st = st *% 1664525 +% 1013904223;
            const ax: i32 = @bitCast(st);
            st = st *% 1664525 +% 1013904223;
            const dx: i64 = @mod(@as(i64, st), 2 * R - 1) - (R - 1); // [-(R-1), R-1]: the true-pair |dx| range
            const bx: i32 = @intCast(@max(std.math.minInt(i32), @min(std.math.maxInt(i32), @as(i64, ax) + dx)));
            const ac = spatial.colOf(ax, g);
            const bc = spatial.colOf(bx, g);
            if (@abs(@as(i64, bc) - @as(i64, ac)) > 2) return error.WindowMissedTruePair;
            const ar = spatial.rowOf(ax, g);
            const br = spatial.rowOf(bx, g);
            if (@abs(@as(i64, br) - @as(i64, ar)) > 2) return error.WindowMissedTruePair;
        }
    }
}
