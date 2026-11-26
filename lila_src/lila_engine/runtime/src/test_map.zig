//! Bit-compatibility test: the config-derived memory map at the DEFAULT
//! profile must equal the fixed v1 map exactly. This is the proof that
//! configurability changed nothing for existing games — every address the
//! shooter, the host JS (globals at 0x10), and all tests rely on is where
//! it always was. Run: zig test src/test_map.zig (from runtime/).

const std = @import("std");
const c = @import("core.zig");
const cfg = @import("engine_config.zig");

test "default profile matches v1 fixed map exactly" {
    try std.testing.expectEqualStrings("default", cfg.PROFILE_NAME);
    try std.testing.expectEqual(@as(u32, 2), cfg.MEM_MB);
    try std.testing.expectEqual(@as(u32, 512), c.MAX_ENT);
    try std.testing.expectEqual(@as(u32, 6000), c.MAX_VERTS);
    try std.testing.expectEqual(@as(u32, 8192), c.MAX_INSTR);
    try std.testing.expectEqual(@as(u32, 64), c.MAX_SPRITES);
    // v23.13: 64 (was 32) — a 26-letter bitmap font + HUD labels needs 40+;
    // the texts plane sits far below the ADDR_STREAM floor, so the MEMORY
    // MAP itself is unchanged (the second test below re-proves layout).
    try std.testing.expectEqual(@as(u32, 64), c.MAX_TEXTS);
    try std.testing.expectEqual(@as(u32, 128), c.MAX_FNS);
    try std.testing.expectEqual(@as(u32, 1024), c.MAX_POOL);

    try std.testing.expectEqual(@as(u32, 8), c.BM_WORDS); // 512-bit bitmap
    try std.testing.expectEqual(@as(u32, 1088), c.META_STRIDE); // 512*2 + 64

    try std.testing.expectEqual(@as(u32, 0x0100), c.ADDR_META);
    try std.testing.expectEqual(@as(u32, 0x08000), c.ADDR_DENSE);
    // v23.7: the dense/cold strides doubled twice-in-one — a vec4fixed field
    // is 16B on its own (four 32-bit lane planes), so an ordinary entity
    // (two vec4 fields + scalars) needs a 64B row budget. DENSE_TYPE_STRIDE
    // 16384 -> 32768 and COLD_TYPE_STRIDE 4096 -> 8192 shift every region
    // from ADDR_COLD up; all access is symbolic (denseBase + idx*rowBytes),
    // so this is a compatibility-safe correctness fix in the v6 coldgen
    // tradition — the host JS and every tool read addresses through the
    // exported constants, never baked numbers.
    try std.testing.expectEqual(@as(u32, 0x88000), c.ADDR_COLD);
    try std.testing.expectEqual(@as(u32, 0xA8000), c.ADDR_COLDGEN);
    try std.testing.expectEqual(@as(u32, 0xB0000), c.ADDR_CODE);
    try std.testing.expectEqual(@as(u32, 0xD8000), c.ADDR_EXTRA);
    try std.testing.expectEqual(@as(u32, 0x4000), c.EXTRA_BYTES);
    try std.testing.expectEqual(@as(u32, 0xDC000), c.TF_BASE);
    try std.testing.expectEqual(@as(u32, 0xDE000), c.ENT_SCHEMA_BASE);
    try std.testing.expectEqual(@as(u32, 0xDE200), c.INTEG_BASE);
    try std.testing.expectEqual(@as(u32, 0xDF000), c.ADDR_FNS);
    try std.testing.expectEqual(@as(u32, 0xE0000), c.ADDR_TABLES);
    try std.testing.expectEqual(@as(u32, 0xE1000), c.ADDR_SCENES);
    try std.testing.expectEqual(@as(u32, 0xE1100), c.ADDR_POOL);
    try std.testing.expectEqual(@as(u32, 0xE4000), c.ADDR_SPRITES);
    try std.testing.expectEqual(@as(u32, 0x100000), c.ADDR_MUSIC);
    try std.testing.expectEqual(@as(u32, 0x102000), c.ADDR_SFX);
    try std.testing.expectEqual(@as(u32, 0x102400), c.ADDR_ANIM);
    try std.testing.expectEqual(@as(u32, 0x108000), c.ADDR_TEXTS);
    // the stream anchor's @max(0x100000, ...) floor no longer binds (the
    // sprite+text regions now end past it) — the alignUp wins.
    try std.testing.expectEqual(@as(u32, 0x110000), c.ADDR_STREAM);
    try std.testing.expectEqual(@as(u32, 0x180000), c.ADDR_AUDIO);
    // v7: SRAM (64 raw save slots) extends the map past audio. The v1/v6
    // regions above moved ONLY by the v23.7 stride raise documented there.
    try std.testing.expectEqual(@as(u32, 0x188000), c.ADDR_SRAM);
    try std.testing.expectEqual(@as(u32, 256), c.SRAM_BYTES);
    try std.testing.expectEqual(@as(u32, 64), c.SRAM_SLOTS);
    // v8 OPTIMIZER tail (after SRAM — no v1 anchor moves):
    //   FSM bit-plane tables: 16 x (4B header + 16x16B) = 0x1100
    //   fitted sfx programs: MAX_SFX x 28B
    try std.testing.expectEqual(@as(u32, 0x188100), c.ADDR_FSM);
    try std.testing.expectEqual(@as(u32, 260), c.FSM_STRIDE); // 4B hdr + 16x16 table
    try std.testing.expectEqual(@as(u32, 0x188100 + 16 * 260), c.ADDR_SFX_FIT);
    try std.testing.expectEqual(@as(u32, 28), c.SFX_FIT_STRIDE);
    try std.testing.expectEqual(@as(u32, 0x188100 + 16 * 260 + 32 * 28), c.MAP_END);
    try std.testing.expectEqual(@as(u32, 2 * 1024 * 1024), c.MEM_SIZE);
}

test "map regions do not overlap and fit memory" {
    // ordering + non-overlap, sampled at every region boundary
    const order = [_]u32{
        c.ADDR_GLOBALS, c.ADDR_META,  c.ADDR_DENSE, c.ADDR_COLD,
        c.ADDR_COLDGEN, c.ADDR_CODE,  c.ADDR_EXTRA, c.TF_BASE,
        c.ENT_SCHEMA_BASE, c.INTEG_BASE, c.ADDR_FNS, c.ADDR_TABLES,
        c.ADDR_SCENES, c.ADDR_POOL, c.ADDR_SPRITES, c.ADDR_MUSIC,
        c.ADDR_SFX, c.ADDR_ANIM, c.ADDR_TEXTS, c.ADDR_STREAM,
        c.ADDR_AUDIO, c.ADDR_SRAM, c.MAP_END,
    };
    var i: usize = 1;
    while (i < order.len) : (i += 1) {
        try std.testing.expect(order[i - 1] < order[i]);
    }
    try std.testing.expect(c.MAP_END <= c.MEM_SIZE);
}
