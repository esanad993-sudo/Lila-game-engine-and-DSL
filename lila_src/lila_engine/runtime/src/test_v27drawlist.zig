//! test_v27drawlist — the P25 draw-list content contract.
//!
//! THE ONE CONTRACT: the 20-byte instance record is a LOSSLESS encoding of
//! the nv*14 stream bytes the same draw emitted. Wherever a sprite draw
//! happened, drawlist.expandInstance must reproduce its stream slice
//! byte-for-byte; wherever a draw did NOT happen (budget miss, empty sprite,
//! out-of-range sprite), no instance may exist. The expansion here is an
//! INDEPENDENT re-implementation of render.drawSprite's transform — the two
//! implementations agreeing is the differential; if either side's math ever
//! drifts, this suite is what catches it.
//!
//! Covered:
//!   1. the record's fields are the draw's bit-exact inputs (the camera +
//!      shake bake checked against hand-computed algebra)
//!   2. expansion == stream slice across a transform matrix: rotations,
//!      sub-unit/super-unit/negative scales, extreme world coords (the
//!      low-16 truncation wrap), per-channel color modulates, >4-vert sprites
//!   3. MID-FRAME camera changes and shake bake PER INSTANCE (why the bake
//!      happens at capture time, not as a per-frame uniform)
//!   4. interleaved non-sprite verts (text/starfield-shaped) are skipped;
//!      sprite draws match in order, monotonically
//!   5. batches: first-appearance order, stable within, counts sum,
//!      token = the sprite's first vert token
//!   6. budget semantics: a vert-budget-missed draw produces NO instance
//!      (the list never claims a draw the oracle dropped — and
//!      dropped_frame stays 0 because the STREAM is equally missing it);
//!      an instance-budget miss sets dropped_frame (host must fall back)
//!   7. Snapshot.restore invalidates the capture (post-restore reads
//!      cannot serve pre-restore draws)
//!   8. error contracts: bad index / small cap / empty sprite / bad sprite
//!   9. the real-cart integration: voidrunner's stream (starfield + text
//!      interleaved with game draws) matched by every instance, the list
//!      byte-deterministic across fresh inits, and the hash chain
//!      INVARIANT to whether the host read the list at all.

const std = @import("std");
const c = @import("core.zig");
const render = @import("render.zig");
const drawlist = @import("drawlist.zig");
const engine = @import("engine.zig");
const tt = @import("timetravel.zig");

// ---------------- install (direct engine state, no cart) ----------------

/// Four sprites:
///   0: 4-vert quad, per-vert colors, token 0
///   1: 6-vert hex, distinct per-vert rgba + uv, token 1 (additive)
///   2: 1-vert dot, token 7
///   3: nv == 0 (not a draw)
fn installSprites() void {
    @memset(c.mem[0..c.MEM_SIZE], 0);
    c.invalidateHashAll(); // raw memset is invisible to write tracking
    c.n_sprites = 4;
    c.n_entities = 0;
    c.n_pools = 0;
    c.n_arrs = 0;
    c.n_fsms = 0;
    c.game_w = 512;
    c.game_h = 512;
    c.stream_drop_total = 0;
    drawlist.dropped_total = 0;
    render.streamReset(); // zeroes the stream count AND the instance list

    // sprite 0 — quad
    c.wr16(c.ADDR_SPRITES + 0 * c.SPRITE_STRIDE, 4);
    putVert(0, 0, -8, -8, 0, 0, 0xFFFFFFFF, 0);
    putVert(0, 1, 8, -8, 31, 0, 0x80FF4000, 0);
    putVert(0, 2, 8, 8, 31, 31, 0x0040FF80, 0);
    putVert(0, 3, -8, 8, 0, 31, 0x7F7F7F7F, 0);
    // sprite 1 — hex, token 1
    c.wr16(c.ADDR_SPRITES + 1 * c.SPRITE_STRIDE, 6);
    putVert(1, 0, -10, 0, 3, 7, 0xFFFFFFFF, 1);
    putVert(1, 1, -5, -9, 9, 2, 0x80402010, 1);
    putVert(1, 2, 5, -9, 14, 1, 0xFF00FF00, 1);
    putVert(1, 3, 10, 0, 20, 5, 0x10203040, 1);
    putVert(1, 4, 5, 9, 25, 0, 0x0F0F0F0F, 1);
    putVert(1, 5, -5, 9, 30, 30, 0xFEDCBA98, 1);
    // sprite 2 — 1-vert dot, token 7
    c.wr16(c.ADDR_SPRITES + 2 * c.SPRITE_STRIDE, 1);
    putVert(2, 0, -1, -1, 0, 0, 0xFFFFFF80, 7);
    // sprite 3 — empty
    c.wr16(c.ADDR_SPRITES + 3 * c.SPRITE_STRIDE, 0);
}

fn putVert(spr: u32, i: u32, px: i16, py: i16, u: u16, v: u16, rgba: u32, tok: u16) void {
    const vd = c.ADDR_SPRITES + spr * c.SPRITE_STRIDE + 2 + i * 14;
    c.wr16(vd, @bitCast(px));
    c.wr16(vd + 2, @bitCast(py));
    c.wr16(vd + 4, u);
    c.wr16(vd + 6, v);
    c.wr32(vd + 8, rgba);
    c.wr16(vd + 12, tok);
}

fn setCam(xpx: i32, ypx: i32) void {
    c.wr32(c.ADDR_CAM_X, @bitCast(xpx << 8));
    c.wr32(c.ADDR_CAM_Y, @bitCast(ypx << 8));
}

fn setFrame(f: u32) void {
    c.wr32(c.ADDR_FRAME, f);
}

fn streamSlice(vert: u32) []const u8 {
    return c.mem[c.ADDR_STREAM + 4 + vert * 14 ..][0..14];
}

/// Monotonic in-stream cursor: each expansion must appear CONTIGUOUSLY at
/// some position >= cursor. Verts belonging to no instance (text,
/// starfield, raw appends) are skipped by the scan. Stateful so each draw
/// can be expanded into ONE shared scratch buffer and matched immediately —
/// no per-draw heap, no slice aliasing.
const StreamCursor = struct {
    pos: u32 = 0,
    matched_verts: u32 = 0,

    fn match(self: *StreamCursor, exp: []const u8) !void {
        const n = c.rd32(c.ADDR_STREAM);
        const nv: u32 = @intCast(exp.len / 14);
        var p = self.pos;
        while (p < n) : (p += 1) {
            if (std.mem.eql(u8, streamSlice(p), exp[0..14])) break;
        }
        if (p + nv > n) {
            std.debug.print("no match: cursor={d} scan-end={d} n={d} nv={d}\n", .{ self.pos, p, n, nv });
            return error.NoMatch;
        }
        var k: u32 = 0;
        while (k < nv) : (k += 1) {
            if (!std.mem.eql(u8, streamSlice(p + k), exp[k * 14 ..][0..14])) {
                std.debug.print("vert mismatch at stream pos {d}+{d}\n", .{ p, k });
                return error.VertMismatch;
            }
        }
        self.pos = p + nv;
        self.matched_verts += nv;
    }
};

test "record fields are the draw's bit-exact inputs (camera/shake bake)" {
    installSprites();
    setCam(10, -20);
    c.wr32(c.ADDR_SHAKE, 5);
    setFrame(7);
    const x: i32 = 400 * 256;
    const y: i32 = -300 * 256;
    const rot: i32 = 1024;
    const scale: i32 = 600;
    const rgba: u32 = 0x80808080;
    render.drawSprite(0, x, y, rot, scale, rgba);
    try std.testing.expectEqual(@as(u32, 1), drawlist.count());
    // the same deterministic shake + camera the engine used
    const so = render.shakeOffset();
    const cam = c.camPx();
    const inst = drawlist.rawPtr()[0];
    const cx8: i64 = (@as(i64, cam.x) - @as(i64, so.dx)) << 8;
    const cy8: i64 = (@as(i64, cam.y) - @as(i64, so.dy)) << 8;
    try std.testing.expectEqual(@as(i32, @truncate(@as(i64, x) -% cx8)), inst.bx);
    try std.testing.expectEqual(@as(i32, @truncate(@as(i64, y) -% cy8)), inst.by);
    try std.testing.expectEqual(scale, inst.scale);
    try std.testing.expectEqual(rgba, inst.rgba);
    try std.testing.expectEqual(@as(u16, 0), inst.sprite);
    try std.testing.expectEqual(@as(i16, @truncate(rot)), inst.rot);
}

test "expansion == stream bytes across the transform matrix" {
    installSprites();
    const rots = [_]i32{ 0, 1, 1024, 3000, -5, 4095, 2048 };
    const scales = [_]i32{ 256, 128, 600, 3, -256, 4096 };
    const rgbas = [_]u32{ 0xFFFFFFFF, 0x80808080, 0xFF00FF00, 0x00000000, 0x12345678 };
    const xs = [_]i32{ 0, 100 * 256, -77 * 256, 0x7FFFFF00, -0x40000000 };
    const ys = [_]i32{ 0, -50 * 256, 33 * 256, 0x7FFFFFF0, 511 * 256 };

    // deterministic LCG walk over the matrix — 240 draws
    var seed: u32 = 0xC0FFEE;
    const n_draws: u32 = 240;
    var buf: [c.MAX_SPR_VERTS * 14]u8 = undefined;
    var cur = StreamCursor{};
    var total_verts: u32 = 0;
    var d: u32 = 0;
    while (d < n_draws) : (d += 1) {
        seed = seed *% 1664525 +% 1013904223;
        const spr: u32 = @mod(seed >> 30, 3); // sprites 0..2
        const rot = rots[(seed >> 8) % rots.len];
        const scale = scales[(seed >> 13) % scales.len];
        const rgba = rgbas[(seed >> 3) % rgbas.len];
        const x = xs[(seed >> 17) % xs.len];
        const y = ys[(seed >> 21) % ys.len];
        const nv = c.rd16(c.ADDR_SPRITES + spr * c.SPRITE_STRIDE);
        render.drawSprite(spr, x, y, rot, scale, rgba);
        const m = drawlist.expandInstance(d, &buf);
        try std.testing.expectEqual(@as(usize, nv * 14), m);
        try cur.match(buf[0..m]);
        total_verts += nv;
    }
    try std.testing.expectEqual(n_draws, drawlist.count());
    try std.testing.expectEqual(total_verts, c.rd32(c.ADDR_STREAM));
    try std.testing.expectEqual(total_verts, cur.matched_verts); // pure sprite stream: every vert is a matched draw vert
    try std.testing.expectEqual(@as(u32, 0), drawlist.dropped_frame);
}

test "mid-frame camera change + shake bake PER INSTANCE" {
    installSprites();
    setFrame(42);
    c.wr32(c.ADDR_SHAKE, 9);
    setCam(100, 50);
    render.drawSprite(0, 0, 0, 0, 256, 0xFFFFFFFF);
    // the game moves the camera BETWEEN draws — the stream handles this
    // per-draw; the list must too (per-instance bake, not a frame uniform)
    setCam(-40, 300);
    render.drawSprite(0, 100 * 256, -20 * 256, 512, 128, 0x80808080);
    setCam(0x7FFFFF, -0x600000); // extreme camera: bake-wrap territory
    render.drawSprite(1, 200 * 256, 200 * 256, 3000, -256, 0xFF00FF00);
    try std.testing.expectEqual(@as(u32, 3), drawlist.count());
    var buf: [c.MAX_SPR_VERTS * 14]u8 = undefined;
    var cur = StreamCursor{};
    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        const m = drawlist.expandInstance(i, &buf);
        try std.testing.expect(m > 0);
        try cur.match(buf[0..m]);
    }
}

test "interleaved non-sprite verts are skipped, draws matched in order" {
    installSprites();
    render.drawSprite(0, 0, 0, 0, 256, 0xFFFFFFFF); // 4 verts
    render.appendVert(10, 10, 0, 0, 0xFFFFFFFF, 0); // "text"-shaped vert
    render.appendVert(11, 11, 0, 0, 0xFFFFFFFF, 0);
    render.drawSprite(1, 50 * 256, 50 * 256, 100, 300, 0x80808080); // 6 verts
    render.appendVert(12, 12, 0, 0, 0xFFFFFFFF, 1);
    render.drawSprite(0, -50 * 256, 20 * 256, 2048, 256, 0xFF00FF00); // 4 verts
    try std.testing.expectEqual(@as(u32, 4 + 1 + 1 + 6 + 1 + 4), c.rd32(c.ADDR_STREAM));
    try std.testing.expectEqual(@as(u32, 3), drawlist.count());
    var buf: [c.MAX_SPR_VERTS * 14]u8 = undefined;
    var cur = StreamCursor{};
    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        const m = drawlist.expandInstance(i, &buf);
        try std.testing.expect(m > 0);
        try cur.match(buf[0..m]);
    }
    try std.testing.expectEqual(@as(u32, 14), cur.matched_verts); // 3 raw verts skipped
}

test "batches: first-appearance order, stable within, counts, tokens" {
    installSprites();
    render.drawSprite(0, 0, 0, 0, 256, 0x11111111);
    render.drawSprite(1, 0, 0, 0, 256, 0x22222222);
    render.drawSprite(0, 1, 0, 0, 256, 0x33333333);
    render.drawSprite(0, 2, 0, 0, 256, 0x44444444);
    render.drawSprite(2, 3, 0, 0, 256, 0x55555555);
    try std.testing.expectEqual(@as(u32, 5), drawlist.count());
    try std.testing.expectEqual(@as(u32, 3), drawlist.batchCount());
    const b = drawlist.batchPtr();
    const s = drawlist.sortedPtr();
    // first-appearance (painter) order: sprite 0, then 1, then 2
    try std.testing.expectEqual(@as(u16, 0), b[0].sprite);
    try std.testing.expectEqual(@as(u32, 0), b[0].first);
    try std.testing.expectEqual(@as(u32, 3), b[0].count);
    try std.testing.expectEqual(@as(u16, 0), b[0].token); // sprite 0's first vert token
    try std.testing.expectEqual(@as(u16, 1), b[1].sprite);
    try std.testing.expectEqual(@as(u32, 3), b[1].first);
    try std.testing.expectEqual(@as(u32, 1), b[1].count);
    try std.testing.expectEqual(@as(u16, 1), b[1].token); // sprite 1 = the additive hex
    try std.testing.expectEqual(@as(u16, 2), b[2].sprite);
    try std.testing.expectEqual(@as(u32, 4), b[2].first);
    try std.testing.expectEqual(@as(u32, 1), b[2].count);
    try std.testing.expectEqual(@as(u16, 7), b[2].token); // sprite 2's first vert token
    // within-batch stability: draw order kept (rgba is the draw marker)
    try std.testing.expectEqual(@as(u32, 0x11111111), s[0].rgba);
    try std.testing.expectEqual(@as(u32, 0x33333333), s[1].rgba);
    try std.testing.expectEqual(@as(u32, 0x44444444), s[2].rgba);
    try std.testing.expectEqual(@as(u32, 0x22222222), s[3].rgba);
    try std.testing.expectEqual(@as(u32, 0x55555555), s[4].rgba);
    // the raw capture stays in DRAW order regardless of batching reads
    const raw = drawlist.rawPtr();
    try std.testing.expectEqual(@as(u32, 0x22222222), raw[1].rgba);
    try std.testing.expectEqual(@as(u32, 0x44444444), raw[3].rgba);
    try std.testing.expectEqual(@as(u32, 0x55555555), raw[4].rgba);
}

test "vert-budget miss drops the INSTANCE too (no lying draws)" {
    installSprites();
    // fill the stream to exactly MAX_VERTS - 4 with 4-vert quads
    const fits: u32 = (c.MAX_VERTS - 4) / 4;
    var i: u32 = 0;
    while (i < fits) : (i += 1) render.drawSprite(0, @intCast(i), 0, 0, 256, 0xFFFFFFFF);
    try std.testing.expectEqual(fits, drawlist.count());
    // this one fits exactly
    render.drawSprite(0, 0x1000, 0, 0, 256, 0xFFFFFFFF);
    try std.testing.expectEqual(fits + 1, drawlist.count());
    // this one CANNOT fit: all 4 verts drop — and no instance may claim the
    // draw (the oracle stream is equally missing it: dropped_frame stays 0
    // because the list is not lying about the frame)
    render.drawSprite(0, 0x2000, 0, 0, 256, 0xFFFFFFFF);
    try std.testing.expectEqual(fits + 1, drawlist.count());
    try std.testing.expectEqual(c.MAX_VERTS, c.rd32(c.ADDR_STREAM));
    try std.testing.expectEqual(@as(u32, 4), c.stream_drop_total);
    try std.testing.expectEqual(@as(u32, 0), drawlist.dropped_frame);
    // the captured list still matches the emitted stream exactly
    var buf: [c.MAX_SPR_VERTS * 14]u8 = undefined;
    var cur = StreamCursor{};
    var d: u32 = 0;
    while (d < drawlist.count()) : (d += 1) {
        const m = drawlist.expandInstance(d, &buf);
        try std.testing.expect(m > 0);
        try cur.match(buf[0..m]);
    }
    try std.testing.expectEqual(c.MAX_VERTS, cur.matched_verts);
}

test "instance-budget miss: dropped_frame forces the stream fallback" {
    installSprites();
    // 1-vert dots: the stream budget is never hit, the list budget is
    const n_calls: u32 = c.MAX_INSTANCES + 10;
    var i: u32 = 0;
    while (i < n_calls) : (i += 1) render.drawSprite(2, @intCast(i), @intCast(i), 0, 256, 0xFFFFFFFF);
    try std.testing.expectEqual(n_calls, c.rd32(c.ADDR_STREAM));
    try std.testing.expectEqual(c.MAX_INSTANCES, drawlist.count());
    try std.testing.expectEqual(@as(u32, 10), drawlist.dropped_frame);
    try std.testing.expectEqual(@as(u32, 10), drawlist.dropped_total);
    try std.testing.expectEqual(@as(u32, 0), c.stream_drop_total);
    // the captured ones are exactly the FIRST MAX_INSTANCES draws
    var buf: [c.MAX_SPR_VERTS * 14]u8 = undefined;
    var d: u32 = 0;
    while (d < c.MAX_INSTANCES) : (d += 1) {
        const m = drawlist.expandInstance(d, &buf);
        try std.testing.expectEqual(@as(usize, 14), m);
        try std.testing.expect(std.mem.eql(u8, buf[0..14], streamSlice(d)));
    }
}

test "Snapshot.restore invalidates the capture" {
    installSprites();
    const snap = try tt.Snapshot.capture(std.heap.page_allocator, 0);
    defer std.heap.page_allocator.free(snap.mem);
    render.drawSprite(0, 0, 0, 0, 256, 0xFFFFFFFF);
    render.drawSprite(1, 10, 10, 0, 256, 0xFFFFFFFF);
    try std.testing.expectEqual(@as(u32, 2), drawlist.count());
    snap.restore();
    // the pre-restore draws belong to a timeline that no longer exists
    try std.testing.expectEqual(@as(u32, 0), drawlist.count());
    try std.testing.expectEqual(@as(u32, 0), drawlist.batchCount());
    // the next frame's draws refill it identically (same state, same draws)
    render.drawSprite(0, 0, 0, 0, 256, 0xFFFFFFFF);
    render.drawSprite(1, 10, 10, 0, 256, 0xFFFFFFFF);
    try std.testing.expectEqual(@as(u32, 2), drawlist.count());
    var buf: [c.MAX_SPR_VERTS * 14]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4 * 14), drawlist.expandInstance(0, &buf));
    try std.testing.expectEqual(@as(usize, 6 * 14), drawlist.expandInstance(1, &buf));
}

test "error contracts: bad index, small cap, empty sprite, bad sprite" {
    installSprites();
    var small: [3]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), drawlist.expandInstance(0, &small));
    try std.testing.expectEqual(@as(usize, 0), drawlist.expandInstance(9999, &small));
    // nv == 0 sprites are not draws
    render.drawSprite(3, 0, 0, 0, 256, 0xFFFFFFFF);
    try std.testing.expectEqual(@as(u32, 0), drawlist.count());
    try std.testing.expectEqual(@as(u32, 0), c.rd32(c.ADDR_STREAM));
    // out-of-range sprites draw nothing (existing v1 semantics)
    render.drawSprite(99, 0, 0, 0, 256, 0xFFFFFFFF);
    try std.testing.expectEqual(@as(u32, 0), drawlist.count());
}

test "real cart: stream matched, deterministic, hash-inert to list reads" {
    const blob = @embedFile("test_v27_fixture.libyte"); // voidrunner copy
    const FRAMES: u32 = 100;

    // ---- run A: read the list every frame (count, bytes, batches, sorted)
    try std.testing.expectEqual(@as(i32, 0), engine.init(blob));
    var list_hashes: [FRAMES]u64 = undefined;
    var counts: [FRAMES]u32 = undefined;
    var frame_hashes_a: [FRAMES]u64 = undefined;
    var batch_counts: [FRAMES]u32 = undefined;
    var f: u32 = 0;
    while (f < FRAMES) : (f += 1) {
        engine.frame();
        const n = drawlist.count();
        counts[f] = n;
        batch_counts[f] = drawlist.batchCount();
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&n));
        if (n > 0) h.update(std.mem.sliceAsBytes(drawlist.rawPtr()[0..n]));
        list_hashes[f] = h.final();
        // spot-check every instance against the stream every 10th frame
        if (f % 10 == 0 and drawlist.dropped_frame == 0 and n > 0) {
            var buf: [c.MAX_SPR_VERTS * 14]u8 = undefined;
            var cur = StreamCursor{};
            var d: u32 = 0;
            while (d < n) : (d += 1) {
                const m = drawlist.expandInstance(d, &buf);
                try std.testing.expect(m > 0);
                try cur.match(buf[0..m]);
            }
            _ = drawlist.sortedPtr(); // the sorted read must not shift anything
        }
        frame_hashes_a[f] = tt.stateHash(f + 1);
    }

    // voidrunner draws sprites from frame 0 — the feed must not be empty
    try std.testing.expect(counts[0] > 0);
    // no list drops on the anchor cart (its draw count is far under budget)
    try std.testing.expectEqual(@as(u32, 0), drawlist.dropped_frame);

    // ---- run B: identical reads — the LIST itself is deterministic
    try std.testing.expectEqual(@as(i32, 0), engine.init(blob));
    f = 0;
    while (f < FRAMES) : (f += 1) {
        engine.frame();
        const n = drawlist.count();
        try std.testing.expectEqual(counts[f], n);
        try std.testing.expectEqual(batch_counts[f], drawlist.batchCount());
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&n));
        if (n > 0) h.update(std.mem.sliceAsBytes(drawlist.rawPtr()[0..n]));
        try std.testing.expectEqual(list_hashes[f], h.final());
    }

    // ---- run C: never touch the list — the HASH CHAIN is invariant
    try std.testing.expectEqual(@as(i32, 0), engine.init(blob));
    f = 0;
    while (f < FRAMES) : (f += 1) {
        engine.frame();
        try std.testing.expectEqual(frame_hashes_a[f], tt.stateHash(f + 1));
    }
}
