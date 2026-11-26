//! test_v24plane — the P24 plane-split contract, proven at the engine level.
//!
//! The architecture claim under test: the ASSET plane (asset.zig) carries
//! bulk content at ZERO state cost. Concretely:
//!   1. the plane cannot move a state hash (stateHash never touches it),
//!   2. snapshots neither carry it nor change size/content because of it,
//!   3. reads are pure + bounds-checked + past-extent zero,
//!   4. oversize blobs reject loudly (ERR_LIMIT_ASSET).
//!
//! (Content can still INFLUENCE observable state — a game that draws from
//! the plane writes the hashed vertex stream; that's the game's business.
//! What the plane guarantees is that CONTENT ITSELF is never hashed,
//! snapshotted or rolled back. demo/asset_showcase.lila shows the runtime
//! face of this; the differential gate proves the opcode C==LLVM.)
const std = @import("std");
const c = @import("core.zig");
const tt = @import("timetravel.zig");
const engine = @import("engine.zig");
const asset = @import("asset.zig");

fn installWorld() void {
    @memset(c.mem[0..c.MEM_SIZE], 0);
    c.n_entities = 2;
    c.n_pools = 0;
    c.n_arrs = 0;
    c.n_tfs = 1;
    c.game_w = 512;
    c.game_h = 512;
    c.wr16(c.ENT_SCHEMA_BASE + 0 * 6 + 0, 10);
    c.wr16(c.ENT_SCHEMA_BASE + 0 * 6 + 4, 512);
    c.wr16(c.ENT_SCHEMA_BASE + 1 * 6 + 0, 8);
    c.wr16(c.ENT_SCHEMA_BASE + 1 * 6 + 4, 512);
    c.wr8(c.TF_BASE + 0 * c.TF_SIZE + 4, 32);
}

test "plane: hash chain is INVARIANT to plane garbage" {
    installWorld();
    // load a distinctive blob, then hash
    var blob: [64]u8 = undefined;
    for (&blob, 0..) |*b, i| b.* = @truncate(i *% 37 + 5);
    try std.testing.expectEqual(@as(i32, 0), asset.load(&blob));
    const h0 = tt.stateHash(10);

    // SCRAMBLE the entire plane between frames: every byte flipped. The
    // hash chain must not move — stateHash covers c.mem + scalars only.
    // This is THE P24 plane-split claim: content cannot cost state.
    for (&asset.plane) |*b| b.* ^= 0xFF;
    const h1 = tt.stateHash(10);
    try std.testing.expectEqual(h0, h1);

    // again with a second scramble, different pattern
    for (&asset.plane, 0..) |*b, i| b.* = @truncate(i);
    const h2 = tt.stateHash(10);
    try std.testing.expectEqual(h0, h2);
}

test "plane: snapshots exclude the plane, byte for byte" {
    const alloc = std.testing.allocator;
    installWorld();

    var blob: [32]u8 = undefined;
    for (&blob, 0..) |*b, i| b.* = @truncate(i *% 91);
    try std.testing.expectEqual(@as(i32, 0), asset.load(&blob));
    c.mem[200] = 0x42;
    var snap = try tt.Snapshot.capture(alloc, 5);
    defer alloc.free(snap.mem);
    const image0 = try tt.serialize(alloc, snap);
    defer alloc.free(image0);

    // scramble the plane: the save-state bytes must not change AT ALL
    // (assets are cartridge identity, not timeline state — you do not roll
    // back the ROM to roll back the timeline)
    for (&asset.plane) |*b| b.* ^= 0xA5;
    snap.scalars = tt.readScalars();
    const image1 = try tt.serialize(alloc, snap);
    defer alloc.free(image1);
    try std.testing.expectEqualSlices(u8, image0, image1);
    try std.testing.expectEqual(@as(usize, 44 + @as(usize, c.MEM_SIZE)), image0.len);
}

test "plane: word() reads the blob, soft-lands past extent and past plane" {
    installWorld();
    var blob: [16]u8 = undefined;
    inline for (0..4) |w| {
        std.mem.writeInt(u32, blob[w * 4 ..][0..4], 0xDEAD0000 + w, .little);
    }
    try std.testing.expectEqual(@as(i32, 0), asset.load(&blob));

    try std.testing.expectEqual(@as(u32, 0xDEAD0000), asset.word(0));
    try std.testing.expectEqual(@as(u32, 0xDEAD0003), asset.word(3));
    // past the loaded extent: the plane is zeroed there -> deterministic 0
    try std.testing.expectEqual(@as(u32, 0), asset.word(4));
    try std.testing.expectEqual(@as(u32, 0), asset.word(1000));
    // past the plane itself: bounds-checked, never adjacent memory
    try std.testing.expectEqual(@as(u32, 0), asset.word(0xFFFFFFFF));
    // wraparound index: i*4 wraps; the guard still holds
    try std.testing.expectEqual(@as(u32, 0), asset.word(0x40000000));
}

test "plane: reload zeroes stale bytes (deterministic across carts)" {
    installWorld();
    var blob: [8]u8 = undefined;
    @memset(&blob, 0xEE);
    try std.testing.expectEqual(@as(i32, 0), asset.load(&blob));
    try std.testing.expectEqual(@as(u32, 0xEEEEEEEE), asset.word(0));

    // a cart with NO assets reloads: the previous cart's bytes must be gone
    try std.testing.expectEqual(@as(i32, 0), asset.load(&[_]u8{}));
    try std.testing.expectEqual(@as(u32, 0), asset.word(0));
    try std.testing.expectEqual(@as(u32, 0), asset.n_bytes);
}

test "plane: oversize blob rejects loudly (ERR_LIMIT_ASSET)" {
    installWorld();
    // PLANE_SIZE is comptime (default profile 16MB) — one byte past it
    const too_big = try std.testing.allocator.alloc(u8, asset.PLANE_SIZE + 1);
    defer std.testing.allocator.free(too_big);
    try std.testing.expectEqual(c.ERR_LIMIT_ASSET, asset.load(too_big));
    // a failed load must not have half-installed anything
    try std.testing.expectEqual(@as(u32, 0), asset.n_bytes);
}

test "plane: the plane lives OUTSIDE the hashed image (structural)" {
    // If a future refactor ever folded the plane into c.mem, this fails
    // loudly — the whole P24 split rests on the address ranges being
    // disjoint (hash, snapshot, rollback all walk c.mem only).
    const mem_lo = @intFromPtr(&c.mem);
    const mem_hi = mem_lo + c.MEM_SIZE;
    const pl_lo = @intFromPtr(&asset.plane);
    const pl_hi = pl_lo + asset.PLANE_SIZE;
    try std.testing.expect(pl_hi <= mem_lo or pl_lo >= mem_hi);
}
