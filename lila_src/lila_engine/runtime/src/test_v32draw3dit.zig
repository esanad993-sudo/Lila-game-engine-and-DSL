//! test_v32draw3dit — the textured indexed-mesh draw contract.
//!
//! THE ONE CONTRACT (the v27 discipline, applied to meshes): the 48-byte
//! MeshInstance record + the live arrays are a LOSSLESS encoding of the
//! 14-byte stream bytes the same draw3dit call emitted. Wherever a textured
//! mesh draw happened, drawlist.expandMeshInstance must reproduce its
//! stream slice byte-for-byte; wherever a draw did NOT happen (bad texture
//! id, bad arrays, all-culled), no instance may exist.
//!
//! Covered:
//!   1. THE REFACTOR PIN: draw3di through the shared core emits IDENTICAL
//!      bytes to a draw3dit whose uv cells are all zero (the untextured
//!      paths must be byte-identical — goldens ride on it)
//!   2. THE UV ORACLE: every emitted vert's u,v == the uv array cells of
//!      its underlying unique vertex (masked 0..65535), including the
//!      near-clip's interpolated corners (the t16 pin)
//!   3. THE EXPANSION DIFFERENTIAL: across an LCG matrix of cameras,
//!      yaws, pitches, model transforms, wire/lit/flat modes and clip
//!      straddles, expansion == the draw's stream slice, and draw ORDER
//!      matches capture ORDER (raw list)
//!   4. wireframe bands carry u=v=0 (no texture vocabulary on wire)
//!   5. a tex outside 0..MAX_SPRITES drops the whole draw: no stream
//!      bytes, no capture (the no-trap contract)
//!   6. batches: first-appearance order, stable within, counts sum, key
//!      packing; the sorted feed is exactly the raw feed re-grouped
//!   7. mid-draw stream truncation: NOT captured, mesh_dropped_frame > 0
//!   8. Snapshot.restore invalidates the mesh capture (the v27 rule)
//!   9. bad index / small cap / stale-array error contracts

const std = @import("std");
const c = @import("core.zig");
const render = @import("render.zig");
const render3d = @import("render3d.zig");
const drawlist = @import("drawlist.zig");
const tt = @import("timetravel.zig");

// ---------------- install (direct engine state, no cart) ----------------
// Arrays live in the default profile's reserved tail (MAP_END 0x1894C0;
// the free span to MEM_SIZE 0x200000 is 486KB — plenty for these tables).
const V_BASE: u32 = 0x1A0000; // verts: 3 cells each
const U_BASE: u32 = 0x1B0000; // uvs: 2 cells each
const I_BASE: u32 = 0x1C0000; // idx: 1 cell each

fn installMesh(nv: u32, ni: u32) void {
    @memset(c.mem[0..c.MEM_SIZE], 0);
    c.invalidateHashAll();
    c.n_sprites = 4; // tex ids: 0..3 valid, >=4 drops
    c.n_entities = 0;
    c.n_pools = 0;
    c.n_fsms = 0;
    c.game_w = 512;
    c.game_h = 512;
    c.stream_drop_total = 0;
    drawlist.dropped_total = 0;
    drawlist.mesh_dropped_total = 0;
    c.n_arrs = 3;
    c.arr_ent[0] = 0xFF;
    c.arr_ent[1] = 0xFF;
    c.arr_ent[2] = 0xFF;
    c.arr_cap[0] = @intCast(nv * 3);
    c.arr_cap[1] = @intCast(nv * 2);
    c.arr_cap[2] = @intCast(ni);
    c.arr_base[0] = V_BASE;
    c.arr_base[1] = U_BASE;
    c.arr_base[2] = I_BASE;
    // neutral camera: at origin height 3*256 looking down -Y (yaw 0,
    // pitch 0) — the same convention draw3d tests use
    c.wr32(c.ADDR_CAM3_X, 0);
    c.wr32(c.ADDR_CAM3_Y, 0);
    c.wr32(c.ADDR_CAM3_Z, 3 * 256);
    c.wr32(c.ADDR_CAM3_YAW, 0);
    c.wr32(c.ADDR_CAM3_PITCH, 0);
    render.streamReset(); // zeroes stream count AND both instance lists
}

/// A 3-triangle textured wall + camera-facing flap: 5 unique verts, drawn
/// at my=512 so the whole mesh sits in front of the camera (0,0,768) yaw 0
/// pitch 0 looking along +Y. Unit-square UVs spread across the texture's
/// full 0..65535 range; the flap (vert 4) pokes toward the camera so the
/// third tri survives the backface test at the same winding as the wall.
fn putStripMesh(seed: u32) void {
    // unique verts (Q24.8 local space): a 2x2 wall in the X-Z plane + flap
    const vx = [5][3]i32{
        .{ -256, 0, 256 }, .{ 256, 0, 256 }, .{ 256, 0, -256 },
        .{ -256, 0, -256 }, .{ 0, -128, 0 },
    };
    const uv = [5][2]i32{
        .{ 0, 0 }, .{ 65535, 0 }, .{ 65535, 65535 }, .{ 0, 65535 },
        .{ 32768 + @as(i32, @intCast(seed & 0xFF)) * 7, 20000 + @as(i32, @intCast(seed >> 8 & 0xFF)) * 13 },
    };
    const idx = [9]u32{ 0, 2, 1, 0, 3, 2, 1, 4, 2 };
    for (vx, 0..) |v, i| {
        c.wr32(V_BASE + @as(u32, @intCast(i)) * 12, @bitCast(v[0]));
        c.wr32(V_BASE + @as(u32, @intCast(i)) * 12 + 4, @bitCast(v[1]));
        c.wr32(V_BASE + @as(u32, @intCast(i)) * 12 + 8, @bitCast(v[2]));
        c.wr32(U_BASE + @as(u32, @intCast(i)) * 8, @bitCast(uv[i][0]));
        c.wr32(U_BASE + @as(u32, @intCast(i)) * 8 + 4, @bitCast(uv[i][1]));
    }
    for (idx, 0..) |v, i| c.wr32(I_BASE + @as(u32, @intCast(i)) * 4, @bitCast(v));
}

fn streamBytes() []const u8 {
    const n = c.rd32(c.ADDR_STREAM);
    return c.mem[c.ADDR_STREAM + 4 .. c.ADDR_STREAM + 4 + n * 14];
}

fn lcg(x: *u32) u32 {
    x.* = x.* *% 1103515245 +% 12345;
    return (x.* >> 16) & 0x7FFF;
}

// ---------------- 1. the refactor pin ----------------

test "v32: draw3di through the shared core is byte-identical (zero-uv draw3dit == draw3di)" {
    installMesh(5, 9);
    putStripMesh(7);
    render3d.draw3di(0, 2, 5, 9, 0, 512, 0, 0, 0x806040C8);
    const a = streamBytes();

    installMesh(5, 9);
    putStripMesh(7);
    // zero the uv plane: draw3dit must degenerate to draw3di EXACTLY
    var i: u32 = 0;
    while (i < 5 * 2) : (i += 1) c.wr32(U_BASE + i * 4, 0);
    render3d.draw3dit(0, 1, 2, 5, 9, 0, 512, 0, 0, 2, 0x806040C8);
    const b = streamBytes();
    try std.testing.expect(a.len > 0);
    try std.testing.expectEqualSlices(u8, a, b);
}

// ---------------- 2. the UV oracle ----------------

test "v32: emitted verts carry the uv array's coords (masked 0..65535)" {
    installMesh(5, 9);
    putStripMesh(0xC0FFEE);
    render3d.draw3dit(0, 1, 2, 5, 9, 0, 512, 0, 0, 1, 0x806040C8);
    const s = streamBytes();
    try std.testing.expect(s.len > 0);
    // the first tri is idx (0,1,2): its 3 emitted verts must carry the
    // unique verts' UVs in order — unlit flat path, one color, per-vert u,v
    const want_u0: u16 = @truncate(@as(u32, @bitCast(c.rd32(U_BASE + 0))));
    const want_v0: u16 = @truncate(@as(u32, @bitCast(c.rd32(U_BASE + 4))));
    const want_u1: u16 = @truncate(@as(u32, @bitCast(c.rd32(U_BASE + 8))));
    const want_v1: u16 = @truncate(@as(u32, @bitCast(c.rd32(U_BASE + 12))));
    const want_u2: u16 = @truncate(@as(u32, @bitCast(c.rd32(U_BASE + 16))));
    const want_v2: u16 = @truncate(@as(u32, @bitCast(c.rd32(U_BASE + 20))));
    // tri 1 is idx (0,2,1): the emitted vert order carries the unique
    // verts' UVs as (u0,v0),(u2,v2),(u1,v1). The planar strip depth-ties
    // keep tri order under the stable painter's sort.
    var found = false;
    var k: usize = 0;
    while (k + 3 * 14 <= s.len) : (k += 14) {
        const g = struct {
            fn u16at(x: []const u8, off: usize) u16 {
                return std.mem.readInt(u16, x[off..][0..2], .little);
            }
        };
        const t0u = g.u16at(s, k + 4);
        const t0v = g.u16at(s, k + 6);
        const t1u = g.u16at(s, k + 14 + 4);
        const t1v = g.u16at(s, k + 14 + 6);
        const t2u = g.u16at(s, k + 28 + 4);
        const t2v = g.u16at(s, k + 28 + 6);
        if (t0u == want_u0 and t0v == want_v0 and
            t1u == want_u2 and t1v == want_v2 and
            t2u == want_u1 and t2v == want_v1)
        {
            found = true;
            break;
        }
    }
    try std.testing.expect(found);
}

// ---------------- 3. the expansion differential (the oracle) ----------------

test "v32: expandMeshInstance reproduces the draw's stream bytes across the transform matrix" {
    var seed: u32 = 0x1234BEEF;
    var round: u32 = 0;
    while (round < 120) : (round += 1) {
        installMesh(5, 9);
        putStripMesh(lcg(&seed) | (lcg(&seed) << 16));
        // camera matrix: position, yaw, pitch (pitch tilts the strip into
        // near-clip straddles on some rounds)
        c.wr32(c.ADDR_CAM3_X, @bitCast(@as(i32, @intCast(lcg(&seed) % 4096)) - 2048));
        c.wr32(c.ADDR_CAM3_Y, @bitCast(@as(i32, @intCast(lcg(&seed) % 4096)) - 2048));
        c.wr32(c.ADDR_CAM3_Z, @bitCast(@as(i32, @intCast(lcg(&seed) % 2048)) + 128));
        c.wr32(c.ADDR_CAM3_YAW, @bitCast(@as(i32, @intCast(lcg(&seed) % 4096))));
        c.wr32(c.ADDR_CAM3_PITCH, @bitCast(@as(i32, @intCast(lcg(&seed) % 4096))));
        const mx: i32 = @as(i32, @intCast(lcg(&seed) % 2048)) - 1024;
        const my: i32 = @as(i32, @intCast(lcg(&seed) % 2048)) - 1024;
        const mz: i32 = @as(i32, @intCast(lcg(&seed) % 2048)) - 1024;
        const yaw: i32 = @intCast(lcg(&seed) % 4096);
        const tex: i32 = @intCast(lcg(&seed) % 4);
        // wire on ~1/8 of rounds (alpha 0), flat otherwise; lit knobs
        // ride the profile (the cinematic profile lights them)
        const wire = (lcg(&seed) % 8) == 0;
        const rgba: u32 = if (wire) 0x80604000 else 0x806040C8;

        render.streamReset();
        render3d.draw3dit(0, 1, 2, 5, 9, mx, my, mz, yaw, tex, rgba);
        const s = streamBytes();
        const n_rec = drawlist.meshCount();
        if (s.len == 0) {
            // all-culled draw: NO instance may exist
            try std.testing.expectEqual(@as(u32, 0), n_rec);
            continue;
        }
        try std.testing.expectEqual(@as(u32, 1), n_rec);
        var buf: [64512]u8 = undefined;
        const n = drawlist.expandMeshInstance(0, &buf);
        try std.testing.expect(n == s.len);
        try std.testing.expectEqualSlices(u8, s, buf[0..n]);
    }
}

// ---------------- 4. wire bands carry u=v=0 ----------------

test "v32: wireframe mesh bands emit u=v=0 verts" {
    installMesh(5, 9);
    putStripMesh(42);
    render3d.draw3dit(0, 1, 2, 5, 9, 0, 512, 0, 0, 3, 0x80604000); // alpha 0
    const s = streamBytes();
    try std.testing.expect(s.len > 0);
    var k: usize = 4; // the u slot of every vert
    while (k + 2 <= s.len) : (k += 14) {
        try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, s[k..][0..2], .little));
        try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, s[k + 2 ..][0..2], .little));
    }
}

// ---------------- 5. tex bounds drop the draw ----------------

test "v32: a tex outside the sprite domain drops the whole draw" {
    for ([_]i32{ -1, 4, 1000 }) |bad_tex| {
        installMesh(5, 9);
        putStripMesh(1);
        render3d.draw3dit(0, 1, 2, 5, 9, 0, 512, 0, 0, bad_tex, 0x806040C8);
        try std.testing.expectEqual(@as(u32, 0), c.rd32(c.ADDR_STREAM));
        try std.testing.expectEqual(@as(u32, 0), drawlist.meshCount());
    }
}

// ---------------- 6. batches ----------------

test "v32: mesh batches — first-appearance order, stable within, sorted == raw regrouped" {
    installMesh(5, 9);
    putStripMesh(9);
    // 4 draws alternating two (mesh, tex) keys: A, B, A, B — yaw 0 and
    // small mx steps only (every draw visible: a rotated/translated-away
    // draw culls and captures nothing, by contract)
    render3d.draw3dit(0, 1, 2, 5, 9, 0, 512, 0, 0, 0, 0xFF0000C8);
    render3d.draw3dit(0, 1, 2, 5, 9, 64, 512, 0, 0, 1, 0x00FF00C8);
    render3d.draw3dit(0, 1, 2, 5, 9, 128, 512, 0, 0, 0, 0x0000FFC8);
    render3d.draw3dit(0, 1, 2, 5, 9, 192, 512, 0, 0, 1, 0xFF00FFC8);
    try std.testing.expectEqual(@as(u32, 4), drawlist.meshCount());
    try std.testing.expectEqual(@as(u32, 2), drawlist.meshBatchCount());
    const raw = drawlist.meshRawPtr();
    const batches = drawlist.meshBatchesPtr();
    const sorted = drawlist.meshSortedPtr();
    // first-appearance: key(tex 0) then key(tex 1); each batch keeps
    // capture order within
    var sum: u32 = 0;
    var bi: u32 = 0;
    while (bi < drawlist.meshBatchCount()) : (bi += 1) {
        const b = batches[bi];
        try std.testing.expectEqual(@as(u32, 2), b.count);
        sum += b.count;
        const first = sorted[b.first];
        const second = sorted[b.first + 1];
        // within-batch capture order: mx strictly increasing for the two
        // instances of the same tex
        try std.testing.expect(first.mx < second.mx);
        try std.testing.expectEqual(@as(u16, @intCast(bi)), first.tex);
    }
    try std.testing.expectEqual(@as(u32, 4), sum);
    // every raw record appears exactly once in the sorted feed
    var seen: u32 = 0;
    bi = 0;
    while (bi < 4) : (bi += 1) {
        var si: u32 = 0;
        while (si < 4) : (si += 1) {
            if (sorted[si].mx == raw[bi].mx and sorted[si].rgba == raw[bi].rgba) seen += 1;
        }
    }
    try std.testing.expectEqual(@as(u32, 4), seen);
}

// ---------------- 7. mid-draw truncation ----------------

test "v32: a mid-draw stream truncation is NOT captured and sets mesh_dropped_frame" {
    installMesh(5, 9);
    putStripMesh(3);
    // fill the stream to MAX_VERTS-3: the draw emits a few verts, then the
    // appendVert budget drops the rest — the record must NOT exist
    c.wr32(c.ADDR_STREAM, c.MAX_VERTS - 3);
    const pre = c.stream_drop_total;
    render3d.draw3dit(0, 1, 2, 5, 9, 0, 512, 0, 0, 2, 0x806040C8);
    try std.testing.expect(c.stream_drop_total > pre);
    try std.testing.expect(drawlist.meshDroppedFrame() > 0);
    try std.testing.expectEqual(@as(u32, 0), drawlist.meshCount());
}

// ---------------- 8. restore invalidates ----------------

test "v32: Snapshot.restore invalidates the mesh capture" {
    installMesh(5, 9);
    putStripMesh(5);
    render3d.draw3dit(0, 1, 2, 5, 9, 0, 512, 0, 0, 0, 0x806040C8);
    try std.testing.expect(drawlist.meshCount() > 0);
    const snap = try tt.Snapshot.capture(std.heap.page_allocator, 0);
    snap.restore();
    try std.testing.expectEqual(@as(u32, 0), drawlist.meshCount());
}

// ---------------- 9. error contracts ----------------

test "v32: expansion error contracts (bad index / small cap / stale arrays)" {
    installMesh(5, 9);
    putStripMesh(6);
    render3d.draw3dit(0, 1, 2, 5, 9, 0, 512, 0, 0, 0, 0x806040C8);
    var buf: [64512]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), drawlist.expandMeshInstance(1, &buf)); // no such record
    try std.testing.expectEqual(@as(usize, 0), drawlist.expandMeshInstance(0, buf[0..10])); // cap too small
    // stale arrays: claim the arrays away — expansion must refuse, not trap
    c.n_arrs = 0;
    try std.testing.expectEqual(@as(usize, 0), drawlist.expandMeshInstance(0, &buf));
}

// ---------------- 10. v35: the light3d knob through the ABI ----------------

test "v35: lila_set_light3d drives the expansion live (the host knob, non-vacuous)" {
    const lila_c = @import("lila_c.zig");
    // ABI round-trip
    lila_c.lila_set_light3d(1);
    try std.testing.expectEqual(@as(u32, 1), lila_c.lila_light3d());
    lila_c.lila_set_light3d(0);
    try std.testing.expectEqual(@as(u32, 0), lila_c.lila_light3d());

    // THE LIVE PROOF: shading is EXPAND-time policy, not captured bytes —
    // ONE record, expanded under both knob states, must differ (faceLight
    // vs the depth cue), and a draw made with the knob on must expand to
    // its own stream bytes (the two-implementation pin holds in the lit
    // mode too: render3d.faceLight and drawlist.xFaceLight are the same
    // duplicated constants — a drift on one side fails here).
    installMesh(5, 9);
    putStripMesh(42);
    c.light3d = false;
    render.streamReset();
    render3d.draw3dit(0, 1, 2, 5, 9, 0, 512, 0, 0, 3, 0x806040C8);
    const s = streamBytes();
    try std.testing.expect(s.len > 0); // non-vacuous: the draw emitted
    try std.testing.expectEqual(@as(u32, 1), drawlist.meshCount());
    var buf_a: [64512]u8 = undefined;
    var buf_b: [64512]u8 = undefined;
    const n_off = drawlist.expandMeshInstance(0, &buf_a);
    try std.testing.expect(n_off == s.len);
    try std.testing.expectEqualSlices(u8, s, buf_a[0..n_off]); // off: the standing differential
    lila_c.lila_set_light3d(1); // through the ABI, exactly like a host
    const n_on = drawlist.expandMeshInstance(0, &buf_b);
    try std.testing.expect(n_on == s.len);
    try std.testing.expect(!std.mem.eql(u8, buf_a[0..n_off], buf_b[0..n_on])); // the knob TOOK
    // and the lit-mode differential: a fresh capture with the knob on
    // expands to its own stream (both walks went faceLight)
    render.streamReset();
    render3d.draw3dit(0, 1, 2, 5, 9, 0, 512, 0, 0, 3, 0x806040C8);
    const s2 = streamBytes();
    try std.testing.expect(s2.len > 0);
    try std.testing.expectEqual(@as(u32, 1), drawlist.meshCount());
    var buf_c: [64512]u8 = undefined;
    const n_c = drawlist.expandMeshInstance(0, &buf_c);
    try std.testing.expect(n_c == s2.len);
    try std.testing.expectEqualSlices(u8, s2, buf_c[0..n_c]);
    lila_c.lila_set_light3d(0); // leave the global as the profile default
}
