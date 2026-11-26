//! runtime/src/test_loc.zig — v56 the loc-ready text table (P26.4 rung 4,
//! the LAST audit item: "The Phase 24 string plane matures into a loc-ready
//! text table keyed by handle").
//!
//! The fixture (test_loc_fixture.lila, wire v16) declares THREE texts and
//! locale variants: locale 1 overrides both DRAWN handles (#score, #over);
//! locale 2 overrides only #score (#over falls back); locale 3 overrides
//! ONLY #tip — a handle the fixture never draws. So:
//!   - chains at locales 0/1/2 are three DISTINCT deterministic values
//!     (the drawn string moves the hashed vertex stream), and
//!   - the chain at locale 3 EQUALS locale 0's — the fallback law pinned
//!     by hash equality (every handle resolves at every locale).
//!
//! Regenerate the fixture with:
//!   ../../compiler/target/release/lilac build test_loc_fixture.lila \
//!       -o test_loc_fixture.libyte

const std = @import("std");
const c = @import("core.zig");
const engine = @import("engine.zig");
const tt = @import("timetravel.zig");
const lila_c = @import("lila_c.zig");

fn loadFixture() ![]const u8 {
    return @embedFile("test_loc_fixture.libyte");
}

fn setLoc(l: u8) i32 {
    return lila_c.lila_loc_set(l);
}

// ---------------- the wire shape ----------------

test "loc: the fixture is wire v16 with flags bit 8 set, four locales" {
    const blob = try loadFixture();
    try std.testing.expect(blob.len > 8);
    try std.testing.expectEqual(@as(u16, 16), std.mem.readInt(u16, blob[4..6], .little));
    const flags = std.mem.readInt(u16, blob[6..8], .little);
    try std.testing.expect((flags & 256) != 0); // the locale trailer marker
    try std.testing.expect((flags & 128) == 0); // no wide dispatch on this cart
    const rc = engine.init(blob);
    try std.testing.expectEqual(@as(i32, c.ERR_OK), rc);
    try std.testing.expectEqual(@as(u32, 3), c.n_texts); // score over tip
    try std.testing.expectEqual(@as(u32, 4), c.n_locales); // 0 1 2 3
    try std.testing.expectEqual(@as(u32, 0), c.loc_active); // every load starts at 0
}

// ---------------- the module-side plane (direct contract pins) ----------------

test "loc: the plane rows — overrides filled, holes zero, locale 0 empty" {
    const blob = try loadFixture();
    try std.testing.expectEqual(@as(i32, c.ERR_OK), engine.init(blob));
    // locale 1: score = "PUNKTE", over = "ENDE"
    try std.testing.expectEqualSlices(u8, &[_]u8{6} ++ "PUNKTE", c.loc_texts[1][0][0..7]);
    try std.testing.expectEqualSlices(u8, &[_]u8{4} ++ "ENDE", c.loc_texts[1][1][0..5]);
    // locale 2: score = "POINTS"; over is the FALLBACK HOLE (all zero)
    try std.testing.expectEqualSlices(u8, &[_]u8{6} ++ "POINTS", c.loc_texts[2][0][0..7]);
    var zero_row: [c.TEXT_STRIDE]u8 = [_]u8{0} ** c.TEXT_STRIDE;
    try std.testing.expectEqualSlices(u8, &zero_row, &c.loc_texts[2][1]);
    // locale 3: tip = "TIPP" (never drawn); score and over are holes
    try std.testing.expectEqualSlices(u8, &[_]u8{4} ++ "TIPP", c.loc_texts[3][2][0..5]);
    try std.testing.expectEqualSlices(u8, &zero_row, &c.loc_texts[3][0]);
    // locale 0 NEVER rides the plane — locale 0 IS the texts section
    try std.testing.expectEqualSlices(u8, &zero_row, &c.loc_texts[0][0]);
    // the locale-0 materialization lives in c.mem, rows unchanged
    try std.testing.expectEqualSlices(u8, &[_]u8{5} ++ "SCORE", c.mem[c.ADDR_TEXTS..][0..6]);
    try std.testing.expectEqualSlices(u8, &[_]u8{9} ++ "GAME OVER", c.mem[c.ADDR_TEXTS + c.TEXT_STRIDE ..][0..10]);
}

// ---------------- the hash laws ----------------

fn chainAt(l: u8, frames: u32) u64 {
    const blob = loadFixture() catch unreachable;
    const rc = engine.init(blob);
    std.debug.assert(rc == c.ERR_OK);
    std.debug.assert(setLoc(l) == 0);
    var f: u32 = 0;
    while (f < frames) : (f += 1) engine.frame();
    return tt.stateHash(frames - 1);
}

test "loc: three distinct chains, each deterministic — and the fallback pin" {
    // The three DRAWN locales carry three distinct chains...
    const h0 = chainAt(0, 30);
    const h1 = chainAt(1, 30);
    const h2 = chainAt(2, 30);
    try std.testing.expect(h0 != h1);
    try std.testing.expect(h0 != h2);
    try std.testing.expect(h1 != h2);
    // ...each one a pure function of (cart, locale, frames) — the same
    // sequence twice reproduces the same chain bit for bit.
    try std.testing.expectEqual(h0, chainAt(0, 30));
    try std.testing.expectEqual(h1, chainAt(1, 30));
    // THE FALLBACK LAW, pinned by hash equality: locale 3 overrides only
    // #tip, which the fixture never draws — every drawn handle falls back
    // to its locale-0 string, so the whole chain equals locale 0's.
    try std.testing.expectEqual(h0, chainAt(3, 30));
}

test "loc: the switch itself writes NOTHING into c.mem — hash frozen pre-draw" {
    // The presentation-only doctrine: loc_active is module state. Before
    // any frame has drawn, switching locales cannot move the state hash —
    // not through the texts region, not through anything.
    const blob = try loadFixture();
    try std.testing.expectEqual(@as(i32, c.ERR_OK), engine.init(blob));
    const h_before = tt.stateHash(0);
    try std.testing.expectEqual(@as(i32, 0), setLoc(2));
    try std.testing.expectEqual(h_before, tt.stateHash(0));
    // and the texts REGION is byte-frozen across any number of switches
    var gold: [c.MAX_TEXTS * c.TEXT_STRIDE]u8 = undefined;
    @memcpy(&gold, c.mem[c.ADDR_TEXTS .. c.ADDR_TEXTS + c.MAX_TEXTS * c.TEXT_STRIDE]);
    var l: u8 = 0;
    while (l < 4) : (l += 1) {
        _ = setLoc(l);
        try std.testing.expectEqualSlices(u8, &gold, c.mem[c.ADDR_TEXTS .. c.ADDR_TEXTS + c.MAX_TEXTS * c.TEXT_STRIDE]);
    }
    // snapshots exclude the plane entirely (module state): the image is
    // byte-identical no matter which locale is active pre-draw
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(i32, 0), setLoc(0));
    const snap0 = try tt.Snapshot.capture(alloc, 0);
    defer alloc.free(snap0.mem);
    const img0 = try tt.serialize(alloc, snap0);
    defer alloc.free(img0);
    try std.testing.expectEqual(@as(i32, 0), setLoc(3));
    const snap3 = try tt.Snapshot.capture(alloc, 0);
    defer alloc.free(snap3.mem);
    const img3 = try tt.serialize(alloc, snap3);
    defer alloc.free(img3);
    try std.testing.expectEqualSlices(u8, img0, img3);
}

// ---------------- the host surface ----------------

test "loc: the surface — count, get, set, the red line, the reload reset" {
    const blob = try loadFixture();
    try std.testing.expectEqual(@as(i32, c.ERR_OK), engine.init(blob));
    try std.testing.expectEqual(@as(u32, 4), lila_c.lila_loc_count());
    try std.testing.expectEqual(@as(u32, 0), lila_c.lila_loc_get());
    try std.testing.expectEqual(@as(i32, 0), setLoc(2));
    try std.testing.expectEqual(@as(u32, 2), lila_c.lila_loc_get());
    // the typed red line: locale 4 is not this cart's (ids 0..3)
    try std.testing.expectEqual(@as(i32, c.ERR_BAD_HEADER), setLoc(4));
    try std.testing.expectEqual(@as(u32, 2), lila_c.lila_loc_get()); // rejected set is a no-op
    try std.testing.expectEqual(@as(i32, 0), setLoc(0));
    // a reload resets the selection
    try std.testing.expectEqual(@as(i32, 0), setLoc(1));
    try std.testing.expectEqual(@as(i32, c.ERR_OK), engine.init(blob));
    try std.testing.expectEqual(@as(u32, 0), lila_c.lila_loc_get());
    // a FAILED load leaves no selectable locale at all
    const bad = try std.testing.allocator.dupe(u8, blob);
    defer std.testing.allocator.free(bad);
    @constCast(bad)[4] = 17; // one past the v16 ceiling -> ERR_VERSION
    try std.testing.expectEqual(@as(i32, c.ERR_VERSION), engine.init(bad));
    try std.testing.expectEqual(@as(u32, 0), c.n_locales);
    try std.testing.expectEqual(@as(i32, c.ERR_BAD_HEADER), setLoc(0)); // nothing is selectable
}

// ---------------- the reload does not inherit the previous cart's plane ----------------

test "loc: a reload wipes the previous cart's variants (the stale-plane law)" {
    const blob = try loadFixture();
    try std.testing.expectEqual(@as(i32, c.ERR_OK), engine.init(blob));
    try std.testing.expectEqual(@as(i32, 0), setLoc(1));
    try std.testing.expect(c.loc_texts[1][0][0] != 0); // PUNKTE is live
    // reload a cart with NO trailer: an existing committed fixture
    // (test_v17_fixture.libyte predates v56 by 39 versions — no variants)
    const plain = @embedFile("test_v17_fixture.libyte");
    try std.testing.expectEqual(@as(i32, c.ERR_OK), engine.init(plain));
    try std.testing.expectEqual(@as(u32, 1), c.n_locales); // locale 0 only
    // the plane is EMPTY: a stale "PUNKTE" would silently override the
    // new cart's draw (the v29 texmap / v55 stale-dispatch class)
    var l: u32 = 0;
    while (l < c.MAX_LOCALES) : (l += 1) {
        var t: u32 = 0;
        while (t < c.MAX_TEXTS) : (t += 1) {
            try std.testing.expectEqual(@as(u8, 0), c.loc_texts[l][t][0]);
        }
    }
    // and locale 1 is no longer selectable on THIS cart
    try std.testing.expectEqual(@as(i32, c.ERR_BAD_HEADER), setLoc(1));
}

// ---------------- the tamper floor (single-byte edits, in-process) ----------------

test "loc: the tamper floor — ver 16 <=> bit 8, both directions + the ceiling" {
    const blob = try loadFixture();
    const alloc = std.testing.allocator;
    const tamper = struct {
        fn run(alloc_p: std.mem.Allocator, base: []const u8, at_ver: u8, and_bit8: bool) i32 {
            const t = alloc_p.dupe(u8, base) catch unreachable;
            defer alloc_p.free(t);
            @constCast(t)[4] = at_ver;
            if (!and_bit8) @constCast(t)[7] &= 0xFE;
            return engine.init(t);
        }
    };
    // one past the v16 ceiling
    try std.testing.expectEqual(@as(i32, c.ERR_VERSION), tamper.run(alloc, blob, 17, true));
    // v16 with bit 8 cleared: the header lies — no trailer follows
    try std.testing.expectEqual(@as(i32, c.ERR_BAD_HEADER), tamper.run(alloc, blob, 16, false));
    // bit 8 SET on a v15 header: the bit claims a trailer the layout
    // cannot carry — and this cart has no bit 7, so the widened v55 floor
    // (ver == 15 with bit 7 clear) fires FIRST, same code, same class:
    // a tampered-down header is a lie either way, never a silent drop
    try std.testing.expectEqual(@as(i32, c.ERR_BAD_HEADER), tamper.run(alloc, blob, 15, true));
    // the full tamper-down (ver 15 + bit 8 cleared): with bit 7 clear and
    // ver == 15, the widened v55 floor fires — the trailer's orphan bytes
    // never even reach the stream. LOUD, never the variants silently
    // vanishing (which would strand every locale-1+ draw on the default)
    try std.testing.expectEqual(@as(i32, c.ERR_BAD_HEADER), tamper.run(alloc, blob, 15, false));
}
