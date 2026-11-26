//! test_pullbatch — v25 batched entity pull (lila_ent_pull): the differential
//! proofs.
//!
//! The API's ONE contract: a pull row is EXACTLY what the per-field walk
//! (lila_next_live + lila_gen + lila_make_handle + lila_field_read xK)
//! produces — same slot order, same handles, same soft-land semantics. It
//! must hold for every field width, signed/unsigned, hot/cold rows, dead
//! slots, respawned generations, cross-type tf lists, out-of-registry tfs,
//! truncated caps — and the pull must never mutate engine state (a pull
//! that writes would fork the hash chain and poison every determinism
//! guarantee).
//!
//! Errors are part of the contract: bad type (-1), tf-count out of range
//! (-2), and the width gate (-3) — f64/vec4 lanes must be REFUSED, because
//! fieldLoad is the 32-bit accessor and a silent truncation is exactly the
//! bug class the ABI refuses elsewhere (loud over silent).

const std = @import("std");
const c = @import("core.zig");
const ent = @import("entity.zig");
const engine = @import("engine.zig");
const tt = @import("timetravel.zig");
const lila_c = @import("lila_c.zig");

const STATES_FIXTURE = @embedFile("test_states_fixture.libyte");
const V231_FIXTURE = @embedFile("test_v231_fixture.libyte");

// Pull scratch: cap_rows = MAX_ENT, row_bytes = 8 + 4*32 lanes max.
var pull_dst: [512 * 136]u8 = undefined;

/// Hand-install a three-type world (the g03 installWorld pattern, widened):
///   t0: hot row 10B — f0: i32 signed, f1: u16, f2: u1 (bool), f3: u12
///   t1: hot 8B + COLD 8B — f4: i8 signed COLD, f5: u32 hot
///   t2: hot 4B — f6: u24
/// Spaced/gapped live sets are driven by the caller via ent.spawn/kill.
fn installWorld() void {
    @memset(c.mem[0..c.MEM_SIZE], 0);
    c.n_entities = 3;
    c.n_pools = 0;
    c.n_arrs = 0;
    c.n_fsms = 0;
    c.n_tfs = 7;
    c.game_w = 512;
    c.game_h = 512;
    // schema: row_bytes u16 | cold_bytes u16 | max_live u16
    c.wr16(c.ENT_SCHEMA_BASE + 0 * 6 + 0, 10);
    c.wr16(c.ENT_SCHEMA_BASE + 0 * 6 + 2, 0);
    c.wr16(c.ENT_SCHEMA_BASE + 0 * 6 + 4, 512);
    c.wr16(c.ENT_SCHEMA_BASE + 1 * 6 + 0, 8);
    c.wr16(c.ENT_SCHEMA_BASE + 1 * 6 + 2, 8);
    c.wr16(c.ENT_SCHEMA_BASE + 1 * 6 + 4, 512);
    c.wr16(c.ENT_SCHEMA_BASE + 2 * 6 + 0, 4);
    c.wr16(c.ENT_SCHEMA_BASE + 2 * 6 + 2, 0);
    c.wr16(c.ENT_SCHEMA_BASE + 2 * 6 + 4, 512);
    // tf registry: ent u8 | off u16 | bits u8 (0x80 = signed) | vt u8 | cold u8
    const T = struct { e: u8, off: u16, bits: u8, cold: u8 };
    const tfs = [_]T{
        .{ .e = 0, .off = 0, .bits = 32 | 0x80, .cold = 0 },
        .{ .e = 0, .off = 32, .bits = 16, .cold = 0 },
        .{ .e = 0, .off = 48, .bits = 1, .cold = 0 },
        .{ .e = 0, .off = 49, .bits = 12, .cold = 0 },
        .{ .e = 1, .off = 0, .bits = 8 | 0x80, .cold = 1 },
        .{ .e = 1, .off = 32, .bits = 32, .cold = 0 },
        .{ .e = 2, .off = 0, .bits = 24, .cold = 0 },
    };
    for (tfs, 0..) |tf, i| {
        c.wr8(c.TF_BASE + @as(u32, @intCast(i)) * c.TF_SIZE + 0, tf.e);
        c.wr16(c.TF_BASE + @as(u32, @intCast(i)) * c.TF_SIZE + 2, tf.off);
        c.wr8(c.TF_BASE + @as(u32, @intCast(i)) * c.TF_SIZE + 4, tf.bits);
        c.wr8(c.TF_BASE + @as(u32, @intCast(i)) * c.TF_SIZE + 5, 0);
        c.wr8(c.TF_BASE + @as(u32, @intCast(i)) * c.TF_SIZE + 6, tf.cold);
    }
}

/// The reference walk: per-field, exactly the bench_host bridge loop.
/// Returns rows seen; verifies each against the pulled rows.
fn differentialWalk(t: u32, tf_list: []const u16, pulled: i32, cap: u32) !void {
    const row_bytes: usize = 8 + 4 * tf_list.len;
    var from: u32 = 0;
    var rows: u32 = 0;
    while (rows < cap) {
        const idx = ent.nextLive(t, from);
        if (idx == 0xFFFFFFFF) break;
        from = idx + 1;
        const handle: u32 = (@as(u32, ent.genOf(t, idx)) << 20) | idx;
        const row = pull_dst[rows * row_bytes ..][0..row_bytes];
        const slot = std.mem.readInt(u32, row[0..4], .little);
        const h = std.mem.readInt(u32, row[4..8], .little);
        if (slot != idx) {
            std.debug.print("type {d} row {d}: slot {d} != {d}\n", .{ t, rows, slot, idx });
            return error.SlotOrderDrift;
        }
        if (h != handle) {
            std.debug.print("type {d} row {d}: handle {d} != {d}\n", .{ t, rows, h, handle });
            return error.HandleDrift;
        }
        var k: usize = 0;
        while (k < tf_list.len) : (k += 1) {
            const want = ent.fieldLoad(tf_list[k], handle);
            const got = std.mem.readInt(i32, row[8 + 4 * k ..][0..4], .little);
            if (want != got) {
                std.debug.print("type {d} slot {d} tf {d}: lane {d} != per-field {d}\n", .{ t, idx, tf_list[k], got, want });
                return error.LaneDrift;
            }
        }
        rows += 1;
    }
    if (pulled != @as(i32, @intCast(rows))) {
        std.debug.print("type {d}: pull returned {d}, walk saw {d}\n", .{ t, pulled, rows });
        return error.RowCountDrift;
    }
}

fn pull(t: u32, tf_list: []const u16, cap: u32) i32 {
    return lila_c.lila_ent_pull(t, tf_list.ptr, @intCast(tf_list.len), &pull_dst, cap);
}

// ---------------------------------------------------------------------------
// 1. the differential across every type/field shape, gapped live sets
// ---------------------------------------------------------------------------

test "pull: differential vs per-field walk, all shapes, gapped slots" {
    installWorld();
    // gapped live sets: spawn 40, kill every 3rd, spawn 10 more
    for (0..3) |t| {
        var i: u32 = 0;
        while (i < 40) : (i += 1) {
            const h = ent.spawn(@intCast(t));
            try std.testing.expect(h != 0xFFFFFFFF);
        }
        i = 0;
        while (i < 40) : (i += 1) {
            if (i % 3 == 0) ent.kill(@intCast(t), i);
        }
        i = 0;
        while (i < 10) : (i += 1) _ = ent.spawn(@intCast(t));
    }
    // variegated field values: every live slot gets nonzero lanes
    for (0..3) |t| {
        var from: u32 = 0;
        while (true) {
            const idx = ent.nextLive(@intCast(t), from);
            if (idx == 0xFFFFFFFF) break;
            from = idx + 1;
            const handle: u32 = (@as(u32, ent.genOf(@intCast(t), idx)) << 20) | idx;
            var tfn: u16 = 0;
            while (tfn < 7) : (tfn += 1) {
                if (c.tfEnt(tfn) != t) continue;
                ent.fieldStore(tfn, handle, @bitCast(@as(u32, idx) *% 31 +% @as(u32, tfn) *% 7 +% 0x5A5A));
            }
        }
    }
    // full pull per type with each type's COMPLETE tf list (+ a foreign tf
    // + an out-of-registry tf — the soft-land lanes)
    const lists = [_][]const u16{
        &[_]u16{ 0, 1, 2, 3, 5, 99, 500 }, // t0 fields + t1's hot + OOR
        &[_]u16{ 4, 5, 0, 500 }, // t1 fields (cold+hot) + t0 tf + OOR
        &[_]u16{ 6, 1, 99 }, // t2 + t0 tf + OOR
    };
    for (0..3) |t| {
        const n = pull(@intCast(t), lists[t], 512);
        try std.testing.expect(n > 0);
        try differentialWalk(@intCast(t), lists[t], n, 512);
    }
    // counts: 36 live per type (40 - 14 + 10)
    try std.testing.expectEqual(@as(i32, 36), pull(0, lists[0], 512));
    try std.testing.expectEqual(@as(u32, 36), ent.count(0));
}

// ---------------------------------------------------------------------------
// 2. kill + respawn: generation bumps, dead slots absent, stale gens never walked
// ---------------------------------------------------------------------------

test "pull: kill/respawn generation contract" {
    installWorld();
    const t: u32 = 0;
    var handles: [5]u32 = undefined;
    for (0..5) |i| {
        handles[i] = ent.spawn(t);
        try std.testing.expect(handles[i] != 0xFFFFFFFF);
    }
    // slot 2 dies; slot 2 respawns with gen+1
    const gen_before = ent.genOf(t, 2);
    ent.kill(t, 2);
    const tf_list = [_]u16{0, 1, 2, 3};
    {
        const n = pull(t, &tf_list, 512);
        try differentialWalk(t, &tf_list, n, 512);
        // 4 live, slot 2 absent
        try std.testing.expectEqual(@as(i32, 4), n);
        var from: u32 = 0;
        while (true) {
            const idx = ent.nextLive(t, from);
            if (idx == 0xFFFFFFFF) break;
            try std.testing.expect(idx != 2);
            from = idx + 1;
        }
    }
    const h2 = ent.spawn(t);
    try std.testing.expectEqual(@as(u32, 2), h2 & 0xFFFFF); // reused slot
    try std.testing.expectEqual(@as(u16, (gen_before + 1) & 0xFFF), ent.genOf(t, 2));
    {
        const n = pull(t, &tf_list, 512);
        try differentialWalk(t, &tf_list, n, 512);
        try std.testing.expectEqual(@as(i32, 5), n);
        // the new row's handle carries the bumped gen
        const row_bytes: usize = 8 + 4 * tf_list.len;
        var found = false;
        var r: usize = 0;
        while (r < @as(usize, @intCast(n))) : (r += 1) {
            const row = pull_dst[r * row_bytes ..][0..row_bytes];
            if (std.mem.readInt(u32, row[0..4], .little) == 2) {
                found = true;
                try std.testing.expectEqual((@as(u32, gen_before) + 1) << 20 | 2, std.mem.readInt(u32, row[4..8], .little));
            }
        }
        try std.testing.expect(found);
    }
    // a stale handle (old gen) reads 0 through the per-field API; the pull
    // can never emit it because it walks live slots with CURRENT gens.
    const stale: u32 = (@as(u32, gen_before) << 20) | 2;
    try std.testing.expectEqual(@as(i32, 0), ent.fieldLoad(0, stale));
}

// ---------------------------------------------------------------------------
// 3. cap_rows truncation: first-N slots in slot order
// ---------------------------------------------------------------------------

test "pull: cap_rows truncation + slot order" {
    installWorld();
    const t: u32 = 2;
    var i: u32 = 0;
    while (i < 20) : (i += 1) _ = ent.spawn(t);
    const tf_list = [_]u16{6};
    const n = pull(t, &tf_list, 7);
    try std.testing.expectEqual(@as(i32, 7), n);
    try differentialWalk(t, &tf_list, n, 7);
    // the 7 rows are the FIRST 7 live slots, ascending
    var r: usize = 0;
    const row_bytes: usize = 8 + 4 * tf_list.len;
    while (r < 7) : (r += 1) {
        const row = pull_dst[r * row_bytes ..][0..row_bytes];
        try std.testing.expectEqual(@as(u32, @intCast(r)), std.mem.readInt(u32, row[0..4], .little));
    }
    // cap 0: zero rows, not an error
    try std.testing.expectEqual(@as(i32, 0), pull(t, &tf_list, 0));
}

// ---------------------------------------------------------------------------
// 4. error codes: bad type, tf-count range
// ---------------------------------------------------------------------------

test "pull: error codes" {
    installWorld();
    _ = ent.spawn(0);
    const tf_list = [_]u16{0, 1};
    try std.testing.expectEqual(@as(i32, -1), pull(c.MAX_TYPES, &tf_list, 512));
    try std.testing.expectEqual(@as(i32, -1), pull(0xFFFFFF, &tf_list, 512));
    try std.testing.expectEqual(@as(i32, -2), pull(0, &[_]u16{}, 512));
    var big: [33]u16 = undefined;
    for (&big, 0..) |*b, k| b.* = @intCast(k & 7);
    try std.testing.expectEqual(@as(i32, -2), lila_c.lila_ent_pull(0, &big, 33, &pull_dst, 512));
    // empty type (0 live): 0 rows, not an error
    try std.testing.expectEqual(@as(i32, 0), pull(1, &tf_list, 512));
}

// ---------------------------------------------------------------------------
// 5. width gate: f64/vec4 tfs are REFUSED loudly (the v231 cart has both)
// ---------------------------------------------------------------------------

test "pull: width gate refuses f64/vec4, passes 32-bit fields" {
    const rc = engine.init(V231_FIXTURE);
    try std.testing.expectEqual(@as(i32, 0), rc);
    // find a wide tf and a normal one
    var wide: ?u16 = null;
    var narrow: ?u16 = null;
    var t_of_narrow: u32 = 0;
    var tfn: u32 = 0;
    while (tfn < c.n_tfs) : (tfn += 1) {
        const bits = c.tfBits(tfn) & 0x7F;
        const vt = c.tfVt(tfn);
        if (bits > 32 or vt == 7) {
            if (wide == null) wide = @intCast(tfn);
        } else if (c.tfEnt(tfn) != 0xFF) {
            if (narrow == null) {
                narrow = @intCast(tfn);
                t_of_narrow = c.tfEnt(tfn);
            }
        }
    }
    try std.testing.expect(wide != null); // the fixture MUST carry a wide field
    try std.testing.expect(narrow != null);
    // refused when the wide tf is in the list
    const mixed = [_]u16{ narrow.?, wide.? };
    try std.testing.expectEqual(@as(i32, -3), pull(t_of_narrow, &mixed, 512));
    // and PASSES (rows written) when it is not — proving -3 is the width
    // check, not a general failure
    const ok_list = [_]u16{narrow.?};
    const n = pull(t_of_narrow, &ok_list, 512);
    try std.testing.expect(n >= 0);
    try differentialWalk(t_of_narrow, &ok_list, n, 512);
}

// ---------------------------------------------------------------------------
// 6. live-cart differential: real gameplay state, every type swept
// ---------------------------------------------------------------------------

test "pull: live-cart differential (states fixture, all types)" {
    const rc = engine.init(STATES_FIXTURE);
    try std.testing.expectEqual(@as(i32, 0), rc);
    // run some frames so the cart spawns/moves/kills on its own
    var f: u32 = 0;
    while (f < 30) : (f += 1) engine.frame();
    var t: u32 = 0;
    while (t < c.n_entities) : (t += 1) {
        // this type's full field list (registry order), capped at 32
        var list: [32]u16 = undefined;
        var n_list: u32 = 0;
        var tfn: u32 = 0;
        while (tfn < c.n_tfs) : (tfn += 1) {
            if (c.tfEnt(tfn) == t and (c.tfBits(tfn) & 0x7F) <= 32 and c.tfVt(tfn) != 7 and n_list < 32) {
                list[n_list] = @intCast(tfn);
                n_list += 1;
            }
        }
        if (n_list == 0) continue;
        const n = pull(t, list[0..n_list], 512);
        try std.testing.expect(n >= 0);
        try differentialWalk(t, list[0..n_list], n, 512);
    }
}

// ---------------------------------------------------------------------------
// 8. THE ITERATOR REGRESSION (v25.1): nextLive across 64-slot word
//    boundaries — brute-force equivalence at scale. This is the test that
//    would have caught the mask-domain bug from day one: for seeded
//    occupancy patterns and EVERY resume position, nextLive must return
//    the smallest live slot >= from, and the walk from 0 must enumerate
//    the entire live set in ascending order.
// ---------------------------------------------------------------------------

fn bruteNextLive(t: u32, from: u32) u32 {
    var i: u32 = from;
    while (i < 512) : (i += 1) {
        if (ent.isAlive(t, i)) return i;
    }
    return 0xFFFFFFFF;
}

test "pull: nextLive brute-force equivalence across word boundaries" {
    installWorld();
    const t: u32 = 0;
    // pattern A: saturated (the worst case — the walk must cross bit 31
    // of every word through ALIVE slots)
    var i: u32 = 0;
    while (i < 512) : (i += 1) _ = ent.spawn(t);
    // exhaustive: every resume position
    var from: u32 = 0;
    while (from < 512) : (from += 1) {
        const got = ent.nextLive(t, from);
        const want = bruteNextLive(t, from);
        if (got != want) {
            std.debug.print("saturated: nextLive(from={d}) = {d}, brute = {d}\n", .{ from, got, want });
            return error.WordCrossingDrift;
        }
    }
    // the walk from 0 must enumerate all 512
    {
        var seen: u32 = 0;
        var f: u32 = 0;
        while (true) {
            const idx = ent.nextLive(t, f);
            if (idx == 0xFFFFFFFF) break;
            f = idx + 1;
            seen += 1;
        }
        try std.testing.expectEqual(@as(u32, 512), seen);
    }
    // pattern B..E: seeded occupancies (kill via a deterministic PRNG-ish
    // pattern so bit-31 slots are sometimes alive, sometimes dead)
    var seed: u32 = 0;
    while (seed < 5) : (seed += 1) {
        var iz: u32 = 0;
        while (iz < 512) : (iz += 1) {
            if ((iz *% 2654435761 +% seed *% 97) >> 28 & 1 == 0) ent.kill(t, iz);
        }
        var from2: u32 = 0;
        while (from2 < 512) : (from2 += 1) {
            const got = ent.nextLive(t, from2);
            const want = bruteNextLive(t, from2);
            if (got != want) {
                std.debug.print("seed {d}: nextLive(from={d}) = {d}, brute = {d}\n", .{ seed, from2, got, want });
                return error.OccupancyDrift;
            }
        }
        // walk enumerates exactly the live set, ascending
        var f2: u32 = 0;
        var prev: u32 = 0xFFFFFFFF;
        var seen2: u32 = 0;
        var total: u32 = 0;
        while (true) {
            const idx = ent.nextLive(t, f2);
            if (idx == 0xFFFFFFFF) break;
            if (idx <= prev and prev != 0xFFFFFFFF) return error.NotAscending;
            prev = idx;
            f2 = idx + 1;
            seen2 += 1;
        }
        var iy: u32 = 0;
        while (iy < 512) : (iy += 1) {
            if (ent.isAlive(t, iy)) total += 1;
        }
        try std.testing.expectEqual(total, seen2);
    }
}


test "pull: pull is read-only (stateHash invariant)" {
    const rc = engine.init(STATES_FIXTURE);
    try std.testing.expectEqual(@as(i32, 0), rc);
    var f: u32 = 0;
    while (f < 30) : (f += 1) engine.frame();
    const before = tt.stateHash(29);
    var list: [32]u16 = undefined;
    var n_list: u32 = 0;
    var tfn: u32 = 0;
    while (tfn < c.n_tfs) : (tfn += 1) {
        if (c.tfEnt(tfn) != 0xFF and c.tfEnt(tfn) < c.n_entities and (c.tfBits(tfn) & 0x7F) <= 32 and c.tfVt(tfn) != 7 and n_list < 32) {
            list[n_list] = @intCast(tfn);
            n_list += 1;
        }
    }
    try std.testing.expect(n_list > 0);
    // many pulls, interleaved with hash checks — a single stray write
    // anywhere in c.mem moves the chain
    var i: u32 = 0;
    while (i < 100) : (i += 1) {
        var t: u32 = 0;
        while (t < c.n_entities) : (t += 1) {
            _ = pull(t, list[0..n_list], 512);
        }
        try std.testing.expectEqual(before, tt.stateHash(29));
    }
}
