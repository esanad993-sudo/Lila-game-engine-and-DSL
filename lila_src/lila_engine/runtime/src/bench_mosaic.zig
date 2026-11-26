//! bench_mosaic — MOSAIC graphics A/B bench + byte-identity oracle.
//!
//! Two jobs in one binary:
//!  1. TIMING — ns/call for the hot graphics producers (draw3di worst-case
//!     sort, draw3d, starfield, text, sprite, hostopt batch rebuild).
//!  2. ORACLE — one deterministic scripted frame mixing EVERY graphics
//!     path (starfield, sprites, rotated/scaled, text, nums, draw3d,
//!     draw3di, draw3dit, near-clip straddlers, wireframe, budget drop)
//!     hashed over: stream count+bytes, drop counts, drawlist instances,
//!     mesh instances. The hash is the byte-identity contract: any
//!     optimization that moves a byte changes the hash.
//!
//! Usage: zig build-exe src/bench_mosaic.zig -O ReleaseFast && ./bench_mosaic

const std = @import("std");
const c = @import("core.zig");
const render = @import("render.zig");
const render3d = @import("render3d.zig");
const drawlist = @import("drawlist.zig");
const hostopt = @import("hostopt.zig");

var wbuf_unused: u8 = 0;

fn print(comptime fmt: []const u8, args: anytype) void {
    std.debug.print(fmt, args);
}

var t_start: u64 = 0;

fn nowNs() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}
fn tic() void {
    t_start = nowNs();
}
fn toc() u64 {
    return nowNs() - t_start;
}

fn fnv(bytes: []const u8, seed: u64) u64 {
    var h = seed;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return h;
}

fn bytesOf(comptime T: type, ptr: [*]const T, n: usize) []const u8 {
    return @as([*]const u8, @ptrCast(ptr))[0 .. n * @sizeOf(T)];
}

/// Hash the whole observable graphics output: stream count + verts, drops,
/// drawlist sprite+mesh captures.
fn oracleHash(seed: u64) u64 {
    var h = seed;
    const n = c.rd32(c.ADDR_STREAM);
    h = fnv(std.mem.asBytes(&n), h);
    h = fnv(c.mem[c.ADDR_STREAM + 4 ..][0 .. n * 14], h);
    h = fnv(std.mem.asBytes(&c.stream_drop_total), h);
    const ni = drawlist.count();
    h = fnv(std.mem.asBytes(&ni), h);
    h = fnv(bytesOf(drawlist.Instance, drawlist.rawPtr(), ni), h);
    const nm = drawlist.meshCount();
    h = fnv(std.mem.asBytes(&nm), h);
    h = fnv(bytesOf(drawlist.MeshInstance, drawlist.meshRawPtr(), nm), h);
    return h;
}

/// Batches feed oracle: batch table + sorted verts hashed.
fn batchOracleHash(seed: u64) u64 {
    var out_count: i32 = 0;
    const bp = hostopt.streamBatches(&out_count);
    var h = fnv(std.mem.asBytes(&out_count), seed);
    const nb: u32 = @intCast(out_count);
    h = fnv(bytesOf(hostopt.CBatch, bp, nb), h);
    const n = c.rd32(c.ADDR_STREAM);
    if (nb > 0) h = fnv(hostopt.streamSortedPtr()[0 .. @as(usize, n) * 14], h);
    return h;
}

fn setupArrays() void {
    c.n_arrs = 3;
    c.arr_ent[0] = 0xFF; // verts
    c.arr_ent[1] = 0xFF; // uv
    c.arr_ent[2] = 0xFF; // idx
    // 768 unique verts (3 cells each), 2 uv cells each, idx below
    c.arr_cap[0] = 768 * 3;
    c.arr_cap[1] = 768 * 2;
    c.arr_cap[2] = 768 * 3;
    c.arr_base[0] = 0x40000;
    c.arr_base[1] = c.arr_base[0] + c.arr_cap[0] * 4;
    c.arr_base[2] = c.arr_base[1] + c.arr_cap[1] * 4;
    c.game_w = 512;
    c.game_h = 512;
    c.wr32(c.ADDR_CAM3_X, 0);
    c.wr32(c.ADDR_CAM3_Y, 0);
    c.wr32(c.ADDR_CAM3_Z, @bitCast(@as(i32, -300 * 256))); // camera pulled back 300 units
    c.wr32(c.ADDR_CAM3_YAW, 0);
    c.wr32(c.ADDR_CAM3_PITCH, 0);
    // 768 unique verts: x = column spread, y = VIEW DEPTH (yaw 0 looks
    // along +Y: depth = y, 8 layers 100..450 units, scrambled per vert),
    // z = row spread. All layers sit in front of the near plane (1 unit).
    var vi: u32 = 0;
    while (vi < 768) : (vi += 1) {
        const gx: i32 = @as(i32, @intCast((vi / 8) % 32 * 16)) - 256;
        const gz: i32 = @as(i32, @intCast(vi / 256 * 96)) - 128;
        const layer: u32 = vi % 8;
        const gy: i32 = @intCast((100 + layer * 50) * 256);
        const bx = c.arr_base[0] + vi * 12;
        c.wr32(bx, @bitCast(gx * 256));
        c.wr32(bx + 4, @bitCast(gy));
        c.wr32(bx + 8, @bitCast(gz * 256));
        // uv plane
        const bu = c.arr_base[1] + vi * 8;
        c.wr32(bu, @bitCast(@as(u32, (vi * 91) & 0xFFFF)));
        c.wr32(bu + 4, @bitCast(@as(u32, (vi * 57) & 0xFFFF)));
    }
    // indices: 256 tris over the full vertex range; winding chosen so the
    // majority survive the backface test (verified by the stream counts
    // the ORACLE line prints — h3di must emit verts, not zero)
    var t: u32 = 0;
    while (t < 256) : (t += 1) {
        const a: u32 = (t * 37) % 768;
        const b: u32 = (a + 1) % 768;
        const cc: u32 = (a + 32) % 768;
        const bi = c.arr_base[2] + t * 12;
        c.wr32(bi, a);
        c.wr32(bi + 4, b);
        c.wr32(bi + 8, cc);
    }
}

pub fn main() !void {
    _ = &wbuf_unused;

    // ---------------- scripted frame: the byte-identity oracle ----------------
    c.n_sprites = 2;
    c.n_texts = 1;
    c.game_w = 512;
    c.game_h = 512;
    // sprite 0: a 4-vert quad, rot 90, scale 1.5; sprite 1: triangle
    const sb = c.ADDR_SPRITES;
    c.mem[sb] = 4; // nv
    const q = [_][2]i16{ .{ -8, -8 }, .{ 8, -8 }, .{ 8, 8 }, .{ -8, 8 } };
    for (q, 0..) |p, i| {
        const vd: u32 = sb + 2 + @as(u32, @intCast(i)) * 14;
        c.wr16(vd, @bitCast(p[0]));
        c.wr16(vd + 2, @bitCast(p[1]));
        c.wr16(vd + 4, @truncate(@as(u32, @intCast(i)) * 1000));
        c.wr16(vd + 6, @truncate(@as(u32, @intCast(i)) * 700));
        c.wr32(vd + 8, 0x4080C0FF);
        c.wr16(vd + 12, 0);
    }
    const s1 = c.ADDR_SPRITES + c.SPRITE_STRIDE;
    c.mem[s1] = 3;
    const tri = [_][2]i16{ .{ 0, -10 }, .{ 10, 10 }, .{ -10, 10 } };
    for (tri, 0..) |p, i| {
        const vd: u32 = s1 + 2 + @as(u32, @intCast(i)) * 14;
        c.wr16(vd, @bitCast(p[0]));
        c.wr16(vd + 2, @bitCast(p[1]));
        c.wr32(vd + 8, 0xFF204080);
        c.wr16(vd + 12, 0);
    }
    const tb = c.ADDR_TEXTS;
    c.mem[tb] = 12;
    @memcpy(c.mem[tb + 1 ..][0..12], "MOSAIC BENCH");

    c.wr32(c.ADDR_SHAKE, 3); // exercise the shake hash path
    render.streamReset();
    render.emitStarfield();
    render.drawSprite(0, 100 << 8, 120 << 8, 1024, 384, 0xFFFFFFFF); // rot 90, scale 1.5
    render.drawSprite(1, 300 << 8, 200 << 8, 0, 256, 0x80FF8040);
    render.drawText(0, 40 << 8, 40 << 8, 0xE0E0E0FF);
    render.drawNum(-12345, 200 << 8, 60 << 8, 0xFFFFFFFF);
    render.drawNumZ(42, 6, 200 << 8, 80 << 8, 0xFF00FFFF);

    setupArrays();
    // draw3d (untextured, light+fog off -> depthShade path)
    c.light3d = false;
    c.fog3d = false;
    c.zbuf3d = false;
    render.streamReset();
    drawlist.reset();
    render3d.draw3d(0, 768, 0, 0, 0, 0, 0x304050FF);
    const h3d = oracleHash(0xDEADBEE0);
    // draw3di indexed (the sort hot path)
    render.streamReset();
    drawlist.reset();
    render3d.draw3di(0, 2, 768, 768, 0, 0, 0, 0, 0x405060FF);
    const n3di = c.rd32(c.ADDR_STREAM);
    const h3di = oracleHash(0xDEADBEE1);
    // draw3dit textured + lit + fog + zbuffer (the full uber path)
    c.light3d = true;
    c.fog3d = true;
    c.zbuf3d = true;
    render.streamReset();
    drawlist.reset();
    render3d.draw3dit(0, 1, 2, 768, 768, 0, 0, 0, 0, 0, 0x708090FF);
    const n3dit = c.rd32(c.ADDR_STREAM);
    const h3dit = oracleHash(0xDEADBEE2);
    // wireframe (alpha 0) + near-clip straddler: camera INSIDE the mesh
    c.wr32(c.ADDR_CAM3_Z, 200 * 256);
    render.streamReset();
    drawlist.reset();
    render3d.draw3di(0, 2, 768, 768, 0, 0, 0, 0, 0x000000FF); // wireframe
    const nwire = c.rd32(c.ADDR_STREAM);
    const hwire = oracleHash(0xDEADBEE3);
    c.wr32(c.ADDR_CAM3_Z, @bitCast(@as(i32, -300 * 256)));
    c.zbuf3d = false;
    // budget drop path: overflow the stream mid-draw
    render.streamReset();
    drawlist.reset();
    c.wr32(c.ADDR_STREAM, c.MAX_VERTS - 5);
    render.drawSprite(0, 0, 0, 0, 256, 0xFFFFFFFF);
    const hdrop = oracleHash(0xDEADBEE4);
    c.wr32(c.ADDR_STREAM, 0);

    // hostopt batch feed over the full scripted frame
    render.streamReset();
    drawlist.reset();
    c.wr32(c.ADDR_SHAKE, 0);
    render.emitStarfield();
    render.drawText(0, 40 << 8, 40 << 8, 0xE0E0E0FF);
    render3d.draw3di(0, 2, 768, 768, 0, 0, 0, 0, 0x405060FF);
    c.wr32(c.ADDR_FRAME, 77);
    const hbatch = batchOracleHash(0xFEEDFACE);

    print("ORACLE h3d={x:0>16}({d}v) h3di={x:0>16}({d}v) h3dit={x:0>16}({d}v) hwire={x:0>16}({d}v) hdrop={x:0>16} hbatch={x:0>16}\n", .{ h3d, c.rd32(c.ADDR_STREAM), h3di, n3di, h3dit, n3dit, hwire, nwire, hdrop, hbatch });

    // ---------------- timing ----------------
    setupArrays();
    const ITERS: u32 = 2000;

    c.light3d = false;
    c.fog3d = false;
    c.zbuf3d = false;
    tic();
    var it: u32 = 0;
    while (it < ITERS) : (it += 1) {
        render.streamReset();
        render3d.draw3di(0, 2, 768, 768, 0, 0, 0, 0, 0x405060FF);
    }
    const t3di = toc();
    // 48-tri small mesh (typical draw)
    var t2: u32 = 0;
    while (t2 < 48) : (t2 += 1) c.wr32(c.arr_base[2] + t2 * 12, t2 * 3 + 0);
    tic();
    it = 0;
    while (it < ITERS) : (it += 1) {
        render.streamReset();
        render3d.draw3di(0, 2, 144, 144, 0, 0, 0, 0, 0x405060FF);
    }
    const t3di_small = toc();

    tic();
    it = 0;
    while (it < ITERS) : (it += 1) {
        render.streamReset();
        render3d.draw3d(0, 768, 0, 0, 0, 0, 0x304050FF);
    }
    const t3d = toc();

    c.light3d = true;
    c.fog3d = true;
    c.zbuf3d = true;
    tic();
    it = 0;
    while (it < ITERS) : (it += 1) {
        render.streamReset();
        drawlist.reset();
        render3d.draw3dit(0, 1, 2, 768, 768, 0, 0, 0, 0, 0, 0x708090FF);
    }
    const t3dit = toc();
    c.light3d = false;
    c.fog3d = false;
    c.zbuf3d = false;

    // starfield + text + sprite
    tic();
    it = 0;
    while (it < ITERS) : (it += 1) {
        render.streamReset();
        render.emitStarfield();
    }
    const tstar = toc();

    tic();
    it = 0;
    while (it < ITERS) : (it += 1) {
        render.streamReset();
        render.drawText(0, 40 << 8, 40 << 8, 0xE0E0E0FF);
    }
    const ttext = toc();

    tic();
    it = 0;
    while (it < ITERS) : (it += 1) {
        render.streamReset();
        var k: u32 = 0;
        while (k < 100) : (k += 1) render.drawSprite(0, @intCast(k << 8), 120 << 8, 1024, 384, 0xFFFFFFFF);
    }
    const tspr = toc();

    // hostopt batch rebuild (6000-vert stream, mixed tokens). Timing
    // hashes ONLY the batch table — hashing the 84KB sorted_verts here
    // would dominate the window (the full-output hash lives in the
    // ORACLE section above, where correctness — not speed — is the point).
    render.streamReset();
    var vi: u32 = 0;
    while (vi < c.MAX_VERTS) : (vi += 1) {
        const tok: u32 = (vi * 7) % 96; // 96 distinct tokens
        render.appendVert(@intCast(vi & 0xFF), @intCast((vi >> 8) & 0xFF), 0, 0, 0x405060FF, tok);
    }
    c.wr32(c.ADDR_FRAME, 99);
    var cnt0: i32 = 0;
    _ = hostopt.streamBatches(&cnt0);
    tic();
    it = 0;
    while (it < 500) : (it += 1) {
        c.wr32(c.ADDR_FRAME, 100 + it);
        var cnt: i32 = 0;
        const bp = hostopt.streamBatches(&cnt);
        std.mem.doNotOptimizeAway(bp);
        std.mem.doNotOptimizeAway(cnt);
    }
    const tbatch = toc();
    // like-for-like window: rebuild + the SAME 84KB oracle hash the
    // baseline measurement carried (isolates the rebuild improvement)
    tic();
    it = 0;
    while (it < 500) : (it += 1) {
        c.wr32(c.ADDR_FRAME, 1000 + it);
        _ = batchOracleHash(2);
    }
    const tbatch_hash = toc();

    // sort A/B: the SAME scrambled depth keys through (a) the classic
    // stable insertion sort and (b) the new hybrid sortTris — direct
    // measurement of the painter's-sort win.
    var depth_copy: [256]i32 = undefined;
    var order_copy: [256]u16 = undefined;
    var di: u32 = 0;
    while (di < 256) : (di += 1) {
        depth_copy[di] = @intCast(100_000 - (@as(i32, @intCast((di * 37) % 256)) * 39));
        order_copy[di] = @intCast(di);
    }
    const SORT_ITERS: u32 = 2000;
    tic();
    it = 0;
    while (it < SORT_ITERS) : (it += 1) {
        @memcpy(&tri_depth_bench, depth_copy[0..]);
        @memcpy(&tri_order_bench, order_copy[0..]);
        benchInsertion(256);
        std.mem.doNotOptimizeAway(tri_depth_bench[0]);
        std.mem.doNotOptimizeAway(tri_order_bench[0]);
    }
    const t_ins = toc();
    tic();
    it = 0;
    while (it < SORT_ITERS) : (it += 1) {
        @memcpy(render3d.benchDepth(), depth_copy[0..]);
        @memcpy(render3d.benchOrder(), order_copy[0..]);
        render3d.benchSort(256);
        std.mem.doNotOptimizeAway(render3d.benchDepth()[0]);
        std.mem.doNotOptimizeAway(render3d.benchOrder()[0]);
    }
    const t_rad = toc();
    // sanity: both sorts produce the IDENTICAL permutation
    @memcpy(&tri_depth_bench, depth_copy[0..]);
    @memcpy(&tri_order_bench, order_copy[0..]);
    benchInsertion(256);
    @memcpy(render3d.benchDepth(), depth_copy[0..]);
    @memcpy(render3d.benchOrder(), order_copy[0..]);
    render3d.benchSort(256);
    var same = true;
    var si: u32 = 0;
    while (si < 256) : (si += 1) {
        if (render3d.benchDepth()[si] != tri_depth_bench[si] or render3d.benchOrder()[si] != tri_order_bench[si]) same = false;
    }

    // worst case for insertion: depths arrive REVERSED (near->far sweep)
    var di2: u32 = 0;
    while (di2 < 256) : (di2 += 1) {
        depth_copy[di2] = @intCast(100_000 - @as(i32, @intCast(di2)) * 39);
    }
    tic();
    it = 0;
    while (it < SORT_ITERS) : (it += 1) {
        @memcpy(&tri_depth_bench, depth_copy[0..]);
        @memcpy(&tri_order_bench, order_copy[0..]);
        benchInsertion(256);
        std.mem.doNotOptimizeAway(tri_depth_bench[0]);
    }
    const t_ins_rev = toc();
    tic();
    it = 0;
    while (it < SORT_ITERS) : (it += 1) {
        @memcpy(render3d.benchDepth(), depth_copy[0..]);
        @memcpy(render3d.benchOrder(), order_copy[0..]);
        render3d.benchSort(256);
        std.mem.doNotOptimizeAway(render3d.benchDepth()[0]);
    }
    const t_rad_rev = toc();
    // best case: already far->near (persistent scene)
    var di3: u32 = 0;
    while (di3 < 256) : (di3 += 1) {
        depth_copy[di3] = @intCast(100_000 - @as(i32, @intCast(255 - di3)) * 39);
    }
    tic();
    it = 0;
    while (it < SORT_ITERS) : (it += 1) {
        @memcpy(&tri_depth_bench, depth_copy[0..]);
        @memcpy(&tri_order_bench, order_copy[0..]);
        benchInsertion(256);
        std.mem.doNotOptimizeAway(tri_depth_bench[0]);
    }
    const t_ins_sorted = toc();
    tic();
    it = 0;
    while (it < SORT_ITERS) : (it += 1) {
        @memcpy(render3d.benchDepth(), depth_copy[0..]);
        @memcpy(render3d.benchOrder(), order_copy[0..]);
        render3d.benchSort(256);
        std.mem.doNotOptimizeAway(render3d.benchDepth()[0]);
    }
    const t_rad_sorted = toc();

    print("BENCH draw3di256={d}ns draw3di48={d}ns draw3d256={d}ns draw3dit256={d}ns starfield={d}ns text12={d}ns sprite100={d}ns hostopt6000={d}ns hostopt_hashed={d}ns sort_rand: ins={d}ns hyb={d}ns | rev: ins={d}ns hyb={d}ns | sorted: ins={d}ns hyb={d}ns | orders_match={}\n", .{
        t3di / ITERS,       t3di_small / ITERS, t3d / ITERS,        t3dit / ITERS,
        tstar / ITERS,      ttext / ITERS,      tspr / ITERS,       tbatch / 500,
        tbatch_hash / 500,  t_ins / SORT_ITERS, t_rad / SORT_ITERS, t_ins_rev / SORT_ITERS,
        t_rad_rev / SORT_ITERS,                 t_ins_sorted / SORT_ITERS,
        t_rad_sorted / SORT_ITERS,              same,
    });
}

// bench-local copies of the sort state (render3d exposes its arrays for
// the A/B through benchDepth/benchOrder/benchSort below)
var tri_depth_bench: [256]i32 = undefined;
var tri_order_bench: [256]u16 = undefined;

fn benchInsertion(n: u32) void {
    var i: u32 = 1;
    while (i < n) : (i += 1) {
        const d = tri_depth_bench[i];
        const o = tri_order_bench[i];
        var j: u32 = i;
        while (j > 0 and tri_depth_bench[j - 1] < d) : (j -= 1) {
            tri_depth_bench[j] = tri_depth_bench[j - 1];
            tri_order_bench[j] = tri_order_bench[j - 1];
        }
        tri_depth_bench[j] = d;
        tri_order_bench[j] = o;
    }
}
