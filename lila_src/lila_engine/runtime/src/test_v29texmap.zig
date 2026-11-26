//! test_v29texmap — the v29 texture mapping plane's invariants.
//!
//! THE CLAIM PINNED HERE (the v23 pointer-overlay doctrine, applied to
//! FORGE's atlas decisions): the engine can store render-interpretation
//! metadata (sprite -> atlas rect) without it ever becoming simulation
//! state. Concretely:
//!   1. HASH-INERT: installing rects cannot move the state hash chain —
//!      the same cart run with and without installs is link-for-link
//!      identical. (The plane lives outside c.mem; stateHash cannot see
//!      it. If a future refactor moves the plane into the image, this
//!      fails.)
//!   2. SNAPSHOT/RESTORE-INERT: full snapshots are byte-identical with
//!      and without installs, and a restore neither wipes nor alters the
//!      mapping (it is cartridge identity, not timeline state — you do
//!      not roll back the television).
//!   3. CART-LOAD RESET: a fresh cart load clears the plane (sprite ids
//!      are cart-local; a stale mapping onto a new cart would be a
//!      silent content bug).
//!   4. CONTRACT: install/read round-trip; overwrite allowed (re-forge);
//!      bad ids rejected; count reflects installs, not reads.
//!   5. INSTALL-BLIND RENDER PATH: the CPU render path never consults
//!      the plane — the stream bytes AND the v27 draw-list instances are
//!      identical with and without installs on the REAL fixture cart
//!      (installs land on sprites the game draws every frame).

const std = @import("std");
const testing = std.testing;
const c = @import("core.zig");
const texmap = @import("texmap.zig");
const engine = @import("engine.zig");
const render = @import("render.zig");
const drawlist = @import("drawlist.zig");
const tt = @import("timetravel.zig");

const FIXTURE = @embedFile("test_v27_fixture.libyte"); // voidrunner copy

test "v29 texmap: install/read/overwrite/reject contract" {
    texmap.reset();
    try testing.expectEqual(@as(u32, 0), texmap.count());
    // bad id rejected (>= MAX_SPRITES), nothing installed
    try testing.expectEqual(@as(i32, -1), texmap.install(@intCast(c.MAX_SPRITES), 1, 2, 3, 4));
    try testing.expectEqual(@as(u32, 0), texmap.count());
    // install + read round-trip
    try testing.expectEqual(@as(i32, 0), texmap.install(0, 10, 20, 30, 40));
    try testing.expectEqual(@as(u32, 1), texmap.count());
    const r = texmap.rect(0).?;
    try testing.expectEqual(@as(u16, 10), r.x);
    try testing.expectEqual(@as(u16, 20), r.y);
    try testing.expectEqual(@as(u16, 30), r.w);
    try testing.expectEqual(@as(u16, 40), r.h);
    // uninstalled sprite reads null, not garbage
    try testing.expect(texmap.rect(1) == null);
    try testing.expect(texmap.rect(9999) == null);
    // overwrite (re-forge): count unchanged, new value lands
    try testing.expectEqual(@as(i32, 0), texmap.install(0, 11, 21, 31, 41));
    try testing.expectEqual(@as(u32, 1), texmap.count());
    try testing.expectEqual(@as(u16, 11), texmap.rect(0).?.x);
}

test "v29 texmap: cart load clears the plane (ids are cart-local)" {
    texmap.reset();
    _ = texmap.install(0, 1, 2, 3, 4);
    try testing.expectEqual(@as(u32, 1), texmap.count());
    try testing.expectEqual(@as(i32, 0), engine.init(FIXTURE));
    try testing.expectEqual(@as(u32, 0), texmap.count());
    try testing.expect(texmap.rect(0) == null);
}

test "v29 texmap: hash chain INERT to installs (the red line)" {
    const FRAMES: u32 = 64;
    // run A: no installs
    texmap.reset();
    try testing.expectEqual(@as(i32, 0), engine.init(FIXTURE));
    var h_a: [FRAMES]u64 = undefined;
    var f: u32 = 0;
    while (f < FRAMES) : (f += 1) {
        engine.frame();
        h_a[f] = tt.stateHash(f + 1);
    }
    // run B: SAME fresh init, installs BEFORE any frame (the boot
    // contract) — on sprites 0..7, which voidrunner DRAWS every frame
    try testing.expectEqual(@as(i32, 0), engine.init(FIXTURE));
    var i: u16 = 0;
    while (i < 8) : (i += 1) {
        _ = texmap.install(i, i * 8, 16, 64, 64);
    }
    try testing.expectEqual(@as(u32, 8), texmap.count());
    var h_b: [FRAMES]u64 = undefined;
    f = 0;
    while (f < FRAMES) : (f += 1) {
        engine.frame();
        h_b[f] = tt.stateHash(f + 1);
    }
    f = 0;
    while (f < FRAMES) : (f += 1) {
        try testing.expectEqual(h_a[f], h_b[f]);
    }
    // installs survived the run — inert, not silently dropped
    try testing.expectEqual(@as(u32, 8), texmap.count());
}

test "v29 texmap: snapshots byte-identical; restore keeps the mapping" {
    // Same sim state, DIFFERENT install sets -> identical snapshots.
    // (Comparing captures at different frames would differ legitimately:
    // the sim moved. The plane-inertness claim is same-frame, different
    // installs.)
    // run A: one rect installed
    texmap.reset();
    try testing.expectEqual(@as(i32, 0), engine.init(FIXTURE));
    _ = texmap.install(0, 5, 6, 7, 8);
    var f: u32 = 0;
    while (f < 10) : (f += 1) engine.frame();
    const snap_a = try tt.Snapshot.capture(testing.allocator, 10);
    defer testing.allocator.free(snap_a.mem);

    // run B: TWO rects (a superset), same frames, same capture point
    texmap.reset();
    try testing.expectEqual(@as(i32, 0), engine.init(FIXTURE));
    _ = texmap.install(0, 5, 6, 7, 8);
    _ = texmap.install(1, 100, 101, 102, 103);
    f = 0;
    while (f < 10) : (f += 1) engine.frame();
    const snap_b = try tt.Snapshot.capture(testing.allocator, 10);

    try testing.expectEqual(snap_a.mem.len, snap_b.mem.len);
    try testing.expectEqualSlices(u8, snap_a.mem, snap_b.mem);

    // restore does not wipe or alter the mapping (cartridge identity)
    snap_b.restore();
    try testing.expectEqual(@as(u16, 100), texmap.rect(1).?.x);
    try testing.expectEqual(@as(u16, 5), texmap.rect(0).?.x);
    try testing.expectEqual(@as(u32, 2), texmap.count());

    testing.allocator.free(snap_b.mem);
}

test "v29 texmap: the render path is install-blind (stream + draw-list)" {
    const FRAMES: u32 = 8;
    // run A: no installs — capture the stream + instance bytes per frame
    texmap.reset();
    try testing.expectEqual(@as(i32, 0), engine.init(FIXTURE));
    var stream_hashes: [FRAMES]u64 = undefined;
    var list_hashes: [FRAMES]u64 = undefined;
    var f: u32 = 0;
    while (f < FRAMES) : (f += 1) {
        engine.frame();
        const n = c.rd32(c.ADDR_STREAM);
        var hs = std.hash.Wyhash.init(0);
        hs.update(c.mem[c.ADDR_STREAM + 4 ..][0 .. n * 14]);
        stream_hashes[f] = hs.final();
        const ni = drawlist.count();
        var hl = std.hash.Wyhash.init(0);
        hl.update(std.mem.sliceAsBytes(drawlist.rawPtr()[0..ni]));
        list_hashes[f] = hl.final();
    }
    // run B: installs on the game's own sprites (0..7 draw every frame) —
    // stream AND draw-list must be byte-identical: the stream of record
    // and the v27 capture never consult the plane
    try testing.expectEqual(@as(i32, 0), engine.init(FIXTURE));
    var i: u16 = 0;
    while (i < 8) : (i += 1) {
        _ = texmap.install(i, i, i, 32, 32);
    }
    f = 0;
    while (f < FRAMES) : (f += 1) {
        engine.frame();
        const n = c.rd32(c.ADDR_STREAM);
        var hs = std.hash.Wyhash.init(0);
        hs.update(c.mem[c.ADDR_STREAM + 4 ..][0 .. n * 14]);
        try testing.expectEqual(stream_hashes[f], hs.final());
        const ni = drawlist.count();
        var hl = std.hash.Wyhash.init(0);
        hl.update(std.mem.sliceAsBytes(drawlist.rawPtr()[0..ni]));
        try testing.expectEqual(list_hashes[f], hl.final());
        // and the vert counts must have MOVEd (the frames run live) —
        // this is not "nothing drew", it is "identical draws"
        try testing.expect(n > 0);
    }
}

// keep the render import honest if the file is compiled standalone
comptime {
    _ = render;
}
