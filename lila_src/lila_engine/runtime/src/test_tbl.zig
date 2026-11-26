//! runtime/src/test_tbl.zig — v55 dispatch tables above the 255-entry cap.
//!
//! The fixture (test_tbl_fixture.lila, wire v15) declares ONE table with
//! 260 entries: the full narrow key space 0..255 (the legacy section
//! carries the first 255; key 255 rides the wide trailer's narrow-
//! overflow path — the 256th entry the u8 count byte cannot spell, the
//! exact silent-wrap hazard this rung closes) plus three wide keys
//! (300, 500, 65535). The update cycle walks 7 phases per cycle: narrow
//! legacy, narrow overflow, wide, WIDE MISS (skipped + counted), wide,
//! narrow legacy, wide.
//!
//! Regenerate the fixture with:
//!   ../compiler/target/release/lilac build test_tbl_fixture.lila \
//!       -o test_tbl_fixture.libyte

const std = @import("std");
const c = @import("core.zig");
const engine = @import("engine.zig");
const ent = @import("entity.zig");
const timetravel = @import("timetravel.zig");

fn loadFixture() ![]const u8 {
    return @embedFile("test_tbl_fixture.libyte");
}

// ---------------- the wire shape ----------------

test "tbl: the fixture is wire v15 with flags bit 7 set" {
    const blob = try loadFixture();
    try std.testing.expect(blob.len > 8);
    try std.testing.expectEqual(@as(u16, 15), std.mem.readInt(u16, blob[4..6], .little));
    const flags = std.mem.readInt(u16, blob[6..8], .little);
    try std.testing.expect((flags & 128) != 0); // the wide dispatch trailer marker
    // the tamper-floor law is loader-enforced in both directions —
    // test_loader.zig pins the two fires; here the honest pair loads.
    const rc = engine.init(blob);
    try std.testing.expectEqual(@as(i32, c.ERR_OK), rc);
    try std.testing.expectEqual(@as(u32, 1), c.n_tables);
    try std.testing.expectEqual(@as(u32, 5), c.n_fns); // step hop wide init update
}

// ---------------- the sparse plane (direct contract pins) ----------------

test "tbl: tblWideInsert keeps the plane sorted and rejects dups by replace" {
    c.tblWideReset();
    // out-of-order inserts land sorted
    try std.testing.expect(c.tblWideInsert(0, 1000, 7));
    try std.testing.expect(c.tblWideInsert(0, 300, 3));
    try std.testing.expect(c.tblWideInsert(0, 65535, 9));
    try std.testing.expectEqual(@as(u16, 3), c.tbl_wide_n[0]);
    try std.testing.expectEqual(@as(u16, 300), c.tbl_wide_keys[0][0]);
    try std.testing.expectEqual(@as(u16, 1000), c.tbl_wide_keys[0][1]);
    try std.testing.expectEqual(@as(u16, 65535), c.tbl_wide_keys[0][2]);
    // lookup hits every key, misses the gaps
    try std.testing.expectEqual(@as(u16, 3), c.tblWideLookup(0, 300));
    try std.testing.expectEqual(@as(u16, 7), c.tblWideLookup(0, 1000));
    try std.testing.expectEqual(@as(u16, 9), c.tblWideLookup(0, 65535));
    try std.testing.expectEqual(c.TBL_MISS, c.tblWideLookup(0, 400));
    try std.testing.expectEqual(c.TBL_MISS, c.tblWideLookup(0, 0)); // narrow never rides the plane
    // replace in place: same key, new fn, count unchanged
    try std.testing.expect(c.tblWideInsert(0, 1000, 5));
    try std.testing.expectEqual(@as(u16, 3), c.tbl_wide_n[0]);
    try std.testing.expectEqual(@as(u16, 5), c.tblWideLookup(0, 1000));
    // the sentinel survives a reset
    c.tblWideReset();
    try std.testing.expectEqual(@as(u16, 0), c.tbl_wide_n[0]);
    try std.testing.expectEqual(c.TBL_MISS, c.tblWideLookup(0, 300));
}

// ---------------- the engine dispatch cycle (the real handler) ----------------

test "tbl: the 7-phase cycle — legacy, overflow, wide, miss, and the counts" {
    const blob = try loadFixture();
    const rc = engine.init(blob);
    try std.testing.expectEqual(@as(i32, c.ERR_OK), rc);

    // global declaration order: 0=fired 1=hits 2=phases (all u16)
    const gl = struct {
        fn rd(tf: u32) u32 {
            return @as(u32, @intCast(ent.globalLoad(tf)));
        }
    };
    // where the fn indexes landed: table entries reference fns by index;
    // read them back through the engine's own two planes
    var fn_of: [4]u16 = undefined; // key 0, key 255, key 300, key 65535
    _ = lilaTblGet(0, 0, &fn_of[0]);
    _ = lilaTblGet(0, 255, &fn_of[1]);
    _ = lilaTblGet(0, 300, &fn_of[2]);
    _ = lilaTblGet(0, 65535, &fn_of[3]);
    // step and hop are DISTINCT fns (the narrow paths) and the three wide
    // keys share ONE fn
    try std.testing.expect(fn_of[0] != fn_of[1]);
    try std.testing.expectEqual(fn_of[2], fn_of[3]);
    // the unmapped wide key reads the sentinel
    var unmapped: u16 = 0;
    _ = lilaTblGet(0, 400, &unmapped);
    try std.testing.expectEqual(c.TBL_MISS, unmapped);

    // 70 frames = 10 full cycles: fired +4/cycle (0->step 1, 255->hop 2,
    // 250->step 1), hits +3/cycle (300, 65535, 500 -> wide)
    var f: u32 = 0;
    while (f < 70) : (f += 1) engine.frame();
    try std.testing.expectEqual(@as(u32, 40), gl.rd(0)); // fired
    try std.testing.expectEqual(@as(u32, 30), gl.rd(1)); // hits
    // the WIDE miss law: 10 skipped dispatches on key 400, counted
    try std.testing.expectEqual(@as(u32, 10), c.tbl_miss_total);
    // the miss diagnostic is host-readable
    try std.testing.expectEqual(c.tbl_miss_total, lilaTblMisses());
}

// ---------------- the host surface (runtime-resizable) ----------------

// thin local bindings so the suite exercises the EXPORTED entry points
// through the same path a host dlopen's (the .so's symbols); the direct
// c.* reads above are the same functions in-process.
const lila_c = @import("lila_c.zig");
fn lilaTblGet(table: u16, key: u16, out: *u16) i32 {
    return lila_c.lila_table_get(table, key, @ptrCast(out));
}
fn lilaTblSet(table: u16, key: u16, fi: u16) i32 {
    return lila_c.lila_table_set(table, key, fi);
}
fn lilaTblMisses() u32 {
    return lila_c.lila_table_misses();
}
fn lilaTblCount() u32 {
    return lila_c.lila_table_count();
}

test "tbl: the host surface — get, rebind, grow, and the red lines" {
    const blob = try loadFixture();
    const rc = engine.init(blob);
    try std.testing.expectEqual(@as(i32, c.ERR_OK), rc);
    try std.testing.expectEqual(@as(u32, 1), lilaTblCount());

    var step_fn: u16 = 0;
    var wide_fn: u16 = 0;
    var hop_fn: u16 = 0;
    _ = lilaTblGet(0, 0, &step_fn); // even narrow key -> step
    _ = lilaTblGet(0, 255, &hop_fn); // odd narrow key -> hop
    _ = lilaTblGet(0, 300, &wide_fn);
    try std.testing.expect(step_fn != wide_fn);
    try std.testing.expect(hop_fn != wide_fn);

    // RED LINE 1: a table index past the cart's count refuses (-6)
    try std.testing.expectEqual(@as(i32, -6), lilaTblGet(1, 0, &step_fn));
    try std.testing.expectEqual(@as(i32, -6), lilaTblSet(1, 0, 0));
    // RED LINE 2: a fn index past the cart's fn count refuses (-8) —
    // a mapping may only target THIS cart's fns
    try std.testing.expectEqual(@as(i32, -8), lilaTblSet(0, 0, 9999));
    // RED LINE 3: table 0 is real; these succeed
    try std.testing.expectEqual(@as(i32, 0), lilaTblSet(0, 0, wide_fn));

    // REBIND visible through get AND through a dispatch: run 1 frame on
    // phase 0 (key 0, now wide_fn) — hits must grow, fired must not.
    const gl = struct {
        fn rd(tf: u32) u32 {
            return @as(u32, @intCast(ent.globalLoad(tf)));
        }
    };
    const fired0 = gl.rd(0);
    const hits0 = gl.rd(1);
    engine.frame(); // ph0: key 0 -> wide_fn now
    try std.testing.expectEqual(fired0, gl.rd(0)); // step did NOT run
    try std.testing.expectEqual(hits0 + 1, gl.rd(1)); // wide ran

    // GROW: a wide key the cart never mapped, added by the host, dispatches
    // on the next call that uses it. Rebind key 300's fn onto 400 (a NEW
    // key in the plane) then walk phases 2..3: ph2 (300) and ph3 (400)
    // BOTH hit the wide fn now — no more miss.
    const misses0 = lilaTblMisses();
    try std.testing.expectEqual(@as(i32, 0), lilaTblSet(0, 400, wide_fn));
    var grown: u16 = 0;
    _ = lilaTblGet(0, 400, &grown);
    try std.testing.expectEqual(wide_fn, grown);
    var f: u32 = 0;
    while (f < 5) : (f += 1) engine.frame(); // ph1..ph5 (ph6 lands on 500)
    try std.testing.expectEqual(misses0, lilaTblMisses()); // ph3's 400 now HITS

    // RELOAD resets both planes: the rebind (key 0 -> wide) and the grown
    // key (400) are gone; the miss counter clears; the baked mapping is
    // exactly what the cart said.
    try std.testing.expectEqual(@as(i32, c.ERR_OK), engine.init(blob));
    var k0: u16 = 0;
    var k400: u16 = 0;
    _ = lilaTblGet(0, 0, &k0);
    _ = lilaTblGet(0, 400, &k400);
    try std.testing.expectEqual(step_fn, k0); // the rebind is gone
    try std.testing.expectEqual(c.TBL_MISS, k400); // the growth is gone
    try std.testing.expectEqual(@as(u32, 0), lilaTblMisses());
}

// ---------------- determinism (the hash chain) ----------------

test "tbl: a wide-dispatch cart is deterministic across fresh sequences" {
    const blob = try loadFixture();
    // sequence 1
    try std.testing.expectEqual(@as(i32, c.ERR_OK), engine.init(blob));
    var f: u32 = 0;
    while (f < 70) : (f += 1) engine.frame();
    const h1 = timetravel.stateHash(70);
    // sequence 2: fresh init, same run
    try std.testing.expectEqual(@as(i32, c.ERR_OK), engine.init(blob));
    f = 0;
    while (f < 70) : (f += 1) engine.frame();
    const h2 = timetravel.stateHash(70);
    try std.testing.expectEqual(h1, h2);
    // and the host-grown plane keeps two identical host sequences
    // bit-identical: same sets, same frames, same hash
    try std.testing.expectEqual(@as(i32, c.ERR_OK), engine.init(blob));
    var wide_fn: u16 = 0;
    _ = lilaTblGet(0, 300, &wide_fn);
    _ = lilaTblSet(0, 777, wide_fn); // same growth in both sequences
    f = 0;
    while (f < 21) : (f += 1) engine.frame();
    const h3 = timetravel.stateHash(21);
    try std.testing.expectEqual(@as(i32, c.ERR_OK), engine.init(blob));
    _ = lilaTblGet(0, 300, &wide_fn);
    _ = lilaTblSet(0, 777, wide_fn);
    f = 0;
    while (f < 21) : (f += 1) engine.frame();
    try std.testing.expectEqual(h3, timetravel.stateHash(21));
}

// ---------------- the stale-plane reload find (this rung's recon) ----------------

test "tbl: a reload does not inherit the previous cart's dispatch" {
    // The hazard (pre-v55): the loader wrote ONLY the new cart's mapped
    // keys; cart A's entries survived in the direct-map. Build the exact
    // shape in-process: load the fixture (maps keys 0..255 etc.), REBIND
    // a key through the host surface (stands in for "a previous cart
    // wrote it"), reload, and prove the plane is the cart's own.
    const blob = try loadFixture();
    try std.testing.expectEqual(@as(i32, c.ERR_OK), engine.init(blob));
    var wide_fn: u16 = 0;
    _ = lilaTblGet(0, 300, &wide_fn);
    // a slot the cart maps to step, now carrying a stale fn
    try std.testing.expectEqual(@as(i32, 0), lilaTblSet(0, 7, wide_fn));
    var k7: u16 = 0;
    _ = lilaTblGet(0, 7, &k7);
    try std.testing.expectEqual(wide_fn, k7);
    // reload: the stale entry is gone — key 7 is the cart's baked fn again
    try std.testing.expectEqual(@as(i32, c.ERR_OK), engine.init(blob));
    var hop_fn2: u16 = 0;
    _ = lilaTblGet(0, 255, &hop_fn2); // odd narrow key -> hop (same fn as key 7)
    _ = lilaTblGet(0, 7, &k7);
    try std.testing.expectEqual(hop_fn2, k7); // 7 is odd -> hop, the baked map (not the stale wide_fn)
    // and the direct-map slots the cart does NOT use are zero (the
    // narrow miss law's substrate): table 1 has no entries this cart —
    // the API refuses the read (red line 1), so read the plane itself.
    // The reload memset cleaned the whole [TABLES, SCENES) range, not
    // just this cart's mapped slots — the stale-plane fix's own law.
    try std.testing.expectEqual(@as(u16, 0),
        c.rd16(c.ADDR_TABLES + 1 * c.TABLE_STRIDE + 100 * 2));
    try std.testing.expectEqual(@as(u16, 0),
        c.rd16(c.ADDR_TABLES + 7 * c.TABLE_STRIDE + 255 * 2)); // the last table's last slot
}
