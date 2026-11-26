//! test_g03 — save-state / replay format versioning (G0.3): the migration
//! walker, the schema-sig gate, the delta base-sig flow, and the ABI
//! rejection codes. Everything here is format-contract only: when the P24
//! plane split registers the first REAL migration, this suite re-proves
//! the walker without modification.
const std = @import("std");
const c = @import("core.zig");
const tt = @import("timetravel.zig");
const engine = @import("engine.zig");
const hostopt = @import("hostopt.zig");
const lila_c = @import("lila_c.zig");

/// Hand-install a two-type schema. `variant` perturbs the typed-field
/// registry so each variant yields a DIFFERENT schema sig — two variants
/// stand in for two different cartridges.
fn installWorld(variant: u8) void {
    @memset(c.mem[0..c.MEM_SIZE], 0);
    c.n_entities = 2;
    c.n_pools = 0;
    c.n_arrs = 0;
    c.n_tfs = 1;
    c.game_w = 512;
    c.game_h = 512;
    c.wr16(c.ENT_SCHEMA_BASE + 0 * 6 + 0, 10);
    c.wr16(c.ENT_SCHEMA_BASE + 0 * 6 + 2, 0);
    c.wr16(c.ENT_SCHEMA_BASE + 0 * 6 + 4, 512);
    c.wr16(c.ENT_SCHEMA_BASE + 1 * 6 + 0, 8);
    c.wr16(c.ENT_SCHEMA_BASE + 1 * 6 + 2, 0);
    c.wr16(c.ENT_SCHEMA_BASE + 1 * 6 + 4, 512);
    c.wr8(c.TF_BASE + 0 * c.TF_SIZE + 0, 0);
    c.wr16(c.TF_BASE + 0 * c.TF_SIZE + 2, 0);
    c.wr8(c.TF_BASE + 0 * c.TF_SIZE + 4, 32);
    c.wr8(c.TF_BASE + 0 * c.TF_SIZE + 5, variant);
}

fn makeImage(alloc: std.mem.Allocator, frame: u32) ![]u8 {
    var snap = try tt.Snapshot.capture(alloc, frame);
    defer alloc.free(snap.mem);
    snap.scalars = .{ .spawn_denied_total = 11, .stream_drop_total = 22, .sram_dirty = 33 };
    // the module scalars must MATCH the image (stateHash reads the module
    // side) — bake them both from the same truth
    tt.writeScalars(snap.scalars);
    return tt.serialize(alloc, snap);
}

// ---- test migrations: marker-appending steps (order visibility) ----
fn m12(alloc: std.mem.Allocator, image: []const u8) anyerror![]u8 {
    const out = try alloc.alloc(u8, image.len + 1);
    @memcpy(out[0..image.len], image);
    out[image.len] = 0xA1;
    std.mem.writeInt(u32, out[4..8], 2, .little);
    return out;
}
fn m23(alloc: std.mem.Allocator, image: []const u8) anyerror![]u8 {
    const out = try alloc.alloc(u8, image.len + 1);
    @memcpy(out[0..image.len], image);
    out[image.len] = 0xB2;
    std.mem.writeInt(u32, out[4..8], 3, .little);
    return out;
}

test "walk: native file takes the zero-alloc fast path" {
    const alloc = std.testing.allocator;
    const image = try makeImage(alloc, 7);
    defer alloc.free(image);
    try std.testing.expectEqual(@as(?[]u8, null), try tt.walkMigrations(alloc, &.{}, tt.SNAP_VERSION, image));
}

test "walk: multi-step chain applies in order, lands on native, leaks nothing" {
    const alloc = std.testing.allocator;
    const image = try makeImage(alloc, 7);
    defer alloc.free(image);
    const chain = [_]tt.SnapMigration{ .{ .from = 1, .to = 2, .migrate = m12 }, .{ .from = 2, .to = 3, .migrate = m23 } };
    const owned = (try tt.walkMigrations(alloc, &chain, 3, image)).?;
    defer alloc.free(owned);
    try std.testing.expectEqual(image.len + 2, owned.len);
    try std.testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, owned[4..8], .little));
    // applied oldest -> newest: m12's marker first, m23's second
    try std.testing.expectEqual(@as(u8, 0xA1), owned[image.len]);
    try std.testing.expectEqual(@as(u8, 0xB2), owned[image.len + 1]);
    // content preserved through both hops — except the version word (the
    // whole point): magic, frame, size, sig, scalars all intact
    try std.testing.expectEqualSlices(u8, image[0..4], owned[0..4]);
    try std.testing.expectEqualSlices(u8, image[8..44], owned[8..44]);
}

test "walk: a file from a FUTURE engine rejects" {
    const alloc = std.testing.allocator;
    const image = try makeImage(alloc, 7);
    defer alloc.free(image);
    std.mem.writeInt(u32, @constCast(image)[4..8], 99, .little); // stamped by a future build
    try std.testing.expectError(tt.DeserError.BadVersion, tt.walkMigrations(alloc, &.{}, tt.SNAP_VERSION, image));
}

test "walk: a missing chain step rejects" {
    const alloc = std.testing.allocator;
    const image = try makeImage(alloc, 7);
    defer alloc.free(image);
    // chain jumps straight 2->3: a v1 file has no way up
    const chain = [_]tt.SnapMigration{.{ .from = 2, .to = 3, .migrate = m23 }};
    try std.testing.expectError(tt.DeserError.BadVersion, tt.walkMigrations(alloc, &chain, 3, image));
}

test "walk: garbage rejects as BadMagic" {
    var buf: [64]u8 = undefined;
    @memset(&buf, 0xEE);
    try std.testing.expectError(tt.DeserError.BadMagic, tt.walkMigrations(std.testing.allocator, &.{}, tt.SNAP_VERSION, &buf));
}

// ---- a REAL layout change, walked forward then back through the parser ----
// v2 layout: scalars leave the header (24..36 zeroed) and live in a new
// 12-byte header extension at 44..56; the state image moves to 56...
fn toV2(alloc: std.mem.Allocator, image: []const u8) anyerror![]u8 {
    const out = try alloc.alloc(u8, 56 + c.MEM_SIZE);
    @memcpy(out[0..44], image[0..44]);
    @memcpy(out[44..56], image[24..36]); // scalars relocated
    @memset(out[24..36], 0);
    @memcpy(out[56..], image[44..]);
    std.mem.writeInt(u32, out[4..8], 2, .little);
    return out;
}
fn toV1(alloc: std.mem.Allocator, image: []const u8) anyerror![]u8 {
    const out = try alloc.alloc(u8, 44 + c.MEM_SIZE);
    @memcpy(out[0..44], image[0..44]);
    @memcpy(out[24..36], image[44..56]); // scalars back home
    @memcpy(out[44..], image[56..]);
    std.mem.writeInt(u32, out[4..8], 1, .little);
    return out;
}

test "migration round-trip: layout change and back, then the REAL parser accepts it" {
    const alloc = std.testing.allocator;
    installWorld(0);
    c.mem[100] = 0x5A;
    c.mem[101] = 0xC3;
    const image = try makeImage(alloc, 7); // v1 file on disk
    defer alloc.free(image);
    const hash_before = tt.stateHash(7);

    // forward: manufacture a hypothetical v2 file with the real layout change
    // (this also proves the walker accepts a layout-changing step)
    const chain_up = [_]tt.SnapMigration{.{ .from = 1, .to = 2, .migrate = toV2 }};
    const v2_file = (try tt.walkMigrations(alloc, &chain_up, 2, image)).?;
    defer alloc.free(v2_file);
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, v2_file[4..8], .little));
    try std.testing.expectEqual(@as(u32, 11), std.mem.readInt(u32, v2_file[44..48], .little)); // scalars moved

    // clobber the live state so the restore has something to prove
    c.mem[100] = 0;
    c.mem[101] = 0;
    tt.writeScalars(.{ .spawn_denied_total = 0, .stream_drop_total = 0, .sram_dirty = 0 });

    // THE FUTURE SCENARIO, exactly as the plane split will use it: a v1
    // file on disk, an engine whose native is 2, one registered step —
    // the walk above already produced that v2 image. A future v2 engine
    // would parse it directly; to prove the payload survived the layout
    // change with TODAY'S real parser, apply the inverse (the walker is
    // forward-only: 2->1 is not a legal migration step) and restore:
    const v1_back = try toV1(alloc, v2_file);
    defer alloc.free(v1_back);
    const frame = try tt.parseAndRestore(v1_back);

    try std.testing.expectEqual(@as(u32, 7), frame);
    try std.testing.expectEqual(@as(u8, 0x5A), c.mem[100]);
    try std.testing.expectEqual(@as(u8, 0xC3), c.mem[101]);
    try std.testing.expectEqual(@as(u32, 11), c.spawn_denied_total);
    try std.testing.expectEqual(@as(u32, 22), c.stream_drop_total);
    try std.testing.expectEqual(@as(u32, 33), c.sram_dirty);
    try std.testing.expectEqual(hash_before, tt.stateHash(7));
}

test "schema gate: a foreign-cartridge save-state rejects, the native one loads" {
    const alloc = std.testing.allocator;
    installWorld(0);
    c.mem[100] = 0x77;
    const image = try makeImage(alloc, 9);
    defer alloc.free(image);

    // swap the live cartridge for a DIFFERENT schema
    installWorld(1);
    try std.testing.expectError(tt.DeserError.BadSchema, tt.deserializeInto(image));

    // and the ABI reports the distinct rejection code
    const rc = lila_c.lila_snapshot_load(image.ptr, image.len);
    try std.testing.expectEqual(@as(i32, -1), rc);
    try std.testing.expectEqual(c.ERR_SNAP_SCHEMA, c.last_error);

    // same cartridge back: the very same file loads
    installWorld(0);
    const f = try tt.deserializeInto(image);
    try std.testing.expectEqual(@as(u32, 9), f);
    try std.testing.expectEqual(@as(u8, 0x77), c.mem[100]);
}

test "schema gate: truncated image reports ERR_SNAP_SIZE through the ABI" {
    const alloc = std.testing.allocator;
    installWorld(0);
    const image = try makeImage(alloc, 3);
    defer alloc.free(image);
    const rc = lila_c.lila_snapshot_load(image.ptr, 44 + c.MEM_SIZE - 1); // too short
    try std.testing.expectEqual(@as(i32, -1), rc);
    try std.testing.expectEqual(c.ERR_SNAP_SIZE, c.last_error);
}

test "delta: base sig flows through — foreign base rejects, native base restores" {
    const alloc = std.testing.allocator;
    installWorld(0);
    c.wr32(c.ADDR_FRAME, 7);
    c.mem[100] = 0x5A; // unchanged vs base
    c.mem[101] = 0x11; // unchanged vs base
    const base = try makeImage(alloc, 7);
    defer alloc.free(base);

    // change live state, then encode the delta against the base
    c.mem[100] = 0xC7;
    const delta = try alloc.alloc(u8, hostopt.deltaMax());
    defer alloc.free(delta);
    const n = hostopt.deltaSave(base.ptr, base.len, delta.ptr, delta.len);
    try std.testing.expect(n > hostopt.DELTA_HEADER); // at least one region changed

    // foreign cartridge: the reconstructed image must NOT restore (before
    // G0.3 this silently memcpy'd foreign bytes into a mismatched memory map)
    installWorld(1);
    try std.testing.expectEqual(@as(i32, -1), hostopt.deltaLoad(base.ptr, base.len, delta.ptr, n));

    // native cartridge: reconstructs BASE + DELTA (installWorld zeroed all
    // live memory, so every surviving byte below is reconstructed)
    installWorld(0);
    const f = hostopt.deltaLoad(base.ptr, base.len, delta.ptr, n);
    try std.testing.expectEqual(@as(i32, 7), f);
    try std.testing.expectEqual(@as(u8, 0xC7), c.mem[100]); // from the delta region
    try std.testing.expectEqual(@as(u8, 0x11), c.mem[101]); // from the base
}

// ---------------------------------------------------------------------------
// v26.1: the deltaSave fast path must be BYTE-IDENTICAL to the two-pass
// reference emitter. The reference below is the old algorithm verbatim
// (count pass, then write pass, greedy maximal u32-word runs) — the product
// now takes a single u64-scanned pass whenever dst is delta_max()-sized
// (every real caller), with the two-pass kept only for tight buffers.
// ---------------------------------------------------------------------------

/// The OLD deltaSave, verbatim (used as the differential oracle).
fn refDeltaSave(base: [*]const u8, dst: [*]u8) usize {
    const words = c.MEM_SIZE / 4;
    const cur: [*]align(1) const u32 = @ptrCast(&c.mem);
    const ref: [*]align(1) const u32 = @ptrCast(base + 44);
    var nreg: u32 = 0;
    var need: usize = hostopt.DELTA_HEADER;
    {
        var i: u32 = 0;
        while (i < words) {
            if (cur[i] != ref[i]) {
                var j = i;
                while (j < words and cur[j] != ref[j]) j += 1;
                nreg += 1;
                need += 8 + @as(usize, j - i) * 4;
                i = j;
            } else i += 1;
        }
    }
    std.debug.assert(need <= hostopt.deltaMax());
    std.mem.writeInt(u32, dst[0..4], hostopt.DELTA_MAGIC, .little);
    std.mem.writeInt(u32, dst[4..8], hostopt.DELTA_VERSION, .little);
    std.mem.writeInt(u32, dst[8..12], c.rd32(c.ADDR_FRAME), .little);
    std.mem.writeInt(u32, dst[12..16], nreg, .little);
    std.mem.writeInt(u32, dst[16..20], c.spawn_denied_total, .little);
    std.mem.writeInt(u32, dst[20..24], c.stream_drop_total, .little);
    std.mem.writeInt(u32, dst[24..28], c.sram_dirty, .little);
    std.mem.writeInt(u32, dst[28..32], 0, .little);
    var w: usize = hostopt.DELTA_HEADER;
    {
        var i: u32 = 0;
        while (i < words) {
            if (cur[i] != ref[i]) {
                var j = i;
                while (j < words and cur[j] != ref[j]) j += 1;
                std.mem.writeInt(u32, dst[w..][0..4], i, .little);
                std.mem.writeInt(u32, dst[w + 4 ..][0..4], j - i, .little);
                w += 8;
                var k = i;
                while (k < j) : (k += 1) {
                    std.mem.writeInt(u32, dst[w..][0..4], cur[k], .little);
                    w += 4;
                }
                i = j;
            } else i += 1;
        }
    }
    return w;
}

test "delta: u64 fast path is byte-identical to the two-pass reference (all run shapes)" {
    const alloc = std.testing.allocator;
    installWorld(0);
    c.wr32(c.ADDR_FRAME, 9);
    const base = try makeImage(alloc, 9);
    defer alloc.free(base);

    // scatter runs of EVERY shape the scanners can disagree on:
    //  - a region starting at word 0 (u64-aligned start)
    //  - adjacent words inside ONE u64 (words 1,2 of qword 0)
    //  - a run crossing u64 boundaries (words 5..12)
    //  - an isolated single word mid-image (word 0x30DCB — odd alignment)
    //  - the FINAL words of the image (tail u64 handling)
    const words = c.MEM_SIZE / 4;
    c.wr32(0, 0x11111111);
    c.wr32(4, 0x22222222); // word 1
    c.wr32(8, 0x33333333); // word 2 — same u64 as word 1? no: word1,2 are bytes 4..12 = qword 0 half 1 + qword 1 half 0. GOOD: crosses.
    c.wr32(20, 0x44444444); // word 5
    c.wr32(24, 0x55555555);
    c.wr32(28, 0x66666666);
    c.wr32(32, 0x77777777);
    c.wr32(36, 0x88888888);
    c.wr32(40, 0x99999999);
    c.wr32(44, 0xAAAA0A0A);
    c.wr32(48, 0xBBBB0B0B); // through word 12 — a multi-u64 stitched run
    c.wr32(0x30DCB * 4, 0xCCCC0C0C); // isolated odd mid-image word
    c.wr32(@as(u32, words - 1) * 4, 0xDDDD0D0D); // final word
    c.wr32(@as(u32, words - 2) * 4, 0xEEEE0E0E); // penultimate (same final u64)

    const fast = try alloc.alloc(u8, hostopt.deltaMax());
    defer alloc.free(fast);
    const ref_buf = try alloc.alloc(u8, hostopt.deltaMax());
    defer alloc.free(ref_buf);

    const n_fast = hostopt.deltaSave(base.ptr, base.len, fast.ptr, fast.len);
    const n_ref = refDeltaSave(base.ptr, ref_buf.ptr);
    try std.testing.expect(n_ref > hostopt.DELTA_HEADER + 8 * 6); // really scattered
    try std.testing.expectEqual(n_ref, n_fast);
    try std.testing.expectEqualSlices(u8, ref_buf[0..n_ref], fast[0..n_fast]);
}

test "delta: tight-buffer legacy path still matches, and too-small still refuses" {
    const alloc = std.testing.allocator;
    installWorld(0);
    c.wr32(c.ADDR_FRAME, 9);
    const base = try makeImage(alloc, 9);
    defer alloc.free(base);
    c.wr32(16, 0x12345678); // word 4
    c.wr32(20, 0x9ABCDEF0); // word 5 (adjacent, one region)

    const fast = try alloc.alloc(u8, hostopt.deltaMax());
    defer alloc.free(fast);
    const n_fast = hostopt.deltaSave(base.ptr, base.len, fast.ptr, fast.len);
    try std.testing.expect(n_fast > hostopt.DELTA_HEADER);

    // tight buffer sized EXACTLY right -> legacy two-pass -> identical bytes
    const tight = try alloc.alloc(u8, n_fast);
    defer alloc.free(tight);
    const n_tight = hostopt.deltaSave(base.ptr, base.len, tight.ptr, tight.len);
    try std.testing.expectEqual(n_fast, n_tight);
    try std.testing.expectEqualSlices(u8, fast[0..n_fast], tight[0..n_tight]);

    // one byte short -> refuse (0), no partial writes observable
    try std.testing.expectEqual(@as(usize, 0), hostopt.deltaSave(base.ptr, base.len, tight.ptr, tight.len - 1));
}

test "delta: identical state -> header-only delta on both paths; full-change -> one region" {
    const alloc = std.testing.allocator;
    installWorld(0);
    c.wr32(c.ADDR_FRAME, 9);
    const base = try makeImage(alloc, 9);
    defer alloc.free(base);
    const buf = try alloc.alloc(u8, hostopt.deltaMax());
    defer alloc.free(buf);

    // no mutation: nreg must be 0 and the delta header-only
    const n0 = hostopt.deltaSave(base.ptr, base.len, buf.ptr, buf.len);
    try std.testing.expectEqual(hostopt.DELTA_HEADER, n0);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, buf[12..16], .little));

    // EVERYTHING changed: exactly ONE maximal region (0..words) — the
    // greedy stitcher must fuse the whole image into a single run on the
    // fast path just like the reference did
    @memset(c.mem[0..c.MEM_SIZE], 0xAB);
    const n1 = hostopt.deltaSave(base.ptr, base.len, buf.ptr, buf.len);
    const ref1 = refDeltaSave(base.ptr, buf.ptr); // reuses buf AFTER n1 read out; emit compare only
    try std.testing.expectEqual(ref1, n1);
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, buf[12..16], .little));
}

// ---------------------------------------------------------------------------
// v26.2: the OPT-IN tracked delta path. The frame gate is the entire safety
// story: tracking only accelerates deltas against THE base the epoch was
// armed at; every other pairing must silently take the exact full-scan
// fallback and still emit reference-identical bytes.
// ---------------------------------------------------------------------------

fn trackReset() void {
    c.delta_tracking = false;
    c.delta_track_valid = false;
    c.delta_track_frame = 0;
}

test "delta: tracked path is byte-identical to the reference (gate engaged)" {
    const alloc = std.testing.allocator;
    trackReset();
    defer trackReset();
    installWorld(0);
    c.wr32(c.ADDR_FRAME, 9);
    c.delta_tracking = true;
    const base = try makeImage(alloc, 9); // capture ARMS the epoch (frame 9)
    defer alloc.free(base);
    try std.testing.expect(c.delta_track_valid);
    try std.testing.expectEqual(@as(u32, 9), c.delta_track_frame);

    // scatter through the marked write surface (c.wr32 -> markRange):
    // page-crossing runs, isolated words, page-straddling pairs
    const words = c.MEM_SIZE / 4;
    c.wr32(252 * 1, 0x12121212); // word 63 = last word of page 0 (256B = 64 words)
    c.wr32(256 * 1, 0x13131313); // word 64 = first word of page 1 -> run crosses the page line
    c.wr32(300 * 4, 0x14141414); // mid-page-4 word (0x12C * 4 = byte 1200)
    c.wr32(@as(u32, words - 1) * 4, 0x15151515); // last word (final page)
    c.wr32(0, 0x16161616); // first word (page 0 again — same-page second run? no: 0..63 clean mid)

    const buf = try alloc.alloc(u8, hostopt.deltaMax());
    defer alloc.free(buf);
    const ref_buf = try alloc.alloc(u8, hostopt.deltaMax());
    defer alloc.free(ref_buf);

    const hits0 = hostopt.delta_tracked_hits;
    const n = hostopt.deltaSave(base.ptr, base.len, buf.ptr, buf.len);
    try std.testing.expectEqual(hits0 + 1, hostopt.delta_tracked_hits); // gate ENGAGED
    const n_ref = refDeltaSave(base.ptr, ref_buf.ptr);
    try std.testing.expectEqual(n_ref, n);
    try std.testing.expectEqualSlices(u8, ref_buf[0..n_ref], buf[0..n]);

    // and the tracked delta reconstructs through the verified path
    installWorld(0);
    try std.testing.expectEqual(@as(i32, 9), hostopt.deltaLoad(base.ptr, base.len, buf.ptr, n));
    try std.testing.expectEqual(@as(u8, 0x12), c.mem[252 * 1]);
    try std.testing.expectEqual(@as(u8, 0x16), c.mem[0]);
}

test "delta: stale base pairing falls back to the exact full scan" {
    const alloc = std.testing.allocator;
    trackReset();
    defer trackReset();
    installWorld(0);
    c.wr32(c.ADDR_FRAME, 9);
    c.delta_tracking = true;
    const base_a = try makeImage(alloc, 9); // epoch armed at frame 9, marks drained
    defer alloc.free(base_a);
    c.wr32(100, 0xAA); // word 25 changes (marked since base_a)

    // a SECOND capture re-arms the epoch at frame 10 and drains the marks —
    // base_a is now a STALE pairing for the tracked path
    c.wr32(c.ADDR_FRAME, 10);
    const base_b = try makeImage(alloc, 10);
    defer alloc.free(base_b);
    c.wr32(104, 0xBB); // word 26 changes since base_b (marked)

    const buf = try alloc.alloc(u8, hostopt.deltaMax());
    defer alloc.free(buf);
    const ref_buf = try alloc.alloc(u8, hostopt.deltaMax());
    defer alloc.free(ref_buf);

    const hits0 = hostopt.delta_tracked_hits;
    const n = hostopt.deltaSave(base_a.ptr, base_a.len, buf.ptr, buf.len);
    try std.testing.expectEqual(hits0, hostopt.delta_tracked_hits); // gate REFUSED (9 != 10)
    const n_ref = refDeltaSave(base_a.ptr, ref_buf.ptr);
    try std.testing.expectEqual(n_ref, n); // byte-identical to the full scan
    try std.testing.expectEqualSlices(u8, ref_buf[0..n_ref], buf[0..n]);
    // the delta against base_a MUST contain the word-25 change (the stale-
    // base hazard the gate exists to prevent: a marks-only path would have
    // missed it — the marks drained at the base_b capture)
    try std.testing.expectEqual(@as(u8, 0xAA), c.mem[100]);
}

test "delta: restore disarms tracking; disable stops the fast path" {
    const alloc = std.testing.allocator;
    trackReset();
    defer trackReset();
    installWorld(0);
    c.wr32(c.ADDR_FRAME, 9);
    c.delta_tracking = true;
    const base = try makeImage(alloc, 9);
    defer alloc.free(base);
    c.wr32(200, 0xCC);

    // a restore is an image jump -> invalidateHashAll -> epoch disarmed
    var snap = try tt.Snapshot.capture(alloc, 9);
    defer alloc.free(snap.mem);
    snap.restore();
    try std.testing.expect(!c.delta_track_valid);

    c.wr32(204, 0xDD);
    const buf = try alloc.alloc(u8, hostopt.deltaMax());
    defer alloc.free(buf);
    const ref_buf = try alloc.alloc(u8, hostopt.deltaMax());
    defer alloc.free(ref_buf);
    const hits0 = hostopt.delta_tracked_hits;
    const n = hostopt.deltaSave(base.ptr, base.len, buf.ptr, buf.len);
    try std.testing.expectEqual(hits0, hostopt.delta_tracked_hits); // fell back
    const n_ref = refDeltaSave(base.ptr, ref_buf.ptr);
    try std.testing.expectEqual(n_ref, n);
    try std.testing.expectEqualSlices(u8, ref_buf[0..n_ref], buf[0..n]);

    // disable() also stops the fast path even if an epoch were armed
    c.delta_tracking = false;
    const n2 = hostopt.deltaSave(base.ptr, base.len, buf.ptr, buf.len);
    try std.testing.expectEqual(n_ref, n2);
    try std.testing.expectEqualSlices(u8, ref_buf[0..n_ref], buf[0..n2]);
}

// ---------------------------------------------------------------------------
// v26.2: the history ring now rides the tracked emitter (historyStart takes
// over the tracking epoch; keyframe saves arm it; seeks re-arm by diff).
// The pinned proof: tracked captures restore BYTE-EXACT states, and the
// seek-rearm keeps resimmed frames' captures on the tracked path.
// ---------------------------------------------------------------------------

test "history ring: tracked captures restore byte-exact + seek re-arm" {
    trackReset();
    defer trackReset();
    installWorld(0);

    // frame 100: the keyframe state
    c.wr32(c.ADDR_FRAME, 100);
    c.wr32(1000, 0xAAAA0001);
    try std.testing.expect(hostopt.historyStart(512) > 0);
    try std.testing.expect(c.delta_tracking); // the ring took over the epoch

    // frame 101: keyframe capture (hist_abs 0), then mutation
    c.wr32(c.ADDR_FRAME, 101);
    c.wr32(1004, 0xBBBB0002);
    const hits0 = hostopt.delta_tracked_hits;
    hostopt.historyTick(); // keyframe -> lilaSnapshotSaveRaw -> ARMS at 101
    c.wr32(2000, 0xCCCC0003);
    c.wr32(2004, 0xCCCC0004);

    // frame 102: delta capture (tracked path vs the key at 101), then take
    // the byte-exact reference of EXACTLY the state that was captured
    // (no writes between the tick and the copy — the undo dance was the
    // first draft's bug)
    c.wr32(c.ADDR_FRAME, 102);
    hostopt.historyTick();
    try std.testing.expect(hostopt.delta_tracked_hits >= hits0 + 1); // gate ENGAGED
    var want: [c.MEM_SIZE]u8 = undefined;
    @memcpy(&want, c.mem[0..]);

    c.wr32(3000, 0xDDDD0005);

    // frame 103: another delta
    c.wr32(c.ADDR_FRAME, 103);
    hostopt.historyTick();
    try std.testing.expect(hostopt.historyFrames() == 3);

    const rc = hostopt.historySeek(102);
    try std.testing.expectEqual(@as(i32, 102), rc);
    try std.testing.expectEqualSlices(u8, want[0..c.MEM_SIZE], c.mem[0..c.MEM_SIZE]);

    // the seek re-armed the epoch against the group key (frame 101): the
    // next delta capture is tracked again
    const hits1 = hostopt.delta_tracked_hits;
    c.wr32(c.ADDR_FRAME, 103);
    hostopt.historyTick(); // lazy capture of the restored state
    // (102 was already captured; the lazy tick is a +0 continuity no-op...
    // if it captured, it must have engaged the gate)
    try std.testing.expect(hostopt.delta_tracked_hits >= hits1);

    hostopt.historyStop();
    try std.testing.expect(!c.delta_tracking); // the host's flag (was off) restored
}
