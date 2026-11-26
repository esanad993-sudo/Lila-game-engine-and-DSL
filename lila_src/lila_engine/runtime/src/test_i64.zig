//! runtime/src/test_i64.zig — v54 i64/u64 (the 64-bit integer scalars) tests.
//!
//! TWO layers:
//!   1. DIRECT semantics pins on core.zig's single-source fns (the exact
//!      code the interpreter AND both AOT backends run — the contracts:
//!      wrap-defined arithmetic, div/mod soft-lands, shift masking,
//!      signed/unsigned compare, the conversion lattice).
//!   2. The fixture (test_i64_fixture.lila, wire v14) run through the REAL
//!      engine: the two-cell LD/ST law, the schema tags 8/9, the pool
//!      field widths, and the f64 bridge conversions — asserted against
//!      independently computed 64-bit values.
//!
//! Regenerate the fixture with:
//!   ../compiler/target/release/lilac build test_i64_fixture.lila \
//!       -o test_i64_fixture.libyte

const std = @import("std");
const c = @import("core.zig");
const engine = @import("engine.zig");
const ent = @import("entity.zig");
const ff = @import("ffast.zig");

const MIN64: u64 = 0x8000000000000000;
const MAX64: u64 = 0xFFFFFFFFFFFFFFFF;

fn loadFixture() ![]const u8 {
    return @embedFile("test_i64_fixture.libyte");
}

// ---------------- layer 1: the core.zig contract pins ----------------

test "i64: add/sub/mul wrap exactly like two's complement" {
    try std.testing.expectEqual(@as(u64, 0xFFFFFFFFFFFFFFFE), c.i64Add(0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF)); // -1 + -1 = -2
    try std.testing.expectEqual(@as(u64, MIN64), c.i64Add(0x7FFFFFFFFFFFFFFF, 1)); // MAX + 1 wraps to MIN
    try std.testing.expectEqual(@as(u64, 0x7FFFFFFFFFFFFFFF), c.i64Sub(MIN64, 1)); // MIN - 1 wraps to MAX
    try std.testing.expectEqual(@as(u64, 0), c.i64Mul(0x100000000, 0x100000000)); // 2^32 * 2^32 = 2^64 -> wraps to 0
    try std.testing.expectEqual(@as(u64, 0x1000000000000000), c.i64Mul(0x100000000, 0x10000000)); // 2^32 * 2^28 = 2^60
    try std.testing.expectEqual(@as(u64, MIN64), c.i64Mul(0x8000000000000000, 1)); // MIN * 1
    try std.testing.expectEqual(@as(u64, 0), c.i64Mul(0x8000000000000000, 0)); // * 0
}

test "i64: div contracts — y==0 -> 0, MIN/-1 -> MIN (the wrap)" {
    try std.testing.expectEqual(@as(u64, 0), c.i64DivS(100, 0));
    try std.testing.expectEqual(@as(u64, 7), c.i64DivS(100, 14));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -7))), c.i64DivS(@bitCast(@as(i64, -100)), 14));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -7))), c.i64DivS(100, @bitCast(@as(i64, -14))));
    try std.testing.expectEqual(MIN64, c.i64DivS(MIN64, @bitCast(@as(i64, -1))));
    try std.testing.expectEqual(@as(u64, 0), c.i64DivU(100, 0));
    try std.testing.expectEqual(MAX64, c.i64DivU(MAX64, 1));
}

test "i64: mod contracts — y==0 -> 0, MIN%-1 -> 0" {
    try std.testing.expectEqual(@as(u64, 0), c.i64ModS(100, 0));
    try std.testing.expectEqual(@as(u64, 2), c.i64ModS(17, 5));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -2))), c.i64ModS(@bitCast(@as(i64, -17)), 5));
    try std.testing.expectEqual(@as(u64, 2), c.i64ModS(17, @bitCast(@as(i64, -5))));
    try std.testing.expectEqual(@as(u64, 0), c.i64ModS(MIN64, @bitCast(@as(i64, -1))));
    try std.testing.expectEqual(@as(u64, 0), c.i64ModU(100, 0));
    try std.testing.expectEqual(@as(u64, 3), c.i64ModU(MAX64, 4)); // 2^64-1 = 4k+3
}

test "i64: neg is wrapping two's complement" {
    try std.testing.expectEqual(@as(u64, 0xFFFFFFFFFFFFFFFE), c.i64Neg(2));
    try std.testing.expectEqual(@as(u64, 2), c.i64Neg(0xFFFFFFFFFFFFFFFE));
    try std.testing.expectEqual(MIN64, c.i64Neg(MIN64)); // -MIN wraps to MIN
    try std.testing.expectEqual(@as(u64, 0), c.i64Neg(0));
}

test "i64: shifts mask & 63; >> is arithmetic (i64) / logical (u64)" {
    try std.testing.expectEqual(@as(u64, 32), c.i64Shl(1, 5));
    try std.testing.expectEqual(@as(u64, 32), c.i64Shl(1, 69)); // & 63
    try std.testing.expectEqual(@as(u64, MIN64), c.i64Shl(1, 63));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -16))), c.i64ShrS(@bitCast(@as(i64, -256)), 4));
    try std.testing.expectEqual(@as(u64, 0x0FFFFFFFFFFFFFF0), c.i64ShrU(@bitCast(@as(i64, -256)), 4));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -1) >> 36)), c.i64ShrS(@bitCast(@as(i64, -1)), 164)); // 164 & 63 = 36
}

test "i64: compares — signed vs unsigned on the SAME bits" {
    // 0xFFFFFFFFFFFFFFFF = -1 signed, MAX unsigned
    try std.testing.expectEqual(@as(i32, 1), c.i64LtS(MAX64, 0)); // -1 < 0
    try std.testing.expectEqual(@as(i32, 0), c.i64LtU(MAX64, 0)); // MAX < 0 is false
    try std.testing.expectEqual(@as(i32, 1), c.i64LtU(0, MAX64)); // 0 < MAX
    try std.testing.expectEqual(@as(i32, 1), c.i64GtU(MAX64, 1));
    try std.testing.expectEqual(@as(i32, 0), c.i64GtS(MAX64, 1)); // -1 > 1 is false
    try std.testing.expectEqual(@as(i32, 1), c.i64LeS(MAX64, 0)); // -1 <= 0
    try std.testing.expectEqual(@as(i32, 1), c.i64GeS(0, MAX64)); // 0 >= -1
    try std.testing.expectEqual(@as(i32, 1), c.i64Eq(MAX64, MAX64));
    try std.testing.expectEqual(@as(i32, 1), c.i64Ne(MAX64, 0));
    // MIN = 0x8000... : signed lowest, unsigned mid-range
    try std.testing.expectEqual(@as(i32, 1), c.i64LtS(MIN64, MAX64)); // MIN < -1
    try std.testing.expectEqual(@as(i32, 0), c.i64LtU(MAX64, MIN64)); // MAX < MIN unsigned is false (MAX is the largest)
}

test "i64: the conversion lattice — widen, narrow, retag" {
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -5))), c.i2i64(-5));
    try std.testing.expectEqual(@as(u64, 0x00000000FFFFFFFB), c.u2i64(-5));
    try std.testing.expectEqual(@as(i32, -1), c.i642i(MAX64));
    try std.testing.expectEqual(@as(i32, 0), c.i642i(MIN64)); // low cell 0
    try std.testing.expectEqual(@as(i32, 0x12345678), c.i642i(0x0000000912345678));
}

test "i64: f64 conversions — RNE widening, truncating/saturating narrowing" {
    // 2^53 + 1 -> RNE -> 2^53 (the tie rounds to even)
    try std.testing.expectEqual(@as(u64, 0x4340000000000000), ff.u642f64(9007199254740993));
    try std.testing.expectEqual(@as(u64, 0xC330000000000001), ff.i642f64(@bitCast(@as(i64, -4503599627370497)))); // -(2^52+1) is EXACT (53-bit significand)
    // exact small values
    try std.testing.expectEqual(@as(u64, 0x419D6F3454000000), ff.i642f64(123456789));
    // u64 max -> 2^64 exactly (RNE up)
    try std.testing.expectEqual(@as(u64, 0x43F0000000000000), ff.u642f64(MAX64));
    // f642i64: trunc toward zero
    try std.testing.expectEqual(@as(i64, 123456789), ff.f642i64(0x419D6F3454C00000)); // 123456789.75
    try std.testing.expectEqual(@as(i64, -123456789), ff.f642i64(0xC19D6F3454C00000));
    // saturate at the edges (and ±inf)
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), ff.f642i64(0x464F8DEF8808B024)); // 5e30
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), ff.f642i64(0xC64F8DEF8808B024)); // -5e30
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), ff.f642i64(0x7FF0000000000000)); // +inf
    // NaN -> 0
    try std.testing.expectEqual(@as(i64, 0), ff.f642i64(0x7FF8000000000000));
    // f642u64: negatives saturate to 0, +inf -> MAX
    try std.testing.expectEqual(@as(u64, 0), ff.f642u64(0xC1E0000000000000)); // -2^31: negative saturates to 0
    try std.testing.expectEqual(@as(u64, 0), ff.f642u64(0x7FF8000000000000)); // NaN
    try std.testing.expectEqual(MAX64, ff.f642u64(0x7FF0000000000000)); // +inf
    try std.testing.expectEqual(@as(u64, 18446744073709551615), ff.f642u64(0x43F0000000000000)); // 2^64 -> saturate
    // round trip: i64 -> f64 -> i64 for a small exact value
    const small: i64 = 9876543210;
    try std.testing.expectEqual(small, ff.f642i64(ff.i642f64(small)));
}

// ---------------- layer 2: the engine fixture (wire v14) ----------------

test "i64: fixture runs and the globals carry the exact 64-bit cells" {
    const blob = try loadFixture();
    const rc = engine.init(blob);
    try std.testing.expectEqual(@as(i32, c.ERR_OK), rc);

    // read every i64/u64 global through the REAL two-cell LD law
    // (globalLoad64) and assert the independently computed values.
    // The tf registry follows GLOBAL DECLARATION ORDER:
    //   0=a 1=b 2=d 3=m 4=sh 5=c1 6=c2 7=c3 8..11=f1..f4 12..14=w1..w3
    const gl = struct {
        fn rd64(tf: u32) u64 {
            return ent.globalLoad64(tf);
        }
    };

    // a = 4000000000 * 4000000000: raw bits 0xDE0B6B3A76400000 (the i64
    // reading -2446744073709551616 — two's complement, not truncated)
    try std.testing.expectEqual(@as(u64, 0xDE0B6B3A76400000), gl.rd64(0));
    // b = u64(-2) wraps: 0 - 2 = MAX-1
    try std.testing.expectEqual(@as(u64, 0xFFFFFFFFFFFFFFFE), gl.rd64(1));
    // d = MIN (100/0 -> 0; + MIN; / -1 -> MIN wrap)
    try std.testing.expectEqual(MIN64, gl.rd64(2));
    // m = 2 (MIN%-1 -> 0; + 17%5)
    try std.testing.expectEqual(@as(u64, 2), gl.rd64(3));
    // sh = 49 ((1<<5)+(1<<69&63) - 16 + 1)
    try std.testing.expectEqual(@as(u64, 49), gl.rd64(4));
    // c1 = 1 (signed: -1 < 0)
    try std.testing.expectEqual(@as(u64, 1), gl.rd64(5));
    // c2 = 0 (unsigned: MAX < 1 is false)
    try std.testing.expectEqual(@as(u64, 0), gl.rd64(6));
    // c3 = 1 (unsigned: MAX > 1)
    try std.testing.expectEqual(@as(u64, 1), gl.rd64(7));
    // w1 = 123456789 (trunc) + i64(NaN)=0
    try std.testing.expectEqual(@as(u64, 123456789), gl.rd64(12));
    // w2 = -123456789
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -123456789))), gl.rd64(13));
    // w3 = MAX (saturate)
    try std.testing.expectEqual(@as(u64, 0x7FFFFFFFFFFFFFFF), gl.rd64(14));

    // the f64 globals: 2^53+1 -> 2^53; -(2^52+1) exact; u64 max -> 2^64;
    // NaN canonical
    const f1 = ent.globalLoad64(8);
    try std.testing.expectEqual(@as(u64, 0x4340000000000000), f1);
    const f2 = ent.globalLoad64(9);
    try std.testing.expectEqual(@as(u64, 0xC330000000000001), f2); // -(2^52+1) exact (53-bit significand)
    const f3 = ent.globalLoad64(10);
    try std.testing.expectEqual(@as(u64, 0x43F0000000000000), f3);
    const f4 = ent.globalLoad64(11);
    try std.testing.expectEqual(@as(u64, 0x7FF8000000000000), f4); // canonical NaN
}

test "i64: the v14 version and schema tags ride the loader" {
    const blob = try loadFixture();
    // the version word rides the header right after the LIBY magic —
    // v14 (the loader allowlisted it; ERR_VERSION otherwise — the
    // negtest's tamper leg flips the byte and asserts the refusal).
    try std.testing.expect(blob.len > 6);
    try std.testing.expectEqual(@as(u16, 14), std.mem.readInt(u16, blob[4..6], .little));
    const rc = engine.init(blob);
    try std.testing.expectEqual(@as(i32, c.ERR_OK), rc);
    // every i64 global carries schema vt tag 8; the u64 tag 9 (tf 1, 7)
    try std.testing.expectEqual(@as(u8, 8), c.tfVt(0));
    try std.testing.expectEqual(@as(u8, 9), c.tfVt(1));
    try std.testing.expectEqual(@as(u8, 9), c.tfVt(7));
    // the f64 globals keep tag 5
    try std.testing.expectEqual(@as(u8, 5), c.tfVt(8));
    // every 64-bit field is 64 bits wide (the two-cell law's source)
    try std.testing.expectEqual(@as(u8, 64), c.tfBits(0) & 0x7F);
    try std.testing.expectEqual(@as(u8, 64), c.tfBits(1) & 0x7F);
}

test "i64: pool fields with tags 8/9 carry two-cell widths" {
    // The fixture declares pool Shard { t: fixed  k: i64  n: u64  c: u8 }
    // and pushes three rows in init. The end-to-end pool law (width-aware
    // PL_PUSH/PL_LD64/PL_ST64 + the tag-aware psort bias) is pinned by
    // demo/diff_i64.lila in run_diff — 600 frames, three tiers,
    // bit-identical; HERE we pin the loader-derived schema itself.
    const blob = try loadFixture();
    const rc = engine.init(blob);
    try std.testing.expectEqual(@as(i32, c.ERR_OK), rc);
    try std.testing.expectEqual(@as(u32, 1), c.n_pools);
    // field order is declaration order: t(0) k(1) n(2) c(3)
    try std.testing.expectEqual(@as(u8, 1), c.pool_fw[0][0]); // fixed: one cell
    try std.testing.expectEqual(@as(u8, 2), c.pool_fw[0][1]); // i64: TWO cells
    try std.testing.expectEqual(@as(u8, 2), c.pool_fw[0][2]); // u64: TWO cells
    try std.testing.expectEqual(@as(u8, 1), c.pool_fw[0][3]); // u8: one cell
    try std.testing.expectEqual(@as(u8, 0), c.pool_fvt[0][0]); // fixed tag
    try std.testing.expectEqual(@as(u8, 8), c.pool_fvt[0][1]); // i64 tag
    try std.testing.expectEqual(@as(u8, 9), c.pool_fvt[0][2]); // u64 tag
    // the column prefix sum: t@0, k@1, n@3, c@5 (cells)
    try std.testing.expectEqual(@as(u8, 0), c.pool_fcol[0][0]);
    try std.testing.expectEqual(@as(u8, 1), c.pool_fcol[0][1]);
    try std.testing.expectEqual(@as(u8, 3), c.pool_fcol[0][2]);
    try std.testing.expectEqual(@as(u8, 5), c.pool_fcol[0][3]);
    // three rows pushed; read k back through the 64-bit pool lanes (the
    // hi cell rides LANE 1's OWN column — the v23.7 part 3 law)
    try std.testing.expectEqual(@as(u32, 3), c.poolCount(0));
    // row 0: k = -5 (sign-extended bits)
    const k0: u64 = (@as(u64, @as(u32, @bitCast(c.rd32(c.poolLaneBase(0, 1, 1) + 0 * 4)))) << 32)
        | @as(u64, @as(u32, @bitCast(c.rd32(c.poolLaneBase(0, 1, 0) + 0 * 4))));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -5))), k0);
    // row 1: k = 7
    const k1: u64 = (@as(u64, @as(u32, @bitCast(c.rd32(c.poolLaneBase(0, 1, 1) + 1 * 4)))) << 32)
        | @as(u64, @as(u32, @bitCast(c.rd32(c.poolLaneBase(0, 1, 0) + 1 * 4))));
    try std.testing.expectEqual(@as(u64, 7), k1);
}
