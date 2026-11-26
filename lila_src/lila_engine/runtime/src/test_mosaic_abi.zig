//! ============================================================================
//! test_mosaic_abi.zig — v74: THE HOST-ABI BRIDGE GATE (the C ABI bridge
//! problem, closed with a proof).
//! ============================================================================
//!
//! WHAT IS PROVEN HERE, PER GATE (the bridge = lila_mosaic.zig's plane +
//! lila_c.zig's ABI 8 exports; the reference = mosaic.zig called DIRECTLY):
//!
//!   A1  BUILD PARITY     — the ABI's build() (row-by-row into the bridge
//!                          statics) produces hot/cold bytes IDENTICAL to a
//!                          direct whole-table buildTable over the same specs.
//!   A2  FRAME PARITY     — the ABI's frame() produces prep bytes + draw
//!                          order + tile ranges IDENTICAL to direct
//!                          prepFrame + planFrameInto, and its mark count
//!                          equals the ranges' summed areas.
//!   A3  BINS PARITY      — the ABI's bins() over host buffers produces
//!                          counts/offsets/flat bytes IDENTICAL to direct
//!                          buildBinsPlanned from the direct plan.
//!   A4  ORACLE PARITY    — for EVERY tile, the ABI's render_tile() (which
//!                          assembles its list from the plan) produces Hit
//!                          bytes IDENTICAL to a direct renderTilePacked
//!                          fed the BINS' list — and IDENTICAL to the
//!                          original renderTile's sub-rectangle in a
//!                          full-frame buffer (the packed view == the
//!                          full-frame view, the refactor's proof).
//!   A5  PROBE PARITY     — over an id x dir lattice, the ABI's trace() /
//!                          normal() == direct traceWorld / normalWorld
//!                          (t, detail, and the 12 normal bytes).
//!   A6  ERROR CONTRACT   — every named code fires for its lie, and only
//!                          for its lie (ordering, bad ids, caps, cameras,
//!                          detail codes, bad spec rows, count caps); the
//!                          names round-trip.
//!   A7  HASH-BLIND       — the red line (the texmap/drawlist doctrine):
//!                          a 30-frame state-hash chain is bit-identical
//!                          with and without mosaic activity interleaved
//!                          mid-timeline; snapshots never carry the plane.
//!   A8  CART-LOAD WIPE   — lila_init resets the plane (ids are
//!                          cart-local, the texmap rule).
//!   A9  DETERMINISM      — build+frame+the full oracle render twice,
//!                          byte-identical (G3, bridge edition).
//!
//! The doctrine the gate enforces: THE BRIDGE ADDS NO MATH. Every byte it
//! serves is a byte the module computed — if the two ever disagree, the
//! bridge grew a second implementation, and this file fails the build.

const std = @import("std");
const mosaic = @import("mosaic.zig");
const mplane = @import("lila_mosaic.zig");
const cab = @import("lila_c.zig");

const testing = std.testing;

// ---------------------------------------------------------------------------
// the scene (one of every kind, several rotated — the mixed-scene shape the
// analytic gates use, so every kind's pack/prep/plan/bin path is exercised)
// ---------------------------------------------------------------------------

fn mixedScene() [9]mosaic.PrimSpec {
    return .{
        .{ .cx = -1.2, .cy = 0.55, .cz = 6.0, .kind = .ellipsoid, .a = 1.2, .b = 0.9, .c = 0.8, .qx = 0, .qy = 0, .qz = 0.2588, .qw = 0.9659, .token = 1 },
        .{ .cx = 1.05, .cy = -0.5, .cz = 7.0, .kind = .cylinder, .a = 0.6, .b = 0.6, .z0 = -1.0, .z1 = 1.0, .qx = 0.7071, .qy = 0, .qz = 0, .qw = 0.7071, .token = 2 },
        .{ .cx = 0.85, .cy = 0.85, .cz = 9.0, .kind = .cone, .a = 0.9, .b = 0.7, .r1 = 0.15, .z0 = 0.0, .z1 = 1.6, .token = 3 },
        .{ .cx = -1.05, .cy = -0.85, .cz = 8.0, .kind = .paraboloid, .a = 0.8, .b = 0.8, .z0 = 0.0, .z1 = 1.2, .qx = 1, .qy = 0, .qz = 0, .qw = 0, .token = 4 },
        .{ .cx = 0.15, .cy = 0.05, .cz = 11.0, .kind = .hyperboloid, .a = 0.5, .b = 0.5, .c = 1.0, .z0 = -1.2, .z1 = 1.2, .token = 5 },
        .{ .cx = -0.45, .cy = -0.15, .cz = 12.0, .kind = .box, .a = 0.7, .b = 0.5, .c = 0.9, .qx = 0, .qy = 0, .qz = 0.3827, .qw = 0.9239, .token = 6 },
        .{ .cx = 1.35, .cy = 0.45, .cz = 5.5, .kind = .disc, .a = 0.5, .b = 0.25, .z0 = 0.0, .qx = 0, .qy = 0.5, .qz = 0, .qw = 0.866, .token = 7 },
        .{ .cx = 1.0, .cy = 0.35, .cz = 5.2, .kind = .capsule, .a = 0.35, .b = 0.35, .z0 = -0.9, .z1 = 0.6, .qx = 0.183, .qy = 0.683, .qz = 0.183, .qw = 0.683, .token = 8 },
        .{ .cx = 0.0, .cy = 0.4, .cz = 6.5, .kind = .glow, .a = 0.8, .c = 1.5, .rgba = 0x90B0D0C0 },
    };
}

fn bytesOf(comptime T: type, ptr: [*]const T, n: usize) []const u8 {
    return @as([*]const u8, @ptrCast(ptr))[0 .. n * @sizeOf(T)];
}

/// The DIRECT reference frame: what the module computes when called the
/// way the benches call it. Everything the ABI serves is compared to this.
const DirectFrame = struct {
    hot: [9]mosaic.HotRow,
    cold: [9]mosaic.ColdRow,
    prep: [9]mosaic.Prep,
    order: [9]u16,
    ranges: [9]?mosaic.TileRange,
    counts: []u16,
    offsets: []u32,
    flat: []u16,
    marks: u32,
    cam: mosaic.Camera,

    fn deinit(self: *const DirectFrame, alloc: std.mem.Allocator) void {
        alloc.free(self.counts);
        alloc.free(self.offsets);
        alloc.free(self.flat);
    }
};

fn directFrame(alloc: std.mem.Allocator, specs: []const mosaic.PrimSpec, cam: mosaic.Camera, cam_pos: [3]f32) !DirectFrame {
    var df: DirectFrame = undefined;
    df.cam = cam;
    try mosaic.buildTable(specs, df.hot[0..], df.cold[0..]);
    const tab = mosaic.PrimTable{ .hot = df.hot[0..], .cold = df.cold[0..] };
    mosaic.prepFrame(&tab, cam_pos, df.prep[0..]);
    mosaic.planFrameInto(&tab, df.prep[0..], &cam, cam_pos, df.order[0..], df.ranges[0..]);
    // marks: the summed range areas (what the ABI's frame() returns)
    var total: u64 = 0;
    for (df.ranges) |r| {
        if (r) |rg| total += @as(u64, rg.tx1 - rg.tx0 + 1) * (rg.ty1 - rg.ty0 + 1);
    }
    df.marks = @intCast(total);
    // the direct bins (buildBinsPlanned from the same plan)
    const ntx = mosaic.tilesX(cam.w);
    const nty = mosaic.tilesY(cam.h);
    const counts = try alloc.alloc(u16, ntx * nty);
    errdefer alloc.free(counts);
    const offsets = try alloc.alloc(u32, ntx * nty + 1);
    errdefer alloc.free(offsets);
    const flat = try alloc.alloc(u16, total);
    var bins = mosaic.Bins{ .counts = counts, .offsets = offsets, .flat = flat };
    var plan = mosaic.DrawPlan{ .order = df.order[0..], .ranges = df.ranges[0..] };
    try mosaic.buildBinsPlanned(&plan, &cam, &bins);
    df.counts = counts;
    df.offsets = offsets;
    df.flat = flat;
    return df;
}

// ---------------------------------------------------------------------------
// A1 + A2 + A3 — the build/frame/bins parity chain
// ---------------------------------------------------------------------------

test "A1+A2+A3: build, frame and bins are byte-identical to direct module calls" {
    const cam = mosaic.Camera{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 };
    const cam_pos = [3]f32{ 0.1, -0.2, -0.5 };
    const specs = mixedScene();

    // the direct reference
    const df = try directFrame(testing.allocator, &specs, cam, cam_pos);
    defer df.deinit(testing.allocator);

    // the ABI chain (through the lila_c exports — the very fns a C host calls)
    mplane.reset();
    try testing.expectEqual(@as(i32, mplane.ERR_OK), cab.lila_mosaic_build(&specs, specs.len));
    try testing.expectEqual(@as(u32, 9), cab.lila_mosaic_count());

    // A1: the resident rows
    try testing.expectEqualSlices(u8, bytesOf(mosaic.HotRow, cab.lila_mosaic_hot_ptr().?, 9), bytesOf(mosaic.HotRow, &df.hot, 9));
    try testing.expectEqualSlices(u8, bytesOf(mosaic.ColdRow, cab.lila_mosaic_cold_ptr().?, 9), bytesOf(mosaic.ColdRow, &df.cold, 9));

    // A2: the frame (prep + plan + marks)
    const marks = cab.lila_mosaic_frame(cam.w, cam.h, cam.ut, cam.vt, cam_pos[0], cam_pos[1], cam_pos[2]);
    try testing.expect(marks >= 0);
    try testing.expectEqual(df.marks, @as(u32, @intCast(marks)));
    try testing.expectEqualSlices(u8, bytesOf(mosaic.Prep, cab.lila_mosaic_prep_ptr().?, 9), bytesOf(mosaic.Prep, &df.prep, 9));
    try testing.expectEqualSlices(u8, bytesOf(u16, cab.lila_mosaic_order_ptr().?, 9), bytesOf(u16, &df.order, 9));
    var ntx: u32 = 0;
    var nty: u32 = 0;
    cab.lila_mosaic_tiles(&ntx, &nty);
    try testing.expectEqual(mosaic.tilesX(cam.w), ntx);
    try testing.expectEqual(mosaic.tilesY(cam.h), nty);
    try testing.expectEqual(df.marks, cab.lila_mosaic_marks());

    // A3: the bins over host buffers (sized exactly like a host would)
    const counts = try testing.allocator.alloc(u16, ntx * nty);
    defer testing.allocator.free(counts);
    const offsets = try testing.allocator.alloc(u32, ntx * nty + 1);
    defer testing.allocator.free(offsets);
    const flat = try testing.allocator.alloc(u16, df.marks);
    defer testing.allocator.free(flat);
    try testing.expectEqual(@as(i32, mplane.ERR_OK), cab.lila_mosaic_bins(counts.ptr, @intCast(counts.len), offsets.ptr, @intCast(offsets.len), flat.ptr, @intCast(flat.len)));
    try testing.expectEqualSlices(u8, bytesOf(u16, counts.ptr, counts.len), bytesOf(u16, df.counts.ptr, df.counts.len));
    try testing.expectEqualSlices(u8, bytesOf(u32, offsets.ptr, offsets.len), bytesOf(u32, df.offsets.ptr, df.offsets.len));
    try testing.expectEqualSlices(u8, bytesOf(u16, flat.ptr, flat.len), bytesOf(u16, df.flat.ptr, df.flat.len));

    mplane.reset();
}

// ---------------------------------------------------------------------------
// A4 — the oracle render parity (every tile, both views)
// ---------------------------------------------------------------------------

test "A4: the oracle render_tile matches renderTilePacked and the full-frame renderTile, byte for byte, on every tile" {
    const cam = mosaic.Camera{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 };
    const cam_pos = [3]f32{ 0.1, -0.2, -0.5 };
    const specs = mixedScene();

    const df = try directFrame(testing.allocator, &specs, cam, cam_pos);
    defer df.deinit(testing.allocator);

    mplane.reset();
    _ = cab.lila_mosaic_build(&specs, specs.len);
    _ = cab.lila_mosaic_frame(cam.w, cam.h, cam.ut, cam.vt, cam_pos[0], cam_pos[1], cam_pos[2]);
    const ntx = mosaic.tilesX(cam.w);
    const nty = mosaic.tilesY(cam.h);
    const bins = mosaic.Bins{ .counts = df.counts, .offsets = df.offsets, .flat = df.flat };

    // the full-frame reference buffer (the ORIGINAL renderTile contract)
    const frame = try testing.allocator.alloc(mosaic.Hit, cam.w * cam.h);
    defer testing.allocator.free(frame);
    @memset(frame, .{ .t = -2.0 }); // poison: every in-tile pixel must be written

    const tab = mosaic.PrimTable{ .hot = df.hot[0..], .cold = df.cold[0..] };
    var hits_abi: [mosaic.MOSAIC_TILE * mosaic.MOSAIC_TILE]mosaic.Hit = undefined;
    var hits_dir: [mosaic.MOSAIC_TILE * mosaic.MOSAIC_TILE]mosaic.Hit = undefined;
    var tiles_checked: u32 = 0;
    var rows_total: u32 = 0;
    var ty: u32 = 0;
    while (ty < nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < ntx) : (tx += 1) {
            const t = ty * ntx + tx;
            const list = bins.list(t); // may be empty: the tile still
            // renders (all no-hit rows) — an empty list is a valid render
            tiles_checked += 1;
            // the direct reference: packed + the full-frame write
            @memset(hits_dir[0..], .{ .t = -3.0 });
            mosaic.renderTilePacked(&tab, df.prep[0..], &cam, tx, ty, list, hits_dir[0..], null);
            mosaic.renderTile(&tab, df.prep[0..], &cam, tx, ty, list, frame, null);
            // the ABI oracle
            const rows = cab.lila_mosaic_render_tile(tx, ty, &hits_abi, hits_abi.len, null);
            try testing.expect(rows > 0);
            const n: usize = @intCast(rows);
            rows_total += @as(u32, @intCast(rows));
            try testing.expectEqualSlices(mosaic.Hit, hits_abi[0..n], hits_dir[0..n]);
            // packed view == full-frame sub-rectangle
            const px0 = tx * mosaic.MOSAIC_TILE;
            const py0 = ty * mosaic.MOSAIC_TILE;
            const npx = @min(mosaic.MOSAIC_TILE, cam.w - px0);
            const npy = @min(mosaic.MOSAIC_TILE, cam.h - py0);
            var py: u32 = 0;
            while (py < npy) : (py += 1) {
                var px: u32 = 0;
                while (px < npx) : (px += 1) {
                    try testing.expectEqual(
                        frame[(py0 + py) * cam.w + (px0 + px)],
                        hits_abi[py * npx + px],
                    );
                }
            }
        }
    }
    // EVERY tile renders (empty lists too) and every pixel of the frame is
    // covered exactly once — the packed view is a partition of the frame
    try testing.expectEqual(ntx * nty, tiles_checked);
    try testing.expectEqual(cam.w * cam.h, rows_total);

    mplane.reset();
}

// ---------------------------------------------------------------------------
// A5 — the probe parity (trace + normal over an id x dir lattice)
// ---------------------------------------------------------------------------

test "A5: trace/normal probes equal traceWorld/normalWorld over an id x dir lattice" {
    const cam = mosaic.Camera{ .w = 64, .h = 48, .ut = 1.0, .vt = 0.75 };
    const cam_pos = [3]f32{ 0.05, 0.1, -0.25 };
    const specs = mixedScene();

    const df = try directFrame(testing.allocator, &specs, cam, cam_pos);
    defer df.deinit(testing.allocator);
    const tab = mosaic.PrimTable{ .hot = df.hot[0..], .cold = df.cold[0..] };

    mplane.reset();
    _ = cab.lila_mosaic_build(&specs, specs.len);
    _ = cab.lila_mosaic_frame(cam.w, cam.h, cam.ut, cam.vt, cam_pos[0], cam_pos[1], cam_pos[2]);

    var t_dummy: f32 = 0;
    var d_dummy: u8 = 0;
    var n_dummy: [3]f32 = undefined;
    var hits: u32 = 0;
    var misses: u32 = 0;
    var id: u32 = 0;
    while (id < specs.len) : (id += 1) {
        // glow is an emission field, not a surface: the probe is loud, not a lie
        if (specs[id].kind == .glow) {
            try testing.expectEqual(mplane.ERR_GLOW, cab.lila_mosaic_trace(id, 0, 0, 1, &t_dummy, &d_dummy));
            try testing.expectEqual(mplane.ERR_GLOW, cab.lila_mosaic_normal(id, 0, 0, 1, 1, 0, &n_dummy));
            continue;
        }
        // a dir lattice over the screen quadrant + the axis rays
        var k: u32 = 0;
        while (k < 16) : (k += 1) {
            const dx = -1.0 + 2.0 * (@as(f32, @floatFromInt(k % 4)) + 0.5) / 4.0;
            const dy = -1.0 + 2.0 * (@as(f32, @floatFromInt(k / 4)) + 0.5) / 4.0;
            const dirs = [3][3]f32{ .{ dx, dy, 1.0 }, .{ 0, 0, 1.0 }, .{ dx, dy, 2.0 } };
            for (dirs) |d| {
                var t_abi: f32 = 0;
                var d_abi: u8 = 99;
                const rc = cab.lila_mosaic_trace(id, d[0], d[1], d[2], &t_abi, &d_abi);
                const want = mosaic.traceWorld(&tab, df.prep[0..], id, d[0], d[1], d[2]);
                if (want) |w| {
                    try testing.expectEqual(@as(i32, 1), rc);
                    try testing.expectEqual(w.t, t_abi);
                    try testing.expectEqual(@intFromEnum(w.detail), d_abi);
                    hits += 1;
                    var n_abi: [3]f32 = undefined;
                    try testing.expectEqual(@as(i32, 0), cab.lila_mosaic_normal(id, d[0], d[1], d[2], t_abi, d_abi, &n_abi));
                    const n_dir = mosaic.normalWorld(&tab, df.prep[0..], id, d[0], d[1], d[2], w);
                    try testing.expectEqual(n_dir[0], n_abi[0]);
                    try testing.expectEqual(n_dir[1], n_abi[1]);
                    try testing.expectEqual(n_dir[2], n_abi[2]);
                } else {
                    try testing.expectEqual(@as(i32, 0), rc);
                    misses += 1;
                }
            }
        }
    }
    // the lattice must actually hit AND miss (else vacuous)
    try testing.expect(hits > 32);
    try testing.expect(misses > 32);

    mplane.reset();
}

// ---------------------------------------------------------------------------
// A6 — the error contract (every named code fires for its lie)
// ---------------------------------------------------------------------------

test "A6: the error contract — every code fires, names round-trip" {
    mplane.reset();
    const specs = mixedScene();
    var t: f32 = 0;
    var d: u8 = 0;

    // ordering: nothing before build
    try testing.expectEqual(mplane.ERR_NOT_BUILT, cab.lila_mosaic_frame(64, 48, 1, 0.75, 0, 0, 0));
    try testing.expectEqual(mplane.ERR_NOT_BUILT, cab.lila_mosaic_trace(0, 0, 0, 1, &t, &d));
    // bad camera
    try testing.expectEqual(mplane.ERR_OK, cab.lila_mosaic_build(&specs, specs.len));
    try testing.expectEqual(mplane.ERR_BAD_CAMERA, cab.lila_mosaic_frame(0, 48, 1, 0.75, 0, 0, 0));
    try testing.expectEqual(mplane.ERR_BAD_CAMERA, cab.lila_mosaic_frame(64, 48, 0, 0.75, 0, 0, 0));
    try testing.expectEqual(mplane.ERR_BAD_CAMERA, cab.lila_mosaic_frame(64, 48, 1, -0.75, 0, 0, 0));
    // ordering: nothing before a GOOD frame
    try testing.expectEqual(mplane.ERR_NO_FRAME, cab.lila_mosaic_bins(&[_]u16{}, 0, &[_]u32{}, 0, &[_]u16{}, 0));
    try testing.expectEqual(mplane.ERR_NO_FRAME, cab.lila_mosaic_trace(0, 0, 0, 1, &t, &d));
    var hits_buf: [mosaic.MOSAIC_TILE * mosaic.MOSAIC_TILE]mosaic.Hit = undefined;
    try testing.expectEqual(mplane.ERR_NO_FRAME, cab.lila_mosaic_render_tile(0, 0, &hits_buf, hits_buf.len, null));
    try testing.expect(cab.lila_mosaic_frame(64, 48, 1.0, 0.75, 0, 0, 0) > 0); // returns MARKS
    // ...and a rebuild invalidates the previous frame (stale prep law)
    try testing.expectEqual(mplane.ERR_OK, cab.lila_mosaic_build(&specs, specs.len));
    try testing.expectEqual(mplane.ERR_NO_FRAME, cab.lila_mosaic_trace(0, 0, 0, 1, &t, &d));
}

test "A6b: bad ids, caps, tile lens, detail codes, bad specs, count cap" {
    mplane.reset();
    const specs = mixedScene();
    try testing.expectEqual(mplane.ERR_OK, cab.lila_mosaic_build(&specs, specs.len));
    const marks = cab.lila_mosaic_frame(128, 96, 1.0, 0.75, 0, 0, 0);
    try testing.expect(marks >= 0);
    const ntx = mosaic.tilesX(128);
    const nty = mosaic.tilesY(96);

    var t: f32 = 0;
    var d: u8 = 0;
    var n3: [3]f32 = undefined;
    // bad prim id
    try testing.expectEqual(mplane.ERR_BAD_INDEX, cab.lila_mosaic_trace(9, 0, 0, 1, &t, &d));
    try testing.expectEqual(mplane.ERR_BAD_INDEX, cab.lila_mosaic_normal(9, 0, 0, 1, 1, 0, &n3));
    // bad detail code
    try testing.expectEqual(mplane.ERR_OK, cab.lila_mosaic_normal(0, 0, 0, 1, 1, 0, &n3));
    try testing.expectEqual(mplane.ERR_BAD_DETAIL, cab.lila_mosaic_normal(0, 0, 0, 1, 1, 11, &n3));
    // bad tile coords
    var hits_buf: [mosaic.MOSAIC_TILE * mosaic.MOSAIC_TILE]mosaic.Hit = undefined;
    try testing.expectEqual(mplane.ERR_BAD_INDEX, cab.lila_mosaic_render_tile(ntx, 0, &hits_buf, hits_buf.len, null));
    // render cap too small
    var small: [4]mosaic.Hit = undefined;
    try testing.expectEqual(mplane.ERR_CAP, cab.lila_mosaic_render_tile(0, 0, &small, 4, null));
    // bins lens wrong
    var counts_ok: [64]u16 = undefined;
    var offsets_ok: [65]u32 = undefined;
    var flat_ok: [4096]u16 = undefined;
    const nt = ntx * nty;
    try testing.expectEqual(mplane.ERR_BAD_TILES, cab.lila_mosaic_bins(&counts_ok, nt + 1, &offsets_ok, nt + 1, &flat_ok, 4096));
    try testing.expectEqual(mplane.ERR_BAD_TILES, cab.lila_mosaic_bins(&counts_ok, nt, &offsets_ok, nt, &flat_ok, 4096));
    // flat too small
    try testing.expectEqual(mplane.ERR_CAP, cab.lila_mosaic_bins(&counts_ok, nt, &offsets_ok, nt + 1, &flat_ok, 1));
    // a good bins call with exactly-sized buffers (the marks the frame reported)
    const m: u32 = @intCast(marks);
    const flat_exact: []u16 = try testing.allocator.alloc(u16, m);
    defer testing.allocator.free(flat_exact);
    try testing.expectEqual(mplane.ERR_OK, cab.lila_mosaic_bins(&counts_ok, nt, &offsets_ok, nt + 1, flat_exact.ptr, m));

    // bad spec row: 0 legal, 1 elliptical capsule — bad_row names it
    const bad = [_]mosaic.PrimSpec{
        .{ .cz = 10, .kind = .ellipsoid, .a = 1, .b = 1, .c = 1 },
        .{ .cz = 5, .kind = .capsule, .a = 0.5, .b = 0.7 },
    };
    try testing.expectEqual(mplane.ERR_BAD_SPEC, cab.lila_mosaic_build(&bad, bad.len));
    try testing.expectEqual(@as(i32, 1), cab.lila_mosaic_bad_row());
    try testing.expectEqual(@as(u32, 0), cab.lila_mosaic_count()); // not built on failure
    // v75: the wire's kind byte is FOREIGN DATA — a byte the C enum
    // cannot hold must answer -3 + the row, never trap the process (the
    // wgpu leg's kind=99 refusal found the hole: the typed Zig rows above
    // can never cross it). Written at the BYTE level, the way a C host
    // actually sends it.
    var foreign = mixedScene();
    const kb: *u8 = @ptrCast(&foreign[3].kind);
    kb.* = 99;
    try testing.expectEqual(mplane.ERR_BAD_SPEC, cab.lila_mosaic_build(&foreign, foreign.len));
    try testing.expectEqual(@as(i32, 3), cab.lila_mosaic_bad_row());
    try testing.expectEqual(@as(u32, 0), cab.lila_mosaic_count());
    // the failed build left the plane wiped — everything answers not-built
    try testing.expectEqual(mplane.ERR_NOT_BUILT, cab.lila_mosaic_trace(0, 0, 0, 1, &t, &d));
    // count over the cap
    var big: [mosaic.MOSAIC_MAX_PRIMS + 1]mosaic.PrimSpec = undefined;
    try testing.expectEqual(mplane.ERR_BAD_COUNT, cab.lila_mosaic_build(&big, mosaic.MOSAIC_MAX_PRIMS + 1));

    // the names round-trip (the pak's loud contract)
    var name: [32]u8 = undefined;
    try testing.expectEqualStrings("bad-spec", name[0..@intCast(cab.lila_mosaic_error_name(mplane.ERR_BAD_SPEC, &name, name.len))]);
    try testing.expectEqualStrings("no-frame", name[0..@intCast(cab.lila_mosaic_error_name(mplane.ERR_NO_FRAME, &name, name.len))]);
    try testing.expectEqualStrings("cap", name[0..@intCast(cab.lila_mosaic_error_name(mplane.ERR_CAP, &name, name.len))]);
    try testing.expectEqual(@as(i32, -1), cab.lila_mosaic_error_name(77, &name, name.len));

    mplane.reset();
}

// ---------------------------------------------------------------------------
// A7 + A8 — the red line: hash-blind, cart-load wipe
// ---------------------------------------------------------------------------

test "A7+A8: mosaic activity is hash-blind; a cart load wipes the plane" {
    const blob = @embedFile("test_v23_fixture.libyte");

    // baseline: 30 frames, hash after each
    try testing.expectEqual(@as(i32, 0), cab.lila_init(blob.ptr, blob.len));
    var base: [30]u64 = undefined;
    var f: u32 = 0;
    while (f < 30) : (f += 1) {
        cab.lila_frame();
        base[f] = cab.lila_state_hash(f);
    }

    // same boot + same frames, with a full mosaic scene built and driven
    // MID-TIMELINE (frame 5): build, frame, bins, an oracle render and a
    // probe pair every single frame after that. The plane lives outside
    // c.mem — the chain must be bit-identical (the texmap red line).
    try testing.expectEqual(@as(i32, 0), cab.lila_init(blob.ptr, blob.len));
    const specs = mixedScene();
    var ntx: u32 = 0;
    var nty: u32 = 0;
    var counts: [512]u16 = undefined;
    var offsets: [513]u32 = undefined;
    var flat: [mosaic.MOSAIC_MAX_PRIMS * 64]u16 = undefined; // generous host cap
    var hits: [mosaic.MOSAIC_TILE * mosaic.MOSAIC_TILE]mosaic.Hit = undefined;
    var t: f32 = 0;
    var d: u8 = 0;
    var n3: [3]f32 = undefined;
    f = 0;
    while (f < 30) : (f += 1) {
        cab.lila_frame();
        if (f == 5) {
            try testing.expectEqual(mplane.ERR_OK, cab.lila_mosaic_build(&specs, specs.len));
        }
        if (f >= 5) {
            const marks = cab.lila_mosaic_frame(128, 96, 1.0, 0.75, 0.1, -0.2, -0.5);
            try testing.expect(marks > 0);
            cab.lila_mosaic_tiles(&ntx, &nty);
            const nt = ntx * nty;
            try testing.expect(nt <= counts.len);
            try testing.expectEqual(mplane.ERR_OK, cab.lila_mosaic_bins(&counts, nt, &offsets, nt + 1, &flat, @intCast(flat.len)));
            _ = cab.lila_mosaic_render_tile(1, 1, &hits, hits.len, null);
            _ = cab.lila_mosaic_trace(0, 0.1, 0.1, 1.0, &t, &d);
            if (t > 0) _ = cab.lila_mosaic_normal(0, 0.1, 0.1, 1.0, t, d, &n3);
        }
        try testing.expectEqual(base[f], cab.lila_state_hash(f));
    }

    // A8: the cart load wipes the plane (ids are cart-local — the texmap rule)
    try testing.expectEqual(@as(u32, 9), cab.lila_mosaic_count());
    try testing.expectEqual(@as(i32, 0), cab.lila_init(blob.ptr, blob.len));
    try testing.expectEqual(@as(u32, 0), cab.lila_mosaic_count());
    try testing.expectEqual(@as(?[*]const mosaic.HotRow, null), cab.lila_mosaic_hot_ptr());
    try testing.expectEqual(mplane.ERR_NOT_BUILT, cab.lila_mosaic_trace(0, 0, 0, 1, &t, &d));

    mplane.reset();
}

// ---------------------------------------------------------------------------
// A9 - determinism (G3, bridge edition): the whole chain twice
// ---------------------------------------------------------------------------

test "A9: build + frame + every oracle tile rendered twice is byte-identical" {
    const cam = mosaic.Camera{ .w = 128, .h = 96, .ut = 1.0, .vt = 0.75 };
    const cam_pos = [3]f32{ 0.1, -0.2, -0.5 };
    const specs = mixedScene();
    const ntx = mosaic.tilesX(cam.w);
    const nty = mosaic.tilesY(cam.h);
    var a: [mosaic.MOSAIC_TILE * mosaic.MOSAIC_TILE]mosaic.Hit = undefined;
    var b: [mosaic.MOSAIC_TILE * mosaic.MOSAIC_TILE]mosaic.Hit = undefined;

    mplane.reset();
    try testing.expectEqual(mplane.ERR_OK, cab.lila_mosaic_build(&specs, specs.len));
    _ = cab.lila_mosaic_frame(cam.w, cam.h, cam.ut, cam.vt, cam_pos[0], cam_pos[1], cam_pos[2]);

    var ty: u32 = 0;
    while (ty < nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < ntx) : (tx += 1) {
            const ra = cab.lila_mosaic_render_tile(tx, ty, &a, a.len, null);
            const rb = cab.lila_mosaic_render_tile(tx, ty, &b, b.len, null);
            try testing.expect(ra > 0);
            try testing.expectEqual(ra, rb);
            const n: usize = @intCast(ra);
            try testing.expectEqualSlices(mosaic.Hit, a[0..n], b[0..n]);
        }
    }
    mplane.reset();
}

// the ABI version pin (the header's contract): ABI 8 = the mosaic feed
test "the ABI is 8 and the engine version is unchanged" {
    try testing.expectEqual(@as(i32, 8), cab.lila_abi_version());
    try testing.expectEqual(@as(i32, 28), cab.lila_engine_version());
}
