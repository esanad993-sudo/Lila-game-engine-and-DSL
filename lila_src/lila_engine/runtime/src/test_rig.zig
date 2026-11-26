//! test_rig — v63 THE TYPED RIG VIEWS (the decoded-views-for-non-MESH-
//! sections backlog item, closed): the RIG1 contract's runtime reader.
//!
//! THE CLAIMS PINNED HERE:
//!   1. CROSS-PRODUCER: the ENGINE loads what the COMPILER seals — the
//!      committed fixture is a REAL lilac-forged .lilapak (demo/
//!      forge_multirig, LMAN + MESH#0 + RIG1#0 + MESH#1 + RIG1#1), the
//!      per-mesh-skin v62 pack: TWO rigs served as TYPED VIEWS, every
//!      pointer inside the borrowed buffer (the zero-copy claim).
//!   2. THE JOIN: rig_mesh/mesh_rig both directions; a static-only pak
//!      (the v49 fixture: MESH x2, no RIG1) reads rig_count == 0 and
//!      mesh_rig == -1 for every mesh — the mixed-file law's runtime
//!      face, and the ADDITIVE claim (pre-v63 behavior unchanged).
//!   3. THE RIG1 CONTRACT: every lie fires BY CODE — magic, joint count
//!      (0 and 257), the PAIRING (unpaired rig, duplicated RIG1 index,
//!      ambiguous duplicated MESH index), truncation (short AND
//!      trailing), the CROSS-SECTION (a coherent lie with resized rows),
//!      parents (OOB and not-parents-first), non-finite chassis cells,
//!      influence joint range, and the quant law (a row off 256) — each
//!      a COHERENT lie (digests recomputed so the shallow layers pass).
//!   4. THE VIEWS: joint/vert counts, parents, the column-major IBM
//!      cells, rest TR/RQ, and the 12B influence rows — pinned against
//!      the v62 fixture's own hand-derived table (the arm: the v61 rig
//!      verbatim; the leg: the DISTINCT translation IBM + rigid rows).
//!   5. THE NAMES: every code's text is the loud contract (the probes
//!      and negtests grep these strings), and the ledger -1..-36 has no
//!      gaps.

const std = @import("std");
const testing = std.testing;
const pak = @import("pak.zig");

/// The committed fixture — a REAL lilac-forged pak (demo/forge_multirig's
/// game.lilapak, byte-identical copy): the v62 per-mesh-skin pack. The
/// suite proves the ENGINE loads what the COMPILER seals.
const FIXTURE = @embedFile("test_rig_fixture.lilapak");

/// The v49 pack fixture (test_pak's own): MESH x2, NO RIG1 — the
/// static-only case. rig_count == 0, every mesh reads rig == -1.
const STATIC = @embedFile("test_pak_fixture.lilapak");

/// The arm rig's influence rows, as LANDED (post-weld order — the bytes
/// the typed views serve; the pure source table lives in the probe and
/// the gen --check): 'arm' carries the v61 rigstrip content verbatim.
const ARM_WANT_J = [8][4]u8{
    .{ 0, 2, 2, 2 }, .{ 0, 1, 2, 2 }, .{ 2, 0, 1, 2 }, .{ 1, 2, 2, 2 },
    .{ 0, 1, 2, 2 }, .{ 0, 2, 2, 2 }, .{ 2, 2, 2, 2 }, .{ 1, 2, 2, 2 },
};
const ARM_WANT_W = [8][4]u16{
    .{ 256, 0, 0, 0 }, .{ 128, 128, 0, 0 }, .{ 88, 84, 84, 0 }, .{ 128, 128, 0, 0 },
    .{ 84, 84, 88, 0 }, .{ 64, 192, 0, 0 }, .{ 256, 0, 0, 0 }, .{ 256, 0, 0, 0 },
};

// ---------------- the toy builders (hand-placed, pak.rs layout) ----------------

/// A minimal VALID FGM1 (test_pak's own shape): 3 verts, 1 tri, 1
/// meshlet, 0 LODs — 124 bytes.
fn toyFgm1() [124]u8 {
    var f = [_]u8{0} ** 124;
    @memcpy(f[0..4], "FGM1");
    std.mem.writeInt(u32, f[4..8], 3, .little);
    std.mem.writeInt(u32, f[8..12], 1, .little);
    for (0..3) |k| std.mem.writeInt(u32, f[12 + k * 4 ..][0..4], @bitCast(@as(f32, 0.0)), .little);
    for (0..3) |k| std.mem.writeInt(u32, f[24 + k * 4 ..][0..4], @bitCast(@as(f32, 16.0)), .little);
    for (0..3) |v| f[36 + v * 12] = @intCast(v);
    std.mem.writeInt(u32, f[72..76], 0, .little);
    std.mem.writeInt(u32, f[76..80], 1, .little);
    std.mem.writeInt(u32, f[80..84], 2, .little);
    std.mem.writeInt(u32, f[84..88], 1, .little);
    std.mem.writeInt(u32, f[88..92], 0, .little);
    std.mem.writeInt(u32, f[92..96], 1, .little);
    std.mem.writeInt(u32, f[96..100], 0, .little);
    std.mem.writeInt(u32, f[100..104], 3, .little);
    std.mem.writeInt(u32, f[116..120], @bitCast(@as(f32, 8.0)), .little);
    std.mem.writeInt(u32, f[120..124], 0, .little);
    return f;
}

/// A minimal VALID RIG1 pairing toyFgm1's 3 verts: 2 joints —
/// "RIG1", jc=2, vc=3, parents [-1,0], IBM translations (1,2,3)/(4,5,6),
/// rest TR (7,8,9)/(10,11,12), identity rest RQs, 3 influence rows.
/// Layout: 12 + 2*96 + 3*12 = 240 bytes:
///   magic 0..4, jc 4..8, vc 8..12, parents 12..20, IBM0 20..84,
///   IBM1 84..148, rest_tr 148..172, rest_rq 172..204, jw 204..240.
fn toyRig1() [240]u8 {
    var f = [_]u8{0} ** 240;
    @memcpy(f[0..4], "RIG1");
    std.mem.writeInt(u32, f[4..8], 2, .little); // joint_count
    std.mem.writeInt(u32, f[8..12], 3, .little); // vert_count (== toyFgm1's)
    std.mem.writeInt(i32, f[12..16], -1, .little); // parents
    std.mem.writeInt(i32, f[16..20], 0, .little);
    // IBM0 @20: identity, translation (1,2,3) in cells 12/13/14
    for (0..4) |k| std.mem.writeInt(u32, f[20 + k * 5 * 4 ..][0..4], @bitCast(@as(f32, 1.0)), .little); // diag
    std.mem.writeInt(u32, f[20 + 12 * 4 ..][0..4], @bitCast(@as(f32, 1.0)), .little);
    std.mem.writeInt(u32, f[20 + 13 * 4 ..][0..4], @bitCast(@as(f32, 2.0)), .little);
    std.mem.writeInt(u32, f[20 + 14 * 4 ..][0..4], @bitCast(@as(f32, 3.0)), .little);
    std.mem.writeInt(u32, f[20 + 15 * 4 ..][0..4], @bitCast(@as(f32, 1.0)), .little);
    // IBM1 @84: identity, translation (4,5,6)
    for (0..4) |k| std.mem.writeInt(u32, f[84 + k * 5 * 4 ..][0..4], @bitCast(@as(f32, 1.0)), .little);
    std.mem.writeInt(u32, f[84 + 12 * 4 ..][0..4], @bitCast(@as(f32, 4.0)), .little);
    std.mem.writeInt(u32, f[84 + 13 * 4 ..][0..4], @bitCast(@as(f32, 5.0)), .little);
    std.mem.writeInt(u32, f[84 + 14 * 4 ..][0..4], @bitCast(@as(f32, 6.0)), .little);
    std.mem.writeInt(u32, f[84 + 15 * 4 ..][0..4], @bitCast(@as(f32, 1.0)), .little);
    // rest TR @148: (7,8,9), (10,11,12)
    const trs = [6]f32{ 7, 8, 9, 10, 11, 12 };
    for (0..6) |k| std.mem.writeInt(u32, f[148 + k * 4 ..][0..4], @bitCast(trs[k]), .little);
    // rest RQ @172: identity quats xyzw
    for (0..2) |j| {
        std.mem.writeInt(u32, f[172 + j * 16 ..][0..4], @bitCast(@as(f32, 0.0)), .little);
        std.mem.writeInt(u32, f[172 + j * 16 + 4 ..][0..4], @bitCast(@as(f32, 0.0)), .little);
        std.mem.writeInt(u32, f[172 + j * 16 + 8 ..][0..4], @bitCast(@as(f32, 0.0)), .little);
        std.mem.writeInt(u32, f[172 + j * 16 + 12 ..][0..4], @bitCast(@as(f32, 1.0)), .little);
    }
    // jw @204: 3 rows — rigid, halves, thirds (the residual absorption)
    f[204] = 0;
    std.mem.writeInt(u16, f[208..210], 256, .little);
    f[216] = 1;
    f[217] = 0;
    std.mem.writeInt(u16, f[220..222], 128, .little);
    std.mem.writeInt(u16, f[222..224], 128, .little);
    f[228] = 0;
    f[229] = 1;
    std.mem.writeInt(u16, f[232..234], 84, .little);
    std.mem.writeInt(u16, f[234..236], 84, .little);
    std.mem.writeInt(u16, f[236..238], 88, .little);
    return f;
}

const RegionSpec = struct {
    tag: [4]u8,
    index: u32,
    payload: []const u8,
};

/// Build a toy pak in-memory with ARBITRARY regions (the pak.rs layout,
/// digests computed): TOC at 48, payloads after, 16-aligned. Returns the
/// total pak length (the buffer may be larger — trailing slack is legal,
/// only region bounds are checked).
fn buildPak(out: []u8, regs: []const RegionSpec) usize {
    @memset(out, 0);
    const n = regs.len;
    @memcpy(out[0..4], "LPAK");
    std.mem.writeInt(u16, out[4..6], 1, .little);
    std.mem.writeInt(u16, out[6..8], 0, .little);
    std.mem.writeInt(u32, out[8..12], @intCast(n), .little);
    std.mem.writeInt(u32, out[12..16], 48, .little);
    var cursor: usize = 48 + n * 48;
    if (cursor % 16 != 0) cursor += 16 - (cursor % 16);
    var d: [32]u8 = undefined;
    for (regs, 0..) |spec, i| {
        const e = 48 + i * 48;
        @memcpy(out[e..][0..4], &spec.tag);
        std.mem.writeInt(u32, out[e + 4 ..][0..4], spec.index, .little);
        std.mem.writeInt(u32, out[e + 8 ..][0..4], @intCast(cursor), .little);
        std.mem.writeInt(u32, out[e + 12 ..][0..4], @intCast(spec.payload.len), .little);
        @memcpy(out[cursor..][0..spec.payload.len], spec.payload);
        std.crypto.hash.sha2.Sha256.hash(spec.payload, &d, .{});
        @memcpy(out[e + 16 ..][0..32], &d);
        cursor += spec.payload.len;
        if (cursor % 16 != 0) cursor += 16 - (cursor % 16);
    }
    // the TOC digest over the finished rows (the compiler's build order)
    std.crypto.hash.sha2.Sha256.hash(out[48 .. 48 + n * 48], &d, .{});
    @memcpy(out[16..48], &d);
    return cursor;
}

/// The default toy shape: LMAN + MESH#0 + RIG1#0 (the coherent-lie base).
fn toyRegs(fgm1: []const u8, rig1: []const u8) [3]RegionSpec {
    return .{
        .{ .tag = .{ 'L', 'M', 'A', 'N' }, .index = 0, .payload = "{\"toy\":true}" },
        .{ .tag = .{ 'M', 'E', 'S', 'H' }, .index = 0, .payload = fgm1 },
        .{ .tag = .{ 'R', 'I', 'G', '1' }, .index = 0, .payload = rig1 },
    };
}

// ---------------- the suite ----------------

test "rig: the committed multirig fixture loads and serves (cross-producer)" {
    pak.reset();
    var buf: [FIXTURE.len]u8 align(16) = undefined;
    @memcpy(&buf, FIXTURE);
    const rc = pak.load(&buf);
    try testing.expectEqual(@as(i32, 5), rc); // LMAN + MESH#0 + RIG1#0 + MESH#1 + RIG1#1

    // the join, both directions
    try testing.expectEqual(@as(i32, 2), pak.rigCount());
    try testing.expectEqual(@as(i32, 2), pak.meshCount());
    try testing.expectEqual(@as(i32, 2), pak.rigRegion(0)); // region ordinal 2
    try testing.expectEqual(@as(i32, 4), pak.rigRegion(1)); // region ordinal 4
    try testing.expectEqual(@as(i32, 0), pak.rigMesh(0));
    try testing.expectEqual(@as(i32, 1), pak.rigMesh(1));
    try testing.expectEqual(@as(i32, 0), pak.meshRig(0));
    try testing.expectEqual(@as(i32, 1), pak.meshRig(1));

    // the counts + the cross-section law, served as a view
    try testing.expectEqual(@as(i32, 3), pak.rigJointCount(0));
    try testing.expectEqual(@as(i32, 1), pak.rigJointCount(1));
    try testing.expectEqual(@as(i32, 8), pak.rigVertCount(0));
    try testing.expectEqual(@as(i32, 6), pak.rigVertCount(1));
    try testing.expectEqual(pak.meshVertCount(0), pak.rigVertCount(0));
    try testing.expectEqual(pak.meshVertCount(1), pak.rigVertCount(1));

    // the arm rig (the v61 rigstrip verbatim — the emergent cross-check):
    // parents [-1,0,1], the IBM translations, the influence table
    const arm_parents = pak.rigParents(0).?;
    try testing.expectEqual(@as(i32, -1), arm_parents[0]);
    try testing.expectEqual(@as(i32, 0), arm_parents[1]);
    try testing.expectEqual(@as(i32, 1), arm_parents[2]);
    const arm_ibms = pak.rigIbms(0).?;
    // slot0 (node0 root): identity, translation (0,0,0)
    try testing.expectEqual(@as(f32, 1.0), arm_ibms[0]);
    try testing.expectEqual(@as(f32, 0.0), arm_ibms[12]);
    try testing.expectEqual(@as(f32, 0.0), arm_ibms[13]);
    try testing.expectEqual(@as(f32, 0.0), arm_ibms[14]);
    // slot1 (node1): translation (-2,0,0); slot2 (node2): (-2,-2,0)
    try testing.expectEqual(@as(f32, -2.0), arm_ibms[16 + 12]);
    try testing.expectEqual(@as(f32, 0.0), arm_ibms[16 + 13]);
    try testing.expectEqual(@as(f32, 0.0), arm_ibms[16 + 14]);
    try testing.expectEqual(@as(f32, -2.0), arm_ibms[32 + 12]);
    try testing.expectEqual(@as(f32, -2.0), arm_ibms[32 + 13]);
    try testing.expectEqual(@as(f32, 0.0), arm_ibms[32 + 14]);
    // the influence table, row for row (the hand-derived v61 table)
    const arm_jw = pak.rigInfluences(0).?;
    for (0..8) |v| {
        try testing.expectEqual(ARM_WANT_J[v], arm_jw[v].joints);
        try testing.expectEqual(ARM_WANT_W[v], arm_jw[v].weights);
    }

    // the leg rig: 1 joint, the DISTINCT translation IBM (0,0,-4), the
    // foot's own rest TR (0,0,4), identity rest RQ, 6 rigid rows
    const leg_parents = pak.rigParents(1).?;
    try testing.expectEqual(@as(i32, -1), leg_parents[0]);
    const leg_ibms = pak.rigIbms(1).?;
    try testing.expectEqual(@as(f32, 0.0), leg_ibms[12]);
    try testing.expectEqual(@as(f32, 0.0), leg_ibms[13]);
    try testing.expectEqual(@as(f32, -4.0), leg_ibms[14]);
    const leg_tr = pak.rigRestTr(1).?;
    try testing.expectEqual(@as(f32, 0.0), leg_tr[0]);
    try testing.expectEqual(@as(f32, 0.0), leg_tr[1]);
    try testing.expectEqual(@as(f32, 4.0), leg_tr[2]);
    const leg_rq = pak.rigRestRq(1).?;
    try testing.expectEqual(@as(f32, 0.0), leg_rq[0]);
    try testing.expectEqual(@as(f32, 0.0), leg_rq[1]);
    try testing.expectEqual(@as(f32, 0.0), leg_rq[2]);
    try testing.expectEqual(@as(f32, 1.0), leg_rq[3]);
    const leg_jw = pak.rigInfluences(1).?;
    for (0..6) |v| {
        try testing.expectEqual([4]u8{ 0, 0, 0, 0 }, leg_jw[v].joints);
        try testing.expectEqual([4]u16{ 256, 0, 0, 0 }, leg_jw[v].weights);
    }

    // zero-copy: every served pointer lands inside the borrowed buffer
    try testing.expect(@intFromPtr(arm_parents) >= @intFromPtr(&buf));
    try testing.expect(@intFromPtr(arm_parents) + 12 <= @intFromPtr(&buf) + buf.len);
    try testing.expect(@intFromPtr(arm_ibms) >= @intFromPtr(&buf));
    try testing.expect(@intFromPtr(arm_ibms) + 3 * 16 * 4 <= @intFromPtr(&buf) + buf.len);
    try testing.expect(@intFromPtr(arm_jw) >= @intFromPtr(&buf));
    try testing.expect(@intFromPtr(arm_jw) + 8 * 12 <= @intFromPtr(&buf) + buf.len);
    try testing.expect(@intFromPtr(leg_jw) >= @intFromPtr(&buf));
    try testing.expect(@intFromPtr(leg_jw) + 6 * 12 <= @intFromPtr(&buf) + buf.len);

    // the reload identity: a second load re-derives the same views (the
    // stale-plane class — a failed reload leaves nothing installed)
    const first_rig_mesh_1 = pak.rigMesh(1);
    try testing.expectEqual(@as(i32, 5), pak.load(&buf));
    try testing.expectEqual(@as(i32, 2), pak.rigCount());
    try testing.expectEqual(first_rig_mesh_1, pak.rigMesh(1));
    try testing.expectEqual(@as(f32, -4.0), pak.rigIbms(1).?[14]);
    pak.reset();
    try testing.expectEqual(pak.ERR_NOT_LOADED, pak.rigCount());
    try testing.expect(pak.rigParents(0) == null);
}

test "rig: a static-only pak reads zero rigs (the additive claim)" {
    pak.reset();
    var buf: [STATIC.len]u8 align(16) = undefined;
    @memcpy(&buf, STATIC);
    try testing.expect(pak.load(&buf) > 0);
    // the v49 fixture carries MESH x2 and NO RIG1: zero rigs, every mesh
    // STATIC — the pre-v63 behavior, unchanged (the mixed-file law's
    // runtime face: -1 is the prop's answer, not an error)
    try testing.expectEqual(@as(i32, 0), pak.rigCount());
    const nm = pak.meshCount();
    try testing.expect(nm >= 1);
    var m: u32 = 0;
    while (m < @as(u32, @intCast(nm))) : (m += 1) {
        try testing.expectEqual(@as(i32, -1), pak.meshRig(m));
    }
    // not loaded / OOB / static all serve the SAME "no answer" -1 (the
    // mesh-query convention); the contract codes live at load time
    try testing.expectEqual(@as(i32, -1), pak.meshRig(99));
    pak.reset();
    try testing.expectEqual(pak.ERR_NOT_LOADED, pak.rigCount());
    try testing.expectEqual(pak.ERR_NOT_LOADED, pak.meshRig(0));
    try testing.expectEqual(pak.ERR_NOT_LOADED, pak.rigJointCount(0));
    try testing.expectEqual(pak.ERR_NOT_LOADED, pak.rigVertCount(0));
    try testing.expect(pak.rigIbms(0) == null);
    try testing.expect(pak.rigRestTr(0) == null);
    try testing.expect(pak.rigRestRq(0) == null);
    try testing.expect(pak.rigInfluences(0) == null);
}

test "rig: a well-formed toy pak loads and serves the typed views" {
    pak.reset();
    const f = toyFgm1();
    const g = toyRig1();
    var toy: [4096]u8 align(16) = undefined;
    const regs = toyRegs(&f, &g);
    const len = buildPak(&toy, &regs);
    try testing.expectEqual(@as(i32, 3), pak.load(toy[0..len]));
    try testing.expectEqual(@as(i32, 1), pak.rigCount());
    try testing.expectEqual(@as(i32, 1), pak.meshCount());
    try testing.expectEqual(@as(i32, 2), pak.rigRegion(0));
    try testing.expectEqual(@as(i32, 0), pak.rigMesh(0));
    try testing.expectEqual(@as(i32, 0), pak.meshRig(0));
    try testing.expectEqual(@as(i32, 2), pak.rigJointCount(0));
    try testing.expectEqual(@as(i32, 3), pak.rigVertCount(0));

    // the chassis, field for field, against the hand-placed bytes
    const parents = pak.rigParents(0).?;
    try testing.expectEqual(@as(i32, -1), parents[0]);
    try testing.expectEqual(@as(i32, 0), parents[1]);
    const ibms = pak.rigIbms(0).?;
    try testing.expectEqual(@as(f32, 1.0), ibms[0]);
    try testing.expectEqual(@as(f32, 1.0), ibms[5]);
    try testing.expectEqual(@as(f32, 1.0), ibms[10]);
    try testing.expectEqual(@as(f32, 1.0), ibms[12]);
    try testing.expectEqual(@as(f32, 2.0), ibms[13]);
    try testing.expectEqual(@as(f32, 3.0), ibms[14]);
    try testing.expectEqual(@as(f32, 1.0), ibms[15]);
    try testing.expectEqual(@as(f32, 4.0), ibms[16 + 12]);
    try testing.expectEqual(@as(f32, 5.0), ibms[16 + 13]);
    try testing.expectEqual(@as(f32, 6.0), ibms[16 + 14]);
    const tr = pak.rigRestTr(0).?;
    try testing.expectEqual(@as(f32, 7.0), tr[0]);
    try testing.expectEqual(@as(f32, 8.0), tr[1]);
    try testing.expectEqual(@as(f32, 9.0), tr[2]);
    try testing.expectEqual(@as(f32, 10.0), tr[3]);
    try testing.expectEqual(@as(f32, 11.0), tr[4]);
    try testing.expectEqual(@as(f32, 12.0), tr[5]);
    const rq = pak.rigRestRq(0).?;
    for (0..2) |j| {
        try testing.expectEqual(@as(f32, 0.0), rq[j * 4]);
        try testing.expectEqual(@as(f32, 0.0), rq[j * 4 + 1]);
        try testing.expectEqual(@as(f32, 0.0), rq[j * 4 + 2]);
        try testing.expectEqual(@as(f32, 1.0), rq[j * 4 + 3]);
    }
    // the influence rows: rigid, halves, thirds — every row sums to 256
    const jw = pak.rigInfluences(0).?;
    try testing.expectEqual([4]u8{ 0, 0, 0, 0 }, jw[0].joints);
    try testing.expectEqual([4]u16{ 256, 0, 0, 0 }, jw[0].weights);
    try testing.expectEqual([4]u8{ 1, 0, 0, 0 }, jw[1].joints);
    try testing.expectEqual([4]u16{ 128, 128, 0, 0 }, jw[1].weights);
    try testing.expectEqual([4]u8{ 0, 1, 0, 0 }, jw[2].joints);
    try testing.expectEqual([4]u16{ 84, 84, 88, 0 }, jw[2].weights);
    pak.reset();
}

test "rig: coherent RIG1 lies fire the named deep checks" {
    pak.reset();
    const f = toyFgm1();
    var toy: [4096]u8 align(16) = undefined;

    // (a) magic lie
    var ga = toyRig1();
    @memcpy(ga[0..4], "XIG1");
    var regs = toyRegs(&f, &ga);
    var len = buildPak(&toy, &regs);
    try testing.expectEqual(pak.ERR_RIG1_MAGIC, pak.load(toy[0..len]));

    // (b) joint count 0
    var gb = toyRig1();
    std.mem.writeInt(u32, gb[4..8], 0, .little);
    regs = toyRegs(&f, &gb);
    len = buildPak(&toy, &regs);
    try testing.expectEqual(pak.ERR_RIG1_JOINTS, pak.load(toy[0..len]));

    // (b2) joint count 257 — past the u8 slot space (a FORMAT law)
    var gb2 = toyRig1();
    std.mem.writeInt(u32, gb2[4..8], 257, .little);
    regs = toyRegs(&f, &gb2);
    len = buildPak(&toy, &regs);
    try testing.expectEqual(pak.ERR_RIG1_JOINTS, pak.load(toy[0..len]));

    // (c) RIG1#7 without MESH#7 (the pairing law's unpaired face)
    var gc = toyRig1();
    regs = toyRegs(&f, &gc);
    regs[2].index = 7;
    len = buildPak(&toy, &regs);
    try testing.expectEqual(pak.ERR_RIG1_PAIR, pak.load(toy[0..len]));

    // (c2) two RIG1#0 (the duplicated-rig face)
    var gc2 = toyRig1();
    regs = toyRegs(&f, &gc2);
    len = buildPak(&toy, &regs);
    var four: [4096]u8 align(16) = undefined;
    const regs4 = [_]RegionSpec{
        regs[0], regs[1], regs[2],
        .{ .tag = .{ 'R', 'I', 'G', '1' }, .index = 0, .payload = &gc2 },
    };
    len = buildPak(&four, &regs4);
    try testing.expectEqual(pak.ERR_RIG1_PAIR, pak.load(four[0..len]));

    // (c3) two MESH#0 + RIG1#0 (the ambiguous-pairing face)
    const regs5 = [_]RegionSpec{
        regs[0], regs[1],
        .{ .tag = .{ 'M', 'E', 'S', 'H' }, .index = 0, .payload = &f },
        regs[2],
    };
    len = buildPak(&four, &regs5);
    try testing.expectEqual(pak.ERR_RIG1_PAIR, pak.load(four[0..len]));

    // (d) truncation: the region ends one byte short
    var gd: [239]u8 = undefined;
    const ggood = toyRig1();
    @memcpy(&gd, ggood[0..239]);
    regs = toyRegs(&f, &gd);
    len = buildPak(&toy, &regs);
    try testing.expectEqual(pak.ERR_RIG1_TRUNCATED, pak.load(toy[0..len]));

    // (d2) a trailing EXTRA byte inside the region
    var ge: [241]u8 = undefined;
    @memcpy(ge[0..240], &ggood);
    ge[240] = 0;
    regs = toyRegs(&f, &ge);
    len = buildPak(&toy, &regs);
    try testing.expectEqual(pak.ERR_RIG1_TRUNCATED, pak.load(toy[0..len]));

    // (e) the cross-section law as a COHERENT lie: vc 3 -> 2 AND the jw
    // array resized to match (the extent lands exactly — only the join
    // with the paired MESH's own count catches it)
    var ge2: [228]u8 = undefined;
    @memcpy(ge2[0..204], ggood[0..204]);
    std.mem.writeInt(u32, ge2[8..12], 2, .little); // vc := 2
    @memcpy(ge2[204..228], ggood[204..228]); // 2 rows ride (1 dropped)
    regs = toyRegs(&f, &ge2);
    len = buildPak(&toy, &regs);
    try testing.expectEqual(pak.ERR_RIG1_CROSS, pak.load(toy[0..len]));

    // (f) parent OOB: parent[1] = 5 over 2 joints
    var gf = toyRig1();
    std.mem.writeInt(i32, gf[16..20], 5, .little);
    regs = toyRegs(&f, &gf);
    len = buildPak(&toy, &regs);
    try testing.expectEqual(pak.ERR_RIG1_PARENT, pak.load(toy[0..len]));

    // (f2) not parents-first: parent[1] = 1 (self-parenting — the parent
    // sits at the child's own slot, never an earlier one)
    var gf2 = toyRig1();
    std.mem.writeInt(i32, gf2[16..20], 1, .little);
    regs = toyRegs(&f, &gf2);
    len = buildPak(&toy, &regs);
    try testing.expectEqual(pak.ERR_RIG1_PARENT, pak.load(toy[0..len]));

    // (g) a non-finite IBM cell
    var gg = toyRig1();
    std.mem.writeInt(u32, gg[20 + 12 * 4 ..][0..4], @bitCast(std.math.nan(f32)), .little);
    regs = toyRegs(&f, &gg);
    len = buildPak(&toy, &regs);
    try testing.expectEqual(pak.ERR_RIG1_NONFINITE, pak.load(toy[0..len]));

    // (g2) a non-finite rest-rq cell
    var gg2 = toyRig1();
    std.mem.writeInt(u32, gg2[172 + 12 ..][0..4], @bitCast(std.math.inf(f32)), .little);
    regs = toyRegs(&f, &gg2);
    len = buildPak(&toy, &regs);
    try testing.expectEqual(pak.ERR_RIG1_NONFINITE, pak.load(toy[0..len]));

    // (h) influence joint slot out of range: row 1 slot 0 = 2 over 2 joints
    var gh = toyRig1();
    gh[216] = 2;
    regs = toyRegs(&f, &gh);
    len = buildPak(&toy, &regs);
    try testing.expectEqual(pak.ERR_RIG1_JOINT_RANGE, pak.load(toy[0..len]));

    // (i) the quant law: row 1 sums to 240, not 256
    var gi = toyRig1();
    std.mem.writeInt(u16, gi[220..222], 112, .little); // 112 + 128 = 240
    regs = toyRegs(&f, &gi);
    len = buildPak(&toy, &regs);
    try testing.expectEqual(pak.ERR_RIG1_WEIGHT_SUM, pak.load(toy[0..len]));

    // every failed load installed NOTHING
    try testing.expectEqual(pak.ERR_NOT_LOADED, pak.rigCount());
    pak.reset();
}

test "rig: the error-name ledger is complete (-1..-36, no gaps)" {
    var buf: [160]u8 = undefined;
    // every code has a name (the full ledger)
    var code: i32 = -1;
    while (code >= -36) : (code -= 1) {
        try testing.expect(pak.errorName(code, &buf) > 0);
    }
    try testing.expectEqual(@as(i32, -1), pak.errorName(0, &buf));
    try testing.expectEqual(@as(i32, -1), pak.errorName(-37, &buf));
    // the v63 texts verbatim (the probes and negtests grep these)
    const cases = [_]struct { code: i32, text: []const u8 }{
        .{ .code = pak.ERR_RIG1_PAIR, .text = "pak: RIG1/MESH pairing violated (RIG1#i completes exactly one MESH#i)" },
        .{ .code = pak.ERR_RIG1_CROSS, .text = "pak: RIG1 vert count != the paired MESH's (the cross-section law)" },
        .{ .code = pak.ERR_RIG1_WEIGHT_SUM, .text = "pak: RIG1 influence row does not sum to 256 (the quant law)" },
        .{ .code = pak.ERR_RIG1_NONFINITE, .text = "pak: RIG1 non-finite IBM or rest TR/RQ cell" },
    };
    for (cases) |case| {
        const n = pak.errorName(case.code, &buf);
        try testing.expect(n > 0);
        try testing.expectEqualSlices(u8, case.text, buf[0..@intCast(n)]);
    }
}
