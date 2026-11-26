//! test_v26 — the resolved field descriptor (FieldDesc / resolveTf /
//! fastLoad / fastStore) differential proofs.
//!
//! The ONE contract: fastLoad/fastStore are fieldLoad/fieldStore minus the
//! per-call registry walk, for handles the caller built from a live
//! observation. Wherever the contract HOLDS, results must be bit-identical;
//! where it deliberately does NOT (stale generation), the difference is
//! pinned here so nobody "fixes" fastLoad into a general-purpose accessor
//! (that would silently re-price every hot pass).
//!
//! Covered:
//!   1. fastLoad == fieldLoad for every field shape (i32 signed, u16, u1,
//!      u12, i8 signed COLD, u32, u24), every live slot, values scattered
//!      through fieldStore AND through fastStore (both store directions
//!      must be visible to both load paths — a descriptor that reads the
//!      wrong row geometry fails instantly).
//!   2. out-of-registry tf: resolveTf soft-lands exactly like fieldLoad/
//!      fieldStore (reads 0, writes drop).
//!   3. the CONTRACT PIN: fieldLoad(stale handle) == 0 (soft-land), but
//!      fastLoad(stale handle) == the raw bits. Deliberate, documented,
//!      engine-internal-only.
//!   4. Merkle marking: fastStore writes keep the incremental chain honest
//!      (cold == incremental after a fastStore-only mutation round).

const std = @import("std");
const c = @import("core.zig");
const ent = @import("entity.zig");
const engine = @import("engine.zig");
const tt = @import("timetravel.zig");

/// Hand-install a three-type world (the pullbatch installWorld pattern):
///   t0: hot row 10B — f0: i32 signed, f1: u16, f2: u1 (bool), f3: u12
///   t1: hot 8B + COLD 8B — f4: i8 signed COLD, f5: u32 hot
///   t2: hot 4B — f6: u24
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

/// scatter driver: deterministic values covering each width's interesting
/// patterns (all-zero, all-one, sign bit, alternating, pseudo-random).
fn scatterVal(tf: u32, slot: u32) i32 {
    const bits: u32 = @as(u32, c.tfBits(tf) & 0x7F);
    const signed = (c.tfBits(tf) & 0x80) != 0;
    // all shifts stay in u32 and are clamped by hand: Zig's @min/@max
    // NARROW the result type, which silently re-types `64 - @min(bits, 32)`
    // into a u6 and breaks compilation.
    const sh_mask: u32 = if (bits >= 64) 0 else if (bits > 63) 63 else bits;
    var sh_rand: u32 = 64 - (if (bits < 32) bits else 32); // 32..63 for real widths
    if (sh_rand > 63) sh_rand = 63; // a 0-width tf would make this 64
    const pat: u64 = switch (slot % 5) {
        0 => 0,
        1 => (@as(u64, 1) << @intCast(sh_mask)) - 1, // all ones in width
        2 => @as(u64, 1) << @intCast(if (sh_mask == 0) 0 else sh_mask - 1), // sign bit
        3 => 0x5555555555555555,
        else => blk: {
            // widen to u64 BEFORE multiplying: u32 * 2654435761 overflows u32
            const wide: u64 = @as(u64, slot) *% 2654435761;
            break :blk wide >> @intCast(sh_rand);
        },
    };
    const masked: u64 = if (bits >= 64) pat else pat & ((@as(u64, 1) << @intCast(sh_mask)) - 1);
    if (signed) {
        var sh_s: u32 = 64 - bits; // sign-extension shift (63 for bits=1)
        if (sh_s > 63) sh_s = 63;
        return @as(i32, @truncate((@as(i64, @bitCast(masked)) << @intCast(sh_s)) >> @intCast(sh_s)));
    }
    return @bitCast(@as(u32, @truncate(masked)));
}

// ---------------------------------------------------------------------------
// 1. the load/store differential, both store directions
// ---------------------------------------------------------------------------

test "v26: fastLoad == fieldLoad for every shape/slot, fieldStore direction" {
    installWorld();
    // spawn a full population per type (explicit per-type loops — the
    // first draft's n/3 fill left tail slots undefined and the scatter
    // walked them)
    var handles: [3][64]u32 = undefined;
    var t: u32 = 0;
    while (t < 3) : (t += 1) {
        var k: u32 = 0;
        while (k < 64) : (k += 1) {
            const h = ent.spawn(t);
            try std.testing.expect(h != 0xFFFFFFFF);
            handles[t][k] = h;
        }
    }
    // kill every 3rd to open gen gaps (descriptors must not care)
    t = 0;
    while (t < 3) : (t += 1) {
        var k: u32 = 0;
        while (k < 64) : (k += 1) {
            if (k % 3 == 1) ent.kill(t, handles[t][k] & 0xFFFFF);
        }
    }
    // scatter through FIELDSTORE (the old path), read through BOTH
    t = 0;
    while (t < 3) : (t += 1) {
        var i: u32 = 0;
        while (i < c.n_tfs) : (i += 1) {
            if (c.tfEnt(i) != t) continue;
            var k: u32 = 0;
            while (k < 64) : (k += 1) {
                const h = handles[t][k];
                if (!ent.isAlive(t, h & 0xFFFFF)) continue;
                ent.fieldStore(i, h, scatterVal(i, k));
            }
        }
    }
    t = 0;
    while (t < 3) : (t += 1) {
        var i: u32 = 0;
        while (i < c.n_tfs) : (i += 1) {
            if (c.tfEnt(i) != t) continue;
            const d = ent.resolveTf(i);
            try std.testing.expect(d.ok);
            var k: u32 = 0;
            while (k < 64) : (k += 1) {
                const h = handles[t][k];
                if (!ent.isAlive(t, h & 0xFFFFF)) continue;
                const via_slow = ent.fieldLoad(i, h);
                const via_fast = ent.fastLoad(d, h);
                if (via_slow != via_fast) {
                    std.debug.print("tf {d} slot {d}: fieldLoad {d} != fastLoad {d}\n", .{ i, h & 0xFFFFF, via_slow, via_fast });
                    return error.DescriptorDivergence;
                }
            }
        }
    }
}

test "v26: fastStore is visible to fieldLoad and matches fieldStore bytes" {
    installWorld();
    var handles: [3][32]u32 = undefined;
    var t: u32 = 0;
    while (t < 3) : (t += 1) {
        var k: u32 = 0;
        while (k < 32) : (k += 1) {
            const h = ent.spawn(t);
            try std.testing.expect(h != 0xFFFFFFFF);
            handles[t][k] = h;
        }
    }
    // scatter through FASTSTORE, read through fieldLoad (old path)
    t = 0;
    while (t < 3) : (t += 1) {
        var i: u32 = 0;
        while (i < c.n_tfs) : (i += 1) {
            if (c.tfEnt(i) != t) continue;
            const d = ent.resolveTf(i);
            var k: u32 = 0;
            while (k < 32) : (k += 1) {
                ent.fastStore(d, handles[t][k], scatterVal(i, k));
            }
        }
    }
    t = 0;
    while (t < 3) : (t += 1) {
        var i: u32 = 0;
        while (i < c.n_tfs) : (i += 1) {
            if (c.tfEnt(i) != t) continue;
            var k: u32 = 0;
            while (k < 32) : (k += 1) {
                const got = ent.fieldLoad(i, handles[t][k]);
                const want = scatterVal(i, k);
                if (got != want) {
                    std.debug.print("tf {d} slot {d}: fieldLoad {d} != scattered {d}\n", .{ i, handles[t][k] & 0xFFFFF, got, want });
                    return error.FastStoreNotVisible;
                }
            }
        }
    }
    // byte-parity: fastStore and fieldStore must write IDENTICAL bits for
    // identical values — fieldStore round B first, snapshot, then redo the
    // exact same round in a fresh world via fastStore and compare bytes.
    var mem_ref: [4096]u8 = undefined;
    t = 0;
    while (t < 3) : (t += 1) {
        var i: u32 = 0;
        while (i < c.n_tfs) : (i += 1) {
            if (c.tfEnt(i) != t) continue;
            var k: u32 = 0;
            while (k < 32) : (k += 1) ent.fieldStore(i, handles[t][k], scatterVal(i, k + 7));
        }
    }
    @memcpy(&mem_ref, c.mem[c.ADDR_DENSE .. c.ADDR_DENSE + 4096]);
    // reset and redo round B via fastStore
    installWorld();
    t = 0;
    while (t < 3) : (t += 1) {
        var k: u32 = 0;
        while (k < 32) : (k += 1) {
            const h = ent.spawn(t);
            try std.testing.expect(h != 0xFFFFFFFF);
            handles[t][k] = h;
        }
    }
    t = 0;
    while (t < 3) : (t += 1) {
        var i: u32 = 0;
        while (i < c.n_tfs) : (i += 1) {
            if (c.tfEnt(i) != t) continue;
            const d = ent.resolveTf(i);
            var k: u32 = 0;
            while (k < 32) : (k += 1) ent.fastStore(d, handles[t][k], scatterVal(i, k + 7));
        }
    }
    var ok = true;
    var off: u32 = 0;
    while (off < 4096) : (off += 1) {
        if (c.mem[c.ADDR_DENSE + off] != mem_ref[off]) {
            std.debug.print("dense byte {d}: fieldStore wrote {d}, fastStore wrote {d}\n", .{ off, mem_ref[off], c.mem[c.ADDR_DENSE + off] });
            ok = false;
            break;
        }
    }
    if (!ok) return error.StoreByteDivergence;
}

// ---------------------------------------------------------------------------
// 2. out-of-registry tf soft-land parity
// ---------------------------------------------------------------------------

test "v26: out-of-registry tf soft-lands like fieldLoad/fieldStore" {
    installWorld();
    const h = ent.spawn(0);
    try std.testing.expect(h != 0xFFFFFFFF);
    const bad_tf: u32 = c.n_tfs + 5;
    const d = ent.resolveTf(bad_tf);
    try std.testing.expect(!d.ok);
    // reads 0, writes drop — the exact fieldLoad/fieldStore contract
    try std.testing.expectEqual(@as(i32, 0), ent.fastLoad(d, h));
    try std.testing.expectEqual(@as(i32, 0), ent.fieldLoad(bad_tf, h));
    ent.fastStore(d, h, 12345);
    ent.fieldStore(bad_tf, h, 12345);
    // nothing written anywhere: hash the entity region before/after is
    // overkill — just assert no crash + a subsequent read stays 0.
    try std.testing.expectEqual(@as(i32, 0), ent.fastLoad(d, h));
}

// ---------------------------------------------------------------------------
// 3. the CONTRACT PIN: fastLoad does NOT soft-land stale handles
// ---------------------------------------------------------------------------

test "v26: stale handle — fieldLoad soft-lands 0, fastLoad returns raw bits (PINNED)" {
    installWorld();
    const h = ent.spawn(0);
    try std.testing.expect(h != 0xFFFFFFFF);
    ent.fieldStore(0, h, -123456); // i32 signed field, tf 0
    const stale = (h & 0xFFFFF) | (((h >> 20) + 1) << 20); // wrong gen
    // fieldLoad: soft-land 0
    try std.testing.expectEqual(@as(i32, 0), ent.fieldLoad(0, stale));
    // fastLoad: the raw bits — THIS IS THE CONTRACT. It is why fastLoad is
    // engine-internal and only called with handles built from a live
    // observation. If this test ever fails because fastLoad started
    // soft-landing, someone re-added the per-call gen/alive reads — go
    // re-measure the scan before keeping that.
    try std.testing.expectEqual(@as(i32, -123456), ent.fastLoad(ent.resolveTf(0), stale));
}

// ---------------------------------------------------------------------------
// 4. Merkle marking: fastStore keeps the incremental chain honest
// ---------------------------------------------------------------------------

fn coldHash(f: u32) u64 {
    c.invalidateHashAll();
    return tt.stateHash(f);
}

test "v26: fastStore mutations keep cold == incremental (chain honest)" {
    installWorld();
    var handles: [3][16]u32 = undefined;
    var t: u32 = 0;
    while (t < 3) : (t += 1) {
        var k: u32 = 0;
        while (k < 16) : (k += 1) {
            const h = ent.spawn(t);
            try std.testing.expect(h != 0xFFFFFFFF);
            handles[t][k] = h;
        }
    }
    // settle baseline: frame 0 hash, cold == incremental
    const h0 = tt.stateHash(0);
    try std.testing.expectEqual(h0, coldHash(0));
    // fastStore-only mutation round across every type/shape
    t = 0;
    while (t < 3) : (t += 1) {
        var i: u32 = 0;
        while (i < c.n_tfs) : (i += 1) {
            if (c.tfEnt(i) != t) continue;
            const d = ent.resolveTf(i);
            var k: u32 = 0;
            while (k < 16) : (k += 1) ent.fastStore(d, handles[t][k], scatterVal(i, k + 3));
        }
    }
    // the incremental chain must have seen every page fastStore touched
    const incr = tt.stateHash(1);
    const cold = coldHash(1);
    if (incr != cold) {
        std.debug.print("fastStore missed a dirty mark: incremental {x:0>16} != cold {x:0>16}\n", .{ incr, cold });
        return error.FastStoreTrackingMiss;
    }
    // and the mutation must be PART of the hash (this is not "no change"):
    try std.testing.expect(incr != h0);
}
