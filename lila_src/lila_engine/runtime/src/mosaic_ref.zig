//! ============================================================================
//! mosaic_ref.zig — v83 OPT_RENDER v2: the Color & Style Oracle
//! ============================================================================
//!
//! THE F64 REFERENCE (docs/OPT_RENDER.md section 14, the RG-B gate): the
//! fused style epilogue's law, evaluated in f64 with INDEPENDENT
//! constants — nothing here is generated or shared with the synthesized
//! chain. The gate (test_render_v2.zig) drives the generated plan's f32
//! epilogue twin and THIS reference over the same inputs and pins:
//!
//!   * every channel within 1 LSB (<= 0.0039 — the 8-bit output's own
//!     quantum; the measured bound is 1/2 LSB)
//!   * ZERO band-edge disagreements outside the 2^-12 tau-window (the
//!     same doctrine as the v1 gate's RG3)
//!
//! THE LAW (the v79 style vocabulary, one chain — the D4 contract):
//!   nl  = dot(n, SUN)                     the baked sun (f64-normalized)
//!   lum = cel(nl)                         the multi-band toon step:
//!        nl >= T[N-1]  -> nl              the top band stays continuous
//!        T[k] <= nl    -> T[k]            mid bands snap to their floor
//!        else          -> 0               under the sign guard (nl > 0)
//!   c   = lum * base + glow               the winner + additive glow
//!   c  += (fogc - c) * f,  f = clamp((t - start) * inv, 0, 1)
//!   c   = round(c * (levels-1)) / (levels-1)   gr..gb only, alpha never
//!
//! The reference constants are the demo cart's authored values
//! (demo/render_world.lila's #w3 block) — written here by hand, never
//! imported: independence is the oracle's whole point.

/// The multi-band cel thresholds (Q24.8 grid: 0.30, 0.62, 0.85).
pub const CEL_T: [3]f64 = .{ 0.30078125, 0.62109375, 0.8515625 };
/// The baked sun — f64-normalized (1, 2, 1), NOT rounded to f32 (the
/// reference keeps the full f64 precision; the plan's one f32 round is
/// part of the pinned error budget).
pub const SUN: [3]f64 = .{
    1.0 / @sqrt(@as(f64, 6.0)), // (1, 2, 1) has norm sqrt(6) — the plan's
    2.0 / @sqrt(@as(f64, 6.0)), // 0.4082483/0.8164966 pair is this law's
    1.0 / @sqrt(@as(f64, 6.0)), // f32 rounding
};
/// The fog: 0x8090A8 at start 4, end 16 (inv computed in f64).
pub const FOG_RGB: [3]f64 = .{ 128.0 / 255.0, 144.0 / 255.0, 168.0 / 255.0 };
pub const FOG_START: f64 = 4.0;
pub const FOG_END: f64 = 16.0;
/// The output quantize: 24 levels (the grid is levels-1 = 23).
pub const QUANT_GRID: f64 = 23.0;

/// The one-LSB contract: 1/255 (the doc's "<= 0.0039").
pub const ONE_LSB: f64 = 1.0 / 255.0;

/// The epilogue input (the reference's own shape — mirrors nothing).
pub const Input = struct {
    n: [3]f64,
    t: f64,
    base: [4]f64,
    glow: [4]f64,
};

/// The fused chain WITHOUT the final quantize stage (the boundary
/// window's probe — the gate checks rounding-decision proximity on the
/// PRE-quantize value, never on the post-quantize one, which is integral
/// by construction; the v1 RG3 law, one gate down).
pub fn epiloguePreQuant(in: Input) [4]f64 {
    const nl = in.n[0] * SUN[0] + in.n[1] * SUN[1] + in.n[2] * SUN[2];
    var lum: f64 = 0.0;
    if (nl > 0.0) {
        if (nl >= CEL_T[CEL_T.len - 1]) {
            lum = nl;
        } else if (nl >= CEL_T[1]) {
            lum = CEL_T[1];
        } else if (nl >= CEL_T[0]) {
            lum = CEL_T[0];
        }
    }
    var r = lum * in.base[0] + in.glow[0];
    var g = lum * in.base[1] + in.glow[1];
    var b = lum * in.base[2] + in.glow[2];
    var f = (in.t - FOG_START) / (FOG_END - FOG_START);
    if (f < 0.0) f = 0.0;
    if (f > 1.0) f = 1.0;
    r = r + (FOG_RGB[0] - r) * f;
    g = g + (FOG_RGB[1] - g) * f;
    b = b + (FOG_RGB[2] - b) * f;
    return .{ r, g, b, in.base[3] + in.glow[3] };
}

/// The fused chain, in f64, end to end.
pub fn epilogue(in: Input) [4]f64 {
    // D4a: the lambert term against the baked sun
    const nl = in.n[0] * SUN[0] + in.n[1] * SUN[1] + in.n[2] * SUN[2];
    // S6: the multi-band cel behind the sign guard
    var lum: f64 = 0.0;
    if (nl > 0.0) {
        if (nl >= CEL_T[CEL_T.len - 1]) {
            lum = nl; // the top band stays continuous
        } else if (nl >= CEL_T[1]) {
            lum = CEL_T[1];
        } else if (nl >= CEL_T[0]) {
            lum = CEL_T[0];
        }
    }
    // the winner + the additive glow
    const pre = epiloguePreQuant(in);
    // S10: the output posterize (gr..gb only — alpha is coverage, never)
    const r = @round(pre[0] * QUANT_GRID) / QUANT_GRID;
    const g = @round(pre[1] * QUANT_GRID) / QUANT_GRID;
    const b = @round(pre[2] * QUANT_GRID) / QUANT_GRID;
    return .{ r, g, b, pre[3] };
}

/// The cel chain alone (the band-edge window analysis' probe).
pub fn cel(nl: f64) f64 {
    if (nl <= 0.0) return 0.0;
    if (nl >= CEL_T[2]) return nl;
    if (nl >= CEL_T[1]) return CEL_T[1];
    if (nl >= CEL_T[0]) return CEL_T[0];
    return 0.0;
}

test "the reference's own law: monotone bands, clamped fog, quantized grid" {
    // the cel chain is monotone non-decreasing in nl
    var nl: f64 = -0.2;
    while (nl < 1.2) : (nl += 0.01) {
        try std.testing.expect(cel(nl) <= cel(nl + 0.005) + 1e-12);
    }
    // the band snaps are exact at the thresholds
    try std.testing.expectEqual(CEL_T[1], cel(CEL_T[1]));
    try std.testing.expectEqual(CEL_T[2], cel(CEL_T[2]));
    // the fog clamps on both sides (n along the SUN: nl exactly 1)
    const pre = epilogue(.{ .n = SUN, .t = 0.0, .base = .{ 1, 1, 1, 1 }, .glow = .{ 0, 0, 0, 0 } });
    const post = epilogue(.{ .n = SUN, .t = 100.0, .base = .{ 1, 1, 1, 1 }, .glow = .{ 0, 0, 0, 0 } });
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), pre[0], 1e-12); // before start: untouched (up to quantize)
    // past end: full fog — ON THE GRID (the posterize's own step)
    try std.testing.expectApproxEqAbs(@round(FOG_RGB[0] * QUANT_GRID) / QUANT_GRID, post[0], 1e-9);
    // the sun is unit length (the normalization's own proof)
    const sl = @sqrt(SUN[0] * SUN[0] + SUN[1] * SUN[1] + SUN[2] * SUN[2]);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), sl, 1e-12);
}

const std = @import("std");
