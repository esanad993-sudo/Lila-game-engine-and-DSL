//! test_pak — the v49 pack plane's invariants (P26.1: region manifests +
//! FGM1's runtime consumer).
//!
//! THE CLAIMS PINNED HERE:
//!   1. CROSS-PRODUCER: the ENGINE loads what the COMPILER seals — the
//!      committed fixture is a REAL lilac-forged .lilapak (demo/forge_pak,
//!      LMAN + the texture/atlas family + MESH x2), loaded and served
//!      end-to-end, every region's served pointer inside the borrowed
//!      buffer (the zero-copy claim, bounds-checked).
//!   2. THE LOCK CHAIN: TOC digest, per-region sha256, alignment,
//!      bounds, overlap — each fires BY CODE, and a coherent lie (digests
//!      recomputed so the shallow layers pass) still dies at the named
//!      deep check. A failed load installs NOTHING.
//!   3. THE FGM1 CONTRACT: layout arithmetic (truncation both ways),
//!      empty, non-finite bbox/meshlet/LOD bounds, index range, meshlet
//!      range lies, and the TRI/VERT TILING walks (the writer partitions
//!      the streams; a gap or overlap is a tamper signature).
//!   4. THE VIEWS: counts, packed rows, indices, the 32-byte MeshletView
//!      table (byte-identity with the FGM1 rows), the repacked LOD
//!      ladder + id list, the bbox — against hand-placed bytes.
//!   5. THE NAMES: every code's text is the loud contract (the probes
//!      and negtests grep these strings).

const std = @import("std");
const testing = std.testing;
const pak = @import("pak.zig");

/// The committed fixture — a REAL lilac-forged pak (demo/forge_pak's
/// game.lilapak, byte-identical copy). The suite proves the ENGINE loads
/// what the COMPILER seals: the cross-producer proof, in one binary.
const FIXTURE = @embedFile("test_pak_fixture.lilapak");

/// A minimal VALID FGM1: 3 verts, 1 tri, 1 meshlet, 0 LODs — every field
/// hand-placed per the writer's layout. Region len == 124:
///   verts 36..72, idx 72..84, n_meshlets 84..88, row 88..120, n_lods 120..124.
fn toyFgm1() [124]u8 {
    var f = [_]u8{0} ** 124;
    @memcpy(f[0..4], "FGM1");
    std.mem.writeInt(u32, f[4..8], 3, .little); // n_verts
    std.mem.writeInt(u32, f[8..12], 1, .little); // n_tris
    for (0..3) |k| std.mem.writeInt(u32, f[12 + k * 4 ..][0..4], @bitCast(@as(f32, 0.0)), .little); // bb_min
    for (0..3) |k| std.mem.writeInt(u32, f[24 + k * 4 ..][0..4], @bitCast(@as(f32, 16.0)), .little); // extent
    for (0..3) |v| f[36 + v * 12] = @intCast(v); // a distinguishable byte per vert
    std.mem.writeInt(u32, f[72..76], 0, .little); // indices 0,1,2
    std.mem.writeInt(u32, f[76..80], 1, .little);
    std.mem.writeInt(u32, f[80..84], 2, .little);
    std.mem.writeInt(u32, f[84..88], 1, .little); // n_meshlets
    std.mem.writeInt(u32, f[88..92], 0, .little); // tri_first, tri_count
    std.mem.writeInt(u32, f[92..96], 1, .little);
    std.mem.writeInt(u32, f[96..100], 0, .little); // vert_first, vert_count
    std.mem.writeInt(u32, f[100..104], 3, .little);
    std.mem.writeInt(u32, f[116..120], @bitCast(@as(f32, 8.0)), .little); // radius
    std.mem.writeInt(u32, f[120..124], 0, .little); // n_lods
    return f;
}

/// An FGM1 WITH a LOD ladder: 3 verts, 1 tri, 1 meshlet, 2 LOD levels.
/// A LOD row is 24 + 4*n_ids bytes; n_ids=1 rows are 28 bytes:
///   LOD0 at 124: n_ids@124, id@128, max_error@132, center@136..148,
///                radius@148..152
///   LOD1 at 152: same shape, radius@176..180 — total region len 180.
/// LOD1's id is 0 AGAIN — a legal repeat ACROSS levels (uniqueness is
/// only required WITHIN a level).
fn toyFgm1Lods() [180]u8 {
    const f = toyFgm1();
    var out: [180]u8 = [_]u8{0} ** 180;
    @memcpy(out[0..124], &f);
    std.mem.writeInt(u32, out[120..124], 2, .little); // n_lods
    // LOD 0
    std.mem.writeInt(u32, out[124..128], 1, .little); // n_ids
    std.mem.writeInt(u32, out[128..132], 0, .little); // id
    std.mem.writeInt(u32, out[132..136], @bitCast(@as(f32, 0.5)), .little);
    std.mem.writeInt(u32, out[148..152], @bitCast(@as(f32, 8.0)), .little); // radius
    // LOD 1
    std.mem.writeInt(u32, out[152..156], 1, .little);
    std.mem.writeInt(u32, out[156..160], 0, .little);
    std.mem.writeInt(u32, out[160..164], @bitCast(@as(f32, 1.5)), .little);
    std.mem.writeInt(u32, out[176..180], @bitCast(@as(f32, 9.0)), .little);
    return out;
}

/// Build a tiny well-formed pak in-memory (the same layout pak.rs emits):
/// LMAN (144) + one MESH region (256), digests computed.
fn buildToyPak(comptime N: usize, manifest: []const u8, fgm1: []const u8) [N]u8 {
    var out = [_]u8{0} ** N;
    @memcpy(out[0..4], "LPAK");
    std.mem.writeInt(u16, out[4..6], 1, .little);
    std.mem.writeInt(u16, out[6..8], 0, .little);
    std.mem.writeInt(u32, out[8..12], 2, .little);
    std.mem.writeInt(u32, out[12..16], 48, .little);
    const o0: u32 = 144; // align16(48 + 96)
    const o1: u32 = 256;
    @memcpy(out[48..52], "LMAN");
    std.mem.writeInt(u32, out[52..56], 0, .little);
    std.mem.writeInt(u32, out[56..60], o0, .little);
    std.mem.writeInt(u32, out[60..64], @intCast(manifest.len), .little);
    @memcpy(out[96..100], "MESH");
    std.mem.writeInt(u32, out[100..104], 0, .little);
    std.mem.writeInt(u32, out[104..108], o1, .little);
    std.mem.writeInt(u32, out[108..112], @intCast(fgm1.len), .little);
    @memcpy(out[o0..][0..manifest.len], manifest);
    @memcpy(out[o1..][0..fgm1.len], fgm1);
    var d: [32]u8 = undefined;
    // region digests FIRST (they live inside the TOC rows), then the TOC
    // digest over the finished TOC (the compiler's build() order)
    std.crypto.hash.sha2.Sha256.hash(out[o0..][0..manifest.len], &d, .{});
    @memcpy(out[64..96], &d);
    std.crypto.hash.sha2.Sha256.hash(out[o1..][0..fgm1.len], &d, .{});
    @memcpy(out[112..144], &d);
    std.crypto.hash.sha2.Sha256.hash(out[48..144], &d, .{}); // the WHOLE TOC (2 rows)
    @memcpy(out[16..48], &d);
    return out;
}

test "pak: the committed fixture loads and serves (cross-producer)" {
    pak.reset();
    var buf: [FIXTURE.len]u8 align(16) = undefined;
    @memcpy(&buf, FIXTURE);
    const rc = pak.load(&buf);
    try testing.expect(rc > 0);
    // region 0 is LMAN; at least one MESH region exists
    var tag: [4]u8 = undefined;
    var idx: u32 = 0;
    var len: u32 = 0;
    try testing.expectEqual(@as(i32, 0), pak.region(0, &tag, &idx, &len));
    try testing.expectEqualSlices(u8, "LMAN", &tag);
    // the manifest region's bytes end with the JSON root brace
    const mp = pak.regionPtr(0).?;
    try testing.expect(mp[len - 1] == '}');
    // every region's served pointer lands inside the borrowed buffer
    var i: u32 = 0;
    while (i < @as(u32, @intCast(rc))) : (i += 1) {
        _ = pak.region(i, &tag, &idx, &len);
        const p = pak.regionPtr(i).?;
        try testing.expect(@intFromPtr(p) >= @intFromPtr(&buf));
        try testing.expect(@intFromPtr(p) + len <= @intFromPtr(&buf) + buf.len);
    }
    // meshes served with non-zero counts and tiled meshlet tables
    const nm = pak.meshCount();
    try testing.expect(nm >= 1);
    var m: u32 = 0;
    while (m < nm) : (m += 1) {
        try testing.expect(pak.meshVertCount(m) > 0);
        try testing.expect(pak.meshTriCount(m) > 0);
        try testing.expect(pak.meshMeshletCount(m) > 0);
        var bmin: [3]f32 = undefined;
        var bext: [3]f32 = undefined;
        try testing.expectEqual(@as(i32, 0), pak.meshBbox(m, &bmin, &bext));
        try testing.expect(bext[0] > 0 and bext[1] > 0 and bext[2] > 0);
        const mlp = pak.meshMeshlets(m).?;
        var k: u32 = 0;
        while (k < @as(u32, @intCast(pak.meshMeshletCount(m)))) : (k += 1) {
            try testing.expect(mlp[k].tri_count > 0);
            try testing.expect(mlp[k].vert_count > 0);
        }
    }
    pak.reset();
}

test "pak: not loaded queries fire by name" {
    pak.reset();
    try testing.expectEqual(pak.ERR_NOT_LOADED, pak.regionCount());
    try testing.expectEqual(pak.ERR_NOT_LOADED, pak.meshCount());
    try testing.expect(pak.regionPtr(0) == null);
    try testing.expectEqual(pak.ERR_NOT_LOADED, pak.meshVertCount(0));
}

test "pak: bad magic, version, and buffer alignment fire" {
    pak.reset();
    var b: [64]u8 align(16) = undefined;
    @memset(&b, 0);
    try testing.expectEqual(pak.ERR_BAD_MAGIC, pak.load(&b)); // zeros fail the magic first
    var s: [20]u8 align(16) = undefined;
    @memset(&s, 0);
    try testing.expectEqual(pak.ERR_TRUNCATED, pak.load(&s)); // shorter than the header
    @memcpy(b[0..4], "XPAK");
    try testing.expectEqual(pak.ERR_BAD_MAGIC, pak.load(&b));
    @memcpy(b[0..4], "LPAK");
    std.mem.writeInt(u16, b[4..6], 2, .little);
    try testing.expectEqual(pak.ERR_VERSION, pak.load(&b));
    std.mem.writeInt(u16, b[4..6], 1, .little);
    std.mem.writeInt(u16, b[6..8], 1, .little); // flags nonzero
    try testing.expectEqual(pak.ERR_VERSION, pak.load(&b));
    // the buffer-alignment contract fires by name
    var misaligned: [64]u8 = undefined;
    @memset(&misaligned, 0);
    @memcpy(misaligned[0..4], "LPAK");
    try testing.expectEqual(pak.ERR_BUFFER_ALIGN, pak.load(misaligned[1..]));
}

test "pak: a well-formed toy pak loads and serves views" {
    pak.reset();
    const f = toyFgm1();
    var toy align(16) = buildToyPak(4096, "{\"toy\":true}", &f);
    const rc = pak.load(&toy);
    try testing.expectEqual(@as(i32, 2), rc);
    try testing.expectEqual(@as(i32, 1), pak.meshCount());
    try testing.expectEqual(@as(i32, 3), pak.meshVertCount(0));
    try testing.expectEqual(@as(i32, 1), pak.meshTriCount(0));
    try testing.expectEqual(@as(i32, 1), pak.meshMeshletCount(0));
    const ml = pak.meshMeshlets(0).?;
    try testing.expectEqual(@as(u32, 0), ml[0].tri_first);
    try testing.expectEqual(@as(u32, 1), ml[0].tri_count);
    try testing.expectEqual(@as(u32, 3), ml[0].vert_count);
    try testing.expectEqual(@as(f32, 8.0), ml[0].radius);
    const vx = pak.meshVerts(0).?;
    try testing.expectEqual(@as(u8, 0), vx[0]);
    try testing.expectEqual(@as(u8, 1), vx[12]);
    try testing.expectEqual(@as(u8, 2), vx[24]);
    const ix = pak.meshIndices(0).?;
    try testing.expectEqual(@as(u32, 0), ix[0]);
    try testing.expectEqual(@as(u32, 1), ix[1]);
    try testing.expectEqual(@as(u32, 2), ix[2]);
    try testing.expectEqual(@as(i32, 0), pak.meshLodCount(0));
    try testing.expect(pak.meshLods(0) == null);
    // tamper: flip a payload byte -> region digest fires, nothing installed
    var bad: [4096]u8 align(16) = toy;
    bad[256] ^= 0xFF;
    try testing.expectEqual(pak.ERR_REGION_DIGEST, pak.load(&bad));
    try testing.expectEqual(pak.ERR_NOT_LOADED, pak.regionCount());
    pak.reset();
}

test "pak: the LOD ladder validates and serves" {
    pak.reset();
    const f = toyFgm1Lods();
    var toy align(16) = buildToyPak(4096, "{}", &f);
    try testing.expectEqual(@as(i32, 2), pak.load(&toy));
    try testing.expectEqual(@as(i32, 2), pak.meshLodCount(0));
    const lods = pak.meshLods(0).?;
    try testing.expectEqual(@as(u32, 0), lods[0].first_id);
    try testing.expectEqual(@as(u32, 1), lods[0].n_ids);
    try testing.expectEqual(@as(f32, 0.5), lods[0].max_error);
    try testing.expectEqual(@as(f32, 8.0), lods[0].radius);
    try testing.expectEqual(@as(f32, 1.5), lods[1].max_error);
    try testing.expectEqual(@as(f32, 9.0), lods[1].radius);
    const ids = pak.meshLodIds(0).?;
    try testing.expectEqual(@as(u32, 0), ids[0]);
    try testing.expectEqual(@as(u32, 0), ids[1]); // legal repeat ACROSS levels

    // LOD id out of range: id 5 (the mesh has 1 meshlet)
    var fx = f;
    std.mem.writeInt(u32, fx[128..132], 5, .little);
    var pak5 align(16) = buildToyPak(4096, "{}", &fx);
    try testing.expectEqual(pak.ERR_FGM1_LOD_ID, pak.load(&pak5));

    // LOD ids duplicated WITHIN a level: one level, ids {0,0}
    // (row = 4 + 8 + 20 = 32 bytes -> total region len 156)
    var g: [156]u8 = [_]u8{0} ** 156;
    @memcpy(g[0..124], f[0..124]);
    std.mem.writeInt(u32, g[120..124], 1, .little); // one LOD level
    std.mem.writeInt(u32, g[124..128], 2, .little); // n_ids = 2
    std.mem.writeInt(u32, g[128..132], 0, .little); // id 0
    std.mem.writeInt(u32, g[132..136], 0, .little); // id 0 AGAIN (dup)
    std.mem.writeInt(u32, g[136..140], @bitCast(@as(f32, 0.5)), .little);
    std.mem.writeInt(u32, g[152..156], @bitCast(@as(f32, 8.0)), .little); // radius
    var pakd align(16) = buildToyPak(4096, "{}", &g);
    try testing.expectEqual(pak.ERR_FGM1_LOD_UNIQUE, pak.load(&pakd));

    // non-finite LOD max_error
    var fx3 = f;
    std.mem.writeInt(u32, fx3[132..136], @bitCast(std.math.inf(f32)), .little);
    var paki align(16) = buildToyPak(4096, "{}", &fx3);
    try testing.expectEqual(pak.ERR_FGM1_LOD_BOUND, pak.load(&paki));
    pak.reset();
}

test "pak: coherent FGM1 lies fire the deep checks" {
    pak.reset();
    // (a) index OOB: index 2 -> 3 (n_verts is 3)
    var fx = toyFgm1();
    std.mem.writeInt(u32, fx[80..84], 3, .little);
    var toy align(16) = buildToyPak(4096, "{}", &fx);
    try testing.expectEqual(pak.ERR_FGM1_INDEX, pak.load(&toy));

    // (b) meshlet tri range lie: tri_count 1 -> 2
    var fx2 = toyFgm1();
    std.mem.writeInt(u32, fx2[92..96], 2, .little);
    toy = buildToyPak(4096, "{}", &fx2);
    try testing.expectEqual(pak.ERR_FGM1_ML_RANGE, pak.load(&toy));

    // (c) tri tiling lie (SUM): tri_count 1 -> 0 — in bounds, but the
    // meshlet tri ranges no longer sum to n_tris
    var fx3 = toyFgm1();
    std.mem.writeInt(u32, fx3[92..96], 0, .little);
    toy = buildToyPak(4096, "{}", &fx3);
    try testing.expectEqual(pak.ERR_FGM1_ML_TRI_TILE, pak.load(&toy));

    // (c2) vert tiling lie (GAP): vert_first 0 -> 1, vert_count 3 -> 2 —
    // in bounds, but the walk demands first == accumulated end (a hole at 0)
    var fx3b = toyFgm1();
    std.mem.writeInt(u32, fx3b[96..100], 1, .little);
    std.mem.writeInt(u32, fx3b[100..104], 2, .little);
    toy = buildToyPak(4096, "{}", &fx3b);
    try testing.expectEqual(pak.ERR_FGM1_ML_VERT_TILE, pak.load(&toy));

    // (d) vert tiling lie (SUM): vert_count 3 -> 2
    var fx4 = toyFgm1();
    std.mem.writeInt(u32, fx4[100..104], 2, .little);
    toy = buildToyPak(4096, "{}", &fx4);
    try testing.expectEqual(pak.ERR_FGM1_ML_VERT_TILE, pak.load(&toy));

    // (e) FGM1 magic lie
    var fx5 = toyFgm1();
    @memcpy(fx5[0..4], "XGM1");
    toy = buildToyPak(4096, "{}", &fx5);
    try testing.expectEqual(pak.ERR_FGM1_MAGIC, pak.load(&toy));

    // (f) empty: n_tris = 0
    var fx6 = toyFgm1();
    std.mem.writeInt(u32, fx6[8..12], 0, .little);
    toy = buildToyPak(4096, "{}", &fx6);
    try testing.expectEqual(pak.ERR_FGM1_EMPTY, pak.load(&toy));

    // (g) non-finite bbox
    var fx7 = toyFgm1();
    std.mem.writeInt(u32, fx7[12..16], @bitCast(std.math.nan(f32)), .little);
    toy = buildToyPak(4096, "{}", &fx7);
    try testing.expectEqual(pak.ERR_FGM1_BBOX, pak.load(&toy));

    // (h) truncation: region len short by 1
    const tmp124 = toyFgm1();
    var fx8: [123]u8 = undefined;
    @memcpy(&fx8, tmp124[0..123]);
    toy = buildToyPak(4096, "{}", &fx8);
    try testing.expectEqual(pak.ERR_FGM1_TRUNCATED, pak.load(&toy));

    // (i) a trailing EXTRA byte inside the region
    var fx9: [125]u8 = undefined;
    @memcpy(fx9[0..124], &tmp124);
    fx9[124] = 0;
    toy = buildToyPak(4096, "{}", &fx9);
    try testing.expectEqual(pak.ERR_FGM1_TRUNCATED, pak.load(&toy));

    // (j) non-finite meshlet radius
    var fx10 = toyFgm1();
    std.mem.writeInt(u32, fx10[116..120], @bitCast(std.math.inf(f32)), .little);
    toy = buildToyPak(4096, "{}", &fx10);
    try testing.expectEqual(pak.ERR_FGM1_ML_BOUND, pak.load(&toy));
    pak.reset();
}

test "pak: TOC digest and region extent fires" {
    pak.reset();
    const f = toyFgm1();

    // TOC tamper (a region offset byte) -> header digest fires
    var toy align(16) = buildToyPak(4096, "{}", &f);
    toy[104] ^= 1; // region 1's offset low byte
    try testing.expectEqual(pak.ERR_TOC_DIGEST, pak.load(&toy));

    // coherent region-bounds lie: rewrite the offset + recompute TOC digest
    toy = buildToyPak(4096, "{}", &f);
    std.mem.writeInt(u32, toy[104..108], 60000, .little); // past the 4096 toy
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(toy[48..144], &d, .{});
    @memcpy(toy[16..48], &d);
    try testing.expectEqual(pak.ERR_REGION_BOUNDS, pak.load(&toy));

    // coherent misalignment: offset 250 (not 16-aligned)
    toy = buildToyPak(4096, "{}", &f);
    std.mem.writeInt(u32, toy[104..108], 250, .little);
    std.mem.writeInt(u32, toy[108..112], @intCast(f.len), .little);
    std.crypto.hash.sha2.Sha256.hash(toy[48..144], &d, .{});
    @memcpy(toy[16..48], &d);
    try testing.expectEqual(pak.ERR_REGION_ALIGN, pak.load(&toy));
    pak.reset();
}

test "pak: error names are the loud contract" {
    var buf: [128]u8 = undefined;
    const n = pak.errorName(pak.ERR_REGION_DIGEST, &buf);
    try testing.expect(n > 0);
    try testing.expectEqualSlices(u8, "pak: region digest mismatch (tampered payload)", buf[0..@intCast(n)]);
    try testing.expectEqual(@as(i32, -1), pak.errorName(0, &buf));
    try testing.expectEqual(@as(i32, -1), pak.errorName(-999, &buf));
    // every code has a name (the full ledger, no gaps)
    var code: i32 = -1;
    while (code >= -27) : (code -= 1) {
        try testing.expect(pak.errorName(code, &buf) > 0);
    }
}
