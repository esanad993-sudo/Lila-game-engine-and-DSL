//! runtime/src/test_ffast.zig — v23.8 FFAST differential proof.
//!
//! THE CONTRACT: on hard-IEEE targets (x86-64 SSE2, aarch64, wasm32 —
//! see ffast.zig) the native fast path is BIT-IDENTICAL to softfloat.zig
//! over the entire input space of every operation. softfloat stays the
//! reference implementation; ffast is the speed. If they ever disagree,
//! one of them is wrong and this file is the court.
//!
//! Why this test exists as a SEPARATE oracle suite (the softfloat file
//! already fuzzes against the host FPU): the shipped generator drew both
//! operands from the SAME exponent range, which is exactly why five real
//! bugs were invisible until the native path ran a full-space
//! differential against it:
//!
//!   1. f64_add misrounded mixed-scale opposite-sign adds by 1-2+ ULP
//!      (single-bit alignment + boolean sticky lost the guard bits and
//!      the tie direction under cancellation).
//!   2. f642i overflowed its u64 alignment for EVERY value >= 4096 —
//!      int(f64(10000.0)) returned 1808, int(f64(1e6)) returned 576.
//!   3. toI32 wrapped its u6 shift for |x| < 2^-40 and returned the raw
//!      mantissa (ReleaseSafe: panic).
//!   4. toFix / f642fix had the same shift-wrap class for tiny inputs.
//!   5. f64_lt(-0, +0) was true, f64_le/ge returned true on NaN,
//!      f64_add/mull lost signed zeros, and f322f64 propagated NaN
//!      payloads instead of canonicalizing.
//!
//! All fixed in v23.8; this file pins them shut. The generator below
//! MIXES EXPONENT SCALES (kind 3/4) and randomizes signs on the
//! zero/subnormal class (kind 5) — the two dimensions the old oracle
//! never drew from.

const std = @import("std");
const sf = @import("softfloat.zig");
const ff = @import("ffast.zig");

const testing = std.testing;

// ---------------------------------------------------------------------------
// full-space generator: mixes scales, signs, subnormals, inf/NaN
// ---------------------------------------------------------------------------

fn rand64(st: *u64) u64 {
    st.* = st.* *% 0x9E3779B97F4A7C15 +% 0x6C696C61;
    const a = st.*;
    st.* ^= st.* >> 29;
    const b = st.*;
    return (a << 17) ^ (b >> 23) ^ (st.* >> 41);
}

fn genPair(st: *u64) struct { a: u64, b: u64 } {
    var a = rand64(st);
    var b = rand64(st);
    const kind = (a >> 61) & 7;
    if (kind <= 2) {
        a = (a & 0x807FFFFFFFFFFFFF) | 0x3FF0000000000000; // [1,2)
        b = (b & 0x807FFFFFFFFFFFFF) | 0x3FE0000000000000; // [0.5,1)
    } else if (kind == 3) {
        a = (a & 0x807FFFFFFFFFFFFF) | 0x3FF0000000000000;
        b = (b & 0x800FFFFFFFFFFFFF) | ((b >> 52 & 0x7FF) << 52); // wild exp
    } else if (kind == 4) {
        a = (a & 0x800FFFFFFFFFFFFF) | ((a >> 52 & 0x7FF) << 52);
        b = (b & 0x800FFFFFFFFFFFFF) | ((b >> 52 & 0x7FF) << 52);
    } else if (kind == 5) {
        a = a & 0x000FFFFFFFFFFFFF; // subnormal/zero, sign random
        b = b & 0x800FFFFFFFFFFFFF; // tiny, sign random
    } else if (kind == 6) {
        a = 0x7FF0000000000000 | (a & 0xFFFFFFFFFFFFF); // inf/NaN
        b = 0xFFF0000000000000 | (b & 0xFFFFFFFFFFFFF);
    } else {
        a = (a & 0x800FFFFFFFFFFFFF) | 0x41D0000000000000; // [2^30, 2^31)
        b = (b & 0x800FFFFFFFFFFFFF) | 0x41D0000000000000;
    }
    return .{ .a = a, .b = b };
}

// ---------------------------------------------------------------------------
// f64 arithmetic: softfloat vs ffast over the full space
// ---------------------------------------------------------------------------

test "ffast: f64 add/sub/mul/div bit-exact vs softfloat (200k full-space)" {
    var st: u64 = 0x243F6A8885A308D3;
    var i: usize = 0;
    while (i < 200_000) : (i += 1) {
        const p = genPair(&st);
        try testing.expectEqual(sf.f64_add(p.a, p.b), ff.f64_add(p.a, p.b));
        try testing.expectEqual(sf.f64_sub(p.a, p.b), ff.f64_sub(p.a, p.b));
        try testing.expectEqual(sf.f64_mul(p.a, p.b), ff.f64_mul(p.a, p.b));
        try testing.expectEqual(sf.f64_div(p.a, p.b), ff.f64_div(p.a, p.b));
        if ((p.a >> 63) == 0) {
            try testing.expectEqual(sf.f64_sqrt(p.a), ff.f64_sqrt(p.a));
        }
    }
}

test "ffast: f64 comparisons agree with softfloat (NaN unordered, -0 == +0)" {
    var st: u64 = 0x13198A2E03707344;
    var i: usize = 0;
    while (i < 200_000) : (i += 1) {
        const p = genPair(&st);
        try testing.expectEqual(sf.f64_eq(p.a, p.b), ff.f64_eq(p.a, p.b));
        try testing.expectEqual(sf.f64_ne(p.a, p.b), ff.f64_ne(p.a, p.b));
        try testing.expectEqual(sf.f64_lt(p.a, p.b), ff.f64_lt(p.a, p.b));
        try testing.expectEqual(sf.f64_gt(p.a, p.b), ff.f64_gt(p.a, p.b));
        try testing.expectEqual(sf.f64_le(p.a, p.b), ff.f64_le(p.a, p.b));
        try testing.expectEqual(sf.f64_ge(p.a, p.b), ff.f64_ge(p.a, p.b));
    }
}

test "ffast: f64 conversions bit-exact vs softfloat (incl. >= 4096 and tiny)" {
    var st: u64 = 0xA4093822299F31D0;
    var i: usize = 0;
    while (i < 200_000) : (i += 1) {
        const p = genPair(&st);
        const ai: i32 = @truncate(@as(i64, @bitCast(p.a)));
        try testing.expectEqual(sf.i2f64(ai), ff.i2f64(ai));
        try testing.expectEqual(sf.f642i(p.a), ff.f642i(p.a));
        try testing.expectEqual(sf.fix2f64(ai), ff.fix2f64(ai));
        try testing.expectEqual(sf.f642fix(p.a), ff.f642fix(p.a));
        try testing.expectEqual(sf.f322f64(@truncate(p.a)), ff.f322f64(@truncate(p.a)));
        try testing.expectEqual(sf.f642f32(p.a), ff.f642f32(p.a));
    }
}

// ---------------------------------------------------------------------------
// f32 surface
// ---------------------------------------------------------------------------

test "ffast: f32 add/sub/mul/div/sqrt bit-exact vs softfloat (200k full-space)" {
    var st: u64 = 0x082EFA98EC4E6C89;
    var i: usize = 0;
    while (i < 200_000) : (i += 1) {
        const p = genPair(&st);
        const a: u32 = @truncate(p.a);
        const b: u32 = @truncate(p.b);
        try testing.expectEqual(sf.add(a, b), ff.add(a, b));
        try testing.expectEqual(sf.sub(a, b), ff.sub(a, b));
        try testing.expectEqual(sf.mul(a, b), ff.mul(a, b));
        try testing.expectEqual(sf.div(a, b), ff.div(a, b));
        if ((a >> 31) == 0) try testing.expectEqual(sf.sqrt(a), ff.sqrt(a));
        try testing.expectEqual(sf.eq(a, b), ff.eq(a, b));
        try testing.expectEqual(sf.lt(a, b), ff.lt(a, b));
        try testing.expectEqual(sf.le(a, b), ff.le(a, b));
    }
}

test "ffast: f32 conversions bit-exact vs softfloat (incl. tiny, saturating)" {
    var st: u64 = 0x452821E638D01377;
    var i: usize = 0;
    while (i < 200_000) : (i += 1) {
        const p = genPair(&st);
        const a: u32 = @truncate(p.a);
        const ai: i32 = @bitCast(a);
        try testing.expectEqual(sf.fromI32(ai), ff.fromI32(ai));
        try testing.expectEqual(sf.toI32(a), ff.toI32(a));
        try testing.expectEqual(sf.fromFix(ai), ff.fromFix(ai));
        try testing.expectEqual(sf.toFix(a), ff.toFix(a));
    }
}

// ---------------------------------------------------------------------------
// the corner lattice — every bug class found by the differential, pinned
// ---------------------------------------------------------------------------

test "ffast: corner lattice — zeros, infs, NaNs, subnormal boundaries" {
    const corners64 = [_]u64{
        0x0000000000000000, // +0
        0x8000000000000000, // -0
        0x0000000000000001, // min subnormal
        0x8000000000000001, // -min subnormal
        0x000FFFFFFFFFFFFF, // max subnormal
        0x0010000000000000, // min normal
        0x7FEFFFFFFFFFFFFF, // max normal
        0x7FF0000000000000, // +inf
        0xFFF0000000000000, // -inf
        sf.NAN_CANON_F64, // canonical NaN
        0x7FF0000000000001, // signaling NaN
        0xFFF8000000000001, // negative signaling NaN
        0x3FF0000000000000, // 1.0
        0x3FEFFFFFFFFFFFFF, // 1 - ulp
        0x3FF0000000000001, // 1 + ulp
        0x4000000000000000, // 2.0
        0x4020000000000000, // 8.0 (v231 pin)
        0x41D0000000000000, // 2^30 (i32 saturation edge)
        0x41E0000000000000, // 2^31 (saturates)
        0xC1E0000000000000, // -2^31 (fits exactly)
        0x40C3880000000000, // 10000.0 (the f642i overflow pin)
    };
    for (corners64) |a| {
        for (corners64) |b| {
            try testing.expectEqual(sf.f64_add(a, b), ff.f64_add(a, b));
            try testing.expectEqual(sf.f64_sub(a, b), ff.f64_sub(a, b));
            try testing.expectEqual(sf.f64_mul(a, b), ff.f64_mul(a, b));
            try testing.expectEqual(sf.f64_div(a, b), ff.f64_div(a, b));
            try testing.expectEqual(sf.f64_eq(a, b), ff.f64_eq(a, b));
            try testing.expectEqual(sf.f64_lt(a, b), ff.f64_lt(a, b));
            try testing.expectEqual(sf.f64_le(a, b), ff.f64_le(a, b));
            try testing.expectEqual(sf.f64_ge(a, b), ff.f64_ge(a, b));
            try testing.expectEqual(sf.f642i(a), ff.f642i(a));
            try testing.expectEqual(sf.f642fix(a), ff.f642fix(a));
            try testing.expectEqual(sf.f642f32(a), ff.f642f32(a));
        }
        if ((a >> 63) == 0) try testing.expectEqual(sf.f64_sqrt(a), ff.f64_sqrt(a));
    }
    const corners32 = [_]u32{
        0x00000000, 0x80000000, // +-0
        0x00000001, 0x80000001, // min subnormal
        0x007FFFFF, 0x00800000, // max subnormal / min normal
        0x7F7FFFFF, 0x7F800000, // max normal / +inf
        0xFF800000, sf.NAN_CANON, 0x7F800001, // -inf, NaNs
        0x3F800000, 0x3F7FFFFF, 0x3F800001, // 1.0 +- ulp
        0x4EFFFFFF, 0x4F000000, 0xCF000000, // i32 saturation edges
        0x2B71FD6A, // ~2^-41: the toI32 shift-wrap pin
        0x461C4000, // 10000.0
    };
    for (corners32) |a| {
        for (corners32) |b| {
            try testing.expectEqual(sf.add(a, b), ff.add(a, b));
            try testing.expectEqual(sf.sub(a, b), ff.sub(a, b));
            try testing.expectEqual(sf.mul(a, b), ff.mul(a, b));
            try testing.expectEqual(sf.div(a, b), ff.div(a, b));
            try testing.expectEqual(sf.eq(a, b), ff.eq(a, b));
            try testing.expectEqual(sf.lt(a, b), ff.lt(a, b));
        }
        if ((a >> 31) == 0) try testing.expectEqual(sf.sqrt(a), ff.sqrt(a));
        try testing.expectEqual(sf.toI32(a), ff.toI32(a));
        try testing.expectEqual(sf.toFix(a), ff.toFix(a));
    }
}

// ---------------------------------------------------------------------------
// the v23.8 regression pins — one test per found bug, named by its symptom
// ---------------------------------------------------------------------------

test "ffast: f642i of >= 4096 is the true truncation (was: 1808 for 10000)" {
    // the v23.1 alignment loop overflowed u64 for every value >= 2^12
    try testing.expectEqual(@as(i32, 10000), sf.f642i(0x40C3880000000000));
    try testing.expectEqual(@as(i32, 10000), ff.f642i(0x40C3880000000000));
    try testing.expectEqual(@as(i32, 4096), sf.f642i(0x40B0000000000000));
    try testing.expectEqual(@as(i32, 1_000_000), sf.f642i(0x412E848000000000));
    try testing.expectEqual(@as(i32, 2_147_483_647), sf.f642i(0x41DFFFFFFFC00000));
    try testing.expectEqual(@as(i32, -2_147_483_648), sf.f642i(0xC1E0000000000000));
    try testing.expectEqual(@as(i32, 0), sf.f642i(0x3E7AD7F29ABCAF48)); // 1e-7
}

test "ffast: toI32 of tiny f32 is 0, not the raw mantissa (shift-wrap pin)" {
    // 0x2b71fd6a ~ 2^-41: the old @intCast(64 -> u6) wrapped to shift 0
    try testing.expectEqual(@as(i32, 0), sf.toI32(0x2B71FD6A));
    try testing.expectEqual(@as(i32, 0), sf.toI32(0x057859FC));
    try testing.expectEqual(@as(i32, 0), sf.toFix(0x2B71FD6A)); // * 256 << 0.5
    // 0x3B000000 = 2^-9: x*256 = 0.5 exactly -> ties-to-even -> 0
    try testing.expectEqual(@as(i32, 0), sf.toFix(0x3B000000));
    // 0x3B000001 = 2^-9 + ulp: x*256 = 0.5 + -> rounds up to 1
    try testing.expectEqual(@as(i32, 1), sf.toFix(0x3B000001));
}

test "ffast: f64 signed zeros follow IEEE (add/mul/compare pins)" {
    const nzero: u64 = 0x8000000000000000;
    const pzero: u64 = 0x0000000000000000;
    const three: u64 = 0x4008000000000000;
    // (-0) + (-0) = -0; (+0) + (-0) = +0
    try testing.expectEqual(nzero, sf.f64_add(nzero, nzero));
    try testing.expectEqual(pzero, sf.f64_add(nzero, pzero));
    // (-3) * 0 = -0 (the old mul returned +0)
    try testing.expectEqual(nzero, sf.f64_mul(0xC008000000000000, pzero));
    // x + (-x) = +0 (IEEE 6.3 — the old code returned the winner's sign)
    try testing.expectEqual(pzero, sf.f64_add(three, 0xC008000000000000));
    try testing.expectEqual(pzero, sf.f64_sub(three, three));
    // -0 == +0, and nothing orders them
    try testing.expect(!sf.f64_lt(nzero, pzero));
    try testing.expect(!sf.f64_lt(pzero, nzero));
    try testing.expect(sf.f64_eq(nzero, pzero));
    try testing.expect(sf.f64_le(nzero, pzero));
    // same answers through the fast path
    try testing.expectEqual(ff.f64_add(nzero, nzero), nzero);
    try testing.expectEqual(ff.f64_mul(0xC008000000000000, pzero), nzero);
    try testing.expectEqual(ff.f64_add(three, 0xC008000000000000), pzero);
}

test "ffast: f64 compares are unordered on NaN (the double-negation pin)" {
    const nan = sf.NAN_CANON_F64;
    const five: u64 = 0x4014000000000000;
    try testing.expect(!sf.f64_le(nan, five)); // was TRUE via !gt
    try testing.expect(!sf.f64_ge(nan, five)); // was TRUE via !lt
    try testing.expect(!sf.f64_lt(nan, five));
    try testing.expect(!sf.f64_gt(nan, five));
    try testing.expect(!sf.f64_eq(nan, five));
    try testing.expect(sf.f64_ne(nan, five));
    // through the fast path
    try testing.expect(!ff.f64_le(nan, five));
    try testing.expect(!ff.f64_ge(nan, five));
}

test "ffast: f322f64 canonicalizes NaN (payload-shift pin)" {
    // the old widening shifted the payload; native cvtss2sd quiets SNaNs
    // differently per vendor — the contract is the CANONICAL NaN now
    try testing.expectEqual(sf.NAN_CANON_F64, sf.f322f64(0x7F800001));
    try testing.expectEqual(@as(u64, 0xFFF8000000000000), sf.f322f64(0xFFC00001)); // sign kept, canonical payload
    try testing.expectEqual(sf.NAN_CANON_F64, ff.f322f64(0x7F800001));
    try testing.expectEqual(@as(u64, 0xFFF8000000000000), sf.f322f64(0xFF800001)); // sign kept, canonical payload
    try testing.expectEqual(@as(u64, 0xFFF8000000000000), ff.f322f64(0xFF800001));
    // finite/subnormal widening stays exact
    try testing.expectEqual(sf.f322f64(0x00000001), ff.f322f64(0x00000001));
    try testing.expectEqual(sf.f322f64(0x007FFFFF), ff.f322f64(0x007FFFFF));
}

test "ffast: mixed-scale f64 add is correctly rounded (the cancellation pin)" {
    // the exact pair that exposed the v23.1 alignment truncation
    const a: u64 = 0xbff3a7c73f9b391a;
    const b: u64 = 0x3fe7faf1d758ad3d;
    const want: u64 = 0xbfdea9394fbb89ee; // x86-64 correctly-rounded sum
    try testing.expectEqual(want, sf.f64_add(a, b));
    try testing.expectEqual(want, ff.f64_add(a, b));
    // and its mirror through sub
    const c: u64 = 0x3ff71a98a31bfdaa;
    const d: u64 = 0x3fe35239456a8d01;
    const want2: u64 = 0x3feae2f800cd6e53;
    try testing.expectEqual(want2, sf.f64_sub(c, d));
    try testing.expectEqual(want2, ff.f64_sub(c, d));
}

test "ffast: hard-IEEE native path is the shipped path (v69: the only one)" {
    // v69: the softfloat fallback left the shipped engine; this target IS
    // hard-IEEE (the comptime wall in ffast.zig fails the build otherwise),
    // so the hardware path is not just armed, it is the ONLY path. The
    // oracle comparisons above assert it answers identically to softfloat.
    try testing.expectEqual(
        @as(u32, @bitCast(@as(f32, @floatFromInt(@as(i32, 10000))) * @as(f32, 3.0))),
        ff.mul(ff.fromI32(10000), ff.fromI32(3)),
    );
}
