//! test_merkle — v25 incremental two-level Merkle chain hash: the proofs.
//!
//! The chain definition moved in v25 (timetravel.stateHash): write-side
//! dirty-page tracking (core.zig) + per-page cached Wyhash + 32-page L1
//! folds + in-order root chain. The ONLY failure mode that matters is a
//! MISSED WRITE — a stale page hash makes the chain WRONG (not slower),
//! which would poison every determinism guarantee the engine sells
//! (movies, GGPO rollback, dream self-check, run_diff bit-identity).
//!
//! The defense in depth:
//!   1. cold == incremental, EVERY frame boundary: run a cart, hash it
//!      incrementally, invalidate everything, hash "cold" (the streaming
//!      fallback) — byte-identical images must produce identical chains
//!      through BOTH settle paths. A missed mark shows up as a mismatch.
//!   2. the canary: a raw byte store that bypasses every helper MUST
//!      make incremental != cold — proving the differential has teeth
//!      (a test that cannot fail proves nothing).
//!   3. markRange straddles: stores that cross a 256B page boundary.
//!   4. sensitivity: single-byte flips anywhere move BOTH the Merkle and
//!      the legacy full-image chains.
//!   5. the AOT surface: lila_*_row_ptr_wr marks; the stale scratch
//!      doesn't (it isn't hashed memory).
//!   6. restore/seek paths stay cold==incremental after invalidate-all.
//!
//! The corpus-scale AOT proof rides run_diff: interpreter chain vs
//! AOT-compiled chain must be bit-identical on every frame of every cart
//! — a missed mark on EITHER side diverges the two chains.

const std = @import("std");
const c = @import("core.zig");
const tt = @import("timetravel.zig");
const vm = @import("vm.zig");
const ent = @import("entity.zig");
const engine = @import("engine.zig");
const audio = @import("audio.zig");
const bridge = @import("lila_aot_bridge.zig");

const STATES_FIXTURE = @embedFile("test_states_fixture.libyte");
const V231_FIXTURE = @embedFile("test_v231_fixture.libyte");

var sink: [735]i16 = undefined;

fn frame() void {
    engine.frame();
    _ = audio.pull(&sink);
}

/// The paranoid reference: invalidate everything, then hash. The settle
/// takes the streaming fallback (> 3/4 pages dirty), so this exercises the
/// "rehash the world" path against the incremental path.
fn coldHash(f: u32) u64 {
    c.invalidateHashAll();
    return tt.stateHash(f);
}

// ---------------------------------------------------------------------------
// 1. the differential: cold == incremental at EVERY frame boundary
// ---------------------------------------------------------------------------

test "merkle: cold == incremental at every frame boundary (states cart)" {
    const rc = engine.init(STATES_FIXTURE);
    try std.testing.expectEqual(@as(i32, 0), rc);
    const N: u32 = 40;
    var f: u32 = 0;
    while (f < N) : (f += 1) {
        frame();
        const incr = tt.stateHash(f);
        const cold = coldHash(f);
        if (incr != cold) {
            std.debug.print("frame {d}: incremental {x:0>16} != cold {x:0>16}\n", .{ f, incr, cold });
            return error.MerkleTrackingMiss;
        }
        // idempotency: a second hash of the settled state is identical
        try std.testing.expectEqual(cold, tt.stateHash(f));
    }
}

test "merkle: cold == incremental at every frame boundary (v231 cart: f64/vec4/try)" {
    const rc = engine.init(V231_FIXTURE);
    try std.testing.expectEqual(@as(i32, 0), rc);
    const N: u32 = 25;
    var f: u32 = 0;
    while (f < N) : (f += 1) {
        frame();
        const incr = tt.stateHash(f);
        const cold = coldHash(f);
        if (incr != cold) {
            std.debug.print("frame {d}: incremental {x:0>16} != cold {x:0>16}\n", .{ f, incr, cold });
            return error.MerkleTrackingMiss;
        }
    }
}

// ---------------------------------------------------------------------------
// 2. the canary: the differential has TEETH
// ---------------------------------------------------------------------------

test "merkle: a raw store that bypasses tracking makes incremental != cold" {
    const rc = engine.init(V231_FIXTURE);
    try std.testing.expectEqual(@as(i32, 0), rc);
    _ = frame();
    _ = frame();

    // settle, then cold-compare: baseline clean.
    const h0 = tt.stateHash(1);
    try std.testing.expectEqual(h0, coldHash(1));

    // a raw byte store NOBODY sees (bypasses wr8, depositBits, row_ptr_wr).
    // Pick a byte deep inside the entity region (not page 0's hot block):
    const addr = c.ADDR_DENSE + 64;
    c.mem[addr] ^= 0xFF;

    const wrong = tt.stateHash(1); // tracking missed it -> stale page hash
    const right = coldHash(1); // streaming fallback reads the real bytes
    // the differential MUST catch it — if this fails, the tracking got
    // "lucky" (the byte happened to land in an already-dirty page).
    try std.testing.expect(wrong != right);
    // and cold moved vs the baseline (the flip was real):
    try std.testing.expect(right != h0);

    // restore the byte, invalidate, and we're back on the chain.
    c.mem[addr] ^= 0xFF;
    try std.testing.expectEqual(h0, coldHash(1));
}

// ---------------------------------------------------------------------------
// 3. markRange straddle correctness (stores crossing a 256B page boundary)
// ---------------------------------------------------------------------------

test "merkle: helper stores straddling page boundaries stay cold==incremental" {
    const rc = engine.init(V231_FIXTURE);
    try std.testing.expectEqual(@as(i32, 0), rc);
    _ = frame();
    _ = tt.stateHash(0); // settle

    // wr32 straddling forward (addr 254 -> bytes 254..257)
    const save254 = c.rd32(254);
    c.wr32(254, save254 +% 1);
    try std.testing.expectEqual(coldHash(0), tt.stateHash(0));
    c.wr32(254, save254);
    try std.testing.expectEqual(coldHash(0), tt.stateHash(0));

    // wr16 at the last byte of a page
    const save255 = c.rd16(255);
    c.wr16(255, save255 ^ 0xA5A5);
    try std.testing.expectEqual(coldHash(0), tt.stateHash(0));
    c.wr16(255, save255);
    try std.testing.expectEqual(coldHash(0), tt.stateHash(0));

    // an 8-byte depositBits-shaped window straddling (addr 250..257)
    var window: [8]u8 = undefined;
    @memcpy(&window, c.mem[250..258]);
    c.mem[253] ^= 0x80;
    c.mem[256] ^= 0x01; // raw; then the markRange the engine would do:
    c.markRange(250, 8);
    try std.testing.expectEqual(coldHash(0), tt.stateHash(0));
    @memcpy(c.mem[250..258], &window);
    c.markRange(250, 8);
    try std.testing.expectEqual(coldHash(0), tt.stateHash(0));
}

// ---------------------------------------------------------------------------
// 4. sensitivity: any single-byte flip moves BOTH chain definitions
// ---------------------------------------------------------------------------

test "merkle: single-byte sensitivity (both chain definitions)" {
    const rc = engine.init(V231_FIXTURE);
    try std.testing.expectEqual(@as(i32, 0), rc);
    _ = frame();
    const h_merkle0 = tt.stateHash(0);
    const h_legacy0 = tt.stateHashLegacy(0);

    // probe a spread of addresses: page 0, globals, meta, dense, cold,
    // pool, code, audio — flips must move both chains.
    const probes = [_]u32{
        0x04, // frame counter (page 0)
        c.ADDR_GLOBALS + 3, // globals plane
        c.ADDR_META + 11, // generations
        c.ADDR_DENSE + 100, // a dense row
        c.ADDR_COLD + 7, // a cold row
        c.ADDR_POOL + 5, // constant pool (state bytes move the chain even
        // though the pool is logically constant — the chain covers c.mem)
        c.ADDR_CODE + 9, // code plane
    };
    for (probes) |a| {
        const before = c.mem[a];
        c.mem[a] = before ^ 0x5A;
        c.invalidateHashAll();
        try std.testing.expect(h_merkle0 != tt.stateHash(0));
        try std.testing.expect(h_legacy0 != tt.stateHashLegacy(0));
        c.mem[a] = before;
        c.invalidateHashAll();
    }
    try std.testing.expectEqual(h_merkle0, tt.stateHash(0));
    try std.testing.expectEqual(h_legacy0, tt.stateHashLegacy(0));

    // host-side scalars fold into BOTH chains too
    c.spawn_denied_total += 1;
    try std.testing.expect(h_merkle0 != tt.stateHash(0));
    try std.testing.expect(h_legacy0 != tt.stateHashLegacy(0));
    c.spawn_denied_total -= 1;
    try std.testing.expectEqual(h_merkle0, tt.stateHash(0));
}

// ---------------------------------------------------------------------------
// 5. the AOT surface: row_ptr_wr marks; the stale scratch doesn't
// ---------------------------------------------------------------------------

test "merkle: AOT global row_ptr_wr marks the store (v231 sv:vec4u8 = tf5)" {
    const rc = engine.init(V231_FIXTURE);
    try std.testing.expectEqual(@as(i32, 0), rc);
    _ = frame();
    _ = tt.stateHash(0); // settle

    // live global vec4: store 16B through the _wr pointer exactly the way
    // the AOT emitters do (LILA_ST128 shape).
    const p = bridge.lila_global_row_ptr_wr(5);
    const lanes = [4]i32{ 0x11223344, @as(i32, @bitCast(@as(u32, 0x55667788))), -12345, 678 };
    @memcpy(p[0..16], std.mem.sliceAsBytes(&lanes));
    try std.testing.expectEqual(coldHash(0), tt.stateHash(0)); // the mark landed

    // stale/out-of-registry tf: the scratch is NOT hashed memory — writing
    // through it must not move the chain (and must not corrupt anything).
    const h_before = coldHash(0);
    const ps = bridge.lila_global_row_ptr_wr(999);
    @memcpy(ps[0..16], std.mem.sliceAsBytes(&lanes));
    try std.testing.expectEqual(h_before, tt.stateHash(0));
    try std.testing.expectEqual(h_before, coldHash(0));

    // load form keeps its read-only semantics (no marking): a pure load
    // cannot dirty pages — write the same value back through the plain
    // pointer WITHOUT marking, and the differential must catch the bypass.
    const pl = bridge.lila_global_row_ptr(5);
    var cur: [16]u8 = undefined;
    @memcpy(&cur, pl[0..16]);
    @memcpy(pl[0..16], &cur); // same bytes, but tracking never saw a store
    // Same-value store = same page content, so the chain holds EITHER way;
    // the meaningful check is the stale-contract above + markRange in 3.
}

test "merkle: AOT entity row_ptr_wr marks the store; stale handles discard" {
    const rc = engine.init(V231_FIXTURE);
    try std.testing.expectEqual(@as(i32, 0), rc);
    _ = frame();
    _ = tt.stateHash(0); // settle

    // spawn a Cell (type 0) through the engine's own API -> live handle
    const handle = ent.spawn(0);
    try std.testing.expect(handle != 0);
    _ = tt.stateHash(0); // settle the spawn's writes
    _ = coldHash(0);

    // live store through the _wr pointer (the OP_ST_ENT vec4 emission shape)
    const p = bridge.lila_ent_row_ptr_wr(@bitCast(handle), 1); // tf1 = Cell.tag
    const lanes = [4]i32{ 1, 2, 3, 4 };
    @memcpy(p[0..16], std.mem.sliceAsBytes(&lanes));
    try std.testing.expectEqual(coldHash(0), tt.stateHash(0)); // mark landed

    // stale handle (wrong generation): scratch — discarded store, no mark
    const stale: i32 = @bitCast((handle & 0xFFFFF) | (((handle >> 20) & 0xFFF) ^ 1) << 20);
    const ps = bridge.lila_ent_row_ptr_wr(stale, 1);
    @memcpy(ps[0..16], std.mem.sliceAsBytes(&lanes));
    const h_now = coldHash(0);
    try std.testing.expectEqual(h_now, tt.stateHash(0));
}

// ---------------------------------------------------------------------------
// 6. restore paths: snapshot restore keeps the chain honest
// ---------------------------------------------------------------------------

test "merkle: snapshot capture/mutate/restore round-trips the chain" {
    const rc = engine.init(V231_FIXTURE);
    try std.testing.expectEqual(@as(i32, 0), rc);
    var f: u32 = 0;
    while (f < 5) : (f += 1) frame();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const snap = try tt.Snapshot.capture(arena.allocator(), 5);
    const h5 = tt.stateHash(5);

    // run on (state drifts), then restore: the chain MUST return to h5.
    var k: u32 = 0;
    while (k < 10) : (k += 1) frame();
    try std.testing.expect(h5 != tt.stateHash(15));
    snap.restore();
    try std.testing.expectEqual(h5, tt.stateHash(5));
    // and cold agrees (restore invalidated everything):
    try std.testing.expectEqual(h5, coldHash(5));

    // after the restore, incremental tracking continues to work
    frame();
    try std.testing.expectEqual(coldHash(6), tt.stateHash(6));
}

// ---------------------------------------------------------------------------
// 7. settle bookkeeping: dirty counts drain, fallback engages
// ---------------------------------------------------------------------------

test "merkle: settle drains dirty flags; the all-dirty fallback engages" {
    const rc = engine.init(V231_FIXTURE);
    try std.testing.expectEqual(@as(i32, 0), rc);
    _ = frame();

    _ = tt.stateHash(0); // settle
    try std.testing.expectEqual(@as(u32, 0), c.dirtyPageCount());

    // a normal frame dirties a small, non-zero set
    frame();
    const d1 = c.dirtyPageCount();
    try std.testing.expect(d1 > 0);
    try std.testing.expect(d1 < c.HASH_PAGES / 4); // incremental regime
    const h1 = tt.stateHash(1);
    try std.testing.expectEqual(@as(u32, 0), c.dirtyPageCount());
    try std.testing.expectEqual(h1, coldHash(1)); // fallback agrees
}
