//! runtime/src/test_fassoc.zig — v69 float-ORDERING adversarial proof.
//!
//! THE QUESTION (the softfloat-retirement review): does the shipped float
//! surface (ffast — hardware IEEE, the ONLY float implementation left in
//! the engine) preserve EVALUATION ORDER, or is it fast-math?
//!
//! THE METHOD: every probe in demo/test_fassoc_fixture.lila is constructed
//! so that a DIFFERENT evaluation order, an FMA contraction, a subnormal
//! flush, or an algebraic identity fold produces DIFFERENT BITS than
//! source-order IEEE evaluation:
//!
//!   * (A+B)+C vs A+(B+C), A=2^24, B=C=1.0f — left = 0x4B800000,
//!     right = 0x4B800001 (differ by 2.0; a reassociating layer makes
//!     them equal).
//!   * X*Y+Z on a contraction-sensitive triple — two-step rounding
//!     0x467862CC vs fused single-rounding 0x467862CB (a contracting
//!     codegen — real -ffast-math / -ffp-contract=fast — yields the
//!     fused bits; verified by exact rational arithmetic outside this
//!     repo, scripts/fassoc_constants.py).
//!   * 2^-149 subnormal chains — an FTZ/DAZ host computes zeros.
//!   * x-x on inf, x/x on inf, 0*NaN, -0+0 — the classic fast-math
//!     identity folds; every one violates IEEE.
//!
//! The oracle is softfloat.zig — the retired reference implementation,
//! now test-only — driven op-by-op IN SOURCE ORDER. The engine's stored
//! globals must be bit-identical to the oracle's, and the oracle's own
//! two orderings must DIFFER (the sensitivity check — or the test would
//! prove nothing). ffast is also asserted equal to softfloat at every
//! adversarial point (the v69 op-level link, at cart values).
//!
//! The shipping-path leg lives in run_diff.sh: the same cart runs 600
//! frames through the interpreter, the AOT C backend (gcc -O2) and the
//! AOT LLVM backend (zig cc -O2) with per-frame state-hash bit-identity.
//! Both AOT backends lower every float op to an opaque lila_f32_* /
//! lila_f64_* call into ffast — the generated C/IR contains NO float
//! expressions — so no host compiler flag can reassociate or contract
//! them; this suite plus that gate make the claim proven, not asserted.
//!
//! Regenerate the fixture with:
//!   ../compiler/target/release/lilac build ../demo/test_fassoc_fixture.lila \
//!       -o src/test_fassoc_fixture.libyte

const std = @import("std");
const c = @import("core.zig");
const engine = @import("engine.zig");
const ent = @import("entity.zig");
const sf = @import("softfloat.zig");
const ff = @import("ffast.zig");

const testing = std.testing;

// ---- tf ids (fixture global declaration order — see lilac disasm) ----
const TF_L_ASSOC: u32 = 0; // (A+B)+C
const TF_R_ASSOC: u32 = 1; // A+(B+C)
const TF_PLAIN: u32 = 2; // A+B+C (parser default association)
const TF_CHAIN4: u32 = 3; // ((A+B)+C)+D
const TF_FMA_T: u32 = 4; // X*Y + Z
const TF_DOT4: u32 = 5; // a*b + c*d + e*f + g*h
const TF_SMIN: u32 = 6; // 2^-149
const TF_SN2: u32 = 7; // smin*2
const TF_SN3H: u32 = 8; // (smin*3)/2 — RNE tie
const TF_LSUB: u32 = 9; // 2^-126 - smin
const TF_SMINZ: u32 = 10; // smin/2 — RNE tie to 0
const TF_NAN_SQRT: u32 = 11;
const TF_NAN_00: u32 = 12;
const TF_INF_P: u32 = 13;
const TF_INF_M: u32 = 14;
const TF_NAN_II: u32 = 15; // inf - inf
const TF_NAN_I0: u32 = 16; // inf * 0
const TF_INF_DS: u32 = 17; // inf / inf
const TF_NAN_M0: u32 = 18; // NaN * 0
const TF_NEGZ: u32 = 19; // -0
const TF_NEGZ_PZ: u32 = 20; // -0 + 0
const TF_SEL_T: u32 = 21; // NaN-condition select
const TF_L64: u32 = 22;
const TF_R64: u32 = 23;
const TF_FMA64: u32 = 24;
const TF_INF64_MS: u32 = 25;
const TF_CMP: u32 = 26; // u16 comparison lattice

fn loadFixture() ![]const u8 {
    return @embedFile("test_fassoc_fixture.libyte");
}

/// read a 32-bit global's raw cell as u32 (f32 globals store raw IEEE bits)
fn g32(tf: u32) u32 {
    return @bitCast(ent.globalLoad(tf));
}

/// read a 64-bit global's raw cell as u64 (f64 globals store raw IEEE bits)
fn g64(tf: u32) u64 {
    return ent.globalLoad64(tf);
}

// ---- the constants (every one verified by exact rational arithmetic —
// scripts/fassoc_constants.py; the literals' decimal spellings were
// checked to parse to these exact bits) ----

const A2_24: u32 = 0x4B800000; // 16777216.0f = 2^24
const ONE: u32 = 0x3F800000; // 1.0f
const THREE: u32 = 0x40400000; // 3.0f
const TWO: u32 = 0x40000000; // 2.0f
const P2_63: u32 = 0x5F000000; // 9223372036854775808.0f = 2^63
const P2_23: u32 = 0x4B000000; // 8388608.0f = 2^23
const NEG_ONE: u32 = 0xBF800000; // -1.0f

// the contraction-sensitive triple (f32): x*y + z where the fused
// single-rounding differs from the two-step rounding by 1 ULP.
const FX: u32 = 0xC3AC088D; // -344.0668029785156f
const FY: u32 = 0x42A40DC8; // 82.02691650390625f
const FZ: u32 = 0x472C5770; // 44119.4375f
const FUSED32: u32 = 0x467862CB; // what a CONTRACTING layer computes
const TWOSTEP32: u32 = 0x467862CC; // what IEEE two-step computes

// dot4 operands (each product rounds, then each add rounds)
const D1A: u32 = 0x3F800001; // 1.0000001f
const D1B: u32 = 0x4B000001; // 8388609.0f
const D2A: u32 = 0x3F000002; // 0.5000001f
const D2B: u32 = 0x4A800002; // 4194305.0f
const D3A: u32 = 0x3E800003; // 0.2500001f
const D3B: u32 = 0x4A000004; // 2097153.0f
const D4A: u32 = 0x3E000007; // 0.1250001f
const D4B: u32 = 0x49800008; // 1048577.0f

// f64: 2^53 reassociation + contraction triple + inf-inf
const A2_53: u64 = 0x4340000000000000; // 9007199254740992.0d
const ONE64: u64 = 0x3FF0000000000000; // 1.0d
const FX64_POS: u64 = 0x3E2BD1B1C2F85B1D; // 0.0000000032385716537002027d
const FY64: u64 = 0x42325079BCF57E65; // 78659566837.49373d
const FZ64_POS: u64 = 0x3DE1D57F98462545; // 0.00000000012975926942053036d
const FUSED64: u64 = 0xC06FD7D41E8163FC; // what a CONTRACTING layer computes
const TWOSTEP64: u64 = 0xC06FD7D41E8163FB; // what IEEE two-step computes

const CANON32: u32 = 0x7FC00000;
const CANON64: u64 = 0x7FF8000000000000;

test "fassoc: add-chain association is source-order (f32)" {
    const blob = try loadFixture();
    try testing.expectEqual(@as(i32, c.ERR_OK), engine.init(blob));

    // oracle: the SAME op sequence, source order, through softfloat
    const l = sf.add(sf.add(A2_24, ONE), ONE);
    const r = sf.add(A2_24, sf.add(ONE, ONE));

    // SENSITIVITY (through the oracle, not the engine): if these ever go
    // equal, the constants lost their power and this whole suite is vacuous.
    try testing.expect(l != r);
    try testing.expectEqual(@as(u32, 0x4B800000), l); // 2^24 (the +1 rounds away)
    try testing.expectEqual(@as(u32, 0x4B800001), r); // 2^24 + 2

    // engine == oracle, bit for bit
    try testing.expectEqual(l, g32(TF_L_ASSOC));
    try testing.expectEqual(r, g32(TF_R_ASSOC));
    // the unparenthesized form pins the parser's default: LEFT
    try testing.expectEqual(l, g32(TF_PLAIN));

    // 4-term left chain
    const ch = sf.add(sf.add(sf.add(A2_24, ONE), ONE), THREE);
    try testing.expectEqual(ch, g32(TF_CHAIN4));

    // the v69 op-level link at these exact adversarial values
    try testing.expectEqual(ff.add(ff.add(A2_24, ONE), ONE), l);
    try testing.expectEqual(ff.add(A2_24, ff.add(ONE, ONE)), r);
}

test "fassoc: x*y+z is TWO roundings — no FMA contraction (f32)" {
    const blob = try loadFixture();
    _ = engine.init(blob);

    const two_step = sf.add(sf.mul(FX, FY), FZ);
    // SENSITIVITY: the fused value (exact rational single-rounding,
    // Python-verified) must DIFFER from the two-step value — else this
    // probe cannot detect contraction.
    try testing.expectEqual(TWOSTEP32, two_step);
    try testing.expect(FUSED32 != two_step);

    // the engine must produce the TWO-STEP bits — never the fused bits
    try testing.expectEqual(two_step, g32(TF_FMA_T));

    // ffast agrees with the oracle at the contraction point
    try testing.expectEqual(ff.add(ff.mul(FX, FY), FZ), two_step);
}

test "fassoc: 4-term dot keeps per-op rounding (f32)" {
    const blob = try loadFixture();
    _ = engine.init(blob);

    // source order: ((a*b + c*d) + e*f) + g*h — each op one rounding
    const d = sf.add(
        sf.add(
            sf.add(sf.mul(D1A, D1B), sf.mul(D2A, D2B)),
            sf.mul(D3A, D3B),
        ),
        sf.mul(D4A, D4B),
    );
    try testing.expectEqual(d, g32(TF_DOT4));
    try testing.expectEqual(
        ff.add(ff.add(ff.add(ff.mul(D1A, D1B), ff.mul(D2A, D2B)), ff.mul(D3A, D3B)), ff.mul(D4A, D4B)),
        d,
    );
}

test "fassoc: subnormals are exact (FTZ/DAZ tripwire)" {
    const blob = try loadFixture();
    _ = engine.init(blob);

    // 2^-63 exact (1/2^63), squared -> 2^-126 exact, /2^23 -> 2^-149
    const m63 = sf.div(ONE, P2_63);
    const mnn = sf.mul(m63, m63);
    const smin = sf.div(mnn, P2_23);
    try testing.expectEqual(@as(u32, 0x00800000), mnn); // min normal
    try testing.expectEqual(@as(u32, 0x00000001), smin); // min subnormal

    // an FTZ/DAZ host reads smin as 0 and every probe below collapses
    try testing.expectEqual(smin, g32(TF_SMIN));
    try testing.expectEqual(sf.mul(smin, TWO), g32(TF_SN2)); // 0x00000002
    // RNE tie: 3*2^-149 / 2 -> the EVEN neighbor 0x00000002
    try testing.expectEqual(sf.div(sf.mul(smin, THREE), TWO), g32(TF_SN3H));
    try testing.expectEqual(sf.sub(mnn, smin), g32(TF_LSUB)); // 0x007FFFFF
    // RNE tie to zero: 2^-149 / 2 -> 0 (even)
    try testing.expectEqual(sf.div(smin, TWO), g32(TF_SMINZ));
    try testing.expectEqual(@as(u32, 0x00000000), g32(TF_SMINZ));

    try testing.expectEqual(ff.mul(smin, TWO), sf.mul(smin, TWO));
}

test "fassoc: NaN/inf/signed-zero are the IEEE values (identity-fold traps)" {
    const blob = try loadFixture();
    _ = engine.init(blob);

    const zero: u32 = 0;
    // the values the fast-math identity folds would NOT produce
    try testing.expectEqual(sf.sqrt(NEG_ONE), g32(TF_NAN_SQRT)); // sqrt(-1) = NaN, not a trap
    try testing.expectEqual(sf.div(zero, zero), g32(TF_NAN_00)); // 0/0 = NaN
    const inf_p = sf.div(ONE, zero);
    try testing.expectEqual(inf_p, g32(TF_INF_P)); // 1/0 = +inf, not #DIV0
    try testing.expectEqual(sf.div(NEG_ONE, zero), g32(TF_INF_M)); // -1/0 = -inf
    // x - x on inf: NaN (fast-math folds to 0)
    try testing.expectEqual(sf.sub(inf_p, inf_p), g32(TF_NAN_II));
    try testing.expectEqual(CANON32, g32(TF_NAN_II)); // canonical payload
    // 0 * inf: NaN (fast-math folds to 0)
    try testing.expectEqual(sf.mul(inf_p, zero), g32(TF_NAN_I0));
    // x / x on inf: NaN (fast-math folds to 1)
    try testing.expectEqual(sf.div(inf_p, inf_p), g32(TF_INF_DS));
    // 0 * NaN: NaN (fast-math folds to 0)
    const nan_00 = sf.div(zero, zero);
    try testing.expectEqual(sf.mul(nan_00, zero), g32(TF_NAN_M0));
    try testing.expectEqual(CANON32, g32(TF_NAN_M0));
    // signed zero: -1 * 0 = -0; then -0 + 0 = +0 (fast-math x+0 -> x keeps -0)
    const negz = sf.mul(NEG_ONE, zero);
    try testing.expectEqual(negz, g32(TF_NEGZ));
    try testing.expectEqual(@as(u32, 0x80000000), g32(TF_NEGZ));
    try testing.expectEqual(sf.add(negz, zero), g32(TF_NEGZ_PZ));
    try testing.expectEqual(@as(u32, 0x00000000), g32(TF_NEGZ_PZ));
    // NaN-condition ternary picks r_assoc (NaN != NaN is TRUE — unordered)
    try testing.expectEqual(g32(TF_R_ASSOC), g32(TF_SEL_T));

    // the vendor-split pin: canonical NaN everywhere, not payloadPropagation
    try testing.expectEqual(CANON32, g32(TF_NAN_SQRT));
    try testing.expectEqual(CANON32, g32(TF_NAN_00));
    try testing.expectEqual(CANON32, g32(TF_NAN_I0));
    try testing.expectEqual(CANON32, g32(TF_INF_DS));
}

test "fassoc: f64 association + contraction + x-x" {
    const blob = try loadFixture();
    _ = engine.init(blob);

    const zero: u64 = 0;
    const l64 = sf.f64_add(sf.f64_add(A2_53, ONE64), ONE64);
    const r64 = sf.f64_add(A2_53, sf.f64_add(ONE64, ONE64));
    try testing.expect(l64 != r64); // sensitivity: differ by 2.0
    try testing.expectEqual(@as(u64, 0x4340000000000000), l64);
    try testing.expectEqual(@as(u64, 0x4340000000000001), r64);
    try testing.expectEqual(l64, g64(TF_L64));
    try testing.expectEqual(r64, g64(TF_R64));

    // contraction trap: negatives built as 0-x in BOTH source and oracle
    const x64 = sf.f64_sub(zero, FX64_POS);
    const z64 = sf.f64_sub(zero, FZ64_POS);
    const two_step = sf.f64_add(sf.f64_mul(x64, FY64), z64);
    try testing.expectEqual(TWOSTEP64, two_step);
    try testing.expect(FUSED64 != two_step); // sensitivity
    try testing.expectEqual(two_step, g64(TF_FMA64));

    // inf - inf (f64): NaN, not 0
    const inf64 = sf.f64_div(ONE64, zero);
    try testing.expectEqual(sf.f64_sub(inf64, inf64), g64(TF_INF64_MS));
    try testing.expectEqual(CANON64, g64(TF_INF64_MS));

    try testing.expectEqual(ff.f64_add(ff.f64_add(A2_53, ONE64), ONE64), l64);
    try testing.expectEqual(ff.f64_add(ff.f64_mul(x64, FY64), z64), two_step);
}

test "fassoc: comparison lattice folds to 2041" {
    const blob = try loadFixture();
    _ = engine.init(blob);

    const zero: u32 = 0;
    const nan_sqrt = sf.sqrt(NEG_ONE);
    const negz = sf.mul(NEG_ONE, zero);
    const inf_p = sf.div(ONE, zero);
    const m63 = sf.div(ONE, P2_63);
    const mnn = sf.mul(m63, m63);
    const smin = sf.div(mnn, P2_23);

    var want: u32 = 0;
    if (!sf.eq(nan_sqrt, nan_sqrt)) want += 1; // NaN != NaN: TRUE
    if (sf.eq(nan_sqrt, nan_sqrt)) want += 2; // NaN == NaN: FALSE
    if (sf.lt(nan_sqrt, ONE)) want += 4; // NaN < 1: FALSE (unordered)
    if (sf.eq(negz, zero)) want += 8; // -0 == +0: TRUE
    if (sf.lt(0x7F61B1E6, inf_p)) want += 16; // 3.0e38 < inf: TRUE
    if (sf.lt(sf.div(ONE, negz), zero)) want += 32; // 1/-0 = -inf < 0: TRUE
    if (!sf.eq(g32(TF_L_ASSOC), g32(TF_R_ASSOC))) want += 64; // association visible
    if (sf.eq(sf.sqrt(0x40000000), 0x3FB504F3)) want += 128; // fsqrt(2) exact
    if (!sf.f64_eq(g64(TF_L64), g64(TF_R64))) want += 256;
    if (!sf.eq(sf.mul(smin, TWO), zero)) want += 512; // subnormal alive
    // lsub (0x007FFFFF) > mnn - smin*2 (0x007FFFFE): TRUE
    if (sf.lt(sf.sub(mnn, sf.mul(smin, TWO)), sf.sub(mnn, smin))) want += 1024;

    try testing.expectEqual(@as(u32, 2041), want);
    try testing.expectEqual(@as(i32, 2041), ent.globalLoad(TF_CMP));
}

test "fassoc: values are frame-stable and replay-deterministic" {
    const blob = try loadFixture();
    try testing.expectEqual(@as(i32, c.ERR_OK), engine.init(blob));

    // snapshot every probe after init
    var snap: [27]u64 = undefined;
    var tf: u32 = 0;
    while (tf < 26) : (tf += 1) {
        snap[tf] = if (tf >= 22 and tf <= 25) g64(tf) else g32(tf);
    }
    snap[26] = @intCast(ent.globalLoad(TF_CMP));

    // update() recomputes everything each frame — 30 frames must not
    // move a single bit (idempotent probe set; any cross-frame state
    // leak in the float paths shows up here).
    var f: u32 = 0;
    while (f < 30) : (f += 1) engine.frame();
    tf = 0;
    while (tf < 26) : (tf += 1) {
        const v: u64 = if (tf >= 22 and tf <= 25) g64(tf) else g32(tf);
        try testing.expectEqual(snap[tf], v);
    }
    try testing.expectEqual(snap[26], @as(u64, @intCast(ent.globalLoad(TF_CMP))));

    // replay determinism: a fresh init + 30 frames reproduces the hash chain
    _ = engine.init(blob);
    f = 0;
    while (f < 30) : (f += 1) engine.frame();
    tf = 0;
    while (tf < 26) : (tf += 1) {
        const v: u64 = if (tf >= 22 and tf <= 25) g64(tf) else g32(tf);
        try testing.expectEqual(snap[tf], v);
    }
}
